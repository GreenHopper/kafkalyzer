//! Canonical field-path resolution for JSON payloads.
//!
//! This is the single authoritative path grammar used by projected table
//! columns, script extraction steps, and broker-side message filters.
//!
//! Accepted notations (all resolve identically for the same field):
//!
//! - dot notation: `order.customerId`
//! - positional index inside dots: `order.items.1.sku`
//! - bracket index: `order.items[1].sku`
//! - `$`-prefixed path: `$.order.items[1].sku`
//! - RFC 6901 JSON Pointer: `/order/items/1/sku` (keys escape as `~1` for `/`
//!   and `~0` for `~`, so the key `a/b` is written `/a~1b`)
//!
//! Recursive descent, wildcards and filter expressions are deliberately not
//! supported. A path that cannot be resolved yields `None`, which every caller
//! renders as an empty value.
//!
//! Returned values are text: JSON strings are returned without their quotes,
//! objects and arrays are returned as compact JSON, numbers and booleans as
//! their JSON literal. A JSON `null` yields `None`.

use serde_json::Value;

/// Split a user-supplied path into object keys and array indices.
///
/// Returns `None` for an empty path, which is never a meaningful field.
fn tokenize(path: &str) -> Option<Vec<String>> {
    let path = path.trim();
    if path.is_empty() {
        return None;
    }

    let tokens: Vec<String> = if let Some(pointer) = path.strip_prefix('/') {
        pointer.split('/').map(unescape_pointer_token).collect()
    } else {
        let dotted = path.strip_prefix('$').unwrap_or(path);
        split_dotted(dotted.strip_prefix('.').unwrap_or(dotted))
    };

    if tokens.is_empty() {
        None
    } else {
        Some(tokens)
    }
}

/// Split `a.b[0].c` into `["a", "b", "0", "c"]`.
fn split_dotted(dotted: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    for segment in dotted.split('.') {
        let mut name = String::new();
        let mut chars = segment.chars();
        while let Some(c) = chars.next() {
            if c != '[' {
                name.push(c);
                continue;
            }
            if !name.is_empty() {
                tokens.push(std::mem::take(&mut name));
            }
            let mut index = String::new();
            for c in chars.by_ref() {
                if c == ']' {
                    break;
                }
                index.push(c);
            }
            tokens.push(index);
        }
        if !name.is_empty() {
            tokens.push(name);
        }
    }
    tokens
}

fn unescape_pointer_token(token: &str) -> String {
    token.replace("~1", "/").replace("~0", "~")
}

pub fn escape_pointer_token(token: &str) -> String {
    token.replace('~', "~0").replace('/', "~1")
}

/// Check whether a path segment is safe to format using dot notation.
pub fn is_safe_segment(seg: &str) -> bool {
    !seg.is_empty()
        && !seg.starts_with('$')
        && !seg.chars().all(|c| c.is_ascii_digit())
        && !seg.contains(['.', '/', '[', ']', '~', ' ', '\t', '\n', '\r'])
}

/// Build a canonical path string from path segments.
///
/// Uses dot notation (`a.b.c`) when all segments are safe, and RFC 6901 JSON
/// Pointer (`/a/b~1c`) otherwise.
pub fn build_canonical_path<S: AsRef<str>>(segments: &[S]) -> String {
    if segments.is_empty() {
        return String::new();
    }
    let all_safe = segments.iter().all(|s| is_safe_segment(s.as_ref()));
    if all_safe {
        segments
            .iter()
            .map(|s| s.as_ref())
            .collect::<Vec<_>>()
            .join(".")
    } else {
        let mut pointer = String::new();
        for seg in segments {
            pointer.push('/');
            pointer.push_str(&escape_pointer_token(seg.as_ref()));
        }
        pointer
    }
}

/// Pre-parsed field path that can be repeatedly resolved without re-tokenizing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FieldPath {
    tokens: Vec<String>,
}

impl FieldPath {
    pub fn parse(path: &str) -> Option<Self> {
        let tokens = tokenize(path)?;
        Some(Self { tokens })
    }

    pub fn lookup<'a>(&self, value: &'a Value) -> Option<&'a Value> {
        get(value, &self.tokens)
    }

    pub fn tokens(&self) -> &[String] {
        &self.tokens
    }
}

/// Format a value specifically for field frequency statistics and exact value matching.
///
/// Strings are unquoted, numbers and booleans are formatted as literals,
/// null is formatted as `"null"`, and containers (arrays/objects) yield `None`.
pub fn render_for_statistics(value: &Value) -> Option<String> {
    match value {
        Value::String(s) => Some(s.clone()),
        Value::Null => Some("null".to_string()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        Value::Array(_) | Value::Object(_) => None,
    }
}

/// Format a direct scalar value for field frequency display, shortening strings
/// longer than `max_chars` characters at a character boundary with a `"..."` suffix.
///
/// Returns `None` for containers (`Value::Array` and `Value::Object`).
pub fn format_scalar_for_statistics(value: &Value, max_chars: usize) -> Option<(String, bool)> {
    match value {
        Value::String(s) => {
            if s.chars().count() <= max_chars {
                Some((s.clone(), false))
            } else {
                let prefix: String = s.chars().take(max_chars.saturating_sub(3)).collect();
                Some((format!("{prefix}..."), true))
            }
        }
        Value::Number(n) => Some((n.to_string(), false)),
        Value::Bool(b) => Some((b.to_string(), false)),
        Value::Null => Some(("null".to_string(), false)),
        Value::Array(_) | Value::Object(_) => None,
    }
}

fn scalar_matches_statistics_value(value: &Value, target: &str) -> bool {
    match value {
        Value::String(s) => s == target,
        Value::Null => target == "null",
        Value::Bool(true) => target == "true",
        Value::Bool(false) => target == "false",
        Value::Number(n) => n.to_string() == target,
        Value::Array(_) | Value::Object(_) => false,
    }
}

/// Evaluate whether a resolved field value matches `target` for topic analysis
/// value filtering (exact, case-sensitive, untruncated; JSON `null` as `"null"`).
///
/// Matches directly for scalar values, or returns `true` for `Value::Array` when
/// at least one direct scalar element equals `target`. Objects, empty arrays, and
/// nested containers never match.
pub fn matches_statistics_value(value: &Value, target: &str) -> bool {
    match value {
        Value::Array(items) => items
            .iter()
            .any(|item| scalar_matches_statistics_value(item, target)),
        _ => scalar_matches_statistics_value(value, target),
    }
}

fn get<'a>(value: &'a Value, tokens: &[String]) -> Option<&'a Value> {
    let mut current = value;
    for token in tokens {
        current = match current {
            // `Value::get(&str)` does not index arrays, so numeric tokens are
            // resolved here.
            Value::Array(items) => items.get(token.parse::<usize>().ok()?)?,
            Value::Object(map) => map.get(token.as_str())?,
            _ => return None,
        };
    }
    Some(current)
}

/// Format a resolved value the way every kafkalyzer consumer renders it.
fn render(value: &Value) -> Option<String> {
    match value {
        Value::String(s) => Some(s.clone()),
        Value::Null => None,
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        Value::Array(_) | Value::Object(_) => Some(value.to_string()),
    }
}

/// Resolve `path` inside an already parsed JSON document.
pub fn resolve_value(value: &Value, path: &str) -> Option<String> {
    let tokens = tokenize(path)?;
    render(get(value, &tokens)?)
}

/// Resolve `path` inside a JSON document given as text.
///
/// A payload that is not valid JSON never resolves a field.
pub fn resolve(payload: &str, path: &str) -> Option<String> {
    let value: Value = serde_json::from_str(payload).ok()?;
    resolve_value(&value, path)
}

/// Resolve every `path` for every `payload`.
///
/// The result is payload-major and flattened: entry `i * paths.len() + j`
/// belongs to `payloads[i]` and `paths[j]`. Callers pass a whole batch so the
/// bridge is crossed once per batch instead of once per cell.
pub fn resolve_batch(payloads: &[String], paths: &[String]) -> Vec<Option<String>> {
    payloads
        .iter()
        .flat_map(|payload| {
            let parsed = serde_json::from_str::<Value>(payload).ok();
            paths
                .iter()
                .map(move |path| parsed.as_ref().and_then(|value| resolve_value(value, path)))
        })
        .collect()
}

/// Collect canonical field paths from `value` (recursing into objects and index `0` of arrays),
/// capped at `limit` entries.
pub fn collect_paths(value: &Value, limit: usize) -> Vec<String> {
    let mut out = Vec::new();
    if limit == 0 {
        return out;
    }
    let mut segments = Vec::new();
    collect_paths_rec(value, &mut segments, &mut out, limit);
    out
}

fn collect_paths_rec(
    value: &Value,
    segments: &mut Vec<String>,
    out: &mut Vec<String>,
    limit: usize,
) {
    if out.len() >= limit {
        return;
    }
    match value {
        Value::Object(map) if !map.is_empty() => {
            for (k, v) in map {
                if out.len() >= limit {
                    break;
                }
                segments.push(k.clone());
                collect_paths_rec(v, segments, out, limit);
                segments.pop();
            }
        }
        Value::Array(arr) if !arr.is_empty() => {
            segments.push("0".to_string());
            collect_paths_rec(&arr[0], segments, out, limit);
            segments.pop();
        }
        _ => {
            if !segments.is_empty() {
                out.push(build_canonical_path(segments));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PAYLOAD: &str = r#"{"order":{"status":"shipped","items":[{"sku":"A-1"},{"sku":"B-2"}],"totals":{"net":9.5}},"flag":true,"nothing":null}"#;

    #[test]
    fn resolves_every_accepted_notation() {
        for path in [
            "order.status",
            "$.order.status",
            "/order/status",
            "order.items[1].sku",
            "order.items.1.sku",
            "$.order.items[1].sku",
            "/order/items/1/sku",
        ] {
            let expected = if path.contains("items") {
                "B-2"
            } else {
                "shipped"
            };
            assert_eq!(
                resolve(PAYLOAD, path).as_deref(),
                Some(expected),
                "path: {path}"
            );
        }
    }

    #[test]
    fn returns_scalars_and_compact_containers() {
        assert_eq!(resolve(PAYLOAD, "order.status").as_deref(), Some("shipped"));
        assert_eq!(resolve(PAYLOAD, "order.totals.net").as_deref(), Some("9.5"));
        assert_eq!(resolve(PAYLOAD, "flag").as_deref(), Some("true"));
        assert_eq!(
            resolve(PAYLOAD, "order.items[0]").as_deref(),
            Some(r#"{"sku":"A-1"}"#)
        );
    }

    #[test]
    fn collect_paths_recurses_objects_arrays_and_caps() {
        let val: Value = serde_json::json!({
            "order": {
                "status": "shipped",
                "items": [{"sku": "A-1"}, {"sku": "B-2"}],
                "a.b": 1
            },
            "flag": true
        });
        let paths = collect_paths(&val, 10);
        assert!(paths.contains(&"order.status".to_string()));
        assert!(paths.contains(&"/order/items/0/sku".to_string()));
        assert!(paths.contains(&"/order/a.b".to_string()));
        assert!(paths.contains(&"flag".to_string()));
        assert_eq!(collect_paths(&val, 2).len(), 2);
    }

    #[test]
    fn missing_paths_null_and_non_json_yield_none() {
        assert_eq!(resolve(PAYLOAD, "order.missing"), None);
        assert_eq!(resolve(PAYLOAD, "order.items[7].sku"), None);
        assert_eq!(resolve(PAYLOAD, "nothing"), None);
        assert_eq!(resolve("<Binary Data>", "id"), None);
        assert_eq!(resolve(PAYLOAD, ""), None);
    }

    #[test]
    fn indexes_a_top_level_array() {
        let payload = r#"[{"sku":"X"},{"sku":"Y"}]"#;
        assert_eq!(resolve(payload, "[1].sku").as_deref(), Some("Y"));
        assert_eq!(resolve(payload, "0.sku").as_deref(), Some("X"));
    }

    #[test]
    fn pointer_notation_reaches_keys_that_dots_cannot() {
        let payload = r#"{"a/b":{"c~d":5}}"#;
        assert_eq!(resolve(payload, "/a~1b/c~0d").as_deref(), Some("5"));
    }

    #[test]
    fn batch_returns_one_entry_per_payload_and_path() {
        let payloads = vec![
            PAYLOAD.to_string(),
            r#"{"order":{"status":"new"}}"#.to_string(),
        ];
        let paths = vec!["order.status".to_string(), "order.missing".to_string()];

        let values = resolve_batch(&payloads, &paths);

        assert_eq!(
            values,
            vec![
                Some("shipped".to_string()),
                None,
                Some("new".to_string()),
                None,
            ]
        );
    }

    #[test]
    fn field_path_lookup_distinguishes_present_null_from_absent() {
        let val: Value = serde_json::from_str(PAYLOAD).unwrap();

        let null_path = FieldPath::parse("nothing").unwrap();
        let lookup_null = null_path.lookup(&val);
        assert_eq!(lookup_null, Some(&Value::Null));
        assert_eq!(
            render_for_statistics(lookup_null.unwrap()),
            Some("null".to_string())
        );

        let absent_path = FieldPath::parse("order.missing").unwrap();
        assert_eq!(absent_path.lookup(&val), None);
    }

    #[test]
    fn field_path_resolves_various_notations() {
        let val: Value = serde_json::from_str(PAYLOAD).unwrap();

        for path in [
            "order.status",
            "$.order.status",
            "/order/status",
            "order.items[1].sku",
            "order.items.1.sku",
            "/order/items/1/sku",
        ] {
            let fp = FieldPath::parse(path).unwrap();
            let looked_up = fp.lookup(&val).unwrap();
            let rendered = render_for_statistics(looked_up);
            let expected = if path.contains("items") {
                "B-2"
            } else {
                "shipped"
            };
            assert_eq!(rendered.as_deref(), Some(expected));
        }
    }

    #[test]
    fn render_for_statistics_handles_types() {
        assert_eq!(
            render_for_statistics(&Value::String("hello".into())),
            Some("hello".into())
        );
        assert_eq!(render_for_statistics(&Value::Null), Some("null".into()));
        assert_eq!(render_for_statistics(&Value::from(42)), Some("42".into()));
        assert_eq!(
            render_for_statistics(&Value::Bool(true)),
            Some("true".into())
        );
        assert_eq!(render_for_statistics(&serde_json::json!([1, 2])), None);
        assert_eq!(render_for_statistics(&serde_json::json!({"a": 1})), None);
    }

    #[test]
    fn format_scalar_for_statistics_handles_types_and_multibyte_truncation() {
        assert_eq!(
            format_scalar_for_statistics(&Value::String("CODE_A".into()), 80),
            Some(("CODE_A".into(), false))
        );
        assert_eq!(
            format_scalar_for_statistics(&Value::from(42), 80),
            Some(("42".into(), false))
        );
        assert_eq!(
            format_scalar_for_statistics(&Value::Bool(false), 80),
            Some(("false".into(), false))
        );
        assert_eq!(
            format_scalar_for_statistics(&Value::Null, 80),
            Some(("null".into(), false))
        );
        assert_eq!(
            format_scalar_for_statistics(&serde_json::json!(["a"]), 80),
            None
        );
        assert_eq!(
            format_scalar_for_statistics(&serde_json::json!({"a": 1}), 80),
            None
        );

        let long_multibyte = "äöü-".repeat(25); // 100 chars
        let (formatted, truncated) =
            format_scalar_for_statistics(&Value::String(long_multibyte), 80).unwrap();
        assert!(truncated);
        assert_eq!(formatted.chars().count(), 80);
        assert!(formatted.ends_with("..."));
    }

    #[test]
    fn matches_statistics_value_handles_scalars_and_arrays() {
        // Direct scalars
        assert!(matches_statistics_value(
            &serde_json::json!("FAILED"),
            "FAILED"
        ));
        assert!(!matches_statistics_value(
            &serde_json::json!("failed"),
            "FAILED"
        ));
        assert!(matches_statistics_value(&serde_json::json!(3), "3"));
        assert!(matches_statistics_value(&serde_json::json!(true), "true"));
        assert!(matches_statistics_value(&serde_json::json!(false), "false"));
        assert!(matches_statistics_value(&Value::Null, "null"));
        assert!(!matches_statistics_value(&serde_json::json!({"a": 1}), "1"));

        // Arrays of scalars
        let codes = serde_json::json!(["MISSING_ADDRESS_GPS_COORDINATE", "MISSING_LOADING_DATE"]);
        assert!(matches_statistics_value(&codes, "MISSING_LOADING_DATE"));
        assert!(!matches_statistics_value(&codes, "missing_loading_date"));
        assert!(!matches_statistics_value(&codes, "OTHER"));

        // Duplicates, numbers, booleans, and null inside arrays
        assert!(matches_statistics_value(
            &serde_json::json!(["CODE_A", "CODE_A"]),
            "CODE_A"
        ));
        assert!(matches_statistics_value(&serde_json::json!([1, 2, 3]), "2"));
        assert!(matches_statistics_value(
            &serde_json::json!([false, true]),
            "true"
        ));
        assert!(matches_statistics_value(
            &serde_json::json!([null, "CODE_A"]),
            "null"
        ));

        // Empty array and non-scalar elements
        assert!(!matches_statistics_value(&serde_json::json!([]), "CODE_A"));
        assert!(!matches_statistics_value(&serde_json::json!([]), "[]"));
        assert!(!matches_statistics_value(
            &serde_json::json!([{"code": "CODE_A"}, ["CODE_A"]]),
            "CODE_A"
        ));
    }

    #[test]
    fn canonical_path_builder_and_roundtrip_lookup() {
        let payload = r#"{
            "order": {
                "id": "A1",
                "nested": { "deep": 123 }
            },
            "labels": {
                "app.kubernetes.io/name": "kafkalyzer",
                "c~d": "tilde_val",
                "special/slash": "slash_val"
            }
        }"#;
        let val: Value = serde_json::from_str(payload).unwrap();

        // 1. Safe segments -> dot notation
        let path1 = build_canonical_path(&["order", "id"]);
        assert_eq!(path1, "order.id");
        let fp1 = FieldPath::parse(&path1).unwrap();
        assert_eq!(
            fp1.lookup(&val).and_then(render_for_statistics).as_deref(),
            Some("A1")
        );

        let path2 = build_canonical_path(&["order", "nested", "deep"]);
        assert_eq!(path2, "order.nested.deep");
        let fp2 = FieldPath::parse(&path2).unwrap();
        assert_eq!(
            fp2.lookup(&val).and_then(render_for_statistics).as_deref(),
            Some("123")
        );

        // 2. Unsafe segments -> JSON Pointer
        let path3 = build_canonical_path(&["labels", "app.kubernetes.io/name"]);
        assert_eq!(path3, "/labels/app.kubernetes.io~1name");
        let fp3 = FieldPath::parse(&path3).unwrap();
        assert_eq!(
            fp3.lookup(&val).and_then(render_for_statistics).as_deref(),
            Some("kafkalyzer")
        );

        let path4 = build_canonical_path(&["labels", "c~d"]);
        assert_eq!(path4, "/labels/c~0d");
        let fp4 = FieldPath::parse(&path4).unwrap();
        assert_eq!(
            fp4.lookup(&val).and_then(render_for_statistics).as_deref(),
            Some("tilde_val")
        );

        let path5 = build_canonical_path(&["labels", "special/slash"]);
        assert_eq!(path5, "/labels/special~1slash");
        let fp5 = FieldPath::parse(&path5).unwrap();
        assert_eq!(
            fp5.lookup(&val).and_then(render_for_statistics).as_deref(),
            Some("slash_val")
        );
    }
}
