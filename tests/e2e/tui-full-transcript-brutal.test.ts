import { findLog, matchesLog, readTelemetry, type TelemetryLog } from "./telemetry-log";
import { expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { platform, tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN } from "../evals/eval-helpers";
import {
  composerContains,
  debugArgs,
  FAKE_PROVIDER_MODEL,
  type FakeProvider,
  fakeProviderFinalText,
  fakeProviderToolCall,
  fakeProviderSse,
  fakeShellRun,
  hasEmptyComposer,
  parseChatRequest,
  startDynamicFakeProvider,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { stdoutFrames } from "./render-lab/tape";
import { sessionEventsPath } from "./session-fixtures";

const STRESS_LOG_SCOPES =
  "full_transcript_cache,full_transcript,scroll,frame_render,terminal_diff,frame_schedule,frame_plan,resize";

const TIMEOUT = 30_000;
const INPUT_SANITY_BUDGET_MS = 5_000;
const BURST_NAVIGATION_EVENTS = 2_048;
const FULL_FOOTER = "↑↓ scroll";
const HISTORY_DONE = "CTRL_O_BRUTAL_HISTORY_DONE";
const LIVE_DONE = "CTRL_O_BRUTAL_LIVE_DONE";
const DRAFT = "CTRL_O_BRUTAL_UNSENT_DRAFT";
const RESUME_DRAFT = "CTRL_O_BRUTAL_RESUME_DRAFT";
const TAIL_SENTINEL = "CTRL_O_TAIL_SENTINEL";
const VIEWPORT_ALLOWANCE_BYTES = 64 * 1024;
const RESIZE_SIZES = [[48, 18], [132, 42], [80, 24], [104, 30]] as const;
const CTRL_O = ["0f"] as const;
const PAGE_UP = ["1b", "5b", "35", "7e"] as const;
const PAGE_DOWN = ["1b", "5b", "36", "7e"] as const;
const WHEEL_UP = ["1b", "5b", "3c", "36", "34", "3b", "31", "3b", "31", "4d"] as const;

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

type StressConfig = {
  label: string;
  batches: number;
  toolsPerBatch: number;
  chatLinesPerBatch: number;
  chatProfile?: "verbose" | "realistic-compact";
  fileLines: number;
  liveLines: number;
  liveDelaySeconds?: number;
  historyTimeoutMs?: number;
  cycles: number;
  settledCycles?: number;
  resumeCycles: number;
  oldestPageCount?: number;
  minimumHistoryLines?: number;
  retainArtifacts?: boolean;
  profileSeconds?: number;
};

type TransitionKind = "full" | "scroll" | "close" | "resize" | "ready";

type StressMetrics = {
  transitions: Record<TransitionKind, number[]>;
  terminalBytes: Record<TransitionKind, number[]>;
};

type StressRoot = {
  root: string;
  home: string;
  workspace: string;
  stderrPath: string;
  resumedStderrPath: string;
  tapePath: string;
  metricsPath: string;
  profilePath: string;
  tracePath: string;
  resumedTracePath: string;
};

type ProjectionWindowTrace = {
  cols: number;
  offset: number;
};

function pad(value: number, width = 4): string {
  return String(value).padStart(width, "0");
}

function toolMarker(index: number): string {
  return `CTRL_O_BRUTAL_TOOL_${pad(index)}`;
}

function fixturePath(index: number): string {
  return `fixture-${pad(index)}.txt`;
}

function compactChatMarker(globalLine: number): string {
  return `L${pad(globalLine, 5)}`;
}

function firstChatMarker(config: StressConfig): string {
  return config.chatProfile === "realistic-compact"
    ? compactChatMarker(0)
    : "CTRL_O_BRUTAL_CHAT_B00_L0000";
}

function lastChatMarker(config: StressConfig): string {
  const totalLines = config.batches * config.chatLinesPerBatch;
  return config.chatProfile === "realistic-compact"
    ? compactChatMarker(totalLines - 1)
    : `CTRL_O_BRUTAL_CHAT_B${pad(config.batches - 1, 2)}_L${pad(config.chatLinesPerBatch - 1)}`;
}

function countOccurrences(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

function committedAssistantOccurrences(home: string, assistant: string): number {
  const sessionsRoot = join(home, ".reirin", "sessions");
  let count = 0;
  for (const entry of readdirSync(sessionsRoot, { withFileTypes: true })) {
    if (!entry.isDirectory() || entry.name === "latest") continue;
    const eventsPath = sessionEventsPath(join(sessionsRoot, entry.name));
    if (!existsSync(eventsPath)) continue;
    for (const line of readFileSync(eventsPath, "utf8").split("\n")) {
      if (line.length === 0) continue;
      const event = JSON.parse(line) as {
        event?: { assistant?: { text?: string } };
      };
      if (event.event?.assistant?.text === assistant) {
        count += 1;
      }
    }
  }
  return count;
}

function percentile(values: number[], fraction: number): number {
  if (values.length === 0) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.ceil(sorted.length * fraction) - 1)]!;
}

function summarize(values: number[]) {
  return {
    count: values.length,
    p50Ms: Number(percentile(values, 0.5).toFixed(3)),
    p90Ms: Number(percentile(values, 0.9).toFixed(3)),
    p95Ms: Number(percentile(values, 0.95).toFixed(3)),
    p99Ms: Number(percentile(values, 0.99).toFixed(3)),
    maxMs: Number(Math.max(0, ...values).toFixed(3)),
  };
}

function summarizeBytes(values: number[]) {
  return {
    count: values.length,
    p50Bytes: percentile(values, 0.5),
    p90Bytes: percentile(values, 0.9),
    p95Bytes: percentile(values, 0.95),
    p99Bytes: percentile(values, 0.99),
    maxBytes: Math.max(0, ...values),
  };
}

function summarizeMemory(values: number[]) {
  return {
    startRssKib: values[0],
    endRssKib: values.at(-1),
    peakRssKib: Math.max(...values),
    growthRssKib: values.at(-1)! - values[0]!,
  };
}

function reirinCommand(args: readonly string[]): string {
  return [REIRIN_BIN, ...args].map((arg) => `'${arg.replace(/'/g, "'\\''")}'`).join(" ");
}

function gatewayEnv(
  home: string,
  gateway: FakeProvider,
  settings: Record<string, unknown> = {},
) {
  return {
    ...gateway.env(home, { language: "en", ...settings }),
    NO_COLOR: "1",
  };
}

function makeRoot(label: string): StressRoot {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `reirin-ctrl-o-${label}-`)));
  return {
    root,
    home: join(root, "home"),
    workspace: join(root, "workspace"),
    stderrPath: join(root, "stderr.log"),
    resumedStderrPath: join(root, "resumed-stderr.log"),
    tapePath: join(root, "ctrl-o-brutal.reirintape"),
    metricsPath: join(root, "ctrl-o-latency.json"),
    profilePath: join(root, "ctrl-o.sample.txt"),
    tracePath: join(root, "ctrl-o-cache-telemetry.jsonl"),
    resumedTracePath: join(root, "ctrl-o-resumed-cache-telemetry.jsonl"),
  };
}

function toolEvent(index: number, fileLines: number): object {
  const marker = toolMarker(index);
  const path = fixturePath(index);
  const common = {
    type: "tool-call",
    toolCallId: `ctrl-o-brutal-call-${pad(index)}`,
  };
  switch (index % 5) {
    case 0:
    case 1:
      return { ...common, toolName: "read_file", input: { path, line_count: fileLines } };
    case 2:
      return {
        ...common,
        toolName: "grep_files",
        input: {
          pattern: marker,
          path,
          mode: "matches",
          head_limit: 20,
          context_lines: 1,
        },
      };
    case 3:
      return {
        ...common,
        toolName: "glob_files",
        input: { pattern: path, mode: "matches" },
      };
    default:
      return {
        ...common,
        toolName: "read_file",
        input: { path: `missing-${marker}.txt`, line_count: fileLines },
      };
  }
}

function realisticChatLine(batch: number, line: number, linesPerBatch: number): string {
  const globalLine = batch * linesPerBatch + line;
  const marker = compactChatMarker(globalLine);
  switch (line) {
    case 0:
      return `## Turn ${batch + 1} ${marker}`;
    case 1:
      return "```zig";
    case 2:
      return `const x_${batch} = 1; // ${marker}`;
    case 3:
      return "```";
    case 4:
      return `| item | state | ${marker}`;
    case 5:
      return "| --- | --- |";
    case 6:
      return `| ${batch} | ok |`;
    case 7:
      return `- [x] task ${marker}`;
    case 8:
      return `> note ${marker}`;
    case 9:
      return "";
    default:
      switch (globalLine % 6) {
        case 0:
          return `${marker} x=1`;
        case 1:
          return `${marker} - [x]`;
        case 2:
          return `${marker} {"ok":1}`;
        case 3:
          return `${marker} fn(){}`;
        case 4:
          return `${marker} $ test`;
        default:
          return `${marker} 界`;
      }
  }
}

function batchResponse(
  batch: number,
  config: StressConfig,
): Response {
  const firstTool = batch * config.toolsPerBatch;
  const chat = Array.from(
    { length: config.chatLinesPerBatch },
    (_, line) => config.chatProfile === "realistic-compact"
      ? realisticChatLine(batch, line, config.chatLinesPerBatch)
      : `CTRL_O_BRUTAL_CHAT_B${pad(batch, 2)}_L${pad(line)} ` +
        `real-world transcript payload ${"wrap-me-".repeat(9)} 界 e\u0301 👩‍💻`,
  ).join("\n");
  const events: object[] = [
    {
      type: "text-delta",
      id: `ctrl-o-brutal-answer-${batch}`,
      delta: `${chat}\n`,
    },
  ];
  for (let offset = 0; offset < config.toolsPerBatch; offset += 1) {
    events.push(toolEvent(firstTool + offset, config.fileLines));
  }
  events.push({
    type: "text-delta",
    id: `ctrl-o-brutal-tail-${batch}`,
    delta: `${TAIL_SENTINEL}_B${pad(batch, 2)}\n`,
  });
  events.push({
    type: "finish",
    finishReason: { unified: "tool-calls", raw: "tool-calls" },
  });
  return fakeProviderSse(events);
}

function prepareFixture(config: StressConfig): {
  paths: StressRoot;
  gateway: FakeProvider;
  totalTools: number;
} {
  const paths = makeRoot(config.label);
  mkdirSync(join(paths.home, ".reirin"), { recursive: true, mode: 0o700 });
  mkdirSync(paths.workspace);
  writeFileSync(paths.stderrPath, "");
  writeFileSync(paths.resumedStderrPath, "");
  writeFileSync(paths.tracePath, "");
  writeFileSync(paths.resumedTracePath, "");
  writeFileSync(
    join(paths.home, ".reirin", "settings.json"),
    JSON.stringify({
      sandbox: "none",
      permission_mode: "auto",
      permission: {},
      max_agent_steps: config.batches + 12,
      max_tool_result_bytes: 2 * 1024 * 1024,
    }),
    { mode: 0o600 },
  );

  const totalTools = config.batches * config.toolsPerBatch;
  for (let index = 0; index < totalTools; index += 1) {
    const marker = toolMarker(index);
    const lines = Array.from(
      { length: config.fileLines },
      (_, row) =>
        `${marker}_ROW_${pad(row)} ${"tool-output-".repeat(8)} ` +
        `${row % 3 === 0 ? "界" : row % 3 === 1 ? "e\u0301" : "👩‍💻"}`,
    );
    writeFileSync(join(paths.workspace, fixturePath(index)), `${lines.join("\n")}\n`);
  }

  const liveScript = join(paths.workspace, "ctrl-o-live.sh");
  writeFileSync(
    liveScript,
    `#!/bin/sh
i=1
while [ "$i" -le ${config.liveLines} ]; do
  printf 'CTRL_O_BRUTAL_LIVE_%04d sustained-output-%s\\n' "$i" '${"x".repeat(96)}'
  i=$((i + 1))
  sleep ${config.liveDelaySeconds ?? 0.01}
done
`,
  );
  chmodSync(liveScript, 0o755);

  const responses: Response[] = [];
  for (let batch = 0; batch < config.batches; batch += 1) {
    responses.push(batchResponse(batch, config));
  }
  responses.push(fakeProviderFinalText(`${HISTORY_DONE}\n${TAIL_SENTINEL}`));
  responses.push(fakeShellRun("ctrl-o-brutal-live", "./ctrl-o-live.sh", {
    timeout_ms: 600_000,
  }));
  responses.push(fakeProviderFinalText(LIVE_DONE));

  const gateway = startDynamicFakeProvider((body) => {
    const request = parseChatRequest(body);
    // Prefix summaries disable calls; oversized summaries still omit tools.
    if (request.tool_choice === "none" || (request.tools?.length ?? 0) === 0) {
      return fakeProviderFinalText(
        "Continue the prepared mixed-history workload without repeating completed tools, then run the requested live command.",
      );
    }
    return responses.shift() ?? new Response("Unexpected stress-fixture request", { status: 500 });
  });
  return { paths, gateway, totalTools };
}

async function waitForScrollback(
  session: TmuxSession,
  marker: string,
  timeout = TIMEOUT,
): Promise<string> {
  const deadline = Date.now() + timeout;
  let latest = "";
  while (Date.now() < deadline) {
    latest = await session.captureFullScrollback();
    if (latest.includes(marker)) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for ${marker}.\nScrollback:\n${latest}`);
}

async function waitForMode(
  session: TmuxSession,
  mode: "full" | "main",
  draft: string,
): Promise<string> {
  return session.waitForPane((pane) => {
    if (mode === "full") return pane.includes(FULL_FOOTER);
    return composerContains(pane, draft) &&
      !pane.includes(FULL_FOOTER);
  }, TIMEOUT);
}

function telemetryLogCount(tracePath: string): number {
  return readTelemetry(tracePath).logs.length;
}

type LogQuery = Parameters<typeof findLog>[1];

async function waitForTraceAfter(
  tracePath: string,
  startIndex: number,
  queries: readonly LogQuery[],
): Promise<TelemetryLog[]> {
  const deadline = Date.now() + TIMEOUT;
  let appended: TelemetryLog[] = [];
  while (Date.now() < deadline) {
    appended = readTelemetry(tracePath).logs.slice(startIndex);
    if (queries.every((query) => findLog(appended, query))) return appended;
    await sleep(25);
  }
  throw new Error(`Timed out waiting for telemetry ${JSON.stringify(queries)}.\n${JSON.stringify(appended)}`);
}

async function waitForCommittedFrameAfter(
  tracePath: string,
  startIndex: number,
  queries: readonly LogQuery[],
): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  let appended: TelemetryLog[] = [];
  while (Date.now() < deadline) {
    appended = readTelemetry(tracePath).logs.slice(startIndex);
    let offset = 0;
    const committed = [...queries, { scope: "frame_schedule", bodyIncludes: "attempt_end outcome=committed" }].every((query) => {
      const index = appended.findIndex((log, index) => index >= offset && matchesLog(log, query));
      if (index < 0) return false;
      offset = index + 1;
      return true;
    });
    if (committed) return;
    await sleep(25);
  }
  throw new Error(`Timed out waiting for committed ${JSON.stringify(queries)}.\n${JSON.stringify(appended)}`);
}

async function terminalOutputBytes(tapePath: string): Promise<number> {
  const deadline = Date.now() + TIMEOUT;
  while (true) {
    try {
      return stdoutFrames(tapePath).reduce((bytes, frame) => bytes + frame.payload.length, 0);
    } catch (error) {
      if (!(error instanceof Error) ||
        !error.message.startsWith("truncated tape frame") || Date.now() >= deadline) throw error;
      await sleep(25);
    }
  }
}

async function measurePrimaryResize(
  session: TmuxSession,
  tracePath: string,
  tapePath: string,
  cols: number,
  rows: number,
): Promise<number> {
  const before = await terminalOutputBytes(tapePath);
  const start = telemetryLogCount(tracePath);
  await session.resizeWindow(cols, rows, 0);
  await waitForCommittedFrameAfter(tracePath, start, [{ scope: "resize", bodyIncludes: "settled_reset_committed" }]);
  return await terminalOutputBytes(tapePath) - before;
}

async function waitForAnyTraceAfter(
  tracePath: string,
  startIndex: number,
  queries: readonly LogQuery[],
  timeoutMs = TIMEOUT,
): Promise<LogQuery> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const appended = readTelemetry(tracePath).logs.slice(startIndex);
    const matched = queries.find((query) => findLog(appended, query));
    if (matched) return matched;
    await sleep(25);
  }
  throw new Error(`Timed out waiting for telemetry ${JSON.stringify(queries)}.`);
}

function projectionWindows(logs: readonly TelemetryLog[]): ProjectionWindowTrace[] {
  return logs.filter((log) => log.scope === "full_transcript_cache").flatMap((log) => {
    const match = /^window cols=(\d+) offset=(\d+) local_offset=\d+ visible=\d+ source=indexed\b/.exec(log.body);
    return match ? [{ cols: Number(match[1]), offset: Number(match[2]) }] : [];
  });
}

function latestProjectionWindow(tracePath: string): ProjectionWindowTrace {
  const windows = projectionWindows(readTelemetry(tracePath).logs);
  const latest = windows.at(-1);
  if (latest === undefined) {
    throw new Error(`No rendered Ctrl-O viewport in ${tracePath}`);
  }
  return latest;
}

async function waitForScrollableProjection(
  tracePath: string,
): Promise<ProjectionWindowTrace> {
  const deadline = Date.now() + TIMEOUT;
  let latest = latestProjectionWindow(tracePath);
  while (Date.now() < deadline) {
    latest = latestProjectionWindow(tracePath);
    if (latest.offset > 0) return latest;
    await sleep(10);
  }
  throw new Error(
    `Timed out waiting for a scrollable Ctrl-O page. Last offset: ${latest.offset}.`,
  );
}

async function waitForScrolledViewport(
  tracePath: string,
  startIndex: number,
  previousOffset: number,
): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  let appended: TelemetryLog[] = [];
  while (Date.now() < deadline) {
    appended = readTelemetry(tracePath).logs.slice(startIndex);
    const scrollIndex = appended.findIndex((log) => matchesLog(log, { scope: "full_transcript_cache", bodyIncludes: "scroll " }));
    if (scrollIndex >= 0) {
      const afterScroll = appended.slice(scrollIndex);
      if (projectionWindows(afterScroll).some((window) => window.offset !== previousOffset)) return;
      const after = afterScroll[0]!.body.match(/ after=(\d+)/)?.[1];
      if (after !== undefined && Number(after) !== previousOffset &&
        findLog(afterScroll, { scope: "frame_plan", bodyIncludes: ["build ", "body=transcript transcript_body=paint"] })) return;
    }
    await sleep(10);
  }
  throw new Error(`Timed out waiting for a rendered Ctrl-O scroll from offset ${previousOffset}.\n${JSON.stringify(appended)}`);
}

async function waitForRenderedViewportAfter(
  tracePath: string,
  startIndex: number,
): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  let appended: TelemetryLog[] = [];
  while (Date.now() < deadline) {
    appended = readTelemetry(tracePath).logs.slice(startIndex);
    if (projectionWindows(appended).length > 0 || appended.some((log) =>
      log.scope === "frame_schedule" && /attempt_end outcome=committed reasons=.*modal/.test(log.body)) ||
      findLog(appended, { scope: "frame_plan", bodyIncludes: ["build ", "body=transcript transcript_body=paint"] })) return;
    await sleep(10);
  }
  throw new Error(`Timed out waiting for a rendered Ctrl-O frame.\n${JSON.stringify(appended)}`);
}

async function waitForResizedViewport(
  tracePath: string,
  startIndex: number,
  cols: number,
): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  let appended: TelemetryLog[] = [];
  while (Date.now() < deadline) {
    appended = readTelemetry(tracePath).logs.slice(startIndex);
    if (projectionWindows(appended).some((window) => window.cols === cols)) return;
    await sleep(10);
  }
  throw new Error(`Timed out waiting for a rendered ${cols}-column Ctrl-O viewport.\n${JSON.stringify(appended)}`);
}

async function timeTransition(
  metrics: StressMetrics,
  kind: TransitionKind,
  action: () => Promise<void>,
  visible: () => Promise<unknown>,
  tapePath?: string,
): Promise<void> {
  const bytesBefore = tapePath === undefined ? undefined : await terminalOutputBytes(tapePath);
  const started = performance.now();
  await action();
  await visible();
  metrics.transitions[kind].push(performance.now() - started);
  if (bytesBefore !== undefined) {
    metrics.terminalBytes[kind].push(await terminalOutputBytes(tapePath!) - bytesBefore);
  }
}

function reirinProcessId(session: TmuxSession): number {
  const tty = execFileSync(
    "tmux",
    ["display-message", "-t", session.name, "-p", "#{pane_tty}"],
    { encoding: "utf8" },
  ).trim().replace(/^\/dev\//, "");
  const rows = execFileSync("ps", ["-t", tty, "-o", "pid=,comm="], {
    encoding: "utf8",
  }).trim().split("\n");
  const pid = findReirinProcessId(rows);
  if (pid !== undefined) return pid;
  throw new Error(`Unable to find reirin on ${tty}. Processes:\n${rows.join("\n")}`);
}

function findReirinProcessId(rows: readonly string[]): number | undefined {
  for (const row of rows) {
    const match = row.trim().match(/^(\d+)\s+(.+)$/);
    if (!match) continue;
    const command = match[2]!;
    if (command === "reirin" || command === REIRIN_BIN || command.endsWith("/reirin")) {
      return Number(match[1]);
    }
  }
  return undefined;
}

function residentKib(pid: number): number {
  const value = execFileSync("ps", ["-o", "rss=", "-p", String(pid)], {
    encoding: "utf8",
  }).trim();
  const parsed = Number.parseInt(value, 10);
  if (!Number.isFinite(parsed)) throw new Error(`Invalid RSS for pid ${pid}: ${value}`);
  return parsed;
}

async function sendRepeatedKey(
  session: TmuxSession,
  key: string,
  count: number,
  chunkSize = 128,
  interChunkDelayMs = 0,
): Promise<void> {
  for (let sent = 0; sent < count; sent += chunkSize) {
    await session.sendKeys(
      Array.from({ length: Math.min(chunkSize, count - sent) }, () => key).join(" "),
    );
    if (interChunkDelayMs > 0) await sleep(interChunkDelayMs);
  }
}

async function thrashViewer(
  session: TmuxSession,
  draft: string,
  cycles: number,
  metrics: StressMetrics,
  pid: number,
  rssKib: number[],
  tracePath: string,
  tapePath?: string,
): Promise<void> {
  for (let cycle = 0; cycle < cycles; cycle += 1) {
    await timeTransition(
      metrics,
      "full",
      () => session.sendHexBytes(CTRL_O),
      () => waitForMode(session, "full", draft),
      tapePath,
    );

    const scrollWindow = await waitForScrollableProjection(tracePath);
    const scrollTraceStart = telemetryLogCount(tracePath);
    await timeTransition(
      metrics,
      "scroll",
      () => session.sendHexBytes(cycle % 2 === 0 ? PAGE_UP : WHEEL_UP),
      async () => {
        await waitForMode(session, "full", draft);
        await waitForRenderedViewportAfter(tracePath, scrollTraceStart);
      },
      tapePath,
    );
    await timeTransition(
      metrics,
      "ready",
      async () => {},
      async () => {
        await waitForScrolledViewport(
          tracePath,
          scrollTraceStart,
          scrollWindow.offset,
        );
      },
      tapePath,
    );

    if (cycle % 4 === 0) {
      const fullDownWindow = latestProjectionWindow(tracePath);
      const fullDownTraceStart = telemetryLogCount(tracePath);
      await timeTransition(
        metrics,
        "scroll",
        () => session.sendHexBytes(PAGE_DOWN),
        async () => {
          await waitForMode(session, "full", draft);
          await waitForRenderedViewportAfter(tracePath, fullDownTraceStart);
        },
        tapePath,
      );
      await timeTransition(
        metrics,
        "ready",
        async () => {},
        async () => {
          await waitForScrolledViewport(
            tracePath,
            fullDownTraceStart,
            fullDownWindow.offset,
          );
        },
        tapePath,
      );
    }

    const [cols, rows] = RESIZE_SIZES[cycle % RESIZE_SIZES.length]!;
    const resizeTraceStart = telemetryLogCount(tracePath);
    await timeTransition(
      metrics,
      "resize",
      () => session.resizeWindow(cols, rows),
      async () => {
        await waitForMode(session, "full", draft);
        await waitForRenderedViewportAfter(tracePath, resizeTraceStart);
      },
      tapePath,
    );
    await timeTransition(
      metrics,
      "ready",
      async () => {},
      async () => {
        await waitForResizedViewport(tracePath, resizeTraceStart, cols);
      },
      tapePath,
    );

    const closeTraceStart = telemetryLogCount(tracePath);
    const closeKey = cycle % 3 === 0 ? "C-o" : cycle % 3 === 1 ? "Escape" : "C-c";
    await timeTransition(
      metrics,
      "close",
      () => closeKey === "C-o" ? session.sendHexBytes(CTRL_O) : session.sendKeys(closeKey),
      async () => {
        await waitForCommittedFrameAfter(tracePath, closeTraceStart, [
          { scope: "full_transcript", bodyIncludes: "close_full_transcript restore=resized" },
          { scope: "scroll", bodyIncludes: "transcript_transition_commit state=stable" },
        ]);
        await waitForMode(session, "main", draft);
      },
      tapePath,
    );
    expect(session.paneStatus().dead).toBe(false);
    rssKib.push(residentKib(pid));
  }
}

async function verifyTailSurvivesFull(
  session: TmuxSession,
  lastTool: string,
): Promise<void> {
  await session.sendHexBytes(CTRL_O);
  const full = await waitForMode(session, "full", "");
  expect(full).toContain(TAIL_SENTINEL);
  let pane = full;
  for (let page = 0; page < 8 && !pane.includes(lastTool); page += 1) {
    const previous = pane;
    await session.sendHexBytes(PAGE_UP);
    pane = await session.waitForPane((next) => next.includes(FULL_FOOTER) && next !== previous, TIMEOUT);
  }
  expect(pane).toContain(lastTool);
  expect(session.paneStatus().dead).toBe(false);

  await session.sendHexBytes(CTRL_O);
  await session.waitForComposer(TIMEOUT);
}

async function verifyOldestTranscriptEntrySurvives(
  session: TmuxSession,
  draft: string,
  config: StressConfig,
): Promise<void> {
  await session.sendHexBytes(CTRL_O);
  const newest = await waitForMode(session, "full", draft);
  expect(newest).toContain(LIVE_DONE);
  const sourceLines = config.batches *
    (config.chatLinesPerBatch + config.toolsPerBatch * config.fileLines) + config.liveLines;
  const pageCount = config.oldestPageCount ?? Math.max(1_024, sourceLines);
  const pageChunk = 64;
  for (let sent = 0; sent < pageCount; sent += pageChunk) {
    await sendRepeatedKey(
      session,
      "PPage",
      Math.min(pageChunk, pageCount - sent),
      pageChunk,
      300,
    );
    const pane = await waitForMode(session, "full", draft);
    if (pane.includes(firstChatMarker(config))) break;
  }
  const oldestMarker = firstChatMarker(config);
  // The full transcript opens with a session/network record block, so the
  // oldest conversation entry can sit just below the clamped top viewport;
  // page back down until it is visible.
  let oldestPane = await session.capturePane();
  for (let page = 0; page < 128 && !oldestPane.includes(oldestMarker); page += 1) {
    await session.sendKeys("NPage");
    await Bun.sleep(50);
    oldestPane = await session.capturePane();
  }
  const oldest = await session.waitForText(oldestMarker, TIMEOUT * 4);
  expect(oldest).toContain(oldestMarker);

  // The first tool follows the first chat batch, below its wrapped prose.
  const firstTool = fixturePath(0);
  let toolPane = oldest;
  for (let page = 0; page < 128 && !toolPane.includes(firstTool); page += 1) {
    const previous = toolPane;
    await session.sendHexBytes(PAGE_DOWN);
    toolPane = await session.waitForPane((next) => next.includes(FULL_FOOTER) && next !== previous, TIMEOUT);
  }
  expect(toolPane).toContain(firstTool);

  await session.sendHexBytes(CTRL_O);
  await waitForMode(session, "main", draft);
}

function olderRetainedChatMarker(
  pane: string,
  config: StressConfig,
): string | undefined {
  const lastChatLine = config.batches * config.chatLinesPerBatch - 1;
  if (config.chatProfile === "realistic-compact") {
    return [...pane.matchAll(/L(\d{5})/g)]
      .find((match) => Number(match[1]) < lastChatLine)?.[0];
  }

  return [...pane.matchAll(/CTRL_O_BRUTAL_CHAT_B(\d{2})_L(\d{4})/g)]
    .find((match) =>
      Number(match[1]) * config.chatLinesPerBatch + Number(match[2]) < lastChatLine
    )?.[0];
}

async function verifyResumedTranscriptNavigation(
  session: TmuxSession,
  draft: string,
  config: StressConfig,
  totalTools: number,
): Promise<void> {
  await session.sendHexBytes(CTRL_O);
  const newest = await waitForMode(session, "full", draft);
  expect(newest).toContain(LIVE_DONE);

  // The footer can stay visible while the scrolled page is still being built.
  let older = newest;
  for (let sent = 0; sent < 512; sent += 64) {
    const previous = older;
    await sendRepeatedKey(session, "PPage", 64, 64, 300);
    older = await session.waitForPane(
      (pane) => pane.includes(FULL_FOOTER) && pane !== previous,
      TIMEOUT,
    );
    if (
      olderRetainedChatMarker(older, config) !== undefined ||
      [...older.matchAll(/CTRL_O_BRUTAL_TOOL_(\d{4})/g)]
        .some((match) => Number(match[1]) < totalTools - 1)
    ) break;
  }
  expect(older).toContain(FULL_FOOTER);
  const retainedChat = olderRetainedChatMarker(older, config);
  const retainedTool = [...older.matchAll(/CTRL_O_BRUTAL_TOOL_(\d{4})/g)]
    .map((match) => Number(match[1]))
    .find((index) => index < totalTools - 1);
  expect(retainedChat ?? retainedTool).toBeDefined();
  const retainedMarker = retainedChat ?? toolMarker(retainedTool!);

  expect(older).toContain(retainedMarker);

  await session.sendHexBytes(CTRL_O);
  await waitForMode(session, "main", draft);
}

function alternateScreenStats(tape: Buffer) {
  let depth = 0;
  let maximumDepth = 0;
  let enters = 0;
  let leaves = 0;
  for (const match of tape.toString("latin1").matchAll(/\x1b\[\?1049([hl])/g)) {
    if (match[1] === "h") {
      enters += 1;
      depth += 1;
      maximumDepth = Math.max(maximumDepth, depth);
    } else {
      leaves += 1;
      depth -= 1;
    }
    expect(depth).toBeGreaterThanOrEqual(0);
  }
  return { depth, maximumDepth, enters, leaves };
}

async function runStress(config: StressConfig): Promise<StressRoot> {
  const { paths, gateway, totalTools } = prepareFixture(config);
  const metrics: StressMetrics = {
    transitions: { full: [], scroll: [], close: [], resize: [], ready: [] },
    terminalBytes: { full: [], scroll: [], close: [], resize: [], ready: [] },
  };
  const settledMetrics: StressMetrics = {
    transitions: { full: [], scroll: [], close: [], resize: [], ready: [] },
    terminalBytes: { full: [], scroll: [], close: [], resize: [], ready: [] },
  };
  const primaryRssKib: number[] = [];
  const resumedRssKib: number[] = [];
  let session: TmuxSession | null = null;
  let profiler: ReturnType<typeof Bun.spawn> | null = null;
  let passed = false;
  try {
    session = await TmuxSession.create({
      cmd: reirinCommand(debugArgs({
        record: paths.tapePath,
        recordInput: true,
        logLevel: "debug",
        telemetryLog: paths.tracePath,
        logScopes: STRESS_LOG_SCOPES,
      })),
      cwd: realpathSync(paths.workspace),
      env: gatewayEnv(paths.home, gateway),
      stderrPath: paths.stderrPath,
      width: 104,
      height: 30,
      minimumHistoryLines: config.minimumHistoryLines ?? 50_000,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Build the prepared mixed history under sustained load.");
    const history = await waitForScrollback(
      session,
      HISTORY_DONE,
      config.historyTimeoutMs ?? TIMEOUT * 4,
    );
    expect(countOccurrences(history, HISTORY_DONE)).toBe(1);
    expect(history).toContain(firstChatMarker(config));
    expect(history).toContain(lastChatMarker(config));
    const summaries = history.split("\n").filter((row) => /^▸ (?:Read|Searched) \d/.test(row));
    expect(summaries).toHaveLength(config.batches);
    expect(history).not.toContain(fixturePath(0));
    const lastToolIndex = totalTools - 1;
    const lastTool = lastToolIndex % 5 === 3 ? fixturePath(lastToolIndex) : toolMarker(lastToolIndex);
    expect(history).not.toContain(lastTool);

    await verifyTailSurvivesFull(session, lastTool);
    expect(readFileSync(paths.stderrPath, "utf8")).toBe("");

    await session.sendText("Run the prepared live command while I inspect the transcript.");
    await session.waitForText("Running ./ctrl-o-live.sh", TIMEOUT);
    await session.sendLiteralText(DRAFT);
    await waitForMode(session, "main", DRAFT);
    const pid = reirinProcessId(session);
    const rssBeforeThrash = residentKib(pid);
    primaryRssKib.push(rssBeforeThrash);

    const immediateTraceStart = telemetryLogCount(paths.tracePath);
    const escapeStarted = performance.now();
    session.sendKeysImmediate(["C-o"]);
    await waitForAnyTraceAfter(
      paths.tracePath,
      immediateTraceStart,
      [
        { scope: "full_transcript", bodyIncludes: "open_request state=pending" },
        { scope: "full_transcript", bodyIncludes: "depth_transition from=inline to=full route=root trigger=ctrl_o" },
      ],
    );
    session.sendKeysImmediate(["Escape"]);
    await waitForAnyTraceAfter(paths.tracePath, immediateTraceStart, [
      { scope: "full_transcript", bodyIncludes: "open_request state=cancelled" },
      { scope: "full_transcript", bodyIncludes: "depth_transition from=full to=inline route=root trigger=escape" },
    ]);
    await waitForMode(session, "main", DRAFT);
    expect(performance.now() - escapeStarted).toBeLessThan(INPUT_SANITY_BUDGET_MS);

    const repeatedOpenTraceStart = telemetryLogCount(paths.tracePath);
    const repeatedOpenStarted = performance.now();
    session.sendKeysImmediate(["C-o"]);
    await waitForTraceAfter(paths.tracePath, repeatedOpenTraceStart, [
      { scope: "full_transcript", bodyIncludes: "depth_transition from=inline to=full route=root trigger=ctrl_o" },
    ]);
    await waitForMode(session, "full", DRAFT);
    expect(performance.now() - repeatedOpenStarted).toBeLessThan(
      INPUT_SANITY_BUDGET_MS,
    );
    await session.sendKeys("Escape");
    await waitForMode(session, "main", DRAFT);

    await session.sendKeys("C-o");
    await waitForMode(session, "full", DRAFT);
    const burstScrollWindow = await waitForScrollableProjection(paths.tracePath);
    const burstScrollTraceStart = telemetryLogCount(paths.tracePath);
    const burstScrollStarted = performance.now();
    session.sendRepeatedKeyThenImmediate(
      "PPage",
      BURST_NAVIGATION_EVENTS,
      "PPage",
    );
    await waitForMode(session, "full", DRAFT);
    await waitForScrolledViewport(
      paths.tracePath,
      burstScrollTraceStart,
      burstScrollWindow.offset,
    );
    expect(performance.now() - burstScrollStarted).toBeLessThan(
      INPUT_SANITY_BUDGET_MS,
    );

    const burstEscapeTraceStart = telemetryLogCount(paths.tracePath);
    const burstEscapeStarted = performance.now();
    session.sendRepeatedKeyThenImmediate(
      "PPage",
      BURST_NAVIGATION_EVENTS,
      "Escape",
    );
    await waitForTraceAfter(paths.tracePath, burstEscapeTraceStart, [
      { scope: "full_transcript", bodyIncludes: "depth_transition from=full to=inline route=root trigger=escape" },
    ]);
    await waitForMode(session, "main", DRAFT);
    expect(performance.now() - burstEscapeStarted).toBeLessThan(
      INPUT_SANITY_BUDGET_MS,
    );

    if (config.profileSeconds !== undefined) {
      profiler = Bun.spawn([
        "/usr/bin/sample",
        String(pid),
        String(config.profileSeconds),
        "1",
        "-mayDie",
        "-file",
        paths.profilePath,
      ], { stdout: "pipe", stderr: "pipe" });
    }

    await thrashViewer(
      session,
      DRAFT,
      config.cycles,
      metrics,
      pid,
      primaryRssKib,
      paths.tracePath,
      paths.tapePath,
    );
    const primaryResizeBytes: number[] = [];
    const writeMetrics = () => {
      const summary = {
        config,
        transitions: {
          full: summarize(metrics.transitions.full),
          scroll: summarize(metrics.transitions.scroll),
          close: summarize(metrics.transitions.close),
          resize: summarize(metrics.transitions.resize),
          ready: summarize(metrics.transitions.ready),
        },
        settledTransitions: {
          full: summarize(settledMetrics.transitions.full),
          scroll: summarize(settledMetrics.transitions.scroll),
          close: summarize(settledMetrics.transitions.close),
          resize: summarize(settledMetrics.transitions.resize),
          ready: summarize(settledMetrics.transitions.ready),
        },
        terminalBytes: {
          full: summarizeBytes(metrics.terminalBytes.full),
          scroll: summarizeBytes(metrics.terminalBytes.scroll),
          close: summarizeBytes(metrics.terminalBytes.close),
          resize: summarizeBytes(metrics.terminalBytes.resize),
          ready: summarizeBytes(metrics.terminalBytes.ready),
        },
        settledTerminalBytes: {
          full: summarizeBytes(settledMetrics.terminalBytes.full),
          scroll: summarizeBytes(settledMetrics.terminalBytes.scroll),
          close: summarizeBytes(settledMetrics.terminalBytes.close),
          resize: summarizeBytes(settledMetrics.terminalBytes.resize),
          ready: summarizeBytes(settledMetrics.terminalBytes.ready),
        },
        memory: summarizeMemory(primaryRssKib),
        resumedMemory: resumedRssKib.length > 0
          ? summarizeMemory(resumedRssKib)
          : null,
        primaryResizeBytes,
        raw: metrics,
        rawSettled: settledMetrics,
        rawMemory: { primaryRssKib, resumedRssKib },
      };
      writeFileSync(paths.metricsPath, `${JSON.stringify(summary, null, 2)}\n`);
      return summary;
    };
    writeMetrics();
    const finalScrollback = await waitForScrollback(session, LIVE_DONE, TIMEOUT * 2);
    expect(finalScrollback).toContain(LIVE_DONE);
    // Terminal reset may duplicate a visible line in tmux; durable state must not.
    expect(committedAssistantOccurrences(paths.home, LIVE_DONE)).toBe(1);
    if ((config.settledCycles ?? 0) > 0) {
      await thrashViewer(
        session,
        DRAFT,
        config.settledCycles!,
        settledMetrics,
        pid,
        primaryRssKib,
        paths.tracePath,
        paths.tapePath,
      );
    }
    // Settled history bounds the streaming prefix measured above at every geometry.
    await measurePrimaryResize(session, paths.tracePath, paths.tapePath, 120, 36);
    for (const [cols, rows] of RESIZE_SIZES) {
      primaryResizeBytes.push(await measurePrimaryResize(
        session, paths.tracePath, paths.tapePath, cols, rows,
      ));
    }
    await verifyOldestTranscriptEntrySurvives(session, DRAFT, config);

    if (profiler) {
      const profileExit = await profiler.exited;
      expect(profileExit).toBe(0);
      expect(existsSync(paths.profilePath)).toBe(true);
      const profile = readFileSync(paths.profilePath, "utf8");
      expect(profile).toContain("Call graph:");
    }

    const altStats = alternateScreenStats(readFileSync(paths.tapePath));
    expect(altStats.maximumDepth).toBe(1);
    expect(altStats.enters).toBeGreaterThanOrEqual(config.cycles);
    expect(altStats.leaves).toBe(altStats.enters);
    expect(altStats.depth).toBe(0);
    expect(readFileSync(paths.stderrPath, "utf8")).toBe("");

    const summary = writeMetrics();
    expect(summary.transitions.full.p95Ms).toBeLessThan(5_000);
    expect(summary.transitions.scroll.p95Ms).toBeLessThan(5_000);
    expect(summary.transitions.close.p95Ms).toBeLessThan(5_000);
    expect(summary.transitions.resize.p95Ms).toBeLessThan(5_000);
    expect(summary.transitions.ready.maxMs).toBeLessThan(30_000);
    const budgetTransitions = (config.settledCycles ?? 0) > 0
      ? summary.settledTransitions
      : summary.transitions;
    // The budget includes terminal backpressure and host jitter.
    expect(budgetTransitions.full.p95Ms).toBeLessThan(3_500);
    expect(budgetTransitions.scroll.p95Ms).toBeLessThan(3_500);
    expect(budgetTransitions.close.p95Ms).toBeLessThan(2_500);
    expect(budgetTransitions.resize.p95Ms).toBeLessThan(3_000);
    if ((config.settledCycles ?? 0) > 0) {
      // Opening after a resize may emit one repair frame and the Full viewport.
      expect(summary.settledTerminalBytes.full.maxBytes).toBeLessThan(64 * 1024);
    }
    // Full-open cost must remain independent of total chat size.
    expect(summary.terminalBytes.full.maxBytes).toBeLessThan(128 * 1024);
    expect(summary.terminalBytes.close.maxBytes).toBeLessThan(
      Math.max(...primaryResizeBytes) + VIEWPORT_ALLOWANCE_BYTES,
    );
    expect(summary.memory.growthRssKib).toBeLessThan(256 * 1024);

    await session.sendKeys("C-u");
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    await session.kill();
    session = null;

    if (config.resumeCycles > 0) {
      // A resumed session binds its provider's base_url, so resume against the
      // same fake provider (a new one fails with ConfiguredProviderChanged).
      const requestsBeforeResume = gateway.requests.length;
      session = await TmuxSession.create({
        cmd: reirinCommand(["--resume", "last", ...debugArgs({
          logLevel: "debug",
          telemetryLog: paths.resumedTracePath,
          logScopes: STRESS_LOG_SCOPES,
        })]),
        cwd: realpathSync(paths.workspace),
        env: gatewayEnv(paths.home, gateway),
        stderrPath: paths.resumedStderrPath,
        width: 96,
        height: 28,
        minimumHistoryLines: config.minimumHistoryLines ?? 50_000,
        startupWaitMs: 0,
      });
      await waitForTraceAfter(paths.resumedTracePath, 0, [
        { scope: "scroll", bodyIncludes: "transcript_transition_commit state=recovering" },
      ]);
      const resumeTraceStart = telemetryLogCount(paths.resumedTracePath);
      const resumeInputStarted = performance.now();
      session.sendKeysImmediate(["C-o"]);
      const resumeInputTrace = await waitForTraceAfter(
        paths.resumedTracePath,
        resumeTraceStart,
        [
          { scope: "full_transcript", bodyIncludes: "depth_transition from=inline to=full route=root trigger=ctrl_o" },
        ],
      );
      expect(findLog(resumeInputTrace, { scope: "scroll", bodyIncludes: "transcript_transition_commit state=stable" })).toBeUndefined();
      await waitForMode(session, "full", RESUME_DRAFT);
      expect(performance.now() - resumeInputStarted).toBeLessThan(
        INPUT_SANITY_BUDGET_MS,
      );
      await session.sendKeys("Escape");
      await session.waitForComposer(TIMEOUT);
      const resumedScrollback = await waitForScrollback(
        session,
        LIVE_DONE,
        TIMEOUT * 2,
      );
      expect(resumedScrollback).toContain(HISTORY_DONE);
      await session.sendLiteralText(RESUME_DRAFT);
      await waitForMode(session, "main", RESUME_DRAFT);
      const resumedPid = reirinProcessId(session);
      resumedRssKib.push(residentKib(resumedPid));
      await thrashViewer(
        session,
        RESUME_DRAFT,
        config.resumeCycles,
        metrics,
        resumedPid,
        resumedRssKib,
        paths.resumedTracePath,
      );
      await verifyResumedTranscriptNavigation(session, RESUME_DRAFT, config, totalTools);
      expect(gateway.requests).toHaveLength(requestsBeforeResume);
      expect(readFileSync(paths.resumedStderrPath, "utf8")).toBe("");
      expect(summarizeMemory(resumedRssKib).growthRssKib).toBeLessThan(256 * 1024);
      await session.sendKeys("C-u");
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    }

    writeMetrics();
    passed = true;
    return paths;
  } finally {
    if (profiler) {
      try {
        profiler.kill();
      } catch {}
    }
    if (session) await session.kill();
    gateway.stop();
    if (config.profileSeconds !== undefined || config.retainArtifacts || !passed) {
      console.error(`retained Ctrl-O stress artifacts at ${paths.root}`);
    } else {
      rmSync(paths.root, { recursive: true, force: true });
    }
  }
}

test.skipIf(!tmuxAvailable())(
  "Ctrl-O keeps saved tool output intact across window replacement",
  async () => {
    const paths = makeRoot("saved-result-lifetime");
    mkdirSync(paths.workspace);
    const lines = Array.from({ length: 300 }, (_, i) =>
      `SAVED_ROW_${String(i + 1).padStart(4, "0")} original tool output`,
    );
    writeFileSync(join(paths.workspace, "saved.txt"), lines.join("\n") + "\n");
    const savedGateway = startFakeProvider([
      fakeProviderToolCall("saved-read", "read_file", { path: "saved.txt", line_count: 300 }),
      fakeProviderFinalText("Saved read complete."),
    ]);
    let active: TmuxSession | null = null;
    try {
      active = await TmuxSession.create({
        cmd: reirinCommand(debugArgs({ record: paths.tapePath })),
        cwd: paths.workspace,
        env: gatewayEnv(paths.home, savedGateway),
        stderrPath: paths.stderrPath,
        width: 100,
        height: 32,
      });
      await active.waitForComposer(TIMEOUT);
      await active.sendText("Read saved.txt completely.");
      await active.waitForText("Saved read complete.", TIMEOUT);
      await active.sendLiteralText(DRAFT);
      await waitForMode(active, "main", DRAFT);
      for (const width of [100, 80]) {
        await active.resizeWindow(width, 32);
        await active.sendHexBytes(CTRL_O);
        await active.waitForText(FULL_FOOTER, TIMEOUT);
        // A transcript is a read-only surface, even with a hidden draft.
        await active.sendText("hello");
        await active.sendKeys("BSpace");
        await active.sendHexBytes(Array.from(
          Buffer.from("\x1b[200~xyn\r\x0f\x1b[201~"),
          (byte) => byte.toString(16).padStart(2, "0"),
        ));
        await active.waitForText(FULL_FOOTER, TIMEOUT);
        expect(savedGateway.requests).toHaveLength(2);
        let previous = await active.waitForText("SAVED_ROW_0300", TIMEOUT);
        // Each accepted page must show earlier original rows, including cache misses.
        for (let page = 0; page < 6; page++) {
          const first = Number(previous.match(/SAVED_ROW_(\d+)/)?.[1]);
          expect(first).toBeGreaterThan(1);
          await active.sendHexBytes(PAGE_UP);
          previous = await active.waitForPane((pane) => {
            const current = Number(pane.match(/SAVED_ROW_(\d+)/)?.[1]);
            return current > 0 && current < first;
          }, TIMEOUT);
          expect(previous).not.toContain("Full saved result unavailable.");
          for (const marker of previous.matchAll(/SAVED_ROW_(\d+)/g)) {
            expect(previous).toContain(lines[Number(marker[1]) - 1]!);
          }
        }
        await active.sendHexBytes(CTRL_O);
        await waitForMode(active, "main", DRAFT);
        expect(savedGateway.requests).toHaveLength(2);
      }
      const scrollback = await active.captureFullScrollback();
      expect(scrollback).toContain("Saved read complete.");
      expect(scrollback).not.toContain("Full saved result unavailable.");
      expect(savedGateway.requests).toHaveLength(2);
      expect(active.isAlive()).toBe(true);
      expect(readFileSync(paths.stderrPath, "utf8")).toBe("");
    } finally {
      await active?.kill();
      savedGateway.stop();
      rmSync(paths.root, { recursive: true, force: true });
    }
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "Ctrl-O fills a viewport taller than the prepared overscan cache",
  async () => {
    const paths = makeRoot("tall-viewport");
    mkdirSync(paths.workspace);
    writeFileSync(paths.stderrPath, "");
    const tallTail = "TALL_TRANSCRIPT_TAIL";
    const response = Array.from(
      { length: 500 },
      (_, index) => index === 499
        ? tallTail
        : `TALL_TRANSCRIPT_ROW_${String(index).padStart(3, "0")}`,
    ).join("\n");
    const tallGateway = startFakeProvider([fakeProviderFinalText(response)]);
    let active: TmuxSession | null = null;
    try {
      active = await TmuxSession.create({
        cwd: realpathSync(paths.workspace),
        env: gatewayEnv(paths.home, tallGateway),
        stderrPath: paths.stderrPath,
        width: 80,
        height: 220,
        minimumHistoryLines: 2_000,
      });
      await active.waitForComposer(TIMEOUT);
      await active.sendText("Build a tall transcript.");
      await active.waitForText(tallTail, TIMEOUT);
      await active.sendHexBytes(CTRL_O);
      const full = await active.waitForText(FULL_FOOTER, TIMEOUT);
      const rows = full.split("\n");
      const tail_row = rows.findIndex((row) => row.includes(tallTail));
      const footer_row = rows.findIndex((row) => row.includes(FULL_FOOTER));
      expect(tail_row).toBeGreaterThanOrEqual(0);
      expect(footer_row).toBeGreaterThan(tail_row);
      // The viewport is full: answer rows start right under the header, and
      // the document end (the turn's last network record and the usage row)
      // follows the tail with single blank rows, the last one above the hint
      // row. Nothing of the answer itself is left below the viewport.
      expect(rows[1]).toContain("TALL_TRANSCRIPT_ROW_");
      const after = rows.slice(tail_row + 1, footer_row);
      expect(after.some((row) => row.includes("TALL_TRANSCRIPT_ROW_"))).toBe(false);
      expect(after.some((row, index) => row.trim() === "" && after[index + 1]?.trim() === "")).toBe(false);
      expect(after.at(-1)?.trim()).toBe("");

      await active.sendHexBytes(CTRL_O);
      await active.waitForComposer(TIMEOUT);
      expect(readFileSync(paths.stderrPath, "utf8")).toBe("");
    } finally {
      await active?.kill();
      tallGateway.stop();
      rmSync(paths.root, { recursive: true, force: true });
    }
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "Ctrl-O resized close preserves long history within ordinary resize cost",
  async () => {
    const paths = makeRoot("resize-recovery-cost");
    mkdirSync(paths.workspace);
    const paragraphs = Array.from({ length: 4_000 }, (_, index) =>
      `ROW${pad(index + 1)} ALPHA_abcdefghijklmnopqrstuvwxyz0123456789 ` +
      "BRAVO_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    );
    const gateway = startFakeProvider([fakeProviderFinalText(paragraphs.join("\n\n"))]);
    let session: TmuxSession | null = null;
    let passed = false;
    try {
      session = await TmuxSession.create({
        cmd: reirinCommand(debugArgs({
          record: paths.tapePath,
          logLevel: "debug",
          telemetryLog: paths.tracePath,
          logScopes: "full_transcript,full_transcript_cache,scroll,frame_schedule,resize",
        })),
        cwd: paths.workspace,
        env: gatewayEnv(paths.home, gateway),
        stderrPath: paths.stderrPath,
        width: 120,
        height: 36,
        minimumHistoryLines: 50_000,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Return the prepared long response.");
      await session.waitForText("ROW4000", TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      await session.sendLiteralText(DRAFT);
      await waitForMode(session, "main", DRAFT);
      const completeHistory = async () => {
        const text = (await session!.captureFullScrollback()).replace(/\s+/g, "");
        let previous = -1;
        for (const paragraph of paragraphs) {
          const needle = paragraph.replace(/\s+/g, "");
          const index = text.indexOf(needle);
          expect(index).toBeGreaterThan(previous);
          expect(text.indexOf(needle, index + 1)).toBe(-1);
          previous = index;
        }
      };
      await completeHistory();
      const primaryBytes = await measurePrimaryResize(session, paths.tracePath, paths.tapePath, 88, 24);
      await completeHistory();
      await measurePrimaryResize(session, paths.tracePath, paths.tapePath, 120, 36);
      await session.sendHexBytes(CTRL_O);
      await waitForMode(session, "full", DRAFT);
      const resizeStart = telemetryLogCount(paths.tracePath);
      await session.resizeWindow(88, 24, 0);
      await waitForCommittedFrameAfter(paths.tracePath, resizeStart, [{ scope: "resize", bodyIncludes: "settled_reset_committed" }]);
      const closeStart = telemetryLogCount(paths.tracePath);
      const beforeClose = await terminalOutputBytes(paths.tapePath);
      const started = performance.now();
      session.sendKeysImmediate(["Escape"]);
      await waitForCommittedFrameAfter(paths.tracePath, closeStart, [
        { scope: "full_transcript", bodyIncludes: "close_full_transcript restore=resized" },
        { scope: "scroll", bodyIncludes: "transcript_transition_commit state=stable" },
      ]);
      await waitForMode(session, "main", DRAFT);
      expect(performance.now() - started).toBeLessThan(2_500);
      const closeBytes = await terminalOutputBytes(paths.tapePath) - beforeClose;
      expect(closeBytes).toBeLessThan(primaryBytes + VIEWPORT_ALLOWANCE_BYTES);
      await completeHistory();

      await session.sendHexBytes(CTRL_O);
      await waitForMode(session, "full", DRAFT);
      const beforeOrdinaryClose = await terminalOutputBytes(paths.tapePath);
      const ordinaryCloseStart = telemetryLogCount(paths.tracePath);
      await session.sendKeys("Escape");
      await waitForCommittedFrameAfter(paths.tracePath, ordinaryCloseStart, [
        { scope: "full_transcript", bodyIncludes: "close_full_transcript restore=exact" },
        { scope: "scroll", bodyIncludes: "transcript_transition_commit state=stable" },
      ]);
      await waitForMode(session, "main", DRAFT);
      expect(await terminalOutputBytes(paths.tapePath) - beforeOrdinaryClose).toBeLessThan(256 * 1024);
      await completeHistory();
      expect(readFileSync(paths.stderrPath, "utf8")).toBe("");
      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      passed = true;
    } finally {
      await session?.kill();
      gateway.stop();
      if (passed) rmSync(paths.root, { recursive: true, force: true });
      else console.error(`retained recovery cost artifacts at ${paths.root}`);
    }
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "Ctrl-O keeps a streaming reader bookmark beyond the 256-entry shifting tail",
  async () => {
    const paths = makeRoot("shifting-tail-bookmark");
    mkdirSync(paths.home);
    mkdirSync(paths.workspace);
    writeFileSync(paths.tracePath, "");
    const callsPerBatch = 30;
    const initialBatches = 10;
    const totalBatches = 20;
    const totalCalls = callsPerBatch * totalBatches;
    const done = "BOOKMARK_STREAM_FINISHED";
    for (let index = 0; index < totalCalls; index++) {
      writeFileSync(join(paths.workspace, `bookmark-${pad(index)}.txt`), `BOOKMARK_OUTPUT_${pad(index)}\n`);
    }
    const batchReached = Array.from({ length: totalBatches + 1 }, () => Promise.withResolvers<void>());
    const batchPermits = Array.from({ length: totalBatches }, () => Promise.withResolvers<void>());
    const finishGate = Promise.withResolvers<void>();
    let responseIndex = 0;
    const gateway = startDynamicFakeProvider(async (body) => {
      const batch = responseIndex++;
      if (batch > totalBatches) return new Response("Unexpected bookmark request", { status: 422 });
      batchReached[batch]!.resolve();
      if (batch === totalBatches) {
        await finishGate.promise;
        return fakeProviderFinalText(done);
      }
      if (batch >= initialBatches) await batchPermits[batch]!.promise;
      const request = parseChatRequest(body);
      expect(request.messages.filter((message) => message.role === "tool")).toHaveLength(batch * callsPerBatch);
      return fakeProviderSse([
        ...Array.from({ length: callsPerBatch }, (_, offset) => {
          const index = batch * callsPerBatch + offset;
          return {
            type: "tool-call", toolCallId: `bookmark-read-${pad(index)}`,
            toolName: "read_file", input: { path: `bookmark-${pad(index)}.txt` },
          };
        }),
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]);
    }, { models: [{ id: FAKE_PROVIDER_MODEL, context_window: 1_000_000 }] });
    let active: TmuxSession | null = null;
    let passed = false;
    const waitForBatchPaint = async (startIndex: number) => {
      const deadline = Date.now() + TIMEOUT;
      let appended: TelemetryLog[] = [];
      while (Date.now() < deadline) {
        appended = readTelemetry(paths.tracePath).logs.slice(startIndex);
        const dirty = appended.filter((log) => log.scope === "full_transcript_cache")
          .flatMap((log) => {
            const match = /^content_dirty_from entry_id=(\d+) content_revision=(\d+)/.exec(log.body);
            return match ? [{ entry: match[1], revision: Number(match[2]) }] : [];
          });
        if (new Set(dirty.map(({ entry }) => entry)).size >= callsPerBatch) {
          const revision = Math.max(...dirty.map(({ revision }) => revision));
          const built = appended.findIndex((log) => log.scope === "full_transcript_cache" &&
            Number(/^page_built revision=(\d+)/.exec(log.body)?.[1]) >= revision);
          const window = appended.findIndex((log, index) => index > built &&
            matchesLog(log, { scope: "full_transcript_cache", bodyIncludes: "window " }));
          if (built >= 0 && window >= 0 && findLog(appended.slice(window + 1),
            { scope: "frame_schedule", bodyIncludes: "attempt_end outcome=committed" })) return;
        }
        // The real subprocess appends telemetry without an event subscription.
        await sleep(25);
      }
      throw new Error(`Timed out waiting for a painted bookmark batch.\n${JSON.stringify(appended)}`);
    };
    try {
      active = await TmuxSession.create({
        cmd: reirinCommand(debugArgs({
          logLevel: "debug",
          telemetryLog: paths.tracePath,
          logScopes: "full_transcript,full_transcript_cache,frame_schedule",
        })),
        cwd: paths.workspace,
        env: gatewayEnv(paths.home, gateway, {
          sandbox: "none", permission_mode: "full-access",
          tool_call_mode: "native", max_agent_steps: totalBatches + 4,
          animations: "off",
        }),
        stderrPath: paths.stderrPath, width: 110, height: 32, isolated: true,
        minimumHistoryLines: 10_000,
      });
      await active.waitForComposer(TIMEOUT);
      await active.sendText("Inspect the prepared bookmark files in order.");
      await batchReached[initialBatches]!.promise;
      await active.sendKeys("C-o");
      await active.waitForPane((pane) => pane.includes("Transcript") && pane.includes("↑↓ scroll") && pane.includes("esc close"), TIMEOUT);
      await active.waitForText(`BOOKMARK_OUTPUT_${pad(initialBatches * callsPerBatch - 1)}`, TIMEOUT);
      const tail = await waitForScrollableProjection(paths.tracePath);
      const scrollStart = telemetryLogCount(paths.tracePath);
      await active.sendKeys("PPage PPage");
      await waitForScrolledViewport(paths.tracePath, scrollStart, tail.offset);
      const bookmark = await active.waitForPane((pane) =>
        pane.includes("BOOKMARK_OUTPUT_") && !pane.includes(`BOOKMARK_OUTPUT_${pad(initialBatches * callsPerBatch - 1)}`), TIMEOUT);
      const bookmarkedRows = bookmark.split("\n").flatMap((row, index) =>
        row.includes("BOOKMARK_OUTPUT_") ? [`${index}:${row.trimEnd()}`] : []);
      expect(bookmarkedRows.length).toBeGreaterThan(0);
      writeFileSync(join(paths.root, "bookmark-before.txt"), bookmark);
      // Real native calls produce distinct entries. Grow by another 300,
      // enough to retire every entry in the ordinary 256-entry live tail.
      for (let batch = initialBatches; batch < totalBatches; batch++) {
        const growthStart = telemetryLogCount(paths.tracePath);
        batchPermits[batch]!.resolve();
        await batchReached[batch + 1]!.promise;
        await waitForBatchPaint(growthStart);
        const pane = await active.capturePane();
        const rows = pane.split("\n").flatMap((row, index) =>
          row.includes("BOOKMARK_OUTPUT_") ? [`${index}:${row.trimEnd()}`] : []);
        expect(rows).toEqual(bookmarkedRows);
      }
      const lastRequest = parseChatRequest(gateway.requests.at(-1)!.body);
      expect(lastRequest.messages.filter((message) => message.role === "tool")).toHaveLength(totalCalls);
      writeFileSync(join(paths.root, "bookmark-after.txt"), await active.capturePane());
      // End deliberately leaves the bookmark and follows the actual new tail.
      await active.sendKeys("End");
      await active.waitForText(`BOOKMARK_OUTPUT_${pad(totalCalls - 1)}`, TIMEOUT);
      finishGate.resolve();
      await active.waitForText(done, TIMEOUT);
      await active.sendKeys("Escape");
      // A streaming reply is visible in Ctrl+O before the host commits the
      // turn, and the inline composer remains available while it is busy.
      await active.waitForPane(
        (pane) => hasEmptyComposer(pane) && pane.includes(done) &&
          !pane.includes(FULL_FOOTER) && !pane.includes("esc esc to interrupt"),
        TIMEOUT,
      );
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(paths.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      for (const permit of batchPermits) permit.resolve();
      finishGate.resolve();
      await active?.kill();
      gateway.stop();
      if (passed) rmSync(paths.root, { recursive: true, force: true });
      else console.error(`retained Ctrl-O shifting-tail artifacts at ${paths.root}`);
    }
  },
  180_000,
);

test.skipIf(!tmuxAvailable())(
  "Ctrl-O repeatedly survives mixed long chats, dense tool batches, live output, resize storms, and resume",
  async () => {
    await runStress({
      label: "ci-soak",
      batches: 4,
      toolsPerBatch: 8,
      chatLinesPerBatch: 250,
      fileLines: 120,
      liveLines: 500,
      cycles: 20,
      resumeCycles: 4,
    });
  },
  240_000,
);

test.skipIf(!tmuxAvailable() || process.env.E2E_CTRL_O_50K !== "1")(
  "Ctrl-O load test survives a realistic fifty-thousand-line session with large tool sidecars",
  async () => {
    const profileSeconds = process.env.E2E_CTRL_O_PROFILE === "1" &&
        platform() === "darwin" &&
        existsSync("/usr/bin/sample")
      ? 30
      : undefined;
    const paths = await runStress({
      label: "real-session-50k",
      batches: 50,
      toolsPerBatch: 6,
      chatLinesPerBatch: 1_000,
      chatProfile: "realistic-compact",
      fileLines: 800,
      liveLines: 3_000,
      liveDelaySeconds: 0.001,
      historyTimeoutMs: 300_000,
      cycles: 30,
      settledCycles: 20,
      resumeCycles: 10,
      oldestPageCount: 16_384,
      minimumHistoryLines: 1_000_000,
      retainArtifacts: true,
      profileSeconds,
    });
    console.error(`CTRL_O_50K_METRICS=${paths.metricsPath}`);
    if (profileSeconds !== undefined) {
      console.error(`CTRL_O_50K_SAMPLE=${paths.profilePath}`);
    }
  },
  1_800_000,
);
