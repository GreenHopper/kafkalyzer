# topic-comparison-export-import Specification

## Purpose

Lets a user save the result of a topic content comparison as a portable file and open that file later, or on
another machine, to view the full result without reading the topics again.

## Requirements

### Requirement: Export A Comparison Result To A File

The system SHALL let the user export the shown comparison result to one self-contained file through the standard
save dialog. The file SHALL contain the complete result plus the export timestamp and a format identifier with a
version number. The user SHALL get success or failure feedback.

#### Scenario: Export a finished result

- **WHEN** a comparison result is shown and the user activates export
- **THEN** a save dialog SHALL be presented and, on confirmation, one file with the full result SHALL be written
- **AND** the export SHALL be confirmed to the user

#### Scenario: Content of the file

- **WHEN** a result is exported
- **THEN** the file SHALL contain both sides with topic and cluster name, the depth, the options, the scan start,
  the class counts, the sequence reasons and the partition sequence check when the depth is "Full sequence per
  key", the structure summary, the samples with their differences, the counts of records not compared, the
  limits with their reached state, the unreadable partitions and the complete or incomplete state

#### Scenario: Export an incomplete result

- **WHEN** the shown result is from a cancelled comparison
- **THEN** it SHALL be exported in the same format and SHALL still be marked as incomplete after import

#### Scenario: No result available

- **WHEN** no comparison result is shown
- **THEN** the export action SHALL be unavailable

#### Scenario: File cannot be written

- **WHEN** writing the chosen file fails
- **THEN** the user SHALL see an error with the reason and the shown result SHALL stay unchanged

### Requirement: Import And View A Saved Comparison Result

The system SHALL let the user load a comparison file through the standard open dialog and SHALL show it in the
Compare mode exactly as a live result, without connecting to a cluster. The action SHALL be available before any
comparison was run. Loading a file SHALL not be possible while a comparison is running.

#### Scenario: Import without cluster access

- **WHEN** the user loads a valid comparison file while the clusters named in it are not reachable
- **THEN** verdict, class counts, structure summary, samples with differences and limits SHALL be shown as saved

#### Scenario: Export and re-import

- **WHEN** the user exports a result and loads the file again
- **THEN** every value shown for the loaded result SHALL equal the value shown before the export

#### Scenario: Comparison running

- **WHEN** a comparison is running
- **THEN** the import action SHALL be unavailable

### Requirement: Imported Results Are Marked

A result loaded from a file SHALL be marked as imported and SHALL show the topic and cluster names of both sides
and the scan start and export moment from the file, so that it is not mistaken for the current state of the
topics. Starting a new comparison SHALL replace the imported result.

#### Scenario: Imported result of other topics

- **WHEN** the user loads a file whose sides are not the open topic
- **THEN** the result SHALL be shown with an "imported" marker and the names from the file

### Requirement: Invalid Comparison Files Are Rejected

A file that is not a comparison result, has an unsupported version or is malformed SHALL be rejected with a message
that names which of the three applies. The shown result SHALL stay unchanged. A topic analysis report file SHALL be
rejected as "not a comparison result".

#### Scenario: Analysis report selected

- **WHEN** the user selects a topic analysis report file in the comparison import
- **THEN** the import SHALL be rejected with the message that the file is not a comparison result

#### Scenario: Newer format version

- **WHEN** the file carries a format version the application does not support
- **THEN** the import SHALL be rejected with a message that names the found version

#### Scenario: Truncated file

- **WHEN** the file is not complete, valid content
- **THEN** the import SHALL be rejected as malformed and the previously shown result SHALL remain

### Requirement: Comparison Files Contain Sample Data Only

A comparison file SHALL contain record keys and values only for the bounded samples, with long values shortened as
shown in the result. It SHALL contain no credentials and no connection settings other than the cluster names.

#### Scenario: Inspecting an exported file

- **WHEN** a comparison of two topics with one million keys is exported
- **THEN** the file SHALL contain at most the sample limit of keys per difference class
- **AND** it SHALL contain no bootstrap address, user name, password or certificate path
