import { dlopen } from "bun:ffi";
import { expect } from "bun:test";
import { closeSync, existsSync, lstatSync, mkdirSync, mkdtempSync, openSync, readFileSync, realpathSync, rmSync } from "node:fs";
import { createHash } from "node:crypto";
import { tmpdir } from "node:os";
import { dirname, isAbsolute, join, resolve } from "node:path";
import { inheritedEnv, prepareTestHome } from "../evals/eval-helpers";
import type { FakeProvider } from "./tmux-helpers";

export const REPO_ROOT = resolve(import.meta.dir, "../..");
export const REIRIN = resolve(process.env.REIRIN_TEST_PRODUCT_EXE ?? join(REPO_ROOT, "zig-out/bin/reirin"));
export const DEADLINE = 15_000;
export type Json = Record<string, unknown>;
export type SessionEvent = Json & { session_id: string; seq: number; type: string };
export type Draft = { revision: number; text: string; attachments: unknown[]; skills: unknown[] };
export type Snapshot = { seq: number; draft: Draft; blocks: Json[]; interactions: Json[]; session: Json };
export type DaemonProcess = { process: Bun.Subprocess; stdout: Promise<string>; stderr: Promise<string> };

export function daemonRuntimeDir(home: string, environment: NodeJS.ProcessEnv = process.env): string {
  const uid = process.geteuid!();
  const hash = createHash("sha256").update("reirin.terminal.transport.v3\0").update(home).digest("hex").slice(0, 32);
  const candidate = environment.XDG_RUNTIME_DIR?.replace(/\/+$/, "") || undefined;
  if (candidate && isAbsolute(candidate) && !candidate.split("/").some(part => part === "." || part === "..")) {
    try {
      const metadata = lstatSync(candidate);
      let safe = metadata.isDirectory() && metadata.uid === uid && (metadata.mode & 0o777) === 0o700;
      for (let parent = dirname(candidate); safe; parent = dirname(parent)) {
        safe = lstatSync(parent).isDirectory();
        if (parent === dirname(parent)) break;
      }
      const runtime = join(candidate, `reirin-daemon-${hash}`);
      if (safe && Buffer.byteLength(join(runtime, "daemon.sock")) < (process.platform === "darwin" ? 104 : 108)) return runtime;
    } catch { /* An unavailable or unsafe XDG root selects the temporary runtime. */ }
  }
  return join(process.platform === "darwin" ? "/private/tmp" : "/tmp", `reirin-daemon-${uid}-${hash}`);
}

export function object(value: unknown): Json {
  if (typeof value !== "object" || value === null || Array.isArray(value)) throw new Error(`Expected JSON object: ${JSON.stringify(value)}`);
  return value as Json;
}

export function array(value: unknown): unknown[] {
  if (!Array.isArray(value)) throw new Error(`Expected JSON array: ${JSON.stringify(value)}`);
  return value;
}

export function string(value: unknown): string {
  if (typeof value !== "string") throw new Error(`Expected string: ${JSON.stringify(value)}`);
  return value;
}

export function number(value: unknown): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value)) throw new Error(`Expected integer: ${JSON.stringify(value)}`);
  return value;
}

export async function until(label: string, predicate: () => boolean | Promise<boolean>, timeout = DEADLINE) {
  const deadline = Date.now() + timeout;
  do {
    if (await predicate()) return;
    // Poll only observable process, socket, or protocol state, never timing a turn.
    await Bun.sleep(10);
  } while (Date.now() < deadline);
  throw new Error(`${label} did not become observable within ${timeout}ms`);
}

export async function bounded<T>(promise: Promise<T>, label: string, timeout = DEADLINE): Promise<T> {
  const expired = Promise.withResolvers<never>();
  const timer = setTimeout(() => expired.reject(new Error(`${label} timed out after ${timeout}ms`)), timeout);
  try { return await Promise.race([promise, expired.promise]); }
  finally { clearTimeout(timer); }
}

export class RpcError extends Error {
  constructor(readonly error: Json) { super(`${error.data === undefined ? error.code : object(error.data).code ?? error.code}: ${error.message}`); }
  get code(): string { return string(object(this.error.data).code); }
}

export class DaemonClient {
  readonly notifications: { method: string; params: Json }[] = [];
  closed = false;
  private socket!: Bun.Socket;
  private buffer = "";
  private decoder = new TextDecoder();
  private nextId = 1;
  private failure?: Error;
  private pending = new Map<number, { resolve: (value: Json) => void; reject: (error: Error) => void }>();
  private outgoing: Uint8Array[] = [];

  static async open(home: string, environment: NodeJS.ProcessEnv = process.env): Promise<DaemonClient> {
    const client = new DaemonClient();
    client.socket = await Bun.connect({
      unix: join(daemonRuntimeDir(home, environment), "daemon.sock"),
      socket: {
        data: (_, bytes) => client.receive(client.decoder.decode(bytes, { stream: true })),
        drain: () => client.flush(),
        error: (_, error) => client.fail(error),
        close: () => { client.closed = true; client.fail(new Error("daemon socket closed")); },
      },
    });
    return client;
  }

  private receive(text: string) {
    this.buffer += text;
    for (let newline; (newline = this.buffer.indexOf("\n")) >= 0;) {
      const line = this.buffer.slice(0, newline);
      this.buffer = this.buffer.slice(newline + 1);
      if (!line.trim()) continue;
      let message: Json;
      try { message = object(JSON.parse(line)); }
      catch { this.fail(new Error(`invalid daemon JSON: ${line.slice(0, 500)}`)); this.close(); return; }
      if (message.id !== undefined && message.id !== null && !message.method) {
        const pending = this.pending.get(number(message.id));
        if (!pending) continue;
        this.pending.delete(number(message.id));
        try {
          if (message.error) pending.reject(new RpcError(object(message.error)));
          else pending.resolve(object(message.result));
        } catch (error) {
          pending.reject(error instanceof Error ? error : new Error(String(error)));
        }
      } else if (message.method) {
        this.notifications.push({ method: string(message.method), params: object(message.params ?? {}) });
      } else if (message.error) {
        this.notifications.push({ method: "framing_error", params: object(message.error) });
      }
    }
  }

  private fail(error: Error) {
    this.failure = error;
    for (const pending of this.pending.values()) pending.reject(error);
    this.pending.clear();
  }

  private flush() {
    while (this.outgoing.length) {
      const bytes = this.outgoing[0];
      const sent = this.socket.write(bytes);
      if (sent < bytes.length) { this.outgoing[0] = bytes.subarray(sent); return; }
      this.outgoing.shift();
    }
  }

  writeRaw(text: string) {
    this.outgoing.push(new TextEncoder().encode(text));
    this.flush();
  }

  async request(method: string, params: Json = {}): Promise<Json> {
    if (this.failure) throw this.failure;
    const id = this.nextId++;
    const response = Promise.withResolvers<Json>();
    this.pending.set(id, response);
    this.writeRaw(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    try { return await bounded(response.promise, method); }
    finally { this.pending.delete(id); }
  }

  initialize(locale = "en", protocol = 1) {
    return this.request("initialize", {
      protocolVersion: 1,
      clientInfo: { name: "daemon-e2e", version: "1" },
      _meta: { reirin: { reirin_protocol: protocol, client_kind: "desktop", locale, capabilities: ["interactions", "drafts"] } },
    });
  }

  events(session_id: string): SessionEvent[] {
    return this.notifications.filter(n => n.method === "_reirin/session/event" && n.params.session_id === session_id).map(n => ({ ...n.params, session_id: string(n.params.session_id), seq: number(n.params.seq), type: string(n.params.type) }));
  }

  async event(session_id: string, predicate: (event: SessionEvent) => boolean, after = 0): Promise<SessionEvent> {
    let found: SessionEvent | undefined;
    await until("matching session event", () => {
      found = this.events(session_id).find(event => event.seq > after && predicate(event));
      if (!found && this.closed) throw this.failure ?? new Error("daemon disconnected before event");
      return found !== undefined;
    });
    return found!;
  }

  async snapshot(session_id: string): Promise<Snapshot> {
    const value = object((await this.request("_reirin/session/attach", { session_id })).snapshot);
    const draft = object(value.draft);
    return { seq: number(value.seq), draft: { revision: number(draft.revision), text: string(draft.text), attachments: array(draft.attachments), skills: array(draft.skills) }, blocks: array(value.blocks).map(object), interactions: array(value.interactions).map(object), session: object(value.session) };
  }

  close() { this.socket.end(); }
}

export async function killTestDaemon(home: string, environment: NodeJS.ProcessEnv = process.env): Promise<void> {
  const runtimeDir = daemonRuntimeDir(home, environment);
  const metadata = object(JSON.parse(readFileSync(join(runtimeDir, "daemon.json"), "utf8")));
  const pid = number(metadata.pid);
  if (pid <= 1 || pid === process.pid || metadata.endpoint !== join(runtimeDir, "daemon.sock")) {
    throw new Error(`Refusing to kill an invalid test daemon identity in ${runtimeDir}`);
  }
  const client = await DaemonClient.open(home, environment);
  try {
    const initialized = object(object((await client.initialize())._meta).reirin);
    if (number(initialized.daemon_pid) !== pid) throw new Error(`Test daemon PID changed in ${runtimeDir}`);
    const native = dlopen(process.platform === "darwin" ? "/usr/lib/libSystem.B.dylib" : "libc.so.6", {
      flock: { args: ["i32", "i32"], returns: "i32" },
    });
    try {
      const fd = openSync(join(runtimeDir, "daemon.lock"), "r+");
      try {
        const LOCK_EX_NB = 2 | 4;
        if (native.symbols.flock(fd, LOCK_EX_NB) !== -1) throw new Error(`Test daemon does not hold its authority lock in ${runtimeDir}`);
        process.kill(pid, "SIGKILL");
        // SIGKILL leaves discovery files behind. Probe the real authority lock
        // so even an unreaped detached process cannot delay crash recovery.
        await until(`test daemon ${pid} authority lock release`, () => native.symbols.flock(fd, LOCK_EX_NB) === 0);
      } finally { closeSync(fd); }
    } finally { native.close(); }
  } finally { client.close(); }
}

export async function expectRpcError(promise: Promise<unknown>, code: string, jsonRpcCode = -32000): Promise<RpcError> {
  try { await promise; }
  catch (error) {
    expect(error).toBeInstanceOf(RpcError);
    const rpc = error as RpcError;
    expect(rpc.error.code).toBe(jsonRpcCode);
    expect(rpc.code).toBe(code);
    return rpc;
  }
  throw new Error(`expected RPC error ${code}`);
}

export class DaemonFixture {
  readonly home = realpathSync(mkdtempSync(join(tmpdir(), "rr-daemon-")));
  readonly workspace = join(this.home, "workspace");
  readonly env: Record<string, string | undefined>;
  readonly children: DaemonProcess[] = [];
  readonly clients: DaemonClient[] = [];

  constructor(readonly provider: FakeProvider, extraSettings: Record<string, unknown> = {}) {
    mkdirSync(this.workspace, { mode: 0o700 });
    this.env = {
      ...inheritedEnv(),
      ...provider.env(this.home, { prompt_correction: false, ...extraSettings }),
      XDG_CONFIG_HOME: join(this.home, ".config"), XDG_CACHE_HOME: join(this.home, ".cache"), XDG_STATE_HOME: join(this.home, ".local/state"),
      NO_COLOR: "1",
    };
    prepareTestHome(this.home);
  }

  get runtimeDir(): string { return daemonRuntimeDir(this.home, this.env); }

  spawn() {
    const process = Bun.spawn([REIRIN, "daemon", "run"], { cwd: this.workspace, env: this.env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const child = { process, stdout: new Response(process.stdout).text(), stderr: new Response(process.stderr).text() };
    this.children.push(child);
    return child;
  }

  async start() {
    const child = this.spawn();
    await until("daemon socket", async () => {
      if (child.process.exitCode !== null) throw new Error(`daemon exited ${child.process.exitCode}: ${await child.stderr}`);
      return existsSync(join(this.runtimeDir, "daemon.sock"));
    });
    return child;
  }

  async connect(locale = "en") {
    const client = await DaemonClient.open(this.home, this.env);
    this.clients.push(client);
    await client.initialize(locale);
    return client;
  }

  async cli(args: string[], env = this.env): Promise<Json> {
    const process = Bun.spawn([REIRIN, "daemon", ...args, "--json"], { cwd: this.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const stdout = new Response(process.stdout).text();
    const stderr = new Response(process.stderr).text();
    let code: number;
    try { code = await bounded(process.exited, `daemon ${args.join(" ")}`); }
    catch (error) { process.kill("SIGKILL"); await process.exited; throw error; }
    expect(code, await stderr).toBe(0);
    expect(await stderr).toBe("");
    return object(JSON.parse(await stdout));
  }

  async create(client: DaemonClient, permission_mode = "ask") {
    const created = await client.request("_reirin/session/create", { workspace_root: this.workspace, environment: this.env, permission_mode });
    return string(object(created.session).session_id);
  }

  async cleanExit(child: DaemonProcess) {
    expect(await bounded(child.process.exited, "daemon process exit"), await child.stderr).toBe(0);
    expect(await child.stdout).toBe("");
    expect(await child.stderr).toBe("");
  }

  async dispose() {
    for (const client of this.clients) client.close();
    try {
      if (this.children.some(child => child.process.exitCode === null)) {
        const client = await DaemonClient.open(this.home, this.env);
        try { await client.initialize(); await client.request("_reirin/daemon/stop", { force: true }); }
        finally { client.close(); }
      }
      await bounded(Promise.all(this.children.map(child => child.process.exited)), "fixture daemon shutdown");
    } catch {
      // Cleanup must still reap children after startup/protocol failure without
      // replacing the original assertion with a second stop failure.
    } finally {
      for (const child of this.children) {
        if (child.process.exitCode === null) child.process.kill("SIGKILL");
        await child.process.exited;
      }
      rmSync(this.runtimeDir, { recursive: true, force: true });
      rmSync(this.home, { recursive: true, force: true });
    }
  }
}

export async function draft(client: DaemonClient, session_id: string, base_revision: number, text: string) {
  const value = await client.request("_reirin/draft/update", { session_id, base_revision, text, attachments: [], skills: [] });
  return { revision: number(value.revision) };
}

export async function submit(client: DaemonClient, session_id: string, text: string, mode = "prompt") {
  const before = await client.snapshot(session_id);
  const updated = await draft(client, session_id, before.draft.revision, text);
  const value = await client.request("_reirin/turn/submit", { session_id, draft_revision: updated.revision, mode });
  return { turn_id: value.turn_id == null ? null : string(value.turn_id) };
}

export class AcpBridge {
  readonly process: Bun.Subprocess<"pipe", "pipe", "pipe">;
  readonly messages: Json[] = [];
  private readonly output: Promise<void>;
  private readonly stderr: Promise<string>;

  constructor(fixture: DaemonFixture) {
    this.process = Bun.spawn([REIRIN, "acp"], { cwd: fixture.workspace, env: fixture.env, stdin: "pipe", stdout: "pipe", stderr: "pipe" });
    this.stderr = new Response(this.process.stderr).text();
    this.output = this.readOutput();
    // exit() owns output validation; attach a rejection observer immediately so
    // malformed output cannot become an unhandled rejection before teardown.
    void this.output.catch(() => {});
  }

  private async readOutput() {
    let buffer = "";
    const decoder = new TextDecoder();
    for await (const bytes of this.process.stdout) {
      buffer += decoder.decode(bytes, { stream: true });
      for (let newline; (newline = buffer.indexOf("\n")) >= 0;) {
        const line = buffer.slice(0, newline);
        buffer = buffer.slice(newline + 1);
        if (line.trim()) this.messages.push(object(JSON.parse(line)));
      }
    }
    expect(buffer.trim()).toBe("");
  }

  send(id: number, method: string, params: Json) {
    this.process.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    this.process.stdin.flush();
  }

  async response(id: number) {
    let message: Json | undefined;
    await until(`ACP response ${id}`, async () => {
      message = this.messages.find(message => message.id === id && !message.method);
      if (!message && this.process.exitCode !== null) throw new Error(`ACP exited ${this.process.exitCode}: ${await this.stderr}`);
      return message !== undefined;
    });
    expect(message!.error).toBeUndefined();
    return object(message!.result);
  }

  async exit() {
    expect(await bounded(this.process.exited, "ACP EOF exit"), await this.stderr).toBe(0);
    await this.output;
    expect(await this.stderr).toBe("");
  }

  async dispose() {
    if (this.process.exitCode === null) this.process.kill("SIGKILL");
    await this.process.exited;
    // Validation belongs to exit(); teardown must not prevent fixture cleanup.
    await this.output.catch(() => {});
  }
}
