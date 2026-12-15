//! Messages between the desktop GUI and the core over the local named pipe.
//!
//! Every frame is a `u32` little-endian length followed by one JSON object.
//! The GUI sends [`IpcRequest`]s; the core answers each with an
//! [`IpcResponse`] carrying the same `id`, and pushes [`IpcEvent`]s at any time.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use uuid::Uuid;

use crate::Library;

/// Largest IPC frame payload accepted, in bytes.
pub const MAX_FRAME: usize = 1024 * 1024;

/// Base name of the pipe; the user's SID is appended (`RelayDeck.Core.<SID>`).
pub const PIPE_BASE_NAME: &str = "RelayDeck.Core";

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IpcRequest {
    pub id: u64,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IpcResponse {
    pub id: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IpcEvent {
    pub event: String,
    #[serde(default)]
    pub data: Value,
}

pub mod methods {
    pub const GET_STATE: &str = "getState";
    pub const GET_SUPPORTED_KEYS: &str = "getSupportedKeys";
    pub const SAVE_LIBRARY: &str = "saveLibrary";
    pub const TEST_BUTTON: &str = "testButton";
    pub const TEST_MACRO: &str = "testMacro";
    pub const START_PAIRING: &str = "startPairing";
    pub const CANCEL_PAIRING: &str = "cancelPairing";
    pub const REMOVE_DEVICE: &str = "removeDevice";
    pub const RENAME_SERVER: &str = "renameServer";
    pub const SET_OBS_SETTINGS: &str = "setObsSettings";
    pub const LIST_WINDOWS: &str = "listWindows";
}

pub mod events {
    pub const LIBRARY_CHANGED: &str = "libraryChanged";
    pub const DEVICES_CHANGED: &str = "devicesChanged";
    pub const PAIRING_COMPLETED: &str = "pairingCompleted";
    pub const PAIRING_CLOSED: &str = "pairingClosed";
    pub const SERVER_CHANGED: &str = "serverChanged";
    pub const AUDIO_CHANGED: &str = "audioChanged";
    pub const OBS_CHANGED: &str = "obsChanged";
    /// The core is exiting because the user quit it; the GUI exits too.
    pub const SHUTTING_DOWN: &str = "shuttingDown";
}

/// Result of `getState`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StateSnapshot {
    pub library: Library,
    pub devices: Vec<DeviceInfo>,
    pub server: ServerInfo,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pairing: Option<PairingInfo>,
    pub audio: AudioStatus,
    #[serde(default)]
    pub obs: ObsStatus,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerInfo {
    pub id: Uuid,
    pub name: String,
    pub port: u16,
    /// SHA-256 of the TLS certificate, uppercase hex.
    pub thumbprint: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceInfo {
    pub id: Uuid,
    pub name: String,
    pub platform: String,
    /// Unix milliseconds.
    pub paired_at: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_seen: Option<u64>,
    pub connected: bool,
}

/// Result of `startPairing`, and part of `getState` while a window is open.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairingInfo {
    /// `XXXX-XXXX-XXXX-XXXX`.
    pub code: String,
    /// `relaydeck://pair?...` URI to render as a QR code.
    pub qr_payload: String,
    /// Unix milliseconds.
    pub expires_at: u64,
}

/// Params of `saveLibrary`. `library.version` is ignored; the core assigns it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SaveLibraryParams {
    pub library: Library,
}

/// Params of `testButton`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TestButtonParams {
    pub action: crate::Action,
}

/// Params of `testMacro`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TestMacroParams {
    pub steps: Vec<crate::MacroStep>,
}

/// One open window, as `listWindows` lists it for a focus button to pick.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowInfo {
    pub title: String,
    /// The executable's full path; empty if Windows would not say (an
    /// elevated process, for one).
    pub path: String,
}

/// Result of `listWindows`: the windows Alt+Tab would show, front first.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowList {
    pub windows: Vec<WindowInfo>,
}

/// Params of `removeDevice`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoveDeviceParams {
    pub device_id: Uuid,
}

/// Params of `renameServer`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RenameServerParams {
    pub name: String,
}

/// Whether Voicemeeter can be controlled, and what it offers. Part of
/// `getState`, and the data of `audioChanged`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioStatus {
    pub state: AudioState,
    /// Set while connected.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edition: Option<VmEdition>,
    /// Input strips, empty unless connected.
    pub strips: Vec<AudioChannel>,
    /// Output buses, empty unless connected.
    pub buses: Vec<AudioChannel>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AudioState {
    /// The Voicemeeter remote API (VoicemeeterRemote64.dll) was not found.
    #[default]
    NotInstalled,
    /// Installed, but Voicemeeter is not running.
    NotRunning,
    Connected,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum VmEdition {
    Standard,
    Banana,
    Potato,
}

impl VmEdition {
    /// (hardware strips, virtual strips)
    pub fn strips(self) -> (u8, u8) {
        match self {
            VmEdition::Standard => (2, 1),
            VmEdition::Banana => (3, 2),
            VmEdition::Potato => (5, 3),
        }
    }

    /// (hardware buses A1.., virtual buses B1..)
    pub fn buses(self) -> (u8, u8) {
        match self {
            VmEdition::Standard => (1, 1),
            VmEdition::Banana => (3, 2),
            VmEdition::Potato => (5, 3),
        }
    }
}

/// One strip or bus as the desktop editor lists it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioChannel {
    pub index: u8,
    /// Voicemeeter's fixed name, e.g. `Input 1`, `VAIO`, `A1`, `B2`.
    pub name: String,
    /// The label the user typed in Voicemeeter, possibly empty.
    pub label: String,
    #[serde(rename = "virtual")]
    pub is_virtual: bool,
}

/// Params of `setObsSettings`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SetObsSettingsParams {
    pub enabled: bool,
    pub host: String,
    pub port: u16,
    /// The obs-websocket password. Absent keeps the saved one; empty clears it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
}

/// The OBS connection: its settings, state, and what OBS offers. Part of
/// `getState`, and the data of `obsChanged`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ObsStatus {
    pub state: ObsState,
    /// Whether the core should connect to OBS at all.
    pub enabled: bool,
    pub host: String,
    pub port: u16,
    /// Whether a password is saved (the password itself never leaves the core).
    pub has_password: bool,
    /// Why the last attempt failed, while not connected.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// Scene names in OBS's order, top first. Empty unless connected.
    pub scenes: Vec<String>,
    /// Audio source names, sorted. Empty unless connected.
    pub inputs: Vec<String>,
    /// Each scene's top-level sources and groups, top first, by scene name.
    /// Empty unless connected.
    #[serde(default)]
    pub scene_sources: BTreeMap<String, Vec<ObsSource>>,
}

/// A source or group at the top level of an OBS scene.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ObsSource {
    pub name: String,
    pub group: bool,
}

/// obs-websocket's default port.
pub const OBS_DEFAULT_PORT: u16 = 4455;

impl Default for ObsStatus {
    fn default() -> Self {
        Self {
            state: ObsState::Disabled,
            enabled: false,
            host: "127.0.0.1".into(),
            port: OBS_DEFAULT_PORT,
            has_password: false,
            error: None,
            scenes: vec![],
            inputs: vec![],
            scene_sources: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ObsState {
    /// Turned off in the settings.
    #[default]
    Disabled,
    /// Trying to connect: OBS is not running, or its WebSocket server is off.
    Disconnected,
    /// OBS refused the password, or needs one and none is saved.
    AuthFailed,
    Connected,
}
