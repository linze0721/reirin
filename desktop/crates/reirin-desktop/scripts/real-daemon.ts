#!/usr/bin/env bun
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createConnection, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fakeProviderFinalText, fakeShellRun, startFakeProvider, writeTestConfig, type FakeProvider } from "../../../../tests/e2e/tmux-helpers";
import { daemonRuntimeDir } from "../../../../tests/e2e/daemon-helpers";
import { DEFAULT_OUT, REPO_ROOT, SIZE, composerEmpty, desktopBinary, expectPng, expectTree, isolatedEnv, readTree, transcriptHas, writeJson } from "./desktop-snapshots";

const PROMPT = "Run the approved command.";
const SHARED_PROMPT = `${PROMPT} Shared with the second client.`;
const FINAL = "command approval complete";
type Wire = Record<string, any>;
type Child = Bun.Subprocess<"ignore", "pipe", "pipe">;

async function deadline<T>(promise: Promise<T>, ms: number, label: string): Promise<T> {
  const timeout = Promise.withResolvers<never>();
  const timer = setTimeout(() => timeout.reject(new Error(`${label}: timed out after ${ms} ms`)), ms);
  try {
    return await Promise.race([promise, timeout.promise]);
  } finally {
    clearTimeout(timer);
  }
}

// A genuine second desktop-protocol client, not a provider or SessionStore mock.
class SocketPeer {
  readonly socket: Socket;
  readonly notifications: Wire[] = [];
  readonly wire: Wire[] = [];
  failure?: Error;
  private nextId = 1;
  private pending = new Map<number, { resolve: (value: Wire) => void; reject: (error: Error) => void }>();

  constructor(path: string) {
    this.socket = createConnection({ path });
    this.socket.setEncoding("utf8");
    let buffer = "";
    this.socket.on("data", (chunk: string) => {
      buffer += chunk;
      if (Buffer.byteLength(buffer) > 16 * 1024 * 1024 && !buffer.includes("\n")) {
        this.fail(new Error("Second client received an oversized JSON-RPC line"));
        this.socket.destroy();
        return;
      }
      let end: number;
      while ((end = buffer.indexOf("\n")) >= 0) {
        const line = buffer.slice(0, end);
        buffer = buffer.slice(end + 1);
        if (!line) continue;
        try {
          const message = JSON.parse(line) as Wire;
          this.wire.push({ direction: "received", message });
          if (message.method && message.id === undefined) this.notifications.push(message);
          else if (message.method) {
            this.socket.write(`${JSON.stringify({ jsonrpc: "2.0", id: message.id, error: { code: -32601, message: "Use _reirin interactions" } })}\n`);
          } else {
            const waiting = this.pending.get(message.id);
            if (!waiting) throw new Error(`Uncorrelated JSON-RPC response ${message.id}`);
            this.pending.delete(message.id);
            if (message.error) waiting.reject(new Error(`JSON-RPC ${JSON.stringify(message.error)}`));
            else waiting.resolve(message.result);
          }
        } catch (error) {
          this.fail(error instanceof Error ? error : new Error(String(error)));
          this.socket.destroy();
          return;
        }
      }
    });
    this.socket.on("error", (error) => this.fail(error));
    this.socket.on("close", () => this.fail(new Error("Second client daemon socket closed")));
  }

  private fail(error: Error): void {
    this.failure ??= error;
    for (const pending of this.pending.values()) pending.reject(error);
    this.pending.clear();
  }

  async connected(): Promise<void> {
    const ready = Promise.withResolvers<void>();
    this.socket.once("connect", ready.resolve);
    this.socket.once("error", ready.reject);
    try {
      await deadline(ready.promise, 1000, "Second client connect");
    } catch (error) {
      this.close();
      throw error;
    } finally {
      this.socket.removeListener("connect", ready.resolve);
      this.socket.removeListener("error", ready.reject);
    }
  }

  async request(method: string, params: Wire = {}): Promise<Wire> {
    if (this.failure) throw this.failure;
    const id = this.nextId++;
    const message = { jsonrpc: "2.0", id, method, params };
    const response = Promise.withResolvers<Wire>();
    this.pending.set(id, response);
    this.wire.push({ direction: "sent", message });
    this.socket.write(`${JSON.stringify(message)}\n`);
    try {
      return await deadline(response.promise, 10_000, method);
    } finally {
      this.pending.delete(id);
    }
  }

  events(session: string): Wire[] {
    return this.notifications.filter((message) => message.method === "_reirin/session/event" && message.params.session_id === session).map((message) => message.params);
  }

  close(): void { this.socket.destroy(); }
}

async function waitFor<T>(label: string, read: () => T | undefined | false | Promise<T | undefined | false>, check: () => void, ms = 10_000): Promise<T> {
  const until = Date.now() + ms;
  while (Date.now() < until) {
    check();
    const value = await read();
    if (value) return value;
    await Bun.sleep(50);
  }
  throw new Error(`${label}: not observed within ${ms} ms`);
}

function options(args: string[]): { out: string; keep: boolean } {
  const result = { out: DEFAULT_OUT, keep: false };
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--keep") result.keep = true;
    else if (args[i] === "--out" && args[i + 1] && !args[i + 1]!.startsWith("--")) result.out = resolve(args[++i]!);
    else throw new Error(`Unknown or incomplete option ${args[i]}; use --help`);
  }
  return result;
}

async function main(): Promise<void> {
  if (process.argv.slice(2).includes("--help")) {
    console.log("Usage: bun desktop/crates/reirin-desktop/scripts/real-daemon.ts [--out DIR] [--keep]\nRuns only the absolute checkout binary zig-out/bin/reirin daemon run and built reirin-desktop (REIRIN_DESKTOP_BIN may override the desktop binary). No build is performed.\nA real second JSON-RPC socket client attaches the same session, observes the UI draft, edits it back, and receives the shared transcript and permission lifecycle. Only the existing deterministic HTTP provider is fake.\nOutputs (default directory /tmp/reirin-desktop-snapshots): live-script.json, live-permission.png, live-permission.json, live-daemon.log, live-desktop.log, live-daemon-exit.json, live-desktop-exit.json, live-provider.json, live-peer.json, live-acceptance.json. HOME and XDG state are temporary; --keep retains the isolated workspace/profile, never the daemon.");
    return;
  }
  const { out, keep } = options(process.argv.slice(2));
  const checkoutBinary = join(REPO_ROOT, "zig-out/bin/reirin");
  if (!existsSync(checkoutBinary)) throw new Error(`Missing ${checkoutBinary}; run zig build before this acceptance command`);
  const reirin = realpathSync(checkoutBinary);
  const desktop = desktopBinary();
  mkdirSync(out, { recursive: true });
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-desktop-live-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(workspace, { recursive: true, mode: 0o700 });
  const marker = join(workspace, "approved-command.txt");
  const children = new Set<Bun.Subprocess>();
  const logs = new Map<Child, Promise<string>>();
  let provider: FakeProvider | undefined;
  let peer: SocketPeer | undefined;
  let daemon: Child | undefined;
  let env: Record<string, string> | undefined;
  let interrupted: Error | undefined;
  const interrupt = Promise.withResolvers<never>();
  const onInt = () => { interrupted = new Error("Interrupted by SIGINT"); interrupt.reject(interrupted); };
  const onTerm = () => { interrupted = new Error("Interrupted by SIGTERM"); interrupt.reject(interrupted); };
  process.once("SIGINT", onInt);
  process.once("SIGTERM", onTerm);
  const spawn = (command: string[], label: string): Child => {
    if (interrupted) throw interrupted;
    const child = Bun.spawn(command, { cwd: workspace, env: env!, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    children.add(child);
    logs.set(child, Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text()]).then(([stdout, stderr]) => {
      const text = `stdout:\n${stdout}\nstderr:\n${stderr}`;
      writeJson(join(out, `${label}-exit.json`), { command, code: child.exitCode, signal: child.signalCode });
      return text;
    }));
    return child;
  };
  const running = (child: Bun.Subprocess) => child.exitCode === null && child.signalCode === null;
  const stopChild = async (child: Bun.Subprocess): Promise<void> => {
    if (running(child)) {
      child.kill("SIGTERM");
      try { await deadline(child.exited, 3000, "Child shutdown"); }
      catch { child.kill("SIGKILL"); }
    }
    await child.exited;
  };
  const onExit = () => {
    peer?.close();
    for (const child of children) if (running(child)) child.kill("SIGKILL");
    provider?.stop();
  };
  process.once("exit", onExit);
  try {
    provider = startFakeProvider([
      fakeShellRun("approved_command_1", "printf approved > approved-command.txt", { timeout_ms: 600_000 }),
      fakeProviderFinalText(FINAL),
    ], { serveModelCatalog: true });
    env = {
      ...isolatedEnv(home),
      ...provider.env(home, {
        sandbox: "none", permission_mode: "ask", permission: { bash: { "printf *": "ask" } },
        tool_call_mode: "native",
        notifications: { turn_end: false, attention_required: false, max: false },
        telemetry: { enabled: false },
      }),
    };
    writeTestConfig(home, { disable_keychain: true });
    const desktopProfile = join(home, ".reirin", "desktop");
    mkdirSync(desktopProfile, { mode: 0o700 });
    writeJson(join(desktopProfile, "settings.json"), { reirin_path: reirin });
    daemon = spawn([reirin, "daemon", "run"], "live-daemon");
    const check = () => {
      if (interrupted) throw interrupted;
      if (!running(daemon!)) throw new Error(`Owned daemon exited (code ${daemon!.exitCode}, signal ${daemon!.signalCode})`);
      if (peer?.failure) throw peer.failure;
    };
    const acceptance = async () => {
      const socketPath = join(daemonRuntimeDir(home, env!), "daemon.sock");
      peer = await waitFor("Fresh daemon socket", async () => {
        if (!existsSync(socketPath)) return false;
        const candidate = new SocketPeer(socketPath);
        try { await candidate.connected(); return candidate; }
        catch (error) {
          if (["ENOENT", "ECONNREFUSED"].includes((error as NodeJS.ErrnoException).code ?? "")) return false;
          throw error;
        }
      }, check);
      const initialized = await peer.request("initialize", {
        protocolVersion: 1, clientInfo: { name: "reirin-desktop-acceptance-peer", version: "0.0.1" },
        _meta: { reirin: { reirin_protocol: 1, client_kind: "desktop", locale: "en", window_label: "second-client", capabilities: ["interactions", "drafts"] } },
      });
      const status = await peer.request("_reirin/daemon/status");
      if (status.pid !== daemon!.pid) throw new Error(`Connected daemon PID ${status.pid} differs from owned fresh daemon PID ${daemon!.pid}`);
      const connection = initialized._meta?.reirin?.connection_id;
      if (typeof connection !== "number") throw new Error("Second client handshake has no connection_id");
      const created = await peer.request("_reirin/session/create", { workspace_root: workspace, environment: env });
      const session = created.session?.session_id;
      if (typeof session !== "string" || !session) throw new Error("Real daemon did not create a session");
      const attached = await peer.request("_reirin/session/attach", { session_id: session });
      const snapshot = attached.snapshot;
      if (!snapshot || snapshot.session.session_id !== session) throw new Error("Second client did not attach the created session");
      const script = join(out, "live-script.json");
      writeJson(script, { events: [
        { t: 1.0, type: "tap", key: "composer-input" },
        { t: 1.2, type: "key", name: "a", cmd: true },
        { t: 1.4, type: "type", text: PROMPT, every: 0.02 },
        // Blur before the debounced draft broadcast: another window never overwrites an
        // actively edited field. Tab moves focus to the next composer control.
        { t: 2.0, type: "key", name: "Tab" },
        // Between typing and submitting, the second client round-trips a shared draft.
        { t: 8.0, type: "tap", key: "composer-send" },
        { t: 16.0, type: "tap", key: "pending-choice-once" },
        { t: 24.0, type: "mark", name: "end" },
      ] });
      const snapPath = join(out, "live-permission.png");
      const treePath = join(out, "live-permission.json");
      // Only a fresh tree can indicate that this run reached mark:end.
      rmSync(treePath, { force: true });
      // Never spawnSync here: this Bun event loop serves the deterministic HTTP provider.
      const ui = spawn([desktop, "--session", session, "--locale", "en", "--appearance", "light", "--theme", "light", "--size", SIZE,
        "--fps", "20", "--script", script, "--at", "mark:end", "--snap", snapPath, "--tree", treePath], "live-desktop");
      const uiDone = ui.exited;
      const checkUI = () => {
        check();
        if (!running(ui)) throw new Error(`Desktop exited (code ${ui.exitCode}, signal ${ui.signalCode}) before the live flow completed`);
        if (existsSync(treePath)) throw new Error("Desktop reached mark:end before the live flow completed");
      };
      // A desktop that never attaches still runs its script to an unrelated missing
      // key; name the real cause (a stale binary or a different endpoint) instead.
      const attachUI = () => {
        try { checkUI(); } catch (error) {
          throw new Error(`desktop never attached (check binary freshness / endpoint): ${(error as Error).message}`);
        }
      };
      await waitFor("Both clients attached", async () => {
        const listed = await peer!.request("_reirin/session/list", { workspace_root: workspace });
        return listed.sessions?.some((item: Wire) => item.session_id === session && item.attached_clients >= 2);
      }, attachUI, Number.POSITIVE_INFINITY);
      const typed = await waitFor("UI draft broadcast to second client", () => peer!.events(session).find((event) =>
        event.type === "draft" && event.draft?.text === PROMPT && event.origin_connection_id !== connection), checkUI, Number.POSITIVE_INFINITY);
      const shared = await peer.request("_reirin/draft/update", { session_id: session, base_revision: typed.draft.revision, text: SHARED_PROMPT, attachments: [], skills: [] });
      if (!(shared.revision > typed.draft.revision)) throw new Error("Second client draft update did not advance the revision");
      const permission = await waitFor("Real daemon permission opened", () => peer!.events(session).find((event) =>
        event.type === "interaction_opened" && event.interaction?.kind === "permission"), checkUI, Number.POSITIVE_INFINITY);
      const once = permission.interaction.choices?.find((choice: Wire) => choice.scope === "once");
      if (once?.id !== "once") throw new Error(`Daemon permission choice does not match UI key pending-choice-once: ${JSON.stringify(permission.interaction.choices)}`);
      if (existsSync(marker)) throw new Error("Command ran before the UI approved its permission");
      const interactionId = permission.interaction.interaction_id;
      const answered = (event: Wire) =>
        event.type === "interaction_resolved" && event.interaction_id === interactionId && event.resolution === "answered" && event.by_connection_id !== connection;
      await Promise.race([
        waitFor("UI permission response broadcast to second client", () => {
          const event = peer!.events(session).find(answered);
          if (event) return event;
          checkUI();
          return false;
        }, check, Number.POSITIVE_INFINITY),
        uiDone.then(() => {
          const event = peer!.events(session).find(answered);
          if (!event) throw new Error(`Desktop exited (code ${ui.exitCode}, signal ${ui.signalCode}) without broadcasting the UI permission response`);
          return event;
        }),
      ]);
      await uiDone;
      writeJson(join(out, "live-provider.json"), { requests: provider!.requests.map(({ body, path }) => ({ body, path })), model_catalog: provider!.modelCatalogRequests.map(({ method, path }) => ({ method, path })), unexpected: provider!.unexpectedRequests });
      const uiLog = await logs.get(ui)!;
      writeFileSync(join(out, "live-desktop.log"), uiLog);
      if (ui.exitCode !== 0) throw new Error(`Desktop exited ${ui.exitCode}\n${uiLog}`);
      if (!existsSync(marker) || readFileSync(marker, "utf8") !== "approved") throw new Error(`Approved command did not write ${marker}`);
      if (provider!.requests.length !== 2 || provider!.unexpectedRequests.length !== 0) throw new Error(`Expected exactly 2 provider turns and no unexpected requests; got ${provider!.requests.length} and ${provider!.unexpectedRequests.length}`);
      if (provider!.modelCatalogRequests.length === 0 || provider!.modelCatalogRequests.some(({ path }) => path !== "/v1/models")) throw new Error(`Expected model catalog requests only at /v1/models: ${JSON.stringify(provider!.modelCatalogRequests.map(({ method, path }) => ({ method, path })))}`);
      expectPng(snapPath);
      expectTree(readTree(treePath), "live-permission", [
        ["the second client's shared draft reached the UI and was submitted", (elements) => transcriptHas(elements, SHARED_PROMPT)],
        ["the real provider final text reached the UI transcript", (elements) => transcriptHas(elements, FINAL)],
        ["the composer is empty after submit", composerEmpty],
        ["no permission remains", (elements) => !elements.some((element) => element.key?.startsWith("interaction-") || element.key?.startsWith("pending-choice-"))],
      ]);
      const events = peer.events(session);
      const blocks = new Map<string, Wire>((snapshot.blocks ?? []).map((block: Wire) => [block.block_id, { ...block }]));
      let seq = snapshot.seq;
      for (const event of events) {
        if (event.seq <= snapshot.seq) continue;
        if (event.seq !== seq + 1) throw new Error(`Second client event sequence gap: ${seq} -> ${event.seq}`);
        seq = event.seq;
        if (event.type === "block_added" || event.type === "block_updated") blocks.set(event.block.block_id, { ...event.block });
        if (event.type === "block_text_delta") {
          const block = blocks.get(event.block_id);
          if (!block) throw new Error(`Second client received delta before block ${event.block_id}`);
          block[event.field] = (block[event.field] ?? "") + event.delta;
        }
        if (event.type === "block_removed") blocks.delete(event.block_id);
        if (event.type === "blocks_reset") { blocks.clear(); for (const block of event.blocks) blocks.set(block.block_id, { ...block }); }
      }
      const observed = [...blocks.values()];
      if (!observed.some((block) => block.kind === "user" && block.text === SHARED_PROMPT)) throw new Error("Second client never received the UI-submitted shared draft as a transcript block");
      if (!observed.some((block) => block.kind === "assistant" && block.text?.includes(FINAL))) throw new Error("Second client never received the final assistant transcript");
      if (!events.some((event) => event.type === "draft" && event.draft?.text === "" && event.draft.revision > shared.revision)) throw new Error("Second client never received the consumed empty draft");
      if (!events.some((event) => event.type === "turn_finished" && event.outcome === "completed")) throw new Error("Second client never received successful turn completion");
      writeJson(join(out, "live-acceptance.json"), { daemon_pid: daemon!.pid, session_id: session, second_connection_id: connection,
        ui_connection_id: typed.origin_connection_id, draft_revision: shared.revision, final_seq: seq,
        permission_id: interactionId, command: "printf approved > approved-command.txt", command_output: readFileSync(marker, "utf8"),
        prompt: SHARED_PROMPT, final: FINAL, provider_requests: provider!.requests.length, isolated_root: keep ? root : null });
      console.log(`PASS: real desktop prompt, bidirectional shared draft, UI permission approval, command execution, and two-client transcript sync; outputs ${out}`);
    };
    // This wall-clock backstop exists only to stop a hung owned child, not to
    // decide when virtual-clock script input should have reached the daemon.
    await Promise.race([deadline(acceptance(), 120_000, "Desktop headless hang guard"), interrupt.promise]);
  } finally {
    // Stop UI processes before the daemon so no client can autostart a replacement.
    try {
      for (const child of children) if (child !== daemon) await stopChild(child);
      if (peer) { writeJson(join(out, "live-peer.json"), peer.wire); peer.close(); }
      if (daemon) {
        if (env) {
          const stop = Bun.spawn([reirin, "daemon", "stop", "--force"], { cwd: workspace, env, stdin: "ignore", stdout: "ignore", stderr: "ignore" });
          children.add(stop);
          try { await deadline(stop.exited, 3000, "Daemon stop"); }
          catch { stop.kill("SIGKILL"); await stop.exited; }
        }
        await stopChild(daemon);
      }
      for (const [child, log] of logs) {
        const label = child === daemon ? "live-daemon.log" : "live-desktop.log";
        writeFileSync(join(out, label), await log);
      }
    } finally {
      onExit();
      process.removeListener("exit", onExit);
      process.removeListener("SIGINT", onInt);
      process.removeListener("SIGTERM", onTerm);
      if (keep) console.log(`Retained isolated HOME/workspace: ${root}`);
      else {
        if (env) rmSync(daemonRuntimeDir(home, env), { recursive: true, force: true });
        rmSync(root, { recursive: true, force: true });
      }
    }
  }
}

if (import.meta.main) {
  try { await main(); }
  catch (error) { console.error(error instanceof Error ? error.stack : error); process.exitCode = 1; }
}
