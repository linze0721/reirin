export const benchmarkInstructions =
  "You are a friendly greeter. When the user says hello, greet them back warmly in one short sentence.";
export const benchmarkPrompt = "hello world";

export function sampleStats(values) {
  if (!values.length || values.some((value) => !Number.isFinite(value) || value < 0)) {
    throw new TypeError("benchmark samples must be nonempty, finite, and nonnegative");
  }
  const sorted = [...values].sort((a, b) => a - b);
  const percentile = (fraction) => sorted[Math.ceil(sorted.length * fraction) - 1];
  return {
    count: sorted.length,
    mean: sorted.reduce((sum, value) => sum + value, 0) / sorted.length,
    p50: percentile(0.5),
    p95: percentile(0.95),
    ...(sorted.length >= 100 ? { p99: percentile(0.99) } : {}),
    max: sorted.at(-1),
  };
}

const encoder = new TextEncoder();
const decoder = new TextDecoder();
export const benchmarkInstructionsBytes = encoder.encode(benchmarkInstructions).length;

function contentText(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .map((part) => typeof part?.text === "string" ? part.text : "")
    .filter(Boolean)
    .join("");
}

export function requestMetrics(body) {
  const text = typeof body === "string" ? body : decoder.decode(body);
  const payload = JSON.parse(text);
  const systemSections = [];
  if (typeof payload.instructions === "string") systemSections.push(payload.instructions);
  const messages = payload.prompt ?? payload.messages ?? payload.input;
  if (Array.isArray(messages)) {
    for (const message of messages) {
      if (message?.role === "system" || message?.role === "developer") {
        const content = contentText(message.content);
        if (content) systemSections.push(content);
      }
    }
  }
  return {
    request_bytes: encoder.encode(text).length,
    system_context_bytes: systemSections.reduce(
      (total, section) => total + encoder.encode(section).length,
      0,
    ),
  };
}

export const benchmarkModel = "benchmark-model";

/** Settings-shaped configuration for a loopback Chat Completions provider. */
export function benchmarkProvider(origin, model = benchmarkModel) {
  return {
    providers: {
      bench: {
        protocol: "openai-chat-completions",
        base_url: `${origin}/v1`,
        auth: { type: "bearer", env: "BENCH_PROVIDER_KEY" },
        model_metadata: { [model]: { context_window: 128000, max_output_tokens: 8192, supports_tool_use: true } },
      },
    },
    model: `bench:${model}`,
    credentials: { BENCH_PROVIDER_KEY: "libreirin-benchmark-key" },
  };
}

/** One Chat Completions SSE frame carrying `delta` for choice 0. */
export function chatChunk(delta, finishReason = null, model = benchmarkModel) {
  return `data: ${JSON.stringify({ id: "bench", model, choices: [{ index: 0, delta, finish_reason: finishReason }] })}\n\n`;
}

/** A complete Chat Completions text response with usage, terminated by [DONE]. */
export function chatText(text, model = benchmarkModel) {
  return chatChunk({ role: "assistant", content: text }, null, model) +
    chatChunk({}, "stop", model) +
    `data: ${JSON.stringify({ id: "bench", model, choices: [], usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } })}\n\n` +
    "data: [DONE]\n\n";
}

/** A complete Chat Completions response making one tool call. */
export function chatToolCall(id, name, input, model = benchmarkModel) {
  return chatChunk({ tool_calls: [{ index: 0, id, type: "function", function: { name, arguments: JSON.stringify(input) } }] }, null, model) +
    chatChunk({}, "tool_calls", model) +
    "data: [DONE]\n\n";
}
