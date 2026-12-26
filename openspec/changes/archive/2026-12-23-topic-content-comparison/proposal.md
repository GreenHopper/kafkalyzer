# Proposal

## Why

A producer was re-implemented and now fills a new topic next to the topic of the old producer. Today kafkalyzer
cannot tell whether both topics hold the same content: the config comparison only compares settings, the report
comparison only compares statistics, and the message diff compares hand-picked messages. Users need a per-key
answer — which keys are missing, which values differ, where the structure differs — including the mixed case of an
old JSON-string topic against a new Avro topic.

This change is not listed in `design/kafkalyzer_verbesserungskonzept_und_roadmap.md` (section 5) and is not among
its deferred entries or non-goals (section 7). It respects guardrail L6 / decision E16: no new navigation
destination, the feature lives inside the Explorer's topic tab.

## What Changes

- New **Compare** mode in the topic tab header, next to Messages, Analysis and Config. The open topic is the
  reference side ("A"); the user picks the other topic ("B") from the same cluster or from another saved profile
  with the existing topic picker of the config comparison.
- A comparison scan reads both topics in parallel. Two depths, chosen in the setup:
  - **Latest value per key** (for compacted topics): only the latest record per key counts. Every key ends up in
    exactly one class: equal, only in A, only in B, structure differs, value differs.
  - **Full sequence per key** (for CDC and other non-compacted topics): additionally every key's records must be
    the same in number, content and order. Keys with an equal latest value but a different history get the class
    "sequence differs", with the reason (record count differs, same records in different order, an earlier record
    differs). When both topics have the same number of partitions, the result also states per partition whether
    the complete record sequence is the same. Records without a key are checked by count and content.
  - The depth is preselected from the cleanup policy of both topics (sequence only when neither is compacted) and
    can be changed.
- Values are compared **by content, not by bytes**: Avro, JSON Schema and Protobuf values (Schema Registry or
  offline schemas) and plain JSON strings are decoded to the same JSON model first. A JSON-string topic and an Avro
  topic with the same fields and values compare as equal. Keys are matched the same way.
- Options, all with safe defaults: ignored field paths (e.g. a `producedAt` timestamp), "treat a missing field and
  `null` as equal" (off by default), optional time window.
- Result view: verdict banner (identical / N differences), one count per class, a field-level structure summary
  (fields only in A, only in B, type differs), and per class a bounded list of sample keys with a field-level diff
  of the two latest values. A sample opens the underlying message in the Explorer.
- Results can be **exported to a file and imported again** without cluster access, with the same envelope pattern
  as the analysis report (format identifier, version, provenance).
- Progress, cancellation, large-scan confirmation and the close-tab guard behave like the topic analysis.
- Explicit caps for tracked keys, tracked structures and samples; a reached cap is shown and turns the affected
  counts into lower bounds.

Non-goals:

- No MCP tool for the comparison (possible follow-up; the computation is placed so that it could be added).
- No automatic local history of comparison results; export/import only.
- No comparison of headers or record timestamps.
- No order comparison across partitions (Kafka defines none): a key spread over several partitions is compared
  without order, and the per-partition check needs equal partition counts.
- No position of the first diverging record in a sequence; the result gives the reason and record counts and opens
  the key's records in the Messages mode.
- No option to ignore consecutive duplicate records (at-least-once retries); they count as a sequence difference.
- No matching by a payload field instead of the record key; records without a key are counted, not compared.
- No resume of a cancelled comparison (roadmap non-goal for scans).

Prerequisite changes: none.

Read-only impact: no new kind of Kafka or Schema Registry call. The scan uses the calls the topic analysis already
uses — describe topic config, watermark and offsets-for-times queries, manual `assign()` with
`enable.auto.commit=false`, Schema Registry GET — now for two topics and, when B is on another profile, on a second
connection. Loading sample records adds bounded reads by partition and offset through the same assign-only
consumer. No produce, no commit, no `subscribe()`. `scripts/check_read_only.sh` must pass unchanged.

## Capabilities

### New Capabilities

- `topic-content-comparison`: comparing two topics per key by decoded content, by latest value or by full record
  sequence — side selection, depth, options, classification, structure summary, samples, caps, progress and cancellation, result view.
- `topic-comparison-export-import`: saving a comparison result to a versioned portable file and loading it again
  without cluster access.

### Modified Capabilities

- `topic-search-tabs`: the requirement "Independent Tab Closure and Resource Cleanup" additionally covers a running
  comparison scan (confirmation before closing, resources released on close).

## Impact

- `rust/kafkalyzer-core`: new module `topic_compare` (canonical content fingerprint, structure fingerprint, per-key
  state, classification, result types). Pure, no I/O.
- `rust/kafkalyzer-kafka`: new module `topic_compare` (two-sided scan, sample loading). The partition scan loop of
  `kafka_analyzer.rs` is extracted into a shared driver so both scans use the same completion and idle rules;
  `kafka_consumer.rs` gets a decode path that returns the JSON value without rendering pretty text.
- `rust/src/api`: new bridge file `topic_compare.rs` with DTOs and one streaming function; regenerated bindings in
  `lib/src/rust/` and `rust/src/frb_generated.rs`, regenerated bridge mocks.
- `lib/src/features/topic`: new controller, report file, widgets under `presentation/widgets/comparison/`;
  `topic_detail_header.dart`, `topic_detail_view.dart`, `topic_view_controllers.dart`,
  `topic_analysis_export_service.dart` and the config compare dialog are extended.
- `lib/src/features/explorer/presentation/explorer_view.dart`: tab progress and running state include the
  comparison.
- `lib/l10n/app_en.arb`, `lib/l10n/app_de.arb`: new keys.
- `scripts/kafka_integration_tests.sh`: two more JSON-string fixture topics for the broker test (the compose
  broker used by the script runs without Schema Registry; the Avro and mixed cases are covered by core unit tests).
- No new dependency in Dart or Rust.
