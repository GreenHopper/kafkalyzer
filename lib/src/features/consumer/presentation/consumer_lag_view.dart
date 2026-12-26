import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:intl/intl.dart';
import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'package:kafkalyzer/src/dependency_injection.dart';
import 'package:kafkalyzer/src/features/cluster/presentation/controllers/active_connection_controller.dart';
import 'package:kafkalyzer/src/features/consumer/application/consumer_group_directory.dart';
import 'package:kafkalyzer/src/features/navigation/main_navigation_controller.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/services/kafka_metadata_service.dart';
import 'package:kafkalyzer/src/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:watch_it/watch_it.dart';
import 'group_details_view.dart';
import 'widgets/group_lag_badge.dart';
import 'widgets/lag_trend.dart';
import 'widgets/group_estimate_badge.dart';
import 'widgets/consumer_group_controls.dart';
import 'widgets/kpi_card.dart';
import '../domain/consumer_lag_calculator.dart';
import '../domain/consumer_lag_estimate.dart';

enum ConsumerGroupSortType {
  nameAsc,
  nameDesc,
  lagAsc,
  lagDesc,
  stateAsc,
  stateDesc,
  protocolAsc,
  protocolDesc,
  consumersAsc,
  consumersDesc,
  topicsAsc,
  topicsDesc,
  processedAsc,
  processedDesc,
}

class ConsumerLagView extends WatchingStatefulWidget {
  final DateTime Function() clock;

  /// Session-wide state and services this screen reads. When left null the
  /// screen falls back to the application container, so call sites stay
  /// unchanged; a test passes its own instance instead.
  final ActiveConnectionController? activeConnection;
  final MainNavigationController? navigation;
  final SettingsService? settings;
  final KafkaMetadataService? kafkaMetadata;
  final ConsumerGroupDirectory? groupDirectory;

  const ConsumerLagView({
    super.key,
    this.clock = DateTime.now,
    this.activeConnection,
    this.navigation,
    this.settings,
    this.kafkaMetadata,
    this.groupDirectory,
  });

  @override
  State<ConsumerLagView> createState() => _ConsumerLagViewState();
}

class _ConsumerLagViewState extends State<ConsumerLagView> {
  final TextEditingController _searchController = TextEditingController();
  ClusterProfile? _lastProfile;
  List<ConsumerGroupLag> _lags = [];
  bool _isLoading = false;
  String? _errorMessage;
  String _filterText = "";
  int _refreshIntervalSeconds = 30;
  Timer? _refreshTimer;
  int _sortColumnIndex = 0;
  bool _sortAscending = true;
  String _statusFilter = "All";
  Duration? _lastFetchDuration;
  final Set<String> _loadingGroupIds = {};
  final Set<String> _loadedGroupIds = {};
  final Set<String> _failedGroupIds = {};
  final Map<String, String> _groupErrors = {};
  final Map<String, List<TopicPartitionLag>> _cachedPartitionLags = {};
  final Map<String, int> _groupIndexById = {};
  int _activeLagQueries = 0;
  static const int _lagChunkSize = 20;
  final Set<String> _queuedGroupIds = {};
  StreamSubscription<List<ConsumerGroupLag>>? _lagStreamSub;
  int _maxConcurrentLagQueries = 5;
  bool _isCycleRunning = false;
  int _fetchGeneration = 0;

  // Track previous partition lags for calculating deltas: groupId -> (topic-partition -> lag)
  final Map<String, Map<String, int>> _previousLags = {};
  // Track computed group-level delta: groupId -> delta value
  final Map<String, int> _groupDeltas = {};
  // Track computed partition-level deltas: groupId -> (topic-partition -> delta)
  final Map<String, Map<String, int>> _partitionDeltas = {};

  // Retained lag readings, oldest first. The trend line needs a short history,
  // anything older is not shown anywhere.
  static const int _lagHistoryLength = 20;
  final Map<String, List<int>> _groupLagHistory = {};
  final Map<String, Map<String, List<int>>> _partitionLagHistory = {};
  final Map<String, List<TimestampedLag>> _groupTimestampedLagHistory = {};
  final Map<String, ConsumerLagEstimate> _groupEstimates = {};

  // Lag in messages at which a group is marked; 0 disables the marking.
  int _lagWarnThreshold = 0;
  String? _pendingRevealGroupId;
  String? _revealedGroupId;
  int _revealNonce = 0;

  void _appendLagReading(String groupId, Map<String, int> readings, int total) {
    final now = widget.clock();
    final groupHistory = _groupLagHistory.putIfAbsent(groupId, () => []);
    groupHistory.add(total);
    if (groupHistory.length > _lagHistoryLength) groupHistory.removeAt(0);

    final timestampedHistory = _groupTimestampedLagHistory.putIfAbsent(
      groupId,
      () => [],
    );
    timestampedHistory.add(TimestampedLag(timestamp: now, lag: total));
    if (timestampedHistory.length > _lagHistoryLength) {
      timestampedHistory.removeAt(0);
    }

    _groupEstimates[groupId] = ConsumerLagEstimate.compute(
      currentLag: total,
      history: timestampedHistory,
    );

    final partitionHistory = _partitionLagHistory.putIfAbsent(
      groupId,
      () => {},
    );
    for (final entry in readings.entries) {
      final series = partitionHistory.putIfAbsent(entry.key, () => []);
      series.add(entry.value);
      if (series.length > _lagHistoryLength) series.removeAt(0);
    }
  }

  String _trendTooltip(AppLocalizations l10n, List<int> readings) {
    if (readings.length < 2) return '';
    final highest = readings.reduce((a, b) => a > b ? a : b);
    final lowest = readings.reduce((a, b) => a < b ? a : b);
    return l10n.lagTrendTooltip(
      readings.map(_formatNum).join(', '),
      _formatNum(highest),
      _formatNum(lowest),
    );
  }

  String _formatNum(num value) {
    final locale = Localizations.localeOf(context).toString();
    return NumberFormat.decimalPattern(locale).format(value);
  }

  @override
  void initState() {
    super.initState();
    _searchController.addListener(_onSearchChanged);
    _loadConcurrencyLimit();
    final navigation = _navigation;
    if (navigation != null) {
      navigation.addListener(_consumeNavigationRequest);
      _consumeNavigationRequest();
    }
  }

  ActiveConnectionController get _activeConnection =>
      widget.activeConnection ?? getIt<ActiveConnectionController>();

  SettingsService get _settings => widget.settings ?? getIt<SettingsService>();

  KafkaMetadataService get _kafkaMetadata =>
      widget.kafkaMetadata ?? getIt<KafkaMetadataService>();

  /// Optional: the screen works without the navigation controller, which is why
  /// the old code probed the container for it.
  MainNavigationController? get _navigation =>
      widget.navigation ??
      (getIt.isRegistered<MainNavigationController>()
          ? getIt<MainNavigationController>()
          : null);

  ConsumerGroupDirectory? get _groupDirectory =>
      widget.groupDirectory ??
      (getIt.isRegistered<ConsumerGroupDirectory>()
          ? getIt<ConsumerGroupDirectory>()
          : null);

  Future<void> _loadConcurrencyLimit() async {
    final prefs = await SharedPreferences.getInstance();
    final limit = SettingsService.readInt(
      prefs,
      SettingsService.maxConcurrentLagQueriesSetting,
    );
    final threshold = await _settings.lagWarnThreshold();
    if (mounted) {
      setState(() {
        _maxConcurrentLagQueries = limit;
        _lagWarnThreshold = threshold;
      });
    }
  }

  @override
  void dispose() {
    _cancelActiveLagStream();
    _navigation?.removeListener(_consumeNavigationRequest);
    _searchController.removeListener(_onSearchChanged);
    _searchController.dispose();
    _refreshTimer?.cancel();
    super.dispose();
  }

  void _cancelActiveLagStream() {
    final sub = _lagStreamSub;
    _lagStreamSub = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }
    _activeLagQueries = 0;
    _queuedGroupIds.clear();
    _loadingGroupIds.clear();
  }

  void _rebuildGroupIndex() {
    _groupIndexById
      ..clear()
      ..addEntries(
        _lags.asMap().entries.map((e) => MapEntry(e.value.groupId, e.key)),
      );
  }

  void _consumeNavigationRequest() {
    if (!mounted) return;
    final navigation = _navigation;
    if (navigation == null) return;
    final groupId = navigation.takeConsumerGroupRequest();
    if (groupId == null) return;

    if (_lags.isEmpty && (_isCycleRunning || _lastProfile == null)) {
      setState(() {
        _pendingRevealGroupId = groupId;
        _statusFilter = 'All';
      });
      _searchController.text = groupId;
    } else {
      _revealGroup(groupId);
    }
  }

  void _revealGroup(String groupId) {
    final exists = _lags.any((g) => g.groupId == groupId);
    setState(() {
      _statusFilter = 'All';
      _filterText = groupId;
      _revealedGroupId = exists ? groupId : null;
      _revealNonce++;
    });
    if (_searchController.text != groupId) {
      _searchController.text = groupId;
    }
    if (!exists && mounted) {
      final l10n = AppLocalizations.of(context)!;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(
            SnackBar(content: Text(l10n.consumerGroupNotFound(groupId))),
          );
      });
    }
  }

  void _onSearchChanged() {
    setState(() {
      _filterText = _searchController.text;
    });
    final profile = _activeConnection.activeProfile;
    if (profile != null && !_isCycleRunning) {
      _streamUnloadedGroups(_filteredLagsFor(_lags), profile, _fetchGeneration);
    }
  }

  List<ConsumerGroupLag> _filteredLagsFor(List<ConsumerGroupLag> source) {
    return source.where((group) {
      final matchesSearch = group.groupId.toLowerCase().contains(
        _filterText.toLowerCase(),
      );
      final matchesStatus =
          _statusFilter == 'All' ||
          group.state.toLowerCase() == _statusFilter.toLowerCase();
      return matchesSearch && matchesStatus;
    }).toList();
  }

  Future<void> _fetchLags(ClusterProfile profile) async {
    if (!mounted || _isCycleRunning) return;
    _loadConcurrencyLimit();

    final activeController = _activeConnection;
    final generation = ++_fetchGeneration;
    _isCycleRunning = true;
    _cancelActiveLagStream();

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    final stopwatch = Stopwatch()..start();
    try {
      final lags = await _kafkaMetadata.fetchConsumerGroups(profile: profile);
      stopwatch.stop();
      if (!mounted ||
          generation != _fetchGeneration ||
          activeController.activeProfile != profile) {
        return;
      }
      final directory = _groupDirectory;
      if (directory != null) {
        directory.record(profile.name, lags.map((l) => l.groupId));
      }
      setState(() {
        _lags = List<ConsumerGroupLag>.of(lags);
        _rebuildGroupIndex();
        _lastFetchDuration = stopwatch.elapsed;
        _isLoading = false;
        _loadingGroupIds.clear();
        _loadedGroupIds.clear();
        _failedGroupIds.clear();
        _groupErrors.clear();
        _queuedGroupIds.clear();
        _partitionDeltas.clear();
        _activeLagQueries = 0;
      });
      if (_pendingRevealGroupId != null) {
        final pending = _pendingRevealGroupId!;
        _pendingRevealGroupId = null;
        _revealGroup(pending);
      }
      final started = _streamUnloadedGroups(
        _filteredLagsFor(lags),
        profile,
        generation,
        ownsCycle: true,
      );
      if (!started && generation == _fetchGeneration) {
        setState(() {
          _isCycleRunning = false;
        });
      }
    } catch (e) {
      stopwatch.stop();
      if (!mounted ||
          generation != _fetchGeneration ||
          activeController.activeProfile != profile) {
        return;
      }
      setState(() {
        _errorMessage = e.toString();
        _isLoading = false;
        _isCycleRunning = false;
      });
    }
  }

  int? _calculateLagDelta(String groupId, List<TopicPartitionLag> newLags) {
    final oldLagsMap = _previousLags[groupId];
    if (oldLagsMap == null) {
      return null;
    }
    int totalDelta = 0;
    for (final lag in newLags) {
      if (lag.status != PartitionLagStatus.known) continue;
      final key = "${lag.topic}-${lag.partition}";
      final oldLag = oldLagsMap[key];
      if (oldLag != null) {
        totalDelta += (lag.lag.toInt() - oldLag);
      }
    }
    return totalDelta;
  }

  bool _streamUnloadedGroups(
    List<ConsumerGroupLag> groups,
    ClusterProfile profile,
    int generation, {
    bool ownsCycle = false,
  }) {
    if (!mounted || generation != _fetchGeneration) return false;
    final activeController = _activeConnection;
    if (activeController.activeProfile != profile) return false;

    final toLoad = <String>[];
    for (final g in groups) {
      if (_loadingGroupIds.contains(g.groupId) ||
          _loadedGroupIds.contains(g.groupId) ||
          _failedGroupIds.contains(g.groupId) ||
          _queuedGroupIds.contains(g.groupId)) {
        continue;
      }
      toLoad.add(g.groupId);
    }
    if (toLoad.isEmpty) {
      return false;
    }

    _cancelActiveLagStream();
    final concurrency = _maxConcurrentLagQueries.clamp(1, 16);
    final pendingIds = Set<String>.from(toLoad);

    setState(() {
      if (ownsCycle) {
        _isCycleRunning = true;
      }
      _loadingGroupIds.addAll(toLoad);
      _queuedGroupIds.addAll(toLoad);
      _activeLagQueries = toLoad.length.clamp(1, concurrency);
    });

    final stream = _kafkaMetadata.streamConsumerGroupLags(
      profile: profile,
      groupIds: toLoad,
      maxConcurrency: concurrency,
      chunkSize: _lagChunkSize,
    );

    _lagStreamSub = stream.listen(
      (updatedGroups) {
        if (!mounted ||
            generation != _fetchGeneration ||
            activeController.activeProfile != profile) {
          return;
        }
        setState(() {
          _applyLagBatch(updatedGroups, pendingIds, concurrency);
        });
      },
      onError: (Object e) {
        if (!mounted ||
            generation != _fetchGeneration ||
            activeController.activeProfile != profile) {
          return;
        }
        setState(() {
          for (final groupId in pendingIds) {
            _loadingGroupIds.remove(groupId);
            _queuedGroupIds.remove(groupId);
            _failedGroupIds.add(groupId);
            _groupErrors[groupId] = e.toString();
          }
          pendingIds.clear();
          _activeLagQueries = 0;
          _lagStreamSub = null;
          if (ownsCycle) {
            _isCycleRunning = false;
          }
        });
      },
      onDone: () {
        if (!mounted ||
            generation != _fetchGeneration ||
            activeController.activeProfile != profile) {
          return;
        }
        setState(() {
          for (final groupId in pendingIds) {
            _loadingGroupIds.remove(groupId);
            _queuedGroupIds.remove(groupId);
          }
          pendingIds.clear();
          _activeLagQueries = 0;
          _lagStreamSub = null;
          if (ownsCycle) {
            _isCycleRunning = false;
          }
        });
      },
      cancelOnError: true,
    );
    return true;
  }

  void _applyLagBatch(
    List<ConsumerGroupLag> updatedGroups,
    Set<String> pendingIds,
    int concurrency,
  ) {
    for (final updatedGroup in updatedGroups) {
      final groupId = updatedGroup.groupId;
      _loadingGroupIds.remove(groupId);
      _queuedGroupIds.remove(groupId);
      pendingIds.remove(groupId);
      final idx = _groupIndexById[groupId];
      if (idx != null && idx < _lags.length) {
        _lags[idx] = updatedGroup;
      }

      if (updatedGroup.lagError != null && updatedGroup.lagError!.isNotEmpty) {
        _failedGroupIds.add(groupId);
        _loadedGroupIds.remove(groupId);
        _groupErrors[groupId] = updatedGroup.lagError!;
        continue;
      }

      _failedGroupIds.remove(groupId);
      _groupErrors.remove(groupId);
      _loadedGroupIds.add(groupId);
      _cachedPartitionLags[groupId] = updatedGroup.partitionLags;

      final summary = summarizeGroupLag(updatedGroup);
      if (summary.totalLag != null) {
        final delta = _calculateLagDelta(groupId, updatedGroup.partitionLags);
        if (delta != null) {
          _groupDeltas[groupId] = delta;
        }

        final oldLags = _previousLags[groupId];
        final groupPartitionDeltas = <String, int>{};
        for (final lag in updatedGroup.partitionLags) {
          if (lag.status != PartitionLagStatus.known) continue;
          final key = "${lag.topic}-${lag.partition}";
          final oldLag = oldLags?[key];
          if (oldLag != null) {
            groupPartitionDeltas[key] = lag.lag.toInt() - oldLag;
          }
        }
        if (oldLags != null) {
          _partitionDeltas[groupId] = groupPartitionDeltas;
        }

        final newLagsMap = <String, int>{};
        for (final lag in updatedGroup.partitionLags) {
          if (lag.status != PartitionLagStatus.known) continue;
          newLagsMap["${lag.topic}-${lag.partition}"] = lag.lag.toInt();
        }
        _previousLags[groupId] = newLagsMap;
        _appendLagReading(groupId, newLagsMap, summary.totalLag!);
      }
    }
    _activeLagQueries = pendingIds.isEmpty
        ? 0
        : pendingIds.length.clamp(1, concurrency);
  }

  Future<void> _retryGroup(String groupId, ClusterProfile profile) async {
    final generation = _fetchGeneration;
    final activeController = _activeConnection;
    setState(() {
      _failedGroupIds.remove(groupId);
      _groupErrors.remove(groupId);
      _loadedGroupIds.remove(groupId);
      _loadingGroupIds.add(groupId);
      _activeLagQueries = (_activeLagQueries + 1).clamp(1, 16);
    });
    try {
      final updatedGroups = await _kafkaMetadata.fetchConsumerGroupLags(
        profile: profile,
        groupIds: [groupId],
      );
      if (!mounted ||
          generation != _fetchGeneration ||
          activeController.activeProfile != profile) {
        return;
      }
      setState(() {
        _applyLagBatch(updatedGroups, <String>{groupId}, 1);
      });
    } catch (e) {
      if (!mounted ||
          generation != _fetchGeneration ||
          activeController.activeProfile != profile) {
        return;
      }
      setState(() {
        _loadingGroupIds.remove(groupId);
        _failedGroupIds.add(groupId);
        _groupErrors[groupId] = e.toString();
        _activeLagQueries = (_activeLagQueries - 1).clamp(0, 16);
      });
    }
  }

  void _updateRefreshInterval(int seconds, ClusterProfile? profile) {
    setState(() {
      _refreshIntervalSeconds = seconds;
    });
    _refreshTimer?.cancel();
    if (profile != null) {
      _fetchLags(profile);
      if (seconds > 0) {
        _refreshTimer = Timer.periodic(Duration(seconds: seconds), (timer) {
          _fetchLags(profile);
        });
      }
    }
  }

  ConsumerGroupLag _withCachedPartitions(ConsumerGroupLag rawGroup) {
    final cachedLags = _cachedPartitionLags[rawGroup.groupId];
    final partitionLags = rawGroup.partitionLags.isNotEmpty
        ? rawGroup.partitionLags
        : (cachedLags ?? const <TopicPartitionLag>[]);
    return ConsumerGroupLag(
      groupId: rawGroup.groupId,
      state: rawGroup.state,
      protocolType: rawGroup.protocolType,
      partitionLags: partitionLags,
      membersCount: rawGroup.membersCount,
      topicsCount: rawGroup.topicsCount,
      members: rawGroup.members,
      unassignedPartitions: rawGroup.unassignedPartitions,
      lagError: _groupErrors[rawGroup.groupId] ?? rawGroup.lagError,
      ownershipKnown: rawGroup.ownershipKnown,
    );
  }

  int? _calculateGroupLag(ConsumerGroupLag group) {
    return knownGroupLag(_withCachedPartitions(group));
  }

  Color _getStateColor(String state) {
    final colorScheme = Theme.of(context).colorScheme;
    final s = state.toLowerCase();
    if (s.contains('stable') || s.contains('active')) {
      return colorScheme.primary;
    } else if (s.contains('empty')) {
      return colorScheme.outline;
    } else if (s.contains('dead') || s.contains('error')) {
      return colorScheme.error;
    }
    return colorScheme.tertiary;
  }

  Widget _buildKpiCards(
    BuildContext context,
    AppLocalizations l10n,
    List<ConsumerGroupLag> filteredLags,
  ) {
    final totalGroups = _lags.length;
    final filteredCount = filteredLags.length;
    final stableGroups = filteredLags.where((g) {
      final s = g.state.toLowerCase();
      return s.contains('stable') || s.contains('active');
    }).length;
    final totalLag = filteredLags.fold(
      0,
      (sum, group) => sum + (_calculateGroupLag(group) ?? 0),
    );
    final loadedCount = filteredLags
        .where((g) => _loadedGroupIds.contains(g.groupId))
        .length;
    final failedOrUnknownCount = filteredLags
        .where(
          (g) =>
              _failedGroupIds.contains(g.groupId) ||
              summarizeGroupLag(_withCachedPartitions(g)).outcome ==
                  GroupLagOutcome.unknown,
        )
        .length;
    final activeQueries = _activeLagQueries;
    final queuedQueries = _queuedGroupIds.length;

    final totalDelta = filteredLags.fold<int>(
      0,
      (sum, group) => sum + (_groupDeltas[group.groupId] ?? 0),
    );
    final String? lagSubtitle;
    if (filteredLags.isNotEmpty &&
        (loadedCount + failedOrUnknownCount) < filteredLags.length) {
      lagSubtitle = l10n.lagGroupsLoadedProgress(
        loadedCount,
        filteredLags.length,
      );
    } else if (failedOrUnknownCount > 0) {
      lagSubtitle = l10n.lagTotalIncomplete;
    } else if (_groupDeltas.isNotEmpty) {
      final formattedDelta = totalDelta > 0
          ? "+${_formatNum(totalDelta)}"
          : _formatNum(totalDelta);
      lagSubtitle = l10n.lagChangeDelta(formattedDelta);
    } else {
      lagSubtitle = null;
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 24.0),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final double cardWidth = (constraints.maxWidth - 48) / 4;
          return IntrinsicHeight(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: cardWidth,
                  child: KpiCard(
                    title: l10n.consumerGroups,
                    value: _formatNum(filteredCount),
                    subtitle: filteredCount < totalGroups
                        ? l10n.ofTotal(_formatNum(totalGroups))
                        : null,
                    icon: Icons.group_work,
                  ),
                ),
                SizedBox(
                  width: cardWidth,
                  child: KpiCard(
                    title: l10n.activeStable,
                    value: _formatNum(stableGroups),
                    subtitle: l10n.idleEmptyCount(
                      _formatNum(filteredCount - stableGroups),
                    ),
                    icon: Icons.check_circle_outline,
                    iconColor: Theme.of(context).colorScheme.primary,
                  ),
                ),
                SizedBox(
                  width: cardWidth,
                  child: KpiCard(
                    title: l10n.totalLag,
                    value: _formatNum(totalLag),
                    subtitle: lagSubtitle,
                    icon: Icons.warning_amber_outlined,
                    iconColor: totalLag > 0
                        ? Theme.of(context).colorScheme.tertiary
                        : Theme.of(context).colorScheme.primary,
                  ),
                ),
                SizedBox(
                  width: cardWidth,
                  child: KpiCard(
                    title: l10n.activeQueries,
                    value: _formatNum(activeQueries),
                    subtitle: l10n.queueCount(queuedQueries),
                    icon: Icons.query_builder,
                    trailing: activeQueries > 0 || queuedQueries > 0
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2.5),
                          )
                        : null,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildConnectingState(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final loadingText = l10n.connectingToCluster;

    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 24),
          Text(
            loadingText,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.outline,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final activeController = watchIt<ActiveConnectionController>();
    final activeProfile = activeController.activeProfile;

    if (activeProfile != _lastProfile) {
      _lastProfile = activeProfile;
      _fetchGeneration++;
      _isCycleRunning = false;
      _cancelActiveLagStream();
      _lags = [];
      _groupIndexById.clear();
      _cachedPartitionLags.clear();
      _queuedGroupIds.clear();
      _loadingGroupIds.clear();
      _loadedGroupIds.clear();
      _failedGroupIds.clear();
      _groupErrors.clear();
      _previousLags.clear();
      _groupDeltas.clear();
      _partitionDeltas.clear();
      _groupLagHistory.clear();
      _partitionLagHistory.clear();
      _groupTimestampedLagHistory.clear();
      _groupEstimates.clear();
      _activeLagQueries = 0;
      if (activeProfile != null) {
        if (_refreshIntervalSeconds > 0) {
          _updateRefreshInterval(_refreshIntervalSeconds, activeProfile);
        } else {
          scheduleMicrotask(() => _fetchLags(activeProfile));
        }
      } else {
        _errorMessage = null;
        _refreshTimer?.cancel();
      }
    }

    final filteredLags = _filteredLagsFor(_lags);

    filteredLags.sort((a, b) {
      int cmp;
      switch (_sortColumnIndex) {
        case 0:
          cmp = a.groupId.toLowerCase().compareTo(b.groupId.toLowerCase());
          break;
        case 1:
          cmp = a.state.toLowerCase().compareTo(b.state.toLowerCase());
          break;
        case 2:
          cmp = a.protocolType.toLowerCase().compareTo(
            b.protocolType.toLowerCase(),
          );
          break;
        case 3:
          cmp = a.membersCount.compareTo(b.membersCount);
          break;
        case 4:
          cmp = a.topicsCount.compareTo(b.topicsCount);
          break;
        case 6:
          final deltaA = _groupDeltas[a.groupId] ?? 0;
          final deltaB = _groupDeltas[b.groupId] ?? 0;
          cmp = deltaA.compareTo(deltaB);
          break;
        case 5:
        default:
          final lagA = _calculateGroupLag(a);
          final lagB = _calculateGroupLag(b);
          if (lagA == null && lagB == null) return 0;
          if (lagA == null) return 1;
          if (lagB == null) return -1;
          cmp = lagA.compareTo(lagB);
          break;
      }
      return _sortAscending ? cmp : -cmp;
    });

    return Scaffold(
      body: Padding(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(context, l10n, activeProfile),
            const SizedBox(height: 24),
            if (activeProfile != null && !activeController.isConnecting)
              _buildKpiCards(context, l10n, filteredLags),
            ConsumerGroupControls(
              activeProfile: activeProfile,
              searchController: _searchController,
              statusFilter: _statusFilter,
              refreshIntervalSeconds: _refreshIntervalSeconds,
              l10n: l10n,
              onClusterChanged: (profile) {
                if (profile != null) {
                  activeController.connect(profile);
                }
              },
              onStatusFilterChanged: (val) {
                setState(() {
                  _statusFilter = val;
                });
                if (activeProfile != null && !_isCycleRunning) {
                  _streamUnloadedGroups(
                    _filteredLagsFor(_lags),
                    activeProfile,
                    _fetchGeneration,
                  );
                }
              },
              onRefreshIntervalChanged: (val) {
                _updateRefreshInterval(val, activeProfile);
              },
            ),
            const SizedBox(height: 16),
            if (_errorMessage == null &&
                _lags.isNotEmpty &&
                _lastFetchDuration != null &&
                !activeController.isConnecting)
              Padding(
                padding: const EdgeInsets.only(bottom: 16.0),
                child: _buildFetchStatusMessage(context),
              ),

            if (_errorMessage != null &&
                activeProfile != null &&
                !activeController.isConnecting)
              _buildErrorBanner(context, activeProfile),
            Expanded(
              child: activeController.isConnecting
                  ? _buildConnectingState(context)
                  : (activeProfile == null
                        ? _buildNoClusterSelected(context, l10n)
                        : (_isLoading && _lags.isEmpty
                              ? _buildLoadingState(context)
                              : _buildGroupList(
                                  context,
                                  l10n,
                                  filteredLags,
                                  activeProfile,
                                ))),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLoadingState(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final loadingText = l10n.establishingConnectionOffsets;

    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 24),
          Text(
            loadingText,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.outline,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNoClusterSelected(BuildContext context, AppLocalizations l10n) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: theme.colorScheme.primaryContainer.withValues(alpha: 0.2),
              shape: BoxShape.circle,
            ),
            child: Icon(Icons.hub, size: 64, color: theme.colorScheme.primary),
          ),
          const SizedBox(height: 24),
          Text(
            l10n.pleaseSelectCluster,
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.bold,
              color: theme.colorScheme.onSurface,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            l10n.selectClusterForConsumerLag,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.outline,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFetchStatusMessage(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final seconds = (_lastFetchDuration!.inMilliseconds / 1000.0)
        .toStringAsFixed(1);
    final count = _lags.length;
    final message = l10n.loadedConsumerGroupsSummary(
      _formatNum(count),
      seconds,
    );

    return Row(
      children: [
        Icon(
          Icons.check_circle_outline,
          size: 16,
          color: Theme.of(context).colorScheme.primary,
        ),
        const SizedBox(width: 8),
        Text(
          message,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _buildHeader(
    BuildContext context,
    AppLocalizations l10n,
    ClusterProfile? profile,
  ) {
    return Row(
      children: [
        Text(
          l10n.consumerLag,
          style: Theme.of(
            context,
          ).textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.bold),
        ),
        if (profile != null) ...[
          const SizedBox(width: 16),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.secondaryContainer,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.hub,
                  size: 14,
                  color: Theme.of(context).colorScheme.onSecondaryContainer,
                ),
                const SizedBox(width: 6),
                Text(
                  profile.name,
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSecondaryContainer,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
        ],
        const Spacer(),
        IconButton(
          key: const Key('consumer_lag_refresh_button'),
          icon: _isCycleRunning
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.refresh),
          tooltip: _isCycleRunning
              ? l10n.lagRefreshInProgress
              : l10n.lagRetryAction,
          onPressed: (profile == null || _isCycleRunning)
              ? null
              : () => _fetchLags(profile),
        ),
      ],
    );
  }

  Widget _buildErrorBanner(BuildContext context, ClusterProfile profile) {
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(
            Icons.error_outline,
            color: Theme.of(context).colorScheme.onErrorContainer,
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Text(
              _errorMessage ?? "",
              style: TextStyle(
                color: Theme.of(context).colorScheme.onErrorContainer,
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: AppLocalizations.of(context)?.refreshTooltip ?? 'Refresh',
            color: Theme.of(context).colorScheme.onErrorContainer,
            onPressed: () => _fetchLags(profile),
          ),
        ],
      ),
    );
  }

  Widget _buildHeaderCell(int index, String title, {required int flex}) {
    final isSelected = _sortColumnIndex == index;
    return Expanded(
      flex: flex,
      child: InkWell(
        onTap: () {
          setState(() {
            if (_sortColumnIndex == index) {
              _sortAscending = !_sortAscending;
            } else {
              _sortColumnIndex = index;
              _sortAscending = true;
            }
          });
        },
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 24),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  title,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                    color: isSelected
                        ? Theme.of(context).colorScheme.primary
                        : Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (isSelected) ...[
                const SizedBox(width: 4),
                Icon(
                  _sortAscending ? Icons.arrow_upward : Icons.arrow_downward,
                  size: 14,
                  color: Theme.of(context).colorScheme.primary,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTableHeader(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        border: Border(
          bottom: BorderSide(
            color: Theme.of(context).colorScheme.outlineVariant,
            width: 2,
          ),
        ),
      ),
      padding: const EdgeInsets.only(left: 24, right: 64, top: 12, bottom: 12),
      child: Row(
        children: [
          _buildHeaderCell(0, l10n.groupIdCol, flex: 3),
          _buildHeaderCell(1, l10n.stateCol, flex: 2),
          _buildHeaderCell(2, l10n.protocolCol, flex: 2),
          _buildHeaderCell(3, l10n.consumersCol, flex: 2),
          _buildHeaderCell(4, l10n.topics, flex: 2),
          _buildHeaderCell(5, l10n.totalLag, flex: 2),
          _buildHeaderCell(6, l10n.processedCol, flex: 2),
        ],
      ),
    );
  }

  Widget _buildGroupList(
    BuildContext context,
    AppLocalizations l10n,
    List<ConsumerGroupLag> groups,
    ClusterProfile? activeProfile,
  ) {
    if (groups.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.group_work_outlined,
              size: 48,
              color: Theme.of(context).colorScheme.outline,
            ),
            const SizedBox(height: 16),
            Text(
              l10n.noConsumerGroupsFound,
              style: TextStyle(color: Theme.of(context).colorScheme.outline),
            ),
          ],
        ),
      );
    }

    return Column(
      children: [
        _buildTableHeader(context),
        const SizedBox(height: 8),
        Expanded(
          child: ListView.builder(
            itemCount: groups.length,
            itemBuilder: (context, index) {
              final rawGroup = groups[index];
              final isLoaded = _loadedGroupIds.contains(rawGroup.groupId);
              final isLoading = _loadingGroupIds.contains(rawGroup.groupId);
              final isFailed = _failedGroupIds.contains(rawGroup.groupId);
              final group = _withCachedPartitions(rawGroup);
              final summary = summarizeGroupLag(group);
              final String badgeLabel;
              if (isFailed) {
                badgeLabel = l10n.lagErrorLabel;
              } else if (!isLoaded && group.partitionLags.isEmpty) {
                badgeLabel = "${l10n.lagCol}: -";
              } else if (summary.outcome == GroupLagOutcome.unknown) {
                badgeLabel = l10n.lagUnknown;
              } else if (summary.outcome ==
                  GroupLagOutcome.noCommittedOffsets) {
                badgeLabel = l10n.lagNoCommittedOffsets;
              } else {
                badgeLabel = "${l10n.lagCol}: ${_formatNum(summary.totalLag!)}";
              }

              return Card(
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                  side: BorderSide(
                    color: Theme.of(context).colorScheme.outlineVariant,
                  ),
                ),
                margin: const EdgeInsets.only(bottom: 8),
                clipBehavior: Clip.antiAlias,
                child: ExpansionTile(
                  key: _revealedGroupId == group.groupId
                      ? ValueKey('reveal_${group.groupId}_$_revealNonce')
                      : ValueKey(group.groupId),
                  initiallyExpanded: _revealedGroupId == group.groupId,
                  tilePadding: const EdgeInsets.only(left: 24, right: 24),
                  title: Row(
                    children: [
                      Expanded(
                        flex: 3,
                        child: Text(
                          group.groupId,
                          style: const TextStyle(fontWeight: FontWeight.bold),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: _getStateColor(
                                  group.state,
                                ).withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                group.state,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: _getStateColor(group.state),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          group.protocolType,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          !isLoaded &&
                                  group.membersCount == 0 &&
                                  group.topicsCount == 0 &&
                                  group.members.isEmpty
                              ? '-'
                              : _formatNum(group.membersCount),
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          !isLoaded &&
                                  group.membersCount == 0 &&
                                  group.topicsCount == 0 &&
                                  group.members.isEmpty
                              ? '-'
                              : _formatNum(group.topicsCount),
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: GroupLagBadge(
                                  totalLag: summary.totalLag ?? 0,
                                  isLoading: isLoading,
                                  isLoaded: isLoaded,
                                  isFailed: isFailed,
                                  hasPreviousValue:
                                      group.partitionLags.isNotEmpty,
                                  labelText: badgeLabel,
                                  outcome: isLoaded ? summary.outcome : null,
                                  errorReason:
                                      _groupErrors[group.groupId] ??
                                      group.lagError,
                                  l10n: l10n,
                                  warnThreshold: _lagWarnThreshold,
                                  warnTooltip: l10n.lagOverThreshold(
                                    _formatNum(_lagWarnThreshold),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              LagTrend(
                                key: Key('group_lag_trend_${group.groupId}'),
                                readings:
                                    _groupLagHistory[group.groupId] ?? const [],
                                tooltip: _trendTooltip(
                                  l10n,
                                  _groupLagHistory[group.groupId] ?? const [],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: GroupEstimateBadge(
                            key: Key('group_estimate_${group.groupId}'),
                            delta: _groupDeltas[group.groupId],
                            formattedDelta: _groupDeltas[group.groupId] != null
                                ? (_groupDeltas[group.groupId]! > 0
                                      ? "+${_formatNum(_groupDeltas[group.groupId]!)}"
                                      : _formatNum(
                                          _groupDeltas[group.groupId]!,
                                        ))
                                : "",
                            estimate: _groupEstimates[group.groupId],
                            l10n: l10n,
                          ),
                        ),
                      ),
                    ],
                  ),
                  children: [
                    const Divider(height: 1),
                    GroupDetailsView(
                      profile: activeProfile!,
                      group: group,
                      partitionDeltas: _partitionDeltas[group.groupId],
                      partitionTrends: _partitionLagHistory[group.groupId],
                      lagWarnThreshold: _lagWarnThreshold,
                      l10n: l10n,
                      lagError: _groupErrors[group.groupId] ?? group.lagError,
                      onRetry: () => _retryGroup(group.groupId, activeProfile),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
