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
  throw new Error("usage: test-agent-effort.mjs [native|wasm]");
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

// A configured model without reasoning effort metadata rejects any named
// effort at creation, before any provider request.
{
  const provider = mockProvider();
  await assert.rejects(
    createAgent(provider, { effort: "high" }),
    (error) => {
      assert.equal(error.code, "LIBREIRIN_UNSUPPORTED_EFFORT");
      assert.match(error.message, /unavailable for the active model/);
      return true;
    },
  );
  assert.equal(provider.state.requests, 0);
}

// Malformed effort values are rejected before any runtime or network work.
{
  const provider = mockProvider();
  await assert.rejects(
    createAgent(provider, { effort: "turbo!" }),
    (error) => error instanceof TypeError && /letters, digits/.test(error.message),
  );
  await assert.rejects(
    createAgent(provider, { effort: 5 }),
    (error) => error instanceof TypeError && /effort/.test(error.message),
  );
  await assert.rejects(
    createAgent(provider, { effort: "x".repeat(65) }),
    (error) => error instanceof RangeError,
  );
  assert.equal(provider.state.requests, 0);
}

// The model default needs no validation and sends no reasoning field.
{
  const provider = mockProvider();
  const agent = await createAgent(provider, { effort: "default" });
  assert.equal(provider.state.requests, 0);
  assert.equal((await runPrompt(agent)).stopReason, "end_turn");
  assert.equal(provider.state.chatBodies.length, 1);
  assert.equal(provider.state.chatBodies[0].reasoning_effort, undefined);
  assert.equal(provider.state.chatBodies[0].reasoning, undefined);
  await agent.close();
}

// Without the option, creation and prompts send no reasoning field.
{
  const provider = mockProvider();
  const agent = await createAgent(provider, {});
  assert.equal((await runPrompt(agent)).stopReason, "end_turn");
  assert.equal(provider.state.chatBodies[0].reasoning_effort, undefined);
  assert.equal(provider.state.chatBodies[0].reasoning, undefined);
  await agent.close();
}

console.log(`${backend} agent effort support passed`);
