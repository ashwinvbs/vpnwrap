//! The identity socket: one request line, one response, and the exit codes that
//! carry the outcome to the shell (vpn-provisioner/design.md §4.1).

pub mod keys;
pub mod wire;
