# Delta for mcp-server

## MODIFIED Requirements

### Requirement: Topic And Consumer Group Tools

`kafka_list_topics` SHALL return topics with partition count and replication factor (optional name filter).
`kafka_list_consumer_groups` SHALL return groups with state sorted by group id (optional name/state filters,
offset, limit). `kafka_get_consumer_lag` SHALL return per-partition lag (optional topic filter, lagging-only
flag). `kafka_calculate_partition` SHALL return the default partitioner's partition. Unknown values SHALL be
returned as unknown, never zero.

#### Scenario: Listing more topics than fit

- **WHEN** `kafka_list_topics` is called on a cluster with more topics than the result limit
- **THEN** the result SHALL hold at most the limit, state the total number and state that it was cut short

#### Scenario: Topic details

- **WHEN** `kafka_list_topics` is called
- **THEN** each topic SHALL also carry its cleanup policy and retention where the broker reports them, and unknown
  otherwise

#### Scenario: Topic not readable

- **WHEN** the service account may not describe a topic
- **THEN** the topic SHALL be reported as not readable, not left out and not reported with empty metadata

#### Scenario: Listing more than 500 consumer groups

- **WHEN** `kafka_list_consumer_groups` is called without an entry limit on a cluster with 800 consumer groups
- **THEN** the result SHALL return all 800 groups in deterministic order by group identifier (subject to the
  complete-result byte budget)
- **AND** it SHALL NOT truncate the list at 500 entries

#### Scenario: Filtering and paging consumer groups

- **WHEN** `kafka_list_consumer_groups` is called with a name filter, a state filter, an offset and an entry limit
- **THEN** the server SHALL apply the name and state filters before sorting and slicing
- **AND** the result SHALL contain at most the requested entry limit starting at the requested offset
- **AND** the result SHALL report the total number of groups matching the filters before slicing
- **AND** when fewer groups are returned than remain after the offset because of the requested entry limit, the
  result SHALL state that the list was cut short

#### Scenario: Consumer group listing fails

- **WHEN** `kafka_list_consumer_groups` is called and the broker is unreachable or rejects group listing
- **THEN** the call SHALL fail with an error stating the reason
- **AND** it SHALL NOT return an empty group list

#### Scenario: Filtering consumer lag by topic and lagging partitions

- **WHEN** `kafka_get_consumer_lag` is called with a topic filter and the lagging-only flag on a group that has
  caught-up partitions, lagging partitions and one partition whose log end offset cannot be read
- **THEN** only partitions matching the topic filter SHALL be considered
- **AND** caught-up partitions with lag zero SHALL be omitted from the returned partition list
- **AND** lagging partitions and unreadable (unknown) partitions matching the topic filter SHALL be retained
- **AND** the result SHALL report the total lag and incompleteness across the topic-filtered partitions

#### Scenario: Lag with partitions that cannot be read

- **WHEN** `kafka_get_consumer_lag` is called and the offsets of one partition cannot be read
- **THEN** that partition's lag SHALL be returned as unknown together with the reason
- **AND** the total SHALL be marked as incomplete

#### Scenario: Group has no committed offset

- **WHEN** a group has no committed offset for a partition
- **THEN** that partition SHALL be reported as "no commit", not as lag zero

#### Scenario: Unknown group or topic

- **WHEN** a tool is called for a group or topic that does not exist
- **THEN** the call SHALL fail with an error naming it, not return an empty result

#### Scenario: Calculating a partition

- **WHEN** `kafka_calculate_partition` is called with a key and a topic that has 12 partitions
- **THEN** the result SHALL be the partition the Kafka default partitioner assigns to that key for 12 partitions

### Requirement: Result And Time Limits

Message-reading tools SHALL enforce defaults of 20 returned messages (10 000 analysed for `kafka_analyze_topic`)
and 15 seconds, raisable up to ceilings of 100 returned, 100 000 analysed and 60 seconds; higher requests SHALL be
reduced and reported. Topic and subject lists SHALL hold at most 500 entries. Consumer group lists SHALL NOT be
capped at 500 entries and remain bounded by the complete-result size cap, with optional filter, offset and entry
limit. No tool SHALL offer continuous tailing.

#### Scenario: Default message limit

- **WHEN** `kafka_consume_messages` is called without a limit on a topic with 1 000 messages
- **THEN** the result SHALL hold 20 messages and state that the message limit was reached

#### Scenario: Requested limit above the ceiling

- **WHEN** a message tool is called with a limit of 5 000
- **THEN** the result SHALL hold at most 100 messages and state that the requested limit was reduced to 100

#### Scenario: Requested consumer group limit above 500 is honored

- **WHEN** `kafka_list_consumer_groups` is called with an entry limit of 1 200 on a cluster with 1 500 groups
- **THEN** the result SHALL NOT reduce the requested limit to 500
- **AND** it SHALL return up to 1 200 entries (subject to the complete-result size cap)

#### Scenario: Time limit reached during a search

- **WHEN** a search has not finished after the time limit
- **THEN** the tool SHALL return the matches found so far and state that the time limit was reached and the scan
  is incomplete
- **AND** the scan SHALL stop reading from the broker

#### Scenario: Idle partition is not mistaken for the end

- **WHEN** a scan receives no data for a while before the time limit although the end of a partition was not
  signalled
- **THEN** the result SHALL NOT state that the scan was complete

#### Scenario: Client cancels a call

- **WHEN** the client cancels a running tool call, including a consumer group list or consumer lag call
- **THEN** the operation SHALL stop reading from the broker and no result SHALL be sent for that call

#### Scenario: Many calls at once

- **WHEN** the client issues more tool calls at once than the server runs in parallel
- **THEN** the excess calls SHALL wait and then run; none SHALL be dropped silently

### Requirement: Payload Size Cap

Message keys, values, header values, analysis sample values and schema texts SHALL be capped (4 KB default, 32 KB
ceiling for message text), marked when cut and carry their original size. A complete tool result SHALL NOT exceed
1 MB, including for `kafka_list_consumer_groups` and `kafka_get_consumer_lag`; excess trailing entries SHALL be
omitted and reported.

#### Scenario: Oversized value

- **WHEN** a message with a 50 KB value is returned with the default cap
- **THEN** the value in the result SHALL be at most 4 KB, marked as cut, with the original size of 50 KB
- **AND** the cut SHALL NOT split a character

#### Scenario: Cap raised by the caller

- **WHEN** a message tool is called with a cap of 1 MB
- **THEN** values SHALL be cut to 32 KB and the result SHALL state that the requested cap was reduced

#### Scenario: Large schema

- **WHEN** `kafka_get_schema` is called for a schema larger than the cap for schema texts
- **THEN** the schema text SHALL be cut and marked as cut with its original size

#### Scenario: Consumer group list exceeds complete-result size cap

- **WHEN** `kafka_list_consumer_groups` matches so many groups that serialising them would exceed 1 MB
- **THEN** trailing group entries SHALL be omitted so the complete response stays within 1 MB
- **AND** the result SHALL state that the result budget was reached together with the total matching group count

#### Scenario: Consumer lag output exceeds complete-result size cap

- **WHEN** `kafka_get_consumer_lag` returns so many partitions that serialising them would exceed 1 MB
- **THEN** trailing partition entries SHALL be omitted so the complete response stays within 1 MB
- **AND** the result SHALL state that the result budget was reached
