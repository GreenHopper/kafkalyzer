use super::fingerprint::{display_path, CompiledCompareOptions, Segment};
use super::report::{DifferenceClass, SampleCandidate, SequenceReason, TopicComparisonReport};
use super::table::Side;
use crate::json_diff::{diff_json, DiffKind, DiffOptions, DiffOutcome};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeSet, HashMap};

pub const MAX_SAMPLE_KEY_CHARS: usize = 512;
pub const MAX_SAMPLE_PREVIEW_CHARS: usize = 4_000;
pub const MAX_SAMPLE_DIFFS: usize = 50;
const MAX_DIFF_VALUE_CHARS: usize = 500;
const MAX_FREQUENT_FIELDS: usize = 20;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SampleRecordState {
    Loaded,
    /// Removed by compaction or retention since the scan.
    Gone,
    /// Not read, because the comparison was cancelled or reading failed.
    #[default]
    NotLoaded,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct SampleRecord {
    pub partition: i32,
    pub offset: i64,
    pub timestamp_ms: i64,
    /// Records of this key read on this side.
    pub record_count: i64,
    pub is_tombstone: bool,
    pub state: SampleRecordState,
    /// Shortened value; set where no field differences are listed.
    pub preview: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FieldDifferenceKind {
    OnlyInA,
    OnlyInB,
    #[default]
    Changed,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct FieldDifference {
    pub path: String,
    pub kind: FieldDifferenceKind,
    pub value_a: Option<String>,
    pub value_b: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct ComparisonSample {
    pub class: DifferenceClass,
    pub reason: Option<SequenceReason>,
    /// `None` when no record of the key could be loaded.
    pub key: Option<String>,
    /// The full key is longer than `key`, or it is not text.
    pub key_is_shortened: bool,
    pub record_a: Option<SampleRecord>,
    pub record_b: Option<SampleRecord>,
    pub differences: Vec<FieldDifference>,
    pub differences_total: i64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct FrequentField {
    pub path: String,
    pub samples: i64,
}

/// One record read back for a sample.
#[derive(Debug, Clone, PartialEq)]
pub struct LoadedRecord {
    pub key_text: Option<String>,
    pub key_is_text: bool,
    pub json: Option<Value>,
    /// Text of a value without a JSON form.
    pub text: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Default)]
pub enum SampleLoad {
    Loaded(LoadedRecord),
    Gone,
    #[default]
    NotLoaded,
}

fn shorten(text: &str, max_chars: usize) -> (String, bool) {
    match text.char_indices().nth(max_chars) {
        Some((end, _)) => (format!("{}…", &text[..end]), true),
        None => (text.to_string(), false),
    }
}

fn sample_record(
    candidate: &SampleCandidate,
    side: Side,
    load: &SampleLoad,
) -> Option<SampleRecord> {
    let state = &candidate.states[side.index()];
    state.is_seen().then(|| SampleRecord {
        partition: state.partition(),
        offset: state.offset(),
        timestamp_ms: state.timestamp_ms(),
        record_count: i64::from(state.count()),
        is_tombstone: state.is_tombstone(),
        state: match load {
            SampleLoad::Loaded(_) => SampleRecordState::Loaded,
            SampleLoad::Gone => SampleRecordState::Gone,
            SampleLoad::NotLoaded => SampleRecordState::NotLoaded,
        },
        preview: None,
    })
}

fn value_text(record: &LoadedRecord) -> Option<String> {
    match &record.json {
        Some(json) => Some(json.to_string()),
        None => record.text.clone(),
    }
}

fn without_null_fields(value: &Value) -> Value {
    match value {
        Value::Object(map) => map
            .iter()
            .filter(|(_, v)| !v.is_null())
            .map(|(k, v)| (k.clone(), without_null_fields(v)))
            .collect(),
        Value::Array(items) => items.iter().map(without_null_fields).collect(),
        other => other.clone(),
    }
}

/// Resolves which segments are array positions by following the documents.
fn typed_segments<'a>(segments: &'a [String], a: &Value, b: &Value) -> Vec<Segment<'a>> {
    let mut cursors = [Some(a), Some(b)];
    segments
        .iter()
        .map(|segment| {
            let index = segment.parse::<usize>().ok();
            let is_array = cursors.iter().flatten().any(|v| v.is_array());
            for cursor in &mut cursors {
                *cursor = cursor.and_then(|v| match v {
                    Value::Array(items) => items.get(index?),
                    Value::Object(map) => map.get(segment),
                    _ => None,
                });
            }
            match index {
                Some(i) if is_array => Segment::Index(i),
                _ => Segment::Key(segment),
            }
        })
        .collect()
}

fn json_differences(
    a: &Value,
    b: &Value,
    options: &CompiledCompareOptions,
) -> Vec<FieldDifference> {
    let cleaned;
    let (a, b) = if options.null_equals_missing {
        cleaned = (without_null_fields(a), without_null_fields(b));
        (&cleaned.0, &cleaned.1)
    } else {
        (a, b)
    };
    let outcome = diff_json(&a.to_string(), &b.to_string(), &DiffOptions::default());
    let DiffOutcome::Diff { entries, .. } = outcome else {
        return Vec::new();
    };
    entries
        .into_iter()
        .filter_map(|entry| {
            let segments = typed_segments(&entry.segments, a, b);
            if options.is_ignored(&segments) {
                return None;
            }
            let shorten_value = |v: Option<String>| v.map(|v| shorten(&v, MAX_DIFF_VALUE_CHARS).0);
            Some(FieldDifference {
                path: display_path(&segments),
                kind: match entry.kind {
                    DiffKind::Added => FieldDifferenceKind::OnlyInB,
                    DiffKind::Removed => FieldDifferenceKind::OnlyInA,
                    DiffKind::Changed => FieldDifferenceKind::Changed,
                },
                value_a: shorten_value(entry.old),
                value_b: shorten_value(entry.new),
            })
        })
        .collect()
}

/// Builds one sample from the key state and the records read back for it.
pub fn build_sample(
    candidate: &SampleCandidate,
    loads: &[SampleLoad; 2],
    options: &CompiledCompareOptions,
) -> ComparisonSample {
    let loaded = loads.each_ref().map(|load| match load {
        SampleLoad::Loaded(record) => Some(record),
        _ => None,
    });
    let key_source = loaded
        .iter()
        .flatten()
        .find_map(|r| r.key_text.as_ref().map(|t| (t, r.key_is_text)));
    let (key, key_is_shortened) = match key_source {
        Some((text, is_text)) => {
            let (text, cut) = shorten(text, MAX_SAMPLE_KEY_CHARS);
            (Some(text), cut || !is_text)
        }
        None => (None, false),
    };
    let mut sample = ComparisonSample {
        class: candidate.class,
        reason: candidate.reason,
        key,
        key_is_shortened,
        record_a: sample_record(candidate, Side::A, &loads[0]),
        record_b: sample_record(candidate, Side::B, &loads[1]),
        ..Default::default()
    };
    let has_field_diff = matches!(
        candidate.class,
        DifferenceClass::StructureDiffers | DifferenceClass::ValueDiffers
    );
    if let ([Some(a), Some(b)], true) = (loaded, has_field_diff) {
        if let (Some(json_a), Some(json_b)) = (&a.json, &b.json) {
            let mut differences = json_differences(json_a, json_b, options);
            sample.differences_total = differences.len() as i64;
            differences.truncate(MAX_SAMPLE_DIFFS);
            sample.differences = differences;
            return sample;
        }
    }
    for (record, loaded) in [
        (&mut sample.record_a, loaded[0]),
        (&mut sample.record_b, loaded[1]),
    ] {
        if let (Some(record), Some(text)) = (record, loaded.and_then(value_text)) {
            record.preview = Some(shorten(&text, MAX_SAMPLE_PREVIEW_CHARS).0);
        }
    }
    sample
}

/// Adds the samples and the fields that differ most often among them.
pub fn attach_samples(report: &mut TopicComparisonReport, samples: Vec<ComparisonSample>) {
    let mut per_path: HashMap<&str, i64> = HashMap::new();
    let mut compared = 0;
    for sample in samples.iter().filter(|s| !s.differences.is_empty()) {
        compared += 1;
        let paths: BTreeSet<&str> = sample.differences.iter().map(|d| d.path.as_str()).collect();
        for path in paths {
            *per_path.entry(path).or_default() += 1;
        }
    }
    let mut fields: Vec<FrequentField> = per_path
        .into_iter()
        .map(|(path, samples)| FrequentField {
            path: path.to_string(),
            samples,
        })
        .collect();
    fields.sort_by(|a, b| b.samples.cmp(&a.samples).then_with(|| a.path.cmp(&b.path)));
    fields.truncate(MAX_FREQUENT_FIELDS);
    report.frequent_fields = fields;
    report.compared_samples = compared;
    report.samples = samples;
}

#[cfg(test)]
mod tests {
    use super::super::fingerprint::{CompareOptions, ValueFingerprint};
    use super::super::table::{KeyTable, RecordFacts};
    use super::*;
    use serde_json::json;

    fn options(ignore: &[&str], null_equals_missing: bool) -> CompiledCompareOptions {
        CompiledCompareOptions::compile(&CompareOptions {
            ignore_paths: ignore.iter().map(|s| s.to_string()).collect(),
            null_equals_missing,
        })
        .unwrap()
    }

    fn candidate(class: DifferenceClass, sides: &[Side]) -> SampleCandidate {
        let table = KeyTable::with_limit(1);
        for side in sides {
            table.record(
                *side,
                &[0; 16],
                &RecordFacts {
                    partition: 1,
                    offset: 42,
                    timestamp_ms: 7,
                    value: Some(ValueFingerprint {
                        value: 1,
                        shape: 1,
                        is_json: true,
                    }),
                },
            );
        }
        let mut states = Default::default();
        table.for_each(|_, s| states = *s);
        SampleCandidate {
            class,
            reason: None,
            states,
        }
    }

    fn loaded(key: &str, json: Value) -> SampleLoad {
        SampleLoad::Loaded(LoadedRecord {
            key_text: Some(key.into()),
            key_is_text: true,
            json: Some(json),
            text: None,
        })
    }

    const BOTH: &[Side] = &[Side::A, Side::B];

    #[test]
    fn value_difference_lists_fields_with_both_values() {
        let sample = build_sample(
            &candidate(DifferenceClass::ValueDiffers, BOTH),
            &[
                loaded("k", json!({"s":"OPEN","items":[{"q":1}],"ts":1})),
                loaded("k", json!({"s":"CLOSED","items":[{"q":2}],"ts":2})),
            ],
            &options(&["ts"], false),
        );
        let paths: Vec<_> = sample.differences.iter().map(|d| d.path.as_str()).collect();
        assert_eq!(paths, ["items[].q", "s"]);
        assert_eq!(sample.differences[1].value_a.as_deref(), Some("\"OPEN\""));
        assert_eq!(sample.differences[1].value_b.as_deref(), Some("\"CLOSED\""));
        assert_eq!(sample.key.as_deref(), Some("k"));
        assert_eq!(sample.record_a.as_ref().unwrap().offset, 42);
    }

    #[test]
    fn null_fields_are_not_listed_when_they_equal_missing_ones() {
        let loads = [
            loaded("k", json!({"a":1,"n":null})),
            loaded("k", json!({"a":2})),
        ];
        let c = candidate(DifferenceClass::ValueDiffers, BOTH);
        let on = build_sample(&c, &loads, &options(&[], true));
        assert_eq!(on.differences.len(), 1);
        let off = build_sample(&c, &loads, &options(&[], false));
        assert_eq!(off.differences.len(), 2);
    }

    #[test]
    fn one_sided_sample_has_a_shortened_preview() {
        let sample = build_sample(
            &candidate(DifferenceClass::OnlyInA, &[Side::A]),
            &[
                loaded(&"k".repeat(600), json!({"t": "x".repeat(5_000)})),
                SampleLoad::NotLoaded,
            ],
            &options(&[], false),
        );
        let preview = sample.record_a.unwrap().preview.unwrap();
        assert_eq!(preview.chars().count(), MAX_SAMPLE_PREVIEW_CHARS + 1);
        assert!(sample.key_is_shortened);
        assert_eq!(sample.record_b, None);
    }

    #[test]
    fn a_gone_record_keeps_its_location() {
        let sample = build_sample(
            &candidate(DifferenceClass::ValueDiffers, BOTH),
            &[SampleLoad::Gone, loaded("k", json!({"a":1}))],
            &options(&[], false),
        );
        let gone = sample.record_a.unwrap();
        assert_eq!((gone.partition, gone.offset), (1, 42));
        assert_eq!(gone.state, SampleRecordState::Gone);
        assert!(sample.differences.is_empty());
        assert_eq!(
            sample.record_b.unwrap().preview.as_deref(),
            Some(r#"{"a":1}"#)
        );
    }

    #[test]
    fn frequent_fields_are_counted_once_per_sample() {
        let c = candidate(DifferenceClass::ValueDiffers, BOTH);
        let o = options(&[], false);
        let sample = |a: Value, b: Value| build_sample(&c, &[loaded("k", a), loaded("k", b)], &o);
        let mut report = TopicComparisonReport::default();
        attach_samples(
            &mut report,
            vec![
                sample(json!({"p":1,"q":[1,1]}), json!({"p":2,"q":[2,2]})),
                sample(json!({"p":1}), json!({"p":3})),
            ],
        );
        assert_eq!(report.compared_samples, 2);
        assert_eq!(
            report.frequent_fields,
            [("p", 2), ("q[]", 1)].map(|(path, samples)| FrequentField {
                path: path.into(),
                samples
            })
        );
    }
}
