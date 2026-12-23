import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, writeTestCredentials } from "../../evals/eval-helpers";
import { TITLE_GENERATION_MARKER, type ChatToolParameters } from "../tmux-helpers";
import { completion } from "./chat-completions";

/** Decoded JSON body of one provider request; fields vary by protocol. */
export type RequestBody = {
  model: string;
  stream?: boolean;
  tools?: Array<{ type: string; name?: string; function?: { name: string; parameters?: ChatToolParameters } }>;
  messages?: Array<{ role: string; content: unknown; tool_call_id?: string }>;
  input?: unknown;
  [key: string]: unknown;
};
/** One request received by a configured-provider route of the fake server. */
type RouteRequest = { path: string; authorization: string | null; apiKey: string | null; body: RequestBody };
type RouteResponder = (body: RequestBody, index: number) => Response | Promise<Response>;
export type Protocol = "openai-chat-completions" | "openai-responses" | "anthropic-messages";

export const MAIN_MODEL = "main-model";
export const SEARCH_MODEL = "search-model";
export const VISION_MODEL = "vision-model";

/** Named SSE events (`event:` = payload `type`), as Responses and Anthropic Messages stream. */
export function typedSse(events: Array<{ type: string; [key: string]: unknown }>) {
  return new Response(events.map(event => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join(""), {
    headers: { "content-type": "text/event-stream" },
  });
}

type HostedSearchSource = { url: string; title?: string };
type HostedSearchCitation = { url: string; title: string; start: number; end: number };

/**
 * A Responses stream for one private hosted-search request: a completed
 * `web_search_call` carrying `action.sources`, then an assistant message whose
 * `output_text` carries `url_citation` annotations.
 */
export function hostedSearchResponse(input: {
  query: string;
  sources: HostedSearchSource[];
  text: string;
  citations: HostedSearchCitation[];
  usage?: { input_tokens: number; output_tokens: number };
}) {
  const search = {
    type: "web_search_call", id: "ws_fixture", status: "completed",
    action: { type: "search", query: input.query, sources: input.sources.map(source => ({ type: "url", ...source })) },
  };
  const message = {
    type: "message", id: "msg_fixture", role: "assistant", status: "completed",
    content: [{
      type: "output_text", text: input.text,
      annotations: input.citations.map(citation => ({ type: "url_citation", start_index: citation.start, end_index: citation.end, url: citation.url, title: citation.title })),
    }],
  };
  return typedSse([
    { type: "response.created", response: { id: "resp_fixture", status: "in_progress" } },
    { type: "response.output_item.added", output_index: 0, item: { ...search, status: "in_progress", action: undefined } },
    { type: "response.output_item.done", output_index: 0, item: search },
    { type: "response.output_item.added", output_index: 1, item: { ...message, status: "in_progress", content: [] } },
    { type: "response.output_text.delta", output_index: 1, content_index: 0, item_id: "msg_fixture", delta: input.text },
    { type: "response.output_item.done", output_index: 1, item: message },
    { type: "response.completed", response: { id: "resp_fixture", status: "completed", usage: input.usage ?? { input_tokens: 21, output_tokens: 9 } } },
  ]);
}

/**
 * An Anthropic Messages stream for one private `web_search_20250305` request:
 * a `server_tool_use` block, its `web_search_tool_result`, then a text block
 * carrying `web_search_result_location` citations.
 */
export function anthropicHostedSearchResponse(input: {
  query: string;
  sources: HostedSearchSource[];
  text: string;
  citations: Array<{ url: string; title: string; citedText: string }>;
}) {
  return typedSse([
    { type: "message_start", message: { id: "msg_fixture", type: "message", role: "assistant", content: [], usage: { input_tokens: 21, output_tokens: 1 } } },
    { type: "content_block_start", index: 0, content_block: { type: "server_tool_use", id: "srvtoolu_fixture", name: "web_search", input: {} } },
    { type: "content_block_delta", index: 0, delta: { type: "input_json_delta", partial_json: JSON.stringify({ query: input.query }) } },
    { type: "content_block_stop", index: 0 },
    { type: "content_block_start", index: 1, content_block: {
      type: "web_search_tool_result", tool_use_id: "srvtoolu_fixture",
      content: input.sources.map(source => ({ type: "web_search_result", url: source.url, title: source.title ?? source.url, encrypted_content: "opaque" })),
    } },
    { type: "content_block_stop", index: 1 },
    { type: "content_block_start", index: 2, content_block: { type: "text", text: "", citations: [] } },
    ...input.citations.map(citation => ({ type: "content_block_delta", index: 2, delta: {
      type: "citations_delta",
      citation: { type: "web_search_result_location", url: citation.url, title: citation.title, cited_text: citation.citedText, encrypted_index: "opaque" },
    } })),
    { type: "content_block_delta", index: 2, delta: { type: "text_delta", text: input.text } },
    { type: "content_block_stop", index: 2 },
    { type: "message_delta", delta: { stop_reason: "end_turn" }, usage: { output_tokens: 9, server_tool_use: { web_search_requests: 1 } } },
    { type: "message_stop" },
  ]);
}

/** A Responses stream carrying one plain assistant text message. */
export function responsesText(text: string) {
  const message = { type: "message", id: "msg_text", role: "assistant", status: "completed", content: [{ type: "output_text", text, annotations: [] }] };
  return typedSse([
    { type: "response.created", response: { id: "resp_text", status: "in_progress" } },
    { type: "response.output_item.added", output_index: 0, item: { ...message, status: "in_progress", content: [] } },
    { type: "response.output_text.delta", output_index: 0, content_index: 0, item_id: "msg_text", delta: text },
    { type: "response.output_item.done", output_index: 0, item: message },
    { type: "response.completed", response: { id: "resp_text", status: "completed", usage: { input_tokens: 11, output_tokens: 13 } } },
  ]);
}

type RouteConfig = { protocol: Protocol; respond?: RouteResponder; supportsVision?: boolean };

const endpointFor: Record<Protocol, string> = {
  "openai-chat-completions": "/v1/chat/completions",
  "openai-responses": "/v1/responses",
  "anthropic-messages": "/v1/messages",
};

/**
 * One loopback server hosting three configured providers under distinct base
 * paths (`/main`, `/search`, `/vision`), plus an isolated HOME whose
 * settings.json routes `model`, `search_model`, and `vision_model` to them.
 * Routes omitted from `search`/`vision` are not declared at all; `searchRoute`
 * / `visionRoute` may instead name another provider id (e.g. "main").
 */
export function createConfiguredRoutesFixture(options: {
  main: RouteResponder;
  mainProtocol?: "openai-chat-completions" | "openai-responses";
  mainSupportsFastMode?: boolean;
  search?: RouteConfig;
  vision?: RouteConfig;
  searchRoute?: string | null;
  visionRoute?: string | null;
  mainSupportsVision?: boolean;
  settings?: Record<string, unknown>;
}) {
  const home = realpathSync(createIsolatedTestHome());
  const workspace = join(home, "workspace");
  mkdirSync(workspace);
  mkdirSync(join(home, ".reirin"), { mode: 0o700 });
  const requests = { main: [] as RouteRequest[], search: [] as RouteRequest[], vision: [] as RouteRequest[], models: [] as RouteRequest[], titles: [] as RouteRequest[], unexpected: [] as RouteRequest[] };
  const mainProtocol = options.mainProtocol ?? "openai-chat-completions";
  const routes: Record<"main" | "search" | "vision", RouteConfig | undefined> = {
    main: { protocol: mainProtocol, respond: options.main },
    search: options.search,
    vision: options.vision,
  };
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(request) {
      const path = new URL(request.url).pathname;
      const text = request.method === "POST" ? await request.text() : "";
      // The fake only serves reirin's own JSON request bodies.
      const body: RequestBody = text ? JSON.parse(text) : { model: "" };
      const record = { path, authorization: request.headers.get("authorization"), apiKey: request.headers.get("x-api-key"), body };
      const segment = path.split("/")[1];
      const name = segment === "main" || segment === "search" || segment === "vision" ? segment : null;
      const route = name ? routes[name] : undefined;
      if (name && route && request.method === "GET" && path === `/${name}/v1/models`) {
        requests.models.push(record);
        const model = name === "main" ? MAIN_MODEL : name === "search" ? SEARCH_MODEL : VISION_MODEL;
        return Response.json({ data: [{ id: model }] });
      }
      if (!name || !route || path !== `/${name}${endpointFor[route.protocol]}`) {
        requests.unexpected.push(record);
        return new Response("unexpected endpoint", { status: 500 });
      }
      if (text.includes(TITLE_GENERATION_MARKER)) {
        requests.titles.push(record);
        return route.protocol === "openai-responses" ? responsesText("Fixture title") : completion(body.model, "Fixture title");
      }
      const list = requests[name];
      list.push(record);
      if (!route.respond) return new Response("no responder", { status: 500 });
      return route.respond(body, list.length - 1);
    },
  });
  const base = `http://127.0.0.1:${server.port}`;
  const providers: Record<string, unknown> = {
    main: {
      protocol: mainProtocol, base_url: `${base}/main/v1`, auth: { type: "none" },
      model_metadata: { [MAIN_MODEL]: {
        context_window: 262144, max_output_tokens: 8192, supports_tool_use: true,
        supports_vision: options.mainSupportsVision ?? false,
        ...(options.mainSupportsFastMode === undefined ? {} : { supports_fast_mode: options.mainSupportsFastMode }),
      } },
    },
  };
  if (options.search) providers.search = {
    protocol: options.search.protocol, base_url: `${base}/search${options.search.protocol === "anthropic-messages" ? "" : "/v1"}`,
    auth: { type: options.search.protocol === "anthropic-messages" ? "x-api-key" : "bearer" },
    model_metadata: { [SEARCH_MODEL]: { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } },
  };
  if (options.vision) providers.vision = {
    protocol: options.vision.protocol, base_url: `${base}/vision${options.vision.protocol === "anthropic-messages" ? "" : "/v1"}`,
    auth: { type: options.vision.protocol === "anthropic-messages" ? "x-api-key" : "bearer" },
    model_metadata: { [VISION_MODEL]: { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true, supports_vision: options.vision.supportsVision ?? true } },
  };
  const searchRoute = options.searchRoute === undefined ? (options.search ? `search/${SEARCH_MODEL}` : null) : options.searchRoute;
  const visionRoute = options.visionRoute === undefined ? (options.vision ? `vision/${VISION_MODEL}` : null) : options.visionRoute;
  const settings: Record<string, unknown> = {
    permission_mode: "auto",
    permission: { web_search: { "*": "allow" } },
    ...options.settings,
    providers,
    model: `main/${MAIN_MODEL}`,
  };
  if (searchRoute) settings.search_model = searchRoute;
  if (visionRoute) settings.vision_model = visionRoute;
  const settingsPath = join(home, ".reirin", "settings.json");
  writeFileSync(settingsPath, JSON.stringify(settings), { mode: 0o600 });
  if (options.search || options.vision) {
    writeTestCredentials(home, { providers: {
      ...(options.search ? { search: { api_key: "search-provider-token" } } : {}),
      ...(options.vision ? { vision: { api_key: "vision-provider-token" } } : {}),
    } });
  }
  const env = { HOME: home, NO_COLOR: "1" };
  return {
    home, workspace, requests, env, settings, settingsPath, baseUrl: base,
    close() { server.stop(true); cleanupIsolatedTestHome(home); },
  };
}

/** Names of the function tools advertised in one Chat Completions request. */
export function advertisedTools(body: RequestBody): string[] {
  return (body.tools ?? []).map(tool => tool.function?.name ?? tool.name ?? tool.type);
}

/** The `tool` message content answering `callId` in a Chat Completions request. */
export function chatToolResult(body: RequestBody, callId: string): string {
  const message = body.messages?.find(entry => entry.role === "tool" && entry.tool_call_id === callId);
  if (!message) throw new Error(`missing tool result for ${callId}`);
  return typeof message.content === "string" ? message.content : JSON.stringify(message.content);
}
