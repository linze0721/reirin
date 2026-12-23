import { expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN, runReirin } from "../evals/eval-helpers";
import { findLog, matchesLog, readTelemetry, type TelemetryLog } from "./telemetry-log";
import {
  type FakeProvider,
  debugArgs,
  fakeProviderFinalText,
  fakeShellRun,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const COMMAND_APPROVAL_PROMPT = "Would you like to run the following command?";

function createNotificationRoot(
  notifications = { turn_end: true, attention_required: true },
) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-notifications-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const profile = join(home, ".reirin");
  mkdirSync(profile, { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true });
  chmodSync(profile, 0o700);
  const settingsPath = join(profile, "settings.json");
  writeFileSync(
    settingsPath,
    JSON.stringify({
      permission_mode: "ask",
      notifications,
      telemetry: { enabled: false },
    }),
    { mode: 0o600 },
  );
  chmodSync(settingsPath, 0o600);
  return { root, home, workspace: realpathSync(workspace) };
}

function notificationEnv(home: string, gateway: FakeProvider) {
  return { ...gateway.env(home), NO_COLOR: "1" };
}

function notificationTraceArgs(telemetryPath: string): string[] {
  return debugArgs({ telemetryLog: telemetryPath, logScopes: "hooks,notifications", logLevel: "debug" });
}

function notificationCommand(telemetryPath: string, ...args: string[]): string {
  return [REIRIN_BIN, ...notificationTraceArgs(telemetryPath), ...args]
    .map((arg) => `'${arg.replace(/'/g, "'\\''")}'`)
    .join(" ");
}

async function waitForLogs(
  path: string,
  predicate: (logs: readonly TelemetryLog[]) => boolean,
  timeoutMs = TIMEOUT,
) {
  const started = Date.now();
  while (Date.now() - started < timeoutMs) {
    const logs = readTelemetry(path).logs;
    if (predicate(logs)) return logs;
    // The external reirin process writes asynchronously; fake timers cannot drive it.
    await Bun.sleep(50);
  }
  throw new Error(`Timed out waiting for notification telemetry.\n${JSON.stringify(readTelemetry(path))}`);
}

function bellCount(path: string) {
  if (!existsSync(path)) return 0;
  return [...readFileSync(path)].filter((byte) => byte === 0x07).length;
}

async function waitForBellCount(path: string, expected: number) {
  const started = Date.now();
  while (Date.now() - started < TIMEOUT) {
    if (bellCount(path) === expected) return;
    await Bun.sleep(50);
  }
  throw new Error(
    `Timed out waiting for ${expected} terminal bell(s); received ${bellCount(path)}.`,
  );
}

// Other first-party handlers (computer-use release, Herdr) share these
// lifecycle events; the contract under test is the sound handler's.
const SOUND_HANDLER_START = {
  PostTurnEnd: {
    scope: "hooks",
    event: "handler_start",
    bodyIncludes: ["lifecycle_event=PostTurnEnd", "handler=reirin.sound.turn_end"],
  },
  AttentionRequired: {
    scope: "hooks",
    event: "handler_start",
    bodyIncludes: ["lifecycle_event=AttentionRequired", "handler=reirin.sound.attention_required"],
  },
} as const;

function handlerStartCount(logs: readonly TelemetryLog[], lifecycleEvent: keyof typeof SOUND_HANDLER_START) {
  return logs.filter((log) => matchesLog(log, SOUND_HANDLER_START[lifecycleEvent])).length;
}

function handlerTurnId(logs: readonly TelemetryLog[], lifecycleEvent: keyof typeof SOUND_HANDLER_START) {
  const log = findLog(logs, SOUND_HANDLER_START[lifecycleEvent]);
  const turnId = log?.attrs["reirin.turn_id"];
  if (typeof turnId !== "number") {
    throw new Error(`Missing ${lifecycleEvent} turn ID.\n${JSON.stringify(logs)}`);
  }
  return turnId;
}

// Main's in-process TUI registered `reirin.sound.*` lifecycle handlers. The
// daemon TUI instead plays sounds in its client (STANDARD.md, Desktop Client and Daemon Protocol),
// so its host has no sound handler: the event is dispatched once when every
// registered handler (Herdr, computer use, user hooks) starts exactly once
// in main's interactive scope, and the client logs each sound it plays.
function lifecycleDispatches(logs: readonly TelemetryLog[], lifecycleEvent: keyof typeof SOUND_HANDLER_START) {
  const starts = new Map<string, number>();
  for (const log of logs) {
    if (!matchesLog(log, { scope: "hooks", event: "handler_start", bodyIncludes: [`lifecycle_event=${lifecycleEvent} `, "scope=interactive"] })) continue;
    const handler = /handler=(\S+)/.exec(log.body)?.[1] ?? "";
    starts.set(handler, (starts.get(handler) ?? 0) + 1);
  }
  const counts = new Set(starts.values());
  return counts.size === 1 ? [...counts][0]! : counts.size === 0 ? 0 : -1;
}

function soundPlays(logs: readonly TelemetryLog[], kind: "turn_end" | "attention_required") {
  return logs.filter((log) => matchesLog(log, { scope: "notifications", bodyIncludes: `sound play kind=${kind} ` })).length;
}

test.skipIf(!tmuxAvailable())(
  "/sound toggles both events immediately and persists the profile",
  async () => {
    const fixture = createNotificationRoot({
      turn_end: false,
      attention_required: false,
    });
    const gateway = startFakeProvider([
      fakeProviderFinalText("NOTIFICATION_COMMAND_COMPLETE"),
    ]);
    const telemetryPath = join(fixture.root, "telemetry.jsonl");
    const stderrPath = join(fixture.root, "stderr.log");
    const settingsPath = join(fixture.home, ".reirin", "settings.json");
    writeFileSync(stderrPath, "");
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: notificationCommand(telemetryPath),
        cwd: fixture.workspace,
        env: notificationEnv(fixture.home, gateway),
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/sound");
      await session.waitForText("* sound: on", TIMEOUT);
      expect(await session.captureFullScrollback()).not.toContain(
        "saved to user settings",
      );

      let settings = JSON.parse(readFileSync(settingsPath, "utf8"));
      expect(settings.notifications).toEqual({
        turn_end: true,
        attention_required: true,
        max: false,
      });

      await session.sendText("/sound off");
      await session.waitForText("* sound: off", TIMEOUT);
      settings = JSON.parse(readFileSync(settingsPath, "utf8"));
      expect(settings.notifications).toEqual({
        turn_end: false,
        attention_required: false,
        max: false,
      });

      await session.sendText("/sound on");
      await session.waitForPane(
        (pane) => (pane.match(/\* sound: on/g)?.length ?? 0) >= 2,
        TIMEOUT,
      );
      settings = JSON.parse(readFileSync(settingsPath, "utf8"));
      expect(settings.notifications).toEqual({
        turn_end: true,
        attention_required: true,
        max: false,
      });

      await session.sendText("Finish this command-enabled notification fixture.");
      await session.waitForText("NOTIFICATION_COMMAND_COMPLETE", TIMEOUT);
      const trace = await waitForLogs(telemetryPath,
      (value) => lifecycleDispatches(value, "PostTurnEnd") === 1 && soundPlays(value, "turn_end") === 1,);

      expect(lifecycleDispatches(trace, "PostTurnEnd")).toBe(1);
      expect(soundPlays(trace, "turn_end")).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "notifications sound handler runs after a real interactive turn",
  async () => {
    const fixture = createNotificationRoot();
    const gateway = startFakeProvider([
      fakeProviderFinalText("NOTIFICATION_TURN_COMPLETE"),
    ]);
    const telemetryPath = join(fixture.root, "telemetry.jsonl");
    const stderrPath = join(fixture.root, "stderr.log");
    writeFileSync(stderrPath, "");
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: notificationCommand(telemetryPath),
        cwd: fixture.workspace,
        env: notificationEnv(fixture.home, gateway),
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Finish this notification fixture.");
      await session.waitForText("NOTIFICATION_TURN_COMPLETE", TIMEOUT);
      const trace = await waitForLogs(telemetryPath,
      (value) => lifecycleDispatches(value, "PostTurnEnd") === 1 && soundPlays(value, "turn_end") === 1,);

      expect(lifecycleDispatches(trace, "PostTurnEnd")).toBe(1);
      expect(soundPlays(trace, "turn_end")).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test(
  "reirin ask keeps redirected stdout JSON and stderr byte-clean with notifications enabled",
  async () => {
    const fixture = createNotificationRoot();
    const gateway = startFakeProvider([
      fakeProviderFinalText("NOTIFICATION_ASK_COMPLETE"),
    ]);
    const telemetryPath = join(fixture.root, "telemetry.jsonl");
    try {
      const result = await runReirin(
        [
          ...notificationTraceArgs(telemetryPath),
          "ask", "--json", "--no-save",
          "Finish the ask notification fixture.",
        ],
        {
          cwd: fixture.workspace,
          env: notificationEnv(fixture.home, gateway),
          timeoutMs: TIMEOUT,
        },
      );

      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output.trim()).toBe("NOTIFICATION_ASK_COMPLETE");
      expect(result.stderr).toBe("");
      const trace = await waitForLogs(telemetryPath,
      (value) => handlerStartCount(value, "PostTurnEnd") === 1,);
      expect(findLog(trace, { scope: "hooks", event: "handler_start", bodyIncludes: "scope=ask" })).toBeDefined();
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "reirin ask correlates permission attention and turn-end notifications",
  async () => {
    const fixture = createNotificationRoot();
    const marker = join(fixture.workspace, "ask-permission-marker.txt");
    const gateway = startFakeProvider([
      fakeShellRun("ask_permission_1", "touch ask-permission-marker.txt", {
        timeout_ms: 600_000,
      }),
      fakeProviderFinalText("NOTIFICATION_ASK_PERMISSION_COMPLETE"),
    ]);
    const telemetryPath = join(fixture.root, "telemetry.jsonl");
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: notificationCommand(telemetryPath, "ask", "--no-save", "Try the prepared command."),
        cwd: fixture.workspace,
        env: notificationEnv(fixture.home, gateway),
        remainOnExit: true,
      });
      await session.waitForText("Approve? [y/N]", TIMEOUT);
      expect(existsSync(marker)).toBe(false);
      await session.sendText("n");
      await session.waitForText("NOTIFICATION_ASK_PERMISSION_COMPLETE", TIMEOUT);

      const trace = await waitForLogs(telemetryPath,
      (value) =>
        handlerStartCount(value, "AttentionRequired") === 1 &&
        handlerStartCount(value, "PostTurnEnd") === 1,);
      const attentionTurnId = handlerTurnId(trace, "AttentionRequired");
      expect(attentionTurnId).toBeGreaterThan(0);
      expect(handlerTurnId(trace, "PostTurnEnd")).toBe(attentionTurnId);
      expect(findLog(trace, { scope: "notifications", bodyIncludes: "sound play kind=attention_required" })).toBeDefined();
      expect(findLog(trace, { scope: "notifications", bodyIncludes: "sound play kind=turn_end" })).toBeDefined();
      expect(existsSync(marker)).toBe(false);
    } finally {
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "notifications sound handler runs once when a real permission blocks",
  async () => {
    // Keep direct interaction sounds off so the raw pane capture isolates the
    // attention-required transition.
    const fixture = createNotificationRoot({
      turn_end: false,
      attention_required: true,
    });
    const marker = join(fixture.workspace, "permission-marker.txt");
    const gateway = startFakeProvider([
      fakeShellRun("permission_1", "touch permission-marker.txt", {
        timeout_ms: 600_000,
      }),
      fakeProviderFinalText("NOTIFICATION_PERMISSION_COMPLETE"),
    ]);
    const telemetryPath = join(fixture.root, "telemetry.jsonl");
    const stderrPath = join(fixture.root, "stderr.log");
    const paneOutputPath = join(fixture.root, "pane-output.bin");
    writeFileSync(stderrPath, "");
    writeFileSync(paneOutputPath, "");
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: notificationCommand(telemetryPath),
        cwd: fixture.workspace,
        env: notificationEnv(fixture.home, gateway),
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      session.startPaneOutputCapture(paneOutputPath);
      await session.sendText("Try the prepared command.");
      await session.waitForText(COMMAND_APPROVAL_PROMPT, TIMEOUT);
      const waitingTrace = await waitForLogs(telemetryPath,
      (value) => lifecycleDispatches(value, "AttentionRequired") === 1 && soundPlays(value, "attention_required") === 1,);

      expect(lifecycleDispatches(waitingTrace, "AttentionRequired")).toBe(1);
      expect(soundPlays(waitingTrace, "attention_required")).toBe(1);
      expect(existsSync(marker)).toBe(false);
      await waitForBellCount(paneOutputPath, 1);
      await Bun.sleep(250);
      expect(bellCount(paneOutputPath)).toBe(1);

      await session.sendKeys("3");
      await session.waitForText("NOTIFICATION_PERMISSION_COMPLETE", TIMEOUT);
      expect(existsSync(marker)).toBe(false);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);
