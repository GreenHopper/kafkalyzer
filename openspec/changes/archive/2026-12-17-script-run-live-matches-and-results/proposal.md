# Proposal

## Why

Three friction points in the script run workflow:

1. While a step runs, the monitor shows only the remaining message count and a time estimate. The user cannot see
   whether the run is finding anything until a step completes.
2. After an export, the completion notification stays on screen until the user closes it. It covers the action
   button in the lower right corner (e.g. "New Run").
3. A run whose step failed stays on the run monitor. The messages that the other steps found are only reachable
   through the "History" tab and a click on the run entry. The monitor offers no direct way to them.

This change is not listed in `design/kafkalyzer_verbesserungskonzept_und_roadmap.md` or in the code-quality backlog.
It is a user-reported usability fix.

## What Changes

- The run monitor shows a live match count while a step runs: per topic next to the remaining count and time
  estimate, and summed per step in the step's subtitle.
- The shared topic progress row shows the match count in the running state too. The topic detail scan progress
  uses the same row and gets the same live count. Its completed state already shows it.
- Export completion notifications time out on their own again. Today they persist because they carry an action.
  This is a fix: the existing `downloaded-file-actions` spec already expects them to time out ("lets it time
  out"), so it needs no spec delta.
- When a run has ended (completed, failed or cancelled), the run monitor shows a "Show Results" button next to
  "New Run". It opens that run's details in the History tab, the same view that a completed run opens
  automatically today.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `ergonomic-script-workspace`: adds two requirements for the run monitor (live match count while running, direct
  access to the results of an ended run).

## Impact

- Code: `lib/src/ui/topic_progress_tile.dart`, `lib/src/ui/widgets/export_notification_helper.dart`,
  `lib/src/features/scripting/presentation/widgets/script_progress_widget.dart`,
  `lib/src/features/scripting/presentation/widgets/script_run_view.dart`,
  `lib/src/features/scripting/presentation/script_manager_view.dart`, `lib/l10n/app_en.arb`, `lib/l10n/app_de.arb`
  (plus the regenerated localizations).
- Tests: `test/src/ui/topic_progress_tile_test.dart`,
  `test/src/features/scripting/presentation/widgets/script_run_view_test.dart`, a new test for the export
  notification helper.
- Read-only impact: no new Kafka or Schema Registry calls. The match counts already exist in memory. The results
  view reads the run directory that the runner already writes.
- No Rust, bridge or stored-data changes.

## Non-Goals

- No change to how runs are stored, how history is listed, or to the headless runner's output.
- No auto-navigation to History for failed runs. The user stays on the monitor to read the error and decides when
  to open the results.
- No change to other snackbars that carry an action (`main_layout.dart`, `topic_utils.dart`). They are outside
  the export flow.

## Prerequisites

None.
