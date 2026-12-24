#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = fileURLToPath(new URL("../..", import.meta.url));
const temp = await mkdtemp(join(tmpdir(), "reirin-term-demo-package-"));
const digest = (bytes) => createHash("sha256").update(bytes).digest("hex");

try {
  const result = spawnSync(process.execPath, [
    resolve(repoRoot, "sdk/scripts/package-term-demo.mjs"),
    temp,
  ], { cwd: repoRoot, encoding: "utf8" });
  if (result.error) throw result.error;
  assert.equal(result.status, 0, result.stderr);

  const manifest = JSON.parse(await readFile(join(temp, "manifest.json"), "utf8"));
  const wasmModule = await readFile(join(temp, manifest.wasmModule.file));
  assert.equal(digest(wasmModule), manifest.wasmModule.sha256);
  assert.equal(wasmModule.byteLength, manifest.wasmModule.bytes);

  const sdk = await readFile(join(temp, manifest.sdk.file), "utf8");
  assert.match(sdk, new RegExp(`from "\\./${manifest.wasmModule.file.replaceAll(".", "\\.")}";`));
  assert.doesNotMatch(sdk, /from "\.\/wasm-module\.js";/);

  const html = await readFile(join(temp, manifest.html), "utf8");
  assert.match(html, /cursorBlink:\s*false/);
  assert.match(html, /selectionBackground:\s*"#666666"/);
  assert.match(html, /selectionForeground:\s*"#f2f2f2"/);

  const headers = await readFile(join(temp, "_headers"), "utf8");
  assert.ok(
    headers.includes(`/${manifest.wasmModule.file}\n  Cache-Control: public, max-age=31536000, immutable\n`),
    headers,
  );
  console.log("terminal demo package passed: shared Wasm module is hashed, rewritten, and immutable");
} finally {
  await rm(temp, { recursive: true, force: true });
}
