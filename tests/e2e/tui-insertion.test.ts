import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN } from "../evals/eval-helpers";
import { readSessionEvents } from "./session-fixtures";
import {
  chatCompletionSseText,
  chatContentText,
  composerContains,
  fakeProviderFinalText,
  lastNonReminderMessage,
  parseChatRequest,
  startDynamicFakeProvider,
  stripTurnContext,
  TmuxSession,
  tmuxAvailable,
  type ChatCompletionsRequest,
  type FakeProvider,
} from "./tmux-helpers";

// REIRIN_TEST_PRODUCT_EXE selects another build, such as a PGSO candidate.
const PRODUCT_EXE = REIRIN_BIN;
const TIMEOUT = 20_000;
const STOP_FINISH = { type: "finish", finishReason: { unified: "stop", raw: "stop" } };
const TOOL_FINISH = { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } };
const PROMPT = "INS_ROOT_PROMPT: explain the module layout.";
// The renderer holds an unfinished paragraph back, so the head ends in a
// blank line, matching the other held visible-prefix fixtures.
const HEAD = "INS_FIRST_REPLY_HEAD\n\n";
const TAIL = "INS_FIRST_REPLY_TAIL";
const STEERING_WRAPPER = "<user_steering>\n" +
  "Apply this live user update to the current task. Continue working unless the user asks you to stop, the task is complete, or a genuine blocker prevents progress.\n\n";
const AUTO_REPORT = "Report the completed background turns and subagent results to the user.";

let root: string | null = null;
let session: TmuxSession | null = null;
let provider: FakeProvider | null = null;
const holds: HeldStream[] = [];

afterEach(async () => {
  if (session) await session.kill();
  session = null;
  for (const held of holds.splice(0)) held.dispose();
  provider?.stop();
  provider = null;
  if (root) rmSync(root, { recursive: true, force: true });
  root = null;
});

// Observations cross into a separate native process and its atomic file
// publications, which fake JS time cannot drive. Poll the condition, never a
// guessed delay; the deadline only diagnoses a failure.
async function until(predicate: () => boolean, description: string): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for ${description}`);
}

type HeldStream = {
  started: boolean;
  cancelled: boolean;
  response(): Response;
  release(events: object[]): void;
  dispose(): void;
};

// A provider response that streams HEAD, then stays open until the test
// releases the rest of the reply. A client cancel is recorded, so a test can
// prove the stream was or was not cut. The native client reads a real socket,
// so SSE comments keep the held connection from looking idle; fake timers
// cannot stand in for that wire activity.
function heldStream(): HeldStream {
  const encoder = new TextEncoder();
  let controller: ReadableStreamDefaultController<Uint8Array> | undefined;
  let timer: Timer | undefined;
  let closed = false;
  let pending: object[] | undefined;
  const held: HeldStream = {
    started: false,
    cancelled: false,
    response() {
      return new Response(new ReadableStream<Uint8Array>({
        start(value) {
          controller = value;
          held.started = true;
          value.enqueue(encoder.encode(chatCompletionSseText([{ type: "text-delta", id: "held", delta: HEAD }])));
          timer = setInterval(() => {
            if (!closed) value.enqueue(encoder.encode(": held-insertion\n\n"));
          }, 50);
          if (pending !== undefined) held.release(pending);
        },
        cancel() {
          closed = true;
          held.cancelled = true;
          clearInterval(timer);
        },
      }), { headers: { "content-type": "text/event-stream" } });
    },
    release(events) {
      if (closed) return;
      if (controller === undefined) {
        pending = events;
        return;
      }
      closed = true;
      clearInterval(timer);
      controller.enqueue(encoder.encode(`${chatCompletionSseText(events)}data: [DONE]\n\n`));
      controller.close();
    },
    dispose() {
      if (closed) return;
      closed = true;
      clearInterval(timer);
      controller?.close();
    },
  };
  holds.push(held);
  return held;
}

function userTexts(request: ChatCompletionsRequest): string[] {
  return request.messages.filter((message) => message.role === "user")
    .map((message) => stripTurnContext(chatContentText(message.content)));
}

// The automatic background report request is itself a host reminder; treat
// it as the request text so the reminder filter still skips other notes.
function latestUser(request: ChatCompletionsRequest): string {
  const users = request.messages.filter((message) => message.role === "user").map((message) => {
    const text = stripTurnContext(chatContentText(message.content));
    return { ...message, content: text === `<system-reminder>\n${AUTO_REPORT}\n</system-reminder>` ? AUTO_REPORT : text };
  });
  return chatContentText(lastNonReminderMessage(users)?.content);
}

function steeringMessages(request: ChatCompletionsRequest): string[] {
  return request.messages.filter((message) => message.role === "user" &&
    chatContentText(message.content).includes("<user_steering>")).map((message) => chatContentText(message.content));
}

type Frame = { seq: number; event: {
  user?: { text: string };
  assistant?: { text: string };
  steering?: { text: string; root_user_authority?: boolean; delivery?: string; created_at_ms?: number; host_reminder?: { id: string; kind: string } };
  interrupted?: unknown;
  turn_completed?: unknown;
} };

function frames(sessionDir: string): Frame[] {
  return readSessionEvents(sessionDir).toString("utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
}

function userFrames(sessionDir: string): string[] {
  return frames(sessionDir).flatMap((frame) => frame.event.user ? [frame.event.user.text] : []);
}

function findSession(home: string): string | undefined {
  const sessions = join(home, ".reirin", "sessions");
  if (!existsSync(sessions)) return undefined;
  const entries = readdirSync(sessions, { withFileTypes: true }).filter((entry) => entry.isDirectory());
  expect(entries.length).toBeLessThanOrEqual(1);
  return entries[0] === undefined ? undefined : join(sessions, entries[0].name);
}

async function savedSession(home: string): Promise<string> {
  await until(() => findSession(home) !== undefined, "saved root session");
  return findSession(home)!;
}

async function completed(sessionDir: string, reply: string): Promise<void> {
  await until(() => frames(sessionDir).some((frame) => frame.event.assistant?.text === reply), `committed reply ${reply}`);
}

function backgroundRecord(sessionDir: string, request: string): { turn_id: number; state: string } | undefined {
  const directory = join(sessionDir, "background", "turns");
  if (!existsSync(directory)) return undefined;
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    if (!entry.isDirectory() || !/^\d+$/.test(entry.name)) continue;
    const path = join(directory, entry.name, "record.json");
    if (!existsSync(path)) continue;
    const record = JSON.parse(readFileSync(path, "utf8"));
    if (record.request === request) return record;
  }
  return undefined;
}

type Fixture = { home: string; cwd: string; stderr: string };

function workspace(): Fixture {
  root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-insertion-")));
  const home = join(root, "home");
  const cwd = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(cwd);
  writeFileSync(join(cwd, "notes.txt"), "INS_NOTES_CONTENT\n");
  return { home, cwd, stderr: join(root, "stderr.log") };
}

async function launch(fixture: Fixture, gateway: FakeProvider): Promise<TmuxSession> {
  session = await TmuxSession.create({
    cmd: `'${PRODUCT_EXE.replaceAll("'", "'\\''")}'`,
    cwd: fixture.cwd,
    stderrPath: fixture.stderr,
    isolated: true,
    remainOnExit: true,
    width: 140,
    height: 44,
    env: gateway.env(fixture.home, {
      sandbox: "none", progress_intents: false, permission_mode: "full-access",
    }),
  });
  await session.waitForStableComposer(TIMEOUT);
  return session;
}

// Starts PROMPT and returns once its held reply is streaming: the provider
// opened the response and the footer shows the live answer activity.
async function startHeldTurn(active: TmuxSession, held: HeldStream): Promise<void> {
  await active.sendText(PROMPT);
  await until(() => held.started, "held first provider stream");
  await active.waitForText("Answering", TIMEOUT);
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

// Row index of the first transcript or composer line containing `text`,
// ignoring pending-area preview rows.
function rowOf(pane: string, text: string): number {
  return pane.split("\n").findIndex((line) => line.includes(text) && !line.trimStart().startsWith("┋"));
}

function hasPendingArea(pane: string): boolean {
  return pane.includes("Steering  ") || pane.includes("After turn  ");
}

describe.skipIf(!tmuxAvailable())("TUI insertion into the running root", () => {
  test("Enter mid-stream queues steering, keeps the stream, and delivers it wrapped in the same turn", async () => {
    const fixture = workspace();
    const held = heldStream();
    const steer = "INS_ENTER_STEER: also mention the tests.";
    const ack = "INS_ENTER_STEER_APPLIED_418";
    const requests: ChatCompletionsRequest[] = [];
    provider = startDynamicFakeProvider((body) => {
      const request = parseChatRequest(body);
      requests.push(request);
      if (requests.length === 1) return held.response();
      return fakeProviderFinalText(requests.length === 2 ? ack : "INS_UNEXPECTED_REQUEST");
    });
    const active = await launch(fixture, provider);
    await startHeldTurn(active, held);
    const sessionDir = await savedSession(fixture.home);

    await active.sendText(steer);
    await active.waitForPane((pane) => pane.includes("Steering  1") && pane.includes(`┋ 1. ${steer}`), TIMEOUT);
    expect(requests).toHaveLength(1);
    expect(held.cancelled).toBe(false);

    held.release([{ type: "text-delta", id: "held", delta: TAIL }, STOP_FINISH]);
    await active.waitForText(ack, TIMEOUT);
    await completed(sessionDir, ack);
    expect(held.cancelled).toBe(false);
    expect(requests).toHaveLength(2);
    const next = requests[1]!;
    // The first reply arrived in full before the steering message.
    const firstReply = next.messages.findIndex((message) => message.role === "assistant" &&
      chatContentText(message.content).includes(TAIL));
    expect(firstReply).toBeGreaterThanOrEqual(0);
    expect(chatContentText(next.messages[firstReply]!.content)).toContain(HEAD.trim());
    expect(steeringMessages(next)).toEqual([`${STEERING_WRAPPER}${steer}\n</user_steering>`]);
    const steeringIndex = next.messages.findIndex((message) => chatContentText(message.content).includes("<user_steering>"));
    expect(steeringIndex).toBeGreaterThan(firstReply);
    expect(userTexts(next).filter((text) => text === PROMPT)).toHaveLength(1);

    expect(userFrames(sessionDir)).toEqual([PROMPT]);
    expect(frames(sessionDir).flatMap((frame) => frame.event.steering?.root_user_authority ? [frame.event.steering] : []))
      .toEqual([{ text: steer, delivery: "root_user", root_user_authority: true, created_at_ms: expect.any(Number) }]);
    expect(frames(sessionDir).some((frame) => frame.event.interrupted !== undefined)).toBe(false);
    expect(frames(sessionDir).filter((frame) => frame.event.turn_completed !== undefined)).toHaveLength(1);
    expect(backgroundRecord(sessionDir, PROMPT)).toBeUndefined();

    const pane = await active.waitForPane((candidate) => !hasPendingArea(candidate) &&
      rowOf(candidate, TAIL) >= 0 && rowOf(candidate, steer) > rowOf(candidate, TAIL) &&
      rowOf(candidate, ack) > rowOf(candidate, steer), TIMEOUT);
    expect(rowOf(pane, HEAD.trim())).toBeLessThan(rowOf(pane, steer));
    expect(pane).not.toContain("continues in the background");
    expect(pane).not.toContain("<user_steering>");
    await quitCleanly(active, fixture);
  }, TIMEOUT * 3);

  for (const key of ["Ctrl+Q", "Kitty Ctrl+Enter"] as const) {
    test(`${key} queues a follow-up delivered as plain user input only after the final reply`, async () => {
      const fixture = workspace();
      const held = heldStream();
      const followUp = `INS_FOLLOW_UP_${key === "Ctrl+Q" ? "CTRL_Q" : "KITTY"}: now summarize it.`;
      const finalReply = "INS_FIRST_FINAL_REPLY_527";
      const followReply = "INS_FOLLOW_UP_ANSWERED_639";
      const requests: ChatCompletionsRequest[] = [];
      provider = startDynamicFakeProvider((body) => {
        const request = parseChatRequest(body);
        requests.push(request);
        if (requests.length === 1) return held.response();
        if (requests.length === 2) return fakeProviderFinalText(finalReply);
        return fakeProviderFinalText(requests.length === 3 ? followReply : "INS_UNEXPECTED_REQUEST");
      });
      const active = await launch(fixture, provider);
      await startHeldTurn(active, held);
      const sessionDir = await savedSession(fixture.home);

      await active.sendLiteral(followUp);
      if (key === "Ctrl+Q") await active.sendKeys("C-q");
      else await active.sendHexBytes(["1b", "5b", "31", "33", "3b", "35", "75"]);
      await active.waitForPane((pane) => pane.includes("After turn  1") && pane.includes(`┋ 1. ${followUp}`) &&
        !pane.includes("Steering  "), TIMEOUT);
      expect(requests).toHaveLength(1);

      // A tool step keeps the turn running: the follow-up must wait through
      // this model boundary and arrive only when the turn would end.
      held.release([
        { type: "tool-call", toolCallId: "ins-read", toolName: "read_file", input: { path: "notes.txt" } },
        TOOL_FINISH,
      ]);
      await active.waitForText(followReply, TIMEOUT);
      await completed(sessionDir, followReply);
      expect(held.cancelled).toBe(false);
      expect(requests).toHaveLength(3);
      const toolStep = JSON.stringify(requests[1]!.messages);
      expect(toolStep).toContain("INS_NOTES_CONTENT");
      expect(toolStep).not.toContain(followUp);

      const delivery = requests[2]!;
      const index = delivery.messages.findIndex((message) => message.role === "user" &&
        stripTurnContext(chatContentText(message.content)) === followUp);
      expect(index).toBeGreaterThan(0);
      expect(delivery.messages[index - 1]!.role).toBe("assistant");
      expect(chatContentText(delivery.messages[index - 1]!.content)).toBe(finalReply);
      expect(JSON.stringify(delivery.messages)).not.toContain("<user_steering>");
      expect(userTexts(delivery).filter((text) => text === PROMPT)).toHaveLength(1);

      // Same root: one user request, one completion, no background handoff.
      // The follow-up's durable lane is the raw root-user authority lane.
      const events = frames(sessionDir);
      const persisted = events.filter((frame) => (frame.event.steering?.text ?? frame.event.user?.text) === followUp);
      expect(persisted).toHaveLength(1);
      expect(userFrames(sessionDir).filter((text) => text !== followUp)).toEqual([PROMPT]);
      const completions = events.filter((frame) => frame.event.turn_completed !== undefined);
      expect(completions).toHaveLength(1);
      expect(completions[0]!.seq).toBeGreaterThan(persisted[0]!.seq);
      expect(events.some((frame) => frame.event.interrupted !== undefined)).toBe(false);
      expect(backgroundRecord(sessionDir, PROMPT)).toBeUndefined();

      const pane = await active.waitForPane((candidate) => !hasPendingArea(candidate) &&
        rowOf(candidate, finalReply) >= 0 && rowOf(candidate, followUp) > rowOf(candidate, finalReply) &&
        rowOf(candidate, followReply) > rowOf(candidate, followUp), TIMEOUT);
      expect(pane).not.toContain("continues in the background");
      expect(await active.captureFullScrollback()).not.toContain("continues in the background");
      await quitCleanly(active, fixture);
    }, TIMEOUT * 3);
  }

  test("Esc restores both queued messages to the composer in order and sends nothing further", async () => {
    const fixture = workspace();
    const held = heldStream();
    const first = "INS_ESC_FIRST_STEER";
    const second = "INS_ESC_SECOND_FOLLOW_UP";
    const probeReply = "INS_ESC_RESTORED_SUBMITTED_963";
    const requests: ChatCompletionsRequest[] = [];
    provider = startDynamicFakeProvider((body) => {
      const request = parseChatRequest(body);
      requests.push(request);
      if (requests.length === 1) return held.response();
      return fakeProviderFinalText(requests.length === 2 ? probeReply : "INS_UNEXPECTED_REQUEST");
    });
    const active = await launch(fixture, provider);
    await startHeldTurn(active, held);
    const sessionDir = await savedSession(fixture.home);

    await active.sendText(first);
    await active.waitForPane((pane) => pane.includes("Steering  1") && pane.includes(`┋ 1. ${first}`), TIMEOUT);
    await active.sendLiteral(second);
    await active.sendKeys("C-q");
    await active.waitForPane((pane) => pane.includes("Steering  1") && pane.includes("After turn  1") &&
      pane.includes(`┋ 1. ${second}`), TIMEOUT);

    await active.sendInterruptEscapePair(TIMEOUT);
    await until(() => held.cancelled, "foreground stream cancellation");
    await until(() => frames(sessionDir).some((frame) => frame.event.interrupted !== undefined), "durable interruption");
    const restored = await active.waitForPane((pane) => !hasPendingArea(pane) &&
      composerContains(pane, first) && rowOf(pane, second) > rowOf(pane, first), TIMEOUT);
    expect(restored).not.toContain(`┋ 1. ${first}`);
    expect(requests).toHaveLength(1);

    // Submitting the restored draft is the next and only provider request: a
    // queued continuation would have run first as its own request.
    await active.sendKeys("Enter");
    await active.waitForText(probeReply, TIMEOUT);
    await completed(sessionDir, probeReply);
    expect(requests).toHaveLength(2);
    // The interrupted turn's closing note may precede the restored text.
    expect(latestUser(requests[1]!).trimEnd().endsWith(`${first}\n\n${second}`)).toBe(true);
    expect(JSON.stringify(requests[1]!.messages).split(first)).toHaveLength(2);
    expect(JSON.stringify(requests[1]!.messages)).not.toContain("<user_steering>");
    expect(userFrames(sessionDir).map((text) => text.trim())).toEqual([PROMPT, `${first}\n\n${second}`]);
    // Style-setting host reminders use the steering log too; neither queued
    // user message may be delivered through that lane after Esc restores it.
    const steering = frames(sessionDir).flatMap((frame) => frame.event.steering ? [frame.event.steering] : []);
    expect(steering.filter((event) => event.host_reminder === undefined)).toEqual([]);
    expect(steering.some((event) => event.text.includes(first) || event.text.includes(second))).toBe(false);
    await quitCleanly(active, fixture);
    expect(requests).toHaveLength(2);
  }, TIMEOUT * 3);

  test("Up retracts the newest queued message for editing and the edit is delivered instead", async () => {
    const fixture = workspace();
    const held = heldStream();
    const first = "INS_UP_FIRST";
    const second = "INS_UP_SECOND";
    const edited = `${second}_EDITED`;
    const ack = "INS_UP_EDIT_APPLIED_174";
    const requests: ChatCompletionsRequest[] = [];
    provider = startDynamicFakeProvider((body) => {
      const request = parseChatRequest(body);
      requests.push(request);
      if (requests.length === 1) return held.response();
      return fakeProviderFinalText(requests.length === 2 ? ack : "INS_UNEXPECTED_REQUEST");
    });
    const active = await launch(fixture, provider);
    await startHeldTurn(active, held);
    const sessionDir = await savedSession(fixture.home);

    await active.sendText(first);
    await active.waitForPane((pane) => pane.includes("Steering  1"), TIMEOUT);
    await active.sendText(second);
    await active.waitForPane((pane) => pane.includes("Steering  2") && pane.includes(`┋ 1. ${first}`) &&
      pane.includes(`┋ 2. ${second}`), TIMEOUT);

    await active.sendKeys("Up");
    await active.waitForPane((pane) => pane.includes("Steering  1") && pane.includes(`┋ 1. ${first}`) &&
      !pane.includes("┋ 2.") && composerContains(pane, second), TIMEOUT);
    await active.sendLiteral("_EDITED");
    await active.sendKeys("Enter");
    await active.waitForPane((pane) => pane.includes("Steering  2") && pane.includes(`┋ 2. ${edited}`), TIMEOUT);
    expect(requests).toHaveLength(1);

    held.release([{ type: "text-delta", id: "held", delta: TAIL }, STOP_FINISH]);
    await active.waitForText(ack, TIMEOUT);
    await completed(sessionDir, ack);
    expect(held.cancelled).toBe(false);
    expect(requests).toHaveLength(2);
    const delivered = steeringMessages(requests[1]!).join("\n");
    expect(delivered.startsWith(STEERING_WRAPPER)).toBe(true);
    expect(delivered.indexOf(first)).toBeGreaterThanOrEqual(0);
    expect(delivered.indexOf(edited)).toBeGreaterThan(delivered.indexOf(first));
    expect(delivered.split(second)).toHaveLength(2);
    const steering = frames(sessionDir).flatMap((frame) => frame.event.steering ? [frame.event.steering.text] : []);
    expect(steering.join("\n").split(second)).toHaveLength(2);
    expect(steering.join("\n")).toContain(edited);
    expect(userFrames(sessionDir)).toEqual([PROMPT]);
    await quitCleanly(active, fixture);
  }, TIMEOUT * 3);
});
