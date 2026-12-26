import 'package:intl/intl.dart';
import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:kafkalyzer/src/ui/date_format_utils.dart';
import 'package:material_ui/material_ui.dart';

/// Wording, icons and colours shared by the topic comparison widgets.
class ComparisonLabels {
  ComparisonLabels(this.context)
    : l10n = AppLocalizations.of(context)!,
      colors = Theme.of(context).colorScheme;

  final BuildContext context;
  final AppLocalizations l10n;
  final ColorScheme colors;

  String count(int value) =>
      NumberFormat.decimalPattern(l10n.localeName).format(value);

  String time(int epochMs) => DateFormatUtils.formatDateTime(
    context,
    DateTime.fromMillisecondsSinceEpoch(epochMs),
  );

  String side(ComparisonSideId id, String topic, String cluster) =>
      l10n.topicCompareSideLabel(id.name.toUpperCase(), topic, cluster);

  String depth(ComparisonDepth depth) => switch (depth) {
    ComparisonDepth.latestPerKey => l10n.topicCompareDepthLatest,
    ComparisonDepth.sequencePerKey => l10n.topicCompareDepthSequence,
  };

  String reason(SequenceReason reason) => switch (reason) {
    SequenceReason.countDiffers => l10n.topicCompareReasonCount,
    SequenceReason.orderDiffers => l10n.topicCompareReasonOrder,
    SequenceReason.earlierRecordDiffers => l10n.topicCompareReasonEarlier,
  };

  String differenceClass(DifferenceClass value) => switch (value) {
    DifferenceClass.onlyInA => l10n.topicCompareClassOnlyInA,
    DifferenceClass.onlyInB => l10n.topicCompareClassOnlyInB,
    DifferenceClass.structureDiffers => l10n.topicCompareClassStructure,
    DifferenceClass.valueDiffers => l10n.topicCompareClassValue,
    DifferenceClass.sequenceDiffers => l10n.topicCompareClassSequence,
  };

  IconData classIcon(DifferenceClass value) => switch (value) {
    DifferenceClass.onlyInA => Icons.first_page,
    DifferenceClass.onlyInB => Icons.last_page,
    DifferenceClass.structureDiffers => Icons.account_tree_outlined,
    DifferenceClass.valueDiffers => Icons.difference_outlined,
    DifferenceClass.sequenceDiffers => Icons.swap_vert,
  };

  /// Why a sequence comparison may be distorted; `null` when it is not.
  String? compactionWarning(CompactionRisk risk, String side, Duration? lag) =>
      switch (risk) {
        CompactionRisk.notCompacted || CompactionRisk.withinLag => null,
        CompactionRisk.noStartMoment => l10n.topicCompareRiskNoStart(side),
        CompactionRisk.beyondLag => l10n.topicCompareRiskBeyondLag(
          side,
          _lag(lag ?? Duration.zero),
        ),
        CompactionRisk.lagUnknown => l10n.topicCompareRiskLagUnknown(side),
        CompactionRisk.policyUnknown => l10n.topicCompareRiskPolicyUnknown(
          side,
        ),
      };

  String _lag(Duration lag) => lag.inHours > 0
      ? l10n.topicCompareLagHours(count(lag.inHours))
      : l10n.topicCompareLagMinutes(count(lag.inMinutes));
}

/// Derived facts of a report that several widgets need.
extension ComparisonReportFacts on TopicComparisonReport {
  int countOf(DifferenceClass value) => switch (value) {
    DifferenceClass.onlyInA => counts.onlyInA,
    DifferenceClass.onlyInB => counts.onlyInB,
    DifferenceClass.structureDiffers => counts.structureDiffers,
    DifferenceClass.valueDiffers => counts.valueDiffers,
    DifferenceClass.sequenceDiffers => counts.sequenceDiffers,
  };

  int get differingKeys =>
      DifferenceClass.values.fold(0, (sum, value) => sum + countOf(value));

  bool get isSequenceDepth => depth == ComparisonDepth.sequencePerKey;

  /// The classes that can occur in the compared depth.
  List<DifferenceClass> get classes => [
    for (final value in DifferenceClass.values)
      if (value != DifferenceClass.sequenceDiffers || isSequenceDepth) value,
  ];

  /// Every class count is a lower bound.
  bool get isKeyLimitReached =>
      limits.any((l) => l.kind == ComparisonLimitKind.trackedKeys && l.reached);

  /// Keys can appear as missing because a side was not read completely.
  bool get areMissingKeysUnreliable =>
      cancelled || sideA.unreadable.isNotEmpty || sideB.unreadable.isNotEmpty;

  List<(ComparisonSideId, ComparisonSideSummary)> get sides => [
    (ComparisonSideId.a, sideA),
    (ComparisonSideId.b, sideB),
  ];
}
