import { afterEach, describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { REIRIN_BIN } from "../evals/eval-helpers";
import {
  chatContentText,
  composerContains,
  type ChatCompletionsRequest,
  debugArgs,
  type FakeProvider,
  fakeProviderFinalText,
  fakeProviderToolCall,
  fakeShellRun,
  hasEmptyComposer,
  heldFakeProviderFinalText,
  parseChatRequest,
  startDynamicFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { findActiveFileApprovalBlock } from "./tui-render-assertions";

const TIMEOUT = 20_000;
const TEST_TIMEOUT = 180_000;
const WIDE = { cols: 120, rows: 36 } as const;
const NARROW = { cols: 60, rows: 20 } as const;
// No Party sidebar at this size: actor names belong to the map/selected actor.
const MAP_ONLY = { cols: 86, rows: 24 } as const;
const PROMPT = "CREW_FIXTURE_RUN_THE_TESTS";
const FINAL_TEXT = "CREW_FIXTURE_TURN_DONE";
// Quadrant renderer: any glyph of the block-element set is a scene pixel.
const HALF_BLOCK_GLYPHS = /[\u2580-\u259f]/;
// When set, save tapes, pane grids, and synthetic native fixture data here.
const EVIDENCE_DIR = process.env.E2E_PANE_DUMP;

function reirinCommand(...args: string[]): string {
  return [REIRIN_BIN, ...args].map((arg) => `'${arg.replaceAll("'", "'\\''")}'`).join(" ");
}

// `test` sleeps 3 s and fails until ok.txt exists. Once ok.txt exists it also
// waits for release.flag, so the view can be inspected while the passing run
// is still in flight without racing the sleep.
const MAKEFILE = [
  "test:",
  "\t@sleep 3",
  "\t@while [ -f ok.txt ] && [ ! -f release.flag ]; do sleep 0.05; done",
  "\t@test -f ok.txt",
  "",
].join("\n");

// Field view of one `/crew --json` notice. The notice hard-wraps anywhere, even
// inside keys, numbers, and labels, so fields are read from whitespace-free
// text; keys, numbers, achievement ids, and workspace paths carry no spaces.
type CrewSnapshot = {
  /** Whitespace-free text of this one snapshot, for complete-fragment checks. */
  compact: string;
  level: number;
  xp: number;
  counters: Record<string, number>;
  achievements: Array<{ id: string; unlocked_at_ms: number }>;
};

const CREW_MARKER = "{\"kind\":\"crew\",";

type ChildRegistry = {
  children: Array<{
    id: string;
    phase: string;
    active: { id: string } | null;
    last_outcome: string | null;
    work_generation: number;
    persistent: { agent: string } | null;
  }>;
};

let sessions: TmuxSession[] = [];
let provider: FakeProvider | null = null;
let root: string | null = null;
let releaseFinal: (() => void) | null = null;

afterEach(async () => {
  releaseFinal?.();
  releaseFinal = null;
  for (const session of sessions) await session.kill();
  sessions = [];
  provider?.stop();
  provider = null;
  if (root) {
    if (EVIDENCE_DIR !== undefined) {
      mkdirSync(EVIDENCE_DIR, { recursive: true });
      cpSync(root, join(EVIDENCE_DIR, basename(root)), { recursive: true });
    }
    rmSync(root, { recursive: true, force: true });
    root = null;
  }
});

function toolResultText(request: ChatCompletionsRequest, toolCallId: string): string | undefined {
  const message = request.messages.find((candidate) =>
    candidate.role === "tool" && candidate.tool_call_id === toolCallId
  );
  return message === undefined ? undefined : chatContentText(message.content);
}

function alternateScreenOn(session: TmuxSession): boolean {
  return execFileSync(
    "tmux",
    ["display-message", "-p", "-t", session.name, "#{alternate_on}"],
    { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
  ).trim() === "1";
}

function saveEvidence(name: string, grid: string[]): void {
  if (EVIDENCE_DIR === undefined) return;
  mkdirSync(EVIDENCE_DIR, { recursive: true });
  writeFileSync(join(EVIDENCE_DIR, name), `${grid.join("\n")}\n`);
}

function crewFilePath(home: string, workspace: string): string {
  const hex = createHash("sha256").update(workspace.replace(/\/+$/, "")).digest("hex");
  return join(home, ".reirin", "crew", `${hex}.json`);
}

function compactText(text: string): string {
  return text.replace(/\s+/g, "");
}

/** The newest snapshot once it is appended after `before` earlier ones and closed. */
function newestCrewSnapshot(scrollback: string, before: number): string | null {
  const parts = compactText(scrollback).split(CREW_MARKER);
  if (parts.length - 1 <= before) return null;
  const tail = parts[parts.length - 1];
  const candidate = CREW_MARKER + tail;
  let depth = 0;
  let quoted = false;
  let escaped = false;
  for (let index = 0; index < candidate.length; index++) {
    const byte = candidate[index];
    if (quoted) {
      if (escaped) escaped = false;
      else if (byte === "\\") escaped = true;
      else if (byte === '"') quoted = false;
    } else if (byte === '"') quoted = true;
    else if (byte === "{" || byte === "[") depth++;
    else if (byte === "}" || byte === "]") {
      depth--;
      if (depth === 0) return candidate.slice(0, index + 1);
    }
  }
  return null;
}

function crewField(compact: string, pattern: RegExp, name: string): string[] {
  const match = pattern.exec(compact);
  if (match === null) throw new Error(`crew snapshot lacks ${name}: ${compact}`);
  return match.slice(1);
}

async function crewJson(session: TmuxSession): Promise<CrewSnapshot> {
  await session.waitForStableComposer(TIMEOUT);
  // A settled-resize replay rewrites history at the new width and can drop an
  // older snapshot's head after the composer settles, so the baseline count
  // waits for the whole scrollback to hold still for longer than reirin's
  // 100 ms resize debounce.
  const settled = await session.waitForStableScrollback(() => true, TIMEOUT, 250);
  const before = compactText(settled).split(CREW_MARKER).length - 1;
  await session.sendText("/crew --json");
  const scrollback = await session.waitForStableScrollback(
    (text) => newestCrewSnapshot(text, before) !== null,
    TIMEOUT,
  );
  expect(alternateScreenOn(session)).toBe(false);
  const compact = newestCrewSnapshot(scrollback, before)!;
  const [level, xp] = crewField(compact, /"level":(\d+),"xp":(\d+),/, "level/xp");
  const [counters] = crewField(compact, /"counters":(\{[^{}]*\})/, "counters");
  const [achievements] = crewField(compact, /"achievements":(\[[^\]]*\])/, "achievements");
  return {
    compact,
    level: Number(level),
    xp: Number(xp),
    counters: JSON.parse(counters) as Record<string, number>,
    achievements: JSON.parse(achievements) as CrewSnapshot["achievements"],
  };
}

async function quitCleanly(session: TmuxSession, stderrPath: string): Promise<void> {
  await session.sendText("/quit");
  await session.waitForPane(() => session.paneStatus().dead, TIMEOUT);
  expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}

function childRegistryPath(home: string): string | undefined {
  const sessionsPath = join(home, ".reirin", "sessions");
  if (!existsSync(sessionsPath)) return undefined;
  return readdirSync(sessionsPath)
    .map((id) => join(sessionsPath, id, "subagent", "children.json"))
    .find((file) => existsSync(file));
}

function subagentActions(request: ChatCompletionsRequest): string[] {
  const schema = request.tools?.find((tool) => tool.function.name === "subagent")?.function.parameters;
  const branches = schema?.properties?.request?.oneOf as
    | Array<{ properties?: { action?: { enum?: string[] } } }>
    | undefined;
  return branches?.flatMap((branch) => branch.properties?.action?.enum ?? []) ?? [];
}

// The selected card title is `name  Class`; nameplates read `name Lv N  ● state`.
function selectedActor(pane: string, name: "main" | "reviewer"): boolean {
  return new RegExp(`\\b${name} {2,}(?:Knight|Mercenary)\\b`).test(pane);
}

// Detail fields are aligned `label  value` columns.
function field(pane: string, label: string, value: string): boolean {
  const escape = (text: string) => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(`${escape(label)} {2,}${escape(value)}`).test(pane);
}

// The selected card's stats line: glyph and state word, then two-space values.
const TOOL_AT_LAB = /● tool {2}Alchemy Lab {2}\d+s/;

async function openCrewMap(session: TmuxSession): Promise<void> {
  await session.sendText("/crew");
  await session.waitForPane(() => alternateScreenOn(session), TIMEOUT);
  await session.sendKeys("1");
  await session.waitForPane((pane) => selectedActor(pane, "main"), TIMEOUT);
}

async function selectReviewerOnMap(session: TmuxSession): Promise<void> {
  // Main runs a tool and reviewer thinks; `n` cycles working employees in
  // roster order, past the off-duty side agents.
  await session.sendKeys("1");
  await session.waitForPane((pane) => pane.includes("reviewer"), TIMEOUT);
  await session.sendKeys("n");
  await session.waitForPane((pane) => selectedActor(pane, "reviewer"), TIMEOUT);
}

describe.skipIf(!tmuxAvailable())("tui: /crew view", () => {
  test(
    "a fixed test turn shows fortress facilities and states, awards verified XP, persists per workspace, and restores the terminal",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-crew-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const otherWorkspace = join(root, "other-workspace");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace);
      mkdirSync(otherWorkspace);
      writeFileSync(join(workspace, "Makefile"), MAKEFILE);

      const finalHold = heldFakeProviderFinalText();
      releaseFinal = () => finalHold.release(FINAL_TEXT);
      let secondMakeServed = false;
      let finalRequested = false;
      provider = startDynamicFakeProvider((body) => {
        const request = parseChatRequest(body);
        if (toolResultText(request, "crew_make_fail") === undefined) {
          return fakeShellRun("crew_make_fail", "make test");
        }
        if (toolResultText(request, "crew_write_ok") === undefined) {
          return fakeProviderToolCall("crew_write_ok", "write_file", { path: "ok.txt", content: "ok\n" });
        }
        if (toolResultText(request, "crew_make_pass") === undefined) {
          secondMakeServed = true;
          return fakeShellRun("crew_make_pass", "make test");
        }
        finalRequested = true;
        return finalHold.response;
      }, { serveModelCatalog: true });
      // The fake provider routes planner requests separately from the scripted turn.
      // The scene and its SGR colors are asserted, so an inherited NO_COLOR must not reach the pane.
      const env = {
        ...provider.env(home, { permission_mode: "full-access", animations: "off", yolo_acknowledged: true, progress_tracker: true }),
        NO_COLOR: undefined,
      };
      const recordArgs = EVIDENCE_DIR === undefined ? [] : debugArgs({
        record: join(EVIDENCE_DIR, "crew.reirintape"),
        debugRecordSilentBanner: true,
      });
      if (EVIDENCE_DIR !== undefined) mkdirSync(EVIDENCE_DIR, { recursive: true });

      const stderrPath = join(root, "stderr.log");
      const s = await TmuxSession.create({
        cmd: reirinCommand(...recordArgs),
        remainOnExit: true,
        cwd: workspace,
        env,
        stderrPath,
        width: WIDE.cols,
        height: WIDE.rows,
      });
      sessions.push(s);
      await s.waitForStableComposer(TIMEOUT);
      expect(alternateScreenOn(s)).toBe(false);

      // 1. make test fails, ok.txt is written, make test runs again.
      await s.sendText(PROMPT);
      // The provider flag has no event; the helper's pane waiter polls it with a pane dump on timeout.
      await s.waitForPane(() => secondMakeServed, TIMEOUT);
      expect(existsSync(join(workspace, "ok.txt"))).toBe(true);
      const beforeOpen = await s.capturePaneGrid();
      const promptRows = beforeOpen.filter((line) => line.includes(PROMPT)).map((line) => line.trimEnd());
      expect(promptRows.length).toBeGreaterThan(0);

      // 2. /crew during the running command: the Knight is at the Alchemy Lab.
      await s.sendText("/crew");
      await s.waitForPane(() => alternateScreenOn(s), TIMEOUT);
      const fortress = await s.waitForPane(
        (pane) => pane.includes("Alchemy Lab") && pane.includes("Lv 1") && /\bmain\b/.test(pane) && /\btool\b/.test(pane),
        TIMEOUT,
      );
      expect(fortress).toMatch(HALF_BLOCK_GLYPHS);
      expect(await s.capturePaneEscapes()).toMatch(/\x1b\[(?:[0-9]+;)*(?:3[0-7]|4[0-7]|9[0-7]|10[0-7]|38;|48;)[0-9;]*m/);
      saveEvidence("crew-fortress-120x36.txt", await s.capturePaneGrid());
      // The selected card's stats line carries state, facility, and elapsed time.
      await s.waitForPane((pane) => TOOL_AT_LAB.test(pane), TIMEOUT);
      // Enter grows the card in place; Esc returns to the compact card.
      await s.sendKeys("Enter");
      await s.waitForPane((pane) => TOOL_AT_LAB.test(pane) && pane.includes("shell make test"), TIMEOUT);
      await s.resizeWindow(150, 44);
      await s.waitForPane((pane) => TOOL_AT_LAB.test(pane) && HALF_BLOCK_GLYPHS.test(pane), TIMEOUT);
      const detailGrid = (await s.capturePaneGrid()).join("\n");
      saveEvidence("crew-detail-150x44.txt", detailGrid.split("\n"));
      await s.sendKeys("Escape");
      await s.waitForPane((pane) => pane !== detailGrid && /\bmain\b/.test(pane) && pane.includes("Enter details"), TIMEOUT);
      saveEvidence("crew-fortress-150x44.txt", await s.capturePaneGrid());
      // n keeps the only working actor selected and the view open.
      await s.sendKeys("n");
      await s.waitForPane((pane) => selectedActor(pane, "main"), TIMEOUT);
      expect(alternateScreenOn(s)).toBe(true);
      await s.resizeWindow(WIDE.cols, WIDE.rows);

      // Existing pages keep their order, while the scene remains available on Fortress.
      await s.sendKeys("2");
      const party = await s.waitForPane((pane) => pane.includes("Knight") && pane.includes("Party"), TIMEOUT);
      expect(party).toContain("main");
      await s.sendKeys("3");
      // With no checklist the empty Objectives heading is omitted.
      const quests = await s.waitForPane((pane) => pane.includes("no checklist") && !pane.includes("Objectives"), TIMEOUT);
      expect(quests).toContain("Quests");
      await s.sendKeys("4");
      const hall = await s.waitForPane((pane) => pane.includes("Fortress unlocks") && pane.includes("Achievements"), TIMEOUT);
      expect(hall).toContain("First Green");
      await s.sendKeys("Tab");
      const cemetery = await s.waitForPane((pane) => pane.includes("No retired agents yet"), TIMEOUT);
      expect(cemetery).toContain("Cemetery");
      await s.sendKeys("Tab");
      await s.waitForPane((pane) => selectedActor(pane, "main") && pane.includes("Alchemy Lab"), TIMEOUT);
      await s.sendKeys("BTab");
      await s.waitForPane((pane) => pane.includes("No retired agents yet"), TIMEOUT);
      await s.sendKeys("1");
      await s.waitForPane(
        (pane) => pane !== hall && pane.includes("Alchemy Lab") && HALF_BLOCK_GLYPHS.test(pane),
        TIMEOUT,
      );

      // Panning changes the scene; f restores the selected-character follow view.
      const followGrid = (await s.capturePaneGrid()).join("\n");
      await s.sendKeys("a");
      const panned = await s.waitForPane(
        (pane) => pane !== followGrid && pane.includes("Alchemy Lab") && HALF_BLOCK_GLYPHS.test(pane),
        TIMEOUT,
      );
      await s.sendKeys("f");
      await s.waitForPane(
        (pane) => pane !== panned && pane.includes("Alchemy Lab") && HALF_BLOCK_GLYPHS.test(pane),
        TIMEOUT,
      );
      for (const key of ["w", "s", "d"]) {
        await s.sendKeys(key);
        await s.waitForPane((pane) => pane.includes("Alchemy Lab") && HALF_BLOCK_GLYPHS.test(pane), TIMEOUT);
      }

      // At 60×20 the simplified outpost still paints half-block pixels and the selected facility.
      await s.resizeWindow(NARROW.cols, NARROW.rows);
      expect(s.paneSize()).toEqual({ cols: NARROW.cols, rows: NARROW.rows });
      await s.waitForPane(
        (pane) => pane.includes("Alchemy Lab") && HALF_BLOCK_GLYPHS.test(pane),
        TIMEOUT,
      );
      expect(alternateScreenOn(s)).toBe(true);
      saveEvidence("crew-outpost-60x20.txt", await s.capturePaneGrid());
      await s.sendKeys("Enter");
      // The facility is optional metadata: shown whole when it fits, else dropped.
      await s.waitForPane((pane) => /● tool {2}(?:Alchemy Lab {2})?\d+s/.test(pane) && pane.includes("shell make test"), TIMEOUT);
      saveEvidence("crew-detail-60x20.txt", await s.capturePaneGrid());
      // A page key leaves the detail; Esc followed by a digit would read as Alt.
      await s.sendKeys("5");
      await s.waitForPane((pane) => pane.includes("No retired agents yet"), TIMEOUT);
      saveEvidence("crew-cemetery-60x20.txt", await s.capturePaneGrid());
      await s.resizeWindow(150, 44);
      await s.waitForPane((pane) => pane.includes("No retired agents yet"), TIMEOUT);
      saveEvidence("crew-cemetery-150x44.txt", await s.capturePaneGrid());
      await s.sendKeys("1");
      await s.resizeWindow(NARROW.cols, NARROW.rows);
      await s.waitForPane((pane) => pane.includes("Alchemy Lab") && HALF_BLOCK_GLYPHS.test(pane), TIMEOUT);
      await s.resizeWindow(WIDE.cols, WIDE.rows);
      await s.waitForPane(
        (pane) => pane.includes("Alchemy Lab") && HALF_BLOCK_GLYPHS.test(pane),
        TIMEOUT,
      );

      // 3. The passing run and the released final text finish the turn.
      writeFileSync(join(workspace, "release.flag"), "");
      await s.waitForPane(() => finalRequested, TIMEOUT);
      releaseFinal();
      await s.waitForPane((pane) => /\bmain\b/.test(pane) && /\bdone\b/.test(pane), TIMEOUT);
      await s.sendKeys("4");
      const hallAfterTurn = await s.waitForPane(
        (pane) => pane.includes("Achievements") && pane.includes("Fortress unlocks") && pane.includes("First Green") && pane.includes("Bug Squasher") && pane.includes("Fix 5 tests"),
        TIMEOUT,
      );
      expect(hallAfterTurn).toContain("First Green");
      expect(hallAfterTurn).toContain("Bug Squasher");
      expect(hallAfterTurn).toContain("Fix 5 tests");
      saveEvidence("crew-hall-120x36.txt", await s.capturePaneGrid());

      await s.sendKeys("3");
      const questsAfterTurn = await s.waitForPane(
        (pane) => pane.includes("Completed deeds") && pane.includes("+50") && pane.includes("+10") && pane.includes("+2") && pane.includes("make test"),
        TIMEOUT,
      );
      expect(questsAfterTurn).toContain("+50");
      expect(questsAfterTurn).toContain("+10");
      expect(questsAfterTurn).toContain("+2");
      expect(questsAfterTurn).toContain("make test");
      saveEvidence("crew-quests-120x36.txt", await s.capturePaneGrid());

      // 4. q restores the main screen, the composer, and the transcript.
      await s.sendKeys("q");
      await s.waitForPane(() => !alternateScreenOn(s), TIMEOUT);
      const restored = await s.waitForStableComposer(TIMEOUT);
      expect(hasEmptyComposer(restored)).toBe(true);
      await s.sendLiteral("crew composer check");
      await s.waitForPane((pane) => composerContains(pane, "crew composer check"), TIMEOUT);
      await s.sendKeys("C-u");
      await s.waitForPane(hasEmptyComposer, TIMEOUT);
      const scrollback = await s.captureFullScrollback();
      for (const row of promptRows) expect(scrollback).toContain(row);
      expect(scrollback).toContain(FINAL_TEXT);
      expect(scrollback).not.toContain("Alchemy Lab");

      // Reopen a freshly allocated view, then exercise the other close key.
      await openCrewMap(s);
      await s.sendKeys("Escape");
      await s.waitForPane(() => !alternateScreenOn(s), TIMEOUT);
      await s.waitForStableComposer(TIMEOUT);

      // 5. 50 (test fixed) + 2 (committed ok.txt) + 10 (turn completed).
      const file = crewFilePath(home, workspace);
      // The worker flushes at turn finalization; the pane waiter polls the file with a dump on timeout.
      await s.waitForPane(() => existsSync(file), TIMEOUT);
      expect(statSync(file).mode & 0o777).toBe(0o600);
      const saved = JSON.parse(readFileSync(file, "utf8"));
      expect(saved.schema_version).toBe(1);
      expect(saved.workspace_root).toBe(workspace);
      expect(saved.xp).toBe(62);
      expect(saved.counters).toMatchObject({ tests_fixed: 1, files_committed: 1, turns_completed: 1, approvals_granted: 0 });
      expect(saved.achievements.map((item: { id: string }) => item.id)).toContain("first_green");
      expect(saved.recent_awards).toContainEqual(expect.objectContaining({ kind: "test_fixed", xp: 50, label: "make test" }));
      const snapshot = await crewJson(s);
      expect(snapshot.compact).toContain(compactText(`"workspace_root":${JSON.stringify(workspace)},`));
      expect(snapshot.xp).toBe(62);
      expect(snapshot.level).toBe(1);
      expect(snapshot.counters).toMatchObject({ tests_fixed: 1, files_committed: 1, turns_completed: 1, approvals_granted: 0 });
      expect(snapshot.achievements.map((item) => item.id)).toContain("first_green");
      expect(snapshot.compact).toContain(compactText("{\"kind\":\"test_fixed\",\"xp\":50,\"label\":\"make test\","));
      await quitCleanly(s, stderrPath);

      const dumbStderr = join(root, "term-dumb-stderr.log");
      const dumb = await TmuxSession.create({
        remainOnExit: true,
        cwd: workspace,
        env: { ...env, TERM: "dumb" },
        stderrPath: dumbStderr,
        width: NARROW.cols,
        height: NARROW.rows,
      });
      sessions.push(dumb);
      await dumb.waitForStableComposer(TIMEOUT);
      await dumb.sendText("/crew");
      await dumb.waitForPane(() => alternateScreenOn(dumb), TIMEOUT);
      await dumb.waitForPane((pane) => pane.includes("main") && pane.includes("Barracks"), TIMEOUT);
      const textView = (await dumb.capturePaneGrid()).join("\n");
      expect(textView).toContain("main");
      expect(textView).toContain("Barracks");
      expect(textView).not.toMatch(HALF_BLOCK_GLYPHS);
      await dumb.sendKeys("q");
      await dumb.waitForPane(() => !alternateScreenOn(dumb), TIMEOUT);
      await quitCleanly(dumb, dumbStderr);

      // 6. A restart in the same workspace keeps the XP; another workspace starts at level 1.
      const resumedStderr = join(root, "restart-stderr.log");
      const restarted = await TmuxSession.create({
        remainOnExit: true,
        cwd: workspace, env, stderrPath: resumedStderr, width: WIDE.cols, height: WIDE.rows,
      });
      sessions.push(restarted);
      const again = await crewJson(restarted);
      expect(again.xp).toBe(62);
      expect(again.level).toBe(1);
      await quitCleanly(restarted, resumedStderr);

      const otherStderr = join(root, "other-stderr.log");
      const other = await TmuxSession.create({
        remainOnExit: true,
        cwd: otherWorkspace, env, stderrPath: otherStderr, width: WIDE.cols, height: WIDE.rows,
      });
      sessions.push(other);
      const fresh = await crewJson(other);
      expect(fresh.compact).toContain(compactText(`"workspace_root":${JSON.stringify(otherWorkspace)},`));
      expect(fresh.xp).toBe(0);
      expect(fresh.level).toBe(1);
      await quitCleanly(other, otherStderr);
      expect(existsSync(crewFilePath(home, otherWorkspace))).toBe(false);
      expect(JSON.parse(readFileSync(file, "utf8")).xp).toBe(62);
      expect(provider.unexpectedRequests).toEqual([]);
      expect(provider.plannerRequests.length).toBeGreaterThan(0);
    },
    TEST_TIMEOUT,
  );

  test(
    "agent-authored stones appear only at terminal, survive derivation and cold resume, and never revive a finished child",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-crew-cemetery-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace);
      const firstTask = "CREW_MEMORIAL_CHILD:first: check the bridge.";
      const branchTask = "CREW_MEMORIAL_CHILD:branch: inspect the inherited evidence.";
      const firstAnswer = "CREW_MEMORIAL_FIRST_DONE";
      const branchAnswer = "CREW_MEMORIAL_BRANCH_DONE";
      const rootAnswer = "CREW_MEMORIAL_ROOT_DONE";
      const report = {
        cause: "I chose to rest",
        bio: "I mapped the quiet bridge.",
        last_words: "Keep the gate lit.",
      };
      const firstHold = heldFakeProviderFinalText();
      const branchHold = heldFakeProviderFinalText();
      const rootHold = heldFakeProviderFinalText();
      let requestRevival!: (response: Response) => void;
      let startBranch!: (response: Response) => void;
      const revivalGate = new Promise<Response>((resolve) => { requestRevival = resolve; });
      const branchGate = new Promise<Response>((resolve) => { startBranch = resolve; });
      releaseFinal = () => {
        firstHold.release(firstAnswer);
        branchHold.release(branchAnswer);
        rootHold.release(rootAnswer);
        requestRevival(fakeProviderFinalText(rootAnswer));
        startBranch(fakeProviderFinalText(rootAnswer));
      };
      let reportAccepted = false;
      let firstCompleted = false;
      let branchStarted = false;
      let rootFinalRequested = false;
      let revivalResult: { ok: boolean; error_code?: string; result: string } | undefined;
      let forkResult: { ok: boolean; child_id: string } | undefined;
      const routeErrors: string[] = [];
      const action = (id: string, request: Record<string, unknown>) =>
        fakeProviderToolCall(id, "subagent", { request });
      const toolJson = (request: ChatCompletionsRequest, id: string) => {
        const text = toolResultText(request, id);
        if (text === undefined) throw new Error(`Missing tool result ${id}`);
        return JSON.parse(text) as {
          ok: boolean; error_code?: string; result: string; child_id: string; snapshot_id: string; pending?: boolean;
        };
      };
      // Nonblocking subagents: starting work returns a pending receipt, and the
      // child's actual outcome reaches the parent through root `wait` (or a host
      // `Subagent result` reminder). Wait until the answer is in the context.
      let waitsIssued = 0;
      const awaitOutcome = (request: ChatCompletionsRequest, body: string, callId: string, answer: string) => {
        expect(toolJson(request, callId)).toMatchObject({ ok: true, pending: true });
        if (body.includes(answer)) return undefined;
        const waits = request.messages.filter((message) => message.role === "tool" &&
          message.tool_call_id?.startsWith(`${callId}_wait_`)).length;
        waitsIssued += 1;
        return action(`${callId}_wait_${waits}`, { action: "wait" });
      };
      provider = startDynamicFakeProvider((body) => {
        try {
          const request = parseChatRequest(body);
          const actions = subagentActions(request);
          if (!actions.includes("run")) {
            expect(actions).toContain("memorial");
            // Forked history contains the old task and memorial. Only the last
            // explicit user-task marker identifies this child's own work.
            const task = request.messages.filter((message) => message.role === "user")
              .flatMap((message) => [...chatContentText(message.content).matchAll(/CREW_MEMORIAL_CHILD:(first|branch)\b/g)])
              .at(-1)?.[1];
            if (task === "branch") {
              expect(body).toContain(firstAnswer);
              expect(body).toContain(report.bio);
              branchStarted = true;
              return branchHold.response;
            }
            expect(task).toBe("first");
            if (toolResultText(request, "crew_memorial_report") === undefined) {
              return action("crew_memorial_report", { action: "memorial", ...report });
            }
            expect(toolJson(request, "crew_memorial_report")).toMatchObject({ ok: true });
            reportAccepted = true;
            return firstHold.response;
          }
          expect(actions).not.toContain("restore");
          if (toolResultText(request, "crew_memorial_branch") !== undefined) {
            const waiting = awaitOutcome(request, body, "crew_memorial_branch", branchAnswer);
            if (waiting !== undefined) return waiting;
            rootFinalRequested = true;
            return rootHold.response;
          }
          if (toolResultText(request, "crew_memorial_fork") !== undefined) {
            forkResult = toolJson(request, "crew_memorial_fork");
            expect(forkResult.ok).toBe(true);
            return branchGate;
          }
          if (toolResultText(request, "crew_memorial_snapshot") !== undefined) {
            const snapshot = toolJson(request, "crew_memorial_snapshot");
            expect(snapshot.ok).toBe(true);
            expect(snapshot.snapshot_id.length).toBeGreaterThan(0);
            return action("crew_memorial_fork", {
              action: "fork", snapshot: snapshot.snapshot_id, agent: "reviewer-branch",
            });
          }
          if (toolResultText(request, "crew_memorial_revive") !== undefined) {
            revivalResult = toolJson(request, "crew_memorial_revive");
            expect(revivalResult).toMatchObject({ ok: false, error_code: "child_finished" });
            return action("crew_memorial_snapshot", { action: "snapshot", agent: "reviewer" });
          }
          if (toolResultText(request, "crew_memorial_first") !== undefined) {
            const waiting = awaitOutcome(request, body, "crew_memorial_first", firstAnswer);
            if (waiting !== undefined) return waiting;
            firstCompleted = true;
            return revivalGate;
          }
          return action("crew_memorial_first", { action: "message", agent: "reviewer", message: firstTask });
        } catch (error) {
          routeErrors.push(String(error));
          return new Response("fixture route error", { status: 422 });
        }
      }, { serveModelCatalog: true, classifierDecision: "clear" });
      const env = {
        ...provider.env(home, { permission_mode: "full-access", animations: "off", yolo_acknowledged: true, progress_tracker: true }),
        // The Fortress selection card is a color scene; an inherited NO_COLOR hides it.
        NO_COLOR: undefined,
      };
      const recordArgs = EVIDENCE_DIR === undefined ? [] : debugArgs({
        record: join(EVIDENCE_DIR, "crew-cemetery.reirintape"),
        debugRecordSilentBanner: true,
      });
      if (EVIDENCE_DIR !== undefined) mkdirSync(EVIDENCE_DIR, { recursive: true });
      const s = await TmuxSession.create({
        cmd: reirinCommand(...recordArgs),
        remainOnExit: true,
        cwd: workspace, env, stderrPath,
        width: WIDE.cols, height: WIDE.rows,
      });
      sessions.push(s);
      await s.waitForStableComposer(TIMEOUT);
      await s.sendText("CREW_MEMORIAL_ROOT: delegate the bridge inspection.");
      await s.waitForPane(() => reportAccepted && childRegistryPath(home) !== undefined, TIMEOUT);
      const registryPath = childRegistryPath(home)!;
      const registry = (): ChildRegistry => JSON.parse(readFileSync(registryPath, "utf8"));
      const child = (name: string) => registry().children.find((entry) => entry.persistent?.agent === name)!;
      await s.waitForPane(() => child("reviewer")?.active != null, TIMEOUT);
      const original = child("reviewer");
      expect(registry().children).toHaveLength(1);
      await openCrewMap(s);
      await selectReviewerOnMap(s);
      await s.sendKeys("5");
      const beforeTerminal = await s.waitForPane((pane) => pane.includes("No retired agents yet"), TIMEOUT);
      expect(beforeTerminal).toContain("Cemetery");
      expect(beforeTerminal).not.toContain(report.cause);
      expect(beforeTerminal).not.toContain("reviewer");
      expect(firstCompleted).toBe(false);
      saveEvidence("crew-cemetery-active-120x36.txt", await s.capturePaneGrid());

      firstHold.release(firstAnswer);
      await s.waitForPane(() => firstCompleted && child("reviewer").active === null, TIMEOUT);
      expect(child("reviewer")).toMatchObject({ id: original.id, last_outcome: "completed" });
      const firstStone = await s.waitForPane((pane) =>
        pane.includes("Stones 1-1 of 1") && pane.includes("reviewer") && pane.includes(report.cause), TIMEOUT);
      expect(firstStone).toContain("completed");
      expect(firstStone).not.toContain("No self-report left");
      await s.sendKeys("Enter");
      const detail = await s.waitForPane((pane) => field(pane, "Bio (self)", report.bio), TIMEOUT);
      expect(field(detail, "Outcome", "✓ completed")).toBe(true);
      expect(field(detail, "Cause (self)", report.cause)).toBe(true);
      expect(field(detail, "Last words (self)", report.last_words)).toBe(true);
      expect(detail).not.toContain(firstTask);
      expect(detail).not.toContain(firstAnswer);
      saveEvidence("crew-cemetery-authored-120x36.txt", await s.capturePaneGrid());
      await s.sendKeys("Escape");
      expect(alternateScreenOn(s)).toBe(true);

      // A terminal identity cannot return. Fork a new idle identity instead;
      // neither the rejected message nor the untouched clone adds a stone.
      requestRevival(action("crew_memorial_revive", {
        action: "message", agent: "reviewer", message: "CREW_MEMORIAL_FORBIDDEN_REVIVAL",
      }));
      await s.waitForPane(() => revivalResult !== undefined && forkResult !== undefined, TIMEOUT);
      expect(revivalResult).toMatchObject({ ok: false, error_code: "child_finished" });
      await s.waitForPane(() => registry().children.length === 2, TIMEOUT);
      const branch = child("reviewer-branch");
      expect(branch.id).toBe(forkResult!.child_id);
      expect(branch.id).not.toBe(original.id);
      expect(branch).toMatchObject({ phase: "idle", active: null, work_generation: 0 });
      expect(child("reviewer")).toMatchObject({
        id: original.id, active: null, last_outcome: "completed", work_generation: original.work_generation,
      });
      await s.waitForPane((pane) => pane.includes("Stones 1-1 of 1") && pane.includes(report.cause), TIMEOUT);
      expect(branchStarted).toBe(false);

      startBranch(action("crew_memorial_branch", {
        action: "message", agent: "reviewer-branch", message: branchTask,
      }));
      await s.waitForPane(() => branchStarted && child("reviewer-branch").active != null, TIMEOUT);
      const whileDerivedActive = await s.waitForPane((pane) =>
        pane.includes("Stones 1-1 of 1") && pane.includes(report.cause), TIMEOUT);
      expect(whileDerivedActive).not.toContain("reviewer-branch");
      expect(child("reviewer").active).toBeNull();
      // Collection must also happen with crew closed. The derived child leaves
      // no report despite having the original memorial in its saved context.
      await s.sendKeys("q");
      await s.waitForPane(() => !alternateScreenOn(s), TIMEOUT);
      branchHold.release(branchAnswer);
      await s.waitForPane(() => rootFinalRequested && child("reviewer-branch").active === null, TIMEOUT);
      await openCrewMap(s);
      await s.waitForPane((pane) => selectedActor(pane, "main") &&
        !/\breviewer(?:-branch)?\s+○ idle\b/.test(pane), TIMEOUT);
      saveEvidence("crew-cemetery-terminal-party-120x36.txt", await s.capturePaneGrid());
      // Wide Party may retain terminal names, but not as reusable idle workers.
      // Exclude that sidebar before asserting absence from the fortress map.
      await s.resizeWindow(MAP_ONLY.cols, MAP_ONLY.rows);
      await s.waitForPane((pane) => selectedActor(pane, "main") && !pane.includes("reviewer"), TIMEOUT);
      await s.resizeWindow(WIDE.cols, WIDE.rows);
      await s.sendKeys("5");
      const twoStones = await s.waitForPane((pane) =>
        pane.includes("Stones 1-2 of 2") && pane.includes("reviewer-branch"), TIMEOUT);
      expect(twoStones).toContain("reviewer");
      expect(twoStones).toContain(report.cause);
      expect(child("reviewer-branch")).toMatchObject({ id: branch.id, last_outcome: "completed" });

      const showDetail = async (session: TmuxSession, authored: boolean) => {
        const current = await session.waitForPane((pane) => pane.includes("Stones 1-2 of 2"), TIMEOUT);
        if (field(current, "Outcome", "✓ completed")) await session.sendKeys("Escape");
        await session.waitForPane((pane) => pane.includes("Stones 1-2 of 2") &&
          pane.includes("reviewer-branch") && !field(pane, "Outcome", "✓ completed"), TIMEOUT);
        // The immutable entries were published original first, descendant last.
        // Home/End selects from the grid; it must never scroll an open detail.
        await session.sendKeys(authored ? "Home" : "End");
        await session.sendKeys("Enter");
        return session.waitForPane((pane) => field(pane, "Outcome", "✓ completed") &&
          (authored ? field(pane, "Bio (self)", report.bio) : pane.includes("No self-report left")), TIMEOUT);
      };
      const missing = await showDetail(s, false);
      expect(missing).toContain("reviewer-branch");
      expect(missing).not.toContain(report.bio);
      expect(missing).not.toContain(report.last_words);
      expect(missing).not.toContain(branchTask);
      expect(missing).not.toContain(branchAnswer);
      saveEvidence("crew-cemetery-no-report-120x36.txt", await s.capturePaneGrid());
      const retainedReport = await showDetail(s, true);
      expect(field(retainedReport, "Cause (self)", report.cause)).toBe(true);
      expect(field(retainedReport, "Bio (self)", report.bio)).toBe(true);
      expect(field(retainedReport, "Last words (self)", report.last_words)).toBe(true);
      saveEvidence("crew-cemetery-retained-authored-120x36.txt", await s.capturePaneGrid());
      await s.sendKeys("q");
      await s.waitForPane(() => !alternateScreenOn(s), TIMEOUT);
      rootHold.release(rootAnswer);
      await s.waitForText(rootAnswer, TIMEOUT);
      await s.waitForStableComposer(TIMEOUT);
      const requestsAtCompletion = provider.requests.length;
      // Six root responses plus each nonblocking `wait`, two original-child
      // responses, one derived response: the real binary must not ask a model
      // to manufacture an obituary.
      expect(waitsIssued).toBeGreaterThanOrEqual(2);
      expect(requestsAtCompletion).toBe(9 + waitsIssued);
      await quitCleanly(s, stderrPath);

      const resumedStderr = join(root, "resume-stderr.log");
      const resumed = await TmuxSession.create({
        remainOnExit: true,
        cmd: reirinCommand("--resume", "last"), cwd: workspace, env: { ...env, TERM: "dumb" },
        stderrPath: resumedStderr, width: NARROW.cols, height: NARROW.rows,
      });
      sessions.push(resumed);
      await resumed.waitForText(rootAnswer, TIMEOUT);
      await resumed.waitForStableComposer(TIMEOUT);
      await resumed.sendText("/crew");
      await resumed.waitForPane(() => alternateScreenOn(resumed), TIMEOUT);
      await resumed.sendKeys("5");
      const narrow = await resumed.waitForPane((pane) =>
        pane.includes("Stones 1-2 of 2") && pane.includes("reviewer-branch"), TIMEOUT);
      expect(narrow).not.toMatch(HALF_BLOCK_GLYPHS);
      const persistedReport = await showDetail(resumed, true);
      expect(field(persistedReport, "Cause (self)", report.cause)).toBe(true);
      expect(field(persistedReport, "Last words (self)", report.last_words)).toBe(true);
      saveEvidence("crew-cemetery-resumed-authored-60x20.txt", await resumed.capturePaneGrid());
      const persistedMissing = await showDetail(resumed, false);
      expect(persistedMissing).toContain("reviewer-branch");
      expect(persistedMissing).not.toContain(report.bio);
      saveEvidence("crew-cemetery-resumed-no-report-60x20.txt", await resumed.capturePaneGrid());
      await resumed.sendKeys("q");
      await resumed.waitForPane(() => !alternateScreenOn(resumed), TIMEOUT);
      expect(provider.requests).toHaveLength(requestsAtCompletion);
      expect(routeErrors).toEqual([]);
      expect(provider.unexpectedRequests).toEqual([]);
      expect(provider.plannerRequests.length).toBeGreaterThan(0);
      await quitCleanly(resumed, resumedStderr);
    },
    TEST_TIMEOUT,
  );

  test(
    "file approval preempts crew and reopen preserves project XP through close and resize",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-crew-approval-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace);
      const target = "crew-approval.txt";
      const approvedContent = "CREW_APPROVAL_SAVED_CONTENT\n";
      writeFileSync(join(workspace, target), "CREW_APPROVAL_ORIGINAL_CONTENT\n");
      let releaseEdit!: (response: Response) => void;
      const editGate = new Promise<Response>((resolve) => { releaseEdit = resolve; });
      const finalHold = heldFakeProviderFinalText();
      const finalText = "CREW_APPROVAL_ROOT_DONE";
      const editResponse = () => fakeProviderToolCall("crew_approval_write", "write_file", {
        path: target, content: approvedContent,
      });
      releaseFinal = () => {
        releaseEdit(editResponse());
        finalHold.release(finalText);
      };
      let editRequested = false;
      let finalRequested = false;
      provider = startDynamicFakeProvider((body) => {
        const request = parseChatRequest(body);
        if (!request.messages.some((message) =>
          message.role === "user" && chatContentText(message.content).includes("CREW_APPROVAL_RUN")
        )) return fakeProviderFinalText("CREW_APPROVAL_WARMUP_DONE");
        if (toolResultText(request, "crew_approval_write") === undefined) {
          editRequested = true;
          return editGate;
        }
        finalRequested = true;
        return finalHold.response;
      }, { serveModelCatalog: true, classifierDecision: "clear" });
      const s = await TmuxSession.create({
        remainOnExit: true,
        cwd: workspace,
        env: {
          ...provider.env(home, { permission_mode: "ask", animations: "off", progress_tracker: true }),
          NO_COLOR: undefined,
        },
        stderrPath,
        width: WIDE.cols,
        height: WIDE.rows,
      });
      sessions.push(s);
      await s.waitForStableComposer(TIMEOUT);
      await s.sendText("CREW_APPROVAL_WARMUP: finish one turn before the view opens.");
      await s.waitForText("CREW_APPROVAL_WARMUP_DONE", TIMEOUT);
      const warmup = await crewJson(s);
      expect(warmup.xp).toBeGreaterThan(0);
      await s.resizeWindow(MAP_ONLY.cols, MAP_ONLY.rows);
      await s.sendText("CREW_APPROVAL_RUN: update the prepared file.");
      await s.waitForPane(() => editRequested, TIMEOUT);
      await openCrewMap(s);

      // This is the exclusive file review, not an inline approval banner.
      // Do not close crew to make the review appear: preemption must do that.
      releaseEdit(editResponse());
      const review = await s.waitForPane((pane) => {
        const block = findActiveFileApprovalBlock(pane.split("\n"));
        return block !== null && block.text.includes(target) && block.text.includes(approvedContent.trim());
      }, TIMEOUT);
      expect(selectedActor(review, "main")).toBe(false);
      expect(alternateScreenOn(s)).toBe(true);
      await s.resizeWindow(WIDE.cols, WIDE.rows);
      await s.waitForPane((pane) => findActiveFileApprovalBlock(pane.split("\n")) !== null, TIMEOUT);
      await s.sendKeys("1");
      await s.waitForPane(() => finalRequested && !alternateScreenOn(s), TIMEOUT);
      expect(readFileSync(join(workspace, target), "utf8")).toBe(approvedContent);
      const approved = await crewJson(s);
      expect(approved.xp).toBeGreaterThanOrEqual(warmup.xp);
      expect(approved.counters.turns_completed).toBe(warmup.counters.turns_completed);

      for (const closeKey of ["q", "Escape"]) {
        await s.resizeWindow(MAP_ONLY.cols, MAP_ONLY.rows);
        await openCrewMap(s);
        await s.sendKeys("f");
        await s.sendKeys("Down");
        await s.resizeWindow(NARROW.cols, NARROW.rows);
        await s.waitForPane((pane) => selectedActor(pane, "main"), TIMEOUT);
        await s.sendKeys(closeKey);
        await s.waitForPane(() => !alternateScreenOn(s), TIMEOUT);
        await s.waitForStableComposer(TIMEOUT);
        // Restore the ordinary inline geometry after exercising narrow close.
        // Snapshot fields still hard-wrap; no oversized terminal is needed.
        await s.resizeWindow(WIDE.cols, WIDE.rows);
        const reopened = await crewJson(s);
        expect(reopened.xp).toBe(approved.xp);
        expect(reopened.counters).toEqual(approved.counters);
        expect(reopened.achievements).toEqual(approved.achievements);
      }
      finalHold.release(finalText);
      await s.waitForText(finalText, TIMEOUT);
      await s.waitForStableComposer(TIMEOUT);
      expect(provider.unexpectedRequests).toEqual([]);
      expect(provider.plannerRequests.length).toBeGreaterThan(0);
      await quitCleanly(s, stderrPath);
      expect(JSON.parse(readFileSync(crewFilePath(home, workspace), "utf8")).xp).toBeGreaterThanOrEqual(approved.xp);
    },
    TEST_TIMEOUT,
  );
});
