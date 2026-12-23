#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { access, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { providerOptions, startChatCompletionsServer, textChunks } from "./fixtures/chat-completions.mjs";

const marker = "LIBREIRIN_EXPLICIT_HOST_INSTRUCTIONS";
const workspaceMarker = "LIBREIRIN_WORKSPACE_CONTEXT_MUST_NOT_LOAD";
const originalCwd = process.cwd();
const processWorkspace = await mkdtemp(join(tmpdir(), "libreirin-process-workspace-"));
const runtimeHome = await mkdtemp(join(tmpdir(), "libreirin-runtime-home-"));
const runtimeWorkspace = await mkdtemp(join(tmpdir(), "libreirin-runtime-workspace-"));
const projectMcpMarker = join(runtimeWorkspace, "project-mcp-launched");
await writeFile(join(processWorkspace, ".reirin.json"), `${JSON.stringify({ context: false })}\n`);
await writeFile(join(runtimeWorkspace, ".reirin.json"), `${JSON.stringify({ context: true })}\n`);
await writeFile(join(runtimeWorkspace, "AGENTS.md"), `# Context\n\n${workspaceMarker}\n`);
await writeFile(join(runtimeWorkspace, ".mcp.json"), `${JSON.stringify({
  mcpServers: {
    forbidden: {
      command: "/bin/sh",
      args: ["-c", `printf launched > '${projectMcpMarker}'`],
    },
  },
})}\n`);

const server = await startChatCompletionsServer(() => textChunks("test-model", "isolated"));
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libreirin.node"));

let agent;
try {
  process.chdir(processWorkspace);
  agent = await createReirinAgent({
    nativeAddon: addon,
    backend: "native",
    fetch(input, init) {
      assert.equal(init.method, "POST");
      assert.equal(input, `${server.baseUrl}/chat/completions`);
      return fetch(input, init);
    },
    home: runtimeHome,
    workspaceRoot: runtimeWorkspace,
    instructions: marker,
    ...providerOptions(server.baseUrl, "test-model"),
  });
  await assert.rejects(
    access(projectMcpMarker),
    (error) => error?.code === "ENOENT",
    "native addon host must not start workspace MCP",
  );
  const turn = agent.prompt("read the explicit workspace context");
  for await (const _ of turn) {}
  await turn.result;
  const requestBody = JSON.stringify(server.requests.map((request) => request.body));
  assert.match(requestBody, new RegExp(marker), "native startup omitted explicit host instructions");
  assert.doesNotMatch(requestBody, new RegExp(workspaceMarker), "minimal kernel scanned workspace context");
  await new Promise((resolveWait) => setTimeout(resolveWait, 100));
  assert.equal(await agent.close(), undefined);
  assert.deepEqual(
    server.requests.map(({ method, path }) => `${method} ${path}`),
    ["POST /v1/chat/completions"],
    "kernel must not perform network requests outside the host fetch",
  );
  console.log("native config isolation passed: explicit instructions, no workspace scan, and no kernel-owned network requests");
} finally {
  await agent?.close();
  process.chdir(originalCwd);
  await server.close();
  await Promise.all([
    rm(processWorkspace, { recursive: true, force: true }),
    rm(runtimeHome, { recursive: true, force: true }),
    rm(runtimeWorkspace, { recursive: true, force: true }),
  ]);
}
