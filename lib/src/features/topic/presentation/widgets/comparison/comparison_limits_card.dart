import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_labels.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_section.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:material_ui/material_ui.dart';

/// The options used and every limit with its reached state.
class ComparisonLimitsCard extends StatelessWidget {
  final TopicComparisonReport report;

  const ComparisonLimitsCard({super.key, required this.report});

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    final l10n = labels.l10n;
    return ComparisonSection(
      title: l10n.topicCompareLimitsTitle,
      children: [
        Text(
          l10n.topicCompareSettingsUsed(
            report.ignorePaths.isEmpty
                ? l10n.topicCompareNone
                : report.ignorePaths.join(', '),
            report.nullEqualsMissing
                ? l10n.topicCompareYes
                : l10n.topicCompareNo,
          ),
        ),
        const SizedBox(height: 8),
        for (final limit in report.limits)
          Row(
            children: [
              Icon(limit.reached ? Icons.warning_amber : Icons.check, size: 16),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${_name(labels, limit)} – ${limit.reached ? l10n.topicCompareLimitReached : l10n.topicCompareLimitNotReached}',
                ),
              ),
            ],
          ),
      ],
    );
  }

  String _name(ComparisonLabels labels, ComparisonLimit limit) {
    final value = labels.count(limit.limit);
    return switch (limit.kind) {
      ComparisonLimitKind.trackedKeys => labels.l10n.topicCompareLimitKeys(
        value,
      ),
      ComparisonLimitKind.structures => labels.l10n.topicCompareLimitStructures(
        value,
      ),
      ComparisonLimitKind.samplesPerClass =>
        labels.l10n.topicCompareLimitSamples(value),
    };
  }
}
