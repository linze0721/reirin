#!/usr/bin/env node
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import xtermHeadless from "@xterm/headless";
import { createReirinTerminal, supportsJspi, xtermAdapter } from "../node.js";
import { deltaChunk, providerOptions, sseData, sseDone } from "../tests/fixtures/chat-completions.mjs";

const { Terminal } = xtermHeadless;
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const wasmPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/bin/reirin-term.wasm"));
if (!supportsJspi()) process.exit(2);

const terminal = new Terminal({ cols: 100, rows: 34, allowProposedApi: true, scrollback: 2000 });
const config = new Map([["model", "feature-model"], ["mode", "ask"]]);
const requests = [];
const clipboardWrites = [];
const encoder = new TextEncoder();
let turn = 0;
const fetch = async (url, init = {}) => {
  const body = JSON.parse(new TextDecoder().decode(init.body));
  requests.push(body);
  turn += 1;
  const response = turn === 1 ? "first answer" : "second answer";
  return new Response(new ReadableStream({
    start(controller) {
      controller.enqueue(encoder.encode(sseData(deltaChunk("feature-model", { role: "assistant", content: response }))));
      controller.enqueue(encoder.encode(sseData(deltaChunk("feature-model", {}, "stop"))));
      controller.enqueue(encoder.encode(sseDone));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
};
const stderrDecoder = new TextDecoder();
let stderrText = "";
const runtime = await createReirinTerminal({
  backend: "wasm",
  wasm: await readFile(wasmPath),
  terminal: xtermAdapter(terminal),
  ...providerOptions("http://127.0.0.1:9/v1", "feature-model", {
    model_metadata: { "other-model": { context_window: 64000, max_output_tokens: 4096, supports_tool_use: true } },
  }),
  args: ["--log-stderr", "--log-scopes", "full_transcript,full_transcript_cache,frame_schedule"],
  fetch,
  clipboard: { writeText(value) { clipboardWrites.push(value); } },
  configStore: { get(id) { return config.get(id) ?? null; }, set(id, value) { config.set(id, value); } },
  stderr(chunk) { stderrText += stderrDecoder.decode(chunk, { stream: true }); },
});
const flush = () => new Promise((resolve) => terminal.write("", resolve));
const grid = () => {
  const lines = [];
  for (let row = 0; row < terminal.buffer.active.length; row++) lines.push(terminal.buffer.active.getLine(row)?.translateToString(true) ?? "");
  return lines.join("\n");
};
async function waitFor(predicate, label) {
  const deadline = performance.now() + 5000;
  while (!predicate()) {
    await flush();
    if (performance.now() >= deadline) {
      const trace = stderrText.split("\n").slice(-50).join("\n");
      throw new Error(`timed out waiting for ${label}:\n${trace}\n${grid()}`);
    }
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}
async function command(text, expected) {
  runtime.write(`${text}\r`);
  await waitFor(() => grid().includes(expected), expected);
}

await waitFor(() => grid().includes("reirin"), "startup");
runtime.write("clipboard draft");
runtime.write("\x1b[97;9u\x1b[99;9u");
await waitFor(() => clipboardWrites.length === 1, "composer copy");
runtime.write("\x1b[120;9u");
await waitFor(() => clipboardWrites.length === 2, "composer cut");
if (clipboardWrites.some((value) => value !== "clipboard draft")) {
  throw new Error(`unexpected clipboard writes: ${JSON.stringify(clipboardWrites)}`);
}
runtime.write("undo probe\x1b[122;9u");
await command("first question", "first answer");
await command("second question", "second answer");
if (requests.length !== 2) throw new Error(`expected two provider turns, got ${requests.length}`);
const secondBody = JSON.stringify(requests[1]);
const firstBody = JSON.stringify(requests[0]);
for (const removed of ["clipboard draft", "undo probe"]) {
  if (firstBody.includes(removed)) throw new Error(`composer edit survived cut or undo: ${firstBody}`);
}
for (const expected of ["first question", "first answer", "second question"]) {
  if (!secondBody.includes(expected)) throw new Error(`second turn omitted ${expected}: ${secondBody}`);
}

runtime.write("\x0f");
await waitFor(() => terminal.buffer.active.type === "alternate", "full transcript alternate screen");
runtime.write("\x1b[C");
await waitFor(() => grid().includes("full detail"), "full transcript detail");
runtime.write("\x0f");
await waitFor(() => terminal.buffer.active.type === "normal", "full transcript close");

await command("/resume", "Session resume is owned by the embedding SDK");
runtime.write("/mcp list\r");
await waitFor(
  () => grid().includes("MCP 0") && grid().includes("[Servers]") && grid().includes("No MCP servers configured"),
  "MCP server menu",
);
runtime.write("\x1b");
await waitFor(() => !grid().includes("[Servers]"), "MCP server menu close");
await command("/skills list", "Skills are unavailable in this host");

runtime.write("/model\r");
await waitFor(() => grid().includes("feature-model") && grid().includes("other-model"), "model catalog menu");
runtime.write("\x1b");
await waitFor(() => !grid().includes("tab provider"), "model catalog close");

runtime.write("/exit\r");
const code = await Promise.race([runtime.exited, new Promise((_, reject) => setTimeout(() => reject(new Error("exit timeout")), 5000))]);
if (code !== 0) throw new Error(`reirin-term exited with ${code}`);
console.log("headless features passed: clipboard, history, transcript, catalog, and host degradation");
