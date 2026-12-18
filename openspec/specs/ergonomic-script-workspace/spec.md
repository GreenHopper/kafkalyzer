# ergonomic-script-workspace Specification

## Purpose

Provides a secure, self-documenting, and ergonomic scripting execution workspace with confirmation guards for script deletion, searchable script catalog, constrained parameter forms, and read-only pipeline step preview.

## Requirements

### Requirement: Confirmation Guard for Script Deletion
Deleting a script from `ScriptManagerView` SHALL require explicit user confirmation via an `AlertDialog` before removing the script from storage.

#### Scenario: User clicks delete on a script in the sidebar
- **WHEN** the user triggers the delete action on a script item in `ScriptManagerView`
- **THEN** a confirmation dialog SHALL be displayed naming the script to be deleted
- **AND** the script SHALL only be deleted from storage if the user explicitly confirms the dialog action

#### Scenario: User cancels script deletion
- **WHEN** the deletion confirmation dialog is displayed and the user cancels or dismisses it
- **THEN** the script SHALL remain intact in storage and in the sidebar list

---

### Requirement: Constrained Parameter Form and Pipeline Preview in ScriptRunView
The `ScriptRunView` form SHALL constrain parameter input widths to an ergonomic maximum (<= 560px), place the primary "Run Script" button directly below the inputs, and display a read-only overview of the script's configured execution steps and target topics alongside the form in a responsive two-column layout.

#### Scenario: Viewing a multi-step script in the Run tab
- **WHEN** a user selects a script in `ScriptManagerView` on the "Run" tab
- **THEN** the view SHALL display a two-column workspace on desktop viewports (>= 900px)
- **AND** the left column SHALL contain the target cluster selection, typed variable input fields with clean visual badges, and the primary run button
- **AND** the right column SHALL display a read-only pipeline preview detailing each step's name, target topics, filter template, and extracted variables

#### Scenario: Responsive adaptation on narrow viewports
- **WHEN** the window width is narrower than 900px
- **THEN** the parameter form and pipeline preview SHALL stack vertically into a single scrollable column

---

### Requirement: Inline Script Search in ScriptManagerView
The `ScriptManagerView` sidebar SHALL provide an inline search field to filter the script list by script name in real-time.

#### Scenario: Filtering scripts by name
- **WHEN** the user enters a search query in the script sidebar filter field
- **THEN** only scripts whose names case-insensitively match the query SHALL be visible in the list

#### Scenario: Clearing search query
- **WHEN** the search query is cleared
- **THEN** all available scripts SHALL be displayed in the list

### Requirement: Unreadable Script Store Is Reported And Preserved

When stored scripts cannot be read, the system SHALL NOT present them as an empty script list and SHALL NOT overwrite them silently. A single unreadable script SHALL NOT hide the readable ones and SHALL be kept unchanged on the next save. If the whole store is unreadable, its raw content SHALL be backed up and saving scripts SHALL be refused until the user explicitly discards the unreadable data.

#### Scenario: One corrupt script among valid ones
- **WHEN** the stored script list contains a script that cannot be read next to two readable scripts
- **THEN** the two readable scripts SHALL be listed in the script sidebar
- **AND** a notice SHALL state that one stored script could not be read
- **AND** after the user saves another script, the stored data SHALL still contain the unreadable entry unchanged

#### Scenario: Whole script store is corrupt
- **WHEN** the stored script data is not a readable script list
- **THEN** the Scripts view SHALL show a persistent notice that the stored scripts could not be read, including the location of a backup copy of the raw content
- **AND** creating, saving, duplicating or deleting a script SHALL be refused with an error message while the store is unreadable
- **AND** the raw stored content SHALL remain unchanged

#### Scenario: User discards the unreadable script store
- **WHEN** the whole script store is unreadable and the user chooses to discard it and confirms the warning
- **THEN** the script list SHALL start empty and saving SHALL be possible again
- **AND** the backup copy SHALL be kept

#### Scenario: Headless run with an unreadable script store
- **WHEN** a headless script run looks up a script by name and the whole script store is unreadable
- **THEN** the run SHALL fail with a message that the script store could not be read, not that the script was not found
- **AND** the process SHALL exit with a non-zero status

### Requirement: Live Match Count During a Script Run
While a script step runs, the run monitor SHALL show how many matching messages have been found so far, per topic and summed for the step, and SHALL keep updating the count as the run progresses. It SHALL show this alongside the existing remaining-message count and time estimate, not instead of them.

#### Scenario: Matches found while a step is running
- **WHEN** a step is running and its topic search has found 42 matching messages so far
- **THEN** that topic's progress row SHALL show the remaining count, the time estimate and a count of 42 matches
- **AND** the step's summary line SHALL show the sum of matches across its topics

#### Scenario: Nothing found yet
- **WHEN** a step is running and no matching message has been found yet
- **THEN** the topic's progress row SHALL show a count of 0 matches

#### Scenario: No progress data available yet
- **WHEN** a step is running but its topic search has not reported progress yet
- **THEN** the monitor SHALL NOT show a made-up remaining count or time estimate for that topic

### Requirement: Direct Access to the Results of an Ended Run
When a script run has ended, whether it completed, failed or was cancelled, the run monitor SHALL offer an action that opens the details of that run, including the messages found by its steps, without the user having to look the run up in the history list.

#### Scenario: Run with a failed step
- **WHEN** a run ends with one step failed and other steps having found messages
- **THEN** the run monitor SHALL stay visible with the step error
- **AND** it SHALL show a "Show Results" action next to "New Run"
- **AND** activating it SHALL open the History tab with that run's details selected

#### Scenario: Cancelled run
- **WHEN** the user stops a running script
- **THEN** after the run has ended the monitor SHALL show the "Show Results" action for that run

#### Scenario: Run is still in progress
- **WHEN** a run is still in progress
- **THEN** the monitor SHALL NOT show the "Show Results" action

#### Scenario: Run ended without a stored run record
- **WHEN** a run ended before its run record could be created
- **THEN** the monitor SHALL NOT show the "Show Results" action
