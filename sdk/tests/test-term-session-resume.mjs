#!/usr/bin/env node
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinTerminal, supportsJspi } from "../node.js";
import { deltaChunk, providerOptions, sseData, textResponse } from "./fixtures/chat-completions.mjs";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const defaultWasm = resolve(scriptDir, "../../zig-out/bin/reirin-term.wasm");
const wasmPath = resolve(process.argv[2] || defaultWasm);

if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with: node --experimental-wasm-jspi sdk/scripts/test-term-session-resume.mjs");
  process.exit(2);
}

const wasm = await readFile(wasmPath);
let fetchCalls = 0;
const requests = [];
let holdResponse = false;
let heldResponseStarted = false;
const mockFetch = async (_url, init) => {
  fetchCalls += 1;
  const request = JSON.parse(new TextDecoder().decode(init.body));
  requests.push(request);
  if (holdResponse) {
    return new Response(new ReadableStream({
      start(controller) {
        controller.enqueue(new TextEncoder().encode(sseData(deltaChunk(request.model, { role: "assistant", content: "PARTIAL_CONFLICT_REPLY" }))));
        heldResponseStarted = true;
        const abort = () => controller.error(new DOMException("interrupted for persistence regression", "AbortError"));
        if (init.signal.aborted) abort();
        else init.signal.addEventListener("abort", abort, { once: true });
      },
    }), { headers: { "content-type": "text/event-stream" } });
  }
  return textResponse(request.model, "ZXQJ");
};

const records = new Map();
let nextRevision = 1;
let commits = 0;
let listCalls = 0;
const loadedIds = [];
const commitAttempts = [];
let storeFailure = null;
const sessionStore = {
  load(id) {
    if (storeFailure === "load_missing") return null;
    if (storeFailure === "corrupt_payload") return { bytes: new TextEncoder().encode("not a session"), revision: "corrupt" };
    loadedIds.push(id);
    const record = records.get(id);
    return record ? { bytes: record.bytes.slice(), revision: record.revision } : null;
  },
  commit(id, bytes, expectedRevision) {
    commitAttempts.push({ id, bytes: bytes.slice(), expectedRevision });
    if (storeFailure === "revision_conflict") {
      throw Object.assign(new Error("session revision conflict"), { code: "REIRIN_SESSION_REVISION_CONFLICT" });
    }
    const current = records.get(id);
    if (current?.revision !== expectedRevision) {
      const error = new Error("session revision conflict");
      error.code = "REIRIN_SESSION_REVISION_CONFLICT";
      throw error;
    }
    const revision = String(nextRevision++);
    records.set(id, { bytes: bytes.slice(), revision, updatedAtMs: Date.now() });
    commits += 1;
    return { revision };
  },
  list() {
    if (storeFailure === "list_failure") throw new Error("session store list unavailable");
    listCalls += 1;
    return [...records.entries()].map(([id, record]) => ({
      id,
      updatedAtMs: record.updatedAtMs,
    }));
  },
  remove(id) {
    records.delete(id);
  },
};

function createTerminalCapture() {
  const decoder = new TextDecoder();
  let text = "";
  return {
    terminal: {
      cols: 80,
      rows: 24,
      write(value) {
        const bytes = value instanceof Uint8Array ? value : encoded.encode(value);
        text += decoder.decode(bytes, { stream: true });
      },
      async drain() {},
      onData() { return () => {}; },
      onResize() { return () => {}; },
    },
    text() { return text; },
  };
}

async function waitFor(predicate, label, diagnostics = () => "") {
  const deadline = performance.now() + 5000;
  while (!predicate()) {
    if (performance.now() >= deadline) {
      throw new Error(`timed out waiting for ${label}: ${diagnostics()}`);
    }
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

async function start(args = [], { fresh = args.length === 0 } = {}) {
  const capture = createTerminalCapture();
  const runtime = await createReirinTerminal({
  backend: "wasm",
    wasm,
    args,
    terminal: capture.terminal,
    ...providerOptions("http://127.0.0.1:9/v1", "fixture-model", {
      model_metadata: {
        "restored-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true },
        "changed-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true },
      },
    }),
    fetch: mockFetch,
    sessionStore,
  });
  await waitFor(
    () => capture.text().includes(fresh ? "Type a request below to get started." : "session resumed"),
    "reirin-term startup",
    () => `output=${JSON.stringify(capture.text().slice(-1000))}`,
  );
  return { capture, runtime };
}

async function exit(runtime, label) {
  runtime.write("/exit\r");
  const exitCode = await Promise.race([
    runtime.exited,
    new Promise((_, reject) => setTimeout(() => reject(new Error(`timed out waiting for ${label} exit`)), 5000)),
  ]);
  if (exitCode !== 0) throw new Error(`${label} exited with code ${exitCode}`);
}

const first = await start();
const commitsBeforePrompt = commits;
first.runtime.write("remember this browser turn\r");
await waitFor(
  () => fetchCalls === 1,
  "provider response",
  () => `commits=${commits}, fetches=${fetchCalls}, output=${JSON.stringify(first.capture.text().slice(-1000))}`,
);
await waitFor(
  () => commits > commitsBeforePrompt && [...records.values()].some((record) => {
    const state = new TextDecoder().decode(record.bytes);
    return state.includes("remember this browser turn") && state.includes("ZXQJ");
  }),
  "completed-turn history committed through the custom session store",
  () => `commits=${commits}, fetches=${fetchCalls}, output=${JSON.stringify(first.capture.text().slice(-1000))}`,
);
await exit(first.runtime, "first terminal");
if (records.size !== 1) throw new Error(`first terminal created ${records.size} sessions instead of one`);
const savedId = records.keys().next().value;
const listsBeforeLast = listCalls;

const second = await start(["--resume", "last"]);
const restoredBeforeInput = second.capture.text();
if (!restoredBeforeInput.includes("remember this browser turn")) {
  throw new Error("second terminal did not replay the restored user prompt before input");
}
if (!restoredBeforeInput.includes("ZXQJ")) {
  throw new Error("second terminal did not replay the restored assistant reply before input");
}
if (fetchCalls !== 1) throw new Error("restore triggered an unexpected provider request");
if (listCalls <= listsBeforeLast || !loadedIds.includes(savedId)) {
  throw new Error("last resume did not select and load from the custom session store");
}
await exit(second.runtime, "second terminal");

const listsBeforeRemembered = listCalls;
const remembered = await start(["--continue"]);
const rememberedBeforeInput = remembered.capture.text();
if (!rememberedBeforeInput.includes("remember this browser turn") || !rememberedBeforeInput.includes("ZXQJ")) {
  throw new Error("remembered WASM resume did not restore the custom store's newest session");
}
if (listCalls <= listsBeforeRemembered) throw new Error("remembered resume bypassed the custom session store");
if (records.size !== 1) throw new Error("resume created an unrelated replacement session");
if (fetchCalls !== 1) throw new Error("remembered restore triggered an unexpected provider request");
await exit(remembered.runtime, "remembered terminal");

const decoder = new TextDecoder();
const encoder = new TextEncoder();
const persisted = JSON.parse(decoder.decode(records.get(savedId).bytes));
assert(persisted.history.length > 0, "completed history survives owner recreation");
assert(persisted.usage?.input_tokens >= 12 && persisted.usage?.output_tokens >= 3, "completed provider usage is saved with its session");
persisted.preferences.model = "restored-model";
persisted.preferences.effort = "high";
persisted.preferences.fast_mode = true;
persisted.usage.api_duration_ms = 41;
records.get(savedId).bytes = encoder.encode(JSON.stringify(persisted));
const preferenceOwner = await start(["--resume", savedId]);
const preferenceAttempts = commitAttempts.length;
const preferenceRevision = records.get(savedId).revision;
preferenceOwner.runtime.write("/model changed-model\r");
await waitFor(() => {
  const state = JSON.parse(decoder.decode(records.get(savedId).bytes));
  return commitAttempts.length > preferenceAttempts && state.preferences.model === "changed-model";
}, "accepted preference mutation saved through the restored owner", () => preferenceOwner.capture.text().slice(-1200));
const preferenceState = JSON.parse(decoder.decode(records.get(savedId).bytes));
assert.equal(preferenceState.preferences.effort, "high", "resume restores effort before model mutation");
assert.equal(preferenceState.preferences.fast_mode, true, "resume restores the independent Fast preference");
assert.equal(preferenceState.usage.api_duration_ms, 41, "resume restores accumulated API duration");
assert.deepEqual(preferenceState.history, persisted.history, "preference save retains restored context");
assert.equal(commitAttempts.at(-1).expectedRevision, preferenceRevision, "preference save uses the restored opaque optimistic revision");

const beforeConflict = { bytes: records.get(savedId).bytes.slice(), revision: records.get(savedId).revision };
const attemptsBeforeConflict = commitAttempts.length;
storeFailure = "revision_conflict";
holdResponse = true;
preferenceOwner.runtime.write("interrupt this turn without replacing its durable owner\r");
await waitFor(() => heldResponseStarted && preferenceOwner.capture.text().includes("PARTIAL_CONFLICT_REPLY"), "interruptible provider response rendered");
preferenceOwner.runtime.write("\x03");
await waitFor(() => commitAttempts.length > attemptsBeforeConflict, "interrupted-turn persistence attempted");
const interruptedAttempt = JSON.parse(decoder.decode(commitAttempts.at(-1).bytes));
assert(JSON.stringify(interruptedAttempt.history).includes("interrupt this turn without replacing its durable owner"));
assert(JSON.stringify(interruptedAttempt.history).includes("PARTIAL_CONFLICT_REPLY"));
assert(JSON.stringify(interruptedAttempt.history).includes("interrupted"), "cancelled response keeps interrupted history semantics");
assert.equal(commitAttempts.at(-1).id, savedId, "interruption retains the original owner");
assert.equal(commitAttempts.at(-1).expectedRevision, beforeConflict.revision, "interruption propagates the latest accepted revision");
assert.equal(records.get(savedId).revision, beforeConflict.revision, "revision conflict cannot advance the owner");
assert.deepEqual(records.get(savedId).bytes, beforeConflict.bytes, "revision conflict cannot replace the saved snapshot");
storeFailure = null;
holdResponse = false;
preferenceOwner.runtime.write("/new\r");
await waitFor(() => records.size === 2, "fresh session owns a new identity after a failed old commit");
const freshId = [...records.keys()].find((id) => id !== savedId);
preferenceOwner.runtime.write("fresh context after the conflicting owner\r");
await waitFor(() => decoder.decode(records.get(freshId).bytes).includes("fresh context after the conflicting owner") && decoder.decode(records.get(freshId).bytes).includes("ZXQJ"), "fresh-session history committed");
assert(!JSON.stringify(requests.at(-1)).includes("remember this browser turn"), "fresh reset does not inherit the old history");
assert.deepEqual(records.get(savedId).bytes, beforeConflict.bytes, "fresh reset does not rewrite the failed owner");
await exit(preferenceOwner.runtime, "preference and conflict terminal");

for (const failure of ["list_failure", "load_missing", "corrupt_payload"]) {
  const beforeFetch = fetchCalls;
  const existing = new Map([...records].map(([id, record]) => [id, { bytes: record.bytes.slice(), revision: record.revision }]));
  storeFailure = failure;
  const fallback = await start(["--resume", "last"], { fresh: true });
  assert.equal(fetchCalls, beforeFetch, `${failure} fallback must not replay provider work`);
  for (const [id, record] of existing) {
    assert.equal(records.get(id).revision, record.revision, `${failure} fallback retains the old revision`);
    assert.deepEqual(records.get(id).bytes, record.bytes, `${failure} fallback retains the old snapshot`);
  }
  storeFailure = null;
  await exit(fallback.runtime, `${failure} fallback terminal`);
}
const beforePickerFetch = fetchCalls;
const picker = await start(["-r"], { fresh: true });
assert.match(picker.capture.text(), /picker is unavailable/i, "restricted picker request explains the capability gate");
assert.equal(fetchCalls, beforePickerFetch, "unsupported picker starts fresh without replay");
await exit(picker.runtime, "unsupported picker terminal");

console.log(`term session resume passed: commits=${commits}, records=${records.size}, restored_prompt=true, restored_reply=true, remembered=true, preferences=true, interrupted_conflict=true, fallback=true`);
