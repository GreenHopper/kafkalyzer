import 'dart:math' as math;
import 'package:material_ui/material_ui.dart';
import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'package:kafkalyzer/src/features/search/domain/filter_field_suggestions.dart';
import 'package:kafkalyzer/src/features/topic/models/duplicate_navigation_target.dart';
import 'package:kafkalyzer/src/features/messages/presentation/messages_view.dart';
import 'package:kafkalyzer/src/ui/date_format_utils.dart';
import 'package:kafkalyzer/src/features/schema/presentation/controllers/schema_controller.dart';
import 'package:kafkalyzer/src/ui/local_schema_error_formatter.dart';
import 'package:kafkalyzer/src/features/schema/presentation/widgets/local_schema_assignment_dialog.dart';
import 'package:kafkalyzer/src/features/schema/data/local_schema_assignment_service.dart';
import 'package:kafkalyzer/src/rust/api/local_schema.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/topic_partition_health_dialog.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/topic_detail_fact_tags.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/topic_detail_header.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/topic_detail_tags.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/topic_detail_progress_tile.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/topic_tag.dart';
import 'package:kafkalyzer/src/features/topic/topic_utils.dart';
import 'package:kafkalyzer/src/features/cluster/presentation/controllers/active_connection_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/message_stream_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_analysis_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_comparison_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/comparison/topic_comparison_view.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_config_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_facts_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_tab_search_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/analysis/topic_analysis_view.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/config/topic_config_view.dart'
    as config_ui;
import 'package:kafkalyzer/src/dependency_injection.dart';
import 'package:kafkalyzer/src/services/settings_service.dart';
import 'package:kafkalyzer/src/services/time_display_settings.dart';
import 'package:kafkalyzer/src/services/topic_config_service.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/rust/api/kafka_metadata.dart';
import 'package:kafkalyzer/src/features/schema/presentation/widgets/topic_schema_inspector_view.dart';
import 'package:kafkalyzer/src/features/search/domain/filter_terms.dart';
import 'package:kafkalyzer/src/features/search/models/topic_scan_mode.dart';
import 'package:kafkalyzer/src/features/search/presentation/widgets/topic_search_bar.dart';
import 'package:kafkalyzer/src/features/search/presentation/controllers/multi_search_controller.dart';

enum StartStrategy { latest, earliest, customOffset, customTimestamp }

class TopicDetailView extends StatefulWidget {
  final TopicMetadata topic;
  final ClusterProfile profile;
  final String? tabId;

  const TopicDetailView({
    super.key,
    required this.topic,
    required this.profile,
    this.tabId,
  });

  @override
  State<TopicDetailView> createState() => _TopicDetailViewState();
}

class _TopicDetailViewState extends State<TopicDetailView>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  FilterFieldSuggestions? _filterSuggestions;

  late final ActiveConnectionController activeController;
  late MessageStreamController streamController;
  late TopicAnalysisController analysisController;
  late TopicComparisonController comparisonController;
  late TopicFactsController factsController;
  late TopicTabSearchController searchController;
  late final SchemaController schemaController;
  late final TimeDisplaySettings _timeDisplaySettings;
  TopicConfigController? _configController;
  LocalSchemaAssignmentService? _localSchemaService;
  StoredTopicLocalSchemas? _storedLocalSchemas;
  LocalSchemaStateResult? _localKeyState;
  LocalSchemaStateResult? _localValueState;

  final GlobalKey<MessagesViewState> _messagesViewKey =
      GlobalKey<MessagesViewState>();
  int _followResetToken = 0;

  void _openSchemaView() {
    if (searchController.viewMode != TopicViewMode.messages) {
      searchController.setViewMode(TopicViewMode.messages);
    }
    _messagesViewKey.currentState?.setActiveView('schema');
  }

  void _handleDuplicateNavigation(DuplicateNavigationTarget target) {
    searchController.batchUpdate(() {
      searchController.setViewMode(TopicViewMode.messages);
      searchController.setFastTraceEnabled(false);

      if (target.filterOccurrences) {
        // Clear partition constraint to scan all partitions
        searchController.partitionController.clear();

        // Configure search filter
        if (target.key != null && target.key!.isNotEmpty) {
          searchController.filterController.text = target.key!;
          searchController.setSearchScope(SearchScope.key);
          searchController.setFilterType(FilterType.exact);
        } else {
          final preview = target.payloadPreview.trim();
          searchController.filterController.text = preview.length > 200
              ? preview.substring(0, 200)
              : preview;
          searchController.setSearchScope(SearchScope.value);
          searchController.setFilterType(FilterType.contains);
        }

        // Configure scan mode to offsetEarliest starting from offset 0
        searchController.setScanMode(TopicScanMode.offsetEarliest);
        searchController.setStartStrategy(MultiSearchStartStrategy.earliest);
        searchController.startOffsetController.text = '0';

        // Ensure sufficient result limit
        final defaultLimit = _defaultResultLimit();
        final currentMax =
            int.tryParse(searchController.maxResultsController.text) ??
            defaultLimit;
        final targetMax = math.max(
          currentMax,
          math.max(defaultLimit, target.count),
        );
        searchController.setLimitResults(true);
        searchController.maxResultsController.text = targetMax.toString();
      } else {
        // Jump to sample message coordinates
        searchController.partitionController.text = target.samplePartition
            .toString();
        searchController.startOffsetController.text = target.sampleOffset
            .toString();
        searchController.setScanMode(TopicScanMode.offsetEarliest);
        searchController.setStartStrategy(
          MultiSearchStartStrategy.customOffset,
        );
      }
    });
    startStreaming();
  }

  void _showKeyRecords(String key, int count) => _handleDuplicateNavigation(
    DuplicateNavigationTarget(
      key: key,
      payloadPreview: '',
      count: count,
      samplePartition: 0,
      sampleOffset: 0,
      scope: DuplicateDetectionScope.keyAndPayload,
    ),
  );

  void _navigateToMessage(int partition, int offset) {
    searchController.batchUpdate(() {
      searchController.setViewMode(TopicViewMode.messages);
      searchController.partitionController.text = partition.toString();
      searchController.startOffsetController.text = offset.toString();
      searchController.setScanMode(TopicScanMode.offsetEarliest);
      searchController.setStartStrategy(MultiSearchStartStrategy.customOffset);
      searchController.setFastTraceEnabled(false);
    });
    startStreaming();
  }

  int _defaultResultLimit() => getIt.isRegistered<SettingsService>()
      ? getIt<SettingsService>().defaultResultLimit.value
      : SettingsService.defaultResultLimitSetting.defaultValue;

  TopicController? topicController;

  TopicMetadata get _currentTopic =>
      topicController?.findTopic(widget.profile, widget.topic.name) ??
      widget.topic;

  String _tabControllerKey() =>
      widget.tabId ?? '${widget.profile.name}:${widget.topic.name}';

  void _bindTabControllers() {
    final key = _tabControllerKey();
    final viewControllers = getIt<TopicController>().viewControllers;
    streamController = viewControllers.stream(key);
    analysisController = viewControllers.analysis(key);
    comparisonController = viewControllers.comparison(key);
    factsController = viewControllers.facts(
      key,
      widget.profile,
      widget.topic.name,
    );
    searchController = viewControllers.search(key);
  }

  @override
  void initState() {
    super.initState();
    activeController = getIt<ActiveConnectionController>();
    _bindTabControllers();
    _timeDisplaySettings = getIt.isRegistered<TimeDisplaySettings>()
        ? getIt<TimeDisplaySettings>()
        : TimeDisplaySettings.fallback;
    schemaController = getIt<SchemaController>();
    _localSchemaService = getIt.isRegistered<LocalSchemaAssignmentService>()
        ? getIt<LocalSchemaAssignmentService>()
        : null;
    _localSchemaService?.addListener(_onLocalSchemaChanged);
    _loadLocalSchemaTagState();
    topicController = getIt.isRegistered<TopicController>()
        ? getIt<TopicController>()
        : null;
    topicController?.ensureConfig(widget.profile, widget.topic.name);
    activeController.addListener(_onActiveConnectionChanged);
    _maybeLoadFactsIfActive();
  }

  @override
  void didUpdateWidget(covariant TopicDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.tabId != oldWidget.tabId ||
        widget.topic.name != oldWidget.topic.name ||
        widget.profile.name != oldWidget.profile.name) {
      _bindTabControllers();
      _maybeLoadFactsIfActive();
    }
  }

  bool _isTabActive() {
    final active = activeController.activeTopic;
    if (active == null) return false;
    if (widget.tabId != null) {
      return active.id == widget.tabId;
    }
    return active.topic.name == widget.topic.name &&
        active.profile.name == widget.profile.name;
  }

  void _onLocalSchemaChanged() {
    _loadLocalSchemaTagState();
  }

  Future<void> _loadLocalSchemaTagState({bool refresh = false}) async {
    final service = _localSchemaService;
    if (service == null) return;
    final stored = await service.getForTopic(
      widget.profile.name,
      widget.topic.name,
    );
    LocalSchemaStateResult? keyState;
    LocalSchemaStateResult? valueState;
    if (stored.key != null) {
      keyState = await service.stateFor(
        widget.profile.name,
        widget.topic.name,
        LocalSchemaSide.key,
        refresh: refresh,
      );
    }
    if (stored.value != null) {
      valueState = await service.stateFor(
        widget.profile.name,
        widget.topic.name,
        LocalSchemaSide.value,
        refresh: refresh,
      );
    }
    if (!mounted) return;
    setState(() {
      _storedLocalSchemas = stored;
      _localKeyState = keyState;
      _localValueState = valueState;
    });
  }

  String _shortFormatLabel(
    AppLocalizations? l10n,
    LocalSchemaFormatDto format,
  ) {
    return switch (format) {
      LocalSchemaFormatDto.avro => l10n?.schemaTypeAvro ?? 'Avro',
      LocalSchemaFormatDto.protobufSource ||
      LocalSchemaFormatDto.protobufDescriptor =>
        l10n?.schemaTypeProtobuf ?? 'Protobuf',
      LocalSchemaFormatDto.jsonSchema => l10n?.schemaTypeJson ?? 'JSON Schema',
    };
  }

  Future<void> _openLocalSchemaDialogFromHeader(LocalSchemaSide side) async {
    final service = _localSchemaService;
    if (service == null) return;
    final existing = _storedLocalSchemas?.forSide(side);
    await showDialog<bool>(
      context: context,
      builder: (context) => LocalSchemaAssignmentDialog(
        side: side,
        existing: existing,
        onSave: (assignment) async {
          await service.saveSide(
            widget.profile.name,
            widget.topic.name,
            side,
            assignment,
          );
          await _loadLocalSchemaTagState(refresh: true);
        },
        onRemove: () async {
          await service.removeSide(
            widget.profile.name,
            widget.topic.name,
            side,
          );
          await _loadLocalSchemaTagState(refresh: true);
        },
      ),
    );
  }

  ({Widget? tag, bool isPinned, double estimatedWidth})
  _buildLocalSchemaFactItem(BuildContext context, AppLocalizations? l10n) {
    final stored = _storedLocalSchemas;
    if (stored == null || !stored.hasAny || l10n == null) {
      return (tag: null, isPinned: false, estimatedWidth: 0);
    }

    final side = stored.value != null
        ? LocalSchemaSide.value
        : LocalSchemaSide.key;
    final assignment = stored.forSide(side)!;
    final stateResult = side == LocalSchemaSide.value
        ? _localValueState
        : _localKeyState;
    final state = stateResult?.state ?? LocalSchemaAssignmentState.unknown;
    final hasError =
        state != LocalSchemaAssignmentState.usable &&
        state != LocalSchemaAssignmentState.unknown;

    final typeLabel = _shortFormatLabel(l10n, assignment.format);
    final baseText = l10n.localSchemaTagPrefix(typeLabel);
    final text = hasError ? '$baseText !' : baseText;
    final tooltip = stateResult?.error != null
        ? describeLocalDecodeError(
            l10n,
            stateResult!.error!.kind,
            stateResult.error!.detail,
          )
        : assignment.path.split(RegExp(r'[/\\]')).last;

    return (
      tag: Tooltip(
        message: tooltip,
        child: TopicTag(
          text,
          key: const Key('topic_local_schema_tag'),
          isSchema: true,
          onTap: () => _openLocalSchemaDialogFromHeader(side),
        ),
      ),
      isPinned: hasError,
      estimatedWidth: estimateTagWidth(text),
    );
  }

  void _onActiveConnectionChanged() {
    _maybeLoadFactsIfActive();
  }

  void _maybeLoadFactsIfActive() {
    if (_isTabActive()) {
      factsController.loadFacts();
    }
  }

  @override
  void dispose() {
    _localSchemaService?.removeListener(_onLocalSchemaChanged);
    activeController.removeListener(_onActiveConnectionChanged);
    _configController?.dispose();
    super.dispose();
  }

  TopicConfigController _ensureConfigController() {
    final existing = _configController;
    if (existing != null) {
      existing.ensureLoaded();
      return existing;
    }
    final controller = TopicConfigController(
      service: getIt<TopicConfigService>(),
      leftProfile: widget.profile,
      leftTopic: widget.topic.name,
    )..ensureLoaded();
    _configController = controller;
    return controller;
  }

  int? _convertToTimestamp(String text) {
    if (text.isEmpty) return null;
    final date = DateFormatUtils.parseDateTime(context, text);
    if (date != null) return date.millisecondsSinceEpoch;
    return int.tryParse(text);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return AnimatedBuilder(
      animation: Listenable.merge([
        activeController,
        streamController,
        searchController,
        ?topicController,
      ]),
      builder: (context, child) {
        final messages = streamController.messages;
        final colorScheme = Theme.of(context).colorScheme;
        final viewMode = searchController.viewMode;

        return Column(
          children: [
            Material(
              color: colorScheme.surface,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: colorScheme.outlineVariant.withValues(alpha: 0.5),
                    ),
                  ),
                ),
                child: TopicDetailHeader(
                  topicName: widget.topic.name,
                  profile: widget.profile,
                  topicController: topicController,
                  factsController: factsController,
                  viewMode: viewMode,
                  onViewModeChanged: searchController.setViewMode,
                  onSelectConfig: () {
                    _ensureConfigController();
                    searchController.setViewMode(TopicViewMode.config);
                  },
                  onClose: () {
                    final isRunning =
                        streamController.isStreaming ||
                        analysisController.isAnalyzing ||
                        comparisonController.isComparing;
                    confirmCloseTab(
                      context,
                      isOperationRunning: isRunning,
                      onClose: () {
                        if (widget.tabId != null) {
                          activeController.closeTopicTab(widget.tabId!);
                        } else {
                          activeController.closeTopic(
                            widget.topic,
                            widget.profile.name,
                          );
                        }
                      },
                    );
                  },
                  showSchema: hasSchema(
                    schemaController,
                    widget.profile,
                    widget.topic.name,
                  ),
                  onOpenSchema: _openSchemaView,
                  tags: TopicDetailTags(
                    profile: widget.profile,
                    topic: _currentTopic,
                    topicController: topicController,
                    factsController: factsController,
                    schemaController: schemaController,
                    timeDisplaySettings: _timeDisplaySettings,
                    localSchemaFact: _buildLocalSchemaFactItem(
                      context,
                      AppLocalizations.of(context),
                    ),
                    onOpenPartitionHealthDialog: () =>
                        _openPartitionHealthDialog(context),
                  ),
                  progressTile: TopicDetailProgressTile(
                    stream: streamController,
                    onStart: startStreaming,
                  ),
                ),
              ),
            ),
            if (viewMode == TopicViewMode.messages) ...[
              TopicSearchBar(
                scanMode: searchController.scanMode,
                onScanModeChanged: searchController.setScanMode,
                quickFilterController: searchController.filterController,
                fieldController: searchController.fieldController,
                filterType: searchController.filterType,
                onFilterTypeChanged: searchController.setFilterType,
                searchScope: searchController.searchScope,
                onSearchScopeChanged: searchController.setSearchScope,
                limitResults: searchController.limitResults,
                onLimitResultsChanged: searchController.setLimitResults,
                maxResultsController: searchController.maxResultsController,
                partitionController: searchController.partitionController,
                fastTraceEnabled: searchController.fastTraceEnabled,
                onFastTraceEnabledChanged: searchController.setFastTraceEnabled,
                partitionCount: _currentTopic.metadataKnown
                    ? _currentTopic.partitionCount
                    : null,
                startStrategy: searchController.startStrategy,
                onStartStrategyChanged: searchController.setStartStrategy,
                startOffsetController: searchController.startOffsetController,
                startTimestampController:
                    searchController.startTimestampController,
                endStrategy: searchController.endStrategy,
                onEndStrategyChanged: searchController.setEndStrategy,
                endOffsetController: searchController.endOffsetController,
                endTimestampController: searchController.endTimestampController,
                onStart: startStreaming,
                filterExpressionController:
                    searchController.filterExpressionController,
                filterSuggestions: _filterSuggestions,
                isActive: _isTabActive(),
                schemaFieldsFetcher: () => schemaController.fetchSchemaFields(
                  widget.profile,
                  widget.topic.name,
                ),
              ),
              Expanded(
                child: MessagesView(
                  key: _messagesViewKey,
                  preferencesKey: "topic_detail_view_mode",
                  messages: messages,
                  onFetchLatest: startStreaming,
                  isStreaming: streamController.isStreaming,
                  errorMessage: streamController.error,
                  profile: widget.profile,
                  showFollowControl: true,
                  followResetToken: _followResetToken,
                  initialSearchPhrase: searchController.inMemorySearchPhrase,
                  onSearchPhraseChanged:
                      searchController.setInMemorySearchPhrase,
                  initialShowNonMatches: searchController.showNonMatches,
                  onShowNonMatchesChanged: searchController.setShowNonMatches,
                  schemaViewBuilderWithPin:
                      (context, searchPhrase, onPinToColumn) {
                        return TopicSchemaInspectorView(
                          profile: widget.profile,
                          topicName: widget.topic.name,
                          searchPhrase: searchPhrase,
                          controller: schemaController,
                          onPinToColumn: onPinToColumn,
                          onFilterByField: (field) {
                            searchController.fieldController.text = field;
                            setState(() {});
                          },
                        );
                      },
                  schemaTabBuilder: (context, message, subject, version) {
                    return TopicSchemaInspectorView(
                      profile: widget.profile,
                      topicName: message.topic,
                      initialSubject: subject,
                      initialVersion: version,
                      isEmbedded: true,
                      controller: schemaController,
                      onPinToColumn: null,
                    );
                  },
                  onJumpToOriginalMessage: (topicName, partition, offset) {
                    final active = getIt<ActiveConnectionController>();
                    openTopicByNameWithFeedback(
                      controller: active,
                      profile: widget.profile,
                      topicName: topicName,
                      messenger: ScaffoldMessenger.maybeOf(context),
                      l10n: AppLocalizations.of(context),
                    );
                  },
                ),
              ),
            ] else if (viewMode == TopicViewMode.analysis) ...[
              Expanded(
                child: TopicAnalysisView(
                  topic: widget.topic,
                  profile: widget.profile,
                  controller: analysisController,
                  onNavigateToTarget: _handleDuplicateNavigation,
                  onNavigateToMessage: _navigateToMessage,
                ),
              ),
            ] else if (viewMode == TopicViewMode.compare) ...[
              Expanded(
                child: TopicComparisonView(
                  profile: widget.profile,
                  topicName: widget.topic.name,
                  controller: comparisonController,
                  onOpenMessage: _navigateToMessage,
                  onShowKeyRecords: _showKeyRecords,
                ),
              ),
            ] else ...[
              Expanded(
                child: config_ui.TopicConfigView(
                  controller: _ensureConfigController(),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  void _openPartitionHealthDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (dialogContext) => TopicPartitionHealthDialog(
        profile: widget.profile,
        topicName: widget.topic.name,
        cleanupPolicy: _currentTopic.cleanupPolicy,
        onOpenAnalysis: () {
          Navigator.of(dialogContext).pop();
          if (mounted) {
            searchController.setViewMode(TopicViewMode.analysis);
          }
        },
      ),
    );
  }

  void startStreaming() {
    setState(() {
      _followResetToken++;
    });
    int? startOffset;
    int? startTimestamp;

    if (searchController.startStrategy ==
        MultiSearchStartStrategy.customOffset) {
      startOffset = int.tryParse(searchController.startOffsetController.text);
    } else if (searchController.startStrategy ==
        MultiSearchStartStrategy.customTimestamp) {
      final date = DateFormatUtils.parseDateTime(
        context,
        searchController.startTimestampController.text,
      );
      if (date != null) {
        startTimestamp = date.millisecondsSinceEpoch;
      } else {
        startTimestamp = int.tryParse(
          searchController.startTimestampController.text,
        );
      }
    } else if (searchController.startStrategy ==
        MultiSearchStartStrategy.earliest) {
      startOffset = 0;
    }

    int? endOffset;
    int? endTimestamp;

    if (searchController.endStrategy == MultiSearchEndStrategy.customOffset) {
      endOffset = int.tryParse(searchController.endOffsetController.text);
    } else if (searchController.endStrategy ==
        MultiSearchEndStrategy.customTimestamp) {
      endTimestamp = _convertToTimestamp(
        searchController.endTimestampController.text,
      );
    }

    final parsedTerms = splitFilterTerms(
      searchController.filterController.text,
    );
    final exprText = searchController.filterExpressionController.text.trim();
    streamController.startStreaming(
      widget.profile,
      widget.topic.name,
      filterTerms: parsedTerms.isNotEmpty ? parsedTerms : null,
      filterField: searchController.fieldController.text.isNotEmpty
          ? searchController.fieldController.text
          : null,
      filterType: searchController.filterType,
      searchScope: searchController.searchScope,
      filterExpression: exprText.isNotEmpty ? exprText : null,
      fastTraceEnabled: searchController.fastTraceEnabled,
      startOffset: startOffset,
      startTimestamp: startTimestamp,
      startPartition: searchController.fastTraceEnabled
          ? null
          : int.tryParse(searchController.partitionController.text),
      maxResults: searchController.limitResults
          ? int.tryParse(searchController.maxResultsController.text)
          : null,
      endOffset: endOffset,
      endTimestamp: endTimestamp,
      runForever: searchController.endStrategy == MultiSearchEndStrategy.live,
      startFromTail:
          searchController.startStrategy == MultiSearchStartStrategy.latest,
    );
  }
}
