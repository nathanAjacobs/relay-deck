//! Drives the real core over TLS on loopback, acting as a phone, with a
//! scripted stand-in for Voicemeeter.

use relay_core::{store, App};
use relay_input::{ActionExecutor, InputError};
use relay_model::ipc::VmEdition;
use relay_model::wire::{ControlValues, NetMessage};
use relay_model::{
    Action, Arrangement, Control, ControlKind, Folder, Library, MacroStep, Modifier, Page, SwitchMode, VmTarget, Widget,
};
use relay_net::crypto::{self, Role};
use relay_net::framing::{read_message, write_message};
use relay_net::tls;
use relay_voicemeeter::{LevelKind, Remote, RemoteError};
use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::TcpStream;
use tokio_rustls::{client::TlsStream, TlsConnector};
use uuid::Uuid;

#[derive(Default)]
struct Recorder(Mutex<Vec<Action>>);

impl ActionExecutor for Recorder {
    fn execute(&self, action: &Action) -> Result<(), InputError> {
        self.0.lock().unwrap().push(action.clone());
        Ok(())
    }
}

#[derive(Default)]
struct VmState {
    running: bool,
    params: HashMap<String, f32>,
    dirty: bool,
    levels: HashMap<u32, f32>,
}

#[derive(Clone, Default)]
struct FakeVoicemeeter(Arc<Mutex<VmState>>);

impl FakeVoicemeeter {
    fn with<R>(&self, f: impl FnOnce(&mut VmState) -> R) -> R {
        f(&mut self.0.lock().unwrap())
    }
}

impl Remote for FakeVoicemeeter {
    fn login(&mut self) -> Result<(), RemoteError> {
        Ok(())
    }
    fn logout(&mut self) {}
    fn edition(&mut self) -> Result<VmEdition, RemoteError> {
        self.with(|s| if s.running { Ok(VmEdition::Banana) } else { Err(RemoteError::NotRunning) })
    }
    fn is_dirty(&mut self) -> Result<bool, RemoteError> {
        self.with(|s| if s.running { Ok(std::mem::take(&mut s.dirty)) } else { Err(RemoteError::NotRunning) })
    }
    fn get_float(&mut self, param: &str) -> Result<f32, RemoteError> {
        self.with(|s| s.params.get(param).copied().ok_or(RemoteError::UnknownParam))
    }
    fn get_string(&mut self, _param: &str) -> Result<String, RemoteError> {
        Ok(String::new())
    }
    fn set_float(&mut self, param: &str, value: f32) -> Result<(), RemoteError> {
        self.with(|s| {
            s.params.insert(param.into(), value);
            s.dirty = true;
        });
        Ok(())
    }
    fn get_level(&mut self, _kind: LevelKind, channel: u32) -> Result<f32, RemoteError> {
        Ok(self.with(|s| s.levels.get(&channel).copied().unwrap_or(0.0)))
    }
}

fn values(entries: &[(Uuid, &str, f64)]) -> ControlValues {
    let mut out = ControlValues::new();
    for (id, key, v) in entries {
        out.entry(*id).or_default().insert(key.to_string(), *v);
    }
    out
}

struct Phone {
    stream: TlsStream<TcpStream>,
    nonce: Vec<u8>,
}

impl Phone {
    async fn connect(port: u16, pin: Option<String>) -> std::io::Result<Self> {
        let tcp = TcpStream::connect(("127.0.0.1", port)).await?;
        let connector = TlsConnector::from(tls::client_config(pin).unwrap());
        let mut stream = connector.connect(tls::server_name(), tcp).await?;
        let Some(NetMessage::ServerHello { nonce, protocol_version: relay_model::PROTOCOL_VERSION, .. }) =
            read_message(&mut stream).await?
        else {
            panic!("expected serverHello");
        };
        Ok(Self { stream, nonce: crypto::unb64(&nonce).unwrap() })
    }

    async fn send(&mut self, m: NetMessage) {
        write_message(&mut self.stream, &m).await.unwrap();
    }

    async fn recv(&mut self) -> NetMessage {
        tokio::time::timeout(Duration::from_secs(5), read_message(&mut self.stream))
            .await
            .expect("a message within 5 s")
            .unwrap()
            .expect("message")
    }

    /// The next message `pick` accepts, skipping live updates it does not.
    async fn recv_where<T>(&mut self, mut pick: impl FnMut(&NetMessage) -> Option<T>) -> T {
        loop {
            let m = self.recv().await;
            if let Some(t) = pick(&m) {
                return t;
            }
            assert!(
                matches!(m, NetMessage::ControlState { .. } | NetMessage::Meters { .. }),
                "unexpected {m:?}"
            );
        }
    }

    /// Presses and returns whether the PC accepted it.
    async fn press(&mut self, control_id: Uuid, library_version: u64, param: Option<&str>) -> bool {
        self.send(NetMessage::Press { control_id, library_version, param: param.map(str::to_string) }).await;
        self.recv_where(|m| match m { NetMessage::PressResult { ok, .. } => Some(*ok), _ => None }).await
    }

    async fn values(&mut self) -> (bool, ControlValues) {
        self.recv_where(|m| match m {
            NetMessage::ControlState { available, obs_available, values } => {
                assert!(!obs_available, "OBS control is off in these tests");
                Some((*available, values.clone()))
            }
            _ => None,
        })
        .await
    }

    async fn pair(&mut self, code: &str, tp: &str) -> NetMessage {
        let code = crypto::normalize_pairing_code(code).unwrap();
        let client_nonce = crypto::random_bytes::<32>();
        self.send(NetMessage::PairRequest {
            client_nonce: crypto::b64(&client_nonce),
            device_name: "Test Phone".into(),
            platform: "android".into(),
        })
        .await;
        let NetMessage::PairChallenge { proof } = self.recv().await else { panic!("expected challenge") };
        let server_ok = crypto::verify_pairing_proof(
            &code, Role::Server, tp, &client_nonce, &self.nonce, &crypto::unb64(&proof).unwrap());
        // A phone with the wrong code would hang up here; keep going so the
        // server's own check is exercised too.
        let _ = server_ok;
        let proof = crypto::pairing_proof(&code, Role::Client, tp, &client_nonce, &self.nonce);
        self.send(NetMessage::PairConfirm { proof: crypto::b64(&proof) }).await;
        self.recv().await
    }

    async fn auth(&mut self, device_id: Uuid, secret: &[u8], tp: &str) -> NetMessage {
        let mac = crypto::auth_mac(secret, tp, &self.nonce, &device_id.to_string());
        self.send(NetMessage::Auth { device_id, mac: crypto::b64(&mac) }).await;
        self.recv().await
    }
}

fn control(label: &str, kind: ControlKind) -> Control {
    Control { id: Uuid::new_v4(), label: label.into(), color: "#3B82F6".into(), kind }
}

#[tokio::test]
async fn pair_sync_and_control() {
    let dir = std::env::temp_dir().join(format!("relaydeck-e2e-{}", Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    store::write_json(
        &dir.join(store::SETTINGS_FILE),
        &store::Settings { server_id: Uuid::new_v4(), server_name: "Test PC".into(), port: 0, obs: Default::default() },
    )
    .unwrap();

    let recorder = Arc::new(Recorder::default());
    let vm = FakeVoicemeeter::default();
    let app = App::start(dir.clone(), recorder.clone(), Some(Box::new(vm.clone())), false).await.unwrap();
    let port = app.net().port();
    let tp = app.net().thumbprint().to_string();

    // A wrong certificate pin fails the TLS handshake.
    assert!(Phone::connect(port, Some("00".repeat(32))).await.is_err());

    // Pairing is refused while no window is open.
    let mut phone = Phone::connect(port, Some(tp.clone())).await.unwrap();
    phone.send(NetMessage::PairRequest {
        client_nonce: crypto::b64(&[0u8; 32]),
        device_name: "x".into(),
        platform: "x".into(),
    })
    .await;
    assert!(matches!(phone.recv().await, NetMessage::PairResult { accepted: false, .. }));

    // Wrong code is refused.
    let code = app.net().open_pairing().code;
    let mut phone = Phone::connect(port, None).await.unwrap();
    let NetMessage::PairResult { accepted: false, .. } = phone.pair("AAAA-AAAA-AAAA-AAAA", &tp).await else {
        panic!("wrong code accepted");
    };

    // Right code pairs (manual path: no pin, thumbprint observed by the phone).
    let mut phone = Phone::connect(port, None).await.unwrap();
    let NetMessage::PairResult { accepted: true, device_id: Some(device_id), device_secret: Some(secret), .. } =
        phone.pair(&code, &tp).await
    else {
        panic!("pairing failed");
    };
    let secret = crypto::unb64(&secret).unwrap();
    assert!(app.net().pairing_info().is_none(), "window closes after success");

    // Wrong secret is refused.
    let mut phone = Phone::connect(port, Some(tp.clone())).await.unwrap();
    assert!(matches!(phone.auth(device_id, &[9u8; 32], &tp).await, NetMessage::AuthFailed { .. }));

    // Auth, then sync: the library, an arrangement placing every starter control, and live values.
    let mut phone = Phone::connect(port, Some(tp.clone())).await.unwrap();
    assert_eq!(phone.auth(device_id, &secret, &tp).await, NetMessage::AuthOk);
    phone.send(NetMessage::Hello { library_version: 0, arrangement_version: 0 }).await;
    let NetMessage::Library { library } = phone.recv().await else { panic!("expected library") };
    assert_eq!(library, app.snapshot().library);
    let NetMessage::Arrangement { arrangement } = phone.recv().await else { panic!("expected arrangement") };
    assert_eq!(arrangement.pages[0].widgets.len(), library.controls.len());
    assert_eq!(phone.values().await, (false, ControlValues::new()), "Voicemeeter is not running yet");

    // Saving on the PC pushes the library, and the arrangement without the deleted controls.
    let button = control("Task Manager", ControlKind::Button {
        action: Action::Hotkey { modifiers: vec![Modifier::Ctrl, Modifier::Shift], key: "Esc".into() },
    });
    let gain = control("Mic", ControlKind::VmGain { target: VmTarget::strip(0), meter: true });
    let mute = control("Mic mute", ControlKind::VmMute { target: VmTarget::strip(0) });
    let record = control("Record", ControlKind::ObsRecord);
    let hotkey = |key: &str| Action::Hotkey { modifiers: vec![], key: key.into() };
    let mac = control("Macro", ControlKind::Macro {
        steps: vec![
            MacroStep::Action { action: hotkey("A") },
            MacroStep::Delay { ms: 1000 },
            MacroStep::VmMute { target: VmTarget::strip(0), mode: SwitchMode::Off },
            MacroStep::Action { action: hotkey("B") },
        ],
    });
    let obs_macro = control("OBS macro", ControlKind::Macro {
        steps: vec![MacroStep::ObsScene { scene: "BRB".into() }, MacroStep::Action { action: hotkey("C") }],
    });
    let saved = app
        .save_library(Library {
            version: 0,
            controls: vec![button.clone(), gain.clone(), mute.clone(), record.clone(), mac.clone(), obs_macro.clone()],
        })
        .unwrap();
    assert_eq!(saved.version, library.version + 1);
    assert_eq!(phone.recv_where(|m| match m { NetMessage::Library { library } => Some(library.clone()), _ => None }).await, saved);
    let pruned = phone
        .recv_where(|m| match m { NetMessage::Arrangement { arrangement } => Some(arrangement.clone()), _ => None })
        .await;
    assert_eq!((pruned.version, pruned.pages[0].widgets.len()), (2, 0));

    // Voicemeeter starts: every value arrives.
    vm.with(|s| {
        s.params.extend([
            ("Strip[0].Gain".to_string(), -6.0),
            ("Strip[0].Mute".to_string(), 0.0),
            ("Strip[0].A1".to_string(), 0.0),
        ]);
        s.running = true;
    });
    // The channel strip reports every parameter this Voicemeeter has.
    assert_eq!(
        phone.values().await,
        (true, values(&[(gain.id, "gain", -6.0), (gain.id, "mute", 0.0), (gain.id, "A1", 0.0), (mute.id, "mute", 0.0)]))
    );

    // A slider move lands in Voicemeeter and is echoed back; out-of-range values are clamped.
    phone.send(NetMessage::SetValue { control_id: gain.id, value: -20.0 }).await;
    assert_eq!(phone.values().await, (true, values(&[(gain.id, "gain", -20.0)])));
    phone.send(NetMessage::SetValue { control_id: gain.id, value: 99.0 }).await;
    assert_eq!(phone.values().await, (true, values(&[(gain.id, "gain", 12.0)])));

    // A change made in the Voicemeeter window reaches the phone.
    vm.with(|s| {
        s.params.insert("Strip[0].Gain".into(), -3.0);
        s.dirty = true;
    });
    assert_eq!(phone.values().await, (true, values(&[(gain.id, "gain", -3.0)])));

    // Tapping the mute toggle flips it.
    assert!(phone.press(mute.id, saved.version, None).await);
    // Both controls show Strip[0]'s mute.
    assert_eq!(phone.values().await, (true, values(&[(gain.id, "mute", 1.0), (mute.id, "mute", 1.0)])));

    // The channel strip's buttons toggle what they name.
    assert!(phone.press(gain.id, saved.version, Some("A1")).await);
    assert_eq!(phone.values().await, (true, values(&[(gain.id, "A1", 1.0)])));
    assert!(!phone.press(gain.id, saved.version, Some("A5")).await, "Banana has no A5");
    assert!(!phone.press(gain.id, saved.version, Some("gain")).await, "gain is not a button");
    assert!(!phone.press(gain.id, saved.version, None).await, "the fader itself is not a button");
    assert!(!phone.press(mute.id, saved.version, Some("solo")).await, "a mute toggle only mutes");

    // A button press runs the PC's action for that control.
    assert!(phone.press(button.id, saved.version, None).await);
    let ControlKind::Button { action } = &button.kind else { unreachable!() };
    assert_eq!(*recorder.0.lock().unwrap(), vec![action.clone()]);

    // With OBS control turned off, an OBS control's press fails cleanly.
    assert!(!phone.press(record.id, saved.version, None).await);
    assert!(!phone.press(record.id, saved.version, Some("mute")).await, "a record toggle has no buttons");

    // A press against an old library is refused and the phone gets the current one.
    assert!(!phone.press(button.id, 1, None).await);
    phone.recv_where(|m| matches!(m, NetMessage::Library { .. }).then_some(())).await;
    assert_eq!(recorder.0.lock().unwrap().len(), 1);

    // A macro runs the steps before its first wait during the press, and the
    // rest in the background while it shows as running.
    // It lights up before the press is answered.
    phone.send(NetMessage::Press { control_id: mac.id, library_version: saved.version, param: None }).await;
    assert_eq!(phone.values().await, (true, values(&[(mac.id, "running", 1.0)])));
    assert!(matches!(phone.recv().await, NetMessage::PressResult { ok: true, .. }));
    assert_eq!(recorder.0.lock().unwrap()[1..], [hotkey("A")]);
    assert!(!phone.press(mac.id, saved.version, None).await, "it cannot start again while it runs");
    let mut seen = ControlValues::new();
    while seen.get(&mac.id).is_none_or(|v| v["running"] != 0.0) || !seen.contains_key(&mute.id) {
        for (id, v) in phone.values().await.1 {
            seen.entry(id).or_default().extend(v);
        }
    }
    assert_eq!(seen[&mute.id]["mute"], 0.0, "the macro unmuted the strip");
    assert_eq!(recorder.0.lock().unwrap()[1..], [hotkey("A"), hotkey("B")]);

    // A step that fails stops the macro, and the press reports it.
    assert!(!phone.press(obs_macro.id, saved.version, None).await, "OBS control is off");
    assert_eq!(recorder.0.lock().unwrap().len(), 3, "the steps after it did not run");

    // Meters stream only once the phone watches them.
    vm.with(|s| s.levels.extend([(0, 1.0), (1, 0.1)]));
    phone.send(NetMessage::WatchMeters { control_ids: vec![gain.id] }).await;
    let levels = phone.recv_where(|m| match m { NetMessage::Meters { levels } => Some(levels.clone()), _ => None }).await;
    assert_eq!(levels, BTreeMap::from([(gain.id, vec![0.0, -20.0])]));
    phone.send(NetMessage::WatchMeters { control_ids: vec![] }).await;

    // The phone arranges its widgets, one in a folder; the PC stores them
    // and echoes the new version.
    let widget = Widget::control;
    let folder = Folder {
        id: Uuid::new_v4(),
        name: "Tools".into(),
        color: "#F59E0B".into(),
        pages: vec![Page { widgets: vec![widget(button.id, 0, 0, 3, 1)] }],
    };
    let mine = Arrangement {
        version: 0,
        cols: 3,
        rows: 4,
        pages: vec![
            Page { widgets: vec![widget(gain.id, 0, 0, 1, 3), widget(mute.id, 1, 0, 1, 1)] },
            Page { widgets: vec![Widget::folder(folder.id, 0, 0, 1, 1)] },
        ],
        folders: vec![folder],
    };
    phone.send(NetMessage::SaveArrangement { arrangement: mine.clone() }).await;
    let result = phone.recv_where(|m| match m { NetMessage::SaveArrangementResult { ok, .. } => Some(*ok), _ => None }).await;
    assert!(result);
    let stored = phone
        .recv_where(|m| match m { NetMessage::Arrangement { arrangement } => Some(arrangement.clone()), _ => None })
        .await;
    assert_eq!(stored, Arrangement { version: 3, ..mine.clone() });

    // Overlapping widgets are refused.
    let mut bad = mine.clone();
    bad.pages[0].widgets.push(widget(mute.id, 0, 1, 1, 1));
    phone.send(NetMessage::SaveArrangement { arrangement: bad }).await;
    let error = phone
        .recv_where(|m| match m { NetMessage::SaveArrangementResult { ok: false, error } => Some(error.clone()), _ => None })
        .await;
    assert!(error.unwrap().contains("overlap"));

    // So is a folder no widget opens.
    let mut bad = mine.clone();
    bad.pages[1].widgets.clear();
    phone.send(NetMessage::SaveArrangement { arrangement: bad }).await;
    let error = phone
        .recv_where(|m| match m { NetMessage::SaveArrangementResult { ok: false, error } => Some(error.clone()), _ => None })
        .await;
    assert!(error.unwrap().contains("placed exactly once"));

    // Voicemeeter closes.
    vm.with(|s| s.running = false);
    assert_eq!(phone.values().await, (false, ControlValues::new()));

    phone.send(NetMessage::Ping).await;
    phone.recv_where(|m| (*m == NetMessage::Pong).then_some(())).await;
    assert!(app.net().connected_devices().contains(&device_id));

    // Reconnecting with current versions only brings the live values.
    let mut again = Phone::connect(port, Some(tp.clone())).await.unwrap();
    assert_eq!(again.auth(device_id, &secret, &tp).await, NetMessage::AuthOk);
    again.send(NetMessage::Hello { library_version: saved.version, arrangement_version: stored.version }).await;
    assert!(matches!(again.recv().await, NetMessage::ControlState { available: false, .. }));
    drop(again);

    // Unpairing drops the live session, blocks future auth and forgets the arrangement.
    app.remove_device(device_id).unwrap();
    loop {
        match read_message(&mut phone.stream).await {
            Ok(Some(NetMessage::ControlState { .. } | NetMessage::Meters { .. })) => continue,
            Ok(None) | Err(_) => break,
            Ok(Some(other)) => panic!("unexpected {other:?}"),
        }
    }
    let mut phone = Phone::connect(port, Some(tp.clone())).await.unwrap();
    assert!(matches!(phone.auth(device_id, &secret, &tp).await, NetMessage::AuthFailed { .. }));
    let saved_arrangements: store::ArrangementsFile =
        store::read_json(&dir.join(store::ARRANGEMENTS_FILE)).unwrap();
    assert!(saved_arrangements.devices.is_empty());

    app.shutdown();
    let _ = std::fs::remove_dir_all(dir);
}
