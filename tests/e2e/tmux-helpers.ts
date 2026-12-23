/**
 * tmux helper for interactive TUI testing.
 *
 * Creates isolated tmux sessions, sends keystrokes, captures pane
 * output, and provides waitForText polling for assertions.
 *
 * Requires: tmux installed and available in PATH.
 */
import type * as BunTest from "bun:test";
import { execFileSync, execSync, spawnSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { existsSync, lstatSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, isAbsolute, join } from "node:path";
import { defaultTestHome, prepareTestHome, REIRIN_BIN, REPO_ROOT, withTestLocale, writeTestCredentials } from "../evals/eval-helpers";
export { writeTestConfig } from "../evals/eval-helpers";

let sessionCounter = 0;

type DaemonTarget = {
  home: string;
  xdgRuntimeDir?: string;
};

type OwnedTmuxSession = {
  names: string[];
  prefix: string[];
  env: NodeJS.ProcessEnv;
  exitStatusPath: string;
  daemon?: DaemonTarget;
};

const ownedTmuxSessions = new Set<OwnedTmuxSession>();
const trackedDaemons = new Map<string, DaemonTarget>();
let cleanupHooksInstalled = false;

function daemonTargetKey(target: DaemonTarget): string {
  return `${target.home}\0${target.xdgRuntimeDir ?? ""}`;
}

function daemonRuntimeDirs(target: DaemonTarget): string[] {
  if (process.platform === "win32" || !process.geteuid) return [];
  const uid = process.geteuid();
  const hash = createHash("sha256").update("reirin.terminal.transport.v3\0").update(target.home).digest("hex").slice(0, 32);
  const dirs: string[] = [];
  const candidate = target.xdgRuntimeDir?.replace(/\/+$/, "") || undefined;
  if (candidate && isAbsolute(candidate) && !candidate.split("/").some((part) => part === "." || part === "..")) {
    try {
      const metadata = lstatSync(candidate);
      let safe = metadata.isDirectory() && metadata.uid === uid && (metadata.mode & 0o777) === 0o700;
      for (let parent = dirname(candidate); safe; parent = dirname(parent)) {
        safe = lstatSync(parent).isDirectory();
        if (parent === dirname(parent)) break;
      }
      const runtime = join(candidate, `reirin-daemon-${hash}`);
      if (safe && Buffer.byteLength(join(runtime, "daemon.sock")) < (process.platform === "darwin" ? 104 : 108)) {
        dirs.push(runtime);
      }
    } catch {}
  }
  const anchor = join(process.platform === "darwin" ? "/private/tmp" : "/tmp", `reirin-daemon-${uid}-${hash}`);
  if (!dirs.includes(anchor)) dirs.push(anchor);
  return dirs;
}

function readDaemonPid(dir: string): number | null {
  try {
    const parsed = JSON.parse(readFileSync(join(dir, "daemon.json"), "utf8")) as { pid?: unknown };
    return typeof parsed.pid === "number" && Number.isSafeInteger(parsed.pid) && parsed.pid > 1 ? parsed.pid : null;
  } catch {
    return null;
  }
}

function processAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException)?.code === "EPERM";
  }
}

function stopTrackedDaemon(target: DaemonTarget): void {
  if (!target.home || target.home === process.env.HOME) return;
  const dirs = daemonRuntimeDirs(target);
  const activeDirs = dirs.filter((dir) => existsSync(join(dir, "daemon.sock")) || existsSync(join(dir, "daemon.json")));
  if (activeDirs.length === 0) return;

  const pids = new Set<number>();
  for (const dir of activeDirs) {
    const pid = readDaemonPid(dir);
    if (pid !== null) pids.add(pid);
  }

  const stopEnv: NodeJS.ProcessEnv = { ...process.env, HOME: target.home };
  if (target.xdgRuntimeDir === undefined) delete stopEnv.XDG_RUNTIME_DIR;
  else stopEnv.XDG_RUNTIME_DIR = target.xdgRuntimeDir;

  if (existsSync(REIRIN_BIN)) {
    try {
      spawnSync(REIRIN_BIN, ["daemon", "stop", "--force"], {
        env: stopEnv,
        stdio: "pipe",
        timeout: 5_000,
      });
    } catch {}
  }

  for (const pid of pids) {
    if (!processAlive(pid)) continue;
    try { process.kill(pid, "SIGTERM"); } catch {}
    const deadline = Date.now() + 1_000;
    while (Date.now() < deadline && processAlive(pid)) {
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 20);
    }
    if (processAlive(pid)) {
      try { process.kill(pid, "SIGKILL"); } catch {}
    }
  }
}

function hasActiveSessionForDaemon(key: string): boolean {
  for (const session of ownedTmuxSessions) {
    if (session.daemon && daemonTargetKey(session.daemon) === key) return true;
  }
  return false;
}

function describeCaptureError(error: unknown): string {
  if (error && typeof error === "object" && "stderr" in error) {
    const stderr = String(error.stderr ?? "").trim();
    if (stderr) return stderr;
  }
  return error instanceof Error ? error.message : String(error);
}

// Synchronous by design: exit handlers cannot await async teardown. Never stop
// a server, including a custom socket supplied by a caller: it may be shared.
function cleanupOwnedTmuxSession(owned: OwnedTmuxSession): boolean {
  let removed = true;
  for (const name of owned.names) {
    const target = `=${name}`;
    try {
      execFileSync("tmux", [...owned.prefix, "kill-session", "-t", target], {
        env: owned.env,
        stdio: "pipe",
      });
    } catch {
      try {
        execFileSync("tmux", [...owned.prefix, "has-session", "-t", target], {
          env: owned.env,
          stdio: "pipe",
        });
        removed = false;
      } catch (error) {
        const failure = error as { status?: number | null; signal?: string | null; stderr?: Buffer | string };
        const diagnostic = failure.stderr?.toString().trim() ?? "";
        // A failed executable/transport is not evidence of absence. Only tmux's
        // explicit missing target/server replies can retire ownership here.
        const absent = failure.status === 1 && !failure.signal && (
          /^can't find session: [^\n]+$/.test(diagnostic) ||
          /^no server running on [^\n]+$/.test(diagnostic) ||
          /^error connecting to [^\n]+ \(No such file or directory\)$/.test(diagnostic)
        );
        if (!absent) removed = false;
      }
    }
  }
  if (removed) {
    rmSync(owned.exitStatusPath, { force: true });
    ownedTmuxSessions.delete(owned);
  }
  return removed;
}

function registerOwnedTmuxSession(owned: OwnedTmuxSession): void {
  const daemonKey = owned.daemon ? daemonTargetKey(owned.daemon) : null;
  if (owned.daemon && daemonKey) trackedDaemons.set(daemonKey, owned.daemon);
  try {
    // Bun's test runner skips process exit listeners. Bind this owner (not the
    // global registry) to its serial test lifetime, after caller afterEach hooks.
    // Current test callers create in test bodies, never suite-owned beforeAll.
    const { onTestFinished } = require("bun:test") as typeof BunTest;
    onTestFinished(() => {
      let tmuxError: Error | null = null;
      if (ownedTmuxSessions.has(owned) && !cleanupOwnedTmuxSession(owned)) {
        tmuxError = new Error(`Failed to remove owned tmux session ${owned.names[0]}`);
      }
      if (owned.daemon && daemonKey && trackedDaemons.has(daemonKey) && !hasActiveSessionForDaemon(daemonKey)) {
        stopTrackedDaemon(owned.daemon);
        trackedDaemons.delete(daemonKey);
      }
      if (tmuxError) throw tmuxError;
    });
  } catch (error) {
    // Standalone demos/benchmarks share this helper. Only Bun's explicit
    // outside-runner result permits the process/signal fallback; registration
    // errors inside a runner (collection/concurrent tests) must remain visible.
    if (!(error instanceof Error) || error.message !==
      'Cannot use onTestFinished() outside of the test runner. Run "bun test" to run tests.') {
      throw error;
    }
  }
  ownedTmuxSessions.add(owned);
  if (cleanupHooksInstalled) return;
  cleanupHooksInstalled = true;
  const cleanup = () => {
    for (const session of ownedTmuxSessions) cleanupOwnedTmuxSession(session);
    for (const [key, target] of trackedDaemons) {
      stopTrackedDaemon(target);
      trackedDaemons.delete(key);
    }
  };
  process.on("exit", cleanup);
  // SIGKILL cannot run these hooks. An external runner must use its own scoped
  // finally cleanup for that case; this harness does not launch a watchdog.
  // Run first so an existing once-handler is still observable before it is
  // dispatched. Our own once-listener is already removed inside this callback.
  // Callers with signal handlers retain ownership of their async finalizers.
  process.prependOnceListener("SIGINT", () => {
    const callerOwnsSignal = process.listenerCount("SIGINT") > 0;
    cleanup();
    if (!callerOwnsSignal) process.exit(130);
  });
  process.prependOnceListener("SIGTERM", () => {
    const callerOwnsSignal = process.listenerCount("SIGTERM") > 0;
    cleanup();
    if (!callerOwnsSignal) process.exit(143);
  });
}

/** Configured provider id and model the fake Chat Completions server answers for. */
export const FAKE_PROVIDER_ID = "fake";
export const FAKE_PROVIDER_MODEL = "openai/gpt-5";
export const FAKE_PROVIDER_KEY = "fake-provider-key";
const TMUX_CAPTURE_MAX_BUFFER = 32 * 1024 * 1024;
const TMUX_HEX_CHUNK_BYTES = 256;
// Every visible composer row leads with the quiet `│` rail; `│↑` marks rows
// hidden above the visible input window.
const COMPOSER_LINE = /^[ \t]*│(?:[ \t↑]|$)/;

export function canonicalSubagentIdForStore(childId: string): string {
  const match = /^(\d+)-(\d{6})-([0-9a-f]{16})$/.exec(childId);
  return match ? `${match[1]}-${match[1]}${match[2]}-${match[3]}` : childId;
}

export function terminalFixtureShell(): string {
  for (const path of ["/bin/zsh", "/bin/bash"]) {
    if (existsSync(path)) return path;
  }
  throw new Error("terminal fixtures require Bash or zsh");
}

const TMUX_RAW_PASTE_FLAGS = (() => {
  try {
    const version = execFileSync("tmux", ["-V"], { encoding: "utf8" })
      .trim()
      .match(/^tmux (\d+)\.(\d+)/);
    if (!version) return [] as const;
    const major = Number(version[1]);
    const minor = Number(version[2]);
    return major > 3 || (major === 3 && minor >= 7) ? (["-S"] as const) : [];
  } catch {
    return [] as const;
  }
})();

export function tmuxRawPasteFlags(): readonly string[] {
  return TMUX_RAW_PASTE_FLAGS;
}

export function paneExitMatches(
  pane: { dead: boolean; status: number | null },
  expectedStatus: number,
): boolean {
  return pane.dead && pane.status === expectedStatus;
}

export function isVolatileTokenStatusRow(line: string): boolean {
  return /^\s*(?:\d+s|\d+m \d+s|\d+h \d{2}m) {2}\d+(?:\.\d+)?k? tokens out(?: {2}~?\d+(?:\.\d+)?k? from you)?(?: {2}\d+(?:\.\d+)?k? cache read)?(?: {2}\d+(?:\.\d+)?k? cache write)?$/.test(
    line,
  );
}

export function parseSingleChildPid(output: string, parentPid: number): number {
  const lines = output.trim().length === 0 ? [] : output.trim().split(/\s+/);
  if (lines.length !== 1) {
    throw new Error(
      `tmux pane process ${parentPid} has ${lines.length} direct children`,
    );
  }
  const pid = Number.parseInt(lines[0]!, 10);
  if (!Number.isSafeInteger(pid) || pid <= 0) {
    throw new Error(`invalid child PID for tmux pane process ${parentPid}`);
  }
  return pid;
}

export function buildObservedCommand(
  command: string,
  stderrPath: string | undefined,
  exitStatusPath: string,
): string {
  const childCommand = stderrPath
    ? `/bin/sh -c ${shellQuote(`exec ${command} 2>${shellQuote(stderrPath)}`)}`
    : command;
  const observer = `/bin/sh -c ${shellQuote([
    childCommand,
    "status=$?",
    `printf '%s\\n' \"$status\" > ${shellQuote(exitStatusPath)}`,
    'exit "$status"',
  ].join("; "))}`;
  return stderrPath ? `${observer} 2>/dev/null` : observer;
}

/** Debug switches for a reirin invocation. Shell commands must quote each argument. */
export function debugArgs(options: {
  logLevel?: string;
  logScopes?: string | readonly string[];
  logStderr?: boolean;
  telemetryLog?: string;
  record?: string;
  recordInput?: boolean;
  debugRecord?: boolean;
  debugRecordSilentBanner?: boolean;
  syncUpdates?: "on" | "off";
  bench?: boolean;
} = {}): string[] {
  const args: string[] = [];
  if (options.logLevel) args.push("--log-level", options.logLevel);
  if (options.logScopes !== undefined) {
    const scopes = typeof options.logScopes === "string" ? options.logScopes : options.logScopes.join(",");
    args.push("--log-scopes", scopes);
  }
  if (options.logStderr) args.push("--log-stderr");
  if (options.telemetryLog) args.push("--telemetry-log", options.telemetryLog);
  if (options.record) args.push("--record", options.record);
  if (options.recordInput) args.push("--record-input");
  if (options.debugRecord) args.push("--debug-record");
  if (options.debugRecordSilentBanner) args.push("--debug-record-silent-banner");
  if (options.syncUpdates) args.push("--sync-updates", options.syncUpdates);
  if (options.bench) args.push("--bench");
  return args;
}

export function isComposerLine(line: string): boolean {
  return COMPOSER_LINE.test(line);
}

export function isEmptyComposerLine(line: string): boolean {
  return isComposerLine(line) && line.trim().length === 1;
}

export function composerContains(pane: string, text: string): boolean {
  return pane.split("\n").some((line) => isComposerLine(line) && line.includes(text));
}

export function hasEmptyComposer(pane: string): boolean {
  return pane.split("\n").some(isEmptyComposerLine);
}

/** Recognize the pinned viewer header and its locale-matched navigation hint. */
export function isFullTranscriptOpen(pane: string): boolean {
  const lines = pane.split("\n");
  const header = lines.find((line) => line.trim().length > 0)?.trimStart();
  if (!header) return false;
  const locales = [
    {
      header: /^(?:Transcript|Agent|Turn \d+)(?: {2}|$)/,
      hint: /(?:^| {2,})esc (?:close|back)(?: {2,}|$)/,
    },
    {
      header: /^(?:完整记录|智能体|轮次 \d+)(?: {2}|$)/,
      hint: /(?:^| {2,})esc (?:关闭|返回)(?: {2,}|$)/,
    },
    {
      header: /^(?:全記録|エージェント|ターン \d+)(?: {2}|$)/,
      hint: /(?:^| {2,})esc (?:閉じる|戻る)(?: {2,}|$)/,
    },
  ];
  return locales.some((locale) =>
    locale.header.test(header) && lines.some((line) => locale.hint.test(line.trim())),
  );
}

/**
 * AI-SDK-style stream part used to script fake provider responses
 * (`text-delta`, `reasoning-delta`, `tool-input-start|delta|end`,
 * `tool-call`, `finish`, `error`, `response-metadata`). Parts are translated
 * to OpenAI Chat Completions SSE chunks, the wire protocol of the configured
 * `fake` provider.
 */
type FakeStreamPart = {
  type: string;
  id?: string;
  delta?: string;
  text?: string;
  modelId?: string;
  toolCallId?: string;
  toolName?: string;
  input?: unknown;
  finishReason?: { unified?: string; raw?: string } | string;
  usage?: {
    inputTokens?: { total?: number; cacheRead?: number; cacheWrite?: number } | number;
    outputTokens?: { total?: number } | number;
  };
  error?: unknown;
  [key: string]: unknown;
};

const WIRE_FINISH_REASON: Record<string, string> = {
  "tool-calls": "tool_calls",
  "content-filter": "content_filter",
};

function tokenTotal(value: { total?: number } | number | undefined): number | undefined {
  return typeof value === "number" ? value : value?.total;
}

export function chatCompletionChunks(events: object[]): object[] {
  // Callers script parts as plain object literals.
  const parts = events as FakeStreamPart[];
  let id = "chatcmpl-fake";
  let model: string | undefined;
  for (const part of parts) {
    if (part.type !== "response-metadata") continue;
    if (typeof part.id === "string") id = part.id;
    if (typeof part.modelId === "string") model = part.modelId;
  }
  const envelope = (fields: Record<string, unknown>) =>
    model === undefined ? { id, ...fields } : { id, model, ...fields };
  const chunk = (delta: Record<string, unknown>, finishReason: string | null = null) =>
    envelope({ choices: [{ index: 0, delta, finish_reason: finishReason }] });
  const toolIndexes = new Map<string, number>();
  const streamedTools = new Set<string>();
  const toolIndex = (toolCallId: string) => {
    let index = toolIndexes.get(toolCallId);
    if (index === undefined) {
      index = toolIndexes.size;
      toolIndexes.set(toolCallId, index);
    }
    return index;
  };
  const chunks: object[] = [];
  for (const part of parts) {
    switch (part.type) {
      case "text-delta":
        chunks.push(chunk({ content: part.delta ?? part.text ?? "" }));
        break;
      case "reasoning-delta":
        chunks.push(chunk({ reasoning_content: part.delta ?? part.text ?? "" }));
        break;
      case "tool-input-start": {
        const toolCallId = String(part.id ?? part.toolCallId);
        streamedTools.add(toolCallId);
        chunks.push(chunk({ tool_calls: [{
          index: toolIndex(toolCallId),
          id: toolCallId,
          type: "function",
          function: { name: part.toolName, arguments: "" },
        }] }));
        break;
      }
      case "tool-input-delta": {
        const toolCallId = String(part.id ?? part.toolCallId);
        chunks.push(chunk({ tool_calls: [{
          index: toolIndex(toolCallId),
          function: { arguments: part.delta ?? "" },
        }] }));
        break;
      }
      case "tool-call": {
        const toolCallId = String(part.toolCallId);
        // A final tool-call part after streamed input only confirms it.
        if (streamedTools.has(toolCallId)) break;
        chunks.push(chunk({ tool_calls: [{
          index: toolIndex(toolCallId),
          id: toolCallId,
          type: "function",
          function: {
            name: part.toolName,
            arguments: typeof part.input === "string" ? part.input : JSON.stringify(part.input ?? {}),
          },
        }] }));
        break;
      }
      case "finish": {
        const reason = typeof part.finishReason === "string"
          ? part.finishReason
          : part.finishReason?.unified ?? "stop";
        chunks.push(chunk({}, WIRE_FINISH_REASON[reason] ?? reason));
        if (part.usage) {
          const input = tokenTotal(part.usage.inputTokens);
          const output = tokenTotal(part.usage.outputTokens);
          const usage: Record<string, number | Record<string, number>> = {};
          if (input !== undefined) usage.prompt_tokens = input;
          if (output !== undefined) usage.completion_tokens = output;
          if (input !== undefined && output !== undefined) usage.total_tokens = input + output;
          if (typeof part.usage.inputTokens === "object") {
            const { cacheRead, cacheWrite } = part.usage.inputTokens;
            if (cacheRead !== undefined || cacheWrite !== undefined) {
              const details: Record<string, number> = {};
              if (cacheRead !== undefined) details.cached_tokens = cacheRead;
              if (cacheWrite !== undefined) details.cache_write_tokens = cacheWrite;
              usage.prompt_tokens_details = details;
            }
          }
          chunks.push(envelope({ choices: [], usage }));
        }
        break;
      }
      case "error":
        chunks.push({ error: part.error ?? { message: "provider error" } });
        break;
      default:
        // text-start/end, reasoning-start/end, tool-input-end and
        // response-metadata carry no Chat Completions chunk.
        break;
    }
  }
  return chunks;
}

export function chatCompletionSseText(events: object[]): string {
  return chatCompletionChunks(events)
    .map((chunk) => `data: ${JSON.stringify(chunk)}\n\n`)
    .join("");
}

export function fakeProviderSse(events: object[]) {
  return new Response(`${chatCompletionSseText(events)}data: [DONE]\n\n`, {
    headers: { "content-type": "text/event-stream" },
  });
}

export function fakeProviderToolCall(
  id: string,
  name: string,
  input: object,
) {
  return fakeProviderSse([
    {
      type: "tool-call",
      toolCallId: id,
      toolName: name,
      input,
    },
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

export function fakeShellRun(
  id: string,
  command: string,
  options: Record<string, unknown> = {},
) {
  return fakeProviderToolCall(id, "shell", {
    yield_time_ms: 30_000,
    ...options,
    command,
  });
}

export function fakeProviderPermissionDecision(
  decision: "clear" | "caution" = "clear",
  toolCallId = "permission_decision_1",
  rationale = "test fixture",
) {
  return fakeProviderToolCall(toolCallId, "permission_decision", {
    decision,
    rationale,
  });
}

export function fakeProviderSerializedToolCall(
  id: string,
  name: string,
  input: string,
  assistantText?: string,
) {
  return fakeProviderSse([
    ...(assistantText
      ? [{ type: "text-delta", id: "answer_1", delta: assistantText }]
      : []),
    {
      type: "tool-call",
      toolCallId: id,
      toolName: name,
      input,
    },
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

const FINAL_TEXT_FINISH: FakeStreamPart = {
  type: "finish",
  finishReason: { unified: "stop", raw: "stop" },
  usage: {
    inputTokens: { total: 3 },
    outputTokens: { total: 5 },
  },
};

export function fakeProviderFinalText(text: string) {
  return fakeProviderSse([
    { type: "text-delta", id: "answer_1", delta: text },
    FINAL_TEXT_FINISH,
  ]);
}

export function heldFakeProviderFinalText() {
  const encoder = new TextEncoder();
  let controller: ReadableStreamDefaultController<Uint8Array> | undefined;
  let closed = false;
  let timer: ReturnType<typeof setInterval> | undefined;
  let response: Response | undefined;
  let pendingText: string | undefined;

  const stopTimer = () => {
    if (timer) clearInterval(timer);
    timer = undefined;
  };
  const close = () => {
    if (closed) return;
    closed = true;
    stopTimer();
    controller?.close();
  };
  const finish = (text: string) => {
    if (closed) return;
    if (!controller) {
      pendingText = text;
      return;
    }
    stopTimer();
    controller.enqueue(encoder.encode(
      chatCompletionSseText([
        { type: "text-delta", id: "answer_1", delta: text },
        FINAL_TEXT_FINISH,
      ]) + "data: [DONE]\n\n",
    ));
    close();
  };
  const createResponse = () => new Response(
    new ReadableStream<Uint8Array>({
      start(value) {
        controller = value;
        if (closed) {
          value.close();
          return;
        }
        const keepAlive = () => {
          if (!closed) value.enqueue(encoder.encode(": hold-response\n\n"));
        };
        keepAlive();
        timer = setInterval(keepAlive, 50);
        if (pendingText !== undefined) finish(pendingText);
      },
      cancel() {
        closed = true;
        stopTimer();
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
  return {
    get response() {
      response ??= createResponse();
      return response;
    },
    release: finish,
    dispose: close,
  };
}

/**
 * Final reply streamed as one text delta per chunk with `delayMs` between
 * deltas, so incremental reply rendering stays observable mid-stream.
 */
export function delayedFakeProviderFinalText(chunks: readonly string[], delayMs: number): Response {
  if (!Number.isInteger(delayMs) || delayMs < 0) {
    throw new Error(`delayMs must be a non-negative integer, got ${delayMs}`);
  }
  const encoder = new TextEncoder();
  let cancelled = false;
  return new Response(
    new ReadableStream<Uint8Array>({
      async start(controller) {
        for (const [index, delta] of chunks.entries()) {
          if (index > 0) await sleep(delayMs);
          if (cancelled) return;
          controller.enqueue(encoder.encode(chatCompletionSseText([{ type: "text-delta", id: "answer_1", delta }])));
        }
        if (cancelled) return;
        controller.enqueue(encoder.encode(`${chatCompletionSseText([FINAL_TEXT_FINISH])}data: [DONE]\n\n`));
        controller.close();
      },
      cancel() {
        cancelled = true;
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

export type FakeProviderResponse =
  | Response
  | ((body: string) => Response | Promise<Response>);

/** Declared as `model_metadata` of the configured fake provider. */
export type FakeProviderModel = {
  id: string;
  context_window?: number;
  max_output_tokens?: number;
  supports_tool_use?: boolean;
  supports_vision?: boolean;
  /** Declared effort levels; omitted falls back to the provider's defaults, `[]` advertises none. */
  reasoning_efforts?: string[];
};

export type FakeProviderOptions = {
  /** Model catalog of the configured provider; defaults to FAKE_PROVIDER_MODEL with tool use. */
  models?: FakeProviderModel[];
  /** Serve GET /v1/models from these ids; disabled by default to retain strict endpoint fixtures. */
  serveModelCatalog?: boolean;
  classifierDecision?: "clear" | "caution";
  classifierResponses?: FakeProviderResponse[];
  titleResponses?: FakeProviderResponse[];
  /** Checklist side call replies; default remains a finish-only stream. */
  plannerResponse?: (body: string) => Response | Promise<Response>;
  /** Draft-completion side call replies; default is a finish-only stream (no completion). */
  completionResponses?: FakeProviderResponse[];
  /** Extra fields for the `providers.fake` definition (e.g. reviewer_model, tool_choice_mode). */
  definition?: Record<string, unknown>;
};

// Session title generation calls carry this instruction regardless of the
// provider protocol. Fake servers route them to their own channel so they
// never consume queued completion responses; the default is a finish-only
// stream so the call completes without text deltas and without a usable
// title, leaving the locally derived title in place.
export const TITLE_GENERATION_MARKER = "Generate a short title";

function fakeProviderTitleDefault() {
  return fakeProviderSse([{
    type: "finish",
    finishReason: { unified: "stop", raw: "stop" },
    usage: { inputTokens: { total: 2 }, outputTokens: { total: 0 } },
  }]);
}

// Progress planner checklist calls start concurrently with the agent's first
// model request. Fake servers answer them on their own channel so they never
// race the agent for queued completion responses; the finish-only reply
// yields no checklist, which the planner treats as unavailable.
export const PROGRESS_PLANNER_MARKER = "Maintain a coarse dependency checklist.";

// Ctrl+R next-prompt predictions run only when the user asks for one. Fake
// servers answer them on their own channel; the default finish-only reply
// yields no prediction.
export const PROMPT_COMPLETION_MARKER = "You predict the next message the user sends to a coding agent";

export type FakeProviderRequest = { body: string; headers: Headers; path: string };

type FakeProviderModelCatalogRequest = FakeProviderRequest & { method: string };

/** Chat Completions request message as sent to the fake provider. */
export type ChatCompletionsMessage = {
  role: string;
  content: unknown;
  tool_calls?: Array<{ id: string; type: string; function: { name: string; arguments: string } }>;
  tool_call_id?: string;
  [key: string]: unknown;
};

/** JSON Schema object as advertised in `tools[].function.parameters`. */
export type ChatToolParameters = {
  type?: string;
  properties?: Record<string, { type?: string; description?: string; [key: string]: unknown }>;
  required?: string[];
  additionalProperties?: boolean;
  [key: string]: unknown;
};

/** Parsed Chat Completions request body sent to the fake provider. */
export type ChatCompletionsRequest = {
  model: string;
  stream?: boolean;
  messages: ChatCompletionsMessage[];
  tools?: Array<{
    type: string;
    function: { name: string; description?: string; parameters: ChatToolParameters };
  }>;
  tool_choice?: unknown;
  parallel_tool_calls?: boolean;
  max_tokens?: number;
  reasoning_effort?: string;
  [key: string]: unknown;
};

export function parseChatRequest(body: string): ChatCompletionsRequest {
  // Request bodies come from reirin's own Chat Completions codec.
  return JSON.parse(body) as ChatCompletionsRequest;
}

/** Concatenated text of a Chat Completions message `content` (string or parts). */
export function chatContentText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .map((part: unknown) =>
      part && typeof part === "object" && "text" in part && typeof part.text === "string"
        ? part.text
        : ""
    )
    .join("");
}

/** User-typed text of a submitted message, without the host-attached `<turn_context .../>` or legacy `<reirin-turn-context>` block. */
export function stripTurnContext(text: string): string {
  return text
    .replace(/^<turn_context\b[^>]*\/>(?:\n<runtime notice="stale_shell_handles">[\s\S]*?<\/runtime>)?\n\n/, "")
    .replace(/\n\n<reirin-turn-context>[\s\S]*<\/reirin-turn-context>$/, "");
}

export type ParsedShellXml = {
  attrs: Record<string, string>;
  body: string;
  state: string;
  exit_code: number | null;
  session_id?: string;
  id?: string;
  truncated: boolean;
  failed: boolean;
};

/** Strictly parse a pure-XML `<shell ...>\n...\n</shell>` tool result envelope. */
export function parseShellXml(text: string): ParsedShellXml {
  const match = /^<shell([^>]*)>\n([\s\S]*?)\n<\/shell>$/.exec(text);
  if (!match) {
    throw new Error(`Expected <shell ...> XML envelope, got: ${text.slice(0, 300)}`);
  }
  const attrs: Record<string, string> = {};
  for (const attr of match[1]!.matchAll(/\s+([a-z_]+)="([^"]*)"/g)) {
    attrs[attr[1]!] = attr[2]!;
  }
  return {
    attrs,
    body: match[2]!,
    state: attrs.state ?? "completed",
    exit_code: attrs.exit_code !== undefined ? Number(attrs.exit_code) : null,
    session_id: attrs.session_id,
    id: attrs.id,
    truncated: attrs.truncated === "true",
    failed: attrs.status === "failed",
  };
}

/** Whether a user-role message is a host-generated context/reminder note. */
export function isHostReminderMessage(message: ChatCompletionsMessage): boolean {
  return message.role === "user" && chatContentText(message.content).startsWith("<system-reminder>");
}

/**
 * Last request message that is not a host `<system-reminder>` note. Runtime-context updates, such as the
 * durable subagent registry snapshot, follow the tool result whose effect they report.
 */
export function lastNonReminderMessage(messages: readonly ChatCompletionsMessage[]): ChatCompletionsMessage | undefined {
  return messages.findLast((message) => !isHostReminderMessage(message));
}

/** Latest actual user prompt, excluding host reminders and appended turn context. */
export function lastUserPrompt(body: string | ChatCompletionsRequest): string {
  const request = typeof body === "string" ? parseChatRequest(body) : body;
  const message = request.messages.findLast((candidate) =>
    candidate.role === "user" && !isHostReminderMessage(candidate)
  );
  return stripTurnContext(chatContentText(message?.content));
}

/** Collapse terminal row wrapping and other whitespace for prose-only assertions. */
export function paneTextUnwrapped(pane: string): string {
  return pane.replace(/\s+/g, " ").trim();
}

/** Advertised tool names of a Chat Completions request body. */
export function chatToolNames(body: string | ChatCompletionsRequest): string[] {
  const request = typeof body === "string" ? parseChatRequest(body) : body;
  return (request.tools ?? []).map((tool) => tool.function.name);
}

export interface FakeProviderDefinitionSource {
  providerDefinition(): Record<string, unknown>;
}

/**
 * Settings fragment that configures and selects the fake provider, for tests
 * that write their own settings.json: `{ providers: { fake }, model }`.
 */
export function fakeProviderSettings(provider: FakeProviderDefinitionSource) {
  return {
    providers: { [FAKE_PROVIDER_ID]: provider.providerDefinition() },
    model: `${FAKE_PROVIDER_ID}/${FAKE_PROVIDER_MODEL}`,
  };
}

/**
 * Merges the configured `fake` provider into `HOME/.reirin/settings.json`
 * (preserving other settings) and selects `fake/<FAKE_PROVIDER_MODEL>` unless
 * the file already names a model. `extra` fields are merged last at top level.
 * Keyed fake providers also get a private credential; anonymous providers do not.
 */
export function writeFakeProviderSettings(
  home: string,
  provider: FakeProviderDefinitionSource,
  extra: Record<string, unknown> = {},
): string {
  const dir = join(home, ".reirin");
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const path = join(dir, "settings.json");
  const existing = existsSync(path) ? readFileSync(path, "utf8").trim() : "";
  const settings: Record<string, unknown> = existing.length === 0 ? {} : JSON.parse(existing);
  const providers = typeof settings.providers === "object" && settings.providers !== null
    ? settings.providers
    : {};
  settings.providers = { ...providers, [FAKE_PROVIDER_ID]: provider.providerDefinition() };
  if (settings.model === undefined) settings.model = `${FAKE_PROVIDER_ID}/${FAKE_PROVIDER_MODEL}`;
  Object.assign(settings, extra);
  writeFileSync(path, `${JSON.stringify(settings, null, 2)}\n`, { mode: 0o600 });
  const definitions = settings.providers as Record<string, { auth?: { type?: string } }> | null;
  const authType = definitions?.[FAKE_PROVIDER_ID]?.auth?.type;
  if (authType === "bearer" || authType === "x-api-key") {
    writeTestCredentials(home, { providers: { [FAKE_PROVIDER_ID]: { api_key: FAKE_PROVIDER_KEY } } });
  }
  return path;
}

/**
 * Env for a reirin process that talks to `provider`: writes settings and
 * any needed fake credential to the fixture HOME. Returns only HOME.
 */
export function fakeProviderEnv(
  home: string,
  provider: FakeProviderDefinitionSource,
  extraSettings: Record<string, unknown> = {},
): Record<string, string> {
  writeFakeProviderSettings(home, provider, extraSettings);
  return { HOME: home };
}

export interface FakeProvider extends FakeProviderDefinitionSource {
  /** `base_url` of the configured provider (ends in `/v1`). */
  baseUrl: string;
  chatUrl: string;
  /** Agent completion requests (excludes classifier and title side calls). */
  requests: FakeProviderRequest[];
  classifierRequests: FakeProviderRequest[];
  titleRequests: FakeProviderRequest[];
  plannerRequests: FakeProviderRequest[];
  completionRequests: FakeProviderRequest[];
  /** Requests served by the opt-in GET /v1/models endpoint. */
  modelCatalogRequests: FakeProviderModelCatalogRequest[];
  /** Requests to endpoints not served by this fixture. */
  unexpectedRequests: Array<{ method: string; path: string }>;
  requestCount(): number;
  /** Writes the fake provider's settings and credentials, then returns its HOME. */
  env(home: string, extraSettings?: Record<string, unknown>): Record<string, string>;
  stop(): void;
}

function serveFakeProvider(
  nextCompletion: (body: string) => Response | Promise<Response>,
  options: FakeProviderOptions,
): FakeProvider {
  const requests: FakeProviderRequest[] = [];
  const classifierRequests: FakeProviderRequest[] = [];
  const classifierResponses = [...(options.classifierResponses ?? [])];
  const titleRequests: FakeProviderRequest[] = [];
  const titleResponses = [...(options.titleResponses ?? [])];
  const plannerRequests: FakeProviderRequest[] = [];
  const completionRequests: FakeProviderRequest[] = [];
  const completionResponses = [...(options.completionResponses ?? [])];
  const modelCatalogRequests: FakeProviderModelCatalogRequest[] = [];
  const unexpectedRequests: Array<{ method: string; path: string }> = [];
  const models = options.models ?? [{ id: FAKE_PROVIDER_MODEL }];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(req) {
      const path = new URL(req.url).pathname;
      if (options.serveModelCatalog && req.method === "GET" && path === "/v1/models") {
        modelCatalogRequests.push({ method: req.method, path, headers: new Headers(req.headers), body: await req.text() });
        return Response.json({ data: models.map((model) => ({ id: model.id })) });
      }
      if (req.method !== "POST" || path !== "/v1/chat/completions") {
        unexpectedRequests.push({ method: req.method, path });
        return new Response("not found", { status: 404 });
      }
      const body = await req.text();
      const headers = new Headers(req.headers);
      if (body.includes("\"permission_decision\"")) {
        classifierRequests.push({ body, headers, path });
        const next = classifierResponses.shift();
        if (next) return typeof next === "function" ? await next(body) : next;
        return fakeProviderPermissionDecision(options.classifierDecision ?? "clear");
      }
      if (body.includes(TITLE_GENERATION_MARKER)) {
        titleRequests.push({ body, headers, path });
        const next = titleResponses.shift();
        if (next) return typeof next === "function" ? await next(body) : next;
        return fakeProviderTitleDefault();
      }
      if (body.includes(PROGRESS_PLANNER_MARKER)) {
        plannerRequests.push({ body, headers, path });
        return options.plannerResponse ? await options.plannerResponse(body) : fakeProviderTitleDefault();
      }
      if (body.includes(PROMPT_COMPLETION_MARKER)) {
        completionRequests.push({ body, headers, path });
        const next = completionResponses.shift();
        if (next) return typeof next === "function" ? await next(body) : next;
        return fakeProviderTitleDefault();
      }
      requests.push({ body, headers, path });
      return nextCompletion(body);
    },
  });
  const baseUrl = `http://127.0.0.1:${server.port}/v1`;
  const provider: FakeProvider = {
    baseUrl,
    chatUrl: `${baseUrl}/chat/completions`,
    requests,
    classifierRequests,
    titleRequests,
    plannerRequests,
    completionRequests,
    modelCatalogRequests,
    unexpectedRequests,
    requestCount: () => requests.length,
    providerDefinition: () => ({
      protocol: "openai-chat-completions",
      base_url: baseUrl,
      auth: { type: "bearer" },
      model_metadata: Object.fromEntries(models.map((model) => [model.id, {
        context_window: model.context_window ?? 200_000,
        max_output_tokens: model.max_output_tokens ?? 8_192,
        supports_tool_use: model.supports_tool_use ?? true,
        ...(model.supports_vision === undefined ? {} : { supports_vision: model.supports_vision }),
        ...(model.reasoning_efforts === undefined ? {} : { reasoning_efforts: model.reasoning_efforts }),
      }])),
      ...(options.definition ?? {}),
    }),
    env: (home, extraSettings = {}) => fakeProviderEnv(home, provider, extraSettings),
    stop: () => server.stop(true),
  };
  return provider;
}

export function startFakeProvider(
  responses: FakeProviderResponse[],
  options: FakeProviderOptions = {},
): FakeProvider {
  return serveFakeProvider(async (body) => {
    const next = responses.shift();
    if (!next) {
      return new Response("unexpected request", { status: 500 });
    }
    return typeof next === "function" ? await next(body) : next;
  }, options);
}

// Same server and classifier handling as startFakeProvider, but every
// completion request is answered by the supplied callback instead of a
// finite queue.
export function startDynamicFakeProvider(
  response: (body: string) => Response | Promise<Response>,
  options: FakeProviderOptions = {},
): FakeProvider {
  return serveFakeProvider(response, options);
}

export class TmuxSession {
  readonly name: string;
  private readonly socketName?: string;
  private readonly exitStatusPath: string;
  private readonly owned: OwnedTmuxSession;
  // An empty capture is indistinguishable from a blank pane; timeouts report why.
  private lastCaptureError: string | null = null;

  private constructor(
    name: string,
    exitStatusPath: string,
    env: NodeJS.ProcessEnv,
    socketName?: string,
    daemon?: DaemonTarget,
  ) {
    this.name = name;
    this.exitStatusPath = exitStatusPath;
    this.socketName = socketName;
    this.owned = {
      names: [name],
      prefix: socketName ? ["-L", socketName] : [],
      env,
      exitStatusPath,
      daemon,
    };
    registerOwnedTmuxSession(this.owned);
  }

  static async create(opts?: {
    cmd?: string;
    cwd?: string;
    env?: Record<string, string | undefined>;
    /** Disable for tests that require an absent, unsafe, or untouched profile. */
    prepareHome?: boolean;
    width?: number;
    height?: number;
    stderrPath?: string;
    remainOnExit?: boolean;
    minimumHistoryLines?: number;
    startupWaitMs?: number;
    isolated?: boolean;
    socketName?: string;
  }): Promise<TmuxSession> {
    const {
      cmd = shellQuote(REIRIN_BIN),
      cwd = REPO_ROOT,
      env: requestedEnv = {},
      prepareHome = true,
      width = 120,
      height = 40,
      stderrPath,
      remainOnExit = false,
      minimumHistoryLines,
      startupWaitMs = 1000,
      isolated = false,
      socketName,
    } = opts ?? {};

    if (
      minimumHistoryLines !== undefined &&
      (!Number.isInteger(minimumHistoryLines) || minimumHistoryLines < 0)
    ) {
      throw new Error(
        `minimumHistoryLines must be a non-negative integer, got ${minimumHistoryLines}`,
      );
    }
    // Never write fixtures to the runner's own profile.
    if (prepareHome && requestedEnv.HOME && requestedEnv.HOME !== process.env.HOME) prepareTestHome(requestedEnv.HOME);

    // A session that names no HOME gets the prepared test HOME, never the runner's profile.
    const env: Record<string, string | undefined> = {
      ...(Object.hasOwn(requestedEnv, "HOME") ? {} : { HOME: defaultTestHome() }),
      ...requestedEnv,
    };

    const sequence = ++sessionCounter;
    const name = `reirin-test-${process.pid}-${sequence}-${randomUUID()}`;
    const resolvedSocketName = socketName ?? (isolated
      ? `reirin-e2e-${process.pid}-${sequence}-${Date.now()}`
      : undefined);
    const startGate = `${name}-start`;
    const exitStatusPath = join(tmpdir(), `${name}.exit-status`);
    rmSync(exitStatusPath, { force: true });

    const unsetArgs = Object.entries(env).flatMap(([key, value]) =>
      value === undefined ? ["-u", shellQuote(key)] : []
    );
    const assignmentArgs = Object.entries(env).flatMap(([key, value]) =>
      value === undefined ? [] : [shellQuote(`${key}=${value}`)]
    );
    const languageArgs: string[] = [];
    const localeEnv: Record<string, string | undefined> = {};
    withTestLocale(localeEnv, env);
    if (localeEnv.LC_ALL !== undefined) languageArgs.push(shellQuote(`LC_ALL=${localeEnv.LC_ALL}`));
    const envArgs = [
      ...unsetArgs,
      ...languageArgs,
      ...assignmentArgs,
    ];
    const envStr = envArgs.length > 0 ? `/usr/bin/env ${envArgs.join(" ")}` : "";
    const command = [envStr, cmd].filter(Boolean).join(" ");
    const observedCmd = buildObservedCommand(
      command,
      stderrPath,
      exitStatusPath,
    );
    const processEnv = { ...process.env };

    const daemonHome = typeof env.HOME === "string" && env.HOME.length > 0 && env.HOME !== process.env.HOME
      ? env.HOME
      : undefined;
    const daemonXdg = Object.hasOwn(env, "XDG_RUNTIME_DIR") ? env.XDG_RUNTIME_DIR : process.env.XDG_RUNTIME_DIR;
    const daemonTarget: DaemonTarget | undefined = daemonHome
      ? { home: daemonHome, xdgRuntimeDir: daemonXdg }
      : undefined;

    // Register before the first tmux invocation, not after create returns: a
    // client can report failure after the server already created its session.
    const session = new TmuxSession(name, exitStatusPath, processEnv, resolvedSocketName, daemonTarget);

    const gatedLaunch = remainOnExit || minimumHistoryLines !== undefined;
    // This control-only client must not depend on the pane's terminfo being
    // installed. Scope TERM to wait-for; the application keeps the pane's TERM.
    const tmuxCommand = gatedLaunch
      ? `TERM=dumb tmux wait-for ${shellQuote(startGate)} && exec ${observedCmd}`
      : observedCmd;
    const tmuxPrefix = resolvedSocketName ? ["-L", resolvedSocketName] : [];
    const setupSessionName = `${name}-setup`;
    let serverHistoryLines: number | undefined;
    if (minimumHistoryLines !== undefined) {
      session.owned.names.push(setupSessionName);
      try {
        execFileSync(
          "tmux",
          [
            ...tmuxPrefix,
            "new-session",
            "-d",
            "-s",
            setupSessionName,
            "sleep 60",
          ],
          { env: processEnv, stdio: "pipe" },
        );
        const value = execFileSync(
          "tmux",
          [
            ...tmuxPrefix,
            "show-options",
            "-gv",
            "history-limit",
          ],
          { encoding: "utf8", env: processEnv, stdio: ["ignore", "pipe", "pipe"] },
        ).trim();
        const parsed = Number.parseInt(value, 10);
        if (!Number.isSafeInteger(parsed) || parsed < 0) {
          throw new Error(`invalid tmux history limit: ${JSON.stringify(value)}`);
        }
        serverHistoryLines = parsed;
      } catch (err) {
        await session.kill();
        throw err;
      }
    }
    const launchPrefix = minimumHistoryLines === undefined
      ? tmuxPrefix
      : [
        ...tmuxPrefix,
        "set-option",
        "-g",
        "history-limit",
        String(Math.max(serverHistoryLines!, minimumHistoryLines)),
        ";",
      ];
    const launchSuffix = minimumHistoryLines === undefined
      ? []
      : [
        ";",
        "set-option",
        "-w",
        "-t",
        `${name}:0`,
        "history-limit",
        String(Math.max(serverHistoryLines!, minimumHistoryLines)),
        ";",
        "set-option",
        "-g",
        "history-limit",
        String(serverHistoryLines!),
        ";",
        "kill-session",
        "-t",
        setupSessionName,
      ];
    try {
      execFileSync(
        "tmux",
        [
          ...launchPrefix,
          "new-session",
          "-d",
          "-s",
          name,
          "-x",
          String(width),
          "-y",
          String(height),
          tmuxCommand,
          ...launchSuffix,
        ],
        { cwd, stdio: "pipe", env: processEnv },
      );
    } catch (err) {
      if (minimumHistoryLines !== undefined) {
        try {
          execFileSync(
            "tmux",
            [
              ...tmuxPrefix,
              "set-option",
              "-g",
              "history-limit",
              String(serverHistoryLines!),
            ],
            { stdio: "pipe", env: processEnv },
          );
        } catch {}
        await session.kill();
        if (String(err).includes("value is")) {
          throw new Error(
            `tmux history limit ${serverHistoryLines} is below required minimum ${minimumHistoryLines}`,
            { cause: err },
          );
        }
      }
      await session.kill();
      throw err;
    }
    try {
      if (remainOnExit) {
        execFileSync(
          "tmux",
          [...tmuxPrefix, "set-option", "-w", "-t", `${name}:0`, "remain-on-exit", "on"],
          { stdio: "pipe" },
        );
        const value = execFileSync(
          "tmux",
          [...tmuxPrefix, "show-options", "-w", "-v", "-t", `${name}:0`, "remain-on-exit"],
          { stdio: "pipe", encoding: "utf-8" },
        ).trim();
        if (value !== "on") {
          throw new Error(
            `tmux remain-on-exit verification failed for ${name}: ${JSON.stringify(value)}`,
          );
        }
      }

      if (minimumHistoryLines !== undefined) {
        const inherited = session.historyLimit();
        if (inherited < minimumHistoryLines) {
          throw new Error(
            `tmux history limit ${inherited} is below required minimum ${minimumHistoryLines}`,
          );
        }
      }

      if (gatedLaunch) {
        execFileSync("tmux", [...tmuxPrefix, "wait-for", "-S", startGate], {
          stdio: "pipe",
        });
      }
      await sleep(startupWaitMs);
      return session;
    } catch (err) {
      await session.kill();
      throw err;
    }
  }

  async sendKeys(keys: string): Promise<void> {
    execSync(`${this.tmuxCommand()} send-keys -t ${this.name} ${keys}`, {
      stdio: "pipe",
    });
    await sleep(100);
  }

  // Interrupt active work: the first Escape arms the interrupt gesture, and a
  // confirming press within the one-second window cancels. The confirm press
  // is retried once when a runner stall let the arm expire between presses
  // (the hint reappearing means the second press re-armed instead of firing).
  async sendInterruptEscapePair(hintTimeoutMs = 15_000): Promise<void> {
    await this.sendKeys("Escape");
    await this.waitForText("esc again to interrupt", hintTimeoutMs);
    await sleep(150);
    await this.sendKeys("Escape");
    await sleep(250);
    const pane = await this.capturePane();
    if (
      pane.includes("esc again to interrupt") ||
      pane.includes("esc esc interrupt") ||
      pane.includes("esc esc to interrupt")
    ) {
      await this.sendKeys("Escape");
    }
  }

  sendKeysImmediate(keys: readonly string[]): void {
    execFileSync(
      "tmux",
      this.tmuxArgs(["send-keys", "-t", this.name, ...keys]),
      { stdio: "pipe" },
    );
  }

  sendRepeatedKeyThenImmediate(key: string, count: number, nextKey: string): void {
    execFileSync(
      "tmux",
      this.tmuxArgs([
        "send-keys",
        "-N",
        String(count),
        "-t",
        this.name,
        key,
        ";",
        "send-keys",
        "-t",
        this.name,
        nextKey,
      ]),
      { stdio: "pipe" },
    );
  }

  sendLiteralImmediate(text: string): void {
    execFileSync(
      "tmux",
      this.tmuxArgs(["send-keys", "-t", this.name, "-l", "--", text]),
      { stdio: "pipe" },
    );
  }

  async sendLiteral(text: string): Promise<void> {
    await this.sendLiteralText(text);
  }

  async sendText(text: string): Promise<void> {
    await this.sendLiteralText(text);
    await this.sendKeys("Enter");
  }

  async pasteText(text: string): Promise<void> {
    const buffer = `${this.name}-paste`;
    execFileSync("tmux", this.tmuxArgs(["load-buffer", "-b", buffer, "-"]), {
      input: text,
      stdio: ["pipe", "pipe", "pipe"],
    });
    execFileSync(
      "tmux",
      this.tmuxArgs(["paste-buffer", "-d", "-p", "-b", buffer, "-t", this.name]),
      { stdio: "pipe" },
    );
    await sleep(250);
  }

  async sendLiteralText(text: string): Promise<void> {
    execFileSync(
      "tmux",
      this.tmuxArgs(["send-keys", "-t", this.name, "-l", "--", text]),
      { stdio: "pipe" },
    );
    await sleep(50);
  }

  async sendHexBytes(hexBytes: readonly string[]): Promise<void> {
    for (let offset = 0; offset < hexBytes.length; offset += TMUX_HEX_CHUNK_BYTES) {
      execFileSync(
        "tmux",
        this.tmuxArgs([
          "send-keys",
          "-t",
          this.name,
          "-H",
          ...hexBytes.slice(offset, offset + TMUX_HEX_CHUNK_BYTES),
        ]),
        { stdio: "pipe" },
      );
    }
    await sleep(150);
  }

  async sendFragmentedHexBytes(
    hexBytes: readonly string[],
    delayMs: number,
    injectionLogPath: string,
  ): Promise<void> {
    if (!Number.isInteger(delayMs) || delayMs < 0) {
      throw new Error(`delayMs must be a non-negative integer, got ${delayMs}`);
    }
    writeFileSync(
      injectionLogPath,
      hexBytes.map((byte, index) =>
        `write=${index + 1}/${hexBytes.length} byte=${byte} delay_before_ms=${index === 0 ? 0 : delayMs}`
      ).join("\n") + "\n",
    );
    for (const [index, byte] of hexBytes.entries()) {
      execFileSync("tmux", this.tmuxArgs(["send-keys", "-t", this.name, "-H", byte]), {
        stdio: "pipe",
      });
      if (index + 1 < hexBytes.length) await sleep(delayMs);
    }
    await sleep(150);
  }

  async capturePane(): Promise<string> {
    try {
      const pane = execSync(`${this.tmuxCommand()} capture-pane -t ${this.name} -p`, {
        stdio: "pipe",
        encoding: "utf-8",
        maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
      });
      this.lastCaptureError = null;
      return pane;
    } catch (error) {
      this.lastCaptureError = describeCaptureError(error);
      return "";
    }
  }

  async captureFullScrollback(): Promise<string> {
    try {
      return execFileSync(
        "tmux",
        this.tmuxArgs(["capture-pane", "-t", this.name, "-p", "-S", "-"]),
        {
          stdio: "pipe",
          encoding: "utf-8",
          maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
        },
      );
    } catch (error) {
      this.lastCaptureError = describeCaptureError(error);
      return "";
    }
  }

  /**
   * Complete pane history including the ANSI sequences emitted by reirin.
   * Keep this separate from the viewport capture so transcript-order tests
   * inspect all committed output rather than only the visible rows.
   */
  async captureFullScrollbackEscapes(): Promise<string> {
    try {
      return execFileSync(
        "tmux",
        this.tmuxArgs(["capture-pane", "-t", this.name, "-e", "-p", "-S", "-"]),
        {
          stdio: "pipe",
          encoding: "utf-8",
          maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
        },
      );
    } catch {
      return "";
    }
  }

  /**
   * Current pane title, which is what a terminal renders as the tab label.
   * reirin sets it through OSC 2, so this reads back what the user would see.
   */
  async paneTitle(): Promise<string> {
    try {
      return execFileSync(
        "tmux",
        // tmux otherwise escapes a UTF-8 title under an unset or C locale.
        ["-u", ...this.tmuxArgs(["display-message", "-p", "-t", this.name, "#{pane_title}"])],
        {
          stdio: "pipe",
          encoding: "utf-8",
        },
      ).trimEnd();
    } catch {
      return "";
    }
  }

  /**
   * Resize the tmux window. Delivers a real SIGWINCH to reirin, exercising the
   * resize pipeline end-to-end. Default post-resize sleep covers the 100 ms
   * debounce in src/main.zig.
   */
  async resizeWindow(cols: number, rows: number, settleMs = 250): Promise<void> {
    execSync(`${this.tmuxCommand()} resize-window -t ${this.name} -x ${cols} -y ${rows}`, {
      stdio: "pipe",
    });
    await sleep(settleMs);
  }

  /**
   * Capture pane output including raw ANSI escape sequences. Use when you
   * need to assert on color/style or confirm specific escapes were emitted.
   */
  async capturePaneEscapes(): Promise<string> {
    try {
      return execSync(`${this.tmuxCommand()} capture-pane -t ${this.name} -e -p -J`, {
        stdio: "pipe",
        encoding: "utf-8",
        maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
      });
    } catch {
      return "";
    }
  }

  /**
   * Copy subsequent raw pane output to a file. Unlike capture-pane, this
   * preserves control bytes such as BEL before tmux applies them to its grid.
   */
  startPaneOutputCapture(path: string): void {
    execFileSync(
      "tmux",
      this.tmuxArgs([
        "pipe-pane",
        "-O",
        "-t",
        this.name,
        `cat >> ${shellQuote(path)}`,
      ]),
      { stdio: "pipe" },
    );
  }

  /**
   * Grid snapshot of the pane as an array of row strings (ANSI stripped).
   * Rows are right-padded to the pane width so positional assertions are
   * stable.
   */
  async capturePaneGrid(): Promise<string[]> {
    const raw = await this.capturePane();
    if (raw.length === 0) return [];
    return raw.replace(/\n$/, "").split("\n");
  }

  /**
   * Full snapshot for golden-style assertions.
   */
  async snapshot(): Promise<{ grid: string[]; escapes: string; alive: boolean }> {
    return {
      grid: await this.capturePaneGrid(),
      escapes: await this.capturePaneEscapes(),
      alive: this.isAlive(),
    };
  }

  /**
   * Current pane dimensions as tmux sees them. Handy for sanity checks after
   * resizeWindow().
   */
  paneSize(): { cols: number; rows: number } {
    const raw = execSync(
      `${this.tmuxCommand()} display-message -t ${this.name} -p "#{pane_width}x#{pane_height}"`,
      { stdio: "pipe", encoding: "utf-8" },
    ).trim();
    const [cols, rows] = raw.split("x").map((s) => parseInt(s, 10));
    return { cols, rows };
  }

  panePid(): number {
    const raw = execFileSync(
      "tmux",
      this.tmuxArgs([
        "display-message",
        "-t",
        `${this.name}:0.0`,
        "-p",
        "#{pane_pid}",
      ]),
      { stdio: "pipe", encoding: "utf-8" },
    ).trim();
    const value = Number.parseInt(raw, 10);
    if (!Number.isSafeInteger(value) || value <= 0) {
      throw new Error(`Invalid tmux pane PID: ${JSON.stringify(raw)}`);
    }
    return value;
  }

  processPid(): number {
    const panePid = this.panePid();
    let children = "";
    try {
      children = execFileSync("pgrep", ["-P", String(panePid)], {
        encoding: "utf8",
        stdio: ["ignore", "pipe", "pipe"],
      });
    } catch {}
    return parseSingleChildPid(children, panePid);
  }

  historyLimit(): number {
    const raw = execFileSync(
      "tmux",
      this.tmuxArgs([
        "display-message",
        "-t",
        this.name,
        "-p",
        "#{history_limit}",
      ]),
      { stdio: "pipe", encoding: "utf-8" },
    ).trim();
    const value = Number.parseInt(raw, 10);
    if (!Number.isInteger(value) || value < 0) {
      throw new Error(`Invalid tmux history limit: ${JSON.stringify(raw)}`);
    }
    return value;
  }

  paneStatus(): { dead: boolean; status: number | null } {
    try {
      const raw = execSync(
        `${this.tmuxCommand()} display-message -t ${this.name}:0.0 -p "#{pane_dead}:#{pane_dead_status}"`,
        { stdio: "pipe", encoding: "utf-8" },
      ).trim();
      const [dead, status] = raw.split(":");
      const parsed = status && status.length > 0 ? parseInt(status, 10) : null;
      const parsedStatus = parsed !== null &&
          Number.isSafeInteger(parsed) && parsed >= 0 && parsed <= 255
        ? parsed
        : null;
      return {
        dead: dead === "1",
        status: dead === "1" && parsedStatus === null
          ? this.recordedExitStatus()
          : parsedStatus,
      };
    } catch {
      return { dead: true, status: this.recordedExitStatus() };
    }
  }

  isPaneAlive(): boolean {
    return !this.paneStatus().dead;
  }

  cursorPosition(): { row: number; col: number } {
    const raw = execSync(
      `${this.tmuxCommand()} display-message -t ${this.name} -p "#{cursor_y} #{cursor_x}"`,
      { stdio: "pipe", encoding: "utf-8" },
    ).trim();
    const values = raw.split(/\s+/).map((value) => Number.parseInt(value, 10));
    if (
      values.length !== 2 ||
      !Number.isInteger(values[0]) ||
      !Number.isInteger(values[1]) ||
      values[0] < 0 ||
      values[1] < 0
    ) {
      throw new Error(`Invalid tmux cursor position: ${JSON.stringify(raw)}`);
    }
    const [row, col] = values;
    return { row, col };
  }

  async waitForCursor(
    predicate: (position: { row: number; col: number }) => boolean,
    timeoutMs = 3_000,
  ): Promise<{ row: number; col: number }> {
    const start = Date.now();
    let lastMatch = "";
    let lastObserved: { row: number; col: number } | null = null;
    let stableMatches = 0;
    while (Date.now() - start < timeoutMs) {
      const position = this.cursorPosition();
      lastObserved = position;
      const key = `${position.row}:${position.col}`;
      if (predicate(position)) {
        stableMatches = key === lastMatch ? stableMatches + 1 : 1;
        lastMatch = key;
        if (stableMatches >= 2) return position;
      } else {
        lastMatch = "";
        stableMatches = 0;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for cursor predicate in ${this.name}; last=${JSON.stringify(lastObserved)}`,
    );
  }

  async waitForPane(
    predicate: (pane: string) => boolean,
    timeoutMs = 3_000,
  ): Promise<string> {
    const start = Date.now();
    let lastPane = "";
    while (Date.now() - start < timeoutMs) {
      const pane = await this.capturePane();
      lastPane = pane;
      if (predicate(pane)) return pane;
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for pane predicate in ${this.name}.${this.captureErrorNote()}\nLast pane:\n${lastPane}`,
    );
  }

  async waitForStableGrid(
    expected: string[],
    normalize: (grid: string[]) => string[] = (grid) => grid,
    timeoutMs = 3_000,
  ): Promise<string[]> {
    const normalizedExpected = normalize(expected);
    const deadline = Date.now() + timeoutMs;
    let latest: string[] = [];
    while (Date.now() < deadline) {
      latest = await this.capturePaneGrid();
      const normalizedLatest = normalize(latest);
      if (normalizedLatest.length === normalizedExpected.length &&
          normalizedLatest.every((line, index) => line === normalizedExpected[index])) {
        return latest;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for stable terminal grid.\nExpected:\n${expected.join("\n")}\nActual:\n${latest.join("\n")}`,
    );
  }

  async waitForText(
    pattern: string | RegExp,
    timeoutMs = 15_000,
  ): Promise<string> {
    return this.waitForPane(
      (pane) => typeof pattern === "string"
        ? pane.includes(pattern)
        : pattern.test(pane),
      timeoutMs,
    );
  }

  async waitForComposer(timeoutMs = 15_000): Promise<string> {
    return this.waitForPane(hasEmptyComposer, timeoutMs);
  }

  async waitForStableComposer(
    timeoutMs = 15_000,
    stableMs = 100,
  ): Promise<string> {
    const deadline = Date.now() + timeoutMs;
    let stableSince: number | null = null;
    let previousPane = "";
    let lastPane = "";
    while (Date.now() < deadline) {
      const pane = await this.capturePane();
      lastPane = pane;
      if (hasEmptyComposer(pane)) {
        if (pane !== previousPane) {
          previousPane = pane;
          stableSince = Date.now();
        } else if (stableSince !== null && Date.now() - stableSince >= stableMs) {
          return pane;
        }
      } else {
        previousPane = "";
        stableSince = null;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for stable composer in ${this.name}.${this.captureErrorNote()}\nLast pane:\n${lastPane}`,
    );
  }

  async waitForStableScrollback(
    predicate: (scrollback: string) => boolean,
    timeoutMs = 15_000,
    stableMs = 100,
  ): Promise<string> {
    const deadline = Date.now() + timeoutMs;
    let stableSince: number | null = null;
    let previousScrollback = "";
    let lastScrollback = "";
    while (Date.now() < deadline) {
      const scrollback = await this.captureFullScrollback();
      lastScrollback = scrollback;
      if (predicate(scrollback)) {
        if (scrollback !== previousScrollback) {
          previousScrollback = scrollback;
          stableSince = Date.now();
        } else if (stableSince !== null && Date.now() - stableSince >= stableMs) {
          return scrollback;
        }
      } else {
        previousScrollback = "";
        stableSince = null;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for stable scrollback in ${this.name}.\nLast scrollback:\n${lastScrollback}`,
    );
  }

  async waitForSessionEnd(timeoutMs = 10_000): Promise<boolean> {
    const start = Date.now();
    while (Date.now() - start < timeoutMs) {
      if (!this.isAlive()) return true;
      await sleep(500);
    }
    const pane = await this.capturePane();
    throw new Error(
      `Timed out waiting for tmux session ${this.name} to exit after ${timeoutMs}ms.\nLast pane:\n${pane}`,
    );
  }

  isAlive(): boolean {
    try {
      execSync(`${this.tmuxCommand()} has-session -t ${this.name}`, { stdio: "pipe" });
      return true;
    } catch {
      return false;
    }
  }

  async kill(): Promise<void> {
    if (!ownedTmuxSessions.has(this.owned)) return;
    if (!cleanupOwnedTmuxSession(this.owned)) {
      throw new Error(`Failed to remove owned tmux session ${this.name}`);
    }

    // Retain the existing server-shutdown grace period before callers can
    // immediately create a replacement session on a now-empty socket.
    const deadline = Date.now() + 1_000;
    let missingServerChecks = 0;
    while (Date.now() < deadline) {
      try {
        execFileSync("tmux", this.tmuxArgs(["list-sessions", "-F", "#{session_name}"]), {
          stdio: "pipe",
          env: this.owned.env,
        });
        break;
      } catch {
        missingServerChecks += 1;
        if (missingServerChecks === 2) break;
        await sleep(25);
      }
    }
  }

  private captureErrorNote(): string {
    if (this.lastCaptureError === null) return "";
    return `\nLast capture failed: ${this.lastCaptureError}\nPane status: ${JSON.stringify(this.paneStatus())}`;
  }

  private recordedExitStatus(): number | null {
    try {
      const value = Number.parseInt(readFileSync(this.exitStatusPath, "utf8").trim(), 10);
      return Number.isSafeInteger(value) && value >= 0 && value <= 255 ? value : null;
    } catch {
      return null;
    }
  }

  private tmuxArgs(args: string[]): string[] {
    return this.socketName ? ["-L", this.socketName, ...args] : args;
  }

  private tmuxCommand(): string {
    return this.socketName
      ? `tmux -L ${shellQuote(this.socketName)}`
      : "tmux";
  }
}

export function shellQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

/** Whether e2e runs as uid 0, where file modes cannot deny access (CAP_DAC_OVERRIDE). */
export const runningAsRoot = process.getuid?.() === 0;

export function tmuxAvailable(): boolean {
  try {
    execSync("tmux -V", { stdio: "pipe" });
    return true;
  } catch {
    return false;
  }
}
