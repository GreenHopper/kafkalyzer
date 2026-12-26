import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:kafkalyzer/src/dependency_injection.dart';
import 'package:kafkalyzer/src/features/schema/data/local_schema_assignment_service.dart';
import 'package:kafkalyzer/src/features/topic/data/topic_analysis_export_service.dart';
import 'package:kafkalyzer/src/features/topic/data/topic_analysis_report_file.dart';
import 'package:kafkalyzer/src/features/topic/data/topic_comparison_report_file.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_analysis_controller.dart';
import 'package:kafkalyzer/src/rust/api/kafka_analyzer.dart';
import 'package:kafkalyzer/src/rust/api/kafka_metadata.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/rust/api/topic_compare.dart';
import 'package:kafkalyzer/src/rust/api/topic_config.dart';
import 'package:logger/logger.dart';

typedef ComparisonStreamFactory =
    Stream<TopicComparisonProgress> Function({
      required TopicComparisonRequest request,
    });

typedef ComparisonCanceller = void Function({required int comparisonId});

typedef IgnorePathValidator =
    List<String> Function({required List<String> paths});

typedef CompactionRiskCheck =
    CompactionRisk Function({
      String? cleanupPolicy,
      int? minCompactionLagMs,
      int? windowStartMs,
      required int nowMs,
    });

typedef OutdatedSideCheck =
    ComparisonSideId? Function({
      int? newestAMs,
      int? newestBMs,
      int? windowStartMs,
      int? windowEndMs,
    });

typedef TimeRangeReader =
    Future<TopicTimeRange> Function({
      required ClusterProfile profile,
      required String topic,
    });

typedef TopicConfigReader =
    Future<TopicConfigSnapshot> Function({
      required ClusterProfile profile,
      required String topic,
    });

/// One of the two topics of a comparison.
typedef ComparedTopic = ({ClusterProfile profile, String topic});

/// The compaction settings of a topic; `null` members are unknown.
class CompactionSettings {
  final String? cleanupPolicy;
  final Duration? minCompactionLag;

  const CompactionSettings({this.cleanupPolicy, this.minCompactionLag});

  bool get isKnownNotCompacted =>
      cleanupPolicy != null && !cleanupPolicy!.contains('compact');
}

/// Setup, progress and result of a topic comparison in one topic tab.
class TopicComparisonController extends ChangeNotifier {
  TopicComparisonController({
    Logger? logger,
    TopicAnalysisExportService? exportService,
    LocalSchemaAssignmentService? localSchemaService,
    ComparisonStreamFactory? streamFactory,
    ComparisonCanceller? canceller,
    IgnorePathValidator? ignorePathValidator,
    ScopeEstimator? scopeEstimator,
    TopicConfigReader? configReader,
    CompactionRiskCheck? compactionRiskCheck,
    TimeRangeReader? timeRangeReader,
    OutdatedSideCheck? outdatedSideCheck,
    DateTime Function()? clock,
  }) : _logger =
           logger ??
           (getIt.isRegistered<Logger>() ? getIt<Logger>() : Logger()),
       _exportService =
           exportService ??
           (getIt.isRegistered<TopicAnalysisExportService>()
               ? getIt<TopicAnalysisExportService>()
               : TopicAnalysisExportService()),
       _localSchemaService =
           localSchemaService ??
           (getIt.isRegistered<LocalSchemaAssignmentService>()
               ? getIt<LocalSchemaAssignmentService>()
               : null),
       _streamFactory = streamFactory ?? compareTopicContents,
       _canceller = canceller ?? cancelTopicComparison,
       _ignorePathValidator =
           ignorePathValidator ?? invalidComparisonIgnorePaths,
       _scopeEstimator = scopeEstimator ?? estimateAnalysisScope,
       _configReader = configReader ?? fetchTopicConfig,
       _compactionRiskCheck = compactionRiskCheck ?? comparisonCompactionRisk,
       _timeRangeReader = timeRangeReader ?? fetchTopicTimeRange,
       _outdatedSideCheck = outdatedSideCheck ?? comparisonOutdatedSide,
       _clock = clock ?? DateTime.now;

  final Logger _logger;
  final TopicAnalysisExportService _exportService;
  final LocalSchemaAssignmentService? _localSchemaService;
  final ComparisonStreamFactory _streamFactory;
  final ComparisonCanceller _canceller;
  final IgnorePathValidator _ignorePathValidator;
  final ScopeEstimator _scopeEstimator;
  final TopicConfigReader _configReader;
  final CompactionRiskCheck _compactionRiskCheck;
  final TimeRangeReader _timeRangeReader;
  final OutdatedSideCheck _outdatedSideCheck;
  final DateTime Function() _clock;

  static int _nextComparisonId = 0;

  StreamSubscription<TopicComparisonProgress>? _subscription;
  int? _runningId;
  bool _disposed = false;

  ComparedTopic? _sideB;
  ComparisonDepth? _chosenDepth;
  CompactionSettings? _settingsA;
  CompactionSettings? _settingsB;
  int? _newestA;
  int? _newestB;
  List<String> _ignorePaths = const [];
  List<String> _invalidIgnorePaths = const [];
  bool _nullEqualsMissing = false;
  Duration? _window;
  DateTime? _start;
  DateTime? _end;
  bool _isEstimating = false;
  bool _isStopping = false;
  DateTime? _startTime;
  TopicComparisonProgress? _progress;
  TopicComparisonReport? _report;
  DateTime? _importedAt;
  String? _error;
  ComparisonSideId? _errorSide;

  bool get isComparing => _runningId != null;
  bool get isEstimating => _isEstimating;

  /// The user asked to stop; the result of what was read is still to come.
  bool get isStopping => _isStopping;
  DateTime? get startTime => _startTime;
  TopicComparisonProgress? get progress => _progress;
  TopicComparisonReport? get report => _report;
  String? get error => _error;
  ComparisonSideId? get errorSide => _errorSide;
  bool get isImported => _importedAt != null;

  /// Export moment of the imported file.
  DateTime? get importedAt => _importedAt;

  ComparedTopic? get sideB => _sideB;
  CompactionSettings? get settingsA => _settingsA;
  CompactionSettings? get settingsB => _settingsB;

  /// Moment of the newest record per side; `null` while or when unknown.
  int? get newestA => _newestA;
  int? get newestB => _newestB;

  /// The side that is too far behind the other one for the chosen range.
  ComparisonSideId? get outdatedSide => _newestA == null || _newestB == null
      ? null
      : _outdatedSideCheck(
          newestAMs: _newestA,
          newestBMs: _newestB,
          windowStartMs: effectiveStart?.millisecondsSinceEpoch,
          windowEndMs: _end?.millisecondsSinceEpoch,
        );

  List<String> get ignorePaths => _ignorePaths;
  List<String> get invalidIgnorePaths => _invalidIgnorePaths;
  bool get nullEqualsMissing => _nullEqualsMissing;

  /// Start moment relative to the start of the comparison.
  Duration? get window => _window;
  DateTime? get start => _start;
  DateTime? get end => _end;

  /// The start moment as it would apply right now.
  DateTime? get effectiveStart =>
      _window == null ? _start : _clock().subtract(_window!);

  /// The user's choice, or the depth that fits both cleanup policies.
  ComparisonDepth get depth => _chosenDepth ?? _suggestedDepth;

  ComparisonDepth get _suggestedDepth =>
      (_settingsA?.isKnownNotCompacted ?? false) &&
          (_settingsB?.isKnownNotCompacted ?? false)
      ? ComparisonDepth.sequencePerKey
      : ComparisonDepth.latestPerKey;

  /// Can compaction distort a sequence comparison on a side with [settings]?
  /// `null` while the settings are still being read.
  CompactionRisk? compactionRisk(CompactionSettings? settings) {
    if (settings == null) return null;
    // Reading takes a while, so the window must keep some distance to the lag.
    final checkedAt = _clock().add(const Duration(minutes: 1));
    return _compactionRiskCheck(
      cleanupPolicy: settings.cleanupPolicy,
      minCompactionLagMs: settings.minCompactionLag?.inMilliseconds,
      windowStartMs: effectiveStart?.millisecondsSinceEpoch,
      nowMs: checkedAt.millisecondsSinceEpoch,
    );
  }

  bool get hasValidWindow {
    final start = effectiveStart;
    return start == null || _end == null || start.isBefore(_end!);
  }

  bool get canStart =>
      _sideB != null &&
      !isComparing &&
      !_isEstimating &&
      _invalidIgnorePaths.isEmpty &&
      hasValidWindow;

  /// Share of the planned offsets read on both sides; an estimate.
  double? get progressRatio {
    final progress = _progress;
    final totalA = progress?.sideA.estimatedTotal;
    final totalB = progress?.sideB.estimatedTotal;
    if (progress == null || totalA == null || totalB == null) return null;
    final total = totalA + totalB;
    if (total <= 0) return null;
    final read = progress.sideA.recordsRead + progress.sideB.recordsRead;
    return (read / total).clamp(0.0, 0.99);
  }

  /// Selects the topic to compare with and reads the compaction settings and
  /// the newest record of both topics for the suggested depth and the warnings.
  Future<void> selectSideB(ComparedTopic sideA, ComparedTopic sideB) async {
    _sideB = sideB;
    _chosenDepth = null;
    _settingsA = null;
    _settingsB = null;
    _newestA = null;
    _newestB = null;
    notifyListeners();
    await Future.wait([_loadSettings(sideA, sideB), _loadNewest(sideA, sideB)]);
  }

  Future<void> _loadSettings(ComparedTopic sideA, ComparedTopic sideB) async {
    final settings = await Future.wait([
      _readCompactionSettings(sideA),
      _readCompactionSettings(sideB),
    ]);
    if (_disposed || _sideB != sideB) return;
    _settingsA = settings[0];
    _settingsB = settings[1];
    notifyListeners();
  }

  Future<void> _loadNewest(ComparedTopic sideA, ComparedTopic sideB) async {
    final newest = await Future.wait([_readNewest(sideA), _readNewest(sideB)]);
    if (_disposed || _sideB != sideB) return;
    _newestA = newest[0];
    _newestB = newest[1];
    notifyListeners();
  }

  /// `null` when any partition is uncertain, so that no topic looks older than
  /// it is.
  Future<int?> _readNewest(ComparedTopic side) async {
    try {
      final range = await _timeRangeReader(
        profile: side.profile,
        topic: side.topic,
      );
      final isCertain =
          range.newestKnown + range.partitionsEmpty == range.partitionsTotal;
      return isCertain ? range.newest?.timestampMs : null;
    } catch (e) {
      _logger.w('Could not read the newest record of ${side.topic}: $e');
      return null;
    }
  }

  Future<CompactionSettings> _readCompactionSettings(ComparedTopic side) async {
    try {
      final snapshot = await _configReader(
        profile: side.profile,
        topic: side.topic,
      );
      String? value(String name) =>
          snapshot.entries.where((e) => e.name == name).firstOrNull?.value;
      final lag = int.tryParse(value('min.compaction.lag.ms') ?? '');
      return CompactionSettings(
        cleanupPolicy: value('cleanup.policy'),
        minCompactionLag: lag == null ? null : Duration(milliseconds: lag),
      );
    } catch (e) {
      _logger.w('Could not read the configuration of ${side.topic}: $e');
      return const CompactionSettings();
    }
  }

  void setDepth(ComparisonDepth depth) {
    _chosenDepth = depth;
    notifyListeners();
  }

  /// Sets the ignored paths and checks them against the path notation.
  void setIgnorePaths(List<String> paths) {
    _ignorePaths = List.unmodifiable({
      for (final path in paths)
        if (path.trim().isNotEmpty) path.trim(),
    });
    _invalidIgnorePaths = _ignorePaths.isEmpty
        ? const []
        : _ignorePathValidator(paths: _ignorePaths);
    notifyListeners();
  }

  void addIgnorePath(String path) => setIgnorePaths([..._ignorePaths, path]);

  void setNullEqualsMissing(bool value) {
    _nullEqualsMissing = value;
    notifyListeners();
  }

  /// Compares only records written within [window] before the start.
  /// `null` compares the whole topics.
  void setWindow(Duration? window) {
    _window = window;
    _start = null;
    _end = null;
    notifyListeners();
  }

  void setStart(DateTime? start) {
    _start = start;
    _window = null;
    notifyListeners();
  }

  void setEnd(DateTime? end) {
    _end = end;
    notifyListeners();
  }

  /// Estimated offsets to read per side; `null` for a side without estimate.
  Future<({int? sideA, int? sideB})> estimateSizes(ComparedTopic sideA) async {
    final sideB = _sideB!;
    _isEstimating = true;
    notifyListeners();
    final scope = AnalysisScope(
      startTimestampMs: effectiveStart?.millisecondsSinceEpoch,
      endTimestampMs: _end?.millisecondsSinceEpoch,
      limitFrom: ScopeLimitFrom.newest,
    );
    Future<int?> estimate(ComparedTopic side) async {
      try {
        final result = await _scopeEstimator(
          profile: side.profile,
          topic: side.topic,
          scope: scope,
        );
        return result.complete ? result.plannedTotal : null;
      } catch (e) {
        _logger.w('Could not estimate the size of ${side.topic}: $e');
        return null;
      }
    }

    final sizes = await Future.wait([estimate(sideA), estimate(sideB)]);
    _isEstimating = false;
    if (!_disposed) notifyListeners();
    return (sideA: sizes[0], sideB: sizes[1]);
  }

  /// Compares [sideA] with the selected topic, replacing the shown result.
  Future<void> compare(ComparedTopic sideA) async {
    final sideB = _sideB;
    if (sideB == null || !canStart) return;

    final id = _nextComparisonId++;
    _runningId = id;
    _isStopping = false;
    _startTime = _clock();
    _progress = null;
    _report = null;
    _importedAt = null;
    _error = null;
    _errorSide = null;
    final options = TopicComparisonOptions(
      depth: depth,
      ignorePaths: _ignorePaths,
      nullEqualsMissing: _nullEqualsMissing,
      startTimestampMs: effectiveStart?.millisecondsSinceEpoch,
      endTimestampMs: _end?.millisecondsSinceEpoch,
    );
    notifyListeners();

    try {
      final request = TopicComparisonRequest(
        comparisonId: id,
        sideA: await _toRequestSide(sideA),
        sideB: await _toRequestSide(sideB),
        options: options,
      );
      // The tab may be closed or the run stopped while schemas were looked up.
      if (_disposed) return;
      if (_isStopping) {
        _finish();
        return;
      }
      _subscription = _streamFactory(
        request: request,
      ).listen(_onProgress, onError: _onFailure, onDone: _finish);
    } catch (e) {
      _onFailure(e);
    }
  }

  Future<TopicComparisonSide> _toRequestSide(ComparedTopic side) async =>
      TopicComparisonSide(
        profile: side.profile,
        topic: side.topic,
        localSchemas: await _localSchemaService?.scanOptionsFor(
          side.profile.name,
          side.topic,
        ),
      );

  void _onProgress(TopicComparisonProgress progress) {
    _progress = progress;
    if (progress.phase == ComparisonPhase.finished) {
      _report = progress.report;
      _error = progress.errorMessage;
      _errorSide = progress.errorSide;
      _finish();
      return;
    }
    // A stop request sent before the scan was registered has had no effect.
    if (_isStopping) _canceller(comparisonId: _runningId!);
    notifyListeners();
  }

  void _onFailure(Object error) {
    _logger.e('Topic comparison failed', error: error);
    _error = error.toString();
    _finish();
  }

  void _finish() {
    _runningId = null;
    _isStopping = false;
    if (!_disposed) notifyListeners();
  }

  /// Stops reading. The result of what was read follows, marked as incomplete.
  void stop() {
    final id = _runningId;
    if (id == null || _isStopping) return;
    _isStopping = true;
    _canceller(comparisonId: id);
    notifyListeners();
  }

  /// Saves the shown result. Returns the path, or `null` if there is no result
  /// or the user cancelled. Throws if the file cannot be written.
  Future<String?> exportReport({required String dialogTitle}) async {
    final report = _report;
    if (report == null) return null;
    final file = TopicComparisonReportFile(
      exportedAt: _clock(),
      report: report,
    );
    return _exportService.saveJson(
      file.toJson(),
      name: '${report.sideA.topic}_vs_${report.sideB.topic}_comparison',
      dialogTitle: dialogTitle,
    );
  }

  /// Shows a saved result. Returns `false` if the user cancelled or a
  /// comparison is running. Throws a [TopicAnalysisImportError] for an invalid
  /// file and leaves the shown result unchanged.
  Future<bool> importReport({required String dialogTitle}) async {
    if (isComparing) return false;
    final content = await _exportService.pickJson(dialogTitle: dialogTitle);
    if (content == null || isComparing || _disposed) return false;
    final file = TopicComparisonReportFile.fromJson(content);
    _report = file.report;
    _importedAt = file.exportedAt;
    _progress = null;
    _error = null;
    _errorSide = null;
    notifyListeners();
    return true;
  }

  @override
  void dispose() {
    _disposed = true;
    final id = _runningId;
    if (id != null && !_isStopping) _canceller(comparisonId: id);
    unawaited(_subscription?.cancel());
    super.dispose();
  }
}
