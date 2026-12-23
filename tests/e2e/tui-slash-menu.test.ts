import { matchesLog, readTelemetry } from "./telemetry-log";
import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync, execSync } from "node:child_process";
import {
  appendFileSync,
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
import { basename, join } from "node:path";
import { prepareTestHome, REIRIN_BIN, writeTestCredentials } from "../evals/eval-helpers";
import {
  chatContentText,
  chatCompletionSseText,
  composerContains,
  debugArgs,
  FAKE_PROVIDER_ID,
  FAKE_PROVIDER_KEY,
  fakeProviderFinalText,
  fakeProviderToolCall,
  hasEmptyComposer,
  heldFakeProviderFinalText,
  isComposerLine,
  parseChatRequest,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const SKIP = !tmuxAvailable();
const TIMEOUT = 30_000;
const TEST_TIMEOUT = 120_000;
const DIM_SGR = "\x1b[38;2;156;154;146m";

function shellQuote(value: string): string {
  return `'${value.replace(/'/g, `'\\''`)}'`;
}

// A menu cursor row leads with the `❯` caret, which marks selection with or
// without color.
function isSelectedMenuRow(line: string): boolean {
  return line.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "").trimStart().startsWith("❯ ");
}

let session: TmuxSession | null = null;
let gateway: ReturnType<typeof startFakeProvider> | null = null;
const workDirs: string[] = [];

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  gateway?.stop();
  gateway = null;
  for (const dir of workDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

// reirin refuses to start without a configured model provider; menu-only
// tests get an idle fake provider that fails any unexpected model turn.
function providerEnv(home: string): Record<string, string> {
  gateway ??= startFakeProvider([]);
  return gateway.env(home);
}

function isSlashCommandRow(line: string): boolean {
  const visible = line
    .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "")
    .trimStart();
  // The selected row leads with the `❯` caret.
  return visible.replace(/^❯ /, "").startsWith("/");
}

function capturePaneHistory(session: TmuxSession, start = -120): string {
  return execSync(`tmux capture-pane -t ${session.name} -p -S ${start}`, {
    stdio: "pipe",
    encoding: "utf-8",
  });
}

// Full motion eases a newly selected row's foreground from dim for the
// 120 ms `selection` tween (STANDARD.md, Animation); selection styling is
// read once the pane stops changing, after the tween's settle frame.
async function captureSettledEscapes(session: TmuxSession): Promise<string> {
  const deadline = Date.now() + 5_000;
  let previous = await session.capturePaneEscapes();
  let stableSince = Date.now();
  while (Date.now() < deadline) {
    await Bun.sleep(25);
    const current = await session.capturePaneEscapes();
    if (current !== previous) {
      previous = current;
      stableSince = Date.now();
    } else if (Date.now() - stableSince >= 200) {
      return current;
    }
  }
  throw new Error(`Timed out waiting for settled pane escapes.\nPane:\n${previous}`);
}

function runningBinaryTitle(workspace: string): string {
  const version = execFileSync(REIRIN_BIN, ["--version"], { encoding: "utf8" }).trim();
  expect(version).toMatch(/^(?:[0-9a-f]{12}|unknown)$/);
  return `reirin ${version} | ${basename(workspace)}`;
}

async function waitForPaneTitle(
  session: TmuxSession,
  expected: string,
  timeout: number,
): Promise<void> {
  const deadline = Date.now() + timeout;
  let latest = "";
  while (Date.now() < deadline) {
    latest = await session.paneTitle();
    if (latest === expected) return;
    await Bun.sleep(50);
  }
  throw new Error(`pane title never became ${expected}; last saw ${latest}`);
}

async function waitForSkillsMenu(session: TmuxSession, count: number): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    if (latest.join("\n").includes(`Skills ${count}`)) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for skills menu.\nPane:\n${latest.join("\n")}`);
}

async function waitForModelsMenu(session: TmuxSession, count: number): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    if (latest.join("\n").includes(`Models ${count}`)) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for models menu.\nPane:\n${latest.join("\n")}`);
}

async function waitForHelpMenu(session: TmuxSession, count: number): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    if (latest.join("\n").includes(`Commands ${count}`)) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for help menu.\nPane:\n${latest.join("\n")}`);
}

// The full catalog size changes whenever a command is registered, so callers
// read it from the unfiltered `[All]` header and compare later views to it.
async function waitForFullHelpCatalog(
  session: TmuxSession,
): Promise<{ grid: string[]; count: number }> {
  const pane = await session.waitForPane((current) => /Commands \d+\s+\[All\]/.test(current), TIMEOUT);
  const count = Number(pane.match(/Commands (\d+)\s+\[All\]/)![1]);
  return { grid: await waitForHelpMenu(session, count), count };
}

// Compact heights drop the Settings header. Both direct changes and
// preview/apply choices still expose their keyboard hint.
const settingsActionHint = /←→ (?:change|preview)/;

async function waitForSettingsMenu(session: TmuxSession): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    if (settingsActionHint.test(latest.join("\n")) && latest.some(isSelectedMenuRow)) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for settings menu.\nPane:\n${latest.join("\n")}`);
}

async function waitForSettingValue(
  settingsPath: string,
  key: string,
  expected: unknown,
): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  let latest: unknown;
  while (Date.now() < deadline) {
    if (existsSync(settingsPath)) {
      latest = JSON.parse(readFileSync(settingsPath, "utf8"))[key];
      if (Bun.deepEquals(latest, expected)) return;
    }
    await Bun.sleep(100);
  }
  throw new Error(
    `Timed out waiting for ${key}=${JSON.stringify(expected)}; last=${JSON.stringify(latest)}`,
  );
}

async function waitForUsageMenu(session: TmuxSession): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    const pane = latest.join("\n");
    if (
      pane.includes("[30 days]") &&
      pane.includes("esc close") &&
      !pane.includes("Loading usage")
    ) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for usage menu.\nPane:\n${latest.join("\n")}`);
}

async function waitForWorkspaceMenu(session: TmuxSession): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    const pane = latest.join("\n");
    if (
      pane.includes("Workspace") &&
      pane.includes("Additional directories") &&
      pane.includes("Add directory…") &&
      pane.includes("enter use")
    ) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for workspace menu.\nPane:\n${latest.join("\n")}`);
}

type HeldSkillStream = {
  cancelled: boolean;
  release?: () => void;
};

function heldSkillStreamResponse(state: HeldSkillStream): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  const event = (value: object) => encoder.encode(chatCompletionSseText([value]));

  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(event({ type: "text-delta", delta: "catalog stream active" }));
        timer = setInterval(() => {
          if (!closed) controller.enqueue(encoder.encode(": hold-skill-stream\n\n"));
        }, 50);
        state.release = () => {
          if (closed) return;
          closed = true;
          if (timer) clearInterval(timer);
          controller.enqueue(event({ type: "text-delta", delta: " catalog stream completed" }));
          controller.enqueue(event({
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
          }));
          controller.enqueue(encoder.encode("data: [DONE]\n\n"));
          controller.close();
        };
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

async function waitForHeldSkillStream(state: HeldSkillStream): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (state.release) return;
    await Bun.sleep(25);
  }
  throw new Error("Timed out waiting for the held skill stream.");
}

function leadingBlankLineCount(text: string): number {
  let count = 0;
  for (const line of text.split("\n")) {
    if (line.trim().length > 0) return count;
    count += 1;
  }
  return count;
}

function requestMessagesText(body: string): string {
  return parseChatRequest(body).messages.map((message) => chatContentText(message.content)).join("\n");
}

function countOccurrences(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

function fileMarkerCount(path: string, marker: string): number {
  if (!existsSync(path)) return 0;
  return readTelemetry(path).logs.filter((log) => log.scope === "skills" && log.body.includes(marker)).length;
}

function createSkillsMenuFixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-skills-menu-")));
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".reirin", "skills", "managed-menu"), { recursive: true });
  mkdirSync(join(home, ".codex", "skills", "codex-menu"), { recursive: true });
  mkdirSync(join(home, ".agents", "skills", "compat-menu"), { recursive: true });
  mkdirSync(join(workspace, "skills", "workspace-menu"), { recursive: true });
  writeFileSync(
    join(home, ".reirin", "skills", "managed-menu", "SKILL.md"),
    "---\nname: managed-menu\ndescription: |\n  managed menu first line\n  managed menu second line\n---\n\nManaged body\n",
  );
  writeFileSync(
    join(workspace, "skills", "workspace-menu", "SKILL.md"),
    "---\nname: workspace-menu\ndescription: workspace menu skill\n---\n\nWorkspace body\n",
  );
  writeFileSync(
    join(home, ".codex", "skills", "codex-menu", "SKILL.md"),
    "---\nname: codex-menu\ndescription: codex menu skill\n---\n\nCodex body\n",
  );
  writeFileSync(
    join(home, ".agents", "skills", "compat-menu", "SKILL.md"),
    "---\nname: compat-menu\ndescription: compatibility menu skill\n---\n\nCompatibility body\n",
  );
  writeFileSync(stderrPath, "");
  return { home, workspace, stderrPath };
}

function createSkillRankingFixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-skill-rank-")));
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".reirin", "skills", "workflow-helper"), { recursive: true });
  mkdirSync(join(home, ".codex", "skills", "zig-best-practices"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".reirin", "skills", "workflow-helper", "SKILL.md"),
    "---\nname: workflow-helper\ndescription: simplify Zig workflows\n---\n\nWorkflow body\n",
  );
  writeFileSync(
    join(home, ".codex", "skills", "zig-best-practices", "SKILL.md"),
    "---\nname: zig-best-practices\ndescription: write robust Zig\n---\n\nZig body\n",
  );
  writeFileSync(stderrPath, "");
  return { home, workspace, stderrPath };
}

function createLinkedSkillsMenuFixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-linked-skills-menu-")));
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const source = join(workspace, "skill-source", "linked-menu");
  const skillsRoot = join(workspace, ".codex", "skills");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(source, { recursive: true });
  mkdirSync(skillsRoot, { recursive: true });
  writeFileSync(join(home, ".reirin", "settings.json"), "{}\n");
  writeFileSync(
    join(source, "SKILL.md"),
    "---\nname: linked-menu\ndescription: linked menu skill\n---\n\nLINKED_MENU_BODY\n",
  );
  symlinkSync(
    "../../skill-source/linked-menu",
    join(skillsRoot, "linked-menu"),
    "dir",
  );
  writeFileSync(stderrPath, "");
  return { home, workspace, stderrPath };
}

function createLinkedMetadataSkillsMenuFixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-linked-skill-metadata-menu-")));
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const source = join(workspace, "skill-source", "linked-leaf");
  const candidate = join(workspace, ".codex", "skills", "linked-leaf");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(source, { recursive: true });
  mkdirSync(candidate, { recursive: true });
  writeFileSync(join(home, ".reirin", "settings.json"), "{}\n");
  writeFileSync(
    join(source, "SKILL.md"),
    "---\nname: linked-leaf\ndescription: linked metadata skill\n---\n\nLINKED_METADATA_BODY\n",
  );
  symlinkSync(
    "../../../skill-source/linked-leaf/SKILL.md",
    join(candidate, "SKILL.md"),
    "file",
  );
  writeFileSync(stderrPath, "");
  return { home, workspace, stderrPath };
}

function createUnavailableLinkedSkillFixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-unavailable-linked-skill-")));
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const skillsRoot = join(workspace, ".codex", "skills");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(skillsRoot, { recursive: true });
  writeFileSync(join(home, ".reirin", "settings.json"), "{}\n");
  symlinkSync(
    "../../skill-source/missing-skill",
    join(skillsRoot, "missing-skill"),
    "dir",
  );
  writeFileSync(stderrPath, "");
  return { home, workspace, stderrPath };
}

function createModelsMenuFixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-models-menu-")));
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const settingsPath = join(home, ".reirin", "settings.json");
  const tapePath = join(root, "models-menu.reirintape");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(settingsPath, "{}\n");
  writeFileSync(stderrPath, "");
  return { home, workspace, settingsPath, tapePath, stderrPath };
}

// The menu matcher searches skill paths, so this fixture's home directory must
// not contain the substring "home": a "home" path segment would make the
// query HOME match every installed skill.
function createMentionGuardFixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-mention-guard-")));
  workDirs.push(root);
  const home = join(root, "hq");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".reirin", "skills", "managed-menu"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".reirin", "skills", "managed-menu", "SKILL.md"),
    "---\nname: managed-menu\ndescription: managed menu skill\n---\n\nManaged body\n",
  );
  if (home.toLowerCase().includes("home")) {
    throw new Error(`mention-guard fixture path leaks 'home': ${home}`);
  }
  return { home, workspace };
}

function createExactSkillsMenuFixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-exact-skills-menu-")));
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const managed = join(home, ".reirin", "skills", "exact-picker-managed");
  const workspaceSkill = join(workspace, "skills", "exact-picker-workspace");
  const malformed = join(home, ".agents", "skills", "malformed-picker");
  const bodyA = "EXACT_PICKER_MANAGED_BODY";
  const bodyB = "EXACT_PICKER_WORKSPACE_BODY";
  const workspaceDescription = "workspace duplicate picker";

  mkdirSync(managed, { recursive: true });
  mkdirSync(workspaceSkill, { recursive: true });
  mkdirSync(malformed, { recursive: true });
  writeFileSync(
    join(managed, "SKILL.md"),
    `---\nname: exact-picker\ndescription: managed duplicate picker\n---\n\n${bodyA}\n`,
  );
  writeFileSync(
    join(workspaceSkill, "SKILL.md"),
    `---\nname: exact-picker\ndescription: ${workspaceDescription}\n---\n\n${bodyB}\n`,
  );
  writeFileSync(
    join(malformed, "SKILL.md"),
    "---\nname: malformed-picker\nname: duplicate-picker\n---\n\nMALFORMED_PICKER_BODY\n",
  );

  return {
    root,
    home,
    workspace,
    bodyA,
    bodyB,
    workspaceDescription,
    malformedMarker: "malformed-picker",
  };
}

function createManySkillsMenuFixture(count: number) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-skills-menu-many-")));
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  for (let i = 0; i < count; i += 1) {
    const name = `skill-${String(i).padStart(3, "0")}`;
    mkdirSync(join(home, ".reirin", "skills", name), { recursive: true });
    writeFileSync(
      join(home, ".reirin", "skills", name, "SKILL.md"),
      `---\nname: ${name}\ndescription: generated skill ${i}\n---\n\nGenerated body\n`,
    );
  }
  mkdirSync(workspace, { recursive: true });
  return { home, workspace, stderrPath };
}

function visibleReirinSkillNames(grid: string[]): string[] {
  return grid
    .filter((line) => line.includes("skill-") && line.includes("reirin  Global"))
    .map((line) => line.match(/skill-\d+/)?.[0])
    .filter((name): name is string => name !== undefined);
}

function selectedSkillName(escapes: string): string | null {
  const row = escapes
    .split("\n")
    .find((line) => isSelectedMenuRow(line) && line.includes("skill-"));
  return row?.match(/skill-\d+/)?.[0] ?? null;
}

function stripAnsi(text: string): string {
  return text.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "");
}

function submittedSkillRows(escapes: string): string[] {
  return escapes.split("\n").filter((line) =>
    /│ managed-menu please/.test(stripAnsi(line))
  );
}

function gridFromAnsiCapture(capture: string): string[] {
  return capture.replace(/\n$/, "").split("\n").map(stripAnsi);
}

function lastRowMatching(grid: string[], predicate: (line: string) => boolean): number {
  for (let index = grid.length - 1; index >= 0; index -= 1) {
    if (predicate(grid[index] ?? "")) return index + 1;
  }
  throw new Error(`row not found in grid:\n${grid.join("\n")}`);
}

function composerRow(grid: string[]): number {
  // The selected slash menu row leads with `❯`, which the shared composer
  // pattern also accepts; it is a menu row, not the composer.
  return lastRowMatching(grid, (line) => isComposerLine(line) && !isSlashCommandRow(line));
}

function footerStatusRow(grid: string[]): number {
  return lastRowMatching(
    grid,
    (line) => line.includes("gpt-5") || line.includes("↑↓ navigate"),
  );
}

function visibleTranscriptTailRow(grid: string[]): number {
  return lastRowMatching(grid, (line) => line.includes("SLASH_FOOTER_E2E_"));
}

function assertNoBlankGapBetweenTranscriptAndComposer(grid: string[]) {
  const transcriptTail = visibleTranscriptTailRow(grid);
  const composer = composerRow(grid);
  let consecutiveBlankRows = 0;
  for (let row = transcriptTail + 1; row < composer; row += 1) {
    if ((grid[row - 1] ?? "").trim() === "") {
      consecutiveBlankRows += 1;
      expect(consecutiveBlankRows, `blank block above composer reaches row ${row}`).toBeLessThanOrEqual(2);
    } else {
      consecutiveBlankRows = 0;
    }
  }
}

function longAssistantResponse(): string {
  return Array.from({ length: 82 }, (_, index) => {
    const line = String(index + 1).padStart(3, "0");
    return `SLASH_FOOTER_E2E_${line} markdown transcript content that should fill the viewport above the composer.`;
  }).join("\n");
}

describe.skipIf(SKIP)("tui: slash menu", () => {
  for (const { label, create, name, body, done } of [
    { label: "workspace skill", create: createLinkedSkillsMenuFixture, name: "linked-menu", body: "LINKED_MENU_BODY", done: "LINKED_MENU_COMPLETE" },
    { label: "skill metadata", create: createLinkedMetadataSkillsMenuFixture, name: "linked-leaf", body: "LINKED_METADATA_BODY", done: "LINKED_METADATA_COMPLETE" },
  ] as const) {
    test(
      `linked ${label} is visible and usable from the skills menu`,
      async () => {
        const fixture = create();
        gateway = startFakeProvider([fakeProviderFinalText(done)]);
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          env: gateway.env(fixture.home),
          width: 120,
          height: 32,
          stderrPath: fixture.stderrPath,
        });
        await session.waitForComposer(10_000);
        expect(await session.capturePane()).not.toContain("discovery issue");

        await session.sendText("/skills");
        const menu = await waitForSkillsMenu(session, 1);
        expect(menu.join("\n")).toContain(name);
        expect(menu.join("\n")).toContain("Codex  Workspace");
        await session.sendKeys("Enter");
        await session.waitForPane(
          (pane) => composerContains(pane, name),
          5_000,
        );
        await session.sendLiteralText(" apply it");
        await session.sendKeys("Enter");
        await session.waitForText(done, 10_000);

        expect(gateway.requests).toHaveLength(1);
        expect(requestMessagesText(gateway.requests[0]!.body)).toContain(body);
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      },
      TEST_TIMEOUT,
    );
  }

  test(
    "unavailable linked skill reports the failing directory boundary",
    async () => {
      const fixture = createUnavailableLinkedSkillFixture();
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          ...providerEnv(fixture.home),
        },
        width: 120,
        height: 32,
        stderrPath: fixture.stderrPath,
      });

      await session.waitForText(
        "skills: 1 discovery issue; some skills may be missing (ctrl+o to view)",
        10_000,
      );
      await session.waitForComposer(10_000);
      await session.sendKeys("C-o");
      await session.waitForPane(
        (pane) => pane.replace(/\s+/g, " ").includes(
          "linked skill directory could not be resolved to an authorized readable directory",
        ),
        5_000,
      );
      const detail = (await session.capturePane()).replace(/\s+/g, " ");
      expect(detail).toContain("repair or remove the link");
      expect(detail).not.toContain("SKILL.md is unreadable or not a regular file");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendKeys("C-o");
      await session.waitForComposer(5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "skill picker selects a name match before a metadata-only match",
    async () => {
      const fixture = createSkillRankingFixture();
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          ...providerEnv(fixture.home),
        },
        width: 120,
        height: 32,
        stderrPath: fixture.stderrPath,
      });
      await session.waitForComposer(10_000);

      await session.sendLiteralText("$zig");
      const grid = await waitForSkillsMenu(session, 2);
      const directIndex = grid.findIndex((line) => line.includes("zig-best-practices"));
      const metadataIndex = grid.findIndex((line) => line.includes("workflow-helper"));
      expect(directIndex).toBeGreaterThanOrEqual(0);
      expect(metadataIndex).toBeGreaterThan(directIndex);

      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) => composerContains(pane, "zig-best-practices"),
        5_000,
      );
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "terminal tab title shows the session title across rename, resume, and new session",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "reirin-title-rename-e2e-"));
      workDirs.push(workDir);
      const home = join(workDir, "home");
      const workspace = join(workDir, "reirin");
      const resumedWorkspace = join(workDir, "another project é");
      const fallbackTitle = (dir: string) => runningBinaryTitle(dir);
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      mkdirSync(resumedWorkspace, { recursive: true });
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        JSON.stringify({ sandbox: "none", permission: {} }),
      );

      const stderrPath = join(workDir, "stderr.log");
      const resumedStderrPath = join(workDir, "resumed-stderr.log");
      gateway = startFakeProvider([fakeProviderFinalText("TITLE_RENAME_COMPLETE")]);

      const env = {
        ...gateway.env(home),
        NO_COLOR: "1",
      };

      session = await TmuxSession.create({
        cmd: REIRIN_BIN,
        cwd: workspace,
        env,
        stderrPath,
        width: 120,
        height: 32,
        isolated: true,
        remainOnExit: true,
      });
      await session.waitForComposer(10_000);
      // Before any title exists, the tab falls back to the build and folder.
      await waitForPaneTitle(session, fallbackTitle(workspace), 5_000);

      // The first prompt's derived title becomes the tab title.
      await session.sendText("generate the release notes");
      await session.waitForText("TITLE_RENAME_COMPLETE", 30_000);
      await session.waitForStableComposer();
      await waitForPaneTitle(session, "generate the release notes", 5_000);

      // A rename replaces the tab title.
      await session.sendText("/rename deploy pipeline fix");
      await session.waitForText("renamed to \"deploy pipeline fix\"", 10_000);
      await session.waitForStableComposer();
      await waitForPaneTitle(session, "deploy pipeline fix", 5_000);

      await session.sendText("/quit");
      await session.waitForPane(() => session!.paneStatus().dead, 10_000);
      expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(session.isAlive()).toBe(true);
      expect(await session.paneTitle()).toBe("");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.kill();
      session = null;

      const sessionIds = readdirSync(join(home, ".reirin", "sessions"), {
        withFileTypes: true,
      })
        .filter((entry) => entry.name !== "latest" && entry.isDirectory())
        .map((entry) => entry.name);
      expect(sessionIds).toHaveLength(1);

      // A resumed session keeps its title in the tab, even in a new folder.
      // Keep the same provider server: the saved session binds its provider
      // to this base_url, and a different one fails closed on resume.
      session = await TmuxSession.create({
        cmd: `${REIRIN_BIN} resume ${sessionIds[0]}`,
        cwd: resumedWorkspace,
        env: {
          ...env,
          ...gateway.env(home),
        },
        stderrPath: resumedStderrPath,
        width: 120,
        height: 32,
        isolated: true,
        remainOnExit: true,
      });
      await session.waitForComposer(10_000);
      await waitForPaneTitle(session, "deploy pipeline fix", 5_000);
      expect(await session.captureFullScrollback()).toContain("TITLE_RENAME_COMPLETE");

      // A fresh session resets the tab to the build and current folder.
      await session.sendText("/new");
      await session.waitForStableComposer();
      await waitForPaneTitle(session, fallbackTitle(resumedWorkspace), 5_000);

      await session.sendText("/quit");
      await session.waitForPane(() => session!.paneStatus().dead, 10_000);
      expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(session.isAlive()).toBe(true);
      expect(await session.paneTitle()).toBe("");
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
      await session.kill();
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "slash picker growth preserves displaced transcript history",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "reirin-slash-footer-e2e-"));
      workDirs.push(workDir);
      const home = join(workDir, "home");
      const workspace = join(workDir, "workspace");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".reirin", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));

      const tracePath = join(workDir, "telemetry.jsonl");
      const tapePath = join(workDir, "resumed.reirintape");
      const stderrPath = join(workDir, "stderr.log");
      const resumedStderrPath = join(workDir, "resumed-stderr.log");
      gateway = startFakeProvider([fakeProviderFinalText(longAssistantResponse())]);

      session = await TmuxSession.create({
        cmd: REIRIN_BIN,
        cwd: workspace,
        env: {
          ...gateway.env(home),
          NO_COLOR: "1",
        },
        stderrPath,
        width: 124,
        height: 75,
        isolated: true,
        minimumHistoryLines: 500,
      });
      await session.waitForComposer(10_000);
      await session.sendText("Print the deterministic slash footer transcript fixture.");
      await session.waitForText("SLASH_FOOTER_E2E_082", 30_000);
      await session.waitForPane(
        (pane) => !pane.includes("esc interrupt") && !pane.includes("Thinking"),
        5_000,
      );
      await Bun.sleep(300);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(10_000)).toBe(true);
      await session.kill();
      session = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      const sessionIds = readdirSync(join(home, ".reirin", "sessions"), {
        withFileTypes: true,
      })
        .filter((entry) => entry.name !== "latest" && entry.isDirectory())
        .map((entry) => entry.name);
      expect(sessionIds).toHaveLength(1);
      // The saved session binds its provider to this server's base_url.
      session = await TmuxSession.create({
        cmd: [REIRIN_BIN, "resume", sessionIds[0]!, ...debugArgs({
          record: tapePath,
          recordInput: true,
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes: "frame_plan,frame_layout,scroll,render,paint,frame_diff,frame_commit",
        })].map(shellQuote).join(" "),
        cwd: workspace,
        env: {
          ...gateway.env(home),
          NO_COLOR: "1",
        },
        stderrPath: resumedStderrPath,
        width: 124,
        height: 75,
        isolated: true,
        minimumHistoryLines: 500,
      });
      await session.waitForComposer(10_000);
      await session.waitForText("SLASH_FOOTER_E2E_082", 30_000);

      async function capture(label: string): Promise<string[]> {
        const deadline = Date.now() + 5_000;
        let previous = "";
        let viewportAnsi = "";
        let stableSamples = 0;
        while (Date.now() < deadline && stableSamples < 5) {
          viewportAnsi = await session!.capturePaneEscapes();
          if (viewportAnsi === previous) {
            stableSamples += 1;
          } else {
            previous = viewportAnsi;
            stableSamples = 0;
          }
          await Bun.sleep(50);
        }
        if (stableSamples < 5) {
          throw new Error(`Timed out waiting for a stable viewport before ${label}`);
        }
        const fullAnsi = await session!.captureFullScrollbackEscapes();
        writeFileSync(join(workDir, `${label}.ansi.txt`), fullAnsi);
        writeFileSync(join(workDir, `${label}.pane.ansi.txt`), viewportAnsi);
        writeFileSync(join(workDir, `${label}.pane.txt`), stripAnsi(viewportAnsi));
        return gridFromAnsiCapture(viewportAnsi);
      }

      const afterResponse = await capture("after-response");
      const closedComposerRow = composerRow(afterResponse);
      expect(
        visibleTranscriptTailRow(afterResponse),
        `resumed baseline grid:\n${afterResponse.join("\n")}`,
      ).toBe(69);
      expect(closedComposerRow).toBe(73);
      await session.sendLiteralText("/");
      await session.waitForPane((pane) => /Commands \d+\s+type to filter/.test(pane), 5_000);
      const afterSlash = await capture("after-slash");
      // The slash menu shows up to 16 rows (CHANGELOG: slash menu polish, 3eb6143).
      expect(visibleTranscriptTailRow(afterSlash)).toBe(50);
      expect(composerRow(afterSlash)).toBe(54);
      await session.sendLiteralText("f");
      await session.waitForText("/fast", 5_000);
      const afterSlashF = await capture("after-slash-f");
      await session.sendLiteralText("a");
      await session.waitForText("/fast", 5_000);
      const afterSlashFe = await capture("after-slash-fa");
      await session.sendLiteralText("st");
      await session.waitForText("/fast", 5_000);
      const afterSlashFast = await capture("after-slash-fast");

      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) =>
          composerContains(pane, "/fast") &&
          !pane.includes("toggle Fast mode when supported"),
        5_000,
      );
      const afterDismiss = await capture("after-dismiss");
      // Dismissal keeps the grown footer position instead of snapping back.
      expect(visibleTranscriptTailRow(afterDismiss)).toBe(50);
      expect(composerRow(afterDismiss)).toBe(54);
      expect(footerStatusRow(afterDismiss)).toBe(56);
      await session.sendLiteralText("x");
      await session.waitForPane(
        (pane) =>
          composerContains(pane, "/fastx") &&
          !pane.includes("toggle Fast mode when supported"),
        5_000,
      );
      const afterDismissEdit = await capture("after-dismiss-edit");
      expect(visibleTranscriptTailRow(afterDismissEdit)).toBe(50);
      expect(composerRow(afterDismissEdit)).toBe(54);
      expect(footerStatusRow(afterDismissEdit)).toBe(56);

      await session.sendKeys("C-u");
      await session.waitForPane(hasEmptyComposer, 5_000);
      const afterClear = await capture("after-clear");

      const openComposerRows = [
        composerRow(afterSlash),
        composerRow(afterSlashF),
        composerRow(afterSlashFe),
        composerRow(afterSlashFast),
      ];
      const openFooterRows = [
        footerStatusRow(afterSlash),
        footerStatusRow(afterSlashF),
        footerStatusRow(afterSlashFe),
        footerStatusRow(afterSlashFast),
      ];
      expect(new Set(openComposerRows).size).toBe(1);
      // The menu shrinks to its matches (CHANGELOG: slash menu polish), so the
      // hint row moves up as the query narrows while the composer stays put.
      expect(openFooterRows.every((row, index) => index === 0 || row <= openFooterRows[index - 1]!)).toBe(true);
      expect(openFooterRows.every((row) => row > openComposerRows[0]!)).toBe(true);
      expect(openComposerRows[0]).toBeLessThan(composerRow(afterResponse));
      expect(composerRow(afterDismiss)).toBeLessThan(closedComposerRow);
      expect(composerRow(afterDismissEdit)).toBe(composerRow(afterDismiss));
      expect(composerRow(afterClear)).toBe(composerRow(afterDismiss));
      expect(footerStatusRow(afterDismiss)).toBeLessThan(footerStatusRow(afterResponse));
      expect(footerStatusRow(afterDismissEdit)).toBe(footerStatusRow(afterDismiss));
      expect(footerStatusRow(afterClear)).toBe(footerStatusRow(afterDismiss));

      for (const grid of [
        afterResponse,
        afterSlash,
        afterSlashF,
        afterSlashFe,
        afterSlashFast,
        afterDismiss,
        afterDismissEdit,
        afterClear,
      ]) {
        assertNoBlankGapBetweenTranscriptAndComposer(grid);
      }

      const historyLabels = [
        "after-response",
        "after-slash",
        "after-slash-f",
        "after-slash-fa",
        "after-slash-fast",
        "after-dismiss",
        "after-dismiss-edit",
        "after-clear",
      ];
      const baselineScrollback = stripAnsi(
        readFileSync(join(workDir, "after-response.ansi.txt"), "utf8"),
      );
      const expectedMarkerCopies = Array.from({ length: 82 }, (_, index) => {
        const marker = `SLASH_FOOTER_E2E_${String(index + 1).padStart(3, "0")}`;
        const copies = countOccurrences(baselineScrollback, marker);
        expect(copies, `after-response: ${marker}`).toBeGreaterThanOrEqual(1);
        expect(copies, `after-response: ${marker}`).toBeLessThanOrEqual(2);
        return { marker, copies };
      });
      for (const label of historyLabels.slice(1)) {
        const scrollback = stripAnsi(readFileSync(join(workDir, `${label}.ansi.txt`), "utf8"));
        for (const { marker, copies } of expectedMarkerCopies) {
          expect(countOccurrences(scrollback, marker), `${label}: ${marker}`).toBe(copies);
        }
      }

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(10_000)).toBe(true);
      session = null;

      const traceLines = readTelemetry(tracePath).logs;
      const footerUpdates = traceLines.filter((line) => line.scope === "frame_plan" && line.body.includes("footer_extra_update"));
      // The menu opens at its full 16-command height plus header rows and then
      // shrinks to its matches (CHANGELOG: slash menu polish, 3eb6143).
      const openUpdate = /footer_extra_update old=0 new=19 .*picker_rows=18 show_picker=true/;
      const closeUpdate = /footer_extra_update old=[1-9][0-9]* new=0 .*picker_rows=0 show_picker=false/;
      expect(footerUpdates.some((line) => openUpdate.test(line.body))).toBe(true);
      expect(footerUpdates.some((line) => closeUpdate.test(line.body))).toBe(true);
      const openUpdateIndex = traceLines.findIndex((line) => openUpdate.test(line.body));
      expect(openUpdateIndex).toBeGreaterThanOrEqual(0);
      const openPlan = traceLines.slice(0, openUpdateIndex).reverse().find((line) =>
        line.scope === "scroll" && line.body.includes("transcript_transition_plan") &&
        line.body.includes("replay_displaced_footer_history=true") &&
        /planned_rows=[1-9][0-9]*/.test(line.body)
      );
      expect(openPlan?.body).toContain("source_compatible=true");
      const openCommit = traceLines.slice(openUpdateIndex + 1).find((line) =>
        matchesLog(line, { scope: "frame_diff", bodyIncludes: "attempt_result" }) &&
        /planned_scroll_rows=[1-9][0-9]*/.test(line.body)
      );
      expect(openCommit?.body).toMatch(
        /planned_scroll_rows=([1-9][0-9]*) committed_scroll_rows=\1 .*unplanned_scroll_rows=0/,
      );
      const closeUpdateIndex = traceLines.findIndex((line, index) => index > openUpdateIndex && closeUpdate.test(line.body));
      expect(closeUpdateIndex).toBeGreaterThanOrEqual(0);
      const closePlan = traceLines.slice(openUpdateIndex + 1, closeUpdateIndex).reverse().find((line) =>
        line.scope === "scroll" && line.body.includes("transcript_transition_plan") &&
        line.body.includes("replay_displaced_footer_history=false")
      );
      expect(closePlan?.body).toContain("planned_rows=0");
      const closeFrame = traceLines.slice(closeUpdateIndex + 1).find((line) => matchesLog(line, { scope: "frame_diff", bodyIncludes: "result" }));
      expect(closeFrame?.body).toMatch(/full_repaint=true invalidation=external_clear/);
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");

      const replayOutput = execFileSync(REIRIN_BIN, ["replay", tapePath, "--json"], {
        encoding: "utf8",
        env: { ...process.env, HOME: home },
      });
      writeFileSync(join(workDir, "replay.json"), replayOutput);
      const replay = JSON.parse(replayOutput);
      expect(replay.frame_count).toBeGreaterThan(0);
      expect(replay.stdout_bytes).toBeGreaterThan(0);
    },
    90_000,
  );

  test(
    "Escape closes slash picker until the slash trigger restarts",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "reirin-slash-escape-e2e-"));
      workDirs.push(workDir);
      const home = join(workDir, "home");
      const workspace = join(workDir, "workspace");
      const stderrPath = join(workDir, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          ...providerEnv(home),
        },
        stderrPath,
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);

      const description = "choose what model and reasoning effort to use";
      await session.sendLiteralText("/mo");
      await session.waitForText(description, 5_000);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) => composerContains(pane, "/mo") && !pane.includes(description),
        5_000,
      );

      await session.sendLiteralText("d");
      await session.waitForPane(
        (pane) => composerContains(pane, "/mod") && !pane.includes(description),
        5_000,
      );

      await session.sendKeys("C-u");
      await session.sendLiteralText("/mo");
      await session.waitForText(description, 5_000);
      await session.sendKeys("C-[");
      await session.waitForPane(
        (pane) => composerContains(pane, "/mo") && !pane.includes(description),
        5_000,
      );

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "slash query lifecycle keeps eligibility projection and submission aligned",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-slash-lifecycle-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const skillDir = join(home, ".reirin", "skills", "resume-helper");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(skillDir, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(skillDir, "SKILL.md"),
        "---\nname: resume-helper\ndescription: resume a named saved workflow\n---\n\nResume helper body\n",
      );

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          ...providerEnv(home),
        },
        stderrPath,
        width: 88,
        height: 24,
      });
      await session.waitForComposer(10_000);

      await session.sendLiteralText("/he");
      await session.waitForText("/help", 5_000);
      await session.sendLiteralText("zzzzz");
      await session.waitForPane(
        (current) => composerContains(current, "/hezzzzz"),
        5_000,
      );
      await Bun.sleep(100);
      let pane = await session.capturePane();
      expect(composerContains(pane, "/hezzzzz")).toBe(true);
      expect(pane).not.toContain("enter use");
      expect(pane).not.toContain("no matching slash commands");

      for (let index = 0; index < 5; index++) await session.sendKeys("BSpace");
      await session.waitForPane(
        (current) => composerContains(current, "/he") && current.includes("enter use"),
        5_000,
      );

      await session.sendKeys("C-u");
      const absolutePath = "/opt/project/src/main.zig";
      await session.sendLiteralText(absolutePath);
      await session.waitForPane(
        (current) => composerContains(current, absolutePath),
        5_000,
      );
      await Bun.sleep(100);
      pane = await session.capturePane();
      expect(pane).not.toContain("no matching slash commands");
      expect(pane).not.toContain("enter use");

      await session.sendKeys("C-u");
      await session.sendLiteralText("/name");
      pane = await session.waitForPane(
        (current) => current.includes("/rename") && current.includes("resume-helper"),
        5_000,
      );
      expect(pane.indexOf("/rename")).toBeLessThan(pane.indexOf("resume-helper"));

      await session.sendKeys("C-u");
      await session.pasteText("\n   ");
      await session.sendLiteralText("/");
      await session.waitForText("/help", 5_000);
      await session.sendLiteralText("help");
      await session.sendKeys("Enter");
      pane = await session.waitForText("Commands", 5_000);
      expect(pane).toContain("/help");
      expect(pane).toContain("enter open");

      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && current.includes("reirin") && !current.includes("Commands"),
        5_000,
      );
      await session.sendLiteralText("/resume ");
      pane = await session.waitForPane(
        (current) =>
          composerContains(current, "/resume") &&
          !current.includes("resume-helper") &&
          !current.includes("enter use"),
        5_000,
      );
      expect(pane).not.toContain("no matching slash commands");
      await session.sendKeys("Enter");
      await session.waitForText("Sessions 0", 5_000);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && current.includes("reirin") && !current.includes("Sessions"),
        5_000,
      );
      await session.sendKeys("C-u");
      await session.pasteText("\n   ");
      await session.sendLiteralText("/resume-helper");
      await session.waitForText("enter use", 5_000);
      await session.sendKeys("Enter");
      pane = await session.waitForPane(
        (current) =>
          current.includes("resume-helper") &&
          !current.includes("enter use") &&
          !current.includes("no model provider configured"),
        5_000,
      );
      expect(composerContains(pane, "resume-helper")).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "help command filters the catalog and opens selected commands",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-help-menu-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          ...providerEnv(home),
        },
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/help");
      const fullCatalog = await waitForFullHelpCatalog(session);
      const allCount = fullCatalog.count;
      let grid = fullCatalog.grid;
      let pane = grid.join("\n");
      expect(pane).toContain("reirin");
      expect(pane).toContain("Type a request below to get started.");
      expect(pane).toContain("[All]");
      expect(pane).toContain("/help");
      expect(pane).not.toContain("● /help");
      expect(pane).toContain("show available slash commands");
      expect(pane).toContain("↑↓ navigate");
      expect(pane).toContain("tab category");
      expect(pane).toContain("enter open");

      await session.sendKeys("Tab");
      const general = await session.waitForPane((current) => /Commands \d+\s+All\s+\[General\]/.test(current), TIMEOUT);
      const generalCount = Number(general.match(/Commands (\d+)\s+All\s+\[General\]/)![1]);
      grid = await waitForHelpMenu(session, generalCount);
      expect(generalCount).toBeGreaterThan(0);
      expect(allCount).toBeGreaterThan(generalCount);
      expect(grid.join("\n")).toContain("/update");
      expect(grid.join("\n")).toContain("[General]");
      await session.sendKeys("BTab");
      grid = await waitForHelpMenu(session, allCount);
      expect(grid.join("\n")).toContain("[All]");

      await session.sendLiteralText("clipboard");
      grid = await waitForHelpMenu(session, 1);
      pane = grid.join("\n");
      expect(composerContains(pane, "clipboard")).toBe(true);
      expect(pane).toContain("/image");
      expect(pane).not.toContain("/paste");

      await session.sendKeys("C-u");
      await waitForHelpMenu(session, allCount);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      pane = await session.waitForPane(
        (current) => hasEmptyComposer(current) && !/Commands \d+/.test(current),
        5_000,
      );
      expect(composerContains(pane, "/new")).toBe(false);
      expect(capturePaneHistory(session, -1000)).not.toMatch(/[*✓!✗⊘i] help:/);
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/help");
      await waitForHelpMenu(session, allCount);
      await session.sendLiteralText("additional directories");
      await waitForHelpMenu(session, 1);
      await session.sendKeys("Enter");
      pane = await session.waitForPane(
        (current) =>
          composerContains(current, "/workspace") &&
          current.includes("list") &&
          current.includes("add") &&
          current.includes("reirin"),
        5_000,
      );
      expect(pane).not.toContain("Commands 1");
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/help");
      await waitForHelpMenu(session, allCount);
      await session.sendLiteralText("no command can match this query");
      await session.waitForText("No commands found.", 5_000);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && current.includes("reirin") && !current.includes("enter open"),
        5_000,
      );

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(10_000)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "settings command opens the inline list and saves selected values",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-settings-menu-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const settingsPath = join(home, ".reirin", "settings.json");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      // Sound defaults on only on macOS; pin the starting choice in the profile.
      writeFileSync(
        settingsPath,
        `${JSON.stringify({
          notifications: { turn_end: false, attention_required: false },
        })}\n`,
      );

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          ...providerEnv(home),
        },
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/settings");
      const grid = await waitForSettingsMenu(session);
      let pane = grid.join("\n");
      expect(pane).toContain("reirin");
      expect(pane).toContain("Type a request below to get started.");
      expect(pane).toContain("Settings");
      expect(pane).toContain("Interface");
      expect(pane).toContain("[All]");
      expect(pane).toContain("↑↓ navigate");
      expect(pane).toContain("tab category");
      expect(pane).toContain("←→ change");
      expect(pane).toContain("esc close");
      expect(pane).not.toContain("Enter Change");

      expect(pane).not.toContain("Notifications");
      expect(pane).not.toContain("Slash menu categories");
      await session.sendKeys("Tab");
      pane = (await waitForSettingsMenu(session)).join("\n");
      expect(pane).toMatch(/Settings 3\s+All\s+\[Interface\]\s+Agent\s+Advanced/);
      expect(pane).toContain("❯ Animations");
      expect(pane).toContain("Theme");
      expect(pane).toMatch(/Sound\s+\[off\]\s+on\s+max/);
      await session.sendKeys("BTab");
      pane = (await waitForSettingsMenu(session)).join("\n");
      expect(pane).toContain("[All]");
      for (let index = 0; index < 2; index += 1) await session.sendKeys("Down");
      await session.waitForText(/❯ Sound\s+\[off\]\s+on\s+max/, 5_000);
      await session.sendKeys("Right");
      await waitForSettingValue(settingsPath, "notifications", {
        turn_end: true,
        attention_required: true,
        max: false,
      });
      await session.waitForText(/❯ Sound\s+off\s+\[on\]\s+max/, 5_000);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !settingsActionHint.test(current),
        5_000,
      );
      await session.sendText("/settings");
      pane = (await waitForSettingsMenu(session)).join("\n");
      expect(pane).toMatch(/Sound\s+off\s+\[on\]\s+max/);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !settingsActionHint.test(current),
        5_000,
      );
      expect(capturePaneHistory(session, -1000)).not.toMatch(/[*✓!✗⊘i] settings:/);

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(10_000)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "compact catalogs keep their actionable rows visible",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-compact-catalogs-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          ...providerEnv(home),
        },
        width: 60,
        height: 6,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/help");
      let pane = await session.waitForText("/help", 5_000);
      expect(pane).toContain("/help");
      expect(pane).not.toContain("● /help");
      await session.sendKeys("Escape");

      await session.resizeWindow(60, 7, 500);
      await session.sendText("/settings");
      pane = (await waitForSettingsMenu(session)).join("\n");
      expect(pane).toContain("❯ Animations");
      expect(pane).not.toContain("Input appearance");
      expect(pane).not.toContain("Maxxing mode");
      await session.sendKeys("Down");
      pane = (await waitForSettingsMenu(session)).join("\n");
      expect(pane).toMatch(/❯ Theme +\[Auto\] Light +Dark/);
      expect(pane).toContain("←→ preview  enter apply");

      await session.resizeWindow(60, 9, 500);
      pane = (await waitForSettingsMenu(session)).join("\n");
      expect(pane).toContain("❯ Theme");
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !settingsActionHint.test(current),
        5_000,
      );

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "usage dashboard preserves ledger totals when recovery storage is unsafe",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-usage-recovery-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const reirinDir = join(home, ".reirin");
      mkdirSync(reirinDir, { recursive: true, mode: 0o700 });
      mkdirSync(workspace, { recursive: true });
      const now = Date.now();
      writeFileSync(
        join(reirinDir, "usage.jsonl"),
        JSON.stringify({
          schema_version: 1,
          kind: "coverage",
          started_at_ms: now - 40 * 24 * 60 * 60 * 1000,
        }) + "\n",
        { mode: 0o600 },
      );
      writeFileSync(join(reirinDir, "usage.lock"), "", { mode: 0o600 });
      const outside = join(root, "outside");
      writeFileSync(outside, "not a session directory");
      symlinkSync(outside, join(reirinDir, "sessions"));

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          ...providerEnv(home),
        },
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);
      await session.sendText("/usage");
      const pane = (await waitForUsageMenu(session)).join("\n");
      expect(pane).not.toContain("Usage unavailable");
      expect(pane).toContain("Partial data  some usage may be missing");
      expect(pane).toMatch(/0 tokens/);

      await session.sendKeys("Escape");
      await session.waitForComposer(5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "usage dashboard reopen discovers usage created after its initial snapshot",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-usage-late-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home, { recursive: true, mode: 0o700 });
      mkdirSync(workspace, { recursive: true });

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          ...providerEnv(home),
        },
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);
      await session.sendText("/usage");
      await session.waitForText("Tracking has not started", TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForComposer(5_000);

      const reirinDir = join(home, ".reirin");
      const now = Date.now();
      writeFileSync(
        join(reirinDir, "usage.jsonl"),
        [
          JSON.stringify({
            schema_version: 1,
            kind: "coverage",
            started_at_ms: now - 40 * 24 * 60 * 60 * 1000,
          }),
          JSON.stringify({
            schema_version: 1,
            kind: "generation",
            fact: {
              id: "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
              created_at_ms: now - 1_000,
              model: "provider/a",
              input_tokens: 10,
              output_tokens: 2,
              cache_read_tokens: 1,
              cache_write_tokens: 0,
              reasoning_tokens: 1,
              total_cost: 0.25,
            },
          }),
        ].join("\n") + "\n",
        { mode: 0o600 },
      );
      writeFileSync(join(reirinDir, "usage.lock"), "", { mode: 0o600 });

      await session.sendText("/usage");
      const pane = await session.waitForText(/12 tokens/, TIMEOUT);
      expect(pane).toContain("provider/a");

      await session.sendKeys("Escape");
      await session.waitForComposer(5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "usage dashboard retry recovers after profile initialization becomes safe",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-usage-retry-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home, { recursive: true, mode: 0o700 });
      mkdirSync(workspace, { recursive: true });
      const unsafeTarget = join(root, "unsafe-profile");
      mkdirSync(unsafeTarget, { mode: 0o700 });
      symlinkSync(unsafeTarget, join(home, ".reirin"));
      // The test hooks (no update check, offline catalog) live behind the same
      // symlink; reirin reads them once at startup, before the profile is replaced.
      const env = { HOME: home, ...providerEnv(home) };
      prepareTestHome(home);

      session = await TmuxSession.create({
        cwd: workspace,
        prepareHome: false,
        env,
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);
      await session.sendText("/usage");
      await session.waitForText(
        "Usage unavailable  press r to retry",
        TIMEOUT,
      );

      rmSync(join(home, ".reirin"));
      const reirinDir = join(home, ".reirin");
      mkdirSync(reirinDir, { mode: 0o700 });
      const now = Date.now();
      writeFileSync(
        join(reirinDir, "usage.jsonl"),
        [
          JSON.stringify({
            schema_version: 1,
            kind: "coverage",
            started_at_ms: now - 40 * 24 * 60 * 60 * 1000,
          }),
          JSON.stringify({
            schema_version: 1,
            kind: "generation",
            fact: {
              id: "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
              created_at_ms: now - 1_000,
              model: "provider/a",
              input_tokens: 10,
              output_tokens: 2,
              cache_read_tokens: 1,
              cache_write_tokens: 0,
              reasoning_tokens: 1,
              total_cost: 0.25,
            },
          }),
        ].join("\n") + "\n",
        { mode: 0o600 },
      );
      writeFileSync(join(reirinDir, "usage.lock"), "", { mode: 0o600 });

      await session.sendLiteral("R");
      const pane = await session.waitForText(/12 tokens/, TIMEOUT);
      expect(pane).not.toContain("Usage unavailable");

      await session.sendKeys("Escape");
      await session.waitForComposer(5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "usage dashboard reaches Session when every rolling scope is unavailable",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-usage-corrupt-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const reirinDir = join(home, ".reirin");
      mkdirSync(reirinDir, { recursive: true, mode: 0o700 });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(reirinDir, "usage.jsonl"), "{\"broken\":true}\n", {
        mode: 0o600,
      });
      writeFileSync(join(reirinDir, "usage.lock"), "", { mode: 0o600 });

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          ...providerEnv(home),
        },
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);
      await session.sendText("/usage");
      let pane = await session.waitForText(
        "Usage unavailable  press r to retry",
        TIMEOUT,
      );
      expect(pane).toContain("[30 days]");

      await session.sendKeys("Left");
      pane = await session.waitForText("[7 days]", TIMEOUT);
      expect(pane).toContain("Usage unavailable  press r to retry");
      await session.sendKeys("Left");
      pane = await session.waitForText("[24 hours]", TIMEOUT);
      expect(pane).toContain("Usage unavailable  press r to retry");
      await session.sendKeys("Left");
      pane = await session.waitForText("[Session]", TIMEOUT);
      expect(pane).toMatch(/0 tokens/);
      expect(pane).toContain("Session activity");

      await session.sendKeys("Escape");
      await session.waitForComposer(5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "usage dashboard changes scope, selects and expands models, and refreshes",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-usage-menu-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const reirinDir = join(home, ".reirin");
      mkdirSync(reirinDir, { recursive: true, mode: 0o700 });
      mkdirSync(workspace, { recursive: true });
      const now = Date.now();
      const fact = (
        id: string,
        model: string,
        createdAtMs: number,
        input: number,
        output: number,
        cost: number,
      ) => ({
        schema_version: 1,
        kind: "generation",
        fact: {
          id,
          created_at_ms: createdAtMs,
          model,
          input_tokens: input,
          output_tokens: output,
          cache_read_tokens: 1,
          cache_write_tokens: 0,
          reasoning_tokens: 1,
          total_cost: cost,
        },
      });
      const usagePath = join(reirinDir, "usage.jsonl");
      writeFileSync(
        usagePath,
        [
          JSON.stringify({
            schema_version: 1,
            kind: "coverage",
            started_at_ms: now - 40 * 24 * 60 * 60 * 1000,
          }),
          JSON.stringify(
            fact(
              "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
              "provider/a",
              now - 60 * 60 * 1000,
              100,
              20,
              1,
            ),
          ),
          JSON.stringify(
            fact(
              "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
              "provider/b",
              now - 2 * 24 * 60 * 60 * 1000,
              10,
              2,
              0.1,
            ),
          ),
          JSON.stringify(
            fact(
              "gen_01ARZ3NDEKTSV4RRFFQ69G5FAX",
              "provider/c",
              now - 10 * 24 * 60 * 60 * 1000,
              4,
              1,
              0.01,
            ),
          ),
        ].join("\n") + "\n",
        { mode: 0o600 },
      );
      writeFileSync(join(reirinDir, "usage.lock"), "", { mode: 0o600 });

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          ...providerEnv(home),
        },
        width: 120,
        height: 36,
      });
      await session.waitForComposer(10_000);
      await session.sendText("/usage");
      let pane = await session.waitForText(/137 tokens/, TIMEOUT);
      expect(pane).toContain("[30 days]");

      await session.sendKeys("Tab");
      pane = await session.waitForText("[7 days]", TIMEOUT);
      expect(pane).toMatch(/132 tokens/);
      await session.sendKeys("Tab");
      pane = await session.waitForText("[24 hours]", TIMEOUT);
      expect(pane).toMatch(/120 tokens/);
      await session.sendKeys("Tab");
      pane = await session.waitForText("[Session]", TIMEOUT);
      expect(pane).toMatch(/0 tokens/);
      expect(pane).toContain("Session activity");
      await session.sendKeys("BTab");
      await session.waitForText("[24 hours]", TIMEOUT);
      await session.sendKeys("Right");
      await session.waitForText("[7 days]", TIMEOUT);

      await session.sendKeys("Down");
      pane = await session.waitForText(/❯ provider\/b/, TIMEOUT);
      await session.sendKeys("Enter");
      pane = await session.waitForText(/Input 10 {2}Output 2/, TIMEOUT);
      expect(pane).toContain("Requests 1");
      await session.resizeWindow(72, 16);
      pane = await session.waitForText(/Input 10 {2}Output 2/, TIMEOUT);
      expect(pane).toMatch(/❯ provider\/b/);
      await session.resizeWindow(120, 36);
      pane = await session.waitForText(/Input 10 {2}Output 2/, TIMEOUT);
      expect(pane).toMatch(/❯ provider\/b/);

      appendFileSync(
        usagePath,
        JSON.stringify(
          fact(
            "gen_01ARZ3NDEKTSV4RRFFQ69G5FAY",
            "provider/d",
            now - 500,
            4,
            1,
            0.01,
          ),
        ) + "\n",
      );
      await session.sendLiteral("R");
      pane = await session.waitForText(/137 tokens/, TIMEOUT);
      expect(pane).toMatch(/❯ provider\/b/);

      appendFileSync(usagePath, "{\"broken\":true}\n");
      await session.sendLiteral("R");
      pane = await session.waitForText(
        "Refresh failed  showing previous data",
        TIMEOUT,
      );
      expect(pane).toMatch(/137 tokens/);

      await session.sendKeys("Escape");
      await session.waitForComposer(5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "workspace command opens a compact inline manager and prepares existing commands",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-workspace-menu-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const shared = join(root, "shared");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      mkdirSync(shared, { recursive: true });
      const workspaceRoot = realpathSync(workspace);
      const sharedRoot = realpathSync(shared);
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        `${JSON.stringify({
          workspaces: {
            [workspaceRoot]: {
              additional_directories: [sharedRoot],
            },
          },
        })}\n`,
      );

      session = await TmuxSession.create({
        cwd: workspaceRoot,
        env: {
          HOME: home,
          ...providerEnv(home),
        },
        width: 120,
        height: 30,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/workspace");
      let grid = await waitForWorkspaceMenu(session);
      let pane = grid.join("\n");
      expect(pane).toContain("❯ Add directory…");
      expect(
        grid.some((line) => line.includes("Primary") && line.includes("/")),
      ).toBe(true);
      expect(
        grid.some((line) =>
          line.includes("/") && line.includes("Active  Saved")
        ),
      ).toBe(true);
      expect(pane).toMatch(/Additional directories\s+1 \/ 16/);

      await session.sendKeys("Enter");
      await session.waitForPane(
        (current) =>
          composerContains(current, "/workspace add") &&
          !current.includes("enter use"),
        5_000,
      );

      await session.sendKeys("C-u");
      await session.sendText("/workspace");
      await waitForWorkspaceMenu(session);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      pane = await session.waitForPane(
        (current) =>
          composerContains(current, `/workspace remove ${sharedRoot}`) &&
          !current.includes("enter use"),
        5_000,
      );
      expect(composerContains(pane, `/workspace remove ${sharedRoot}`)).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "command and completion menus stay inline with the composer",
    async () => {
      const fixture = createSkillsMenuFixture();
      const tapePath = join(fixture.home, "dollar-inline.reirintape");
      session = await TmuxSession.create({
        // Inspect the tape without adding a path-dependent startup row.
        cmd: [REIRIN_BIN, ...debugArgs({
          record: tapePath,
          debugRecordSilentBanner: true,
        })].map(shellQuote).join(" "),
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          ...providerEnv(fixture.home),
          // Dim completion text is asserted by its color.
          NO_COLOR: undefined,
        },
        width: 120,
        height: 32,
        stderrPath: fixture.stderrPath,
      });
      await session.waitForComposer(10_000);
      const alternateCount = (sequence: string) =>
        countOccurrences(readFileSync(tapePath).toString("latin1"), sequence);
      const entersBeforeSkills = alternateCount("\x1b[?1049h");
      const leavesBeforeSkills = alternateCount("\x1b[?1049l");

      await session.sendKeys("-l '/sk'");
      await session.waitForText("browse and manage skills", 5_000);
      let grid = await session.capturePaneGrid();
      expect(grid.join("\n")).toContain("reirin");
      expect(grid.join("\n")).not.toContain("Skills 4");
      await session.sendKeys("Enter");
      grid = await waitForSkillsMenu(session, 4);
      const pane = grid.join("\n");
      expect(pane).toContain("reirin");
      expect(pane).toContain("Type a request below to get started.");
      expect(alternateCount("\x1b[?1049h")).toBe(entersBeforeSkills);
      expect(alternateCount("\x1b[?1049l")).toBe(leavesBeforeSkills);
      expect(pane).toContain("[All]");
      expect(pane).toContain("reirin");
      expect(pane).not.toContain("[Reirin]");
      expect(pane).toContain("Workspace");
      expect(pane).toContain("Claude");
      expect(pane).toContain("Codex");
      expect(pane).toContain("Agents");
      expect(pane).toContain("managed-menu");
      expect(pane).toContain("reirin  Global");
      expect(pane).toContain("workspace-menu");
      expect(pane).toContain("reirin  Workspace");
      expect(pane).toContain("↑↓ navigate");
      expect(pane).toContain("enter use");

      const deep_history = capturePaneHistory(session, -1000);
      const tail_history = capturePaneHistory(session, -80);
      expect(deep_history).not.toContain("Visible skills (");
      expect(deep_history).not.toContain("skill discovery warning:");
      expect(leadingBlankLineCount(tail_history)).toBeLessThan(3);
      const escapes = await session.capturePaneEscapes();
      expect(escapes).not.toContain(`${DIM_SGR}reirin-review`);
      expect(deep_history).not.toMatch(/│ \/sk/);

      await session.sendLiteralText("work");
      grid = await waitForSkillsMenu(session, 1);
      expect(composerContains(grid.join("\n"), "work")).toBe(true);
      expect(grid.join("\n")).toContain("workspace-menu");
      expect(grid.join("\n")).not.toContain("managed menu second line");

      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          hasEmptyComposer(current) &&
          current.includes("reirin") &&
          !current.includes("↑↓ navigate"),
        5_000,
      );

      const entersBeforeDollar = alternateCount("\x1b[?1049h");
      const leavesBeforeDollar = alternateCount("\x1b[?1049l");

      await session.sendLiteralText("$work");
      grid = await waitForSkillsMenu(session, 1);
      expect(composerContains(grid.join("\n"), "$work")).toBe(true);
      expect(grid.join("\n")).toContain("reirin");
      expect(alternateCount("\x1b[?1049h")).toBe(entersBeforeDollar);
      expect(alternateCount("\x1b[?1049l")).toBe(leavesBeforeDollar);
      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          composerContains(current, "$work") &&
          current.includes("reirin") &&
          !current.includes("↑↓ navigate"),
        5_000,
      );
      expect(alternateCount("\x1b[?1049h")).toBe(entersBeforeDollar);
      expect(alternateCount("\x1b[?1049l")).toBe(leavesBeforeDollar);
      await session.sendKeys("C-u");

      await session.sendLiteralText(" $");
      grid = await waitForSkillsMenu(session, 4);
      expect(composerContains(grid.join("\n"), " $")).toBe(true);
      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) => composerContains(current, " $") && !current.includes("Skills 4"),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("hello $");
      grid = await waitForSkillsMenu(session, 4);
      expect(composerContains(grid.join("\n"), "hello $")).toBe(true);
      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          composerContains(current, "hello $") &&
          current.includes("reirin") &&
          !current.includes("Skills 4"),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("price$");
      grid = await waitForSkillsMenu(session, 4);
      expect(composerContains(grid.join("\n"), "price$")).toBe(true);
      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          composerContains(current, "price$") &&
          !current.includes("Skills 4"),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("explain $man");
      grid = await waitForSkillsMenu(session, 1);
      expect(composerContains(grid.join("\n"), "explain $man")).toBe(true);
      expect(await session.capturePaneEscapes()).not.toContain(`${DIM_SGR}aged-menu`);

      await session.sendLiteralText("zzzzzz");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain $manzzzzzz") &&
          !current.includes("Skills ") &&
          !current.includes("No skills found.") &&
          !current.includes("enter use"),
        5_000,
      );

      await session.sendKeys("BSpace BSpace BSpace BSpace BSpace BSpace");
      grid = await waitForSkillsMenu(session, 1);
      expect(composerContains(grid.join("\n"), "explain $man")).toBe(true);

      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain $man") &&
          !current.includes("Skills "),
        5_000,
      );
      await session.sendLiteralText("x");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain $manx") &&
          !current.includes("Skills ") &&
          !current.includes("aged-menu"),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("prefix$man");
      grid = await waitForSkillsMenu(session, 1);
      expect(composerContains(grid.join("\n"), "prefix$man")).toBe(true);
      await session.sendKeys("Enter");
      await session.waitForPane(
        (current) =>
          composerContains(current, "prefixmanaged-menu") &&
          !current.includes("Skills "),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("explain /sk");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain /skills") &&
          !current.includes("browse and manage skills") &&
          !current.includes("Skills 4"),
        5_000,
      );
      let inlineEscapes = await session.capturePaneEscapes();
      expect(inlineEscapes).toContain(`${DIM_SGR}ills`);

      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain /sk") &&
          !current.includes("explain /skills"),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("explain /sk");
      await session.waitForPane(
        (current) => composerContains(current, "explain /skills"),
        5_000,
      );
      await session.sendKeys("Tab");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain /skills") &&
          !current.includes("browse and manage skills") &&
          !current.includes("Skills 4"),
        5_000,
      );
      inlineEscapes = await session.capturePaneEscapes();
      expect(inlineEscapes).not.toContain(`${DIM_SGR}ills`);
      await session.sendKeys("C-u");

      await session.sendLiteralText("explain /he");
      await session.waitForPane(
        (current) => composerContains(current, "explain /help"),
        5_000,
      );
      await session.sendKeys("Right");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain /help") &&
          !current.includes("show available slash commands"),
        5_000,
      );
      inlineEscapes = await session.capturePaneEscapes();
      expect(inlineEscapes).not.toContain(`${DIM_SGR}lp`);
      await session.sendKeys("C-u");

      await session.sendText("/skills");
      await waitForSkillsMenu(session, 4);
      await session.sendKeys("Tab");
      await session.waitForText("[reirin]", 5_000);
      await session.sendKeys("BTab");
      await session.waitForText("[All]", 5_000);
      await session.sendLiteralText("workspace");
      await waitForSkillsMenu(session, 1);
      await session.sendKeys("Enter");
      grid = await session.capturePaneGrid();
      expect(composerContains(grid.join("\n"), "workspace-menu")).toBe(true);
      expect(grid.join("\n")).toContain("reirin");
      expect(grid.join("\n")).not.toContain("↑↓ navigate");
      expect(capturePaneHistory(session, -1000)).not.toContain("Unknown command");
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/skills");
      await waitForSkillsMenu(session, 4);
      await session.sendKeys("Tab");
      await session.sendKeys("Tab");
      await session.sendKeys("Tab");
      await session.sendKeys("Tab");
      grid = await session.capturePaneGrid();
      const codexPane = grid.join("\n");
      expect(codexPane).toContain("[Codex]");
      expect(codexPane).toContain("codex-menu");
      expect(codexPane).toContain("Codex  Global");

      await session.sendKeys("C-[");
      await session.waitForPane((current) => !current.includes("↑↓ navigate"), 5_000);
      expect(alternateCount("\x1b[?1049h")).toBe(entersBeforeSkills);
      expect(alternateCount("\x1b[?1049l")).toBe(leavesBeforeSkills);

      await session.sendText("/help");
      grid = (await waitForFullHelpCatalog(session)).grid;
      expect(grid.join("\n")).toContain("Type a request below to get started.");
      expect(alternateCount("\x1b[?1049h")).toBe(entersBeforeSkills);
      expect(alternateCount("\x1b[?1049l")).toBe(leavesBeforeSkills);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !current.includes("enter open"),
        5_000,
      );

      await session.sendText("/settings");
      grid = await waitForSettingsMenu(session);
      expect(grid.join("\n")).toContain("Type a request below to get started.");
      expect(alternateCount("\x1b[?1049h")).toBe(entersBeforeSkills);
      expect(alternateCount("\x1b[?1049l")).toBe(leavesBeforeSkills);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !current.includes("←→ change"),
        5_000,
      );

      await session.sendText("/resume");
      await session.waitForText("Sessions 0", 5_000);
      grid = await session.capturePaneGrid();
      expect(grid.join("\n")).toContain("Type a request below to get started.");
      expect(alternateCount("\x1b[?1049h")).toBe(entersBeforeSkills);
      expect(alternateCount("\x1b[?1049l")).toBe(leavesBeforeSkills);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !current.includes("enter resume"),
        5_000,
      );

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "large skills list moves through visible rows before scrolling",
    async () => {
      const fixture = createManySkillsMenuFixture(220);
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: {
          HOME: fixture.home,
          ...providerEnv(fixture.home),
        },
        width: 120,
        height: 28,
      });
      await session.waitForComposer(10_000);

      await session.sendLiteralText("$");
      let grid = await waitForSkillsMenu(session, 220);
      const initialNames = visibleReirinSkillNames(grid);
      expect(initialNames).toHaveLength(6);

      for (let i = 0; i < initialNames.length - 1; i += 1) {
        await session.sendKeys("Down");
      }

      grid = await session.capturePaneGrid();
      expect(visibleReirinSkillNames(grid)[0]).toBe(initialNames[0]);
      expect(selectedSkillName(await captureSettledEscapes(session))).toBe(
        initialNames[initialNames.length - 1],
      );

      await session.resizeWindow(72, 16);
      grid = await waitForSkillsMenu(session, 220);
      expect(visibleReirinSkillNames(grid)).toHaveLength(4);
      expect(selectedSkillName(await captureSettledEscapes(session))).toBe(
        initialNames[initialNames.length - 1],
      );

      await session.resizeWindow(120, 28);
      grid = await waitForSkillsMenu(session, 220);
      expect(visibleReirinSkillNames(grid)).toHaveLength(6);
      expect(selectedSkillName(await captureSettledEscapes(session))).toBe(
        initialNames[initialNames.length - 1],
      );

      await session.sendKeys("Down");
      grid = await session.capturePaneGrid();
      expect(visibleReirinSkillNames(grid)[0]).toBe(initialNames[1]);

      await session.sendKeys("Up");
      grid = await session.capturePaneGrid();
      expect(visibleReirinSkillNames(grid)[0]).toBe(initialNames[1]);
      expect(selectedSkillName(await captureSettledEscapes(session))).toBe(
        initialNames[initialNames.length - 1],
      );
      expect(session.isAlive()).toBe(true);
      expect(capturePaneHistory(session, -1000)).not.toContain("Unknown command");

      await session.sendKeys("C-[");
      await session.waitForPane((current) => !current.includes("↑↓ navigate"), 5_000);
      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "model Enter opens the configured provider's catalog and selects through the existing model flow",
    async () => {
      const fixture = createModelsMenuFixture();
      const currentModel = "anthropic/claude-opus-4.8";
      const selectedModel = "private-team/plain-model";
      gateway = startFakeProvider([], {
        models: [
          { id: currentModel, context_window: 1_000_000, max_output_tokens: 32_000 },
          { id: "openai/gpt-5.4", context_window: 400_000, max_output_tokens: 64_000 },
          { id: "catalog/large-model", context_window: 2_000_000 },
          { id: selectedModel, context_window: 128_000 },
        ],
      });
      session = await TmuxSession.create({
        cmd: [REIRIN_BIN, ...debugArgs({ record: fixture.tapePath, recordInput: true })].map(shellQuote).join(" "),
        cwd: fixture.workspace,
        env: gateway.env(fixture.home, { model: `${FAKE_PROVIDER_ID}/${currentModel}` }),
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);
      expect(await session.paneTitle()).toBe(runningBinaryTitle(fixture.workspace));

      const alternateCount = (sequence: string) =>
        countOccurrences(readFileSync(fixture.tapePath).toString("latin1"), sequence);
      const entersBeforeModelMenu = alternateCount("\x1b[?1049h");
      const leavesBeforeModelMenu = alternateCount("\x1b[?1049l");

      await session.sendLiteralText("/mode");
      await session.sendKeys("Enter");
      await waitForModelsMenu(session, 4);
      expect(await session.captureFullScrollback()).not.toContain(`* model: ${currentModel}`);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !current.includes("Models 4"),
        5_000,
      );

      await session.sendLiteralText("/model");
      await session.sendKeys("Tab");
      const stagedPane = await session.waitForPane(
        (current) =>
          composerContains(current, "/model") &&
          current.includes(currentModel) &&
          !current.includes("Models 4"),
        5_000,
      );
      expect(stagedPane).not.toContain("Models 4");
      expect(alternateCount("\x1b[?1049h")).toBe(entersBeforeModelMenu);
      expect(alternateCount("\x1b[?1049l")).toBe(leavesBeforeModelMenu);
      await session.sendKeys("Escape");
      await session.sendKeys("C-u");
      await session.waitForPane(hasEmptyComposer, 5_000);

      await session.sendText("/model");
      let grid = await waitForModelsMenu(session, 4);
      let pane = grid.join("\n");
      expect(pane).toContain("reirin");
      expect(pane).toContain("Type a request below to get started.");
      expect(alternateCount("\x1b[?1049h")).toBe(entersBeforeModelMenu);
      expect(alternateCount("\x1b[?1049l")).toBe(leavesBeforeModelMenu);
      // A single configured provider has no tabs (CHANGELOG: vendor tabs were
      // replaced by one tab per configured provider, shown with two or more).
      expect(pane).not.toContain("[All]");
      expect(pane).not.toContain("[Anthropic]");
      expect(pane).toContain(currentModel);
      expect(pane).toContain("1M context  32K output");
      expect(pane).toContain("Models from profile settings.");
      const headerRow = grid.findIndex((line) => line.includes("Models 4"));
      const firstModelRow = grid.findIndex((line) => line.includes(currentModel));
      const lastModelRow = grid.findIndex((line) => line.includes(selectedModel));
      const statusRow = grid.findIndex((line) =>
        line.includes("Models from profile settings.")
      );
      // The configured catalog lists ids sorted (configured_http catalog_entries).
      const currentRow = grid[firstModelRow]!;
      const openaiRow = grid[firstModelRow + 2]!;
      expect(grid[firstModelRow + 1]).toContain("catalog/large-model");
      const currentFactsColumn = currentRow.indexOf("1M context");
      const openaiFactsColumn = openaiRow.indexOf("400K context");
      const currentNameEnd = currentRow.indexOf(currentModel) + currentModel.length;
      expect(firstModelRow).toBe(headerRow + 2);
      expect(openaiRow).toContain("openai/gpt-5.4");
      expect(statusRow).toBe(lastModelRow + 2);
      expect(currentFactsColumn - currentNameEnd).toBe(2);
      expect(openaiFactsColumn).toBe(currentFactsColumn);
      expect(pane).not.toContain("Current");
      expect(pane).not.toContain("Reasoning");
      // One provider has no tabs, so the live controls offer no provider tab.
      expect(pane).toContain("↑↓ navigate     enter use     esc close");
      expect(pane).not.toContain("tab provider");

      // Tab has no provider tabs to cycle, so the full list stays in place.
      await session.sendKeys("Tab");
      grid = await waitForModelsMenu(session, 4);
      expect(grid.join("\n")).not.toContain("[Anthropic]");

      await session.sendKeys("BTab");
      await waitForModelsMenu(session, 4);
      await session.sendLiteralText("no-such-model");
      pane = await session.waitForText("No models found.", 5_000);
      // No selectable row: only the controls that still act remain.
      expect(pane).toContain("esc close");
      expect(pane).not.toContain("↑↓ navigate");
      expect(pane).not.toContain("enter use");
      expect(pane).not.toContain("tab provider");
      await session.sendKeys("C-u");
      await waitForModelsMenu(session, 4);
      await session.sendLiteralText("large-model");
      grid = await waitForModelsMenu(session, 1);
      pane = grid.join("\n");
      expect(composerContains(pane, "large-model")).toBe(true);
      expect(pane).toContain("catalog/large-model");
      expect(pane).not.toContain("openai/gpt-5.4");

      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && current.includes("reirin") && !current.includes("Models 1"),
        5_000,
      );

      await session.sendText("/model");
      await waitForModelsMenu(session, 4);
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      // A row chosen from the list opens the effort step (CHANGELOG: typed
      // ids commit on Enter; list rows still open effort); Enter keeps default.
      await session.waitForPane(
        (pane) => pane.split("\n").some((line) => !isComposerLine(line) && line.trim() === "❯ default"),
        5_000,
      );
      await session.sendKeys("Enter");
      await session.waitForText(`* Switched to ${selectedModel}`, 5_000);

      const settings = JSON.parse(readFileSync(fixture.settingsPath, "utf8")) as {
        model?: string;
        models?: Record<string, string>;
      };
      expect(settings.models?.[FAKE_PROVIDER_ID]).toBe(selectedModel);
      expect(await session.paneTitle()).toBe(runningBinaryTitle(fixture.workspace));
      expect(session.isAlive()).toBe(true);

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      expect(existsSync(fixture.tapePath)).toBe(true);
      const replay = JSON.parse(
        execFileSync(REIRIN_BIN, ["replay", fixture.tapePath, "--json"], { encoding: "utf8", env: { ...process.env, HOME: fixture.home } }),
      ) as { frame_count: number; stdout_bytes: number };
      expect(replay.frame_count).toBeGreaterThan(0);
      expect(replay.stdout_bytes).toBeGreaterThan(0);
    },
    TEST_TIMEOUT,
  );

  test(
    "Ctrl+P opens the model picker and returns the draft untouched",
    async () => {
      const fixture = createModelsMenuFixture();
      const currentModel = "anthropic/claude-opus-4.8";
      const selectedModel = "private-team/plain-model";
      gateway = startFakeProvider([], {
        models: [
          { id: currentModel, context_window: 1_000_000, max_output_tokens: 32_000 },
          { id: selectedModel, context_window: 128_000 },
        ],
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: gateway.env(fixture.home, { model: `${FAKE_PROVIDER_ID}/${currentModel}` }),
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      await session.sendLiteralText("hello draft");
      await session.sendKeys("Left");
      await session.sendKeys("Left");
      await session.sendKeys("Left");

      await session.sendKeys("C-p");
      let grid = await waitForModelsMenu(session, 2);
      let pane = grid.join("\n");
      expect(pane).not.toContain("[All]");
      expect(pane).not.toContain("tab provider");
      expect(pane).not.toContain("hello draft");
      expect(hasEmptyComposer(pane)).toBe(true);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => composerContains(current, "hello draft") && !current.includes("Models 2"),
        5_000,
      );
      // The cursor is restored with the text: typing lands mid-draft.
      await session.sendLiteralText("X");
      await session.waitForPane(
        (current) => composerContains(current, "hello drXaft"),
        5_000,
      );

      // Enter on a filtered row applies the model directly and still returns
      // the draft instead of seeding the inline /model stages.
      await session.sendKeys("C-p");
      await waitForModelsMenu(session, 2);
      await session.sendLiteralText("plain");
      await session.waitForPane(
        (current) => current.includes(selectedModel) && !current.includes(currentModel),
        5_000,
      );
      await session.sendKeys("Enter");
      await session.waitForText(`* Switched to ${selectedModel}`, 5_000);
      pane = await session.capturePane();
      expect(composerContains(pane, "hello drXaft")).toBe(true);
      expect(composerContains(pane, "/model")).toBe(false);

      const settings = JSON.parse(readFileSync(fixture.settingsPath, "utf8")) as { models?: Record<string, string> };
      expect(settings.models?.[FAKE_PROVIDER_ID]).toBe(selectedModel);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      // The restored cursor sits mid-draft; clear the whole line before /quit.
      await session.sendKeys("C-e");
      await session.sendKeys("C-u");
      await session.waitForPane(hasEmptyComposer, 5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "model picker applies a new model to the next turn while a turn is in flight",
    async () => {
      const fixture = createModelsMenuFixture();
      const currentModel = "anthropic/claude-opus-4.8";
      const nextModel = "provider/next-model";
      const held = heldFakeProviderFinalText();
      gateway = startFakeProvider([held.response, fakeProviderFinalText("NEXT_MODEL_TURN_COMPLETE")], {
        models: [
          { id: currentModel, context_window: 1_000_000, max_output_tokens: 32_000 },
          { id: nextModel, context_window: 128_000 },
        ],
      });

      try {
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          stderrPath: fixture.stderrPath,
          env: gateway.env(fixture.home, { model: `${FAKE_PROVIDER_ID}/${currentModel}` }),
          width: 120,
          height: 32,
        });
        await session.waitForComposer(10_000);
        await session.sendText("Keep this model turn active.");
        await session.waitForText("Thinking", 10_000);

        await session.sendLiteralText("/model");
        await session.sendKeys("Tab");
        await session.waitForPane(
          (pane) => pane.split("\n").some((line) =>
            !isComposerLine(line) && line.includes(nextModel)
          ),
          5_000,
        );
        await session.sendKeys("Enter");
        // A row chosen from the list opens the effort step; Enter keeps its
        // preselected default. The typed id below commits directly.
        await session.waitForPane(
          (pane) => pane.split("\n").some((line) => !isComposerLine(line) && line.trim() === "❯ default"),
          5_000,
        );
        await session.sendKeys("Enter");
        await session.waitForText(`Next turn will use ${currentModel}`, 5_000);

        await session.sendLiteralText(`/model ${nextModel}`);
        await session.sendKeys("Enter");
        await session.waitForText(`Next turn will use ${nextModel}`, 5_000);

        expect(gateway.requests).toHaveLength(1);
        expect(parseChatRequest(gateway.requests[0]!.body).model).toBe(currentModel);
        held.release("IN_FLIGHT_MODEL_PICKER_COMPLETE");
        await session.waitForText("IN_FLIGHT_MODEL_PICKER_COMPLETE", 10_000);
        await session.waitForStableComposer();
        await session.sendText("Use the next model now.");
        await session.waitForText("NEXT_MODEL_TURN_COMPLETE", 10_000);
        expect(gateway.requests).toHaveLength(2);
        expect(parseChatRequest(gateway.requests[1]!.body).model).toBe(nextModel);
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        held.dispose();
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "provider command lists configured providers and routes the next turn to the selection",
    async () => {
      const fixture = createModelsMenuFixture();
      const secondModel = "second/model-x";
      gateway = startFakeProvider([]);
      const second = startFakeProvider([fakeProviderFinalText("SECOND_PROVIDER_REPLY")], {
        models: [{ id: secondModel }],
      });
      try {
        const env = gateway.env(fixture.home, {
          providers: { [FAKE_PROVIDER_ID]: gateway.providerDefinition(), second: second.providerDefinition() },
        });
        writeTestCredentials(fixture.home, { providers: { second: { api_key: FAKE_PROVIDER_KEY } } });
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          stderrPath: fixture.stderrPath,
          env,
          width: 120,
          height: 32,
        });
        await session.waitForComposer(10_000);

        await session.sendText("/provider");
        const pane = await session.waitForPane(
          (current) => current.includes(`${FAKE_PROVIDER_ID}  current`) && current.includes("second"),
          5_000,
        );
        const rows = pane.split("\n").filter((line) => !isComposerLine(line));
        expect(rows.some((line) => line.trim() === `❯ ${FAKE_PROVIDER_ID}  current`)).toBe(true);
        expect(rows.some((line) => line.trim() === "second")).toBe(true);
        await session.sendKeys("Down");
        await session.sendKeys("Enter");
        await session.waitForText(`Switched to second with ${secondModel}.`, 10_000);
        // Selection saves the provider only; its model still resolves from the
        // `model_metadata` default instead of being frozen into `models`.
        const settings = JSON.parse(readFileSync(fixture.settingsPath, "utf8")) as {
          provider?: string;
          models?: Record<string, string>;
        };
        expect(settings.provider).toBe("second");
        expect(settings.models?.second).toBeUndefined();

        await session.waitForStableComposer();
        await session.sendText("Reply from the selected provider.");
        await session.waitForText("SECOND_PROVIDER_REPLY", 10_000);
        expect(gateway.requests).toHaveLength(0);
        expect(second.requests).toHaveLength(1);
        expect(parseChatRequest(second.requests[0]!.body).model).toBe(secondModel);
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        second.stop();
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "skills catalog keeps direct Ctrl-X and escaped Ctrl-X returns to the composer",
    async () => {
      const fixture = createSkillsMenuFixture();
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          ...providerEnv(fixture.home),
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/skills");
      await waitForSkillsMenu(session, 4);
      await session.sendKeys("C-o");
      await session.sendKeys("C-x");

      const grid = await waitForSkillsMenu(session, 4);
      expect(grid.join("\n")).toContain("↑↓ navigate");
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-[");
      await session.waitForPane((current) => !current.includes("↑↓ navigate"), 5_000);
      await session.sendText("/skills");
      await waitForSkillsMenu(session, 4);
      await session.sendHexBytes(["1b", "18"]);
      await session.waitForComposer(5_000);
      expect((await session.capturePane())).not.toContain("Agents & processes");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "Escape closes the inline skills menu without cancelling an active stream",
    async () => {
      const fixture = createSkillsMenuFixture();
      const stream: HeldSkillStream = { cancelled: false };
      gateway = startFakeProvider([() => heldSkillStreamResponse(stream)]);
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: gateway.env(fixture.home),
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      await session.sendText("Keep this response active.");
      await waitForHeldSkillStream(stream);
      // The status row names the streaming phase `Answering` (CHANGELOG: status line rework).
      await session.waitForText("Answering", 10_000);
      await session.sendLiteralText("$");
      await waitForSkillsMenu(session, 4);

      await session.sendKeys("C-[");
      await session.waitForPane(
        (pane) => pane.includes("Answering") && !pane.includes("↑↓ navigate"),
        5_000,
      );
      expect(stream.cancelled).toBe(false);

      stream.release?.();
      await session.waitForText("catalog stream completed", 10_000);
      expect(stream.cancelled).toBe(false);
      expect(gateway.requests).toHaveLength(1);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "Escape closes a visible slash menu without cancelling an active stream",
    async () => {
      const fixture = createSkillsMenuFixture();
      const stream: HeldSkillStream = { cancelled: false };
      gateway = startFakeProvider([() => heldSkillStreamResponse(stream)]);
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: gateway.env(fixture.home),
        width: 72,
        height: 16,
      });
      await session.waitForComposer(10_000);

      await session.sendText("Keep this slash response active.");
      await waitForHeldSkillStream(stream);
      await session.waitForText("Answering", 10_000);
      await session.sendLiteralText("/he");
      await session.waitForText("esc close", 10_000);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) =>
          pane.includes("Answering") &&
          pane.includes("/he") &&
          !pane.includes("esc close"),
        5_000,
      );
      expect(stream.cancelled).toBe(false);

      stream.release?.();
      await session.waitForText("catalog stream completed", 10_000);
      expect(stream.cancelled).toBe(false);
      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
    },
    TEST_TIMEOUT,
  );

  test(
    "file approval returns to the preserved inline skills menu",
    async () => {
      const fixture = createSkillsMenuFixture();
      const target = join(fixture.workspace, "catalog-approval.txt");
      let releaseApproval: () => void = () => {};
      const approvalReady = new Promise<void>((resolve) => {
        releaseApproval = resolve;
      });
      gateway = startFakeProvider([
        async () => {
          await approvalReady;
          return fakeProviderToolCall("catalog_approval", "write_file", {
            path: "catalog-approval.txt",
            content: "must not be written\n",
          });
        },
        fakeProviderFinalText("catalog approval completed"),
      ]);
      const stderrPath = join(fixture.home, "catalog-approval.stderr");
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath,
        env: gateway.env(fixture.home, { permission_mode: "ask" }),
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      await session.sendText("Request the catalog approval fixture.");
      await session.waitForText("Thinking", 10_000);
      await session.sendLiteralText("$");
      await waitForSkillsMenu(session, 4);

      releaseApproval();
      await session.waitForText("catalog-approval.txt", 10_000);
      expect(await session.capturePane()).not.toContain("↑↓ navigate");

      await session.sendKeys("3");
      let grid = await waitForSkillsMenu(session, 4);
      expect(composerContains(grid.join("\n"), "$")).toBe(true);
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-[");
      await session.waitForText("catalog approval completed", 10_000);
      expect(existsSync(target)).toBe(false);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "selected dollar skill token stays formatted after submit and reflow",
    async () => {
      const fixture = createSkillsMenuFixture();
      const gateway = startFakeProvider([fakeProviderFinalText("skill token prompt complete")]);
      try {
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          env: {
            ...gateway.env(fixture.home),
            // The submitted skill token is asserted in its color.
            NO_COLOR: undefined,
          },
          width: 120,
          height: 32,
        });
        await session.waitForComposer(10_000);

        await session.sendKeys("-l '$man'");
        await session.waitForText("managed-menu", 5_000);
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => composerContains(pane, "managed-menu"), 5_000);
        await session.sendKeys("-l 'please'");

        let escapes = await session.capturePaneEscapes();
        expect(escapes).toContain("managed-menu");
        expect(escapes).not.toContain("$managed-menu please");

        await session.sendKeys("Enter");
        await session.waitForText("skill token prompt complete", 10_000);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain("$managed-menu please");
        expect(gateway.requests[0]!.body).toContain(
          join(fixture.home, ".reirin", "skills", "managed-menu"),
        );

        let history = capturePaneHistory(session, -200);
        expect(history).toMatch(/│ managed-menu please/);
        expect(history).not.toMatch(/│ \$managed-menu please/);
        escapes = await session.captureFullScrollbackEscapes();
        let submittedRows = submittedSkillRows(escapes);
        expect(submittedRows).toHaveLength(1);
        expect(submittedRows[0]).toContain("\x1b[38;2;194;192;182mmanaged-menu");

        await session.resizeWindow(80, 24);
        history = capturePaneHistory(session, -200);
        expect(history).toMatch(/│ managed-menu please/);
        expect(history).not.toMatch(/│ \$managed-menu please/);
        escapes = await session.captureFullScrollbackEscapes();
        submittedRows = submittedSkillRows(escapes);
        expect(submittedRows).toHaveLength(1);
        expect(submittedRows[0]).toContain("\x1b[38;2;194;192;182mmanaged-menu");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        gateway.stop();
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "shell variable with no skill match keeps spaces and submits raw",
    async () => {
      const fixture = createMentionGuardFixture();
      const gateway = startFakeProvider([fakeProviderFinalText("raw variable prompt complete")]);
      try {
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          env: gateway.env(fixture.home),
          width: 120,
          height: 32,
        });
        await session.waitForComposer(10_000);

        await session.sendKeys("-l 'Explain echo '");
        await session.sendKeys("-l '$HOME'");
        await session.waitForPane(
          (pane) =>
            composerContains(pane, "Explain echo $HOME") &&
            pane.includes("reirin") &&
            !pane.includes("No skills found."),
          5_000,
        );
        await session.sendKeys("-l ' please'");
        await session.waitForText("Explain echo $HOME please", 5_000);
        expect(await session.capturePane()).not.toContain("Space details");

        await session.sendKeys("Enter");
        await session.waitForText("raw variable prompt complete", 10_000);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain("Explain echo $HOME please");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        gateway.stop();
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "space after matched dollar token inserts and closes the menu",
    async () => {
      const fixture = createMentionGuardFixture();
      const gateway = startFakeProvider([fakeProviderFinalText("mention space prompt complete")]);
      try {
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          env: gateway.env(fixture.home),
          width: 120,
          height: 32,
        });
        await session.waitForComposer(10_000);

        await session.sendKeys("-l '$man'");
        await session.waitForText("managed-menu", 5_000);
        await session.sendKeys("-l ' now'");
        await session.waitForText("$man now", 5_000);
        expect(await session.capturePane()).not.toContain("Space details");

        await session.sendKeys("Enter");
        await session.waitForText("mention space prompt complete", 10_000);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain("$man now");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        gateway.stop();
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "selected duplicate skill binds one advertised location",
    async () => {
      const fixture = createExactSkillsMenuFixture();
      const tracePath = join(fixture.root, "telemetry.jsonl");
      const stderrPath = join(fixture.root, "stderr.log");
      gateway = startFakeProvider([
        fakeProviderFinalText("exact picker selection complete"),
      ]);
      session = await TmuxSession.create({
        cmd: [REIRIN_BIN, ...debugArgs({
          logLevel: "debug",
          telemetryLog: tracePath,
          logScopes: "skill,skills,agent,core",
        })].map(shellQuote).join(" "),
        cwd: fixture.workspace,
        env: gateway.env(fixture.home),
        stderrPath,
        width: 120,
        height: 36,
      });

      const diagnosticSummary =
        "skills: 1 discovery issue; some skills may be missing (ctrl+o to view)";
      await session.waitForText(diagnosticSummary, 10_000);
      await session.waitForComposer(10_000);
      expect(await session.captureFullScrollback()).not.toContain(
        "skill discovery warning:",
      );
      await session.sendKeys("C-o");
      await session.waitForText("skill discovery warning:", 5_000);
      // The transcript wraps at terminal columns, even inside a filename.
      const tracePathPattern = Array.from(tracePath, (char) =>
        char.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"),
      ).join("(?:\\n[ \\t]*)?");
      await session.waitForPane(
        (pane) => new RegExp(`see\\s+"${tracePathPattern}"\\s+for\\s+details`).test(pane),
        5_000,
      );
      await session.sendKeys("C-o");
      await session.waitForComposer(5_000);
      const startupDiagnosticCount = fileMarkerCount(
        tracePath,
        fixture.malformedMarker,
      );
      expect(startupDiagnosticCount).toBeGreaterThan(0);

      await session.sendLiteralText("$exact-picker");
      await session.waitForPane(
        (pane) => countOccurrences(pane, "exact-picker") >= 3,
        5_000,
      );
      await session.sendKeys("Down");
      const selectedRows = (await captureSettledEscapes(session))
        .split("\n")
        .filter((line) => isSelectedMenuRow(line) && line.includes("exact-picker"));
      expect(selectedRows).toHaveLength(1);
      expect(selectedRows[0]).toContain("Workspace");
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => composerContains(pane, "exact-picker"), 5_000);
      await session.sendLiteralText(" inspect the exact selection");
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) =>
          pane.includes("exact picker selection complete") && hasEmptyComposer(pane),
        15_000,
      );

      expect(gateway.requests).toHaveLength(1);
      const firstPrompt = requestMessagesText(gateway.requests[0]!.body);
      expect(firstPrompt).toContain(
        "Use every successfully loaded skill for this query.",
      );
      expect(firstPrompt).toContain(
        "Report blocked or ambiguous requests.",
      );
      expect(firstPrompt).toContain('<skill_content name="exact-picker"');
      expect(firstPrompt).toContain(fixture.workspaceDescription);
      expect(firstPrompt).toContain(fixture.bodyB);
      expect(firstPrompt).not.toContain(fixture.bodyA);

      const loadScrollback = await session.captureFullScrollback();
      expect(countOccurrences(loadScrollback, "1 requested skill loaded")).toBe(1);
      expect(loadScrollback).toContain("Loaded skill exact-picker");
      expect(loadScrollback.indexOf("1 requested skill loaded")).toBeLessThan(
        loadScrollback.indexOf("exact picker selection complete"),
      );
      expect(loadScrollback).not.toContain("1 tool call");

      expect(
        countOccurrences(
          await session.captureFullScrollback(),
          diagnosticSummary,
        ),
      ).toBe(1);
      expect(session.isAlive()).toBe(true);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    45_000,
  );
});
