import { afterEach, describe, expect, test } from "bun:test";
import {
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
import {
  debugArgs,
  fakeProviderFinalText,
  fakeShellRun,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { expectPermissionModeContext } from "./permission-mode-context";
import { findLog, readTelemetry } from "./telemetry-log";

const WARNING = "Full access enabled: reirin permission checks disabled";
const COMMAND_APPROVAL_PROMPT = "Would you like to run the following command?";
const TIMEOUT = 30_000;
const CONFIGURED_SANDBOX = process.platform === "darwin" ? "os" : "none";

function permissionTraceArgs(telemetryPath: string): string[] {
  return debugArgs({ telemetryLog: telemetryPath, logScopes: "permission", logLevel: "debug" });
}

function permissionTraceCommand(telemetryPath: string): string {
  return [REIRIN_BIN, ...permissionTraceArgs(telemetryPath)]
    .map((arg) => `'${arg.replace(/'/g, "'\\''")}'`)
    .join(" ");
}

let session: TmuxSession | null = null;
let gateway: { stop(): void } | null = null;
const tempRoots: string[] = [];

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  gateway?.stop();
  gateway = null;
  for (const root of tempRoots.splice(0)) {
    rmSync(root, { recursive: true, force: true });
  }
});

function createFixture(prefix: string) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace);
  tempRoots.push(root);
  return {
    root,
    home,
    workspace: realpathSync(workspace),
    settingsPath: join(home, ".reirin", "settings.json"),
  };
}

async function waitForProviderRequestCount(
  fake: { requestCount(): number },
  expected: number,
): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (fake.requestCount() >= expected) return;
    await Bun.sleep(25);
  }
  throw new Error(
    `Timed out waiting for ${expected} provider request(s); received ${fake.requestCount()}`,
  );
}

async function waitForSavedPermissionMode(settingsPath: string, expected: string): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (JSON.parse(readFileSync(settingsPath, "utf8")).permission_mode === expected) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for permission mode ${expected}`);
}

describe("full-access permission mode", () => {
  test(
    "--full-access warns once, bypasses configured denial, and keeps stdout clean",
    async () => {
      const fixture = createFixture("reirin-yolo-headless-");
      const markerPath = join(fixture.workspace, "yolo-command.txt");
      const telemetryPath = join(fixture.root, "permission-telemetry.jsonl");
      writeFileSync(
        fixture.settingsPath,
        JSON.stringify({
          permission_mode: "ask",
          sandbox: CONFIGURED_SANDBOX,
          permission: { bash: "deny" },
          future_setting: { preserved: true },
        }) + "\n",
      );

      const fake = startFakeProvider([
        fakeShellRun(
          "yolo_command",
          `printf 'YOLO_COMMAND_OK\\n' > ${JSON.stringify(markerPath)}`,
          { timeout_ms: 600_000 },
        ),
        fakeProviderFinalText("YOLO_HEADLESS_DONE"),
      ]);
      gateway = fake;

      const result = await runReirin(
        [
          ...permissionTraceArgs(telemetryPath),
          "ask", "--full-access", "--json", "--no-save",
          "Run the fixture command exactly once.",
        ],
        {
          cwd: fixture.workspace,
          env: fake.env(fixture.home),
          timeoutMs: TIMEOUT,
        },
      );

      expect(result.code).toBe(0);
      expect(result.stderr.startsWith(`${WARNING}\n`)).toBe(true);
      expect(result.stderr.match(new RegExp(WARNING, "g"))).toHaveLength(1);
      expect(result.stdout).not.toContain(WARNING);
      const output = JSON.parse(result.stdout.trim()) as {
        output: string;
        tool_calls: Array<{ name: string; status: string }>;
      };
      expect(output.output).toContain("YOLO_HEADLESS_DONE");
      expect(
        output.tool_calls.some(
          (call) => call.name === "shell" && call.status === "success",
        ),
      ).toBe(true);
      expect(readFileSync(markerPath, "utf8")).toBe("YOLO_COMMAND_OK\n");
      expect(fake.classifierRequests).toHaveLength(0);
      expectPermissionModeContext(fake.requests[0]!.body, "full-access");
      expect(findLog(readTelemetry(telemetryPath).logs, {
        scope: "permission", event: "auto_review_start",
      })).toBeUndefined();

      const stored = JSON.parse(readFileSync(fixture.settingsPath, "utf8"));
      expect(stored).toMatchObject({
        permission_mode: "ask",
        sandbox: CONFIGURED_SANDBOX,
        yolo_acknowledged: true,
        future_setting: { preserved: true },
      });
    },
    TIMEOUT,
  );

  test.each(["full-access", "Full-Access"])(
    "status accepts %s in profile and workspace settings and publishes the canonical ID",
    async (mode) => {
      const fixture = createFixture("reirin-full-access-status-");
      writeFileSync(fixture.settingsPath, JSON.stringify({ permission_mode: mode }));
      const env = { HOME: fixture.home };
      const configured = await runReirin(["status", "--json"], { cwd: fixture.workspace, env });
      expect(configured.code).toBe(0);
      expect(configured.stderr).toBe("");
      expect(JSON.parse(configured.stdout).permission_mode).toBe("full-access");
      const fake = startFakeProvider([fakeProviderFinalText("FULL_ACCESS_CONFIG_DONE")]);
      gateway = fake;
      const request = await runReirin(["ask", "--no-save", "--json", "Reply once."], {
        cwd: fixture.workspace,
        env: fake.env(fixture.home),
        timeoutMs: TIMEOUT,
      });
      expect(request.code).toBe(0);
      expect(request.stderr).toBe(`${WARNING}\n`);
      expect(JSON.parse(request.stdout).output).toContain("FULL_ACCESS_CONFIG_DONE");
      expect(JSON.parse(readFileSync(fixture.settingsPath, "utf8"))).toMatchObject({
        permission_mode: mode,
        yolo_acknowledged: true,
      });
      writeFileSync(fixture.settingsPath, JSON.stringify({
        permission_mode: "ask",
        workspaces: { [fixture.workspace]: { permission_mode: mode } },
      }));
      const overridden = await runReirin(["status", "--json"], {
        cwd: fixture.workspace,
        env,
      });
      expect(overridden.code).toBe(0);
      expect(JSON.parse(overridden.stdout).permission_mode).toBe("full-access");
      const text = await runReirin(["permissions"], {
        cwd: fixture.workspace,
        env,
      });
      expect(text.code).toBe(0);
      expect(text.stdout).toMatch(/^Mode +full access$/m);
      expect(JSON.parse(readFileSync(fixture.settingsPath, "utf8")).permission_mode).toBe("ask");
    },
    TIMEOUT,
  );

  test(
    "full access runs a shell command exactly once without automatic review",
    async () => {
      const fixture = createFixture("reirin-yolo-ps-once-");
      const psPath = join(fixture.workspace, "ps.txt");
      const attemptsPath = join(fixture.workspace, "attempts.txt");
      writeFileSync(
        fixture.settingsPath,
        JSON.stringify({
          permission_mode: "full-access",
          yolo_acknowledged: true,
        }) + "\n",
      );

      const fake = startFakeProvider([
        fakeShellRun(
          "yolo_ps",
          `ps -p $$ -o pid= > ${JSON.stringify(psPath)}; printf x >> ${JSON.stringify(attemptsPath)}`,
          { timeout_ms: 600_000 },
        ),
        fakeProviderFinalText("YOLO_PS_DONE"),
      ]);
      gateway = fake;

      const result = await runReirin(
        ["ask", "--full-access", "--json", "--no-save", "Run the ps fixture once."],
        {
          cwd: fixture.workspace,
          env: fake.env(fixture.home),
          timeoutMs: TIMEOUT,
        },
      );

      expect(result.code).toBe(0);
      expect(readFileSync(psPath, "utf8").trim()).toMatch(/^\d+$/);
      expect(readFileSync(attemptsPath, "utf8")).toBe("x");
      expect(fake.classifierRequests).toHaveLength(0);
      expect(fake.requests).toHaveLength(2);
    },
    TIMEOUT,
  );
});

describe.skipIf(!tmuxAvailable())("full-access interactive mode", () => {
  test(
    "Shift+Tab persists each mode and slash commands accept case variants of full-access",
    async () => {
      const fixture = createFixture("reirin-yolo-tui-");
      const stderrPath = join(fixture.root, "stderr.log");
      writeFileSync(
        fixture.settingsPath,
        JSON.stringify({
          permission_mode: "ask",
          sandbox: CONFIGURED_SANDBOX,
          yolo_acknowledged: false,
        }) + "\n",
      );
      writeFileSync(stderrPath, "");
      // The TUI refuses to start without a configured provider; it is never called.
      const fake = startFakeProvider([]);
      gateway = fake;

      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: fake.env(fixture.home),
      });

      await session.waitForText("ask  gpt-5", TIMEOUT);
      await session.sendKeys("BTab");
      await waitForSavedPermissionMode(fixture.settingsPath, "auto");
      await session.sendKeys("BTab");
      await waitForSavedPermissionMode(fixture.settingsPath, "full-access");
      await session.waitForPane(() => JSON.parse(readFileSync(fixture.settingsPath, "utf8")).yolo_acknowledged === true, TIMEOUT);

      const stored = JSON.parse(readFileSync(fixture.settingsPath, "utf8"));
      expect(stored).toMatchObject({
        permission_mode: "full-access",
        sandbox: CONFIGURED_SANDBOX,
        yolo_acknowledged: true,
      });

      await session.sendKeys("BTab");
      await waitForSavedPermissionMode(fixture.settingsPath, "ask");
      await session.sendText("/status");
      const statusPane = await session.waitForText(/^ +Workspace +\//m, TIMEOUT);
      expect(statusPane).toMatch(/Permissions +ask/);
      expect(statusPane).not.toContain("sandbox=");
      for (const mode of ["full-access", "FULL-ACCESS"]) {
        await session.sendText(`/permissions ${mode}`);
        await session.waitForText("mode set to full access", TIMEOUT);
        await waitForSavedPermissionMode(fixture.settingsPath, "full-access");
        expect(JSON.parse(readFileSync(fixture.settingsPath, "utf8")).permission_mode).toBe("full-access");
        await session.sendKeys("BTab");
        await waitForSavedPermissionMode(fixture.settingsPath, "ask");
      }
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    45_000,
  );

  test(
    "Shift+Tab applies auto to a later tool call in the active turn",
    async () => {
      const fixture = createFixture("reirin-live-permission-auto-");
      const markerPath = join(fixture.workspace, "auto-marker.txt");
      const stderrPath = join(fixture.root, "stderr.log");
      const telemetryPath = join(fixture.root, "telemetry.jsonl");
      writeFileSync(
        fixture.settingsPath,
        JSON.stringify({
          permission_mode: "ask",
          sandbox: CONFIGURED_SANDBOX,
          yolo_acknowledged: true,
        }) + "\n",
      );
      writeFileSync(stderrPath, "");

      let releaseToolCall: (() => void) | undefined;
      const toolCallGate = new Promise<void>((resolve) => {
        releaseToolCall = resolve;
      });
      const fake = startFakeProvider([
        async () => {
          await toolCallGate;
          return fakeShellRun(
            "live_auto_command",
            `printf 'LIVE_AUTO_OK\\n' > ${JSON.stringify(markerPath)}`,
            { timeout_ms: 600_000 },
          );
        },
        fakeProviderFinalText("LIVE_AUTO_DONE"),
      ]);
      gateway = fake;

      session = await TmuxSession.create({
        cmd: permissionTraceCommand(telemetryPath),
        cwd: fixture.workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: fake.env(fixture.home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the requested marker command.");
      await waitForProviderRequestCount(fake, 1);
      await session.sendKeys("BTab");
      await waitForSavedPermissionMode(fixture.settingsPath, "auto");
      releaseToolCall?.();

      const settledPane = await session.waitForPane(
        (pane) => pane.includes("LIVE_AUTO_DONE") || pane.includes(COMMAND_APPROVAL_PROMPT),
        TIMEOUT,
      );
      expect(settledPane).toContain("LIVE_AUTO_DONE");
      expect(settledPane).not.toContain(COMMAND_APPROVAL_PROMPT);
      expect(readFileSync(markerPath, "utf8")).toBe("LIVE_AUTO_OK\n");
      expect(fake.classifierRequests).toHaveLength(1);
      expect(findLog(readTelemetry(telemetryPath).logs, {
        scope: "permission", bodyIncludes: "tool_name=shell permission_mode=auto",
      })).toBeDefined();
      expect(JSON.parse(readFileSync(fixture.settingsPath, "utf8"))).toMatchObject({
        permission_mode: "auto",
      });
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    45_000,
  );

  test(
    "Shift+Tab tightening to ask gates a later tool call in the active turn",
    async () => {
      const fixture = createFixture("reirin-live-permission-ask-");
      const markerPath = join(fixture.workspace, "ask-marker.txt");
      const stderrPath = join(fixture.root, "stderr.log");
      const telemetryPath = join(fixture.root, "telemetry.jsonl");
      writeFileSync(
        fixture.settingsPath,
        JSON.stringify({
          permission_mode: "auto",
          sandbox: CONFIGURED_SANDBOX,
          yolo_acknowledged: true,
        }) + "\n",
      );
      writeFileSync(stderrPath, "");

      let releaseToolCall: (() => void) | undefined;
      const toolCallGate = new Promise<void>((resolve) => {
        releaseToolCall = resolve;
      });
      const fake = startFakeProvider([
        async () => {
          await toolCallGate;
          return fakeShellRun(
            "live_ask_command",
            `printf 'LIVE_ASK_WRONG\\n' > ${JSON.stringify(markerPath)}`,
            { timeout_ms: 600_000 },
          );
        },
        fakeProviderFinalText("LIVE_ASK_DONE"),
      ]);
      gateway = fake;

      session = await TmuxSession.create({
        cmd: permissionTraceCommand(telemetryPath),
        cwd: fixture.workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: fake.env(fixture.home),
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the requested marker command.");
      await waitForProviderRequestCount(fake, 1);
      await session.sendKeys("BTab");
      await waitForSavedPermissionMode(fixture.settingsPath, "full-access");
      await session.sendKeys("BTab");
      await waitForSavedPermissionMode(fixture.settingsPath, "ask");
      releaseToolCall?.();

      const settledPane = await session.waitForPane(
        (pane) => pane.includes(COMMAND_APPROVAL_PROMPT) || pane.includes("LIVE_ASK_DONE"),
        TIMEOUT,
      );
      expect(settledPane).toContain(COMMAND_APPROVAL_PROMPT);
      expect(settledPane).not.toContain("LIVE_ASK_DONE");
      expect(existsSync(markerPath)).toBe(false);
      expect(fake.classifierRequests).toHaveLength(0);
      expect(findLog(readTelemetry(telemetryPath).logs, {
        scope: "permission", bodyIncludes: "tool_name=shell permission_mode=ask",
      })).toBeDefined();

      await session.sendKeys("3");
      await session.waitForText("LIVE_ASK_DONE", TIMEOUT);
      expect(existsSync(markerPath)).toBe(false);
      expect(JSON.parse(readFileSync(fixture.settingsPath, "utf8"))).toMatchObject({
        permission_mode: "ask",
      });
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    45_000,
  );

});
