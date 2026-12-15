//! Voicemeeter control through its remote API (`VoicemeeterRemote64.dll`).
//!
//! The API has no change notifications, so a dedicated thread polls it: about
//! every 20 ms it asks whether any parameter changed (that includes changes made
//! in the Voicemeeter window), re-reads the watched parameters when one did, and
//! reports only the values that differ. Slider moves from phones are coalesced
//! so each parameter is written at most once per poll.
//!
//! All DLL calls happen on that one thread. The rest of the core talks to it
//! through [`Voicemeeter`], and gets results through the event sink.

use relay_model::ipc::{AudioChannel, AudioState, AudioStatus, VmEdition};
use relay_model::wire::ControlValues;
use relay_model::{SwitchMode, VmChannelKind, VmParam, VmTarget};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::{mpsc, Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use uuid::Uuid;

#[cfg(windows)]
mod dll;
#[cfg(windows)]
pub use dll::{DllRemote, LoadError};

const TICK: Duration = Duration::from_millis(20);
const PROBE_EVERY: Duration = Duration::from_secs(1);
const LOGIN_RETRY: Duration = Duration::from_secs(5);
const LABELS_EVERY: Duration = Duration::from_secs(2);
const METERS_EVERY: Duration = Duration::from_millis(50);
const TOGGLE_TIMEOUT: Duration = Duration::from_secs(2);
/// Meter floor: anything quieter reads as this.
pub const METER_FLOOR_DB: f64 = -60.0;

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum RemoteError {
    #[error("Voicemeeter is not running")]
    NotRunning,
    #[error("unknown Voicemeeter parameter")]
    UnknownParam,
    #[error("the Voicemeeter API returned {0}")]
    Code(i32),
}

/// Which levels `get_level` reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LevelKind {
    /// Input strips, after the fader and mute.
    PostMuteInput,
    /// Output buses.
    Output,
}

/// The Voicemeeter remote API. [`DllRemote`] is the real one; tests use fakes.
pub trait Remote: Send {
    /// Logs in. Succeeds whether or not Voicemeeter itself is running.
    fn login(&mut self) -> Result<(), RemoteError>;
    fn logout(&mut self);
    /// The running edition, or [`RemoteError::NotRunning`].
    fn edition(&mut self) -> Result<VmEdition, RemoteError>;
    /// Whether any parameter changed since the last call. Must be called
    /// before reading parameters, which are served from a cache it refreshes.
    fn is_dirty(&mut self) -> Result<bool, RemoteError>;
    fn get_float(&mut self, param: &str) -> Result<f32, RemoteError>;
    fn get_string(&mut self, param: &str) -> Result<String, RemoteError>;
    fn set_float(&mut self, param: &str, value: f32) -> Result<(), RemoteError>;
    /// Linear amplitude of one channel (1.0 = 0 dBFS).
    fn get_level(&mut self, kind: LevelKind, channel: u32) -> Result<f32, RemoteError>;
}

/// A Voicemeeter parameter a control reads and writes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Binding {
    pub target: VmTarget,
    pub param: VmParam,
}

impl Binding {
    pub fn new(target: VmTarget, param: VmParam) -> Self {
        Self { target, param }
    }

    /// The API name, e.g. `Strip[0].Gain`.
    pub fn name(&self) -> String {
        self.target.param(&self.param.vm_name())
    }

    /// Rounds a raw value the way it is reported: gain to 0.1 dB, buttons to 0 or 1.
    fn normalize(&self, raw: f32) -> f64 {
        if self.param == VmParam::Gain {
            (f64::from(raw) * 10.0).round() / 10.0
        } else if raw >= 0.5 {
            1.0
        } else {
            0.0
        }
    }
}

/// What to keep in sync, by control id.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Watch {
    /// Single parameters (a mute toggle).
    pub values: Vec<(Uuid, Binding)>,
    /// Whole channel strips: every parameter [`strip_params`] gives for the
    /// running edition.
    pub strips: Vec<(Uuid, VmTarget)>,
    pub meters: Vec<(Uuid, VmTarget)>,
}

/// The parameters a channel strip control shows for a strip or bus, as the
/// edition offers them: gain and mute; solo for strips; mono for hardware
/// strips and buses (virtual strips have none); and a strip's routing to each bus.
pub fn strip_params(edition: VmEdition, target: VmTarget) -> Vec<VmParam> {
    let i = target.index;
    let mut params = vec![VmParam::Gain, VmParam::Mute];
    match target.kind {
        VmChannelKind::Strip => {
            let (hw, virt) = edition.strips();
            if i >= hw + virt {
                return vec![];
            }
            params.push(VmParam::Solo);
            if i < hw {
                params.push(VmParam::Mono);
            }
            let (a, b) = edition.buses();
            params.extend((1..=a).map(VmParam::A));
            params.extend((1..=b).map(VmParam::B));
        }
        VmChannelKind::Bus => {
            let (a, b) = edition.buses();
            if i >= a + b {
                return vec![];
            }
            params.push(VmParam::Mono);
        }
    }
    params
}

#[derive(Debug, Clone, PartialEq)]
pub enum VmEvent {
    /// Connection state, edition or strip and bus labels changed.
    Status(AudioStatus),
    /// Values changed. When `available` turns true this carries every value;
    /// when it turns false it carries none.
    Values { available: bool, values: ControlValues },
    /// Levels of demanded meters that changed noticeably, in dB (left, right).
    Meters(BTreeMap<Uuid, Vec<f64>>),
}

pub type Sink = Box<dyn FnMut(VmEvent) + Send>;

#[derive(Debug, Default)]
struct Snapshot {
    status: AudioStatus,
    values: ControlValues,
}

enum Command {
    Watch(Watch),
    MeterDemand(HashSet<Uuid>),
    Set(Binding, f32),
    Switch(Binding, SwitchMode, mpsc::Sender<Result<(), String>>),
    Stop,
}

/// Handle to the polling thread. Dropping it stops the thread and logs out.
pub struct Voicemeeter {
    tx: mpsc::Sender<Command>,
    shared: Arc<Mutex<Snapshot>>,
    thread: Mutex<Option<JoinHandle<()>>>,
}

impl Voicemeeter {
    /// Starts polling. With `remote` = None (the DLL was not found) it only
    /// reports [`AudioState::NotInstalled`].
    pub fn start(remote: Option<Box<dyn Remote>>, sink: Sink) -> Self {
        let state = if remote.is_some() { AudioState::NotRunning } else { AudioState::NotInstalled };
        let shared = Arc::new(Mutex::new(Snapshot { status: offline_status(state), values: BTreeMap::new() }));
        let (tx, rx) = mpsc::channel();
        let worker = Worker {
            remote,
            logged_in: false,
            last_login: None,
            edition: None,
            watch: Watch::default(),
            watched: Vec::new(),
            demand: HashSet::new(),
            values: BTreeMap::new(),
            levels: HashMap::new(),
            pending: Vec::new(),
            last_probe: None,
            last_labels: Instant::now(),
            last_meters: Instant::now(),
            status: offline_status(state),
            shared: shared.clone(),
            sink,
        };
        let thread = std::thread::Builder::new()
            .name("voicemeeter".into())
            .spawn(move || worker.run(rx))
            .expect("spawn voicemeeter thread");
        Self { tx, shared, thread: Mutex::new(Some(thread)) }
    }

    pub fn status(&self) -> AudioStatus {
        self.shared.lock().unwrap().status.clone()
    }

    /// Whether Voicemeeter is connected, and the current watched values.
    pub fn values(&self) -> (bool, ControlValues) {
        let s = self.shared.lock().unwrap();
        (s.status.state == AudioState::Connected, s.values.clone())
    }

    /// Replaces what is kept in sync (after the control library changed).
    pub fn set_watch(&self, watch: Watch) {
        let _ = self.tx.send(Command::Watch(watch));
    }

    /// The meter control ids some phone has on screen. Levels are only read for these.
    pub fn set_meter_demand(&self, ids: HashSet<Uuid>) {
        let _ = self.tx.send(Command::MeterDemand(ids));
    }

    /// Writes a value on the next poll. Later writes to the same parameter replace earlier ones.
    pub fn set(&self, binding: Binding, value: f32) {
        let _ = self.tx.send(Command::Set(binding, value));
    }

    /// Flips an on/off parameter (mute, solo, routing) and waits for Voicemeeter to accept it.
    pub fn toggle(&self, binding: Binding) -> Result<(), String> {
        self.switch(binding, SwitchMode::Toggle)
    }

    /// Turns an on/off parameter on, off or over, and waits for Voicemeeter to accept it.
    pub fn switch(&self, binding: Binding, mode: SwitchMode) -> Result<(), String> {
        let (reply, result) = mpsc::channel();
        self.tx.send(Command::Switch(binding, mode, reply)).map_err(|_| "Voicemeeter control stopped".to_string())?;
        result.recv_timeout(TOGGLE_TIMEOUT).map_err(|_| "Voicemeeter did not answer".to_string())?
    }

    pub fn shutdown(&self) {
        let _ = self.tx.send(Command::Stop);
        if let Some(t) = self.thread.lock().unwrap().take() {
            let _ = t.join();
        }
    }
}

impl Drop for Voicemeeter {
    fn drop(&mut self) {
        self.shutdown();
    }
}

fn offline_status(state: AudioState) -> AudioStatus {
    AudioStatus { state, edition: None, strips: vec![], buses: vec![] }
}

/// The first level channel of a strip or bus, if the edition has it.
fn first_channel(edition: VmEdition, target: VmTarget) -> Option<(LevelKind, u32)> {
    let i = u32::from(target.index);
    match target.kind {
        VmChannelKind::Strip => {
            let (hw, virt) = edition.strips();
            let (hw, virt) = (u32::from(hw), u32::from(virt));
            if i >= hw + virt {
                return None;
            }
            // Hardware strips have 2 channels, virtual strips 8.
            let ch = if i < hw { 2 * i } else { 2 * hw + 8 * (i - hw) };
            Some((LevelKind::PostMuteInput, ch))
        }
        VmChannelKind::Bus => {
            let (a, b) = edition.buses();
            if i >= u32::from(a + b) {
                return None;
            }
            Some((LevelKind::Output, 8 * i))
        }
    }
}

fn to_db(linear: f32) -> f64 {
    let db = 20.0 * f64::from(linear.max(1e-6)).log10();
    (db.clamp(METER_FLOOR_DB, 12.0) * 10.0).round() / 10.0
}

/// A strip's or bus's fixed name, and whether it is virtual.
pub type ChannelName = (String, bool);

/// Voicemeeter's fixed names for the strips and buses of an edition.
pub fn channel_names(edition: VmEdition) -> (Vec<ChannelName>, Vec<ChannelName>) {
    const VIRTUAL_STRIPS: [&str; 3] = ["VAIO", "AUX", "VAIO3"];
    let (hw, virt) = edition.strips();
    let strips = (0..hw)
        .map(|i| (format!("Input {}", i + 1), false))
        .chain((0..virt).map(|i| (VIRTUAL_STRIPS[i as usize].to_string(), true)))
        .collect();
    let (a, b) = edition.buses();
    let bus_name = |prefix: char, n: u8, count: u8| if count == 1 { prefix.to_string() } else { format!("{prefix}{n}") };
    let buses = (1..=a)
        .map(|n| (bus_name('A', n, a), false))
        .chain((1..=b).map(|n| (bus_name('B', n, b), true)))
        .collect();
    (strips, buses)
}

struct Worker {
    remote: Option<Box<dyn Remote>>,
    logged_in: bool,
    last_login: Option<Instant>,
    edition: Option<VmEdition>,
    watch: Watch,
    /// `watch` with its strips expanded for the running edition.
    watched: Vec<(Uuid, Binding)>,
    demand: HashSet<Uuid>,
    /// Last reported values.
    values: ControlValues,
    /// Last reported meter levels.
    levels: HashMap<Uuid, Vec<f64>>,
    /// Writes waiting for the next poll, one per parameter.
    pending: Vec<(Binding, f32)>,
    last_probe: Option<Instant>,
    last_labels: Instant,
    last_meters: Instant,
    status: AudioStatus,
    shared: Arc<Mutex<Snapshot>>,
    sink: Sink,
}

impl Worker {
    fn run(mut self, rx: mpsc::Receiver<Command>) {
        let mut next = Instant::now();
        loop {
            let now = Instant::now();
            if now < next {
                match rx.recv_timeout(next - now) {
                    Ok(Command::Stop) | Err(mpsc::RecvTimeoutError::Disconnected) => break,
                    Ok(cmd) => {
                        self.command(cmd);
                        continue;
                    }
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                }
            }
            // Handle everything already queued before polling.
            loop {
                match rx.try_recv() {
                    Ok(Command::Stop) | Err(mpsc::TryRecvError::Disconnected) => return self.finish(),
                    Ok(cmd) => self.command(cmd),
                    Err(mpsc::TryRecvError::Empty) => break,
                }
            }
            next = Instant::now() + TICK;
            self.tick();
        }
        self.finish();
    }

    fn finish(&mut self) {
        if self.logged_in {
            if let Some(r) = self.remote.as_mut() {
                r.logout();
            }
        }
    }

    fn command(&mut self, cmd: Command) {
        match cmd {
            Command::Watch(watch) => {
                let meter_ids: HashSet<Uuid> = watch.meters.iter().map(|(id, _)| *id).collect();
                self.levels.retain(|id, _| meter_ids.contains(id));
                let old: HashSet<(Uuid, Binding)> = self.watched.iter().copied().collect();
                self.watch = watch;
                self.expand_watch();
                // Forget the values of controls that changed or went away, so
                // every value of a changed control is reported afresh.
                let new: HashSet<(Uuid, Binding)> = self.watched.iter().copied().collect();
                let stale: HashSet<Uuid> = old.symmetric_difference(&new).map(|(id, _)| *id).collect();
                self.values.retain(|id, _| !stale.contains(id));
                // Values of newly watched controls are missing from the cache,
                // so this reports them.
                if self.edition.is_some() {
                    self.read_values(false);
                }
            }
            Command::MeterDemand(ids) => {
                self.levels.retain(|id, _| ids.contains(id));
                self.demand = ids;
            }
            Command::Set(binding, value) => match self.pending.iter_mut().find(|(b, _)| *b == binding) {
                Some(p) => p.1 = value,
                None => self.pending.push((binding, value)),
            },
            Command::Switch(binding, mode, reply) => {
                let _ = reply.send(self.switch(binding, mode));
            }
            Command::Stop => {}
        }
    }

    fn expand_watch(&mut self) {
        let mut watched = self.watch.values.clone();
        if let Some(edition) = self.edition {
            for (id, target) in &self.watch.strips {
                watched.extend(strip_params(edition, *target).into_iter().map(|p| (*id, Binding::new(*target, p))));
            }
        }
        self.watched = watched;
    }

    fn remote(&mut self) -> &mut dyn Remote {
        self.remote.as_deref_mut().expect("remote present")
    }

    fn tick(&mut self) {
        if self.remote.is_none() {
            return;
        }
        if !self.logged_in {
            if self.last_login.is_some_and(|t| t.elapsed() < LOGIN_RETRY) {
                return;
            }
            self.last_login = Some(Instant::now());
            match self.remote().login() {
                Ok(()) => self.logged_in = true,
                Err(e) => {
                    tracing::warn!("Voicemeeter login failed: {e}");
                    return;
                }
            }
        }
        if self.edition.is_none() {
            if self.last_probe.is_some_and(|t| t.elapsed() < PROBE_EVERY) {
                return;
            }
            self.last_probe = Some(Instant::now());
            if let Ok(edition) = self.remote().edition() {
                self.connect(edition);
            }
            return;
        }

        let pending = std::mem::take(&mut self.pending);
        for (binding, value) in pending {
            if let Err(e) = self.remote().set_float(&binding.name(), value) {
                tracing::debug!("setting {}: {e}", binding.name());
            }
        }
        match self.remote().is_dirty() {
            Ok(true) => self.read_values(false),
            Ok(false) => {}
            Err(_) => return self.disconnect(),
        }
        if self.last_labels.elapsed() >= LABELS_EVERY {
            match self.remote().edition() {
                Ok(e) if Some(e) == self.edition => self.refresh_status(),
                // Voicemeeter closed, or another edition started: start over.
                _ => return self.disconnect(),
            }
        }
        if !self.demand.is_empty() && self.last_meters.elapsed() >= METERS_EVERY {
            self.read_meters();
        }
    }

    fn connect(&mut self, edition: VmEdition) {
        tracing::info!("Voicemeeter {edition:?} connected");
        self.edition = Some(edition);
        self.expand_watch();
        // Prime the parameter cache before the first reads.
        let _ = self.remote().is_dirty();
        self.values.clear();
        self.levels.clear();
        self.refresh_status();
        self.read_values(true);
    }

    fn disconnect(&mut self) {
        tracing::info!("Voicemeeter disconnected");
        self.edition = None;
        self.expand_watch();
        self.last_probe = Some(Instant::now());
        self.values.clear();
        self.levels.clear();
        self.pending.clear();
        self.set_status(offline_status(AudioState::NotRunning));
        self.shared.lock().unwrap().values.clear();
        (self.sink)(VmEvent::Values { available: false, values: ControlValues::new() });
    }

    fn set_status(&mut self, status: AudioStatus) {
        if status != self.status {
            self.status = status.clone();
            self.shared.lock().unwrap().status = status.clone();
            (self.sink)(VmEvent::Status(status));
        }
    }

    fn refresh_status(&mut self) {
        self.last_labels = Instant::now();
        let Some(edition) = self.edition else { return };
        let (strip_names, bus_names) = channel_names(edition);
        let mut read = |kind: fn(u8) -> VmTarget, names: Vec<ChannelName>| -> Vec<AudioChannel> {
            names
                .into_iter()
                .enumerate()
                .map(|(i, (name, is_virtual))| AudioChannel {
                    index: i as u8,
                    name,
                    label: self.remote().get_string(&kind(i as u8).param("Label")).unwrap_or_default(),
                    is_virtual,
                })
                .collect()
        };
        let strips = read(VmTarget::strip, strip_names);
        let buses = read(VmTarget::bus, bus_names);
        self.set_status(AudioStatus { state: AudioState::Connected, edition: Some(edition), strips, buses });
    }

    /// Reads every watched value and reports those that changed (or all, with `full`).
    fn read_values(&mut self, full: bool) {
        let mut changed = ControlValues::new();
        for (id, binding) in self.watched.clone() {
            let Some(remote) = self.remote.as_deref_mut() else { return };
            // A parameter this Voicemeeter lacks is left out.
            let Ok(raw) = remote.get_float(&binding.name()) else { continue };
            let value = binding.normalize(raw);
            let key = binding.param.key();
            let old = self.values.get(&id).and_then(|p| p.get(&key));
            if full || old.is_none_or(|old| (old - value).abs() > 0.05) {
                self.values.entry(id).or_default().insert(key.clone(), value);
                changed.entry(id).or_default().insert(key, value);
            }
        }
        self.shared.lock().unwrap().values = self.values.clone();
        if full || !changed.is_empty() {
            (self.sink)(VmEvent::Values { available: true, values: changed });
        }
    }

    fn read_meters(&mut self) {
        self.last_meters = Instant::now();
        let Some(edition) = self.edition else { return };
        let mut changed = BTreeMap::new();
        for (id, target) in self.watch.meters.clone() {
            if !self.demand.contains(&id) {
                continue;
            }
            let Some((kind, ch)) = first_channel(edition, target) else { continue };
            let remote = self.remote();
            let (Ok(l), Ok(r)) = (remote.get_level(kind, ch), remote.get_level(kind, ch + 1)) else { continue };
            let levels = vec![to_db(l), to_db(r)];
            let moved = self.levels.get(&id).is_none_or(|old| old.iter().zip(&levels).any(|(a, b)| (a - b).abs() >= 0.5));
            if moved {
                self.levels.insert(id, levels.clone());
                changed.insert(id, levels);
            }
        }
        if !changed.is_empty() {
            (self.sink)(VmEvent::Meters(changed));
        }
    }

    fn switch(&mut self, binding: Binding, mode: SwitchMode) -> Result<(), String> {
        if self.edition.is_none() {
            return Err("Voicemeeter is not running".into());
        }
        let param = binding.name();
        let remote = self.remote();
        let current = remote.get_float(&param).map_err(|e| e.to_string())?;
        let next = if mode.apply(current >= 0.5) { 1.0 } else { 0.0 };
        remote.set_float(&param, next).map_err(|e| e.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A scriptable stand-in for Voicemeeter.
    #[derive(Default)]
    struct FakeState {
        running: Option<VmEdition>,
        params: HashMap<String, f32>,
        dirty: bool,
        levels: HashMap<u32, f32>,
        writes: Vec<(String, f32)>,
    }

    #[derive(Clone, Default)]
    struct Fake(Arc<Mutex<FakeState>>);

    impl Remote for Fake {
        fn login(&mut self) -> Result<(), RemoteError> {
            Ok(())
        }
        fn logout(&mut self) {}
        fn edition(&mut self) -> Result<VmEdition, RemoteError> {
            self.0.lock().unwrap().running.ok_or(RemoteError::NotRunning)
        }
        fn is_dirty(&mut self) -> Result<bool, RemoteError> {
            let mut s = self.0.lock().unwrap();
            if s.running.is_none() {
                return Err(RemoteError::NotRunning);
            }
            Ok(std::mem::take(&mut s.dirty))
        }
        fn get_float(&mut self, param: &str) -> Result<f32, RemoteError> {
            self.0.lock().unwrap().params.get(param).copied().ok_or(RemoteError::UnknownParam)
        }
        fn get_string(&mut self, param: &str) -> Result<String, RemoteError> {
            Ok(if param == "Strip[0].Label" { "Mic".into() } else { String::new() })
        }
        fn set_float(&mut self, param: &str, value: f32) -> Result<(), RemoteError> {
            let mut s = self.0.lock().unwrap();
            s.params.insert(param.into(), value);
            s.writes.push((param.into(), value));
            s.dirty = true;
            Ok(())
        }
        fn get_level(&mut self, _kind: LevelKind, channel: u32) -> Result<f32, RemoteError> {
            Ok(self.0.lock().unwrap().levels.get(&channel).copied().unwrap_or(0.0))
        }
    }

    fn start(fake: &Fake) -> (Voicemeeter, mpsc::Receiver<VmEvent>) {
        let (tx, rx) = mpsc::channel();
        let vm = Voicemeeter::start(Some(Box::new(fake.clone())), Box::new(move |e| {
            let _ = tx.send(e);
        }));
        (vm, rx)
    }

    fn next_values(rx: &mpsc::Receiver<VmEvent>) -> (bool, ControlValues) {
        loop {
            match rx.recv_timeout(Duration::from_secs(3)).expect("event") {
                VmEvent::Values { available, values } => return (available, values),
                _ => continue,
            }
        }
    }

    #[test]
    fn syncs_values_both_ways() {
        let fake = Fake::default();
        fake.0.lock().unwrap().params.extend([("Strip[0].Gain".to_string(), -6.04), ("Bus[1].Mute".to_string(), 1.0)]);
        let (vm, rx) = start(&fake);
        let (gain, mute) = (Uuid::new_v4(), Uuid::new_v4());
        vm.set_watch(Watch {
            values: vec![(gain, Binding::new(VmTarget::strip(0), VmParam::Gain)), (mute, Binding::new(VmTarget::bus(1), VmParam::Mute))],
            ..Watch::default()
        });
        assert_eq!(vm.status().state, AudioState::NotRunning);
        let one = |id: Uuid, key: &str, v: f64| ControlValues::from([(id, BTreeMap::from([(key.to_string(), v)]))]);

        // Voicemeeter starts: status, then every value.
        fake.0.lock().unwrap().running = Some(VmEdition::Banana);
        let (available, values) = next_values(&rx);
        assert!(available);
        let mut all = one(gain, "gain", -6.0);
        all.extend(one(mute, "mute", 1.0));
        assert_eq!(values, all);
        let status = vm.status();
        assert_eq!(status.edition, Some(VmEdition::Banana));
        assert_eq!(status.strips.len(), 5);
        assert_eq!((status.strips[0].label.as_str(), status.strips[3].name.as_str()), ("Mic", "VAIO"));
        assert_eq!(status.buses.iter().map(|b| b.name.as_str()).collect::<Vec<_>>(), ["A1", "A2", "A3", "B1", "B2"]);

        // A change in the Voicemeeter window reports only that value.
        {
            let mut s = fake.0.lock().unwrap();
            s.params.insert("Strip[0].Gain".into(), 3.0);
            s.dirty = true;
        }
        assert_eq!(next_values(&rx), (true, one(gain, "gain", 3.0)));

        // A write from a phone lands and is read back.
        vm.set(Binding::new(VmTarget::strip(0), VmParam::Gain), -12.5);
        assert_eq!(next_values(&rx), (true, one(gain, "gain", -12.5)));
        let mut all = one(gain, "gain", -12.5);
        all.extend(one(mute, "mute", 1.0));
        assert_eq!(vm.values(), (true, all));

        vm.toggle(Binding::new(VmTarget::bus(1), VmParam::Mute)).unwrap();
        assert_eq!(next_values(&rx), (true, one(mute, "mute", 0.0)));
        vm.switch(Binding::new(VmTarget::bus(1), VmParam::Mute), SwitchMode::On).unwrap();
        assert_eq!(next_values(&rx), (true, one(mute, "mute", 1.0)));
        vm.switch(Binding::new(VmTarget::bus(1), VmParam::Mute), SwitchMode::On).unwrap();
        assert_eq!(vm.values().1[&mute]["mute"], 1.0, "turning on what is on keeps it on");

        // Voicemeeter closes.
        fake.0.lock().unwrap().running = None;
        assert_eq!(next_values(&rx), (false, ControlValues::new()));
        assert_eq!(vm.status().state, AudioState::NotRunning);
        assert!(vm.toggle(Binding::new(VmTarget::bus(1), VmParam::Mute)).is_err());
    }

    #[test]
    fn coalesces_writes_to_one_parameter() {
        let fake = Fake::default();
        let mut w = Worker {
            remote: Some(Box::new(fake.clone())),
            logged_in: true,
            last_login: None,
            edition: Some(VmEdition::Potato),
            watch: Watch::default(),
            watched: Vec::new(),
            demand: HashSet::new(),
            values: BTreeMap::new(),
            levels: HashMap::new(),
            pending: vec![],
            last_probe: None,
            last_labels: Instant::now(),
            last_meters: Instant::now(),
            status: offline_status(AudioState::Connected),
            shared: Arc::default(),
            sink: Box::new(|_| {}),
        };
        fake.0.lock().unwrap().running = Some(VmEdition::Potato);
        for v in [-1.0, -2.0, -3.0] {
            w.command(Command::Set(Binding::new(VmTarget::bus(0), VmParam::Gain), v));
        }
        w.command(Command::Set(Binding::new(VmTarget::bus(1), VmParam::Gain), 4.0));
        w.tick();
        assert_eq!(
            fake.0.lock().unwrap().writes,
            vec![("Bus[0].Gain".to_string(), -3.0), ("Bus[1].Gain".to_string(), 4.0)]
        );
    }

    #[test]
    fn meters_report_demanded_levels_in_db() {
        let fake = Fake::default();
        {
            let mut s = fake.0.lock().unwrap();
            s.running = Some(VmEdition::Potato);
            // Strip 5 is Potato's first virtual strip: channels 2*5 = 10 onward.
            s.levels.extend([(10, 1.0), (11, 0.1)]);
        }
        let (vm, rx) = start(&fake);
        let (meter, other) = (Uuid::new_v4(), Uuid::new_v4());
        vm.set_watch(Watch { meters: vec![(meter, VmTarget::strip(5)), (other, VmTarget::bus(0))], ..Watch::default() });
        vm.set_meter_demand(HashSet::from([meter]));
        let levels = loop {
            if let VmEvent::Meters(m) = rx.recv_timeout(Duration::from_secs(3)).unwrap() {
                break m;
            }
        };
        assert_eq!(levels, BTreeMap::from([(meter, vec![0.0, -20.0])]));
    }

    #[test]
    fn strips_follow_the_edition() {
        let keys = |e, t| strip_params(e, t).iter().map(VmParam::key).collect::<Vec<_>>().join(" ");
        assert_eq!(keys(VmEdition::Banana, VmTarget::strip(0)), "gain mute solo mono A1 A2 A3 B1 B2");
        assert_eq!(keys(VmEdition::Banana, VmTarget::strip(3)), "gain mute solo A1 A2 A3 B1 B2", "virtual: no mono");
        assert_eq!(keys(VmEdition::Standard, VmTarget::strip(1)), "gain mute solo mono A1 B1");
        assert_eq!(keys(VmEdition::Potato, VmTarget::strip(0)), "gain mute solo mono A1 A2 A3 A4 A5 B1 B2 B3");
        assert_eq!(keys(VmEdition::Potato, VmTarget::bus(7)), "gain mute mono");
        assert_eq!(keys(VmEdition::Standard, VmTarget::strip(3)), "", "Standard has 3 strips");

        // A channel strip control reports every parameter Voicemeeter has, and
        // its buttons toggle.
        let fake = Fake::default();
        {
            let mut s = fake.0.lock().unwrap();
            s.running = Some(VmEdition::Banana);
            for p in strip_params(VmEdition::Banana, VmTarget::strip(0)) {
                s.params.insert(Binding::new(VmTarget::strip(0), p).name(), 0.0);
            }
            s.params.insert("Strip[0].A1".into(), 1.0);
        }
        let (vm, rx) = start(&fake);
        let strip = Uuid::new_v4();
        vm.set_watch(Watch { strips: vec![(strip, VmTarget::strip(0))], ..Watch::default() });
        let (_, values) = next_values(&rx);
        let values = &values[&strip];
        assert_eq!(values.keys().cloned().collect::<Vec<_>>(), ["A1", "A2", "A3", "B1", "B2", "gain", "mono", "mute", "solo"]);
        assert_eq!(values["A1"], 1.0);

        vm.toggle(Binding::new(VmTarget::strip(0), VmParam::B(2))).unwrap();
        let (_, values) = next_values(&rx);
        assert_eq!(values, ControlValues::from([(strip, BTreeMap::from([("B2".to_string(), 1.0)]))]));
    }

    #[test]
    fn channel_layout() {
        assert_eq!(first_channel(VmEdition::Standard, VmTarget::strip(2)), Some((LevelKind::PostMuteInput, 4)));
        assert_eq!(first_channel(VmEdition::Standard, VmTarget::strip(3)), None);
        assert_eq!(first_channel(VmEdition::Banana, VmTarget::strip(4)), Some((LevelKind::PostMuteInput, 14)));
        assert_eq!(first_channel(VmEdition::Banana, VmTarget::bus(4)), Some((LevelKind::Output, 32)));
        assert_eq!(first_channel(VmEdition::Banana, VmTarget::bus(5)), None);
        let (_, buses) = channel_names(VmEdition::Standard);
        assert_eq!(buses, vec![("A".to_string(), false), ("B".to_string(), true)]);
        assert_eq!(to_db(0.0), METER_FLOOR_DB);
    }

    #[test]
    fn without_the_dll_reports_not_installed() {
        let vm = Voicemeeter::start(None, Box::new(|_| {}));
        assert_eq!(vm.status().state, AudioState::NotInstalled);
        assert!(vm.toggle(Binding::new(VmTarget::strip(0), VmParam::Mute)).is_err());
    }
}
