//! Core telemetry models, pure Linux `/proc` and `/sys` parsers, and
//! stateful delta sampling for CyberDeck OS.
//!
//! Filesystem access is always rooted at an injectable path so unit tests run
//! deterministically on any host using fixtures, while production uses `/` on
//! Linux only.

pub mod error;
pub mod model;
pub mod parsers;
pub mod sampler;
pub mod source;

pub use error::{ErrorKind, TelemetryError};
pub use model::{NetworkInterface, SystemSnapshot, SNAPSHOT_SCHEMA_VERSION};
pub use sampler::{CachedSnapshot, TelemetrySampler};
pub use source::{Clock, RealClock, SystemSource};
