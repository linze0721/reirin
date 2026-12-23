// Fake OpenAI Chat Completions provider for SDK tests. `chatCompletionsFetch`
// is an in-process `fetch` override; `startChatCompletionsServer` listens on
// loopback for tests that exercise real host HTTP.
import { createServer } from "node:http";

const encoder = new TextEncoder();

export const fakeProviderKey = "sdk-test-provider-key";

/** Settings-shaped provider options for createReirinAgent(). */
export function providerOptions(baseUrl, model = "fixture-model", extra = {}) {
  return {
    providers: {
      local: {
        protocol: "openai-chat-completions",
        base_url: baseUrl,
        auth: { type: "bearer", env: "LOCAL_API_KEY" },
        model_metadata: {
          [model]: { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true, supports_vision: true },
          ...extra.model_metadata,
        },
      },
    },
    model: `local:${model}`,
    credentials: { LOCAL_API_KEY: fakeProviderKey },
  };
}

/** One raw Chat Completions stream chunk carrying `delta` for choice 0. */
export function deltaChunk(model, delta, finishReason = null) {
  return { id: "chat-sdk", model, choices: [{ index: 0, delta, finish_reason: finishReason }] };
}

/** One SSE `data:` frame; `sseDone` terminates the stream. */
export function sseData(value) {
  return `data: ${JSON.stringify(value)}\n\n`;
}

export const sseDone = "data: [DONE]\n\n";

export function sseFrames(chunks) {
  return chunks.map((value) => `data: ${JSON.stringify(value)}\n\n`).join("") + "data: [DONE]\n\n";
}

export function textChunks(model, text, usage = { prompt_tokens: 12, completion_tokens: 3 }) {
  return [
    { id: "chat-sdk", model, choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] },
    { id: "chat-sdk", model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
    { id: "chat-sdk", model, choices: [], usage: { ...usage, total_tokens: usage.prompt_tokens + usage.completion_tokens } },
  ];
}

export function toolChunks(model, name, args, callId = "call-sdk") {
  return [
    { id: "chat-sdk", model, choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: callId, type: "function", function: { name, arguments: JSON.stringify(args) } }] }, finish_reason: null }] },
    { id: "chat-sdk", model, choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] },
  ];
}

export function textResponse(model, text) {
  return sseResponse(textChunks(model, text));
}

export function toolResponse(model, name, args, callId) {
  return sseResponse(toolChunks(model, name, args, callId));
}

export function sseResponse(chunks) {
  return new Response(encoder.encode(sseFrames(chunks)), { status: 200, headers: { "content-type": "text/event-stream" } });
}

/** Last user-authored text in a Chat Completions request body. */
export function lastUserText(body) {
  for (let index = body.messages.length - 1; index >= 0; index--) {
    const message = body.messages[index];
    if (message.role !== "user") continue;
    if (typeof message.content === "string") return message.content;
    return message.content.filter((part) => part.type === "text").map((part) => part.text).join("");
  }
  return "";
}

/**
 * Starts a loopback Chat Completions server. `respond(body, request)` returns
 * an array of chunks (streamed as SSE) or a Response-like `{status, body}`.
 */
export async function startChatCompletionsServer(respond) {
  const requests = [];
  const server = createServer(async (request, response) => {
    let raw = "";
    for await (const chunk of request) raw += chunk;
    const body = raw ? JSON.parse(raw) : null;
    requests.push({ method: request.method, path: request.url, headers: request.headers, body });
    if (request.method !== "POST" || request.url !== "/v1/chat/completions") {
      response.writeHead(404).end("unexpected endpoint");
      return;
    }
    const result = await respond(body, request);
    if (Array.isArray(result)) {
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.end(sseFrames(result));
      return;
    }
    response.writeHead(result.status, { "content-type": "application/json" });
    response.end(result.body);
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}/v1`,
    requests,
    close: () => {
      server.closeAllConnections();
      return new Promise((resolve) => server.close(resolve));
    },
  };
}
