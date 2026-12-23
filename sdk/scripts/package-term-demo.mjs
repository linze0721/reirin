#!/usr/bin/env node
import { createHash } from "node:crypto";
import { mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { basename, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const repoRoot = resolve(scriptDir, "../..");
const outputDir = resolve(process.argv[2] || resolve(repoRoot, "sdk/dist/term-demo"));
const htmlPath = resolve(repoRoot, "sdk/term-demo.html");
const browserPath = resolve(repoRoot, "sdk/browser.js");
const sdkPath = resolve(repoRoot, "sdk/reirin-sdk.js");
const coreOutputPath = resolve(repoRoot, "sdk/core-output.js");
const wasmModulePath = resolve(repoRoot, "sdk/wasm-module.js");
const wasmPath = resolve(repoRoot, "zig-out/bin/reirin-term.wasm");

const [htmlSource, browserBytes, sdkSource, coreOutputBytes, wasmModuleBytes, wasmBytes, licenseBytes, noticesBytes] = await Promise.all([
  readFile(htmlPath, "utf8"),
  readFile(browserPath),
  readFile(sdkPath),
  readFile(coreOutputPath),
  readFile(wasmModulePath),
  readFile(wasmPath),
  readFile(resolve(repoRoot, "LICENSE")),
  readFile(resolve(repoRoot, "THIRD_PARTY_NOTICES.md")),
]);

const digest = (bytes) => createHash("sha256").update(bytes).digest("hex");
const integrity = (bytes) => `sha256-${createHash("sha256").update(bytes).digest("base64")}`;
const coreOutputHash = digest(coreOutputBytes);
const coreOutputName = `core-output.${coreOutputHash}.js`;
const wasmModuleHash = digest(wasmModuleBytes);
const wasmModuleName = `wasm-module.${wasmModuleHash}.js`;
const sdkBytes = Buffer.from(sdkSource.toString()
  .replace('from "./core-output.js";', `from "./${coreOutputName}";`)
  .replace('from "./wasm-module.js";', `from "./${wasmModuleName}";`));
const sdkHash = digest(sdkBytes);
const wasmHash = digest(wasmBytes);
const sdkName = `reirin-sdk.${sdkHash}.js`;
const wasmName = `reirin-term.${wasmHash}.wasm`;
const packagedBrowser = Buffer.from(
  browserBytes.toString().replace('from "./reirin-sdk.js";', `from "./${sdkName}";`),
);
const browserHash = digest(packagedBrowser);
const browserName = `browser.${browserHash}.js`;

const replacements = [
  ['const reirinWasmAsset = "./reirin-term.wasm";', `const reirinWasmAsset = "./${wasmName}";`],
  ['const reirinWasmIntegrity = "";', `const reirinWasmIntegrity = "${integrity(wasmBytes)}";`],
  ['from "./browser.js";', `from "./${browserName}";`],
];
let html = htmlSource;
for (const [source, replacement] of replacements) {
  const first = html.indexOf(source);
  if (first < 0 || html.indexOf(source, first + source.length) >= 0) {
    throw new Error(`expected exactly one packaging placeholder: ${source}`);
  }
  html = html.replace(source, replacement);
}

await rm(outputDir, { recursive: true, force: true });
await mkdir(outputDir, { recursive: true });
// Static-host cache rules in the common `_headers` format: HTML and the
// manifest revalidate; content-hashed assets are immutable.
const revalidate = "public, max-age=0, must-revalidate";
const immutable = "public, max-age=31536000, immutable";
const cacheRules = [
  ["/", revalidate],
  ["/index.html", revalidate],
  [`/${browserName}`, immutable],
  [`/${sdkName}`, immutable],
  [`/${coreOutputName}`, immutable],
  [`/${wasmModuleName}`, immutable],
  [`/${wasmName}`, immutable],
  ["/manifest.json", "no-store"],
  ["/LICENSE", revalidate],
  ["/THIRD_PARTY_NOTICES.md", revalidate],
];
const headersFile = cacheRules.map(([path, value]) => `${path}\n  Cache-Control: ${value}\n`).join("");
await Promise.all([
  writeFile(resolve(outputDir, "index.html"), html),
  writeFile(resolve(outputDir, browserName), packagedBrowser),
  writeFile(resolve(outputDir, sdkName), sdkBytes),
  writeFile(resolve(outputDir, coreOutputName), coreOutputBytes),
  writeFile(resolve(outputDir, wasmModuleName), wasmModuleBytes),
  writeFile(resolve(outputDir, wasmName), wasmBytes),
  writeFile(resolve(outputDir, "_headers"), headersFile),
  writeFile(resolve(outputDir, "LICENSE"), licenseBytes),
  writeFile(resolve(outputDir, "THIRD_PARTY_NOTICES.md"), noticesBytes),
]);

const manifest = {
  html: "index.html",
  browser: { file: browserName, sha256: digest(packagedBrowser), bytes: packagedBrowser.byteLength },
  sdk: { file: sdkName, sha256: sdkHash, bytes: sdkBytes.byteLength },
  coreOutput: { file: coreOutputName, sha256: coreOutputHash, bytes: coreOutputBytes.byteLength },
  wasmModule: { file: wasmModuleName, sha256: wasmModuleHash, bytes: wasmModuleBytes.byteLength },
  wasm: { file: wasmName, sha256: wasmHash, integrity: integrity(wasmBytes), bytes: wasmBytes.byteLength },
  license: { file: "LICENSE", sha256: digest(licenseBytes), bytes: licenseBytes.byteLength },
  notices: { file: "THIRD_PARTY_NOTICES.md", sha256: digest(noticesBytes), bytes: noticesBytes.byteLength },
};
await writeFile(resolve(outputDir, "manifest.json"), `${JSON.stringify(manifest, null, 2)}\n`);

console.log(`packaged ${basename(outputDir)}`);
console.log(`  ${browserName}`);
console.log(`  ${sdkName}`);
console.log(`  ${coreOutputName}`);
console.log(`  ${wasmModuleName}`);
console.log(`  ${wasmName}`);
console.log("  LICENSE");
console.log("  THIRD_PARTY_NOTICES.md");
