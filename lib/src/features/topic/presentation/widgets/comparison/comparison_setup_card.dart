import 'package:flutter/foundation.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_comparison_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_labels.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_notice.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:kafkalyzer/src/ui/date_format_utils.dart';
import 'package:kafkalyzer/src/ui/timestamp_picker_field.dart';
import 'package:material_ui/material_ui.dart';

const _presets = [Duration(hours: 1), Duration(hours: 24), Duration(days: 7)];

/// The two topics, the comparison depth, the time range and the options.
class ComparisonSetupCard extends StatefulWidget {
  final TopicComparisonController controller;
  final ComparedTopic sideA;
  final VoidCallback onChooseTopic;
  final VoidCallback onStart;

  const ComparisonSetupCard({
    super.key,
    required this.controller,
    required this.sideA,
    required this.onChooseTopic,
    required this.onStart,
  });

  @override
  State<ComparisonSetupCard> createState() => _ComparisonSetupCardState();
}

class _ComparisonSetupCardState extends State<ComparisonSetupCard> {
  final _ignoreText = TextEditingController();
  final _startText = TextEditingController();
  final _endText = TextEditingController();
  late bool _isCustomRange;
  bool _isInitialized = false;

  TopicComparisonController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _isCustomRange = _controller.start != null || _controller.end != null;
    _ignoreText.text = _controller.ignorePaths.join('\n');
    _controller.addListener(_syncFromController);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_isInitialized) return;
    _isInitialized = true;
    _startText.text = _format(_controller.start);
    _endText.text = _format(_controller.end);
    _startText.addListener(_applyCustomRange);
    _endText.addListener(_applyCustomRange);
  }

  @override
  void dispose() {
    _controller.removeListener(_syncFromController);
    _ignoreText.dispose();
    _startText.dispose();
    _endText.dispose();
    super.dispose();
  }

  String _format(DateTime? time) =>
      time == null ? '' : DateFormatUtils.formatDateTime(context, time);

  /// The result can add an ignored path or a start moment.
  void _syncFromController() {
    if (!listEquals(_splitPaths(), _controller.ignorePaths)) {
      _ignoreText.text = _controller.ignorePaths.join('\n');
    }
    final start = _controller.start;
    if (start != null && _parse(_startText.text) != start) {
      setState(() => _isCustomRange = true);
      _startText.text = _format(start);
    }
  }

  List<String> _splitPaths() => {
    for (final path in _ignoreText.text.split(RegExp(r'[\n,]')))
      if (path.trim().isNotEmpty) path.trim(),
  }.toList();

  DateTime? _parse(String text) {
    final parsed = DateFormatUtils.parseDateTime(context, text);
    if (parsed != null) return parsed;
    final epoch = int.tryParse(text.trim());
    return epoch == null ? null : DateTime.fromMillisecondsSinceEpoch(epoch);
  }

  bool _isInvalid(TextEditingController text) =>
      _isCustomRange &&
      text.text.trim().isNotEmpty &&
      _parse(text.text) == null;

  void _applyCustomRange() {
    if (!_isCustomRange) return;
    final start = _parse(_startText.text);
    final end = _parse(_endText.text);
    if (start != _controller.start) _controller.setStart(start);
    if (end != _controller.end) _controller.setEnd(end);
    setState(() {});
  }

  void _selectPreset(Duration? window) {
    setState(() => _isCustomRange = false);
    _controller.setWindow(window);
  }

  void _selectCustomRange() {
    setState(() => _isCustomRange = true);
    _controller.setWindow(null);
    _applyCustomRange();
  }

  @override
  Widget build(BuildContext context) {
    final labels = ComparisonLabels(context);
    final l10n = labels.l10n;
    final sideB = _controller.sideB!;
    final isBusy = _controller.isComparing || _controller.isEstimating;
    final nameA = labels.side(
      ComparisonSideId.a,
      widget.sideA.topic,
      widget.sideA.profile.name,
    );
    final nameB = labels.side(
      ComparisonSideId.b,
      sideB.topic,
      sideB.profile.name,
    );
    final canStart =
        _controller.canStart &&
        !_isInvalid(_startText) &&
        !_isInvalid(_endText);

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(nameA, style: Theme.of(context).textTheme.titleMedium),
                const Icon(Icons.compare_arrows),
                Text(nameB, style: Theme.of(context).textTheme.titleMedium),
                TextButton(
                  onPressed: isBusy ? null : widget.onChooseTopic,
                  child: Text(l10n.topicCompareChangeTopic),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              l10n.topicCompareDepthTitle,
              style: Theme.of(context).textTheme.labelLarge,
            ),
            RadioGroup<ComparisonDepth>(
              groupValue: _controller.depth,
              onChanged: (value) {
                if (value != null && !isBusy) _controller.setDepth(value);
              },
              child: Column(
                children: [
                  for (final depth in ComparisonDepth.values)
                    RadioListTile<ComparisonDepth>(
                      key: Key('topic_compare_depth_${depth.name}'),
                      value: depth,
                      enabled: !isBusy,
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(labels.depth(depth)),
                      subtitle: Text(switch (depth) {
                        ComparisonDepth.latestPerKey =>
                          l10n.topicCompareDepthLatestHint,
                        ComparisonDepth.sequencePerKey =>
                          l10n.topicCompareDepthSequenceHint,
                      }),
                    ),
                ],
              ),
            ),
            ..._compactionNotices(labels, nameA, _controller.settingsA),
            ..._compactionNotices(labels, nameB, _controller.settingsB),
            const SizedBox(height: 8),
            Text(
              l10n.topicCompareRangeTitle,
              style: Theme.of(context).textTheme.labelLarge,
            ),
            const SizedBox(height: 4),
            _rangeChips(labels, isBusy),
            if (_isCustomRange) _customRange(labels, isBusy),
            ExpansionTile(
              key: const Key('topic_compare_options'),
              title: Text(l10n.topicCompareOptions),
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(bottom: 8, top: 8),
              // An invalid path must stay visible, it blocks the start.
              initiallyExpanded: _controller.invalidIgnorePaths.isNotEmpty,
              children: [
                TextField(
                  key: const Key('topic_compare_ignore_paths'),
                  controller: _ignoreText,
                  enabled: !isBusy,
                  minLines: 1,
                  maxLines: 5,
                  onChanged: (_) => _controller.setIgnorePaths(_splitPaths()),
                  decoration: InputDecoration(
                    labelText: l10n.topicCompareIgnoreLabel,
                    helperText: l10n.topicCompareIgnoreHint,
                    errorText: _controller.invalidIgnorePaths.isEmpty
                        ? null
                        : l10n.topicCompareIgnoreInvalid(
                            _controller.invalidIgnorePaths.join(', '),
                          ),
                    border: const OutlineInputBorder(),
                  ),
                ),
                SwitchListTile(
                  key: const Key('topic_compare_null_option'),
                  contentPadding: EdgeInsets.zero,
                  value: _controller.nullEqualsMissing,
                  onChanged: isBusy ? null : _controller.setNullEqualsMissing,
                  title: Text(l10n.topicCompareNullOption),
                  subtitle: Text(l10n.topicCompareNullOptionHint),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.icon(
                key: const Key('topic_compare_start'),
                onPressed: canStart ? widget.onStart : null,
                icon: _controller.isEstimating
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.play_arrow),
                label: Text(
                  _controller.isEstimating
                      ? l10n.topicCompareEstimating
                      : l10n.topicCompareStart,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Iterable<Widget> _compactionNotices(
    ComparisonLabels labels,
    String side,
    CompactionSettings? settings,
  ) sync* {
    if (settings == null) return;
    if (_controller.depth == ComparisonDepth.latestPerKey) {
      if (settings.cleanupPolicy == null) {
        yield ComparisonNotice(
          text: labels.l10n.topicComparePolicyUnknown(side),
          isWarning: false,
        );
      }
      return;
    }
    final risk = _controller.compactionRisk(settings);
    if (risk == null) return;
    final text = labels.compactionWarning(
      risk,
      side,
      settings.minCompactionLag,
    );
    if (text == null) return;
    final canOffer = risk == CompactionRisk.noStartMoment;
    yield ComparisonNotice(
      text: text,
      actionLabel: canOffer ? labels.l10n.topicCompareLimitToLastDay : null,
      onAction: canOffer
          ? () => _selectPreset(const Duration(hours: 24))
          : null,
    );
  }

  Widget _rangeChips(ComparisonLabels labels, bool isBusy) {
    final l10n = labels.l10n;
    final names = [
      l10n.topicCompareRangeHour,
      l10n.topicCompareRangeDay,
      l10n.topicCompareRangeWeek,
    ];
    Widget chip(String label, bool selected, VoidCallback onSelected) =>
        ChoiceChip(
          label: Text(label),
          selected: selected,
          onSelected: isBusy ? null : (_) => onSelected(),
        );
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      children: [
        chip(
          l10n.topicCompareRangeAll,
          !_isCustomRange && _controller.window == null,
          () => _selectPreset(null),
        ),
        for (final (i, preset) in _presets.indexed)
          chip(
            names[i],
            !_isCustomRange && _controller.window == preset,
            () => _selectPreset(preset),
          ),
        chip(l10n.topicCompareRangeCustom, _isCustomRange, _selectCustomRange),
      ],
    );
  }

  Widget _customRange(ComparisonLabels labels, bool isBusy) {
    final l10n = labels.l10n;
    String? error(TextEditingController text) =>
        _isInvalid(text) ? l10n.topicCompareRangeInvalid : null;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: TimestampPickerField(
              controller: _startText,
              label: l10n.topicCompareRangeStart,
              enabled: !isBusy,
              errorText: error(_startText),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: TimestampPickerField(
              controller: _endText,
              label: l10n.topicCompareRangeEnd,
              enabled: !isBusy,
              errorText:
                  error(_endText) ??
                  (_controller.hasValidWindow
                      ? null
                      : l10n.topicCompareRangeOrder),
            ),
          ),
        ],
      ),
    );
  }
}
