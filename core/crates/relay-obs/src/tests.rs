//! Tests against a fake obs-websocket server.

use super::*;
use tokio::net::TcpListener;

const SALT: &str = "lM1GncleQOaCu9lT1yeUZhFYnqhsLLP1G5lAGo3ixaI=";
const CHALLENGE: &str = "+IxH4CnCiqpX1rM9scsNynZzbOe4KhDeYcTNS3PDaeY=";

/// What the fake OBS does.
#[derive(Clone)]
struct Fake {
    password: Option<&'static str>,
}

/// A fake OBS on a random local port. Returns the port.
async fn fake_obs(fake: Fake) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((tcp, _)) = listener.accept().await {
            tokio::spawn(serve(fake.clone(), tcp));
        }
    });
    port
}

fn op(op: u8, d: Value) -> Message {
    Message::text(json!({ "op": op, "d": d }).to_string())
}

fn event(kind: &str, data: Value) -> Message {
    op(5, json!({ "eventType": kind, "eventIntent": 1, "eventData": data }))
}

async fn serve(fake: Fake, tcp: TcpStream) {
    let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
    let mut hello = json!({ "obsWebSocketVersion": "5.5.0", "rpcVersion": 1 });
    if fake.password.is_some() {
        hello["authentication"] = json!({ "challenge": CHALLENGE, "salt": SALT });
    }
    ws.send(op(0, hello)).await.unwrap();

    let Some(Ok(Message::Text(identify))) = ws.next().await else { return };
    let identify: Value = serde_json::from_str(&identify).unwrap();
    assert_eq!(identify["op"], 1);
    assert_eq!(identify["d"]["eventSubscriptions"], EVENT_SUBSCRIPTIONS);
    if let Some(pw) = fake.password {
        if identify["d"]["authentication"] != auth_string(pw, SALT, CHALLENGE) {
            let frame = tokio_tungstenite::tungstenite::protocol::CloseFrame {
                code: CloseCode::from(CLOSE_AUTH_FAILED),
                reason: "Authentication failed.".into(),
            };
            let _ = ws.close(Some(frame)).await;
            return;
        }
    }
    ws.send(op(2, json!({ "negotiatedRpcVersion": 1 }))).await.unwrap();

    let mut scene = "Game".to_string();
    let mut mic_muted = false;
    let mut recording = false;
    // Game: Webcam (top), then the Alerts group; BRB: its own Webcam item, hidden.
    let mut items = json!({
        "Game": [
            { "sceneItemId": 4, "sourceName": "Alerts", "isGroup": true, "sceneItemEnabled": true, "sceneItemIndex": 0 },
            { "sceneItemId": 7, "sourceName": "Webcam", "isGroup": false, "sceneItemEnabled": true, "sceneItemIndex": 1 },
        ],
        "BRB": [
            { "sceneItemId": 1, "sourceName": "Webcam", "isGroup": false, "sceneItemEnabled": false, "sceneItemIndex": 0 },
        ],
    });
    while let Some(Ok(msg)) = ws.next().await {
        let Message::Text(text) = msg else { continue };
        let req: Value = serde_json::from_str(&text).unwrap();
        let d = &req["d"];
        let mut events = vec![];
        let (ok, data) = match d["requestType"].as_str().unwrap() {
            "GetSceneList" => (
                true,
                json!({
                    "currentProgramSceneName": scene,
                    "scenes": [{ "sceneName": "BRB", "sceneIndex": 0 }, { "sceneName": "Game", "sceneIndex": 1 }],
                }),
            ),
            "GetInputList" => (true, json!({ "inputs": [{ "inputName": "Mic" }, { "inputName": "Webcam" }] })),
            "GetInputMute" => match d["requestData"]["inputName"].as_str().unwrap() {
                "Mic" => (true, json!({ "inputMuted": mic_muted })),
                _ => (false, Value::Null),
            },
            "GetSceneItemList" => {
                let scene = d["requestData"]["sceneName"].as_str().unwrap();
                (true, json!({ "sceneItems": items[scene] }))
            }
            "SetSceneItemEnabled" => {
                let r = &d["requestData"];
                let scene = r["sceneName"].as_str().unwrap();
                let list = items[scene].as_array_mut().unwrap();
                let item = list.iter_mut().find(|i| i["sceneItemId"] == r["sceneItemId"]).unwrap();
                item["sceneItemEnabled"] = r["sceneItemEnabled"].clone();
                events.push(event(
                    "SceneItemEnableStateChanged",
                    json!({ "sceneName": scene, "sceneItemId": r["sceneItemId"], "sceneItemEnabled": r["sceneItemEnabled"] }),
                ));
                (true, Value::Null)
            }
            "GetRecordStatus" => (true, json!({ "outputActive": recording })),
            "GetStreamStatus" => (true, json!({ "outputActive": false })),
            "SetCurrentProgramScene" => {
                let to = d["requestData"]["sceneName"].as_str().unwrap();
                if to == "Game" || to == "BRB" {
                    scene = to.to_string();
                    events.push(event("CurrentProgramSceneChanged", json!({ "sceneName": scene })));
                    (true, Value::Null)
                } else {
                    (false, Value::Null)
                }
            }
            "ToggleInputMute" => {
                mic_muted = !mic_muted;
                events.push(event("InputMuteStateChanged", json!({ "inputName": "Mic", "inputMuted": mic_muted })));
                (true, json!({ "inputMuted": mic_muted }))
            }
            "SetInputMute" => {
                mic_muted = d["requestData"]["inputMuted"].as_bool().unwrap();
                events.push(event("InputMuteStateChanged", json!({ "inputName": "Mic", "inputMuted": mic_muted })));
                (true, Value::Null)
            }
            "StopRecord" => {
                assert!(recording, "StopRecord while not recording");
                recording = false;
                events.push(event("RecordStateChanged", json!({ "outputActive": false, "outputState": "x" })));
                (true, Value::Null)
            }
            "ToggleRecord" => {
                recording = !recording;
                events.push(event("RecordStateChanged", json!({ "outputActive": recording, "outputState": "x" })));
                (true, json!({ "outputActive": recording }))
            }
            other => panic!("unexpected request {other}"),
        };
        let mut status = json!({ "result": ok, "code": if ok { 100 } else { 600 } });
        if !ok {
            status["comment"] = json!("No source was found by the name.");
        }
        let mut response = json!({ "requestType": d["requestType"], "requestId": d["requestId"], "requestStatus": status });
        if !data.is_null() {
            response["responseData"] = data;
        }
        ws.send(op(7, response)).await.unwrap();
        for e in events {
            ws.send(e).await.unwrap();
        }
    }
}

struct Harness {
    obs: Arc<Obs>,
    events: mpsc::UnboundedReceiver<ObsEvent>,
}

impl Harness {
    fn start(config: ObsConfig) -> Self {
        let (tx, events) = mpsc::unbounded_channel();
        let obs = Obs::start(config, Box::new(move |e| {
            let _ = tx.send(e);
        }));
        Self { obs: Arc::new(obs), events }
    }

    async fn status_where(&mut self, pick: impl Fn(&ObsStatus) -> bool) -> ObsStatus {
        self.wait(|e| match e {
            ObsEvent::Status(s) if pick(s) => Some(s.clone()),
            _ => None,
        })
        .await
    }

    async fn wait<T>(&mut self, mut pick: impl FnMut(&ObsEvent) -> Option<T>) -> T {
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let e = self.events.recv().await.expect("event");
                if let Some(t) = pick(&e) {
                    return t;
                }
            }
        })
        .await
        .expect("timed out")
    }

    async fn run(&self, action: ObsAction) -> Result<(), String> {
        let obs = self.obs.clone();
        tokio::task::spawn_blocking(move || obs.run(action)).await.unwrap()
    }
}

fn config(port: u16, password: Option<&str>) -> ObsConfig {
    ObsConfig { enabled: true, host: "127.0.0.1".into(), port, password: password.map(str::to_string) }
}

#[test]
fn auth_string_matches_obs_websocket() {
    // Computed with Python's hashlib: base64(sha256(base64(sha256(pw + salt)) + challenge)).
    assert_eq!(auth_string("supersecretpassword", SALT, CHALLENGE), "1Ct943GAT+6YQUUX47Ia/ncufilbe6+oD6lY+5kaCu4=");
}

#[tokio::test(flavor = "multi_thread")]
async fn syncs_and_controls_obs() {
    let port = fake_obs(Fake { password: Some("hunter2") }).await;
    let mut h = Harness::start(config(port, Some("hunter2")));
    let (scene_game, scene_brb, rec, mic, cam) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
    let (alerts, brb_cam, gone) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
    h.obs.set_watch(ObsWatch {
        scenes: vec![(scene_game, "Game".into()), (scene_brb, "BRB".into())],
        record: vec![rec],
        stream: vec![],
        mutes: vec![(mic, "Mic".into()), (cam, "Webcam".into())],
        visibility: vec![
            (alerts, "Game".into(), "Alerts".into()),
            (brb_cam, "BRB".into(), "Webcam".into()),
            (gone, "Game".into(), "Nope".into()),
        ],
    });

    // Wait until OBS's scenes, sources and every value have arrived.
    let mut seen = ControlValues::new();
    let mut status = None;
    h.wait(|e| {
        match e {
            ObsEvent::Values { values, .. } => {
                for (id, v) in values {
                    seen.entry(*id).or_default().extend(v.clone());
                }
            }
            ObsEvent::Status(s)
                if s.state == ObsState::Connected && !s.inputs.is_empty() && s.scene_sources.len() == 2 =>
            {
                status = Some(s.clone());
            }
            ObsEvent::Status(_) => {}
        }
        (seen.len() == 6 && status.is_some()).then_some(())
    })
    .await;
    let status = status.unwrap();
    assert_eq!(status.scenes, ["Game", "BRB"], "top first");
    assert_eq!(status.inputs, ["Mic"], "only sources with audio");
    assert!(status.has_password);
    let game: Vec<_> = status.scene_sources["Game"].iter().map(|s| (s.name.as_str(), s.group)).collect();
    assert_eq!(game, [("Webcam", false), ("Alerts", true)], "top first, groups marked");
    assert_eq!(seen[&scene_game]["active"], 1.0);
    assert_eq!(seen[&scene_brb]["active"], 0.0);
    assert_eq!(seen[&rec]["active"], 0.0);
    assert_eq!(seen[&mic]["mute"], 0.0);
    assert!(!seen.contains_key(&cam), "a source without audio has no value");
    assert_eq!(seen[&alerts]["visible"], 1.0, "a group's visibility");
    assert_eq!(seen[&brb_cam]["visible"], 0.0, "each scene has its own item");
    assert!(!seen.contains_key(&gone), "a source the scene lacks has no value");
    assert_eq!(h.obs.values(), (true, seen.clone()));

    // Switching scenes lights the new one and darkens the old one.
    h.run(ObsAction::SetScene("BRB".into())).await.unwrap();
    let changed = h.wait(|e| match e {
        ObsEvent::Values { values, .. } if values.contains_key(&scene_brb) => Some(values.clone()),
        _ => None,
    })
    .await;
    assert_eq!(changed[&scene_brb]["active"], 1.0);
    assert_eq!(changed[&scene_game]["active"], 0.0);
    assert!(!changed.contains_key(&mic), "only changes are sent");

    h.run(ObsAction::Mute("Mic".into(), SwitchMode::Toggle)).await.unwrap();
    h.wait(|e| matches!(e, ObsEvent::Values { values, .. } if values.get(&mic).is_some_and(|v| v["mute"] == 1.0)).then_some(()))
        .await;
    h.run(ObsAction::Record(SwitchMode::Toggle)).await.unwrap();
    h.wait(|e| matches!(e, ObsEvent::Values { values, .. } if values.get(&rec).is_some_and(|v| v["active"] == 1.0)).then_some(()))
        .await;

    // Starting what already runs sends nothing (the fake would refuse it);
    // stopping it and setting a mute do.
    h.run(ObsAction::Record(SwitchMode::On)).await.unwrap();
    h.run(ObsAction::Record(SwitchMode::Off)).await.unwrap();
    h.wait(|e| matches!(e, ObsEvent::Values { values, .. } if values.get(&rec).is_some_and(|v| v["active"] == 0.0)).then_some(()))
        .await;
    h.run(ObsAction::Record(SwitchMode::Off)).await.unwrap();
    h.run(ObsAction::Mute("Mic".into(), SwitchMode::Off)).await.unwrap();
    h.wait(|e| matches!(e, ObsEvent::Values { values, .. } if values.get(&mic).is_some_and(|v| v["mute"] == 0.0)).then_some(()))
        .await;

    // Hiding and showing flips only that scene's item.
    let toggle = |scene: &str, source: &str| ObsAction::Visibility { scene: scene.into(), source: source.into(), mode: SwitchMode::Toggle };
    h.run(toggle("Game", "Alerts")).await.unwrap();
    let changed = h
        .wait(|e| match e {
            ObsEvent::Values { values, .. } if values.contains_key(&alerts) => Some(values.clone()),
            _ => None,
        })
        .await;
    assert_eq!(changed[&alerts]["visible"], 0.0);
    assert!(!changed.contains_key(&brb_cam));
    h.run(toggle("BRB", "Webcam")).await.unwrap();
    h.wait(|e| {
        matches!(e, ObsEvent::Values { values, .. } if values.get(&brb_cam).is_some_and(|v| v["visible"] == 1.0)).then_some(())
    })
    .await;
    let err = h.run(toggle("Game", "Nope")).await.unwrap_err();
    assert_eq!(err, "OBS has no source \"Nope\" in the scene \"Game\"");

    // OBS's refusal comes back as the error.
    let err = h.run(ObsAction::SetScene("Nope".into())).await.unwrap_err();
    assert!(err.contains("No source"), "{err}");

    // Turning it off disconnects.
    h.obs.set_config(ObsConfig { enabled: false, ..config(port, Some("hunter2")) });
    h.wait(|e| matches!(e, ObsEvent::Values { available: false, .. }).then_some(())).await;
    h.status_where(|s| s.state == ObsState::Disabled && s.scenes.is_empty()).await;
    assert_eq!(h.run(ObsAction::Record(SwitchMode::Toggle)).await.unwrap_err(), "OBS control is turned off");
    h.obs.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
async fn reports_password_problems() {
    let port = fake_obs(Fake { password: Some("hunter2") }).await;

    let mut h = Harness::start(config(port, None));
    let s = h.status_where(|s| s.state == ObsState::AuthFailed).await;
    assert_eq!(s.error.as_deref(), Some("OBS needs a password"));

    // A new password reconnects right away.
    h.obs.set_config(config(port, Some("wrong")));
    let s = h.status_where(|s| s.state == ObsState::AuthFailed && s.has_password).await;
    assert_eq!(s.error.as_deref(), Some("OBS refused the password"));

    h.obs.set_config(config(port, Some("hunter2")));
    h.status_where(|s| s.state == ObsState::Connected).await;
    h.obs.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
async fn reports_obs_not_running() {
    // Bind and drop a listener to get a port nothing listens on.
    let port = TcpListener::bind("127.0.0.1:0").await.unwrap().local_addr().unwrap().port();
    let mut h = Harness::start(config(port, None));
    let s = h.status_where(|s| s.error.is_some()).await;
    assert_eq!(s.state, ObsState::Disconnected);
    assert!(!h.obs.available());
    assert_eq!(h.run(ObsAction::Stream(SwitchMode::Toggle)).await.unwrap_err(), "OBS is not connected");
    h.obs.shutdown();
}
