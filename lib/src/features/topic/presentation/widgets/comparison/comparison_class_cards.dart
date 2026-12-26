import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_labels.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:material_ui/material_ui.dart';

/// Number of keys per class. Selecting a class shows its examples.
class ComparisonClassCards extends StatelessWidget {
  final TopicComparisonReport report;
  final DifferenceClass? selected;
  final ValueChanged<DifferenceClass> onSelected;

  const ComparisonClassCards({
    super.key,
    required this.report,
    required this.selected,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    final l10n = labels.l10n;
    final reasons = report.sequenceReasons;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          _CountCard(
            icon: Icons.check,
            label: l10n.topicCompareClassEqual,
            count: _count(labels, report.counts.equal),
          ),
          for (final value in report.classes)
            _CountCard(
              key: Key('topic_compare_class_${value.name}'),
              icon: labels.classIcon(value),
              label: labels.differenceClass(value),
              count: _count(labels, report.countOf(value)),
              isSelected: value == selected,
              onTap: () => onSelected(value),
              notes: [
                if (report.areMissingKeysUnreliable &&
                    (value == DifferenceClass.onlyInA ||
                        value == DifferenceClass.onlyInB))
                  l10n.topicCompareUnreliable,
                if (value == DifferenceClass.sequenceDiffers)
                  for (final (reason, count) in [
                    (SequenceReason.countDiffers, reasons.countDiffers),
                    (SequenceReason.orderDiffers, reasons.orderDiffers),
                    (
                      SequenceReason.earlierRecordDiffers,
                      reasons.earlierRecordDiffers,
                    ),
                  ])
                    if (count > 0)
                      l10n.topicCompareReasonCountLine(
                        labels.reason(reason),
                        labels.count(count),
                      ),
              ],
            ),
        ],
      ),
    );
  }

  String _count(ComparisonLabels labels, int value) => report.isKeyLimitReached
      ? labels.l10n.topicCompareAtLeast(labels.count(value))
      : labels.count(value);
}

class _CountCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final String count;
  final List<String> notes;
  final bool isSelected;
  final VoidCallback? onTap;

  const _CountCard({
    super.key,
    required this.icon,
    required this.label,
    required this.count,
    this.notes = const [],
    this.isSelected = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      button: onTap != null,
      selected: isSelected,
      child: Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            width: isSelected ? 2 : 1,
            color: isSelected
                ? theme.colorScheme.primary
                : theme.colorScheme.outlineVariant,
          ),
        ),
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 130, maxWidth: 260),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, size: 16),
                      const SizedBox(width: 6),
                      Flexible(child: Text(label)),
                    ],
                  ),
                  Text(count, style: theme.textTheme.headlineSmall),
                  for (final note in notes)
                    Text(note, style: theme.textTheme.bodySmall),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
