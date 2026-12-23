import { afterEach, describe, expect, test } from "bun:test";
import { findLog, matchesLog, readTelemetry, type TelemetryLog } from "./telemetry-log";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN, runReirin } from "../evals/eval-helpers";
import { killTestDaemon } from "./daemon-helpers";
import { findFooterBlocks } from "./tui-render-assertions";
import { readSessionEvents, sessionEventsPath } from "./session-fixtures";
import {
  chatCompletionSseText,
  chatContentText,
  debugArgs,
  FAKE_PROVIDER_ID,
  FAKE_PROVIDER_MODEL,
  type FakeProvider,
  fakeProviderFinalText,
  fakeProviderSse,
  fakeProviderToolCall,
  fakeShellRun,
  heldFakeProviderFinalText,
  isFullTranscriptOpen,
  parseChatRequest,
  startDynamicFakeProvider,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
  writeTestConfig,
} from "./tmux-helpers";

const SKIP = !tmuxAvailable();
const TIMEOUT = 30_000;
const LOG_SCOPES = "agent,worker,gateway,history,interrupt,prompt";
const PARTIAL_CHUNKS = [
  "INTERRUPTED_PARTIAL_ONE\n",
  "INTERRUPTED_PARTIAL_TWO\n",
  "INTERRUPTED_PARTIAL_THREE\n",
];
const VISIBLE_PARTIAL_CHUNKS = PARTIAL_CHUNKS.slice(0, 2);
const FOLLOW_UP_RESPONSE = "INTERRUPT_FOLLOW_UP_COMPLETE";
const FOLLOW_UP_MODEL = "provider/compact-model";

function interruptCommand(
  telemetryLog: string,
  logScopes = LOG_SCOPES,
  { binary = REIRIN_BIN, record, resume }: { binary?: string; record?: string; resume?: string } = {},
): string {
  return [binary, ...(resume === undefined ? [] : ["--resume", resume]), ...debugArgs({
    logLevel: "debug", logScopes, telemetryLog, record,
  })].map((arg) => `'${arg.replaceAll("'", "'\\''")}'`).join(" ");
}

type HoldState = {
  started: boolean;
  cancelled: boolean;
  cancelCount: number;
  released: boolean;
  release?: () => void;
  drop?: () => void;
};

let session: TmuxSession | null = null;
let gateway: FakeProvider | null = null;
let root: string | null = null;

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  gateway?.stop();
  gateway = null;
  if (root) {
    rmSync(root, { recursive: true, force: true });
    root = null;
  }
});

describe.skipIf(SKIP)("tui: interrupt recovery", () => {
  for (const inject of [false, true]) test(`quit reports final history persistence failure with fault=${inject}`, async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-shutdown-save-")));
    const home = join(root, "home"), workspace = join(root, "workspace");
    mkdirSync(home); mkdirSync(workspace);
    const library = join(root, process.platform === "darwin" ? "sync-fault.dylib" : "sync-fault.so");
    const source = join(import.meta.dirname, "fixtures", "session-sync-fault.c");
    const flags = process.platform === "darwin" ? ["-dynamiclib"] : ["-shared", "-fPIC"];
    const compiled = Bun.spawnSync(["cc", ...flags, "-O2", "-Wall", "-Wextra", source, "-o", library,
      ...(process.platform === "darwin" ? [] : ["-ldl"])]);
    expect(compiled.exitCode).toBe(0);
    const held = heldFakeProviderFinalText();
    let requestHeld = false;
    gateway = startFakeProvider([
      fakeProviderFinalText("SHUTDOWN_SAVED_FACT_281"),
      () => { requestHeld = true; return held.response; },
      fakeProviderFinalText("SHUTDOWN_RESUMED_281"),
    ]);
    const env = gateway.env(home);
    writeTestConfig(home, { disable_keychain: true, skip_onboarding: true });
    try {
      const seeded = await runReirin(["ask", "--json", "Save the first fact."], { cwd: workspace, env, timeoutMs: TIMEOUT });
      expect(seeded.code).toBe(0); expect(seeded.stderr).toBe("");
      const id = JSON.parse(seeded.stdout).session_id;
      const eventPath = join(home, ".reirin", "sessions", id, "events.jsonl");
      const saved = readFileSync(eventPath);
      const stderrPath = join(root, "stderr.log"), tracePath = join(root, "telemetry.jsonl");
      const arm = join(root, "armed"), receipt = join(root, "injected.txt");
      session = await TmuxSession.create({
        cmd: interruptCommand(tracePath, "session,worker,input", {
          resume: id, record: join(root, "shutdown.reirintape"),
        }),
        cwd: workspace, isolated: true, remainOnExit: true, width: 110, height: 36, stderrPath,
        env: {
          ...env,
          [process.platform === "darwin" ? "DYLD_INSERT_LIBRARIES" : "LD_PRELOAD"]: library,
          SESSION_SYNC_FAULT_TARGET: eventPath,
          SESSION_SYNC_FAULT_ARM: arm,
          SESSION_SYNC_FAULT_RECORD: receipt,
          SESSION_SYNC_FAULT_MATCH: "SHUTDOWN_PENDING_REQUEST_392",
        },
      });
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("SHUTDOWN_PENDING_REQUEST_392");
      await waitForCondition(() => requestHeld, "held shutdown request");
      if (inject) writeFileSync(arm, "armed");
      await session.sendText("/quit");
      await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
      const output = await session.captureFullScrollback();
      const stderr = readFileSync(stderrPath, "utf8");
      expect(existsSync(receipt)).toBe(inject);
      if (inject) {
        expect(readFileSync(receipt, "utf8")).toContain(`target=${eventPath}`);
        expect(findLog(readTelemetry(tracePath).logs, { bodyIncludes: "shutdown finished prompt persistence failed" })).toBeDefined();
        expect(session.paneStatus().status).toBe(1);
        expect(output + stderr).toMatch(/save.*fail|fail.*sav|could not.*sav|unable to.*sav/i);
      } else { expect(session.paneStatus().status).toBe(0); expect(stderr).toBe(""); }
      expect(readFileSync(eventPath).subarray(0, saved.length).equals(saved)).toBe(true);
      const resumed = await runReirin(["ask", "--json", "--resume-id", id, "Continue without repeating work."], {
        cwd: workspace, env, timeoutMs: TIMEOUT });
      expect(resumed.code).toBe(0); expect(resumed.stderr).toBe("");
      expect(JSON.parse(resumed.stdout).session_id).toBe(id);
      expect(gateway.requests.at(-1)!.body).toContain("SHUTDOWN_SAVED_FACT_281");
    } finally { held.dispose(); }
  }, TIMEOUT * 3);

  test(
    "Ctrl-C clears the composer before cancelling an active response",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-composer-interrupt-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      const tapePath = join(root, "render.reirintape");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");

      const held: HoldState = { started: false, cancelled: false, cancelCount: 0, released: false };
      gateway = startFakeProvider([
        () => heldUntilReleasedResponse(held),
        fakeProviderFinalText("COMPOSER_INTERRUPT_RECOVERED"),
      ]);
      session = await TmuxSession.create({
        cmd: interruptCommand(tracePath, `${LOG_SCOPES},input`, { record: tapePath }),
        cwd: workspace,
        stderrPath,
        isolated: true,
        env: gateway.env(home),
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Hold this response.");
      await waitForCondition(() => held.started, "response start");
      await session.sendLiteral("DISCARD_THIS_DRAFT");
      await session.waitForText("DISCARD_THIS_DRAFT", TIMEOUT);

      await session.sendKeys("C-c");
      const cleared = (await session.capturePaneGrid()).join("\n");
      expect(cleared).not.toContain("DISCARD_THIS_DRAFT");
      expect(cleared).not.toContain("What can reirin do differently?");
      expect(held.cancelCount).toBe(0);
      expect(findLog(readTelemetry(tracePath).logs, { bodyIncludes: "draft cleared reason=ctrl_c" })).toBeDefined();
      expect(findLog(readTelemetry(tracePath).logs, { event: "cancel_requested" })).toBeUndefined();
      expect(session.isPaneAlive()).toBe(true);

      await session.sendKeys("C-c");
      await waitForCondition(() => held.cancelled, "second Control-C cancellation");
      await session.waitForText("What can reirin do differently?", TIMEOUT);
      expect(held.cancelCount).toBe(1);
      expect(session.isPaneAlive()).toBe(true);

      await session.sendText("Continue after cancellation.");
      await session.waitForText("COMPOSER_INTERRUPT_RECOVERED", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(countOccurrences(scrollback, "What can reirin do differently?")).toBe(1);
      expect(scrollback).not.toContain("DISCARD_THIS_DRAFT");
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).not.toContain("DISCARD_THIS_DRAFT");
      expect(gateway.requests[1]!.body).toContain("<turn_aborted>");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const replay = Bun.spawnSync([REIRIN_BIN, "replay", tapePath]);
      expect(replay.exitCode).toBe(0);
      expect(replay.stdout.toString()).toContain("COMPOSER_INTERRUPT_RECOVERED");
    },
    TIMEOUT * 2,
  );

  test(
    "immediate prompt after cancellation keeps thinking visible and remains cancellable",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-cancel-next-prompt-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      const tapePath = join(root, "render.reirintape");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      writeFileSync(join(workspace, "probe.txt"), "CANCEL_FOLLOW_UP_READ\n");

      const held: HoldState = { started: false, cancelled: false, cancelCount: 0, released: false };
      const followUp: HoldState = { started: false, cancelled: false, cancelCount: 0, released: false };
      gateway = startFakeProvider([
        () => heldUntilReleasedResponse(held, ""),
        fakeProviderToolCall("read-probe", "read_file", { path: "probe.txt" }),
        () => heldUntilReleasedResponse(followUp, ""),
        fakeProviderFinalText("CANCEL_NEXT_PROMPT_COMPLETE"),
      ]);
      session = await TmuxSession.create({
        cmd: interruptCommand(tracePath, `${LOG_SCOPES},input`, { record: tapePath }),
        cwd: workspace,
        stderrPath,
        width: 103,
        height: 29,
        isolated: true,
        env: gateway.env(home),
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Hold this response.");
      await waitForCondition(() => held.started, "first request start");
      await session.waitForText("Thinking", TIMEOUT);

      session.sendKeysImmediate(["C-c", "o", "k", "Enter"]);
      await waitForCondition(() => followUp.started, "follow-up request after tool completion");
      await session.waitForText("Thinking", TIMEOUT);
      // The finished read folds to one summary row once its marker settles.
      // A batch under a second shows no wall time.
      const foldedRead = /^▸ Read 1 file(?: {2}\d\S*)?$/;
      await session.waitForPane(pane => pane.split("\n").some(row => foldedRead.test(row.trimEnd())), TIMEOUT);
      const activeGrid = await session.capturePaneGrid();
      expect(activeGrid.filter(row => foldedRead.test(row.trimEnd()))).toHaveLength(1);
      expect(activeGrid.join("\n")).not.toContain("CANCEL_FOLLOW_UP_READ");
      expect(activeGrid.join("\n")).toContain("Thinking");
      expect(gateway.requests[1]!.body).toContain("<turn_aborted>");
      expect(gateway.requests[1]!.body).not.toContain("<user_steering>");
      expect(readTelemetry(tracePath).logs.filter(log => matchesLog(log, { event: "worker_begin" })).length).toBe(2);

      await session.sendKeys("C-o");
      await session.waitForPane(isFullTranscriptOpen, TIMEOUT);
      const fullRead = await session.waitForText("Read probe.txt", TIMEOUT);
      expect(fullRead).toContain("▸ 1 tool call  1 read");
      expect(fullRead).toContain("  └ Read probe.txt");
      expect(fullRead).toContain("CANCEL_FOLLOW_UP_READ");
      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) => !isFullTranscriptOpen(pane) && pane.includes("Thinking"),
        TIMEOUT,
      );
      await session.sendKeys("C-c");
      await waitForCondition(() => followUp.cancelled, "follow-up cancellation");
      await waitForCondition(
        () => readTelemetry(tracePath).logs.filter(log => matchesLog(log, { event: "interrupt_persisted" })).length === 2,
        "both cancellations persisted",
      );
      await session.sendText("Finish the check.");
      await session.waitForText("CANCEL_NEXT_PROMPT_COMPLETE", TIMEOUT);
      await waitForCondition(
        () => readTelemetry(tracePath).logs.filter(log => matchesLog(log, { bodyIncludes: "finish processing queued=" })).length === 3,
        "final prompt completion",
      );
      const scrollback = await session.captureFullScrollback();
      expect(scrollback.split("\n").filter(row => foldedRead.test(row.trimEnd()))).toHaveLength(1);
      expect(scrollback).not.toContain("CANCEL_FOLLOW_UP_READ");
      expect(countOccurrences(scrollback, "What can reirin do differently?")).toBe(2);
      expect((await session.capturePaneGrid()).join("\n")).not.toContain("Thinking");
      expect(gateway.requests).toHaveLength(4);
      expect(held.cancelCount).toBe(1);
      expect(followUp.cancelCount).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isPaneAlive()).toBe(true);
      const replay = Bun.spawnSync([REIRIN_BIN, "replay", tapePath]);
      expect(replay.exitCode).toBe(0);
      expect(replay.stdout.toString()).toContain("CANCEL_NEXT_PROMPT_COMPLETE");
      expect(replay.stdout.toString()).not.toContain("Thinking");
    },
    TIMEOUT * 2,
  );

  for (const exit of ["interrupt", "kill"] as const) {
    test(`completed boundaries and live steering checkpoint before turn end and survive ${exit} then /resume`, async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-live-steering-persist-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const resumedStderrPath = join(root, "resumed.stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      const prompt = "PERSIST_REQUEST_613: run the prepared check, then wait for my update.";
      const assistant = "PERSIST_ASSISTANT_STEP_724";
      const result = "PERSIST_TOOL_RESULT_835";
      const steering = "PERSIST_USER_UPDATE_157: keep the exact quote 'blue' and do not repeat the check.";
      const callId = "persist-completed-check";
      const releasePath = join(workspace, "release");
      writeFileSync(join(workspace, "check.sh"),
        `printf started > started\nwhile [ ! -f release ]; do sleep 0.05; done\nprintf '${result}\\n'\nprintf once >> executions\n`);
      const continuation: HoldState = { started: false, cancelled: false, cancelCount: 0, released: false };
      gateway = startFakeProvider([
        fakeProviderSse([
          { type: "text-delta", id: "completed-step", delta: assistant },
          { type: "tool-call", toolCallId: callId, toolName: "shell",
            input: { command: "sh check.sh", yield_time_ms: 30_000 } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        () => heldUntilReleasedResponse(continuation, ""),
        fakeProviderFinalText("PERSIST_RESUMED_COMPLETE_268"),
      ]);
      // Keep the override local: the shared harness still defaults to its normal build.
      const binary = process.env.E2E_TEST_BIN ?? REIRIN_BIN;
      const cmd = interruptCommand(tracePath, `${LOG_SCOPES},session`, { binary });
      const env = gateway.env(home, { permission_mode: "full-access", yolo_acknowledged: true });
      try {
        session = await TmuxSession.create({ cmd, cwd: workspace, env, stderrPath,
          isolated: true, remainOnExit: true });
        await session.waitForStableComposer(TIMEOUT);
        await session.sendText(prompt);
        await waitForCondition(() => existsSync(join(workspace, "started")), "prepared check start");
        await session.sendLiteral(steering);
        await session.sendKeys("C-s");
        await waitForCondition(() => readTelemetry(tracePath).logs.filter(log => matchesLog(log, { event: "prompt_enqueue" })).length >= 2,
          "live steering queued during tool execution");
        writeFileSync(releasePath, "go");
        await waitForCondition(() => continuation.started, "held continuation after tool-boundary steering");

        const sessionsRoot = join(home, ".reirin", "sessions");
        const ids = readdirSync(sessionsRoot, { withFileTypes: true })
          .filter((entry) => entry.isDirectory()).map((entry) => entry.name);
        expect(ids).toHaveLength(1);
        const sessionDir = join(sessionsRoot, ids[0]!);
        type Frame = { seq: number; timestamp_ms: number; event: {
          user?: { text: string }; assistant?: { text: string }; steering?: { text: string; delivery?: string; host_reminder?: unknown };
          tool_call?: { call_id: string }; tool_result?: { call_id: string; status: string; artifact_ref: string };
          turn_completed?: unknown; interrupted?: unknown;
        } };
        const frames = (): Frame[] => readSessionEvents(sessionDir).toString("utf8")
          .trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
        type Checkpoint = { user: { text: string }; assistant_source: string; execution: {
          tool_steps: Array<{ assistant: string | null; tool_calls: Array<{ id: string }>;
            tool_results: Array<{ tool_call_id: string; status: string }> }>;
          steering: Array<{ text: string; assistant_prefix: string | null; after_tool_step_count: number;
            created_at_ms?: number; delivery?: string; root_user_authority?: boolean; host_reminder?: unknown }>;
        } };
        const recoveryPath = join(sessionDir, "recovery.json");
        const checkpoint = (): Checkpoint => JSON.parse(readFileSync(recoveryPath, "utf8")).checkpoint;
        await waitForCondition(() => existsSync(recoveryPath) && checkpoint().execution.tool_steps.length > 0,
          "completed assistant and tool boundary checkpoint");
        const beforeSteering = checkpoint();
        expect(beforeSteering.user.text).toBe(prompt);
        expect(beforeSteering.execution.tool_steps[0]!.assistant).toBe(assistant);
        expect(beforeSteering.execution.tool_steps[0]!.tool_calls.map((call) => call.id)).toEqual([callId]);
        expect(beforeSteering.execution.tool_steps[0]!.tool_results).toMatchObject([
          { tool_call_id: callId, status: "success" },
        ]);
        expect(gateway.requests[1]!.body).toContain(result);
        // events.jsonl stays an atomic completed-turn batch; recovery.json owns live work.
        expect(frames()).toEqual([]);

        expect(continuation.released).toBe(false);
        const liveMessages = parseChatRequest(gateway.requests[1]!.body).messages
          .filter((message) => message.role !== "system");
        expect(liveMessages[0]!.role).toBe("user");
        expect(chatContentText(liveMessages[0]!.content)).toContain(prompt);
        const liveSteering = liveMessages.filter((message) => JSON.stringify(message).includes(steering));
        expect(liveSteering).toHaveLength(1);
        expect(liveSteering[0]!.role).toBe("user");
        const wrappedSteering = "<user_steering>\n" +
          "Apply this live user update to the current task. Continue working unless the user asks you to stop, the task is complete, or a genuine blocker prevents progress.\n\n" +
          steering + "\n</user_steering>";
        expect(chatContentText(liveSteering[0]!.content)).toBe(wrappedSteering);
        expect(frames()).toEqual([]);
        expect(gateway.requests).toHaveLength(2);

        if (exit === "interrupt") {
          await session.sendKeys("C-c");
          await session.waitForText("What can reirin do differently?", TIMEOUT);
          await session.sendText("/quit");
          await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
          expect(session.paneStatus().status).toBe(0);
          const committed = frames();
          const savedSteering = committed.filter((frame) => frame.event.steering?.text === steering);
          expect(savedSteering).toHaveLength(1);
          expect(savedSteering[0]!.event.steering!.delivery).toBe("root_user");
          expect(savedSteering[0]!.event.steering!.host_reminder ?? null).toBeNull();
          const savedResult = committed.find((frame) => frame.event.tool_result?.call_id === callId)!;
          expect(savedResult.event.tool_result!.status).toBe("success");
          expect(readFileSync(join(sessionDir, "tool-results", savedResult.event.tool_result!.artifact_ref), "utf8"))
            .toContain(result);
          expect(savedSteering[0]!.seq).toBeGreaterThan(savedResult.seq);
          expect(committed.find((frame) => frame.event.assistant?.text === assistant)!.seq)
            .toBeLessThan(savedResult.seq);
          expect(committed.some((frame) => frame.event.interrupted)).toBe(true);
        } else {
          await waitForCondition(() => checkpoint().execution.steering.some((entry) => entry.text === steering),
            "user-authored steering checkpoint while continuation remains held");
          const durable = checkpoint();
          expect(durable.execution.tool_steps.slice(0, beforeSteering.execution.tool_steps.length))
            .toEqual(beforeSteering.execution.tool_steps);
          // Only user-authored steering belongs in this checkpoint.
          expect(durable.execution.steering).toEqual([{
            text: steering, assistant_prefix: null, after_tool_step_count: 1, root_user_authority: true,
            created_at_ms: expect.any(Number), delivery: "root_user",
          }]);
          // The daemon owns the turn: an owner crash kills the TUI and its daemon.
          process.kill(session.processPid(), "SIGKILL");
          await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
          await killTestDaemon(home);
          expect(frames()).toEqual([]);
          expect(checkpoint()).toEqual(durable);
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.kill();
        session = await TmuxSession.create({ cmd, cwd: workspace, env, stderrPath: resumedStderrPath,
          isolated: true, remainOnExit: true });
        await session.waitForStableComposer(TIMEOUT);
        await session.sendText("/resume");
        await session.waitForText("enter resume", TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText(steering, TIMEOUT);
        await session.waitForStableComposer(TIMEOUT);
        const resumedTranscript = await session.captureFullScrollback();
        expect(countOccurrences(resumedTranscript, steering)).toBe(1);
        expect(resumedTranscript).toContain(`│ ${steering}`);
        expect(resumedTranscript).not.toContain("<user_steering>");
        expect(resumedTranscript).not.toContain("Apply this live user update to the current task.");
        expect(resumedTranscript).not.toContain("Active styles:");
        expect(resumedTranscript).not.toContain("<system-reminder>");
        expect(gateway.requests).toHaveLength(2);
        await session.sendText("Continue from the saved update without repeating the check.");
        await session.waitForText("PERSIST_RESUMED_COMPLETE_268", TIMEOUT);
        const resumedMessages = parseChatRequest(gateway.requests[2]!.body).messages
          .filter((message) => message.role !== "system");
        const resumedSteering = resumedMessages.filter((message) => JSON.stringify(message).includes(steering));
        expect(resumedSteering).toHaveLength(1);
        expect(resumedSteering[0]!.role).toBe("user");
        expect(chatContentText(resumedSteering[0]!.content)).toBe(wrappedSteering);
        // Replay preserves the full wire envelope as well as the exact tool exchange.
        expect(resumedMessages.slice(0, liveMessages.length)).toEqual(liveMessages);
        expect(readFileSync(join(workspace, "executions"), "utf8")).toBe("once");
        await session.sendText("/quit");
        await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
        expect(session.paneStatus().status).toBe(0);
        expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
      } finally {
        continuation.release?.();
      }
    }, TIMEOUT * 4);
  }

  test(
    "up arrow retracts a tool-queued steer into the composer for editing",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-steer-retract-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      const startPath = join(workspace, "started");
      const releasePath = join(workspace, "release");
      const finishedPath = join(workspace, "finished");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      writeFileSync(
        join(workspace, "check.sh"),
        "printf started > started\nwhile [ ! -f release ]; do sleep 0.05; done\nprintf done > finished\n",
      );

      const steerText = "change the header tone";
      const editSuffix = " and keep it short";
      gateway = startFakeProvider([
        fakeShellRun("steer_retract_command", "sh check.sh"),
        fakeProviderFinalText("STEER_RETRACT_COMPLETE"),
      ]);
      session = await TmuxSession.create({
        cmd: interruptCommand(tracePath),
        cwd: realpathSync(workspace),
        stderrPath,
        width: 120,
        height: 40,
        env: gateway.env(home, { permission_mode: "full-access", yolo_acknowledged: true }),
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Run the prepared check.");
      await waitForCondition(() => existsSync(startPath), "held tool start");

      await session.sendLiteral(steerText);
      await session.sendKeys("C-s");
      // The queued steer is only visible as the waiting banner above the composer.
      await session.waitForText(steerText, TIMEOUT);

      await session.sendKeys("Up");
      await waitForTrace(tracePath, { event: "prompt_steering_retracted" }, TIMEOUT);

      await session.sendLiteral(editSuffix);
      await session.sendKeys("C-s");
      await waitForCondition(
        () => readTelemetry(tracePath).logs.filter(log => matchesLog(log, { event: "prompt_enqueue" })).length >= 3,
        "edited steer requeued",
      );

      writeFileSync(releasePath, "go");
      await session.waitForText("STEER_RETRACT_COMPLETE", TIMEOUT);
      await waitForCondition(() => existsSync(finishedPath), "held tool completion");

      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).toContain("<user_steering>");
      expect(gateway.requests[1]!.body).toContain(`${steerText}${editSuffix}`);
      const trace = readTelemetry(tracePath).logs;
      expect(trace.filter(log => matchesLog(log, { event: "prompt_steering_retracted" })).length).toBe(1);
      expect(trace.filter(log => matchesLog(log, { event: "prompt_steering_consumed" })).length).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "partial output survives cancellation and the next prompt completes",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-interrupt-recovery-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const settingsPath = join(home, ".reirin", "settings.json");

      const held: HoldState = {
        started: false,
        cancelled: false,
        cancelCount: 0,
        released: false,
      };
      gateway = startFakeProvider([
        () => heldPartialResponse(held),
        () => providerPortableResponse(FOLLOW_UP_RESPONSE),
      ], {
        models: [
          { id: FAKE_PROVIDER_MODEL, supports_tool_use: true },
          { id: FOLLOW_UP_MODEL, supports_tool_use: true },
        ],
      });
      session = await TmuxSession.create({
        cmd: interruptCommand(tracePath),
        cwd: realpathSync(workspace),
        stderrPath,
        width: 120,
        height: 40,
        env: gateway.env(home),
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Stream a response that I will interrupt.");
      await waitForCondition(() => held.started, "held response start");
      await session.waitForText(VISIBLE_PARTIAL_CHUNKS.at(-1)!.trim(), TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForText("esc again to interrupt", TIMEOUT);
      await Bun.sleep(150);
      expect(held.cancelled).toBe(false);
      await session.sendKeys("Escape");
      await waitForCondition(() => held.cancelled, "gateway stream cancellation");
      await waitForTrace(tracePath, { event: "interrupt_persisted" }, TIMEOUT);
      await session.waitForText("What can reirin do differently?", TIMEOUT);
      const cancelledGrid = await session.capturePaneGrid();
      const footer = findFooterBlocks(cancelledGrid).at(-1);
      const cancelledRow = cancelledGrid.findIndex((row) => row.includes("■ Cancelled"));
      expect(footer).toBeDefined();
      expect(cancelledRow).toBeGreaterThanOrEqual(0);
      expect(cancelledRow).toBeLessThan(footer!.start);
      const gapRows = cancelledGrid.slice(cancelledRow + 1, footer!.start);
      expect(gapRows.length).toBeGreaterThanOrEqual(1);
      expect(gapRows.map((row) => row.trim())).toEqual(
        Array.from({ length: gapRows.length }, () => ""),
      );
      await session.sendText(`/model ${FOLLOW_UP_MODEL}`);
      await waitForCondition(
        () => JSON.parse(readFileSync(settingsPath, "utf8")).models?.[FAKE_PROVIDER_ID] === FOLLOW_UP_MODEL,
        "follow-up model persistence",
      );
      await session.sendText("Confirm that the next prompt still works.");
      const interruptedScrollback = await session.captureFullScrollback();
      for (const chunk of VISIBLE_PARTIAL_CHUNKS) {
        expect(interruptedScrollback).toContain(chunk.trim());
      }
      expect(
        countOccurrences(interruptedScrollback, "What can reirin do differently?"),
      ).toBe(1);
      expect(interruptedScrollback).not.toContain("system: cancelled");
      expect(interruptedScrollback).not.toContain("Cancelling");

      await session.waitForText(FOLLOW_UP_RESPONSE, TIMEOUT);
      await waitForCondition(
        () => readTelemetry(tracePath).logs.filter(log => matchesLog(log, { bodyIncludes: "finish processing queued=0" })).length >= 2,
        "both worker turns to finish",
      );

      const finalScrollback = await session.captureFullScrollback();
      for (const chunk of VISIBLE_PARTIAL_CHUNKS) {
        expect(finalScrollback).toContain(chunk.trim());
      }
      expect(finalScrollback).toContain(FOLLOW_UP_RESPONSE);
      expect(
        countOccurrences(finalScrollback, "What can reirin do differently?"),
      ).toBe(1);
      expect(finalScrollback).not.toContain("system: cancelled");
      expect(finalScrollback).not.toContain("Cancelling");
      expect(finalScrollback).not.toContain("Active styles:");
      expect(finalScrollback).not.toContain("<system-reminder>");
      expect(gateway.requests).toHaveLength(2);
      expect(held.cancelCount).toBe(1);
      expect(readTelemetry(tracePath).logs.filter(log => matchesLog(log, { event: "interrupt_persisted" })).length).toBe(1);
      const followUpRequest = parseChatRequest(gateway.requests[1]!.body);
      const followUpPrompt = JSON.stringify(followUpRequest.messages);
      expect(parseChatRequest(gateway.requests[0]!.body).model).toBe(FAKE_PROVIDER_MODEL);
      expect(followUpRequest.model).toBe(FOLLOW_UP_MODEL);
      const firstMessages = parseChatRequest(gateway.requests[0]!.body).messages
        .filter((entry) => entry.role !== "system");
      const followUpMessages = followUpRequest.messages.filter((entry) => entry.role !== "system");
      expect(firstMessages.map((entry) => entry.role)).toEqual(["user"]);
      expect(followUpMessages.map((entry) => entry.role)).toEqual([
        "user", "assistant", "user", "user",
      ]);
      expect(followUpMessages.slice(0, firstMessages.length)).toEqual(firstMessages);
      for (const chunk of PARTIAL_CHUNKS) {
        expect(chatContentText(followUpMessages[1]!.content)).toContain(chunk.trim());
      }
      expect(chatContentText(followUpMessages[2]!.content)).toContain("<turn_aborted>");
      expect(chatContentText(followUpMessages[3]!.content)).toStartWith("Confirm that the next prompt still works.");
      expect(followUpPrompt).toContain("<turn_aborted>");
      expect(countOccurrences(followUpPrompt, "<turn_aborted>")).toBe(1);
      expect(followUpPrompt).toContain("Confirm that the next prompt still works.");
      expect(followUpRequest.tools?.length ?? 0).toBeGreaterThan(0);
      expect(gateway.requests[1]!.body).not.toContain(
        "Treat it as interrupting any previous tool plan.",
      );
      expect(gateway.requests[1]!.body).not.toContain(
        "Continue from the latest meaningful state",
      );
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(finalScrollback).not.toContain("HTTP 400");

      const sessionRoot = join(home, ".reirin", "sessions");
      const sessionIds = readdirSync(sessionRoot, { withFileTypes: true })
        .filter((entry) => entry.isDirectory())
        .map((entry) => entry.name)
        .filter((id) => {
          const path = sessionEventsPath(join(sessionRoot, id));
          return existsSync(path) && readFileSync(path, "utf8").includes(
            "Stream a response that I will interrupt.",
          );
        });
      expect(sessionIds).toHaveLength(1);
      const events = readSessionEvents(join(sessionRoot, sessionIds[0]!)).toString("utf8");
      const interruptedEvents = events
        .trim()
        .split("\n")
        .filter(Boolean)
        .map((line) => JSON.parse(line) as { event: Record<string, unknown> })
        .filter((record) => record.event.interrupted !== undefined);
      expect(interruptedEvents).toHaveLength(1);
      for (const chunk of PARTIAL_CHUNKS) {
        expect(events).toContain(chunk.trim());
      }
      expect(events).toContain(FOLLOW_UP_RESPONSE);
    },
    TIMEOUT * 2,
  );

  test(
    "workspace mutation waits for cancelled worker unwind",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-workspace-cancel-unwind-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const observed = join(root, "observed");
      const shared = join(root, "shared");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      mkdirSync(observed, { recursive: true });
      mkdirSync(shared, { recursive: true });
      const workspaceRoot = realpathSync(workspace);
      const observedRoot = realpathSync(observed);
      const sharedRoot = realpathSync(shared);
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        JSON.stringify({
          sandbox: "none",
          permission_mode: "auto",
          permission: {},
          workspaces: {
            [workspaceRoot]: { additional_directories: [observedRoot] },
          },
        }),
      );
      const readyPath = join(workspaceRoot, ".workspace-cancel-ready");
      const scriptPath = join(workspaceRoot, "hold-workspace-cancel.sh");
      writeFileSync(
        scriptPath,
        `#!/bin/sh
trap 'sleep 3; exit 130' TERM
: > .workspace-cancel-ready
while :; do sleep 1; done
`,
      );
      chmodSync(scriptPath, 0o755);

      gateway = startFakeProvider([
        fakeShellRun("workspace-cancel-hold", "./hold-workspace-cancel.sh", {
          timeout_ms: 600_000,
        }),
      ]);
      session = await TmuxSession.create({
        cmd: interruptCommand(tracePath, `${LOG_SCOPES},core`),
        cwd: workspaceRoot,
        stderrPath,
        width: 120,
        height: 40,
        env: gateway.env(home),
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Run the prepared workspace cancellation command.");
      await waitForCondition(
        () => existsSync(readyPath),
        "workspace cancellation command readiness",
      );

      rmSync(observedRoot, { recursive: true, force: true });
      const generationStartsBeforeList = readTelemetry(tracePath).logs.filter(log => matchesLog(log, { scope: "core", bodyIncludes: "file index generation started" })).length;
      await session.sendText("/workspace list");
      // The list reports the cached state: the removed directory still reads active.
      await session.waitForPane(pane => /observed\s+saved\s+active/.test(pane), TIMEOUT);
      expect(readTelemetry(tracePath).logs.filter(log => matchesLog(log, { bodyIncludes: "file index generation started" })).length).toBe(
        generationStartsBeforeList,
      );

      const command = `/workspace add ${sharedRoot}`;
      await session.sendKeys("Escape");
      await session.waitForText("esc again to interrupt", TIMEOUT);
      await Bun.sleep(150);
      const cancelStartedAt = Date.now();
      await session.sendKeys("Escape");
      const immediateCancellation = await session.waitForText(
        "What can reirin do differently?",
        TIMEOUT,
      );
      expect(Date.now() - cancelStartedAt).toBeLessThan(500);
      expect(immediateCancellation).toContain("■ Cancelled");
      expect(immediateCancellation).not.toContain("system: cancelled");
      expect(immediateCancellation).not.toContain("Cancelling");
      await waitForTrace(tracePath, { scope: "interrupt", event: "cancel_requested", bodyIncludes: "source=input_active_stream" }, TIMEOUT);
      expect(findLog(readTelemetry(tracePath).logs, { bodyIncludes: "finish processing queued=0" })).toBeUndefined();
      await session.sendText(command);

      await session.waitForText(
        "Workspace changes are unavailable until the active and queued work finishes.",
        TIMEOUT,
      );
      const beforeRetry = JSON.parse(
        readFileSync(join(home, ".reirin", "settings.json"), "utf8"),
      );
      expect(beforeRetry.workspaces[workspaceRoot].additional_directories).toEqual([
        observedRoot,
      ]);

      await waitForTrace(tracePath, { bodyIncludes: "finish processing queued=0" }, TIMEOUT);
      await session.waitForText(
        "Cancelled ./hold-workspace-cancel.sh  What can reirin do differently?",
        TIMEOUT,
      );
      await session.sendText("/workspace list");
      await session.waitForPane(pane => /observed\s+saved\s+unavailable/.test(pane), TIMEOUT);
      expect(readTelemetry(tracePath).logs.filter(log => matchesLog(log, { bodyIncludes: "file index generation started" })).length).toBe(
        generationStartsBeforeList + 1,
      );
      await session.sendText(command);
      await session.waitForText(/This session +changed/, TIMEOUT);

      const stored = JSON.parse(readFileSync(join(home, ".reirin", "settings.json"), "utf8"));
      expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
        observedRoot,
        sharedRoot,
      ]);
      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "double Ctrl-C during a running command exits cleanly and kills the command",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-exit-running-command-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const workspaceRoot = realpathSync(workspace);
      const pidPath = join(workspaceRoot, "held-command.pid");
      const scriptPath = join(workspaceRoot, "hold-exit.sh");
      // Ignoring TERM keeps a cooperative stop inside its grace window, so
      // exit has to force-kill the command rather than wait it out.
      writeFileSync(
        scriptPath,
        `#!/bin/sh
trap '' TERM
echo $$ > held-command.pid
while :; do sleep 1; done
`,
      );
      chmodSync(scriptPath, 0o755);

      gateway = startFakeProvider([
        fakeShellRun("exit-hold", "./hold-exit.sh", { timeout_ms: 600_000 }),
      ]);
      session = await TmuxSession.create({
        cmd: interruptCommand(tracePath, `${LOG_SCOPES},core,shutdown`),
        cwd: workspaceRoot,
        stderrPath,
        isolated: true,
        remainOnExit: true,
        width: 120,
        height: 40,
        env: gateway.env(home, { permission_mode: "full-access", yolo_acknowledged: true }),
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Run the held exit command.");
      await waitForCondition(
        () => existsSync(pidPath) && readFileSync(pidPath, "utf8").trim().length > 0,
        "held command start",
      );
      const commandPid = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10);

      // One burst, so exit lands while the first press is still cancelling
      // the command and both paths join the same command thread.
      session.sendKeysImmediate(["C-c", "C-c"]);
      await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);

      expect(session.paneStatus().status).toBe(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(findLog(readTelemetry(tracePath).logs, { scope: "shutdown", bodyIncludes: "stage name=complete" })).toBeDefined();
      await waitForCondition(() => !processExists(commandPid), "held command termination");
    },
    TIMEOUT * 2,
  );

  test(
    "late successful tool settlement stays truthful after Escape",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-late-tool-success-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const corpus = join(workspace, "corpus");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      const pattern = "LATE_SUCCESS_NEEDLE";
      const callId = "late_success_grep";
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(corpus, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");
      // grep_files reads the FIFO through an in-workspace symlink, so the
      // search blocks on open until the test writes the FIFO after Escape.
      const fifo = join(workspace, "held.fifo");
      expect(Bun.spawnSync(["mkfifo", fifo]).exitCode).toBe(0);
      symlinkSync(fifo, join(corpus, "held.txt"));

      gateway = startFakeProvider([
        fakeProviderToolCall(callId, "grep_files", {
          path: "corpus",
          pattern,
          head_limit: 5,
        }),
      ]);
      session = await TmuxSession.create({
        cmd: interruptCommand(tracePath, `${LOG_SCOPES},tool,ui_activity`),
        cwd: realpathSync(workspace),
        stderrPath,
        width: 120,
        height: 40,
        env: gateway.env(home),
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Search the prepared corpus.");
      await session.waitForText(`Searching ${pattern}`, TIMEOUT);
      expect(findLog(readTelemetry(tracePath).logs, { scope: "tool", event: "after_tool_execution", bodyIncludes: `call_id=${callId} ` })).toBeUndefined();

      await session.sendKeys("Escape");
      await session.waitForText("esc again to interrupt", TIMEOUT);
      await Bun.sleep(150);
      const cancelStartedAt = Date.now();
      await session.sendKeys("Escape");
      await session.waitForText("What can reirin do differently?", TIMEOUT);
      expect(Date.now() - cancelStartedAt).toBeLessThan(500);
      expect(findLog(readTelemetry(tracePath).logs, { scope: "tool", event: "after_tool_execution", bodyIncludes: `call_id=${callId} ` })).toBeUndefined();
      // Release the held search; it settles successfully after the cancel.
      writeFileSync(fifo, `${pattern} found late\n`);
      await waitForTrace(tracePath, { event: `after_tool_execution` }, TIMEOUT);
      await waitForTrace(tracePath, { bodyIncludes: "finish processing queued=0" }, TIMEOUT);

      const trace = readTelemetry(tracePath).logs;
      const completedTool = findLog(trace, { scope: "tool", event: "after_tool_execution",
        bodyIncludes: [`call_id=${callId} `, "name=grep_files", "result_kind=model_output"] });
      expect(completedTool).toBeDefined();
      // The late success folds into the batch row as a search, never as
      // cancelled. A batch under a second shows no wall time.
      const settledSearch = /^▸ Searched 1 time(?: {2}\d\S*)?$/m;
      await session.waitForText(settledSearch, TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toMatch(settledSearch);
      expect(scrollback).not.toContain("1 cancelled");
      expect(countOccurrences(scrollback, "What can reirin do differently?")).toBe(1);
      expect(scrollback).not.toContain("system: cancelled");
      expect(scrollback).not.toContain("Cancelling");
      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "follow-up sent while a cancellation finalizes is never rejected",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-cancel-send-window-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");

      const held: HoldState = {
        started: false,
        cancelled: false,
        cancelCount: 0,
        released: false,
      };
      gateway = startFakeProvider([
        () => heldPartialResponse(held),
        fakeProviderFinalText("SEND_AFTER_CANCEL_ACCEPTED"),
      ]);
      session = await TmuxSession.create({
        cmd: interruptCommand(tracePath),
        cwd: realpathSync(workspace),
        stderrPath,
        width: 120,
        height: 40,
        env: gateway.env(home),
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Start the first response.");
      await waitForCondition(() => held.started, "first response start");
      await session.sendKeys("C-c");
      await waitForCondition(() => held.cancelled, "first response cancellation");
      // Race the finalization window on purpose: the follow-up must be
      // accepted even if the interrupted turn has not finished closing.
      await session.sendText("Send this right after the cancel.");
      await session.waitForText("SEND_AFTER_CANCEL_ACCEPTED", TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("InvalidRecoveryCheckpoint");
      expect(scrollback).not.toContain("request failed");
      expect(gateway.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "resume after an unclean exit asks before restarting a recovering turn",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-crash-resume-gate-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "telemetry.jsonl");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), "{}");

      const held: HoldState = {
        started: false,
        cancelled: false,
        cancelCount: 0,
        released: false,
      };
      // One server for the whole test: the session binds its provider to
      // this base_url, so the resumed process must reach the same one.
      let phase: "held" | "dropped" | "retry" = "held";
      gateway = startDynamicFakeProvider(async () => {
        if (phase === "held") return heldPartialResponse(held);
        // While the dropped turn retries, answer nothing; kill -9 ends it.
        if (phase === "dropped") return await new Promise<Response>(() => {});
        return fakeProviderFinalText("RECOVERY_RETRY_COMPLETE");
      });
      const retryGateway = gateway;
      const env = gateway.env(home);
      writeTestConfig(home, { disable_keychain: true });
      session = await TmuxSession.create({
        cmd: interruptCommand(tracePath),
        cwd: realpathSync(workspace),
        stderrPath,
        width: 120,
        height: 40,
        remainOnExit: true,
        isolated: true,
        env,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Work on the report.");
      await waitForCondition(() => held.started, "held response start");
      // Drop the live stream so the turn enters recovery, then kill reirin before
      // any cleanup can run: the checkpoint and the owner marker both survive.
      phase = "dropped";
      held.drop!();
      await waitForTrace(tracePath, { scope: "agent", event: "recovery_checkpoint_set" }, TIMEOUT);
      Bun.spawnSync(["kill", "-9", String(session.processPid())]);
      await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
      // A lost terminal alone leaves the daemon running the turn; the crash
      // that strands the recovering turn takes its owning daemon down too.
      await killTestDaemon(home);

      const sessionsRoot = join(home, ".reirin", "sessions");
      const sessionId = readdirSync(sessionsRoot, { withFileTypes: true })
        .filter((entry) => entry.isDirectory())
        .map((entry) => entry.name)[0]!;
      const sessionDir = join(sessionsRoot, sessionId);
      expect(existsSync(join(sessionDir, "owner.live"))).toBe(true);
      expect(existsSync(join(sessionDir, "recovery.json"))).toBe(true);
      await session.kill();
      session = null;

      // Same profile, fresh process: the recovering turn must not restart
      // itself; the user decides whether to retry it.
      phase = "retry";
      const requestsBeforeResume = retryGateway.requests.length;
      session = await TmuxSession.create({
        cmd: interruptCommand(join(root, "telemetry-resume.jsonl"), LOG_SCOPES, { resume: sessionId }),
        cwd: realpathSync(workspace),
        stderrPath: join(root, "stderr-resume.log"),
        width: 120,
        height: 40,
        isolated: true,
        env,
      });
      await session.waitForComposer(TIMEOUT);
      await Bun.sleep(1_500);
      expect(retryGateway.requests).toHaveLength(requestsBeforeResume);
      const resumedScrollback = (await session.captureFullScrollback()).replaceAll(/\s+/g, " ");
      expect(resumedScrollback).toContain("reirin quit unexpectedly while this response was recovering");
      expect(resumedScrollback).not.toContain("continues automatically");

      // Quitting without choosing keeps the suppression sticky: the next
      // resume asks again instead of silently re-arming the turn.
      await session.sendText("/quit");
      await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
      expect(existsSync(join(sessionDir, "owner.live"))).toBe(false);
      expect(existsSync(join(sessionDir, "recovery.asked"))).toBe(true);
      expect(readFileSync(join(root, "stderr-resume.log"), "utf8")).toBe("");
      await session.kill();
      session = null;

      session = await TmuxSession.create({
        cmd: interruptCommand(join(root, "telemetry-resume2.jsonl"), LOG_SCOPES, { resume: sessionId }),
        cwd: realpathSync(workspace),
        stderrPath: join(root, "stderr-resume2.log"),
        width: 120,
        height: 40,
        isolated: true,
        env,
      });
      await session.waitForComposer(TIMEOUT);
      await Bun.sleep(1_500);
      expect(retryGateway.requests).toHaveLength(requestsBeforeResume);
      const reaskedScrollback = (await session.captureFullScrollback()).replaceAll(/\s+/g, " ");
      expect(reaskedScrollback).toContain("reirin quit unexpectedly while this response was recovering");

      await session.sendText("continue");
      await session.waitForText("RECOVERY_RETRY_COMPLETE", TIMEOUT);
      expect(retryGateway.requests.length).toBeGreaterThan(requestsBeforeResume);

      await session.sendText("/quit");
      await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
      expect(existsSync(join(sessionDir, "owner.live"))).toBe(false);
      expect(existsSync(join(sessionDir, "recovery.asked"))).toBe(false);
      expect(existsSync(join(sessionDir, "recovery.json"))).toBe(false);
      expect(readFileSync(join(root, "stderr-resume2.log"), "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );
});

function heldPartialResponse(state: HoldState): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        controller.enqueue(encoder.encode(chatCompletionSseText(
          PARTIAL_CHUNKS.map((delta) => ({ type: "text-delta", id: "partial", delta })),
        )));
        timer = setInterval(() => {
          if (!closed) controller.enqueue(encoder.encode(": hold-interrupted-turn\n\n"));
        }, 50);
        // Aborts the response mid-body, like a lost connection, while the
        // server keeps listening.
        state.drop = () => {
          if (closed) return;
          closed = true;
          clearInterval(timer);
          controller.error(new Error("held stream dropped"));
        };
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        state.cancelCount += 1;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function providerPortableResponse(text: string): Response {
  const request = gateway?.requests.at(-1);
  if (!request) return new Response("missing captured request", { status: 500 });
  let sawNonSystem = false;
  for (const entry of parseChatRequest(request.body).messages) {
    if (entry.role === "system") {
      if (sawNonSystem) {
        return new Response("system role must remain in the leading prefix", {
          status: 400,
        });
      }
    } else {
      sawNonSystem = true;
    }
  }
  return fakeProviderFinalText(text);
}

function heldUntilReleasedResponse(state: HoldState, text = "ACTIVE_RESPONSE_HELD\n"): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        if (text) controller.enqueue(encoder.encode(
          chatCompletionSseText([{ type: "text-delta", id: "held", delta: text }]),
        ));
        timer = setInterval(() => {
          if (!closed) controller.enqueue(encoder.encode(": held-response\n\n"));
        }, 50);
        state.release = () => {
          if (closed) return;
          closed = true;
          state.released = true;
          if (timer) clearInterval(timer);
          controller.enqueue(encoder.encode(
            chatCompletionSseText([{ type: "finish", finishReason: { unified: "stop", raw: "stop" } }]) +
              "data: [DONE]\n\n",
          ));
          controller.close();
        };
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        state.cancelCount += 1;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

async function waitForTrace(path: string, query: Parameters<typeof findLog>[1], timeoutMs: number): Promise<TelemetryLog> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const log = findLog(readTelemetry(path).logs, query);
    if (log) return log;
    await Bun.sleep(50);
  }
  throw new Error(`Timed out waiting for telemetry ${JSON.stringify(query)}.\nTelemetry contents:\n${JSON.stringify(readTelemetry(path))}`);
}

async function waitForCondition(
  predicate: () => boolean,
  description: string,
): Promise<void> {
  const start = Date.now();
  while (Date.now() - start < TIMEOUT) {
    if (predicate()) return;
    await Bun.sleep(50);
  }
  throw new Error(`Timed out waiting for ${description}.`);
}

function countOccurrences(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

function processExists(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}
