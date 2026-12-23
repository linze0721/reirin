import { findLog, readTelemetry } from "./telemetry-log";
import { afterEach, expect, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN } from "../evals/eval-helpers";
import {
  chatContentText,
  composerContains,
  debugArgs,
  type FakeProvider,
  FAKE_PROVIDER_MODEL,
  fakeProviderFinalText,
  hasEmptyComposer,
  isHostReminderMessage,
  isVolatileTokenStatusRow,
  lastUserPrompt,
  parseChatRequest,
  startDynamicFakeProvider,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const HAS_TMUX = tmuxAvailable();
const tmuxTest = test.skipIf(!HAS_TMUX);
const TIMEOUT = 90_000;
const COMPOSER_LIMIT_PASTE_TIMEOUT = TIMEOUT * 3;
const COMPOSER_BYTE_LIMIT = 8 * 1024 * 1024;
const PASTE_START = ["1b", "5b", "32", "30", "30", "7e"] as const;
const PASTE_END = ["1b", "5b", "32", "30", "31", "7e"] as const;
const MANAGED_REVIEW_BODY = "GROUP_C_MANAGED_REVIEW_BODY";
const WORKSPACE_REVIEW_BODY = "GROUP_C_WORKSPACE_REVIEW_BODY";

let session: TmuxSession | null = null;
let root: string | null = null;
let stderrPath: string | null = null;
let gateway: FakeProvider | null = null;
let fixtureImagePath: string | null = null;

afterEach(async () => {
  await session?.kill();
  session = null;
  gateway?.stop();
  gateway = null;
  if (root) rmSync(root, { recursive: true, force: true });
  root = null;
  stderrPath = null;
  fixtureImagePath = null;
});

async function startReirin(
  submits: boolean,
  responseCount = 1,
  duplicateReview = false,
  traceScopes?: string,
): Promise<TmuxSession> {
  root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-edit-contracts-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(
    join(home, ".reirin", "settings.json"),
    JSON.stringify({}),
  );
  stderrPath = join(root, "stderr.log");
  writeFileSync(stderrPath, "");
  const tracePath = traceScopes ? join(root, "telemetry.jsonl") : undefined;
  if (tracePath) writeFileSync(tracePath, "");
  fixtureImagePath = join(workspace, "i.png");
  writeFileSync(
    fixtureImagePath,
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
  );
  writeFileSync(join(workspace, "target.txt"), "target\n");
  const skillRoot = join(home, ".reirin", "skills", "review");
  mkdirSync(skillRoot, { recursive: true });
  writeFileSync(
    join(skillRoot, "SKILL.md"),
    `---\nname: review\ndescription: Review the current change\n---\n${MANAGED_REVIEW_BODY}\n`,
  );
  if (duplicateReview) {
    const workspaceSkillRoot = join(workspace, "skills", "review-workspace");
    mkdirSync(workspaceSkillRoot, { recursive: true });
    writeFileSync(
      join(workspaceSkillRoot, "SKILL.md"),
      `---\nname: review\ndescription: Review from the workspace\n---\n${WORKSPACE_REVIEW_BODY}\n`,
    );
  }

  // Without a configured provider the TUI refuses to start, so composer-only
  // tests still get a provider that simply never receives a prompt.
  gateway = startFakeProvider(
    Array.from(
      { length: submits ? responseCount : 0 },
      (_, index) => fakeProviderFinalText(`edit contract complete ${index + 1}`),
    ),
    {
      models: [{
        id: FAKE_PROVIDER_MODEL,
        supports_vision: true,
        supports_tool_use: true,
        // Exercise composer byte limits independently of context compaction.
        context_window: 16_000_000,
        max_output_tokens: 64_000,
      }],
    },
  );

  session = await TmuxSession.create({
    cmd: [REIRIN_BIN, ...debugArgs({ logLevel: "debug", telemetryLog: tracePath, logScopes: traceScopes })]
      .map((arg) => `'${arg.replace(/'/g, `'\\''`)}'`).join(" "),
    cwd: workspace,
    env: {
      ...gateway.env(home),
      // Client composer snapshots live under TMPDIR; keep them in this root.
      TMPDIR: root,
    },
    width: 112,
    height: 32,
    stderrPath,
  });
  await session.waitForComposer(TIMEOUT);
  return session;
}

// The daemon TUI recalls history images from its own composer snapshot
// directory, not from the host's admitted copy under the session.
function historyImageSnapshotPath(): string {
  const snapshotDirs = readdirSync(root!, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && entry.name.startsWith("reirin-image-snapshots-"))
    .map((entry) => entry.name);
  expect(snapshotDirs).toHaveLength(1);
  const imageDir = join(root!, snapshotDirs[0]!);
  const snapshotNames = readdirSync(imageDir)
    .filter((name) => name.endsWith(".bin"));
  expect(snapshotNames).toHaveLength(1);
  return join(imageDir, snapshotNames[0]!);
}

async function waitForProviderRequest(count = 1): Promise<void> {
  await waitForProviderRequestWithin(TIMEOUT, count);
}

async function waitForCompletedTurn(active: TmuxSession, count: number): Promise<void> {
  // The reply can be visible while the root still accepts steering.
  await active.waitForPane(
    (pane) =>
      pane.includes(`edit contract complete ${count}`) &&
      hasEmptyComposer(pane) &&
      !pane.includes("esc esc to interrupt") &&
      !pane.includes("Thinking"),
    TIMEOUT,
  );
}

async function waitForProviderRequestWithin(
  timeout: number,
  count = 1,
): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < timeout) {
    if ((gateway?.requestCount() ?? 0) >= count) return;
    await Bun.sleep(25);
  }
  throw new Error("Timed out waiting for fake provider request");
}

async function waitForTraceOrExit(
  active: TmuxSession,
  expected: Parameters<typeof findLog>[1],
  timeout = TIMEOUT,
): Promise<void> {
  const tracePath = join(root!, "telemetry.jsonl");
  const started = Date.now();
  while (Date.now() - started < timeout) {
    if (!active.isAlive()) return;
    if (findLog(readTelemetry(tracePath).logs, expected)) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for trace: ${JSON.stringify(expected)}`);
}

type ChatPart = { type: string; text?: string; image_url?: { url: string } };

// The prompt is the last user message that is not a host note: named skill
// content arrives as a `<system-reminder>` user message after the prompt.
function userParts(requestIndex = 0): ChatPart[] {
  const message = parseChatRequest(gateway!.requests[requestIndex]!.body).messages
    .filter((entry) => entry.role === "user" && !isHostReminderMessage(entry)).at(-1);
  const content = message?.content;
  if (typeof content === "string") return [{ type: "text", text: content }];
  return Array.isArray(content) ? content as ChatPart[] : [];
}

function userImageCount(requestIndex = 0): number {
  return userParts(requestIndex).filter((part) => part.type === "image_url").length;
}

/** Typed prompt text, without the host-appended `<reirin-turn-context>` block. */
function finalUserText(requestIndex = 0): string {
  return lastUserPrompt(gateway!.requests[requestIndex]!.body);
}

function gatewayPromptText(requestIndex = 0): string {
  return parseChatRequest(gateway!.requests[requestIndex]!.body).messages
    .map((message) => chatContentText(message.content)).join("\n");
}

function expectCleanRuntime(active: TmuxSession): void {
  expect(active.isAlive()).toBe(true);
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}

function textHex(text: string): string[] {
  return Array.from(new TextEncoder().encode(text), (byte) =>
    byte.toString(16).padStart(2, "0")
  );
}

async function pasteExact(active: TmuxSession, text: string): Promise<void> {
  await active.sendHexBytes([
    ...PASTE_START,
    ...textHex(text),
    ...PASTE_END,
  ]);
}

async function selectReviewSkill(
  active: TmuxSession,
  selectWorkspace = false,
): Promise<void> {
  await active.sendLiteralText("$review");
  await active.waitForText("enter use", TIMEOUT);
  if (selectWorkspace) await active.sendKeys("Down");
  await active.sendKeys("Enter");
}

tmuxTest(
  "composer shortcuts pressed immediately after Escape preserve input order",
  async () => {
    const active = await startReirin(true, 2);

    await active.sendLiteralText("abc");
    await active.sendHexBytes(["1b", "01", "58"]);
    await active.sendKeys("Enter");
    await waitForProviderRequest(1);
    expect(finalUserText(0)).toBe("Xabc");

    await waitForCompletedTurn(active, 1);
    await active.sendLiteralText("/");
    await active.sendHexBytes(["1b", "15", ...textHex("after")]);
    await active.sendKeys("Enter");
    await waitForProviderRequest(2);
    expect(finalUserText(1)).toBe("after");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "CRLF paste reaches the provider as one logical newline",
  async () => {
    const active = await startReirin(true);

    await pasteExact(active, "CRLF_SENTINEL_A\r\nCRLF_SENTINEL_B");
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe("CRLF_SENTINEL_A\nCRLF_SENTINEL_B");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "embedded paste terminator cannot execute its same-epoch suffix",
  async () => {
    const active = await startReirin(true, 1, false, "input,theme,resize,native_clear");
    await active.sendLiteralText("PRESERVED_DRAFT");

    await active.sendHexBytes([
      ...PASTE_START,
      ...PASTE_END,
      ...textHex("/version"),
      "0d",
      ...PASTE_END,
    ]);
    await waitForTraceOrExit(active, { scope: "input", bodyIncludes: "reason=unsafe_suffix" });

    expect(gateway?.requestCount()).toBe(0);
    expect(await active.captureFullScrollback()).not.toMatch(/[*✓!✗⊘i] version:/);
    await active.waitForText("PRESERVED_DRAFT", TIMEOUT);

    await active.sendKeys("Enter");
    await waitForProviderRequest();
    expect(finalUserText()).toBe("PRESERVED_DRAFT");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "active paste keeps a trailing escape sequence out of response parsers",
  async () => {
    const active = await startReirin(true, 1, false, "input,theme,resize,native_clear");
    await active.sendLiteralText("ESCAPE_DRAFT");

    await active.sendHexBytes([
      ...PASTE_START,
      ...textHex("paste"),
      ...PASTE_END,
      "1b",
      "5b",
      ...PASTE_END,
    ]);
    await waitForTraceOrExit(active, { scope: "input", bodyIncludes: "reason=unsafe_suffix" });

    expect(gateway?.requestCount()).toBe(0);
    await active.waitForText("ESCAPE_DRAFT", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForProviderRequest();
    expect(finalUserText()).toBe("ESCAPE_DRAFT");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "direct multiline paste reaches the provider with boundary whitespace intact",
  async () => {
    const active = await startReirin(true);
    const exact = "    if True:\n        print(\"x\")\n";

    await pasteExact(active, exact);
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe(exact);
    const submitted = (await active.captureFullScrollback())
      .split("\n")
      .find((line) => line.includes("if True:"));
    expect(submitted).toContain("│     if True:");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "tiny clipped composer exposes hidden rows and preserves the submitted draft",
  async () => {
    const active = await startReirin(true);
    const visibleDraft = "GROUP_I_HIDDEN_ROW\nGROUP_I_CURSOR_ROW";
    const exact = `${visibleDraft}\n`;
    await active.resizeWindow(40, 8, 500);

    await pasteExact(active, visibleDraft);
    let pane = await active.waitForPane(
      (value) => value.includes("↑") && value.includes("GROUP_I_CURSOR_ROW"),
      TIMEOUT,
    );
    expect(pane).not.toContain("GROUP_I_HIDDEN_ROW");

    await pasteExact(active, "\n");
    pane = await active.waitForPane(
      (value) => value.includes("↑") && !value.includes("GROUP_I_CURSOR_ROW"),
      TIMEOUT,
    );
    expect(pane).not.toContain("GROUP_I_HIDDEN_ROW");

    await active.sendKeys("Enter");
    await waitForProviderRequest();
    expect(finalUserText()).toBe(exact);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "absolute non-image path at prompt start reaches the provider",
  async () => {
    const active = await startReirin(true);
    const path = realpathSync(join(root!, "workspace", "target.txt"));
    const prompt = `${path} please inspect`;

    await active.sendLiteralText(prompt);
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe(prompt);
    expect(await active.captureFullScrollback()).not.toContain(
      "Unknown command",
    );
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "typed prompt above the old 4 KiB limit reaches the provider byte-for-byte",
  async () => {
    const active = await startReirin(true);
    const prompt = `BEGIN-${"x".repeat(8192)}-END`;

    await active.sendLiteralText(prompt);
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe(prompt);
    // Chat Completions requests carry no output-token cap, however large the prompt.
    expect(JSON.parse(gateway!.requests[0]!.body)).not.toHaveProperty("max_tokens");
    expect(await active.captureFullScrollback()).not.toContain(
      "local prompt safety limit",
    );
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "multi-megabyte bracketed paste survives edits and resize byte-for-byte",
  async () => {
    const active = await startReirin(true, 1, false, "input");
    const prompt = `PASTE-BEGIN-${"x".repeat(4 * 1024 * 1024 + 1)}-PASTE-END`;

    await active.pasteText(prompt);
    await waitForTraceOrExit(active, { scope: "input", bodyIncludes: "paste end owner=composer" });
    await active.sendKeys("Home");
    await active.sendLiteralText("HEAD-EDIT-");
    await active.sendKeys("End");
    await active.sendLiteralText("-TAIL-EDIT");
    await active.resizeWindow(42, 16);
    await active.resizeWindow(112, 32);
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe(`HEAD-EDIT-${prompt}-TAIL-EDIT`);
    expect(JSON.parse(gateway!.requests[0]!.body)).not.toHaveProperty("max_tokens");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "expanded paste accepts the exact composer byte limit",
  async () => {
    const active = await startReirin(true, 1, false, "input");
    const rune = "🧪";
    const runeBytes = Buffer.byteLength(rune);
    const firstPasteBytes = COMPOSER_BYTE_LIMIT / 2 - runeBytes;
    const secondPasteBytes = COMPOSER_BYTE_LIMIT - firstPasteBytes;
    const firstPaste = rune.repeat(firstPasteBytes / runeBytes);
    const secondPaste = rune.repeat(secondPasteBytes / runeBytes);
    const prompt = firstPaste + secondPaste;
    expect(Buffer.byteLength(prompt)).toBe(COMPOSER_BYTE_LIMIT);

    await active.pasteText(firstPaste);
    await waitForTraceOrExit(
      active,
      { scope: "input", bodyIncludes: `paste end owner=composer bytes=${firstPasteBytes}` },
      COMPOSER_LIMIT_PASTE_TIMEOUT,
    );
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.pasteText(secondPaste);
    await waitForTraceOrExit(
      active,
      { scope: "input", bodyIncludes: `paste end owner=composer bytes=${secondPasteBytes}` },
      COMPOSER_LIMIT_PASTE_TIMEOUT,
    );
    await active.waitForText("[Pasted text #2, 1 line]", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForProviderRequestWithin(COMPOSER_LIMIT_PASTE_TIMEOUT);

    expect(finalUserText()).toBe(prompt);
    expect(await active.captureFullScrollback()).not.toContain(
      "local prompt safety limit",
    );
    expectCleanRuntime(active);
  },
  COMPOSER_LIMIT_PASTE_TIMEOUT * 2,
);

tmuxTest(
  "expanded paste rejects one byte over the composer limit and recovers",
  async () => {
    const active = await startReirin(true);

    await active.pasteText("x".repeat(COMPOSER_BYTE_LIMIT + 1));
    await active.waitForText("local prompt safety limit", TIMEOUT);
    expect(gateway!.requestCount()).toBe(0);

    await active.sendLiteralText("RECOVERY_PROMPT");
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe("RECOVERY_PROMPT");
    expectCleanRuntime(active);
  },
  TIMEOUT * 2,
);

tmuxTest(
  "long paste submitted at a full bottom edge leaves no preview fragment in scrollback",
  async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-paste-submit-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".reirin"), { recursive: true });
    mkdirSync(workspace);
    writeFileSync(join(home, ".reirin", "settings.json"), JSON.stringify({}));
    stderrPath = join(root, "stderr.log");
    writeFileSync(stderrPath, "");

    // The first answer overflows the viewport so its summary sits mid-line at
    // the band bottom; the submitted card is taller than the screen.
    const filler = Array.from(
      { length: 240 },
      (_, index) => `FILLER_ANSWER_LINE_${String(index).padStart(3, "0")}`,
    ).join("\n");
    const dynamicGateway = startDynamicFakeProvider((body) => {
      writeFileSync(join(root!, `request-${dynamicGateway.requests.length}.json`), body);
      return fakeProviderFinalText(
        dynamicGateway.requests.length === 1 ? filler : "SECOND_ANSWER_OK",
      );
    });
    const pasteLines = ["# Pending card probe", ""];
    for (let index = 1; index <= 380; index++) {
      pasteLines.push(`- probe line ${String(index).padStart(3, "0")}`);
    }
    pasteLines.push("", "- PENDING_PROBE_LAST_LINE");

    session = await TmuxSession.create({
      cmd: REIRIN_BIN,
      cwd: workspace,
      width: 168,
      height: 75,
      isolated: true,
      remainOnExit: true,
      minimumHistoryLines: 20_000,
      stderrPath,
      env: {
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        ...dynamicGateway.env(home, { permission_mode: "full-access" }),
      },
    });
    try {
      await session.waitForStableComposer(20_000);
      await session.sendText("Fill the screen.");
      await session.waitForText("FILLER_ANSWER_LINE_239", TIMEOUT);
      await session.waitForStableComposer(20_000);
      const beforeSubmit = await session.captureFullScrollback();
      const priorSummary = beforeSubmit
        .split("\n")
        .find(isVolatileTokenStatusRow)
        ?.trim();
      expect(priorSummary).toBeTruthy();

      await session.pasteText(pasteLines.join("\n"));
      await session.waitForText("Pasted text", 15_000);
      await session.sendKeys("Enter");
      await session.waitForText("SECOND_ANSWER_OK", TIMEOUT);
      await session.waitForStableComposer(20_000);
      const after = await session.captureFullScrollback();

      const cardTailCandidates = after
        .split("\n")
        .filter((line) => line.trim().startsWith("│ - PEND"));
      expect(
        cardTailCandidates.filter(
          (line) => line.trim() === "│ - PENDING_PROBE_LAST_LINE",
        ),
      ).toHaveLength(1);
      expect(
        cardTailCandidates.filter(
          (line) => line.trim() !== "│ - PENDING_PROBE_LAST_LINE",
        ),
      ).toHaveLength(0);
      expect(
        after.split("\n").filter((line) => line.trim() === priorSummary),
      ).toHaveLength(1);
      expect(dynamicGateway.requests).toHaveLength(2);
      expectCleanRuntime(session);
    } finally {
      dynamicGateway.stop();
    }
  },
  TIMEOUT * 2,
);

tmuxTest(
  "terminal characters stay atomic and Ctrl+K joins at EOL",
  async () => {
    const active = await startReirin(false);

    await active.sendLiteralText("A🇺🇸B");
    await active.sendKeys("Left BSpace");
    let pane = await active.waitForPane((value) => value.includes("AB"), TIMEOUT);
    expect(pane).not.toContain("🇺");
    expect(pane).not.toContain("🇸");

    await active.sendKeys("End C-u");
    await pasteExact(active, "alpha\nbeta\ngamma");
    await active.sendKeys("Up");
    await active.sendHexBytes(["0b"]);
    pane = await active.waitForPane(
      (value) => value.includes("alpha") && value.includes("betagamma"),
      TIMEOUT,
    );
    expect(pane).toContain("betagamma");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Home End and control aliases stay on the current logical line",
  async () => {
    const active = await startReirin(true, 2);

    await pasteExact(active, "FIRST\nSECOND\nTHIRD");
    await active.sendKeys("Up Home");
    await active.sendLiteralText("HOME_");
    await active.sendKeys("End");
    await active.sendLiteralText("_END");
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText(0)).toBe("FIRST\nHOME_SECOND_END\nTHIRD");

    await waitForCompletedTurn(active, 1);
    await pasteExact(active, "ONE\nTWO\nTHREE");
    await active.sendKeys("Up");
    await active.sendHexBytes(["01"]);
    await active.sendLiteralText("CTRLA_");
    await active.sendHexBytes(["05"]);
    await active.sendLiteralText("_CTRLE");
    await active.sendKeys("Enter");
    await waitForProviderRequest(2);

    expect(finalUserText(1)).toBe("ONE\nCTRLA_TWO_CTRLE\nTHREE");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "oversized paste edits occur outside the registered placeholder",
  async () => {
    const active = await startReirin(true);
    const pasted = "P".repeat(1001);

    await pasteExact(active, pasted);
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.sendKeys("Left");
    await active.sendLiteralText("EDIT_SENTINEL");
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe(`EDIT_SENTINEL${pasted}`);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "vertical movement stays outside an oversized paste placeholder",
  async () => {
    const active = await startReirin(true);
    const pasted = "V".repeat(1001);

    await pasteExact(active, "x\n");
    await pasteExact(active, pasted);
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.sendKeys("Up Left Right Down");
    await active.sendLiteralText("VERTICAL_SENTINEL");
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe(`x\nVERTICAL_SENTINEL${pasted}`);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+U and Ctrl+Y preserve oversized paste backing text",
  async () => {
    const active = await startReirin(true);
    const pasted = "Y".repeat(1001);

    await pasteExact(active, pasted);
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.sendHexBytes(["15"]);
    await active.sendHexBytes(["19"]);
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe(pasted);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+U and repeated Ctrl+Y restore image attachments with fresh ids",
  async () => {
    const active = await startReirin(true);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await active.sendHexBytes(["15"]);
    await active.sendHexBytes(["19", "19"]);
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe("[Image #2][Image #3]");
    expect(userImageCount()).toBe(2);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+K and Ctrl+Y restore an image attachment",
  async () => {
    const active = await startReirin(true);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await active.sendKeys("Home");
    await active.sendHexBytes(["0b", "19"]);
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe("[Image #2]");
    expect(userImageCount()).toBe(1);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+U and Ctrl+Y preserve the selected duplicate skill source",
  async () => {
    const active = await startReirin(true, 1, true);

    await selectReviewSkill(active, true);
    await active.sendLiteralText("inspect");
    await active.sendHexBytes(["15", "19"]);
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe("$review inspect");
    const prompt = gatewayPromptText();
    expect(prompt).toContain(WORKSPACE_REVIEW_BODY);
    expect(prompt).not.toContain(MANAGED_REVIEW_BODY);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "history recall keeps an oversized paste compact and editable",
  async () => {
    const active = await startReirin(true, 2);
    const pasted = "H".repeat(4138);

    await pasteExact(active, pasted);
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForProviderRequest();
    await waitForCompletedTurn(active, 1);

    await active.sendKeys("Up");
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.sendLiteralText(" EDIT_SHOULD_APPEAR");
    await active.waitForText("EDIT_SHOULD_APPEAR", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForProviderRequest(2);

    expect(finalUserText(1)).toBe(`${pasted} EDIT_SHOULD_APPEAR`);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "history recall resubmits a real image under a fresh id",
  async () => {
    const active = await startReirin(true, 2);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await active.sendLiteralText(" describe history image");
    await active.sendKeys("Enter");
    await waitForProviderRequest();
    await waitForCompletedTurn(active, 1);

    await active.sendKeys("Up");
    await active.waitForText("[Image 2]", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForProviderRequest(2);

    expect(finalUserText(0)).toBe("[Image #1] describe history image");
    expect(finalUserText(1)).toBe("[Image #2] describe history image");
    expect(userImageCount(0)).toBe(1);
    expect(userImageCount(1)).toBe(1);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

for (
  const scenario of [
    {
      name: "corrupt",
      expectedError: "ImageSnapshotCorrupt",
      damage(path: string) {
        writeFileSync(path, Buffer.from("corrupt history snapshot"));
      },
    },
    {
      name: "deleted",
      expectedError: "FileNotFound",
      damage(path: string) {
        rmSync(path, { force: true });
      },
    },
  ]
) {
  tmuxTest(
    `history recall preserves the composer when an image snapshot is ${scenario.name}`,
    async () => {
      const active = await startReirin(true, 1, false, "prompt_history");

      await pasteExact(active, fixtureImagePath!);
      await active.waitForText("[Image 1]", TIMEOUT);
      await active.sendLiteralText(" remember image");
      await active.sendKeys("Enter");
      await waitForProviderRequest();
      await waitForCompletedTurn(active, 1);

      scenario.damage(historyImageSnapshotPath());
      await active.sendLiteralText("KEEP_CURRENT_DRAFT");
      await active.sendKeys("Up");
      await active.sendKeys("Up");
      const rejectionTrace = { scope: "prompt_history", event: "recall_rejected", bodyIncludes: `err=${scenario.expectedError}` };
      await waitForTraceOrExit(active, rejectionTrace);

      expect(active.isAlive()).toBe(true);
      await active.waitForText("KEEP_CURRENT_DRAFT", TIMEOUT);
      expect(readFileSync(stderrPath!, "utf8")).toBe("");
      expect(findLog(readTelemetry(join(root!, "telemetry.jsonl")).logs, rejectionTrace)).toBeDefined();
    },
    TIMEOUT,
  );
}

tmuxTest(
  "history recall preserves duplicate skill provenance without showing it",
  async () => {
    const active = await startReirin(true, 2, true);

    await selectReviewSkill(active, true);
    await active.waitForPane(
      (pane) =>
        composerContains(pane, "review") &&
        !composerContains(pane, "review · workspace skills/"),
      TIMEOUT,
    );
    await active.sendLiteralText("history skill");
    await active.sendKeys("Enter");
    await waitForProviderRequest();
    await waitForCompletedTurn(active, 1);

    await active.sendKeys("Up");
    await active.waitForPane(
      (pane) =>
        composerContains(pane, "history skill") &&
        composerContains(pane, "review") &&
        !composerContains(pane, "review · workspace skills/"),
      TIMEOUT,
    );
    await active.sendKeys("Enter");
    await waitForProviderRequest(2);

    expect(finalUserText(1)).toBe("$review history skill");
    const prompt = gatewayPromptText(1);
    expect(prompt).toContain(WORKSPACE_REVIEW_BODY);
    expect(prompt).not.toContain(MANAGED_REVIEW_BODY);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "typed space claims a skill separator before forward deletion",
  async () => {
    const active = await startReirin(true);

    await selectReviewSkill(active);
    await active.sendLiteralText(" ");
    await active.sendKeys("Home");
    await active.sendHexBytes(["04"]);
    await active.sendLiteralText("KEPT_SPACE");
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe("KEPT_SPACE ");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "typed paste lookalikes remain literal",
  async () => {
    const active = await startReirin(true);
    const pasted = "L".repeat(1001);
    const lookalike = "[Pasted text #1, 999 lines]";

    await pasteExact(active, pasted);
    await active.sendLiteralText(` duplicate ${lookalike}`);
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe(`${pasted} duplicate ${lookalike}`);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "image paths keep sentence punctuation and submit a file",
  async () => {
    const active = await startReirin(true);

    await active.sendLiteralText("inspect i.png,");
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe("inspect [Image #1],");
    expect(userImageCount()).toBe(1);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "typed image lookalikes do not alias registered attachments",
  async () => {
    const active = await startReirin(true);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await active.sendLiteralText(" duplicate [Image #1]");
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe("[Image #2] duplicate [Image #1]");
    expect(userImageCount()).toBe(1);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Alt+D stops before an adjacent registered image",
  async () => {
    const active = await startReirin(true);

    await pasteExact(active, `HEAD ${fixtureImagePath!} TAIL`);
    await active.waitForText("[Image 1]", TIMEOUT);
    await active.sendKeys("Home");
    await active.sendHexBytes(["1b", "64"]);
    await active.sendKeys("Enter");
    await waitForProviderRequest();

    expect(finalUserText()).toBe("[Image #1] TAIL");
    expect(userImageCount()).toBe(1);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "skill entities survive file completion and stay atomic under word edits",
  async () => {
    const active = await startReirin(true, 4);

    await selectReviewSkill(active);
    expect(await active.capturePane()).not.toContain("review ·");
    await active.sendLiteralText("@ta");
    await active.waitForText("target.txt", TIMEOUT);
    await active.sendKeys("Enter");
    await active.waitForText("@target.txt", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForProviderRequest(1);
    expect(finalUserText(0)).toBe("$review @target.txt ");

    await waitForCompletedTurn(active, 1);
    await selectReviewSkill(active);
    await active.sendLiteralText("hello");
    await active.sendHexBytes(["1b", "62", "1b", "62"]);
    await active.sendLiteralText("X");
    await active.sendKeys("Enter");
    await waitForProviderRequest(2);
    expect(finalUserText(1)).toBe("X$review hello");

    await waitForCompletedTurn(active, 2);
    await selectReviewSkill(active);
    await active.sendHexBytes(["1b", "7f"]);
    await active.sendLiteralText("ALT_BACKSPACE_OK");
    await active.sendKeys("Enter");
    await waitForProviderRequest(3);
    expect(finalUserText(2)).toBe("ALT_BACKSPACE_OK");

    await waitForCompletedTurn(active, 3);
    await selectReviewSkill(active);
    await active.sendKeys("Home");
    await active.sendHexBytes(["04"]);
    await active.sendLiteralText("DELETE_OK");
    await active.sendKeys("Enter");
    await waitForProviderRequest(4);
    expect(finalUserText(3)).toBe("DELETE_OK");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);
