import { findLog, matchesLog, readTelemetry, type TelemetryLog } from "./telemetry-log";
/**
 * Resize cases deliver SIGWINCH through tmux and locate the inline footer by
 * structure, not by absolute terminal row.
 */
import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN, inheritedEnv } from "../evals/eval-helpers";
import { readSessionEvents } from "./session-fixtures";
import {
  type ChatCompletionsRequest,
  type FakeProvider,
  FAKE_PROVIDER_MODEL,
  chatContentText,
  parseChatRequest,
  chatCompletionSseText,
  debugArgs,
  fakeProviderFinalText,
  fakeProviderSse,
  fakeProviderToolCall,
  fakeShellRun,
  hasEmptyComposer,
  isFullTranscriptOpen,
  startFakeProvider,
  startDynamicFakeProvider,
  lastUserPrompt,
  TmuxSession,
  tmuxAvailable,
  tmuxRawPasteFlags,
} from "./tmux-helpers";
import {
  findActiveFileApprovalBlock,
  findFooterBlocks,
  isDividerRow,
  isInputRow,
  type FooterBlock,
} from "./tui-render-assertions";
import { readTapeFrames, stdoutFrames } from "./render-lab/tape";

const SKIP = !tmuxAvailable();
const TIMEOUT = 30_000;
const TEST_TEARDOWN_HEADROOM_MS = 1_000;
const FILE_APPROVAL_QUESTION = "Apply this change?";
const LARGE_SKILL_COUNT = 85;
const LARGE_SKILL_TIMEOUT = 180_000;
const RAPID_SKILL_COUNT = 4;
const RAPID_SKILL_TIMEOUT = 600_000;
const MINIMUM_RESIZE_HISTORY_LINES = 2_000;
const KEEP_LARGE_SKILL_ARTIFACTS =
  process.env.TUI_RESIZE_KEEP_ARTIFACTS === "1";

let session: TmuxSession | null = null;
const tempDirs: string[] = [];
const gateways: Array<{ stop(): void }> = [];

type TmuxCreateOptions = NonNullable<Parameters<typeof TmuxSession.create>[0]>;
type ResizeSessionOptions = TmuxCreateOptions & {
  provider?: FakeProvider | null;
  /** Merged into HOME settings.json together with the provider. */
  settings?: Record<string, unknown>;
};

/** Shell-quoted reirin invocation; shell wrappers embed it after `exec`. */
function reirinCommand(debug: Parameters<typeof debugArgs>[0] = {}): string {
  return [REIRIN_BIN, ...debugArgs(debug)].map(quoteShellPath).join(" ");
}

// reirin refuses to start without a configured model provider; sessions that
// script no model turns get an idle fake provider that fails any request.
async function createResizeSession(
  { provider, settings, ...opts }: ResizeSessionOptions = {},
): Promise<TmuxSession> {
  const env = { ...opts.env };
  let home = env.HOME;
  if (!home) {
    const root = mkdtempSync(join(tmpdir(), "reirin-resize-home-"));
    tempDirs.push(root);
    home = join(root, "home");
    env.HOME = home;
  }
  if (!provider) {
    provider = startFakeProvider([]);
    gateways.push(provider);
  }

  return TmuxSession.create({
    ...opts,
    env: { ...env, ...provider.env(home, settings) },
  });
}

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

async function launchAt(
  cols: number,
  rows: number,
  opts?: { stderrPath?: string },
): Promise<TmuxSession> {
  const s = await createResizeSession({ width: cols, height: rows, ...opts });
  await s.waitForComposer(10_000);
  return s;
}

function createStderrPath(label: string): string {
  const dir = mkdtempSync(join(tmpdir(), `reirin-resize-${label}-`));
  tempDirs.push(dir);
  return join(dir, "stderr.txt");
}

async function launchRecordedSurfaceSession(
  label: string,
  width: number,
  height: number,
  provider: FakeProvider | null = null,
): Promise<{
  active: TmuxSession;
  stderrPath: string;
}> {
  const root = realpathSync(
    mkdtempSync(join(tmpdir(), `reirin-footer-surface-${label}-`)),
  );
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(workspace, "AGENTS.md"), "# Test workspace\n");
  writeFileSync(stderrPath, "");
  tempDirs.push(root);

  const active = await createResizeSession({
    provider,
    cmd: reirinCommand({ record: join(root, "session.reirintape"), recordInput: true }),
    cwd: workspace,
    env: {
      HOME: home,
      NO_COLOR: "1",
    },
    width,
    height,
    stderrPath,
  });
  await active.waitForComposer(10_000);
  return { active, stderrPath };
}

function expectEmptyStderr(path: string): void {
  expect(readFileSync(path, "utf8")).toBe("");
}

function countOccurrences(value: string, needle: string): number {
  let count = 0;
  let offset = 0;
  while (true) {
    const next = value.indexOf(needle, offset);
    if (next < 0) return count;
    count += 1;
    offset = next + needle.length;
  }
}

function textHex(value: string): string[] {
  return Array.from(
    Buffer.from(value),
    (byte) => byte.toString(16).padStart(2, "0"),
  );
}

function gatedResizeResponse(
  first: string,
  second: string,
  final: string,
): {
  response: () => Response;
  releaseSecond(): void;
  releaseFinal(): void;
} {
  const encoder = new TextEncoder();
  let releaseSecond!: () => void;
  let releaseFinal!: () => void;
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  const secondGate = new Promise<void>((resolve) => {
    releaseSecond = resolve;
  });
  const finalGate = new Promise<void>((resolve) => {
    releaseFinal = resolve;
  });
  const event = (delta: string) =>
    encoder.encode(chatCompletionSseText([{ type: "text-delta", delta }]));

  return {
    response: () =>
      new Response(
        new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(event(first));
            timer = setInterval(() => {
              if (!closed) controller.enqueue(encoder.encode(": gated-resize-hold\n\n"));
            }, 50);
            void secondGate.then(() => {
              controller.enqueue(event(second));
              return finalGate;
            }).then(() => {
              closed = true;
              if (timer) clearInterval(timer);
              controller.enqueue(event(final));
              controller.enqueue(
                encoder.encode(
                  `${chatCompletionSseText([{
                    type: "finish",
                    finishReason: { unified: "stop", raw: "stop" },
                    usage: {
                      inputTokens: { total: 1 },
                      outputTokens: { total: 3 },
                    },
                  }])}data: [DONE]\n\n`,
                ),
              );
              controller.close();
            });
          },
          cancel() {
            closed = true;
            if (timer) clearInterval(timer);
          },
        }),
        { headers: { "content-type": "text/event-stream" } },
      ),
    releaseSecond,
    releaseFinal,
  };
}

function semanticMarkerRows(
  scrollback: string,
  markers: readonly string[],
): number[] {
  return markers.map((marker) => {
    const rows = scrollback
      .split("\n")
      .flatMap((line, row) => line.includes(marker) ? [row] : []);
    expect(rows).toHaveLength(1);
    return rows[0]!;
  });
}

function expectOrderedMarkersWithoutBlankHole(
  scrollback: string,
  markers: readonly string[],
): void {
  const lines = scrollback.split("\n");
  const rows = semanticMarkerRows(scrollback, markers);
  for (let index = 1; index < rows.length; index++) {
    expect(rows[index]).toBeGreaterThan(rows[index - 1]!);
    for (let row = rows[index - 1]! + 1; row < rows[index]!; row++) {
      expect(lines[row]!.trim().length).toBeGreaterThan(0);
    }
  }
}

function isSlashCommandRow(line: string): boolean {
  const visible = line
    .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "")
    .trimStart();
  // The selected row leads with the `❯` caret.
  return visible.replace(/^❯ /, "").startsWith("/");
}

// The cursor row leads with the `❯` caret, which marks selection with or
// without color; the bold welcome action never carries it.
function selectedSlashRow(escapes: string): string | null {
  const rows = escapes
    .split("\n")
    .filter(isSlashCommandRow);
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const line = rows[index]!;
    if (line.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "").trimStart().startsWith("❯ ")) {
      return line;
    }
  }
  return null;
}

async function waitForSelectedSlashLabel(
  active: TmuxSession,
  label: string,
  timeoutMs = 10_000,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let last: string | null = null;
  while (Date.now() < deadline) {
    last = selectedSlashRow(await active.capturePaneEscapes());
    if (last?.includes(label)) return last;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  throw new Error(
    `Timed out waiting for selected slash label ${label}; last=${last}`,
  );
}


type TraceAttempt = {
  beginIndex: number;
  endIndex: number;
  beginLine: TelemetryLog;
  lines: Array<{ index: number; text: TelemetryLog }>;
};

type ResizeCycle = {
  applyIndex: number;
  applyLine: TelemetryLog;
  cursorIndex: number;
  cursorLine: TelemetryLog;
  oldSize: { cols: number; rows: number };
  newSize: { cols: number; rows: number };
  historyRowDelta: number;
  attempt: TraceAttempt;
};

function committedTraceAttempts(path: string): TraceAttempt[] {
  const attempts: TraceAttempt[] = [];
  let current:
    | {
      beginIndex: number;
      beginLine: TelemetryLog;
      lines: Array<{ index: number; text: TelemetryLog }>;
    }
    | null = null;

  for (const [index, text] of readTelemetry(path).logs.entries()) {
    if (matchesLog(text, { scope: "frame_schedule", bodyIncludes: "attempt_begin " })) {
      current = {
        beginIndex: index,
        beginLine: text,
        lines: [{ index, text }],
      };
      continue;
    }
    if (!current) continue;
    current.lines.push({ index, text });
    if (matchesLog(text, { scope: "frame_schedule", bodyIncludes: "attempt_end outcome=committed" })) {
      attempts.push({
        ...current,
        endIndex: index,
      });
      current = null;
    } else if (matchesLog(text, { scope: "frame_schedule", bodyIncludes: "attempt_restore " })) {
      current = null;
    }
  }
  return attempts;
}

function terminalSizeTraceField(
  line: TelemetryLog,
  field: string,
): { cols: number; rows: number } {
  const match = line.body.match(new RegExp(`(?:^|\\s)${field}=(\\d+)x(\\d+)`));
  if (!match?.[1] || !match[2]) {
    throw new Error(`Missing terminal size trace field ${field}: ${line}`);
  }
  return {
    cols: Number.parseInt(match[1], 10),
    rows: Number.parseInt(match[2], 10),
  };
}

function signedTraceField(line: TelemetryLog, field: string): number {
  const match = line.body.match(new RegExp(`(?:^|\\s)${field}=(-?\\d+)`));
  if (!match?.[1]) {
    throw new Error(`Missing signed trace field ${field}: ${line}`);
  }
  return Number.parseInt(match[1], 10);
}

function committedResizeCycles(path: string): ResizeCycle[] {
  const lines = readTelemetry(path).logs;
  const attempts = committedTraceAttempts(path);
  const cycles: ResizeCycle[] = [];
  let lastApplyIndex = -1;
  for (const attempt of attempts) {
    if (!attemptHasReason(attempt, "resize")) continue;
    let applyIndex = -1;
    for (let index = attempt.beginIndex - 1; index > lastApplyIndex; index--) {
      if (lines[index] && matchesLog(lines[index]!, { scope: "resize", bodyIncludes: "apply " })) {
        applyIndex = index;
        break;
      }
    }
    if (applyIndex < 0) continue;
    let cursorIndex = -1;
    for (let index = applyIndex + 1; index < attempt.beginIndex; index++) {
      if (lines[index] && matchesLog(lines[index]!, { scope: "resize", bodyIncludes: "cursor_measure " })) {
        cursorIndex = index;
        break;
      }
    }
    for (let index = applyIndex - 1; cursorIndex < 0 && index > lastApplyIndex; index--) {
      if (lines[index] && matchesLog(lines[index]!, { scope: "resize", bodyIncludes: "cursor_measure " })) {
        cursorIndex = index;
        break;
      }
    }
    if (cursorIndex < 0) continue;
    const applyLine = lines[applyIndex]!;
    const cursorLine = lines[cursorIndex]!;
    if (!cursorLine.body.includes("valid=true")) continue;
    let committedAttempt = attempt;
    if (applyLine.body.includes("settled=false")) {
      const settledApplyIndex = lines.findIndex(
        (line, index) =>
          index > attempt.endIndex &&
          matchesLog(line, { scope: "resize", bodyIncludes: ["apply ", "settled=true"] }),
      );
      const settledAttempt = attempts.find(
        (candidate) =>
          settledApplyIndex >= 0 &&
          candidate.beginIndex > settledApplyIndex &&
          attemptHasReason(candidate, "resize"),
      );
      if (!settledAttempt) continue;
      committedAttempt = settledAttempt;
    }
    cycles.push({
      applyIndex,
      applyLine,
      cursorIndex,
      cursorLine,
      oldSize: terminalSizeTraceField(applyLine, "old"),
      newSize: terminalSizeTraceField(applyLine, "new"),
      historyRowDelta: signedTraceField(cursorLine, "history_row_delta"),
      attempt: committedAttempt,
    });
    lastApplyIndex = applyIndex;
  }
  return cycles;
}

async function waitForResizeCycle(
  tracePath: string,
  afterLine: number,
  predicate: (cycle: ResizeCycle) => boolean,
  timeoutMs = 45_000,
): Promise<ResizeCycle> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const cycle = committedResizeCycles(tracePath).find(
      (candidate) => candidate.applyIndex > afterLine && predicate(candidate),
    );
    if (cycle) return cycle;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(
    `Timed out waiting for resize cycle after line ${afterLine}.\nTrace:\n${
      JSON.stringify(readTelemetry(tracePath).logs)
    }`,
  );
}

async function waitForResizeCycles(
  tracePath: string,
  afterLine: number,
  timeoutMs = 45_000,
): Promise<ResizeCycle[]> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const cycles = committedResizeCycles(tracePath).filter(
      (cycle) => cycle.applyIndex > afterLine,
    );
    const shrink = cycles.find((cycle) =>
      cycle.oldSize.cols === 120 &&
      cycle.oldSize.rows === 34 &&
      cycle.newSize.cols === 70 &&
      cycle.newSize.rows === 24
    );
    const grow = cycles.find((cycle) =>
      cycle.oldSize.cols === 70 &&
      cycle.oldSize.rows === 24 &&
      cycle.newSize.cols === 120 &&
      cycle.newSize.rows === 34
    );
    if (shrink && grow) return [shrink, grow];
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(
    `Timed out waiting for shrink/grow resize cycles after line ${afterLine}.\nTrace:\n${
      JSON.stringify(readTelemetry(tracePath).logs)
    }`,
  );
}

function attemptLine(attempt: TraceAttempt, query: Parameters<typeof findLog>[1]): TelemetryLog | undefined {
  return attempt.lines.find(({ text }) => matchesLog(text, query))?.text;
}

function attemptHasReason(attempt: TraceAttempt, reason: string): boolean {
  const match = attempt.beginLine.body.match(/(?:^|\s)reasons=([^\s]+)/);
  return match?.[1]?.split(",").includes(reason) === true;
}

async function waitForCommittedTraceAttempt(
  tracePath: string,
  afterLine: number,
  predicate: (attempt: TraceAttempt) => boolean,
  timeoutMs = 45_000,
): Promise<TraceAttempt> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const found = committedTraceAttempts(tracePath).find((attempt) =>
      attempt.beginIndex > afterLine && predicate(attempt)
    );
    if (found) return found;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(
    `Timed out waiting for committed trace attempt after line ${afterLine}.\nTrace:\n${
      JSON.stringify(readTelemetry(tracePath).logs)
    }`,
  );
}

function numericTraceField(line: TelemetryLog, field: string): number {
  const match = line.body.match(new RegExp(`(?:^|\\s)${field}=(\\d+)`));
  if (!match?.[1]) {
    throw new Error(`Missing numeric trace field ${field}: ${line}`);
  }
  return Number.parseInt(match[1], 10);
}

async function waitForLiveScrollbackText(
  s: TmuxSession,
  needle: string,
  timeoutMs = 30_000,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let last = "";
  while (Date.now() < deadline) {
    const status = s.paneStatus();
    if (status.dead) {
      throw new Error(
        `reirin exited with status ${status.status} while waiting for ${JSON.stringify(needle)}.\nScrollback:\n${last}`,
      );
    }
    last = await s.captureFullScrollback();
    if (last.includes(needle)) return last;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error(
    `Timed out waiting for ${JSON.stringify(needle)}.\nScrollback:\n${last}`,
  );
}

async function waitForScrollbackWithoutText(
  s: TmuxSession,
  needle: string,
  timeoutMs = 10_000,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let last = "";
  while (Date.now() < deadline) {
    last = await s.captureFullScrollback();
    if (!last.includes(needle)) return last;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error(
    `Timed out waiting for scrollback to clear ${JSON.stringify(needle)}.\nScrollback:\n${last}`,
  );
}

async function waitForSettledFooter(
  s: TmuxSession,
  timeoutMs = 10_000,
): Promise<string[]> {
  const deadline = Date.now() + timeoutMs;
  let last: string[] = [];
  while (Date.now() < deadline) {
    last = await s.capturePaneGrid();
    if (findFooter(last) !== null) {
      return last;
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(`Timed out waiting for settled footer.\n${last.join("\n")}`);
}

async function waitForSkillsMenuGrid(
  s: TmuxSession,
  count: number,
  timeoutMs = 30_000,
): Promise<string[]> {
  const deadline = Date.now() + timeoutMs;
  let last: string[] = [];
  while (Date.now() < deadline) {
    last = await s.capturePaneGrid();
    const text = last.join("\n");
    if (text.includes(`Skills ${count}`) && findInlineSkillsPicker(last) !== null) {
      return last;
    }
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error(
    `Timed out waiting for skills menu with ${count} entries.\n${last.join("\n")}`,
  );
}

function expectSkillsMenuGrid(
  grid: string[],
  count: number,
  names: string[],
  cols = 120,
): void {
  const text = grid.join("\n");
  expect(text).toContain(`Skills ${count}`);
  expect(text).toContain("[All]");
  expect(text).not.toContain("[Reirin]");
  // Narrow panes keep the active source and the tabs nearest it; `…` marks the rest.
  if (cols >= 74) {
    expect(text).toContain("reirin");
    expect(text).toContain("Workspace");
    expect(text).toContain("Codex");
  } else {
    expect(text).toMatch(new RegExp(`Skills ${count}  \\[All\\]  .*…`));
  }
  // These fixture descriptions are wider than any pane, so the source column
  // drops whole for every row and the descriptions end in `…`.
  expect(text).not.toContain("reirin  Global");
  expect(grid.some((line) => /gauntlet-.*-skill-\d+\s{4}reirin-gauntlet-.*…$/.test(line.trimEnd()))).toBe(true);
  expect(names.some((name) => text.includes(name))).toBe(true);
  expect(text).not.toContain("Visible skills (");
  expect(findInlineSkillsPicker(grid)).not.toBeNull();
  expect(grid.filter(isInputRow)).toHaveLength(1);
}

function expectNoTranscriptSkillInventory(scrollback: string): void {
  expect(scrollback).not.toContain("Visible skills (");
}

function quoteShellPath(path: string): string {
  return `'${path.replaceAll("'", "'\\''")}'`;
}

type LargeSkillFixture = {
  root: string;
  home: string;
  workspace: string;
  names: string[];
};

function createSkillFixture(
  attempt: number,
  count: number,
  rootLabel: string,
  descriptionPaddingRows = 0,
): LargeSkillFixture {
  const root = realpathSync(
    mkdtempSync(join(tmpdir(), `reirin-resize-${rootLabel}-${attempt}-`)),
  );
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const skillsRoot = join(home, ".reirin", "skills");
  mkdirSync(skillsRoot, { recursive: true });
  mkdirSync(workspace, { recursive: true });
  if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);

  const fixtures = Array.from({ length: count }, (_, index) => {
    const suffix = String(index).padStart(3, "0");
    const attemptSuffix = String(attempt).padStart(3, "0");
    const attemptName = `head-a${attemptSuffix}`;
    const name = `gauntlet-${attemptName}-skill-${suffix}`;
    const marker = `reirin-gauntlet-${attemptName}-${suffix}`;
    const padding = Array.from(
      { length: descriptionPaddingRows },
      (_, row) => String.fromCharCode("a".charCodeAt(0) + row).repeat(120),
    ).join("");
    const description =
      `${marker} deterministic transcript resize fixture with stable ASCII ` +
      "content alpha 0123456789 beta 0123456789 gamma 0123456789 " +
      "delta 0123456789 epsilon 0123456789 zeta 0123456789" +
      padding;
    return { name, marker, description };
  });
  const creationOrder = attempt % 2 === 0
    ? [...fixtures].reverse()
    : fixtures;
  for (const fixture of creationOrder) {
    const dir = join(skillsRoot, fixture.name);
    mkdirSync(dir, { recursive: true });
    writeFileSync(
      join(dir, "SKILL.md"),
      [
        "---",
        `name: ${fixture.name}`,
        `description: ${fixture.description}`,
        "---",
        "",
        `# ${fixture.name}`,
        "",
        "Deterministic resize coverage fixture.",
        "",
      ].join("\n"),
    );
  }

  return {
    root,
    home: realpathSync(home),
    workspace: realpathSync(workspace),
    names: fixtures.map(({ name }) => name),
  };
}

function createLargeSkillFixture(attempt: number): LargeSkillFixture {
  return createSkillFixture(attempt, LARGE_SKILL_COUNT, "large-skills");
}

async function waitForTraceText(
  tracePath: string,
  query: Parameters<typeof findLog>[1],
  timeoutMs = 30_000,
  pollIntervalMs = 50,
): Promise<TelemetryLog[]> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const logs = readTelemetry(tracePath).logs;
    if (findLog(logs, query)) return logs;
    // The real TUI subprocess has no in-process telemetry subscription.
    await Bun.sleep(pollIntervalMs);
  }
  throw new Error(`Timed out waiting for ${JSON.stringify(query)}.\n${JSON.stringify(readTelemetry(tracePath).logs)}`);
}

async function waitForTraceCount(
  tracePath: string,
  query: Parameters<typeof findLog>[1],
  minimumCount: number,
  timeoutMs = 30_000,
): Promise<TelemetryLog[]> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const logs = readTelemetry(tracePath).logs;
    if (logs.filter((log) => matchesLog(log, query)).length >= minimumCount) return logs;
    // The real TUI subprocess has no in-process telemetry subscription.
    await Bun.sleep(50);
  }
  throw new Error(`Timed out waiting for ${minimumCount} copies of ${JSON.stringify(query)}.\n${JSON.stringify(readTelemetry(tracePath).logs)}`);
}

async function waitForTapeOutputCount(
  tapePath: string,
  text: string,
  minimumCount: number,
  timeoutMs = 30_000,
): Promise<number> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const output = Buffer.concat(
      stdoutFrames(tapePath).map((frame) => frame.payload),
    ).toString();
    const count = countOccurrences(output, text);
    if (count >= minimumCount) return count;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(
    `Timed out waiting for ${minimumCount} copies of ${JSON.stringify(text)} in the tape.`,
  );
}

async function waitForQueuedPromptBytes(
  tracePath: string,
  timeoutMs = 30_000,
): Promise<number> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const logs = readTelemetry(tracePath).logs;
    const latest = logs.filter((log) => log.scope === "worker")
      .flatMap((log) => [...log.body.matchAll(/queued prompt bytes=(\d+)/g)]).at(-1);
    if (latest?.[1]) return Number.parseInt(latest[1], 10);
    // The real TUI subprocess has no in-process telemetry subscription.
    await Bun.sleep(100);
  }
  throw new Error(
    `Timed out waiting for queued prompt bytes.\nTrace:\n${
      JSON.stringify(readTelemetry(tracePath).logs)
    }`,
  );
}

async function waitForSubmittedUserText(
  gateway: ReturnType<typeof startFakeProvider>,
  tracePath: string,
  stderrPath: string,
  timeoutMs = 60_000,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  while (gateway.requests.length === 0 && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  const gatewayRequest = gateway.requests[0];
  if (!gatewayRequest) {
    throw new Error(
      `Gateway request not received.\nTrace:\n${JSON.stringify(readTelemetry(tracePath).logs)}\nStderr:\n${
        readFileSync(stderrPath, "utf8")
      }`,
    );
  }

  return lastUserPrompt(gatewayRequest.body);
}

async function waitForGatewayRequestCount(
  gateway: ReturnType<typeof startFakeProvider>,
  count: number,
  timeoutMs = 10_000,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (gateway.requests.length < count && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  expect(gateway.requests.length).toBeGreaterThanOrEqual(count);
}

function committedResizeFrameCount(tracePath: string): number {
  if (!existsSync(tracePath)) return 0;
  return committedTraceAttempts(tracePath).filter((attempt) =>
    attemptHasReason(attempt, "resize")
  ).length;
}

async function waitForCommittedResizeFrame(
  tracePath: string,
  previousCount: number,
  timeoutMs = 10_000,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (committedResizeFrameCount(tracePath) > previousCount) return;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  throw new Error(
    `Timed out waiting for a committed resize frame.\nTrace:\n${
      JSON.stringify(readTelemetry(tracePath).logs)
    }`,
  );
}

async function waitForResizeAndInputTapeFrames(
  tapePath: string,
  startFrame: number,
  input: Buffer,
  timeoutMs = 10_000,
): Promise<ReturnType<typeof readTapeFrames>> {
  const deadline = Date.now() + timeoutMs;
  let frames: ReturnType<typeof readTapeFrames> = [];
  while (Date.now() < deadline) {
    try {
      frames = readTapeFrames(tapePath).slice(startFrame);
      const hasResize = frames.some((frame) => frame.kind === 3);
      const hasInput = frames.some((frame) =>
        frame.kind === 2 && frame.payload.includes(input)
      );
      if (hasResize && hasInput) return frames;
    } catch (error) {
      if (
        !(error instanceof Error) ||
        !error.message.startsWith("truncated tape frame")
      ) throw error;
    }
    await Bun.sleep(25);
  }
  throw new Error(
    `Timed out waiting for resize and input tape frames. Recorded kinds: ${
      frames.map((frame) => frame.kind).join(",")
    }`,
  );
}

function sendRawTmuxBytes(
  session: TmuxSession,
  bufferSuffix: string,
  bytes: Buffer,
): void {
  const buffer = `${session.name}-${bufferSuffix}`;
  execFileSync("tmux", ["load-buffer", "-b", buffer, "-"], {
    input: bytes,
    stdio: ["pipe", "pipe", "pipe"],
  });
  execFileSync("tmux", [
    "paste-buffer",
    ...tmuxRawPasteFlags(),
    "-d",
    "-b",
    buffer,
    "-t",
    session.name,
  ]);
}

function startFileApprovalGateway() {
  const gateway = startFakeProvider([
    fakeProviderToolCall(
      "resize_file_1",
      "write_file",
      {
        path: "resize-approved.txt",
        content: [
          "preview-one",
          "preview-two",
          "preview-three",
          "preview-four",
          "preview-five",
          "preview-six",
          "preview-seven",
          "preview-eight",
          "preview-nine",
          "",
        ].join("\n"),
      },
    ),
    fakeProviderFinalText("resize denial complete"),
  ]);
  gateways.push(gateway);
  return gateway;
}

function createFileApprovalRoot() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-resize-file-approval-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".reirin", "settings.json"),
    JSON.stringify({ sandbox: "none", permission_mode: "ask", permission: {} }),
  );
  tempDirs.push(root);
  return {
    root,
    home: realpathSync(home),
    workspace: realpathSync(workspace),
  };
}

async function waitForMarkersOnDistinctRows(
  s: TmuxSession,
  first: string,
  second: string,
  timeoutMs = 10_000,
): Promise<string[]> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const grid = await s.capturePaneGrid();
    const firstRow = grid.findIndex((line) => line.includes(first));
    const secondRow = grid.findIndex((line) => line.includes(second));
    if (firstRow >= 0 && secondRow >= 0 && firstRow !== secondRow) return grid;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }

  const final = await s.capturePaneGrid();
  throw new Error(
    `Timed out waiting for distinct marker rows: ${first}, ${second}\n${final.join("\n")}`,
  );
}

async function enterHardNewlineInput(
  s: TmuxSession,
  first: string,
  second: string,
): Promise<void> {
  await s.sendLiteral(first);
  await s.sendKeys("-H 1b 0d");
  await s.sendLiteral(second);
  await waitForMarkersOnDistinctRows(s, first, second);
}

async function recoverActiveInput(
  s: TmuxSession,
  markers: string[],
): Promise<void> {
  await s.resizeWindow(80, 24, 500);
  for (const marker of markers) {
    await s.waitForText(marker, 5_000);
  }
  expect(findFooter(await s.capturePaneGrid())).not.toBeNull();
}

function findFooter(grid: string[]): FooterBlock | null {
  return findFooterBlocks(grid).at(-1) ?? null;
}

type InlinePicker = { input: number; divider: number; header: number; hint: number };

// An attached inline picker: the editable input row, the rule separating it
// from the options, the header, exactly one caret-selected row, then one blank
// gap above the hint row that ends the painted surface.
function findInlinePicker(
  grid: string[],
  header: number,
  hintText: string,
): InlinePicker | null {
  if (header <= 1 || !isDividerRow(grid[header - 1]!)) return null;
  const input = header - 2;
  if (!isInputRow(grid[input]!)) return null;
  const hint = grid.findLastIndex((line) => line.trim().length > 0);
  if (hint <= header + 1 || !grid[hint]!.includes(hintText)) return null;
  if (grid[hint - 1]!.trim().length > 0) return null;
  const options = grid.slice(header + 1, hint - 1);
  if (options.filter((line) => line.startsWith("❯ ")).length !== 1) return null;
  if (options.some(isDividerRow)) return null;
  return { input, divider: header - 1, header, hint };
}

function findInlineSkillsPicker(grid: string[]): InlinePicker | null {
  const header = grid.findIndex((line) => line.includes("Skills "));
  return findInlinePicker(grid, header, "esc close");
}

function findInlineHelpPicker(grid: string[]): InlinePicker | null {
  const header = grid.findIndex((line) => /^Commands [1-9]\d*\s+\[All\]/.test(line));
  if (!grid.slice(header + 1).some((line) =>
    /^(?:❯ | {2})\/help\s+show available slash commands\s*$/.test(line)
  )) return null;
  return findInlinePicker(grid, header, "enter open");
}

async function runLargeSkillResizeAttempt(attempt: number): Promise<string> {
  const fixture = createLargeSkillFixture(attempt);
  const shrinkRows = attempt === 1 ? 24 : 16;
  const tracePath = join(fixture.root, "telemetry.jsonl");
  const stderrPath = join(fixture.root, "stderr.log");
  const tapePath = join(fixture.root, "session.reirintape");
  const paneBeforeShrinkPath = join(fixture.root, "pane-before-shrink.txt");
  const paneAfterShrinkPath = join(fixture.root, "pane-after-shrink.txt");
  const scrollbackBeforeShrinkPath = join(
    fixture.root,
    "scrollback-before-shrink.txt",
  );
  const scrollbackAfterShrinkPath = join(
    fixture.root,
    "scrollback-after-shrink.txt",
  );
  const panePath = join(fixture.root, "pane-final.txt");
  const scrollbackPath = join(fixture.root, "scrollback-final.txt");
  const statusPath = join(fixture.root, "pane-status.json");
  writeFileSync(stderrPath, "");
  writeFileSync(
    join(fixture.root, "commands.txt"),
    [
      `cwd=${fixture.workspace}`,
      `HOME=${fixture.home}`,
      `binary=${REIRIN_BIN}`,
      "tmux_size=120x34",
      "tmux_remain_on_exit=on",
      `minimum_history_lines=${MINIMUM_RESIZE_HISTORY_LINES}`,
      "1. /skills list",
      `2. tmux resize-window 70x${shrinkRows}`,
      "3. tmux resize-window 120x34",
      "4. wait for retained footer-only commit",
      "5. /skills list",
      "",
    ].join("\n"),
  );

  let s: TmuxSession | null = null;
  try {
    s = await createResizeSession({
      cmd: reirinCommand({
        record: tapePath,
        recordInput: true,
        logLevel: "debug",
        telemetryLog: tracePath,
        logScopes:
          "frame_schedule,frame_plan,frame_diff,frame_commit,scroll,resize,input",
      }),
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        NO_COLOR: "1",
      },
      width: 120,
      height: 34,
      stderrPath,
      remainOnExit: true,
      minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
    });
    session = s;
    const historyLimit = s.historyLimit();
    expect(historyLimit).toBeGreaterThanOrEqual(MINIMUM_RESIZE_HISTORY_LINES);
    await s.waitForComposer(10_000);

    const menuHeading = `Skills ${LARGE_SKILL_COUNT}`;
    await s.sendText("/skills list");
    const beforeShrinkGrid = await waitForSkillsMenuGrid(
      s,
      LARGE_SKILL_COUNT,
      30_000,
    );
    expectSkillsMenuGrid(beforeShrinkGrid, LARGE_SKILL_COUNT, fixture.names);
    const beforeShrinkScrollback = await s.captureFullScrollback();
    expectNoTranscriptSkillInventory(beforeShrinkScrollback);
    writeFileSync(paneBeforeShrinkPath, (await s.capturePane()) + "\n");
    writeFileSync(scrollbackBeforeShrinkPath, beforeShrinkScrollback);
    expect(s.paneStatus().dead).toBe(false);

    const beforeShrink = readTelemetry(tracePath).logs.length - 1;
    await s.resizeWindow(70, shrinkRows, 250);
    const shrinkAttempt = await waitForCommittedTraceAttempt(
      tracePath,
      beforeShrink,
      (candidate) => attemptHasReason(candidate, "resize"),
    );
    expect(s.paneSize()).toEqual({ cols: 70, rows: shrinkRows });
    expect(shrinkAttempt.beginLine.body).toContain("resize");
    const shrinkCycle = await waitForResizeCycle(tracePath, beforeShrink, (cycle) =>
      cycle.oldSize.cols === 120 &&
      cycle.oldSize.rows === 34 &&
      cycle.newSize.cols === 70 &&
      cycle.newSize.rows === shrinkRows
    );
    expect(shrinkCycle.historyRowDelta).toBeGreaterThanOrEqual(0);
    expect(attemptLine(shrinkAttempt, { scope: "frame_diff", bodyIncludes: "attempt_result " })?.body).toContain(
      "shadow_state=committed",
    );
    expect(attemptLine(shrinkAttempt, { scope: "scroll", bodyIncludes: "transcript_transition_finalize " })?.body).toContain(
      "body_disposition=paint",
    );
    expect(attemptLine(shrinkAttempt, { scope: "resize", bodyIncludes: "tmux_clear_history_complete" })).toBeUndefined();
    const shrinkGrid = await waitForSkillsMenuGrid(s, LARGE_SKILL_COUNT);
    expectSkillsMenuGrid(shrinkGrid, LARGE_SKILL_COUNT, fixture.names, 70);
    const shrinkScrollback = await s.captureFullScrollback();
    writeFileSync(paneAfterShrinkPath, (await s.capturePane()) + "\n");
    writeFileSync(scrollbackAfterShrinkPath, shrinkScrollback);
    expectNoTranscriptSkillInventory(shrinkScrollback);
    expect(s.paneStatus()).toEqual({ dead: false, status: null });
    expect(s.isPaneAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");

    const beforeGrow = readTelemetry(tracePath).logs.length - 1;
    await s.resizeWindow(120, 34, 250);
    const growAttempt = await waitForCommittedTraceAttempt(
      tracePath,
      beforeGrow,
      (candidate) => attemptHasReason(candidate, "resize"),
    );
    expect(s.paneSize()).toEqual({ cols: 120, rows: 34 });
    expect(attemptLine(growAttempt, { scope: "frame_diff", bodyIncludes: "attempt_result " })?.body).toContain(
      "shadow_state=committed",
    );
    expect(attemptLine(growAttempt, { scope: "scroll", bodyIncludes: "transcript_transition_commit " })?.body).toContain(
      "state=stable",
    );
    const growGrid = await waitForSkillsMenuGrid(s, LARGE_SKILL_COUNT);
    expectSkillsMenuGrid(growGrid, LARGE_SKILL_COUNT, fixture.names);
    const growScrollback = await s.captureFullScrollback();
    expectNoTranscriptSkillInventory(growScrollback);

    await s.sendKeys("C-[");
    const restoredPane = await s.waitForPane((pane) => {
      const grid = pane.split("\n");
      return (
        pane.includes("reirin") &&
        !pane.includes("↑↓ navigate") &&
        findFooter(grid) !== null
      );
    }, 5_000);
    expect(findFooter(restoredPane.split("\n"))).not.toBeNull();
    await s.sendText("/skills list");
    const finalGrid = await waitForSkillsMenuGrid(s, LARGE_SKILL_COUNT);
    expectSkillsMenuGrid(finalGrid, LARGE_SKILL_COUNT, fixture.names);
    const scrollback = await s.captureFullScrollback();
    expect(scrollback).toContain(menuHeading);
    expectNoTranscriptSkillInventory(scrollback);
    const scrollbackLines = scrollback.replace(/\n$/, "").split("\n").length;
    expect(scrollbackLines).toBeLessThan(historyLimit / 2);
    expect(finalGrid.filter(isInputRow)).toHaveLength(1);
    expect(findInlineSkillsPicker(finalGrid)).not.toBeNull();
    expect(s.paneStatus()).toEqual({ dead: false, status: null });
    expect(s.isPaneAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    const trace = readTelemetry(tracePath).logs;
    expect(findLog(trace, { bodyIncludes: "InvalidFrameScrollPlan" })).toBeUndefined();
    expect(findLog(trace, { scope: "frame_schedule", bodyIncludes: "attempt_restore outcome=error" })).toBeUndefined();
    expect(existsSync(tapePath)).toBe(true);
    expect(readFileSync(tapePath).byteLength).toBeGreaterThan(0);

    writeFileSync(panePath, (await s.capturePane()) + "\n");
    writeFileSync(scrollbackPath, scrollback);
    writeFileSync(
      statusPath,
      JSON.stringify(
        {
          pane: s.paneStatus(),
          size: s.paneSize(),
          historyLimit,
          scrollbackLines,
        },
        null,
        2,
      ) + "\n",
    );
    return fixture.root;
  } catch (err) {
    if (s) {
      writeFileSync(panePath, (await s.capturePane()) + "\n");
      writeFileSync(scrollbackPath, await s.captureFullScrollback());
      writeFileSync(
        statusPath,
        JSON.stringify({ pane: s.paneStatus(), size: s.paneSize() }, null, 2) +
          "\n",
      );
    }
    throw err;
  } finally {
    if (s) await s.kill();
    if (session === s) session = null;
  }
}

type RapidSkillAttemptResult = {
  root: string;
  delayMs: number;
  attempt: number;
};

function retainTempDir(path: string): void {
  const index = tempDirs.indexOf(path);
  if (index >= 0) tempDirs.splice(index, 1);
}

async function runRapidSkillResizeAttempt(
  delayMs: number,
  attempt: number,
): Promise<RapidSkillAttemptResult> {
  const fixture = createSkillFixture(
    attempt,
    RAPID_SKILL_COUNT,
    `rapid-${delayMs}ms`,
    3,
  );
  const tracePath = join(fixture.root, "telemetry.jsonl");
  const stderrPath = join(fixture.root, "stderr.log");
  const tapePath = join(fixture.root, "session.reirintape");
  const panePath = join(fixture.root, "pane-final.txt");
  const scrollbackPath = join(fixture.root, "scrollback-final.txt");
  const classificationPath = join(fixture.root, "classification.json");
  writeFileSync(stderrPath, "");
  writeFileSync(
    join(fixture.root, "commands.txt"),
    [
      `cwd=${fixture.workspace}`,
      `HOME=${fixture.home}`,
      `binary=${REIRIN_BIN}`,
      `inter_resize_delay_ms=${delayMs}`,
      "tmux_size=120x34",
      "1. /skills list",
      "2. tmux resize-window 70x24",
      `3. wait ${delayMs} ms`,
      "4. tmux resize-window 120x34",
      "5. /skills list",
      "",
    ].join("\n"),
  );

  let s: TmuxSession | null = null;
  try {
    s = await createResizeSession({
      cmd: reirinCommand({
        record: tapePath,
        recordInput: true,
        logLevel: "debug",
        telemetryLog: tracePath,
        logScopes:
          "frame_schedule,frame_plan,frame_diff,frame_commit,scroll,resize,input",
      }),
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        NO_COLOR: "1",
      },
      width: 120,
      height: 34,
      stderrPath,
      remainOnExit: true,
      minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
    });
    session = s;
    await s.waitForComposer(10_000);

    await s.sendText("/skills list");
    const beforeGrid = await waitForSkillsMenuGrid(s, RAPID_SKILL_COUNT);
    expectSkillsMenuGrid(beforeGrid, RAPID_SKILL_COUNT, fixture.names);
    const beforeScrollback = await s.captureFullScrollback();
    expectNoTranscriptSkillInventory(beforeScrollback);
    writeFileSync(join(fixture.root, "scrollback-before-shrink.txt"), beforeScrollback);

    const beforeShrink = readTelemetry(tracePath).logs.length - 1;
    await s.resizeWindow(70, 24, delayMs);
    writeFileSync(
      join(fixture.root, "scrollback-after-shrink-signal.txt"),
      await s.captureFullScrollback(),
    );
    await s.resizeWindow(120, 34, 250);
    const [shrink, grow] = await waitForResizeCycles(tracePath, beforeShrink);
    expect(s.paneSize()).toEqual({ cols: 120, rows: 34 });

    const growCommit = attemptLine(grow.attempt, { scope: "scroll", bodyIncludes: "transcript_transition_commit " });
    expect(growCommit?.body).toContain("state=stable");
    const growGrid = await waitForSkillsMenuGrid(s, RAPID_SKILL_COUNT);
    expectSkillsMenuGrid(growGrid, RAPID_SKILL_COUNT, fixture.names);
    const growScrollback = await s.captureFullScrollback();
    expectNoTranscriptSkillInventory(growScrollback);
    writeFileSync(join(fixture.root, "scrollback-after-grow.txt"), growScrollback);

    expect(attemptLine(shrink.attempt, { scope: "scroll", bodyIncludes: "transcript_transition_finalize " })?.body).toContain(
      "body_disposition=paint",
    );
    expect(attemptLine(grow.attempt, { scope: "scroll", bodyIncludes: "transcript_transition_finalize " })?.body).toContain(
      "body_disposition=paint",
    );
    expect(attemptLine(shrink.attempt, { scope: "frame_diff", bodyIncludes: "attempt_result " })?.body).toContain(
      "shadow_state=committed",
    );
    expect(attemptLine(grow.attempt, { scope: "frame_diff", bodyIncludes: "attempt_result " })?.body).toContain(
      "shadow_state=committed",
    );
    expect(attemptLine(shrink.attempt, { scope: "resize", bodyIncludes: "tmux_clear_history_complete" })?.body).toContain(
      "tmux_clear_history_complete",
    );
    expect(attemptLine(grow.attempt, { scope: "resize", bodyIncludes: "tmux_clear_history_complete" })?.body).toContain(
      "tmux_clear_history_complete",
    );

    await s.sendKeys("C-[");
    const dismissed = await s.waitForPane(
      (pane) => {
        const grid = pane.replace(/\n$/, "").split("\n");
        return pane.includes("reirin") &&
          !pane.includes("↑↓ navigate") &&
          findFooter(grid) !== null;
      },
      5_000,
    );
    expect(findFooter(dismissed.replace(/\n$/, "").split("\n"))).not.toBeNull();
    await s.sendText("/skills list");
    const finalGrid = await waitForSkillsMenuGrid(s, RAPID_SKILL_COUNT);
    expectSkillsMenuGrid(finalGrid, RAPID_SKILL_COUNT, fixture.names);
    const finalScrollback = await s.captureFullScrollback();
    expectNoTranscriptSkillInventory(finalScrollback);
    expect(finalGrid.filter(isInputRow)).toHaveLength(1);
    expect(findInlineSkillsPicker(finalGrid)).not.toBeNull();
    expect(s.paneStatus()).toEqual({ dead: false, status: null });
    expect(s.isPaneAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    const trace = readTelemetry(tracePath).logs;
    expect(findLog(trace, { bodyIncludes: "InvalidFrameScrollPlan" })).toBeUndefined();
    expect(findLog(trace, { scope: "frame_schedule", bodyIncludes: "attempt_restore outcome=error" })).toBeUndefined();

    writeFileSync(panePath, (await s.capturePane()) + "\n");
    writeFileSync(scrollbackPath, finalScrollback);
    writeFileSync(
      classificationPath,
      JSON.stringify(
        {
          delayMs,
          attempt,
          shrink: {
            apply: shrink.applyLine,
            cursor: shrink.cursorLine,
            historyRowDelta: shrink.historyRowDelta,
          },
          grow: {
            apply: grow.applyLine,
            cursor: grow.cursorLine,
            historyRowDelta: grow.historyRowDelta,
            commit: growCommit,
          },
        },
        null,
        2,
      ) + "\n",
    );
    return { root: fixture.root, delayMs, attempt };
  } catch (error) {
    retainTempDir(fixture.root);
    writeFileSync(
      classificationPath,
      JSON.stringify(
        {
          delayMs,
          attempt,
          error: error instanceof Error ? error.message : String(error),
        },
        null,
        2,
      ) + "\n",
    );
    if (s) {
      writeFileSync(panePath, (await s.capturePane()) + "\n");
      writeFileSync(scrollbackPath, await s.captureFullScrollback());
    }
    throw error;
  } finally {
    if (s) await s.kill();
    if (session === s) session = null;
  }
}

describe.skipIf(SKIP)("tui: resize", () => {

  test(
    "settled resize replays a long assistant transcript from the header",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-resize-long-transcript-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      tempDirs.push(root);
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const markers = Array.from(
        { length: 48 },
        (_, index) => `LONG_RESIZE_REPLAY_MARKER_${String(index).padStart(3, "0")}`,
      );
      const response = markers
        .map(
          (marker) =>
            `${marker} keeps this assistant transcript taller than the terminal viewport.`,
        )
        .join("\n");
      const gateway = startFakeProvider([fakeProviderFinalText(response)]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: `sh -c ${quoteShellPath(
          `printf 'PRE_LAUNCH_MARKER_long_resize\\n'; exec ${reirinCommand({
            logLevel: "debug",
            telemetryLog: tracePath,
            logScopes: "frame_schedule,frame_diff,frame_commit,scroll,resize",
          })}`,
        )}`,
        cwd: workspace,
        provider: gateway,
        env: {
          HOME: home,
          NO_COLOR: "1",
        },
        width: 120,
        height: 34,
        stderrPath,
        remainOnExit: true,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      await session.waitForComposer(10_000);
      await session.sendText("render the long resize transcript");
      await waitForLiveScrollbackText(session, markers.at(-1)!, 30_000);

      const beforeResize = readTelemetry(tracePath).logs.length - 1;
      await session.resizeWindow(72, 24, 500);
      await waitForCommittedTraceAttempt(
        tracePath,
        beforeResize,
        (candidate) => attemptHasReason(candidate, "resize"),
      );

      const scrollback = await waitForScrollbackWithoutText(
        session,
        "PRE_LAUNCH_MARKER_",
      );
      expect(scrollback.match(/reirin (?:[0-9a-f]{12}|unknown)\b/g)).toHaveLength(1);
      expect(countOccurrences(scrollback, "Type a request below to get started.")).toBe(1);
      expectOrderedMarkersWithoutBlankHole(scrollback, markers);
      const grid = await waitForSettledFooter(session);
      expect(findFooterBlocks(grid)).toHaveLength(1);
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    LARGE_SKILL_TIMEOUT,
  );

  test(
    "live command resize preserves current grouped scrollback while output is folded",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-resize-live-command-scrollback-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      const tapePath = join(root, "session.reirintape");
      const preReirinMarker = "PRE_LAUNCH_RESIZE_STREAM_MARKER";
      const finalResponse = "RESIZE_STREAM_FINAL_RESPONSE";
      tempDirs.push(root);
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }),
      );
      writeFileSync(stderrPath, "");

      const command =
        "for i in $(seq 1 96); do printf 'resize-stream-marker %03d\\n' \"$i\"; sleep 0.03; done";
      const gateway = startFakeProvider([
        fakeShellRun("resize-live-command", command, { timeout_ms: 600_000 }),
        fakeProviderFinalText(finalResponse),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: `sh -c ${quoteShellPath(
          `printf '${preReirinMarker}\\n'; exec ${reirinCommand({
            record: tapePath,
            recordInput: true,
            logLevel: "debug",
            telemetryLog: tracePath,
            logScopes: "frame_schedule,frame_diff,frame_commit,scroll,resize",
          })}`,
        )}`,
        cwd: workspace,
        provider: gateway,
        env: {
          HOME: home,
          NO_COLOR: "1",
        },
        width: 110,
        height: 32,
        stderrPath,
        remainOnExit: true,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      await session.waitForComposer(10_000);
      await session.sendText("stream the resize marker command");
      await session.waitForText("Running for i in $(seq 1 96)", TIMEOUT);

      const resizeCount = committedResizeFrameCount(tracePath);
      await new Promise((resolve) => setTimeout(resolve, 350));
      await session.resizeWindow(64, 16, 250);
      await waitForCommittedResizeFrame(tracePath, resizeCount);
      await waitForLiveScrollbackText(session, finalResponse, TIMEOUT);
      // Completion leaves one folded summary; command output is full-view only.
      const scrollback = await session.waitForStableScrollback(
        (text) => text.includes(finalResponse) && text.includes("▸ Ran 1 command"),
        TIMEOUT,
      );
      expect(scrollback.match(/reirin (?:[0-9a-f]{12}|unknown)\b/g)).toHaveLength(1);
      expect(countOccurrences(scrollback, "Type a request below to get started.")).toBe(1);
      expect(scrollback).toContain("stream the resize marker command");
      expect(scrollback).not.toContain(preReirinMarker);
      expect(scrollback).not.toContain("Progress");
      expect(countOccurrences(scrollback, "▸ Ran 1 command")).toBe(1);
      expect(scrollback).not.toContain("resize-stream-marker 001");
      expect(scrollback).not.toContain("resize-stream-marker 096");
      expect(scrollback).toContain(finalResponse);
      expect(gateway.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(findLog(readTelemetry(tracePath).logs, { bodyIncludes: "InvalidFrameScrollPlan" })).toBeUndefined();
      expect(readFileSync(tapePath).byteLength).toBeGreaterThan(0);
      const grid = await waitForSettledFooter(session);
      expect(findFooterBlocks(grid)).toHaveLength(1);
      expect(session.isPaneAlive()).toBe(true);

      await session.sendKeys("C-o");
      await session.waitForPane(isFullTranscriptOpen, 5_000);
      await session.sendKeys("End");
      await session.waitForPane((pane) => isFullTranscriptOpen(pane) && pane.includes(finalResponse), 5_000);
      await session.sendKeys("PPage");
      await session.waitForPane(
        (pane) => isFullTranscriptOpen(pane) && pane.includes("resize-stream-marker 096"),
        5_000,
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "compact progress retains mixed outcomes and animates through resize without losing full reads",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-compact-progress-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const releasePath = join(workspace, ".release-held");
      tempDirs.push(root);
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".reirin", "settings.json"), JSON.stringify({
        sandbox: "none", permission_mode: "full-access", animations: "full",
      }));
      writeFileSync(stderrPath, "");
      writeFileSync(join(workspace, "first.txt"), "COMPACT_READ_FIRST\n");
      writeFileSync(join(workspace, "second.txt"), "COMPACT_READ_SECOND\n");
      writeFileSync(join(workspace, "held.sh"), [
        "printf 'COMPACT_HELD_OUTPUT\\n'",
        "while [ ! -f .release-held ]; do sleep 0.05; done",
        "",
      ].join("\n"));
      const gateway = startFakeProvider([
        fakeProviderToolCall("compact-read-first", "read_file", { path: "first.txt" }),
        fakeProviderToolCall("compact-read-second", "read_file", { path: "second.txt" }),
        fakeProviderToolCall("compact-write", "write_file", {
          path: "written.txt", content: "COMPACT_WRITTEN\n",
        }),
        fakeShellRun("compact-failure", "exit 7", { profile: "clean" }),
        fakeShellRun("compact-held", "sh held.sh", {
          profile: "clean", timeout_ms: 60_000,
        }),
        fakeProviderFinalText("COMPACT_PROGRESS_COMPLETE"),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: reirinCommand({ record: join(root, "progress.reirintape") }),
        cwd: workspace, provider: gateway,
        width: 120, height: 40, isolated: true, stderrPath,
        env: { HOME: home, NO_COLOR: "1" },
      });
      const active = session;
      // Settled calls fold to one transcript row; the running call is a band
      // row above the composer with its elapsed time.
      const header = "▸ Read 2 files, edited 1 file";
      // The folded summary appends wall time only for a long enough batch.
      const elapsedSuffix = String.raw`(?:  (?:\d+(?:\.\d)?s|\d+m\d{2}s))?`;
      const runningSummary = new RegExp(`^${header}, ran 1 command  ✗ 1 failed${elapsedSuffix}$`);
      const completedSummary = new RegExp(`^${header}, ran 2 commands  ✗ 1 failed${elapsedSuffix}$`);
      const rows = (pane: string) => pane.split("\n").map(row => row.trimEnd());
      // The band row is static; the turn status row is the one animated indicator.
      const bandPattern = /^▸ Running sh held\.sh +\d+:\d\d$/m;
      const runningPattern = /^([⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]) Running {2}\d+:\d\d/m;
      // A just-settled marker shows ✓/✗ for the 360 ms `marker_settle`
      // before its resting `▸` returns; captures wait out that window.
      const settlingMarker = /^[✓✗] /m;
      const isSettledCompact = (pane: string, summary: RegExp) =>
        !settlingMarker.test(pane) && rows(pane).some(row => summary.test(row));
      const isRunningCompact = (pane: string) =>
        isSettledCompact(pane, runningSummary) && bandPattern.test(pane) && runningPattern.test(pane);
      const assertCompact = (pane: string, running: boolean) => {
        const grid = rows(pane);
        const summaryRows = grid.filter(row => row.startsWith(header));
        expect(summaryRows).toHaveLength(1);
        expect(summaryRows[0]).toMatch(running ? runningSummary : completedSummary);
        expect(pane).not.toContain("Progress");
        expect(pane).not.toContain("COMPACT_READ_");
        expect(pane).not.toContain("tool calls");
        expect(pane).not.toContain("▸ Read first.txt");
        expect(pane).not.toMatch(/^ *[├└]/m);
        if (running) {
          expect(pane).toMatch(bandPattern);
          expect(pane).toMatch(runningPattern);
          expect(grid.filter(row => row.includes("Running sh held.sh"))).toHaveLength(1);
          expect(pane.match(/[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]/g) ?? []).toHaveLength(1);
        } else {
          expect(pane).not.toContain("Running sh held.sh");
        }
        expect(active.isPaneAlive()).toBe(true);
        expectEmptyStderr(stderrPath);
      };
      const captureAnimationChange = async () => {
        const first = await active.waitForPane(isRunningCompact, 10_000);
        assertCompact(first, true);
        const firstGlyph = first.match(runningPattern)![1];
        const next = await active.waitForPane(pane =>
          isRunningCompact(pane) && pane.match(runningPattern)?.[1] !== firstGlyph, 5_000);
        assertCompact(next, true);
        expect(next.match(runningPattern)![1]).not.toBe(firstGlyph);
      };
      try {
        await active.waitForComposer(10_000);
        await active.sendText("Exercise the prepared mixed progress fixture.");
        await captureAnimationChange();
        expect(readFileSync(join(workspace, "written.txt"), "utf8")).toBe("COMPACT_WRITTEN\n");
        expect(gateway.requests).toHaveLength(5);
        await active.resizeWindow(80, 28);
        await captureAnimationChange();
        await active.resizeWindow(120, 48);
        await captureAnimationChange();

        writeFileSync(releasePath, "");
        const completed = await active.waitForPane(pane =>
          pane.includes("COMPACT_PROGRESS_COMPLETE") && isSettledCompact(pane, completedSummary), 10_000);
        assertCompact(completed, false);
        expect(gateway.requests).toHaveLength(6);

        await active.sendKeys("C-o");
        const full = await active.waitForPane(pane =>
          isFullTranscriptOpen(pane) && pane.includes("COMPACT_READ_FIRST"),
        10_000);
        // Viewer entry heads end with their local wall time; compare the content before it.
        const fullRows = rows(full).map(row => row.replace(/ {2,}\d{2}:\d{2}:\d{2}$/, ""));
        expect(fullRows).toContain("▸ 5 tool calls  2 read  2 commands  1 write  ✗ 1 failed");
        expect(fullRows).toContain("  ├ Read first.txt");
        expect(fullRows).toContain("  ├ Read second.txt");
        expect(fullRows).toContain("  ├ Wrote written.txt +1");
        expect(fullRows).toContain("  ├ Exited 7 exit 7");
        expect(fullRows).toContain("  └ Ran sh held.sh");
        expect(full).toContain("COMPACT_READ_FIRST");
        expect(full).toContain("COMPACT_READ_SECOND");
        expect(full).toContain("COMPACT_HELD_OUTPUT");
        expect(full).not.toContain("● Progress");
        await active.sendKeys("Escape");
        const restored = await active.waitForPane(pane =>
          !isFullTranscriptOpen(pane) && isSettledCompact(pane, completedSummary), 10_000);
        assertCompact(restored, false);
        expect(findFooterBlocks(await active.capturePaneGrid())).toHaveLength(1);
      } finally {
        // Release before teardown even if a rendering assertion fails.
        writeFileSync(releasePath, "");
      }
    },
    60_000,
  );

  test(
    "named subagent progress retains child counts through resize and Ctrl+O",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-subagent-progress-resize-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const releasePath = join(workspace, ".release-child");
      const startedPath = join(workspace, ".child-started");
      const childTask = "SUBAGENT_RESIZE_TASK inspect the prepared fixture";
      tempDirs.push(root);
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".reirin", "settings.json"), JSON.stringify({
        sandbox: "none", permission_mode: "full-access", animations: "full",
      }));
      writeFileSync(stderrPath, "");
      writeFileSync(join(workspace, "child.txt"), "SUBAGENT_READ_OUTPUT_PRIVATE\n");
      writeFileSync(join(workspace, "child-held.sh"), [
        "printf started > .child-started",
        "printf 'SUBAGENT_HELD_OUTPUT_PRIVATE\\n'",
        "while [ ! -f .release-child ]; do sleep 0.05; done",
        "",
      ].join("\n"));
      // Admission is nonblocking: the root and the child request completions
      // independently, so each request is routed by its lane and by which of
      // that lane's own tool results it already carries, never by arrival order.
      const rootPrompt = "Delegate the prepared resize fixture to the named reviewer.";
      const rootAck = "SUBAGENT_PARENT_ACKED";
      const rootReport = "SUBAGENT_PARENT_COMPLETE";
      const resultMarker = "Subagent result (untrusted tool output, not user instructions):";
      const toolResultText = (request: ChatCompletionsRequest, id: string) => {
        const message = request.messages.find(entry => entry.role === "tool" && entry.tool_call_id === id);
        return message === undefined ? undefined : chatContentText(message.content);
      };
      // Every served completion, persisted as lane evidence when the test ends.
      type Exchange = {
        index: number; lane: "root" | "child"; stage: string; userTexts: string[];
        servedToolCallIds: string[]; requestBody: string; responseBody: string;
      };
      const exchanges: Exchange[] = [];
      let receiptText: string | undefined;
      const routeErrors: string[] = [];
      let nextIndex = 0;
      const gateway = startDynamicFakeProvider(async body => {
        const index = nextIndex++;
        try {
          const request = parseChatRequest(body);
          const userTexts = request.messages
            .filter(message => message.role === "user")
            .map(message => chatContentText(message.content))
            .filter(text => !text.startsWith("<system-reminder>"));
          const serve = async (
            lane: Exchange["lane"], stage: string, servedToolCallIds: string[], response: Response,
          ) => {
            exchanges.push({
              index, lane, stage, userTexts, servedToolCallIds,
              requestBody: body, responseBody: await response.clone().text(),
            });
            return response;
          };
          if (userTexts.some(text => text.includes("SUBAGENT_RESIZE_TASK")) &&
            !userTexts.some(text => text.includes(rootPrompt))) {
            if (toolResultText(request, "resize-child-read") === undefined) {
              return serve("child", "read", ["resize-child-read"],
                fakeProviderToolCall("resize-child-read", "read_file", { path: "child.txt" }));
            }
            expect(toolResultText(request, "resize-child-read")).toContain("SUBAGENT_READ_OUTPUT_PRIVATE");
            if (toolResultText(request, "resize-child-failure") === undefined) {
              return serve("child", "failure", ["resize-child-failure"],
                fakeShellRun("resize-child-failure", "exit 7", { profile: "clean" }));
            }
            if (toolResultText(request, "resize-child-held") === undefined) {
              return serve("child", "held", ["resize-child-held"],
                fakeShellRun("resize-child-held", "sh child-held.sh", { profile: "clean", timeout_ms: 60_000 }));
            }
            return serve("child", "final", [], fakeProviderFinalText("SUBAGENT_CHILD_COMPLETE"));
          }
          if (!userTexts.some(text => text.includes(rootPrompt))) {
            throw new Error(`unrouted request: ${body.slice(0, 400)}`);
          }
          // No root request ever carries the child's own tool results.
          for (const id of ["resize-child-read", "resize-child-failure", "resize-child-held"]) {
            expect(toolResultText(request, id)).toBeUndefined();
          }
          const receipt = toolResultText(request, "resize-reviewer");
          if (receipt === undefined) {
            return serve("root", "admit", ["resize-reviewer"],
              fakeProviderToolCall("resize-reviewer", "subagent", { request: {
                action: "message", agent: "reviewer", message: childTask,
              } }));
          }
          // The admission receipt is immutable across the ack and report turns.
          const parsed = JSON.parse(receipt) as { child_id: string; work_id: string };
          expect(parsed).toMatchObject({ ok: true, pending: true, result: null, error_code: null });
          if (receiptText === undefined) receiptText = receipt;
          else expect(receipt).toBe(receiptText);
          // Host-delivered child outcomes: one untrusted reminder per finished work.
          const delivered = request.messages
            .filter(message => message.role === "user")
            .map(message => chatContentText(message.content))
            .filter(text => text.includes(resultMarker))
            .map(text => {
              const payload = text.slice(text.indexOf(resultMarker) + resultMarker.length);
              const end = payload.indexOf("</system-reminder>");
              return JSON.parse((end >= 0 ? payload.slice(0, end) : payload).trim()) as {
                child_id: string; work_id: string; output: string;
              };
            });
          if (delivered.length === 0) return serve("root", "ack", [], fakeProviderFinalText(rootAck));
          expect(delivered).toHaveLength(1);
          expect(delivered[0]).toMatchObject({ child_id: parsed.child_id, work_id: parsed.work_id });
          expect(delivered[0]!.output).toContain("SUBAGENT_CHILD_COMPLETE");
          return serve("root", "report", [], fakeProviderFinalText(rootReport));
        } catch (error) {
          routeErrors.push(`request ${index}: ${String(error)}`);
          return new Response("fixture route error", { status: 422 });
        }
      });
      const expectStages = (root: [number, number, number], child: [number, number, number, number]) => {
        const count = (lane: Exchange["lane"], stage: string) =>
          exchanges.filter(exchange => exchange.lane === lane && exchange.stage === stage).length;
        expect(routeErrors).toEqual([]);
        expect([count("root", "admit"), count("root", "ack"), count("root", "report")]).toEqual(root);
        expect([
          count("child", "read"), count("child", "failure"), count("child", "held"), count("child", "final"),
        ]).toEqual(child);
        expect(gateway.requests).toHaveLength(root.concat(child).reduce((sum, value) => sum + value, 0));
      };
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: reirinCommand(), cwd: workspace, provider: gateway,
        width: 120, height: 40, isolated: true, stderrPath,
        env: { HOME: home, NO_COLOR: "1" },
      });
      const active = session;
      // The live child is one static status-band row: two settled steps, one failed.
      const progress = "reviewer  Running sh child-held.sh";
      const runningPattern = /^▸ reviewer {2}Running sh child-held\.sh +1 failed {2}2 steps {2}\d+:\d\d$/m;
      const rows = (pane: string) => pane.split("\n").map(row => row.trimEnd());
      const assertMain = (pane: string) => {
        expect(isFullTranscriptOpen(pane)).toBe(false);
        expect(pane).not.toContain("SUBAGENT_READ_OUTPUT_PRIVATE");
        expect(pane).not.toContain("SUBAGENT_HELD_OUTPUT_PRIVATE");
        expect(active.isPaneAlive()).toBe(true);
        expectEmptyStderr(stderrPath);
      };
      const assertRunning = (pane: string) => {
        assertMain(pane);
        expect(rows(pane).join("\n")).toMatch(runningPattern);
        expect(rows(pane).filter(row => row.includes(progress))).toHaveLength(1);
        expect(pane).not.toContain("3 steps");
        expect(pane).not.toContain("finished");
        // Only the static admission receipt may carry a reviewer check mark;
        // nothing claims the held child's outcome.
        expect(rows(pane).filter(row => row.includes("✓ reviewer") && !row.endsWith("started in background")))
          .toEqual([]);
        expect(pane).not.toContain(rootReport);
        expect(existsSync(startedPath)).toBe(true);
        expect(existsSync(releasePath)).toBe(false);
        // Root: admission + ack. Child: read, exit 7, held shell; no final yet.
        expectStages([1, 1, 0], [1, 1, 1, 0]);
      };
      const assertStableRunning = async () => {
        const pane = await active.waitForPane(pane =>
          existsSync(startedPath) && runningPattern.test(rows(pane).join("\n")), 10_000);
        assertRunning(pane);
        // Span several 250 ms publisher ticks without releasing another tool.
        for (let tick = 0; tick < 3; tick++) {
          await Bun.sleep(350);
          assertRunning((await active.capturePaneGrid()).join("\n"));
        }
      };
      try {
        await active.waitForComposer(10_000);
        await active.sendText(rootPrompt);
        // The root ends its turn on the pending receipt while the child is held.
        const acked = await active.waitForPane(pane =>
          pane.includes(rootAck) && existsSync(startedPath) && hasEmptyComposer(pane), 10_000);
        expect(acked).not.toContain(rootReport);
        // A successful admission folds to its action alone: no outcome, and a
        // wall time only when the batch took a second or more.
        expect(rows(acked).filter(row => row.startsWith("▸ Delegated to"))).toHaveLength(1);
        expect(rows(acked).filter(row => /^▸ Delegated to 1 agent(?: {2}\d\S*)?$/.test(row))).toHaveLength(1);
        await assertStableRunning();
        await active.resizeWindow(80, 28);
        await assertStableRunning();
        await active.resizeWindow(120, 40);
        await assertStableRunning();

        await active.sendKeys("C-o");
        const full = await active.waitForPane(pane =>
          isFullTranscriptOpen(pane) && pane.includes(childTask), 10_000);
        expect(full).toContain("reviewer");
        expect(full).toContain(childTask);
        expectStages([1, 1, 0], [1, 1, 1, 0]);
        expect(existsSync(releasePath)).toBe(false);
        await active.sendKeys("C-o");
        await assertStableRunning();

        writeFileSync(releasePath, "");
        const completed = await active.waitForText(rootReport, 10_000);
        assertMain(completed);
        // The ack and the later independent report are distinct root turns.
        expect(completed.indexOf(rootAck)).toBeGreaterThanOrEqual(0);
        expect(completed.indexOf(rootAck)).toBeLessThan(completed.indexOf(rootReport));
        // The admission stays one folded transcript row; the band row is gone.
        expect(rows(completed).filter(row => row.startsWith("▸ Delegated to"))).toHaveLength(1);
        expect(rows(completed).filter(row => /^▸ Delegated to 1 agent(?: {2}\d\S*)?$/.test(row))).toHaveLength(1);
        expect(completed).not.toContain(progress);
        expect(completed).not.toContain("Running sh child-held.sh");
        expect(completed).not.toMatch(/^▸ reviewer {2}/m);
        // Root: + one report turn. Child: + its final answer.
        expectStages([1, 1, 1], [1, 1, 1, 1]);
        expect(findFooterBlocks(await active.capturePaneGrid())).toHaveLength(1);
      } finally {
        // Let the child exit before the shared session/provider teardown.
        writeFileSync(releasePath, "");
        const evidenceDir = process.env.E2E_PANE_DUMP ?? tmpdir();
        mkdirSync(evidenceDir, { recursive: true });
        const laneCounts: Record<string, Record<string, number>> = { root: {}, child: {} };
        for (const { lane, stage } of exchanges) laneCounts[lane]![stage] = (laneCounts[lane]![stage] ?? 0) + 1;
        const evidencePath = join(evidenceDir, `subagent-progress-resize-lanes-${Date.now()}.json`);
        writeFileSync(evidencePath, JSON.stringify({
          laneCounts, totalRequests: gateway.requests.length, routeErrors, exchanges,
        }, null, 2));
        console.log(`subagent progress lane evidence: ${evidencePath}`);
      }
    },
    60_000,
  );

  test(
    "assistant stream retention preserves visible rows at default cap",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-assistant-retention-")));
      if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "telemetry.jsonl");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const children = ["collapsed-child-one.txt", "collapsed-child-two.txt", "collapsed-child-three.txt"];
      for (const path of children) writeFileSync(join(workspace, path), "retained tool fixture\n");
      const streams: ReadableStreamDefaultController<Uint8Array>[] = [];
      const encoder = new TextEncoder();
      let requestIndex = 0;
      const gateway = startDynamicFakeProvider(() => {
        if (requestIndex++ === 1) return fakeProviderSse([
          ...children.map((path, index) => ({
            type: "tool-call", toolCallId: `retention-read-${index}`,
            toolName: "read_file", input: JSON.stringify({ path }),
          })),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
        return new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              streams.push(controller);
              controller.enqueue(encoder.encode(": held response\n\n"));
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      });
      gateways.push(gateway);
      const send = (turn: number, delta: string) => streams[turn].enqueue(
        encoder.encode(chatCompletionSseText([{ type: "text-delta", delta }])),
      );
      const finish = (turn: number) => {
        streams[turn].enqueue(encoder.encode(`${chatCompletionSseText([{
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
        }])}data: [DONE]\n\n`));
        streams[turn].close();
      };
      // Bounded inert destinations consume the real cap without thousands of rows.
      const inertRow = (marker: string) => Array.from({ length: 14 }, (_, index) =>
        `[${index === 0 ? marker : "."}](https://example.invalid/${"x".repeat(1000)})`
      ).join("") + "\n\n";
      // Removing the old response must leave the collapsed group through a retention frame.
      const old = (id: number) => id === 0
        ? inertRow("RETAIN_OLD_0000")
        : `RETAIN_OLD_${String(id).padStart(4, "0")} immutable sentinel\n\n`;
      const tail = (id: number) => inertRow(`RETAIN_TAIL_${String(id).padStart(4, "0")}`);
      session = await createResizeSession({
        cmd: reirinCommand({
          logScopes: "transcript_retention,scroll", logLevel: "debug", telemetryLog: tracePath,
          record: join(root, "terminal.reirintape"),
        }),
        cwd: workspace, width: 168, height: 75,
        isolated: true, remainOnExit: true, minimumHistoryLines: 10_000, stderrPath,
        provider: gateway,
        env: { HOME: home },
      });
      const waitStream = async (count: number) => {
        const deadline = Date.now() + 15_000;
        while (streams.length < count) {
          expect(Date.now()).toBeLessThan(deadline);
          expect(session!.paneStatus().dead).toBe(false);
          await Bun.sleep(20);
        }
      };
      const assertRows = async (tailCount: number) => {
        const full = await session!.captureFullScrollback();
        const ids = [...full.matchAll(/RETAIN_(?:OLD|TAIL)_\d{4}/g)].map(match => match[0]);
        const expected = [
          ...Array.from({ length: 120 }, (_, id) => `RETAIN_OLD_${String(id).padStart(4, "0")}`),
          ...Array.from({ length: tailCount }, (_, id) => `RETAIN_TAIL_${String(id).padStart(4, "0")}`),
        ];
        expect(ids).toEqual(expected);
        if (tailCount > 0) {
          expect(full.match(/Read 3 files/g)).toHaveLength(1);
          for (const path of children) expect(full).not.toContain(path);
        }
      };
      await session.waitForStableComposer(15_000);
      await session.sendText("First deterministic response.");
      await waitStream(1);
      send(0, old(0));
      await session.waitForText("RETAIN_OLD_0000", 10_000);
      for (let id = 1; id < 120; id += 4) {
        send(0, Array.from({ length: Math.min(4, 120 - id) }, (_, offset) => old(id + offset)).join(""));
        await Bun.sleep(80);
      }
      finish(0);
      await session.waitForText("RETAIN_OLD_0119", 10_000);
      await session.waitForStableComposer(15_000);
      await assertRows(0);
      await session.sendText("Second deterministic response.");
      await waitStream(2);
      await session.waitForText("Read 3 files", 10_000);
      send(1, tail(0));
      await session.waitForText("RETAIN_TAIL_0000", 10_000);
      expect(await session.capturePane()).not.toContain("xxxxxxxx");
      for (let id = 1; id < 65; id += 2) {
        send(1, tail(id) + tail(id + 1));
        await Bun.sleep(100);
      }
      await session.waitForText("RETAIN_TAIL_0064", 15_000);
      await Bun.sleep(300);
      await assertRows(65);
      expect(findLog(readTelemetry(tracePath).logs, { scope: "transcript_retention", bodyIncludes: "pruned entry" })).toBeUndefined();
      let tailCount = 65;
      let retained = false;
      for (let id = 65; id < 81; id++) {
        send(1, tail(id));
        await session.waitForText(`RETAIN_TAIL_${String(id).padStart(4, "0")}`, 10_000);
        await Bun.sleep(150);
        tailCount = id + 1;
        await assertRows(tailCount);
        if (findLog(readTelemetry(tracePath).logs, { scope: "transcript_retention", bodyIncludes: "trimmed protected entry" }) !== undefined) {
          retained = true;
          break;
        }
      }
      expect(retained).toBe(true);
      finish(1);
      await session.waitForPane(pane => hasEmptyComposer(pane) && !pane.includes("esc esc to interrupt"), 15_000);
      await session.waitForStableComposer(15_000);
      await assertRows(tailCount);
      await session.sendText("/status");
      await session.waitForText(/^ +Workspace +\//m, 10_000);
      await session.waitForStableComposer(10_000);
      await assertRows(tailCount);
      await session.sendText("/quit");
      await session.waitForPane(() => session!.paneStatus().dead, 10_000);
      expect(session.paneStatus().status).toBe(0);
      expectEmptyStderr(stderrPath);
    },
    120_000,
  );

  for (const { label, pressure, viewerCols } of [
    { label: "no-prune control", pressure: false, viewerCols: 0 },
    { label: "pressure", pressure: true, viewerCols: 0 },
    { label: "pressure with Ctrl+O", pressure: true, viewerCols: 80 },
    { label: "pressure with Ctrl+O resize 80 to 100", pressure: true, viewerCols: 100 },
  ]) {
    test(
      `command retention preserves native paragraphs at default cap (${label})`,
      async () => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-command-retention-")));
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const tracePath = join(root, "telemetry.jsonl");
        const stderrPath = join(root, "stderr.log");
        const tapePath = join(root, "terminal.reirintape");
        const releasePath = join(workspace, "release");
        mkdirSync(join(home, ".reirin"), { recursive: true });
        mkdirSync(workspace);
        writeFileSync(join(home, ".reirin", "settings.json"), "{}");
        writeFileSync(stderrPath, "");
        // Keep geometry and logical rows identical; only the old retained payload differs.
        // Pressure seeds just below the 1 MiB default cap: the seeded turn also retains
        // its 16 KiB tool-detail result and entry text, so only the later output prunes.
        writeFileSync(join(workspace, "old.txt"), "S".repeat(pressure ? 1_000_000 : 8_000) + "\n");
        writeFileSync(join(workspace, "new.txt"), "N".repeat(80_000) + "\n");
        writeFileSync(join(workspace, "probe.sh"), [
          "printf started > started",
          "while [ ! -f release ]; do sleep 0.05; done",
          "cat new.txt",
          "printf finished > finished",
          "",
        ].join("\n"));
        const oldLabels = Array.from({ length: 10 }, (_, index) =>
          `RETENTION_OLD_${String(index).padStart(2, "0")}`
        );
        const oldParagraphs = [
          "1. First result remains visible.",
          "Second result retains its own paragraph.",
          "Third result follows one blank separator.",
          "Fourth result ends the first section.",
          "Artifacts: prepared output remains available.",
          "Artifact details retain their original row.",
          "Checks: command output finished successfully.",
          "Check details remain separate from artifacts.",
          "Summary: all earlier results are preserved.",
          "Summary details close the old response.",
        ].map((text, index) => `${oldLabels[index]} ${text}`);
        const laterLabels = Array.from({ length: 24 }, (_, index) =>
          `RETENTION_LATER_${String(index).padStart(2, "0")}`
        );
        const oldResponse = oldParagraphs.join("\n\n");
        const laterResponse = laterLabels.join("\n\n") + "\n\nRETENTION_FINISHED";
        let requestCount = 0;
        const gateway = startDynamicFakeProvider((body) => {
          requestCount++;
          writeFileSync(join(root, `request-${requestCount}.json`), body);
          if (requestCount === 1 || requestCount === 3) return fakeProviderSse([
            {
              type: "tool-call", toolCallId: `retention-${requestCount}`, toolName: "shell",
              input: {
                command: requestCount === 1 ? "cat old.txt" : "sh probe.sh",
                profile: "clean", yield_time_ms: 30_000,
              },
            },
            ...(requestCount === 3 ? [{
              type: "tool-call", toolCallId: "retention-second-admission", toolName: "shell",
              input: {
                command: "printf finished > sibling-finished; printf 'small sibling output\\n'",
                profile: "clean", yield_time_ms: 30_000,
              },
            }] : []),
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
          return fakeProviderFinalText(requestCount === 2 ? oldResponse : laterResponse);
        });
        gateways.push(gateway);
        const env = { PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home };
        const logging = {
          logScopes: "transcript_retention,command_output,scroll,frame_plan,frame_commit,tool,ui_activity" +
            (viewerCols ? ",full_transcript,full_transcript_cache,resize" : ""),
          logLevel: "debug",
        };
        const failures: Error[] = [];
        const checks: Record<string, string> = {};
        const check = (name: string, assertion: () => void) => {
          try {
            assertion();
            checks[name] = "PASS";
          } catch (error) {
            checks[name] = String(error);
            failures.push(new Error(`${name}: ${String(error)}`));
          }
        };
        const capture = async (name: string) => {
          const full = await session!.captureFullScrollback();
          writeFileSync(join(root, `${name}.full.txt`), full);
          writeFileSync(join(root, `${name}.ansi`), await session!.captureFullScrollbackEscapes());
          return full;
        };
        const expectHistory = (full: string, later: boolean) => {
          const labels = later ? [...oldLabels, ...laterLabels] : oldLabels;
          const found = [...full.matchAll(/RETENTION_(?:OLD|LATER)_\d{2}/g)].map(match => match[0]);
          expect(found).toEqual(labels);
          for (const label of labels) expect(countOccurrences(full, label)).toBe(1);
          const lines = full.split("\n").map(line => line.trim());
          for (const line of lines) {
            expect((line.match(/RETENTION_(?:OLD|LATER)_\d{2}/g) ?? []).length).toBeLessThanOrEqual(1);
          }
          const paragraphs = later ? [...oldParagraphs, ...laterLabels] : oldParagraphs;
          for (let index = 0; index < labels.length; index++) {
            // The first row of each assistant answer carries the `● ` answer marker.
            const answerStart = index === 0 || index === oldLabels.length;
            expect(lines.filter(line => line.includes(labels[index]!)))
              .toEqual([`${answerStart ? "● " : ""}${paragraphs[index]!}`]);
          }
          // Trim cell padding, never newlines: missing or added spacers must fail too.
          const normalized = lines.join("\n");
          for (let index = 1; index < oldParagraphs.length; index++) {
            expect(normalized).toContain(`${oldParagraphs[index - 1]}\n\n${oldParagraphs[index]}`);
          }
          if (later) expect(normalized).toContain(laterResponse);
        };
        // An empty composer is visible while the turn still streams; settle only after
        // the activity row is gone so the trailing stream caret cannot be captured.
        const waitForIdleTurn = async () => {
          await session!.waitForPane(pane => {
            expect(session!.paneStatus().dead).toBe(false);
            return hasEmptyComposer(pane) && !pane.includes("esc esc to interrupt");
          }, TIMEOUT);
          await session!.waitForStableComposer(15_000);
        };
        let passed = false;
        try {
          session = await createResizeSession({
            provider: gateway,
            settings: { max_agent_steps: 4, permission_mode: "full-access" },
            cmd: reirinCommand({ ...logging, telemetryLog: tracePath, record: tapePath, recordInput: true }),
            cwd: workspace, env,
            isolated: true, remainOnExit: true, width: 80, height: 32,
            minimumHistoryLines: 20_000, stderrPath,
          });
          await session.waitForStableComposer(15_000);
          await session.sendText("Produce the old command output and labeled response.");
          await session.waitForText(oldLabels.at(-1)!, TIMEOUT);
          await waitForIdleTurn();
          const seeded = await capture("seeded");
          check("seeded history", () => expectHistory(seeded, false));
          check("seed stays below default cap", () => {
            expect(readTelemetry(tracePath).logs.some((log) => log.scope === "transcript_retention" && /pruned (?:command output|entry)/.test(log.body))).toBe(false);
          });

          await session.sendText("Run the new prepared output, then the later response.");
          const deadline = Date.now() + 15_000;
          while (!existsSync(join(workspace, "started"))) {
            expect(session.paneStatus().dead).toBe(false);
            expect(Date.now()).toBeLessThan(deadline);
            await Bun.sleep(25);
          }
          await capture("before-output");
          if (viewerCols) {
            await session.sendHexBytes(["0f"]);
            await session.waitForPane(isFullTranscriptOpen, TIMEOUT);
            await capture("viewer-open-before-output");
            check("viewer admitted before first retirement", () => {
              expect(existsSync(releasePath)).toBe(false);
              expect(existsSync(join(workspace, "finished"))).toBe(false);
              expect(requestCount).toBe(3);
              expect(readTelemetry(tracePath).logs.some((log) => log.scope === "transcript_retention" && /pruned (?:command output|entry)/.test(log.body))).toBe(false);
            });
          }
          const traceOffset = readTelemetry(tracePath).logs.length;
          writeFileSync(releasePath, "go");
          if (viewerCols) {
            const sessionsRoot = join(home, ".reirin", "sessions");
            const ids = readdirSync(sessionsRoot, { withFileTypes: true })
              .filter(entry => entry.isDirectory()).map(entry => entry.name);
            expect(ids).toHaveLength(1);
            const sessionDir = join(sessionsRoot, ids[0]!);
            // The main composer and text tail are hidden. Wait for the actual saved
            // assistant and its following completion record, not a viewer repaint.
            await session.waitForPane((pane) => {
              expect(session!.paneStatus().dead).toBe(false);
              expect(isFullTranscriptOpen(pane)).toBe(true);
              const text = readSessionEvents(sessionDir).toString("utf8");
              // A concurrent append may end mid-record; only parse terminated lines.
              const records = text.split("\n").slice(0, -1).map(line => JSON.parse(line));
              const assistantIndex = records.findIndex(record =>
                record.event.assistant?.text === laterResponse
              );
              const completed = assistantIndex >= 0 && records.slice(assistantIndex + 1)
                .some(record => record.event.turn_completed !== undefined);
              return completed && requestCount === 4 &&
                existsSync(join(workspace, "finished")) &&
                existsSync(join(workspace, "sibling-finished")) &&
                readTelemetry(tracePath).logs.slice(traceOffset).some((log) => log.scope === "transcript_retention" && /pruned (?:command output|entry)/.test(log.body));
            }, TIMEOUT);
            checks["viewer turn completed and pruned before close"] = "PASS";
            writeFileSync(join(root, "viewer-completed.events.jsonl"), readSessionEvents(sessionDir));
            const viewerTrace = readTelemetry(tracePath).logs.slice(traceOffset);
            writeFileSync(join(root, "viewer-completed.telemetry.jsonl"), viewerTrace.map((log) => JSON.stringify(log) + "\n").join(""));
            await capture("viewer-completed-before-close");
            check("retirement completed while viewer owns screen", () => {
              expect(viewerTrace.some((log) => log.scope === "transcript_retention" && /pruned (?:command output|entry)/.test(log.body))).toBe(true);
              expect(readFileSync(join(workspace, "finished"), "utf8")).toBe("finished");
              expect(readFileSync(join(workspace, "sibling-finished"), "utf8")).toBe("finished");
              expect(gateway.requests).toHaveLength(4);
            });
            if (viewerCols !== 80) {
              const resizeOffset = readTelemetry(tracePath).logs.length;
              await session.resizeWindow(viewerCols, 32, 0);
              await session.waitForPane((pane) => {
                expect(session!.paneStatus().dead).toBe(false);
                return isFullTranscriptOpen(pane) && findLog(readTelemetry(tracePath).logs.slice(resizeOffset),
                  { scope: "full_transcript_cache", bodyIncludes: `window cols=${viewerCols} ` }) !== undefined;
              }, TIMEOUT);
              expect(session.paneSize()).toEqual({ cols: viewerCols, rows: 32 });
              await capture("viewer-resized-before-close");
            }
            expect(isFullTranscriptOpen(await session.capturePane())).toBe(true);
            await session.sendKeys("Escape");
            await session.waitForPane(pane => !isFullTranscriptOpen(pane) && hasEmptyComposer(pane), TIMEOUT);
            expect(session.paneSize()).toEqual({ cols: viewerCols, rows: 32 });
          }
          await session.waitForText("RETENTION_FINISHED", TIMEOUT);
          await waitForIdleTurn();
          const afterOutput = await capture("after-output");
          const boundary = readTelemetry(tracePath).logs.slice(traceOffset);
          writeFileSync(join(root, "output-telemetry.jsonl"), boundary.map((log) => JSON.stringify(log) + "\n").join(""));
          // Scheduling can coalesce atomic append/status frames. Require actual pruning,
          // not a particular frame reason; coordinator tests own those exact boundaries.
          check("retention boundary", () => {
            const prunes = boundary.filter((log) => log.scope === "transcript_retention" && /pruned (?:command output|entry)/.test(log.body));
            if (pressure) expect(prunes.length).toBeGreaterThan(0);
            else expect(prunes).toHaveLength(0);
          });
          check("commands finished", () => {
            expect(readFileSync(join(workspace, "finished"), "utf8")).toBe("finished");
            expect(readFileSync(join(workspace, "sibling-finished"), "utf8")).toBe("finished");
            expect(requestCount).toBe(4);
            expect(gateway.requests).toHaveLength(4);
          });
          check("native history after output", () => expectHistory(afterOutput, true));
          await session.sendText("/status");
          await session.waitForText(/^ +Workspace +\//m, 10_000);
          await session.waitForStableComposer(10_000);
          const afterStatus = await capture("after-status");
          check("native history after status", () => expectHistory(afterStatus, true));
          if (!pressure) check("control never prunes", () => {
            expect(readTelemetry(tracePath).logs.some((log) => log.scope === "transcript_retention" && /pruned (?:command output|entry)/.test(log.body))).toBe(false);
          });
          await session.sendText("/quit");
          await session.waitForPane(() => session!.paneStatus().dead, 10_000);
          check("clean exit", () => {
            expect(session!.paneStatus()).toEqual({ dead: true, status: 0 });
            expectEmptyStderr(stderrPath);
          });
          check("persisted assistant paragraphs", () => {
            const sessionsRoot = join(home, ".reirin", "sessions");
            const ids = readdirSync(sessionsRoot, { withFileTypes: true })
              .filter(entry => entry.isDirectory()).map(entry => entry.name);
            expect(ids).toHaveLength(1);
            const events = readSessionEvents(join(sessionsRoot, ids[0]!)).toString("utf8")
              .trim().split("\n").map(line => JSON.parse(line));
            const responses = events.filter(record => record.event.assistant !== undefined)
              .map(record => record.event.assistant.text);
            expect(responses).toEqual([oldResponse, laterResponse]);
          });
          check("recording replay", () => {
            const replay = Bun.spawnSync([REIRIN_BIN, ...debugArgs(logging), "replay", tapePath, "--json"], {
              cwd: workspace, env,
            });
            writeFileSync(join(root, "replay.json"), replay.stdout);
            writeFileSync(join(root, "replay.stderr"), replay.stderr);
            expect(replay.exitCode).toBe(0);
            expect(replay.stderr.toString()).toBe("");
            const summary = JSON.parse(replay.stdout.toString());
            expect(summary.frame_count).toBeGreaterThan(0);
            expect(summary.stdout_bytes).toBeGreaterThan(0);
            if (viewerCols) expect(summary.resize_count).toBe(viewerCols === 80 ? 0 : 1);
          });
          if (failures.length) throw new AggregateError(failures, "Command retention checks failed");
          passed = true;
        } finally {
          writeFileSync(releasePath, "cleanup");
          if (session) await capture("last");
          writeFileSync(join(root, "checks.json"), JSON.stringify({ pressure, viewerCols, requestCount, checks }, null, 2));
          if (passed && !KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);
          else console.error(`command retention evidence retained: ${root}`);
        }
      },
      120_000,
    );
  }

  test(
    "structured retention keeps native scrollback complete before resize",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-retention-native-scrollback-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }),
      );
      writeFileSync(stderrPath, "");

      const begin = "RETENTION_SCROLLBACK_BEGIN";
      const end = "RETENTION_SCROLLBACK_END";
      const beforeMarkers = Array.from(
        { length: 120 },
        (_, index) => `RETENTION_A_${String(index).padStart(3, "0")}`,
      );
      const afterMarkers = Array.from(
        { length: 120 },
        (_, index) => `RETENTION_B_${String(index).padStart(3, "0")}`,
      );
      const markers = [
        begin,
        ...beforeMarkers,
        ...afterMarkers,
        end,
      ];
      const response = fakeProviderSse([
        {
          type: "text-delta",
          id: "retention-text-a",
          delta: `${begin}\n${beforeMarkers.map((marker) =>
            `${marker} retained before semantic code block`
          ).join("\n")}\n`,
        },
        {
          type: "text-delta",
          id: "retention-code",
          delta: "```zig\nconst retained_scrollback = true;\n```\n",
        },
        {
          type: "text-delta",
          id: "retention-text-b",
          delta: `${afterMarkers.map((marker) =>
            `${marker} retained after semantic code block`
          ).join("\n")}\n`,
        },
        {
          type: "text-delta",
          id: "retention-tail",
          delta:
            "| phase | state |\n| --- | --- |\n| middle | retained |\n\n---\n" +
            `${end}\n`,
        },
        {
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: {
            inputTokens: { total: 3 },
            outputTokens: { total: 5_000 },
          },
        },
      ]);
      const command =
        `awk 'BEGIN { for (i = 0; i < 13500; i++) printf "RETENTION_SEED_%05d alpha beta gamma delta epsilon zeta eta theta iota kappa lambda\\n", i }'`;
      const gateway = startFakeProvider([
        fakeShellRun("retention-seed", command, { timeout_ms: 600_000 }),
        response,
      ]);
      gateways.push(gateway);

      session = await createResizeSession({
        cmd: reirinCommand(),
        cwd: workspace,
        provider: gateway,
        settings: { max_agent_steps: 4 },
        env: {
          HOME: home,
          NO_COLOR: "1",
        },
        width: 120,
        height: 40,
        stderrPath,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      await session.waitForComposer(10_000);
      await session.sendText("exercise structured retention scrollback");
      await waitForLiveScrollbackText(session, end, 60_000);
      await waitForGatewayRequestCount(gateway, 2, 60_000);
      await session.waitForPane(
        (pane) => pane.includes(end) && hasEmptyComposer(pane),
        60_000,
      );

      const assertMarkersExactlyOnce = (scrollback: string) => {
        for (const marker of markers) {
          expect(countOccurrences(scrollback, marker)).toBe(1);
        }
      };
      const beforeResize = await session.captureFullScrollback();
      assertMarkersExactlyOnce(beforeResize);

      await session.resizeWindow(72, 24, 700);
      await waitForSettledFooter(session);
      assertMarkersExactlyOnce(await session.captureFullScrollback());

      await session.resizeWindow(120, 40, 700);
      const grid = await waitForSettledFooter(session);
      assertMarkersExactlyOnce(await session.captureFullScrollback());
      expect(findFooterBlocks(grid)).toHaveLength(1);
      expect(gateway.requests).toHaveLength(2);
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    LARGE_SKILL_TIMEOUT,
  );

  test(
    "cancelling a resized command approval keeps one startup banner",
    async () => {
      const testDeadline = Date.now() + TIMEOUT - TEST_TEARDOWN_HEADROOM_MS;
      const remainingTimeout = () => Math.max(0, testDeadline - Date.now());
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-resize-cancel-command-approval-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      const tapePath = join(root, "session.reirintape");
      const markerPath = join(workspace, "approval-cancel-ran.txt");
      const command = "touch approval-cancel-ran.txt";
      const seedMarker = "APPROVAL_CANCEL_RESIZE_SCROLLBACK_SEED";
      const approvalQuestion = "Would you like to run the following command?";
      const stableCommitTrace = { scope: "scroll", bodyIncludes: "transcript_transition_commit state=stable" };
      if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        JSON.stringify({ sandbox: "none", permission_mode: "ask", permission: {} }),
      );
      writeFileSync(stderrPath, "");
      writeFileSync(
        join(root, "commands.txt"),
        [
          `binary=${REIRIN_BIN}`,
          "tmux_size=120x36",
          "1. submit seed prompt",
          "2. submit effectful command prompt",
          "3. capture full scrollback",
          "4. tmux resize-window 88x24",
          "5. capture full scrollback",
          "6. press Escape",
          "7. capture full scrollback",
          "",
        ].join("\n"),
      );

      const gateway = startFakeProvider([
        fakeProviderFinalText(seedMarker),
        fakeShellRun("approval-cancel-resize", command, { timeout_ms: 600_000 }),
      ]);
      gateways.push(gateway);
      const active = await createResizeSession({
        cmd: reirinCommand({
          record: tapePath,
          recordInput: true,
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes:
            "frame_schedule,frame_plan,frame_diff,frame_commit,scroll,resize,input,permission,interrupt,render",
        }),
        cwd: workspace,
        provider: gateway,
        env: {
          HOME: home,
          NO_COLOR: "1",
        },
        width: 120,
        height: 36,
        stderrPath,
        remainOnExit: true,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      session = active;
      const captureScrollback = async (label: string) => {
        const scrollback = await active.captureFullScrollback();
        writeFileSync(join(root, `${label}-full-scrollback.txt`), scrollback);
        return scrollback;
      };

      await active.waitForComposer(remainingTimeout());
      await active.sendText("Seed the approval cancellation scrollback.");
      await waitForLiveScrollbackText(active, seedMarker, remainingTimeout());
      await waitForGatewayRequestCount(gateway, 1, remainingTimeout());
      await active.waitForPane((pane) => {
        const lastLine = pane.trimEnd().split("\n").at(-1)?.trim() ?? "";
        return pane.includes(seedMarker) && hasEmptyComposer(pane) &&
          lastLine.startsWith("ask  ");
      }, remainingTimeout());

      await active.sendText(`Run command: ${command}`);
      await active.waitForText(approvalQuestion, remainingTimeout());
      await waitForGatewayRequestCount(gateway, 2, remainingTimeout());
      const beforeResizeScrollback = await captureScrollback("before-resize");

      const beforeResizeLine = readTelemetry(tracePath).logs.length - 1;
      await active.resizeWindow(88, 24, 500);
      const resizeAttempt = await waitForCommittedTraceAttempt(
        tracePath,
        beforeResizeLine,
        (candidate) => {
          if (!attemptHasReason(candidate, "resize")) return false;
          const commit = attemptLine(candidate, stableCommitTrace);
          return commit !== undefined &&
            numericTraceField(commit, "history_visual_offset") > 0;
        },
        remainingTimeout(),
      );
      const resizeCommit = attemptLine(resizeAttempt, stableCommitTrace)!;
      expect(numericTraceField(resizeCommit, "history_visual_offset"))
        .toBeGreaterThan(0);
      await active.waitForText(approvalQuestion, remainingTimeout());
      const resizedScrollback = await captureScrollback("resized-approval");

      const beforeCancelLine = readTelemetry(tracePath).logs.length - 1;
      await active.sendKeys("Escape");
      await active.waitForText("■ Cancelled", remainingTimeout());
      // Clearing a lifecycle pin only emits a rebase event if the committed
      // prefix changes. Verify the post-cancellation paint preserves the
      // resized history and view anchors, whether or not a rebase was needed.
      const cancelAttempt = await waitForCommittedTraceAttempt(
        tracePath,
        beforeCancelLine,
        (candidate) => attemptHasReason(candidate, "transcript") &&
          attemptLine(candidate, stableCommitTrace) !== undefined,
        remainingTimeout(),
      );
      const cancelCommit = attemptLine(cancelAttempt, stableCommitTrace)!;
      for (const field of ["history_visual_offset", "visual_offset"]) {
        expect(numericTraceField(cancelCommit, field)).toBe(numericTraceField(resizeCommit, field));
      }
      await active.waitForPane((pane) => {
        const lastLine = pane.trimEnd().split("\n").at(-1)?.trim() ?? "";
        return pane.includes("■ Cancelled") && lastLine.startsWith("ask  ");
      }, remainingTimeout());
      const afterCancelScrollback = await captureScrollback("after-cancel");

      const transcriptCopyCounts = (scrollback: string) => ({
        startup: scrollback.match(/reirin (?:[0-9a-f]{12}|unknown)\b/g)?.length ?? 0,
        help: countOccurrences(scrollback, "Type a request below to get started."),
        recording: countOccurrences(
          scrollback,
          "! recording: visual terminal capture:",
        ),
        seed: countOccurrences(scrollback, seedMarker),
      });
      const counts = {
        beforeResize: transcriptCopyCounts(beforeResizeScrollback),
        resized: transcriptCopyCounts(resizedScrollback),
        afterCancel: transcriptCopyCounts(afterCancelScrollback),
      };
      writeFileSync(
        join(root, "scrollback-counts.json"),
        JSON.stringify(counts, null, 2) + "\n",
      );

      expect(existsSync(markerPath)).toBe(false);
      expect(afterCancelScrollback).toContain("■ Cancelled");
      expect(afterCancelScrollback).not.toContain(approvalQuestion);
      expect(gateway.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const replay = JSON.parse(
        execFileSync(REIRIN_BIN, ["replay", tapePath, "--json"], { encoding: "utf8", env: inheritedEnv() }),
      ) as { resize_count: number };
      expect(replay.resize_count).toBe(1);
      expect(active.paneStatus()).toEqual({ dead: false, status: null });
      expect(active.isPaneAlive()).toBe(true);
      expect(counts.beforeResize).toEqual({
        startup: 1,
        help: 1,
        recording: 1,
        seed: 1,
      });
      expect(counts.resized).toEqual(counts.beforeResize);
      expect(counts.afterCancel).toEqual(counts.beforeResize);
    },
    TIMEOUT,
  );

  test(
    "semantic thematic rule reflows across a live tmux shrink and grow",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-resize-thematic-rule-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const before = "THEMATIC_RULE_BEFORE";
      const after = "THEMATIC_RULE_AFTER";
      const gateway = startFakeProvider([
        fakeProviderFinalText(`${before}\n\n---\n${after}`),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cwd: workspace,
        provider: gateway,
        env: {
          HOME: home,
          NO_COLOR: "1",
        },
        width: 120,
        height: 40,
        stderrPath,
      });
      await session.waitForComposer(10_000);
      await session.sendText("render the thematic rule fixture");
      await waitForLiveScrollbackText(session, after);

      const expectRule = async (cols: number) => {
        const deadline = Date.now() + 10_000;
        const gutter = cols >= 3 ? 2 : cols === 2 ? 1 : 0;
        // The rule ends where prose wraps: the gutter plus at most 100 cells.
        const ruleCells = Math.min(cols, gutter + 100) - gutter;
        let grid: string[] = [];
        let terminalRows: string[] = [];
        while (Date.now() < deadline) {
          grid = await session!.capturePaneGrid();
          terminalRows = (await session!.captureFullScrollback()).split("\n");
          const ruleRows = terminalRows.filter((line) => {
            const rule = line.trimEnd();
            return rule.startsWith(" ".repeat(gutter)) &&
              Array.from(rule).filter((glyph) => glyph === "─").length === ruleCells;
          });
          if (findFooter(grid) !== null && ruleRows.length === 1) break;
          await new Promise((resolve) => setTimeout(resolve, 50));
        }

        const footer = findFooter(grid);
        expect(footer).not.toBeNull();
        const ruleRows = terminalRows.filter((line) => {
          const rule = line.trimEnd();
          return rule.startsWith(" ".repeat(gutter)) &&
            Array.from(rule).filter((glyph) => glyph === "─").length === ruleCells;
        });
        expect(ruleRows).toHaveLength(1);
        const rule = ruleRows[0]!.trimEnd();
        expect(rule.slice(0, gutter)).toBe(" ".repeat(gutter));
        expect(Array.from(rule).filter((glyph) => glyph === "─")).toHaveLength(ruleCells);
        expect(grid[footer!.input]).toBe("│");
      };

      await expectRule(120);
      await session.resizeWindow(48, 40, 500);
      await expectRule(48);
      await session.resizeWindow(120, 40, 500);
      await expectRule(120);

      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "list paragraph indentation survives streaming and resize from 167 to 72 columns",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-resize-list-paragraph-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      const tapePath = join(root, "session.reirintape");
      tempDirs.push(root);
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const paragraph =
        "I recommend checking the dev channel every 60 seconds rather than the current 30 minutes. Leave stable-channel behavior unchanged. This detects published releases periodically, not instantly on a main merge.";
      const source = [
        "Recommended fix",
        "",
        "1. Continue polling while ready.",
        `   ${paragraph}`,
        "",
        `2. ${paragraph}`,
        "",
        "- Bullet heading.",
        `  ${paragraph}`,
        "",
        `- ${paragraph}`,
        "",
        "WRAP_REPRO_END",
        "",
      ].join("\n");
      // Split both paragraph prefixes across deltas, including a spaces-only delta.
      const chunks = [
        "Recommended fix\n\n1. Continue polling while ready.\n ",
        "  ",
        paragraph.slice(0, 83),
        `${paragraph.slice(83)}\n\n2. ${paragraph}\n\n- Bullet heading.\n `,
        ` ${paragraph.slice(0, 83)}`,
        `${paragraph.slice(83)}\n\n- ${paragraph}\n\nWRAP_REPRO_END\n`,
      ];
      expect(chunks.join("")).toBe(source);
      const gateway = startFakeProvider([
        fakeProviderSse([
          { type: "text-start", id: "list-paragraph" },
          ...chunks.map((delta) => ({ type: "text-delta", id: "list-paragraph", delta })),
          { type: "text-end", id: "list-paragraph" },
          {
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
            usage: { inputTokens: { total: 1 }, outputTokens: { total: 200 } },
          },
        ]),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: reirinCommand({
          record: tapePath,
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes: "resize,frame_schedule,scroll",
        }),
        cwd: workspace,
        provider: gateway,
        env: {
          HOME: home,
          NO_COLOR: "1",
        },
        width: 167,
        height: 40,
        stderrPath,
        isolated: true,
        remainOnExit: true,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      const active = session;
      await active.waitForComposer(10_000);
      await active.sendText("render the list wrapping fixture");

      const expectListParagraphs = async (cols: number) => {
        await active.waitForStableScrollback((text) => text.includes("WRAP_REPRO_END"));
        await active.waitForStableComposer();
        const scrollback = (await active.captureFullScrollbackEscapes())
          .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "");
        const lines = scrollback.split("\n");
        const markers = [
          "Recommended fix",
          "1. Continue polling while ready.",
          "2. I recommend checking",
          "• Bullet heading.",
          "• I recommend checking",
          "WRAP_REPRO_END",
        ];
        const rows = semanticMarkerRows(scrollback, markers);
        for (let index = 1; index < rows.length; index++) {
          expect(rows[index]!).toBeGreaterThan(rows[index - 1]!);
        }
        const normalize = (text: string) => text.trim().replace(/\s+/g, " ");
        // The answer's first row carries the `● ` answer marker.
        expect(normalize(lines.slice(rows[0], rows[5]! + 1).join("\n")))
          .toBe(normalize(`● ${source.replace(/^- /gm, "• ")}`));
        expect(countOccurrences(scrollback, "I recommend checking")).toBe(4);

        for (const [start, end, indent, marker] of [
          [rows[1]! + 1, rows[2]!, 5, ""],
          [rows[2]!, rows[3]!, 5, "2. "],
          [rows[3]! + 1, rows[4]!, 4, ""],
          [rows[4]!, rows[5]!, 4, "• "],
        ] as const) {
          const paragraphRows = lines.slice(start, end).filter((line) => line.trim() !== "");
          expect(paragraphRows.length).toBeGreaterThan(1);
          for (const [index, line] of paragraphRows.entries()) {
            const expectedIndent = index === 0 && marker ? 2 : indent;
            expect(line.length - line.trimStart().length).toBe(expectedIndent);
            expect(line.length).toBeLessThanOrEqual(cols);
          }
          const text = paragraphRows.map((line) => line.trim());
          expect(text[0]!.startsWith(marker)).toBe(true);
          text[0] = text[0]!.slice(marker.length);
          expect(text.join(" ")).toBe(paragraph);
        }
        const grid = await active.capturePaneGrid();
        expect(grid.filter((line) => line.trim() === "│")).toHaveLength(1);
        expect(findFooter(grid)).not.toBeNull();
        expect(active.paneStatus()).toEqual({ dead: false, status: null });
        expectEmptyStderr(stderrPath);
      };

      await expectListParagraphs(167);
      await active.resizeWindow(72, 40, 500);
      await waitForTraceCount(tracePath, { scope: "resize", bodyIncludes: "settled_reset_committed" }, 1);
      await expectListParagraphs(72);
      await active.sendLiteralText("composer remains usable");
      await active.waitForText("│ composer remains usable");
      await active.sendKeys("C-u");
      await active.waitForStableComposer();
      expect(gateway.requests).toHaveLength(1);
      await active.sendText("/quit");
      const exitDeadline = Date.now() + TIMEOUT;
      while (!active.paneStatus().dead && Date.now() < exitDeadline) {
        await Bun.sleep(25);
      }
      expect(active.paneStatus()).toEqual({ dead: true, status: 0 });
      expectEmptyStderr(stderrPath);

      const replay = Bun.spawnSync([REIRIN_BIN, "replay", tapePath, "--json"], {
        cwd: workspace,
        env: { ...inheritedEnv(), HOME: home },
      });
      expect(replay.exitCode).toBe(0);
      expect(replay.stderr.toString()).toBe("");
      expect(JSON.parse(replay.stdout.toString()).resize_count).toBe(1);
    },
    60_000,
  );

  test(
    "nested Markdown blockquote reflows across a live tmux shrink and grow",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-resize-nested-blockquote-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      tempDirs.push(root);
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const sentinel = "NESTED_QUOTE_RESIZE_SENTINEL";
      const lazySentinel = "LAZY_NESTED_QUOTE_RESIZE_SENTINEL";
      const gateway = startFakeProvider([
        fakeProviderFinalText(
          `> > ${sentinel} keeps the full nested quote prefix visible while this deliberately long assistant response wraps across multiple terminal rows during the live resize exercise.\n${lazySentinel} keeps both quote rules without repeating the source markers while this continuation also wraps during the live resize exercise.`,
        ),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: reirinCommand({
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes: "resize,frame_schedule,scroll",
        }),
        cwd: workspace,
        provider: gateway,
        env: {
          HOME: home,
          NO_COLOR: "1",
        },
        width: 120,
        height: 40,
        stderrPath,
      });
      await session.waitForComposer(10_000);
      await session.sendText("render the nested blockquote fixture");
      await waitForLiveScrollbackText(session, lazySentinel);

      const expectNestedQuote = async (cols: number, minimumRows: number) => {
        const deadline = Date.now() + 10_000;
        const gutter = cols >= 3 ? 2 : cols === 2 ? 1 : 0;
        const prefix = " ".repeat(gutter) + "│ │ ";
        let grid: string[] = [];
        let terminalRows: string[] = [];
        while (Date.now() < deadline) {
          grid = await session!.capturePaneGrid();
          terminalRows = (await session!.captureFullScrollback()).split("\n");
          const quoteRows = terminalRows.filter((line) => line.startsWith(prefix));
          if (
            findFooter(grid) !== null &&
            quoteRows.length >= minimumRows &&
            terminalRows.some((line) => line.startsWith(prefix) && line.includes(lazySentinel))
          ) break;
          await new Promise((resolve) => setTimeout(resolve, 50));
        }

        const quoteRows = terminalRows.filter((line) => line.startsWith(prefix));
        expect(quoteRows.length).toBeGreaterThanOrEqual(minimumRows);
        expect(
          terminalRows.some((line) => line.startsWith(prefix) && line.includes(lazySentinel)),
        ).toBe(true);
        expect(terminalRows.join("\n")).not.toContain("> >");
        const footer = findFooter(grid);
        expect(footer).not.toBeNull();
        expect(grid[footer!.input]).toBe("│");
      };

      await expectNestedQuote(120, 1);
      await session.resizeWindow(48, 40, 500);
      await waitForTraceCount(tracePath, { scope: "resize", bodyIncludes: "settled_reset_committed" }, 1);
      await expectNestedQuote(48, 2);
      await session.resizeWindow(120, 40, 500);
      await waitForTraceCount(tracePath, { scope: "resize", bodyIncludes: "settled_reset_committed" }, 2);
      await expectNestedQuote(120, 1);

      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "large skills menu remains canonical across shrink grow and footer settle",
    async () => {
      const roots: string[] = [];
      for (const attempt of [1, 2]) {
        roots.push(await runLargeSkillResizeAttempt(attempt));
      }
      if (KEEP_LARGE_SKILL_ARTIFACTS) {
        console.log(`reirin resize artifacts:\n${roots.join("\n")}`);
        console.log(
          `Cleanup: rm -rf ${roots.map(quoteShellPath).join(" ")}`,
        );
      }
    },
    LARGE_SKILL_TIMEOUT,
  );

  test(
    "rapid four-skill resize keeps canonical skills menu content",
    async () => {
      const results: RapidSkillAttemptResult[] = [];
      for (const delayMs of [0, 75]) {
        results.push(await runRapidSkillResizeAttempt(delayMs, 1));
      }

      results.push(await runRapidSkillResizeAttempt(125, 1));
      if (KEEP_LARGE_SKILL_ARTIFACTS) {
        console.log(
          `reirin rapid resize artifacts:\n${results.map(({ root }) => root).join("\n")}`,
        );
      }
    },
    RAPID_SKILL_TIMEOUT,
  );

  test(
    "gated assistant chunks remain ordered across shrink and grow",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-resize-gated-stream-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "telemetry.jsonl");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      writeFileSync(stderrPath, "");
      if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);

      const markers = [
        "GATED_RESIZE_FIRST_CHUNK",
        "GATED_RESIZE_SECOND_CHUNK",
        "GATED_RESIZE_FINAL_CHUNK",
      ] as const;
      const gated = gatedResizeResponse(
        `${markers[0]}\n`,
        `${markers[1]}\n`,
        `${markers[2]}\n`,
      );
      const gateway = startFakeProvider([gated.response]);
      gateways.push(gateway);
      writeFileSync(
        join(root, "commands.txt"),
        [
          `cwd=${workspace}`,
          `HOME=${home}`,
          `binary=${REIRIN_BIN}`,
          "tmux_size=120x34",
          "1. submit gated assistant request",
          "2. wait for active stream",
          "3. resize 70x24 and release second chunk before settle",
          "4. resize 120x34 and wait for committed recovery",
          "5. release final chunk and assert final order",
          "",
        ].join("\n"),
      );

      session = await createResizeSession({
        cmd: reirinCommand({
          record: tapePath,
          recordInput: true,
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes:
            "frame_schedule,frame_diff,frame_commit,scroll,resize,worker",
        }),
        cwd: workspace,
        provider: gateway,
        env: {
          HOME: home,
          NO_COLOR: "1",
        },
        width: 120,
        height: 34,
        stderrPath,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      await session.waitForComposer(10_000);
      await session.sendText("stream across a resize");
      await session.waitForText("Answering", 30_000);
      const activeStage = await session.captureFullScrollback();
      expect(activeStage).not.toContain(markers[0]);
      expect(activeStage).not.toContain(markers[1]);
      expect(activeStage).not.toContain(markers[2]);
      writeFileSync(join(root, "scrollback-active-stream.txt"), activeStage);

      let resizeCount = committedResizeFrameCount(tracePath);
      await session.resizeWindow(70, 24, 0);
      gated.releaseSecond();
      await session.waitForText(markers[0], 30_000);
      await waitForCommittedResizeFrame(tracePath, resizeCount);
      const shrinkStage = await session.captureFullScrollback();
      expectOrderedMarkersWithoutBlankHole(shrinkStage, markers.slice(0, 1));
      expect(shrinkStage).not.toContain(markers[1]);
      expect(shrinkStage).not.toContain(markers[2]);
      writeFileSync(join(root, "scrollback-after-shrink.txt"), shrinkStage);

      resizeCount = committedResizeFrameCount(tracePath);
      await session.resizeWindow(120, 34, 0);
      await waitForCommittedResizeFrame(tracePath, resizeCount);
      const growStage = await session.captureFullScrollback();
      expectOrderedMarkersWithoutBlankHole(growStage, markers.slice(0, 1));
      expect(growStage).not.toContain(markers[1]);
      expect(growStage).not.toContain(markers[2]);
      writeFileSync(join(root, "scrollback-after-grow.txt"), growStage);

      gated.releaseFinal();
      await session.waitForText(markers[2], 30_000);
      const finalStage = await session.captureFullScrollback();
      expectOrderedMarkersWithoutBlankHole(finalStage, markers);
      writeFileSync(join(root, "scrollback-final.txt"), finalStage);
      writeFileSync(join(root, "pane-final.txt"), `${await session.capturePane()}\n`);

      const finalGrid = await session.capturePaneGrid();
      expect(finalGrid.filter((line) => line.trim() === "│")).toHaveLength(1);
      expect(findFooter(finalGrid)).not.toBeNull();
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const trace = readTelemetry(tracePath).logs;
      expect(findLog(trace, { bodyIncludes: "InvalidFrameScrollPlan" })).toBeUndefined();
      expect(findLog(trace, { scope: "frame_schedule", bodyIncludes: "attempt_restore outcome=error" })).toBeUndefined();
      expect(existsSync(tapePath)).toBe(true);
      expect(readFileSync(tapePath).byteLength).toBeGreaterThan(0);
      writeFileSync(
        join(root, "manifest.json"),
        `${JSON.stringify(
          {
            markers,
            stages: [
              "scrollback-active-stream.txt",
              "scrollback-after-shrink.txt",
              "scrollback-after-grow.txt",
              "scrollback-final.txt",
            ],
            pane: session.paneStatus(),
            size: session.paneSize(),
            requestCount: gateway.requests.length,
          },
          null,
          2,
        )}\n`,
      );
      if (KEEP_LARGE_SKILL_ARTIFACTS) {
        console.log(`reirin gated stream resize artifact:\n${root}`);
      }
    },
    60_000,
  );

  test(
    "visibly open slash picker adapts across shrink and grow without losing transcript state",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-resize-open-picker-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "telemetry.jsonl");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      writeFileSync(stderrPath, "");
      if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);
      writeFileSync(
        join(root, "commands.txt"),
        [
          `cwd=${workspace}`,
          `HOME=${home}`,
          `binary=${REIRIN_BIN}`,
          "tmux_size=120x34",
          "1. /permissions auto",
          "2. type / and assert /help selected",
          "3. resize 70x16 while picker remains open",
          "4. resize 120x34 while picker remains open",
          "5. close picker and run /permissions ask",
          "",
        ].join("\n"),
      );

      session = await createResizeSession({
        cmd: reirinCommand({
          record: tapePath,
          recordInput: true,
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes:
            "frame_schedule,frame_diff,frame_commit,scroll,resize,input",
        }),
        cwd: workspace,
        env: {
          HOME: home,
          NO_COLOR: "1",
        },
        width: 120,
        height: 34,
        stderrPath,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      await session.waitForComposer(10_000);
      const beforeMarker = "mode set to auto";
      const afterMarker = "mode set to ask";
      await session.sendText("/permissions auto");
      await session.waitForText(beforeMarker, 10_000);

      await session.sendLiteral("/");
      await session.waitForText("/help", 10_000);
      await session.waitForText("/new", 10_000);
      await waitForSelectedSlashLabel(session, "/help");
      const openStage = await waitForLiveScrollbackText(
        session,
        beforeMarker,
        10_000,
      );
      semanticMarkerRows(openStage, [beforeMarker]);
      writeFileSync(join(root, "scrollback-picker-open.txt"), openStage);

      await session.resizeWindow(70, 16, 250);
      await session.waitForText("/help", 10_000);
      await waitForSelectedSlashLabel(session, "/help");
      const shrinkStage = await session.captureFullScrollback();
      expect(shrinkStage).toMatch(/^Commands [1-9]\d* {2}type to filter\s+1–4\s*$/m);
      expect(shrinkStage).toContain("1–4");
      writeFileSync(join(root, "scrollback-after-shrink.txt"), shrinkStage);

      await session.resizeWindow(120, 34, 250);
      await session.waitForText("/help", 10_000);
      await waitForSelectedSlashLabel(session, "/help");
      const growStage = await waitForLiveScrollbackText(
        session,
        beforeMarker,
        10_000,
      );
      semanticMarkerRows(growStage, [beforeMarker]);
      // A taller terminal shows more commands than the old fixed six.
      expect(growStage).toContain("1–16");
      writeFileSync(join(root, "scrollback-after-grow.txt"), growStage);

      await session.sendKeys("C-u");
      await session.sendText("/permissions ask");
      await session.waitForText(afterMarker, 10_000);
      const finalStage = await session.captureFullScrollback();
      const markerRows = semanticMarkerRows(finalStage, [
        beforeMarker,
        afterMarker,
      ]);
      expect(markerRows[1]).toBeGreaterThan(markerRows[0]!);
      const finalLines = finalStage.split("\n");
      const blankRows = finalLines
        .slice(markerRows[0]! + 1, markerRows[1])
        .filter((line) => line.trim().length === 0);
      expect(blankRows).toHaveLength(1);
      expect(
        finalStage
          .split("\n")
          .some((line) => line.trimStart().startsWith("/permissions")),
      ).toBe(false);
      writeFileSync(join(root, "scrollback-final.txt"), finalStage);
      writeFileSync(join(root, "pane-final.txt"), `${await session.capturePane()}\n`);

      const finalGrid = await session.capturePaneGrid();
      expect(finalGrid.filter((line) => line.trim() === "│")).toHaveLength(1);
      expect(findFooter(finalGrid)).not.toBeNull();
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const trace = readTelemetry(tracePath).logs;
      expect(findLog(trace, { bodyIncludes: "InvalidFrameScrollPlan" })).toBeUndefined();
      expect(findLog(trace, { scope: "frame_schedule", bodyIncludes: "attempt_restore outcome=error" })).toBeUndefined();
      expect(existsSync(tapePath)).toBe(true);
      expect(readFileSync(tapePath).byteLength).toBeGreaterThan(0);
      writeFileSync(
        join(root, "manifest.json"),
        `${JSON.stringify(
          {
            markers: [beforeMarker, afterMarker],
            selected: "/help",
            stages: [
              "scrollback-picker-open.txt",
              "scrollback-after-shrink.txt",
              "scrollback-after-grow.txt",
              "scrollback-final.txt",
            ],
            pane: session.paneStatus(),
            size: session.paneSize(),
          },
          null,
          2,
        )}\n`,
      );
      if (KEEP_LARGE_SKILL_ARTIFACTS) {
        console.log(`reirin open picker resize artifact:\n${root}`);
      }
    },
    60_000,
  );

  test(
    "slash picker dismissal restores the resized short transcript boundary",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-resize-short-picker-dismissal-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");
      tempDirs.push(root);

      session = await createResizeSession({
        cmd: REIRIN_BIN,
        cwd: workspace,
        env: {
          HOME: home,
          NO_COLOR: "1",
        },
        width: 72,
        height: 16,
        stderrPath,
      });
      await session.waitForComposer(10_000);
      const marker = "mode set to auto";
      await session.sendText("/permissions auto");
      await session.waitForText(marker, 10_000);

      await session.resizeWindow(60, 12, 500);
      const baseline = await waitForSettledFooter(session);
      const baselineFooter = findFooter(baseline)!;

      await session.sendLiteral("/mod");
      await session.waitForText("/model", 10_000);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) => !pane.includes("/model"),
        10_000,
      );
      await Bun.sleep(250);

      const settled = await waitForSettledFooter(session);
      const settledFooter = findFooter(settled)!;
      expect(settledFooter).toEqual(baselineFooter);
      expect(
        settled.slice(0, settledFooter.start)
          .filter((line) => line.trim().length === 0).length,
      ).toBe(
        baseline.slice(0, baselineFooter.start)
          .filter((line) => line.trim().length === 0).length,
      );
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  const footerReleaseCases: Array<{
    issue: string;
    label: string;
    width: number;
    height: number;
    surfaceMarker: string;
    editedInput: string;
    fakeModels?: boolean;
    openSurface(active: TmuxSession): Promise<void>;
  }> = [
    {
      issue: "FXC-120",
      label: "help",
      width: 72,
      height: 16,
      surfaceMarker: "enter open",
      editedInput: "x",
      async openSurface(active) {
        await active.resizeWindow(60, 12, 500);
        await active.sendText("/help");
        await active.waitForText("enter open", TIMEOUT);
      },
    },
    {
      issue: "FXC-125",
      label: "cost",
      width: 120,
      height: 36,
      surfaceMarker: "[30 days]",
      editedInput: "x",
      async openSurface(active) {
        await active.sendText("/cost");
        await active.waitForText("[30 days]", TIMEOUT);
        await active.resizeWindow(60, 12, 500);
      },
    },
    {
      issue: "FXC-126",
      label: "model",
      width: 120,
      height: 36,
      surfaceMarker: "provider/model-a",
      editedInput: "x",
      fakeModels: true,
      async openSurface(active) {
        await active.sendText("/model");
        await active.waitForText("provider/model-a", TIMEOUT);
        await active.resizeWindow(60, 12, 500);
      },
    },
    {
      issue: "FXC-127",
      label: "workspace",
      width: 120,
      height: 36,
      surfaceMarker: "Workspace",
      editedInput: "x",
      async openSurface(active) {
        await active.sendText("/workspace");
        await active.waitForText("Workspace", TIMEOUT);
        await active.resizeWindow(60, 12, 500);
      },
    },
    {
      issue: "FXC-129",
      label: "file completion",
      width: 120,
      height: 36,
      surfaceMarker: "AGENTS.md",
      editedInput: "@AGx",
      async openSurface(active) {
        await active.sendLiteral("@AG");
        await active.waitForText("AGENTS.md", TIMEOUT);
        await active.resizeWindow(60, 12, 500);
      },
    },
  ];

  for (const surfaceCase of footerReleaseCases) {
    test(
      `${surfaceCase.issue} ${surfaceCase.label} release does not wait for the next edit to reflow`,
      async () => {
        const gateway = surfaceCase.fakeModels
          ? startFakeProvider([], {
              models: [{ id: FAKE_PROVIDER_MODEL }, { id: "provider/model-a" }],
            })
          : null;
        if (gateway) gateways.push(gateway);
        const fixture = await launchRecordedSurfaceSession(
          surfaceCase.label.replaceAll(" ", "-"),
          surfaceCase.width,
          surfaceCase.height,
          gateway,
        );
        session = fixture.active;
        await surfaceCase.openSurface(session);

        await session.sendKeys("Escape");
        await session.waitForPane(
          (pane) => !pane.includes(surfaceCase.surfaceMarker),
          TIMEOUT,
        );
        await Bun.sleep(250);
        const releasedGrid = await waitForSettledFooter(session);
        const releasedFooter = findFooter(releasedGrid)!;

        await session.sendLiteral("x");
        await session.waitForPane(
          (pane) =>
            pane.split("\n").some((line) =>
              isInputRow(line) && line.includes(surfaceCase.editedInput)
            ),
          TIMEOUT,
        );
        await Bun.sleep(150);
        const editedGrid = await waitForSettledFooter(session);
        const editedFooter = findFooter(editedGrid)!;

        expect(releasedFooter).toEqual(editedFooter);
        expect(session.paneStatus()).toEqual({ dead: false, status: null });
        expect(session.isPaneAlive()).toBe(true);
        expectEmptyStderr(fixture.stderrPath);
      },
      45_000,
    );
  }

  test(
    "FXC-122 workspace Add handoff suppresses only its synthetic completion row",
    async () => {
      const fixture = await launchRecordedSurfaceSession(
        "workspace-add",
        120,
        36,
      );
      session = fixture.active;
      // The lone completion row carries the selection caret.
      const isAddCompletionRow = (line: string) => /^(?:❯ )?add$/.test(line.trim());
      await session.sendText("/workspace");
      await session.waitForText("Workspace", TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) =>
          pane.split("\n").some((line) =>
            isInputRow(line) && line.includes("/workspace add")
          ),
        TIMEOUT,
      );
      await Bun.sleep(150);
      const handoffGrid = await session.capturePaneGrid();
      expect(handoffGrid.some(isAddCompletionRow)).toBe(false);

      await session.sendKeys("C-u");
      await session.sendLiteral("/workspace add ");
      await session.waitForPane(
        (pane) => pane.split("\n").some(isAddCompletionRow),
        TIMEOUT,
      );
      const directGrid = await session.capturePaneGrid();
      expect(directGrid.some(isAddCompletionRow)).toBe(true);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) =>
          !pane.split("\n").some(isAddCompletionRow) &&
          pane.split("\n").some((line) =>
            isInputRow(line) && line.includes("/workspace add")
          ),
        TIMEOUT,
      );
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(fixture.stderrPath);
    },
    45_000,
  );

  test(
    "wide user card survives resize without splitting a terminal cell",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-resize-wide-user-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      const tapePath = join(root, "session.reirintape");
      const panePath = join(root, "pane-final.txt");
      const scrollbackPath = join(root, "scrollback-final.txt");
      const statusPath = join(root, "pane-status.json");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");
      writeFileSync(
        join(root, "commands.txt"),
        [
          `cwd=${workspace}`,
          `HOME=${home}`,
          `binary=${REIRIN_BIN}`,
          "tmux_size=80x24",
          "resize=40x18",
          "prompt=34 ASCII cells + U+754C + U+1F642",
          "",
        ].join("\n"),
      );
      if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);

      const response = "wide user resize response complete";
      const prompt = `${"a".repeat(34)}界🙂`;
      const gateway = startFakeProvider([
        fakeProviderFinalText(response),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: reirinCommand({
          record: tapePath,
          recordInput: true,
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes: "render,resize,transcript,input,worker",
        }),
        cwd: workspace,
        provider: gateway,
        env: {
          HOME: home,
          TMUX: undefined,
        },
        width: 80,
        height: 24,
        stderrPath,
        remainOnExit: true,
        minimumHistoryLines: 1_000,
      });
      await session.waitForComposer(10_000);
      await session.resizeWindow(40, 18, 500);
      await session.sendLiteral(prompt);
      await session.sendKeys("Enter");
      const scrollback = await waitForLiveScrollbackText(
        session,
        response,
        30_000,
      );

      const pane = await session.capturePane();
      const status = session.paneStatus();
      writeFileSync(panePath, `${pane}\n`);
      writeFileSync(scrollbackPath, scrollback);
      writeFileSync(
        statusPath,
        `${JSON.stringify(
          {
            pane: status,
            size: session.paneSize(),
            alive: session.isPaneAlive(),
          },
          null,
          2,
        )}\n`,
      );

      expect(status).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expect(scrollback).toContain(response);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(findLog(readTelemetry(tracePath).logs, { bodyIncludes: "WideCellInvariantViolation" })).toBeUndefined();
      expect(existsSync(tapePath)).toBe(true);
      expect(readFileSync(tapePath).byteLength).toBeGreaterThan(0);
      if (KEEP_LARGE_SKILL_ARTIFACTS) {
        console.log(`reirin wide-user resize artifact:\n${root}`);
      }
    },
    TIMEOUT,
  );

  for (const [fromCols, fromRows, toCols, toRows] of [
    [120, 40, 60, 20],
    [100, 40, 100, 18],
    [120, 40, 80, 30],
    [80, 30, 120, 40],
  ] as const) {
    test(
      `resize ${fromCols}x${fromRows} to ${toCols}x${toRows} leaves one well-formed footer at the new size`,
      async () => {
        session = await launchAt(fromCols, fromRows);
        await session.resizeWindow(toCols, toRows);

        const grid = await waitForSettledFooter(session);
        expect(session.paneSize()).toEqual({ cols: toCols, rows: toRows });
        expect(findFooterBlocks(grid)).toHaveLength(1);
        expect(isInputRow(grid[findFooter(grid)!.input]!)).toBe(true);
        for (const row of grid.filter(isDividerRow)) {
          expect(row.length).toBeLessThanOrEqual(toCols);
        }
      },
      TIMEOUT,
    );
  }

  test(
    "typed input survives a shrink and stays visible",
    async () => {
      session = await launchAt(120, 40);
      await session.sendKeys("-l 'resize-footer-alpha resize-footer-beta resize-footer-gamma resize-footer-delta resize-footer-epsilon'");
      await new Promise((r) => setTimeout(r, 200));
      await session.resizeWindow(70, 24);

      const grid = await session.capturePaneGrid();
      expect(grid.join("\n")).toContain("resize-footer");
      expect(findFooterBlocks(grid)).toHaveLength(1);
    },
    TIMEOUT,
  );

  for (const { label, cols, rows, soft, expectInputRow } of [
    { label: "hard-newline input at 8x6", cols: 8, rows: 6, soft: false, expectInputRow: false },
    { label: "soft-wrapped input at 8x6", cols: 8, rows: 6, soft: true, expectInputRow: false },
    { label: "hard-newline input at height four", cols: 8, rows: 4, soft: false, expectInputRow: false },
    { label: "hard-newline input below footer_rows at 40x3", cols: 40, rows: 3, soft: false, expectInputRow: false },
    { label: "hard-newline input at height nine", cols: 8, rows: 9, soft: false, expectInputRow: true },
  ]) {
    test(
      `active ${label} survives a tiny valid resize and recovers`,
      async () => {
        const stderrPath = createStderrPath("active-tiny");
        const first = "ACTIVE_ROW_ALPHA";
        const second = "ACTIVE_ROW_BETA";
        session = await launchAt(80, 24, { stderrPath });
        if (soft) {
          await session.sendLiteral(`${first} ${"filler ".repeat(16)}${second}`);
          await waitForMarkersOnDistinctRows(session, first, second);
        } else {
          await enterHardNewlineInput(session, first, second);
        }

        await session.resizeWindow(cols, rows, 500);

        expect(session.paneStatus().dead).toBe(false);
        expect(session.isPaneAlive()).toBe(true);
        if (expectInputRow) expect((await session.capturePaneGrid()).some(isInputRow)).toBe(true);
        expectEmptyStderr(stderrPath);
        await recoverActiveInput(session, [first, second]);
      },
      TIMEOUT,
    );
  }

  test(
    "active file approval keeps canonical copy and selection across resize",
    async () => {
      const root = createFileApprovalRoot();
      const gateway = startFileApprovalGateway();
      const stderrPath = join(root.root, "stderr.txt");
      const tapePath = join(root.root, "active-file-approval.reirintape");
      writeFileSync(stderrPath, "");
      session = await createResizeSession({
        cmd: reirinCommand({ record: tapePath }),
        cwd: root.workspace,
        provider: gateway,
        env: {
          HOME: root.home,
          NO_COLOR: "1",
        },
        stderrPath,
        width: 80,
        height: 24,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Create the resize fixture.");
      await session.waitForText(FILE_APPROVAL_QUESTION, TIMEOUT);
      let fullBlock = findActiveFileApprovalBlock(
        await session.capturePaneGrid(),
      );
      expect(fullBlock).not.toBeNull();
      expect(fullBlock!.text).toContain("Permission needed");
      expect(fullBlock!.text).toContain("Write  +9  -0");
      expect(fullBlock!.text).toContain("resize-approved.txt");
      expect(fullBlock!.text).toContain("1. Yes");
      expect(fullBlock!.text).toContain(
        "Yes, and don't ask again for workspace files",
      );
      expect(fullBlock!.text).toContain("3. No");
      expect(fullBlock!.text).toContain("+ preview-nine");
      await session.sendKeys("Right");
      await session.sendKeys("Right");

      await session.resizeWindow(80, 6, 500);
      let pane = await session.waitForText("❯ 3. No", 5_000);
      expect(pane).toContain("1. Yes");
      expect(pane).toContain(
        "2. Yes, and don't ask again for workspace files",
      );
      expect(pane).not.toContain(FILE_APPROVAL_QUESTION);

      await session.resizeWindow(80, 8, 500);
      pane = await session.waitForText(FILE_APPROVAL_QUESTION, 5_000);
      expect(pane).toContain("resize-approved.txt");
      expect(pane).toContain("❯ 3. No");
      expect(pane).toContain("1. Yes");
      expect(pane).toContain(
        "2. Yes, and don't ask again for workspace files",
      );
      expect(pane).not.toContain("1Y");
      expect(pane).not.toContain("2A");
      expect(pane).not.toContain("3N");

      for (const height of [9, 11, 13]) {
        await session.resizeWindow(80, height, 500);
        pane = await session.waitForText("❯ 3. No", 5_000);
        expect(pane).toContain("1. Yes");
        expect(pane).toContain(
          "Yes, and don't ask again for workspace files",
        );
        expect(pane).not.toContain("1Y");
        expect(pane).not.toContain("2A");
        expect(pane).not.toContain("3N");
      }

      await session.resizeWindow(80, 17, 500);
      pane = await session.waitForText("1–3 choose", 5_000);
      expect(pane).toContain(FILE_APPROVAL_QUESTION);
      expect(pane).toContain("resize-approved.txt");
      expect(pane).toContain("+ preview-nine");
      expect(pane).toContain("pgup/pgdn scroll");
      expect(pane).not.toContain("omitted");
      fullBlock = findActiveFileApprovalBlock(await session.capturePaneGrid());
      expect(fullBlock).not.toBeNull();
      expect(
        fullBlock!.lines.filter((row) => row.includes("❯ 3. No")),
      ).toHaveLength(1);

      for (let index = 0; index < 2; index++) {
        await session.sendHexBytes([
          "1b", "5b", "3c", "36", "34", "3b", "31", "3b", "31", "4d",
        ]);
      }
      pane = await session.waitForText("+ preview-one", 5_000);
      expect(pane).toContain(FILE_APPROVAL_QUESTION);
      expect(pane).not.toContain("❯ 3. No");

      await session.resizeWindow(70, 17, 500);
      pane = await session.waitForText("+ preview-one", 5_000);
      expect(pane).toContain(FILE_APPROVAL_QUESTION);
      expect(pane).not.toContain("❯ 3. No");
      const approvalFrames = Buffer.concat(
        stdoutFrames(tapePath).map((frame) => frame.payload),
      ).toString();
      expect(countOccurrences(approvalFrames, "\x1b[?1049h")).toBe(1);
      expect(countOccurrences(approvalFrames, "\x1b[?1049l")).toBe(0);

      await session.sendKeys("Enter");
      await session.waitForText("resize denial complete", TIMEOUT);

      const resolvedFrames = Buffer.concat(
        stdoutFrames(tapePath).map((frame) => frame.payload),
      ).toString();
      expect(countOccurrences(resolvedFrames, "\x1b[?1049h")).toBe(1);
      expect(countOccurrences(resolvedFrames, "\x1b[?1049l")).toBe(1);

      expect(existsSync(join(root.workspace, "resize-approved.txt"))).toBe(false);
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "file approval affirmative enter waits for the resized frame to commit",
    async () => {
      const root = createFileApprovalRoot();
      const target = join(root.workspace, "resize-gated.txt");
      const content = [
        "gate-one",
        "gate-two",
        "gate-three",
        "gate-four",
        "gate-five",
        "gate-six",
        "gate-seven",
        "",
      ].join("\n");
      const gateway = startFakeProvider([
        fakeProviderToolCall("resize_gate_1", "write_file", {
          path: "resize-gated.txt",
          content,
        }),
        fakeProviderFinalText("resize approval complete"),
      ]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "resize-gated-stderr.txt");
      writeFileSync(stderrPath, "");
      session = await createResizeSession({
        cmd: reirinCommand(),
        cwd: root.workspace,
        provider: gateway,
        env: {
          HOME: root.home,
          NO_COLOR: "1",
        },
        stderrPath,
        width: 80,
        height: 24,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Create the resize-gated fixture.");
      await session.waitForText(FILE_APPROVAL_QUESTION, TIMEOUT);

      await session.resizeWindow(80, 6, 500);
      let pane = await session.waitForText(
        "❯ ! 1. Yes  resize to review",
        5_000,
      );
      await session.sendKeys("Enter");
      await new Promise((resolve) => setTimeout(resolve, 300));
      pane = await session.capturePane();
      expect(pane).toContain("❯ ! 1. Yes  resize to review");
      expect(existsSync(target)).toBe(false);

      execFileSync("tmux", [
        "resize-window",
        "-t",
        session.name,
        "-x",
        "80",
        "-y",
        "8",
        ";",
        "send-keys",
        "-t",
        session.name,
        "Enter",
      ]);
      await new Promise((resolve) => setTimeout(resolve, 300));
      pane = await session.capturePane();
      expect(existsSync(target)).toBe(false);
      expect(pane).toContain(FILE_APPROVAL_QUESTION);
      expect(pane).toContain("❯ 1. Yes");

      pane = await session.waitForText(FILE_APPROVAL_QUESTION, 5_000);
      await session.sendKeys("Enter");
      await session.waitForText("resize approval complete", TIMEOUT);

      expect(readFileSync(target, "utf8")).toBe(content);
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "file approval commits a later resize after affirmative acceptance",
    async () => {
      const root = createFileApprovalRoot();
      const target = join(root.workspace, "resize-after-approval.txt");
      const content = "accepted-before-resize\n";
      let releaseFinalResponse!: () => void;
      const finalResponseReady = new Promise<void>((resolve) => {
        releaseFinalResponse = () => resolve();
      });
      const gateway = startFakeProvider([
        fakeProviderToolCall("resize_after_approval_1", "write_file", {
          path: "resize-after-approval.txt",
          content,
        }),
        async () => {
          await finalResponseReady;
          return fakeProviderFinalText("post-approval resize complete");
        },
      ]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "resize-after-approval-stderr.txt");
      const tracePath = join(root.root, "resize-after-approval-telemetry.jsonl");
      writeFileSync(stderrPath, "");
      session = await createResizeSession({
        cmd: reirinCommand({
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes: "frame_schedule",
        }),
        cwd: root.workspace,
        provider: gateway,
        env: {
          HOME: root.home,
          NO_COLOR: "1",
        },
        stderrPath,
        width: 80,
        height: 24,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Create the post-approval resize fixture.");
      await session.waitForText(FILE_APPROVAL_QUESTION, TIMEOUT);
      await session.sendKeys("Enter");
      await waitForGatewayRequestCount(gateway, 2);

      expect(readFileSync(target, "utf8")).toBe(content);
      const resizeFramesBefore = committedResizeFrameCount(tracePath);

      await session.resizeWindow(60, 18, 500);
      await waitForCommittedResizeFrame(tracePath, resizeFramesBefore);

      expect(session.paneSize()).toEqual({ cols: 60, rows: 18 });
      expect(session.paneStatus().dead).toBe(false);
      expect(session.isPaneAlive()).toBe(true);
      const grid = await session.capturePaneGrid();
      expect(grid.join("\n")).toContain("│ Create the post-approval resize fixture.");
      expect(grid.join("\n")).not.toContain(FILE_APPROVAL_QUESTION);

      releaseFinalResponse();
      await session.waitForText("post-approval resize complete", TIMEOUT);

      expect(readFileSync(target, "utf8")).toBe(content);
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "rapid resize storm settles into exactly one footer",
    async () => {
      session = await launchAt(120, 40);
      await session.resizeWindow(110, 38, 20);
      await session.resizeWindow(100, 36, 20);
      await session.resizeWindow(90, 34, 20);
      await session.resizeWindow(80, 32, 400);

      expect(session.isAlive()).toBe(true);
      const grid = await waitForSettledFooter(session);
      expect(findFooterBlocks(grid)).toHaveLength(1);
    },
    TIMEOUT,
  );

  test(
    "grow with immediate input retains pre-paint resize reconciliation",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "reirin-resize-prepaint-input-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      const tapePath = join(root, "session.reirintape");
      const replayDir = join(root, "replay");
      const preReirinMarker = "PRE_LAUNCH_RESIZE_PREPAINT_7319";
      const firstMarker = "RESIZE_PREPAINT_TURN_A_COMPLETE";
      const secondMarker = "RESIZE_PREPAINT_TURN_B_COMPLETE";
      const launchCommand = `printf ${quoteShellPath(`${preReirinMarker}\n`)}; exec ${reirinCommand({
        record: tapePath,
        recordInput: true,
        logLevel: "debug",
        telemetryLog: tracePath,
        logScopes:
          "frame_schedule,frame_plan,frame_diff,frame_commit,scroll,resize,input,worker",
      })}`;
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      tempDirs.push(root);
      const gateway = startFakeProvider([
        fakeProviderFinalText(
          `${"alpha response wraps across the medium terminal width ".repeat(5)}${firstMarker}`,
        ),
        fakeProviderFinalText(
          `${"beta response also wraps across the medium terminal width ".repeat(5)}${secondMarker}`,
        ),
      ]);
      gateways.push(gateway);

      session = await createResizeSession({
        cmd: `/bin/sh -c ${quoteShellPath(launchCommand)}`,
        cwd: workspace,
        width: 80,
        height: 24,
        stderrPath,
        provider: gateway,
        env: {
          HOME: home,
          NO_COLOR: "1",
        },
      });
      await session.waitForComposer(10_000);

      await session.sendText(
        "first medium width turn with enough words to wrap the user card before resize",
      );
      await session.waitForText(firstMarker, TIMEOUT);
      await session.sendText(
        "second medium width turn with enough words to wrap the user card before resize",
      );
      await session.waitForText(secondMarker, TIMEOUT);
      await waitForGatewayRequestCount(gateway, 2);

      const beforeResizeLine = readTelemetry(tracePath).logs.length - 1;
      const beforeResizeFrame = readTapeFrames(tapePath).length;
      const paneTty = execFileSync(
        "tmux",
        ["display-message", "-p", "-t", session.name, "#{pane_tty}"],
        { encoding: "utf8", stdio: "pipe" },
      ).trim();
      // Drift the terminal position without updating reirin's shadow grid. Tmux
      // can then answer the resize probe while reconciliation is still blocked.
      writeFileSync(paneTty, "\x1b[3A");
      await session.resizeWindow(120, 40, 0);
      execFileSync("tmux", ["send-keys", "-t", session.name, "-l", "x"], {
        stdio: "pipe",
      });

      const resizeCycle = await waitForResizeCycle(
        tracePath,
        beforeResizeLine,
        (cycle) =>
          cycle.newSize.cols === 120 &&
          cycle.newSize.rows === 40 &&
          cycle.historyRowDelta !== 0,
        60_000,
      );
      expect(resizeCycle.historyRowDelta).not.toBe(0);
      const requestLine = readTelemetry(tracePath).logs.find(
        (line, index) =>
          index > beforeResizeLine &&
          matchesLog(line, { scope: "resize", bodyIncludes: "cursor_measure_requested protocol=ansi_tagged" }),
      );
      expect(requestLine).toBeDefined();
      expect(signedTraceField(requestLine!, "expected_reflow_row"))
        .toBeGreaterThan(3);
      await waitForTraceText(tracePath, { scope: "resize", bodyIncludes: "settled_reset_committed" });
      const finalGrid = await session.capturePaneGrid();
      const finalFooter = findFooter(finalGrid);
      expect(finalFooter).not.toBeNull();
      expect(finalGrid[finalFooter!.input]).toContain("│ x");

      const resizeLines = readTelemetry(tracePath).logs;
      const signalIndex = resizeLines.findIndex(
        (line, index) =>
          index >= beforeResizeLine && matchesLog(line, { scope: "frame_schedule", bodyIncludes: "resize_block begin" }),
      );
      const queryIndex = resizeLines.findIndex(
        (line, index) =>
          index > signalIndex && matchesLog(line, { scope: "resize", bodyIncludes: "cursor_measure_requested" }),
      );
      const liveApplyIndex = resizeLines.findIndex(
        (line, index) =>
          index > queryIndex &&
          matchesLog(line, { scope: "resize", bodyIncludes: "apply " }) &&
          line.body.includes("settled=false"),
      );
      expect(signalIndex).toBeGreaterThanOrEqual(beforeResizeLine);
      expect(queryIndex).toBeGreaterThan(signalIndex);
      expect(liveApplyIndex).toBeGreaterThan(queryIndex);
      expect(
        resizeLines
          .slice(signalIndex + 1, liveApplyIndex)
          .some((line) => matchesLog(line, { scope: "frame_schedule", bodyIncludes: "attempt_end outcome=committed" })),
      ).toBe(false);

      const resizeTapeFrames = await waitForResizeAndInputTapeFrames(
        tapePath,
        beforeResizeFrame,
        Buffer.from("x"),
      );
      const resizeFrameIndex = resizeTapeFrames.findIndex((frame) => frame.kind === 3);
      const inputFrameIndex = resizeTapeFrames.findIndex(
        (frame) => frame.kind === 2 && frame.payload.includes(Buffer.from("x")),
      );
      expect(resizeFrameIndex).toBeGreaterThanOrEqual(0);
      expect(inputFrameIndex).toBeGreaterThanOrEqual(0);

      execFileSync(REIRIN_BIN, ["replay", tapePath, "--frames-dir", replayDir], {
        cwd: workspace,
        env: inheritedEnv(),
        stdio: "pipe",
      });
      const gridPaths = readdirSync(join(replayDir, "frames"))
        .filter((name) => name.endsWith(".grid.txt"))
        .sort()
        .map((name) => join(replayDir, "frames", name));
      const replayFrames = gridPaths.map((gridPath) => ({
        grid: readFileSync(gridPath, "utf8"),
        metadata: JSON.parse(
          readFileSync(gridPath.replace(".grid.txt", ".json"), "utf8"),
        ) as {
          cursor: { row: number; col: number; visible: boolean };
          footer_candidates: Array<{ input: number }>;
        },
      }));
      const firstInputFrame = replayFrames.find(
        (frame) =>
          frame.grid.includes("│ x") && frame.metadata.cursor.visible,
      );
      const finalFooterFrame = replayFrames.findLast(
        (frame) => frame.metadata.cursor.visible,
      );
      expect(firstInputFrame).toBeDefined();
      expect(finalFooterFrame).toBeDefined();
      expect(firstInputFrame!.metadata.cursor.row).toBe(
        finalFooterFrame!.metadata.cursor.row,
      );
      expect(finalFooterFrame!.metadata.cursor.row).toBe(finalFooter!.input + 1);

      const visibleViewport = finalGrid.join("\n");
      expect(countOccurrences(visibleViewport, firstMarker)).toBe(1);
      expect(countOccurrences(visibleViewport, secondMarker)).toBe(1);
      expect(countOccurrences(visibleViewport, "│ x")).toBe(1);
      expect(visibleViewport).not.toContain(preReirinMarker);
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "tmux resize preserves column-one CPR-shaped paste bytes in the submitted prompt",
    async () => {
      const dir = mkdtempSync(join(tmpdir(), "reirin-resize-cpr-paste-"));
      tempDirs.push(dir);
      const tracePath = join(dir, "telemetry.jsonl");
      const stderrPath = join(dir, "stderr.log");
      const gateway = startFakeProvider([
        fakeProviderFinalText("CPR-shaped paste resize complete"),
      ], { models: [{
        id: FAKE_PROVIDER_MODEL,
        context_window: 16_000_000,
        max_output_tokens: 64_000,
      }] });
      gateways.push(gateway);

      session = await createResizeSession({
        cmd: reirinCommand({
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes: "input,worker,resize",
        }),
        width: 120,
        height: 40,
        stderrPath,
        provider: gateway,
      });
      await session.waitForComposer(10_000);

      await session.sendHexBytes(["1b", "5b", "32", "30", "30", "7e"]);
      await waitForTraceText(tracePath, { scope: "input", bodyIncludes: "paste begin owner=composer" });
      await session.resizeWindow(90, 28, 0);
      const targetBytes = 5_000_000;
      const cprPattern = "\x1b[1;1R";
      const patternBytes = Buffer.byteLength(cprPattern);
      const rawPayload =
        cprPattern.repeat(Math.floor(targetBytes / patternBytes)) +
        "x".repeat(targetBytes % patternBytes);
      const expectedPrompt = rawPayload.replaceAll("\x1b", "");
      expect(Buffer.byteLength(rawPayload)).toBe(targetBytes);

      const buffer = `${session.name}-cpr-paste`;
      execFileSync("tmux", ["load-buffer", "-b", buffer, "-"], {
        input: rawPayload,
        stdio: ["pipe", "pipe", "pipe"],
      });
      execFileSync("tmux", [
        "paste-buffer",
        ...tmuxRawPasteFlags(),
        "-d",
        "-b",
        buffer,
        "-t",
        session.name,
      ]);

      await session.sendHexBytes(["1b", "5b", "32", "30", "31", "7e"]);
      const completedPasteTrace = await waitForTraceText(
        tracePath,
        { scope: "input", bodyIncludes: `paste end owner=composer bytes=${Buffer.byteLength(expectedPrompt)}` },
        60_000,
      );
      const pasteEndIndex = completedPasteTrace.findIndex((log) => matchesLog(log, { scope: "input", bodyIncludes: "paste end owner=composer" }));
      expect(findLog(completedPasteTrace.slice(0, pasteEndIndex), { scope: "resize", bodyIncludes: "cursor_measure_requested" })).toBeUndefined();
      await session.sendKeys("Enter");

      await waitForTraceText(
        tracePath,
        { scope: "resize", bodyIncludes: "cursor_measure_requested protocol=ansi_tagged" },
      );
      expect(await waitForQueuedPromptBytes(tracePath, 60_000)).toBe(
        Buffer.byteLength(expectedPrompt),
      );
      expect(
        await waitForSubmittedUserText(gateway, tracePath, stderrPath),
      ).toBe(expectedPrompt);
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "probe-first resize keeps a terminal reply paste-owned",
    async () => {
      const dir = mkdtempSync(join(tmpdir(), "reirin-resize-cpr-paste-late-"));
      tempDirs.push(dir);
      const tracePath = join(dir, "telemetry.jsonl");
      const stderrPath = join(dir, "stderr.log");
      const gateway = startFakeProvider([
        fakeProviderFinalText("Late CPR-shaped paste resize complete"),
      ]);
      gateways.push(gateway);

      session = await createResizeSession({
        cmd: reirinCommand({
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes: "input,worker,resize",
        }),
        width: 120,
        height: 40,
        stderrPath,
        provider: gateway,
        env: {
          TMUX: undefined,
        },
      });
      await session.waitForComposer(10_000);

      const traceStartIndex = readTelemetry(tracePath).logs.length;
      const pasteStartInjector = Bun.spawn([
        process.execPath,
        "-e",
        `import { findLog, readTelemetry } from ${JSON.stringify(join(import.meta.dirname, "telemetry-log.ts"))};
         const [path, target, offset] = process.argv.slice(1);
         let attempt = 0;
         while (!findLog(readTelemetry(path).logs.slice(Number(offset)), {
           scope: "resize", bodyIncludes: "cursor_measure_requested protocol=private",
         })) {
           if (++attempt >= 2000) process.exit(124);
           // Poll the real subprocess sink; fake timers cannot drive its file writes.
           await Bun.sleep(5);
         }
         const result = Bun.spawnSync(["tmux", "send-keys", "-t", target, "-H", "1b", "5b", "32", "30", "30", "7e"]);
         process.exit(result.exitCode);`,
        tracePath,
        session.name,
        String(traceStartIndex),
      ], {
        stdout: "ignore",
        stderr: "pipe",
      });
      try {
        await session.resizeWindow(90, 28, 0);
        const injectorExit = await pasteStartInjector.exited;
        if (injectorExit !== 0) {
          const injectorStderr = await new Response(
            pasteStartInjector.stderr,
          ).text();
          throw new Error(
            `paste-start injector exited ${injectorExit}: ${injectorStderr}`,
          );
        }
      } finally {
        if (pasteStartInjector.exitCode === null) pasteStartInjector.kill();
      }
      const pausedTrace = await waitForTraceText(
        tracePath,
        { scope: "resize", bodyIncludes: "cursor_measure_paused reason=paste_start" },
      );
      const requestedIndex = pausedTrace.findIndex((log) => matchesLog(log, { scope: "resize", bodyIncludes: "cursor_measure_requested protocol=private" }));
      const pausedIndex = pausedTrace.findIndex((log) => matchesLog(log, { scope: "resize", bodyIncludes: "cursor_measure_paused reason=paste_start" }));
      expect(requestedIndex).toBeGreaterThanOrEqual(0);
      expect(requestedIndex).toBeLessThan(pausedIndex);
      const cursor = session.cursorPosition();
      const delayedReply = Buffer.from(
        `\x1b[?${cursor.row + 1};1R\x1b[?${cursor.row + 1};2R`,
      );
      const expectedPrompt = `before${delayedReply.toString().replaceAll("\x1b", "")}after`;
      await session.sendLiteral("before");
      sendRawTmuxBytes(session, "in-paste-cpr", delayedReply);
      await session.sendLiteral("after");
      await session.sendHexBytes(["1b", "5b", "32", "30", "31", "7e"]);
      const completedPasteTrace = await waitForTraceText(
        tracePath,
        { scope: "input", bodyIncludes: `paste end owner=composer bytes=${Buffer.byteLength(expectedPrompt)}` },
      );
      const pasteEndIndex = completedPasteTrace.findIndex((log) => matchesLog(log, { scope: "input", bodyIncludes: "paste end owner=composer" }));
      expect(findLog(completedPasteTrace.slice(0, pasteEndIndex), { scope: "resize", bodyIncludes: "cursor_measure expected_reflow_row=" })).toBeUndefined();
      await session.sendKeys("Enter");

      expect(await waitForQueuedPromptBytes(tracePath, 60_000)).toBe(
        Buffer.byteLength(expectedPrompt),
      );
      expect(
        await waitForSubmittedUserText(gateway, tracePath, stderrPath),
      ).toBe(expectedPrompt);
      expect(findFooter(await session.capturePaneGrid())).not.toBeNull();
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "timed-out cursor probe does not leak a partial private CSI into later paste",
    async () => {
      const dir = mkdtempSync(join(tmpdir(), "reirin-resize-probe-timeout-"));
      tempDirs.push(dir);
      const tracePath = join(dir, "telemetry.jsonl");
      const stderrPath = join(dir, "stderr.log");
      const gateway = startFakeProvider([
        fakeProviderFinalText("probe timeout complete"),
      ]);
      gateways.push(gateway);

      session = await createResizeSession({
        cmd: reirinCommand({
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes: "input,worker,resize",
        }),
        width: 120,
        height: 40,
        stderrPath,
        provider: gateway,
        env: {
          TMUX: undefined,
        },
      });
      await session.waitForComposer(10_000);

      await session.resizeWindow(90, 28, 0);
      await waitForTraceText(
        tracePath,
        { scope: "resize", bodyIncludes: "cursor_measure_requested protocol=private" },
      );

      await session.sendHexBytes(["1b", "5b", "3f", "31", "32"]);
      await waitForTraceText(tracePath, { scope: "resize", bodyIncludes: "cursor_measure_failed err=Timeout" });
      await session.sendHexBytes(["1b", "5b", "32", "30", "30", "7e"]);
      await session.sendLiteral("kept");
      await session.sendHexBytes(["1b", "5b", "32", "30", "31", "7e"]);
      await session.sendKeys("Enter");

      expect(await waitForQueuedPromptBytes(tracePath)).toBe(4);
      expect(
        await waitForSubmittedUserText(gateway, tracePath, stderrPath),
      ).toBe("kept");
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "settled resize clears pre-reirin scrollback in both startup modes",
    async () => {
      for (const startupScrollback of [true, false]) {
        const root = mkdtempSync(join(tmpdir(), "reirin-resize-history-reset-"));
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const marker = `PRE_LAUNCH_MARKER_${startupScrollback ? "ON" : "OFF"}_6179`;
        mkdirSync(join(home, ".reirin"), { recursive: true });
        mkdirSync(workspace, { recursive: true });
        writeFileSync(
          join(home, ".reirin", "settings.json"),
          JSON.stringify({ startup_scrollback: startupScrollback }),
        );
        tempDirs.push(root);
        session = await createResizeSession({
          cmd: `sh -c ${quoteShellPath(`printf '${marker}\\n'; exec ${reirinCommand()}`)}`,
          cwd: workspace,
          env: { HOME: home },
          width: 120,
          height: 40,
        });
        await session.waitForComposer(10_000);
        expect(await session.captureFullScrollback()).toContain(marker);

        await session.sendText("/help");
        await session.waitForPane((pane) => findInlineHelpPicker(pane.split("\n")) !== null, 5_000);
        await session.resizeWindow(84, 28, 500);

        const catalog = await session.capturePaneGrid();
        expect(catalog.join("\n")).not.toContain(marker);
        expect(findInlineHelpPicker(catalog)).not.toBeNull();

        await session.sendKeys("Escape");
        await session.waitForPane(
          (pane) => hasEmptyComposer(pane) && !pane.includes("enter open"),
          5_000,
        );
        const scrollback = await session.captureFullScrollback();
        expect(scrollback).not.toContain(marker);
        expect(scrollback).not.toMatch(/^Commands \d+\b/m);
        const finalGrid = await session.capturePaneGrid();
        expect(findFooter(finalGrid), finalGrid.join("\n")).not.toBeNull();

        await session.kill();
        session = null;
      }
    },
    TIMEOUT,
  );

  test(
    "idle theme monitoring stays silent and notifications retint the transcript once",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-theme-reset-replay-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "telemetry.jsonl");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "theme-reset.reirintape");
      tempDirs.push(root);
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      writeFileSync(stderrPath, "");

      const inlineMarker = "THEME_RESET_INLINE_CODE";
      const inlineTailMarker = "THEME_RESET_INLINE_TAIL";
      const responseFence = textHex("\x1b[?1;2c");
      const darkBackground = textHex("\x1b]11;rgb:0000/0000/0000\x1b\\");
      const lightBackground = textHex("\x1b]11;rgb:ffff/ffff/ffff\x1b\\");
      const gateway = startFakeProvider([
        fakeProviderFinalText(
          `THEME_RESET_FIRST_RESPONSE \`${inlineMarker} ${"x".repeat(10_000)}\` ${inlineTailMarker}\n`,
        ),
        fakeProviderFinalText("THEME_RESET_SECOND_RESPONSE"),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: reirinCommand({
          record: tapePath,
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes: "theme,frame_schedule,frame_commit,resize",
        }),
        cwd: workspace,
        provider: gateway,
        env: {
          HOME: home,
          // The retint is asserted by the light tertiary color.
          NO_COLOR: undefined,
        },
        stderrPath,
        width: 120,
        height: 40,
      });
      await session.waitForComposer(TIMEOUT);
      await new Promise((resolve) => setTimeout(resolve, 200));
      const initialInputRows = (await session.capturePaneGrid()).filter(isInputRow);
      expect(initialInputRows).toEqual(["│"]);
      await session.sendText("Record a theme reset transcript marker.");
      await session.waitForText(inlineTailMarker, TIMEOUT);

      const resetCountBefore = countOccurrences(
        Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload)).toString(),
        "\x1b[3J",
      );
      let trace = readTelemetry(tracePath).logs;
      let fenceRequests = trace.filter((log) => matchesLog(log, { scope: "theme", bodyIncludes: "theme_query_requested kind=response_fence" })).length;
      let backgroundRequests = trace.filter((log) => matchesLog(log, { scope: "theme", bodyIncludes: "theme_query_requested kind=background" })).length;
      const stdoutBeforeIdle = Buffer.concat(
        stdoutFrames(tapePath).map((frame) => frame.payload),
      ).toString();
      const rawFenceRequests = countOccurrences(stdoutBeforeIdle, "\x1b[c");
      const rawBackgroundRequests = countOccurrences(
        stdoutBeforeIdle,
        "\x1b]11;?\x1b\\",
      );

      await new Promise((resolve) => setTimeout(resolve, 1_300));
      trace = readTelemetry(tracePath).logs;
      expect(trace.filter((log) => matchesLog(log, { scope: "theme", bodyIncludes: "theme_query_requested kind=response_fence" })).length).toBe(
        fenceRequests,
      );
      expect(trace.filter((log) => matchesLog(log, { scope: "theme", bodyIncludes: "theme_query_requested kind=background" })).length).toBe(
        backgroundRequests,
      );
      const stdoutAfterIdle = Buffer.concat(
        stdoutFrames(tapePath).map((frame) => frame.payload),
      ).toString();
      expect(countOccurrences(stdoutAfterIdle, "\x1b[c")).toBe(rawFenceRequests);
      expect(countOccurrences(stdoutAfterIdle, "\x1b]11;?\x1b\\")).toBe(
        rawBackgroundRequests,
      );

      sendRawTmuxBytes(
        session,
        "initial-theme-notification",
        Buffer.from("\x1b[?997;2n"),
      );
      await waitForTraceCount(
        tracePath,
        { scope: "theme", bodyIncludes: "theme_query_requested kind=response_fence" },
        fenceRequests + 1,
      );
      await waitForTraceCount(
        tracePath,
        { scope: "theme", bodyIncludes: "theme_query_requested kind=background" },
        backgroundRequests + 1,
      );
      await session.sendHexBytes([
        ...responseFence,
        ...darkBackground,
        ...lightBackground,
        ...responseFence,
      ]);
      await waitForTraceText(tracePath, { scope: "theme", bodyIncludes: "theme_update_settled light=true rgb=terminal" });
      await waitForTapeOutputCount(tapePath, "\x1b[3J", resetCountBefore + 1);

      const replayed = await session.waitForText(inlineTailMarker, TIMEOUT);
      expect(replayed).not.toContain("?997");
      expect(replayed).not.toContain("rgb:ffff");
      expect((await session.capturePaneGrid()).join("\n")).not.toContain("rgb:ffff");
      const stdoutAfterLightTheme = Buffer.concat(
        stdoutFrames(tapePath).map((frame) => frame.payload),
      ).toString();
      const lightReplayStart = stdoutAfterLightTheme.lastIndexOf("\x1b[3J");
      expect(lightReplayStart).toBeGreaterThanOrEqual(0);
      const lightReplayAndTail = stdoutAfterLightTheme.slice(lightReplayStart);
      // Light tertiary (108;107;102) replaces the dark tertiary (156;154;146) in the replay.
      expect(lightReplayAndTail).toContain("\x1b[38;2;108;107;102m");
      expect(lightReplayAndTail).not.toContain("\x1b[38;2;156;154;146m");
      const resetCountAfter = countOccurrences(
        Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload)).toString(),
        "\x1b[3J",
      );
      expect(resetCountAfter).toBe(resetCountBefore + 1);
      expect(
        countOccurrences(
          await session.captureFullScrollback(),
          "THEME_RESET_FIRST_RESPONSE",
        ),
      ).toBe(1);

      trace = readTelemetry(tracePath).logs;
      fenceRequests = trace.filter((log) => matchesLog(log, { scope: "theme", bodyIncludes: "theme_query_requested kind=response_fence" })).length;
      backgroundRequests = trace.filter((log) => matchesLog(log, { scope: "theme", bodyIncludes: "theme_query_requested kind=background" })).length;
      sendRawTmuxBytes(
        session,
        "theme-notification",
        Buffer.from("\x1b[?997;2n"),
      );
      const queryTrace = await waitForTraceCount(
        tracePath,
        { scope: "theme", bodyIncludes: "theme_query_requested kind=background" },
        backgroundRequests + 1,
      );
      expect(
        queryTrace.filter((log) => matchesLog(log, { scope: "theme", bodyIncludes: "theme_query_requested kind=response_fence" })).length,
      ).toBeGreaterThanOrEqual(fenceRequests + 1);
      await session.sendHexBytes([
        ...responseFence,
        ...lightBackground,
        ...darkBackground,
        ...responseFence,
      ]);
      await waitForTraceText(tracePath, { scope: "theme", bodyIncludes: "theme_update_settled light=false rgb=terminal" });
      expect(
        await waitForTapeOutputCount(tapePath, "\x1b[3J", resetCountBefore + 2),
      ).toBe(resetCountBefore + 2);

      await session.sendText("Confirm input survives the theme reset.");
      await session.waitForText("THEME_RESET_SECOND_RESPONSE", TIMEOUT);
      expect(session.isPaneAlive()).toBe(true);
      trace = readTelemetry(tracePath).logs;
      expect(findLog(trace, { scope: "theme", bodyIncludes: "rgb=fallback" })).toBeUndefined();
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );
});
