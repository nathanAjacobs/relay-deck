//! The local IPC server the desktop GUI talks to: a named pipe readable only
//! by the current user, carrying `u32` little-endian length-prefixed JSON.

#[cfg(windows)]
use anyhow::bail;
use anyhow::Result;
use relay_model::ipc::{IpcEvent, IpcRequest, IpcResponse, MAX_FRAME, PIPE_BASE_NAME};
use serde_json::Value;
use std::future::Future;
use std::io;
use std::sync::Arc;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{broadcast, mpsc};

#[cfg(windows)]
mod win;

/// Handles one IPC method call.
pub trait Handler: Send + Sync + 'static {
    fn handle(&self, method: String, params: Value) -> impl Future<Output = Result<Value, String>> + Send;
}

/// `\\.\pipe\RelayDeck.Core.<user SID>`.
#[cfg(windows)]
pub fn default_pipe_name() -> Result<String> {
    Ok(format!(r"\\.\pipe\{PIPE_BASE_NAME}.{}", win::current_user_sid()?))
}

pub async fn read_frame<R: AsyncRead + Unpin>(r: &mut R) -> io::Result<Option<Vec<u8>>> {
    let mut len = [0u8; 4];
    match r.read_exact(&mut len).await {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let len = u32::from_le_bytes(len) as usize;
    if len > MAX_FRAME {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "IPC frame too large"));
    }
    let mut buf = vec![0u8; len];
    r.read_exact(&mut buf).await?;
    Ok(Some(buf))
}

pub async fn write_frame<W: AsyncWrite + Unpin>(w: &mut W, body: &[u8]) -> io::Result<()> {
    let mut frame = Vec::with_capacity(body.len() + 4);
    frame.extend_from_slice(&(body.len() as u32).to_le_bytes());
    frame.extend_from_slice(body);
    w.write_all(&frame).await?;
    w.flush().await
}

/// Error returned by [`serve`] when another core already owns the pipe.
#[derive(Debug)]
pub struct AlreadyRunning;

impl std::fmt::Display for AlreadyRunning {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Relay Deck core is already running")
    }
}
impl std::error::Error for AlreadyRunning {}

/// The pipe, created and owned by this process.
#[cfg(windows)]
pub struct PipeListener {
    name: String,
    security: win::OwnerOnlySecurity,
    next: tokio::net::windows::named_pipe::NamedPipeServer,
}

#[cfg(windows)]
impl PipeListener {
    /// Creates the first instance of the pipe. Fails with [`AlreadyRunning`]
    /// if another process owns the name.
    pub fn bind(pipe_name: &str) -> Result<Self> {
        let security = win::OwnerOnlySecurity::new()?;
        let next = match Self::create(pipe_name, &security, true) {
            Ok(s) => s,
            // ERROR_ACCESS_DENIED / ERROR_PIPE_BUSY: the name is taken.
            Err(e) if matches!(e.raw_os_error(), Some(5) | Some(231)) => return Err(AlreadyRunning.into()),
            Err(e) => bail!("cannot create IPC pipe: {e}"),
        };
        Ok(Self { name: pipe_name.to_string(), security, next })
    }

    fn create(
        name: &str,
        security: &win::OwnerOnlySecurity,
        first: bool,
    ) -> io::Result<tokio::net::windows::named_pipe::NamedPipeServer> {
        use tokio::net::windows::named_pipe::{PipeMode, ServerOptions};
        let mut opts = ServerOptions::new();
        opts.first_pipe_instance(first).reject_remote_clients(true).pipe_mode(PipeMode::Byte).max_instances(8);
        // SAFETY: the attributes and their descriptor outlive this call.
        unsafe { opts.create_with_security_attributes_raw(name, security.as_ptr()) }
    }

    /// Accepts GUI connections until an error occurs.
    pub async fn run<H: Handler>(mut self, handler: Arc<H>, events: broadcast::Sender<IpcEvent>) -> Result<()> {
        tracing::info!("IPC listening on {}", self.name);
        loop {
            self.next.connect().await?;
            let fresh = Self::create(&self.name, &self.security, false)?;
            let client = std::mem::replace(&mut self.next, fresh);
            let (handler, events) = (handler.clone(), events.subscribe());
            tokio::spawn(async move {
                if let Err(e) = serve_client(client, handler, events).await {
                    tracing::debug!("IPC client ended: {e}");
                }
            });
        }
    }
}

/// [`PipeListener::bind`] followed by [`PipeListener::run`].
#[cfg(windows)]
pub async fn serve<H: Handler>(pipe_name: &str, handler: Arc<H>, events: broadcast::Sender<IpcEvent>) -> Result<()> {
    PipeListener::bind(pipe_name)?.run(handler, events).await
}

/// Runs the request/response/event protocol over one connected stream.
pub async fn serve_client<S, H>(stream: S, handler: Arc<H>, mut events: broadcast::Receiver<IpcEvent>) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Send + 'static,
    H: Handler,
{
    let (mut r, mut w) = tokio::io::split(stream);
    let (tx, mut rx) = mpsc::channel::<Vec<u8>>(64);

    let writer = tokio::spawn(async move {
        loop {
            let body = tokio::select! {
                m = rx.recv() => match m { Some(b) => b, None => break },
                e = events.recv() => match e {
                    Ok(e) => serde_json::to_vec(&e).expect("event serializes"),
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(broadcast::error::RecvError::Closed) => break,
                },
            };
            if write_frame(&mut w, &body).await.is_err() {
                break;
            }
        }
    });

    let result = loop {
        let frame = match read_frame(&mut r).await {
            Ok(Some(f)) => f,
            Ok(None) => break Ok(()),
            Err(e) => break Err(e),
        };
        let request: IpcRequest = match serde_json::from_slice(&frame) {
            Ok(r) => r,
            Err(e) => break Err(io::Error::new(io::ErrorKind::InvalidData, e)),
        };
        let (handler, tx) = (handler.clone(), tx.clone());
        tokio::spawn(async move {
            let response = match handler.handle(request.method, request.params).await {
                Ok(result) => IpcResponse { id: request.id, result: Some(result), error: None },
                Err(error) => IpcResponse { id: request.id, result: None, error: Some(error) },
            };
            let _ = tx.send(serde_json::to_vec(&response).expect("response serializes")).await;
        });
    };
    drop(tx);
    writer.abort();
    result
}
