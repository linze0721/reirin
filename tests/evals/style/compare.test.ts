import { describe, expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { compareRuns, parseRawRows, readRun, separation, type RawRow } from "./compare";

function row(arm: string, value: number, overrides: Partial<RawRow> = {}): RawRow {
  return { axis: "output_style", arm, task: "task-a", trial: 1, status: "ok", metrics: { words: value }, ...overrides };
}

function jsonl(rows: RawRow[]): string {
  return rows.map(value => JSON.stringify(value)).join("\n");
}

describe("style raw rows", () => {
  test("accepts all statuses, dynamic metrics, skipped trial zero, and blank lines", () => {
    const rows = [
      row("stoic", 10),
      row("cynic", 0, { status: "failed", metrics: {}, error: "provider unavailable" }),
      row("platonic", 0, { task: "*", trial: 0, status: "skipped", metrics: {} }),
    ];
    expect(parseRawRows(`\n${jsonl(rows)}\r\n`)).toEqual(rows);
  });

  test("reports source and line for malformed JSON", () => {
    expect(() => parseRawRows(`${jsonl([row("stoic", 1)])}\n{`, "run/raw.jsonl"))
      .toThrow("run/raw.jsonl:2: invalid JSON");
  });

  test("rejects malformed fields, including non-ok rows", () => {
    const cases: [unknown, string][] = [
      [null, "expected a row object"],
      [[], "expected a row object"],
      [{ ...row("stoic", 1), axis: " " }, "axis must be a nonempty string"],
      [{ ...row("stoic", 1), arm: 7 }, "arm must be a nonempty string"],
      [{ ...row("stoic", 1), task: null }, "task must be a nonempty string"],
      [{ ...row("stoic", 1), trial: -1 }, "trial must be a nonnegative safe integer"],
      [{ ...row("stoic", 1), trial: 1.5 }, "trial must be a nonnegative safe integer"],
      [{ ...row("stoic", 1), status: "timeout" }, "status must be"],
      [{ ...row("stoic", 1), metrics: [] }, "metrics must be an object"],
      [{ ...row("stoic", 1), metrics: null }, "metrics must be an object"],
      [{ ...row("stoic", 1), metrics: { words: "ten" } }, "finite numeric value"],
      [{ ...row("stoic", 1), metrics: { "": 10 } }, "nonempty name"],
      [{ ...row("stoic", 1), status: "failed", error: false }, "error must be a string"],
    ];
    for (const [value, message] of cases) {
      const parse = () => parseRawRows(JSON.stringify(value), "bad/raw.jsonl");
      expect(parse).toThrow("bad/raw.jsonl:1:");
      expect(parse).toThrow(message);
    }
    expect(() => parseRawRows('{"axis":"a","arm":"b","task":"t","trial":1,"status":"ok","metrics":{"overflow":1e999}}'))
      .toThrow("finite numeric value");
    expect(() => parseRawRows(" \n")).toThrow("contains no rows");
  });

  test("reads run directories and gives useful path errors", async () => {
    const directory = await mkdtemp(join(tmpdir(), "style-compare-"));
    try {
      await expect(readRun(join(directory, "missing"))).rejects.toThrow("Cannot read run directory");
      await expect(readRun(directory)).rejects.toThrow("raw.jsonl");
      const path = join(directory, "raw.jsonl");
      await writeFile(path, jsonl([row("stoic", 10)]));
      expect(await readRun(directory)).toEqual([row("stoic", 10)]);
      await expect(readRun(path)).rejects.toThrow("expected a directory containing raw.jsonl");
      await writeFile(path, "{broken}");
      await expect(readRun(directory)).rejects.toThrow(`${path}:1: invalid JSON`);
    } finally {
      await rm(directory, { recursive: true, force: true });
    }
  });
});

describe("task-centered style separation", () => {
  test("centers task effects before computing between-arm variance", () => {
    // The arm/task mix differs, but the only signal is the task itself.
    const rows = [
      row("a", 0), row("a", 0, { trial: 2 }), row("b", 0),
      row("a", 100, { task: "task-b" }),
      row("b", 100, { task: "task-b" }), row("b", 100, { task: "task-b", trial: 2 }),
    ];
    expect(separation(rows, "words")).toEqual({ score: null, samples: 6, arms: 2, tasks: 2 });
  });

  test("uses population arm-mean variance and pooled residual degrees of freedom", () => {
    // Centered arm means are -1 and +1. SSE=4 and residual df=2.
    const rows = [row("a", 0), row("a", 2, { trial: 2 }), row("b", 2), row("b", 4, { trial: 2 })];
    expect(separation(rows, "words")).toEqual({ score: 0.5, samples: 4, arms: 2, tasks: 1 });
  });

  test("pools residuals by observations rather than averaging arm variances", () => {
    const rows = [row("a", 0), row("a", 2, { trial: 2 }), row("a", 4, { trial: 3 }), row("b", 6), row("b", 6, { trial: 2 })];
    // Arm mean variance=4; within SSE=8, df=3, so separation=1.5.
    expect(separation(rows, "words").score).toBeCloseTo(1.5);
  });

  test("handles perfect separation, equal constants, and insufficient arms", () => {
    expect(separation([row("a", 1), row("b", 3)], "words").score).toBe(Infinity);
    expect(separation([row("a", 1), row("b", 1)], "words").score).toBeNull();
    expect(separation([row("a", 1)], "words").score).toBeNull();
    expect(separation([], "words")).toEqual({ score: null, samples: 0, arms: 0, tasks: 0 });
  });

  test("recognizes perfect fractional arm offsets after task centering at different scales", () => {
    for (const scale of [1e-12, 1, 1e12]) {
      const rows = [0, 1 / 3, 2 / 3, 10 / 3].flatMap((taskOffset, task) =>
        [0, 1 / 3, 1].flatMap((armOffset, arm) =>
          [1, 2].map(trial => row(String(arm), scale * (taskOffset + armOffset), { task: String(task), trial })),
        ),
      );
      expect(separation(rows, "words")).toEqual({ score: Infinity, samples: 24, arms: 3, tasks: 4 });
      expect(compareRuns(rows, rows)).toContain("finite mean=null, finite metrics=0, perfect separations=1, undefined metrics=0");
    }
  });

  test("preserves genuine small residual variation rather than applying an absolute epsilon", () => {
    for (const scale of [1e-12, 1, 1e12]) {
      const rows = [
        row("a", 0), row("a", scale * 1e-8, { trial: 2 }),
        row("b", scale), row("b", scale * (1 + 1e-8), { trial: 2 }),
      ];
      const { score } = separation(rows, "words");
      expect(score).not.toBeNull();
      expect(Number.isFinite(score)).toBe(true);
      expect(score!).toBeGreaterThan(0);
    }
  });

  test("excludes failed, skipped, and missing-metric observations", () => {
    const rows = [
      row("a", 1), row("b", 3),
      row("c", 999, { status: "failed" }),
      row("d", 999, { status: "skipped" }),
      row("e", 0, { metrics: { other: 10 } }),
    ];
    expect(separation(rows, "words")).toEqual({ score: Infinity, samples: 2, arms: 2, tasks: 1 });
  });
});

describe("style comparison report", () => {
  test("prints candidate-minus-baseline means, sample counts, and unavailable arms", () => {
    const baseline = [row("a", 2), row("a", 4, { trial: 2 }), row("a", 999, { status: "failed" }), row("b", 8)];
    const candidate = [row("a", 7), row("c", 9), row("d", 0, { status: "skipped", trial: 0, metrics: {} })];
    const report = compareRuns(baseline, candidate);
    expect(report).toContain('"a"\tok=2 failed=1 skipped=0\tok=1 failed=0 skipped=0');
    expect(report).toContain('"a"\t"words"\t3 (n=2)\t7 (n=1)\t4');
    expect(report).toContain('"b"\t"words"\t8 (n=1)\tMISSING ARM (n=0)\tnull');
    expect(report).toContain('"c"\t"words"\tMISSING ARM (n=0)\t9 (n=1)\tnull');
    expect(report).toContain('"d"\t"words"\tMISSING ARM (n=0)\tnull (n=0)\tnull');
  });

  test("averages only finite metric separation scores and counts perfect scores", () => {
    const rows = [
      row("a", 0, { metrics: { finite: 0, perfect: 1, constant: 5 } }),
      row("a", 0, { trial: 2, metrics: { finite: 2, perfect: 1, constant: 5 } }),
      row("b", 0, { metrics: { finite: 2, perfect: 3, constant: 5 } }),
      row("b", 0, { trial: 2, metrics: { finite: 4, perfect: 3, constant: 5 } }),
    ];
    const report = compareRuns(rows, rows);
    expect(report).toContain("Overall baseline: finite mean=0.5, finite metrics=1, perfect separations=1, undefined metrics=1");
    expect(report).toContain("Overall candidate: finite mean=0.5, finite metrics=1, perfect separations=1, undefined metrics=1");
    expect(report).toContain("n=4, arms=2, tasks=1");
  });

  test("separates axes and preserves all-skipped axes", () => {
    const report = compareRuns(
      [row("shared", 2)],
      [row("shared", 12, { axis: "code_style" }), row("auto", 0, { axis: "role", trial: 0, status: "skipped", metrics: {} })],
    );
    expect(report).toContain('Axis "output_style"');
    expect(report).toContain('Axis "code_style"');
    expect(report).toContain('Axis "role"');
    expect(report).toContain("No metrics from successful rows.");
    expect(report).toContain("Overall candidate: finite mean=null, finite metrics=0, perfect separations=0, undefined metrics=0");
  });
});
