# Design

## Context

`AnalyzerAccumulator` in `rust/kafkalyzer-kafka/src/kafka_analyzer.rs` walks each decoded JSON or Avro object payload up to `MAX_FIELD_DEPTH` (5) in `record_object_fields`. It records field presence in `field_counts` for every key—including keys whose values are arrays—but only records `field_value_counts` when the field value is a direct JSON scalar (`String`, `Number`, `Bool`, `Null`). Similarly, `record_message_with_filter_and_local` resolves a `FieldValueFilter` via `FieldPath::lookup` and calls `kafkalyzer_core::json_path::render_for_statistics`, which returns `None` for `Value::Array`. As a result, array fields like `milestonesDetails.invalidityCodes` appear in the Field Value Explorer with an empty `top_values` list ("No scalar values recorded for this field") and can never match a topic-analysis value filter.

Existing limits (`MAX_TRACKED_FIELDS = 500`, `MAX_REPORTED_FIELDS = 100`, `MAX_VALUES_PER_FIELD = 200`, `MAX_LISTED_VALUES = 10`, `MAX_VALUE_CHARS = 80`) live in `kafkalyzer-core::analysis_limits`. Both the desktop UI (`FieldValueExplorer`, `FieldValueDrillDownDialog`, `ValueFilterControl`) and the MCP server (`kafka_analyze_topic`) consume `TopicAnalysisReport` produced by `AnalyzerAccumulator::to_report`.

## Goals / Non-Goals

**Goals:**
- Populate Top 10 `FieldValueOccurrence` entries for array fields (top-level and nested inside objects/maps up to `MAX_FIELD_DEPTH`) from their direct scalar elements (`string`, `number`, `boolean`, `null`).
- Count each distinct scalar value at most once per message so counts, field-share percentages, all-message percentages, and value-filter re-scan counts remain mathematically consistent and bounded within `[0%, 100%]`.
- Support exact value filter matching (and drill-down "Re-scan with this filter") when the target field path resolves to an array containing a matching direct scalar element.
- Preserve bounded memory and hot-loop performance on multi-million-message scans with zero bridge DTO or report file format breaking changes.

**Non-Goals:**
- Descending into arrays of objects or nested arrays to emit per-element or wildcard field paths.
- Adding wildcard path syntax (`[*]`) or modifying `json_path::resolve` / `resolve_batch` semantics for table columns, scripts, or broker-side message search.
- Counting duplicate scalar elements multiple times within a single message or listing empty arrays `[]` as Top 10 entries.
- Modifying existing Flutter/Dart UI widgets or adding new bridge DTO fields unless necessary (existing UI already handles per-message counts and percentages cleanly).
- Adding new Rust crates or Dart packages.

## Decisions

### 1. Layer Assignment

- **`kafkalyzer-core` (`rust/kafkalyzer-core/src/json_path.rs`)**:
  - Add pure, broker-free helpers alongside `render_for_statistics`:
    - `format_scalar_for_statistics(value: &Value, max_chars: usize) -> Option<(String, bool)>`: converts a direct scalar `Value` (`String`, `Number`, `Bool`, `Null`) into its display string for statistics, truncating strings longer than `max_chars` characters at a character boundary with a `"..."` suffix and returning `truncated = true`. Returns `None` for `Value::Array` and `Value::Object`.
    - `matches_statistics_value(value: &Value, target: &str) -> bool`: evaluates whether a resolved JSON value matches `target` exactly (untruncated, case-sensitive; `Value::Null` matches `"null"`). Matches directly for scalar values, or returns `true` for `Value::Array(items)` if any direct scalar element in `items` matches `target`. Uses zero-allocation comparison for `String`, `Bool`, and `Null` variants so the hot scan loop avoids unnecessary heap allocations.
- **`kafkalyzer-kafka` (`rust/kafkalyzer-kafka/src/kafka_analyzer.rs`)**:
  - Keep `AnalyzerAccumulator` aggregation in `kafkalyzer-kafka` (where it already lives alongside the consumer worker loop) and delegate scalar formatting and filter matching to the new pure helpers in `kafkalyzer-core::json_path`.
  - Refactor field value recording into a small helper (without adding new positional arguments to `record_object_fields`) so `record_object_fields` handles both direct scalars and `Value::Array(items)`.
  - Replace `render_for_statistics(field_val)` comparison in `record_message_with_filter_and_local` with `matches_statistics_value(field_val, &filter.target_value)`.
  - In `AnalyzerAccumulator::merge`, replace hardcoded `500` / `200` checks with `MAX_TRACKED_FIELDS` / `MAX_VALUES_PER_FIELD` and propagate `field_cap_reached` when the merge encounters untracked fields beyond the cap.
- **Bridge crate (`rust/src/api/`)**: No changes required. Existing `FieldOccurrence`, `FieldValueOccurrence`, `FieldValueFilter`, and `ValueFilterResult` DTOs remain completely unchanged and backwards-compatible.
- **`kafkalyzer-mcp`**: No code changes required beyond optional verification; `kafka_analyze_topic` consumes `TopicAnalysisReport` from `collect_topic_analysis` and applies its existing `cap_text` size limits to `top_values`.
- **Flutter/Dart (`lib/` and `test/`)**:
  - No production Dart UI edits are needed: `FieldValueExplorer` renders each value bar using `(v.percentage / 100.0).clamp(0.0, 1.0)` (independent per-value bars, not stacked), `FieldValueDrillDownDialog` displays per-message count, share of field occurrences, share of all messages, and passes `FieldValueFilter(fieldPath, occurrence.value)` to `onRescanWithFilter`, and `TopicAnalysisReportFile` (v1–v4) serializes/deserializes `FieldOccurrence` unchanged.
  - Add widget tests in `test/src/features/topic/presentation/widgets/analysis/field_value_explorer_test.dart` covering multi-value array fields (where individual value percentages each stay in `0–100%` while their sum exceeds `100%`) and verifying drill-down + re-scan callback behavior.
  - Module boundaries remain untouched; no new imports across feature modules or shared modules, and all Material UI usage stays on `package:material_ui/material_ui.dart`.

### 2. Per-Message Deduplication and Bounded Memory in `record_object_fields`

When `record_object_fields` encounters `Value::Array(items)` on a tracked field path:
1. **Empty array (`items.is_empty()`)**: No-op for `field_value_counts`. Field presence in `field_counts` was already incremented.
2. **Single-element array (`items.len() == 1`)**: Fast path without allocating a deduplication set—call `format_scalar_for_statistics(&items[0], MAX_VALUE_CHARS)` and, if `Some((v_str, truncated))`, record into `field_value_counts[field_path]` under the `MAX_VALUES_PER_FIELD` cap.
3. **Multi-element array (`items.len() > 1`)**:
   - Lazily create a local `seen_in_message: HashSet<String>` (only when scalars are present).
   - For each element in `items`:
     - Skip non-scalars (`Value::Object | Value::Array`) immediately with zero allocations.
     - Call `format_scalar_for_statistics(item, MAX_VALUE_CHARS)`.
     - If `seen_in_message.contains(&v_str)`, skip (deduplicates both identical scalars and distinct >80-char strings that share the same truncated display key, guaranteeing `v_count <= field.count` and `percentage <= 100.0%`).
     - Look up `val_map = field_value_counts.entry(field_path).or_default()`:
       - If `val_map.len() < MAX_VALUES_PER_FIELD || val_map.contains_key(&v_str)`: increment `val_map[v_str]`, record `truncated` flag if true, and insert `v_str` into `seen_in_message`.
       - Else: insert `field_path` into `capped_value_fields` and **do not** insert `v_str` into `seen_in_message`.
   - Because entries are inserted into `seen_in_message` only when they exist in `val_map`, `seen_in_message.len() <= MAX_VALUES_PER_FIELD` (200) strictly holds even for huge arrays with thousands of distinct elements.
4. **Tracked-field guard**: Only record into `field_value_counts` when `field_path` is tracked in `field_counts` (either newly inserted below `MAX_TRACKED_FIELDS` or already present), preventing unbounded value map growth for dropped fields when `field_cap_reached` is true.
5. **Cross-partition merging**: Worker accumulators process disjoint partitions/messages. Summing per-message counts in `AnalyzerAccumulator::merge` preserves exact per-message counts across all partitions.

**Alternative considered — per-element occurrence counting (not deduplicated per message)**:
- Rejected because percentages against `field.count` could exceed 100% for a single value (breaking bar charts and drill-down shares), whereas percentages against total array elements would break consistency with `FieldValueDrillDownDialog` ("Share of all messages") and "Re-scan with this filter" (which counts matching messages).

**Alternative considered — adding an `is_array` flag to `FieldOccurrence` DTO**:
- Rejected because it would require changing `kafkalyzer-core`, `rust/src/api/kafka_types.rs`, regenerating `flutter_rust_bridge` bindings and mocks, and updating `TopicAnalysisReportFile` serialization/deserialization without providing required behavior—per-message counts and percentages already have uniform meaning across scalar and array fields.

### 3. Value Filter Evaluation for Arrays

In `record_message_with_filter_and_local`:
- `filter.path.lookup(json_val)` resolves the field path (including nested object/map paths and JSON Pointers).
- When `Some(field_val)` is returned:
  - `filter_acc.messages_with_field += 1` (so empty arrays and object arrays count as carrying the field, matching `field_counts`).
  - `matches_statistics_value(field_val, &filter.target_value)` returns `true` if `field_val` is a matching scalar or an array containing at least one direct scalar element equal to `filter.target_value` (exact, case-sensitive, untruncated).
  - Matching increments `filter_acc.matched_messages` by 1 and updates `matched_timeline` once per message.

**Alternative considered — extending `render_for_statistics` to return `Vec<String>`**:
- Rejected because allocating a `Vec<String>` per message for value-filter evaluation in a multi-million-message scan adds avoidable heap allocations. A dedicated `matches_statistics_value(&Value, &str) -> bool` short-circuits on the first match and allocates zero `String`s for string, boolean, and null comparisons.

### 4. Failure Modes and Edge Cases

- **Missing ACLs / unreachable broker or Schema Registry**: Unchanged; no new network or Kafka requests are introduced. Undecodable payloads continue to be classified under their content type without failing field extraction.
- **Compacted or transactional topics with offset gaps**: Unchanged; `PartitionEOF` completion semantics and tombstone handling (skipping null/empty payloads before field extraction) are untouched.
- **Empty topics**: Produces 0 messages and empty `field_frequencies`.
- **Very large topics and large arrays**:
  - `seen_in_message` is capped at `<= MAX_VALUES_PER_FIELD` (200) per field per message.
  - Existing caps (`MAX_TRACKED_FIELDS`, `MAX_VALUES_PER_FIELD`, `MAX_LISTED_VALUES`, `MAX_VALUE_CHARS`) remain enforced and disclosed in `analysis_limits` and `FieldOccurrence.values_capped`.
- **Mixed-type fields across messages** (e.g., `null`, `[]`, `["A", "B"]`, or scalar `"A"` across different schema versions): All accumulate cleanly into the same `field_counts` and `field_value_counts` entry with consistent value filter matching.
- **Multi-byte UTF-8 long strings inside arrays**: Truncated on `char` boundaries via `format_scalar_for_statistics`, avoiding panics on multi-byte characters and setting `truncated = true` so `FieldValueDrillDownDialog` disables re-scan with the existing localized notice.
- **Older exported reports (v1–v4)**: Fully compatible; no format version change is required.

## Risks / Trade-offs

- **Sum of Top 10 percentages can exceed 100% on array fields** → Expected consequence of per-message counting when a single message contains multiple distinct elements (e.g., `["CODE_A", "CODE_B"]` yields 100% for both `CODE_A` and `CODE_B`). Each bar in `FieldValueExplorer` represents an individual value's message share (`0–100%`), so visual rendering and drill-down percentages remain accurate.
- **Distinct >80-character strings with identical 77-character prefix in the same array** → Deduplicated under the same truncated display key so `v_count <= field.count` holds; exact counts remain obtainable by entering the full value in "Filter by Field Value" (which evaluates `matches_statistics_value` against untruncated values).
- **Large arrays with many non-scalar elements (e.g., thousands of objects)** → `record_object_fields` iterates `items` checking the `Value` discriminant and skips `Object`/`Array` immediately without heap allocation, keeping overhead negligible while avoiding descending into objects.
- **Capped distinct values on high-cardinality array fields** → Once `MAX_VALUES_PER_FIELD` (200) distinct values are tracked, further distinct elements mark `values_capped = true` and are not tracked; the UI displays the existing approximate badge in drill-down and users can run an exact value filter scan for any specific element.
