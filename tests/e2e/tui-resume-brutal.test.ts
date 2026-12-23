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
  statSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { platform, tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN } from "../evals/eval-helpers";
import { sessionEventsPath } from "./session-fixtures";
import {
  debugArgs,
  type FakeProvider,
  FAKE_PROVIDER_MODEL,
  fakeProviderFinalText,
  fakeProviderSse,
  hasEmptyComposer,
  parseChatRequest,
  startDynamicFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const REAL_TITLE = "RESUME_REAL_SESSION_FIRST_PROMPT";
const FOREIGN_TITLE = "RESUME_FOREIGN_NEWEST";
const FINAL_MARKER = "RESUME_REAL_SESSION_HISTORY_DONE";

type Config = {
  label: string;
  catalogEntries: number;
  chatBatches: number;
  chatLinesPerBatch: number;
  toolsPerBatch: number;
  cycles: number;
  profileSeconds?: number;
  retainArtifacts?: boolean;
};

type Metrics = {
  coldProcessOpenMs?: number;
  open: number[];
  scope: number[];
  page: number[];
  resize: number[];
  close: number[];
  resume: number[];
  rssKib: number[];
  threads: number[];
  fileDescriptors: number[];
};

type Paths = {
  root: string;
  home: string;
  workspace: string;
  foreignWorkspace: string;
  stderr: string;
  trace: string;
  metrics: string;
  profile: string;
};

type IndexedSummary = {
  id: string;
  created_at_ms: number;
  updated_at_ms: number;
  workspace_root: string | null;
  origin_workspace_root?: string | null;
  conversation_language: string;
  history_len: number;
  has_managed_children?: boolean;
  display_metadata_present?: boolean;
  title?: string | null;
  preview?: string | null;
  provider?: unknown;
  schema_version?: number;
  frame_schema_version?: number;
};

function pad(value: number, width = 6): string {
  return String(value).padStart(width, "0");
}

function stripAnsi(text: string): string {
  return text.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "");
}

function percentile(values: number[], fraction: number): number {
  if (values.length === 0) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.ceil(sorted.length * fraction) - 1)]!;
}

function summarize(values: number[]) {
  const result: Record<string, number> = {
    count: values.length,
    p50Ms: Number(percentile(values, 0.5).toFixed(3)),
    p95Ms: Number(percentile(values, 0.95).toFixed(3)),
    maxMs: Number(Math.max(0, ...values).toFixed(3)),
  };
  if (values.length >= 100) {
    result.p99Ms = Number(percentile(values, 0.99).toFixed(3));
  }
  return result;
}

function makePaths(label: string): Paths {
  const tempRoot = platform() === "darwin" ? "/private/tmp" : tmpdir();
  const root = realpathSync(mkdtempSync(join(tempRoot, `reirin-r-${label}-`)));
  return {
    root,
    home: join(root, "home"),
    workspace: join(root, "workspace"),
    foreignWorkspace: join(root, "foreign-workspace"),
    stderr: join(root, "stderr.log"),
    trace: join(root, "resume-telemetry.jsonl"),
    metrics: join(root, "resume-metrics.json"),
    profile: join(root, "resume.sample.txt"),
  };
}

function providerEnv(home: string, provider: FakeProvider) {
  return {
    ...provider.env(home),
    NO_COLOR: "1",
  };
}

function tracedResumeCommand(trace: string, logScopes: string): string {
  return [REIRIN_BIN, ...debugArgs({ logLevel: "debug", telemetryLog: trace, logScopes })]
    .map((arg) => `'${arg.replace(/'/g, "'\\''")}'`)
    .join(" ");
}

function prepareFilesystem(paths: Paths, config: Config): void {
  mkdirSync(join(paths.home, ".reirin"), { recursive: true });
  mkdirSync(paths.workspace);
  mkdirSync(paths.foreignWorkspace);
  writeFileSync(paths.stderr, "");
  writeFileSync(paths.trace, "");
  writeFileSync(
    join(paths.home, ".reirin", "settings.json"),
    JSON.stringify({
      sandbox: "none",
      permission_mode: "auto",
      permission: {},
      max_agent_steps: config.chatBatches + 12,
      max_tool_result_bytes: 2 * 1024 * 1024,
    }),
  );
  const toolLines = Array.from(
    { length: 800 },
    (_, index) =>
      `RESUME_TOOL_PAYLOAD_${pad(index)} ${"wide-tool-output-".repeat(8)} ` +
      `${index % 3 === 0 ? "界" : index % 3 === 1 ? "e\u0301" : "👩‍💻"}`,
  );
  writeFileSync(
    join(paths.workspace, "resume-tool-payload.txt"),
    `${toolLines.join("\n")}\n`,
  );
}

function historyBatch(batch: number, config: Config): Response {
  const lines = Array.from(
    { length: config.chatLinesPerBatch },
    (_, line) => {
      const global = batch * config.chatLinesPerBatch + line;
      const marker = `RESUME_CHAT_${pad(global)}`;
      switch (global % 6) {
        case 0:
          return `${marker} real conversation prose ${"wrap-".repeat(10)}界`;
        case 1:
          return `${marker} \`\`\`zig const value_${global} = ${global}; \`\`\``;
        case 2:
          return `${marker} | row | status | ✅ |`;
        case 3:
          return `${marker} {"nested":{"ok":true,"n":${global}}}`;
        case 4:
          return `${marker} - [x] completed real-world task`;
        default:
          return `${marker} multilingual مرحبا 日本語 e\u0301 👩‍💻`;
      }
    },
  ).join("\n");
  const events: object[] = [{
    type: "text-delta",
    id: `resume-answer-${batch}`,
    delta: `${lines}\n`,
  }];
  for (let tool = 0; tool < config.toolsPerBatch; tool += 1) {
    events.push({
      type: "tool-call",
      toolCallId: `resume-tool-${batch}-${tool}`,
      toolName: "read_file",
      input: {
        path: "resume-tool-payload.txt",
        line_start: (tool * 73) % 600,
        line_count: 200,
      },
    });
  }
  events.push({
    type: "finish",
    finishReason: { unified: "tool-calls", raw: "tool-calls" },
  });
  return fakeProviderSse(events);
}

/// Serves the seeded batches, then the final marker. One provider serves seeding
/// and the stress run, because a resumed session binds its provider's base_url.
function seedResponder(config: Config): (body: string) => Response {
  let nextBatch = 0;
  let finalSent = false;
  return (body) => {
    const request = parseChatRequest(body);
    if (request.tool_choice === "none" || (request.tools === undefined && request.tool_choice === undefined)) {
      return fakeProviderFinalText(
        "The session is building a large, heterogeneous transcript and reading bounded ranges from resume-tool-payload.txt. Continue the same task without repeating completed reads.",
      );
    }
    if (nextBatch < config.chatBatches) {
      return historyBatch(nextBatch++, config);
    }
    if (!finalSent) {
      finalSent = true;
      return fakeProviderFinalText(FINAL_MARKER);
    }
    return new Response("unexpected request", { status: 500 });
  };
}

async function seedRealSession(
  paths: Paths,
  config: Config,
  gateway: FakeProvider,
): Promise<IndexedSummary> {
  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({
      cmd: tracedResumeCommand(paths.trace, "prompt,session,context_compaction,worker"),
      cwd: realpathSync(paths.workspace),
      env: providerEnv(paths.home, gateway),
      stderrPath: paths.stderr,
      width: 104,
      height: 30,
      minimumHistoryLines: Math.max(
        20_000,
        config.chatBatches * config.chatLinesPerBatch * 2,
      ),
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText(`${REAL_TITLE}: build the prepared long chat and tool history.`);
    await session.waitForPane((pane) =>
      stripAnsi(pane).includes(FINAL_MARKER) && hasEmptyComposer(pane),
    TIMEOUT * 20);
    const savedSessionsRoot = join(paths.home, ".reirin", "sessions");
    await session.waitForPane(() => readdirSync(savedSessionsRoot).some((id) => {
      const path = sessionEventsPath(join(savedSessionsRoot, id));
      return existsSync(path) && readFileSync(path, "utf8").includes('"turn_completed"');
    }), TIMEOUT);
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT * 2)).toBe(true);
  } finally {
    if (session) await session.kill();
  }
  expect(readFileSync(paths.stderr, "utf8")).toBe("");

  const sessionsRoot = join(paths.home, ".reirin", "sessions");
  const sessionIds = readdirSync(sessionsRoot, { withFileTypes: true })
    .filter((entry) => entry.isDirectory())
    .map((entry) => entry.name);
  expect(sessionIds).toHaveLength(1);
  const metadata = JSON.parse(
    readFileSync(join(sessionsRoot, sessionIds[0]!, "session.json"), "utf8"),
  ) as {
    id: string;
    created_at_ms: number;
    updated_at_ms: number;
    workspace_root: string;
    origin_workspace_root: string;
    conversation_language: string;
    provider: unknown;
    schema_version: number;
    title?: string | null;
  };
  const eventsPath = sessionEventsPath(join(sessionsRoot, sessionIds[0]!));
  const events = readFileSync(eventsPath, "utf8");
  const updatedAtMs = Math.max(
    metadata.updated_at_ms,
    Math.floor(statSync(eventsPath).mtimeMs),
  );
  const metadataPath = join(sessionsRoot, sessionIds[0]!, "session.json");
  writeFileSync(metadataPath, JSON.stringify({ ...metadata, title: REAL_TITLE }));
  chmodSync(metadataPath, 0o600);
  const frameSchemaVersion = JSON.parse(events.split("\n")[0]!).schema_version as number;
  return {
    ...metadata,
    frame_schema_version: frameSchemaVersion,
    updated_at_ms: updatedAtMs,
    title: REAL_TITLE,
    history_len: events.split("\n").filter((line) =>
      line.includes('"turn_completed"') || line.includes('"interrupted"')
    ).length,
    display_metadata_present: metadata.title != null,
    preview: `${REAL_TITLE}\n50K chat and large tools`,
  };
}

function installLargeCatalog(
  paths: Paths,
  config: Config,
  real: IndexedSummary,
): void {
  const sessionsRoot = join(paths.home, ".reirin", "sessions");
  const base = Math.max(Date.now(), real.updated_at_ms + config.catalogEntries + 10);
  const entries: IndexedSummary[] = [{
    id: "resume-foreign-newest",
    created_at_ms: base,
    updated_at_ms: base,
    workspace_root: realpathSync(paths.foreignWorkspace),
    conversation_language: "ja",
    history_len: 50_000,
    display_metadata_present: true,
    title: FOREIGN_TITLE,
  }];
  for (let index = 2; index < config.catalogEntries; index += 1) {
    const foreign = index % 4 === 0;
    const timestamp = real.updated_at_ms - index;
    entries.push({
      id: `resume-stress-${pad(index)}`,
      created_at_ms: timestamp,
      updated_at_ms: timestamp,
      workspace_root: foreign
        ? realpathSync(paths.foreignWorkspace)
        : realpathSync(paths.workspace),
      conversation_language: index % 5 === 0 ? "ar" : index % 3 === 0 ? "ja" : "en",
      history_len: 1 + (index % 50_000),
      display_metadata_present: true,
      title: index % 101 === 0 ? `S${pad(index)} 界` : `S${pad(index)}`,
    });
  }
  for (const entry of entries) {
    const sessionDir = join(sessionsRoot, entry.id);
    mkdirSync(sessionDir);
    chmodSync(sessionDir, 0o700);
    writeFileSync(
      join(sessionDir, "session.json"),
      JSON.stringify({
        schema_version: real.schema_version,
        id: entry.id,
        origin_workspace_root: entry.workspace_root,
        workspace_root: entry.workspace_root,
        created_at_ms: entry.created_at_ms,
        updated_at_ms: entry.updated_at_ms,
        conversation_language: entry.conversation_language,
        // Catalog sessions share the real session's bound provider.
        provider: real.provider,
        model: FAKE_PROVIDER_MODEL,
        effort: "auto",
        fast_mode: false,
        title: entry.title ?? null,
        subagent_child: false,
      }),
    );
    const eventTimestamp = entry.updated_at_ms;
    const eventsPath = join(sessionDir, "events.jsonl");
    writeFileSync(
      eventsPath,
      [
        JSON.stringify({
          schema_version: real.frame_schema_version,
          seq: 1,
          timestamp_ms: eventTimestamp,
          event: { user: { text: "catalog fixture", images: [], work_id: null } },
        }),
        JSON.stringify({
          schema_version: real.frame_schema_version,
          seq: 2,
          timestamp_ms: eventTimestamp,
          event: { assistant: { text: "catalog fixture ready" } },
        }),
        JSON.stringify({
          schema_version: real.frame_schema_version,
          seq: 3,
          timestamp_ms: eventTimestamp,
          event: { turn_completed: {} },
        }),
        "",
      ].join("\n"),
    );
    chmodSync(join(sessionDir, "session.json"), 0o600);
    chmodSync(eventsPath, 0o600);
    const modified = new Date(entry.updated_at_ms);
    utimesSync(eventsPath, modified, modified);
  }
  expect(real.history_len).toBeGreaterThan(0);
}

function menuCount(text: string): number {
  const match = stripAnsi(text).match(/Sessions (\d+)/);
  return match ? Number(match[1]) : 0;
}

async function waitForMenu(
  session: TmuxSession,
  marker: string,
  scope: "Current workspace" | "All workspaces",
): Promise<string> {
  const visibleMarker = marker.slice(-7);
  return session.waitForPane((pane) => {
    const plain = stripAnsi(pane);
    return plain.includes(visibleMarker) && plain.includes(`[${scope}]`) && menuCount(plain) > 0;
  }, TIMEOUT * 4);
}

async function time(
  values: number[],
  action: () => Promise<void>,
  visible: () => Promise<unknown>,
): Promise<void> {
  const started = performance.now();
  await action();
  await visible();
  values.push(performance.now() - started);
}

function processStats(pid: number): { rssKib: number; threads: number; fileDescriptors: number } {
  const rssKib = Number(execFileSync("ps", ["-o", "rss=", "-p", String(pid)], {
    encoding: "utf8",
  }).trim());
  const threads = platform() === "darwin"
    ? execFileSync("ps", ["-M", "-p", String(pid)], { encoding: "utf8" })
      .trim().split("\n").length - 1
    : readdirSync(`/proc/${pid}/task`).length;
  const fileDescriptors = platform() === "darwin"
    ? execFileSync("/usr/sbin/lsof", ["-p", String(pid)], { encoding: "utf8" })
      .trim().split("\n").length - 1
    : readdirSync(`/proc/${pid}/fd`).length;
  return { rssKib, threads, fileDescriptors };
}

async function loadNextPage(session: TmuxSession, metrics: Metrics): Promise<void> {
  const before = menuCount(await session.capturePane());
  await time(
    metrics.page,
    () => session.sendKeys(
      Array.from({ length: before + 1 }, () => "Down").join(" "),
    ),
    () => session.waitForPane((pane) => menuCount(pane) > before, TIMEOUT * 4),
  );
}

async function thrash(
  session: TmuxSession,
  config: Config,
  metrics: Metrics,
  pid: number,
  coldStarted: number,
): Promise<void> {
  const sizes = [
    [60, 12],
    [160, 44],
    [80, 24],
    [112, 32],
  ] as const;
  for (let cycle = 0; cycle < config.cycles; cycle += 1) {
    await time(
      metrics.open,
      () => session.sendText("/resume"),
      () => waitForMenu(session, REAL_TITLE, "Current workspace"),
    );
    if (cycle === 0) {
      metrics.coldProcessOpenMs = performance.now() - coldStarted;
      expect(metrics.coldProcessOpenMs).toBeLessThan(2_000);
      expect(metrics.open[0]).toBeLessThan(2_000);
    }
    await time(
      metrics.scope,
      () => session.sendKeys("Tab"),
      () => waitForMenu(session, FOREIGN_TITLE, "All workspaces"),
    );
    if (cycle === 0) expect(metrics.scope[0]).toBeLessThan(2_000);
    await time(
      metrics.scope,
      () => session.sendKeys("Tab"),
      () => waitForMenu(session, REAL_TITLE, "Current workspace"),
    );
    if (cycle % 4 === 0) await loadNextPage(session, metrics);

    const [width, height] = sizes[cycle % sizes.length]!;
    await time(
      metrics.resize,
      () => session.resizeWindow(width, height),
      () => session.waitForPane((pane) => stripAnsi(pane).includes("[Current workspace]"), TIMEOUT),
    );
    await time(
      metrics.close,
      () => session.sendKeys("Escape"),
      () => session.waitForPane((pane) => {
        const plain = stripAnsi(pane);
        return hasEmptyComposer(plain) &&
          !plain.includes("[Current workspace]") &&
          !plain.includes("[All workspaces]");
      }, TIMEOUT),
    );
    expect(session.paneStatus().dead).toBe(false);
    const stats = processStats(pid);
    metrics.rssKib.push(stats.rssKib);
    metrics.threads.push(stats.threads);
    metrics.fileDescriptors.push(stats.fileDescriptors);
  }
}

async function runStress(config: Config): Promise<Paths> {
  const paths = makePaths(config.label);
  prepareFilesystem(paths, config);
  const gateway = startDynamicFakeProvider(seedResponder(config));
  const real = await seedRealSession(paths, config, gateway).catch((error) => {
    gateway.stop();
    throw error;
  });
  installLargeCatalog(paths, config, real);
  writeFileSync(paths.stderr, "");

  const metrics: Metrics = {
    open: [],
    scope: [],
    page: [],
    resize: [],
    close: [],
    resume: [],
    rssKib: [],
    threads: [],
    fileDescriptors: [],
  };
  let session: TmuxSession | null = null;
  let profiler: ReturnType<typeof Bun.spawn> | null = null;
  let passed = false;
  let cacheBuildMs = 0;
  try {
    const cachePath = join(paths.home, ".reirin", "sessions", ".resume-catalog");
    rmSync(cachePath, { force: true });
    const buildStarted = performance.now();
    session = await TmuxSession.create({
      cmd: tracedResumeCommand(paths.trace, "core,session"),
      cwd: realpathSync(paths.workspace),
      env: providerEnv(paths.home, gateway),
      stderrPath: paths.stderr, width: 112, height: 32, minimumHistoryLines: 50_000,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/resume");
    await waitForMenu(session, REAL_TITLE, "Current workspace");
    cacheBuildMs = performance.now() - buildStarted;
    expect(existsSync(cachePath)).toBe(true);
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => {
      const plain = stripAnsi(pane);
      return hasEmptyComposer(plain) && !plain.includes("[Current workspace]");
    }, TIMEOUT);
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT * 2)).toBe(true);
    await session.kill();
    session = null;
    expect(readFileSync(paths.stderr, "utf8")).toBe("");
    writeFileSync(paths.stderr, "");
    const coldStarted = performance.now();
    session = await TmuxSession.create({
      cmd: tracedResumeCommand(paths.trace, "core,session"),
      cwd: realpathSync(paths.workspace),
      env: providerEnv(paths.home, gateway),
      stderrPath: paths.stderr,
      width: 112,
      height: 32,
      startupWaitMs: 0,
      minimumHistoryLines: Math.max(
        50_000,
        config.chatBatches * config.chatLinesPerBatch * 2,
      ),
    });
    await session.waitForComposer(TIMEOUT * 4);
    const pid = session.processPid();
    const initial = processStats(pid);
    metrics.rssKib.push(initial.rssKib);
    metrics.threads.push(initial.threads);
    metrics.fileDescriptors.push(initial.fileDescriptors);

    if (config.profileSeconds !== undefined) {
      profiler = Bun.spawn([
        "/usr/bin/sample",
        String(pid),
        String(config.profileSeconds),
        "1",
        "-mayDie",
        "-file",
        paths.profile,
      ], { stdout: "pipe", stderr: "pipe" });
    }

    await thrash(session, config, metrics, pid, coldStarted);

    await session.sendText("/resume");
    await waitForMenu(session, REAL_TITLE, "Current workspace");
    await time(
      metrics.resume,
      () => session!.sendKeys("Enter"),
      () => session!.waitForText(FINAL_MARKER, TIMEOUT * 20),
    );
    const resumed = await session.captureFullScrollback();
    expect(resumed).toContain("RESUME_CHAT_000000");
    expect(resumed).toContain(
      `RESUME_CHAT_${pad(config.chatBatches * config.chatLinesPerBatch - 1)}`,
    );
    const toolSummary = `▸ Read ${config.toolsPerBatch} files`;
    expect(resumed.split("\n").filter((row) => row.startsWith(toolSummary))).toHaveLength(config.chatBatches);
    expect(resumed).not.toContain("resume-tool-payload.txt");
    expect(resumed).not.toContain("RESUME_TOOL_PAYLOAD_000199");
    await session.sendKeys("C-o");
    await session.waitForPane(
      (pane) => pane.startsWith("Transcript") && pane.includes("RESUME_TOOL_PAYLOAD_000199"),
      TIMEOUT,
    );
    await session.sendKeys("Escape");
    await session.waitForComposer(TIMEOUT);

    if (profiler) await profiler.exited;
    expect(readFileSync(paths.stderr, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT * 2)).toBe(true);

    const report = {
      config,
      catalogEntries: readdirSync(join(paths.home, ".reirin", "sessions"), {
        withFileTypes: true,
      }).filter((entry) => entry.isDirectory()).length,
      transitions: {
        open: summarize(metrics.open),
        scope: summarize(metrics.scope),
        page: summarize(metrics.page),
        resize: summarize(metrics.resize),
        close: summarize(metrics.close),
        resume: summarize(metrics.resume),
      },
      cacheBuildMs: Number(cacheBuildMs.toFixed(3)),
      coldProcessOpenMs: Number(metrics.coldProcessOpenMs!.toFixed(3)),
      firstOpenMs: Number(metrics.open[0]!.toFixed(3)),
      firstScopeSwitchMs: Number(metrics.scope[0]!.toFixed(3)),
      samples: metrics,
      resources: {
        startRssKib: metrics.rssKib[0],
        endRssKib: metrics.rssKib.at(-1),
        peakRssKib: Math.max(...metrics.rssKib),
        growthRssKib: metrics.rssKib.at(-1)! - metrics.rssKib[0]!,
        startThreads: metrics.threads[0],
        peakThreads: Math.max(...metrics.threads),
        endThreads: metrics.threads.at(-1),
        startFileDescriptors: metrics.fileDescriptors[0],
        peakFileDescriptors: Math.max(...metrics.fileDescriptors),
        endFileDescriptors: metrics.fileDescriptors.at(-1),
      },
    };
    writeFileSync(paths.metrics, `${JSON.stringify(report, null, 2)}\n`);

    // These are local regression alarms, not product-level latency contracts.
    expect(report.transitions.open.p95Ms).toBeLessThan(2_000);
    expect(report.transitions.scope.p95Ms).toBeLessThan(2_000);
    expect(report.transitions.page.p95Ms).toBeLessThan(5_000);
    expect(report.transitions.close.p95Ms).toBeLessThan(2_000);
    expect(report.resources.growthRssKib).toBeLessThan(256 * 1024);
    expect(report.resources.peakThreads - report.resources.startThreads).toBeLessThan(8);
    expect(
      report.resources.peakFileDescriptors - report.resources.startFileDescriptors,
    ).toBeLessThan(16);
    if (config.profileSeconds !== undefined) {
      expect(existsSync(paths.profile)).toBe(true);
      const sample = readFileSync(paths.profile, "utf8");
      expect(sample).toContain("Analysis of sampling");
      expect(sample).not.toContain("Failed to sample process");
    }

    passed = true;
    return paths;
  } finally {
    if (!passed) {
      writeFileSync(paths.metrics, `${JSON.stringify({ config, cacheBuildMs, samples: metrics }, null, 2)}\n`);
    }
    if (profiler) {
      try {
        profiler.kill();
      } catch {}
    }
    if (session) await session.kill();
    gateway.stop();
    if (config.retainArtifacts || config.profileSeconds !== undefined || !passed) {
      console.error(`retained resume stress artifacts at ${paths.root}`);
    } else {
      rmSync(paths.root, { recursive: true, force: true });
    }
  }
}

test.skipIf(!tmuxAvailable())(
  "/resume survives repeated real-chat, tool, scope, pagination, resize, and reopen thrashing",
  async () => {
    await runStress({
      label: "ci-soak",
      catalogEntries: 2_000,
      chatBatches: 2,
      chatLinesPerBatch: 500,
      toolsPerBatch: 4,
      cycles: 12,
    });
  },
  300_000,
);

test.skipIf(!tmuxAvailable() || process.env.E2E_RESUME_50K !== "1")(
  "/resume survives a fifty-thousand-entry catalog and real fifty-thousand-line tool-heavy session",
  async () => {
    const profileSeconds = process.env.E2E_RESUME_PROFILE === "1" &&
        platform() === "darwin" &&
        existsSync("/usr/bin/sample")
      ? 30
      : undefined;
    const paths = await runStress({
      label: "real-50k",
      catalogEntries: 50_000,
      chatBatches: 50,
      chatLinesPerBatch: 1_000,
      toolsPerBatch: 4,
      cycles: 120,
      profileSeconds,
      retainArtifacts: true,
    });
    console.error(`RESUME_50K_METRICS=${paths.metrics}`);
    if (profileSeconds !== undefined) {
      console.error(`RESUME_50K_SAMPLE=${paths.profile}`);
    }
  },
  1_800_000,
);
