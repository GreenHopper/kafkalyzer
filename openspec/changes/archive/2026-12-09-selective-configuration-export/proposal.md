# Proposal

## Why

Global configuration export currently bundles every stored preference, every cluster profile, and every saved script into a single all-or-nothing archive. Users frequently need to share or back up only a specific slice of their setup—such as a single cluster connection out of several, a subset of diagnostic scripts, or just their personal appearance and workflow settings—without leaking unrelated clusters, scripts, or machine-local preferences.

## What Changes

- **Selective Configuration Export Dialog**: Replace the credentials-only prompt in the Settings "Configuration" export flow with an interactive selection dialog organized into three top-level groups—**Cluster Configurations**, **Scripts**, and **Personal Settings**—each with a tri-state group toggle and expandable per-item selection:
  - **Cluster Configurations**: Choose all, none, or specific cluster profiles by name (displaying environment tags and bootstrap servers for clarity). Only the selected clusters' certificate files (`files/` keystore and truststore entries) and optional credentials are bundled.
  - **Scripts**: Choose all, none, or individual saved scripts by name.
  - **Personal Settings**: Choose all, none, or individual personal setting categories: **Appearance** (theme, language, text scale), **General Settings** (output directory, result/buffer/history limits, thresholds, session restore toggle), **Topic & Search Customizations** (saved searches, message table column presets, diff ignore lists, topic list filters/favourites, local schema assignments), and **Window, Layout & Session State** (window geometry, sidebar layout, view/sort/dock/JSON viewer preferences, open session tabs, recent topics).
  - Include global "Select all" / "Deselect all" actions, per-group selection counts, and disable the Export button when nothing is selected.
  - Keep the existing passphrase-encrypted credentials option (`age-encryption.org/v1`) integrated in the export dialog; disable/hide it when zero clusters are selected since only cluster profiles store keyring credentials.
- **Selective Export Service & Key Classification**: Add a `ConfigurationExportSelection` model and deterministic `SharedPreferences` key classifier in the shared service layer (`lib/src/services/`) and extend `SettingsService.exportConfiguration` with an optional `selection` parameter. Machine-local internal flags (`credentials_migrated_to_keyring_v1`, `tls_verification_transition_v1`) are excluded from selective exports. When `selection` is omitted, full-export behavior remains backwards-compatible.
- **Safe Partial Configuration Import**: Ensure importing a partial configuration bundle never overwrites or resets omitted groups:
  - Merge imported `saved_scripts_v1` entries into existing local scripts (updating matching script IDs, adding new ones, and preserving existing local scripts absent from the bundle, while refusing to overwrite an unreadable script store).
  - Only validate/rewrite `general_default_output_dir` during import when `general_default_output_dir` is actually present in the imported archive, so cluster-only or script-only imports never alter the user's configured default output directory.
- **Settings Description & Localization**: Update the Settings "Configuration" section copy (`globalConfigDescription`) and localize every new UI string in both `app_en.arb` and `app_de.arb`.

## Capabilities

### New Capabilities
- `selective-configuration-export`: Granular group- and item-level selection for configuration bundle exports (cluster profiles, scripts, and personal setting categories), contextual credential encryption controls, and non-destructive partial bundle import semantics.

### Modified Capabilities
- `ergonomic-settings-and-cluster-onboarding`: Update the Configuration section scope description in `SettingsView` to communicate that the global Configuration section supports full or selective export and import of cluster profiles, scripts, and personal settings rather than only all-or-nothing complete backups.

## Read-Only Impact

No new Kafka or Schema Registry calls. All changes are local configuration serialization, archive packaging, preference merging, and Settings UI dialogs.

## Non-Goals & Prerequisites

- **Non-goals**:
  - Selective filtering on the *import* side (picking individual items out of an archive during import); users control what enters the archive at export time, while import safely merges whatever the archive contains.
  - Changing the existing cluster-only quick export/import (`clusters.json` / `clusters_export.zip`) in `SettingsClusterSection` or the single-script JSON export/import in `ScriptManagerView`.
  - Persisting `TimeDisplaySettings` to `SharedPreferences` (currently session-only; out of scope for this change).
  - Adding Rust bridge APIs or changing the `age` encryption format.
- **Prerequisites**: None. All foundational capabilities (`secure-credentials-storage`, `cluster-profile-persistence`, `archive-import-safety`, `feature-module-boundaries`) are already implemented.

## Impact

- **Shared Services**: New `lib/src/services/configuration_export_selection.dart`; updated `lib/src/services/settings_service.dart` (staying well within the 800-line file-size limit and zero feature imports).
- **Settings Feature UI & Controller**: New `lib/src/features/settings/presentation/widgets/export_configuration_dialog.dart` and shared `export_credentials_section.dart` (reused by `export_credentials_dialog.dart`); updated `settings_import_export_controller.dart` and `settings_config_section.dart`.
- **Localization**: New and updated entries in `lib/l10n/app_en.arb` and `lib/l10n/app_de.arb`, plus regenerated `lib/l10n/app_localizations*.dart`.
- **Tests & Mocks**: Regenerated `test/src/features/settings/presentation/settings_view_test.mocks.dart` (via `build_runner`), plus new unit and widget tests for key classification, selective export/import, script merge semantics, and dialog interactions.
