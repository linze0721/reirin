import { randomUUID } from "node:crypto";
import { constants, readFileSync, writeFileSync } from "node:fs";
import { access, appendFile, mkdir, mkdtemp, readFile, readdir, realpath, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { parseArgs } from "node:util";
import { collectPatch, CONTAINER_BINARY, docker, grade, installCleanupHandlers, loadTask, requireDocker, stopContainer, withContainer, WORKSPACE } from "./deepswe";
import type { DeepSweTask } from "./deepswe";
import { endpoint, proveUpstreamBlocked, withRestrictedEgress } from "./egress";
import type { Endpoint } from "./egress";
import { asRecord, CONFIGS, measureTelemetry, planRuns } from "./metrics";
import type { Config, PlannedRun, RunRecord } from "./metrics";
import { AUDIT_TSC, gradeAudit, loadAuditTask, runLocalProcess, setupAudit } from "./semantic-audit";
import type { AuditTask } from "./semantic-audit";

const ROOT = resolve(import.meta.dirname, "../../..");
const WALL_FILE = "/tmp/reirin-speed-wall-seconds";
const PLUMBING_PROMPT = "Run git rev-parse --short HEAD and report only the current commit abbreviation. Do not modify files.";
const MODEL_ROUTE = /^([a-zA-Z0-9][a-zA-Z0-9_-]*)\/([^\s\0]+)$/;
const HELP = `Usage: bun run tests/evals/speed/run.ts \\
  [--source deepswe|semantic-audit] [--dataset <dir>] --tasks <id,id> \\
  --configs <${Object.keys(CONFIGS).join(",")}> --repeats <n> \\
  --model <provider/model> --bin <path> --out <dir> [--code-llm-model <provider/model>] \\
  [--timeout-min <n>] [--gateway] [--dry-run] [--plumbing]

DeepSWE (default) requires --dataset. Semantic-audit runs local fixtures with host access.
--dry-run prints the serial run order without calling a model; DeepSWE also validates local images.
--plumbing uses a short read-only prompt and is only valid for DeepSWE.
The executable must have a neighboring <path>.git-commit provenance file. See STANDARD.md, Evals.`;

interface Options {
  source: "deepswe" | "semantic-audit";
  dataset?: string;
  tasks: string[];
  configs: Config[];
  repeats: number;
  model: string;
  provider: string;
  codeLlmModel?: string;
  bin: string;
  out: string;
  timeoutMs: number;
  gateway: boolean;
  dryRun: boolean;
  plumbing: boolean;
}

function positiveInt(name: string, value: string): number {
  const n = Number(value);
  if (!/^[1-9]\d*$/.test(value) || !Number.isSafeInteger(n)) throw new Error(`${name} requires a positive integer`);
  return n;
}

function list(name: string, value: string): string[] {
  const values = value.split(",");
  if (values.some(item => !/^[a-zA-Z0-9][a-zA-Z0-9_-]*$/.test(item)) || new Set(values).size !== values.length) {
    throw new Error(`${name} requires a comma-separated list of unique IDs`);
  }
  return values;
}

function options(args: string[]): Options | undefined {
  const { values } = parseArgs({
    args,
    options: {
      source: { type: "string", default: "deepswe" }, "code-llm-model": { type: "string" },
      dataset: { type: "string" }, tasks: { type: "string" }, configs: { type: "string" }, repeats: { type: "string" },
      model: { type: "string" }, bin: { type: "string" }, out: { type: "string" }, "timeout-min": { type: "string", default: "45" },
      gateway: { type: "boolean" }, "dry-run": { type: "boolean" }, plumbing: { type: "boolean" }, help: { type: "boolean" },
    },
  });
  if (values.help || args.length === 0) return;
  const { source, dataset, tasks, configs, repeats, model, bin, out } = values;
  if (source !== "deepswe" && source !== "semantic-audit") throw new Error("--source requires deepswe or semantic-audit");
  if (!tasks || !configs || !repeats || !model || !bin || !out) throw new Error("Missing required arguments; see --help");
  if (source === "deepswe" && !dataset) throw new Error("DeepSWE requires --dataset");
  if (source === "semantic-audit" && (dataset !== undefined || values.plumbing)) {
    throw new Error("--dataset and --plumbing are only valid for DeepSWE");
  }
  const match = MODEL_ROUTE.exec(model);
  if (!match) throw new Error("--model requires provider/model");
  const codeLlmModel = values["code-llm-model"];
  if (codeLlmModel !== undefined && !MODEL_ROUTE.test(codeLlmModel)) throw new Error("--code-llm-model requires provider/model");
  const taskIds = list("--tasks", tasks);
  const configNames = list("--configs", configs);
  for (const name of configNames) if (!Object.hasOwn(CONFIGS, name)) throw new Error(`Unknown configuration: ${name}`);
  if (codeLlmModel !== undefined && configNames.every(name => name === "native")) {
    throw new Error("--code-llm-model requires a code configuration");
  }
  const count = positiveInt("--repeats", repeats);
  const timeoutMs = positiveInt("--timeout-min", values["timeout-min"]) * 60_000;
  if (timeoutMs > 2 ** 31 - 1) throw new Error("--timeout-min exceeds timer limit");
  if (values.plumbing && (taskIds.length !== 1 || configNames.length !== 1 || count !== 1)) {
    throw new Error("--plumbing requires exactly one task, configuration and repeat");
  }
  return { source, dataset: dataset && resolve(dataset), tasks: taskIds, configs: configNames as Config[],
    repeats: count, model, provider: match[1]!, codeLlmModel,
    bin: resolve(bin), out: resolve(out), timeoutMs, gateway: values.gateway ?? false, dryRun: values["dry-run"] ?? false,
    plumbing: values.plumbing ?? false };
}

// Resolve existing parents as well as an existing --out, without creating anything for dry runs.
async function validateOutput(out: string): Promise<void> {
  let parent = out;
  let physical: string;
  for (;;) {
    try {
      physical = resolve(await realpath(parent), relative(parent, out));
      break;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT" || parent === dirname(parent)) throw error;
      parent = dirname(parent);
    }
  }
  const fromRoot = relative(await realpath(ROOT), physical);
  if (!isAbsolute(fromRoot) && fromRoot !== ".." && !fromRoot.startsWith(`..${sep}`)) {
    throw new Error("--out must be outside the repository");
  }
}

type LocalProfile = { kind: "local"; home: string; env: NodeJS.ProcessEnv; cleanup: () => void };
type LaunchProfile = LocalProfile | { kind: "docker"; archive: Uint8Array; environment: string[]; endpoints: Endpoint[] };

async function profileFactory(opts: Options): Promise<(config: Config) => LaunchProfile> {
  process.env.E2E_DISABLE_DOTENV = "1";
  // The shared helper reads dotenv at import time. Select the no-dotenv environment
  // first, and leave it unloaded entirely for dry runs.
  const { buildEvalProcessEnv, createIsolatedTestHome, cleanupIsolatedTestHome, installLiveProviderSettings, withTestLocale } =
    await import("../eval-helpers");
  return config => {
    const home = createIsolatedTestHome();
    let keepHome = false;
    try {
      try {
        installLiveProviderSettings(home);
      } catch {
        // JSON parse errors can quote input, including a malformed credentials file.
        throw new Error("Cannot install live settings and credentials from E2E_LIVE_SETTINGS");
      }
      const env = buildEvalProcessEnv(home, opts.model);
      withTestLocale(env);
      const settingsPath = join(home, ".reirin", "settings.json");
      const credentialsPath = join(home, ".reirin", "credentials.json");
      const settings = asRecord(JSON.parse(readFileSync(settingsPath, "utf8")))!;
      const configSettings = CONFIGS[config];
      const codeLlmModel = configSettings.tool_call_mode === "code" ? opts.codeLlmModel : undefined;
      const providerIds = new Set([opts.provider]);
      if (codeLlmModel) providerIds.add(codeLlmModel.split("/", 1)[0]!);
      const providers = [...providerIds].map(id => {
        const selected = asRecord(asRecord(settings.providers)?.[id]);
        if (!selected) throw new Error(`Provider ${id} is not configured in E2E_LIVE_SETTINGS`);
        delete selected.reviewer_model;
        return { id, selected, needsKey: asRecord(selected.auth)?.type !== "none" };
      });
      const { telemetry, language, notifications } = settings;
      const launchSettings = {
        provider: opts.provider,
        providers: Object.fromEntries(providers.map(({ id, selected }) => [id, selected])),
        model: opts.model,
        models: { [opts.provider]: opts.model.slice(opts.provider.length + 1) },
        permission_mode: "full-access",
        ...configSettings,
        ...(codeLlmModel && { code_llm_model: codeLlmModel }),
        cot_review: false,
        prompt_correction: false,
        session_search: false,
        auto_compaction: false,
        computer_use: false,
        update_check: false,
        telemetry,
        language,
        notifications,
        ...(opts.gateway ? { gateway: settings.gateway } : {}),
      };
      const gateway = asRecord(settings.gateway);
      let credentials: Record<string, unknown> = {};
      if (providers.some(({ needsKey }) => needsKey) || opts.gateway) {
        try {
          credentials = asRecord(JSON.parse(readFileSync(credentialsPath, "utf8"))) ?? {};
        } catch {
          throw new Error("Cannot read credentials.json in E2E_LIVE_SETTINGS");
        }
      }
      const providerKeys = providers.filter(({ needsKey }) => needsKey).map(({ id }) => {
        const apiKey = asRecord(asRecord(credentials.providers)?.[id])?.api_key;
        if (typeof apiKey !== "string" || !apiKey) throw new Error(`Missing API key for provider ${id} in E2E_LIVE_SETTINGS`);
        return [id, { api_key: apiKey }] as const;
      });
      const url = typeof gateway?.url === "string" ? gateway.url.replace(/\/+$/, "") : undefined;
      const gatewayLogin = url ? asRecord(credentials.gateway)?.[url] : undefined;
      if (opts.gateway && (!url || !gatewayLogin)) throw new Error("--gateway requires a configured gateway URL and login");
      writeFileSync(settingsPath, `${JSON.stringify(launchSettings, null, 2)}\n`, { mode: 0o600 });
      writeFileSync(credentialsPath, `${JSON.stringify({
        ...(providerKeys.length && { providers: Object.fromEntries(providerKeys) }),
        ...(opts.gateway && url ? { gateway: { [url]: gatewayLogin } } : {}),
      })}\n`, { mode: 0o600 });
      if (opts.source === "semantic-audit") {
        keepHome = true;
        const { LC_ALL, NO_COLOR, PATH } = env;
        return { kind: "local", home, env: { HOME: home, LC_ALL, NO_COLOR, PATH }, cleanup: () => cleanupIsolatedTestHome(home) };
      }
      const endpoints = providers.map(({ id, selected }) => endpoint(selected.base_url, `${id} base_url`));
      if (opts.gateway) endpoints.push(endpoint(url, "Gateway URL"));
      const tar = Bun.spawnSync(["tar", "-C", home, "-cf", "-", ".reirin"]);
      if (tar.exitCode !== 0) throw new Error(`Unable to archive isolated profile (tar exit ${tar.exitCode})`);
      const environment = ["LC_ALL", "NO_COLOR"].flatMap(key => env[key] === undefined ? [] : ["--env", `${key}=${env[key]}`]);
      return { kind: "docker", archive: tar.stdout, environment, endpoints };
    } finally {
      if (!keepHome) cleanupIsolatedTestHome(home);
    }
  };
}

const SAFE_SESSION = /^[a-zA-Z0-9_-]+$/;

function parseAsk(stdout: Buffer) {
  try { return asRecord(JSON.parse(stdout.toString())); }
  catch { return undefined; } // A killed or failed ask may not have emitted its final envelope.
}

function savedSession(stdout: Buffer): string | undefined {
  const id = parseAsk(stdout)?.session_id;
  return typeof id === "string" && SAFE_SESSION.test(id) ? id : undefined;
}

function onlySession(ids: string[]): string {
  if (ids.length !== 1) throw new Error(`Expected one root session with telemetry, got ${ids.length}`);
  return ids[0]!;
}

async function dockerTelemetry(container: string, home: string, stdout: Buffer, dir: string) {
  let id = savedSession(stdout);
  const sessions = `${home}/.reirin/sessions`;
  if (!id) {
    const listed = requireDocker(await docker(["exec", container, "bash", "-c", `
      for dir in "$1"/*; do
        if [ -f "$dir/logs/telemetry.jsonl" ] && [ ! -f "$dir/subagent/owner.json" ]; then
          printf '%s\\n' "\${dir##*/}"
        fi
      done
    `, "session-logs", sessions]), "Find saved root session");
    id = onlySession(listed.stdout.toString().trim().split("\n").filter(value => SAFE_SESSION.test(value)));
  }
  const path = `${sessions}/${id}/logs/telemetry.jsonl`;
  const telemetry = requireDocker(await docker(["exec", container, "cat", path]), "Read session telemetry").stdout;
  const rotated = await docker(["exec", container, "bash", "-c", '[ ! -e "$1" ] || cat "$1"', "telemetry", `${path}.1`]);
  requireDocker(rotated, "Read rotated session telemetry");
  const events = await docker(["exec", container, "bash", "-c", '[ ! -e "$1" ] || cat "$1"', "events", `${sessions}/${id}/events.jsonl`]);
  requireDocker(events, "Read session events");
  return saveTelemetry(id, dir, telemetry, rotated.stdout, events.stdout);
}

async function readOptional(path: string): Promise<Buffer | undefined> {
  try { return await readFile(path); }
  catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
}

async function localTelemetry(home: string, ask: Buffer, dir: string) {
  const sessions = join(home, ".reirin", "sessions");
  let id = savedSession(ask);
  if (!id) {
    const ids = [];
    for (const entry of await readdir(sessions, { withFileTypes: true })) {
      if (!entry.isDirectory() || !SAFE_SESSION.test(entry.name)) continue;
      const root = join(sessions, entry.name);
      if (!await readOptional(join(root, "subagent", "owner.json")) && await readOptional(join(root, "logs", "telemetry.jsonl"))) {
        ids.push(entry.name);
      }
    }
    id = onlySession(ids);
  }
  const root = join(sessions, id);
  const path = join(root, "logs", "telemetry.jsonl");
  const [telemetry, rotated, events] = await Promise.all([
    readFile(path), readOptional(`${path}.1`), readOptional(join(root, "events.jsonl")),
  ]);
  return saveTelemetry(id, dir, telemetry, rotated, events);
}

async function saveTelemetry(id: string, dir: string, telemetry: Buffer, rotated?: Buffer, events?: Buffer) {
  await writeFile(join(dir, "telemetry.jsonl"), telemetry, { mode: 0o600 });
  if (rotated?.length) await writeFile(join(dir, "telemetry.jsonl.1"), rotated, { mode: 0o600 });
  // Code-action sources and tool arguments live only in the session's event log.
  if (events?.length) await writeFile(join(dir, "events.jsonl"), events, { mode: 0o600 });
  const metrics = measureTelemetry((rotated?.toString() ?? "") + telemetry.toString());
  if (metrics.tokens.requests === 0) throw new Error("Saved session telemetry has no provider chat spans");
  return { id, metrics };
}

async function saveAsk(dir: string, row: RunRecord, ask: { status: number | null; timedOut: boolean; elapsedMs: number; stdout: Buffer; stderr: Buffer }) {
  row.exit_status = ask.status;
  row.timed_out = ask.timedOut;
  row.wall_ms = Math.round(ask.elapsedMs);
  await Promise.all([
    writeFile(join(dir, "ask.json"), ask.stdout, { mode: 0o600 }),
    writeFile(join(dir, "ask.stderr"), ask.stderr, { mode: 0o600 }),
  ]);
}

function runProfileSettings(opts: Options, config: Config) {
  const settings = CONFIGS[config];
  return settings.tool_call_mode === "code" ? { speculation: settings.speculation, code_llm_model: opts.codeLlmModel } : {};
}

async function runOne(opts: Options, plan: PlannedRun, task: DeepSweTask | AuditTask, commit: string, profile: LaunchProfile, signal: AbortSignal): Promise<RunRecord> {
  const runId = `${task.id}-${plan.config}-${plan.repeat}-${randomUUID()}`;
  const dir = join(opts.out, runId);
  await mkdir(dir, { mode: 0o700 });
  const artifacts = join(dir, "artifacts");
  await mkdir(artifacts, { mode: 0o700 });
  const row: RunRecord = {
    ...plan, run_id: runId, kind: opts.plumbing ? "plumbing" : "task", model: opts.model,
    source: opts.source, egress: profile.kind === "local" ? "open" : "restricted",
    ...runProfileSettings(opts, plan.config),
    binary_git_commit: commit, started_at: new Date().toISOString(), exit_status: null, timed_out: false, wall_ms: null,
    reward: null, reward_emitted: false, f2p_passed: null, f2p_total: null, p2p_passed: null, p2p_total: null,
    patch_bytes: null, auto_staged: null, verifier_exit_status: null, verifier_timed_out: false, verifier_ms: null,
    session_id: null, metrics: null, harness_errors: [],
  };
  let phase = "start restricted network and agent container";
  const errorText = (error: unknown) => error instanceof Error ? error.message : String(error);
  try {
    if (profile.kind === "local" && !("image" in task)) {
      phase = "create local audit workspace";
      const workspace = await mkdtemp(join(tmpdir(), "reirin-speed-audit-"));
      try {
        await setupAudit(task, workspace);
        phase = "run ask";
        row.started_at = new Date().toISOString();
        const ask = await runLocalProcess([opts.bin, "ask", "--json", "--full-access", "--", task.prompt],
          workspace, profile.env, opts.timeoutMs, signal);
        await saveAsk(dir, row, ask);
        try {
          const { id, metrics } = await localTelemetry(profile.home, ask.stdout, dir);
          row.session_id = id;
          row.metrics = metrics;
        } catch (error) {
          row.harness_errors.push({ phase: "read session telemetry", message: errorText(error) });
        }
        phase = "grade semantic audit";
        const answer = parseAsk(ask.stdout)?.final_output;
        if (ask.status === 0 && typeof answer !== "string") throw new Error("Successful ask did not emit final_output");
        const grade = await gradeAudit(task, workspace, typeof answer === "string" ? answer : "", profile.env, signal);
        row.verifier_exit_status = grade.status;
        row.verifier_timed_out = grade.timedOut;
        row.verifier_ms = Math.round(grade.elapsedMs);
        row.reward = grade.reward;
        row.reward_emitted = true;
        row.recall = grade.recall;
        row.false_positives = grade.false_positives;
        await writeFile(join(artifacts, "audit-grade.json"), `${JSON.stringify(grade, null, 2)}\n`, { mode: 0o600 });
      } finally {
        await rm(workspace, { recursive: true, force: true });
      }
      return row;
    }
    if (profile.kind !== "docker" || !("image" in task)) throw new Error("Task does not match the launch profile");
    await withRestrictedEgress(task.image, profile.endpoints, networkArgs => withContainer(async name => {
      requireDocker(await docker([
        "run", "--detach", "--name", name, "--pull", "never", "--workdir", WORKSPACE,
        ...networkArgs,
        "--volume", `${opts.bin}:${CONTAINER_BINARY}:ro`, "--entrypoint", "sleep", task.image, "infinity",
      ]), "Start fresh task container");
      if (opts.plumbing) {
        phase = "prove restricted egress";
        const result = await proveUpstreamBlocked(name, task.repositoryUrl, profile.endpoints);
        await writeFile(join(dir, "egress-probe.json"), result, { mode: 0o600 });
      }
      phase = "install isolated profile";
      const home = requireDocker(await docker(["exec", name, "bash", "-c", `
        set -e
        test -d "$HOME" && test ! -e "$HOME/.reirin"
        git config --global --add safe.directory "$PWD"
        git rev-parse --verify "$1^{commit}" >/dev/null
        printf '%s' "$HOME"
      `, "prepare", task.base]), "Verify image workspace and fresh HOME").stdout.toString();
      if (!home.startsWith("/") || home.includes("\n") || /(^|\/)\.\.(\/|$)/.test(home)) throw new Error("Unexpected image HOME");
      requireDocker(await docker(["exec", "-i", name, "tar", "-xf", "-", "-C", home], { input: profile.archive }), "Install isolated profile");
      phase = "run ask";
      row.started_at = new Date().toISOString();
      const ask = await docker([
        "exec", "--workdir", WORKSPACE, "--env", `HOME=${home}`, ...profile.environment, name,
        "bash", "-c", `TIMEFORMAT=%R; { time "$@" 2>&3; } 3>&2 2>${WALL_FILE}`,
        "ask-wall", CONTAINER_BINARY, "ask", "--json", "--full-access", "--", opts.plumbing ? PLUMBING_PROMPT : task.prompt,
      ], { timeoutMs: opts.timeoutMs, onTimeout: () => stopContainer(name) });
      await saveAsk(dir, row, ask);
      if (ask.timedOut) {
        // Docker stop kills the ask process and all its descendants. Starting
        // the sleep-only container again preserves the stopped writable layer.
        requireDocker(await docker(["start", name]), "Restart stopped container for artifact collection");
      } else {
        const timing = await docker(["exec", name, "cat", WALL_FILE]);
        const seconds = timing.stdout.toString().trim();
        if (timing.status !== 0 || !/^\d+(?:\.\d+)?$/.test(seconds)) {
          row.harness_errors.push({ phase: "measure ask", message: "Could not read ask process timing; recorded Docker exec wall time" });
        } else {
          row.wall_ms = Math.round(Number(seconds) * 1000);
        }
      }
      try {
        const { id, metrics } = await dockerTelemetry(name, home, ask.stdout, dir);
        row.session_id = id;
        row.metrics = metrics;
      } catch (error) {
        row.harness_errors.push({ phase: "read session telemetry", message: errorText(error) });
      }
      phase = "collect patch";
      const patch = await collectPatch(name, task, join(artifacts, "model.patch"));
      row.patch_bytes = patch.bytes;
      row.auto_staged = patch.autoStaged;
    }));
    phase = "grade patch";
    const { result, reward } = await grade(task, dir);
    const numeric = (key: string) => typeof reward?.[key] === "number" ? reward[key] : undefined;
    row.verifier_exit_status = result.status;
    row.verifier_timed_out = result.timedOut;
    row.verifier_ms = Math.round(result.elapsedMs);
    row.reward = numeric("reward") ?? 0;
    row.reward_emitted = numeric("reward") !== undefined;
    row.f2p_passed = numeric("f2p_passed") ?? 0;
    row.f2p_total = numeric("f2p_total") ?? 0;
    row.p2p_passed = numeric("p2p_passed") ?? 0;
    row.p2p_total = numeric("p2p_total") ?? 0;
    if (!row.reward_emitted) throw new Error("Verifier did not emit a numeric reward; see the verifier artifacts");
  } catch (error) {
    row.harness_errors.push({ phase, message: errorText(error) });
  }
  return row;
}

async function main() {
  const opts = options(process.argv.slice(2));
  if (!opts) { console.log(HELP); return; }
  await validateOutput(opts.out);
  await access(opts.bin, constants.X_OK);
  if (!(await stat(opts.bin)).isFile()) throw new Error("--bin must name an executable file");
  const commit = (await readFile(`${opts.bin}.git-commit`, "utf8")).trim();
  if (!/^[0-9a-f]{40}$/.test(commit)) throw new Error("Invalid binary .git-commit provenance; see STANDARD.md, Evals");
  const selected = opts.dataset === undefined
    ? opts.tasks.map(loadAuditTask)
    : await Promise.all(opts.tasks.map(id => loadTask(opts.dataset!, id)));
  const tasks = new Map(selected.map(task => [task.id, task] as const));
  for (const image of new Set(selected.flatMap(task => "image" in task ? [task.image] : []))) {
    requireDocker(await docker(["image", "inspect", image]), `Inspect local task image ${image}; pull it before running`);
  }
  const plans = planRuns(opts.tasks, opts.configs, opts.repeats);
  if (opts.dryRun) {
    console.log(JSON.stringify({ model: opts.model, binary_git_commit: commit, timeout_ms: opts.timeoutMs, gateway: opts.gateway,
      source: opts.source, egress: opts.source === "semantic-audit" ? "open" : "restricted",
      kind: opts.plumbing ? "plumbing" : "task", runs: plans.map(plan => {
        const task = tasks.get(plan.task)!;
        return { ...plan, ...runProfileSettings(opts, plan.config), ...("image" in task && { image: task.image }) };
      }) }, null, 2));
    return;
  }
  const interrupt = new AbortController();
  const onSigInt = () => { process.exitCode = 130; interrupt.abort(new Error("Evaluation interrupted")); };
  const onSigTerm = () => { process.exitCode = 143; interrupt.abort(new Error("Evaluation terminated")); };
  if (opts.source === "semantic-audit") {
    if (process.platform === "win32") throw new Error("Local semantic-audit requires POSIX process groups");
    await access(AUDIT_TSC, constants.R_OK).catch(() => { throw new Error("Install the compiler with bun install in tests/evals"); });
  }
  const makeProfile = await profileFactory(opts);
  await mkdir(opts.out, { recursive: true, mode: 0o700 });
  if (opts.source === "semantic-audit") {
    process.once("SIGINT", onSigInt);
    process.once("SIGTERM", onSigTerm);
  } else {
    installCleanupHandlers();
  }
  try {
    for (const plan of plans) {
      interrupt.signal.throwIfAborted();
      console.log(`${plan.task} ${plan.config} repeat=${plan.repeat} (${opts.plumbing ? "plumbing" : "task"})`);
      const profile = makeProfile(plan.config);
      try {
        const row = await runOne(opts, plan, tasks.get(plan.task)!, commit, profile, interrupt.signal);
        await appendFile(join(opts.out, "runs.jsonl"), `${JSON.stringify(row)}\n`, { mode: 0o600 });
        console.log(`${row.run_id} exit=${row.exit_status} wall_ms=${row.wall_ms} reward=${row.reward}${row.recall === undefined ? "" : ` recall=${row.recall}`} input=${row.metrics?.tokens.input ?? "unavailable"}`);
        if (row.harness_errors.length) throw new Error(`${row.run_id}: ${JSON.stringify(row.harness_errors)}`);
      } finally {
        if (profile.kind === "local") profile.cleanup();
      }
    }
  } finally {
    process.off("SIGINT", onSigInt);
    process.off("SIGTERM", onSigTerm);
  }
}

if (import.meta.main) await main().catch(error => {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode ||= 1;
});
