import { expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { measureTelemetry, planRuns } from "./metrics";

test("measures steps, provider attempts, native and code tools, and token usage from local telemetry", async () => {
  const telemetry = await Bun.file(join(import.meta.dirname, "telemetry.fixture.jsonl")).text();
  expect(measureTelemetry(telemetry)).toEqual({
    steps: { count: 2, ms: 405 },
    chat: {
      ok: { count: 2, ms: 350 },
      failed: { count: 1, ms: 19 },
      ttft_ms: 71,
      stream_ms: 272,
      retries: 1,
    },
    tools: { ms: 23, ms_by_name: { read: 17, terminal: 6 }, code_count: 1 },
    tool_prepare_ms: 8,
    code_actions: { count: 1, by_outcome: { executed: 1 }, by_encoding: { native: 1 }, calls: 2 },
    rlm_calls: 0,
    tokens: { requests: 3, input: 348, output: 53, cache_read_input: 165, reasoning: 12, max_request_input: 225 },
    cost_usd: 0.004,
  });
});

test("measures RLM tool calls and speculation without double counting hits", () => {
  const jsonl = [
    { name: "execute_tool ask_model" },
    { name: "execute_tool read_file", attrs: { "reirin.speculation": "hit", "reirin.speculation.saved_ms": 4 } },
    { name: "execute_tool read_file", attrs: { "reirin.speculation": "stale" } },
    { name: "speculation", attrs: { "reirin.speculation.launched": 3, "reirin.speculation.hit": 1,
      "reirin.speculation.wasted": 2, "reirin.speculation.stale": 1 } },
    { name: "speculation", attrs: { "reirin.speculation.launched": 1, "reirin.speculation.wasted": 1 } },
  ].map(span => `${JSON.stringify({ type: "span", ...span })}\n`).join("");
  const metrics = measureTelemetry(jsonl);
  expect(metrics.rlm_calls).toBe(1);
  expect(metrics.speculation).toEqual({ launched: 4, hit: 1, wasted: 3, stale: 1, saved_ms: 4 });
});

test("interleaves configurations before starting the next repeat", () => {
  expect(planRuns(["task-a"], ["native", "code-lua"], 2)).toEqual([
    { task: "task-a", config: "native", repeat: 1 },
    { task: "task-a", config: "code-lua", repeat: 1 },
    { task: "task-a", config: "native", repeat: 2 },
    { task: "task-a", config: "code-lua", repeat: 2 },
  ]);
});

test("reports semantic-audit reward and recall separately from historical open-egress DeepSWE", async () => {
  const root = await mkdtemp(join(tmpdir(), "reirin-speed-report-"));
  try {
    const log = join(root, "runs.jsonl");
    const row = { kind: "task", task: "audit", config: "code-lua", egress: "open", reward: 0, reward_emitted: true,
      recall: 2 / 3, false_positives: ["plugin_03"], code_llm_model: "provider/child" };
    await writeFile(log, [
      { ...row, source: "semantic-audit" },
      { ...row, source: "semantic-audit", code_llm_model: "provider/other", recall: 1 / 3 },
      { ...row, task: "old-deepswe-run" },
    ].map(value => `${JSON.stringify(value)}\n`).join(""));
    const report = Bun.spawnSync([process.execPath, join(import.meta.dirname, "report.ts"), "--source", "semantic-audit", log]);
    expect(report.exitCode).toBe(0);
    const text = report.stdout.toString();
    expect(text).toContain("| Reward | Recall | False positives |");
    expect(text).toContain("| code-lua (provider/child) | 1 | 0 | 0 | 66.7% | 1 |");
    expect(text).toContain("| code-lua (provider/other) | 1 | 0 | 0 | 33.3% | 1 |");
    expect(text).not.toContain("old-deepswe-run");
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
