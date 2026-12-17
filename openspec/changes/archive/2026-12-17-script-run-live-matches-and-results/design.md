# Design

## Context

See proposal.md (Why). Current state:

- `TopicProgressTile` (`lib/src/ui/topic_progress_tile.dart`, shared UI) receives `matchCount` but renders it only
  in the `completed` state. In the `running` state it shows `remainingCount` plus the ETA. It has two callers:
  `ScriptProgressWidget` (passes `runner.getMatchCount(step, topic)`) and `TopicDetailProgressTile` (passes
  `stream.receivedCount`, which its completed state already labels as matches).
- `ScriptProgressWidget` rebuilds each topic row on `runner.multiSearchController`, but the step subtitle only
  listens to `runner`. While a step runs, the subtitle shows the cluster name.
- `showExportSuccessSnackBar` (`lib/src/ui/widgets/export_notification_helper.dart`) builds a `SnackBar` with a
  `SnackBarAction` and `duration: 8s`. In `material_ui` the `SnackBar.persist` default is `action != null`, so
  the duration is ignored and the bar stays until closed. All eight export call sites go through this helper.
- `ScriptManagerView` switches to History (`_autoOpenRun` + `_tabController.animateTo(1)`) only when
  `run.status == completed`. `ScriptHistoryView.didUpdateWidget` already selects a new `initialRun`.
- After a run, `ScriptRunner.currentRun` holds the final `ScriptRun` (status, `path`), also for error and cancel.
  When the run fails before the run directory exists, `currentRun` stays the previous value or null.

## Goals / Non-Goals

**Goals:**

- Show the live match count where the user already watches progress, without new state.
- Fix the snackbar in one place so every export notification times out.
- Reach a failed or cancelled run's results in one click from the monitor.

**Non-Goals:**

- No new runner state, no change to throttling of `MultiSearchController` notifications.
- No visual redesign of the monitor.

## Decisions

1. **Live count in the shared tile, not in a script-only widget.** In the `running` branch, append
   `· <n> matches` to the existing "remaining (~ETA)" line when `matchCount != null`. A new ARB key
   `matchesSoFar` (`{count, plural, …}` with a `formatted` placeholder, same shape as `remainingCount`) is used.
   The topic detail scan tile gets the same line. That fits, because its completed state already calls
   `receivedCount` "matches". Alternative: pass the count via `extraSubtitle` from the script widget only. This
   was rejected: it adds a second line and leaves the two tiles inconsistent.
   If `progress == null`, the tile still renders nothing in the running state (unchanged). This keeps the spec's
   "no made-up remaining count" rule.
2. **Step subtitle while running.** In `ScriptProgressWidget`, the `running` case shows the summed count with the
   existing `matchesFoundInTopics` key, the same text as the completed case. It is wrapped in a
   `ListenableBuilder` on `runner.multiSearchController`, because the match counts change there and not on
   `runner`. The rebuild rate is bounded by the controller's existing throttled notifications. The per-topic rows
   already rebuild on the same notifier, so this adds no new per-message work.
3. **Snackbar: `persist: false` in the helper.** This is a one-line fix at the single shared entry point. The
   8-second duration stays, so the user still has time to hit "Open". Alternatives: shorten the duration or move
   the bar (floating/margin). Both were rejected: neither fixes the root cause (it never times out), and
   placement would differ from every other snackbar in the app.
4. **"Show Results" via a new callback on `ScriptRunView`.** Add `final void Function(ScriptRun run)?
   onShowResults`. In `_buildMonitor`, when `!runner.isRunning`, and `runner.currentRun` belongs to this script
   and has a non-empty `path`, show an `OutlinedButton` "Show Results" left of "New Run". `ScriptManagerView`
   implements it the same way as its completed-run branch (`_autoOpenRun = run; _tabController.animateTo(1)`).
   To avoid duplicating that, extract one private `_openRunInHistory(ScriptRun run)` in `ScriptManagerView` that
   both use. Alternative: also auto-navigate on error. This was rejected because the user needs to read the
   error first (proposal Non-Goals).
   Ownership check: `currentRun.scriptName == widget.script.name` (the check `initState` already uses) **and**
   `_isMonitoring`, so a previous run of another script never shows the button.
5. **Layer.** All of this is Dart presentation code. There is no computation that belongs in `kafkalyzer-core`
   and no bridge change. Module boundaries: `lib/src/ui/` gains no feature import (the tile only uses its own
   types and l10n). The scripting feature uses only its own widgets.

## Risks / Trade-offs

- [Topic detail scan tile changes too] → Intended for consistency. Its existing widget test (if any asserts the
  running text exactly) is updated in the same task.
- [Persistent snackbar was relied on for accessibility (actions must stay reachable)] → 8 s plus the existing
  "Show in Folder"/"Open" entries elsewhere. Screen-reader users can still trigger the action within the
  timeout. Flutter's accessibility default (`persist` when an action is present) is consciously overridden for
  export notifications only.
- [Run failed before the run directory was written] → `currentRun` has no usable `path`, so the button is hidden
  (spec scenario). The error stays visible on the monitor.
- [`currentRun` from an older run of the same script after re-entering the Run tab] → the button is shown only
  while `_isMonitoring`, which is set by starting a run or by resuming a running one. "New Run" resets it.

## Migration Plan

None. UI-only, no stored data touched. Rollback = revert.
