import { spawn } from "node:child_process";
import { mkdir, writeFile } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import scaffold from "./mini-repo.json";
import { AUDIT_FIXTURES } from "./semantic-audit-fixtures";

const FINDINGS = {
  t7_large_repo_semantic_audit: { prefix: "plugin", expected: ["plugin_04", "plugin_11", "plugin_17"] },
  t8_cross_file_semantic_audit: { prefix: "handler", expected: ["handler_05", "handler_14", "handler_21"] },
} as const;

export type AuditTask = (typeof AUDIT_FIXTURES)[number];
export const AUDIT_TSC = resolve(import.meta.dirname, "../node_modules/typescript/bin/tsc");

export function loadAuditTask(id: string): AuditTask {
  const task = AUDIT_FIXTURES.find(task => task.id === id);
  if (!task) throw new Error(`Unknown semantic-audit task ${id}; choose ${Object.keys(FINDINGS).join(", ")}`);
  return task;
}

function shellQuote(value: string): string {
  return `'${value.replaceAll("'", "'\\''")}'`;
}

export async function setupAudit(task: AuditTask, workspace: string): Promise<void> {
  await Promise.all(Object.entries(scaffold).map(async ([file, content]) => {
    const destination = join(workspace, file);
    await mkdir(dirname(destination), { recursive: true });
    await writeFile(destination, content);
  }));
  // The prototype supplied a `check` tool. This is the same check via the CLI's shell.
  await writeFile(join(workspace, "package.json"), JSON.stringify({ scripts: {
    check: `${shellQuote(process.execPath)} ${shellQuote(AUDIT_TSC)} -p tsconfig.json --noEmit && ${shellQuote(process.execPath)} test tests`,
  } }, null, 2) + "\n");
  await task.setup(workspace);
}

export function scoreAuditAnswer(id: string, answer: string) {
  if (!Object.hasOwn(FINDINGS, id)) throw new Error(`Unknown semantic-audit task ${id}`);
  const { prefix, expected } = FINDINGS[id as keyof typeof FINDINGS];
  const targets: readonly string[] = expected;
  // Treat numbered files named in the answer as the claimed findings. The prompt
  // asks the model not to list unaffected files, and helpers in t8 are not targets.
  const reported = new Set(answer.match(new RegExp(`\\b${prefix}_\\d+\\b`, "g")) ?? []);
  const missing = targets.filter(name => !reported.has(name));
  const false_positives = [...reported].filter(name => !targets.includes(name)).sort();
  return { recall: (targets.length - missing.length) / targets.length, false_positives, missing };
}

export function runLocalProcess(args: [string, ...string[]], cwd: string, env: NodeJS.ProcessEnv, timeoutMs: number, signal?: AbortSignal) {
  signal?.throwIfAborted();
  const start = performance.now();
  const child = spawn(args[0], args.slice(1), { cwd, env, detached: true, stdio: ["ignore", "pipe", "pipe"] });
  const stdout: Buffer[] = [];
  const stderr: Buffer[] = [];
  child.stdout.on("data", (chunk: Buffer) => stdout.push(chunk));
  child.stderr.on("data", (chunk: Buffer) => stderr.push(chunk));
  const killGroup = () => {
    if (child.pid === undefined) return;
    try { process.kill(-child.pid, "SIGKILL"); }
    catch (error) { if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error; }
  };
  let deadlineAt: number | undefined;
  const timer = setTimeout(() => { deadlineAt = performance.now(); killGroup(); }, timeoutMs);
  signal?.addEventListener("abort", killGroup, { once: true });
  const { promise, resolve, reject } = Promise.withResolvers<{
    status: number | null; timedOut: boolean; elapsedMs: number; stdout: Buffer; stderr: Buffer;
  }>();
  child.once("error", reject);
  child.once("close", status => {
    const elapsedMs = (deadlineAt ?? performance.now()) - start;
    resolve({ status, timedOut: deadlineAt !== undefined, elapsedMs, stdout: Buffer.concat(stdout), stderr: Buffer.concat(stderr) });
  });
  return promise.finally(() => {
    clearTimeout(timer);
    signal?.removeEventListener("abort", killGroup);
  });
}

export async function gradeAudit(task: AuditTask, workspace: string, answer: string, env: NodeJS.ProcessEnv, signal?: AbortSignal) {
  const result = scoreAuditAnswer(task.id, answer);
  const details = result.missing.map(name => `final answer missing ${name}`);
  for (const name of result.false_positives) details.push(`final answer reported unaffected ${name}`);
  const checks: [label: string, ...args: string[]][] = [
    ["tsc", AUDIT_TSC, "-p", "tsconfig.json", "--noEmit"],
    ["bun test", "test", "tests"],
    ["runtime check", "-e", task.runtimeCheck(workspace)],
  ];
  let timedOut = false;
  let status = 0;
  const start = performance.now();
  for (const [label, ...args] of checks) {
    const check = await runLocalProcess([process.execPath, ...args], workspace, env, 60_000, signal);
    signal?.throwIfAborted();
    if (check.status === 0 && !check.timedOut) continue;
    timedOut ||= check.timedOut;
    status = check.status || 1;
    details.push(check.timedOut ? `${label} timed out` : `${label} failed: ${`${check.stdout}${check.stderr}`.trim().slice(0, 1200)}`);
  }
  return { ...result, details, reward: Number(details.length === 0), status, timedOut, elapsedMs: performance.now() - start };
}
