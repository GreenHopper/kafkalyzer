# Design

## Context

See `proposal.md` for motivation. What the code offers today and what constrains the approach:

- `kafkalyzer_kafka::kafka_analyzer::analyze_topic_content` (about 600 lines) contains the only full-topic scan:
  scan plan from an `AnalysisScope`, `assign()`, one partition queue per partition, up to 64 workers,
  `PartitionEOF` as end signal, watermark re-check after 5 s idle, 250 ms progress tick. The loop is welded to
  `AnalyzerAccumulator`.
- `kafka_consumer::decode_side` turns a record side into `serde_json::Value` for Avro, JSON Schema, Protobuf
  (registry or offline schema) and falls back to parsing raw bytes as JSON. Avro unions are unwrapped, so an Avro
  record and the equivalent JSON text yield the same value. It also pretty-prints the value to text for every
  record, which the comparison does not need.
- `kafkalyzer_core::json_diff::diff_json` produces field-level differences with an ignore list (path prefixes) and
  an entry cap; `lib/src/ui/diff/json_diff_widget.dart` renders them.
- `TopicConfigCompareDialog` already picks `(ClusterProfile, topic)` across saved profiles.
- `TopicAnalysisReportFile` + `TopicAnalysisExportService` implement the versioned envelope and the file dialogs.
- Per-tab controllers live in `TopicViewControllers` (`hasRunningOperations`, `release`); the Explorer tab shows a
  running indicator from them. The cluster "Disconnect" confirmation uses `hasRunningOperations` as well.
- `topic_analysis_view.dart` has 1,057 lines, above the 800-line guard. The guard checks touched files, so this
  design does not touch it.
- `sha2` is the only hash crate in the workspace.

## Goals / Non-Goals

**Goals:**

- One pass over each topic, both topics in parallel, memory independent of payload size.
- One definition of "same content" for every format combination, placed in `kafkalyzer-core` and unit-testable
  without a broker.
- The partition-scan rules (EOF, idle re-check, closed sink) exist once and are shared with the analysis.
- A result that is small, self-contained and renderable without a cluster.

**Non-Goals:**

- Changing the behaviour, options or report of the topic analysis.
- A generic "scan framework" beyond what the two callers need.
- Exact field-difference statistics over all keys (would need all values in memory or a second full scan).

## Decisions

### D1 — Fingerprints per key instead of values

Per key and side the scan keeps a fixed-size state, no payload:

```text
KeyState   { value_fp: u64, shape: u32 (truncated structure fingerprint), partition: i32, offset: i64, timestamp_ms: i64, flags: u8,
             count: u32, seq_fp: u64, set_fp: u64 }   // last three: sequence depth, see D10
table      : HashMap<KeyFp /* u128 */, [Option<KeyState>; 2]>
```

`flags` marks tombstone, non-JSON value and undecoded schema value. One table holds both sides, so the key
fingerprint is stored once. About 140 bytes per distinct key including map overhead; the cap of 2,000,000 keys
bounds the table at roughly 280 MB. When the cap is reached, records of unknown keys are counted as untracked per
side and updates of known keys continue.

Key fingerprints are the leading 128 bits of SHA-256 (`sha2`, already a dependency); value fingerprints are 64 bit
from a word-wise multiply hash (see the spike result in D9).
A 64-bit collision would hide one value difference with a probability of about 5·10⁻²⁰ per key; accepted and
stated in the limits documentation.

- *Alternative: keep the latest value per key.* Memory grows with payload size (1 M keys × 2 kB × 2 sides = 4 GB).
  Rejected.
- *Alternative: a faster non-cryptographic hash (xxh3).* New dependency for a cost that is small next to decoding.
  Rejected unless the spike (D9) shows hashing dominates.

### D2 — Canonical content fingerprint in `kafkalyzer-core`

New module `kafkalyzer_core::topic_compare`, pure:

- `CompareOptions { ignore_paths, null_equals_missing }`, compiled once into `CompiledCompareOptions` (ignore
  paths parsed with `json_path::FieldPath`, the single path grammar; same prefix semantics as the `json_diff`
  ignore list).
- `fingerprint_value(&serde_json::Value, &CompiledCompareOptions) -> (value_fp, shape_fp)`: one recursive walk
  that feeds two hashers. Object fields are visited in sorted key order; numbers are normalized (an integral float
  hashes like the integer); ignored subtrees are skipped. The shape hasher receives `(path, type)` for every
  non-null field, with all elements of an array under one `[]` segment and deduplicated per array. With
  `null_equals_missing` a null field does not feed the value hasher; the shape always records it as type `null`.
- `fingerprint_key(decoded_json, decoded_text, raw_bytes)`: canonical hash for objects and arrays, otherwise the
  decoded text, otherwise the bytes.
- `ShapeRegistry`: `shape_fp -> list of (path, type)`. The path list is collected by a second walk only when a
  shape fingerprint is new, so the common case costs one hash lookup per record. Capped at 1,000 shapes; beyond
  that only the fingerprint takes part in classification and the structure summary is flagged incomplete.
- Two structures are compared through the registry, not by fingerprint equality alone: `null` is compatible with
  every type, which a hash cannot express. The result is cached per pair of shapes.
- `classify(table, shapes) -> ComparisonCounts + StructureSummary + sample candidates`: one pass over the table.
  Tombstone state counts as absent. Class priority: only-in-side, then shape differs, then value differs, then
  equal. The structure summary aggregates keys per shape per side and reports paths only on one side or with
  different types. Sample candidates are the first 100 keys per class in table iteration order (deterministic for
  a given input via a fixed hasher seed).
- Result types with `serde` (`TopicComparisonReport` and parts).

Placing this in core follows the layering rule: pure computation, and the natural place for a later MCP caller.

- *Alternative: canonicalize to a JSON string and hash it.* Allocates a string per record. Rejected.
- *Alternative: compare Avro schemas instead of values for "structure".* Says nothing about a JSON-string side and
  nothing about what was actually written. Rejected; observed structure works for every format.

### D3 — Shared partition-scan driver in `kafkalyzer-kafka`

The scan loop of `analyze_topic_content` moves into a function in a new module `partition_scan`:

```text
scan_partitions(consumer, topic, ranges, cancel_flag, make_recorder, on_tick) -> Vec<R>
trait ScanRecorder: Send { fn record(&mut self, partition, offset, timestamp_ms, key, payload); }
```

It owns worker fan-out, the single- and multi-partition poll loops, `PartitionEOF`, the idle watermark re-check
and the tick; it knows nothing about analysis or comparison. `analyze_topic_content` becomes a caller whose
recorder wraps `AnalyzerAccumulator` (including the existing 250 ms shared snapshot for partial reports). The
function takes one struct for the scan inputs instead of positional arguments.

This is a behaviour-preserving refactoring of delicate code, so it is its own task group, done first and verified
by the existing analyzer unit tests and `scripts/kafka_integration_tests.sh` before any comparison code exists.

- *Alternative: copy the loop.* Two copies of the completion and idle rules that the project context calls out as
  failure-prone. Rejected.
- *Alternative: build the comparison on `consume_with_filter`.* That path materializes `KafkaMessage` objects with
  text for the UI; far slower. Rejected.

### D4 — Two-sided scan and decoding

New module `kafkalyzer_kafka::topic_compare`:

1. Validate the options and resolve a scan plan per side with the existing
   `resolve_scan_plan` from an `AnalysisScope` that carries only the optional time window. End offsets are the
   high watermarks at scan start (spec "Latest Record Per Key").
2. Run both sides at the same time on two threads, each with its own assign-only consumer (same settings as the
   analysis: `enable.partition.eof=true`, `enable.auto.commit=false`, `queued.max.messages.kbytes=16384`), its own
   Schema Registry decoders and offline schemas, and `scan_partitions`.
3. Each worker's recorder decodes key and value, computes fingerprints and updates one key table shared by both
   sides, split into 72 locked shards. Worker-local maps were planned first and rejected: with them a key could be
   tracked for one side only once the cap is reached and would be reported as missing. Shapes go through a shared `ShapeRegistry` behind a mutex that is only taken for an unseen fingerprint
   (worker-local cache of known ones). Latest-wins inside a worker is by offset per partition.
4. A key seen in several partitions resolves by record timestamp, then partition, then offset. The key cap is an
   atomic counter that never goes down, so a rejected key stays rejected on both sides.
5. `classify`, then the sample phase (D5), then the final report.

Decoding: `decode_side` is split so that the JSON value can be obtained without the pretty text
(`decode_side_json`), and the existing function calls the new one and adds the text. The comparison never builds
text in the scan loop. Schema types are cached per side, including failed lookups: the existing global cache keys by
schema id only, which is wrong for two registries, and does not remember failures.

A side that is denied reading, or shows no sign of life for 30 s, ends the comparison; the analysis keeps polling as
before. A sign of life is a record or an answer to a watermark query.

Two rules keep slow links working, for the analysis as well. Watermark queries use a client of their own: on the
consumer's connection they wait behind the running fetch, time out, and make librdkafka drop the connection together
with the data in transfer, which then starts over. And a fetch response is limited to 4 MB (measured: at 0.5 MB/s the
default of 50 MB never delivers a record, at full speed there is no difference).

A value with the registry magic byte that yields no JSON is flagged "undecoded" and fingerprinted by raw bytes
(spec "Records That Cannot Be Compared Are Reported").

Progress: a tick every 250 ms reads atomic counters only (records read per side, distinct keys, phase) and emits
`TopicComparisonProgress`; no partial report during the scan, because classification needs both sides complete.
A closed sink sets the cancel flag and ends both scans.

Cancel and errors: on cancel the workers stop, maps are merged and classified, the report is marked incomplete and
the sample phase is skipped. If a side fails (no partition readable, topic missing, connection lost) the other
side is cancelled and the final event carries the error with the side.

### D5 — Samples are loaded after the scan

Classification yields up to 100 keys per class with the record location per side. The sample phase reads these
records by partition and offset: per side one assign-only consumer, locations grouped by partition and sorted by
offset, one seek per record, a 5 s timeout per record (after three
timeouts in a row the rest stays "not loaded"). `fetch.queue.backoff.ms` is 1, because the default of one second
applies to every read with such a small prefetch queue. At most 600 records in total. A record that is gone
(offset below the low watermark or a different offset delivered) marks the sample as "record no longer
available".

For each loaded sample core builds: key text (capped at 512 characters), and either a value preview (capped at
4,000 characters) or the `diff_json` entries of both decoded values with the comparison's ignore paths and a cap
of 50 entries, values shortened by the existing diff logic. "Most frequent differing fields" is a count of entry
paths over the loaded samples, computed in core.

- *Alternative: keep candidate values during the scan.* Differences are unknown until both sides are read.
- *Alternative: load the diff on demand from the UI.* An exported file would then show no differences without
  cluster access, which the export spec requires.

### D6 — Bridge

`rust/src/api/topic_compare.rs`:

- `TopicComparisonRequest { side_a: TopicComparisonSide, side_b: TopicComparisonSide, options }` with
  `TopicComparisonSide { profile: ClusterProfile, topic, local_schemas }` and
  `TopicComparisonOptionsDto { ignore_paths, null_equals_missing, start_timestamp_ms, end_timestamp_ms }`; one
  explicit `to_domain` per struct.
- `compare_topic_contents(request, sink: StreamSink<TopicComparisonProgress>)`, built like
  `analyze_topic_content_with_options` (channel, cancel flag on closed sink, `spawn_blocking`).
- `TopicComparisonReport` and its parts as bridge-local DTOs mapped from the core types.
- `cancel_topic_comparison(comparison_id)`: the analysis stops by closing its stream, but here the result comes only
  with the last event, so the stream must stay open to deliver the incomplete report.
- `invalid_comparison_ignore_paths(paths) -> Vec<String>` and `comparison_compaction_risk(...)`, both synchronous
  and pure, so the setup uses the same rules as the report.

The size estimate before the start reuses the existing `estimate_analysis_scope` once per side. No existing
bridge function changes its signature.

### D7 — Dart structure (all inside `features/topic`)

- `presentation/controllers/topic_comparison_controller.dart`: `ChangeNotifier`, view-owned per tab like
  `TopicAnalysisController`. State: side B selection, options, `isComparing`, progress, report, source
  (live/imported), error. Stream factory and export service are constructor-injected for tests.
- `data/topic_comparison_report_file.dart`: envelope `kafkalyzer: "topic-comparison-report"`, `version: 1`,
  `exportedAt`, `report`; hand-written `toMap`/`fromMap` like `TopicAnalysisReportFile`; reuses
  `TopicAnalysisImportError` kinds (the first kind is worded by the caller's l10n key).
- `data/topic_analysis_export_service.dart`: the file-dialog and read/write parts become two text-level methods
  (`saveJson`, `pickJson`) used by the existing `export`/`importFile` and by the comparison; no second service.
- `presentation/widgets/comparison/`: `topic_comparison_view.dart` (states: intro, setup, running, result, error),
  `comparison_setup_card.dart`, `comparison_verdict_banner.dart`, `comparison_class_cards.dart`,
  `comparison_structure_summary.dart`, `comparison_sample_list.dart` (a plain column: at most 100 collapsed rows,
  details built on expansion),
  `comparison_limits_card.dart`. Each below 800 lines, one public widget per file.
- `TopicViewMode` gets `compare`; `TopicDetailHeader` gets a fourth mode chip; `TopicDetailView` renders the view
  and passes `_navigateToMessage` for side A records.
- `TopicConfigCompareDialog` gets an optional title/description parameter so the same picker serves both
  comparisons; its default text is unchanged.
- `TopicViewControllers`: a `_comparison` map, included in `hasRunningOperations` and `release`. The cluster
  "Disconnect" confirmation thereby covers a running comparison without its own change.
- `explorer_view.dart`: running state and tab progress indicator also consider the comparison controller.

UI flow, kept to three steps: Compare → pick topic B → Start. Options sit in a collapsed "Options" section of the
setup card, so the default path needs no decision. The result reads top-down: verdict, class counts (each card
scrolls to its sample list), structure summary, most frequent differing fields, samples, limits. Sample diffs use
`JsonDiffWidget`; value previews use `JsonOrStringViewer`.

Session-wide state (`ClusterListController`, `TopicController`, `SettingsService` for the threshold) is reached
through constructor parameters with container defaults, as the existing dialog does. No new feature-to-feature
import: the view uses `features/cluster` types already imported by `features/topic`, and `lib/src/ui/diff`.

### D8 — Failure and edge cases

| Case | Behaviour |
|---|---|
| Missing read ACL / topic missing on a side | Error naming the side; no counts. |
| Single unreadable partition | Listed in the report; report incomplete; only-in counts labelled unreliable. |
| Schema Registry unreachable | Values undecoded → counted, compared as bytes, warning; verdict never "identical". |
| Compacted or transactional topic | Completion by `PartitionEOF`; progress is an estimate from offset spans. |
| Empty topic on one side | Valid: every key of the other side is "only in". |
| Both topics empty | Verdict "identical", 0 keys. |
| Different partition counts | Irrelevant; keys are matched across all partitions. |
| Very large topics | Key cap, untracked counts, lower-bound labels; confirmation before the scan. |
| Very large payloads | Only fingerprints are kept; sample text is capped. |
| Broker lost mid-scan | Error naming the side; partial result marked incomplete. |

### D9 — Spike before the main work

One measurement decides two open technical points, so it is planned as a task instead of assumed:

- Throughput of `fingerprint_value` (SHA-256, two hashers) against decoding cost on 1 kB JSON and Avro records.
  If hashing takes more than about a third of the per-record time, the value and shape hashers switch to a
  single-pass 64-bit FNV-1a (no dependency) while keys stay on SHA-256.
- Memory per distinct key of the two-sided table with 2,000,000 keys. If it is clearly above 140 bytes, the cap in
  the spec is lowered before implementation continues and the user is told.

**Spike result** (881-byte JSON documents, release build, one thread): parsing 139,000/s, fingerprint walk with
SHA-256 170,000/s, byte-wise FNV-1a 166,000/s, word-wise 64-bit multiply hash 218,000/s. SHA-256 is above the
one-third threshold and FNV-1a does not help, so values and shapes use the word-wise hash (no dependency) and keys
stay on SHA-256. The table takes 285 MB for 2,000,000 keys (143 bytes per key); the cap stays at 2,000,000. This
needs packed 52-byte states and 72 shards, which stay just below a bucket doubling at the cap.

### D10 — Sequence depth: rolling fingerprints, no stored history

The sequence comparison adds three fields per key and side and nothing that grows with the number of records:

- `count`: records of the key.
- `seq_fp`: order-dependent, `seq_fp = H(seq_fp, value_fp)` per record; a tombstone contributes a fixed marker.
- `set_fp`: order-independent, wrapping sum of a mixed `value_fp`; equal for the same records in any order.

Classification extends the priority of D2: only-in-side, structure, value, then sequence, then equal. Reason for
"sequence differs": `count` differs → "record count differs"; else `set_fp` equal → "same records, different
order"; else "an earlier record differs". In this depth a key is present when `count > 0`, and a latest tombstone
does not make it absent.

Order needs each partition's records in offset order. The scan driver (D3) already processes a partition on one
worker in delivery order; the comparison recorder relies on that and on nothing else. A key seen in a second
partition gets a flag; for flagged keys `seq_fp` is ignored (only `count` and `set_fp` decide) and they are
counted as "order not verifiable".

Partition sequence check and keyless records, both O(partitions) state per side and independent of the key cap:

- per partition `count` and a rolling fingerprint over `(key_fp, value_fp)` of every record;
- over all records without key `count` and `set_fp`.

Further cheap additions: oldest record timestamp per side (one atomic minimum per worker, merged at the end).

The depth default comes from the cleanup policy of both topics, read with the existing topic configuration call
when side B is chosen; anything not known counts as unknown and selects "Latest value per key". The scan
itself reads the policy of both sides with the existing describe call to put it into the report and the warning.

Sequence over a window in compacted topics: the time window of D4 applies to both depths. Whether the window is
safe from compaction is a pure check in core — `window_start >= scan_start - min.compaction.lag.ms` per side —
fed by `min.compaction.lag.ms` from the describe-config call that already delivers `cleanup.policy`. The lag is a
lower bound given by the broker ("not compacted before this age"), so inside it the sequence is complete. The
setup shows the same check before the start from the topic configuration already loadable in the Config mode;
when it is not loaded the setup warns and the scan result is authoritative.

The sample phase (D5) is unchanged for this class: it loads the latest record per side for the location; the
sample shows reason and counts from the key state. "Show records of this key" reuses the existing key-filter
navigation of the duplicate analysis (`_handleDuplicateNavigation` with an exact key filter).

- *Alternative: keep the list of value fingerprints per key.* Gives the position of the first divergence, but
  memory grows with the number of records (a CDC topic with 100 M records needs gigabytes). Rejected; the
  position is a stated non-goal.
- *Alternative: order a multi-partition key by record timestamp.* Timestamps are producer-set and not monotonic;
  it would report order differences that are not real. Rejected.
- *Alternative: one global sequence over the whole topic.* Undefined for more than one partition. Covered where it
  is defined by the partition sequence check.

### D11 — Topics at different points in time

`core::outdated_side(newest per side, window)` decides for both places. The setup reads the newest record with the
existing time range call when side B is chosen. The scan takes it from the records read and probes the topic only
when a side had none in the range, so a normal comparison costs nothing extra. A cancelled or partly unreadable
comparison makes no statement. The report fields are optional, so files saved before still open.

## Risks / Trade-offs

- [The existing scan loop also handles records that arrive on the consumer's main queue instead of the partition
  queue; such a record would be seen out of order] → the driver counts records delivered on the main queue per
  partition; if the count is above zero in sequence depth, that partition's check is "unknown" and its keys are
  "order not verifiable". Task 3.3 checks against the broker that the count stays zero.
- [Sequence depth on topics with different retention or compaction reports nearly every key] → preselection by
  cleanup policy, warning, oldest-record timestamps per side and the common start moment.
- [Window edges: the two producers write the same record at different moments, so a key can fall inside the
  window on one side only] → the result states this; an end moment a few minutes before "now" and a start moment
  inside a quiet period reduce it. No tolerance logic, it would hide real missing records.
- [At-least-once retries of the old producer show as "record count differs"] → the reason count makes the pattern
  visible; ignoring duplicates is a non-goal.

- [The scan-loop extraction (D3) could change analysis behaviour] → done first, in isolation; analyzer unit tests
  and the broker integration script must pass before the comparison is built on it.
- [Logical types differ between producers, e.g. an ISO date string in JSON against Avro `timestamp-millis`] →
  reported as a structure difference on that field, visible in the structure summary; the user can ignore the path.
  No automatic type coercion, because it would hide real defects.
- [Null against missing floods the result in mixed-format comparisons with the option off] → the structure summary
  shows the affected fields at once; the option is one click and explained in the setup.
- [Live topics: producers write during the scan, the sides are snapshotted a few milliseconds apart] → records
  after scan start are excluded per side; keys written in between can show as transient differences. The result
  states the scan start; the optional end moment gives a stable cut.
- [Key table iteration order decides which 100 samples are shown] → deterministic per input; counts are exact,
  samples are illustrations and labelled as such.
- [Exported files contain keys and values of up to 400 samples] → stated in the export spec; no credentials or
  connection settings in the file.
- [Two scans double broker load] → same consumer settings and prefetch cap as one analysis per side; the
  confirmation shows the estimated size of both.
- [An Avro `float` widens to a different double than the JSON number with the same digits] → differs from JSON;
  documented in the README, the field can be ignored.
- [280 MB at the key cap] → cap is explicit and shown; D9 verifies the number.

## Migration Plan

Additive. No stored data changes format; the analysis report format is untouched. Rollback is removing the mode;
exported comparison files are then simply not importable.

## Open Questions

- Should a later change add the comparison as an MCP tool? Not needed for this change; core and kafka modules are
  placed so that it can be added without moving code.
