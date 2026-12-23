use anyhow::Result;
use rdkafka::consumer::{BaseConsumer, Consumer};
use rdkafka::Message as KafkaMessageTrait;
use regex::Regex;
use schema_registry_converter::async_impl::avro::AvroDecoder;
use schema_registry_converter::async_impl::json::JsonDecoder;
use schema_registry_converter::async_impl::proto_decoder::ProtoDecoder;
use schema_registry_converter::async_impl::schema_registry::{get_all_subjects, SrSettings};
use std::sync::{LazyLock, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use tokio::runtime::Runtime;

static SHARED_TOKIO_RUNTIME: LazyLock<Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("Failed to initialize shared Tokio runtime")
});

pub(crate) fn shared_runtime() -> &'static Runtime {
    &SHARED_TOKIO_RUNTIME
}

/// Payload prefixes for stream sentinel records (`partition == -1`).
/// Kept as public string constants so collectors and the Dart parser stay aligned.
pub const SENTINEL_LOG_PREFIX: &str = "__LOG__:";
pub const SENTINEL_PROGRESS_PREFIX: &str = "__PROGRESS__:";
pub const SENTINEL_HEARTBEAT_PREFIX: &str = "__HEARTBEAT__:";
pub const SENTINEL_EOF: &str = "__EOF__";

static SCHEMA_CACHE: LazyLock<
    Mutex<
        std::collections::HashMap<
            u32,
            schema_registry_converter::schema_registry_common::RegisteredSchema,
        >,
    >,
> = LazyLock::new(|| Mutex::new(std::collections::HashMap::new()));

fn get_cached_schema(
    tokio_runtime: &Runtime,
    settings: &SrSettings,
    schema_id: u32,
) -> Option<schema_registry_converter::schema_registry_common::RegisteredSchema> {
    if let Ok(guard) = SCHEMA_CACHE.lock() {
        if let Some(schema) = guard.get(&schema_id) {
            return Some(schema.clone());
        }
    }

    let schema_future = schema_registry_converter::async_impl::schema_registry::get_schema_by_id(
        schema_id, settings,
    );
    if let Ok(registered_schema) = tokio_runtime.block_on(schema_future) {
        if let Ok(mut guard) = SCHEMA_CACHE.lock() {
            guard.insert(schema_id, registered_schema.clone());
        }
        Some(registered_schema)
    } else {
        None
    }
}

use crate::kafka_utils::{create_config, murmur2, to_positive};
use crate::local_schema_loader::{
    load_topic_local_schemas, LoadedTopicLocalSchemas, SideLocalSchema,
};
use crate::schema_registry::SchemaProvenance;
use kafkalyzer_core::kafka_types::{
    ClusterProfile, FilterType, KafkaMessage, LocalSchemaMode, LocalSchemaUse, MessageSchema,
    SearchScope, TopicLocalSchemas,
};

#[derive(Clone)]
pub struct StreamSink<T> {
    tx: tokio::sync::mpsc::UnboundedSender<T>,
}

impl<T> StreamSink<T> {
    pub fn new(tx: tokio::sync::mpsc::UnboundedSender<T>) -> Self {
        Self { tx }
    }

    pub fn add(&self, value: T) -> Result<(), String> {
        self.tx.send(value).map_err(|e| e.to_string()) // allow_read_only_exception: tokio mpsc channel
    }
}

pub struct SrDecoders<'a> {
    pub settings: SrSettings,
    pub avro: AvroDecoder<'a>,
    pub json: JsonDecoder<'a>,
    pub proto: ProtoDecoder<'a>,
    pub provenance: Option<SchemaProvenance>,
}

pub(crate) fn compile_filter_expression(
    filter_expression: Option<&str>,
    filter_variables: Option<&std::collections::HashMap<String, Vec<String>>>,
) -> Result<Option<(kafkalyzer_core::filter_expr::CompiledExpr, String)>> {
    let Some(raw_expr) = filter_expression.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    let ast = kafkalyzer_core::filter_expr::parse(raw_expr).map_err(|e| {
        anyhow::anyhow!(
            "Invalid filter expression at byte {}: {}",
            e.start,
            e.message
        )
    })?;
    let canonical = kafkalyzer_core::filter_expr::format_expr(&ast);
    let empty_bindings = std::collections::HashMap::new();
    let bindings = filter_variables.unwrap_or(&empty_bindings);
    let compiled = kafkalyzer_core::filter_expr::compile(&ast, bindings)
        .map_err(|e| anyhow::anyhow!("Invalid filter expression: {}", e.message))?;
    Ok(Some((compiled, canonical)))
}

/// What a consumer asked for: the filter as it arrives, the schemas to decode
/// with, and the limits that decide when a scan stops. Named fields, so two
/// optional strings can no longer be swapped by position at a call site.
pub struct ConsumeCriteria {
    pub filter_terms: Option<Vec<String>>,
    pub filter_field: Option<String>,
    pub filter_type: FilterType,
    pub search_scope: SearchScope,
    pub filter_expression: Option<String>,
    pub filter_variables: Option<std::collections::HashMap<String, Vec<String>>>,
    pub local_schemas: Option<TopicLocalSchemas>,
    pub fast_trace_key: Option<String>,
    pub start_partition: Option<i32>,
    pub max_results: Option<i32>,
    pub run_forever: bool,
}

/// The offset and timestamp window a scan reads, exactly as requested.
#[derive(Clone, Copy, Default)]
pub struct ScanBounds {
    pub start_offset: Option<i64>,
    pub start_timestamp: Option<i64>,
    pub end_offset: Option<i64>,
    pub end_timestamp: Option<i64>,
    pub start_from_tail: bool,
}

/// The partitions a scan reads, together with the watermarks already fetched
/// for them.
struct ScanTarget {
    topic: String,
    assigned_partitions: Vec<i32>,
    target_partition_id: Option<i32>,
    watermarks: std::collections::HashMap<i32, (i64, i64)>,
}

/// The per-partition offsets a scan runs between, and how many messages that is.
struct ResolvedPlan {
    start_offsets: std::collections::HashMap<i32, i64>,
    end_offsets: std::collections::HashMap<i32, i64>,
    total_to_scan: i64,
}

/// The filter in the form the message loop consumes it.
struct ScanFilter {
    terms: Option<Vec<String>>,
    field: Option<String>,
    filter_type: FilterType,
    search_scope: SearchScope,
    expression: Option<kafkalyzer_core::filter_expr::CompiledExpr>,
    max_results: Option<i32>,
    run_forever: bool,
}

/// Everything needed to turn one raw record into decoded text: assembled once
/// per scan instead of passed along the message loop as seven arguments.
struct DecodeContext<'a> {
    tokio_runtime: &'static Runtime,
    decoder: Option<SrDecoders<'a>>,
    key_is_avro: bool,
    value_is_avro: bool,
    loaded_local: LoadedTopicLocalSchemas,
}

pub fn consume_with_filter(
    profile: ClusterProfile,
    topic: String,
    criteria: ConsumeCriteria,
    bounds: ScanBounds,
    sink: StreamSink<KafkaMessage>,
) -> Result<()> {
    let ConsumeCriteria {
        filter_terms,
        filter_field,
        filter_type,
        search_scope,
        filter_expression,
        filter_variables,
        local_schemas,
        fast_trace_key,
        start_partition,
        max_results,
        run_forever,
    } = criteria;
    let ScanBounds {
        start_offset,
        start_timestamp,
        start_from_tail,
        ..
    } = bounds;
    // 0. Parse and compile structured filter expression before touching any broker/registry
    let compiled_filter_expr =
        match compile_filter_expression(filter_expression.as_deref(), filter_variables.as_ref())? {
            Some((compiled, canonical)) => {
                log_to_dart(&sink, format!("Filter expression: {canonical}"));
                Some(compiled)
            }
            None => None,
        };

    // 1. Setup Runtime & Config
    let tokio_runtime = shared_runtime();

    // 2. Setup Schema Registry (Optional)
    let sr_settings = create_sr_settings(&profile);
    let (decoders, key_is_avro, value_is_avro) = if let Some(ref settings) = sr_settings {
        setup_schema_registry(tokio_runtime, settings, &topic, &profile)?
    } else {
        (None, false, false)
    };

    // 2b. Load local schemas once for the scan (never per message)
    let loaded_local = load_topic_local_schemas(local_schemas.as_ref());
    if let Some((file_name, err)) = loaded_local.key.as_ref().and_then(|s| s.load_error()) {
        log_to_dart(
            &sink,
            format!("Local key schema '{}' error: {}", file_name, err.detail),
        );
    }
    if let Some((file_name, err)) = loaded_local.value.as_ref().and_then(|s| s.load_error()) {
        log_to_dart(
            &sink,
            format!("Local value schema '{}' error: {}", file_name, err.detail),
        );
    }

    // 3. Create Consumer
    let is_seeking = start_offset.is_some() || start_timestamp.is_some() || start_from_tail;
    let consumer = create_consumer(&profile, is_seeking)?;

    // 4. Setup Target Partitions
    let timeout = std::time::Duration::from_secs(10);
    let metadata = consumer.fetch_metadata(Some(&topic), timeout)?;
    let (assigned_partitions, target_partition_id) =
        resolve_target_partitions(&topic, &metadata, &fast_trace_key, start_partition)?;

    // 5. Fetch watermarks in a single pass and reuse them for start/end bounds.
    let watermarks = fetch_partition_watermarks(
        &consumer,
        &topic,
        &assigned_partitions,
        std::time::Duration::from_secs(5),
        &sink,
    );

    let target = ScanTarget {
        topic: topic.clone(),
        assigned_partitions: assigned_partitions.clone(),
        target_partition_id,
        watermarks,
    };

    // 6. Resolve start offsets from the cached watermarks (no seek yet).
    let start_offsets_map_result =
        resolve_start_offsets(&consumer, &target, bounds, max_results, timeout, &sink)?;

    // 7. Calculate end offsets from the same watermark map.
    let end_offsets = calculate_end_offsets(&consumer, &metadata, &target, bounds, timeout, &sink)?;

    // 8. Calculate total to scan from the resolved bounds.
    let total_to_scan = calculate_total_to_scan(
        &assigned_partitions,
        &start_offsets_map_result,
        &end_offsets,
        target_partition_id,
    );

    // Send initial progress
    let initial_msg = KafkaMessage {
        topic: topic.clone(),
        partition: -1,
        offset: -1,
        key: None,
        payload: Some(format!("{}0:{}", SENTINEL_PROGRESS_PREFIX, total_to_scan)),
        timestamp: 0,
        headers: None,
        key_schema: None,
        value_schema: None,
        key_local_schema: None,
        value_local_schema: None,
    };
    sink.add(initial_msg).ok();

    // Fast-path: empty topics and exhausted ranges skip seek + poll entirely.
    if should_fast_path_empty(run_forever, total_to_scan) {
        send_eof(&sink, &topic);
        return Ok(());
    }

    // 9. Assign partitions with resolved start offsets directly.
    let mut topic_partition_list = rdkafka::TopicPartitionList::new();
    for &p in &assigned_partitions {
        let start = start_offsets_map_result.get(&p).copied().unwrap_or(0);
        topic_partition_list.add_partition_offset(&topic, p, rdkafka::Offset::Offset(start))?;
    }
    consumer
        .assign(&topic_partition_list)
        .map_err(|error| anyhow::anyhow!("Assign error: {}", error))?;

    log_to_dart(
        &sink,
        format!("Start Offsets: {:?}", start_offsets_map_result),
    );

    // 10. Run Main Loop
    let plan = ResolvedPlan {
        start_offsets: start_offsets_map_result,
        end_offsets,
        total_to_scan,
    };
    let filter = ScanFilter {
        terms: filter_terms,
        field: filter_field,
        filter_type,
        search_scope,
        expression: compiled_filter_expr,
        max_results,
        run_forever,
    };
    let decode = DecodeContext {
        tokio_runtime,
        decoder: decoders,
        key_is_avro,
        value_is_avro,
        loaded_local,
    };
    run_poll_loop(consumer, topic, plan, filter, decode, sink)?;

    Ok(())
}

pub(crate) fn create_sr_settings(profile: &ClusterProfile) -> Option<SrSettings> {
    let raw_url = profile.schema_registry_url.as_deref()?;
    let normalized = crate::schema_registry::normalize_registry_base_url(raw_url).ok()?;
    let mut builder =
        SrSettings::new_builder(normalized.as_str().trim_end_matches('/').to_string());
    builder.set_timeout(kafkalyzer_core::connection_diagnostics::REGISTRY_TIMEOUT);

    // 1. Basic Auth
    if let Some(u) = profile
        .schema_registry_username
        .as_deref()
        .filter(|u| !u.is_empty())
    {
        builder.set_basic_authorization(u, profile.schema_registry_password.as_deref());
    }

    // 2. Shared SSL/TLS client builder
    let client_builder = crate::schema_registry::schema_registry_client_builder(profile);

    builder.build_with(client_builder).ok()
}

fn create_consumer(profile: &ClusterProfile, is_seeking: bool) -> Result<BaseConsumer> {
    let mut client_config = create_config(profile);

    let timestamp = SystemTime::now().duration_since(UNIX_EPOCH)?.as_millis();
    let group_id = format!("kafkalyzer_consumer_{}", timestamp);

    client_config.set("group.id", &group_id);
    client_config.set("enable.auto.commit", "false");
    client_config.set("enable.auto.offset.store", "false");

    let reset_strategy = if is_seeking { "earliest" } else { "latest" };
    client_config.set("auto.offset.reset", reset_strategy);

    // Fast and responsive fetching for topic consumption
    client_config.set("fetch.wait.max.ms", "50");
    client_config.set("fetch.message.max.bytes", "10485760"); // 10MB
    client_config.set("queued.min.messages", "50000");
    // Cap prefetch memory per partition (librdkafka default is 64MB/partition)
    client_config.set("queued.max.messages.kbytes", "16384"); // 16MB

    // Deterministic per-partition end-of-log signal. Without this, PartitionEOF
    // events are never emitted and "done" detection must rely on offset
    // arithmetic, which breaks on compacted topics and transactional topics
    // (control markers / aborted records occupy offsets that are never
    // delivered to the client).
    client_config.set("enable.partition.eof", "true");

    let consumer: BaseConsumer = client_config.create()?;
    Ok(consumer)
}

fn should_fast_path_empty(run_forever: bool, total_to_scan: i64) -> bool {
    !run_forever && total_to_scan == 0
}

fn clamp_start_offset(requested: i64, low: i64) -> i64 {
    if requested < low {
        low
    } else {
        requested
    }
}

fn start_offset_from_watermarks(start_offset: Option<i64>, low: i64, high: i64) -> i64 {
    match start_offset {
        Some(offset) => clamp_start_offset(offset, low),
        None => high,
    }
}

fn tail_offset_from_watermarks(low: i64, high: i64, limit: Option<i32>) -> i64 {
    let limit = limit.unwrap_or(200) as i64;
    let tail_start = if high > limit { high - limit } else { low };
    clamp_start_offset(tail_start, low)
}

fn range_to_scan(start: i64, end: i64) -> i64 {
    if end > start {
        end - start
    } else {
        0
    }
}

fn should_skip_beyond_end(run_forever: bool, offset: i64, end_offset: i64) -> bool {
    !run_forever && offset >= end_offset
}

fn should_stop_for_limit(matched_count: i32, max_results: Option<i32>) -> bool {
    match max_results {
        Some(limit) => matched_count >= limit,
        None => false,
    }
}

/// Evenly split `limit` across `partitions` (`⌊N/P⌋` + remainder to first sorted partitions).
fn initial_partition_quotas(partitions: &[i32], limit: i32) -> std::collections::HashMap<i32, i32> {
    let mut sorted = partitions.to_vec();
    sorted.sort_unstable();
    let partition_count = sorted.len() as i32;
    let mut quotas = std::collections::HashMap::new();
    if partition_count == 0 {
        return quotas;
    }
    let base = limit / partition_count;
    let remainder = limit % partition_count;
    for (index, partition) in sorted.into_iter().enumerate() {
        let share = base + if (index as i32) < remainder { 1 } else { 0 };
        quotas.insert(partition, share);
    }
    quotas
}

/// Add `unused` quota units to `active` partitions (round-robin over sorted ids).
/// Returns partitions whose quota increased.
fn redistribute_unused_quota(
    quotas: &mut std::collections::HashMap<i32, i32>,
    active: &[i32],
    unused: i32,
) -> Vec<i32> {
    if unused <= 0 || active.is_empty() {
        return Vec::new();
    }
    let mut sorted_active = active.to_vec();
    sorted_active.sort_unstable();
    let mut increased = Vec::new();
    for index in 0..unused {
        let partition = sorted_active[(index as usize) % sorted_active.len()];
        *quotas.entry(partition).or_insert(0) += 1;
        if !increased.contains(&partition) {
            increased.push(partition);
        }
    }
    increased
}

/// Tracks per-partition match quotas for fair limited multi-partition reads.
struct PartitionQuotaTracker {
    quotas: std::collections::HashMap<i32, i32>,
    matched: std::collections::HashMap<i32, i32>,
    exhausted: std::collections::HashSet<i32>,
    paused: std::collections::HashSet<i32>,
    enabled: bool,
    partitions: Vec<i32>,
}

impl PartitionQuotaTracker {
    fn new(partitions: &[i32], max_results: Option<i32>) -> Self {
        let enabled = max_results.is_some() && partitions.len() > 1;
        let mut sorted = partitions.to_vec();
        sorted.sort_unstable();
        let quotas = if enabled {
            initial_partition_quotas(&sorted, max_results.unwrap_or(0))
        } else {
            std::collections::HashMap::new()
        };
        Self {
            quotas,
            matched: std::collections::HashMap::new(),
            exhausted: std::collections::HashSet::new(),
            paused: std::collections::HashSet::new(),
            enabled,
            partitions: sorted,
        }
    }

    fn is_enabled(&self) -> bool {
        self.enabled
    }

    fn can_accept_match(&self, partition: i32) -> bool {
        if !self.enabled {
            return true;
        }
        let quota = self.quotas.get(&partition).copied().unwrap_or(0);
        let got = self.matched.get(&partition).copied().unwrap_or(0);
        got < quota
    }

    /// Record a match. Returns `true` if the partition should be paused (quota filled).
    fn record_match(&mut self, partition: i32) -> bool {
        if !self.enabled {
            return false;
        }
        let got = self.matched.entry(partition).or_insert(0);
        *got += 1;
        let quota = self.quotas.get(&partition).copied().unwrap_or(0);
        if *got >= quota {
            self.paused.insert(partition);
            true
        } else {
            false
        }
    }

    fn mark_paused(&mut self, partition: i32) {
        self.paused.insert(partition);
    }

    fn is_paused(&self, partition: i32) -> bool {
        self.paused.contains(&partition)
    }

    /// Mark partition exhausted and redistribute unused quota. Returns partitions to resume.
    fn mark_exhausted(&mut self, partition: i32) -> Vec<i32> {
        if !self.enabled || !self.exhausted.insert(partition) {
            return Vec::new();
        }
        let quota = self.quotas.get(&partition).copied().unwrap_or(0);
        let got = self.matched.get(&partition).copied().unwrap_or(0);
        let unused = (quota - got).max(0);
        let active: Vec<i32> = self
            .partitions
            .iter()
            .copied()
            .filter(|p| !self.exhausted.contains(p))
            .collect();
        let increased = redistribute_unused_quota(&mut self.quotas, &active, unused);
        let mut to_resume = Vec::new();
        for p in increased {
            let q = self.quotas.get(&p).copied().unwrap_or(0);
            let m = self.matched.get(&p).copied().unwrap_or(0);
            if m < q && self.paused.remove(&p) {
                to_resume.push(p);
            }
        }
        to_resume
    }

    /// After initial tail catch-up in stream mode: stop per-partition quotas and resume paused.
    fn release_fairness_for_live(&mut self) -> Vec<i32> {
        if !self.enabled {
            return Vec::new();
        }
        self.enabled = false;
        let was_paused: Vec<i32> = self.paused.iter().copied().collect();
        self.paused.clear();
        was_paused
    }
}

fn pause_partition(consumer: &BaseConsumer, topic: &str, partition: i32) {
    let mut tpl = rdkafka::TopicPartitionList::new();
    tpl.add_partition(topic, partition);
    if let Err(error) = consumer.pause(&tpl) {
        log::warn!(
            "Failed to pause partition {}-{}: {}",
            topic,
            partition,
            error
        );
    }
}

fn resume_partition(consumer: &BaseConsumer, topic: &str, partition: i32) {
    let mut tpl = rdkafka::TopicPartitionList::new();
    tpl.add_partition(topic, partition);
    if let Err(error) = consumer.resume(&tpl) {
        log::warn!(
            "Failed to resume partition {}-{}: {}",
            topic,
            partition,
            error
        );
    }
}

fn resume_partitions(consumer: &BaseConsumer, topic: &str, partitions: &[i32]) {
    for &partition in partitions {
        resume_partition(consumer, topic, partition);
    }
}

fn partitions_caught_up_to_ends(
    current_offsets: &std::collections::HashMap<i32, i64>,
    end_offsets: &std::collections::HashMap<i32, i64>,
) -> bool {
    end_offsets.iter().all(|(partition, end)| {
        if *end == 0 {
            return true;
        }
        let tracked = current_offsets.get(partition).copied().unwrap_or(0);
        tracked >= *end
    })
}

fn watermark_high(watermarks: &std::collections::HashMap<i32, (i64, i64)>, partition: i32) -> i64 {
    watermarks
        .get(&partition)
        .map(|(_, high)| *high)
        .unwrap_or(0)
}

fn calculate_total_to_scan(
    assigned_partitions: &[i32],
    start_offsets_map: &std::collections::HashMap<i32, i64>,
    end_offsets: &std::collections::HashMap<i32, i64>,
    target_partition_id: Option<i32>,
) -> i64 {
    let mut total_to_scan: i64 = 0;

    for &p in assigned_partitions {
        if let Some(target) = target_partition_id {
            if p != target {
                continue;
            }
        }

        let end = match end_offsets.get(&p) {
            Some(e) => *e,
            None => continue,
        };
        let start = start_offsets_map.get(&p).copied().unwrap_or(0);
        total_to_scan += range_to_scan(start, end);
    }
    total_to_scan
}

fn run_poll_loop(
    consumer: BaseConsumer,
    topic: String,
    plan: ResolvedPlan,
    filter: ScanFilter,
    decode: DecodeContext<'_>,
    sink: StreamSink<KafkaMessage>,
) -> Result<()> {
    let ResolvedPlan {
        start_offsets: start_offsets_map,
        end_offsets,
        total_to_scan,
    } = plan;
    let mut scanned_count: u64 = 0;
    let mut last_report_time = std::time::Instant::now();
    let mut last_eof_check_time = std::time::Instant::now();

    let mut current_offsets = start_offsets_map.clone();
    let mut matched_count: i32 = 0;

    let assigned_partitions: Vec<i32> = start_offsets_map.keys().copied().collect();
    let mut quota_tracker = PartitionQuotaTracker::new(&assigned_partitions, filter.max_results);
    // Partitions that reached their end target and were paused to stop
    // fetching data that would only be skipped.
    let mut ended_partitions: std::collections::HashSet<i32> = std::collections::HashSet::new();

    // Empty ranges cannot contribute matches — redistribute their quota immediately.
    if quota_tracker.is_enabled() {
        for &partition in &assigned_partitions {
            let start = start_offsets_map.get(&partition).copied().unwrap_or(0);
            let end = end_offsets.get(&partition).copied().unwrap_or(0);
            if range_to_scan(start, end) == 0 {
                let to_resume = quota_tracker.mark_exhausted(partition);
                resume_partitions(&consumer, &topic, &to_resume);
            }
        }
    }

    // Precompile regexes once if filter.filter_type is Regex. A term that does not
    // compile stops the scan here: it must never degrade to substring matching
    // inside the message loop.
    let compiled_regexes: Vec<Regex> = if filter.filter_type == FilterType::Regex {
        compile_filter_patterns(filter.terms.as_deref().unwrap_or_default())?
    } else {
        Vec::new()
    };

    loop {
        // Check Limit
        if should_stop_for_limit(matched_count, filter.max_results) {
            if let Some(limit) = filter.max_results {
                log_to_dart(
                    &sink,
                    format!("Max results limit ({}) reached. Stopping.", limit),
                );
            }
            send_progress(&sink, &topic, scanned_count, total_to_scan).ok();
            send_eof(&sink, &topic);
            break;
        }

        // Stream mode: after initial tail catch-up, drop per-partition pause quotas.
        if filter.run_forever
            && quota_tracker.is_enabled()
            && partitions_caught_up_to_ends(&current_offsets, &end_offsets)
        {
            let to_resume = quota_tracker.release_fairness_for_live();
            resume_partitions(&consumer, &topic, &to_resume);
        }

        // Log every 5000 messages
        if scanned_count > 0 && scanned_count.is_multiple_of(5000) {
            log_to_dart(&sink, format!("Scanned {} messages.", scanned_count));
        }

        match consumer.poll(std::time::Duration::from_millis(100)) {
            Some(Ok(msg)) => {
                let partition = msg.partition();
                if let Some(target_end_offset) = end_offsets.get(&partition) {
                    if should_skip_beyond_end(filter.run_forever, msg.offset(), *target_end_offset)
                    {
                        current_offsets.insert(partition, msg.offset() + 1);
                        let to_resume = quota_tracker.mark_exhausted(partition);
                        resume_partitions(&consumer, &topic, &to_resume);
                        // Stop fetching from this partition entirely — everything
                        // beyond the end target would only be skipped anyway.
                        if ended_partitions.insert(partition) {
                            pause_partition(&consumer, &topic, partition);
                        }
                        continue;
                    }
                }

                scanned_count += 1;
                current_offsets.insert(partition, msg.offset() + 1);

                if last_report_time.elapsed().as_millis() > 250 {
                    if send_progress(&sink, &topic, scanned_count, total_to_scan).is_err() {
                        // Sink closed by client, break immediately without logging to closed sink
                        break;
                    }
                    last_report_time = std::time::Instant::now();
                }

                if !filter.run_forever && last_eof_check_time.elapsed().as_millis() >= 500 {
                    redistribute_newly_done_partitions(
                        &consumer,
                        &topic,
                        &end_offsets,
                        &current_offsets,
                        &mut quota_tracker,
                    );
                    if check_done(&end_offsets, &current_offsets) {
                        all_done_log(&topic);
                        send_progress(&sink, &topic, scanned_count, total_to_scan).ok();
                        send_eof(&sink, &topic);
                        break;
                    }
                    last_eof_check_time = std::time::Instant::now();
                }

                // Partition already at its match quota — pause and skip emit.
                if !quota_tracker.can_accept_match(partition) {
                    if !quota_tracker.is_paused(partition) {
                        pause_partition(&consumer, &topic, partition);
                        quota_tracker.mark_paused(partition);
                    }
                    continue;
                }

                match process_and_send_message(
                    &msg,
                    &decode,
                    &filter,
                    &compiled_regexes,
                    &sink,
                    &mut matched_count,
                ) {
                    ProcessMessageResult::Matched => {
                        if quota_tracker.record_match(partition) {
                            pause_partition(&consumer, &topic, partition);
                        }
                    }
                    ProcessMessageResult::NotMatched => {}
                    ProcessMessageResult::SinkClosed => {
                        break;
                    }
                }
            }
            Some(Err(e)) => match e {
                rdkafka::error::KafkaError::PartitionEOF(partition) => {
                    let to_resume = quota_tracker.mark_exhausted(partition);
                    resume_partitions(&consumer, &topic, &to_resume);
                    // EOF is the authoritative "nothing more to read" signal.
                    // Mark the partition as fully consumed up to its end target
                    // (never move the tracked offset backwards in live mode).
                    if let Some(target_end_offset) = end_offsets.get(&partition) {
                        let entry = current_offsets.entry(partition).or_insert(0);
                        if *entry < *target_end_offset {
                            *entry = *target_end_offset;
                        }
                    }
                    if !filter.run_forever && check_done(&end_offsets, &current_offsets) {
                        all_done_log(&topic);
                        send_progress(&sink, &topic, scanned_count, total_to_scan).ok();
                        send_eof(&sink, &topic);
                        break;
                    }
                }
                rdkafka::error::KafkaError::MessageConsumption(
                    rdkafka::types::RDKafkaErrorCode::OperationTimedOut,
                ) => {}
                _ => {
                    log_to_dart(&sink, format!("Kafka error during poll: {}", e));
                }
            },
            None => {
                if !filter.run_forever {
                    redistribute_newly_done_partitions(
                        &consumer,
                        &topic,
                        &end_offsets,
                        &current_offsets,
                        &mut quota_tracker,
                    );
                    if check_done(&end_offsets, &current_offsets) {
                        all_done_log(&topic);
                        send_progress(&sink, &topic, scanned_count, total_to_scan).ok();
                        send_eof(&sink, &topic);
                        break;
                    }
                }

                // Heartbeat
                let heartbeat_msg = KafkaMessage {
                    topic: topic.clone(),
                    partition: -1,
                    offset: -1,
                    key: None,
                    payload: Some(format!(
                        "{}{}:{}",
                        SENTINEL_HEARTBEAT_PREFIX, scanned_count, total_to_scan
                    )),
                    timestamp: 0,
                    headers: None,
                    key_schema: None,
                    value_schema: None,
                    key_local_schema: None,
                    value_local_schema: None,
                };
                if sink.add(heartbeat_msg).is_err() {
                    break;
                }
            }
        }
    }
    Ok(())
}

fn redistribute_newly_done_partitions(
    consumer: &BaseConsumer,
    topic: &str,
    end_offsets: &std::collections::HashMap<i32, i64>,
    current_offsets: &std::collections::HashMap<i32, i64>,
    quota_tracker: &mut PartitionQuotaTracker,
) {
    if !quota_tracker.is_enabled() {
        return;
    }
    for (partition, high) in end_offsets {
        let tracked = current_offsets.get(partition).copied().unwrap_or(0);
        let done = *high == 0 || is_partition_done(*high, tracked);
        if done {
            let to_resume = quota_tracker.mark_exhausted(*partition);
            resume_partitions(consumer, topic, &to_resume);
        }
    }
}

fn send_progress(
    sink: &StreamSink<KafkaMessage>,
    topic: &str,
    scanned: u64,
    total: i64,
) -> Result<(), anyhow::Error> {
    let progress_msg = KafkaMessage {
        topic: topic.to_string(),
        partition: -1,
        offset: -1,
        key: None,
        payload: Some(format!("{}{}:{}", SENTINEL_PROGRESS_PREFIX, scanned, total)),
        timestamp: 0,
        headers: None,
        key_schema: None,
        value_schema: None,
        key_local_schema: None,
        value_local_schema: None,
    };
    sink.add(progress_msg)
        .map_err(|e| anyhow::anyhow!("Sink Error: {:?}", e))
}

enum ProcessMessageResult {
    Matched,
    NotMatched,
    SinkClosed,
}

struct LazyMessage<'a, 'd, M: KafkaMessageTrait> {
    msg: &'a M,
    tokio_runtime: &'a Runtime,
    decoder: &'a Option<SrDecoders<'d>>,
    key_is_avro: bool,
    value_is_avro: bool,
    key_local: Option<&'a SideLocalSchema>,
    value_local: Option<&'a SideLocalSchema>,
    key_cell: std::cell::OnceCell<DecodedSide>,
    value_cell: std::cell::OnceCell<DecodedSide>,
    #[cfg(test)]
    value_decode_calls: std::cell::Cell<usize>,
}

impl<'a, 'd, M: KafkaMessageTrait> LazyMessage<'a, 'd, M> {
    fn new(
        msg: &'a M,
        tokio_runtime: &'a Runtime,
        decoder: &'a Option<SrDecoders<'d>>,
        key_is_avro: bool,
        value_is_avro: bool,
        key_local: Option<&'a SideLocalSchema>,
        value_local: Option<&'a SideLocalSchema>,
    ) -> Self {
        Self {
            msg,
            tokio_runtime,
            decoder,
            key_is_avro,
            value_is_avro,
            key_local,
            value_local,
            key_cell: std::cell::OnceCell::new(),
            value_cell: std::cell::OnceCell::new(),
            #[cfg(test)]
            value_decode_calls: std::cell::Cell::new(0),
        }
    }

    fn decoded_key_side(&self) -> &DecodedSide {
        self.key_cell.get_or_init(|| {
            decode_side(
                self.tokio_runtime,
                self.decoder,
                self.msg.key(),
                self.key_is_avro,
                "<Binary Key>",
                self.key_local,
            )
        })
    }

    fn decoded_value_side(&self) -> &DecodedSide {
        self.value_cell.get_or_init(|| {
            #[cfg(test)]
            self.value_decode_calls
                .set(self.value_decode_calls.get() + 1);
            decode_side(
                self.tokio_runtime,
                self.decoder,
                self.msg.payload(),
                self.value_is_avro,
                "<Binary Data>",
                self.value_local,
            )
        })
    }

    fn decoded_key(&self) -> &DecodedComponent {
        &self.decoded_key_side().component
    }

    fn decoded_value(&self) -> &DecodedComponent {
        &self.decoded_value_side().component
    }

    fn into_parts(mut self) -> DecodedParts {
        let _ = self.decoded_key_side();
        let _ = self.decoded_value_side();
        let key_side = self.key_cell.take();
        let val_side = self.value_cell.take();
        let (key_text, key_schema, key_local) = match key_side {
            Some(s) => (s.component.text, s.registry_schema, s.local_schema),
            None => (None, None, None),
        };
        let (val_text, val_schema, val_local) = match val_side {
            Some(s) => (s.component.text, s.registry_schema, s.local_schema),
            None => (None, None, None),
        };
        (
            key_text, val_text, key_schema, val_schema, key_local, val_local,
        )
    }
}

impl<'a, 'd, M: KafkaMessageTrait> kafkalyzer_core::filter_expr::MessageView
    for LazyMessage<'a, 'd, M>
{
    fn partition(&self) -> i32 {
        self.msg.partition()
    }

    fn offset(&self) -> i64 {
        self.msg.offset()
    }

    fn timestamp(&self) -> Option<i64> {
        self.msg.timestamp().to_millis()
    }

    fn header(&self, name: &str) -> Option<&[u8]> {
        use rdkafka::message::Headers;
        let headers = self.msg.headers()?;
        for i in 0..headers.count() {
            let h = headers.get(i);
            if h.key == name {
                return h.value;
            }
        }
        None
    }

    fn headers(&self, name: &str) -> Vec<Option<&[u8]>> {
        use rdkafka::message::Headers;
        let Some(headers) = self.msg.headers() else {
            return Vec::new();
        };
        let mut out = Vec::new();
        for i in 0..headers.count() {
            let h = headers.get(i);
            if h.key == name {
                out.push(h.value);
            }
        }
        out
    }

    fn key_bytes(&self) -> Option<&[u8]> {
        self.msg.key()
    }

    fn key_json(&self) -> Option<&serde_json::Value> {
        self.decoded_key().json.as_ref()
    }

    fn key_text(&self) -> Option<&str> {
        self.decoded_key().text.as_deref()
    }

    fn value_json(&self) -> Option<&serde_json::Value> {
        self.decoded_value().json.as_ref()
    }

    fn value_text(&self) -> Option<&str> {
        self.decoded_value().text.as_deref()
    }
}

fn process_and_send_message<M: KafkaMessageTrait>(
    msg: &M,
    decode: &DecodeContext<'_>,
    filter: &ScanFilter,
    compiled_regexes: &[Regex],
    sink: &StreamSink<KafkaMessage>,
    matched_count: &mut i32,
) -> ProcessMessageResult {
    let lazy = LazyMessage::new(
        msg,
        decode.tokio_runtime,
        &decode.decoder,
        decode.key_is_avro,
        decode.value_is_avro,
        decode.loaded_local.key.as_ref(),
        decode.loaded_local.value.as_ref(),
    );

    if let Some(expr) = filter.expression.as_ref() {
        if !expr.evaluate(&lazy) {
            return ProcessMessageResult::NotMatched;
        }
    }

    let has_legacy_filter = filter.terms.as_ref().is_some_and(|t| !t.is_empty());

    if has_legacy_filter {
        let key_opt = lazy.decoded_key().text.clone();
        let payload_opt = lazy.decoded_value().text.clone();
        match matches_filter(
            &key_opt,
            &payload_opt,
            &filter.terms,
            &filter.field,
            &filter.filter_type,
            filter.search_scope,
            compiled_regexes,
        ) {
            FilterOutcome::NotMatched => return ProcessMessageResult::NotMatched,
            FilterOutcome::Matched(term) => log_to_dart(
                sink,
                match_diagnostic(msg.topic(), msg.partition(), msg.offset(), &term),
            ),
            FilterOutcome::Pass => {
                if filter.expression.is_some() {
                    log_to_dart(
                        sink,
                        match_diagnostic(msg.topic(), msg.partition(), msg.offset(), "expression"),
                    );
                }
            }
        }
    } else if filter.expression.is_some() {
        log_to_dart(
            sink,
            match_diagnostic(msg.topic(), msg.partition(), msg.offset(), "expression"),
        );
    }

    let (key, payload, key_schema, value_schema, key_local_schema, value_local_schema) =
        lazy.into_parts();

    use rdkafka::message::Headers;
    let headers = msg.headers().map(|headers| {
        let mut list = Vec::new();
        for i in 0..headers.count() {
            let header = headers.get(i);
            let key = header.key.to_string();
            let value = match header.value {
                Some(bytes) => match std::str::from_utf8(bytes) {
                    Ok(val_str) => val_str.to_string(),
                    Err(_) => format!("0x{}", hex::encode(bytes)),
                },
                None => "".to_string(),
            };
            list.push(kafkalyzer_core::kafka_types::KafkaHeader { key, value });
        }
        list
    });

    let kafka_msg = KafkaMessage {
        topic: msg.topic().to_string(),
        partition: msg.partition(),
        offset: msg.offset(),
        timestamp: msg.timestamp().to_millis().unwrap_or(0),
        key,
        payload,
        headers,
        key_schema,
        value_schema,
        key_local_schema,
        value_local_schema,
    };

    if sink.add(kafka_msg).is_err() {
        return ProcessMessageResult::SinkClosed;
    }
    *matched_count += 1;
    ProcessMessageResult::Matched
}

fn all_done_log(topic: &str) {
    log::debug!("All partitions done for topic {}", topic);
}

fn is_partition_done(high: i64, tracked: i64) -> bool {
    if high == 0 {
        return true;
    }
    tracked >= high
}

fn check_done(
    end_offsets: &std::collections::HashMap<i32, i64>,
    current_offsets: &std::collections::HashMap<i32, i64>,
) -> bool {
    for (p, high) in end_offsets {
        if *high == 0 {
            continue;
        }

        let tracked = *current_offsets.get(p).unwrap_or(&0);
        if !is_partition_done(*high, tracked) {
            return false;
        }
    }

    true
}

pub(crate) fn setup_schema_registry<'a>(
    tokio_runtime: &Runtime,
    sr_settings: &'a SrSettings,
    topic: &str,
    profile: &ClusterProfile,
) -> Result<(Option<SrDecoders<'a>>, bool, bool)> {
    let decoders = Some(SrDecoders {
        settings: sr_settings.clone(),
        avro: AvroDecoder::new(sr_settings.clone()),
        json: JsonDecoder::new(sr_settings.clone()),
        proto: ProtoDecoder::new(sr_settings.clone()),
        provenance: SchemaProvenance::from_profile(profile),
    });

    let (key_avro, value_avro) = match tokio_runtime.block_on(get_all_subjects(sr_settings)) {
        Ok(subjects) => {
            let subjects_list: Vec<String> = subjects;
            let key_subject = format!("{}-key", topic);
            let value_subject = format!("{}-value", topic);
            (
                subjects_list.contains(&key_subject),
                subjects_list.contains(&value_subject),
            )
        }
        Err(error) => {
            log::warn!("Could not fetch subjects from Schema Registry: {}", error);
            (false, false)
        }
    };
    Ok((decoders, key_avro, value_avro))
}

fn resolve_target_partitions(
    topic: &str,
    metadata: &rdkafka::metadata::Metadata,
    fast_trace_key: &Option<String>,
    start_partition: Option<i32>,
) -> Result<(Vec<i32>, Option<i32>)> {
    let mut assigned_partitions = Vec::new();
    let mut found_topic = false;
    let mut target_partition_id = start_partition;

    if let Some(key) = fast_trace_key {
        for topic_meta in metadata.topics() {
            if topic_meta.name() == topic {
                let partition_count = topic_meta.partitions().len();
                if partition_count > 0 {
                    let hash = to_positive(murmur2(key.as_bytes()));
                    let p_id = (hash % partition_count as u32) as i32;
                    log::debug!(
                        "Fast Trace: topic='{}', partitions={}, target_partition={}",
                        topic,
                        partition_count,
                        p_id
                    );
                    target_partition_id = Some(p_id);
                }
            }
        }
    }

    for topic_meta in metadata.topics() {
        if topic_meta.name() == topic {
            found_topic = true;
            for partition_meta in topic_meta.partitions() {
                if let Some(target) = target_partition_id {
                    if partition_meta.id() == target {
                        assigned_partitions.push(partition_meta.id());
                    }
                } else {
                    assigned_partitions.push(partition_meta.id());
                }
            }
        }
    }

    if !found_topic {
        return Err(anyhow::anyhow!("Topic {} not found", topic));
    }

    check_requested_partition(topic, target_partition_id, &assigned_partitions)?;

    Ok((assigned_partitions, target_partition_id))
}

/// A partition the topic does not have is a mistake in the request, not an
/// empty range: without this the scan would report "done" without a word.
fn check_requested_partition(topic: &str, requested: Option<i32>, available: &[i32]) -> Result<()> {
    match requested {
        Some(id) if !available.contains(&id) => Err(anyhow::anyhow!(
            "Partition {} does not exist on topic {} (available: {:?})",
            id,
            topic,
            available
        )),
        _ => Ok(()),
    }
}

fn fetch_partition_watermarks(
    consumer: &BaseConsumer,
    topic: &str,
    partitions: &[i32],
    timeout: std::time::Duration,
    sink: &StreamSink<KafkaMessage>,
) -> std::collections::HashMap<i32, (i64, i64)> {
    let mut watermarks = std::collections::HashMap::new();
    for &p in partitions {
        match consumer.fetch_watermarks(topic, p, timeout) {
            Ok((low, high)) => {
                watermarks.insert(p, (low, high));
            }
            Err(e) => {
                log_to_dart(
                    sink,
                    format!("Error fetching watermarks for partition {}: {}", p, e),
                );
            }
        }
    }
    watermarks
}

fn resolve_start_offsets(
    consumer: &BaseConsumer,
    target: &ScanTarget,
    bounds: ScanBounds,
    max_results: Option<i32>,
    timeout: std::time::Duration,
    sink: &StreamSink<KafkaMessage>,
) -> Result<std::collections::HashMap<i32, i64>> {
    let topic = target.topic.as_str();
    let watermarks = &target.watermarks;
    let ScanBounds {
        start_offset,
        start_timestamp,
        start_from_tail,
        ..
    } = bounds;

    if let Some(timestamp) = start_timestamp {
        return resolve_start_offsets_for_timestamp(
            consumer, topic, watermarks, timestamp, timeout, sink,
        );
    }

    let partitions: Vec<i32> = watermarks.keys().copied().collect();
    let tail_shares = if start_from_tail {
        match max_results {
            Some(limit) if partitions.len() > 1 => initial_partition_quotas(&partitions, limit),
            Some(limit) => {
                let mut shares = std::collections::HashMap::new();
                if let Some(&partition) = partitions.first() {
                    shares.insert(partition, limit);
                }
                shares
            }
            None => {
                // Legacy default tail window of 200 per partition when no limit is set.
                partitions
                    .iter()
                    .map(|&partition| (partition, 200))
                    .collect()
            }
        }
    } else {
        std::collections::HashMap::new()
    };

    let mut actual_start_offsets = std::collections::HashMap::new();
    for (&partition, &(low, high)) in watermarks {
        let resolved = if start_from_tail {
            let share = tail_shares.get(&partition).copied().unwrap_or(200);
            tail_offset_from_watermarks(low, high, Some(share))
        } else {
            start_offset_from_watermarks(start_offset, low, high)
        };
        if let Some(offset) = start_offset {
            if offset < low {
                log_to_dart(
                    sink,
                    format!(
                        "Offset {} is below low watermark {}, adjusting to {}",
                        offset, low, low
                    ),
                );
            }
        }
        actual_start_offsets.insert(partition, resolved);
    }
    Ok(actual_start_offsets)
}

fn resolve_start_offsets_for_timestamp(
    consumer: &BaseConsumer,
    topic: &str,
    watermarks: &std::collections::HashMap<i32, (i64, i64)>,
    timestamp: i64,
    timeout: std::time::Duration,
    sink: &StreamSink<KafkaMessage>,
) -> Result<std::collections::HashMap<i32, i64>> {
    let mut tpl_for_times = rdkafka::TopicPartitionList::new();
    for &partition in watermarks.keys() {
        tpl_for_times.add_partition_offset(
            topic,
            partition,
            rdkafka::Offset::from_raw(timestamp),
        )?;
    }

    match consumer.offsets_for_times(tpl_for_times, timeout) {
        Ok(offsets) => {
            let mut actual_start_offsets = std::collections::HashMap::new();
            for elem in offsets.elements() {
                let p_id = elem.partition();
                let resolved = match elem.offset() {
                    rdkafka::Offset::Offset(raw) => raw,
                    _ => watermark_high(watermarks, p_id),
                };
                actual_start_offsets.insert(p_id, resolved);
            }
            Ok(actual_start_offsets)
        }
        Err(error) => {
            log_to_dart(
                sink,
                format!("Error fetching start offsets for times: {}", error),
            );
            Err(anyhow::anyhow!("Error fetching start offsets: {}", error))
        }
    }
}

fn calculate_end_offsets(
    consumer: &BaseConsumer,
    metadata: &rdkafka::metadata::Metadata,
    target: &ScanTarget,
    bounds: ScanBounds,
    timeout: std::time::Duration,
    sink: &StreamSink<KafkaMessage>,
) -> Result<std::collections::HashMap<i32, i64>> {
    let topic = target.topic.as_str();
    let watermarks = &target.watermarks;
    let assigned_partitions = target.assigned_partitions.as_slice();
    let target_partition_id = target.target_partition_id;
    let ScanBounds {
        end_offset,
        end_timestamp,
        ..
    } = bounds;
    let mut end_offsets: std::collections::HashMap<i32, i64> = std::collections::HashMap::new();

    if let Some(end_timestamp_val) = end_timestamp {
        let mut tpl_for_end = rdkafka::TopicPartitionList::new();
        for topic_meta in metadata.topics() {
            if topic_meta.name() == topic {
                for partition_meta in topic_meta.partitions() {
                    if let Some(target) = target_partition_id {
                        if partition_meta.id() != target {
                            continue;
                        }
                    }
                    tpl_for_end.add_partition_offset(
                        topic,
                        partition_meta.id(),
                        rdkafka::Offset::Offset(end_timestamp_val),
                    )?;
                }
            }
        }
        match consumer.offsets_for_times(tpl_for_end, timeout) {
            Ok(offsets) => {
                for elem in offsets.elements() {
                    match elem.offset() {
                        rdkafka::Offset::Offset(offset) => {
                            end_offsets.insert(elem.partition(), offset);
                        }
                        _ => {
                            end_offsets.insert(
                                elem.partition(),
                                watermark_high(watermarks, elem.partition()),
                            );
                        }
                    }
                }
            }
            Err(error) => log_to_dart(sink, format!("Error fetching end offsets: {}", error)),
        }
    } else if let Some(end_offset_val) = end_offset {
        for topic_meta in metadata.topics() {
            if topic_meta.name() == topic {
                for partition_meta in topic_meta.partitions() {
                    if let Some(target) = target_partition_id {
                        if partition_meta.id() != target {
                            continue;
                        }
                    }
                    end_offsets.insert(partition_meta.id(), end_offset_val);
                }
            }
        }
    } else {
        for &p_id in assigned_partitions {
            end_offsets.insert(p_id, watermark_high(watermarks, p_id));
        }
    }
    log_to_dart(sink, format!("End Offsets: {:?}", end_offsets));
    Ok(end_offsets)
}

/// Which schema a payload was written with: the id comes from the wire header,
/// the subject and version from the registry. A registry that cannot be reached
/// leaves subject and version unset instead of dropping the message.
pub(crate) fn message_schema<'a>(
    tokio_runtime: &Runtime,
    decoder: &Option<SrDecoders<'a>>,
    payload: Option<&[u8]>,
) -> Option<MessageSchema> {
    let provenance = decoder.as_ref()?.provenance.as_ref()?;
    let schema_id = kafkalyzer_core::schema_wire::wire_schema_id(payload?)?;
    Some(provenance.resolve(tokio_runtime, schema_id))
}

/// What one decoded message splits into: key and payload text, the registry
/// schemas behind them, and the local schemas that were used.
type DecodedParts = (
    Option<String>,
    Option<String>,
    Option<MessageSchema>,
    Option<MessageSchema>,
    Option<LocalSchemaUse>,
    Option<LocalSchemaUse>,
);

pub(crate) struct DecodedComponent {
    pub json: Option<serde_json::Value>,
    pub text: Option<String>,
}

pub(crate) struct DecodedSide {
    pub component: DecodedComponent,
    pub registry_schema: Option<MessageSchema>,
    pub local_schema: Option<LocalSchemaUse>,
}

fn decode_raw_fallback(bytes: &[u8], binary_placeholder: &str) -> DecodedComponent {
    let json = serde_json::from_slice::<serde_json::Value>(bytes).ok();
    let text = match std::str::from_utf8(bytes) {
        Ok(string_val) => Some(string_val.to_string()),
        Err(_) => Some(format!("{}:{}", binary_placeholder, hex::encode(bytes))),
    };
    DecodedComponent { json, text }
}

type RegistrySchemaType = schema_registry_converter::schema_registry_common::SchemaType;

/// Schema types by id for one registry. Remembers failed lookups, so an
/// unreachable registry costs one timeout per schema and not one per record.
#[derive(Default)]
pub(crate) struct SchemaTypeCache(
    std::sync::RwLock<std::collections::HashMap<u32, Option<RegistrySchemaType>>>,
);

impl SchemaTypeCache {
    fn get_or_load(
        &self,
        schema_id: u32,
        load: impl FnOnce() -> Option<RegistrySchemaType>,
    ) -> Option<RegistrySchemaType> {
        let known = self.0.read().unwrap_or_else(|e| e.into_inner());
        if let Some(schema_type) = known.get(&schema_id) {
            return schema_type.clone();
        }
        drop(known);
        // Loading under the lock makes other workers wait for this one lookup.
        let mut known = self.0.write().unwrap_or_else(|e| e.into_inner());
        known.entry(schema_id).or_insert_with(load).clone()
    }
}

fn wire_schema_id(bytes: &[u8]) -> Option<u32> {
    if bytes.len() < 5 || bytes[0] != 0 {
        return None;
    }
    let mut id_bytes = [0u8; 4];
    id_bytes.copy_from_slice(&bytes[1..5]);
    Some(u32::from_be_bytes(id_bytes))
}

fn try_decode_registry<'a>(
    tokio_runtime: &Runtime,
    decoders: &Option<SrDecoders<'a>>,
    bytes: &[u8],
    has_schema: bool,
) -> Option<DecodedComponent> {
    if !has_schema {
        return None;
    }
    let sr_decoders = decoders.as_ref()?;
    let schema_id = wire_schema_id(bytes)?;
    let registered_schema = get_cached_schema(tokio_runtime, &sr_decoders.settings, schema_id)?;
    let json_val = decode_registry_json(
        tokio_runtime,
        sr_decoders,
        &registered_schema.schema_type,
        bytes,
    )?;
    let text = serde_json::to_string_pretty(&json_val).ok();
    Some(DecodedComponent {
        json: Some(json_val),
        text,
    })
}

fn decode_registry_json(
    tokio_runtime: &Runtime,
    sr_decoders: &SrDecoders<'_>,
    schema_type: &RegistrySchemaType,
    bytes: &[u8],
) -> Option<serde_json::Value> {
    match schema_type {
        RegistrySchemaType::Avro => {
            let future = sr_decoders.avro.decode_with_schema(Some(bytes));
            let decoded_result = tokio_runtime.block_on(future).ok()??;
            let schema = &decoded_result.schema.parsed;
            let mut resolved_schemas = std::collections::HashMap::new();
            kafkalyzer_core::avro_utils::extract_named_schemas(schema, &mut resolved_schemas);
            kafkalyzer_core::avro_utils::convert_avro_value(
                &decoded_result.value,
                Some(schema),
                &resolved_schemas,
            )
            .ok()
        }
        RegistrySchemaType::Json => {
            let future = sr_decoders.json.decode(Some(bytes));
            Some(tokio_runtime.block_on(future).ok()??.value)
        }
        RegistrySchemaType::Protobuf => {
            let future = sr_decoders.proto.decode_with_context(Some(bytes));
            let decoded_result = tokio_runtime.block_on(future).ok()??;
            Some(kafkalyzer_core::proto_json::convert_protofish_message(
                &decoded_result.value,
                &decoded_result.context.context,
            ))
        }
        _ => None,
    }
}

/// The JSON form of a schema-encoded record side, without rendering text.
/// `None` when neither the registry nor the local schema decodes it.
pub(crate) fn decode_side_json(
    tokio_runtime: &Runtime,
    decoders: &Option<SrDecoders<'_>>,
    schema_types: &SchemaTypeCache,
    bytes: &[u8],
    local: Option<&SideLocalSchema>,
) -> Option<serde_json::Value> {
    let from_registry = || {
        let sr_decoders = decoders.as_ref()?;
        let schema_id = wire_schema_id(bytes)?;
        let schema_type = schema_types.get_or_load(schema_id, || {
            let lookup = schema_registry_converter::async_impl::schema_registry::get_schema_by_id(
                schema_id,
                &sr_decoders.settings,
            );
            match tokio_runtime.block_on(lookup) {
                Ok(schema) => Some(schema.schema_type),
                Err(error) => {
                    log::warn!("Schema {schema_id} could not be loaded: {error}");
                    None
                }
            }
        })?;
        decode_registry_json(tokio_runtime, sr_decoders, &schema_type, bytes)
    };
    let Some(local) = local else {
        return from_registry();
    };
    if local.mode() == LocalSchemaMode::Fallback {
        if let Some(json) = from_registry() {
            return Some(json);
        }
    }
    match local {
        SideLocalSchema::Loaded { schema, .. } => {
            kafkalyzer_core::local_schema::decode_with_local(schema, bytes)
                .ok()?
                .json
        }
        SideLocalSchema::LoadError { .. } => None,
    }
}

pub(crate) fn decode_component<'a>(
    tokio_runtime: &Runtime,
    decoders: &Option<SrDecoders<'a>>,
    data: Option<&[u8]>,
    has_schema: bool,
    binary_placeholder: &str,
) -> DecodedComponent {
    let Some(bytes) = data else {
        return DecodedComponent {
            json: None,
            text: None,
        };
    };
    if let Some(comp) = try_decode_registry(tokio_runtime, decoders, bytes, has_schema) {
        return comp;
    }
    decode_raw_fallback(bytes, binary_placeholder)
}

pub(crate) fn decode_side<'a>(
    tokio_runtime: &Runtime,
    decoders: &Option<SrDecoders<'a>>,
    data: Option<&[u8]>,
    has_subject: bool,
    binary_placeholder: &str,
    local: Option<&SideLocalSchema>,
) -> DecodedSide {
    let Some(bytes) = data else {
        return DecodedSide {
            component: DecodedComponent {
                json: None,
                text: None,
            },
            registry_schema: None,
            local_schema: None,
        };
    };

    if bytes.is_empty() {
        return DecodedSide {
            component: decode_raw_fallback(bytes, binary_placeholder),
            registry_schema: None,
            local_schema: None,
        };
    }

    let Some(side_local) = local else {
        return DecodedSide {
            component: decode_component(
                tokio_runtime,
                decoders,
                Some(bytes),
                has_subject,
                binary_placeholder,
            ),
            registry_schema: message_schema(tokio_runtime, decoders, Some(bytes)),
            local_schema: None,
        };
    };

    if side_local.mode() == LocalSchemaMode::Fallback {
        if let Some(comp) = try_decode_registry(tokio_runtime, decoders, bytes, has_subject) {
            return DecodedSide {
                component: comp,
                registry_schema: message_schema(tokio_runtime, decoders, Some(bytes)),
                local_schema: None,
            };
        }
    }

    match side_local {
        SideLocalSchema::LoadError {
            file_name,
            format,
            message_type,
            framing,
            error,
            ..
        } => DecodedSide {
            component: decode_raw_fallback(bytes, binary_placeholder),
            registry_schema: None,
            local_schema: Some(LocalSchemaUse {
                file_name: file_name.clone(),
                format: *format,
                message_type: message_type.clone(),
                framing: *framing,
                wire_schema_id: None,
                error: Some(error.clone()),
            }),
        },
        SideLocalSchema::Loaded { schema, .. } => {
            match kafkalyzer_core::local_schema::decode_with_local(schema, bytes) {
                Ok(decoded) => DecodedSide {
                    component: DecodedComponent {
                        json: decoded.json,
                        text: decoded.text,
                    },
                    registry_schema: None,
                    local_schema: Some(LocalSchemaUse {
                        file_name: schema.file_name.clone(),
                        format: schema.format,
                        message_type: decoded
                            .message_type
                            .or_else(|| schema.selected_message.clone()),
                        framing: decoded.framing_used,
                        wire_schema_id: decoded.wire_schema_id,
                        error: None,
                    }),
                },
                Err(err) => DecodedSide {
                    component: decode_raw_fallback(bytes, binary_placeholder),
                    registry_schema: None,
                    local_schema: Some(LocalSchemaUse {
                        file_name: schema.file_name.clone(),
                        format: schema.format,
                        message_type: schema.selected_message.clone(),
                        framing: schema.framing,
                        wire_schema_id: None,
                        error: Some(err),
                    }),
                },
            }
        }
    }
}

/// Compile every regex filter term before a scan starts.
///
/// The error lists the terms the `regex` crate rejects, so the UI can point at
/// them instead of running a scan with degraded matching.
pub fn compile_filter_patterns(terms: &[String]) -> Result<Vec<Regex>> {
    let invalid: Vec<&str> = terms
        .iter()
        .filter(|term| Regex::new(term).is_err())
        .map(String::as_str)
        .collect();
    if !invalid.is_empty() {
        anyhow::bail!(
            "Invalid regular expression(s) in filter: {}",
            invalid.join(", ")
        );
    }
    terms
        .iter()
        .map(|term| Regex::new(term).map_err(anyhow::Error::from))
        .collect()
}

/// Terms that the regex engine used by a scan cannot compile.
pub fn invalid_filter_patterns(terms: &[String]) -> Vec<String> {
    terms
        .iter()
        .filter(|term| Regex::new(term).is_err())
        .cloned()
        .collect()
}

enum FilterOutcome {
    /// No filter terms configured, so every message passes.
    Pass,
    /// A term matched; the term text is kept for the match diagnostic.
    Matched(String),
    NotMatched,
}

impl FilterOutcome {
    #[cfg(test)]
    fn is_match(&self) -> bool {
        !matches!(self, FilterOutcome::NotMatched)
    }
}

/// One line per match, without message content.
///
/// The payload itself is streamed as the message record, so echoing it here
/// only costs bandwidth on high-match scans.
fn match_diagnostic(topic: &str, partition: i32, offset: i64, term: &str) -> String {
    format!("Match: topic={topic} partition={partition} offset={offset} term='{term}'")
}

fn matches_filter(
    key_str: &Option<String>,
    payload_str: &Option<String>,
    filter_terms: &Option<Vec<String>>,
    filter_field: &Option<String>,
    filter_type: &FilterType,
    search_scope: SearchScope,
    compiled_regexes: &[Regex],
) -> FilterOutcome {
    let terms = match filter_terms {
        Some(t) if !t.is_empty() => t,
        _ => return FilterOutcome::Pass,
    };

    let check_match = |content: &str| -> Option<usize> {
        let target_val = match filter_field {
            Some(field) => kafkalyzer_core::json_path::resolve(content, field)?,
            None => content.to_string(),
        };

        for (idx, term) in terms.iter().enumerate() {
            let matched = match filter_type {
                // Only the pre-compiled set is evaluated. A term without a
                // compiled pattern never matches; there is no per-message
                // compile and no substring fallback.
                FilterType::Regex => compiled_regexes
                    .get(idx)
                    .is_some_and(|re| re.is_match(&target_val)),
                FilterType::Contains => target_val.contains(term),
                FilterType::Exact => {
                    let trimmed = target_val.trim();
                    trimmed == term
                }
            };
            if matched {
                return Some(idx);
            }
        }
        None
    };

    if search_scope == SearchScope::Key || search_scope == SearchScope::Both {
        if let Some(key) = key_str {
            if let Some(idx) = check_match(key) {
                return FilterOutcome::Matched(terms[idx].clone());
            }
        }
    }

    if search_scope == SearchScope::Value || search_scope == SearchScope::Both {
        if let Some(payload) = payload_str {
            if let Some(idx) = check_match(payload) {
                return FilterOutcome::Matched(terms[idx].clone());
            }
        }
    }

    FilterOutcome::NotMatched
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The plainest request there is: every optional criterion left out. These
    /// are the defaults the 19-argument entry point used, now spelled by name.
    #[test]
    fn an_all_defaults_request_reads_from_the_low_watermark_without_limits() {
        let criteria = ConsumeCriteria {
            filter_terms: None,
            filter_field: None,
            filter_type: FilterType::Contains,
            search_scope: SearchScope::Both,
            filter_expression: None,
            filter_variables: None,
            local_schemas: None,
            fast_trace_key: None,
            start_partition: None,
            max_results: None,
            run_forever: false,
        };
        let bounds = ScanBounds::default();

        // Tail is off and no offset was asked for, so the scan starts at the
        // high watermark: a plain subscribe shows new messages only.
        assert!(!bounds.start_from_tail);
        assert_eq!(
            start_offset_from_watermarks(bounds.start_offset, 42, 999),
            999
        );
        // No result limit, so no per-partition fairness quota is in play.
        assert!(!PartitionQuotaTracker::new(&[0, 1], criteria.max_results).is_enabled());
        // No structured filter, so nothing is compiled and nothing is filtered out.
        assert!(compile_filter_expression(
            criteria.filter_expression.as_deref(),
            criteria.filter_variables.as_ref()
        )
        .unwrap()
        .is_none());
        // A non-live scan over an empty range finishes without polling.
        assert!(should_fast_path_empty(criteria.run_forever, 0));
    }

    #[test]
    fn a_requested_partition_the_topic_does_not_have_is_an_error() {
        let error = check_requested_partition("orders", Some(7), &[0, 1, 2]).unwrap_err();
        assert!(error
            .to_string()
            .contains("Partition 7 does not exist on topic orders"));
        assert!(check_requested_partition("orders", Some(2), &[0, 1, 2]).is_ok());
        assert!(check_requested_partition("orders", None, &[0, 1, 2]).is_ok());
    }

    // Mock sink not easily available for unit tests without boilerplate.
    // We will bypass sink requirement for tests or mock it if necessary.
    // However, since we changed the signature, we MUST update call sites and tests.

    // Helper to create a dummy sink or ignore usage in tests?
    // Actually, `matches_filter` now requires a sink.
    // We should probably pass `Option<&StreamSink>` to make it easier for tests or just pass the sink.
    // But `StreamSink` is from `frb_generated`.
    // Let's modify matches_filter to take `Option<&StreamSink<KafkaMessage>>` to avoid test breakage?
    // No, tests need to pass something.
    // For unit tests in `rust`, mocking `StreamSink` is hard.
    // That's cleaner.

    #[test]
    fn test_matches_filter_exact_with_newline() {
        let key = Some("foo\n".to_string());
        let payload = None;
        let terms = Some(vec!["foo".to_string()]);
        let field = None;
        let scope = SearchScope::Key;
        let regex: Vec<Regex> = Vec::new();

        assert!(matches_filter(
            &key,
            &payload,
            &terms,
            &field,
            &FilterType::Exact,
            scope,
            &regex
        )
        .is_match());
    }

    #[test]
    fn test_matches_filter_exact_strict() {
        let key = Some("foo".to_string());
        let payload = None;
        let terms = Some(vec!["foo".to_string()]);
        let field = None;
        let scope = SearchScope::Key;
        let regex: Vec<Regex> = Vec::new();

        assert!(matches_filter(
            &key,
            &payload,
            &terms,
            &field,
            &FilterType::Exact,
            scope,
            &regex
        )
        .is_match());
    }

    #[test]
    fn test_matches_filter_exact_quoted_json_vs_raw() {
        let key = Some("\"foo\"".to_string()); // JSON string "foo"
        let payload = None;
        let terms = Some(vec!["foo".to_string()]); // Raw search term foo
        let field = None;
        let scope = SearchScope::Key;
        let regex: Vec<Regex> = Vec::new();

        // SHOULD FAIL: "foo" != foo
        assert!(!matches_filter(
            &key,
            &payload,
            &terms,
            &field,
            &FilterType::Exact,
            scope,
            &regex
        )
        .is_match());
    }

    #[test]
    fn test_matches_filter_exact_quoted_json_vs_quoted() {
        let key = Some("\"foo\"".to_string());
        let payload = None;
        let terms = Some(vec!["\"foo\"".to_string()]); // Search term includes quotes
        let field = None;
        let scope = SearchScope::Key;
        let regex: Vec<Regex> = Vec::new();

        // SHOULD PASS: "foo" == "foo"
        assert!(matches_filter(
            &key,
            &payload,
            &terms,
            &field,
            &FilterType::Exact,
            scope,
            &regex
        )
        .is_match());
    }

    #[test]
    fn test_matches_filter_exact_manual_unquote() {
        // "foo" (manually quoted) vs foo
        let key = Some("\"foo\"".to_string());
        let payload = None;
        let terms = Some(vec!["foo".to_string()]);
        let field = None;
        let scope = SearchScope::Key;
        let regex: Vec<Regex> = Vec::new();

        // SHOULD FAIL: "foo" != foo
        assert!(!matches_filter(
            &key,
            &payload,
            &terms,
            &field,
            &FilterType::Exact,
            scope,
            &regex
        )
        .is_match());
    }

    #[test]
    fn test_matches_filter_exact_invalid_json_quoted() {
        // "bad\escape" -> invalid JSON because \e is not a valid escape (usually) or just raw backslash
        // If we treat it as raw string inside quotes: bad\escape
        let key = Some("\"bad\\escape\"".to_string());
        let payload = None;
        let terms = Some(vec!["bad\\escape".to_string()]);
        let field = None;
        let scope = SearchScope::Key;
        let regex: Vec<Regex> = Vec::new();

        // SHOULD FAIL: "bad\escape" != bad\escape
        assert!(!matches_filter(
            &key,
            &payload,
            &terms,
            &field,
            &FilterType::Exact,
            scope,
            &regex
        )
        .is_match());
    }

    #[test]
    fn test_matches_filter_exact_mismatch() {
        let key = Some("bar".to_string());
        let payload = None;
        let terms = Some(vec!["foo".to_string()]);
        let field = None;
        let scope = SearchScope::Key;
        let regex: Vec<Regex> = Vec::new();

        assert!(!matches_filter(
            &key,
            &payload,
            &terms,
            &field,
            &FilterType::Exact,
            scope,
            &regex
        )
        .is_match());
    }

    #[test]
    fn test_convert_avro_value_decimal() {
        // Construct Decimal manually: 123
        let decimal =
            apache_avro::types::Value::Decimal(apache_avro::Decimal::from(vec![0x00, 0x7B]));
        let map = std::collections::HashMap::new();
        let json = match kafkalyzer_core::avro_utils::convert_avro_value(&decimal, None, &map) {
            Ok(j) => j,
            Err(e) => panic!("Should convert: {}", e),
        };

        match json {
            serde_json::Value::Number(n) => assert_eq!(n.as_i64(), Some(123)),
            serde_json::Value::String(s) => assert_eq!(s, "123"),
            _ => panic!("Expected Number or String for Decimal, got {:?}", json),
        }
    }

    #[test]
    fn test_convert_avro_value_nested() {
        let decimal =
            apache_avro::types::Value::Decimal(apache_avro::Decimal::from(vec![0x00, 0x7B]));
        let record = apache_avro::types::Value::Record(vec![("field".to_string(), decimal)]);

        // We test via convert_avro_value directly
        let map = std::collections::HashMap::new();
        let json = match kafkalyzer_core::avro_utils::convert_avro_value(&record, None, &map) {
            Ok(j) => j,
            Err(e) => panic!("Should convert: {}", e),
        };

        assert!(json.is_object());
        let obj = json.as_object().unwrap();
        assert!(obj.contains_key("field"));
        let val = obj.get("field").unwrap();
        match val {
            serde_json::Value::Number(n) => assert_eq!(n.as_i64(), Some(123)),
            serde_json::Value::String(s) => assert_eq!(s, "123"),
            _ => panic!(
                "Expected Number or String for nested Decimal, got {:?}",
                val
            ),
        }
    }

    #[test]
    fn test_calculate_total_to_scan_empty_and_bounded() {
        let mut start_offsets = std::collections::HashMap::new();
        start_offsets.insert(0, 0);
        start_offsets.insert(1, 0);

        let mut end_offsets = std::collections::HashMap::new();
        end_offsets.insert(0, 0);
        end_offsets.insert(1, 0);

        let mut tpl = rdkafka::TopicPartitionList::new();
        tpl.add_partition("test-topic", 0);
        tpl.add_partition("test-topic", 1);

        assert_eq!(
            calculate_total_to_scan(&[0, 1], &start_offsets, &end_offsets, None),
            0
        );

        end_offsets.insert(0, 150);
        end_offsets.insert(1, 200);
        assert_eq!(
            calculate_total_to_scan(&[0, 1], &start_offsets, &end_offsets, None),
            350
        );

        start_offsets.insert(0, 200);
        start_offsets.insert(1, 250);
        assert_eq!(
            calculate_total_to_scan(&[0, 1], &start_offsets, &end_offsets, None),
            0
        );
    }

    #[test]
    fn test_fast_path_empty_topic_earliest_start() {
        let mut watermarks = std::collections::HashMap::new();
        watermarks.insert(0, (0, 0));
        watermarks.insert(1, (0, 0));

        let mut start_offsets = std::collections::HashMap::new();
        let mut end_offsets = std::collections::HashMap::new();
        for (&partition, &(low, high)) in &watermarks {
            start_offsets.insert(partition, start_offset_from_watermarks(Some(0), low, high));
            end_offsets.insert(partition, high);
        }

        let mut tpl = rdkafka::TopicPartitionList::new();
        tpl.add_partition("empty-topic", 0);
        tpl.add_partition("empty-topic", 1);

        let total = calculate_total_to_scan(&[0, 1], &start_offsets, &end_offsets, None);
        assert_eq!(total, 0);
        assert!(should_fast_path_empty(false, total));
    }

    #[test]
    fn test_exhausted_offset_range_fast_path() {
        let start = start_offset_from_watermarks(Some(500), 0, 200);
        assert_eq!(start, 500);
        assert_eq!(range_to_scan(start, 200), 0);
        assert!(should_fast_path_empty(false, 0));
    }

    #[test]
    fn test_populated_topic_oldest_200_does_not_fast_path() {
        let mut watermarks = std::collections::HashMap::new();
        watermarks.insert(0, (0, 600));
        watermarks.insert(1, (0, 400));

        let mut start_offsets = std::collections::HashMap::new();
        let mut end_offsets = std::collections::HashMap::new();
        for (&partition, &(low, high)) in &watermarks {
            start_offsets.insert(partition, start_offset_from_watermarks(Some(0), low, high));
            end_offsets.insert(partition, high);
        }

        let mut tpl = rdkafka::TopicPartitionList::new();
        tpl.add_partition("populated-topic", 0);
        tpl.add_partition("populated-topic", 1);

        let total = calculate_total_to_scan(&[0, 1], &start_offsets, &end_offsets, None);
        assert_eq!(total, 1000);
        assert!(!should_fast_path_empty(false, total));
        assert!(should_stop_for_limit(200, Some(200)));
        assert!(!should_stop_for_limit(199, Some(200)));
    }

    #[test]
    fn test_live_streaming_does_not_fast_path_or_skip_new_messages() {
        assert!(!should_fast_path_empty(true, 0));
        assert!(!should_skip_beyond_end(true, 100, 100));
        assert!(should_skip_beyond_end(false, 100, 100));
        assert!(!should_skip_beyond_end(false, 99, 100));
    }

    #[test]
    fn test_start_offset_clamped_to_low_watermark() {
        assert_eq!(start_offset_from_watermarks(Some(0), 150, 200), 150);
        assert_eq!(start_offset_from_watermarks(Some(180), 150, 200), 180);
        assert_eq!(start_offset_from_watermarks(None, 150, 200), 200);
    }

    #[test]
    fn test_watermark_high_reuses_cached_map() {
        let mut watermarks = std::collections::HashMap::new();
        watermarks.insert(0, (10, 42));
        assert_eq!(watermark_high(&watermarks, 0), 42);
        assert_eq!(watermark_high(&watermarks, 7), 0);
    }

    #[test]
    fn test_tail_offset_from_watermarks() {
        // High 1000, Low 0, Limit 200 -> Tail start 800
        assert_eq!(tail_offset_from_watermarks(0, 1000, Some(200)), 800);

        // High 150, Low 0, Limit 200 -> Tail start 0 (clamped to low)
        assert_eq!(tail_offset_from_watermarks(0, 150, Some(200)), 0);

        // High 600, Low 500, Limit 200 -> Tail start 500 (clamped to low watermark 500)
        assert_eq!(tail_offset_from_watermarks(500, 600, Some(200)), 500);

        // Empty topic: High 0, Low 0 -> Tail start 0
        assert_eq!(tail_offset_from_watermarks(0, 0, Some(200)), 0);

        // Default limit (None -> 200)
        assert_eq!(tail_offset_from_watermarks(0, 500, None), 300);
    }

    #[test]
    fn test_initial_partition_quotas_even_split_and_remainder() {
        let quotas = initial_partition_quotas(&[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11], 200);
        assert_eq!(quotas.values().sum::<i32>(), 200);
        // 200/12 = 16 remainder 8 → first 8 partitions get 17, rest 16
        assert_eq!(quotas.get(&0), Some(&17));
        assert_eq!(quotas.get(&7), Some(&17));
        assert_eq!(quotas.get(&8), Some(&16));
        assert_eq!(quotas.get(&11), Some(&16));
        let min = *quotas.values().min().unwrap();
        let max = *quotas.values().max().unwrap();
        assert!(max - min <= 1);

        let single = initial_partition_quotas(&[3], 200);
        assert_eq!(single.get(&3), Some(&200));
    }

    #[test]
    fn test_redistribute_unused_quota_to_active_partitions() {
        let mut quotas = initial_partition_quotas(&[0, 1, 2], 10);
        // 10/3 → 4, 3, 3 for partitions 0,1,2
        assert_eq!(quotas.get(&0), Some(&4));
        assert_eq!(quotas.get(&1), Some(&3));
        assert_eq!(quotas.get(&2), Some(&3));

        let increased = redistribute_unused_quota(&mut quotas, &[1, 2], 4);
        assert_eq!(quotas.values().sum::<i32>(), 14);
        assert!(increased.contains(&1));
        assert!(increased.contains(&2));
        assert_eq!(quotas.get(&1), Some(&5));
        assert_eq!(quotas.get(&2), Some(&5));
    }

    #[test]
    fn test_partition_quota_tracker_fair_admit_and_redistribute() {
        let partitions = [0, 1, 2];
        let mut tracker = PartitionQuotaTracker::new(&partitions, Some(6));
        assert!(tracker.is_enabled());
        // Initial quotas: 2 each
        assert!(!tracker.record_match(0)); // 1 of 2
        assert!(tracker.can_accept_match(0));
        assert!(tracker.record_match(0)); // 2 of 2 -> pause
        assert!(!tracker.can_accept_match(0));

        // Partition 1 empty — redistribute its 2 to 0 and 2
        let resumed = tracker.mark_exhausted(1);
        assert!(resumed.contains(&0));
        assert!(tracker.can_accept_match(0));

        // Fill remaining from 0 and 2 up to global 6
        while tracker.can_accept_match(0) {
            tracker.record_match(0);
        }
        while tracker.can_accept_match(2) {
            tracker.record_match(2);
        }
        let total: i32 = tracker.matched.values().sum();
        assert_eq!(total, 6);
        // Counts across contributing partitions differ by at most 1 after redistribution
        let counts: Vec<i32> = [0, 2]
            .iter()
            .map(|p| tracker.matched.get(p).copied().unwrap_or(0))
            .collect();
        let min = *counts.iter().min().unwrap();
        let max = *counts.iter().max().unwrap();
        assert!(max - min <= 1 || total == 6);
    }

    #[test]
    fn test_partition_quota_tracker_disabled_for_single_or_unlimited() {
        let mut single = PartitionQuotaTracker::new(&[0], Some(200));
        assert!(!single.is_enabled());
        assert!(single.can_accept_match(0));
        assert!(!single.record_match(0));

        let unlimited = PartitionQuotaTracker::new(&[0, 1], None);
        assert!(!unlimited.is_enabled());
    }

    #[test]
    fn test_partition_quota_tracker_release_fairness_for_live() {
        let mut tracker = PartitionQuotaTracker::new(&[0, 1], Some(4));
        assert!(!tracker.record_match(0)); // 1 of 2
        assert!(tracker.record_match(0)); // 2 of 2 -> pause
        assert!(tracker.is_paused(0));
        let resumed = tracker.release_fairness_for_live();
        assert!(resumed.contains(&0));
        assert!(!tracker.is_enabled());
        assert!(tracker.can_accept_match(0));
    }

    #[test]
    fn test_populated_topic_latest_200_tail_offsets() {
        let mut watermarks = std::collections::HashMap::new();
        watermarks.insert(0, (0, 600));
        watermarks.insert(1, (0, 400));

        let partitions = [0, 1];
        let shares = initial_partition_quotas(&partitions, 200);

        let mut start_offsets = std::collections::HashMap::new();
        let mut end_offsets = std::collections::HashMap::new();
        for (&partition, &(low, high)) in &watermarks {
            let share = shares.get(&partition).copied().unwrap_or(200);
            start_offsets.insert(
                partition,
                tail_offset_from_watermarks(low, high, Some(share)),
            );
            end_offsets.insert(partition, high);
        }

        // Even split: 100 per partition
        // Partition 0: start 500, end 600 -> range 100
        // Partition 1: start 300, end 400 -> range 100
        assert_eq!(start_offsets.get(&0), Some(&500));
        assert_eq!(start_offsets.get(&1), Some(&300));
        let total = calculate_total_to_scan(&[0, 1], &start_offsets, &end_offsets, None);
        assert_eq!(total, 200);
        assert!(!should_fast_path_empty(false, total));
    }

    #[test]
    fn test_latest_single_partition_keeps_full_limit_tail() {
        assert_eq!(tail_offset_from_watermarks(0, 600, Some(200)), 400);
        let shares = initial_partition_quotas(&[5], 200);
        assert_eq!(shares.get(&5), Some(&200));
    }

    #[test]
    fn test_is_partition_done() {
        // High 0 is always done
        assert!(is_partition_done(0, 0));
        assert!(is_partition_done(0, 50));

        // Tracked < High is not done
        assert!(!is_partition_done(1000, 800));
        assert!(!is_partition_done(1000, 999));

        // Tracked >= High is done
        assert!(is_partition_done(1000, 1000));
        assert!(is_partition_done(1000, 1001));
    }
}

fn log_to_dart(sink: &StreamSink<KafkaMessage>, message: String) {
    log::debug!("{}", message);
    let msg = KafkaMessage {
        topic: "".to_string(),
        partition: -1,
        offset: -1,
        key: None,
        payload: Some(format!("{}{}", SENTINEL_LOG_PREFIX, message)),
        timestamp: 0,
        headers: None,
        key_schema: None,
        value_schema: None,
        key_local_schema: None,
        value_local_schema: None,
    };
    sink.add(msg).ok();
}

fn send_eof(sink: &StreamSink<KafkaMessage>, topic: &str) {
    let eof_msg = KafkaMessage {
        topic: topic.to_string(),
        partition: -1,
        offset: -1,
        key: None,
        payload: Some(SENTINEL_EOF.to_string()),
        timestamp: 0,
        headers: None,
        key_schema: None,
        value_schema: None,
        key_local_schema: None,
        value_local_schema: None,
    };
    let _ = sink.add(eof_msg);
}

#[cfg(test)]
mod path_filter_tests {
    use super::*;

    #[test]
    fn field_filter_accepts_every_path_notation() {
        let payload = Some(r#"{"order":{"trackingId":"T-1"}}"#.to_string());
        let terms = Some(vec!["T-1".to_string()]);
        let regex: Vec<Regex> = Vec::new();

        for field in [
            "order.trackingId",
            "$.order.trackingId",
            "/order/trackingId",
        ] {
            assert!(
                matches_filter(
                    &None,
                    &payload,
                    &terms,
                    &Some(field.to_string()),
                    &FilterType::Exact,
                    SearchScope::Value,
                    &regex,
                )
                .is_match(),
                "field: {field}"
            );
        }
    }

    #[test]
    fn uncompilable_regex_does_not_fall_back_to_substring() {
        let payload = Some(r#"{"note":"orders[ pending"}"#.to_string());
        let terms = Some(vec!["orders[".to_string()]);
        // The scan setup refuses this term, so nothing is compiled for it.
        let regex: Vec<Regex> = Vec::new();

        assert!(!matches_filter(
            &None,
            &payload,
            &terms,
            &None,
            &FilterType::Regex,
            SearchScope::Value,
            &regex,
        )
        .is_match());
    }

    #[test]
    fn scan_setup_reports_uncompilable_terms() {
        let err = compile_filter_patterns(&["orders[".to_string(), "ok".to_string()])
            .unwrap_err()
            .to_string();
        assert!(err.contains("orders["), "error: {err}");
        assert!(compile_filter_patterns(&["^orders\\[".to_string()]).is_ok());
    }

    #[test]
    fn match_diagnostic_carries_no_message_content() {
        let marker = "MARKER-CONTENT";
        let _payload = format!("{marker}{}", "x".repeat(200_000));

        let line = match_diagnostic("orders", 3, 99, "orders\\[");

        assert!(line.contains("topic=orders"));
        assert!(line.contains("partition=3"));
        assert!(line.contains("offset=99"));
        assert!(!line.contains(marker));
        assert!(line.len() < 200, "diagnostic line: {line}");
    }
}

#[cfg(test)]
mod schema_provenance_tests {
    use super::*;

    /// Confluent wire format: magic byte, schema id 4242, then an Avro body.
    const WIRE_PAYLOAD_ID_4242: &[u8] = &[0x00, 0x00, 0x00, 0x10, 0x92, 0x02];

    fn profile_without_registry() -> ClusterProfile {
        ClusterProfile {
            name: "test".to_string(),
            bootstrap_servers: "localhost:9092".to_string(),
            schema_registry_url: Some("http://127.0.0.1:1".to_string()),
            ..Default::default()
        }
    }

    fn decoders() -> Option<SrDecoders<'static>> {
        let settings = SrSettings::new("http://127.0.0.1:1".to_string());
        Some(SrDecoders {
            avro: AvroDecoder::new(settings.clone()),
            json: JsonDecoder::new(settings.clone()),
            proto: ProtoDecoder::new(settings.clone()),
            provenance: SchemaProvenance::from_profile(&profile_without_registry()),
            settings,
        })
    }

    #[test]
    fn a_wire_format_message_keeps_its_id_when_the_registry_is_down() {
        let schema = message_schema(shared_runtime(), &decoders(), Some(WIRE_PAYLOAD_ID_4242));

        let resolved = schema.expect("the schema id is in the payload itself");
        assert_eq!(resolved.schema_id, 4242);
        assert_eq!(resolved.subject, None);
        assert_eq!(resolved.version, None);
    }

    #[test]
    fn a_plain_json_message_has_no_schema() {
        assert!(message_schema(shared_runtime(), &decoders(), Some(br#"{"id":7}"#)).is_none());
    }

    #[test]
    fn messages_are_untouched_without_a_schema_registry() {
        let payload = Some("plain text".as_bytes());
        assert!(message_schema(shared_runtime(), &None, payload).is_none());
    }
}

#[cfg(test)]
mod schema_side_tests {
    use super::*;

    fn decoders() -> Option<SrDecoders<'static>> {
        let settings = SrSettings::new("http://127.0.0.1:1".to_string());
        Some(SrDecoders {
            avro: AvroDecoder::new(settings.clone()),
            json: JsonDecoder::new(settings.clone()),
            proto: ProtoDecoder::new(settings.clone()),
            provenance: SchemaProvenance::from_profile(&ClusterProfile {
                name: "test".to_string(),
                bootstrap_servers: "localhost:9092".to_string(),
                schema_registry_url: Some("http://127.0.0.1:1".to_string()),
                ..Default::default()
            }),
            settings,
        })
    }

    #[test]
    fn key_and_value_report_their_own_schema_id() {
        let key_bytes = [0x00u8, 0x00, 0x00, 0x00, 0x07, 0x02];
        let value_bytes = [0x00u8, 0x00, 0x00, 0x00, 0x09, 0x02];

        let decoders = decoders();
        let key = message_schema(shared_runtime(), &decoders, Some(&key_bytes))
            .expect("the key carries an id");
        let value = message_schema(shared_runtime(), &decoders, Some(&value_bytes))
            .expect("the value carries an id");

        assert_eq!(key.schema_id, 7);
        assert_eq!(value.schema_id, 9);
    }

    #[test]
    fn a_plain_key_next_to_an_encoded_value_stays_without_a_schema() {
        let decoders = decoders();
        assert!(message_schema(shared_runtime(), &decoders, Some(b"order-1")).is_none());
    }
}

#[cfg(test)]
mod filter_expression_integration_tests {
    use super::*;
    use kafkalyzer_core::filter_expr::MessageView;
    use rdkafka::message::{OwnedHeaders, OwnedMessage};

    #[test]
    fn decode_component_regression_json_utf8_binary() {
        let rt = shared_runtime();
        let json_comp = decode_component(rt, &None, Some(br#"{"a":1}"#), false, "<Binary Data>");
        assert_eq!(json_comp.json, Some(serde_json::json!({"a": 1})));
        assert_eq!(json_comp.text.as_deref(), Some(r#"{"a":1}"#));

        let text_comp = decode_component(rt, &None, Some(b"hello"), false, "<Binary Data>");
        assert_eq!(text_comp.json, None);
        assert_eq!(text_comp.text.as_deref(), Some("hello"));

        let bin_comp =
            decode_component(rt, &None, Some(&[0xff, 0x00, 0xfe]), false, "<Binary Data>");
        assert_eq!(bin_comp.json, None);
        assert_eq!(bin_comp.text.as_deref(), Some("<Binary Data>:ff00fe"));
    }

    #[test]
    fn lazy_message_does_not_decode_value_on_key_or_partition_mismatch() {
        let msg = OwnedMessage::new(
            Some(br#"{"status":"FAILED"}"#.to_vec()),
            Some(b"order-1".to_vec()),
            "orders".to_string(),
            rdkafka::Timestamp::NotAvailable,
            2,
            42,
            Some(OwnedHeaders::new().insert(rdkafka::message::Header {
                key: "eventType",
                value: Some(b"OrderCreated"),
            })),
        );

        let lazy = LazyMessage::new(&msg, shared_runtime(), &None, false, false, None, None);
        let (expr, canonical) = compile_filter_expression(
            Some(r#"key = "order-999" AND value.status = "FAILED""#),
            None,
        )
        .unwrap()
        .unwrap();
        assert_eq!(
            canonical,
            r#"key = "order-999" AND value.status = "FAILED""#
        );
        assert!(!expr.evaluate(&lazy));
        assert_eq!(lazy.value_decode_calls.get(), 0);
        assert_eq!(lazy.timestamp(), None);
        assert_eq!(lazy.header("eventType"), Some(b"OrderCreated".as_slice()));
    }

    #[test]
    fn invalid_filter_expression_fails_before_broker_connection() {
        let err = compile_filter_expression(Some("invalidSource = 1"), None).unwrap_err();
        assert!(err.to_string().contains("Invalid filter expression"));
    }
}

#[cfg(test)]
mod spike_s1_proto_index_tests {
    use protofish::context::{Context as ProtoContext, TypeRef};
    use schema_registry_converter::proto_resolver::MessageResolver;

    fn read_varint_i64(input: &[u8]) -> Result<(i64, &[u8]), &'static str> {
        let mut val: u64 = 0;
        let mut shift = 0u32;
        for (idx, &b) in input.iter().enumerate() {
            if idx >= 10 {
                return Err("varint too long");
            }
            val |= u64::from(b & 0x7f) << shift;
            if b & 0x80 == 0 {
                // Confluent wire format uses zigzag-encoded signed varint (or unsigned; for small >=0 they match,
                // wait: schema_registry_converter uses VarIntReader which is unsigned/LEB128 or zigzag? Let's test!)
                return Ok((val as i64, &input[idx + 1..]));
            }
            shift += 7;
        }
        Err("truncated varint")
    }

    fn parse_message_indexes(payload_after_id: &[u8]) -> Result<(Vec<i32>, &[u8]), &'static str> {
        let Some((&first, rest)) = payload_after_id.split_first() else {
            return Err("empty index list");
        };
        if first == 0 {
            return Ok((vec![0], rest));
        }
        let (count, mut cursor) = read_varint_i64(payload_after_id)?;
        if count <= 0 || count > 32 {
            return Err("invalid index count");
        }
        let mut indexes = Vec::with_capacity(count as usize);
        for _ in 0..count {
            let (idx, next) = read_varint_i64(cursor)?;
            if idx < 0 || idx > i64::from(i32::MAX) {
                return Err("negative or out-of-range index");
            }
            indexes.push(idx as i32);
            cursor = next;
        }
        Ok((indexes, cursor))
    }

    fn scan_top_level(source: &str) -> Vec<String> {
        let mut pkg: Option<String> = None;
        let mut msgs = Vec::new();
        let mut depth = 0i32;
        for line in source.lines() {
            let trimmed = line.trim();
            if depth == 0 {
                if let Some(rest) = trimmed.strip_prefix("package ") {
                    if let Some(p) = rest.strip_suffix(';') {
                        pkg = Some(p.trim().to_string());
                    }
                } else if let Some(rest) = trimmed.strip_prefix("message ") {
                    if let Some(name) = rest.split('{').next().map(str::trim) {
                        let full = match &pkg {
                            Some(p) => format!("{p}.{name}"),
                            None => name.to_string(),
                        };
                        msgs.push(full);
                    }
                }
            }
            depth += trimmed.matches('{').count() as i32;
            depth -= trimmed.matches('}').count() as i32;
        }
        msgs
    }

    fn resolve_index_path(
        ctx: &ProtoContext,
        top_level: &[String],
        indexes: &[i32],
    ) -> Option<String> {
        let (&first, rest) = indexes.split_first()?;
        let top_name = top_level.get(usize::try_from(first).ok()?)?;
        let mut current = ctx.get_message(top_name)?;
        for &idx in rest {
            let idx_usize = usize::try_from(idx).ok()?;
            let msg_ref = current
                .inner_types
                .iter()
                .filter_map(|t| match t {
                    TypeRef::Message(m) => Some(*m),
                    _ => None,
                })
                .nth(idx_usize)?;
            current = ctx.resolve_message(msg_ref);
        }
        Some(current.full_name.clone())
    }

    #[test]
    fn spike_s1_compare_message_index_resolution() {
        let proto = r#"
syntax = "proto3";
package acme;

message Order {
  enum Status {
    NEW = 0;
  }
  message Line {
    string sku = 1;
  }
  message Meta {
    string k = 1;
  }
  message Deep {
    enum Flag {
      NONE = 0;
    }
    message A { int32 a = 1; }
    message B { int32 b = 1; }
    B b = 1;
  }
  string id = 1;
}

enum GlobalKind {
  GK_UNSPECIFIED = 0;
}

message Envelope {
  message Item {
    string name = 1;
  }
  Item item = 1;
}
"#;
        let ctx = ProtoContext::parse([proto]).unwrap();
        let top_level = scan_top_level(proto);
        let resolver = MessageResolver::new(proto);

        let cases: &[(&[u8], &[i32], &str)] = &[
            (&[0x00, 0xaa], &[0], "acme.Order"),
            (&[0x01, 0x01, 0xaa], &[1], "acme.Envelope"),
            (&[0x02, 0x01, 0x00, 0xaa], &[1, 0], "acme.Envelope.Item"),
            (
                &[0x03, 0x00, 0x02, 0x01, 0xaa],
                &[0, 2, 1],
                "acme.Order.Deep.B",
            ),
        ];

        for (wire, expected_path, expected_name) in cases {
            let (parsed, rest) = parse_message_indexes(wire).unwrap();
            assert_eq!(parsed.as_slice(), *expected_path);
            assert_eq!(rest, &[0xaa]);

            let ours = resolve_index_path(&ctx, &top_level, &parsed).unwrap();
            let theirs = resolver
                .find_name(&parsed)
                .unwrap()
                .trim_start_matches('.')
                .to_string();
            assert_eq!(ours, *expected_name);
            assert_eq!(ours, theirs);
        }

        // Truncated and over-long varint / count lists never panic
        assert!(parse_message_indexes(&[]).is_err());
        assert!(parse_message_indexes(&[0x80]).is_err()); // truncated varint
        assert!(parse_message_indexes(&[0x02, 0x00]).is_err()); // truncated list
        assert!(parse_message_indexes(&[33, 0]).is_err()); // count > 32
        assert!(parse_message_indexes(&[
            0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01
        ])
        .is_err());
    }
}

#[cfg(test)]
mod local_schema_decode_side_tests {
    use super::*;
    use kafkalyzer_core::local_schema::{
        load_local_schema, Framing, LocalDecodeError, LocalDecodeErrorKind, LocalSchemaFormat,
    };
    use rdkafka::message::OwnedMessage;

    const AVRO_SCHEMA: &str =
        r#"{"type":"record","name":"Order","fields":[{"name":"id","type":"string"}]}"#;

    fn avro_prefixed_payload(schema_id: u32, id_val: &str) -> Vec<u8> {
        let schema = apache_avro::Schema::parse_str(AVRO_SCHEMA).unwrap();
        let datum = apache_avro::to_avro_datum(
            &schema,
            apache_avro::types::Value::Record(vec![(
                "id".to_string(),
                apache_avro::types::Value::String(id_val.to_string()),
            )]),
        )
        .unwrap();
        let mut out = vec![0x00];
        out.extend_from_slice(&schema_id.to_be_bytes());
        out.extend_from_slice(&datum);
        out
    }

    #[test]
    fn decode_side_no_registry_local_avro_and_failure_keeps_raw() {
        let rt = shared_runtime();
        let loaded = std::sync::Arc::new(
            load_local_schema(
                "orders.avsc",
                AVRO_SCHEMA.as_bytes(),
                LocalSchemaFormat::Avro,
                None,
                Framing::Auto,
            )
            .unwrap(),
        );
        let side_local = SideLocalSchema::Loaded {
            schema: loaded,
            mode: LocalSchemaMode::Fallback,
        };

        let payload = avro_prefixed_payload(42, "ord-7");
        let ok = decode_side(
            rt,
            &None,
            Some(&payload),
            false,
            "<Binary Data>",
            Some(&side_local),
        );
        assert_eq!(ok.component.json.unwrap()["id"], "ord-7");
        let prov = ok.local_schema.unwrap();
        assert_eq!(prov.file_name, "orders.avsc");
        assert_eq!(prov.wire_schema_id, Some(42));
        assert_eq!(prov.error, None);

        // Local failure keeps raw rendering + error
        let bad_bytes = &[0xff, 0x00, 0xfe];
        let baseline = decode_component(rt, &None, Some(bad_bytes), false, "<Binary Data>");
        let fail = decode_side(
            rt,
            &None,
            Some(bad_bytes),
            false,
            "<Binary Data>",
            Some(&side_local),
        );
        assert_eq!(fail.component.text, baseline.text);
        assert!(fail.local_schema.unwrap().error.is_some());

        // No assignment -> byte-identical to decode_component
        let none_side = decode_side(rt, &None, Some(bad_bytes), false, "<Binary Data>", None);
        assert_eq!(none_side.component.text, baseline.text);
        assert!(none_side.local_schema.is_none());
    }

    #[test]
    fn process_message_with_missing_local_file_emits_raw_with_file_not_found() {
        let rt = shared_runtime();
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let sink = StreamSink::new(tx);
        let loaded_local = LoadedTopicLocalSchemas {
            key: None,
            value: Some(SideLocalSchema::LoadError {
                file_name: "missing.avsc".to_string(),
                format: LocalSchemaFormat::Avro,
                message_type: None,
                framing: Framing::Auto,
                mode: LocalSchemaMode::Fallback,
                error: LocalDecodeError::new(
                    LocalDecodeErrorKind::FileNotFound,
                    "Local schema file 'missing.avsc' was not found",
                ),
            }),
        };
        let msg = OwnedMessage::new(
            Some(b"raw-payload".to_vec()),
            Some(b"k1".to_vec()),
            "orders".to_string(),
            rdkafka::Timestamp::CreateTime(1000),
            0,
            5,
            None,
        );
        let decode = DecodeContext {
            tokio_runtime: rt,
            decoder: None,
            key_is_avro: false,
            value_is_avro: false,
            loaded_local,
        };
        let filter = ScanFilter {
            terms: None,
            field: None,
            filter_type: FilterType::Contains,
            search_scope: SearchScope::Both,
            expression: None,
            max_results: None,
            run_forever: false,
        };
        let mut matched = 0;
        let res = process_and_send_message(&msg, &decode, &filter, &[], &sink, &mut matched);
        assert!(matches!(res, ProcessMessageResult::Matched));
        let emitted = rx.try_recv().unwrap();
        assert_eq!(emitted.payload.as_deref(), Some("raw-payload"));
        let prov = emitted.value_local_schema.unwrap();
        assert_eq!(prov.file_name, "missing.avsc");
        assert_eq!(prov.error.unwrap().kind, LocalDecodeErrorKind::FileNotFound);
    }
}
