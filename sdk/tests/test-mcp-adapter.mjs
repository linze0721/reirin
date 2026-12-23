#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { spawn } from "node:child_process";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { providerOptions, startChatCompletionsServer, textChunks, toolChunks } from "./fixtures/chat-completions.mjs";
import { createMcpAdapter } from "../mcp.js";

const imageError = process.argv[4] === "images-error";
const imageOnly = process.argv[4] === "image-only";
const imageMode = imageError || imageOnly || process.argv[4] === "images";
const imageData = Buffer.concat([Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=", "base64"), Buffer.alloc(80 * 1024)]).toString("base64");
let toolCalls = 0;
const transport = process.argv[2] || "stdio";
const backend = process.argv[3] || (transport === "stdio" ? "native" : "wasm");
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const toolDescription = "MCP tool usage and parameter guidance. ".repeat(64);
let mcpClosed = false;

function rpcClient(send, close) {
  let nextId = 1;
  const pending = new Map();
  const receive = (message) => {
    const waiter = pending.get(message.id);
    if (!waiter) return;
    pending.delete(message.id);
    if (message.error) waiter.reject(new Error(message.error.message));
    else waiter.resolve(message.result);
  };
  const request = (method, params = {}) => new Promise((resolveRequest, reject) => {
    const id = nextId++;
    pending.set(id, { resolve: resolveRequest, reject });
    send({ jsonrpc: "2.0", id, method, params }, receive).catch((error) => {
      pending.delete(id);
      reject(error);
    });
  });
  return {
    initialize: () => request("initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "libreirin-test", version: "1" } }),
    listTools: (params) => request("tools/list", params),
    callTool: (params, resultSchema, options) => {
      assert.equal(resultSchema, undefined);
      assert.ok(options?.signal instanceof AbortSignal);
      toolCalls += 1;
      return request("tools/call", params);
    },
    readResource: (params) => request("resources/read", params),
    getPrompt: (params) => request("prompts/get", params),
    async close() { await close(); mcpClosed = true; },
    receive,
  };
}

let mcpServer;
let mcpClient;
if (transport === "stdio") {
  const child = spawn(process.execPath, [resolve(scriptDir, "fixtures/mcp-stdio-server.mjs")], { stdio: ["pipe", "pipe", "inherit"] });
  let client;
  client = rpcClient(async (message) => { child.stdin.write(`${JSON.stringify(message)}\n`); }, async () => {
    child.stdin.end();
    await new Promise((resolveExit) => child.once("exit", resolveExit));
  });
  createInterface({ input: child.stdout }).on("line", (line) => client.receive(JSON.parse(line)));
  mcpClient = client;
} else {
  const dispatch = ({ id, method, params }) => {
    if (method === "initialize") return { jsonrpc: "2.0", id, result: { protocolVersion: "2025-06-18", capabilities: { tools: {}, resources: {}, prompts: {} }, serverInfo: { name: "http-fixture", version: "1" } } };
    if (method === "tools/list" && params.cursor === undefined) return { jsonrpc: "2.0", id, result: { tools: [], nextCursor: "tools-page" } };
    if (method === "tools/list") return { jsonrpc: "2.0", id, result: { tools: [{ name: "echo", description: toolDescription, inputSchema: { type: "object", properties: { value: { type: "string" } }, required: ["value"] } }] } };
    if (method === "tools/call") return { jsonrpc: "2.0", id, result: imageMode ? { isError: imageError, content: [{ type: "image", mimeType: "image/png", data: imageData }], structuredContent: imageOnly ? undefined : { label: "screenshot" } } : { content: [{ type: "text", text: `mcp:${params.arguments.value}` }] } };
    if (method === "resources/read") return { jsonrpc: "2.0", id, result: { contents: [{ uri: params.uri, text: "resource context" }] } };
    if (method === "prompts/get") return { jsonrpc: "2.0", id, result: { messages: [{ role: "user", content: { type: "text", text: "prompt context" } }] } };
    return { jsonrpc: "2.0", id, error: { code: -32601, message: "Method not found" } };
  };
  mcpServer = createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify(dispatch(JSON.parse(Buffer.concat(chunks).toString("utf8")))));
  });
  await new Promise((resolveListen) => mcpServer.listen(0, "127.0.0.1", resolveListen));
  const endpoint = `http://127.0.0.1:${mcpServer.address().port}/mcp`;
  mcpClient = rpcClient(async (message, receive) => {
    const response = await fetch(endpoint, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(message) });
    receive(await response.json());
  }, async () => {
    mcpServer.closeAllConnections();
    await new Promise((resolveClose) => mcpServer.close(resolveClose));
  });
}

await mcpClient.initialize();
const adapter = await createMcpAdapter(mcpClient, {
  prefix: "mcp_",
  resources: ["memory://fixture"],
  prompts: ["fixture"],
});
assert.ok(adapter.instructions.includes("resource context"));
assert.ok(adapter.instructions.includes("prompt context"));

const model = "mcp-model";
let modelRequests = 0;
const server = await startChatCompletionsServer((payload) => {
  modelRequests += 1;
  const body = JSON.stringify(payload);
  if (modelRequests === 1) {
    assert.ok(body.includes("resource context") && body.includes("prompt context"));
    const echo = payload.tools.find((tool) => tool.function?.name === "mcp_echo");
    assert.ok(echo);
    if (transport === "http") {
      // Paged MCP metadata reaches the model; the provider codec caps each
      // description at 1024 bytes with an explicit truncation marker.
      const marker = "... [truncated]";
      assert.equal(echo.function.description, toolDescription.slice(0, 1024 - marker.length) + marker);
    }
    return toolChunks(model, "mcp_echo", { value: "hello" }, "mcp_1");
  }
  if (imageMode) {
    // Chat Completions tool messages are text-only and carry no error flag;
    // tool images (including from failed calls) follow in one user message.
    const result = payload.messages.find((message) => message.role === "tool" && message.tool_call_id === "mcp_1");
    assert.equal(typeof result?.content, "string", JSON.stringify(result));
    if (!imageOnly) assert.ok(result.content.includes("screenshot"), result.content);
    const images = payload.messages
      .filter((message) => message.role === "user" && Array.isArray(message.content))
      .flatMap((message) => message.content)
      .filter((part) => part.type === "image_url");
    assert.deepEqual(images, [{ type: "image_url", image_url: { url: `data:image/png;base64,${imageData}` } }]);
  } else assert.ok(body.includes("mcp:hello"));
  return textChunks(model, "done");
});

let agent;
try {
  const options = {
    backend,
    nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node"),
    ...(backend === "wasm" ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm")) } : {}),
    tools: adapter.tools,
    instructions: adapter.instructions,
    ...providerOptions(server.baseUrl, model, {
      model_metadata: { [model]: { supports_tool_use: true, supports_vision: imageMode } },
    }),
  };
  agent = await createReirinAgent(options);
  const turn = agent.prompt("use MCP");
  let text = "";
  for await (const event of turn) if (event.type === "text_delta") text += event.delta;
  assert.equal(text, "done");
  assert.equal((await turn.result).stopReason, "end_turn");
  if (imageMode) {
    const checkpoint = await agent.checkpoint();
    await agent.close();
    agent = await createReirinAgent({ ...options, checkpoint });
    const resumed = agent.prompt("Describe that screenshot again");
    for await (const event of resumed) {}
    assert.equal((await resumed.result).stopReason, "end_turn");
    assert.equal(modelRequests, 3);
  }
  assert.equal(toolCalls, 1, "result transfer or restore must never repeat the MCP effect");
  await agent.close();
  agent = null;
  await adapter.close();
  assert.equal(mcpClosed, true);
  console.log(`${transport}/${backend} MCP adapter integration passed`);
} finally {
  await agent?.close().catch(() => {});
  await adapter.close().catch(() => {});
  await server.close();
}
