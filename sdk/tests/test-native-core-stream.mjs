#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { providerOptions, sseFrames, textChunks } from "./fixtures/chat-completions.mjs";

const events = [];
const unicodeText = "\u{1f600}界".repeat(200_000);
const model = "test-model";
const delta = (content) => `data: ${JSON.stringify({ choices: [{ index: 0, delta: { content }, finish_reason: null }] })}\n\n`;
const stop = `data: ${JSON.stringify({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`;
let requestCount = 0;
let firstResponse;
let firstConnectionClosedResolve;
const firstConnectionClosed = new Promise((resolveClosed) => { firstConnectionClosedResolve = resolveClosed; });
const server = createServer((request, response) => {
  if (request.method !== "POST" || request.url !== "/v1/chat/completions") {
    response.writeHead(404).end();
    return;
  }
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", () => {
    requestCount += 1;
    const payload = JSON.parse(body);
    assert.ok(payload);
    assert.deepEqual(
      (payload.tools || []).map((tool) => tool.function?.name).sort(),
      ["record_decision", "set_done_condition"],
      "N-API core without host tools must advertise only pure-state root evidence tools",
    );
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (requestCount >= 4) {
      response.end(delta("x").repeat(1000) + stop + "data: [DONE]\n\n");
      return;
    }
    if (requestCount === 1) {
      firstResponse = response;
      response.on("close", () => {
        events.push("first-connection-close");
        firstConnectionClosedResolve();
      });
      // [DONE] is the Chat Completions terminal; the connection stays open.
      response.write(sseFrames(textChunks(model, "native one")));
      events.push("first-finish-sent");
      return;
    }
    if (requestCount === 3) {
      // Chat Completions caps each SSE event at 1 MiB; split on code-point boundaries.
      const piece = "\u{1f600}界".repeat(50_000);
      response.end(delta(piece).repeat(unicodeText.length / piece.length) + stop + "data: [DONE]\n\n");
      return;
    }
    assert.equal(requestCount, 2, "unexpected provider request");
    response.end(sseFrames(textChunks(model, "native two")));
  });
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
const { port } = server.address();

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libreirin.node"));
const timeout = (label, ms = 5000) => new Promise((_, reject) => {
  const timer = setTimeout(() => reject(new Error(`timed out waiting for ${label}`)), ms);
  timer.unref();
});
let agent;
try {
  let fetchCalls = 0;
  let firstAbortResolve;
  const firstAbort = new Promise((resolveAbort) => { firstAbortResolve = resolveAbort; });
  agent = await createReirinAgent({
    nativeAddon: addon,
    backend: "native",
    async fetch(input, init) {
      assert.equal(init.method, "POST");
      fetchCalls += 1;
      const first = fetchCalls === 1;
      if (first) {
        init.signal.addEventListener("abort", () => {
          events.push("first-abort");
          firstAbortResolve();
        }, { once: true });
      } else if (fetchCalls === 2) {
        events.push("second-fetch");
      }
      const response = await fetch(input, init);
      if (!first) return response;
      const reader = response.body.getReader();
      return new Response(new ReadableStream({
        async pull(controller) {
          try {
            const chunk = await reader.read();
            if (chunk.done) controller.close();
            else controller.enqueue(chunk.value);
          } catch (error) {
            // Cleanup can settle after the next prompt has already become ready.
            await new Promise((resolveWait) => setTimeout(resolveWait, 25));
            controller.error(error);
          }
        },
        cancel(reason) { return reader.cancel(reason); },
      }), { status: response.status, headers: response.headers });
    },
    ...providerOptions(`http://127.0.0.1:${port}/v1`, model),
  });
  const firstTurn = agent.prompt("first native prompt");
  let firstText = "";
  for await (const update of firstTurn) {
    if (update.type === "text_delta") {
      firstText += update.delta;
    }
  }
  assert.equal(firstText.trimEnd(), "native one");
  assert.equal((await firstTurn.result).stopReason, "end_turn");
  events.push("first-turn-complete");
  assert.equal(firstResponse.writableEnded, false, "prompt one must finish at [DONE] before EOF");

  const secondTurn = agent.prompt("second native prompt");
  await Promise.race([
    Promise.any([firstAbort, firstConnectionClosed]),
    timeout("first response abort or connection close"),
  ]);
  let secondText = "";
  await Promise.race([
    (async () => {
      for await (const update of secondTurn) {
        if (update.type === "text_delta") secondText += update.delta;
      }
    })(),
    timeout("second prompt after delayed first pump cleanup"),
  ]);
  assert.equal(secondText.trimEnd(), "native two");
  assert.equal((await secondTurn.result).stopReason, "end_turn");
  assert.equal(fetchCalls, 2, "both prompts must use the Node-owned fetch option");
  const releaseEvents = [events.indexOf("first-abort"), events.indexOf("first-connection-close")]
    .filter((index) => index >= 0);
  assert.ok(releaseEvents.length > 0, "the first response must be aborted or closed");
  assert.ok(events.indexOf("second-fetch") > Math.min(...releaseEvents), "request two must start after response one releases the pump slot");
  const unicodeTurn = agent.prompt("large Unicode response");
  let unicodeOutput = "";
  for await (const update of unicodeTurn) if (update.type === "text_delta") unicodeOutput += update.delta;
  assert.equal((await unicodeTurn.result).stopReason, "end_turn");
  assert.ok(unicodeOutput === unicodeText, "native drain boundaries must preserve every UTF-8 character");
  for (let batch = 0; batch < 20; batch++) {
    const burst = agent.prompt(`stream burst ${batch}`);
    let deltas = 0;
    await Promise.race([
      (async () => {
        for await (const event of burst) if (event.type === "text_delta") {
          assert.equal(event.delta, "x");
          deltas++;
        }
        assert.equal((await burst.result).stopReason, "end_turn");
      })(),
      timeout("stream burst readiness"),
    ]);
    assert.equal(deltas, 1000);
  }
  assert.equal(requestCount, 23);
  assert.equal(await agent.close(), undefined);
  agent = null;
  console.log("native core stream passed: split terminal tail, matching abort, prompt reuse, and graceful close");
} finally {
  await agent?.close().catch(() => {});
  firstResponse?.destroy();
  server.closeAllConnections();
  await new Promise((resolveClose) => server.close(resolveClose));
}
