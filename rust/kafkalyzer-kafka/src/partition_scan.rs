//! Reads planned partition ranges in parallel. Owns the rules for when a
//! partition is finished; what happens with a record is up to the caller.

use kafkalyzer_core::analysis_scope::PlannedRange;
use rdkafka::consumer::base_consumer::PartitionQueue;
use rdkafka::consumer::{BaseConsumer, Consumer, DefaultConsumerContext};
use rdkafka::error::{KafkaError, KafkaResult, RDKafkaErrorCode};
use rdkafka::message::BorrowedMessage;
use rdkafka::topic_partition_list::{Offset, TopicPartitionList};
use rdkafka::{ClientConfig, Message};
use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const MAX_WORKERS: usize = 64;
const TICK: Duration = Duration::from_millis(250);
const IDLE_RECHECK: Duration = Duration::from_secs(5);

/// Limits one fetch response, unless the profile sets its own limit. A response
/// must arrive completely within the socket timeout before any record of it is
/// delivered; the default of 50 MB never gets through a slow link.
pub(crate) fn limit_fetch_size(config: &mut ClientConfig) {
    if config.get("fetch.max.bytes").is_none() {
        config.set("fetch.max.bytes", "4194304"); // 4MB
    }
}

/// One record as delivered by the broker, still encoded.
#[derive(Debug, Clone, Copy)]
pub(crate) struct RawRecord<'a> {
    pub partition: i32,
    pub offset: i64,
    pub timestamp_ms: i64,
    pub key: Option<&'a [u8]>,
    pub payload: Option<&'a [u8]>,
}

impl<'a> RawRecord<'a> {
    pub fn from_message(msg: &'a BorrowedMessage<'_>) -> Self {
        Self {
            partition: msg.partition(),
            offset: msg.offset(),
            timestamp_ms: msg.timestamp().to_millis().unwrap_or(0),
            key: msg.key(),
            payload: msg.payload(),
        }
    }
}

/// Receives the records of the partitions one worker reads, in offset order
/// per partition.
pub(crate) trait ScanRecorder: Send {
    fn record(&mut self, record: RawRecord<'_>);

    /// Makes intermediate state visible to other threads; called about every
    /// 250 ms and once at the end.
    fn publish(&mut self) {}
}

pub(crate) struct PartitionTask {
    partition: i32,
    queue: PartitionQueue<DefaultConsumerContext>,
    start: i64,
    end: i64,
}

/// Assigns the non-empty ranges and splits them into one queue per partition.
pub(crate) fn assign_ranges(
    consumer: &Arc<BaseConsumer>,
    topic: &str,
    ranges: &[PlannedRange],
) -> KafkaResult<Vec<PartitionTask>> {
    let pending: Vec<&PlannedRange> = ranges.iter().filter(|r| r.start < r.end).collect();
    let mut tpl = TopicPartitionList::new();
    for r in &pending {
        tpl.add_partition_offset(topic, r.partition, Offset::Offset(r.start))?;
    }
    consumer.assign(&tpl)?;
    Ok(pending
        .into_iter()
        .filter_map(|r| {
            Some(PartitionTask {
                partition: r.partition,
                queue: consumer.split_partition_queue(topic, r.partition)?,
                start: r.start,
                end: r.end,
            })
        })
        .collect())
}

pub(crate) fn worker_count(tasks: &[PartitionTask]) -> usize {
    tasks.len().min(MAX_WORKERS)
}

pub(crate) struct PartitionScan<'a> {
    pub consumer: &'a Arc<BaseConsumer>,
    /// Answers watermark queries over its own connections. On the consumer's
    /// connection a query waits behind the running fetch; when it times out,
    /// librdkafka drops the connection and with it the data in transfer.
    pub watermark_client: &'a BaseConsumer,
    pub topic: &'a str,
    pub cancel_flag: &'a AtomicBool,
    /// Give up when the broker denies reading or shows no sign of life this
    /// long: neither a record nor an answer to a watermark query.
    /// `None` keeps polling until the caller cancels.
    pub give_up_after: Option<Duration>,
}

pub(crate) struct ScanOutcome {
    /// Records per partition that arrived on the main queue instead of the
    /// partition queue; their order relative to the others is unknown.
    pub main_queue_records: BTreeMap<i32, u64>,
    /// Why the scan gave up; only with [`PartitionScan::give_up_after`].
    pub failure: Option<String>,
}

struct Progress {
    task: PartitionTask,
    last_offset: i64,
    last_check: Instant,
    last_sign_of_life: Instant,
}

impl PartitionScan<'_> {
    /// Reads `tasks` with one worker per recorder in `workers`. `main` receives
    /// records from the main queue. `on_tick` returns `false` to stop.
    pub fn run<R: ScanRecorder>(
        &self,
        tasks: Vec<PartitionTask>,
        workers: &mut [R],
        main: &mut R,
        mut on_tick: impl FnMut(&R) -> bool,
    ) -> ScanOutcome {
        let end_offsets: HashMap<i32, i64> = tasks.iter().map(|t| (t.partition, t.end)).collect();
        let mut assigned: Vec<Vec<PartitionTask>> = workers.iter().map(|_| Vec::new()).collect();
        let worker_total = workers.len();
        for (i, task) in tasks.into_iter().enumerate() {
            assigned[i % worker_total].push(task);
        }
        let active_workers = AtomicUsize::new(worker_total);
        let failure = Mutex::new(None);
        let mut main_queue_records = BTreeMap::new();

        std::thread::scope(|s| {
            for (tasks, recorder) in assigned.into_iter().zip(workers) {
                let (active_workers, failure) = (&active_workers, &failure);
                s.spawn(move || {
                    self.run_worker(tasks, recorder, failure);
                    recorder.publish();
                    active_workers.fetch_sub(1, Ordering::SeqCst);
                });
            }

            // Main thread: services consumer.poll and reports progress
            let mut last_tick = Instant::now();
            while active_workers.load(Ordering::SeqCst) > 0
                && !self.cancel_flag.load(Ordering::Relaxed)
            {
                if let Some(Ok(msg)) = self.consumer.poll(Duration::from_millis(50)) {
                    let record = RawRecord::from_message(&msg);
                    if record.offset < end_offsets.get(&record.partition).copied().unwrap_or(0) {
                        *main_queue_records.entry(record.partition).or_default() += 1;
                        main.record(record);
                    }
                }
                if last_tick.elapsed() >= TICK {
                    if !on_tick(main) {
                        self.cancel_flag.store(true, Ordering::Relaxed);
                        break;
                    }
                    last_tick = Instant::now();
                }
            }
        });

        ScanOutcome {
            main_queue_records,
            failure: failure.into_inner().unwrap_or_else(|e| e.into_inner()),
        }
    }

    fn run_worker<R: ScanRecorder>(
        &self,
        tasks: Vec<PartitionTask>,
        recorder: &mut R,
        failure: &Mutex<Option<String>>,
    ) {
        let now = Instant::now();
        // A single partition can block on its queue; several must take turns.
        let wait = Duration::from_millis(if tasks.len() == 1 { 50 } else { 10 });
        let mut pending: Vec<Progress> = tasks
            .into_iter()
            .map(|task| Progress {
                last_offset: task.start - 1,
                last_check: now,
                last_sign_of_life: now,
                task,
            })
            .collect();
        let mut last_publish = now;

        while !pending.is_empty() && !self.cancel_flag.load(Ordering::Relaxed) {
            pending.retain_mut(|p| match self.poll_partition(p, wait, recorder) {
                Ok(keep) => keep,
                Err(reason) => {
                    failure
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .get_or_insert(reason);
                    self.cancel_flag.store(true, Ordering::Relaxed);
                    false
                }
            });
            if last_publish.elapsed() >= TICK {
                recorder.publish();
                last_publish = Instant::now();
            }
        }
    }

    /// Handles one queue event. `Ok(false)`: the partition is finished.
    fn poll_partition<R: ScanRecorder>(
        &self,
        progress: &mut Progress,
        wait: Duration,
        recorder: &mut R,
    ) -> Result<bool, String> {
        let task = &progress.task;
        if progress.last_offset + 1 >= task.end {
            return Ok(false);
        }
        match task.queue.poll(wait) {
            Some(Ok(msg)) => {
                let record = RawRecord::from_message(&msg);
                if record.offset < task.start {
                    return Ok(true);
                }
                if record.offset >= task.end {
                    return Ok(false);
                }
                progress.last_check = Instant::now();
                progress.last_sign_of_life = progress.last_check;
                progress.last_offset = record.offset;
                recorder.record(record);
                Ok(record.offset + 1 < task.end)
            }
            // Authoritative end-of-log signal — partition done.
            Some(Err(KafkaError::PartitionEOF(_))) => Ok(false),
            Some(Err(error)) => match (self.give_up_after, is_permanent(&error)) {
                (Some(_), true) => Err(format!("partition {}: {error}", task.partition)),
                _ => Ok(true),
            },
            // Idle is NOT treated as completion: under fetch skew or broker
            // throttling a partition can starve for seconds while data is
            // still pending. Only finalize if the remaining range is gone.
            None if progress.last_check.elapsed() >= IDLE_RECHECK => {
                let watermarks = self.watermark_client.fetch_watermarks(
                    self.topic,
                    task.partition,
                    Duration::from_secs(5),
                );
                progress.last_check = Instant::now();
                match watermarks {
                    Ok((low, high)) => {
                        progress.last_sign_of_life = progress.last_check;
                        Ok(remaining_range_nonempty(
                            low,
                            high,
                            progress.last_offset + 1,
                            task.end,
                        ))
                    }
                    // Transient errors keep the worker polling.
                    Err(error) => match self.give_up_after {
                        Some(limit) if progress.last_sign_of_life.elapsed() >= limit => {
                            Err(format!("partition {}: {error}", task.partition))
                        }
                        _ => Ok(true),
                    },
                }
            }
            None => Ok(true),
        }
    }
}

/// Errors that polling again does not cure.
fn is_permanent(error: &KafkaError) -> bool {
    matches!(
        error.rdkafka_error_code(),
        Some(
            RDKafkaErrorCode::TopicAuthorizationFailed
                | RDKafkaErrorCode::ClusterAuthorizationFailed
                | RDKafkaErrorCode::Authentication
                | RDKafkaErrorCode::UnknownTopic
                | RDKafkaErrorCode::UnknownTopicOrPartition
        )
    )
}

/// Pure range check: is there anything left to read between the consumer's
/// next offset and the scan end target, given fresh watermarks?
pub(crate) fn remaining_range_nonempty(
    low: i64,
    high: i64,
    next_offset: i64,
    end_off: i64,
) -> bool {
    next_offset.max(low) < end_off.min(high)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_fetch_limit_of_a_profile_wins() {
        let mut config = ClientConfig::new();
        limit_fetch_size(&mut config);
        assert_eq!(config.get("fetch.max.bytes"), Some("4194304"));
        config.set("fetch.max.bytes", "20000000");
        limit_fetch_size(&mut config);
        assert_eq!(config.get("fetch.max.bytes"), Some("20000000"));
    }

    #[test]
    fn only_errors_that_retrying_cannot_cure_are_permanent() {
        let consumption = KafkaError::MessageConsumption;
        assert!(is_permanent(&consumption(
            RDKafkaErrorCode::TopicAuthorizationFailed
        )));
        assert!(!is_permanent(&consumption(
            RDKafkaErrorCode::BrokerTransportFailure
        )));
        assert!(!is_permanent(&consumption(
            RDKafkaErrorCode::OperationTimedOut
        )));
    }
}
