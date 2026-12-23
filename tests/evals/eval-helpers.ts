// Model-backed eval helpers. E2E_LIVE_SETTINGS names the directory containing
// settings.json and credentials.json for real providers (see installLiveProviderSettings).
import { expect } from "bun:test";
import { execFileSync, execSync, spawn as nodeSpawn } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

export const REIRIN_BIN = resolve(process.env.REIRIN_TEST_PRODUCT_EXE ?? join(import.meta.dirname, "../../zig-out/bin/reirin"));
export const REPO_ROOT = resolve(import.meta.dirname, "../..");

/** Unreachable models.dev catalog URL; keeps test children off the network and out of the catalog cache. */
export const OFFLINE_MODELS_DEV_URL = "http://127.0.0.1:9/api.json";

function isJsonObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function readProfileObject(path: string): Record<string, unknown> {
  if (!existsSync(path)) return {};
  const value: unknown = JSON.parse(readFileSync(path, "utf8"));
  if (!isJsonObject(value)) throw new Error(`Expected a JSON object in ${path}`);
  return value;
}

type TestCredentialEntries = {
  providers?: Record<string, { api_key: string }>;
  gateway?: Record<string, { token: string; expires_at: string; name: string; label: string }>;
};

/** Merge credentials by provider id or gateway URL into a private fixture store. */
export function writeTestCredentials(home: string, entries: TestCredentialEntries): void {
  const dir = join(home, ".reirin");
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const path = join(dir, "credentials.json");
  const store = readProfileObject(path);
  for (const section of ["providers", "gateway"] as const) {
    const additions = entries[section];
    if (additions === undefined) continue;
    const existing = store[section];
    if (existing !== undefined && !isJsonObject(existing)) throw new Error(`Expected credential section ${section} to be an object`);
    store[section] = { ...existing, ...additions };
  }
  const tempDir = mkdtempSync(join(dir, ".credentials-"));
  try {
    const temp = join(tempDir, "credentials.json");
    writeFileSync(temp, `${JSON.stringify(store, null, 2)}\n`, { mode: 0o600 });
    renameSync(temp, path);
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
}

/** Merge fields at the top level, replacing only keys supplied by the caller. */
export function writeTestConfig(home: string, fields: Record<string, unknown>): void {
  const dir = join(home, ".reirin");
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const path = join(dir, "test.json");
  writeFileSync(path, `${JSON.stringify({ ...readProfileObject(path), ...fields }, null, 2)}\n`, { mode: 0o600 });
}

/** Install launch defaults into a writable fixture HOME without overriding fixture choices. */
export function prepareTestHome(home: string): void {
  const dir = join(home, ".reirin");
  const hooks = readProfileObject(join(dir, "test.json"));
  const defaults = {
    skip_onboarding: true,
    disable_keychain: true,
    models_dev_url: OFFLINE_MODELS_DEV_URL,
    no_update_check: true,
    // Unlike no_update_check, this also keeps explicit update commands offline.
    update_base_url: "http://127.0.0.1:9",
  };
  const missing = Object.fromEntries(Object.entries(defaults).filter(([key]) => !(key in hooks)));
  if (Object.keys(missing).length !== 0) writeTestConfig(home, missing);

  const path = join(dir, "settings.json");
  const settings = readProfileObject(path);
  const notifications = settings.notifications === undefined ? {} : settings.notifications;
  const telemetry = settings.telemetry === undefined ? {} : settings.telemetry;
  // Upload opt-out leaves the local JSONL sink available to tests.
  if (isJsonObject(notifications) && ["turn_end", "attention_required", "max"].some((key) => !(key in notifications))) {
    settings.notifications = { turn_end: false, attention_required: false, max: false, ...notifications };
  }
  if (isJsonObject(telemetry) && !("enabled" in telemetry)) {
    settings.telemetry = { enabled: false, ...telemetry };
  }
  if (settings.notifications !== notifications || settings.telemetry !== telemetry) {
    writeFileSync(path, `${JSON.stringify(settings, null, 2)}\n`, { mode: 0o600 });
  }
}

/** Interface and reply language for test children; tests that exercise locale selection override or unset it. */
export const TEST_LANGUAGE = "en";

/** OS locale variables reirin reads when no language is saved. */
const LOCALE_ENV_KEYS = ["LC_ALL", "LC_MESSAGES", "LANG"] as const;

/**
 * Pins an English OS locale unless the caller chose its own, so a child with
 * no saved language renders English regardless of the runner's locale.
 */
export function withTestLocale(env: Record<string, string | undefined>, requested: Record<string, string | undefined> = {}): void {
  if (LOCALE_ENV_KEYS.some((key) => Object.hasOwn(requested, key))) return;
  env.LC_ALL = "C.UTF-8";
}

let sharedTestHome: string | undefined;

/** Prepared HOME for children that don't choose one, so no test reads the runner's own profile. */
export function defaultTestHome(): string {
  if (sharedTestHome === undefined) {
    const home = mkdtempSync(join(tmpdir(), "reirin-test-default-home-"));
    prepareTestHome(home);
    process.on("exit", () => rmSync(home, { recursive: true, force: true }));
    sharedTestHome = home;
  }
  return sharedTestHome;
}

/** Child environment for reirin: the runner's environment with an English OS locale and an isolated HOME. */
export function inheritedEnv(): Record<string, string | undefined> {
  const env: Record<string, string | undefined> = { ...process.env, HOME: defaultTestHome() };
  withTestLocale(env);
  return env;
}

export const EVAL_MODELS = [
  "anthropic/claude-sonnet-4.6",
  "xai/grok-4.20-multi-agent-beta",
] as const;

export const EVAL_MODEL: string = process.env.EVAL_MODEL ?? EVAL_MODELS[0];

function loadDotEnv(): Record<string, string> {
  const candidates = [join(REPO_ROOT, ".env"), join(REPO_ROOT, ".env.local")];
  const vars: Record<string, string> = {};
  for (const file of candidates) {
    if (!existsSync(file)) continue;
    const lines = readFileSync(file, "utf-8").split("\n");
    for (const line of lines) {
      const trimmed = line.trim();
      if (!trimmed || trimmed.startsWith("#")) continue;
      const eq = trimmed.indexOf("=");
      if (eq < 0) continue;
      const key = trimmed.slice(0, eq).trim();
      let value = trimmed.slice(eq + 1).trim();
      if (
        (value.startsWith('"') && value.endsWith('"')) ||
        (value.startsWith("'") && value.endsWith("'"))
      ) {
        value = value.slice(1, -1);
      }
      vars[key] = value;
    }
  }
  return vars;
}

export function shouldLoadDotEnv(
  environment: NodeJS.ProcessEnv = process.env,
): boolean {
  return environment.E2E_DISABLE_DOTENV !== "1";
}

const dotEnvVars = shouldLoadDotEnv() ? loadDotEnv() : {};

for (const [k, v] of Object.entries(dotEnvVars)) {
  if (!process.env[k]) process.env[k] = v;
}

export interface HeadlessResult {
  output: string;
  exit_code: number;
  model: string;
  session_id: string;
  steps: number;
  tool_calls: Array<{
    name: string;
    status: string;
    command_result?: {
      kind?: string;
      command?: string;
      cwd?: string;
      exit_code?: number;
      signal?: string | null;
      timed_out?: boolean;
      stdout_bytes?: number;
      stderr_bytes?: number;
      truncated?: boolean;
    };
    question?: string;
  }>;
  error?: string;
}

export interface EvalResult {
  json: HeadlessResult;
  stdout: string;
  stderr: string;
  code: number | null;
  workDir: string;
}

export interface EvalOptions {
  timeoutSec?: number;
  cwd?: string;
  model?: string;
  setup?: (dir: string) => Promise<void>;
}

const PREFIX = "reirin-eval-";
const HOME_PREFIX = "reirin-eval-home-";
const TEST_HOME_PREFIX = "reirin-test-home-";

export function createWorkDir(): string {
  return mkdtempSync(join(tmpdir(), PREFIX));
}

export function cleanupWorkDir(dir: string): void {
  try {
    nodeSpawn("rm", ["-rf", dir], { stdio: "ignore", detached: true }).unref();
  } catch {}
}

export function createIsolatedTestHome(): string {
  return mkdtempSync(join(tmpdir(), TEST_HOME_PREFIX));
}

export function cleanupIsolatedTestHome(home: string): void {
  rmSync(home, { recursive: true, force: true });
}

function createEvalHome(): string {
  const home = mkdtempSync(join(tmpdir(), HOME_PREFIX));
  mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
  writeFileSync(
    join(home, ".reirin", "settings.json"),
    JSON.stringify({
      permission_mode: "auto",
      permission: {
        bash: "allow",
        edit: "allow",
        read: "allow",
      },
    }) + "\n",
    { mode: 0o600 },
  );
  if (HAS_LIVE_PROVIDER) installLiveProviderSettings(home);
  return home;
}

function cleanupEvalHome(home: string): void {
  rmSync(home, { recursive: true, force: true });
}

export function buildEvalProcessEnv(
  home: string,
  model: string,
): Record<string, string | undefined> {
  prepareTestHome(home);
  const path = join(home, ".reirin", "settings.json");
  const settings = readProfileObject(path);
  const providers = isJsonObject(settings.providers) ? settings.providers : {};
  const separator = model.indexOf("/");
  const qualifiedProvider = separator < 0 ? "" : model.slice(0, separator);
  const qualified = Object.hasOwn(providers, qualifiedProvider);
  const savedRouteProvider = typeof settings.model === "string" ? settings.model.split("/", 1)[0] : undefined;
  const provider = qualified ? qualifiedProvider : typeof settings.provider === "string" ? settings.provider : savedRouteProvider;
  if (provider && Object.hasOwn(providers, provider)) {
    const modelId = qualified ? model.slice(separator + 1) : model;
    settings.provider = provider;
    settings.models = { ...(isJsonObject(settings.models) ? settings.models : {}), [provider]: modelId };
    settings.model = `${provider}/${modelId}`;
  } else {
    settings.model = model;
  }
  settings.language ??= TEST_LANGUAGE;
  writeFileSync(path, `${JSON.stringify(settings, null, 2)}\n`, { mode: 0o600 });
  return {
    ...process.env,
    NO_COLOR: "1",
    HOME: home,
    PATH: process.env.PATH ?? "",
  };
}

export async function runEval(
  prompt: string,
  opts: EvalOptions = {},
): Promise<EvalResult> {
  const { timeoutSec = 300, model = EVAL_MODEL, setup } = opts;

  const workDir = opts.cwd ?? createWorkDir();
  const home = createEvalHome();

  try {
    if (setup) {
      await setup(workDir);
    }

    if (!existsSync(REIRIN_BIN)) {
      throw new Error(
        `reirin binary not found at ${REIRIN_BIN}. Run 'zig build' first.`,
      );
    }

    const args = [
      "ask",
      "--auto",
      "--json",
      "--no-save",
      "--timeout",
      String(timeoutSec * 1000),
      prompt,
    ];

    const result = await new Promise<{
      stdout: string;
      stderr: string;
      code: number | null;
    }>((resolvePromise) => {
      const env = buildEvalProcessEnv(home, model);
      const child = nodeSpawn(REIRIN_BIN, args, {
        env,
        cwd: workDir,
        stdio: ["pipe", "pipe", "pipe"],
      });

      const stdoutBufs: Buffer[] = [];
      const stderrBufs: Buffer[] = [];
      child.stdout.on("data", (d: Buffer) => stdoutBufs.push(d));
      child.stderr.on("data", (d: Buffer) => stderrBufs.push(d));
      child.stdin.end();

      child.on("close", (code: number | null) => {
        resolvePromise({
          stdout: Buffer.concat(stdoutBufs).toString(),
          stderr: Buffer.concat(stderrBufs).toString(),
          code,
        });
      });
    });

    let json: HeadlessResult;
    try {
      json = JSON.parse(result.stdout.trim());
    } catch {
      throw new Error(
        `Failed to parse reirin JSON output.\nstdout: ${result.stdout}\nstderr: ${result.stderr}`,
      );
    }

    console.log("\n--- eval result ---");
    console.log(`  exit code: ${result.code}`);
    console.log(`  json.exit_code: ${json.exit_code}`);
    console.log(`  json.model: ${json.model}`);
    console.log(`  json.steps: ${json.steps}`);
    console.log(`  json.tool_calls: ${json.tool_calls?.length ?? 0}`);
    console.log(`  json.output length: ${json.output.length}`);
    if (json.error) {
      console.log(`  json.error: ${json.error}`);
      console.log(`  json.output: ${json.output.slice(0, 500)}`);
    }
    if (result.stderr) {
      console.log(`  stderr (last 500): ${result.stderr.slice(-500)}`);
    }
    console.log("--- end eval result ---\n");

    if (json.error) {
      throw new Error(
        `reirin returned error: ${json.error}\nstderr: ${result.stderr.slice(-1000)}`,
      );
    }

    return {
      json,
      stdout: result.stdout,
      stderr: result.stderr,
      code: result.code,
      workDir,
    };
  } finally {
    cleanupEvalHome(home);
  }
}

export function assertFileExists(dir: string, relativePath: string): void {
  const full = join(dir, relativePath);
  expect(existsSync(full)).toBe(true);
}

export function assertNoFile(dir: string, relativePath: string): void {
  const full = join(dir, relativePath);
  expect(existsSync(full)).toBe(false);
}

export function assertFileContains(
  dir: string,
  relativePath: string,
  pattern: string | RegExp,
): void {
  const full = join(dir, relativePath);
  expect(existsSync(full)).toBe(true);
  const content = readFileSync(full, "utf-8");
  if (typeof pattern === "string") {
    expect(content).toContain(pattern);
  } else {
    expect(content).toMatch(pattern);
  }
}

export function assertAnyFileContains(
  dir: string,
  extensions: string[],
  pattern: string,
): void {
  const extArgs = extensions.map((e) => `--include=*.${e}`).join(" ");
  try {
    execSync(`grep -r ${extArgs} -l ${JSON.stringify(pattern)} .`, {
      cwd: dir,
      stdio: "pipe",
    });
  } catch {
    throw new Error(
      `No file with extensions [${extensions.join(", ")}] in ${dir} contains "${pattern}"`,
    );
  }
}

export function assertCommandSucceeds(
  dir: string,
  cmd: string,
  timeoutMs = 120_000,
): void {
  try {
    execSync(cmd, { cwd: dir, stdio: "pipe", timeout: timeoutMs });
  } catch (e) {
    const stderr =
      e && typeof e === "object" && "stderr" in e
        ? (e as { stderr: Buffer }).stderr?.toString()
        : "";
    throw new Error(`Command failed in ${dir}: ${cmd}\n${stderr}`);
  }
}

export function assertAnyFileExists(
  dir: string,
  relativePaths: string[],
): void {
  const found = relativePaths.some((p) => existsSync(join(dir, p)));
  if (!found) {
    throw new Error(`None of [${relativePaths.join(", ")}] exist in ${dir}`);
  }
}

export function assertStepCount(
  result: EvalResult,
  bounds: { min?: number; max?: number },
): void {
  const { steps } = result.json;
  if (bounds.min !== undefined) {
    expect(steps).toBeGreaterThanOrEqual(bounds.min);
  }
  if (bounds.max !== undefined) {
    expect(steps).toBeLessThanOrEqual(bounds.max);
  }
}

export function assertToolUsed(
  result: EvalResult,
  toolName: string,
): void {
  const used = result.json.tool_calls?.some((tc) => tc.name === toolName);
  expect(used).toBe(true);
}

export function assertFirstToolIn(
  result: EvalResult,
  toolNames: readonly string[],
): void {
  const first = result.json.tool_calls?.[0]?.name;
  expect(first, `expected first tool to be one of ${toolNames.join(", ")}`).toBeDefined();
  expect(toolNames).toContain(first!);
}

export function assertToolNotUsed(
  result: EvalResult,
  toolName: string,
): void {
  const used = result.json.tool_calls?.some((tc) => tc.name === toolName);
  expect(used).toBe(false);
}

export function assertNoAskUserQuestionMatching(
  result: EvalResult,
  pattern: string | RegExp,
): void {
  const askCalls = result.json.tool_calls?.filter(
    (tc) => tc.name === "ask_user_question",
  ) ?? [];
  if (askCalls.length === 0) return;

  const matchingOrUninspectable = askCalls.some((tc) => {
    const question = tc.question;
    if (!question) return true;
    return typeof pattern === "string"
      ? question.includes(pattern)
      : pattern.test(question);
  });
  expect(matchingOrUninspectable).toBe(false);
}

export function assertTerminalExecMatches(
  result: EvalResult,
  pattern: RegExp,
): void {
  const matched = recordedTerminalExecCommands(result).some((command) => pattern.test(command));
  expect(matched).toBe(true);
}

export function assertNoTerminalExecMatches(
  result: EvalResult,
  pattern: RegExp,
): void {
  const matched = recordedTerminalExecCommands(result).some((command) => pattern.test(command));
  expect(matched).toBe(false);
}

function recordedTerminalExecCommands(result: EvalResult): string[] {
  const commands = new Set<string>();
  for (const tc of result.json.tool_calls ?? []) {
    if (tc.name !== "shell") continue;
    const command = tc.command_result?.command;
    if (command) commands.add(command);
  }
  for (const match of result.stderr.matchAll(/^Running (.+)$/gm)) {
    const command = match[1]?.trim();
    if (command) commands.add(command);
  }
  return [...commands];
}

export function assertFirstTerminalExecMatches(
  result: EvalResult,
  pattern: RegExp,
): void {
  const first = result.json.tool_calls?.[0];
  expect(first?.name).toBe("shell");
  expect(pattern.test(first?.command_result?.command ?? "")).toBe(true);
}

// Generic reirin CLI runner for deterministic command coverage.

export interface ReirinRunResult {
  stdout: string;
  stderr: string;
  code: number | null;
  signal: NodeJS.Signals | null;
  timedOut: boolean;
  killSent: boolean;
  elapsedMs: number;
  pid: number | null;
  processStateAtTimeout: string;
  processStateAfterClose: string;
}

function captureReirinProcessState(): string {
  try {
    return execFileSync("ps", ["-axo", "pid,ppid,stat,etime,command"], {
      encoding: "utf8",
    }).split("\n").filter((line) =>
      line.includes("/zig-out/bin/reirin") ||
      line.includes("mcp-modern-") ||
      line.includes("mcp-legacy-") ||
      line.includes("bun test")
    ).join("\n");
  } catch {
    return "process snapshot unavailable";
  }
}

export async function runReirin(
  args: string[],
  opts: {
    cwd?: string;
    env?: Record<string, string | undefined>;
    stdin?: string | Uint8Array;
    timeoutMs?: number;
    signal?: AbortSignal;
    /** Disable for tests that require an absent, unsafe, or untouched profile. */
    prepareHome?: boolean;
  } = {},
): Promise<ReirinRunResult> {
  if (!existsSync(REIRIN_BIN)) {
    throw new Error(`reirin binary not found at ${REIRIN_BIN}. Run 'zig build' first.`);
  }

  const { cwd, timeoutMs = 15_000 } = opts;

  return new Promise<ReirinRunResult>((resolvePromise) => {
    const env: Record<string, string | undefined> = {
      ...dotEnvVars,
      ...process.env,
      NO_COLOR: "1",
      HOME: defaultTestHome(),
      PATH: process.env.PATH ?? "",
    };
    withTestLocale(env, opts.env);
    for (const [key, value] of Object.entries(opts.env ?? {})) {
      if (value === undefined) {
        delete env[key];
      } else {
        env[key] = value;
      }
    }
    // Never write fixtures to the inherited profile.
    const home = opts.env?.HOME;
    if (opts.prepareHome !== false && home && home !== defaultTestHome()) prepareTestHome(home);
    const child = nodeSpawn(REIRIN_BIN, args, {
      env,
      cwd: cwd ?? REPO_ROOT,
      stdio: ["pipe", "pipe", "pipe"],
    });
    const abort = () => child.kill("SIGKILL");
    if (opts.signal?.aborted) abort();
    else opts.signal?.addEventListener("abort", abort, { once: true });

    const stdoutBufs: Buffer[] = [];
    const stderrBufs: Buffer[] = [];
    child.stdout.on("data", (d: Buffer) => stdoutBufs.push(d));
    child.stderr.on("data", (d: Buffer) => stderrBufs.push(d));
    // A child that rejects its arguments may exit before reading stdin; its exit code is the result.
    child.stdin.on("error", (error: NodeJS.ErrnoException) => {
      if (error.code !== "EPIPE") throw error;
    });
    child.stdin.end(opts.stdin);

    const startedAtMs = performance.now();
    let timedOut = false;
    let killSent = false;
    let processStateAtTimeout = "";
    const timer = setTimeout(() => {
      timedOut = true;
      processStateAtTimeout = captureReirinProcessState();
      killSent = child.kill("SIGKILL");
    }, timeoutMs);

    child.on("close", (code: number | null, signal: NodeJS.Signals | null) => {
      clearTimeout(timer);
      opts.signal?.removeEventListener("abort", abort);
      resolvePromise({
        stdout: Buffer.concat(stdoutBufs).toString(),
        stderr: Buffer.concat(stderrBufs).toString(),
        code,
        signal,
        timedOut,
        killSent,
        elapsedMs: performance.now() - startedAtMs,
        pid: child.pid ?? null,
        processStateAtTimeout,
        processStateAfterClose: code === 0 && !timedOut ? "" : captureReirinProcessState(),
      });
    });
  });
}

const liveSettingsDir = process.env.E2E_LIVE_SETTINGS;
export const LIVE_SETTINGS_PATH = liveSettingsDir ? join(liveSettingsDir, "settings.json") : undefined;

export const HAS_LIVE_PROVIDER = !!(LIVE_SETTINGS_PATH && existsSync(LIVE_SETTINGS_PATH));

/** Install live connections and their credentials into an isolated HOME. */
export function installLiveProviderSettings(home: string): void {
  if (!liveSettingsDir || !LIVE_SETTINGS_PATH) throw new Error("E2E_LIVE_SETTINGS is not set");
  const live = JSON.parse(readFileSync(LIVE_SETTINGS_PATH, "utf8")) as Record<string, unknown>;
  const dir = join(home, ".reirin");
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const path = join(dir, "settings.json");
  const settings = readProfileObject(path);
  for (const key of ["provider", "providers", "model", "models", "search_model", "vision_model", "gateway"]) {
    if (live[key] !== undefined) settings[key] = live[key];
  }
  writeFileSync(path, `${JSON.stringify(settings)}\n`, { mode: 0o600 });

  const credentials = readProfileObject(join(liveSettingsDir, "credentials.json")) as TestCredentialEntries;
  const liveProviders = isJsonObject(live.providers) ? live.providers : {};
  const providers = Object.fromEntries(Object.entries(credentials.providers ?? {}).filter(([id]) => Object.hasOwn(liveProviders, id)));
  if (Object.keys(providers).length !== 0 || credentials.gateway !== undefined) {
    writeTestCredentials(home, { providers, gateway: credentials.gateway });
  }
}
