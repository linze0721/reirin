#![cfg(unix)]

use base64::{Engine as _, engine::general_purpose::STANDARD};
use reirin_client::reirin_protocol::{MAX_LINE_BYTES, RpcError, SessionSnapshot};
use reirin_client::{
    ApplyOutcome, BackgroundStore, Client, ClientDelivery, ClientEvent, ClientOptions, Endpoint,
    MAX_PENDING_BYTES, SessionStore,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::io::{self, BufRead, BufReader, Write};
use std::net::Shutdown;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const WAIT: Duration = Duration::from_secs(90);
const CHUNK_BYTES: usize = 192 * 1024;
const MIB: usize = 1024 * 1024;
const SESSION: &str = "large-payload-session";
const CHILD: &str = "large-payload-readonly-child";

#[derive(Default)]
struct Control {
    stop: AtomicBool,
    sockets: Mutex<Vec<UnixStream>>,
    connections: AtomicUsize,
    largest_frame: AtomicUsize,
    chunk_wire_bytes: AtomicUsize,
}

impl Control {
    fn accept(self: &Arc<Self>, listener: &UnixListener) -> Wire {
        let deadline = Instant::now() + WAIT;
        loop {
            assert!(!self.stop.load(Ordering::Acquire), "server canceled");
            match listener.accept() {
                Ok((stream, _)) => {
                    // BSD/macOS inherits O_NONBLOCK from the listening socket.
                    stream.set_nonblocking(false).unwrap();
                    stream.set_read_timeout(Some(WAIT)).unwrap();
                    stream.set_write_timeout(Some(WAIT)).unwrap();
                    self.sockets
                        .lock()
                        .unwrap()
                        .push(stream.try_clone().unwrap());
                    self.connections.fetch_add(1, Ordering::Relaxed);
                    return Wire {
                        reader: BufReader::new(stream.try_clone().unwrap()),
                        writer: stream,
                        control: Arc::clone(self),
                    };
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    assert!(Instant::now() < deadline, "client did not connect");
                    thread::sleep(Duration::from_millis(5));
                }
                Err(error) => panic!("accept failed: {error}"),
            }
        }
    }

    fn gate(&self, receiver: &mpsc::Receiver<()>) {
        let deadline = Instant::now() + WAIT;
        loop {
            assert!(
                !self.stop.load(Ordering::Acquire),
                "server canceled at gate"
            );
            match receiver.recv_timeout(Duration::from_millis(10)) {
                Ok(()) => return,
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    assert!(Instant::now() < deadline, "consumer did not release gate");
                }
                Err(error) => panic!("consumer gate closed: {error}"),
            }
        }
    }

    fn shutdown(&self) {
        self.stop.store(true, Ordering::Release);
        for stream in self.sockets.lock().unwrap().drain(..) {
            let _ = stream.shutdown(Shutdown::Both);
        }
    }

    fn keep_open(&self) {
        let deadline = Instant::now() + WAIT;
        while !self.stop.load(Ordering::Acquire) {
            assert!(
                Instant::now() < deadline,
                "test did not clean up its server"
            );
            thread::sleep(Duration::from_millis(5));
        }
    }
}

// A failed assertion also closes accepted sockets and joins the provider; no
// detached socket worker can keep a later test alive or retain resource bytes.
struct Harness {
    path: PathBuf,
    control: Arc<Control>,
    client: Option<Client>,
    server: Option<JoinHandle<()>>,
}

impl Harness {
    fn bind() -> (Self, UnixListener) {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "reirin-large-payload-{}-{}.sock",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed),
        ));
        let listener = UnixListener::bind(&path).unwrap();
        listener.set_nonblocking(true).unwrap();
        (
            Self {
                path,
                control: Arc::new(Control::default()),
                client: None,
                server: None,
            },
            listener,
        )
    }

    fn connect(&mut self) -> mpsc::Receiver<ClientDelivery> {
        let (sender, receiver) = mpsc::channel();
        self.client = Some(
            Client::connect(
                ClientOptions {
                    endpoint: Some(Endpoint::Unix {
                        primary: self.path.clone(),
                        anchor: None,
                    }),
                    autostart: false,
                    ..Default::default()
                },
                move |delivery| {
                    // Capture the complete envelope. Only Consumer::apply below
                    // is the actual UI/store consumer and acknowledges delivery.
                    let _ = sender.send(delivery);
                },
            )
            .unwrap(),
        );
        receiver
    }

    fn client(&self) -> &Client {
        self.client.as_ref().unwrap()
    }

    fn finish(mut self) {
        self.control.shutdown();
        drop(self.client.take());
        self.server
            .take()
            .unwrap()
            .join()
            .expect("socket provider failed");
    }
}

impl Drop for Harness {
    fn drop(&mut self) {
        self.control.shutdown();
        drop(self.client.take());
        if let Some(server) = self.server.take() {
            let _ = server.join();
        }
        let _ = std::fs::remove_file(&self.path);
    }
}

struct Wire {
    reader: BufReader<UnixStream>,
    writer: UnixStream,
    control: Arc<Control>,
}

impl Wire {
    fn receive(&mut self) -> Value {
        let mut line = String::new();
        assert_ne!(
            self.reader.read_line(&mut line).unwrap(),
            0,
            "unexpected EOF"
        );
        assert!(line.len() <= MAX_LINE_BYTES, "oversized client request");
        serde_json::from_str(&line).unwrap()
    }

    fn send(&mut self, message: Value) -> usize {
        let mut bytes = serde_json::to_vec(&message).unwrap();
        bytes.push(b'\n');
        assert!(
            bytes.len() <= MAX_LINE_BYTES,
            "provider frame exceeds 16 MiB"
        );
        self.control
            .largest_frame
            .fetch_max(bytes.len(), Ordering::Relaxed);
        self.writer.write_all(&bytes).unwrap();
        bytes.len()
    }

    fn success(&mut self, request: &Value, result: Value) -> usize {
        self.send(json!({"jsonrpc":"2.0", "id":request["id"], "result":result}))
    }

    fn event(&mut self, event: Value) {
        self.send(json!({
            "jsonrpc":"2.0", "method":"_reirin/session/event", "params":event,
        }));
    }

    fn handshake(&mut self) {
        let configure = self.receive();
        assert_eq!(configure["method"], "_reirin/connection/configure");
        let params = configure["params"].as_object().unwrap();
        assert_eq!(params.len(), 1);
        assert!(
            params["environment"]
                .as_object()
                .unwrap()
                .values()
                .all(Value::is_string)
        );
        self.success(&configure, json!({}));
        let initialize = self.receive();
        assert_eq!(initialize["method"], "initialize");
        self.success(
            &initialize,
            json!({"_meta":{"reirin":{"reirin_protocol":1}}}),
        );
        let subscribe = self.receive();
        assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
        self.success(&subscribe, json!({"seq":0}));
    }

    fn attach(&mut self, since: Option<u64>) -> Value {
        let request = self.receive();
        assert_eq!(request["method"], "_reirin/session/attach");
        let mut params = json!({"session_id":SESSION});
        if let Some(seq) = since {
            params["since_seq"] = json!(seq);
        }
        assert_eq!(
            request["params"], params,
            "attach must use the last APPLIED cursor"
        );
        request
    }

    fn finish(&mut self, listener: &UnixListener) {
        let request = self.receive();
        assert_eq!(
            request["method"], "test/finish",
            "unexpected subscription or writer RPC"
        );
        assert_eq!(request["params"], json!({}));
        match listener.accept() {
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {}
            Ok((extra, _)) => {
                let _ = extra.shutdown(Shutdown::Both);
                panic!("resource fetch opened another connection instead of using this wire");
            }
            Err(error) => panic!("checking extra connection failed: {error}"),
        }
        self.success(&request, json!({"finished":true}));
        self.control.keep_open();
    }
}

struct Resource {
    bytes: Arc<[u8]>,
    offset: usize,
    chunks: usize,
}

// Each instance is deliberately connection-local. IDs leased on an old socket
// are absent on the next socket and receive the same not-found rejection as any
// unauthorized ID. Short chunks exercise actual-decoded-byte offset accounting.
#[derive(Default)]
struct BlobProvider {
    resources: BTreeMap<&'static str, Resource>,
}

impl BlobProvider {
    fn insert(&mut self, id: &'static str, bytes: Arc<[u8]>) {
        assert!(
            self.resources
                .insert(
                    id,
                    Resource {
                        bytes,
                        offset: 0,
                        chunks: 0
                    }
                )
                .is_none()
        );
    }

    fn answer(&mut self, wire: &mut Wire, request: Value) -> bool {
        assert_eq!(
            request["method"], "_reirin/blob/get",
            "fetch must be an async RPC on the same wire"
        );
        let id = request["params"]["blob_id"].as_str().unwrap();
        let Some(resource) = self.resources.get_mut(id) else {
            wire.send(json!({
                "jsonrpc":"2.0", "id":request["id"],
                "error":{"code":-32001,"message":"blob is not leased to this connection"},
            }));
            panic!("client requested a blob not leased to this connection: {id}");
        };
        let offset = request["params"]["offset"].as_u64().unwrap() as usize;
        let length = request["params"]["length"].as_u64().unwrap() as usize;
        assert_eq!(
            offset, resource.offset,
            "new blobs start at zero; later chunks append exactly"
        );
        assert!((1..=CHUNK_BYTES).contains(&length));
        assert!(offset < resource.bytes.len(), "fetch continued after EOF");
        let short_limit = if resource.chunks == 0 {
            137_117
        } else {
            CHUNK_BYTES
        };
        let end = (offset + length.min(short_limit)).min(resource.bytes.len());
        let eof = end == resource.bytes.len();
        let wire_bytes = wire.success(
            &request,
            json!({
                "data_b64":STANDARD.encode(&resource.bytes[offset..end]), "eof":eof,
            }),
        );
        wire.control
            .chunk_wire_bytes
            .fetch_add(wire_bytes, Ordering::Relaxed);
        resource.offset = end;
        resource.chunks += 1;
        eof
    }

    fn complete(&self) -> bool {
        self.resources
            .values()
            .all(|resource| resource.offset == resource.bytes.len())
    }

    fn serve(&mut self, wire: &mut Wire) {
        while !self.complete() {
            let request = wire.receive();
            self.answer(wire, request);
        }
    }
}

fn blob(id: &str, mime: &str, size: usize) -> Value {
    json!({"blob_id":id, "mime_type":mime, "size":size, "name":format!("{id}.data")})
}

fn canonical_attach() -> Value {
    let mut attach_id = None;
    for line in include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../fixtures/protocol/queries.jsonl",
    ))
    .lines()
    {
        let mut message: Value = serde_json::from_str(line).unwrap();
        if message["method"] == "_reirin/session/attach" {
            attach_id = message["id"].as_u64();
        } else if message["id"].as_u64() == attach_id && message["result"]["snapshot"].is_object() {
            let mut result = message["result"].take();
            result["session_id"] = json!(SESSION);
            result["snapshot"]["session"]["session_id"] = json!(SESSION);
            // The English fixture supplies the complete config and computed
            // crew. Tool arguments belong only in block_detail after cutover.
            for block in result["snapshot"]["blocks"].as_array_mut().unwrap() {
                if block["kind"] == "tool" {
                    block.as_object_mut().unwrap().remove("raw_input");
                }
            }
            assert!(result["snapshot"]["config"]["full_access_acknowledged"].is_boolean());
            assert!(result["snapshot"]["config"]["notifications"].is_object());
            assert!(result["crew"].is_object());
            return result;
        }
    }
    panic!("canonical English query fixture has no inline attach result");
}

fn large_attach(seq: u64, tool_count: usize) -> Value {
    let mut result = canonical_attach();
    let snapshot = &mut result["snapshot"];
    let template = snapshot["blocks"]
        .as_array()
        .unwrap()
        .iter()
        .find(|block| block["kind"] == "tool")
        .unwrap()
        .clone();
    let output = "o".repeat(256 * 1024);
    let blocks = (0..tool_count)
        .map(|index| {
            let mut tool = template.clone();
            tool["block_id"] = json!(format!("tool-{index:03}"));
            tool["tool_call_id"] = json!(format!("call-{index:03}"));
            tool["output"] = json!(output);
            tool["output_truncated"] = json!(true);
            tool
        })
        .collect::<Vec<_>>();
    snapshot["blocks"] = Value::Array(blocks);
    snapshot["seq"] = json!(seq);
    result
}

fn session_event(seq: u64, kind: &str, mut fields: Value) -> Value {
    fields["session_id"] = json!(SESSION);
    fields["seq"] = json!(seq);
    fields["type"] = json!(kind);
    fields
}

fn live_events(base: u64) -> Vec<Value> {
    vec![
        session_event(
            base + 1,
            "status",
            json!({"status":{"phase":"thinking","label":"Received during fetch"}}),
        ),
        session_event(
            base + 2,
            "draft",
            json!({"draft":{"revision":5,"text":"Kept after hydration 🦀","attachments":[],"skills":[]},"origin_connection_id":7}),
        ),
        session_event(
            base + 3,
            "usage",
            json!({"usage":{"input_tokens":2048,"output_tokens":987,"cost_usd":0.025}}),
        ),
        session_event(
            base + 4,
            "status",
            json!({"status":{"phase":"idle","label":"Hydration caught up"}}),
        ),
    ]
}

fn inline_reference(mut attach: Value, events: &[Value]) -> SessionSnapshot {
    let mut store = SessionStore::default();
    store.apply_snapshot(attach["snapshot"].take()).unwrap();
    store.apply_crew(attach["crew"].take()).unwrap();
    for event in events {
        assert_eq!(
            store.apply_event(event.clone()).unwrap(),
            ApplyOutcome::Applied
        );
    }
    store.typed_snapshot().unwrap()
}

#[derive(Default)]
struct Consumer {
    store: SessionStore,
    snapshots: Vec<u64>,
    events: Vec<u64>,
    responses: BTreeMap<u64, Result<Value, RpcError>>,
    connections: usize,
    stale: usize,
    crews: usize,
}

impl Consumer {
    fn apply(&mut self, delivery: ClientDelivery) {
        if !delivery.apply(|event| match event {
            ClientEvent::SessionSnapshot {
                session_id,
                snapshot,
            } => {
                assert_eq!(session_id, SESSION, "readonly child must not subscribe");
                self.snapshots.push(snapshot["seq"].as_u64().unwrap());
                self.store.apply_snapshot(snapshot).unwrap();
            }
            ClientEvent::SessionCrew { session_id, crew } => {
                assert_eq!(session_id, SESSION);
                self.store.apply_crew(crew).unwrap();
                self.crews += 1;
            }
            ClientEvent::Notification { method, params } => {
                if method == "_reirin/session/event" {
                    assert!(
                        self.store.snapshot.is_some(),
                        "event applied before snapshot hydration"
                    );
                    let seq = params["seq"].as_u64().unwrap();
                    assert_eq!(
                        self.store.apply_event(params).unwrap(),
                        ApplyOutcome::Applied
                    );
                    self.events.push(seq);
                } else {
                    assert_eq!(method, "_reirin/daemon/event");
                }
            }
            ClientEvent::Response { id, result } => {
                assert!(self.responses.insert(id, result).is_none());
            }
            ClientEvent::Connected(_) => self.connections += 1,
            ClientEvent::Disconnected(_)
            | ClientEvent::Reconnecting
            | ClientEvent::Stopped
            | ClientEvent::DaemonSubscribed { .. } => {}
            ClientEvent::SessionAttachFailed { session_id, error } => {
                panic!("attach {session_id} failed: {error:?}");
            }
            ClientEvent::ServerRequest { method, .. } => {
                panic!("unexpected server request: {method}")
            }
        }) {
            self.stale += 1;
        }
    }

    fn until(
        &mut self,
        receiver: &mpsc::Receiver<ClientDelivery>,
        predicate: impl Fn(&Self) -> bool,
    ) {
        let deadline = Instant::now() + WAIT;
        while !predicate(self) {
            let remaining = deadline.saturating_duration_since(Instant::now());
            assert!(!remaining.is_zero(), "consumer deadline expired");
            self.apply(
                receiver
                    .recv_timeout(remaining)
                    .expect("client delivery timed out"),
            );
        }
    }

    fn drain(&mut self, receiver: &mpsc::Receiver<ClientDelivery>) {
        // Filtering for one reply must still apply every other valid envelope.
        for delivery in receiver.try_iter() {
            self.apply(delivery);
        }
    }
}

fn finish_request(harness: &Harness, receiver: &mpsc::Receiver<ClientDelivery>, ui: &mut Consumer) {
    let id = harness.client().request("test/finish", json!({})).unwrap();
    ui.until(receiver, |ui| ui.responses.contains_key(&id));
    assert_eq!(
        ui.responses.remove(&id).unwrap().unwrap(),
        json!({"finished":true})
    );
    ui.drain(receiver);
}

#[test]
fn large_attach_hydrates_on_same_wire_before_buffered_events_and_converges() {
    const BASE: u64 = 700;
    const ID: &str = "attach-connection-one";
    let attach = large_attach(BASE, 200);
    assert_eq!(attach["snapshot"]["blocks"].as_array().unwrap().len(), 200);
    assert!(
        attach["snapshot"]["blocks"]
            .as_array()
            .unwrap()
            .iter()
            .all(|block| {
                block["output"].as_str().unwrap().len() == 256 * 1024
                    && block.get("raw_input").is_none()
            })
    );
    let bytes: Arc<[u8]> = serde_json::to_vec(&attach["snapshot"]).unwrap().into();
    assert!(
        bytes.len() > 8 * MIB,
        "test must exercise the actual encoded producer threshold"
    );
    let descriptor = json!({
        "session_id":SESSION, "snapshot_seq":BASE,
        "snapshot_blob":blob(ID, "application/json", bytes.len()), "crew":attach["crew"],
    });
    let expected_descriptor = descriptor.clone();
    let events = live_events(BASE);
    let expected = inline_reference(attach, &events);
    let (partial_tx, partial_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel();
    let (mut harness, listener) = Harness::bind();
    let control = Arc::clone(&harness.control);
    harness.server = Some(thread::spawn(move || {
        let mut wire = control.accept(&listener);
        wire.handshake();
        let request = wire.attach(None);
        wire.success(&request, descriptor);
        // This older event is already in the snapshot and must not reach the
        // store, even when it arrives while the attach is still hydrating.
        wire.event(session_event(
            BASE,
            "status",
            json!({"status":{"phase":"idle","label":"COVERED: must never apply"}}),
        ));
        wire.event(events[0].clone());
        wire.event(events[1].clone());
        let mut provider = BlobProvider::default();
        provider.insert(ID, bytes);
        let first = wire.receive();
        assert!(!provider.answer(&mut wire, first));
        wire.event(events[2].clone());
        wire.event(events[3].clone());
        partial_tx.send(()).unwrap();
        let mut pending_chunk = None;
        let mut ping_seen = false;
        while pending_chunk.is_none() || !ping_seen {
            let request = wire.receive();
            match request["method"].as_str().unwrap() {
                "_reirin/blob/get" => {
                    assert!(
                        pending_chunk.replace(request).is_none(),
                        "fetch unexpectedly pipelined"
                    );
                }
                "test/ping" => {
                    assert!(!ping_seen);
                    wire.success(&request, json!({"responsive":"during-hydration"}));
                    ping_seen = true;
                }
                other => panic!("unexpected request while hydrating: {other}"),
            }
        }
        control.gate(&release_rx);
        provider.answer(&mut wire, pending_chunk.unwrap());
        provider.serve(&mut wire);
        assert!(provider.resources[ID].chunks > 200);
        wire.finish(&listener);
    }));

    let receiver = harness.connect();
    let mut ui = Consumer::default();
    ui.until(&receiver, |ui| ui.connections == 1);
    let attach_id = harness
        .client()
        .request("_reirin/session/attach", json!({"session_id":SESSION}))
        .unwrap();
    partial_rx.recv_timeout(WAIT).unwrap();
    let ping = harness.client().request("test/ping", json!({})).unwrap();
    ui.until(&receiver, |ui| ui.responses.contains_key(&ping));
    assert_eq!(
        ui.responses.remove(&ping).unwrap().unwrap(),
        json!({"responsive":"during-hydration"})
    );
    assert!(
        ui.store.snapshot.is_none(),
        "partial blob was exposed as a snapshot"
    );
    assert!(
        ui.events.is_empty(),
        "live events escaped before snapshot application"
    );
    assert!(
        !ui.responses.contains_key(&attach_id),
        "attach completed before hydration"
    );
    release_tx.send(()).unwrap();
    ui.until(&receiver, |ui| {
        ui.events.last() == Some(&(BASE + 4)) && ui.responses.contains_key(&attach_id)
    });
    assert_eq!(ui.snapshots, vec![BASE]);
    assert_eq!(ui.events, (BASE + 1..=BASE + 4).collect::<Vec<_>>());
    assert_eq!(ui.crews, 1);
    assert_eq!(
        ui.responses.remove(&attach_id).unwrap().unwrap(),
        expected_descriptor,
        "the public attach reply must retain the original descriptor IDs, sequence and metadata"
    );
    assert!(
        ui.store.typed_snapshot().unwrap() == expected,
        "hydrated store diverged from uninterrupted inline reference"
    );
    assert_eq!(ui.stale, 0);
    finish_request(&harness, &receiver, &mut ui);
    assert!(
        ui.responses.is_empty(),
        "internal blob RPC leaked a public Response"
    );
    assert_eq!(harness.control.connections.load(Ordering::Relaxed), 1);
    assert!(harness.control.largest_frame.load(Ordering::Relaxed) < 16 * MIB);
    harness.finish();
}

#[test]
fn mid_fetch_close_discards_partial_lease_and_restarts_from_last_applied_cursor() {
    const INITIAL: u64 = 10;
    const APPLIED: u64 = INITIAL + 1;
    const ABORTED: u64 = 100;
    const RECOVERED: u64 = 200;
    const OLD_ID: &str = "snapshot-old-connection-only";
    const NEW_ID: &str = "snapshot-new-connection-only";
    let mut baseline = canonical_attach();
    baseline["snapshot"]["seq"] = json!(INITIAL);
    let prefix = session_event(
        APPLIED,
        "status",
        json!({"status":{"phase":"thinking","label":"Actually applied prefix"}}),
    );
    let mut old = large_attach(ABORTED, 40);
    old["snapshot"]["status"]["label"] = json!("Discard this partial old resource");
    let old_bytes: Arc<[u8]> = serde_json::to_vec(&old["snapshot"]).unwrap().into();
    let old_descriptor = json!({
        "session_id":SESSION, "snapshot_seq":ABORTED,
        "snapshot_blob":blob(OLD_ID, "application/json", old_bytes.len()), "crew":old["crew"],
    });
    drop(old);
    let recovered = large_attach(RECOVERED, 40);
    let new_bytes: Arc<[u8]> = serde_json::to_vec(&recovered["snapshot"]).unwrap().into();
    let new_descriptor = json!({
        "session_id":SESSION, "snapshot_seq":RECOVERED,
        "snapshot_blob":blob(NEW_ID, "application/json", new_bytes.len()), "crew":recovered["crew"],
    });
    let events = live_events(RECOVERED);
    let expected = inline_reference(recovered, &events);
    let (partial_tx, partial_rx) = mpsc::channel();
    let (close_tx, close_rx) = mpsc::channel();
    let (mut harness, listener) = Harness::bind();
    let control = Arc::clone(&harness.control);
    harness.server = Some(thread::spawn(move || {
        let mut wire = control.accept(&listener);
        wire.handshake();
        let attach = wire.attach(None);
        wire.success(&attach, baseline);
        wire.event(prefix);
        let reattach = wire.attach(None);
        wire.success(&reattach, old_descriptor);
        wire.event(session_event(
            ABORTED + 1,
            "status",
            json!({"status":{"phase":"idle","label":"Old buffered event must be discarded"}}),
        ));
        let mut old_provider = BlobProvider::default();
        old_provider.insert(OLD_ID, old_bytes);
        for _ in 0..3 {
            let request = wire.receive();
            assert!(!old_provider.answer(&mut wire, request));
        }
        // Receiving the next request proves the previous partial bytes have
        // reached accumulation, rather than just sitting in the socket buffer.
        let pending = wire.receive();
        assert_eq!(pending["method"], "_reirin/blob/get");
        assert_eq!(pending["params"]["blob_id"], OLD_ID);
        assert_eq!(
            pending["params"]["offset"],
            old_provider.resources[OLD_ID].offset
        );
        partial_tx.send(()).unwrap();
        let ping = wire.receive();
        assert_eq!(ping["method"], "test/before-close");
        wire.success(&ping, json!({"partial":true}));
        control.gate(&close_rx);
        wire.writer.shutdown(Shutdown::Both).unwrap();
        drop(wire);
        drop(old_provider);

        let mut wire = control.accept(&listener);
        wire.handshake();
        let attach = wire.attach(Some(APPLIED));
        wire.success(&attach, new_descriptor);
        let mut provider = BlobProvider::default();
        provider.insert(NEW_ID, new_bytes);
        assert!(!provider.resources.contains_key(OLD_ID));
        for event in events {
            wire.event(event);
        }
        provider.serve(&mut wire);
        assert!(provider.resources[NEW_ID].chunks > 1);
        wire.finish(&listener);
    }));

    let receiver = harness.connect();
    let mut ui = Consumer::default();
    ui.until(&receiver, |ui| ui.connections == 1);
    let first_attach = harness
        .client()
        .request("_reirin/session/attach", json!({"session_id":SESSION}))
        .unwrap();
    ui.until(&receiver, |ui| {
        ui.events == [APPLIED] && ui.responses.contains_key(&first_attach)
    });
    assert_eq!(
        ui.responses.remove(&first_attach).unwrap().unwrap()["session_id"],
        SESSION
    );
    let aborted_attach = harness
        .client()
        .request("_reirin/session/attach", json!({"session_id":SESSION}))
        .unwrap();
    partial_rx.recv_timeout(WAIT).unwrap();
    let ping = harness
        .client()
        .request("test/before-close", json!({}))
        .unwrap();
    ui.until(&receiver, |ui| ui.responses.contains_key(&ping));
    assert_eq!(
        ui.responses.remove(&ping).unwrap().unwrap(),
        json!({"partial":true})
    );
    assert_eq!(ui.snapshots, vec![INITIAL]);
    assert_eq!(ui.store.snapshot.as_ref().unwrap()["seq"], APPLIED);
    assert_eq!(ui.events, vec![APPLIED]);
    assert!(!ui.responses.contains_key(&aborted_attach));
    close_tx.send(()).unwrap();
    ui.until(&receiver, |ui| {
        ui.connections == 2 && ui.events.last() == Some(&(RECOVERED + 4))
    });
    assert_eq!(ui.snapshots, vec![INITIAL, RECOVERED]);
    assert_eq!(
        ui.events,
        vec![
            APPLIED,
            RECOVERED + 1,
            RECOVERED + 2,
            RECOVERED + 3,
            RECOVERED + 4
        ]
    );
    assert!(
        ui.responses
            .remove(&aborted_attach)
            .expect("incomplete public attach did not fail")
            .is_err(),
        "an incomplete attach must not return success"
    );
    assert!(
        ui.store.typed_snapshot().unwrap() == expected,
        "reconnected store retained partial old resource state"
    );
    assert_eq!(ui.stale, 0);
    finish_request(&harness, &receiver, &mut ui);
    assert!(
        ui.responses.is_empty(),
        "internal blob RPC leaked a public Response"
    );
    assert_eq!(harness.control.connections.load(Ordering::Relaxed), 2);
    assert!(harness.control.largest_frame.load(Ordering::Relaxed) < 16 * MIB);
    harness.finish();
}

fn exact_utf8(size: usize, prefix: &str, pattern: &str, suffix: &str) -> Arc<[u8]> {
    let body = size.checked_sub(prefix.len() + suffix.len()).unwrap();
    let mut text = String::with_capacity(size);
    text.push_str(prefix);
    for _ in 0..body / pattern.len() {
        text.push_str(pattern);
    }
    for _ in 0..body % pattern.len() {
        text.push('x');
    }
    text.push_str(suffix);
    assert_eq!(text.len(), size);
    text.into_bytes().into()
}

fn assert_exact_field(value: &Value, field: &str, expected: &[u8], digest: &[u8]) {
    let actual = value[field]
        .as_str()
        .unwrap_or_else(|| panic!("{field} was not normalized to a string"));
    assert_eq!(actual.len(), expected.len(), "{field} byte count changed");
    assert!(
        actual.as_bytes() == expected,
        "{field} bytes changed or acquired JSON quoting"
    );
    assert_eq!(
        Sha256::digest(actual.as_bytes()).as_slice(),
        digest,
        "{field} digest changed"
    );
    assert!(
        value.get(format!("{field}_blob")).is_none(),
        "{field} retained its consumed blob reference"
    );
}

#[test]
fn block_detail_over_64_mib_normalizes_exact_text_and_serializes_until_consumer_apply() {
    const INPUT_ID: &str = "detail-input-10mib";
    const OUTPUT_ID: &str = "detail-output-60mib";
    const SMALL_INPUT: &str = "small-detail-input";
    const SMALL_OUTPUT: &str = "small-detail-output";
    const SMALL_RESULT: &str = "small-detail-result";
    const CHILD_ID: &str = "readonly-child-small-snapshot";
    const RAW_RESULT: &str = "{\"ok\":true,\"literal\":\"\\n\",\"text\":\"é🦀\"}\n";
    let raw_input = exact_utf8(10 * MIB, "{\"text\":\"", "é中🦀 \\\" \\\\ \\n ", "\"}\n");
    let output = exact_utf8(
        60 * MIB,
        "Unquoted output:\n",
        "é中🦀 \"quoted\" \\ \t\r\n",
        "\nEND\n",
    );
    let input_digest = Sha256::digest(&raw_input);
    let output_digest = Sha256::digest(&output);
    let server_input = Arc::clone(&raw_input);
    let server_output = Arc::clone(&output);
    let small_input: Arc<[u8]> = Arc::from("{\"small\":\"é\"}".as_bytes());
    let small_output: Arc<[u8]> = Arc::from("tiny \"unquoted\" output 🦀\n".as_bytes());
    let small_result: Arc<[u8]> = Arc::from("raw result: \\n is literal\n".as_bytes());
    let small_expected = json!({
        "raw_input":std::str::from_utf8(&small_input).unwrap(),
        "output":std::str::from_utf8(&small_output).unwrap(),
        "raw_result":std::str::from_utf8(&small_result).unwrap(),
    });
    let mut child_attach = canonical_attach();
    let mut child = child_attach["snapshot"].take();
    child["session"]["session_id"] = json!(CHILD);
    child["seq"] = json!(331);
    let child_expected: SessionSnapshot = serde_json::from_value(child.clone()).unwrap();
    let child_bytes: Arc<[u8]> = serde_json::to_vec(&child).unwrap().into();
    assert!(
        child_bytes.len() < 8 * MIB,
        "small snapshot references must remain accepted"
    );
    drop(child_attach);
    drop(child);
    let first_consumed = Arc::new(AtomicBool::new(false));
    let consumed = Arc::clone(&first_consumed);
    let (mut harness, listener) = Harness::bind();
    let control = Arc::clone(&harness.control);
    harness.server = Some(thread::spawn(move || {
        let mut wire = control.accept(&listener);
        wire.handshake();
        let detail = wire.receive();
        assert_eq!(detail["method"], "_reirin/session/block_detail");
        assert_eq!(
            detail["params"],
            json!({"session_id":SESSION,"block_id":"large-tool"})
        );
        wire.success(
            &detail,
            json!({
                "raw_input_blob":blob(INPUT_ID, "application/json", server_input.len()),
                "output_blob":blob(OUTPUT_ID, "text/plain", server_output.len()),
                "raw_result":RAW_RESULT,
            }),
        );
        let mut provider = BlobProvider::default();
        provider.insert(INPUT_ID, server_input);
        provider.insert(OUTPUT_ID, server_output);
        provider.serve(&mut wire);
        assert!(
            control.chunk_wire_bytes.load(Ordering::Relaxed) > MAX_PENDING_BYTES,
            "retaining every chunk lease would deadlock before this reply could complete"
        );

        let second = wire.receive();
        assert_eq!(second["method"], "_reirin/session/block_detail");
        assert_eq!(
            second["params"],
            json!({"session_id":SESSION,"block_id":"small-tool"})
        );
        wire.success(
            &second,
            json!({
                "raw_input_blob":blob(SMALL_INPUT, "application/json", small_input.len()),
                "output_blob":blob(SMALL_OUTPUT, "text/plain", small_output.len()),
                "raw_result_blob":blob(SMALL_RESULT, "text/plain", small_result.len()),
            }),
        );
        // No byte of this second logical resource may be fetched while the
        // first fully materialized ClientReply is still held by its consumer.
        let ping = wire.receive();
        assert_eq!(
            ping["method"], "test/held-reply-ping",
            "another hydration started before the first consumer applied"
        );
        assert!(!consumed.load(Ordering::Acquire));
        wire.success(&ping, json!({"responsive":"while-large-reply-unapplied"}));
        let mut small = BlobProvider::default();
        small.insert(SMALL_INPUT, small_input);
        small.insert(SMALL_OUTPUT, small_output);
        small.insert(SMALL_RESULT, small_result);
        while !small.complete() {
            let request = wire.receive();
            assert!(
                consumed.load(Ordering::Acquire),
                "hydration admission ended before actual reply consumption"
            );
            small.answer(&mut wire, request);
        }

        let child_request = wire.receive();
        assert_eq!(child_request["method"], "_reirin/session/child_snapshot");
        assert_eq!(
            child_request["params"],
            json!({"session_id":SESSION,"child_session_id":CHILD})
        );
        wire.success(
            &child_request,
            json!({
                "child_session_id":CHILD, "snapshot_seq":331,
                "snapshot_blob":blob(CHILD_ID, "application/json", child_bytes.len()),
            }),
        );
        let mut child_provider = BlobProvider::default();
        child_provider.insert(CHILD_ID, child_bytes);
        child_provider.serve(&mut wire);
        wire.finish(&listener);
    }));

    let receiver = harness.connect();
    let mut ui = Consumer::default();
    ui.until(&receiver, |ui| ui.connections == 1);
    let reply = harness
        .client()
        .call(
            "_reirin/session/block_detail",
            json!({"session_id":SESSION,"block_id":"large-tool"}),
            WAIT,
        )
        .unwrap();
    assert!(reply.result().is_ok());
    let second = harness
        .client()
        .request(
            "_reirin/session/block_detail",
            json!({"session_id":SESSION,"block_id":"small-tool"}),
        )
        .unwrap();
    let ping = harness
        .client()
        .request("test/held-reply-ping", json!({}))
        .unwrap();
    ui.until(&receiver, |ui| ui.responses.contains_key(&ping));
    assert_eq!(
        ui.responses.remove(&ping).unwrap().unwrap(),
        json!({"responsive":"while-large-reply-unapplied"})
    );
    assert!(!ui.responses.contains_key(&second));
    assert!(reply.apply(|result| {
        let value = result.unwrap();
        assert_exact_field(&value, "raw_input", &raw_input, input_digest.as_slice());
        assert_exact_field(&value, "output", &output, output_digest.as_slice());
        assert_eq!(value["raw_result"], RAW_RESULT);
        assert!(value.get("raw_result_blob").is_none());
        assert_eq!(value.as_object().unwrap().len(), 3);
        first_consumed.store(true, Ordering::Release);
    }));
    drop(raw_input);
    drop(output);
    ui.until(&receiver, |ui| ui.responses.contains_key(&second));
    assert_eq!(
        ui.responses.remove(&second).unwrap().unwrap(),
        small_expected,
        "small valid refs for every detail field must also normalize"
    );

    let child_reply = harness
        .client()
        .call(
            "_reirin/session/child_snapshot",
            json!({"session_id":SESSION,"child_session_id":CHILD}),
            WAIT,
        )
        .unwrap();
    assert!(child_reply.apply(|result| {
        let value = result.unwrap();
        assert!(value.get("snapshot_blob").is_none());
        assert!(
            value.get("snapshot").is_none(),
            "readonly child reply must be a DIRECT SessionSnapshot"
        );
        assert_eq!(
            serde_json::from_value::<SessionSnapshot>(value).unwrap(),
            child_expected
        );
    }));
    finish_request(&harness, &receiver, &mut ui);
    assert!(
        ui.snapshots.is_empty(),
        "child query created a managed subscription"
    );
    assert!(ui.events.is_empty());
    assert_eq!(ui.crews, 0);
    assert!(
        ui.responses.is_empty(),
        "blocking Client.call emitted a redundant async Response"
    );
    assert_eq!(ui.stale, 0);
    assert_eq!(harness.control.connections.load(Ordering::Relaxed), 1);
    assert!(harness.control.chunk_wire_bytes.load(Ordering::Relaxed) > MAX_PENDING_BYTES);
    assert!(harness.control.largest_frame.load(Ordering::Relaxed) < 16 * MIB);
    harness.finish();
}

#[test]
fn background_snapshot_blob_normalizes_to_inline_object_on_the_same_wire() {
    const TURN: &str = "t7";
    const BLOB_ID: &str = "background-snapshot";
    let text = "é🦀 background transcript\n".repeat(40_000);
    let expected = json!({"turn_id":TURN, "seq":412, "blocks":[
        {"block_id":"bg-1", "kind":"assistant", "created_at_ms":1, "text":text},
        {"block_id":"bg-2", "kind":"assistant", "created_at_ms":2, "text":"tail"},
    ]});
    let bytes: Arc<[u8]> = serde_json::to_vec(&expected).unwrap().into();
    assert!(
        bytes.len() > CHUNK_BYTES,
        "the blob must span several chunks"
    );
    let inline = json!({"turn_id":TURN, "seq":5, "blocks":[]});
    let server_inline = inline.clone();
    let (mut harness, listener) = Harness::bind();
    let control = Arc::clone(&harness.control);
    harness.server = Some(thread::spawn(move || {
        let mut wire = control.accept(&listener);
        wire.handshake();
        let first = wire.receive();
        assert_eq!(first["method"], "_reirin/session/background_snapshot");
        assert_eq!(
            first["params"],
            json!({"session_id":SESSION,"turn_id":TURN,"subscribe":true})
        );
        wire.success(&first, server_inline);
        let request = wire.receive();
        assert_eq!(request["method"], "_reirin/session/background_snapshot");
        wire.success(
            &request,
            json!({
                "turn_id":TURN, "snapshot_seq":412,
                "snapshot_blob":blob(BLOB_ID, "application/json", bytes.len()),
            }),
        );
        let mut provider = BlobProvider::default();
        provider.insert(BLOB_ID, bytes);
        provider.serve(&mut wire);
        wire.finish(&listener);
    }));

    let receiver = harness.connect();
    let mut ui = Consumer::default();
    ui.until(&receiver, |ui| ui.connections == 1);
    let params = json!({"session_id":SESSION,"turn_id":TURN,"subscribe":true});
    let mut store = BackgroundStore::default();
    let reply = harness
        .client()
        .call("_reirin/session/background_snapshot", params.clone(), WAIT)
        .unwrap();
    assert!(reply.apply(|result| {
        let value = result.unwrap();
        assert_eq!(value, inline, "inline replies pass through unchanged");
        store.apply_snapshot(value).unwrap();
    }));
    assert_eq!(store.seq(), Some(5));
    let reply = harness
        .client()
        .call("_reirin/session/background_snapshot", params, WAIT)
        .unwrap();
    assert!(reply.apply(|result| {
        let value = result.unwrap();
        assert!(value.get("snapshot_blob").is_none());
        assert!(value.get("snapshot_seq").is_none());
        assert_eq!(value, expected);
        store.apply_snapshot(value).unwrap();
    }));
    assert_eq!(store.turn_id(), Some(TURN));
    assert_eq!(store.seq(), Some(412));
    assert_eq!(store.blocks()[0]["text"], text.as_str());
    finish_request(&harness, &receiver, &mut ui);
    assert!(ui.snapshots.is_empty());
    assert!(ui.events.is_empty());
    assert!(ui.responses.is_empty());
    assert_eq!(ui.stale, 0);
    assert_eq!(harness.control.connections.load(Ordering::Relaxed), 1);
    harness.finish();
}
