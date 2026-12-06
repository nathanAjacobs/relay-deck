#![cfg(windows)]

use relay_ipc::{read_frame, serve, write_frame, Handler};
use relay_model::ipc::{IpcEvent, IpcResponse};
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Duration;
use tokio::net::windows::named_pipe::ClientOptions;
use tokio::sync::broadcast;

struct Echo;

impl Handler for Echo {
    async fn handle(&self, method: String, params: Value) -> Result<Value, String> {
        match method.as_str() {
            "echo" => Ok(params),
            other => Err(format!("unknown method \"{other}\"")),
        }
    }
}

#[tokio::test]
async fn request_response_and_events() {
    let name = format!(r"\\.\pipe\RelayDeck.Test.{}", std::process::id());
    let (events, _) = broadcast::channel(8);
    let server_events = events.clone();
    let server_name = name.clone();
    tokio::spawn(async move { serve(&server_name, Arc::new(Echo), server_events).await });

    // A second server on the same name must be refused.
    tokio::time::sleep(Duration::from_millis(100)).await;
    let second = serve(&name, Arc::new(Echo), events.clone()).await;
    let err = second.unwrap_err();
    assert!(err.downcast_ref::<relay_ipc::AlreadyRunning>().is_some(), "{err:?}");

    let mut client = ClientOptions::new().open(&name).unwrap();
    write_frame(&mut client, br#"{"id":1,"method":"echo","params":{"x":1}}"#).await.unwrap();
    let resp: IpcResponse = serde_json::from_slice(&read_frame(&mut client).await.unwrap().unwrap()).unwrap();
    assert_eq!(resp.id, 1);
    assert_eq!(resp.result, Some(json!({"x": 1})));

    write_frame(&mut client, br#"{"id":2,"method":"nope"}"#).await.unwrap();
    let resp: IpcResponse = serde_json::from_slice(&read_frame(&mut client).await.unwrap().unwrap()).unwrap();
    assert_eq!(resp.error.as_deref(), Some("unknown method \"nope\""));

    events.send(IpcEvent { event: "layoutChanged".into(), data: Value::Null }).unwrap();
    let ev: IpcEvent = serde_json::from_slice(&read_frame(&mut client).await.unwrap().unwrap()).unwrap();
    assert_eq!(ev.event, "layoutChanged");
}
