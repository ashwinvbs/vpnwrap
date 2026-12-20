//! The identity socket: one request line, one response, and the exit codes that
//! carry the outcome to the shell (design.md §5.2).

pub mod keys;
pub mod wire;
