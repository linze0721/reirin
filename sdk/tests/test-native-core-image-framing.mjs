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
const home = await mkdtemp(join(tmpdir(), "reirin-native-image-framing-"));
const signature = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=", "base64");
const image = Buffer.alloc(3.5 * 1024 * 1024 * 3 / 4);
signature.copy(image);
const data = image.toString("base64");
const images = [1, 2].map(() => ({ type: "image", mimeType: "image/png", data }));
const result = { type: "libreirin.tool-result", text: "two screenshots", images };
assert.equal(Buffer.byteLength(JSON.stringify({ text: result.text, images })), 7_340_169);
let requests = 0;
let toolCalls = 0;
let agent;
const timer = setTimeout(() => assert.fail("native image framing timed out"), 10_000);

try {
  agent = await createReirinAgent({
    backend: "native",
    nativeAddon: addon,
    home,
    workspaceRoot: home,
    // A large context window keeps the raw request budget, not context
    // capacity, as the bound exercised by the oversized prompt below.
    ...providerOptions("http://127.0.0.1:9/v1", "image-model", {
      model_metadata: {
        "image-model": { context_window: 4_000_000, max_output_tokens: 8192, supports_tool_use: true, supports_vision: true },
      },
    }),
    tools: [{
      name: "screenshots",
      description: "Take two screenshots",
      inputSchema: { type: "object", properties: {} },
      execute() {
        toolCalls += 1;
        return result;
      },
    }],
    fetch(_url, init) {
      requests += 1;
      if (requests === 1) return sseResponse(toolChunks("image-model", "screenshots", {}, "images1"));
      assert.equal(requests, 2);
      assert.ok(init.body.length < 8 * 1024 * 1024);
      assert.ok(Buffer.from(init.body).toString("base64").length > 8 * 1024 * 1024);
      const payload = JSON.parse(Buffer.from(init.body).toString("utf8"));
      const toolMessages = payload.messages.filter((message) => message.role === "tool" && message.tool_call_id === "images1");
      assert.equal(toolMessages.length, 1);
      assert.equal(typeof toolMessages[0].content, "string", "tool results must carry text only");
      const received = payload.messages
        .filter((message) => message.role === "user" && Array.isArray(message.content))
        .flatMap((message) => message.content)
        .filter((part) => part.type === "image_url")
        .map((part) => part.image_url.url);
      assert.deepEqual(received, images.map(() => `data:image/png;base64,${data}`));
      return sseResponse(textChunks("image-model", "received images"));
    },
  });
  const turn = agent.prompt("take screenshots");
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.equal(toolCalls, 1);
  assert.equal(requests, 2);

  // The retained images plus this prompt exceed the unchanged raw request budget.
  await assert.rejects(agent.prompt("x".repeat(2 * 1024 * 1024)).result, /HostStreamBackpressure/);
  assert.equal(requests, 2, "an oversized raw request must not reach host fetch");
  console.log("native image framing passed: accepted images survive base64 framing; oversized raw requests stay bounded");
} finally {
  clearTimeout(timer);
  await agent?.close();
  await rm(home, { recursive: true, force: true });
}
