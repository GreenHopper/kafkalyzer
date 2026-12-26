//! Reads two topics in parallel and compares their records per key.

use crate::kafka_analyzer::resolve_scan_plan;
use crate::kafka_consumer::{
    create_sr_settings, decode_side_json, setup_schema_registry, shared_runtime, SchemaTypeCache,
    SrDecoders, StreamSink,
};
use crate::kafka_metadata::{describe_topic_configs, TopicConfigOutcome};
use crate::kafka_utils::create_config;
use crate::local_schema_loader::{load_topic_local_schemas, LoadedTopicLocalSchemas};
use crate::partition_scan::{
    assign_ranges, limit_fetch_size, worker_count, PartitionScan, RawRecord, ScanRecorder,
};
use crate::topic_time_range::fetch_topic_time_range;
use anyhow::Result;
use kafkalyzer_core::analysis_scope::AnalysisScope;
use kafkalyzer_core::kafka_types::{ClusterProfile, TopicLocalSchemas};
use kafkalyzer_core::topic_compare::{
    attach_samples, build_report, build_sample, fingerprint_key, fingerprint_value, CompareOptions,
    ComparisonDepth, CompiledCompareOptions, KeyTable, KeylessState, LoadedRecord, PartitionState,
    RecordFacts, ReportContext, SampleCandidate, SampleLoad, ShapeRegistry, Side, SideScan,
    TopicComparisonReport,
};
use rdkafka::consumer::{BaseConsumer, Consumer};
use rdkafka::error::KafkaError;
use rdkafka::topic_partition_list::{Offset, TopicPartitionList};
use rdkafka::ClientConfig;
use schema_registry_converter::async_impl::schema_registry::SrSettings;
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const TICK: Duration = Duration::from_millis(250);
/// A side that stays unreachable this long ends the comparison.
const GIVE_UP_AFTER: Duration = Duration::from_secs(30);
const NEWEST_PROBE_TIMEOUT: Duration = Duration::from_secs(10);
const SAMPLE_TIMEOUT: Duration = Duration::from_secs(5);
/// Stop loading samples of a side after this many timeouts in a row.
const MAX_SAMPLE_TIMEOUTS: usize = 3;

#[derive(Clone)]
pub struct ComparisonSide {
    pub profile: ClusterProfile,
    pub topic: String,
    pub local_schemas: Option<TopicLocalSchemas>,
}

#[derive(Clone)]
pub struct ComparisonRequest {
    pub side_a: ComparisonSide,
    pub side_b: ComparisonSide,
    pub depth: ComparisonDepth,
    pub options: CompareOptions,
    pub start_timestamp_ms: Option<i64>,
    pub end_timestamp_ms: Option<i64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ComparisonPhase {
    Reading,
    LoadingSamples,
    Finished,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct SideProgress {
    pub records_read: i64,
    /// From offset spans; `None` until the range is known.
    pub estimated_total: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ComparisonFailure {
    /// `None` when the request itself is invalid.
    pub side: Option<Side>,
    pub message: String,
}

#[derive(Debug, Clone)]
pub struct ComparisonProgress {
    pub phase: ComparisonPhase,
    pub side_a: SideProgress,
    pub side_b: SideProgress,
    pub failure: Option<ComparisonFailure>,
    /// Set with [`ComparisonPhase::Finished`]; also after a failure while
    /// reading, then marked as cancelled.
    pub report: Option<TopicComparisonReport>,
}

struct SideCounters {
    records_read: AtomicI64,
    estimated_total: AtomicI64,
}

impl SideCounters {
    fn new() -> Self {
        Self {
            records_read: AtomicI64::new(0),
            estimated_total: AtomicI64::new(-1),
        }
    }

    fn progress(&self) -> SideProgress {
        let total = self.estimated_total.load(Ordering::Relaxed);
        SideProgress {
            records_read: self.records_read.load(Ordering::Relaxed),
            estimated_total: (total >= 0).then_some(total),
        }
    }
}

/// State shared by the scans of both sides.
struct Comparison<'a> {
    request: &'a ComparisonRequest,
    options: CompiledCompareOptions,
    table: KeyTable,
    shapes: ShapeRegistry,
    counters: [SideCounters; 2],
    cancel_flag: &'a AtomicBool,
}

impl Comparison<'_> {
    fn is_cancelled(&self) -> bool {
        self.cancel_flag.load(Ordering::Relaxed)
    }

    fn progress(&self, phase: ComparisonPhase) -> ComparisonProgress {
        ComparisonProgress {
            phase,
            side_a: self.counters[0].progress(),
            side_b: self.counters[1].progress(),
            failure: None,
            report: None,
        }
    }
}

struct SideDecoding<'d> {
    decoders: Option<SrDecoders<'d>>,
    key_is_avro: bool,
    value_is_avro: bool,
    local: LoadedTopicLocalSchemas,
    schema_types: SchemaTypeCache,
}

impl<'d> SideDecoding<'d> {
    fn prepare(spec: &ComparisonSide, settings: Option<&'d SrSettings>) -> Self {
        let (decoders, key_is_avro, value_is_avro) = settings
            .and_then(|s| {
                setup_schema_registry(shared_runtime(), s, &spec.topic, &spec.profile).ok()
            })
            .unwrap_or((None, false, false));
        Self {
            decoders,
            key_is_avro,
            value_is_avro,
            local: load_topic_local_schemas(spec.local_schemas.as_ref()),
            schema_types: SchemaTypeCache::default(),
        }
    }

    /// Decoded key, or `None` when the key is not schema-encoded. The flag
    /// tells that a schema was expected but did not decode the key.
    fn key(&self, bytes: &[u8]) -> (Option<serde_json::Value>, bool) {
        if !self.key_is_avro && self.local.key.is_none() {
            return (None, false);
        }
        let json = decode_side_json(
            shared_runtime(),
            &self.decoders,
            &self.schema_types,
            bytes,
            self.local.key.as_ref(),
        );
        let failed = json.is_none();
        (json, failed)
    }

    /// JSON form of a value; the flag marks a schema-encoded value that could
    /// not be decoded.
    fn value(&self, bytes: &[u8]) -> (Option<serde_json::Value>, bool) {
        let has_wire_header = bytes.len() >= 5 && bytes[0] == 0;
        if !(self.value_is_avro || has_wire_header || self.local.value.is_some()) {
            return (serde_json::from_slice(bytes).ok(), false);
        }
        let json = decode_side_json(
            shared_runtime(),
            &self.decoders,
            &self.schema_types,
            bytes,
            self.local.value.as_ref(),
        );
        match json.or_else(|| serde_json::from_slice(bytes).ok()) {
            Some(json) => (Some(json), false),
            None => (None, has_wire_header || self.local.value.is_some()),
        }
    }
}

#[derive(Default)]
struct Tally {
    partitions: HashMap<i32, PartitionState>,
    keyless: KeylessState,
    undecoded_values: i64,
    undecoded_keys: i64,
    untracked_records: i64,
    oldest_timestamp_ms: Option<i64>,
    newest_timestamp_ms: Option<i64>,
}

struct CompareRecorder<'a, 'd> {
    side: Side,
    comparison: &'a Comparison<'a>,
    decoding: &'a SideDecoding<'d>,
    known_shapes: HashSet<u32>,
    unpublished: i64,
    tally: Tally,
}

impl<'a, 'd> CompareRecorder<'a, 'd> {
    fn new(side: Side, comparison: &'a Comparison<'a>, decoding: &'a SideDecoding<'d>) -> Self {
        Self {
            side,
            comparison,
            decoding,
            known_shapes: HashSet::new(),
            unpublished: 0,
            tally: Tally::default(),
        }
    }
}

impl ScanRecorder for CompareRecorder<'_, '_> {
    fn record(&mut self, record: RawRecord<'_>) {
        let request = self.comparison.request;
        let ts = record.timestamp_ms;
        if request.start_timestamp_ms.is_some_and(|start| ts < start)
            || request.end_timestamp_ms.is_some_and(|end| ts >= end)
        {
            return;
        }
        self.unpublished += 1;
        if ts > 0 {
            let oldest = self.tally.oldest_timestamp_ms.get_or_insert(ts);
            *oldest = (*oldest).min(ts);
            self.tally.newest_timestamp_ms = self.tally.newest_timestamp_ms.max(Some(ts));
        }

        let options = &self.comparison.options;
        let value = record.payload.map(|bytes| {
            let (json, undecoded) = self.decoding.value(bytes);
            self.tally.undecoded_values += i64::from(undecoded);
            let fingerprint = fingerprint_value(json.as_ref(), bytes, options);
            if let Some(json) = &json {
                // Bounded by the registry limit: a full registry learns nothing new.
                let shapes = &self.comparison.shapes;
                if !shapes.is_full() && self.known_shapes.insert(fingerprint.shape) {
                    shapes.register(fingerprint, json, options);
                }
            }
            fingerprint
        });
        let facts = RecordFacts {
            partition: record.partition,
            offset: record.offset,
            timestamp_ms: ts,
            value,
        };
        let key = record.key.map(|bytes| {
            let (json, undecoded) = self.decoding.key(bytes);
            self.tally.undecoded_keys += i64::from(undecoded);
            fingerprint_key(json.as_ref(), bytes)
        });
        self.tally
            .partitions
            .entry(record.partition)
            .or_default()
            .add(key.as_ref(), &facts);
        match key {
            Some(key) => {
                if !self.comparison.table.record(self.side, &key, &facts) {
                    self.tally.untracked_records += 1;
                }
            }
            None => self.tally.keyless.add(&facts),
        }
    }

    fn publish(&mut self) {
        self.comparison.counters[self.side.index()]
            .records_read
            .fetch_add(std::mem::take(&mut self.unpublished), Ordering::Relaxed);
    }
}

fn merge_tally(scan: &mut SideScan, tally: Tally) {
    for (partition, state) in tally.partitions {
        // A second source for a partition exists only for main queue records,
        // whose partition is marked as unordered: only the count is used then.
        scan.partitions
            .entry(partition)
            .and_modify(|existing| existing.count += state.count)
            .or_insert(state);
    }
    scan.keyless.merge(&tally.keyless);
    scan.undecoded_values += tally.undecoded_values;
    scan.undecoded_keys += tally.undecoded_keys;
    scan.untracked_records += tally.untracked_records;
    scan.oldest_timestamp_ms = [scan.oldest_timestamp_ms, tally.oldest_timestamp_ms]
        .into_iter()
        .flatten()
        .min();
    scan.newest_timestamp_ms = scan.newest_timestamp_ms.max(tally.newest_timestamp_ms);
}

/// Newest record of the whole topic; `None` when any partition is uncertain,
/// because a topic must not look older than it is.
fn newest_of_topic(spec: &ComparisonSide) -> Option<i64> {
    let range = fetch_topic_time_range(&spec.profile, &spec.topic, NEWEST_PROBE_TIMEOUT)
        .inspect_err(|e| log::warn!("Newest record of '{}' unknown: {e}", spec.topic))
        .ok()?;
    let is_certain = range.newest_known + range.partitions_empty == range.partitions_total;
    range
        .newest
        .filter(|_| is_certain)
        .map(|newest| newest.timestamp_ms)
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as i64)
}

fn consumer_config(profile: &ClusterProfile) -> ClientConfig {
    let mut config = create_config(profile);
    config.set("group.id", format!("kafkalyzer_compare_{}", now_ms()));
    config.set("enable.auto.commit", "false");
    config.set("enable.auto.offset.store", "false");
    config.set("auto.offset.reset", "earliest");
    config.set("enable.partition.eof", "true");
    config.set("fetch.wait.max.ms", "50");
    config
}

/// `cleanup.policy` and `min.compaction.lag.ms`; unknown stays `None`.
fn read_compaction_config(spec: &ComparisonSide) -> (Option<String>, Option<i64>) {
    let entries = match describe_topic_configs(spec.profile.clone(), vec![spec.topic.clone()]) {
        Ok(results) => match results.into_iter().next().map(|r| r.outcome) {
            Some(TopicConfigOutcome::Available(entries)) => entries,
            _ => Vec::new(),
        },
        Err(error) => {
            log::warn!(
                "Topic configuration of '{}' unavailable: {error}",
                spec.topic
            );
            Vec::new()
        }
    };
    let value = |name: &str| {
        entries
            .iter()
            .find(|e| e.name == name)
            .and_then(|e| e.value.clone())
    };
    (
        value("cleanup.policy"),
        value("min.compaction.lag.ms").and_then(|v| v.parse().ok()),
    )
}

struct SideResult {
    scan: SideScan,
    /// Why reading stopped early.
    failure: Option<String>,
}

fn scan_side(
    side: Side,
    spec: &ComparisonSide,
    comparison: &Comparison<'_>,
    decoding: &SideDecoding<'_>,
) -> Result<SideResult> {
    let mut config = consumer_config(&spec.profile);
    config.set("fetch.message.max.bytes", "10485760"); // 10MB
    config.set("queued.min.messages", "100000");
    limit_fetch_size(&mut config);
    // Cap prefetch memory per partition (librdkafka default is 64MB/partition)
    config.set("queued.max.messages.kbytes", "16384"); // 16MB
    let consumer: Arc<BaseConsumer> = Arc::new(config.create()?);

    let scope = AnalysisScope {
        start_timestamp_ms: comparison.request.start_timestamp_ms,
        end_timestamp_ms: comparison.request.end_timestamp_ms,
        ..Default::default()
    };
    let plan = resolve_scan_plan(&spec.profile, Some(&consumer), &spec.topic, &scope)?.plan;
    if plan.ranges.is_empty() {
        let reasons: Vec<String> = plan
            .unreadable
            .iter()
            .map(|u| format!("partition {}: {}", u.partition, u.reason))
            .collect();
        anyhow::bail!("No partition readable ({})", reasons.join("; "));
    }
    let counters = &comparison.counters[side.index()];
    counters
        .estimated_total
        .store(plan.planned_total, Ordering::Relaxed);

    let (cleanup_policy, min_compaction_lag_ms) = read_compaction_config(spec);
    let mut scan = SideScan {
        topic: spec.topic.clone(),
        cluster_name: spec.profile.name.clone(),
        partition_ids: plan
            .ranges
            .iter()
            .map(|r| r.partition)
            .chain(plan.unreadable.iter().map(|u| u.partition))
            .collect(),
        cleanup_policy,
        min_compaction_lag_ms,
        unreadable: plan.unreadable,
        ..Default::default()
    };

    let tasks = assign_ranges(&consumer, &spec.topic, &plan.ranges)?;
    let mut failure = None;
    if !tasks.is_empty() {
        let recorder = || CompareRecorder::new(side, comparison, decoding);
        let mut workers: Vec<_> = (0..worker_count(&tasks)).map(|_| recorder()).collect();
        let mut main = recorder();
        let watermark_client: BaseConsumer = config.create()?;
        let outcome = PartitionScan {
            consumer: &consumer,
            watermark_client: &watermark_client,
            topic: &spec.topic,
            cancel_flag: comparison.cancel_flag,
            give_up_after: Some(GIVE_UP_AFTER),
        }
        .run(tasks, &mut workers, &mut main, |_| true);
        main.publish();
        scan.unordered = outcome.main_queue_records.into_keys().collect();
        failure = outcome.failure;
        for recorder in workers.into_iter().chain([main]) {
            merge_tally(&mut scan, recorder.tally);
        }
    }
    scan.records_read = counters.records_read.load(Ordering::Relaxed);
    if scan.records_read == 0 && failure.is_none() && !comparison.is_cancelled() {
        scan.newest_timestamp_ms = newest_of_topic(spec);
    }
    Ok(SideResult { scan, failure })
}

/// Indexes of the candidates with a record on `side`, in reading order.
fn sample_order(candidates: &[SampleCandidate], side: Side) -> Vec<usize> {
    let state = |i: usize| &candidates[i].states[side.index()];
    let mut order: Vec<usize> = (0..candidates.len())
        .filter(|&i| state(i).is_seen())
        .collect();
    order.sort_by_key(|&i| (state(i).partition(), state(i).offset()));
    order
}

enum ReadOutcome {
    Found(SampleLoad),
    TimedOut,
}

fn read_sample(
    consumer: &BaseConsumer,
    topic: &str,
    (partition, offset): (i32, i64),
    cancel_flag: &AtomicBool,
    decode: &mut dyn FnMut(RawRecord<'_>) -> LoadedRecord,
) -> Result<ReadOutcome, KafkaError> {
    let mut tpl = TopicPartitionList::new();
    tpl.add_partition_offset(topic, partition, Offset::Offset(offset))?;
    consumer.assign(&tpl)?;
    let deadline = Instant::now() + SAMPLE_TIMEOUT;
    while Instant::now() < deadline && !cancel_flag.load(Ordering::Relaxed) {
        match consumer.poll(Duration::from_millis(50)) {
            Some(Ok(msg)) => {
                let record = RawRecord::from_message(&msg);
                if record.partition != partition || record.offset < offset {
                    continue;
                }
                return Ok(ReadOutcome::Found(sample_load(offset, record, decode)));
            }
            Some(Err(KafkaError::PartitionEOF(p))) if p == partition => {
                return Ok(ReadOutcome::Found(SampleLoad::Gone));
            }
            Some(Err(_)) | None => {}
        }
    }
    Ok(ReadOutcome::TimedOut)
}

/// The broker skips to the next record when the wanted one no longer exists.
fn sample_load(
    wanted_offset: i64,
    record: RawRecord<'_>,
    decode: &mut dyn FnMut(RawRecord<'_>) -> LoadedRecord,
) -> SampleLoad {
    if record.offset == wanted_offset {
        SampleLoad::Loaded(decode(record))
    } else {
        SampleLoad::Gone
    }
}

fn text_or_hex(bytes: &[u8]) -> (Cow<'_, str>, bool) {
    match std::str::from_utf8(bytes) {
        Ok(text) => (text.into(), true),
        Err(_) => (hex::encode(bytes).into(), false),
    }
}

fn load_side_samples(
    side: Side,
    spec: &ComparisonSide,
    comparison: &Comparison<'_>,
    decoding: &SideDecoding<'_>,
    candidates: &[SampleCandidate],
) -> Vec<SampleLoad> {
    let mut loads = vec![SampleLoad::NotLoaded; candidates.len()];
    let order = sample_order(candidates, side);
    if order.is_empty() {
        return loads;
    }
    let mut config = consumer_config(&spec.profile);
    // Every read needs one record, so prefetching would only waste traffic.
    config.set("queued.min.messages", "1");
    config.set("queued.max.messages.kbytes", "1024");
    // The default pauses fetching for a second once this small queue is full.
    config.set("fetch.queue.backoff.ms", "1");
    let consumer: BaseConsumer = match config.create() {
        Ok(consumer) => consumer,
        Err(error) => {
            log::warn!("Samples of '{}' not loaded: {error}", spec.topic);
            return loads;
        }
    };
    let mut decode = |record: RawRecord<'_>| {
        let json = record.payload.and_then(|b| decoding.value(b).0);
        let key = record.key.map(|bytes| match decoding.key(bytes).0 {
            Some(serde_json::Value::String(text)) => (text, true),
            Some(json) => (json.to_string(), true),
            None => {
                let (text, is_text) = text_or_hex(bytes);
                (text.into_owned(), is_text)
            }
        });
        LoadedRecord {
            text: match (&json, record.payload) {
                (None, Some(bytes)) => Some(text_or_hex(bytes).0.into_owned()),
                _ => None,
            },
            json,
            key_is_text: key.as_ref().is_some_and(|k| k.1),
            key_text: key.map(|k| k.0),
        }
    };
    let mut timeouts = 0;
    for i in order {
        let state = &candidates[i].states[side.index()];
        let location = (state.partition(), state.offset());
        let outcome = read_sample(
            &consumer,
            &spec.topic,
            location,
            comparison.cancel_flag,
            &mut decode,
        );
        match outcome {
            Ok(ReadOutcome::Found(load)) => {
                loads[i] = load;
                timeouts = 0;
            }
            Ok(ReadOutcome::TimedOut) => timeouts += 1,
            Err(error) => {
                log::warn!("Sample of '{}' not loaded: {error}", spec.topic);
                timeouts += 1;
            }
        }
        if comparison.is_cancelled() || timeouts >= MAX_SAMPLE_TIMEOUTS {
            break;
        }
    }
    loads
}

/// Runs both jobs in parallel and reports progress until both are done.
fn run_both<T: Send>(
    comparison: &Comparison<'_>,
    phase: ComparisonPhase,
    sink: &StreamSink<ComparisonProgress>,
    job: impl Fn(Side) -> T + Sync,
) -> [T; 2] {
    std::thread::scope(|s| {
        let job = &job;
        let handles = [Side::A, Side::B].map(|side| s.spawn(move || job(side)));
        let mut last_tick: Option<Instant> = None;
        while handles.iter().any(|h| !h.is_finished()) {
            if last_tick.is_none_or(|t| t.elapsed() >= TICK) {
                if sink.add(comparison.progress(phase)).is_err() {
                    comparison.cancel_flag.store(true, Ordering::Relaxed);
                }
                last_tick = Some(Instant::now());
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        handles.map(|h| h.join().unwrap_or_else(|e| std::panic::resume_unwind(e)))
    })
}

/// What both scans mean for the outcome: the failure to report, if any, and
/// the scans to build a report from, if both sides were read at all.
fn conclude(
    results: [Result<SideResult>; 2],
) -> (Option<ComparisonFailure>, Option<[SideScan; 2]>) {
    let mut failure = None;
    let mut scans = Vec::new();
    for (side, result) in [Side::A, Side::B].into_iter().zip(results) {
        let message = match result {
            Ok(result) => {
                scans.push(result.scan);
                result.failure
            }
            Err(error) => Some(error.to_string()),
        };
        if let Some(message) = message {
            failure.get_or_insert(ComparisonFailure {
                side: Some(side),
                message,
            });
        }
    }
    (failure, scans.try_into().ok())
}

/// Compares two topics and streams progress; the last event carries the report
/// or the failure. Setting `cancel_flag` ends the comparison with what was read.
pub fn compare_topic_contents(
    request: ComparisonRequest,
    sink: StreamSink<ComparisonProgress>,
    cancel_flag: Arc<AtomicBool>,
) -> Result<()> {
    let started = Instant::now();
    let scan_started_at_ms = now_ms();
    let scope = AnalysisScope {
        start_timestamp_ms: request.start_timestamp_ms,
        end_timestamp_ms: request.end_timestamp_ms,
        ..Default::default()
    };
    let compiled = CompiledCompareOptions::compile(&request.options)
        .and_then(|options| scope.validate().map(|()| options));
    let options = match compiled {
        Ok(options) => options,
        Err(message) => {
            sink.add(ComparisonProgress {
                phase: ComparisonPhase::Finished,
                side_a: SideProgress::default(),
                side_b: SideProgress::default(),
                failure: Some(ComparisonFailure {
                    side: None,
                    message,
                }),
                report: None,
            })
            .ok();
            return Ok(());
        }
    };
    let comparison = Comparison {
        request: &request,
        options,
        table: KeyTable::default(),
        shapes: ShapeRegistry::default(),
        counters: [SideCounters::new(), SideCounters::new()],
        cancel_flag: &cancel_flag,
    };
    let specs = [&request.side_a, &request.side_b];
    let settings = specs.map(|spec| create_sr_settings(&spec.profile));
    let decodings = run_both(&comparison, ComparisonPhase::Reading, &sink, |side| {
        SideDecoding::prepare(specs[side.index()], settings[side.index()].as_ref())
    });

    let results = run_both(&comparison, ComparisonPhase::Reading, &sink, |side| {
        let i = side.index();
        let result = scan_side(side, specs[i], &comparison, &decodings[i]);
        if !matches!(&result, Ok(r) if r.failure.is_none()) {
            // Without this side there is nothing to compare: stop the other one.
            comparison.cancel_flag.store(true, Ordering::Relaxed);
        }
        result
    });

    let (failure, scans) = conclude(results);
    let mut finished = comparison.progress(ComparisonPhase::Finished);
    finished.failure = failure;
    if let Some([scan_a, scan_b]) = scans {
        let cancelled = comparison.is_cancelled();
        let context = ReportContext {
            depth: request.depth,
            ignore_paths: request.options.ignore_paths.clone(),
            null_equals_missing: request.options.null_equals_missing,
            start_timestamp_ms: request.start_timestamp_ms,
            end_timestamp_ms: request.end_timestamp_ms,
            scan_started_at_ms,
            duration_ms: 0,
            cancelled,
        };
        let (mut report, candidates) = build_report(
            &comparison.table,
            &comparison.shapes,
            &scan_a,
            &scan_b,
            context,
        );
        let mut loads = [Side::A, Side::B].map(|_| vec![SampleLoad::NotLoaded; candidates.len()]);
        if !cancelled && !candidates.is_empty() {
            loads = run_both(
                &comparison,
                ComparisonPhase::LoadingSamples,
                &sink,
                |side| {
                    let i = side.index();
                    load_side_samples(side, specs[i], &comparison, &decodings[i], &candidates)
                },
            );
        }
        let [loads_a, loads_b] = loads;
        let samples = candidates
            .iter()
            .zip(loads_a.into_iter().zip(loads_b))
            .map(|(candidate, (a, b))| build_sample(candidate, &[a, b], &comparison.options))
            .collect();
        attach_samples(&mut report, samples);
        report.duration_ms = started.elapsed().as_millis() as i64;
        finished.report = Some(report);
    }
    sink.add(finished).ok();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use kafkalyzer_core::topic_compare::{
        ComparisonVerdict, DifferenceClass, PartitionSequenceResult, SampleRecordState,
        SequenceReasonCounts, StructureDifferenceKind,
    };

    fn side(topic: &str) -> ComparisonSide {
        ComparisonSide {
            profile: ClusterProfile {
                name: "integration".to_string(),
                bootstrap_servers: "localhost:9094".to_string(),
                security_protocol: Some("PLAINTEXT".to_string()),
                ..Default::default()
            },
            topic: topic.to_string(),
            local_schemas: None,
        }
    }

    fn request(a: &str, b: &str, depth: ComparisonDepth) -> ComparisonRequest {
        ComparisonRequest {
            side_a: side(a),
            side_b: side(b),
            depth,
            options: CompareOptions::default(),
            start_timestamp_ms: None,
            end_timestamp_ms: None,
        }
    }

    fn comparison<'a>(request: &'a ComparisonRequest, cancel: &'a AtomicBool) -> Comparison<'a> {
        Comparison {
            request,
            options: CompiledCompareOptions::default(),
            table: KeyTable::default(),
            shapes: ShapeRegistry::default(),
            counters: [SideCounters::new(), SideCounters::new()],
            cancel_flag: cancel,
        }
    }

    fn no_schemas() -> SideDecoding<'static> {
        SideDecoding {
            decoders: None,
            key_is_avro: false,
            value_is_avro: false,
            local: LoadedTopicLocalSchemas::default(),
            schema_types: SchemaTypeCache::default(),
        }
    }

    fn raw<'a>(
        offset: i64,
        timestamp_ms: i64,
        key: Option<&'a [u8]>,
        payload: Option<&'a [u8]>,
    ) -> RawRecord<'a> {
        RawRecord {
            partition: 0,
            offset,
            timestamp_ms,
            key,
            payload,
        }
    }

    #[test]
    fn recorder_fills_table_and_counters_and_honours_the_window() {
        let mut request = request("a", "b", ComparisonDepth::SequencePerKey);
        request.start_timestamp_ms = Some(100);
        request.end_timestamp_ms = Some(200);
        let cancel = AtomicBool::new(false);
        let comparison = comparison(&request, &cancel);
        let decoding = no_schemas();
        let mut recorder = CompareRecorder::new(Side::A, &comparison, &decoding);
        recorder.record(raw(0, 99, Some(b"early"), Some(b"1")));
        recorder.record(raw(1, 150, Some(b"k"), Some(br#"{"a":1}"#)));
        recorder.record(raw(2, 120, Some(b"k"), None));
        recorder.record(raw(3, 160, None, Some(b"x")));
        recorder.record(raw(4, 160, Some(b"avro"), Some(b"\0\0\0\0\x07data")));
        recorder.record(raw(5, 200, Some(b"late"), Some(b"1")));
        recorder.publish();

        assert_eq!(comparison.counters[0].progress().records_read, 4);
        assert_eq!(comparison.table.len(), 2);
        assert_eq!(comparison.shapes.snapshot().len(), 1);
        let mut scan = SideScan::default();
        merge_tally(&mut scan, recorder.tally);
        assert_eq!(scan.keyless.count, 1);
        assert_eq!(scan.undecoded_values, 1);
        assert_eq!(scan.undecoded_keys, 0);
        assert_eq!(scan.oldest_timestamp_ms, Some(120));
        assert_eq!(scan.newest_timestamp_ms, Some(160));
        assert_eq!(scan.partitions[&0].count, 4);
    }

    #[test]
    fn a_failing_side_is_named_and_decides_whether_a_report_exists() {
        let ok = || {
            Ok(SideResult {
                scan: SideScan::default(),
                failure: None,
            })
        };
        assert!(matches!(conclude([ok(), ok()]), (None, Some(_))));

        let (failure, scans) = conclude([ok(), Err(anyhow::anyhow!("topic missing"))]);
        assert_eq!(
            failure,
            Some(ComparisonFailure {
                side: Some(Side::B),
                message: "topic missing".into()
            })
        );
        assert!(scans.is_none());

        let lost = Ok(SideResult {
            scan: SideScan::default(),
            failure: Some("connection lost".into()),
        });
        let (failure, scans) = conclude([lost, ok()]);
        assert_eq!(failure.unwrap().side, Some(Side::A));
        assert!(scans.is_some());
    }

    #[test]
    fn samples_are_read_in_partition_and_offset_order() {
        let table = KeyTable::default();
        let positions = [(1, 5), (0, 9), (1, 2)];
        for (i, (partition, offset)) in positions.iter().enumerate() {
            let facts = RecordFacts {
                partition: *partition,
                offset: *offset,
                timestamp_ms: 1,
                value: None,
            };
            table.record(Side::A, &[i as u8; 16], &facts);
        }
        let scan = SideScan::default();
        let context = ReportContext {
            depth: ComparisonDepth::SequencePerKey,
            ..Default::default()
        };
        let (_, candidates) =
            build_report(&table, &ShapeRegistry::default(), &scan, &scan, context);
        let read: Vec<_> = sample_order(&candidates, Side::A)
            .into_iter()
            .map(|i| candidates[i].states[0])
            .map(|s| (s.partition(), s.offset()))
            .collect();
        assert_eq!(read, [(0, 9), (1, 2), (1, 5)]);
        assert!(sample_order(&candidates, Side::B).is_empty());
    }

    #[test]
    fn a_skipped_offset_means_the_record_is_gone() {
        let mut decode = |_: RawRecord<'_>| LoadedRecord {
            key_text: None,
            key_is_text: false,
            json: None,
            text: None,
        };
        let hit = sample_load(7, raw(7, 1, None, None), &mut decode);
        assert!(matches!(hit, SampleLoad::Loaded(_)));
        let skipped = sample_load(7, raw(8, 1, None, None), &mut decode);
        assert_eq!(skipped, SampleLoad::Gone);
    }

    fn run(request: ComparisonRequest) -> ComparisonProgress {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let cancel = Arc::new(AtomicBool::new(false));
        compare_topic_contents(request, StreamSink::new(tx), cancel).unwrap();
        let mut last = None;
        while let Ok(progress) = rx.try_recv() {
            last = Some(progress);
        }
        last.unwrap()
    }

    #[test]
    fn an_invalid_request_fails_without_reading() {
        let mut request = request("a", "b", ComparisonDepth::LatestPerKey);
        request.options.ignore_paths = vec!["$".into()];
        let last = run(request);
        assert_eq!(last.failure.unwrap().side, None);
        assert!(last.report.is_none());
    }

    #[test]
    #[ignore = "broker test: run scripts/kafka_integration_tests.sh"]
    fn latest_depth_classifies_the_compare_fixtures() {
        let last = run(request(
            "compare-a",
            "compare-b",
            ComparisonDepth::LatestPerKey,
        ));
        assert_eq!(last.failure, None);
        let report = last.report.unwrap();
        let counts = &report.counts;
        assert_eq!(counts.equal, 3);
        assert_eq!((counts.only_in_a, counts.only_in_b), (1, 1));
        assert_eq!((counts.structure_differs, counts.value_differs), (1, 1));
        assert_eq!(counts.sequence_differs, 0);
        assert_eq!(report.verdict, ComparisonVerdict::Differences);
        assert_eq!(report.side_a.records_read, 13);
        assert_eq!(report.side_a.records_without_key, 1);
        assert_eq!(report.side_a.cleanup_policy.as_deref(), Some("delete"));
        assert_eq!(report.structure.fields.len(), 1);
        assert_eq!(report.structure.fields[0].path, "legacy");
        assert_eq!(
            report.structure.fields[0].kind,
            StructureDifferenceKind::OnlyInA
        );
        let sample = report
            .samples
            .iter()
            .find(|s| s.class == DifferenceClass::ValueDiffers)
            .unwrap();
        assert_eq!(sample.key.as_deref(), Some("value"));
        assert_eq!(
            sample.record_a.as_ref().unwrap().state,
            SampleRecordState::Loaded
        );
        assert_eq!(sample.differences[0].path, "v");
        assert_eq!(sample.differences[0].value_a.as_deref(), Some("1"));
        assert_eq!(sample.differences[0].value_b.as_deref(), Some("2"));
    }

    #[test]
    #[ignore = "broker test: run scripts/kafka_integration_tests.sh"]
    fn sequence_depth_classifies_the_compare_fixtures() {
        let last = run(request(
            "compare-a",
            "compare-b",
            ComparisonDepth::SequencePerKey,
        ));
        let report = last.report.unwrap();
        // "same" and "gone": a deleted key is still a compared sequence.
        assert_eq!(report.counts.equal, 2);
        assert_eq!(report.counts.sequence_differs, 2);
        assert_eq!(report.counts.differing(), 6);
        assert_eq!(
            report.sequence_reasons,
            SequenceReasonCounts {
                count_differs: 1,
                order_differs: 1,
                earlier_record_differs: 0
            }
        );
        assert_eq!(report.records_without_key_same, Some(true));
        let partitions = report.partition_sequences.unwrap();
        assert_eq!(partitions.len(), 1);
        assert_eq!(partitions[0].result, PartitionSequenceResult::Differs);
        assert_eq!(report.side_a.order_not_verifiable_keys, 0);
    }

    #[test]
    #[ignore = "broker test: run scripts/kafka_integration_tests.sh"]
    fn a_topic_has_the_same_content_and_order_as_itself() {
        let topic = "analysis-spread-6p";
        let last = run(request(topic, topic, ComparisonDepth::SequencePerKey));
        let report = last.report.unwrap();
        assert_eq!(report.counts.equal, 6_000);
        assert_eq!(report.verdict, ComparisonVerdict::Identical);
        assert!(report
            .partition_sequences
            .unwrap()
            .iter()
            .all(|p| p.result == PartitionSequenceResult::Same));
    }

    #[test]
    #[ignore = "broker test: run scripts/kafka_integration_tests.sh"]
    fn a_side_without_records_in_the_window_is_outdated() {
        let newest = |topic| newest_of_topic(&side(topic)).unwrap();
        // The fixtures were written at different moments; the window starts
        // after the older one.
        let (a, b) = (newest("compare-a"), newest("compare-b"));
        let (older, start) = if a < b {
            (Side::A, a + 1)
        } else {
            (Side::B, b + 1)
        };
        let mut request = request("compare-a", "compare-b", ComparisonDepth::LatestPerKey);
        request.start_timestamp_ms = Some(start);
        let report = run(request).report.unwrap();
        assert_eq!(report.outdated_side, Some(older));
        let summary = [&report.side_a, &report.side_b][older.index()];
        assert_eq!(summary.records_read, 0);
        assert_eq!(summary.newest_timestamp_ms, Some(a.min(b)));
    }

    #[test]
    #[ignore = "broker test: run scripts/kafka_integration_tests.sh"]
    fn a_missing_topic_is_an_error_of_its_side() {
        let last = run(request(
            "compare-a",
            "no-such-topic",
            ComparisonDepth::LatestPerKey,
        ));
        assert_eq!(last.failure.unwrap().side, Some(Side::B));
        assert!(last.report.is_none());
    }
}
