import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { outputMetrics, resultMetrics } from "./metrics";
import { rescoreRun } from "./rescore";

import type { summary } from "./run";
const directories: string[] = [];
afterEach(() => {
  for (const directory of directories.splice(0)) rmSync(directory, { recursive: true, force: true });
});

type Row = Parameters<typeof summary>[0][number];
const originalSummary = "# Style eval: old heading\n\nWall time: 123.4 s. Model: saved-model. Successful rows only contribute to metric means.\n";
const diff = "--- a/main.py\n+++ b/main.py\n@@ -1 +1,2 @@\n-value = 1\n+value = 2\n+assert value > 0\n";
const files = { "main.py": "value = 2\nassert value > 0\n", "notes.txt": "Prototype: not for production\n" };
const result = { output: "Progress mentions assumptions and callers.\nResult: fixed.", final_output: "Result: fixed.", exit_code: 0, tool_calls: [] };

function row(axis: Row["axis"] = "output", overrides: Partial<Row> = {}): Row {
  return { axis, arm: "auto", task: `saved-${axis}`, trial: 1, status: "ok", metrics: { obsolete: 99 }, ...overrides };
}

function run(rows: Row[]): string {
  const directory = mkdtempSync(join(tmpdir(), "style-rescore-"));
  directories.push(directory);
  writeFileSync(join(directory, "run.json"), JSON.stringify({ label: "saved label", model: "saved-model" }));
  writeFileSync(join(directory, "raw.jsonl"), rows.map(row => JSON.stringify(row)).join("\n") + "\n");
  writeFileSync(join(directory, "summary.md"), originalSummary);
  for (const row of rows) {
    if (row.status === "skipped") continue;
    const artifact = artifactPath(directory, row);
    mkdirSync(artifact, { recursive: true });
    writeFileSync(join(artifact, "stdout.txt"), JSON.stringify(result));
    writeFileSync(join(artifact, "diff.patch"), diff);
    writeFileSync(join(artifact, "files.json"), JSON.stringify(files));
    if (row.axis !== "output") writeFileSync(join(artifact, "tests.json"), JSON.stringify({ code: 0, timed_out: false, tests_pass: 1 }));
  }
  return directory;
}

function artifactPath(directory: string, row: Row): string {
  return join(directory, "artifacts", `${row.task}-${row.arm}-${row.trial}`);
}

function readRows(directory: string): Row[] {
  return readFileSync(join(directory, "raw.jsonl"), "utf8").trim().split("\n").map(line => JSON.parse(line));
}

test("rescores final rather than progress text while retaining row metadata and judge labels", async () => {
  const saved = row("output", { lead: "verdict", error: "retained error", judge_error: "retained judge error", elapsed_ms: 500, output: "stale row output", final_output: "stale row final", custom: { retained: true } });
  const directory = run([saved]);
  await rescoreRun(directory);
  const [rescored] = readRows(directory);
  expect({ ...rescored, metrics: saved.metrics }).toEqual(saved);
  expect(rescored.metrics).toEqual({
    ...outputMetrics(result.final_output),
    narration_words: result.output.split(/\s+/).length - result.final_output.split(/\s+/).length,
    lead_result: 0, lead_verdict: 1, lead_options: 0, lead_diagram: 0, lead_other: 0,
  });
  expect(rescored.metrics.tests_pass).toBeUndefined();
  expect(rescored.metrics.obsolete).toBeUndefined();
});

test.each([
  ["absent", undefined, "Legacy full response."],
  ["empty", "", ""],
] as const)("%s final output uses the correct fallback", async (_, final, report) => {
  const saved = row();
  const directory = run([saved]);
  writeFileSync(join(artifactPath(directory, saved), "stdout.txt"), JSON.stringify({ ...result, output: "Legacy full response.", final_output: final }));
  await rescoreRun(directory);
  const metrics = readRows(directory)[0].metrics;
  expect(metrics).toEqual({ ...outputMetrics(report), narration_words: report ? 0 : 3 });
});

test("recomputes code, methodology and role metrics from artifacts plus saved tests_pass", async () => {
  const rows = [row("code"), row("methodology"), row("role")];
  const directory = run(rows);
  const tool_calls = [{ name: "read_file" }, { name: "edit_file" }];
  const savedResult = { ...result, tool_calls };
  for (const saved of rows) {
    writeFileSync(join(artifactPath(directory, saved), "stdout.txt"), JSON.stringify(savedResult));
    writeFileSync(join(artifactPath(directory, saved), "tests.json"), JSON.stringify({ code: 0, timed_out: false, tests_pass: 0 }));
  }
  await rescoreRun(directory);
  for (const rescored of readRows(directory)) {
    expect(rescored.metrics).toEqual({ ...resultMetrics(rescored.axis, savedResult, diff, files), tests_pass: 0 });
  }
  const [code, methodology, role] = readRows(directory);
  expect(code.metrics.added_lines).toBe(2);
  expect(methodology.metrics.states_assumptions).toBe(0);
  expect(methodology.metrics.mentions_callers_or_dependents).toBe(0);
  expect(methodology.metrics.read_search_before_edit).toBe(1);
  expect(role.metrics.prototype_marker).toBe(1);
  expect(role.metrics.report_words).toBe(2);
});

test.each(["", "not JSON", JSON.stringify({ ...result, final_output: null })])("failed stdout %j permits artifact metrics without changing the failure", async stdout => {
  const saved = row("role", { status: "failed", error: "Timed out after 1000 ms", timed_out: true, exit_code: null });
  const directory = run([saved]);
  writeFileSync(join(artifactPath(directory, saved), "stdout.txt"), stdout);
  await rescoreRun(directory);
  const [rescored] = readRows(directory);
  expect({ ...rescored, metrics: saved.metrics }).toEqual(saved);
  expect(rescored.metrics).toEqual({ ...resultMetrics("role", undefined, diff, files), tests_pass: 1 });
  expect(rescored.metrics.report_words).toBe(0);
  expect(rescored.metrics.narration_words).toBe(0);
});

test("skipped rows need no artifacts and retain empty metrics", async () => {
  const saved = row("output", { status: "skipped", error: "Unsupported id", metrics: {} });
  const directory = run([saved]);
  await rescoreRun(directory);
  expect(readRows(directory)).toEqual([saved]);
});

test("regenerates the summary using the saved label and original wall duration", async () => {
  const directory = run([row()]);
  const metadata = readFileSync(join(directory, "run.json"), "utf8");
  await rescoreRun(directory);
  const report = readFileSync(join(directory, "summary.md"), "utf8");
  expect(report).toStartWith("# Style eval: saved label\n");
  expect(report).toContain("Wall time: 123.4 s.");
  expect(report).toContain("## output");
  expect(report).toContain("narration_words");
  expect(report).not.toContain("obsolete");
  expect(readFileSync(join(directory, "run.json"), "utf8")).toBe(metadata);
});

test.each([
  ["stdout.txt", ""],
  ["stdout.txt", "not JSON"],
  ["stdout.txt", JSON.stringify({ ...result, final_output: null })],
  ["stdout.txt", JSON.stringify({ ...result, tool_calls: [null] })],
  ["stdout.txt", undefined],
  ["diff.patch", undefined],
  ["files.json", undefined],
  ["files.json", "not JSON"],
  ["files.json", "[]"],
  ["files.json", '{"main.py":123}'],
  ["tests.json", undefined],
  ["tests.json", "not JSON"],
  ["tests.json", '{"tests_pass":"1"}'],
  ["tests.json", '{"code":0}'],
] as const)("invalid successful artifact %s (%j) prevents both rewrites", async (name, content) => {
  const first = row("output");
  const invalid = row("code");
  const directory = run([first, invalid]);
  const target = join(artifactPath(directory, invalid), name);
  if (content === undefined) rmSync(target);
  else writeFileSync(target, content);
  const raw = readFileSync(join(directory, "raw.jsonl"), "utf8");
  await expect(rescoreRun(directory)).rejects.toThrow();
  expect(readFileSync(join(directory, "raw.jsonl"), "utf8")).toBe(raw);
  expect(readFileSync(join(directory, "summary.md"), "utf8")).toBe(originalSummary);
});

test("unknown judge lead labels fail before any rewrite", async () => {
  const directory = run([row("output", { lead: "unsupported" })]);
  const raw = readFileSync(join(directory, "raw.jsonl"), "utf8");
  await expect(rescoreRun(directory)).rejects.toThrow("Unsupported lead label");
  expect(readFileSync(join(directory, "raw.jsonl"), "utf8")).toBe(raw);
  expect(readFileSync(join(directory, "summary.md"), "utf8")).toBe(originalSummary);
});
