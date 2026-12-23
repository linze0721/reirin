#!/usr/bin/env node
// One agent turn against a loopback OpenAI Chat Completions server: the core
// builds the configured request, the host attaches the credential, and the
// chat-completions reducer decodes the real HTTP stream.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent, supportsJspi } from "../node.js";
import { fakeProviderKey, lastUserText, providerOptions, startChatCompletionsServer, textChunks, toolChunks } from "./fixtures/chat-completions.mjs";

const backend = process.argv[2] || "wasm";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-agent-configured-provider.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const model = "fixture-model";
const server = await startChatCompletionsServer((body) => {
  const toolMessage = body.messages.find((message) => message.role === "tool");
  if (toolMessage) return textChunks(model, `lookup said ${toolMessage.content}`);
  if (lastUserText(body).includes("use the tool")) return toolChunks(model, "lookup", { key: "alpha" });
  return textChunks(model, "hello from chat completions");
});

const runtimeOptions = {
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node"),
  ...(backend === "wasm" ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm")) } : {}),
};

try {
  const agent = await createReirinAgent({
    ...runtimeOptions,
    ...providerOptions(server.baseUrl, model),
    tools: [{
      name: "lookup",
      description: "Look up a key",
      inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
      execute: ({ key }) => `value-for-${key}`,
    }],
  });
  try {
    let output = "";
    const turn = agent.prompt("say hello");
    for await (const event of turn) if (event.type === "text_delta") output += event.delta;
    assert.equal((await turn.result).stopReason, "end_turn");
    assert.equal(output, "hello from chat completions");

    const first = server.requests[0];
    assert.equal(first.path, "/v1/chat/completions");
    assert.equal(first.headers.authorization, `Bearer ${fakeProviderKey}`);
    assert.equal(first.headers.accept, "text/event-stream");
    assert.equal(first.body.model, model);
    assert.equal(first.body.stream, true);
    for (const request of server.requests) {
      assert.ok(!JSON.stringify(request.body).includes(fakeProviderKey), "the credential must never enter the request body");
    }

    let toolOutput = "";
    const toolTurn = agent.prompt("use the tool");
    for await (const event of toolTurn) if (event.type === "text_delta") toolOutput += event.delta;
    assert.equal((await toolTurn.result).stopReason, "end_turn");
    assert.equal(toolOutput, "lookup said value-for-alpha");
    assert.ok(server.requests.at(-2).body.tools.some((tool) => tool.function?.name === "lookup"));
  } finally {
    await agent.close();
  }

  await assert.rejects(
    createReirinAgent({ ...runtimeOptions, ...providerOptions(server.baseUrl, model), credentials: {} }),
    /credentials\.LOCAL_API_KEY is required by model/,
  );
  await assert.rejects(
    createReirinAgent({ ...runtimeOptions, ...providerOptions(server.baseUrl, model), model: "missing:model" }),
    /model names unknown provider missing/,
  );
} finally {
  await server.close();
}
console.log(`${backend} configured chat-completions agent turn passed`);
