export const CONFIGS = {
  native: { tool_call_mode: "native" },
  "code-javascript": { tool_call_mode: "code", code_language: "javascript", speculation: true },
  "code-lua": { tool_call_mode: "code", code_language: "lua", speculation: true },
  "code-python": { tool_call_mode: "code", code_language: "python", speculation: true },
  "code-javascript-no-speculation": { tool_call_mode: "code", code_language: "javascript", speculation: false },
  "code-lua-no-speculation": { tool_call_mode: "code", code_language: "lua", speculation: false },
  "code-python-no-speculation": { tool_call_mode: "code", code_language: "python", speculation: false },
} as const;

export type Config = keyof typeof CONFIGS;
export type PlannedRun = { task: string; config: Config; repeat: number };

export function planRuns(tasks: readonly string[], configs: readonly Config[], repeats: number): PlannedRun[] {
  const runs: PlannedRun[] = [];
  for (const task of tasks) {
    for (let repeat = 1; repeat <= repeats; repeat++) {
      for (const config of configs) runs.push({ task, config, repeat });
    }
  }
  return runs;
}

export function asRecord(value: unknown): Record<string, unknown> | undefined {
  return typeof value === "object" && value !== null && !Array.isArray(value)
    ? value as Record<string, unknown>
    : undefined;
}

export type TelemetryMetrics = {
  steps: { count: number; ms: number };
  chat: {
    ok: { count: number; ms: number };
    failed: { count: number; ms: number };
    ttft_ms: number;
    stream_ms: number;
    retries: number;
  };
  tools: { ms: number; ms_by_name: Record<string, number>; code_count: number };
  tool_prepare_ms: number;
  code_actions: { count: number; by_outcome: Record<string, number>; by_encoding: Record<string, number>; calls: number };
  rlm_calls: number;
  speculation?: { launched: number; hit: number; wasted: number; stale: number; saved_ms: number };
  tokens: { requests: number; input: number; output: number; cache_read_input: number; reasoning: number; max_request_input: number };
  cost_usd: number | null;
};

function nonnegative(value: unknown): number {
  return typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : 0;
}

export function measureTelemetry(jsonl: string): TelemetryMetrics {
  const steps = { count: 0, ms: 0 };
  const chat = { ok: { count: 0, ms: 0 }, failed: { count: 0, ms: 0 }, ttft_ms: 0, stream_ms: 0, retries: 0 };
  const toolTimes = new Map<string, number>();
  let toolMs = 0;
  let codeCount = 0;
  let toolPrepareMs = 0;
  let actionCount = 0;
  let actionCalls = 0;
  const actionsByOutcome = new Map<string, number>();
  const actionsByEncoding = new Map<string, number>();
  let rlmCalls = 0;
  const speculation = { launched: 0, hit: 0, wasted: 0, stale: 0, saved_ms: 0 };
  let hasSpeculation = false;
  const tokens = { requests: 0, input: 0, output: 0, cache_read_input: 0, reasoning: 0, max_request_input: 0 };
  let costUsd = 0;
  let hasCost = false;

  // A killed process can leave an unterminated record. All complete records
  // are parsed strictly so a format break cannot look like a faster run.
  const lastNewline = jsonl.lastIndexOf("\n");
  for (const line of jsonl.slice(0, lastNewline + 1).split("\n")) {
    if (!line) continue;
    const span = asRecord(JSON.parse(line));
    if (span?.type !== "span" || typeof span.name !== "string") continue;
    const ms = nonnegative(span.ms);
    const attrs = asRecord(span.attrs) ?? {};
    if (span.name === "reirin.step") {
      steps.count++;
      steps.ms += ms;
    } else if (span.name.startsWith("chat ")) {
      const status = span.status === "ok" ? chat.ok : chat.failed;
      status.count++;
      status.ms += ms;
      chat.ttft_ms += nonnegative(attrs["reirin.ttft_ms"]);
      chat.stream_ms += nonnegative(attrs["reirin.stream_ms"]);
      if (nonnegative(attrs["reirin.retry.attempt"]) > 1) chat.retries++;
      const input = nonnegative(attrs["gen_ai.usage.input_tokens"]);
      tokens.requests++;
      tokens.input += input;
      tokens.max_request_input = Math.max(tokens.max_request_input, input);
      tokens.output += nonnegative(attrs["gen_ai.usage.output_tokens"]);
      tokens.cache_read_input += nonnegative(attrs["gen_ai.usage.cache_read_input_tokens"]);
      tokens.reasoning += nonnegative(attrs["gen_ai.usage.reasoning_tokens"]);
      if (typeof attrs["reirin.cost_usd"] === "number") {
        hasCost = true;
        costUsd += nonnegative(attrs["reirin.cost_usd"]);
      }
    } else if (span.name.startsWith("execute_tool ")) {
      const name = span.name.slice("execute_tool ".length);
      toolTimes.set(name, (toolTimes.get(name) ?? 0) + ms);
      toolMs += ms;
      if (attrs["reirin.code"] === true) codeCount++;
      if (name === "ask_model") rlmCalls++;
      if (attrs["reirin.speculation"] === "hit") {
        hasSpeculation = true;
        speculation.saved_ms += nonnegative(attrs["reirin.speculation.saved_ms"]);
      }
    } else if (span.name === "speculation") {
      hasSpeculation = true;
      speculation.launched += nonnegative(attrs["reirin.speculation.launched"]);
      speculation.hit += nonnegative(attrs["reirin.speculation.hit"]);
      speculation.wasted += nonnegative(attrs["reirin.speculation.wasted"]);
      speculation.stale += nonnegative(attrs["reirin.speculation.stale"]);
    } else if (span.name === "reirin.tool_prepare") {
      toolPrepareMs += ms;
    } else if (span.name === "reirin.code_action") {
      actionCount++;
      actionCalls += nonnegative(attrs["reirin.calls"]);
      const outcome = typeof attrs["reirin.outcome"] === "string" ? attrs["reirin.outcome"] : "unknown";
      const encoding = typeof attrs["reirin.encoding"] === "string" ? attrs["reirin.encoding"] : "unknown";
      actionsByOutcome.set(outcome, (actionsByOutcome.get(outcome) ?? 0) + 1);
      actionsByEncoding.set(encoding, (actionsByEncoding.get(encoding) ?? 0) + 1);
    }
  }

  return {
    steps,
    chat,
    tools: { ms: toolMs, ms_by_name: Object.fromEntries(toolTimes), code_count: codeCount },
    tool_prepare_ms: toolPrepareMs,
    code_actions: {
      count: actionCount,
      by_outcome: Object.fromEntries(actionsByOutcome),
      by_encoding: Object.fromEntries(actionsByEncoding),
      calls: actionCalls,
    },
    rlm_calls: rlmCalls,
    ...(hasSpeculation && { speculation }),
    tokens,
    cost_usd: hasCost ? costUsd : null,
  };
}

export type RunRecord = PlannedRun & {
  run_id: string;
  source?: "deepswe" | "semantic-audit";
  code_llm_model?: string;
  speculation?: boolean;
  kind: "task" | "plumbing";
  egress: "restricted" | "open";
  model: string;
  binary_git_commit: string;
  started_at: string;
  exit_status: number | null;
  timed_out: boolean;
  wall_ms: number | null;
  recall?: number;
  false_positives?: string[];
  reward: number | null;
  reward_emitted: boolean;
  f2p_passed: number | null;
  f2p_total: number | null;
  p2p_passed: number | null;
  p2p_total: number | null;
  patch_bytes: number | null;
  auto_staged: boolean | null;
  verifier_exit_status: number | null;
  verifier_timed_out: boolean;
  verifier_ms: number | null;
  session_id: string | null;
  metrics: TelemetryMetrics | null;
  harness_errors: { phase: string; message: string }[];
};
