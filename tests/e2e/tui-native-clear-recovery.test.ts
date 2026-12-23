import { findLog, readTelemetry } from "./telemetry-log";
import { afterEach, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN } from "../evals/eval-helpers";
import {
  composerContains,
  debugArgs,
  FAKE_PROVIDER_MODEL,
  fakeProviderFinalText,
  isFullTranscriptOpen,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
  writeFakeProviderSettings,
} from "./tmux-helpers";

const tmuxTest = test.skipIf(!tmuxAvailable());
const PASTE_START = ["1b", "5b", "32", "30", "30", "7e"] as const;
const PASTE_END = ["1b", "5b", "32", "30", "31", "7e"] as const;
let session: TmuxSession | null = null;
const temp_dirs: string[] = [];

afterEach(async () => {
  await session?.kill();
  session = null;
  for (const dir of temp_dirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

async function waitForTrace(path: string, text: string, timeout_ms = 5_000): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < timeout_ms) {
    if (findLog(readTelemetry(path).logs, { scope: text.startsWith("paste ") ? "input" : "native_clear", bodyIncludes: text })) return;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  throw new Error(`Timed out waiting for trace ${JSON.stringify(text)}`);
}

function clearPaneTerminal(active: TmuxSession): void {
  const tty = execFileSync(
    "tmux",
    ["display-message", "-t", active.name, "-p", "#{pane_tty}"],
    { encoding: "utf-8" },
  ).trim();
  writeFileSync(tty, "\x1b[3J\x1b[2J\x1b[H");
}

function textHex(text: string): string[] {
  return Array.from(new TextEncoder().encode(text), (byte) =>
    byte.toString(16).padStart(2, "0")
  );
}

/** HOME with a configured provider but no stored credential, so the TUI starts without model access. */
function keylessHome(dir: string): string {
  writeFakeProviderSettings(dir, {
    providerDefinition: () => ({
      protocol: "openai-chat-completions",
      base_url: "http://127.0.0.1:9/v1",
      auth: { type: "bearer" },
      model_metadata: { [FAKE_PROVIDER_MODEL]: { context_window: 200_000 } },
    }),
  });
  return dir;
}

function nativeClearCommand(tracePath: string, logScopes: string, oldMarker?: string): string {
  const args = [REIRIN_BIN, ...debugArgs({ logLevel: "debug", telemetryLog: tracePath, logScopes })];
  if (oldMarker !== undefined) {
    args.unshift("/bin/sh", "-c", `printf '%s\\n' "$1"; shift; exec "$@"`, "sh", oldMarker);
  }
  return args.map((arg) => `'${arg.replace(/'/g, `'\\''`)}'`).join(" ");
}

tmuxTest("direct native-clear recovery resets the view and replays the held draft", async () => {
  const dir = mkdtempSync(join(tmpdir(), "reirin-native-clear-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "telemetry.jsonl");
  const stderr_path = join(dir, "stderr.log");
  const old_marker = "PRE_NATIVE_CLEAR_MARKER_8213";

  session = await TmuxSession.create({
    cmd: nativeClearCommand(trace_path, "native_clear,frame_schedule", old_marker),
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: keylessHome(dir),
      TMUX: undefined,
    },
  });
  await session.waitForComposer(10_000);

  clearPaneTerminal(session);
  await session.sendLiteral("abc");
  await waitForTrace(trace_path, "native_clear_probe requested");

  await session.waitForPane((pane) => composerContains(pane, "abc"), 10_000);
  const history = await session.captureFullScrollback();
  expect(history).not.toContain(old_marker);
  expect(history).toMatch(/reirin (?:[0-9a-f]{12}|unknown)\b/);
  expect(readFileSync(stderr_path, "utf8")).toBe("");
}, 30_000);

tmuxTest("direct healthy screens retain an ordinary burst without resetting", async () => {
  const dir = mkdtempSync(join(tmpdir(), "reirin-native-clear-match-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "telemetry.jsonl");
  const stderr_path = join(dir, "stderr.log");
  const old_marker = "PRE_NATIVE_MATCH_MARKER_4051";

  session = await TmuxSession.create({
    cmd: nativeClearCommand(trace_path, "native_clear", old_marker),
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: keylessHome(dir),
      TMUX: undefined,
    },
  });
  await session.waitForComposer(10_000);

  await session.sendLiteral("abc");
  await waitForTrace(trace_path, "native_clear_probe match");
  await session.waitForPane((pane) => composerContains(pane, "abc"), 10_000);

  const history = await session.captureFullScrollback();
  expect(history).toContain(old_marker);
  expect(findLog(readTelemetry(trace_path).logs, { scope: "native_clear", bodyIncludes: "native_clear_recovery_requested" })).toBeUndefined();
  expect(readFileSync(stderr_path, "utf8")).toBe("");
}, 30_000);

tmuxTest("native-clear replay settles a complete paste before the next key", async () => {
  const dir = mkdtempSync(join(tmpdir(), "reirin-native-clear-paste-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "telemetry.jsonl");
  const stderr_path = join(dir, "stderr.log");

  session = await TmuxSession.create({
    cmd: nativeClearCommand(trace_path, "native_clear,input"),
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: keylessHome(dir),
      TMUX: undefined,
    },
  });
  await session.waitForComposer(10_000);

  session.sendLiteralImmediate("a");
  await waitForTrace(trace_path, "native_clear_probe requested");
  await session.sendHexBytes([
    ...PASTE_START,
    ...textHex("x"),
    ...PASTE_END,
  ]);
  await waitForTrace(trace_path, "paste end owner=composer bytes=1");

  await session.sendLiteralText("Z");
  await session.waitForPane((pane) => composerContains(pane, "axZ"), 10_000);
  expect(readFileSync(stderr_path, "utf8")).toBe("");
}, 30_000);

tmuxTest("tmux leaves native-clear probing disabled and preserves ordinary input", async () => {
  const dir = mkdtempSync(join(tmpdir(), "reirin-native-clear-tmux-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "telemetry.jsonl");
  const stderr_path = join(dir, "stderr.log");

  session = await TmuxSession.create({
    cmd: nativeClearCommand(trace_path, "native_clear"),
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: keylessHome(dir),
    },
  });
  await session.waitForComposer(10_000);
  await session.sendLiteral("a");
  await session.waitForPane((pane) => composerContains(pane, "a"), 10_000);

  expect(findLog(readTelemetry(trace_path).logs, { scope: "native_clear", bodyIncludes: "native_clear_probe requested" })).toBeUndefined();
  expect(readFileSync(stderr_path, "utf8")).toBe("");
}, 30_000);

tmuxTest("typing inside the ctrl+o full transcript never starts the native-clear probe", async () => {
  const dir = mkdtempSync(join(tmpdir(), "reirin-native-clear-ctrl-o-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "telemetry.jsonl");
  const stderr_path = join(dir, "stderr.log");
  mkdirSync(join(dir, ".reirin"), { recursive: true });
  writeFileSync(join(dir, ".reirin", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const gateway = startFakeProvider([fakeProviderFinalText("ctrl-o probe target")]);

  session = await TmuxSession.create({
    cmd: nativeClearCommand(trace_path, "native_clear"),
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      ...gateway.env(dir),
      TMUX: undefined,
    },
  });
  try {
    await session.waitForComposer(10_000);

    // One completed turn so the full transcript has content to open.
    await session.sendLiteral("hello");
    await session.sendKeys("Enter");
    await session.waitForText("ctrl-o probe target", 10_000);

    // Control: a printable byte in the main view starts and settles the probe.
    await session.sendLiteral("a");
    await waitForTrace(trace_path, "native_clear_probe requested");
    await session.waitForPane((pane) => composerContains(pane, "a"), 10_000);
    const baseline_requests = readTelemetry(trace_path).logs.filter((log) => log.scope === "native_clear" && log.body.includes("native_clear_probe requested")).length;

    // While the full transcript owns the alternate screen, the terminal cursor
    // no longer reflects the main-grid footer row, so the probe must not begin.
    await session.sendKeys("C-o");
    await session.waitForPane(isFullTranscriptOpen, 10_000);
    await session.sendLiteral("j");

    // Printable input is ignored while the viewer owns the screen. Closing it
    // must restore the existing draft without starting a native-clear probe.
    await session.sendKeys("Escape");
    const restored = await session.waitForPane(
      (pane) => !isFullTranscriptOpen(pane) && composerContains(pane, "a"),
      10_000,
    );
    expect(restored).not.toContain("aj");

    const trace = readTelemetry(trace_path).logs;
    const requests = trace.filter((log) => log.scope === "native_clear" && log.body.includes("native_clear_probe requested")).length;
    expect(requests).toBe(baseline_requests);
    expect(findLog(readTelemetry(trace_path).logs, { scope: "native_clear", bodyIncludes: "native_clear_probe mismatch" })).toBeUndefined();
    expect(findLog(readTelemetry(trace_path).logs, { scope: "native_clear", bodyIncludes: "native_clear_recovery_requested" })).toBeUndefined();
    expect(readFileSync(stderr_path, "utf8")).toBe("");
  } finally {
    gateway.stop();
  }
}, 30_000);
