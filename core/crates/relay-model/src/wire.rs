//! Messages exchanged between the PC core and the mobile app over TLS.
//!
//! Every frame is a `u32` big-endian length followed by one JSON object whose
//! `type` field names the message. Binary values (nonces, proofs, MACs,
//! secrets) are standard base64. See `docs/protocol.md` for the full flow.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use uuid::Uuid;

use crate::{Arrangement, Library};

/// Largest network frame payload accepted, in bytes.
pub const MAX_FRAME: usize = 256 * 1024;

/// Most meter controls one session may watch at once.
pub const MAX_WATCHED_METERS: usize = 64;

/// Live values by control id, then by key: a [`VmParam`](crate::VmParam) key
/// for Voicemeeter controls, [`OBS_ACTIVE`](crate::library::OBS_ACTIVE) or
/// [`OBS_MUTE`](crate::library::OBS_MUTE) or
/// [`OBS_VISIBLE`](crate::library::OBS_VISIBLE) for OBS controls.
pub type ControlValues = BTreeMap<Uuid, BTreeMap<String, f64>>;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum NetMessage {
    /// PC -> phone, first message on every connection.
    ServerHello {
        protocol_version: u32,
        server_id: Uuid,
        server_name: String,
        /// 32 random bytes; the server nonce for pairing or the auth challenge.
        nonce: String,
    },

    /// Phone -> PC: start pairing (only accepted while a pairing window is open).
    PairRequest { client_nonce: String, device_name: String, platform: String },
    /// PC -> phone: proof that the PC knows the pairing code.
    PairChallenge { proof: String },
    /// Phone -> PC: proof that the phone knows the pairing code.
    PairConfirm { proof: String },
    /// PC -> phone: pairing outcome; on success carries the device credentials.
    PairResult {
        accepted: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        device_id: Option<Uuid>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        device_secret: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },

    /// Phone -> PC: authenticate a paired device against `ServerHello.nonce`.
    Auth { device_id: Uuid, mac: String },
    AuthOk,
    AuthFailed { reason: String },

    /// Phone -> PC after `AuthOk`: the versions the phone has cached (0 = none).
    Hello { library_version: u64, arrangement_version: u64 },
    /// PC -> phone: the control library, after `Hello` or whenever it changes.
    Library { library: Library },
    /// PC -> phone: this phone's arrangement, after `Hello` or whenever it changes.
    Arrangement { arrangement: Arrangement },
    /// Phone -> PC: store a new arrangement for this phone (`version` is ignored).
    SaveArrangement { arrangement: Arrangement },
    SaveArrangementResult {
        ok: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },

    /// Phone -> PC: a button or toggle was tapped. `param` names which button
    /// of a channel strip (`mute`, `solo`, `mono`, `A1`..); it is absent for
    /// buttons and mute toggles.
    Press {
        control_id: Uuid,
        library_version: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        param: Option<String>,
    },
    PressResult {
        control_id: Uuid,
        ok: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    /// Phone -> PC: a slider moved. Sent at most every ~40 ms while dragging.
    SetValue { control_id: Uuid, value: f64 },
    /// PC -> phone: live values of controls, by control id and then by
    /// [`VmParam`](crate::VmParam) key (gain in dB, buttons 0 or 1). After
    /// `Hello` it carries every value; later ones carry only what changed.
    /// A channel strip has only the buttons its edition offers.
    /// `available` is false while Voicemeeter is not running, and
    /// `obsAvailable` while the core is not connected to OBS.
    ControlState {
        available: bool,
        #[serde(default)]
        obs_available: bool,
        values: ControlValues,
    },
    /// Phone -> PC: the meter controls currently on screen (replaces the previous set).
    WatchMeters { control_ids: Vec<Uuid> },
    /// PC -> phone: levels of watched meters, in dB per channel (left, right).
    Meters { levels: BTreeMap<Uuid, Vec<f64>> },

    Ping,
    Pong,

    /// Either side: a fatal protocol error, sent just before closing.
    Error { message: String },
}

impl NetMessage {
    pub fn kind(&self) -> &'static str {
        match self {
            NetMessage::ServerHello { .. } => "serverHello",
            NetMessage::PairRequest { .. } => "pairRequest",
            NetMessage::PairChallenge { .. } => "pairChallenge",
            NetMessage::PairConfirm { .. } => "pairConfirm",
            NetMessage::PairResult { .. } => "pairResult",
            NetMessage::Auth { .. } => "auth",
            NetMessage::AuthOk => "authOk",
            NetMessage::AuthFailed { .. } => "authFailed",
            NetMessage::Hello { .. } => "hello",
            NetMessage::Library { .. } => "library",
            NetMessage::Arrangement { .. } => "arrangement",
            NetMessage::SaveArrangement { .. } => "saveArrangement",
            NetMessage::SaveArrangementResult { .. } => "saveArrangementResult",
            NetMessage::Press { .. } => "press",
            NetMessage::PressResult { .. } => "pressResult",
            NetMessage::SetValue { .. } => "setValue",
            NetMessage::ControlState { .. } => "controlState",
            NetMessage::WatchMeters { .. } => "watchMeters",
            NetMessage::Meters { .. } => "meters",
            NetMessage::Ping => "ping",
            NetMessage::Pong => "pong",
            NetMessage::Error { .. } => "error",
        }
    }
}
