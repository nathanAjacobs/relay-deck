//! OBS Studio control through obs-websocket 5 (built into OBS 28 and later).
//!
//! One task keeps a WebSocket connection to OBS, reconnecting while OBS is
//! closed. It mirrors what the watched controls need (the program scene,
//! recording and streaming state, and the mute state of audio sources) from
//! OBS's events, and reports only the values that change. The rest of the
//! core talks to it through [`Obs`] and gets results through the event sink.

use base64::{engine::general_purpose::STANDARD as B64, Engine};
use futures_util::{SinkExt, StreamExt};
use relay_model::ipc::{ObsSource, ObsState, ObsStatus};
use relay_model::library::{OBS_ACTIVE, OBS_MUTE, OBS_VISIBLE};
use relay_model::wire::ControlValues;
pub use relay_model::SwitchMode;
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::sync::{mpsc as std_mpsc, Arc, Mutex};
use std::time::Duration;
use tokio::net::TcpStream;
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream};
use uuid::Uuid;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(3);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);
const RETRY: Duration = Duration::from_secs(3);
/// A wrong password will not start working by itself; retry rarely.
const RETRY_AFTER_AUTH: Duration = Duration::from_secs(30);
const ACTION_TIMEOUT: Duration = Duration::from_secs(3);
const RPC_VERSION: u32 = 1;
/// General, Scenes, Inputs, Outputs and SceneItems events.
const EVENT_SUBSCRIPTIONS: u32 = 1 | (1 << 2) | (1 << 3) | (1 << 6) | (1 << 7);
/// obs-websocket's close code for a wrong password.
const CLOSE_AUTH_FAILED: u16 = 4010;

type Ws = WebSocketStream<MaybeTlsStream<TcpStream>>;

/// How to reach OBS.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ObsConfig {
    pub enabled: bool,
    pub host: String,
    pub port: u16,
    pub password: Option<String>,
}

/// What to keep in sync, by control id.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ObsWatch {
    pub scenes: Vec<(Uuid, String)>,
    pub record: Vec<Uuid>,
    pub stream: Vec<Uuid>,
    pub mutes: Vec<(Uuid, String)>,
    /// (control, scene, source)
    pub visibility: Vec<(Uuid, String, String)>,
}

/// Something a phone asked OBS to do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ObsAction {
    SetScene(String),
    /// Starts, stops or toggles recording.
    Record(SwitchMode),
    /// Starts, stops or toggles streaming.
    Stream(SwitchMode),
    /// Mutes (`On`), unmutes or toggles an audio source.
    Mute(String, SwitchMode),
    /// Shows (`On`), hides or toggles a top-level source or group of a scene.
    Visibility { scene: String, source: String, mode: SwitchMode },
}

impl ObsAction {
    /// The request that does it, given what is known of OBS; `None` when
    /// there is nothing to do (starting what already runs, or stopping what
    /// does not).
    fn request(&self, s: &ObsData) -> Result<Option<(&'static str, Value)>, String> {
        let output = |active: bool, mode: SwitchMode, [toggle, start, stop]: [&'static str; 3]| match mode {
            SwitchMode::Toggle => Some((toggle, Value::Null)),
            SwitchMode::On => (!active).then_some((start, Value::Null)),
            SwitchMode::Off => active.then_some((stop, Value::Null)),
        };
        Ok(match self {
            ObsAction::SetScene(scene) => Some(("SetCurrentProgramScene", json!({ "sceneName": scene }))),
            ObsAction::Record(mode) => output(s.recording, *mode, ["ToggleRecord", "StartRecord", "StopRecord"]),
            ObsAction::Stream(mode) => output(s.streaming, *mode, ["ToggleStream", "StartStream", "StopStream"]),
            ObsAction::Mute(input, SwitchMode::Toggle) => Some(("ToggleInputMute", json!({ "inputName": input }))),
            ObsAction::Mute(input, mode) => {
                Some(("SetInputMute", json!({ "inputName": input, "inputMuted": *mode == SwitchMode::On })))
            }
            ObsAction::Visibility { scene, source, mode } => {
                let item = s
                    .item(scene, source)
                    .ok_or_else(|| format!("OBS has no source \"{source}\" in the scene \"{scene}\""))?;
                Some((
                    "SetSceneItemEnabled",
                    json!({ "sceneName": scene, "sceneItemId": item.id, "sceneItemEnabled": mode.apply(item.enabled) }),
                ))
            }
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum ObsEvent {
    /// Connection state, settings, scenes or audio sources changed.
    Status(ObsStatus),
    /// Values changed. When `available` turns true this carries every value
    /// known so far; when it turns false it carries none.
    Values { available: bool, values: ControlValues },
}

pub type Sink = Box<dyn FnMut(ObsEvent) + Send>;

#[derive(Debug, Default)]
struct Snapshot {
    status: ObsStatus,
    available: bool,
    values: ControlValues,
}

type Reply = std_mpsc::Sender<Result<(), String>>;

enum Command {
    Config(ObsConfig),
    Watch(ObsWatch),
    Action(ObsAction, Reply),
    Stop,
}

/// Handle to the connection task.
pub struct Obs {
    tx: mpsc::UnboundedSender<Command>,
    shared: Arc<Mutex<Snapshot>>,
}

impl Obs {
    /// Starts the connection task on the current Tokio runtime.
    pub fn start(config: ObsConfig, sink: Sink) -> Self {
        let shared = Arc::new(Mutex::new(Snapshot::default()));
        let (tx, rx) = mpsc::unbounded_channel();
        let mut worker = Worker {
            rx,
            config,
            watch: ObsWatch::default(),
            state: ObsData::default(),
            sent: None,
            last_status: None,
            shared: shared.clone(),
            sink,
        };
        worker.publish_status(None);
        tokio::spawn(worker.run());
        Self { tx, shared }
    }

    pub fn status(&self) -> ObsStatus {
        self.shared.lock().unwrap().status.clone()
    }

    /// Whether OBS is connected, and the current watched values.
    pub fn values(&self) -> (bool, ControlValues) {
        let s = self.shared.lock().unwrap();
        (s.available, s.values.clone())
    }

    pub fn available(&self) -> bool {
        self.shared.lock().unwrap().available
    }

    /// Reconnects with new settings (if they differ).
    pub fn set_config(&self, config: ObsConfig) {
        let _ = self.tx.send(Command::Config(config));
    }

    /// Replaces what is kept in sync (after the control library changed).
    pub fn set_watch(&self, watch: ObsWatch) {
        let _ = self.tx.send(Command::Watch(watch));
    }

    /// Asks OBS to do something and waits for its answer. Blocks: call it
    /// off the async runtime.
    pub fn run(&self, action: ObsAction) -> Result<(), String> {
        let (reply, result) = std_mpsc::channel();
        self.tx.send(Command::Action(action, reply)).map_err(|_| "OBS control stopped".to_string())?;
        result.recv_timeout(ACTION_TIMEOUT).map_err(|_| "OBS did not answer".to_string())?
    }

    pub fn shutdown(&self) {
        let _ = self.tx.send(Command::Stop);
    }
}

/// What the core knows about OBS while connected.
#[derive(Debug, Default)]
struct ObsData {
    scene: Option<String>,
    /// Top first, as OBS lists them.
    scenes: Vec<String>,
    /// Audio sources and whether each is muted. Sources without audio are left out.
    inputs: BTreeMap<String, bool>,
    recording: bool,
    streaming: bool,
    /// Each scene's top-level items, top first. Items inside groups are left out.
    items: BTreeMap<String, Vec<SceneItem>>,
}

#[derive(Debug, Clone)]
struct SceneItem {
    id: i64,
    source: String,
    group: bool,
    enabled: bool,
}

impl ObsData {
    /// The first item of `scene` showing `source`, as OBS itself resolves names.
    fn item(&self, scene: &str, source: &str) -> Option<&SceneItem> {
        self.items.get(scene)?.iter().find(|i| i.source == source)
    }

    fn item_mut(&mut self, scene: &str, id: i64) -> Option<&mut SceneItem> {
        self.items.get_mut(scene)?.iter_mut().find(|i| i.id == id)
    }
}

/// What a request's answer is for.
enum Pending {
    SceneList,
    SceneItems(String),
    InputList,
    InputMute(String),
    RecordStatus,
    StreamStatus,
    Action(Reply),
}

/// Why a session ended, or never started.
enum Ended {
    Stop,
    /// The settings changed: reconnect now.
    Reconfigured,
    Failed { state: ObsState, error: String },
}

struct Worker {
    rx: mpsc::UnboundedReceiver<Command>,
    config: ObsConfig,
    watch: ObsWatch,
    state: ObsData,
    /// The values phones have, while connected.
    sent: Option<ControlValues>,
    last_status: Option<ObsStatus>,
    shared: Arc<Mutex<Snapshot>>,
    sink: Sink,
}

impl Worker {
    async fn run(mut self) {
        let mut failure: Option<(ObsState, String)> = None;
        loop {
            self.publish_status(failure.clone());
            if !self.config.enabled {
                match self.idle(None).await {
                    Ended::Stop => return,
                    _ => continue,
                }
            }
            let ended = match connect(&self.config).await {
                Ok(ws) => self.session(ws).await,
                Err(e) => e,
            };
            self.disconnected();
            let delay = match ended {
                Ended::Stop => return,
                Ended::Reconfigured => {
                    failure = None;
                    continue;
                }
                Ended::Failed { state, error } => {
                    tracing::debug!("OBS: {error}");
                    let delay = if state == ObsState::AuthFailed { RETRY_AFTER_AUTH } else { RETRY };
                    failure = Some((state, error));
                    delay
                }
            };
            self.publish_status(failure.clone());
            match self.idle(Some(delay)).await {
                Ended::Stop => return,
                Ended::Reconfigured => failure = None,
                Ended::Failed { .. } => {}
            }
        }
    }

    /// Waits while not connected: until `delay` passes (forever if None) or
    /// the settings change. Answers actions with an error meanwhile.
    async fn idle(&mut self, delay: Option<Duration>) -> Ended {
        let sleep = tokio::time::sleep(delay.unwrap_or(Duration::from_secs(24 * 60 * 60)));
        tokio::pin!(sleep);
        loop {
            tokio::select! {
                _ = &mut sleep => return Ended::Failed { state: ObsState::Disconnected, error: String::new() },
                cmd = self.rx.recv() => match cmd {
                    None | Some(Command::Stop) => return Ended::Stop,
                    Some(Command::Config(c)) => {
                        let changed = c != self.config;
                        self.config = c;
                        if changed {
                            return Ended::Reconfigured;
                        }
                    }
                    Some(Command::Watch(w)) => self.watch = w,
                    Some(Command::Action(_, reply)) => {
                        let error = if self.config.enabled { "OBS is not connected" } else { "OBS control is turned off" };
                        let _ = reply.send(Err(error.into()));
                    }
                }
            }
        }
    }

    async fn session(&mut self, mut ws: Ws) -> Ended {
        tracing::info!("connected to OBS at {}:{}", self.config.host, self.config.port);
        let mut next_id = 0u64;
        let mut pending: HashMap<String, Pending> = HashMap::new();
        let mut out: Vec<(String, &'static str, Value, Pending)> = Vec::new();
        let mut queue = |out: &mut Vec<_>, kind: &'static str, data: Value, p: Pending| {
            next_id += 1;
            out.push((next_id.to_string(), kind, data, p));
        };
        queue(&mut out, "GetSceneList", Value::Null, Pending::SceneList);
        queue(&mut out, "GetInputList", Value::Null, Pending::InputList);
        queue(&mut out, "GetRecordStatus", Value::Null, Pending::RecordStatus);
        queue(&mut out, "GetStreamStatus", Value::Null, Pending::StreamStatus);
        self.sent = Some(BTreeMap::new());
        self.publish_status(None);
        self.publish_values(true);

        let result = loop {
            let mut send_failed = false;
            for (id, kind, data, p) in out.drain(..) {
                if !send_failed && ws.send(request(&id, kind, data)).await.is_err() {
                    send_failed = true;
                }
                pending.insert(id, p);
            }
            if send_failed {
                break failed(ObsState::Disconnected, "OBS closed the connection");
            }
            tokio::select! {
                msg = ws.next() => {
                    let text = match msg {
                        Some(Ok(Message::Text(t))) => t,
                        Some(Ok(Message::Close(frame))) => {
                            let reason = frame.map(|f| f.reason.to_string()).filter(|r| !r.is_empty());
                            break Ended::Failed { state: ObsState::Disconnected, error: reason.unwrap_or_else(|| "OBS closed the connection".into()) };
                        }
                        Some(Ok(_)) => continue,
                        Some(Err(e)) => break Ended::Failed { state: ObsState::Disconnected, error: e.to_string() },
                        None => break Ended::Failed { state: ObsState::Disconnected, error: "OBS closed the connection".into() },
                    };
                    let Ok(msg) = serde_json::from_str::<Value>(&text) else { continue };
                    let d = &msg["d"];
                    match msg["op"].as_u64() {
                        // Event
                        Some(5) => {
                            if d["eventType"] == "ExitStarted" {
                                break Ended::Failed { state: ObsState::Disconnected, error: "OBS is closing".into() };
                            }
                            for (kind, data, p) in self.on_event(d["eventType"].as_str().unwrap_or(""), &d["eventData"]) {
                                queue(&mut out, kind, data, p);
                            }
                        }
                        // RequestResponse
                        Some(7) => {
                            let Some(p) = d["requestId"].as_str().and_then(|id| pending.remove(id)) else { continue };
                            for (kind, data, p) in self.on_response(p, d) {
                                queue(&mut out, kind, data, p);
                            }
                        }
                        _ => continue,
                    }
                    self.publish_status(None);
                    self.publish_values(false);
                }
                cmd = self.rx.recv() => match cmd {
                    None | Some(Command::Stop) => {
                        let _ = ws.close(None).await;
                        break Ended::Stop;
                    }
                    Some(Command::Config(c)) => {
                        if c != self.config {
                            self.config = c;
                            let _ = ws.close(None).await;
                            break Ended::Reconfigured;
                        }
                    }
                    Some(Command::Watch(w)) => {
                        self.watch = w;
                        // Phones forget the values of changed controls: send them all again.
                        self.sent = Some(BTreeMap::new());
                        self.publish_values(false);
                    }
                    Some(Command::Action(action, reply)) => {
                        match action.request(&self.state) {
                            Ok(Some((kind, data))) => queue(&mut out, kind, data, Pending::Action(reply)),
                            Ok(None) => {
                                let _ = reply.send(Ok(()));
                            }
                            Err(e) => {
                                let _ = reply.send(Err(e));
                            }
                        }
                    }
                }
            }
        };
        for (_, p) in pending.drain() {
            if let Pending::Action(reply) = p {
                let _ = reply.send(Err("OBS closed the connection".into()));
            }
        }
        result
    }

    /// Applies an OBS event; returns requests to send.
    fn on_event(&mut self, kind: &str, data: &Value) -> Vec<(&'static str, Value, Pending)> {
        let name = |key: &str| data[key].as_str().map(str::to_string);
        let s = &mut self.state;
        match kind {
            "CurrentProgramSceneChanged" => s.scene = name("sceneName"),
            "SceneListChanged" => {
                s.scenes = scene_names(&data["scenes"]);
                return s.refresh_items();
            }
            "SceneCreated" | "SceneRemoved" | "SceneNameChanged" => {
                return vec![("GetSceneList", Value::Null, Pending::SceneList)];
            }
            // Items of groups report the group as their scene; only scenes' own items are kept.
            "SceneItemCreated" | "SceneItemRemoved" | "SceneItemListReindexed" => {
                if let Some(scene) = name("sceneName").filter(|n| s.items.contains_key(n)) {
                    return vec![items_request(scene)];
                }
            }
            "SceneItemEnableStateChanged" => {
                if let (Some(scene), Some(id), Some(on)) =
                    (name("sceneName"), data["sceneItemId"].as_i64(), data["sceneItemEnabled"].as_bool())
                {
                    if let Some(item) = s.item_mut(&scene, id) {
                        item.enabled = on;
                    }
                }
            }
            "InputCreated" => {
                if let Some(input) = name("inputName") {
                    return vec![("GetInputMute", json!({ "inputName": input }), Pending::InputMute(input))];
                }
            }
            "InputRemoved" => {
                if let Some(input) = name("inputName") {
                    s.inputs.remove(&input);
                }
            }
            "InputNameChanged" => {
                if let (Some(old), Some(new)) = (name("oldInputName"), name("inputName")) {
                    if let Some(muted) = s.inputs.remove(&old) {
                        s.inputs.insert(new.clone(), muted);
                    }
                    for item in s.items.values_mut().flatten().filter(|i| i.source == old) {
                        item.source = new.clone();
                    }
                }
            }
            "InputMuteStateChanged" => {
                if let (Some(input), Some(muted)) = (name("inputName"), data["inputMuted"].as_bool()) {
                    s.inputs.insert(input, muted);
                }
            }
            "RecordStateChanged" => s.recording = data["outputActive"].as_bool().unwrap_or(false),
            "StreamStateChanged" => s.streaming = data["outputActive"].as_bool().unwrap_or(false),
            _ => {}
        }
        vec![]
    }

    /// Applies a request's answer; returns requests to send.
    fn on_response(&mut self, pending: Pending, d: &Value) -> Vec<(&'static str, Value, Pending)> {
        let ok = d["requestStatus"]["result"].as_bool().unwrap_or(false);
        let data = &d["responseData"];
        let s = &mut self.state;
        match pending {
            Pending::Action(reply) => {
                let result = if ok {
                    Ok(())
                } else {
                    let status = &d["requestStatus"];
                    Err(status["comment"].as_str().map(str::to_string).unwrap_or_else(|| format!("OBS refused (code {})", status["code"])))
                };
                let _ = reply.send(result);
            }
            _ if !ok => {}
            Pending::SceneList => {
                s.scenes = scene_names(&data["scenes"]);
                if let Some(scene) = data["currentProgramSceneName"].as_str() {
                    s.scene = Some(scene.to_string());
                }
                return s.refresh_items();
            }
            Pending::SceneItems(scene) => {
                if !s.scenes.contains(&scene) {
                    return vec![];
                }
                let mut items: Vec<(i64, SceneItem)> = data["sceneItems"]
                    .as_array()
                    .map(|a| {
                        a.iter()
                            .filter_map(|i| {
                                let item = SceneItem {
                                    id: i["sceneItemId"].as_i64()?,
                                    source: i["sourceName"].as_str()?.to_string(),
                                    group: i["isGroup"].as_bool().unwrap_or(false),
                                    enabled: i["sceneItemEnabled"].as_bool().unwrap_or(false),
                                };
                                Some((i["sceneItemIndex"].as_i64().unwrap_or(0), item))
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                // OBS lists them bottom first.
                items.sort_by_key(|(index, _)| std::cmp::Reverse(*index));
                s.items.insert(scene, items.into_iter().map(|(_, i)| i).collect());
            }
            Pending::InputList => {
                let names: Vec<String> = data["inputs"]
                    .as_array()
                    .map(|a| a.iter().filter_map(|i| i["inputName"].as_str().map(str::to_string)).collect())
                    .unwrap_or_default();
                s.inputs.retain(|n, _| names.contains(n));
                // Only audio sources answer GetInputMute; the rest are left out.
                return names
                    .into_iter()
                    .map(|n| ("GetInputMute", json!({ "inputName": n }), Pending::InputMute(n)))
                    .collect();
            }
            Pending::InputMute(input) => {
                if let Some(muted) = data["inputMuted"].as_bool() {
                    s.inputs.insert(input, muted);
                }
            }
            Pending::RecordStatus => s.recording = data["outputActive"].as_bool().unwrap_or(false),
            Pending::StreamStatus => s.streaming = data["outputActive"].as_bool().unwrap_or(false),
        }
        vec![]
    }

    fn disconnected(&mut self) {
        self.state = ObsData::default();
        if self.sent.take().is_some() {
            tracing::info!("disconnected from OBS");
            {
                let mut shared = self.shared.lock().unwrap();
                shared.available = false;
                shared.values.clear();
            }
            (self.sink)(ObsEvent::Values { available: false, values: BTreeMap::new() });
        }
    }

    /// Reports the values that differ from what phones have.
    fn publish_values(&mut self, became_available: bool) {
        let Some(sent) = self.sent.as_mut() else { return };
        let current = values(&self.watch, &self.state);
        let mut changed: ControlValues = BTreeMap::new();
        for (id, vals) in &current {
            let before = sent.get(id);
            for (key, v) in vals {
                if before.and_then(|b| b.get(key)) != Some(v) {
                    changed.entry(*id).or_default().insert(key.clone(), *v);
                }
            }
        }
        *sent = current.clone();
        {
            let mut shared = self.shared.lock().unwrap();
            shared.available = true;
            shared.values = current;
        }
        if became_available || !changed.is_empty() {
            (self.sink)(ObsEvent::Values { available: true, values: changed });
        }
    }

    fn publish_status(&mut self, failure: Option<(ObsState, String)>) {
        let connected = self.sent.is_some();
        let c = &self.config;
        let (state, error) = match failure {
            _ if !c.enabled => (ObsState::Disabled, None),
            _ if connected => (ObsState::Connected, None),
            Some((state, error)) if !error.is_empty() => (state, Some(error)),
            Some((state, _)) => (state, None),
            None => (ObsState::Disconnected, None),
        };
        let status = ObsStatus {
            state,
            enabled: c.enabled,
            host: c.host.clone(),
            port: c.port,
            has_password: c.password.as_deref().is_some_and(|p| !p.is_empty()),
            error,
            scenes: if connected { self.state.scenes.clone() } else { vec![] },
            inputs: if connected { self.state.inputs.keys().cloned().collect() } else { vec![] },
            scene_sources: if connected {
                self.state
                    .items
                    .iter()
                    .map(|(scene, items)| {
                        let sources = items.iter().map(|i| ObsSource { name: i.source.clone(), group: i.group }).collect();
                        (scene.clone(), sources)
                    })
                    .collect()
            } else {
                BTreeMap::new()
            },
        };
        if self.last_status.as_ref() != Some(&status) {
            self.last_status = Some(status.clone());
            self.shared.lock().unwrap().status = status.clone();
            (self.sink)(ObsEvent::Status(status));
        }
    }
}

/// The values of every watched control OBS has reported on.
fn values(watch: &ObsWatch, s: &ObsData) -> ControlValues {
    let mut out: ControlValues = BTreeMap::new();
    let flag = |on: bool| if on { 1.0 } else { 0.0 };
    for (id, scene) in &watch.scenes {
        out.entry(*id).or_default().insert(OBS_ACTIVE.into(), flag(s.scene.as_deref() == Some(scene)));
    }
    for id in &watch.record {
        out.entry(*id).or_default().insert(OBS_ACTIVE.into(), flag(s.recording));
    }
    for id in &watch.stream {
        out.entry(*id).or_default().insert(OBS_ACTIVE.into(), flag(s.streaming));
    }
    for (id, input) in &watch.mutes {
        if let Some(muted) = s.inputs.get(input) {
            out.entry(*id).or_default().insert(OBS_MUTE.into(), flag(*muted));
        }
    }
    for (id, scene, source) in &watch.visibility {
        if let Some(item) = s.item(scene, source) {
            out.entry(*id).or_default().insert(OBS_VISIBLE.into(), flag(item.enabled));
        }
    }
    out
}

fn items_request(scene: String) -> (&'static str, Value, Pending) {
    ("GetSceneItemList", json!({ "sceneName": scene }), Pending::SceneItems(scene))
}

impl ObsData {
    /// After the scene list changed: forgets the items of scenes that are
    /// gone, and asks again for those of every scene (names may have moved).
    fn refresh_items(&mut self) -> Vec<(&'static str, Value, Pending)> {
        let scenes = &self.scenes;
        self.items.retain(|scene, _| scenes.contains(scene));
        self.scenes.iter().cloned().map(items_request).collect()
    }
}

/// Scene names, top first. OBS lists them bottom first.
fn scene_names(scenes: &Value) -> Vec<String> {
    let mut names: Vec<String> = scenes
        .as_array()
        .map(|a| a.iter().filter_map(|s| s["sceneName"].as_str().map(str::to_string)).collect())
        .unwrap_or_default();
    names.reverse();
    names
}

fn request(id: &str, kind: &str, data: Value) -> Message {
    let mut d = json!({ "requestType": kind, "requestId": id });
    if !data.is_null() {
        d["requestData"] = data;
    }
    Message::text(json!({ "op": 6, "d": d }).to_string())
}

/// obs-websocket's authentication string for a password and the server's salt and challenge.
pub fn auth_string(password: &str, salt: &str, challenge: &str) -> String {
    let sha = |s: &str| B64.encode(ring::digest::digest(&ring::digest::SHA256, s.as_bytes()));
    sha(&(sha(&format!("{password}{salt}")) + challenge))
}

fn failed(state: ObsState, error: impl Into<String>) -> Ended {
    Ended::Failed { state, error: error.into() }
}

/// Connects and identifies.
async fn connect(c: &ObsConfig) -> Result<Ws, Ended> {
    let host = if c.host.contains(':') { format!("[{}]", c.host) } else { c.host.clone() };
    let url = format!("ws://{host}:{}", c.port);
    let not_reachable = || failed(ObsState::Disconnected, format!("OBS is not reachable at {}:{}", c.host, c.port));
    let (mut ws, _) = match tokio::time::timeout(CONNECT_TIMEOUT, tokio_tungstenite::connect_async(url.as_str())).await {
        Ok(Ok(ws)) => ws,
        _ => return Err(not_reachable()),
    };

    let hello = next_json(&mut ws).await?;
    if hello["op"] != 0 {
        return Err(failed(ObsState::Disconnected, "that is not obs-websocket 5"));
    }
    let mut identify = json!({ "rpcVersion": RPC_VERSION, "eventSubscriptions": EVENT_SUBSCRIPTIONS });
    let auth = &hello["d"]["authentication"];
    if auth.is_object() {
        let Some(password) = c.password.as_deref().filter(|p| !p.is_empty()) else {
            let _ = ws.close(None).await;
            return Err(failed(ObsState::AuthFailed, "OBS needs a password"));
        };
        identify["authentication"] =
            json!(auth_string(password, auth["salt"].as_str().unwrap_or(""), auth["challenge"].as_str().unwrap_or("")));
    }
    if ws.send(Message::text(json!({ "op": 1, "d": identify }).to_string())).await.is_err() {
        return Err(not_reachable());
    }
    let identified = next_json(&mut ws).await?;
    if identified["op"] != 2 {
        return Err(failed(ObsState::Disconnected, "OBS did not accept the connection"));
    }
    Ok(ws)
}

/// The next JSON message during the handshake.
async fn next_json(ws: &mut Ws) -> Result<Value, Ended> {
    loop {
        let msg = tokio::time::timeout(HANDSHAKE_TIMEOUT, ws.next())
            .await
            .map_err(|_| failed(ObsState::Disconnected, "OBS did not answer"))?;
        match msg {
            Some(Ok(Message::Text(t))) => {
                return serde_json::from_str(&t).map_err(|_| failed(ObsState::Disconnected, "that is not obs-websocket 5"))
            }
            Some(Ok(Message::Close(Some(f)))) if f.code == CloseCode::from(CLOSE_AUTH_FAILED) => {
                return Err(failed(ObsState::AuthFailed, "OBS refused the password"))
            }
            Some(Ok(Message::Close(f))) => {
                let reason = f.map(|f| f.reason.to_string()).filter(|r| !r.is_empty());
                return Err(failed(ObsState::Disconnected, reason.unwrap_or_else(|| "OBS closed the connection".into())));
            }
            Some(Ok(_)) => continue,
            Some(Err(_)) | None => return Err(failed(ObsState::Disconnected, "OBS closed the connection")),
        }
    }
}

#[cfg(test)]
mod tests;
