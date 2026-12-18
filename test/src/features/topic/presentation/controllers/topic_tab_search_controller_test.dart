import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kafkalyzer/src/features/search/models/topic_scan_mode.dart';
import 'package:kafkalyzer/src/features/search/presentation/controllers/filter_expression_editing_controller.dart';
import 'package:kafkalyzer/src/features/search/presentation/controllers/multi_search_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_tab_search_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/topic_detail_header.dart';
import 'package:kafkalyzer/src/rust/api/filter_expr.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';

FilterParseResultDto _okParse({required String input}) => FilterParseResultDto(
  ok: true,
  nodes: [
    FilterNodeDto(
      kind: FilterNodeKind.cond,
      children: Uint32List(0),
      condition: const FilterConditionDto(
        fieldKind: FilterFieldKind.key,
        op: FilterOpDto.exists,
        listItems: [],
      ),
    ),
  ],
);

String _okFormat({required List<FilterNodeDto> nodes}) => 'key == "6441MRT"';

void main() {
  group('TopicTabSearchController', () {
    test('copySearchConfigFrom copies all fetch fields independently', () {
      final source = TopicTabSearchController(
        defaultResultLimit: 200,
        parseFilterExpressionFn: _okParse,
        formatFilterExpressionFn: _okFormat,
      );
      final target = TopicTabSearchController(
        defaultResultLimit: 200,
        parseFilterExpressionFn: _okParse,
        formatFilterExpressionFn: _okFormat,
      );
      addTearDown(() {
        source.dispose();
        target.dispose();
      });

      source.setScanMode(TopicScanMode.offsetEarliest);
      source.filterController.text = '6441MRT';
      source.fieldController.text = 'order.id';
      source.filterExpressionController.setText('key == "6441MRT"');
      source.filterExpressionController.validateNow(notify: false);
      source.filterExpressionController.switchMode(
        FilterExpressionMode.builder,
      );
      source.setFilterType(FilterType.exact);
      source.setSearchScope(SearchScope.key);
      source.setLimitResults(false);
      source.maxResultsController.text = '500';
      source.partitionController.text = '3';
      source.setFastTraceEnabled(true);
      source.setStartStrategy(MultiSearchStartStrategy.customOffset);
      source.startOffsetController.text = '100';
      source.startTimestampController.text = '2026-01-01T00:00:00Z';
      source.setEndStrategy(MultiSearchEndStrategy.customTimestamp);
      source.endOffsetController.text = '999';
      source.endTimestampController.text = '2026-01-02T00:00:00Z';

      // Sub-view & in-memory quick filter MUST NOT be copied on duplicate.
      source.setViewMode(TopicViewMode.analysis);
      source.setInMemorySearchPhrase('in-mem-term');
      source.setShowNonMatches(true);

      target.copySearchConfigFrom(source);

      expect(target.scanMode, TopicScanMode.offsetEarliest);
      expect(target.filterController.text, '6441MRT');
      expect(target.fieldController.text, 'order.id');
      expect(target.filterExpressionController.text, 'key == "6441MRT"');
      expect(
        target.filterExpressionController.mode,
        FilterExpressionMode.builder,
      );
      expect(target.filterType, FilterType.exact);
      expect(target.searchScope, SearchScope.key);
      expect(target.limitResults, isFalse);
      expect(target.maxResultsController.text, '500');
      expect(target.partitionController.text, '3');
      expect(target.fastTraceEnabled, isTrue);
      expect(target.startStrategy, MultiSearchStartStrategy.customOffset);
      expect(target.startOffsetController.text, '100');
      expect(target.startTimestampController.text, '2026-01-01T00:00:00Z');
      expect(target.endStrategy, MultiSearchEndStrategy.customTimestamp);
      expect(target.endOffsetController.text, '999');
      expect(target.endTimestampController.text, '2026-01-02T00:00:00Z');

      // Excluded from duplication copy.
      expect(target.viewMode, TopicViewMode.messages);
      expect(target.inMemorySearchPhrase, isEmpty);
      expect(target.showNonMatches, isFalse);

      // Controllers are independent: mutating target does not mutate source.
      target.filterController.text = 'OTHER';
      target.setFilterType(FilterType.regex);
      target.partitionController.text = '9';
      expect(source.filterController.text, '6441MRT');
      expect(source.filterType, FilterType.exact);
      expect(source.partitionController.text, '3');
    });

    test('resetToDefaults restores default fetch search controls', () {
      final controller = TopicTabSearchController(
        defaultResultLimit: 200,
        parseFilterExpressionFn: _okParse,
        formatFilterExpressionFn: _okFormat,
      );
      addTearDown(controller.dispose);

      controller.setScanMode(TopicScanMode.timeRange);
      controller.filterController.text = 'abc';
      controller.fieldController.text = 'f';
      controller.filterExpressionController.setText('key == "abc"');
      controller.filterExpressionController.validateNow(notify: false);
      controller.setFilterType(FilterType.regex);
      controller.setSearchScope(SearchScope.value);
      controller.setLimitResults(false);
      controller.maxResultsController.text = '1000';
      controller.partitionController.text = '2';
      controller.setFastTraceEnabled(true);
      controller.setStartStrategy(MultiSearchStartStrategy.earliest);
      controller.startOffsetController.text = '0';
      controller.endTimestampController.text = '2026-01-02T00:00:00Z';

      controller.resetToDefaults(defaultResultLimit: 250);

      expect(controller.scanMode, TopicScanMode.latestN);
      expect(controller.filterController.text, isEmpty);
      expect(controller.fieldController.text, isEmpty);
      expect(controller.filterExpressionController.text, isEmpty);
      expect(controller.filterType, FilterType.contains);
      expect(controller.searchScope, SearchScope.both);
      expect(controller.limitResults, isTrue);
      expect(controller.maxResultsController.text, '250');
      expect(controller.partitionController.text, isEmpty);
      expect(controller.fastTraceEnabled, isFalse);
      expect(controller.startStrategy, MultiSearchStartStrategy.latest);
      expect(controller.endStrategy, MultiSearchEndStrategy.latest);
      expect(controller.startOffsetController.text, isEmpty);
      expect(controller.endTimestampController.text, isEmpty);
    });

    test('updating maxResultsController notifies listeners', () {
      final controller = TopicTabSearchController(defaultResultLimit: 200);
      addTearDown(controller.dispose);

      var notifications = 0;
      controller.addListener(() => notifications++);

      controller.maxResultsController.text = '500';
      expect(notifications, 1);
    });
  });
}
