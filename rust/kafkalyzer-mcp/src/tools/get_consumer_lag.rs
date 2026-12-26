use std::sync::atomic::{AtomicBool, Ordering};

use kafkalyzer_core::consumer_lag::{filter_partition_lags, PartitionLagFilter};
use kafkalyzer_core::kafka_types::{
    ClusterProfile, ConsumerGroupLag, PartitionLagStatus, TopicPartitionLag,
};
use kafkalyzer_kafka::kafka_metadata::fetch_consumer_group_lag_cancellable;
use serde::Serialize;

use super::{ToolContext, ToolError};
use crate::shape::{fit_prefix_count, ResultMeta, StopReason};

#[derive(Debug, Clone, Default)]
pub struct GetConsumerLagRequest<'a> {
    pub cluster: Option<&'a str>,
    pub group_id: &'a str,
    pub topic_filter: Option<&'a str>,
    pub only_lagging: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum LagStatusOut {
    Known,
    NoCommit,
    Unknown,
}

impl From<PartitionLagStatus> for LagStatusOut {
    fn from(status: PartitionLagStatus) -> Self {
        match status {
            PartitionLagStatus::Known => Self::Known,
            PartitionLagStatus::NoCommit => Self::NoCommit,
            PartitionLagStatus::Unknown => Self::Unknown,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct PartitionLagOut {
    pub topic: String,
    pub partition: i32,
    pub status: LagStatusOut,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lag: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub current_offset: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub log_end_offset: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct GetConsumerLagOutput {
    pub group_id: String,
    pub state: String,
    pub partitions: Vec<PartitionLagOut>,
    /// Total partitions matching `topic_filter` before `only_lagging` or result-budget truncation.
    pub total_partitions: usize,
    /// Sum of lag over `known` partitions matching `topic_filter`.
    pub total_lag: i64,
    /// True when any partition matching `topic_filter` is not `known` (`no_commit` or `unknown`).
    pub total_incomplete: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lag_error: Option<String>,
    pub meta: ResultMeta,
}

fn map_partition(p: TopicPartitionLag) -> PartitionLagOut {
    let status = LagStatusOut::from(p.status);
    match status {
        LagStatusOut::Known => PartitionLagOut {
            topic: p.topic,
            partition: p.partition,
            status,
            lag: Some(p.lag),
            current_offset: Some(p.current_offset),
            log_end_offset: Some(p.log_end_offset),
            error: p.error,
        },
        LagStatusOut::NoCommit => PartitionLagOut {
            topic: p.topic,
            partition: p.partition,
            status,
            lag: None,
            current_offset: None,
            log_end_offset: Some(p.log_end_offset),
            error: p.error,
        },
        LagStatusOut::Unknown => PartitionLagOut {
            topic: p.topic,
            partition: p.partition,
            status,
            lag: None,
            current_offset: None,
            log_end_offset: None,
            error: p.error,
        },
    }
}

pub fn map_consumer_lag(
    lag: ConsumerGroupLag,
    filter: &PartitionLagFilter,
    limits: &crate::limits::Limits,
) -> GetConsumerLagOutput {
    let filtered = filter_partition_lags(lag.partition_lags, filter);
    let partitions: Vec<PartitionLagOut> =
        filtered.partitions.into_iter().map(map_partition).collect();

    let candidate = GetConsumerLagOutput {
        group_id: lag.group_id,
        state: lag.state,
        partitions,
        total_partitions: filtered.total_matching_partitions,
        total_lag: filtered.total_lag,
        total_incomplete: filtered.total_incomplete,
        lag_error: lag.lag_error,
        meta: ResultMeta::new(limits),
    };

    if serde_json::to_vec(&candidate).is_ok_and(|b| b.len() <= limits.max_result_bytes) {
        return candidate;
    }

    let all_parts = candidate.partitions;
    let total_returned_candidates = all_parts.len();
    let group_id = candidate.group_id;
    let state = candidate.state;
    let total_partitions = candidate.total_partitions;
    let total_lag = candidate.total_lag;
    let total_incomplete = candidate.total_incomplete;
    let lag_error = candidate.lag_error;

    let build = |len: usize| {
        let mut meta = ResultMeta::new(limits);
        meta.stop_reason = Some(StopReason::ResultBudget);
        meta.notes.push(format!(
            "result budget ({} bytes) reached: kept {len} of {total_returned_candidates} partitions",
            limits.max_result_bytes
        ));
        GetConsumerLagOutput {
            group_id: group_id.clone(),
            state: state.clone(),
            partitions: all_parts[..len].to_vec(),
            total_partitions,
            total_lag,
            total_incomplete,
            lag_error: lag_error.clone(),
            meta,
        }
    };

    let kept_len = fit_prefix_count(all_parts.len(), |len| {
        serde_json::to_vec(&build(len)).is_ok_and(|b| b.len() <= limits.max_result_bytes)
    });
    build(kept_len)
}

pub fn kafka_get_consumer_lag(
    ctx: &ToolContext<'_>,
    req: GetConsumerLagRequest<'_>,
) -> Result<GetConsumerLagOutput, ToolError> {
    kafka_get_consumer_lag_with(ctx, req, |profile, gid, cancel| {
        fetch_consumer_group_lag_cancellable(profile, gid, cancel).map_err(|e| e.to_string())
    })
}

pub fn kafka_get_consumer_lag_with<F>(
    ctx: &ToolContext<'_>,
    req: GetConsumerLagRequest<'_>,
    fetch: F,
) -> Result<GetConsumerLagOutput, ToolError>
where
    F: FnOnce(ClusterProfile, String, &AtomicBool) -> Result<ConsumerGroupLag, String>,
{
    if ctx.cancel.load(Ordering::Relaxed) {
        return Err(ToolError::Message("call cancelled".into()));
    }
    let profile = ctx.clusters.resolve(ctx.store, req.cluster)?;
    let lag = fetch(profile.clone(), req.group_id.to_string(), &ctx.cancel)
        .map_err(|e| ToolError::Message(crate::shape::redact(&e, &profile)))?;
    if lag.lag_error.as_deref() == Some("group not found") {
        return Err(ToolError::Message(format!(
            "consumer group '{}' not found",
            req.group_id
        )));
    }
    let filter = PartitionLagFilter {
        topic_filter: req.topic_filter.map(str::to_string),
        only_lagging: req.only_lagging,
    };
    Ok(map_consumer_lag(lag, &filter, &ctx.limits))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::clusters::Clusters;
    use crate::limits::Limits;
    use kafkalyzer_profiles::{write_shared, MemorySecretStore, SharedProfileInput};
    use std::fs;
    use std::sync::Arc;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn part(
        topic: &str,
        partition: i32,
        status: PartitionLagStatus,
        lag: i64,
        error: Option<&str>,
    ) -> TopicPartitionLag {
        TopicPartitionLag {
            topic: topic.into(),
            partition,
            log_end_offset: 100,
            current_offset: if matches!(status, PartitionLagStatus::Known) {
                100 - lag
            } else {
                -1
            },
            lag,
            status,
            error: error.map(str::to_string),
        }
    }

    fn sample_lag(parts: Vec<TopicPartitionLag>, lag_error: Option<&str>) -> ConsumerGroupLag {
        ConsumerGroupLag {
            group_id: "g".into(),
            state: "Stable".into(),
            protocol_type: "consumer".into(),
            partition_lags: parts,
            members_count: 1,
            topics_count: 1,
            members: vec![],
            unassigned_partitions: vec![],
            lag_error: lag_error.map(str::to_string),
            ownership_known: true,
        }
    }

    #[test]
    fn lag_total_incomplete_with_unknown_partitions() {
        let lag = sample_lag(
            vec![
                part("orders", 0, PartitionLagStatus::Known, 5, None),
                part("orders", 1, PartitionLagStatus::NoCommit, 0, None),
                part(
                    "orders",
                    2,
                    PartitionLagStatus::Unknown,
                    0,
                    Some("not authorized"),
                ),
            ],
            None,
        );
        let out = map_consumer_lag(lag, &PartitionLagFilter::default(), &Limits::defaults());
        assert_eq!(out.total_partitions, 3);
        assert_eq!(out.total_lag, 5);
        assert!(out.total_incomplete);
        assert_eq!(out.partitions[0].lag, Some(5));
        assert_eq!(out.partitions[1].status, LagStatusOut::NoCommit);
        assert_eq!(out.partitions[1].lag, None);
        assert_eq!(out.partitions[2].status, LagStatusOut::Unknown);
        assert_eq!(out.partitions[2].error.as_deref(), Some("not authorized"));
    }

    #[test]
    fn topic_filter_and_only_lagging_retain_lagging_and_unknown() {
        let lag = sample_lag(
            vec![
                part("orders-v1", 0, PartitionLagStatus::Known, 0, None),
                part("orders-v1", 1, PartitionLagStatus::Known, 12, None),
                part("orders-v1", 2, PartitionLagStatus::NoCommit, 0, None),
                part(
                    "orders-v1",
                    3,
                    PartitionLagStatus::Unknown,
                    0,
                    Some("leader unavailable"),
                ),
                part("payments", 0, PartitionLagStatus::Known, 99, None),
            ],
            None,
        );
        let filter = PartitionLagFilter {
            topic_filter: Some("ORDERS".into()),
            only_lagging: true,
        };
        let out = map_consumer_lag(lag, &filter, &Limits::defaults());
        assert_eq!(out.total_partitions, 4);
        assert_eq!(out.total_lag, 12);
        assert!(out.total_incomplete);
        assert_eq!(out.partitions.len(), 2);
        assert_eq!(out.partitions[0].partition, 1);
        assert_eq!(out.partitions[1].partition, 3);
        assert_eq!(out.partitions[1].status, LagStatusOut::Unknown);
    }

    #[test]
    fn enforces_complete_result_byte_budget() {
        let parts: Vec<_> = (0..300)
            .map(|p| {
                part(
                    "very-long-orders-topic-name",
                    p,
                    PartitionLagStatus::Known,
                    7,
                    None,
                )
            })
            .collect();
        let mut limits = Limits::defaults();
        limits.max_result_bytes = 2_048;
        let out = map_consumer_lag(
            sample_lag(parts, None),
            &PartitionLagFilter::default(),
            &limits,
        );
        assert_eq!(out.total_partitions, 300);
        assert_eq!(out.total_lag, 2_100);
        assert!(out.partitions.len() < 300);
        assert!(!out.partitions.is_empty());
        assert_eq!(out.meta.stop_reason, Some(StopReason::ResultBudget));
        let encoded = serde_json::to_vec(&out).unwrap();
        assert!(
            encoded.len() <= 2_048,
            "encoded length {} exceeded 2048",
            encoded.len()
        );
    }

    #[test]
    fn missing_group_returns_error_naming_group() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("kafkalyzer-mcp-get-lag-{nanos}"));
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
            cancel: Arc::new(AtomicBool::new(false)),
        };
        let err = kafka_get_consumer_lag_with(
            &ctx,
            GetConsumerLagRequest {
                cluster: Some("local"),
                group_id: "ghost-group",
                ..Default::default()
            },
            |_, _, _| Ok(sample_lag(vec![], Some("group not found"))),
        )
        .unwrap_err();
        assert!(err.message().contains("ghost-group"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn all_known_is_complete() {
        let lag = sample_lag(vec![part("t", 0, PartitionLagStatus::Known, 3, None)], None);
        let out = map_consumer_lag(lag, &PartitionLagFilter::default(), &Limits::defaults());
        assert_eq!(out.total_lag, 3);
        assert!(!out.total_incomplete);
    }
}
