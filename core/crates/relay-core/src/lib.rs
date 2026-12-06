//! Relay Deck core: owns the layout, the paired devices and the network
//! server, and serves the desktop GUI over IPC.

pub mod app;
pub mod store;

pub use app::App;
