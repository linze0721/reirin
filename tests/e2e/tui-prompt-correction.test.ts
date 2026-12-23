import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { assertFrozenPrefix } from "./fixtures/frozen-prefix";
import {
  type ChatCompletionsRequest,
  chatContentText,
  composerContains,
  FAKE_PROVIDER_ID,
  FAKE_PROVIDER_MODEL,
  type FakeProvider,
  fakeProviderFinalText,
  hasEmptyComposer,
  heldFakeProviderFinalText,
  isFullTranscriptOpen,
  parseChatRequest,
  startDynamicFakeProvider,
  stripTurnContext,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

// Correction appends one tagged instruction to the frozen root request when
// available, and otherwise sends the same instructions in a standalone call.
// The JSON payload holds the masked prompt and workspace_terms; the reply is
// JSON `{corrected, edits: [{from, to}]}`.
const CORRECTION_MARKER = "prompt-correction";
const CORRECTOR_MODEL = "vendor/corrector";
const PLACEHOLDER_PREFIX = "[[REIRIN_PROMPT_CORRECTION_";
const FAILURE_NOTICE = "Prompt correction failed";
const MARKER_PREFIX = "✎ Corrected";
const TIMEOUT = 30_000;
const TEST_TIMEOUT = 120_000;

const TYPO_PROMPT = "plese fix the retyr logic in the schedular";
const CORRECTED_PROMPT = "please fix the retry logic in the scheduler";
const TYPO_EDITS = [
  { from: "plese", to: "please" },
  { from: "retyr", to: "retry" },
  { from: "schedular", to: "scheduler" },
];

type Edit = { from: string; to: string };
type CorrectionCall = { body: string; prompt: string; terms: string };
type CorrectionHandler = (prompt: string) => Response | Promise<Response>;
/** Answers the `index`-th (1-based) agent request; `undefined` falls back to `MAIN_REPLY_<index>`. */
type MainHandler = (body: string, index: number) => Response | undefined;

type Fixture = {
  root: string;
  home: string;
  workspace: string;
  settingsPath: string;
  stderrPath: string;
  provider: FakeProvider;
  /** Correction side calls, in arrival order. */
  corrections: CorrectionCall[];
  /** Agent conversation request bodies, in arrival order. */
  mains: string[];
  /** Fake provider routing failures; a failure returns HTTP 500 to reirin and is asserted empty. */
  errors: string[];
};

const roots: string[] = [];
const providers: FakeProvider[] = [];
const sessions: TmuxSession[] = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const provider of providers.splice(0)) provider.stop();
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

function messageText(request: ChatCompletionsRequest, roles: readonly string[]): string {
  return request.messages
    .filter((message) => roles.includes(message.role))
    .map((message) => chatContentText(message.content))
    .join("\n");
}

/** User-typed text of the latest user turn of an agent request, without host reminders or turn context. */
function lastUserText(body: string): string {
  const users = parseChatRequest(body).messages
    .filter((message) => message.role === "user")
    .map((message) => chatContentText(message.content))
    .filter((text) => !text.startsWith("<system-reminder>"));
  return stripTurnContext(users.at(-1) ?? "");
}

function correctionReply(corrected: string, edits: readonly Edit[]): Response {
  return fakeProviderFinalText(JSON.stringify({ corrected, edits }));
}

function createFixture(
  label: string,
  correct: CorrectionHandler,
  settings: Record<string, unknown>,
  main?: MainHandler,
): Fixture {
  // Keep request routing markers out of the workspace path.
  const root = realpathSync(mkdtempSync(join(tmpdir(), `reirin-pc-e2e-${label}-`)));
  roots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace);
  const stderrPath = join(root, "stderr.log");
  writeFileSync(stderrPath, "");
  // A small workspace whose file index is ready for the first submission's term context.
  writeFileSync(join(workspace, "retry_scheduler.zig"), "pub fn retry() void {}\n");
  const corrections: CorrectionCall[] = [];
  const mains: string[] = [];
  const errors: string[] = [];
  const provider = startDynamicFakeProvider(async (body) => {
    try {
      const request = parseChatRequest(body);
      const last = request.messages.at(-1);
      const text = last?.role === "user" ? chatContentText(last.content) : "";
      const marker = `[${CORRECTION_MARKER}]\n`;
      const frozen = text.startsWith(marker);
      if (frozen || ((request.tools ?? []).length === 0 && messageText(request, ["system", "developer"]).includes(CORRECTION_MARKER))) {
        const input = frozen ? text.slice(text.indexOf("\n\n") + 2) : text;
        const jsonSuffix = "\n\nrespond with json.";
        const jsonInput = input.endsWith(jsonSuffix) ? input.slice(0, -jsonSuffix.length) : input;
        const payload = JSON.parse(jsonInput) as { prompt?: unknown; workspace_terms?: unknown };
        if (typeof payload.prompt !== "string") throw new Error(`correction payload without prompt: ${body}`);
        if (typeof payload.workspace_terms !== "string") throw new Error(`correction payload without workspace_terms: ${body}`);
        corrections.push({
          body,
          prompt: payload.prompt,
          terms: payload.workspace_terms,
        });
        return await correct(payload.prompt);
      }
      mains.push(body);
      return main?.(body, mains.length) ?? fakeProviderFinalText(`MAIN_REPLY_${mains.length}`);
    } catch (error) {
      errors.push(String(error));
      return new Response("fixture routing failure", { status: 500 });
    }
  }, { models: [{ id: FAKE_PROVIDER_MODEL, reasoning_efforts: ["low", "high"] }, { id: CORRECTOR_MODEL, reasoning_efforts: ["low"] }] });
  providers.push(provider);
  const settingsPath = join(home, ".reirin", "settings.json");
  provider.env(home, settings);
  return { root, home, workspace: realpathSync(workspace), settingsPath, stderrPath, provider, corrections, mains, errors };
}

async function launch(fixture: Fixture): Promise<TmuxSession> {
  const session = await TmuxSession.create({
    cwd: fixture.workspace,
    stderrPath: fixture.stderrPath,
    env: fixture.provider.env(fixture.home),
    width: 120,
    height: 40,
  });
  sessions.push(session);
  await session.waitForStableComposer(TIMEOUT);
  return session;
}

/** Submits `text` and waits until the agent turn it starts has answered. */
async function submit(session: TmuxSession, fixture: Fixture, text: string): Promise<string> {
  const reply = `MAIN_REPLY_${fixture.mains.length + 1}`;
  await session.sendText(text);
  await session.waitForText(reply, TIMEOUT);
  return session.waitForStableComposer(TIMEOUT);
}

async function openFullTranscript(session: TmuxSession, needles: readonly string[]): Promise<string> {
  await session.sendKeys("C-o");
  return session.waitForPane(
    (pane) => isFullTranscriptOpen(pane) && needles.every((needle) => pane.includes(needle)),
    TIMEOUT,
  );
}

async function closeFullTranscript(session: TmuxSession): Promise<void> {
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !isFullTranscriptOpen(pane) && hasEmptyComposer(pane), TIMEOUT);
}

function storedSettings(fixture: Fixture): Record<string, unknown> {
  return JSON.parse(readFileSync(fixture.settingsPath, "utf8"));
}

/** Toggles the Prompt correction row in /settings and waits for the profile file to record it. */
async function setPromptCorrection(session: TmuxSession, fixture: Fixture, enabled: boolean): Promise<void> {
  await session.sendText("/settings");
  await session.waitForText("↑↓ navigate", TIMEOUT);
  await session.sendLiteral("prompt correction");
  const row = await session.waitForPane(
    (pane) => /❯\s+Prompt correction\s/.test(pane) && !pane.includes("Prompt history"),
    TIMEOUT,
  );
  expect(row).toContain("Prompt correction");
  await session.sendKeys(enabled ? "Right" : "Left");
  // The settings file is written by the reirin process; the shared pane poller re-reads it.
  await session.waitForPane(
    () => existsSync(fixture.settingsPath) && storedSettings(fixture).prompt_correction === enabled,
    TIMEOUT,
  );
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => hasEmptyComposer(pane) && !pane.includes("↑↓ navigate"), TIMEOUT);
}

async function quitClean(session: TmuxSession, fixture: Fixture): Promise<void> {
  await session.waitForStableComposer(TIMEOUT);
  await session.sendText("/quit");
  expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  expect(fixture.errors).toEqual([]);
  // Interactive startup warms the picker catalog with GET /v1/models; the fake answers 404.
  expect(fixture.provider.unexpectedRequests.filter(({ method, path }) => method !== "GET" || path !== "/v1/models"))
    .toEqual([]);
}

function expectIdlePrefix(call: CorrectionCall, rootBody: string, submitted: string): void {
  const { messages: correctionMessages, ...correctionOptions } = parseChatRequest(call.body);
  const { messages: rootMessages, ...rootOptions } = parseChatRequest(rootBody);
  expect(rootOptions.tools?.length).toBeGreaterThan(0);
  expect(correctionOptions).toEqual(rootOptions);
  const last = correctionMessages.at(-1)!;
  expect(last.role).toBe("user");
  expect(chatContentText(last.content)).toStartWith(`[${CORRECTION_MARKER}]\n`);
  // Idle capture leaves the upcoming user slot empty, but everything before
  // it must match the actual root request (including prior replies).
  const draftIndex = rootMessages.findLastIndex((message) =>
    message.role === "user" && stripTurnContext(chatContentText(message.content)) === submitted
  );
  expect(draftIndex).toBeGreaterThan(0);
  expect(correctionMessages.slice(0, draftIndex)).toEqual(rootMessages.slice(0, draftIndex));
}

function countOf(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

describe.skipIf(!tmuxAvailable())("prompt correction", () => {
  test(
    "correction shares the root's model, effort, and prefix and preserves the original in Ctrl+O and history",
    async () => {
      const fixture = createFixture("typo", () => correctionReply(CORRECTED_PROMPT, TYPO_EDITS), {
        prompt_correction: true,
        effort: "high",
        prompt_correction_model: `${FAKE_PROVIDER_ID}/${CORRECTOR_MODEL}`,
        prompt_correction_effort: "low",
      });
      const session = await launch(fixture);

      const pane = await submit(session, fixture, TYPO_PROMPT);

      expect(fixture.corrections).toHaveLength(1);
      expect(fixture.corrections[0]!.prompt).toBe(TYPO_PROMPT);
      expect(fixture.corrections[0]!.terms).toContain("retry_scheduler.zig");

      expect(fixture.mains).toHaveLength(1);
      expect(parseChatRequest(fixture.mains[0]!).model).toBe(FAKE_PROVIDER_MODEL);
      expect(parseChatRequest(fixture.mains[0]!).reasoning_effort).toBe("high");
      expectIdlePrefix(fixture.corrections[0]!, fixture.mains[0]!, CORRECTED_PROMPT);
      expect(lastUserText(fixture.mains[0]!)).toBe(CORRECTED_PROMPT);
      for (const body of fixture.mains) {
        expect(body).not.toContain(TYPO_PROMPT);
        for (const { from } of TYPO_EDITS) expect(body).not.toContain(from);
      }

      const rows = pane.split("\n");
      const userRow = rows.findIndex((line) => line.includes(CORRECTED_PROMPT));
      const markerRow = rows.findIndex((line) => line.includes("✎ Corrected 3 spots"));
      expect(userRow).toBeGreaterThanOrEqual(0);
      expect(markerRow).toBeGreaterThan(userRow);
      expect(pane).not.toContain(TYPO_PROMPT);
      expect(pane).not.toContain(FAILURE_NOTICE);
      expect(pane).not.toContain("Prompt correction unavailable");

      const full = await openFullTranscript(session, [`Original: ${TYPO_PROMPT}`]);
      expect(full).toContain(CORRECTED_PROMPT);
      expect(full).toContain("✎ Corrected 3 spots");
      for (const { from, to } of TYPO_EDITS) expect(full).toContain(`${from} → ${to}`);
      await closeFullTranscript(session);

      // Prompt history recalls what the user typed, not the correction.
      await session.sendKeys("Up");
      await session.waitForPane((current) => composerContains(current, TYPO_PROMPT), TIMEOUT);
      await session.sendKeys("C-u");
      await session.waitForComposer(TIMEOUT);

      expect(fixture.corrections).toHaveLength(1);
      expect(fixture.mains).toHaveLength(1);
      await quitClean(session, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "fenced and inline code is masked from the corrector and reaches the agent untouched",
    async () => {
      const fence = ["```zig", "const teh_value = recieve(x);", "```"].join("\n");
      const inline = "`--recieve`";
      const typed = ["Plese explain why this failes:", fence, `The flag ${inline} is spelled as the CLI expects.`].join("\n");
      const expected = typed.replace("Plese", "Please").replace("failes", "fails");
      const fixture = createFixture(
        "fenced",
        (prompt) => correctionReply(prompt.replace("Plese", "Please").replace("failes", "fails"), [
          { from: "Plese", to: "Please" },
          { from: "failes", to: "fails" },
        ]),
        { prompt_correction: true },
      );
      const session = await launch(fixture);

      await session.pasteText(typed);
      await session.waitForPane((pane) => pane.includes("const teh_value = recieve(x);") && pane.includes(inline), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForText("MAIN_REPLY_1", TIMEOUT);
      const pane = await session.waitForStableComposer(TIMEOUT);

      expect(fixture.corrections).toHaveLength(1);
      const masked = fixture.corrections[0]!.prompt;
      expect(masked).toContain("Plese explain why this failes:");
      expect(masked).toContain("is spelled as the CLI expects.");
      expect(masked).not.toContain("teh_value");
      expect(masked).not.toContain("recieve");
      expect(masked).not.toContain("```");
      expect(countOf(masked, PLACEHOLDER_PREFIX)).toBe(2);

      expect(fixture.mains).toHaveLength(1);
      expect(lastUserText(fixture.mains[0]!)).toBe(expected);
      expect(fixture.mains[0]!).not.toContain(PLACEHOLDER_PREFIX);
      expect(fixture.mains[0]!).not.toContain("Plese");
      expect(pane).toContain("✎ Corrected 2 spots");
      expect(pane).toContain("const teh_value = recieve(x);");

      await quitClean(session, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "slash commands and short replies are never sent to the correction model",
    async () => {
      const fixture = createFixture("skip", (prompt) => correctionReply(prompt, []), { prompt_correction: true });
      const session = await launch(fixture);

      await session.sendText("/help");
      await session.waitForText("Commands", TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => hasEmptyComposer(pane) && !pane.includes("enter open"), TIMEOUT);
      expect(fixture.corrections).toHaveLength(0);
      expect(fixture.mains).toHaveLength(0);

      // At most six visible columns, or one whitespace-free token, is a short reply.
      const shortReplies = ["yes", "ok thx", "refactor_the_whole_scheduler_module"];
      for (const [index, reply] of shortReplies.entries()) {
        await submit(session, fixture, reply);
        expect(fixture.corrections).toHaveLength(0);
        expect(lastUserText(fixture.mains[index]!)).toBe(reply);
      }

      // The setting is live: an ordinary prompt is checked, and an unchanged result adds no marker.
      const ordinary = "please review the retry logic in the scheduler";
      const pane = await submit(session, fixture, ordinary);
      expect(fixture.corrections).toHaveLength(1);
      expect(fixture.corrections[0]!.prompt).toBe(ordinary);
      expect(lastUserText(fixture.mains.at(-1)!)).toBe(ordinary);
      expect(pane).not.toContain(MARKER_PREFIX);
      expect(pane).not.toContain(FAILURE_NOTICE);
      expect(pane).not.toContain("Prompt correction unavailable");

      await quitClean(session, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "a failed or malformed correction sends the original with one notice per failure",
    async () => {
      const fixture = createFixture(
        "failure",
        (prompt) =>
          prompt === TYPO_PROMPT
            ? new Response(JSON.stringify({ error: { message: "corrector down" } }), {
              status: 500,
              headers: { "content-type": "application/json" },
            })
            : fakeProviderFinalText("this is not the requested JSON"),
        { prompt_correction: true },
      );
      const session = await launch(fixture);

      let pane = await submit(session, fixture, TYPO_PROMPT);
      expect(fixture.corrections.length).toBeGreaterThanOrEqual(1);
      expect(lastUserText(fixture.mains[0]!)).toBe(TYPO_PROMPT);
      expect(countOf(pane, FAILURE_NOTICE)).toBe(1);
      expect(pane).toContain("provider error");
      expect(pane).not.toContain("corrector down");
      expect(pane).not.toContain(MARKER_PREFIX);

      const malformed = "teh build failes when the cache is cold";
      pane = await submit(session, fixture, malformed);
      expect(fixture.corrections.some((call) => call.prompt === malformed)).toBe(true);
      expect(lastUserText(fixture.mains[1]!)).toBe(malformed);
      expect(countOf(pane, FAILURE_NOTICE)).toBe(2);
      expect(pane).toContain("invalid response");
      expect(pane).not.toContain(MARKER_PREFIX);
      expect(fixture.mains).toHaveLength(2);

      await quitClean(session, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "Esc while correcting sends the original at once and ignores the late correction",
    async () => {
      let arrived!: () => void;
      const requested = new Promise<void>((resolve) => { arrived = resolve; });
      let release!: (response: Response) => void;
      const held = new Promise<Response>((resolve) => { release = resolve; });
      const fixture = createFixture("cancel", () => {
        arrived();
        return held;
      }, { prompt_correction: true });
      const session = await launch(fixture);

      await session.sendText(TYPO_PROMPT);
      await requested;
      expect(fixture.mains).toHaveLength(0);
      await session.sendKeys("Escape");
      await session.waitForText("MAIN_REPLY_1", TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      expect(lastUserText(fixture.mains[0]!)).toBe(TYPO_PROMPT);

      release(correctionReply(CORRECTED_PROMPT, TYPO_EDITS));
      const pane = await submit(session, fixture, "done");
      expect(fixture.mains).toHaveLength(2);
      expect(lastUserText(fixture.mains[1]!)).toBe("done");
      expect(pane).not.toContain(MARKER_PREFIX);
      expect(pane).not.toContain(CORRECTED_PROMPT);
      expect(pane).not.toContain(FAILURE_NOTICE);
      expect(pane).not.toContain("Prompt correction unavailable");
      expect(fixture.corrections).toHaveLength(1);

      await quitClean(session, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "/settings toggles prompt correction on and off for the running session",
    async () => {
      const fixture = createFixture("settings", () => correctionReply(CORRECTED_PROMPT, TYPO_EDITS), {});
      expect(storedSettings(fixture).prompt_correction).toBeUndefined();
      const session = await launch(fixture);

      // Off by default: the typed prompt goes straight to the agent. It shares no words with
      // TYPO_PROMPT, so the enabled turn's request can prove the original never reached the agent.
      const offPrompt = "chekc the cache invalidaton path first";
      await submit(session, fixture, offPrompt);
      expect(fixture.corrections).toHaveLength(0);
      expect(lastUserText(fixture.mains[0]!)).toBe(offPrompt);

      await setPromptCorrection(session, fixture, true);
      const corrected = await submit(session, fixture, TYPO_PROMPT);
      expect(fixture.corrections).toHaveLength(1);
      expectIdlePrefix(fixture.corrections[0]!, fixture.mains[1]!, CORRECTED_PROMPT);
      expect(fixture.corrections[0]!.prompt).toBe(TYPO_PROMPT);
      expect(lastUserText(fixture.mains[1]!)).toBe(CORRECTED_PROMPT);
      const enabledTurnUsers = parseChatRequest(fixture.mains[1]!).messages
        .filter((message) => message.role === "user")
        .map((message) => chatContentText(message.content))
        .filter((text) => !text.startsWith("<system-reminder>"))
        .map(stripTurnContext);
      expect(enabledTurnUsers).toEqual([offPrompt, CORRECTED_PROMPT]);
      expect(fixture.mains[1]!).not.toContain(TYPO_PROMPT);
      for (const { from } of TYPO_EDITS) expect(fixture.mains[1]!).not.toContain(from);
      expect(corrected).toContain("✎ Corrected 3 spots");
      const full = await openFullTranscript(session, [`Original: ${TYPO_PROMPT}`, "schedular → scheduler"]);
      expect(full).toContain(CORRECTED_PROMPT);
      await closeFullTranscript(session);

      await setPromptCorrection(session, fixture, false);
      await submit(session, fixture, TYPO_PROMPT);
      expect(fixture.corrections).toHaveLength(1);
      expect(fixture.mains).toHaveLength(3);
      expect(lastUserText(fixture.mains[2]!)).toBe(TYPO_PROMPT);
      expect(storedSettings(fixture).prompt_correction).toBe(false);

      await quitClean(session, fixture);
    },
    TEST_TIMEOUT,
  );
});

describe.skipIf(!tmuxAvailable())("prompt correction with a background handoff", () => {
  test(
    "Ctrl+B corrects the new foreground prompt once and leaves later submissions unblocked",
    async () => {
      const firstPrompt = "PC_BG_FIRST_ROOT keep working on the report";
      const nextPrompt = "PC_BG_NEXT_ORDINARY summarize the result";
      const backgroundDone = "PC_BG_FIRST_ROOT_DONE";
      const held = heldFakeProviderFinalText();
      const fixture = createFixture(
        "background",
        (prompt) => prompt === TYPO_PROMPT ? correctionReply(CORRECTED_PROMPT, TYPO_EDITS) : correctionReply(prompt, []),
        { prompt_correction: true },
        // The first root stays mid-response until the test releases it, so
        // Ctrl+B has a live root to hand to the background.
        (_body, index) => index === 1 ? held.response : undefined,
      );
      try {
        const session = await launch(fixture);
        await session.sendText(firstPrompt);
        await session.waitForPane(() => fixture.mains.length === 1, TIMEOUT);
        await session.waitForComposer(TIMEOUT);

        await session.sendLiteral(TYPO_PROMPT);
        await session.sendKeys("C-b");
        await session.waitForText("continues in the background", TIMEOUT);
        const answered = await session.waitForText("MAIN_REPLY_2", TIMEOUT);
        expect(fixture.corrections.map((call) => call.prompt)).toEqual([firstPrompt, TYPO_PROMPT]);
        expect(fixture.mains).toHaveLength(2);
        expect(lastUserText(fixture.mains[1]!)).toBe(CORRECTED_PROMPT);
        // Correction appends to the exact in-flight root request before detaching it.
        expect(assertFrozenPrefix(fixture.mains[0]!, fixture.corrections[1]!.body, null)).toStartWith(`[${CORRECTION_MARKER}]\n`);
        expect(fixture.mains[1]!).not.toContain(TYPO_PROMPT);
        expect(answered).toContain("✎ Corrected 3 spots");
        const afterHandoff = await session.captureFullScrollback();
        // Exactly one corrected user card; the typed text never shows.
        expect(countOf(afterHandoff, CORRECTED_PROMPT)).toBe(1);
        expect(afterHandoff).not.toContain(TYPO_PROMPT);

        // The corrected Ctrl+B submission must not strand a pending
        // submission: the next ordinary prompt reaches the provider and is
        // answered while the first root is still held in the background.
        await session.waitForComposer(TIMEOUT);
        await session.sendText(nextPrompt);
        await session.waitForText("MAIN_REPLY_3", TIMEOUT);
        expect(fixture.mains).toHaveLength(3);
        expect(lastUserText(fixture.mains[2]!)).toBe(nextPrompt);
        expect(fixture.corrections.map((call) => call.prompt)).toEqual([firstPrompt, TYPO_PROMPT, nextPrompt]);
        expect(countOf(await session.captureFullScrollback(), CORRECTED_PROMPT)).toBe(1);

        // Settle the background root: its completion is reported once, by an
        // automatic request that is not a user submission.
        held.release(backgroundDone);
        await session.waitForText("MAIN_REPLY_4", TIMEOUT);
        expect(fixture.mains).toHaveLength(4);
        expect(fixture.mains[3]!).toContain(backgroundDone);
        expect(fixture.corrections).toHaveLength(3);
        await quitClean(session, fixture);
      } finally {
        held.dispose();
      }
    },
    TEST_TIMEOUT,
  );
});
