#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { providerOptions, startChatCompletionsServer, toolChunks } from "./fixtures/chat-completions.mjs";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const server = await startChatCompletionsServer(() => toolChunks("late-model", "late", {}, "late_1"));

async function withTimeout(promise) {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error("cancel timed out")), 5000);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

async function exerciseLateSettlement(closeBeforeSettle) {
  let toolStartedResolve;
  const toolStarted = new Promise((resolveStarted) => { toolStartedResolve = resolveStarted; });
  let toolResolve;
  let toolSettled = false;
  const settleTool = () => {
    if (toolSettled) return;
    toolSettled = true;
    toolResolve?.("late result");
  };
  let toolSignalAborted = false;
  const events = [];
  const unhandledRejections = [];
  const recordUnhandled = (error) => unhandledRejections.push(error);
  process.on("unhandledRejection", recordUnhandled);

  let agent;
  try {
    agent = await createReirinAgent({
      backend: "native",
      nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node"),
      fetch(input, init) {
        assert.equal(input, `${server.baseUrl}/chat/completions`);
        return fetch(input, init);
      },
      onEvent(event) { events.push(event); },
      tools: [{
        name: "late",
        description: "Resolve after cancellation",
        inputSchema: { type: "object", properties: {} },
        execute(_input, { signal }) {
          toolStartedResolve();
          signal.addEventListener("abort", () => { toolSignalAborted = true; }, { once: true });
          return new Promise((resolveTool) => { toolResolve = resolveTool; });
        },
      }],
      ...providerOptions(server.baseUrl, "late-model"),
    });

    const controller = new AbortController();
    const turn = agent.prompt("wait", { signal: controller.signal });
    await toolStarted;
    controller.abort();
    const result = await withTimeout(turn.result);
    assert.equal(result.stopReason, "cancelled");
    assert.equal(toolSignalAborted, true);

    if (closeBeforeSettle) await agent.close();
    const sendsBeforeSettle = events.filter((event) => event.type === "acp.send").length;
    settleTool();
    await new Promise((resolveWait) => setTimeout(resolveWait, 50));

    assert.deepEqual(unhandledRejections, []);
    assert.equal(events.filter((event) => event.type === "acp.send").length, sendsBeforeSettle);
    if (!closeBeforeSettle) await agent.close();
  } finally {
    settleTool();
    await agent?.close().catch(() => {});
    process.off("unhandledRejection", recordUnhandled);
  }
}

try {
  await exerciseLateSettlement(false);
  await exerciseLateSettlement(true);
  assert.deepEqual(server.requests.map(({ method, path }) => `${method} ${path}`), Array(2).fill("POST /v1/chat/completions"));
  console.log("native late host-tool completions stayed inert after cancellation and close");
} finally {
  await server.close();
}
