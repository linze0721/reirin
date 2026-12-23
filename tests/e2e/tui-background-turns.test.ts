import { afterEach, describe, expect, test } from "bun:test";
import { dlopen } from "bun:ffi";
import { execFileSync } from "node:child_process";
import { closeSync, existsSync, mkdirSync, mkdtempSync, openSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { REIRIN_BIN } from "../evals/eval-helpers";
import { readSessionEvents } from "./session-fixtures";
import { DaemonFixture, REIRIN, array, bounded, killTestDaemon, object, until as daemonUntil } from "./daemon-helpers";
import {
  chatContentText,
  composerContains,
  fakeProviderFinalText,
  fakeProviderSse,
  fakeProviderToolCall,
  hasEmptyComposer,
  heldFakeProviderFinalText,
  isComposerLine,
  isEmptyComposerLine,
  lastNonReminderMessage,
  lastUserPrompt,
  parseChatRequest,
  startDynamicFakeProvider,
  startFakeProvider,
  stripTurnContext,
  TmuxSession,
  tmuxAvailable,
  writeFakeProviderSettings,
  type ChatCompletionsRequest,
  type FakeProvider,
} from "./tmux-helpers";

// REIRIN_TEST_PRODUCT_EXE selects another build, such as a PGSO candidate.
const PRODUCT_EXE = REIRIN_BIN;
const TIMEOUT = 20_000;
const TOOL_FINISH = { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } };
const BASE = "BG_BASE_REQUEST: remember the committed baseline.";
const BASE_REPLY = "BG_COMMITTED_BASELINE_610";
const A = "BG_ROOT_A: run the held check and write its result.";
const B = "BG_ROOT_B: answer independently of the held check.";
const C = "BG_ROOT_C: consume any completed background result.";
const PROBE = "BG_PROBE: acknowledge without starting another task.";
const PARTIAL = "BG_A_PRIVATE_PARTIAL_721";
const TOOL_RESULT = "BG_A_PRIVATE_TOOL_RESULT_832";
const A_FINAL = "BG_A_FINAL_943";
const B_FINAL = "BG_B_FINAL_154";
const REPORT = "BG_RESULT_REPORTED_265";
const AUTO_REPORT = "Report the completed background turns and subagent results to the user.";
const RESULT_SCOPE_NOTE = "Background turn result. The changed_files field lists tracked changed files; shell-command edits may not be listed.\n\n";

let root: string | null = null;
let session: TmuxSession | null = null;
let provider: FakeProvider | null = null;
const holds: Array<{ dispose(): void }> = [];
const releaseResponses: Array<() => void> = [];

afterEach(async () => {
  if (root) writeFileSync(join(root, "workspace", "check-release"), "cleanup");
  if (session) await session.kill();
  session = null;
  for (const held of holds.splice(0)) held.dispose();
  for (const release of releaseResponses.splice(0)) release();
  provider?.stop();
  provider = null;
  if (root) rmSync(root, { recursive: true, force: true });
  root = null;
});

function quote(value: string): string {
  return `'${value.replaceAll("'", "'\\''")}'`;
}

// These observations cross into a separate native process and its atomic file
// publications. Fake JS time cannot drive either; poll the condition, not a
// guessed completion delay, and retain a deadline only to diagnose a failure.
async function until(predicate: () => boolean, description: string): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for ${description}`);
}

function heldText() {
  const held = heldFakeProviderFinalText();
  holds.push(held);
  return held;
}

function heldResponse() {
  let release!: (response: Response) => void;
  const response = new Promise<Response>((resolve) => { release = resolve; });
  releaseResponses.push(() => release(fakeProviderFinalText("fixture cleanup")));
  return { response, release };
}

// The automatic report request is itself a host reminder; treat it as the
// request text so the shared reminder filter still skips every other note.
function latestUser(request: ChatCompletionsRequest): string {
  const users = request.messages.filter((message) => message.role === "user").map((message) => {
    const text = stripTurnContext(chatContentText(message.content));
    return { ...message, content: text === `<system-reminder>\n${AUTO_REPORT}\n</system-reminder>` ? AUTO_REPORT : text };
  });
  return chatContentText(lastNonReminderMessage(users)?.content);
}

function result(request: ChatCompletionsRequest, id: string): string | undefined {
  const message = request.messages.find((message) => message.role === "tool" && message.tool_call_id === id);
  return message === undefined ? undefined : chatContentText(message.content);
}

function messages(request: ChatCompletionsRequest): string {
  return JSON.stringify(request.messages);
}

type Reminder = { text: string; host_reminder: { kind: string; id: string }; created_at_ms?: number };
type BackgroundRecord = {
  version: number;
  turn_id: number;
  request: string;
  state: "prepared" | "running" | "completed" | "failed" | "cancelled" | "interrupted";
  final_reply: string;
  changed_files: string[];
  attachment: null | { recipient_turn_id: number; reminder_id: string };
};

function backgroundByRequest(sessionDir: string, request: string): BackgroundRecord | undefined {
  const directory = join(sessionDir, "background", "turns");
  if (!existsSync(directory)) return undefined;
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    if (!entry.isDirectory() || !/^\d+$/.test(entry.name)) continue;
    const path = join(directory, entry.name, "record.json");
    if (!existsSync(path)) continue;
    const record: BackgroundRecord = JSON.parse(readFileSync(path, "utf8"));
    if (record.request === request) return record;
  }
  return undefined;
}

type BackgroundResult = {
  turn_id: number;
  request: string;
  outcome: "completed" | "failed" | "cancelled" | "interrupted";
  final_reply: string;
  changed_files: string[];
};

function resultBody(reminder: Reminder): BackgroundResult {
  expect(reminder.text.startsWith("<system-reminder>\n")).toBe(true);
  expect(reminder.text.endsWith("\n</system-reminder>")).toBe(true);
  const body = reminder.text.slice("<system-reminder>\n".length, -"\n</system-reminder>".length);
  expect(body.startsWith(RESULT_SCOPE_NOTE)).toBe(true);
  return JSON.parse(body.slice(RESULT_SCOPE_NOTE.length));
}

function expectCompletedResult(reminder: Reminder, request: string, reply: string, file: string) {
  expect(reminder.host_reminder.kind).toBe("background_turn_result");
  const body = resultBody(reminder);
  expect(body).toMatchObject({ request, outcome: "completed", final_reply: reply });
  expect(Number.isSafeInteger(body.turn_id)).toBe(true);
  expect(body.turn_id).toBeGreaterThan(0);
  expect(body.changed_files.map((path: string) => basename(path))).toContain(file);
}

function expectModelReminder(request: ChatCompletionsRequest, reminder: Reminder) {
  expect(request.messages.filter((message) => chatContentText(message.content) === reminder.text)).toHaveLength(1);
}

type TokenTotals = { input_tokens: number; output_tokens: number };
type UsageEnvelope = {
  schema_version: number;
  session_id: string;
  snapshot: { origins: { general: { settled: TokenTotals } } };
};

async function expectGeneralUsage(directory: string, sessionId: string, expected: TokenTotals) {
  const path = join(directory, "usage-v2.json");
  let observed: UsageEnvelope | undefined;
  await until(() => {
    if (!existsSync(path)) return false;
    observed = JSON.parse(readFileSync(path, "utf8"));
    const settled = observed!.snapshot.origins.general.settled;
    return settled.input_tokens === expected.input_tokens && settled.output_tokens === expected.output_tokens;
  }, `settled root usage ${JSON.stringify(expected)} in ${path}`);
  expect(observed).toMatchObject({
    schema_version: 1,
    session_id: sessionId,
    snapshot: { origins: { general: { settled: expected } } },
  });
}

type Frame = { seq: number; event: {
  user?: { text: string };
  assistant?: { text: string };
  steering?: { text: string; host_reminder?: { kind: string; id: string }; root_user_authority?: boolean; delivery?: string; created_at_ms?: number };
  interrupted?: unknown;
  turn_completed?: unknown;
} };

function frames(sessionDir: string): Frame[] {
  return readSessionEvents(sessionDir).toString("utf8").split("\n").filter(Boolean).map((line) => {
    const frame = JSON.parse(line) as Frame;
    const createdAt = frame.event.steering?.created_at_ms;
    if (createdAt !== undefined) {
      expect(Number.isSafeInteger(createdAt)).toBe(true);
      expect(createdAt).toBeGreaterThan(0);
    }
    return frame;
  });
}

function attachedResults(sessionDir: string): Reminder[] {
  return frames(sessionDir).flatMap((frame) => {
    const steering = frame.event.steering;
    if (steering?.host_reminder?.kind !== "background_turn_result") return [];
    // Time provenance is checked by frames; result identity is the complete
    // remaining semantic envelope, including exact text and reminder metadata.
    const { created_at_ms: _created_at_ms, ...reminder } = steering;
    return [reminder as Reminder];
  });
}

// A checkpoint entry also carries its replay position; the durable identity
// of a result is its exact text and typed reminder metadata.
function checkpointResults(sessionDir: string): Reminder[] {
  const path = join(sessionDir, "recovery.json");
  if (!existsSync(path)) return [];
  const recovery = JSON.parse(readFileSync(path, "utf8"));
  return (recovery.checkpoint.execution.steering as Array<{ text: string; host_reminder?: { kind: string; id: string }; created_at_ms?: number }>)
    .filter((entry): entry is Reminder => entry.host_reminder?.kind === "background_turn_result")
    .map(({ text, host_reminder, created_at_ms }) => {
      if (created_at_ms !== undefined) {
        expect(Number.isSafeInteger(created_at_ms)).toBe(true);
        expect(created_at_ms).toBeGreaterThan(0);
      }
      return { text, host_reminder };
    });
}

function durableResults(sessionDir: string): Reminder[] {
  return [...attachedResults(sessionDir), ...checkpointResults(sessionDir)];
}

function findSession(home: string): string | undefined {
  const sessions = join(home, ".reirin", "sessions");
  if (!existsSync(sessions)) return undefined;
  const entries = readdirSync(sessions, { withFileTypes: true }).filter((entry) => entry.isDirectory());
  expect(entries.length).toBeLessThanOrEqual(1);
  return entries[0] === undefined ? undefined : join(sessions, entries[0].name);
}

function workspace() {
  root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-background-root-")));
  const home = join(root, "home");
  const cwd = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(cwd);
  writeFileSync(join(cwd, "private-input.txt"), `${TOOL_RESULT}\n`);
  // An actual shell tool supplies the completion barrier. No sleep duration is
  // evidence: started/release/finished files determine every assertion boundary.
  writeFileSync(join(cwd, "held-check.sh"),
    "printf started > check-started\nwhile [ ! -f check-release ]; do sleep 0.05; done\nprintf finished > check-finished\nprintf 'BG_CHECK_FINISHED_376\\n'\n");
  return { home, cwd, stderr: join(root, "stderr.log") };
}

type Fixture = { home: string; cwd: string; stderr: string };

async function launch(fixture: Fixture, gateway: FakeProvider, resume?: string, permission = "full-access", ready: "stable" | "busy" = "stable") {
  session = await TmuxSession.create({
    cmd: `${quote(PRODUCT_EXE)}${resume === undefined ? "" : ` --resume ${quote(resume)}`}`,
    cwd: fixture.cwd,
    stderrPath: fixture.stderr,
    isolated: true,
    remainOnExit: true,
    width: 140,
    height: 44,
    env: gateway.env(fixture.home, {
      sandbox: "none", progress_intents: false, permission_mode: permission,
    }),
  });
  // A resume that immediately admits a held report keeps animating its
  // spinner, so its pane never settles; the empty composer is the boundary.
  if (ready === "stable") await session.waitForStableComposer(TIMEOUT);
  else await session.waitForComposer(TIMEOUT);
  return session;
}

async function savedSession(fixture: Fixture): Promise<string> {
  await until(() => findSession(fixture.home) !== undefined, "saved root session");
  return findSession(fixture.home)!;
}

async function completed(sessionDir: string, reply: string): Promise<void> {
  await until(() => frames(sessionDir).some((frame) => frame.event.assistant?.text === reply), `committed reply ${reply}`);
}

// Ctrl+B is the only key that hands the running root to the background and
// admits a new foreground root; Enter steers the running root instead.
async function sendBackground(active: TmuxSession, text: string): Promise<void> {
  await active.sendLiteral(text);
  await active.sendKeys("C-b");
}

async function quitCleanly(active: TmuxSession, fixture: Fixture): Promise<void> {
  await active.sendText("/quit");
  await active.waitForPane(() => active.paneStatus().dead, TIMEOUT);
  expect(active.paneStatus().status).toBe(0);
  expect(readFileSync(fixture.stderr, "utf8")).toBe("");
  // Interactive startup may warm the picker catalog; this fixture answers 404
  // and the catalog falls back to model metadata.
  expect(provider!.unexpectedRequests.filter(({ method, path }) => method !== "GET" || path !== "/v1/models")).toEqual([]);
}

function advanceA(request: ChatCompletionsRequest): Response {
  if (result(request, "bg-read-a") === undefined) {
    return fakeProviderSse([
      { type: "text-delta", id: "a-partial", delta: PARTIAL },
      { type: "tool-call", toolCallId: "bg-read-a", toolName: "read_file", input: { path: "private-input.txt" } },
      TOOL_FINISH,
    ]);
  }
  if (result(request, "bg-hold-a") === undefined) {
    return fakeProviderToolCall("bg-hold-a", "shell", {
      command: "sh held-check.sh", yield_time_ms: 30_000, timeout_ms: 120_000,
    });
  }
  if (result(request, "bg-write-a") === undefined) {
    return fakeProviderToolCall("bg-write-a", "write_file", { path: "a-output.txt", content: "A changed this file.\n" });
  }
  return fakeProviderFinalText(A_FINAL);
}

function expectIsolated(request: ChatCompletionsRequest, turnId: number) {
  const history = messages(request);
  expect(history).toContain(BASE);
  expect(history).toContain(BASE_REPLY);
  const note = request.messages.map((message) => chatContentText(message.content)).filter((text) =>
    text.includes(A) && /background/i.test(text) && new RegExp(`\\bturn ${turnId}\\b`, "i").test(text));
  expect(note).toHaveLength(1);
  expect(note[0]!.startsWith("<system-reminder>\n")).toBe(true);
  expect(note[0]).toContain("Their partial assistant output, tool output and steering are not part of this turn's conversation history.");
  expect(request.messages.filter((message) => message.role === "user" &&
    stripTurnContext(chatContentText(message.content)) === A)).toHaveLength(0);
  expect(history).not.toContain(PARTIAL);
  expect(history).not.toContain(TOOL_RESULT);
  expect(history).not.toContain("bg-read-a");
  expect(history).not.toContain("bg-hold-a");
  expect(history).not.toContain("<user_steering>");
}

describe.skipIf(!tmuxAvailable())("TUI background root turns", () => {
  test("Ctrl+B answers B before A's tool is released, then reports A exactly once across resume", async () => {
    const fixture = workspace();
    const reportGate = heldText();
    const reportRequests: ChatCompletionsRequest[] = [];
    const beforeReportSend: Reminder[][] = [];
    let bRequest: ChatCompletionsRequest | undefined;
    let aFinalRequest: ChatCompletionsRequest | undefined;
    let sessionDir: string | undefined;
    let probeRequests = 0;
    provider = startDynamicFakeProvider((body) => {
      const request = parseChatRequest(body);
      const user = latestUser(request);
      if (user === BASE) return fakeProviderFinalText(BASE_REPLY);
      if (user === A) {
        if (result(request, "bg-write-a") !== undefined) aFinalRequest = request;
        return advanceA(request);
      }
      if (user === B) {
        bRequest ??= request;
        if (result(request, "bg-write-b") === undefined) {
          return fakeProviderToolCall("bg-write-b", "write_file", { path: "b-output.txt", content: "B changed this file.\n" });
        }
        return fakeProviderFinalText(B_FINAL);
      }
      if (user === PROBE) return fakeProviderFinalText(`BG_PROBE_REPLY_${++probeRequests}`);
      expect(user).toBe(AUTO_REPORT);
      reportRequests.push(request);
      beforeReportSend.push(durableResults(sessionDir!));
      return reportRequests.length === 1 ? reportGate.response : fakeProviderFinalText("UNEXPECTED_DUPLICATE_REPORT");
    });
    const active = await launch(fixture, provider);
    await active.sendText(BASE);
    await active.waitForText(BASE_REPLY, TIMEOUT);
    sessionDir = await savedSession(fixture);
    await completed(sessionDir, BASE_REPLY);
    await active.sendText(A);
    await until(() => existsSync(join(fixture.cwd, "check-started")), "A's real shell tool to start");
    await sendBackground(active, B);
    await active.waitForText(B_FINAL, TIMEOUT);
    await completed(sessionDir, B_FINAL);
    expect(bRequest).toBeDefined();
    expectIsolated(bRequest!, backgroundByRequest(sessionDir, A)!.turn_id);
    expect(readFileSync(join(fixture.cwd, "b-output.txt"), "utf8")).toBe("B changed this file.\n");
    expect(existsSync(join(fixture.cwd, "check-release"))).toBe(false);
    expect(existsSync(join(fixture.cwd, "check-finished"))).toBe(false);
    expect(existsSync(join(fixture.cwd, "a-output.txt"))).toBe(false);
    expect(reportRequests).toHaveLength(0);
    // Like main, Ctrl+B leaves A's prompt and its already-shown reply where
    // they were, inline and in Ctrl+O, once each; only A's later work moves.
    const promptCard = (pane: string) => pane.split("\n").filter((row) => row.trim() === `│ ${A}`).length;
    const inline = await active.capturePane();
    expect(promptCard(inline)).toBe(1);
    expect(inline.split(PARTIAL)).toHaveLength(2);
    await active.sendKeys("C-o");
    await active.waitForPane((pane) => pane.includes("Transcript") && pane.includes("esc close"), TIMEOUT);
    await active.sendKeys("Home");
    const transcript = await active.waitForPane((pane) => pane.includes("Transcript") && pane.includes(PARTIAL), TIMEOUT);
    expect(promptCard(transcript)).toBe(1);
    expect(transcript.split(PARTIAL)).toHaveLength(2);
    await active.sendKeys("Escape");
    await active.waitForComposer(TIMEOUT);
    // Existing final-text fixtures emit exactly 3 input / 5 output tokens.
    // Tool-only responses have no measured usage; title calls have no ledger.
    // General-origin totals exclude any separately attributed side-agent work.
    await expectGeneralUsage(sessionDir, basename(sessionDir), { input_tokens: 6, output_tokens: 10 });

    writeFileSync(join(fixture.cwd, "check-release"), "release A");
    await until(() => reportRequests.length === 1, "idle automatic result report admission");
    expect(readFileSync(join(fixture.cwd, "a-output.txt"), "utf8")).toBe("A changed this file.\n");
    expect(beforeReportSend[0]).toHaveLength(1);
    const reminder = beforeReportSend[0]![0]!;
    expectCompletedResult(reminder, A, A_FINAL, "a-output.txt");
    const aRecord = backgroundByRequest(sessionDir, A)!;
    expect(reminder.host_reminder.id).toBe(`background:${basename(sessionDir)}:${aRecord.turn_id}:1`);
    expect(resultBody(reminder).changed_files.map((path) => basename(path))).not.toContain("b-output.txt");
    expect(aFinalRequest).toBeDefined();
    expect(messages(aFinalRequest!)).toContain(PARTIAL);
    expect(result(aFinalRequest!, "bg-read-a")).toContain(TOOL_RESULT);
    expect(messages(aFinalRequest!)).not.toContain(B);
    expect(messages(aFinalRequest!)).not.toContain("bg-write-b");
    const detached = frames(join(sessionDir, "background", "turns", String(aRecord.turn_id)));
    expect(detached.some((frame) => frame.event.user?.text === A)).toBe(true);
    expect(detached.some((frame) => frame.event.assistant?.text === A_FINAL)).toBe(true);
    expect(detached.some((frame) => frame.event.user?.text === B)).toBe(false);
    expect(frames(sessionDir).some((frame) => frame.event.user?.text === A)).toBe(false);
    expectModelReminder(reportRequests[0]!, reminder);
    reportGate.release(REPORT);
    await active.waitForText(REPORT, TIMEOUT);
    await completed(sessionDir, REPORT);
    const backgroundDir = join(sessionDir, "background", "turns", String(aRecord.turn_id));
    await expectGeneralUsage(sessionDir, basename(sessionDir), { input_tokens: 12, output_tokens: 20 });
    await expectGeneralUsage(backgroundDir, basename(sessionDir), { input_tokens: 3, output_tokens: 5 });
    expect(attachedResults(sessionDir)).toEqual([reminder]);
    await active.sendText(PROBE);
    await active.waitForText("BG_PROBE_REPLY_1", TIMEOUT);
    await completed(sessionDir, "BG_PROBE_REPLY_1");
    expect(attachedResults(sessionDir)).toEqual([reminder]);
    expect(reportRequests).toHaveLength(1);
    await quitCleanly(active, fixture);
    await expectGeneralUsage(sessionDir, basename(sessionDir), { input_tokens: 15, output_tokens: 25 });
    await expectGeneralUsage(backgroundDir, basename(sessionDir), { input_tokens: 3, output_tokens: 5 });
    await active.kill();

    const resumedFixture = { ...fixture, stderr: join(root!, "resumed.stderr.log") };
    const resumed = await launch(resumedFixture, provider, basename(sessionDir));
    // The canonical sidecar already includes A. Restoring its durable result
    // must not add the independently saved background usage to the total again.
    await expectGeneralUsage(sessionDir, basename(sessionDir), { input_tokens: 15, output_tokens: 25 });
    await expectGeneralUsage(backgroundDir, basename(sessionDir), { input_tokens: 3, output_tokens: 5 });
    await resumed.sendText(PROBE);
    await resumed.waitForText("BG_PROBE_REPLY_2", TIMEOUT);
    await completed(sessionDir, "BG_PROBE_REPLY_2");
    await quitCleanly(resumed, resumedFixture);
    await expectGeneralUsage(sessionDir, basename(sessionDir), { input_tokens: 18, output_tokens: 30 });
    await expectGeneralUsage(backgroundDir, basename(sessionDir), { input_tokens: 3, output_tokens: 5 });
    expect(attachedResults(sessionDir)).toEqual([reminder]);
    expect(reportRequests).toHaveLength(1);
  }, TIMEOUT * 5);

  for (const recipient of ["next user", "idle report"] as const) {
    test(`A's result waits while B is active and attaches only to ${recipient}`, async () => {
      const fixture = workspace();
      const bGate = heldText();
      const cGate = heldText();
      const reportRequests: ChatCompletionsRequest[] = [];
      const delivered: Reminder[][] = [];
      let bRequest: ChatCompletionsRequest | undefined;
      let cRequest: ChatCompletionsRequest | undefined;
      let sessionDir: string | undefined;
      provider = startDynamicFakeProvider((body) => {
        const request = parseChatRequest(body);
        const user = latestUser(request);
        if (user === BASE) return fakeProviderFinalText(BASE_REPLY);
        if (user === A) return advanceA(request);
        if (user === B) { bRequest = request; return bGate.response; }
        if (user === C) {
          cRequest = request;
          delivered.push(durableResults(sessionDir!));
          return cGate.response;
        }
        expect(user).toBe(AUTO_REPORT);
        reportRequests.push(request);
        delivered.push(durableResults(sessionDir!));
        return fakeProviderFinalText(REPORT);
      });
      const active = await launch(fixture, provider);
      await active.sendText(BASE);
      await active.waitForText(BASE_REPLY, TIMEOUT);
      sessionDir = await savedSession(fixture);
      await completed(sessionDir, BASE_REPLY);
      await active.sendText(A);
      await until(() => existsSync(join(fixture.cwd, "check-started")), "held A tool");
      await sendBackground(active, B);
      await until(() => bRequest !== undefined, "B's held foreground request");
      expectIsolated(bRequest!, backgroundByRequest(sessionDir, A)!.turn_id);
      writeFileSync(join(fixture.cwd, "check-release"), "finish A while B remains held");
      await until(() => backgroundByRequest(sessionDir!, A)?.state === "completed", "durable A completion while B is held");
      // A real durable terminal outcome, not an elapsed delay, is the boundary.
      expect(durableResults(sessionDir)).toEqual([]);
      expect(reportRequests).toHaveLength(0);
      expect(delivered).toHaveLength(0);
      expect(messages(bRequest!)).not.toContain(A_FINAL);

      if (recipient === "next user") {
        await sendBackground(active, C);
        await until(() => cRequest !== undefined, "C admission ahead of an automatic report");
        expect(reportRequests).toHaveLength(0);
        expect(delivered).toHaveLength(1);
        expect(delivered[0]).toHaveLength(1);
        const reminder = delivered[0]![0]!;
        expectCompletedResult(reminder, A, A_FINAL, "a-output.txt");
        expect(reminder.host_reminder.id).toBe(`background:${basename(sessionDir)}:${backgroundByRequest(sessionDir, A)!.turn_id}:1`);
        expectModelReminder(cRequest!, reminder);
        expect(messages(cRequest!)).toContain(B);
        cGate.release("BG_C_CONSUMED_RESULT_598");
        await active.waitForText("BG_C_CONSUMED_RESULT_598", TIMEOUT);
        await completed(sessionDir, "BG_C_CONSUMED_RESULT_598");
        expect(attachedResults(sessionDir)).toEqual([reminder]);
        // B is a different background result. Its later completion must not
        // cause A to be attached again even when the scheduler wakes for B.
        bGate.release(B_FINAL);
        await active.waitForText(REPORT, TIMEOUT);
        await completed(sessionDir, REPORT);
        expect(attachedResults(sessionDir).filter((entry) => entry.host_reminder.id === reminder.host_reminder.id)).toEqual([reminder]);
      } else {
        bGate.release(B_FINAL);
        await active.waitForText(REPORT, TIMEOUT);
        await completed(sessionDir, REPORT);
        expect(reportRequests).toHaveLength(1);
        expect(delivered[0]).toHaveLength(1);
        expectCompletedResult(delivered[0]![0]!, A, A_FINAL, "a-output.txt");
        expect(delivered[0]![0]!.host_reminder.id).toBe(`background:${basename(sessionDir)}:${backgroundByRequest(sessionDir, A)!.turn_id}:1`);
        expect(attachedResults(sessionDir)).toEqual(delivered[0]!);
      }
      await quitCleanly(active, fixture);
    }, TIMEOUT * 4);
  }

  test("Ctrl+S steers the same root and Alt+Enter plus Shift+Enter only insert newlines", async () => {
    const fixture = workspace();
    const steering = "BG_STEER_LINE_ONE\nBG_STEER_ALT_LINE_TWO\nBG_STEER_SHIFT_LINE_THREE";
    let continuation: ChatCompletionsRequest | undefined;
    provider = startDynamicFakeProvider((body) => {
      const request = parseChatRequest(body);
      if (result(request, "bg-hold-a") !== undefined) {
        continuation = request;
        return fakeProviderFinalText(A_FINAL);
      }
      expect(latestUser(request)).toBe(A);
      return advanceA(request);
    });
    const active = await launch(fixture, provider);
    await active.sendText(A);
    await until(() => existsSync(join(fixture.cwd, "check-started")), "steering tool boundary");
    const sessionDir = await savedSession(fixture);
    await active.sendLiteral("BG_STEER_LINE_ONE");
    await active.sendKeys("M-Enter");
    await active.sendLiteral("BG_STEER_ALT_LINE_TWO");
    // Enhanced Shift+Enter is distinct from Enter; legacy tmux cannot name it.
    await active.sendHexBytes(["1b", "5b", "31", "33", "3b", "32", "75"]);
    await active.sendLiteral("BG_STEER_SHIFT_LINE_THREE");
    await active.waitForPane((pane) => pane.includes("BG_STEER_LINE_ONE") &&
      pane.includes("BG_STEER_ALT_LINE_TWO") && pane.includes("BG_STEER_SHIFT_LINE_THREE"), TIMEOUT);
    expect(provider.requests).toHaveLength(2);
    expect(backgroundByRequest(sessionDir, A)).toBeUndefined();
    await active.sendKeys("C-s");
    await active.waitForComposer(TIMEOUT);
    writeFileSync(join(fixture.cwd, "check-release"), "continue same root");
    await active.waitForText(A_FINAL, TIMEOUT);
    await completed(sessionDir, A_FINAL);
    expect(continuation).toBeDefined();
    expect(messages(continuation!)).toContain(PARTIAL);
    expect(messages(continuation!)).toContain(TOOL_RESULT);
    const update = continuation!.messages.filter((message) =>
      message.role === "user" && chatContentText(message.content).includes("<user_steering>"));
    expect(update).toHaveLength(1);
    expect(chatContentText(update[0]!.content)).toContain(steering);
    expect(frames(sessionDir).flatMap((frame) => frame.event.user ? [frame.event.user.text] : [])).toEqual([A]);
    const persistedSteering = frames(sessionDir)
      .flatMap((frame) => frame.event.steering?.root_user_authority ? [frame.event.steering] : [])
      .map(({ created_at_ms: _created_at_ms, ...steering }) => steering);
    expect(persistedSteering).toEqual([{ text: steering, delivery: "root_user", root_user_authority: true }]);
    expect(backgroundByRequest(sessionDir, A)).toBeUndefined();
    expect(frames(sessionDir).some((frame) => frame.event.interrupted !== undefined)).toBe(false);
    expect(provider.requests).toHaveLength(3);
    await quitCleanly(active, fixture);
  }, TIMEOUT * 3);

  for (const decision of ["allow", "deny", "Escape"] as const) {
    test(`background approval identifies A and ${decision} routes only to A while B stays active`, async () => {
      const fixture = workspace();
      const aGate = heldResponse();
      const bGate = heldText();
      const aPrompt = "BG_APPROVAL_A: update the protected file after my approval.";
      const target = join(fixture.cwd, "approval.txt");
      writeFileSync(target, "ORIGINAL_APPROVAL_CONTENT\n");
      let aStarted = false;
      let bStarted = false;
      let approvalResult: string | undefined;
      const reportRequests: ChatCompletionsRequest[] = [];
      provider = startDynamicFakeProvider((body) => {
        const request = parseChatRequest(body);
        const user = latestUser(request);
        if (user === aPrompt) {
          const toolResult = result(request, "bg-approval-a");
          if (toolResult === undefined) { aStarted = true; return aGate.response; }
          approvalResult = toolResult;
          return fakeProviderFinalText("BG_APPROVAL_A_SETTLED_609");
        }
        if (user === B) { bStarted = true; return bGate.response; }
        expect(user).toBe(AUTO_REPORT);
        reportRequests.push(request);
        return fakeProviderFinalText(REPORT);
      });
      const active = await launch(fixture, provider, undefined, "ask");
      await active.sendText(aPrompt);
      await until(() => aStarted, "A request held before requesting permission");
      const sessionDir = await savedSession(fixture);
      await sendBackground(active, B);
      await until(() => bStarted, "B's independent foreground provider call");
      await until(() => backgroundByRequest(sessionDir, aPrompt)?.state === "running", "A background registration");
      const turn = backgroundByRequest(sessionDir, aPrompt)!;
      aGate.release(fakeProviderToolCall("bg-approval-a", "write_file", {
        path: "approval.txt", content: "APPROVED_BACKGROUND_CONTENT\n",
      }));
      const approval = await active.waitForPane((pane) => pane.includes("Apply this change?") &&
        pane.includes(`Turn ${turn.turn_id}`) && pane.includes("BG_APPROVAL_A"), TIMEOUT);
      expect(approval).toContain("approval.txt");
      expect(readFileSync(target, "utf8")).toBe("ORIGINAL_APPROVAL_CONTENT\n");
      await active.sendKeys({ allow: "1", deny: "3", Escape: "Escape" }[decision]);
      await until(() => approvalResult !== undefined, "A's owner receiving its permission decision");
      await until(() => backgroundByRequest(sessionDir, aPrompt)?.state === "completed", "A completion after its own approval response");
      expect(backgroundByRequest(sessionDir, aPrompt)!.final_reply).toBe("BG_APPROVAL_A_SETTLED_609");
      expect(backgroundByRequest(sessionDir, B)).toBeUndefined();
      expect(frames(sessionDir).some((frame) => frame.event.interrupted !== undefined)).toBe(false);
      expect(readFileSync(target, "utf8")).toBe(decision === "allow" ? "APPROVED_BACKGROUND_CONTENT\n" : "ORIGINAL_APPROVAL_CONTENT\n");
      if (decision !== "allow") expect(approvalResult).toMatch(/denied|declined|rejected/i);
      expect(reportRequests).toHaveLength(0);
      expect(provider.requests.filter((request) => latestUser(parseChatRequest(request.body)) === B)).toHaveLength(1);
      expect(durableResults(sessionDir)).toEqual([]);
      bGate.release(B_FINAL);
      await active.waitForText(B_FINAL, TIMEOUT);
      await completed(sessionDir, B_FINAL);
      await active.waitForText(REPORT, TIMEOUT);
      await completed(sessionDir, REPORT);
      expect(reportRequests).toHaveLength(1);
      expect(attachedResults(sessionDir)).toHaveLength(1);
      expect(attachedResults(sessionDir)[0]!.host_reminder.id).toBe(`background:${basename(sessionDir)}:${turn.turn_id}:1`);
      expect(resultBody(attachedResults(sessionDir)[0]!)).toMatchObject({
        turn_id: turn.turn_id, request: aPrompt, outcome: "completed", final_reply: "BG_APPROVAL_A_SETTLED_609",
      });
      await quitCleanly(active, fixture);
    }, TIMEOUT * 3);
  }

  test("TUI kill and resume keeps its daemon background running without an interruption report", async () => {
    const fixture = workspace();
    const aGate = heldText();
    let aRequests = 0;
    let probeRequests = 0;
    let sessionDir: string | undefined;
    const reportRequests: ChatCompletionsRequest[] = [];
    const beforeSend: Reminder[][] = [];
    provider = startDynamicFakeProvider((body) => {
      const request = parseChatRequest(body);
      const user = latestUser(request);
      if (user === A) { aRequests++; return aGate.response; }
      if (user === B) return fakeProviderFinalText(B_FINAL);
      if (user === PROBE) return fakeProviderFinalText(`BG_LIVE_RESUME_PROBE_${++probeRequests}`);
      expect(user).toBe(AUTO_REPORT);
      reportRequests.push(request);
      beforeSend.push(durableResults(sessionDir!));
      return fakeProviderFinalText(REPORT);
    });
    const active = await launch(fixture, provider);
    await active.sendText(A);
    await until(() => aRequests === 1, "held A request before TUI death");
    sessionDir = await savedSession(fixture);
    await sendBackground(active, B);
    await active.waitForText(B_FINAL, TIMEOUT);
    await completed(sessionDir, B_FINAL);
    const beforeKill = backgroundByRequest(sessionDir, A)!;
    expect(beforeKill.state).toBe("running");
    expect(beforeKill.attachment).toBeNull();
    process.kill(active.processPid(), "SIGKILL");
    await active.waitForPane(() => active.paneStatus().dead, TIMEOUT);
    expect(readFileSync(fixture.stderr, "utf8")).toBe("");
    await active.kill();

    const resumedFixture = { ...fixture, stderr: join(root!, "live-background-resume.stderr.log") };
    const resumed = await launch(resumedFixture, provider, basename(sessionDir));
    await resumed.sendText(PROBE);
    await resumed.waitForText("BG_LIVE_RESUME_PROBE_1", TIMEOUT);
    await completed(sessionDir, "BG_LIVE_RESUME_PROBE_1");
    expect(backgroundByRequest(sessionDir, A)).toMatchObject({ turn_id: beforeKill.turn_id, state: "running", attachment: null });
    expect(aRequests).toBe(1);
    expect(reportRequests).toHaveLength(0);
    expect(durableResults(sessionDir)).toEqual([]);
    expect(frames(sessionDir).some((frame) => frame.event.interrupted !== undefined)).toBe(false);

    aGate.release(A_FINAL);
    await resumed.waitForText(REPORT, TIMEOUT);
    await completed(sessionDir, REPORT);
    expect(reportRequests).toHaveLength(1);
    expect(beforeSend[0]).toHaveLength(1);
    const reminder = beforeSend[0]![0]!;
    expect(reminder.host_reminder).toEqual({ kind: "background_turn_result", id: `background:${basename(sessionDir)}:${beforeKill.turn_id}:1` });
    expect(resultBody(reminder)).toMatchObject({ turn_id: beforeKill.turn_id, request: A, outcome: "completed", final_reply: A_FINAL, changed_files: [] });
    expectModelReminder(reportRequests[0]!, reminder);
    expect(attachedResults(sessionDir)).toEqual([reminder]);
    expect(aRequests).toBe(1);
    await quitCleanly(resumed, resumedFixture);
  }, TIMEOUT * 5);

  test("daemon kill and resume reports one interrupted background without replaying its work", async () => {
    const fixture = workspace();
    const aGate = heldText();
    const reportGate = heldText();
    let aRequests = 0;
    let probeRequests = 0;
    let sessionDir: string | undefined;
    const reportRequests: ChatCompletionsRequest[] = [];
    const beforeSend: Reminder[][] = [];
    provider = startDynamicFakeProvider((body) => {
      const request = parseChatRequest(body);
      const user = latestUser(request);
      if (user === A) { aRequests++; return aGate.response; }
      if (user === B) return fakeProviderFinalText(B_FINAL);
      if (user === PROBE) return fakeProviderFinalText(`BG_RESUMED_PROBE_${++probeRequests}`);
      expect(user).toBe(AUTO_REPORT);
      reportRequests.push(request);
      beforeSend.push(durableResults(sessionDir!));
      return reportRequests.length === 1 ? reportGate.response : fakeProviderFinalText("UNEXPECTED_INTERRUPTED_REPORT");
    });
    const active = await launch(fixture, provider);
    await active.sendText(A);
    await until(() => aRequests === 1, "held A request before process death");
    sessionDir = await savedSession(fixture);
    await sendBackground(active, B);
    await active.waitForText(B_FINAL, TIMEOUT);
    await completed(sessionDir, B_FINAL);
    const beforeKill = backgroundByRequest(sessionDir, A)!;
    expect(beforeKill.state).toBe("running");
    expect(beforeKill.attachment).toBeNull();
    process.kill(active.processPid(), "SIGKILL");
    await active.waitForPane(() => active.paneStatus().dead, TIMEOUT);
    expect(readFileSync(fixture.stderr, "utf8")).toBe("");
    await active.kill();
    // The TUI is a detachable client. Only death of the owning daemon makes
    // this durable running record an interrupted background on cold resume.
    await killTestDaemon(fixture.home);

    const resumedFixture = { ...fixture, stderr: join(root!, "interrupted-resume.stderr.log") };
    const resumed = await launch(resumedFixture, provider, basename(sessionDir), "full-access", "busy");
    await until(() => reportRequests.length === 1, "automatic interruption result on resume");
    const interrupted = backgroundByRequest(sessionDir, A)!;
    expect(interrupted.state).toBe("interrupted");
    expect(beforeSend[0]).toHaveLength(1);
    const reminder = beforeSend[0]![0]!;
    expect(reminder.host_reminder).toEqual({ kind: "background_turn_result", id: `background:${basename(sessionDir)}:${beforeKill.turn_id}:1` });
    expect(resultBody(reminder)).toMatchObject({ turn_id: beforeKill.turn_id, request: A, outcome: "interrupted", changed_files: [] });
    expect(resultBody(reminder).final_reply.length).toBeGreaterThan(0);
    expectModelReminder(reportRequests[0]!, reminder);
    expect(aRequests).toBe(1);
    reportGate.release("BG_INTERRUPTED_REPORT_710");
    await resumed.waitForText("BG_INTERRUPTED_REPORT_710", TIMEOUT);
    await completed(sessionDir, "BG_INTERRUPTED_REPORT_710");
    expect(attachedResults(sessionDir)).toEqual([reminder]);
    await quitCleanly(resumed, resumedFixture);
    await resumed.kill();

    const againFixture = { ...fixture, stderr: join(root!, "second-resume.stderr.log") };
    const again = await launch(againFixture, provider, basename(sessionDir));
    await again.sendText(PROBE);
    await again.waitForText("BG_RESUMED_PROBE_1", TIMEOUT);
    await completed(sessionDir, "BG_RESUMED_PROBE_1");
    expect(reportRequests).toHaveLength(1);
    expect(aRequests).toBe(1);
    expect(attachedResults(sessionDir)).toEqual([reminder]);
    expect(backgroundByRequest(sessionDir, A)!.attachment!.reminder_id).toBe(reminder.host_reminder.id);
    await quitCleanly(again, againFixture);
  }, TIMEOUT * 5);

  test("Ctrl+O refreshes background prose and its own edit diff without foreground resolver collisions", async () => {
    const fixture = workspace();
    const foreground = heldText();
    writeFileSync(join(fixture.cwd, "a-output.txt"), "BACKGROUND_DIFF_BEFORE\n");
    writeFileSync(join(fixture.cwd, "foreground-output.txt"), "FOREGROUND_DIFF_BEFORE\n");
    const firstParagraph = "BG_FORMATTED_FIRST_487: the background check finished.";
    const secondParagraph = 'BG_FORMATTED_SECOND_598: the "quoted" result is readable.';
    const answer = `# Background result\n\n**${firstParagraph}**\n\n${secondParagraph}`;
    let foregroundStarted = false;
    const reportRequests: ChatCompletionsRequest[] = [];
    provider = startDynamicFakeProvider((body) => {
      const request = parseChatRequest(body);
      const user = latestUser(request);
      if (user === A) {
        if (result(request, "bg-hold-a") === undefined) return advanceA(request);
        if (result(request, "bg-detail-edit") === undefined) {
          return fakeProviderToolCall("bg-detail-edit", "edit_file", {
            path: "a-output.txt", old_string: "BACKGROUND_DIFF_BEFORE", new_string: "BACKGROUND_DIFF_AFTER",
          });
        }
        return fakeProviderFinalText(answer);
      }
      if (user === B) {
        // Both roots allocate local full-diff marker 1. The background view
        // must use A's owned resolver rather than B's foreground marker.
        if (result(request, "bg-foreground-edit") === undefined) {
          return fakeProviderToolCall("bg-foreground-edit", "edit_file", {
            path: "foreground-output.txt", old_string: "FOREGROUND_DIFF_BEFORE", new_string: "FOREGROUND_DIFF_AFTER",
          });
        }
        foregroundStarted = true;
        return foreground.response;
      }
      expect(user).toBe(AUTO_REPORT);
      reportRequests.push(request);
      return fakeProviderFinalText(REPORT);
    });
    const active = await launch(fixture, provider);
    await active.sendText(A);
    await until(() => existsSync(join(fixture.cwd, "check-started")), "the background detail's held shell step");
    const sessionDir = await savedSession(fixture);
    await sendBackground(active, B);
    await until(() => foregroundStarted, "the independent foreground request");
    expect(readFileSync(join(fixture.cwd, "foreground-output.txt"), "utf8")).toBe("FOREGROUND_DIFF_AFTER\n");
    const turn = backgroundByRequest(sessionDir, A)!;
    expect(turn.state).toBe("running");
    await active.sendKeys("C-o");
    await active.waitForPane((pane) => pane.includes("Transcript") &&
      pane.includes("tab select") && pane.includes("esc close"), TIMEOUT);
    await active.sendKeys("Tab");
    await active.waitForPane((pane) => pane.split("\n").some((row) =>
      row.includes("› ") && row.includes(`Turn ${turn.turn_id}`)) && pane.includes("x cancel"), TIMEOUT);
    await active.sendKeys("Enter");
    const live = await active.waitForPane((pane) => pane.includes("esc back") && pane.includes("x cancel") &&
      pane.includes("held-check.sh") && pane.includes(TOOL_RESULT), TIMEOUT);
    expect(live).toContain("private-input.txt");
    expect(live).not.toContain("BG_ROOT_B");
    expect(live).not.toContain("Full saved result unavailable");

    // Complete A without leaving its open conversation. B remains held so an
    // automatic report cannot supply or duplicate the answer under inspection.
    writeFileSync(join(fixture.cwd, "check-release"), "finish the displayed background");
    await until(() => backgroundByRequest(sessionDir, A)?.state === "completed", "the displayed background's durable completion");
    const detail = await active.waitForPane((pane) => pane.includes("esc back") &&
      pane.includes(firstParagraph) && pane.includes(secondParagraph) && !pane.includes("x cancel"), TIMEOUT);
    expect(detail.split(firstParagraph)).toHaveLength(2);
    expect(detail.split(secondParagraph)).toHaveLength(2);
    const rows = detail.split("\n").map((row) => row.trim());
    const firstRow = rows.findIndex((row) => row.includes(firstParagraph));
    const secondRow = rows.findIndex((row) => row.includes(secondParagraph));
    expect(secondRow).toBeGreaterThan(firstRow + 1);
    expect(rows.slice(firstRow + 1, secondRow).some((row) => row === "")).toBe(true);
    expect(detail).not.toContain("**");
    expect(detail).not.toContain("\\n");
    expect(detail).not.toContain('\\"');
    expect(detail).not.toContain("final_reply");
    expect(detail).toContain("a-output.txt");
    expect(detail).toContain("- BACKGROUND_DIFF_BEFORE");
    expect(detail).toContain("+ BACKGROUND_DIFF_AFTER");
    expect(detail).not.toContain("FOREGROUND_DIFF_BEFORE");
    expect(detail).not.toContain("FOREGROUND_DIFF_AFTER");
    expect(readFileSync(join(fixture.cwd, "a-output.txt"), "utf8")).toBe("BACKGROUND_DIFF_AFTER\n");
    expect(backgroundByRequest(sessionDir, A)!.final_reply).toBe(answer);
    expect(reportRequests).toHaveLength(0);
    expect(durableResults(sessionDir)).toEqual([]);
    await active.sendKeys("Escape");
    await active.waitForText("enter open", TIMEOUT);
    await active.sendKeys("C-o");
    foreground.release(B_FINAL);
    await active.waitForText(REPORT, TIMEOUT);
    await completed(sessionDir, REPORT);
    expect(reportRequests).toHaveLength(1);
    expect(attachedResults(sessionDir).map(resultBody)).toMatchObject([
      { turn_id: turn.turn_id, request: A, outcome: "completed", final_reply: answer },
    ]);
    await quitCleanly(active, fixture);
  }, TIMEOUT * 4);

  test("Ctrl+O lists multiple backgrounds, cancels only the selected root, and Esc cancels only the foreground", async () => {
    const fixture = workspace();
    const aGate = heldText();
    const bGate = heldText();
    const cGate = heldText();
    const started = new Set<string>();
    let reportCount = 0;
    provider = startDynamicFakeProvider((body) => {
      const request = parseChatRequest(body);
      const user = latestUser(request);
      if (user === A) { started.add(A); return aGate.response; }
      if (user === B) { started.add(B); return bGate.response; }
      if (user === C) { started.add(C); return cGate.response; }
      expect(user).toBe(AUTO_REPORT);
      return fakeProviderFinalText(`BG_CANCEL_REPORT_${++reportCount}`);
    });
    const active = await launch(fixture, provider);
    await active.sendText(A);
    await until(() => started.has(A), "held first root");
    const sessionDir = await savedSession(fixture);
    await sendBackground(active, B);
    await until(() => started.has(B), "held second root");
    await sendBackground(active, C);
    await until(() => started.has(C), "held foreground root");
    const aRecord = backgroundByRequest(sessionDir, A)!;
    const bRecord = backgroundByRequest(sessionDir, B)!;
    expect(aRecord.state).toBe("running");
    expect(bRecord.state).toBe("running");
    expect(bRecord.turn_id).toBeGreaterThan(aRecord.turn_id);
    await active.waitForText("2 background  ctrl+o", TIMEOUT);
    await active.sendKeys("C-o");
    let list = await active.waitForPane((pane) => pane.includes("Transcript") && pane.includes("esc close") &&
      pane.includes("↑↓ scroll") && pane.includes("BG_ROOT_A") && pane.includes("BG_ROOT_B"), TIMEOUT);
    expect(list).toMatch(new RegExp(`turn ${aRecord.turn_id}\\b`, "i"));
    expect(list).toMatch(new RegExp(`turn ${bRecord.turn_id}\\b`, "i"));
    // Select by stable identity rather than assuming task-list order or count.
    const selectedA = new RegExp(`^.*›.*turn ${aRecord.turn_id}\\b.*$`, "im");
    for (let index = 0; index < 12 && !selectedA.test(list); index++) {
      await active.sendKeys("Tab");
      list = await active.capturePane();
    }
    expect(list).toMatch(selectedA);
    expect(list).toContain("x cancel");
    await active.sendKeys("Enter");
    const detail = await active.waitForPane((pane) => pane.includes("esc back") && pane.includes("x cancel") &&
      pane.includes(`Turn ${aRecord.turn_id}`) && pane.includes("BG_ROOT_A"), TIMEOUT);
    expect(detail).not.toContain("BG_ROOT_B");
    expect(detail).not.toContain("BG_ROOT_C");
    await active.sendKeys("Escape");
    await active.waitForPane((pane) => selectedA.test(pane) && pane.includes("enter open"), TIMEOUT);
    // Closing Ctrl+O abandons a pending cancel at every depth. A later `y`
    // after reopening must not act on the now-invisible confirmation.
    await active.sendKeys("x");
    await active.waitForText(`Cancel Turn ${aRecord.turn_id}? y/n`, TIMEOUT);
    await active.sendKeys("C-o");
    await active.waitForComposer(TIMEOUT);
    await active.sendKeys("C-o");
    await active.waitForPane((pane) => pane.includes("Transcript") &&
      pane.includes("tab select") && pane.includes("esc close"), TIMEOUT);
    await active.sendKeys("y");
    // Closing clears confirmation, not necessarily selection. Advancing twice
    // reaches the last of these two roots whether selection survived or not.
    const selectedB = new RegExp(`^.*›.*turn ${bRecord.turn_id}\\b.*$`, "im");
    for (let index = 0; index < 2; index++) await active.sendKeys("Tab");
    await active.waitForPane((pane) => selectedB.test(pane) && !pane.includes("y/n"), TIMEOUT);
    await active.sendKeys("BTab");
    await active.waitForPane((pane) => selectedA.test(pane) && pane.includes("x cancel"), TIMEOUT);
    expect(backgroundByRequest(sessionDir, A)!.state).toBe("running");
    expect(backgroundByRequest(sessionDir, B)!.state).toBe("running");
    expect(reportCount).toBe(0);
    expect(durableResults(sessionDir)).toEqual([]);
    await active.sendKeys("x");
    await active.waitForText(`Cancel Turn ${aRecord.turn_id}? y/n`, TIMEOUT);
    await active.sendKeys("y");
    await until(() => backgroundByRequest(sessionDir, A)?.state === "cancelled", "selected background cancellation");
    const cancelledList = await active.waitForPane((pane) => pane.includes("BG_ROOT_A") &&
      pane.includes(`Turn ${aRecord.turn_id}  cancelled`), TIMEOUT);
    expect(cancelledList).toContain(`Turn ${bRecord.turn_id}  running`);
    expect(backgroundByRequest(sessionDir, B)!.state).toBe("running");
    expect(reportCount).toBe(0);
    expect(durableResults(sessionDir)).toEqual([]);
    await active.sendKeys("Escape");
    await active.waitForComposer(TIMEOUT);
    await active.waitForText("1 background  ctrl+o", TIMEOUT);
    await active.sendInterruptEscapePair(TIMEOUT);
    await active.waitForText("What can reirin do differently?", TIMEOUT);
    await active.waitForText("BG_CANCEL_REPORT_1", TIMEOUT);
    await completed(sessionDir, "BG_CANCEL_REPORT_1");
    expect(backgroundByRequest(sessionDir, A)!.state).toBe("cancelled");
    expect(backgroundByRequest(sessionDir, B)!.state).toBe("running");
    expect(backgroundByRequest(sessionDir, C)).toBeUndefined();
    expect(frames(sessionDir).some((frame) => frame.event.user?.text === C)).toBe(true);
    expect(frames(sessionDir).some((frame) => frame.event.interrupted !== undefined)).toBe(true);
    expect(attachedResults(sessionDir).map(resultBody)).toMatchObject([{ turn_id: aRecord.turn_id, request: A, outcome: "cancelled" }]);

    // B still has its own live transport after both unrelated cancellations.
    bGate.release(B_FINAL);
    await active.waitForText("BG_CANCEL_REPORT_2", TIMEOUT);
    await completed(sessionDir, "BG_CANCEL_REPORT_2");
    expect(backgroundByRequest(sessionDir, B)!.state).toBe("completed");
    expect(attachedResults(sessionDir).map(resultBody)).toMatchObject([
      { turn_id: aRecord.turn_id, request: A, outcome: "cancelled" },
      { turn_id: bRecord.turn_id, request: B, outcome: "completed", final_reply: B_FINAL },
    ]);
    expect(reportCount).toBe(2);
    expect(provider.requests.filter((request) => latestUser(parseChatRequest(request.body)) === C)).toHaveLength(1);
    await quitCleanly(active, fixture);
  }, TIMEOUT * 4);
});

// Shared-session crash recovery belongs to this verification-only PGSO owner,
// not the startup training corpus. Both terminals use the real daemon socket.
describe.skipIf(!tmuxAvailable() || !["linux", "darwin"].includes(process.platform))("TUI shared daemon recovery", () => {
  test("two resume windows share live drafts and transcript, answer each other's permission, and retain an offline draft after daemon death", async () => {
    const held = heldFakeProviderFinalText();
    const gateway = startFakeProvider([
      () => held.response,
      fakeProviderToolCall("shared-window-write", "write_file", { path: "protected.txt", content: "APPROVED_IN_OTHER_WINDOW\n" }),
      fakeProviderFinalText("SHARED_PERMISSION_DONE"),
      fakeProviderFinalText("REATTACHED_TURN_DONE"),
    ]);
    const fixture = new DaemonFixture(gateway, { animations: "off" });
    const windows: TmuxSession[] = [];
    const stopped = new Set<number>();
    const stderrPaths = [join(fixture.home, "first.stderr.log"), join(fixture.home, "second.stderr.log")];
    const protectedPath = join(fixture.workspace, "protected.txt");
    let lockFd: number | undefined;
    let closeLockLibrary: (() => void) | undefined;

    const resumeWindows = () => {
      for (const pid of stopped) {
        process.kill(pid, "SIGCONT");
        stopped.delete(pid);
      }
    };
    const pauseWindows = async () => {
      for (const window of windows) {
        const pid = window.processPid();
        process.kill(pid, "SIGSTOP");
        stopped.add(pid);
      }
      await daemonUntil("both owned TUI processes stopped", () => [...stopped].every((pid) =>
        execFileSync("ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf8" }).trim().startsWith("T"),
      ));
    };
    const releaseLock = () => {
      if (lockFd !== undefined) {
        closeSync(lockFd);
        lockFd = undefined;
      }
    };

    try {
      writeFakeProviderSettings(fixture.home, gateway, { permission_mode: "ask", response_language_strict: false });
      writeFileSync(protectedPath, "ORIGINAL\n");
      for (const path of stderrPaths) writeFileSync(path, "");
      const daemon = await fixture.start();
      let observer = await fixture.connect();
      const sessionId = await fixture.create(observer);
      await observer.snapshot(sessionId);

      for (const [index, locale] of ["en", "zh"].entries()) {
        windows.push(await TmuxSession.create({
          cmd: `${quote(REIRIN)} --language ${locale} --resume ${quote(sessionId)}`,
          cwd: fixture.workspace,
          env: fixture.env,
          stderrPath: stderrPaths[index]!,
          width: 140,
          height: 50,
          startupWaitMs: 0,
          isolated: true,
        }));
      }
      const first = windows[0]!;
      const second = windows[1]!;
      await Promise.all(windows.map((window) => window.waitForComposer(TIMEOUT)));
      await daemonUntil("both resume windows attached to the one session", async () => {
        const sessions = array((await observer.request("_reirin/session/list")).sessions).map(object);
        return sessions.find((item) => item.session_id === sessionId)?.attached_clients === 3;
      });

      first.sendLiteralImmediate("SHARED_DRAFT_FROM_FIRST");
      await second.waitForPane((pane) => composerContains(pane, "SHARED_DRAFT_FROM_FIRST"), TIMEOUT);
      second.sendLiteralImmediate("_AND_SECOND");
      const sharedDraft = "SHARED_DRAFT_FROM_FIRST_AND_SECOND";
      await Promise.all(windows.map((window) => window.waitForPane((pane) => composerContains(pane, sharedDraft), TIMEOUT)));
      expect((await observer.snapshot(sessionId)).draft.text).toBe(sharedDraft);

      const firstSeq = (await observer.snapshot(sessionId)).seq;
      second.sendKeysImmediate(["Enter"]);
      await daemonUntil("one shared provider turn", () => gateway.requestCount() === 1);
      // The other window observes the submitted user block before the provider
      // is released, rather than learning the transcript only after reattach.
      await Promise.all(windows.map((window) => window.waitForPane((pane) => {
        const lines = pane.split("\n");
        const end = lines.findLastIndex(isComposerLine);
        if (end < 0) return false;
        let start = end;
        while (start > 0 && isComposerLine(lines[start - 1]!)) start--;
        if (!lines.slice(start, end + 1).every(isEmptyComposerLine)) return false;
        const committed = lines.slice(0, start).join("\n");
        return committed.split(sharedDraft).length === 2;
      }, TIMEOUT)));
      expect(lastUserPrompt(gateway.requests[0]!.body)).toBe(sharedDraft);
      held.release("SHARED_TRANSCRIPT_ONE");
      await Promise.all(windows.map((window) => window.waitForPane((pane) =>
        pane.includes("SHARED_TRANSCRIPT_ONE") && hasEmptyComposer(pane), TIMEOUT,
      )));
      expect((await observer.event(sessionId, (event) => event.type === "turn_finished", firstSeq)).outcome).toBe("completed");

      const permissionSeq = (await observer.snapshot(sessionId)).seq;
      await first.sendText("APPROVE_SHARED_WRITE");
      const pending = object((await observer.event(sessionId, (event) =>
        event.type === "interaction_opened" && object(event.interaction).kind === "permission", permissionSeq,
      )).interaction);
      await Promise.all([
        first.waitForPane((pane) => pane.includes("protected.txt") && pane.includes("Apply this change?"), TIMEOUT),
        second.waitForPane((pane) => pane.includes("protected.txt") && pane.includes("应用此更改？"), TIMEOUT),
      ]);
      expect(readFileSync(protectedPath, "utf8")).toBe("ORIGINAL\n");
      // Only the second window answers the permission requested by the first.
      second.sendKeysImmediate(["1"]);
      const resolved = await observer.event(sessionId, (event) =>
        event.type === "interaction_resolved" && event.interaction_id === pending.interaction_id, permissionSeq,
      );
      expect(resolved.resolution).toBe("answered");
      expect((await observer.event(sessionId, (event) => event.type === "turn_finished", permissionSeq)).outcome).toBe("completed");
      await Promise.all(windows.map((window) => window.waitForPane((pane) =>
        pane.includes("SHARED_PERMISSION_DONE") && hasEmptyComposer(pane) &&
        !pane.includes("Apply this change?") && !pane.includes("应用此更改？"), TIMEOUT,
      )));
      expect(readFileSync(protectedPath, "utf8")).toBe("APPROVED_IN_OTHER_WINDOW\n");
      expect((await observer.snapshot(sessionId)).interactions).toEqual([]);
      expect(gateway.requestCount()).toBe(3);

      first.sendLiteralImmediate("SURVIVING_DRAFT");
      await second.waitForPane((pane) => composerContains(pane, "SURVIVING_DRAFT"), TIMEOUT);
      expect((await observer.snapshot(sessionId)).draft.text).toBe("SURVIVING_DRAFT");

      // io_mod.acquireTimedAdvisoryLock uses File.tryLock, which is flock on
      // Linux and macOS. Hold that same inode, not a substitute fcntl lock.
      // Pause only these owned terminals while changing the lock holder so
      // their native auto-launchers cannot race the controlled daemon restart.
      const native = dlopen(process.platform === "darwin" ? "/usr/lib/libSystem.B.dylib" : "libc.so.6", {
        flock: { args: ["i32", "i32"], returns: "i32" },
      });
      closeLockLibrary = () => native.close();
      lockFd = openSync(join(fixture.runtimeDir, "daemon.lock"), "r+");
      const LOCK_EX_NB = 2 | 4;
      expect(native.symbols.flock(lockFd, LOCK_EX_NB)).toBe(-1);
      await pauseWindows();
      daemon.process.kill("SIGKILL");
      await bounded(daemon.process.exited, "killed daemon process exit");
      expect(await daemon.stdout).toBe("");
      expect(await daemon.stderr).toBe("");
      expect(native.symbols.flock(lockFd, LOCK_EX_NB)).toBe(0);
      resumeWindows();

      const [englishOutage, chineseOutage] = await Promise.all([
        first.waitForText("Reconnecting to the reirin daemon. Your draft is kept.", TIMEOUT),
        second.waitForText("正在重新连接 reirin 守护进程，草稿已保留。", TIMEOUT),
      ]);
      expect(composerContains(englishOutage, "SURVIVING_DRAFT")).toBe(true);
      expect(composerContains(chineseOutage, "SURVIVING_DRAFT")).toBe(true);
      expect(chineseOutage).not.toMatch(/[Rr]econnecting/);
      first.sendLiteralImmediate("_EDITED_OFFLINE");
      const retainedDraft = "SURVIVING_DRAFT_EDITED_OFFLINE";
      await first.waitForPane((pane) => composerContains(pane, retainedDraft), TIMEOUT);
      expect(composerContains(await second.capturePane(), "SURVIVING_DRAFT")).toBe(true);
      expect(gateway.requestCount()).toBe(3);

      await pauseWindows();
      releaseLock();
      const replacement = await fixture.start();
      // SIGKILL leaves the old socket path behind; existence alone is not
      // evidence the replacement has accepted and initialized a connection.
      await daemonUntil("replacement daemon accepts a real client", async () => {
        if (replacement.process.exitCode !== null) throw new Error(`replacement daemon exited ${replacement.process.exitCode}: ${await replacement.stderr}`);
        try { observer = await fixture.connect(); return true; }
        catch (error) {
          if (["ECONNREFUSED", "ENOENT"].includes((error as NodeJS.ErrnoException).code ?? "")) return false;
          throw error;
        }
      });
      await observer.snapshot(sessionId);
      resumeWindows();
      await daemonUntil("both terminals reattached with the offline edit", async () => {
        const snapshot = await observer.snapshot(sessionId);
        return snapshot.session.attached_clients === 3 && snapshot.draft.text === retainedDraft;
      });
      await Promise.all(windows.map((window) => window.waitForPane((pane) =>
        composerContains(pane, retainedDraft) && !/[Rr]econnecting|重新连接/.test(pane), TIMEOUT,
      )));

      const recoveredSeq = (await observer.snapshot(sessionId)).seq;
      second.sendKeysImmediate(["Enter"]);
      await Promise.all(windows.map((window) => window.waitForPane((pane) =>
        pane.includes("REATTACHED_TURN_DONE") && hasEmptyComposer(pane), TIMEOUT,
      )));
      expect((await observer.event(sessionId, (event) => event.type === "turn_finished", recoveredSeq)).outcome).toBe("completed");
      expect(gateway.requestCount()).toBe(4);
      expect(lastUserPrompt(gateway.requests[3]!.body)).toBe(retainedDraft);
      expect((await observer.snapshot(sessionId)).draft.text).toBe("");
      for (const window of windows) {
        const transcript = await window.captureFullScrollback();
        expect(transcript).toContain("SHARED_TRANSCRIPT_ONE");
        expect(transcript).toContain("SHARED_PERMISSION_DONE");
        expect(transcript).toContain("REATTACHED_TURN_DONE");
        await window.sendText("/quit");
      }
      await daemonUntil("both resumed TUIs exit cleanly", () => windows.every((window) => {
        const status = window.paneStatus();
        return status.dead && status.status === 0;
      }));
      for (const path of stderrPaths) expect(readFileSync(path, "utf8")).toBe("");
      // Each interactive window may warm the picker catalog; see quitCleanly.
      expect(gateway.unexpectedRequests.filter(({ method, path }) => method !== "GET" || path !== "/v1/models")).toEqual([]);
      expect(gateway.classifierRequests).toHaveLength(0);
      await observer.request("_reirin/daemon/stop", { force: true });
      await fixture.cleanExit(replacement);
    } finally {
      for (const pid of stopped) {
        try { process.kill(pid, "SIGCONT"); } catch { /* It may already have exited on the failing path. */ }
      }
      try { await Promise.all(windows.map((window) => window.kill())); }
      finally {
        try { releaseLock(); closeLockLibrary?.(); }
        finally {
          try { await fixture.dispose(); }
          finally { held.dispose(); gateway.stop(); }
        }
      }
    }
    expect(existsSync(fixture.home)).toBe(false);
    // The first daemon is SIGKILLed: a signalled exit leaves exitCode null.
    expect(fixture.children.every((child) => child.process.exitCode !== null || child.process.signalCode !== null)).toBe(true);
    expect(windows.every((window) => !window.isAlive())).toBe(true);
  }, 120_000);

  test("two windows typing at once keep every character, and one simultaneous Enter sends one turn", async () => {
    const gateway = startFakeProvider([fakeProviderFinalText("CONCURRENT_SEND_DONE")]);
    const fixture = new DaemonFixture(gateway, { animations: "off" });
    const windows: TmuxSession[] = [];
    const stopped = new Set<number>();
    const stderrPaths = [join(fixture.home, "first.stderr.log"), join(fixture.home, "second.stderr.log")];
    const resumeWindows = () => {
      for (const pid of stopped) {
        process.kill(pid, "SIGCONT");
        stopped.delete(pid);
      }
    };
    // Stopped TUIs leave keys queued in their terminals, so both windows read
    // their input in one burst against the same shared revision.
    const pauseWindows = async () => {
      for (const window of windows) {
        const pid = window.processPid();
        process.kill(pid, "SIGSTOP");
        stopped.add(pid);
      }
      await daemonUntil("both owned TUI processes stopped", () => [...stopped].every((pid) =>
        execFileSync("ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf8" }).trim().startsWith("T"),
      ));
    };

    try {
      writeFakeProviderSettings(fixture.home, gateway, { permission_mode: "full-access", response_language_strict: false });
      for (const path of stderrPaths) writeFileSync(path, "");
      const daemon = await fixture.start();
      const observer = await fixture.connect();
      const sessionId = await fixture.create(observer, "full-access");
      for (const path of stderrPaths) {
        windows.push(await TmuxSession.create({
          cmd: `${quote(REIRIN)} --language en --resume ${quote(sessionId)}`,
          cwd: fixture.workspace,
          env: fixture.env,
          stderrPath: path,
          width: 140,
          height: 50,
          startupWaitMs: 0,
          isolated: true,
        }));
      }
      const [first, second] = [windows[0]!, windows[1]!];
      await Promise.all(windows.map((window) => window.waitForComposer(TIMEOUT)));
      await daemonUntil("both windows attached to the one session", async () => {
        const sessions = array((await observer.request("_reirin/session/list")).sessions).map(object);
        return sessions.find((item) => item.session_id === sessionId)?.attached_clients === 3;
      });

      // Both windows append to the same synced base at once.
      first.sendLiteralImmediate("BASE_");
      await second.waitForPane((pane) => composerContains(pane, "BASE_"), TIMEOUT);
      await pauseWindows();
      first.sendLiteralImmediate("abcdefgh");
      second.sendLiteralImmediate("WXYZ");
      resumeWindows();
      const merged = ["BASE_abcdefghWXYZ", "BASE_WXYZabcdefgh"];
      await daemonUntil("the shared draft keeps both typists' characters", async () =>
        merged.includes((await observer.snapshot(sessionId)).draft.text));
      const draft = (await observer.snapshot(sessionId)).draft.text;
      await Promise.all(windows.map((window) => window.waitForPane((pane) => composerContains(pane, draft), TIMEOUT)));

      // Both windows press Enter on that same draft at once.
      const sendSeq = (await observer.snapshot(sessionId)).seq;
      await pauseWindows();
      first.sendKeysImmediate(["Enter"]);
      second.sendKeysImmediate(["Enter"]);
      resumeWindows();
      expect((await observer.event(sessionId, (event) => event.type === "turn_finished", sendSeq)).outcome).toBe("completed");
      await Promise.all(windows.map((window) => window.waitForPane((pane) =>
        pane.includes("CONCURRENT_SEND_DONE") && hasEmptyComposer(pane), TIMEOUT,
      )));
      const panes = await Promise.all(windows.map((window) => window.captureFullScrollback()));
      expect(panes.filter((pane) => pane.includes("Another window already sent this prompt."))).toHaveLength(1);
      for (const pane of panes) {
        expect(pane.split(draft)).toHaveLength(2);
        expect(pane).not.toMatch(/[Ss]ession busy|SessionBusy/);
      }
      expect(gateway.requestCount()).toBe(1);
      expect(lastUserPrompt(gateway.requests[0]!.body)).toBe(draft);
      expect((await observer.snapshot(sessionId)).draft.text).toBe("");

      for (const window of windows) await window.sendText("/quit");
      await daemonUntil("both TUIs exit cleanly", () => windows.every((window) => {
        const status = window.paneStatus();
        return status.dead && status.status === 0;
      }));
      for (const path of stderrPaths) expect(readFileSync(path, "utf8")).toBe("");
      expect(gateway.unexpectedRequests.filter(({ method, path }) => method !== "GET" || path !== "/v1/models")).toEqual([]);
      await observer.request("_reirin/daemon/stop", { force: true });
      await fixture.cleanExit(daemon);
    } finally {
      for (const pid of stopped) {
        try { process.kill(pid, "SIGCONT"); } catch { /* It may already have exited on the failing path. */ }
      }
      try { await Promise.all(windows.map((window) => window.kill())); }
      finally {
        try { await fixture.dispose(); }
        finally { gateway.stop(); }
      }
    }
    expect(existsSync(fixture.home)).toBe(false);
  }, 120_000);
});
