# Proposal

## Why

On large Kafka clusters with more than 500 consumer groups, the MCP server's `kafka_list_consumer_groups` tool silently drops arbitrary groups past the hardcoded 500-entry ceiling (`CEILING_MAX_LIST_ENTRIES = 500`) without sorting, filtering, or pagination, and `kafka_get_consumer_lag` offers no parameters to narrow large partition lists. At the same time, the shared consumer-group lag backend (`kafkalyzer-kafka`) and the desktop Consumer Lag screen (`ConsumerLagView`) generate severe broker load and latency: every chunk or single-group lag lookup creates two separate librdkafka clients (`AdminClient` and `BaseConsumer`), runs a full-cluster deprecated `rd_kafka_list_groups(NULL)` describe across all brokers and all groups, fetches topic metadata and partition watermarks sequentially one RPC at a time, and in the UI resets `_isCycleRunning` before background lag chunks finish — allowing 30-second auto-refreshes to spawn overlapping, uncancellable broker-query storms.

## What Changes

- **Lift the 500-entry ceiling for MCP `kafka_list_consumer_groups` and add parameter-based filtering & pagination:**
  - Remove the hardcoded 500-entry ceiling for `kafka_list_consumer_groups` so callers can retrieve all matching groups up to the existing 1 MB complete-result budget (`max_result_bytes`), while keeping the 500-entry ceiling for `kafka_list_topics` and `kafka_list_schemas` unchanged.
  - Add optional `name_filter` (case-insensitive substring), `state_filter` (case-insensitive exact state match or list), `offset`, and `max_list_entries` parameters to `kafka_list_consumer_groups`, with deterministic sorting by `group_id` before slicing.
  - Enforce the 1 MB `max_result_bytes` budget on both `kafka_list_consumer_groups` and `kafka_get_consumer_lag` (dropping trailing entries with `stop_reason: result_budget` and a note when the budget is hit).
- **Add parameter-based narrowing to MCP `kafka_get_consumer_lag`:**
  - Add optional `topic_filter` (case-insensitive substring match on topic name) and `only_lagging` (boolean: keep partitions with lag > 0, or non-`known` partitions when diagnosing incomplete/error states — specified precisely in the delta spec) parameters so callers can inspect relevant partitions without pulling thousands of caught-up entries.
  - Forward MCP cancellation (`ctx.cancel`) into consumer-group listing and lag-reading operations so disconnected or cancelled calls stop querying the broker promptly.
- **Eliminate broker-load and latency bottlenecks in `kafkalyzer-kafka` (shared by MCP and Desktop GUI):**
  - Replace the deprecated full-cluster `rd_kafka_list_groups(NULL)` call in lightweight group listing (`fetch_consumer_groups`) with the read-only Admin API `rd_kafka_ListConsumerGroups` (no cluster-wide member describe on listing).
  - Never call full-cluster `fetch_group_list(None)` when querying specific target `group_ids` (`fetch_consumer_group_lag`, `fetch_consumer_group_lags`, streaming refresh): describe only the requested groups.
  - Eliminate duplicate client creation (`AdminClient` + `BaseConsumer`) by using a single `AdminClient` (reusing `admin.inner()` for metadata / group queries) per operation or refresh cycle.
  - Replace sequential per-partition `fetch_watermarks(topic, partition)` loops with batched read-only `rd_kafka_ListOffsets` (`RD_KAFKA_OFFSET_SPEC_LATEST`) calls, replace sequential per-topic `fetch_metadata(Some(topic))` calls with a shared cluster metadata snapshot per batch/cycle, and pipeline `rd_kafka_ListConsumerGroupOffsets` with bounded concurrency on the shared `AdminClient`.
- **Fix refresh-cycle overlap and client/cache churn in the Desktop GUI (`ConsumerLagView`) and Flutter-Rust bridge:**
  - Fix the existing spec violation in `ConsumerLagView` where `_isCycleRunning` is cleared before background lag chunks finish (violating `consumer-lag-monitoring` → *Refresh Consumer Lag*).
  - Add an additive, cancellable streaming bridge API (`stream_consumer_group_lags`) that executes a full refresh cycle over a single shared `AdminClient` with shared topic-metadata and watermark caches, streams completed group batches back to Dart within the configured concurrency limit, and exits immediately when the Dart stream subscription is cancelled (cluster switch, dispose, or reset). Existing bridge functions (`fetch_consumer_groups`, `fetch_consumer_group_lag`, `fetch_consumer_group_lags`, `fetch_consumer_lags`) remain intact for backwards compatibility.

## How

1. Extract pure group filtering, sorting, pagination, partition filtering, and lag summary helpers into `kafkalyzer-core` so they are unit-tested without a broker.
2. Refactor `kafkalyzer-kafka::kafka_metadata` to use a single `AdminClient` per call/session, `rd_kafka_ListConsumerGroups` for lightweight listing, targeted group description for specific group IDs, batched cluster metadata + `rd_kafka_ListOffsets` (`RD_KAFKA_OFFSET_SPEC_LATEST`) for watermarks, bounded concurrent `rd_kafka_ListConsumerGroupOffsets`, and cooperative `AtomicBool` cancellation.
3. Update `kafkalyzer-mcp` (`catalog.rs`, `handler.rs`, `limits.rs`, `list_consumer_groups.rs`, `get_consumer_lag.rs`, tool descriptions) to support the lifted limit, new parameters, deterministic ordering, 1 MB `fit_entries_to_budget` enforcement, and cancellation forwarding.
4. Add an additive streaming bridge request (`ConsumerGroupLagStreamRequest` + `stream_consumer_group_lags`) in `rust/src/api/kafka_metadata.rs`, regenerate bridge bindings and mocks, and update `KafkaMetadataService` and `ConsumerLagView` to stream refresh cycles with a shared client/cache and keep `_isCycleRunning` true until the entire cycle completes or is cancelled.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `mcp-server`: Lift the 500-entry ceiling on `kafka_list_consumer_groups` (bounded by the 1 MB complete-result cap), add deterministic sorting, filtering (`name_filter`, `state_filter`) and pagination (`offset`, `max_list_entries`) to `kafka_list_consumer_groups`, add narrowing filters (`topic_filter`, `only_lagging`) to `kafka_get_consumer_lag`, enforce the 1 MB complete-result budget on both tools, and honor cancellation.

*(Note: The `_isCycleRunning` overlap fix and the backend/streaming performance improvements in `kafkalyzer-kafka` and `ConsumerLagView` bring the implementation into full compliance with the existing `consumer-lag-monitoring` and `consumer-group-member-insights` specifications without altering their normative requirements; no spec delta is needed for those capabilities.)*

## Read-Only Impact

Adds strictly read-only librdkafka Admin API calls in `kafkalyzer-kafka`:
- `rd_kafka_ListConsumerGroups` (read-only cluster consumer-group listing)
- `rd_kafka_ListOffsets` with `RD_KAFKA_OFFSET_SPEC_LATEST` (read-only log-end offset lookup)
- `rd_kafka_DescribeConsumerGroups` (read-only group describe, where applicable; see design)

No producer, offset commit, offset reset, group subscription, or mutating admin API is added. `scripts/check_read_only.sh` MUST pass unchanged with zero new exceptions.

## Non-Goals

- Lifting the 500-entry ceiling on `kafka_list_topics` or `kafka_list_schemas` (kept at 500 per current scope).
- Persistent cross-refresh / cross-request caching of watermarks or group lists between separate user refreshes or separate MCP tool calls (caches are strictly scoped to a single batch or refresh cycle so lag data stays fresh).
- Background polling outside `ConsumerLagView` or stall alerting (tracked separately by `lag-stall-detection-and-alerts` in `design/kafkalyzer_verbesserungskonzept_und_roadmap.md`).
- Adding new MCP tools (e.g., batch multi-group lag tool); the 12-tool catalogue count remains unchanged.

## Prerequisites

None.

## Impact

- **Rust crates:** `rust/kafkalyzer-core`, `rust/kafkalyzer-kafka`, `rust/kafkalyzer-mcp`, `rust/src/api/kafka_metadata.rs` (plus generated `rust/src/frb_generated.rs`).
- **Dart / Flutter:** `lib/src/rust/` (generated), `lib/src/services/kafka_metadata_service.dart`, `lib/src/features/consumer/presentation/consumer_lag_view.dart`, checked-in mocks (`test/src/rust/api/rust_mocks.mocks.dart`), and tests (`test/src/features/consumer/presentation/consumer_lag_view_test.dart`, MCP unit/protocol/broker e2e tests, Kafka integration tests).
- **Dependencies:** No new Rust crates or Dart packages; uses APIs already present in pinned `rdkafka-sys = 4.7.0` (librdkafka 2.3.0).
- **Documentation:** Update MCP limits summary in `README.md` to reflect `kafka_list_consumer_groups` ceiling removal and new filter/pagination parameters.
