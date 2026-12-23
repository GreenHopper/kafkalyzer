# Design

## Context

Consumer group listing and lag reading are shared between two entry points:
1. The desktop GUI (`ConsumerLagView` → `KafkaMetadataService` → `rust/src/api/kafka_metadata.rs` → `kafkalyzer-kafka::kafka_metadata`).
2. The standalone stdio MCP server (`kafkalyzer-mcp` tools `kafka_list_consumer_groups`, `kafka_get_consumer_lag`, `kafka_inspect_lagging_message` → `kafkalyzer-kafka::kafka_metadata`).

Inspection of the current implementation revealed six interlocking issues:
1. **Hard 500 ceiling & missing filters in MCP:** `kafka_list_consumer_groups` clamps `max_list_entries` to `CEILING_MAX_LIST_ENTRIES = 500`, does not sort before truncating, has no `name_filter`, `state_filter`, or `offset`, and does not enforce `max_result_bytes` (1 MB). `kafka_get_consumer_lag` has no `topic_filter` or `only_lagging` parameter and also lacks a 1 MB result-budget guard. Neither tool forwards `ctx.cancel`.
2. **Full-cluster deprecated `rd_kafka_list_groups(NULL)` on every chunk / single-group call:** `fetch_consumer_lags_for_targets` invokes `main_consumer.fetch_group_list(None, timeout)` even when `target_group_ids` contains 1 or 20 groups. On a 600-group cluster, one GUI refresh (1 list call + 30 chunks of 20) triggers 31 full-cluster group describes (`31 × 600 = 18,600` group describes).
3. **Sequential per-partition / per-topic / per-group RPC loops:** Inside `fetch_consumer_lags_for_targets`, `list_consumer_group_offsets` runs serially per group, `fetch_metadata(Some(topic))` runs serially per topic, and `fetch_watermarks(topic, partition)` runs serially per partition (1 blocking RPC per partition; 5 s timeout per unreachable partition).
4. **Duplicate client creation and lost caches across chunks:** Every call creates both an `AdminClient` and a `BaseConsumer` (even though `AdminClient::inner()` already provides `fetch_metadata` and `fetch_group_list`) and discards topic-metadata and watermark caches after every 20-group chunk. A 500-group GUI refresh opens 50 fresh TCP/TLS/SASL client connections and re-fetches watermarks for shared topics up to 25 times.
5. **Refresh-cycle overlap bug in `ConsumerLagView`:** `_isCycleRunning` is cleared in `finally` immediately after `fetchConsumerGroups()` completes — while all 20-group lag chunks are still running in the background. When a full refresh exceeds the 30 s auto-refresh interval, the timer launches overlapping cycles while abandoned Rust calls keep hammering the brokers without cancellation.
6. **O(N) row lookup on chunk updates:** `_runLagChunk` scans `_lags.indexWhere(...)` linearly for every returned group.

Constraints from project context:
- Strictly read-only (`scripts/check_read_only.sh` passes unchanged, zero new exceptions).
- No new dependencies unless justified; pinned `rdkafka-sys = 4.7.0` (librdkafka 2.3.0) already exposes `rd_kafka_ListConsumerGroups`, `rd_kafka_DescribeConsumerGroups`, `rd_kafka_ListConsumerGroupOffsets`, and `rd_kafka_ListOffsets` (`RD_KAFKA_OFFSET_SPEC_LATEST`).
- Additive bridge compatibility: existing Rust-Dart bridge functions and DTOs remain unchanged.
- `ConsumerLagView` uses `package:material_ui/material_ui.dart`, receives session-wide state via constructor parameter defaults, and does not introduce feature import cycles.

## Goals / Non-Goals

**Goals:**
- Remove the 500-entry ceiling on MCP `kafka_list_consumer_groups` while protecting responses with the 1 MB complete-result budget (`max_result_bytes`), deterministic ordering, filtering (`name_filter`, `state_filter`), and pagination (`offset`, `max_list_entries`).
- Add `topic_filter` and `only_lagging` narrowing plus 1 MB result-budget enforcement to MCP `kafka_get_consumer_lag`, and honor MCP cancellation in both tools.
- Eliminate the O(G²) cluster-wide group-describe storm, sequential watermark/metadata/offset RPCs, and duplicate client connections in `kafkalyzer-kafka`.
- Fix the `_isCycleRunning` overlap bug in `ConsumerLagView` and stream full refresh cycles over a single shared `AdminClient` with shared topic-metadata and watermark caches and clean stream-based cancellation.

**Non-Goals:**
- Changing the 500-entry ceiling on `kafka_list_topics` or `kafka_list_schemas`.
- Caching lag/watermarks across separate refresh cycles or separate MCP calls.
- Adding new MCP tools beyond the 12-tool catalogue.
- Splitting `consumer_lag_view.dart` into separate widgets beyond what is strictly needed for this change (it is already above the 800-line baseline; new helpers/files must stay small and clean).

## Decisions

### 1. Layer Assignment

- **`kafkalyzer-core` (pure, broker-free, unit-tested):**
  - New module or extension in `kafkalyzer-core::consumer_lag`:
    - `ConsumerGroupQuery { name_filter: Option<String>, state_filter: Option<String>, offset: usize, limit: Option<usize> }` and `filter_and_page_groups(...)` returning matched total, deterministically sorted by `group_id` ascending, sliced by `offset` and `limit`, and whether truncated by `limit`.
    - `PartitionLagFilter { topic_filter: Option<String>, only_lagging: bool }` and `filter_partition_lags(...)` returning:
      - `total_matching_partitions`: count of partitions matching `topic_filter` before `only_lagging`.
      - `total_lag`: sum of `lag` across `Known` partitions matching `topic_filter`.
      - `total_incomplete`: `true` if any partition matching `topic_filter` has status `NoCommit` or `Unknown`.
      - `partitions`: filtered list (when `only_lagging` is `true`, keeps `Known` partitions with `lag > 0` and all `Unknown` partitions; omits `Known` with `lag == 0` and `NoCommit`).
    - Pure helper for planning unique `(topic, partition)` watermark lookups and chunking them (`LIST_OFFSETS_CHUNK_SIZE = 500`).
- **`kafkalyzer-kafka` (all Kafka / rdkafka I/O):**
  - Single-client design: use `AdminClient<DefaultClientContext>` only; reuse `admin.inner()` for `fetch_metadata` and targeted `fetch_group_list(Some(&group_id), timeout)`, and `admin.inner().native_ptr()` for C admin calls (`rd_kafka_ListConsumerGroups`, `rd_kafka_ListConsumerGroupOffsets`, `rd_kafka_ListOffsets`).
  - Lightweight group listing (`fetch_consumer_groups` / `fetch_consumer_groups_cancellable`): use `rd_kafka_ListConsumerGroups` so listing 1,000+ groups sends only lightweight `ListGroups` RPCs (zero `DescribeGroups` traffic). Maps `rd_kafka_consumer_group_state_name` to `state`, preserves `protocol_type = "consumer"`, sets `members_count = 0`, `topics_count = 0`, `ownership_known = false`.
  - Targeted group description for lag calls (`target_group_ids: Some(ids)`):
    - **Critical finding from librdkafka 2.3.0 (`rdkafka_admin.c`):** `rd_kafka_DescribeConsumerGroups` discards raw `MemberMetadata` (subscriptions) and fails the entire batch response (`rd_kafka_buf_parse_fail`) if any member has an undecodable `MemberAssignment`. By contrast, `admin.inner().fetch_group_list(Some(&group_id), timeout)` queries **only that group's coordinator** (no cluster-wide `ListGroups`), preserves raw `MemberMetadata` + `MemberAssignment` for `kafkalyzer-core::consumer_group_protocol::{parse_subscription, parse_assignment}`, and thus guarantees 100% fidelity with `consumer-group-member-insights` (subscribed-but-unassigned topics and undecodable assignments).
    - **Design decision + Spike:** Plan Spike Task 1.1 against the compose broker to verify (a) `rd_kafka_ListConsumerGroups` behavior and error/partial handling, (b) `rd_kafka_ListOffsets` (`RD_KAFKA_OFFSET_SPEC_LATEST`) behavior including per-partition ACL/leader errors, (c) that `admin.inner().fetch_group_list(Some(&group_id), timeout)` only describes the single target group and supports bounded concurrency on a shared `AdminClient`, and (d) whether `rd_kafka_DescribeConsumerGroups` with per-group fallback to `fetch_group_list(Some(&group_id))` offers measurable gain or whether bounded-parallel `fetch_group_list(Some(&group_id))` on a single `AdminClient` is already fast and avoids the `MemberMetadata` gap altogether.
    - **Default recommendation pending spike confirmation:** Use `rd_kafka_ListConsumerGroups` for lightweight listing; for targeted lag batches, run bounded-parallel (`max_concurrency.clamp(1, 16)`) targeted `fetch_group_list(Some(&group_id))` + concurrent `rd_kafka_ListConsumerGroupOffsets` on the single shared `AdminClient`, unless Spike 1.1 shows `DescribeConsumerGroups` is strictly faster while preserving `unassigned_partitions` / `assignment_decodable` invariants.
  - Batched topic metadata: fetch cluster metadata once per session/batch via `admin.inner().fetch_metadata(None, timeout)` to populate `topic_meta_cache`; fall back to `fetch_metadata(Some(topic), timeout)` only for topics absent from the snapshot (e.g., to surface exact `TopicAuthorizationFailed` / `UnknownTopicOrPart` errors).
  - Batched log-end offsets via `rd_kafka_ListOffsets`: for each chunk of groups, collect all uncached `(topic, partition)` pairs across all groups in the chunk, deduplicate them, split into chunks of at most `500` partitions, and issue one `rd_kafka_ListOffsets` call with `RD_KAFKA_OFFSET_SPEC_LATEST` (and default `RD_KAFKA_ISOLATION_LEVEL_READ_UNCOMMITTED`) per chunk. Store results (`Ok(high)` or `Err(reason)`) in the session's `watermark_cache`. Any partition missing from the response or carrying a non-zero `rd_kafka_resp_err_t` maps to `Err(reason)` → `PartitionLagStatus::Unknown`.
  - Cooperative cancellation: all consumer-group listing and lag functions accept `cancel: &AtomicBool` (with existing public signatures delegating with a dummy `AtomicBool::new(false)` for backwards compatibility). Polling loops (`rd_kafka_queue_poll` with 100 ms slices instead of a single blocking 5,000 ms poll) check `cancel.load(Ordering::Relaxed)` and return a cancellation sentinel promptly when triggered.
  - Streaming session API: `stream_consumer_group_lags(profile, group_ids, max_concurrency, chunk_size, cancel, on_batch)` creates one `AdminClient`, initializes the shared `topic_meta_cache` and `watermark_cache`, processes `group_ids` in chunks (default 20), and invokes `on_batch(Vec<ConsumerGroupLag>)`. If `on_batch` returns `Err` (closed sink) or `cancel` is set, the loop exits immediately.
- **`rust_lib_kafkalyzer` (`rust/src/api/kafka_metadata.rs`):**
  - Additive request struct following the **Bridge parameter objects** rule:
    ```rust
    #[derive(Debug, Clone, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub struct ConsumerGroupLagStreamRequest {
        pub profile: ClusterProfile,
        pub group_ids: Vec<String>,
        pub max_concurrency: u32,
        pub chunk_size: Option<u32>,
    }
    ```
    mapped via an explicit `into_domain()` method.
  - Additive bridge function:
    `pub fn stream_consumer_group_lags(request: ConsumerGroupLagStreamRequest, sink: StreamSink<Vec<ConsumerGroupLag>>) -> Result<()>`
    Uses an `AtomicBool` cancel flag flipped as soon as `sink.add(...)` returns an error (closed channel when Dart cancels its `StreamSubscription`), stopping broker work cleanly without logging through the closed sink.
  - Existing functions (`fetch_consumer_groups`, `fetch_consumer_lags`, `fetch_consumer_group_lag`, `fetch_consumer_group_lags`) remain intact and automatically benefit from the single-client + batched-RPC backend optimizations.
- **`kafkalyzer-mcp`:**
  - `limits.rs` & `shape.rs`:
    - Keep `DEFAULT_MAX_LIST_ENTRIES = 500` and `CEILING_MAX_LIST_ENTRIES = 500` for `kafka_list_topics` and `kafka_list_schemas`.
    - Add a dedicated resolution helper (e.g., `resolve_consumer_group_list(max_list_entries: Option<usize>)`) that does NOT clamp `max_list_entries` to 500 and leaves `max_list_entries` unset (`None`) when omitted (meaning unbounded by count, bounded by `max_result_bytes = 1 MB`).
    - Represent `LimitsReport.max_list_entries` as `Option<usize>` with `#[serde(skip_serializing_if = "Option::is_none")]` (or keep `Some(500)` for all other tools so existing JSON shapes stay identical, and emit `None`/omitted only when `kafka_list_consumer_groups` runs without an entry cap, or `Some(n)` when the caller passed `max_list_entries: n`).
  - `catalog.rs`:
    - `ListGroupsInput`: `cluster`, `name_filter`, `state_filter`, `offset`, `max_list_entries`.
    - `GetLagInput`: `cluster`, `group_id`, `topic_filter`, `only_lagging`.
    - Update descriptions of `kafka_list_consumer_groups` and `kafka_get_consumer_lag` so they state the data flow, the 1 MB complete-result cap, and the filtering/pagination parameters (and clarify that `kafka_list_consumer_groups` has no 500-entry ceiling).
  - `list_consumer_groups.rs`:
    - `ConsumerGroupInfo`: make `members_count: Option<i32>` and `topics_count: Option<i32>` (`skip_serializing_if = "Option::is_none"`) because lightweight `ListConsumerGroups` does not fetch member counts — avoiding unknown-as-zero falsification and avoiding describing hundreds/thousands of groups just to list them.
    - Add `offset: usize` (only or always serialized; `skip_serializing_if = "is_zero"` or always present — always including `offset` when paging or keeping output crisp: include `returned` or rely on `groups.len()`, plus `total` = total matching groups after filters).
    - Enforce `max_result_bytes` (1 MB) on the **complete** `ListConsumerGroupsOutput` JSON (reserve envelope overhead, e.g., measure serialized envelope + `fit_entries_to_budget` so total serialized response bytes `<= ctx.limits.max_result_bytes`). When budget-truncated, set `meta.stop_reason = Some(StopReason::ResultBudget)` and append a descriptive note naming the kept count and total.
    - Forward `ctx.cancel` to `fetch_consumer_groups_cancellable`.
  - `get_consumer_lag.rs`:
    - Add `total_partitions: usize` (partitions matching `topic_filter` before `only_lagging` and budget truncation).
    - Apply `filter_partition_lags` from `kafkalyzer-core`.
    - Enforce `max_result_bytes` (1 MB) on the complete `GetConsumerLagOutput` JSON using `fit_entries_to_budget` with envelope overhead; when budget-truncated, set `meta.stop_reason = Some(StopReason::ResultBudget)` and append a note.
    - Forward `ctx.cancel` to `fetch_consumer_group_lag_cancellable`.
- **Dart / Flutter (`lib/src/services/kafka_metadata_service.dart`, `lib/src/features/consumer/presentation/consumer_lag_view.dart`):**
  - Add `Stream<List<ConsumerGroupLag>> streamConsumerGroupLags({required ClusterProfile profile, required List<String> groupIds, required int maxConcurrency, int? chunkSize})` to `KafkaMetadataService`.
  - In `ConsumerLagView`:
    - Maintain `StreamSubscription<List<ConsumerGroupLag>>? _lagStreamSub` and `Map<String, int> _groupIndexById` for O(1) updates.
    - Cancel `_lagStreamSub` on cluster switch, `dispose()`, or before starting a new cycle.
    - Keep `_isCycleRunning = true` throughout both `fetchConsumerGroups` AND the entire `streamConsumerGroupLags` stream lifetime; set `_isCycleRunning = false` only in stream `onDone` / `onError` (guarded by `generation == _fetchGeneration`) or when `filteredGroups` is empty.
    - Update the manual refresh button disabled/loading state to check `_isCycleRunning` (not just `_isLoading`), so clicking refresh while chunks are streaming indicates refresh-in-progress and never starts a parallel cycle (matching `consumer-lag-monitoring`).
    - When the user changes search text or status filter while a cycle is idle and some newly visible groups are still unloaded, trigger a targeted stream for only the unloaded visible groups.
    - Keep single-group retry (`_retryGroup`) using `fetchConsumerGroupLag` (fast single-group targeted query) and keep all existing `ConsumerLagView` KPI cards, sparklines, estimates, and `material_ui` components unchanged.
    - Because `fetchConsumerGroups` now returns lightweight listings (`membersCount = 0`, `topicsCount = 0` until the group's batch arrives), display `-` in the Members and Topics columns for groups that are not yet in `_loadedGroupIds` and have `0` (or keep numeric display once loaded), avoiding misleading zeros while loading.

### 2. Alternatives Considered

- **Global cross-request cache of watermarks/groups in Rust:** Rejected. Lag data is operational and real-time; stale cross-refresh caches would distort delta/rate estimates and hide stalled consumers. Scoping caches strictly to one refresh cycle / batch eliminates redundant broker RPCs without staleness.
- **Keep chunk-per-FFI-call in Dart and add a stateful Rust client pool:** Rejected. Long-lived cached `AdminClient`s complicate credential rotation, TLS config reloads, and profile deletion/unsharing (especially in MCP where shared profiles are re-read per call). A single-cycle `StreamSink` naturally bounds the client's lifetime to one refresh cycle and gives clean cancellation via sink closure.
- **Use `rd_kafka_DescribeConsumerGroups` exclusively without fallback:** Rejected as a blind assumption because librdkafka 2.3.0's `DescribeConsumerGroupsResponse_parse` discards `MemberMetadata` (subscriptions) and fails the entire response on undecodable `MemberAssignment`. Spike Task 1.1 will benchmark and verify targeted `fetch_group_list(Some(&group_id))` vs `DescribeConsumerGroups` against the real compose broker before locking in the internal helper.
- **Lift the 500 ceiling for all MCP list tools (`topics`, `schemas`, `groups`):** Rejected per user direction; `kafka_list_topics` and `kafka_list_schemas` keep their 500-entry ceiling while `kafka_list_consumer_groups` lifts it and is protected by the 1 MB `max_result_bytes` budget.

### 3. Failure & Edge Cases

- **Missing ACLs (`GroupAuthorizationFailed`, `TopicAuthorizationFailed`, `ClusterAuthorizationFailed`):**
  - `rd_kafka_ListConsumerGroups` returns per-broker errors in `rd_kafka_ListConsumerGroups_result_errors`: if valid groups are empty and errors exist (or any fatal cluster error occurs), return `Err(...)` instead of an empty list.
  - Per-group describe/offset failures set `lag_error: Some(reason)` on that group without failing other groups in the batch or stream.
  - Per-partition `rd_kafka_ListOffsets` errors map to `PartitionLagStatus::Unknown` with the broker error string (and mark `total_incomplete = true`).
- **Unreachable broker / timeouts:**
  - `rd_kafka_queue_poll` polls in short slices (100 ms) up to the operation deadline so cancellation is observed within ~100 ms and timeouts never hang indefinitely.
- **Compacted or transactional topics with offset gaps:**
  - `RD_KAFKA_OFFSET_SPEC_LATEST` returns the partition log-end offset (equivalent to `high` watermark), preserving existing lag calculation semantics (`max(high - committed, 0)`). No message count is inferred from offset arithmetic.
- **Empty cluster / empty group / group with no committed offsets:**
  - 0 groups returns an empty list with `total: 0` (no `ListOffsets` call made).
  - Group with `state == "Empty"` and committed offsets still resolves topics and partitions from `list_consumer_group_offsets` (no members required).
  - Group with 0 committed offsets and 0 subscriptions reports `NoCommittedOffsets` (never lag 0).
- **Non-existent group in `kafka_get_consumer_lag`:**
  - Targeted lookup detects missing group (`GroupIdNotFound` or empty/absent group info + no committed offsets) and returns an explicit error naming the group (matching `mcp-server` → *Unknown group or topic*).
- **Very large clusters (2,000+ groups or 5,000+ partitions):**
  - `ListOffsets` is chunked (e.g., 500 partitions per admin request) so broker request frames stay bounded.
  - MCP serializes within `max_result_bytes` (1 MB) using `fit_entries_to_budget` with envelope headroom; if truncated, `stop_reason = result_budget` and `total` / `total_partitions` stay accurate.
  - In `ConsumerLagView`, `StreamSink` emits bounded batches (20 groups) and Dart updates via O(1) index map without blocking the UI thread.
- **Module boundaries & static gates:**
  - No new cross-feature imports; `KafkaMetadataService` stays in `lib/src/services/` and imports only generated `lib/src/rust/` types (zero feature imports).
  - `ConsumerLagView` preserves constructor-parameter defaults for session-wide state and uses only `package:material_ui/material_ui.dart`.
  - No new crates or Dart packages; `rdkafka-sys = 4.7.0` builds on Linux, macOS, and Windows already.

## Risks / Trade-offs

- **Risk: `ListConsumerGroups` does not return `members_count` / `topics_count`:**
  - *Mitigation:* In MCP `kafka_list_consumer_groups`, omit unknown `members_count`/`topics_count` (`None`, `skip_serializing_if`) instead of inventing `0` — this matches the spec ("SHALL return groups with their state") and makes listing 10–50× faster. In Desktop GUI, show `-` for unloaded groups until their streaming lag batch arrives moments later.
- **Risk: `ListConsumerGroups` partial broker errors on degraded clusters:**
  - *Mitigation:* Inspect `rd_kafka_ListConsumerGroups_result_errors`; if any broker fails, fail explicitly with the error message rather than returning a silently incomplete list (or log/surface partial failure clearly per spike verification).
- **Risk: `ConsumerLagView` existing tests mock `fetchConsumerGroupLags` instead of `streamConsumerGroupLags`:**
  - *Mitigation:* Implement `streamConsumerGroupLags` cleanly in `FakeKafkaMetadataService` in `consumer_lag_view_test.dart` (delegating to the fake's chunk logic or emitting batches) and add dedicated widget tests verifying that auto-refresh and manual refresh do NOT overlap while a lag stream is still in progress and that switching clusters cancels the active stream.
- **Risk: `rd_kafka_ListOffsets` / `rd_kafka_ListConsumerGroups` subtle FFI memory ownership bugs:**
  - *Mitigation:* Wrap every raw pointer (`rd_kafka_queue_t`, `rd_kafka_AdminOptions_t`, `rd_kafka_event_t`, `rd_kafka_topic_partition_list_t`) in RAII `Drop` guards (following the existing pattern in `kafka_metadata.rs`) and verify against the live compose broker in Spike Task 1.1 and `scripts/kafka_integration_tests.sh`.
