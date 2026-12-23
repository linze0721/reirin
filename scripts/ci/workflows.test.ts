import { describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const root = resolve(import.meta.dir, "../..");
type Step = { name: string; if?: string; env: Record<string, string>; run?: string };
type Workflow = {
  on: { push: { branches: string[] }; pull_request: { types: string[] }; workflow_dispatch: null };
  concurrency: { group: string; "cancel-in-progress": string };
  jobs: Record<string, { if: string; needs?: string[]; steps: Step[] }>;
};
// This is a repository-owned test fixture, not a network or user-supplied workflow.
const workflow = Bun.YAML.parse(await Bun.file(join(root, ".gitea/workflows/check.yml")).text()) as Workflow;
const nightly = Bun.YAML.parse(await Bun.file(join(root, ".gitea/workflows/nightly.yml")).text()) as Workflow;
type Context = { workflow: string; event_name: string; ref: string; event: { action: string }; repository: string; run_id: number };
function evaluate(expression: string, github: Context, needs: Record<string, unknown> = {}): unknown {
  const matches = [...expression.matchAll(/\$\{\{([\s\S]*?)\}\}/g)];
  const evaluateOne = (source: string): unknown => new Function("github", "needs", `return (${source});`)(github, needs);
  if (matches.length === 1 && matches[0][0] === expression.trim()) return evaluateOne(matches[0][1]);
  return expression.replace(/\$\{\{([\s\S]*?)\}\}/g, (_, source: string) => String(evaluateOne(source)));
}
const event = (name: string, ref: string, action = "", run = 1): Context => ({
  workflow: "Check", event_name: name, ref, event: { action }, repository: "somnus/reirin-zig", run_id: run,
});

describe("Check workflow routing", () => {
  test("absorbs all format events without broadening expensive push/PR gates", () => {
    expect(workflow.on.push.branches).toEqual(["**"]);
    expect(workflow.on.pull_request.types).toEqual(["opened", "synchronize", "reopened", "edited", "labeled", "unlabeled"]);
    expect(Object.hasOwn(workflow.on, "workflow_dispatch")).toBe(true);
    expect(existsSync(join(root, ".gitea/workflows/format.yml"))).toBe(false);
    expect(existsSync(join(root, ".gitea/workflows/gateway-deploy.yml"))).toBe(false);
    const heavy = workflow.jobs.lint.steps.filter(step => /Cross-build|Typecheck|policy and packaging/.test(step.name));
    expect(heavy).toHaveLength(3);
    for (const [context, expected] of [
      [event("push", "refs/heads/main"), true],
      [event("push", "refs/heads/feature"), false],
      ...["opened", "synchronize", "reopened"].map(action => [event("pull_request", "refs/pull/1/head", action), true]),
      ...["edited", "labeled", "unlabeled"].map(action => [event("pull_request", "refs/pull/1/head", action), false]),
      [event("workflow_dispatch", "refs/heads/main"), true],
      [event("workflow_dispatch", "refs/heads/feature"), false],
    ] as [Context, boolean][]) {
      expect(evaluate(workflow.jobs.check.if, context)).toBe(expected);
      for (const step of heavy) expect(evaluate(step.if!, context)).toBe(expected);
    }
    const checkout = workflow.jobs.lint.steps[0];
    expect(checkout.env.PUSH_BEFORE).toBe("${{ github.event.before }}");
    expect(checkout.env.PR_BASE).toBe("${{ github.event.pull_request.base.sha }}");
    expect(checkout.env.PUSH_DELETED).toBe("${{ github.event.deleted }}");
    const format = workflow.jobs.lint.steps.find(step => step.run?.includes("format.ts event"));
    expect(format).toBeDefined();
    expect(evaluate(format!.if!, event("pull_request", "refs/pull/1/head", "labeled"))).toBe(true);
  });

  test("verifies protocol fixtures stay in sync after the native build", () => {
    const nativeIndex = workflow.jobs.check.steps.findIndex(step => step.name.startsWith("Build native"));
    const fixturesIndex = workflow.jobs.check.steps.findIndex(step => step.name === "Verify protocol fixtures are up to date");
    expect(nativeIndex).toBeGreaterThanOrEqual(0);
    expect(fixturesIndex).toBeGreaterThan(nativeIndex);
    const run = workflow.jobs.check.steps[fixturesIndex].run;
    expect(run).toContain("zig build protocol-fixtures");
    expect(run).toContain("git diff --exit-code desktop/fixtures/protocol/");
  });

  test("runs deterministic E2E coverage including daemon, tmux helpers, and TUI startup", () => {
    const e2e = workflow.jobs.check.steps.find(step => step.name === "Run deterministic E2E subset");
    expect(e2e).toBeDefined();
    for (const file of [
      "./configured-providers.test.ts",
      "./web-fetch-permission-progress.test.ts",
      "./web-search-permission-progress.test.ts",
      "./daemon.test.ts",
      "./tmux-helpers.test.ts",
      "./tui-startup.test.ts",
    ]) {
      expect(e2e!.run).toContain(file);
    }
  });

  test("gates the Rust desktop workspace with fmt, clippy, and workspace tests", () => {
    const desktop = workflow.jobs.check.steps.find(step => step.name === "Check Rust desktop workspace");
    expect(desktop).toBeDefined();
    expect(desktop!.run).toContain('CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$HOME/ci/cargo-target}"');
    expect(desktop!.run).toContain("cargo fmt --manifest-path desktop/Cargo.toml --all -- --check");
    expect(desktop!.run).toContain("cargo clippy --manifest-path desktop/Cargo.toml --workspace --all-targets -- -D warnings");
    expect(desktop!.run).toContain("cargo test --manifest-path desktop/Cargo.toml --workspace");
  });

  test("cancels only superseded PR and non-main branch runs", () => {
    for (const context of [event("pull_request", "refs/pull/1/head"), event("push", "refs/heads/feature")]) {
      expect(evaluate(workflow.concurrency["cancel-in-progress"], context)).toBe(true);
      expect(evaluate(workflow.concurrency.group, context)).toBe(evaluate(workflow.concurrency.group, { ...context, run_id: 2 }));
    }
    for (const context of [event("push", "refs/heads/main"), event("workflow_dispatch", "refs/heads/main")]) {
      expect(evaluate(workflow.concurrency["cancel-in-progress"], context)).toBe(false);
      expect(evaluate(workflow.concurrency.group, context)).not.toBe(evaluate(workflow.concurrency.group, { ...context, run_id: 2 }));
    }
    expect(evaluate(workflow.concurrency.group, event("pull_request", "refs/pull/1/head"))).not.toBe(evaluate(workflow.concurrency.group, event("pull_request", "refs/pull/2/head")));
  });
});

describe("Unit-test workflows", () => {
  test("shard each event tier and cap concurrent build jobs on the shared runner", () => {
    const check = workflow.jobs.check.steps.find(step => step.name === "Run unit tests for the event tier");
    expect(check?.run).toContain("zig build test-fast -Dtest-shards=6 -j6 --test-timeout 2m");
    expect(check?.run).toContain("zig build test -Dtest-shards=6 -j6 --test-timeout 5m");
    const releaseSafe = nightly.jobs["release-safe-tests"].steps.find(step => step.name === "Run the full unit tier in ReleaseSafe");
    expect(releaseSafe?.run).toContain("zig build test -Doptimize=ReleaseSafe -Dtest-shards=6 -j6 --test-timeout 5m");
  });

  test("prints the 20 slowest tests across PID-suffixed shard reports", () => {
    const summary = workflow.jobs.check.steps.find(step => step.name === "Print the 20 slowest unit tests")!;
    expect(summary.if).toBe("always()");
    const dir = mkdtempSync(join(tmpdir(), "reirin-test-reports-"));
    try {
      const prefix = join(dir, "tests");
      for (const shard of [0, 1]) {
        const tests = Array.from({ length: 11 }, (_, index) => {
          const ms = 1 + index * 2 + shard;
          return { name: `fixture test ${ms}`, status: "pass", ns: ms * 1e6, skip_reason: null };
        });
        writeFileSync(`${prefix}.${100 + shard}.json`, JSON.stringify({ tier: "fast", tests, totals: { pass: 11, skip: 0, fail: 0 } }));
      }
      writeFileSync(join(dir, "other.100.json"), "not a matching report");
      const output = execFileSync("/bin/sh", ["-c", summary.run!], {
        encoding: "utf8", env: { ...process.env, REIRIN_TEST_REPORT: prefix },
      });
      const [heading, ...rows] = output.trimEnd().split("\n");
      expect(heading).toBe("20 slowest unit tests:");
      expect(rows.map(row => row.split(" [pass] ")[1])).toEqual(Array.from({ length: 20 }, (_, i) => `fixture test ${22 - i}`));
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("Nightly E2E corpus", () => {
  test("runs every corpus scenario on trusted main without gating publication", () => {
    const e2e = nightly.jobs.e2e;
    expect(e2e).toBeDefined();
    expect(e2e.needs).toBeUndefined();
    expect(nightly.jobs.nightly.needs).toBeUndefined();
    for (const [context, expected] of [
      [event("schedule", "refs/heads/main"), true],
      [event("workflow_dispatch", "refs/heads/main"), true],
      [event("workflow_dispatch", "refs/heads/feature"), false],
      [event("push", "refs/heads/main"), false],
    ] as [Context, boolean][]) {
      expect(evaluate(`\${{ ${e2e.if} }}`, context)).toBe(expected);
    }
    const run = e2e.steps.find(step => step.run?.includes("scripts.pgso.corpus"))!.run!;
    expect(run).toContain("--manifest scripts/pgso/corpus.json --behavior");
    expect(run).toContain("--binary zig-out/bin/reirin");
    expect(run).not.toContain("--scenario");
    expect(e2e.steps.at(-1)!.if).toBe("always()");
  });
});
