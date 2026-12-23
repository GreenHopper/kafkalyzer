import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_labels.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_section.dart';
import 'package:kafkalyzer/src/rust/api/json_diff.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:kafkalyzer/src/ui/diff/json_diff_widget.dart';
import 'package:kafkalyzer/src/ui/json_or_string_viewer.dart';
import 'package:kafkalyzer/src/ui/widgets/error_banner.dart';
import 'package:material_ui/material_ui.dart';

/// Example keys of one difference class. Details are built when expanded.
class ComparisonSampleList extends StatelessWidget {
  final TopicComparisonReport report;
  final DifferenceClass selected;

  /// Open a record of side A; `null` when side A is not the open topic.
  final void Function(int partition, int offset)? onOpenMessage;

  /// List all records of a key in side A; `null` like [onOpenMessage].
  final void Function(String key, int count)? onShowKeyRecords;
  final ValueChanged<String> onIgnoreField;

  const ComparisonSampleList({
    super.key,
    required this.report,
    required this.selected,
    required this.onIgnoreField,
    this.onOpenMessage,
    this.onShowKeyRecords,
  });

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    final l10n = labels.l10n;
    final samples = [
      for (final sample in report.samples)
        if (sample.class_ == selected) sample,
    ];
    final total = report.countOf(selected);
    return ComparisonSection(
      title:
          '${l10n.topicCompareSamplesTitle}: ${labels.differenceClass(selected)}',
      children: [
        if (total == 0)
          Text(l10n.topicCompareSamplesNone)
        else
          Text(
            l10n.topicCompareSamplesCount(
              labels.count(samples.length),
              labels.count(total),
            ),
          ),
        // At most 100 collapsed rows, so no lazy list inside the scroll view.
        for (final sample in samples)
          ExpansionTile(
            key: ObjectKey(sample),
            tilePadding: EdgeInsets.zero,
            expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
            childrenPadding: const EdgeInsets.only(bottom: 12),
            title: Text(
              sample.key ?? l10n.topicCompareKeyUnknown,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: sample.reason == null
                ? null
                : Text(labels.reason(sample.reason!)),
            children: [
              _SampleDetail(
                sample: sample,
                onOpenMessage: onOpenMessage,
                onShowKeyRecords: onShowKeyRecords,
                onIgnoreField: onIgnoreField,
              ),
            ],
          ),
      ],
    );
  }
}

class _SampleDetail extends StatelessWidget {
  final ComparisonSample sample;
  final void Function(int partition, int offset)? onOpenMessage;
  final void Function(String key, int count)? onShowKeyRecords;
  final ValueChanged<String> onIgnoreField;

  const _SampleDetail({
    required this.sample,
    required this.onOpenMessage,
    required this.onShowKeyRecords,
    required this.onIgnoreField,
  });

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    final l10n = labels.l10n;
    final recordA = sample.recordA;
    final recordB = sample.recordB;
    // A shortened or binary key cannot be used as an exact filter.
    final canFilterKey =
        recordA != null && sample.key != null && !sample.keyIsShortened;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (recordA != null)
          _RecordView(
            side: 'A',
            record: recordA,
            action: TextButton(
              onPressed: onOpenMessage == null
                  ? null
                  : () => onOpenMessage!(recordA.partition, recordA.offset),
              child: Text(l10n.topicCompareOpenMessage),
            ),
          ),
        if (recordB != null) _RecordView(side: 'B', record: recordB),
        if (sample.class_ == DifferenceClass.sequenceDiffers)
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: canFilterKey && onShowKeyRecords != null
                  ? () => onShowKeyRecords!(sample.key!, recordA.recordCount)
                  : null,
              icon: const Icon(Icons.filter_list, size: 18),
              label: Text(l10n.topicCompareShowKeyRecords),
            ),
          ),
        if (sample.differences.isNotEmpty) ...[
          const SizedBox(height: 8),
          JsonDiffWidget(
            onIgnorePath: onIgnoreField,
            entries: [
              for (final difference in sample.differences)
                JsonDiffEntry(
                  path: difference.path,
                  segments: [difference.path],
                  kind: switch (difference.kind) {
                    FieldDifferenceKind.onlyInA => JsonDiffKind.removed,
                    FieldDifferenceKind.onlyInB => JsonDiffKind.added,
                    FieldDifferenceKind.changed => JsonDiffKind.changed,
                  },
                  oldValue: difference.valueA,
                  newValue: difference.valueB,
                ),
            ],
          ),
          if (sample.differencesTotal > sample.differences.length)
            Text(
              l10n.topicCompareMoreDifferences(
                labels.count(sample.differences.length),
                labels.count(sample.differencesTotal),
              ),
            ),
        ],
      ],
    );
  }
}

class _RecordView extends StatelessWidget {
  final String side;
  final SampleRecord record;
  final Widget? action;

  const _RecordView({required this.side, required this.record, this.action});

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    final l10n = labels.l10n;
    final location = l10n.topicCompareRecordLocation(
      side,
      '${record.partition}',
      '${record.offset}',
      labels.time(record.timestampMs),
    );
    final state = switch (record.state) {
      SampleRecordState.gone => l10n.topicCompareRecordGone,
      SampleRecordState.notLoaded => l10n.topicCompareRecordNotLoaded,
      SampleRecordState.loaded =>
        record.isTombstone ? l10n.topicCompareRecordTombstone : null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(location),
            Text(
              l10n.topicCompareRecordCount(labels.count(record.recordCount)),
            ),
            IconButton(
              icon: const Icon(Icons.copy, size: 16),
              tooltip: l10n.topicCompareCopyLocation,
              onPressed: () => ErrorBanner.copyText(context, location),
            ),
            ?action,
          ],
        ),
        if (state != null) Text(state),
        if (record.preview case final preview?)
          JsonOrStringViewer(rawContent: preview, treeViewHeight: 200),
      ],
    );
  }
}
