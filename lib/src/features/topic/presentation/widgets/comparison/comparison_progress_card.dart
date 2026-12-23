import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_comparison_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_labels.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:material_ui/material_ui.dart';

/// Phase, records read per side and the stop action of a running comparison.
class ComparisonProgressCard extends StatelessWidget {
  final TopicComparisonController controller;

  const ComparisonProgressCard({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    final l10n = labels.l10n;
    final progress = controller.progress;
    final isReading = progress?.phase == ComparisonPhase.reading;
    final phase = switch (progress?.phase) {
      ComparisonPhase.reading => l10n.topicComparePhaseReading,
      ComparisonPhase.loadingSamples => l10n.topicComparePhaseSamples,
      _ => l10n.topicComparePhasePreparing,
    };
    return Card(
      margin: const EdgeInsets.only(top: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    phase,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                FilledButton.tonalIcon(
                  key: const Key('topic_compare_stop'),
                  onPressed: controller.isStopping ? null : controller.stop,
                  icon: const Icon(Icons.stop_rounded),
                  label: Text(
                    controller.isStopping
                        ? l10n.topicCompareStopping
                        : l10n.topicCompareStop,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            LinearProgressIndicator(
              value: isReading ? controller.progressRatio : null,
              semanticsLabel: phase,
            ),
            if (progress != null) ...[
              const SizedBox(height: 8),
              Text(_side(labels, 'A', progress.sideA)),
              Text(_side(labels, 'B', progress.sideB)),
            ],
          ],
        ),
      ),
    );
  }

  String _side(
    ComparisonLabels labels,
    String side,
    ComparisonSideProgress progress,
  ) {
    final read = labels.count(progress.recordsRead);
    final total = progress.estimatedTotal;
    return total == null
        ? labels.l10n.topicCompareSideProgressUnknown(side, read)
        : labels.l10n.topicCompareSideProgress(side, read, labels.count(total));
  }
}
