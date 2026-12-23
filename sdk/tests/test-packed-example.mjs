#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { createServer } from "node:http";
import { spawnSync } from "node:child_process";
import { cp, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const backend = process.argv[3] || "native";
const format = process.argv[4] || "esm";
if (process.argv[2] !== "--installed") {
  const temp = await mkdtemp(resolve(tmpdir(), "libreirin-packed-"));
  function run(command, args, cwd) {
    const result = spawnSync(command, args, { cwd, encoding: "utf8", timeout: 120_000 });
    if (result.error) throw result.error;
    assert.equal(result.status, 0, `${result.stdout}\n${result.stderr}`);
    return result.stdout;
  }
  try {
    const input = resolve(process.argv[2]);
    const consumer = resolve(temp, "consumer");
    await mkdir(consumer);
    await writeFile(resolve(consumer, "package.json"), '{"private":true,"type":"module"}\n');
    const archive = input.endsWith(".tgz") ? input : resolve(temp,
      JSON.parse(run("npm", ["pack", input, "--ignore-scripts", "--pack-destination", temp, "--json"], temp))[0].filename);
    run("npm", ["install", "--ignore-scripts", "--no-audit", "--no-fund", archive], consumer);
    await cp(fileURLToPath(import.meta.url), resolve(consumer, "example.mjs"));
    console.log(run(process.execPath, [...process.execArgv, "example.mjs", "--installed", backend, format], consumer).trim());
  } finally {
    await rm(temp, { recursive: true, force: true });
  }
} else {
  const { createReirinAgent, createReirinTerminal, getBackendInfo } = format === "cjs" ? createRequire(import.meta.url)("libreirin") : await import("libreirin");
  const { createMcpAdapter } = await import("libreirin/mcp");
  const { createSkillsAdapter } = await import("libreirin/skills");
  assert.equal(typeof createMcpAdapter, "function");
  assert.equal(typeof createSkillsAdapter, "function");

  for (const makeOptions of [
    (key, value) => ({ [key]: value }),
    (key, value) => Object.create({ [key]: value }),
    (key, value) => Object.defineProperty({}, key, { value }),
  ]) {
    for (const invalid of [null, false, 0, "", "other"]) {
      await assert.rejects(getBackendInfo(makeOptions("backend", invalid)), TypeError);
      await assert.rejects(getBackendInfo(makeOptions("surface", invalid)), TypeError);
      const backendError = { name: "TypeError", message: 'backend must be "auto", "native", or "wasm"' };
      await assert.rejects(createReirinAgent(makeOptions("backend", invalid)), backendError);
      await assert.rejects(createReirinTerminal(makeOptions("backend", invalid)), backendError);
    }
    for (const value of [undefined, "auto", "native", "wasm"]) {
      assert.deepEqual(await getBackendInfo(makeOptions("backend", value)), await getBackendInfo({ backend: value }));
    }
    assert.deepEqual(await getBackendInfo(makeOptions("surface", undefined)), await getBackendInfo());
    assert.deepEqual(await getBackendInfo(makeOptions("nativeAddon", false)), await getBackendInfo({ nativeAddon: false }));
  }
  assert.deepEqual(await getBackendInfo({ backend: undefined, surface: undefined }), await getBackendInfo());
  assert.deepEqual(await getBackendInfo({ backend: "auto", surface: "agent" }), await getBackendInfo());
  for (const select of [getBackendInfo, createReirinAgent, createReirinTerminal]) {
    let reads = 0;
    const options = { backend: "native", get nativeAddon() { reads++; this.backend = null; } };
    await assert.rejects(select(options), { name: "TypeError", message: 'backend must be "auto", "native", or "wasm"' });
    assert.equal(reads, 1);
  }

  // Self-contained: this file is copied into an isolated consumer.
  let requestedAuthorization;
  let requestedModel;
  const server = createServer((request, response) => {
    let raw = "";
    request.setEncoding("utf8");
    request.on("data", (chunk) => { raw += chunk; });
    request.on("end", () => {
      assert.equal(`${request.method} ${request.url}`, "POST /v1/chat/completions");
      requestedAuthorization = request.headers.authorization;
      requestedModel = JSON.parse(raw).model;
      const chunk = (value) => `data: ${JSON.stringify({ id: "packed", model: "packed-model", ...value })}\n\n`;
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.end(
        chunk({ choices: [{ index: 0, delta: { role: "assistant", content: "packed" }, finish_reason: null }] }) +
        chunk({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] }) +
        chunk({ choices: [], usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } }) +
        "data: [DONE]\n\n",
      );
    });
  });
  await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));

  const agent = await createReirinAgent({
    backend,
    providers: {
      packed: {
        protocol: "openai-chat-completions",
        base_url: `http://127.0.0.1:${server.address().port}/v1`,
        auth: { type: "bearer", env: "PACKED_KEY" },
      },
    },
    model: "packed:packed-model",
    credentials: { PACKED_KEY: "packed-key" },
  });
  try {
    assert.deepEqual(Object.keys(agent).sort(), ["checkpoint", "close", "prompt"]);
    const turn = agent.prompt("hello");
    let text = "";
    for await (const event of turn) if (event.type === "text_delta") text += event.delta;
    assert.equal(text, "packed");
    assert.deepEqual(await turn.result, { stopReason: "end_turn", usage: { inputTokens: 1, outputTokens: 1 } });
    assert.equal(requestedAuthorization, "Bearer packed-key");
    assert.equal(requestedModel, "packed-model");
    assert.ok((await agent.checkpoint()).length > 48);
    await agent.close();
    console.log(`${format} ${backend} packed libreirin example passed`);
  } finally {
    await agent.close().catch(() => {});
    server.closeAllConnections();
    await new Promise((resolveClose) => server.close(resolveClose));
  }
}
