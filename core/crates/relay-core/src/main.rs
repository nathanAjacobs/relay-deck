// Release builds run without a console window; logs go to a file.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use anyhow::Result;
use relay_core::{store, App};
use relay_input::SystemExecutor;
use std::process::ExitCode;
use std::sync::Arc;
use tracing_subscriber::{fmt, prelude::*, EnvFilter};

#[cfg(windows)]
mod tray;

const USAGE: &str = "relay-deck-core [--no-tray]\n\n\
  Runs the Relay Deck background service for the current user.\n\
  --no-tray   do not show a notification-area icon (Ctrl+C to stop)\n\n\
  Environment: RELAYDECK_DATA_DIR overrides the data folder; RUST_LOG sets the log level.";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.iter().any(|a| a == "--help" || a == "-h") {
        println!("{USAGE}");
        return ExitCode::SUCCESS;
    }
    let tray = !args.iter().any(|a| a == "--no-tray");

    let _log_guard = init_logging();
    match run(tray) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) if e.downcast_ref::<relay_ipc::AlreadyRunning>().is_some() => {
            tracing::info!("{e}; exiting");
            ExitCode::from(2)
        }
        Err(e) => {
            tracing::error!("fatal: {e:#}");
            ExitCode::FAILURE
        }
    }
}

fn init_logging() -> tracing_appender::non_blocking::WorkerGuard {
    let file = tracing_appender::rolling::daily(store::logs_dir(), "core.log");
    let (file, guard) = tracing_appender::non_blocking(file);
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    tracing_subscriber::registry()
        .with(filter)
        .with(fmt::layer().with_writer(std::io::stderr))
        .with(fmt::layer().with_ansi(false).with_writer(file))
        .init();
    guard
}

#[cfg(windows)]
fn run(tray: bool) -> Result<()> {
    let runtime = tokio::runtime::Runtime::new()?;
    // Tokio's named pipes must be created inside the runtime context.
    let _guard = runtime.enter();

    // Claim the pipe first: if another core is running, leave before touching the port.
    let listener = relay_ipc::PipeListener::bind(&relay_ipc::default_pipe_name()?)?;
    let dir = store::data_dir();
    tracing::info!("data folder: {}", dir.display());
    let audio: Option<Box<dyn relay_voicemeeter::Remote>> = match relay_voicemeeter::DllRemote::load() {
        Ok(remote) => Some(Box::new(remote)),
        Err(e) => {
            tracing::info!("Voicemeeter control is off: {e}");
            None
        }
    };
    let app = runtime.block_on(App::start(dir, Arc::new(SystemExecutor::new()), audio, true))?;

    let (stop_tx, stop_rx) = std::sync::mpsc::channel::<Result<()>>();
    let ipc_stop = stop_tx.clone();
    let ipc_app = app.clone();
    runtime.spawn(async move {
        let result = listener.run(ipc_app.clone(), ipc_app.ipc_events()).await;
        let _ = ipc_stop.send(result);
    });

    let result = if tray {
        tray::run(stop_rx, || {
            // Open GUIs would otherwise just restart the core; tell them to
            // exit, and give the pipe writers a moment to deliver it.
            app.announce_quit();
            std::thread::sleep(std::time::Duration::from_millis(300));
        })
    } else {
        runtime.spawn(async move {
            let _ = tokio::signal::ctrl_c().await;
            let _ = stop_tx.send(Ok(()));
        });
        stop_rx.recv().unwrap_or(Ok(()))
    };

    app.shutdown();
    runtime.shutdown_timeout(std::time::Duration::from_secs(2));
    result
}

#[cfg(not(windows))]
fn run(_tray: bool) -> Result<()> {
    anyhow::bail!("Relay Deck core only runs on Windows")
}
