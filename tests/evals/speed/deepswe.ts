import { randomUUID } from "node:crypto";
import { mkdir, readFile, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { asRecord } from "./metrics";

const PATCH = "/logs/artifacts/model.patch";
export const WORKSPACE = "/app";
export const CONTAINER_BINARY = "/reirin-speed-bin";

export interface DeepSweTask {
  id: string;
  dir: string;
  image: string;
  base: string;
  repositoryUrl?: string;
  prompt: string;
  collect: { command: string; timeoutMs: number };
  verifier: { timeoutMs: number; cpus?: number; memoryMb?: number; env: [string, string][] };
}

function milliseconds(value: unknown): number | undefined {
  if (typeof value === "number" && Number.isFinite(value) && value > 0 && value * 1000 <= 2 ** 31 - 1) {
    return value * 1000;
  }
}

export async function loadTask(dataset: string, id: string): Promise<DeepSweTask> {
  const dir = join(dataset, "tasks", id);
  const meta = asRecord(Bun.TOML.parse(await readFile(join(dir, "task.toml"), "utf8")));
  const image = asRecord(meta?.environment)?.docker_image;
  const metadata = asRecord(meta?.metadata);
  const base = metadata?.base_commit_hash;
  const repositoryUrl = typeof metadata?.repository_url === "string" ? metadata.repository_url : undefined;
  const verifier = asRecord(meta?.verifier);
  const limits = asRecord(verifier?.environment);
  const env = asRecord(verifier?.env) ?? {};
  const collect = Array.isArray(verifier?.collect) && verifier.collect.length === 1 ? asRecord(verifier.collect[0]) : undefined;
  const timeoutMs = milliseconds(verifier?.timeout_sec);
  const collectMs = milliseconds(collect?.timeout_sec);
  if (typeof image !== "string" || !/^[a-zA-Z0-9][a-zA-Z0-9_.:/@-]*$/.test(image) ||
      typeof base !== "string" || !/^[0-9a-f]{7,64}$/.test(base) ||
      verifier?.network_mode !== "no-network" || verifier.environment_mode !== "separate" || !timeoutMs ||
      typeof collect?.command !== "string" || !collect.command.includes(PATCH) || !collectMs) {
    throw new Error(`Unsupported DeepSWE metadata for ${id}: expected an image, base commit, separate networkless verifier and one patch collector`);
  }
  const verifierEnv: [string, string][] = [];
  for (const [key, value] of Object.entries(env)) {
    if (!/^[a-zA-Z_][a-zA-Z0-9_]*$/.test(key) || typeof value !== "string") {
      throw new Error(`Invalid verifier environment entry for ${id}: ${key}`);
    }
    verifierEnv.push([key, value]);
  }
  const [prompt, tests] = await Promise.all([
    readFile(join(dir, "instruction.md"), "utf8"),
    stat(join(dir, "tests", "test.sh")),
    stat(join(dir, "environment", "Dockerfile")),
  ]);
  if (!prompt.trim() || prompt.includes("\0") || !tests.isFile()) throw new Error(`Invalid prompt or tests for ${id}`);
  return {
    id, dir, image, base, prompt, repositoryUrl,
    collect: { command: collect.command, timeoutMs: collectMs },
    verifier: {
      timeoutMs,
      cpus: typeof limits?.cpus === "number" && limits.cpus > 0 ? limits.cpus : undefined,
      memoryMb: typeof limits?.memory_mb === "number" && limits.memory_mb > 0 ? limits.memory_mb : undefined,
      env: verifierEnv,
    },
  };
}

export interface DockerResult {
  status: number;
  stdout: Buffer;
  stderr: Buffer;
  timedOut: boolean;
  elapsedMs: number;
}

type DockerOptions = { input?: Uint8Array; timeoutMs?: number; onTimeout?: () => Promise<void> };

export async function docker(args: string[], opts: DockerOptions = {}): Promise<DockerResult> {
  const start = performance.now();
  const child = Bun.spawn(["docker", ...args], { stdin: opts.input ?? "ignore", stdout: "pipe", stderr: "pipe" });
  let elapsedMs = 0;
  let timedOut = false;
  let finished = false;
  let stop: Promise<void> | undefined;
  const timer = opts.timeoutMs === undefined ? undefined : setTimeout(() => {
    timedOut = true;
    elapsedMs = performance.now() - start;
    // Attach the rejection handler immediately; a failed stop must not leave Docker exec waiting forever.
    stop = (opts.onTimeout?.() ?? Promise.resolve()).catch(() => {
      child.kill("SIGKILL");
    }).finally(() => {
      if (!finished) child.kill("SIGKILL");
    });
  }, opts.timeoutMs);
  try {
    const [stdout, stderr, status] = await Promise.all([
      new Response(child.stdout).arrayBuffer(),
      new Response(child.stderr).arrayBuffer(),
      child.exited.then(code => {
        finished = true;
        clearTimeout(timer);
        if (!timedOut) elapsedMs = performance.now() - start;
        return code;
      }),
    ]);
    await stop;
    return { status, stdout: Buffer.from(stdout), stderr: Buffer.from(stderr), timedOut, elapsedMs };
  } finally {
    clearTimeout(timer);
  }
}

export function requireDocker(result: DockerResult, action: string): DockerResult {
  if (result.timedOut) throw new Error(`${action} timed out`);
  if (result.status !== 0) throw new Error(`${action} exited ${result.status}: ${result.stderr.toString().trim().slice(-1200)}`);
  return result;
}

const activeContainers = new Set<string>();
const activeNetworks = new Set<string>();
let interruptCode: number | undefined;

export function installCleanupHandlers(): void {
  for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143]] as const) {
    process.once(signal, async () => {
      interruptCode = code;
      await Promise.all([...activeContainers].map(name => docker(["rm", "--force", name])));
      await Promise.all([...activeNetworks].map(name => docker(["network", "rm", name])));
      // Let the active operation's finally blocks run too, in case the signal
      // arrived while Docker was still creating a resource.
      process.exitCode = code;
    });
  }
}

export async function withContainer<T>(run: (name: string) => Promise<T>): Promise<T> {
  if (interruptCode !== undefined) throw new Error("Evaluation interrupted");
  const name = `reirin-speed-${randomUUID()}`;
  activeContainers.add(name);
  try {
    return await run(name);
  } finally {
    const removed = await docker(["rm", "--force", name]);
    activeContainers.delete(name);
    // The create command can fail before there is anything to remove.
    if (removed.status !== 0 && (await docker(["container", "inspect", name])).status === 0) {
      requireDocker(removed, "Remove evaluation container");
    }
  }
}

export async function withInternalNetwork<T>(run: (name: string) => Promise<T>): Promise<T> {
  if (interruptCode !== undefined) throw new Error("Evaluation interrupted");
  const name = `reirin-speed-net-${randomUUID()}`;
  activeNetworks.add(name);
  try {
    requireDocker(await docker([
      "network", "create", "--internal", "--driver", "bridge", "--ipv6=false",
      "--opt", "com.docker.network.bridge.gateway_mode_ipv4=isolated", name,
    ]), "Create isolated agent bridge");
    return await run(name);
  } finally {
    const removed = await docker(["network", "rm", name]);
    activeNetworks.delete(name);
    if (removed.status !== 0 && (await docker(["network", "inspect", name])).status === 0) {
      requireDocker(removed, "Remove isolated agent bridge");
    }
  }
}

export async function stopContainer(container: string): Promise<void> {
  requireDocker(await docker(["stop", "--time", "0", container], { timeoutMs: 10_000 }), "Stop evaluation container");
}

export async function collectPatch(container: string, task: DeepSweTask, path: string) {
  const status = requireDocker(await docker([
    "exec", "--workdir", WORKSPACE, container, "git", "status", "--porcelain", "--untracked-files=all",
  ]), "Check agent working tree");
  const autoStaged = status.stdout.length !== 0;
  const command = autoStaged
    ? `mkdir -p /logs/artifacts && git add -A && git diff --cached --binary "$1" > ${PATCH}`
    : task.collect.command;
  requireDocker(await docker([
    "exec", "--workdir", WORKSPACE, container, "bash", "-c", command, "collect", task.base,
  ], { timeoutMs: task.collect.timeoutMs, onTimeout: () => stopContainer(container) }), "Collect model.patch");
  const patch = requireDocker(await docker(["exec", container, "cat", PATCH]), "Read model.patch").stdout;
  await writeFile(path, patch, { mode: 0o600 });
  return { bytes: patch.length, autoStaged };
}

export async function grade(task: DeepSweTask, dir: string) {
  const verifierDir = join(dir, "verifier");
  await mkdir(verifierDir, { mode: 0o700 });
  const limits = task.verifier;
  const result = await withContainer(name => docker([
    "run", "--name", name, "--pull", "never", "--network", "none",
    ...(limits.cpus === undefined ? [] : ["--cpus", String(limits.cpus)]),
    ...(limits.memoryMb === undefined ? [] : ["--memory", `${limits.memoryMb}m`]),
    ...limits.env.flatMap(([key, val]) => ["--env", `${key}=${val}`]),
    "--volume", `${join(task.dir, "tests")}:/tests:ro`,
    "--volume", `${join(dir, "artifacts")}:/logs/artifacts:ro`,
    "--volume", `${verifierDir}:/logs/verifier`,
    task.image, "bash", "/tests/test.sh",
  ], { timeoutMs: limits.timeoutMs, onTimeout: () => stopContainer(name) }));
  await Promise.all([
    writeFile(join(verifierDir, "test-stdout.txt"), result.stdout, { mode: 0o600 }),
    writeFile(join(verifierDir, "test-stderr.txt"), result.stderr, { mode: 0o600 }),
  ]);
  let reward: Record<string, unknown> | undefined;
  try {
    reward = asRecord(JSON.parse(await readFile(join(verifierDir, "reward.json"), "utf8")));
  } catch (error) {
    if (!(error instanceof SyntaxError) && (error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
  }
  return { result, reward };
}
