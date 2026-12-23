#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent, supportsJspi } from "../node.js";
import { deltaChunk, fakeProviderKey, providerOptions, sseFrames } from "./fixtures/chat-completions.mjs";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const wasmPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm"));
if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const model = "core-model";
let fetchCalls = 0;
let requestedUrl;
let requestedAuthorization;
let requestedBody;
const mockFetch = async (url, init) => {
  fetchCalls += 1;
  requestedUrl = String(url);
  requestedAuthorization = new Headers(init.headers).get("authorization");
  requestedBody = JSON.parse(new TextDecoder().decode(init.body));
  return new Response(sseFrames([
    deltaChunk(model, { role: "assistant", content: "hello" }),
    deltaChunk(model, { content: " world" }),
    deltaChunk(model, {}, "stop"),
    { id: "chat-sdk", model, choices: [], usage: { prompt_tokens: 3, completion_tokens: 2, total_tokens: 5 } },
  ]), { status: 200, headers: { "content-type": "text/event-stream" } });
};

const agent = await createReirinAgent({
  backend: "wasm",
  wasm: await readFile(wasmPath),
  fetch: mockFetch,
  ...providerOptions("http://127.0.0.1:9/v1", model),
});
assert.deepEqual(Object.keys(agent).sort(), ["checkpoint", "close", "prompt"]);

const turn = agent.prompt([
  { type: "text", text: "say hello" },
  { type: "resource", resource: { uri: "memory://context", text: "embedded context" } },
]);
const chunks = [];
for await (const event of turn) {
  if (event.type === "text_delta") chunks.push(event.delta);
}
assert.equal(chunks.join(""), "hello world");
assert.deepEqual(await turn.result, {
  stopReason: "end_turn",
  usage: { inputTokens: 3, outputTokens: 2 },
});
assert.equal(fetchCalls, 1);
assert.equal(requestedUrl, "http://127.0.0.1:9/v1/chat/completions");
assert.equal(requestedAuthorization, `Bearer ${fakeProviderKey}`);
assert.equal(requestedBody.model, model);
assert.equal(requestedBody.stream, true);
assert.match(JSON.stringify(requestedBody.messages), /embedded context/);
assert.ok((await agent.checkpoint()).length > 48);
assert.equal(await agent.close(), undefined);
console.log("core SDK passed: minimal prompt, stream, usage, checkpoint, and close");
