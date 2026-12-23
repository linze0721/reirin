#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { providerOptions } from "./fixtures/chat-completions.mjs";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const defaultAddon = resolve(scriptDir, "../../zig-out/lib/libreirin.node");
const addon = process.argv[2] || `./${relative(process.cwd(), defaultAddon)}`;
const events = [];
const agent = await createReirinAgent({
  nativeAddon: addon,
  backend: "native",
  ...providerOptions("http://127.0.0.1:9/v1", "test-model"),
  onEvent(event) { events.push(event); },
});
assert.deepEqual(Object.keys(agent).sort(), ["checkpoint", "close", "prompt"]);
assert.ok((await agent.checkpoint()).length > 0);
assert.equal(await agent.close(), undefined);
assert.ok(events.some((event) => event.type === "runtime.ready"));
assert.ok(events.some((event) => event.type === "acp.receive"));
console.log("native core passed: minimal agent initialization, checkpoint, and graceful close");
