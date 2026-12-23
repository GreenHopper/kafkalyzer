# Proposal

## Why

In Topic Analysis, array fields that carry multiple scalar values (for example `invalidityCodes`, `milestonesDetails.invalidityCodes`, or `goodsDetails.invalidityCodes` containing strings such as `["MISSING_ADDRESS_GPS_COORDINATE", "MISSING_LOADING_DATE"]`) are tracked for field presence, but the Field Value Explorer records no Top 10 values for them and displays "No scalar values recorded for this field". Users investigating error codes, tags, or multi-value classifications cannot see which individual array values occur most often or filter and re-scan the topic for a specific array element.

## What Changes

- **Array scalar element Top 10 tracking in topic content analysis**:
  - When a structured JSON or decoded Avro field holds an array, extract its direct scalar elements (`string`, `number`, `boolean`, `null`) and tally them into that field's `top_values` statistics.
  - Count each distinct scalar element value at most once per message (deduplicated within a single message's array), so counts represent how many messages carry that element and percentages represent the share of messages carrying the field (always 0–100%, though the sum across values may exceed 100% when messages carry multiple values).
  - Ignore empty arrays (`[]`) for value counting (they still count toward field presence, and do not appear as a `[]` entry in the Top 10).
  - Ignore non-scalar array elements (objects and nested arrays) for value counting and continue not descending into arrays to emit separate element field paths.
  - Apply the existing per-field value tracking cap (`MAX_VALUES_PER_FIELD`), Top 10 listing cap (`MAX_LISTED_VALUES`), and string display truncation (`MAX_VALUE_CHARS`) consistently to scalar elements extracted from arrays.
- **Array element matching in topic analysis value filter**:
  - Extend exact value filter evaluation so that when a field path resolves to an array, the message matches if at least one direct scalar element of the array (rendered untruncated and case-sensitively, with JSON `null` rendered as `"null"`) equals the filter value.
  - Count a matching message once even if the same value appears multiple times in that message's array.
  - Ensure that "Re-scan with this filter" from the Field Value Explorer drill-down dialog works seamlessly on non-truncated array element values.
- **Read-only impact**: No new Kafka or Schema Registry calls. All changes operate purely on already-consumed, decoded message payloads during in-memory analysis.
- **Prerequisites**: None.
- **Non-goals**:
  - Descending into arrays of objects or nested arrays to emit per-element or wildcard field paths (such as `milestones[0].status` or `milestones[].status`).
  - Adding wildcard syntax (`[*]`) or altering canonical path resolution in `json-path-resolution` (`resolve` / `resolve_batch` for message table columns, script extraction, or broker-side message search).
  - Counting duplicate occurrences of the same element multiple times within a single message's array, or reporting percentages over total element occurrences instead of messages carrying the field.
  - Listing empty arrays (`[]`) as an entry in Top 10 values.
  - Changing the bridge DTO schema or bumping the analysis report export/import file format version (existing `FieldOccurrence` and `FieldValueOccurrence` structures already represent per-message counts and percentages without schema changes).

## Capabilities

### New Capabilities
- None.

### Modified Capabilities
- `topic-content-analysis`: Extend `Value Structure and Field Frequency Analysis` to extract and rank Top 10 direct scalar elements from array fields (deduplicated per message, empty arrays excluded from Top 10 values, non-scalar elements ignored without descending into separate field paths).
- `topic-analysis-value-filter`: Extend `Exact Value Matching` so a value filter matches when the resolved field is an array containing a direct scalar element equal to the exact filter value, enabling both manual value filtering and "Re-scan with this filter" on array element values.

## Impact

- **Rust (`kafkalyzer-core`)**: Add pure, unit-testable statistics value matching (and scalar extraction/formatting helpers) in `rust/kafkalyzer-core/src/json_path.rs` alongside `render_for_statistics`.
- **Rust (`kafkalyzer-kafka`)**: Update `record_object_fields` and value-filter evaluation in `rust/kafkalyzer-kafka/src/kafka_analyzer.rs` to record deduplicated per-message scalar elements from arrays and evaluate value filters against arrays.
- **Rust (`kafkalyzer-mcp`)**: `kafka_analyze_topic` automatically returns Top 10 scalar elements for array fields via `collect_topic_analysis`, with existing text-cap handling intact.
- **Flutter UI & Report Export/Import**: No bridge DTO (`rust/src/api/`) or report file format version changes required; `FieldValueExplorer`, `FieldValueDrillDownDialog`, `ValueFilterControl`, report export/import, and report comparison work with the populated `top_values` and `ValueFilterResult`. Add widget test coverage verifying array multi-value display and drill-down/re-scan behavior.
