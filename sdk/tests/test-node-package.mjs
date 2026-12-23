#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { cp, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = fileURLToPath(new URL("../..", import.meta.url));
const temp = await mkdtemp(join(tmpdir(), "libreirin-node-package-"));
const packageDir = join(temp, "package");
const consumerDir = join(temp, "consumer");
const installedPackage = join(consumerDir, "node_modules", "libreirin");

function run(command, args, options = {}) {
  const result = spawnSync(command, args, {
    cwd: options.cwd ?? repoRoot,
    encoding: "utf8",
    env: { ...process.env, ...options.env },
  });
  if (result.error) throw result.error;
  assert.equal(result.status, 0, `${command} ${args.join(" ")} failed:\n${result.stdout}\n${result.stderr}`);
  return result;
}

try {
  run(process.execPath, [resolve(repoRoot, "sdk/scripts/package-libreirin.mjs"), packageDir]);

  const manifest = JSON.parse(await readFile(join(packageDir, "package.json"), "utf8"));
  assert.deepEqual(manifest.exports["."], {
    node: { import: "./node.js", require: "./node.cjs" },
    browser: "./browser.js",
    default: "./browser.js",
  });
  assert.deepEqual(manifest.exports["./node"], { import: "./node.js", require: "./node.cjs" });
  assert.equal(manifest.exports["./browser"], "./browser.js");
  assert.equal(manifest.exports["./wasm"], "./reirin-sdk.js");
  assert.equal(manifest.exports["./mcp"], "./mcp.js");
  assert.equal(manifest.exports["./skills"], "./skills.js");
  assert.equal(manifest.exports["./skills/node"], "./skills-node.js");

  const cjs = await readFile(join(packageDir, "node.cjs"), "utf8");
  assert.doesNotMatch(cjs, new RegExp(repoRoot.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")));
  for (const platform of ["linux-x64", "linux-arm64", "darwin-x64", "darwin-arm64"]) {
    assert.match(cjs, new RegExp(`libreirin\\.${platform}\\.node`));
  }

  const source = await readFile(resolve(repoRoot, "sdk/node.js"), "utf8");
  assert.doesNotMatch(source, /["']\.\/libreirin\.node["']/);
  for (const platform of ["linux-x64", "linux-arm64", "darwin-x64", "darwin-arm64"]) {
    assert.match(source, new RegExp(`["']\\.\\/libreirin\\.${platform}\\.node["']`));
  }

  await cp(packageDir, installedPackage, { recursive: true });
  await writeFile(join(consumerDir, "package.json"), '{"type":"module"}\n');
  await writeFile(join(consumerDir, "esm.mjs"), `
    import * as libreirin from "libreirin";
    import * as nodeEntry from "libreirin/node";
    const { createReirinAgent, createReirinTerminal, getBackendInfo } = libreirin;
    if (JSON.stringify(Object.keys(libreirin).sort()) !== JSON.stringify(Object.keys(nodeEntry).sort())) {
      throw new Error("root and Node subpath ESM exports differ");
    }
    const info = await getBackendInfo({ backend: "native" });
    if (typeof createReirinAgent !== "function" || typeof createReirinTerminal !== "function" || info.backend !== "native") {
      throw new Error(JSON.stringify(info));
    }
    const agent = await createReirinAgent({ backend: "native", providers: { local: { protocol: "openai-chat-completions", base_url: "http://127.0.0.1:9/v1", auth: { type: "none" } } }, model: "local:fixture-model" });
    const checkpoint = await agent.checkpoint();
    await agent.close();
    if (!(checkpoint instanceof Uint8Array) || checkpoint.length === 0) throw new Error("empty checkpoint");
    console.log(JSON.stringify(Object.keys(libreirin).sort()));
  `);
  await writeFile(join(consumerDir, "cjs.cjs"), `
    const libreirin = require("libreirin");
    const nodeEntry = require("libreirin/node");
    const { createReirinAgent, createReirinTerminal, getBackendInfo } = libreirin;
    (async () => {
      if (JSON.stringify(Object.keys(libreirin).sort()) !== JSON.stringify(Object.keys(nodeEntry).sort())) {
        throw new Error("root and Node subpath CommonJS exports differ");
      }
      const info = await getBackendInfo({ backend: "native" });
      if (typeof createReirinAgent !== "function" || typeof createReirinTerminal !== "function" || info.backend !== "native") {
        throw new Error(JSON.stringify(info));
      }
      const agent = await createReirinAgent({ backend: "native", providers: { local: { protocol: "openai-chat-completions", base_url: "http://127.0.0.1:9/v1", auth: { type: "none" } } }, model: "local:fixture-model" });
      const checkpoint = await agent.checkpoint();
      await agent.close();
      if (!(checkpoint instanceof Uint8Array) || checkpoint.length === 0) throw new Error("empty checkpoint");
      console.log(JSON.stringify(Object.keys(libreirin).sort()));
    })();
  `);

  const esm = run(process.execPath, ["esm.mjs"], { cwd: consumerDir });
  const cjsResult = run(process.execPath, ["--no-experimental-require-module", "cjs.cjs"], { cwd: consumerDir });
  assert.deepEqual(JSON.parse(cjsResult.stdout), JSON.parse(esm.stdout));
  console.log("Node package passed: conditional exports, relocated CJS, literal native assets, and bare imports");
} finally {
  await rm(temp, { recursive: true, force: true });
}
