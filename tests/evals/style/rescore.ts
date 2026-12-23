#!/usr/bin/env bun
import { readFile, writeFile } from "node:fs/promises";
import { join, resolve } from "node:path";
import { readRun } from "./compare";
import { resultMetrics } from "./metrics";
import { summary } from "./run";

type Row = Parameters<typeof summary>[0][number];
type Result = NonNullable<Parameters<typeof resultMetrics>[1]>;
const axes = ["output", "code", "methodology", "role", "ui"];
const leads = ["result", "verdict", "options", "diagram", "other"];

function object(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function parseResult(text: string): Result {
  const value: unknown = JSON.parse(text);
  if (!object(value) || typeof value.output !== "string" || typeof value.exit_code !== "number" || !Array.isArray(value.tool_calls)) {
    throw new Error("Invalid reirin JSON result shape");
  }
  if ("final_output" in value && typeof value.final_output !== "string") throw new Error("Invalid final_output: expected a string");
  if (!value.tool_calls.every(call => object(call) && typeof call.name === "string")) throw new Error("Invalid tool_calls");
  return value as Result;
}

export async function rescoreRun(directory: string): Promise<void> {
  const root = resolve(directory);
  const rows = await readRun(root);
  const metadata: unknown = JSON.parse(await readFile(join(root, "run.json"), "utf8"));
  if (!object(metadata) || typeof metadata.label !== "string" || !metadata.label.trim()) throw new Error("run.json: expected a nonempty label");
  const previousSummary = await readFile(join(root, "summary.md"), "utf8");
  const wallTime = /^Wall time: (\d+(?:\.\d+)?) s\./m.exec(previousSummary);
  if (!wallTime || !Number.isFinite(Number(wallTime[1]) * 1000)) throw new Error("summary.md: missing or invalid wall time");

  for (const raw of rows) {
    if (!axes.includes(raw.axis)) throw new Error(`Unsupported axis: ${raw.axis}`);
    const row = raw as Row;
    if (row.lead !== undefined && (typeof row.lead !== "string" || !leads.includes(row.lead))) throw new Error(`Unsupported lead label: ${String(row.lead)}`);
    if (row.status === "skipped") {
      row.metrics = {};
      continue;
    }
    const artifact = join(root, "artifacts", `${row.task}-${row.arm}-${row.trial}`);
    const stdoutPath = join(artifact, "stdout.txt");
    const stdout = await readFile(stdoutPath, "utf8");
    let result: Result | undefined;
    try {
      result = parseResult(stdout);
    } catch (error) {
      if (row.status === "ok") throw new Error(`${stdoutPath}: ${error instanceof Error ? error.message : String(error)}`);
    }
    const diff = await readFile(join(artifact, "diff.patch"), "utf8");
    const filesPath = join(artifact, "files.json");
    const files: unknown = JSON.parse(await readFile(filesPath, "utf8"));
    if (!object(files) || !Object.values(files).every(value => typeof value === "string")) throw new Error(`${filesPath}: expected an object of file contents`);
    row.metrics = resultMetrics(row.axis, result, diff, files as Record<string, string>);
    if (row.axis !== "output" && row.axis !== "ui") {
      const testsPath = join(artifact, "tests.json");
      const tests: unknown = JSON.parse(await readFile(testsPath, "utf8"));
      if (!object(tests) || (tests.tests_pass !== 0 && tests.tests_pass !== 1)) throw new Error(`${testsPath}: expected tests_pass to be 0 or 1`);
      row.metrics.tests_pass = tests.tests_pass;
    }
    if (typeof row.lead === "string") {
      for (const lead of leads) row.metrics[`lead_${lead}`] = Number(row.lead === lead);
    }
  }

  const report = summary(rows as Row[], metadata.label, Number(wallTime[1]) * 1000);
  // Validate every row and artifact before replacing either saved report.
  await writeFile(join(root, "raw.jsonl"), rows.map(row => JSON.stringify(row)).join("\n") + "\n");
  await writeFile(join(root, "summary.md"), report);
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  if (args.length !== 1) {
    console.error("Usage: bun run style/rescore.ts <run-dir>");
    process.exitCode = 1;
  } else {
    try {
      await rescoreRun(args[0]);
    } catch (error) {
      console.error(`Style rescoring: ${error instanceof Error ? error.message : String(error)}`);
      process.exitCode = 1;
    }
  }
}
