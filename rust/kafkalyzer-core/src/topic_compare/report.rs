use super::fingerprint::{
    display_shape_path, type_names, KeyFingerprint, Shape, ShapeRegistry, ShapeSegment, MAX_SHAPES,
};
use super::samples::{ComparisonSample, FrequentField};
use super::table::{KeyState, KeyTable, KeylessState, PartitionState, Side};
use crate::analysis_scope::UnreadablePartition;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, BinaryHeap, HashMap};

pub const MAX_SAMPLES_PER_CLASS: usize = 100;
pub const MAX_LISTED_STRUCTURE_FIELDS: usize = 500;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ComparisonDepth {
    #[default]
    LatestPerKey,
    SequencePerKey,
}

#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Serialize, Deserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum DifferenceClass {
    #[default]
    OnlyInA,
    OnlyInB,
    StructureDiffers,
    ValueDiffers,
    SequenceDiffers,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SequenceReason {
    CountDiffers,
    OrderDiffers,
    EarlierRecordDiffers,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct ClassCounts {
    pub equal: i64,
    pub only_in_a: i64,
    pub only_in_b: i64,
    pub structure_differs: i64,
    pub value_differs: i64,
    pub sequence_differs: i64,
}

impl ClassCounts {
    pub fn differing(&self) -> i64 {
        self.only_in_a
            + self.only_in_b
            + self.structure_differs
            + self.value_differs
            + self.sequence_differs
    }

    fn count(&mut self, class: DifferenceClass) {
        let slot = match class {
            DifferenceClass::OnlyInA => &mut self.only_in_a,
            DifferenceClass::OnlyInB => &mut self.only_in_b,
            DifferenceClass::StructureDiffers => &mut self.structure_differs,
            DifferenceClass::ValueDiffers => &mut self.value_differs,
            DifferenceClass::SequenceDiffers => &mut self.sequence_differs,
        };
        *slot += 1;
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct SequenceReasonCounts {
    pub count_differs: i64,
    pub order_differs: i64,
    pub earlier_record_differs: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StructureDifferenceKind {
    #[default]
    OnlyInA,
    OnlyInB,
    TypeDiffers,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct StructureField {
    pub path: String,
    pub kind: StructureDifferenceKind,
    pub keys_a: i64,
    pub keys_b: i64,
    pub types_a: Vec<String>,
    pub types_b: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct StructureSummary {
    pub fields: Vec<StructureField>,
    /// Number of differing fields, also when `fields` is shortened.
    pub total: i64,
    /// `false` when some structures were not recorded.
    pub complete: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PartitionSequenceResult {
    Same,
    Differs,
    #[default]
    Unknown,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct PartitionSequence {
    pub partition: i32,
    pub result: PartitionSequenceResult,
    pub records_a: i64,
    pub records_b: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CompactionRisk {
    /// The topic is not compacted.
    NotCompacted,
    /// The window lies in the range the broker does not compact yet.
    WithinLag,
    BeyondLag,
    NoStartMoment,
    LagUnknown,
    #[default]
    PolicyUnknown,
}

/// Can compaction have removed records from the compared range?
pub fn compaction_risk(
    cleanup_policy: Option<&str>,
    min_compaction_lag_ms: Option<i64>,
    window_start_ms: Option<i64>,
    now_ms: i64,
) -> CompactionRisk {
    match (cleanup_policy, window_start_ms, min_compaction_lag_ms) {
        (None, _, _) => CompactionRisk::PolicyUnknown,
        (Some(policy), _, _) if !policy.contains("compact") => CompactionRisk::NotCompacted,
        (_, None, _) => CompactionRisk::NoStartMoment,
        (_, _, None) => CompactionRisk::LagUnknown,
        (_, Some(start), Some(lag)) if start >= now_ms.saturating_sub(lag) => {
            CompactionRisk::WithinLag
        }
        _ => CompactionRisk::BeyondLag,
    }
}

/// Topics whose newest records are further apart are not at the same point in time.
const MAX_NEWEST_GAP_MS: i64 = 24 * 60 * 60 * 1000;

/// The side that stopped being written so much earlier than the other one that
/// comparing them says little. `newest_ms` is the newest record per side.
///
/// Records after `window_end_ms` do not count: up to that moment both topics can
/// be complete.
pub fn outdated_side(
    newest_ms: [Option<i64>; 2],
    window_start_ms: Option<i64>,
    window_end_ms: Option<i64>,
) -> Option<Side> {
    let [a, b] = newest_ms.map(|t| t.map(|t| window_end_ms.map_or(t, |end| t.min(end))));
    let (a, b) = (a?, b?);
    let (side, older, newer) = if a < b {
        (Side::A, a, b)
    } else {
        (Side::B, b, a)
    };
    let is_before_window = window_start_ms.is_some_and(|start| older < start && newer >= start);
    (is_before_window || newer.saturating_sub(older) > MAX_NEWEST_GAP_MS).then_some(side)
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct ComparisonSideSummary {
    pub topic: String,
    pub cluster_name: String,
    pub partition_count: i32,
    pub records_read: i64,
    pub records_without_key: i64,
    pub undecoded_values: i64,
    pub undecoded_keys: i64,
    pub untracked_records: i64,
    /// Keys whose record order cannot be verified on this side.
    pub order_not_verifiable_keys: i64,
    pub oldest_timestamp_ms: Option<i64>,
    /// Newest record read, or of the whole topic when none was in the range.
    pub newest_timestamp_ms: Option<i64>,
    pub cleanup_policy: Option<String>,
    pub min_compaction_lag_ms: Option<i64>,
    pub compaction_risk: CompactionRisk,
    pub unreadable: Vec<UnreadablePartition>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ComparisonLimitKind {
    #[default]
    TrackedKeys,
    Structures,
    SamplesPerClass,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct ComparisonLimit {
    pub kind: ComparisonLimitKind,
    pub limit: i64,
    pub reached: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ComparisonVerdict {
    Identical,
    /// Every key has the same sequence, but partitions interleave keys differently.
    SamePerKeyOnly,
    /// Nothing differs in what was compared, but not everything was compared.
    #[default]
    NoDifferencesFound,
    Differences,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct TopicComparisonReport {
    pub side_a: ComparisonSideSummary,
    pub side_b: ComparisonSideSummary,
    pub depth: ComparisonDepth,
    pub ignore_paths: Vec<String>,
    pub null_equals_missing: bool,
    pub start_timestamp_ms: Option<i64>,
    pub end_timestamp_ms: Option<i64>,
    pub scan_started_at_ms: i64,
    pub duration_ms: i64,
    pub cancelled: bool,
    /// The side that is too far behind the other one for a meaningful result.
    pub outdated_side: Option<Side>,
    pub verdict: ComparisonVerdict,
    pub counts: ClassCounts,
    pub sequence_reasons: SequenceReasonCounts,
    pub structure: StructureSummary,
    /// `None` when the check is not possible or not part of the depth.
    pub partition_sequences: Option<Vec<PartitionSequence>>,
    /// `None` when unknown or not part of the depth.
    pub records_without_key_same: Option<bool>,
    pub samples: Vec<ComparisonSample>,
    pub frequent_fields: Vec<FrequentField>,
    /// Samples the frequent fields were counted in.
    pub compared_samples: i64,
    pub limits: Vec<ComparisonLimit>,
}

/// What the scan of one side produced besides the key table.
#[derive(Debug, Clone, Default)]
pub struct SideScan {
    pub topic: String,
    pub cluster_name: String,
    /// All partitions of the topic, readable or not.
    pub partition_ids: BTreeSet<i32>,
    pub partitions: HashMap<i32, PartitionState>,
    /// Partitions whose records may have arrived out of order.
    pub unordered: BTreeSet<i32>,
    pub keyless: KeylessState,
    pub records_read: i64,
    pub undecoded_values: i64,
    pub undecoded_keys: i64,
    pub untracked_records: i64,
    pub oldest_timestamp_ms: Option<i64>,
    pub newest_timestamp_ms: Option<i64>,
    pub cleanup_policy: Option<String>,
    pub min_compaction_lag_ms: Option<i64>,
    pub unreadable: Vec<UnreadablePartition>,
}

#[derive(Debug, Clone, Default)]
pub struct ReportContext {
    pub depth: ComparisonDepth,
    pub ignore_paths: Vec<String>,
    pub null_equals_missing: bool,
    pub start_timestamp_ms: Option<i64>,
    pub end_timestamp_ms: Option<i64>,
    pub scan_started_at_ms: i64,
    pub duration_ms: i64,
    pub cancelled: bool,
}

/// A differing key picked as an example, with its state on both sides.
#[derive(Clone)]
pub struct SampleCandidate {
    pub class: DifferenceClass,
    pub reason: Option<SequenceReason>,
    pub states: [KeyState; 2],
}

struct Ranked(KeyFingerprint, SampleCandidate);

impl PartialEq for Ranked {
    fn eq(&self, other: &Self) -> bool {
        self.0 == other.0
    }
}
impl Eq for Ranked {}
impl PartialOrd for Ranked {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for Ranked {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.0.cmp(&other.0)
    }
}

struct Classifier<'a> {
    depth: ComparisonDepth,
    null_equals_missing: bool,
    shapes: HashMap<u32, Shape>,
    shape_pairs: HashMap<(u32, u32), bool>,
    unordered: [&'a BTreeSet<i32>; 2],
}

impl Classifier<'_> {
    fn is_present(&self, state: &KeyState) -> bool {
        state.is_seen() && (self.depth == ComparisonDepth::SequencePerKey || !state.is_tombstone())
    }

    fn order_unknown(&self, side: Side, state: &KeyState) -> bool {
        state.is_seen()
            && (state.is_spread() || self.unordered[side.index()].contains(&state.partition()))
    }

    fn same_structure(&mut self, a: &KeyState, b: &KeyState) -> bool {
        // A tombstone has no structure to differ in.
        if a.is_tombstone() || b.is_tombstone() {
            return true;
        }
        if a.is_json() != b.is_json() {
            return false;
        }
        let pair = (a.shape(), b.shape());
        if pair.0 == pair.1 {
            return true;
        }
        let null_equals_missing = self.null_equals_missing;
        let shapes = &self.shapes;
        *self.shape_pairs.entry(pair).or_insert_with(|| {
            match (shapes.get(&pair.0), shapes.get(&pair.1)) {
                (Some(x), Some(y)) => x.is_compatible(y, null_equals_missing),
                _ => false,
            }
        })
    }

    fn sequence_reason(&self, a: &KeyState, b: &KeyState) -> Option<SequenceReason> {
        if a.count() != b.count() {
            return Some(SequenceReason::CountDiffers);
        }
        let same_records = a.set() == b.set();
        if self.order_unknown(Side::A, a) || self.order_unknown(Side::B, b) {
            return (!same_records).then_some(SequenceReason::EarlierRecordDiffers);
        }
        match (a.sequence() == b.sequence(), same_records) {
            (true, _) => None,
            (false, true) => Some(SequenceReason::OrderDiffers),
            (false, false) => Some(SequenceReason::EarlierRecordDiffers),
        }
    }

    /// `None` for an equal key; the key must be present on at least one side.
    fn classify(
        &mut self,
        a: &KeyState,
        b: &KeyState,
    ) -> Option<(DifferenceClass, Option<SequenceReason>)> {
        match (self.is_present(a), self.is_present(b)) {
            (true, false) => return Some((DifferenceClass::OnlyInA, None)),
            (false, true) => return Some((DifferenceClass::OnlyInB, None)),
            _ => {}
        }
        if a.value() != b.value() {
            let class = if self.same_structure(a, b) {
                DifferenceClass::ValueDiffers
            } else {
                DifferenceClass::StructureDiffers
            };
            return Some((class, None));
        }
        if self.depth == ComparisonDepth::LatestPerKey {
            return None;
        }
        self.sequence_reason(a, b)
            .map(|reason| (DifferenceClass::SequenceDiffers, Some(reason)))
    }
}

/// Classifies every key and assembles the report without its samples.
pub fn build_report(
    table: &KeyTable,
    registry: &ShapeRegistry,
    scan_a: &SideScan,
    scan_b: &SideScan,
    context: ReportContext,
) -> (TopicComparisonReport, Vec<SampleCandidate>) {
    let mut classifier = Classifier {
        depth: context.depth,
        null_equals_missing: context.null_equals_missing,
        shapes: registry.snapshot(),
        shape_pairs: HashMap::new(),
        unordered: [&scan_a.unordered, &scan_b.unordered],
    };
    let mut counts = ClassCounts::default();
    let mut reasons = SequenceReasonCounts::default();
    let mut order_unknown = [0i64; 2];
    let mut keys_per_shape: [HashMap<u32, i64>; 2] = Default::default();
    let mut samples: BTreeMap<DifferenceClass, BinaryHeap<Ranked>> = BTreeMap::new();

    table.for_each(|key, states| {
        let [a, b] = states;
        if !classifier.is_present(a) && !classifier.is_present(b) {
            return;
        }
        for (side, state) in [(Side::A, a), (Side::B, b)] {
            if state.is_seen() && state.is_json() {
                *keys_per_shape[side.index()]
                    .entry(state.shape())
                    .or_default() += 1;
            }
            if classifier.order_unknown(side, state) {
                order_unknown[side.index()] += 1;
            }
        }
        let Some((class, reason)) = classifier.classify(a, b) else {
            counts.equal += 1;
            return;
        };
        counts.count(class);
        match reason {
            Some(SequenceReason::CountDiffers) => reasons.count_differs += 1,
            Some(SequenceReason::OrderDiffers) => reasons.order_differs += 1,
            Some(SequenceReason::EarlierRecordDiffers) => reasons.earlier_record_differs += 1,
            None => {}
        }
        // The smallest fingerprints win, so the choice does not depend on timing.
        let heap = samples.entry(class).or_default();
        let is_full = heap.len() >= MAX_SAMPLES_PER_CLASS;
        if !is_full || heap.peek().is_some_and(|largest| *key < largest.0) {
            if is_full {
                heap.pop();
            }
            heap.push(Ranked(
                *key,
                SampleCandidate {
                    class,
                    reason,
                    states: *states,
                },
            ));
        }
    });

    let structure = summarize_structure(
        &classifier.shapes,
        &keys_per_shape,
        context.null_equals_missing,
        !registry.is_full(),
    );
    let sequence_depth = context.depth == ComparisonDepth::SequencePerKey;
    let fully_read =
        !context.cancelled && scan_a.unreadable.is_empty() && scan_b.unreadable.is_empty();
    let keyless_same = (sequence_depth && fully_read).then(|| scan_a.keyless == scan_b.keyless);
    let partition_sequences = sequence_depth
        .then(|| compare_partitions(scan_a, scan_b, context.cancelled))
        .flatten();
    let samples_capped = samples_capped(&counts);
    let key_limit_reached = scan_a.untracked_records + scan_b.untracked_records > 0;
    let mut sides = [(scan_a, order_unknown[0]), (scan_b, order_unknown[1])]
        .map(|(scan, unknown)| summarize_side(scan, unknown, &context));
    if !sequence_depth {
        sides
            .iter_mut()
            .for_each(|s| s.order_not_verifiable_keys = 0);
    }
    let [side_a, side_b] = sides;

    let outdated_side = fully_read
        .then(|| find_outdated_side(scan_a, scan_b, &context))
        .flatten();

    let mut report = TopicComparisonReport {
        outdated_side,
        side_a,
        side_b,
        depth: context.depth,
        ignore_paths: context.ignore_paths,
        null_equals_missing: context.null_equals_missing,
        start_timestamp_ms: context.start_timestamp_ms,
        end_timestamp_ms: context.end_timestamp_ms,
        scan_started_at_ms: context.scan_started_at_ms,
        duration_ms: context.duration_ms,
        cancelled: context.cancelled,
        counts,
        sequence_reasons: reasons,
        structure,
        partition_sequences,
        records_without_key_same: keyless_same,
        limits: vec![
            ComparisonLimit {
                kind: ComparisonLimitKind::TrackedKeys,
                limit: table.max_keys() as i64,
                reached: key_limit_reached,
            },
            ComparisonLimit {
                kind: ComparisonLimitKind::Structures,
                limit: MAX_SHAPES as i64,
                reached: registry.is_full(),
            },
            ComparisonLimit {
                kind: ComparisonLimitKind::SamplesPerClass,
                limit: MAX_SAMPLES_PER_CLASS as i64,
                reached: samples_capped,
            },
        ],
        ..Default::default()
    };
    report.verdict = verdict(&report, key_limit_reached);
    let candidates = samples
        .into_values()
        .flat_map(BinaryHeap::into_sorted_vec)
        .map(|ranked| ranked.1)
        .collect();
    (report, candidates)
}

fn find_outdated_side(a: &SideScan, b: &SideScan, context: &ReportContext) -> Option<Side> {
    match (a.records_read, b.records_read) {
        (0, 0) => None,
        (0, _) => Some(Side::A),
        (_, 0) => Some(Side::B),
        _ => outdated_side(
            [a.newest_timestamp_ms, b.newest_timestamp_ms],
            context.start_timestamp_ms,
            context.end_timestamp_ms,
        ),
    }
}

fn samples_capped(counts: &ClassCounts) -> bool {
    [
        counts.only_in_a,
        counts.only_in_b,
        counts.structure_differs,
        counts.value_differs,
        counts.sequence_differs,
    ]
    .iter()
    .any(|&n| n > MAX_SAMPLES_PER_CLASS as i64)
}

fn summarize_side(
    scan: &SideScan,
    order_not_verifiable_keys: i64,
    context: &ReportContext,
) -> ComparisonSideSummary {
    ComparisonSideSummary {
        topic: scan.topic.clone(),
        cluster_name: scan.cluster_name.clone(),
        partition_count: scan.partition_ids.len() as i32,
        records_read: scan.records_read,
        records_without_key: scan.keyless.count as i64,
        undecoded_values: scan.undecoded_values,
        undecoded_keys: scan.undecoded_keys,
        untracked_records: scan.untracked_records,
        order_not_verifiable_keys,
        oldest_timestamp_ms: scan.oldest_timestamp_ms,
        newest_timestamp_ms: scan.newest_timestamp_ms,
        cleanup_policy: scan.cleanup_policy.clone(),
        min_compaction_lag_ms: scan.min_compaction_lag_ms,
        compaction_risk: compaction_risk(
            scan.cleanup_policy.as_deref(),
            scan.min_compaction_lag_ms,
            context.start_timestamp_ms,
            context.scan_started_at_ms,
        ),
        unreadable: scan.unreadable.clone(),
    }
}

fn compare_partitions(
    a: &SideScan,
    b: &SideScan,
    cancelled: bool,
) -> Option<Vec<PartitionSequence>> {
    if a.partition_ids != b.partition_ids {
        return None;
    }
    let is_unknown = |scan: &SideScan, p: i32| {
        scan.unordered.contains(&p) || scan.unreadable.iter().any(|u| u.partition == p)
    };
    let entries = a.partition_ids.iter().map(|&partition| {
        let state_a = a.partitions.get(&partition).copied().unwrap_or_default();
        let state_b = b.partitions.get(&partition).copied().unwrap_or_default();
        let result = if cancelled || is_unknown(a, partition) || is_unknown(b, partition) {
            PartitionSequenceResult::Unknown
        } else if state_a == state_b {
            PartitionSequenceResult::Same
        } else {
            PartitionSequenceResult::Differs
        };
        PartitionSequence {
            partition,
            result,
            records_a: state_a.count as i64,
            records_b: state_b.count as i64,
        }
    });
    Some(entries.collect())
}

fn verdict(report: &TopicComparisonReport, key_limit_reached: bool) -> ComparisonVerdict {
    if report.counts.differing() > 0 || report.records_without_key_same == Some(false) {
        return ComparisonVerdict::Differences;
    }
    let sides = [&report.side_a, &report.side_b];
    let latest_only = report.depth == ComparisonDepth::LatestPerKey;
    let is_partial = report.cancelled
        || key_limit_reached
        || report.start_timestamp_ms.is_some()
        || report.end_timestamp_ms.is_some()
        || sides.iter().any(|s| {
            !s.unreadable.is_empty()
                || s.undecoded_values > 0
                || s.undecoded_keys > 0
                || (latest_only && s.records_without_key > 0)
        });
    let interleaved = report
        .partition_sequences
        .iter()
        .flatten()
        .any(|p| p.result == PartitionSequenceResult::Differs);
    if is_partial {
        ComparisonVerdict::NoDifferencesFound
    } else if interleaved {
        ComparisonVerdict::SamePerKeyOnly
    } else {
        ComparisonVerdict::Identical
    }
}

#[derive(Default)]
struct FieldTally {
    keys: [i64; 2],
    types: [u8; 2],
}

fn summarize_structure(
    shapes: &HashMap<u32, Shape>,
    keys_per_shape: &[HashMap<u32, i64>; 2],
    null_equals_missing: bool,
    complete: bool,
) -> StructureSummary {
    const NULL_ONLY: u8 = 1;
    let mut tallies: BTreeMap<&[ShapeSegment], FieldTally> = BTreeMap::new();
    for (side, per_shape) in keys_per_shape.iter().enumerate() {
        for (shape, keys) in per_shape {
            for (path, types) in shapes.get(shape).into_iter().flat_map(|s| &s.fields) {
                if null_equals_missing && *types == NULL_ONLY {
                    continue;
                }
                let tally = tallies.entry(path).or_default();
                tally.keys[side] += keys;
                tally.types[side] |= types;
            }
        }
    }
    let has_values = |side: usize| !keys_per_shape[side].is_empty();
    let comparable = has_values(0) && has_values(1);
    let mut fields: Vec<StructureField> = tallies
        .into_iter()
        .filter(|_| comparable)
        .filter_map(|(path, tally)| {
            let typed = tally.types.map(|t| t & !NULL_ONLY);
            let kind = match tally.keys {
                [_, 0] => StructureDifferenceKind::OnlyInA,
                [0, _] => StructureDifferenceKind::OnlyInB,
                _ if typed[0] != 0 && typed[1] != 0 && typed[0] != typed[1] => {
                    StructureDifferenceKind::TypeDiffers
                }
                _ => return None,
            };
            Some(StructureField {
                path: display_shape_path(path),
                kind,
                keys_a: tally.keys[0],
                keys_b: tally.keys[1],
                types_a: type_names(tally.types[0]),
                types_b: type_names(tally.types[1]),
            })
        })
        .collect();
    let total = fields.len() as i64;
    fields.truncate(MAX_LISTED_STRUCTURE_FIELDS);
    StructureSummary {
        fields,
        total,
        complete,
    }
}

#[cfg(test)]
mod tests {
    use super::super::fingerprint::{
        fingerprint_key, fingerprint_value, CompareOptions, CompiledCompareOptions,
    };
    use super::super::table::RecordFacts;
    use super::*;
    use serde_json::Value;

    /// `(partition, key, value)`; `None` is a missing key or a tombstone.
    type Record = (i32, Option<&'static str>, Option<&'static str>);

    #[derive(Default)]
    struct Setup {
        depth: ComparisonDepth,
        null_equals_missing: bool,
        ignore: Vec<String>,
        max_keys: Option<usize>,
        cancelled: bool,
        start: Option<i64>,
    }

    fn sequence() -> Setup {
        Setup {
            depth: ComparisonDepth::SequencePerKey,
            ..Default::default()
        }
    }

    impl Setup {
        fn run_with(
            &self,
            a: &[Record],
            b: &[Record],
            adjust: impl FnOnce(&mut SideScan, &mut SideScan),
        ) -> (TopicComparisonReport, Vec<SampleCandidate>) {
            let options = CompiledCompareOptions::compile(&CompareOptions {
                ignore_paths: self.ignore.clone(),
                null_equals_missing: self.null_equals_missing,
            })
            .unwrap();
            let table = KeyTable::with_limit(self.max_keys.unwrap_or(1_000));
            let registry = ShapeRegistry::default();
            let mut scans = [(Side::A, a), (Side::B, b)].map(|(side, records)| {
                let mut scan = SideScan {
                    partition_ids: BTreeSet::from([0]),
                    cleanup_policy: Some("delete".into()),
                    ..Default::default()
                };
                for (offset, (partition, key, value)) in records.iter().enumerate() {
                    let json = value.and_then(|v| serde_json::from_str::<Value>(v).ok());
                    let fingerprint =
                        value.map(|v| fingerprint_value(json.as_ref(), v.as_bytes(), &options));
                    if let (Some(f), Some(j)) = (fingerprint, &json) {
                        registry.register(f, j, &options);
                    }
                    let record = RecordFacts {
                        partition: *partition,
                        offset: offset as i64,
                        timestamp_ms: offset as i64,
                        value: fingerprint,
                    };
                    let key = key.map(|k| fingerprint_key(None, k.as_bytes()));
                    scan.partition_ids.insert(*partition);
                    scan.partitions
                        .entry(*partition)
                        .or_default()
                        .add(key.as_ref(), &record);
                    scan.records_read += 1;
                    match key {
                        Some(k) => {
                            if !table.record(side, &k, &record) {
                                scan.untracked_records += 1;
                            }
                        }
                        None => scan.keyless.add(&record),
                    }
                }
                scan
            });
            let [scan_a, scan_b] = &mut scans;
            adjust(scan_a, scan_b);
            let context = ReportContext {
                depth: self.depth,
                null_equals_missing: self.null_equals_missing,
                cancelled: self.cancelled,
                start_timestamp_ms: self.start,
                ..Default::default()
            };
            build_report(&table, &registry, scan_a, scan_b, context)
        }

        fn run(&self, a: &[Record], b: &[Record]) -> TopicComparisonReport {
            self.run_with(a, b, |_, _| {}).0
        }
    }

    fn rec(key: &'static str, value: &'static str) -> Record {
        (0, Some(key), Some(value))
    }

    fn tombstone(key: &'static str) -> Record {
        (0, Some(key), None)
    }

    #[test]
    fn every_class_is_counted_once_and_counts_add_up() {
        let report = Setup::default().run(
            &[
                rec("same", r#"{"v":1}"#),
                rec("missing", r#"{"v":1}"#),
                rec("value", r#"{"v":1}"#),
                rec("both", r#"{"v":1,"b":2}"#),
            ],
            &[
                rec("same", r#"{"v":1}"#),
                rec("new", r#"{"v":1}"#),
                rec("value", r#"{"v":2}"#),
                rec("both", r#"{"v":9}"#),
            ],
        );
        assert_eq!(
            report.counts,
            ClassCounts {
                equal: 1,
                only_in_a: 1,
                only_in_b: 1,
                structure_differs: 1,
                value_differs: 1,
                sequence_differs: 0,
            }
        );
        assert_eq!(report.verdict, ComparisonVerdict::Differences);
    }

    #[test]
    fn latest_depth_ignores_history_and_treats_tombstones_as_absent() {
        let a = [
            rec("k1", r#"{"v":1}"#),
            rec("k1", r#"{"v":2}"#),
            rec("k2", r#"{"v":1}"#),
            tombstone("k2"),
        ];
        let b = [rec("k1", r#"{"v":2}"#)];
        let report = Setup::default().run(&a, &b);
        assert_eq!(report.counts.equal, 1);
        assert_eq!(report.counts.differing(), 0);
        assert_eq!(report.verdict, ComparisonVerdict::Identical);
        assert_eq!(report.partition_sequences, None);
    }

    #[test]
    fn json_against_plain_text_is_a_structure_difference() {
        let report = Setup::default().run(&[rec("k", "plain text")], &[rec("k", r#"{"v":1}"#)]);
        assert_eq!(report.counts.structure_differs, 1);
        let report = Setup::default().run(&[rec("k", "plain")], &[rec("k", "other")]);
        assert_eq!(report.counts.value_differs, 1);
    }

    #[test]
    fn null_against_value_is_a_value_difference_and_the_option_covers_missing() {
        let (a, b) = ([rec("k", r#"{"n":null}"#)], [rec("k", r#"{"n":"x"}"#)]);
        assert_eq!(Setup::default().run(&a, &b).counts.value_differs, 1);
        let missing = [rec("k", "{}")];
        assert_eq!(
            Setup::default().run(&a, &missing).counts.structure_differs,
            1
        );
        let on = Setup {
            null_equals_missing: true,
            ..Default::default()
        };
        let report = on.run(&a, &missing);
        assert_eq!(report.counts.equal, 1);
        assert_eq!(report.structure.total, 0);
    }

    #[test]
    fn structure_summary_lists_fields_with_key_counts() {
        let report = Setup::default().run(
            &[
                rec("1", r#"{"id":1,"meta":{"source":"x"},"n":1}"#),
                rec("2", r#"{"id":2,"meta":{"source":"y"},"n":1}"#),
            ],
            &[rec("1", r#"{"id":1,"n":"1"}"#)],
        );
        let field = |path: &str| {
            report
                .structure
                .fields
                .iter()
                .find(|f| f.path == path)
                .unwrap()
        };
        let source = field("meta.source");
        assert_eq!(source.kind, StructureDifferenceKind::OnlyInA);
        assert_eq!((source.keys_a, source.keys_b), (2, 0));
        assert_eq!(field("n").kind, StructureDifferenceKind::TypeDiffers);
        assert_eq!(field("n").types_b, vec!["text"]);
        assert_eq!(report.structure.total, 3);
        assert!(report.structure.complete);
    }

    #[test]
    fn an_empty_side_has_no_structure_to_compare() {
        let report = Setup::default().run(&[rec("1", r#"{"id":1}"#)], &[]);
        assert_eq!(report.structure.total, 0);
        assert_eq!(report.counts.only_in_a, 1);
        assert_eq!(
            Setup::default().run(&[], &[]).verdict,
            ComparisonVerdict::Identical
        );
    }

    #[test]
    fn sequence_reasons() {
        let cases: [(&[&'static str], &[&'static str], Option<SequenceReason>); 5] = [
            (&["1", "2", "3"], &["1", "2", "3"], None),
            (
                &["1", "2", "3"],
                &["1", "3"],
                Some(SequenceReason::CountDiffers),
            ),
            (
                &["1", "2"],
                &["1", "1", "2"],
                Some(SequenceReason::CountDiffers),
            ),
            (
                &["1", "2", "3"],
                &["2", "1", "3"],
                Some(SequenceReason::OrderDiffers),
            ),
            (
                &["1", "2", "3"],
                &["1", "9", "3"],
                Some(SequenceReason::EarlierRecordDiffers),
            ),
        ];
        for (a, b, expected) in cases {
            let records = |values: &[&'static str]| -> Vec<Record> {
                values.iter().map(|v| rec("k", v)).collect()
            };
            let (report, samples) = sequence().run_with(&records(a), &records(b), |_, _| {});
            assert_eq!(samples.first().and_then(|s| s.reason), expected, "{b:?}");
            assert_eq!(
                report.counts.sequence_differs,
                i64::from(expected.is_some())
            );
            assert_eq!(
                Setup::default().run(&records(a), &records(b)).counts.equal,
                1
            );
        }
    }

    #[test]
    fn sequence_depth_counts_tombstones_as_records() {
        let a = [rec("k", "1"), tombstone("k"), rec("k", "2")];
        let b = [rec("k", "1"), rec("k", "2")];
        assert_eq!(sequence().run(&a, &b).counts.sequence_differs, 1);
        let deleted = [rec("k", "1"), tombstone("k")];
        let report = sequence().run(&deleted, &deleted);
        assert_eq!(report.counts.equal, 1);
        let report = sequence().run(&deleted, &[rec("k", "1")]);
        assert_eq!(report.counts.value_differs, 1);
    }

    #[test]
    fn a_spread_key_is_compared_without_order() {
        let a: [Record; 2] = [(0, Some("k"), Some("1")), (2, Some("k"), Some("2"))];
        let b: [Record; 2] = [(0, Some("k"), Some("1")), (0, Some("k"), Some("2"))];
        let report = sequence().run(&a, &b);
        assert_eq!(report.counts.equal, 1);
        assert_eq!(report.side_a.order_not_verifiable_keys, 1);
        assert_eq!(report.side_b.order_not_verifiable_keys, 0);
        assert_eq!(report.partition_sequences, None);
        assert_eq!(report.verdict, ComparisonVerdict::Identical);
    }

    #[test]
    fn partition_check_same_interleaved_and_unknown() {
        let a = [rec("x", "1"), rec("y", "1")];
        let b = [rec("y", "1"), rec("x", "1")];
        let results = |r: &TopicComparisonReport| r.partition_sequences.clone().unwrap()[0].clone();
        let same = sequence().run(&a, &a);
        assert_eq!(results(&same).result, PartitionSequenceResult::Same);
        assert_eq!(results(&same).records_a, 2);
        assert_eq!(same.verdict, ComparisonVerdict::Identical);
        let interleaved = sequence().run(&a, &b);
        assert_eq!(
            results(&interleaved).result,
            PartitionSequenceResult::Differs
        );
        assert_eq!(interleaved.counts.equal, 2);
        assert_eq!(interleaved.verdict, ComparisonVerdict::SamePerKeyOnly);
        let (unreadable, _) = sequence().run_with(&a, &[], |_, scan| {
            scan.unreadable.push(UnreadablePartition {
                partition: 0,
                reason: "denied".into(),
            });
        });
        assert_eq!(
            results(&unreadable).result,
            PartitionSequenceResult::Unknown
        );
        assert_eq!(unreadable.records_without_key_same, None);
        let (unordered, _) = sequence().run_with(&a, &b, |scan, _| {
            scan.unordered.insert(0);
        });
        assert_eq!(results(&unordered).result, PartitionSequenceResult::Unknown);
        assert_eq!(unordered.side_a.order_not_verifiable_keys, 2);
    }

    #[test]
    fn records_without_key_are_compared_regardless_of_order_and_partition() {
        let a: [Record; 2] = [(0, None, Some("1")), (1, None, Some("2"))];
        let b: [Record; 2] = [(1, None, Some("2")), (1, None, Some("1"))];
        let report = sequence().run(&a, &b);
        assert_eq!(report.records_without_key_same, Some(true));
        let report = sequence().run(&a, &b[..1]);
        assert_eq!(report.records_without_key_same, Some(false));
        assert_eq!(report.verdict, ComparisonVerdict::Differences);
        let latest = Setup::default().run(&a, &a);
        assert_eq!(latest.records_without_key_same, None);
        assert_eq!(latest.verdict, ComparisonVerdict::NoDifferencesFound);
    }

    #[test]
    fn a_partial_comparison_is_never_identical() {
        let a = [rec("k", "1")];
        let windowed = Setup {
            start: Some(0),
            ..Default::default()
        };
        let cancelled = Setup {
            cancelled: true,
            ..Default::default()
        };
        for setup in [windowed, cancelled] {
            assert_eq!(
                setup.run(&a, &a).verdict,
                ComparisonVerdict::NoDifferencesFound
            );
        }
        let (undecoded, _) = Setup::default().run_with(&a, &a, |_, scan| scan.undecoded_values = 1);
        assert_eq!(undecoded.verdict, ComparisonVerdict::NoDifferencesFound);
    }

    #[test]
    fn key_limit_is_reported_and_does_not_invent_missing_keys() {
        let setup = Setup {
            max_keys: Some(1),
            ..Default::default()
        };
        let records = [rec("k1", "1"), rec("k2", "1")];
        let report = setup.run(&records, &records);
        assert_eq!(report.counts.equal, 1);
        assert_eq!(report.counts.differing(), 0);
        assert_eq!(report.side_a.untracked_records, 1);
        assert_eq!(report.side_b.untracked_records, 1);
        assert!(report.limits[0].reached);
        assert_eq!(report.verdict, ComparisonVerdict::NoDifferencesFound);
    }

    #[test]
    fn samples_are_capped_per_class_and_independent_of_input_order() {
        let keys: Vec<&'static str> = (0..150)
            .map(|i| &*Box::leak(format!("k{i}").into_boxed_str()))
            .collect();
        let mut records: Vec<Record> = keys.iter().map(|k| rec(k, "1")).collect();
        let (report, first) = Setup::default().run_with(&records, &[], |_, _| {});
        records.reverse();
        let (_, second) = Setup::default().run_with(&records, &[], |_, _| {});
        assert_eq!(report.counts.only_in_a, 150);
        assert_eq!(first.len(), MAX_SAMPLES_PER_CLASS);
        assert!(report.limits[2].reached);
        let position = |c: &SampleCandidate| c.states[0].offset();
        assert_eq!(
            first.iter().map(position).collect::<Vec<_>>(),
            second.iter().map(|c| 149 - position(c)).collect::<Vec<_>>()
        );
    }

    #[test]
    fn a_side_is_outdated_by_gap_or_by_missing_the_window() {
        let hour = 3_600_000;
        let now = 10_000 * hour;
        let july = now - 4_000 * hour;
        let check = |a, b, start, end| outdated_side([a, b], start, end);
        assert_eq!(check(Some(now), Some(july), None, None), Some(Side::B));
        assert_eq!(check(Some(july), Some(now), None, None), Some(Side::A));
        assert_eq!(check(Some(now), Some(now - 24 * hour), None, None), None);
        let two_hours_ago = Some(now - 2 * hour);
        assert_eq!(
            check(Some(now), two_hours_ago, Some(now - hour), None),
            Some(Side::B)
        );
        assert_eq!(check(Some(now), Some(july), None, Some(july)), None);
        assert_eq!(check(Some(now), None, None, None), None, "unknown");
    }

    #[test]
    fn a_report_names_the_outdated_side_unless_reading_was_incomplete() {
        let a = [rec("k", "1")];
        let day = 24 * 3_600_000;
        let run = |setup: Setup, b: &[Record]| {
            setup
                .run_with(&a, b, |x, y| {
                    x.newest_timestamp_ms = Some(5 * day);
                    y.newest_timestamp_ms = Some(day);
                })
                .0
                .outdated_side
        };
        assert_eq!(run(Setup::default(), &a), Some(Side::B));
        assert_eq!(run(Setup::default(), &[]), Some(Side::B));
        let cancelled = Setup {
            cancelled: true,
            ..Default::default()
        };
        assert_eq!(run(cancelled, &a), None);
        assert_eq!(Setup::default().run(&a, &a).outdated_side, None);
    }

    #[test]
    fn compaction_risk_covers_policy_window_and_lag() {
        let hour = 3_600_000;
        let now = 100 * hour;
        let risk = |policy, lag, start| compaction_risk(policy, lag, start, now);
        let compact = Some("compact,delete");
        assert_eq!(risk(None, None, None), CompactionRisk::PolicyUnknown);
        assert_eq!(
            risk(Some("delete"), None, None),
            CompactionRisk::NotCompacted
        );
        assert_eq!(
            risk(compact, Some(48 * hour), None),
            CompactionRisk::NoStartMoment
        );
        let day_ago = Some(now - 24 * hour);
        assert_eq!(
            risk(compact, Some(48 * hour), day_ago),
            CompactionRisk::WithinLag
        );
        assert_eq!(
            risk(compact, Some(6 * hour), day_ago),
            CompactionRisk::BeyondLag
        );
        assert_eq!(risk(compact, Some(0), day_ago), CompactionRisk::BeyondLag);
        assert_eq!(risk(compact, None, day_ago), CompactionRisk::LagUnknown);
    }
}
