import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_labels.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_section.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:material_ui/material_ui.dart';

/// Order within partitions and records without key; sequence depth only.
class ComparisonSequenceCard extends StatelessWidget {
  final TopicComparisonReport report;

  const ComparisonSequenceCard({super.key, required this.report});

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    return ComparisonSection(
      title: labels.l10n.topicComparePartitionsTitle,
      children: [
        ..._partitions(labels),
        const SizedBox(height: 8),
        Text(_keyless(labels)),
      ],
    );
  }

  Iterable<Widget> _partitions(ComparisonLabels labels) sync* {
    final l10n = labels.l10n;
    final partitions = report.partitionSequences;
    if (partitions == null) {
      yield Text(
        l10n.topicComparePartitionsNotPossible(
          '${report.sideA.partitionCount}',
          '${report.sideB.partitionCount}',
        ),
      );
      return;
    }
    final isAllSame = partitions.every(
      (p) => p.result == PartitionSequenceResult.same,
    );
    if (isAllSame && partitions.length > 1) {
      yield _line(
        Icons.check,
        l10n.topicComparePartitionsAllSame('${partitions.length}'),
      );
      return;
    }
    for (final p in partitions) {
      final id = '${p.partition}';
      yield switch (p.result) {
        PartitionSequenceResult.same => _line(
          Icons.check,
          l10n.topicComparePartitionSame(id, labels.count(p.recordsA)),
        ),
        PartitionSequenceResult.differs => _line(
          Icons.swap_vert,
          l10n.topicComparePartitionDiffers(
            id,
            labels.count(p.recordsA),
            labels.count(p.recordsB),
          ),
        ),
        PartitionSequenceResult.unknown => _line(
          Icons.help_outline,
          l10n.topicComparePartitionUnknown(id),
        ),
      };
    }
  }

  Widget _line(IconData icon, String text) => Row(
    children: [
      Icon(icon, size: 16),
      const SizedBox(width: 8),
      Expanded(child: Text(text)),
    ],
  );

  String _keyless(ComparisonLabels labels) {
    final countA = labels.count(report.sideA.recordsWithoutKey);
    final countB = labels.count(report.sideB.recordsWithoutKey);
    return switch (report.recordsWithoutKeySame) {
      true => labels.l10n.topicCompareKeylessSame(countA),
      false => labels.l10n.topicCompareKeylessDiffer(countA, countB),
      null => labels.l10n.topicCompareKeylessUnknown(countA, countB),
    };
  }
}
