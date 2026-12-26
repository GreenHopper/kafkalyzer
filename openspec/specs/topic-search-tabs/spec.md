# topic-search-tabs Specification

## Purpose

Enables users to open, manage, and run multiple independent search and inspection sessions for the same Kafka topic concurrently within the Explorer view.

## Requirements

### Requirement: Opening Multiple Search Tabs for the Same Topic

The Explorer view SHALL allow users to open multiple concurrent, independent tab sessions for the same topic on the same cluster.

#### Scenario: Opening initial topic tab

- **WHEN** the user selects a topic from the sidebar topic list that has no open tabs
- **THEN** the system SHALL open a new search tab for that topic and activate it

#### Scenario: Opening an additional search tab for an already open topic

- **WHEN** the user requests to open a new tab for a topic that is already open (e.g. via an "Open in New Tab" context action on the topic or a "Duplicate / New Tab" action)
- **THEN** the system SHALL create a new distinct tab session for the topic on that cluster without modifying or clearing existing open tabs for that topic
- **AND** the system SHALL switch active focus to the newly created tab session

### Requirement: Duplicating a Tab Copies Its Search and Filter Configuration

Duplicating an open topic tab SHALL create a new independent tab session for the same topic and cluster initialized with a copy of the source tab's fetch search and filter configuration, without copying loaded messages, without sharing mutable filter state with the source tab, and without starting a broker scan automatically.

#### Scenario: Duplicating a tab carries over search term and filter controls

- **WHEN** the user enters a search term, selects a scan mode, sets a result limit, chooses a filter type and search scope, and configures advanced filters (such as a field path, filter expression, partition filter, Fast Trace, or start/end bounds) in an open topic tab
- **AND** triggers the Duplicate Tab action on that tab
- **THEN** the newly opened tab SHALL be activated with all of those search and filter controls pre-populated to the same values as the source tab
- **AND** the new tab SHALL start with an empty message list and an idle stream without issuing any Kafka or Schema Registry request
- **AND** the source tab's search controls, loaded messages, and running scan SHALL remain unchanged

#### Scenario: Editing filters in a duplicated tab does not affect the source tab

- **WHEN** the user duplicates a topic tab that has a search term entered
- **AND** modifies or clears the search term or filter options in the duplicated tab
- **THEN** the source tab SHALL retain its original search term and filter options unchanged

#### Scenario: Duplicating a tab does not copy the loaded-messages quick filter

- **WHEN** the user has entered an in-memory quick filter over loaded messages in an open topic tab and duplicates that tab
- **THEN** the newly opened tab SHALL copy the fetch search and filter configuration
- **AND** its loaded-messages quick filter SHALL start empty

#### Scenario: Opening a new tab from the topic list uses default search settings

- **WHEN** the user opens an additional tab for an already-open topic from the sidebar topic list ("Open in New Tab") rather than using Duplicate Tab on an existing tab
- **THEN** the newly opened tab SHALL initialize with default search and filter settings rather than copying another open tab's filters

### Requirement: Independent Tab State and Search Execution

Each open topic tab session SHALL maintain an independent lifecycle, including its own search filter criteria, start and end conditions, partition filters, result limits, active sub-view mode, loaded-messages quick filter, and streaming message buffer. Every open tab's entered search and filter controls SHALL survive tab switches, sidebar toggles, sub-view switches, and destination navigation until the tab closes or its cluster disconnects.

#### Scenario: Running concurrent searches with different filters

- **WHEN** the user configures and runs a search with specific filters in one tab
- **AND** configures and runs a search with different filters or offset conditions in another tab for the same topic
- **THEN** each tab SHALL execute its search independently and display only its own matching messages
- **AND** streaming progress, pauses, and cancellations in one tab SHALL NOT affect the execution state or message buffer of any other tab

#### Scenario: Clearing search results in a single tab

- **WHEN** the user clears results or resets the search configuration in an active tab
- **THEN** only that specific tab session SHALL be cleared
- **AND** all other tabs for the same topic SHALL retain their results and state

#### Scenario: Switching between multiple topic tabs preserves entered search and filter controls

- **WHEN** the user enters different search terms, scan modes, result limits, and advanced filter options in two or more open topic tabs (whether a scan is running, completed, or not yet started)
- **AND** switches back and forth between those tabs
- **THEN** each tab SHALL display its own previously entered search and filter control values unchanged

#### Scenario: Collapsing or expanding the Explorer sidebar preserves tab search and filter controls

- **WHEN** the user has entered search and filter criteria in one or more open topic tabs
- **AND** collapses or expands the Explorer sidebar
- **THEN** every open tab SHALL retain its entered search and filter controls, loaded-messages quick filter, and active sub-view unchanged

#### Scenario: Navigating to another destination and returning preserves all tabs' search and filter controls

- **WHEN** the user has entered search and filter criteria in multiple open topic tabs
- **AND** switches to another main navigation destination (such as Consumer Lag, Scripts, or Settings) and returns to Explorer
- **THEN** every open tab SHALL display its previously entered fetch search controls, active sub-view mode, and loaded-messages quick filter unchanged alongside its messages and scan status

#### Scenario: Switching between Messages, Analysis, and Configuration preserves quick filter

- **WHEN** the user enters fetch search criteria and a loaded-messages quick filter in a topic tab
- **AND** switches to Topic Analysis or Configuration and switches back to Messages
- **THEN** both the fetch search controls and the loaded-messages quick filter SHALL be restored unchanged

#### Scenario: Switching tabs dismisses an open advanced filter popover without losing its inputs

- **WHEN** the user opens the advanced filter popover in one tab, enters an optional field path, partition, or filter expression, and clicks another tab
- **THEN** the popover SHALL be dismissed so it does not cover the newly selected tab
- **AND** returning to the original tab SHALL retain all values entered inside the popover

### Requirement: Distinct Tab Identification in Tab Bar

The Explorer tab bar SHALL display all open tab sessions and visually distinguish between multiple tabs opened for the same topic on the same cluster.

#### Scenario: Displaying multiple tabs for the same topic

- **WHEN** two or more tabs are open for the same topic and cluster
- **THEN** the tab bar SHALL display each tab with its topic name, cluster name, and a distinct instance identifier (e.g. numbered index)
- **AND** each tab SHALL display its individual live streaming progress, status, and message count

#### Scenario: Switching between open tabs

- **WHEN** the user clicks on a tab in the tab bar
- **THEN** the Explorer view SHALL display that specific tab session's search view and results while preserving the state of all background tabs

#### Scenario: Tab bar progress indicator during active search

- **WHEN** a search stream is actively running in a tab
- **THEN** the tab bar SHALL display a linear progress indicator showing the scan progress ratio and a remaining time estimate alongside the tab title

#### Scenario: Tab bar progress indicator during active analysis

- **WHEN** a topic analysis scan is actively running in a tab
- **THEN** the tab bar SHALL display a linear progress indicator showing the analysis progress ratio and a remaining time estimate alongside the tab title
- **AND** the progress indicator SHALL use the same visual style and layout as the search streaming progress indicator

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

### Requirement: Quick Stream Topic on Double-Click

The Explorer view SHALL allow users to double-click on any topic in the sidebar topic list to open or focus the corresponding topic tab and immediately initiate message streaming with default search settings.

#### Scenario: Double-clicking an unopened topic in the topic list

- **WHEN** the user double-clicks on a topic in the sidebar topic list that does not have an open tab
- **THEN** the system SHALL open a new search tab for that topic and activate it
- **AND** the system SHALL immediately start message streaming for that topic using default search settings (Latest start strategy, Latest end strategy, result limit of 200 messages, FilterType.contains, SearchScope.both, and no filter terms)

#### Scenario: Double-clicking an already open topic in the topic list

- **WHEN** the user double-clicks on a topic in the sidebar topic list that already has an open tab
- **THEN** the system SHALL activate and focus the existing open tab for that topic
- **AND** the system SHALL immediately start message streaming for that topic using default search settings (loading the latest 200 messages)
- **AND** any previously buffered messages in that tab SHALL be cleared as streaming restarts

#### Scenario: Double-clicking while a stream is currently active on that topic

- **WHEN** the user double-clicks on a topic whose tab is already actively streaming messages
- **THEN** the system SHALL stop the ongoing stream and restart message streaming with the default configuration

### Requirement: Tab Session State Persistence and Restoration

The system SHALL persistently store the list of open topic tabs and the active tab index per cluster across application restarts, and automatically restore the open tab workspace when the application connects to that cluster.

#### Scenario: Open tabs automatically restored upon cluster connection

- **WHEN** the user has three open topic tabs in the Explorer and closes the application
- **AND** later restarts the application and connects to the same cluster
- **THEN** the Explorer SHALL automatically reopen the three topic tabs with their respective topic configurations
- **AND** the active tab that was selected at shutdown SHALL be focused

#### Scenario: Active tab index preserved

- **WHEN** the user switches active focus to the second open tab and closes the application
- **THEN** upon restoration, the second tab SHALL be selected as the active tab in the Explorer tab bar

#### Scenario: User disables tab restoration in General Settings

- **WHEN** the user disables "Restore open tabs on startup" in General Settings
- **AND** restarts the application and connects to a cluster
- **THEN** no previous tabs SHALL be automatically reopened
- **AND** the Explorer view SHALL display the default empty onboarding state

#### Scenario: Session contains only the tabs of its own cluster

- **WHEN** the user has tabs "orders" on cluster "A" and "payments" on cluster "B" open while "B" is the active cluster
- **AND** restarts the application and connects to cluster "B"
- **THEN** only the "payments" tab SHALL be restored
- **AND** connecting to cluster "A" SHALL restore only the "orders" tab

#### Scenario: Closing a tab of a non-active cluster updates that cluster's session

- **WHEN** cluster "B" is active and the user closes the last open tab of cluster "A"
- **THEN** the saved session of cluster "A" SHALL contain no tabs
- **AND** the saved session of cluster "B" SHALL be unchanged

#### Scenario: Tabs that cannot be restored are reported

- **WHEN** the saved session of a cluster contains topics "orders" and "legacy-events" and "legacy-events" is no longer in the topic list of that cluster (deleted or not visible to the account)
- **THEN** the "orders" tab SHALL be restored
- **AND** a message SHALL state that one tab could not be restored and SHALL name "legacy-events"
- **AND** after the message, the saved session SHALL contain only the restored tabs

#### Scenario: Disconnect keeps the session

- **WHEN** the user disconnects from a cluster with two open tabs and later connects to it again
- **THEN** the two tabs SHALL be restored

