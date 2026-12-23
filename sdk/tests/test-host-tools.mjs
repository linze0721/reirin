#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { providerOptions, startChatCompletionsServer, textChunks, toolChunks } from "./fixtures/chat-completions.mjs";

const backend = process.argv[2] || "native";
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libreirin.node");
const wasmPath = resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm");
const model = "tool-model";
let modelRequests = 0;
let toolCalls = 0;
const sdkEvents = [];

const server = await startChatCompletionsServer((payload) => {
  modelRequests += 1;
  if (modelRequests === 1) {
    const lookup = payload.tools?.find((tool) => tool.function?.name === "lookup");
    assert.ok(lookup, `host tool was not advertised to the model: ${JSON.stringify(payload.tools)}`);
    assert.equal(lookup.function.parameters.properties.key.type, "string");
    return toolChunks(model, "lookup", { key: "alpha" }, "call_1");
  }
  assert.equal(modelRequests, 2);
  const body = JSON.stringify(payload);
  assert.ok(body.includes("value:alpha"), `host tool result did not reach the next model step: ${body}`);
  return textChunks(model, "done");
});

let agent;
try {
  agent = await createReirinAgent({
    backend,
    nativeAddon: addon,
    ...(backend === "wasm" ? { wasm: await readFile(wasmPath) } : {}),
    onEvent(event) { sdkEvents.push(event); },
    ...providerOptions(server.baseUrl, model),
    tools: [{
      name: "lookup",
      description: "Look up a value by key.",
      inputSchema: {
        type: "object",
        properties: { key: { type: "string" } },
        required: ["key"],
        additionalProperties: false,
      },
      async execute(input, { signal }) {
        assert.equal(signal.aborted, false);
        toolCalls += 1;
        return `value:${input.key}`;
      },
    }],
  });
  const initialize = sdkEvents.find((event) => event.type === "acp.send" && event.message?.method === "initialize");
  assert.equal(initialize?.message.params.clientCapabilities.libreirin.tools[0].name, "lookup");
  const turn = agent.prompt("use lookup");
  let text = "";
  for await (const update of turn) {
    if (update.type === "text_delta") text += update.delta;
  }
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.equal(text.trim(), "done");
  assert.equal(toolCalls, 1);
  assert.equal(modelRequests, 2);
  assert.equal(await agent.close(), undefined);
  agent = null;
  console.log(`${backend} host tool integration passed`);
} finally {
  await agent?.close().catch(() => {});
  await server.close();
}
