import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_labels.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:material_ui/material_ui.dart';

/// Warns that one topic stopped being written long before the other one.
class ComparisonOutdatedBanner extends StatelessWidget {
  final ComparisonSideId outdatedSide;
  final int? newestA;
  final int? newestB;

  /// The outdated side has no record in the compared range at all.
  final bool hasNoRecords;

  const ComparisonOutdatedBanner({
    super.key,
    required this.outdatedSide,
    required this.newestA,
    required this.newestB,
    this.hasNoRecords = false,
  });

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    final l10n = labels.l10n;
    final color = labels.colors.onTertiaryContainer;
    final isA = outdatedSide == ComparisonSideId.a;
    final (older, newer) = isA ? ('A', 'B') : ('B', 'A');
    final (olderTime, newerTime) = isA
        ? (newestA, newestB)
        : (newestB, newestA);
    return Card(
      margin: const EdgeInsets.only(top: 12),
      color: labels.colors.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.warning_amber, color: color, size: 28),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.topicCompareOutdatedTitle,
                    style: Theme.of(
                      context,
                    ).textTheme.titleMedium?.copyWith(color: color),
                  ),
                  const SizedBox(height: 4),
                  if (olderTime != null && newerTime != null)
                    Text(
                      l10n.topicCompareOutdatedTimes(
                        older,
                        labels.time(olderTime),
                        newer,
                        labels.time(newerTime),
                      ),
                      style: TextStyle(color: color),
                    ),
                  Text(
                    hasNoRecords
                        ? l10n.topicCompareOutdatedNoRecords(older, newer)
                        : l10n.topicCompareOutdatedEffect(newer),
                    style: TextStyle(color: color),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
