import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  AcpBridge, DaemonClient, DaemonFixture, REIRIN, RpcError, array, bounded, draft, expectRpcError,
  number, object, string, submit, until,
} from "./daemon-helpers";
import {
  FAKE_PROVIDER_MODEL, fakeProviderFinalText, fakeProviderToolCall, fakeShellRun, heldFakeProviderFinalText,
  startDynamicFakeProvider, startFakeProvider, writeTestConfig,
} from "./tmux-helpers";

// Unix transport is exercised directly; Windows named pipes have a native owner.
// Missing product binaries are a setup error, not silently skipped coverage.
if (!existsSync(REIRIN)) throw new Error("Build this checkout with zig build before daemon E2E tests");
const TIMEOUT = 60_000;

async function completed(client: DaemonClient, session_id: string, turn_id: string | null, after = 0) {
  return client.event(session_id, event => event.type === "turn_finished" && event.turn_id === turn_id, after);
}

async function permission(client: DaemonClient, session_id: string, after = 0) {
  return object((await client.event(session_id, event => event.type === "interaction_opened" && object(event.interaction).kind === "permission", after)).interaction);
}

function onceChoice(interaction: Record<string, unknown>) {
  const choice = array(interaction.choices).map(object).find(choice => choice.scope === "once");
  if (!choice) throw new Error(`permission has no once choice: ${JSON.stringify(interaction)}`);
  return string(choice.id);
}

async function cliFailure(fixture: DaemonFixture, args: string[], env = fixture.env) {
  const process = Bun.spawn([REIRIN, "daemon", ...args, "--json"], { cwd: fixture.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
  const stdout = new Response(process.stdout).text();
  const stderr = new Response(process.stderr).text();
  let code: number;
  try { code = await bounded(process.exited, `daemon ${args.join(" ")}`); }
  catch (error) { process.kill("SIGKILL"); await process.exited; throw error; }
  expect(code, await stdout).not.toBe(0);
  expect(await stderr).toBe("");
  return object(JSON.parse(await stdout));
}

async function closeAndDrain(fixture: DaemonFixture, clients: DaemonClient[]) {
  for (const client of clients) client.close();
  await until("clients closed locally", () => clients.every(client => client.closed));
  await until("daemon observes disconnected clients", async () => (await fixture.cli(["status"])).connections === 1);
}

describe.skipIf(process.platform === "win32")("local daemon protocol", () => {
  test("connection configure is first and once, owns environment/model and routes private logs", async () => {
    const provider = startFakeProvider([
      fakeShellRun("configured-env", "printf '%s' \"$DAEMON_CAPTURED\""),
      fakeProviderFinalText("CONFIGURED_TURN_DONE"),
    ], { models: [{ id: FAKE_PROVIDER_MODEL, supports_tool_use: true }, { id: "configured-model", supports_tool_use: true }] });
    const fixture = new DaemonFixture(provider);
    const log_file = join(fixture.home, "configured.jsonl");
    try {
      await fixture.start();
      const client = await DaemonClient.open(fixture.home, fixture.env);
      fixture.clients.push(client);
      const configuration = { environment: { ...fixture.env, DAEMON_CAPTURED: "CONFIGURED_ENV_PROOF" }, model: "fake/configured-model", log_file };
      expect(await client.request("_reirin/connection/configure", configuration)).toEqual({});
      await expectRpcError(client.request("_reirin/connection/configure", configuration), "invalid_params", -32602);
      await client.initialize();
      await expectRpcError(client.request("_reirin/connection/configure", configuration), "invalid_params", -32602);
      const created = await client.request("_reirin/session/create", { workspace_root: fixture.workspace, permission_mode: "full-access" });
      const session_id = string(object(created.session).session_id);
      const config = object(object((await client.request("_reirin/session/attach", { session_id })).snapshot).config);
      expect(config).toMatchObject({ provider: "fake", model: "configured-model" });
      const root = await submit(client, session_id, "Read the captured environment with printf.");
      expect((await completed(client, session_id, root.turn_id)).outcome).toBe("completed");
      expect(JSON.stringify((await client.snapshot(session_id)).blocks)).toContain("CONFIGURED_ENV_PROOF");
      expect(object(JSON.parse(provider.requests[0].body)).model).toBe("configured-model");
      await until("session-scoped telemetry log", () => existsSync(log_file) && readFileSync(log_file, "utf8").includes(session_id));
      const entries = readFileSync(log_file, "utf8").trim().split("\n").map(line => object(JSON.parse(line)));
      expect(entries.length).toBeGreaterThan(0);
      expect(entries.every(entry => entry.type === "log" || entry.type === "span")).toBe(true);
      const late = await fixture.connect();
      await expectRpcError(late.request("_reirin/connection/configure", configuration), "invalid_params", -32602);
      const relative = await DaemonClient.open(fixture.home, fixture.env);
      fixture.clients.push(relative);
      await expectRpcError(relative.request("_reirin/connection/configure", { environment: {}, log_file: "relative.jsonl" }), "invalid_params", -32602);
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("piped ACP initialize flushes its response before EOF exits", async () => {
    const provider = startFakeProvider([]);
    const fixture = new DaemonFixture(provider);
    let bridge: AcpBridge | undefined;
    try {
      await fixture.start();
      bridge = new AcpBridge(fixture);
      bridge.send(1, "initialize", { protocolVersion: 1, clientCapabilities: {} });
      bridge.process.stdin.end();
      await bridge.exit();
      expect(await bridge.response(1)).toHaveProperty("protocolVersion");
      expect(bridge.messages.filter(message => message.id === 1)).toHaveLength(1);
    } finally { await bridge?.dispose(); await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  for (const pending of ["stream", "permission"] as const) {
    test(`ACP EOF cancels its pending ${pending}, flushes cancelled prompt and exits cleanly`, async () => {
      const held = heldFakeProviderFinalText();
      const provider = startFakeProvider([pending === "stream" ? held.response : fakeProviderToolCall("eof-permission", "write_file", { path: "protected.txt", content: "MUST_NOT_WRITE" })]);
      const fixture = new DaemonFixture(provider, pending === "permission" ? { permission_mode: "ask" } : {});
      writeFileSync(join(fixture.workspace, "protected.txt"), "ORIGINAL\n");
      let bridge: AcpBridge | undefined;
      try {
        await fixture.start();
        bridge = new AcpBridge(fixture);
        bridge.send(1, "initialize", { protocolVersion: 1, clientCapabilities: {} });
        await bridge.response(1);
        bridge.send(2, "session/new", { cwd: fixture.workspace, mcpServers: [] });
        const session_id = string((await bridge.response(2)).sessionId);
        bridge.send(3, "session/prompt", { sessionId: session_id, prompt: [{ type: "text", text: "EOF cancellation request" }] });
        await until("ACP provider request", () => provider.requestCount() === 1);
        if (pending === "permission") await until("ACP outbound permission request", () => bridge!.messages.some(message => message.method === "session/request_permission"));
        bridge.process.stdin.end();
        await bridge.exit();
        expect(await bridge.response(3)).toMatchObject({ stopReason: "cancelled" });
        expect(bridge.messages.filter(message => message.id === 3 && !message.method)).toHaveLength(1);
        const observer = await fixture.connect();
        await until("ACP work quiescence", async () => {
          const status = await observer.request("_reirin/daemon/status");
          return status.turns_running === 0 && status.interactions_pending === 0;
        });
        expect(readFileSync(join(fixture.workspace, "protected.txt"), "utf8")).toBe("ORIGINAL\n");
      } finally { held.dispose(); await bridge?.dispose(); await fixture.dispose(); provider.stop(); }
    }, TIMEOUT);
  }

  test("concurrent foreground launchers converge on one pid and CLI status/stop share its lifecycle", async () => {
    const provider = startFakeProvider([]);
    const fixture = new DaemonFixture(provider);
    try {
      expect(await fixture.cli(["status"])).toMatchObject({ running: false });
      expect(existsSync(join(fixture.runtimeDir, "daemon.sock"))).toBe(false);
      const children = Array.from({ length: 8 }, () => fixture.spawn());
      await until("one lock holder and seven settled contenders", () =>
        existsSync(join(fixture.runtimeDir, "daemon.sock")) && children.filter(child => child.process.exitCode === null).length === 1);
      const holder = children.find(child => child.process.exitCode === null)!;
      const clients = await Promise.all(Array.from({ length: 8 }, () => fixture.connect()));
      const statuses = await Promise.all(clients.map(client => client.request("_reirin/daemon/status")));
      expect(new Set(statuses.map(status => status.pid))).toEqual(new Set([holder.process.pid]));
      const metadata = object(JSON.parse(readFileSync(join(fixture.runtimeDir, "daemon.json"), "utf8")));
      expect(metadata.pid).toBe(holder.process.pid);
      expect(await fixture.cli(["status"])).toMatchObject({ running: true, pid: holder.process.pid });
      expect(await cliFailure(fixture, ["stop"])).toMatchObject({ kind: "daemon", code: "daemon_busy" });
      await closeAndDrain(fixture, clients);
      expect(await fixture.cli(["stop"])).toMatchObject({ stopped: true });
      for (const child of children) await fixture.cleanExit(child);
      expect(await fixture.cli(["status"])).toMatchObject({ running: false });
      expect(existsSync(join(fixture.runtimeDir, "daemon.sock"))).toBe(false);
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("initialize negotiates protocol and per-connection en/zh/ja errors keep a stable code", async () => {
    const provider = startFakeProvider([]);
    const fixture = new DaemonFixture(provider);
    try {
      await fixture.start();
      const expected = {
        en: "The requested session was not found.",
        zh: "未找到请求的会话。",
        ja: "指定されたセッションが見つかりません。",
      };
      const connections = new Set<number>();
      const localeClients: DaemonClient[] = [];
      for (const [locale, message] of Object.entries(expected)) {
        const client = await DaemonClient.open(fixture.home, fixture.env);
        fixture.clients.push(client);
        localeClients.push(client);
        const initialized = object(object((await client.initialize(locale))._meta).reirin);
        expect(initialized).toMatchObject({ reirin_protocol: 1, locale, daemon_pid: fixture.children[0].process.pid });
        connections.add(number(initialized.connection_id));
        const error = await expectRpcError(client.request("_reirin/session/attach", { session_id: "nonexistent-session" }), "session_not_found");
        expect(error.error.message).toBe(message);
      }
      expect(connections.size).toBe(3);
      const mismatchedBusy = await DaemonClient.open(fixture.home, fixture.env);
      fixture.clients.push(mismatchedBusy);
      const busyError = await expectRpcError(mismatchedBusy.initialize("en", 999), "daemon_version_mismatch");
      expect(object(busyError.error.data)).toMatchObject({ daemon_protocol: 1, idle: false });
      await expectRpcError(mismatchedBusy.request("_reirin/daemon/stop"), "daemon_busy");
      await closeAndDrain(fixture, [...localeClients, mismatchedBusy]);
      const mismatched = await DaemonClient.open(fixture.home, fixture.env);
      fixture.clients.push(mismatched);
      const error = await expectRpcError(mismatched.initialize("en", 999), "daemon_version_mismatch");
      expect(object(error.error.data)).toMatchObject({ daemon_protocol: 1, idle: true });
      await expectRpcError(mismatched.request("_reirin/session/list"), "invalid_params");
      // A mismatched authenticated client may retire an idle old daemon.
      expect(await mismatched.request("_reirin/daemon/stop")).toEqual({});
      await fixture.cleanExit(fixture.children[0]);
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("snapshot attach covers earlier drafts and shares only the subsequent live suffix", async () => {
    const provider = startFakeProvider([]);
    const fixture = new DaemonFixture(provider);
    try {
      await fixture.start();
      const first = await fixture.connect();
      const second = await fixture.connect();
      const session_id = await fixture.create(first);
      const initial = await first.snapshot(session_id);
      const earlier = await draft(first, session_id, initial.draft.revision, "SNAPSHOT_PREFIX");
      const prefix = await first.event(session_id, event => event.type === "draft" && object(event.draft).revision === earlier.revision);
      const attached = await second.snapshot(session_id);
      expect(attached.seq).toBeGreaterThanOrEqual(prefix.seq);
      expect(attached.draft).toMatchObject({ text: "SNAPSHOT_PREFIX", revision: earlier.revision });
      expect(second.events(session_id).some(event => event.seq === prefix.seq)).toBe(false);
      const updated = await draft(first, session_id, attached.draft.revision, "LIVE_SUFFIX");
      const suffix = await second.event(session_id, event => event.type === "draft" && object(event.draft).revision === updated.revision, attached.seq);
      await first.event(session_id, event => event.seq === suffix.seq, attached.seq);
      const left = first.events(session_id).filter(event => event.seq > attached.seq && event.seq <= suffix.seq);
      expect(left.map(event => event.seq)).toEqual(Array.from({ length: suffix.seq - attached.seq }, (_, i) => attached.seq + i + 1));
      expect(second.events(session_id).filter(event => event.seq > attached.seq && event.seq <= suffix.seq)).toEqual(left);
      expect(first.events(session_id)).toContainEqual(prefix);
      expect(provider.requestCount()).toBe(0);
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("sessions share live blocks and drafts, reject stale revisions, replay exactly and snapshot gaps", async () => {
    const provider = startFakeProvider([fakeProviderFinalText("DAEMON_SHARED_ANSWER")], { serveModelCatalog: true });
    const fixture = new DaemonFixture(provider);
    try {
      await fixture.start();
      const first = await fixture.connect();
      const second = await fixture.connect();
      const session_id = await fixture.create(first);
      const initial = await first.snapshot(session_id);
      // Session maintenance may publish (for example its first crew state)
      // between the two attaches; the earlier client receives that live.
      const shared = (await second.snapshot(session_id)).seq;
      expect(shared).toBeGreaterThanOrEqual(initial.seq);
      if (shared > initial.seq) await first.event(session_id, event => event.seq === shared);
      const updated = await draft(first, session_id, initial.draft.revision, "DAEMON_SHARED_PROMPT");
      const draftEvent = await second.event(session_id, event => event.type === "draft" && object(event.draft).revision === updated.revision);
      expect(object(draftEvent.draft).text).toBe("DAEMON_SHARED_PROMPT");
      const conflict = await expectRpcError(draft(second, session_id, initial.draft.revision, "MUST_NOT_WIN"), "draft_conflict");
      expect(object(object(conflict.error.data).draft)).toMatchObject({ text: "DAEMON_SHARED_PROMPT", revision: updated.revision });
      expect((await second.snapshot(session_id)).draft.text).toBe("DAEMON_SHARED_PROMPT");
      const submitted = await first.request("_reirin/turn/submit", { session_id, draft_revision: updated.revision, mode: "prompt" });
      const turn_id = string(submitted.turn_id);
      const finished = await completed(first, session_id, turn_id);
      expect(finished.outcome).toBe("completed");
      await completed(second, session_id, turn_id);
      // Root finalization publishes background state after turn_finished.
      // Observe that semantic boundary rather than racing two socket readers.
      await first.event(session_id, event => event.type === "background", finished.seq);
      await second.event(session_id, event => event.type === "background", finished.seq);
      const left = await first.snapshot(session_id);
      const right = await second.snapshot(session_id);
      expect(right.blocks).toEqual(left.blocks);
      expect(left.blocks).toEqual(expect.arrayContaining([
        expect.objectContaining({ kind: "user", text: "DAEMON_SHARED_PROMPT" }),
        expect.objectContaining({ kind: "assistant", text: "DAEMON_SHARED_ANSWER", streaming: false }),
      ]));
      expect(left.draft.text).toBe("");
      await second.event(session_id, event => event.seq === left.seq);
      // Snapshots cover the prefix; only the post-attach suffix is shared live.
      expect(second.events(session_id).filter(event => event.seq > shared && event.seq <= left.seq)).toEqual(first.events(session_id).filter(event => event.seq > shared && event.seq <= left.seq));
      expect(new Set(left.blocks.map(block => block.block_id)).size).toBe(left.blocks.length);
      expect(provider.requestCount()).toBe(1);

      // Replay a quiescent suffix so finalized streaming-delta coalescing cannot
      // invalidate the cursor while the reconnect is in flight.
      await second.request("_reirin/session/detach", { session_id });
      const since_seq = (await first.snapshot(session_id)).seq;
      const a = await draft(first, session_id, left.draft.revision, "REPLAY_ONE");
      await draft(first, session_id, a.revision, "REPLAY_TWO");
      const tail = await first.snapshot(session_id);
      await first.event(session_id, event => event.seq === tail.seq);
      const live = first.events(session_id).filter(event => event.seq > since_seq && event.seq <= tail.seq);
      const replay = await fixture.connect();
      const replayed = await replay.request("_reirin/session/attach", { session_id, since_seq });
      expect(replayed.session_id).toBe(session_id);
      expect(replayed.replay_from).toBe(since_seq + 1);
      expect(replayed).not.toHaveProperty("snapshot");
      expect(replayed).not.toHaveProperty("snapshot_blob");
      await replay.event(session_id, event => event.seq === tail.seq);
      expect(replay.events(session_id).filter(event => event.seq <= tail.seq)).toEqual(live);
      for (let i = 0; i < live.length; i++) expect(live[i].seq).toBe(since_seq + i + 1);
      expect(second.events(session_id).some(event => event.seq > since_seq)).toBe(false);
      // A future cursor is an observable sequence gap, never an empty replay.
      // Use a wide offset so concurrent async session updates cannot advance
      // seq past the test cursor before attach runs.
      const gap = await replay.request("_reirin/session/attach", { session_id, since_seq: tail.seq + 10_000 });
      expect(gap.replay_from).toBeUndefined();
      const gapSnapshot = object(gap.snapshot);
      expect(gapSnapshot.seq).toBeGreaterThanOrEqual(tail.seq);
      expect(gapSnapshot).toMatchObject({ draft: { text: "REPLAY_TWO", revision: tail.draft.revision } });
      // Finalizing assistant deltas preserves unrelated earlier events so old
      // cursors still within the ring replay without forcing a fresh snapshot.
      const old = await replay.request("_reirin/session/attach", { session_id, since_seq: initial.seq });
      expect(old.replay_from).toBe(initial.seq + 1);
      expect(old.snapshot).toBeUndefined();

      await first.request("_reirin/session/rename", { session_id, title: "Daemon synced title" });
      const listed = await second.request("_reirin/session/list", { workspace_root: fixture.workspace });
      expect(array(listed.sessions)).toEqual(expect.arrayContaining([expect.objectContaining({ session_id, title: "Daemon synced title" })]));
      for (const client of [first, second, replay]) await client.request("_reirin/session/detach", { session_id });
      await first.request("_reirin/session/remove", { session_id });
      expect(array((await second.request("_reirin/session/list")).sessions).some(value => object(value).session_id === session_id)).toBe(false);
      await expectRpcError(second.request("_reirin/session/attach", { session_id }), "session_not_found");
      expect(provider.unexpectedRequests).toEqual([]);
      expect(new Set(provider.modelCatalogRequests.map(request => request.path))).toEqual(new Set(["/v1/models"]));
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("prompt, steer and queued follow_up reach the owned root in order", async () => {
    const held = heldFakeProviderFinalText();
    const provider = startFakeProvider([held.response, fakeProviderFinalText("STEERED_ROOT_ANSWER"), fakeProviderFinalText("FOLLOW_UP_ANSWER")]);
    const fixture = new DaemonFixture(provider);
    try {
      await fixture.start();
      const client = await fixture.connect();
      const session_id = await fixture.create(client);
      const root = await submit(client, session_id, "MODE_PROMPT");
      await until("first root provider request", () => provider.requestCount() === 1);
      const steered = await submit(client, session_id, "MODE_STEER", "steer");
      const queued = await submit(client, session_id, "MODE_FOLLOW_UP", "follow_up");
      expect(steered.turn_id).toBe(root.turn_id);
      expect(queued.turn_id).toBeNull();
      expect(provider.requestCount()).toBe(1);
      held.release("INITIAL_ROOT_ANSWER");
      expect((await completed(client, session_id, root.turn_id)).outcome).toBe("completed");
      await until("queued follow-up provider request", () => provider.requestCount() === 3);
      await until("queued follow-up answer", async () => (await client.snapshot(session_id)).blocks.some(block => block.text === "FOLLOW_UP_ANSWER"));
      expect(client.events(session_id).filter(event => event.type === "turn_finished").map(event => event.turn_id)).toEqual([root.turn_id]);
      expect(provider.requestCount()).toBe(3);
      expect(provider.requests[1].body).toContain("MODE_STEER");
      expect(provider.requests[2].body).toContain("MODE_FOLLOW_UP");
      const snapshot = await client.snapshot(session_id);
      const users = snapshot.blocks.filter(block => block.kind === "user");
      expect(users.map(block => block.text)).toEqual(["MODE_PROMPT", "MODE_STEER", "MODE_FOLLOW_UP"]);
      expect(users.every(block => block.turn_id === root.turn_id)).toBe(true);
      expect(snapshot.blocks.some(block => block.text === "FOLLOW_UP_ANSWER")).toBe(true);
      expect(snapshot.draft.text).toBe("");
    } finally { held.dispose(); await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("background cancellation cancels the selected root immediately without cancelling a new foreground", async () => {
    const background = heldFakeProviderFinalText();
    const foreground = heldFakeProviderFinalText();
    const provider = startFakeProvider([background.response, foreground.response]);
    const fixture = new DaemonFixture(provider);
    try {
      await fixture.start();
      const client = await fixture.connect();
      const session_id = await fixture.create(client);
      const root = await submit(client, session_id, "BACKGROUND_REQUEST");
      await until("background provider request", () => provider.requestCount() === 1);
      expect(await client.request("_reirin/turn/background", { session_id })).toEqual({ turn_id: root.turn_id });
      await client.event(session_id, event => event.type === "background" && array(event.background).some(value => object(value).turn_id === root.turn_id && object(value).state === "running"));
      const next = await submit(client, session_id, "NEW_FOREGROUND_REQUEST");
      await until("foreground provider request", () => provider.requestCount() === 2);
      // Clients confirm locally; the request itself cancels without a host interaction.
      expect(await client.request("_reirin/turn/cancel_background", { session_id, turn_id: root.turn_id })).toEqual({});
      expect(client.events(session_id).some(event => event.type === "interaction_opened")).toBe(false);
      background.release("CANCELLED_BACKGROUND_MUST_NOT_APPEAR");
      expect((await completed(client, session_id, root.turn_id)).outcome).toBe("cancelled");
      expect(client.events(session_id).some(event => event.type === "turn_finished" && event.turn_id === next.turn_id)).toBe(false);
      foreground.release("FOREGROUND_SURVIVED");
      expect((await completed(client, session_id, next.turn_id)).outcome).toBe("completed");
      const snapshot = await client.snapshot(session_id);
      expect(snapshot.blocks.some(block => block.text === "FOREGROUND_SURVIVED")).toBe(true);
      expect(JSON.stringify(snapshot.blocks)).not.toContain("CANCELLED_BACKGROUND_MUST_NOT_APPEAR");
    } finally { background.dispose(); foreground.dispose(); await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("permission broadcasts to both clients and exactly the first concurrent answer wins", async () => {
    const provider = startFakeProvider([
      fakeProviderToolCall("permission-write", "write_file", { path: "protected.txt", content: "APPROVED_ONCE\n" }),
      fakeProviderFinalText("PERMISSION_TURN_DONE"),
    ]);
    const fixture = new DaemonFixture(provider);
    writeFileSync(join(fixture.workspace, "protected.txt"), "ORIGINAL\n");
    try {
      await fixture.start();
      const first = await fixture.connect();
      const second = await fixture.connect();
      const session_id = await fixture.create(first);
      await second.snapshot(session_id);
      const root = await submit(first, session_id, "Modify protected.txt after permission approval.");
      const [left, right] = await Promise.all([permission(first, session_id), permission(second, session_id)]);
      expect(right).toEqual(left);
      const interaction_id = string(left.interaction_id);
      expect(readFileSync(join(fixture.workspace, "protected.txt"), "utf8")).toBe("ORIGINAL\n");
      expect(await first.request("_reirin/daemon/status")).toMatchObject({ interactions_pending: 1, turns_running: 1 });
      const value = { choice_id: onceChoice(left) };
      const answers = await Promise.allSettled([first, second].map(client => client.request("_reirin/interaction/respond", { session_id, interaction_id, value })));
      expect(answers.filter(answer => answer.status === "fulfilled")).toHaveLength(1);
      const loser = answers.find(answer => answer.status === "rejected");
      if (!loser || loser.status !== "rejected") throw new Error("missing losing permission response");
      expect(loser.reason).toBeInstanceOf(RpcError);
      expect(loser.reason.code).toBe("interaction_closed");
      for (const client of [first, second]) {
        const resolved = await client.event(session_id, event => event.type === "interaction_resolved" && event.interaction_id === interaction_id);
        expect(resolved.resolution).toBe("answered");
        expect(typeof resolved.by_connection_id).toBe("number");
        expect((await completed(client, session_id, root.turn_id)).outcome).toBe("completed");
      }
      expect(readFileSync(join(fixture.workspace, "protected.txt"), "utf8")).toBe("APPROVED_ONCE\n");
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("pending permission survives every client disconnect and is answered after reconnect", async () => {
    const provider = startFakeProvider([
      fakeProviderToolCall("reconnect-write", "write_file", { path: "protected.txt", content: "RECONNECTED_APPROVAL\n" }),
      fakeProviderFinalText("RECONNECTED_TURN_DONE"),
    ]);
    const fixture = new DaemonFixture(provider);
    writeFileSync(join(fixture.workspace, "protected.txt"), "ORIGINAL\n");
    try {
      await fixture.start();
      const client = await fixture.connect();
      const session_id = await fixture.create(client);
      const root = await submit(client, session_id, "Modify protected.txt after reconnect approval.");
      const pending = await permission(client, session_id);
      client.close();
      await until("old client disconnect", () => client.closed);
      const reconnected = await fixture.connect();
      // A local close is not evidence the server has processed its EOF. The
      // new connection observes zero attached clients before attaching itself.
      await until("server-side last-client detach", async () => {
        const sessions = array((await reconnected.request("_reirin/session/list")).sessions).map(object);
        return sessions.find(session => session.session_id === session_id)?.attached_clients === 0;
      });
      const snapshot = await reconnected.snapshot(session_id);
      expect(snapshot.interactions).toEqual([pending]);
      expect(await reconnected.request("_reirin/daemon/status")).toMatchObject({ interactions_pending: 1, turns_running: 1 });
      await reconnected.request("_reirin/interaction/respond", { session_id, interaction_id: pending.interaction_id, value: { choice_id: onceChoice(pending) } });
      expect((await completed(reconnected, session_id, root.turn_id)).outcome).toBe("completed");
      expect(readFileSync(join(fixture.workspace, "protected.txt"), "utf8")).toBe("RECONNECTED_APPROVAL\n");
      expect((await reconnected.snapshot(session_id)).interactions).toEqual([]);
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("oversized raw lines close only their connection and independent HOMEs have separate daemons", async () => {
    const provider = startDynamicFakeProvider(() => fakeProviderFinalText("ISOLATED_TURN_DONE"));
    const first = new DaemonFixture(provider);
    const second = new DaemonFixture(provider);
    try {
      const [a, b] = await Promise.all([first.start(), second.start()]);
      const left = await first.connect();
      const right = await second.connect();
      expect(a.process.pid).not.toBe(b.process.pid);
      const session_id = await first.create(left);
      expect(array((await right.request("_reirin/session/list")).sessions)).toEqual([]);
      await expectRpcError(right.request("_reirin/session/attach", { session_id }), "session_not_found");
      const oversized = await first.connect();
      oversized.writeRaw("x".repeat(16 * 1024 * 1024 + 1));
      await until("oversized framing rejection", () => oversized.closed);
      const error = oversized.notifications.find(notification => notification.method === "framing_error");
      expect(error?.params.code).toBe(-32000);
      expect(object(error?.params.data).code).toBe("blob_too_large");
      expect(await left.request("_reirin/daemon/status")).toMatchObject({ pid: a.process.pid });
      await closeAndDrain(first, [left]);
      await first.cli(["stop"]);
      await first.cleanExit(a);
      expect(await right.request("_reirin/daemon/status")).toMatchObject({ pid: b.process.pid });
      const own_session = await second.create(right);
      const root = await submit(right, own_session, "Peer daemon is still independent.");
      expect((await completed(right, own_session, root.turn_id)).outcome).toBe("completed");
    } finally { await first.dispose(); await second.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("idle retirement starts only after the final live connection is gone", async () => {
    const provider = startFakeProvider([]);
    const fixture = new DaemonFixture(provider);
    try {
      writeTestConfig(fixture.home, { daemon_idle_ms: 200 });
      const daemon = await fixture.start();
      const client = await fixture.connect();
      // A real request after more than the idle deadline proves connections
      // retain the daemon. Poll status until the elapsed observation threshold.
      const since = Date.now();
      await until("connected keepalive past idle interval", async () => {
        expect(await client.request("_reirin/daemon/status")).toMatchObject({ pid: daemon.process.pid });
        return Date.now() - since >= 400;
      });
      client.close();
      await fixture.cleanExit(daemon);
      expect(await fixture.cli(["status"])).toMatchObject({ running: false });
      expect(existsSync(join(fixture.runtimeDir, "daemon.sock"))).toBe(false);
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test.skipIf(process.platform !== "linux")("autostart writes and removes its user unit without touching the real service manager", async () => {
    const provider = startFakeProvider([]);
    const fixture = new DaemonFixture(provider);
    const bin = join(fixture.home, "bin");
    const calls = join(fixture.home, "systemctl.calls");
    const unit = join(fixture.home, ".config/systemd/user/reirin-daemon.service");
    mkdirSync(bin);
    // Only the child daemon can see this recorder; it never delegates to the
    // host systemctl or starts/enables a real systemd unit.
    writeFileSync(join(bin, "systemctl"), `#!/bin/sh\nprintf '%s\\n' "$*" >> "$HOME/systemctl.calls"\ncase "$2" in\n  is-enabled) printf 'enabled\\n';;\nesac\n`, { mode: 0o700 });
    fixture.env.PATH = bin;
    try {
      await fixture.start();
      expect(await fixture.cli(["autostart", "status"])).toMatchObject({ enabled: false, unit_path: unit });
      expect(await fixture.cli(["autostart", "on"])).toMatchObject({ enabled: true, unit_path: unit });
      expect(readFileSync(unit, "utf8")).toContain(`ExecStart="${REIRIN}" daemon run`);
      expect(readFileSync(unit, "utf8")).toContain("WantedBy=default.target");
      expect(object(JSON.parse(readFileSync(join(fixture.home, ".reirin/settings.json"), "utf8"))).daemon_autostart).toBe(true);
      expect(await fixture.cli(["autostart", "status"])).toMatchObject({ enabled: true, unit_path: unit });
      expect(await fixture.cli(["autostart", "off"])).toMatchObject({ enabled: false, unit_path: unit });
      expect(existsSync(unit)).toBe(false);
      expect(object(JSON.parse(readFileSync(join(fixture.home, ".reirin/settings.json"), "utf8"))).daemon_autostart).toBe(false);
      expect(readFileSync(calls, "utf8").trim().split("\n")).toEqual([
        "--user show-environment", "--user daemon-reload", "--user enable reirin-daemon.service", "--user is-enabled reirin-daemon.service",
        "--user disable reirin-daemon.service", "--user daemon-reload",
      ]);
      expect(await fixture.cli(["autostart", "status"])).toMatchObject({ enabled: false });
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test.skipIf(process.platform !== "linux")("missing systemctl yields a localized typed error and does not save enabled", async () => {
    const provider = startFakeProvider([]);
    const fixture = new DaemonFixture(provider);
    const empty = join(fixture.home, "empty-path");
    mkdirSync(empty);
    fixture.env.PATH = empty;
    try {
      const daemon = await fixture.start();
      const messages = new Set<unknown>();
      for (const locale of ["en", "zh", "ja"]) {
        const client = await fixture.connect(locale);
        const error = await expectRpcError(client.request("_reirin/daemon/autostart", { enabled: true }), "not_supported");
        expect(string(error.error.message).length).toBeGreaterThan(0);
        messages.add(error.error.message);
      }
      expect(messages.size).toBe(3);
      expect(object(JSON.parse(readFileSync(join(fixture.home, ".reirin/settings.json"), "utf8"))).daemon_autostart).not.toBe(true);
      expect(daemon.process.exitCode).toBeNull();
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("daemon stop refuses with daemon_busy while a client is connected and stop --force broadcasts daemon_stopping", async () => {
    const provider = startFakeProvider([]);
    const fixture = new DaemonFixture(provider);
    try {
      const daemon = await fixture.start();
      const client = await fixture.connect();
      await client.request("_reirin/daemon/subscribe");
      expect(await cliFailure(fixture, ["stop"])).toMatchObject({ kind: "daemon", code: "daemon_busy" });
      expect(daemon.process.exitCode).toBeNull();
      expect(await client.request("_reirin/daemon/status")).toMatchObject({ pid: daemon.process.pid });
      expect(await fixture.cli(["stop", "--force"])).toMatchObject({ stopped: true });
      await until("client receives daemon_stopping", () =>
        client.notifications.some(n => n.method === "_reirin/daemon/event" && n.params.type === "daemon_stopping"));
      const stopping = client.notifications.filter(n => n.method === "_reirin/daemon/event" && n.params.type === "daemon_stopping");
      expect(stopping).toHaveLength(1);
      expect(stopping[0].params).toMatchObject({ type: "daemon_stopping", reason: "stop" });
      expect(typeof stopping[0].params.seq).toBe("number");
      await until("client socket closed after daemon stop", () => client.closed);
      await fixture.cleanExit(daemon);
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);

  test("two clients connecting and creating sessions concurrently do not block each other", async () => {
    const provider = startFakeProvider([]);
    const fixture = new DaemonFixture(provider);
    try {
      const daemon = await fixture.start();
      const rawClients = await Promise.all(Array.from({ length: 4 }, () => DaemonClient.open(fixture.home, fixture.env)));
      fixture.clients.push(...rawClients);
      const initialized = await Promise.all(rawClients.map(client => client.initialize()));
      const connectionIds = initialized.map(reply => number(object(object(reply._meta).reirin).connection_id));
      expect(new Set(connectionIds).size).toBe(rawClients.length);
      const [sessions, statuses] = await Promise.all([
        Promise.all(rawClients.map(client => fixture.create(client))),
        Promise.all(rawClients.map(client => client.request("_reirin/daemon/status"))),
      ]);
      expect(new Set(sessions).size).toBe(rawClients.length);
      for (const status of statuses) {
        expect(status.pid).toBe(daemon.process.pid);
        expect(number(status.connections)).toBe(rawClients.length);
      }
    } finally { await fixture.dispose(); provider.stop(); }
  }, TIMEOUT);
});
