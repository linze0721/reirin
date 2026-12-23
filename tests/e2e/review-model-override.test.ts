import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runReirin, writeTestCredentials } from "../evals/eval-helpers";
import {
  type ChatCompletionsRequest,
  chatContentText,
  FAKE_PROVIDER_ID,
  FAKE_PROVIDER_KEY,
  FAKE_PROVIDER_MODEL,
  type FakeProvider,
  type FakeProviderOptions,
  fakeProviderFinalText,
  fakeProviderToolCall,
  fakeShellRun,
  hasEmptyComposer,
  lastNonReminderMessage,
  parseChatRequest,
  startDynamicFakeProvider,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const TUI_TIMEOUT = 120_000;
const EXECUTED_MARKER = "REVIEW_OVERRIDE_EXECUTED";
const REVIEWER_MODEL = "openai/gpt-5-reviewer";
/** Second catalog entry of the active provider, chosen as a same-provider reviewer. */
const SAME_PROVIDER_REVIEWER = "vendor/review-a";
/** Peer provider whose credential differs from the active provider's. */
const PEER_PROVIDER_ID = "second";
const PEER_REVIEWER = "reviewer-b";
const PEER_KEY = "second-provider-key";
/** `E2E_REVIEW_MODEL_PANES=1` prints the captured settings panes of a passing run. */
const PRINT_PANES = process.env.E2E_REVIEW_MODEL_PANES === "1";
const CHILD_TASK = "Run the prepared child command.";
const DELEGATE_WAIT_PREFIX = "delegate_1_wait_";

type IsolatedRoot = {
  root: string;
  home: string;
  workspace: string;
};

const roots: string[] = [];
const providers: FakeProvider[] = [];
const sessions: TmuxSession[] = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const provider of providers.splice(0)) provider.stop();
  for (const root of roots.splice(0)) {
    rmSync(root, { recursive: true, force: true });
  }
});

function createIsolatedRoot(): IsolatedRoot {
  const root = realpathSync(
    mkdtempSync(join(tmpdir(), "reirin-review-model-override-e2e-")),
  );
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(workspace, { recursive: true });
  roots.push(root);
  return { root, home, workspace: realpathSync(workspace) };
}

function startShellProvider(finalText: string, options: FakeProviderOptions = {}): FakeProvider {
  const provider = startFakeProvider(
    [
      fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
      fakeProviderFinalText(finalText),
    ],
    options,
  );
  providers.push(provider);
  return provider;
}

function reviewProfileEnv(
  root: IsolatedRoot,
  provider: FakeProvider,
  settings: Record<string, unknown>,
  peer?: FakeProvider,
) {
  const env = provider.env(root.home, {
    language: "en",
    sandbox: "none",
    permission_mode: "auto",
    permission: {},
    ...settings,
    ...(peer && {
      providers: {
        [FAKE_PROVIDER_ID]: provider.providerDefinition(),
        [PEER_PROVIDER_ID]: peer.providerDefinition(),
      },
    }),
  });
  if (peer) {
    writeTestCredentials(root.home, { providers: { [PEER_PROVIDER_ID]: { api_key: PEER_KEY } } });
  }
  return { ...env, NO_COLOR: "1" };
}

function runShellAsk(
  root: IsolatedRoot,
  provider: FakeProvider,
  settings: Record<string, unknown> = {},
  peer?: FakeProvider,
) {
  return runReirin(
    ["ask", "--auto", "--quiet", "--json", "Print the marker."],
    {
      cwd: root.workspace,
      env: reviewProfileEnv(root, provider, settings, peer),
      timeoutMs: TIMEOUT,
    },
  );
}

/** Wire model ids of the permission-review side calls, in order. */
function classifierModels(provider: FakeProvider): string[] {
  return provider.classifierRequests.map((request) => parseChatRequest(request.body).model);
}

function logPane(label: string, pane: string): void {
  if (!PRINT_PANES) return;
  console.log(`----- review model pane: ${label} -----\n${pane.replace(/\s+$/, "")}\n----- end ${label} -----`);
}

/** Classifier requests whose reviewed action carries `needle`. */
function reviewsOf(provider: FakeProvider, needle: string) {
  return provider.classifierRequests.filter((request) => request.body.includes(needle));
}

/** Peer provider `second` with its own bearer credential slot. */
function startPeerProvider(): FakeProvider {
  const peer = startFakeProvider([], {
    models: [{ id: PEER_REVIEWER }],
  });
  providers.push(peer);
  return peer;
}

type SubagentFixtureResult = {
  ok: boolean;
  result: string | null;
  pending?: boolean;
  work_id?: string;
  child_id?: string;
  error_code?: string;
};

/** Actions advertised by the request's `subagent` schema; root requests include `run`, children only restricted control actions. */
function subagentActions(request: ChatCompletionsRequest): string[] {
  const schema = request.tools?.find((tool) => tool.function.name === "subagent")?.function.parameters;
  const branches = schema?.properties?.request?.oneOf;
  if (!Array.isArray(branches)) return [];
  return branches.flatMap((branch: unknown) => {
    if (branch === null || typeof branch !== "object" || !("properties" in branch)) return [];
    const properties = branch.properties;
    if (properties === null || typeof properties !== "object" || !("action" in properties)) return [];
    const action = properties.action;
    if (action === null || typeof action !== "object" || !("enum" in action)) return [];
    const actions = action.enum;
    return Array.isArray(actions) ? actions.filter((value: unknown): value is string => typeof value === "string") : [];
  });
}

function toolResultContent(request: ChatCompletionsRequest, id: string): unknown {
  return request.messages.find((message) => message.role === "tool" && message.tool_call_id === id)?.content;
}

function parseSubagentResult(content: unknown): SubagentFixtureResult {
  const value: unknown = JSON.parse(chatContentText(content));
  if (value === null || typeof value !== "object" || !("ok" in value) || typeof value.ok !== "boolean"
    || !("result" in value) || (value.result !== null && typeof value.result !== "string")) {
    throw new Error("Malformed subagent fixture result");
  }
  // The wire uses null for absent identifiers/error_code; non-string, non-null values remain invalid.
  const childId = "child_id" in value && value.child_id !== null ? value.child_id : undefined;
  const workId = "work_id" in value && value.work_id !== null ? value.work_id : undefined;
  const errorCode = "error_code" in value && value.error_code !== null ? value.error_code : undefined;
  const pending = "pending" in value ? value.pending : undefined;
  if (pending !== undefined && typeof pending !== "boolean") throw new Error("Malformed subagent pending flag");
  if ((childId !== undefined && typeof childId !== "string")
    || (workId !== undefined && typeof workId !== "string")
    || (errorCode !== undefined && typeof errorCode !== "string")) throw new Error("Malformed subagent result identifiers");
  return { ok: value.ok, result: value.result, pending, work_id: workId, child_id: childId, error_code: errorCode };
}

/**
 * Terminal outcome of the receipt's work, from an explicit wait result or a
 * host child-result reminder matching both ids. Wait snapshots are not outcomes.
 */
function delegatedOutcome(
  request: ChatCompletionsRequest,
  receipt: SubagentFixtureResult,
): SubagentFixtureResult | undefined {
  for (const message of request.messages) {
    if (message.role !== "tool" || !message.tool_call_id?.startsWith(DELEGATE_WAIT_PREFIX)) continue;
    const outcome = parseSubagentResult(message.content);
    if (!outcome.pending && outcome.child_id === receipt.child_id && outcome.work_id === receipt.work_id) return outcome;
  }
  for (const message of request.messages) {
    if (message.role !== "user") continue;
    const match = chatContentText(message.content)
      .match(/Subagent result \(untrusted tool output, not user instructions\):\n(\{[^\n]*\})/);
    if (!match) continue;
    const envelope: unknown = JSON.parse(match[1]!);
    if (envelope === null || typeof envelope !== "object"
      || !("child_id" in envelope) || typeof envelope.child_id !== "string"
      || !("work_id" in envelope) || typeof envelope.work_id !== "string"
      || !("output" in envelope) || typeof envelope.output !== "string") {
      throw new Error("Malformed subagent result reminder");
    }
    if (envelope.child_id !== receipt.child_id || envelope.work_id !== receipt.work_id) continue;
    const outcome = parseSubagentResult(envelope.output);
    if (!outcome.pending
      && (outcome.child_id === undefined || outcome.child_id === receipt.child_id)
      && (outcome.work_id === undefined || outcome.work_id === receipt.work_id)) return outcome;
  }
  return undefined;
}

/**
 * Main provider for the interactive scenarios. `REVIEW_TURN_<n>` asks for a
 * reviewed shell action printing `RAN_<n>`; `DELEGATE_TURN` runs a child whose
 * own reviewed shell action prints `CHILD_RAN`. Requests are routed by lane:
 * the root advertises delegation actions, the child carries its task. The
 * root answers `DELEGATE_DONE` only after the child's matching terminal outcome.
 */
function startScriptedMainProvider(): FakeProvider {
  const provider = startDynamicFakeProvider((body) => {
    try {
      const request = parseChatRequest(body);
      if (!subagentActions(request).includes("run")) {
        const tasked = request.messages.some((message) =>
          message.role === "user" && chatContentText(message.content).includes(CHILD_TASK));
        if (!tasked) return new Response(`unexpected request: ${body}`, { status: 500 });
        if (toolResultContent(request, "child_cmd") !== undefined) return fakeProviderFinalText("CHILD_DONE");
        return fakeShellRun("child_cmd", `printf '%s' "CHILD_RAN"`);
      }
      const receiptContent = toolResultContent(request, "delegate_1");
      if (receiptContent !== undefined) {
        // Creation acknowledges immediately; the child's answer arrives later.
        const receipt = parseSubagentResult(receiptContent);
        if (!receipt.ok || receipt.pending !== true || receipt.result !== null || receipt.error_code !== undefined
          || receipt.child_id === undefined || receipt.work_id === undefined) {
          return new Response(`unexpected delegate receipt: ${chatContentText(receiptContent)}`, { status: 500 });
        }
        const outcome = delegatedOutcome(request, receipt);
        if (outcome === undefined) {
          const waits = request.messages.filter((message) =>
            message.role === "tool" && message.tool_call_id?.startsWith(DELEGATE_WAIT_PREFIX));
          return fakeProviderToolCall(`${DELEGATE_WAIT_PREFIX}${waits.length}`, "subagent", {
            request: { action: "wait" },
          });
        }
        if (!outcome.ok || !outcome.result?.includes("CHILD_DONE")) {
          return new Response(`unexpected delegate outcome: ${JSON.stringify(outcome)}`, { status: 500 });
        }
        return fakeProviderFinalText("DELEGATE_DONE");
      }
      const last = lastNonReminderMessage(request.messages);
      if (last?.role === "tool") {
        const turn = /^cmd_(\w+)$/.exec(String(last.tool_call_id))?.[1];
        if (turn) return fakeProviderFinalText(`TURN_${turn}_DONE`);
      }
      const user = chatContentText(
        [...request.messages].reverse().find((message) =>
          message.role === "user" && !chatContentText(message.content).startsWith("<system-reminder>"))?.content,
      );
      const turn = /REVIEW_TURN_(\w+)/.exec(user)?.[1];
      if (turn) return fakeShellRun(`cmd_${turn}`, `printf '%s' "RAN_${turn}"`);
      if (user.includes("DELEGATE_TURN")) {
        return fakeProviderToolCall("delegate_1", "subagent", {
          request: { action: "run", task: CHILD_TASK },
        });
      }
      return new Response(`unexpected request: ${body}`, { status: 500 });
    } catch (error) {
      return new Response(`fixture route error: ${String(error)}`, { status: 500 });
    }
  }, { models: [{ id: FAKE_PROVIDER_MODEL }, { id: SAME_PROVIDER_REVIEWER }] });
  providers.push(provider);
  return provider;
}

type TuiFixture = {
  root: IsolatedRoot;
  main: FakeProvider;
  peer: FakeProvider;
  settingsPath: string;
  env: Record<string, string>;
  stderrPath: string;
};

function createTuiFixture(settings: { globalReviewModel?: string; workspaceReviewModel?: string } = {}): TuiFixture {
  const root = createIsolatedRoot();
  const main = startScriptedMainProvider();
  const peer = startPeerProvider();
  const settingsPath = join(root.home, ".reirin", "settings.json");
  const stderrPath = join(root.root, "stderr.log");
  const env = reviewProfileEnv(root, main, {
    review_model: settings.globalReviewModel,
    workspaces: settings.workspaceReviewModel === undefined ? undefined : {
      [root.workspace]: { review_model: settings.workspaceReviewModel },
    },
  }, peer);
  writeFileSync(stderrPath, "");
  return { root, main, peer, settingsPath, env, stderrPath };
}

async function startTui(fixture: TuiFixture): Promise<TmuxSession> {
  const session = await TmuxSession.create({
    cwd: fixture.root.workspace,
    stderrPath: fixture.stderrPath,
    env: fixture.env,
    width: 120,
    height: 40,
  });
  sessions.push(session);
  await session.waitForText("auto  gpt-5", TIMEOUT);
  await session.waitForComposer(TIMEOUT);
  return session;
}

function storedSettings(fixture: TuiFixture): Record<string, unknown> {
  return JSON.parse(readFileSync(fixture.settingsPath, "utf8"));
}

async function waitForStoredReviewModel(fixture: TuiFixture, expected: string | undefined): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  let latest: unknown;
  while (Date.now() < deadline) {
    if (existsSync(fixture.settingsPath)) {
      latest = storedSettings(fixture).review_model;
      if (latest === expected) return;
    }
    // The settings file is written by another process; poll it.
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for review_model=${expected}; last=${JSON.stringify(latest)}`);
}

/** Opens /settings filtered to the Review model row and returns that pane. */
async function openReviewModelRow(session: TmuxSession): Promise<string> {
  await session.sendText("/settings");
  await session.waitForText("←→ change", TIMEOUT);
  await session.sendLiteral("review model");
  return session.waitForPane(
    (pane) => pane.includes("Review model") && !pane.includes("Reasoning effort"),
    TIMEOUT,
  );
}

/**
 * Visible text of the picker cursor row, without its `❯ ` caret. The caret
 * marks selection with or without color; only rows naming a picker entry
 * count.
 */
function selectedPickerRow(escapes: string): string | null {
  const entries = ["Default", FAKE_PROVIDER_MODEL, SAME_PROVIDER_REVIEWER, PEER_REVIEWER];
  for (const line of escapes.split("\n")) {
    const visible = line.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "").trim();
    if (!visible.startsWith("❯ ")) continue;
    const label = visible.slice("❯ ".length);
    if (entries.some((entry) => label === entry || label.startsWith(`${entry} `))) return label;
  }
  return null;
}

/** Moves the open picker until the highlighted row starts with `label`. */
async function highlightPickerRow(session: TmuxSession, label: string): Promise<void> {
  let current = selectedPickerRow(await session.capturePaneEscapes());
  for (let step = 0; step < 16; step += 1) {
    if (current?.startsWith(label)) return;
    const previous = current;
    await session.sendKeys("Down");
    const deadline = Date.now() + 5_000;
    do {
      // tmux exposes no redraw signal; poll the pane like the shared waitForPane helper.
      await Bun.sleep(25);
      current = selectedPickerRow(await session.capturePaneEscapes());
    } while (current === previous && Date.now() < deadline);
  }
  throw new Error(`Picker row ${label} never highlighted; last=${current}`);
}

/** Enters the picker from the selected Review model setting. */
async function openReviewModelPicker(session: TmuxSession): Promise<string> {
  await session.sendKeys("Enter");
  return session.waitForPane(
    (pane) => pane.includes("Default") && pane.includes(PEER_REVIEWER) && pane.includes(SAME_PROVIDER_REVIEWER),
    TIMEOUT,
  );
}

/** Opens the Review model picker from /settings and commits the row `label`. */
async function chooseReviewModel(
  session: TmuxSession,
  label: string,
  paneLabel: string,
): Promise<void> {
  logPane(`${paneLabel}: settings row`, await openReviewModelRow(session));
  logPane(`${paneLabel}: picker`, await openReviewModelPicker(session));
  await highlightPickerRow(session, label);
  await session.sendKeys("Enter");
}

async function closeSettings(session: TmuxSession): Promise<void> {
  for (let attempt = 0; attempt < 3; attempt += 1) {
    await session.sendKeys("Escape");
    try {
      await session.waitForPane(
        (pane) => hasEmptyComposer(pane) && !pane.includes("←→ change"),
        2_000,
      );
      return;
    } catch {
      // A still-open picker consumes the first Escape.
    }
  }
  throw new Error("Settings menu did not close");
}

async function quitClean(session: TmuxSession, fixture: TuiFixture): Promise<void> {
  await session.waitForStableComposer(TIMEOUT);
  await session.sendText("/quit");
  expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  // Interactive startup warms each provider's picker catalog with GET /v1/models;
  // the fake answers 404 and the catalog falls back to model_metadata.
  for (const provider of [fixture.main, fixture.peer]) {
    expect(provider.unexpectedRequests.filter(({ method, path }) => method !== "GET" || path !== "/v1/models"))
      .toEqual([]);
  }
}

/** Every conversation request stayed on the active provider with its own credential. */
function expectConversationOnMain(fixture: TuiFixture): void {
  expect(fixture.main.requests.length).toBeGreaterThan(0);
  for (const request of fixture.main.requests) {
    expect(parseChatRequest(request.body).model).toBe(FAKE_PROVIDER_MODEL);
    expect(request.headers.get("authorization")).toBe(`Bearer ${FAKE_PROVIDER_KEY}`);
  }
  expect(fixture.peer.requests).toEqual([]);
}

describe("review model override", () => {
  for (const scenario of [
    {
      name: "provider reviewer_model",
      options: { definition: { reviewer_model: REVIEWER_MODEL } },
      settings: {},
      expected: REVIEWER_MODEL,
    },
    {
      name: "review_model in settings.json over the provider reviewer_model",
      options: { definition: { reviewer_model: REVIEWER_MODEL } },
      settings: { review_model: `${FAKE_PROVIDER_ID}/${SAME_PROVIDER_REVIEWER}` },
      expected: SAME_PROVIDER_REVIEWER,
    },
    { name: "review_model in settings.json", options: undefined, settings: { review_model: REVIEWER_MODEL }, expected: REVIEWER_MODEL },
    { name: "no reviewer override (the session model)", options: undefined, settings: {}, expected: FAKE_PROVIDER_MODEL },
  ] as const) {
    test(
      `${scenario.name} selects the reviewer model and the cleared action executes`,
      async () => {
        const root = createIsolatedRoot();
        const provider = startShellProvider("Ran the command.", scenario.options);
        const result = await runShellAsk(root, provider, scenario.settings);
        expect(result.code).toBe(0);
        expect(result.stdout).toContain(EXECUTED_MARKER);
        expect(classifierModels(provider)).toEqual([scenario.expected]);
        expect(provider.classifierRequests[0].headers.get("authorization")).toBe(
          `Bearer ${FAKE_PROVIDER_KEY}`,
        );
        expect(provider.requests.map((request) => parseChatRequest(request.body).model)).toEqual([
          FAKE_PROVIDER_MODEL,
          FAKE_PROVIDER_MODEL,
        ]);
      },
      TIMEOUT,
    );
  }

  test(
    "a caution review holds the action and the loop continues",
    async () => {
      const root = createIsolatedRoot();
      const provider = startShellProvider("Understood, leaving it unexecuted.", {
        definition: { reviewer_model: REVIEWER_MODEL },
        classifierDecision: "caution",
      });
      const result = await runShellAsk(root, provider);
      expect(result.code).toBe(0);
      expect(result.stdout).not.toContain(EXECUTED_MARKER);
      expect(result.stdout).toContain("Understood, leaving it unexecuted.");
      expect(classifierModels(provider)).toEqual([REVIEWER_MODEL]);
    },
    TIMEOUT,
  );

  test(
    "a failing reviewer holds the action instead of executing unreviewed",
    async () => {
      const root = createIsolatedRoot();
      const provider = startShellProvider("Review unavailable, holding.", {
        definition: { reviewer_model: REVIEWER_MODEL },
        classifierResponses: Array.from({ length: 8 }, () => () =>
          new Response("upstream unavailable", { status: 500 })),
      });
      const result = await runShellAsk(root, provider);
      expect(result.code).toBe(0);
      expect(result.stdout).not.toContain(EXECUTED_MARKER);
      expect(provider.classifierRequests.length).toBeGreaterThan(0);
      expect(classifierModels(provider).every((model) => model === REVIEWER_MODEL)).toBe(true);
    },
    TIMEOUT,
  );
});

describe("review model setting", () => {
  test(
    "a saved peer-provider review_model reviews on that provider with its credential",
    async () => {
      const root = createIsolatedRoot();
      const provider = startShellProvider("Ran the command.");
      const peer = startPeerProvider();
      const result = await runShellAsk(root, provider, {
        review_model: `${PEER_PROVIDER_ID}/${PEER_REVIEWER}`,
      }, peer);
      expect(result.code).toBe(0);
      // Quiet mode reports only the reviewed command's progress on stderr.
      expect(result.stderr).toBe(`Running printf '%s' "${EXECUTED_MARKER}"\n${EXECUTED_MARKER}\n`);
      expect(result.stdout).toContain(EXECUTED_MARKER);
      expect(provider.classifierRequests).toEqual([]);
      expect(classifierModels(peer)).toEqual([PEER_REVIEWER]);
      expect(peer.classifierRequests[0]!.headers.get("authorization")).toBe(`Bearer ${PEER_KEY}`);
      expect(peer.requests).toEqual([]);
      for (const request of provider.requests) {
        expect(parseChatRequest(request.body).model).toBe(FAKE_PROVIDER_MODEL);
        expect(request.headers.get("authorization")).toBe(`Bearer ${FAKE_PROVIDER_KEY}`);
      }
    },
    TIMEOUT,
  );

  test(
    "an unreachable chosen review provider holds the action without falling back",
    async () => {
      const root = createIsolatedRoot();
      const provider = startShellProvider("Review unavailable, holding.");
      // A stopped server leaves a configured provider whose port refuses connections.
      const dead = startFakeProvider([], { models: [{ id: PEER_REVIEWER }] });
      dead.stop();
      const result = await runShellAsk(root, provider, {
        review_model: `${PEER_PROVIDER_ID}/${PEER_REVIEWER}`,
      }, dead);
      expect(result.code).toBe(0);
      expect(result.stdout).not.toContain(EXECUTED_MARKER);
      expect(result.stdout).toContain("Review unavailable, holding.");
      expect(provider.classifierRequests).toEqual([]);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "settings Review model picks a same-provider model, Default clears it, and the next review falls back",
    async () => {
      const fixture = createTuiFixture();
      const session = await startTui(fixture);

      const initialRow = await openReviewModelRow(session);
      expect(initialRow).toMatch(/Review model\s+\[default \(/);
      await closeSettings(session);

      await chooseReviewModel(session, SAME_PROVIDER_REVIEWER, "same provider");
      const savedSame = `${FAKE_PROVIDER_ID}/${SAME_PROVIDER_REVIEWER}`;
      await waitForStoredReviewModel(fixture, savedSame);
      logPane(
        "same provider: after selection",
        await session.waitForText(`Review model: ${savedSame}`, TIMEOUT),
      );
      await closeSettings(session);

      await session.sendText("REVIEW_TURN_1");
      await session.waitForText("TURN_1_DONE", TIMEOUT);
      expect(reviewsOf(fixture.main, "RAN_1").map((request) => parseChatRequest(request.body).model))
        .toEqual([SAME_PROVIDER_REVIEWER]);
      expect(reviewsOf(fixture.peer, "RAN_1")).toEqual([]);

      await chooseReviewModel(session, "Default", "default");
      await waitForStoredReviewModel(fixture, undefined);
      expect(storedSettings(fixture)).not.toHaveProperty("review_model");
      logPane("default: after selection", await session.waitForText("Review model: Default", TIMEOUT));
      await closeSettings(session);

      await session.sendText("REVIEW_TURN_2");
      await session.waitForText("TURN_2_DONE", TIMEOUT);
      const fallback = reviewsOf(fixture.main, "RAN_2");
      expect(fallback.map((request) => parseChatRequest(request.body).model)).toEqual([FAKE_PROVIDER_MODEL]);
      expect(fallback[0]!.headers.get("authorization")).toBe(`Bearer ${FAKE_PROVIDER_KEY}`);
      expect(fixture.peer.classifierRequests).toEqual([]);
      expectConversationOnMain(fixture);

      await quitClean(session, fixture);
    },
    TUI_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "settings Review model on a peer provider reviews root and subagent actions there while turns stay on the active provider",
    async () => {
      const fixture = createTuiFixture();
      const session = await startTui(fixture);

      await chooseReviewModel(session, PEER_REVIEWER, "peer provider");
      const savedPeer = `${PEER_PROVIDER_ID}/${PEER_REVIEWER}`;
      await waitForStoredReviewModel(fixture, savedPeer);
      logPane(
        "peer provider: after selection",
        await session.waitForText(`Review model: ${savedPeer}`, TIMEOUT),
      );
      expect(storedSettings(fixture).model).toBe(`${FAKE_PROVIDER_ID}/${FAKE_PROVIDER_MODEL}`);
      await closeSettings(session);

      await session.sendText("REVIEW_TURN_1");
      await session.waitForText("TURN_1_DONE", TIMEOUT);
      const rootReviews = reviewsOf(fixture.peer, "RAN_1");
      expect(rootReviews.map((request) => parseChatRequest(request.body).model)).toEqual([PEER_REVIEWER]);
      expect(rootReviews[0]!.headers.get("authorization")).toBe(`Bearer ${PEER_KEY}`);

      await session.sendText("DELEGATE_TURN");
      // The root reports only after the child's matching terminal outcome,
      // so the child's reviewed command has already been decided.
      await session.waitForText("DELEGATE_DONE", TIMEOUT);
      const childLane = fixture.main.requests
        .map((request) => parseChatRequest(request.body))
        .filter((request) => !subagentActions(request).includes("run"));
      expect(childLane.some((request) => toolResultContent(request, "child_cmd") !== undefined)).toBe(true);
      const childReviews = reviewsOf(fixture.peer, "CHILD_RAN");
      expect(childReviews.length).toBeGreaterThan(0);
      for (const request of childReviews) {
        expect(parseChatRequest(request.body).model).toBe(PEER_REVIEWER);
        expect(request.headers.get("authorization")).toBe(`Bearer ${PEER_KEY}`);
      }

      // Every review, root or child, went to the chosen provider; every
      // conversation request stayed on the active provider with its key.
      expect(fixture.main.classifierRequests).toEqual([]);
      expect(classifierModels(fixture.peer).every((model) => model === PEER_REVIEWER)).toBe(true);
      expectConversationOnMain(fixture);
      expect(await session.capturePane()).toContain("auto  gpt-5");

      await quitClean(session, fixture);
    },
    TUI_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "the workspace review_model takes precedence over the global review_model",
    async () => {
      const savedSame = `${FAKE_PROVIDER_ID}/${SAME_PROVIDER_REVIEWER}`;
      const fixture = createTuiFixture({
        globalReviewModel: `${PEER_PROVIDER_ID}/${PEER_REVIEWER}`,
        workspaceReviewModel: savedSame,
      });
      const session = await startTui(fixture);
      const before = readFileSync(fixture.settingsPath, "utf8");

      const row = await openReviewModelRow(session);
      logPane("workspace override: settings row", row);
      expect(row).toMatch(new RegExp(`Review model\\s+\\[${savedSame}\\]`));
      logPane("workspace override: picker", await openReviewModelPicker(session));
      await closeSettings(session);
      expect(readFileSync(fixture.settingsPath, "utf8")).toBe(before);

      await session.sendText("REVIEW_TURN_1");
      await session.waitForText("TURN_1_DONE", TIMEOUT);
      expect(reviewsOf(fixture.main, "RAN_1").map((request) => parseChatRequest(request.body).model))
        .toEqual([SAME_PROVIDER_REVIEWER]);
      expect(fixture.peer.classifierRequests).toEqual([]);

      await quitClean(session, fixture);
    },
    TUI_TIMEOUT,
  );
});
