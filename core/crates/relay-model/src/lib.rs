//! Shared data types for Relay Deck: the control library, each phone's
//! arrangement, the PC <-> mobile wire protocol and the GUI <-> core IPC
//! protocol. Everything serializes to JSON with camelCase keys;
//! `packages/relay_protocol` mirrors these types in Dart and
//! `protocol/fixtures` holds golden messages both sides are tested against.

pub mod arrangement;
pub mod ipc;
pub mod keys;
pub mod library;
pub mod wire;

pub use arrangement::{Arrangement, ArrangementError, Folder, Page, Widget};
pub use library::{
    Action, Control, ControlKind, Library, LibraryError, MacroStep, Modifier, SwitchMode, VmChannelKind, VmParam, VmTarget,
};

/// Protocol version spoken over the network and advertised over mDNS.
pub const PROTOCOL_VERSION: u32 = 7;

/// Version of the `relaydeck://pair` URI in pairing QR codes.
pub const PAIR_URI_VERSION: u32 = 1;

/// Milliseconds since the Unix epoch.
pub fn now_millis() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}
