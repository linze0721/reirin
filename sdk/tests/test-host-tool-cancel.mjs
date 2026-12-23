#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { providerOptions, startChatCompletionsServer, textChunks, toolChunks } from "./fixtures/chat-completions.mjs";

const backend = process.argv[2] || "native";
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
let modelRequests = 0;
let requestBodies = [];
const model = "cancel-model";
const server = await startChatCompletionsServer((body) => {
  modelRequests += 1;
  requestBodies.push(JSON.stringify(body));
  if (modelRequests > 1) return textChunks(model, "recovered");
  return toolChunks(model, "wait", {}, "cancel_1");
});

async function withTimeout(promise, label) {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(`${label} timed out`)), 5000);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

async function exerciseCancellation(settlement, closeBeforeSettle) {
  modelRequests = 0;
  requestBodies = [];
  let toolStartedResolve;
  const toolStarted = new Promise((resolveStarted) => { toolStartedResolve = resolveStarted; });
  let settleTool;
  let toolCalls = 0;
  let toolSignalAborted = false;
  const events = [];
  const unhandledRejections = [];
  const recordUnhandled = (error) => unhandledRejections.push(error);
  process.on("unhandledRejection", recordUnhandled);
  const controller = new AbortController();
  let agent;
  try {
    agent = await createReirinAgent({
      backend,
      nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node"),
      ...(backend === "wasm" ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm")) } : {}),
      traceWasi: process.env.LIBREIRIN_TRACE_WASM === "1",
      onEvent(event) {
        events.push(event);
        const message = event.message;
        const beforeTool = backend === "native"
          ? message?.method === "libreirin/tool_call"
          : message?.method === "session/update" && message.params?.update?.sessionUpdate === "tool_call";
        if (settlement === "before-start" && event.type === "acp.receive" && beforeTool) {
          controller.abort();
          toolStartedResolve();
        }
      },
      tools: [{
        name: "wait",
        description: "Wait until cancelled",
        inputSchema: { type: "object", properties: {} },
        execute(_input, { signal }) {
          toolCalls += 1;
          return new Promise((resolveTool, rejectTool) => {
            settleTool = () => settlement === "reject"
              ? rejectTool(new Error("late tool failure"))
              : resolveTool("late tool result");
            signal.addEventListener("abort", () => {
              toolSignalAborted = true;
              if (settlement === "cooperative") rejectTool(new DOMException("aborted", "AbortError"));
            }, { once: true });
            toolStartedResolve();
          });
        },
      }],
      ...providerOptions(server.baseUrl, model),
    });
    const turn = agent.prompt("wait", { signal: controller.signal });
    const drain = (async () => { for await (const _event of turn) {} })();
    await withTimeout(toolStarted, "tool start");
    controller.abort();
    const [result] = await withTimeout(Promise.all([turn.result, drain]), "cancelled turn and event stream");
    assert.equal(result.stopReason, "cancelled");
    assert.equal(toolCalls, settlement === "before-start" ? 0 : 1);
    assert.equal(toolSignalAborted, settlement !== "before-start");
    assert.equal(modelRequests, 1);

    const followup = agent.prompt("continue after cancellation");
    let text = "";
    await withTimeout((async () => {
      for await (const event of followup) if (event.type === "text_delta") text += event.delta;
      assert.equal((await followup.result).stopReason, "end_turn");
    })(), "follow-up prompt");
    assert.equal(text, "recovered");
    assert.equal(modelRequests, 2);
    assert.ok(requestBodies.every((body) => !body.includes("late tool result") && !body.includes("late tool failure")));

    if (closeBeforeSettle) await withTimeout(agent.close(), "close before tool settlement");
    const eventsBeforeSettle = events.length;
    const checkpoint = closeBeforeSettle ? null : await agent.checkpoint();
    const sendsBeforeSettle = events.filter((event) => event.type === "acp.send").length;
    settleTool?.();
    await new Promise((resolveWait) => setTimeout(resolveWait, 25));
    assert.deepEqual(unhandledRejections, []);
    assert.equal(events.filter((event) => event.type === "acp.send").length, sendsBeforeSettle);
    if (closeBeforeSettle) assert.equal(events.length, eventsBeforeSettle);
    else assert.deepEqual(await agent.checkpoint(), checkpoint);
    await withTimeout(agent.close(), "close");
    console.log(`${backend} host tool cancellation passed: ${settlement}, closeBeforeSettle=${closeBeforeSettle}`);
  } finally {
    settleTool?.();
    await withTimeout(agent?.close().catch(() => {}), "cleanup");
    process.off("unhandledRejection", recordUnhandled);
  }
}

try {
  await exerciseCancellation("cooperative", false);
  await exerciseCancellation("before-start", false);
  for (const settlement of ["resolve", "reject"]) {
    await exerciseCancellation(settlement, false);
    await exerciseCancellation(settlement, true);
  }
} finally {
  await server.close();
}
