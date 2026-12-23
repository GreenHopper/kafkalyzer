import 'dart:async';

import 'package:kafkalyzer/src/features/topic/data/topic_analysis_export_service.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_comparison_controller.dart';
import 'package:kafkalyzer/src/rust/api/kafka_metadata.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:kafkalyzer/src/rust/api/topic_config.dart';
import 'package:logger/logger.dart';

ClusterProfile comparisonProfile(String name) => ClusterProfile(
  name: name,
  bootstrapServers: 'secret-host:9092',
  saslPassword: 'secret-password',
  tlsVerification: TlsVerification.enabled,
);

final ComparedTopic oldTopic = (
  profile: comparisonProfile('prod'),
  topic: 'orders-old',
);
final ComparedTopic newTopic = (
  profile: comparisonProfile('prod'),
  topic: 'orders-new',
);

ComparisonSideSummary comparisonSide(
  String topic, {
  int recordsWithoutKey = 0,
  int undecodedValues = 0,
  int untrackedRecords = 0,
  int orderNotVerifiableKeys = 0,
  int partitionCount = 1,
  int? oldestTimestampMs,
  int? newestTimestampMs,
  int recordsRead = 10,
  int? minCompactionLagMs,
  CompactionRisk compactionRisk = CompactionRisk.notCompacted,
  List<UnreadablePartition> unreadable = const [],
}) => ComparisonSideSummary(
  topic: topic,
  clusterName: 'prod',
  partitionCount: partitionCount,
  recordsRead: recordsRead,
  recordsWithoutKey: recordsWithoutKey,
  undecodedValues: undecodedValues,
  undecodedKeys: 0,
  untrackedRecords: untrackedRecords,
  orderNotVerifiableKeys: orderNotVerifiableKeys,
  oldestTimestampMs: oldestTimestampMs,
  newestTimestampMs: newestTimestampMs,
  cleanupPolicy: 'delete',
  minCompactionLagMs: minCompactionLagMs,
  compactionRisk: compactionRisk,
  unreadable: unreadable,
);

SampleRecord sampleRecord({
  int offset = 7,
  SampleRecordState state = SampleRecordState.loaded,
  String? preview,
}) => SampleRecord(
  partition: 3,
  offset: offset,
  timestampMs: 1700000000000,
  recordCount: 2,
  isTombstone: false,
  state: state,
  preview: preview,
);

ComparisonSample comparisonSample(
  DifferenceClass value, {
  String? key = 'key-1',
  SequenceReason? reason,
  SampleRecord? recordA,
  SampleRecord? recordB,
  List<FieldDifference> differences = const [],
}) => ComparisonSample(
  class_: value,
  reason: reason,
  key: key,
  keyIsShortened: false,
  recordA: recordA,
  recordB: recordB,
  differences: differences,
  differencesTotal: differences.length,
);

TopicComparisonReport comparisonReport({
  ComparisonVerdict verdict = ComparisonVerdict.identical,
  ComparisonDepth depth = ComparisonDepth.latestPerKey,
  ComparisonSideSummary? sideA,
  ComparisonSideSummary? sideB,
  ClassCounts counts = const ClassCounts(
    equal: 5,
    onlyInA: 0,
    onlyInB: 0,
    structureDiffers: 0,
    valueDiffers: 0,
    sequenceDiffers: 0,
  ),
  SequenceReasonCounts reasons = const SequenceReasonCounts(
    countDiffers: 0,
    orderDiffers: 0,
    earlierRecordDiffers: 0,
  ),
  List<StructureField> fields = const [],
  List<PartitionSequence>? partitions,
  bool? recordsWithoutKeySame,
  List<ComparisonSample> samples = const [],
  List<FrequentField> frequentFields = const [],
  bool cancelled = false,
  bool keyLimitReached = false,
  int? startTimestampMs,
  ComparisonSideId? outdatedSide,
}) => TopicComparisonReport(
  outdatedSide: outdatedSide,
  sideA: sideA ?? comparisonSide('orders-old'),
  sideB: sideB ?? comparisonSide('orders-new'),
  depth: depth,
  ignorePaths: const ['producedAt'],
  nullEqualsMissing: true,
  startTimestampMs: startTimestampMs,
  scanStartedAtMs: 1700000000000,
  durationMs: 1200,
  cancelled: cancelled,
  verdict: verdict,
  counts: counts,
  sequenceReasons: reasons,
  structure: StructureSummary(
    fields: fields,
    total: fields.length,
    complete: true,
  ),
  partitionSequences: partitions,
  recordsWithoutKeySame: recordsWithoutKeySame,
  samples: samples,
  frequentFields: frequentFields,
  comparedSamples: samples.length,
  limits: [
    ComparisonLimit(
      kind: ComparisonLimitKind.trackedKeys,
      limit: 2000000,
      reached: keyLimitReached,
    ),
    const ComparisonLimit(
      kind: ComparisonLimitKind.structures,
      limit: 1000,
      reached: false,
    ),
    const ComparisonLimit(
      kind: ComparisonLimitKind.samplesPerClass,
      limit: 100,
      reached: false,
    ),
  ],
);

TopicComparisonProgress comparisonProgress(
  ComparisonPhase phase, {
  int readA = 0,
  int readB = 0,
  int? totalA,
  int? totalB,
  String? error,
  ComparisonSideId? errorSide,
  TopicComparisonReport? report,
}) => TopicComparisonProgress(
  phase: phase,
  sideA: ComparisonSideProgress(recordsRead: readA, estimatedTotal: totalA),
  sideB: ComparisonSideProgress(recordsRead: readB, estimatedTotal: totalB),
  errorMessage: error,
  errorSide: errorSide,
  report: report,
);

/// Keeps the "file" in memory.
class FakeExportService implements TopicAnalysisExportService {
  String? fileContent;
  Object? saveError;

  @override
  Future<String?> saveJson(
    String json, {
    required String name,
    required String dialogTitle,
  }) async {
    if (saveError != null) throw saveError!;
    fileContent = json;
    return '/tmp/$name.json';
  }

  @override
  Future<String?> pickJson({required String dialogTitle}) async => fileContent;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A controller whose native calls are replaced by in-memory fakes.
class ComparisonHarness {
  ComparisonHarness({
    this.policy = const {},
    this.lagMs,
    this.sizes = const {},
    this.newest = const {},
  });

  /// Newest record per topic; a missing topic is uncertain.
  final Map<String, DateTime> newest;

  /// Cleanup policy per topic; a missing topic cannot be read.
  final Map<String, String> policy;
  final int? lagMs;

  /// Estimated size per topic; a missing topic cannot be estimated.
  final Map<String, int> sizes;

  static final now = DateTime(2026, 5, 20, 12);

  final exportService = FakeExportService();
  final cancelled = <int>[];
  TopicComparisonRequest? request;
  StreamController<TopicComparisonProgress> events = StreamController();

  late final controller = TopicComparisonController(
    logger: Logger(level: Level.off),
    exportService: exportService,
    streamFactory: ({required request}) {
      this.request = request;
      events = StreamController();
      return events.stream;
    },
    canceller: ({required comparisonId}) => cancelled.add(comparisonId),
    ignorePathValidator: ({required paths}) => [
      for (final path in paths)
        if (path == r'$') path,
    ],
    scopeEstimator:
        ({required profile, required topic, required scope}) async =>
            AnalysisScopeEstimate(
              plannedTotal: sizes[topic],
              knownTotal: sizes[topic] ?? 0,
              complete: sizes.containsKey(topic),
              unreadable: const [],
            ),
    configReader: ({required profile, required topic}) async {
      final value = policy[topic];
      if (value == null) throw StateError('not authorized');
      return TopicConfigSnapshot(
        topic: topic,
        availability: TopicConfigAvailability.available,
        entries: [
          _entry('cleanup.policy', value),
          if (lagMs != null) _entry('min.compaction.lag.ms', '$lagMs'),
        ],
      );
    },
    // The real rule lives in Rust; this covers the cases the tests need.
    compactionRiskCheck:
        ({cleanupPolicy, minCompactionLagMs, windowStartMs, required nowMs}) {
          if (cleanupPolicy == null) return CompactionRisk.policyUnknown;
          if (!cleanupPolicy.contains('compact')) {
            return CompactionRisk.notCompacted;
          }
          if (windowStartMs == null) return CompactionRisk.noStartMoment;
          if (minCompactionLagMs == null) return CompactionRisk.lagUnknown;
          return windowStartMs >= nowMs - minCompactionLagMs
              ? CompactionRisk.withinLag
              : CompactionRisk.beyondLag;
        },
    timeRangeReader: ({required profile, required topic}) async =>
        TopicTimeRange(
          newest: PartitionTimestamp(
            partition: 0,
            offset: 1,
            timestampMs: (newest[topic] ?? now).millisecondsSinceEpoch,
            timestampType: TimeRangeTimestampKind.createTime,
          ),
          partitionsTotal: 1,
          partitionsEmpty: 0,
          oldestKnown: 1,
          newestKnown: newest.containsKey(topic) ? 1 : 0,
          allEmpty: false,
          probes: const [],
        ),
    // The real rule lives in Rust; the tests need the gap and the end moment.
    outdatedSideCheck: ({newestAMs, newestBMs, windowStartMs, windowEndMs}) {
      int clamp(int t) =>
          windowEndMs != null && windowEndMs < t ? windowEndMs : t;
      final gap = clamp(newestAMs!) - clamp(newestBMs!);
      if (gap.abs() <= const Duration(days: 1).inMilliseconds) return null;
      return gap > 0 ? ComparisonSideId.b : ComparisonSideId.a;
    },
    clock: () => now,
  );

  static TopicConfigEntry _entry(String name, String value) => TopicConfigEntry(
    name: name,
    value: value,
    source: TopicConfigSource.default_,
    isDefault: true,
    isSensitive: false,
    isReadOnly: false,
  );

  Future<void> finish(TopicComparisonReport report) async {
    events.add(comparisonProgress(ComparisonPhase.finished, report: report));
    await events.close();
  }
}
