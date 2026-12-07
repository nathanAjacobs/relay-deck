//! Persistent state under the data directory, written atomically.

use anyhow::{Context, Result};
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use relay_model::arrangement::{MAX_COLS, MAX_ROWS, MIN_COLS, MIN_ROWS};
use relay_model::ipc::OBS_DEFAULT_PORT;
use relay_obs::ObsConfig;
use relay_model::{ipc::DeviceInfo, Action, Arrangement, Control, ControlKind, Library, Page, Widget};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use uuid::Uuid;

pub const LIBRARY_FILE: &str = "library.json";
pub const ARRANGEMENTS_FILE: &str = "arrangements.json";
/// The v1 button grid, migrated to the library on first start.
pub const LEGACY_LAYOUT_FILE: &str = "layout.json";
pub const DEVICES_FILE: &str = "devices.json";
pub const SETTINGS_FILE: &str = "settings.json";

/// `%APPDATA%\RelayDeck`, or `RELAYDECK_DATA_DIR` if set (tests, dev).
pub fn data_dir() -> PathBuf {
    if let Some(dir) = std::env::var_os("RELAYDECK_DATA_DIR") {
        return PathBuf::from(dir);
    }
    let base = std::env::var_os("APPDATA").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."));
    base.join("RelayDeck")
}

/// `%LOCALAPPDATA%\RelayDeck\logs`.
pub fn logs_dir() -> PathBuf {
    let base = std::env::var_os("LOCALAPPDATA").map(PathBuf::from).unwrap_or_else(data_dir);
    base.join("RelayDeck").join("logs")
}

pub fn read_json<T: DeserializeOwned>(path: &Path) -> Option<T> {
    let text = std::fs::read_to_string(path).ok()?;
    match serde_json::from_str(&text) {
        Ok(v) => Some(v),
        Err(e) => {
            tracing::warn!("ignoring unreadable {}: {e}", path.display());
            None
        }
    }
}

/// Writes to a temporary file, then renames it over the target, so a crash
/// never leaves a half-written file.
pub fn write_json<T: Serialize>(path: &Path, value: &T) -> Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, serde_json::to_vec_pretty(value)?).with_context(|| format!("writing {}", tmp.display()))?;
    std::fs::rename(&tmp, path).with_context(|| format!("replacing {}", path.display()))?;
    Ok(())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Settings {
    pub server_id: Uuid,
    pub server_name: String,
    pub port: u16,
    #[serde(default)]
    pub obs: ObsSettings,
}

/// How to reach OBS. The password is DPAPI-protected, then base64.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ObsSettings {
    pub enabled: bool,
    pub host: String,
    pub port: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub protected_password: Option<String>,
}

impl Default for ObsSettings {
    fn default() -> Self {
        Self { enabled: false, host: "127.0.0.1".into(), port: OBS_DEFAULT_PORT, protected_password: None }
    }
}

impl ObsSettings {
    /// Stores `password`, protected; an empty one clears it.
    pub fn set_password(&mut self, password: &str) -> Result<()> {
        self.protected_password = if password.is_empty() {
            None
        } else {
            Some(B64.encode(relay_net::protect::protect(password.as_bytes())?))
        };
        Ok(())
    }

    pub fn password(&self) -> Option<String> {
        let sealed = B64.decode(self.protected_password.as_deref()?).ok()?;
        String::from_utf8(relay_net::protect::unprotect(&sealed).ok()?).ok()
    }

    pub fn config(&self) -> ObsConfig {
        ObsConfig { enabled: self.enabled, host: self.host.clone(), port: self.port, password: self.password() }
    }
}

impl Settings {
    pub fn load_or_create(dir: &Path) -> Result<Self> {
        let path = dir.join(SETTINGS_FILE);
        if let Some(s) = read_json(&path) {
            return Ok(s);
        }
        let s = Settings {
            server_id: Uuid::new_v4(),
            server_name: std::env::var("COMPUTERNAME").unwrap_or_else(|_| "My PC".into()),
            port: relay_net::DEFAULT_PORT,
            obs: ObsSettings::default(),
        };
        write_json(&path, &s)?;
        Ok(s)
    }
}

/// Every phone's arrangement, by device id.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArrangementsFile {
    /// Used for phones that have no arrangement yet, instead of placing every
    /// control automatically. Set when a v1 grid is migrated, so phones keep it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub template: Option<Arrangement>,
    #[serde(default)]
    pub devices: BTreeMap<Uuid, Arrangement>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LegacyLayout {
    rows: u8,
    cols: u8,
    buttons: Vec<LegacyButton>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LegacyButton {
    id: Uuid,
    row: u8,
    col: u8,
    label: String,
    color: String,
    action: Action,
}

/// Turns a v1 button grid into a library and an arrangement that places the
/// buttons where they were.
fn migrate(legacy: LegacyLayout) -> Option<(Library, Arrangement)> {
    let mut buttons = legacy.buttons;
    buttons.sort_by_key(|b| (b.row, b.col));
    let library = Library {
        version: 1,
        controls: buttons
            .iter()
            .map(|b| Control {
                id: b.id,
                label: b.label.clone(),
                color: b.color.clone(),
                kind: ControlKind::Button { action: b.action.clone() },
            })
            .collect(),
    };
    let template = Arrangement {
        version: 1,
        cols: legacy.cols.clamp(MIN_COLS, MAX_COLS),
        rows: legacy.rows.clamp(MIN_ROWS, MAX_ROWS),
        pages: vec![Page {
            widgets: buttons
                .iter()
                .map(|b| Widget { id: Uuid::new_v4(), control_id: b.id, col: b.col, row: b.row, width: 1, height: 1 })
                .collect(),
        }],
    };
    (library.validate().is_ok() && template.validate().is_ok()).then_some((library, template))
}

/// Saves the starter controls right away: phones refer to controls by id, so
/// the ids must not change on the next start.
fn save_starter(dir: &Path) -> Library {
    let library = Library::starter();
    if let Err(e) = write_json(&dir.join(LIBRARY_FILE), &library) {
        tracing::warn!("saving the starter controls: {e:#}");
    }
    library
}

/// Loads the library and the arrangements, migrating a v1 `layout.json` if
/// there is no library yet.
pub fn load_library(dir: &Path) -> (Library, ArrangementsFile) {
    let arrangements = read_json::<ArrangementsFile>(&dir.join(ARRANGEMENTS_FILE)).unwrap_or_default();
    match read_json::<Library>(&dir.join(LIBRARY_FILE)) {
        Some(l) if l.validate().is_ok() => return (l, arrangements),
        Some(_) => {
            tracing::warn!("saved library is invalid; starting from the starter controls");
            return (save_starter(dir), arrangements);
        }
        None => {}
    }
    let legacy_path = dir.join(LEGACY_LAYOUT_FILE);
    let Some((library, template)) = read_json::<LegacyLayout>(&legacy_path).and_then(migrate) else {
        return (save_starter(dir), arrangements);
    };
    let arrangements = ArrangementsFile { template: Some(template), devices: BTreeMap::new() };
    let saved = write_json(&dir.join(LIBRARY_FILE), &library)
        .and_then(|_| write_json(&dir.join(ARRANGEMENTS_FILE), &arrangements))
        .and_then(|_| Ok(std::fs::rename(&legacy_path, legacy_path.with_extension("v1.json"))?));
    match saved {
        Ok(()) => tracing::info!("migrated {} buttons from {LEGACY_LAYOUT_FILE}", library.controls.len()),
        Err(e) => tracing::warn!("migrating {LEGACY_LAYOUT_FILE}: {e:#}"),
    }
    (library, arrangements)
}

/// A paired phone. The secret is DPAPI-protected, then base64.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceRecord {
    pub id: Uuid,
    pub name: String,
    pub platform: String,
    pub paired_at: u64,
    #[serde(default)]
    pub last_seen: Option<u64>,
    pub protected_secret: String,
}

impl DeviceRecord {
    pub fn new(name: &str, platform: &str, secret: &[u8]) -> Result<Self> {
        Ok(Self {
            id: Uuid::new_v4(),
            name: name.to_string(),
            platform: platform.to_string(),
            paired_at: relay_model::now_millis(),
            last_seen: None,
            protected_secret: B64.encode(relay_net::protect::protect(secret)?),
        })
    }

    pub fn secret(&self) -> Option<Vec<u8>> {
        let sealed = B64.decode(&self.protected_secret).ok()?;
        relay_net::protect::unprotect(&sealed).ok()
    }

    pub fn info(&self, connected: bool) -> DeviceInfo {
        DeviceInfo {
            id: self.id,
            name: self.name.clone(),
            platform: self.platform.clone(),
            paired_at: self.paired_at,
            last_seen: self.last_seen,
            connected,
        }
    }
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DevicesFile {
    pub devices: Vec<DeviceRecord>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn obs_password_round_trip() {
        let mut obs = ObsSettings::default();
        assert_eq!(obs.config().password, None);
        obs.set_password("hunter2").unwrap();
        assert!(!obs.protected_password.as_deref().unwrap().contains("hunter2"));
        assert_eq!(obs.config().password.as_deref(), Some("hunter2"));
        obs.set_password("").unwrap();
        assert_eq!(obs.protected_password, None);
    }

    #[test]
    fn settings_without_obs_still_load() {
        let s: Settings = serde_json::from_str(
            r#"{"serverId":"11111111-2222-4333-8444-555555555555","serverName":"PC","port":47130}"#,
        )
        .unwrap();
        assert_eq!(s.obs, ObsSettings::default());
    }

    #[test]
    fn device_secret_round_trip() {
        let d = DeviceRecord::new("Phone", "android", &[7u8; 32]).unwrap();
        assert_eq!(d.secret().unwrap(), vec![7u8; 32]);
    }

    fn temp_dir() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("relaydeck-store-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn atomic_write_and_read() {
        let dir = temp_dir();
        let path = dir.join(LIBRARY_FILE);
        let library = Library::starter();
        write_json(&path, &library).unwrap();
        write_json(&path, &library).unwrap(); // replacing an existing file works
        assert_eq!(read_json::<Library>(&path).unwrap(), library);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn migrates_a_v1_layout() {
        let dir = temp_dir();
        let v1 = std::fs::read_to_string(format!("{}/../../../protocol/fixtures/layout_v1.json", env!("CARGO_MANIFEST_DIR"))).unwrap();
        std::fs::write(dir.join(LEGACY_LAYOUT_FILE), v1).unwrap();

        let (library, arrangements) = load_library(&dir);
        assert_eq!(library.controls.iter().map(|c| c.label.as_str()).collect::<Vec<_>>(), ["Task Manager", "Mute"]);
        let template = arrangements.template.clone().unwrap();
        assert_eq!((template.cols, template.rows), (3, 2));
        let mute = &template.pages[0].widgets[1];
        assert_eq!((mute.control_id, mute.col, mute.row), (library.controls[1].id, 2, 1));

        // The migration is saved, and the old file kept aside.
        assert!(!dir.join(LEGACY_LAYOUT_FILE).exists());
        assert!(dir.join("layout.v1.json").exists());
        assert_eq!(load_library(&dir), (library, arrangements));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn fresh_install_gets_the_starter_controls() {
        let dir = temp_dir();
        let (library, arrangements) = load_library(&dir);
        assert_eq!(library.controls.len(), 4);
        assert_eq!(arrangements, ArrangementsFile::default());
        assert_eq!(load_library(&dir).0, library, "the starter ids are kept");
        std::fs::remove_dir_all(dir).unwrap();
    }
}
