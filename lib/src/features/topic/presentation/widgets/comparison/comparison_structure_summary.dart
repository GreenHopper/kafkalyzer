import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_labels.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_notice.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_section.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:material_ui/material_ui.dart';

/// Fields that differ in structure, and fields that differ most often.
class ComparisonStructureSummary extends StatelessWidget {
  final TopicComparisonReport report;
  final ValueChanged<String> onIgnoreField;

  const ComparisonStructureSummary({
    super.key,
    required this.report,
    required this.onIgnoreField,
  });

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    final l10n = labels.l10n;
    final structure = report.structure;
    final total = labels.count(report.comparedSamples);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ComparisonSection(
          title: l10n.topicCompareStructureTitle,
          children: [
            if (structure.fields.isEmpty) Text(_emptyText(labels)),
            for (final field in structure.fields)
              _FieldRow(
                path: field.path,
                description: _describe(labels, field),
                onIgnore: onIgnoreField,
              ),
            if (structure.total > structure.fields.length)
              Text(
                l10n.topicCompareStructureMore(
                  labels.count(structure.fields.length),
                  labels.count(structure.total),
                ),
              ),
            if (!structure.complete)
              ComparisonNotice(text: l10n.topicCompareStructureIncomplete),
          ],
        ),
        if (report.frequentFields.isNotEmpty)
          ComparisonSection(
            title: l10n.topicCompareFrequentTitle,
            children: [
              Text(
                l10n.topicCompareFrequentHint(total),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              for (final field in report.frequentFields)
                _FieldRow(
                  path: field.path,
                  description: l10n.topicCompareFrequentCount(
                    labels.count(field.samples),
                    total,
                  ),
                  onIgnore: onIgnoreField,
                ),
            ],
          ),
      ],
    );
  }

  String _emptyText(ComparisonLabels labels) {
    // Without a compared key pair, equal structures cannot be claimed.
    final counts = report.counts;
    final hasPairs =
        counts.equal +
            counts.structureDiffers +
            counts.valueDiffers +
            counts.sequenceDiffers >
        0;
    return hasPairs && counts.structureDiffers == 0
        ? labels.l10n.topicCompareStructureSame
        : hasPairs
        ? labels.l10n.topicCompareStructureNoField
        : labels.l10n.topicCompareStructureNotComparable;
  }

  String _describe(ComparisonLabels labels, StructureField field) =>
      switch (field.kind) {
        StructureDifferenceKind.onlyInA => labels.l10n.topicCompareFieldOnlyInA(
          labels.count(field.keysA),
        ),
        StructureDifferenceKind.onlyInB => labels.l10n.topicCompareFieldOnlyInB(
          labels.count(field.keysB),
        ),
        StructureDifferenceKind.typeDiffers =>
          labels.l10n.topicCompareFieldType(
            field.typesA.join(', '),
            field.typesB.join(', '),
          ),
      };
}

class _FieldRow extends StatelessWidget {
  final String path;
  final String description;
  final ValueChanged<String> onIgnore;

  const _FieldRow({
    required this.path,
    required this.description,
    required this.onIgnore,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = ComparisonLabels(context).l10n;
    return Row(
      children: [
        Expanded(flex: 2, child: SelectableText(path)),
        const SizedBox(width: 12),
        Expanded(flex: 3, child: Text(description)),
        // The document itself is not a field that could be ignored.
        if (path != r'$')
          IconButton(
            icon: const Icon(Icons.visibility_off_outlined, size: 18),
            tooltip: l10n.topicCompareIgnoreField(path),
            onPressed: () => onIgnore(path),
          ),
      ],
    );
  }
}
