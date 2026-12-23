# Tasks

## 1. Core Statistics Formatting and Matching (`kafkalyzer-core`)

- [x] 1.1 Add `format_scalar_for_statistics(value: &Value, max_chars: usize) -> Option<(String, bool)>` and `matches_statistics_value(value: &Value, target: &str) -> bool` to `rust/kafkalyzer-core/src/json_path.rs` alongside `render_for_statistics` (supporting direct scalars and direct scalar elements of `Value::Array`, case-sensitive untruncated matching, `"null"` for JSON `null`, and character-boundary truncation for long/multi-byte strings)
- [x] 1.2 Add unit tests in `rust/kafkalyzer-core/src/json_path.rs` covering `format_scalar_for_statistics` (strings, numbers, booleans, null, arrays/objects returning `None`, multi-byte UTF-8 >80-char truncation) and `matches_statistics_value` (scalars, arrays containing matching/non-matching/duplicate/null elements, case sensitivity, empty arrays, and arrays of objects or nested arrays)
- [x] 1.3 Run `cargo test -p kafkalyzer-core` to verify compilation and unit tests

## 2. Topic Analyzer Array Value Tracking and Value Filter (`kafkalyzer-kafka`)

- [x] 2.1 Update `record_object_fields` in `rust/kafkalyzer-kafka/src/kafka_analyzer.rs` to extract direct scalar elements from `Value::Array` fields (top-level and nested inside objects/maps up to `MAX_FIELD_DEPTH`) using `format_scalar_for_statistics`, deduplicating per message with fast paths for empty and 1-element arrays, bounding per-message deduplication memory to `MAX_VALUES_PER_FIELD`, skipping non-scalar elements without descending, and guarding value recording to tracked fields
- [x] 2.2 Update value filter evaluation in `AnalyzerAccumulator::record_message_with_filter_and_local` (`rust/kafkalyzer-kafka/src/kafka_analyzer.rs`) to use `matches_statistics_value(field_val, &filter.target_value)` so array fields match when any direct scalar element equals the filter value, while counting empty or non-scalar-only arrays in `messages_with_field` without matching
- [x] 2.3 Update `AnalyzerAccumulator::merge` in `rust/kafkalyzer-kafka/src/kafka_analyzer.rs` to use `MAX_TRACKED_FIELDS` and `MAX_VALUES_PER_FIELD` constants and propagate `field_cap_reached` when merging beyond the cap
- [x] 2.4 Add unit tests in `rust/kafkalyzer-kafka/src/kafka_analyzer.rs` covering: top-level and nested array fields (e.g. `milestonesDetails.invalidityCodes`) Top 10 counts and percentages, per-message duplicate element deduplication, empty arrays excluded from Top 10 while counted in field presence, mixed scalar/object/nested-array elements (confirming arrays are not descended into separate field paths), >80-char multi-byte string truncation inside arrays (including two long strings sharing a truncated prefix), `values_capped` on high-cardinality array fields, cross-accumulator `merge`, and value filter matching + timeline recording on array fields (match, duplicate elements counted once, case mismatch, `null` element, empty array, object array)
- [x] 2.5 Run `cargo test -p kafkalyzer-kafka` and `cargo test -p kafkalyzer-mcp` to verify Rust workspace tests

## 3. Flutter Widget Verification (`test/`)

- [x] 3.1 Add widget tests in `test/src/features/topic/presentation/widgets/analysis/field_value_explorer_test.dart` verifying that `FieldValueExplorer` and `FieldValueDrillDownDialog` render multi-value array fields cleanly (including Top 10 values whose percentages individually stay within 0–100% while summing above 100%) and emit the expected `FieldValueFilter` when "Re-scan with this filter" is triggered on an array element value
- [x] 3.2 Run `flutter test test/src/features/topic/presentation/widgets/analysis/field_value_explorer_test.dart` to verify the widget tests pass

## 4. Full Verification and Quality Gates

- [x] 4.1 Run Rust checks in `rust/`: `cargo fmt --all`, `cargo clippy --workspace --all-targets`, and `cargo test --workspace` (no bridge DTOs in `rust/src/api/` or `.arb` keys are changed by this change, so bridge codegen and localization regeneration are not required)
- [x] 4.2 Run Dart/Flutter checks: `dart format --output=none --set-exit-if-changed lib test`, `flutter analyze`, and `flutter test`
- [x] 4.3 Run CI gates: `scripts/check_read_only.sh`, `scripts/quality_gates.sh`, and `bash scripts/kafka_integration_tests.sh` (when Docker is available)
