#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { deltaChunk, providerOptions, startChatCompletionsServer, textChunks } from "./fixtures/chat-completions.mjs";

const sourceBackend = process.argv[2] || "native";
const targetBackend = process.argv[3] || "wasm";
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libreirin.node");
const wasm = await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm"));
const pngData = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
// Checkpoints must carry transcript, reasoning replay, and images across
// backends so the restored request is byte-for-byte continuable.
for (const shape of ["plain", "reasoning-text", "reasoning-only", "image"]) {
  let modelRequests = 0;
  const remembered = shape === "reasoning-only" ? "Done." : "remembered value";
  const model = shape === "image" ? "vision-model" : "checkpoint-model";
  const server = await startChatCompletionsServer((payload) => {
    modelRequests += 1;
    if (modelRequests === 1) {
      const chunks = [];
      if (shape !== "plain") chunks.push(deltaChunk(model, { role: "assistant", reasoning_content: "Retain this context." }));
      if (shape !== "reasoning-only") chunks.push(deltaChunk(model, { content: remembered }));
      chunks.push(deltaChunk(model, {}, "stop"));
      return chunks;
    }
    assert.equal(modelRequests, 2, "unexpected extra model request");
    const body = JSON.stringify(payload);
    assert.ok(body.includes("store this context"), "restored request omitted the prior user turn");
    if (shape === "image") {
      const images = payload.messages
        .filter((message) => message.role === "user" && Array.isArray(message.content))
        .flatMap((message) => message.content)
        .filter((part) => part.type === "image_url");
      assert.deepEqual(images, [{ type: "image_url", image_url: { url: `data:image/png;base64,${pngData}` } }], "restored request omitted the prior image");
    }
    const assistants = payload.messages.filter((message) => message.role === "assistant");
    if (shape === "reasoning-only") {
      assert.equal(assistants.length, 1);
    } else {
      assert.equal(assistants.filter((message) => message.content === remembered).length, 1, "restored answer must appear exactly once");
    }
    if (shape !== "plain") {
      assert.equal(assistants.filter((message) => message.reasoning_content === "Retain this context.").length, 1, "restored reasoning must appear exactly once");
    }
    return textChunks(model, "restored");
  });

  const options = (backend, checkpoint) => ({
    backend,
    nativeAddon: addon,
    ...(backend === "wasm" ? { wasm } : {}),
    ...(checkpoint ? { checkpoint } : {}),
    ...providerOptions(server.baseUrl, model, {
      model_metadata: { [model]: { supports_tool_use: true, supports_vision: shape === "image" } },
    }),
  });

  let source;
  let target;
  try {
    source = await createReirinAgent(options(sourceBackend));
    const first = source.prompt(shape === "image"
      ? [{ type: "text", text: "store this context" }, { type: "image", data: pngData, mimeType: "image/png" }]
      : "store this context");
    for await (const _ of first) {}
    assert.equal((await first.result).stopReason, "end_turn");
    const checkpoint = await source.checkpoint();
    assert.ok(checkpoint instanceof Uint8Array && checkpoint.length > 48);
    assert.equal(await source.close(), undefined);
    source = null;

    target = await createReirinAgent(options(targetBackend, checkpoint));
    const second = target.prompt("continue");
    let text = "";
    for await (const update of second) {
      if (update.type === "text_delta") text += update.delta;
    }
    assert.equal(text.trim(), "restored");
    assert.equal((await second.result).stopReason, "end_turn");
    assert.equal(await target.close(), undefined);
    target = null;
    assert.equal(modelRequests, 2);
    console.log(`checkpoint integration passed: ${sourceBackend} -> ${targetBackend} (${shape})`);
  } finally {
    await source?.close().catch(() => {});
    await target?.close().catch(() => {});
    await server.close();
  }
}
