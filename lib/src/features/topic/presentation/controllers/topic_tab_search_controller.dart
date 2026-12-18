import 'package:material_ui/material_ui.dart';
import 'package:kafkalyzer/src/dependency_injection.dart';
import 'package:kafkalyzer/src/features/search/models/topic_scan_mode.dart';
import 'package:kafkalyzer/src/features/search/presentation/controllers/filter_expression_editing_controller.dart';
import 'package:kafkalyzer/src/features/search/presentation/controllers/multi_search_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/topic_detail_header.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/services/settings_service.dart';

/// Holds per-tab topic search, filter, and sub-view state so open tabs retain
/// their controls across tab switches, sidebar toggles, sub-view switches, and
/// navigation between main destinations.
///
/// Owned by `TopicViewControllerRegistry` (keyed by tab ID) and disposed when
/// the tab is closed or its cluster is disconnected.
class TopicTabSearchController extends ChangeNotifier {
  TopicTabSearchController({
    int? defaultResultLimit,
    ParseFilterExpressionFn? parseFilterExpressionFn,
    FormatFilterExpressionFn? formatFilterExpressionFn,
  }) : maxResultsController = TextEditingController(
         text: (defaultResultLimit ?? _resolveDefaultResultLimit()).toString(),
       ),
       filterExpressionController = FilterExpressionEditingController(
         parseFn: parseFilterExpressionFn,
         formatFn: formatFilterExpressionFn,
       ) {
    maxResultsController.addListener(_onMaxResultsChanged);
  }

  static int _resolveDefaultResultLimit() =>
      getIt.isRegistered<SettingsService>()
      ? getIt<SettingsService>().defaultResultLimit.value
      : SettingsService.defaultResultLimitSetting.defaultValue;

  final TextEditingController filterController = TextEditingController();
  final TextEditingController fieldController = TextEditingController();
  final FilterExpressionEditingController filterExpressionController;
  final TextEditingController maxResultsController;
  final TextEditingController partitionController = TextEditingController();
  final TextEditingController startOffsetController = TextEditingController();
  final TextEditingController startTimestampController =
      TextEditingController();
  final TextEditingController endOffsetController = TextEditingController();
  final TextEditingController endTimestampController = TextEditingController();

  TopicScanMode _scanMode = TopicScanMode.latestN;
  FilterType _filterType = FilterType.contains;
  SearchScope _searchScope = SearchScope.both;
  bool _limitResults = true;
  bool _fastTraceEnabled = false;
  MultiSearchStartStrategy _startStrategy = MultiSearchStartStrategy.latest;
  MultiSearchEndStrategy _endStrategy = MultiSearchEndStrategy.latest;

  TopicViewMode _viewMode = TopicViewMode.messages;
  String _inMemorySearchPhrase = '';
  bool _showNonMatches = false;
  bool _isBatchUpdating = false;

  TopicScanMode get scanMode => _scanMode;
  FilterType get filterType => _filterType;
  SearchScope get searchScope => _searchScope;
  bool get limitResults => _limitResults;
  bool get fastTraceEnabled => _fastTraceEnabled;
  MultiSearchStartStrategy get startStrategy => _startStrategy;
  MultiSearchEndStrategy get endStrategy => _endStrategy;

  TopicViewMode get viewMode => _viewMode;
  String get inMemorySearchPhrase => _inMemorySearchPhrase;
  bool get showNonMatches => _showNonMatches;

  void _onMaxResultsChanged() {
    if (!_isBatchUpdating) {
      notifyListeners();
    }
  }

  void setScanMode(TopicScanMode value) {
    if (_scanMode == value) return;
    _scanMode = value;
    notifyListeners();
  }

  void setFilterType(FilterType value) {
    if (_filterType == value) return;
    _filterType = value;
    notifyListeners();
  }

  void setSearchScope(SearchScope value) {
    if (_searchScope == value) return;
    _searchScope = value;
    notifyListeners();
  }

  void setLimitResults(bool value) {
    _limitResults = value;
    notifyListeners();
  }

  void setFastTraceEnabled(bool value) {
    if (_fastTraceEnabled == value) return;
    _fastTraceEnabled = value;
    notifyListeners();
  }

  void setStartStrategy(MultiSearchStartStrategy value) {
    if (_startStrategy == value) return;
    _startStrategy = value;
    notifyListeners();
  }

  void setEndStrategy(MultiSearchEndStrategy value) {
    if (_endStrategy == value) return;
    _endStrategy = value;
    notifyListeners();
  }

  void setViewMode(TopicViewMode value) {
    if (_viewMode == value) return;
    _viewMode = value;
    notifyListeners();
  }

  void setInMemorySearchPhrase(String value) {
    if (_inMemorySearchPhrase == value) return;
    _inMemorySearchPhrase = value;
    notifyListeners();
  }

  void setShowNonMatches(bool value) {
    if (_showNonMatches == value) return;
    _showNonMatches = value;
    notifyListeners();
  }

  /// Copies all fetch search and filter criteria from [source] by value into
  /// this controller's own fields and text controllers.
  ///
  /// Does not copy loaded-messages in-memory filter state or active sub-view
  /// mode, since a duplicated tab starts on the Messages view with 0 messages.
  void copySearchConfigFrom(TopicTabSearchController source) {
    _isBatchUpdating = true;
    try {
      _scanMode = source._scanMode;
      _filterType = source._filterType;
      _searchScope = source._searchScope;
      _limitResults = source._limitResults;
      _fastTraceEnabled = source._fastTraceEnabled;
      _startStrategy = source._startStrategy;
      _endStrategy = source._endStrategy;

      filterController.text = source.filterController.text;
      fieldController.text = source.fieldController.text;
      maxResultsController.text = source.maxResultsController.text;
      partitionController.text = source.partitionController.text;
      startOffsetController.text = source.startOffsetController.text;
      startTimestampController.text = source.startTimestampController.text;
      endOffsetController.text = source.endOffsetController.text;
      endTimestampController.text = source.endTimestampController.text;

      final exprText = source.filterExpressionController.text;
      if (exprText.isNotEmpty) {
        filterExpressionController.setText(exprText);
        filterExpressionController.validateNow(notify: false);
        if (source.filterExpressionController.mode ==
            FilterExpressionMode.builder) {
          filterExpressionController.switchMode(FilterExpressionMode.builder);
        }
      } else {
        filterExpressionController.setText('');
      }
    } finally {
      _isBatchUpdating = false;
    }
    notifyListeners();
  }

  /// Resets all fetch search and filter controls back to default values.
  void resetToDefaults({int? defaultResultLimit}) {
    _isBatchUpdating = true;
    try {
      _scanMode = TopicScanMode.latestN;
      _filterType = FilterType.contains;
      _searchScope = SearchScope.both;
      _limitResults = true;
      _fastTraceEnabled = false;
      _startStrategy = MultiSearchStartStrategy.latest;
      _endStrategy = MultiSearchEndStrategy.latest;

      filterController.clear();
      fieldController.clear();
      filterExpressionController.setText('');
      maxResultsController.text =
          (defaultResultLimit ?? _resolveDefaultResultLimit()).toString();
      partitionController.clear();
      startOffsetController.clear();
      startTimestampController.clear();
      endOffsetController.clear();
      endTimestampController.clear();
    } finally {
      _isBatchUpdating = false;
    }
    notifyListeners();
  }

  /// Runs [update] inside a single notification batch.
  void batchUpdate(VoidCallback update) {
    _isBatchUpdating = true;
    try {
      update();
    } finally {
      _isBatchUpdating = false;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    maxResultsController.removeListener(_onMaxResultsChanged);
    filterController.dispose();
    fieldController.dispose();
    filterExpressionController.dispose();
    maxResultsController.dispose();
    partitionController.dispose();
    startOffsetController.dispose();
    startTimestampController.dispose();
    endOffsetController.dispose();
    endTimestampController.dispose();
    super.dispose();
  }
}
