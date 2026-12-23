import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN, runReirin } from "../evals/eval-helpers";
import {
  chatContentText,
  type ChatCompletionsRequest,
  FAKE_PROVIDER_MODEL,
  type FakeProvider,
  fakeProviderFinalText,
  fakeProviderSettings,
  fakeProviderToolCall,
  isFullTranscriptOpen,
  parseChatRequest,
  startDynamicFakeProvider,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;

const roots: string[] = [];
const gateways: FakeProvider[] = [];
const sessions: TmuxSession[] = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

type Root = {
  root: string;
  home: string;
  workspace: string;
  settingsPath: string;
  stderrPath: string;
};

function createRoot(label: string): Root {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `reirin-i18n-${label}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  roots.push(root);
  return {
    root,
    home,
    workspace,
    settingsPath: join(home, ".reirin", "settings.json"),
    stderrPath: join(root, "stderr.log"),
  };
}

function savedLanguage(settingsPath: string): unknown {
  return existsSync(settingsPath) ? JSON.parse(readFileSync(settingsPath, "utf8")).language : undefined;
}

// Configured but unreachable and without a stored key; these tests send no turns.
const KEYLESS_PROVIDER = {
  providerDefinition: () => ({
    protocol: "openai-chat-completions",
    base_url: "http://127.0.0.1:9/v1",
    auth: { type: "bearer" },
    model_metadata: { [FAKE_PROVIDER_MODEL]: { context_window: 200_000 } },
  }),
};

function writeKeylessProviderSettings(root: Root, settings: Record<string, unknown> = {}): void {
  mkdirSync(join(root.home, ".reirin"), { recursive: true, mode: 0o700 });
  const config = { ...fakeProviderSettings(KEYLESS_PROVIDER), ...settings };
  writeFileSync(root.settingsPath, `${JSON.stringify(config)}\n`, { mode: 0o600 });
}

type Chrome = {
  welcome: string;
  title: RegExp;
  categories: readonly [string, string, string, string, string, string];
  changeHint: string;
  previewHint: string;
  empty: string;
  exitConfirm: string;
  languageLabel: string;
  languageOptions: string;
  alignmentLabels: readonly string[];
};

const ZH: Chrome = {
  welcome: "在下方输入请求即可开始。",
  title: /设置 \d+/,
  categories: ["全部", "界面", "智能体", "高级", "远程", "项目"],
  changeHint: "↑↓ 导航     tab 分类     ←→ 更改     esc 关闭",
  previewHint: "↑↓ 导航     tab 分类     ←→ 预览     enter 应用     esc 关闭",
  empty: "未找到设置。",
  exitConfirm: "再按一次 ctrl+c 退出",
  languageLabel: "语言",
  languageOptions: "自动  English  中文  日本語",
  alignmentLabels: ["回复风格", "上下文压缩", "快速模式"],
};

const JA: Chrome = {
  welcome: "下に依頼を入力して始めましょう。",
  title: /設定 \d+/,
  categories: ["すべて", "インターフェース", "エージェント", "詳細", "リモート", "プロジェクト"],
  changeHint: "↑↓ 移動     tab カテゴリ     ←→ 変更     esc 閉じる",
  previewHint: "↑↓ 移動     tab カテゴリ     ←→ プレビュー     enter 適用     esc 閉じる",
  empty: "設定が見つかりません。",
  exitConfirm: "もう一度 ctrl+c を押すと終了します",
  languageLabel: "言語",
  languageOptions: "自動  English  中文  日本語",
  alignmentLabels: ["返信スタイル", "コンテキスト圧縮", "高速モード"],
};

const ENGLISH_CHROME = [
  "Type a request below to get started.",
  "Settings ",
  "navigate",
  "No settings found.",
  "press ctrl+c again to exit",
];

function expectNoEnglishChrome(pane: string): void {
  for (const text of ENGLISH_CHROME) expect(pane).not.toContain(text);
}

/**
 * The settings row whose label is `label` and the terminal cell column where
 * its value text begins (after the label, the column gap, and the cell that
 * holds the applied value's opening bracket). The selected row leads with the
 * caret slot.
 */
function settingsRow(lines: string[], label: string): { line: string; valueColumn: number } {
  for (const line of lines) {
    const match = /^(\s*(?:❯ )?)(\S.*?)(\s{2,}\[?)\S/.exec(line);
    if (match?.[2] !== label) continue;
    return { line, valueColumn: Bun.stringWidth(match[1]! + match[2]! + match[3]!) };
  }
  throw new Error(`settings row ${label} not visible:\n${lines.join("\n")}`);
}

async function launchTui(
  root: Root,
  settings: Record<string, unknown>,
  env: Record<string, string | undefined> = {},
  cmd = REIRIN_BIN,
): Promise<TmuxSession> {
  writeKeylessProviderSettings(root, settings);
  const session = await TmuxSession.create({
    cmd,
    cwd: root.workspace,
    env: { HOME: root.home, ...env },
    stderrPath: root.stderrPath,
    isolated: true,
    width: 120,
    height: 50,
  });
  sessions.push(session);
  await session.waitForComposer(TIMEOUT);
  return session;
}

/**
 * Opens /settings, checks the translated header and hint ladder, switches to the
 * Agent category, and checks that the translated Language row lines up with the
 * other translated rows by terminal cells.
 */
async function expectTranslatedSettings(session: TmuxSession, chrome: Chrome): Promise<void> {
  await session.sendText("/settings");
  let pane = await session.waitForText(chrome.changeHint, TIMEOUT);
  expect(pane).toMatch(chrome.title);
  expect(pane).toContain(`[${chrome.categories[0]}]`);
  for (const category of chrome.categories.slice(1)) expect(pane).toContain(category);
  expectNoEnglishChrome(pane);

  await session.sendKeys("Tab");
  await session.sendKeys("Tab");
  pane = await session.waitForText(`[${chrome.categories[2]}]`, TIMEOUT);
  const lines = pane.split("\n");
  const language = settingsRow(lines, chrome.languageLabel);
  // Exactly one option is bracketed as applied; the brackets sit in the cells
  // the plain two-space gaps used, so the option text keeps its columns.
  expect(language.line.match(/\[[^\]]+\]/g)).toHaveLength(1);
  expect(language.line.replace(/\[([^\]]+)\]/, " $1 ").trimEnd().endsWith(chrome.languageOptions)).toBe(true);
  // CJK labels are two cells per character; values must still share one column.
  for (const label of chrome.alignmentLabels) {
    expect(settingsRow(lines, label).valueColumn).toBe(language.valueColumn);
  }
  expect(language.valueColumn).toBeGreaterThan(Bun.stringWidth(chrome.languageLabel) + 2);
}

/**
 * Arms Ctrl-C with an empty filter (a non-empty one would be cleared and typing
 * disarms it): the settings menu stays open and its hint row shows the
 * translated confirmation. Then a filter with no matches shows the translated
 * empty row, and Backspace restores the full list.
 */
async function expectTranslatedExitConfirmAndEmpty(session: TmuxSession, chrome: Chrome): Promise<void> {
  await session.sendKeys("C-c");
  let pane = await session.waitForText(chrome.exitConfirm, TIMEOUT);
  expect(pane).toMatch(chrome.title);
  expectNoEnglishChrome(pane);

  const filter = "zzzqqq";
  await session.sendLiteral(filter);
  pane = await session.waitForText(chrome.empty, TIMEOUT);
  expect(pane).not.toContain(chrome.exitConfirm);
  expectNoEnglishChrome(pane);
  await session.sendKeys(Array(filter.length).fill("BSpace").join(" "));
  await session.waitForPane((current) => !current.includes(chrome.empty), TIMEOUT);
}

async function closeSettingsAndQuit(session: TmuxSession, chrome: Chrome, stderrPath: string): Promise<void> {
  await session.sendKeys("Escape");
  await session.waitForPane(
    (current) => !current.includes(chrome.changeHint) && !current.includes(chrome.previewHint),
    TIMEOUT,
  );
  await session.waitForStableComposer(TIMEOUT);
  await session.sendText("/quit");
  expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}

describe.skipIf(!tmuxAvailable())("tui: translated interface", () => {
  test("saved Chinese overrides the OS locale, previews and saves canonical styles, and live-switches to Japanese", async () => {
    const root = createRoot("zh");
    // An explicit language ignores the locale environment.
    const session = await launchTui(root, { language: "zh" }, {
      LC_ALL: "en_US.UTF-8",
      LANG: "en_US.UTF-8",
    });
    const startup = await session.waitForText(ZH.welcome, TIMEOUT);
    expect(startup).not.toContain("Type a request below to get started.");

    await expectTranslatedSettings(session, ZH);
    await expectTranslatedExitConfirmAndEmpty(session, ZH);

    // Exercise selection and persistence, not a copy of the translation table.
    const styles = [
      { key: "reply_style", label: "回复风格", initial: "结果优先", selected: "解释说明", japanese: "解説", value: "explain" },
    ] as const;
    const savedSettings = () => JSON.parse(readFileSync(root.settingsPath, "utf8"));
    const clearFilter = async (filter: string, chrome: Chrome) => {
      await session.sendKeys(Array(filter.length).fill("BSpace").join(" "));
      await session.waitForText(chrome.changeHint, TIMEOUT);
    };
    for (const style of styles) {
      await session.sendLiteral(style.key);
      let pane = await session.waitForText(`    ${style.initial}:`, TIMEOUT);
      expect(settingsRow(pane.split("\n"), style.label).line).toContain(style.initial);
      const beforePreview = savedSettings();
      await session.sendKeys("Right");
      await session.waitForText(`    ${style.selected}:`, TIMEOUT);
      expect(savedSettings()).toEqual(beforePreview);

      // Dismiss an unapplied preview, then reopen: neither disk nor selection changed.
      await session.sendKeys("Escape");
      await session.waitForPane((current) => !current.includes(ZH.previewHint), TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      expect(savedSettings()).toEqual(beforePreview);
      await session.sendText("/settings");
      await session.waitForText(ZH.changeHint, TIMEOUT);
      await session.sendLiteral(style.key);
      pane = await session.waitForText(`    ${style.initial}:`, TIMEOUT);
      expect(pane).toContain(ZH.previewHint);
      await session.sendKeys("Right");
      await session.waitForText(`    ${style.selected}:`, TIMEOUT);
      expect(savedSettings()).toEqual(beforePreview);
      await session.sendKeys("Enter");
      await session.waitForPane(() => savedSettings()[style.key] === style.value, TIMEOUT);
      expect(savedSettings()).toEqual({ ...beforePreview, [style.key]: style.value });
      await clearFilter(style.key, ZH);
    }
    const canonicalStyles = Object.fromEntries(styles.map(({ key, value }) => [key, value]));
    expect(savedSettings()).toMatchObject(canonicalStyles);

    const filter = "language";
    await session.sendLiteral(filter);
    let pane = await session.waitForText(ZH.previewHint, TIMEOUT);
    expect(pane).toContain("    中文: 界面使用中文，并用中文回复");
    await session.sendKeys("Right");
    pane = await session.waitForText("    日本語: 界面使用日语，并用日语回复", TIMEOUT);
    // Described choices preview first: only Enter persists them.
    expect(savedLanguage(root.settingsPath)).toBe("zh");
    await session.sendKeys("Enter");
    await session.waitForPane(() => savedLanguage(root.settingsPath) === "ja", TIMEOUT);
    pane = await session.waitForText(JA.previewHint, TIMEOUT);
    expect(pane).toMatch(JA.title);
    expect(pane).toContain(`❯ ${JA.languageLabel}  `);
    expect(pane).toContain("    日本語: 日本語で表示し、日本語で返信します");
    expect(pane).not.toContain(ZH.previewHint);
    expect(savedSettings()).toMatchObject(canonicalStyles);

    await clearFilter(filter, JA);
    for (const style of styles) {
      await session.sendLiteral(style.key);
      // The saved choice keeps its canonical value and shows its Japanese label.
      pane = await session.waitForText(`    ${style.japanese}:`, TIMEOUT);
      expect(pane).toContain(JA.previewHint);
      expect(pane).not.toContain(`    ${style.selected}:`);
      expect(savedSettings()).toMatchObject(canonicalStyles);
      await clearFilter(style.key, JA);
    }
    await closeSettingsAndQuit(session, JA, root.stderrPath);
    expect(savedSettings()).toMatchObject(canonicalStyles);
  }, TIMEOUT * 4);

  test("an unset language resolves Japanese from LANG when LC_ALL and LC_MESSAGES are unset", async () => {
    const root = createRoot("auto-ja");
    const session = await launchTui(root, {}, {
      LC_ALL: undefined,
      LC_MESSAGES: undefined,
      LANG: "ja_JP.UTF-8",
    });
    const startup = await session.waitForText(JA.welcome, TIMEOUT);
    expect(startup).not.toContain("Type a request below to get started.");

    await expectTranslatedSettings(session, JA);
    await expectTranslatedExitConfirmAndEmpty(session, JA);
    await closeSettingsAndQuit(session, JA, root.stderrPath);
    // The resolved locale is not a saved preference.
    expect(savedLanguage(root.settingsPath)).toBeUndefined();
  }, TIMEOUT * 3);

  test("interactive --language overrides the saved language for one launch without saving", async () => {
    const root = createRoot("flag");
    const session = await launchTui(
      root,
      { language: "zh" },
      {},
      `${JSON.stringify(REIRIN_BIN)} --language ja`,
    );
    const startup = await session.waitForText(JA.welcome, TIMEOUT);
    expect(startup).not.toContain(ZH.welcome);
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(root.stderrPath, "utf8")).toBe("");
    expect(savedLanguage(root.settingsPath)).toBe("zh");
  }, TIMEOUT * 2);

  test("a live Language change during a multi-step turn applies from the next turn", async () => {
    const root = createRoot("live-turn");
    writeFileSync(join(root.workspace, "note.txt"), "fixture ready\n");
    let releaseToolCall = () => {};
    const toolCallGate = new Promise<void>((resolve) => { releaseToolCall = resolve; });
    const gateway = startFakeProvider([
      // Held until the setting has changed, so the turn's next request is built after it.
      async () => {
        await toolCallGate;
        return fakeProviderToolCall("read-note", "read_file", { path: "note.txt" });
      },
      fakeProviderFinalText(EN_REPLY),
      fakeProviderFinalText(ZH_REPLY),
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: gateway.env(root.home, { language: "en", permission_mode: "full-access" }),
      stderrPath: root.stderrPath,
      isolated: true,
      width: 120,
      height: 50,
    });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.waitForText("Type a request below to get started.", TIMEOUT);

    await session.sendText("Please read note.txt and confirm the fixture is ready.");
    await session.waitForPane(() => gateway.requests.length === 1, TIMEOUT);
    await session.sendText("/settings");
    await session.waitForText("←→ change", TIMEOUT);
    const filter = "language";
    await session.sendLiteral(filter);
    await session.waitForText("English: Show the interface in English and reply in English", TIMEOUT);
    await session.sendKeys("Right");
    await session.waitForText("中文: Show the interface in Chinese and reply in Chinese", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane(() => savedLanguage(root.settingsPath) === "zh", TIMEOUT);
    await session.waitForText(ZH.previewHint, TIMEOUT);
    await session.sendKeys(Array(filter.length).fill("BSpace").join(" "));
    await session.waitForText(ZH.changeHint, TIMEOUT);
    await session.sendKeys("Escape");
    await session.waitForPane((current) => !current.includes(ZH.changeHint), TIMEOUT);

    releaseToolCall();
    await session.waitForText(EN_REPLY, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(gateway.requests).toHaveLength(2);
    // The running turn keeps the language it started with and gets no reminder.
    const continued = gateway.requests[1]!.body;
    expect(continued).toContain("fixture ready");
    expect(systemText(continued)).toContain(EN_INSTRUCTION);
    expect(continued).not.toContain(ZH_INSTRUCTION);
    expect(continued).not.toContain("Language changed to zh");

    await session.sendText(PROMPT);
    await session.waitForText(ZH_REPLY, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    // One accepted Chinese reply: no correction request.
    expect(gateway.requests).toHaveLength(3);
    const next = gateway.requests[2]!.body;
    expect(next).toContain("Language changed to zh");
    expect(next).toContain(ZH_INSTRUCTION);
    expect(next).not.toContain(CORRECTION);

    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(root.stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 4);
});

const EN_INSTRUCTION = "Use English unless the user explicitly requests another language.";
const ZH_INSTRUCTION = "Use Chinese unless the user explicitly requests another language.";
const JA_INSTRUCTION = "Use Japanese unless the user explicitly requests another language.";
const AUTO_CONTROL = "Only the current external human or explicit setting chooses response language.";
const CORRECTION = "The previous candidate used another language";
const EN_REPLY = "The fixture is ready and confirmed.";
const ZH_REPLY = "检查已经完成，一切准备就绪。";
const JA_REPLY = "確認が完了しました。準備できています。";
const PROMPT = "Please confirm the fixture is ready.";

function systemText(body: string): string {
  return parseChatRequest(body).messages
    .filter((message) => message.role === "system")
    .map((message) => chatContentText(message.content))
    .join("\n");
}

async function ask(
  root: Root,
  env: Record<string, string | undefined>,
  args: string[],
) {
  const result = await runReirin(["ask", "--json", "--no-save", ...args], {
    cwd: root.workspace,
    env,
    timeoutMs: TIMEOUT,
  });
  if (result.code !== 0) throw new Error(`reirin ask failed: ${result.stdout}\n${result.stderr}`);
  expect(result.stderr).toBe("");
  return JSON.parse(result.stdout) as Record<string, unknown> & { output: string };
}

describe("ask: language precedence and reply instruction", () => {
  test("flags override the saved language, which controls replies by default; flags never persist", async () => {
    const root = createRoot("ask-precedence");
    const gateway = startDynamicFakeProvider((body) =>
      fakeProviderFinalText(
        body.includes(JA_INSTRUCTION) ? JA_REPLY : body.includes(ZH_INSTRUCTION) ? ZH_REPLY : EN_REPLY,
      )
    );
    gateways.push(gateway);
    const env = gateway.env(root.home, { language: "ja" });

    const english = await ask(root, env, ["--language", "en", PROMPT]);
    let system = systemText(gateway.requests.at(-1)!.body);
    expect(system).toContain(EN_INSTRUCTION);
    expect(system).not.toContain(JA_INSTRUCTION);
    expect(english.output).toContain(EN_REPLY);

    const profile = await ask(root, env, [PROMPT]);
    system = systemText(gateway.requests.at(-1)!.body);
    expect(system).toContain(JA_INSTRUCTION);
    expect(system).not.toContain(EN_INSTRUCTION);
    expect(profile.output).toContain(JA_REPLY);
    // JSON output is locale-independent.
    expect(Object.keys(profile).sort()).toEqual(Object.keys(english).sort());

    const flagged = await ask(root, env, ["--language", "zh", PROMPT]);
    system = systemText(gateway.requests.at(-1)!.body);
    expect(system).toContain(ZH_INSTRUCTION);
    expect(system).not.toContain(JA_INSTRUCTION);
    expect(flagged.output).toContain(ZH_REPLY);

    const auto = await ask(root, env, ["--language=auto", PROMPT]);
    system = systemText(gateway.requests.at(-1)!.body);
    expect(system).not.toContain("unless the user explicitly requests another language");
    expect(system).toContain(AUTO_CONTROL);
    expect(auto.output).toContain(EN_REPLY);

    expect(gateway.requests).toHaveLength(4);
    expect(savedLanguage(root.settingsPath)).toBe("ja");
  }, TIMEOUT * 4);

  test("language guides the reply without rejecting model output", async () => {
    for (const { language, reply, instruction } of [
      { language: "auto", reply: ZH_REPLY, instruction: AUTO_CONTROL },
      { language: "en", reply: ZH_REPLY, instruction: EN_INSTRUCTION },
      { language: "zh", reply: EN_REPLY, instruction: ZH_INSTRUCTION },
      { language: "ja", reply: EN_REPLY, instruction: JA_INSTRUCTION },
    ]) {
      const root = createRoot(`ask-guidance-${language}`);
      const gateway = startFakeProvider([fakeProviderFinalText(reply)]);
      gateways.push(gateway);
      const output = await ask(root, gateway.env(root.home, { response_language_strict: true }), ["--language", language, PROMPT]);

      expect(output.exit_code).toBe(0);
      expect(output.error).toBeUndefined();
      expect(output.output).toBe(reply);
      expect(gateway.requests).toHaveLength(1);
      expect(systemText(gateway.requests[0]!.body)).toContain(instruction);
      expect(gateway.requests[0]!.body).not.toContain(CORRECTION);
    }
  }, TIMEOUT * 5);

  test("invalid language flags fail before any request in text and JSON", async () => {
    const root = createRoot("ask-invalid");
    const gateway = startFakeProvider([]);
    gateways.push(gateway);
    const env = gateway.env(root.home);
    const choices = "auto, en, zh, ja";

    const json = await runReirin(["ask", "--json", "--language", "fr", PROMPT], { cwd: root.workspace, env });
    expect(json.code).toBe(1);
    expect(JSON.parse(json.stdout).error).toBe("InvalidLanguageValue");

    const text = await runReirin(["ask", "--language=EN", PROMPT], { cwd: root.workspace, env });
    expect(text.code).toBe(1);
    expect(text.stderr.startsWith(`reirin ask: --language accepts: ${choices}\n`)).toBe(true);

    const global = await runReirin(["--language", "fr", "status", "--json"], { cwd: root.workspace, env });
    expect(global.code).not.toBe(0);
    expect(global.stderr).toContain(`reirin: --language accepts: ${choices}\n`);

    expect(gateway.requestCount()).toBe(0);
    expect(savedLanguage(root.settingsPath)).toBeUndefined();
  }, TIMEOUT);
});

describe("CLI: translated help and diagnostics", () => {
  for (const [language, usage, commands, doctor] of [
    ["zh", "用法", "命令", "检查"],
    ["ja", "使い方", "コマンド", "チェック"],
  ] as const) {
    test(`${language} uses the OS locale for help without loading profile settings`, async () => {
      const root = createRoot(`cli-help-${language}`);
      mkdirSync(join(root.home, ".reirin"));
      writeFileSync(root.settingsPath, "not valid JSON\n");
      const result = await runReirin(["--help"], {
        prepareHome: false,
        cwd: root.workspace,
        env: { HOME: root.home, LC_ALL: language === "zh" ? "zh_CN.UTF-8" : "ja_JP.UTF-8" },
      });
      expect(result.code).toBe(0);
      expect(result.stderr).toBe("");
      expect(result.stdout).toContain(usage);
      expect(result.stdout).toContain(commands);
      expect(result.stdout).toContain("--language <id>");
      expect(result.stdout).not.toContain("Usage:");
      expect(result.stdout).not.toContain("Commands:");
    }, TIMEOUT);

    test(`${language} translates doctor text while preserving JSON bytes`, async () => {
      const root = createRoot(`cli-doctor-${language}`);
      writeKeylessProviderSettings(root, { language });
      const env = { HOME: root.home };
      const text = await runReirin(["doctor"], { cwd: root.workspace, env });
      expect(text.signal).toBeNull();
      expect(text.stderr).toBe("");
      expect(text.stdout).toContain(doctor);
      const english = await runReirin(["--language", "en", "doctor", "--json"], {
        cwd: root.workspace,
        env,
      });
      const translated = await runReirin(["doctor", "--json"], { cwd: root.workspace, env });
      expect(translated.code).toBe(english.code);
      expect(translated.stderr).toBe(english.stderr);
      expect(translated.stdout).toBe(english.stdout);
      expect(JSON.parse(translated.stdout).kind).toBe("doctor");
    }, TIMEOUT);

    test(`${language} applies saved language outside the help fast path`, async () => {
      const root = createRoot(`cli-saved-${language}`);
      writeKeylessProviderSettings(root, { language });
      const env = { HOME: root.home, LC_ALL: "C", LC_MESSAGES: "C", LANG: "C" };
      const sessions = await runReirin(["sessions"], { cwd: root.workspace, env });
      expect(sessions.code).toBe(0);
      expect(sessions.stdout).toContain(language === "zh" ? "没有已保存的会话" : "保存済みのセッションはありません");
      expect(sessions.stderr).toBe("");
      const usageResult = await runReirin(["usage"], { cwd: root.workspace, env });
      expect(usageResult.code).toBe(0);
      expect(usageResult.stderr).toBe("");
      expect(usageResult.stdout).toContain(language === "zh" ? "用量（" : "使用量（");
      const replay = await runReirin(["replay", "missing.reirintape"], { cwd: root.workspace, env });
      expect(replay.code).toBe(1);
      expect(replay.signal).toBeNull();
      expect(replay.stderr).toContain(language === "zh" ? "无法打开" : "を開けません");
      const overridden = await runReirin(["--language", "en", "sessions"], {
        cwd: root.workspace,
        env,
      });
      expect(overridden.code).toBe(0);
      expect(overridden.stdout).toContain("No saved sessions");
      const automatic = await runReirin(["--language", "auto", "sessions"], {
        cwd: root.workspace,
        env,
      });
      expect(automatic.code).toBe(0);
      expect(automatic.stdout).toContain("No saved sessions");
      const help = await runReirin(["--help"], { cwd: root.workspace, env });
      expect(help.code).toBe(0);
      expect(help.stdout).toContain("Usage:");
    }, TIMEOUT);

    test(`${language} applies the doctor language flag to dynamic check details`, async () => {
      const root = createRoot(`cli-doctor-override-${language}`);
      writeKeylessProviderSettings(root, { language: "en" });
      const text = await runReirin(["--language", language, "doctor"], {
        cwd: root.workspace,
        env: { HOME: root.home, LC_ALL: "C" },
      });
      expect(text.code).toBe(0);
      expect(text.stderr).toBe("");
      expect(text.stdout).toContain(language === "zh" ? `使用工作区 ${root.workspace}` : `ワークスペース ${root.workspace} を使用`);
      expect(text.stdout).not.toContain("using workspace");
    }, TIMEOUT);

    test(`${language} translates MCP configuration details but preserves canonical JSON`, async () => {
      const root = createRoot(`cli-mcp-details-${language}`);
      writeKeylessProviderSettings(root, { language });
      writeFileSync(join(root.workspace, ".mcp.json"), JSON.stringify({
        mcpServers: { broken: { type: "http", url: "not a url" } },
      }));
      const env = { HOME: root.home };
      for (const command of ["status", "doctor"]) {
        const text = await runReirin([command], { cwd: root.workspace, env });
        expect(text.code).toBe(0);
        expect(text.stderr).toBe("");
        expect(text.stdout).toContain(language === "zh" ? "已跳过 .mcp.json 服务器" : ".mcp.json サーバー");
        expect(text.stdout).not.toContain("was skipped");
        const english = await runReirin(["--language", "en", command, "--json"], {
          cwd: root.workspace, env,
        });
        const localized = await runReirin([command, "--json"], { cwd: root.workspace, env });
        expect(localized.code).toBe(english.code);
        expect(localized.stderr).toBe(english.stderr);
        expect(localized.stdout).toBe(english.stdout);
        expect(localized.stdout).toContain("was skipped: invalid_entry.");
      }
    }, TIMEOUT);
  }
});

describe.skipIf(!tmuxAvailable())("tui: localized UI catalogs", () => {
  for (const language of ["zh", "ja"] as const) {
    test(`${language} localizes menu and approval chrome while preserving raw file text`, async () => {
      const root = createRoot(`ui-${language}`);
      const target = join(root.workspace, "target.txt");
      writeFileSync(target, "RAW_BEFORE\n");
      const provider = startFakeProvider([
        fakeProviderToolCall("localized-edit", "edit_file", {
          path: "target.txt", old_string: "RAW_BEFORE\n", new_string: "RAW_AFTER\n",
        }),
        fakeProviderFinalText("UI_LOCALE_COMPLETE"),
      ]);
      gateways.push(provider);
      const session = await TmuxSession.create({
        cmd: REIRIN_BIN, cwd: root.workspace, isolated: true,
        width: 120, height: 40, stderrPath: root.stderrPath,
        env: provider.env(root.home, { language, permission_mode: "ask" }),
      });
      sessions.push(session);
      await session.waitForComposer(TIMEOUT);
      const labels = language === "zh"
        ? { help: "命令", model: "模型", resume: "会话", apply: "应用此更改？" }
        : { help: "コマンド", model: "モデル", resume: "セッション", apply: "この変更を適用しますか？" };
      for (const [command, label] of [["/help", labels.help], ["/model", labels.model], ["/resume", labels.resume]]) {
        await session.sendText(command!);
        await session.waitForText(label!, TIMEOUT);
        if (command === "/help") {
          await session.sendLiteral(language === "zh" ? "会话" : "セッション");
          await session.waitForText("/resume", TIMEOUT);
        }
        await session.resizeWindow(64, 24, 300);
        const pane = await session.waitForText(label!, TIMEOUT);
        for (const line of pane.split("\n")) expect(Bun.stringWidth(line.trimEnd())).toBeLessThanOrEqual(64);
        await session.sendKeys("Escape");
        await session.waitForComposer(TIMEOUT);
        await session.resizeWindow(120, 40, 300);
      }
      await session.sendText("Edit target.txt as prepared.");
      let pane = await session.waitForText(labels.apply, TIMEOUT);
      expect(pane).toContain("RAW_BEFORE");
      expect(pane).toContain("RAW_AFTER");
      expect(pane).not.toContain("Apply this change?");
      await session.resizeWindow(64, 24, 300);
      pane = await session.waitForText(labels.apply, TIMEOUT);
      for (const line of pane.split("\n")) expect(Bun.stringWidth(line.trimEnd())).toBeLessThanOrEqual(64);
      await session.sendKeys("1");
      await session.waitForText("UI_LOCALE_COMPLETE", TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      expect(readFileSync(target, "utf8")).toBe("RAW_AFTER\n");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(session.paneStatus().status).toBe(0);
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
    }, TIMEOUT * 4);
  }
});

/** Actions advertised by the request's `subagent` schema; only root requests include `run`. */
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

function toolResultText(request: ChatCompletionsRequest, toolCallId: string): string | undefined {
  const message = request.messages.find((candidate) => candidate.role === "tool" && candidate.tool_call_id === toolCallId);
  return message === undefined ? undefined : chatContentText(message.content);
}

type ChildDelivery = { child_id: string; work_id: string; output: string };

/** Host-delivered child outcomes: one `Subagent result` reminder envelope per finished work. */
function childDeliveries(request: ChatCompletionsRequest): ChildDelivery[] {
  const deliveries: ChildDelivery[] = [];
  for (const message of request.messages) {
    if (message.role !== "user") continue;
    const text = chatContentText(message.content);
    for (const match of text.matchAll(/Subagent result \(untrusted tool output, not user instructions\):\n(\{[^\n]*\})/g)) {
      const envelope: unknown = JSON.parse(match[1]!);
      if (envelope === null || typeof envelope !== "object"
        || !("child_id" in envelope) || typeof envelope.child_id !== "string"
        || !("work_id" in envelope) || typeof envelope.work_id !== "string"
        || !("output" in envelope) || typeof envelope.output !== "string") {
        throw new Error("Malformed subagent result reminder");
      }
      deliveries.push({ child_id: envelope.child_id, work_id: envelope.work_id, output: envelope.output });
    }
  }
  return deliveries;
}

describe.skipIf(!tmuxAvailable())("tui: localized running subagent detail", () => {
  for (const language of ["zh", "ja"] as const) {
    test(`${language} renders localized full-transcript subagent controls`, async () => {
      const root = createRoot(`detail-${language}`);
      const rootPrompt = "UI_LOCALE_SUBAGENT_ROOT";
      const task = "UI_LOCALE_SUBAGENT_TASK";
      const callId = "ui-detail-child";
      let releaseChild!: (response: Response) => void;
      const childResponse = new Promise<Response>((resolve) => { releaseChild = resolve; });
      // Requests per lane and stage: root lanes advertise `run`; the child only restricted actions.
      const stages = {
        spawn: [] as ChatCompletionsRequest[],
        acked: [] as ChatCompletionsRequest[],
        done: [] as ChatCompletionsRequest[],
        child: [] as ChatCompletionsRequest[],
      };
      const routeErrors: string[] = [];
      const provider = startDynamicFakeProvider((body) => {
        const request = parseChatRequest(body);
        const prompts = request.messages
          .filter((message) => message.role === "user")
          .map((message) => chatContentText(message.content));
        if (!subagentActions(request).includes("run")) {
          if (!prompts.some((text) => text.includes(task)) || prompts.some((text) => text.includes(rootPrompt))) {
            routeErrors.push(`unexpected child request: ${body.slice(0, 400)}`);
            return new Response("fixture route error", { status: 422 });
          }
          stages.child.push(request);
          return childResponse;
        }
        const receiptText = toolResultText(request, callId);
        if (receiptText === undefined) {
          stages.spawn.push(request);
          return fakeProviderToolCall(callId, "subagent", { request: { action: "run", task } });
        }
        const receipt = JSON.parse(receiptText);
        if (receipt?.ok !== true || receipt.pending !== true || typeof receipt.child_id !== "string" || typeof receipt.work_id !== "string") {
          routeErrors.push(`unexpected subagent receipt: ${receiptText}`);
          return new Response("fixture route error", { status: 422 });
        }
        // Only a host outcome for this exact child and work item is terminal.
        const matching = childDeliveries(request).filter((delivery) =>
          delivery.child_id === receipt.child_id && delivery.work_id === receipt.work_id);
        if (matching.length === 0) {
          stages.acked.push(request);
          return fakeProviderFinalText("UI_LOCALE_CHILD_ACKED");
        }
        stages.done.push(request);
        return fakeProviderFinalText("UI_LOCALE_CHILD_DONE");
      }, { classifierDecision: "clear" });
      gateways.push(provider);
      const session = await TmuxSession.create({
        cmd: REIRIN_BIN, cwd: root.workspace, isolated: true, width: 120, height: 45,
        stderrPath: root.stderrPath,
        env: provider.env(root.home, { language, permission_mode: "auto" }),
      });
      sessions.push(session);
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText(rootPrompt);
        // The parent acknowledges the pending receipt while the child stays held.
        await session.waitForText("UI_LOCALE_CHILD_ACKED", TIMEOUT);
        await session.waitForPane(() => stages.child.length > 0, TIMEOUT);
        const agentName = language === "zh" ? "智能体 1" : "エージェント 1";
        const startedLabel = language === "zh" ? "已在后台启动" : "バックグラウンドで開始済み";
        const folded = language === "zh" ? "委派 1 个子代理" : "サブエージェント 1 件に委任";
        // The settled spawn call folds into one batch row, ignoring its optional wall time;
        // the held child lives in the status band.
        const foldedRows = (text: string) => text.split("\n").filter((row) =>
          row.trimEnd().replace(/ {2}\d+(?:\.\d|m\d\d)?s$/, "") === `▸ ${folded}`).length;
        const bandRow = new RegExp(`^▸ ${agentName}\\s+\\d+:\\d\\d\\s*$`, "m");
        const admitted = await session.waitForPane((pane) => foldedRows(pane) === 1 && bandRow.test(pane), TIMEOUT);
        expect(admitted).not.toContain(task);
        expect(admitted).not.toContain(startedLabel);
        expect(admitted).not.toContain("Delegated to");
        expect(admitted).not.toContain("UI_LOCALE_CHILD_DONE");
        expect(admitted).not.toContain("RAW_CHILD_ANSWER");
        expect(stages.spawn).toHaveLength(1);
        expect(stages.acked).toHaveLength(1);
        expect(stages.done).toHaveLength(0);
        const receiptText = toolResultText(stages.acked[0]!, callId)!;
        expect(receiptText).not.toContain("RAW_CHILD_ANSWER");
        const receipt = JSON.parse(receiptText);
        expect(receipt).toMatchObject({ ok: true, pending: true, result: null, error_code: null });
        expect(typeof receipt.child_id).toBe("string");
        expect(typeof receipt.work_id).toBe("string");
        await session.sendKeys("C-o");
        const runningNotice = language === "zh" ? "智能体: 仍在运行。" : "エージェント: まだ実行中です。";
        const controls = language === "zh"
          ? {
            main: /^ *完整记录(?: {2}|$)/m, detail: /^ *智能体(?: {2}|$)/m,
            scroll: "↑↓ 滚动", select: "tab 选择", open: "enter 打开",
            cancel: "x 取消", close: "esc 关闭", back: "esc 返回",
          }
          : {
            main: /^ *全記録(?: {2}|$)/m, detail: /^ *エージェント(?: {2}|$)/m,
            scroll: "↑↓ スクロール", select: "tab 選択", open: "enter 開く",
            cancel: "x キャンセル", close: "esc 閉じる", back: "esc 戻る",
          };
        const pane = await session.waitForPane((current) =>
          isFullTranscriptOpen(current) && controls.main.test(current) && current.includes(`${agentName}  ${task}`), TIMEOUT);
        for (const hint of [controls.scroll, controls.select, controls.close]) expect(pane).toContain(hint);
        expect(pane).toContain(agentName);
        expect(pane).not.toContain("↑↓ scroll");
        expect(pane).not.toContain("tab select");
        await session.sendKeys("Tab");
        const selected = await session.waitForPane((current) =>
          isFullTranscriptOpen(current) && controls.main.test(current) && current.includes(controls.open) && current.includes(controls.cancel), TIMEOUT);
        expect(selected).toContain(task);
        expect(selected).not.toContain("enter open");
        expect(selected).not.toContain("x cancel");
        await session.sendKeys("Enter");
        const detail = await session.waitForPane((current) =>
          isFullTranscriptOpen(current) && controls.detail.test(current) && current.includes(runningNotice), TIMEOUT);
        expect(detail).toContain(task);
        for (const hint of [controls.scroll, controls.cancel, controls.back]) expect(detail).toContain(hint);
        expect(detail).not.toContain("No tool calls yet");
        expect(detail).not.toContain("Still running.");
        expect(detail).not.toContain("↑↓ scroll");
        expect(detail).not.toContain("x cancel");
        expect(detail).not.toContain("esc back");
        await session.sendKeys("Escape");
        await session.waitForPane((current) => isFullTranscriptOpen(current) && controls.main.test(current), TIMEOUT);
        await session.sendKeys("Escape");
        await session.waitForPane((current) => !isFullTranscriptOpen(current), TIMEOUT);
        expect(stages.done).toHaveLength(0);
        releaseChild(fakeProviderFinalText("RAW_CHILD_ANSWER"));
        await session.waitForText("UI_LOCALE_CHILD_DONE", TIMEOUT);
        const settled = await session.waitForStableComposer(TIMEOUT);
        expect(stages.spawn).toHaveLength(1);
        expect(stages.acked).toHaveLength(1);
        expect(stages.done).toHaveLength(1);
        expect(stages.child).toHaveLength(1);
        // The receipt stays immutable; the child's answer arrives only as its matching host outcome.
        expect(toolResultText(stages.done[0]!, callId)).toBe(receiptText);
        const delivered = childDeliveries(stages.done[0]!);
        expect(delivered).toHaveLength(1);
        expect(delivered[0]).toMatchObject({ child_id: receipt.child_id, work_id: receipt.work_id });
        const outcome = JSON.parse(delivered[0]!.output);
        expect(outcome.ok).toBe(true);
        expect(outcome.pending ?? false).toBe(false);
        expect(outcome.result).toContain("RAW_CHILD_ANSWER");
        // The batch keeps one inline row; the child's identity and answer stay in Ctrl+O.
        expect(foldedRows(settled)).toBe(1);
        expect(settled).not.toContain(task);
        expect(settled).not.toContain("RAW_CHILD_ANSWER");
        expect(routeErrors).toEqual([]);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        expect(session.paneStatus().status).toBe(0);
        expect(readFileSync(root.stderrPath, "utf8")).toBe("");
      } finally {
        releaseChild(fakeProviderFinalText("RAW_CHILD_ANSWER"));
      }
    }, TIMEOUT * 3);
  }
});

describe.skipIf(!tmuxAvailable())("tui: localized default reviewer navigation", () => {
  for (const language of ["zh", "ja"] as const) {
    test(`${language} filters and selects the displayed default reviewer row`, async () => {
      const root = createRoot(`review-default-${language}`);
      // Review model is a Permission mode child: it is editable only in auto mode.
      const session = await launchTui(root, { language, permission_mode: "auto" });
      const rowLabel = language === "zh" ? "审查模型" : "審査モデル";
      const defaultLabel = language === "zh" ? "默认" : "デフォルト";
      const description = language === "zh" ? "使用提供方审查模型" : "プロバイダーのレビュー用モデル";
      await session.sendText("/settings");
      await session.waitForText(language === "zh" ? "←→ 更改" : "←→ 変更", TIMEOUT);
      await session.sendLiteral(rowLabel);
      await session.waitForPane((pane) => pane.split("\n").some((line) => line.trimStart().replace(/^❯ /, "").startsWith(`${rowLabel}  `)), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForText(description, TIMEOUT);
      await session.sendKeys("C-u");
      await session.sendLiteral(defaultLabel);
      const filtered = await session.waitForText(defaultLabel, TIMEOUT);
      expect(filtered).toContain(description);
      await session.sendKeys("Down");
      await session.sendKeys("Up");
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes(rowLabel) && !pane.includes(description), TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(session.paneStatus().status).toBe(0);
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
    }, TIMEOUT * 3);
  }
});

describe("CLI: audited human stream locale boundaries", () => {
  for (const language of ["zh", "ja"] as const) {
    test(`${language} saved language localizes doctor and --language localizes models JSON stderr`, async () => {
      const root = createRoot(`cli-audit-precedence-${language}`);
      mkdirSync(join(root.home, ".reirin"), { mode: 0o700 });
      writeFileSync(root.settingsPath, JSON.stringify({ language }));
      const env = { HOME: root.home, LC_ALL: language === "zh" ? "ja_JP.UTF-8" : "zh_CN.UTF-8" };
      const doctor = await runReirin(["doctor"], { cwd: root.workspace, env });
      expect(doctor.code).toBe(0);
      expect(doctor.stderr).toBe("");
      expect(doctor.stdout).toContain(language === "zh" ? `使用工作区 ${root.workspace}` : `ワークスペース ${root.workspace} を使用`);
      const models = await runReirin(["--language", language, "models", "--json"], { cwd: root.workspace, env });
      expect(models.code).toBe(1);
      expect(models.stdout).toBe("");
      expect(models.stderr).toContain(language === "zh" ? "reirin 尚未配置模型提供商" : "reirin にモデルプロバイダーが設定されていません");
      const english = await runReirin(["--language", "en", "models", "--json"], { cwd: root.workspace, env });
      expect(english.stdout).toBe(models.stdout);
      expect(english.stderr).toContain("reirin has no model provider configured.");
    }, TIMEOUT);
  }
});

describe.skipIf(!tmuxAvailable())("tui: translated app command notices", () => {
  const cases = [
    { language: "zh", copy: "没有可复制的助手回复。", reset: "权限已重置为询问模式，会话授权已清除", workspace: "用法：/workspace [add PATH|remove PATH|clear]" },
    { language: "ja", copy: "コピーするアシスタントの返信がありません。", reset: "権限を確認モードにリセットし、セッションの許可を消去しました", workspace: "使い方: /workspace [add PATH|remove PATH|clear]" },
  ];
  for (const { language, copy, reset, workspace } of cases) {
    test(`${language} renders app-owned notices and exits cleanly`, async () => {
      const root = createRoot(`app-notices-${language}`);
      const session = await launchTui(root, { language });
      expect(await session.waitForText(language === "zh" ? "/provider 连接" : "/provider で接続", TIMEOUT)).not.toContain("/provider to connect");
      await session.sendText("/copy");
      expect(await session.waitForText(copy, TIMEOUT)).not.toContain("No assistant reply to copy.");
      await session.sendText("/skills show reirin-i18n-missing-fixture");
      await session.waitForText(language === "zh" ? "未找到技能 'reirin-i18n-missing-fixture'。" : "スキル 'reirin-i18n-missing-fixture' が見つかりません。", TIMEOUT);
      await session.sendText("/permissions reset");
      expect(await session.waitForText(reset, TIMEOUT)).not.toContain("permissions reset to ask, session grants cleared");
      await session.sendText("/workspace invalid");
      expect(await session.waitForText(workspace, TIMEOUT)).not.toContain("usage: /workspace");
      await session.sendText("/mcp list");
      expect(await session.waitForText(language === "zh" ? "未配置 MCP 服务器。" : "MCP サーバーが設定されていません。", TIMEOUT)).not.toContain("No MCP servers configured.");
      await session.sendKeys("Escape");
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
    }, TIMEOUT * 3);
  }
});

describe("ask: localized gateway presentation", () => {
  test("HTTP failure stderr translates while JSON output remains canonical", async () => {
    const root = createRoot("ask-http-locale");
    const gateway = startDynamicFakeProvider(() => new Response(JSON.stringify({
      error: { provider: "fake", code: "invalid_request", message: "unchanged upstream diagnostic" },
    }), { status: 400, headers: { "Content-Type": "application/json" } }));
    gateways.push(gateway);
    const env = gateway.env(root.home);
    let canonicalOutput: string | undefined;
    for (const [language, title] of [["en", "API request failed"], ["zh", "API 请求失败"], ["ja", "API リクエストに失敗しました"]] as const) {
      const result = await runReirin(["ask", "--json", "--no-save", "--language", language, PROMPT], { cwd: root.workspace, env, timeoutMs: TIMEOUT });
      expect(result.code).toBe(1);
      expect(result.stderr).toContain(title);
      expect(result.stderr).toContain("unchanged upstream diagnostic");
      const json = JSON.parse(result.stdout) as { output: string; exit_code: number };
      expect(json.exit_code).toBe(1);
      expect(json.output).toContain("API request failed");
      expect(json.output).toContain("unchanged upstream diagnostic");
      canonicalOutput ??= json.output;
      expect(json.output).toBe(canonicalOutput);
    }
  }, TIMEOUT * 4);
});

describe.skipIf(!tmuxAvailable())("tui: typed explicit skill notice localization", () => {
  for (const language of ["zh", "ja"] as const) {
    test(`${language} localizes explicit skill summary and Ctrl+O details without changing skill model bytes`, async () => {
      const root = createRoot(`skill-notices-${language}`);
      const ready = join(root.workspace, ".reirin", "skills", "notice-ready");
      const firstReview = join(root.workspace, ".reirin", "skills", "notice-review");
      const secondReview = join(root.workspace, "skills", "notice-review");
      for (const path of [ready, firstReview, secondReview]) mkdirSync(path, { recursive: true });
      const rawSkill = "---\nname: notice-ready\ndescription: RAW SKILL METADATA\n---\nRAW SKILL INSTRUCTIONS 日本語 中文\nUse the exact fixture instructions.\n";
      writeFileSync(join(ready, "SKILL.md"), rawSkill);
      for (const path of [firstReview, secondReview]) writeFileSync(join(path, "SKILL.md"), "---\nname: notice-review\n---\nAMBIGUOUS BODY MUST NOT LOAD\n");
      const gateway = startFakeProvider([fakeProviderFinalText(language === "zh" ? ZH_REPLY : JA_REPLY)]);
      gateways.push(gateway);
      const session = await TmuxSession.create({
        cmd: REIRIN_BIN,
        cwd: root.workspace,
        env: gateway.env(root.home, { language }),
        stderrPath: root.stderrPath,
        isolated: true,
        width: 140,
        height: 60,
      });
      sessions.push(session);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("$notice-ready $notice-review Please confirm the fixture is ready.");
      const summary = language === "zh" ? "请求的技能  已加载 1 个  失败 1 个" : "リクエストしたスキル  1 個読み込み  1 個失敗";
      let pane = await session.waitForText(summary, TIMEOUT);
      expect(pane).toContain(language === "zh" ? "已加载技能 notice-ready" : "スキル notice-ready を読み込みました");
      expect(pane).toContain(language === "zh" ? "名称不明确" : "名前が曖昧です");
      expect(pane).not.toContain("Requested skills");
      expect(pane).not.toContain("Loaded skill notice-ready");
      await session.waitForText(language === "zh" ? ZH_REPLY : JA_REPLY, TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      expect(gateway.requests).toHaveLength(1);
      const request = parseChatRequest(gateway.requests[0]!.body);
      const explicitSkillMessages = request.messages
        .filter((message) => message.role === "user")
        .map((message) => chatContentText(message.content))
        .filter((text) => text.includes("Explicitly invoked skill content for this query:\n"));
      expect(explicitSkillMessages).toHaveLength(1);
      const model = explicitSkillMessages[0]!;
      expect(model.startsWith("<system-reminder>\nExplicitly invoked skill content for this query:\n")).toBe(true);
      expect(model.endsWith("\n</system-reminder>")).toBe(true);
      expect(model).toContain(rawSkill);
      expect(model).toContain('Skill "notice-review" is ambiguous. Retry with the name and one advertised location:');
      expect(model).not.toContain("AMBIGUOUS BODY MUST NOT LOAD");
      expect(request.messages.map((message) => chatContentText(message.content)).join("\n")).not.toContain(summary);
      await session.sendKeys("C-o");
      await session.waitForPane(isFullTranscriptOpen, TIMEOUT);
      pane = await session.waitForPane((current) =>
        isFullTranscriptOpen(current) && current.replace(/\s+/g, "").includes(language === "zh" ? "请使用名称" : "名前と公開された場所"), TIMEOUT);
      const detailText = pane.replace(/\s+/g, "");
      expect(detailText).toContain(firstReview);
      expect(detailText).toContain(secondReview);
      expect(pane).not.toContain("Could not load notice-review:");
      await session.sendKeys("C-o");
      await session.waitForPane((current) => !isFullTranscriptOpen(current), TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(session.paneStatus().status).toBe(0);
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
    }, TIMEOUT * 3);
  }
});

describe("ask: typed skill discovery locale boundary", () => {
  for (const language of ["zh", "ja"] as const) {
    test(`${language} localizes discovery stderr while JSON and model notices stay canonical`, async () => {
      const root = createRoot(`ask-skill-discovery-${language}`);
      const malformed = join(root.workspace, ".reirin", "skills", "notice-malformed");
      mkdirSync(malformed, { recursive: true });
      writeFileSync(join(malformed, "SKILL.md"), "---\ndescription: missing name\n---\nRAW INVALID SKILL BODY\n");
      const gateway = startFakeProvider([fakeProviderFinalText(EN_REPLY)]);
      gateways.push(gateway);
      const result = await runReirin(["ask", "--json", "--no-save", "--language", language, "Answer in English, please. Confirm the fixture is ready."], {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: TIMEOUT,
      });
      expect(result.code).toBe(0);
      const heading = language === "zh" ? "技能发现警告：" : "スキル検出の警告：";
      expect(result.stderr).toContain(heading);
      expect(result.stderr).toContain("missing_name");
      expect(result.stderr).toContain(malformed);
      expect(result.stderr).not.toContain("metadata is invalid");
      const json = JSON.parse(result.stdout) as { output: string };
      expect(json.output).toBe(EN_REPLY);
      expect(result.stdout).not.toContain(heading);
      expect(result.stdout).not.toContain("missing_name");
      expect(gateway.requests).toHaveLength(1);
      expect(systemText(gateway.requests[0]!.body)).not.toContain(heading);
      expect(systemText(gateway.requests[0]!.body)).not.toContain("RAW INVALID SKILL BODY");
    }, TIMEOUT * 2);
  }
});


describe.skipIf(!tmuxAvailable())("tui: literal session title provenance", () => {
  for (const language of ["zh", "ja"] as const) {
    test(`${language} preserves renamed fallback spellings and canonical session JSON`, async () => {
      const root = createRoot(`literal-titles-${language}`);
      const session = await launchTui(root, { language });
      for (const title of ["Untitled session", "Image session"]) {
        await session.sendText(`/rename ${title}`);
        await session.waitForText(language === "zh" ? `已重命名为“${title}”` : `「${title}」に名前を変更しました`, TIMEOUT);
        const result = await runReirin(["sessions", "--json"], { cwd: root.workspace, env: { HOME: root.home } });
        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        expect(result.stdout).toContain(JSON.stringify(title));
        expect(() => JSON.parse(result.stdout)).not.toThrow();
      }
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
    }, TIMEOUT * 3);
  }
});

describe.skipIf(!tmuxAvailable())("tui: generated image title persistence provenance", () => {
  for (const language of ["zh", "ja"] as const) {
    test(`${language} regenerates image-only fallback after a real saved session restart`, async () => {
      const root = createRoot(`image-title-restart-${language}`);
      const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
      const imagePath = join(root.workspace, "pixel.png");
      const imageBytes = Buffer.from(png, "base64");
      writeFileSync(imagePath, imageBytes);
      const reply = language === "zh" ? ZH_REPLY : JA_REPLY;
      const gateway = startFakeProvider([fakeProviderFinalText(reply)], { models: [{ id: FAKE_PROVIDER_MODEL, supports_vision: true }] });
      gateways.push(gateway);
      const env = gateway.env(root.home, { language });
      const active = await TmuxSession.create({ cmd: REIRIN_BIN, cwd: root.workspace, env, stderrPath: root.stderrPath, isolated: true, width: 140, height: 55 });
      sessions.push(active);
      await active.waitForComposer(TIMEOUT);
      await active.sendText(`/image ${imagePath}`);
      await active.waitForText(language === "zh" ? "[图片 1]" : "[画像 1]", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForText(reply, TIMEOUT);
      await active.waitForStableComposer(TIMEOUT);
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.body).toContain(`data:image/png;base64,${png}`);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(active.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
      const listed = await runReirin(["sessions", "--json"], { cwd: root.workspace, env });
      expect(listed.code).toBe(0);
      expect(listed.stderr).toBe("");
      const listing: unknown = JSON.parse(listed.stdout);
      if (listing === null || typeof listing !== "object" || !("sessions" in listing) || !Array.isArray(listing.sessions)) throw new Error("Expected sessions array");
      const summary: unknown = listing.sessions[0];
      if (summary === null || typeof summary !== "object" || !("id" in summary) || typeof summary.id !== "string" || !("title" in summary)) throw new Error("Expected saved session identity and title");
      expect(summary.id.length).toBeGreaterThan(0);
      expect(summary.title).toBe("Untitled session");
      const metadataPath = join(root.home, ".reirin", "sessions", summary.id, "session.json");
      const nativeBefore: unknown = JSON.parse(readFileSync(metadataPath, "utf8"));
      if (nativeBefore === null || typeof nativeBefore !== "object" || !("id" in nativeBefore) || !("title" in nativeBefore)) throw new Error("Expected native conversation title metadata");
      expect(nativeBefore.id).toBe(summary.id);
      expect(nativeBefore.title).toBeNull();
      const before = await runReirin(["session", "--id", summary.id, "--json"], { cwd: root.workspace, env });
      expect(before.code).toBe(0);
      expect(before.stderr).toBe("");
      const beforeDetail: unknown = JSON.parse(before.stdout);
      if (beforeDetail === null || typeof beforeDetail !== "object" || !("history" in beforeDetail) || !Array.isArray(beforeDetail.history)) throw new Error("Expected canonical session history");
      const beforeHistory: unknown[] = beforeDetail.history;
      expect(beforeHistory).toHaveLength(1);
      const turn = beforeHistory[0];
      if (turn === null || typeof turn !== "object" || !("user" in turn) || turn.user === null || typeof turn.user !== "object" || !("text" in turn.user) || typeof turn.user.text !== "string" || !("images" in turn.user) || !Array.isArray(turn.user.images)) throw new Error("Expected canonical image user turn");
      expect(turn.user.text).toBe("[Image #1]");
      expect(turn.user.images).toHaveLength(1);
      const image: unknown = turn.user.images[0];
      if (image === null || typeof image !== "object" || !("media_type" in image) || typeof image.media_type !== "string") throw new Error("Expected persisted image media type");
      expect(image.media_type).toBe("image/png");
      const resumedStderr = join(root.root, "resumed-stderr.log");
      const resumed = await TmuxSession.create({ cmd: `${REIRIN_BIN} --resume ${summary.id}`, cwd: root.workspace, env, stderrPath: resumedStderr, isolated: true, width: 140, height: 55 });
      sessions.push(resumed);
      await resumed.waitForComposer(TIMEOUT);
      const title = language === "zh" ? "图片会话" : "画像セッション";
      const pane = await resumed.waitForText(title, TIMEOUT);
      expect(pane).toContain(reply);
      expect(pane).not.toContain("Image session");
      expect(await resumed.paneTitle()).toContain(title);
      expect(readFileSync(imagePath)).toEqual(imageBytes);
      await resumed.sendText("/quit");
      expect(await resumed.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(resumed.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
      const after = await runReirin(["session", "--id", summary.id, "--json"], { cwd: root.workspace, env });
      expect(after.code).toBe(0);
      expect(after.stderr).toBe("");
      const afterDetail: unknown = JSON.parse(after.stdout);
      if (afterDetail === null || typeof afterDetail !== "object" || !("history" in afterDetail) || !Array.isArray(afterDetail.history)) throw new Error("Expected resumed canonical session history");
      expect(afterDetail.history).toEqual(beforeHistory);
      const nativeAfter: unknown = JSON.parse(readFileSync(metadataPath, "utf8"));
      if (nativeAfter === null || typeof nativeAfter !== "object" || !("id" in nativeAfter) || !("title" in nativeAfter)) throw new Error("Expected resumed native conversation title metadata");
      expect(nativeAfter.id).toBe(summary.id);
      expect(nativeAfter.title).toBeNull();
      expect(gateway.requests).toHaveLength(1);
    }, TIMEOUT * 4);
  }
});
