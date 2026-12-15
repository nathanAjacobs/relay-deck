//! The core's state, shared by the network server (as its [`Host`]) and the
//! IPC server (as its [`Handler`]).

use anyhow::Result;
use relay_input::ActionExecutor;
use relay_model::arrangement::{DEFAULT_COLS, DEFAULT_ROWS};
use relay_model::ipc::{
    events, methods, DeviceInfo, IpcEvent, RemoveDeviceParams, RenameServerParams, SaveLibraryParams, ServerInfo,
    SetObsSettingsParams, StateSnapshot, TestButtonParams, TestMacroParams, WindowList,
};
use relay_model::library::{validate_macro, GAIN_MAX_DB, GAIN_MIN_DB, MACRO_RUNNING};
use relay_model::wire::ControlValues;
use relay_model::{keys, Arrangement, ControlKind, Library, MacroStep, VmParam};
use relay_net::{Host, NetConfig, NetEvent, NetHandle, PressError};
use relay_obs::{Obs, ObsAction, ObsEvent, ObsWatch, SwitchMode};
use relay_voicemeeter::{strip_params, Binding, Remote, VmEvent, Voicemeeter, Watch};
use serde::de::DeserializeOwned;
use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock, RwLock, Weak};
use std::time::Duration;
use tokio::sync::{broadcast, mpsc};
use uuid::Uuid;

use crate::store::{self, ArrangementsFile, DeviceRecord, DevicesFile, Settings};

pub struct App {
    dir: PathBuf,
    library: RwLock<Library>,
    arrangements: Mutex<ArrangementsFile>,
    devices: Mutex<Vec<DeviceRecord>>,
    settings: Mutex<Settings>,
    executor: Arc<dyn ActionExecutor>,
    vm: Voicemeeter,
    obs: Obs,
    net: OnceLock<NetHandle>,
    ipc_events: broadcast::Sender<IpcEvent>,
    /// Ids of the macros running now.
    running_macros: Mutex<HashSet<Uuid>>,
    /// This app, for work that outlives a call (a macro's later steps).
    me: Weak<App>,
}

/// What Voicemeeter must keep in sync for `library`.
fn watch_for(library: &Library) -> Watch {
    let mut watch = Watch::default();
    for c in &library.controls {
        match c.kind {
            ControlKind::VmGain { target, meter } => {
                watch.strips.push((c.id, target));
                if meter {
                    watch.meters.push((c.id, target));
                }
            }
            ControlKind::VmMute { target } => watch.values.push((c.id, Binding::new(target, VmParam::Mute))),
            ControlKind::VmMeter { target } => watch.meters.push((c.id, target)),
            _ => {}
        }
    }
    watch
}

/// What OBS must keep in sync for `library`.
fn obs_watch_for(library: &Library) -> ObsWatch {
    let mut watch = ObsWatch::default();
    for c in &library.controls {
        match &c.kind {
            ControlKind::ObsScene { scene } => watch.scenes.push((c.id, scene.clone())),
            ControlKind::ObsRecord => watch.record.push(c.id),
            ControlKind::ObsStream => watch.stream.push(c.id),
            ControlKind::ObsMute { input } => watch.mutes.push((c.id, input.clone())),
            ControlKind::ObsVisibility { scene, source } => watch.visibility.push((c.id, scene.clone(), source.clone())),
            _ => {}
        }
    }
    watch
}

impl App {
    /// Loads state from `dir`, starts Voicemeeter polling (when `audio` is
    /// given), connects to OBS (when the settings say so) and starts the
    /// network server.
    pub async fn start(
        dir: PathBuf,
        executor: Arc<dyn ActionExecutor>,
        audio: Option<Box<dyn Remote>>,
        advertise: bool,
    ) -> Result<Arc<Self>> {
        std::fs::create_dir_all(&dir)?;
        let settings = Settings::load_or_create(&dir)?;
        let identity = relay_net::Identity::load_or_create(&dir)?;
        let devices = store::read_json::<DevicesFile>(&dir.join(store::DEVICES_FILE)).unwrap_or_default().devices;
        let (library, mut arrangements) = store::load_library(&dir);
        // Drop arrangements of phones that were unpaired while the core was not running.
        arrangements.devices.retain(|id, _| devices.iter().any(|d| d.id == *id));

        let (vm_tx, mut vm_rx) = mpsc::unbounded_channel();
        let vm = Voicemeeter::start(audio, Box::new(move |e| {
            let _ = vm_tx.send(e);
        }));
        vm.set_watch(watch_for(&library));

        let (obs_tx, mut obs_rx) = mpsc::unbounded_channel();
        let obs = Obs::start(settings.obs.config(), Box::new(move |e| {
            let _ = obs_tx.send(e);
        }));
        obs.set_watch(obs_watch_for(&library));

        let app = Arc::new_cyclic(|me| Self {
            running_macros: Mutex::default(),
            me: me.clone(),
            library: RwLock::new(library),
            arrangements: Mutex::new(arrangements),
            devices: Mutex::new(devices),
            settings: Mutex::new(settings.clone()),
            executor,
            vm,
            obs,
            net: OnceLock::new(),
            ipc_events: broadcast::channel(64).0,
            dir,
        });

        let mut config = NetConfig {
            port: settings.port,
            server_id: settings.server_id,
            server_name: settings.server_name.clone(),
            advertise,
        };
        let net = match NetHandle::start(config.clone(), identity.clone(), app.clone()).await {
            Ok(n) => n,
            Err(e) if config.port != 0 => {
                tracing::warn!("{e:#}; falling back to a random port (phones will find it over mDNS)");
                config.port = 0;
                NetHandle::start(config, identity, app.clone()).await?
            }
            Err(e) => return Err(e),
        };
        tracing::info!("listening for phones on port {} (certificate {})", net.port(), net.thumbprint());
        let _ = app.net.set(net.clone());

        // Forward network events to GUI clients.
        let forward = app.clone();
        let mut rx = net.subscribe();
        tokio::spawn(async move {
            loop {
                match rx.recv().await {
                    Ok(event) => forward.on_net_event(event),
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
        });

        // Forward Voicemeeter changes to phones and GUI clients.
        let forward = app.clone();
        tokio::spawn(async move {
            while let Some(event) = vm_rx.recv().await {
                match event {
                    VmEvent::Status(status) => forward.emit(events::AUDIO_CHANGED, json!(status)),
                    VmEvent::Values { available, values } => {
                        forward.net().push_control_state(available, forward.obs.available(), &values)
                    }
                    VmEvent::Meters(levels) => forward.net().push_meters(&levels),
                }
            }
        });

        // Forward OBS changes to phones and GUI clients.
        let forward = app.clone();
        tokio::spawn(async move {
            while let Some(event) = obs_rx.recv().await {
                match event {
                    ObsEvent::Status(status) => forward.emit(events::OBS_CHANGED, json!(status)),
                    ObsEvent::Values { available, values } => {
                        forward.net().push_control_state(forward.vm.values().0, available, &values)
                    }
                }
            }
        });
        Ok(app)
    }

    pub fn net(&self) -> &NetHandle {
        self.net.get().expect("network started")
    }

    pub fn ipc_events(&self) -> broadcast::Sender<IpcEvent> {
        self.ipc_events.clone()
    }

    /// Tells connected GUIs that the user quit Relay Deck, so they exit too
    /// instead of starting the core again.
    pub fn announce_quit(&self) {
        self.emit(events::SHUTTING_DOWN, Value::Null);
    }

    pub fn shutdown(&self) {
        if let Some(net) = self.net.get() {
            net.shutdown();
        }
        self.vm.shutdown();
        self.obs.shutdown();
    }

    fn emit(&self, event: &str, data: Value) {
        let _ = self.ipc_events.send(IpcEvent { event: event.to_string(), data });
    }

    fn on_net_event(&self, event: NetEvent) {
        match event {
            NetEvent::PairingCompleted { device_id, name } => {
                self.emit(events::PAIRING_COMPLETED, json!({ "deviceId": device_id, "name": name }));
                self.emit_devices();
            }
            NetEvent::PairingClosed => self.emit(events::PAIRING_CLOSED, Value::Null),
            NetEvent::DeviceConnected(_) | NetEvent::DeviceDisconnected(_) => self.emit_devices(),
        }
    }

    fn device_infos(&self) -> Vec<DeviceInfo> {
        let connected = self.net.get().map(|n| n.connected_devices()).unwrap_or_default();
        self.devices.lock().unwrap().iter().map(|d| d.info(connected.contains(&d.id))).collect()
    }

    fn emit_devices(&self) {
        self.emit(events::DEVICES_CHANGED, json!({ "devices": self.device_infos() }));
    }

    fn save_devices(&self, devices: &[DeviceRecord]) -> Result<()> {
        store::write_json(&self.dir.join(store::DEVICES_FILE), &DevicesFile { devices: devices.to_vec() })
    }

    fn save_arrangements(&self, arrangements: &ArrangementsFile) -> Result<(), String> {
        store::write_json(&self.dir.join(store::ARRANGEMENTS_FILE), arrangements).map_err(|e| format!("{e:#}"))
    }

    fn server_info(&self) -> ServerInfo {
        let s = self.settings.lock().unwrap();
        let net = self.net();
        ServerInfo { id: s.server_id, name: s.server_name.clone(), port: net.port(), thumbprint: net.thumbprint().to_string() }
    }

    pub fn snapshot(&self) -> StateSnapshot {
        StateSnapshot {
            library: self.library.read().unwrap().clone(),
            devices: self.device_infos(),
            server: self.server_info(),
            pairing: self.net().pairing_info(),
            audio: self.vm.status(),
            obs: self.obs.status(),
        }
    }

    /// Validates and stores a new library, assigning the next version, and
    /// pushes it to every connected phone. Widgets of deleted controls are
    /// removed from every arrangement.
    pub fn save_library(&self, mut library: Library) -> Result<Library, String> {
        library.validate().map_err(|e| e.to_string())?;
        {
            let mut current = self.library.write().unwrap();
            library.version = current.version + 1;
            store::write_json(&self.dir.join(store::LIBRARY_FILE), &library).map_err(|e| format!("{e:#}"))?;
            *current = library.clone();
        }
        // Phones forget the values of changed controls when the library
        // arrives, so it must go out before Voicemeeter reports new ones.
        self.net().push_library(&library);
        self.vm.set_watch(watch_for(&library));
        self.obs.set_watch(obs_watch_for(&library));

        let ids = library.ids();
        let mut pruned = Vec::new();
        {
            let mut arrangements = self.arrangements.lock().unwrap();
            let mut changed = arrangements.template.as_mut().is_some_and(|t| t.retain_controls(&ids));
            for (device, a) in arrangements.devices.iter_mut() {
                if a.retain_controls(&ids) {
                    a.version += 1;
                    pruned.push((*device, a.clone()));
                    changed = true;
                }
            }
            if changed {
                if let Err(e) = self.save_arrangements(&arrangements) {
                    tracing::warn!("saving arrangements: {e}");
                }
            }
        }
        for (device, a) in pruned {
            self.net().push_arrangement(device, &a);
        }

        self.emit(events::LIBRARY_CHANGED, json!({ "library": library }));
        Ok(library)
    }

    /// Runs one macro step. Blocks: call it off the async runtime.
    fn run_step(&self, step: &MacroStep) -> Result<(), String> {
        match step {
            MacroStep::Action { action } => self.executor.execute(action).map_err(|e| e.to_string()),
            MacroStep::Delay { ms } => {
                std::thread::sleep(Duration::from_millis(u64::from(*ms)));
                Ok(())
            }
            MacroStep::ObsScene { scene } => self.obs.run(ObsAction::SetScene(scene.clone())),
            MacroStep::ObsRecord { mode } => self.obs.run(ObsAction::Record(*mode)),
            MacroStep::ObsStream { mode } => self.obs.run(ObsAction::Stream(*mode)),
            MacroStep::ObsMute { input, mode } => self.obs.run(ObsAction::Mute(input.clone(), *mode)),
            MacroStep::ObsVisibility { scene, source, mode } => {
                self.obs.run(ObsAction::Visibility { scene: scene.clone(), source: source.clone(), mode: *mode })
            }
            MacroStep::VmMute { target, mode } => self.vm.switch(Binding::new(*target, VmParam::Mute), *mode),
        }
    }

    /// Runs `steps` in order and stops at the first that fails. `first` is
    /// the number of the first one, for the error.
    fn run_steps(&self, steps: &[MacroStep], first: usize) -> Result<(), String> {
        for (i, step) in steps.iter().enumerate() {
            self.run_step(step).map_err(|e| format!("step {} failed: {e}", first + i))?;
        }
        Ok(())
    }

    /// Runs a macro control. The steps before its first wait run now, so
    /// their error reaches the phone; the rest run in the background, while
    /// the control's `running` value is 1. A macro that is still running
    /// cannot be started again.
    fn press_macro(&self, id: Uuid, steps: Vec<MacroStep>) -> Result<(), PressError> {
        if !self.running_macros.lock().unwrap().insert(id) {
            return Err(PressError::Failed("it is still running".into()));
        }
        let now = steps.iter().position(|s| matches!(s, MacroStep::Delay { .. })).unwrap_or(steps.len());
        let result = self.run_steps(&steps[..now], 1);
        let app = self.me.upgrade();
        let (Ok(()), true, Some(app)) = (&result, now < steps.len(), app) else {
            self.running_macros.lock().unwrap().remove(&id);
            return result.map_err(PressError::Failed);
        };
        self.push_macro_running(id, true);
        let spawned = std::thread::Builder::new().name("macro".into()).spawn(move || {
            if let Err(e) = app.run_steps(&steps[now..], now + 1) {
                tracing::warn!("macro {id}: {e}");
            }
            app.running_macros.lock().unwrap().remove(&id);
            app.push_macro_running(id, false);
        });
        if let Err(e) = spawned {
            self.running_macros.lock().unwrap().remove(&id);
            self.push_macro_running(id, false);
            return Err(PressError::Failed(e.to_string()));
        }
        Ok(())
    }

    fn push_macro_running(&self, id: Uuid, running: bool) {
        let mut values = ControlValues::new();
        values.entry(id).or_default().insert(MACRO_RUNNING.into(), if running { 1.0 } else { 0.0 });
        self.net().push_control_state(self.vm.values().0, self.obs.available(), &values);
    }

    pub fn remove_device(&self, device_id: Uuid) -> Result<(), String> {
        {
            let mut devices = self.devices.lock().unwrap();
            let before = devices.len();
            devices.retain(|d| d.id != device_id);
            if devices.len() == before {
                return Err("no such device".into());
            }
            self.save_devices(&devices).map_err(|e| format!("{e:#}"))?;
        }
        {
            let mut arrangements = self.arrangements.lock().unwrap();
            if arrangements.devices.remove(&device_id).is_some() {
                if let Err(e) = self.save_arrangements(&arrangements) {
                    tracing::warn!("saving arrangements: {e}");
                }
            }
        }
        self.net().disconnect_device(device_id);
        self.emit_devices();
        Ok(())
    }

    fn rename_server(&self, name: &str) -> Result<(), String> {
        let name = name.trim();
        if name.is_empty() || name.chars().count() > 64 {
            return Err("the name must be 1 to 64 characters".into());
        }
        {
            let mut s = self.settings.lock().unwrap();
            s.server_name = name.to_string();
            store::write_json(&self.dir.join(store::SETTINGS_FILE), &*s).map_err(|e| format!("{e:#}"))?;
        }
        self.net().set_server_name(name);
        self.emit(events::SERVER_CHANGED, json!(self.server_info()));
        Ok(())
    }

    /// Saves new OBS settings and reconnects with them. The status follows as `obsChanged`.
    fn set_obs_settings(&self, p: SetObsSettingsParams) -> Result<(), String> {
        let host = p.host.trim();
        if host.is_empty() || host.len() > 253 || host.contains(['/', ' ']) {
            return Err("enter a host name or IP address, such as 127.0.0.1".into());
        }
        if p.port == 0 {
            return Err("the port must be 1 to 65535".into());
        }
        let config = {
            let mut s = self.settings.lock().unwrap();
            let mut obs = s.obs.clone();
            obs.enabled = p.enabled;
            obs.host = host.to_string();
            obs.port = p.port;
            if let Some(password) = &p.password {
                obs.set_password(password).map_err(|e| format!("{e:#}"))?;
            }
            let previous = std::mem::replace(&mut s.obs, obs);
            if let Err(e) = store::write_json(&self.dir.join(store::SETTINGS_FILE), &*s) {
                s.obs = previous;
                return Err(format!("{e:#}"));
            }
            s.obs.config()
        };
        self.obs.set_config(config);
        Ok(())
    }
}

fn params<T: DeserializeOwned>(v: Value) -> Result<T, String> {
    serde_json::from_value(v).map_err(|e| format!("invalid params: {e}"))
}

impl relay_ipc::Handler for App {
    async fn handle(&self, method: String, p: Value) -> Result<Value, String> {
        match method.as_str() {
            methods::GET_STATE => Ok(json!(self.snapshot())),
            methods::GET_SUPPORTED_KEYS => Ok(json!({ "keys": keys::all().collect::<Vec<_>>() })),
            methods::SAVE_LIBRARY => {
                let SaveLibraryParams { library } = params(p)?;
                Ok(json!({ "library": self.save_library(library)? }))
            }
            methods::TEST_BUTTON => {
                let TestButtonParams { action } = params(p)?;
                let executor = self.executor.clone();
                tokio::task::spawn_blocking(move || executor.execute(&action))
                    .await
                    .map_err(|e| e.to_string())?
                    .map_err(|e| e.to_string())?;
                Ok(Value::Null)
            }
            methods::TEST_MACRO => {
                let TestMacroParams { steps } = params(p)?;
                validate_macro("the macro", &steps).map_err(|e| e.to_string())?;
                let app = self.me.upgrade().ok_or("the core is shutting down")?;
                tokio::task::spawn_blocking(move || app.run_steps(&steps, 1)).await.map_err(|e| e.to_string())??;
                Ok(Value::Null)
            }
            methods::LIST_WINDOWS => {
                let windows = tokio::task::spawn_blocking(relay_input::list_windows).await.map_err(|e| e.to_string())?;
                Ok(json!(WindowList { windows }))
            }
            methods::START_PAIRING => Ok(json!(self.net().open_pairing())),
            methods::CANCEL_PAIRING => {
                self.net().close_pairing();
                Ok(Value::Null)
            }
            methods::REMOVE_DEVICE => {
                let RemoveDeviceParams { device_id } = params(p)?;
                self.remove_device(device_id)?;
                Ok(Value::Null)
            }
            methods::RENAME_SERVER => {
                let RenameServerParams { name } = params(p)?;
                self.rename_server(&name)?;
                Ok(Value::Null)
            }
            methods::SET_OBS_SETTINGS => {
                self.set_obs_settings(params(p)?)?;
                Ok(Value::Null)
            }
            other => Err(format!("unknown method \"{other}\"")),
        }
    }
}

impl Host for App {
    fn library(&self) -> Library {
        self.library.read().unwrap().clone()
    }

    fn arrangement(&self, device_id: Uuid) -> Arrangement {
        let mut arrangements = self.arrangements.lock().unwrap();
        if let Some(a) = arrangements.devices.get(&device_id) {
            return a.clone();
        }
        let library = self.library.read().unwrap();
        let mut a = match &arrangements.template {
            Some(t) => {
                let mut t = t.clone();
                t.retain_controls(&library.ids());
                t
            }
            None => Arrangement::auto(&library, DEFAULT_COLS, DEFAULT_ROWS),
        };
        a.version = 1;
        arrangements.devices.insert(device_id, a.clone());
        if let Err(e) = self.save_arrangements(&arrangements) {
            tracing::warn!("saving arrangements: {e}");
        }
        a
    }

    fn save_arrangement(&self, device_id: Uuid, mut arrangement: Arrangement) -> Result<Arrangement, String> {
        arrangement.validate().map_err(|e| e.to_string())?;
        arrangement.retain_controls(&self.library.read().unwrap().ids());
        let mut arrangements = self.arrangements.lock().unwrap();
        let previous = arrangements.devices.get(&device_id).map_or(0, |a| a.version);
        arrangement.version = previous + 1;
        let old = arrangements.devices.insert(device_id, arrangement.clone());
        if let Err(e) = self.save_arrangements(&arrangements) {
            match old {
                Some(old) => arrangements.devices.insert(device_id, old),
                None => arrangements.devices.remove(&device_id),
            };
            return Err(e);
        }
        Ok(arrangement)
    }

    fn press(&self, control_id: Uuid, library_version: u64, param: Option<&str>) -> Result<(), PressError> {
        let kind = {
            let library = self.library.read().unwrap();
            if library.version != library_version {
                return Err(PressError::StaleLibrary);
            }
            library.control(control_id).ok_or(PressError::UnknownControl)?.kind.clone()
        };
        match (kind, param) {
            (ControlKind::Button { action }, None) => {
                self.executor.execute(&action).map_err(|e| PressError::Failed(e.to_string()))
            }
            (ControlKind::VmMute { target }, None | Some("mute")) => {
                self.vm.toggle(Binding::new(target, VmParam::Mute)).map_err(PressError::Failed)
            }
            // A channel strip's buttons: only those its edition shows.
            (ControlKind::VmGain { target, .. }, Some(key)) => {
                let param = VmParam::parse(key).filter(VmParam::is_toggle).ok_or(PressError::NotPressable)?;
                let edition = self.vm.status().edition.ok_or_else(|| PressError::Failed("Voicemeeter is not running".into()))?;
                if !strip_params(edition, target).contains(&param) {
                    return Err(PressError::NotPressable);
                }
                self.vm.toggle(Binding::new(target, param)).map_err(PressError::Failed)
            }
            (ControlKind::ObsScene { scene }, None) => self.obs.run(ObsAction::SetScene(scene)).map_err(PressError::Failed),
            (ControlKind::ObsRecord, None) => self.obs.run(ObsAction::Record(SwitchMode::Toggle)).map_err(PressError::Failed),
            (ControlKind::ObsStream, None) => self.obs.run(ObsAction::Stream(SwitchMode::Toggle)).map_err(PressError::Failed),
            (ControlKind::ObsMute { input }, None | Some("mute")) => {
                self.obs.run(ObsAction::Mute(input, SwitchMode::Toggle)).map_err(PressError::Failed)
            }
            (ControlKind::ObsVisibility { scene, source }, None | Some("visible")) => self
                .obs
                .run(ObsAction::Visibility { scene, source, mode: SwitchMode::Toggle })
                .map_err(PressError::Failed),
            (ControlKind::Macro { steps }, None) => self.press_macro(control_id, steps),
            _ => Err(PressError::NotPressable),
        }
    }

    fn set_value(&self, control_id: Uuid, value: f64) {
        let library = self.library.read().unwrap();
        if let Some(ControlKind::VmGain { target, .. }) = library.control(control_id).map(|c| &c.kind) {
            self.vm.set(Binding::new(*target, VmParam::Gain), value.clamp(GAIN_MIN_DB, GAIN_MAX_DB) as f32);
        }
    }

    fn control_state(&self) -> (bool, bool, ControlValues) {
        let (available, mut values) = self.vm.values();
        let (obs_available, obs_values) = self.obs.values();
        values.extend(obs_values);
        for id in self.running_macros.lock().unwrap().iter() {
            values.entry(*id).or_default().insert(MACRO_RUNNING.into(), 1.0);
        }
        (available, obs_available, values)
    }

    fn meter_demand(&self, control_ids: HashSet<Uuid>) {
        self.vm.set_meter_demand(control_ids);
    }

    fn device_secret(&self, device_id: Uuid) -> Option<Vec<u8>> {
        self.devices.lock().unwrap().iter().find(|d| d.id == device_id)?.secret()
    }

    fn register_device(&self, name: &str, platform: &str) -> Result<(Uuid, Vec<u8>)> {
        let secret = relay_net::crypto::random_bytes::<{ relay_net::crypto::SECRET_SIZE }>().to_vec();
        let record = DeviceRecord::new(name, platform, &secret)?;
        let id = record.id;
        let mut devices = self.devices.lock().unwrap();
        devices.push(record);
        if let Err(e) = self.save_devices(&devices) {
            devices.pop();
            return Err(e);
        }
        Ok((id, secret))
    }

    fn device_seen(&self, device_id: Uuid) {
        let mut devices = self.devices.lock().unwrap();
        if let Some(d) = devices.iter_mut().find(|d| d.id == device_id) {
            d.last_seen = Some(relay_model::now_millis());
            if let Err(e) = self.save_devices(&devices) {
                tracing::warn!("saving devices: {e:#}");
            }
        }
    }
}
