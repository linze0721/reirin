#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { closeSync } from "node:fs";
import { mkdtemp, writeFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import {
  createReirinAgent,
  createReirinTerminal,
  reirinSdkApiVersion,
  libreirinApiVersion,
  listModels,
} from "../node.js";
import * as browser from "../browser.js";
import { providerOptions } from "./fixtures/chat-completions.mjs";

assert.equal(libreirinApiVersion, 2);
assert.equal(reirinSdkApiVersion, 2);
assert.equal(browser.libreirinApiVersion, 2);
assert.equal(typeof browser.createReirinAgent, "function");
assert.equal(typeof browser.createReirinTerminal, "function");
assert.equal(typeof browser.listModels, "function");
assert.equal(typeof listModels, "function");

const provider = providerOptions("http://127.0.0.1:9/v1", "test-model");
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const realNativeAddon = resolve(scriptDir, "../../zig-out/lib/libreirin.node");
const dir = await mkdtemp(resolve(tmpdir(), "libreirin-loader-"));
const nativePath = resolve(dir, "native.mjs");
await writeFile(nativePath, `
  export const libreirinApiVersion = 2;
  export async function createReirinTerminal(options) { return { backend: "native-terminal", options }; }
`);
const nativeUrl = pathToFileURL(nativePath);

const highLevelAgentPath = resolve(dir, "high-level-agent.mjs");
await writeFile(highLevelAgentPath, `
  export const libreirinApiVersion = 2;
  export function createReirinAgent() { throw new Error("high-level createReirinAgent invoked"); }
`);

// Complete the fixture directory before a runtime caches its module-resolution entries.
const coreOnlyPath = resolve(dir, "core-only.mjs");
await writeFile(coreOnlyPath, `
  export const libreirinApiVersion = 4;
  export function createCore() { throw new Error("unused createCore"); }
`);
const incompatiblePath = resolve(dir, "incompatible.mjs");
await writeFile(incompatiblePath, `
  export const libreirinApiVersion = 4;
  export async function createReirinAgent() {}
`);
const versionFixtures = [
  ["missing-version", `
    export function createCore() { throw new Error("missing-version createCore invoked"); }
  `],
  ["unequal-version", `
    export const libreirinApiVersion = 3;
    export function createCore() { throw new Error("unequal-version createCore invoked"); }
  `],
];
for (const [name, source] of versionFixtures) await writeFile(resolve(dir, `${name}.mjs`), source);
const matchingVersionPath = resolve(dir, "matching-version.mjs");
await writeFile(matchingVersionPath, `
  export const libreirinApiVersion = 4;
  export function createCore() {
    const error = new Error("matching-version createCore invoked");
    error.code = "MATCHING_VERSION_INVOKED";
    throw error;
  }
`);
await assert.rejects(
  createReirinAgent({
    backend: "native",
    nativeAddon: pathToFileURL(highLevelAgentPath),
    ...provider,
  }),
  (error) => error?.code === "LIBREIRIN_NATIVE_UNAVAILABLE" &&
    error.message.includes("createCore") &&
    !String(error.cause).includes("high-level createReirinAgent invoked"),
);

// Provider base URLs follow settings.json validation in the kernel: https, or
// http only on loopback, without embedded credentials.
for (const baseUrl of [
  "http://attacker.example/v1",
  "https://user:pass@example.com/v1",
  "file:///tmp/socket",
]) {
  await assert.rejects(
    createReirinAgent({ backend: "native", nativeAddon: realNativeAddon, ...providerOptions(baseUrl, "test-model") }),
    /Invalid libreirin provider configuration/,
  );
}

await assert.rejects(
  createReirinAgent({ nativeAddon: nativeUrl, ...provider, env: { TERM: "xterm" } }),
  (error) => error instanceof TypeError && error.message.includes("does not accept env"),
);
await assert.rejects(
  browser.createReirinAgent({ ...provider, env: { TERM: "xterm" } }),
  (error) => error instanceof TypeError && error.message.includes("does not accept env"),
);
await assert.rejects(
  createReirinAgent({ nativeAddon: nativeUrl, ...provider, env: undefined }),
  (error) => error instanceof TypeError && error.message.includes("does not accept env"),
);

for (const [options, errorType, message] of [
  [{ providers: undefined }, TypeError, "providers is required"],
  [{ providers: {} }, TypeError, "providers is required"],
  [{ model: undefined }, TypeError, "model is required"],
  [{ model: "" }, TypeError, "model is required"],
  [{ model: 1 }, TypeError, "model is required"],
  [{ model: "test-model" }, TypeError, 'model must be "<provider>:<model>"'],
  [{ model: "missing:test-model" }, TypeError, "model names unknown provider missing"],
  [{ model: `local:${"x".repeat(1_025)}` }, RangeError, "1024"],
  [{ credentials: {} }, TypeError, "credentials.LOCAL_API_KEY is required by model"],
  [{ credentials: { LOCAL_API_KEY: "" } }, TypeError, "credentials.LOCAL_API_KEY"],
  [{ credentials: [] }, TypeError, "credentials must map"],
]) {
  await assert.rejects(
    createReirinAgent({ backend: "native", nativeAddon: realNativeAddon, ...provider, ...options }),
    (error) => error instanceof errorType && error.message.includes(message),
  );
}

const terminal = await createReirinTerminal({ nativeAddon: nativeUrl, env: { TERM: "xterm" }, marker: 2 });
assert.equal(terminal.backend, "native-terminal");
assert.equal(terminal.options.marker, 2);
assert.deepEqual(terminal.options.env, { TERM: "xterm" });

const savedSuspending = WebAssembly.Suspending;
const savedPromising = WebAssembly.promising;
try {
  Object.defineProperty(WebAssembly, "Suspending", { configurable: true, value: undefined });
  Object.defineProperty(WebAssembly, "promising", { configurable: true, value: undefined });
  await assert.rejects(
    createReirinAgent({ nativeAddon: nativeUrl, backend: "wasm", ...provider }),
    (error) => error?.code === "LIBREIRIN_JSPI_REQUIRED" &&
      error.message.includes("--experimental-wasm-jspi"),
  );
  await assert.rejects(
    createReirinAgent({ nativeAddon: realNativeAddon, ...provider, instructions: "x".repeat(65_537) }),
    (error) => error instanceof RangeError && error.message.includes("65536"),
  );
  await assert.rejects(
    createReirinAgent({
      nativeAddon: realNativeAddon,
      checkpoint: new Uint8Array([1, 2, 3]),
      ...provider,
    }),
    (error) => error.message.includes("Invalid or non-fresh libreirin checkpoint"),
  );
} finally {
  Object.defineProperty(WebAssembly, "Suspending", { configurable: true, value: savedSuspending });
  Object.defineProperty(WebAssembly, "promising", { configurable: true, value: savedPromising });
}

await assert.rejects(
  createReirinTerminal({ nativeAddon: pathToFileURL(coreOnlyPath), backend: "native" }),
  (error) => error?.code === "LIBREIRIN_NATIVE_UNAVAILABLE" &&
    error.message.includes("createReirinTerminal"),
);

await assert.rejects(
  createReirinAgent({ nativeAddon: pathToFileURL(incompatiblePath), backend: "native", ...provider }),
  (error) => error?.code === "LIBREIRIN_NATIVE_UNAVAILABLE" &&
    error.message.includes("incompatible"),
);

for (const [name] of versionFixtures) {
  const modulePath = resolve(dir, `${name}.mjs`);
  await assert.rejects(
    createReirinAgent({ nativeAddon: pathToFileURL(modulePath), backend: "native", ...provider }),
    (error) => error?.code === "LIBREIRIN_NATIVE_UNAVAILABLE" &&
      error.message.includes("incompatible") &&
      !String(error.cause).includes("createCore invoked"),
    `${name} low-level addon must fail before createCore invocation`,
  );
}

await assert.rejects(
  createReirinAgent({ nativeAddon: pathToFileURL(matchingVersionPath), backend: "native", ...provider }),
  (error) => error?.code === "MATCHING_VERSION_INVOKED",
  "matching v4 low-level addon must reach createCore",
);

const addon = createRequire(import.meta.url)(realNativeAddon);
let failedCore;
let failedCoreDestroyed = false;
const brokenReaderAddon = {
  ...addon,
  createCore(options) { return failedCore = addon.createCore(options); },
  takeCoreReadyFd(core) {
    const fd = addon.takeCoreReadyFd(core);
    closeSync(fd);
    return fd;
  },
  destroyCore(core) {
    failedCoreDestroyed = true;
    return addon.destroyCore(core);
  },
};
try {
  await assert.rejects(createReirinAgent({ backend: "native", nativeAddon: brokenReaderAddon, ...provider }));
  assert.ok(failedCoreDestroyed, "failed readiness adoption must still destroy the native runtime");
} finally {
  if (failedCore) addon.destroyCore(failedCore);
}

console.log("libreirin loader passed: browser exports, native preference, fallback diagnostics, semantic errors, strict low-level API validation, and failed-start cleanup");
