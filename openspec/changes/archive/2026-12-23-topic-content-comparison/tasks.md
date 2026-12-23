# Tasks

## 1. Spike: fingerprint cost and key-table memory (design D9)

- [x] 1.1 Add `rust/kafkalyzer-core/src/topic_compare.rs` with a first `fingerprint_value` (SHA-256, value and
      shape hasher, sorted object keys, number normalization) and an `#[ignore]`d benchmark test that fingerprints
      1,000,000 generated 1 kB JSON values; verify by running it with `cargo test -p kafkalyzer-core --release
      -- --ignored topic_compare` and noting records per second in the test output
- [x] 1.2 In the same benchmark fill the two-sided key table with 2,000,000 distinct keys and print the bytes per
      key (allocator delta or `capacity × entry size`); verify the number is printed
- [x] 1.3 Record both results and the resulting choice (SHA-256 or FNV-1a for value/shape; key cap) in a
      "Spike result" paragraph under D9 in `design.md`; if the cap must drop below 2,000,000, stop and ask the user
      before continuing, because the spec states the number

## 2. kafkalyzer-core: comparison model and classification

- [x] 2.1 Implement `CompareOptions` / `CompiledCompareOptions` (ignore paths parsed with `json_path::FieldPath`,
      `null_equals_missing`) and `invalid_ignore_paths`; verify with unit tests for valid, invalid and prefix paths
- [x] 2.2 Finish `fingerprint_value` per design D2 (ignored subtrees, null handling for both option states, array
      elements under one `[]` segment); verify with unit tests for every scenario of the spec requirements
      "Content-Based Value Comparison Across Formats", "Structure Difference Definition", "Ignored Field Paths"
      and "Missing Field And Null Equivalence Option"
- [x] 2.3 Add a unit test that encodes a record with `apache-avro`, converts it with
      `avro_utils::convert_avro_value` and asserts equal fingerprints with the equivalent parsed JSON text,
      including an optional field as union with null; verify the test passes
- [x] 2.4 Implement `fingerprint_key` (canonical for objects/arrays, decoded text, raw bytes); verify with unit
      tests for the scenarios of "Key Matching Across Formats"
- [x] 2.5 Implement `ShapeRegistry` (cap 1,000, path list collected only for new fingerprints, incomplete flag);
      verify with unit tests for dedup, cap reached and thread-safe insertion
- [x] 2.6 Implement `KeyState` (including `count`, `seq_fp`, `set_fp` and the several-partitions flag), the two-sided table with the distinct-key cap and untracked counters, and the
      merge rule (offset within a partition; timestamp, partition, offset across partitions; tombstone state);
      verify with unit tests for "Latest Record Per Key" and for the cap
- [x] 2.7 Implement `classify` (class counts, structure summary, up to 100 sample candidates per class) and the
      serde result types `TopicComparisonReport`; verify with unit tests for every scenario of "Key
      Classification" and "Structure Summary" and that class counts add up
- [x] 2.8 Implement sample building (key text cap, value preview cap, `diff_json` with the ignore paths and 50
      entries, "most frequent differing fields" count); verify with unit tests including a missing record
- [x] 2.9 Implement the sequence depth per design D10: rolling and order-independent fingerprints, merge of
      worker states, class "sequence differs" with its three reasons, keys in several partitions compared without
      order; verify with unit tests for every scenario of "Per-Key Sequence Comparison", "Sequence Difference
      Reason" and "Keys Spread Over Several Partitions", and that "Latest value per key" results are unchanged by
      extra history
- [x] 2.10 Implement the partition sequence state, the keyless state, the oldest-record timestamp, the compaction-lag check for a window
      (inside lag, beyond lag, lag 0, lag unknown) and their comparison (same partition count required,
      unreadable partition → unknown); verify with unit tests for
      every scenario of "Partition Sequence Check" and "Records Without Key In Sequence Depth" and "Sequence Comparison Caveats Are Shown"
- [x] 2.11 Export the module in `lib.rs`; verify `cargo fmt --all`, `cargo clippy -p kafkalyzer-core
      --all-targets` and `cargo test -p kafkalyzer-core` pass

## 3. kafkalyzer-kafka: shared partition-scan driver (design D3)

- [x] 3.1 Create `rust/kafkalyzer-kafka/src/partition_scan.rs` with `ScanRecorder` and `scan_partitions` by moving
      the worker fan-out and both poll loops out of `analyze_topic_content` unchanged (EOF, idle re-check, cancel,
      tick), plus a per-partition counter of records delivered on the main queue; inputs in one struct, no `clippy::too_many_arguments` allow; verify it compiles
- [x] 3.2 Make `analyze_topic_content` call `scan_partitions` with a recorder around `AnalyzerAccumulator`,
      keeping the 250 ms partial report and the closed-sink exit; verify `cargo test -p kafkalyzer-kafka` passes
      with no test changed
- [x] 3.3 Verify the refactoring against a broker: `bash scripts/kafka_integration_tests.sh` passes before any
      comparison code is added, and a temporary log line shows the main-queue record counter at zero for a
      multi-partition fixture

## 4. kafkalyzer-kafka: two-sided comparison scan

- [x] 4.1 Split `decode_side` so the JSON value is available without pretty text (`decode_side_json`), the
      existing function delegating to it; verify existing `kafka_consumer` tests pass unchanged
- [x] 4.2 Create `rust/kafkalyzer-kafka/src/topic_compare.rs`: request/side types, per-side setup (assign-only
      consumer with the analysis settings, registry decoders, offline schemas, scan plan from the optional time
      window) and the comparison recorder (decode, fingerprint, worker-local map, shape cache, undecoded and
      no-key counters, sequence fields, partition sequence and keyless state, cleanup policy and `min.compaction.lag.ms` per side); verify with a unit test that feeds the recorder raw key/value bytes and checks map and
      counters
- [x] 4.3 Run both sides on two threads, merge worker maps into the two-sided table, classify, and emit
      `TopicComparisonProgress` every 250 ms from atomic counters only; handle cancel (incomplete report, no
      sample phase), closed sink, one side failing (cancel the other, error with side) and unreadable partitions;
      verify with unit tests on the merge/finish logic using in-memory recorders
- [x] 4.4 Implement the sample phase (records by partition and offset, grouped and sorted, 5 s timeout per
      record, "no longer available" marker); verify with a unit test of the grouping and of the gone-record
      mapping
- [x] 4.5 Add fixture topics `compare-a` and `compare-b` (JSON strings; equal keys, one key only in A, one only
      in B, one value difference, one structure difference, one tombstone, one record without key, one key with a missing intermediate record, one key with reordered
      records; both topics non-compacted with one partition) and `analysis-spread-6p` (6 partitions, 6,000 keys,
      because no existing broker test ran the analysis scan) to
      `scripts/kafka_integration_tests.sh` with shape checks
- [x] 4.6 Add an `#[ignore]`d broker test (reason naming `scripts/kafka_integration_tests.sh`) that compares the
      two fixtures and asserts, for both depths, every class count, the structure summary entry, one loaded sample diff, the two
      sequence reasons and the partition sequence result; verify
      `bash scripts/kafka_integration_tests.sh` passes
- [x] 4.7 Verify `cargo fmt --all`, `cargo clippy --workspace --all-targets`, `cargo test --workspace` and
      `scripts/check_read_only.sh` pass

## 5. Bridge

- [x] 5.1 Add `rust/src/api/topic_compare.rs` with the request, side, options, progress and report DTOs
      (no serde: the file format is written in Dart), one explicit `to_domain`/`from` per type,
      `compare_topic_contents` (stream, cancel on closed sink, `spawn_blocking`) and
      `invalid_comparison_ignore_paths`; register it in `rust/src/api/mod.rs`; verify with a unit test of the
      DTO mapping round trip
- [x] 5.2 Run `flutter_rust_bridge_codegen generate` and `dart run build_runner build`; verify the regenerated
      `lib/src/rust/`, `rust/src/frb_generated.rs` and `*.mocks.dart` are part of the change and `flutter
      analyze` passes

## 6. Dart: data and controller

- [x] 6.1 Add `saveJson` / `pickJson` to `TopicAnalysisExportService` and make `export` / `importFile` use them;
      verify the existing export service and report file tests pass unchanged
- [x] 6.2 Add `data/topic_comparison_report_file.dart` (identifier `topic-comparison-report`, version 1,
      `toMap`/`fromMap`, the three rejection kinds); verify with unit tests for round trip, analysis-report file
      rejected, unsupported version, malformed content and absence of profile fields
- [x] 6.3 Add `presentation/controllers/topic_comparison_controller.dart` (side B, depth with its default from both cleanup policies, options, size estimate per
      side via `estimateAnalysisScope`, start, throttled progress, stop, report, imported marker, export,
      import, error with side); verify with unit tests using a fake stream factory for: complete run, cancel,
      error, depth default for delete/compact/unknown policies, import while running refused, new run replaces an imported result
- [x] 6.4 Add the controller to `TopicViewControllers` (`_comparison`, `hasRunningOperations`, `release`); verify
      with a unit test that a running comparison reports a running operation and is disposed on release

## 7. Dart: Compare mode UI

- [x] 7.1 Add all new keys to `lib/l10n/app_en.arb` and `lib/l10n/app_de.arb` (mode name, intro, setup, options
      with the null/missing explanation, progress phases, verdicts, class names, structure summary, samples,
      limits, errors, import/export messages) and regenerate localizations; verify `flutter analyze` passes
- [x] 7.2 Add `TopicViewMode.compare` and the fourth mode chip in `topic_detail_header.dart` (icon, label,
      tooltip, semantics); verify with a widget test that the chip is shown and reports the mode
- [x] 7.3 Give `TopicConfigCompareDialog` an optional title/description and reuse it as the side B picker, with
      the same-topic rejection in the comparison view; verify with widget tests for the default text unchanged
      and for the rejection message
- [x] 7.4 Add `widgets/comparison/topic_comparison_view.dart` with intro, setup card (A/B labels with cluster
      names, the two depths with their one-line explanations and the compaction warning, collapsed options: ignored paths with validation, null/missing switch, time window using
      `TimestampPickerField` and the presets last hour / 24 hours / 7 days), large-scan confirmation and running state (per-side progress, phase, stop);
      verify with widget tests for intro, invalid ignore path disabling start, the "last 24 hours" preset setting the start moment, the compaction warning shown without
      and hidden with a start moment inside the lag, confirmation shown above the
      threshold and unknown estimate shown as unknown
- [x] 7.5 Add the result widgets (verdict banner, class cards, structure summary, most frequent differing fields
      with "ignore", limits card, imported marker, unreadable partitions, counts of records not compared); verify
      with widget tests for identical, differences, incomplete without differences, key limit reached ("at
      least"), undecoded values warning, sequence reasons, partition sequence check (same, differs, unknown, not possible),
      records without key, oldest record per side
- [x] 7.6 Add `comparison_sample_list.dart` (per class, "100 of N", sample detail with
      `JsonDiffWidget` or `JsonOrStringViewer`, record-gone state, "open message" for side A, copyable location
      for side B); verify with widget tests for a value-difference sample, an only-in-A sample, a sequence-difference sample with "show records of this
      key", a gone record and
      the disabled "open message" on an imported foreign result
- [x] 7.7 Wire the view into `topic_detail_view.dart` (controller from `TopicViewControllers`,
      `_navigateToMessage`, close guard including the comparison) and the running indicator into
      `explorer_view.dart`; verify with widget tests that closing a tab with a running comparison asks for
      confirmation and that the tab shows the running indicator
- [x] 7.8 Add export and import actions to the view with SnackBar feedback and the three rejection messages;
      verify with widget tests using a fake export service for success, write failure and each rejection kind
- [x] 7.9 Verify every touched hand-written Dart file is at or below 800 lines and no new file imports
      `package:flutter/material.dart` (`scripts/quality_gates.sh` size and legacy-material guards pass)

- [x] 7.10 Warn about topics at different points in time in setup and result (design D11): core rule, newest record
      per side, bridge, file fields, banner, en/de keys; verify with core, broker, file and widget tests for every
      scenario of "Warning For Topics At Different Points In Time"

- [x] 7.11 Keep reading on slow connections (design D4): separate watermark client and fetch limit in the shared
      scan, sign-of-life rule, neutral verdict for aborted comparisons; verify against a throttled and a paused
      broker and with unit and widget tests

## 8. Documentation

- [x] 8.1 Add a "Compare two topics" section to `README.md` (what is compared, the classes, options, limits,
      export/import, read-only note) and verify the described steps match the UI labels in `app_en.arb`
- [x] 8.2 Add the change to `design/kafkalyzer_verbesserungskonzept_und_roadmap.md` section 5 with the id
      `topic-content-comparison`, its capabilities and non-goals, so the roadmap stays the list of planned and
      delivered changes; verify the id and capability names match this change

## 9. Final verification

- [x] 9.1 In `rust/`: `cargo fmt --all`, `cargo clippy --workspace --all-targets`, `cargo test --workspace`
- [x] 9.2 `dart format --output=none --set-exit-if-changed lib test`, `flutter analyze`, `flutter test`
- [x] 9.3 `scripts/check_read_only.sh` passes without a new exception
- [x] 9.4 `scripts/quality_gates.sh` passes (bindings and mocks drift, size, locator, import-cycle,
      shared-module and legacy-material guards)
- [x] 9.5 `bash scripts/kafka_integration_tests.sh` passes
- [x] 9.6 Manual check against the compose stack: compare a JSON-string topic with an Avro topic holding the same
      records (Schema Registry of `docker-compose.yaml`) and confirm the verdict "identical"; change one record
      and confirm one "value differs" sample with the field diff; export, restart, import and confirm the same
      result is shown; compare two non-compacted topics where one key has its records swapped and confirm
      "sequence differs" with the reason "same records, different order"
