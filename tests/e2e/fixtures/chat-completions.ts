import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, writeTestConfig, writeTestCredentials } from "../../evals/eval-helpers";

export function completion(model: string, text = "local reply", inputTokens = 12) {
  const chunks = [
    { id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] },
    { id: "chat-local", model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
    { id: "chat-local", model, choices: [], usage: { prompt_tokens: inputTokens, completion_tokens: 3, total_tokens: inputTokens + 3 } },
  ];
  return new Response(chunks.map(value => `data: ${JSON.stringify(value)}\n\n`).join("") + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
}

export function toolCompletion(model: string, name: string, args: unknown, callId = "call-local") {
  const chunks = [
    { id: "chat-tool", model, choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: callId, type: "function", function: { name, arguments: JSON.stringify(args) } }] }, finish_reason: null }] },
    { id: "chat-tool", model, choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] },
  ];
  return new Response(chunks.map(value => `data: ${JSON.stringify(value)}\n\n`).join("") + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
}

export function createConfiguredProviderFixture(respond?: (body: any) => Response | Promise<Response>, listedModels?: readonly string[]) {
  const home = realpathSync(createIsolatedTestHome());
  const workspace = join(home, "workspace");
  mkdirSync(workspace);
  mkdirSync(join(home, ".reirin"), { mode: 0o700 });
  const requests: Array<{ path: string; authorization: string | null; body: any }> = [];
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(request) {
      const path = new URL(request.url).pathname;
      if (path === "/models-dev" && listedModels) return Response.json({});
      const body = request.method === "POST" ? await request.json() : null;
      requests.push({ path, authorization: request.headers.get("authorization"), body });
      if (path === "/v1/models" && listedModels) return Response.json({ data: listedModels.map(id => ({ id })) });
      if (path !== "/v1/chat/completions") return new Response("unexpected endpoint", { status: 500 });
      return respond ? respond(body) : completion((body as any).model);
    },
  });
  const settingsPath = join(home, ".reirin", "settings.json");
  const settings = {
    provider: "local", permission_mode: "ask",
    notifications: { turn_end: false, attention_required: false, max: false },
    telemetry: { enabled: false },
    providers: {
      local: { protocol: "openai-chat-completions", base_url: `http://127.0.0.1:${server.port}/v1`, auth: { type: "none" }, model_metadata: { "local-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } } },
      remote: { protocol: "openai-chat-completions", base_url: `http://127.0.0.1:${server.port}/v1`, auth: { type: "bearer" }, model_metadata: { "remote-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } } },
    },
    models: { local: "local-model", remote: "remote-model" },
  };
  const save = () => writeFileSync(settingsPath, JSON.stringify(settings), { mode: 0o600 });
  save();
  writeTestCredentials(home, { providers: { remote: { api_key: "own-provider-token" } } });
  if (listedModels) writeTestConfig(home, { models_dev_url: `http://127.0.0.1:${server.port}/models-dev` });
  const env = { HOME: home, NO_COLOR: "1" };
  return { home, workspace, requests, env, settings, settingsPath, save, close() { server.stop(true); cleanupIsolatedTestHome(home); } };
}
