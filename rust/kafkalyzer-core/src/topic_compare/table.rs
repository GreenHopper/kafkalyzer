use super::fingerprint::{mix, KeyFingerprint, ValueFingerprint};
use crate::duplicate_fingerprint::FingerprintHasher;
use std::collections::HashMap;
use std::hash::BuildHasherDefault;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;

pub const MAX_COMPARED_KEYS: usize = 2_000_000;
/// Chosen so that at the key limit every shard stays below a bucket doubling
/// (2,000,000 / 72 < 7/8 of 32,768), which keeps the table near 285 MB.
const SHARD_COUNT: usize = 72;

const TOMBSTONE: u64 = 0x70B5_70E5;

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Side {
    A,
    B,
}

impl Side {
    pub fn index(self) -> usize {
        self as usize
    }
}

const FLAG_TOMBSTONE: u32 = 1 << 31;
const FLAG_RAW: u32 = 1 << 30;
const FLAG_SPREAD: u32 = 1 << 29;
const PARTITION_MASK: u32 = FLAG_SPREAD - 1;

/// Everything kept per key and side: the latest record plus fingerprints of the
/// whole sequence. Packed, because it exists up to four million times.
#[derive(Clone, Copy, Default)]
#[repr(C, packed(4))]
pub struct KeyState {
    value: u64,
    offset: i64,
    timestamp_ms: i64,
    sequence: u64,
    set: u64,
    shape: u32,
    partition_and_flags: u32,
    count: u32,
}

/// Position and content of one record; `value` is `None` for a tombstone.
#[derive(Debug, Clone, Copy)]
pub struct RecordFacts {
    pub partition: i32,
    pub offset: i64,
    pub timestamp_ms: i64,
    pub value: Option<ValueFingerprint>,
}

impl RecordFacts {
    fn content(&self) -> u64 {
        self.value.map_or(TOMBSTONE, |v| v.value)
    }
}

impl KeyState {
    pub fn is_seen(&self) -> bool {
        self.count > 0
    }

    pub fn is_tombstone(&self) -> bool {
        self.partition_and_flags & FLAG_TOMBSTONE != 0
    }

    pub fn is_json(&self) -> bool {
        self.partition_and_flags & (FLAG_TOMBSTONE | FLAG_RAW) == 0
    }

    /// Records of this key were read from more than one partition.
    pub fn is_spread(&self) -> bool {
        self.partition_and_flags & FLAG_SPREAD != 0
    }

    pub fn partition(&self) -> i32 {
        (self.partition_and_flags & PARTITION_MASK) as i32
    }

    pub fn offset(&self) -> i64 {
        self.offset
    }

    pub fn timestamp_ms(&self) -> i64 {
        self.timestamp_ms
    }

    pub fn count(&self) -> u32 {
        self.count
    }

    pub fn value(&self) -> u64 {
        self.value
    }

    pub fn shape(&self) -> u32 {
        self.shape
    }

    pub(super) fn sequence(&self) -> u64 {
        self.sequence
    }

    pub(super) fn set(&self) -> u64 {
        self.set
    }

    fn add(&mut self, record: &RecordFacts) {
        let content = record.content();
        let spread = self.is_seen() && self.partition() != record.partition;
        let is_latest = if spread {
            // shortcut: decided against the current latest record only, exact when
            // timestamps rise within a partition; keep a state per partition otherwise.
            (record.timestamp_ms, record.partition, record.offset)
                > (self.timestamp_ms, self.partition(), self.offset)
        } else {
            !self.is_seen() || record.offset > self.offset
        };
        self.sequence = mix(self.sequence, content);
        self.set = self.set.wrapping_add(mix(TOMBSTONE, content));
        self.count = self.count.saturating_add(1);
        let mut flags = self.partition_and_flags & FLAG_SPREAD;
        if spread {
            flags |= FLAG_SPREAD;
        }
        if !is_latest {
            self.partition_and_flags |= flags;
            return;
        }
        flags |= match record.value {
            None => FLAG_TOMBSTONE,
            Some(v) if !v.is_json => FLAG_RAW,
            Some(_) => 0,
        };
        self.value = content;
        self.shape = record.value.map_or(0, |v| v.shape);
        self.offset = record.offset;
        self.timestamp_ms = record.timestamp_ms;
        self.partition_and_flags = (record.partition as u32 & PARTITION_MASK) | flags;
    }
}

type Shard = HashMap<KeyFingerprint, [KeyState; 2], BuildHasherDefault<FingerprintHasher>>;

/// Per-key state of both sides, shared by all scan workers.
///
/// Sharing one table is what makes the key limit safe: a key is either tracked
/// for both sides or for none, so a full table never invents a missing key.
pub struct KeyTable {
    shards: Vec<Mutex<Shard>>,
    keys: AtomicUsize,
    max_keys: usize,
}

impl Default for KeyTable {
    fn default() -> Self {
        Self::with_limit(MAX_COMPARED_KEYS)
    }
}

impl KeyTable {
    pub fn with_limit(max_keys: usize) -> Self {
        Self {
            shards: (0..SHARD_COUNT).map(|_| Mutex::default()).collect(),
            keys: AtomicUsize::new(0),
            max_keys,
        }
    }

    pub fn max_keys(&self) -> usize {
        self.max_keys
    }

    pub fn len(&self) -> usize {
        self.keys.load(Ordering::Relaxed)
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Adds one record. Records of one partition must arrive in offset order.
    /// Returns `false` when the key is new and the limit is reached.
    pub fn record(&self, side: Side, key: &KeyFingerprint, record: &RecordFacts) -> bool {
        let mut upper = [0u8; 8];
        upper.copy_from_slice(&key[8..]);
        let shard = (u64::from_le_bytes(upper) % SHARD_COUNT as u64) as usize;
        let mut shard = self.shards[shard].lock().unwrap_or_else(|e| e.into_inner());
        if let Some(states) = shard.get_mut(key) {
            states[side.index()].add(record);
            return true;
        }
        // Once this fails it fails for good: the count never goes down.
        let reserved = self
            .keys
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |n| {
                (n < self.max_keys).then_some(n + 1)
            });
        if reserved.is_err() {
            return false;
        }
        shard.entry(*key).or_default()[side.index()].add(record);
        true
    }

    pub(super) fn for_each(&self, mut visit: impl FnMut(&KeyFingerprint, &[KeyState; 2])) {
        for shard in &self.shards {
            let shard = shard.lock().unwrap_or_else(|e| e.into_inner());
            shard.iter().for_each(|(key, states)| visit(key, states));
        }
    }
}

/// Number and order-independent fingerprint of the records without a key.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct KeylessState {
    pub count: u64,
    set: u64,
}

impl KeylessState {
    pub fn add(&mut self, record: &RecordFacts) {
        self.count += 1;
        self.set = self.set.wrapping_add(mix(TOMBSTONE, record.content()));
    }

    pub fn merge(&mut self, other: &Self) {
        self.count += other.count;
        self.set = self.set.wrapping_add(other.set);
    }
}

/// Number and fingerprint of all records of one partition in offset order.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct PartitionState {
    pub count: u64,
    sequence: u64,
}

impl PartitionState {
    pub fn add(&mut self, key: Option<&KeyFingerprint>, record: &RecordFacts) {
        self.count += 1;
        let key = key.map_or(1, |k| {
            let mut half = [0u8; 8];
            half.copy_from_slice(&k[..8]);
            u64::from_le_bytes(half)
        });
        self.sequence = mix(mix(self.sequence, key), record.content());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(partition: i32, offset: i64, ts: i64, value: u64) -> RecordFacts {
        RecordFacts {
            partition,
            offset,
            timestamp_ms: ts,
            value: Some(ValueFingerprint {
                value,
                shape: 1,
                is_json: true,
            }),
        }
    }

    #[test]
    fn state_stays_at_52_bytes() {
        assert_eq!(std::mem::size_of::<KeyState>(), 52);
    }

    #[test]
    fn latest_is_by_offset_within_and_by_timestamp_across_partitions() {
        let mut state = KeyState::default();
        state.add(&record(0, 1, 100, 1));
        state.add(&record(0, 2, 50, 2));
        assert_eq!(state.value(), 2);
        assert!(!state.is_spread());
        state.add(&record(3, 0, 40, 3));
        assert_eq!((state.value(), state.partition()), (2, 0));
        assert!(state.is_spread());
        state.add(&record(3, 1, 60, 4));
        assert_eq!((state.value(), state.partition()), (4, 3));
        assert!(state.is_spread());
        assert_eq!(state.count(), 4);
    }

    #[test]
    fn tombstone_and_raw_are_flagged_and_replaced() {
        let mut state = KeyState::default();
        state.add(&RecordFacts {
            value: None,
            ..record(0, 1, 1, 0)
        });
        assert!(state.is_tombstone() && !state.is_json());
        state.add(&record(0, 2, 2, 9));
        assert!(!state.is_tombstone() && state.is_json());
    }

    #[test]
    fn a_full_table_keeps_known_keys_and_rejects_new_ones_on_both_sides() {
        let table = KeyTable::with_limit(1);
        let (known, new) = ([1u8; 16], [2u8; 16]);
        assert!(table.record(Side::A, &known, &record(0, 1, 1, 1)));
        assert!(!table.record(Side::A, &new, &record(0, 2, 1, 1)));
        assert!(!table.record(Side::B, &new, &record(0, 1, 1, 1)));
        assert!(table.record(Side::B, &known, &record(0, 2, 1, 1)));
        assert_eq!(table.len(), 1);
    }
}
