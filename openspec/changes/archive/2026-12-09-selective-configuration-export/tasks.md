# Tasks

## 1. Selection Model, Key Classification, and Script Merge Helpers

- [x] 1.1 Create `lib/src/services/configuration_export_selection.dart` defining `PersonalSettingCategory` (`appearance`, `general`, `topicAndSearch`, `windowAndLayout`), `ConfigurationExportSelection`, `classifyPersonalSettingKey`, excluded machine-local key constants (`credentials_migrated_to_keyring_v1`, `tls_verification_transition_v1`), and `mergeImportedScriptsJson` (without importing any feature module)
- [x] 1.2 Add unit tests in `test/src/services/configuration_export_selection_test.dart` covering all four `PersonalSettingCategory` mappings (exact keys and dynamic prefixes), exclusion of machine-local flags and cluster/script keys, `ConfigurationExportSelection` empty/non-empty checks, and `mergeImportedScriptsJson` (adding new scripts, updating matching IDs, clearing `outputDirectory`, preserving existing non-matching scripts and unreadable raw entries, and throwing `StoredDataUnreadableException` on corrupt local store)

## 2. Selective Export and Non-Destructive Partial Import in SettingsService

- [x] 2.1 Extend `SettingsService.exportConfiguration` in `lib/src/services/settings_service.dart` with an optional `ConfigurationExportSelection? selection` parameter that filters `cluster_profiles` (and their `files/` certificates and optional keyring secrets), `saved_scripts_v1`, and classified personal settings when `selection != null`, while keeping `selection == null` backwards-compatible
- [x] 2.2 Update `SettingsService.importConfiguration` and `_fixImportedPaths` so `general_default_output_dir` is only validated/written when present in the archive, `saved_scripts_v1` is validated and merged non-destructively via `mergeImportedScriptsJson` before any files or preferences are written, and `settingsReloadVersion` (`ValueNotifier<int>`) is incremented after a successful import
- [x] 2.3 Add unit tests in `test/src/services/settings_service_test.dart` for cluster-only export (including subset of clusters, selective `files/` bundling, and selective encrypted secrets), script-only export (subset of scripts), personal-settings-only export (subset of categories, zero machine-local key leakage), partial script import merging without dropping existing local scripts, unreadable local script store refusal, and cluster-only import preserving `general_default_output_dir`

## 3. Localization Catalogues

- [x] 3.1 Add all new selective-export labels, group titles, personal-setting category names and summaries, selection counts, quick-action labels, empty/unreadable-store notices, disabled-credentials hint, and updated `globalConfigDescription` to both `lib/l10n/app_en.arb` and `lib/l10n/app_de.arb` with matching keys and placeholders
- [x] 3.2 Run `flutter gen-l10n` to regenerate `lib/l10n/app_localizations*.dart` and verify the localization catalogue parity test passes

## 4. Selective Export Dialog and Settings Integration

- [x] 4.1 Extract `ExportCredentialsSection` (`lib/src/features/settings/presentation/widgets/export_credentials_section.dart`) using `package:material_ui/material_ui.dart` and refactor `ExportCredentialsDialog` to compose it with unchanged behavior
- [x] 4.2 Create `ExportConfigurationDialog` (`lib/src/features/settings/presentation/widgets/export_configuration_dialog.dart`) using `package:material_ui/material_ui.dart` with Select all / Deselect all actions, three expandable tri-state groups (Cluster Configurations with `EnvironmentTagChip` + bootstrap servers, Scripts with step counts, Personal Settings with 4 categories), unreadable/empty-group states, contextual `ExportCredentialsSection` (enabled only when at least one cluster is selected, reset and disabled otherwise), and disabled Export button when selection is empty or passphrase is invalid
- [x] 4.3 Update `SettingsImportExportController` (`lib/src/features/settings/presentation/controllers/settings_import_export_controller.dart`) to accept an optional `ScriptController? scriptController` constructor parameter (defaulting to `getIt<ScriptController>()` when registered), open `ExportConfigurationDialog` from `exportConfiguration`, and pass the chosen `ConfigurationExportSelection` and optional passphrase to `SettingsService.exportConfiguration`
- [x] 4.4 Update `GeneralSettingsSection` (`lib/src/features/settings/presentation/widgets/general_settings_section.dart`) to listen to `SettingsService.settingsReloadVersion` so imported personal settings update the visible General settings fields immediately without reopening Settings
- [x] 4.5 Regenerate checked-in test mocks with `dart run build_runner build --delete-conflicting-outputs` so `test/src/features/settings/presentation/settings_view_test.mocks.dart` reflects the updated `SettingsService.exportConfiguration` signature

## 5. Widget and Controller Tests

- [x] 5.1 Add widget tests in `test/src/features/settings/presentation/widgets/export_configuration_dialog_test.dart` covering default full selection, tri-state group toggles, granular item selection (1 of N clusters, subset of scripts, subset of personal categories), Select all / Deselect all, empty selection disabling Export, credentials checkbox disabled/cleared when zero clusters are selected, passphrase validation when clusters are selected, unreadable/empty group presentation, and German localization rendering
- [x] 5.2 Update `test/src/features/settings/presentation/controllers/settings_import_export_controller_test.dart` (and `settings_view_test.dart` if affected by updated copy or mocks) to verify selective export parameters flow through to `SettingsService.exportConfiguration`, cancellation writes nothing, and failures surface an error SnackBar without a success message

## 6. Final Verification

- [x] 6.1 Run `dart format --output=none --set-exit-if-changed lib test`, `flutter analyze`, `flutter test`, `scripts/check_read_only.sh`, and `scripts/quality_gates.sh` (confirming file-size guard, session-wide state locator guard, feature import-cycle guard, shared-module import guard, legacy-material guard, localization guard, and mock drift guard all pass)
