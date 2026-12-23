#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent, supportsJspi } from "../node.js";
import { fakeProviderKey, providerOptions, sseFrames, textChunks } from "./fixtures/chat-completions.mjs";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) {
  throw new Error("usage: test-agent-request-context.mjs [native|wasm]");
}
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const model = "request-context-model";
const baseUrl = "http://127.0.0.1:9/v1";
const requestUrls = [];
const requestMethods = [];
const requestBodies = [];
const requestHeaders = [];
const sdkEvents = [];
const decoder = new TextDecoder();

const providerFetch = async (url, init = {}) => {
  requestUrls.push(String(url));
  requestMethods.push(init.method ?? "GET");
  requestHeaders.push(new Headers(init.headers));
  requestBodies.push(JSON.parse(
    typeof init.body === "string" ? init.body : decoder.decode(init.body),
  ));
  return new Response(sseFrames(textChunks(model, "ok")), {
    status: 200,
    headers: { "content-type": "text/event-stream", "x-request-id": "req-request-context" },
  });
};

const backendOptions = {
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node"),
  ...(backend === "wasm"
    ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm")) }
    : {}),
};

async function capture(instructions, prompt) {
  const agent = await createReirinAgent({
    ...backendOptions,
    ...providerOptions(baseUrl, model),
    fetch: providerFetch,
    onEvent(event) { sdkEvents.push(event); },
    ...(instructions === undefined ? {} : { instructions }),
  });
  try {
    const turn = agent.prompt(prompt);
    for await (const _ of turn) {}
    assert.equal((await turn.result).stopReason, "end_turn");
  } finally {
    await agent.close();
  }
}

function systemText(payload) {
  assert.ok(Array.isArray(payload.messages), "provider request must contain messages");
  return payload.messages
    .filter((message) => message.role === "system")
    .map((message) => message.content);
}

await capture(undefined, "NO_INSTRUCTIONS_REQUEST");
await capture("HOST_INSTRUCTIONS_ONLY", "HOST_INSTRUCTIONS_REQUEST");

assert.deepEqual(requestMethods, ["POST", "POST"], "configured model metadata needs no catalog request");
assert.deepEqual(requestUrls, [`${baseUrl}/chat/completions`, `${baseUrl}/chat/completions`]);
const transportStarts = sdkEvents.filter((event) => event.type === "transport.start");
const transportResponses = sdkEvents.filter((event) => event.type === "transport.response");
assert.deepEqual(transportStarts.map((event) => [event.method, event.attempt]), [["POST", 1], ["POST", 1]]);
assert.deepEqual(transportResponses.map((event) => event.attempt), [1, 1]);
for (const event of transportStarts) {
  assert.equal(event.endpoint, `${baseUrl}/chat/completions`);
  assert.equal(event.model, `local:${model}`);
}
for (const event of transportResponses) {
  assert.equal(event.status, 200);
  assert.ok(event.elapsedMs >= 0);
  assert.equal(event.requestId, "req-request-context");
  assert.equal(event.model, `local:${model}`);
}
assert.doesNotMatch(JSON.stringify(sdkEvents), new RegExp(fakeProviderKey), "transport diagnostics must not expose credentials");
for (const headers of requestHeaders) {
  assert.equal(headers.get("authorization"), `Bearer ${fakeProviderKey}`, "the host attaches the configured credential");
}
for (const body of requestBodies) {
  assert.equal(body.model, model);
  assert.doesNotMatch(JSON.stringify(body), new RegExp(fakeProviderKey), "credentials never enter the request body");
}
assert.deepEqual(systemText(requestBodies[0]), [], "omitted instructions must not add hidden system context");
assert.deepEqual(systemText(requestBodies[1]), ["HOST_INSTRUCTIONS_ONLY"], "host instructions must be the complete system context");
assert.match(JSON.stringify(requestBodies[0]), /NO_INSTRUCTIONS_REQUEST/);
assert.match(JSON.stringify(requestBodies[1]), /HOST_INSTRUCTIONS_REQUEST/);

console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent request context passed`);
