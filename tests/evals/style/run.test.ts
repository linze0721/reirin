import { expect, test } from "bun:test";
import { summary, runFixtureTests } from "./run";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { tasks } from "./fixtures";

test("unsupported axis keeps a valid four-column Markdown summary", () => {
  const report = summary([{ axis: "role", arm: "auto", task: "*", trial: 0, status: "skipped", metrics: {}, error: "Unsupported id" }], "baseline", 1000);
  const table = report.split("\n").filter(line => line.startsWith("|"));
  expect(table).toEqual([
    "| Arm | OK | Failed | Skipped |",
    "| --- | ---: | ---: | ---: |",
    "| auto | 0 | 0 | 1 |",
  ]);
});

test("fixture tests score success and failure from the real Python runner", async () => {
  const workspace = mkdtempSync(join(tmpdir(), "style-unittest-"));
  try {
    const path = join(workspace, "test_example.py");
    writeFileSync(path, "import unittest\nclass Example(unittest.TestCase):\n    def test_example(self):\n        self.assertEqual(2 + 2, 4)\n");
    expect(await runFixtureTests(workspace)).toMatchObject({ tests_pass: 1, code: 0, timed_out: false });
    writeFileSync(path, "import unittest\nclass Example(unittest.TestCase):\n    def test_example(self):\n        self.fail('intentional fixture failure')\n");
    const failure = await runFixtureTests(workspace);
    expect(failure).toMatchObject({ tests_pass: 0, code: 1, timed_out: false });
    expect(failure.stderr).toContain("intentional fixture failure");
  } finally {
    rmSync(workspace, { recursive: true, force: true });
  }
});

test("task seeds cover each axis with small files and runnable changing-task tests", () => {
  expect(Object.fromEntries(["output", "code", "methodology", "role", "ui"].map(axis => [axis, tasks.filter(task => task.axis === axis).length]))).toEqual({ output: 6, code: 5, methodology: 4, role: 4, ui: 3 });
  expect(new Set(tasks.map(task => task.id)).size).toBe(tasks.length);
  for (const task of tasks) {
    expect(Object.keys(task.files).length).toBeGreaterThan(0);
    for (const content of Object.values(task.files)) expect(content.trimEnd().split("\n").length).toBeLessThan(120);
    if (task.axis !== "output" && task.axis !== "ui") expect(Object.keys(task.files).some(path => /^test_.*\.py$/.test(path))).toBe(true);
  }
});
