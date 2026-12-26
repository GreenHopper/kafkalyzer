# Proposal

## Why

When running searches across multiple topics in Explorer tabs, users lose their entered search terms, scan mode, result limits, and filter controls whenever the tab widget tree is remounted (switching main navigation destinations, collapsing or expanding the Explorer sidebar, or switching between Messages, Analysis, and Configuration sub-views) even though the underlying stream and results survive in `TopicViewControllerRegistry`. In addition, clicking **Duplicate Tab** on a tab with an active search configuration opens a blank tab with default controls instead of carrying over the source tab's search and filter criteria.

## What Changes

- **Lift per-tab search and filter state out of widget `State` into `TopicViewControllerRegistry`** (a fix for existing `controller-state-lifetime` and `topic-search-tabs` behaviour):
  - Introduce a per-tab `TopicTabSearchController` (keyed by tab ID in `TopicViewControllerRegistry` alongside `MessageStreamController`, `TopicAnalysisController`, and `TopicFactsController`, and disposed on tab close or cluster disconnect) that owns all search/filter controls (`scanMode`, quick filter text, JSON field path, filter expression, `filterType`, `searchScope`, `limitResults`, `maxResults`, `partition`, `fastTraceEnabled`, start/end strategies and offset/timestamp bounds), the tab's active `TopicViewMode`, and the loaded-messages quick filter (`searchPhrase`, `showNonMatches`).
  - Keep `ExplorerView`'s main content pane keyed/stable when toggling the Explorer sidebar so collapsing or expanding the sidebar does not tear down open tab views.
  - Dismiss any open "More Filters" popover in `TopicSearchBar` when switching away from a tab without clearing entered filter values.
  - Sync a tab's search controls back to defaults when double-clicking a topic in the sidebar starts a default stream (`streamTopicWithDefaults`), so the visible controls match the running stream.
- **Copy search and filter configuration when duplicating a tab**:
  - Add `duplicateTopicTab(String sourceTabId)` on `ActiveConnectionController` and `copyTopicSearchState(String sourceTabId, String targetTabId)` on `TopicStore` / `TopicController` / `TopicViewControllerRegistry`.
  - Wire the tab bar's **Duplicate Tab** button to `duplicateTopicTab`, copying all fetch search/filter criteria from the source tab into an independent `TopicTabSearchController` for the new tab before it mounts, while keeping the new tab's message buffer empty and idle (not auto-starting a broker scan).
  - Keep the sidebar's **Open in New Tab** action opening a fresh tab with default search settings.

## How

- All per-tab search state stays in the `topic` feature (`TopicTabSearchController` managed by `TopicViewControllerRegistry`) and is accessed across the `cluster` → `topic` boundary solely via primitive tab IDs on the existing shared `TopicStore` port — adding no new session-wide `getIt` singleton, no feature import cycles, and no shared-to-feature imports.
- `TopicDetailView` binds its `TopicSearchBar` and `MessagesView` to `viewControllers.search(tabKey)` instead of owning local `TextEditingController`s, and does not dispose registry-owned controllers on widget unmount.
- `MessagesView` gains optional `initialSearchPhrase`, `onSearchPhraseChanged`, `initialShowNonMatches`, and `onShowNonMatchesChanged` parameters (defaulting to existing behavior) so tab-level in-memory quick filters survive sub-view and destination switches.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `topic-search-tabs`: Clarify that duplicating an open tab copies the source tab's search and filter configuration into an independent new tab without auto-starting a scan (while sidebar "Open in New Tab" keeps default settings), and that each tab's entered search/filter controls, sub-view mode, and loaded-messages quick filter survive tab switches, sidebar toggles, sub-view switches, and navigation away from and back to Explorer without leaking open filter popovers across tabs.

*(Note: Preserving Explorer search state across main navigation destination switches is also already required by `controller-state-lifetime`; this change fixes the codebase's deviation from that existing requirement without modifying `controller-state-lifetime`.)*

## Read-Only Impact

No new Kafka or Schema Registry calls. Duplicating a tab does not start a broker scan automatically, and `scripts/check_read_only.sh` passes unchanged with no new exceptions.

## Non-Goals

- Persisting per-tab search/filter form values across application restarts (`SessionRestoreService` continues to restore open topic tabs and active tab selection only).
- Copying buffered messages, running stream subscriptions, or analysis reports when duplicating a tab (duplicated tabs remain independent sessions).
- Auto-starting a Kafka scan when duplicating a tab.
- Adding a new session-wide `getIt` registration (per-tab search controllers share the existing `TopicViewControllerRegistry` lifetime under `TopicController`).

## Prerequisites

None.

## Impact

- **Dart / Flutter**:
  - New controller: `lib/src/features/topic/presentation/controllers/topic_tab_search_controller.dart`
  - Modified: `lib/src/services/topic_store.dart`, `lib/src/features/topic/presentation/controllers/topic_view_controllers.dart`, `lib/src/features/topic/presentation/controllers/topic_controller.dart`, `lib/src/features/cluster/presentation/controllers/active_connection_controller.dart`, `lib/src/features/explorer/presentation/explorer_view.dart`, `lib/src/features/topic/topic_detail_view.dart`, `lib/src/features/search/presentation/widgets/topic_search_bar.dart`, `lib/src/features/messages/presentation/messages_view.dart`
  - Checked-in mocks regenerated via `dart run build_runner build` (`test/src/features/explorer/presentation/explorer_view_test.mocks.dart`, `test/src/features/settings/presentation/settings_view_test.mocks.dart`) and test fakes updated for `TopicViewControllerRegistry` / `ActiveConnectionController`.
- **Rust / Bridge / Localization**: No Rust crate, FFI bridge, or ARB localization changes required.
