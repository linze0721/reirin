#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent, supportsJspi } from "../node.js";
import { deltaChunk, providerOptions, sseData, sseDone } from "./fixtures/chat-completions.mjs";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) {
  throw new Error("usage: test-agent-transport-retry.mjs [native|wasm]");
}
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const encoded = new TextEncoder();
const events = [];
let fetchCalls = 0;
const model = "transport-retry-model";
const provider = providerOptions("http://127.0.0.1:9/v1", model);
const fetchOnceThenSucceed = async (_url, init) => {
  assert.equal(init.method, "POST");
  fetchCalls += 1;
  if (fetchCalls === 1) throw new TypeError("injected host transport failure");
  const chunks = [
    encoded.encode(sseData(deltaChunk(model, { role: "assistant", content: "recovered once" }))),
    encoded.encode(sseData(deltaChunk(model, {}, "stop"))),
    encoded.encode(sseDone),
  ];
  let chunkIndex = 0;
  return new Response(new ReadableStream({
    async pull(controller) {
      if (chunkIndex > 0) await new Promise((resolveWait) => setTimeout(resolveWait, 300));
      controller.enqueue(chunks[chunkIndex++]);
      if (chunkIndex === chunks.length) controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
};

const agent = await createReirinAgent({
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node"),
  ...(backend === "wasm"
    ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm")) }
    : {}),
  fetch: fetchOnceThenSucceed,
  ...provider,
  onEvent(event) { events.push(event); },
});

try {
  const turn = agent.prompt("recover one transport failure");
  let output = "";
  for await (const event of turn) if (event.type === "text_delta") output += event.delta;
  assert.equal(output, "recovered once", "the successful retry must publish output exactly once");
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.equal(fetchCalls, 2, "libreirin must make exactly one bounded retry");
  assert.deepEqual(
    events.filter((event) => event.type === "transport.start").map((event) => [event.method, event.attempt]),
    [["POST", 1], ["POST", 2]],
  );
  assert.deepEqual(
    events.filter((event) => event.type === "transport.error").map((event) => [event.attempt, event.error]),
    [[1, "TypeError"]],
  );
  assert.deepEqual(
    events.filter((event) => event.type === "transport.retry").map((event) => [event.attempt, event.nextAttempt]),
    [[1, 2]],
  );
  assert.deepEqual(
    events.filter((event) => event.type === "transport.response").map((event) => [event.attempt, event.status]),
    [[2, 200]],
  );
  const activity = events.filter((event) => event.type === "transport.activity" && event.attempt === 2);
  assert.ok(activity.length >= 2, "streaming model response chunks must produce periodic liveness events");
  assert.ok(activity.every((event) => event.chunkBytes > 0));
  assert.ok(activity.at(-1).totalBytes > activity[0].totalBytes, "liveness byte counts must be cumulative per attempt");
  console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent transport retry passed`);
} finally {
  await agent.close();
}

const cancelEvents = [];
let cancelFetchCalls = 0;
let fetchStartedResolve;
const fetchStarted = new Promise((resolveStarted) => { fetchStartedResolve = resolveStarted; });
const cancelledAgent = await createReirinAgent({
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node"),
  ...(backend === "wasm"
    ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm")) }
    : {}),
  fetch: async (_url, init) => {
    assert.equal(init.method, "POST");
    cancelFetchCalls += 1;
    fetchStartedResolve();
    return new Promise((_, reject) => {
      init.signal.addEventListener("abort", () => reject(new DOMException("Aborted", "AbortError")), { once: true });
    });
  },
  ...provider,
  onEvent(event) { cancelEvents.push(event); },
});

try {
  const turn = cancelledAgent.prompt("cancel without retrying");
  await fetchStarted;
  turn.cancel();
  assert.equal((await turn.result).stopReason, "cancelled");
  await new Promise((resolveWait) => setTimeout(resolveWait, 350));
  assert.equal(cancelFetchCalls, 1, "cancellation must not start a retry");
  assert.deepEqual(
    cancelEvents.filter((event) => event.type === "transport.start").map((event) => [event.method, event.attempt]),
    [["POST", 1]],
  );
} finally {
  await cancelledAgent.close();
}

console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent cancellation stopped transport retry`);

const retryBoundaryEvents = [];
const retryBoundaryController = new AbortController();
let retryBoundaryFetchCalls = 0;
const retryBoundaryAgent = await createReirinAgent({
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node"),
  ...(backend === "wasm"
    ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm")) }
    : {}),
  fetch(_url, init) {
    assert.equal(init.method, "POST");
    retryBoundaryFetchCalls += 1;
    throw new TypeError("injected retry-boundary transport failure");
  },
  ...provider,
  onEvent(event) {
    retryBoundaryEvents.push(event);
    if (event.type === "transport.retry") retryBoundaryController.abort();
  },
});

try {
  const turn = retryBoundaryAgent.prompt("cancel from the retry event", {
    signal: retryBoundaryController.signal,
  });
  assert.equal((await turn.result).stopReason, "cancelled");
  assert.equal(retryBoundaryFetchCalls, 1, "cancellation from transport.retry must prevent the second fetch");
  assert.deepEqual(
    retryBoundaryEvents.filter((event) => event.type === "transport.start").map((event) => [event.method, event.attempt]),
    [["POST", 1]],
  );
} finally {
  await retryBoundaryAgent.close();
}

console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent retry-event cancellation stopped transport retry`);
