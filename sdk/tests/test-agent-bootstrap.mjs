#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { providerOptions } from "./fixtures/chat-completions.mjs";

const scriptPath = fileURLToPath(import.meta.url);
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const child = process.argv.includes("--child");
const backend = child
  ? (process.argv[process.argv.indexOf("--child") + 1] || "native")
  : (process.argv[2] || "native");

if (!new Set(["native", "wasm", "auto"]).has(backend)) {
  throw new Error("usage: test-agent-bootstrap.mjs [native|wasm|auto]");
}

if (!child) {
  const result = spawnSync(process.execPath, [...process.execArgv, scriptPath, "--child", backend], {
    cwd: resolve(scriptDir, "../.."),
    encoding: "utf8",
    timeout: 30_000,
  });
  assert.equal(result.error, undefined, `failed startup did not release the ${backend} runtime: ${result.error}`);
  assert.equal(result.status, 0, result.stderr || result.stdout);
  process.stdout.write(result.stdout);
} else {
  const nativeAddon = resolve(scriptDir, "../../zig-out/lib/libreirin.node");
  const wasm = backend === "native"
    ? undefined
    : await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm"));
  const options = {
    backend,
    nativeAddon,
    ...(wasm ? { wasm } : {}),
    ...providerOptions("http://127.0.0.1:9/v1", "bootstrap-model"),
  };
  const attempts = backend === "native" ? 65 : 1;

  for (let index = 0; index < attempts; index++) {
    await assert.rejects(
      createReirinAgent({ ...options, checkpoint: new Uint8Array([1, 2, 3]) }),
      (error) => {
        assert.match(error.message, /Invalid or non-fresh libreirin checkpoint/);
        return true;
      },
    );
  }

  const agent = await createReirinAgent(options);
  await agent.close();
  console.log(`${backend} failed bootstrap cleanup passed`);
}
