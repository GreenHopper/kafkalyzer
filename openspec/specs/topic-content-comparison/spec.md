# topic-content-comparison Specification

## Purpose

Lets a user verify that two topics hold the same content by comparing their records per key by decoded content,
independent of the serialization format — either the latest value per key or the full sequence of records per key
— and shows which keys are missing, which values differ, where the structure differs and where the sequence
differs.

## Requirements

### Requirement: Compare Mode In The Topic Tab

The topic tab SHALL offer a "Compare" mode next to the Messages, Analysis and Config modes. The open topic SHALL be
side A of the comparison. No navigation destination SHALL be added. Before a comparison exists, the mode SHALL
explain in one or two sentences what is compared (the records of two topics, per key and by content) and offer
the actions to choose the other topic and to load a saved result.

#### Scenario: Opening the mode for the first time

- **WHEN** the user selects "Compare" in a topic tab that has no comparison result
- **THEN** the tab SHALL show a short explanation of the comparison, an action to choose the topic to compare with
  and an action to load a saved result
- **AND** no record SHALL be read yet

#### Scenario: Mode state survives switching modes

- **WHEN** a comparison is running or finished and the user switches to Messages and back to Compare
- **THEN** the running progress or the finished result SHALL still be shown

### Requirement: Choosing The Other Topic

The user SHALL choose side B as a topic of the same cluster or of another saved cluster profile, using the same
picker as the topic configuration comparison. Both sides SHALL be labelled everywhere with side letter, topic name
and cluster name. Choosing the same topic on the same cluster as side A SHALL be rejected with an explanation.

#### Scenario: Topic on the same cluster

- **WHEN** the user opens the picker from topic `orders-old` and selects `orders-new` on the same cluster
- **THEN** the comparison setup SHALL show A = `orders-old` and B = `orders-new` with the cluster name on both

#### Scenario: Topic on another profile

- **WHEN** the user selects topic `orders` on another saved profile
- **THEN** side B SHALL be read with that profile's own connection and security settings
- **AND** the active cluster of the application SHALL not change

#### Scenario: Same topic selected

- **WHEN** the user selects the open topic on the same cluster as side B
- **THEN** the comparison SHALL not start and the picker SHALL state that a topic cannot be compared with itself

#### Scenario: Other topic does not exist or is not readable

- **WHEN** the selected side B topic does not exist or the profile is not allowed to read it
- **THEN** the comparison SHALL end with an error that names side B and the reason
- **AND** no counts SHALL be shown as a result

### Requirement: Latest Record Per Key

In the depth "Latest value per key" the comparison SHALL consider, for each side, only the latest record of every
key among the records that existed when the scan started. Within a partition the latest record is the one with the highest offset; when a key occurs
in several partitions, the record with the newest record timestamp wins. A key whose latest record is a tombstone
SHALL be treated as not present on that side in this depth.

#### Scenario: Older values are not compared

- **WHEN** key `k1` has the values `{"v":1}` then `{"v":2}` in A and only `{"v":2}` in B
- **THEN** `k1` SHALL be classified as equal

#### Scenario: Tombstone equals absence

- **WHEN** the latest record of key `k2` in A is a tombstone and B has no record for `k2`
- **THEN** `k2` SHALL not be reported as a difference

#### Scenario: Records produced during the scan

- **WHEN** new records arrive in either topic after the scan started
- **THEN** they SHALL not be part of the comparison, in either depth
- **AND** the result SHALL state the moment the scan started

### Requirement: Comparison Depth

The setup SHALL offer two depths, visible without opening the options: "Latest value per key" and "Full sequence
per key", each with one sentence naming the kind of topic it fits. "Full sequence per key" SHALL be preselected
only when the cleanup policy of both topics is known and neither is compacted; otherwise "Latest value per key".
The user SHALL be able to change the selection. The result SHALL state the depth that was compared.

#### Scenario: Two non-compacted topics

- **WHEN** both topics have the cleanup policy `delete`
- **THEN** "Full sequence per key" SHALL be preselected

#### Scenario: A compacted topic

- **WHEN** at least one topic is compacted
- **THEN** "Latest value per key" SHALL be preselected

#### Scenario: Cleanup policy not readable

- **WHEN** the cleanup policy of a topic cannot be read
- **THEN** "Latest value per key" SHALL be preselected and the policy SHALL be shown as unknown, not as `delete`

#### Scenario: Depth named in the result

- **WHEN** a result is shown
- **THEN** the verdict SHALL name the depth, so that "identical" cannot be read as more than what was compared

### Requirement: Per-Key Sequence Comparison

In the depth "Full sequence per key" the comparison SHALL compare, for every key, all records of the key in offset
order on both sides: their number and the content of each record in order. A key present on both sides whose
latest values are equal but whose sequences differ SHALL be classified as "sequence differs". Tombstones SHALL
count as records of the sequence, and a key SHALL count as present when it has at least one record. Ignored paths
and the null option SHALL apply to every record.

#### Scenario: Same sequence

- **WHEN** key `k1` has the values `v1`, `v2`, `v3` in this order on both sides
- **THEN** `k1` SHALL be classified as equal

#### Scenario: Intermediate record missing

- **WHEN** key `k1` has `v1`, `v2`, `v3` in A and `v1`, `v3` in B
- **THEN** `k1` SHALL be classified as "sequence differs"

#### Scenario: Delete and re-create in a change data capture topic

- **WHEN** key `k1` has `v1`, tombstone, `v2` in A and `v1`, `v2` in B
- **THEN** `k1` SHALL be classified as "sequence differs"

#### Scenario: Latest record is a tombstone on both sides

- **WHEN** key `k1` has `v1`, tombstone on both sides
- **THEN** `k1` SHALL be classified as equal and SHALL count as a present key

#### Scenario: Latest value differs

- **WHEN** the latest values of a key differ
- **THEN** the key SHALL be classified as "structure differs" or "value differs", not as "sequence differs"

### Requirement: Sequence Difference Reason

For every "sequence differs" key the comparison SHALL determine one reason — "record count differs", "same
records, different order" or "an earlier record differs" — and the result SHALL show the number of keys per
reason.

#### Scenario: Duplicate record from a retry

- **WHEN** key `k1` has `v1`, `v2` in A and `v1`, `v1`, `v2` in B
- **THEN** the reason SHALL be "record count differs"

#### Scenario: Reordered records

- **WHEN** key `k1` has `v1`, `v2`, `v3` in A and `v2`, `v1`, `v3` in B
- **THEN** the reason SHALL be "same records, different order"

#### Scenario: Earlier content differs

- **WHEN** key `k1` has `v1`, `v2`, `v3` in A and `v1`, `vX`, `v3` in B
- **THEN** the reason SHALL be "an earlier record differs"

### Requirement: Keys Spread Over Several Partitions

Kafka defines no order across partitions. In the depth "Full sequence per key", a key whose records lie in more
than one partition on a side SHALL be compared by number and content of its records without their order, and the
result SHALL show the number of such keys per side, labelled "order not verifiable".

#### Scenario: Partition count was changed during the topic's life

- **WHEN** key `k1` has records in partitions 0 and 2 of side A with the same records as side B
- **THEN** `k1` SHALL be classified as equal and SHALL be counted under "order not verifiable" for side A

### Requirement: Partition Sequence Check

In the depth "Full sequence per key", when both topics have the same number of partitions, the result SHALL state
per partition whether the complete sequence of records (key and value in offset order, records without key
included) is the same on both sides, with the record count per side. With different partition counts the result
SHALL state that this check is not possible and show both counts; that SHALL not count as a difference.

#### Scenario: Single-partition change data capture topics

- **WHEN** both topics have one partition and hold the same records in the same order
- **THEN** partition 0 SHALL be shown as "same sequence" with the record count

#### Scenario: Keys interleaved differently

- **WHEN** every key has the same sequence on both sides but partition 1 holds the keys in a different interleaving
- **THEN** partition 1 SHALL be shown as "sequence differs"
- **AND** the verdict SHALL state that the sequence per key is the same and the order of records within
  partitions differs

#### Scenario: Different partition counts

- **WHEN** side A has 6 partitions and side B has 12
- **THEN** the result SHALL state that the partition check is not possible, with both partition counts

#### Scenario: Partition not readable

- **WHEN** a partition could not be read on one side
- **THEN** its check SHALL be shown as unknown, not as "differs"

### Requirement: Records Without Key In Sequence Depth

In the depth "Full sequence per key", records without a key SHALL be compared across the two topics by number and
by content regardless of order and partition. The result SHALL show the count per side and whether both sides hold
the same records. A mismatch SHALL count as a difference in the verdict.

#### Scenario: Same records without key

- **WHEN** both sides hold the same 500 records without key, distributed differently over partitions
- **THEN** the result SHALL state that the records without key are the same on both sides

#### Scenario: A record without key is missing

- **WHEN** side A holds 500 records without key and side B holds 499
- **THEN** the result SHALL show both counts and the verdict SHALL not be "identical"

### Requirement: Sequence Comparison Caveats Are Shown

When "Full sequence per key" is chosen and a topic is compacted or its cleanup policy is unknown, the setup and
the result SHALL warn that compaction removes older records — unless a start moment is set that lies within the
minimum compaction lag of that topic, where records are not yet compacted. The result SHALL show per side the
timestamp of the oldest record read and, when they differ, SHALL suggest a common start moment.

#### Scenario: Sequence depth on a compacted topic without start moment

- **WHEN** the user selects "Full sequence per key", side A is compacted and no start moment is set
- **THEN** a warning SHALL be shown before the start and with the result, and it SHALL offer to set a start moment

#### Scenario: Window inside the compaction lag

- **WHEN** both topics are compacted with a minimum compaction lag of 48 hours and the start moment is 24 hours
  before the scan start
- **THEN** no compaction warning SHALL be shown and the result SHALL state that the window lies within the range
  that is not yet compacted

#### Scenario: Window reaches beyond the compaction lag

- **WHEN** side B has a minimum compaction lag of 6 hours and the start moment is 24 hours before the scan start
- **THEN** the warning SHALL name side B and its compaction lag

#### Scenario: Compaction lag not readable or zero

- **WHEN** the minimum compaction lag of a compacted topic cannot be read or is 0
- **THEN** the warning SHALL be shown, and an unreadable lag SHALL be shown as unknown, not as 0

#### Scenario: Different retention

- **WHEN** the oldest record read is from 1 March in A and from 10 March in B
- **THEN** the result SHALL show both moments and suggest comparing from a common start moment

### Requirement: Sequence Difference Samples

A sample of the class "sequence differs" SHALL show the key, the reason, the record count per side and the
location of the latest record per side. It SHALL offer an action that switches the tab to Messages and lists all
records of that key in side A.

#### Scenario: Inspecting a sequence difference

- **WHEN** the user activates "show records of this key" on a sample
- **THEN** the tab SHALL switch to Messages with an exact key filter for that key

#### Scenario: Result loaded from a file for another topic

- **WHEN** the shown result was loaded from a file whose side A is not the open topic and cluster
- **THEN** the action SHALL be unavailable

### Requirement: Key Classification

Every key present on at least one side SHALL be assigned to exactly one class: "equal", "only in A", "only in B",
"structure differs", "value differs" or, in the depth "Full sequence per key", "sequence differs". A key present on both sides whose values differ in structure SHALL be
classified as "structure differs", not as "value differs". The result SHALL show the number of keys per class.

#### Scenario: Key missing in the new topic

- **WHEN** key `k3` has a latest value in A and no record in B
- **THEN** `k3` SHALL be counted under "only in A"

#### Scenario: Same structure, different value

- **WHEN** key `k4` has `{"status":"OPEN"}` in A and `{"status":"CLOSED"}` in B
- **THEN** `k4` SHALL be counted under "value differs"

#### Scenario: Structure and value both differ

- **WHEN** key `k5` has `{"a":1,"b":2}` in A and `{"a":9}` in B
- **THEN** `k5` SHALL be counted under "structure differs" only

#### Scenario: Class counts add up

- **WHEN** a comparison completes without reaching a limit
- **THEN** the sum of the class counts SHALL equal the number of distinct keys present on at least one side

### Requirement: Content-Based Value Comparison Across Formats

Values SHALL be compared by decoded content, not by bytes. Values encoded with a registry or offline schema (Avro,
JSON Schema, Protobuf) and plain JSON text SHALL be decoded to the JSON form that the message views display, and
that form SHALL be compared. The order of object fields, whitespace and the notation of equal numbers SHALL not
count as a difference. The order of array elements SHALL count.

#### Scenario: JSON-string topic against Avro topic with equal content

- **WHEN** key `k6` has the JSON text `{"id":7,"name":"x"}` in A and an Avro record with `id` = 7 and `name` = `x`
  in B
- **THEN** `k6` SHALL be classified as equal

#### Scenario: Field order and number notation

- **WHEN** A holds `{"a":1,"b":2.0}` and B holds `{"b":2,"a":1}` for the same key
- **THEN** the key SHALL be classified as equal

#### Scenario: Array order differs

- **WHEN** A holds `{"tags":["x","y"]}` and B holds `{"tags":["y","x"]}` for the same key
- **THEN** the key SHALL be classified as "value differs"

#### Scenario: Values that are not JSON documents

- **WHEN** the latest values of a key are plain text or binary on both sides
- **THEN** they SHALL be compared byte by byte

### Requirement: Key Matching Across Formats

Record keys SHALL be matched by decoded content. A schema-encoded key SHALL be decoded first; a key that is a JSON
object or array SHALL match regardless of field order and whitespace; every other key SHALL match by its decoded
text or, when it is not text, by its bytes.

#### Scenario: Avro key against string key

- **WHEN** A uses the plain string key `4711` and B uses an Avro string key with the value `4711`
- **THEN** both records SHALL be treated as the same key

#### Scenario: JSON object key with different field order

- **WHEN** A uses the key `{"tenant":"t1","id":5}` and B uses the key `{"id":5,"tenant":"t1"}`
- **THEN** both records SHALL be treated as the same key

### Requirement: Structure Difference Definition

The structure of a value SHALL be the set of its field paths, including nested fields and fields of array elements,
each with its JSON type (object, array, text, number, boolean). `null` SHALL carry no type. Two values differ in
structure when a field path exists on one side only or a field has different types on both sides. A value that is a
JSON document on one side and not on the other SHALL count as a structure difference.

#### Scenario: Field removed

- **WHEN** A holds `{"id":1,"legacy":"x"}` and B holds `{"id":1}` for the same key
- **THEN** the key SHALL be classified as "structure differs"

#### Scenario: Type changed

- **WHEN** A holds `{"amount":"12.50"}` and B holds `{"amount":12.5}` for the same key
- **THEN** the key SHALL be classified as "structure differs"

#### Scenario: Null against a value

- **WHEN** A holds `{"note":null}` and B holds `{"note":"hello"}` for the same key
- **THEN** the key SHALL be classified as "value differs"

### Requirement: Structure Summary

The result SHALL contain a field-level structure summary over the latest values of both sides: every field path
that exists on one side only and every field path whose type differs, each with the number of keys whose latest
value contains it per side. Field paths SHALL use the application's field path notation.

#### Scenario: New producer drops a field

- **WHEN** all latest values in A contain `meta.source` and no latest value in B contains it
- **THEN** the summary SHALL list `meta.source` as "only in A" with the number of keys in A that contain it

#### Scenario: No structural difference

- **WHEN** both sides use the same field paths with the same types
- **THEN** the summary SHALL state that the structure is the same on both sides

### Requirement: Ignored Field Paths

The user SHALL be able to enter field paths to ignore before starting. An ignored path and everything below it
SHALL take no part in the value comparison, the structure comparison and the structure summary. Paths SHALL use
the application's field path notation; an invalid path SHALL be reported before the scan starts. The ignored paths
SHALL be shown with the result.

#### Scenario: Producer timestamp ignored

- **WHEN** the user ignores `producedAt` and a key differs only in `producedAt`
- **THEN** the key SHALL be classified as equal

#### Scenario: Field inside every array element

- **WHEN** the user ignores `items[].ts`
- **THEN** the field `ts` of every element of `items` SHALL be ignored

#### Scenario: Invalid path

- **WHEN** the user enters a path that the field path notation cannot parse
- **THEN** the start action SHALL be unavailable and the field SHALL show which entry is invalid

### Requirement: Missing Field And Null Equivalence Option

The setup SHALL offer the option "Treat a missing field and null as equal", off by default, with one sentence that
explains when it helps (a schema-based topic writes optional fields as `null`, a JSON producer omits them). When
it is on, a field that is `null` on one side and absent on the other SHALL not count as a difference. The chosen
setting SHALL be shown with the result.

#### Scenario: Option off

- **WHEN** the option is off and A holds `{"id":1}` and B holds `{"id":1,"note":null}` for the same key
- **THEN** the key SHALL be classified as "structure differs"

#### Scenario: Option on

- **WHEN** the option is on and A holds `{"id":1}` and B holds `{"id":1,"note":null}` for the same key
- **THEN** the key SHALL be classified as equal

### Requirement: Optional Time Window

By default the comparison SHALL read both topics completely. The user SHALL be able to restrict both sides to
records with a timestamp from a start moment and/or before an end moment. A restricted comparison SHALL be
labelled as restricted in the result, with the window, and SHALL state that keys last written outside the window
appear as missing. The setup SHALL offer the presets "last hour", "last 24 hours" and "last 7 days" for the start
moment.

#### Scenario: Sequence over the last 24 hours

- **WHEN** the user selects "Full sequence per key" and the preset "last 24 hours"
- **THEN** only records of the last 24 hours before the scan start SHALL be read on both sides
- **AND** the sequence of every key SHALL be compared over exactly these records

#### Scenario: Records at the edge of the window

- **WHEN** a window is set and the two producers wrote the same record at slightly different moments around the
  start or end of the window
- **THEN** the key can appear as a difference, and the result SHALL state that differences of keys written close
  to the window edges need not be real

#### Scenario: Default is the whole topic

- **WHEN** the user starts a comparison without changing the options
- **THEN** both topics SHALL be read from their earliest to their latest record at scan start

#### Scenario: Window applied to both sides

- **WHEN** the user sets a start moment
- **THEN** only records at or after that moment SHALL be read on both sides
- **AND** the result SHALL show the window and the note about keys written outside it

### Requirement: Records That Cannot Be Compared Are Reported

Records without a key SHALL not be compared per key and SHALL be counted per side. Values that carry a schema identifier
but could not be decoded SHALL be counted per side, compared byte by byte, and the result SHALL warn that such
values compare as different across formats. Neither case SHALL be hidden or shown as zero when it is unknown.

#### Scenario: Records without key

- **WHEN** side A contains 12 records without a key and the depth is "Latest value per key"
- **THEN** the result SHALL show "12 records without key, not compared" for side A

#### Scenario: Schema Registry not reachable

- **WHEN** side B holds schema-encoded values and its schema cannot be loaded
- **THEN** the result SHALL show the number of undecoded values for side B and a warning that they were compared
  as raw bytes
- **AND** the verdict SHALL not state that the topics are identical on the basis of undecoded values

### Requirement: Verdict And Overview

A finished result SHALL start with a verdict: "identical" when every key is equal, otherwise the number of
differing keys. The verdict SHALL be conveyed by text and icon, not by colour alone. "Identical" SHALL be stated
only for a complete, unrestricted comparison in which no limit was reached and no partition was unreadable;
otherwise the verdict SHALL say "no differences found" together with the reason why the result is not complete.

#### Scenario: Identical topics

- **WHEN** a complete comparison finds only equal keys, no undecoded record and, in the depth "Latest value per
  key", no record without key
- **THEN** the verdict SHALL state that both topics hold the same latest value for all keys, with the key count

#### Scenario: Differences found

- **WHEN** 3 keys are only in A and 5 keys differ in value
- **THEN** the verdict SHALL state 8 differing keys and the overview SHALL show the count of every class

#### Scenario: Cancelled comparison without differences

- **WHEN** the user cancels a comparison in which no difference was found so far
- **THEN** the verdict SHALL say that the comparison is incomplete and not state a result

#### Scenario: Aborted comparison with differences so far

- **WHEN** a comparison ended early by cancellation or failure and keys differ in the part that was read
- **THEN** the verdict SHALL say that the comparison is incomplete and SHALL not present the counts as a result

### Requirement: Sample Keys Per Difference Class

For each difference class the result SHALL list up to 100 sample keys with the key text and, per side, partition,
offset and timestamp of the latest record. For "structure differs" and "value differs" a sample SHALL show the
field-level differences of both values (path, kind, both values, long values shortened); for "only in A" and "only
in B" it SHALL show a shortened preview of the value. The list SHALL state the total of the class when it exceeds
the samples.

#### Scenario: Value difference sample

- **WHEN** the user opens a sample of class "value differs"
- **THEN** the field paths that differ SHALL be shown with the value of A and the value of B

#### Scenario: More keys than samples

- **WHEN** 25,000 keys are only in A
- **THEN** the list SHALL show 100 samples and state "100 of 25,000"

#### Scenario: Sample record no longer available

- **WHEN** the record of a sample was removed by compaction or retention before it could be loaded
- **THEN** the sample SHALL show its key location and state that the record is no longer available
- **AND** the class counts SHALL stay unchanged

#### Scenario: No differences in a class

- **WHEN** a class has no keys
- **THEN** its list SHALL state that there are none instead of showing an empty area

### Requirement: Most Frequent Differing Fields

The result SHALL list the field paths that differ most often across the loaded samples of "structure differs" and
"value differs", with the number of samples per path, labelled as derived from the samples and not from all keys.
The user SHALL be able to add a listed path to the ignored paths for the next run.

#### Scenario: One systematic difference

- **WHEN** 90 of 100 loaded samples differ in `price.currency`
- **THEN** `price.currency` SHALL be listed first with 90 of 100 samples

#### Scenario: Ignore a listed field

- **WHEN** the user chooses "ignore" on a listed path
- **THEN** the path SHALL be added to the ignored paths of the setup and the result SHALL stay unchanged until the
  comparison is started again

### Requirement: Open A Sample Record In The Explorer

A sample record of side A SHALL offer an action that switches the tab to Messages and shows the record at its
partition and offset. For a record of side B the result SHALL show topic, partition and offset and offer to copy
them.

#### Scenario: Open record of side A

- **WHEN** the user activates "open message" on the side A record of a sample
- **THEN** the tab SHALL switch to Messages and load the record at that partition and offset

#### Scenario: Result loaded from a file for another topic

- **WHEN** the shown result was loaded from a file whose side A is not the open topic and cluster
- **THEN** the "open message" action SHALL be unavailable and the location SHALL remain copyable

### Requirement: Comparison Progress And Cancellation

While a comparison runs, the tab SHALL show per side the records read, an estimated share of the planned range
labelled as an estimate, and the current phase (reading, loading samples), updated at most a few times per second.
The user SHALL be able to cancel at any time. A cancelled comparison SHALL keep the result so far, marked as
incomplete. Completion of a partition SHALL be determined by the broker's end-of-partition signal, never by offset
arithmetic or idle time.

#### Scenario: Progress during the scan

- **WHEN** a comparison is running
- **THEN** records read and estimated progress SHALL be visible for A and for B, and a stop action SHALL be offered

#### Scenario: Cancel

- **WHEN** the user stops a running comparison
- **THEN** reading SHALL end promptly and the result so far SHALL be shown, marked as incomplete

#### Scenario: Compacted topic with offset gaps

- **WHEN** a compacted topic delivers fewer records than its offset span
- **THEN** the comparison SHALL complete when the end of every partition was reached, and progress SHALL not stall
  below completion

#### Scenario: Slow connection

- **WHEN** the connection is slow, so that a partition delivers no record for longer than 30 seconds, but the broker
  still answers
- **THEN** the comparison SHALL keep reading and SHALL not end with an error

#### Scenario: Connection lost during the scan

- **WHEN** a side becomes unreachable while reading
- **THEN** the comparison SHALL end with an error that names the side, and the result so far SHALL be marked as
  incomplete and SHALL not be presented as a finished comparison

### Requirement: Confirmation Before Large Comparisons

Before a comparison whose estimated size for both topics together exceeds the threshold configured for large
analysis scans, or whose size cannot be estimated, the system SHALL show the estimated number of offsets per side,
labelled as an estimate derived from offset spans, and SHALL start only after the user confirms.

#### Scenario: Large comparison

- **WHEN** both topics together are estimated above the threshold
- **THEN** a confirmation SHALL show the estimate per side and no record SHALL be read before the user confirms

#### Scenario: Estimate unavailable

- **WHEN** the size of a side cannot be estimated
- **THEN** the confirmation SHALL show that side's size as unknown, not as 0

### Requirement: Disclosed Comparison Limits

The comparison SHALL bound its memory: it SHALL track at most 2,000,000 distinct keys, a bounded number of
distinct value structures and the sample limit per class. The result SHALL list each limit with its value and
whether it was reached. When the key limit was reached, keys beyond it SHALL not be classified, the number of
untracked records SHALL be shown per side, and all class counts SHALL be labelled as lower bounds.

#### Scenario: Key limit reached

- **WHEN** the topics together contain more distinct keys than the limit
- **THEN** the result SHALL state that the key limit was reached, show the class counts as "at least", and show
  how many records per side were not tracked

#### Scenario: No limit reached

- **WHEN** a comparison completes within all limits
- **THEN** the limits section SHALL show each limit as not reached

### Requirement: Unreadable Partitions Are Not Differences

A partition that cannot be read on either side SHALL be reported with side, partition and reason. Keys SHALL never
be reported as missing or equal on the basis of a partition that was not read: when any partition was unreadable,
the result SHALL be marked as incomplete and the "only in A" and "only in B" counts SHALL be labelled as
unreliable.

#### Scenario: One partition not readable

- **WHEN** partition 3 of side B cannot be read
- **THEN** the result SHALL name side B, partition 3 and the reason, and SHALL be marked as incomplete

#### Scenario: No partition readable

- **WHEN** no partition of a side can be read
- **THEN** the comparison SHALL end with an error for that side and show no class counts

### Requirement: Topic Comparison Stays Read-Only

The comparison SHALL only read: it SHALL use describe calls, offset queries and manually assigned consumers
without offset commits or consumer group membership, and read-only Schema Registry requests. It SHALL never
produce, commit or reset offsets, or change topics, configurations, groups or schemas, on either side.

#### Scenario: Comparing two topics

- **WHEN** a comparison runs against two topics
- **THEN** no consumer group membership SHALL be created and no offset SHALL be committed on either cluster
- **AND** the read-only gate of the project SHALL pass without a new exception

### Requirement: Warning For Topics At Different Points In Time

The system SHALL warn when the newest record of one topic is more than 24 hours older than that of the other, or
when only one topic has records in the compared range. The warning SHALL name both moments and say that the
differences do not tell whether the producers work the same. It SHALL be shown in the setup before the start and
above the verdict of the result, and SHALL not prevent the comparison. Records after a chosen end moment SHALL not
count.

#### Scenario: One topic is no longer written

- **WHEN** the newest record of A is from today and the newest record of B is from July
- **THEN** the setup SHALL show the warning with both moments, and the start action SHALL stay available

#### Scenario: No records in the chosen range

- **WHEN** the comparison covers the last 24 hours and B has no record in that range
- **THEN** the result SHALL state above the verdict that B has no records in the compared range and that every key
  of A therefore appears as missing

#### Scenario: End moment before the gap

- **WHEN** the user sets the end moment to the newest record of the older topic
- **THEN** the warning SHALL not be shown

#### Scenario: Newest record unknown

- **WHEN** the newest record of a topic cannot be determined for every partition
- **THEN** no warning based on that moment SHALL be shown in the setup

### Requirement: Comparison Text Is Localized And Accessible

All text of the Compare mode SHALL be available in English and German. Icon-only controls SHALL have a tooltip and
a semantic label. Difference classes SHALL be distinguishable by label and icon, with colours taken from the theme.

#### Scenario: German locale

- **WHEN** the application language is German
- **THEN** the setup, progress, verdict, class names, limits and error messages of the Compare mode SHALL be shown
  in German
