#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { providerOptions, sseFrames, textChunks } from "./fixtures/chat-completions.mjs";

const require = createRequire(import.meta.url);
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libreirin.node"));
const addon = require(addonPath);
const settingsFor = (baseUrl, model = "test-model") => {
  const { providers, model: ref } = providerOptions(baseUrl, model);
  return JSON.stringify({ providers, model: ref });
};
const providerSettings = settingsFor("http://127.0.0.1:31337/v1");

for (const [name, args] of [
  ["createCore", []],
  ["takeCoreReadyFd", []],
  ["writeCore", []],
  ["writeCore", [{}]],
  ["closeCore", []],
  ["drainCore", []],
  ["takeCoreFetch", []],
  ["coreFetchActive", []],
  ["startCoreFetchResponse", []],
  ["pushCoreFetchResponse", []],
  ["finishCoreFetch", []],
  ["failCoreFetch", []],
  ["coreExited", []],
  ["coreExitCode", []],
  ["destroyCore", []],
]) {
  assert.throws(() => addon[name](...args), {
    name: "TypeError",
    code: "LIBREIRIN_INVALID_ARGUMENT",
    message: "missing required argument",
  });
}

const getterError = new Error("host getter failed");
assert.throws(
  () => addon.createCore(Object.defineProperty({}, "providerSettings", { get() { throw getterError; } })),
  (error) => error === getterError,
);
assert.throws(
  () => addon.createCore(new Proxy({}, { has() { throw getterError; } })),
  (error) => error === getterError,
);

for (const options of [
  { home: "/tmp", workspaceRoot: "/tmp" },
  { providerSettings: 42, home: "/tmp", workspaceRoot: "/tmp" },
  { providerSettings: "x".repeat(1024 * 1024 + 1), home: "/tmp", workspaceRoot: "/tmp" },
]) {
  assert.throws(() => addon.createCore(options), {
    code: "LIBREIRIN_INVALID_ARGUMENT",
    message: "providerSettings is required and must be a bounded JSON string",
  });
}
assert.throws(
  () => addon.createCore({ providerSettings, home: "x".repeat(16 * 1024 + 1), workspaceRoot: "/tmp" }),
  /home/,
);

for (const fakeHandle of [null, undefined, {}, Buffer.alloc(0), 0, "handle"]) {
  assert.throws(
    () => addon.coreExited(fakeHandle),
    (error) => error instanceof TypeError || error.code === "LIBREIRIN_INVALID_ARGUMENT" || error.code === "LIBREIRIN_NAPI",
  );
}

const core = addon.createCore({ providerSettings, home: "/tmp", workspaceRoot: "/tmp" });
assert.throws(
  () => addon.writeCore(core, Buffer.alloc(8 * 1024 * 1024 + 1)),
  (error) => error.code === "LIBREIRIN_NATIVE_BACKPRESSURE",
);
addon.writeCore(core, Buffer.alloc(0));
addon.closeCore(core);
addon.destroyCore(core);
assert.throws(
  () => addon.coreExited(core),
  (error) => error.code === "LIBREIRIN_NATIVE_CLOSED",
);

const lifecycleCore = addon.createCore({
  providerSettings,
  home: "/tmp",
  workspaceRoot: "/tmp",
});
let nextId = 1;
let buffered = "";
const timeout = (label, ms = 5000) => new Promise((_, reject) => {
  const timer = setTimeout(() => reject(new Error(`timed out waiting for ${label}`)), ms);
  timer.unref();
});
const send = (method, params = {}) => {
  const id = nextId++;
  addon.writeCore(lifecycleCore, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`));
  return id;
};
const waitForResponse = async (id) => {
  for (;;) {
    buffered += addon.drainCore(lifecycleCore).toString("utf8");
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) {
      if (!line) continue;
      const message = JSON.parse(line);
      if (message.id === id) return message;
    }
    await new Promise((resolveWait) => setTimeout(resolveWait, 2));
  }
};
const request = async (method, params = {}) => {
  const id = send(method, params);
  return Promise.race([waitForResponse(id), timeout(method)]);
};
const takeFetch = async () => {
  for (;;) {
    const bytes = addon.takeCoreFetch(lifecycleCore);
    if (bytes) return JSON.parse(bytes.toString("utf8"));
    await new Promise((resolveWait) => setTimeout(resolveWait, 2));
  }
};
const responseBytes = (text) => Buffer.from(sseFrames(textChunks("test-model", text)));
const sendPrompt = (sessionId, text) => send("session/prompt", {
  sessionId,
  prompt: [{ type: "text", text }],
});

try {
  assert.ok((await request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
  const created = await request("session/new");
  const sessionId = created.result.sessionId;

  const firstPrompt = sendPrompt(sessionId, "first low-level prompt");
  const firstFetch = await Promise.race([takeFetch(), timeout("first host fetch")]);
  assert.equal(firstFetch.method, "POST");
  assert.equal(firstFetch.url, "http://127.0.0.1:31337/v1/chat/completions");
  assert.deepEqual(JSON.parse(firstFetch.headers).auth, { type: "bearer", env: "LOCAL_API_KEY" });
  assert.equal(JSON.parse(Buffer.from(firstFetch.body, "base64").toString("utf8")).model, "test-model");
  assert.ok(Number.isInteger(firstFetch.handle) && firstFetch.handle > 0, "fetch request must carry a positive handle");
  const firstHandle = firstFetch.handle;
  const futureHandle = firstHandle + 1;
  assert.equal(addon.coreFetchActive(lifecycleCore, firstHandle), true);
  assert.equal(addon.coreFetchActive(lifecycleCore, futureHandle), false);
  assert.equal(addon.startCoreFetchResponse(lifecycleCore, futureHandle, 200), 0);
  assert.equal(addon.coreFetchActive(lifecycleCore, firstHandle), true, "stale start must not mutate the active handle");
  assert.equal(addon.startCoreFetchResponse(lifecycleCore, firstHandle, 200), 1);
  assert.equal(addon.pushCoreFetchResponse(lifecycleCore, firstHandle, Buffer.alloc(8 * 1024 * 1024 + 1)), 2);
  assert.equal(addon.pushCoreFetchResponse(lifecycleCore, firstHandle, responseBytes("first")), 1);
  assert.equal(addon.finishCoreFetch(lifecycleCore, firstHandle), 1);
  assert.equal((await Promise.race([waitForResponse(firstPrompt), timeout("first prompt result")])).result.stopReason, "end_turn");

  const secondPrompt = sendPrompt(sessionId, "second low-level prompt");
  const secondFetch = await Promise.race([takeFetch(), timeout("second host fetch")]);
  assert.equal(secondFetch.method, "POST");
  assert.notEqual(secondFetch.handle, firstHandle, "sequential fetches must use unique handles");
  const secondHandle = secondFetch.handle;
  assert.equal(addon.startCoreFetchResponse(lifecycleCore, firstHandle, 200), 0);
  assert.equal(addon.pushCoreFetchResponse(lifecycleCore, firstHandle, Buffer.from("stale")), 0);
  assert.equal(addon.finishCoreFetch(lifecycleCore, firstHandle), 0);
  assert.equal(addon.failCoreFetch(lifecycleCore, firstHandle), 0);
  assert.equal(addon.coreFetchActive(lifecycleCore, secondHandle), true, "stale operations must not mutate the newer handle");
  assert.equal(addon.startCoreFetchResponse(lifecycleCore, secondHandle, 200), 1);
  assert.equal(addon.pushCoreFetchResponse(lifecycleCore, secondHandle, responseBytes("second")), 1);
  assert.equal(addon.finishCoreFetch(lifecycleCore, secondHandle), 1);
  assert.equal((await Promise.race([waitForResponse(secondPrompt), timeout("second prompt result")])).result.stopReason, "end_turn");

  for (const [name, args] of [
    ["coreFetchActive", [lifecycleCore, 0]],
    ["startCoreFetchResponse", [lifecycleCore, 0, 200]],
    ["pushCoreFetchResponse", [lifecycleCore, 0, Buffer.alloc(0)]],
    ["finishCoreFetch", [lifecycleCore, 0]],
    ["failCoreFetch", [lifecycleCore, 0]],
  ]) {
    assert.throws(() => addon[name](...args), {
      name: "TypeError",
      code: "LIBREIRIN_INVALID_ARGUMENT",
    });
  }
} finally {
  addon.closeCore(lifecycleCore);
  addon.destroyCore(lifecycleCore);
}

for (const invalidSettings of ["", "{not json", JSON.stringify({ providers: {}, model: "local:test-model" })]) {
  const invalidCore = addon.createCore({ providerSettings: invalidSettings, home: "/tmp", workspaceRoot: "/tmp" });
  try {
    let pending = "";
    addon.writeCore(invalidCore, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1, clientCapabilities: {} } })}\n`));
    const response = await Promise.race([(async () => {
      for (;;) {
        pending += addon.drainCore(invalidCore).toString("utf8");
        const line = pending.split("\n").find((candidate) => candidate && JSON.parse(candidate).id === 1);
        if (line) return JSON.parse(line);
        await new Promise((resolveWait) => setTimeout(resolveWait, 2));
      }
    })(), timeout("invalid provider initialize")]);
    assert.equal(response.error?.message, "Invalid libreirin provider configuration", JSON.stringify(response));
  } finally {
    addon.closeCore(invalidCore);
    addon.destroyCore(invalidCore);
  }
}

console.log("native core misuse passed: argument, handle, stale, backpressure, and closed-handle checks are enforced");
