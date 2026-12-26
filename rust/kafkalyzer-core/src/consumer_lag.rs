use crate::consumer_group_protocol::TopicPartition;
use crate::kafka_types::{
    ConsumerGroupLag, ConsumerGroupMember, PartitionLagStatus, TopicPartitionLag,
};
use std::collections::{BTreeSet, HashMap, HashSet};

/// Maximum number of topic-partitions requested in a single batched
/// `ListOffsets` call to keep broker request frames bounded.
pub const LIST_OFFSETS_CHUNK_SIZE: usize = 500;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ConsumerGroupQuery {
    pub name_filter: Option<String>,
    pub state_filter: Option<String>,
    pub offset: usize,
    pub limit: Option<usize>,
}

#[derive(Debug, Clone)]
pub struct PagedConsumerGroups {
    pub groups: Vec<ConsumerGroupLag>,
    /// Number of groups matching filters before `offset` / `limit` slicing.
    pub total_matching: usize,
    /// True when more matching groups remained after the returned slice because
    /// of an explicit `limit`.
    pub truncated_by_limit: bool,
}

/// Filters consumer groups by case-insensitive substring `name_filter` and
/// case-insensitive exact `state_filter`, sorts deterministically by `group_id`
/// ascending, and slices by `offset` and optional `limit`.
pub fn filter_and_page_groups(
    groups: Vec<ConsumerGroupLag>,
    query: &ConsumerGroupQuery,
) -> PagedConsumerGroups {
    let name_needle = query
        .name_filter
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_ascii_lowercase);
    let state_needle = query
        .state_filter
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_ascii_lowercase);

    let mut matched: Vec<ConsumerGroupLag> = groups
        .into_iter()
        .filter(|g| {
            if let Some(ref needle) = name_needle {
                if !g.group_id.to_ascii_lowercase().contains(needle) {
                    return false;
                }
            }
            if let Some(ref state) = state_needle {
                if g.state.to_ascii_lowercase() != *state {
                    return false;
                }
            }
            true
        })
        .collect();

    matched.sort_by(|a, b| a.group_id.cmp(&b.group_id));
    let total_matching = matched.len();

    let after_offset: Vec<ConsumerGroupLag> = matched.into_iter().skip(query.offset).collect();
    let remaining_after_offset = after_offset.len();
    let (groups, truncated_by_limit) = match query.limit {
        Some(limit) if remaining_after_offset > limit => {
            (after_offset.into_iter().take(limit).collect(), true)
        }
        _ => (after_offset, false),
    };

    PagedConsumerGroups {
        groups,
        total_matching,
        truncated_by_limit,
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PartitionLagFilter {
    pub topic_filter: Option<String>,
    pub only_lagging: bool,
}

#[derive(Debug, Clone)]
pub struct FilteredPartitionLags {
    pub partitions: Vec<TopicPartitionLag>,
    /// Count of partitions matching `topic_filter` before `only_lagging`.
    pub total_matching_partitions: usize,
    /// Sum of lag across `Known` partitions matching `topic_filter`.
    pub total_lag: i64,
    /// True if any partition matching `topic_filter` is `NoCommit` or `Unknown`.
    pub total_incomplete: bool,
}

/// Filters partition lag entries by optional case-insensitive substring
/// `topic_filter` and `only_lagging` flag.
///
/// Summary fields (`total_matching_partitions`, `total_lag`, `total_incomplete`)
/// are always computed over the topic-filtered scope before `only_lagging`
/// removes caught-up rows. When `only_lagging` is true, `Known` partitions with
/// `lag > 0` and all `Unknown` partitions are retained so unreadable/error
/// partitions are never silently hidden.
pub fn filter_partition_lags(
    partitions: Vec<TopicPartitionLag>,
    filter: &PartitionLagFilter,
) -> FilteredPartitionLags {
    let topic_needle = filter
        .topic_filter
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_ascii_lowercase);

    let topic_matched: Vec<TopicPartitionLag> = partitions
        .into_iter()
        .filter(|p| match topic_needle {
            Some(ref needle) => p.topic.to_ascii_lowercase().contains(needle),
            None => true,
        })
        .collect();

    let total_matching_partitions = topic_matched.len();
    let mut total_lag: i64 = 0;
    let mut total_incomplete = false;
    for p in &topic_matched {
        match p.status {
            PartitionLagStatus::Known => total_lag += p.lag,
            PartitionLagStatus::NoCommit | PartitionLagStatus::Unknown => {
                total_incomplete = true;
            }
        }
    }

    let kept = if filter.only_lagging {
        topic_matched
            .into_iter()
            .filter(|p| match p.status {
                PartitionLagStatus::Known => p.lag > 0,
                PartitionLagStatus::Unknown => true,
                PartitionLagStatus::NoCommit => false,
            })
            .collect()
    } else {
        topic_matched
    };

    FilteredPartitionLags {
        partitions: kept,
        total_matching_partitions,
        total_lag,
        total_incomplete,
    }
}

/// Deduplicates, deterministically orders, and chunks `(topic, partition)` pairs
/// for batched `ListOffsets` requests.
pub fn chunk_watermark_targets<I>(targets: I, chunk_size: usize) -> Vec<Vec<(String, i32)>>
where
    I: IntoIterator<Item = (String, i32)>,
{
    let unique: BTreeSet<(String, i32)> = targets.into_iter().collect();
    if unique.is_empty() {
        return Vec::new();
    }
    let size = chunk_size.max(1);
    let ordered: Vec<(String, i32)> = unique.into_iter().collect();
    ordered.chunks(size).map(|c| c.to_vec()).collect()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GroupLagTotal {
    Known(i64),
    NoCommittedOffsets,
    Unknown(String),
}

pub fn calculate_lag(high_offset: i64, current_offset: i64) -> i64 {
    if high_offset >= current_offset {
        high_offset - current_offset
    } else {
        0
    }
}

/// Classifies a single topic-partition's lag from its optional committed offset
/// and log-end watermark result. Non-`Known` rows use `current_offset = -1`
/// and `lag = 0` placeholders so additive bridge DTOs stay non-nullable.
pub fn classify_partition(
    topic: &str,
    partition: i32,
    committed: Option<i64>,
    log_end: Result<i64, String>,
) -> TopicPartitionLag {
    match committed {
        None => TopicPartitionLag {
            topic: topic.to_string(),
            partition,
            log_end_offset: log_end.as_ref().copied().unwrap_or(-1),
            current_offset: -1,
            lag: 0,
            status: PartitionLagStatus::NoCommit,
            error: log_end.err(),
        },
        Some(current_offset) => match log_end {
            Ok(high_offset) => TopicPartitionLag {
                topic: topic.to_string(),
                partition,
                log_end_offset: high_offset,
                current_offset,
                lag: calculate_lag(high_offset, current_offset),
                status: PartitionLagStatus::Known,
                error: None,
            },
            Err(reason) => TopicPartitionLag {
                topic: topic.to_string(),
                partition,
                log_end_offset: -1,
                current_offset: -1,
                lag: 0,
                status: PartitionLagStatus::Unknown,
                error: Some(reason),
            },
        },
    }
}

/// Aggregates partition lags into a group-level total. Any group error or
/// `Unknown` partition yields `GroupLagTotal::Unknown`; `NoCommit` partitions
/// are excluded from the sum.
pub fn group_total(partition_lags: &[TopicPartitionLag], lag_error: Option<&str>) -> GroupLagTotal {
    if let Some(reason) = lag_error {
        return GroupLagTotal::Unknown(reason.to_string());
    }

    if let Some(unknown) = partition_lags
        .iter()
        .find(|p| p.status == PartitionLagStatus::Unknown)
    {
        return GroupLagTotal::Unknown(
            unknown
                .error
                .clone()
                .unwrap_or_else(|| "Unknown partition lag".to_string()),
        );
    }

    let mut sum: i64 = 0;
    let mut known_count: usize = 0;
    for p in partition_lags {
        if p.status == PartitionLagStatus::Known {
            sum += p.lag;
            known_count += 1;
        }
    }

    if known_count == 0 {
        GroupLagTotal::NoCommittedOffsets
    } else {
        GroupLagTotal::Known(sum)
    }
}

pub fn no_commit_count(partition_lags: &[TopicPartitionLag]) -> usize {
    partition_lags
        .iter()
        .filter(|p| p.status == PartitionLagStatus::NoCommit)
        .count()
}

/// Computes partitions of subscribed topics not owned by any member. Returns
/// `None` when ownership cannot be determined (no members or any member has an
/// undecodable assignment).
pub fn unassigned_partitions(
    topic_partitions: &HashMap<String, Vec<i32>>,
    members: &[ConsumerGroupMember],
) -> Option<Vec<TopicPartition>> {
    if members.is_empty() || members.iter().any(|m| !m.assignment_decodable) {
        return None;
    }

    let owned: HashSet<(String, i32)> = members
        .iter()
        .flat_map(|m| m.assignments.iter().map(|a| (a.topic.clone(), a.partition)))
        .collect();

    let mut result: Vec<TopicPartition> = topic_partitions
        .iter()
        .flat_map(|(topic, partitions)| {
            partitions
                .iter()
                .filter(|p| !owned.contains(&(topic.clone(), **p)))
                .map(|p| TopicPartition {
                    topic: topic.clone(),
                    partition: *p,
                })
        })
        .collect();

    result.sort_by(|a, b| a.topic.cmp(&b.topic).then(a.partition.cmp(&b.partition)));
    Some(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classify_partition_known_lag() {
        let p = classify_partition("orders", 0, Some(100), Ok(150));
        assert_eq!(p.status, PartitionLagStatus::Known);
        assert_eq!(p.current_offset, 100);
        assert_eq!(p.log_end_offset, 150);
        assert_eq!(p.lag, 50);
        assert_eq!(p.error, None);
    }

    #[test]
    fn classify_partition_no_commit() {
        let p = classify_partition("orders", 1, None, Ok(150));
        assert_eq!(p.status, PartitionLagStatus::NoCommit);
        assert_eq!(p.current_offset, -1);
        assert_eq!(p.log_end_offset, 150);
        assert_eq!(p.lag, 0);
        assert_eq!(p.error, None);
    }

    #[test]
    fn classify_partition_unreadable_log_end() {
        let p = classify_partition("orders", 2, Some(10), Err("leader unavailable".to_string()));
        assert_eq!(p.status, PartitionLagStatus::Unknown);
        assert_eq!(p.current_offset, -1);
        assert_eq!(p.log_end_offset, -1);
        assert_eq!(p.lag, 0);
        assert_eq!(p.error.as_deref(), Some("leader unavailable"));
    }

    #[test]
    fn classify_partition_committed_above_log_end_clamps_to_zero() {
        let p = classify_partition("orders", 0, Some(200), Ok(150));
        assert_eq!(p.status, PartitionLagStatus::Known);
        assert_eq!(p.lag, 0);
        assert_eq!(p.current_offset, 200);
        assert_eq!(p.log_end_offset, 150);
    }

    #[test]
    fn group_total_handles_empty_mixed_and_errors() {
        assert_eq!(group_total(&[], None), GroupLagTotal::NoCommittedOffsets);

        let no_commit_only = vec![classify_partition("t", 0, None, Ok(10))];
        assert_eq!(
            group_total(&no_commit_only, None),
            GroupLagTotal::NoCommittedOffsets
        );
        assert_eq!(no_commit_count(&no_commit_only), 1);

        let mixed = vec![
            classify_partition("t", 0, Some(10), Ok(25)),
            classify_partition("t", 1, None, Ok(30)),
        ];
        assert_eq!(group_total(&mixed, None), GroupLagTotal::Known(15));
        assert_eq!(no_commit_count(&mixed), 1);

        let with_unknown = vec![
            classify_partition("t", 0, Some(10), Ok(25)),
            classify_partition("t", 1, Some(5), Err("topic not readable".to_string())),
        ];
        assert_eq!(
            group_total(&with_unknown, None),
            GroupLagTotal::Unknown("topic not readable".to_string())
        );

        assert_eq!(
            group_total(&mixed, Some("group describe denied")),
            GroupLagTotal::Unknown("group describe denied".to_string())
        );
    }

    #[test]
    fn member_without_a_decodable_assignment_is_marked() {
        let member = ConsumerGroupMember {
            member_id: "m-1".to_string(),
            client_id: "client-1".to_string(),
            client_host: "host-1".to_string(),
            subscriptions: vec!["orders".to_string()],
            assignments: Vec::new(),
            assignment_decodable: false,
        };

        let partitions = HashMap::from([("orders".to_string(), vec![0, 1])]);
        assert_eq!(unassigned_partitions(&partitions, &[member]), None);
    }

    #[test]
    fn partitions_owned_by_no_member_are_reported_once() {
        let member = ConsumerGroupMember {
            member_id: "m-1".to_string(),
            client_id: "client-1".to_string(),
            client_host: "host-1".to_string(),
            subscriptions: vec!["orders".to_string()],
            assignments: vec![TopicPartition {
                topic: "orders".to_string(),
                partition: 0,
            }],
            assignment_decodable: true,
        };

        let partitions = HashMap::from([("orders".to_string(), vec![0, 1, 2])]);
        let unowned = unassigned_partitions(&partitions, &[member]).unwrap();

        assert_eq!(unowned.len(), 2);
        assert_eq!(unowned[0].partition, 1);
    }

    #[test]
    fn no_members_returns_unknown_ownership() {
        let partitions = HashMap::from([("orders".to_string(), vec![0, 1])]);
        assert_eq!(unassigned_partitions(&partitions, &[]), None);
    }

    fn sample_group(id: &str, state: &str) -> ConsumerGroupLag {
        ConsumerGroupLag {
            group_id: id.to_string(),
            state: state.to_string(),
            protocol_type: "consumer".to_string(),
            partition_lags: Vec::new(),
            members_count: 0,
            topics_count: 0,
            members: Vec::new(),
            unassigned_partitions: Vec::new(),
            lag_error: None,
            ownership_known: false,
        }
    }

    #[test]
    fn filter_and_page_groups_sorts_filters_and_slices_deterministically() {
        let groups = vec![
            sample_group("orders-zeta", "Stable"),
            sample_group("payments-alpha", "Empty"),
            sample_group("orders-alpha", "Empty"),
            sample_group("ORDERS-beta", "stable"),
            sample_group("orders-gamma", "Stable"),
        ];

        let paged = filter_and_page_groups(
            groups,
            &ConsumerGroupQuery {
                name_filter: Some("orders".to_string()),
                state_filter: Some("STABLE".to_string()),
                offset: 1,
                limit: Some(1),
            },
        );
        // Matching order: ORDERS-beta, orders-gamma, orders-zeta
        assert_eq!(paged.total_matching, 3);
        assert!(paged.truncated_by_limit);
        assert_eq!(paged.groups.len(), 1);
        assert_eq!(paged.groups[0].group_id, "orders-gamma");
    }

    #[test]
    fn filter_and_page_groups_handles_unbounded_and_past_end_offset() {
        let groups: Vec<_> = (0..600)
            .rev()
            .map(|i| sample_group(&format!("g-{i:04}"), "Stable"))
            .collect();

        let all = filter_and_page_groups(groups.clone(), &ConsumerGroupQuery::default());
        assert_eq!(all.total_matching, 600);
        assert_eq!(all.groups.len(), 600);
        assert!(!all.truncated_by_limit);
        assert_eq!(all.groups[0].group_id, "g-0000");
        assert_eq!(all.groups[599].group_id, "g-0599");

        let past_end = filter_and_page_groups(
            groups,
            &ConsumerGroupQuery {
                offset: 1000,
                limit: Some(50),
                ..ConsumerGroupQuery::default()
            },
        );
        assert_eq!(past_end.total_matching, 600);
        assert!(past_end.groups.is_empty());
        assert!(!past_end.truncated_by_limit);
    }

    #[test]
    fn filter_partition_lags_keeps_lagging_and_unknown_and_summarizes_topic_scope() {
        let parts = vec![
            classify_partition("orders-v1", 0, Some(100), Ok(100)), // lag 0
            classify_partition("orders-v1", 1, Some(80), Ok(100)),  // lag 20
            classify_partition("orders-v1", 2, None, Ok(50)),       // no commit
            classify_partition("orders-v1", 3, Some(10), Err("leader down".to_string())), // unknown
            classify_partition("payments", 0, Some(0), Ok(500)),    // excluded by topic filter
        ];

        let out = filter_partition_lags(
            parts,
            &PartitionLagFilter {
                topic_filter: Some("ORDERS".to_string()),
                only_lagging: true,
            },
        );
        assert_eq!(out.total_matching_partitions, 4);
        assert_eq!(out.total_lag, 20);
        assert!(out.total_incomplete);
        assert_eq!(out.partitions.len(), 2);
        assert_eq!(out.partitions[0].partition, 1);
        assert_eq!(out.partitions[0].status, PartitionLagStatus::Known);
        assert_eq!(out.partitions[1].partition, 3);
        assert_eq!(out.partitions[1].status, PartitionLagStatus::Unknown);
    }

    #[test]
    fn filter_partition_lags_without_only_lagging_keeps_all_matching() {
        let parts = vec![
            classify_partition("orders", 0, Some(100), Ok(100)),
            classify_partition("orders", 1, None, Ok(50)),
        ];
        let out = filter_partition_lags(parts, &PartitionLagFilter::default());
        assert_eq!(out.total_matching_partitions, 2);
        assert_eq!(out.total_lag, 0);
        assert!(out.total_incomplete);
        assert_eq!(out.partitions.len(), 2);
    }

    #[test]
    fn chunk_watermark_targets_deduplicates_sorts_and_chunks() {
        let mut input = Vec::new();
        for p in (0..1005).rev() {
            input.push(("orders".to_string(), p));
        }
        input.push(("orders".to_string(), 0));
        input.push(("alpha".to_string(), 2));

        let chunks = chunk_watermark_targets(input, LIST_OFFSETS_CHUNK_SIZE);
        assert_eq!(chunks.len(), 3);
        assert_eq!(chunks[0].len(), 500);
        assert_eq!(chunks[0][0], ("alpha".to_string(), 2));
        assert_eq!(chunks[0][1], ("orders".to_string(), 0));
        assert_eq!(chunks[1].len(), 500);
        assert_eq!(chunks[2].len(), 6);
        assert!(chunk_watermark_targets(Vec::new(), 500).is_empty());
    }
}
