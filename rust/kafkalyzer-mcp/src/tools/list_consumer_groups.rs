use std::sync::atomic::{AtomicBool, Ordering};

use kafkalyzer_core::consumer_lag::{filter_and_page_groups, ConsumerGroupQuery};
use kafkalyzer_core::kafka_types::{ClusterProfile, ConsumerGroupLag};
use kafkalyzer_kafka::kafka_metadata::fetch_consumer_groups_cancellable;
use serde::Serialize;

use super::{ToolContext, ToolError};
use crate::shape::{fit_prefix_count, ResultMeta, StopReason};

#[derive(Debug, Clone, Default)]
pub struct ListConsumerGroupsRequest<'a> {
    pub cluster: Option<&'a str>,
    pub name_filter: Option<&'a str>,
    pub state_filter: Option<&'a str>,
    pub offset: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ConsumerGroupInfo {
    pub group_id: String,
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub members_count: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub topics_count: Option<i32>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ListConsumerGroupsOutput {
    pub groups: Vec<ConsumerGroupInfo>,
    pub total: usize,
    #[serde(skip_serializing_if = "is_zero")]
    pub offset: usize,
    pub meta: ResultMeta,
}

fn is_zero(v: &usize) -> bool {
    *v == 0
}

fn to_group_info(g: ConsumerGroupLag) -> ConsumerGroupInfo {
    let has_member_details = g.ownership_known || !g.members.is_empty();
    ConsumerGroupInfo {
        group_id: g.group_id,
        state: g.state,
        members_count: if has_member_details {
            Some(g.members_count)
        } else {
            None
        },
        topics_count: if has_member_details {
            Some(g.topics_count)
        } else {
            None
        },
    }
}

pub fn map_consumer_groups(
    groups: Vec<ConsumerGroupLag>,
    query: &ConsumerGroupQuery,
    limits: &crate::limits::Limits,
) -> ListConsumerGroupsOutput {
    let paged = filter_and_page_groups(groups, query);
    let total = paged.total_matching;
    let mapped: Vec<ConsumerGroupInfo> = paged.groups.into_iter().map(to_group_info).collect();

    let mut meta = ResultMeta::new(limits);
    if paged.truncated_by_limit {
        meta.stop_reason = Some(StopReason::MessageLimit);
        meta.notes.push(format!(
            "list truncated to {} of {total} matching groups (offset {})",
            mapped.len(),
            query.offset
        ));
    }

    let candidate = ListConsumerGroupsOutput {
        groups: mapped,
        total,
        offset: query.offset,
        meta,
    };

    if serde_json::to_vec(&candidate).is_ok_and(|b| b.len() <= limits.max_result_bytes) {
        return candidate;
    }

    let all_groups = candidate.groups;
    let base_notes = candidate.meta.notes;
    let build = |len: usize| {
        let mut meta = ResultMeta::new(limits);
        meta.stop_reason = Some(StopReason::ResultBudget);
        meta.notes = base_notes.clone();
        meta.notes.push(format!(
            "result budget ({} bytes) reached: kept {len} of {total} matching groups",
            limits.max_result_bytes
        ));
        ListConsumerGroupsOutput {
            groups: all_groups[..len].to_vec(),
            total,
            offset: query.offset,
            meta,
        }
    };

    let kept_len = fit_prefix_count(all_groups.len(), |len| {
        serde_json::to_vec(&build(len)).is_ok_and(|b| b.len() <= limits.max_result_bytes)
    });
    build(kept_len)
}

pub fn kafka_list_consumer_groups(
    ctx: &ToolContext<'_>,
    req: ListConsumerGroupsRequest<'_>,
) -> Result<ListConsumerGroupsOutput, ToolError> {
    kafka_list_consumer_groups_with(ctx, req, |profile, cancel| {
        fetch_consumer_groups_cancellable(profile, cancel).map_err(|e| e.to_string())
    })
}

pub fn kafka_list_consumer_groups_with<F>(
    ctx: &ToolContext<'_>,
    req: ListConsumerGroupsRequest<'_>,
    fetch: F,
) -> Result<ListConsumerGroupsOutput, ToolError>
where
    F: FnOnce(ClusterProfile, &AtomicBool) -> Result<Vec<ConsumerGroupLag>, String>,
{
    if ctx.cancel.load(Ordering::Relaxed) {
        return Err(ToolError::Message("call cancelled".into()));
    }
    let profile = ctx.clusters.resolve(ctx.store, req.cluster)?;
    let groups = fetch(profile.clone(), &ctx.cancel)
        .map_err(|e| ToolError::Message(crate::shape::redact(&e, &profile)))?;
    let query = ConsumerGroupQuery {
        name_filter: req.name_filter.map(str::to_string),
        state_filter: req.state_filter.map(str::to_string),
        offset: req.offset,
        limit: if ctx.limits.list_entries_unbounded {
            None
        } else {
            Some(ctx.limits.max_list_entries)
        },
    };
    Ok(map_consumer_groups(groups, &query, &ctx.limits))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::clusters::Clusters;
    use crate::limits::{resolve_consumer_group_list, Limits};
    use kafkalyzer_core::kafka_types::ConsumerGroupLag;
    use kafkalyzer_profiles::{write_shared, MemorySecretStore, SharedProfileInput};
    use std::fs;
    use std::sync::Arc;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn group(id: &str, state: &str) -> ConsumerGroupLag {
        ConsumerGroupLag {
            group_id: id.into(),
            state: state.into(),
            protocol_type: "consumer".into(),
            partition_lags: vec![],
            members_count: 0,
            topics_count: 0,
            members: vec![],
            unassigned_partitions: vec![],
            lag_error: None,
            ownership_known: false,
        }
    }

    #[test]
    fn returns_more_than_500_groups_sorted_without_truncation() {
        let groups: Vec<_> = (0..800)
            .rev()
            .map(|i| group(&format!("group-{i:04}"), "Stable"))
            .collect();
        let limits = resolve_consumer_group_list(None);
        let out = map_consumer_groups(groups, &ConsumerGroupQuery::default(), &limits);
        assert_eq!(out.total, 800);
        assert_eq!(out.groups.len(), 800);
        assert_eq!(out.groups[0].group_id, "group-0000");
        assert_eq!(out.groups[799].group_id, "group-0799");
        assert_eq!(out.meta.stop_reason, None);
        assert_eq!(out.meta.limits.max_list_entries, None);
        // Lightweight listing omits unknown member/topic counts instead of fabricating 0.
        assert_eq!(out.groups[0].members_count, None);
        assert_eq!(out.groups[0].topics_count, None);
    }

    #[test]
    fn filters_sorts_and_pages_consumer_groups() {
        let groups = vec![
            group("orders-c", "Stable"),
            group("orders-a", "Empty"),
            group("orders-b", "Stable"),
            group("payments-a", "Stable"),
            group("orders-d", "Stable"),
        ];
        let limits = resolve_consumer_group_list(Some(1));
        let query = ConsumerGroupQuery {
            name_filter: Some("orders".into()),
            state_filter: Some("stable".into()),
            offset: 1,
            limit: Some(1),
        };
        let out = map_consumer_groups(groups, &query, &limits);
        assert_eq!(out.total, 3);
        assert_eq!(out.offset, 1);
        assert_eq!(out.groups.len(), 1);
        assert_eq!(out.groups[0].group_id, "orders-c");
        assert_eq!(out.meta.stop_reason, Some(StopReason::MessageLimit));
        assert_eq!(out.meta.limits.max_list_entries, Some(1));
    }

    #[test]
    fn honors_explicit_limit_above_500() {
        let groups: Vec<_> = (0..1_500)
            .map(|i| group(&format!("g-{i:04}"), "Stable"))
            .collect();
        let limits = resolve_consumer_group_list(Some(1_200));
        let query = ConsumerGroupQuery {
            limit: Some(1_200),
            ..ConsumerGroupQuery::default()
        };
        let out = map_consumer_groups(groups, &query, &limits);
        assert_eq!(out.total, 1_500);
        assert_eq!(out.groups.len(), 1_200);
        assert_eq!(out.meta.stop_reason, Some(StopReason::MessageLimit));
        assert!(out.meta.limits.reduced.is_empty());
    }

    #[test]
    fn enforces_complete_result_byte_budget() {
        let groups: Vec<_> = (0..500)
            .map(|i| group(&format!("very-long-consumer-group-name-{i:04}"), "Stable"))
            .collect();
        let mut limits = resolve_consumer_group_list(None);
        limits.max_result_bytes = 2_048;
        let out = map_consumer_groups(groups, &ConsumerGroupQuery::default(), &limits);
        assert_eq!(out.total, 500);
        assert!(out.groups.len() < 500);
        assert!(!out.groups.is_empty());
        assert_eq!(out.meta.stop_reason, Some(StopReason::ResultBudget));
        let encoded = serde_json::to_vec(&out).unwrap();
        assert!(
            encoded.len() <= 2_048,
            "encoded length {} exceeded 2048",
            encoded.len()
        );
    }

    #[test]
    fn cancelled_call_stops_before_broker() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("kafkalyzer-mcp-list-groups-{nanos}"));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("shared-profiles.json");
        let store = MemorySecretStore::new();
        write_shared(
            &path,
            &store,
            &[SharedProfileInput {
                profile: ClusterProfile {
                    name: "local".into(),
                    bootstrap_servers: "localhost:9094".into(),
                    ..ClusterProfile::default()
                },
                environment_label: None,
            }],
        );
        let clusters = Clusters::new(&path, None::<String>);
        let ctx = ToolContext {
            clusters: &clusters,
            store: &store,
            limits: Limits::defaults(),
            cancel: Arc::new(AtomicBool::new(true)),
        };
        let err = kafka_list_consumer_groups_with(
            &ctx,
            ListConsumerGroupsRequest {
                cluster: Some("local"),
                ..Default::default()
            },
            |_, _| panic!("must not contact broker when cancelled"),
        )
        .unwrap_err();
        assert!(err.message().contains("cancelled"));
        let _ = fs::remove_dir_all(&dir);
    }
}
