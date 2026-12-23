#!/usr/bin/env bun
import { readFile, stat } from "node:fs/promises";
import { join, resolve } from "node:path";

export interface RawRow {
  axis: string;
  arm: string;
  task: string;
  trial: number;
  status: "ok" | "failed" | "skipped";
  metrics: Record<string, number>;
  error?: string;
}

interface Moments {
  n: number;
  mean: number;
  maxAbs: number;
  squaredResiduals: number;
}

export interface Separation {
  score: number | null;
  samples: number;
  arms: number;
  tasks: number;
}


/** Parse every status, so failed or skipped rows cannot hide corrupt input. */
export function parseRawRows(text: string, source = "raw.jsonl"): RawRow[] {
  const rows: RawRow[] = [];
  for (const [index, line] of text.split(/\r?\n/).entries()) {
    if (line.trim() === "") continue;
    const location = `${source}:${index + 1}`;
    let value: unknown;
    try {
      value = JSON.parse(line);
    } catch (error) {
      throw new Error(`${location}: invalid JSON: ${errorMessage(error)}`);
    }
    const invalid = (reason: string): never => {
      throw new Error(`${location}: ${reason}`);
    };
    if (value === null || typeof value !== "object" || Array.isArray(value)) invalid("expected a row object");
    // Keep narrowing local: invalid() never returns.
    const row = value as Record<string, unknown>;
    for (const field of ["axis", "arm", "task"] as const) {
      if (typeof row[field] !== "string" || row[field].trim() === "") {
        invalid(`${field} must be a nonempty string`);
      }
    }
    if (!Number.isSafeInteger(row.trial) || (row.trial as number) < 0) {
      invalid("trial must be a nonnegative safe integer");
    }
    if (row.status !== "ok" && row.status !== "failed" && row.status !== "skipped") {
      invalid('status must be "ok", "failed", or "skipped"');
    }
    if (row.metrics === null || typeof row.metrics !== "object" || Array.isArray(row.metrics)) {
      invalid("metrics must be an object of finite numbers");
    }
    for (const [metric, metricValue] of Object.entries(row.metrics as Record<string, unknown>)) {
      if (metric.trim() === "" || typeof metricValue !== "number" || !Number.isFinite(metricValue)) {
        invalid(`metric ${JSON.stringify(metric)} must have a nonempty name and a finite numeric value`);
      }
    }
    if (row.error !== undefined && typeof row.error !== "string") {
      invalid("error must be a string when present");
    }
    rows.push(row as unknown as RawRow);
  }
  if (rows.length === 0) throw new Error(`${source}: contains no rows`);
  return rows;
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

export async function readRun(directory: string): Promise<RawRow[]> {
  const absolute = resolve(directory);
  try {
    if (!(await stat(absolute)).isDirectory()) {
      throw new Error("expected a directory containing raw.jsonl");
    }
  } catch (error) {
    throw new Error(`Cannot read run directory ${JSON.stringify(absolute)}: ${errorMessage(error)}`);
  }
  const path = join(absolute, "raw.jsonl");
  let text: string;
  try {
    text = await readFile(path, "utf8");
  } catch (error) {
    throw new Error(`Cannot read ${JSON.stringify(path)}: ${errorMessage(error)}`);
  }
  return parseRawRows(text, path);
}

function moments(): Moments {
  return { n: 0, mean: 0, squaredResiduals: 0, maxAbs: 0 };
}

function observe(accumulator: Moments, value: number): void {
  accumulator.n += 1;
  accumulator.maxAbs = Math.max(accumulator.maxAbs, Math.abs(value));
  const difference = value - accumulator.mean;
  accumulator.mean += difference / accumulator.n;
  accumulator.squaredResiduals += difference * (value - accumulator.mean);
}

// gamma(k) bounds k accumulated IEEE-754 rounding operations at this scale.
function roundoffBound(operations: number, scale: number): number {
  const accumulated = operations * (Number.EPSILON / 2);
  return accumulated / (1 - accumulated) * scale;
}

function metricValue(row: RawRow, metric: string): number | undefined {
  return row.status === "ok" && Object.hasOwn(row.metrics, metric) ? row.metrics[metric] : undefined;
}

/** Each run is centered independently; task means include all successful arms. */
export function separation(rows: readonly RawRow[], metric: string): Separation {
  const byTask = new Map<string, Moments>();
  for (const row of rows) {
    const value = metricValue(row, metric);
    if (value === undefined) continue;
    let task = byTask.get(row.task);
    if (!task) byTask.set(row.task, task = moments());
    observe(task, value);
  }
  const byArm = new Map<string, Moments & { centeringError: number }>();
  let samples = 0;
  for (const row of rows) {
    const value = metricValue(row, metric);
    if (value === undefined) continue;
    let arm = byArm.get(row.arm);
    if (!arm) byArm.set(row.arm, arm = { ...moments(), centeringError: 0 });
    const task = byTask.get(row.task)!;
    // Four operations per mean update conservatively include subtraction scale.
    const centeringError = roundoffBound(4 * task.n + 1, task.maxAbs);
    arm.centeringError = Math.max(arm.centeringError, centeringError);
    observe(arm, value - task.mean);
    samples += 1;
  }
  const result: Separation = { score: null, samples, arms: byArm.size, tasks: byTask.size };
  if (byArm.size < 2) return result;
  const armMeans = moments();
  let residuals = 0;
  let armMeanError = 0;
  for (const arm of byArm.values()) {
    observe(armMeans, arm.mean);
    const meanError = arm.centeringError + roundoffBound(4 * arm.n, arm.maxAbs);
    armMeanError = Math.max(armMeanError, meanError);
    // An observation and its arm mean each carry centering/mean roundoff.
    const residualError = 2 * meanError;
    if (arm.squaredResiduals > arm.n * residualError ** 2) residuals += arm.squaredResiduals;
  }
  const betweenError = 2 * (armMeanError + roundoffBound(4 * byArm.size, armMeans.maxAbs));
  const between = armMeans.squaredResiduals <= byArm.size * betweenError ** 2
    ? 0
    : armMeans.squaredResiduals / byArm.size;
  const degreesOfFreedom = samples - byArm.size;
  const within = degreesOfFreedom > 0 ? residuals / degreesOfFreedom : 0;
  result.score = within === 0 ? (between === 0 ? null : Infinity) : between / within;
  return result;
}

function metricMoments(rows: readonly RawRow[], metric: string): Moments {
  const result = moments();
  for (const row of rows) {
    const value = metricValue(row, metric);
    if (value !== undefined) observe(result, value);
  }
  return result;
}

function number(value: number | null): string {
  if (value === null) return "null";
  if (value === Infinity) return "Infinity";
  return Number(value.toPrecision(6)).toString();
}

function meanCell(rows: readonly RawRow[], summary: Moments): string {
  if (rows.length === 0) return "MISSING ARM (n=0)";
  if (summary.n === 0) return "null (n=0)";
  return `${number(summary.mean)} (n=${summary.n})`;
}

function sampleCell(rows: readonly RawRow[]): string {
  if (rows.length === 0) return "MISSING ARM";
  return ["ok", "failed", "skipped"].map(status => `${status}=${rows.filter(row => row.status === status).length}`).join(" ");
}


function overall(scores: readonly Separation[]): string {
  const finite = moments();
  let perfect = 0;
  for (const { score } of scores) {
    if (score === Infinity) perfect += 1;
    else if (score !== null && Number.isFinite(score)) observe(finite, score);
  }
  return `finite mean=${number(finite.n > 0 ? finite.mean : null)}, finite metrics=${finite.n}, perfect separations=${perfect}, undefined metrics=${scores.length - finite.n - perfect}`;
}

export function compareRuns(baseline: readonly RawRow[], candidate: readonly RawRow[]): string {
  const output: string[] = [];
  const axes = [...new Set([...baseline, ...candidate].map(row => row.axis))].sort();
  for (const axis of axes) {
    const before = baseline.filter(row => row.axis === axis);
    const after = candidate.filter(row => row.axis === axis);
    const arms = [...new Set([...before, ...after].map(row => row.arm))].sort();
    const metrics = [...new Set([...before, ...after].filter(row => row.status === "ok").flatMap(row => Object.keys(row.metrics)))].sort();
    output.push(`Axis ${JSON.stringify(axis)}`, "Samples (all rows):", "arm\tbaseline\tcandidate");
    for (const arm of arms) {
      output.push(`${JSON.stringify(arm)}\t${sampleCell(before.filter(row => row.arm === arm))}\t${sampleCell(after.filter(row => row.arm === arm))}`);
    }
    output.push("Metric means (successful rows only):", "arm\tmetric\tbaseline mean\tcandidate mean\tdelta (candidate - baseline)");
    for (const arm of arms) {
      const beforeArm = before.filter(row => row.arm === arm);
      const afterArm = after.filter(row => row.arm === arm);
      for (const metric of metrics) {
        const beforeMean = metricMoments(beforeArm, metric);
        const afterMean = metricMoments(afterArm, metric);
        const delta = beforeMean.n > 0 && afterMean.n > 0 ? afterMean.mean - beforeMean.mean : null;
        output.push(`${JSON.stringify(arm)}\t${JSON.stringify(metric)}\t${meanCell(beforeArm, beforeMean)}\t${meanCell(afterArm, afterMean)}\t${number(delta)}`);
      }
    }
    if (metrics.length === 0) output.push("No metrics from successful rows.");
    output.push("Task-centered separation:", "metric\tbaseline\tcandidate");
    const beforeScores: Separation[] = [];
    const afterScores: Separation[] = [];
    for (const metric of metrics) {
      const beforeScore = separation(before, metric);
      const afterScore = separation(after, metric);
      beforeScores.push(beforeScore);
      afterScores.push(afterScore);
      const cells = [beforeScore, afterScore].map(result => `${number(result.score)} (n=${result.samples}, arms=${result.arms}, tasks=${result.tasks})`);
      output.push(`${JSON.stringify(metric)}\t${cells.join("\t")}`);
    }
    output.push(`Overall baseline: ${overall(beforeScores)}`, `Overall candidate: ${overall(afterScores)}`, "");
  }
  output.push("Method: Successful observations only; deltas are unpaired raw means. Center per run/axis/metric by task mean across arms/trials. Separation = population variance of arm means / [within-arm SSE/(n-arms)]; no residual degrees of freedom means zero residual variance. Variances within accumulated scale-aware IEEE-754 roundoff bounds count as zero. With <2 arms: null; with zero denominator: null if numerator=0, otherwise Infinity. Overall averages finite scores; perfect counts Infinity. Missing metrics/arms and non-ok rows are excluded, not zero. Descriptive, not a significance test; task coverage may differ.");
  return output.join("\n");
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  if (args.length !== 2) {
    console.error("Usage: bun run style/compare.ts <baseline-dir> <candidate-dir>");
    process.exitCode = 1;
  } else {
    try {
      const baseline = await readRun(args[0]);
      const candidate = await readRun(args[1]);
      console.log(compareRuns(baseline, candidate));
    } catch (error) {
      console.error(`Style comparison: ${errorMessage(error)}`);
      process.exitCode = 1;
    }
  }
}
