## MODIFIED Requirements

### Requirement: Exact Value Matching

A message SHALL match the filter when its decoded payload contains the field path and either the field's scalar value or at least one direct scalar element of an array at that field path, rendered untruncated the same way as in the field value statistics, equals the filter value exactly (case-sensitive). A JSON `null` SHALL be rendered as `null`.

#### Scenario: String value matches

- **WHEN** the filter is `status` = `FAILED` and a message payload is `{"status":"FAILED"}`
- **THEN** the message SHALL count as a match

#### Scenario: Different case does not match

- **WHEN** the filter is `status` = `FAILED` and a message payload is `{"status":"failed"}`
- **THEN** the message SHALL NOT count as a match

#### Scenario: Number and boolean values

- **WHEN** the filter is `retries` = `3` and a payload is `{"retries":3}`, or the filter is `active` = `true` and a payload is `{"active":true}`
- **THEN** the message SHALL count as a match

#### Scenario: Null value

- **WHEN** the filter is `customerId` = `null` and a payload is `{"customerId":null}`
- **THEN** the message SHALL count as a match and as carrying the field

#### Scenario: Array field contains matching scalar element

- **WHEN** the filter is `milestonesDetails.invalidityCodes` = `MISSING_LOADING_DATE` and a message payload is `{"milestonesDetails":{"invalidityCodes":["MISSING_ADDRESS_GPS_COORDINATE","MISSING_LOADING_DATE"]}}`
- **THEN** the message SHALL count as a match and as carrying the field

#### Scenario: Array field with duplicate matching elements counts once

- **WHEN** the filter is `invalidityCodes` = `CODE_A` and a message payload is `{"invalidityCodes":["CODE_A","CODE_A"]}`
- **THEN** the message SHALL count as 1 match and as 1 message carrying the field

#### Scenario: Array field with different case does not match

- **WHEN** the filter is `invalidityCodes` = `CODE_A` and a message payload is `{"invalidityCodes":["code_a"]}`
- **THEN** the message SHALL count as carrying the field
- **AND** SHALL NOT count as a match

#### Scenario: Empty array or non-scalar array elements do not match

- **WHEN** the filter is `invalidityCodes` = `CODE_A` and a message payload is `{"invalidityCodes":[]}` or `{"invalidityCodes":[{"code":"CODE_A"}]}`
- **THEN** the message SHALL count as carrying the field
- **AND** SHALL NOT count as a match

#### Scenario: Array field containing null element matches null filter

- **WHEN** the filter is `invalidityCodes` = `null` and a message payload is `{"invalidityCodes":[null,"CODE_A"]}`
- **THEN** the message SHALL count as a match and as carrying the field

#### Scenario: Field absent or payload not structured

- **WHEN** a message payload does not contain the field path, is a tombstone, or cannot be decoded as structured data
- **THEN** the message SHALL NOT count as a match and SHALL NOT count as carrying the field

#### Scenario: Avro payload

- **WHEN** the topic uses Schema Registry encoded Avro values and the filter path points to a field inside a decoded record, map, or array of scalars
- **THEN** matching SHALL be evaluated on the decoded value
