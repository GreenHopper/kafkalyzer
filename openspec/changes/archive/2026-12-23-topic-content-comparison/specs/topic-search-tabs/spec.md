# Spec Delta

## MODIFIED Requirements

### Requirement: Independent Tab Closure and Resource Cleanup

The system SHALL allow closing individual topic tab sessions independently, disposing only the closed tab's streaming, analysis and comparison resources while keeping other open tabs intact. When a tab has an active search stream, an active analysis scan or an active comparison scan, the system SHALL require explicit user confirmation before closing.

#### Scenario: Closing a tab with no active operations

- **WHEN** the user clicks the close button on a tab that has no active search stream, no active analysis scan and no active comparison scan
- **THEN** the system SHALL close the tab immediately without showing a confirmation dialog
- **AND** the system SHALL terminate that tab's streaming, analysis and comparison controllers and remove the tab from the tab bar

#### Scenario: Closing a tab with an active search or analysis

- **WHEN** the user clicks the close button on a tab that has an active search stream or an active analysis scan
- **THEN** the system SHALL display an alert dialog informing the user that a search or analysis is still running
- **AND** the dialog SHALL offer the user the choice to confirm closing (which cancels the operation and closes the tab) or to cancel the close action (which keeps the tab open and the operation running)
- **AND** if the user confirms, the system SHALL stop the running operation, dispose the tab's controllers, and remove the tab from the tab bar
- **AND** if the user cancels, the tab SHALL remain open and the operation SHALL continue running

#### Scenario: Closing a tab with an active comparison

- **WHEN** the user clicks the close button on a tab that has an active comparison scan
- **THEN** the system SHALL display the same confirmation dialog as for a running search or analysis
- **AND** if the user confirms, the system SHALL stop reading both topics, dispose the tab's controllers, and remove the tab from the tab bar
- **AND** if the user cancels, the tab SHALL remain open and the comparison SHALL continue running

#### Scenario: Running comparison is visible on the tab

- **WHEN** a comparison scan is running in a tab that is not selected
- **THEN** the tab SHALL show the same running indicator as for a running analysis

#### Scenario: Closing one of multiple tabs for the same topic

- **WHEN** the user clicks the close button on a tab that has sibling tabs open for the same topic and confirms closure
- **THEN** the system SHALL terminate that tab's streaming controller and remove only that tab from the tab bar
- **AND** remaining tabs for the same topic SHALL continue running and retain their state
- **AND** the system SHALL activate the next appropriate remaining tab

#### Scenario: Closing the last open tab

- **WHEN** the user closes the only remaining open tab in the Explorer view (with confirmation if an operation is running)
- **THEN** the system SHALL dispose that tab's resources and display the empty "no topic selected" state
