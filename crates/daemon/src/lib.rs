//! CyberDeck OS unprivileged telemetry daemon (`cyberdeckd`).
//!
//! Collects real Linux telemetry on a single shared background interval and
//! serves protocol v1 requests over a restricted local Unix socket on Linux.
//! Non-Linux hosts compile cleanly and return an explicit unsupported error
//! instead of pretending to run a Linux Unix socket service.

pub mod apps;
pub mod cache;
pub mod config;
pub mod handler;
pub mod server;

pub use cache::SharedSnapshotCache;
pub use config::DaemonConfig;
pub use handler::handle_request_line;
pub use server::{run_server, DaemonError};

pub const SERVICE_NAME: &str = "cyberdeckd";
pub const SERVICE_VERSION: &str = env!("CARGO_PKG_VERSION");
