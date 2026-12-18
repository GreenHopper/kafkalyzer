# Spec Delta

## ADDED Requirements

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

## MODIFIED Requirements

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
