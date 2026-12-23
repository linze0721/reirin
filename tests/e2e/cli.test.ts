import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { createServer } from "node:net";
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { platform, tmpdir } from "node:os";
import { join, sep } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  prepareTestHome,
  REPO_ROOT,
  runReirin,
  writeTestConfig,
} from "../evals/eval-helpers";
import {
  FAKE_PROVIDER_ID,
  FAKE_PROVIDER_KEY,
  FAKE_PROVIDER_MODEL,
  chatContentText,
  fakeProviderFinalText,
  fakeProviderToolCall,
  fakeProviderSettings,
  fakeProviderSse,
  parseChatRequest,
  startFakeProvider,
  runningAsRoot,
  lastNonReminderMessage,
  stripTurnContext,
  writeFakeProviderSettings,
} from "./tmux-helpers";

const TIMEOUT = 15_000;
const MISSING_PROVIDER_MESSAGE =
  'reirin has no model provider configured. Add one to ~/.reirin/settings.json, for example: {"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1","auth":{"type":"none"}}},"model":"local/llama3"}';
const MISSING_PROVIDER_KEY_MESSAGE =
  "The configured provider credential is unavailable. Add its API key with /provider or reirin provider add --api-key-stdin.";
const MODERN_MCP_FIXTURE = join(
  import.meta.dirname,
  "fixtures",
  "mcp-modern-stdio.mjs",
);

function maxLineWidth(text: string): number {
  return Math.max(...text.split(/\r?\n/).map((line) => Bun.stringWidth(line)));
}

function sourceVersion(): string {
  const result = spawnSync("git", ["rev-parse", "--short=12", "HEAD"], {
    cwd: REPO_ROOT,
    encoding: "utf8",
  });
  return result.status === 0 ? result.stdout.trim() || "unknown" : "unknown";
}

function doctorSessionDiagnosticsLimit(): number {
  const source = readFileSync(
    join(REPO_ROOT, "src/core/cli/doctor_runtime.zig"),
    "utf8",
  );
  const match = source.match(/const default_session_diagnostics_limit: usize = (\d+);/);
  if (!match) throw new Error("doctor session diagnostics limit not found");
  return Number(match[1]);
}


function snapshotTree(root: string): string[] {
  const entries: string[] = [];
  const visit = (path: string, relative: string): void => {
    const info = lstatSync(path);
    entries.push(
      `${relative}|${info.isDirectory() ? "dir" : "file"}|${info.mode & 0o777}|${info.size}`,
    );
    if (!info.isDirectory()) return;
    for (const name of readdirSync(path).sort()) {
      visit(join(path, name), relative ? join(relative, name) : name);
    }
  };
  visit(root, "");
  return entries;
}

function writeConversationSession(
  home: string,
  workspaceRoot: string,
  sessionId: string,
  opts: {
    createdAtMs?: number;
    updatedAtMs?: number;
    title?: string | null;
    conversationLanguage?: string;
    turns?: string[];
  } = {},
): void {
  const sessionDir = join(home, ".reirin", "sessions", sessionId);
  mkdirSync(sessionDir, { recursive: true, mode: 0o700 });
  chmodSync(join(home, ".reirin"), 0o700);
  chmodSync(join(home, ".reirin", "sessions"), 0o700);
  chmodSync(sessionDir, 0o700);
  writeFileSync(
    join(sessionDir, "session.json"),
    JSON.stringify({
      schema_version: 4,
      id: sessionId,
      origin_workspace_root: workspaceRoot,
      workspace_root: workspaceRoot,
      created_at_ms: opts.createdAtMs ?? 1,
      updated_at_ms: opts.updatedAtMs ?? 2,
      conversation_language: opts.conversationLanguage ?? "en",
      model: FAKE_PROVIDER_MODEL,
      effort: "auto",
      fast_mode: false,
      title: opts.title ?? null,
      subagent_child: false,
    }) + "\n",
    { mode: 0o600 },
  );

  let seq = 0;
  const frames: string[] = [];
  for (const text of opts.turns ?? []) {
    const append = (event: object): void => {
      seq += 1;
      frames.push(JSON.stringify({
        schema_version: 5,
        seq,
        timestamp_ms: opts.updatedAtMs ?? 2,
        event,
      }));
    };
    append({ user: { text, images: [], work_id: null } });
    append({ assistant: { text: "done" } });
    append({ turn_completed: {} });
  }
  const eventsPath = join(sessionDir, "events.jsonl");
  writeFileSync(
    eventsPath,
    frames.length > 0 ? `${frames.join("\n")}\n` : "",
    { mode: 0o600 },
  );
  const updatedSeconds = (opts.updatedAtMs ?? 2) / 1000;
  utimesSync(eventsPath, updatedSeconds, updatedSeconds);
  writeFileSync(join(sessionDir, "session.lock"), "", { mode: 0o600 });
}

describe("cli: help", () => {
  test(
    "top-level help aliases render one plain navigation page",
    async () => {
      const outputs: string[] = [];
      for (const args of [["help"], ["--help"], ["-h"]]) {
        const result = await runReirin(args);
        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        outputs.push(result.stdout);
      }

      expect(outputs[1]).toBe(outputs[0]);
      expect(outputs[2]).toBe(outputs[0]);
      const stdout = outputs[0]!;
      expect(stdout).not.toContain("\x1b[");
      expect(stdout).not.toContain("\x1b]2;");
      expect(stdout).toStartWith(
        `reirin ${sourceVersion()}\nFast, native coding agent for the terminal.\n`,
      );
      expect(stdout).toContain("Commands:\n");
      for (const removed of ["login", "logout", "setup", "teams", "credits"]) {
        expect(stdout).not.toMatch(new RegExp(`^  ${removed}\\b`, "m"));
      }
      for (const flag of [
        "--context-limit <spec>",
        "--add-dir <path>",
        "-c",
        "-r",
        "--resume <last|id>",
        "session resume [last|id]",
        "-v, --version",
      ]) {
        expect(stdout).toContain(flag);
      }
      for (const removed of ["--resume-last", "--resume-<id>", "--continue"]) {
        expect(stdout).not.toContain(removed);
      }
      expect(stdout).toContain("\nKeys:\n");
      const debuggingSections = stdout.split("\nDebugging:\n");
      expect(debuggingSections).toHaveLength(2);
      const debuggingFlags = debuggingSections[1]!
        .split("\n\n", 1)[0]!
        .split("\n")
        .filter((row) => row.startsWith("  --"))
        .map((row) => row.slice(2).split("  ", 1)[0]);
      for (const flag of [
        "--log-level <debug|info|warn|error>",
        "--log-scopes <a,b,c>",
        "--log-stderr",
        "--telemetry-log <path>",
        "--record <path>",
        "--record-input",
        "--debug-record",
        "--debug-record-silent-banner",
        "--sync-updates <on|off>",
        "--tsp <on|off>",
        "--record-tsp <path>",
        "--bench",
      ]) {
        expect(debuggingFlags).toContain(flag);
      }
      expect(stdout).not.toContain("replay <tape>");
    },
    TIMEOUT,
  );

  test(
    "reirin ask help documents every option through both aliases",
    async () => {
      const outputs: string[] = [];
      for (const alias of ["--help", "-h"]) {
        const result = await runReirin(["ask", alias]);
        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        outputs.push(result.stdout);
      }
      expect(outputs[1]).toBe(outputs[0]);
      for (const option of [
        "--auto", "--full-access", "--model <id>", "--effort <level>",
        "--fast", "--no-fast", "--reply-style <id>", "--language <id>",
        "--image PATH", "--system TEXT", "--json", "--quiet", "--prompt-permissions",
        "--no-save", "--no-color", "--resume <last|id>", "--resume-id <id>",
        "--continue-recovery",
      ]) {
        expect(outputs[0]).toContain(option);
      }
    },
    TIMEOUT,
  );

  test(
    "subcommand help documents its options",
    async () => {
      const pages: Array<{ args: string[]; expected: string[] }> = [
        {
          args: ["session", "--help"],
          expected: [
            "session <last|id>|--id <id>",
            "session resume [last|<id>]",
            "session recover <id>|--id <id>",
          ],
        },
        {
          args: ["session", "resume", "--help"],
          expected: ["session resume [last|<id>]", "session recover <id>|--id <id>"],
        },
        {
          args: ["acp", "--help"],
          expected: ["Usage:\n  reirin acp [--auto|--full-access] [--model <id>] [--log-file <path>]"],
        },
        { args: ["acp", "-h"], expected: ["--auto", "--full-access", "--model <id>", "--log-file <path>"] },
        { args: ["replay", "--help"], expected: ["--golden <path>"] },
      ];
      for (const { args, expected } of pages) {
        const r = await runReirin(args);
        expect(r.code).toBe(0);
        expect(r.stderr).toBe("");
        for (const text of expected) expect(r.stdout).toContain(text);
      }
    },
    TIMEOUT,
  );

  test(
    "reirin acp rejects unknown, incomplete, and conflicting options",
    async () => {
      for (const args of [["--bogus"], ["--model"], ["--log-file"], ["--auto", "--full-access"], ["--auto", "--auto"]]) {
        const result = await runReirin(["acp", ...args]);
        expect(result.code).toBe(1);
        expect(result.stdout).toBe("");
        expect(result.stderr).toContain(
          "usage: reirin acp [--auto|--full-access] [--model <id>] [--log-file <path>]\n",
        );
        expect(result.stderr).toContain("Run `reirin acp --help`");
      }
    },
    TIMEOUT,
  );

  test(
    "help aliases respect COLUMNS=60",
    async () => {
      for (const alias of ["help", "--help", "-h"]) {
        const r = await runReirin([alias], { env: { COLUMNS: "60" } });
        expect(r.code).toBe(0);
        expect(r.stderr).toBe("");
        expect(r.stdout).toContain("Commands:");
        expect(maxLineWidth(r.stdout)).toBeLessThanOrEqual(60);
      }
    },
    TIMEOUT,
  );

  test(
    "reirin requires a path for --record",
    async () => {
      const r = await runReirin(["--record"]);
      expect(r.code).not.toBe(0);
      expect(r.stderr).toContain("reirin: missing value for debugging flag");
      expect(r.stderr).not.toContain("visual terminal capture:");
    },
    TIMEOUT,
  );
});

describe("cli: version", () => {
  test(
    "reirin --version and -v print the source hash or unknown",
    async () => {
      for (const alias of ["--version", "-v"]) {
        const r = await runReirin([alias]);
        expect(r.code).toBe(0);
        expect(r.stdout).toBe(`${sourceVersion()}\n`);
        expect(r.stderr).toBe("");
      }
    },
    TIMEOUT,
  );
});

describe("cli: status", () => {
  test(
    "status and doctor expose the MCP profile error that blocks ask startup",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-mcp-config-diagnostic-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const reirinDir = join(home, ".reirin");
      mkdirSync(reirinDir, { recursive: true, mode: 0o700 });
      mkdirSync(workspace);
      writeFileSync(join(reirinDir, "mcp.json"), "{invalid json", { mode: 0o600 });
      const provider = startFakeProvider([]);

      try {
        const env = provider.env(realpathSync(home));
        prepareTestHome(home);
        const cwd = realpathSync(workspace);
        const before = snapshotTree(home);

        const statusText = await runReirin(["status"], { cwd, env });
        const statusJsonResult = await runReirin(["status", "--json"], { cwd, env });
        const doctorText = await runReirin(["doctor"], { cwd, env });
        const doctorJsonResult = await runReirin(["doctor", "--json"], { cwd, env });
        const ask = await runReirin(
          ["ask", "--json", "--no-save", "Do nothing."],
          { cwd, env },
        );

        for (const result of [statusText, statusJsonResult, doctorText, doctorJsonResult]) {
          expect(result.code).toBe(0);
          expect(result.stderr).toBe("");
        }
        expect(statusText.stdout).toMatch(/^MCP config +McpConfigInvalidJson$/m);
        expect(JSON.parse(statusJsonResult.stdout)).toMatchObject({
          kind: "status",
          mcp_config_error: "McpConfigInvalidJson",
        });
        expect(doctorText.stdout).toMatch(
          /^fail +mcp_config +failed to load ~\/\.reirin\/mcp\.json: McpConfigInvalidJson$/m,
        );
        const doctorJson = JSON.parse(doctorJsonResult.stdout);
        expect(doctorJson.fail_count).toBe(1);
        expect(
          doctorJson.checks.filter(
            (check: { name: string }) => check.name === "mcp_config",
          ),
        ).toEqual([
          {
            name: "mcp_config",
            status: "fail",
            detail: "failed to load ~/.reirin/mcp.json: McpConfigInvalidJson",
          },
        ]);
        expect(ask.code).toBe(1);
        expect(ask.stderr).toBe("");
        expect(JSON.parse(ask.stdout)).toMatchObject({
          exit_code: 1,
          error: "McpConfigInvalidJson",
        });
        expect(provider.requestCount()).toBe(0);
        expect(snapshotTree(home)).toEqual(before);

        writeFileSync(
          join(reirinDir, "mcp.json"),
          JSON.stringify({
            "MCP-Servers": { fixture: { command: "node" } },
          }) + "\n",
          { mode: 0o600 },
        );
        const warningStatus = await runReirin(["status", "--json"], { cwd, env });
        const warningDoctor = await runReirin(["doctor", "--json"], { cwd, env });
        expect(JSON.parse(warningStatus.stdout)).toMatchObject({
          mcp_config_warning: {
            cause: "suspicious_server_key",
            key: "MCP-Servers",
            additional_matches: 0,
          },
        });
        expect(
          JSON.parse(warningDoctor.stdout).checks.find(
            (check: { name: string }) => check.name === "mcp_config",
          ),
        ).toMatchObject({ status: "warn" });

        writeFileSync(join(reirinDir, "mcp.json"), '{"mcp":{}}\n', { mode: 0o600 });
        const validBefore = snapshotTree(home);
        const validStatus = await runReirin(["status", "--json"], { cwd, env });
        const validDoctor = await runReirin(["doctor", "--json"], { cwd, env });
        expect(validStatus.code).toBe(0);
        expect(validDoctor.code).toBe(0);
        expect(JSON.parse(validStatus.stdout)).not.toHaveProperty("mcp_config_error");
        expect(
          JSON.parse(validDoctor.stdout).checks.some(
            (check: { name: string }) => check.name === "mcp_config",
          ),
        ).toBe(false);
        expect(provider.requestCount()).toBe(0);
        expect(snapshotTree(home)).toEqual(validBefore);
      } finally {
        provider.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  for (const scenario of [
    { name: "no configured provider", configured: false, help: MISSING_PROVIDER_MESSAGE },
    { name: "a configured provider without its key", configured: true, help: MISSING_PROVIDER_KEY_MESSAGE },
  ]) {
    test(
      `status, doctor, and ask agree on ${scenario.name}`,
      async () => {
        const root = mkdtempSync(join(tmpdir(), "reirin-e2e-provider-diagnostics-"));
        const provider = startFakeProvider([], { definition: { auth: { type: "bearer" } } });
        try {
          const home = join(root, "home");
          const workspace = join(root, "workspace");
          mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
          mkdirSync(workspace);
          const settingsPath = join(home, ".reirin", "settings.json");
          const settingsFixture = scenario.configured ? fakeProviderSettings(provider) : {};
          writeFileSync(settingsPath, `${JSON.stringify(settingsFixture)}\n`, { mode: 0o600 });
          prepareTestHome(home);
          const settings = readFileSync(settingsPath, "utf8");
          const options = {
            cwd: realpathSync(workspace),
            env: { HOME: realpathSync(home) },
          };

          for (const command of ["status", "doctor"]) {
            const text = await runReirin([command], options);
            const json = await runReirin([command, "--json"], options);
            expect(text.code).toBe(0);
            expect(json.code).toBe(0);
            expect(text.stderr).toBe("");
            expect(json.stderr).toBe("");
            expect(text.stdout).toContain(scenario.help);
            const value = JSON.parse(json.stdout);
            expect(value.auth).toBe("missing");
            if (command === "status") {
              expect(value.auth_help).toBe(scenario.help);
            } else {
              expect(value.checks).toContainEqual({
                name: "auth", status: "fail", detail: scenario.help,
              });
            }
          }

          const ask = await runReirin(["ask", "--json", "--no-save", "Say hello."], options);
          expect(ask.code).toBe(1);
          expect(JSON.parse(ask.stdout).error).toBe("MissingCredentials");
          expect(ask.stderr).toContain(scenario.help);
          expect(readFileSync(settingsPath, "utf8")).toBe(settings);
          expect(existsSync(join(home, ".reirin", "credentials.json"))).toBe(false);
          expect(provider.requestCount()).toBe(0);
        } finally {
          provider.stop();
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test(
    "status and doctor report the configured provider without leaking its key",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-status-provider-"));
      const provider = startFakeProvider([]);
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const env = provider.env(realpathSync(home));
        const cwd = realpathSync(workspace);

        const statusText = await runReirin(["status"], { cwd, env });
        const statusJsonResult = await runReirin(["status", "--json"], { cwd, env });
        const doctorText = await runReirin(["doctor"], { cwd, env });
        const doctorJsonResult = await runReirin(["doctor", "--json"], { cwd, env });

        for (const result of [statusText, statusJsonResult, doctorText, doctorJsonResult]) {
          expect(result.code).toBe(0);
          expect(result.stderr).toBe("");
          expect(result.stdout).not.toContain(FAKE_PROVIDER_KEY);
        }
        const expected = {
          auth: "configured provider",
          model: FAKE_PROVIDER_MODEL,
          model_source: FAKE_PROVIDER_ID,
        };
        const statusJson = JSON.parse(statusJsonResult.stdout.trim());
        expect(statusJson).toMatchObject({
          ...expected,
          provider_endpoint: provider.baseUrl,
        });
        expect(statusJson).not.toHaveProperty("auth_help");
        const doctorJson = JSON.parse(doctorJsonResult.stdout.trim());
        expect(doctorJson).toMatchObject(expected);
        expect(doctorJson.fail_count).toBe(0);
        expect(doctorJson.checks).toContainEqual({
          name: "auth",
          status: "ok",
          detail: `configured provider is configured for ${FAKE_PROVIDER_ID}`,
        });
        expect(statusText.stdout).toMatch(/^Auth +configured provider$/m);
        expect(statusText.stdout).toContain(`  ${FAKE_PROVIDER_ID}  ${provider.baseUrl}\n`);
        expect(statusText.stdout).not.toContain("=");
        expect(doctorText.stdout).toMatch(/^Auth +configured provider$/m);
        expect(provider.requestCount()).toBe(0);
      } finally {
        provider.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "status and doctor report the build version, default permission mode auto, and the configured step limit",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-status-defaults-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        mkdirSync(join(home, ".reirin"), { mode: 0o700 });
        writeFileSync(
          join(home, ".reirin", "settings.json"),
          '{"max_agent_steps":3}\n',
          { mode: 0o600 },
        );
        const options = {
          cwd: realpathSync(workspace),
          env: { HOME: realpathSync(home) },
          timeoutMs: TIMEOUT,
        };

        const status = await runReirin(["status", "--json"], options);
        expect(status.code).toBe(0);
        const json = JSON.parse(status.stdout.trim());
        expect(json.kind).toBe("status");
        expect(json.version).toBe(sourceVersion());
        expect(json.permission_mode).toBe("auto");
        expect(json.agent_step_limit).toBe(3);
        // A non-zero override is shown; only the unlimited 0 drops the row.
        const statusText = await runReirin(["status"], options);
        expect(statusText.stdout).toMatch(/^Step limit +3$/m);
        const doctorText = await runReirin(["doctor"], options);
        expect(doctorText.stdout).toMatch(/^Step limit +3$/m);

        const doctor = await runReirin(["doctor", "--json"], options);
        expect(doctor.code).toBe(0);
        const startup = JSON.parse(doctor.stdout.trim()).checks.find(
          (check: { name: string }) => check.name === "startup",
        );
        expect(startup.detail).toContain("agent_step_limit=3");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "project profile-only settings are ignored before parsing and profile overrides win",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-profile-config-"));
      const provider = startFakeProvider([]);
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".reirin"), { recursive: true });
        mkdirSync(workspace);
        const homeRoot = realpathSync(home);
        const workspaceRoot = realpathSync(workspace);
        const env = provider.env(homeRoot, {
          model: `${FAKE_PROVIDER_ID}/anthropic/claude-sonnet-4.6`,
          permission_mode: "auto",
        });

        writeFileSync(
          join(workspace, ".reirin.json"),
          JSON.stringify({
            model: 123,
            permission_mode: "danger",
            permission: { bash: true },
            max_agent_steps: 7,
          }) + "\n",
        );

        const status = await runReirin(["status", "--json"], {
          cwd: workspaceRoot,
          env,
          timeoutMs: TIMEOUT,
        });
        expect(status.code).toBe(0);
        const first = JSON.parse(status.stdout.trim());
        expect(first.model).toBe("anthropic/claude-sonnet-4.6");
        expect(first.permission_mode).toBe("auto");
        expect(first.agent_step_limit).toBe(7);
        expect(status.stderr).toContain(
          "reirin: config project: ignored_project_user_only_setting; key=model",
        );
        expect(status.stderr).toContain(
          "reirin: config project: ignored_project_user_only_setting; key=permission_mode",
        );
        expect(status.stderr).toContain(
          "reirin: config project: ignored_project_user_only_setting; key=permission",
        );
        expect(status.stderr).not.toContain("danger");

        writeFakeProviderSettings(homeRoot, provider, { max_agent_steps: 6 });
        const global = await runReirin(["status", "--json"], {
          cwd: workspaceRoot,
          env,
          timeoutMs: TIMEOUT,
        });
        expect(global.code).toBe(0);
        expect(JSON.parse(global.stdout.trim()).agent_step_limit).toBe(6);

        writeFakeProviderSettings(homeRoot, provider, {
          workspaces: {
            [workspaceRoot]: { max_agent_steps: 4 },
          },
        });

        const overridden = await runReirin(["status", "--json"], {
          cwd: workspaceRoot,
          env,
          timeoutMs: TIMEOUT,
        });
        expect(overridden.code).toBe(0);
        const second = JSON.parse(overridden.stdout.trim());
        expect(second.model).toBe("anthropic/claude-sonnet-4.6");
        expect(second.permission_mode).toBe("auto");
        expect(second.agent_step_limit).toBe(4);
      } finally {
        provider.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "special settings files fail closed without blocking CLI startup",
    async () => {
      if (platform() === "win32") return;
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-config-special-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const reirinDir = join(home, ".reirin");
        mkdirSync(reirinDir, { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        chmodSync(reirinDir, 0o700);

        const env = { HOME: home };

        expect(spawnSync("mkfifo", [join(reirinDir, "settings.json")]).status).toBe(0);
        const userStartedAt = Date.now();
        const user = await runReirin(["status", "--json"], {
          cwd: workspace,
          prepareHome: false,
          env,
          timeoutMs: 3_000,
        });
        expect(Date.now() - userStartedAt).toBeLessThan(3_000);
        expect(user.code).toBe(0);
        expect(JSON.parse(user.stdout)).toMatchObject({ kind: "status" });
        expect(user.stderr).toContain("reirin: config user: durable_path_unsafe");

        rmSync(join(reirinDir, "settings.json"));
        expect(spawnSync("mkfifo", [join(workspace, ".reirin.json")]).status).toBe(0);
        const projectStartedAt = Date.now();
        const project = await runReirin(["status", "--json"], {
          cwd: workspace,
          env,
          timeoutMs: 3_000,
        });
        expect(Date.now() - projectStartedAt).toBeLessThan(3_000);
        expect(project.code).toBe(0);
        expect(JSON.parse(project.stdout)).toMatchObject({ kind: "status" });
        expect(project.stderr).toContain("reirin: config project: durable_path_unsafe");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: usage", () => {
  test(
    "reirin usage reads rolling local facts without credentials or profile mutation",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-usage-"));
      try {
        const home = join(root, "home");
        const reirinDir = join(home, ".reirin");
        mkdirSync(reirinDir, { recursive: true, mode: 0o700 });
        chmodSync(reirinDir, 0o700);
        const now = Date.now();
        const records = [
          {
            schema_version: 1,
            kind: "coverage",
            started_at_ms: now - 40 * 24 * 60 * 60 * 1000,
          },
          {
            schema_version: 1,
            kind: "generation",
            fact: {
              id: "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
              created_at_ms: now - 60 * 60 * 1000,
              model: "provider/a",
              input_tokens: 15,
              output_tokens: 3,
              cache_read_tokens: 5,
              cache_write_tokens: 1,
              reasoning_tokens: 2,
              total_cost: 0.25,
            },
          },
          {
            schema_version: 1,
            kind: "generation",
            fact: {
              id: "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
              created_at_ms: now - 2 * 24 * 60 * 60 * 1000,
              model: "provider/b",
              input_tokens: 10,
              output_tokens: 2,
              cache_read_tokens: 0,
              cache_write_tokens: 0,
              reasoning_tokens: null,
              total_cost: 0.1,
            },
          },
        ];
        const usagePath = join(reirinDir, "usage.jsonl");
        writeFileSync(
          usagePath,
          records.map((record) => JSON.stringify(record)).join("\n") + "\n",
          { mode: 0o600 },
        );
        chmodSync(usagePath, 0o600);
        const before = readFileSync(usagePath, "utf8");
        const entriesBefore = readdirSync(reirinDir).sort();
        const options = { env: { HOME: realpathSync(home) }, prepareHome: false };

        const text = await runReirin(["usage"], options);
        expect(text.code).toBe(0);
        expect(text.stderr).toBe("");
        expect(text.stdout).toContain("Usage (30 days)");
        expect(text.stdout).toContain("Total tokens  30");
        expect(text.stdout.indexOf("provider/a")).toBeLessThan(
          text.stdout.indexOf("provider/b"),
        );

        const json = await runReirin(
          ["usage", "--json", "--period", "24h"],
          options,
        );
        expect(json.code).toBe(0);
        expect(json.stderr).toBe("");
        const report = JSON.parse(json.stdout);
        expect(report).toMatchObject({
          kind: "usage",
          schema_version: 1,
          period: "24h",
          completeness: "complete",
          totals: {
            total_tokens: 18,
            input_tokens: 15,
            output_tokens: 3,
            request_count: 1,
          },
        });
        expect(report.models.map((model: { model: string }) => model.model))
          .toEqual(["provider/a"]);
        expect(readFileSync(usagePath, "utf8")).toBe(before);
        expect(readdirSync(reirinDir).sort()).toEqual(entriesBefore);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "reirin usage preserves known totals when the ledger is incomplete",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-usage-incomplete-"));
      try {
        const home = join(root, "home");
        const reirinDir = join(home, ".reirin");
        mkdirSync(reirinDir, { recursive: true, mode: 0o700 });
        const now = Date.now();
        const records = [
          {
            schema_version: 1,
            kind: "coverage",
            started_at_ms: now - 40 * 24 * 60 * 60 * 1000,
          },
          {
            schema_version: 1,
            kind: "generation",
            fact: {
              id: "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
              created_at_ms: now - 2,
              model: "provider/model",
              input_tokens: 4,
              output_tokens: 2,
              cache_read_tokens: 0,
              cache_write_tokens: 0,
              reasoning_tokens: 1,
              total_cost: 0.01,
            },
          },
          {
            schema_version: 1,
            kind: "incident",
            occurred_at_ms: now - 1,
            completeness: "incomplete",
          },
        ];
        writeFileSync(
          join(reirinDir, "usage.jsonl"),
          records.map((record) => JSON.stringify(record)).join("\n") + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(reirinDir, "usage.lock"), "", { mode: 0o600 });
        const env = {
          HOME: realpathSync(home),
        };

        const text = await runReirin(["usage"], { env });
        expect(text.code).toBe(0);
        expect(text.stdout).toContain("Known totals may be incomplete.");
        expect(text.stdout).toContain("Total tokens  6");

        const json = await runReirin(["usage", "--json"], { env });
        expect(json.code).toBe(0);
        expect(JSON.parse(json.stdout)).toMatchObject({
          completeness: "incomplete",
          totals: { total_tokens: 6, spend: 0.01 },
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "reirin usage distinguishes empty, invalid, corrupt, and unsafe local state",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-usage-states-"));
      try {
        const home = realpathSync(root);
        const options = { env: { HOME: home }, prepareHome: false };
        const empty = await runReirin(["usage", "--json"], options);
        expect(empty.code).toBe(0);
        expect(JSON.parse(empty.stdout)).toMatchObject({
          coverage: { status: "not_started" },
          totals: null,
        });
        expect(existsSync(join(home, ".reirin"))).toBe(false);

        const invalid = await runReirin(
          ["usage", "--period", "session", "--json"],
          options,
        );
        expect(invalid.code).toBe(1);
        expect(JSON.parse(invalid.stdout)).toMatchObject({
          kind: "usage",
          code: "InvalidUsageArgs",
        });

        const reirinDir = join(home, ".reirin");
        mkdirSync(reirinDir, { mode: 0o700 });
        chmodSync(reirinDir, 0o700);
        writeFileSync(
          join(reirinDir, "usage.jsonl"),
          `${JSON.stringify({
            schema_version: 1,
            kind: "coverage",
            started_at_ms: Date.now() - 1,
          })}\n`,
          { mode: 0o600 },
        );
        if (platform() !== "win32") {
          chmodSync(reirinDir, 0o755);
          const entries = readdirSync(reirinDir);
          const unsafeDirectory = await runReirin(["usage", "--json"], options);
          expect(unsafeDirectory.code).toBe(1);
          expect(JSON.parse(unsafeDirectory.stdout)).toMatchObject({
            kind: "usage",
            code: "PrivateStatePermissionsUnsupported",
          });
          expect(lstatSync(reirinDir).mode & 0o777).toBe(0o755);
          expect(readdirSync(reirinDir)).toEqual(entries);
          chmodSync(reirinDir, 0o700);
        }
        writeFileSync(join(reirinDir, "usage.jsonl"), "{\"broken\":true}\n", {
          mode: 0o600,
        });
        writeFileSync(join(reirinDir, "usage.lock"), "", { mode: 0o600 });
        const corrupt = await runReirin(["usage", "--json"], options);
        expect(corrupt.code).toBe(1);
        expect(JSON.parse(corrupt.stdout)).toMatchObject({
          kind: "usage",
          code: "InvalidUsageStore",
        });

        if (platform() !== "win32") {
          rmSync(join(reirinDir, "usage.jsonl"));
          const fifo = spawnSync("mkfifo", [join(reirinDir, "usage.jsonl")]);
          expect(fifo.status).toBe(0);
          const special = await runReirin(["usage", "--json"], options);
          expect(special.code).toBe(1);
          expect(JSON.parse(special.stdout)).toMatchObject({
            kind: "usage",
            code: "DurablePathUnsafe",
          });

          rmSync(join(reirinDir, "usage.jsonl"));
          const socketPath = join(reirinDir, "usage.jsonl");
          const server = createServer();
          await new Promise<void>((resolve, reject) => {
            server.once("error", reject);
            server.listen(socketPath, () => {
              server.off("error", reject);
              resolve();
            });
          });
          try {
            const socket = await runReirin(["usage", "--json"], options);
            expect(socket.code).toBe(1);
            expect(JSON.parse(socket.stdout)).toMatchObject({
              kind: "usage",
              code: "DurablePathUnsafe",
            });
          } finally {
            await new Promise<void>((resolve) => server.close(() => resolve()));
          }
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "reirin usage preserves known totals but fails closed when recovery storage is unsafe",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-usage-recovery-"));
      try {
        const home = join(root, "home");
        const reirinDir = join(home, ".reirin");
        mkdirSync(reirinDir, { recursive: true, mode: 0o700 });
        chmodSync(reirinDir, 0o700);
        writeFileSync(
          join(reirinDir, "usage.jsonl"),
          [
            {
              schema_version: 1,
              kind: "coverage",
              started_at_ms: Date.now() - 40 * 24 * 60 * 60 * 1000,
            },
            {
              schema_version: 1,
              kind: "generation",
              fact: {
                id: "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
                created_at_ms: Date.now() - 1,
                model: "provider/model",
                input_tokens: 4,
                output_tokens: 2,
                cache_read_tokens: 0,
                cache_write_tokens: 0,
                reasoning_tokens: 1,
                total_cost: 0.01,
              },
            },
          ].map((record) => JSON.stringify(record)).join("\n") + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(reirinDir, "usage.lock"), "", { mode: 0o600 });
        const outside = join(root, "outside");
        writeFileSync(outside, "not a session directory");
        symlinkSync(outside, join(reirinDir, "sessions"));

        const result = await runReirin(["usage", "--json"], {
          env: {
            HOME: realpathSync(home),
          },
        });
        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout)).toMatchObject({
          kind: "usage",
          coverage: { status: "full" },
          completeness: "incomplete",
          totals: { total_tokens: 6, spend: 0.01 },
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: permissions", () => {
  test(
    "reirin permissions --json returns valid permissions JSON",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const r = await runReirin(["permissions", "--json"], {
          env: { HOME: home },
        });
        expect(r.code).toBe(0);
        const json = JSON.parse(r.stdout.trim());
        expect(json.kind).toBe("permissions");
        expect(json).toHaveProperty("mode");
        expect(json).toHaveProperty("grant_count");
        expect(json.grant_scope).toBe("session");
        expect(json.runtime_grants_available).toBe(false);
        expect(json.rules_scope).toBe("persistent_config");
        expect(Array.isArray(json.rules)).toBe(true);
        expect(Array.isArray(json.grants)).toBe(true);
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );
});

describe("cli: doctor", () => {
  test(
    "reirin doctor --json returns valid doctor JSON",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-doctor-json-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);

        const r = await runReirin(["doctor", "--json"], {
          cwd: realpathSync(workspace),
          env: {
            HOME: realpathSync(home),
          },
          timeoutMs: TIMEOUT,
        });
        expect(r.code).toBe(0);
        const json = JSON.parse(r.stdout.trim());
        expect(json.kind).toBe("doctor");
        expect(Array.isArray(json.checks)).toBe(true);
        expect(json).toHaveProperty("ok_count");
        expect(json).toHaveProperty("warn_count");
        expect(json).toHaveProperty("fail_count");
        expect(json.checks).toContainEqual({
          name: "auth",
          status: "fail",
          detail: MISSING_PROVIDER_MESSAGE,
        });
        for (const check of json.checks) {
          expect(check).toHaveProperty("name");
          expect(check).toHaveProperty("status");
          expect(check).toHaveProperty("detail");
          expect(["ok", "warn", "fail"]).toContain(check.status);
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "reirin doctor --json bounds diagnostics while reporting the cache-free session count",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-doctor-bounded-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const limit = doctorSessionDiagnosticsLimit();
        const sessionCount = limit + 32;
        for (let i = 0; i < sessionCount; i += 1) {
          writeConversationSession(
            home,
            workspaceRoot,
            `doctor-bounded-${String(i).padStart(3, "0")}`,
            { updatedAtMs: i + 1 },
          );
        }

        expect(existsSync(join(home, ".reirin", "sessions", "summary.json"))).toBe(false);

        const r = await runReirin(["doctor", "--json"], {
          cwd: workspaceRoot,
          env: {
            HOME: home,
          },
          timeoutMs: TIMEOUT,
        });

        expect(r.code).toBe(0);
        expect(r.stderr).toBe("");
        expect(r.stdout.length).toBeLessThan(64 * 1024);
        const json = JSON.parse(r.stdout.trim());
        expect(json.kind).toBe("doctor");
        expect(json.checks.length).toBeLessThan(sessionCount);
        expect(json.checks).toEqual(
          expect.arrayContaining([
            expect.objectContaining({
              name: "session",
              status: "warn",
              detail: expect.stringContaining(
                `truncated after ${limit} session director`,
              ),
            }),
            expect.objectContaining({
              name: "sessions",
              status: "ok",
              detail: expect.stringContaining(
                `${sessionCount} saved session(s)`,
              ),
            }),
          ]),
        );
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: read-only no-create matrix", () => {
  const probes = [
    { args: ["status", "--json"], code: 0, kind: "status" },
    { args: ["sessions", "--json"], code: 0, kind: "sessions", count: 0 },
    { args: ["session", "last", "--json"], code: 1, error: "no saved sessions" },
    { args: ["session", "--id", "missing.valid-id", "--json"], code: 1, error: "record not found" },
    { args: ["doctor", "--json"], code: 0, kind: "doctor" },
  ] as const;

  for (const guarded of [false, true]) {
    for (const probe of probes) {
      test(
        `${probe.args.join(" ")} leaves ${guarded ? "a mutation-guarded profile" : "an empty home"} unchanged`,
        async () => {
          const root = mkdtempSync(join(tmpdir(), "reirin-e2e-no-create-"));
          try {
            const home = join(root, "home");
            const workspace = join(root, "workspace");
            mkdirSync(home);
            mkdirSync(workspace);
            // Loading the guard requires a profile, so test the pristine HOME separately.
            if (guarded) writeTestConfig(home, { fail_on_durable_mutation: true });
            const before = snapshotTree(home);

            const result = await runReirin([...probe.args], {
              prepareHome: false,
              cwd: realpathSync(workspace),
              env: { HOME: realpathSync(home) },
              timeoutMs: TIMEOUT,
            });

            expect(result.code).toBe(probe.code);
            if ("kind" in probe) {
              const output = JSON.parse(result.stdout);
              expect(output.kind).toBe(probe.kind);
              if ("count" in probe) expect(output.count).toBe(probe.count);
            } else {
              const output = JSON.parse(result.stdout);
              expect(output.error).toContain(probe.error);
              expect(result.stderr).toBe("");
            }
            expect(snapshotTree(home)).toEqual(before);
            if (!guarded) expect(existsSync(join(home, ".reirin"))).toBe(false);
          } finally {
            rmSync(root, { recursive: true, force: true });
          }
        },
        TIMEOUT,
      );
    }
  }
});

describe("cli: missing durable home", () => {
  test(
    "read-only commands tolerate a nonexistent HOME and saved ask bootstraps it",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-missing-home-path-"));
      const home = join(root, "missing-home");
      const workspace = join(root, "workspace");
      const provider = startFakeProvider([
        fakeProviderFinalText("missing home persisted"),
      ]);
      try {
        mkdirSync(workspace);
        const cwd = realpathSync(workspace);
        const baseEnv = { HOME: home };

        const status = await runReirin(["status", "--json"], {
          cwd,
          prepareHome: false,
          env: baseEnv,
          timeoutMs: TIMEOUT,
        });
        expect(status.code).toBe(0);
        expect(status.stderr).toBe("");
        expect(JSON.parse(status.stdout).kind).toBe("status");
        expect(existsSync(home)).toBe(false);

        const listed = await runReirin(["sessions", "--json"], {
          cwd,
          prepareHome: false,
          env: baseEnv,
          timeoutMs: TIMEOUT,
        });
        expect(listed.code).toBe(0);
        expect(JSON.parse(listed.stdout)).toEqual({
          kind: "sessions",
          count: 0,
          sessions: [],
        });
        expect(existsSync(home)).toBe(false);

        // Configuring the provider is the first write under the missing HOME.
        const asked = await runReirin(
          ["ask", "--json", "--auto", "Persist under the new home."],
          {
            cwd,
            env: { ...baseEnv, ...provider.env(home) },
            timeoutMs: TIMEOUT,
          },
        );
        expect(asked.code).toBe(0);
        expect(JSON.parse(asked.stdout).output.trim()).toBe(
          "missing home persisted",
        );
        expect(existsSync(join(home, ".reirin", "sessions"))).toBe(true);
        expect(provider.requests).toHaveLength(1);
      } finally {
        provider.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "session commands fail precisely while doctor remains available without HOME",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-no-home-"));
      try {
        const workspace = join(root, "workspace");
        mkdirSync(workspace);
        const cwd = realpathSync(workspace);
        const env = {
          HOME: undefined,
        };

        for (const args of [
          ["sessions", "--json"],
          ["session", "last", "--json"],
          ["session", "--id", "missing.valid-id", "--json"],
        ]) {
          const result = await runReirin(args, { cwd, env, timeoutMs: TIMEOUT });
          expect(result.code).toBe(1);
          expect(result.stderr).toBe("");
          expect(JSON.parse(result.stdout)).toEqual(
            expect.objectContaining({
              code: "HomeNotSet",
            }),
          );
        }

        const doctor = await runReirin(["doctor", "--json"], {
          cwd,
          env,
          timeoutMs: TIMEOUT,
        });
        expect(doctor.code).toBe(0);
        expect(JSON.parse(doctor.stdout).checks).toEqual(
          expect.arrayContaining([
            expect.objectContaining({
              name: "state",
              detail: expect.stringContaining("HomeNotSet"),
            }),
          ]),
        );
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: sessions", () => {
  test(
    "reirin sessions --json returns valid sessions JSON",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "reirin-e2e-sessions-empty-"));
      try {
        const r = await runReirin(["sessions", "--json"], { env: { HOME: home } });
        expect(r.code).toBe(0);
        const json = JSON.parse(r.stdout.trim());
        expect(json.kind).toBe("sessions");
        expect(json).toHaveProperty("count");
        expect(Array.isArray(json.sessions)).toBe(true);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "reirin sessions text shows named, unnamed, and renamed sessions",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-session-names-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const sessionsDir = join(home, ".reirin", "sessions");
        mkdirSync(sessionsDir, { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        chmodSync(join(home, ".reirin"), 0o700);
        chmodSync(sessionsDir, 0o700);
        const workspaceRoot = realpathSync(workspace);
        writeConversationSession(home, workspaceRoot, "named-session", {
          title: "Investigate cache misses",
          updatedAtMs: 3,
          turns: ["first named turn", "second named turn"],
        });
        writeConversationSession(home, workspaceRoot, "unnamed-session", {
          updatedAtMs: 2,
        });
        writeConversationSession(home, workspaceRoot, "script-only-session", {
          title: "Review landing page",
          updatedAtMs: 1_700_000_000_123,
          conversationLanguage: "und-Latn",
          turns: ["review the landing page"],
        });

        const first = await runReirin(["sessions"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(first.code).toBe(0);
        expect(first.stderr).toBe("");
        expect(first.stdout).toContain(
          "\n  Investigate cache misses\n    named-session  2 turns  English  updated 1970-01-01 00:00:00.003 UTC",
        );
        expect(first.stdout).toContain(
          "\n  Untitled session\n    unnamed-session  0 turns  English  updated 1970-01-01 00:00:00.002 UTC",
        );
        expect(first.stdout).toContain(
          "\n  Review landing page\n    script-only-session  1 turn  Latin script  updated 2023-11-14 22:13:20.123 UTC",
        );
        expect(first.stdout).not.toContain("updated_at_ms");
        expect(first.stdout).not.toContain("language=");

        const structured = await runReirin(["sessions", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(structured.code).toBe(0);
        expect(structured.stderr).toBe("");
        expect(JSON.parse(structured.stdout).sessions[0]).toMatchObject({
          id: "script-only-session",
          updated_at_ms: 1_700_000_000_123,
          conversation_language: "und-Latn",
        });

        const namedPath = join(sessionsDir, "named-session", "session.json");
        const renamedMetadata = JSON.parse(readFileSync(namedPath, "utf8"));
        renamedMetadata.title = "Investigate cache hits";
        writeFileSync(namedPath, JSON.stringify(renamedMetadata) + "\n", {
          mode: 0o600,
        });
        const renamed = await runReirin(["sessions"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(renamed.code).toBe(0);
        expect(renamed.stderr).toBe("");
        expect(renamed.stdout).toContain(
          "\n  Investigate cache hits\n    named-session  2 turns  English",
        );
        expect(renamed.stdout).not.toContain("Investigate cache misses");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "session listing pages direct metadata without an index",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-session-pages-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const sessionsDir = join(home, ".reirin", "sessions");
        mkdirSync(sessionsDir, { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        chmodSync(join(home, ".reirin"), 0o700);
        chmodSync(sessionsDir, 0o700);
        const workspaceRoot = realpathSync(workspace);
        for (let index = 0; index < 201; index += 1) {
          const id = `direct-session-${index.toString().padStart(5, "0")}`;
          writeConversationSession(home, workspaceRoot, id, {
            title: id,
            createdAtMs: 20_000 - index,
            updatedAtMs: 20_000 - index,
          });
        }
        expect(existsSync(join(sessionsDir, "index.json"))).toBe(false);

        const first = await runReirin(["sessions", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(first.code).toBe(0);
        expect(Buffer.byteLength(first.stdout)).toBeLessThan(100_000);
        const firstJson = JSON.parse(first.stdout) as {
          count: number;
          has_more: boolean;
          next_cursor: string;
          sessions: Array<{ id: string; history_len: number }>;
        };
        expect(firstJson.count).toBe(100);
        expect(firstJson.has_more).toBe(true);
        expect(firstJson.sessions).toHaveLength(100);
        expect(firstJson.sessions[0]).toMatchObject({
          id: "direct-session-00000",
          history_len: 0,
        });
        expect(firstJson.sessions[99].id).toBe("direct-session-00099");

        const second = await runReirin(
          ["sessions", "--json", "--cursor", firstJson.next_cursor],
          {
            cwd: workspaceRoot,
            env: { HOME: home },
            timeoutMs: TIMEOUT,
          },
        );
        expect(second.code).toBe(0);
        const secondJson = JSON.parse(second.stdout) as {
          count: number;
          has_more: boolean;
          sessions: Array<{ id: string }>;
        };
        expect(secondJson.count).toBe(100);
        expect(secondJson.has_more).toBe(true);
        expect(secondJson.sessions[0].id).toBe("direct-session-00100");
        expect(secondJson.sessions[99].id).toBe("direct-session-00199");

        const one = await runReirin(["sessions", "--json", "--limit", "1"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(one.code).toBe(0);
        expect(JSON.parse(one.stdout)).toMatchObject({
          count: 1,
          has_more: true,
          sessions: [{ id: "direct-session-00000" }],
        });

        const invalid = await runReirin(["sessions", "--limit", "0"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(invalid.code).not.toBe(0);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  // The fixture denies the event log with mode 000, which root bypasses.
  test.skipIf(runningAsRoot)(
    "session lists use projections without opening unreadable event logs",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-session-projections-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const fixture = spawnSync(
          "python3",
          [
            join(REPO_ROOT, "benchmarks", "session_list_fixture.py"),
            "--home",
            home,
            "--workspace",
            workspaceRoot,
            "--sessions",
            "2",
            "--log-size",
            "4096",
            "--deny-event-read",
          ],
          { encoding: "utf8" },
        );
        expect(fixture.status).toBe(0);
        prepareTestHome(home);

        const before = snapshotTree(join(home, ".reirin"));
        const listed = await runReirin(["sessions", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(listed.code).toBe(0);
        expect(JSON.parse(listed.stdout)).toEqual({
          kind: "sessions",
          count: 2,
          sessions: [
            {
              id: "benchmark-session-01",
              title: "Benchmark session 01",
              preview: "Benchmark session 01 preview",
              workspace_root: workspaceRoot,
              origin_workspace_root: workspaceRoot,
              source: "native",
              created_at_ms: 1001,
              updated_at_ms: 2001,
              history_len: 1,
              conversation_language: "en",
            },
            {
              id: "benchmark-session-00",
              title: "Benchmark session 00",
              preview: "Benchmark session 00 preview",
              workspace_root: workspaceRoot,
              origin_workspace_root: workspaceRoot,
              source: "native",
              created_at_ms: 1000,
              updated_at_ms: 2000,
              history_len: 0,
              conversation_language: "en",
            },
          ],
        });
        expect(snapshotTree(join(home, ".reirin"))).toEqual(before);

        const latest = await runReirin(["session", "last", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(latest.code).toBe(0);
        expect(JSON.parse(latest.stdout)).toEqual({
          kind: "session_summary",
          id: "benchmark-session-01",
          title: "Benchmark session 01",
          preview: "Benchmark session 01 preview",
          workspace_root: workspaceRoot,
          origin_workspace_root: workspaceRoot,
          created_at_ms: 1001,
          updated_at_ms: 2001,
          history_len: 1,
          conversation_language: "en",
        });
        expect(snapshotTree(join(home, ".reirin"))).toEqual(before);

        const detail = await runReirin(
          ["session", "--id", "benchmark-session-00", "--json"],
          {
            cwd: workspaceRoot,
            env: { HOME: home },
            timeoutMs: TIMEOUT,
          },
        );
        expect(detail.code).not.toBe(0);
        expect(detail.stderr).toContain("AccessDenied");
        expect(snapshotTree(join(home, ".reirin"))).toEqual(before);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "workspace-scoped session discovery filters list and last by cwd",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-workspace-sessions-"));
      try {
        const home = join(root, "home");
        const workspaceA = join(root, "workspace-a");
        const workspaceB = join(root, "workspace-b");
        mkdirSync(home);
        mkdirSync(workspaceA);
        mkdirSync(workspaceB);
        const workspaceARoot = realpathSync(workspaceA);
        const workspaceBRoot = realpathSync(workspaceB);

        writeConversationSession(home, workspaceARoot, "workspace-a-older", {
          updatedAtMs: 20,
        });
        writeConversationSession(home, workspaceARoot, "workspace-a-latest", {
          updatedAtMs: 40,
        });
        writeConversationSession(home, workspaceBRoot, "workspace-b-newest", {
          updatedAtMs: 80,
        });

        const listA = await runReirin(["sessions", "--json"], {
          cwd: workspaceARoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(listA.code).toBe(0);
        const jsonA = JSON.parse(listA.stdout);
        expect(jsonA.kind).toBe("sessions");
        expect(jsonA.count).toBe(2);
        expect(jsonA.sessions.map((session: { id: string }) => session.id))
          .toEqual(["workspace-a-latest", "workspace-a-older"]);

        const lastA = await runReirin(["session", "last", "--json"], {
          cwd: workspaceARoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(lastA.code).toBe(0);
        expect(JSON.parse(lastA.stdout).id).toBe("workspace-a-latest");

        const listB = await runReirin(["sessions", "--json"], {
          cwd: workspaceBRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(listB.code).toBe(0);
        const jsonB = JSON.parse(listB.stdout);
        expect(jsonB.count).toBe(1);
        expect(jsonB.sessions.map((session: { id: string }) => session.id))
          .toEqual(["workspace-b-newest"]);

        const exactForeign = await runReirin(
          ["session", "--id", "workspace-b-newest", "--json"],
          {
            cwd: workspaceARoot,
            env: { HOME: home },
            timeoutMs: TIMEOUT,
          },
        );
        expect(exactForeign.code).toBe(0);
        expect(JSON.parse(exactForeign.stdout).id).toBe("workspace-b-newest");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "session discovery reports corrupt records and distinguishes an unreadable latest session",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-corrupt-sessions-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        writeConversationSession(home, workspaceRoot, "readable-session", {
          updatedAtMs: 30,
        });
        for (const [id, contents] of [
          ["invalid-json", "{"],
          ["truncated", '{"schema_version":4,"id":"truncated"}'],
        ] as const) {
          const directory = join(home, ".reirin", "sessions", id);
          mkdirSync(directory, { recursive: true, mode: 0o700 });
          writeFileSync(join(directory, "session.json"), contents, {
            mode: 0o600,
          });
        }

        const listed = await runReirin(["sessions", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(listed.code).toBe(0);
        expect(JSON.parse(listed.stdout)).toMatchObject({
          kind: "sessions",
          count: 1,
          skipped_invalid: 2,
          sessions: [{ id: "readable-session" }],
        });

        rmSync(join(home, ".reirin", "sessions", "readable-session"), {
          recursive: true,
          force: true,
        });
        const latest = await runReirin(["session", "last", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(latest.code).toBe(1);
        expect(latest.stderr).toBe("");
        expect(JSON.parse(latest.stdout)).toMatchObject({
          error: expect.stringContaining("saved sessions are unreadable"),
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "profile-wide session discovery recovers sessions after a workspace rename",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-renamed-workspace-"));
      try {
        const home = join(root, "home");
        const original = join(root, "workspace-before");
        const renamed = join(root, "workspace-after");
        mkdirSync(home);
        mkdirSync(original);
        const originalRoot = realpathSync(original);
        writeConversationSession(home, originalRoot, "renamed-workspace-session", {
          updatedAtMs: 40,
        });
        renameSync(original, renamed);
        const renamedRoot = realpathSync(renamed);

        const scoped = await runReirin(["sessions", "--json"], {
          cwd: renamedRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(JSON.parse(scoped.stdout)).toMatchObject({ count: 0, sessions: [] });

        const recovered = await runReirin(["sessions", "--all", "--json"], {
          cwd: renamedRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(recovered.code).toBe(0);
        expect(JSON.parse(recovered.stdout)).toMatchObject({
          count: 1,
          sessions: [
            {
              id: "renamed-workspace-session",
              workspace_root: originalRoot,
            },
          ],
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "reirin sessions --json ignores malformed and oversized list caches",
    async () => {
      for (const cached of ["{", "x".repeat(4 * 1024 * 1024 + 1)]) {
        const root = mkdtempSync(join(tmpdir(), "reirin-e2e-sessions-cache-"));
        try {
          const home = join(root, "home");
          const workspace = join(root, "workspace");
          mkdirSync(join(home, ".reirin", "sessions"), { recursive: true });
          mkdirSync(workspace, { recursive: true });
          writeFileSync(join(home, ".reirin", "sessions", "list.json"), cached);

          const r = await runReirin(["sessions", "--json"], {
            cwd: realpathSync(workspace),
            env: { HOME: home },
            timeoutMs: TIMEOUT,
          });
          expect(r.code).toBe(0);
          expect(JSON.parse(r.stdout.trim())).toEqual({
            kind: "sessions",
            count: 0,
            sessions: [],
          });
        } finally {
          rmSync(root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "exact session flags address special-token and 255-byte IDs literally",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-session-exact-ids-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const ids = ["last", "--json", "x".repeat(255)];
        for (const id of ids) writeConversationSession(home, workspaceRoot, id);

        for (const id of ids) {
          const result = await runReirin(
            ["session", "--id", id, "--json"],
            {
              cwd: workspaceRoot,
              env: { HOME: home },
              timeoutMs: TIMEOUT,
            },
          );
          expect(result.code).toBe(0);
          expect(JSON.parse(result.stdout).id).toBe(id);
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "expected json failures emit machine-readable stdout",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-json-errors-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const cases: Array<{
          args: string[];
          kind: string;
          expectedError?: string;
        }> = [
          { args: ["session", "last", "--json"], kind: "session" },
          {
            args: ["ask", "--json"],
            kind: "ask",
            expectedError: "MissingPrompt",
          },
          {
            args: ["ask", "--json", "--no-save", "--resume", "last", "hello"],
            kind: "ask",
            expectedError: "InvalidAskArgs",
          },
        ];

        for (const item of cases) {
          const result = await runReirin(item.args, {
            cwd: workspaceRoot,
            env: { HOME: home },
            timeoutMs: TIMEOUT,
          });
          expect(result.code).toBe(1);
          expect(result.stdout.trim().length).toBeGreaterThan(0);
          const parsed = JSON.parse(result.stdout.trim());
          expect(parsed.kind ?? item.kind).toBe(item.kind);
          expect(typeof parsed.error).toBe("string");
          if (item.expectedError) expect(parsed.error).toBe(item.expectedError);
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: removed task and background commands", () => {
  test(
    "reirin task, reirin tasks, and reirin background are unknown commands",
    async () => {
      for (const command of ["task", "tasks", "background"]) {
        const result = await runReirin([command]);
        expect(result.code).toBe(1);
        expect(`${result.stdout}\n${result.stderr}`).toContain("unknown command");
      }
    },
    TIMEOUT,
  );
});

describe("cli: models", () => {
  test(
    "reirin models falls back to settings metadata when the endpoint listing fails",
    async () => {
      const home = createIsolatedTestHome();
      const provider = startFakeProvider([], {
        models: [{ id: FAKE_PROVIDER_MODEL }, { id: "zeta/second" }],
      });
      try {
        const env = provider.env(home);
        const text = await runReirin(["models"], { env });
        expect(text.code).toBe(0);
        expect(text.stderr).toBe("");
        const details = "200K context  8.19K max output  efforts none minimal low medium high xhigh max";
        expect(text.stdout).toBe(
          `[models] 2 available\n - ${FAKE_PROVIDER_MODEL}  ${FAKE_PROVIDER_ID}  ${details}\n - zeta/second  ${FAKE_PROVIDER_ID}  ${details}\n[models] Models from the provider endpoint and profile settings; explicit model IDs do not require catalog discovery.\n`,
        );

        const json = await runReirin(["models", "--json"], { env });
        expect(json.code).toBe(0);
        expect(json.stderr).toBe("");
        expect(JSON.parse(json.stdout)).toEqual({
          kind: "models",
          count: 2,
          shown_count: 2,
          more_count: 0,
          private_models_hidden: false,
          ids: [FAKE_PROVIDER_MODEL, "zeta/second"],
          models: [FAKE_PROVIDER_MODEL, "zeta/second"].map((id) => ({
            id,
            source: FAKE_PROVIDER_ID,
            context_window: 200_000,
            max_output_tokens: 8_192,
            reasoning_efforts: ["none", "minimal", "low", "medium", "high", "xhigh", "max"],
            // Chat Completions cannot send the Fast control, so support is known false.
            fast_supported: false,
          })),
        });
        expect(provider.requestCount()).toBe(0);
        // Each run lists the endpoint once; the fake provider answers 404.
        expect(provider.unexpectedRequests).toEqual([
          { method: "GET", path: "/v1/models" },
          { method: "GET", path: "/v1/models" },
        ]);
      } finally {
        provider.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "reirin models fails with the missing provider message when none is configured",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const result = await runReirin(["models", "--json"], {
          env: { HOME: home },
        });
        expect(result.code).toBe(1);
        expect(result.stdout).toBe("");
        expect(result.stderr).toBe(`reirin models: ${MISSING_PROVIDER_MESSAGE}\n`);
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );
});

describe("cli: replay failures", () => {
  test(
    "reirin replay --json preserves structured failures for missing and malformed tapes",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-replay-json-errors-"));
      try {
        const missing = await runReirin(["replay", join(root, "missing.reirintape"), "--json"]);
        expect(missing.code).toBe(1);
        expect(missing.stderr).toBe("");
        expect(JSON.parse(missing.stdout.trim())).toMatchObject({
          kind: "replay",
          code: "FileNotFound",
        });

        const malformedPath = join(root, "malformed.reirintape");
        writeFileSync(malformedPath, "not a tape");
        const malformed = await runReirin(["replay", malformedPath, "--json"]);
        expect(malformed.code).toBe(1);
        expect(malformed.stderr).toBe("");
        expect(JSON.parse(malformed.stdout.trim())).toMatchObject({
          kind: "replay",
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: ask input validation", () => {
  test(
    "reirin ask rejects invalid UTF-8 stdin before provider or session effects",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-ask-invalid-utf8-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home);
      mkdirSync(workspace);
      const provider = startFakeProvider([]);
      const env = provider.env(realpathSync(home));
      prepareTestHome(home);
      const before = snapshotTree(home);

      try {
        const result = await runReirin(["ask", "--json", "--no-save"], {
          cwd: realpathSync(workspace),
          env,
          stdin: Uint8Array.from([0xff, 0xfe, 0x80, 0x68, 0x69]),
          timeoutMs: TIMEOUT,
        });

        expect(result.code).toBe(1);
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout.trim())).toMatchObject({
          exit_code: 1,
          error: "InvalidPromptText",
        });
        expect(provider.requestCount()).toBe(0);
        expect(snapshotTree(home)).toEqual(before);
      } finally {
        provider.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: session", () => {
  test(
    "reirin session exact id hides managed child detail",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-private-child-detail-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".reirin", "sessions"), {
          recursive: true,
          mode: 0o700,
        });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const parentId = "visible-parent";
        const childId = "private-child";

        writeConversationSession(home, workspaceRoot, parentId);
        writeConversationSession(home, workspaceRoot, childId);
        const childControl = join(
          home,
          ".reirin",
          "sessions",
          childId,
          "subagent",
        );
        mkdirSync(childControl, { recursive: true, mode: 0o700 });
        writeFileSync(
          join(childControl, "owner.json"),
          JSON.stringify({ schema_version: 1, parent_id: parentId }),
          { mode: 0o600 },
        );

        const parent = await runReirin(
          ["session", "--id", parentId, "--json"],
          {
            cwd: workspaceRoot,
            env: { HOME: home },
          },
        );
        expect(parent).toMatchObject({ code: 0, stderr: "" });
        expect(JSON.parse(parent.stdout)).toMatchObject({
          kind: "session_detail",
          id: parentId,
        });

        const child = await runReirin(
          ["session", "--id", childId, "--json"],
          {
            cwd: workspaceRoot,
            env: { HOME: home },
          },
        );
        expect(child.code).toBe(1);
        expect(child.stderr).toBe("");
        expect(JSON.parse(child.stdout)).toEqual({
          kind: "session",
          error: "record not found",
          code: "SessionNotFound",
        });
        expect(child.stdout).not.toContain(childId);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: interactive startup", () => {
  test(
    "interactive startup without TTY exits one",
    async () => {
      const cases = [
        [],
        ["resume", "last"],
        ["--resume", "last"],
        ["session", "resume", "last"],
        ["session", "resume", "--id", "session.v3"],
      ];

      for (const args of cases) {
        const home = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-no-tty-")));
        try {
          const r = await runReirin(args, { env: { HOME: home }, prepareHome: false });
          expect(r.code).toBe(1);
          expect(r.stdout).toBe("");
          expect(r.stderr).toBe("reirin requires an interactive terminal (TTY).\n");
          expect(readdirSync(home)).toEqual([]);
        } finally {
          rmSync(home, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );
});

describe("cli: pr and issue", () => {
  test(
    "reirin pr and reirin issue without a configured provider exit non-zero with the provider message",
    async () => {
      for (const command of ["pr", "issue"]) {
        const home = mkdtempSync(join(tmpdir(), "reirin-e2e-noauth-"));
        try {
          // pr and issue check the repository before the provider; CI checks
          // out an archive, so give them a real repository to run in.
          expect(spawnSync("git", ["init", "-q", home]).status).toBe(0);
          const r = await runReirin([command], {
            cwd: home,
            env: { HOME: home },
          });
          expect(r.code).not.toBe(0);
          expect(r.stderr).toContain(MISSING_PROVIDER_MESSAGE);
        } finally {
          rmSync(home, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );
});

describe("cli: ask success", () => {
  test(
    "reirin ask binds an explicitly invoked skill into the prompt",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-ask-explicit-skill-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const skillDirectory = join(home, ".reirin", "skills", "cli-explicit");
      const skillBody = "CLI_EXPLICIT_SKILL_BODY";
      const gateway = startFakeProvider([
        fakeProviderFinalText("explicit skill ask complete"),
      ]);
      try {
        mkdirSync(skillDirectory, { recursive: true });
        mkdirSync(workspace);
        writeFileSync(
          join(skillDirectory, "SKILL.md"),
          `---\nname: cli-explicit\ndescription: explicit CLI fixture\n---\n\n${skillBody}\n`,
        );

        const result = await runReirin(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "$cli-explicit apply the selected skill.",
          ],
          {
            cwd: realpathSync(workspace),
            env: {
              ...gateway.env(realpathSync(home)),
            },
            timeoutMs: TIMEOUT,
          },
        );

        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout).output.trim()).toBe(
          "explicit skill ask complete",
        );
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain(
          "Explicitly invoked skill content for this query:",
        );
        expect(gateway.requests[0]!.body).toContain(
          '<skill_content name=\\"cli-explicit\\"',
        );
        expect(gateway.requests[0]!.body).toContain('resource=\\"SKILL.md\\"');
        expect(gateway.requests[0]!.body).toContain('complete=\\"true\\"');
        expect(gateway.requests[0]!.body).toContain(skillBody);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "reirin ask enforces skill bans for one request including tool loads",
    async () => {
      // The skill tool resolves advertised locations canonically; macOS tmpdir() is a symlink.
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-ask-skill-ban-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const skillDirectory = join(home, ".reirin", "skills", "cli-banned");
      const skillBody = "CLI_BANNED_SKILL_PRIVATE_BODY";
      const gateway = startFakeProvider([
        fakeProviderToolCall("banned_location", "skill", { location: skillDirectory }),
        fakeProviderToolCall("banned_repeat", "skill", { location: skillDirectory }),
        fakeProviderFinalText("banned skill stayed unloaded"),
        fakeProviderToolCall("next_turn_allowed", "skill", { location: skillDirectory }),
        fakeProviderFinalText("next turn skill loaded"),
      ]);
      try {
        mkdirSync(skillDirectory, { recursive: true });
        mkdirSync(workspace);
        writeFileSync(
          join(skillDirectory, "SKILL.md"),
          `---\nname: cli-banned\ndescription: explicit ban fixture\n---\n\n${skillBody}\n`,
        );
        const options = {
          cwd: realpathSync(workspace),
          env: gateway.env(realpathSync(home)),
          timeoutMs: TIMEOUT,
        };
        const result = await runReirin(
          ["ask", "--json", "--auto", "$cli-banned !$cli-banned Answer without loading the forbidden skill."],
          options,
        );
        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        const output = JSON.parse(result.stdout);
        expect(output.output.trim()).toBe("banned skill stayed unloaded");
        expect(output.tool_calls).toEqual([
          { name: "skill", status: "error" },
          { name: "skill", status: "error" },
        ]);
        expect(gateway.requests).toHaveLength(3);
        for (const request of gateway.requests) {
          expect(request.body).not.toContain(skillBody);
          expect(request.body).not.toContain("Explicitly invoked skill content for this query:");
        }
        const bannedMessages = parseChatRequest(gateway.requests[2]!.body).messages;
        for (const id of ["banned_location", "banned_repeat"]) {
          const message = bannedMessages.find((message) => message.tool_call_id === id);
          expect(chatContentText(message?.content)).toContain(
            "user disallowed skill cli-banned for this request",
          );
        }

        const next = await runReirin(
          ["ask", "--json", "--auto", "--resume", output.session_id, "Read the available skill now."],
          options,
        );
        expect(next.code).toBe(0);
        expect(next.stderr).toBe("Loading skill cli-banned\n");
        expect(JSON.parse(next.stdout).output.trim()).toBe("next turn skill loaded");
        expect(JSON.parse(next.stdout).session_id).toBe(output.session_id);
        expect(JSON.parse(next.stdout).tool_calls).toEqual([{ name: "skill", status: "success" }]);
        expect(gateway.requests).toHaveLength(5);
        expect(gateway.requests[4]!.body).toContain(skillBody);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "reirin ask stdin prompts above the old 1 MiB limit reach the provider byte-for-byte",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-ask-large-stdin-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const sizes = [1024 * 1024 - 1, 1024 * 1024, 1024 * 1024 + 1, 3 * 1024 * 1024];
      const gateway = startFakeProvider(
        sizes.map((_, index) => fakeProviderFinalText(`large stdin ${index}`)),
        { models: [{
          id: FAKE_PROVIDER_MODEL,
          supports_tool_use: true,
          // Keep the stdin transport cases below the separate compaction threshold.
          context_window: 2_000_000,
          max_output_tokens: 16_384,
        }] },
      );
      try {
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);

        for (const [index, size] of sizes.entries()) {
          const prompt = `B${"x".repeat(size - 2)}E`;
          const result = await runReirin(
            ["ask", "--json", "--auto", "--no-save"],
            {
              cwd: realpathSync(workspace),
              env: {
                ...gateway.env(home),
              },
              stdin: prompt,
              timeoutMs: 60_000,
            },
          );

          expect(result.code, JSON.stringify({ size, stdout: result.stdout, stderr: result.stderr })).toBe(0);
          expect(JSON.parse(result.stdout).output.trim()).toBe(`large stdin ${index}`);
          const request = parseChatRequest(gateway.requests[index]!.body);
          const user = lastNonReminderMessage(request.messages);
          expect(stripTurnContext(chatContentText(user?.content))).toBe(prompt);
        }

        expect(gateway.requests).toHaveLength(sizes.length);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    120_000,
  );

  test(
    "reirin ask stdin resource overflow has distinct text and JSON errors",
    async () => {
      const oversized = Buffer.alloc(8 * 1024 * 1024 + 1, 0x78);

      const textResult = await runReirin(["ask", "--auto", "--no-save"], {
        stdin: oversized,
        timeoutMs: 60_000,
      });
      expect(textResult.code).toBe(1);
      expect(textResult.stdout).toBe("");
      expect(textResult.stderr).toBe(
        "reirin ask: prompt exceeds the local input safety limit\n",
      );

      const jsonResult = await runReirin(["ask", "--json", "--auto", "--no-save"], {
        stdin: oversized,
        timeoutMs: 60_000,
      });
      expect(jsonResult.code).toBe(1);
      expect(jsonResult.stderr).toBe("");
      expect(jsonResult.stdout).toBe(
        '{"output":"","final_output":"","exit_code":1,"model":"","resolved_provider":null,"session_id":"","steps":0,"evidence_card":null,"tool_calls":[],"usage":{"input_tokens":null,"output_tokens":null,"cache_read_tokens":null,"cache_write_tokens":null},"error":"PromptResourceLimitExceeded"}\n',
      );
    },
    120_000,
  );

  test.each([
    {
      name: "reports exact provider totals including cache reads and writes",
      reportedUsage: {
        inputTokens: { total: 17, cacheRead: 7, cacheWrite: 4 },
        outputTokens: { total: 23 },
      },
      expectedUsage: {
        input_tokens: 17,
        output_tokens: 23,
        cache_read_tokens: 7,
        cache_write_tokens: 4,
      },
      toolLoop: false,
      json: true,
    },
    {
      name: "reports null when provider totals are missing",
      reportedUsage: undefined,
      expectedUsage: {
        input_tokens: null,
        output_tokens: null,
        cache_read_tokens: null,
        cache_write_tokens: null,
      },
      toolLoop: false,
      json: true,
    },
    {
      name: "sums main-agent completions across a read_file tool loop",
      reportedUsage: {
        inputTokens: { total: 17, cacheRead: 7, cacheWrite: 4 },
        outputTokens: { total: 23 },
      },
      expectedUsage: {
        input_tokens: 20,
        output_tokens: 28,
        cache_read_tokens: 8,
        cache_write_tokens: 6,
      },
      toolLoop: true,
      json: true,
    },
    {
      name: "leaves plain output unchanged",
      reportedUsage: { inputTokens: { total: 17 }, outputTokens: { total: 23 } },
      expectedUsage: undefined,
      toolLoop: false,
      json: false,
    },
  ])(
    "reirin ask usage $name",
    async ({ reportedUsage, expectedUsage, toolLoop, json }) => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-ask-usage-"));
      const answer = "Usage fixture complete.\n";
      const gateway = startFakeProvider([
        fakeProviderSse([
          toolLoop
            ? {
                type: "tool-call",
                toolCallId: "read_usage_fixture",
                toolName: "read_file",
                input: JSON.stringify({ path: "fixture.txt" }),
              }
            : { type: "text-delta", id: "answer_1", delta: answer },
          {
            type: "finish",
            finishReason: toolLoop
              ? { unified: "tool-calls", raw: "tool-calls" }
              : { unified: "stop", raw: "stop" },
            usage: reportedUsage,
          },
        ]),
        ...(toolLoop ? [fakeProviderSse([
          { type: "text-delta", id: "answer_2", delta: answer },
          {
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
            usage: {
              inputTokens: { total: 3, cacheRead: 1, cacheWrite: 2 },
              outputTokens: { total: 5 },
            },
          },
        ])] : []),
      ]);
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        writeFileSync(join(workspace, "fixture.txt"), "usage fixture contents\n");

        const result = await runReirin(
          [
            "ask",
            ...(json ? ["--json"] : []),
            "--auto",
            "--no-save",
            toolLoop ? "Read fixture.txt and reply." : "Reply with the fixture answer.",
          ],
          {
            cwd: realpathSync(workspace),
            env: {
              ...gateway.env(realpathSync(home)),
            },
            timeoutMs: 60_000,
          },
        );

        expect(result.code).toBe(0);
        if (json) {
          const output = JSON.parse(result.stdout);
          expect(output.output).toBe(answer);
          expect(output.final_output).toBe(answer.trimEnd());
          expect(output.exit_code).toBe(0);
          expect(output.session_id).toBe("");
          expect(output.usage).toEqual(expectedUsage);
          expect(output.tool_calls).toEqual(
            toolLoop ? [{ name: "read_file", status: "success" }] : [],
          );
        } else {
          expect(result.stdout).toBe(answer);
        }
        if (toolLoop) {
          expect(result.stderr).toContain("Reading fixture.txt");
          expect(gateway.requests[1]!.body).toContain("usage fixture contents");
        } else {
          expect(result.stderr).toBe("");
        }
        expect(gateway.requests).toHaveLength(toolLoop ? 2 : 1);
        expect(gateway.classifierRequests).toHaveLength(0);
        // Only the harness profile files exist; --no-save persists nothing.
        expect(readdirSync(join(home, ".reirin")).sort()).toEqual(["credentials.json", "settings.json", "test.json"]);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "saved ask resumes the exact session while no-save creates no durable state",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-ask-persistence-"));
      const gateway = startFakeProvider([
        fakeProviderFinalText("orange triangle"),
        fakeProviderFinalText("blue circle"),
        fakeProviderFinalText("green square"),
      ]);
      try {
        const savedHome = join(root, "saved-home");
        const noSaveHome = join(root, "no-save-home");
        const workspace = join(root, "workspace");
        mkdirSync(savedHome);
        mkdirSync(noSaveHome);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);

        const first = await runReirin(
          ["ask", "--json", "--auto", "Reply with exactly: orange triangle"],
          {
            cwd: workspaceRoot,
            env: {
              ...gateway.env(realpathSync(savedHome)),
            },
            timeoutMs: 60_000,
          },
        );
        expect(first.code).toBe(0);
        expect(first.stderr).toBe("");
        const firstJson = JSON.parse(first.stdout.trim());
        expect(firstJson.usage).toEqual({
          input_tokens: 3,
          output_tokens: 5,
          cache_read_tokens: null,
          cache_write_tokens: null,
        });
        expect(typeof firstJson.session_id).toBe("string");
        expect(firstJson.session_id.length).toBeGreaterThan(0);
        expect(gateway.requests[0]?.headers.get("authorization")).toBe(
          `Bearer ${FAKE_PROVIDER_KEY}`,
        );
        expect(
          existsSync(
            join(savedHome, ".reirin", "sessions", firstJson.session_id),
          ),
        ).toBe(true);

        const resumed = await runReirin(
          [
            "ask",
            "--json",
            "--auto",
            "--resume",
            "last",
            "Reply with exactly: blue circle",
          ],
          {
            cwd: workspaceRoot,
            env: {
              ...gateway.env(realpathSync(savedHome)),
            },
            timeoutMs: 60_000,
          },
        );
        expect(resumed.code).toBe(0);
        expect(resumed.stderr).toBe("");
        const resumedJson = JSON.parse(resumed.stdout.trim());
        expect(resumedJson.session_id).toBe(firstJson.session_id);
        expect(resumedJson.usage).toEqual({
          input_tokens: 3,
          output_tokens: 5,
          cache_read_tokens: null,
          cache_write_tokens: null,
        });
        const detail = await runReirin(
          ["session", "--id", firstJson.session_id, "--json"],
          {
            cwd: workspaceRoot,
            env: { HOME: realpathSync(savedHome) },
            timeoutMs: 60_000,
          },
        );
        expect(detail.code).toBe(0);
        expect(JSON.parse(detail.stdout).history_len).toBe(2);

        const noSave = await runReirin(
          ["ask", "--json", "--auto", "--no-save", "Reply with exactly: green square"],
          {
            cwd: workspaceRoot,
            env: {
              ...gateway.env(realpathSync(noSaveHome)),
            },
            timeoutMs: 60_000,
          },
        );
        expect(noSave.code).toBe(0);
        expect(noSave.stderr).toBe("");
        const noSaveJson = JSON.parse(noSave.stdout.trim());
        expect(noSaveJson.session_id).toBe("");
        expect(noSaveJson.usage).toEqual({
          input_tokens: 3,
          output_tokens: 5,
          cache_read_tokens: null,
          cache_write_tokens: null,
        });
        expect(readdirSync(join(noSaveHome, ".reirin")).sort()).toEqual(["credentials.json", "settings.json", "test.json"]);
        expect(gateway.requests).toHaveLength(3);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    180_000,
  );

  test(
    "saved asks remain discoverable and resumable without session caches",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-session-cache-free-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const unrelatedReply = `unrelated saved turn ${"x".repeat(64 * 1024)}`;
      const gateway = startFakeProvider([
        fakeProviderFinalText(unrelatedReply),
        fakeProviderFinalText("first saved turn"),
        fakeProviderFinalText("second saved turn"),
        fakeProviderFinalText("exact resumed turn"),
        fakeProviderFinalText("latest resumed turn"),
        fakeProviderFinalText("continued target turn"),
        fakeProviderFinalText("continued second turn"),
      ]);
      try {
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const env = {
          ...gateway.env(realpathSync(home)),
        };

        const unrelated = await runReirin(
          ["ask", "--json", "--auto", "Save an unrelated long turn."],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(unrelated.code).toBe(0);
        expect(unrelated.stderr).toBe("");
        const unrelatedJson = JSON.parse(unrelated.stdout);
        const unrelatedSessionId = unrelatedJson.session_id as string;
        expect(unrelatedJson.output).toBe(unrelatedReply);

        const first = await runReirin(
          ["ask", "--json", "--auto", "Reply with the first saved turn."],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(first.code).toBe(0);
        expect(first.stderr).toBe("");
        const sessionId = JSON.parse(first.stdout).session_id as string;
        const sessionsDir = join(home, ".reirin", "sessions");
        expect(existsSync(join(sessionsDir, "index.json"))).toBe(false);
        expect(existsSync(join(sessionsDir, "latest"))).toBe(false);
        expect(existsSync(join(sessionsDir, "latest.lock"))).toBe(false);

        const createdNext = await runReirin(
          ["ask", "--json", "--auto", "Create another saved turn."],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(createdNext.code).toBe(0);
        expect(createdNext.stderr).toBe("");
        const createdNextJson = JSON.parse(createdNext.stdout);
        const createdNextId = createdNextJson.session_id as string;
        expect(createdNextJson.output.trim()).toBe("second saved turn");

        const exact = await runReirin(
          [
            "ask",
            "--json",
            "--auto",
            "--resume-id",
            sessionId,
            "Reply with the exact resumed turn.",
          ],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(exact.code).toBe(0);
        expect(exact.stderr).toBe("");
        expect(JSON.parse(exact.stdout).output.trim()).toBe("exact resumed turn");

        const listed = await runReirin(["sessions", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: 60_000,
        });
        expect(listed.code).toBe(0);
        expect(listed.stderr).toBe("");
        const listedSessions = JSON.parse(listed.stdout).sessions;
        expect(listedSessions[0]).toMatchObject({
          id: sessionId,
          history_len: 2,
        });
        expect(listedSessions[1]).toMatchObject({
          id: createdNextId,
          history_len: 1,
        });
        expect(listedSessions[2]).toMatchObject({
          id: unrelatedSessionId,
          history_len: 1,
        });
        expect(existsSync(join(sessionsDir, "latest"))).toBe(false);

        const latest = await runReirin(
          [
            "ask",
            "--json",
            "--auto",
            "--resume",
            "last",
            "Reply with the latest resumed turn.",
          ],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(latest.code).toBe(0);
        expect(latest.stderr).toBe("");
        expect(JSON.parse(latest.stdout).session_id).toBe(sessionId);
        expect(JSON.parse(latest.stdout).output.trim()).toBe("latest resumed turn");

        const repaired = await runReirin(
          [
            "ask",
            "--json",
            "--auto",
            "--resume-id",
            sessionId,
            "Reply with the continued target turn.",
          ],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(repaired.code).toBe(0);
        expect(repaired.stderr).toBe("");
        expect(JSON.parse(repaired.stdout).output.trim()).toBe("continued target turn");
        const createdNextDetail = await runReirin(
          ["session", "--id", createdNextId, "--json"],
          { cwd: workspaceRoot, env: { HOME: home }, timeoutMs: 60_000 },
        );
        expect(createdNextDetail.code).toBe(0);
        expect(createdNextDetail.stderr).toBe("");
        expect(JSON.parse(createdNextDetail.stdout).history_len).toBe(1);
        const continuedNext = await runReirin(
          [
            "ask",
            "--json",
            "--auto",
            "--resume-id",
            createdNextId,
            "Continue the second saved session.",
          ],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(continuedNext.code).toBe(0);
        expect(continuedNext.stderr).toBe("");
        expect(JSON.parse(continuedNext.stdout).output.trim()).toBe("continued second turn");
        const targetDetail = await runReirin(
          ["session", "--id", sessionId, "--json"],
          { cwd: workspaceRoot, env: { HOME: home }, timeoutMs: 60_000 },
        );
        expect(targetDetail.code).toBe(0);
        expect(targetDetail.stderr).toBe("");
        expect(JSON.parse(targetDetail.stdout).history_len).toBe(4);
        const unrelatedDetail = await runReirin(
          ["session", "--id", unrelatedSessionId, "--json"],
          { cwd: workspaceRoot, env: { HOME: home }, timeoutMs: 60_000 },
        );
        expect(unrelatedDetail.code).toBe(0);
        expect(unrelatedDetail.stderr).toBe("");
        expect(JSON.parse(unrelatedDetail.stdout).history_len).toBe(1);
        expect(gateway.requests).toHaveLength(7);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    300_000,
  );
});

describe("cli: error handling", () => {
  test(
    "reirin ask rejects unknown options before a model turn and -- preserves literal prompt text",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-ask-options-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const gateway = startFakeProvider([
        fakeProviderFinalText("literal option prompt complete"),
      ]);
      try {
        mkdirSync(home);
        mkdirSync(workspace);
        const env = {
          ...gateway.env(realpathSync(home)),
        };

        const rejected = await runReirin(["ask", "--definitely-unknown"], {
          cwd: realpathSync(workspace),
          env,
          timeoutMs: TIMEOUT,
        });
        expect(rejected.code).toBe(1);
        expect(rejected.stderr).toContain("usage: reirin ask");
        expect(gateway.requests).toHaveLength(0);

        const literal = await runReirin(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "--",
            "--definitely-prompt-text",
          ],
          {
            cwd: realpathSync(workspace),
            env,
            timeoutMs: TIMEOUT,
          },
        );
        expect(literal.code).toBe(0);
        const literalJson = JSON.parse(literal.stdout);
        expect(literalJson.output.trim()).toBe(
          "literal option prompt complete",
        );
        expect(literalJson.final_output).toBe("literal option prompt complete");
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain("--definitely-prompt-text");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "reirin ask explains no-save resume conflicts before a model turn",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-e2e-ask-resume-no-save-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const gateway = startFakeProvider([]);
      try {
        mkdirSync(home);
        mkdirSync(workspace);
        const env = {
          ...gateway.env(realpathSync(home)),
        };

        for (const args of [
          ["ask", "--no-save", "--resume", "last", "hello"],
          ["ask", "--resume-id", "session.v3", "--no-save", "hello"],
        ]) {
          const rejected = await runReirin(args, {
            cwd: realpathSync(workspace),
            env,
            timeoutMs: TIMEOUT,
          });
          expect(rejected.code).toBe(1);
          expect(rejected.stdout).toBe("");
          expect(rejected.stderr).toContain(
            "reirin ask: --no-save cannot be used with --resume or --resume-id",
          );
        }
        expect(gateway.requests).toHaveLength(0);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: workspace access", () => {
  test(
    "workspace launch modifiers preserve ask help and report friendly option errors",
    async () => {
      const enabled = {
      };

      const help = await runReirin(
        ["--add-dir", "/tmp/shared", "ask", "--help"],
        { env: enabled },
      );
      expect(help.code).toBe(0);
      expect(help.stdout.startsWith("reirin ask\nRun one noninteractive request\n")).toBe(true);
      expect(help.stderr).toBe("");

      const missing = await runReirin(["--add-dir"], { env: enabled });
      expect(missing.code).toBe(1);
      expect(missing.stderr).toContain("--add-dir requires a directory path");
      expect(missing.stderr).not.toContain("MissingAddDirectoryValue");

      const duplicate = await runReirin(
        ["--no-additional-dirs", "--no-additional-dirs"],
        { env: enabled },
      );
      expect(duplicate.code).toBe(1);
      expect(duplicate.stderr).toContain(
        "--no-additional-dirs may only be specified once",
      );
      expect(duplicate.stderr).not.toContain(
        "DuplicateAdditionalDirectorySuppression",
      );
    },
    TIMEOUT,
  );

  test(
    "workspace commands persist per-primary roots and track availability",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-workspace-access-cli-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const shared = join(root, "shared");
        const unknown = join(root, "unknown");
        const missing = join(root, "missing");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        chmodSync(join(home, ".reirin"), 0o700);
        mkdirSync(workspace);
        mkdirSync(shared);
        mkdirSync(unknown);
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        const unknownRoot = realpathSync(unknown);
        const baseEnv = {
          HOME: realpathSync(home),
        };

        const added = await runReirin(
          ["workspace", "add", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(added.code).toBe(0);
        const addedJson = JSON.parse(added.stdout.trim());
        expect(addedJson).toMatchObject({
          kind: "workspace",
          action: "add",
          changed: true,
          limit: 16,
          path: sharedRoot,
        });
        expect(addedJson.additional_directories).toEqual([
          {
            path: sharedRoot,
            saved: true,
            command_line: false,
            available: true,
            active: true,
          },
        ]);

        const stored = JSON.parse(
          readFileSync(join(home, ".reirin", "settings.json"), "utf8"),
        );
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          sharedRoot,
        ]);

        for (const path of [unknownRoot, missing]) {
          const unknownRemoval = await runReirin(
            ["workspace", "remove", path, "--json"],
            { cwd: workspaceRoot, env: baseEnv },
          );
          expect(unknownRemoval.code).toBe(1);
          expect(JSON.parse(unknownRemoval.stdout.trim())).toEqual({
            kind: "workspace",
            error: "directory is not configured as an additional workspace",
            code: "UnknownAdditionalDirectory",
          });
        }

        const removed = await runReirin(
          ["workspace", "remove", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(removed.code).toBe(0);
        expect(JSON.parse(removed.stdout.trim())).toMatchObject({
          action: "remove",
          changed: true,
          launch_flag_can_restore: false,
          additional_directories: [],
        });

        const readded = await runReirin(
          ["workspace", "add", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(readded.code).toBe(0);

        const active = await runReirin(["workspace", "--json"], {
          cwd: workspaceRoot,
          env: {
            ...baseEnv,
          },
        });
        expect(active.code).toBe(0);
        expect(JSON.parse(active.stdout.trim())).toMatchObject({
          action: "list",
          changed: false,
          additional_directories: [{ path: sharedRoot, active: true }],
        });

        rmSync(sharedRoot, { recursive: true, force: true });
        const unavailable = await runReirin(["workspace", "list", "--json"], {
          cwd: workspaceRoot,
          env: {
            ...baseEnv,
          },
        });
        expect(unavailable.code).toBe(0);
        expect(JSON.parse(unavailable.stdout.trim()).additional_directories).toEqual([
          {
            path: sharedRoot,
            saved: true,
            command_line: false,
            available: false,
            active: false,
          },
        ]);

        const unavailableRemoved = await runReirin(
          ["workspace", "remove", `${sharedRoot}${sep}`, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(unavailableRemoved.code).toBe(0);
        expect(JSON.parse(unavailableRemoved.stdout.trim())).toMatchObject({
          action: "remove",
          changed: true,
          additional_directories: [],
        });
        const removedSettings = JSON.parse(
          readFileSync(join(home, ".reirin", "settings.json"), "utf8"),
        );
        expect(
          removedSettings.workspaces?.[workspaceRoot]?.additional_directories,
        ).toBeUndefined();

        mkdirSync(sharedRoot);
        const restored = await runReirin(
          ["workspace", "add", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(restored.code).toBe(0);

        const cleared = await runReirin(["workspace", "clear", "--json"], {
          cwd: workspaceRoot,
          env: baseEnv,
        });
        expect(cleared.code).toBe(0);
        expect(JSON.parse(cleared.stdout.trim())).toMatchObject({
          action: "clear",
          changed: true,
          additional_directories: [],
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test(
    "workspace commands mutate persisted aliases by workspace identity",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-workspace-alias-cli-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const shared = join(root, "shared");
        const sharedLink = join(root, "shared-link");
        const missing = join(root, "missing");
        const realParent = join(root, "real-parent");
        const parentLink = join(root, "parent-link");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        chmodSync(join(home, ".reirin"), 0o700);
        mkdirSync(workspace);
        mkdirSync(shared);
        mkdirSync(realParent);
        symlinkSync(shared, sharedLink, "dir");
        symlinkSync(realParent, parentLink, "dir");
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        const settingsPath = join(home, ".reirin", "settings.json");
        const baseEnv = {
          HOME: realpathSync(home),
        };

        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [
                  `${sharedRoot}${sep}.`,
                  sharedLink,
                ],
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );

        const unchanged = await runReirin(
          ["workspace", "add", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(unchanged.code).toBe(0);
        expect(JSON.parse(unchanged.stdout.trim())).toMatchObject({
          action: "add",
          changed: true,
          saved_changed: true,
          runtime_changed: false,
        });

        const removedAvailable = await runReirin(
          ["workspace", "remove", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(removedAvailable.code).toBe(0);
        expect(JSON.parse(removedAvailable.stdout.trim())).toMatchObject({
          action: "remove",
          changed: true,
          additional_directories: [],
        });
        let stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(
          stored.workspaces?.[workspaceRoot]?.additional_directories,
        ).toBeUndefined();

        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [
                  `${missing}${sep}.`,
                  join(missing, "child", ".."),
                ],
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        const removedUnavailable = await runReirin(
          ["workspace", "remove", missing, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(removedUnavailable.code).toBe(0);
        expect(JSON.parse(removedUnavailable.stdout.trim())).toMatchObject({
          action: "remove",
          changed: true,
          additional_directories: [],
        });
        stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(
          stored.workspaces?.[workspaceRoot]?.additional_directories,
        ).toBeUndefined();

        const realMissing = join(realParent, "missing");
        const linkedMissing = join(parentLink, "missing");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [realMissing, linkedMissing],
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        const removedLinkedPrefix = await runReirin(
          ["workspace", "remove", linkedMissing, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(removedLinkedPrefix.code).toBe(0);
        expect(JSON.parse(removedLinkedPrefix.stdout.trim())).toMatchObject({
          action: "remove",
          changed: true,
          additional_directories: [],
        });
        stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(
          stored.workspaces?.[workspaceRoot]?.additional_directories,
        ).toBeUndefined();
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );
});

describe("cli: MCP profile add", () => {
  test("status and doctor inspect MCP without transport while list --connect discovers it", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-cli-mcp-inspect-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const pidPath = join(root, "mcp.pid");
    mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
    mkdirSync(workspace);
    writeFileSync(join(home, ".reirin", "settings.json"), "{}\n", { mode: 0o600 });
    writeFileSync(
      join(home, ".reirin", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "local",
            command: [process.execPath, MODERN_MCP_FIXTURE],
            environment: { MCP_FIXTURE_PID_PATH: pidPath },
          },
        },
      }),
      { mode: 0o600 },
    );
    writeTestConfig(home, { mcp_protocol_version: "2026-07-28" });
    const env = { HOME: home };
    try {
      const status = await runReirin(["status", "--json"], { cwd: workspace, env });
      expect(status.code).toBe(0);
      expect(JSON.parse(status.stdout.trim()).mcp).toMatchObject({
        connection_check: "not_checked",
        servers: [{
          name: "fixture",
          source: "profile",
          connection: "not_checked",
          authentication: "not_checked",
        }],
      });
      expect(existsSync(pidPath)).toBe(false);

      const doctor = await runReirin(["doctor", "--json"], { cwd: workspace, env });
      expect(doctor.code).toBe(0);
      expect(JSON.parse(doctor.stdout.trim()).mcp.connection_check).toBe(
        "not_checked",
      );
      expect(existsSync(pidPath)).toBe(false);

      const passive = await runReirin(["mcp", "list"], { cwd: workspace, env });
      expect(passive.code).toBe(0);
      expect(passive.stdout).toContain("state=disconnected");
      expect(existsSync(pidPath)).toBe(false);

      const connected = await runReirin(
        ["mcp", "list", "--connect"],
        { cwd: workspace, env, timeoutMs: TIMEOUT },
      );
      expect(connected.code).toBe(0);
      expect(connected.stderr).toBe("");
      expect(connected.stdout).toContain("state=ready");
      expect(connected.stdout).toContain("tools=1");
      expect(existsSync(pidPath)).toBe(true);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);

  test("lists paths and removes profile servers without launching MCP transport", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-cli-mcp-manage-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const profileMarker = join(root, "profile-launched");
    const workspaceMarker = join(root, "workspace-launched");
    mkdirSync(join(home, ".reirin"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".reirin", "settings.json"), JSON.stringify({}));
    writeFileSync(
      join(home, ".reirin", "mcp.json"),
      JSON.stringify({
        mcp: {
          shared: {
            command: ["/bin/sh", "-c", `touch ${profileMarker}`],
          },
        },
      }),
    );
    writeFileSync(
      join(workspace, ".mcp.json"),
      JSON.stringify({
        mcpServers: {
          shared: {
            command: "/bin/sh",
            args: ["-c", `touch ${workspaceMarker}`],
          },
          "workspace-only": {
            command: "/bin/sh",
            args: ["-c", `touch ${workspaceMarker}`],
          },
          broken: {
            command: "${MISSING_LIST_COMMAND}",
          },
        },
      }),
    );
    const env = { HOME: home };
    try {
      const path = await runReirin(["mcp", "path"], { cwd: workspace, env });
      expect(path.code).toBe(0);
      expect(path.stderr).toBe("");
      expect(path.stdout.trim()).toBe(join(home, ".reirin", "mcp.json"));

      const before = await runReirin(["mcp", "list"], { cwd: workspace, env });
      expect(before.code).toBe(0);
      expect(before.stderr).toBe("");
      expect(before.stdout).toMatch(/shared source=profile scope=profile/);
      expect(before.stdout).toMatch(
        /workspace-only source=workspace scope=workspace/,
      );
      expect(before.stdout).not.toMatch(/shared source=workspace scope=workspace/);
      expect(before.stdout).not.toContain("MISSING_LIST_COMMAND");
      expect(existsSync(profileMarker)).toBe(false);
      expect(existsSync(workspaceMarker)).toBe(false);

      const removed = await runReirin(["mcp", "remove", "shared"], {
        cwd: workspace,
        env,
      });
      expect(removed.code).toBe(0);
      expect(removed.stderr).toBe("");
      expect(removed.stdout).toContain("Removed MCP server 'shared'");
      expect(JSON.parse(readFileSync(join(home, ".reirin", "mcp.json"), "utf8")))
        .toEqual({ mcp: {} });

      const after = await runReirin(["mcp", "list"], { cwd: workspace, env });
      expect(after.code).toBe(0);
      expect(after.stdout).toMatch(/shared source=workspace scope=workspace/);
      expect(existsSync(profileMarker)).toBe(false);
      expect(existsSync(workspaceMarker)).toBe(false);

      const missing = await runReirin(["mcp", "remove", "missing"], {
        cwd: workspace,
        env,
      });
      expect(missing.code).not.toBe(0);
      expect(missing.stderr).toContain("MCP server 'missing' was not found");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("adds local and HTTP servers without launching either server", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-cli-mcp-add-")));
    const home = join(root, "home");
    const marker = join(root, "launched");
    mkdirSync(home, { recursive: true });
    try {
      const help = await runReirin(["mcp", "--help"], {
        env: { HOME: home },
      });
      expect(help.code).toBe(0);
      for (const command of [
        "reirin mcp add NAME COMMAND [ARGS...]",
        "reirin mcp auth NAME",
        "reirin mcp list",
        "reirin mcp logout NAME",
        "reirin mcp path",
        "reirin mcp remove NAME",
        "reirin mcp trust approve|reject NAME",
        "reirin mcp trust approve-all|reset",
      ]) expect(help.stdout).toContain(command);

      const local = await runReirin(
        ["mcp", "add", "local", "/bin/sh", "-c", `touch ${marker}`],
        { env: { HOME: home } },
      );
      const bare = await runReirin(["mcp"], { env: { HOME: home } });
      expect(bare.code).toBe(0);
      expect(bare.stdout).toBe(help.stdout);
      expect(existsSync(marker)).toBe(false);
      const missingAuthName = await runReirin(["mcp", "auth"], {
        env: { HOME: home },
      });
      expect(missingAuthName.code).toBe(1);
      expect(missingAuthName.stderr).toContain("usage: reirin mcp auth NAME [--no-open-browser]\n");
      expect(existsSync(marker)).toBe(false);
      expect(local.code).toBe(0);
      expect(local.stderr).toBe("");
      expect(local.stdout).toContain("Saved MCP server 'local'");
      expect(existsSync(marker)).toBe(false);

      const remote = await runReirin(
        [
          "mcp",
          "add",
          "--transport",
          "http",
          "remote",
          "https://example.test/mcp",
        ],
        { env: { HOME: home } },
      );
      expect(remote.code).toBe(0);
      expect(remote.stderr).toBe("");

      const profile = JSON.parse(
        readFileSync(join(home, ".reirin", "mcp.json"), "utf8"),
      );
      expect(profile).not.toHaveProperty("mcpServers");
      expect(profile.mcp.local.command).toEqual([
        "/bin/sh",
        "-c",
        `touch ${marker}`,
      ]);
      expect(profile.mcp.remote).toMatchObject({
        type: "http",
        url: "https://example.test/mcp",
      });
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("canonicalizes alias input and refuses ambiguous server-like keys", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-cli-mcp-alias-")));
    const home = join(root, "home");
    const reirinDir = join(home, ".reirin");
    mkdirSync(reirinDir, { recursive: true, mode: 0o700 });
    const profilePath = join(reirinDir, "mcp.json");
    try {
      writeFileSync(
        profilePath,
        JSON.stringify({ mcpServers: { old: { command: "old-server" } } }),
        { mode: 0o600 },
      );
      const migrated = await runReirin(
        ["mcp", "add", "new", "new-server"],
        { env: { HOME: home } },
      );
      expect(migrated.code).toBe(0);
      const canonical = JSON.parse(readFileSync(profilePath, "utf8"));
      expect(Object.keys(canonical.mcp).sort()).toEqual(["new", "old"]);
      expect(canonical).not.toHaveProperty("mcpServers");

      const ambiguous = JSON.stringify({
        mcp: { canonical: { command: "canonical-server" } },
        "MCP-Servers": { blocked: { command: "blocked-server" } },
        metadata: { owner: "team" },
      });
      writeFileSync(profilePath, ambiguous, { mode: 0o600 });
      const refused = await runReirin(
        ["mcp", "add", "unsafe", "must-not-save"],
        { env: { HOME: home } },
      );
      expect(refused.code).not.toBe(0);
      expect(refused.stderr).toContain("McpConfigAmbiguousServerKey");
      expect(readFileSync(profilePath, "utf8")).toBe(ambiguous);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("serializes concurrent different-name additions", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-cli-mcp-race-")));
    const home = join(root, "home");
    mkdirSync(home, { recursive: true });
    try {
      const [first, second] = await Promise.all([
        runReirin(["mcp", "add", "first", "first-server"], {
          env: { HOME: home },
        }),
        runReirin(["mcp", "add", "second", "second-server"], {
          env: { HOME: home },
        }),
      ]);
      expect(first.code).toBe(0);
      expect(second.code).toBe(0);
      const profile = JSON.parse(
        readFileSync(join(home, ".reirin", "mcp.json"), "utf8"),
      );
      expect(Object.keys(profile.mcp).sort()).toEqual(["first", "second"]);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("fails precisely without HOME or valid add syntax", async () => {
    const missingHome = await runReirin(["mcp", "add", "fixture", "node"], {
      env: { HOME: undefined },
    });
    expect(missingHome.code).not.toBe(0);
    expect(missingHome.stderr).toContain("HomeNotSet");

    const invalid = await runReirin(
      ["mcp", "add", "--transport", "sse", "fixture", "https://example.test"],
      { env: { HOME: tmpdir() }, prepareHome: false },
    );
    expect(invalid.code).not.toBe(0);
    expect(invalid.stderr).toContain("mcp add NAME COMMAND");
  });
});
