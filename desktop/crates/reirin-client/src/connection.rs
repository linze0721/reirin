//! Owns wire envelopes and replay cursors; callback consumers own full projections.
//! Resume selectors resolve once; reconnects replay by the returned session identity.
//! Local wires capture their process environment before initialize; tunnels never send it.
//! Attach crew refreshes are unsequenced callback projections, not replay events.
//! Blob resources hydrate serially on this wire before their logical inline delivery.
use crate::delivery::{DeliveryState, FrameCompletion, FrameLease, FrameProgress, SessionCursor};
use crate::hydration::{self, Hydrated, Job, ResponseKind};
use crate::{
    ClientDelivery, ClientEvent, ClientOptions, ClientReply, Endpoint, Error, RequestId, Result,
    endpoint,
};
use reirin_protocol::RpcError;
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::io::{BufRead, BufReader, Write};
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
    mpsc,
};
use std::time::{Duration, Instant};

const MAX_LINE: usize = 16 * 1024 * 1024;
type Reply = mpsc::SyncSender<Result<ClientReply>>;
pub(crate) enum Command {
    Request {
        id: RequestId,
        method: String,
        params: Value,
        reply: Option<Reply>,
    },
    Attach(String),
    Detach(String),
    Forget(RequestId),
    Respond {
        id: Value,
        result: std::result::Result<Value, RpcError>,
    },
    Reconnect,
    Stop,
}
enum AttachmentIntent {
    Session(String),
    Resume,
}
enum ResourceRequest {
    ChildSnapshot(String),
    BackgroundSnapshot(String),
    BlockDetail,
    FileReview,
}
struct Pending {
    reply: Option<Reply>,
    attach: Option<AttachmentIntent>,
    subscribe: bool,
    public: bool,
    resource: Option<ResourceRequest>,
}
impl Pending {
    fn hydration_target(&self) -> Option<(ResponseKind, Option<&str>)> {
        match &self.attach {
            Some(AttachmentIntent::Session(session)) => Some((ResponseKind::Attach, Some(session))),
            Some(AttachmentIntent::Resume) => Some((ResponseKind::Attach, None)),
            None => match &self.resource {
                Some(ResourceRequest::ChildSnapshot(child)) => {
                    Some((ResponseKind::ChildSnapshot, Some(child)))
                }
                Some(ResourceRequest::BackgroundSnapshot(turn)) => {
                    Some((ResponseKind::BackgroundSnapshot, Some(turn)))
                }
                Some(ResourceRequest::BlockDetail) => Some((ResponseKind::BlockDetail, None)),
                Some(ResourceRequest::FileReview) => Some((ResponseKind::FileReview, None)),
                None => None,
            },
        }
    }
}
struct Frame {
    value: Value,
    lease: FrameLease,
    materialized: Option<Hydrated>,
}
struct HydrationJob {
    id: RequestId,
    frame: Frame,
    job: Job,
    deferred: VecDeque<Frame>,
}
struct Wire {
    stream: endpoint::Stream,
    incoming: mpsc::Receiver<Result<Frame>>,
    epoch: u64,
    _reader_thread: std::thread::JoinHandle<()>,
}
impl Drop for Wire {
    fn drop(&mut self) {
        self.stream.interrupt();
        #[cfg(windows)]
        {
            use std::os::windows::io::AsRawHandle;
            // SAFETY: JoinHandle retains the live thread handle. File::read uses
            // synchronous I/O, which must be cancelled on the issuing thread.
            unsafe {
                windows_sys::Win32::System::IO::CancelSynchronousIo(
                    self._reader_thread.as_raw_handle(),
                );
            }
        }
    }
}
impl Wire {
    fn open(stream: endpoint::Stream, state: &Arc<DeliveryState>) -> Result<Self> {
        let reader = stream.try_clone()?;
        let epoch = state.epoch();
        let state = state.clone();
        // Nonblocking sends are byte-bounded by leases, including deliveries queued
        // in the UI. The reader never waits for the consumer or drops a valid prefix.
        let (tx, incoming) = mpsc::channel();
        let reader_thread = std::thread::Builder::new()
            .name("reirin-socket-reader".into())
            .spawn(move || {
                let mut reader = BufReader::new(reader);
                while state.is_current(epoch) {
                    let next = match read_line(&mut reader) {
                        Ok((value, bytes)) => {
                            let Some(lease) = state.reserve(epoch, bytes) else {
                                break;
                            };
                            Ok(Frame {
                                value,
                                lease,
                                materialized: None,
                            })
                        }
                        Err(error) => Err(error),
                    };
                    let stop = next.is_err();
                    if tx.send(next).is_err() || stop {
                        break;
                    }
                }
            })?;
        Ok(Self {
            stream,
            incoming,
            epoch,
            _reader_thread: reader_thread,
        })
    }
    fn send(&mut self, value: &Value) -> Result<()> {
        let bytes = serde_json::to_vec(value)?;
        if bytes.len() > MAX_LINE {
            return Err(Error::Protocol("protocol line exceeds 16 MiB".into()));
        }
        self.stream.write_all(&bytes)?;
        self.stream.write_all(b"\n")?;
        self.stream.flush()?;
        Ok(())
    }
    fn rpc(&mut self, method: &str, params: Value) -> Result<Frame> {
        let mut value = json!({"jsonrpc":"2.0","id":0,"method":method});
        value["params"] = params;
        self.send(&value)?;
        let deadline = Instant::now() + Duration::from_millis(3000);
        loop {
            let Frame { value, lease, .. } = self
                .incoming
                .recv_timeout(deadline.saturating_duration_since(Instant::now()))
                .map_err(|_| Error::Timeout)??;
            if value.get("id") == Some(&json!(0)) {
                return Ok(Frame {
                    value: response(value).map_err(Error::Rpc)?,
                    lease,
                    materialized: None,
                });
            }
            // Handshake is before subscription, so an unsolicited server request
            // is rejected rather than hanging the remote peer.
            if let (Some(id), Some(_)) = (value.get("id"), value.get("method")) {
                self.send(&json!({"jsonrpc":"2.0","id":id,"error":{"code":-32601,"message":"client is initializing"}}))?;
            }
        }
    }
}
fn read_line(reader: &mut impl BufRead) -> Result<(Value, usize)> {
    let mut line = Vec::new();
    loop {
        let chunk = reader.fill_buf()?;
        if chunk.is_empty() {
            return Err(Error::Disconnected);
        }
        let end = chunk.iter().position(|b| *b == b'\n');
        let count = end.map_or(chunk.len(), |n| n + 1);
        if line.len() + count > MAX_LINE + 1 {
            return Err(Error::Protocol("protocol line exceeds 16 MiB".into()));
        }
        line.extend_from_slice(&chunk[..count]);
        reader.consume(count);
        if end.is_some() {
            break;
        }
    }
    let value: Value = serde_json::from_slice(&line)?;
    if value.get("jsonrpc").and_then(Value::as_str) != Some("2.0") || !value.is_object() {
        return Err(Error::Protocol("invalid JSON-RPC envelope".into()));
    }
    Ok((value, line.len()))
}
fn response(mut value: Value) -> std::result::Result<Value, RpcError> {
    if let Some(error) = value.get_mut("error") {
        return Err(serde_json::from_value(error.take())
            .unwrap_or_else(|error| protocol_error(error.to_string())));
    }
    value
        .get_mut("result")
        .map(Value::take)
        .ok_or_else(|| protocol_error("response has no result"))
}
fn local_error(message: impl Into<String>) -> RpcError {
    RpcError {
        code: -32000,
        message: message.into(),
        data: Some(json!({"code":"client_disconnected"})),
    }
}
fn protocol_error(message: impl Into<String>) -> RpcError {
    RpcError {
        code: -32603,
        message: message.into(),
        data: Some(json!({"code":"client_protocol_error"})),
    }
}
fn initialize(options: &ClientOptions) -> Value {
    json!({"protocolVersion":1,"clientInfo":{"name":"reirin-desktop","version":env!("CARGO_PKG_VERSION")},
        "_meta":{"reirin":{"reirin_protocol":1,"client_kind":"desktop","locale":options.locale,
            "window_label":options.window_label,"capabilities":["interactions","drafts","blobs","remote","visuals"]}}})
}
fn configure_local(wire: &mut Wire, options: &ClientOptions) -> Result<()> {
    if options.machine_id.is_some() {
        return Ok(());
    }
    let mut environment = serde_json::Map::new();
    for (name, value) in std::env::vars_os() {
        let name = name.into_string().map_err(|_| {
            Error::Protocol(
                "cannot configure local connection: process environment has a non-UTF-8 variable name"
                    .into(),
            )
        })?;
        let value = value.into_string().map_err(|_| {
            Error::Protocol(format!(
                "cannot configure local connection: process environment variable {name:?} has a non-UTF-8 value"
            ))
        })?;
        environment.insert(name, Value::String(value));
    }
    let mut params = json!({});
    params["environment"] = Value::Object(environment);
    wire.rpc("_reirin/connection/configure", params)?;
    Ok(())
}
fn connect(
    options: &ClientOptions,
    endpoint: &Endpoint,
    state: &Arc<DeliveryState>,
) -> Result<(Wire, Frame)> {
    let stream = endpoint::ensure(endpoint, options.reirin_path.as_deref(), options.autostart)?;
    let mut wire = Wire::open(stream, state)?;
    configure_local(&mut wire, options)?;
    let mut initialized = wire.rpc("initialize", initialize(options));
    if let Err(Error::Rpc(error)) = &initialized {
        let mismatch = error
            .data
            .as_ref()
            .is_some_and(|data| data["code"] == "daemon_version_mismatch" && data["idle"] == true);
        if mismatch && options.autostart {
            wire.rpc("_reirin/daemon/stop", json!({"force":false}))?;
            drop(wire);
            let deadline = Instant::now() + Duration::from_millis(3000);
            while endpoint::Stream::connect(endpoint).is_ok() {
                if Instant::now() >= deadline {
                    return Err(Error::Rpc(error.clone()));
                }
                std::thread::sleep(Duration::from_millis(25));
            }
            wire = Wire::open(
                endpoint::ensure(endpoint, options.reirin_path.as_deref(), true)?,
                state,
            )?;
            configure_local(&mut wire, options)?;
            initialized = wire.rpc("initialize", initialize(options));
        }
    }
    let mut initialized = initialized?;
    if let Some(machine_id) = &options.machine_id {
        wire.rpc("_reirin/remote/connect", json!({"machine_id":machine_id}))?;
        initialized = wire.rpc("initialize", initialize(options))?;
    }
    let major = initialized
        .value
        .pointer("/_meta/reirin/reirin_protocol")
        .and_then(Value::as_u64);
    if major != Some(1) {
        return Err(Error::Protocol(
            "daemon did not negotiate reirin protocol 1".into(),
        ));
    }
    Ok((wire, initialized))
}

pub(crate) fn run(
    options: ClientOptions,
    endpoint: Endpoint,
    commands: mpsc::Receiver<Command>,
    ids: Arc<AtomicU64>,
    state: Arc<DeliveryState>,
    callback: Arc<dyn Fn(ClientDelivery) + Send + Sync>,
) {
    let mut attached = BTreeSet::<String>::new();
    let mut session_cursors = BTreeMap::<String, u64>::new();
    let mut applied_cursors = BTreeMap::<String, Arc<SessionCursor>>::new();
    let mut daemon_seq = 0_u64;
    let mut delay = Duration::from_millis(100);
    loop {
        // Failed-connect statuses are consumer-owned too. Do not accumulate a
        // fresh pair on every retry while the UI still holds the previous pair.
        while !state.wait_for_drain_timeout(Duration::from_millis(10)) {
            match commands.try_recv() {
                Ok(Command::Stop) | Err(mpsc::TryRecvError::Disconnected) => return,
                Ok(Command::Attach(session)) => {
                    attached.insert(session);
                }
                Ok(Command::Detach(session)) => {
                    attached.remove(&session);
                    session_cursors.remove(&session);
                    applied_cursors.remove(&session);
                }
                Ok(Command::Request { id, reply, .. }) => {
                    fail(id, reply, "daemon disconnected", true, &state, &callback);
                }
                Ok(Command::Forget(_))
                | Ok(Command::Respond { .. })
                | Ok(Command::Reconnect)
                | Err(mpsc::TryRecvError::Empty) => {}
            }
        }
        let (mut wire, initialized) = match connect(&options, &endpoint, &state) {
            Ok(connection) => connection,
            Err(error) => {
                emit(
                    &state,
                    &callback,
                    ClientEvent::Disconnected(error.to_string()),
                );
                emit(&state, &callback, ClientEvent::Reconnecting);
                if !wait_backoff(
                    delay,
                    &commands,
                    &mut attached,
                    &mut session_cursors,
                    &mut applied_cursors,
                    &state,
                    &callback,
                ) {
                    return;
                }
                delay = (delay * 2).min(Duration::from_secs(2));
                continue;
            }
        };
        let Frame { value, lease, .. } = initialized;
        callback(lease.delivery(ClientEvent::Connected(value)));
        drop(lease);
        let mut pending = BTreeMap::<RequestId, Pending>::new();
        let mut syncing = BTreeSet::<String>::new();
        let mut daemon_syncing = true;
        let mut daemon_stopped = false;
        let mut synced = false;
        let mut budget_resync = false;
        let mut hydration_jobs = VecDeque::<HydrationJob>::new();
        let mut chunk_requests = BTreeMap::<RequestId, RequestId>::new();
        let mut ready = VecDeque::<Frame>::new();
        let mut materialized_pending: Option<FrameCompletion> = None;
        let setup = (|| -> Result<()> {
            subscribe(&mut wire, &ids, &mut pending)?;
            for session in &attached {
                let since = applied_cursors
                    .get(session)
                    .and_then(|cursor| cursor.applied());
                attach(&mut wire, &ids, &mut pending, session, since)?;
                syncing.insert(session.clone());
            }
            Ok(())
        })();
        let failure = if let Err(error) = setup {
            error
        } else {
            'connected: loop {
                if materialized_pending
                    .as_ref()
                    .is_some_and(FrameCompletion::is_complete)
                {
                    materialized_pending = None;
                }
                if materialized_pending.is_none()
                    && chunk_requests.is_empty()
                    && let Some(task) = hydration_jobs.front()
                    && let Err(error) = request_chunk(&mut wire, &ids, &mut chunk_requests, task)
                {
                    break 'connected error;
                }
                for _ in 0..128 {
                    if !state.is_current(wire.epoch) {
                        budget_resync = true;
                        break 'connected Error::Protocol(
                            "pending delivery byte budget requires resync".into(),
                        );
                    }
                    let frame = if let Some(frame) = ready.pop_front() {
                        frame
                    } else {
                        match wire.incoming.try_recv() {
                            Ok(Ok(frame)) => frame,
                            Ok(Err(error)) => break 'connected error,
                            Err(mpsc::TryRecvError::Disconnected) => {
                                break 'connected Error::Disconnected;
                            }
                            Err(mpsc::TryRecvError::Empty) => break,
                        }
                    };
                    if frame.value.get("method").and_then(Value::as_str)
                        == Some("_reirin/session/event")
                        && let Some(session) = frame
                            .value
                            .pointer("/params/session_id")
                            .and_then(Value::as_str)
                        && let Some(task) = hydration_jobs.iter_mut().find(|task| {
                            matches!(task.job.kind(), ResponseKind::Attach)
                                && task.job.target_id() == Some(session)
                        })
                    {
                        let Some(seq) = frame.value.pointer("/params/seq").and_then(Value::as_u64)
                        else {
                            break 'connected Error::Protocol(
                                "session event has no unsigned seq during snapshot hydration"
                                    .into(),
                            );
                        };
                        if seq > task.job.snapshot_seq().unwrap() {
                            task.deferred.push_back(frame);
                        }
                        continue;
                    }
                    if let Some(id) = frame.value.get("id").and_then(Value::as_u64) {
                        if let Some(owner) = chunk_requests.remove(&id) {
                            let Frame { value, lease, .. } = frame;
                            let chunk = match response(value) {
                                Ok(chunk) => chunk,
                                Err(error) => break 'connected Error::Rpc(error),
                            };
                            let Some(task) =
                                hydration_jobs.front_mut().filter(|task| task.id == owner)
                            else {
                                break 'connected Error::Protocol(
                                    "blob chunk has no active resource job".into(),
                                );
                            };
                            let appended = task.job.append(&chunk);
                            // Appending consumes these bytes into the admitted resource;
                            // never retain all chunk leases alongside a large result.
                            drop(chunk);
                            drop(lease);
                            let done = match appended {
                                Ok(done) => done,
                                Err(error) => break 'connected error,
                            };
                            if done {
                                let task = hydration_jobs.pop_front().unwrap();
                                let materialized = match task.job.finish() {
                                    Ok(materialized) => materialized,
                                    Err(error) => break 'connected error,
                                };
                                let mut root = task.frame;
                                root.materialized = Some(materialized);
                                materialized_pending = Some(root.lease.completion());
                                ready.push_back(root);
                                ready.extend(task.deferred);
                            }
                            continue;
                        }
                        if frame.materialized.is_none()
                            && let Some(result) = frame.value.get("result")
                            && let Some(entry) = pending.get(&id)
                            && let Some((kind, expected)) = entry.hydration_target()
                        {
                            if hydration_jobs.iter().any(|task| task.id == id) {
                                continue;
                            }
                            let job = match hydration::begin(kind, result, expected) {
                                Ok(job) => job,
                                Err(error) => break 'connected error,
                            };
                            if let Some(job) = job {
                                if matches!(kind, ResponseKind::Attach) {
                                    let session = job.target_id().unwrap();
                                    if matches!(&entry.attach, Some(AttachmentIntent::Resume)) {
                                        attached.insert(session.to_owned());
                                    }
                                    syncing.insert(session.to_owned());
                                    applied_cursors
                                        .entry(session.to_owned())
                                        .or_insert_with(SessionCursor::new);
                                }
                                hydration_jobs.push_back(HydrationJob {
                                    id,
                                    frame,
                                    job,
                                    deferred: VecDeque::new(),
                                });
                                continue;
                            }
                        }
                    }
                    let Frame {
                        mut value,
                        mut lease,
                        materialized,
                    } = frame;
                    if let Some(Value::String(method)) = value.get_mut("method").map(Value::take) {
                        let params = value
                            .get_mut("params")
                            .map(Value::take)
                            .unwrap_or(Value::Null);
                        if let Some(id) = value.get_mut("id") {
                            callback(lease.delivery(ClientEvent::ServerRequest {
                                id: id.take(),
                                method,
                                params,
                            }));
                            continue;
                        }
                        if method == "_reirin/session/event" {
                            if let Some(session) = params["session_id"].as_str() {
                                if syncing.contains(session) {
                                    continue;
                                }
                                let seq = params.get("seq").and_then(Value::as_u64);
                                match (session_cursors.get_mut(session), seq) {
                                    (Some(current), Some(seq)) if seq <= *current => continue,
                                    (Some(current), Some(seq))
                                        if current.checked_add(1) == Some(seq) =>
                                    {
                                        *current = seq;
                                    }
                                    _ => {
                                        if let Err(error) =
                                            attach(&mut wire, &ids, &mut pending, session, None)
                                        {
                                            break 'connected error;
                                        }
                                        syncing.insert(session.into());
                                        continue;
                                    }
                                }
                                lease.set_progress(FrameProgress::Event {
                                    cursor: applied_cursors.get(session).unwrap().clone(),
                                    seq: seq.unwrap(),
                                });
                            }
                        } else if method == "_reirin/daemon/event" {
                            if params.get("type").and_then(Value::as_str) == Some("daemon_stopping")
                            {
                                daemon_stopped = true;
                            }
                            if daemon_syncing {
                                continue;
                            }
                            match params.get("seq").and_then(Value::as_u64) {
                                Some(seq) if seq <= daemon_seq => continue,
                                Some(seq) if daemon_seq.checked_add(1) == Some(seq) => {
                                    daemon_seq = seq;
                                }
                                _ => {
                                    if let Err(error) = subscribe(&mut wire, &ids, &mut pending) {
                                        break 'connected error;
                                    }
                                    daemon_syncing = true;
                                    continue;
                                }
                            }
                        }
                        callback(lease.delivery(ClientEvent::Notification { method, params }));
                    } else if let Some(id) = value["id"].as_u64() {
                        let mut result = response(value);
                        if let Some(entry) = pending.remove(&id) {
                            let mut materialized_snapshot = None;
                            if let Some(materialized) = materialized {
                                match materialized {
                                    Hydrated::Snapshot(snapshot) if entry.attach.is_some() => {
                                        materialized_snapshot = Some(snapshot);
                                    }
                                    Hydrated::Snapshot(snapshot) => result = Ok(snapshot),
                                    Hydrated::Review(review) => result = Ok(review),
                                    Hydrated::Detail(fields) => {
                                        let Ok(value) = &mut result else {
                                            break 'connected Error::Protocol(
                                                "materialized detail has no successful descriptor"
                                                    .into(),
                                            );
                                        };
                                        let Some(value) = value.as_object_mut() else {
                                            break 'connected Error::Protocol(
                                                "materialized detail descriptor is not an object"
                                                    .into(),
                                            );
                                        };
                                        for field in fields {
                                            value.remove(field.blob_field);
                                            value.insert(
                                                field.inline_field.into(),
                                                Value::String(field.text),
                                            );
                                        }
                                    }
                                }
                            }
                            if entry.subscribe
                                && let Ok(result) = &result
                            {
                                let Some(seq) = result["seq"].as_u64() else {
                                    break 'connected Error::Protocol(
                                        "daemon subscription has no seq".into(),
                                    );
                                };
                                daemon_seq = seq;
                                daemon_syncing = false;
                                callback(lease.delivery(ClientEvent::DaemonSubscribed { seq }));
                            }
                            if let Some(attachment) = entry.attach {
                                if let AttachmentIntent::Session(session) = &attachment {
                                    syncing.remove(session);
                                }
                                let resuming = matches!(&attachment, AttachmentIntent::Resume);
                                match result {
                                    Ok(mut value) => {
                                        let Some(resolved) = value
                                            .get("session_id")
                                            .and_then(Value::as_str)
                                            .filter(|id| !id.is_empty())
                                        else {
                                            break 'connected Error::Protocol(
                                                "attach result has no nonempty session_id".into(),
                                            );
                                        };
                                        let session = match attachment {
                                            AttachmentIntent::Session(session) => {
                                                if resolved != session {
                                                    break 'connected Error::Protocol("attach result belongs to a different session".into());
                                                }
                                                session
                                            }
                                            AttachmentIntent::Resume => resolved.to_owned(),
                                        };
                                        let crew = value.get_mut("crew").map(|crew| {
                                            if entry.public {
                                                crew.clone()
                                            } else {
                                                crew.take()
                                            }
                                        });
                                        if let Some(snapshot) = materialized_snapshot
                                            .as_ref()
                                            .or_else(|| value.get("snapshot"))
                                        {
                                            let snapshot_session = snapshot
                                                .get("session")
                                                .and_then(|session| session.get("session_id"))
                                                .and_then(Value::as_str);
                                            if snapshot_session != Some(session.as_str()) {
                                                break 'connected Error::Protocol(
                                                    "snapshot belongs to a different session"
                                                        .into(),
                                                );
                                            }
                                            let Some(seq) =
                                                snapshot.get("seq").and_then(Value::as_u64)
                                            else {
                                                break 'connected Error::Protocol(
                                                    "session snapshot has no unsigned seq".into(),
                                                );
                                            };
                                            if resuming && !attached.contains(&session) {
                                                attached.insert(session.clone());
                                            }
                                            session_cursors.insert(session.clone(), seq);
                                            let cursor = applied_cursors
                                                .entry(session.clone())
                                                .or_insert_with(SessionCursor::new)
                                                .clone();
                                            lease.set_progress(FrameProgress::Snapshot {
                                                cursor,
                                                seq,
                                            });
                                            // Public attaches also deliver the intact response.
                                            let snapshot = if let Some(snapshot) =
                                                materialized_snapshot.take()
                                            {
                                                snapshot
                                            } else {
                                                let snapshot = value.get_mut("snapshot").unwrap();
                                                if entry.public {
                                                    snapshot.clone()
                                                } else {
                                                    snapshot.take()
                                                }
                                            };
                                            let crew_event =
                                                crew.map(|crew| ClientEvent::SessionCrew {
                                                    session_id: session.clone(),
                                                    crew,
                                                });
                                            callback(lease.delivery(
                                                ClientEvent::SessionSnapshot {
                                                    session_id: session,
                                                    snapshot,
                                                },
                                            ));
                                            if let Some(event) = crew_event {
                                                callback(lease.delivery(event));
                                            }
                                        } else {
                                            if resuming {
                                                break 'connected Error::Protocol(
                                                    "resume attach response has no snapshot".into(),
                                                );
                                            }
                                            if let Some(crew) = crew {
                                                callback(lease.delivery(
                                                    ClientEvent::SessionCrew {
                                                        session_id: session,
                                                        crew,
                                                    },
                                                ));
                                            }
                                        }
                                        result = Ok(value);
                                    }
                                    Err(error) => {
                                        if let AttachmentIntent::Session(session) = attachment {
                                            if !entry.public {
                                                callback(lease.delivery(
                                                    ClientEvent::SessionAttachFailed {
                                                        session_id: session,
                                                        error,
                                                    },
                                                ));
                                                continue;
                                            }
                                            callback(lease.delivery(
                                                ClientEvent::SessionAttachFailed {
                                                    session_id: session,
                                                    error: error.clone(),
                                                },
                                            ));
                                        }
                                        result = Err(error);
                                    }
                                }
                            }
                            deliver(id, entry.reply, result, entry.public, &lease, &callback);
                        }
                    }
                }
                if !synced && !daemon_syncing && syncing.is_empty() {
                    synced = true;
                    delay = Duration::from_millis(100);
                }
                let mut next_command = if !ready.is_empty()
                    || !chunk_requests.is_empty()
                    || !hydration_jobs.is_empty()
                {
                    match commands.try_recv() {
                        Ok(command) => Some(command),
                        Err(mpsc::TryRecvError::Empty) => None,
                        Err(mpsc::TryRecvError::Disconnected) => return,
                    }
                } else {
                    match commands.recv_timeout(Duration::from_millis(5)) {
                        Ok(command) => Some(command),
                        Err(mpsc::RecvTimeoutError::Timeout) => None,
                        Err(mpsc::RecvTimeoutError::Disconnected) => return,
                    }
                };
                while let Some(command) = next_command {
                    match command {
                        Command::Stop => return,
                        Command::Reconnect => {}
                        Command::Forget(id) => {
                            if let Some(entry) = pending.get_mut(&id)
                                && entry.attach.is_some()
                            {
                                // A timed-out caller no longer owns a reply, but the
                                // managed attachment still needs its eventual snapshot.
                                entry.reply = None;
                                entry.public = false;
                            } else {
                                pending.remove(&id);
                                hydration_jobs.retain(|task| task.id != id);
                                chunk_requests.retain(|_, owner| *owner != id);
                                ready.retain(|frame| {
                                    frame.value.get("id").and_then(Value::as_u64) != Some(id)
                                });
                            }
                        }
                        Command::Respond { id, result } => {
                            let mut value = json!({"jsonrpc":"2.0"});
                            value["id"] = id;
                            match result {
                                Ok(result) => value["result"] = result,
                                Err(error) => {
                                    let mut payload = json!({"code":error.code});
                                    payload["message"] = Value::String(error.message);
                                    if let Some(data) = error.data {
                                        payload["data"] = data;
                                    }
                                    value["error"] = payload;
                                }
                            }
                            if let Err(error) = wire.send(&value) {
                                break 'connected error;
                            }
                        }
                        Command::Attach(session) => {
                            attached.insert(session.clone());
                            if let Err(error) =
                                attach(&mut wire, &ids, &mut pending, &session, None)
                            {
                                break 'connected error;
                            }
                            syncing.insert(session);
                        }
                        Command::Detach(session) => {
                            attached.remove(&session);
                            session_cursors.remove(&session);
                            applied_cursors.remove(&session);
                            syncing.remove(&session);
                            let id = ids.fetch_add(1, Ordering::Relaxed);
                            if let Err(error) = wire.send(&json!({"jsonrpc":"2.0","id":id,"method":"_reirin/session/detach","params":{"session_id":session}})) {
                                break 'connected error;
                            }
                        }
                        Command::Request {
                            id,
                            method,
                            params,
                            reply,
                        } => {
                            let attaching = if method == "_reirin/session/attach" {
                                if let Some(session) = params["session_id"].as_str() {
                                    Some(AttachmentIntent::Session(session.into()))
                                } else if params.get("resume_target").is_some() {
                                    Some(AttachmentIntent::Resume)
                                } else {
                                    None
                                }
                            } else {
                                None
                            };
                            if let Some(AttachmentIntent::Session(session)) = &attaching {
                                attached.insert(session.clone());
                                syncing.insert(session.clone());
                            }
                            if method == "_reirin/session/detach"
                                && let Some(session) = params["session_id"].as_str()
                            {
                                attached.remove(session);
                                session_cursors.remove(session);
                                applied_cursors.remove(session);
                                syncing.remove(session);
                            }
                            let subscribing = method == "_reirin/daemon/subscribe";
                            if subscribing {
                                daemon_syncing = true;
                            }
                            let resource = match method.as_str() {
                                "_reirin/session/child_snapshot" => params["child_session_id"]
                                    .as_str()
                                    .map(|child| ResourceRequest::ChildSnapshot(child.into())),
                                "_reirin/session/background_snapshot" => params["turn_id"]
                                    .as_str()
                                    .map(|turn| ResourceRequest::BackgroundSnapshot(turn.into())),
                                "_reirin/session/block_detail" => {
                                    Some(ResourceRequest::BlockDetail)
                                }
                                "_reirin/interaction/file_review" => {
                                    Some(ResourceRequest::FileReview)
                                }
                                _ => None,
                            };
                            pending.insert(
                                id,
                                Pending {
                                    reply,
                                    attach: attaching,
                                    subscribe: subscribing,
                                    public: true,
                                    resource,
                                },
                            );
                            let mut value = json!({"jsonrpc":"2.0","id":id});
                            value["method"] = Value::String(method);
                            value["params"] = params;
                            if let Err(error) = wire.send(&value) {
                                break 'connected error;
                            }
                        }
                    }
                    next_command = match commands.try_recv() {
                        Ok(command) => Some(command),
                        Err(mpsc::TryRecvError::Empty) => None,
                        Err(mpsc::TryRecvError::Disconnected) => return,
                    };
                }
                if materialized_pending
                    .as_ref()
                    .is_some_and(FrameCompletion::is_complete)
                {
                    materialized_pending = None;
                }
                if ready.is_empty()
                    && (!chunk_requests.is_empty()
                        || (materialized_pending.is_some() && !hydration_jobs.is_empty()))
                {
                    if !state.is_current(wire.epoch) {
                        budget_resync = true;
                        break 'connected Error::Protocol(
                            "pending delivery byte budget requires resync".into(),
                        );
                    }
                    match wire.incoming.recv_timeout(Duration::from_millis(2)) {
                        Ok(Ok(frame)) => ready.push_back(frame),
                        Ok(Err(error)) => break 'connected error,
                        Err(mpsc::RecvTimeoutError::Disconnected) => {
                            break 'connected Error::Disconnected;
                        }
                        Err(mpsc::RecvTimeoutError::Timeout) => {}
                    }
                }
            }
        };
        let failure_message = failure.to_string();
        let epoch = wire.epoch;
        // Overflow cancels the epoch; dropping the receiver immediately releases
        // raw queued frames. Normal EOF leaves UI deliveries valid until applied.
        drop(wire);
        // Blocking callers have no response left to receive from this wire. Fail
        // them now; UI-owned valid frames and asynchronous failure callbacks drain
        // separately, without turning a known disconnect into a call timeout.
        pending.retain(|_, entry| {
            if let Some(reply) = entry.reply.take() {
                let _ = reply.send(Err(Error::Disconnected));
                false
            } else {
                true
            }
        });
        // Unexposed descriptors have no registered progress. Abort every partial
        // builder and deferred frame before waiting on actual UI-owned deliveries.
        drop(hydration_jobs);
        drop(ready);
        drop(chunk_requests);
        drop(materialized_pending);
        while !state.wait_for_drain_timeout(Duration::from_millis(10)) {
            match commands.try_recv() {
                Ok(Command::Stop) | Err(mpsc::TryRecvError::Disconnected) => return,
                Ok(Command::Attach(session)) => {
                    attached.insert(session);
                }
                Ok(Command::Detach(session)) => {
                    attached.remove(&session);
                    session_cursors.remove(&session);
                    applied_cursors.remove(&session);
                }
                Ok(Command::Forget(id)) => {
                    pending.remove(&id);
                }
                Ok(Command::Request { id, reply, .. }) => {
                    fail(id, reply, failure_message.as_str(), true, &state, &callback);
                }
                Ok(Command::Respond { .. })
                | Ok(Command::Reconnect)
                | Err(mpsc::TryRecvError::Empty) => {}
            }
        }
        state.invalidate(epoch);
        session_cursors.retain(|session, received| {
            if let Some(applied) = applied_cursors
                .get(session)
                .and_then(|cursor| cursor.applied())
            {
                *received = applied;
                true
            } else {
                false
            }
        });
        for (id, entry) in pending {
            fail(
                id,
                entry.reply,
                failure_message.as_str(),
                entry.public,
                &state,
                &callback,
            );
        }
        if daemon_stopped {
            emit(&state, &callback, ClientEvent::Stopped);
            loop {
                match commands.recv() {
                    Ok(Command::Stop) | Err(_) => return,
                    Ok(Command::Reconnect) => {
                        emit(&state, &callback, ClientEvent::Reconnecting);
                        delay = Duration::from_millis(100);
                        break;
                    }
                    Ok(Command::Attach(session)) => {
                        attached.insert(session);
                    }
                    Ok(Command::Detach(session)) => {
                        attached.remove(&session);
                        session_cursors.remove(&session);
                        applied_cursors.remove(&session);
                    }
                    Ok(Command::Request { id, reply, .. }) => {
                        fail(id, reply, "daemon stopped", true, &state, &callback);
                    }
                    Ok(Command::Forget(_)) | Ok(Command::Respond { .. }) => {}
                }
            }
        } else {
            emit(
                &state,
                &callback,
                ClientEvent::Disconnected(failure_message),
            );
            emit(&state, &callback, ClientEvent::Reconnecting);
            if budget_resync {
                if !wait_backoff(
                    delay,
                    &commands,
                    &mut attached,
                    &mut session_cursors,
                    &mut applied_cursors,
                    &state,
                    &callback,
                ) {
                    return;
                }
                delay = (delay * 2).min(Duration::from_secs(2));
            }
        }
    }
}

fn wait_backoff(
    delay: Duration,
    commands: &mpsc::Receiver<Command>,
    attached: &mut BTreeSet<String>,
    session_cursors: &mut BTreeMap<String, u64>,
    applied_cursors: &mut BTreeMap<String, Arc<SessionCursor>>,
    state: &Arc<DeliveryState>,
    callback: &Arc<dyn Fn(ClientDelivery) + Send + Sync>,
) -> bool {
    let deadline = Instant::now() + delay;
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return true;
        }
        match commands.recv_timeout(remaining) {
            Ok(Command::Stop) | Err(mpsc::RecvTimeoutError::Disconnected) => return false,
            Ok(Command::Attach(session)) => {
                attached.insert(session);
            }
            Ok(Command::Detach(session)) => {
                attached.remove(&session);
                session_cursors.remove(&session);
                applied_cursors.remove(&session);
            }
            Ok(Command::Request { id, reply, .. }) => {
                fail(id, reply, "daemon disconnected", true, state, callback)
            }
            Ok(Command::Reconnect) => return true,
            Ok(_) => {}
            Err(mpsc::RecvTimeoutError::Timeout) => return true,
        }
    }
}
fn emit(
    state: &Arc<DeliveryState>,
    callback: &Arc<dyn Fn(ClientDelivery) + Send + Sync>,
    event: ClientEvent,
) {
    // These statuses have no wire frame. Account for their retained message and
    // envelope overhead instead of creating an unlimited queue of zero-byte tickets.
    let message_bytes = match &event {
        ClientEvent::Disconnected(message) => message.len(),
        ClientEvent::Response {
            result: Err(error), ..
        } => error.message.len(),
        _ => 0,
    };
    let bytes = message_bytes.saturating_add(256);
    if let Some(lease) = state.reserve(state.epoch(), bytes) {
        callback(lease.delivery(event));
    }
}

fn fail(
    id: RequestId,
    reply: Option<Reply>,
    message: impl Into<String>,
    public: bool,
    state: &Arc<DeliveryState>,
    callback: &Arc<dyn Fn(ClientDelivery) + Send + Sync>,
) {
    if let Some(reply) = reply {
        let _ = reply.send(Err(Error::Disconnected));
    } else if public {
        emit(
            state,
            callback,
            ClientEvent::Response {
                id,
                result: Err(local_error(message)),
            },
        );
    }
}

fn deliver(
    id: RequestId,
    reply: Option<Reply>,
    result: std::result::Result<Value, RpcError>,
    public: bool,
    lease: &FrameLease,
    callback: &Arc<dyn Fn(ClientDelivery) + Send + Sync>,
) {
    if let Some(reply) = reply {
        let _ = reply.send(Ok(lease.reply(result)));
    } else if public {
        callback(lease.delivery(ClientEvent::Response { id, result }));
    }
}
fn request_chunk(
    wire: &mut Wire,
    ids: &AtomicU64,
    requests: &mut BTreeMap<RequestId, RequestId>,
    task: &HydrationJob,
) -> Result<()> {
    let params = task
        .job
        .next_params()
        .ok_or_else(|| Error::Protocol("snapshot/detail hydration has no next chunk".into()))?;
    let id = ids.fetch_add(1, Ordering::Relaxed);
    let mut value = json!({"jsonrpc":"2.0","id":id,"method":"_reirin/blob/get"});
    value["params"] = params;
    wire.send(&value)?;
    requests.insert(id, task.id);
    Ok(())
}

fn attach(
    wire: &mut Wire,
    ids: &AtomicU64,
    pending: &mut BTreeMap<RequestId, Pending>,
    session: &str,
    since: Option<u64>,
) -> Result<()> {
    let id = ids.fetch_add(1, Ordering::Relaxed);
    let mut params = json!({"session_id":session});
    if let Some(seq) = since {
        params["since_seq"] = json!(seq);
    }
    let mut value = json!({"jsonrpc":"2.0","id":id,"method":"_reirin/session/attach"});
    value["params"] = params;
    wire.send(&value)?;
    pending.insert(
        id,
        Pending {
            reply: None,
            attach: Some(AttachmentIntent::Session(session.into())),
            subscribe: false,
            public: false,
            resource: None,
        },
    );
    Ok(())
}
fn subscribe(
    wire: &mut Wire,
    ids: &AtomicU64,
    pending: &mut BTreeMap<RequestId, Pending>,
) -> Result<()> {
    let id = ids.fetch_add(1, Ordering::Relaxed);
    wire.send(&json!({"jsonrpc":"2.0","id":id,"method":"_reirin/daemon/subscribe","params":{}}))?;
    pending.insert(
        id,
        Pending {
            reply: None,
            attach: None,
            subscribe: true,
            public: false,
            resource: None,
        },
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    #[test]
    fn framing_rejects_truncated_and_oversized_lines() {
        assert!(read_line(&mut Cursor::new(b"{\"jsonrpc\":\"2.0\"}")).is_err());
        assert!(read_line(&mut Cursor::new(vec![b'x'; MAX_LINE + 2])).is_err());
        let (value, _) = read_line(&mut Cursor::new(
            b"{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{}}\n",
        ))
        .unwrap();
        assert_eq!(value["id"], "x");
    }

    #[test]
    fn wait_backoff_exits_promptly_on_stop_and_tracks_attachments() {
        let (tx, rx) = mpsc::channel();
        let mut attached = BTreeSet::new();
        let mut session_cursors = BTreeMap::new();
        let mut applied_cursors = BTreeMap::new();
        let state = DeliveryState::new();
        let callback: Arc<dyn Fn(ClientDelivery) + Send + Sync> = Arc::new(|delivery| {
            let _ = delivery.apply(|_| {});
        });
        tx.send(Command::Attach("s1".into())).unwrap();
        tx.send(Command::Stop).unwrap();
        let started = Instant::now();
        let keep_running = wait_backoff(
            Duration::from_secs(2),
            &rx,
            &mut attached,
            &mut session_cursors,
            &mut applied_cursors,
            &state,
            &callback,
        );
        assert!(!keep_running);
        assert!(attached.contains("s1"));
        assert!(started.elapsed() < Duration::from_millis(500));
    }

    #[cfg(unix)]
    #[test]
    fn sequential_blob_chunk_hydration_runs_without_5ms_sleep_per_chunk() {
        use base64::{Engine as _, engine::general_purpose::STANDARD};
        use std::os::unix::net::UnixListener;

        struct Cleanup(std::path::PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = std::fs::remove_file(&self.0);
            }
        }

        let socket_path = std::env::temp_dir().join(format!(
            "reirin-chunk-speed-{}-{}.sock",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let _cleanup = Cleanup(socket_path.clone());
        let listener = UnixListener::bind(&socket_path).unwrap();

        const CHUNKS: usize = 80;
        const CHUNK_LEN: usize = 16;
        let payload = "0123456789abcdef".repeat(CHUNKS);
        let server_payload = payload.clone();
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut writer = stream.try_clone().unwrap();
            let mut reader = BufReader::new(stream);
            while let Ok((req, _)) = read_line(&mut reader) {
                let id = req["id"].clone();
                let method = req["method"].as_str().unwrap_or("");
                let result = match method {
                    "_reirin/connection/configure" => json!({}),
                    "initialize" => json!({"_meta": {"reirin": {"reirin_protocol": 1}}}),
                    "_reirin/daemon/subscribe" => json!({"seq": 0}),
                    "_reirin/session/block_detail" => json!({
                        "output_blob": {
                            "blob_id": "b1",
                            "mime_type": "text/plain",
                            "size": server_payload.len()
                        }
                    }),
                    "_reirin/blob/get" => {
                        let offset = req["params"]["offset"].as_u64().unwrap() as usize;
                        let end = (offset + CHUNK_LEN).min(server_payload.len());
                        json!({
                            "data_b64": STANDARD.encode(&server_payload.as_bytes()[offset..end]),
                            "eof": end == server_payload.len()
                        })
                    }
                    _ => json!({}),
                };
                let line =
                    serde_json::to_vec(&json!({"jsonrpc": "2.0", "id": id, "result": result}))
                        .unwrap();
                if writer.write_all(&line).is_err()
                    || writer.write_all(b"\n").is_err()
                    || writer.flush().is_err()
                {
                    break;
                }
            }
        });

        let (events_tx, events_rx) = mpsc::channel();
        let client = crate::Client::connect(
            ClientOptions {
                endpoint: Some(Endpoint::Unix {
                    primary: socket_path,
                    anchor: None,
                }),
                autostart: false,
                ..ClientOptions::default()
            },
            move |delivery| {
                let _ = events_tx.send(delivery);
            },
        )
        .unwrap();

        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            let delivery = events_rx.recv_timeout(remaining).unwrap();
            let mut connected = false;
            assert!(delivery.apply(|event| {
                if matches!(event, ClientEvent::Connected(_)) {
                    connected = true;
                }
            }));
            if connected {
                break;
            }
        }

        let started = Instant::now();
        let reply = client
            .call(
                "_reirin/session/block_detail",
                json!({"session_id": "s", "block_id": "b1"}),
                Duration::from_secs(5),
            )
            .unwrap();
        let elapsed = started.elapsed();
        let mut hydrated_output = String::new();
        assert!(reply.apply(|result| {
            let value = result.unwrap();
            hydrated_output = value["output"].as_str().unwrap().to_owned();
        }));
        assert_eq!(hydrated_output, payload);
        assert!(
            elapsed < Duration::from_millis(350),
            "80 sequential chunks took {elapsed:?} (should run at socket speed, not 5ms/chunk)"
        );
        drop(client);
        let _ = server.join();
    }
}
