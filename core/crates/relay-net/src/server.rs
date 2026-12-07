//! The TLS listener phones connect to, and the per-connection protocol:
//! `ServerHello`, then either pairing or device auth followed by a session.

use anyhow::{Context, Result};
use relay_model::wire::{ControlValues, NetMessage, MAX_WATCHED_METERS};
use relay_model::{ipc::PairingInfo, Arrangement, Library, PAIR_URI_VERSION, PROTOCOL_VERSION};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, mpsc};
use tokio::time::timeout;
use tokio_rustls::TlsAcceptor;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

use crate::crypto::{self, Role};
use crate::framing::{read_message, write_message};
use crate::pairing::{PairingWindow, WINDOW_DURATION};
use crate::{mdns, tls, Identity};

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const STEP_TIMEOUT: Duration = Duration::from_secs(10);
/// Phones ping every 15 s; a session silent for this long is dropped.
const IDLE_TIMEOUT: Duration = Duration::from_secs(45);
const MAX_NAME_CHARS: usize = 64;

/// What the server needs from the rest of the core.
pub trait Host: Send + Sync + 'static {
    fn library(&self) -> Library;
    /// The device's arrangement, created from the library if it has none yet.
    fn arrangement(&self, device_id: Uuid) -> Arrangement;
    /// Validates and stores a new arrangement for the device, returning it with its new version.
    fn save_arrangement(&self, device_id: Uuid, arrangement: Arrangement) -> Result<Arrangement, String>;
    /// Runs the control `control_id` from the host's own library (a button or
    /// toggle), or for a channel strip the button `param` names. May block.
    fn press(&self, control_id: Uuid, library_version: u64, param: Option<&str>) -> Result<(), PressError>;
    /// Moves a slider. Must not block.
    fn set_value(&self, control_id: Uuid, value: f64);
    /// Whether Voicemeeter and OBS are available, and every live value.
    fn control_state(&self) -> (bool, bool, ControlValues);
    /// The meter controls watched by any session changed.
    fn meter_demand(&self, control_ids: HashSet<Uuid>);
    /// The device's secret, if it is paired.
    fn device_secret(&self, device_id: Uuid) -> Option<Vec<u8>>;
    /// Stores a newly paired device and returns its id and secret.
    fn register_device(&self, name: &str, platform: &str) -> Result<(Uuid, Vec<u8>)>;
    fn device_seen(&self, device_id: Uuid);
}

#[derive(Debug, thiserror::Error)]
pub enum PressError {
    #[error("the controls changed; refreshing")]
    StaleLibrary,
    #[error("that control no longer exists")]
    UnknownControl,
    #[error("that control cannot be tapped")]
    NotPressable,
    #[error("{0}")]
    Failed(String),
}

#[derive(Debug, Clone)]
pub struct NetConfig {
    pub port: u16,
    pub server_id: Uuid,
    pub server_name: String,
    /// Advertise over mDNS (off in tests).
    pub advertise: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NetEvent {
    PairingCompleted { device_id: Uuid, name: String },
    PairingClosed,
    DeviceConnected(Uuid),
    DeviceDisconnected(Uuid),
}

struct SessionEntry {
    device_id: Uuid,
    tx: mpsc::Sender<NetMessage>,
    cancel: CancellationToken,
    /// Meter controls this session has on screen.
    meters: HashSet<Uuid>,
}

struct Shared {
    identity: Identity,
    server_id: Uuid,
    server_name: Mutex<String>,
    port: u16,
    host: Arc<dyn Host>,
    pairing: PairingWindow,
    sessions: Mutex<HashMap<u64, SessionEntry>>,
    next_session: AtomicU64,
    events: broadcast::Sender<NetEvent>,
    mdns: Mutex<Option<mdns::Advertiser>>,
    shutdown: CancellationToken,
}

/// Handle to the running server. Cheap to clone.
#[derive(Clone)]
pub struct NetHandle {
    shared: Arc<Shared>,
}

impl NetHandle {
    /// Binds the listener and starts accepting phones.
    pub async fn start(config: NetConfig, identity: Identity, host: Arc<dyn Host>) -> Result<Self> {
        let listener = TcpListener::bind((IpAddr::from([0, 0, 0, 0]), config.port))
            .await
            .with_context(|| format!("cannot listen on port {}", config.port))?;
        let port = listener.local_addr()?.port();
        let acceptor = TlsAcceptor::from(tls::server_config(&identity)?);

        let advertiser = if config.advertise {
            match mdns::Advertiser::new(config.server_id, port, &identity.thumbprint) {
                Ok(mut a) => {
                    if let Err(e) = a.publish(&config.server_name, None) {
                        tracing::warn!("mDNS publish failed: {e:#}");
                    }
                    Some(a)
                }
                Err(e) => {
                    tracing::warn!("mDNS unavailable: {e:#}");
                    None
                }
            }
        } else {
            None
        };

        let shared = Arc::new(Shared {
            identity,
            server_id: config.server_id,
            server_name: Mutex::new(config.server_name),
            port,
            host,
            pairing: PairingWindow::default(),
            sessions: Mutex::new(HashMap::new()),
            next_session: AtomicU64::new(1),
            events: broadcast::channel(64).0,
            mdns: Mutex::new(advertiser),
            shutdown: CancellationToken::new(),
        });

        let s = shared.clone();
        tokio::spawn(async move {
            loop {
                let accepted = tokio::select! {
                    _ = s.shutdown.cancelled() => break,
                    a = listener.accept() => a,
                };
                match accepted {
                    Ok((tcp, addr)) => {
                        let (s, acceptor) = (s.clone(), acceptor.clone());
                        tokio::spawn(async move {
                            if let Err(e) = handle_connection(s, acceptor, tcp, addr).await {
                                tracing::debug!("connection from {addr} ended: {e:#}");
                            }
                        });
                    }
                    Err(e) => {
                        tracing::warn!("accept failed: {e}");
                        tokio::time::sleep(Duration::from_millis(200)).await;
                    }
                }
            }
        });

        Ok(Self { shared })
    }

    pub fn port(&self) -> u16 {
        self.shared.port
    }

    pub fn thumbprint(&self) -> &str {
        &self.shared.identity.thumbprint
    }

    pub fn subscribe(&self) -> broadcast::Receiver<NetEvent> {
        self.shared.events.subscribe()
    }

    pub fn set_server_name(&self, name: &str) {
        *self.shared.server_name.lock().unwrap() = name.to_string();
        republish_mdns(&self.shared);
    }

    /// Opens a pairing window with a fresh code.
    pub fn open_pairing(&self) -> PairingInfo {
        let window = self.shared.pairing.open(WINDOW_DURATION);
        republish_mdns(&self.shared);
        let s = self.shared.clone();
        let generation = window.generation;
        tokio::spawn(async move {
            tokio::time::sleep(WINDOW_DURATION).await;
            if s.pairing.close(Some(generation)) {
                republish_mdns(&s);
                let _ = s.events.send(NetEvent::PairingClosed);
            }
        });
        self.pairing_info().expect("window just opened")
    }

    pub fn close_pairing(&self) {
        if self.shared.pairing.close(None) {
            republish_mdns(&self.shared);
            let _ = self.shared.events.send(NetEvent::PairingClosed);
        }
    }

    pub fn pairing_info(&self) -> Option<PairingInfo> {
        let w = self.shared.pairing.current()?;
        let name = self.shared.server_name.lock().unwrap().clone();
        Some(PairingInfo {
            qr_payload: qr_payload(&local_ipv4s(), self.shared.port, &self.shared.identity.thumbprint, &w.display_code, &name),
            code: w.display_code,
            expires_at: w.expires_at_ms,
        })
    }

    /// Sends `library` to every connected phone.
    pub fn push_library(&self, library: &Library) {
        broadcast(&self.shared, None, || NetMessage::Library { library: library.clone() });
    }

    /// Sends `arrangement` to every session of `device_id`.
    pub fn push_arrangement(&self, device_id: Uuid, arrangement: &Arrangement) {
        broadcast(&self.shared, Some(device_id), || NetMessage::Arrangement { arrangement: arrangement.clone() });
    }

    /// Sends live values to every connected phone.
    pub fn push_control_state(&self, available: bool, obs_available: bool, values: &ControlValues) {
        broadcast(&self.shared, None, || NetMessage::ControlState { available, obs_available, values: values.clone() });
    }

    /// Sends each session the levels of the meters it watches.
    pub fn push_meters(&self, levels: &BTreeMap<Uuid, Vec<f64>>) {
        let sessions = self.shared.sessions.lock().unwrap();
        for entry in sessions.values() {
            let mine: BTreeMap<Uuid, Vec<f64>> =
                levels.iter().filter(|(id, _)| entry.meters.contains(id)).map(|(id, l)| (*id, l.clone())).collect();
            if !mine.is_empty() {
                // Dropped if the phone is slow to read: the next update replaces it anyway.
                let _ = entry.tx.try_send(NetMessage::Meters { levels: mine });
            }
        }
    }

    /// Drops every session of `device_id` (after it was unpaired).
    pub fn disconnect_device(&self, device_id: Uuid) {
        let sessions = self.shared.sessions.lock().unwrap();
        for entry in sessions.values().filter(|e| e.device_id == device_id) {
            entry.cancel.cancel();
        }
    }

    pub fn connected_devices(&self) -> HashSet<Uuid> {
        self.shared.sessions.lock().unwrap().values().map(|e| e.device_id).collect()
    }

    pub fn shutdown(&self) {
        self.shared.shutdown.cancel();
        for entry in self.shared.sessions.lock().unwrap().values() {
            entry.cancel.cancel();
        }
        self.shared.mdns.lock().unwrap().take();
    }
}

/// Queues a message for every session, or only those of `device`.
fn broadcast(s: &Shared, device: Option<Uuid>, message: impl Fn() -> NetMessage) {
    let sessions = s.sessions.lock().unwrap();
    for entry in sessions.values().filter(|e| device.is_none_or(|d| e.device_id == d)) {
        if entry.tx.try_send(message()).is_err() {
            tracing::warn!("session of device {} is not keeping up; dropped an update", entry.device_id);
        }
    }
}

/// Tells the host which meters any session is watching.
fn update_meter_demand(s: &Shared) {
    let demand: HashSet<Uuid> = s.sessions.lock().unwrap().values().flat_map(|e| e.meters.iter().copied()).collect();
    s.host.meter_demand(demand);
}

fn republish_mdns(s: &Shared) {
    let pid = s.pairing.current().map(|w| crypto::pairing_id(&w.normalized_code));
    let name = s.server_name.lock().unwrap().clone();
    if let Some(a) = s.mdns.lock().unwrap().as_mut() {
        if let Err(e) = a.publish(&name, pid.as_deref()) {
            tracing::warn!("mDNS publish failed: {e:#}");
        }
    }
}

/// Non-loopback, non-link-local IPv4 addresses of this PC, for the QR code.
pub fn local_ipv4s() -> Vec<String> {
    let mut out: Vec<String> = if_addrs::get_if_addrs()
        .unwrap_or_default()
        .into_iter()
        .filter_map(|i| match i.ip() {
            IpAddr::V4(v4) if !v4.is_loopback() && !v4.is_link_local() => Some(v4.to_string()),
            _ => None,
        })
        .collect();
    out.sort();
    out.dedup();
    out
}

/// `relaydeck://pair?v=1&h=<ips>&p=<port>&fp=<thumbprint>&c=<code>&n=<name>`
pub fn qr_payload(hosts: &[String], port: u16, thumbprint: &str, code: &str, name: &str) -> String {
    format!(
        "relaydeck://pair?v={PAIR_URI_VERSION}&h={}&p={port}&fp={thumbprint}&c={code}&n={}",
        hosts.join(","),
        percent_encode(name)
    )
}

fn percent_encode(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

fn clean_name(s: &str, fallback: &str) -> String {
    let s: String = s.chars().filter(|c| !c.is_control()).take(MAX_NAME_CHARS).collect();
    let s = s.trim();
    if s.is_empty() { fallback.to_string() } else { s.to_string() }
}

async fn handle_connection(s: Arc<Shared>, acceptor: TlsAcceptor, tcp: TcpStream, addr: SocketAddr) -> Result<()> {
    tcp.set_nodelay(true)?;
    let tls = timeout(HANDSHAKE_TIMEOUT, acceptor.accept(tcp)).await.context("TLS handshake timed out")??;
    let (mut r, mut w) = tokio::io::split(tls);

    let nonce = crypto::random_bytes::<{ crypto::NONCE_SIZE }>();
    let server_name = s.server_name.lock().unwrap().clone();
    write_message(&mut w, &NetMessage::ServerHello {
        protocol_version: PROTOCOL_VERSION,
        server_id: s.server_id,
        server_name,
        nonce: crypto::b64(&nonce),
    })
    .await?;

    let first = timeout(STEP_TIMEOUT, read_message(&mut r)).await.context("no first message")??;
    match first {
        Some(NetMessage::PairRequest { client_nonce, device_name, platform }) => {
            tracing::info!("pairing attempt from {addr}");
            pair(&s, &mut r, &mut w, &nonce, &client_nonce, &device_name, &platform).await
        }
        Some(NetMessage::Auth { device_id, mac }) => {
            let ok = match (s.host.device_secret(device_id), crypto::unb64(&mac)) {
                (Some(secret), Some(mac)) => crypto::verify_auth_mac(
                    &secret, &s.identity.thumbprint, &nonce, &device_id.to_string(), &mac),
                _ => false,
            };
            if !ok {
                write_message(&mut w, &NetMessage::AuthFailed { reason: "This device is not paired with this PC".into() }).await?;
                anyhow::bail!("auth failed for device {device_id} from {addr}");
            }
            write_message(&mut w, &NetMessage::AuthOk).await?;
            run_session(s, r, w, device_id).await
        }
        Some(other) => {
            write_message(&mut w, &NetMessage::Error { message: format!("unexpected {}", other.kind()) }).await?;
            anyhow::bail!("unexpected first message {}", other.kind())
        }
        None => Ok(()),
    }
}

async fn pair<R, W>(
    s: &Shared,
    r: &mut R,
    w: &mut W,
    server_nonce: &[u8],
    client_nonce: &str,
    device_name: &str,
    platform: &str,
) -> Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let refuse = |error: &str| NetMessage::PairResult {
        accepted: false,
        device_id: None,
        device_secret: None,
        error: Some(error.to_string()),
    };

    let Ok(code) = s.pairing.begin_attempt() else {
        write_message(w, &refuse("Pairing is not open on the PC. Start pairing in Relay Deck first.")).await?;
        return Ok(());
    };
    let client_nonce = match crypto::unb64(client_nonce) {
        Some(n) if n.len() == crypto::NONCE_SIZE => n,
        _ => {
            write_message(w, &refuse("Malformed pairing request")).await?;
            return Ok(());
        }
    };

    let tp = &s.identity.thumbprint;
    let proof = crypto::pairing_proof(&code, Role::Server, tp, &client_nonce, server_nonce);
    write_message(w, &NetMessage::PairChallenge { proof: crypto::b64(&proof) }).await?;

    let confirm = timeout(STEP_TIMEOUT, read_message(r)).await.context("no pairing confirmation")??;
    let valid = match confirm {
        Some(NetMessage::PairConfirm { proof }) => crypto::unb64(&proof).is_some_and(|p| {
            crypto::verify_pairing_proof(&code, Role::Client, tp, &client_nonce, server_nonce, &p)
        }),
        // The phone hangs up if the PC's proof was wrong (wrong code or not a direct connection).
        None => false,
        Some(_) => false,
    };
    if !valid {
        if s.pairing.attempt_failed() {
            republish_mdns(s);
            let _ = s.events.send(NetEvent::PairingClosed);
        }
        write_message(w, &refuse("Wrong pairing code")).await?;
        return Ok(());
    }

    let name = clean_name(device_name, "Phone");
    let platform = clean_name(platform, "unknown");
    let (device_id, secret) = s.host.register_device(&name, &platform)?;
    s.pairing.close(None);
    republish_mdns(s);
    write_message(w, &NetMessage::PairResult {
        accepted: true,
        device_id: Some(device_id),
        device_secret: Some(crypto::b64(&secret)),
        error: None,
    })
    .await?;
    tracing::info!("paired device {device_id} ({name})");
    let _ = s.events.send(NetEvent::PairingCompleted { device_id, name });
    let _ = s.events.send(NetEvent::PairingClosed);
    Ok(())
}

async fn run_session<R, W>(s: Arc<Shared>, mut r: R, mut w: W, device_id: Uuid) -> Result<()>
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let (tx, mut rx) = mpsc::channel::<NetMessage>(64);
    let cancel = s.shutdown.child_token();
    let session_id = s.next_session.fetch_add(1, Ordering::Relaxed);
    let first_for_device = {
        let mut sessions = s.sessions.lock().unwrap();
        let first = !sessions.values().any(|e| e.device_id == device_id);
        sessions.insert(session_id, SessionEntry { device_id, tx: tx.clone(), cancel: cancel.clone(), meters: HashSet::new() });
        first
    };
    if first_for_device {
        let _ = s.events.send(NetEvent::DeviceConnected(device_id));
    }
    s.host.device_seen(device_id);
    tracing::info!("device {device_id} connected");

    let writer_cancel = cancel.clone();
    let writer = tokio::spawn(async move {
        loop {
            let msg = tokio::select! {
                _ = writer_cancel.cancelled() => break,
                m = rx.recv() => match m { Some(m) => m, None => break },
            };
            if write_message(&mut w, &msg).await.is_err() {
                writer_cancel.cancel();
                break;
            }
        }
    });

    let result: Result<()> = async {
        loop {
            let msg = tokio::select! {
                _ = cancel.cancelled() => return Ok(()),
                m = timeout(IDLE_TIMEOUT, read_message(&mut r)) => m.context("session idle")??,
            };
            let Some(msg) = msg else { return Ok(()) };
            match msg {
                NetMessage::Hello { library_version, arrangement_version } => {
                    let library = s.host.library();
                    if library.version != library_version {
                        tx.send(NetMessage::Library { library }).await?;
                    }
                    let host = s.host.clone();
                    let arrangement = tokio::task::spawn_blocking(move || host.arrangement(device_id)).await?;
                    if arrangement.version != arrangement_version {
                        tx.send(NetMessage::Arrangement { arrangement }).await?;
                    }
                    let (available, obs_available, values) = s.host.control_state();
                    tx.send(NetMessage::ControlState { available, obs_available, values }).await?;
                }
                NetMessage::SaveArrangement { arrangement } => {
                    let host = s.host.clone();
                    let saved = tokio::task::spawn_blocking(move || host.save_arrangement(device_id, arrangement)).await?;
                    match saved {
                        Ok(saved) => {
                            tx.send(NetMessage::SaveArrangementResult { ok: true, error: None }).await?;
                            broadcast(&s, Some(device_id), || NetMessage::Arrangement { arrangement: saved.clone() });
                        }
                        Err(error) => {
                            tx.send(NetMessage::SaveArrangementResult { ok: false, error: Some(error) }).await?;
                        }
                    }
                }
                NetMessage::Press { control_id, library_version, param } => {
                    let host = s.host.clone();
                    let outcome =
                        tokio::task::spawn_blocking(move || host.press(control_id, library_version, param.as_deref())).await?;
                    let error = outcome.as_ref().err().map(|e| e.to_string());
                    tx.send(NetMessage::PressResult { control_id, ok: outcome.is_ok(), error }).await?;
                    if matches!(outcome, Err(PressError::StaleLibrary | PressError::UnknownControl)) {
                        tx.send(NetMessage::Library { library: s.host.library() }).await?;
                    }
                }
                NetMessage::SetValue { control_id, value } => {
                    if value.is_finite() {
                        s.host.set_value(control_id, value);
                    }
                }
                NetMessage::WatchMeters { control_ids } => {
                    let ids: HashSet<Uuid> = control_ids.into_iter().take(MAX_WATCHED_METERS).collect();
                    if let Some(entry) = s.sessions.lock().unwrap().get_mut(&session_id) {
                        entry.meters = ids;
                    }
                    update_meter_demand(&s);
                }
                NetMessage::Ping => tx.send(NetMessage::Pong).await?,
                NetMessage::Pong => {}
                other => {
                    let _ = tx.send(NetMessage::Error { message: format!("unexpected {}", other.kind()) }).await;
                    anyhow::bail!("unexpected {} in session", other.kind());
                }
            }
        }
    }
    .await;

    // Let the writer flush anything queued (e.g. an error) before closing.
    drop(tx);
    let (last_for_device, had_meters) = {
        let mut sessions = s.sessions.lock().unwrap();
        let removed = sessions.remove(&session_id);
        (!sessions.values().any(|e| e.device_id == device_id), removed.is_some_and(|e| !e.meters.is_empty()))
    };
    if had_meters {
        update_meter_demand(&s);
    }
    let _ = timeout(Duration::from_secs(2), writer).await;
    cancel.cancel();
    s.host.device_seen(device_id);
    if last_for_device {
        let _ = s.events.send(NetEvent::DeviceDisconnected(device_id));
    }
    tracing::info!("device {device_id} disconnected");
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qr_payload_format() {
        let p = qr_payload(&["192.168.1.2".into(), "10.0.0.5".into()], 47130, "ABCD", "AAAA-BBBB-CCCC-DDDD", "My PC");
        assert_eq!(p, "relaydeck://pair?v=1&h=192.168.1.2,10.0.0.5&p=47130&fp=ABCD&c=AAAA-BBBB-CCCC-DDDD&n=My%20PC");
    }
}
