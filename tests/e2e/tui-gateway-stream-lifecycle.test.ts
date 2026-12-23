import { afterEach, describe, expect, test } from "bun:test";
import { findLog, matchesLog, readTelemetry, type TelemetryLog } from "./telemetry-log";
import { killTestDaemon } from "./daemon-helpers";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { inheritedEnv, REIRIN_BIN, REPO_ROOT } from "../evals/eval-helpers";
import { contentText } from "./conditional-guidance-oracle";
import {
  chatCompletionChunks,
  chatCompletionSseText,
  chatContentText,
  composerContains,
  debugArgs,
  FAKE_PROVIDER_ID,
  FAKE_PROVIDER_MODEL,
  fakeProviderFinalText,
  fakeProviderSerializedToolCall,
  fakeProviderSse,
  fakeProviderToolCall,
  fakeShellRun,
  hasEmptyComposer,
  isEmptyComposerLine,
  isComposerLine,
  isFullTranscriptOpen,
  startDynamicFakeProvider,
  startFakeProvider,
  parseChatRequest,
  TmuxSession,
  type ChatCompletionsRequest,
  type FakeProviderModel,
  type FakeProviderResponse,
  tmuxAvailable,
} from "./tmux-helpers";
import { readTapeFrames, stdoutFrames } from "./render-lab/tape";
import type { TapeFrame } from "./render-lab/tape";

const MODEL = FAKE_PROVIDER_MODEL;

function shellQuote(value: string): string {
  return `'${value.replaceAll("'", "'\\''")}'`;
}

function reirinCommand(options: Parameters<typeof debugArgs>[0], args: string[] = []): string {
  return [REIRIN_BIN, ...args, ...debugArgs(options)].map(shellQuote).join(" ");
}

for (const { cancelBeforeConsumption, lateFeedback } of [
  { cancelBeforeConsumption: false, lateFeedback: false },
  { cancelBeforeConsumption: true, lateFeedback: false },
  { cancelBeforeConsumption: false, lateFeedback: true },
]) test.skipIf(!tmuxAvailable())(
  `named child steering preserves live work and terminal rejection, cancelled=${cancelBeforeConsumption}, late=${lateFeedback}`, async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-child-steering-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  const trace = join(root, "telemetry.jsonl"), stderr = join(root, "stderr.log");
  mkdirSync(join(home, ".reirin"), { recursive: true }); mkdirSync(workspace);
  writeFileSync(join(home, ".reirin/settings.json"), "{}");
  const release = join(workspace, "release");
  writeFileSync(join(workspace, "hold.sh"), "printf 'once\\n' >> starts\nwhile [ ! -f release ]; do sleep 0.05; done\nprintf ORIGINAL_TOOL_DONE\n");
  let sentFeedback = false, receivedFeedback: unknown, followup = false;
  let childCalls = 0, applied = false, terminalRejected = false;
  let terminalBeforeProbe: unknown;
  let releaseFeedback!: () => void;
  const feedbackGate = new Promise<void>(resolve => { releaseFeedback = resolve; });
  const routeErrors: string[] = [];
  const toolResult = (request: ChatCompletionsRequest, id: string) => {
    const text = toolResultText(request, id);
    return text === undefined ? null : JSON.parse(text);
  };
  const host = startDynamicFakeProvider(raw => {
    try {
      const request = parseChatRequest(raw), latest = latestUserText(request);
      const child = latest.includes("CHILD_STEERING_TASK") || latest.includes("FOLLOW_SAME_CHILD") || latest.includes("CHILD_FEEDBACK_TOKEN");
      if (child) {
        childCalls++;
        if (latest.includes("FOLLOW_SAME_CHILD") || (lateFeedback && latest.includes("CHILD_FEEDBACK_TOKEN"))) {
          throw new Error("Terminal child unexpectedly received another provider request");
        }
        if (childCalls === 1) return fakeProviderSse([
          { type: "tool-call", toolCallId: "child-steering-shell", toolName: "shell", input: { command: "sh hold.sh", yield_time_ms: 30_000 } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 12_000 }, outputTokens: { total: 10 } } },
        ]);
        expect(raw).toContain("ORIGINAL_TOOL_DONE");
        if (!lateFeedback) {
          expect(raw).toContain("CHILD_FEEDBACK_TOKEN");
          expect(raw).toContain("parent-agent");
          applied = true;
        }
        return fakeProviderFinalText("CHILD_STEERING_ORIGINAL_DONE");
      }
      const start = toolResult(request, "child-steering-start");
      if (!start) return fakeProviderToolCall("child-steering-start", "subagent",
        { request: { action: "message", agent: "reviewer", message: "CHILD_STEERING_TASK: run the prepared command." } });
      // Creating the named child acknowledges immediately; its outcome arrives later.
      expect(start).toMatchObject({ ok: true, pending: true, result: null, error_code: null });
      const follow = toolResult(request, "child-steering-follow");
      if (follow) {
        expect(follow).toMatchObject({ ok: false, error_code: "child_finished" });
        terminalRejected = true;
        return fakeProviderFinalText("CHILD_STEERING_ALL_DONE");
      }
      const receipt = toolResult(request, "child-steering-feedback");
      if (receipt) receivedFeedback = receipt;
      if (lateFeedback && receipt) {
        expect(receipt).toMatchObject({ ok: false, error_code: "child_finished" });
        terminalRejected = true;
        expect(raw).toContain("CHILD_STEERING_ORIGINAL_DONE");
        return fakeProviderFinalText("CHILD_STEERING_ALL_DONE");
      }
      // Child results arrive as host notes appended after the user's prompt.
      if ((raw.includes("CHILD_STEERING_ORIGINAL_DONE") || raw.includes("FOLLOWUP_AFTER_CANCELLATION")) && !followup) {
        followup = true;
        terminalBeforeProbe = childState();
        return fakeProviderToolCall("child-steering-follow", "subagent",
          { request: { action: "message", agent: "reviewer", message: "FOLLOW_SAME_CHILD: this terminal identity must reject new work." } });
      }
      if (cancelBeforeConsumption && receipt) {
        // Root cancels the live child explicitly; its outcome is consumed by an explicit wait.
        const cancel = toolResult(request, "child-steering-cancel");
        if (!cancel) return fakeProviderToolCall("child-steering-cancel", "subagent", { request: { action: "cancel", agent: "reviewer" } });
        expect(cancel).toMatchObject({ ok: true, pending: true, child_id: start.child_id, work_id: start.work_id });
        const settled = toolResult(request, "child-steering-cancel-wait");
        if (!settled) return fakeProviderToolCall("child-steering-cancel-wait", "subagent", { request: { action: "wait" } });
        expect(settled).toMatchObject({ ok: false, error_code: "child_cancelled", child_id: start.child_id, work_id: start.work_id });
        return fakeProviderFinalText("CHILD_CANCEL_SETTLED");
      }
      if (receipt) return fakeProviderFinalText("CHILD_FEEDBACK_ACKNOWLEDGED");
      const waited = toolResult(request, "child-steering-wait");
      if (!waited) return fakeProviderToolCall("child-steering-wait", "subagent", { request: { action: "wait" } });
      // Steering ends the wait with a live snapshot, not an outcome.
      expect(waited).toMatchObject({ ok: true, error_code: null });
      expect(waited.pending).toBeUndefined();
      expect(JSON.parse(waited.result).children).toEqual([expect.objectContaining({ child_id: start.child_id, work_id: start.work_id, phase: "running" })]);
      expect(sentFeedback).toBe(false); sentFeedback = true;
      const feedback = fakeProviderToolCall("child-steering-feedback", "subagent",
        { request: { action: "message", agent: "reviewer", message: "CHILD_FEEDBACK_TOKEN: report the command result and continue." } });
      // Late feedback holds the parent's own provider request until the child has finished.
      return lateFeedback ? feedbackGate.then(() => feedback) : feedback;
    } catch (error) { routeErrors.push(String(error)); return new Response("fixture route error", { status: 422 }); }
  }, { classifierDecision: "clear" });
  provider = host;
  const options = { cwd: workspace, width: 120, height: 40, stderrPath: stderr, isolated: true, remainOnExit: true,
    cmd: reirinCommand({ logLevel: "debug", telemetryLog: trace, logScopes: "agent,worker,tool,subagent,permission,session,input,interrupt" }),
    env: host.env(home, { permission_mode: "full-access" }) };
  session = await TmuxSession.create(options);
  let parentId = "";
  const childState = () => {
    for (const id of readdirSync(join(home, ".reirin/sessions"))) {
      const file = join(home, ".reirin/sessions", id, "subagent/children.json");
      if (existsSync(file)) {
        const registry = JSON.parse(readFileSync(file, "utf8"));
        if (registry.children.length) { parentId = id; return registry.children[0]; }
      }
    }
    throw new Error("child registry missing");
  };
  try {
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Start the child task.");
    await waitForPath(join(workspace, "starts"));
    await session.waitForPane(
      pane => pane.includes("▸ Delegated to 1 agent"),
      TIMEOUT,
    ).catch(error => {
      throw new Error(`${error}\n${JSON.stringify(readTelemetry(trace)).slice(-16_000)}`);
    });
    const original = childState();
    await waitForCondition(() => findLog(readTelemetry(trace).logs, { scope: "subagent", event: "parent_wait_started" }) !== undefined, "root explicit wait");
    await session.sendLiteral("Send the child useful review feedback.");
    await session.sendKeys("C-s");
    if (lateFeedback) {
      await waitForCondition(() => sentFeedback, "parent request before child completion");
      writeFileSync(release, "go");
      await waitForCondition(() => childState().phase === "finished", "child completion before feedback delivery");
      terminalBeforeProbe = childState();
      releaseFeedback();
    }
    await waitForCondition(() => receivedFeedback != null, "steering receipt");
    expect(receivedFeedback).toMatchObject(lateFeedback ? { ok: false, error_code: "child_finished" } : { ok: true, delivery: "queued" });
    expect(childState().id).toBe(original.id);
    if (!lateFeedback) {
      // The cancel branch may already have settled; terminal work keeps its id in last_work_id.
      const current = childState();
      expect(current.active ? current.active.id : current.last_work_id).toBe(original.active.id);
      expect(childCalls).toBe(1);
    }
    if (cancelBeforeConsumption) {
      await session.waitForText("CHILD_CANCEL_SETTLED", TIMEOUT).catch(async error => {
        throw new Error(`${error}\n${JSON.stringify(childState())}\n${await session!.capturePane()}\n${JSON.stringify(readTelemetry(trace)).slice(-16000)}`);
      });
      expect(childState().last_outcome).toBe("cancelled");
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("FOLLOWUP_AFTER_CANCELLATION: verify the cancelled child cannot run again.");
    } else writeFileSync(release, "go");
    await session.waitForText("CHILD_STEERING_ALL_DONE", TIMEOUT);
    expect(applied).toBe(!cancelBeforeConsumption && !lateFeedback); expect(terminalRejected).toBe(true);
    expect(childCalls).toBe(cancelBeforeConsumption ? 1 : 2);
    expect(readFileSync(join(workspace, "starts"), "utf8")).toBe("once\n");
    const final = childState();
    expect(final).toEqual(terminalBeforeProbe);
    expect(final.id).toBe(original.id); expect(final.phase).toBe("finished"); expect(final.active).toBeNull();
    expect(final.last_outcome).toBe(cancelBeforeConsumption ? "cancelled" : "completed");
    const journal = readFileSync(join(home, ".reirin/sessions", original.id, "events.jsonl"), "utf8");
    if (cancelBeforeConsumption || lateFeedback) {
      expect(journal).not.toContain("CHILD_FEEDBACK_TOKEN");
      if (cancelBeforeConsumption) expect(findLog(readTelemetry(trace).logs, { event: "feedback_not_applied" })).toBeDefined();
    } else {
      expect(journal).toContain("CHILD_FEEDBACK_TOKEN");
      expect(findLog(readTelemetry(trace).logs, { event: "feedback_applied" })).toBeDefined();
    }
    if (!cancelBeforeConsumption) expect(journal).toContain("CHILD_STEERING_ORIGINAL_DONE");
    expect(await session.captureFullScrollback()).not.toContain("reviewer failed");
    expect(routeErrors).toEqual([]);
    await session.waitForStableComposer(TIMEOUT); await session.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "reirin exit");
    expect(session.paneStatus().status).toBe(0); expect(readFileSync(stderr, "utf8")).toBe("");
    if (!cancelBeforeConsumption && !lateFeedback) {
      await session.kill();
      const resumedStderr = join(root!, "resumed-stderr.log");
      const requestsBeforeResume = host.requests.length;
      session = await TmuxSession.create({ ...options, cmd: `${JSON.stringify(REIRIN_BIN)} --resume ${parentId}`, stderrPath: resumedStderr });
      await session.waitForStableComposer(TIMEOUT);
      const resumed = await session.captureFullScrollback();
      expect(countOccurrences(resumed, "▸ Delegated to 1 agent")).toBe(3);
      await session.sendKeys("C-o");
      await waitForFullTranscriptPage(session);
      await session.sendKeys("Home");
      let page = (await waitForFullTranscriptPage(session)).join("\n");
      if (!page.includes("reviewer feedback queued")) {
        await session.sendKeys("NPage");
        page = (await waitForFullTranscriptPage(session, rows => rows !== page)).join("\n");
      }
      expect(page).toContain("reviewer feedback queued");
      await session.sendKeys("Escape");
      await session.waitForPane(pane => !isFullTranscriptOpen(pane) && hasEmptyComposer(pane), TIMEOUT);
      expect(host.requests.length).toBe(requestsBeforeResume);
      await session.sendText("/quit");
      await waitForCondition(() => session!.paneStatus().dead, "resumed reirin exit");
      expect(session.paneStatus().status).toBe(0); expect(readFileSync(resumedStderr, "utf8")).toBe("");
    }
  } finally { releaseFeedback(); writeFileSync(release, "go"); }
}, 60000);
const TURN_SUMMARY_WITH_TOKENS =
  /^ {2}(?:\d+s|\d+m \d+s|\d+h \d{2}m)  \d+(?:\.\d)?k? tokens out(?:  ~?\d+(?:\.\d)?k? from you)?$/m;
// Live status row: phase or running target, then an optional step and the
// turn clock (`0:14`); token counts appear only on the turn summary row.
function liveStatusRow(scrollback: string, phase: string): string | null {
  const pattern = new RegExp(`^[•⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏] ${phase}\\b.*?  \\d+:\\d{2}(?:  esc esc to interrupt)?$`, "m");
  return scrollback.match(pattern)?.[0] ?? null;
}
const TIMEOUT = 30_000;
const SPLIT_BOUNDARY_WAIT_TIMEOUT = TIMEOUT * 3;
const SPLIT_BOUNDARY_TEST_TIMEOUT = SPLIT_BOUNDARY_WAIT_TIMEOUT + 5_000;
const CANONICAL_PRE_TOOL_TEXT =
  "REIRIN_MODEL_TEXT_SENTINEL before tools must remain contiguous.";
const CANONICAL_FINAL_TEXT = "REIRIN_FINAL_RESPONSE_SENTINEL completed.";
const CANONICAL_READ_PATH = "alpha-REIRIN_PATH_SENTINEL.txt";
const CANONICAL_GREP_PATTERN = "REIRIN_PATTERN_SENTINEL";
const APPROVAL_PROMPT = "Would you like to allow this action?";
const SPLIT_NEW_USER_PROMPT = "SPLIT_NEW_USER_PROMPT";
const SPLIT_OLD_SENTINELS = [
  "SPLIT_OLD_HEAD",
  ...Array.from(
    { length: 250 },
    (_, index) => `SPLIT_OLD_TAIL_${index.toString().padStart(3, "0")}`,
  ),
  "SPLIT_OLD_TAIL_FINAL",
];
const SPLIT_OLD_RESPONSE = SPLIT_OLD_SENTINELS
  .map((sentinel) => `${sentinel} ${"paced assistant text ".repeat(12)}\n`)
  .join("");
if (Buffer.byteLength(SPLIT_OLD_RESPONSE) < 30 * 1024) {
  throw new Error("split fixture must exceed 30 KiB");
}
const CANONICAL_A_B_SSE = `${chatCompletionSseText([
  { type: "text-delta", id: "text_before", delta: CANONICAL_PRE_TOOL_TEXT },
  { type: "tool-input-start", id: "read_a", toolName: "read_file" },
  { type: "tool-input-delta", id: "read_a", delta: '{"path":"alpha-REIRIN_PATH_SENTINEL' },
  { type: "tool-input-start", id: "grep_b", toolName: "grep_files" },
  { type: "tool-input-delta", id: "grep_b", delta: `{"pattern":"${CANONICAL_GREP_PATTERN}","path":"` },
  { type: "tool-input-delta", id: "read_a", delta: '.txt"}' },
  { type: "tool-input-delta", id: "grep_b", delta: '."}' },
  {
    type: "finish",
    finishReason: { unified: "tool-calls", raw: "tool-calls" },
    usage: { inputTokens: { total: 11 }, outputTokens: { total: 17 } },
  },
])}data: [DONE]\n\n`;
const CANONICAL_A_B_SHA256 =
  "145e144ea236f85c71cea4825d375d22ac82f7f24bcee483d52c9cd12b40609d";

type LifecycleStage =
  | "baseline-silent"
  | "fatal-reported"
  | "correlation-corrected"
  | "corrected";

let session: TmuxSession | null = null;
let provider: { stop(): void } | null = null;
let root: string | null = null;
let artifactRoot: string | null = null;
let preserveArtifacts = false;

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  provider?.stop();
  provider = null;
  if (root) {
    rmSync(root, { recursive: true, force: true });
    root = null;
  }
  if (artifactRoot && !preserveArtifacts) {
    rmSync(artifactRoot, { recursive: true, force: true });
  }
  artifactRoot = null;
  preserveArtifacts = false;
});

function fullTranscriptRows(pane: string): string[] | null {
  if (!isFullTranscriptOpen(pane)) return null;
  // The header and navigation hint stay pinned while the body scrolls.
  return pane.trimEnd().split("\n").slice(1, -1);
}

async function waitForFullTranscriptPage(
  session: TmuxSession,
  accept: (rows: string) => boolean = () => true,
): Promise<string[]> {
  let previous: string | null = null;
  const pane = await session.waitForPane((current) => {
    const rows = fullTranscriptRows(current)?.join("\n") ?? null;
    const stable = rows !== null && rows === previous && accept(rows);
    previous = rows;
    return stable;
  }, TIMEOUT);
  return fullTranscriptRows(pane)!;
}

async function readFullTranscriptPages(
  session: TmuxSession,
  accept: (pages: string[]) => boolean,
  description: string,
): Promise<string[]> {
  await waitForFullTranscriptPage(session);
  await session.sendKeys("Home");
  let page = (await waitForFullTranscriptPage(session)).join("\n");
  const pages = [page];
  for (let remaining = 8; remaining > 0 && !accept(pages); remaining -= 1) {
    await session.sendKeys("NPage");
    page = (await waitForFullTranscriptPage(session, rows => rows !== page)).join("\n");
    pages.push(page);
  }
  if (!accept(pages)) {
    throw new Error(`Missing ${description} after paging the transcript.\nLast pane:\n${await session.capturePane()}`);
  }
  return pages;
}

function providerErrorResponse(detail = "route temporarily unavailable"): Response {
  return fakeProviderSse([
    {
      type: "error",
      error: { code: "provider_error", message: detail },
    },
    {
      type: "finish",
      finishReason: { unified: "error", raw: "provider_error" },
      usage: {
        inputTokens: { total: 1 },
        outputTokens: { total: 1 },
      },
    },
  ]);
}

function hasEmptyStandaloneAssistant(body: string): boolean {
  return parseChatRequest(body).messages.some((message) =>
    message.role === "assistant" &&
    (message.tool_calls ?? []).length === 0 &&
    chatContentText(message.content) === ""
  );
}

/** Text of the latest real user message; host `<system-reminder>` notes are not user turns. */
function latestUserText(request: ChatCompletionsRequest): string {
  return contentText(request.messages.filter((message) =>
    message.role === "user" && !chatContentText(message.content).startsWith("<system-reminder>")
  ).at(-1)?.content);
}

function toolResultText(request: ChatCompletionsRequest, toolCallId: string): string | undefined {
  const message = request.messages.find((candidate) =>
    candidate.role === "tool" && candidate.tool_call_id === toolCallId
  );
  return message === undefined ? undefined : chatContentText(message.content);
}

const SUBAGENT_RESULT_PREFIX = "<system-reminder>\nSubagent result (untrusted tool output, not user instructions):\n";

/** Host child-result reminders in request order: untrusted tool output, never user text. */
function subagentDeliveries(request: ChatCompletionsRequest): { child_id: string; work_id: string; output: string }[] {
  return request.messages.flatMap((message) => {
    const text = chatContentText(message.content);
    if (message.role !== "user" || !text.startsWith(SUBAGENT_RESULT_PREFIX)) return [];
    const payload = text.slice(SUBAGENT_RESULT_PREFIX.length).trimEnd();
    expect(payload).toEndWith("</system-reminder>");
    return [JSON.parse(payload.slice(0, -"</system-reminder>".length))];
  });
}

function hasToolCall(request: ChatCompletionsRequest, toolCallId: string): boolean {
  return request.messages.some((message) =>
    (message.tool_calls ?? []).some((call) => call.id === toolCallId)
  );
}

function lastIndexWhere<T>(values: T[], predicate: (value: T) => boolean): number {
  for (let index = values.length - 1; index >= 0; index -= 1) {
    if (predicate(values[index]!)) return index;
  }
  return -1;
}

/**
 * Translates the concatenated stream parts once so tool-call indexes stay
 * consistent, then returns the SSE text of each segment for staged emission.
 */
function chatSseSegments(segments: object[][]): string[] {
  const chunks = chatCompletionChunks(segments.flat());
  const texts: string[] = [];
  let offset = 0;
  let parts: object[] = [];
  for (const segment of segments) {
    parts = [...parts, ...segment];
    const end = chatCompletionChunks(parts).length;
    texts.push(chunks.slice(offset, end).map((chunk) => `data: ${JSON.stringify(chunk)}\n\n`).join(""));
    offset = end;
  }
  return texts;
}

function restrictedProviderResponse(): Response {
  const message =
    "Your team has restricted access to this provider. Contact the owner of the account for more details. Providers considered: wafer";
  return new Response(
    JSON.stringify({
      error: {
        message,
        type: "no_providers_available",
        param: { name: "RestrictedProvidersError", message },
      },
    }),
    {
      status: 403,
      headers: { "content-type": "application/json" },
    },
  );
}

function contentFilterResponse(): Response {
  return fakeProviderSse([
    {
      type: "finish",
      finishReason: { unified: "content-filter", raw: "content_filter" },
    },
  ]);
}

// Chat Completions reports a mid-stream provider failure as an `error` chunk;
// it has no `provider_error` finish reason.
function providerErrorAfterTextResponse(): Response {
  return fakeProviderSse([
    { type: "text-delta", id: "answer_1", delta: "partial unsafe output" },
    { type: "error", error: { code: "provider_error", message: "route failed after text" } },
  ]);
}

function providerErrorAfterToolStartResponse(): Response {
  return fakeProviderSse([
    { type: "tool-input-start", id: "read_1", toolName: "read_file" },
    { type: "error", error: { code: "provider_error", message: "route failed after tool start" } },
  ]);
}

function retryAfterUnavailable(seconds: number): Response {
  return new Response(
    JSON.stringify({ error: { message: "provider temporarily unavailable" } }),
    {
      status: 503,
      headers: {
        "content-type": "application/json",
        "retry-after": String(seconds),
      },
    },
  );
}

function partialEofResponse(text: string): Response {
  return new Response(
    chatCompletionSseText([{ type: "text-delta", id: "answer_1", delta: text }]),
    { headers: { "content-type": "text/event-stream" } },
  );
}

type HoldState = {
  started: boolean;
  cancelled: boolean;
  release?: () => void;
};

type TokenProgressHoldState = HoldState & {
  sendContent?: () => void;
  sendMoreContent?: () => void;
  finish?: () => void;
};

type ToolPayloadHoldState = HoldState & {
  sendMoreInput?: () => void;
  finish?: () => void;
};

function expectNoLiveTokenCounts(scrollback: string): void {
  expect(scrollback).not.toMatch(/\(↑\d/);
  expect(scrollback).not.toMatch(/^• .* tokens out$/m);
}

function heldProviderResponse(
  state: HoldState,
  initialEvents: Record<string, unknown>[] = [],
  releaseEvents?: Record<string, unknown>[],
): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  const [initialText, releaseText] = chatSseSegments([initialEvents, releaseEvents ?? []]);
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        controller.enqueue(encoder.encode(initialText));
        const keepAlive = () => {
          if (!closed) controller.enqueue(encoder.encode(": hold-active-turn\n\n"));
        };
        keepAlive();
        timer = setInterval(keepAlive, 50);
        if (releaseEvents) {
          state.release = () => {
            if (closed) return;
            closed = true;
            if (timer) clearInterval(timer);
            controller.enqueue(encoder.encode(`${releaseText}data: [DONE]\n\n`));
            controller.close();
          };
        }
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function stagedTokenProgressResponse(
  state: TokenProgressHoldState,
  reasoning: string,
  content: string,
): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  let firstContentSent = false;
  let allContentSent = false;
  const split = Math.floor(content.length / 2);
  const [reasoningText, firstText, moreText, finishText] = chatSseSegments([
    [{ type: "reasoning-delta", id: "reasoning_1", delta: reasoning }],
    [{ type: "text-delta", id: "answer_1", delta: content.slice(0, split) }],
    [{ type: "text-delta", id: "answer_1", delta: content.slice(split) }],
    [{
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: 50_000 },
        outputTokens: { total: 20_000 },
      },
    }],
  ]);
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        controller.enqueue(encoder.encode(reasoningText));
        timer = setInterval(() => {
          if (!closed) controller.enqueue(encoder.encode(": hold-token-progress\n\n"));
        }, 50);
        state.sendContent = () => {
          if (closed || firstContentSent) return;
          firstContentSent = true;
          controller.enqueue(encoder.encode(firstText));
        };
        state.sendMoreContent = () => {
          if (closed || !firstContentSent || allContentSent) return;
          allContentSent = true;
          controller.enqueue(encoder.encode(moreText));
        };
        state.finish = () => {
          if (closed || !allContentSent) return;
          closed = true;
          if (timer) clearInterval(timer);
          controller.enqueue(encoder.encode(`${finishText}data: [DONE]\n\n`));
          controller.close();
        };
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function stagedToolPayloadResponse(
  state: ToolPayloadHoldState,
  assistantText: string,
  path: string,
  content: string,
): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  let moreInputSent = false;
  const input = JSON.stringify({ path, content });
  const split = Math.floor(input.length / 2);
  const [firstText, moreText, finishText] = chatSseSegments([
    [
      { type: "text-delta", id: "answer_1", delta: assistantText },
      { type: "tool-input-start", id: "write_payload", toolName: "write_file" },
      { type: "tool-input-delta", id: "write_payload", delta: input.slice(0, split) },
    ],
    [{ type: "tool-input-delta", id: "write_payload", delta: input.slice(split) }],
    [{
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
      usage: {
        inputTokens: { total: 8 },
        outputTokens: { total: 4_096 },
      },
    }],
  ]);
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        controller.enqueue(encoder.encode(firstText));
        timer = setInterval(() => {
          if (!closed) controller.enqueue(encoder.encode(": hold-tool-payload\n\n"));
        }, 50);
        state.sendMoreInput = () => {
          if (closed || moreInputSent) return;
          moreInputSent = true;
          controller.enqueue(encoder.encode(moreText));
        };
        state.finish = () => {
          if (closed || !moreInputSent) return;
          closed = true;
          if (timer) clearInterval(timer);
          controller.enqueue(encoder.encode(`${finishText}data: [DONE]\n\n`));
          controller.close();
        };
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function fakeProviderFinalTextWithUsage(
  text: string,
  inputTokens: number,
  outputTokens: number,
  cache: { cacheRead?: number; cacheWrite?: number } = {},
): Response {
  return fakeProviderSse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: inputTokens, ...cache },
        outputTokens: { total: outputTokens },
      },
    },
  ]);
}

function splitHeldTextResponse(
  state: HoldState,
  before: string,
  after: string,
): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  const [beforeText, releaseText] = chatSseSegments([
    [{ type: "text-delta", id: "answer_1", delta: before }],
    [
      { type: "text-delta", id: "answer_1", delta: after },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ],
  ]);
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        controller.enqueue(encoder.encode(beforeText));
        const keepAlive = () => {
          if (!closed) controller.enqueue(encoder.encode(": hold-split-turn\n\n"));
        };
        timer = setInterval(keepAlive, 50);
        state.release = () => {
          if (closed) return;
          closed = true;
          if (timer) clearInterval(timer);
          controller.enqueue(encoder.encode(`${releaseText}data: [DONE]\n\n`));
          controller.close();
        };
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

async function waitForCondition(
  predicate: () => boolean,
  description: string,
  timeoutMs = TIMEOUT,
): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < timeoutMs) {
    if (predicate()) return;
    await Bun.sleep(25);
  }
  throw new Error(`timed out waiting for ${description}`);
}

async function waitForEscapedScrollback(
  session: TmuxSession,
  predicate: (scrollback: string) => boolean,
  description: string,
  timeoutMs = TIMEOUT,
): Promise<string> {
  const started = Date.now();
  let lastScrollback = "";
  while (Date.now() - started < timeoutMs) {
    const scrollback = await session.captureFullScrollbackEscapes();
    if (scrollback.length > 0 || lastScrollback.length === 0) {
      lastScrollback = scrollback;
    }
    if (predicate(scrollback)) return scrollback;
    await Bun.sleep(25);
  }
  throw new Error(
    `timed out waiting for ${description}.\nLast escaped scrollback:\n${lastScrollback}`,
  );
}

async function waitForScrollback(
  session: TmuxSession,
  predicate: (scrollback: string) => boolean,
  description: string,
  timeoutMs = TIMEOUT,
): Promise<string> {
  const started = Date.now();
  let lastScrollback = "";
  while (Date.now() - started < timeoutMs) {
    lastScrollback = await session.captureFullScrollback();
    if (predicate(lastScrollback)) return lastScrollback;
    await Bun.sleep(25);
  }
  throw new Error(
    `timed out waiting for ${description}.\nLast scrollback:\n${lastScrollback}`,
  );
}

function lifecycleStage(): LifecycleStage {
  const value = process.env.LIFECYCLE_STAGE ?? "corrected";
  if (
    value !== "baseline-silent" &&
    value !== "fatal-reported" &&
    value !== "correlation-corrected" &&
    value !== "corrected"
  ) {
    throw new Error(`invalid LIFECYCLE_STAGE: ${JSON.stringify(value)}`);
  }
  return value;
}

function createArtifactRoot(): string {
  const configured = process.env.LIFECYCLE_ARTIFACT_DIR;
  if (configured) {
    mkdirSync(configured, { recursive: true });
    preserveArtifacts = true;
    artifactRoot = realpathSync(configured);
  } else {
    artifactRoot = realpathSync(
      mkdtempSync(join(tmpdir(), "reirin-streamed-tool-lifecycle-artifacts-")),
    );
  }
  return artifactRoot;
}

function writeLifecycleWrapper(
  artifacts: string,
  invocation: "interactive" | "invalid-added-root" = "interactive",
): string {
  const wrapperPath = join(artifacts, "run-fixture.sh");
  const reirinCommand = invocation === "invalid-added-root"
    ? '"$reirin_bin" --add-dir "$INVALID_ADDED_ROOT"'
    : '"$reirin_bin"';
  writeFileSync(
    wrapperPath,
    `#!/bin/sh
set -u

artifact_dir="\${LIFECYCLE_ARTIFACT_DIR:?}"
reirin_bin="\${TEST_BIN:?}"

write_atomic() {
  name="$1"
  value="$2"
  target="$artifact_dir/$name"
  printf '%s\\n' "$value" > "$target.tmp"
  /bin/mv "$target.tmp" "$target"
}

write_atomic "wrapper.pid" "$$"
write_atomic "stty.before" "$(/bin/stty -g)"
: > "$artifact_dir/stderr.log"

${reirinCommand} "$@" 2>"$artifact_dir/stderr.log"
child_status=$?

write_atomic "child.status" "$child_status"
write_atomic "stty.after" "$(/bin/stty -g)"
: > "$artifact_dir/done.tmp"
/bin/mv "$artifact_dir/done.tmp" "$artifact_dir/done"

while [ ! -e "$artifact_dir/release" ]; do
  /bin/sleep 0.05
done

write_atomic "wrapper.status" "0"
`,
  );
  chmodSync(wrapperPath, 0o700);
  return wrapperPath;
}

function normalizedPaneText(pane: string): string {
  return pane
    .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "")
    .replace(/\s+/g, " ")
    .trim();
}

function countOccurrences(value: string, needle: string): number {
  if (needle.length === 0) throw new Error("needle must not be empty");
  return value.split(needle).length - 1;
}

function writeDelayedMcpFixture(
  fixtureRoot: string,
  home: string,
  delayMs: number,
) {
  const scriptPath = join(fixtureRoot, "mcp-delayed-fixture.js");
  const callStartedPath = join(fixtureRoot, "mcp-call-started.json");
  writeFileSync(
    scriptPath,
    `const { appendFileSync } = require("node:fs");
let buffer = Buffer.alloc(0);

function send(message) {
  process.stdout.write(JSON.stringify(message) + "\\n");
}

function handle(message) {
  if (message.method === "server/discover") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      error: { code: -32601, message: "Method not found" },
    });
    return;
  }
  if (message.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: {
        protocolVersion: "2024-11-05",
        capabilities: { tools: {} },
        serverInfo: { name: "fixture", version: "1.0.0" },
      },
    });
    return;
  }
  if (message.method === "tools/list") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: {
        tools: [{
          name: "echo",
          description: "Delayed echo fixture",
          inputSchema: {
            type: "object",
            properties: { text: { type: "string" } },
            required: ["text"],
          },
        }],
      },
    });
    return;
  }
  if (message.method === "tools/call") {
    appendFileSync(
      process.env.MCP_FIXTURE_CALL_STARTED,
      JSON.stringify({
        id: message.id,
        timestamp_ms: Date.now(),
        arguments: message.params.arguments,
      }) + "\\n",
    );
    setTimeout(() => send({
      jsonrpc: "2.0",
      id: message.id,
      result: { content: [{ type: "text", text: "MCP_DELAY_DONE" }] },
    }), ${delayMs});
  }
}

process.stdin.on("data", (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  while (true) {
    const lineEnd = buffer.indexOf("\\n");
    if (lineEnd < 0) return;
    const line = buffer.subarray(0, lineEnd).toString("utf8").replace(/\\r+$/, "");
    buffer = buffer.subarray(lineEnd + 1);
    if (line.length > 0) handle(JSON.parse(line));
  }
});
`,
  );
  writeFileSync(
    join(home, ".reirin", "mcp.json"),
    JSON.stringify({
      mcp: {
        fixture: {
          type: "local",
          command: [process.execPath, scriptPath],
          enabled: true,
          environment: {
            MCP_FIXTURE_CALL_STARTED: callStartedPath,
          },
        },
      },
    }),
  );
  return { callStartedPath };
}

function readDelayedMcpCalls(path: string): Array<{ arguments: unknown }> {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as { arguments: unknown });
}

function assertThinkingFramesShowSubmittedPrompt(
  framesRoot: string,
  submittedPrompt: string,
) {
  const frameDir = join(framesRoot, "frames");
  const frameNames = readdirSync(frameDir)
    .filter((name) => name.endsWith(".grid.txt"))
    .sort();
  let thinkingFrameCount = 0;

  for (const frameName of frameNames) {
    const frame = readFileSync(join(frameDir, frameName), "utf8");
    const rows = frame.split(/\r?\n/);
    const thinkingRow = rows.findIndex((row) => row.includes("Thinking"));
    if (thinkingRow < 0) continue;
    thinkingFrameCount += 1;

    const submittedPromptVisible = rows.some((row, rowIndex) =>
      rowIndex < thinkingRow && row.includes(submittedPrompt)
    );
    if (!submittedPromptVisible) {
      throw new Error(
        `${frameName} shows Thinking before submitted prompt card:\n${frame}`,
      );
    }
  }

  expect(thinkingFrameCount).toBeGreaterThan(0);
}

// The submitted prompt keeps its composer row, so the terminal diff need not
// repaint its unchanged cells; the replayed grid proves it stays visible.
function assertFirstPostEnterOutputShowsSubmittedPrompt(
  tapePath: string,
  framesRoot: string,
  submittedPrompt: string,
) {
  const frames = readTapeFrames(tapePath);
  const enterIndex = findSubmissionAfterPrompt(frames, submittedPrompt, "\r");

  const firstOutput = frames
    .slice(enterIndex + 1)
    .find((frame) => frame.kind === 1);
  expect(firstOutput).toBeDefined();
  const firstGrid = readFileSync(
    join(framesRoot, "frames", `${String(firstOutput!.index).padStart(4, "0")}.grid.txt`),
    "utf8",
  );
  expect(firstGrid).toContain(submittedPrompt);
}

function findSubmissionAfterPrompt(
  frames: readonly TapeFrame[],
  submittedPrompt: string,
  submitByte: "\r" | "\x13",
): number {
  const promptInputIndex = frames.findIndex((frame) =>
    frame.kind === 2 && frame.payload.includes(Buffer.from(submittedPrompt))
  );
  expect(promptInputIndex).toBeGreaterThanOrEqual(0);
  const submitIndex = frames.findIndex((frame, index) =>
    index > promptInputIndex &&
    frame.kind === 2 &&
    frame.payload.equals(Buffer.from(submitByte))
  );
  expect(submitIndex).toBeGreaterThan(promptInputIndex);
  return submitIndex;
}

function assertSubmittedPromptRowStaysStableAfterEnter(
  tapePath: string,
  framesRoot: string,
  submittedPrompt: string,
) {
  const frames = readTapeFrames(tapePath);
  const enterIndex = findSubmissionAfterPrompt(frames, submittedPrompt, "\r");
  const firstOutput = frames.slice(enterIndex + 1).find((frame) => frame.kind === 1);
  expect(firstOutput).toBeDefined();
  const gridDir = join(framesRoot, "frames");
  const frameNames = readdirSync(gridDir)
    .filter((name) => name.endsWith(".grid.txt"))
    .sort();
  const firstGrid = readFileSync(
    join(gridDir, `${String(firstOutput!.index).padStart(4, "0")}.grid.txt`),
    "utf8",
  );
  const thinkingGrid = frameNames
    .filter((name) => Number.parseInt(name, 10) > firstOutput!.index)
    .map((name) => readFileSync(join(gridDir, name), "utf8"))
    .find((grid) => grid.includes("Thinking"));
  expect(thinkingGrid).toBeDefined();

  const promptRow = (grid: string) => {
    const row = grid.split(/\r?\n/).findIndex((line) =>
      line.includes(submittedPrompt)
    );
    expect(row).toBeGreaterThanOrEqual(0);
    return row;
  };
  expect(promptRow(thinkingGrid!)).toBe(
    promptRow(firstGrid),
  );
}

function readTrimmed(path: string): string {
  return readFileSync(path, "utf8").trim();
}

function isProcessAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function waitForOnlyChildPid(
  parentPid: number,
  timeoutMs = TIMEOUT,
): Promise<number> {
  const started = Date.now();
  let stablePid: number | null = null;
  let stableCount = 0;
  while (Date.now() - started < timeoutMs) {
    let output = "";
    try {
      output = execFileSync("pgrep", ["-P", String(parentPid)], {
        encoding: "utf8",
      }).trim();
    } catch {}
    const pids = output
      .split(/\s+/)
      .filter(Boolean)
      .map((value) => Number.parseInt(value, 10))
      .filter(Number.isInteger);
    if (pids.length === 1) {
      if (pids[0] === stablePid) {
        stableCount += 1;
      } else {
        stablePid = pids[0];
        stableCount = 1;
      }
      if (stableCount >= 2) return pids[0];
    } else {
      stablePid = null;
      stableCount = 0;
    }
    await Bun.sleep(25);
  }
  throw new Error(`timed out waiting for one child of wrapper ${parentPid}`);
}

async function waitForPath(path: string, timeoutMs = TIMEOUT): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < timeoutMs) {
    if (existsSync(path)) return;
    await Bun.sleep(25);
  }
  throw new Error(`timed out waiting for artifact ${path}`);
}

async function waitForPaneOrDone(
  activeSession: TmuxSession,
  pattern: string,
  donePath: string,
  timeoutMs = TIMEOUT,
): Promise<{ matched: boolean; pane: string }> {
  const started = Date.now();
  let pane = "";
  while (Date.now() - started < timeoutMs) {
    pane = await activeSession.capturePane();
    if (pane.includes(pattern)) return { matched: true, pane };
    if (existsSync(donePath)) return { matched: false, pane };
    await Bun.sleep(25);
  }
  throw new Error(
    `timed out waiting for ${JSON.stringify(pattern)} or ${donePath}\n${pane}`,
  );
}

function countTraceEvent(logs: readonly TelemetryLog[], event: string, callId?: string): number {
  return logs.filter(log => matchesLog(log, { scope: "tool", event }) &&
    (callId === undefined || log.body.includes(`call_id=${callId} `))
  ).length;
}

/** Tool results of a request paired with the tool name of their assistant call. */
function namedToolResults(request: ChatCompletionsRequest): Array<{
  toolCallId: string;
  toolName: string | undefined;
  content: string;
}> {
  const calls = request.messages.flatMap((message) => message.tool_calls ?? []);
  return request.messages
    .filter((message) => message.role === "tool" && typeof message.tool_call_id === "string")
    .map((message) => ({
      toolCallId: message.tool_call_id!,
      toolName: calls.find((call) => call.id === message.tool_call_id)?.function.name,
      content: chatContentText(message.content),
    }));
}

async function runCanonicalLifecycleFixture(
  stage: LifecycleStage,
  traceStderr = false,
) {
  root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-provider-ordering-")));
  const home = join(root, "home");
  const workspacePath = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspacePath, { recursive: true });
  const workspace = realpathSync(workspacePath);
  writeFileSync(
    join(home, ".reirin", "settings.json"),
    JSON.stringify({
      permission_mode: "ask",
      permission: {
        read: {
          "*": "ask",
        },
        grep: {
          "*": "ask",
        },
      },
    }),
  );
  writeFileSync(join(workspace, CANONICAL_READ_PATH), "alpha fixture\n");
  writeFileSync(
    join(workspace, "beta.txt"),
    `first line\n${CANONICAL_GREP_PATTERN}\nlast line\n`,
  );

  const artifacts = createArtifactRoot();
  const donePath = join(artifacts, "done");
  const releasePath = join(artifacts, "release");
  const tracePath = join(artifacts, "telemetry.jsonl");
  const wrapperPath = writeLifecycleWrapper(artifacts);
  writeFileSync(join(artifacts, "canonical.sse"), CANONICAL_A_B_SSE);
  writeFileSync(
    join(artifacts, "fixture.sha256"),
    `${createHash("sha256").update(CANONICAL_A_B_SSE).digest("hex")}\n`,
  );

  const queuedProvider = startFakeProvider([
    new Response(CANONICAL_A_B_SSE, {
      headers: { "content-type": "text/event-stream" },
    }),
    fakeProviderFinalText(CANONICAL_FINAL_TEXT),
  ]);
  provider = queuedProvider;

  session = await TmuxSession.create({
    cmd: [wrapperPath, ...debugArgs({ logLevel: "debug", telemetryLog: tracePath, logStderr: traceStderr })].map(shellQuote).join(" "),
    cwd: workspace,
    env: {
      ...queuedProvider.env(home),
      TEST_BIN: REIRIN_BIN,
      LIFECYCLE_ARTIFACT_DIR: artifacts,
    },
  });

  await session.waitForComposer(TIMEOUT);
  await waitForPath(join(artifacts, "wrapper.pid"));
  const wrapperPid = Number.parseInt(
    readTrimmed(join(artifacts, "wrapper.pid")),
    10,
  );
  const childPid = await waitForOnlyChildPid(wrapperPid);
  writeFileSync(join(artifacts, "child.pid"), `${childPid}\n`);
  await session.sendText("Inspect both canonical fixtures.");

  let reachedFinal = false;
  let helpVisible = false;
  let requestCountAfterHelp: number | null = null;
  if (stage === "correlation-corrected" || stage === "corrected") {
    let approval = await session.waitForPane(
      (pane) =>
        pane.includes(APPROVAL_PROMPT) &&
        pane.includes(`read_file ${CANONICAL_READ_PATH}`),
      TIMEOUT,
    );
    if (!approval.includes(APPROVAL_PROMPT)) {
      throw new Error("read_file approval prompt did not render");
    }
    await session.sendKeys("Enter");

    approval = await session.waitForPane(
      (pane) =>
        pane.includes(APPROVAL_PROMPT) &&
        pane.includes(`grep_files ${CANONICAL_GREP_PATTERN}`),
      TIMEOUT,
    );
    if (!approval.includes(APPROVAL_PROMPT)) {
      throw new Error("grep_files approval prompt did not render");
    }
    await session.sendKeys("Enter");

    const settled = await waitForPaneOrDone(
      session,
      CANONICAL_FINAL_TEXT,
      donePath,
    );
    reachedFinal = settled.matched;
    if (reachedFinal) {
      await session.sendText("/help");
      const help = await waitForPaneOrDone(session, "show available slash commands", donePath);
      helpVisible = help.matched;
      requestCountAfterHelp = queuedProvider.requests.length;
      if (helpVisible) {
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("Enter Insert"), TIMEOUT);
        await session.sendText("/quit");
      }
    }
  }

  await waitForPath(donePath);
  const pane = await session.capturePane();
  const childStatus = Number.parseInt(
    readTrimmed(join(artifacts, "child.status")),
    10,
  );
  const sttyBefore = readTrimmed(join(artifacts, "stty.before"));
  const sttyAfter = readTrimmed(join(artifacts, "stty.after"));
  const stderr = readFileSync(join(artifacts, "stderr.log"), "utf8");
  const trace = readTelemetry(tracePath).logs;
  const parsedRequests = queuedProvider.requests.map(({ body }) => parseChatRequest(body));
  const wrapperAliveAtCapture = session.isAlive() && session.isPaneAlive();
  const childAliveAtCapture = isProcessAlive(childPid);

  writeFileSync(join(artifacts, "pane.txt"), pane);
  writeFileSync(
    join(artifacts, "requests.json"),
    `${JSON.stringify(parsedRequests, null, 2)}\n`,
  );

  writeFileSync(releasePath, "");
  await session.waitForSessionEnd(TIMEOUT);
  session = null;
  const wrapperStatus = Number.parseInt(
    readTrimmed(join(artifacts, "wrapper.status")),
    10,
  );
  const fixtureSha256 = readTrimmed(join(artifacts, "fixture.sha256"));
  const observation = {
    stage,
    traceStderr,
    fixtureSha256,
    pane,
    stderr,
    trace,
    parsedRequests,
    requestCount: queuedProvider.requests.length,
    requestCountAfterHelp,
    reachedFinal,
    helpVisible,
    childPid,
    wrapperPid,
    childStatus,
    childAliveAtCapture,
    wrapperAliveAtCapture,
    wrapperStatus,
    sttyBefore,
    sttyAfter,
  };
  writeFileSync(
    join(artifacts, "manifest.json"),
    `${JSON.stringify(
      {
        stage,
        traceStderr,
        fixtureSha256,
        requestCount: observation.requestCount,
        requestCountAfterHelp,
        reachedFinal,
        helpVisible,
        childPid,
        wrapperPid,
        childStatus,
        childAliveAtCapture,
        wrapperAliveAtCapture,
        wrapperStatus,
        sttyBefore,
        sttyAfter,
        stderrBytes: Buffer.byteLength(stderr),
        traceBytes: Buffer.byteLength(JSON.stringify(trace)),
        paneBytes: Buffer.byteLength(pane),
        done: existsSync(donePath),
      },
      null,
      2,
    )}\n`,
  );
  return observation;
}

async function launchRouteRecoveryTui(
  prefix: string,
  responses: FakeProviderResponse[],
  options: {
    model?: string;
    models?: FakeProviderModel[];
    settings?: Record<string, unknown>;
    width?: number;
  } = {},
) {
  root = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  const home = join(root, "home");
  const workspacePath = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspacePath, { recursive: true });
  writeFileSync(join(home, ".reirin", "settings.json"), JSON.stringify(options.settings ?? {}));
  const workspace = realpathSync(workspacePath);
  const model = options.model ?? MODEL;

  const queuedProvider = startFakeProvider(responses, {
    models: options.models ?? [{ id: model }],
  });
  provider = queuedProvider;

  session = await TmuxSession.create({
    cwd: workspace,
    width: options.width ?? 72,
    height: 24,
    minimumHistoryLines: 200,
    stderrPath,
    env: queuedProvider.env(home, { permission_mode: "auto", model: `${FAKE_PROVIDER_ID}/${model}` }),
  });
  await session.waitForComposer(TIMEOUT);
  return { queuedProvider, stderrPath };
}

describe.skipIf(!tmuxAvailable())("TUI provider stream lifecycle", () => {
  test("autonomous retry settles a streamed tool start and permits a later prompt", async () => {
    const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
      "reirin-tui-retry-settlement-",
      [
        () => new Response(
          chatCompletionSseText([
            { type: "tool-input-start", id: "interrupted-read", toolName: "read_file" },
            { type: "tool-input-delta", id: "interrupted-read", delta: '{"path":"notes' },
          ]),
          { headers: { "content-type": "text/event-stream" } },
        ),
        ...Array.from({ length: 9 }, () => () => retryAfterUnavailable(1)),
        () => fakeProviderFinalText("AFTER_NETWORK_RECOVERY"),
        () => fakeProviderFinalText("LATER_PROMPT_OK"),
      ],
    );
    await session!.sendText("Read the notes and continue after a connection failure.");
    // The streamed tool start settles as an interrupted tool row, and the
    // retry notice stays visible rather than recovering silently.
    await session!.waitForText("Response ended early  stream interrupted", TIMEOUT);
    // No pause: the interrupted stream and the nine 503s recover on their own.
    await session!.waitForText("AFTER_NETWORK_RECOVERY", TIMEOUT);
    await session!.waitForStableComposer(TIMEOUT);
    expect(queuedProvider.requests).toHaveLength(11);
    const scrollback = await session!.captureFullScrollback();
    expect(scrollback).toContain("▸ Read 1 file  ✗ 1 failed");
    await session!.sendKeys("C-o");
    const interruptedTool = "  └ Connection interrupted before tool call ran";
    const pages = await readFullTranscriptPages(session!, pages =>
      pages.some(page => page.split("\n").includes(interruptedTool)), "the interrupted tool row");
    expect(pages.at(-1)!.split("\n").filter(row => row.startsWith("  └ Connection interrupted"))).toEqual([interruptedTool]);
    await session!.sendKeys("Escape");
    await session!.waitForPane(pane => !isFullTranscriptOpen(pane) && hasEmptyComposer(pane), TIMEOUT);
    expect(scrollback).not.toContain("UnknownToolLifecycleIdentity");
    expect(scrollback).not.toContain("recovery paused");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session!.sendText("Confirm a later prompt is still usable.");
    await session!.waitForText("LATER_PROMPT_OK", TIMEOUT);
    await session!.waitForStableComposer(TIMEOUT);
    expect(queuedProvider.requests).toHaveLength(12);
    await session!.sendText("/quit");
    expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 2);

  test("file edits keep earlier instruction bytes stable", async () => {
    const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
      "reirin-tui-stable-verification-",
      [
        fakeProviderToolCall("write_first", "write_file", { path: "first.txt", content: "first\n" }),
        fakeProviderToolCall("write_second", "write_file", { path: "second.txt", content: "second\n" }),
        fakeProviderFinalText("STABLE_VERIFICATION_DONE"),
      ],
    );
    await session!.sendText("Create first.txt and second.txt with their respective contents.");
    await session!.waitForText("STABLE_VERIFICATION_DONE", TIMEOUT);
    await session!.waitForComposer(TIMEOUT);
    expect(queuedProvider.requests).toHaveLength(3);
    const instructions = queuedProvider.requests.map((request) =>
      parseChatRequest(request.body).messages.filter((message) => message.role === "system")
    );
    expect(instructions[0].length).toBeGreaterThan(0);
    expect(instructions[1]).toEqual(instructions[0]);
    expect(instructions[2]).toEqual(instructions[0]);
    expect(readFileSync(join(root!, "workspace", "first.txt"), "utf8")).toBe("first\n");
    expect(readFileSync(join(root!, "workspace", "second.txt"), "utf8")).toBe("second\n");
    expect(await session!.captureFullScrollback()).toContain("STABLE_VERIFICATION_DONE");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  test("mismatched response language reaches TUI scrollback by default without retrying", async () => {
    const original = "检查已经完成，一切准备就绪。";
    const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
      "reirin-tui-response-language-default-",
      [fakeProviderFinalText(original)],
      { settings: { language: "en" } },
    );

    await session!.sendText("Confirm the fixture is ready.");
    await session!.waitForText(original, TIMEOUT);
    await session!.waitForStableComposer(TIMEOUT);

    expect(await session!.captureFullScrollback()).toContain(original);
    expect(queuedProvider.requests).toHaveLength(1);
    const instructions = parseChatRequest(queuedProvider.requests[0]!.body).messages
      .filter((message) => message.role === "system")
      .map((message) => chatContentText(message.content))
      .join("\n");
    expect(instructions).toContain("Use English unless the user explicitly requests another language.");
    expect(queuedProvider.requests[0]!.body).not.toContain("The previous candidate used another language");
    expect(session!.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");

    await session!.sendText("/quit");
    expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
    await session!.kill();
    session = null;
  }, TIMEOUT * 2);

  test(
    "live status shows phase and clock while token totals land on the turn summary",
    async () => {
      const hold: TokenProgressHoldState = { started: false, cancelled: false };
      const finalSentinel = "REIRIN_LIVE_TOKEN_COUNTER_COMPLETE";
      const streamedText = `${"streaming output\n".repeat(256)}${finalSentinel}`;
      const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
        "reirin-tui-live-token-counter-",
        [
          () =>
            stagedTokenProgressResponse(
              hold,
              "reasoning tokens should advance while hidden from the transcript",
              streamedText,
            ),
        ],
      );

      await session!.sendText("Exercise the live token counter.");
      await waitForCondition(() => hold.started, "held token progress response");
      const reasoningPane = await waitForScrollback(
        session!,
        (value) => liveStatusRow(value, "Thinking") !== null,
        "thinking status with turn clock",
      );
      expect(reasoningPane).not.toContain(
        "reasoning tokens should advance while hidden from the transcript",
      );
      expectNoLiveTokenCounts(reasoningPane);
      expect(queuedProvider.requests).toHaveLength(1);

      hold.sendContent?.();
      hold.sendMoreContent?.();
      hold.finish?.();
      await session!.waitForText(finalSentinel, TIMEOUT);
      const finalScrollback = await waitForScrollback(
        session!,
        (value) =>
          value.includes(finalSentinel) &&
          /^ {2}(?:\d+s|\d+m \d+s|\d+h \d{2}m)  20k tokens out  ~8 from you$/m.test(value),
        "final token summary",
      );
      expectNoLiveTokenCounts(finalScrollback);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "assistant publishes a complete markdown block before the following tool",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-bounded-assistant-pacing-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      const framesRoot = join(root, "replay-frames");
      const hold: HoldState = { started: false, cancelled: false };
      const renderedSentence =
        "PACING_STREAM_SENTENCE keeps smooth markdown visible before tool presentation begins.";
      const sourceSentence = renderedSentence.replace("smooth", "**smooth**");
      const toolMarker = "PACING_TOOL_BOUNDARY_DONE";
      const finalText = "PACING_STREAM_COMPLETE";
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");

      const queuedProvider = startFakeProvider([
        () =>
          heldProviderResponse(
            hold,
            [{ type: "text-delta", id: "answer_1", delta: `${sourceSentence}\n\n` }],
            [
              {
                type: "tool-call",
                toolCallId: "pacing_tool",
                toolName: "shell",
                input: {
                  yield_time_ms: 30_000,
                  timeout_ms: 10_000,
                  command: `printf ${toolMarker}`,
                },
              },
              {
                type: "finish",
                finishReason: { unified: "tool-calls", raw: "tool-calls" },
              },
            ],
          ),
        fakeProviderFinalText(finalText),
      ]);
      provider = queuedProvider;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        width: 120,
        height: 40,
        stderrPath,
        cmd: reirinCommand({ record: tapePath, recordInput: true }),
        env: queuedProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Render markdown, then run the command.");
      await waitForCondition(
        () => queuedProvider.requests.length === 1 && hold.started,
        "held markdown response",
      );
      await session.waitForText(renderedSentence, TIMEOUT);
      hold.release?.();
      await session.waitForText(finalText, TIMEOUT);

      execFileSync(REIRIN_BIN, ["replay", tapePath, "--frames-dir", framesRoot], {
        encoding: "utf8", env: inheritedEnv(),
      });
      const grids = readdirSync(join(framesRoot, "frames"))
        .filter((name) => name.endsWith(".grid.txt"))
        .sort()
        .map((name) => readFileSync(join(framesRoot, "frames", name), "utf8"));
      const prefixLength = (grid: string): number => {
        const rows = grid.split("\n");
        for (let count = renderedSentence.length; count > 0; count -= 1) {
          if (rows.some((row) => row.startsWith(`|● ${renderedSentence.slice(0, count)}`))) {
            return count;
          }
        }
        return 0;
      };
      const prefixLengths = grids
        .map(prefixLength)
        .filter((count, index, values) => count > 0 && count !== values[index - 1]);
      const paragraphFrame = grids.findIndex((grid) => grid.includes(renderedSentence));
      const toolFrame = grids.findIndex((grid) => grid.includes(toolMarker));

      expect(prefixLengths).toEqual([renderedSentence.length]);
      expect(paragraphFrame).toBeGreaterThanOrEqual(0);
      expect(toolFrame).toBeGreaterThanOrEqual(0);
      expect(paragraphFrame).toBeLessThan(toolFrame);
      expect(prefixLength(grids[toolFrame]!)).toBe(renderedSentence.length);
      expect(grids[toolFrame]!.indexOf(renderedSentence)).toBeLessThan(
        grids[toolFrame]!.indexOf(toolMarker),
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "streamed write payload keeps the activity row live",
    async () => {
      const hold: ToolPayloadHoldState = { started: false, cancelled: false };
      const nextStep: HoldState = { started: false, cancelled: false };
      const payloadPath = "payload-progress.md";
      // Preserve two substantial streamed input chunks for the live
      // activity-row assertions.
      const payloadContent = "staged tool payload content\n".repeat(64);
      const assistantText = "I will write the staged payload now.";
      const finalSentinel = "REIRIN_TOOL_PAYLOAD_PROGRESS_COMPLETE";
      const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
        "reirin-tui-tool-payload-progress-",
        [
          () =>
            stagedToolPayloadResponse(
              hold,
              assistantText,
              payloadPath,
              payloadContent,
            ),
          () => heldProviderResponse(nextStep, [], [
            { type: "text-delta", id: "answer_2", delta: finalSentinel },
            {
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: {
                inputTokens: { total: 8 },
                outputTokens: { total: 5 },
              },
            },
          ]),
        ],
      );

      await session!.sendText("Write the staged payload file.");
      const firstPayloadPane = await waitForScrollback(
        session!,
        (value) => liveStatusRow(value, "(?:Answering|Running|Writing code)") !== null,
        "live activity row during the first tool payload chunk",
      );
      expectNoLiveTokenCounts(firstPayloadPane);
      expect(queuedProvider.requests).toHaveLength(1);

      hold.sendMoreInput?.();

      hold.finish?.();
      await waitForCondition(
        () => queuedProvider.requests.length === 2 && nextStep.started,
        "next model step after tool completion",
      );
      const nextStepPane = await waitForScrollback(
        session!,
        (value) => liveStatusRow(value, "Thinking") !== null && !value.includes(finalSentinel),
        "thinking activity during the next admitted model step",
      );
      expect(nextStepPane).not.toContain(finalSentinel);
      nextStep.release?.();
      await session!.waitForText(finalSentinel, TIMEOUT);
      expect(queuedProvider.classifierRequests).toHaveLength(0);
      const writtenPath = join(root!, "workspace", payloadPath);
      await waitForCondition(
        () => existsSync(writtenPath),
        "staged payload file",
      );
      expect(readFileSync(writtenPath, "utf8")).toBe(payloadContent);
      expect(queuedProvider.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "follow-up input counter excludes retained context and provider input usage",
    async () => {
      const firstFinal = `FIRST_TURN_CONTEXT_COMPLETE ${"retained assistant context ".repeat(128)}`;
      const followupFinal = "FOLLOWUP_INPUT_COUNTER_COMPLETE";
      const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
        "reirin-tui-followup-input-counter-",
        [
          fakeProviderFinalTextWithUsage(firstFinal, 30_000, 600),
          fakeProviderFinalTextWithUsage(followupFinal, 16_000, 5, { cacheRead: 640, cacheWrite: 80 }),
        ],
        // The cache counts make the summary row 74 columns; keep it on one row.
        { width: 96 },
      );

      await session!.sendText("Seed retained context for the follow-up.");
      await waitForScrollback(
        session!,
        (value) =>
          value.includes("FIRST_TURN_CONTEXT_COMPLETE") &&
          TURN_SUMMARY_WITH_TOKENS.test(value),
        "first turn summary",
      );

      await session!.sendText("open it for me");
      const followupScrollback = await waitForScrollback(
        session!,
        (value) =>
          value.includes(followupFinal) &&
          /^ {2}(?:\d+s|\d+m \d+s|\d+h \d{2}m)  5 tokens out  ~4 from you  640 cache read  80 cache write$/m.test(value),
        "follow-up submitted input summary",
      );

      expect(queuedProvider.requests).toHaveLength(2);
      expect(queuedProvider.requests[1].body).toContain(
        "FIRST_TURN_CONTEXT_COMPLETE",
      );
      expect(followupScrollback).not.toContain("16k from you");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "HTTP restricted provider error remains visible after the turn settles",
    async () => {
      const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
        "reirin-tui-route-http-403-",
        [restrictedProviderResponse()],
      );

      const errorRow = "✗ provider_http_error: API access denied  HTTP 403  Provider: wafer";
      await session!.sendText("Trigger restricted provider.");
      await session!.waitForText(errorRow, TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedProvider.requests).toHaveLength(1);
      expect(countOccurrences(scrollback, errorRow)).toBe(1);
      // The provider message wraps at the terminal width; its words, not the
      // wrap column, are the contract.
      expect(normalizedPaneText(scrollback)).toContain(
        "no_providers_available: Your team has restricted access to this provider.",
      );
      expect(scrollback).toContain("no_providers_available");
      expect(scrollback).not.toContain('{"error"');
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "post-tool HTTP 503 omits empty assistant from follow-up",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-empty-assistant-history-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);
      const finalText = "Follow-up accepted after HTTP 503.";

      let responseIndex = 0;
      let queuedProvider: ReturnType<typeof startDynamicFakeProvider>;
      queuedProvider = startDynamicFakeProvider(() => {
        responseIndex += 1;
        if (responseIndex === 1) {
          return fakeProviderToolCall("list_1", "glob_files", { pattern: "*", path: "." });
        }
        if (responseIndex >= 2 && responseIndex <= 11) {
          // A 1s hint keeps the ten-failure chain inside the test budget now
          // that a zero hint falls back to real backoff.
          return new Response(
            JSON.stringify({ error: { message: "route temporarily unavailable" } }),
            {
              status: 503,
              headers: {
                "content-type": "application/json",
                "retry-after": "1",
              },
            },
          );
        }
        if (responseIndex === 12) {
          if (hasEmptyStandaloneAssistant(queuedProvider.requests.at(-1)!.body)) {
            return new Response(
              JSON.stringify({
                error: {
                  message:
                    "Invalid request: the message with role 'assistant' must not be empty",
                },
              }),
              {
                status: 400,
                headers: { "content-type": "application/json" },
              },
            );
          }
          return fakeProviderFinalText(finalText);
        }
        return new Response("unexpected request", { status: 500 });
      }, {
      });
      provider = queuedProvider;

      session = await TmuxSession.create({
        cwd: workspace,
        width: 105,
        height: 32,
        minimumHistoryLines: 200,
        stderrPath,
        env: queuedProvider.env(home, { permission_mode: "auto" }),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("List the current directory, then summarize it.");
      // The ten 503s retry autonomously; the follow-up request happens on its
      // own with no pause and no slash command.
      await waitForCondition(
        () => queuedProvider.requests.length === 12,
        "autonomous recovery follow-up request",
      );

      const followUpBody = queuedProvider.requests[11]!.body;
      expect(hasEmptyStandaloneAssistant(followUpBody)).toBe(false);
      await session.waitForText(finalText, TIMEOUT);
      const followUp = parseChatRequest(followUpBody);
      const finalScrollback = await session.captureFullScrollback();

      expect(finalScrollback).not.toContain("recovery paused");
      expect(hasToolCall(followUp, "list_1")).toBe(true);
      expect(toolResultText(followUp, "list_1")).toBeDefined();
      expect(finalScrollback).toContain(finalText);
      expect(finalScrollback).not.toContain("HTTP 400");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "provider route recovery counts down and accepts slow response headers",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-route-recovery-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      const finalText = "TUI route recovery completed.";
      const queuedProvider = startFakeProvider([
        retryAfterUnavailable(4),
        async () => {
          await Bun.sleep(35_000);
          return fakeProviderFinalText(finalText);
        },
      ], {
      });
      provider = queuedProvider;

      session = await TmuxSession.create({
        cwd: workspace,
        width: 72,
        height: 24,
        minimumHistoryLines: 200,
        stderrPath,
        env: queuedProvider.env(home, { permission_mode: "auto" }),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Recover from provider route failure.");
      await session.waitForText("retrying request in 4s", TIMEOUT);
      await session.waitForText("retrying request in 3s", TIMEOUT);
      await session.waitForText("retrying request in 2s", TIMEOUT);
      await session.waitForText("retrying request in 1s", TIMEOUT);
      await waitForCondition(
        () => queuedProvider.requests.length === 2,
        "silent-head retry request",
      );
      // While the retry is in flight the countdown segment stays visible
      // (frozen at the elapsed wait) instead of vanishing; a disappearing
      // segment dragged right-aligned footer content around.
      await session.waitForPane(
        (pane) => pane.includes("retrying request in 4s"),
        TIMEOUT,
      );

      const inFlightPane = await session.capturePane();
      expect(inFlightPane).toContain("retrying request in 4s");
      expect(inFlightPane).not.toContain("attempt 2/");
      expect(inFlightPane).not.toContain("retrying request in 1s");

      await session.resizeWindow(32, 24);
      const narrowPane = await session.capturePane();
      expect(narrowPane).toContain("⚠ Provider unavailable");
      expect(narrowPane).toContain("retrying request");
      expect(narrowPane).not.toContain("attempt 2/");
      expect(narrowPane).not.toContain("▲");

      await session.resizeWindow(72, 24);
      const scrollback = await waitForScrollback(
        session,
        (candidate) => candidate.includes(finalText) && TURN_SUMMARY_WITH_TOKENS.test(candidate),
        "completed route recovery summary",
        TIMEOUT * 2,
      );

      expect(queuedProvider.requests.length).toBe(2);
      expect(scrollback).not.toContain("System");
      expect(scrollback).not.toContain("Attempt 1 failed. Retrying route.");
      expect(scrollback).not.toContain("✓ recovered");
      expect(scrollback).toMatch(TURN_SUMMARY_WITH_TOKENS);
      expect(scrollback).toContain(finalText);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "content filter ends the turn without retry or a recovery modal",
    async () => {
      const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
        "reirin-tui-route-content-filter-",
        [contentFilterResponse()],
      );

      await session!.sendText("Trigger content filter.");
      // A Chat Completions content_filter finish is a terminal ContentFiltered
      // failure, as `reirin ask` reports it (gateway-stream-lifecycle.test.ts,
      // "content filter does not retry or offer route recovery").
      await session!.waitForText("request failed: ContentFiltered", TIMEOUT);
      const pane = await session!.waitForStableComposer(TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedProvider.requests.length).toBe(1);
      expect(pane).not.toContain("What should reirin do?");
      expect(pane).not.toContain("Try again later");
      expect(pane).not.toContain("retrying");
      expect(scrollback).not.toContain("request failed: ModelError");
      expect(session!.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "reopened TUI attaches to a resident daemon's live response after terminal loss",
    async () => {
      const held: HoldState = { started: false, cancelled: false };
      const prompt = "Read before.txt, then report the result.";
      const finalText = "Resident response completed without a restart.";
      const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
        "reirin-tui-resident-reattach-",
        [
          fakeProviderToolCall("read_before_reattach", "read_file", { path: "before.txt" }),
          () => heldProviderResponse(held, [], [
            { type: "text-delta", id: "answer_1", delta: finalText },
            { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
          ]),
        ],
      );
      const thinkingSeconds = (pane: string): number | undefined => {
        const row = pane.split("\n").find((line) => line.includes("Thinking"));
        const clock = row?.match(/\b(\d+):(\d{2})\b/);
        return clock ? Number(clock[1]) * 60 + Number(clock[2]) : undefined;
      };
      writeFileSync(join(root!, "workspace", "before.txt"), "Completed read survives terminal loss.\n");
      await session!.sendText(prompt);
      await waitForCondition(() => held.started, "resident held response");
      const before = await session!.waitForPane((pane) => (thinkingSeconds(pane) ?? 0) >= 1, TIMEOUT);
      const elapsedBefore = thinkingSeconds(before)!;
      expect(queuedProvider.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session!.kill();
      session = null;
      expect(held.cancelled).toBe(false);
      const resumedStderr = join(root!, "reattached-stderr.log");
      session = await TmuxSession.create({
        cmd: `${REIRIN_BIN} --resume last`,
        cwd: join(root!, "workspace"),
        width: 100,
        height: 32,
        stderrPath: resumedStderr,
        env: queuedProvider.env(join(root!, "home"), { permission_mode: "auto" }),
      });
      await session.waitForComposer(TIMEOUT);
      const live = await session.waitForPane((pane) =>
        (thinkingSeconds(pane) ?? -1) > elapsedBefore, TIMEOUT,
      );
      expect(live).toContain("Thinking");
      expect(live).not.toContain("quit unexpectedly");
      expect(held.cancelled).toBe(false);
      expect(queuedProvider.requests).toHaveLength(2);
      held.release?.();
      await session.waitForText(finalText, TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("quit unexpectedly");
      expect(scrollback.split(prompt).length - 1).toBe(1);
      expect(scrollback.split("▸ Read 1 file").length - 1).toBe(1);
      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(queuedProvider.requests).toHaveLength(2);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  for (const outcome of ["finish", "cancel"] as const) {
    test(
      `reopened recovery shows progress before response text and can ${outcome}`,
      async () => {
        const interrupted: HoldState = { started: false, cancelled: false };
        const resumed: HoldState = { started: false, cancelled: false };
        const prompt = "Read before.txt, then report the result.";
        const finalText = "Reopened recovery completed once.";
        const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
          "reirin-tui-recovery-progress-",
          [
            fakeProviderToolCall("read_before_resume", "read_file", { path: "before.txt" }),
            () => heldProviderResponse(interrupted),
            () => heldProviderResponse(resumed, [], [
              { type: "text-delta", id: "answer_1", delta: finalText },
              { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
            ]),
          ],
        );
        writeFileSync(join(root!, "workspace", "before.txt"), "Completed read survives restart.\n");
        await session!.sendText(prompt);
        await waitForCondition(() => interrupted.started, "checkpointed response");
        // Kill only after the first tool has settled in the transcript, not
        // merely when the fake provider observes the following request.
        await session!.waitForPane(pane => pane.includes(prompt) && pane.includes("▸ Read 1 file"), TIMEOUT);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session!.kill();
        session = null;
        const home = join(root!, "home");
        await killTestDaemon(home);
        const resumedStderr = join(root!, "resumed-stderr.log");
        session = await TmuxSession.create({
          cmd: `${REIRIN_BIN} --resume last`,
          cwd: join(root!, "workspace"),
          width: 100,
          height: 32,
          stderrPath: resumedStderr,
          env: queuedProvider.env(join(root!, "home"), { permission_mode: "auto" }),
        });
        await session.waitForComposer(TIMEOUT);
        // The kill left the owner marker behind, so resume reports the
        // unclean exit and waits instead of restarting the turn on its own.
        await session.waitForText(/quit unexpectedly/, TIMEOUT);
        await Bun.sleep(1_000);
        expect(resumed.started).toBe(false);
        expect(queuedProvider.requests).toHaveLength(2);
        await session.sendText("continue");
        await waitForCondition(() => resumed.started, "admitted resumed response");
        await session.waitForText("Thinking", TIMEOUT);
        expect(queuedProvider.requests).toHaveLength(3);
        expect(await session.capturePane()).toContain("Thinking");

        if (outcome === "finish") {
          resumed.release?.();
          await session.waitForText(finalText, TIMEOUT);
        } else {
          await session.sendInterruptEscapePair(TIMEOUT);
          await session.waitForText("What can reirin do differently?", TIMEOUT);
        }
        await session.waitForStableComposer(TIMEOUT);
        const scrollback = await session.captureFullScrollback();
        expect(scrollback).toContain(prompt);
        expect(countOccurrences(scrollback, prompt)).toBe(1);
        expect(countOccurrences(scrollback, "▸ Read 1 file")).toBe(1);
        expect(scrollback.split(finalText).length - 1).toBe(outcome === "finish" ? 1 : 0);
        expect(queuedProvider.requests).toHaveLength(3);
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(resumedStderr, "utf8")).toBe("");
      },
      TIMEOUT * 2,
    );
  }

  test(
    "recovering tool lifecycle admits resumed tools on the same turn",
    async () => {
      const finalText = "Resumed tool lifecycle completed.";
      const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
        "reirin-tui-recovery-tool-lifecycle-",
        [
          fakeProviderToolCall("read_before_pause", "read_file", { path: "before.txt" }),
          ...Array.from({ length: 10 }, () => retryAfterUnavailable(1)),
          fakeProviderToolCall("read_after_pause", "read_file", { path: "after.txt" }),
          fakeProviderFinalText(finalText),
        ],
      );
      writeFileSync(join(root!, "workspace", "before.txt"), "before\n");
      writeFileSync(join(root!, "workspace", "after.txt"), "after\n");

      await session!.sendText("Read both fixture files across recovery.");
      // Exact-equality polling races the burst at the end of the retry chain
      // (requests 11-13 can land inside one poll interval), so wait for the
      // chain to pass the tenth failure instead.
      await waitForCondition(
        () => queuedProvider.requests.length >= 11,
        "autonomous retries after the confirmed tool",
      );
      await session!.waitForText(finalText, TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedProvider.requests).toHaveLength(13);
      // Both reads fold into one summary row of one uninterrupted tool group
      // now that the turn no longer pauses between them.
      expect(countOccurrences(scrollback, "▸ Read 2 files")).toBe(1);
      expect(scrollback).toContain(finalText);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "Escape during provider recovery backoff cancels without ModelError",
    async () => {
      // Three identical provider errors would now stop as a no-progress stall,
      // so the middle failure carries partial output to keep progress moving;
      // the Escape pair then lands inside the third failure's 2s backoff.
      const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
        "reirin-tui-recovery-backoff-cancel-",
        [
          providerErrorResponse("route failed once"),
          fakeProviderSse([
            { type: "text-delta", id: "answer_1", delta: "partial recovery output" },
            {
              type: "error",
              error: { code: "provider_error", message: "route failed twice" },
            },
            {
              type: "finish",
              finishReason: { unified: "error", raw: "provider_error" },
              usage: {
                inputTokens: { total: 1 },
                outputTokens: { total: 1 },
              },
            },
          ]),
          providerErrorResponse("route failed three times"),
          fakeProviderFinalText("must not send"),
        ],
      );

      await session!.sendText("Cancel during provider recovery backoff.");
      await session!.waitForText(
        "provider_error: route failed three times",
        TIMEOUT,
      );
      await session!.sendInterruptEscapePair(TIMEOUT);
      await session!.waitForText("What can reirin do differently?", TIMEOUT);
      await session!.waitForComposer(TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedProvider.requests).toHaveLength(3);
      expect(scrollback).toContain("What can reirin do differently?");
      expect(scrollback).not.toContain("system: cancelled");
      expect(scrollback).not.toContain("Cancelling");
      expect(scrollback).not.toContain("request failed: ModelError");
      expect(scrollback).not.toContain("must not send");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "autonomous recovery does not render checkpointed partial output twice",
    async () => {
      const partialText = "Partial output before EOF.";
      const finalText = "Recovered final output once.";
      const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
        "reirin-tui-recovery-partial-continue-",
        [
          partialEofResponse(partialText),
          ...Array.from({ length: 9 }, () => retryAfterUnavailable(1)),
          fakeProviderFinalText(finalText),
        ],
      );

      await session!.sendText("Recover the interrupted response without duplication.");
      // The interrupted stream and the nine 503s recover without a pause; the
      // eleventh request is the automatic continuation.
      await session!.waitForText(finalText, TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedProvider.requests).toHaveLength(11);
      expect(scrollback.split(partialText).length - 1).toBe(1);
      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(scrollback).toContain("Response interrupted. Restarting.");
      expect(scrollback).not.toContain("recovery paused");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "identical interrupted responses stall-stop and restore the prompt",
    async () => {
      const prompt = "Recover the stalled response.";
      const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
        "reirin-tui-recovery-stall-stop-",
        Array.from({ length: 3 }, () => () =>
          new Response("", {
            headers: { "content-type": "text/event-stream" },
          })),
      );

      await session!.sendText(prompt);
      // Three identical interruptions at the same progress point stop the turn
      // terminally instead of pausing for /continue.
      const scrollback = await waitForScrollback(
        session!,
        (value) => /kept failing at the same\s+point  stopped/.test(value),
        "no-progress stall stop",
      );
      expect(scrollback).toContain("Response ended early");
      expect(scrollback).not.toContain("recovery paused");
      expect(queuedProvider.requests).toHaveLength(3);
      await session!.waitForPane(
        (pane) => composerContains(pane, prompt),
        TIMEOUT,
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "stall stop keeps a draft typed during recovery instead of restoring the failed prompt",
    async () => {
      const prompt = "Recover the stalled response while I type.";
      const draft = "my unsent draft from the retry window";
      const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
        "reirin-tui-recovery-stall-keeps-draft-",
        Array.from({ length: 3 }, () => () =>
          new Response("", {
            headers: { "content-type": "text/event-stream" },
          })),
      );

      await session!.sendText(prompt);
      // Occupy the composer while the doomed turn is still retrying; the
      // stall-stop prompt restore must never clobber an in-progress draft.
      await session!.sendLiteral(draft);
      await waitForScrollback(
        session!,
        (value) => /kept failing at the same\s+point  stopped/.test(value),
        "no-progress stall stop",
      );
      expect(queuedProvider.requests).toHaveLength(3);
      // Give a wrongful restore a beat to clobber the draft before asserting.
      await Bun.sleep(500);
      // The transcript echo also starts with the composer glyph, so only the
      // LAST composer line is the live input buffer.
      const pane = await session!.capturePane();
      const composerLines = pane.split("\n").filter((line) => isComposerLine(line));
      const liveComposer = composerLines[composerLines.length - 1] ?? "";
      expect(liveComposer.includes(draft)).toBe(true);
      expect(liveComposer.includes(prompt)).toBe(false);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  for (const [label, prompt, errorResponse, finalText, visibleOnce] of [
    ["assistant output", "Fail after visible output.", providerErrorAfterTextResponse, "A complete replacement response.", "partial unsafe output"],
    ["streamed tool start", "Fail after tool start.", providerErrorAfterToolStartResponse, "Recovered after unstarted tool activity.", undefined],
  ] as const) {
    test(
      `provider error after ${label} regenerates without a recovery modal`,
      async () => {
        const { queuedProvider, stderrPath } = await launchRouteRecoveryTui(
          "reirin-tui-route-unsafe-",
          [errorResponse(), fakeProviderFinalText(finalText)],
        );

        await session!.sendText(prompt);
        // The replacement text can appear before the final inline repaint.
        const scrollback = await session!.waitForStableScrollback(
          value => value.includes(finalText) && hasEmptyComposer(value), TIMEOUT,
        );

        expect(queuedProvider.requests.length).toBe(2);
        if (visibleOnce !== undefined) expect(scrollback.split(visibleOnce).length - 1).toBe(1);
        expect(scrollback).toContain(finalText);
        expect(scrollback).not.toContain("What should reirin do?");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      },
      TIMEOUT,
    );
  }

  test(
    "unavailable read_tool_result renders and persists a failed result",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-read-tool-result-failure-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      const tracePath = join(root, "telemetry.jsonl");
      const expectedFailure =
        "read_tool_result failed for handle unknown-dogfood-handle: ResultHandleNotFound. No exact match exists in the active tool-result store; handles are session-scoped and must be copied exactly from the tool result preview.";
      const finalText = "Read tool result failure lifecycle completed.";
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      const queuedProvider = startFakeProvider([
        fakeProviderToolCall(
          "read_result_unknown_1",
          "read_tool_result",
          {
            handle: "unknown-dogfood-handle",
            start_byte: 1,
            byte_count: 64,
          },
        ),
        fakeProviderFinalText(finalText),
      ]);
      provider = queuedProvider;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        cmd: reirinCommand({ record: tapePath, recordInput: true, logLevel: "debug", telemetryLog: tracePath }),
        env: queuedProvider.env(home, { permission_mode: "auto" }),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Exercise the unavailable tool-result handle.");
      const pane = await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () => queuedProvider.requests.length === 2,
        "tool-result continuation request",
      );

      const sessionsRoot = join(home, ".reirin", "sessions");
      await waitForCondition(
        () =>
          existsSync(sessionsRoot) &&
          readdirSync(sessionsRoot).some((entry) =>
            existsSync(join(sessionsRoot, entry, "events.jsonl")),
          ),
        "session event log",
      );
      const sessionId = readdirSync(sessionsRoot).find((entry) =>
        existsSync(join(sessionsRoot, entry, "events.jsonl")),
      );
      if (!sessionId) throw new Error("session event log was not found");

      const readSavedSession = () =>
        execFileSync(REIRIN_BIN, ["session", "--id", sessionId, "--json"], {
          cwd: workspace,
          env: { ...inheritedEnv(), HOME: home },
          encoding: "utf8",
        });
      await waitForCondition(
        () => readSavedSession().includes('"status":"failure"'),
        "completed persisted tool failure",
      );

      const scrollback = await session.captureFullScrollback();
      const continuation = queuedProvider.requests[1]!.body;
      const savedSession = readSavedSession();

      expect(pane).toContain(finalText);
      expect(scrollback).toContain("▸ Read 1 file  ✗ 1 failed");
      await session.sendKeys("C-o");
      const detail = (await waitForFullTranscriptPage(session, rows => rows.includes("Failed tool result"))).join("\n");
      expect(detail).toContain("read_tool_result failed for handle unknown-dogfood-handle: ResultHandleNotFound.");
      expect(continuation).toContain(expectedFailure);
      expect(savedSession).toContain('"status":"failure"');
      expect(savedSession).toContain(expectedFailure);
      expect(existsSync(tapePath)).toBe(true);
      expect(existsSync(tracePath)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "typing during a streamed response leaves the native cursor visible",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-streaming-caret-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      const draft = "draft while stream is active";
      const stream = { started: false, cancelled: false };
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");

      const streamingProvider = startFakeProvider([
        () => heldProviderResponse(stream),
      ]);
      provider = streamingProvider;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        stderrPath,
        cmd: reirinCommand({ record: tapePath, recordInput: true }),
        env: streamingProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Start the streamed response.");
      await waitForCondition(() => stream.started, "stream start");
      await session.waitForText("Thinking", TIMEOUT);
      await session.sendLiteral(draft);
      const pane = await session.waitForText(draft, TIMEOUT);

      const draftFrames = stdoutFrames(tapePath).filter((frame) =>
        frame.payload.includes(Buffer.from(draft)),
      );
      const cursorVisibility = draftFrames.flatMap((frame) =>
        [...frame.payload.toString("binary").matchAll(/\x1b\[\?25([hl])/g)]
          .map((match) => match[1]!),
      );

      expect(pane).toContain("Thinking");
      expect(draftFrames).not.toHaveLength(0);
      expect(cursorVisibility.at(-1)).toBe("h");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "idle submitted prompt stays visible across a first-use context notice",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-idle-submit-order-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      const tracePath = join(root, "reirin-telemetry.jsonl");
      const framesRoot = join(root, "replay-frames");
      const submittedPrompt = "IDLE_SUBMIT_ORDER_SENTINEL";
      const newerDraft = "RAPID_SECOND_DRAFT_SENTINEL";
      const hold: HoldState = { started: false, cancelled: false };
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      writeFileSync(
        join(root, "outside-instructions.md"),
        "# Outside instructions\n",
      );
      symlinkSync("../outside-instructions.md", join(workspacePath, "AGENTS.md"));
      const workspace = realpathSync(workspacePath);

      const heldProvider = startFakeProvider([
        () => heldProviderResponse(hold),
      ]);
      provider = heldProvider;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 96,
        height: 28,
        stderrPath,
        cmd: reirinCommand({ record: tapePath, recordInput: true, logLevel: "debug", telemetryLog: tracePath, logScopes: "input,worker" }),
        env: heldProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendLiteral(submittedPrompt);
      const preEnterGrid = await session.capturePaneGrid();
      session.sendKeysImmediate(["Enter"]);
      session.sendLiteralImmediate(newerDraft);
      await waitForCondition(
        () => heldProvider.requests.length === 1 && hold.started,
        "held idle submitted prompt stream",
      );
      await session.waitForText("Thinking", TIMEOUT);
      await Bun.sleep(250);
      const thinkingGrid = await session.capturePaneGrid();
      const rowContaining = (grid: string[], needle: string) => {
        const row = grid.findIndex((line) => line.includes(needle));
        expect(row).toBeGreaterThanOrEqual(0);
        return row;
      };
      expect(rowContaining(thinkingGrid, submittedPrompt)).toBe(
        rowContaining(preEnterGrid, submittedPrompt),
      );
      expect(composerContains(thinkingGrid.join("\n"), newerDraft)).toBe(true);
      await session.sendKeys("C-c");
      expect(composerContains((await session.capturePaneGrid()).join("\n"), newerDraft)).toBe(false);
      expect(hold.cancelled).toBe(false);
      await session.sendKeys("C-c");
      const cancelledPane = await session.waitForText(
        "What can reirin do differently?",
        TIMEOUT,
      );

      execFileSync(REIRIN_BIN, ["replay", tapePath, "--frames-dir", framesRoot], {
        encoding: "utf8", env: inheritedEnv(),
      });
      assertFirstPostEnterOutputShowsSubmittedPrompt(tapePath, framesRoot, submittedPrompt);
      assertSubmittedPromptRowStaysStableAfterEnter(
        tapePath,
        framesRoot,
        submittedPrompt,
      );
      assertThinkingFramesShowSubmittedPrompt(framesRoot, submittedPrompt);
      const trace = readTelemetry(tracePath).logs;
      const frameCommitted = trace.findIndex(log => matchesLog(log, { scope: "input", event: "pending_prompt_frame_committed" }));
      const promptQueued = trace.findIndex(log => matchesLog(log, { scope: "worker", event: "prompt_enqueue" }));
      const workerBegin = trace.findIndex(log => matchesLog(log, { scope: "worker", event: "worker_begin" }));
      expect(frameCommitted).toBeGreaterThanOrEqual(0);
      expect(promptQueued).toBeGreaterThan(frameCommitted);
      expect(workerBegin).toBeGreaterThan(promptQueued);
      expect(composerContains(cancelledPane, newerDraft)).toBe(false);

      expect(hold.cancelled).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(tapePath)).toBe(true);
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "idle submitted prompt keeps its canonical row after a completed turn",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-idle-submit-multiturn-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      const framesRoot = join(root, "replay-frames");
      const seedPrompt = "MULTI_TURN_SEED_PROMPT";
      const seedReply = "MULTI_TURN_SEED_REPLY";
      const submittedPrompt = "MULTI_TURN_ROW_SENTINEL";
      const hold: HoldState = { started: false, cancelled: false };
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");

      const queuedProvider = startFakeProvider([
        fakeProviderFinalText(seedReply),
        () => heldProviderResponse(hold),
      ]);
      provider = queuedProvider;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        width: 96,
        height: 28,
        stderrPath,
        cmd: reirinCommand({ record: tapePath, recordInput: true }),
        env: queuedProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText(seedPrompt);
      await waitForScrollback(
        session,
        (value) => value.includes(seedReply) && TURN_SUMMARY_WITH_TOKENS.test(value),
        "completed seed turn before idle submission",
      );
      await session.waitForComposer(TIMEOUT);
      await session.sendLiteral(submittedPrompt);
      session.sendKeysImmediate(["Enter"]);
      await waitForCondition(
        () => queuedProvider.requests.length === 2 && hold.started,
        "held multi-turn submitted prompt stream",
      );
      await session.waitForText("Thinking", TIMEOUT);
      await Bun.sleep(250);
      await session.sendKeys("C-c");
      await session.waitForText("What can reirin do differently?", TIMEOUT);

      execFileSync(REIRIN_BIN, ["replay", tapePath, "--frames-dir", framesRoot], {
        encoding: "utf8", env: inheritedEnv(),
      });
      assertFirstPostEnterOutputShowsSubmittedPrompt(tapePath, framesRoot, submittedPrompt);
      assertSubmittedPromptRowStaysStableAfterEnter(
        tapePath,
        framesRoot,
        submittedPrompt,
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "visible assistant reply completes before boundary steering in scrollback",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-prompt-boundary-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      const tracePath = join(root, "telemetry.jsonl");
      const firstResponse: HoldState = { started: false, cancelled: false };
      const secondResponse = { started: false, cancelled: false };
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      const splitProvider = startFakeProvider([
        () =>
          heldProviderResponse(
            firstResponse,
            [{ type: "text-delta", id: "split_old", delta: `${SPLIT_OLD_RESPONSE}\n` }],
            [
              {
                type: "finish",
                finishReason: { unified: "stop", raw: "stop" },
                usage: {
                  inputTokens: { total: 3 },
                  outputTokens: { total: 5 },
                },
              },
            ],
          ),
        () => heldProviderResponse(secondResponse),
      ]);
      provider = splitProvider;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 34,
        minimumHistoryLines: 2_000,
        stderrPath,
        cmd: reirinCommand({ record: tapePath, recordInput: true, logLevel: "debug", telemetryLog: tracePath, logScopes: "agent,gateway,stream,worker,input,prompt" }),
        env: splitProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Return the first split fixture.");
      await waitForCondition(
        () => splitProvider.requests.length === 1 && firstResponse.started,
        "held first provider stream",
      );
      await session.waitForText("SPLIT_OLD_TAIL_FINAL", TIMEOUT);

      await session.sendLiteral(SPLIT_NEW_USER_PROMPT);
      await session.sendKeys("C-s");
      // Steering waits for the next model boundary: it is shown only as a
      // numbered queue row, never as a delivered user card, while the held
      // reply keeps streaming.
      const pendingPane = await session.waitForPane((pane) => pane.includes("Steering  1") &&
        pane.includes(`┋ 1. ${SPLIT_NEW_USER_PROMPT}`), TIMEOUT);
      expect(pendingPane).not.toContain(`│ ${SPLIT_NEW_USER_PROMPT}`);
      expect(pendingPane).toMatch(/Thinking|Answering/);
      const tapeFrames = readTapeFrames(tapePath);
      const steerIndex = findSubmissionAfterPrompt(tapeFrames, SPLIT_NEW_USER_PROMPT, "\x13");
      const firstOutput = tapeFrames.slice(steerIndex + 1).find((frame) => frame.kind === 1)!;
      expect(firstOutput).toBeDefined();
      const framesRoot = join(root, "steering-frames");
      execFileSync(REIRIN_BIN, ["replay", tapePath, "--frames-dir", framesRoot], { encoding: "utf8", env: inheritedEnv() });
      const firstGrid = readFileSync(
        join(framesRoot, "frames", `${String(firstOutput.index).padStart(4, "0")}.grid.txt`),
        "utf8",
      );
      const firstRows = firstGrid.split(/\r?\n/);
      const queuedRow = firstRows.findIndex((row) => row.includes(SPLIT_NEW_USER_PROMPT));
      const activityRow = firstRows.findIndex((row) => /Thinking|Answering/.test(row));
      expect(queuedRow).toBeGreaterThanOrEqual(0);
      expect(firstRows[queuedRow]).toContain(`┋ 1. ${SPLIT_NEW_USER_PROMPT}`);
      // Replay grids frame every row with `|` borders.
      expect(firstRows[queuedRow - 1]!.replace(/^\|/, "").replace(/\|$/, "").trim()).toBe("Steering  1");
      expect(activityRow).toBeGreaterThanOrEqual(0);
      expect(activityRow).toBeLessThan(queuedRow);
      expect(splitProvider.requests).toHaveLength(1);
      expect(firstResponse.cancelled).toBe(false);
      firstResponse.release!();
      await waitForCondition(
        () => splitProvider.requests.length === 2 && secondResponse.started,
        "boundary steering provider stream after the full reply",
      );
      expect(firstResponse.cancelled).toBe(false);
      const handoffScrollback = await waitForEscapedScrollback(
        session,
        (candidate) => {
          const promptIndex = candidate.lastIndexOf(SPLIT_NEW_USER_PROMPT);
          return promptIndex >= 0 && candidate.lastIndexOf("Thinking") > promptIndex;
        },
        "thinking activity after the steering user row",
        3_000,
      );
      expect(handoffScrollback.lastIndexOf("Thinking")).toBeGreaterThan(
        handoffScrollback.lastIndexOf(SPLIT_NEW_USER_PROMPT),
      );

      const rawScrollback = await waitForEscapedScrollback(
        session,
        (candidate) => {
          const promptIndex = candidate.lastIndexOf(SPLIT_NEW_USER_PROMPT);
          if (promptIndex < 0) return false;
          const finalTailIndex = candidate.lastIndexOf("SPLIT_OLD_TAIL_FINAL");
          return finalTailIndex >= 0 && finalTailIndex < promptIndex;
        },
        "old assistant final tail before the next user prompt",
        SPLIT_BOUNDARY_WAIT_TIMEOUT,
      );
      const scrollback = await session.captureFullScrollback();
      const promptIndex = rawScrollback.lastIndexOf(SPLIT_NEW_USER_PROMPT);
      expect(promptIndex).toBeGreaterThanOrEqual(0);

      const finalTailIndex = rawScrollback.lastIndexOf("SPLIT_OLD_TAIL_FINAL");
      expect(finalTailIndex).toBeGreaterThanOrEqual(0);
      expect(finalTailIndex).toBeLessThan(promptIndex);
      expect(countOccurrences(rawScrollback, SPLIT_NEW_USER_PROMPT)).toBe(1);

      // The next request of the same turn carries the uncut reply, then the
      // wrapped steering.
      const steeredMessages = parseChatRequest(splitProvider.requests[1]!.body).messages;
      const oldReplyIndex = steeredMessages.findIndex((message) => message.role === "assistant" &&
        chatContentText(message.content).includes("SPLIT_OLD_TAIL_FINAL"));
      expect(oldReplyIndex).toBeGreaterThanOrEqual(0);
      expect(chatContentText(steeredMessages[oldReplyIndex]!.content)).toContain("SPLIT_OLD_HEAD");
      const steeringIndex = steeredMessages.findIndex((message) => message.role === "user" &&
        chatContentText(message.content).includes("<user_steering>") &&
        chatContentText(message.content).includes(SPLIT_NEW_USER_PROMPT));
      expect(steeringIndex).toBeGreaterThan(oldReplyIndex);
      expect(splitProvider.requests[1]!.body).not.toContain("<turn_aborted>");
      expect(scrollback).toContain("SPLIT_OLD_TAIL_FINAL");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(tapePath)).toBe(true);
      expect(existsSync(tracePath)).toBe(true);
      expect(
        execFileSync(REIRIN_BIN, ["replay", tapePath, "--json"], {
          encoding: "utf8", env: inheritedEnv(),
        }),
      ).not.toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    SPLIT_BOUNDARY_TEST_TIMEOUT,
  );

  test(
    "multiline steering survives retained history recovery after tool completion",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-retained-history-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "telemetry.jsonl");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      const startPath = join(workspace, "started");
      const releasePath = join(workspace, "release");
      const effectPath = join(workspace, "effect");
      const finalText = "RETAINED_HISTORY_COMPLETE";
      const interimText = "RETAINED_INTERIM_REPLY";
      const lines = [
        "RETAINED_FIRST adjust the header",
        "RETAINED_MIDDLE remove the footer",
        "RETAINED_LAST keep the labels concise",
      ];
      const steering = lines.join("\n");
      const finalHold: HoldState = { started: false, cancelled: false };
      const requestHold: HoldState = { started: false, cancelled: false };
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      writeFileSync(
        join(workspace, "check.sh"),
        "printf started > started\nwhile [ ! -f release ]; do sleep 0.05; done\nprintf once >> effect\n",
      );
      let requestCount = 0;
      const recoveryProvider = startDynamicFakeProvider((body) => {
        requestCount++;
        if (body.includes("RETAINED_FIRST")) {
          return heldProviderResponse(finalHold, [], [
            { type: "text-delta", id: "recovery_done", delta: finalText },
            { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
          ]);
        }
        if (requestCount === 1) {
          return fakeProviderSse([
            {
              type: "text-delta",
              id: "recovery_history",
              delta: Array.from(
                { length: 6_000 },
                (_, index) => "History row " + index + ": previous implementation work.",
              ).join("\n"),
            },
            {
              type: "tool-call",
              toolCallId: "retained_command",
              toolName: "shell",
              input: { command: "sh check.sh", profile: "clean", yield_time_ms: 1_000 },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        // The continuation after the yielded tool streams until the test
        // releases it; steering queued meanwhile must not cut it.
        return heldProviderResponse(requestHold, [], [
          { type: "text-delta", id: "recovery_interim", delta: interimText },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);
      });
      provider = recoveryProvider;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 103,
        height: 26,
        minimumHistoryLines: 10_000,
        stderrPath,
        cmd: reirinCommand({ record: tapePath, recordInput: true, logLevel: "debug", telemetryLog: tracePath, logScopes: "agent,worker,input,tool,scroll,frame_schedule" }),
        env: recoveryProvider.env(home),
      });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Run the prepared check.");
        await waitForPath(startPath);
        for (let index = 0; index < lines.length; index++) {
          if (index > 0) await session.sendKeys("M-Enter");
          for (const character of lines[index]!) {
            session.sendLiteralImmediate(character);
            await Bun.sleep(3);
          }
        }
        await session.waitForText("▸ Ran 1 command", TIMEOUT);
        await waitForCondition(() => requestHold.started, "held continuation after the yielded tool");
        session.sendKeysImmediate(["C-s"]);
        await session.waitForPane((pane) => pane.includes("Steering  1") &&
          pane.includes(`┋ 1. ${lines[0]}`), TIMEOUT);
        expect(requestHold.cancelled).toBe(false);
        expect(finalHold.started).toBe(false);
        requestHold.release!();
        await waitForCondition(() => finalHold.started, "accepted steering response");
        expect(requestHold.cancelled).toBe(false);
        await waitForCondition(
          () => {
            const trace = readTelemetry(tracePath).logs;
            const consumed = trace.findIndex(log => matchesLog(log, { scope: "worker", event: "prompt_steering_consumed" }));
            return consumed >= 0 && findLog(trace.slice(consumed), { bodyIncludes: "body_disposition=retain_committed" }) !== undefined;
          },
          "retained frame after steering adoption",
        );
        writeFileSync(releasePath, "go");
        await waitForPath(effectPath);
        finalHold.release?.();
        await session.waitForText(finalText, TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        const scrollback = await session.captureFullScrollback();
        for (const line of lines) expect(countOccurrences(scrollback, line)).toBe(1);
        expect(scrollback).toContain("History row 5999");
        expect(readFileSync(effectPath, "utf8")).toBe("once");
        const continued = recoveryProvider.requests.filter((request) => request.body.includes("RETAINED_FIRST"));
        expect(continued).toHaveLength(1);
        const prompt = contentText(parseChatRequest(continued[0]!.body).messages);
        expect(prompt).toContain(steering);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(execFileSync(REIRIN_BIN, ["replay", tapePath, "--frames"], { encoding: "utf8", env: inheritedEnv(), maxBuffer: 64 * 1024 * 1024 })).toContain(finalText);
        expect(session.isPaneAlive()).toBe(true);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      } finally {
        writeFileSync(releasePath, "go");
        finalHold.release?.();
      }
    },
    TIMEOUT * 2,
  );

  test(
    "steering waits across streamed tool handoff before authoritative start",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-steering-tool-handoff-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      const tapePath = join(root, "session.reirintape");
      const toolHandoff: HoldState = { started: false, cancelled: false };
      const toolOutput = "TOOL_HANDOFF_EXECUTED";
      const steering = "Respond exactly TOOL_HANDOFF_STEERING_COMPLETE.";
      const finalText = "TOOL_HANDOFF_STEERING_COMPLETE";
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      const handoffProvider = startFakeProvider([
        () => heldProviderResponse(
          toolHandoff,
          [
            { type: "tool-input-start", id: "handoff_tool", toolName: "shell" },
            { type: "text-start", id: "handoff_text" },
            {
              type: "text-delta",
              id: "handoff_text",
              delta: "Preparing the tool handoff.",
            },
          ],
          [
            {
              type: "tool-input-delta",
              id: "handoff_tool",
              delta: JSON.stringify({
                yield_time_ms: 30_000,
                timeout_ms: 30_000,
                command: `printf ${toolOutput}`,
              }),
            },
            {
              type: "finish",
              finishReason: { unified: "tool-calls", raw: "tool-calls" },
              usage: {
                inputTokens: { total: 11 },
                outputTokens: { total: 17 },
              },
            },
          ],
        ),
        fakeProviderFinalText(finalText),
      ]);
      provider = handoffProvider;

      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 34,
        minimumHistoryLines: 500,
        stderrPath,
        cmd: reirinCommand({ record: tapePath, recordInput: true, logLevel: "debug", telemetryLog: tracePath, logScopes: "agent,worker,input,tool,interrupt" }),
        env: handoffProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the streamed tool handoff fixture.");
      await waitForCondition(
        () => handoffProvider.requests.length === 1 && toolHandoff.started,
        "held tool handoff response",
      );
      await session.waitForText("Answering", TIMEOUT);

      await session.sendLiteral(steering);
      await session.sendKeys("C-s");
      const pendingPane = await session.waitForPane((pane) => pane.includes("Steering  1") &&
        pane.includes(`┋ 1. ${steering}`), TIMEOUT);
      expect(toolHandoff.cancelled).toBe(false);
      expect(pendingPane).not.toContain("Esc to steer now");
      expect(handoffProvider.requests).toHaveLength(1);

      toolHandoff.release?.();
      await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () => handoffProvider.requests.length === 2,
        "steering request after tool handoff",
      );

      const continuedBody = handoffProvider.requests[1]!.body;
      expect(continuedBody.indexOf(toolOutput)).toBeGreaterThanOrEqual(0);
      expect(continuedBody.indexOf(steering)).toBeGreaterThan(
        continuedBody.indexOf(toolOutput),
      );
      expect(continuedBody).toContain("<user_steering>");
      expect(await session.captureFullScrollback()).not.toContain("Cancelled");
      expect(findLog(readTelemetry(tracePath).logs, { scope: "worker", event: "prompt_steering_consumed" })).toBeDefined();
      const replay = execFileSync(REIRIN_BIN, ["replay", tapePath, "--frames"], {
        encoding: "utf8", env: inheritedEnv(),
      });
      expect(replay).toContain(finalText);
      expect(replay).not.toContain("Cancelled");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "Ctrl+S keeps pending steering visible through narrow resize",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-cooperative-steering-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "telemetry.jsonl");
      const stderrPath = join(root, "stderr.log");
      const releasePath = join(workspace, ".release-steering-tool");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const command =
        `while [ ! -f ${JSON.stringify(releasePath)} ]; do sleep 0.05; done; ` +
        "printf COOPERATIVE_TOOL_DONE";
      const firstSteering = "FIRST_BEGIN what is this\nLockfile failed policy check\nHIDDEN_STEERING_TAIL keep the entire message";
      const secondSteering = "SECOND_BEGIN keep the answer concise while preserving its result SECOND_END";
      const thirdSteering = "THIRD_BEGIN mention the completed command before the conclusion THIRD_END";
      const finalText = "COOPERATIVE_STEERING_COMPLETE";
      const steeringProvider = startFakeProvider([
        fakeProviderToolCall("cooperative_steering_tool", "shell", {
          yield_time_ms: 30_000,
          timeout_ms: 600_000,
          command,
        }),
        fakeProviderFinalText(finalText),
      ]);
      provider = steeringProvider;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        cmd: reirinCommand({ logLevel: "debug", telemetryLog: tracePath, logScopes: "agent,worker,input,tool,interrupt" }),
        env: steeringProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the cooperative steering fixture.");
      await session.waitForText("Running while", TIMEOUT);
      await session.pasteText(firstSteering);
      await session.sendKeys("C-s");
      await session.sendLiteral(secondSteering);
      await session.sendKeys("C-s");
      await session.sendLiteral(thirdSteering);
      await session.sendKeys("C-s");
      const pendingPane = await session.waitForPane((pane) => pane.includes("Steering  3") &&
        pane.includes(`┋ 3. ${thirdSteering}`), TIMEOUT);
      expect(pendingPane).toContain("┋ 1. FIRST_BEGIN what is this");
      expect(pendingPane).toContain("┋    Lockfile failed policy check…");
      expect(pendingPane).not.toContain("HIDDEN_STEERING_TAIL");
      expect(pendingPane).not.toContain("\\x0a");
      expect(pendingPane).toContain(`┋ 2. ${secondSteering}`);
      expect(pendingPane.indexOf("Steering  3")).toBeLessThan(pendingPane.indexOf("FIRST_BEGIN"));
      expect(pendingPane.indexOf("FIRST_BEGIN")).toBeLessThan(
        pendingPane.indexOf(secondSteering),
      );
      expect(pendingPane.indexOf(secondSteering)).toBeLessThan(
        pendingPane.indexOf(thirdSteering),
      );
      expect(pendingPane).not.toContain("Esc to steer now");
      const pendingLines = pendingPane.split("\n");
      const pendingComposer = lastIndexWhere(pendingLines, isComposerLine);
      const pendingSteering = lastIndexWhere(pendingLines, (line) =>
        line.trimStart().startsWith("┋ ")
      );
      expect(pendingComposer - pendingSteering).toBe(2);
      expect(pendingLines[pendingSteering + 1]!.trim()).toBe("");
      expect(pendingPane).not.toContain("Waiting for tool");
      expect(pendingPane).not.toContain("pending message");
      expect(pendingPane).not.toContain("queued 1");
      expect(steeringProvider.requests).toHaveLength(1);

      // One header row joins the six message rows; the height keeps room for
      // all of them so the narrow width, not the height, is under test.
      await session.resizeWindow(60, 18);
      const narrowPane = await session.waitForPane((pane) => pane.includes("Steering  3") &&
        pane.includes("THIRD_END") && pane.includes("FIRST_BEGIN"), TIMEOUT);
      for (const marker of [
        "FIRST_BEGIN",
        "Lockfile failed policy check…",
        "SECOND_BEGIN",
        "SECOND_END",
        "THIRD_BEGIN",
        "THIRD_END",
      ]) {
        expect(narrowPane).toContain(marker);
      }
      expect(narrowPane).not.toContain("Esc to steer now");
      const narrowLines = narrowPane.split("\n");
      expect(
        narrowLines.filter((line) => line.trimStart().startsWith("┋ ")),
      ).toHaveLength(6);
      const narrowHeader = narrowLines.findIndex((line) => line.trim() === "Steering  3");
      expect(narrowLines[narrowHeader + 1]).toContain("┋ 1. FIRST_BEGIN");
      const narrowComposer = lastIndexWhere(narrowLines, isComposerLine);
      const narrowSteering = lastIndexWhere(narrowLines, (line) =>
        line.trimStart().startsWith("┋ ")
      );
      expect(narrowComposer - narrowSteering).toBe(2);
      expect(narrowLines[narrowSteering + 1]!.trim()).toBe("");
      expect(narrowPane).not.toContain("queued message");
      await session.resizeWindow(120, 40);

      writeFileSync(releasePath, "release\n");
      await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () => steeringProvider.requests.length === 2,
        "cooperative steering request",
      );

      const continuedBody = steeringProvider.requests[1]!.body;
      const trace = readTelemetry(tracePath).logs;
      expect(continuedBody.indexOf("COOPERATIVE_TOOL_DONE")).toBeGreaterThanOrEqual(0);
      expect(continuedBody.indexOf(JSON.stringify(firstSteering).slice(1, -1))).toBeGreaterThan(
        continuedBody.indexOf("COOPERATIVE_TOOL_DONE"),
      );
      expect(continuedBody.indexOf(secondSteering)).toBeGreaterThan(
        continuedBody.indexOf(JSON.stringify(firstSteering).slice(1, -1)),
      );
      expect(continuedBody.indexOf(thirdSteering)).toBeGreaterThan(
        continuedBody.indexOf(secondSteering),
      );
      expect(continuedBody).toContain("live user update");
      expect(findLog(trace, { event: "prompt_steering_consumed" })).toBeDefined();
      const fullScrollback = await session.captureFullScrollback();
      expect(fullScrollback).toContain("HIDDEN_STEERING_TAIL");
      expect(fullScrollback).not.toContain("\\x0a");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "rich steering waits for the running tool and hands off without queue UI",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-rich-steering-tool-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "telemetry.jsonl");
      const stderrPath = join(root, "stderr.log");
      const releasePath = join(workspace, ".release-rich-steering-tool");
      const imagePath = join(workspace, "steering-image.png");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      copyFileSync(join(REPO_ROOT, "tests/e2e/fixtures/favicon.png"), imagePath);
      const expectedImageData = readFileSync(imagePath).toString("base64");
      const command =
        `while [ ! -f ${JSON.stringify(releasePath)} ]; do sleep 0.05; done; ` +
        "printf RICH_STEERING_TOOL_DONE";
      const steering = "Use the attached image after this command finishes.";
      const finalText = "RICH_STEERING_HANDOFF_COMPLETE";
      const steeringProvider = startFakeProvider([
        fakeProviderToolCall("rich_steering_tool", "shell", {
          yield_time_ms: 30_000,
          timeout_ms: 600_000,
          command,
        }),
        fakeProviderFinalText(finalText),
      ], {
        models: [{ id: MODEL, supports_vision: true }],
      });
      provider = steeringProvider;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        cmd: reirinCommand({ logLevel: "debug", telemetryLog: tracePath, logScopes: "agent,worker,input,tool,interrupt" }),
        env: steeringProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the rich steering tool fixture.");
      await session.waitForText("Running while", TIMEOUT);
      await session.sendText(`/image ${imagePath}`);
      await session.waitForText("attached image: steering-image.png", TIMEOUT);
      await session.sendLiteral(steering);
      await session.sendKeys("C-s");
      const pendingPane = await session.waitForPane((pane) => pane.includes("Steering  1") &&
        pane.includes("┋ 1. ") && pane.includes(steering), TIMEOUT);
      expect(pendingPane).not.toContain("Esc to steer now");
      expect(steeringProvider.requests).toHaveLength(1);

      writeFileSync(releasePath, "release\n");
      await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () => steeringProvider.requests.length === 2,
        "rich steering handoff request",
      );

      const continuedBody = steeringProvider.requests[1]!.body;
      const continuedUser = parseChatRequest(continuedBody).messages.filter((message) =>
        message.role === "user"
      ).at(-1);
      expect(continuedUser).toBeDefined();
      expect(Array.isArray(continuedUser!.content)).toBe(true);
      const continuedParts = continuedUser!.content as Array<Record<string, unknown>>;
      expect(continuedParts.filter((part) => part.type === "image_url")).toEqual([{
        type: "image_url",
        image_url: { url: `data:image/png;base64,${expectedImageData}` },
      }]);
      expect(continuedBody).toContain("RICH_STEERING_TOOL_DONE");
      expect(continuedBody).toContain("<user_steering>");
      expect(continuedBody).toContain(steering);
      // An interrupted turn keeps its closing note whatever prompt follows it,
      // and the steering follows that note.
      expect(continuedBody.indexOf("RICH_STEERING_TOOL_DONE")).toBeLessThan(
        continuedBody.indexOf("<turn_aborted>"),
      );
      expect(continuedBody.indexOf("<turn_aborted>")).toBeLessThan(continuedBody.indexOf(steering));
      const trace = readTelemetry(tracePath).logs;
      expect(findLog(trace, { bodyIncludes: "outcome_kind=steering_handoff" })).toBeDefined();
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "Escape interrupts a running tool and restores pending steering to the composer",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-immediate-steering-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "telemetry.jsonl");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const steering = "Apply IMMEDIATE_STEERING_SENTINEL now.";
      const finalText = "IMMEDIATE_STEERING_COMPLETE";
      const steeringProvider = startFakeProvider([
        fakeProviderToolCall("immediate_steering_tool", "shell", {
          yield_time_ms: 30_000,
          timeout_ms: 600_000,
          command: "sleep 30",
        }),
        fakeProviderFinalText(finalText),
      ]);
      provider = steeringProvider;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        cmd: reirinCommand({ logLevel: "debug", telemetryLog: tracePath, logScopes: "agent,worker,input,tool,interrupt,history" }),
        env: steeringProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the immediate steering fixture.");
      await session.waitForText("Running sleep 30", TIMEOUT);
      await session.sendLiteral(steering);
      await session.sendKeys("C-s");
      await session.waitForPane((pane) => pane.includes("Steering  1") && pane.includes(`┋ 1. ${steering}`), TIMEOUT);
      expect(steeringProvider.requests).toHaveLength(1);

      // Esc takes the queued steering back into the composer before the
      // cancel, so the interrupted turn has nothing left to continue with.
      await session.sendInterruptEscapePair(TIMEOUT);
      await waitForCondition(
        () => findLog(readTelemetry(tracePath).logs, { bodyIncludes: "outcome_kind=interrupted" }) !== undefined,
        "interrupted tool turn",
      );
      const restoredPane = await session.waitForPane((pane) => composerContains(pane, steering) &&
        !pane.includes("Steering  "), TIMEOUT);
      expect(restoredPane).not.toContain(`┋ 1. ${steering}`);
      expect(steeringProvider.requests).toHaveLength(1);

      await session.sendKeys("Enter");
      await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () => steeringProvider.requests.length === 2,
        "restored steering submitted as the next prompt",
      );

      const continuedBody = steeringProvider.requests[1]!.body;
      const trace = readTelemetry(tracePath).logs;
      expect(continuedBody).toContain("Run the immediate steering fixture.");
      expect(continuedBody).toContain(steering);
      expect(continuedBody).not.toContain("<user_steering>");
      expect(findLog(trace, { bodyIncludes: "outcome_kind=interrupted" })).toBeDefined();
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "rich steering waits for tool-free generation to finish, then hands off",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-queued-order-")));
      const home = join(root, "home");
      const launchAncestor = join(home, "projects");
      const workspacePath = join(launchAncestor, "workspace");
      const tracePath = join(root, "telemetry.jsonl");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);
      const nested = join(workspace, "assets", "nested");
      const sibling = join(workspace, "sibling");
      mkdirSync(nested, { recursive: true });
      mkdirSync(sibling, { recursive: true });
      const imagePath = join(nested, "steering-snapshot.png");
      copyFileSync(
        join(REPO_ROOT, "tests/e2e/fixtures/favicon.png"),
        imagePath,
      );
      const image = realpathSync(imagePath);
      const expectedImageData = readFileSync(image).toString("base64");
      const oldGlobalRule = "STEERING_SNAPSHOT_OLD_GLOBAL_RULE";
      const oldAncestorRule = "STEERING_SNAPSHOT_OLD_ANCESTOR_RULE";
      const oldRootRule = "STEERING_SNAPSHOT_OLD_ROOT_RULE";
      const oldNestedRule = "STEERING_SNAPSHOT_OLD_NESTED_RULE";
      const oldSiblingRule = "STEERING_SNAPSHOT_OLD_SIBLING_MUST_BE_ABSENT";
      const newGlobalRule = "STEERING_SNAPSHOT_NEW_GLOBAL_MUST_BE_ABSENT";
      const newAncestorRule = "STEERING_SNAPSHOT_NEW_ANCESTOR_MUST_BE_ABSENT";
      const newRootRule = "STEERING_SNAPSHOT_NEW_ROOT_MUST_BE_ABSENT";
      const newNestedRule = "STEERING_SNAPSHOT_NEW_NESTED_MUST_BE_ABSENT";
      const newSiblingRule = "STEERING_SNAPSHOT_NEW_SIBLING_MUST_BE_ABSENT";
      writeFileSync(join(home, ".reirin", "AGENTS.md"), `${oldGlobalRule}\n`);
      writeFileSync(join(launchAncestor, "AGENTS.md"), `${oldAncestorRule}\n`);
      writeFileSync(join(workspace, "AGENTS.md"), `${oldRootRule}\n`);
      writeFileSync(join(nested, "AGENTS.md"), `${oldNestedRule}\n`);
      writeFileSync(join(sibling, "AGENTS.md"), `${oldSiblingRule}\n`);
      const hold: HoldState = { started: false, cancelled: false };
      const activeBefore = "ACTIVE_ASSISTANT_BEFORE_STEERING_SENTINEL\n";
      const activeAfter = "ACTIVE_ASSISTANT_RELEASED_TAIL_SENTINEL\n";
      const steeringPrompt = "RICH_STEERING_CANONICAL_ORDER_SENTINEL";
      const steeringDone = "RICH_STEERING_CANONICAL_ORDER_DONE";
      const steeringProvider = startFakeProvider(
        [
          () => splitHeldTextResponse(hold, activeBefore, activeAfter),
          fakeProviderFinalText(steeringDone),
        ],
        {
          models: [{ id: MODEL, supports_vision: true }],
        },
      );
      provider = steeringProvider;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        minimumHistoryLines: 2_000,
        cmd: reirinCommand({ record: tapePath, recordInput: true, logLevel: "debug", telemetryLog: tracePath, logScopes: "agent,gateway,stream,worker,input,prompt" }),
        env: steeringProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Hold the active turn open.");
      await waitForCondition(
        () => steeringProvider.requests.length === 1 && hold.started,
        "held active provider request",
      );
      await session.waitForText("Answering", TIMEOUT);

      await session.sendText(`/image ${image}`);
      await session.waitForText("attached image: steering-snapshot.png", TIMEOUT);
      await session.sendLiteral(steeringPrompt);
      await session.sendKeys("C-s");

      writeFileSync(join(home, ".reirin", "AGENTS.md"), `${newGlobalRule}\n`);
      writeFileSync(join(launchAncestor, "AGENTS.md"), `${newAncestorRule}\n`);
      writeFileSync(join(workspace, "AGENTS.md"), `${newRootRule}\n`);
      writeFileSync(join(nested, "AGENTS.md"), `${newNestedRule}\n`);
      writeFileSync(join(sibling, "AGENTS.md"), `${newSiblingRule}\n`);

      // Rich steering cannot join the turn, but it no longer cuts the
      // stream: it waits as a queue row until the reply ends in full.
      await session.waitForPane((pane) => pane.includes("Steering  1") && pane.includes(steeringPrompt), TIMEOUT);
      expect(steeringProvider.requests).toHaveLength(1);
      expect(hold.cancelled).toBe(false);
      hold.release!();
      await session.waitForText(steeringDone, TIMEOUT);
      await waitForCondition(
        () => steeringProvider.requests.length === 2,
        "rich steering request",
      );

      const steeringBody = steeringProvider.requests[1]!.body;
      // Scoped rules for the image's directory follow as a host note, so
      // the steering message is the last user message carrying parts.
      const steeringUser = parseChatRequest(steeringBody).messages.filter((message) =>
        message.role === "user" && Array.isArray(message.content)
      ).at(-1);
      expect(steeringUser).toBeDefined();
      const steeringParts = steeringUser!.content as Array<Record<string, unknown>>;
      expect(steeringParts.filter((part) => part.type === "image_url")).toEqual([{
        type: "image_url",
        image_url: { url: `data:image/png;base64,${expectedImageData}` },
      }]);
      expect(steeringBody).toContain("<user_steering>");
      expect(hold.cancelled).toBe(false);
      // The held reply completed in full, so no interruption note precedes
      // the handed-off steering.
      expect(steeringBody).not.toContain("<turn_aborted>");
      expect(steeringBody.indexOf(activeAfter.trim())).toBeGreaterThan(steeringBody.indexOf(activeBefore.trim()));
      expect(steeringBody.indexOf(activeAfter.trim())).toBeLessThan(steeringBody.indexOf("<user_steering>"));
      expect(countOccurrences(steeringBody, oldGlobalRule)).toBe(1);
      expect(countOccurrences(steeringBody, oldAncestorRule)).toBe(1);
      expect(countOccurrences(steeringBody, oldRootRule)).toBe(1);
      expect(countOccurrences(steeringBody, oldNestedRule)).toBe(1);
      expect(steeringBody.indexOf(oldGlobalRule)).toBeLessThan(
        steeringBody.indexOf(oldAncestorRule),
      );
      expect(steeringBody.indexOf(oldAncestorRule)).toBeLessThan(
        steeringBody.indexOf(oldRootRule),
      );
      expect(steeringBody.indexOf(oldRootRule)).toBeLessThan(
        steeringBody.indexOf(oldNestedRule),
      );
      expect(steeringBody).not.toContain(oldSiblingRule);
      expect(steeringBody).not.toContain(newGlobalRule);
      expect(steeringBody).not.toContain(newAncestorRule);
      expect(steeringBody).not.toContain(newRootRule);
      expect(steeringBody).not.toContain(newNestedRule);
      expect(steeringBody).not.toContain(newSiblingRule);

      const finalScrollback = await session.captureFullScrollbackEscapes();
      const steeringPromptIndex = finalScrollback.indexOf(steeringPrompt);
      const steeringDoneIndex = finalScrollback.indexOf(steeringDone);
      expect(finalScrollback).toContain(activeBefore.trim());
      expect(finalScrollback).toContain(activeAfter.trim());
      expect(steeringPromptIndex).toBeGreaterThan(finalScrollback.indexOf(activeAfter.trim()));
      expect(steeringDoneIndex).toBeGreaterThan(steeringPromptIndex);
      expect(countOccurrences(finalScrollback, steeringPrompt)).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(tapePath)).toBe(true);
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "active /permissions preserves a held post-tool turn and next prompt",
    async () => {
      const artifacts = createArtifactRoot();
      const home = join(artifacts, "home");
      const workspacePath = join(artifacts, "workspace");
      const stderrPath = join(artifacts, "stderr.log");
      const readFilename = "ACTIVE_PERMISSION_READ_SENTINEL.txt";
      const toolMarker = "▸ Read 1 file";
      const permissionMarker = "Mode auto";
      const activeBefore = "ACTIVE_PERMISSION_BEFORE_SENTINEL\n";
      const activeAfter = "ACTIVE_PERMISSION_AFTER_SENTINEL\n";
      const followupPrompt = "ACTIVE_PERMISSION_FOLLOWUP_PROMPT_SENTINEL";
      const followupResponse = "ACTIVE_PERMISSION_FOLLOWUP_RESPONSE_SENTINEL";
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      writeFileSync(join(workspacePath, readFilename), "active permission fixture\n");
      const workspace = realpathSync(workspacePath);
      const hold: HoldState = { started: false, cancelled: false };
      const heldProvider = startFakeProvider([
        fakeProviderToolCall(
          "active_permission_read",
          "read_file",
          { path: readFilename },
        ),
        () => splitHeldTextResponse(hold, activeBefore, activeAfter),
        fakeProviderFinalText(followupResponse),
      ]);
      provider = heldProvider;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: heldProvider.env(home, { permission_mode: "auto" }),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Exercise the active permissions fixture.");
      await waitForCondition(
        () => heldProvider.requests.length === 2 && hold.started,
        "held post-tool continuation",
      );

      await session.sendText("/permissions");
      await waitForEscapedScrollback(
        session,
        (candidate) => {
          const visible = normalizedPaneText(candidate);
          return heldProvider.requests.length === 2 &&
            hold.started &&
            visible.includes(toolMarker) &&
            visible.includes(permissionMarker) &&
            visible.includes("Answering");
        },
        "local permissions output during held post-tool continuation",
      );
      expect(heldProvider.requests).toHaveLength(2);
      expect(hold.cancelled).toBe(false);

      hold.release?.();
      await session.waitForPane(
        (pane) =>
          pane.includes(activeBefore.trim()) &&
          pane.includes(activeAfter.trim()) &&
          !pane.includes("Answering"),
        TIMEOUT,
      );
      expect(heldProvider.requests).toHaveLength(2);

      await session.sendText(followupPrompt);
      await waitForCondition(
        () => heldProvider.requests.length === 3,
        "follow-up provider request",
      );
      await session.waitForText(followupResponse, TIMEOUT);
      await session.waitForPane(
        (pane) => pane.includes(followupResponse) && !pane.includes("Answering"),
        TIMEOUT,
      );

      const followupContext = JSON.stringify(parseChatRequest(heldProvider.requests[2]!.body).messages);
      expect(followupContext).toContain(readFilename);
      expect(followupContext).toContain(activeBefore.trim());
      expect(followupContext).toContain(activeAfter.trim());
      expect(followupContext).toContain(followupPrompt);
      expect(heldProvider.requests).toHaveLength(3);
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "second Ctrl+C exits after active stream cancellation",
    async () => {
      const artifacts = createArtifactRoot();
      const home = join(artifacts, "home");
      const workspace = join(artifacts, "workspace");
      const stderrPath = join(artifacts, "stderr.log");
      const tracePath = join(artifacts, "telemetry.jsonl");
      const tapePath = join(artifacts, "session.reirintape");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");

      const hold: HoldState = { started: false, cancelled: false };
      const heldProvider = startFakeProvider([
        () => heldProviderResponse(hold),
      ]);
      provider = heldProvider;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        remainOnExit: true,
        stderrPath,
        width: 120,
        height: 40,
        cmd: reirinCommand({ record: tapePath, recordInput: true, logLevel: "debug", telemetryLog: tracePath, logScopes: "gateway,app,input,interrupt,worker,sse" }),
        env: heldProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText(
        "Write a slow long response in 120 numbered short lines. Start immediately and do not use tools.",
      );
      await waitForCondition(
        () => heldProvider.requests.length === 1 && hold.started,
        "held active stream",
      );
      await session.waitForText("Thinking", TIMEOUT);

      await session.sendKeys("C-c");
      const afterFirst = await session.waitForText(
        "What can reirin do differently?",
        TIMEOUT,
      );
      await waitForCondition(() => hold.cancelled, "stream cancellation");
      expect(afterFirst).toContain("■ Cancelled");
      expect(afterFirst).not.toContain("system: cancelled");
      expect(afterFirst).not.toContain("Cancelling");
      expect(session.isPaneAlive()).toBe(true);

      const scrollbackAfterFirst = await session.captureFullScrollbackEscapes();
      expect(
        countOccurrences(scrollbackAfterFirst, "What can reirin do differently?"),
      ).toBe(1);

      await session.sendKeys("C-c");
      await waitForCondition(
        () => !session!.isPaneAlive(),
        "pane exit after second Ctrl+C",
        3_000,
      );

      const scrollback = await session.captureFullScrollback();
      const trace = readTelemetry(tracePath).logs;
      expect(scrollback).toContain("What can reirin do differently?");
      expect(
        countOccurrences(scrollback, "What can reirin do differently?"),
      ).toBe(1);
      expect(scrollback).not.toContain("system: cancelled");
      expect(scrollback).not.toContain("Cancelling");
      expect(trace.filter(log => matchesLog(log, { scope: "interrupt", event: "cancel_requested", bodyIncludes: "source=input_active_stream" }))).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(tapePath)).toBe(true);
      expect(
        execFileSync(REIRIN_BIN, ["replay", tapePath, "--json"], {
          encoding: "utf8", env: inheritedEnv(),
        }),
      ).not.toBe("");
    },
    TIMEOUT,
  );

  test(
    "Ctrl+C exit hint disarms for history recall, bare Escape, and idle expiry",
    async () => {
      const artifacts = createArtifactRoot();
      const home = join(artifacts, "home");
      const workspace = join(artifacts, "workspace");
      const stderrPath = join(artifacts, "stderr.log");
      const tracePath = join(artifacts, "telemetry.jsonl");
      const tapePath = join(artifacts, "session.reirintape");
      const prompt = "Recall CTRL_C_EXIT_HISTORY_SENTINEL exactly.";
      const finalText = "CTRL_C_EXIT_HISTORY_DONE";
      const exitHint = "press ctrl+c again to exit";
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        '{"prompt_history":{"enabled":true}}',
      );

      const fakeProvider = startFakeProvider([
        fakeProviderFinalText(finalText),
      ]);
      provider = fakeProvider;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        remainOnExit: true,
        stderrPath,
        width: 120,
        height: 40,
        cmd: reirinCommand({ record: tapePath, recordInput: true, logLevel: "debug", telemetryLog: tracePath, logScopes: "agent,gateway,stream,worker,input,prompt" }),
        env: fakeProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText(prompt);
      await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () =>
          existsSync(tracePath) &&
          findLog(readTelemetry(tracePath).logs, { scope: "agent", event: "prompt_finish" }) !== undefined,
        "completed prompt before Ctrl+C history recall",
      );

      await session.sendKeys("C-c");
      await session.waitForText(exitHint, TIMEOUT);
      await session.sendKeys("Up");
      const recalledPane = await session.waitForPane(
        (pane) => countOccurrences(pane, prompt) >= 2 && !pane.includes(exitHint),
        TIMEOUT,
      );
      expect(countOccurrences(recalledPane, prompt)).toBeGreaterThanOrEqual(2);
      expect(session.isPaneAlive()).toBe(true);

      await session.sendKeys("C-c");
      const rearmedPane = await session.waitForPane(
        (pane) =>
          countOccurrences(pane, prompt) === 1 &&
          pane.split("\n").some(isEmptyComposerLine) &&
          pane.includes(exitHint),
        TIMEOUT,
      );
      expect(rearmedPane).toContain(exitHint);
      expect(session.isPaneAlive()).toBe(true);

      await session.waitForPane(
        (pane) => !pane.includes(exitHint),
        5_000,
      );
      expect(session.isPaneAlive()).toBe(true);

      await session.sendKeys("C-c");
      await session.waitForText(exitHint, TIMEOUT);
      expect(session.isPaneAlive()).toBe(true);

      const semanticDisarm = { scope: "input", event: "ctrl_c_exit_disarmed", bodyIncludes: "reason=semantic_action" };
      const semanticDisarmsBeforeEscape = readTelemetry(tracePath).logs.filter(log => matchesLog(log, semanticDisarm)).length;
      await session.sendKeys("Escape");
      await waitForCondition(
        () =>
          readTelemetry(tracePath).logs.filter(log => matchesLog(log, semanticDisarm)).length === semanticDisarmsBeforeEscape + 1,
        "bare Escape semantic disarm",
        1_000,
      );
      await session.waitForPane((pane) => !pane.includes(exitHint), 1_000);
      expect(session.isPaneAlive()).toBe(true);

      await session.sendKeys("C-c");
      await session.waitForText(exitHint, TIMEOUT);
      expect(session.isPaneAlive()).toBe(true);

      const trace = readTelemetry(tracePath).logs;
      expect(findLog(trace, semanticDisarm)).toBeDefined();
      expect(findLog(trace, { event: "ctrl_c_exit_disarmed", bodyIncludes: "reason=timeout" })).toBeDefined();

      await session.sendKeys("C-c");
      await waitForCondition(
        () => !session!.isPaneAlive(),
        "pane exit after valid second Ctrl+C",
        3_000,
      );

      expect(fakeProvider.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(tapePath)).toBe(true);
      expect(
        execFileSync(REIRIN_BIN, ["replay", tapePath, "--json"], {
          encoding: "utf8", env: inheritedEnv(),
        }),
      ).not.toBe("");
    },
    TIMEOUT,
  );

  test(
    "canonical interleaved tool streams preserve ordering and lifecycle identity",
    async () => {
      const stage = lifecycleStage();
      const observed = await runCanonicalLifecycleFixture(stage);
      const normalizedPane = normalizedPaneText(observed.pane);

      expect(observed.fixtureSha256).toBe(CANONICAL_A_B_SHA256);
      expect(observed.wrapperAliveAtCapture).toBe(true);
      expect(observed.childAliveAtCapture).toBe(false);
      expect(observed.wrapperStatus).toBe(0);
      expect(observed.sttyAfter).toBe(observed.sttyBefore);

      if (stage === "baseline-silent" || stage === "fatal-reported") {
        expect(observed.childStatus).toBe(1);
        expect(observed.requestCount).toBe(1);
        expect(countTraceEvent(observed.trace, "before_tool_execution")).toBe(0);
        expect(findLog(observed.trace, { bodyIncludes: "LifecycleReconciliationCollision" })).toBeDefined();
        expect(observed.pane).toContain("● Reading");
        expect(observed.pane).toContain(`Searching ${CANONICAL_GREP_PATTERN}`);
        expect(normalizedPane).not.toContain(CANONICAL_PRE_TOOL_TEXT);
        expect(observed.stderr).toBe(
          stage === "baseline-silent"
            ? ""
            : "reirin: LifecycleReconciliationCollision\n",
        );
        return;
      }

      expect(observed.reachedFinal).toBe(true);
      expect(observed.helpVisible).toBe(true);
      expect(observed.childStatus).toBe(0);
      expect(observed.requestCount).toBe(2);
      expect(observed.requestCountAfterHelp).toBe(2);
      expect(observed.stderr).toBe("");
      expect(findLog(observed.trace, { bodyIncludes: "LifecycleReconciliationCollision" })).toBeUndefined();
      if (stage === "corrected") {
        expect(
          countOccurrences(normalizedPane, CANONICAL_PRE_TOOL_TEXT),
        ).toBe(1);
        expect(normalizedPane.indexOf(CANONICAL_PRE_TOOL_TEXT)).toBeLessThan(
          normalizedPane.indexOf("▸ Read 1 file, searched 1 time"),
        );
      }
      // The read and the search settle in one batch and fold to one row.
      expect(
        countOccurrences(normalizedPane, "▸ Read 1 file, searched 1 time"),
      ).toBe(1);
      expect(countOccurrences(normalizedPane, CANONICAL_FINAL_TEXT)).toBe(1);

      const results = namedToolResults(observed.parsedRequests[1]!).sort((a, b) =>
        a.toolCallId.localeCompare(b.toolCallId)
      );
      expect(results.map(({ toolCallId, toolName }) => ({ toolCallId, toolName }))).toEqual([
        { toolCallId: "grep_b", toolName: "grep_files" },
        { toolCallId: "read_a", toolName: "read_file" },
      ]);
      expect(results[0]!.content).toContain(CANONICAL_GREP_PATTERN);
      expect(results[1]!.content).toContain("alpha fixture");
      expect(countTraceEvent(observed.trace, "before_tool_execution", "read_a"))
        .toBe(1);
      expect(countTraceEvent(observed.trace, "before_tool_execution", "grep_b"))
        .toBe(1);
      for (
        const sentinel of [
          "REIRIN_MODEL_TEXT_SENTINEL",
          "REIRIN_FINAL_RESPONSE_SENTINEL",
          "REIRIN_PATH_SENTINEL",
          "REIRIN_PATTERN_SENTINEL",
        ]
      ) {
        expect(observed.trace.some(log => log.body.includes(sentinel))).toBe(false);
      }
    },
    60_000,
  );

  test(
    "parallel read lifecycle updates preserve current grouped scrollback",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-status-scrollback-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const pre_tool_lines = Array.from(
        { length: 10 },
        (_, index) => `SCROLL_PRE_${String(index + 1).padStart(2, "0")}`,
      );
      const final_text = "SCROLLBACK_FINAL_SENTINEL";
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        JSON.stringify({}),
      );
      writeFileSync(join(workspace, "one.txt"), "first fixture\n");
      writeFileSync(join(workspace, "two.txt"), "second fixture\n");

      const scrollback_provider = startFakeProvider([
        fakeProviderSse([
          { type: "text-start", id: "scrollback_text" },
          {
            type: "text-delta",
            id: "scrollback_text",
            delta: `${pre_tool_lines.slice(0, 5).join("\n")}\n`,
          },
          {
            type: "text-delta",
            id: "scrollback_text",
            delta: `${pre_tool_lines.slice(5).join("\n")}\n`,
          },
          { type: "text-end", id: "scrollback_text" },
          {
            type: "tool-call",
            toolCallId: "scrollback_read_one",
            toolName: "read_file",
            input: { path: "one.txt" },
          },
          {
            type: "tool-call",
            toolCallId: "scrollback_read_two",
            toolName: "read_file",
            input: { path: "two.txt" },
          },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          },
        ]),
        fakeProviderFinalText(final_text),
      ]);
      provider = scrollback_provider;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 64,
        height: 16,
        minimumHistoryLines: 200,
        stderrPath,
        env: scrollback_provider.env(home, { permission_mode: "auto" }),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Read both fixtures.");
      await session.waitForText(final_text, TIMEOUT);
      // Both settled reads fold to one summary row.
      const scrollback = await session.waitForStableScrollback(
        (text) => text.includes("▸ Read 2 files"),
        TIMEOUT,
      );

      let previous_index = -1;
      for (const line of pre_tool_lines) {
        expect(countOccurrences(scrollback, line)).toBe(1);
        const line_index = scrollback.indexOf(line);
        expect(line_index).toBeGreaterThan(previous_index);
        previous_index = line_index;
      }
      expect(countOccurrences(scrollback, "▸ Read 2 files")).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "launch-row release preserves complete history during a large table append",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-launch-history-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "launch-history.reirintape");
      const prefillMarkers = Array.from(
        { length: 5_000 },
        (_, index) =>
          `PREFILL_HISTORY_ROW_${String(index + 1).padStart(4, "0")}`,
      );
      const tableMarkers = Array.from(
        { length: 27 },
        (_, index) => `TABLE_HISTORY_ROW_${String(index + 1).padStart(2, "0")}`,
      );
      const intro = "TABLE_HISTORY_INTRO";
      const tail = "TABLE_HISTORY_TAIL";
      const response = [
        intro,
        "",
        "| Document | Author |",
        "| --- | --- |",
        ...tableMarkers.map((marker) => `| ${marker}.md | Walter |`),
        "",
        tail,
      ].join("\n");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      mkdirSync(join(workspace, "docs"), { recursive: true });
      for (let index = 1; index <= 27; index += 1) {
        writeFileSync(
          join(workspace, "docs", `source-${String(index).padStart(2, "0")}.md`),
          `source row ${index}\n`,
        );
      }
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        JSON.stringify({
          sandbox: "none",
          permission_mode: "full-access",
          permission: {},
        }),
      );
      writeFileSync(stderrPath, "");

      const tableProvider = startFakeProvider([
        fakeProviderSerializedToolCall(
          "launch-history-list",
          "glob_files",
          JSON.stringify({ pattern: "*", path: "." }),
          "I'll inspect the docs and determine their authorship.",
        ),
        fakeProviderSerializedToolCall(
          "launch-history-command",
          "shell",
          JSON.stringify({
            yield_time_ms: 30_000,
            timeout_ms: 600_000,
            command:
              "for i in $(seq -w 1 27); do printf 'docs/source-%s.md\\tWalter (1)\\n' \"$i\"; done",
          }),
        ),
        fakeProviderFinalText(response),
      ]);
      provider = tableProvider;
      const launchScript = [
        `i=1; while [ "$i" -le ${prefillMarkers.length} ]; do printf "PREFILL_HISTORY_ROW_%04d\\n" "$i"; i=$((i + 1)); done`,
        `exec ${reirinCommand({ record: tapePath, recordInput: true })}`,
      ].join("; ");
      session = await TmuxSession.create({
        cmd: `/bin/sh -c ${shellQuote(launchScript)}`,
        cwd: workspace,
        width: 210,
        height: 60,
        minimumHistoryLines: 10_000,
        stderrPath,
        env: tableProvider.env(home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Render the launch-history table.");
      await session.waitForText(tail, TIMEOUT);
      await session.waitForPane(hasEmptyComposer, TIMEOUT);
      await Bun.sleep(100);

      const scrollback = await session.captureFullScrollback();
      const escapedScrollback = await session.captureFullScrollbackEscapes();
      let previousIndex = -1;
      for (const marker of [...prefillMarkers, intro, ...tableMarkers, tail]) {
        expect(countOccurrences(scrollback, marker)).toBe(1);
        const index = scrollback.indexOf(marker);
        expect(index).toBeGreaterThan(previousIndex);
        previousIndex = index;
      }
      const introIndex = scrollback.indexOf(intro);
      const firstTableIndex = scrollback.indexOf(tableMarkers[0]!);
      expect(scrollback.slice(introIndex, firstTableIndex)).not.toMatch(
        /^[•⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏] (?:Thinking|Answering|Running|Writing code)\b/m,
      );
      expect(escapedScrollback).toContain(prefillMarkers[0]!);
      expect(escapedScrollback).toContain(tableMarkers.at(-1)!);
      expect(existsSync(tapePath)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "dynamic MCP approval shows exact arguments and preserves deny once and session scope",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-mcp-approval-")));
      const dynamicToolName = "mcp_fixture_echo";
      const argumentSentinel = "FXC194_ARGUMENT_SENTINEL";
      const secondArgumentSentinel = "FXC194_SECOND_ARGUMENT_SENTINEL";
      for (const decision of ["deny", "allow", "session"] as const) {
        const runRoot = join(root, decision);
        const home = join(runRoot, "home");
        const workspace = join(runRoot, "workspace");
        const stderrPath = join(runRoot, "stderr.log");
        mkdirSync(join(home, ".reirin"), { recursive: true });
        mkdirSync(workspace, { recursive: true });
        writeFileSync(
          join(home, ".reirin", "settings.json"),
          JSON.stringify({}),
        );
        const fixture = writeDelayedMcpFixture(runRoot, home, 0);
        const finalText = `FXC194_${decision.toUpperCase()}_COMPLETE`;
        const mcpProvider = startFakeProvider([
          fakeProviderSse([
            {
              type: "tool-call",
              toolCallId: `select_approval_mcp_${decision}`,
              toolName: "mcp_select_tool",
              input: { name: dynamicToolName },
            },
            {
              type: "finish",
              finishReason: { unified: "tool-calls", raw: "tool-calls" },
            },
          ]),
          fakeProviderSse([
            {
              type: "tool-call",
              toolCallId: `call_approval_mcp_${decision}`,
              toolName: dynamicToolName,
              input: { text: argumentSentinel },
            },
            {
              type: "finish",
              finishReason: { unified: "tool-calls", raw: "tool-calls" },
            },
          ]),
          ...(decision === "session"
            ? [fakeProviderSse([
              {
                type: "tool-call",
                toolCallId: "call_approval_mcp_session_second",
                toolName: dynamicToolName,
                input: { text: secondArgumentSentinel },
              },
              {
                type: "finish",
                finishReason: { unified: "tool-calls", raw: "tool-calls" },
              },
            ])]
            : []),
          fakeProviderFinalText(finalText),
        ]);
        provider = mcpProvider;

        try {
          session = await TmuxSession.create({
            cwd: workspace,
            width: 100,
            height: 28,
            stderrPath,
            env: mcpProvider.env(home, { permission_mode: "ask" }),
          });

          await session.waitForComposer(TIMEOUT);
          await session.sendText("Run the MCP fixture with the exact sentinel.");
          const approval = await session.waitForText(
            "Allow this MCP tool call?",
            TIMEOUT,
          );
          expect(approval).toContain("MCP tool");
          expect(approval).toContain("Arguments for this request");
          expect(approval).toContain("1. Yes");
          expect(approval).toContain("Yes, and don't ask again for this MCP tool");
          expect(approval).toContain("3. No");
          expect(approval).toContain(dynamicToolName);
          expect(approval).toContain(`{"text":"${argumentSentinel}"}`);
          expect(existsSync(fixture.callStartedPath)).toBe(false);

          await session.sendLiteralText(
            decision === "deny" ? "3" : decision === "session" ? "2" : "1",
          );
          await session.waitForText(finalText, TIMEOUT);
          if (decision === "deny") {
            expect(existsSync(fixture.callStartedPath)).toBe(false);
          } else {
            const calls = readDelayedMcpCalls(fixture.callStartedPath);
            expect(calls).toHaveLength(decision === "session" ? 2 : 1);
            expect(calls[0]?.arguments).toEqual({ text: argumentSentinel });
            if (decision === "session") {
              expect(calls[1]?.arguments).toEqual({ text: secondArgumentSentinel });
            }
          }
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          await session?.kill();
          session = null;
          mcpProvider.stop();
          provider = null;
        }
      }
    },
    90_000,
  );

  test(
    "instruction refresh resumes the command without a failed compact summary",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-instruction-refresh-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const nested = join(workspace, "nested");
      const markerPath = join(nested, "executions.log");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      const prompt = "Read nested/AGENTS.md and record one execution in nested/executions.log.";
      const instruction = "NESTED_INSTRUCTION_REFRESH_SENTINEL";
      const command = "cat AGENTS.md && printf 'executed\\n' >> executions.log";
      const finalText = "INSTRUCTION_REFRESH_FINAL";
      const nextFinalText = "INSTRUCTION_REFRESH_NEXT_TURN_FINAL";
      const currentInstruction = "NESTED_CURRENT_INSTRUCTION_SENTINEL";
      const refreshLabel = "Reading project instructions before continuing:";
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(nested, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      writeFileSync(join(nested, "AGENTS.md"), `${instruction}\n`);

      let executedBeforeRetry: boolean | undefined;
      let executionAtFinal: string | undefined;
      const refreshProvider = startFakeProvider([
        fakeShellRun("before_instruction_refresh", command, { cwd: nested }),
        () => {
          executedBeforeRetry = existsSync(markerPath);
          return fakeShellRun("after_instruction_refresh", command, { cwd: nested });
        },
        () => {
          executionAtFinal = existsSync(markerPath)
            ? readFileSync(markerPath, "utf8")
            : undefined;
          return fakeProviderFinalText(finalText);
        },
        fakeShellRun("retained_scope_next_turn", command, { cwd: nested }),
        fakeProviderFinalText(nextFinalText),
      ]);
      provider = refreshProvider;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 40,
        stderrPath,
        cmd: reirinCommand({ record: tapePath }),
        env: refreshProvider.env(home, { permission_mode: "auto" }),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText(prompt);
      await session.waitForText(finalText, TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const compact = await waitForScrollback(session, text => text.includes("▸ Ran 2 commands"), "committed compact command summary");
      const escapes = await session.captureFullScrollbackEscapes();

      expect(refreshProvider.requests).toHaveLength(3);
      expect(refreshProvider.requests[0]!.body).not.toContain(instruction);
      expect(refreshProvider.requests[1]!.body).toContain(instruction);
      expect(refreshProvider.requests[1]!.body).toContain(
        "Scoped project instructions were added before execution.",
      );
      expect(executedBeforeRetry).toBe(false);
      expect(executionAtFinal).toBe("executed\n");
      expect(readFileSync(markerPath, "utf8")).toBe("executed\n");
      expect(compact).toContain("▸ Ran 2 commands");
      await session.sendKeys("C-o");
      const expected = [refreshLabel, `Ran ${command}`];
      const pages = await readFullTranscriptPages(session, pages =>
        expected.every(text => pages.some(page => page.includes(text))), "the instruction refresh and successful command");
      // PageDown can overlap rows. Check counts on each viewport, not their concatenation.
      for (const text of expected) {
        expect(Math.max(...pages.map(page => countOccurrences(page, text)))).toBe(1);
      }
      await session.sendKeys("Escape");
      await session.waitForPane(pane => !isFullTranscriptOpen(pane) && hasEmptyComposer(pane), TIMEOUT);
      expect(hasEmptyComposer(await session.capturePane())).toBe(true);
      for (const output of [compact, escapes]) {
        expect(output).not.toMatch(/command not run|project instructions changed|\bfailed\b/i);
      }

      writeFileSync(join(nested, "AGENTS.md"), `${currentInstruction}\n`);
      await session.sendText("Run that same command once more.");
      await session.waitForText(nextFinalText, TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      expect(refreshProvider.requests).toHaveLength(5);
      // An edited AGENTS.md arrives as a host note after the existing history;
      // system messages stay fixed for the session.
      const nextMessages = parseChatRequest(refreshProvider.requests[3]!.body).messages;
      const nextSystem = nextMessages
        .filter((message) => message.role === "system")
        .map((message) => contentText(message.content)).join("\n");
      expect(nextSystem).not.toContain(currentInstruction);
      const refreshNote = nextMessages
        .map((message) => contentText(message.content))
        .filter((text) => text.includes("<system-reminder>") && text.includes(currentInstruction));
      expect(refreshNote).toHaveLength(1);
      expect(refreshNote[0]).not.toContain(instruction);
      expect(readFileSync(markerPath, "utf8")).toBe("executed\nexecuted\n");
      const nextCompact = await session.captureFullScrollback();
      expect(countOccurrences(nextCompact, "▸ Ran 2 commands")).toBe(1);
      expect(countOccurrences(nextCompact, "▸ Ran 1 command")).toBe(1);
      expect(hasEmptyComposer(await session.capturePane())).toBe(true);
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const recorded = Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload))
        .toString("utf8");
      expect(recorded).toContain(refreshLabel);
      expect(recorded).not.toMatch(/command not run|project instructions changed/i);
      const replay = execFileSync(REIRIN_BIN, ["replay", tapePath], { encoding: "utf8", env: inheritedEnv() });
      expect(replay).toContain(finalText);
    },
    TIMEOUT,
  );

  test(
    "current compact view keeps unsupported tool failures visible with supported calls",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-unsupported-tool-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const resumedStderrPath = join(root, "resumed-stderr.log");
      const tracePath = join(root, "reirin-telemetry.jsonl");
      const tapePath = join(root, "session.reirintape");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        JSON.stringify({}),
      );

      const unsupportedCallId = "unsupported_compat_call";
      const unsupportedToolName = "mcp__filesystem__read_text_file";
      const supportedCallId = "supported_after_unknown";
      const supportedCommand = "printf SUPPORTED_AFTER_UNKNOWN";
      const finalText = "UNSUPPORTED_TOOL_PROBE_FINAL";
      const unsupportedProvider = startFakeProvider([
        fakeProviderSse([
          {
            type: "tool-call",
            toolCallId: unsupportedCallId,
            toolName: unsupportedToolName,
            input: { path: "README.md" },
          },
          {
            type: "tool-call",
            toolCallId: supportedCallId,
            toolName: "shell",
            input: { yield_time_ms: 30_000, timeout_ms: 600_000, command: supportedCommand },
          },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          },
        ]),
        fakeProviderFinalText(finalText),
      ]);
      provider = unsupportedProvider;

      const providerEnv = unsupportedProvider.env(home, { permission_mode: "auto" });
      const logging = { logLevel: "debug", telemetryLog: tracePath, logScopes: "tool" };
      session = await TmuxSession.create({
        cwd: workspace,
        width: 100,
        height: 30,
        stderrPath,
        cmd: reirinCommand({ ...logging, record: tapePath }),
        env: providerEnv,
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the supported call after the unknown call.");
      await session.waitForText(finalText, TIMEOUT);
      // The batch shows its failure count inline; Ctrl+O identifies each call.
      const summaryRow = "▸ Ran 2 commands  ✗ 1 failed";
      await session.waitForComposer(TIMEOUT);
      const compact = await session.captureFullScrollback();
      expect(countOccurrences(compact, summaryRow)).toBe(1);
      expect(compact).not.toContain(`Running ${unsupportedToolName}`);

      await session.resizeWindow(72, 24);
      const resized = await session.waitForText(summaryRow, TIMEOUT);
      expect(countOccurrences(resized, summaryRow)).toBe(1);

      const header = "▸ 2 tool calls  2 commands  ✗ 1 failed";
      await session.sendKeys("C-o");
      const full = await session.waitForPane(
        (pane) => isFullTranscriptOpen(pane) && pane.includes(`  ├ Failed ${unsupportedToolName}`),
        TIMEOUT,
      );
      expect(full).toContain(header);
      expect(full).toContain(`  ├ Failed ${unsupportedToolName}`);
      expect(full).toContain(`  └ Ran ${supportedCommand}`);
      expect(countOccurrences(full, `Failed ${unsupportedToolName}`)).toBe(1);
      expect(countOccurrences(full, `Ran ${supportedCommand}`)).toBe(1);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) => !isFullTranscriptOpen(pane) && pane.includes(summaryRow),
        TIMEOUT,
      );
      expect(unsupportedProvider.requests).toHaveLength(2);
      expect(
        countOccurrences(
          unsupportedProvider.requests[1].body,
          `Unsupported tool: ${unsupportedToolName}`,
        ),
      ).toBe(1);
      const trace = readTelemetry(tracePath).logs;
      const unsupportedResult = findLog(trace, { scope: "tool", event: "execution_result", bodyIncludes: [`call_id=${unsupportedCallId} `, `name=${unsupportedToolName} `, "result_kind=unsupported"] });
      expect(unsupportedResult).toBeDefined();
      expect(unsupportedResult!.attrs).toMatchObject({ "reirin.turn_id": 1, "reirin.step_id": 1 });
      expect(findLog(trace, { scope: "tool", event: "execution_start", bodyIncludes: `call_id=${unsupportedCallId} ` })).toBeUndefined();
      const supportedStart = findLog(trace, { scope: "tool", event: "execution_start", bodyIncludes: [`call_id=${supportedCallId} `, "name=shell"] });
      expect(supportedStart).toBeDefined();
      expect(supportedStart!.attrs).toMatchObject({ "reirin.turn_id": 1, "reirin.step_id": 1 });
      expect(existsSync(tapePath)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      await session.kill();
      session = null;

      session = await TmuxSession.create({
        cmd: reirinCommand(logging, ["--resume", "last"]),
        cwd: workspace,
        width: 100,
        height: 30,
        stderrPath: resumedStderrPath,
        env: providerEnv,
      });
      await session.waitForText(finalText, TIMEOUT);
      const resumed = await session.capturePane();
      expect(countOccurrences(resumed, summaryRow)).toBe(1);
      await session.sendKeys("C-o");
      const resumedDetail = (await waitForFullTranscriptPage(session, rows =>
        rows.includes(`  ├ Failed ${unsupportedToolName}`))).join("\n");
      expect(countOccurrences(resumedDetail, `Failed ${unsupportedToolName}`)).toBe(1);
      expect(countOccurrences(resumedDetail, `Ran ${supportedCommand}`)).toBe(1);
      expect(unsupportedProvider.requests).toHaveLength(2);
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "completed and cancelled subagents reject messages while snapshot descendants start fresh lives",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-child-completion-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const marker = "CHILD_MEMORY_" + crypto.randomUUID();
      const hold: HoldState = { started: false, cancelled: false };
      const stages = ["SEED", "CANCEL", "NEXT", "AGAIN"] as const;
      type Reply = { ok: boolean; pending?: boolean; result: string | null; error_code: string | null; child_id?: string; work_id?: string };
      const childRequests = new Map<string, number>();
      const receipts = new Map<string, Reply>();
      const outcomes = new Map<string, Reply>();
      const terminalNames: Record<string, string> = { CANCEL: "reviewer", NEXT: "reviewer-cancel", AGAIN: "reviewer-next" };
      const childNames: Record<string, string> = { SEED: "reviewer", CANCEL: "reviewer-cancel", NEXT: "reviewer-next", AGAIN: "reviewer-again" };
      const rejectedStages = new Set<string>();
      const routeErrors: string[] = [];
      // Each child signals when its request arrives and, except the cancelled
      // one, answers only after the root has asked to wait for it.
      const childStarted = new Map<string, () => void>();
      const started = new Map(stages.map((stage) => [stage as string, new Promise<void>((resolve) => childStarted.set(stage, resolve))]));
      const childRelease = new Map<string, () => void>();
      const released = new Map(stages.map((stage) => [stage as string, new Promise<void>((resolve) => childRelease.set(stage, resolve))]));
      const childProvider = startDynamicFakeProvider(async (body) => {
        try {
          const request = parseChatRequest(body);
          const user = latestUserText(request);
          const stage = user.match(/HANDOFF_(SEED|CANCEL|NEXT|AGAIN)/)?.[1];
          if (!stage) throw new Error("missing handoff request stage");
          if (user.startsWith("CHILD_HANDOFF_")) {
            childRequests.set(stage, (childRequests.get(stage) ?? 0) + 1);
            if (stage !== "SEED") expect(body).toContain(marker);
            childStarted.get(stage)!();
            if (stage === "CANCEL") return heldProviderResponse(hold, [], []);
            await released.get(stage);
            return fakeProviderFinalText(marker + "_" + stage);
          }
          // Cancellation can settle before the next request; other children stay held until wait.
          const deliveries = subagentDeliveries(request);
          expect(deliveries.length).toBeLessThanOrEqual(1);
          const cancelledDelivery = deliveries[0];
          if (cancelledDelivery) {
            const cancelledReceipt = receipts.get("CANCEL");
            expect(cancelledReceipt).toBeDefined();
            expect(cancelledDelivery).toMatchObject({ child_id: cancelledReceipt!.child_id, work_id: cancelledReceipt!.work_id });
            expect(JSON.parse(cancelledDelivery.output)).toMatchObject({
              ok: false, error_code: "child_cancelled", child_id: cancelledReceipt!.child_id, work_id: cancelledReceipt!.work_id,
            });
            expect(toolResultText(request, "handoff_cancel_cancel")).toBeDefined();
            // A wait-consumed outcome must never also appear as a host delivery.
            expect(toolResultText(request, "handoff_cancel_wait")).toBeUndefined();
          }
          const id = "handoff_" + stage.toLowerCase();
          if (stage !== "SEED") {
            const rejectedId = id + "_finished";
            const rejected = toolResultText(request, rejectedId);
            if (rejected === undefined) return fakeProviderToolCall(rejectedId, "subagent", {
              request: { action: "message", agent: terminalNames[stage], message: "CHILD_HANDOFF_" + stage + " must not revive this identity." },
            });
            expect(JSON.parse(rejected)).toMatchObject({ ok: false, error_code: "child_finished" });
            rejectedStages.add(stage);
            const snapshotId = id + "_snapshot";
            const snapshot = toolResultText(request, snapshotId);
            if (snapshot === undefined) return fakeProviderToolCall(snapshotId, "subagent", {
              request: { action: "snapshot", agent: "reviewer" },
            });
            const saved = JSON.parse(snapshot);
            expect(saved.ok).toBe(true);
            const forkId = id + "_fork";
            const fork = toolResultText(request, forkId);
            if (fork === undefined) return fakeProviderToolCall(forkId, "subagent", {
              request: { action: "fork", snapshot: saved.snapshot_id, agent: childNames[stage] },
            });
            expect(JSON.parse(fork)).toMatchObject({ ok: true });
          }
          const receiptText = toolResultText(request, id);
          if (receiptText === undefined) return fakeProviderToolCall(id, "subagent", {
            request: {
              action: "message",
              agent: childNames[stage],
              message: "CHILD_HANDOFF_" + stage + (stage === "SEED" ? " Remember " + marker : " Start this new identity from saved context."),
            },
          });
          // Starting the new identity acknowledges immediately; its outcome arrives later.
          const receipt = JSON.parse(receiptText) as Reply;
          expect(receipt).toMatchObject({ ok: true, pending: true, result: null, error_code: null });
          expect(receipt.child_id).toBeString();
          expect(receipt.work_id).toBeString();
          receipts.set(stage, receipt);
          if (stage === "CANCEL") {
            // The root cancels the running descendant explicitly.
            const cancelId = id + "_cancel";
            const cancel = toolResultText(request, cancelId);
            if (cancel === undefined) {
              await started.get(stage);
              return fakeProviderToolCall(cancelId, "subagent", { request: { action: "cancel", agent: childNames[stage] } });
            }
            expect(JSON.parse(cancel)).toMatchObject({ ok: true, pending: true, child_id: receipt.child_id, work_id: receipt.work_id });
          }
          const waitId = id + "_wait";
          const waited = toolResultText(request, waitId) ?? (stage === "CANCEL" ? cancelledDelivery?.output : undefined);
          if (waited === undefined) {
            if (stage !== "CANCEL") {
              await started.get(stage);
              childRelease.get(stage)!();
            }
            return fakeProviderToolCall(waitId, "subagent", { request: { action: "wait" } });
          }
          const outcome = JSON.parse(waited) as Reply;
          expect(outcome).toMatchObject({ child_id: receipt.child_id, work_id: receipt.work_id });
          expect(outcome.pending).toBeUndefined();
          outcomes.set(stage, outcome);
          return fakeProviderFinalText("PARENT_HANDOFF_" + stage + "_DONE");
        } catch (error) {
          routeErrors.push(String(error));
          return new Response("fixture route error", { status: 422 });
        }
      }, { classifierDecision: "clear" });
      provider = childProvider;
      const env = childProvider.env(home, { permission_mode: "auto" });
      session = await TmuxSession.create({ cwd: workspace, env, stderrPath, width: 110, height: 35 });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("PARENT_HANDOFF_SEED");
        await session.waitForText("PARENT_HANDOFF_SEED_DONE", TIMEOUT);
        expect(routeErrors).toEqual([]);
        expect(outcomes.get("SEED")).toMatchObject({ ok: true, error_code: null });
        expect(outcomes.get("SEED")!.result).toContain(marker + "_SEED");
        const sessionsPath = join(home, ".reirin", "sessions");
        const parentId = readdirSync(sessionsPath).find((id) =>
          existsSync(join(sessionsPath, id, "subagent", "children.json")),
        );
        expect(parentId).toBeDefined();
        const registryPath = join(sessionsPath, parentId!, "subagent", "children.json");
        const registry = () => JSON.parse(readFileSync(registryPath, "utf8"));
        const seed = registry().children[0];
        expect(seed).toMatchObject({
          id: receipts.get("SEED")!.child_id, phase: "finished", active: null,
          last_outcome: "completed", last_work_id: receipts.get("SEED")!.work_id,
        });
        await session.waitForStableComposer(TIMEOUT);
        await session.sendText("PARENT_HANDOFF_CANCEL");
        await session.waitForText("PARENT_HANDOFF_CANCEL_DONE", TIMEOUT);
        expect(routeErrors).toEqual([]);
        expect(childRequests.get("CANCEL")).toBe(1);
        expect(rejectedStages.has("CANCEL")).toBe(true);
        expect(outcomes.get("CANCEL")).toMatchObject({ ok: false, error_code: "child_cancelled" });
        expect(registry().children[0]).toEqual(seed);
        const cancelled = registry().children[1];
        expect(cancelled).toMatchObject({
          id: receipts.get("CANCEL")!.child_id, phase: "finished", active: null,
          last_outcome: "cancelled", last_work_id: receipts.get("CANCEL")!.work_id, user_cancelled: false,
        });
        expect(cancelled.id).not.toBe(seed.id);
        // A late provider release cannot revive the cancelled identity.
        hold.release?.();
        for (const stage of ["NEXT", "AGAIN"]) {
          await session.waitForStableComposer(TIMEOUT);
          await session.sendText("PARENT_HANDOFF_" + stage);
          await session.waitForText("PARENT_HANDOFF_" + stage + "_DONE", TIMEOUT);
          expect(routeErrors).toEqual([]);
          expect(outcomes.get(stage)).toMatchObject({ ok: true, error_code: null });
          expect(outcomes.get(stage)!.result).toContain(marker + "_" + stage);
          expect(childRequests.get(stage)).toBe(1);
          const state = registry();
          expect(state.children).toHaveLength(stage === "NEXT" ? 3 : 4);
          expect(state.children[0]).toEqual(seed);
          expect(state.children[1]).toEqual(cancelled);
          expect(state.children.at(-1)).toMatchObject({
            id: receipts.get(stage)!.child_id, phase: "finished", active: null,
            last_outcome: "completed", last_work_id: receipts.get(stage)!.work_id,
          });
          expect(rejectedStages.has(stage)).toBe(true);
        }
        expect(childRequests.get("CANCEL")).toBe(1);
        expect(new Set(registry().children.map((child: { id: string }) => child.id)).size).toBe(4);
        expect(new Set(registry().children.map((child: { last_work_id: string }) => child.last_work_id)).size).toBe(4);
        const scrollback = await session.captureFullScrollback();
        expect(scrollback).not.toContain("child_busy");
        expect(scrollback).not.toContain("reviewer-cancel failed");
        expect(routeErrors).toEqual([]);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      } finally {
        hold.release?.();
        for (const release of childRelease.values()) release();
      }
    },
    TIMEOUT * 3,
  );

  test(
    "parallel sibling subagent rows terminalize independently",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-parallel-subagent-rows-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const rootPrompt = "PARALLEL_SUBAGENT_ROW_FIXTURE";
      const firstTask = "Check first sibling";
      const secondTask = "Check second sibling";
      let releaseFirst!: (response: Response) => void;
      let releaseSecond!: (response: Response) => void;
      const heldFirst = new Promise<Response>((resolve) => {
        releaseFirst = resolve;
      });
      const heldSecond = new Promise<Response>((resolve) => {
        releaseSecond = resolve;
      });
      const started = new Set<string>();
      const callIds = ["parallel_row_first", "parallel_row_second"] as const;
      const receipts = new Map<string, { child_id: string; work_id: string }>();
      const reportedWork = new Set<string>();
      const reports: string[] = [];
      const routeErrors: string[] = [];
      const rowProvider = startDynamicFakeProvider((body) => {
        try {
          const request = parseChatRequest(body);
          const userText = latestUserText(request);
          if (userText.includes(firstTask) && !userText.includes(rootPrompt)) {
            started.add("first");
            return heldFirst;
          }
          if (userText.includes(secondTask) && !userText.includes(rootPrompt)) {
            started.add("second");
            return heldSecond;
          }
          if (callIds.some((id) => toolResultText(request, id) === undefined)) {
            return fakeProviderSse([
              {
                type: "tool-call",
                toolCallId: callIds[0],
                toolName: "subagent",
                input: { request: { action: "run", task: firstTask } },
              },
              {
                type: "tool-call",
                toolCallId: callIds[1],
                toolName: "subagent",
                input: { request: { action: "run", task: secondTask } },
              },
              {
                type: "finish",
                finishReason: { unified: "tool-calls", raw: "tool-calls" },
              },
            ]);
          }
          // Both calls acknowledge immediately and their receipts never change.
          for (const id of callIds) {
            const receipt = JSON.parse(toolResultText(request, id)!);
            expect(receipt).toMatchObject({ ok: true, pending: true, result: null, error_code: null });
            if (receipts.has(id)) expect(receipt).toMatchObject(receipts.get(id)!);
            else receipts.set(id, { child_id: receipt.child_id, work_id: receipt.work_id });
          }
          const deliveries = subagentDeliveries(request);
          if (deliveries.length === 0) return fakeProviderFinalText("PARALLEL_SUBAGENTS_ACKED");
          // Each settled sibling admits its own report turn carrying only its outcome.
          const fresh = deliveries.filter((delivery) => !reportedWork.has(delivery.work_id));
          expect(fresh).toHaveLength(1);
          reportedWork.add(fresh[0]!.work_id);
          expect(deliveries).toHaveLength(reportedWork.size);
          const callId = callIds.find((id) => receipts.get(id)!.work_id === fresh[0]!.work_id);
          expect(callId).toBeDefined();
          expect(fresh[0]!.child_id).toBe(receipts.get(callId!)!.child_id);
          const name = callId === callIds[0] ? "FIRST" : "SECOND";
          expect(fresh[0]!.output).toContain(`PARALLEL_${name}_DONE`);
          reports.push(name);
          return fakeProviderFinalText(`PARALLEL_${name}_REPORTED`);
        } catch (error) {
          routeErrors.push(String(error));
          return new Response("fixture route error", { status: 422 });
        }
      }, { classifierDecision: "clear" });
      provider = rowProvider;
      const env = rowProvider.env(home, { permission_mode: "auto" });
      session = await TmuxSession.create({ cwd: workspace, env, width: 110, height: 35, stderrPath });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText(rootPrompt);
        await waitForCondition(() => started.size === 2, "both sibling subagents started");
        // The root finishes on the receipts while both children are held.
        await session.waitForText("PARALLEL_SUBAGENTS_ACKED", TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        expect(receipts.get(callIds[0])!.child_id).not.toBe(receipts.get(callIds[1])!.child_id);
        const bandRow = (label: string) => new RegExp(`^▸ ${label} .*\\d+:\\d\\d *$`, "m");
        const summary = "▸ Delegated to 2 agents";
        const runningPane = await session.waitForPane((pane) =>
          pane.includes(summary) && bandRow("agent 1").test(pane) && bandRow("agent 2").test(pane), TIMEOUT);
        expect(countOccurrences(runningPane, summary)).toBe(1);
        // Report turns move the tail viewport beyond the original delegation.
        const openDelegation = async () => {
          await session!.sendKeys("C-o");
          await waitForFullTranscriptPage(session!);
          await session!.sendKeys("Home");
          return (await waitForFullTranscriptPage(session!, rows => rows.includes(rootPrompt))).join("\n");
        };
        const closeDelegation = async () => {
          await session!.sendKeys("Escape");
          await session!.waitForPane(pane => !isFullTranscriptOpen(pane) && hasEmptyComposer(pane), TIMEOUT);
        };
        // Parallel dispatch does not fix the ordinals; bind labels to tasks.
        const initial = await openDelegation();
        const firstLabel = initial.match(/✓ (agent [12])  Check first sibling  started in background/)?.[1]!;
        const secondLabel = initial.match(/✓ (agent [12])  Check second sibling  started in background/)?.[1]!;
        expect([firstLabel, secondLabel].sort()).toEqual(["agent 1", "agent 2"]);
        await closeDelegation();
        expect(reports).toEqual([]);

        releaseFirst(fakeProviderFinalText("PARALLEL_FIRST_DONE"));
        await session.waitForText("PARALLEL_FIRST_REPORTED", TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        await session.waitForPane((pane) => !bandRow(firstLabel).test(pane) && bandRow(secondLabel).test(pane), TIMEOUT);
        expect(reports).toEqual(["FIRST"]);
        const partial = await openDelegation();
        expect(partial).toContain(`✓ ${firstLabel}  ${firstTask}`);
        expect(partial).toContain("PARALLEL_FIRST_DONE");
        expect(partial).toContain(`${secondLabel}  ${secondTask}`);
        expect(partial).not.toContain("PARALLEL_SECOND_DONE");
        await closeDelegation();

        releaseSecond(fakeProviderFinalText("PARALLEL_SECOND_DONE"));
        await session.waitForText("PARALLEL_SECOND_REPORTED", TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        await session.waitForPane((pane) => !bandRow(firstLabel).test(pane) && !bandRow(secondLabel).test(pane), TIMEOUT);
        expect(reports).toEqual(["FIRST", "SECOND"]);
        const completed = await session.captureFullScrollback();
        expect(countOccurrences(completed, summary)).toBe(1);
        expect(completed).not.toContain("PARALLEL_FIRST_DONE");
        expect(completed).not.toContain("PARALLEL_SECOND_DONE");
        const detail = await openDelegation();
        const children = [
          { label: firstLabel, task: firstTask, output: "PARALLEL_FIRST_DONE" },
          { label: secondLabel, task: secondTask, output: "PARALLEL_SECOND_DONE" },
        ];
        const rows = detail.split("\n");
        const headers = children.map(({ label, task }) => {
          const header = `✓ ${label}  ${task}`;
          expect(countOccurrences(detail, `${header}  started in background`)).toBe(1);
          const matching = rows.flatMap((row, index) =>
            row.includes(header) && !row.includes("started in background") ? [index] : []);
          expect(matching).toHaveLength(1);
          return matching[0]!;
        });
        for (const [index, { output }] of children.entries()) {
          expect(countOccurrences(detail, output)).toBe(1);
          const outputAt = rows.findIndex(row => row.includes(output));
          expect(outputAt).toBeGreaterThan(headers[index]!);
          const otherAt = headers[1 - index]!;
          expect(otherAt < headers[index]! || otherAt > outputAt).toBe(true);
        }
        await closeDelegation();
        expect(routeErrors).toEqual([]);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      } finally {
        releaseFirst(fakeProviderFinalText("PARALLEL_FIRST_DONE"));
        releaseSecond(fakeProviderFinalText("PARALLEL_SECOND_DONE"));
      }
    },
    TIMEOUT * 3,
  );

  test(
    "subagent rows show task previews and named replies through resume",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-subagent-rows-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      writeFileSync(join(workspace, "fixture.txt"), "ROW_FILE_CONTENT");
      const tasks = ["Check one-off cleanup", "Check provider replay", "Check replay again"];
      const labels = ["agent 1", "reviewer", "reviewer-again"];
      const rootPrompt = "SUBAGENT_ROW_FIXTURE";
      const finalText = "SUBAGENT_ROWS_FINISHED";
      const releases: Array<() => void> = [];
      const childGates = tasks.map(() => new Promise<void>((resolve) => releases.push(resolve)));
      const childRequests = tasks.map(() => 0);
      const waitIssued = new Set<number>();
      const waited = new Set<number>();
      const routeErrors: string[] = [];
      const rowProvider = startDynamicFakeProvider(async (body) => {
        try {
          const request = parseChatRequest(body);
          const userText = latestUserText(request);
          const child = tasks.findIndex((task) => userText.includes(task));
          if (child >= 0 && !userText.includes(rootPrompt)) {
            childRequests[child]! += 1;
            await childGates[child];
            return fakeProviderFinalText(`CHILD_ROW_REPLY_${child}`);
          }
          // Each outcome is consumed by its explicit wait; none is re-delivered as a host note.
          expect(subagentDeliveries(request)).toEqual([]);
          for (let step = 0; step < tasks.length; step += 1) {
            const callId = `row_child_${step}`;
            const receiptText = toolResultText(request, callId);
            if (receiptText === undefined) return fakeProviderToolCall(callId, "subagent", {
              request: step === 0
                ? { action: "run", task: tasks[step] }
                : { action: "message", agent: labels[step], message: tasks[step] },
            });
            const receipt = JSON.parse(receiptText);
            expect(receipt).toMatchObject({ ok: true, pending: true, result: null, error_code: null });
            const waitId = `row_wait_${step}`;
            const outcomeText = toolResultText(request, waitId);
            if (outcomeText === undefined) {
              waitIssued.add(step);
              return fakeProviderToolCall(waitId, "subagent", { request: { action: "wait" } });
            }
            const outcome = JSON.parse(outcomeText);
            expect(outcome).toMatchObject({ ok: true, error_code: null, child_id: receipt.child_id, work_id: receipt.work_id });
            expect(outcome.pending).toBeUndefined();
            expect(outcome.result).toContain(`CHILD_ROW_REPLY_${step}`);
            waited.add(step);
          }
          const invalid = toolResultText(request, "row_invalid");
          if (invalid === undefined) return fakeProviderToolCall("row_invalid", "subagent", {
            request: { action: "message", agent: "Invalid Agent", message: "Check failure visibility" },
          });
          expect(JSON.parse(invalid)).toMatchObject({ ok: false, error_code: "invalid_agent" });
          if (toolResultText(request, "row_read") === undefined) {
            return fakeProviderToolCall("row_read", "read_file", { path: "fixture.txt" });
          }
          return fakeProviderFinalText(finalText);
        } catch (error) {
          routeErrors.push(String(error));
          return new Response("fixture route error", { status: 422 });
        }
      });
      provider = rowProvider;
      const env = rowProvider.env(home, { permission_mode: "auto" });
      session = await TmuxSession.create({ cwd: workspace, env, width: 110, height: 35, stderrPath });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText(rootPrompt);
        for (let index = 0; index < tasks.length; index += 1) {
          // The root waits explicitly while the child is still held.
          await waitForCondition(() => waitIssued.has(index) && childRequests[index] === 1, `root waits on ${labels[index]}`);
          await session.waitForPane(pane => pane.includes("Waiting for agents") &&
            new RegExp(`^▸ ${labels[index]} .*\\d+:\\d\\d *$`, "m").test(pane), TIMEOUT);
          releases[index]();
          await waitForCondition(() => waited.has(index), `${labels[index]} outcome consumed by wait`);
        }
        await session.waitForText(finalText, TIMEOUT);
        const failedBatch = "▸ Delegated to 1 agent  ✗ 1 failed";
        await session.waitForText(failedBatch, TIMEOUT);
        await session.waitForStableComposer(TIMEOUT);
        expect(routeErrors).toEqual([]);
        const compact = await session.captureFullScrollback();
        const failedReceipt = "✗ Invalid Agent  Check failure visibility  unknown agent name";
        expect(countOccurrences(compact, "▸ Read 1 file, delegated to 3 agents")).toBe(1);
        expect(countOccurrences(compact, failedBatch)).toBe(1);
        expect(compact).not.toContain("Managed subagent");
        await session.resizeWindow(45, 30);
        await session.waitForText(finalText, TIMEOUT);
        await session.sendKeys("C-o");
        const lastReceipt = /✓ reviewer-again  [^\n…]*…  started in background/;
        const narrowPages = await readFullTranscriptPages(session, pages =>
          pages.some(page => page.includes(rootPrompt)) && lastReceipt.test(pages.at(-1)!), "the clipped subagent receipt");
        expect(narrowPages.at(-1)!.split("\n").find(row => lastReceipt.test(row))).not.toContain(tasks[2]);
        await session.sendKeys("Escape");
        await session.waitForPane(pane => !isFullTranscriptOpen(pane) && hasEmptyComposer(pane), TIMEOUT);
        await session.resizeWindow(110, 35);
        // Reopening need not put the final reply on screen. Read from the head.
        await session.sendKeys("C-o");
        const replies = tasks.map((_, index) => `CHILD_ROW_REPLY_${index}`);
        const admissions = tasks.map((task, index) => `✓ ${labels[index]}  ${task}  started in background`);
        const evidence = [...replies, ...admissions, failedReceipt];
        const liveEvidence = [rootPrompt, finalText, ...evidence];
        const detailPages = await readFullTranscriptPages(session, pages =>
          liveEvidence.every(text => pages.some(page => page.includes(text))), "the named subagent rows and final reply");
        const details = detailPages.join("\n");
        for (const text of liveEvidence) expect(details).toContain(text);
        expect(details).not.toContain("✓ Invalid Agent");
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !isFullTranscriptOpen(pane) && hasEmptyComposer(pane), TIMEOUT);
        const requestCount = rowProvider.requests.length;
        // Nine root steps (three call/wait pairs, invalid, read, final) and one request per child.
        expect(requestCount).toBe(12);
        expect(childRequests).toEqual([1, 1, 1]);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        await session.kill();
        session = await TmuxSession.create({ cmd: `${REIRIN_BIN} --resume last`, cwd: workspace, env, width: 110, height: 35, stderrPath: join(root, "resumed-stderr.log") });
        await session.waitForText(finalText, TIMEOUT);
        const resumed = await session.captureFullScrollback();
        expect(countOccurrences(resumed, "▸ Read 1 file, delegated to 4 agents  ✗ 1 failed")).toBe(1);
        await session.sendKeys("C-o");
        const resumedPages = await readFullTranscriptPages(session, pages =>
          [rootPrompt, ...evidence].every(text => pages.some(page => page.includes(text))), "the resumed subagent rows");
        const resumedDetails = resumedPages.join("\n");
        for (const text of evidence) expect(resumedDetails).toContain(text);
        expect(rowProvider.requests.length).toBe(requestCount);
        expect(childRequests).toEqual([1, 1, 1]);
        expect(routeErrors).toEqual([]);
        expect(readFileSync(join(root, "resumed-stderr.log"), "utf8")).toBe("");
      } finally {
        for (const release of releases) release();
      }
    },
    TIMEOUT * 3,
  );

  test(
    "current compact command summaries hide no-op cwd prefixes and abbreviate the active workspace path",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-command-summary-")));
      const home = join(root, "home");
      const workspace = join(
        root,
        "Users",
        "jeffsee",
        "code",
        "worktrees",
        "vercel",
        "smart-spruce",
      );
      const nested = join(
        workspace,
        "vercel",
        "packages",
        "cli",
        "test",
        "fixtures",
        "unit",
        "commands",
        "git",
        "connect",
        "unlink",
      );
      const stderrPath = join(root, "stderr.log");
      const resumedStderrPath = join(root, "resumed-stderr.log");
      const tracePath = join(root, "reirin-telemetry.jsonl");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(nested, { recursive: true });
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        JSON.stringify({}),
      );

      const firstCommand = "cd . && printf TOOL_SUMMARY_FIRST_COMMAND";
      const firstDisplayCommand = "printf TOOL_SUMMARY_FIRST_COMMAND";
      const nestedCommand = `cd ${nested} && pwd`;
      const thirdCommand = "printf TOOL_SUMMARY_THIRD_COMMAND";
      const finalText = "TOOL_SUMMARY_FINAL";
      const summaryProvider = startFakeProvider([
        fakeProviderSse([
          {
            type: "tool-call",
            toolCallId: "tool_summary_first",
            toolName: "shell",
            input: { yield_time_ms: 30_000, timeout_ms: 600_000, command: firstCommand },
          },
          {
            type: "tool-call",
            toolCallId: "tool_summary_nested",
            toolName: "shell",
            input: { yield_time_ms: 30_000, timeout_ms: 600_000, command: nestedCommand },
          },
          {
            type: "tool-call",
            toolCallId: "tool_summary_third",
            toolName: "shell",
            input: { yield_time_ms: 30_000, timeout_ms: 600_000, command: thirdCommand },
          },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          },
        ]),
        fakeProviderFinalText(finalText),
      ]);
      provider = summaryProvider;

      const providerEnv = summaryProvider.env(home, { permission_mode: "auto" });
      const logging = { logLevel: "debug", telemetryLog: tracePath, logScopes: "tool" };
      // `pwd` prints the absolute path; its output preview (`  ⎿ `) and the
      // full-detail output rows (`│ `) are command output, not summaries.
      const withoutWorkspaceStatusline = (text: string): string =>
        text.split("\n").filter((line) =>
          !line.trim().split(/ {2,}/).includes(workspace) &&
          !/^\s*(⎿|│) /.test(line)
        ).join("\n");

      session = await TmuxSession.create({
        cmd: reirinCommand(logging),
        cwd: workspace,
        width: 120,
        height: 30,
        stderrPath,
        env: providerEnv,
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the prepared command summary fixture.");
      await session.waitForText(finalText, TIMEOUT);
      const summaryRow = "▸ Ran 3 commands";
      const compact = await session.captureFullScrollback();
      expect(countOccurrences(compact, summaryRow)).toBe(1);
      expect(compact).not.toContain("▸ 3 tool calls");

      await session.resizeWindow(80, 24);
      await session.waitForText(summaryRow, TIMEOUT);
      await session.sendKeys("C-o");
      const fullAtTail = (await waitForFullTranscriptPage(
        session, (rows) => rows.includes(finalText),
      )).join("\n");
      const nestedSummary = "  ├ Ran cd ./vercel/packages/cli/test/fixtures/unit/commands/git/connect/unlink";
      const countedHeader = "▸ 3 tool calls  3 commands";
      const firstSummary = `  ├ Ran ${firstDisplayCommand}`;
      let fullPage = fullAtTail;
      const fullPages = [fullPage];
      for (
        let page = 0;
        page < 20 && ![nestedSummary, countedHeader, firstSummary].every((text) =>
          fullPages.some((pane) => pane.includes(text)));
        page += 1
      ) {
        await session.sendKeys("PPage");
        fullPage = (await waitForFullTranscriptPage(session, (rows) => rows !== fullPage)).join("\n");
        fullPages.push(fullPage);
      }
      // The counted header and its command tree can occupy different pages.
      const fullAtNested = fullPages.find((pane) => pane.includes(nestedSummary));
      expect(fullAtNested).toBeDefined();
      expect(fullAtNested!).toContain(nestedSummary);
      expect(fullAtTail).toContain(`  └ Ran ${thirdCommand}`);
      expect(fullPages.join("\n")).toContain(countedHeader);
      expect(withoutWorkspaceStatusline(fullAtTail)).not.toContain(workspace);

      const fullAtFirst = fullPages.find((pane) => pane.includes(firstSummary));
      expect(fullAtFirst).toBeDefined();
      expect(fullAtFirst!).toContain(firstSummary);
      expect(fullAtFirst!).not.toContain(`Ran ${firstCommand}`);
      expect(withoutWorkspaceStatusline(fullAtFirst!)).not.toContain(workspace);

      const trace = readTelemetry(tracePath).logs;
      for (const callId of [
        "tool_summary_first",
        "tool_summary_nested",
        "tool_summary_third",
      ]) {
        expect(
          trace.filter(log => matchesLog(log, { scope: "tool", event: "execution_start", bodyIncludes: `call_id=${callId} ` }) &&
            log.attrs["reirin.turn_id"] === 1 && log.attrs["reirin.step_id"] === 1).length,
        ).toBe(1);
        expect(
          trace.filter(log => matchesLog(log, { scope: "tool", event: "execution_result", bodyIncludes: `call_id=${callId} ` }) &&
            log.attrs["reirin.turn_id"] === 1 && log.attrs["reirin.step_id"] === 1).length,
        ).toBe(1);
      }
      expect(summaryProvider.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) => !isFullTranscriptOpen(pane) && pane.includes(summaryRow),
        TIMEOUT,
      );
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      await session.kill();
      session = null;

      session = await TmuxSession.create({
        cmd: reirinCommand(logging, ["--resume", "last"]),
        cwd: workspace,
        width: 120,
        height: 30,
        stderrPath: resumedStderrPath,
        env: providerEnv,
      });
      await session.waitForText(finalText, TIMEOUT);
      const resumed = await session.captureFullScrollback();
      expect(countOccurrences(resumed, summaryRow)).toBe(1);
      await session.sendKeys("C-o");
      const resumedDetail = (await waitForFullTranscriptPage(session, rows => rows.includes(finalText))).join("\n");
      for (const command of [firstSummary, nestedSummary, `  └ Ran ${thirdCommand}`]) {
        expect(countOccurrences(resumedDetail, command)).toBe(1);
      }
      expect(resumedDetail).not.toContain(`Ran ${firstCommand}`);
      expect(withoutWorkspaceStatusline(resumedDetail)).not.toContain(workspace);
      expect(summaryProvider.requests).toHaveLength(2);
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );
});

test.skipIf(!tmuxAvailable())("command rows reclip to the live width while running and after settling", async () => {
  const hasToolResult = (raw: string) => {
    try {
      return parseChatRequest(raw).messages.some((message) => message.role === "tool");
    } catch { return false; }
  };

  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-tui-live-reclip-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true }); mkdirSync(workspace);
  const stderr = join(root, "stderr.log");
  const tail = "RECLIP_TARGET_" + "y".repeat(10);
  const longCommand = `sh hold.sh ${"x".repeat(32)} ${tail}`;
  writeFileSync(join(workspace, "hold.sh"), "while [ ! -f release ]; do sleep 0.05; done\nprintf '%s' \"$2\"\n");

  const host = startDynamicFakeProvider((raw) => {
    if (hasToolResult(raw)) return fakeProviderFinalText("RECLIP_LIVE_DONE");
    return fakeShellRun("reclip-live", longCommand);
  }, { classifierDecision: "clear" });

  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({
      cwd: workspace, width: 200, height: 40, isolated: true, remainOnExit: true, stderrPath: stderr,
      env: host.env(home, { permission_mode: "full-access" }),
    });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("run the reclip probe");

    // Stay below the readable measure so a resize can reveal the complete
    // command. Hold the same call until both widths have been observed.
    await session.waitForPane(pane => pane.includes(`▸ Running ${longCommand}`), TIMEOUT);
    await session.resizeWindow(48, 40);
    const narrow = await session.waitForPane(pane => /^▸ Running sh hold\.sh.*…/m.test(pane), TIMEOUT);
    expect(narrow.split("\n").find(row => row.startsWith("▸ Running"))).not.toContain(tail);
    await session.resizeWindow(120, 40);
    await session.waitForPane(pane => pane.includes(`▸ Running ${longCommand}`), TIMEOUT);
    writeFileSync(join(workspace, "release"), "go");

    await session.waitForText("RECLIP_LIVE_DONE", TIMEOUT);
    expect(await session.captureFullScrollback()).toContain("▸ Ran 1 command");
    await session.sendKeys("C-o");
    await waitForFullTranscriptPage(session, rows => rows.includes(`Ran ${longCommand}`));
    await session.sendKeys("Escape");
    await session.waitForPane(pane => !isFullTranscriptOpen(pane) && hasEmptyComposer(pane), TIMEOUT);

    await session.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "reirin exit");
    expect(session.paneStatus().status).toBe(0);
    session = null;
    expect(readFileSync(stderr, "utf8")).toBe("");
  } finally {
    writeFileSync(join(workspace, "release"), "go");
    await session?.kill();
    host.stop?.();
    rmSync(root, { recursive: true, force: true });
  }
}, 60_000);
