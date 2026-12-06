//! Networking between the PC core and paired phones: identity, TLS, pairing,
//! device authentication, sessions and mDNS discovery.

pub mod crypto;
pub mod framing;
pub mod identity;
pub mod mdns;
pub mod pairing;
pub mod protect;
pub mod server;
pub mod tls;

pub use identity::Identity;
pub use server::{Host, NetConfig, NetEvent, NetHandle, PressError};

/// Default TCP port of the TLS listener.
pub const DEFAULT_PORT: u16 = 47130;
