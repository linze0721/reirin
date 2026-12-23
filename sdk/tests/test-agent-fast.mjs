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
  throw new Error("usage: test-agent-fast.mjs [native|wasm]");
}
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const model = "core-model";

function mockProvider() {
  const state = { requests: 0, chatBodies: [] };
  const fetch = async (_url, init = {}) => {
    state.requests += 1;
    state.chatBodies.push(JSON.parse(new TextDecoder().decode(init.body)));
    return textResponse(model, "ok");
  };
  return { state, fetch };
}

const baseOptions = {
  backend,
  ...providerOptions("http://127.0.0.1:9/v1", model),
  ...(backend === "native"
    ? { nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node") }
    : { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm")) }),
};
const createAgent = (provider, overrides) =>
  createReirinAgent({ ...baseOptions, fetch: provider.fetch, ...overrides });

async function runPrompt(agent) {
  const turn = agent.prompt("say ok");
  for await (const _ of turn) {}
  return turn.result;
}

// A configured model without a fast path rejects fast: true and names the
// model, before any provider request.
{
  const provider = mockProvider();
  await assert.rejects(
    createAgent(provider, { fast: true }),
    (error) => {
      assert.equal(error.code, "LIBREIRIN_UNSUPPORTED_FAST");
      assert.match(error.message, /Fast mode is not available/);
      assert.match(error.message, /core-model/);
      return true;
    },
  );
  assert.equal(provider.state.requests, 0);
}

// Non-boolean fast values are rejected before any runtime or network work.
{
  const provider = mockProvider();
  await assert.rejects(
    createAgent(provider, { fast: "yes" }),
    (error) => error instanceof TypeError && /fast must be a boolean/.test(error.message),
  );
  await assert.rejects(
    createAgent(provider, { fast: 1 }),
    (error) => error instanceof TypeError && /fast must be a boolean/.test(error.message),
  );
  assert.equal(provider.state.requests, 0);
}

// Disabling fast, or omitting it, needs no validation and runs normally.
for (const overrides of [{ fast: false }, {}]) {
  const provider = mockProvider();
  const agent = await createAgent(provider, overrides);
  assert.equal(provider.state.requests, 0);
  assert.equal((await runPrompt(agent)).stopReason, "end_turn");
  assert.equal(provider.state.chatBodies.length, 1);
  assert.equal(provider.state.chatBodies[0].service_tier, undefined);
  await agent.close();
}

console.log(`${backend} agent fast support passed`);
