#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import xtermHeadless from "@xterm/headless";
import { createReirinTerminal, supportsJspi, xtermAdapter } from "../node.js";
import { deltaChunk, fakeProviderKey, providerOptions, sseData, sseDone } from "../tests/fixtures/chat-completions.mjs";

const { Terminal } = xtermHeadless;

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const defaultWasm = resolve(scriptDir, "../../zig-out/bin/reirin-term.wasm");
const wasmPath = resolve(process.argv[2] || defaultWasm);

if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run through: npm run test:term");
  process.exit(2);
}

const terminal = new Terminal({ cols: 96, rows: 30, allowProposedApi: true });
const config = new Map([
  ["model", "headless-model"],
  ["mode", "plan"],
]);
const events = [];
const encoded = new TextEncoder();
let requestedModel;
let requestAuthorization;
let firstChunkAt;
const startedAt = performance.now();
const mockFetch = async (_url, init) => {
  requestAuthorization = new Headers(init.headers).get("authorization");
  requestedModel = JSON.parse(new TextDecoder().decode(init.body)).model;
  return new Response(new ReadableStream({
    async start(controller) {
      firstChunkAt = performance.now();
      controller.enqueue(encoded.encode(sseData(deltaChunk(requestedModel, { role: "assistant", content: "streamed" }))));
      await new Promise((resolve) => setTimeout(resolve, 20));
      controller.enqueue(encoded.encode(sseData(deltaChunk(requestedModel, { content: " response" }))));
      controller.enqueue(encoded.encode(sseData(deltaChunk(requestedModel, {}, "stop"))));
      controller.enqueue(encoded.encode(sseDone));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
};
const runtime = await createReirinTerminal({
  backend: "wasm",
  wasm: await readFile(wasmPath),
  terminal: xtermAdapter(terminal),
  configStore: {
    get(id) { return config.get(id) ?? null; },
    set(id, value) { config.set(id, value); },
  },
  ...providerOptions("http://127.0.0.1:9/v1", "headless-model", {
    model_metadata: { "accepted-model": { context_window: 128000, max_output_tokens: 8192 } },
  }),
  fetch: mockFetch,
  onEvent(event) { events.push(event); },
});
const flushTerminal = () => new Promise((resolve) => terminal.write("", resolve));
const readGrid = () => {
  const lines = [];
  const buffer = terminal.buffer.active;
  for (let row = 0; row < buffer.length; row++) lines.push(buffer.getLine(row)?.translateToString(true) ?? "");
  return lines.join("\n");
};
const startupDeadline = performance.now() + 5000;
while (!readGrid().includes("reirin")) {
  await flushTerminal();
  if (performance.now() >= startupDeadline) throw new Error(`timed out waiting for reirin-term startup:\n${readGrid()}`);
  await new Promise((resolve) => setTimeout(resolve, 10));
}
runtime.write("/model accepted-model\r");
const modelDeadline = performance.now() + 5000;
while (!(events.some((event) => event.type === "config.changed" && event.configId === "model") &&
  config.get("model") === "accepted-model")) {
  if (performance.now() >= modelDeadline) throw new Error(`timed out waiting for model change:\n${readGrid()}`);
  await new Promise((resolve) => setTimeout(resolve, 10));
}
runtime.write("/permissions auto\r");
const modeDeadline = performance.now() + 5000;
while (!(events.some((event) => event.type === "config.changed" && event.configId === "mode") &&
  config.get("mode") === "code")) {
  if (performance.now() >= modeDeadline) throw new Error(`timed out waiting for mode change:\n${readGrid()}`);
  await new Promise((resolve) => setTimeout(resolve, 10));
}
runtime.write("finished\r");
const streamDeadline = performance.now() + 5000;
while (!readGrid().includes("streamed response")) {
  await flushTerminal();
  if (performance.now() >= streamDeadline) throw new Error(`timed out waiting for rendered reirin-term stream; requestedModel=${requestedModel}; events=${JSON.stringify(events)}:\n${readGrid()}`);
  await new Promise((resolve) => setTimeout(resolve, 10));
}
await flushTerminal();
const grid = readGrid();
runtime.write("/exit\r");

const exitCode = await Promise.race([
  runtime.exited,
  new Promise((_, reject) => setTimeout(() => reject(new Error("timed out waiting for reirin-term exit")), 5000)),
]);

if (exitCode !== 0) throw new Error(`reirin-term exited with code ${exitCode}`);
if (!grid.includes("reirin")) throw new Error(`shared reirin welcome frame was not visible in xterm grid:\n${grid}`);
if (!grid.includes("Type a request below to get started.")) throw new Error(`shared reirin welcome guidance was not visible in xterm grid:\n${grid}`);
if (terminal.buffer.active.baseY !== 0 || terminal.buffer.active.viewportY !== 0) {
  throw new Error(`fresh xterm startup created blank scrollback: baseY=${terminal.buffer.active.baseY}, viewportY=${terminal.buffer.active.viewportY}`);
}
if (!events.some((event) => event.type === "terminal.size" && event.cols === 96 && event.rows === 30)) throw new Error("terminal.size event did not report headless xterm geometry");
if (config.get("model") !== "accepted-model") throw new Error("accepted terminal model was not persisted through configStore");
if (!events.some((event) => event.type === "config.changed" && event.configId === "model" && event.value === "accepted-model" && event.source === "terminal")) throw new Error("terminal model command did not emit config.changed");
if (config.get("mode") !== "code") throw new Error("accepted terminal mode was not persisted through configStore");
if (!events.some((event) => event.type === "config.changed" && event.configId === "mode" && event.value === "code" && event.source === "terminal")) throw new Error("terminal mode command did not emit config.changed");
if (events.filter((event) => event.type === "config.changed" && event.configId === "model").length !== 1) throw new Error("accepted model was persisted more than once");
if (events.filter((event) => event.type === "config.changed" && event.configId === "mode").length !== 1) throw new Error("accepted mode was persisted more than once");
if (!grid.includes("streamed response")) throw new Error(`terminal prompt did not render streamed provider text:\n${grid}`);
if (requestedModel !== "accepted-model") throw new Error(`terminal prompt used unexpected accepted model: ${requestedModel}`);
assert.equal(requestAuthorization, `Bearer ${fakeProviderKey}`);
if (!(firstChunkAt >= startedAt)) throw new Error("terminal fetch did not produce a first stream chunk");

console.log("headless xterm smoke passed: shared reirin frame used the 96x30 host cell grid");
