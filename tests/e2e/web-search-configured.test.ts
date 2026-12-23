import { describe, expect, test } from "bun:test";
import { runReirin, type ReirinRunResult } from "../evals/eval-helpers";
import { completion, toolCompletion } from "./fixtures/chat-completions";
import {
  advertisedTools,
  anthropicHostedSearchResponse,
  chatToolResult,
  createConfiguredRoutesFixture,
  hostedSearchResponse,
  MAIN_MODEL,
  SEARCH_MODEL,
} from "./fixtures/configured-routes";

const TIMEOUT = 30_000;
const QUERY = "latest Zig release";
const SOURCE_URL = "https://ziglang.org/download/";
const CITATION_URL = "https://ziglang.org/news/0.16.0/";
const CITATION_TITLE = "Zig 0.16.0 Release Notes";
const SEARCH_TEXT = "Zig 0.16.0 is the latest release.";

type AskJson = { output: string; tool_calls: Array<{ name: string; status: string }> };

function parseAsk(result: ReirinRunResult): AskJson {
  if (result.code !== 0) throw new Error(`reirin ask failed (${result.code}): ${result.stdout}\n${result.stderr}`);
  return JSON.parse(result.stdout.trim()) as AskJson;
}

describe("web_search through the configured search_model", () => {
  test("Responses hosted search returns sources and citations to the main model", async () => {
    const f = createConfiguredRoutesFixture({
      main: (body, index) => index === 0
        ? toolCompletion(body.model, "web_search", { query: QUERY }, "search_call_1")
        : completion(body.model, `Answer citing ${CITATION_URL}`),
      search: {
        protocol: "openai-responses",
        respond: () => hostedSearchResponse({
          query: QUERY,
          sources: [{ url: SOURCE_URL, title: "Zig downloads" }],
          text: SEARCH_TEXT,
          citations: [{ url: CITATION_URL, title: CITATION_TITLE, start: 0, end: SEARCH_TEXT.length }],
        }),
      },
    });
    try {
      const json = parseAsk(await runReirin(["ask", "--json", "--no-save", "Search the web for the latest Zig release."], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT }));
      expect(json.output).toContain(CITATION_URL);
      expect(json.tool_calls.map(call => [call.name, call.status])).toEqual([["web_search", "success"]]);
      expect(f.requests.unexpected).toEqual([]);

      // The main model sees web_search only as an ordinary function tool.
      expect(f.requests.main).toHaveLength(2);
      const mainTool = f.requests.main[0].body.tools?.find(tool => tool.function?.name === "web_search");
      expect(mainTool?.type).toBe("function");
      expect(JSON.stringify(f.requests.main[0].body)).not.toContain('"type":"web_search"');

      // One private request to the search provider carrying only the hosted tool.
      expect(f.requests.search).toHaveLength(1);
      const search = f.requests.search[0];
      expect(search.path).toBe("/search/v1/responses");
      expect(search.authorization).toBe("Bearer search-provider-token");
      expect(search.body.model).toBe(SEARCH_MODEL);
      expect(search.body.stream).toBe(true);
      expect(search.body.tools).toEqual([{ type: "web_search" }]);
      expect(JSON.stringify(search.body.input)).toContain(QUERY);
      expect(f.requests.main.every(request => request.body.model === MAIN_MODEL)).toBe(true);

      // Sources and citations land in the transcript as the tool result.
      const result = chatToolResult(f.requests.main[1].body, "search_call_1");
      expect(result).toContain(SOURCE_URL);
      expect(result).toContain(CITATION_URL);
      expect(result).toContain(CITATION_TITLE);
      expect(result).toContain(SEARCH_TEXT);
    } finally { f.close(); }
  }, TIMEOUT);

  test("Anthropic hosted search uses web_search_20250305 and returns citations", async () => {
    const citedText = "Zig 0.16.0 released";
    const f = createConfiguredRoutesFixture({
      main: (body, index) => index === 0
        ? toolCompletion(body.model, "web_search", { query: QUERY }, "search_call_1")
        : completion(body.model, "anthropic search answered"),
      search: {
        protocol: "anthropic-messages",
        respond: () => anthropicHostedSearchResponse({
          query: QUERY,
          sources: [{ url: SOURCE_URL, title: "Zig downloads" }],
          text: SEARCH_TEXT,
          citations: [{ url: CITATION_URL, title: CITATION_TITLE, citedText }],
        }),
      },
    });
    try {
      const json = parseAsk(await runReirin(["ask", "--json", "--no-save", "Search the web for the latest Zig release."], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT }));
      expect(json.output).toBe("anthropic search answered");
      expect(json.tool_calls.map(call => [call.name, call.status])).toEqual([["web_search", "success"]]);
      expect(f.requests.unexpected).toEqual([]);
      expect(f.requests.main).toHaveLength(2);

      expect(f.requests.search).toHaveLength(1);
      const search = f.requests.search[0];
      expect(search.path).toBe("/search/v1/messages");
      expect(search.apiKey).toBe("search-provider-token");
      expect(search.authorization).toBeNull();
      expect(search.body.model).toBe(SEARCH_MODEL);
      expect(search.body.tools).toHaveLength(1);
      expect(search.body.tools?.[0]).toMatchObject({ type: "web_search_20250305", name: "web_search" });
      expect(JSON.stringify(search.body.messages)).toContain(QUERY);

      const result = chatToolResult(f.requests.main[1].body, "search_call_1");
      expect(result).toContain(SOURCE_URL);
      expect(result).toContain(CITATION_URL);
      expect(result).toContain(CITATION_TITLE);
      expect(result).toContain(citedText);
    } finally { f.close(); }
  }, TIMEOUT);

  test.each([
    ["search_model is unset", {}],
    ["search_model points at a Chat Completions provider", { searchRoute: `main/${MAIN_MODEL}` }],
  ] as const)("web_search is not advertised when %s", async (_label, routing) => {
    const f = createConfiguredRoutesFixture({ main: body => completion(body.model, "no search available"), ...routing });
    try {
      expect(f.settings.search_model).toBe("searchRoute" in routing ? routing.searchRoute : undefined);
      const json = parseAsk(await runReirin(["ask", "--json", "--no-save", "Search the web for the latest Zig release."], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT }));
      expect(json.output).toBe("no search available");
      expect(f.requests.main).toHaveLength(1);
      const tools = advertisedTools(f.requests.main[0].body);
      expect(tools).toContain("web_fetch");
      expect(tools).not.toContain("web_search");
      expect(f.requests.search).toEqual([]);
      expect(f.requests.unexpected).toEqual([]);
    } finally { f.close(); }
  }, TIMEOUT);
});
