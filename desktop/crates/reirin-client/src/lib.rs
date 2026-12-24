//! Background JSON-RPC client with bounded, acknowledged consumer delivery.
//!
//! Callbacks run on the connection thread. Queue each [`ClientDelivery`] intact
//! into Rune with `AppHandle::update`, then invoke [`ClientDelivery::apply`] at
//! the reducer, not while enqueueing. Blocking [`Client::call`] results likewise
//! remain in [`ClientReply`] until their real consumer invokes its `apply`.
//! Pending encoded UTF-8 frames are capped at [`MAX_PENDING_BYTES`] per client;
//! overflow or an abandoned envelope cancels queued work and reconnects from the
//! last actually applied session prefix. No wire protocol changes are involved.
//!
//! Explicit snapshot/detail blob references are hydrated asynchronously on the
//! same connection, at every referenced size. Managed attaches deliver the full
//! snapshot while retaining their original descriptor reply. Child and
//! background snapshot replies normalize to their direct inline object; detail
//! refs normalize to exact UTF-8 inline strings (including raw_input, with no
//! JSON parsing or quoting).
mod connection;
mod delivery;
mod endpoint;
mod hydration;
mod store;

pub use delivery::{ClientDelivery, ClientReply, MAX_PENDING_BYTES};
pub use endpoint::{Endpoint, find_reirin, home_dir, unix_socket_path, windows_pipe_path};
pub use reirin_protocol;
pub use store::{ApplyOutcome, BackgroundStore, DaemonStore, SessionStore};

use reirin_protocol::RpcError;
use serde_json::Value;
use std::path::PathBuf;
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
    mpsc,
};
use std::time::Duration;

pub type Result<T, E = Error> = std::result::Result<T, E>;
pub type RequestId = u64;

#[derive(Debug)]
pub enum Error {
    Io(std::io::Error),
    Json(serde_json::Error),
    Rpc(RpcError),
    Protocol(String),
    Disconnected,
    Timeout,
}
impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Io(e) => e.fmt(f),
            Self::Json(e) => e.fmt(f),
            Self::Rpc(e) => e.fmt(f),
            Self::Protocol(e) => f.write_str(e),
            Self::Disconnected => f.write_str("daemon disconnected"),
            Self::Timeout => f.write_str("daemon request timed out"),
        }
    }
}
impl std::error::Error for Error {}
impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Self::Io(e)
    }
}
impl From<serde_json::Error> for Error {
    fn from(e: serde_json::Error) -> Self {
        Self::Json(e)
    }
}

#[derive(Clone, Debug)]
pub struct ClientOptions {
    pub endpoint: Option<Endpoint>,
    pub reirin_path: Option<PathBuf>,
    pub locale: Option<String>,
    pub window_label: String,
    /// A fresh local connection is switched to a remote tunnel before initializing
    /// the target daemon. Key trust and encryption remain owned by the local daemon.
    pub machine_id: Option<String>,
    pub autostart: bool,
}
impl Default for ClientOptions {
    fn default() -> Self {
        Self {
            endpoint: None,
            reirin_path: None,
            locale: None,
            window_label: "main".into(),
            machine_id: None,
            autostart: true,
        }
    }
}

#[derive(Clone, Debug)]
pub enum ClientEvent {
    Connected(Value),
    Disconnected(String),
    Reconnecting,
    Stopped,
    Notification {
        method: String,
        params: Value,
    },
    Response {
        id: RequestId,
        result: std::result::Result<Value, RpcError>,
    },
    SessionSnapshot {
        session_id: String,
        snapshot: Value,
    },
    /// Computed attach state, not a sequenced session event. Apply with
    /// `SessionStore::apply_crew` without advancing the replay cursor.
    SessionCrew {
        session_id: String,
        crew: Value,
    },
    DaemonSubscribed {
        seq: u64,
    },
    SessionAttachFailed {
        session_id: String,
        error: RpcError,
    },
    /// Both directions may issue requests; answer this with `Client::respond`.
    ServerRequest {
        id: Value,
        method: String,
        params: Value,
    },
}

#[derive(Clone)]
pub struct Client {
    inner: Arc<Inner>,
}
struct Inner {
    tx: mpsc::Sender<connection::LoopInput>,
    ids: Arc<AtomicU64>,
    delivery: Arc<delivery::DeliveryState>,
}
impl Drop for Inner {
    fn drop(&mut self) {
        self.delivery.close();
        let _ = self
            .tx
            .send(connection::LoopInput::Command(connection::Command::Stop));
    }
}
impl Client {
    /// Starts a background connection, launcher and reconnect loop. The first
    /// successful handshake is reported as `Connected`, not awaited here.
    /// Local connections configure their complete process environment before
    /// initialize. Remote tunnels never forward controller environment values.
    /// Queue the delivery envelope intact and call `apply` only where the event
    /// actually reaches the consumer. Dropping an envelope cancels its epoch;
    /// inspection with `event()` alone does not acknowledge it.
    pub fn connect(
        options: ClientOptions,
        callback: impl Fn(ClientDelivery) + Send + Sync + 'static,
    ) -> Result<Self> {
        Self::connect_inner(
            options,
            callback,
            #[cfg(test)]
            None,
        )
    }

    #[cfg(test)]
    pub(crate) fn connect_with_loop_counter(
        options: ClientOptions,
        loop_counter: Arc<AtomicU64>,
        callback: impl Fn(ClientDelivery) + Send + Sync + 'static,
    ) -> Result<Self> {
        Self::connect_inner(options, callback, Some(loop_counter))
    }

    fn connect_inner(
        options: ClientOptions,
        callback: impl Fn(ClientDelivery) + Send + Sync + 'static,
        #[cfg(test)] loop_counter: Option<Arc<AtomicU64>>,
    ) -> Result<Self> {
        let endpoint = match options.endpoint.clone() {
            Some(e) => e,
            None => Endpoint::discover()?,
        };
        let (tx, rx) = mpsc::channel();
        let worker_tx = tx.clone();
        let ids = Arc::new(AtomicU64::new(1));
        let worker_ids = ids.clone();
        let delivery = delivery::DeliveryState::with_wake(tx.clone());
        let worker_delivery = Arc::clone(&delivery);
        std::thread::Builder::new()
            .name("reirin-connection".into())
            .spawn(move || {
                connection::run(
                    options,
                    endpoint,
                    worker_tx,
                    rx,
                    worker_ids,
                    worker_delivery,
                    Arc::new(callback),
                    #[cfg(test)]
                    loop_counter,
                );
            })?;
        Ok(Self {
            inner: Arc::new(Inner { tx, ids, delivery }),
        })
    }
    /// Queues an RPC without blocking the caller. Session attach requests are
    /// managed for reconnect, including `resume_target` selectors: the returned
    /// snapshot resolves the session ID used by subsequent `since_seq` attaches.
    pub fn request(&self, method: impl Into<String>, params: Value) -> Result<RequestId> {
        let id = self.inner.ids.fetch_add(1, Ordering::Relaxed);
        self.inner
            .tx
            .send(connection::LoopInput::Command(
                connection::Command::Request {
                    id,
                    method: method.into(),
                    params,
                    reply: None,
                },
            ))
            .map_err(|_| Error::Disconnected)?;
        Ok(id)
    }
    /// Never call on the UI or connection callback thread. Requests are not
    /// retried after disconnection, which could execute a side effect twice.
    /// The returned reply retains its frame budget until `ClientReply::apply`
    /// consumes it. RPC errors are inside the reply; connection failures and
    /// timeouts are outer errors. Unlike `request`, a blocking call does not also
    /// emit a redundant `ClientEvent::Response` callback.
    pub fn call(
        &self,
        method: impl Into<String>,
        params: Value,
        timeout: Duration,
    ) -> Result<ClientReply> {
        let id = self.inner.ids.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = mpsc::sync_channel(1);
        self.inner
            .tx
            .send(connection::LoopInput::Command(
                connection::Command::Request {
                    id,
                    method: method.into(),
                    params,
                    reply: Some(tx),
                },
            ))
            .map_err(|_| Error::Disconnected)?;
        match rx.recv_timeout(timeout) {
            Ok(result) => result,
            Err(mpsc::RecvTimeoutError::Timeout) => {
                let _ = self.inner.tx.send(connection::LoopInput::Command(
                    connection::Command::Forget(id),
                ));
                Err(Error::Timeout)
            }
            Err(_) => Err(Error::Disconnected),
        }
    }
    pub fn attach(&self, session_id: impl Into<String>) -> Result<()> {
        self.inner
            .tx
            .send(connection::LoopInput::Command(connection::Command::Attach(
                session_id.into(),
            )))
            .map_err(|_| Error::Disconnected)
    }
    pub fn detach(&self, session_id: impl Into<String>) -> Result<()> {
        self.inner
            .tx
            .send(connection::LoopInput::Command(connection::Command::Detach(
                session_id.into(),
            )))
            .map_err(|_| Error::Disconnected)
    }
    pub fn reconnect(&self) -> Result<()> {
        self.inner
            .tx
            .send(connection::LoopInput::Command(
                connection::Command::Reconnect,
            ))
            .map_err(|_| Error::Disconnected)
    }
    pub fn respond(&self, id: Value, result: std::result::Result<Value, RpcError>) -> Result<()> {
        self.inner
            .tx
            .send(connection::LoopInput::Command(
                connection::Command::Respond { id, result },
            ))
            .map_err(|_| Error::Disconnected)
    }
}
