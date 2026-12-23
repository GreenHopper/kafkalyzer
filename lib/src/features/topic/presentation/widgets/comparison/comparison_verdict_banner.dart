import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_labels.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:material_ui/material_ui.dart';

/// The answer in one sentence, with what was compared and when.
class ComparisonVerdictBanner extends StatelessWidget {
  final TopicComparisonReport report;

  /// Export moment of a result loaded from a file; `null` for a live result.
  final DateTime? importedAt;

  const ComparisonVerdictBanner({
    super.key,
    required this.report,
    this.importedAt,
  });

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    final l10n = labels.l10n;
    final colors = labels.colors;
    final (icon, background, foreground) = switch (report.verdict) {
      // What an aborted comparison found so far is not a finding yet.
      _ when report.cancelled => (
        Icons.hourglass_disabled,
        colors.secondaryContainer,
        colors.onSecondaryContainer,
      ),
      ComparisonVerdict.identical => (
        Icons.check_circle_outline,
        colors.primaryContainer,
        colors.onPrimaryContainer,
      ),
      ComparisonVerdict.samePerKeyOnly ||
      ComparisonVerdict.noDifferencesFound => (
        Icons.info_outline,
        colors.secondaryContainer,
        colors.onSecondaryContainer,
      ),
      ComparisonVerdict.differences => (
        Icons.difference_outlined,
        colors.errorContainer,
        colors.onErrorContainer,
      ),
    };
    final details = [
      for (final (id, side) in report.sides)
        labels.side(id, side.topic, side.clusterName),
      l10n.topicCompareComparedDepth(labels.depth(report.depth)),
      l10n.topicCompareScanStarted(labels.time(report.scanStartedAtMs)),
      if (importedAt case final time?)
        l10n.topicCompareImported(labels.time(time.millisecondsSinceEpoch)),
    ];
    return Card(
      margin: const EdgeInsets.only(top: 12),
      color: background,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: foreground, size: 28),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _verdict(labels),
                    style: Theme.of(
                      context,
                    ).textTheme.titleMedium?.copyWith(color: foreground),
                  ),
                  const SizedBox(height: 4),
                  for (final line in details)
                    Text(line, style: TextStyle(color: foreground)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _verdict(ComparisonLabels labels) {
    final l10n = labels.l10n;
    final equal = labels.count(report.counts.equal);
    if (report.cancelled) return l10n.topicCompareVerdictIncomplete;
    switch (report.verdict) {
      case ComparisonVerdict.identical:
        return report.isSequenceDepth
            ? l10n.topicCompareVerdictIdenticalSequence(equal)
            : l10n.topicCompareVerdictIdenticalLatest(equal);
      case ComparisonVerdict.samePerKeyOnly:
        return l10n.topicCompareVerdictSamePerKey(equal);
      case ComparisonVerdict.noDifferencesFound:
        return l10n.topicCompareVerdictNoDifferences;
      case ComparisonVerdict.differences:
        final differing = report.differingKeys;
        return [
          if (differing > 0)
            l10n.topicCompareVerdictDifferent(
              labels.count(differing),
              labels.count(differing + report.counts.equal),
            ),
          if (report.recordsWithoutKeySame == false)
            l10n.topicCompareVerdictKeylessDiffer,
        ].join(' ');
    }
  }
}
