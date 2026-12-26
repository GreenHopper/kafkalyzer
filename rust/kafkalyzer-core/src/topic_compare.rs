//! Content comparison of two topics: canonical fingerprints, per-key state and
//! classification. Pure computation; reading the topics happens elsewhere.

mod fingerprint;
mod report;
mod samples;
mod table;

pub use fingerprint::{
    fingerprint_key, fingerprint_value, invalid_ignore_paths, CompareOptions,
    CompiledCompareOptions, KeyFingerprint, Shape, ShapeRegistry, ValueFingerprint, MAX_SHAPES,
};
pub use report::*;
pub use samples::*;
pub use table::*;
