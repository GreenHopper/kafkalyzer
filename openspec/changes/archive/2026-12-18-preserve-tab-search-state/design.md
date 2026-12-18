# Design

## Context

In Explorer, each open topic tab is identified by `OpenTopicRecord.id` and gets per-tab controllers from `TopicViewControllerRegistry` (owned by the session-wide `TopicController`): `MessageStreamController`, `TopicAnalysisController`, and `TopicFactsController`. Those controllers outlive widget unmounts for the duration of the open tab session and are disposed in `TopicViewControllerRegistry.release(tabIds)` when a tab closes or its cluster disconnects.

In contrast, all search and filter controls for a topic tab currently live as ephemeral fields inside `_TopicDetailViewState` (`lib/src/features/topic/topic_detail_view.dart`) and `MessagesViewState` (`lib/src/features/messages/presentation/messages_view.dart`). This causes two user-facing defects:

1. **Loss of search/filter controls**: Whenever `TopicDetailView` is unmounted and recreated while the tab remains open, all search/filter controls reset to defaults (`TopicScanMode.latestN`, limit `200`, empty filter term, `SearchScope.both`, `FilterType.contains`, empty advanced filters, `TopicViewMode.messages`, empty loaded-messages quick filter) even though `MessageStreamController` keeps its buffered messages and active scan progress. Two concrete triggers occur during normal workflows:
   - `MainLayout` (`lib/src/main_layout.dart:306`) switches destinations with a Dart `switch` expression, unmounting `ExplorerView` and every `TopicDetailView` whenever the user visits Consumer Lag, Scripts, or Settings.
   - `ExplorerView` (`lib/src/features/explorer/presentation/explorer_view.dart:150-166`) conditionally inserts an unkeyed `VerticalDivider` before an unkeyed `Expanded(child: _buildContent(...))` when `_isSidebarCollapsed` is true; toggling the sidebar (or completing the async `_loadSidebarPreference()` load when collapsed) shifts `Expanded`'s child index in the `Row` and unmounts/remounts every open tab.
   - Switching `TopicViewMode` (`Messages` → `Analysis` / `Configuration` → `Messages`) unmounts `MessagesView` and clears its loaded-messages quick filter (`_searchPhrase`, `_showNonMatches`).
   - Additionally, `TopicSearchBar`'s "More Filters" `OverlayPortal` does not hide when its tab goes offstage inside `IndexedStack`, allowing an open popover to float over another tab.
2. **Tab duplication does not copy search criteria**: The tab bar's Duplicate Tab button (`lib/src/features/explorer/presentation/explorer_view.dart:517`) calls `activeController.openTopic(topic: record.topic, profile: record.profile, forceNew: true)`, which creates a fresh `OpenTopicRecord` without transferring any search or filter state from the source tab.

## Goals / Non-Goals

**Goals:**
- Persist every open tab's search/filter controls, active sub-view mode, and loaded-messages quick filter for the full lifetime of the tab (released on tab close or cluster disconnect) so they survive tab switches, sidebar collapse/expand, sub-view switches, and navigation across main destinations.
- Copy a source tab's complete fetch search/filter configuration into a newly duplicated tab with completely independent mutable state, empty message buffer, and no automatic broker scan.
- Keep `ExplorerView`'s content pane mounted across sidebar collapse/expand transitions.
- Dismiss any open "More Filters" popover in `TopicSearchBar` when switching away from a tab without discarding entered filter values.
- Sync a tab's search controls to defaults when `streamTopicWithDefaults` (sidebar double-click) restarts streaming with default parameters.
- Preserve all module boundaries (`feature-module-boundaries`), session-wide state locator rules (`controller-state-lifetime`), 800-line file limits, and backwards compatibility.

**Non-Goals:**
- Cross-restart persistence of search inputs in `SessionRestoreService`.
- Copying loaded messages, running streams, or analysis results on tab duplication.
- Modifying Rust crates, FFI bridge signatures, or localization `.arb` files (no new user-facing strings are needed).
- Changing `MainLayout` to eagerly mount all four destinations in an `IndexedStack` (keeping lazy destination mounting avoids eager background work and preserves existing `MainLayout` lifecycle guarantees).

## Decisions

### 1. Per-tab `TopicTabSearchController` owned by `TopicViewControllerRegistry`

**Decision:** Create `TopicTabSearchController extends ChangeNotifier` in `lib/src/features/topic/presentation/controllers/topic_tab_search_controller.dart` and manage one instance per tab key inside `TopicViewControllerRegistry` (`_search` map), alongside `_stream`, `_analysis`, and `_facts`.

**State owned by `TopicTabSearchController`:**
- Fetch search/filter controls:
  - `TopicScanMode scanMode` (default `TopicScanMode.latestN`)
  - `TextEditingController filterController`
  - `TextEditingController fieldController`
  - `FilterExpressionEditingController filterExpressionController`
  - `FilterType filterType` (default `FilterType.contains`)
  - `SearchScope searchScope` (default `SearchScope.both`)
  - `bool limitResults` (default `true`)
  - `TextEditingController maxResultsController` (initialized from `defaultResultLimit`)
  - `TextEditingController partitionController`
  - `bool fastTraceEnabled` (default `false`)
  - `MultiSearchStartStrategy startStrategy` (default `MultiSearchStartStrategy.latest`)
  - `TextEditingController startOffsetController`
  - `TextEditingController startTimestampController`
  - `MultiSearchEndStrategy endStrategy` (default `MultiSearchEndStrategy.latest`)
  - `TextEditingController endOffsetController`
  - `TextEditingController endTimestampController`
- Tab sub-view and loaded-messages filter state:
  - `TopicViewMode viewMode` (default `TopicViewMode.messages`)
  - `String inMemorySearchPhrase` (default `''`)
  - `bool showNonMatches` (default `false`)

**Key methods & invariants:**
- Explicit setters (`setScanMode`, `setFilterType`, `setSearchScope`, `setLimitResults`, `setFastTraceEnabled`, `setStartStrategy`, `setEndStrategy`, `setViewMode`, `setInMemorySearchPhrase`, `setShowNonMatches`, plus `applyDuplicateNavigation` / `applyNavigateToMessage` helpers if helpful) notify listeners.
- **`setLimitResults` repaint detail:** In `TopicSearchBar._buildLimitSelector`, changing the limit dropdown from `200` to `500` keeps `limitResults == true` while mutating `maxResultsController.text`. `TopicTabSearchController.setLimitResults(bool value)` MUST notify listeners even when `value` is unchanged (or `TopicTabSearchController` listens to `maxResultsController` / exposes `setResultLimit(int? limit)`), so changing between two numeric presets always repaints the dropdown.
- **`copySearchConfigFrom(TopicTabSearchController source)`**: Copies all fetch search/filter scalar fields and controller `.text` values by value into the target's own controllers (never sharing `TextEditingController` instances). For `filterExpressionController`, only sets text when `source.filterExpressionController.text` is non-empty (calling `setText(...)` and preserving `mode` via `switchMode(source.filterExpressionController.mode)` when valid, or avoiding unnecessary FFI parser calls when empty so pure-Dart unit tests work without native library setup). Does **not** copy `inMemorySearchPhrase`, `showNonMatches`, or `viewMode` (duplicated tabs start on `TopicViewMode.messages` with an empty loaded-messages filter).
- **`resetToDefaults({int? defaultResultLimit})`**: Resets all fetch controls to their default values (`latestN`, `contains`, `both`, `limitResults = true`, `maxResults = defaultResultLimit`, empty text fields, `fastTraceEnabled = false`, `startStrategy = latest`, `endStrategy = latest`) and notifies listeners. Called from `TopicViewControllerRegistry.streamWithDefaults` when an existing tab has a search controller so sidebar double-click keeps UI controls synchronized with the started default stream.
- **`dispose()`**: Disposes all 8 `TextEditingController`s and `filterExpressionController`, called from `TopicViewControllerRegistry.release` and `releaseAll`.

**Layer assignment:** Pure Dart presentation/state layer in `features/topic`. No Rust computation is needed because this is purely UI session state for Explorer tabs with no second caller (CLI/MCP).

**Alternatives considered:**
- *Keeping state in `_TopicDetailViewState` and converting `MainLayout` to `IndexedStack`*: Rejected because it still fails to support clean tab duplication without reaching into widget `State` via `GlobalKey`s, still loses `MessagesView` quick filter across `TopicViewMode` switches, and would eagerly mount all four main destinations at app startup.
- *Adding a new top-level `getIt` singleton*: Rejected by `controller-state-lifetime` ("Session-wide state is an enumerated set"). Placing `TopicTabSearchController` inside `TopicViewControllerRegistry` reuses the existing per-tab registry lifetime with zero new singletons and zero new `getIt` lookups in presentation code.

### 2. Tab Duplication Flow Across Module Boundaries

**Decision:** Keep module dependencies strictly acyclic (`explorer -> cluster`, `explorer -> topic`, `topic -> search`, `topic -> messages`, `cluster -> shared TopicStore`):
- Add `void copyTopicSearchState(String sourceTabId, String targetTabId);` to `lib/src/services/topic_store.dart` (uses only primitive `String` arguments — zero feature imports, satisfying `shared-guard`).
- Implement `copyTopicSearchState` in `TopicController` by forwarding to `viewControllers.copySearchState(sourceTabId, targetTabId)`.
- Add `OpenTopicRecord? duplicateTopicTab(String sourceTabId)` on `ActiveConnectionController`:
  1. Looks up `source` in `_openTopics` by `sourceTabId` (returns `null` if not found).
  2. Creates a new `OpenTopicRecord(source.topic, source.profile)` with a guaranteed-unique ID (add a monotonic sequence suffix to `OpenTopicRecord`'s auto-generated ID so two tabs created within the same microsecond in fast tests can never collide).
  3. Calls `_topics.copyTopicSearchState(source.id, newRecord.id)` **before** `notifyListeners()` so the target controller is populated before `ExplorerView` mounts the new `TopicDetailView`.
  4. Appends `newRecord` to `_openTopics`, sets `_activeTopic = newRecord`, updates `_lastActiveTopicByCluster`, calls `notifyListeners()`, persists session tabs, and returns `newRecord`.
- Update the tab bar's **Duplicate Tab** button in `ExplorerView` (`lib/src/features/explorer/presentation/explorer_view.dart:517`) to call `activeController.duplicateTopicTab(record.id)`.
- Keep the sidebar topic list's **Open in New Tab** action calling `activeController.openTopic(topic: topic, profile: activeProfile, forceNew: true)` so it continues to open a fresh default tab.

**Module boundary check:**
- `lib/src/services/topic_store.dart` imports no feature modules (`shared-guard` clean).
- `features/cluster` calls `TopicStore` only (`cycle-guard` clean; no `cluster -> topic` edge).
- `features/topic` already imports `features/search` and `features/messages` (`cycle-guard` clean; no new cross-feature directions).
- `features/explorer` already imports `features/cluster` and `features/topic`.
- No new `getIt<SessionType>()` calls are added in any `presentation/` subtree (`locator-guard` clean).

### 3. Binding `TopicDetailView`, `TopicSearchBar`, and `MessagesView`

- **`TopicDetailView` (`lib/src/features/topic/topic_detail_view.dart`)**:
  - Acquires `searchController = viewControllers.search(key)` in `initState()` (and rebinds in `didUpdateWidget` if `widget.tabId` changes).
  - Removes local ownership and `dispose()` calls for all search/filter controllers and flags; reads and writes through `searchController` and includes `searchController` in its `AnimatedBuilder` `Listenable.merge`.
  - Passes `isActive: _isTabActive()` to `TopicSearchBar`.
  - Passes `initialSearchPhrase: searchController.inMemorySearchPhrase`, `onSearchPhraseChanged: searchController.setInMemorySearchPhrase`, `initialShowNonMatches: searchController.showNonMatches`, and `onShowNonMatchesChanged: searchController.setShowNonMatches` to `MessagesView`.
  - File size impact: removes ~80 lines of local state/dispose boilerplate, keeping `topic_detail_view.dart` well below the 800-line size guard (currently 677 lines).
- **`TopicSearchBar` (`lib/src/features/search/presentation/widgets/topic_search_bar.dart`)**:
  - Adds optional `final bool isActive` (defaults to `true` for full backwards compatibility with all existing callers and widget tests).
  - In `didUpdateWidget`, when `oldWidget.isActive && !widget.isActive`, calls `_closeMoreFiltersPopover()` so an open `OverlayPortal` never leaks over another tab while keeping all entered controller text intact.
- **`MessagesView` (`lib/src/features/messages/presentation/messages_view.dart`)**:
  - Adds optional `final String initialSearchPhrase = ''`, `final ValueChanged<String>? onSearchPhraseChanged`, `final bool initialShowNonMatches = false`, and `final ValueChanged<bool>? onShowNonMatchesChanged`.
  - Initializes `_searchPhrase = widget.initialSearchPhrase` and `_showNonMatches = widget.initialShowNonMatches` in `initState()` before `_updateFilters()`.
  - Invokes `widget.onSearchPhraseChanged?.call(val)` and `widget.onShowNonMatchesChanged?.call(val)` when the user updates them.
  - Existing callers omit these parameters and behave identically.
- **`ExplorerView` (`lib/src/features/explorer/presentation/explorer_view.dart`)**:
  - Keeps the `Expanded` content pane stable across `_isSidebarCollapsed` toggles by replacing the conditional child (`if (_isSidebarCollapsed) VerticalDivider(...)`) with a fixed-slot widget (`_isSidebarCollapsed ? VerticalDivider(...) : const SizedBox.shrink()`) or keying `Expanded(key: const Key('explorer_content_pane'), ...)`, preventing Flutter from unmounting `_buildContent` and its `IndexedStack` when the sidebar collapses or expands.

### 4. Dependencies & Platform Compatibility

No new Rust crates or Dart packages are added. All UI uses `package:material_ui/material_ui.dart` and standard Flutter widgets, building identically on Linux, macOS, and Windows.

## Risks / Trade-offs

- **Checked-in mocks and test fakes**: Adding `duplicateTopicTab` to `ActiveConnectionController`, `copyTopicSearchState` to `TopicStore`, and `search` / `copySearchState` to `TopicViewControllerRegistry` affects checked-in Mockito mocks (`explorer_view_test.mocks.dart`, `settings_view_test.mocks.dart`) and hand-written test fakes (`_FakeViewControllers` in `topic_detail_view_test.dart` and `topic_detail_view_duplicate_navigation_test.dart`, plus any `implements ActiveConnectionController` fake without `noSuchMethod`). Mitigation: regenerate mocks via `dart run build_runner build` and update every test fake as explicit tasks.
- **Filter expression parsing in pure-Dart unit tests**: `FilterExpressionEditingController` defaults to calling Rust FFI `parseFilterExpression` when given non-empty text. Mitigation: allow `TopicTabSearchController` to accept optional `parseFilterExpressionFn` / `formatFilterExpressionFn` (defaulting to the production functions), and skip calling `setText` during copy when the source expression is empty.
- **Edge cases & failure modes**:
  - *Duplicating a closed/unknown `tabId`*: `duplicateTopicTab` returns `null` safely without throwing or mutating `_openTopics`.
  - *Duplicating a tab with an invalid regex or invalid filter expression*: The raw text is copied verbatim so the user sees the exact text and validation error in the duplicated tab; starting a scan remains blocked by existing validation until corrected.
  - *Duplicating a tab while a scan is running or after a broker/ACL error*: Only the search/filter configuration is copied; the new tab has an empty buffer, no error state, and an idle stream, while the source tab's running scan or error display stays untouched.
  - *Tab with unknown partition count / empty topic / large topic / compacted topic*: Duplicating does not contact the broker; Fast Trace preview recomputes from topic metadata locally on mount, and unknown partition counts continue to show as unknown.
  - *MessageSearchBar 300ms debounce*: If the user types in the loaded-messages quick filter and switches sub-view/destination within 300ms, `MessageSearchBar.dispose()` cancels the pending timer. Calling `onSearchChanged(_controller.text)` when disposing with an active debounce (only if `_controller.text != widget.searchPhrase`) ensures the final keystrokes are not dropped on fast switches.
