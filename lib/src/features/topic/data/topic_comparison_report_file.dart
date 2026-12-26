import 'dart:convert';

import 'package:kafkalyzer/src/features/topic/data/topic_analysis_report_file.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';

/// A [TopicComparisonReport] in a versioned, self-describing file envelope.
///
/// Reading is strict: a missing or mistyped field rejects the file as
/// malformed, so a damaged result is never shown with made-up values.
class TopicComparisonReportFile {
  static const String formatIdentifier = 'topic-comparison-report';
  static const int currentVersion = 1;

  final DateTime exportedAt;
  final TopicComparisonReport report;

  const TopicComparisonReportFile({
    required this.exportedAt,
    required this.report,
  });

  /// The envelope as JSON text.
  String toJson() => const JsonEncoder.withIndent('  ').convert({
    'kafkalyzer': formatIdentifier,
    'version': currentVersion,
    'exportedAt': exportedAt.toUtc().toIso8601String(),
    'report': _topicComparisonReportToMap(report),
  });

  /// Parses [source] or throws a [TopicAnalysisImportError].
  factory TopicComparisonReportFile.fromJson(String source) {
    final Object? decoded;
    try {
      decoded = jsonDecode(source);
    } on FormatException catch (e) {
      throw TopicAnalysisImportError(
        TopicAnalysisImportErrorKind.malformed,
        detail: e.message,
      );
    }
    if (decoded is! Map<String, dynamic> ||
        decoded['kafkalyzer'] != formatIdentifier) {
      throw const TopicAnalysisImportError(
        TopicAnalysisImportErrorKind.notAnAnalysisFile,
      );
    }
    final version = decoded['version'];
    if (version != currentVersion) {
      throw TopicAnalysisImportError(
        TopicAnalysisImportErrorKind.unsupportedVersion,
        foundVersion: version is int ? version : null,
      );
    }
    try {
      return TopicComparisonReportFile(
        exportedAt: DateTime.parse(decoded['exportedAt'] as String),
        report: _topicComparisonReportFromMap(_map(decoded['report'])),
      );
    } catch (e) {
      // Casts and lookups fail with errors, not only exceptions.
      throw TopicAnalysisImportError(
        TopicAnalysisImportErrorKind.malformed,
        detail: e.toString(),
      );
    }
  }
}

Map<String, dynamic> _map(Object? raw) => raw as Map<String, dynamic>;

List<T> _list<T>(Object? raw, T Function(Map<String, dynamic>) read) =>
    (raw as List).map((e) => read(_map(e))).toList();

List<String> _strings(Object? raw) => (raw as List).cast<String>().toList();

Map<String, dynamic> _classCountsToMap(ClassCounts v) => {
  'equal': v.equal,
  'only_in_a': v.onlyInA,
  'only_in_b': v.onlyInB,
  'structure_differs': v.structureDiffers,
  'value_differs': v.valueDiffers,
  'sequence_differs': v.sequenceDiffers,
};

ClassCounts _classCountsFromMap(Map<String, dynamic> m) => ClassCounts(
  equal: m['equal'] as int,
  onlyInA: m['only_in_a'] as int,
  onlyInB: m['only_in_b'] as int,
  structureDiffers: m['structure_differs'] as int,
  valueDiffers: m['value_differs'] as int,
  sequenceDiffers: m['sequence_differs'] as int,
);

Map<String, dynamic> _sequenceReasonCountsToMap(SequenceReasonCounts v) => {
  'count_differs': v.countDiffers,
  'order_differs': v.orderDiffers,
  'earlier_record_differs': v.earlierRecordDiffers,
};

SequenceReasonCounts _sequenceReasonCountsFromMap(Map<String, dynamic> m) =>
    SequenceReasonCounts(
      countDiffers: m['count_differs'] as int,
      orderDiffers: m['order_differs'] as int,
      earlierRecordDiffers: m['earlier_record_differs'] as int,
    );

Map<String, dynamic> _structureFieldToMap(StructureField v) => {
  'path': v.path,
  'kind': v.kind.name,
  'keys_a': v.keysA,
  'keys_b': v.keysB,
  'types_a': v.typesA,
  'types_b': v.typesB,
};

StructureField _structureFieldFromMap(Map<String, dynamic> m) => StructureField(
  path: m['path'] as String,
  kind: StructureDifferenceKind.values.byName(m['kind'] as String),
  keysA: m['keys_a'] as int,
  keysB: m['keys_b'] as int,
  typesA: _strings(m['types_a']),
  typesB: _strings(m['types_b']),
);

Map<String, dynamic> _structureSummaryToMap(StructureSummary v) => {
  'fields': v.fields.map(_structureFieldToMap).toList(),
  'total': v.total,
  'complete': v.complete,
};

StructureSummary _structureSummaryFromMap(Map<String, dynamic> m) =>
    StructureSummary(
      fields: _list(m['fields'], _structureFieldFromMap),
      total: m['total'] as int,
      complete: m['complete'] as bool,
    );

Map<String, dynamic> _partitionSequenceToMap(PartitionSequence v) => {
  'partition': v.partition,
  'result': v.result.name,
  'records_a': v.recordsA,
  'records_b': v.recordsB,
};

PartitionSequence _partitionSequenceFromMap(Map<String, dynamic> m) =>
    PartitionSequence(
      partition: m['partition'] as int,
      result: PartitionSequenceResult.values.byName(m['result'] as String),
      recordsA: m['records_a'] as int,
      recordsB: m['records_b'] as int,
    );

Map<String, dynamic> _unreadablePartitionToMap(UnreadablePartition v) => {
  'partition': v.partition,
  'reason': v.reason,
};

UnreadablePartition _unreadablePartitionFromMap(Map<String, dynamic> m) =>
    UnreadablePartition(
      partition: m['partition'] as int,
      reason: m['reason'] as String,
    );

Map<String, dynamic> _comparisonSideSummaryToMap(ComparisonSideSummary v) => {
  'topic': v.topic,
  'cluster_name': v.clusterName,
  'partition_count': v.partitionCount,
  'records_read': v.recordsRead,
  'records_without_key': v.recordsWithoutKey,
  'undecoded_values': v.undecodedValues,
  'undecoded_keys': v.undecodedKeys,
  'untracked_records': v.untrackedRecords,
  'order_not_verifiable_keys': v.orderNotVerifiableKeys,
  'oldest_timestamp_ms': v.oldestTimestampMs,
  'newest_timestamp_ms': v.newestTimestampMs,
  'cleanup_policy': v.cleanupPolicy,
  'min_compaction_lag_ms': v.minCompactionLagMs,
  'compaction_risk': v.compactionRisk.name,
  'unreadable': v.unreadable.map(_unreadablePartitionToMap).toList(),
};

ComparisonSideSummary _comparisonSideSummaryFromMap(Map<String, dynamic> m) =>
    ComparisonSideSummary(
      topic: m['topic'] as String,
      clusterName: m['cluster_name'] as String,
      partitionCount: m['partition_count'] as int,
      recordsRead: m['records_read'] as int,
      recordsWithoutKey: m['records_without_key'] as int,
      undecodedValues: m['undecoded_values'] as int,
      undecodedKeys: m['undecoded_keys'] as int,
      untrackedRecords: m['untracked_records'] as int,
      orderNotVerifiableKeys: m['order_not_verifiable_keys'] as int,
      oldestTimestampMs: m['oldest_timestamp_ms'] as int?,
      newestTimestampMs: m['newest_timestamp_ms'] as int?,
      cleanupPolicy: m['cleanup_policy'] as String?,
      minCompactionLagMs: m['min_compaction_lag_ms'] as int?,
      compactionRisk: CompactionRisk.values.byName(
        m['compaction_risk'] as String,
      ),
      unreadable: _list(m['unreadable'], _unreadablePartitionFromMap),
    );

Map<String, dynamic> _comparisonLimitToMap(ComparisonLimit v) => {
  'kind': v.kind.name,
  'limit': v.limit,
  'reached': v.reached,
};

ComparisonLimit _comparisonLimitFromMap(Map<String, dynamic> m) =>
    ComparisonLimit(
      kind: ComparisonLimitKind.values.byName(m['kind'] as String),
      limit: m['limit'] as int,
      reached: m['reached'] as bool,
    );

Map<String, dynamic> _sampleRecordToMap(SampleRecord v) => {
  'partition': v.partition,
  'offset': v.offset,
  'timestamp_ms': v.timestampMs,
  'record_count': v.recordCount,
  'is_tombstone': v.isTombstone,
  'state': v.state.name,
  'preview': v.preview,
};

SampleRecord _sampleRecordFromMap(Map<String, dynamic> m) => SampleRecord(
  partition: m['partition'] as int,
  offset: m['offset'] as int,
  timestampMs: m['timestamp_ms'] as int,
  recordCount: m['record_count'] as int,
  isTombstone: m['is_tombstone'] as bool,
  state: SampleRecordState.values.byName(m['state'] as String),
  preview: m['preview'] as String?,
);

Map<String, dynamic> _fieldDifferenceToMap(FieldDifference v) => {
  'path': v.path,
  'kind': v.kind.name,
  'value_a': v.valueA,
  'value_b': v.valueB,
};

FieldDifference _fieldDifferenceFromMap(Map<String, dynamic> m) =>
    FieldDifference(
      path: m['path'] as String,
      kind: FieldDifferenceKind.values.byName(m['kind'] as String),
      valueA: m['value_a'] as String?,
      valueB: m['value_b'] as String?,
    );

Map<String, dynamic> _comparisonSampleToMap(ComparisonSample v) => {
  'class': v.class_.name,
  'reason': v.reason?.name,
  'key': v.key,
  'key_is_shortened': v.keyIsShortened,
  'record_a': switch (v.recordA) {
    final r? => _sampleRecordToMap(r),
    null => null,
  },
  'record_b': switch (v.recordB) {
    final r? => _sampleRecordToMap(r),
    null => null,
  },
  'differences': v.differences.map(_fieldDifferenceToMap).toList(),
  'differences_total': v.differencesTotal,
};

ComparisonSample _comparisonSampleFromMap(Map<String, dynamic> m) =>
    ComparisonSample(
      class_: DifferenceClass.values.byName(m['class'] as String),
      reason: m['reason'] == null
          ? null
          : SequenceReason.values.byName(m['reason'] as String),
      key: m['key'] as String?,
      keyIsShortened: m['key_is_shortened'] as bool,
      recordA: m['record_a'] == null
          ? null
          : _sampleRecordFromMap(_map(m['record_a'])),
      recordB: m['record_b'] == null
          ? null
          : _sampleRecordFromMap(_map(m['record_b'])),
      differences: _list(m['differences'], _fieldDifferenceFromMap),
      differencesTotal: m['differences_total'] as int,
    );

Map<String, dynamic> _frequentFieldToMap(FrequentField v) => {
  'path': v.path,
  'samples': v.samples,
};

FrequentField _frequentFieldFromMap(Map<String, dynamic> m) =>
    FrequentField(path: m['path'] as String, samples: m['samples'] as int);

Map<String, dynamic> _topicComparisonReportToMap(TopicComparisonReport v) => {
  'side_a': _comparisonSideSummaryToMap(v.sideA),
  'side_b': _comparisonSideSummaryToMap(v.sideB),
  'depth': v.depth.name,
  'ignore_paths': v.ignorePaths,
  'null_equals_missing': v.nullEqualsMissing,
  'start_timestamp_ms': v.startTimestampMs,
  'end_timestamp_ms': v.endTimestampMs,
  'scan_started_at_ms': v.scanStartedAtMs,
  'duration_ms': v.durationMs,
  'cancelled': v.cancelled,
  'outdated_side': v.outdatedSide?.name,
  'verdict': v.verdict.name,
  'counts': _classCountsToMap(v.counts),
  'sequence_reasons': _sequenceReasonCountsToMap(v.sequenceReasons),
  'structure': _structureSummaryToMap(v.structure),
  'partition_sequences': v.partitionSequences
      ?.map(_partitionSequenceToMap)
      .toList(),
  'records_without_key_same': v.recordsWithoutKeySame,
  'samples': v.samples.map(_comparisonSampleToMap).toList(),
  'frequent_fields': v.frequentFields.map(_frequentFieldToMap).toList(),
  'compared_samples': v.comparedSamples,
  'limits': v.limits.map(_comparisonLimitToMap).toList(),
};

TopicComparisonReport _topicComparisonReportFromMap(Map<String, dynamic> m) =>
    TopicComparisonReport(
      sideA: _comparisonSideSummaryFromMap(_map(m['side_a'])),
      sideB: _comparisonSideSummaryFromMap(_map(m['side_b'])),
      depth: ComparisonDepth.values.byName(m['depth'] as String),
      ignorePaths: _strings(m['ignore_paths']),
      nullEqualsMissing: m['null_equals_missing'] as bool,
      startTimestampMs: m['start_timestamp_ms'] as int?,
      endTimestampMs: m['end_timestamp_ms'] as int?,
      scanStartedAtMs: m['scan_started_at_ms'] as int,
      durationMs: m['duration_ms'] as int,
      cancelled: m['cancelled'] as bool,
      outdatedSide: m['outdated_side'] == null
          ? null
          : ComparisonSideId.values.byName(m['outdated_side'] as String),
      verdict: ComparisonVerdict.values.byName(m['verdict'] as String),
      counts: _classCountsFromMap(_map(m['counts'])),
      sequenceReasons: _sequenceReasonCountsFromMap(
        _map(m['sequence_reasons']),
      ),
      structure: _structureSummaryFromMap(_map(m['structure'])),
      partitionSequences: m['partition_sequences'] == null
          ? null
          : _list(m['partition_sequences'], _partitionSequenceFromMap),
      recordsWithoutKeySame: m['records_without_key_same'] as bool?,
      samples: _list(m['samples'], _comparisonSampleFromMap),
      frequentFields: _list(m['frequent_fields'], _frequentFieldFromMap),
      comparedSamples: m['compared_samples'] as int,
      limits: _list(m['limits'], _comparisonLimitFromMap),
    );
