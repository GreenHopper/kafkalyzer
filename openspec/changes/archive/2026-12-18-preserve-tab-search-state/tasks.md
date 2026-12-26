# Tasks

## 1. Per-Tab Search State Controller and Registry

- [x] 1.1 Create `lib/src/features/topic/presentation/controllers/topic_tab_search_controller.dart` implementing `TopicTabSearchController extends ChangeNotifier` to own all fetch search/filter controllers and flags (`scanMode`, `filterController`, `fieldController`, `filterExpressionController`, `filterType`, `searchScope`, `limitResults`, `maxResultsController`, `partitionController`, `fastTraceEnabled`, `startStrategy`, `startOffsetController`, `startTimestampController`, `endStrategy`, `endOffsetController`, `endTimestampController`), active `TopicViewMode`, loaded-messages quick filter (`inMemorySearchPhrase`, `showNonMatches`), `copySearchConfigFrom`, `resetToDefaults`, and `dispose`.
- [x] 1.2 Extend `TopicViewControllerRegistry` (`lib/src/features/topic/presentation/controllers/topic_view_controllers.dart`) with `search(tabKeyOrTopicName, [clusterName])`, `copySearchState(sourceTabKey, targetTabKey)`, cleanup in `release` / `releaseAll`, and resetting an existing search controller to defaults inside `streamWithDefaults`.
- [x] 1.3 Add `copyTopicSearchState(String sourceTabId, String targetTabId)` to `TopicStore` (`lib/src/services/topic_store.dart`) and implement it in `TopicController` (`lib/src/features/topic/presentation/controllers/topic_controller.dart`) forwarding to `viewControllers.copySearchState`.
- [x] 1.4 Add unit tests for `TopicTabSearchController` and `TopicViewControllerRegistry` (independent copy without shared controllers, filter expression copy, loaded-messages filter exclusion on copy, `resetToDefaults`, `release` disposal) and run `flutter test test/src/features/topic/presentation/controllers/`.

## 2. Tab Duplication in Connection Controller

- [x] 2.1 Add a monotonic sequence component to `OpenTopicRecord`'s auto-generated `id` in `lib/src/features/cluster/presentation/controllers/active_connection_controller.dart` so tabs created within the same microsecond always get distinct IDs.
- [x] 2.2 Add `OpenTopicRecord? duplicateTopicTab(String sourceTabId)` on `ActiveConnectionController` that looks up the source tab, creates a new `OpenTopicRecord`, calls `_topics.copyTopicSearchState(source.id, newRecord.id)` before `notifyListeners()`, appends and activates the new tab, persists session tabs, and returns `null` safely if `sourceTabId` is not open.
- [x] 2.3 Add unit tests in `test/src/features/cluster/presentation/controllers/active_connection_controller_test.dart` covering `duplicateTopicTab` (copies search config before notifying, independent editing afterwards, does not auto-start streaming, handles unknown `tabId`, leaves sidebar `openTopic(forceNew: true)` at defaults) and run the test file.

## 3. UI Integration (TopicDetailView, TopicSearchBar, MessagesView, ExplorerView)

- [x] 3.1 Update `lib/src/features/messages/presentation/messages_view.dart` and `lib/src/features/messages/presentation/widgets/message_search_bar.dart` to accept optional `initialSearchPhrase`, `onSearchPhraseChanged`, `initialShowNonMatches`, and `onShowNonMatchesChanged` parameters (defaulting to current behavior) and flush pending debounce text on dispose if unchanged callback hasn't fired yet.
- [x] 3.2 Update `lib/src/features/search/presentation/widgets/topic_search_bar.dart` to accept optional `bool isActive = true` and dismiss an open "More Filters" `OverlayPortal` in `didUpdateWidget` when `isActive` transitions from `true` to `false` without clearing any controller values.
- [x] 3.3 Refactor `lib/src/features/topic/topic_detail_view.dart` to bind `TopicSearchBar`, `TopicDetailHeader` (`viewMode`), `MessagesView` (loaded-messages quick filter), duplicate navigation, and `startStreaming` to `viewControllers.search(key)`, listening to `searchController` without disposing it on widget unmount and passing `isActive: _isTabActive()` to `TopicSearchBar`.
- [x] 3.4 Update `lib/src/features/explorer/presentation/explorer_view.dart` to keep the main content `Expanded` pane stable across `_isSidebarCollapsed` toggles (fixed slot / key so sidebar collapse/expand does not unmount `IndexedStack`) and wire the tab bar's Duplicate Tab button to `activeController.duplicateTopicTab(record.id)`.

## 4. Mocks, Test Fakes, and Regression Tests

- [x] 4.1 Regenerate checked-in Mockito mocks with `dart run build_runner build` (`explorer_view_test.mocks.dart`, `settings_view_test.mocks.dart`) and update any hand-written `TopicViewControllerRegistry` or `ActiveConnectionController` test fakes (`topic_detail_view_test.dart`, `topic_detail_view_duplicate_navigation_test.dart`, `accessibility_guidelines_test.dart`, `explorer_view_test.dart`, and any other fakes implementing `ActiveConnectionController`).
- [x] 4.2 Add widget regression tests covering:
  - Switching between multiple topic tabs preserves each tab's search term, scan mode, result limit, filter type/scope, and advanced filter inputs.
  - Unmounting and remounting `ExplorerView` / `TopicDetailView` (simulating switching main destinations and returning) preserves every open tab's fetch search controls, active `TopicViewMode`, and loaded-messages quick filter.
  - Collapsing and expanding the Explorer sidebar preserves entered search and filter controls.
  - Switching `TopicViewMode` (`Messages` → `Analysis` → `Messages`) preserves both fetch filters and the loaded-messages quick filter.
  - Switching tabs while the "More Filters" popover is open dismisses the popover while keeping its entered values when returning to the original tab.
  - Clicking **Duplicate Tab** in `ExplorerView` opens a new tab with the source tab's search term, scan mode, limit, and advanced filters pre-populated, without modifying the source tab and without auto-starting a scan, and editing the duplicated tab leaves the source tab unchanged.
  - Clicking **Open in New Tab** from the sidebar topic list opens a tab with default search settings.

## 5. Final Verification

- [x] 5.1 Run full verification suite from the repository root:
  - `cd rust && cargo fmt --all && cargo clippy --workspace --all-targets && cargo test --workspace`
  - `dart format --output=none --set-exit-if-changed lib test`
  - `flutter analyze`
  - `flutter test`
  - `scripts/check_read_only.sh`
  - `scripts/quality_gates.sh`
