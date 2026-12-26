use crate::json_path::{build_canonical_path, is_safe_segment, FieldPath};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;

pub type KeyFingerprint = [u8; 16];

pub const MAX_SHAPES: usize = 1_000;
const MAX_STORED_PATHS: usize = 200_000;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CompareOptions {
    pub ignore_paths: Vec<String>,
    pub null_equals_missing: bool,
}

/// [`CompareOptions`] with every ignore path parsed once, before the scan.
#[derive(Debug, Clone, Default)]
pub struct CompiledCompareOptions {
    ignored: Vec<Vec<String>>,
    pub ignore_paths: Vec<String>,
    pub null_equals_missing: bool,
}

/// The entries that the field path grammar cannot parse.
pub fn invalid_ignore_paths(paths: &[String]) -> Vec<String> {
    paths
        .iter()
        .filter(|p| parse_ignore_path(p).is_none())
        .cloned()
        .collect()
}

fn parse_ignore_path(path: &str) -> Option<Vec<String>> {
    FieldPath::parse(path)
        .map(|p| p.tokens().to_vec())
        .filter(|tokens| tokens.iter().any(|t| !t.is_empty()))
}

impl CompiledCompareOptions {
    pub fn compile(options: &CompareOptions) -> Result<Self, String> {
        let ignored = options
            .ignore_paths
            .iter()
            .map(|p| parse_ignore_path(p).ok_or_else(|| format!("Invalid ignore path: '{p}'")))
            .collect::<Result<_, _>>()?;
        Ok(Self {
            ignored,
            ignore_paths: options.ignore_paths.clone(),
            null_equals_missing: options.null_equals_missing,
        })
    }

    pub(super) fn is_ignored(&self, path: &[Segment<'_>]) -> bool {
        self.ignored.iter().any(|prefix| {
            path.len() >= prefix.len() && prefix.iter().zip(path).all(|(t, s)| s.matches(t))
        })
    }
}

#[derive(Debug, Clone, Copy)]
pub(super) enum Segment<'a> {
    Key(&'a str),
    Index(usize),
}

impl Segment<'_> {
    /// An index token selects one element; an empty index (`items[]`) selects all.
    fn matches(&self, token: &str) -> bool {
        match self {
            Segment::Key(k) => *k == token,
            Segment::Index(i) => token.is_empty() || token.parse() == Ok(*i),
        }
    }
}

/// `items[].sku`, or a JSON pointer when a field name needs one.
pub(super) fn display_path(path: &[Segment<'_>]) -> String {
    if path.is_empty() {
        return "$".to_string();
    }
    let has_index = path.iter().any(|s| matches!(s, Segment::Index(_)));
    let safe = path
        .iter()
        .all(|s| !matches!(s, Segment::Key(k) if !is_safe_segment(k)));
    if !has_index || !safe {
        let names: Vec<&str> = path
            .iter()
            .map(|s| match s {
                Segment::Key(k) => *k,
                Segment::Index(_) => "",
            })
            .collect();
        return build_canonical_path(&names);
    }
    let mut out = String::new();
    for segment in path {
        match segment {
            Segment::Key(k) => {
                if !out.is_empty() {
                    out.push('.');
                }
                out.push_str(k);
            }
            Segment::Index(_) => out.push_str("[]"),
        }
    }
    out
}

/// 64-bit folded-multiply hash over words. Not collision-resistant against an
/// attacker; the inputs are the user's own topics.
#[derive(Clone, Copy)]
struct FoldHasher(u64);

impl FoldHasher {
    #[inline]
    fn word(&mut self, word: u64) {
        let product = u128::from(self.0 ^ word) * 0x9E37_79B9_7F4A_7C15_u128;
        self.0 = (product as u64) ^ ((product >> 64) as u64) ^ 0xD6E8_FEB8_6659_FD93;
    }
}

trait ByteSink {
    fn tag(&mut self, tag: u64);
    fn bytes(&mut self, bytes: &[u8]);
}

impl ByteSink for FoldHasher {
    #[inline]
    fn tag(&mut self, tag: u64) {
        self.word(tag);
    }

    /// Length-prefixed, so neighbouring fields cannot run into each other.
    #[inline]
    fn bytes(&mut self, bytes: &[u8]) {
        self.word(bytes.len() as u64);
        let (chunks, rest) = bytes.as_chunks::<8>();
        for chunk in chunks {
            self.word(u64::from_le_bytes(*chunk));
        }
        if !rest.is_empty() {
            let mut word = [0u8; 8];
            word[..rest.len()].copy_from_slice(rest);
            self.word(u64::from_le_bytes(word));
        }
    }
}

impl ByteSink for Sha256 {
    fn tag(&mut self, tag: u64) {
        self.update(tag.to_le_bytes());
    }

    fn bytes(&mut self, bytes: &[u8]) {
        self.update((bytes.len() as u64).to_le_bytes());
        self.update(bytes);
    }
}

pub(super) fn mix(a: u64, b: u64) -> u64 {
    let mut hasher = FoldHasher(a);
    hasher.word(b);
    hasher.0
}

const TAG_NULL: u64 = 1;
const TAG_BOOL: u64 = 2;
const TAG_INTEGER: u64 = 3;
const TAG_FLOAT: u64 = 4;
const TAG_TEXT: u64 = 5;
const TAG_ARRAY: u64 = 6;
const TAG_OBJECT: u64 = 7;
const TAG_END: u64 = 8;
const TAG_RAW: u64 = 9;

fn write_number<S: ByteSink>(number: &serde_json::Number, sink: &mut S) {
    let integer = number
        .as_i64()
        .map(i128::from)
        .or_else(|| number.as_u64().map(i128::from))
        .or_else(|| {
            let float = number.as_f64()?;
            // Above 2^64 a float keeps its bit pattern; below, `2.0` equals `2`.
            (float.fract() == 0.0 && float.abs() < 18_446_744_073_709_551_616.0)
                .then_some(float as i128)
        });
    match integer {
        Some(value) => {
            sink.tag(TAG_INTEGER);
            sink.tag(value as u64);
            sink.tag((value >> 64) as u64);
        }
        None => {
            sink.tag(TAG_FLOAT);
            sink.tag(number.as_f64().unwrap_or(f64::NAN).to_bits());
        }
    }
}

type JsonMap = serde_json::Map<String, Value>;

/// Visits fields in name order, whatever order the map implementation keeps.
fn for_each_sorted<'a>(map: &'a JsonMap, mut visit: impl FnMut(&'a str, &'a Value)) {
    if map.keys().is_sorted() {
        map.iter().for_each(|(k, v)| visit(k, v));
    } else {
        let mut entries: Vec<_> = map.iter().collect();
        entries.sort_by_key(|(k, _)| *k);
        entries.into_iter().for_each(|(k, v)| visit(k, v));
    }
}

const TYPE_NULL: u8 = 1;
const TYPE_OBJECT: u8 = 2;
const TYPE_ARRAY: u8 = 4;
const TYPE_TEXT: u8 = 8;
const TYPE_NUMBER: u8 = 16;
const TYPE_BOOLEAN: u8 = 32;

fn type_bit(value: &Value) -> u8 {
    match value {
        Value::Null => TYPE_NULL,
        Value::Object(_) => TYPE_OBJECT,
        Value::Array(_) => TYPE_ARRAY,
        Value::String(_) => TYPE_TEXT,
        Value::Number(_) => TYPE_NUMBER,
        Value::Bool(_) => TYPE_BOOLEAN,
    }
}

pub(super) fn type_names(mask: u8) -> Vec<String> {
    [
        (TYPE_OBJECT, "object"),
        (TYPE_ARRAY, "array"),
        (TYPE_TEXT, "text"),
        (TYPE_NUMBER, "number"),
        (TYPE_BOOLEAN, "boolean"),
        (TYPE_NULL, "null"),
    ]
    .into_iter()
    .filter(|(bit, _)| mask & bit != 0)
    .map(|(_, name)| name.to_string())
    .collect()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ValueFingerprint {
    pub value: u64,
    pub shape: u32,
    pub is_json: bool,
}

struct ValueWalker<'a, 'o> {
    options: &'o CompiledCompareOptions,
    path: Vec<Segment<'a>>,
    value: FoldHasher,
    /// Order-independent sum over the distinct `(path, type)` pairs.
    shape: u64,
    /// Pairs already counted inside arrays, whose elements share paths.
    seen: HashSet<u64>,
}

impl<'a> ValueWalker<'a, '_> {
    fn count_shape(&mut self, path_hash: u64, value: &Value, in_array: bool) {
        let pair = mix(path_hash, u64::from(type_bit(value)));
        if !in_array || self.seen.insert(pair) {
            self.shape = self.shape.wrapping_add(pair);
        }
    }

    fn walk(&mut self, value: &'a Value, path_hash: u64, in_array: bool) {
        match value {
            Value::Null => self.value.tag(TAG_NULL),
            Value::Bool(b) => {
                self.value.tag(TAG_BOOL);
                self.value.tag(u64::from(*b));
            }
            Value::Number(n) => write_number(n, &mut self.value),
            Value::String(s) => {
                self.value.tag(TAG_TEXT);
                self.value.bytes(s.as_bytes());
            }
            Value::Array(items) => {
                self.value.tag(TAG_ARRAY);
                let element_hash = mix(path_hash, TAG_ARRAY);
                for (i, item) in items.iter().enumerate() {
                    self.path.push(Segment::Index(i));
                    if !self.options.is_ignored(&self.path) {
                        self.walk(item, element_hash, true);
                    }
                    self.path.pop();
                }
                self.value.tag(TAG_END);
            }
            Value::Object(map) => {
                self.value.tag(TAG_OBJECT);
                for_each_sorted(map, |key, child| {
                    self.path.push(Segment::Key(key));
                    if !self.options.is_ignored(&self.path) {
                        let mut name = FoldHasher(path_hash);
                        name.bytes(key.as_bytes());
                        self.count_shape(name.0, child, in_array);
                        if !(self.options.null_equals_missing && child.is_null()) {
                            self.value.bytes(key.as_bytes());
                            self.walk(child, name.0, in_array);
                        }
                    }
                    self.path.pop();
                });
                self.value.tag(TAG_END);
            }
        }
    }
}

const ROOT_PATH: u64 = 0x7C15;

/// Fingerprint of a record value. `json` is the decoded form; without one the
/// raw bytes are compared.
pub fn fingerprint_value(
    json: Option<&Value>,
    raw: &[u8],
    options: &CompiledCompareOptions,
) -> ValueFingerprint {
    let Some(json) = json else {
        let mut hasher = FoldHasher(TAG_RAW);
        hasher.bytes(raw);
        return ValueFingerprint {
            value: hasher.0,
            shape: 0,
            is_json: false,
        };
    };
    let mut walker = ValueWalker {
        options,
        path: Vec::new(),
        value: FoldHasher(TAG_OBJECT),
        shape: 0,
        seen: HashSet::new(),
    };
    walker.count_shape(ROOT_PATH, json, false);
    walker.walk(json, ROOT_PATH, false);
    ValueFingerprint {
        value: walker.value.0,
        // Truncated: a collision only turns "structure differs" into "value differs".
        shape: walker.shape as u32,
        is_json: true,
    }
}

fn write_canonical(value: &Value, sink: &mut Sha256) {
    match value {
        Value::Null => sink.tag(TAG_NULL),
        Value::Bool(b) => {
            sink.tag(TAG_BOOL);
            sink.tag(u64::from(*b));
        }
        Value::Number(n) => write_number(n, sink),
        Value::String(s) => {
            sink.tag(TAG_TEXT);
            sink.bytes(s.as_bytes());
        }
        Value::Array(items) => {
            sink.tag(TAG_ARRAY);
            items.iter().for_each(|item| write_canonical(item, sink));
            sink.tag(TAG_END);
        }
        Value::Object(map) => {
            sink.tag(TAG_OBJECT);
            for_each_sorted(map, |key, child| {
                sink.bytes(key.as_bytes());
                write_canonical(child, sink);
            });
            sink.tag(TAG_END);
        }
    }
}

/// Fingerprint of a record key. `decoded` is set only for a schema-encoded key.
pub fn fingerprint_key(decoded: Option<&Value>, raw: &[u8]) -> KeyFingerprint {
    let mut sink = Sha256::new();
    let parsed;
    let json = match decoded {
        Some(value) => Some(value),
        None if matches!(raw.trim_ascii_start().first(), Some(b'{' | b'[')) => {
            parsed = serde_json::from_slice::<Value>(raw).ok();
            parsed.as_ref()
        }
        None => None,
    };
    match json {
        Some(container @ (Value::Object(_) | Value::Array(_))) => {
            write_canonical(container, &mut sink)
        }
        Some(Value::String(text)) => sink.update(text.as_bytes()),
        Some(scalar) => sink.update(scalar.to_string().as_bytes()),
        // Text and its UTF-8 bytes are the same input, so no separate case.
        None => sink.update(raw),
    }
    let mut fingerprint = [0u8; 16];
    fingerprint.copy_from_slice(&sink.finalize()[..16]);
    fingerprint
}

/// The observed structure of a value: field path to the types seen there.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Shape {
    pub(super) fields: BTreeMap<Vec<ShapeSegment>, u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(super) enum ShapeSegment {
    Key(String),
    Element,
}

impl Shape {
    fn collect(value: &Value, options: &CompiledCompareOptions) -> Self {
        let mut shape = Self::default();
        shape.fields.insert(Vec::new(), type_bit(value));
        shape.add(value, options, &mut Vec::new());
        shape
    }

    fn add<'a>(
        &mut self,
        value: &'a Value,
        options: &CompiledCompareOptions,
        path: &mut Vec<Segment<'a>>,
    ) {
        match value {
            Value::Array(items) => {
                for (i, item) in items.iter().enumerate() {
                    path.push(Segment::Index(i));
                    if !options.is_ignored(path) {
                        self.add(item, options, path);
                    }
                    path.pop();
                }
            }
            Value::Object(map) => {
                for (key, child) in map {
                    path.push(Segment::Key(key));
                    if !options.is_ignored(path) {
                        let owned = path
                            .iter()
                            .map(|s| match s {
                                Segment::Key(k) => ShapeSegment::Key((*k).to_string()),
                                Segment::Index(_) => ShapeSegment::Element,
                            })
                            .collect();
                        *self.fields.entry(owned).or_default() |= type_bit(child);
                        self.add(child, options, path);
                    }
                    path.pop();
                }
            }
            _ => {}
        }
    }

    /// Whether two structures are the same. `null` has no type, so it is
    /// compatible with every type and says nothing about fields below it.
    pub fn is_compatible(&self, other: &Self, null_equals_missing: bool) -> bool {
        self.covers(other, null_equals_missing) && other.covers(self, null_equals_missing)
    }

    fn covers(&self, other: &Self, null_equals_missing: bool) -> bool {
        other
            .fields
            .iter()
            .all(|(path, types)| match self.fields.get(path) {
                Some(own) => {
                    let (own, types) = (own & !TYPE_NULL, types & !TYPE_NULL);
                    own == types || own == 0 || types == 0
                }
                None => {
                    (null_equals_missing && *types == TYPE_NULL)
                        || (0..path.len())
                            .rev()
                            .any(|len| self.fields.get(&path[..len]) == Some(&TYPE_NULL))
                }
            })
    }
}

pub(super) fn display_shape_path(path: &[ShapeSegment]) -> String {
    let borrowed: Vec<Segment<'_>> = path
        .iter()
        .map(|s| match s {
            ShapeSegment::Key(k) => Segment::Key(k),
            ShapeSegment::Element => Segment::Index(0),
        })
        .collect();
    display_path(&borrowed)
}

#[derive(Default)]
struct RegistryState {
    shapes: HashMap<u32, Shape>,
    stored_paths: usize,
}

/// The distinct structures seen, bounded in number and size.
pub struct ShapeRegistry {
    state: Mutex<RegistryState>,
    full: AtomicBool,
    max_shapes: usize,
}

impl Default for ShapeRegistry {
    fn default() -> Self {
        Self::with_limit(MAX_SHAPES)
    }
}

impl ShapeRegistry {
    pub fn with_limit(max_shapes: usize) -> Self {
        Self {
            state: Mutex::default(),
            full: AtomicBool::new(false),
            max_shapes,
        }
    }

    /// Whether a structure had to be left out.
    pub fn is_full(&self) -> bool {
        self.full.load(Ordering::Relaxed)
    }

    /// Stores the structure behind `fingerprint`; call once per unseen fingerprint.
    pub fn register(
        &self,
        fingerprint: ValueFingerprint,
        json: &Value,
        options: &CompiledCompareOptions,
    ) {
        if self.is_full() {
            return;
        }
        let mut state = self.lock();
        if state.shapes.contains_key(&fingerprint.shape) {
            return;
        }
        let shape = Shape::collect(json, options);
        if state.shapes.len() >= self.max_shapes
            || state.stored_paths + shape.fields.len() > MAX_STORED_PATHS
        {
            self.full.store(true, Ordering::Relaxed);
            return;
        }
        state.stored_paths += shape.fields.len();
        state.shapes.insert(fingerprint.shape, shape);
    }

    pub fn snapshot(&self) -> HashMap<u32, Shape> {
        self.lock().shapes.clone()
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, RegistryState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn options(ignore: &[&str], null_equals_missing: bool) -> CompiledCompareOptions {
        CompiledCompareOptions::compile(&CompareOptions {
            ignore_paths: ignore.iter().map(|s| s.to_string()).collect(),
            null_equals_missing,
        })
        .unwrap()
    }

    fn fp(value: &Value, options: &CompiledCompareOptions) -> ValueFingerprint {
        fingerprint_value(Some(value), b"", options)
    }

    fn text(raw: &str) -> Value {
        serde_json::from_str(raw).unwrap()
    }

    fn compatible(a: &Value, b: &Value, options: &CompiledCompareOptions) -> bool {
        Shape::collect(a, options)
            .is_compatible(&Shape::collect(b, options), options.null_equals_missing)
    }

    #[test]
    fn invalid_ignore_paths_are_named() {
        let paths = ["a.b", "$", "", "items[].sku", "/x/y"].map(String::from);
        assert_eq!(invalid_ignore_paths(&paths), vec!["$", ""]);
        assert!(CompiledCompareOptions::compile(&CompareOptions {
            ignore_paths: vec!["$".into()],
            null_equals_missing: false,
        })
        .is_err());
    }

    #[test]
    fn field_order_whitespace_and_number_notation_do_not_matter() {
        let o = options(&[], false);
        let a = text(r#"{"a":1,"b":2.0}"#);
        let b = text(r#"{ "b": 2, "a": 1 }"#);
        assert_eq!(fp(&a, &o), fp(&b, &o));
        assert_ne!(fp(&json!({"a":1.5}), &o), fp(&json!({"a":1}), &o));
        assert_eq!(
            fp(&json!(-0.0), &o).value,
            fp(&json!(0), &o).value,
            "negative zero"
        );
        assert_ne!(fp(&json!(u64::MAX), &o), fp(&json!(-1), &o));
    }

    #[test]
    fn array_order_is_a_value_difference_only() {
        let o = options(&[], false);
        let a = fp(&json!({"tags":["x","y"]}), &o);
        let b = fp(&json!({"tags":["y","x"]}), &o);
        assert_ne!(a.value, b.value);
        assert_eq!(a.shape, b.shape);
    }

    #[test]
    fn neighbouring_fields_do_not_run_together() {
        let o = options(&[], false);
        assert_ne!(
            fp(&json!([["a"], "b"]), &o).value,
            fp(&json!([["a", "b"]]), &o).value
        );
        assert_ne!(
            fp(&json!({"ab":"c"}), &o).value,
            fp(&json!({"a":"bc"}), &o).value
        );
    }

    #[test]
    fn raw_values_compare_by_bytes() {
        let o = options(&[], false);
        let a = fingerprint_value(None, b"plain", &o);
        assert_eq!(a, fingerprint_value(None, b"plain", &o));
        assert_ne!(a.value, fingerprint_value(None, b"plain ", &o).value);
        assert!(!a.is_json);
    }

    #[test]
    fn structure_differs_by_field_and_type_but_not_by_null() {
        let o = options(&[], false);
        assert!(!compatible(
            &json!({"id":1,"legacy":"x"}),
            &json!({"id":1}),
            &o
        ));
        assert!(!compatible(
            &json!({"amount":"12.50"}),
            &json!({"amount":12.5}),
            &o
        ));
        assert!(compatible(
            &json!({"note":null}),
            &json!({"note":"hello"}),
            &o
        ));
        assert!(compatible(
            &json!({"ref":null}),
            &json!({"ref":{"id":1}}),
            &o
        ));
        assert!(!compatible(
            &json!({"id":1}),
            &json!({"id":1,"note":null}),
            &o
        ));
        assert!(!compatible(&json!([]), &json!({}), &o));
        assert!(!compatible(
            &json!({"i":[{"a":1}]}),
            &json!({"i":[{"b":1}]}),
            &o
        ));
        assert!(compatible(
            &json!({"i":[{"a":1},{"a":2}]}),
            &json!({"i":[{"a":3}]}),
            &o
        ));
    }

    #[test]
    fn same_structure_has_the_same_shape_fingerprint() {
        let o = options(&[], false);
        let one = fp(&json!({"i":[{"a":1}]}), &o);
        let many = fp(&json!({"i":[{"a":1},{"a":2},{"a":3}]}), &o);
        assert_eq!(one.shape, many.shape);
        assert_ne!(one.shape, fp(&json!({"i":[{"a":"1"}]}), &o).shape);
    }

    #[test]
    fn ignored_paths_take_no_part_including_everything_below() {
        let o = options(&["producedAt", "meta", "items[].ts", "list[1]"], false);
        let a = json!({"id":1,"producedAt":5,"meta":{"x":1},"items":[{"ts":1,"s":2}],"list":[1,2]});
        let b = json!({"id":1,"items":[{"ts":"9","s":2}],"list":[1,3]});
        assert_eq!(fp(&a, &o), fp(&b, &o));
        assert_ne!(fp(&a, &options(&["producedAt"], false)), fp(&b, &o));
        assert_ne!(
            fp(&json!({"metadata":1}), &o).value,
            fp(&json!({}), &o).value,
            "a prefix matches whole segments only"
        );
    }

    #[test]
    fn null_and_missing_follow_the_option() {
        let (a, b) = (json!({"id":1}), json!({"id":1,"note":null}));
        let off = options(&[], false);
        assert_ne!(fp(&a, &off).value, fp(&b, &off).value);
        assert!(!compatible(&a, &b, &off));
        let on = options(&[], true);
        assert_eq!(fp(&a, &on).value, fp(&b, &on).value);
        assert!(compatible(&a, &b, &on));
        assert_ne!(
            fp(&json!([1, null]), &on).value,
            fp(&json!([1]), &on).value,
            "an array element is not a field"
        );
    }

    #[test]
    fn avro_record_equals_the_same_json_text() {
        use apache_avro::{from_avro_datum, to_avro_datum, types::Value as Avro, Schema};
        let schema = Schema::parse_str(
            r#"{"type":"record","name":"R","fields":[
                {"name":"id","type":"long"},
                {"name":"name","type":["null","string"],"default":null},
                {"name":"note","type":["null","string"],"default":null},
                {"name":"tags","type":{"type":"array","items":"string"}}]}"#,
        )
        .unwrap();
        let some = |s: &str| Avro::Union(1, Box::new(Avro::String(s.into())));
        let record = Avro::Record(vec![
            ("id".into(), Avro::Long(7)),
            ("name".into(), some("x")),
            ("note".into(), Avro::Union(0, Box::new(Avro::Null))),
            ("tags".into(), Avro::Array(vec![Avro::String("t".into())])),
        ]);
        let bytes = to_avro_datum(&schema, record).unwrap();
        let decoded = from_avro_datum(&schema, &mut bytes.as_slice(), None).unwrap();
        let mut names = HashMap::new();
        crate::avro_utils::extract_named_schemas(&schema, &mut names);
        let json = crate::avro_utils::convert_avro_value(&decoded, Some(&schema), &names).unwrap();

        let full = text(r#"{"tags":["t"],"name":"x","note":null,"id":7}"#);
        let omitted = text(r#"{"tags":["t"],"name":"x","id":7}"#);
        let off = options(&[], false);
        assert_eq!(fp(&json, &off), fp(&full, &off));
        assert_ne!(fp(&json, &off).value, fp(&omitted, &off).value);
        let on = options(&[], true);
        assert_eq!(fp(&json, &on).value, fp(&omitted, &on).value);
    }

    #[test]
    fn keys_match_across_formats() {
        let plain = fingerprint_key(None, b"4711");
        assert_eq!(plain, fingerprint_key(Some(&json!("4711")), b"\0avro"));
        assert_eq!(plain, fingerprint_key(Some(&json!(4711)), b"\0avro"));
        let a = fingerprint_key(None, br#"{"tenant":"t1","id":5}"#);
        assert_eq!(a, fingerprint_key(None, br#" {"id":5, "tenant":"t1"}"#));
        assert_eq!(
            a,
            fingerprint_key(Some(&json!({"id":5,"tenant":"t1"})), b"\0avro")
        );
        assert_ne!(
            fingerprint_key(None, &[0xff]),
            fingerprint_key(None, &[0xfe])
        );
        assert_ne!(plain, fingerprint_key(None, b"4712"));
    }

    #[test]
    fn registry_deduplicates_caps_and_is_thread_safe() {
        let o = options(&[], false);
        let registry = ShapeRegistry::with_limit(2);
        std::thread::scope(|s| {
            for _ in 0..4 {
                s.spawn(|| {
                    for v in [json!({"a":1}), json!({"a":2}), json!({"b":1})] {
                        registry.register(fp(&v, &o), &v, &o);
                    }
                });
            }
        });
        assert_eq!(registry.snapshot().len(), 2);
        assert!(!registry.is_full());
        let third = json!({"c":1});
        registry.register(fp(&third, &o), &third, &o);
        assert!(registry.is_full());
        assert_eq!(registry.snapshot().len(), 2);
    }

    #[test]
    fn display_paths_can_be_used_as_ignore_paths() {
        let path = [
            Segment::Key("items"),
            Segment::Index(3),
            Segment::Key("sku"),
        ];
        assert_eq!(display_path(&path), "items[].sku");
        assert!(options(&["items[].sku"], false).is_ignored(&path));
        let odd = [Segment::Key("a.b"), Segment::Index(3), Segment::Key("c")];
        assert!(options(&[&display_path(&odd)], false).is_ignored(&odd));
        assert_eq!(display_path(&[]), "$");
    }

    #[test]
    #[ignore = "benchmark: cargo test --release -p kafkalyzer-core -- --ignored --nocapture"]
    fn topic_compare_fingerprint_benchmark() {
        let doc: Value = (0..25)
            .map(|i| {
                (
                    format!("field{i}"),
                    json!({"id": i, "n": format!("value-{i}")}),
                )
            })
            .collect::<JsonMap>()
            .into();
        let o = options(&[], false);
        let start = std::time::Instant::now();
        let mut sum = 0u64;
        for _ in 0..1_000_000 {
            sum = sum.wrapping_add(fp(std::hint::black_box(&doc), &o).value);
        }
        println!(
            "{:.0} values/s ({sum})",
            1e6 / start.elapsed().as_secs_f64()
        );
    }
}
