#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { providerOptions, sseResponse, textChunks, toolChunks } from "./fixtures/chat-completions.mjs";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libreirin.node"));
const home = await mkdtemp(join(tmpdir(), "reirin-native-tool-frame-"));
const rich = { type: "libreirin.tool-result", text: '"'.repeat(3 * 1024 * 1024), images: [] };
const content = JSON.stringify({ text: rich.text, images: rich.images });
const encoded = JSON.stringify({ jsonrpc: "2.0", id: 1, result: { content, isError: false, contentType: "rich" } });
assert.ok(Buffer.byteLength(content) < 8 * 1024 * 1024);
assert.ok(Buffer.byteLength(encoded) + 1 > 8 * 1024 * 1024);
const limitError = "Host tool result exceeded the response frame limit";
let requests = 0;
let executions = 0;
let exits = 0;
const responses = [];
let agent;
const timer = setTimeout(() => assert.fail("native tool frame limit timed out"), 10_000);

try {
  agent = await createReirinAgent({
    backend: "native",
    nativeAddon: addon,
    home,
    workspaceRoot: home,
    ...providerOptions("http://127.0.0.1:9/v1", "test-model"),
    onEvent(event) {
      if (event.type === "runtime.exit") exits += 1;
      if (event.type === "acp.send" && event.message.result?.content !== undefined) {
        responses.push(event.message.result);
      }
    },
    tools: [{
      name: "escaped_result",
      description: "Return escaped text",
      inputSchema: { type: "object", properties: {} },
      execute() { executions += 1; return rich; },
    }],
    fetch(_url, init) {
      requests += 1;
      if (requests === 1) return sseResponse(toolChunks("test-model", "escaped_result", {}, "frame1"));
      assert.ok(requests <= 3);
      const payload = JSON.parse(Buffer.from(init.body).toString("utf8"));
      const results = payload.messages.filter((message) => message.role === "tool" && message.tool_call_id === "frame1");
      assert.equal(results.length, 1);
      assert.match(results[0].content, new RegExp(limitError));
      return sseResponse(textChunks("test-model", requests === 2 ? "handled error" : "still usable"));
    },
  });
  const first = agent.prompt("get escaped text");
  const events = [];
  for await (const event of first) events.push(event);
  assert.equal((await first.result).stopReason, "end_turn");
  assert.equal(events.filter((event) => event.type === "tool_end" && event.isError).length, 1);
  assert.equal(events.filter((event) => event.type === "text_delta").map((event) => event.delta).join(""), "handled error");
  assert.deepEqual(responses, [{ content: limitError, isError: true }]);

  const followup = agent.prompt("continue without replaying the tool");
  let text = "";
  for await (const event of followup) if (event.type === "text_delta") text += event.delta;
  assert.equal((await followup.result).stopReason, "end_turn");
  assert.equal(text, "still usable");
  assert.equal(requests, 3);
  assert.equal(executions, 1);
  assert.equal(responses.length, 1);
  assert.equal(exits, 0);
  console.log("native tool frame limit passed: one tool error, model continuation, reusable agent, no replay");
} finally {
  clearTimeout(timer);
  await agent?.close().catch(() => {});
  await rm(home, { recursive: true, force: true });
}
