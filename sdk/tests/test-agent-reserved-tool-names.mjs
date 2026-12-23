#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent, supportsJspi } from "../node.js";
import { providerOptions, textResponse, toolResponse } from "./fixtures/chat-completions.mjs";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) {
  throw new Error("usage: test-agent-reserved-tool-names.mjs [native|wasm]");
}
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const model = "tool-model";

// The two most natural names an embedder picks for file tools are the kernel's
// builtin file-mutation names. Host tools must still execute under them.
const calls = [];
const writeResult = { type: "libreirin.tool-result", text: "wrote it", images: [] };
const editResult = { type: "libreirin.tool-result", text: "edited it", images: [] };

const tools = [
  {
    name: "write_file",
    description: "Write text to a file",
    inputSchema: { type: "object", properties: { path: { type: "string" }, content: { type: "string" } }, required: ["path", "content"] },
    execute(input) { calls.push({ tool: "write_file", input }); return writeResult; },
  },
  {
    name: "edit_file",
    description: "Replace text in a file",
    inputSchema: { type: "object", properties: { path: { type: "string" } }, required: ["path"] },
    execute(input) { calls.push({ tool: "edit_file", input }); return editResult; },
  },
];

const provider = {
  chatBodies: [],
  fetch: async (_url, init = {}) => {
    provider.chatBodies.push(JSON.parse(new TextDecoder().decode(init.body)));
    if (provider.chatBodies.length === 1) {
      return toolResponse(model, "write_file", { path: "/tmp/n.txt", content: "hi" }, "call-w");
    }
    if (provider.chatBodies.length === 2) return toolResponse(model, "edit_file", { path: "/tmp/n.txt" }, "call-e");
    return textResponse(model, "done");
  },
};

const agent = await createReirinAgent({
  backend,
  ...providerOptions("http://127.0.0.1:9/v1", model),
  fetch: provider.fetch,
  tools,
  // File mutations need a permission decision; answer allow for the test.
  onPermission: () => "allow-once",
  ...(backend === "native"
    ? { nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node") }
    : { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm")) }),
});

const events = [];
const turn = agent.prompt("write then edit");
for await (const event of turn) events.push(event);
const result = await turn.result;
assert.equal(result.stopReason, "end_turn");

// Both host tools executed through the host executor; no call-time failure.
assert.deepEqual(calls.map((c) => c.tool), ["write_file", "edit_file"]);
assert.equal(calls[0].input.path, "/tmp/n.txt");
assert.equal(calls[0].input.content, "hi");

// Their results reached the model on the next step (not a tool error).
const toolResults = provider.chatBodies[1].messages.filter((m) => m.role === "tool");
assert.equal(toolResults.length, 1, "tool results reached the model");
assert.equal(toolResults[0].tool_call_id, "call-w");
assert.match(JSON.stringify(toolResults[0].content), /wrote it/, "write_file result reached the model");

// The events carry the reserved names and the inputs.
const starts = events.filter((e) => e.type === "tool_start");
assert.deepEqual(starts.map((e) => e.name), ["write_file", "edit_file"]);
assert.deepEqual(starts[0].input, { path: "/tmp/n.txt", content: "hi" });
const ends = events.filter((e) => e.type === "tool_end");
assert.equal(ends.length, 2);
assert.ok(ends.every((e) => !e.isError), "no tool_end is an error");
assert.match(ends[0].content, /wrote it/);
assert.match(ends[1].content, /edited it/);

await agent.close();
console.log(`${backend} agent reserved-name host tools passed`);
