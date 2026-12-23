import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { inheritedEnv, REIRIN_BIN } from "../evals/eval-helpers";
import {
  composerContains,
  type FakeProvider,
  debugArgs,
  FAKE_PROVIDER_MODEL,
  delayedFakeProviderFinalText,
  fakeProviderFinalText,
  fakeProviderToolCall,
  fakeProviderSse,
  hasEmptyComposer,
  isFullTranscriptOpen,
  startDynamicFakeProvider,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
  writeFakeProviderSettings,
} from "./tmux-helpers";

const TMUX_SKIP = !tmuxAvailable();
const TIMEOUT = 30_000;

let session: TmuxSession | null = null;
let gateway: FakeProvider | null = null;
const tempDirs: string[] = [];

afterEach(async () => {
  if (session) { await session.kill(); session = null; }
  if (gateway) { gateway.stop(); gateway = null; }
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

// Configured but unreachable provider with no stored credential: the TUI
// starts normally and every turn fails authentication before any request.
const KEYLESS_PROVIDER = {
  providerDefinition: () => ({
    protocol: "openai-chat-completions",
    base_url: "http://127.0.0.1:9/v1",
    auth: { type: "bearer" },
    model_metadata: { [FAKE_PROVIDER_MODEL]: { context_window: 200_000 } },
  }),
};


function shellQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

async function launchNoKeyAndWait(record = false): Promise<{
  terminal: TmuxSession;
  stderrPath: string;
  root: string;
}> {
  const root = mkdtempSync(join(tmpdir(), "reirin-slash-commands-no-key-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(home);
  mkdirSync(workspace);
  tempDirs.push(root);
  writeFakeProviderSettings(home, KEYLESS_PROVIDER);
  rmSync(join(home, ".reirin", "credentials.json"), { force: true });
  const terminal = await TmuxSession.create({
    cmd: [REIRIN_BIN, ...(record
      ? debugArgs({ record: join(root, "terminal.reirintape"), debugRecordSilentBanner: true })
      : [])].map(shellQuote).join(" "),
    cwd: workspace,
    stderrPath,
    isolated: true,
    env: { HOME: home },
  });
  // The startup banner can paint before the daemon attaches the session.
  await terminal.waitForText("The configured provider credential is unavailable.", 10_000);
  await terminal.waitForStableComposer(10_000);
  return { terminal, stderrPath, root };
}


describe.skipIf(TMUX_SKIP)("tui: no-key slash commands", () => {
  test(
    "/settings persists Tool call mode through keyboard selection and reopening",
    async () => {
      const launched = await launchNoKeyAndWait();
      session = launched.terminal;
      const settingsPath = join(launched.root, "home", ".reirin", "settings.json");
      const initialSettings = JSON.parse(readFileSync(settingsPath, "utf8"));
      expect(initialSettings.tool_call_mode ?? "native").toBe("native");

      const native = "Call tools directly";
      const code = "Write code to call tools";

      const openToolMode = async (label: string) => {
        await session!.sendText("/settings");
        await session!.waitForText("←→ change", 5_000);
        await session!.sendLiteral("tool call mode");
        const pane = await session!.waitForText(`${label}:`, 5_000);
        expect(pane).toMatch(new RegExp(`^❯ Tool call mode +.*\\[${label}\\]`, "m"));
      };
      const closeSettings = async () => {
        await session!.sendKeys("Escape");
        await session!.waitForPane(pane => !pane.includes("←→ change"), 5_000);
        await session!.waitForStableComposer(5_000);
      };

      await openToolMode(native);
      await session.sendKeys("Right");
      await session.waitForText(`${code}:`, 5_000);
      // Described choices preview first: only Enter is allowed to persist them.
      expect(JSON.parse(readFileSync(settingsPath, "utf8"))).toEqual(initialSettings);
      await session.sendKeys("Enter");
      await session.waitForPane(() => JSON.parse(readFileSync(settingsPath, "utf8")).tool_call_mode === "code", 5_000);
      await closeSettings();
      await openToolMode(code);

      await session.sendKeys("Left");
      await session.waitForText(`${native}:`, 5_000);
      expect(JSON.parse(readFileSync(settingsPath, "utf8")).tool_call_mode).toBe("code");
      await session.sendKeys("Enter");
      await session.waitForPane(() => JSON.parse(readFileSync(settingsPath, "utf8")).tool_call_mode === "native", 5_000);
      await closeSettings();
      await openToolMode(native);
      await closeSettings();

      expect(JSON.parse(readFileSync(settingsPath, "utf8"))).toMatchObject({ ...initialSettings, tool_call_mode: "native" });
      await session.sendLiteral("composer-after-mode-switch");
      await session.waitForText("composer-after-mode-switch", 5_000);
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "/settings shows a dependent child under its parent only while the parent enables it",
    async () => {
      const launched = await launchNoKeyAndWait();
      session = launched.terminal;
      const settingsPath = join(launched.root, "home", ".reirin", "settings.json");
      const closeSettings = async () => {
        await session!.sendKeys("Escape");
        await session!.waitForPane(pane => !pane.includes("←→ change"), 5_000);
        await session!.waitForStableComposer(5_000);
      };
      // The selected row leads with the caret slot in the cells its indent used.
      const rowLine = (pane: string, label: string) => pane.split("\n").find(line => line.trimStart().replace(/^❯ /, "").startsWith(label));

      // Code language is absent in direct mode, even when searched by its ID.
      await session.sendText("/settings");
      await session.waitForText("←→ change", 5_000);
      await session.sendLiteral("code_language");
      let pane = await session.waitForText("No settings found.", 5_000);
      expect(rowLine(pane, "Code language")).toBeUndefined();
      await closeSettings();

      // Enabling code mode reveals the child immediately in the same session.
      await session.sendText("/settings");
      await session.waitForText("←→ change", 5_000);
      await session.sendLiteral("tool call mode");
      pane = await session.waitForText("Call tools directly:", 5_000);
      expect(rowLine(pane, "Code language")).toBeUndefined();
      await session.sendKeys("Right");
      await session.waitForText("Write code to call tools:", 5_000);
      await session.sendKeys("Enter");
      await session.waitForPane(() => JSON.parse(readFileSync(settingsPath, "utf8")).tool_call_mode === "code", 5_000);
      await closeSettings();
      await session.sendText("/settings");
      await session.waitForText("←→ change", 5_000);
      await session.sendLiteral("code_language");
      pane = await session.waitForPane(current => rowLine(current, "Code language") !== undefined, 5_000);
      const parent = rowLine(pane, "Tool call mode")!;
      const child = rowLine(pane, "Code language")!;
      expect(pane.split("\n").indexOf(child)).toBe(pane.split("\n").indexOf(parent) + 1);
      expect(Bun.stringWidth(child.slice(0, child.indexOf("Code language")))).toBe(Bun.stringWidth(parent.slice(0, parent.indexOf("Tool call mode"))) + 2);
      expect(child).toMatch(/\[javascript\].*\blua\b/);
      await closeSettings();
      expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "/compact with no eligible context leaves no transcript notice",
    async () => {
      const launched = await launchNoKeyAndWait(true);
      session = launched.terminal;
      try {
        await session.sendText("/compact");
        await session.waitForText("No context to compact.", 5_000);
        await session.waitForPane((pane) => !pane.includes("No context to compact."), 5_000);
        await session.waitForComposer(5_000);
        const scrollback = await session.captureFullScrollbackEscapes();
        expect(scrollback).toContain("Type a request below to get started.");
        expect(scrollback).not.toMatch(/No context to compact|Context:|Compacting/);
        await session.sendKeys("C-o");
        const transcript = await session.waitForPane(isFullTranscriptOpen, 5_000);
        expect(transcript).not.toMatch(/No context to compact|Context:|Compacting/);
        await session.sendKeys("C-o");
        await session.waitForPane(
          (pane) => !isFullTranscriptOpen(pane) && hasEmptyComposer(pane),
          5_000,
        );
        await session.sendLiteral("composer-after-noop");
        await session.waitForText("composer-after-noop", 5_000);
        expect(session.paneStatus()).toEqual({ dead: false, status: null });
        expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
      } catch (error) {
        tempDirs.splice(tempDirs.indexOf(launched.root), 1);
        writeFileSync(join(launched.root, "failure.scrollback.ansi"), await session.captureFullScrollbackEscapes());
        console.error(`no-op evidence retained: ${launched.root}`);
        throw error;
      }
    },
    TIMEOUT,
  );

  test(
    "/undo reports the exact empty state",
    async () => {
      session = (await launchNoKeyAndWait()).terminal;
      await session.sendText("/undo");
      const pane = await session.waitForText("Nothing to undo.", 5_000);
      expect(pane).toContain("Nothing to undo.");
    },
    TIMEOUT,
  );

  test(
    "/permissions shows state before switching usage and leaves a live composer",
    async () => {
      const launched = await launchNoKeyAndWait();
      session = launched.terminal;

      await session.sendText("/permissions");
      await session.waitForText("usage: /permissions [ask|auto|full-access|reset]", 5_000);
      const scrollback = await session.captureFullScrollback();
      const statusIndex = scrollback.search(/^ +Mode +(?:ask|auto)$/m);
      const usageIndex = scrollback.indexOf(
        "usage: /permissions [ask|auto|full-access|reset]",
      );
      expect(statusIndex).toBeGreaterThanOrEqual(0);
      expect(usageIndex).toBeGreaterThan(statusIndex);

      await session.sendLiteral("composer-still-usable");
      const pane = await session.waitForText("composer-still-usable", 5_000);
      expect(pane).toContain("composer-still-usable");
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "compact status notice preserves native scrollback",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-status-compact-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.reirintape");
      mkdirSync(home);
      mkdirSync(workspace);
      tempDirs.push(root);
      gateway = startFakeProvider([]);

      session = await TmuxSession.create({
        cmd: [REIRIN_BIN, ...debugArgs({ record: tapePath, recordInput: true })].map(shellQuote).join(" "),
        cwd: workspace,
        stderrPath,
        isolated: true,
        width: 60,
        height: 12,
        minimumHistoryLines: 2000,
        env: {
          ...gateway.env(home, { permission_mode: "auto" }),
          NO_COLOR: "1",
        },
      });
      await session.waitForComposer(10_000);
      expect((await session.captureFullScrollback()).split("Type a request below to get started.")).toHaveLength(2);

      await session.sendText("/status");
      await session.waitForText(/^ +Workspace +\//m, 5_000);
      await session.waitForComposer(5_000);
      const scrollback = await session.captureFullScrollback();

      for (const field of [
        "Type a request below to get started.",
        "configured provider",
        "Permissions  auto",
      ]) {
        expect(scrollback.split(field)).toHaveLength(2);
      }
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(5_000)).toBe(true);
      session = null;

      const replay = JSON.parse(execFileSync(REIRIN_BIN, ["replay", tapePath, "--json"], {
        encoding: "utf8",
        env: inheritedEnv(),
      }));
      expect(replay.frame_count).toBeGreaterThan(0);
      expect(replay.stdout_bytes).toBeGreaterThan(0);
    },
    TIMEOUT,
  );

  test(
    "Planner refreshes per tool-start step",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-planner-independent-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home);
      mkdirSync(workspace);
      tempDirs.push(root);
      writeFileSync(join(workspace, "plan.txt"), "planner refresh fixture\n");
      const releaseTool = Promise.withResolvers<void>();
      const releaseFinal = Promise.withResolvers<void>();
      let rootCalls = 0;
      gateway = startDynamicFakeProvider(async () => {
        if (++rootCalls === 1) {
          await releaseTool.promise;
          return fakeProviderToolCall("planner_read", "read_file", { path: "plan.txt" });
        }
        await releaseFinal.promise;
        return fakeProviderFinalText("INDEPENDENT_PLANNER_FINISHED");
      });
      try {
        session = await TmuxSession.create({
          cwd: workspace, stderrPath, isolated: true,
          env: gateway.env(home, {
            tool_call_mode: "native",
            permission_mode: "auto",
            progress_tracker: true,
          }),
        });
        await session.waitForComposer(10_000);
        await session.sendText("Read plan.txt and report the result");
        await session.waitForPane(() => rootCalls === 1 && gateway!.plannerRequests.length === 1, 10_000);
        releaseTool.resolve();
        // Hold the second root request so this cannot be an end-of-turn assessment.
        // The planner's 3-second coalescing gap is intentionally not bypassed.
        await session.waitForPane(() => rootCalls === 2 && gateway!.plannerRequests.length === 2, 10_000);
        expect(gateway.requests).toHaveLength(2);
        releaseFinal.resolve();
        await session.waitForText("INDEPENDENT_PLANNER_FINISHED", 10_000);
        await session.waitForComposer(5_000);
        expect(session.paneStatus()).toEqual({ dead: false, status: null });
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        releaseTool.resolve();
        releaseFinal.resolve();
      }
    },
    TIMEOUT,
  );

  test("the root reply streams while the planner is still working", async () => {
    const root = mkdtempSync(join(tmpdir(), "reirin-planner-reply-guidance-"));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(home);
    mkdirSync(workspace);
    tempDirs.push(root);
    const releasePlanner = Promise.withResolvers<void>();
    const releaseRoot = Promise.withResolvers<void>();
    const answer = "The fixture is ready and confirmed.";
    let rootCalls = 0;
    gateway = startDynamicFakeProvider(async () => {
      if (++rootCalls !== 1) return new Response("unexpected root request", { status: 500 });
      await releaseRoot.promise;
      // End the paragraph explicitly: a partial Markdown line retains its
      // last word until the turn settles, which requires the planner.
      return fakeProviderFinalText(`${answer}\n\n`);
    }, {
      plannerResponse: async () => {
        await releasePlanner.promise;
        return fakeProviderFinalText(JSON.stringify({
          goal: "Confirm the fixture", new_goal: false,
          steps: [{ key: "confirm", intent: "Confirm the fixture", after: [], state: "active", points: 1 }],
          decision: { action: "blocked", reason: "The fixture has no further user request." },
        }));
      },
    });
    try {
      session = await TmuxSession.create({
        cwd: workspace, stderrPath, isolated: true,
        env: gateway.env(home, { language: "zh", permission_mode: "full-access", progress_tracker: true }),
      });
      await session.waitForComposer(10_000);
      await session.sendText("Answer in English, please. Confirm the fixture is ready.");
      // The root request must start while the planner response is still held.
      await session.waitForPane(() => rootCalls === 1 && gateway!.plannerRequests.length === 1, 10_000);
      releaseRoot.resolve();
      await session.waitForText(answer, 10_000);
      releasePlanner.resolve();
      await session.waitForStableComposer(5_000);
      expect(await session.captureFullScrollback()).toContain(answer);
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.body).toContain("Use Chinese unless the user explicitly requests another language.");
      expect(gateway.requests[0]!.body).not.toContain("The previous candidate used another language");
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      releasePlanner.resolve();
      releaseRoot.resolve();
    }
  }, TIMEOUT);

  test(
    "diffusion text setting settles the streamed reply to its exact text",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "reirin-diffusion-text-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home);
      mkdirSync(workspace);
      tempDirs.push(root);
      const paragraphs = [
        "DIFFUSION_ALPHA Streamed reply text resolves in place.",
        "DIFFUSION_BETA Wide cells keep their columns: 宽字符保持对齐",
        "DIFFUSION_OMEGA The final paragraph closes the reply.",
      ];
      // Each paragraph arrives in two deltas; the gap outlasts one span's settle window.
      const chunks = paragraphs.flatMap((text, index) => {
        const tail = index + 1 < paragraphs.length ? "\n\n" : "";
        return [text.slice(0, 20), `${text.slice(20)}${tail}`];
      });
      expect(chunks.join("")).toBe(paragraphs.join("\n\n"));
      let replyStarted = false;
      gateway = startDynamicFakeProvider(() => {
        replyStarted = true;
        return delayedFakeProviderFinalText(chunks, 400);
      });
      session = await TmuxSession.create({
        cwd: workspace, stderrPath, isolated: true,
        env: gateway.env(home, {
          diffusion_text: true, animations: "full",
          tool_call_mode: "native",
        }),
      });
      await session.waitForComposer(10_000);
      await session.sendText("Describe the module layout");

      // Mid-stream: the first paragraph shows its exact text before the last one arrives.
      const midStream = await session.waitForPane((pane) =>
        pane.includes(paragraphs[0]!) && !pane.includes("DIFFUSION_OMEGA"), 10_000);
      expect(replyStarted).toBe(true);
      expect(midStream).toContain("esc esc to interrupt");

      await session.waitForPane((pane) =>
        pane.includes(paragraphs[2]!) && !pane.includes("esc esc to interrupt"), 10_000);
      const settled = await session.waitForStableComposer(10_000);
      const visibleRows = settled.split("\n").map((line) => line.trim());
      expect(visibleRows.join("\n")).toContain(`● ${paragraphs[0]}\n\n${paragraphs[1]}\n\n${paragraphs[2]}`);

      // Committed scrollback holds each real paragraph exactly once.
      const scrollback = await session.captureFullScrollback();
      const rows = scrollback.split("\n").map((line) => line.trim());
      expect(rows.join("\n")).toContain(`● ${paragraphs[0]}\n\n${paragraphs[1]}\n\n${paragraphs[2]}`);
      for (const marker of ["DIFFUSION_ALPHA", "DIFFUSION_BETA", "DIFFUSION_OMEGA"]) {
        expect(rows.filter((line) => line.includes(marker))).toHaveLength(1);
      }
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.unexpectedRequests.filter(({ method, path }) =>
        method !== "GET" || path !== "/v1/models"
      )).toEqual([]);
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "unknown and removed commands show errors",
    async () => {
      session = (await launchNoKeyAndWait()).terminal;
      for (const [index, command] of [
        "/foo",
        "/changes",
        "/pr",
        "/issue",
        "/history",
        "/rules",
        "/models",
      ].entries()) {
        await session.sendLiteral(command);
        if (command === "/pr") {
          // Enter accepts the highlighted /provider suggestion until the picker closes.
          const providerRow = /^\s*❯[ \t]+\/provider(?:[ \t]|$)/m;
          await session.waitForPane((pane) => providerRow.test(pane));
          session.sendKeysImmediate(["Escape"]);
          await session.waitForPane((pane) =>
            composerContains(pane, command) && !providerRow.test(pane)
          );
        }
        await session.sendKeys("Enter");
        const expectedCount = index + 1;
        const deadline = Date.now() + 5_000;
        let scrollback = "";
        while (Date.now() < deadline) {
          scrollback = await session.captureFullScrollback();
          const actualCount = scrollback.split("Unknown command. Try /help.").length - 1;
          if (actualCount >= expectedCount) break;
          await Bun.sleep(50);
        }
        expect(
          scrollback.split("Unknown command. Try /help.").length - 1,
        ).toBe(expectedCount);
      }
    },
    TIMEOUT,
  );
});
