import { findLog, readTelemetry, type TelemetryLog } from "./telemetry-log";
import { execFileSync } from "node:child_process";
import { afterEach, describe, expect, test } from "bun:test";
import {
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { inheritedEnv, REIRIN_BIN } from "../evals/eval-helpers";
import { readTapeFrames, stdoutFrames } from "./render-lab/tape";
import {
  assertPaneContains,
  assertSingleFooter,
} from "./tui-render-assertions";
import {
  debugArgs,
  FAKE_PROVIDER_MODEL,
  hasEmptyComposer,
  isFullTranscriptOpen,
  TmuxSession,
  tmuxAvailable,
  writeFakeProviderSettings,
} from "./tmux-helpers";

// Configured but unreachable provider with no stored credential: the TUI
// starts normally and every turn fails authentication before any request.
const KEYLESS_PROVIDER = {
  providerDefinition: () => ({
    protocol: "openai-chat-completions",
    base_url: "http://127.0.0.1:9/v1",
    auth: { type: "bearer" },
    model_metadata: { [FAKE_PROVIDER_MODEL]: { context_window: 200_000 } },
  }),
};

function writeKeylessProviderSettings(home: string): void {
  writeFakeProviderSettings(home, KEYLESS_PROVIDER);
  rmSync(join(home, ".reirin", "credentials.json"), { force: true });
}

function shellQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

const SKIP = !tmuxAvailable();
const TIMEOUT = 45_000;
const TRACE_SCOPES =
  "paint,render,scroll,footer.clean,input,resize,frame_layout,frame_plan,frame_diff,frame_commit,frame_owner_violation";
const READ_ONLY_TOOLS_CAPTURE_TARBALL = join(import.meta.dirname, "fixtures", "reirin-render-bug-20260510-075848.tar.gz");

let session: TmuxSession | null = null;
const workDirs: string[] = [];

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  for (const dir of workDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

async function launch(options: {
  recordInput?: boolean;
  syncUpdates?: "on" | "off";
} = {}): Promise<{
  session: TmuxSession;
  tapePath: string;
  goldenPath: string;
  tracePath: string;
}> {
  const workDir = mkdtempSync(join(tmpdir(), "reirin-render-replay-"));
  workDirs.push(workDir);

  const tapePath = join(workDir, "render.reirintape");
  const goldenPath = join(workDir, "grid.txt");
  const tracePath = join(workDir, "telemetry.jsonl");
  writeKeylessProviderSettings(workDir);

  const s = await TmuxSession.create({
    cmd: [REIRIN_BIN, ...debugArgs({
      record: tapePath,
      recordInput: options.recordInput,
      syncUpdates: options.syncUpdates,
      logLevel: "debug",
      telemetryLog: tracePath,
      logScopes: TRACE_SCOPES,
    })].map(shellQuote).join(" "),
    cwd: workDir,
    width: 88,
    height: 30,
    env: { HOME: workDir },
  });
  session = s;
  await s.waitForComposer(10_000);
  return { session: s, tapePath, goldenPath, tracePath };
}

function parseReplayJson(output: string): {
  frame_count: number;
  resize_count: number;
  stdout_bytes: number;
} {
  return JSON.parse(output.trim());
}

async function launchAutomaticRecording(options: {
  silentBanner?: boolean;
} = {}): Promise<{
  session: TmuxSession;
  tapePath: string;
  goldenPath: string;
  tracePath: string;
  home: string;
}> {
  const workDir = mkdtempSync("/tmp/reirin-render-auto-replay-");
  workDirs.push(workDir);
  const home = join(workDir, "home");
  writeKeylessProviderSettings(home);

  const goldenPath = join(workDir, "grid.txt");
  const tracePath = join(workDir, "telemetry.jsonl");
  const s = await TmuxSession.create({
    cmd: [REIRIN_BIN, ...debugArgs({
      debugRecord: true,
      debugRecordSilentBanner: options.silentBanner,
      logLevel: "debug",
      telemetryLog: tracePath,
      logScopes: TRACE_SCOPES,
    })].map(shellQuote).join(" "),
    cwd: workDir,
    width: 180,
    height: 36,
    env: { HOME: home },
  });
  session = s;
  if (!options.silentBanner) {
    await s.waitForText("visual terminal capture:", 10_000);
  }
  await s.waitForComposer(10_000);
  const recordingsDir = join(home, ".reirin", "recordings");
  const tapes = readdirSync(recordingsDir).filter((name) =>
    name.endsWith(".reirintape")
  );
  if (tapes.length !== 1) {
    throw new Error(`expected one automatic tape, found ${tapes.length}`);
  }
  const tapePath = join(recordingsDir, tapes[0]!);
  return { session: s, tapePath, goldenPath, tracePath, home };
}

describe("tui: render record/replay", () => {
  test.skipIf(SKIP)(
    "composer frames restore the visible cursor after synchronized updates",
    async () => {
      const launched = await launch({ recordInput: true, syncUpdates: "on" });
      session = launched.session;

      for (const draft of ["w", "wh", "why"]) {
        await session.sendLiteral(draft.at(-1)!);
        await session.waitForText(draft, 5_000);
      }

      const frames = readTapeFrames(launched.tapePath);
      let previous_input_index = -1;
      for (const byte of ["w", "h", "y"]) {
        const input_index = frames.findIndex(
          (frame, index) =>
            index > previous_input_index &&
            frame.kind === 2 &&
            frame.payload.toString("binary") === byte,
        );
        expect(input_index).toBeGreaterThan(previous_input_index);
        previous_input_index = input_index;

        const output_index = frames.findIndex(
          (frame, index) => index > input_index && frame.kind === 1,
        );
        const next_input_index = frames.findIndex(
          (frame, index) => index > input_index && frame.kind === 2,
        );
        expect(output_index).toBeGreaterThan(input_index);
        if (next_input_index >= 0) expect(output_index).toBeLessThan(next_input_index);
        const payload = frames[output_index]!.payload.toString("binary");
        const sync_begin = payload.indexOf("\x1b[?2026h");
        const cursor_hide = payload.indexOf("\x1b[?25l");
        const sync_end = payload.indexOf("\x1b[?2026l");
        const cursor_show = payload.indexOf("\x1b[?25h");
        expect(sync_begin).toBeGreaterThanOrEqual(0);
        expect(cursor_hide).toBeGreaterThan(sync_begin);
        expect(sync_end).toBeGreaterThan(cursor_hide);
        expect(cursor_show).toBeGreaterThan(sync_end);
      }

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("why");
      execFileSync(REIRIN_BIN, ["replay", launched.tapePath, "--golden", launched.goldenPath], { env: inheritedEnv() });
      const grid = readFileSync(launched.goldenPath, "utf8");
      expect(grid).toContain("why");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(5_000)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "composer frames omit synchronized updates when disabled",
    async () => {
      const launched = await launch({ recordInput: true, syncUpdates: "off" });
      session = launched.session;

      await session.sendLiteral("x");
      await session.waitForText("x", 5_000);

      const stdout = Buffer.concat(
        readTapeFrames(launched.tapePath)
          .filter((frame) => frame.kind === 1)
          .map((frame) => frame.payload),
      ).toString("binary");
      expect(stdout).not.toContain("\x1b[?2026h");
      expect(stdout).not.toContain("\x1b[?2026l");

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("x");
      execFileSync(REIRIN_BIN, ["replay", launched.tapePath, "--golden", launched.goldenPath], { env: inheritedEnv() });
      expect(readFileSync(launched.goldenPath, "utf8")).toContain("x");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(5_000)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "opt-in input recording captures bracketed paste and Return without changing replay",
    async () => {
      const pasted = Array.from(
        { length: 33 },
        (_, index) => `captured input line ${index + 1}: ${"x".repeat(32)}`,
      ).join("\n");
      const authNotice = "auth: The configured provider credential is unavailable. Add its API key with /provider or reirin provider add --api-key-stdin.";
      const launched = await launch({ recordInput: true });
      session = launched.session;

      await session.pasteText(pasted);
      await session.waitForText("[Pasted text #1, 33 lines]", 5_000);
      await session.sendKeys("Enter");
      await session.waitForText("auth: The configured provider credential", 5_000);
      // Notices may wrap right after "/" (renderSemanticNotice path breaks),
      // so rejoin those breaks along with ordinary whitespace wraps.
      expect(
        (await session.captureFullScrollback()).replace(/\s+/g, " ").replaceAll("/ ", "/"),
      ).toContain(authNotice);

      const stdin = readTapeFrames(launched.tapePath)
        .filter((frame) => frame.kind === 2)
        .map((frame) => frame.payload.toString("binary"))
        .join("");
      const recordedPaste = `\x1b[200~${pasted.replaceAll("\n", "\r")}\x1b[201~`;
      const pasteEnd = stdin.indexOf(recordedPaste) + recordedPaste.length;
      expect(pasteEnd).toBeGreaterThanOrEqual(recordedPaste.length);
      expect(stdin.slice(pasteEnd)).toMatch(/^(?:\x1b\[\?[\d;]*c)*\r/);

      execFileSync(REIRIN_BIN, ["replay", launched.tapePath, "--golden", launched.goldenPath], { env: inheritedEnv() });
      expect(
        readFileSync(launched.goldenPath, "utf8")
          .replaceAll("|", " ")
          .replace(/\s+/g, " ")
          .replaceAll("/ ", "/"),
      ).toContain(authNotice);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(5_000)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  test(
    "replays read-only tools capture without layout validation failures",
    () => {
      const failures: string[] = [];
      const extractDir = mkdtempSync(join(tmpdir(), "reirin-render-read-only-tools-"));
      workDirs.push(extractDir);
      execFileSync("tar", ["-xzf", READ_ONLY_TOOLS_CAPTURE_TARBALL, "-C", extractDir]);
      const tapePath = join(extractDir, "reirin-render-bug-20260510-075848", "bug.reirintape");
      const workDir = mkdtempSync(join(tmpdir(), "reirin-render-read-only-tools-replay-"));
      workDirs.push(workDir);
      const goldenPath = join(workDir, "grid.txt");
      const tracePath = join(workDir, "telemetry.jsonl");

      const replay = parseReplayJson(execFileSync(REIRIN_BIN, ["replay", tapePath, "--json"], { encoding: "utf8", env: inheritedEnv() }));
      expect(replay.frame_count).toBe(381);
      expect(replay.resize_count).toBe(0);
      expect(replay.stdout_bytes).toBeGreaterThan(0);

      execFileSync(REIRIN_BIN, [
        ...debugArgs({ logLevel: "debug", telemetryLog: tracePath, logScopes: TRACE_SCOPES }),
        "replay", tapePath, "--golden", goldenPath,
      ], { env: inheritedEnv() });
      const trace = readTelemetry(tracePath).logs;
      expect(trace.length).toBeGreaterThan(0);
      for (const body of ["InvalidActivityPlacement", "viewport_validation_clamped", "layout_refine_failed", "WriteOutsideBand"]) {
        expect(findLog(trace, { bodyIncludes: body })).toBeUndefined();
      }
      expect(findLog(trace, { scope: "frame_owner_violation" })).toBeUndefined();

      const gridText = readFileSync(goldenPath, "utf8");
      expect(gridText).toContain("run some tools - read only tool for testing");
      expect(gridText).toContain("Listed .");
      assertSingleFooter(gridText.replace(/\n$/, "").split("\n"), failures, "read-only tools replay grid");
      expect(failures).toEqual([]);
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "recorded stdout and resize bytes replay to a valid final grid",
    async () => {
      const failures: string[] = [];
      const marker = "replay_marker_visible";
      const inputTail = "replay_input_tail_visibl";
      const launched = await launch();
      session = launched.session;

      await session.sendText(marker);
      await session.waitForText("The configured provider credential is unavailable", 5_000);
      await session.sendKeys("C-u");
      await session.sendText("/status");
      await session.waitForText(/^ +Permissions +\S/m, 5_000);
      await session.sendKeys("-l 'replay_input_tail_visible'");
      await session.waitForText(inputTail, 5_000);
      await session.resizeWindow(64, 24);
      await session.resizeWindow(116, 36);
      await session.resizeWindow(88, 30);

      const replayJsonOutput = execFileSync(
        REIRIN_BIN,
        ["replay", launched.tapePath, "--json"],
        { encoding: "utf8", env: inheritedEnv() },
      );
      const replay = parseReplayJson(replayJsonOutput);
      if (replay.frame_count <= 0) failures.push("replay reported no frames");
      if (replay.stdout_bytes <= 0) failures.push("replay reported no stdout bytes");
      if (replay.resize_count < 3) failures.push("replay reported too few resize frames");

      execFileSync(REIRIN_BIN, ["replay", launched.tapePath, "--golden", launched.goldenPath], { env: inheritedEnv() });
      const gridText = readFileSync(launched.goldenPath, "utf8");
      const grid = gridText.replace(/\n$/, "").split("\n");
      assertPaneContains(gridText, inputTail, failures, "replay grid");
      assertSingleFooter(grid, failures, "replay grid");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      const exited = await session.waitForSessionEnd(5_000);
      if (!exited) failures.push("recorded session did not exit");
      session = null;

      assertNoPostFrameScrollSplits(launched.tapePath, failures);
      assertNoFooterlessCapturedRepaintSplit(launched.tapePath, failures);
      assertResizeResetFrames(launched.tapePath, failures);
      assertNoPostFrameNestedSync(launched.tapePath, failures);

      expect(failures).toEqual([]);
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "automatic recording writes a private tape under the test home",
    async () => {
      const failures: string[] = [];
      const marker = "automatic_recording_marker";
      const inputTail = "automatic_recording_input_tail";
      const launched = await launchAutomaticRecording();
      session = launched.session;

      expect(launched.tapePath.startsWith(join(launched.home, ".reirin", "recordings"))).toBe(true);
      expect(statSync(launched.tapePath).mode & 0o077).toBe(0);
      expect(await session.captureFullScrollback()).toContain(
        "visual terminal capture:",
      );
      await session.sendText(marker);
      await session.waitForText("The configured provider credential is unavailable", 5_000);
      await session.sendKeys(`-l '${inputTail}'`);
      await session.waitForText(inputTail, 5_000);
      await session.resizeWindow(120, 28);

      const replayJsonOutput = execFileSync(
        REIRIN_BIN,
        ["replay", launched.tapePath, "--json"],
        { encoding: "utf8", env: inheritedEnv() },
      );
      const replay = parseReplayJson(replayJsonOutput);
      if (replay.resize_count < 1) failures.push("replay reported no resize frame");

      execFileSync(REIRIN_BIN, ["replay", launched.tapePath, "--golden", launched.goldenPath], { env: inheritedEnv() });
      const gridText = readFileSync(launched.goldenPath, "utf8");
      assertPaneContains(gridText, inputTail, failures, "automatic recording replay grid");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      const exited = await session.waitForSessionEnd(5_000);
      if (!exited) failures.push("recorded session did not exit");
      session = null;

      expect(failures).toEqual([]);
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "silent automatic recording hides its banner inline but keeps it in Ctrl-O",
    async () => {
      const marker = "silent_automatic_recording_marker";
      const launched = await launchAutomaticRecording({ silentBanner: true });
      session = launched.session;

      expect(await session.captureFullScrollback()).not.toContain(
        "visual terminal capture:",
      );
      expect(statSync(launched.tapePath).mode & 0o077).toBe(0);

      await session.sendKeys("C-o");
      await session.waitForPane(
        (pane) => isFullTranscriptOpen(pane) && pane.includes("visual terminal capture:"),
        5_000,
      );
      await session.sendKeys("C-o");
      await session.waitForPane(
        (pane) => !isFullTranscriptOpen(pane) && hasEmptyComposer(pane),
        5_000,
      );
      expect(await session.captureFullScrollback()).not.toContain(
        "visual terminal capture:",
      );

      await session.sendText(marker);
      await session.waitForText("The configured provider credential is unavailable", 5_000);
      execFileSync(REIRIN_BIN, [
        "replay",
        launched.tapePath,
        "--golden",
        launched.goldenPath,
      ], { env: inheritedEnv() });
      expect(readFileSync(launched.goldenPath, "utf8")).toContain(marker);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(5_000)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "frame trace scopes are metadata-only during prompt resize and replay",
    async () => {
      const forbiddenPrompt = "trace_secret_prompt_token_6179";
      const forbiddenTokens = [
        forbiddenPrompt,
        "The configured provider credential is unavailable",
        "footer row preview secret",
        "shimmer label secret",
        "command output secret",
        "clipboard secret",
        "https://secret.example/osc",
      ];
      const launched = await launch();
      session = launched.session;

      await session.sendText(forbiddenPrompt);
      await session.waitForText("The configured provider credential is unavailable", 5_000);
      await session.resizeWindow(72, 24);
      await session.sendKeys("C-u");
      await session.sendText("/status");
      await session.waitForText(/^ +Permissions +\S/m, 5_000);
      const trace = await waitForTrace(
        launched.tracePath,
        (logs) => ["frame_plan", "frame_layout", "frame_diff", "frame_commit"]
          .every((scope) => findLog(logs, { scope }) !== undefined),
        10_000,
      );

      assertTraceSafety(trace, forbiddenTokens, [
        { scope: "frame_plan" },
        { scope: "frame_layout" },
        { scope: "frame_diff" },
        { scope: "frame_commit" },
        { bodyIncludes: "footer_layout" },
      ]);
      expect(findLog(trace, { bodyIncludes: "shadow_cross_check_failed" })).toBeUndefined();
      expect(findLog(trace, { bodyIncludes: "state=shadow_feed_failed" })).toBeUndefined();
      expect(findLog(trace, { bodyIncludes: "viewport_validation_clamped" })).toBeUndefined();
      const metadataLog = (scope: string, body: string): TelemetryLog => ({
        type: "log", t: 0, level: "debug", scope, event: null, body,
        trace_id: "0".repeat(32), span_id: "0".repeat(16), attrs: {},
      });
      assertTraceSafety([
        ...trace,
        metadataLog("frame_owner_violation", "row=3 col=1 previous_owner=activity next_owner=transcript policy=same_owner reason=owner_conflict invalidation=resize"),
        metadataLog("paint", "shimmer_surface_paint row=3 visible=true over_footer=false label_bytes=20 label_hash=abcd"),
      ], forbiddenTokens, [{ scope: "frame_owner_violation" }, { scope: "paint", bodyIncludes: "shimmer_surface_paint" }]);

      await session.sendText("/quit");
      const exited = await session.waitForSessionEnd(5_000);
      expect(exited).toBe(true);
      session = null;
    },
    TIMEOUT,
  );
});

function assertTraceSafety(
  logs: readonly TelemetryLog[],
  forbiddenTokens: string[],
  requiredMarkers: Parameters<typeof findLog>[1][],
): void {
  for (const marker of requiredMarkers) expect(findLog(logs, marker)).toBeDefined();
  for (const log of logs) {
    const serialized = JSON.stringify(log);
    for (const token of forbiddenTokens) expect(serialized).not.toContain(token);
    expect(/\b(row_text|row_preview|terminal_row|full_row)=/.exec(log.body)).toBeNull();
  }
}

async function waitForTrace(
  path: string,
  predicate: (logs: readonly TelemetryLog[]) => boolean,
  timeoutMs: number,
): Promise<TelemetryLog[]> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const logs = readTelemetry(path).logs;
    if (predicate(logs)) return logs;
    // The real TUI subprocess has no in-process telemetry subscription.
    await Bun.sleep(250);
  }
  throw new Error(`timed out waiting for telemetry predicate\n${JSON.stringify(readTelemetry(path).logs)}`);
}

function assertNoPostFrameScrollSplits(path: string, failures: string[]): void {
  const frames = stdoutFrames(path);
  for (let i = 0; i < frames.length; i++) {
    const text = frames[i]!.payload.toString("binary");
    const prev = i > 0 ? frames[i - 1]!.payload.toString("binary") : "";
    if (/^\x1b\[\d+;1H$/.test(prev) && /^\n+$/.test(text)) {
      failures.push(`standalone terminal scroll split at stdout frames ${frames[i - 1]!.index}-${frames[i]!.index}`);
    }
    if (/^\x1b\[\d+;1H\n+$/.test(text)) {
      failures.push(`standalone terminal scroll payload at stdout frame ${frames[i]!.index}`);
    }
  }
}

function assertNoFooterlessCapturedRepaintSplit(path: string, failures: string[]): void {
  const frames = stdoutFrames(path);
  for (let i = 0; i + 2 < frames.length; i++) {
    const clear = frames[i]!.payload.toString("binary");
    const syncEnd = frames[i + 1]!.payload.toString("binary");
    const footer = frames[i + 2]!.payload.toString("utf8");
    if (
      clear.includes("\x1b[2J\x1b[3J") &&
      syncEnd === "\x1b[?2026l" &&
      footer.includes("│")
    ) {
      failures.push(`captured repaint exposed footerless sync split at stdout frames ${frames[i]!.index}-${frames[i + 2]!.index}`);
    }
  }
}

function assertResizeResetFrames(path: string, failures: string[]): void {
  const frames = readTapeFrames(path);
  let seenFrameCommit = false;
  const pendingResizeFrames: number[] = [];
  for (const frame of frames) {
    if (frame.kind === 3 && seenFrameCommit) {
      pendingResizeFrames.push(frame.index);
      continue;
    }
    if (frame.kind !== 1) continue;

    const text = frame.payload.toString("binary");
    const reset = text.includes("\x1b[0m\x1b[2J\x1b[3J\x1b[H");
    if (text.includes("\x1b[3J") && !reset) {
      failures.push(`resize reset used an unexpected clear sequence at tape frame ${frame.index}`);
    }
    if (reset && pendingResizeFrames.length === 0) {
      failures.push(`captured terminal reset without a preceding resize at tape frame ${frame.index}`);
    }
    if (reset) {
      pendingResizeFrames.length = 0;
    }
    if (text.includes("\x1b[?2026h\x1b[?25l")) seenFrameCommit = true;
  }
  if (pendingResizeFrames.length > 0) {
    failures.push(
      `resize frames ${pendingResizeFrames.join(", ")} did not commit a terminal reset`,
    );
  }
}

function assertNoPostFrameNestedSync(path: string, failures: string[]): void {
  const frames = readTapeFrames(path);
  let seenFrameCommit = false;
  let depth = 0;
  for (const frame of frames) {
    if (frame.kind !== 1) continue;
    const text = frame.payload.toString("binary");
    const tokens = [...text.matchAll(/\x1b\[\?2026[hl]/g)];
    for (const token of tokens) {
      const seq = token[0];
      if (seq === "\x1b[?2026h") {
        if (seenFrameCommit && depth > 0) {
          failures.push(`post-frame nested synchronized update at tape frame ${frame.index}`);
        }
        depth += 1;
      } else if (seq === "\x1b[?2026l") {
        if (depth > 0) depth -= 1;
      }
    }
    if (text.includes("\x1b[?2026h\x1b[?25l")) {
      seenFrameCommit = true;
    }
  }
}
