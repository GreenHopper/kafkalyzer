import 'package:kafkalyzer/src/features/topic/data/topic_analysis_report_file.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_comparison_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_class_cards.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_labels.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_limits_card.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_notices_card.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_outdated_banner.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_progress_card.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_sample_list.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_sequence_card.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_setup_card.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_structure_summary.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/comparison_verdict_banner.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/config/topic_config_compare_dialog.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:kafkalyzer/src/services/settings_service.dart';
import 'package:kafkalyzer/src/ui/widgets/error_banner.dart';
import 'package:kafkalyzer/src/ui/widgets/export_notification_helper.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The Compare mode of a topic tab: does another topic hold the same content?
class TopicComparisonView extends StatefulWidget {
  final ClusterProfile profile;
  final String topicName;
  final TopicComparisonController controller;
  final void Function(int partition, int offset) onOpenMessage;
  final void Function(String key, int count) onShowKeyRecords;

  /// Replaces the stored threshold for the large-scan confirmation in tests.
  final Future<int> Function()? confirmThresholdProvider;

  const TopicComparisonView({
    super.key,
    required this.profile,
    required this.topicName,
    required this.controller,
    required this.onOpenMessage,
    required this.onShowKeyRecords,
    this.confirmThresholdProvider,
  });

  @override
  State<TopicComparisonView> createState() => _TopicComparisonViewState();
}

class _TopicComparisonViewState extends State<TopicComparisonView> {
  final _samplesKey = GlobalKey();
  DifferenceClass? _selectedClass;

  TopicComparisonController get _controller => widget.controller;

  ComparedTopic get _sideA =>
      (profile: widget.profile, topic: widget.topicName);

  Future<void> _chooseTopic() async {
    final l10n = ComparisonLabels(context).l10n;
    final selection = await showTopicConfigCompareDialog(
      context: context,
      currentProfile: widget.profile,
      openTopicName: widget.topicName,
      title: l10n.topicComparePickerTitle,
      sameTopicMessage: l10n.topicCompareSameTopic,
    );
    if (selection == null || !mounted) return;
    final (profile, topic) = selection;
    await _controller.selectSideB(_sideA, (profile: profile, topic: topic));
  }

  Future<int> _confirmThreshold() async {
    if (widget.confirmThresholdProvider case final provider?) return provider();
    return SettingsService.readInt(
      await SharedPreferences.getInstance(),
      SettingsService.analysisConfirmThresholdSetting,
    );
  }

  Future<void> _start() async {
    final threshold = await _confirmThreshold();
    final sizes = await _controller.estimateSizes(_sideA);
    if (!mounted) return;
    final (:sideA, :sideB) = sizes;
    final isSmall =
        sideA != null && sideB != null && sideA + sideB <= threshold;
    if (!isSmall && !await _confirmLargeComparison(sideA, sideB)) return;
    if (!mounted) return;
    setState(() => _selectedClass = null);
    await _controller.compare(_sideA);
  }

  Future<bool> _confirmLargeComparison(int? sizeA, int? sizeB) async {
    final labels = ComparisonLabels(context);
    final l10n = labels.l10n;
    String line(String side, int? size) => size == null
        ? l10n.topicCompareConfirmSideUnknown(side)
        : l10n.topicCompareConfirmSide(side, labels.count(size));
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.topicCompareConfirmTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.topicCompareConfirmBody),
            const SizedBox(height: 8),
            Text(line('A', sizeA)),
            Text(line('B', sizeB)),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.topicCompareStart),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  void _showMessage(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _save() async {
    final l10n = ComparisonLabels(context).l10n;
    try {
      final path = await _controller.exportReport(
        dialogTitle: l10n.topicCompareSaveResult,
      );
      if (path == null || !mounted) return;
      showExportSuccessSnackBar(
        context,
        message: l10n.topicCompareSaved,
        filePath: path,
      );
    } catch (e) {
      if (mounted) _showMessage(l10n.topicCompareSaveFailed('$e'));
    }
  }

  Future<void> _load() async {
    final l10n = ComparisonLabels(context).l10n;
    try {
      final loaded = await _controller.importReport(
        dialogTitle: l10n.topicCompareLoadResult,
      );
      if (!loaded || !mounted) return;
      setState(() => _selectedClass = null);
      _showMessage(l10n.topicCompareLoaded);
    } on TopicAnalysisImportError catch (e) {
      if (!mounted) return;
      _showMessage(switch (e.kind) {
        TopicAnalysisImportErrorKind.notAnAnalysisFile =>
          l10n.topicCompareNotAResult,
        TopicAnalysisImportErrorKind.unsupportedVersion =>
          l10n.topicCompareUnsupportedVersion('${e.foundVersion ?? '?'}'),
        TopicAnalysisImportErrorKind.malformed => l10n.topicCompareMalformed,
      });
    } catch (_) {
      if (mounted) _showMessage(l10n.topicCompareMalformed);
    }
  }

  void _ignoreField(String path) {
    _controller.addIgnorePath(path);
    _showMessage(
      ComparisonLabels(context).l10n.topicCompareIgnoreFieldDone(path),
    );
  }

  void _selectClass(DifferenceClass value) {
    setState(() => _selectedClass = value);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final samples = _samplesKey.currentContext;
      if (samples != null && samples.mounted) {
        Scrollable.ensureVisible(
          samples,
          duration: const Duration(milliseconds: 250),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final hasSetup = _controller.sideB != null;
        final report = _controller.report;
        if (!hasSetup && report == null && !_controller.isComparing) {
          return _Intro(onChooseTopic: _chooseTopic, onLoad: _load);
        }
        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _toolbar(hasSetup, report),
              if (hasSetup)
                ComparisonSetupCard(
                  controller: _controller,
                  sideA: _sideA,
                  onChooseTopic: _chooseTopic,
                  onStart: _start,
                ),
              // A result brings its own warning, for the range it covers.
              if (report == null)
                if (_controller.outdatedSide case final side?)
                  ComparisonOutdatedBanner(
                    outdatedSide: side,
                    newestA: _controller.newestA,
                    newestB: _controller.newestB,
                  ),
              if (_controller.isComparing)
                ComparisonProgressCard(controller: _controller),
              if (_controller.error case final error?)
                ErrorBanner(
                  title: _errorTitle(),
                  detail: error,
                  margin: const EdgeInsets.only(top: 12),
                  onRetry: _controller.canStart ? _start : null,
                ),
              if (report != null) ..._result(report),
            ],
          ),
        );
      },
    );
  }

  String _errorTitle() {
    final labels = ComparisonLabels(context);
    final side = switch (_controller.errorSide) {
      ComparisonSideId.a => _sideA,
      ComparisonSideId.b => _controller.sideB,
      null => null,
    };
    return side == null
        ? labels.l10n.topicCompareFailed
        : labels.l10n.topicCompareFailedSide(
            labels.side(_controller.errorSide!, side.topic, side.profile.name),
          );
  }

  Widget _toolbar(bool hasSetup, TopicComparisonReport? report) {
    final l10n = ComparisonLabels(context).l10n;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Wrap(
        alignment: WrapAlignment.end,
        spacing: 8,
        runSpacing: 8,
        children: [
          if (!hasSetup)
            FilledButton(
              onPressed: _chooseTopic,
              child: Text(l10n.topicCompareChooseTopic),
            ),
          OutlinedButton.icon(
            key: const Key('topic_compare_load'),
            onPressed: _controller.isComparing ? null : _load,
            icon: const Icon(Icons.file_open_outlined),
            label: Text(l10n.topicCompareLoadResult),
          ),
          OutlinedButton.icon(
            key: const Key('topic_compare_save'),
            onPressed: report == null ? null : _save,
            icon: const Icon(Icons.save_alt_outlined),
            label: Text(l10n.topicCompareSaveResult),
          ),
        ],
      ),
    );
  }

  List<Widget> _result(TopicComparisonReport report) {
    final selected =
        _selectedClass ??
        report.classes.where((c) => report.countOf(c) > 0).firstOrNull;
    final isOpenTopic =
        report.sideA.topic == widget.topicName &&
        report.sideA.clusterName == widget.profile.name;
    return [
      if (report.outdatedSide case final side?)
        ComparisonOutdatedBanner(
          outdatedSide: side,
          newestA: report.sideA.newestTimestampMs,
          newestB: report.sideB.newestTimestampMs,
          hasNoRecords:
              (side == ComparisonSideId.a ? report.sideA : report.sideB)
                  .recordsRead ==
              0,
        ),
      ComparisonVerdictBanner(
        report: report,
        importedAt: _controller.importedAt,
      ),
      ComparisonNoticesCard(
        report: report,
        onUseStart: _controller.sideB == null || _controller.isComparing
            ? null
            : _controller.setStart,
      ),
      ComparisonClassCards(
        report: report,
        selected: selected,
        onSelected: _selectClass,
      ),
      ComparisonStructureSummary(report: report, onIgnoreField: _ignoreField),
      if (report.isSequenceDepth) ComparisonSequenceCard(report: report),
      if (selected != null)
        ComparisonSampleList(
          key: _samplesKey,
          report: report,
          selected: selected,
          onIgnoreField: _ignoreField,
          onOpenMessage: isOpenTopic ? widget.onOpenMessage : null,
          onShowKeyRecords: isOpenTopic ? widget.onShowKeyRecords : null,
        ),
      ComparisonLimitsCard(report: report),
    ];
  }
}

class _Intro extends StatelessWidget {
  final VoidCallback onChooseTopic;
  final VoidCallback onLoad;

  const _Intro({required this.onChooseTopic, required this.onLoad});

  @override
  Widget build(BuildContext context) {
    final l10n = ComparisonLabels(context).l10n;
    final theme = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(
            children: [
              Icon(
                Icons.compare_arrows,
                size: 48,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(height: 12),
              Text(
                l10n.topicCompareIntroTitle,
                style: theme.textTheme.titleLarge,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(l10n.topicCompareIntroBody, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: onChooseTopic,
                    icon: const Icon(Icons.compare_arrows),
                    label: Text(l10n.topicCompareChooseTopic),
                  ),
                  OutlinedButton.icon(
                    onPressed: onLoad,
                    icon: const Icon(Icons.file_open_outlined),
                    label: Text(l10n.topicCompareLoadResult),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
