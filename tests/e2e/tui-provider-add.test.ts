import { describe, expect, test } from "bun:test";
import { existsSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { completion, createConfiguredProviderFixture } from "./fixtures/chat-completions";
import { paneTextUnwrapped, PROGRESS_PLANNER_MARKER, PROMPT_COMPLETION_MARKER, TITLE_GENERATION_MARKER, TmuxSession, tmuxAvailable, writeTestConfig } from "./tmux-helpers";

const TIMEOUT = 15_000;
const serialTest = test.skipIf(!tmuxAvailable()).serial;
const ADD_LABEL = "Add provider…";
const CANCELLED = "Provider addition cancelled. Settings are unchanged.";
const EXISTING_KEY = "own-provider-token";
// Typed directly into the masked API key step; must never appear on screen.
const DIRECT_KEY = "sk-wizard-direct-key-9f3a";
const KEY_HINT = "key ••••9f3a";
const DISCOVERED_MODEL = "wizard-discovered-model";
type Fixture = ReturnType<typeof createConfiguredProviderFixture>;
type Auth = "none" | "bearer" | "x-api-key";

function settingsBytes(f: Fixture): string {
  return readFileSync(f.settingsPath, "utf8");
}

function catalogRequest(authorization: string | null = null) {
  return { path: "/v1/models", authorization, body: null };
}

function catalogRequests(f: Fixture): Fixture["requests"] {
  return f.requests.filter(request => request.path === "/v1/models");
}

/** Conversation requests, excluding the progress planner, title, and draft completion side calls on the same connection. */
function agentTurnRequests(f: Fixture): Fixture["requests"] {
  return f.requests.filter(request => {
    if (request.path !== "/v1/chat/completions") return false;
    const body = JSON.stringify(request.body);
    return !body.includes(PROGRESS_PLANNER_MARKER) && !body.includes(TITLE_GENERATION_MARKER) && !body.includes(PROMPT_COMPLETION_MARKER);
  });
}

function expectOnlyStartupRequest(f: Fixture): void {
  // Interactive startup warms the active provider's picker catalog and, since
  // `/model` lists every configured provider (CHANGELOG: "`/model` now lists the
  // models of every configured provider"), each other provider's catalog with
  // that provider's own credential. The two loads run on separate threads, so
  // their order is not fixed. No wizard stage before confirmation adds a
  // request. The test checks complete logs, including both startup requests.
  const byAuthorization = (a: Fixture["requests"][number], b: Fixture["requests"][number]) =>
    (a.authorization ?? "").localeCompare(b.authorization ?? "");
  expect([...f.requests].sort(byAuthorization)).toEqual(
    [catalogRequest(), catalogRequest(`Bearer ${EXISTING_KEY}`)].sort(byAuthorization),
  );
}

async function withWizard(
  run: (s: TmuxSession, f: Fixture, original: string) => Promise<void>,
  options: { emptyProviders?: boolean } = {},
): Promise<void> {
  const f = createConfiguredProviderFixture(body => completion(body.model, `provider reply ${body.model}`), [DISCOVERED_MODEL]);
  const stderrPath = join(f.home, "provider-add.stderr");
  let session: TmuxSession | undefined;
  try {
    // Exercise lossless add-only persistence, including unknown nested settings.
    writeFileSync(f.settingsPath, JSON.stringify(options.emptyProviders ? {} : {
      ...f.settings,
      model: "local/local-model",
      search_model: "remote/search-model",
      vision_model: "local/vision-model",
      effort: "low",
      workspaces: { [f.workspace]: { future_workspace: { keep: true } } },
      future_global: { keep: [1, "two"] },
    }, null, 2) + "\n");
    writeTestConfig(f.home, { disable_keychain: true, skip_onboarding: true, no_update_check: true,
      models_dev_url: f.settings.providers.local.base_url.replace(/\/v1$/, "/models-dev") });
    const original = settingsBytes(f);
    session = await TmuxSession.create({
      cwd: f.workspace,
      env: f.env,
      prepareHome: false, // These tests compare exact settings bytes, including the empty profile.
      width: 120,
      height: 40,
      stderrPath,
      isolated: true,
    });
    try {
      await session.waitForStableComposer(TIMEOUT);
    } catch (error) {
      throw new Error(`Provider wizard startup failed; pane=${JSON.stringify(session.paneStatus())}; stderr=${JSON.stringify(readFileSync(stderrPath, "utf8"))}`, { cause: error });
    }
    expect(settingsBytes(f)).toBe(original);
    if (options.emptyProviders) {
      expect(f.requests).toEqual([]);
    } else {
      const deadline = Date.now() + TIMEOUT;
      while (f.requests.length < 2 && Date.now() < deadline) await Bun.sleep(25);
      expectOnlyStartupRequest(f);
    }
    await run(session, f, original);
    expect(session.isPaneAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    await session.waitForSessionEnd(TIMEOUT);
    expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    await session?.kill();
    f.close();
  }
}

async function step(
  s: TmuxSession,
  f: Fixture,
  title: string,
  unchanged: string,
  expectedRequests?: Fixture["requests"],
): Promise<string> {
  const pane = await s.waitForPane(current =>
    current.split("\n").some(row => paneTextUnwrapped(row) === `Add provider ${title}`),
    TIMEOUT,
  );
  expect(s.isPaneAlive()).toBe(true);
  expect(settingsBytes(f)).toBe(unchanged);
  if (expectedRequests === undefined) expectOnlyStartupRequest(f);
  else expect(f.requests).toEqual(expectedRequests);
  return pane;
}

async function openWizard(s: TmuxSession, f: Fixture, unchanged: string): Promise<void> {
  // The full visible label contains a space; it must select the picker action,
  // not dispatch a provider command or send a model prompt.
  await s.sendText(`/provider ${ADD_LABEL}`);
  await step(s, f, "Name", unchanged);
}

function expectSummary(pane: string, f: Fixture, id: string, auth: Auth, protocol = "openai-chat-completions"): void {
  const credential = auth === "none" ? "" : KEY_HINT;
  const text = paneTextUnwrapped(pane);
  // Each field is one `label  value` row; spacing aligns the values, so match
  // label and value with any run of spaces between them.
  for (const [label, value] of [
    ["name", id],
    ["protocol", protocol],
    ["base URL", protocol === "anthropic-messages" ? f.settings.providers.local.base_url.slice(0, -3) : f.settings.providers.local.base_url],
    ["auth", `${auth}${credential ? ` ${credential}` : ""}`],
  ]) expect(text).toContain(`${label} ${value}`);
  for (const choice of ["Save provider", "Back", "Cancel"]) expect(text).toContain(choice);
  expect(pane).not.toContain(EXISTING_KEY);
  expect(pane).not.toContain(DIRECT_KEY);
}

async function fillDraft(s: TmuxSession, f: Fixture, id: string, auth: "none" | "bearer", expectedRequests?: Fixture["requests"]): Promise<void> {
  const unchanged = settingsBytes(f);
  await s.sendText(`/provider ${ADD_LABEL}`);
  await step(s, f, "Name", unchanged, expectedRequests);
  await s.sendText(id);
  await step(s, f, "Protocol", unchanged, expectedRequests);
  await s.sendKeys("Enter");
  await step(s, f, "Base URL", unchanged, expectedRequests);
  await s.sendText(f.settings.providers.local.base_url);
  await step(s, f, "Authentication", unchanged, expectedRequests);
  if (auth === "none") await s.sendKeys("Down Down");
  await s.sendKeys("Enter");
  if (auth === "bearer") {
    await step(s, f, "API key", unchanged, expectedRequests);
    await s.sendLiteral(DIRECT_KEY);
    // The key renders as one bullet per character, never as its bytes.
    const masked = await s.waitForText("•".repeat(DIRECT_KEY.length), TIMEOUT);
    expect(masked).not.toContain(DIRECT_KEY);
    await s.sendKeys("Enter");
  }
  expectSummary(await step(s, f, "Confirm", unchanged, expectedRequests), f, id, auth);
}

async function saveDraft(s: TmuxSession, f: Fixture, id: string, authorization: string | null): Promise<void> {
  const previousRequests = f.requests.slice();
  await s.sendKeys("Enter");
  await s.waitForText(`Added provider ${id}. Default model: ${DISCOVERED_MODEL}.`, TIMEOUT);
  await s.waitForStableComposer(TIMEOUT);
  expect(f.requests).toEqual([...previousRequests, catalogRequest(authorization)]);
  // Check the live selection, not just the persisted preference.
  await s.sendText("/provider local");
  await s.waitForText("Already using local.", TIMEOUT);
  await s.waitForStableComposer(TIMEOUT);
}

async function cancelDraft(s: TmuxSession, f: Fixture, original: string, keys = "Escape"): Promise<void> {
  await s.sendKeys(keys);
  await s.waitForPane(pane => paneTextUnwrapped(pane).includes(CANCELLED) && !paneTextUnwrapped(pane).includes("Add provider "), TIMEOUT);
  await s.waitForStableComposer(TIMEOUT);
  expect(settingsBytes(f)).toBe(original);
  expectOnlyStartupRequest(f);
  expect(s.isPaneAlive()).toBe(true);
}

async function replaceInput(s: TmuxSession, previous: string, next: string): Promise<void> {
  // ASCII fixtures make a backspace per character an unambiguous edit of the
  // retained rejected draft, independent of composer-only line shortcuts.
  await s.sendKeys(Array(previous.length).fill("BSpace").join(" "));
  await s.sendText(next);
}

describe("visual provider addition", () => {
  serialTest("adds anonymous and bearer connections without switching, then uses both in the same shell", async () => {
    await withWizard(async (s, f, originalBytes) => {
      await s.sendLiteral("/provider ");
      const picker = await s.waitForText(ADD_LABEL, TIMEOUT);
      expect(picker).toContain("local");
      expect(picker).toContain("remote");
      expect(picker.lastIndexOf(ADD_LABEL)).toBeGreaterThan(picker.lastIndexOf("remote"));
      await s.sendKeys("C-u");

      const original = JSON.parse(originalBytes);
      const base_url = f.settings.providers.local.base_url;
      const anonymous = {
        protocol: "openai-chat-completions", base_url, auth: { type: "none" },
        model_metadata: { [DISCOVERED_MODEL]: {} },
      };
      const bearer = {
        protocol: "openai-chat-completions", base_url, auth: { type: "bearer" },
        model_metadata: { [DISCOVERED_MODEL]: {} },
      };
      await fillDraft(s, f, "second-local", "none");
      await saveDraft(s, f, "second-local", null);
      expect(JSON.parse(settingsBytes(f))).toEqual({
        ...original,
        models: { ...original.models, "second-local": DISCOVERED_MODEL },
        providers: { ...original.providers, "second-local": anonymous },
      });
      await fillDraft(s, f, "second-remote", "bearer", f.requests.slice());
      await saveDraft(s, f, "second-remote", `Bearer ${DIRECT_KEY}`);
      expect(JSON.parse(settingsBytes(f))).toEqual({
        ...original,
        models: { ...original.models, "second-local": DISCOVERED_MODEL, "second-remote": DISCOVERED_MODEL },
        providers: { ...original.providers, "second-local": anonymous, "second-remote": bearer },
      });
      expect(settingsBytes(f)).not.toContain(EXISTING_KEY);
      expect(settingsBytes(f)).not.toContain(DIRECT_KEY);
      expect(statSync(join(f.home, ".reirin", "credentials.json")).mode & 0o777).toBe(0o600);
      expect(JSON.parse(readFileSync(join(f.home, ".reirin", "credentials.json"), "utf8"))).toEqual({
        providers: { remote: { api_key: EXISTING_KEY }, "second-remote": { api_key: DIRECT_KEY } },
      });

      for (const [index, connection] of [
        { id: "second-local", model: DISCOVERED_MODEL, authorization: null },
        { id: "second-remote", model: DISCOVERED_MODEL, authorization: `Bearer ${DIRECT_KEY}` },
      ].entries()) {
        await s.sendText(`/provider ${connection.id}`);
        await s.waitForText(`Switched to ${connection.id} with ${connection.model}.`, TIMEOUT);
        await s.waitForStableComposer(TIMEOUT);
        // Switching refreshes /models using that connection's auth.
        expect(catalogRequests(f)).toHaveLength(5 + index);
        expect(catalogRequests(f).at(-1)).toEqual(catalogRequest(connection.authorization));
        expect(agentTurnRequests(f)).toHaveLength(index);
        await s.sendText(`Reply from ${connection.id}`);
        await s.waitForText(`provider reply ${connection.model}`, TIMEOUT);
        await s.waitForStableComposer(TIMEOUT);
        expect(catalogRequests(f)).toHaveLength(5 + index);
        expect(agentTurnRequests(f)).toHaveLength(index + 1);
        expect(f.requests.every(request => request.path === "/v1/models" || request.path === "/v1/chat/completions")).toBe(true);
        const request = agentTurnRequests(f).at(-1)!;
        expect(request).toMatchObject({
          path: "/v1/chat/completions",
          authorization: connection.authorization,
          body: { model: connection.model },
        });
        expect(request.body.messages.some((message: any) =>
          message.role === "user" && JSON.stringify(message.content).includes(`Reply from ${connection.id}`),
        )).toBe(true);
      }
      const scrollback = await s.captureFullScrollback();
      expect(scrollback).not.toContain(EXISTING_KEY);
      expect(scrollback).not.toContain(DIRECT_KEY);
    });
  }, 90_000);

  serialTest("Escape discards partial and confirmed drafts, and Cancel also preserves exact settings bytes", async () => {
    await withWizard(async (s, f, original) => {
      const credentialsPath = join(f.home, ".reirin", "credentials.json");
      const originalCredentials = readFileSync(credentialsPath, "utf8");
      await openWizard(s, f, original);
      await s.sendLiteral("unfinished-name");
      await s.waitForText("unfinished-name", TIMEOUT);
      await cancelDraft(s, f, original);

      await fillDraft(s, f, "cancel-at-confirm", "bearer");
      await cancelDraft(s, f, original);
      // Cancelling after the key step preserves the existing credential store.
      expect(readFileSync(credentialsPath, "utf8")).toBe(originalCredentials);
      expect(await s.captureFullScrollback()).not.toContain(DIRECT_KEY);

      await fillDraft(s, f, "cancel-choice", "none");
      await cancelDraft(s, f, original, "Down Down Enter");
      expect(readFileSync(credentialsPath, "utf8")).toBe(originalCredentials);
      await s.sendText("/provider local");
      await s.waitForText("Already using local.", TIMEOUT);
      await s.waitForStableComposer(TIMEOUT);
      expect(settingsBytes(f)).toBe(original);
      expectOnlyStartupRequest(f);
    });
  }, 60_000);

  serialTest("invalid fields remain editable without saving; Back and resize preserve the draft", async () => {
    await withWizard(async (s, f, original) => {
      await openWizard(s, f, original);
      await s.sendText("bad/name");
      await s.waitForText("Use a name that starts with a letter", TIMEOUT);
      expect(await step(s, f, "Name", original)).toContain("bad/name");
      await replaceInput(s, "bad/name", "local");
      await s.waitForText("A provider named that already exists", TIMEOUT);
      expect(await step(s, f, "Name", original)).toContain("local");
      await replaceInput(s, "local", "corrected-provider");
      await step(s, f, "Protocol", original);
      await s.sendKeys("Down Enter"); // openai-responses
      await step(s, f, "Base URL", original);
      await s.sendKeys("Up Enter"); // Back above the selected freeform slot
      await step(s, f, "Protocol", original);
      await s.sendKeys("Down Down Enter"); // anthropic-messages
      await step(s, f, "Base URL", original);
      await s.sendText("not-a-url");
      await s.waitForText("Enter the API prefix as an http(s):// URL", TIMEOUT);
      expect(await step(s, f, "Base URL", original)).toContain("not-a-url");
      const insecure = "http://example.test/v1";
      await replaceInput(s, "not-a-url", insecure);
      await s.waitForText("Plain http:// works only for localhost", TIMEOUT);
      expect(await step(s, f, "Base URL", original)).toContain(insecure);
      await replaceInput(s, insecure, f.settings.providers.local.base_url);
      await step(s, f, "Authentication", original);
      await s.sendKeys("Down Enter"); // x-api-key
      await step(s, f, "API key", original);
      await s.sendKeys("Enter"); // blank key is rejected
      await s.waitForText("Enter the API key.", TIMEOUT);
      await step(s, f, "API key", original);
      // A leading dollar sign is part of the literal credential, not an env reference.
      const literalKey = `$${DIRECT_KEY}`;
      await s.sendLiteral(literalKey);
      const masked = await s.waitForText("•".repeat(literalKey.length), TIMEOUT);
      expect(masked).not.toContain(literalKey);
      await s.sendKeys("Enter");
      expectSummary(await step(s, f, "Confirm", original), f, "corrected-provider", "x-api-key", "anthropic-messages");

      await s.resizeWindow(100, 30);
      expectSummary(await step(s, f, "Confirm", original), f, "corrected-provider", "x-api-key", "anthropic-messages");
      await s.sendKeys("Down Enter"); // Back clears the API key.
      await step(s, f, "API key", original);
      await s.sendText(literalKey);
      expectSummary(await step(s, f, "Confirm", original), f, "corrected-provider", "x-api-key", "anthropic-messages");
      await s.resizeWindow(120, 40);
      expectSummary(await step(s, f, "Confirm", original), f, "corrected-provider", "x-api-key", "anthropic-messages");
      await cancelDraft(s, f, original);
    });
  }, 60_000);

  serialTest("bootstraps an empty provider registry through the picker and uses the first connection", async () => {
    await withWizard(async (s, f, original) => {
      const emptyStep = (title: string) => step(s, f, title, original, []);
      expect(JSON.parse(original)).toEqual({});
      // Without a model there is nothing to save yet: no warning, no session.
      expect(await s.captureFullScrollback()).not.toContain("session creation failed");
      const sessionsDir = join(f.home, ".reirin", "sessions");
      expect(existsSync(sessionsDir) ? readdirSync(sessionsDir) : []).toEqual([]);
      await s.sendLiteral("/provider ");
      await s.waitForText(ADD_LABEL, TIMEOUT);
      expect(settingsBytes(f)).toBe(original);
      expect(f.requests).toEqual([]);
      // With zero configured entries, Enter selects the sole visible action.
      // Do not type its label or bypass the actual picker selection.
      await s.sendKeys("Enter");
      await emptyStep("Name");
      await s.sendText("first-provider");
      await emptyStep("Protocol");
      await s.sendKeys("Enter");
      await emptyStep("Base URL");
      await s.sendText(f.settings.providers.local.base_url);
      await emptyStep("Authentication");
      await s.sendKeys("Down Down Enter"); // none
      expectSummary(await emptyStep("Confirm"), f, "first-provider", "none");
      await s.sendKeys("Enter");
      await s.waitForText(`Added provider first-provider. Default model: ${DISCOVERED_MODEL}.`, TIMEOUT);
      await s.waitForStableComposer(TIMEOUT);
      expect(JSON.parse(settingsBytes(f))).toEqual({
        models: { "first-provider": DISCOVERED_MODEL },
        providers: {
          "first-provider": {
            protocol: "openai-chat-completions",
            base_url: f.settings.providers.local.base_url,
            auth: { type: "none" },
            model_metadata: { [DISCOVERED_MODEL]: {} },
          },
        },
      });
      expect(f.requests).toEqual([catalogRequest()]);

      await s.sendText("/provider first-provider");
      await s.waitForText(`Switched to first-provider with ${DISCOVERED_MODEL}.`, TIMEOUT);
      await s.waitForStableComposer(TIMEOUT);
      expect(f.requests).toEqual([catalogRequest(), catalogRequest()]);
      await s.sendText("Reply from the first provider");
      await s.waitForText(`provider reply ${DISCOVERED_MODEL}`, TIMEOUT);
      await s.waitForStableComposer(TIMEOUT);
      // Selecting the first model made the fresh session durable.
      const sessionIds = readdirSync(sessionsDir);
      expect(sessionIds).toHaveLength(1);
      const saved = readFileSync(join(sessionsDir, sessionIds[0], "events.jsonl"), "utf8");
      expect(saved).toContain("Reply from the first provider");
      expect(saved).toContain(`provider reply ${DISCOVERED_MODEL}`);
      // Side calls (progress planner, title) share the connection; count the turn itself.
      expect(catalogRequests(f)).toEqual([catalogRequest(), catalogRequest()]);
      const turns = agentTurnRequests(f);
      expect(turns).toHaveLength(1);
      expect(f.requests.every(request => request.path === "/v1/models" || request.path === "/v1/chat/completions")).toBe(true);
      expect(turns[0]).toMatchObject({
        path: "/v1/chat/completions",
        authorization: null,
        body: { model: DISCOVERED_MODEL },
      });
      expect(turns[0].body.messages.some((message: any) =>
        message.role === "user" && JSON.stringify(message.content).includes("Reply from the first provider"),
      )).toBe(true);
    }, { emptyProviders: true });
  }, 60_000);
});
