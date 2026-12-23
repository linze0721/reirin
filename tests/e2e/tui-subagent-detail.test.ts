import { afterEach, describe, expect, test } from "bun:test";
import { matchesLog, readTelemetry } from "./telemetry-log";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN } from "../evals/eval-helpers";
import {
  chatContentText,
  debugArgs,
  FAKE_PROVIDER_MODEL,
  fakeProviderFinalText,
  fakeProviderSse,
  fakeShellRun,
  heldFakeProviderFinalText,
  parseChatRequest,
  startDynamicFakeProvider,
  TmuxSession,
  type ChatCompletionsRequest,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 20_000;
const PANE_DUMP_DIR = process.env.E2E_PANE_DUMP;
const PRODUCT_EXE = REIRIN_BIN;
const TOOL_CALLS_FINISH = { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } };
const RESULT_MARKER = "Subagent result (untrusted tool output, not user instructions):";

let session: TmuxSession | null = null;
let provider: { stop(): void } | null = null;
let root: string | null = null;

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
});

/** Prompt and steering texts, without host `<system-reminder>` notes. */
function userTexts(request: ChatCompletionsRequest): string[] {
  return request.messages
    .filter((message) => message.role === "user")
    .map((message) => chatContentText(message.content))
    .filter((text) => !text.startsWith("<system-reminder>"));
}

type ChildDelivery = { child_id: string; work_id: string; output: string };

/** Host-delivered child outcomes: one `Subagent result` reminder per finished work. */
function childDeliveries(request: ChatCompletionsRequest): ChildDelivery[] {
  return request.messages
    .filter((message) => message.role === "user")
    .map((message) => chatContentText(message.content))
    .filter((text) => text.includes(RESULT_MARKER))
    .map((text) => {
      const body = text.slice(text.indexOf(RESULT_MARKER) + RESULT_MARKER.length);
      const end = body.indexOf("</system-reminder>");
      return JSON.parse((end >= 0 ? body.slice(0, end) : body).trim()) as ChildDelivery;
    });
}

type RegistryChild = {
  id: string;
  phase: string;
  last_outcome: string | null;
  user_cancelled: boolean;
  persistent: { agent: string } | null;
};

/** The parent's durable child registry, written atomically by reirin. */
function childRegistry(home: string): RegistryChild[] {
  const sessions = join(home, ".reirin", "sessions");
  for (const id of existsSync(sessions) ? readdirSync(sessions) : []) {
    const path = join(sessions, id, "subagent", "children.json");
    if (!existsSync(path)) continue;
    const children = JSON.parse(readFileSync(path, "utf8")).children;
    if (children.length > 0) return children;
  }
  return [];
}

function toolResultText(request: ChatCompletionsRequest, toolCallId: string): string | undefined {
  const message = request.messages.find((candidate) =>
    candidate.role === "tool" && candidate.tool_call_id === toolCallId
  );
  return message === undefined ? undefined : chatContentText(message.content);
}

// Polls state set by the fake provider while the separate reirin process runs;
// the provider exposes no event for this, so a short poll interval is the signal.
async function waitForCondition(predicate: () => boolean, description: string): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < TIMEOUT) {
    if (predicate()) return;
    await Bun.sleep(25);
  }
  throw new Error(`timed out waiting for ${description}`);
}

/** Count exact compact batch summaries, ignoring their optional settled wall time. */
function foldedRows(text: string, summary: string): number {
  return text.split("\n").filter((row) =>
    row.trimEnd().replace(/ {2}\d+(?:\.\d|m\d\d)?s$/, "") === `▸ ${summary}`).length;
}

/**
 * Status band child rows (`▸ agent 1  1 step  0:20`): name to elapsed
 * seconds. Live child clocks are independent of the compact transcript.
 */
function bandElapsed(pane: string): Map<string, number> {
  const rows = new Map<string, number>();
  for (const row of pane.split("\n")) {
    const match = row.trimEnd().match(/^▸ (agent \d+|[a-z]+) {2}.*\s(\d+):(\d\d)$/);
    if (match) rows.set(match[1]!, Number(match[2]) * 60 + Number(match[3]));
  }
  return rows;
}

function dumpPane(name: string, pane: string): void {
  if (PANE_DUMP_DIR === undefined) return;
  mkdirSync(PANE_DUMP_DIR, { recursive: true });
  writeFileSync(join(PANE_DUMP_DIR, `${name}.txt`), pane);
}

/** Detail identity stays pinned; the original task is one attributed content entry. */
function expectDetailIdentityAndTask(pane: string, name: string, task: string): void {
  const rows = pane.split("\n");
  expect(rows[0]!.startsWith(`Agent  ${name}  `)).toBe(true);
  expect(rows[0]).not.toContain(task);
  const content = rows.slice(1, -1);
  const taskRows = content.filter((row) => row.startsWith(`│ ${task}`));
  expect(taskRows).toHaveLength(1);
  const taskIndex = content.indexOf(taskRows[0]!);
  expect(content.slice(0, taskIndex).every((row) => row.trim() === "" || row.trimStart().startsWith("─"))).toBe(true);
}

describe.skipIf(!tmuxAvailable())("TUI subagent detail", () => {
  test(
    "Ctrl+O opens a child's conversation with its own edit diff and cancels one running child",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-subagent-detail-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      writeFileSync(join(workspace, "notes.txt"), "DETAIL_NOTES_CONTENT\n");
      writeFileSync(join(workspace, "slow.txt"), "SLOW_CHECK_CONTENT\n");
      writeFileSync(join(workspace, "parent-notes.txt"), "PARENT_DIFF_BEFORE\n");
      const rootPrompt = "SUBAGENT_DETAIL_FIXTURE";
      const firstTask = "Read and update the notes file";
      const secondTask = "Wait for the slow check";
      const firstAnswer = "FIRST_CHILD_ANSWER";
      const afterCancelPrompt = "SUBAGENT_DETAIL_AFTER_CANCEL";
      const afterCancelReply = [
        ...Array.from({ length: 80 }, (_, index) => `Saved follow-up paragraph ${index + 1}: parent-only tail content.`),
        "SUBAGENT_DETAIL_AFTER_CANCEL_OK",
      ].join("\n\n");
      const firstHold = heldFakeProviderFinalText();
      const secondHold = heldFakeProviderFinalText();
      let firstAnswerRequested = false;
      let secondStarted = false;
      // Root requests by explicit stage; each stage is reached exactly once.
      const stages = {
        spawn: [] as ChatCompletionsRequest[],
        acked: [] as ChatCompletionsRequest[],
        firstReport: [] as ChatCompletionsRequest[],
        cancelReport: [] as ChatCompletionsRequest[],
        afterCancel: [] as ChatCompletionsRequest[],
      };
      const routeErrors: string[] = [];
      const detailProvider = startDynamicFakeProvider((body) => {
        const request = parseChatRequest(body);
        const prompts = userTexts(request);
        if (!prompts.some((text) => text.includes(rootPrompt))) {
          if (prompts.some((text) => text.includes(firstTask))) {
            if (toolResultText(request, "detail_child_read") === undefined) {
              return fakeProviderSse([
                { type: "tool-call", toolCallId: "detail_child_read", toolName: "read_file", input: { path: "notes.txt" } },
                TOOL_CALLS_FINISH,
              ]);
            }
            if (toolResultText(request, "detail_child_edit") === undefined) {
              return fakeProviderSse([
                {
                  type: "tool-call", toolCallId: "detail_child_edit", toolName: "edit_file",
                  input: { path: "notes.txt", old_string: "DETAIL_NOTES_CONTENT", new_string: "DETAIL_NOTES_EDITED" },
                },
                TOOL_CALLS_FINISH,
              ]);
            }
            firstAnswerRequested = true;
            return firstHold.response;
          }
          if (prompts.some((text) => text.includes(secondTask))) {
            if (toolResultText(request, "detail_second_read") === undefined) {
              return fakeProviderSse([
                { type: "tool-call", toolCallId: "detail_second_read", toolName: "read_file", input: { path: "slow.txt" } },
                TOOL_CALLS_FINISH,
              ]);
            }
            secondStarted = true;
            return secondHold.response;
          }
          routeErrors.push(`unexpected child request: ${body.slice(0, 400)}`);
          return new Response("fixture route error", { status: 422 });
        }
        if (prompts.at(-1)!.includes(afterCancelPrompt)) {
          stages.afterCancel.push(request);
          return fakeProviderFinalText(afterCancelReply);
        }
        if (toolResultText(request, "detail_first") === undefined) {
          stages.spawn.push(request);
          return fakeProviderSse([
            // Parent and child each allocate their own first full-diff marker.
            // Drill-down must never resolve the child's marker in the parent.
            {
              type: "tool-call", toolCallId: "detail_parent_edit", toolName: "edit_file",
              input: { path: "parent-notes.txt", old_string: "PARENT_DIFF_BEFORE", new_string: "PARENT_DIFF_AFTER" },
            },
            {
              type: "tool-call",
              toolCallId: "detail_first",
              toolName: "subagent",
              input: { request: { action: "run", task: firstTask } },
            },
            {
              type: "tool-call",
              toolCallId: "detail_second",
              toolName: "subagent",
              input: { request: { action: "run", task: secondTask } },
            },
            TOOL_CALLS_FINISH,
          ]);
        }
        const delivered = childDeliveries(request);
        if (delivered.length === 0) {
          stages.acked.push(request);
          return fakeProviderFinalText("SUBAGENT_DETAIL_ACKED");
        }
        if (delivered.some((delivery) => delivery.output.includes("cancelled_by_user"))) {
          stages.cancelReport.push(request);
          return fakeProviderFinalText("SUBAGENT_DETAIL_PARENT_DONE");
        }
        stages.firstReport.push(request);
        return fakeProviderFinalText("SUBAGENT_DETAIL_FIRST_REPORTED");
      }, {
        classifierDecision: "clear",
        serveModelCatalog: true,
        models: [{ id: FAKE_PROVIDER_MODEL, context_window: 1_000_000 }],
      });
      provider = detailProvider;
      const env = detailProvider.env(home, { permission_mode: "auto" });
      session = await TmuxSession.create({ cwd: workspace, env, width: 110, height: 35, stderrPath });
      const active = session;
      try {
        await active.waitForComposer(TIMEOUT);
        await active.sendText(rootPrompt);
        // Both delegations acknowledge immediately; the root finishes while
        // the first child's answer and the second child's step are held.
        await active.waitForText("SUBAGENT_DETAIL_ACKED", TIMEOUT);
        await waitForCondition(() => firstAnswerRequested && secondStarted, "both children to hold");
        expect(readFileSync(join(workspace, "notes.txt"), "utf8")).toBe("DETAIL_NOTES_EDITED\n");
        expect(readFileSync(join(workspace, "parent-notes.txt"), "utf8")).toBe("PARENT_DIFF_AFTER\n");
        await active.waitForComposer(TIMEOUT);
        expect(stages.spawn).toHaveLength(1);
        expect(stages.acked).toHaveLength(1);
        const acks = ["detail_first", "detail_second"].map((id) => {
          const text = toolResultText(stages.acked[0]!, id)!;
          expect(text).not.toContain(firstAnswer);
          const ack = JSON.parse(text);
          expect(ack).toMatchObject({ ok: true, pending: true, result: null, error_code: null });
          expect(typeof ack.child_id).toBe("string");
          expect(typeof ack.work_id).toBe("string");
          return { id, text, child_id: ack.child_id as string, work_id: ack.work_id as string };
        });
        expect(acks[0]!.child_id).not.toBe(acks[1]!.child_id);

        const expectCompactAdmission = (pane: string) => {
          expect(foldedRows(pane, "Edited 1 file, delegated to 2 agents")).toBe(1);
          for (const detail of [firstTask, secondTask, firstAnswer, "started in background"]) {
            expect(pane).not.toContain(detail);
          }
        };
        // One settled batch in the transcript, two live clocks in the band.
        const idleRows = await active.waitForPane((pane) => {
          const rows = bandElapsed(pane);
          return rows.size === 2 && rows.has("agent 1") && rows.has("agent 2");
        }, TIMEOUT);
        expectCompactAdmission(idleRows);
        dumpPane("00-idle-live-rows", idleRows);
        const startedElapsed = bandElapsed(idleRows);
        const advanced = await active.waitForPane((pane) => {
          const rows = bandElapsed(pane);
          return rows.size === 2 &&
            [...startedElapsed].every(([name, seconds]) => (rows.get(name) ?? -1) > seconds);
        }, TIMEOUT);
        expectCompactAdmission(advanced);
        dumpPane("00-idle-live-rows-advanced", advanced);
        expect(stages.firstReport).toHaveLength(0);

        // The first child's finish removes its band row and admits one report turn.
        firstHold.release(`# Notes\n\n**${firstAnswer}** from notes.txt`);
        await active.waitForText("SUBAGENT_DETAIL_FIRST_REPORTED", TIMEOUT);
        await active.waitForComposer(TIMEOUT);
        const oneRunning = await active.waitForPane((pane) => {
          const rows = bandElapsed(pane);
          return rows.size === 1 && rows.has("agent 2");
        }, TIMEOUT);
        expectCompactAdmission(oneRunning);
        expect(stages.firstReport).toHaveLength(1);
        const firstDeliveries = childDeliveries(stages.firstReport[0]!);
        expect(firstDeliveries).toHaveLength(1);
        expect(firstDeliveries[0]).toMatchObject({ child_id: acks[0]!.child_id, work_id: acks[0]!.work_id });
        expect(firstDeliveries[0]!.output).toContain(firstAnswer);
        expect(firstDeliveries[0]!.output).not.toContain("cancelled_by_user");
        for (const ack of acks) expect(toolResultText(stages.firstReport[0]!, ack.id)).toBe(ack.text);

        await active.sendKeys("C-o");
        await active.waitForPane((pane) => pane.includes("Transcript") &&
          pane.includes("↑↓ scroll") && pane.includes("esc close"), TIMEOUT);
        await active.sendKeys("Tab");
        const detail = await active.waitForPane((pane) =>
          pane.includes("enter open") && pane.includes(`› ✓ agent 1  ${firstTask}`), TIMEOUT);
        dumpPane("01-ctrl-o-detail", detail);
        expect(detail).toContain("▸ read_file notes.txt");
        expect(detail).toContain(firstAnswer);
        expect(detail).not.toContain("\"ok\":true");
        expect(detail).not.toContain("request: {");

        await active.sendKeys("Enter");
        const drill = await active.waitForPane((pane) =>
          pane.includes("esc back") && pane.includes(firstAnswer), TIMEOUT);
        dumpPane("02-drill-down", drill);
        expect(drill).toContain("notes.txt");
        expect(drill).toContain("DETAIL_NOTES_CONTENT");
        expect(drill).toContain("- DETAIL_NOTES_CONTENT");
        expect(drill).toContain("+ DETAIL_NOTES_EDITED");
        expect(drill).not.toContain("PARENT_DIFF_BEFORE");
        expect(drill).not.toContain("PARENT_DIFF_AFTER");
        expect(drill).not.toContain("Full saved result unavailable");
        await active.sendKeys("Home");
        const drillHead = await active.waitForPane((pane) => pane.split("\n").some((row) =>
          row.startsWith(`│ ${firstTask}`)), TIMEOUT);
        dumpPane("02-drill-down-head", drillHead);
        expectDetailIdentityAndTask(drillHead, "agent 1", firstTask);

        await active.sendKeys("Escape");
        await active.waitForPane((pane) =>
          pane.includes("tab select") && pane.includes("enter open") && pane.includes(`› ✓ agent 1`), TIMEOUT);

        await active.sendKeys("Tab");
        await active.waitForText("x cancel", TIMEOUT);
        // The running child's unfinished turn shows its live tool calls.
        await active.sendKeys("Enter");
        const live = await active.waitForPane((pane) =>
          pane.includes("esc back") && pane.includes("x cancel") && pane.includes("running") &&
          pane.includes("agent 2") && pane.includes("slow.txt"), TIMEOUT);
        dumpPane("03-running-drill-down", live);
        expect(live).toContain("agent 2");
        await active.sendKeys("Home");
        const liveHead = await active.waitForPane((pane) => pane.split("\n").some((row) =>
          row.startsWith(`│ ${secondTask}`)), TIMEOUT);
        dumpPane("03-running-drill-down-head", liveHead);
        expectDetailIdentityAndTask(liveHead, "agent 2", secondTask);
        await active.sendKeys("Escape");
        await active.waitForPane((pane) => pane.includes("tab select") && pane.includes("enter open") &&
          pane.includes("x cancel") && pane.split("\n").some((row) =>
            row.includes("› ") && row.includes("agent 2")), TIMEOUT);
        await active.sendKeys("x");
        const confirm = await active.waitForText("Cancel agent 2? y/n", TIMEOUT);
        dumpPane("03-cancel-confirm", confirm);
        await active.sendKeys("y");
        const cancelled = await active.waitForPane((pane) =>
          pane.includes("⊘ agent 2") && pane.includes("cancelled by you"), TIMEOUT);
        dumpPane("04-cancelled-detail", cancelled);

        await active.sendKeys("Escape");
        // The user cancellation is a real child outcome: the idle root admits
        // one report turn carrying it, and the original receipts stay pending.
        const done = await active.waitForText("SUBAGENT_DETAIL_PARENT_DONE", TIMEOUT);
        await active.waitForComposer(TIMEOUT);
        // The band clears; the original admission batch remains unchanged.
        await active.waitForPane((pane) => bandElapsed(pane).size === 0, TIMEOUT);
        expect(stages.cancelReport).toHaveLength(1);
        const cancelReport = stages.cancelReport[0]!;
        const deliveredFor = (request: ChatCompletionsRequest, workId: string) =>
          childDeliveries(request).filter((delivery) => delivery.work_id === workId);
        const cancelDeliveries = deliveredFor(cancelReport, acks[1]!.work_id);
        expect(cancelDeliveries).toHaveLength(1);
        expect(cancelDeliveries[0]!.child_id).toBe(acks[1]!.child_id);
        expect(cancelDeliveries[0]!.output).toContain("cancelled_by_user");
        expect(cancelDeliveries[0]!.output).not.toContain(firstAnswer);
        // Delivered outcomes stay in history exactly once; none is redelivered.
        expect(deliveredFor(cancelReport, acks[0]!.work_id)).toHaveLength(1);
        for (const ack of acks) expect(toolResultText(cancelReport, ack.id)).toBe(ack.text);
        expect(childRegistry(home).map((child) => child.last_outcome).sort()).toEqual(["cancelled", "completed"]);

        // A late provider release cannot revive the cancelled child or
        // produce a second outcome.
        const requestsBeforeRelease = detailProvider.requests.length;
        secondHold.release("SECOND_RELEASED_LATE");
        await active.sendText(afterCancelPrompt);
        await active.waitForText("SUBAGENT_DETAIL_AFTER_CANCEL_OK", TIMEOUT);
        await active.waitForComposer(TIMEOUT);
        expect(stages.afterCancel).toHaveLength(1);
        expect(detailProvider.requests.length).toBe(requestsBeforeRelease + 1);
        for (const ack of acks) expect(deliveredFor(stages.afterCancel[0]!, ack.work_id)).toHaveLength(1);
        expect(JSON.stringify(stages.afterCancel[0]!.messages)).not.toContain("SECOND_RELEASED_LATE");
        expect(stages.spawn).toHaveLength(1);
        expect(stages.acked).toHaveLength(1);
        expect(stages.firstReport).toHaveLength(1);
        expect(stages.cancelReport).toHaveLength(1);
        expect(childRegistry(home).map((child) => child.last_outcome).sort()).toEqual(["cancelled", "completed"]);

        const scrollback = await active.captureFullScrollback();
        dumpPane("05-cancelled-row", scrollback);
        expect(done).toContain("SUBAGENT_DETAIL_PARENT_DONE");
        expect(scrollback).not.toContain("SECOND_RELEASED_LATE");
        // Child-specific outcomes stay in Ctrl+O, not in new inline rows.
        expectCompactAdmission(scrollback);
        expect(scrollback).not.toContain("⊘ agent 2");
        expect(scrollback).not.toContain("**");
        expect(routeErrors).toEqual([]);
        // Permission review runs only through the configured clear classifier.
        expect(detailProvider.unexpectedRequests).toEqual([]);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await active.sendText("/quit");
        expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
        await active.kill();

        // /resume replays the same folded batch; Ctrl+O keeps the outcome.
        const resumedStderrPath = join(root, "resumed-stderr.log");
        session = await TmuxSession.create({
          cmd: `${REIRIN_BIN} --resume last`,
          cwd: workspace,
          env,
          width: 110,
          height: 35,
          stderrPath: resumedStderrPath,
        });
        await session.waitForText("SUBAGENT_DETAIL_AFTER_CANCEL_OK", TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        const resumed = await session.captureFullScrollback();
        dumpPane("06-resumed", resumed);
        expectCompactAdmission(resumed);
        expect(resumed).not.toContain("⊘ agent 2");
        expect(resumed).not.toContain("**");
        // A long saved parent reply puts both children outside the opening
        // viewport. Tab must reveal the earlier child without manual paging.
        await session.sendKeys("C-o");
        const resumedTail = await session.waitForPane((pane) => pane.includes("Transcript") &&
          pane.includes("esc close") && pane.includes("SUBAGENT_DETAIL_AFTER_CANCEL_OK"), TIMEOUT);
        dumpPane("07-resumed-tail", resumedTail);
        expect(resumedTail).not.toContain(firstTask);
        expect(resumedTail).not.toContain(secondTask);
        // The first child's answer and owned diff survive resume and open
        // directly from the newly revealed selection.
        await session.sendKeys("Tab");
        await session.waitForPane((pane) =>
          pane.includes("enter open") && pane.includes(`› ✓ agent 1  ${firstTask}`), TIMEOUT);
        await session.sendKeys("Enter");
        const resumedDrill = await session.waitForPane((pane) =>
          pane.includes("esc back") && pane.includes(firstAnswer), TIMEOUT);
        dumpPane("08-resumed-drill-down", resumedDrill);
        expect(resumedDrill).toContain(firstTask);
        expect(resumedDrill).toContain("notes.txt");
        expect(resumedDrill).toContain("DETAIL_NOTES_CONTENT");
        expect(resumedDrill).toContain("- DETAIL_NOTES_CONTENT");
        expect(resumedDrill).toContain("+ DETAIL_NOTES_EDITED");
        expect(resumedDrill).not.toContain("PARENT_DIFF_BEFORE");
        expect(resumedDrill).not.toContain("PARENT_DIFF_AFTER");
        expect(resumedDrill).not.toContain("Full saved result unavailable");
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => pane.includes(`› ✓ agent 1`), TIMEOUT);
        await session.sendKeys("Tab");
        const resumedDetail = await session.waitForPane((pane) =>
          pane.includes(`› ⊘ agent 2  ${secondTask}`) && pane.includes("cancelled by you"), TIMEOUT);
        dumpPane("09-resumed-cancelled", resumedDetail);
        await session.sendKeys("C-o");
        await session.waitForComposer(TIMEOUT);
        expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
      } finally {
        firstHold.dispose();
        secondHold.dispose();
      }
    },
    TIMEOUT * 6,
  );

  test(
    "later feedback opens live detail, refreshes a held child's summary without idle reprojection, and root cancel settles the siblings",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-subagent-steer-five-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      // Every child shell step blocks on its own release file.
      writeFileSync(join(workspace, "hold.sh"), [
        "printf '%s-%s\\n' \"$1\" \"$2\" >> starts",
        "while [ ! -f \"release-$1-$2\" ]; do sleep 0.05; done",
        "printf 'HOLD_DONE_%s_%s' \"$1\" \"$2\"",
        "",
      ].join("\n"));
      const names = ["alpha", "bravo", "charlie", "delta", "echo"];
      const siblings = names.slice(1);
      const rootPrompt = "SUBAGENT_STEER_FIVE_FIXTURE";
      const steerOne = "STEER_ONE_7c1: send bravo and delta feedback now.";
      const followUp = "FOLLOW_UP_7c1: how are the children doing?";
      const interruptPrompt = "INTERRUPT_PROBE_7c1: think about the children.";
      const cancelPrompt = "CANCEL_SIBLINGS_7c1: cancel every child still running.";
      const statusPrompt = "STATUS_AFTER_CANCEL_7c1: what happened to the children?";
      const waitCall = "steer_wait";
      const feedbackCalls = [
        { id: "steer_feedback_bravo", agent: "bravo", token: "FEEDBACK_ONE_bravo" },
        { id: "steer_feedback_delta", agent: "delta", token: "FEEDBACK_ONE_delta" },
      ];
      const continueAlpha = { id: "steer_continue_alpha", token: "CONTINUE_alpha" };
      const rootHold = heldFakeProviderFinalText();
      const childrenSeen = new Set<string>();
      const consumed = new Set<string>();
      const parentRequests: ChatCompletionsRequest[] = [];
      const childRequests: string[] = [];
      const routeErrors: string[] = [];
      // Root requests by explicit stage, in the order the scenario drives them.
      const stages = {
        spawn: [] as ChatCompletionsRequest[],
        wait: [] as ChatCompletionsRequest[],
        steer: [] as ChatCompletionsRequest[],
        feedbackSent: [] as ChatCompletionsRequest[],
        followUp: [] as ChatCompletionsRequest[],
        alphaReport: [] as ChatCompletionsRequest[],
        alphaRejected: [] as ChatCompletionsRequest[],
        interrupt: [] as ChatCompletionsRequest[],
        cancel: [] as ChatCompletionsRequest[],
        cancelSettled: [] as ChatCompletionsRequest[],
        status: [] as ChatCompletionsRequest[],
      };
      const single = (stage: ChatCompletionsRequest[], request: ChatCompletionsRequest, label: string) => {
        if (stage.length > 0) routeErrors.push(`stage ${label} requested twice`);
        stage.push(request);
      };
      const steerProvider = startDynamicFakeProvider((body) => {
        const request = parseChatRequest(body);
        const prompts = userTexts(request);
        const childTaskText = prompts.find((text) => text.includes("CHILD_TASK_"));
        if (childTaskText !== undefined) {
          const name = childTaskText.match(/CHILD_TASK_([a-z]+)/)?.[1];
          if (name === undefined || !names.includes(name)) {
            routeErrors.push(`unexpected child request: ${body.slice(0, 400)}`);
            return new Response("fixture route error", { status: 422 });
          }
          childRequests.push(name);
          childrenSeen.add(name);
          for (const call of feedbackCalls) if (body.includes(call.token)) consumed.add(call.token);
          if (toolResultText(request, `${name}_first`) === undefined) {
            return fakeShellRun(`${name}_first`, `sh hold.sh ${name} first`);
          }
          if (toolResultText(request, `${name}_final`) === undefined) {
            return fakeShellRun(`${name}_final`, `sh hold.sh ${name} final`);
          }
          return fakeProviderFinalText(`CHILD_DONE_${name}`);
        }
        parentRequests.push(request);
        // Host result reminders are not prompts: the latest prompt names the
        // root turn, and that turn's own tool results name its step.
        const prompt = prompts.at(-1) ?? "";
        if (prompt.includes(statusPrompt)) {
          single(stages.status, request, "status");
          return fakeProviderFinalText("STATUS_REPORTED_7c1");
        }
        if (prompt.includes(cancelPrompt)) {
          if (toolResultText(request, "steer_cancel_bravo") === undefined) {
            single(stages.cancel, request, "cancel");
            return fakeProviderSse([
              ...siblings.map((name) => ({
                type: "tool-call",
                toolCallId: `steer_cancel_${name}`,
                toolName: "subagent",
                input: { request: { action: "cancel", agent: name } },
              })),
              TOOL_CALLS_FINISH,
            ]);
          }
          // Cancellation outcomes may arrive in one or several report turns.
          stages.cancelSettled.push(request);
          return fakeProviderFinalText("CANCEL_ROUTED_7c1");
        }
        if (prompt.includes(interruptPrompt)) {
          single(stages.interrupt, request, "interrupt");
          return rootHold.response;
        }
        if (prompt.includes(followUp)) {
          if (childDeliveries(request).length === 0) {
            single(stages.followUp, request, "followUp");
            return fakeProviderFinalText("FOLLOW_UP_ACK_7c1");
          }
          // Alpha's actual completion admits a report turn. A later message
          // must reject the terminal identity rather than start another execution.
          if (toolResultText(request, continueAlpha.id) === undefined) {
            single(stages.alphaReport, request, "alphaReport");
            return fakeProviderSse([
              { type: "tool-call", toolCallId: continueAlpha.id, toolName: "subagent", input: { request: { action: "message", agent: "alpha", message: `${continueAlpha.token}: this completed identity must not run again.` } } },
              TOOL_CALLS_FINISH,
            ]);
          }
          single(stages.alphaRejected, request, "alphaRejected");
          return fakeProviderFinalText("ALPHA_TERMINAL_REJECTED_7c1");
        }
        if (prompt.includes(steerOne)) {
          if (toolResultText(request, feedbackCalls[0]!.id) === undefined) {
            single(stages.steer, request, "steer");
            return fakeProviderSse([
              ...feedbackCalls.map((call) => ({
                type: "tool-call",
                toolCallId: call.id,
                toolName: "subagent",
                input: { request: { action: "message", agent: call.agent, message: `${call.token}: report progress and continue.` } },
              })),
              TOOL_CALLS_FINISH,
            ]);
          }
          single(stages.feedbackSent, request, "feedbackSent");
          return fakeProviderFinalText("FEEDBACK_SENT_7c1");
        }
        if (prompt.includes(rootPrompt) && toolResultText(request, "steer_spawn_alpha") === undefined) {
          single(stages.spawn, request, "spawn");
          return fakeProviderSse([
            ...names.map((name) => ({
              type: "tool-call",
              toolCallId: `steer_spawn_${name}`,
              toolName: "subagent",
              input: { request: { action: "message", agent: name, message: `CHILD_TASK_${name}: run the prepared hold for ${name}.` } },
            })),
            TOOL_CALLS_FINISH,
          ]);
        }
        if (prompt.includes(rootPrompt) && toolResultText(request, waitCall) === undefined) {
          // Pending receipts let the root keep working; it waits explicitly.
          single(stages.wait, request, "wait");
          return fakeProviderSse([
            { type: "tool-call", toolCallId: waitCall, toolName: "subagent", input: { request: { action: "wait" } } },
            TOOL_CALLS_FINISH,
          ]);
        }
        routeErrors.push(`unexpected parent request: ${body.slice(-1200)}`);
        return fakeProviderFinalText("UNEXPECTED_PARENT_REQUEST");
      }, { classifierDecision: "clear" });
      provider = steerProvider;
      const starts = () => existsSync(join(workspace, "starts"))
        ? readFileSync(join(workspace, "starts"), "utf8").split("\n").filter((line) => line.length > 0)
        : [];
      const registry = () => childRegistry(home);
      const byAgent = (name: string) => registry().find((child) => child.persistent?.agent === name);
      const requestText = (request: ChatCompletionsRequest) =>
        request.messages.map((message) => chatContentText(message.content)).join("\n");
      const traceEvents = (event: string) => readTelemetry(tracePath).logs.filter(log => matchesLog(log, { scope: "subagent", event }));
      const committedFrames = () => readTelemetry(tracePath).logs.filter(log =>
        matchesLog(log, { scope: "frame_schedule", bodyIncludes: "attempt_end outcome=committed" })).length;

      const traceArgs = debugArgs({
        logLevel: "debug",
        telemetryLog: tracePath,
        logScopes: "agent,worker,tool,subagent,frame_schedule,full_transcript_cache",
      });
      session = await TmuxSession.create({
        cmd: [PRODUCT_EXE, ...traceArgs].map((arg) => JSON.stringify(arg)).join(" "),
        cwd: workspace,
        width: 120,
        height: 40,
        stderrPath,
        isolated: true,
        remainOnExit: true,
        env: steerProvider.env(home, { permission_mode: "full-access", animations: "off" }),
      });
      const active = session;
      try {
        await active.waitForStableComposer(TIMEOUT);
        await active.sendText(rootPrompt);
        // Five calls form one settled batch; wait and live work belong to the status band.
        await waitForCondition(() => stages.wait.length === 1, "the root to reach its explicit wait");
        await waitForCondition(() => names.every((name) => starts().includes(`${name}-first`)), "all five children holding");
        const expectCompactAdmission = (pane: string, calls: 5 | 7) => {
          expect(foldedRows(pane, `Delegated to ${calls} agents`)).toBe(1);
          expect(pane).not.toContain("CHILD_TASK_");
          expect(pane).not.toContain("started in background");
        };
        const spawnedPane = await active.waitForPane((pane) => {
          const rows = bandElapsed(pane);
          return rows.size === names.length && names.every((name) => rows.has(name));
        }, TIMEOUT);
        expectCompactAdmission(spawnedPane, 5);
        dumpPane("steer-01-five-running", spawnedPane);
        expect(registry().map((child) => child.persistent?.agent).sort()).toEqual(names);
        const acks = Object.fromEntries(names.map((name) => {
          const ack = JSON.parse(toolResultText(stages.wait[0]!, `steer_spawn_${name}`)!);
          expect(ack).toMatchObject({ ok: true, pending: true, result: null, error_code: null });
          expect(ack.child_id).toBe(byAgent(name)!.id);
          expect(typeof ack.work_id).toBe("string");
          return [name, { child_id: ack.child_id as string, work_id: ack.work_id as string }];
        })) as Record<string, { child_id: string; work_id: string }>;
        expect(new Set(Object.values(acks).map((ack) => ack.work_id)).size).toBe(5);

        // Steering ends the wait with a snapshot; the next request carries it.
        await active.sendLiteral(steerOne);
        await active.sendKeys("C-s");
        await active.waitForText("FEEDBACK_SENT_7c1", TIMEOUT);
        const feedbackPane = await active.waitForStableComposer(TIMEOUT);
        // Steering continues the same turn, folding both queued feedback calls into the batch.
        expectCompactAdmission(feedbackPane, 7);
        for (const { token } of feedbackCalls) expect(feedbackPane).not.toContain(token);
        expect(stages.steer).toHaveLength(1);
        const waited = JSON.parse(toolResultText(stages.steer[0]!, waitCall)!);
        expect(waited).toMatchObject({ ok: true, error_code: null });
        const waitSnapshot = JSON.parse(waited.result) as { children: Array<{ child_id: string; work_id: string; agent: string; phase: string }> };
        expect(waitSnapshot.children.map((child) => child.agent).sort()).toEqual(names);
        for (const child of waitSnapshot.children) {
          expect(child).toMatchObject({ ...acks[child.agent], phase: "running" });
        }
        for (const name of names) {
          expect(JSON.parse(toolResultText(stages.steer[0]!, `steer_spawn_${name}`)!)).toMatchObject({ ok: true, pending: true });
        }
        expect(stages.feedbackSent).toHaveLength(1);
        for (const call of feedbackCalls) {
          const receipt = JSON.parse(toolResultText(stages.feedbackSent[0]!, call.id)!);
          expect(receipt).toMatchObject({ ok: true, delivery: "queued" });
          expect(receipt.pending).toBeUndefined();
        }

        // Shift+Tab starts at the last selectable message, not the child's
        // original admission. The previous row is bravo's later feedback.
        await active.sendKeys("C-o");
        await active.waitForPane((pane) => pane.includes("Transcript") &&
          pane.includes("tab select") && pane.includes("esc close"), TIMEOUT);
        const selectedFeedback = (pane: string, name: string) => pane.split("\n").some((row) =>
          row.includes(`› ✓ ${name}  FEEDBACK_ONE_${name}:`));
        await active.sendKeys("BTab");
        await active.waitForPane((pane) => selectedFeedback(pane, "delta"), TIMEOUT);
        await active.sendKeys("BTab");
        await active.waitForPane((pane) => selectedFeedback(pane, "bravo") && pane.includes("x cancel"), TIMEOUT);
        await active.sendKeys("Enter");
        const feedbackDetail = await active.waitForPane((pane) =>
          pane.includes("esc back") && pane.includes("x cancel") &&
          pane.includes("bravo") && pane.includes("running") && pane.includes("sh hold.sh bravo first"), TIMEOUT);
        dumpPane("steer-feedback-01-live-detail", feedbackDetail);
        await active.sendKeys("Home");
        const feedbackHead = await active.waitForPane((pane) => pane.split("\n").some((row) =>
          row.startsWith("│ CHILD_TASK_bravo: run the prepared hold for bravo.")), TIMEOUT);
        dumpPane("steer-feedback-01-live-detail-head", feedbackHead);
        expectDetailIdentityAndTask(feedbackHead, "bravo", "CHILD_TASK_bravo: run the prepared hold for bravo.");
        expect(feedbackHead.split("\n")[0]).not.toContain("FEEDBACK_ONE_bravo");
        expect(feedbackDetail).not.toContain("Full saved result unavailable");
        expect(byAgent("bravo")).toMatchObject({ phase: "running", last_outcome: null });

        // bravo and delta consume the feedback at their next boundary and keep running.
        writeFileSync(join(workspace, "release-bravo-first"), "go");
        writeFileSync(join(workspace, "release-delta-first"), "go");
        await waitForCondition(
          () => consumed.has("FEEDBACK_ONE_bravo") && consumed.has("FEEDBACK_ONE_delta") &&
            starts().includes("bravo-final") && starts().includes("delta-final"),
          "bravo and delta to consume feedback and keep running",
        );
        expect(registry().every((child) => child.phase === "running")).toBe(true);
        const refreshedFeedback = await active.waitForPane((pane) =>
          pane.includes("esc back") && pane.includes("x cancel") &&
          pane.includes("bravo") && pane.includes("running") && pane.includes("sh hold.sh bravo final"), TIMEOUT);
        dumpPane("steer-feedback-02-summary-refreshed", refreshedFeedback);
        // `first` and `final` have the same byte length. The live call count
        // alone cannot identify this new summary, and no child has finished.
        expect("sh hold.sh bravo first".length).toBe("sh hold.sh bravo final".length);
        expect(stages.alphaReport).toHaveLength(0);
        await active.sendKeys("x");
        await active.waitForText("Cancel bravo? y/n", TIMEOUT);
        await active.sendKeys("Escape");
        await active.waitForPane((pane) => pane.includes("esc back") &&
          pane.includes("sh hold.sh bravo final") && !pane.includes("Cancel bravo?"), TIMEOUT);

        // The live header's elapsed counter may repaint once per second, but
        // held content must not acquire a new revision or rebuild its page.
        // This native clock cannot be driven by fake JS time, so observe more
        // than two 500 ms refresh intervals using actual trace evidence.
        let previousFrames = committedFrames();
        let quietSince = Date.now();
        await waitForCondition(() => {
          const current = committedFrames();
          if (current !== previousFrames) {
            previousFrames = current;
            quietSince = Date.now();
          }
          return Date.now() - quietSince >= 200;
        }, "the feedback detail's last interaction frame to settle");
        const quietFrames = committedFrames();
        expect(quietFrames).toBeGreaterThan(0);
        const quietTrace = readTelemetry(tracePath).logs;
        const quietPageBuilds = quietTrace.filter(log => log.scope === "full_transcript_cache" && /^page_built revision=\d+/.test(log.body));
        const quietRevisions = quietTrace.filter(log => log.scope === "full_transcript_cache" && /\bcontent_revision=\d+/.test(log.body));
        expect(quietPageBuilds.length).toBeGreaterThan(0);
        expect(quietRevisions.length).toBeGreaterThan(0);
        await Bun.sleep(1_200);
        expect(committedFrames() - quietFrames).toBeLessThanOrEqual(2);
        const observedTrace = readTelemetry(tracePath).logs;
        expect(observedTrace.filter(log => log.scope === "full_transcript_cache" && /^page_built revision=\d+/.test(log.body))).toEqual(quietPageBuilds);
        expect(observedTrace.filter(log => log.scope === "full_transcript_cache" && /\bcontent_revision=\d+/.test(log.body))).toEqual(quietRevisions);
        expect(byAgent("bravo")).toMatchObject({ phase: "running", last_outcome: null });
        expect(stages.alphaReport).toHaveLength(0);
        await active.sendKeys("Escape");
        await active.waitForPane((pane) => selectedFeedback(pane, "bravo"), TIMEOUT);
        // The folded admission count still expands to five distinct child/task rows.
        for (const name of [...names].reverse()) {
          await active.sendKeys("BTab");
          await active.waitForPane((pane) => pane.includes("x cancel") && pane.split("\n").some((row) =>
            row.includes(`› ⠧ ${name}  CHILD_TASK_${name}:`)), TIMEOUT);
        }
        await active.sendKeys("C-o");
        await active.waitForStableComposer(TIMEOUT);

        // A follow-up turn is the next root request: consumed feedback
        // misdelivered as a child outcome would ride on it.
        await active.sendText(followUp);
        await active.waitForText("FOLLOW_UP_ACK_7c1", TIMEOUT);
        await active.waitForStableComposer(TIMEOUT);
        for (const request of parentRequests) {
          expect(childDeliveries(request)).toEqual([]);
          expect(requestText(request)).not.toContain("Feedback consumed at the child's safe boundary");
          expect(JSON.stringify(request.messages)).not.toContain("child_result");
        }

        // Alpha finishes once while the root is idle: one report turn carries
        // its outcome, and a later message rejects the terminal identity.
        writeFileSync(join(workspace, "release-alpha-first"), "go");
        writeFileSync(join(workspace, "release-alpha-final"), "go");
        await active.waitForText("ALPHA_TERMINAL_REJECTED_7c1", TIMEOUT);
        const alphaReported = await active.waitForStableComposer(TIMEOUT);
        // The compact batch reports the failure; Ctrl+O attributes it to the call.
        expect(foldedRows(alphaReported, "Delegated to 1 agent  ✗ 1 failed")).toBe(1);
        expect(alphaReported).not.toContain(continueAlpha.token);
        expectCompactAdmission(await active.captureFullScrollback(), 7);
        await active.sendKeys("C-o");
        const rejectedDetail = await active.waitForPane((pane) =>
          pane.includes("esc close") && pane.includes("(child_finished)") && pane.split("\n").some((row) =>
            row.includes(`✗ alpha  ${continueAlpha.token}:`)), TIMEOUT);
        dumpPane("steer-02-terminal-alpha", rejectedDetail);
        await active.sendKeys("C-o");
        await active.waitForStableComposer(TIMEOUT);
        const alphaTerminal = byAgent("alpha");
        expect(alphaTerminal).toMatchObject({ phase: "finished", last_outcome: "completed" });
        for (const name of siblings) expect(byAgent(name)?.phase).toBe("running");
        expect(starts().sort()).toEqual([
          ...names.map((name) => `${name}-first`), "alpha-final", "bravo-final", "delta-final",
        ].sort());
        expect(stages.alphaReport).toHaveLength(1);
        const alphaDelivered = childDeliveries(stages.alphaReport[0]!);
        expect(alphaDelivered).toHaveLength(1);
        expect(alphaDelivered[0]).toMatchObject(acks.alpha!);
        expect(alphaDelivered[0]!.output).toContain("CHILD_DONE_alpha");
        expect(stages.alphaRejected).toHaveLength(1);
        expect(JSON.parse(toolResultText(stages.alphaRejected[0]!, continueAlpha.id)!))
          .toMatchObject({ ok: false, error_code: "child_finished" });
        expect(childDeliveries(stages.alphaRejected[0]!)).toHaveLength(1);
        // The two selectable feedback calls keep their original receipts after alpha settles.
        for (const { id } of feedbackCalls) {
          expect(toolResultText(stages.alphaRejected[0]!, id)).toBe(toolResultText(stages.feedbackSent[0]!, id));
        }
        expect(traceEvents("feedback_applied")).toHaveLength(2);
        expect([...childrenSeen].sort()).toEqual(names);
        expect(starts().filter((line) => line.endsWith("-first")).sort()).toEqual(names.map((name) => `${name}-first`));
        expect(starts().some((line) => /^(charlie|echo)-final$/.test(line))).toBe(false);

        // Interrupting held root work stops only the root; children keep running.
        await active.sendText(interruptPrompt);
        await waitForCondition(() => stages.interrupt.length === 1, "the held root request");
        const requestsBeforeInterrupt = parentRequests.length;
        const childRequestsBeforeInterrupt = childRequests.length;
        await active.sendInterruptEscapePair(TIMEOUT);
        await active.waitForStableComposer(TIMEOUT);
        const interrupted = await active.captureFullScrollback();
        dumpPane("steer-03-root-interrupted", interrupted);
        expect(parentRequests.length).toBe(requestsBeforeInterrupt);
        expect(childRequests.length).toBe(childRequestsBeforeInterrupt);
        expect(byAgent("alpha")).toEqual(alphaTerminal);
        for (const name of siblings) expect(byAgent(name)).toMatchObject({ phase: "running", last_outcome: null });

        // Root cancel settles exactly the four live siblings.
        await active.sendText(cancelPrompt);
        await waitForCondition(() => {
          const children = registry();
          return children.length === 5 && children.every((child) =>
            child.phase === "finished" && child.last_outcome === (child.persistent?.agent === "alpha" ? "completed" : "cancelled"));
        }, "four live children cancelled while alpha stays completed");
        // A model-issued cancel is not a user cancel: the durable flag stays clear.
        for (const child of registry()) expect([child.persistent?.agent, child.user_cancelled]).toEqual([child.persistent?.agent, false]);
        // Each cancellation outcome reaches the root exactly once.
        await waitForCondition(() => {
          const latest = stages.cancelSettled.at(-1);
          return latest !== undefined && siblings.every((name) =>
            childDeliveries(latest).filter((delivery) => delivery.child_id === acks[name]!.child_id).length === 1);
        }, "the cancellation outcomes delivered to the root");
        await active.waitForText("CANCEL_ROUTED_7c1", TIMEOUT);
        await active.waitForStableComposer(TIMEOUT);
        expect(byAgent("alpha")).toEqual(alphaTerminal);
        expect(stages.cancel).toHaveLength(1);
        const settled = stages.cancelSettled.at(-1)!;
        for (const name of siblings) {
          const ack = JSON.parse(toolResultText(settled, `steer_cancel_${name}`)!);
          expect(ack).toMatchObject({ ok: true, pending: true, ...acks[name], result: null, error_code: null });
          const delivered = childDeliveries(settled).filter((delivery) => delivery.child_id === acks[name]!.child_id);
          expect(delivered).toHaveLength(1);
          expect(delivered[0]!.work_id).toBe(acks[name]!.work_id);
          // The root model cancelled these siblings, so the outcome is the
          // generic child cancel, never the Ctrl+O `cancelled_by_user` origin.
          expect(delivered[0]!.output).toContain("child_cancelled");
          expect(delivered[0]!.output).not.toContain("cancelled_by_user");
          expect(delivered[0]!.output).not.toContain(`CHILD_DONE_${name}`);
        }
        expect(childDeliveries(settled).filter((delivery) => delivery.child_id === acks.alpha!.child_id)).toHaveLength(1);

        // Late releases cannot revive cancelled children.
        const childRequestsAfterCancel = childRequests.length;
        for (const name of siblings) {
          for (const step of ["first", "final"]) writeFileSync(join(workspace, `release-${name}-${step}`), "go");
        }

        // The next root turn distinguishes completed alpha from cancelled siblings.
        await active.sendText(statusPrompt);
        await active.waitForText("STATUS_REPORTED_7c1", TIMEOUT);
        await active.waitForStableComposer(TIMEOUT);
        expect(stages.status).toHaveLength(1);
        expect(childRequests.length).toBe(childRequestsAfterCancel);
        const statusRequest = stages.status[0]!;
        const statusText = requestText(statusRequest);
        for (const name of siblings) expect(statusText).not.toContain(`CHILD_DONE_${name}`);
        for (const name of names) {
          expect(childDeliveries(statusRequest).filter((delivery) => delivery.child_id === acks[name]!.child_id)).toHaveLength(1);
        }
        // Historical snapshots stay prefix-stable; the last one is current.
        const start = statusText.lastIndexOf("<reirin-subagent-registry>");
        expect(start).toBeGreaterThanOrEqual(0);
        const end = statusText.indexOf("</reirin-subagent-registry>", start);
        expect(end).toBeGreaterThan(start);
        const snapshot = statusText.slice(start, end);
        expect(snapshot).toContain("distinct_children: 5");
        const field = (entry: string, key: string) => entry.match(new RegExp(`\\n {2}${key}: (\\S+)`))?.[1]?.replace(/^"|"$/g, "");
        const entries = snapshot.split(/\n- id: /).slice(1).map((entry) => ({
          name: field(entry, "name"),
          phase: field(entry, "phase"),
          outcome: field(entry, "last_outcome"),
        }));
        expect(entries.map((entry) => entry.name).sort()).toEqual(names);
        for (const entry of entries) {
          expect(entry.outcome).toBe(entry.name === "alpha" ? "completed" : "cancelled");
          expect(["running", "awaiting_approval"]).not.toContain(entry.phase);
        }
        for (const [label, stage] of Object.entries(stages)) {
          if (label !== "cancelSettled") expect([label, stage.length]).toEqual([label, 1]);
        }
        expect(traceEvents("steering_wait_yielded")).toEqual([]);
        const finalScrollback = await active.captureFullScrollback();
        dumpPane("steer-04-status", finalScrollback);
        expectCompactAdmission(finalScrollback, 7);
        expect(routeErrors).toEqual([]);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await active.sendText("/quit");
        await waitForCondition(() => active.paneStatus().dead, "reirin exit");
        expect(active.paneStatus().status).toBe(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rootHold.dispose();
        for (const name of names) {
          for (const step of ["first", "final"]) writeFileSync(join(workspace, `release-${name}-${step}`), "go");
        }
      }
    },
    TIMEOUT * 6,
  );

  test(
    "status band keeps an idle root's held child row ticking and removes it when the child's result reports",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-idle-band-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(workspace, "scout.txt"), "IDLE_BAND_NOTES\n");
      const rootPrompt = "IDLE_BAND_FIXTURE";
      const childTask = "IDLE_BAND_TASK: read scout.txt and report.";
      const childHold = heldFakeProviderFinalText();
      let childHeld = false;
      const stages = { spawn: [] as ChatCompletionsRequest[], acked: [] as ChatCompletionsRequest[], report: [] as ChatCompletionsRequest[] };
      const routeErrors: string[] = [];
      const bandProvider = startDynamicFakeProvider((body) => {
        const request = parseChatRequest(body);
        const prompts = userTexts(request);
        if (prompts.some((text) => text.includes("IDLE_BAND_TASK:")) && !prompts.some((text) => text.includes(rootPrompt))) {
          if (toolResultText(request, "idle_band_read") === undefined) {
            return fakeProviderSse([
              { type: "tool-call", toolCallId: "idle_band_read", toolName: "read_file", input: { path: "scout.txt" } },
              TOOL_CALLS_FINISH,
            ]);
          }
          childHeld = true;
          return childHold.response;
        }
        if (!prompts.some((text) => text.includes(rootPrompt))) {
          routeErrors.push(`unexpected request: ${body.slice(0, 400)}`);
          return new Response("fixture route error", { status: 422 });
        }
        if (toolResultText(request, "idle_band_spawn") === undefined) {
          stages.spawn.push(request);
          return fakeProviderSse([
            { type: "tool-call", toolCallId: "idle_band_spawn", toolName: "subagent", input: { request: { action: "message", agent: "scout", message: childTask } } },
            TOOL_CALLS_FINISH,
          ]);
        }
        if (childDeliveries(request).length === 0) {
          stages.acked.push(request);
          return fakeProviderFinalText("IDLE_BAND_ACKED");
        }
        stages.report.push(request);
        return fakeProviderFinalText("IDLE_BAND_REPORTED");
      }, { classifierDecision: "clear" });
      provider = bandProvider;
      session = await TmuxSession.create({
        cmd: PRODUCT_EXE,
        cwd: workspace,
        // Folding on: the status band, not a per-call row, carries the child.
        env: bandProvider.env(home, { permission_mode: "full-access" }),
        width: 120,
        height: 36,
        stderrPath,
      });
      const active = session;
      // `▸ scout  <activity>  … 0:05`: elapsed stays rightmost.
      const scoutElapsed = (pane: string) => {
        const match = pane.split("\n").map((row) => row.trimEnd()).map((row) => row.match(/^▸ scout {2}.*\s(\d+):(\d\d)$/)).find((row) => row !== null);
        return match ? Number(match[1]) * 60 + Number(match[2]) : null;
      };
      try {
        await active.waitForComposer(TIMEOUT);
        await active.sendText(rootPrompt);
        await active.waitForText("IDLE_BAND_ACKED", TIMEOUT);
        await waitForCondition(() => childHeld, "the child's held answer request");
        await active.waitForComposer(TIMEOUT);
        expect(stages.spawn).toHaveLength(1);
        expect(stages.acked).toHaveLength(1);
        const ack = JSON.parse(toolResultText(stages.acked[0]!, "idle_band_spawn")!);
        expect(ack).toMatchObject({ ok: true, pending: true, result: null, error_code: null });

        // Root idle at the composer: the band keeps the child's row and its clock ticks.
        const first = await active.waitForPane((pane) => scoutElapsed(pane) !== null, TIMEOUT);
        dumpPane("idle-band-01-row", first);
        const startedAt = scoutElapsed(first)!;
        const ticked = await active.waitForPane((pane) => (scoutElapsed(pane) ?? -1) > startedAt, TIMEOUT);
        dumpPane("idle-band-02-ticked", ticked);
        expect(stages.report).toHaveLength(0);

        // The child's finish removes its band row and admits one report turn.
        childHold.release("IDLE_BAND_CHILD_DONE");
        const reported = await active.waitForPane((pane) =>
          pane.includes("IDLE_BAND_REPORTED") && scoutElapsed(pane) === null && !/^▸ scout {2}/m.test(pane), TIMEOUT);
        await active.waitForComposer(TIMEOUT);
        dumpPane("idle-band-03-reported", await active.capturePane());
        expect(reported).toContain("IDLE_BAND_REPORTED");
        expect(stages.report).toHaveLength(1);
        const delivered = childDeliveries(stages.report[0]!);
        expect(delivered).toHaveLength(1);
        expect(delivered[0]).toMatchObject({ child_id: ack.child_id, work_id: ack.work_id });
        expect(delivered[0]!.output).toContain("IDLE_BAND_CHILD_DONE");
        expect(toolResultText(stages.report[0]!, "idle_band_spawn")).toBe(toolResultText(stages.acked[0]!, "idle_band_spawn"));
        expect(routeErrors).toEqual([]);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        childHold.dispose();
      }
    },
    TIMEOUT * 4,
  );

  test(
    "status band shows live subagent rows, overflow, and collapses at idle",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-status-band-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(workspace, "file1.txt"), "band one\n");
      writeFileSync(join(workspace, "file2.txt"), "band two\n");
      writeFileSync(stderrPath, "");
      // Every child's shell step blocks on its own release file.
      writeFileSync(join(workspace, "hold.sh"), [
        "printf '%s\\n' \"$1\" >> starts",
        "while [ ! -f \"release-$1\" ]; do sleep 0.05; done",
        "printf 'BAND_SHELL_%s' \"$1\"",
        "",
      ].join("\n"));
      const rootPrompt = "BAND_ROOT_FIXTURE: run the band checks.";
      const names = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf"];
      // The roomy phase keeps two children; the other five finish first.
      const kept = ["alpha", "golf"];
      const early = names.filter((name) => !kept.includes(name));
      const toolCall = (toolCallId: string, toolName: string, input: unknown) => ({ type: "tool-call", toolCallId, toolName, input });
      const routeErrors: string[] = [];
      // Root requests by explicit stage: spawn, acknowledgement, child reports.
      const stages = {
        spawn: [] as ChatCompletionsRequest[],
        acked: [] as ChatCompletionsRequest[],
        partial: [] as ChatCompletionsRequest[],
        done: [] as ChatCompletionsRequest[],
      };
      const bandProvider = startDynamicFakeProvider((body) => {
        const request = parseChatRequest(body);
        const prompts = userTexts(request);
        const index = names.findIndex((name) => prompts.some((text) => text.includes(`BAND_TASK_${name}:`)));
        if (index >= 0 && !prompts.some((text) => text.includes(rootPrompt))) {
          const name = names[index]!;
          if (toolResultText(request, `band-${name}`) !== undefined) return fakeProviderFinalText(`BAND_${name}_DONE`);
          return fakeProviderSse([
            { type: "text-delta", delta: `Checking the ${name} module before the build runs.` },
            toolCall(`band-${name}`, "shell", { command: `sh hold.sh ${name}`, yield_time_ms: 30_000 }),
            TOOL_CALLS_FINISH,
          ]);
        }
        if (!prompts.some((text) => text.includes(rootPrompt))) {
          routeErrors.push(`unexpected request: ${body.slice(0, 400)}`);
          return new Response("fixture route error", { status: 422 });
        }
        if (toolResultText(request, "band-read-1") === undefined) {
          if (stages.spawn.length > 0) routeErrors.push("stage spawn requested twice");
          stages.spawn.push(request);
          return fakeProviderSse([
            toolCall("band-read-1", "read_file", { path: "file1.txt" }),
            toolCall("band-read-2", "read_file", { path: "file2.txt" }),
            ...names.map((name) => toolCall(`band-agent-${name}`, "subagent", {
              request: { action: "message", agent: name, message: `BAND_TASK_${name}: run the checks for ${name}.` },
            })),
            TOOL_CALLS_FINISH,
          ]);
        }
        // Nonblocking admission: the root acknowledges while every child is held.
        const delivered = childDeliveries(request);
        if (delivered.length === 0) {
          if (stages.acked.length > 0) routeErrors.push("stage acked requested twice");
          stages.acked.push(request);
          return fakeProviderFinalText("BAND_PARENT_ACKED");
        }
        // Report turns: only the turn holding all seven distinct outcomes is final.
        // Released children may report across several partial turns; each must
        // carry a new distinct result set, never a replay of an earlier one.
        const workIds = new Set(delivered.map((delivery) => delivery.work_id));
        if (workIds.size !== delivered.length) routeErrors.push(`duplicated child delivery: ${JSON.stringify(delivered)}`);
        const resultSet = [...workIds].sort().join(",");
        if (stages.partial.some((earlier) => [...new Set(childDeliveries(earlier).map((delivery) => delivery.work_id))].sort().join(",") === resultSet)) {
          routeErrors.push(`replayed child result set: ${resultSet}`);
        }
        if (workIds.size === names.length) {
          if (stages.done.length > 0) routeErrors.push("stage done requested twice");
          stages.done.push(request);
          return fakeProviderFinalText("BAND_PARENT_DONE");
        }
        stages.partial.push(request);
        return fakeProviderFinalText("BAND_PARENT_PARTIAL");
      }, { classifierDecision: "clear" });
      provider = bandProvider;
      const starts = () => existsSync(join(workspace, "starts"))
        ? readFileSync(join(workspace, "starts"), "utf8").split("\n").filter((line) => line.length > 0)
        : [];
      const release = (name: string) => writeFileSync(join(workspace, `release-${name}`), "go");
      session = await TmuxSession.create({
        cmd: PRODUCT_EXE,
        cwd: workspace,
        env: bandProvider.env(home, { permission_mode: "full-access" }),
        width: 120,
        height: 36,
        stderrPath,
      });
      const active = session;
      const rows = (pane: string) => pane.split("\n").map((row) => row.trimEnd());
      // `▸ <name>  <activity>  <metadata>  0:05`: elapsed stays rightmost after any metadata.
      const childRows = (pane: string) => rows(pane)
        .map((row) => row.match(/^▸ ([a-z]+) {2}(.*)\s(\d+):(\d\d)$/))
        .filter((match): match is RegExpMatchArray => match !== null && names.includes(match[1]!))
        .map((match) => ({ name: match[1]!, activity: match[2]! }));
      const runningOwnShell = (child: { name: string; activity: string }) =>
        new RegExp(`^Running sh hold\\.sh ${child.name}(?:\\s|$)`).test(child.activity);
      const outputRows = (pane: string) => rows(pane).filter((row) => row.startsWith("  └ "));
      const overflowRows = (pane: string) => rows(pane).filter((row) => row.startsWith("… +"));
      const bandRows = (pane: string) => rows(pane).filter((row) =>
        /^▸ [a-z]+ {2}/.test(row) || row.startsWith("  └ ") || row.startsWith("… +"));
      const spinner = /[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]/;
      // Band rows keep the static marker; an idle parent legitimately shows no turn spinner.
      const expectStaticBand = (pane: string) => {
        expect(bandRows(pane).filter((row) => spinner.test(row))).toEqual([]);
        expect((pane.match(/[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]/g) ?? []).length).toBeLessThanOrEqual(1);
      };
      try {
        await active.waitForComposer(TIMEOUT);
        await active.sendText(rootPrompt);
        await waitForCondition(() => names.every((name) => starts().includes(name)), "all seven children holding");

        // The root acknowledges while all seven children stay held.
        await active.waitForText("BAND_PARENT_ACKED", TIMEOUT);
        await active.waitForComposer(TIMEOUT);
        expect(stages.spawn).toHaveLength(1);
        expect(stages.acked).toHaveLength(1);
        expect(stages.partial).toHaveLength(0);
        expect(stages.done).toHaveLength(0);
        const acks = Object.fromEntries(names.map((name) => {
          const ack = JSON.parse(toolResultText(stages.acked[0]!, `band-agent-${name}`)!);
          expect(ack).toMatchObject({ ok: true, pending: true, result: null, error_code: null });
          expect(typeof ack.child_id).toBe("string");
          expect(typeof ack.work_id).toBe("string");
          return [name, { child_id: ack.child_id as string, work_id: ack.work_id as string }];
        })) as Record<string, { child_id: string; work_id: string }>;
        expect(new Set(Object.values(acks).map((ack) => ack.child_id)).size).toBe(names.length);
        expect(new Set(Object.values(acks).map((ack) => ack.work_id)).size).toBe(names.length);
        const heldRegistry = childRegistry(home);
        dumpPane("band-registry-held", JSON.stringify(heldRegistry, null, 2));
        expect(heldRegistry.map((child) => child.persistent?.agent).sort()).toEqual([...names].sort());
        for (const child of heldRegistry) {
          expect(child.id).toBe(acks[child.persistent!.agent]!.child_id);
          expect(child.phase).toBe("running");
        }

        // Crowded phase: five distinct child rows plus `+2 more`, and no output rows.
        const crowded = await active.waitForPane((pane) => {
          const children = childRows(pane);
          return children.length === 5 &&
            new Set(children.map((child) => child.name)).size === 5 &&
            children.every(runningOwnShell) &&
            overflowRows(pane).length === 1 &&
            /^… \+2 more(?:  \d+ queued)?$/m.test(pane) &&
            outputRows(pane).length === 0;
        }, TIMEOUT);
        dumpPane("band-crowded", crowded);
        // The band never exceeds its six-row cap, including the overflow row.
        expect(bandRows(crowded).length).toBeLessThanOrEqual(6);
        expect(outputRows(crowded)).toEqual([]);
        // One row per child: the band, not a separate summary, carries delegations.
        expect(crowded).not.toContain("Delegating ·");
        expectStaticBand(crowded);

        // Roomy phase: with two children left, each keeps its output row.
        for (const name of early) release(name);
        await waitForCondition(() => {
          const children = childRegistry(home);
          return children.length === names.length && children.every((child) =>
            early.includes(child.persistent!.agent)
              ? child.phase === "finished" && child.last_outcome === "completed"
              : child.phase === "running");
        }, "the five released children to finish while alpha and golf stay held");
        dumpPane("band-registry-roomy", JSON.stringify(childRegistry(home), null, 2));
        const roomy = await active.waitForPane((pane) => {
          const children = childRows(pane);
          return children.length === kept.length &&
            kept.every((name) => children.some((child) => child.name === name && runningOwnShell(child))) &&
            pane.includes("  └ Checking the alpha module before the build runs.") &&
            overflowRows(pane).length === 0;
        }, TIMEOUT);
        dumpPane("band-roomy", roomy);
        expect(rows(roomy).some((row) => /^▸ alpha {2}Running sh hold\.sh alpha(?:\s.*)?\s\d+:\d\d$/.test(row))).toBe(true);
        expect(bandRows(roomy).length).toBeLessThanOrEqual(6);
        expect(childRows(roomy).map((child) => child.name).sort()).toEqual([...kept].sort());
        expectStaticBand(roomy);
        expect(stages.done).toHaveLength(0);

        // Final fence: every child reaches its terminal registry state, then all seven outcomes report.
        for (const name of kept) release(name);
        await waitForCondition(() => {
          const children = childRegistry(home);
          return children.length === names.length &&
            children.every((child) => child.phase === "finished" && child.last_outcome === "completed");
        }, "all seven children finished in the registry");
        dumpPane("band-registry-terminal", JSON.stringify(childRegistry(home), null, 2));
        await waitForCondition(() => stages.done.length === 1, "the report turn holding all seven outcomes");
        await active.waitForText("BAND_PARENT_DONE", TIMEOUT);
        await active.waitForComposer(TIMEOUT);
        const idle = await active.waitForPane((pane) =>
          bandElapsed(pane).size === 0 && overflowRows(pane).length === 0 && outputRows(pane).length === 0, TIMEOUT);
        dumpPane("band-idle", idle);
        expect(stages.done).toHaveLength(1);
        const finalDeliveries = childDeliveries(stages.done[0]!);
        for (const name of names) {
          const delivered = finalDeliveries.filter((delivery) => delivery.child_id === acks[name]!.child_id);
          expect(delivered).toHaveLength(1);
          expect(delivered[0]!.work_id).toBe(acks[name]!.work_id);
          expect(delivered[0]!.output).toContain(`BAND_${name}_DONE`);
        }
        expect(finalDeliveries).toHaveLength(names.length);
        // A batch under a second shows no wall time.
        expect(rows(idle).filter((row) => /^▸ Read 2 files, delegated to 7 agents(?: {2}\d\S*)?$/.test(row))).toHaveLength(1);
        expect(idle).not.toMatch(/^… \+/m);
        expect(idle).not.toContain("  └ ");
        expect(idle).not.toContain("Running sh hold.sh");

        await active.sendKeys("C-o");
        const detailPage = async (accept: (pane: string) => boolean) => {
          let previous: string | undefined;
          return await active.waitForPane((pane) => {
            const stable = pane === previous && pane.includes("Transcript") &&
              pane.includes("↑↓ scroll") && pane.includes("esc close") && accept(pane);
            previous = pane;
            return stable;
          }, TIMEOUT);
        };
        let page = await detailPage(() => true);
        const pages = [page];
        const markers = ["✓ golf  BAND_TASK_golf", "▸ shell sh hold.sh golf"];
        // Independent report turns can push golf above the tail viewport.
        // Inspect actual full-detail pages without changing its row budget.
        for (let index = 0; index < 8 && !markers.every((marker) => pages.some((text) => text.includes(marker))); index++) {
          const newer = page;
          await active.sendKeys("PPage");
          page = await detailPage((pane) => pane !== newer);
          pages.push(page);
        }
        const full = pages.join("\n");
        dumpPane("band-golf-detail-pages", full);
        // Ctrl+O keeps golf's receipt, completed header and own shell detail.
        expect(full).toContain("✓ golf  BAND_TASK_golf");
        expect(full).toContain("▸ shell sh hold.sh golf");
        expect(full).not.toContain("delegated to 7 agents");
        expect(routeErrors).toEqual([]);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        for (const name of names) release(name);
      }
    },
    TIMEOUT * 4,
  );
});
