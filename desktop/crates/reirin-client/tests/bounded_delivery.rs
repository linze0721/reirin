#![cfg(unix)]

use reirin_client::reirin_protocol::{MAX_LINE_BYTES, SessionSnapshot};
use reirin_client::{
    ApplyOutcome, Client, ClientDelivery, ClientEvent, ClientOptions, Endpoint, MAX_PENDING_BYTES,
    SessionStore,
};
use serde_json::{Value, json};
use std::io::{self, BufRead, BufReader, Write};
use std::net::Shutdown;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const WAIT: Duration = Duration::from_secs(30);
const IO_WAIT: Duration = Duration::from_secs(10);
const SESSION: &str = "bounded-delivery";
const TURN: &str = "bounded-delivery-turn";
const BASELINE_SEQ: u64 = 100;
const LAST_APPLIED_SEQ: u64 = BASELINE_SEQ + 1;
const LABEL_BYTES: usize = 1024 * 1024;
const LABEL_FRAMES: usize = 80;
const PRELOADED_LABELS: usize = 60;
const INITIAL_TEXT: &str = "Baseline answer. ";
const APPLIED_DELTA: &str = "Applied before the stall. ";
const PENDING_DELTA: &str = "Delivered while stalled. ";
const RECOVERED_DELTA: &str = "Produced after overflow. ";

#[derive(Default)]
struct ServerControl {
    stop: AtomicBool,
    stream: Mutex<Option<UnixStream>>,
}

impl ServerControl {
    fn accept(&self, listener: &UnixListener) -> UnixStream {
        let deadline = Instant::now() + WAIT;
        loop {
            assert!(!self.stop.load(Ordering::Acquire), "server canceled");
            match listener.accept() {
                Ok((stream, _)) => {
                    // BSD/macOS inherits O_NONBLOCK from the listening socket.
                    stream.set_nonblocking(false).unwrap();
                    stream.set_read_timeout(Some(IO_WAIT)).unwrap();
                    stream.set_write_timeout(Some(IO_WAIT)).unwrap();
                    *self.stream.lock().unwrap() = Some(stream.try_clone().unwrap());
                    return stream;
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
            assert!(!self.stop.load(Ordering::Acquire), "server canceled");
            match receiver.recv_timeout(Duration::from_millis(10)) {
                Ok(()) => return,
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    assert!(Instant::now() < deadline, "consumer did not release gate");
                }
                Err(error) => panic!("consumer gate closed: {error}"),
            }
        }
    }
}

// Cleanup also runs if a receive times out, a write fails, or an assertion panics.
struct Harness {
    path: PathBuf,
    control: Arc<ServerControl>,
    client: Option<Client>,
    server: Option<JoinHandle<SessionSnapshot>>,
}

impl Harness {
    fn bind() -> (Self, UnixListener) {
        static NEXT_SOCKET: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "reirin-bounded-delivery-{}-{}.sock",
            std::process::id(),
            NEXT_SOCKET.fetch_add(1, Ordering::Relaxed),
        ));
        let listener = UnixListener::bind(&path).unwrap();
        let harness = Self {
            path,
            control: Arc::new(ServerControl::default()),
            client: None,
            server: None,
        };
        listener.set_nonblocking(true).unwrap();
        (harness, listener)
    }

    fn finish(mut self) -> SessionSnapshot {
        drop(self.client.take());
        self.server.take().unwrap().join().expect("server failed")
    }
}

impl Drop for Harness {
    fn drop(&mut self) {
        self.control.stop.store(true, Ordering::Release);
        drop(self.client.take());
        if let Some(stream) = self.control.stream.lock().unwrap().take() {
            let _ = stream.shutdown(Shutdown::Both);
        }
        if let Some(server) = self.server.take() {
            let _ = server.join();
        }
        let _ = std::fs::remove_file(&self.path);
    }
}

fn receive(reader: &mut BufReader<UnixStream>) -> Value {
    let mut line = String::new();
    assert_ne!(reader.read_line(&mut line).unwrap(), 0, "unexpected EOF");
    serde_json::from_str(&line).unwrap()
}

fn send(writer: &mut UnixStream, value: Value) {
    let mut encoded = serde_json::to_vec(&value).unwrap();
    assert!(encoded.len() < MAX_LINE_BYTES);
    encoded.push(b'\n');
    writer.write_all(&encoded).unwrap();
}

fn success(writer: &mut UnixStream, request: &Value, result: Value) {
    send(
        writer,
        json!({"jsonrpc":"2.0", "id":request["id"], "result":result}),
    );
}

fn handshake(reader: &mut BufReader<UnixStream>, writer: &mut UnixStream) {
    let configure = receive(reader);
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
    success(writer, &configure, json!({}));

    let initialize = receive(reader);
    assert_eq!(initialize["method"], "initialize");
    success(
        writer,
        &initialize,
        json!({"_meta":{"reirin":{"reirin_protocol":1}}}),
    );

    let subscribe = receive(reader);
    assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
    success(writer, &subscribe, json!({"seq":0}));
}

fn attach_seed() -> Value {
    let mut result = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../fixtures/protocol/queries.jsonl",
    ))
    .lines()
    .map(|line| serde_json::from_str::<Value>(line).unwrap())
    .find_map(|message| {
        message["result"].get("snapshot")?;
        Some(message["result"].clone())
    })
    .expect("canonical English query fixture has no attach snapshot");
    let snapshot = &mut result["snapshot"];
    let mut assistant = snapshot["blocks"]
        .as_array()
        .unwrap()
        .iter()
        .find(|block| block["kind"] == "assistant")
        .unwrap()
        .clone();
    assistant["block_id"] = json!("answer");
    assistant["turn_id"] = json!(TURN);
    assistant["text"] = json!(INITIAL_TEXT);
    assistant["streaming"] = json!(true);
    snapshot["blocks"] = json!([assistant]);
    snapshot["session"]["session_id"] = json!(SESSION);
    snapshot["session"]["running"] = json!(true);
    snapshot["seq"] = json!(BASELINE_SEQ);
    snapshot["status"] = json!({"phase":"thinking", "label":"Starting bounded delivery"});
    result["session_id"] = json!(SESSION);
    result
}

fn event(seq: u64, kind: &str, mut fields: Value) -> Value {
    fields["session_id"] = json!(SESSION);
    fields["seq"] = json!(seq);
    fields["type"] = json!(kind);
    fields
}

fn notification(params: Value) -> Value {
    json!({"jsonrpc":"2.0", "method":"_reirin/session/event", "params":params})
}

#[derive(Debug, Default)]
struct Traffic {
    logical_bytes: usize,
    attempted_bytes: usize,
    logical_frames: usize,
    written_frames: usize,
    write_failure: Option<io::Error>,
}

impl Traffic {
    fn emit(&mut self, writer: &mut UnixStream, reference: &mut SessionStore, event: Value) {
        // The daemon's authoritative reducer continues even after the wire dies.
        assert_eq!(
            reference.apply_event(event.clone()).unwrap(),
            ApplyOutcome::Applied
        );
        let mut encoded = serde_json::to_vec(&notification(event)).unwrap();
        assert!(
            encoded.len() < MAX_LINE_BYTES,
            "stress frame exceeds line limit"
        );
        encoded.push(b'\n');
        self.logical_bytes += encoded.len();
        self.logical_frames += 1;
        if self.write_failure.is_none() {
            self.attempted_bytes += encoded.len();
            match writer.write_all(&encoded) {
                Ok(()) => self.written_frames += 1,
                Err(error) => self.write_failure = Some(error),
            }
        }
    }
}

fn observe_client_close(reader: &mut BufReader<UnixStream>) {
    let mut line = String::new();
    match reader.read_line(&mut line) {
        Ok(0) => {}
        Err(error)
            if matches!(
                error.kind(),
                io::ErrorKind::ConnectionReset
                    | io::ErrorKind::ConnectionAborted
                    | io::ErrorKind::BrokenPipe
                    | io::ErrorKind::NotConnected
            ) => {}
        other => panic!("first wire did not close while UI remained stalled: {other:?}"),
    }
}

#[derive(Default)]
struct UiStore {
    session: SessionStore,
    snapshots: usize,
    crews: usize,
    connections: usize,
    disconnects: usize,
    reconnects: usize,
}

impl UiStore {
    fn apply(&mut self, event: ClientEvent) {
        match event {
            ClientEvent::SessionSnapshot {
                session_id,
                snapshot,
            } => {
                assert_eq!(session_id, SESSION);
                self.session.apply_snapshot(snapshot).unwrap();
                self.snapshots += 1;
            }
            ClientEvent::SessionCrew { session_id, crew } => {
                assert_eq!(session_id, SESSION);
                self.session.apply_crew(crew).unwrap();
                self.crews += 1;
            }
            ClientEvent::Notification { method, params } => {
                assert_eq!(method, "_reirin/session/event");
                assert_eq!(
                    self.session.apply_event(params).unwrap(),
                    ApplyOutcome::Applied
                );
            }
            ClientEvent::Connected(_) => self.connections += 1,
            ClientEvent::Disconnected(_) => self.disconnects += 1,
            ClientEvent::Reconnecting => self.reconnects += 1,
            ClientEvent::DaemonSubscribed { .. } => {}
            other => panic!("unexpected client event: {other:?}"),
        }
    }
}

fn next_delivery(receiver: &mpsc::Receiver<ClientDelivery>, deadline: Instant) -> ClientDelivery {
    let remaining = deadline.saturating_duration_since(Instant::now());
    assert!(!remaining.is_zero(), "consumer deadline expired");
    receiver
        .recv_timeout(remaining)
        .expect("client delivery timed out")
}

#[test]
fn ui_pending_byte_cap_closes_wire_and_recovers_expired_ring_from_applied_prefix() {
    let seed = attach_seed();
    let (start_tx, start_rx) = mpsc::channel();
    let (continue_tx, continue_rx) = mpsc::channel();
    let (preloaded_tx, preloaded_rx) = mpsc::channel();
    let (closed_tx, closed_rx) = mpsc::channel();
    let (mut harness, listener) = Harness::bind();
    let control = Arc::clone(&harness.control);
    harness.server = Some(thread::spawn(move || {
        let mut writer = control.accept(&listener);
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        handshake(&mut reader, &mut writer);
        let attach = receive(&mut reader);
        assert_eq!(attach["method"], "_reirin/session/attach");
        assert_eq!(attach["params"], json!({"session_id":SESSION}));
        success(&mut writer, &attach, seed.clone());

        let mut reference = SessionStore::default();
        reference.apply_snapshot(seed["snapshot"].clone()).unwrap();
        let prefix = event(
            LAST_APPLIED_SEQ,
            "block_text_delta",
            json!({
                "block_id":"answer", "field":"text", "delta":APPLIED_DELTA,
            }),
        );
        assert_eq!(
            reference.apply_event(prefix.clone()).unwrap(),
            ApplyOutcome::Applied
        );
        send(&mut writer, notification(prefix));
        control.gate(&start_rx);

        let mut seq = LAST_APPLIED_SEQ;
        let mut traffic = Traffic::default();
        let mut emit = |kind: &str, fields: Value| {
            seq += 1;
            traffic.emit(&mut writer, &mut reference, event(seq, kind, fields));
        };
        emit("turn_started", json!({"turn_id":TURN, "root":"foreground"}));
        let label = "L".repeat(LABEL_BYTES);
        for index in 0..LABEL_FRAMES {
            emit(
                "status",
                json!({"status":{"phase":"thinking", "label":label}}),
            );
            if index + 1 == PRELOADED_LABELS {
                // All sixty leases must already reside in UI envelopes, not merely
                // in the socket reader's private handoff, before the final burst.
                control.gate(&continue_rx);
            }
            if index == 20 || index == 70 {
                let delta = if index == 20 {
                    PENDING_DELTA
                } else {
                    RECOVERED_DELTA
                };
                emit(
                    "block_text_delta",
                    json!({"block_id":"answer", "field":"text", "delta":delta}),
                );
            }
        }
        let mut config = seed["snapshot"]["config"].clone();
        config["fast_mode"] = json!(true);
        config["effort"] = json!("medium");
        config["full_access_acknowledged"] = json!(true);
        config["notifications"]["turn_end"] = json!(true);
        emit("config", json!({"config":config}));
        let usage = json!({
            "input_tokens":2048, "output_tokens":321, "cache_read_tokens":1024,
            "cache_write_tokens":128, "reasoning_tokens":64, "context_used":4096,
            "context_size":200000, "cost_usd":0.0125,
        });
        emit("usage", json!({"usage":usage}));
        let mut final_block = seed["snapshot"]["blocks"][0].clone();
        final_block["text"] = json!(format!(
            "{INITIAL_TEXT}{APPLIED_DELTA}{PENDING_DELTA}{RECOVERED_DELTA}"
        ));
        final_block["streaming"] = json!(false);
        emit("block_updated", json!({"block":final_block}));
        emit(
            "status",
            json!({"status":{"phase":"idle", "label":"Recovered without loss"}}),
        );
        emit(
            "turn_finished",
            json!({"turn_id":TURN, "outcome":"completed", "usage":usage}),
        );

        observe_client_close(&mut reader);
        // Neither a write timeout nor a server-initiated shutdown counts as close.
        closed_tx.send(traffic).unwrap();
        drop(reader);
        drop(writer);

        let expected = reference.typed_snapshot().unwrap();
        assert_eq!(
            reference.snapshot.as_ref().unwrap()["turns"][TURN]["state"],
            "finished"
        );
        // A store projection contains client-local turn bookkeeping. Only the
        // typed protocol snapshot is legal on the daemon's fresh-snapshot path.
        let fresh_snapshot = serde_json::to_value(&expected).unwrap();
        assert!(fresh_snapshot.get("turns").is_none());
        assert!(fresh_snapshot.get("observed_foreground").is_none());
        assert!(serde_json::to_vec(&fresh_snapshot).unwrap().len() < 64 * 1024);

        let mut writer = control.accept(&listener);
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        handshake(&mut reader, &mut writer);
        let attach = receive(&mut reader);
        assert_eq!(attach["method"], "_reirin/session/attach");
        assert_eq!(
            attach["params"],
            json!({
                "session_id":SESSION, "since_seq":LAST_APPLIED_SEQ,
            }),
            "reconnect used received/discarded progress instead of applied progress"
        );
        // The retained event ring has expired. Return the real authoritative
        // projection, not an empty replay or a fabricated empty snapshot.
        let crew = fresh_snapshot["crew"].clone();
        success(
            &mut writer,
            &attach,
            json!({"session_id":SESSION, "snapshot":fresh_snapshot, "crew":crew}),
        );
        let finish = receive(&mut reader);
        assert_eq!(finish["method"], "test/finish");
        success(&mut writer, &finish, json!({}));
        expected
    }));

    let (ui_tx, ui_rx) = mpsc::channel();
    let enqueued_labels = AtomicUsize::new(0);
    harness.client = Some(Client::connect(
        ClientOptions {
            endpoint: Some(Endpoint::Unix {
                            primary: harness.path.clone(),
                            anchor: None,
                        }),
            autostart: false,
            ..Default::default()
        },
        move |delivery| {
            let large_label = matches!(delivery.event(), ClientEvent::Notification { method, params }
                if method == "_reirin/session/event" && params["type"] == "status"
                    && params["status"]["label"].as_str().is_some_and(|label| label.len() == LABEL_BYTES));
            // The callback never applies, unwraps, clones, or waits on an envelope.
            if ui_tx.send(delivery).is_ok() && large_label
                && enqueued_labels.fetch_add(1, Ordering::Relaxed) + 1 == PRELOADED_LABELS
            {
                let _ = preloaded_tx.send(());
            }
        },
    ).unwrap());
    harness.client.as_ref().unwrap().attach(SESSION).unwrap();
    let mut ui = UiStore::default();
    let deadline = Instant::now() + WAIT;
    while ui
        .session
        .snapshot
        .as_ref()
        .and_then(|snapshot| snapshot["seq"].as_u64())
        != Some(LAST_APPLIED_SEQ)
    {
        assert!(next_delivery(&ui_rx, deadline).apply(|event| ui.apply(event)));
    }
    assert_eq!(ui.snapshots, 1);
    assert_eq!(ui.crews, 1);
    assert_eq!(ui.connections, 1);
    assert_eq!(
        ui.session.snapshot.as_ref().unwrap()["blocks"][0]["text"],
        format!("{INITIAL_TEXT}{APPLIED_DELTA}")
    );
    let applied_prefix = ui.session.typed_snapshot().unwrap();
    start_tx.send(()).unwrap();

    // From here until close is observed, the UI does not receive any envelopes.
    preloaded_rx
        .recv_timeout(WAIT)
        .expect("callback did not enqueue the sub-cap preload");
    continue_tx.send(()).unwrap();
    let traffic = closed_rx
        .recv_timeout(WAIT)
        .expect("budget overflow did not close the first wire while the UI was stalled");
    assert!(traffic.logical_bytes > MAX_PENDING_BYTES, "{traffic:?}");
    assert!(traffic.attempted_bytes > MAX_PENDING_BYTES, "{traffic:?}");
    assert!(traffic.logical_frames > LABEL_FRAMES, "{traffic:?}");
    assert!(
        traffic.written_frames < traffic.logical_frames,
        "{traffic:?}"
    );
    let write_failure = traffic
        .write_failure
        .as_ref()
        .expect("flood unexpectedly fit on the first wire");
    assert!(
        matches!(
            write_failure.kind(),
            io::ErrorKind::BrokenPipe
                | io::ErrorKind::ConnectionReset
                | io::ErrorKind::ConnectionAborted
                | io::ErrorKind::NotConnected
        ),
        "overflow was socket backpressure rather than prompt close: {write_failure}"
    );
    assert_eq!(ui.session.typed_snapshot().unwrap(), applied_prefix);

    let pending: Vec<_> = ui_rx.try_iter().collect();
    let mut pending_label_bytes = 0;
    let mut pending_encoded_bytes = 0;
    for delivery in &pending {
        let ClientEvent::Notification { method, params } = delivery.event() else {
            panic!("unexpected pending envelope: {:?}", delivery.event());
        };
        assert_eq!(method, "_reirin/session/event");
        pending_label_bytes += params["status"]["label"].as_str().map_or(0, str::len);
        pending_encoded_bytes += serde_json::to_vec(&notification(params.clone()))
            .unwrap()
            .len()
            + 1;
    }
    assert!(pending_label_bytes >= PRELOADED_LABELS * LABEL_BYTES);
    assert!(pending_label_bytes <= MAX_PENDING_BYTES);
    assert!(pending_encoded_bytes <= MAX_PENDING_BYTES);
    assert!(pending_label_bytes < LABEL_FRAMES * LABEL_BYTES);
    for delivery in pending {
        let mut invoked = false;
        assert!(
            !delivery.apply(|event| {
                invoked = true;
                ui.apply(event);
            }),
            "canceled delivery was applied"
        );
        assert!(!invoked, "stale delivery invoked its reducer closure");
    }
    assert_eq!(ui.session.typed_snapshot().unwrap(), applied_prefix);

    let deadline = Instant::now() + WAIT;
    while ui.snapshots != 2 || ui.crews != 2 {
        assert!(next_delivery(&ui_rx, deadline).apply(|event| ui.apply(event)));
        assert!(ui.snapshots <= 2, "unexpected extra reconnect snapshot");
        assert!(ui.crews <= 2, "unexpected extra computed crew");
    }
    let reply = harness
        .client
        .as_ref()
        .unwrap()
        .call("test/finish", json!({}), IO_WAIT)
        .unwrap();
    assert!(reply.apply(|result| assert_eq!(result.unwrap(), json!({}))));
    let expected = harness.finish();
    let actual = ui.session.typed_snapshot().unwrap();
    assert_eq!(
        actual, expected,
        "snapshot recovery differs from uninterrupted reduction"
    );
    assert_eq!(actual.status.phase.as_str(), "idle");
    assert_eq!(actual.status.label, "Recovered without loss");
    assert!(!actual.session.running);
    assert!(actual.config.fast_mode);
    assert!(actual.config.full_access_acknowledged);
    assert!(actual.config.notifications.turn_end);
    assert_eq!(actual.config.effort.as_deref(), Some("medium"));
    assert_eq!(actual.usage.output_tokens, Some(321));
    assert_eq!(actual.usage.cache_write_tokens, Some(128));
    assert_eq!(actual.usage.cost_usd, Some(0.0125));
    let snapshot = ui.session.snapshot.as_ref().unwrap();
    assert_eq!(
        snapshot["blocks"][0]["text"],
        format!("{INITIAL_TEXT}{APPLIED_DELTA}{PENDING_DELTA}{RECOVERED_DELTA}")
    );
    assert_eq!(snapshot["blocks"][0]["streaming"], false);
    assert!(snapshot.get("turns").is_none());
    assert_eq!(ui.connections, 2);
    assert_eq!(ui.disconnects, 1);
    assert_eq!(ui.reconnects, 1);
}
