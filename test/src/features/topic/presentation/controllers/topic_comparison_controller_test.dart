import 'package:flutter_test/flutter_test.dart';
import 'package:kafkalyzer/src/features/topic/data/topic_analysis_report_file.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_view_controllers.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';

import '../../comparison_test_data.dart';

void main() {
  ComparisonHarness harness({
    String? policyA = 'delete',
    String? policyB = 'delete',
  }) => ComparisonHarness(
    policy: {'orders-old': ?policyA, 'orders-new': ?policyB},
    sizes: {'orders-old': 10},
  );

  test('a complete run reports progress and then the result', () async {
    final h = harness();
    final c = h.controller;
    await c.selectSideB(oldTopic, newTopic);
    c.setWindow(const Duration(hours: 24));
    c.setIgnorePaths(['ts', ' ts ', '']);
    await c.compare(oldTopic);

    expect(c.isComparing, isTrue);
    final options = h.request!.options;
    expect(options.ignorePaths, ['ts']);
    expect(
      options.startTimestampMs,
      ComparisonHarness.now
          .subtract(const Duration(hours: 24))
          .millisecondsSinceEpoch,
    );
    expect(h.request!.sideB.topic, 'orders-new');

    h.events.add(
      comparisonProgress(
        ComparisonPhase.reading,
        readA: 5,
        readB: 5,
        totalA: 10,
        totalB: 30,
      ),
    );
    await pumpEventQueue();
    expect(c.progressRatio, 0.25);

    await h.finish(comparisonReport());
    await pumpEventQueue();
    expect(c.isComparing, isFalse);
    expect(c.report!.verdict, ComparisonVerdict.identical);
    expect(h.cancelled, isEmpty);
  });

  test('stopping keeps the stream open for the incomplete result', () async {
    final h = harness();
    final c = h.controller;
    await c.selectSideB(oldTopic, newTopic);
    await c.compare(oldTopic);
    c.stop();
    c.stop();
    expect(h.cancelled, [h.request!.comparisonId]);
    expect(c.isStopping, isTrue);
    expect(c.isComparing, isTrue);

    // The first request may arrive before the native side knows the run.
    h.events.add(comparisonProgress(ComparisonPhase.reading));
    await pumpEventQueue();
    expect(h.cancelled, hasLength(2));

    await h.finish(comparisonReport(cancelled: true));
    await pumpEventQueue();
    expect(c.isComparing, isFalse);
    expect(c.report!.cancelled, isTrue);
  });

  test('a failure names the side and leaves no result', () async {
    final h = harness();
    final c = h.controller;
    await c.selectSideB(oldTopic, newTopic);
    await c.compare(oldTopic);
    h.events.add(
      comparisonProgress(
        ComparisonPhase.finished,
        error: 'not authorized',
        errorSide: ComparisonSideId.b,
      ),
    );
    await pumpEventQueue();
    expect(c.error, 'not authorized');
    expect(c.errorSide, ComparisonSideId.b);
    expect(c.report, isNull);
    expect(c.canStart, isTrue);
  });

  test('the suggested depth follows both cleanup policies', () async {
    for (final (a, b, expected) in [
      ('delete', 'delete', ComparisonDepth.sequencePerKey),
      ('delete', 'compact', ComparisonDepth.latestPerKey),
      ('compact,delete', 'delete', ComparisonDepth.latestPerKey),
      ('delete', null, ComparisonDepth.latestPerKey),
    ]) {
      final c = harness(policyA: a, policyB: b).controller;
      await c.selectSideB(oldTopic, newTopic);
      expect(c.depth, expected, reason: '$a / $b');
    }
  });

  test('the chosen depth wins over the suggestion', () async {
    final c = harness().controller;
    await c.selectSideB(oldTopic, newTopic);
    c.setDepth(ComparisonDepth.latestPerKey);
    expect(c.depth, ComparisonDepth.latestPerKey);
  });

  test('invalid paths and an empty window block the start', () async {
    final c = harness().controller;
    expect(c.canStart, isFalse);
    await c.selectSideB(oldTopic, newTopic);
    expect(c.canStart, isTrue);
    c.setIgnorePaths([r'$']);
    expect(c.invalidIgnorePaths, [r'$']);
    expect(c.canStart, isFalse);
    c.setIgnorePaths([]);
    c.setStart(DateTime(2026, 2));
    c.setEnd(DateTime(2026));
    expect(c.canStart, isFalse);
  });

  test('a size that cannot be estimated is unknown, not zero', () async {
    final c = harness().controller;
    await c.selectSideB(oldTopic, newTopic);
    expect(await c.estimateSizes(oldTopic), (sideA: 10, sideB: null));
  });

  test('a saved result can be loaded and is replaced by a new run', () async {
    final h = harness();
    final c = h.controller;
    await c.selectSideB(oldTopic, newTopic);
    await c.compare(oldTopic);
    expect(await c.importReport(dialogTitle: ''), isFalse);
    await h.finish(comparisonReport());
    await pumpEventQueue();
    await c.exportReport(dialogTitle: '');
    expect(h.exportService.fileContent, isNot(contains('secret')));

    expect(await c.importReport(dialogTitle: ''), isTrue);
    expect(c.isImported, isTrue);

    await c.compare(oldTopic);
    expect(c.isImported, isFalse);
    expect(c.report, isNull);
  });

  test('an invalid file leaves the shown result unchanged', () async {
    final h = harness();
    final c = h.controller;
    await c.selectSideB(oldTopic, newTopic);
    await c.compare(oldTopic);
    await h.finish(comparisonReport());
    await pumpEventQueue();
    final shown = c.report;
    h.exportService.fileContent = '{"kafkalyzer":"other"}';
    await expectLater(
      c.importReport(dialogTitle: ''),
      throwsA(isA<TopicAnalysisImportError>()),
    );
    expect(c.report, same(shown));
  });

  test('disposing stops a running comparison', () async {
    final h = harness();
    await h.controller.selectSideB(oldTopic, newTopic);
    await h.controller.compare(oldTopic);
    h.controller.dispose();
    expect(h.cancelled, hasLength(1));
    expect(h.events.hasListener, isFalse);
  });

  test('a running comparison counts as operation until released', () async {
    final harness = ComparisonHarness();
    final registry = TopicViewControllerRegistry(
      createComparison: () => harness.controller,
    );
    final first = registry.comparison('tab');
    expect(registry.comparison('tab'), same(first));
    expect(registry.hasRunningOperations(['tab']), isFalse);
    await first.selectSideB(oldTopic, newTopic);
    await first.compare(oldTopic);
    expect(registry.hasRunningOperations(['tab']), isTrue);
    registry.release(['tab']);
    expect(registry.hasRunningOperations(['tab']), isFalse);
    expect(harness.cancelled, hasLength(1));
  });
}
