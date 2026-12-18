# Tasks

No Rust, bridge or mock changes. All work is Dart presentation code.

## 1. Localization

- [x] 1.1 Add ARB keys `matchesSoFar` (plural `count`, placeholder `formatted`; en "{formatted} matches", de
  "{formatted} Treffer") and `showRunResults` (en "Show Results", de "Ergebnisse anzeigen") to
  `lib/l10n/app_en.arb` (with `@` metadata) and `lib/l10n/app_de.arb`; run `flutter gen-l10n` and verify the
  generated getters exist with `flutter analyze lib/l10n`

## 2. Live match count

- [x] 2.1 In `lib/src/ui/topic_progress_tile.dart`, running branch: append ` · <matchesSoFar>` to the
  remaining/ETA line when `matchCount != null`; leave the `progress == null` case unchanged. Extend
  `test/src/ui/topic_progress_tile_test.dart` with running + matchCount (en and de) and running without
  matchCount; verify with `flutter test test/src/ui/topic_progress_tile_test.dart`
- [x] 2.2 In `script_progress_widget.dart`, show the summed match count (`matchesFoundInTopics`) as the step
  subtitle while the step is `running`, rebuilt on `runner.multiSearchController`; add a widget test in
  `test/src/features/scripting/presentation/widgets/script_progress_widget_test.dart` that a running step with
  mocked match counts shows the sum; verify with `flutter test` on that file
- [x] 2.3 Run the topic detail tests (`flutter test test/src/features/topic`) and update any assertion on the
  running-state text of the scan progress tile

## 3. Export notification timeout

- [x] 3.1 Set `persist: false` on the `SnackBar` in `lib/src/ui/widgets/export_notification_helper.dart`; add
  `test/src/ui/widgets/export_notification_helper_test.dart` that shows the snackbar, pumps past the duration
  and asserts it is gone (register a fake `FileOpenerService` in `getIt`); verify with `flutter test` on that file

## 4. Show Results from the run monitor

- [x] 4.1 In `script_manager_view.dart`, extract `_openRunInHistory(ScriptRun run)` (sets `_rerunParams = null`,
  `_autoOpenRun = run`, switches to tab 1) and use it in the existing completed-run branch; verify existing
  scripting tests still pass (`flutter test test/src/features/scripting`)
- [x] 4.2 Add `onShowResults` to `ScriptRunView`; in `_buildMonitor` show an `OutlinedButton` labelled
  `showRunResults` left of "New Run" when not running, `_isMonitoring`, and `currentRun` belongs to this script
  with a non-empty `path`; wire it to `_openRunInHistory` in `ScriptManagerView`
- [x] 4.3 Extend `script_run_view_test.dart`: button visible after a run ends with status error and with status
  cancelled, tapping it calls `onShowResults` with that run; button hidden while running and when `currentRun`
  is null; verify with `flutter test` on that file

## 5. Verification

- [x] 5.1 Run `dart format lib test`, `flutter analyze`, `flutter test`, `scripts/check_read_only.sh` and
  `scripts/quality_gates.sh`; all pass (cargo steps are unaffected; run `cargo fmt --check`, `cargo clippy` and
  `cargo test` only if the gate script requires them)
- [x] 5.2 Manual check in `flutter run`: a script with a failing step shows live match counts while running,
  "Show Results" after it ends opens the run in History, and a message export snackbar disappears after ~8 s
