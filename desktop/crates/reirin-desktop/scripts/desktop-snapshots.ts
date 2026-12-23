#!/usr/bin/env bun
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

export const REPO_ROOT = resolve(import.meta.dirname, "../../../..");
export const DEFAULT_OUT = "/tmp/reirin-desktop-snapshots";
export const SIZE = "1440x940";
const LOCALES = ["en", "zh", "ja"] as const;
const APPEARANCES = ["light", "dark"] as const;

export type TreeElement = { path: string; key?: string; text?: string; label?: string; role?: string };
export type Tree = { elements: TreeElement[]; dark_system: boolean };

export function desktopBinary(): string {
  const binary = resolve(process.env.REIRIN_DESKTOP_BIN ?? join(REPO_ROOT, "desktop/target/release/reirin-desktop"));
  if (!existsSync(binary)) {
    throw new Error(`Missing ${binary}; build with cargo build --release --manifest-path desktop/Cargo.toml -p reirin-desktop, or set REIRIN_DESKTOP_BIN`);
  }
  return binary;
}

export function vulkanEnv(): Record<string, string> {
  const icd = "/usr/share/vulkan/icd.d/lvp_icd.x86_64.json";
  if (!existsSync(icd)) throw new Error(`Missing lavapipe ICD ${icd}; install mesa-vulkan-drivers`);
  return { VK_ICD_FILENAMES: icd };
}

// Do not inherit a real profile, credentials, daemon configuration, or XDG state.
export function isolatedEnv(home: string): Record<string, string> {
  const env: Record<string, string> = {};
  for (const key of ["PATH", "LANG", "LC_ALL", "FONTCONFIG_FILE", "FONTCONFIG_PATH", "LD_LIBRARY_PATH"]) {
    if (process.env[key] !== undefined) env[key] = process.env[key]!;
  }
  const dirs = { HOME: home, XDG_CONFIG_HOME: join(home, ".config"), XDG_CACHE_HOME: join(home, ".cache"),
    XDG_DATA_HOME: join(home, ".local/share"), XDG_STATE_HOME: join(home, ".local/state"), XDG_RUNTIME_DIR: join(home, "run") };
  for (const dir of Object.values(dirs)) mkdirSync(dir, { recursive: true, mode: 0o700 });
  return { ...env, ...dirs, ...vulkanEnv() };
}

export function run(binary: string, args: string[], env: Record<string, string>, cwd = REPO_ROOT): string {
  const result = Bun.spawnSync([binary, ...args], { cwd, env, stdout: "pipe", stderr: "pipe" });
  if (result.exitCode !== 0) {
    throw new Error(`${binary} ${args.join(" ")} exited ${result.exitCode}\n${result.stdout.toString()}${result.stderr.toString()}`);
  }
  return result.stdout.toString();
}

export function readTree(path: string): Tree {
  const tree = JSON.parse(readFileSync(path, "utf8")) as Tree;
  if (!Array.isArray(tree.elements) || tree.elements.length === 0) throw new Error(`${path}: missing Rune elements`);
  return tree;
}

export function expectTree(tree: Tree, label: string, checks: Array<[string, (elements: TreeElement[]) => boolean]>): void {
  const failures = checks.filter(([, check]) => !check(tree.elements)).map(([name]) => name);
  if (failures.length) throw new Error(`${label}: ${failures.join("; ")}`);
}

export function expectPng(path: string): void {
  const png = readFileSync(path);
  if (png.length <= 8 || !png.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]))) {
    throw new Error(`${path}: no PNG snapshot was rendered`);
  }
}

export function transcriptHas(elements: TreeElement[], text: string): boolean {
  return elements.some((element) => element.path.includes("/block/") && (element.text ?? "").includes(text));
}

export function composerEmpty(elements: TreeElement[]): boolean {
  const input = elements.find((element) => element.path.includes("/composer-input/") && element.key === "input");
  return input !== undefined && (input.text ?? "") === "";
}

export function writeJson(path: string, value: unknown): void {
  writeFileSync(path, `${JSON.stringify(value, null, 2)}\n`);
}

function fixtureSession(fixtures: string): string {
  const lines = readFileSync(join(fixtures, "queries.jsonl"), "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
  const attach = lines.find((line) => line.method === "_reirin/session/attach");
  const reply = lines.find((line) => line.id === attach?.id && line.result?.snapshot);
  const id = reply?.result.snapshot.session.session_id;
  if (typeof id !== "string" || !id) throw new Error(`${fixtures}: no fixture attach snapshot session`);
  return id;
}

function demoArgs(view: string, locale: string, appearance: string, out: string, name: string, fixtures: string): string[] {
  return ["--demo", "--demo-view", view, "--fixtures", fixtures, "--locale", locale, "--appearance", appearance,
    "--theme", appearance, "--size", SIZE, "--snap", join(out, `${name}.png`), "--tree", join(out, `${name}.json`)];
}

const TYPED = "Summarize the replay gap handling.";
function inputFlow(binary: string, env: Record<string, string>, out: string, locale: string, fixtures: string): string {
  const name = `input-${locale}`;
  const script = join(out, `${name}-script.json`);
  // The actual fixture is mid-turn with an image attachment. Follow-up is the admitted
  // submit mode; prompt is busy and steering cannot carry the fixture attachment.
  writeJson(script, { events: [
    { t: 0.2, type: "tap", key: "composer-input" },
    { t: 0.4, type: "key", name: "a", cmd: true },
    { t: 0.5, type: "type", text: TYPED, every: 0.015 },
    { t: 1.6, type: "tap", key: "composer-follow-up" },
    { t: 2.2, type: "tap", key: "pending-choice-allow-once" },
    { t: 3.0, type: "mark", name: "end" },
  ] });
  run(binary, [...demoArgs("transcript", locale, "dark", out, name, fixtures), "--script", script, "--at", "mark:end"], env);
  expectPng(join(out, `${name}.png`));
  expectTree(readTree(join(out, `${name}.json`)), name, [
    ["the typed follow-up reached the transcript", (elements) => transcriptHas(elements, TYPED)],
    ["the consumed composer is empty", composerEmpty],
    ["the consumed image attachment is removed", (elements) => !elements.some((element) => element.key?.startsWith("composer-attachment-"))],
    ["the permission card is resolved", (elements) => !elements.some((element) => element.key?.startsWith("interaction-") || element.key?.startsWith("pending-choice-"))],
  ]);
  return name;
}

function options(args: string[]): { out: string; fixtures: string; views: string[]; locales: string[] } {
  const result = { out: DEFAULT_OUT, fixtures: join(REPO_ROOT, "desktop/fixtures/protocol"), views: [] as string[], locales: [] as string[] };
  for (let i = 0; i < args.length; i++) {
    const key = args[i]!;
    if (!["--out", "--fixtures", "--view", "--locale"].includes(key)) throw new Error(`Unknown option ${key}; use --help`);
    const value = args[++i];
    if (!value || value.startsWith("--")) throw new Error(`${key} requires a value`);
    if (key === "--out") result.out = resolve(value);
    if (key === "--fixtures") result.fixtures = resolve(value);
    if (key === "--view") result.views.push(value);
    if (key === "--locale") {
      if (!LOCALES.includes(value as typeof LOCALES[number])) throw new Error(`Unknown locale ${value}; expected en, zh or ja`);
      result.locales.push(value);
    }
  }
  return result;
}

// Scenes that show the desktop before any session exists, so no session tab is expected.
const SESSIONLESS = ["onboarding-fresh", "onboarding-partial"];

const has = (key: string) => (elements: TreeElement[]) => elements.some((element) => element.key === key);
const keyStarts = (prefix: string) => (elements: TreeElement[]) => elements.some((element) => element.key?.startsWith(prefix));
// App-scoped flows (views/account.rs, views/update.rs, interactions.rs): each opens where it
// belongs and never as a card in the conversation or above the composer.
const APP_SCOPE_SCENES: Record<string, Array<[string, (elements: TreeElement[]) => boolean]>> = {
  "sign-in": [["the sign-in sheet", has("sign-in-sheet")]],
  "sign-in-error": [["the refused password", has("sign-in-error-password")]],
  "sign-in-pending": [["the waiting sheet", has("sign-in-sheet")]],
  "sign-in-register": [["the invite field", has("sign-in-invite")]],
  "update-menu": [["the update row", has("sidebar-update")]],
  "app-mcp_trust": [["the MCP trust dialog", has("app-dialog-interaction-mcp_trust")],
    ["no chat card", (elements) => !keyStarts("interaction-interaction-mcp_trust")(elements)]],
  "app-restore_confirm": [["the restore dialog", has("app-dialog-interaction-restore_confirm")],
    ["no chat card", (elements) => !keyStarts("interaction-interaction-restore_confirm")(elements)]],
  "transcript-app-scope": [["the turn's permission card", keyStarts("interaction-interaction-permission")],
    ["no app card in the queue", (elements) => !elements.some((element) => /^interaction-(waiting-)?interaction-(mcp|restore|secret|confirm|form|choice)/.test(element.key ?? ""))]],
};
// What each remote account scene must show (views/remote.rs, views/sidebar.rs), so a scene
// that silently fell back to another state fails instead of rendering.
const REMOTE_SCENES: Record<string, Array<[string, (elements: TreeElement[]) => boolean]>> = {
  remote: [["an online machine connects", (elements) => elements.some((element) => element.key?.startsWith("remote-connect-"))],
    ["no sign-in page", (elements) => !has("remote-signed-out")(elements)]],
  "remote-signed-out": [["one Sign in", has("remote-sign-in")], ["no machine list", (elements) => !has("remote-machines")(elements)]],
  "remote-access-off": [["the remote access switch", has("remote-access-switch")], ["the machine list", has("remote-machines")]],
  "remote-forgotten": [["Add back", has("remote-add-back")],
    ["no Connect while forgotten", (elements) => !elements.some((element) => element.key?.startsWith("remote-connect-"))]],
  "sidebar-machines": [["the machines section", has("sidebar-machines")]],
};

const SIDEBAR_SCENES: Record<string, Array<[string, (elements: TreeElement[]) => boolean]>> = {
  "sidebar-conversations": [["the attention session", has("session-sidebar-demo-attention")],
    ["the idle session", has("session-sidebar-demo-idle")], ["the second workspace", has("session-sidebar-demo-notes")]],
  "sidebar-files": [["the file filter field", has("explorer-filter")], ["the expanded subtree", has("explorer-entry-./docs/desktop/protocol.md")]],
  "sidebar-files-filtered": [["the indexed match", has("explorer-entry-docs/desktop/protocol.md")],
    ["no native directory rows", (elements) => !keyStarts("explorer-entry-./")(elements)]],
};

function main(): void {
  if (process.argv.slice(2).includes("--help")) {
    console.log("Usage: bun desktop/crates/reirin-desktop/scripts/desktop-snapshots.ts [--out DIR] [--fixtures DIR] [--view NAME]... [--locale en|zh|ja]...\nDefaults: every --demo-list view × light/dark × en/zh/ja, plus one type/submit/permission flow per locale.\nOutputs: /tmp/reirin-desktop-snapshots/<view>-<locale>-<appearance>.{png,json}, input-<locale>-script.json, input-<locale>.{png,json}, matrix.json.\nEnvironment: REIRIN_DESKTOP_BIN overrides desktop/target/release/reirin-desktop; VK_ICD_FILENAMES is set to /usr/share/vulkan/icd.d/lvp_icd.x86_64.json. No build is performed.");
    return;
  }
  const { out, fixtures, views: requested, locales: requestedLocales } = options(process.argv.slice(2));
  const binary = desktopBinary();
  const home = mkdtempSync(join(tmpdir(), "reirin-desktop-fixture-"));
  try {
    const env = isolatedEnv(home);
    mkdirSync(out, { recursive: true });
    const listed = run(binary, ["--demo-list", "--fixtures", fixtures], env).split("\n").map((line) => line.trim()).filter(Boolean);
    if (listed.length === 0 || new Set(listed).size !== listed.length) throw new Error("--demo-list must return nonempty unique fixture scene names");
    for (const view of requested) if (!listed.includes(view)) throw new Error(`Unknown --view ${view}; fixture views: ${listed.join(", ")}`);
    const views = requested.length ? [...new Set(requested)] : listed;
    const locales = requestedLocales.length ? [...new Set(requestedLocales)] : [...LOCALES];
    const session = fixtureSession(fixtures);
    const snapshots: string[] = [];
    for (const view of views) for (const locale of locales) for (const appearance of APPEARANCES) {
      const name = `${encodeURIComponent(view)}-${locale}-${appearance}`;
      run(binary, [...demoArgs(view, locale, appearance, out, name, fixtures), "--at", "0.5"], env);
      expectPng(join(out, `${name}.png`));
      const tree = readTree(join(out, `${name}.json`));
      if (tree.dark_system !== (appearance === "dark")) throw new Error(`${name}: Rune system appearance does not match --theme`);
      expectTree(tree, name, [
        ["the desktop root renders", (elements) => elements.some((element) => element.key === "desktop-root")],
        ["the fixture session tab renders", (elements) => SESSIONLESS.includes(view) || elements.some((element) => element.key === `tab-${session}`)],
        ...(REMOTE_SCENES[view] ?? []),
        ...(APP_SCOPE_SCENES[view] ?? []),
        ...(SIDEBAR_SCENES[view] ?? []),
      ]);
      snapshots.push(name);
    }
    const flows = locales.map((locale) => inputFlow(binary, env, out, locale, fixtures));
    writeJson(join(out, "matrix.json"), { binary, fixtures, views, locales, appearances: APPEARANCES, snapshots, flows });
    console.log(`PASS: ${snapshots.length} fixture snapshots and ${flows.length} scripted input flows; outputs ${out}`);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
}

if (import.meta.main) main();
