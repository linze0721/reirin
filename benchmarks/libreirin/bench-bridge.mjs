#!/usr/bin/env node
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../../sdk/node.js";
import { benchmarkProvider, chatText, chatToolCall } from "./workload.mjs";

const args = process.argv.slice(2);
const value = (name, fallback) => {
  const index = args.indexOf(name);
  return index < 0 ? fallback : args[index + 1];
};
const backend = value("--backend", "native");
const samples = Number(value("--samples", "20"));
if (!new Set(["native", "wasm"]).has(backend) || !Number.isInteger(samples) || samples < 1 || samples > 1000) {
  throw new Error("usage: bench-bridge.mjs --backend native|wasm --samples 1..1000");
}

const root = resolve(fileURLToPath(new URL("../..", import.meta.url)));
const stages = [];
let requestIndex = 0;
let nonPromptRequests = 0;
const server = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", () => {
    if (request.method !== "POST") {
      nonPromptRequests += 1;
      response.writeHead(404).end();
      return;
    }
    const sample = Math.floor(requestIndex / 2);
    const followup = requestIndex % 2 === 1;
    requestIndex += 1;
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (!followup) {
      stages[sample] = { tool_event_at: performance.now() };
      response.end(chatToolCall(`bridge_${sample}`, "bridge_echo", { value: String(sample) }));
      return;
    }
    stages[sample].followup_fetch_at = performance.now();
    if (!body.includes(`bridge:${sample}`)) throw new Error("bridge result missing from follow-up request");
    response.end(chatText("ok"));
  });
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));

let activeSample = 0;
const agent = await createReirinAgent({
  backend,
  nativeAddon: resolve(root, "zig-out/lib/libreirin.node"),
  ...(backend === "wasm" ? { wasm: await readFile(resolve(root, "zig-out/bin/reirin-core.wasm")) } : {}),
  tools: [{
    name: "bridge_echo",
    description: "Measure the host tool bridge",
    inputSchema: { type: "object", properties: { value: { type: "string" } }, required: ["value"] },
    execute(input) {
      stages[activeSample].callback_at = performance.now();
      return `bridge:${input.value}`;
    },
  }],
  ...benchmarkProvider(`http://127.0.0.1:${server.address().port}`),
});

try {
  for (activeSample = 0; activeSample < samples; activeSample++) {
    const turn = agent.prompt(`bridge sample ${activeSample}`);
    for await (const _ of turn) {}
    if ((await turn.result).stopReason !== "end_turn") throw new Error("bridge sample did not finish");
  }
  const report = stages.map((stage) => ({
    tool_event_to_callback_ms: stage.callback_at - stage.tool_event_at,
    callback_to_followup_fetch_ms: stage.followup_fetch_at - stage.callback_at,
    tool_round_trip_ms: stage.followup_fetch_at - stage.tool_event_at,
  }));
  if (nonPromptRequests !== 0 || requestIndex !== 2 * samples) throw new Error("unexpected bridge request counts");
  process.stdout.write(`${JSON.stringify({
    format_version: 1,
    runtime: typeof Bun === "undefined" ? "node" : "bun",
    runtime_version: typeof Bun === "undefined" ? process.version : Bun.version,
    backend,
    non_prompt_fetches: nonPromptRequests,
    samples: report,
  }, null, 2)}\n`);
} finally {
  await agent.close();
  server.closeAllConnections();
  await new Promise((resolveClose) => server.close(resolveClose));
}
