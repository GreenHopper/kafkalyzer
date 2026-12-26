import 'package:flutter_test/flutter_test.dart';
import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'package:kafkalyzer/src/dependency_injection.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/topic_comparison_view.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:kafkalyzer/src/services/file_opener_service.dart';
import 'package:material_ui/material_ui.dart';

import '../../../comparison_test_data.dart';

void main() {
  final opened = <(int, int)>[];
  final keys = <(String, int)>[];

  setUp(() {
    opened.clear();
    keys.clear();
  });

  Future<void> pump(
    WidgetTester tester,
    ComparisonHarness h, {
    String topic = 'orders-old',
    int threshold = 1000,
    Locale locale = const Locale('en'),
  }) async {
    tester.view.physicalSize = const Size(1400, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: TopicComparisonView(
            profile: oldTopic.profile,
            topicName: topic,
            controller: h.controller,
            onOpenMessage: (p, o) => opened.add((p, o)),
            onShowKeyRecords: (k, n) => keys.add((k, n)),
            confirmThresholdProvider: () async => threshold,
          ),
        ),
      ),
    );
    await tester.pump();
  }

  ComparisonHarness ready({
    String policy = 'delete',
    int? lagMs,
    Map<String, int> sizes = const {'orders-old': 10, 'orders-new': 10},
  }) => ComparisonHarness(
    policy: {'orders-old': policy, 'orders-new': policy},
    lagMs: lagMs,
    sizes: sizes,
  );

  /// Shows [report] as the result of a finished run.
  Future<ComparisonHarness> showResult(
    WidgetTester tester,
    TopicComparisonReport report, {
    String topic = 'orders-old',
  }) async {
    final h = ready();
    await h.controller.selectSideB(oldTopic, newTopic);
    await h.controller.compare(oldTopic);
    h.events.add(comparisonProgress(ComparisonPhase.finished, report: report));
    await tester.idle();
    await pump(tester, h, topic: topic);
    return h;
  }

  FilledButton startButton(WidgetTester tester) =>
      tester.widget(find.byKey(const Key('topic_compare_start')));

  group('setup', () {
    testWidgets('explains the mode before a topic is chosen', (tester) async {
      await pump(tester, ready());
      expect(find.text('Do two topics hold the same content?'), findsOneWidget);
      expect(find.text('Choose topic to compare with'), findsOneWidget);
      expect(find.text('Load saved result'), findsOneWidget);
    });

    testWidgets('is available in German', (tester) async {
      await pump(tester, ready(), locale: const Locale('de'));
      expect(find.text('Vergleichs-Topic auswählen'), findsOneWidget);
    });

    testWidgets('shows both sides and the suggested depth', (tester) async {
      final h = ready();
      await h.controller.selectSideB(oldTopic, newTopic);
      await pump(tester, h);
      expect(find.text('A: orders-old (prod)'), findsOneWidget);
      expect(find.text('B: orders-new (prod)'), findsOneWidget);
      final group = tester.widget<RadioGroup<ComparisonDepth>>(
        find.byType(RadioGroup<ComparisonDepth>),
      );
      expect(group.groupValue, ComparisonDepth.sequencePerKey);
    });

    testWidgets('an invalid ignored path disables the start', (tester) async {
      final h = ready();
      await h.controller.selectSideB(oldTopic, newTopic);
      await pump(tester, h);
      expect(startButton(tester).onPressed, isNotNull);
      await tester.tap(find.text('Options'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('topic_compare_ignore_paths')),
        'ts\n\$',
      );
      await tester.pump();
      expect(find.text(r'Not a valid field path: $'), findsOneWidget);
      expect(startButton(tester).onPressed, isNull);
    });

    testWidgets('a preset sets the start moment', (tester) async {
      final h = ready();
      await h.controller.selectSideB(oldTopic, newTopic);
      await pump(tester, h);
      await tester.tap(find.text('Last 24 hours'));
      await tester.pump();
      expect(
        h.controller.effectiveStart,
        ComparisonHarness.now.subtract(const Duration(hours: 24)),
      );
    });

    testWidgets('an unreadable date disables the start', (tester) async {
      final h = ready();
      await h.controller.selectSideB(oldTopic, newTopic);
      await pump(tester, h);
      await tester.tap(find.text('Custom'));
      await tester.pump();
      await tester.enterText(find.widgetWithText(TextField, 'From'), 'soon');
      await tester.pump();
      expect(find.text('Not a valid date and time.'), findsOneWidget);
      expect(startButton(tester).onPressed, isNull);
    });

    testWidgets('warns about compaction until the window avoids it', (
      tester,
    ) async {
      final h = ready(
        policy: 'compact',
        lagMs: const Duration(hours: 48).inMilliseconds,
      );
      await h.controller.selectSideB(oldTopic, newTopic);
      await pump(tester, h);
      expect(find.textContaining('is compacted'), findsNothing);
      await tester.tap(
        find.byKey(const Key('topic_compare_depth_sequencePerKey')),
      );
      await tester.pump();
      expect(find.textContaining('is compacted'), findsNWidgets(2));
      await tester.tap(find.text('Compare the last 24 hours only').first);
      await tester.pump();
      expect(h.controller.window, const Duration(hours: 24));
      expect(find.textContaining('is compacted'), findsNothing);
    });
  });

  group('topics at different points in time', () {
    const title = 'These topics are not at the same point in time';

    ComparisonHarness withNewest(Map<String, DateTime> newest) =>
        ComparisonHarness(
          policy: const {'orders-old': 'delete', 'orders-new': 'delete'},
          newest: newest,
        );

    testWidgets('warns before the start but does not block it', (tester) async {
      final h = withNewest({
        'orders-old': ComparisonHarness.now,
        'orders-new': DateTime(2025, 7, 3),
      });
      await h.controller.selectSideB(oldTopic, newTopic);
      await pump(tester, h);
      expect(find.text(title), findsOneWidget);
      expect(find.textContaining('Newest record: B from'), findsOneWidget);
      expect(startButton(tester).onPressed, isNotNull);

      // Up to that moment both topics can be complete.
      h.controller.setEnd(DateTime(2025, 7, 3));
      await tester.pump();
      expect(find.text(title), findsNothing);
    });

    testWidgets('an uncertain newest record is no reason to warn', (
      tester,
    ) async {
      final h = withNewest({'orders-old': DateTime(2025, 7, 3)});
      await h.controller.selectSideB(oldTopic, newTopic);
      await pump(tester, h);
      expect(h.controller.newestB, isNull);
      expect(find.text(title), findsNothing);
    });

    testWidgets('the result explains a side without records', (tester) async {
      await showResult(
        tester,
        comparisonReport(
          verdict: ComparisonVerdict.differences,
          outdatedSide: ComparisonSideId.b,
          sideA: comparisonSide('orders-old', newestTimestampMs: 1790000000000),
          sideB: comparisonSide(
            'orders-new',
            recordsRead: 0,
            newestTimestampMs: 1780000000000,
          ),
        ),
      );
      expect(find.text(title), findsOneWidget);
      expect(
        find.textContaining('B has no records in the compared range'),
        findsOneWidget,
      );
      expect(
        tester.getTopLeft(find.text(title)).dy,
        lessThan(tester.getTopLeft(find.textContaining('Compared:')).dy),
      );
    });
  });

  group('running', () {
    testWidgets('a large comparison asks first', (tester) async {
      final h = ready();
      await h.controller.selectSideB(oldTopic, newTopic);
      await pump(tester, h, threshold: 19);
      await tester.tap(find.byKey(const Key('topic_compare_start')));
      await tester.pumpAndSettle();
      expect(find.text('A: about 10 records'), findsOneWidget);
      expect(h.request, isNull);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(h.request, isNull);
    });

    testWidgets('an unknown size is shown as unknown', (tester) async {
      final h = ready(sizes: const {'orders-old': 10});
      await h.controller.selectSideB(oldTopic, newTopic);
      await pump(tester, h);
      await tester.tap(find.byKey(const Key('topic_compare_start')));
      await tester.pumpAndSettle();
      expect(find.text('B: size unknown'), findsOneWidget);
    });

    testWidgets('shows progress per side and can be stopped', (tester) async {
      final h = ready();
      await h.controller.selectSideB(oldTopic, newTopic);
      await pump(tester, h);
      await tester.tap(find.byKey(const Key('topic_compare_start')));
      await tester.pump();
      await tester.pump();
      h.events.add(
        comparisonProgress(ComparisonPhase.reading, readA: 1200, totalA: 5000),
      );
      await tester.pump();
      expect(find.text('Reading both topics…'), findsOneWidget);
      expect(find.text('A: 1,200 of about 5,000 records read'), findsOneWidget);
      expect(find.text('B: 0 records read'), findsOneWidget);
      final load = tester.widget<OutlinedButton>(
        find.byKey(const Key('topic_compare_load')),
      );
      expect(load.onPressed, isNull);
      await tester.tap(find.byKey(const Key('topic_compare_stop')));
      await tester.pump();
      expect(h.cancelled, isNotEmpty);
      expect(find.text('Stopping…'), findsOneWidget);
    });

    testWidgets('an error names the side', (tester) async {
      final h = ready();
      await h.controller.selectSideB(oldTopic, newTopic);
      await h.controller.compare(oldTopic);
      h.events.add(
        comparisonProgress(
          ComparisonPhase.finished,
          error: 'not authorized',
          errorSide: ComparisonSideId.b,
        ),
      );
      await tester.idle();
      await pump(tester, h);
      expect(
        find.text('The comparison failed at B: orders-new (prod).'),
        findsOneWidget,
      );
      expect(find.text('not authorized'), findsOneWidget);
    });
  });

  group('result', () {
    testWidgets('identical', (tester) async {
      await showResult(tester, comparisonReport());
      expect(
        find.text('Identical: all 5 keys have the same latest value.'),
        findsOneWidget,
      );
      expect(find.text('What to know about this result'), findsNothing);
      expect(
        find.text('Both sides use the same fields with the same types.'),
        findsOneWidget,
      );
      expect(
        find.text('Compared keys: 2,000,000 – not reached'),
        findsOneWidget,
      );
    });

    testWidgets('differences in a stopped comparison are no finding', (
      tester,
    ) async {
      await showResult(
        tester,
        comparisonReport(
          verdict: ComparisonVerdict.differences,
          cancelled: true,
          counts: const ClassCounts(
            equal: 0,
            onlyInA: 0,
            onlyInB: 35009,
            structureDiffers: 0,
            valueDiffers: 0,
            sequenceDiffers: 0,
          ),
        ),
      );
      expect(find.textContaining('Incomplete:'), findsOneWidget);
      expect(find.textContaining('keys differ'), findsNothing);
      expect(find.byIcon(Icons.hourglass_disabled), findsOneWidget);
    });

    testWidgets('no differences in a stopped comparison', (tester) async {
      await showResult(
        tester,
        comparisonReport(
          verdict: ComparisonVerdict.noDifferencesFound,
          cancelled: true,
        ),
      );
      expect(find.textContaining('Incomplete:'), findsOneWidget);
      expect(find.textContaining('was stopped before'), findsOneWidget);
      expect(find.text('unreliable'), findsNWidgets(2));
    });

    testWidgets('key limit, undecoded values and unreadable partition', (
      tester,
    ) async {
      await showResult(
        tester,
        comparisonReport(
          verdict: ComparisonVerdict.noDifferencesFound,
          keyLimitReached: true,
          sideA: comparisonSide(
            'orders-old',
            untrackedRecords: 12,
            recordsWithoutKey: 4,
          ),
          sideB: comparisonSide(
            'orders-new',
            undecodedValues: 7,
            unreadable: const [
              UnreadablePartition(partition: 3, reason: 'denied'),
            ],
          ),
        ),
      );
      expect(find.text('at least 5'), findsOneWidget);
      expect(
        find.textContaining('Not compared: 12 records in A, 0 in B'),
        findsOneWidget,
      );
      expect(
        find.textContaining('B: 7 values could not be decoded'),
        findsOneWidget,
      );
      expect(
        find.text('B, partition 3 could not be read: denied'),
        findsOneWidget,
      );
      expect(
        find.text('A: 4 records without key, not compared'),
        findsOneWidget,
      );
    });

    testWidgets('structure and frequent fields can be ignored', (tester) async {
      final h = await showResult(
        tester,
        comparisonReport(
          verdict: ComparisonVerdict.differences,
          counts: const ClassCounts(
            equal: 5,
            onlyInA: 0,
            onlyInB: 0,
            structureDiffers: 1,
            valueDiffers: 0,
            sequenceDiffers: 0,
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
          samples: [comparisonSample(DifferenceClass.structureDiffers)],
          frequentFields: const [FrequentField(path: 'price', samples: 1)],
        ),
      );
      expect(find.text('1 of 6 keys differ.'), findsOneWidget);
      expect(find.text('Only in A, in 3 keys'), findsOneWidget);
      expect(find.text('1 of 1 examples'), findsOneWidget);
      await tester.tap(find.byTooltip('Ignore price in the next run'));
      await tester.pump();
      expect(h.controller.ignorePaths, ['price']);
      expect(h.controller.report, isNotNull);
    });

    testWidgets('sequence reasons, partitions, keyless and retention', (
      tester,
    ) async {
      final h = await showResult(
        tester,
        comparisonReport(
          verdict: ComparisonVerdict.differences,
          depth: ComparisonDepth.sequencePerKey,
          counts: const ClassCounts(
            equal: 5,
            onlyInA: 0,
            onlyInB: 0,
            structureDiffers: 0,
            valueDiffers: 0,
            sequenceDiffers: 1,
          ),
          reasons: const SequenceReasonCounts(
            countDiffers: 0,
            orderDiffers: 1,
            earlierRecordDiffers: 0,
          ),
          sideA: comparisonSide(
            'orders-old',
            recordsWithoutKey: 500,
            oldestTimestampMs: 1000000,
          ),
          sideB: comparisonSide(
            'orders-new',
            recordsWithoutKey: 499,
            oldestTimestampMs: 9000000,
            compactionRisk: CompactionRisk.beyondLag,
            minCompactionLagMs: const Duration(hours: 6).inMilliseconds,
          ),
          recordsWithoutKeySame: false,
          partitions: const [
            PartitionSequence(
              partition: 0,
              result: PartitionSequenceResult.same,
              recordsA: 4,
              recordsB: 4,
            ),
            PartitionSequence(
              partition: 1,
              result: PartitionSequenceResult.differs,
              recordsA: 4,
              recordsB: 5,
            ),
            PartitionSequence(
              partition: 2,
              result: PartitionSequenceResult.unknown,
              recordsA: 0,
              recordsB: 0,
            ),
          ],
        ),
      );
      expect(find.text('Same records, different order: 1'), findsOneWidget);
      expect(
        find.text('Partition 0: same sequence, 4 records'),
        findsOneWidget,
      );
      expect(
        find.text('Partition 1: sequence differs, 4 records in A, 5 in B'),
        findsOneWidget,
      );
      expect(find.text('Partition 2: unknown, not fully read'), findsOneWidget);
      expect(
        find.text('Records without key differ: 500 in A, 499 in B'),
        findsOneWidget,
      );
      expect(find.textContaining('B may compact records after 6 h'), findsOne);
      await tester.tap(find.textContaining('Compare from'));
      await tester.pump();
      expect(h.controller.start, DateTime.fromMillisecondsSinceEpoch(9000000));
    });

    testWidgets('different partition counts are not a difference', (
      tester,
    ) async {
      await showResult(
        tester,
        comparisonReport(
          depth: ComparisonDepth.sequencePerKey,
          sideA: comparisonSide('orders-old', partitionCount: 6),
          sideB: comparisonSide('orders-new', partitionCount: 12),
          recordsWithoutKeySame: true,
        ),
      );
      expect(
        find.text('Not checked: A has 6 partitions, B has 12.'),
        findsOneWidget,
      );
      expect(find.textContaining('Identical'), findsOneWidget);
    });
  });

  group('samples', () {
    TopicComparisonReport withSamples(List<ComparisonSample> samples) =>
        comparisonReport(
          verdict: ComparisonVerdict.differences,
          depth: ComparisonDepth.sequencePerKey,
          counts: const ClassCounts(
            equal: 5,
            onlyInA: 25000,
            onlyInB: 0,
            structureDiffers: 0,
            valueDiffers: 1,
            sequenceDiffers: 1,
          ),
          samples: samples,
        );

    Future<void> open(WidgetTester tester, DifferenceClass value) async {
      await tester.tap(find.byKey(Key('topic_compare_class_${value.name}')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('key-1'));
      await tester.pumpAndSettle();
    }

    testWidgets('value difference shows both values', (tester) async {
      await showResult(
        tester,
        withSamples([
          comparisonSample(
            DifferenceClass.valueDiffers,
            recordA: sampleRecord(),
            recordB: sampleRecord(offset: 9),
            differences: const [
              FieldDifference(
                path: 'status',
                kind: FieldDifferenceKind.changed,
                valueA: '"OPEN"',
                valueB: '"CLOSED"',
              ),
            ],
          ),
        ]),
      );
      await open(tester, DifferenceClass.valueDiffers);
      expect(find.textContaining('OPEN', findRichText: true), findsWidgets);
      expect(find.textContaining('CLOSED', findRichText: true), findsWidgets);
      expect(find.textContaining('B: partition 3, offset 9'), findsOneWidget);
      await tester.tap(find.text('Open message'));
      expect(opened, [(3, 7)]);
    });

    testWidgets('missing key shows its value and the total', (tester) async {
      await showResult(
        tester,
        withSamples([
          comparisonSample(
            DifferenceClass.onlyInA,
            recordA: sampleRecord(preview: 'plain value'),
          ),
        ]),
      );
      expect(find.text('1 of 25,000'), findsOneWidget);
      await open(tester, DifferenceClass.onlyInA);
      expect(
        find.textContaining('plain value', findRichText: true),
        findsWidgets,
      );
      await tester.tap(find.byKey(const Key('topic_compare_class_onlyInB')));
      await tester.pumpAndSettle();
      expect(find.text('There are no keys in this group.'), findsOneWidget);
    });

    testWidgets('sequence difference lists the records of the key', (
      tester,
    ) async {
      await showResult(
        tester,
        withSamples([
          comparisonSample(
            DifferenceClass.sequenceDiffers,
            reason: SequenceReason.countDiffers,
            recordA: sampleRecord(),
            recordB: sampleRecord(),
          ),
        ]),
      );
      await open(tester, DifferenceClass.sequenceDiffers);
      expect(find.text('Record count differs'), findsOneWidget);
      await tester.tap(find.text('Show records of this key'));
      expect(keys, [('key-1', 2)]);
    });

    testWidgets('a removed record keeps its location', (tester) async {
      await showResult(
        tester,
        withSamples([
          comparisonSample(
            DifferenceClass.onlyInA,
            recordA: sampleRecord(state: SampleRecordState.gone),
          ),
        ]),
      );
      await open(tester, DifferenceClass.onlyInA);
      expect(find.textContaining('A: partition 3, offset 7'), findsOneWidget);
      expect(find.textContaining('no longer available'), findsOneWidget);
    });

    testWidgets('records of another topic cannot be opened', (tester) async {
      await showResult(
        tester,
        withSamples([
          comparisonSample(
            DifferenceClass.sequenceDiffers,
            recordA: sampleRecord(),
          ),
        ]),
        topic: 'unrelated',
      );
      await open(tester, DifferenceClass.sequenceDiffers);
      await tester.tap(find.text('Open message'));
      await tester.tap(find.text('Show records of this key'));
      expect(opened, isEmpty);
      expect(keys, isEmpty);
      expect(find.byTooltip('Copy location'), findsOneWidget);
    });
  });

  group('files', () {
    testWidgets('saving and loading report success', (tester) async {
      getIt.registerSingleton(FileOpenerService());
      final h = await showResult(tester, comparisonReport());
      await tester.tap(find.byKey(const Key('topic_compare_save')));
      await tester.pump();
      expect(find.text('Comparison result saved'), findsOneWidget);
      ScaffoldMessenger.of(
        tester.element(find.byType(TopicComparisonView)),
      ).clearSnackBars();
      await tester.tap(find.byKey(const Key('topic_compare_load')));
      await tester.pump();
      await tester.pump();
      expect(h.controller.isImported, isTrue);
      expect(find.textContaining('Loaded from a file'), findsOneWidget);
    });

    testWidgets('a failed save keeps the result', (tester) async {
      final h = await showResult(tester, comparisonReport());
      h.exportService.saveError = 'disk full';
      await tester.tap(find.byKey(const Key('topic_compare_save')));
      await tester.pump();
      expect(
        find.text('The result could not be saved: disk full'),
        findsOneWidget,
      );
      expect(h.controller.report, isNotNull);
    });

    for (final (content, message) in [
      (
        '{"kafkalyzer":"topic-analysis-report"}',
        'That file is not a comparison result.',
      ),
      (
        '{"kafkalyzer":"topic-comparison-report","version":9}',
        'This comparison result uses an unsupported version (9).',
      ),
      ('{"kafk', 'This comparison result is damaged and could not be read.'),
    ]) {
      testWidgets('rejected: $message', (tester) async {
        final h = ready()..exportService.fileContent = content;
        await pump(tester, h);
        await tester.tap(find.text('Load saved result'));
        await tester.pump();
        expect(find.text(message), findsOneWidget);
      });
    }
  });
}
