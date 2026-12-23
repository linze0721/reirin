import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { createConfiguredProviderFixture, completion as configuredCompletion } from "./fixtures/chat-completions";
import { createConfiguredRoutesFixture, MAIN_MODEL, type RequestBody, responsesText } from "./fixtures/configured-routes";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { prepareTestHome, REIRIN_BIN, runReirin, writeTestConfig, writeTestCredentials } from "../evals/eval-helpers";
import { sessionEventsPath } from "./session-fixtures";
import {
  composerContains,
  FAKE_PROVIDER_ID,
  FAKE_PROVIDER_KEY,
  FAKE_PROVIDER_MODEL,
  type FakeProvider,
  fakeProviderFinalText,
  fakeProviderSettings,
  fakeProviderToolCall,
  hasEmptyComposer,
  parseChatRequest,
  PROGRESS_PLANNER_MARKER,
  PROMPT_COMPLETION_MARKER,
  stripTurnContext,
  chatContentText,
  TITLE_GENERATION_MARKER,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 20_000;
/**
 * Workspace tests match whole `/workspace` rows. macOS tmpdir() is long enough
 * to wrap them at 120 columns, so these fixtures live under the short /tmp.
 */
function shortTempRoot(prefix: string): string {
  return realpathSync(mkdtempSync(join("/tmp", prefix)));
}
/** Seed credentials without rewriting the settings whose persistence each test observes. */
function providerEnv(home: string) {
  writeTestCredentials(home, { providers: { [FAKE_PROVIDER_ID]: { api_key: FAKE_PROVIDER_KEY } } });
  return { HOME: home, NO_COLOR: "1" };
}
const ALT_MODEL = "vendor/alt-model";

let idleProvider: FakeProvider;

/** `settings` plus the idle fake provider definition and selection. */
function withProvider(settings: Record<string, unknown> = {}): Record<string, unknown> {
  return { ...fakeProviderSettings(idleProvider), ...settings };
}

/**
 * Chat requests that belong to the conversation itself (agent turns and
 * compaction), excluding the picker catalog warmup and the progress planner
 * and title side calls that share the configured connection.
 */
function agentTurnRequests<R extends { path: string; body: unknown }>(fixture: { requests: R[] }): R[] {
  return fixture.requests.filter(request => {
    if (request.path !== "/v1/chat/completions") return false;
    const body = JSON.stringify(request.body);
    return !body.includes(PROGRESS_PLANNER_MARKER) && !body.includes(TITLE_GENERATION_MARKER) && !body.includes(PROMPT_COMPLETION_MARKER);
  });
}

function latestResponsesUserText(body: RequestBody): string {
  if (!Array.isArray(body.input)) return "";
  const message: unknown = body.input.findLast((item: unknown) =>
    item !== null && typeof item === "object" && "role" in item && item.role === "user" &&
      "content" in item && !chatContentText(item.content).startsWith("<system-reminder>")
  );
  if (message === null || typeof message !== "object" || !("content" in message)) return "";
  return stripTurnContext(chatContentText(message.content));
}

function readFastModePreference(settingsPath: string): unknown {
  const stored: unknown = JSON.parse(readFileSync(settingsPath, "utf8"));
  if (stored === null || typeof stored !== "object" || Array.isArray(stored)) {
    throw new Error("Expected a settings profile object");
  }
  return "fast_mode" in stored ? stored.fast_mode : undefined;
}

const serialTest = test.serial;

function tree(root: string, relative = ""): string[] {
  const path = relative ? join(root, relative) : root;
  const entries = readdirSync(path, { withFileTypes: true });
  const result: string[] = [];
  for (const entry of entries) {
    const child = relative ? join(relative, entry.name) : entry.name;
    result.push(child);
    if (entry.isDirectory()) result.push(...tree(root, child));
  }
  return result.sort();
}

function clearedPaneWithoutAllowlistRules(pane: string): boolean {
  return (
    hasEmptyComposer(pane) &&
    !pane.match(/[*✓!✗⊘i] allowlist:/) &&
    !pane.includes("user *")
  );
}

describe.skipIf(!tmuxAvailable())("config persistence", () => {
  let session: TmuxSession | null = null;
  let secondSession: TmuxSession | null = null;

  beforeAll(() => {
    idleProvider = startFakeProvider([], {
      models: [{ id: FAKE_PROVIDER_MODEL }, { id: ALT_MODEL, context_window: 750_000 }],
    });
  });

  afterAll(() => {
    idleProvider.stop();
  });

  afterEach(async () => {
    await session?.kill();
    await secondSession?.kill();
    session = null;
    secondSession = null;
  });

  serialTest("configured provider interactive unsafe profile permits inspection but blocks model sends", async () => {
    const fixture = createConfiguredProviderFixture();
    const profile = join(fixture.home, ".reirin");
    const target = join(fixture.home, "profile-target");
    try {
      // Route any unexpected update check to the same request counter as chat.
      // Seed the hooks before replacing the profile with an unsafe symlink.
      writeTestConfig(fixture.home, { update_base_url: new URL(fixture.settings.providers.local.base_url).origin });
      prepareTestHome(fixture.home);
      renameSync(profile, target);
      symlinkSync(target, profile);
      session = await TmuxSession.create({ cwd: fixture.workspace, env: fixture.env, prepareHome: false });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("must not send with an unreadable profile");
      await session.waitForText("restart reirin before sending a message", TIMEOUT);
      expect(fixture.requests).toHaveLength(0);
      rmSync(profile);
      renameSync(target, profile);
      await session.sendKeys("C-u");
      await session.sendText("must still not send until restart");
      await Bun.sleep(300);
      await session.kill();
      session = null;
      expect(fixture.requests).toHaveLength(0);
    } finally {
      await session?.kill();
      session = null;
      fixture.close();
    }
  }, TIMEOUT * 2);

  serialTest("configured provider interactive resume isolates keys and honors launch selection", async () => {
    const fixture = createConfiguredProviderFixture();
    try {
      fixture.settings.providers.local.auth = { type: "bearer" };
      fixture.settings.provider = "remote";
      fixture.save();
      writeTestCredentials(fixture.home, { providers: { local: { api_key: "local-only-token" } } });
      const env = fixture.env;
      const created = await runReirin(["ask", "--json", "remember remote"], { cwd: fixture.workspace, env });
      if (created.code !== 0) throw new Error(created.stdout + created.stderr);
      const id = JSON.parse(created.stdout).session_id;
      expect(agentTurnRequests(fixture)[0].authorization).toBe("Bearer own-provider-token");
      fixture.settings.provider = "local";
      fixture.save();
      for (const [index, override] of [undefined, "local"].entries()) {
        const cmd = `${JSON.stringify(REIRIN_BIN)}${override ? " --provider local" : ""} --resume ${JSON.stringify(id)}`;
        session = await TmuxSession.create({ cmd, cwd: fixture.workspace, env });
        await session.waitForComposer(TIMEOUT);
        await session.sendText(`resume check ${index}`);
        await session.waitForText("local reply", TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        const until = Date.now() + TIMEOUT;
        while (agentTurnRequests(fixture).length < index + 2 && Date.now() < until) await Bun.sleep(20);
        const turns = agentTurnRequests(fixture);
        expect(turns).toHaveLength(index + 2);
        expect(turns[index + 1].authorization).toBe(override ? "Bearer local-only-token" : "Bearer own-provider-token");
        expect(turns[index + 1].body.model).toBe(override ? "local-model" : "remote-model");
        // Side requests (catalog warmup, progress planner) stay on the turn's own connection.
        const ownAuth = override ? "Bearer local-only-token" : "Bearer own-provider-token";
        expect(fixture.requests.filter(request => request.body?.model === (override ? "local-model" : "remote-model")).every(request => request.authorization === ownAuth)).toBe(true);
        expect(await session.captureFullScrollbackEscapes()).toContain(`resume check ${index}`);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
      }
    } finally {
      await session?.kill();
      session = null;
      fixture.close();
    }
  }, TIMEOUT * 3);

  serialTest("configured provider interactive resume cannot borrow a key when its own is missing", async () => {
    const fixture = createConfiguredProviderFixture();
    try {
      fixture.settings.providers.local.auth = { type: "bearer" };
      fixture.settings.provider = "remote";
      fixture.save();
      const credentials = join(fixture.home, ".reirin", "credentials.json");
      writeTestCredentials(fixture.home, { providers: { local: { api_key: "local-only-token" } } });
      const env = fixture.env;
      const created = await runReirin(["ask", "--json", "remember remote"], { cwd: fixture.workspace, env });
      if (created.code !== 0) throw new Error(created.stdout + created.stderr);
      const id = JSON.parse(created.stdout).session_id;
      expect(agentTurnRequests(fixture)[0].authorization).toBe("Bearer own-provider-token");
      fixture.settings.provider = "local";
      fixture.save();
      writeFileSync(credentials, JSON.stringify({ providers: { local: { api_key: "local-only-token" } } }));
      session = await TmuxSession.create({ cmd: `${JSON.stringify(REIRIN_BIN)} --resume ${JSON.stringify(id)}`, cwd: fixture.workspace, env });
      await session.waitForText("The configured provider credential is unavailable", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("must not send with the startup key");
      await Bun.sleep(500);
      // Interactive startup warms the picker catalog of the key-bearing local
      // provider with its own key; no request may reach chat completions.
      expect(fixture.requests.filter(request => request.path === "/v1/chat/completions")).toHaveLength(1);
      expect(fixture.requests.slice(1).every(request => request.path === "/v1/models" && request.authorization !== "Bearer own-provider-token")).toBe(true);
      expect(await session.captureFullScrollback()).not.toContain("Connect ChatGPT");
      await session.kill();
      session = null;
    } finally {
      await session?.kill();
      session = null;
      fixture.close();
    }
  }, TIMEOUT * 2);

  serialTest("configured provider interactive chat and compaction stay on the local connection", async () => {
    let replies = 0;
    // Planner and title side calls also lack tools; answer them apart so only
    // the compaction request can produce the summary the test waits for.
    const isSideCall = (body: unknown) => {
      const text = JSON.stringify(body);
      return text.includes(PROGRESS_PLANNER_MARKER) || text.includes(TITLE_GENERATION_MARKER) || text.includes(PROMPT_COMPLETION_MARKER);
    };
    const fixture = createConfiguredProviderFixture(body => configuredCompletion(body.model, isSideCall(body) ? "side call" : body.tools?.length ? `local reply ${++replies}` : "provider summary"));
    fixture.settings.providers.local.model_metadata["local-model"].context_window = 65536;
    fixture.settings.providers.local.model_metadata["local-model"].max_output_tokens = 4096;
    fixture.save();
    const stderrPath = join(fixture.home, "stderr.log");
    try {
      session = await TmuxSession.create({ cwd: fixture.workspace, env: fixture.env, stderrPath });
      await session.waitForComposer(TIMEOUT);
      for (let turn = 1; turn <= 5; turn++) {
        await session.sendText("remember context " + "detail ".repeat(500));
        await session.waitForText(`local reply ${turn}`, TIMEOUT);
        await session.waitForComposer(TIMEOUT);
      }
      expect(agentTurnRequests(fixture)).toHaveLength(5);
      await session.sendText("/status");
      await session.waitForText(fixture.settings.providers.local.base_url, TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/compact");
      const until = Date.now() + TIMEOUT;
      let committed = false;
      while (Date.now() < until) {
        const root = join(fixture.home, ".reirin", "sessions");
        if (existsSync(root)) committed = readdirSync(root, { withFileTypes: true }).filter(entry => entry.isDirectory()).some(entry => {
          const events = sessionEventsPath(join(root, entry.name));
          return existsSync(events) && readFileSync(events, "utf8").includes("provider summary");
        });
        if (committed) break;
        await Bun.sleep(25);
      }
      if (!committed) throw new Error(`compaction did not commit; requests=${JSON.stringify(fixture.requests.map(request => ({ bytes: JSON.stringify(request.body).length, tools: request.body.tools?.length, messageBytes: JSON.stringify(request.body.messages).length })))}\n${(await session.captureFullScrollback()).slice(-1500)}`);
      expect(agentTurnRequests(fixture).length).toBeGreaterThanOrEqual(6);
      // Chat, compaction, and side calls all use the keyless local connection.
      expect(fixture.requests.filter(request => request.path !== "/v1/models").every(request => request.authorization === null && request.path === "/v1/chat/completions" && request.body.model === "local-model")).toBe(true);
      // The picker warms each configured provider's catalog with that provider's own credential.
      expect(fixture.requests.filter(request => request.path === "/v1/models").every(request => request.authorization === null || request.authorization === "Bearer own-provider-token")).toBe(true);
      const scrollback = await session.captureFullScrollbackEscapes();
      expect(scrollback).toContain("local reply");
      await session.sendText("/quit");
      await session.waitForSessionEnd(TIMEOUT);
      session = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      await session?.kill();
      session = null;
      fixture.close();
    }
  }, TIMEOUT * 3);

  serialTest("file snapshots settings persist globally without changing workspace overrides or project files", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-config-file-snapshots-")));
    const home = join(root, "home");
    const workspaceA = join(root, "workspace-a"), workspaceB = join(root, "workspace-b");
    const overrideOn = join(root, "workspace-override-on"), overrideOff = join(root, "workspace-override-off");
    const settingsPath = join(home, ".reirin", "settings.json");
    const projectBytes = '{"file_snapshots":true,"max_agent_steps":12}\n';
    mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
    mkdirSync(workspaceA);
    mkdirSync(workspaceB);
    writeFileSync(join(workspaceA, ".reirin.json"), projectBytes);
    writeFileSync(join(workspaceB, ".reirin.json"), projectBytes);
    writeFileSync(settingsPath, JSON.stringify(withProvider({
      future_global: { preserve: true },
      workspaces: {
        [workspaceA]: { future_workspace: "a" },
        [workspaceB]: { future_workspace: "b" },
        [overrideOn]: { file_snapshots: true, future_workspace: "on" },
        [overrideOff]: { file_snapshots: false, future_workspace: "off" },
      },
    })) + "\n", { mode: 0o600 });
    const requestsBefore = idleProvider.requests.length;
    try {
      for (const [index, workspace, enabled] of [[0, workspaceA, true], [1, workspaceB, false]] as const) {
        const stderrPath = join(root, `stderr-${index}.log`);
        session = await TmuxSession.create({ cwd: workspace, env: providerEnv(home), stderrPath });
        await session.waitForStableComposer(TIMEOUT);
        await session.sendText("/settings");
        await session.waitForText("←→ change", TIMEOUT);
        await session.sendLiteral("file snapshots");
        await session.waitForPane(pane => pane.includes("File snapshots") && !pane.includes("Prompt history"), TIMEOUT);
        // A single step must invert the loaded value: the default false in A
        // (project true is ignored), then the saved global true in B.
        await session.sendKeys(enabled ? "Right" : "Left");
        await session.waitForPane(() => {
          const stored: Record<string, unknown> = JSON.parse(readFileSync(settingsPath, "utf8"));
          return stored.file_snapshots === enabled;
        }, TIMEOUT);
        const stored: Record<string, unknown> = JSON.parse(readFileSync(settingsPath, "utf8"));
        const workspaces: unknown = stored.workspaces;
        if (typeof workspaces !== "object" || workspaces === null || Array.isArray(workspaces)) {
          throw new Error("Missing profile workspace settings after file snapshot preference change");
        }
        const profileWorkspaces = workspaces as Record<string, unknown>;
        expect(stored.file_snapshots).toBe(enabled);
        expect(stored.future_global).toEqual({ preserve: true });
        expect(profileWorkspaces[workspaceA]).toEqual({ future_workspace: "a" });
        expect(profileWorkspaces[workspaceB]).toEqual({ future_workspace: "b" });
        expect(profileWorkspaces[overrideOn]).toEqual({ file_snapshots: true, future_workspace: "on" });
        expect(profileWorkspaces[overrideOff]).toEqual({ file_snapshots: false, future_workspace: "off" });
        await session.sendKeys("Escape");
        await session.waitForPane(pane => hasEmptyComposer(pane) && !pane.includes("←→ change"), TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      }
      expect(readFileSync(join(workspaceA, ".reirin.json"), "utf8")).toBe(projectBytes);
      expect(readFileSync(join(workspaceB, ".reirin.json"), "utf8")).toBe(projectBytes);
      expect(idleProvider.requests).toHaveLength(requestsBefore);
    } finally {
      await session?.kill();
      session = null;
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT * 3);

  serialTest(
    "Project settings edit the workspace file without losing unknown JSON",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-project-settings-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const settingsPath = join(home, ".reirin", "settings.json");
      const projectPath = join(workspace, ".reirin.json");
      const stderrPath = join(root, "stderr.log");
      const unrelatedProject = {
        future_project: { nested: ["preserve", 7, { enabled: true }] },
        project_note: "keep this value",
      };
      try {
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          settingsPath,
          JSON.stringify(withProvider({ future_profile: { preserve: true } })) + "\n",
          { mode: 0o600 },
        );
        writeFileSync(projectPath, JSON.stringify(unrelatedProject) + "\n");

        session = await TmuxSession.create({
          cwd: workspace,
          env: providerEnv(home),
          stderrPath,
        });
        await session.waitForStableComposer(TIMEOUT);
        await session.sendText("/settings");
        await session.waitForText("←→ change", TIMEOUT);
        await session.sendKeys("BTab");
        await session.waitForText("[Project]", TIMEOUT);
        await session.sendKeys("Down");
        await session.sendKeys("Down");
        await session.waitForText("Project context", TIMEOUT);
        await session.waitForText("Effective: on (built-in default)", TIMEOUT);

        // From unset, Right previews off; Enter writes only the project key.
        await session.sendKeys("Right");
        await session.sendKeys("Enter");
        await session.waitForPane(() => {
          if (!existsSync(projectPath)) return false;
          try {
            return JSON.parse(readFileSync(projectPath, "utf8")).context === false;
          } catch {
            return false;
          }
        }, TIMEOUT);
        await session.waitForText(
          "Effective: off (from project .reirin.json)",
          TIMEOUT,
        );

        expect(JSON.parse(readFileSync(projectPath, "utf8"))).toEqual({
          ...unrelatedProject,
          context: false,
        });
        const profile = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(profile.future_profile).toEqual({ preserve: true });
        expect(profile).not.toHaveProperty("context");

        await session.sendKeys("Escape");
        await session.waitForPane(
          (pane) => hasEmptyComposer(pane) && !pane.includes("←→ preview"),
          TIMEOUT,
        );
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  serialTest(
    "unscoped allowlist stays local while explicit user rules cross projects",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-config-permission-scopes-"));
      try {
        const home = join(root, "home");
        const workspaceA = join(root, "workspace-a");
        const workspaceB = join(root, "workspace-b");
        const stderrAPath = join(root, "stderr-a.log");
        const stderrBPath = join(root, "stderr-b.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspaceA);
        mkdirSync(workspaceB);
        const workspaceARoot = realpathSync(workspaceA);
        const workspaceBRoot = realpathSync(workspaceB);
        writeFileSync(
          join(home, ".reirin", "settings.json"),
          JSON.stringify(withProvider({
            permission: {
              " bash ": {
                " padded * ": "allow",
              },
            },
          })) + "\n",
          { mode: 0o600 },
        );

        session = await TmuxSession.create({
          cwd: workspaceARoot,
          env: providerEnv(home),
          stderrPath: stderrAPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        await session.sendText('/allowlist add command "local-a *"');
        await session.waitForText('to user settings for this workspace', TIMEOUT);
        await session.sendText('/allowlist user add command "user *"');
        await session.waitForText('added command "user *" to user settings', TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const afterA = JSON.parse(
          readFileSync(join(home, ".reirin", "settings.json"), "utf8"),
        );
        expect(afterA.permission.bash["user *"]).toBe("allow");
        expect(afterA.workspaces[workspaceARoot].permission.bash["local-a *"]).toBe(
          "allow",
        );
        expect(afterA.workspaces).not.toHaveProperty(workspaceBRoot);

        session = await TmuxSession.create({
          cwd: workspaceBRoot,
          env: providerEnv(home),
          stderrPath: stderrBPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        await session.sendText("/allowlist view local");
        await session.waitForText(
          "* allowlist: persistent allow rules in user settings for this workspace: none",
          TIMEOUT,
        );
        await session.sendText("/allowlist view user");
        await session.waitForText("user *", TIMEOUT);
        await session.sendText('/allowlist user remove command "padded *"');
        await session.waitForText("* allowlist: removed command", TIMEOUT);
        await session.sendText("/new");
        await session.waitForPane(
          clearedPaneWithoutAllowlistRules,
          TIMEOUT,
        );
        await session.sendText("/allowlist view effective");
        const inherited = await session.waitForText("user *", TIMEOUT);
        expect(inherited).toMatch(/\* allowlist: *\n +Persistent allow rules in effect\n/);

        await session.sendText('/allowlist add command "local-b *"');
        await session.waitForText('added command "local-b *" to user settings for this workspace', TIMEOUT);
        await session.sendText("/allowlist view user");
        const shadowed = await session.waitForText(
          "rules in user settings are shadowed by user settings for this workspace",
          TIMEOUT,
        );
        expect(shadowed).toContain("user *");
        await session.sendText("/new");
        await session.waitForPane(
          clearedPaneWithoutAllowlistRules,
          TIMEOUT,
        );
        await session.sendText("/allowlist view effective");
        const localEffective = await session.waitForText("local-b *", TIMEOUT);
        expect(localEffective).not.toContain("user *");

        await session.sendText('/allowlist user remove command "user *"');
        await session.waitForText("* allowlist: removed command", TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const afterB = JSON.parse(
          readFileSync(join(home, ".reirin", "settings.json"), "utf8"),
        );
        expect(afterB.permission).toEqual({});
        expect(afterB.workspaces[workspaceARoot].permission.bash["local-a *"]).toBe(
          "allow",
        );
        expect(afterB.workspaces[workspaceBRoot].permission.bash["local-b *"]).toBe(
          "allow",
        );
        expect(readFileSync(stderrAPath, "utf8")).toBe("");
        expect(readFileSync(stderrBPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    90_000,
  );


  serialTest(
    "Escape keeps the model picker dismissed until the model trigger restarts",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-model-picker-dismissal-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          join(home, ".reirin", "settings.json"),
          JSON.stringify(withProvider()) + "\n",
        );

        session = await TmuxSession.create({
          cwd: realpathSync(workspace),
          env: providerEnv(home),
          stderrPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        await session.sendLiteral("/model");
        await session.sendKeys("Tab");
        await session.waitForText(ALT_MODEL, TIMEOUT);

        await session.sendKeys("Escape");
        await session.waitForPane(
          (pane) =>
            composerContains(pane, "/model") &&
            !pane.includes(ALT_MODEL),
          TIMEOUT,
        );
        await session.sendLiteral("x");
        await session.waitForPane(
          (pane) =>
            composerContains(pane, "/model x") &&
            !pane.includes(ALT_MODEL),
          TIMEOUT,
        );

        await session.sendKeys("C-u");
        await session.sendLiteral("/model");
        await session.sendKeys("Tab");
        await session.waitForText(ALT_MODEL, TIMEOUT);

        await session.sendKeys("C-u");
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  serialTest("settings Fast mode immediately persists and controls Responses priority requests", async () => {
    const turns = [
      { prompt: "fast default-off request", reply: "default-off completed", enabled: null, captured: Promise.withResolvers<RequestBody>() },
      { prompt: "fast priority request", reply: "priority completed", enabled: true, captured: Promise.withResolvers<RequestBody>() },
      { prompt: "fast disabled request", reply: "disabled completed", enabled: false, captured: Promise.withResolvers<RequestBody>() },
    ] as const;
    const turnRequests: RequestBody[] = [];
    const fixture = createConfiguredRoutesFixture({
      mainProtocol: "openai-responses",
      mainSupportsFastMode: true,
      main: body => {
        if (JSON.stringify(body).includes(PROGRESS_PLANNER_MARKER) || JSON.stringify(body).includes(PROMPT_COMPLETION_MARKER)) return responsesText("[]");
        const prompt = latestResponsesUserText(body);
        const turn = turns.find(turn => turn.prompt === prompt);
        if (!turn) return new Response(`Unexpected user prompt: ${prompt}`, { status: 500 });
        turnRequests.push(body);
        turn.captured.resolve(body);
        return responsesText(turn.reply);
      },
    });
    const stderrPath = join(fixture.home, "stderr.log");
    // The bracketed option is the applied value.
    const fastModeControl = (enabled: boolean): RegExp => enabled ? /Fast mode\s+off \[on\]/ : /Fast mode\s+\[off\] on/;
    try {
      session = await TmuxSession.create({ cwd: fixture.workspace, env: fixture.env, stderrPath, isolated: true, remainOnExit: true });
      try {
        await session.waitForStableComposer(TIMEOUT);
      } catch (error) {
        const stderr = existsSync(stderrPath) ? readFileSync(stderrPath, "utf8") : "<stderr file not created>";
        throw new Error(
          `Configured Responses startup failed; pane=${JSON.stringify(session.paneStatus())}; stderr=${JSON.stringify(stderr)}`,
          { cause: error },
        );
      }
      // The capability declaration must not opt into priority billing by itself.
      expect(readFastModePreference(fixture.settingsPath)).not.toBe(true);
      for (const turn of turns) {
        if (turn.enabled !== null) {
          await session.sendText("/settings");
          await session.waitForText("←→ change", TIMEOUT);
          await session.sendLiteral("fast");
          await session.waitForPane(pane => fastModeControl(!turn.enabled).test(pane), TIMEOUT);
          expect(readFastModePreference(fixture.settingsPath) === true).toBe(!turn.enabled);
          // Right/Left applies immediately; no Enter commits the setting.
          await session.sendKeys(turn.enabled ? "Right" : "Left");
          await session.waitForPane(
            pane => fastModeControl(turn.enabled).test(pane) && readFastModePreference(fixture.settingsPath) === turn.enabled,
            TIMEOUT,
          );
          expect(readFastModePreference(fixture.settingsPath)).toBe(turn.enabled);
          await session.sendKeys("Escape");
          await session.waitForPane(pane => hasEmptyComposer(pane) && !pane.includes("←→ change"), TIMEOUT);
        }
        await session.sendText(turn.prompt);
        await session.waitForText(turn.reply, TIMEOUT);
        await session.waitForStableComposer(TIMEOUT);
        const body = await turn.captured.promise;
        expect(body.model).toBe(MAIN_MODEL);
        if (turn.enabled === true) expect(body.service_tier).toBe("priority");
        else expect(body).not.toHaveProperty("service_tier");
      }
      expect(turnRequests).toHaveLength(3);
      expect(fixture.requests.unexpected).toHaveLength(0);
      await session.sendText("/quit");
      const exitedSession = session;
      await exitedSession.waitForPane(() => exitedSession.paneStatus().dead, TIMEOUT);
      expect(exitedSession.paneStatus()).toEqual({ dead: true, status: 0 });
      await exitedSession.kill();
      session = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      await session?.kill();
      session = null;
      fixture.close();
    }
  }, TIMEOUT * 3);

  test(
    "Fast command rejects an intrinsic Fast alias",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-fast-unsupported-"));
      const fastAlias = "anthropic/claude-opus-4.8-fast";
      const provider = startFakeProvider([], { models: [{ id: fastAlias }] });
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        const settingsPath = join(home, ".reirin", "settings.json");
        const initialSettings = JSON.stringify({
          ...fakeProviderSettings(provider),
          model: `${FAKE_PROVIDER_ID}/${fastAlias}`,
          fast_mode: false,
          notifications: { turn_end: false, attention_required: false, max: false },
          telemetry: { enabled: false },
        }) + "\n";
        writeFileSync(settingsPath, initialSettings, { mode: 0o600 });

        session = await TmuxSession.create({
          cwd: realpathSync(workspace),
          env: providerEnv(home),
          stderrPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        await session.sendText("/fast");
        const pane = await session.waitForText(
          "This model does not come with a fast mode.",
          TIMEOUT,
        );
        expect(pane).toContain("⚡︎");
        expect(provider.requests).toHaveLength(0);
        expect(readFileSync(settingsPath, "utf8")).toBe(initialSettings);

        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        provider.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test(
    "model picker selection persists when a matching skill exists",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-model-picker-skill-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        const skillRoot = join(home, ".reirin", "skills", "model-helper");
        mkdirSync(skillRoot, { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          join(skillRoot, "SKILL.md"),
          "---\nname: model-helper\ndescription: model helper skill\n---\n\nModel helper body\n",
        );
        writeFileSync(join(home, ".reirin", "settings.json"), JSON.stringify(withProvider()), { mode: 0o600 });
        const workspaceRoot = realpathSync(workspace);
        const requestsBefore = idleProvider.requestCount();

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: providerEnv(home),
          stderrPath,
        });
        await session.waitForComposer(TIMEOUT);
        await session.sendLiteral("/model alt");
        const pickerPane = await session.waitForText(ALT_MODEL, TIMEOUT);
        expect(pickerPane).toContain(ALT_MODEL);
        // Tab completes the exact id; Enter on an exact id commits it.
        await session.sendKeys("Tab");
        await session.waitForPane((pane) => composerContains(pane, `/model ${ALT_MODEL}`), TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText(`* Switched to ${ALT_MODEL}`, TIMEOUT);
        await session.waitForPane(
          (pane) =>
            hasEmptyComposer(pane) &&
            !pane.includes("model-helper"),
          TIMEOUT,
        );
        expect(await session.capturePane()).not.toContain("saved to user settings");

        const stored = JSON.parse(readFileSync(join(home, ".reirin", "settings.json"), "utf8"));
        expect(stored.models[FAKE_PROVIDER_ID]).toBe(ALT_MODEL);
        expect(stored).not.toHaveProperty("effort");
        expect(stored.fast_mode).toBe(false);
        expect(stored.fast_mode_model_bound).toBe(true);

        const scrollback = await session.captureFullScrollbackEscapes();
        expect(scrollback).toContain("alt-model");
        expect(scrollback).toContain(`* Switched to ${ALT_MODEL}`);
        expect(idleProvider.requestCount()).toBe(requestsBefore);

        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "model picker selection persists per provider and drives the request model and context window",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-model-persistence-"));
      const provider = startFakeProvider(
        [fakeProviderFinalText("alt model complete")],
        { models: [{ id: FAKE_PROVIDER_MODEL }, { id: ALT_MODEL, context_window: 750_000 }] },
      );
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        const settingsPath = join(home, ".reirin", "settings.json");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        writeFileSync(settingsPath, JSON.stringify(fakeProviderSettings(provider)) + "\n", { mode: 0o600 });
        const env = providerEnv(home);

        session = await TmuxSession.create({ cwd: workspaceRoot, env, stderrPath });
        await session.waitForText("auto  gpt-5", TIMEOUT);
        await session.sendLiteral("/model alt");
        await session.waitForText(ALT_MODEL, TIMEOUT);
        await session.sendKeys("Tab");
        await session.waitForPane((pane) => composerContains(pane, `/model ${ALT_MODEL}`), TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText(`* Switched to ${ALT_MODEL}`, TIMEOUT);

        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(stored.models).toEqual({ [FAKE_PROVIDER_ID]: ALT_MODEL });
        expect(stored.provider).toBe(FAKE_PROVIDER_ID);
        expect(stored.model).toBe(`${FAKE_PROVIDER_ID}/${ALT_MODEL}`);
        expect(stored.fast_mode).toBe(false);
        expect(stored.fast_mode_model_bound).toBe(true);

        await session.sendText("Use the alternate model.");
        await session.waitForText("alt model complete", TIMEOUT);
        const footer = await session.waitForText("0k/750k 0%", TIMEOUT);
        expect(footer).toContain("alt-model");
        expect(provider.requests).toHaveLength(1);
        expect(parseChatRequest(provider.requests[0]!.body).model).toBe(ALT_MODEL);
        expect(provider.requests[0]!.headers.get("authorization")).toBe(`Bearer ${FAKE_PROVIDER_KEY}`);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        session = await TmuxSession.create({ cwd: workspaceRoot, env, stderrPath });
        await session.waitForText("auto  alt-model", TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        provider.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "settings persistence remains available when session storage is unavailable",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-config-first-write-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        writeFileSync(join(home, ".reirin", "sessions"), "blocked\n", {
          mode: 0o600,
        });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        writeFileSync(join(home, ".reirin", "settings.json"), JSON.stringify(withProvider()), { mode: 0o600 });

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: providerEnv(home),
          stderrPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        await session.sendText("/settings update_check off");
        await session.waitForText("update_check: off", TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        // The provider-bearing settings file pre-exists, so the first write
        // leaves exactly one recovery backup beside the persisted layout.
        const entries = tree(home);
        expect(entries.filter((entry) => entry.startsWith(".reirin/backups/settings.json.backup."))).toHaveLength(1);
        expect(entries.filter((entry) => !entry.startsWith(".reirin/backups/"))).toEqual([
          ".reirin",
          ".reirin/backups",
          ".reirin/credentials.json",
          ".reirin/history.jsonl",
          ".reirin/history.lock",
          ".reirin/logs",
          ".reirin/logs/.telemetry.jsonl.lock",
          ".reirin/logs/telemetry.jsonl",
          ".reirin/sessions",
          ".reirin/settings.json",
          ".reirin/settings.lock",
          ".reirin/test.json",
        ]);
        expect(statSync(join(home, ".reirin")).mode & 0o777).toBe(0o700);
        expect(statSync(join(home, ".reirin", "credentials.json")).mode & 0o777).toBe(0o600);
        expect(statSync(join(home, ".reirin", "logs")).mode & 0o777).toBe(0o700);
        expect(statSync(join(home, ".reirin", "logs", "telemetry.jsonl")).mode & 0o777).toBe(0o600);
        expect(statSync(join(home, ".reirin", "history.jsonl")).mode & 0o777).toBe(0o600);
        expect(statSync(join(home, ".reirin", "history.lock")).mode & 0o777).toBe(0o600);
        expect(statSync(join(home, ".reirin", "settings.json")).mode & 0o777).toBe(0o600);
        expect(statSync(join(home, ".reirin", "settings.lock")).mode & 0o777).toBe(0o600);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  serialTest("config diagnostics preserve invalid, oversized, and unsafe primaries", async () => {
    const root = mkdtempSync(join(tmpdir(), "reirin-config-diagnostics-"));
    try {
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
      mkdirSync(workspace);
      const workspaceRoot = realpathSync(workspace);
      const settingsPath = join(home, ".reirin", "settings.json");

      const malformed = "{bad\n";
      writeFileSync(settingsPath, malformed, { mode: 0o600 });
      const malformedStatus = await runReirin(["status", "--json"], {
        cwd: workspaceRoot,
        prepareHome: false,
        env: { HOME: home },
      });
      expect(malformedStatus.code).toBe(0);
      expect(malformedStatus.stderr).toContain("malformed_settings");
      expect(readFileSync(settingsPath, "utf8")).toBe(malformed);

      const malformedStatusLine = "{\"statusLine\":{\"context\":1}}\n";
      writeFileSync(settingsPath, malformedStatusLine, { mode: 0o600 });
      const malformedStatusLineStatus = await runReirin(["status", "--json"], {
        cwd: workspaceRoot,
        prepareHome: false,
        env: { HOME: home },
      });
      expect(malformedStatusLineStatus.code).toBe(0);
      expect(malformedStatusLineStatus.stderr).not.toContain("malformed_settings");
      expect(readFileSync(settingsPath, "utf8")).toBe(malformedStatusLine);
      const oversized = JSON.stringify({ padding: "x".repeat(65 * 1024) }) + "\n";
      writeFileSync(settingsPath, oversized, { mode: 0o600 });
      const oversizedDoctor = await runReirin(["doctor", "--json"], {
        cwd: workspaceRoot,
        prepareHome: false,
        env: { HOME: home },
      });
      expect(oversizedDoctor.code).toBe(0);
      expect(oversizedDoctor.stdout).toContain("settings_too_large");
      expect(readFileSync(settingsPath, "utf8")).toBe(oversized);

      const external = join(root, "external-settings.json");
      writeFileSync(external, "{\"model\":\"external\"}\n", { mode: 0o600 });
      rmSync(settingsPath);
      symlinkSync(external, settingsPath);
      const unsafeStatus = await runReirin(["status", "--json"], {
        cwd: workspaceRoot,
        prepareHome: false,
        env: { HOME: home },
      });
      expect(unsafeStatus.code).toBe(0);
      expect(unsafeStatus.stderr).toContain("durable_path_unsafe");
      expect(readFileSync(external, "utf8")).toBe("{\"model\":\"external\"}\n");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  serialTest(
    "concurrent global mutations preserve both values and unknown keys",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-config-concurrent-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        writeFileSync(
          join(home, ".reirin", "settings.json"),
          JSON.stringify(withProvider({
            future_global: { nested: "keep-global" },
            workspaces: {
              [workspaceRoot]: {
                future_workspace: {
                  nested: { keep: true },
                },
              },
            },
          })) + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(home, ".reirin", "sessions"), "blocked\n", {
          mode: 0o600,
        });
        const env = providerEnv(home);

        [session, secondSession] = await Promise.all([
          TmuxSession.create({ cwd: workspaceRoot, env }),
          TmuxSession.create({ cwd: workspaceRoot, env }),
        ]);
        await Promise.all([
          session.waitForText("Type a request below", TIMEOUT),
          secondSession.waitForText("Type a request below", TIMEOUT),
        ]);
        await Promise.all([
          session.sendText("/settings update_check off"),
          secondSession.sendText("/settings theme dark"),
        ]);
        await Promise.all([
          session.waitForText("update_check: off", TIMEOUT),
          secondSession.waitForText("theme: dark", TIMEOUT),
        ]);
        await Promise.all([
          session.sendText("/quit"),
          secondSession.sendText("/quit"),
        ]);
        await Promise.all([
          session.waitForSessionEnd(TIMEOUT),
          secondSession.waitForSessionEnd(TIMEOUT),
        ]);
        session = null;
        secondSession = null;

        const stored = JSON.parse(
          readFileSync(join(home, ".reirin", "settings.json"), "utf8"),
        );
        expect(stored.future_global).toEqual({ nested: "keep-global" });
        expect(stored.update_check).toBe(false);
        expect(stored.theme).toBe("dark");
        expect(stored.workspaces[workspaceRoot]).toMatchObject({
          future_workspace: {
            nested: { keep: true },
          },
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );

  serialTest(
    "stale workspace mutations preserve an ordered remove and add",
    async () => {
      const root = shortTempRoot("reirin-workspace-concurrent-");
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const added = join(root, "added");
        const launch = join(root, "launch");
        const stderrAPath = join(root, "stderr-a.log");
        const stderrBPath = join(root, "stderr-b.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(added);
        mkdirSync(launch);
        const workspaceRoot = realpathSync(workspace);
        const addedRoot = realpathSync(added);
        const launchRoot = realpathSync(launch);
        const savedRoots = Array.from({ length: 15 }, (_, index) => {
          const path = join(root, `saved-${index}`);
          mkdirSync(path);
          return realpathSync(path);
        });
        writeFileSync(
          join(home, ".reirin", "settings.json"),
          JSON.stringify(withProvider({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: savedRoots,
              },
            },
          })) + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(home, ".reirin", "sessions"), "blocked\n", {
          mode: 0o600,
        });
        const env = providerEnv(home);

        [session, secondSession] = await Promise.all([
          TmuxSession.create({
            cwd: workspaceRoot,
            env,
            stderrPath: stderrAPath,
          }),
          TmuxSession.create({
            cmd: `${REIRIN_BIN} --add-dir ${launchRoot}`,
            cwd: workspaceRoot,
            env,
            stderrPath: stderrBPath,
          }),
        ]);
        await Promise.all([
          session.waitForText("Type a request below", TIMEOUT),
          secondSession.waitForText("Type a request below", TIMEOUT),
        ]);

        await session.sendText(`/workspace remove ${savedRoots[0]}`);
        await session.waitForText("remove ", TIMEOUT);
        await session.waitForText(/saved-14  saved  active/, TIMEOUT);
        await secondSession.sendText(`/workspace add ${addedRoot}`);
        await secondSession.waitForText("add ", TIMEOUT);
        await secondSession.waitForText(/launch  --add-dir  active/, TIMEOUT);

        await Promise.all([
          session.sendText("/quit"),
          secondSession.sendText("/quit"),
        ]);
        await Promise.all([
          session.waitForSessionEnd(TIMEOUT),
          secondSession.waitForSessionEnd(TIMEOUT),
        ]);
        session = null;
        secondSession = null;

        const stored = JSON.parse(
          readFileSync(join(home, ".reirin", "settings.json"), "utf8"),
        );
        expect(
          stored.workspaces[workspaceRoot].additional_directories,
        ).toEqual([...savedRoots.slice(1), addedRoot]);
        expect(readFileSync(stderrAPath, "utf8")).toBe("");
        expect(readFileSync(stderrBPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace add rejects effective capacity without changing settings",
    async () => {
      const root = shortTempRoot("reirin-workspace-capacity-");
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const added = join(root, "added");
        const launch = join(root, "launch");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(added);
        mkdirSync(launch);
        const workspaceRoot = realpathSync(workspace);
        const addedRoot = realpathSync(added);
        const launchRoot = realpathSync(launch);
        const savedRoots = Array.from({ length: 15 }, (_, index) => {
          const path = join(root, `saved-${index}`);
          mkdirSync(path);
          return realpathSync(path);
        });
        const settingsPath = join(home, ".reirin", "settings.json");
        const originalSettings =
          JSON.stringify(withProvider({
            notifications: { turn_end: false, attention_required: false, max: false },
            telemetry: { enabled: false },
            workspaces: {
              [workspaceRoot]: {
                additional_directories: savedRoots,
              },
            },
          })) + "\n";
        writeFileSync(settingsPath, originalSettings, { mode: 0o600 });
        writeFileSync(join(home, ".reirin", "sessions"), "blocked\n", {
          mode: 0o600,
        });

        session = await TmuxSession.create({
          cmd: `${REIRIN_BIN} --add-dir ${launchRoot}`,
          cwd: workspaceRoot,
          env: providerEnv(home),
          stderrPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        await session.sendText(`/workspace add ${addedRoot}`);
        await session.waitForText(
          "Workspace settings were not changed: additional directory limit reached",
          TIMEOUT,
        );
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        expect(readFileSync(settingsPath, "utf8")).toBe(originalSettings);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );

  for (const change of ["disappears", "retargets"] as const) {
    serialTest(
      `workspace removal persists after an observed source ${change}`,
      async () => {
        const root = shortTempRoot("reirin-workspace-source-change-");
        try {
          const home = join(root, "home");
          const workspace = join(root, "workspace");
          const first = join(root, "first");
          const second = join(root, "second");
          const savedLink = join(root, "saved-link");
          const stderrPath = join(root, "stderr.log");
          mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
          mkdirSync(workspace);
          mkdirSync(first);
          mkdirSync(second);
          symlinkSync(first, savedLink, "dir");
          const workspaceRoot = realpathSync(workspace);
          const firstRoot = realpathSync(first);
          const settingsPath = join(home, ".reirin", "settings.json");
          writeFileSync(
            settingsPath,
            JSON.stringify(withProvider({
              workspaces: {
                [workspaceRoot]: { additional_directories: [savedLink] },
              },
            })) + "\n",
            { mode: 0o600 },
          );

          session = await TmuxSession.create({
            cwd: workspaceRoot,
            env: providerEnv(home),
            stderrPath,
          });
          await session.waitForText("Type a request below", TIMEOUT);
          rmSync(savedLink);
          if (change === "retargets") symlinkSync(second, savedLink, "dir");
          await session.sendText(`/workspace remove ${change === "retargets" ? firstRoot : savedLink}`);
          await session.waitForText(/Additional directories +none/, TIMEOUT);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          session = null;

          const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
          expect(
            stored.workspaces?.[workspaceRoot]?.additional_directories,
          ).toBeUndefined();
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          rmSync(root, { recursive: true, force: true });
        }
      },
      45_000,
    );
  }

  serialTest(
    "workspace removal consumes a concurrent exact canonical replacement",
    async () => {
      const root = shortTempRoot("reirin-workspace-target-replaced-");
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const target = join(root, "target");
        const unseenBefore = join(root, "unseen-before");
        const unseenAfter = join(root, "unseen-after");
        const targetLink = join(root, "target-link");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(target);
        mkdirSync(unseenBefore);
        mkdirSync(unseenAfter);
        symlinkSync(target, targetLink, "dir");
        const workspaceRoot = realpathSync(workspace);
        const targetRoot = realpathSync(target);
        const unseenBeforeRoot = realpathSync(unseenBefore);
        const unseenAfterRoot = realpathSync(unseenAfter);
        const settingsPath = join(home, ".reirin", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify(withProvider({
            workspaces: {
              [workspaceRoot]: { additional_directories: [targetLink] },
            },
          })) + "\n",
          { mode: 0o600 },
        );

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: providerEnv(home),
          stderrPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        writeFileSync(
          settingsPath,
          JSON.stringify(withProvider({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [
                  unseenBeforeRoot,
                  targetRoot,
                  unseenAfterRoot,
                ],
              },
            },
          })) + "\n",
          { mode: 0o600 },
        );

        await session.sendText(`/workspace remove ${targetRoot}`);
        await session.waitForText(/This session +changed/, TIMEOUT);
        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          unseenBeforeRoot,
          unseenAfterRoot,
        ]);

        await session.sendText("/new");
        await session.waitForPane(
          (pane) => hasEmptyComposer(pane) && !pane.includes(targetRoot),
          TIMEOUT,
        );
        await session.sendText("/workspace list");
        await session.waitForText(unseenBeforeRoot, TIMEOUT);
        await session.waitForText(unseenAfterRoot, TIMEOUT);
        const pane = await session.capturePaneGrid();
        expect(pane).not.toContain(targetRoot);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );

  serialTest(
    "workspace removal prefers a concurrent canonical survivor before restart",
    async () => {
      const root = shortTempRoot("reirin-workspace-survivor-moves-");
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const removed = join(root, "removed");
        const survivor = join(root, "survivor");
        const retarget = join(root, "retarget");
        const unseenBefore = join(root, "unseen-before");
        const unseenAfter = join(root, "unseen-after");
        const removedLink = join(root, "removed-link");
        const survivorLinkA = join(root, "survivor-link-a");
        const survivorLinkB = join(root, "survivor-link-b");
        const stderrAPath = join(root, "stderr-a.log");
        const stderrBPath = join(root, "stderr-b.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(removed);
        mkdirSync(survivor);
        mkdirSync(retarget);
        mkdirSync(unseenBefore);
        mkdirSync(unseenAfter);
        symlinkSync(removed, removedLink, "dir");
        symlinkSync(survivor, survivorLinkA, "dir");
        symlinkSync(survivor, survivorLinkB, "dir");
        const workspaceRoot = realpathSync(workspace);
        const removedRoot = realpathSync(removed);
        const survivorRoot = realpathSync(survivor);
        const retargetRoot = realpathSync(retarget);
        const unseenBeforeRoot = realpathSync(unseenBefore);
        const unseenAfterRoot = realpathSync(unseenAfter);
        const settingsPath = join(home, ".reirin", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify(withProvider({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [removedLink, survivorLinkA, survivorLinkB],
              },
            },
          })) + "\n",
          { mode: 0o600 },
        );
        const env = providerEnv(home);

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrAPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        writeFileSync(
          settingsPath,
          JSON.stringify(withProvider({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [
                  unseenBeforeRoot,
                  removedLink,
                  survivorLinkA,
                  survivorRoot,
                  survivorLinkB,
                  unseenAfterRoot,
                ],
              },
            },
          })) + "\n",
          { mode: 0o600 },
        );
        rmSync(survivorLinkA);
        rmSync(survivorLinkB);
        symlinkSync(retarget, survivorLinkA, "dir");
        symlinkSync(retarget, survivorLinkB, "dir");
        await session.sendText(`/workspace remove ${removedRoot}`);
        await session.waitForText(/This session +changed/, TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          unseenBeforeRoot,
          survivorRoot,
          unseenAfterRoot,
        ]);
        rmSync(survivorLinkA);
        rmSync(survivorLinkB);

        secondSession = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrBPath,
        });
        await secondSession.waitForText("Type a request below", TIMEOUT);
        await secondSession.sendText("/workspace list");
        await secondSession.waitForText(unseenBeforeRoot, TIMEOUT);
        await secondSession.waitForText(survivorRoot, TIMEOUT);
        await secondSession.waitForText(unseenAfterRoot, TIMEOUT);
        const pane = await secondSession.capturePaneGrid();
        expect(pane).not.toContain(retargetRoot);
        await secondSession.sendText("/quit");
        await secondSession.waitForSessionEnd(TIMEOUT);
        secondSession = null;

        expect(readFileSync(stderrAPath, "utf8")).toBe("");
        expect(readFileSync(stderrBPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace removal uses observed identity and preserves an unseen source",
    async () => {
      const root = shortTempRoot("reirin-workspace-source-retarget-");
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const first = join(root, "first");
        const second = join(root, "second");
        const savedLink = join(root, "saved-link");
        const unseenLink = join(root, "unseen-link");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(first);
        mkdirSync(second);
        symlinkSync(first, savedLink, "dir");
        const workspaceRoot = realpathSync(workspace);
        const firstRoot = realpathSync(first);
        const settingsPath = join(home, ".reirin", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify(withProvider({
            workspaces: {
              [workspaceRoot]: { additional_directories: [savedLink] },
            },
          })) + "\n",
          { mode: 0o600 },
        );

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: providerEnv(home),
          stderrPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);

        symlinkSync(first, unseenLink, "dir");
        writeFileSync(
          settingsPath,
          JSON.stringify(withProvider({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [savedLink, unseenLink],
              },
            },
          })) + "\n",
          { mode: 0o600 },
        );
        rmSync(savedLink);
        symlinkSync(second, savedLink, "dir");

        await session.sendText(`/workspace remove ${savedLink}`);
        await session.waitForText(firstRoot, TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          unseenLink,
        ]);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );

  serialTest(
    "workspace add canonicalizes observed aliases before restart",
    async () => {
      const root = shortTempRoot("reirin-workspace-source-restart-");
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const first = join(root, "first");
        const second = join(root, "second");
        const added = join(root, "added");
        const savedLink = join(root, "saved-link");
        const stderrAPath = join(root, "stderr-a.log");
        const stderrBPath = join(root, "stderr-b.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(first);
        mkdirSync(second);
        mkdirSync(added);
        symlinkSync(first, savedLink, "dir");
        const workspaceRoot = realpathSync(workspace);
        const firstRoot = realpathSync(first);
        const secondRoot = realpathSync(second);
        const addedRoot = realpathSync(added);
        const settingsPath = join(home, ".reirin", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify(withProvider({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [savedLink, firstRoot],
              },
            },
          })) + "\n",
          { mode: 0o600 },
        );
        const env = providerEnv(home);

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrAPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        rmSync(savedLink);
        symlinkSync(second, savedLink, "dir");
        await session.sendText(`/workspace add ${addedRoot}`);
        await session.waitForText(addedRoot, TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          firstRoot,
          addedRoot,
        ]);
        rmSync(savedLink);

        secondSession = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrBPath,
        });
        await secondSession.waitForText("Type a request below", TIMEOUT);
        await secondSession.sendText("/workspace list");
        await secondSession.waitForText(firstRoot, TIMEOUT);
        await secondSession.waitForText(addedRoot, TIMEOUT);
        const pane = await secondSession.capturePaneGrid();
        expect(pane).not.toContain(secondRoot);
        await secondSession.sendText("/quit");
        await secondSession.waitForSessionEnd(TIMEOUT);
        secondSession = null;

        expect(readFileSync(stderrAPath, "utf8")).toBe("");
        expect(readFileSync(stderrBPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace slash mutations persist across restart and remove cleanly",
    async () => {
      const root = shortTempRoot("reirin-workspace-slash-persistence-");
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const shared = join(root, "shared project");
        const stderrAPath = join(root, "stderr-a.log");
        const stderrBPath = join(root, "stderr-b.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(shared);
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        writeFileSync(join(home, ".reirin", "settings.json"), JSON.stringify(withProvider()), { mode: 0o600 });
        const env = providerEnv(home);

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrAPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        await session.sendText(`/workspace add ${sharedRoot}`);
        await session.waitForPane(
          (pane) =>
            pane.replace(/\s+/g, "").includes(
              "SavedsettingschangedThissessionchanged",
            ),
          TIMEOUT,
        );
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(
          readFileSync(join(home, ".reirin", "settings.json"), "utf8"),
        );
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          sharedRoot,
        ]);

        secondSession = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrBPath,
        });
        await secondSession.waitForText("Type a request below", TIMEOUT);
        await secondSession.sendText("/workspace list");
        await secondSession.waitForText(sharedRoot, TIMEOUT);
        await secondSession.waitForPane(
          // The tags may wrap onto their own row after a long directory name.
          (pane) => /saved\s+active/.test(pane),
          TIMEOUT,
        );
        await secondSession.sendText(`/workspace remove ${sharedRoot}`);
        await secondSession.waitForText(/Additional directories +none/, TIMEOUT);
        await secondSession.sendText("/quit");
        await secondSession.waitForSessionEnd(TIMEOUT);
        secondSession = null;

        const cleared = JSON.parse(
          readFileSync(join(home, ".reirin", "settings.json"), "utf8"),
        );
        expect(cleared.workspaces?.[workspaceRoot]?.additional_directories).toBeUndefined();
        expect(readFileSync(stderrAPath, "utf8")).toBe("");
        expect(readFileSync(stderrBPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace list marks a directory deleted during the session unavailable",
    async () => {
      const root = shortTempRoot("reirin-workspace-live-availability-");
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const shared = join(root, "shared");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(shared);
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        writeFileSync(join(home, ".reirin", "settings.json"), JSON.stringify(withProvider()), { mode: 0o600 });
        const env = providerEnv(home);

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        await session.sendText(`/workspace add ${sharedRoot}`);
        await session.waitForPane(
          (pane) =>
            pane.replace(/\s+/g, "").includes(
              `${sharedRoot}savedactive`.replace(/\s+/g, ""),
            ),
          TIMEOUT,
        );

        rmSync(sharedRoot, { recursive: true });
        await session.sendText("/workspace list");
        await session.waitForPane(
          (pane) =>
            pane.replace(/\s+/g, "").includes(
              `${sharedRoot}savedunavailable`.replace(/\s+/g, ""),
            ),
          TIMEOUT,
        );
        const scrollback = await session.captureFullScrollback();
        expect(scrollback.replace(/\s+/g, "")).toContain(
          `${sharedRoot}savedunavailable`.replace(/\s+/g, ""),
        );

        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace list restores canonical access through a new symlinked ancestor",
    async () => {
      const root = shortTempRoot("reirin-workspace-restored-canonical-");
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const realParent = join(root, "real-parent");
        const shared = join(realParent, "shared");
        const parentLink = join(root, "parent-link");
        const source = join(parentLink, "shared");
        const stderrPath = join(root, "stderr.log");
        const fixture = "RESTORED_CANONICAL_ROOT_FIXTURE";
        const instructionSentinel = "RESTORED_ROOT_AGENTS_MUST_NOT_LOAD";
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(shared, { recursive: true });
        writeFileSync(join(shared, "fixture.txt"), `${fixture}\n`);
        writeFileSync(join(shared, "AGENTS.md"), `${instructionSentinel}\n`);
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        const gateway = startFakeProvider([
          fakeProviderToolCall("restored-root-read", "read_file", {
            path: join(source, "fixture.txt"),
            line_count: 10,
          }),
          fakeProviderFinalText("RESTORED_CANONICAL_ROOT_COMPLETE"),
        ]);
        writeFileSync(
          join(home, ".reirin", "settings.json"),
          JSON.stringify({
            ...fakeProviderSettings(gateway),
            sandbox: "none",
            permission_mode: "auto",
            permission: {},
            workspaces: {
              [workspaceRoot]: { additional_directories: [source] },
            },
          }),
        );
        try {
          session = await TmuxSession.create({
            cwd: workspaceRoot,
            env: providerEnv(home),
            stderrPath,
          });
          await session.waitForText("Type a request below", TIMEOUT);

          symlinkSync(realParent, parentLink, "dir");
          await session.sendText("/workspace list");
          await session.waitForPane(
            (pane) =>
              pane.replace(/\s+/g, "").includes(
                `${sharedRoot}savedactive`.replace(/\s+/g, ""),
              ),
            TIMEOUT,
          );

          await session.sendText("Read the restored workspace fixture once.");
          await session.waitForText("RESTORED_CANONICAL_ROOT_COMPLETE", TIMEOUT);
          expect(gateway.requests).toHaveLength(2);
          for (const request of gateway.requests) {
            expect(request.body).not.toContain(instructionSentinel);
            expect(request.body).not.toContain("target outside workspace");
            expect(request.body).not.toContain("Not executed");
          }
          expect(gateway.requests[1]!.body).toContain(fixture);
          expect(readFileSync(stderrPath, "utf8")).toBe("");
          expect(session.isAlive()).toBe(true);
          expect(session.isPaneAlive()).toBe(true);

          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          session = null;
        } finally {
          gateway.stop();
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace slash removal explains launch restoration and uses friendly errors",
    async () => {
      const root = shortTempRoot("reirin-workspace-launch-removal-");
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const shared = join(root, "shared");
        const unknown = join(root, "unknown");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(shared);
        mkdirSync(unknown);
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        const unknownRoot = realpathSync(unknown);
        writeFileSync(join(home, ".reirin", "settings.json"), JSON.stringify(withProvider()), { mode: 0o600 });
        const env = providerEnv(home);

        session = await TmuxSession.create({
          cmd: `${REIRIN_BIN} --add-dir ${sharedRoot}`,
          cwd: workspaceRoot,
          env,
          stderrPath,
        });
        await session.waitForText("Type a request below", TIMEOUT);
        await session.sendText(`/workspace remove ${unknownRoot}`);
        await session.waitForText(
          "Workspace update rejected: directory is not configured as an additional workspace",
          TIMEOUT,
        );
        await session.sendText(`/workspace remove ${workspaceRoot}`);
        await session.waitForText(
          "the primary workspace cannot be added or removed",
          TIMEOUT,
        );
        let pane = await session.capturePaneGrid();
        expect(pane).not.toContain("PrimaryDirectory");

        await session.sendText(`/workspace remove ${sharedRoot}`);
        await session.waitForPane(
          (pane) =>
            pane.replaceAll("\n", "").includes("repeating --add-dir restores removed access"),
          TIMEOUT,
        );
        await session.waitForText(/Warning +repeating --add-dir restores removed access/, TIMEOUT);
        await session.waitForText(/Additional directories +none/, TIMEOUT);
        pane = await session.capturePaneGrid();
        expect(pane).not.toContain("PrimaryDirectory");

        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const settingsPath = join(home, ".reirin", "settings.json");
        if (statSync(settingsPath, { throwIfNoEntry: false })) {
          const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
          expect(
            stored.workspaces?.[workspaceRoot]?.additional_directories,
          ).toBeUndefined();
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );
});
