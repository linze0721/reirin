#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { deltaChunk, fakeProviderKey, providerOptions, startChatCompletionsServer } from "./fixtures/chat-completions.mjs";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const model = "minimal-model";
const server = await startChatCompletionsServer(() => [
  deltaChunk(model, { role: "assistant", reasoning_content: "think" }),
  deltaChunk(model, { content: "hello" }),
  deltaChunk(model, {}, "stop"),
  { id: "chat-sdk", model, choices: [], usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } },
]);

let agent;
try {
  agent = await createReirinAgent({
    backend: "native",
    nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node"),
    ...providerOptions(server.baseUrl, model),
  });
  assert.deepEqual(Object.keys(agent).sort(), ["checkpoint", "close", "prompt"]);
  const turn = agent.prompt("hello");
  let text = "";
  let reasoning = "";
  for await (const event of turn) {
    if (event.type === "text_delta") text += event.delta;
    if (event.type === "reasoning_delta") reasoning += event.delta;
  }
  assert.equal(text, "hello");
  assert.equal(reasoning, "think");
  assert.deepEqual(await turn.result, {
    stopReason: "end_turn",
    usage: { inputTokens: 1, outputTokens: 1 },
  });
  assert.equal(server.requests.length, 1);
  assert.equal(server.requests[0].headers.authorization, `Bearer ${fakeProviderKey}`);
  assert.equal(server.requests[0].body.model, model);
  const checkpoint = await agent.checkpoint();
  assert.ok(checkpoint instanceof Uint8Array);
  assert.equal(await agent.close(), undefined);
  assert.equal(await agent.close(), undefined);
  console.log("minimal libreirin API passed");
} finally {
  await agent?.close().catch(() => {});
  await server.close();
}
