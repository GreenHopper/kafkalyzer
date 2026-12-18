import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'package:kafkalyzer/src/features/cluster/data/recent_topics_service.dart';
import 'package:kafkalyzer/src/features/cluster/presentation/controllers/active_connection_controller.dart';
import 'package:kafkalyzer/src/features/cluster/presentation/controllers/cluster_list_controller.dart';
import 'package:kafkalyzer/src/features/explorer/presentation/controllers/cluster_overview_controller.dart';
import 'package:kafkalyzer/src/features/explorer/presentation/explorer_view.dart';
import 'package:kafkalyzer/src/features/schema/presentation/controllers/schema_controller.dart';
import 'package:kafkalyzer/src/features/search/models/topic_scan_mode.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/message_stream_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/controllers/topic_controller.dart';
import 'package:kafkalyzer/src/features/topic/presentation/widgets/topic_detail_header.dart';
import 'package:kafkalyzer/src/rust/api/kafka_consumer.dart';
import 'package:kafkalyzer/src/rust/api/kafka_metadata.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/rust/api/profile_tools.dart';
import 'package:kafkalyzer/src/services/cluster_profile_tools.dart';
import 'package:kafkalyzer/src/services/kafka_metadata_service.dart';
import 'package:kafkalyzer/src/services/session_restore_service.dart';
import 'package:kafkalyzer/src/services/topic_store.dart';
import 'package:logger/logger.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoOpClusterProfileTools extends ClusterProfileTools {
  const _NoOpClusterProfileTools();

  @override
  List<BootstrapServerIssue> validateBootstrapServers(String raw) => const [];
}

class _FakeMetadataService implements KafkaMetadataService {
  final List<TopicMetadata> topics;

  _FakeMetadataService(this.topics);

  @override
  Future<bool> validateConnection({required ClusterProfile profile}) async =>
      true;

  @override
  Future<List<TopicMetadata>> fetchTopics({
    required ClusterProfile profile,
  }) async => topics;

  @override
  Future<List<TopicConfigResult>> describeTopicConfigs({
    required ClusterProfile profile,
    required List<String> topics,
  }) async => [
    for (final t in topics)
      TopicConfigResult(
        topic: t,
        status: TopicConfigStatus.available,
        entries: const [],
      ),
  ];

  @override
  Future<PartitionOffsetDistribution> fetchPartitionOffsets({
    required ClusterProfile profile,
    required String topic,
    int? skewThresholdPercent,
  }) async => PartitionOffsetDistribution(
    topic: topic,
    readAtMs: 0,
    partitions: const [],
    knownSpan: 0,
    complete: true,
    skewStatus: OffsetSkewStatus.balanced,
    skewThresholdPercent: skewThresholdPercent,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

class _FakeClusterListController extends ChangeNotifier
    implements ClusterListController {
  _FakeClusterListController(this._clusters);

  final List<ClusterProfile> _clusters;

  @override
  List<ClusterProfile> get clusters => _clusters;

  @override
  bool get isLoading => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeSchemaController extends ChangeNotifier implements SchemaController {
  @override
  bool isLoading(ClusterProfile profile) => false;

  @override
  List<String>? getSchemas(ClusterProfile profile) => const [];

  @override
  String? errorFor(ClusterProfile profile) => null;

  @override
  Future<void> fetchSchemas(
    ClusterProfile profile, {
    bool force = false,
  }) async {}

  @override
  Future<List<String>> fetchSchemaFields(
    ClusterProfile profile,
    String topic,
  ) async => const [];

  @override
  SchemaTypeState schemaTypeFor(
    ClusterProfile profile,
    String subject, {
    int? version,
  }) => const SchemaTypeNotLoaded();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _SeededMessagesStreamController extends MessageStreamController {
  _SeededMessagesStreamController(this._seeded)
    : super(logger: Logger(level: Level.off));

  final List<KafkaMessage> _seeded;

  @override
  List<KafkaMessage> get messages => _seeded;
}

void main() {
  const profile = ClusterProfile(
    name: 'PROD',
    bootstrapServers: 'localhost:9092',
    tlsVerification: TlsVerification.disabled,
  );
  const topicA = TopicMetadata(
    name: 'analytics.orders',
    partitionCount: 6,
    replicationFactor: 3,
  );
  const topicB = TopicMetadata(
    name: 'analytics.shipments',
    partitionCount: 4,
    replicationFactor: 3,
  );

  late ActiveConnectionController activeController;
  late TopicController topicController;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await GetIt.instance.reset();

    final getIt = GetIt.instance;
    getIt.registerLazySingleton<Logger>(() => Logger(level: Level.off));
    getIt.registerSingleton<ClusterProfileTools>(
      const _NoOpClusterProfileTools(),
    );
    getIt.registerSingleton<KafkaMetadataService>(
      _FakeMetadataService(const [topicA, topicB]),
    );
    getIt.registerSingleton<SessionRestoreService>(SessionRestoreService());
    getIt.registerSingleton<RecentTopicsService>(RecentTopicsService());
    getIt.registerSingleton<ClusterOverviewController>(
      ClusterOverviewController(),
    );
    getIt.registerSingleton<ClusterListController>(
      _FakeClusterListController(const [profile]),
    );
    getIt.registerSingleton<SchemaController>(_FakeSchemaController());

    topicController = TopicController();
    getIt.registerSingleton<TopicController>(topicController);
    getIt.registerSingleton<TopicStore>(topicController);

    activeController = ActiveConnectionController();
    getIt.registerSingleton<ActiveConnectionController>(activeController);

    await activeController.connect(profile);
  });

  tearDown(() async {
    activeController.clearOpenTopics();
    await GetIt.instance.reset();
  });

  Widget buildApp({Widget? body}) {
    return MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: body ?? const ExplorerView()),
    );
  }

  Finder visibleQuickFilterField() => find.descendant(
    of: find.byType(ExplorerView),
    matching: find.byWidgetPredicate(
      (w) =>
          w is TextField &&
          (w.decoration?.hintText?.contains('Filter while fetching') ?? false),
    ),
  );

  testWidgets(
    'switching tabs, collapsing sidebar, and remounting ExplorerView preserve every tab search state',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final tabA = activeController.openTopic(topic: topicA, profile: profile)!;
      final tabB = activeController.openTopic(topic: topicB, profile: profile)!;
      activeController.setActiveTabId(tabA.id);

      await tester.pumpWidget(buildApp());
      await tester.pumpAndSettle();

      // Enter distinct search terms and options in Tab A
      await tester.enterText(visibleQuickFilterField(), '6441MRT');
      await tester.pump();
      topicController.viewControllers
          .search(tabA.id)
          .setScanMode(TopicScanMode.offsetEarliest);
      topicController.viewControllers
          .search(tabA.id)
          .setFilterType(FilterType.exact);
      topicController.viewControllers
          .search(tabA.id)
          .setSearchScope(SearchScope.key);
      topicController.viewControllers.search(tabA.id).partitionController.text =
          '2';
      await tester.pump();

      // Switch to Tab B and enter a different search term
      activeController.setActiveTabId(tabB.id);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(visibleQuickFilterField()).controller?.text,
        isEmpty,
      );

      await tester.enterText(visibleQuickFilterField(), 'ORDER-999');
      await tester.pump();

      // Switch back to Tab A -> Tab A retains its term & options
      activeController.setActiveTabId(tabA.id);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(visibleQuickFilterField()).controller?.text,
        '6441MRT',
      );
      expect(
        topicController.viewControllers.search(tabA.id).scanMode,
        TopicScanMode.offsetEarliest,
      );
      expect(
        topicController.viewControllers
            .search(tabA.id)
            .partitionController
            .text,
        '2',
      );

      // Collapse and expand the Explorer sidebar -> state stays intact
      await tester.tap(find.byKey(const Key('explorer_collapse_sidebar')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(visibleQuickFilterField()).controller?.text,
        '6441MRT',
      );

      await tester.tap(find.byKey(const Key('explorer_expand_sidebar')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(visibleQuickFilterField()).controller?.text,
        '6441MRT',
      );

      // Unmount ExplorerView (simulate navigating to another rail destination)
      // and remount -> both Tab A and Tab B retain all their search controls!
      await tester.pumpWidget(buildApp(body: const SizedBox.shrink()));
      await tester.pumpAndSettle();

      await tester.pumpWidget(buildApp());
      await tester.pumpAndSettle();

      expect(
        tester.widget<TextField>(visibleQuickFilterField()).controller?.text,
        '6441MRT',
      );
      expect(
        topicController.viewControllers.search(tabA.id).filterType,
        FilterType.exact,
      );
      expect(
        topicController.viewControllers.search(tabA.id).searchScope,
        SearchScope.key,
      );

      activeController.setActiveTabId(tabB.id);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(visibleQuickFilterField()).controller?.text,
        'ORDER-999',
      );
    },
  );

  testWidgets(
    'switching tabs dismisses an open More Filters popover while keeping entered inputs',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final tabA = activeController.openTopic(topic: topicA, profile: profile)!;
      final tabB = activeController.openTopic(topic: topicB, profile: profile)!;
      activeController.setActiveTabId(tabA.id);

      await tester.pumpWidget(buildApp());
      await tester.pumpAndSettle();

      // Open More Filters popover on Tab A and enter a partition filter
      await tester.tap(find.byKey(const Key('more_filters_button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('more_filters_popover')), findsOneWidget);

      topicController.viewControllers.search(tabA.id).partitionController.text =
          '4';
      await tester.pump();

      // Switch to Tab B -> popover is dismissed
      activeController.setActiveTabId(tabB.id);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('more_filters_popover')), findsNothing);

      // Return to Tab A -> entered partition value is preserved
      activeController.setActiveTabId(tabA.id);
      await tester.pumpAndSettle();
      expect(
        topicController.viewControllers
            .search(tabA.id)
            .partitionController
            .text,
        '4',
      );
    },
  );

  testWidgets(
    'switching TopicViewMode preserves fetch filters and loaded-messages quick filter',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final tabA = activeController.openTopic(topic: topicA, profile: profile)!;
      final searchA = topicController.viewControllers.search(tabA.id);
      searchA.filterController.text = '6441MRT';
      searchA.setInMemorySearchPhrase('payload-needle');
      searchA.setShowNonMatches(true);

      // Replace the tab's stream with one that has a message so MessagesView
      // renders its toolbar and MessageSearchBar.
      final seeded = _SeededMessagesStreamController([
        KafkaMessage(
          topic: topicA.name,
          partition: 0,
          offset: 1,
          timestamp: 1700000000000,
          key: '6441MRT',
          payload: '{"note":"payload-needle"}',
          headers: const [],
        ),
      ]);
      addTearDown(seeded.dispose);

      // Verify state directly across viewMode toggle
      await tester.pumpWidget(buildApp());
      await tester.pumpAndSettle();

      searchA.setViewMode(TopicViewMode.analysis);
      await tester.pumpAndSettle();
      expect(searchA.viewMode, TopicViewMode.analysis);

      searchA.setViewMode(TopicViewMode.messages);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(visibleQuickFilterField()).controller?.text,
        '6441MRT',
      );
      expect(searchA.inMemorySearchPhrase, 'payload-needle');
      expect(searchA.showNonMatches, isTrue);
    },
  );

  testWidgets(
    'Duplicate Tab copies search and filter config independently without auto-streaming, while Open in New Tab uses defaults',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final tab1 = activeController.openTopic(topic: topicA, profile: profile)!;
      await tester.pumpWidget(buildApp());
      await tester.pumpAndSettle();

      final srcSearch = topicController.viewControllers.search(tab1.id);
      await tester.enterText(visibleQuickFilterField(), '6441MRT');
      srcSearch.setScanMode(TopicScanMode.offsetEarliest);
      srcSearch.setFilterType(FilterType.exact);
      srcSearch.setSearchScope(SearchScope.key);
      srcSearch.setLimitResults(false);
      srcSearch.fieldController.text = 'order.id';
      srcSearch.partitionController.text = '3';
      srcSearch.setInMemorySearchPhrase('do-not-copy');
      await tester.pumpAndSettle();

      // Tap Duplicate Tab on tab1
      await tester.tap(find.byTooltip('Duplicate Tab'));
      await tester.pumpAndSettle();

      expect(activeController.openTopics.length, 2);
      final tab2 = activeController.activeTopic!;
      expect(tab2.id, isNot(equals(tab1.id)));

      // Duplicated tab displays the copied search term & controls
      expect(
        tester.widget<TextField>(visibleQuickFilterField()).controller?.text,
        '6441MRT',
      );
      final copySearch = topicController.viewControllers.search(tab2.id);
      expect(copySearch.scanMode, TopicScanMode.offsetEarliest);
      expect(copySearch.filterType, FilterType.exact);
      expect(copySearch.searchScope, SearchScope.key);
      expect(copySearch.limitResults, isFalse);
      expect(copySearch.fieldController.text, 'order.id');
      expect(copySearch.partitionController.text, '3');
      expect(copySearch.inMemorySearchPhrase, isEmpty);
      expect(
        topicController.viewControllers.stream(tab2.id).isStreaming,
        isFalse,
      );

      // Editing duplicated tab does not change source tab
      await tester.enterText(visibleQuickFilterField(), 'EDITED-TERM');
      await tester.pump();
      expect(srcSearch.filterController.text, '6441MRT');
      expect(copySearch.filterController.text, 'EDITED-TERM');

      // Opening a new tab via sidebar "Open in New Tab" uses default settings
      final openInNewTabButtons = find.byTooltip('Open in New Tab');
      expect(openInNewTabButtons, findsWidgets);
      await tester.tap(openInNewTabButtons.first);
      await tester.pumpAndSettle();

      expect(activeController.openTopics.length, 3);
      final tab3 = activeController.activeTopic!;
      expect(
        tester.widget<TextField>(visibleQuickFilterField()).controller?.text,
        isEmpty,
      );
      expect(
        topicController.viewControllers.search(tab3.id).filterType,
        FilterType.contains,
      );
    },
  );
}
