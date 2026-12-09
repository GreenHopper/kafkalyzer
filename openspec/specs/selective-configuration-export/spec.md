# selective-configuration-export Specification

## Purpose

Allows users to choose which configuration groups and individual items are included when exporting a configuration archive—supporting cluster-only, script-only, personal-settings-only, or any granular combination—while ensuring partial archives import non-destructively without overwriting omitted data.

## Requirements

### Requirement: Group-Level Configuration Export Selection

When initiating a configuration export, the system SHALL present three top-level selectable groups—Cluster Configurations, Scripts, and Personal Settings—each with a tri-state selection control showing whether all, some, or none of its items are selected, plus quick actions to select or deselect everything. All available items SHALL start selected by default, and starting an export SHALL be disabled when nothing is selected.

#### Scenario: Exporting only cluster configurations
- **WHEN** the user opens the configuration export dialog, deselects Scripts and Personal Settings, leaves Cluster Configurations selected, and confirms the export
- **THEN** the exported archive SHALL contain the selected cluster profiles and their referenced certificate files
- **AND** the archive SHALL NOT contain saved scripts or personal settings

#### Scenario: Exporting only scripts
- **WHEN** the user selects only the Scripts group and confirms the export
- **THEN** the exported archive SHALL contain the selected saved scripts
- **AND** the archive SHALL NOT contain cluster profiles, certificate files, or personal settings

#### Scenario: Exporting only personal settings
- **WHEN** the user selects only the Personal Settings group and confirms the export
- **THEN** the exported archive SHALL contain the selected personal settings
- **AND** the archive SHALL NOT contain cluster profiles, certificate files, or saved scripts

#### Scenario: Empty selection blocks export
- **WHEN** the user deselects all items across all three groups
- **THEN** the export confirmation action SHALL be disabled so no empty configuration archive can be created

#### Scenario: Default selection allows one-step full export
- **WHEN** the user opens the configuration export dialog and confirms immediately without changing selections
- **THEN** all available cluster profiles, saved scripts, and personal setting categories SHALL be included in the exported archive

#### Scenario: Cancelling export writes no file
- **WHEN** the user adjusts selections in the export dialog and cancels the dialog or cancels the subsequent file save dialog
- **THEN** no archive file SHALL be written and no success notification SHALL be shown

### Requirement: Granular Item Selection Within Export Groups

Each top-level group in the configuration export dialog SHALL expand to allow selecting individual items within that group, updating the parent group's tri-state status and selected-count indicator as items are toggled.

#### Scenario: Exporting a single cluster out of multiple configured clusters
- **WHEN** four cluster profiles are configured and the user expands Cluster Configurations, selects only one profile, and exports
- **THEN** the Cluster Configurations group indicator SHALL reflect a partial selection of 1 of 4
- **AND** the exported archive SHALL contain only that one cluster profile and only the certificate files referenced by that profile
- **AND** the remaining three profiles and their certificate files SHALL NOT appear in the archive

#### Scenario: Exporting a subset of saved scripts
- **WHEN** five scripts are saved and the user expands Scripts, selects two of them, and exports
- **THEN** the Scripts group indicator SHALL reflect a partial selection of 2 of 5
- **AND** the exported archive SHALL contain only those two scripts

#### Scenario: Exporting specific personal setting categories
- **WHEN** the user expands Personal Settings and selects Appearance and General Settings while leaving Topic & Search Customizations and Window, Layout & Session State unselected
- **THEN** the exported archive SHALL contain stored appearance settings (theme, language, text scale) and general settings (output directory, limits, thresholds, startup tab restore)
- **AND** the archive SHALL NOT contain saved searches, table column presets, diff ignore lists, topic list preferences, local schema assignments, window geometry, sidebar layout, or open session tabs

#### Scenario: Machine-local internal flags are excluded from selective exports
- **WHEN** the user performs any selective export including Personal Settings
- **THEN** machine-local migration and one-time transition flags SHALL NOT be included in the exported archive

#### Scenario: Group with no available items
- **WHEN** no cluster profiles or no saved scripts exist on the installation
- **THEN** the empty group SHALL display a localized empty state and SHALL NOT prevent exporting items from the remaining groups

#### Scenario: Unreadable cluster or script store during export selection
- **WHEN** the stored cluster profiles or saved scripts cannot be read due to corrupt local data
- **THEN** that group SHALL be reported as unavailable rather than silently presented as an empty list
- **AND** the user SHALL still be able to select and export items from the remaining readable groups

#### Scenario: Missing certificate file on disk during selective cluster export
- **WHEN** a selected cluster references a keystore or truststore file that does not exist on disk
- **THEN** the export SHALL still succeed with the selected cluster profile metadata preserved and without failing the archive creation

#### Scenario: Disk write error during selective export
- **WHEN** writing the exported archive to the chosen file path fails
- **THEN** the system SHALL report the export error to the user and SHALL NOT show a success notification

### Requirement: Contextual Credential Encryption for Cluster Exports

The option to include sensitive credentials with mandatory passphrase encryption SHALL be available only when at least one cluster profile is selected for export. When no cluster profiles are selected, credential inclusion SHALL be disabled and cleared, and the archive SHALL be exported unencrypted as a `.zip` file.

#### Scenario: Credential option disabled when no clusters are selected
- **WHEN** the user deselects all cluster profiles while keeping Scripts or Personal Settings selected
- **THEN** the option to include sensitive credentials SHALL be disabled and unchecked
- **AND** confirming the export SHALL produce an unencrypted `.zip` archive without requesting a passphrase

#### Scenario: Encrypted export includes secrets only for selected clusters
- **WHEN** two clusters have stored keyring credentials and the user selects only one cluster together with "Include sensitive passwords in export" and a valid passphrase
- **THEN** the encrypted `.zip.age` archive SHALL contain credentials only for the selected cluster
- **AND** the unselected cluster's profile and credentials SHALL NOT be read into or present in the archive

### Requirement: Non-Destructive Partial Configuration Import

Importing a configuration archive that contains only a subset of groups or items SHALL apply only the data present in the archive and SHALL leave omitted groups, omitted local items, and machine-local settings untouched.

#### Scenario: Importing a script-only partial archive preserves existing scripts and clusters
- **WHEN** an installation has cluster "Prod", scripts "A" and "B", and custom Appearance settings, and the user imports an archive containing only script "C"
- **THEN** cluster "Prod", scripts "A" and "B", and the existing Appearance settings SHALL remain unchanged
- **AND** script "C" SHALL be added to the saved scripts list with its machine-specific output directory cleared

#### Scenario: Re-importing an existing script updates it in place
- **WHEN** an installation already has script "A" (same identifier) and script "B", and the user imports an archive containing an updated version of script "A"
- **THEN** script "A" SHALL be updated with the imported definition (with its output directory cleared)
- **AND** script "B" SHALL remain unchanged

#### Scenario: Importing a cluster-only archive does not overwrite the default output directory
- **WHEN** the user has configured a custom default output directory and imports an archive containing only cluster profiles
- **THEN** the configured default output directory and all other personal settings SHALL remain unchanged

#### Scenario: Importing a personal-settings-only archive applies selected categories immediately
- **WHEN** the user imports an archive containing only Appearance settings (such as dark theme and German locale)
- **THEN** the imported Appearance settings SHALL take effect immediately
- **AND** existing cluster profiles, saved scripts, and omitted personal setting categories SHALL remain unchanged

#### Scenario: Importing scripts while local script store is unreadable
- **WHEN** the local saved script store is corrupt and unreadable, and the user imports an archive containing scripts
- **THEN** the import SHALL refuse to overwrite the corrupt script store and SHALL report an unreadable-data error to the user
