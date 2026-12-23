import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kafkalyzer/src/features/topic/data/topic_analysis_report_file.dart';
import 'package:kafkalyzer/src/features/topic/data/topic_comparison_report_file.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';

import '../comparison_test_data.dart';

void main() {
  final exportedAt = DateTime.utc(2026, 5, 20);
  final full = comparisonReport(
    verdict: ComparisonVerdict.differences,
    depth: ComparisonDepth.sequencePerKey,
    startTimestampMs: 5,
    cancelled: true,
    outdatedSide: ComparisonSideId.b,
    keyLimitReached: true,
    recordsWithoutKeySame: false,
    sideB: comparisonSide(
      'orders-new',
      oldestTimestampMs: 9,
      newestTimestampMs: 11,
      compactionRisk: CompactionRisk.beyondLag,
      unreadable: const [UnreadablePartition(partition: 2, reason: 'denied')],
    ),
    fields: const [
      StructureField(
        path: 'legacy',
        kind: StructureDifferenceKind.onlyInA,
        keysA: 3,
        keysB: 0,
        typesA: ['text'],
        typesB: [],
      ),
    ],
    partitions: const [
      PartitionSequence(
        partition: 0,
        result: PartitionSequenceResult.differs,
        recordsA: 4,
        recordsB: 5,
      ),
    ],
    samples: [
      comparisonSample(
        DifferenceClass.sequenceDiffers,
        reason: SequenceReason.orderDiffers,
        recordA: sampleRecord(state: SampleRecordState.gone),
      ),
      comparisonSample(
        DifferenceClass.valueDiffers,
        recordA: sampleRecord(preview: '{}'),
        recordB: sampleRecord(),
        differences: const [
          FieldDifference(
            path: 'a',
            kind: FieldDifferenceKind.changed,
            valueA: '1',
            valueB: '2',
          ),
        ],
      ),
    ],
    frequentFields: const [FrequentField(path: 'a', samples: 1)],
  );

  String write(TopicComparisonReport report) => TopicComparisonReportFile(
    exportedAt: exportedAt,
    report: report,
  ).toJson();

  TopicAnalysisImportError readError(String source) {
    try {
      TopicComparisonReportFile.fromJson(source);
    } on TopicAnalysisImportError catch (e) {
      return e;
    }
    fail('file was accepted');
  }

  test('round trip keeps every value, also the empty ones', () {
    for (final report in [full, comparisonReport()]) {
      final json = write(report);
      final read = TopicComparisonReportFile.fromJson(json);
      expect(read.exportedAt, exportedAt);
      expect(write(read.report), json);
    }
    final read = TopicComparisonReportFile.fromJson(write(full)).report;
    expect(read.samples.first.reason, SequenceReason.orderDiffers);
    expect(read.samples.first.recordA!.state, SampleRecordState.gone);
    expect(read.samples.first.recordB, isNull);
    expect(read.sideB.unreadable.single.reason, 'denied');
    expect(read.partitionSequences!.single.recordsB, 5);
    expect(
      TopicComparisonReportFile.fromJson(
        write(comparisonReport()),
      ).report.partitionSequences,
      isNull,
    );
  });

  test('a file saved before the outdated check still opens', () {
    final map = jsonDecode(write(full)) as Map<String, dynamic>;
    final report = map['report'] as Map<String, dynamic>
      ..remove('outdated_side');
    (report['side_b'] as Map<String, dynamic>).remove('newest_timestamp_ms');
    final read = TopicComparisonReportFile.fromJson(jsonEncode(map)).report;
    expect(read.outdatedSide, isNull);
    expect(read.sideB.newestTimestampMs, isNull);
  });

  test('an analysis report is not a comparison result', () {
    final error = readError(
      '{"kafkalyzer":"topic-analysis-report","version":4,"report":{}}',
    );
    expect(error.kind, TopicAnalysisImportErrorKind.notAnAnalysisFile);
  });

  test('a newer version is rejected with its number', () {
    final map = jsonDecode(write(full)) as Map<String, dynamic>;
    final error = readError(jsonEncode({...map, 'version': 2}));
    expect(error.kind, TopicAnalysisImportErrorKind.unsupportedVersion);
    expect(error.foundVersion, 2);
  });

  test('a truncated or incomplete file is malformed', () {
    final json = write(full);
    final map = jsonDecode(json) as Map<String, dynamic>;
    (map['report'] as Map<String, dynamic>).remove('counts');
    for (final source in [
      json.substring(0, json.length ~/ 2),
      jsonEncode(map),
    ]) {
      expect(readError(source).kind, TopicAnalysisImportErrorKind.malformed);
    }
  });
}
