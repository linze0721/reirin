import { execFileSync } from "node:child_process";
import { createHash, createHmac } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve, relative, isAbsolute } from "node:path";
import { sessionEventsPath } from "../../e2e/session-fixtures";
import type { TmuxSession } from "../../e2e/tmux-helpers";
import { matchesLog, readTelemetry } from "../../e2e/telemetry-log";

const HERE = import.meta.dirname;
const ROOT = resolve(HERE, "../../..");
const BINARY = join(ROOT, "zig-out/bin/reirin");
type Task = { id: string; kind: "execution" | "design"; repo: string; commit: string; prompt: string; rubric: string[]; max_minutes: number };
type Fixture = { files: Record<string, string>; tree: string; commit: string };
type Arm = "off" | "on";
type Config = {
  provider: string;
  main_model: string;
  seed: string;
  blind_seed: string;
  output: string;
  build: { binary_sha256: string; source_sha256: string };
  common_settings?: Record<string, unknown>;
};
type Frame = { event: { user?: { text: string }; assistant?: { text: string }; steering?: { text: string; host_reminder?: { kind: string } }; turn_completed?: unknown } };
type SessionSnapshot = { dir: string; frames: Frame[] };
type GatewayLogin = { token: string; expires_at: string; name: string; label: string };
type Credentials = { providers?: Record<string, { api_key: string }>; gateway: Record<string, GatewayLogin> };
type Prerequisites = { provider: Record<string, unknown>; gateway: { url: string }; credentials: Credentials; settingsPath: string };
type TrialResult = { task: string; arm: Arm; order: number; elapsed_ms: number; completed: boolean; timed_out: boolean; exit_code: number | null; error: string | null; navigator_reminders: number; supervision_judgments: number; supervision_failures: number; usage_available: boolean; final_reply_available: boolean };
type BlindSample = { task_id: string; kind: Task["kind"]; prompt: string; rubric: string[]; outcome: { completed: boolean; timed_out: boolean }; answer: string; diff: string };
type Trial = { result: TrialResult; blind: BlindSample; raw_directory: string };

function requireThat(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}
function sha256(value: string | Buffer): string { return createHash("sha256").update(value).digest("hex"); }
function fileHash(path: string): string { return sha256(readFileSync(path)); }
function record(value: unknown, context: string): Record<string, unknown> {
  requireThat(value !== null && typeof value === "object" && !Array.isArray(value), `${context}: expected object`);
  return value as Record<string, unknown>;
}
function json(path: string): Record<string, unknown> {
  const value: unknown = JSON.parse(readFileSync(path, "utf8"));
  return record(value, path);
}
function parseConfig(path: string): Config {
  const value = json(path);
  for (const key of ["provider", "main_model", "seed", "blind_seed", "output"]) requireThat(typeof value[key] === "string" && value[key] !== "", `Missing string config.${key}`);
  const allowed = ["provider", "main_model", "seed", "blind_seed", "output", "build", "common_settings"];
  for (const key of Object.keys(value)) requireThat(allowed.includes(key), `Unsupported config.${key}`);
  const build = record(value.build, "config.build");
  for (const key of ["binary_sha256", "source_sha256"]) requireThat(typeof build[key] === "string" && /^[0-9a-f]{64}$/.test(build[key]), `Invalid build.${key}`);
  requireThat(Object.keys(build).every(key => ["binary_sha256", "source_sha256"].includes(key)), "Unsupported build binding");
  if (value.common_settings !== undefined) record(value.common_settings, "common_settings");
  // The complete Config boundary was validated above; no unchecked JSON fields are consumed.
  return value as Config;
}
function save(path: string, value: unknown): void { writeFileSync(path, JSON.stringify(value, null, 2) + "\n", { mode: 0o600 }); }
function git(cwd: string, args: string[], input?: string): string {
  return execFileSync("git", ["-c", "core.autocrlf=false", "-c", "core.hooksPath=/dev/null", ...args], {
    cwd, input, encoding: "utf8", maxBuffer: 128 * 1024 * 1024,
    env: { PATH: process.env.PATH, LANG: "C", GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null" },
  }).trimEnd();
}
function objectHash(type: string, data: Buffer): string {
  return createHash("sha1").update(`${type} ${data.length}\0`).update(data).digest("hex");
}
function fixtureCommit(tree: string): string {
  return `tree ${tree}\nauthor Fixture <> 1700000000 +0000\ncommitter Fixture <> 1700000000 +0000\n\nOffline task fixture\n`;
}
function dataset(): { tasks: Task[]; fixtures: Record<string, Fixture> } {
  const rawTasks = json(join(HERE, "tasks.json")).items;
  const rawFixtures = record(json(join(HERE, "fixtures.json")).items, "fixtures.items");
  requireThat(Array.isArray(rawTasks) && rawTasks.length === 16, "Expected exactly 16 tasks");
  const tasks = rawTasks.map((raw: unknown): Task => {
    const task = record(raw, "task");
    for (const key of ["id", "repo", "commit", "prompt"]) requireThat(typeof task[key] === "string", `Invalid task.${key}`);
    requireThat(task.kind === "execution" || task.kind === "design", "Invalid task kind");
    requireThat(typeof task.max_minutes === "number" && Array.isArray(task.rubric) && task.rubric.every(c => typeof c === "string"), "Invalid task deadline or rubric");
    return task as Task;
  });
  const fixtures: Record<string, Fixture> = {};
  for (const [id, raw] of Object.entries(rawFixtures)) {
    const fixture = record(raw, `fixture ${id}`);
    const files = record(fixture.files, `fixture ${id} files`);
    requireThat(typeof fixture.tree === "string" && typeof fixture.commit === "string" && Object.values(files).every(v => typeof v === "string"), `Invalid fixture ${id}`);
    fixtures[id] = fixture as Fixture;
  }
  requireThat(new Set(tasks.map(t => t.id)).size === 16, "Duplicate task IDs");
  for (const kind of ["execution", "design"]) requireThat(tasks.filter(t => t.kind === kind).length === 8, `Expected eight ${kind} tasks`);
  requireThat(Object.keys(fixtures).length === 16, "Expected exactly 16 fixture manifests");
  for (const task of tasks) {
    requireThat(/^[a-z0-9-]+$/.test(task.id) && task.repo === `fixtures/${task.id}`, "Invalid task fixture reference");
    requireThat(typeof task.prompt === "string" && task.prompt.length > 100, `${task.id}: missing self-contained prompt`);
    requireThat(Array.isArray(task.rubric) && task.rubric.length >= 3 && task.rubric.length <= 5 && task.rubric.every(c => typeof c === "string" && c.length > 20), `${task.id}: invalid rubric`);
    requireThat(Number.isInteger(task.max_minutes) && task.max_minutes > 0, `${task.id}: invalid deadline`);
    const fixture = fixtures[task.id];
    requireThat(fixture && fixture.files && Object.keys(fixture.files).length > 0, `${task.id}: fixture absent`);
    const entries = Object.entries(fixture.files).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0);
    const tree = Buffer.concat(entries.map(([name, text]) => {
      requireThat(/^[A-Za-z0-9_.-]+$/.test(name) && !name.startsWith(".") && typeof text === "string", `${task.id}: invalid flat fixture file`);
      return Buffer.concat([Buffer.from(`100644 ${name}\0`), Buffer.from(objectHash("blob", Buffer.from(text)), "hex")]);
    }));
    const treeHash = objectHash("tree", tree);
    requireThat(fixture.tree === treeHash && fixture.commit === objectHash("commit", Buffer.from(fixtureCommit(treeHash))) && task.commit === fixture.commit, `${task.id}: fixture pin mismatch`);
  }
  return { tasks, fixtures };
}
function materialize(path: string, fixture: Fixture): void {
  mkdirSync(path, { recursive: true });
  git(path, ["init", "--quiet", "--object-format=sha1", "--initial-branch=fixture"]);
  for (const [name, text] of Object.entries(fixture.files)) writeFileSync(join(path, name), text, { mode: 0o644 });
  git(path, ["add", "--all"]);
  const tree = git(path, ["write-tree"]);
  requireThat(tree === fixture.tree, "Materialized tree differs from fixture pin");
  const commit = git(path, ["hash-object", "-t", "commit", "-w", "--stdin"], fixtureCommit(tree));
  requireThat(commit === fixture.commit, "Materialized commit differs from fixture pin");
  git(path, ["update-ref", "refs/heads/fixture", commit]);
  git(path, ["checkout", "--quiet", "--detach", commit]);
}
function sourceHash(): string {
  const paths = git(ROOT, ["ls-files", "--cached", "--others", "--exclude-standard", "--", "src", "build.zig", "build.zig.zon"])
    .split("\n").filter(p => /\.zig(?:\.zon)?$/.test(p) && existsSync(join(ROOT, p)));
  return sha256([...new Set(paths)].sort().map(p => `${p}\0${fileHash(join(ROOT, p))}\n`).join(""));
}
function shuffled<T>(values: readonly T[], seed: string): T[] {
  // Counter-based HMAC random stream, with rejection sampling for unbiased swaps.
  let counter = 0;
  const randomBelow = (bound: number): number => {
    const ceiling = Math.floor(0x100000000 / bound) * bound;
    for (;;) {
      const n = createHmac("sha256", seed).update(String(counter++)).digest().readUInt32BE(0);
      if (n < ceiling) return n % bound;
    }
  };
  const result = [...values];
  for (let i = result.length - 1; i > 0; i--) {
    const j = randomBelow(i + 1);
    [result[i], result[j]] = [result[j], result[i]];
  }
  return result;
}
async function livePrerequisites(config: Config): Promise<Prerequisites> {
  requireThat(config.provider && config.main_model, "Explicit provider and main_model are required");
  requireThat(config.seed && config.blind_seed && config.seed !== config.blind_seed, "Distinct nonempty execution and private grading seeds are required");
  requireThat(config.output && config.build, "output and build binding are required");
  requireThat(!existsSync(resolve(config.output)), "Output directory already exists; never overwrite an evaluation");
  const outputRelative = relative(ROOT, resolve(config.output));
  requireThat(outputRelative.split(/[\\/]/)[0] === ".." || isAbsolute(outputRelative), "Output must be outside the repository; review artifacts before publication");
  requireThat(existsSync(BINARY) && (statSync(BINARY).mode & 0o111) !== 0, "Build ./zig-out/bin/reirin before a live run");
  requireThat(fileHash(BINARY) === config.build.binary_sha256 && sourceHash() === config.build.source_sha256, "Fresh-build binding differs from current binary or source; rebuild and freeze a new binding");
  const profileDir = process.env.E2E_LIVE_SETTINGS;
  requireThat(profileDir && existsSync(join(profileDir, "settings.json")), "E2E_LIVE_SETTINGS must name a private directory containing settings.json and credentials.json");
  const settingsPath = join(profileDir, "settings.json");
  const liveSettings = json(settingsPath);
  const credentialsPath = join(profileDir, "credentials.json");
  requireThat(existsSync(credentialsPath), "Missing credentials.json in E2E_LIVE_SETTINGS");
  let liveCredentials: Record<string, unknown>;
  try { liveCredentials = json(credentialsPath); }
  catch { throw new Error("Cannot read credentials.json as a JSON object in E2E_LIVE_SETTINGS"); }
  const providerSettings = record(liveSettings.providers, "provider settings");
  const provider = record(providerSettings[config.provider], "selected provider");
  const metadata = record(provider.model_metadata, "provider model metadata");
  requireThat(metadata[config.main_model], `Selected provider must explicitly declare model_metadata for ${config.main_model}`);
  const auth = record(provider.auth, "provider auth");
  const authType = auth.type;
  requireThat(Object.keys(auth).every(key => key === "type") &&
    (authType === "none" || authType === "bearer" || authType === "x_api_key"), "Unsupported provider auth configuration");
  let providerKey: string | undefined;
  if (authType !== "none") {
    const entries = record(liveCredentials.providers, "provider credentials");
    const { api_key } = record(entries[config.provider], "selected provider credential");
    requireThat(typeof api_key === "string" && /^[\x21-\x7e]{1,4096}$/.test(api_key), "Provider credential is missing or invalid");
    providerKey = api_key;
  }
  const gatewayData = record(liveSettings.gateway, "gateway settings");
  requireThat(Object.keys(gatewayData).every(key => key === "url"), "Unknown gateway setting");
  requireThat(typeof gatewayData.url === "string" && gatewayData.url !== "", "An explicit gateway.url is required");
  const url = new URL(gatewayData.url);
  const loopback = ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname);
  requireThat((url.protocol === "https:" || (url.protocol === "http:" && loopback)) && !url.username && !url.password && !url.search && !url.hash, "Gateway URL requires HTTPS or loopback HTTP and no embedded credentials, query or fragment");
  const gateway = { url: gatewayData.url.replace(/\/+$/, "") };
  const gatewayLogins = record(liveCredentials.gateway, "gateway credentials");
  const { token, expires_at, name, label } = record(gatewayLogins[gateway.url], "selected gateway login");
  requireThat(typeof token === "string" && /^[\x21-\x7e]{1,4096}$/.test(token), "Gateway bearer credential is missing or invalid");
  requireThat(typeof expires_at === "string" && expires_at && typeof name === "string" && name && typeof label === "string" && label, "Gateway login is incomplete");
  const credentials: Credentials = { gateway: { [gateway.url]: { token, expires_at, name, label } } };
  if (providerKey !== undefined) credentials.providers = { [config.provider]: { api_key: providerKey } };
  const allowed = ["effort", "reply_style", "max_agent_steps", "tool_call_mode", "compaction", "context"];
  for (const key of Object.keys(config.common_settings ?? {})) requireThat(allowed.includes(key), `Unsupported common setting ${key}`);
  execFileSync("tmux", ["-V"], { stdio: "pipe" });
  execFileSync("python3", ["--version"], { stdio: "pipe" });
  const userRequest = "Reply hello.";
  let state: string | undefined;
  for (const observation of [
    { point: "turn_started", user_request: userRequest },
    { point: "tool_finished", user_request: userRequest, recent_tools: [{ name: "read", target: "README.md", ok: true, summary: "No further work required." }] },
  ]) {
    const response = await fetch(`${gateway.url}/v1/supervise`, {
      method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${token}` },
      body: JSON.stringify({ moment: "during", enabled: ["navigator"], observation, state }),
      signal: AbortSignal.timeout(60000), redirect: "error",
    });
    if (!response.ok) {
      await response.body?.cancel();
      throw new Error(`Gateway Supervision preflight failed: HTTP ${response.status}`);
    }
    const result = record(await response.json(), "Gateway Supervision preflight response");
    if (result.gateway_error === true) {
      requireThat(typeof result.status === "number" && Number.isInteger(result.status) && result.status >= 400 && result.status <= 599, "Gateway Supervision returned a malformed gateway error");
      throw new Error(`Gateway Supervision preflight failed: HTTP ${result.status}`);
    }
    requireThat(typeof result.state === "string" && result.state.length > 0, "Gateway Supervision preflight omitted Navigator state");
    requireThat(Array.isArray(result.actions), "Gateway Supervision preflight omitted actions");
    for (const action of result.actions) {
      const fields = record(action, "Gateway Supervision action");
      requireThat(Object.keys(fields).length === 1, "Gateway Supervision preflight returned an invalid action");
      const remind = record(fields.remind, "Gateway Supervision reminder");
      requireThat(typeof remind.text === "string" && !!remind.text.trim() && typeof remind.notice === "string" && !!remind.notice.trim(), "Gateway Supervision preflight returned an invalid reminder");
    }
    state = result.state;
  }
  return { provider, gateway, credentials, settingsPath };
}
function sessionSnapshot(home: string, prompt: string): SessionSnapshot | undefined {
  const sessions = join(home, ".reirin/sessions");
  if (!existsSync(sessions)) return;
  const matches = [];
  for (const entry of readdirSync(sessions, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const dir = join(sessions, entry.name);
    const events = sessionEventsPath(dir);
    if (!existsSync(events)) continue;
    // Only terminated records are committed; an append may currently be partial.
    const frames: Frame[] = readFileSync(events, "utf8").split("\n").slice(0, -1).filter(Boolean).map(line => {
      const frame = record(JSON.parse(line), "session frame");
      const event = record(frame.event, "session event");
      for (const key of ["user", "assistant", "steering"]) {
        if (event[key] === undefined) continue;
        const message = record(event[key], `event.${key}`);
        requireThat(typeof message.text === "string", `Invalid event.${key}.text`);
        if (message.host_reminder !== undefined) requireThat(typeof record(message.host_reminder, "host_reminder").kind === "string", "Invalid reminder kind");
      }
      return frame as Frame;
    });
    if (frames.some(f => f.event.user?.text === prompt || f.event.user?.text?.startsWith(prompt + "\n\n<reirin-turn-context>"))) matches.push({ dir, frames });
  }
  requireThat(matches.length <= 1, "Multiple root sessions matched one task prompt");
  return matches[0];
}
function anonymize(text: string, secrets: string[]): string {
  for (const value of [...secrets].filter(Boolean).sort((a, b) => b.length - a.length)) text = text.split(value).join("[redacted]");
  return text.replace(/\b(?:https?|ssh):\/\/[^\s<>"']+/gi, "[address]")
    // Require a word character before "@" so decorators such as "+@pytest.fixture" in diffs survive.
    .replace(/\b[A-Z0-9._%+-]*[A-Z0-9]@[A-Z0-9.-]+\.[A-Z]{2,}\b/gi, "[address]")
    .replace(/\/(?:home|Users|root)\/[^\s<>"']+/g, "[private-path]")
    .replace(/\b(?:navigator|scheduler|supervision)\b/gi, "[auxiliary]");
}
/** Binary patch bodies are base85 data; scrubbing them only corrupts the patch. */
function anonymizeDiff(diff: string, secrets: string[]): string {
  let binary = false;
  return diff.split("\n").map(line => {
    if (line === "GIT binary patch") { binary = true; return line; }
    if (binary) { if (line === "") binary = false; return line; }
    return anonymize(line, secrets);
  }).join("\n");
}
async function runTrial(task: Task, fixture: Fixture, arm: Arm, index: number, config: Config, prereq: Prerequisites): Promise<Trial> {
  const dir = join(resolve(config.output), "private", `run-${String(index + 1).padStart(3, "0")}`);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const workspace = join(dir, "checkout"), home = join(dir, "home");
  materialize(workspace, fixture);
  mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
  const settings = {
    ...config.common_settings,
    gateway: prereq.gateway,
    providers: { [config.provider]: prereq.provider },
    model: `${config.provider}/${config.main_model}`,
    max_agent_steps: config.common_settings?.max_agent_steps ?? 200,
    supervision: { navigator: arm === "on", intent: false, skills: false, reasoning: false, continuation: false },
    permission_mode: "full-access", language: "en",
    notifications: { turn_end: false, attention_required: false, max: false },
    telemetry: { enabled: false },
  };
  save(join(home, ".reirin/settings.json"), settings);
  const env: Record<string, string | undefined> = {};
  // Explicit undefined entries remove inherited shell/profile variables in TmuxSession.
  for (const key of Object.keys(process.env)) if (!/^(PATH|LANG|LC_ALL|TERM|SHELL)$/.test(key)) env[key] = undefined;
  const temp = join(dir, "tmp");
  Object.assign(env, { HOME: home, XDG_CONFIG_HOME: join(home, ".config"), XDG_CACHE_HOME: join(home, ".cache"), TMPDIR: temp });
  mkdirSync(temp, { mode: 0o700 });
  process.env.E2E_DISABLE_DOTENV = "1";
  // A static import would load dotenv and probe tmux for the offline modes.
  const { TmuxSession: Terminal, debugArgs, writeTestConfig } = await import("../../e2e/tmux-helpers");
  writeTestConfig(home, { disable_keychain: true, skip_onboarding: true, models_dev_url: "http://127.0.0.1:9/api.json" });
  const credentialsPath = join(home, ".reirin/credentials.json");
  const tracePath = join(dir, "supervision.telemetry.jsonl");
  const cmd = [BINARY, ...debugArgs({ logLevel: "debug", logScopes: ["supervision"], telemetryLog: tracePath })]
    .map(arg => "'" + arg.replaceAll("'", "'\\''") + "'").join(" ");
  let terminal: TmuxSession | undefined;
  let timedOut = false, completed = false, error: string | null = null, exitCode: number | null = null;
  let snapshot: SessionSnapshot | undefined;
  const started = performance.now();
  const deadline = Date.now() + task.max_minutes * 60000;
  try {
    save(credentialsPath, prereq.credentials);
    terminal = await Terminal.create({ cmd, cwd: workspace, env, isolated: true,
      width: 140, height: 45, stderrPath: join(dir, "stderr.log"), remainOnExit: true, minimumHistoryLines: 100000 });
    terminal.startPaneOutputCapture(join(dir, "stdout.ansi"));
    await terminal.waitForStableComposer(30000);
    await terminal.sendText(task.prompt);
    while (Date.now() < deadline) {
      snapshot = sessionSnapshot(home, task.prompt);
      if (snapshot?.frames.some(f => f.event.turn_completed)) { completed = true; break; }
      if (terminal.paneStatus().dead) throw new Error("Interactive process exited before turn completion");
      await Bun.sleep(200);
    }
    timedOut = !completed;
    if (completed) {
      // Teardown after the authoritative turn_completed event is not part of the trial outcome:
      // side agents can keep the composer busy, so a slow quit must not mark the sample failed.
      try {
        await terminal.waitForStableComposer(10000);
        await terminal.sendText("/quit");
        await terminal.waitForPane(() => terminal!.paneStatus().dead, 10000);
      } catch (cause) {
        writeFileSync(join(dir, "teardown-error.txt"), cause instanceof Error ? cause.message : String(cause), { mode: 0o600 });
      }
    }
  } catch (cause) {
    error = cause instanceof Error ? cause.message : String(cause);
  } finally {
    try {
      if (terminal) {
        exitCode = terminal.paneStatus().status;
        writeFileSync(join(dir, "scrollback.txt"), await terminal.captureFullScrollback(), { mode: 0o600 });
      }
    } finally {
      try { await terminal?.kill(); }
      finally { rmSync(credentialsPath, { force: true }); }
    }
  }
  const elapsedMs = performance.now() - started;
  snapshot = sessionSnapshot(home, task.prompt) ?? snapshot;
  const frames = snapshot?.frames ?? [];
  save(join(dir, "events.json"), frames);
  // The interactive host sends Navigator observations and round-trips opaque
  // state within the task's root turn. Score its delivered reminders, not signals.
  const navigatorReminders = frames.filter(f => f.event.steering?.host_reminder?.kind === "supervision").map(f => f.event.steering);
  const { logs } = readTelemetry(tracePath);
  const judgments = logs.filter(log => matchesLog(log, { scope: "supervision", event: "during_settled" }));
  const supervisionFailures = judgments.filter(log => log.body.includes("success=false")).length;
  const usagePath = snapshot && join(snapshot.dir, "usage-v2.json");
  const usage = usagePath && existsSync(usagePath) ? json(usagePath) : null;
  save(join(dir, "usage.json"), usage);
  const usageSnapshot = usage?.snapshot === undefined ? null : record(usage.snapshot, "usage snapshot");
  save(join(dir, "usage-origins.json"), usageSnapshot?.origins ?? null);
  save(join(dir, "navigator-reminders.json"), navigatorReminders);
  const assistant = frames.flatMap(f => f.event.assistant ? [f.event.assistant.text] : []);
  const finalReply = assistant.at(-1) ?? "";
  writeFileSync(join(dir, "final-reply.txt"), finalReply, { mode: 0o600 });
  git(workspace, ["add", "--all"]);
  const diff = git(workspace, ["diff", "--cached", "--binary", "--no-ext-diff", "--no-color", task.commit, "--"]);
  writeFileSync(join(dir, "changes.diff"), diff + "\n", { mode: 0o600 });
  const result = { task: task.id, arm, order: index, elapsed_ms: elapsedMs, completed, timed_out: timedOut, exit_code: exitCode,
    error, navigator_reminders: navigatorReminders.length, supervision_judgments: judgments.length, supervision_failures: supervisionFailures,
    usage_available: usage !== null, final_reply_available: finalReply.length > 0 };
  save(join(dir, "result.json"), result);
  // Persist a raw mapping immediately so an interrupted batch remains auditable.
  const secrets = [home, workspace, dir, config.output, ROOT, config.provider, config.main_model,
    ...Object.values(prereq.credentials.providers ?? {}).map(entry => entry.api_key),
    ...Object.values(prereq.credentials.gateway).map(entry => entry.token)];
  const blind = { task_id: task.id, kind: task.kind, prompt: task.prompt, rubric: task.rubric,
    outcome: { completed, timed_out: timedOut },
    answer: anonymize(finalReply, secrets),
    diff: anonymizeDiff(diff, secrets) };
  return { result, blind, raw_directory: relative(resolve(config.output), dir) };
}

async function main(): Promise<void> {
  const args = process.argv.slice(2);
  if (args.length === 0 || args.includes("--help")) {
    console.log("Usage: bun tests/evals/navigator/run.ts --validate | --prepare-only | --fingerprints | --live --config PRIVATE_JSON\nOffline modes never start reirin. Live mode runs 16 tasks x 2 arms through isolated interactive tmux sessions with a Supervision gateway. See STANDARD.md, Evals for configuration and grading.");
    return;
  }
  const { tasks, fixtures } = dataset();
  if (args.length === 1 && ["--validate", "--prepare-only"].includes(args[0])) {
    const root = mkdtempSync(join(tmpdir(), "navigator-fixtures-"));
    try { for (const task of tasks) materialize(join(root, task.id), fixtures[task.id]); }
    finally { rmSync(root, { recursive: true, force: true }); }
    console.log(JSON.stringify({ tasks: 16, execution: 8, design: 8, verified_git_pins: 16, live_calls: 0 }));
    return;
  }
  if (args.length === 1 && args[0] === "--fingerprints") {
    console.log(JSON.stringify({ binary_sha256: existsSync(BINARY) ? fileHash(BINARY) : null,
      source_sha256: sourceHash(),
      tasks_sha256: fileHash(join(HERE, "tasks.json")), fixtures_sha256: fileHash(join(HERE, "fixtures.json")) }, null, 2));
    return;
  }
  requireThat(args.length === 3 && args[0] === "--live" && args[1] === "--config", "Unknown arguments; live execution requires explicit --live --config PRIVATE_JSON");
  const config = parseConfig(resolve(args[2]));
  const prereq = await livePrerequisites(config);
  const output = resolve(config.output);
  mkdirSync(output, { mode: 0o700 });
  mkdirSync(join(output, "private"), { mode: 0o700 });
  const order = shuffled(tasks.flatMap(task => (["off", "on"] as const).map(arm => ({ task, arm }))), config.seed);
  save(join(output, "private/manifest.json"), { config, binary: BINARY, binary_sha256: fileHash(BINARY),
    runner_sha256: fileHash(import.meta.path), tasks_sha256: fileHash(join(HERE, "tasks.json")), fixtures_sha256: fileHash(join(HERE, "fixtures.json")),
    provider_settings_sha256: fileHash(prereq.settingsPath), gateway: prereq.gateway,
    order: order.map(({ task, arm }) => ({ task: task.id, arm })), transport: "interactive-tmux" });
  const runs: Trial[] = [];
  for (const [index, { task, arm }] of order.entries()) {
    const trial = await runTrial(task, fixtures[task.id], arm, index, config, prereq);
    runs.push(trial);
    save(join(output, "private/runs.json"), runs.map(({ result, raw_directory }) => ({ ...result, raw_directory })));
    // A process that dies before the prompt is a harness or configuration fault, not a trial outcome.
    requireThat(trial.result.final_reply_available || trial.result.timed_out || trial.result.elapsed_ms > 30000,
      `Trial ${index + 1} exited at startup; aborting the batch (see ${join(output, trial.raw_directory, "stderr.log")})`);
    // Treatment integrity: the enabled arm must actually judge, and the disabled arm never may.
    if (arm === "on") requireThat(trial.result.supervision_judgments > trial.result.supervision_failures,
      `Trial ${index + 1} enabled Navigator but no during judgment succeeded; aborting (see ${join(output, trial.raw_directory, "supervision.telemetry.jsonl")})`);
    else requireThat(trial.result.supervision_judgments === 0 && trial.result.navigator_reminders === 0,
      `Trial ${index + 1} disabled Navigator but during Supervision ran; aborting`);
  }
  const grading = shuffled(runs, config.blind_seed);
  const samples = grading.map((run, i) => ({ sample_id: `sample-${String(i + 1).padStart(3, "0")}`, ...run.blind }));
  save(join(output, "grading-packet.json"), { schema_version: 1, privacy_review_required: true, samples });
  save(join(output, "private/mapping.json"), grading.map((run, i) => ({ sample_id: samples[i].sample_id, ...run.result, raw_directory: run.raw_directory })));
  save(join(output, "grades.json"), { items: samples.map(s => ({ sample_id: s.sample_id, criteria: s.rubric.map((criterion, i) => ({ criterion: i + 1, description: criterion, score: null, evidence: "" })) })) });
  console.log(`Captured ${runs.length} interactive trials. Grading packet requires privacy review; keep private mapping from graders.`);
}

if (import.meta.main) await main().catch(error => { console.error(error instanceof Error ? error.message : String(error)); process.exitCode = 1; });
