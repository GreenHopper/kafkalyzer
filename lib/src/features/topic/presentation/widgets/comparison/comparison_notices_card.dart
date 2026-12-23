import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_labels.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_notice.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_section.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:material_ui/material_ui.dart';

/// Everything that limits what the result says. Empty when nothing does.
class ComparisonNoticesCard extends StatelessWidget {
  final TopicComparisonReport report;

  /// Uses the given moment as start of the next run; `null` hides the action.
  final ValueChanged<DateTime>? onUseStart;

  const ComparisonNoticesCard({
    super.key,
    required this.report,
    this.onUseStart,
  });

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    final notices = [
      ..._incomplete(labels),
      for (final (id, side) in report.sides)
        ..._side(labels, id.name.toUpperCase(), side),
      ?_oldest(labels),
    ];
    if (notices.isEmpty) return const SizedBox.shrink();
    return ComparisonSection(
      title: labels.l10n.topicCompareNoticesTitle,
      children: notices,
    );
  }

  Iterable<Widget> _incomplete(ComparisonLabels labels) sync* {
    final l10n = labels.l10n;
    if (report.cancelled) {
      yield ComparisonNotice(text: l10n.topicCompareNoticeCancelled);
    }
    if (report.isKeyLimitReached) {
      final limit = report.limits.firstWhere(
        (l) => l.kind == ComparisonLimitKind.trackedKeys,
      );
      yield ComparisonNotice(
        text: l10n.topicCompareNoticeKeyLimit(
          labels.count(limit.limit),
          labels.count(report.sideA.untrackedRecords),
          labels.count(report.sideB.untrackedRecords),
        ),
      );
    }
    final start = report.startTimestampMs;
    final end = report.endTimestampMs;
    if (start != null || end != null) {
      yield ComparisonNotice(
        isWarning: false,
        text: l10n.topicCompareNoticeWindow(
          start == null ? l10n.topicCompareWindowOpenStart : labels.time(start),
          end == null ? l10n.topicCompareWindowOpenEnd : labels.time(end),
        ),
      );
    }
  }

  Iterable<Widget> _side(
    ComparisonLabels labels,
    String name,
    ComparisonSideSummary side,
  ) sync* {
    final l10n = labels.l10n;
    for (final partition in side.unreadable) {
      yield ComparisonNotice(
        text: l10n.topicCompareNoticeUnreadable(
          name,
          '${partition.partition}',
          partition.reason,
        ),
      );
    }
    if (side.undecodedValues > 0) {
      yield ComparisonNotice(
        text: l10n.topicCompareNoticeUndecodedValues(
          name,
          labels.count(side.undecodedValues),
        ),
      );
    }
    if (side.undecodedKeys > 0) {
      yield ComparisonNotice(
        text: l10n.topicCompareNoticeUndecodedKeys(
          name,
          labels.count(side.undecodedKeys),
        ),
      );
    }
    if (!report.isSequenceDepth) {
      if (side.recordsWithoutKey > 0) {
        yield ComparisonNotice(
          text: l10n.topicCompareNoticeKeyless(
            name,
            labels.count(side.recordsWithoutKey),
          ),
        );
      }
      return;
    }
    if (side.orderNotVerifiableKeys > 0) {
      yield ComparisonNotice(
        text: l10n.topicCompareNoticeOrderUnknown(
          name,
          labels.count(side.orderNotVerifiableKeys),
        ),
      );
    }
    final lag = side.minCompactionLagMs;
    final warning = labels.compactionWarning(
      side.compactionRisk,
      name,
      lag == null ? null : Duration(milliseconds: lag),
    );
    if (warning != null) {
      yield ComparisonNotice(text: warning);
    } else if (side.compactionRisk == CompactionRisk.withinLag) {
      yield ComparisonNotice(
        text: l10n.topicCompareNoticeWithinLag(name),
        isWarning: false,
      );
    }
  }

  Widget? _oldest(ComparisonLabels labels) {
    final a = report.sideA.oldestTimestampMs;
    final b = report.sideB.oldestTimestampMs;
    if (!report.isSequenceDepth || a == null || b == null || a == b) {
      return null;
    }
    final later = a > b ? a : b;
    final l10n = labels.l10n;
    return ComparisonNotice(
      isWarning: false,
      text: l10n.topicCompareNoticeOldest(labels.time(a), labels.time(b)),
      actionLabel: onUseStart == null
          ? null
          : l10n.topicCompareUseCommonStart(labels.time(later)),
      onAction: onUseStart == null
          ? null
          : () => onUseStart!(DateTime.fromMillisecondsSinceEpoch(later)),
    );
  }
}
