#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent, supportsJspi } from "../node.js";
import { providerOptions, textResponse } from "./fixtures/chat-completions.mjs";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) {
  throw new Error("usage: test-agent-images.mjs [native|wasm]");
}
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const encoded = new TextEncoder();
// A real 1x1 PNG, plus a helper that builds a PNG-sniffable payload with an
// exact base64 length for limit probing (the kernel sniffs magic bytes only).
const pngData = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
function pngWithEncodedLength(encodedLength) {
  assert.equal(encodedLength % 4, 0);
  const raw = Buffer.alloc((encodedLength / 4) * 3);
  Buffer.from(pngData, "base64").copy(raw);
  return raw.toString("base64");
}
const visionModel = "vision-model";
const providerSettings = providerOptions("http://127.0.0.1:9/v1", visionModel, {
  model_metadata: {
    "plain-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true, supports_vision: false },
  },
});

function mockProvider() {
  const state = { chatBodies: [] };
  const fetch = async (_url, init = {}) => {
    state.chatBodies.push(JSON.parse(new TextDecoder().decode(init.body)));
    return textResponse(visionModel, "ok");
  };
  return { state, fetch };
}

const baseOptions = {
  backend,
  ...providerSettings,
  ...(backend === "native"
    ? { nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node") }
    : { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm")) }),
};
const createAgent = (provider, overrides = {}) =>
  createReirinAgent({ ...baseOptions, fetch: provider.fetch, ...overrides });

async function runPrompt(agent, input) {
  const turn = agent.prompt(input);
  for await (const _ of turn) {}
  return turn.result;
}

function userParts(body) {
  return body.messages
    .filter((message) => message.role === "user" && Array.isArray(message.content))
    .flatMap((message) => message.content);
}

function imageParts(body) {
  return userParts(body).filter((part) => part.type === "image_url");
}

const expectedImage = [{ type: "image_url", image_url: { url: `data:image/png;base64,${pngData}` } }];

// An image block reaches an image-capable model as an image_url data part,
// alongside the text and its placeholder.
{
  const provider = mockProvider();
  const agent = await createAgent(provider);
  const result = await runPrompt(agent, [
    { type: "text", text: "what is in this image?" },
    { type: "image", data: pngData, mimeType: "image/png" },
  ]);
  assert.equal(result.stopReason, "end_turn");
  assert.equal(provider.state.chatBodies.length, 1);
  const body = provider.state.chatBodies[0];
  assert.deepEqual(imageParts(body), expectedImage);
  const text = userParts(body)
    .filter((part) => part.type === "text")
    .map((part) => part.text)
    .join("\n");
  assert.match(text, /what is in this image\?/);
  await agent.close();
}

// A pure-image prompt is valid; the placeholder keeps the turn non-empty.
{
  const provider = mockProvider();
  const agent = await createAgent(provider);
  const result = await runPrompt(agent, [{ type: "image", data: pngData, mimeType: "image/png" }]);
  assert.equal(result.stopReason, "end_turn");
  assert.equal(imageParts(provider.state.chatBodies[0]).length, 1);
  await agent.close();
}

// A model without advertised image input never receives the request; the turn
// fails with the explicit notice instead of crashing or sending the image.
{
  const provider = mockProvider();
  const agent = await createAgent(provider, { model: "local:plain-model" });
  const turn = agent.prompt([{ type: "image", data: pngData, mimeType: "image/png" }]);
  await assert.rejects(turn.result, /Image prompts are unavailable for the selected model/);
  assert.equal(provider.state.chatBodies.length, 0);
  await agent.close();
}

// A model without configured metadata cannot confirm image support: same
// explicit failure, still no image bytes on the wire.
{
  const provider = mockProvider();
  const agent = await createAgent(provider, { model: "local:unlisted-model" });
  const turn = agent.prompt([{ type: "image", data: pngData, mimeType: "image/png" }]);
  await assert.rejects(turn.result, /Image prompts are unavailable for the selected model/);
  assert.equal(provider.state.chatBodies.length, 0);
  await agent.close();
}

// Checkpoint/restore round-trips prompt images inside the checkpoint bound:
// the restored agent re-sends the same bytes on the next turn.
{
  const provider = mockProvider();
  const first = await createAgent(provider);
  const initial = await runPrompt(first, [
    { type: "text", text: "remember this image" },
    { type: "image", data: pngData, mimeType: "image/png" },
  ]);
  assert.equal(initial.stopReason, "end_turn");
  const checkpoint = await first.checkpoint();
  await first.close();

  const restored = await createAgent(provider, { checkpoint });
  const followup = await runPrompt(restored, "describe it again");
  assert.equal(followup.stopReason, "end_turn");
  assert.equal(provider.state.chatBodies.length, 2);
  assert.deepEqual(imageParts(provider.state.chatBodies[1]), expectedImage);
  await restored.close();
}

// SDK-side limits reject synchronously with typed errors naming the bound,
// before any runtime or network work.
{
  const provider = mockProvider();
  const agent = await createAgent(provider);

  assert.throws(
    () => agent.prompt([{ type: "image", data: "", mimeType: "image/png" }]),
    (error) => error instanceof TypeError && /requires base64 data/.test(error.message),
  );
  assert.throws(
    () => agent.prompt([{ type: "image", data: pngData }]),
    (error) => error instanceof TypeError && /requires a mimeType/.test(error.message),
  );
  assert.throws(
    () => agent.prompt([{ type: "image", data: 42, mimeType: "image/png" }]),
    (error) => error instanceof TypeError && /requires base64 data/.test(error.message),
  );

  const overSized = pngWithEncodedLength(5 * 1024 * 1024 + 4);
  assert.throws(
    () => agent.prompt([{ type: "image", data: overSized, mimeType: "image/png" }]),
    (error) => error instanceof RangeError && /per-image libreirin limit/.test(error.message),
  );

  const nine = Array.from({ length: 9 }, () => ({ type: "image", data: pngData, mimeType: "image/png" }));
  assert.throws(
    () => agent.prompt(nine),
    (error) => error instanceof RangeError && /more than 8 images/.test(error.message),
  );

  const half = pngWithEncodedLength(Math.floor(4.25 * 1024 * 1024));
  assert.throws(
    () => agent.prompt([
      { type: "image", data: half, mimeType: "image/png" },
      { type: "image", data: half, mimeType: "image/png" },
    ]),
    (error) => error instanceof RangeError && /frame limit/.test(error.message),
  );

  // Exactly 8 MiB of image data passes the image budgets but crosses the
  // core's 8 MiB ACP frame limit once the envelope is added, so the SDK
  // rejects the prompt itself instead of emitting a frame the core must drop.
  const quarter = pngWithEncodedLength(4 * 1024 * 1024);
  assert.throws(
    () => agent.prompt([
      { type: "text", text: "boundary" },
      { type: "image", data: quarter, mimeType: "image/png" },
      { type: "image", data: quarter, mimeType: "image/png" },
    ]),
    (error) => error instanceof RangeError && /frame limit/.test(error.message),
  );
  // The same frame bound applies to text-only prompts on both backends.
  assert.throws(
    () => agent.prompt("x".repeat(9 * 1024 * 1024)),
    (error) => error instanceof RangeError && /frame limit/.test(error.message),
  );

  assert.equal(provider.state.chatBodies.length, 0);
  await agent.close();
}

// Kernel-side content validation stays authoritative: non-canonical base64 and
// a sniffed media type that contradicts the declaration fail the turn with a
// typed error rather than reaching the model.
{
  const provider = mockProvider();
  const agent = await createAgent(provider);
  const badBase64 = agent.prompt([{ type: "image", data: "aGVsbG8", mimeType: "image/png" }]);
  await assert.rejects(badBase64.result, /Invalid image prompt block/);
  const jpegBytes = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 4]).toString("base64");
  const mismatch = agent.prompt([{ type: "image", data: jpegBytes, mimeType: "image/png" }]);
  await assert.rejects(mismatch.result, /Invalid image prompt block/);
  assert.equal(provider.state.chatBodies.length, 0);
  await agent.close();
}

console.log(`${backend} agent image prompts passed`);
