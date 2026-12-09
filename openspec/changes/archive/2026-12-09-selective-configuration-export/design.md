# Design

## Context

`SettingsService.exportConfiguration` currently dumps all `SharedPreferences` keys into `preferences.json` inside a `.zip` (or passphrase-encrypted `.zip.age`) archive, copying every configured cluster's keystore/truststore into `files/` and optionally injecting every cluster's keyring secrets. Meanwhile, `SettingsService.importConfiguration` merges `cluster_profiles` via `mergeImportedProfiles`, overwrites `saved_scripts_v1` wholesale, and unconditionally resets `general_default_output_dir` when absent from the archive.

See [proposal.md](proposal.md) for motivation and [specs/selective-configuration-export/spec.md](specs/selective-configuration-export/spec.md) for behavioral requirements.

Key architectural constraints that shape this design:
- **Shared-module boundary (`feature-module-boundaries`)**: `lib/src/services/` MUST NOT import any `lib/src/features/` module. Feature-to-feature imports flow one way (`features/settings` → `features/cluster`, `features/settings` → `features/scripting`).
- **State lifetime (`controller-state-lifetime`)**: Session-wide controllers (`ClusterListController`, `ScriptController`, `SettingsService`) are passed through constructor parameters defaulting to `getIt<T>()`. Selection state inside the export dialog is strictly view-owned.
- **File size limit**: Hand-written Dart files MUST stay at or below 800 lines (`settings_service.dart` is currently 703 lines).
- **UI kit & localization**: All widgets MUST import `package:material_ui/material_ui.dart` (never `package:flutter/material.dart`), localize every user-facing string in both `app_en.arb` and `app_de.arb`, and give icon-only buttons tooltips and semantic labels.

## Goals / Non-Goals

**Goals:**
- Provide a clean, deterministic preference-key classification so selective exports include strictly the chosen clusters, scripts, and personal setting categories with zero leakage of unselected or machine-local keys.
- Keep `SettingsService` free of feature-module imports and well below 800 lines.
- Make partial configuration imports safe and non-destructive for scripts, clusters, and omitted personal settings.
- Reuse credential/passphrase validation UI between the selective configuration export dialog and the existing cluster-section export dialog without duplicating validation logic.

**Non-Goals:**
- Import-side cherry-picking UI (filtering items out of an archive on import).
- Modifying the standalone cluster ZIP (`clusters.json`) or standalone script JSON export formats.
- Changing Rust code, bridge DTOs, or `age-encryption.org/v1` cryptography.
- Adding new third-party Dart or Rust dependencies.

## Decisions

### 1. Layer Assignment: Pure Dart Service & Settings Feature UI
All new code lives in Dart (`lib/src/services/` and `lib/src/features/settings/`).
- **Rationale**: `SharedPreferences` layout, configuration archive assembly, and the Settings export dialog exist exclusively in the Flutter desktop application (neither `kafkalyzer-mcp` nor the headless script runner exports or imports configuration bundles). Placing preference classification in `kafkalyzer-core` would add bridge boilerplate with no second caller.
- **Alternative considered**: Implementing archive assembly in Rust. Rejected because `SharedPreferences` is owned by Flutter and the existing ZIP assembly (`package:archive`) and `age` bridge (`encryptBundle`) already work reliably in Dart.

### 2. Selection Model & Preference Classification in Shared Services
Introduce `lib/src/services/configuration_export_selection.dart` (no feature imports) containing:
- `enum PersonalSettingCategory { appearance, general, topicAndSearch, windowAndLayout }`
- `class ConfigurationExportSelection` with:
  - `final Set<String> clusterNames`
  - `final Set<String> scriptIds`
  - `final Set<PersonalSettingCategory> personalSettings`
  - Convenience getters: `bool get hasClusters`, `bool get hasScripts`, `bool get hasPersonalSettings`, `bool get isEmpty`.
- Pure classification helper `PersonalSettingCategory? classifyPersonalSettingKey(String key)` mapping every persisted user preference key deterministically:
  - `appearance`: `appearance_theme_mode`, `appearance_locale`, `appearance_text_scale`, `theme_mode`
  - `general`: `general_default_output_dir`, `default_result_limit`, `topic_partition_skew_threshold_percent`, `scripting_max_run_history`, `analysis_history_per_topic`, `analysis_confirm_threshold`, `consumer_max_concurrent_queries`, `consumer_lag_warn_threshold`, `message_buffer_limit`, `restore_open_tabs_on_startup`, `general_restore_tabs`
  - `topicAndSearch`: prefixes `search_presets_`, `topic_columns_preset_`, `diff_ignore_paths_`, `topic_list_prefs_`, `local_schema_assignments_`
  - `windowAndLayout`: `window_state_v1`, `explorer_sidebar_collapsed`, `explorer_sidebar_width`, `script_manager_sidebar_collapsed`, `script_run_sidebar_collapsed`, `script_result_view_mode`, `script_result_active_view`, `topic_detail_view_mode`, `message_inspector_dock_position`, `recent_topics_history`, and prefixes `message_sort_order_`, `message_sort_field_`, `json_view_mode_`, `json_hide_null_`, `cluster_session_tabs_`
- Explicitly excluded machine-local keys (`credentials_migrated_to_keyring_v1`, `tls_verification_transition_v1`) return `null` and are never emitted during selective export.
- Pure script-merge helper `mergeImportedScriptsJson(...)` (operating on decoded JSON lists + `parseStoredList`) so `settings_service.dart` remains well under the 800-line limit.
- **Rationale**: Keeps `SettingsService` decoupled from `features/cluster` and `features/scripting` (satisfying `feature-module-boundaries`), keeps every file compact, and makes key classification trivially unit-testable.
- **Alternative considered**: Exporting a "misc / other" bucket for unrecognized `SharedPreferences` keys. Rejected because unknown/internal keys could accidentally leak machine-local state into partial exports; keeping an explicit classifier ensures a cluster-only or appearance-only archive is completely clean and predictable. When `selection == null`, `SettingsService.exportConfiguration` preserves its existing full-dump behavior for backwards compatibility.

### 3. Additive `SettingsService.exportConfiguration` API & Archive Compatibility
Extend `SettingsService.exportConfiguration` additively:
```dart
Future<String?> exportConfiguration({
  required String dialogTitle,
  String? encryptionPassphrase,
  ConfigurationExportSelection? selection,
})
```
- When `selection == null`, behavior is unchanged (exports all keys, all clusters, all scripts).
- When `selection != null`:
  - **Clusters**: Only if `selection.hasClusters`, read `cluster_profiles`, filter entries whose `'name'` is in `selection.clusterNames`, process secrets (if `encryptionPassphrase != null`) and keystore/truststore `files/` entries ONLY for those selected clusters, and write `cluster_profiles` into `preferences.json` only if at least one selected cluster matched.
  - **Scripts**: Only if `selection.hasScripts`, read `saved_scripts_v1`, filter entries whose `'id'` is in `selection.scriptIds`, and write `saved_scripts_v1` into `preferences.json` only if at least one selected script matched.
  - **Personal Settings**: Iterate `prefs.getKeys()`, skip `cluster_profiles`, `saved_scripts_v1`, and excluded machine-local flags, and include a key if and only if `classifyPersonalSettingKey(key)` is in `selection.personalSettings`.
- Archive layout stays identical (`preferences.json` + optional `files/<basename>` inside `.zip` or `.zip.age`), so archives produced by selective export remain 100% compatible with existing import flows and `age` CLI decryption.

### 4. Non-Destructive Partial Import Semantics
Update `SettingsService.importConfiguration` so partial archives never clobber omitted data:
1. **Guard `general_default_output_dir`**: In `_fixImportedPaths`, only validate/reset `general_default_output_dir` if `allPrefs.containsKey('general_default_output_dir')`. If omitted from the archive, leave the local setting untouched.
2. **Merge `saved_scripts_v1` instead of overwriting**:
   - During the pre-write validation phase (before extracting files or writing any preference), if `parsedPrefs.containsKey('saved_scripts_v1')`:
     - Validate that the imported value decodes to a JSON `List`; if malformed, drop the key (matching existing behavior).
     - Read existing `saved_scripts_v1` from `SharedPreferences` (if present) and parse with `parseStoredList`. If `storeUnreadable`, write backup if needed and throw `StoredDataUnreadableException('saved_scripts_v1', backupPath: ...)` *before* modifying any file or preference.
     - For each imported script entry (a `Map`), clear `outputDirectory` to `null`. If it has a non-empty `String id` matching an existing entry's `id`, replace that existing entry in place; otherwise append it.
     - Preserve all non-matching existing scripts and any `rawUnreadable` entries verbatim.
     - Store the merged JSON array back into `parsedPrefs['saved_scripts_v1']` so the normal write loop persists it atomically alongside any other imported preferences.
3. **Refresh live Settings UI after import**:
   - Add a `ValueNotifier<int> settingsReloadVersion = ValueNotifier<int>(0)` on `SettingsService`, incremented at the end of a successful `importConfiguration`.
   - `GeneralSettingsSection` listens to `settingsReloadVersion` and reloads its displayed `_prefs` values so importing personal settings updates the visible General fields immediately (matching how `AppearanceSettings` already updates live).

### 5. Reusable Credentials Section & Selective Export Dialog
- Extract `ExportCredentialsSection` (`lib/src/features/settings/presentation/widgets/export_credentials_section.dart`) encapsulating the "Include sensitive passwords in export" checkbox, passphrase & confirmation `TextField`s (12-char min, visibility toggles, no autocomplete/suggestions), and security/not-recoverable warning box.
  - Both `ExportCredentialsDialog` (used by `SettingsClusterSection.exportSelectedClusters`) and the new `ExportConfigurationDialog` compose `ExportCredentialsSection`, guaranteeing identical security UX and zero duplicated validation logic.
- Create `ExportConfigurationDialog` (`lib/src/features/settings/presentation/widgets/export_configuration_dialog.dart`):
  - Constructor inputs (no `getIt` lookups): `title`, `l10n`, `clusters` (`List<ClusterProfile>`), `scripts` (`List<Script>`), `clusterStoreUnreadable` (`bool`), `scriptStoreUnreadable` (`bool`).
  - Returns `ConfigurationExportChoice(selection, passphrase)` or `null` on cancel.
  - Initial state: all readable clusters selected, all readable scripts selected, all 4 `PersonalSettingCategory` values selected, `_includeCredentials = false`.
  - Top bar: "Select all" and "Deselect all" actions.
  - Three expandable group cards/tiles (`Cluster Configurations`, `Scripts`, `Personal Settings`):
    - Header row: tri-state `Checkbox`, group icon, localized group title, localized count chip/label (`selected / total`), and expand/collapse `IconButton` with tooltip and semantic label.
    - Clicking the tri-state checkbox toggles all selectable items in that group on/off.
    - Expanding **Cluster Configurations** lists each cluster with checkbox, name, `EnvironmentTagChip(profile: cluster, compact: true)`, and `bootstrapServers` subtitle (or an inline unreadable/empty notice).
    - Expanding **Scripts** lists each script with checkbox, name, and localized step count subtitle (or an inline unreadable/empty notice).
    - Expanding **Personal Settings** lists the 4 categories with checkbox, localized title, and localized summary of included settings.
  - Credentials section below a divider:
    - Enabled when `selectedClusterNames.isNotEmpty`.
    - When `selectedClusterNames.isEmpty`, automatically resets `_includeCredentials = false` and renders disabled with a concise localized explanation (that credentials apply only to exported cluster profiles).
  - Footer `Export` button disabled when `selection.isEmpty` or when credentials are enabled with invalid/mismatched passphrase.
- Update `SettingsImportExportController`:
  - Add optional `ScriptController? scriptController` constructor parameter (defaulting to `getIt<ScriptController>()` when registered, or lazily resolved at call time? Wait: per `controller-state-lifetime`, resolve in constructor default `scriptController ?? (getIt.isRegistered<ScriptController>() ? getIt<ScriptController>() : null)` or `scriptController ?? getIt<ScriptController>()`—check `settings_import_export_controller_test.dart` which instantiates `SettingsImportExportController(settingsService: ..., clusterListController: ...)` without registering `ScriptController` in `getIt`! So checking `scriptController ?? (getIt.isRegistered<ScriptController>() ? getIt<ScriptController>() : null)` or updating the test to pass a `MockScriptController` keeps unit tests clean and satisfies the state-lifetime guard!). Let's pass `ScriptController?` through `SettingsView` / `SettingsConfigSection` / `SettingsImportExportController` cleanly using the constructor-default pattern and update `settings_import_export_controller_test.dart` to pass a mock `ScriptController`.
  - `exportConfiguration` opens `ExportConfigurationDialog` instead of `ExportCredentialsDialog` and forwards both `selection` and `encryptionPassphrase` to `_settingsService.exportConfiguration`.

### 6. Dependencies
No new Dart packages or Rust crates are added. All components use existing project dependencies (`material_ui`, `archive`, `shared_preferences`, `file_picker`, `path`, `flutter_test`, `mockito`) across Linux, macOS, and Windows.

## Risks / Trade-offs

- **[Risk] New `SharedPreferences` keys added in future features are not automatically classified** → Mitigation: Document the registry in `configuration_export_selection.dart` clearly and add a unit test covering every key prefix and exact key so new settings are consciously assigned a category during development.
- **[Risk] Exporting a personal setting category whose keys are still at implicit defaults (absent from `SharedPreferences`) writes `{}` for that category** → Mitigation: Matches existing `exportConfiguration` semantics (which exports stored keys); importing `{}` succeeds cleanly without altering target settings.
- **[Risk] Existing widget tests (`settings_import_export_controller_test.dart`, `settings_view_test.dart`) mock `SettingsService.exportConfiguration` without the new optional `selection` parameter** → Mitigation: Regenerate `settings_view_test.mocks.dart` via `dart run build_runner build --delete-conflicting-outputs` and update mock stubs/verifications to match the new optional named parameter.
- **[Risk] Corrupted local `saved_scripts_v1` on the target machine during partial import** → Mitigation: Pre-validate with `parseStoredList` before writing any extracted files or preferences, write backup via `writeStoreBackup`, and abort with `StoredDataUnreadableException` so no local data is lost or partially mutated.
- **[Risk] `SettingsService` approaches the 800-line source-file limit** → Mitigation: Keep `ConfigurationExportSelection`, key classification, and script-merge JSON logic in `lib/src/services/configuration_export_selection.dart` so both files stay well below 800 lines.

## Migration Plan

No data migration is required. Existing `.zip` and `.zip.age` configuration archives remain fully importable, and existing `SettingsService.exportConfiguration` callers that omit `selection` continue to perform a full export.
