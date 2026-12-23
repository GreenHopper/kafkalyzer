# Tasks

## 1. Spike: Verify librdkafka 2.3.0 Admin APIs

- [x] 1.1 Write and run an `#[ignore]`d spike test in `rust/kafkalyzer-kafka/src/kafka_metadata.rs` (executed via `scripts/kafka_integration_tests.sh`) verifying on the compose broker:
  - `rd_kafka_ListConsumerGroups` returns group IDs and states without describing members and surfaces broker errors cleanly.
  - `rd_kafka_ListOffsets` with `RD_KAFKA_OFFSET_SPEC_LATEST` returns log-end offsets for a batch of topic-partitions and preserves per-partition error codes for unknown/unreadable partitions.
  - Targeted `admin.inner().fetch_group_list(Some(&group_id), timeout)` queries only the requested group's coordinator, preserves `MemberMetadata` (subscriptions) and `MemberAssignment`, and runs safely with bounded concurrency on a shared `AdminClient` (comparing latency and missing-group error semantics against `rd_kafka_DescribeConsumerGroups`).
  - Confirm whether `fetch_metadata(Some("__consumer_offsets"))` is still needed before `ListConsumerGroups` / `ListConsumerGroupOffsets` on a freshly created `AdminClient`.

## 2. Core Pure Logic (`kafkalyzer-core`)

- [x] 2.1 Add pure consumer-group list query helpers (`ConsumerGroupQuery`, `filter_and_page_groups`) to `rust/kafkalyzer-core/src/consumer_lag.rs` supporting case-insensitive substring `name_filter`, case-insensitive exact `state_filter`, deterministic sorting by `group_id`, `offset`, and optional `limit`.
- [x] 2.2 Add pure partition-lag narrowing helpers (`PartitionLagFilter`, `filter_partition_lags`) to `rust/kafkalyzer-core/src/consumer_lag.rs` supporting case-insensitive `topic_filter` and `only_lagging` (keeping `Known` with `lag > 0` and all `Unknown` partitions while computing `total_matching_partitions`, `total_lag`, and `total_incomplete` across the topic-filtered scope).
- [x] 2.3 Add pure `(topic, partition)` watermark-batch deduplication and chunking helpers (`LIST_OFFSETS_CHUNK_SIZE = 500`) to `rust/kafkalyzer-core/src/consumer_lag.rs`.
- [x] 2.4 Write unit tests in `rust/kafkalyzer-core` covering sorting, filtering, offset/limit edge cases, `only_lagging` with `Unknown`/`NoCommit`/zero-lag partitions, and watermark batch chunking; run `cargo test -p kafkalyzer-core`.

## 3. Kafka Backend Optimization (`kafkalyzer-kafka`)

- [x] 3.1 Implement RAII-guarded read-only FFI wrappers in `rust/kafkalyzer-kafka/src/kafka_metadata.rs` for `rd_kafka_ListConsumerGroups` and batched `rd_kafka_ListOffsets` (`RD_KAFKA_OFFSET_SPEC_LATEST`), using short `rd_kafka_queue_poll` slices (100 ms) that check a cooperative `cancel: &AtomicBool`.
- [x] 3.2 Update `fetch_consumer_groups` and add `fetch_consumer_groups_cancellable(profile, cancel)` to use a single `AdminClient` + `rd_kafka_ListConsumerGroups` (no cluster-wide `rd_kafka_list_groups(NULL)` describe and no duplicate `BaseConsumer`), failing explicitly on broker/ACL errors instead of returning an empty list.
- [x] 3.3 Refactor `fetch_consumer_lags_for_targets` to use a single `AdminClient` (removing the duplicate `BaseConsumer`), fetch cluster topic metadata once into `topic_meta_cache` (with per-topic fallback only for missing/unreadable topics), query only the requested `target_group_ids` (never calling `fetch_group_list(None)` when targets are specified), pipeline `rd_kafka_ListConsumerGroupOffsets` with bounded concurrency on the shared `AdminClient`, and batch all uncached log-end watermark lookups through `rd_kafka_ListOffsets` in chunks of 500 partitions.
- [x] 3.4 Add `fetch_consumer_group_lag_cancellable` and `stream_consumer_group_lags(profile, group_ids, max_concurrency, chunk_size, cancel, on_batch)` sharing one `AdminClient`, `topic_meta_cache`, and `watermark_cache` across all batches of a refresh cycle and exiting immediately on `cancel` or closed-sink callback error. Ensure missing groups in single-group lookups return an explicit group-not-found error.
- [x] 3.5 Add unit tests and broker integration tests (`#[ignore = "broker test: run scripts/kafka_integration_tests.sh"]`) in `rust/kafkalyzer-kafka` covering `ListConsumerGroups`, batched `ListOffsets`, targeted lag lookup (including stopped/empty groups, no-commit partitions, missing groups), and streaming batch emission with early cancellation; run `cargo test -p kafkalyzer-kafka`.

## 4. MCP Server Limits, Filters & Cancellation (`kafkalyzer-mcp`)

- [x] 4.1 Update `rust/kafkalyzer-mcp/src/limits.rs` and `rust/kafkalyzer-mcp/src/shape.rs` so `kafka_list_consumer_groups` resolves `max_list_entries` without the 500-entry ceiling (`None` = bounded only by `max_result_bytes` = 1 MB; `Some(n)` = honored without clamping to 500), while `kafka_list_topics` and `kafka_list_schemas` keep `CEILING_MAX_LIST_ENTRIES = 500`. Update `LimitsReport.max_list_entries` to `Option<usize>` (`skip_serializing_if = "Option::is_none"`).
- [x] 4.2 Update `rust/kafkalyzer-mcp/src/server/catalog.rs` and `rust/kafkalyzer-mcp/src/server/handler.rs`:
  - Add `name_filter`, `state_filter`, `offset`, and `max_list_entries` to `ListGroupsInput`.
  - Add `topic_filter` and `only_lagging` to `GetLagInput`.
  - Update tool descriptions for `kafka_list_consumer_groups` and `kafka_get_consumer_lag` to document data flow, parameters, and the 1 MB complete-result cap.
  - Wire new inputs and `ctx.cancel` in `dispatch_tool`.
- [x] 4.3 Update `rust/kafkalyzer-mcp/src/tools/list_consumer_groups.rs`:
  - Switch to `fetch_consumer_groups_cancellable(profile, &ctx.cancel)`.
  - Make `ConsumerGroupInfo.members_count` and `topics_count` `Option<i32>` (`skip_serializing_if = "Option::is_none"`) so unknown values from lightweight listing are omitted rather than reported as `0`.
  - Apply `kafkalyzer_core::consumer_lag::filter_and_page_groups` and enforce `ctx.limits.max_result_bytes` (1 MB) on the complete serialized output (setting `StopReason::ResultBudget` + note on budget truncation, or `StopReason::MessageLimit` + note on explicit `max_list_entries` truncation).
- [x] 4.4 Update `rust/kafkalyzer-mcp/src/tools/get_consumer_lag.rs`:
  - Switch to `fetch_consumer_group_lag_cancellable(profile, group_id, &ctx.cancel)` and fail with a clear error when the group does not exist (`lag_error` / not found).
  - Apply `kafkalyzer_core::consumer_lag::filter_partition_lags`, include `total_partitions`, and enforce `ctx.limits.max_result_bytes` (1 MB) on the complete serialized output (setting `StopReason::ResultBudget` + note when truncated).
- [x] 4.5 Add comprehensive unit tests in `rust/kafkalyzer-mcp` (listing >500 groups without truncation, `name_filter`/`state_filter`/`offset`/`max_list_entries`, 1 MB result-budget truncation on both tools, `topic_filter` + `only_lagging` preserving `Unknown` partitions and accurate `total_lag`/`total_incomplete`, catalogue schema & description checks, cancellation) and update `rust/kafkalyzer-mcp/src/tools/broker_e2e.rs`; run `cargo test -p kafkalyzer-mcp`.

## 5. Flutter-Rust Bridge & Code Generation

- [x] 5.1 Add `ConsumerGroupLagStreamRequest` (with `into_domain()`) and additive `stream_consumer_group_lags(request: ConsumerGroupLagStreamRequest, sink: StreamSink<Vec<ConsumerGroupLag>>) -> Result<()>` to `rust/src/api/kafka_metadata.rs`, keeping all existing bridge functions and DTOs unchanged.
- [x] 5.2 Run `cargo test --workspace` in `rust/`, then regenerate bridge bindings with `flutter_rust_bridge_codegen generate` and checked-in mocks with `dart run build_runner build`.

## 6. Desktop UI Integration (`ConsumerLagView` & `KafkaMetadataService`)

- [x] 6.1 Add `streamConsumerGroupLags(...)` to `lib/src/services/kafka_metadata_service.dart` wrapping the generated bridge stream while preserving existing methods.
- [x] 6.2 Update `lib/src/features/consumer/presentation/consumer_lag_view.dart`:
  - Replace per-chunk FFI queue execution with a single `streamConsumerGroupLags` subscription per refresh cycle (`_lagStreamSub`), passing `_maxConcurrentLagQueries` and cancelling the subscription on cluster switch, `dispose()`, or reset.
  - Fix `_isCycleRunning` so it remains `true` until the lag stream completes, errors, or is cancelled, and disable the manual refresh button while `_isCycleRunning` is `true` (showing the existing `lagRefreshInProgress` tooltip/indicator).
  - Maintain a `Map<String, int> _groupIndexById` for O(1) row updates as batches arrive, and show `-` in the Members/Topics columns for groups not yet loaded (with zero counts) instead of displaying misleading `0`s while streaming.
  - Ensure any new user-facing string (if introduced) is added to both `lib/l10n/app_en.arb` and `lib/l10n/app_de.arb`.
- [x] 6.3 Update `FakeKafkaMetadataService` and add widget tests in `test/src/features/consumer/presentation/consumer_lag_view_test.dart` covering: auto-refresh and manual refresh not starting an overlapping cycle while the lag stream is running, stream cancellation on cluster switch/dispose, and progressive batch updates with O(1) lookup; run `flutter test test/src/features/consumer/`.

## 7. Documentation & Full Verification

- [x] 7.1 Update MCP tool limits and parameter notes in `README.md` to reflect the lifted 500-entry ceiling for `kafka_list_consumer_groups`, the 1 MB complete-result cap, and the new filtering/pagination parameters on `kafka_list_consumer_groups` and `kafka_get_consumer_lag`.
- [x] 7.2 Run the full verification sequence:
  - `cargo fmt --all` (in `rust/`)
  - `cargo clippy --workspace --all-targets` (in `rust/`)
  - `cargo test --workspace` (in `rust/`)
  - `dart format --output=none --set-exit-if-changed lib test`
  - `flutter analyze`
  - `flutter test`
  - `scripts/check_read_only.sh`
  - `scripts/quality_gates.sh`
  - `bash scripts/kafka_integration_tests.sh` (with Docker)
