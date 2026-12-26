//! Bridge types and entry points for comparing the content of two topics.

use crate::api::kafka_types::{ClusterProfile, UnreadablePartition};
use crate::api::local_schema::TopicLocalSchemasDto;
use crate::frb_generated::StreamSink;
use anyhow::Result;
use kafkalyzer_core::topic_compare as core;
use kafkalyzer_kafka::topic_compare as scan;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard};

#[derive(Debug, Clone)]
pub struct TopicComparisonSide {
    pub profile: ClusterProfile,
    pub topic: String,
    pub local_schemas: Option<TopicLocalSchemasDto>,
}

impl TopicComparisonSide {
    pub(crate) fn to_domain(&self) -> scan::ComparisonSide {
        scan::ComparisonSide {
            profile: self.profile.to_domain(),
            topic: self.topic.clone(),
            local_schemas: self.local_schemas.as_ref().map(|s| s.to_domain()),
        }
    }
}

#[derive(Debug, Clone)]
pub struct TopicComparisonOptions {
    pub depth: ComparisonDepth,
    pub ignore_paths: Vec<String>,
    pub null_equals_missing: bool,
    pub start_timestamp_ms: Option<i64>,
    pub end_timestamp_ms: Option<i64>,
}

#[derive(Debug, Clone)]
pub struct TopicComparisonRequest {
    /// Chosen by the caller, unique among running comparisons; see
    /// [`cancel_topic_comparison`].
    pub comparison_id: i64,
    pub side_a: TopicComparisonSide,
    pub side_b: TopicComparisonSide,
    pub options: TopicComparisonOptions,
}

impl TopicComparisonRequest {
    pub(crate) fn to_domain(&self) -> scan::ComparisonRequest {
        scan::ComparisonRequest {
            side_a: self.side_a.to_domain(),
            side_b: self.side_b.to_domain(),
            depth: self.options.depth.to_domain(),
            options: core::CompareOptions {
                ignore_paths: self.options.ignore_paths.clone(),
                null_equals_missing: self.options.null_equals_missing,
            },
            start_timestamp_ms: self.options.start_timestamp_ms,
            end_timestamp_ms: self.options.end_timestamp_ms,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ComparisonPhase {
    Reading,
    LoadingSamples,
    Finished,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ComparisonSideId {
    A,
    B,
}

impl From<core::Side> for ComparisonSideId {
    fn from(side: core::Side) -> Self {
        match side {
            core::Side::A => Self::A,
            core::Side::B => Self::B,
        }
    }
}

#[derive(Debug, Clone)]
pub struct ComparisonSideProgress {
    pub records_read: i64,
    /// From offset spans; `None` until the range is known.
    pub estimated_total: Option<i64>,
}

impl From<scan::SideProgress> for ComparisonSideProgress {
    fn from(p: scan::SideProgress) -> Self {
        Self {
            records_read: p.records_read,
            estimated_total: p.estimated_total,
        }
    }
}

#[derive(Debug, Clone)]
pub struct TopicComparisonProgress {
    pub phase: ComparisonPhase,
    pub side_a: ComparisonSideProgress,
    pub side_b: ComparisonSideProgress,
    pub error_message: Option<String>,
    /// The side the error belongs to; `None` for an invalid request.
    pub error_side: Option<ComparisonSideId>,
    pub report: Option<TopicComparisonReport>,
}

impl From<scan::ComparisonProgress> for TopicComparisonProgress {
    fn from(p: scan::ComparisonProgress) -> Self {
        let error_side = p.failure.as_ref().and_then(|f| f.side).map(Into::into);
        Self {
            phase: match p.phase {
                scan::ComparisonPhase::Reading => ComparisonPhase::Reading,
                scan::ComparisonPhase::LoadingSamples => ComparisonPhase::LoadingSamples,
                scan::ComparisonPhase::Finished => ComparisonPhase::Finished,
            },
            side_a: p.side_a.into(),
            side_b: p.side_b.into(),
            error_message: p.failure.map(|f| f.message),
            error_side,
            report: p.report.map(TopicComparisonReport::from),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ComparisonDepth {
    LatestPerKey,
    SequencePerKey,
}

impl From<core::ComparisonDepth> for ComparisonDepth {
    fn from(v: core::ComparisonDepth) -> Self {
        match v {
            core::ComparisonDepth::LatestPerKey => Self::LatestPerKey,
            core::ComparisonDepth::SequencePerKey => Self::SequencePerKey,
        }
    }
}

impl ComparisonDepth {
    pub(crate) fn to_domain(self) -> core::ComparisonDepth {
        match self {
            Self::LatestPerKey => core::ComparisonDepth::LatestPerKey,
            Self::SequencePerKey => core::ComparisonDepth::SequencePerKey,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DifferenceClass {
    OnlyInA,
    OnlyInB,
    StructureDiffers,
    ValueDiffers,
    SequenceDiffers,
}

impl From<core::DifferenceClass> for DifferenceClass {
    fn from(v: core::DifferenceClass) -> Self {
        match v {
            core::DifferenceClass::OnlyInA => Self::OnlyInA,
            core::DifferenceClass::OnlyInB => Self::OnlyInB,
            core::DifferenceClass::StructureDiffers => Self::StructureDiffers,
            core::DifferenceClass::ValueDiffers => Self::ValueDiffers,
            core::DifferenceClass::SequenceDiffers => Self::SequenceDiffers,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SequenceReason {
    CountDiffers,
    OrderDiffers,
    EarlierRecordDiffers,
}

impl From<core::SequenceReason> for SequenceReason {
    fn from(v: core::SequenceReason) -> Self {
        match v {
            core::SequenceReason::CountDiffers => Self::CountDiffers,
            core::SequenceReason::OrderDiffers => Self::OrderDiffers,
            core::SequenceReason::EarlierRecordDiffers => Self::EarlierRecordDiffers,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StructureDifferenceKind {
    OnlyInA,
    OnlyInB,
    TypeDiffers,
}

impl From<core::StructureDifferenceKind> for StructureDifferenceKind {
    fn from(v: core::StructureDifferenceKind) -> Self {
        match v {
            core::StructureDifferenceKind::OnlyInA => Self::OnlyInA,
            core::StructureDifferenceKind::OnlyInB => Self::OnlyInB,
            core::StructureDifferenceKind::TypeDiffers => Self::TypeDiffers,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PartitionSequenceResult {
    Same,
    Differs,
    Unknown,
}

impl From<core::PartitionSequenceResult> for PartitionSequenceResult {
    fn from(v: core::PartitionSequenceResult) -> Self {
        match v {
            core::PartitionSequenceResult::Same => Self::Same,
            core::PartitionSequenceResult::Differs => Self::Differs,
            core::PartitionSequenceResult::Unknown => Self::Unknown,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompactionRisk {
    NotCompacted,
    WithinLag,
    BeyondLag,
    NoStartMoment,
    LagUnknown,
    PolicyUnknown,
}

impl From<core::CompactionRisk> for CompactionRisk {
    fn from(v: core::CompactionRisk) -> Self {
        match v {
            core::CompactionRisk::NotCompacted => Self::NotCompacted,
            core::CompactionRisk::WithinLag => Self::WithinLag,
            core::CompactionRisk::BeyondLag => Self::BeyondLag,
            core::CompactionRisk::NoStartMoment => Self::NoStartMoment,
            core::CompactionRisk::LagUnknown => Self::LagUnknown,
            core::CompactionRisk::PolicyUnknown => Self::PolicyUnknown,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ComparisonLimitKind {
    TrackedKeys,
    Structures,
    SamplesPerClass,
}

impl From<core::ComparisonLimitKind> for ComparisonLimitKind {
    fn from(v: core::ComparisonLimitKind) -> Self {
        match v {
            core::ComparisonLimitKind::TrackedKeys => Self::TrackedKeys,
            core::ComparisonLimitKind::Structures => Self::Structures,
            core::ComparisonLimitKind::SamplesPerClass => Self::SamplesPerClass,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ComparisonVerdict {
    Identical,
    SamePerKeyOnly,
    NoDifferencesFound,
    Differences,
}

impl From<core::ComparisonVerdict> for ComparisonVerdict {
    fn from(v: core::ComparisonVerdict) -> Self {
        match v {
            core::ComparisonVerdict::Identical => Self::Identical,
            core::ComparisonVerdict::SamePerKeyOnly => Self::SamePerKeyOnly,
            core::ComparisonVerdict::NoDifferencesFound => Self::NoDifferencesFound,
            core::ComparisonVerdict::Differences => Self::Differences,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SampleRecordState {
    Loaded,
    Gone,
    NotLoaded,
}

impl From<core::SampleRecordState> for SampleRecordState {
    fn from(v: core::SampleRecordState) -> Self {
        match v {
            core::SampleRecordState::Loaded => Self::Loaded,
            core::SampleRecordState::Gone => Self::Gone,
            core::SampleRecordState::NotLoaded => Self::NotLoaded,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FieldDifferenceKind {
    OnlyInA,
    OnlyInB,
    Changed,
}

impl From<core::FieldDifferenceKind> for FieldDifferenceKind {
    fn from(v: core::FieldDifferenceKind) -> Self {
        match v {
            core::FieldDifferenceKind::OnlyInA => Self::OnlyInA,
            core::FieldDifferenceKind::OnlyInB => Self::OnlyInB,
            core::FieldDifferenceKind::Changed => Self::Changed,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClassCounts {
    pub equal: i64,
    pub only_in_a: i64,
    pub only_in_b: i64,
    pub structure_differs: i64,
    pub value_differs: i64,
    pub sequence_differs: i64,
}

impl From<core::ClassCounts> for ClassCounts {
    fn from(v: core::ClassCounts) -> Self {
        Self {
            equal: v.equal,
            only_in_a: v.only_in_a,
            only_in_b: v.only_in_b,
            structure_differs: v.structure_differs,
            value_differs: v.value_differs,
            sequence_differs: v.sequence_differs,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SequenceReasonCounts {
    pub count_differs: i64,
    pub order_differs: i64,
    pub earlier_record_differs: i64,
}

impl From<core::SequenceReasonCounts> for SequenceReasonCounts {
    fn from(v: core::SequenceReasonCounts) -> Self {
        Self {
            count_differs: v.count_differs,
            order_differs: v.order_differs,
            earlier_record_differs: v.earlier_record_differs,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StructureField {
    pub path: String,
    pub kind: StructureDifferenceKind,
    pub keys_a: i64,
    pub keys_b: i64,
    pub types_a: Vec<String>,
    pub types_b: Vec<String>,
}

impl From<core::StructureField> for StructureField {
    fn from(v: core::StructureField) -> Self {
        Self {
            path: v.path,
            kind: v.kind.into(),
            keys_a: v.keys_a,
            keys_b: v.keys_b,
            types_a: v.types_a,
            types_b: v.types_b,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StructureSummary {
    pub fields: Vec<StructureField>,
    pub total: i64,
    /// `false` when some structures were not recorded.
    pub complete: bool,
}

impl From<core::StructureSummary> for StructureSummary {
    fn from(v: core::StructureSummary) -> Self {
        Self {
            fields: v.fields.into_iter().map(Into::into).collect(),
            total: v.total,
            complete: v.complete,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PartitionSequence {
    pub partition: i32,
    pub result: PartitionSequenceResult,
    pub records_a: i64,
    pub records_b: i64,
}

impl From<core::PartitionSequence> for PartitionSequence {
    fn from(v: core::PartitionSequence) -> Self {
        Self {
            partition: v.partition,
            result: v.result.into(),
            records_a: v.records_a,
            records_b: v.records_b,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ComparisonSideSummary {
    pub topic: String,
    pub cluster_name: String,
    pub partition_count: i32,
    pub records_read: i64,
    pub records_without_key: i64,
    pub undecoded_values: i64,
    pub undecoded_keys: i64,
    pub untracked_records: i64,
    pub order_not_verifiable_keys: i64,
    pub oldest_timestamp_ms: Option<i64>,
    /// Newest record read, or of the whole topic when none was in the range.
    pub newest_timestamp_ms: Option<i64>,
    pub cleanup_policy: Option<String>,
    pub min_compaction_lag_ms: Option<i64>,
    pub compaction_risk: CompactionRisk,
    pub unreadable: Vec<UnreadablePartition>,
}

impl From<core::ComparisonSideSummary> for ComparisonSideSummary {
    fn from(v: core::ComparisonSideSummary) -> Self {
        Self {
            topic: v.topic,
            cluster_name: v.cluster_name,
            partition_count: v.partition_count,
            records_read: v.records_read,
            records_without_key: v.records_without_key,
            undecoded_values: v.undecoded_values,
            undecoded_keys: v.undecoded_keys,
            untracked_records: v.untracked_records,
            order_not_verifiable_keys: v.order_not_verifiable_keys,
            oldest_timestamp_ms: v.oldest_timestamp_ms,
            newest_timestamp_ms: v.newest_timestamp_ms,
            cleanup_policy: v.cleanup_policy,
            min_compaction_lag_ms: v.min_compaction_lag_ms,
            compaction_risk: v.compaction_risk.into(),
            unreadable: v.unreadable.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ComparisonLimit {
    pub kind: ComparisonLimitKind,
    pub limit: i64,
    pub reached: bool,
}

impl From<core::ComparisonLimit> for ComparisonLimit {
    fn from(v: core::ComparisonLimit) -> Self {
        Self {
            kind: v.kind.into(),
            limit: v.limit,
            reached: v.reached,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SampleRecord {
    pub partition: i32,
    pub offset: i64,
    pub timestamp_ms: i64,
    pub record_count: i64,
    pub is_tombstone: bool,
    pub state: SampleRecordState,
    pub preview: Option<String>,
}

impl From<core::SampleRecord> for SampleRecord {
    fn from(v: core::SampleRecord) -> Self {
        Self {
            partition: v.partition,
            offset: v.offset,
            timestamp_ms: v.timestamp_ms,
            record_count: v.record_count,
            is_tombstone: v.is_tombstone,
            state: v.state.into(),
            preview: v.preview,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FieldDifference {
    pub path: String,
    pub kind: FieldDifferenceKind,
    pub value_a: Option<String>,
    pub value_b: Option<String>,
}

impl From<core::FieldDifference> for FieldDifference {
    fn from(v: core::FieldDifference) -> Self {
        Self {
            path: v.path,
            kind: v.kind.into(),
            value_a: v.value_a,
            value_b: v.value_b,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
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

impl From<core::ComparisonSample> for ComparisonSample {
    fn from(v: core::ComparisonSample) -> Self {
        Self {
            class: v.class.into(),
            reason: v.reason.map(Into::into),
            key: v.key,
            key_is_shortened: v.key_is_shortened,
            record_a: v.record_a.map(Into::into),
            record_b: v.record_b.map(Into::into),
            differences: v.differences.into_iter().map(Into::into).collect(),
            differences_total: v.differences_total,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FrequentField {
    pub path: String,
    pub samples: i64,
}

impl From<core::FrequentField> for FrequentField {
    fn from(v: core::FrequentField) -> Self {
        Self {
            path: v.path,
            samples: v.samples,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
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
    pub outdated_side: Option<ComparisonSideId>,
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
    pub compared_samples: i64,
    pub limits: Vec<ComparisonLimit>,
}

impl From<core::TopicComparisonReport> for TopicComparisonReport {
    fn from(v: core::TopicComparisonReport) -> Self {
        Self {
            side_a: v.side_a.into(),
            side_b: v.side_b.into(),
            depth: v.depth.into(),
            ignore_paths: v.ignore_paths,
            null_equals_missing: v.null_equals_missing,
            start_timestamp_ms: v.start_timestamp_ms,
            end_timestamp_ms: v.end_timestamp_ms,
            scan_started_at_ms: v.scan_started_at_ms,
            duration_ms: v.duration_ms,
            cancelled: v.cancelled,
            outdated_side: v.outdated_side.map(Into::into),
            verdict: v.verdict.into(),
            counts: v.counts.into(),
            sequence_reasons: v.sequence_reasons.into(),
            structure: v.structure.into(),
            partition_sequences: v
                .partition_sequences
                .map(|items| items.into_iter().map(Into::into).collect()),
            records_without_key_same: v.records_without_key_same,
            samples: v.samples.into_iter().map(Into::into).collect(),
            frequent_fields: v.frequent_fields.into_iter().map(Into::into).collect(),
            compared_samples: v.compared_samples,
            limits: v.limits.into_iter().map(Into::into).collect(),
        }
    }
}

/// The ignore paths that the field path notation cannot parse.
#[flutter_rust_bridge::frb(sync)]
pub fn invalid_comparison_ignore_paths(paths: Vec<String>) -> Vec<String> {
    core::invalid_ignore_paths(&paths)
}

/// The side whose newest record is too far behind the other one for a
/// meaningful comparison of the given window; `None` also when unknown.
#[flutter_rust_bridge::frb(sync)]
pub fn comparison_outdated_side(
    newest_a_ms: Option<i64>,
    newest_b_ms: Option<i64>,
    window_start_ms: Option<i64>,
    window_end_ms: Option<i64>,
) -> Option<ComparisonSideId> {
    core::outdated_side([newest_a_ms, newest_b_ms], window_start_ms, window_end_ms).map(Into::into)
}

/// Whether compaction may have removed records from a window that starts at
/// `window_start_ms`. Unknown settings are passed as `None`.
#[flutter_rust_bridge::frb(sync)]
pub fn comparison_compaction_risk(
    cleanup_policy: Option<String>,
    min_compaction_lag_ms: Option<i64>,
    window_start_ms: Option<i64>,
    now_ms: i64,
) -> CompactionRisk {
    core::compaction_risk(
        cleanup_policy.as_deref(),
        min_compaction_lag_ms,
        window_start_ms,
        now_ms,
    )
    .into()
}

static RUNNING: LazyLock<Mutex<HashMap<i64, Arc<AtomicBool>>>> = LazyLock::new(Mutex::default);

fn running() -> MutexGuard<'static, HashMap<i64, Arc<AtomicBool>>> {
    RUNNING.lock().unwrap_or_else(|e| e.into_inner())
}

/// Stops a running comparison. Its stream stays open and still delivers the
/// result of what was read, marked as cancelled.
#[flutter_rust_bridge::frb(sync)]
pub fn cancel_topic_comparison(comparison_id: i64) {
    if let Some(flag) = running().get(&comparison_id) {
        flag.store(true, Ordering::Relaxed);
    }
}

/// Compares two topics. The last event has the phase `Finished` and carries the
/// report, an error, or both when a side was lost while reading.
pub async fn compare_topic_contents(
    request: TopicComparisonRequest,
    sink: StreamSink<TopicComparisonProgress>,
) -> Result<()> {
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
    let cancel_flag = Arc::new(AtomicBool::new(false));
    let cancel_on_close = cancel_flag.clone();
    let comparison_id = request.comparison_id;
    running().insert(comparison_id, cancel_flag.clone());
    tokio::spawn(async move {
        while let Some(progress) = rx.recv().await {
            if sink.add(TopicComparisonProgress::from(progress)).is_err() {
                cancel_on_close.store(true, Ordering::Relaxed);
                break;
            }
        }
    });
    let kafka_sink = kafkalyzer_kafka::kafka_consumer::StreamSink::new(tx);
    let domain_request = request.to_domain();
    let result = tokio::task::spawn_blocking(move || {
        scan::compare_topic_contents(domain_request, kafka_sink, cancel_flag)
    })
    .await;
    running().remove(&comparison_id);
    result?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn request_maps_every_field() {
        let side = |topic: &str| TopicComparisonSide {
            profile: ClusterProfile {
                name: format!("cluster-{topic}"),
                ..Default::default()
            },
            topic: topic.to_string(),
            local_schemas: None,
        };
        let domain = TopicComparisonRequest {
            comparison_id: 1,
            side_a: side("a"),
            side_b: side("b"),
            options: TopicComparisonOptions {
                depth: ComparisonDepth::SequencePerKey,
                ignore_paths: vec!["ts".into()],
                null_equals_missing: true,
                start_timestamp_ms: Some(1),
                end_timestamp_ms: Some(2),
            },
        }
        .to_domain();
        assert_eq!(domain.side_a.topic, "a");
        assert_eq!(domain.side_b.profile.name, "cluster-b");
        assert_eq!(domain.depth, core::ComparisonDepth::SequencePerKey);
        assert_eq!(domain.options.ignore_paths, ["ts"]);
        assert!(domain.options.null_equals_missing);
        assert_eq!(domain.start_timestamp_ms, Some(1));
        assert_eq!(domain.end_timestamp_ms, Some(2));
    }

    #[test]
    fn progress_keeps_failure_side_and_report() {
        let progress = TopicComparisonProgress::from(scan::ComparisonProgress {
            phase: scan::ComparisonPhase::Finished,
            side_a: scan::SideProgress {
                records_read: 3,
                estimated_total: Some(5),
            },
            side_b: scan::SideProgress::default(),
            failure: Some(scan::ComparisonFailure {
                side: Some(core::Side::B),
                message: "lost".into(),
            }),
            report: Some(core::TopicComparisonReport {
                cancelled: true,
                counts: core::ClassCounts {
                    equal: 1,
                    only_in_a: 2,
                    only_in_b: 3,
                    structure_differs: 4,
                    value_differs: 5,
                    sequence_differs: 6,
                },
                samples: vec![core::ComparisonSample {
                    class: core::DifferenceClass::SequenceDiffers,
                    reason: Some(core::SequenceReason::OrderDiffers),
                    record_b: Some(core::SampleRecord {
                        offset: 9,
                        state: core::SampleRecordState::Gone,
                        ..Default::default()
                    }),
                    ..Default::default()
                }],
                partition_sequences: Some(vec![core::PartitionSequence::default()]),
                ..Default::default()
            }),
        });
        assert_eq!(progress.side_a.estimated_total, Some(5));
        assert_eq!(progress.side_b.estimated_total, None);
        assert_eq!(progress.error_side, Some(ComparisonSideId::B));
        let report = progress.report.unwrap();
        assert!(report.cancelled);
        assert_eq!(report.counts.sequence_differs, 6);
        assert_eq!(report.counts.structure_differs, 4);
        let sample = &report.samples[0];
        assert_eq!(sample.reason, Some(SequenceReason::OrderDiffers));
        assert_eq!(
            sample.record_b.as_ref().unwrap().state,
            SampleRecordState::Gone
        );
        assert_eq!(
            report.partition_sequences.unwrap()[0].result,
            PartitionSequenceResult::Unknown
        );
    }
}
