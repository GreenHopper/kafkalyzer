# Spec Delta

## MODIFIED Requirements

### Requirement: Constrained Settings View Layout and Clear Configuration Scope

The `SettingsView` SHALL constrain its content to an ergonomic maximum desktop reading width (max width 960 px, horizontally centered), arrange numeric settings in a multi-column row, and visually distinguish global application configuration backup/restore from cluster ZIP export/import. It SHALL group its content into titled sections in this order: Appearance, General, Configuration, Cluster configuration, followed by the diagnostics and About sections.

#### Scenario: Displaying constrained settings layout
- **WHEN** the user opens `SettingsView` on a desktop display wider than 960 px
- **THEN** the settings form content SHALL be centered with a maximum width constraint of 960 px
- **AND** the numeric fields for max script runs and max concurrent lag queries SHALL be rendered in a side-by-side row

#### Scenario: Distinguishing configuration backup from cluster export
- **WHEN** viewing the configuration management sections in `SettingsView`
- **THEN** the global configuration section SHALL explicitly indicate that it supports exporting or importing full or selected cluster configurations, scripts, and personal settings
- **AND** the cluster configuration section SHALL indicate that it exports or imports selected cluster profiles and certificates as a ZIP bundle

#### Scenario: Section order
- **WHEN** the user opens `SettingsView`
- **THEN** the Appearance section with theme, language, text size and time display SHALL come first
- **AND** the General section SHALL follow it, before the Configuration section
