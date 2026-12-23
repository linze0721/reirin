#![cfg(unix)]
use reirin_client::{
    ApplyOutcome, Client, ClientDelivery, ClientEvent, ClientOptions, Endpoint, SessionStore,
};
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::{Mutex, mpsc};
use std::time::Duration;

fn recv(reader: &mut BufReader<UnixStream>) -> Value {
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();
    serde_json::from_str(&line).unwrap()
}
fn send(writer: &mut UnixStream, value: Value) {
    writeln!(writer, "{value}").unwrap();
}
fn success(writer: &mut UnixStream, request: &Value, result: Value) {
    send(
        writer,
        json!({"jsonrpc":"2.0","id":request["id"],"result":result}),
    );
}
fn handshake(reader: &mut BufReader<UnixStream>, writer: &mut UnixStream) -> Value {
    let mut configure = recv(reader);
    assert_eq!(configure["method"], "_reirin/connection/configure");
    let params = configure["params"].as_object().unwrap();
    assert_eq!(params.len(), 1);
    let environment = params["environment"].as_object().unwrap();
    assert!(environment.values().all(Value::is_string));
    success(writer, &configure, json!({}));
    initialize_handshake(reader, writer);
    configure["params"]["environment"].take()
}
fn initialize_handshake(reader: &mut BufReader<UnixStream>, writer: &mut UnixStream) {
    let initialize = recv(reader);
    assert_eq!(initialize["method"], "initialize");
    success(
        writer,
        &initialize,
        json!({"_meta":{"reirin":{"reirin_protocol":1}}}),
    );
}
fn socket(name: &str) -> (std::path::PathBuf, UnixListener) {
    let path =
        std::env::temp_dir().join(format!("reirin-client-{name}-{}.sock", std::process::id()));
    let listener = UnixListener::bind(&path).unwrap();
    (path, listener)
}
fn wait_event(
    rx: &mpsc::Receiver<ClientDelivery>,
    predicate: impl Fn(&ClientEvent) -> bool,
) -> ClientEvent {
    loop {
        let delivery = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        let mut matched = None;
        assert!(delivery.apply(|event| {
            if predicate(&event) {
                matched = Some(event);
            }
        }));
        if let Some(event) = matched {
            return event;
        }
    }
}
fn call_result(
    client: &Client,
    method: &str,
    params: Value,
) -> std::result::Result<Value, reirin_client::reirin_protocol::RpcError> {
    let reply = client.call(method, params, Duration::from_secs(3)).unwrap();
    let mut result = None;
    assert!(reply.apply(|reply| result = Some(reply)));
    result.unwrap()
}
fn call(client: &Client, method: &str, params: Value) -> Value {
    call_result(client, method, params).unwrap()
}
fn drain_events(rx: &mpsc::Receiver<ClientDelivery>) -> Vec<ClientEvent> {
    let mut events = Vec::new();
    for delivery in rx.try_iter() {
        assert!(delivery.apply(|event| events.push(event)));
    }
    events
}
fn snapshot() -> Value {
    json!({"session":{"session_id":"s","title":"test","workspace_root":"/tmp","created_at_ms":0,"updated_at_ms":0,"running":false,"background_turns":0,"attention":0,"model":"test","attached_clients":1,"history_len":0},
        "seq":1,"blocks":[],"draft":{"revision":0,"text":"","attachments":[],"skills":[]},"interactions":[],"status":{"phase":"idle","label":""},"progress":{"nodes":[]},"activity":[],"children":[],"background":[],"usage":{},"config":{"model":"test","provider":"test","fast_mode":false,"permission_mode":"ask","full_access_acknowledged":false,"notifications":{"turn_end":false,"attention_required":false,"max":false},"workspaces":[]}})
}
fn crew(sampled_at_ms: i64, xp: u64) -> Value {
    json!({
        "kind":"crew", "workspace_root":"/tmp", "level":1, "xp":xp,
        "level_xp":0, "next_level_xp":100, "streak":0,
        "counters":{"tests_fixed":0,"stages_cleared":0,"files_committed":0,"turns_completed":0,"approvals_granted":0},
        "achievements":[], "recent_awards":[], "sampled_at_ms":sampled_at_ms,
        "employees":[], "hidden_employees":0, "facilities":[],
        "mission":{"active":false,"goal":"","stages":[],"started_ms":0,"xp":0,"tool_calls":0,"failed_tools":0,"tests_fixed":0,"stages_cleared":0,"files_committed":0,"approvals":0},
        "services":{"turn_running":false,"planner":"off"},
        "awaiting_user":false, "achievement_catalog":[],
        "cemetery":{"available":true,"source_error":null,"incomplete":false,"offset":0,"total":0,"next_offset":null,"revision":0,"records":[]}
    })
}
#[test]
fn stalled_callback_keeps_reader_draining_and_replays_without_loss() {
    fn event(seq: u64, kind: &str, mut params: Value) -> Value {
        params["session_id"] = json!("s");
        params["seq"] = json!(seq);
        params["type"] = json!(kind);
        params
    }

    let initial_snapshot = snapshot();
    let mut events = vec![
        event(
            2,
            "turn_started",
            json!({"turn_id":"turn","root":"foreground"}),
        ),
        event(
            3,
            "status",
            json!({"status":{"phase":"thinking","label":"Working"}}),
        ),
        event(
            4,
            "block_added",
            json!({"block":{"block_id":"answer","kind":"assistant","created_at_ms":1,"text":"","streaming":true}}),
        ),
        event(5, "suggestion", json!({"text":"retained across reconnect"})),
        event(
            6,
            "notice",
            json!({"level":"info","text":"turn in progress"}),
        ),
    ];
    let first_delta_seq = 7;
    let mut seq = first_delta_seq;
    let delta = "x".repeat(8 * 1024);
    // Four MiB exceeds the old 256-frame queue plus the constrained socket buffer.
    for _ in 0..512 {
        events.push(event(
            seq,
            "block_text_delta",
            json!({"block_id":"answer","field":"text","delta":delta}),
        ));
        seq += 1;
    }
    let first_connection_events = events.len();
    let last_first_connection_seq = seq - 1;
    let tail = " replayed tail";
    events.push(event(
        seq,
        "block_text_delta",
        json!({"block_id":"answer","field":"text","delta":tail}),
    ));
    seq += 1;
    let final_text = delta.repeat(512) + tail;
    events.push(event(seq, "block_updated", json!({"block":{"block_id":"answer","kind":"assistant","created_at_ms":1,"text":final_text,"streaming":false}})));
    seq += 1;
    events.push(event(
        seq,
        "status",
        json!({"status":{"phase":"idle","label":"Idle"}}),
    ));
    seq += 1;
    events.push(event(
        seq,
        "turn_finished",
        json!({"turn_id":"turn","outcome":"completed","usage":{}}),
    ));
    let final_seq = seq;
    let expected_event_count = events.len();
    let mut reference = SessionStore::default();
    reference.apply_snapshot(initial_snapshot.clone()).unwrap();
    for event in &events {
        assert_eq!(
            reference.apply_event(event.clone()).unwrap(),
            ApplyOutcome::Applied
        );
    }

    let (blocked_tx, blocked_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel();
    let release_rx = Mutex::new(release_rx);
    let (written_tx, written_rx) = mpsc::channel();
    let (closed_tx, closed_rx) = mpsc::channel();
    let (path, listener) = socket("stalled-callback");
    let server = std::thread::spawn(move || {
        let (mut writer, _) = listener.accept().unwrap();
        writer
            .set_write_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let send_buffer: libc::c_int = 32 * 1024;
        // SAFETY: The descriptor is a live socket and the option points to a valid c_int.
        let configured = unsafe {
            libc::setsockopt(
                writer.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_SNDBUF,
                (&send_buffer as *const libc::c_int).cast(),
                std::mem::size_of_val(&send_buffer) as libc::socklen_t,
            )
        };
        assert_eq!(configured, 0);
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        handshake(&mut reader, &mut writer);
        let subscribe = recv(&mut reader);
        assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
        success(&mut writer, &subscribe, json!({"seq":0}));
        let attach = recv(&mut reader);
        assert_eq!(attach["method"], "_reirin/session/attach");
        assert_eq!(attach["params"], json!({"session_id":"s"}));
        success(
            &mut writer,
            &attach,
            json!({"session_id":"s","snapshot":initial_snapshot}),
        );
        let written = (|| -> std::io::Result<()> {
            for event in &events[..first_connection_events] {
                writeln!(
                    writer,
                    "{}",
                    json!({"jsonrpc":"2.0","method":"_reirin/session/event","params":event})
                )?;
            }
            Ok(())
        })()
        .map_err(|error| error.to_string());
        let complete = written.is_ok();
        written_tx.send(written).unwrap();
        if !complete {
            return;
        }
        writer.shutdown(std::net::Shutdown::Both).unwrap();
        drop(reader);
        drop(writer);
        closed_tx.send(()).unwrap();

        let (mut writer, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        handshake(&mut reader, &mut writer);
        let subscribe = recv(&mut reader);
        assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
        success(&mut writer, &subscribe, json!({"seq":0}));
        let attach = recv(&mut reader);
        assert_eq!(attach["method"], "_reirin/session/attach");
        assert_eq!(
            attach["params"],
            json!({"session_id":"s","since_seq":last_first_connection_seq})
        );
        success(
            &mut writer,
            &attach,
            json!({"session_id":"s","replay_from":last_first_connection_seq + 1}),
        );
        for event in &events[first_connection_events..] {
            send(
                &mut writer,
                json!({"jsonrpc":"2.0","method":"_reirin/session/event","params":event}),
            );
        }
        let finish = recv(&mut reader);
        assert_eq!(finish["method"], "test/finish");
        success(&mut writer, &finish, json!({}));
    });
    let (tx, rx) = mpsc::channel();
    let client = Client::connect(
        ClientOptions {
            endpoint: Some(Endpoint::Unix {
                primary: path.clone(),
                anchor: None,
            }),
            autostart: false,
            ..Default::default()
        },
        move |delivery| {
            if matches!(
                delivery.event(),
                ClientEvent::Notification { method, params }
                    if method == "_reirin/session/event" && params["seq"] == first_delta_seq
            ) {
                blocked_tx.send(()).unwrap();
                release_rx.lock().unwrap().recv().unwrap();
            }
            let _ = tx.send(delivery);
        },
    )
    .unwrap();
    wait_event(&rx, |event| matches!(event, ClientEvent::Connected(_)));
    client.attach("s").unwrap();
    blocked_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    // Neither the four-MiB write nor the mid-turn close may require callback progress.
    let written = written_rx.recv_timeout(Duration::from_secs(10));
    let closed = if matches!(&written, Ok(Ok(()))) {
        closed_rx.recv_timeout(Duration::from_secs(5))
    } else {
        Err(mpsc::RecvTimeoutError::Disconnected)
    };
    let released = release_tx.send(());
    if !matches!(&written, Ok(Ok(()))) || closed.is_err() {
        // Release the gate and clean up even when exercising the old bounded handoff.
        drop(client);
        let joined = server.join();
        std::fs::remove_file(path).unwrap();
        assert!(released.is_ok());
        assert!(joined.is_ok());
        panic!("socket reader was consumer-backpressured: writes={written:?}, close={closed:?}");
    }
    released.unwrap();

    let mut actual = SessionStore::default();
    let mut snapshot_count = 0;
    let mut event_count = 0;
    let mut delivered_seq = 1;
    let mut reconnects = 0;
    let mut disconnects = 0;
    loop {
        let mut complete = false;
        let delivery = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(delivery.apply(|event| match event {
            ClientEvent::SessionSnapshot {
                session_id,
                snapshot,
            } => {
                assert_eq!(session_id, "s");
                snapshot_count += 1;
                assert_eq!(
                    snapshot_count, 1,
                    "reconnect must replay, not replace the snapshot"
                );
                actual.apply_snapshot(snapshot).unwrap();
            }
            ClientEvent::Notification { method, params } => {
                assert_eq!(method, "_reirin/session/event");
                let seq = params["seq"].as_u64().unwrap();
                assert_eq!(seq, delivered_seq + 1);
                assert_eq!(actual.apply_event(params).unwrap(), ApplyOutcome::Applied);
                delivered_seq = seq;
                event_count += 1;
                if seq == final_seq {
                    complete = true;
                }
            }
            ClientEvent::Disconnected(_) => {
                assert_eq!(delivered_seq, last_first_connection_seq);
                disconnects += 1;
            }
            ClientEvent::Connected(_) => reconnects += 1,
            ClientEvent::Response { .. } => panic!("internal replay emitted a public response"),
            ClientEvent::SessionAttachFailed { .. } => panic!("mid-turn replay attach failed"),
            _ => {}
        }));
        if complete {
            break;
        }
    }
    call(&client, "test/finish", json!({}));
    drop(client);
    server.join().unwrap();
    std::fs::remove_file(path).unwrap();
    assert_eq!(snapshot_count, 1);
    assert_eq!(event_count, expected_event_count);
    assert_eq!(reconnects, 1);
    assert_eq!(disconnects, 1);
    assert!(
        actual.snapshot == reference.snapshot,
        "replayed raw projection differs from uninterrupted delivery"
    );
    assert_eq!(actual.suggestion, reference.suggestion);
    assert_eq!(actual.notices, reference.notices);
    let snapshot = actual.snapshot.as_ref().unwrap();
    assert_eq!(snapshot["seq"], final_seq);
    assert_eq!(snapshot["blocks"][0]["streaming"], false);
    assert_eq!(snapshot["status"]["phase"], "idle");
    assert_eq!(snapshot["session"]["running"], false);
    assert_eq!(snapshot["turns"]["turn"]["state"], "finished");
}

#[test]
fn pending_call_disconnects_before_valid_ui_delivery_is_released() {
    let (path, listener) = socket("pending-call-ui-drain");
    let server = std::thread::spawn(move || {
        let (mut writer, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        handshake(&mut reader, &mut writer);
        let subscribe = recv(&mut reader);
        assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
        success(&mut writer, &subscribe, json!({"seq":0}));
        let attach = recv(&mut reader);
        assert_eq!(attach["method"], "_reirin/session/attach");
        success(
            &mut writer,
            &attach,
            json!({"session_id":"s","snapshot":snapshot()}),
        );
        let pending = recv(&mut reader);
        assert_eq!(pending["method"], "test/no-response");
        writer.shutdown(std::net::Shutdown::Both).unwrap();
    });
    let (tx, rx) = mpsc::channel();
    let client = Client::connect(
        ClientOptions {
            endpoint: Some(Endpoint::Unix {
                primary: path.clone(),
                anchor: None,
            }),
            autostart: false,
            ..Default::default()
        },
        move |delivery| {
            let _ = tx.send(delivery);
        },
    )
    .unwrap();
    wait_event(&rx, |event| matches!(event, ClientEvent::Connected(_)));
    client.attach("s").unwrap();
    let held = loop {
        let delivery = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        if matches!(delivery.event(), ClientEvent::SessionSnapshot { .. }) {
            break delivery;
        }
        assert!(delivery.apply(|_| {}));
    };
    // The server closes without replying while this valid snapshot stays UI-owned.
    let result = client.call("test/no-response", json!({}), Duration::from_secs(3));
    let disconnected = matches!(&result, Err(reirin_client::Error::Disconnected));
    let mut store = SessionStore::default();
    let applied = held.apply(|event| match event {
        ClientEvent::SessionSnapshot {
            session_id,
            snapshot,
        } => {
            assert_eq!(session_id, "s");
            store.apply_snapshot(snapshot).unwrap();
        }
        _ => unreachable!(),
    });
    drop(client);
    server.join().unwrap();
    std::fs::remove_file(path).unwrap();
    assert!(
        disconnected,
        "pending call must fail before UI drain, not time out"
    );
    assert!(applied, "normal EOF must not cancel the held UI delivery");
    assert_eq!(store.snapshot.as_ref().unwrap()["seq"], 1);
}

#[test]
fn local_preamble_captures_process_environment_on_every_connection() {
    let expected_environment = Value::Object(
        std::env::vars_os()
            .map(|(name, value)| {
                let name = name
                    .into_string()
                    .unwrap_or_else(|_| panic!("test environment name must be UTF-8"));
                let value = value
                    .into_string()
                    .unwrap_or_else(|_| panic!("test environment value must be UTF-8"));
                (name, Value::String(value))
            })
            .collect(),
    );
    let (path, listener) = socket("configure-reconnect");
    let server = std::thread::spawn(move || {
        for connection in 0..2 {
            let (mut writer, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(writer.try_clone().unwrap());
            let environment = handshake(&mut reader, &mut writer);
            // Never print captured credentials in assertion failures.
            assert!(environment == expected_environment);
            let subscribe = recv(&mut reader);
            assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
            success(&mut writer, &subscribe, json!({"seq":0}));
            let ready = recv(&mut reader);
            assert_eq!(ready["method"], "test/ready");
            assert_eq!(ready["params"]["connection"], connection);
            success(&mut writer, &ready, json!({"connection":connection}));
            if connection == 0 {
                writer.shutdown(std::net::Shutdown::Both).unwrap();
            } else {
                // Ordinary desktop Drop closes transport without bridge EOF control.
                let mut line = String::new();
                assert_eq!(reader.read_line(&mut line).unwrap(), 0);
            }
        }
    });
    let (tx, rx) = mpsc::channel();
    let client = Client::connect(
        ClientOptions {
            endpoint: Some(Endpoint::Unix {
                primary: path.clone(),
                anchor: None,
            }),
            autostart: false,
            ..Default::default()
        },
        move |delivery| {
            let _ = tx.send(delivery);
        },
    )
    .unwrap();
    for connection in 0..2 {
        wait_event(&rx, |event| matches!(event, ClientEvent::Connected(_)));
        assert_eq!(
            call(&client, "test/ready", json!({"connection":connection}))["connection"],
            connection
        );
    }
    drop(client);
    server.join().unwrap();
    std::fs::remove_file(path).unwrap();
}

#[test]
fn correlation_bidirectional_requests_and_reconnect_since_seq() {
    let (path, listener) = socket("reconnect");
    let server = std::thread::spawn(move || {
        let (mut writer, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        handshake(&mut reader, &mut writer);
        let subscribe = recv(&mut reader);
        success(&mut writer, &subscribe, json!({"seq":0}));
        let first = recv(&mut reader);
        let second = recv(&mut reader);
        success(&mut writer, &second, json!({"echo":second["params"]}));
        success(&mut writer, &first, json!({"echo":first["params"]}));
        send(
            &mut writer,
            json!({"jsonrpc":"2.0","id":"server-question","method":"test/question","params":{}}),
        );
        let answer = recv(&mut reader);
        assert_eq!(answer["id"], "server-question");
        assert_eq!(answer["result"]["ok"], true);
        let attach = recv(&mut reader);
        assert_eq!(attach["method"], "_reirin/session/attach");
        success(
            &mut writer,
            &attach,
            json!({"session_id":"s","snapshot":snapshot()}),
        );
        send(
            &mut writer,
            json!({"jsonrpc":"2.0","method":"_reirin/session/event","params":{"session_id":"s","seq":2,"type":"suggestion","text":"next"}}),
        );
        writer.shutdown(std::net::Shutdown::Both).unwrap();
        drop(reader);
        drop(writer);
        let (mut writer, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        handshake(&mut reader, &mut writer);
        let subscribe = recv(&mut reader);
        success(&mut writer, &subscribe, json!({"seq":0}));
        let attach = recv(&mut reader);
        assert_eq!(attach["params"]["since_seq"], 2);
        success(
            &mut writer,
            &attach,
            json!({"session_id":"s","replay_from":3}),
        );
        send(
            &mut writer,
            json!({"jsonrpc":"2.0","method":"_reirin/session/event","params":{"session_id":"s","seq":3,"type":"suggestion","text":"resumed"}}),
        );
        let stop = recv(&mut reader);
        success(&mut writer, &stop, json!({}));
    });
    let (tx, rx) = mpsc::channel();
    let client = Client::connect(
        ClientOptions {
            endpoint: Some(Endpoint::Unix {
                primary: path.clone(),
                anchor: None,
            }),
            autostart: false,
            ..Default::default()
        },
        move |delivery| {
            let _ = tx.send(delivery);
        },
    )
    .unwrap();
    wait_event(&rx, |event| matches!(event, ClientEvent::Connected(_)));
    let first = client.request("test/echo", json!(1)).unwrap();
    let second = client.request("test/echo", json!(2)).unwrap();
    let event = wait_event(
        &rx,
        |event| matches!(event,ClientEvent::Response{id,..} if *id==second),
    );
    assert!(matches!(&event,ClientEvent::Response{result:Ok(value),..} if value["echo"]==2));
    let event = wait_event(
        &rx,
        |event| matches!(event,ClientEvent::Response{id,..} if *id==first),
    );
    assert!(matches!(&event,ClientEvent::Response{result:Ok(value),..} if value["echo"]==1));
    let event = wait_event(&rx, |event| {
        matches!(event, ClientEvent::ServerRequest { .. })
    });
    if let ClientEvent::ServerRequest { id, .. } = event {
        client.respond(id, Ok(json!({"ok":true}))).unwrap();
    }
    client.attach("s").unwrap();
    wait_event(&rx, |event| {
        matches!(event, ClientEvent::SessionSnapshot { .. })
    });
    wait_event(
        &rx,
        |event| matches!(event,ClientEvent::Notification{params,..} if params["text"]=="resumed"),
    );
    call(&client, "test/finish", json!({}));
    drop(client);
    server.join().unwrap();
    std::fs::remove_file(path).unwrap();
}

#[test]
fn replay_attach_refreshes_crew_without_advancing_reconnect_cursor() {
    let (path, listener) = socket("replay-crew");
    let server = std::thread::spawn(move || {
        for connection in 0..3 {
            let (mut writer, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(writer.try_clone().unwrap());
            handshake(&mut reader, &mut writer);
            let subscribe = recv(&mut reader);
            assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
            success(&mut writer, &subscribe, json!({"seq":0}));
            let attach = recv(&mut reader);
            assert_eq!(attach["method"], "_reirin/session/attach");
            match connection {
                0 => {
                    assert_eq!(attach["params"], json!({"session_id":"s"}));
                    let mut initial_snapshot = snapshot();
                    initial_snapshot["seq"] = json!(10);
                    success(
                        &mut writer,
                        &attach,
                        json!({"session_id":"s","snapshot":initial_snapshot,"crew":crew(1,10)}),
                    );
                }
                1 => {
                    assert_eq!(attach["params"], json!({"session_id":"s","since_seq":10}));
                    success(
                        &mut writer,
                        &attach,
                        json!({"session_id":"s","replay_from":11,"crew":crew(2,20)}),
                    );
                    send(
                        &mut writer,
                        json!({"jsonrpc":"2.0","method":"_reirin/session/event","params":{"session_id":"s","seq":11,"type":"suggestion","text":"first reconnect"}}),
                    );
                }
                2 => {
                    assert_eq!(attach["params"], json!({"session_id":"s","since_seq":11}));
                    success(
                        &mut writer,
                        &attach,
                        json!({"session_id":"s","replay_from":12}),
                    );
                    send(
                        &mut writer,
                        json!({"jsonrpc":"2.0","method":"_reirin/session/event","params":{"session_id":"s","seq":12,"type":"suggestion","text":"second reconnect"}}),
                    );
                }
                _ => unreachable!(),
            }
            if connection < 2 {
                writer.shutdown(std::net::Shutdown::Both).unwrap();
            } else {
                let finish = recv(&mut reader);
                assert_eq!(finish["method"], "test/finish");
                success(&mut writer, &finish, json!({}));
            }
        }
    });
    let (tx, rx) = mpsc::channel();
    let client = Client::connect(
        ClientOptions {
            endpoint: Some(Endpoint::Unix {
                primary: path.clone(),
                anchor: None,
            }),
            autostart: false,
            ..Default::default()
        },
        move |delivery| {
            let _ = tx.send(delivery);
        },
    )
    .unwrap();
    wait_event(&rx, |event| matches!(event, ClientEvent::Connected(_)));
    client.attach("s").unwrap();
    let mut store = SessionStore::default();
    let mut order = Vec::new();
    let mut crews = Vec::new();
    loop {
        let mut complete = false;
        let delivery = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(delivery.apply(|event| match event {
            ClientEvent::SessionSnapshot {
                session_id,
                snapshot,
            } => {
                assert_eq!(session_id, "s");
                store.apply_snapshot(snapshot).unwrap();
                order.push("snapshot");
            }
            ClientEvent::SessionCrew { session_id, crew } => {
                assert_eq!(session_id, "s");
                assert_eq!(store.snapshot.as_ref().unwrap()["seq"], 10);
                store.apply_crew(crew).unwrap();
                assert_eq!(store.snapshot.as_ref().unwrap()["seq"], 10);
                crews.push(store.snapshot.as_ref().unwrap()["crew"].clone());
                order.push("crew");
            }
            ClientEvent::Notification { method, params } => {
                assert_eq!(method, "_reirin/session/event");
                let seq = params["seq"].as_u64().unwrap();
                assert_eq!(store.apply_event(params).unwrap(), ApplyOutcome::Applied);
                order.push("event");
                if seq == 12 {
                    complete = true;
                }
            }
            ClientEvent::SessionAttachFailed { .. } => panic!("replay attach failed"),
            _ => {}
        }));
        if complete {
            break;
        }
    }
    assert_eq!(order, vec!["snapshot", "crew", "crew", "event", "event"]);
    assert_eq!(crews, vec![crew(1, 10), crew(2, 20)]);
    assert_eq!(store.snapshot.as_ref().unwrap()["crew"], crew(2, 20));
    assert_eq!(store.snapshot.as_ref().unwrap()["seq"], 12);
    assert_eq!(store.suggestion.as_deref(), Some("second reconnect"));
    call(&client, "test/finish", json!({}));
    drop(client);
    server.join().unwrap();
    std::fs::remove_file(path).unwrap();
}

#[test]
fn resume_targets_register_resolved_sessions_for_reconnect() {
    for target in ["remembered", "last"] {
        let (path, listener) = socket(&format!("resume-{target}"));
        let server = std::thread::spawn(move || {
            let (mut writer, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(writer.try_clone().unwrap());
            handshake(&mut reader, &mut writer);
            let subscribe = recv(&mut reader);
            assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
            success(&mut writer, &subscribe, json!({"seq":0}));
            let resume = recv(&mut reader);
            assert_eq!(resume["method"], "_reirin/session/attach");
            assert_eq!(
                resume["params"],
                json!({"resume_target":target,"workspace_root":"/tmp"})
            );
            let mut resumed_snapshot = snapshot();
            resumed_snapshot["session"]["session_id"] = json!("resolved-s");
            resumed_snapshot["seq"] = json!(7);
            success(
                &mut writer,
                &resume,
                json!({"session_id":"resolved-s","snapshot":resumed_snapshot,"crew":crew(7,70)}),
            );
            send(
                &mut writer,
                json!({"jsonrpc":"2.0","method":"_reirin/session/event","params":{"session_id":"resolved-s","seq":8,"type":"suggestion","text":"before reconnect"}}),
            );
            writer.shutdown(std::net::Shutdown::Both).unwrap();
            drop(reader);
            drop(writer);
            let (mut writer, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(writer.try_clone().unwrap());
            handshake(&mut reader, &mut writer);
            let subscribe = recv(&mut reader);
            assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
            success(&mut writer, &subscribe, json!({"seq":0}));
            let attach = recv(&mut reader);
            assert_eq!(attach["method"], "_reirin/session/attach");
            assert_eq!(
                attach["params"],
                json!({"session_id":"resolved-s","since_seq":8})
            );
            success(
                &mut writer,
                &attach,
                json!({"session_id":"resolved-s","replay_from":9}),
            );
            send(
                &mut writer,
                json!({"jsonrpc":"2.0","method":"_reirin/session/event","params":{"session_id":"resolved-s","seq":9,"type":"suggestion","text":"resumed"}}),
            );
            let finish = recv(&mut reader);
            assert_eq!(finish["method"], "test/finish");
            success(&mut writer, &finish, json!({}));
        });
        let (tx, rx) = mpsc::channel();
        let client = Client::connect(
            ClientOptions {
                endpoint: Some(Endpoint::Unix {
                    primary: path.clone(),
                    anchor: None,
                }),
                autostart: false,
                ..Default::default()
            },
            move |delivery| {
                let _ = tx.send(delivery);
            },
        )
        .unwrap();
        wait_event(&rx, |event| matches!(event, ClientEvent::Connected(_)));
        let params = json!({"resume_target":target,"workspace_root":"/tmp"});
        let (request_id, mut response) = if target == "remembered" {
            (
                Some(client.request("_reirin/session/attach", params).unwrap()),
                None,
            )
        } else {
            let result = call(&client, "_reirin/session/attach", params);
            assert_eq!(result["session_id"], "resolved-s");
            assert_eq!(result["snapshot"]["session"]["session_id"], "resolved-s");
            assert_eq!(result["snapshot"]["seq"], 7);
            assert_eq!(result["crew"], crew(7, 70));
            (None, Some(result))
        };
        let mut snapshots = Vec::new();
        let mut crews = Vec::new();
        let mut notifications = Vec::new();
        loop {
            let mut complete = false;
            let delivery = rx.recv_timeout(Duration::from_secs(5)).unwrap();
            assert!(delivery.apply(|event| match event {
                ClientEvent::SessionSnapshot {
                    session_id,
                    snapshot,
                } => snapshots.push((session_id, snapshot)),
                ClientEvent::SessionCrew { session_id, crew } => {
                    assert_eq!(snapshots.len(), 1);
                    crews.push((session_id, crew));
                }
                ClientEvent::Response { id, result } => {
                    assert_eq!(
                        Some(id),
                        request_id,
                        "blocking calls must not emit Response"
                    );
                    assert!(response.is_none());
                    response = Some(result.unwrap());
                }
                ClientEvent::Notification { method, params } => {
                    assert_eq!(method, "_reirin/session/event");
                    let resumed = params["text"] == "resumed";
                    notifications.push(params);
                    if resumed {
                        complete = true;
                    }
                }
                ClientEvent::SessionAttachFailed { .. } => panic!("resume attach failed"),
                _ => {}
            }));
            if complete {
                break;
            }
        }
        let result = response.expect("resume attach response");
        assert_eq!(result["session_id"], "resolved-s");
        assert_eq!(result["snapshot"]["session"]["session_id"], "resolved-s");
        assert_eq!(result["snapshot"]["seq"], 7);
        assert_eq!(
            snapshots,
            vec![("resolved-s".to_owned(), result["snapshot"].clone())]
        );
        assert_eq!(result["crew"], crew(7, 70));
        assert_eq!(
            crews,
            vec![("resolved-s".to_owned(), result["crew"].clone())]
        );
        assert_eq!(
            notifications,
            vec![
                json!({"session_id":"resolved-s","seq":8,"type":"suggestion","text":"before reconnect"}),
                json!({"session_id":"resolved-s","seq":9,"type":"suggestion","text":"resumed"})
            ]
        );
        call(&client, "test/finish", json!({}));
        drop(client);
        server.join().unwrap();
        std::fs::remove_file(path).unwrap();
    }
}

#[test]
fn failed_resume_has_no_fake_session_attach_failure() {
    let (path, listener) = socket("resume-failure");
    let server = std::thread::spawn(move || {
        let (mut writer, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        handshake(&mut reader, &mut writer);
        let subscribe = recv(&mut reader);
        success(&mut writer, &subscribe, json!({"seq":0}));
        for params in [
            json!({"resume_target":"remembered","workspace_root":"/tmp"}),
            json!({"session_id":"missing"}),
        ] {
            let attach = recv(&mut reader);
            assert_eq!(attach["method"], "_reirin/session/attach");
            assert_eq!(attach["params"], params);
            send(
                &mut writer,
                json!({"jsonrpc":"2.0","id":attach["id"],"error":{"code":-32000,"message":"session not found","data":{"code":"session_not_found"}}}),
            );
        }
        let finish = recv(&mut reader);
        assert_eq!(finish["method"], "test/finish");
        success(&mut writer, &finish, json!({}));
    });
    let (tx, rx) = mpsc::channel();
    let client = Client::connect(
        ClientOptions {
            endpoint: Some(Endpoint::Unix {
                primary: path.clone(),
                anchor: None,
            }),
            autostart: false,
            ..Default::default()
        },
        move |delivery| {
            let _ = tx.send(delivery);
        },
    )
    .unwrap();
    wait_event(&rx, |event| matches!(event, ClientEvent::Connected(_)));
    for params in [
        json!({"resume_target":"remembered","workspace_root":"/tmp"}),
        json!({"session_id":"missing"}),
    ] {
        let error = call_result(&client, "_reirin/session/attach", params).unwrap_err();
        assert_eq!(error.code, -32000);
    }
    // Blocking calls have leased replies, not redundant Response callbacks.
    call(&client, "test/finish", json!({}));
    let events = drain_events(&rx);
    let failures: Vec<_> = events
        .iter()
        .filter_map(|event| match event {
            ClientEvent::SessionAttachFailed { session_id, .. } => Some(session_id.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(failures, vec!["missing"]);
    assert_eq!(
        events
            .iter()
            .filter(|event| matches!(event, ClientEvent::Response { result: Err(_), .. }))
            .count(),
        0
    );
    assert!(
        !events
            .iter()
            .any(|event| matches!(event, ClientEvent::SessionSnapshot { .. }))
    );
    drop(client);
    server.join().unwrap();
    std::fs::remove_file(path).unwrap();
}

#[test]
fn session_gap_reattaches_without_since_seq_and_resumes_notifications() {
    let (path, listener) = socket("session-gap");
    let server = std::thread::spawn(move || {
        let (mut writer, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        handshake(&mut reader, &mut writer);
        let subscribe = recv(&mut reader);
        assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
        success(&mut writer, &subscribe, json!({"seq":0}));
        let attach = recv(&mut reader);
        assert_eq!(attach["method"], "_reirin/session/attach");
        assert_eq!(attach["params"]["session_id"], "s");
        success(
            &mut writer,
            &attach,
            json!({"session_id":"s","snapshot":snapshot()}),
        );
        send(
            &mut writer,
            json!({"jsonrpc":"2.0","method":"_reirin/session/event","params":{"session_id":"s","seq":3,"type":"suggestion","text":"gap"}}),
        );
        let reattach = recv(&mut reader);
        assert_eq!(reattach["method"], "_reirin/session/attach");
        assert_eq!(reattach["params"]["session_id"], "s");
        assert!(reattach["params"].get("since_seq").is_none());
        let mut fresh_snapshot = snapshot();
        fresh_snapshot["seq"] = json!(3);
        success(
            &mut writer,
            &reattach,
            json!({"session_id":"s","snapshot":fresh_snapshot}),
        );
        send(
            &mut writer,
            json!({"jsonrpc":"2.0","method":"_reirin/session/event","params":{"session_id":"s","seq":4,"type":"suggestion","text":"fresh"}}),
        );
        send(
            &mut writer,
            json!({"jsonrpc":"2.0","method":"_reirin/session/event","params":{"session_id":"s","seq":4,"type":"suggestion","text":"duplicate"}}),
        );
        let finish = recv(&mut reader);
        assert_eq!(finish["method"], "test/finish");
        success(&mut writer, &finish, json!({}));
    });
    let (tx, rx) = mpsc::channel();
    let client = Client::connect(
        ClientOptions {
            endpoint: Some(Endpoint::Unix {
                primary: path.clone(),
                anchor: None,
            }),
            autostart: false,
            ..Default::default()
        },
        move |delivery| {
            let _ = tx.send(delivery);
        },
    )
    .unwrap();
    wait_event(&rx, |event| matches!(event, ClientEvent::Connected(_)));
    client.attach("s").unwrap();
    let mut events = Vec::new();
    loop {
        let mut resumed = false;
        let delivery = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(delivery.apply(|event| {
            resumed = matches!(
                &event,
                ClientEvent::Notification { method, params }
                    if method == "_reirin/session/event" && params["text"] == "fresh"
            );
            events.push(event);
        }));
        if resumed {
            break;
        }
    }
    // The response follows both seq-4 frames, so draining cannot miss a duplicate.
    call(&client, "test/finish", json!({}));
    events.extend(drain_events(&rx));
    let snapshots: Vec<_> = events
        .iter()
        .filter_map(|event| match event {
            ClientEvent::SessionSnapshot {
                session_id,
                snapshot,
            } => Some((session_id.as_str(), snapshot["seq"].as_u64().unwrap())),
            _ => None,
        })
        .collect();
    assert_eq!(snapshots, vec![("s", 1), ("s", 3)]);
    let notifications: Vec<_> = events
        .into_iter()
        .filter_map(|event| match event {
            ClientEvent::Notification { method, params } => Some((method, params)),
            _ => None,
        })
        .collect();
    assert_eq!(
        notifications,
        vec![(
            "_reirin/session/event".to_owned(),
            json!({"session_id":"s","seq":4,"type":"suggestion","text":"fresh"})
        )]
    );
    drop(client);
    server.join().unwrap();
    std::fs::remove_file(path).unwrap();
}

#[test]
fn remote_tunnel_initializes_local_then_remote_daemon() {
    let (path, listener) = socket("remote");
    let server = std::thread::spawn(move || {
        let (mut writer, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        initialize_handshake(&mut reader, &mut writer);
        let tunnel = recv(&mut reader);
        assert_eq!(tunnel["method"], "_reirin/remote/connect");
        assert_eq!(tunnel["params"]["machine_id"], "target");
        success(
            &mut writer,
            &tunnel,
            json!({"machine":{"machine_id":"target"}}),
        );
        initialize_handshake(&mut reader, &mut writer);
        let subscribe = recv(&mut reader);
        success(&mut writer, &subscribe, json!({"seq":0}));
        let request = recv(&mut reader);
        success(&mut writer, &request, json!({"remote":true}));
    });
    let (tx, rx) = mpsc::channel();
    let client = Client::connect(
        ClientOptions {
            endpoint: Some(Endpoint::Unix {
                primary: path.clone(),
                anchor: None,
            }),
            autostart: false,
            machine_id: Some("target".into()),
            ..Default::default()
        },
        move |delivery| {
            let _ = tx.send(delivery);
        },
    )
    .unwrap();
    wait_event(&rx, |event| matches!(event, ClientEvent::Connected(_)));
    assert_eq!(call(&client, "test/remote", json!({}))["remote"], true);
    drop(client);
    server.join().unwrap();
    std::fs::remove_file(path).unwrap();
}

#[test]
fn daemon_stopping_pauses_reconnect_until_explicit_reconnect() {
    let (path, listener) = socket("daemon-stopping");
    let (accepted_tx, accepted_rx) = mpsc::channel();
    let server = std::thread::spawn(move || {
        let (mut writer, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        handshake(&mut reader, &mut writer);
        let subscribe = recv(&mut reader);
        assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
        success(&mut writer, &subscribe, json!({"seq":0}));
        send(
            &mut writer,
            json!({
                "jsonrpc": "2.0",
                "method": "_reirin/daemon/event",
                "params": {"seq": 1, "type": "daemon_stopping", "reason": "stop"}
            }),
        );
        writer.shutdown(std::net::Shutdown::Both).unwrap();
        drop(reader);
        drop(writer);

        let (mut writer, _) = listener.accept().unwrap();
        accepted_tx.send(()).unwrap();
        let mut reader = BufReader::new(writer.try_clone().unwrap());
        handshake(&mut reader, &mut writer);
        let subscribe = recv(&mut reader);
        assert_eq!(subscribe["method"], "_reirin/daemon/subscribe");
        success(&mut writer, &subscribe, json!({"seq":0}));
        let ping = recv(&mut reader);
        assert_eq!(ping["method"], "test/after-reconnect");
        success(&mut writer, &ping, json!({"ok":true}));
    });
    let (tx, rx) = mpsc::channel();
    let client = Client::connect(
        ClientOptions {
            endpoint: Some(Endpoint::Unix {
                primary: path.clone(),
                anchor: None,
            }),
            autostart: false,
            ..Default::default()
        },
        move |delivery| {
            let _ = tx.send(delivery);
        },
    )
    .unwrap();
    wait_event(&rx, |event| matches!(event, ClientEvent::Connected(_)));
    wait_event(&rx, |event| matches!(event, ClientEvent::Stopped));
    assert!(
        matches!(
            accepted_rx.recv_timeout(Duration::from_millis(200)),
            Err(mpsc::RecvTimeoutError::Timeout)
        ),
        "client must not reconnect automatically after daemon_stopping"
    );
    assert!(
        drain_events(&rx).is_empty(),
        "paused client must not emit reconnect events"
    );
    assert!(matches!(
        client.call("test/while-stopped", json!({}), Duration::from_secs(1)),
        Err(reirin_client::Error::Disconnected)
    ));

    client.reconnect().unwrap();
    wait_event(&rx, |event| matches!(event, ClientEvent::Reconnecting));
    accepted_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    wait_event(&rx, |event| matches!(event, ClientEvent::Connected(_)));
    assert_eq!(call(&client, "test/after-reconnect", json!({}))["ok"], true);

    drop(client);
    server.join().unwrap();
    std::fs::remove_file(path).unwrap();
}
