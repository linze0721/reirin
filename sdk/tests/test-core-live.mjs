#!/usr/bin/env node
import { randomUUID } from "node:crypto";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent, supportsJspi } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const defaultWasm = resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm");
const wasmPath = resolve(process.argv[2] || defaultWasm);
const backend = process.env.LIBREIRIN_LIVE_BACKEND || "wasm";
const nativeAddon = resolve(scriptDir, "../../zig-out/lib/libreirin.node");
// A real provider: REIRIN_PROVIDER_BASE_URL + REIRIN_PROVIDER_MODEL, optional
// REIRIN_PROVIDER_PROTOCOL (default openai-chat-completions) and
// REIRIN_PROVIDER_API_KEY.
const baseUrl = process.env.REIRIN_PROVIDER_BASE_URL;
const providerModel = process.env.REIRIN_PROVIDER_MODEL;
const protocol = process.env.REIRIN_PROVIDER_PROTOCOL || "openai-chat-completions";
const apiKey = process.env.REIRIN_PROVIDER_API_KEY;

if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with: node --experimental-wasm-jspi sdk/scripts/test-core-live.mjs");
  process.exit(2);
}
if (!baseUrl || !providerModel) {
  console.error("Set REIRIN_PROVIDER_BASE_URL and REIRIN_PROVIDER_MODEL to run the live provider smoke test");
  process.exit(2);
}
const providerOptions = {
  providers: {
    live: {
      protocol,
      base_url: baseUrl,
      auth: apiKey ? { type: protocol === "anthropic-messages" ? "x-api-key" : "bearer", env: "REIRIN_PROVIDER_API_KEY" } : { type: "none" },
    },
  },
  model: `live:${providerModel}`,
  credentials: apiKey ? { REIRIN_PROVIDER_API_KEY: apiKey } : {},
};

const nonce = `FXWASMLIVE${randomUUID().replaceAll("-", "").slice(0, 16).toUpperCase()}`;
const startedAt = performance.now();
let fetchCalls = 0;
let responseStatus = null;
let firstResponseBodyChunkAt = null;
let responseBodyChunks = 0;
const responsePreviewChunks = [];
let responsePreviewBytes = 0;

const tracedFetch = async (url, init) => {
  fetchCalls++;
  const response = await fetch(url, init);
  responseStatus = response.status;
  if (!response.body) return response;

  const reader = response.body.getReader();
  const body = new ReadableStream({
    async pull(controller) {
      const { done, value } = await reader.read();
      if (done) {
        controller.close();
        return;
      }
      if (firstResponseBodyChunkAt === null) firstResponseBodyChunkAt = performance.now();
      responseBodyChunks++;
      if (responsePreviewBytes < 4096) {
        const preview = value.subarray(0, 4096 - responsePreviewBytes);
        responsePreviewChunks.push(preview.slice());
        responsePreviewBytes += preview.length;
      }
      controller.enqueue(value);
    },
    cancel(reason) {
      return reader.cancel(reason);
    },
  });
  return new Response(body, {
    status: response.status,
    statusText: response.statusText,
    headers: response.headers,
  });
};

const agent = await Promise.race([
  createReirinAgent({ backend, nativeAddon, wasm: await readFile(wasmPath), fetch: tracedFetch, ...providerOptions }),
  new Promise((_, reject) => setTimeout(() => reject(new Error("timed out waiting for reirin-core initialize")), 5000)),
]);

try {
  const prompt = [
    `Begin your response with the exact token ${nonce}.`,
    "Then write four short, distinct sentences explaining why incremental token streaming improves an interactive coding assistant.",
    "Do not use tools or Markdown.",
  ].join(" ");
  const turn = agent.prompt(prompt);
  const chunks = [];
  let firstAcpChunkAt = null;
  const timeout = setTimeout(() => turn.cancel(), 45000);
  try {
    for await (const update of turn) {
      if (update.type !== "text_delta") continue;
      const text = update.delta;
      if (firstAcpChunkAt === null) firstAcpChunkAt = performance.now();
      chunks.push(text);
    }
  } finally {
    clearTimeout(timeout);
  }
  const stopReason = (await turn.result).stopReason;
  const text = chunks.join("").trim();

  if (responseStatus !== 200) throw new Error(`live provider returned HTTP ${responseStatus}`);
  if (fetchCalls !== 1) throw new Error(`expected one live provider fetch, got ${fetchCalls}`);
  if (!text.includes(nonce)) {
    const responsePreview = new TextDecoder().decode(Buffer.concat(responsePreviewChunks.map((chunk) => Buffer.from(chunk))));
    throw new Error(`live model response did not include the per-run nonce; ACP text=${JSON.stringify(text.slice(0, 500))}; SSE preview=${JSON.stringify(responsePreview.slice(0, 1000))}`);
  }
  if (chunks.filter((chunk) => chunk.trim().length > 0).length < 2) {
    throw new Error(`live response was not delivered incrementally: ${chunks.length} ACP chunks`);
  }
  if (stopReason !== "end_turn") throw new Error(`unexpected stop reason: ${stopReason}`);

  const elapsedMs = Math.round(performance.now() - startedAt);
  const firstBodyMs = firstResponseBodyChunkAt === null ? "n/a" : Math.round(firstResponseBodyChunkAt - startedAt);
  const firstAcpMs = firstAcpChunkAt === null ? "n/a" : Math.round(firstAcpChunkAt - startedAt);
  console.log(`live core SDK ${backend} stream passed (${protocol} ${providerModel})`);
  console.log(`provider HTTP ${responseStatus}; body chunks=${responseBodyChunks}; ACP text chunks=${chunks.length}`);
  console.log(`first body chunk=${firstBodyMs}ms; first ACP chunk=${firstAcpMs}ms; total=${elapsedMs}ms`);
  console.log(`model echoed nonce ${nonce}; response bytes=${new TextEncoder().encode(text).length}`);
} finally {
  await agent.close();
}
