# Spec Delta

## ADDED Requirements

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
