//! Golden JSON shared with the Dart package: every fixture must parse into the
//! Rust types and serialize back to the identical JSON.

use relay_model::ipc::{AudioStatus, IpcEvent, IpcRequest, IpcResponse, ObsStatus, SetObsSettingsParams, StateSnapshot};
use relay_model::wire::NetMessage;
use relay_model::{Arrangement, Library};
use serde::{de::DeserializeOwned, Serialize};
use serde_json::Value;

fn fixture(name: &str) -> Value {
    let path = format!("{}/../../../protocol/fixtures/{name}", env!("CARGO_MANIFEST_DIR"));
    serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap()
}

fn round_trip<T: DeserializeOwned + Serialize>(v: &Value) -> T {
    let typed: T = serde_json::from_value(v.clone()).unwrap_or_else(|e| panic!("{e}: {v}"));
    assert_eq!(&serde_json::to_value(&typed).unwrap(), v);
    typed
}

#[test]
fn library_fixture() {
    let library: Library = round_trip(&fixture("library.json"));
    library.validate().unwrap();
}

#[test]
fn arrangement_fixture() {
    let arrangement: Arrangement = round_trip(&fixture("arrangement.json"));
    arrangement.validate().unwrap();
    // Every widget points at a control of the library fixture.
    let library: Library = serde_json::from_value(fixture("library.json")).unwrap();
    let mut pruned = arrangement.clone();
    assert!(!pruned.retain_controls(&library.ids()));
}

#[test]
fn net_message_fixtures() {
    let all = fixture("net_messages.json");
    let msgs: Vec<NetMessage> = all.as_array().unwrap().iter().map(round_trip).collect();
    for (m, v) in msgs.iter().zip(all.as_array().unwrap()) {
        assert_eq!(m.kind(), v["type"]);
    }
}

#[test]
fn ipc_fixtures() {
    let f = fixture("ipc_messages.json");
    for r in f["requests"].as_array().unwrap() {
        let req: IpcRequest = round_trip(r);
        if req.method == "setObsSettings" {
            round_trip::<SetObsSettingsParams>(&req.params);
        }
    }
    for r in f["responses"].as_array().unwrap() {
        let resp: IpcResponse = round_trip(r);
        if resp.id == 1 {
            round_trip::<StateSnapshot>(resp.result.as_ref().unwrap());
        }
    }
    for e in f["events"].as_array().unwrap() {
        let event: IpcEvent = round_trip(e);
        if event.event == "audioChanged" {
            round_trip::<AudioStatus>(&event.data);
        }
        if event.event == "obsChanged" {
            round_trip::<ObsStatus>(&event.data);
        }
    }
}
