import { afterEach, describe, expect, test } from "bun:test";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN, runReirin } from "../evals/eval-helpers";
import { findLog, matchesLog, readTelemetry } from "./telemetry-log";
import {
  startContentLengthMcpHttpFixture,
  type ContentLengthResponseType,
} from "./fixtures/mcp-content-length-http";
import {
  MODERN_HTTP_TOOL_RESULT,
  MODERN_MCP_VERSION,
  startModernMcpHttpFixture,
  type ModernHttpMode,
} from "./fixtures/mcp-modern-http";
import {
  chatContentText,
  debugArgs,
  fakeProviderFinalText,
  parseChatRequest,
  fakeProviderToolCall,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
  writeTestConfig,
} from "./tmux-helpers";

const TOOL_NAME = "mcp_fixture_echo";

let cleanupRoot: string | null = null;
let fixture: ReturnType<typeof startModernMcpHttpFixture> | null = null;
let contentLengthFixture: Awaited<
  ReturnType<typeof startContentLengthMcpHttpFixture>
> | null = null;
let gateway: ReturnType<typeof startFakeProvider> | null = null;
let tui: TmuxSession | null = null;

afterEach(async () => {
  const activeTui = tui;
  const activeGateway = gateway;
  const activeFixture = fixture;
  const activeContentLengthFixture = contentLengthFixture;
  const activeCleanupRoot = cleanupRoot;
  tui = null;
  gateway = null;
  fixture = null;
  contentLengthFixture = null;
  cleanupRoot = null;

  if (activeTui) await activeTui.kill();
  activeGateway?.stop();
  activeFixture?.stop();
  if (activeContentLengthFixture) await activeContentLengthFixture.stop();
  if (activeCleanupRoot) {
    rmSync(activeCleanupRoot, { recursive: true, force: true });
  }
});

function createRoot(
  label: string,
  activeFixture?: { url: string },
  operationTimeoutMs = 5_000,
  required = false,
) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `reirin-mcp-http-${label}-`)));
  cleanupRoot = root;
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".reirin", "settings.json"),
    JSON.stringify({ permission_mode: "auto" }),
  );
  writeTestConfig(home, { mcp_protocol_version: MODERN_MCP_VERSION });
  writeFileSync(
    join(home, ".reirin", "mcp.json"),
    JSON.stringify({
      mcp: activeFixture ? {
        fixture: {
          type: "http",
          url: activeFixture.url,
          headers: { "X-Workspace": "one" },
          ...(required ? { required: true } : {}),
          startup_timeout_ms: 5_000,
          operation_timeout_ms: operationTimeoutMs,
        },
      } : {},
    }),
  );
  const telemetryLogPath = join(root, "telemetry.jsonl");
  const traceArgs = debugArgs({
    logLevel: "debug",
    logScopes: "mcp",
    telemetryLog: telemetryLogPath,
  });
  return { root, home, workspace, telemetryLogPath, traceArgs };
}

function shellQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

function startToolGateway(finalText: string) {
  return startFakeProvider([
    fakeProviderToolCall("select_mcp", "mcp_select_tool", { name: TOOL_NAME }),
    fakeProviderToolCall("call_mcp", TOOL_NAME, { text: "hello" }),
    fakeProviderFinalText(finalText),
  ]);
}

function toolResultText(body: string, toolCallId: string): string {
  const result = parseChatRequest(body).messages.find((message) =>
    message.role === "tool" && message.tool_call_id === toolCallId
  );
  if (!result) throw new Error(`Missing tool result for ${toolCallId}`);
  return chatContentText(result.content);
}

function preserveHttpFailure(
  label: string,
  root: ReturnType<typeof createRoot>,
  result: Awaited<ReturnType<typeof runReirin>>,
  activeFixture: ReturnType<typeof startModernMcpHttpFixture>,
  activeGateway: ReturnType<typeof startFakeProvider>,
  force = false,
): void {
  if (result.code === 0 && !force) return;
  cleanupRoot = null;
  writeFileSync(join(root.root, "reirin-stdout.log"), result.stdout);
  writeFileSync(join(root.root, "reirin-stderr.log"), result.stderr);
  writeFileSync(
    join(root.root, "failure.json"),
    JSON.stringify({
      label,
      result,
      fixtureRequests: activeFixture.requests,
      gatewayRequests: activeGateway.requests.map((request) => request.body),
    }, null, 2),
  );
  throw new Error(`reirin ${label} failed; retained artifacts: ${root.root}`);
}

function assertModernWire(
  activeFixture: ReturnType<typeof startModernMcpHttpFixture>,
) {
  expect(activeFixture.requests.map((entry) => entry.message.method)).toEqual([
    "server/discover",
    "tools/list",
    "tools/call",
  ]);
  expect(activeFixture.httpMethods).toEqual(["POST", "POST", "POST"]);
  for (const entry of activeFixture.requests) {
    const meta = entry.message.params?._meta;
    expect(meta?.["io.modelcontextprotocol/protocolVersion"]).toBe(
      MODERN_MCP_VERSION,
    );
    expect(meta?.["io.modelcontextprotocol/clientCapabilities"]).toEqual({});
    expect(entry.headers.accept).toBe(
      "application/json, text/event-stream",
    );
    expect(entry.headers["mcp-protocol-version"]).toBe(MODERN_MCP_VERSION);
    expect(entry.headers["mcp-method"]).toBe(entry.message.method);
    expect(entry.headers["x-workspace"]).toBe("one");
    expect(entry.headers["mcp-session-id"]).toBeUndefined();
    expect(entry.headers["last-event-id"]).toBeUndefined();
  }
  const call = activeFixture.requests[2]!;
  expect(call.headers["mcp-name"]).toBe("echo");
  expect(call.headers["mcp-param-text"]).toBe("hello");
}

describe("modern MCP Streamable HTTP", () => {
  test("an OAuth-configured server failure does not invent an authentication challenge", async () => {
    let hits = 0;
    const failing = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch() {
        hits += 1;
        return new Response("server unavailable", { status: 500 });
      },
    });
    const root = createRoot("oauth-server-failure", { url: `http://127.0.0.1:${failing.port}/mcp` });
    writeFileSync(join(root.home, ".reirin", "mcp.json"), JSON.stringify({
      mcp: {
        fixture: {
          type: "http",
          url: `http://127.0.0.1:${failing.port}/mcp`,
          oauth: { client_id: "fixture-client" },
          startup_timeout_ms: 1_000,
        },
      },
    }));
    gateway = startFakeProvider([
      fakeProviderToolCall("search_fixture", "find_tool", { query: "fixture", server: "fixture" }),
      fakeProviderFinalText("Server failure observed."),
    ]);
    try {
      const result = await runReirin(["ask", "--json", "--auto", "--no-save", "Find the fixture tools"], {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 15_000,
      });
      expect(result.code).toBe(0);
      expect(hits).toBeGreaterThan(0);
      expect(gateway.requests.length).toBe(2);
      expect(gateway.requests[1]!.body).not.toContain("authentication_required");
    } finally {
      failing.stop(true);
    }
  }, 20_000);

  test("MongoDB-like session-required discovery falls back to legacy initialize", async () => {
    fixture = startModernMcpHttpFixture("legacy_session_required");
    const root = createRoot("mongodb-legacy-fallback", fixture);

    const result = await runReirin(
      [...root.traceArgs, "mcp", "list", "--connect"],
      {
        cwd: root.workspace,
        env: { HOME: root.home },
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(result.stderr).toBe("");
    expect(result.stdout).toMatch(/fixture[\s\S]{0,240}state=ready/);
    expect(result.stdout).toContain("protocol=2025-11-25");
    expect(result.stdout).toContain(
      "negotiated_name=mongodb-managed-fixture negotiated_version=1.0.0",
    );
    expect(result.stdout).toContain("tools=1");
    expect(fixture.requests.map((entry) => entry.message.method)).toEqual([
      "server/discover",
      "initialize",
      "notifications/initialized",
      "tools/list",
    ]);
  }, 25_000);

  test("GitMCP-like plain-text discovery error falls back to legacy initialize", async () => {
    fixture = startModernMcpHttpFixture("legacy_plaintext_session_required");
    const root = createRoot("gitmcp-legacy-fallback", fixture);

    const result = await runReirin(
      [...root.traceArgs, "mcp", "list", "--connect"],
      {
        cwd: root.workspace,
        env: { HOME: root.home },
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(result.stderr).toBe("");
    expect(result.stdout).toMatch(/fixture[\s\S]{0,240}state=ready/);
    expect(result.stdout).toContain("protocol=2025-03-26");
    expect(result.stdout).toContain(
      "negotiated_name=gitmcp-fixture negotiated_version=1.0.0",
    );
    expect(result.stdout).toContain("tools=1");
    expect(fixture.requests.map((entry) => entry.message.method)).toEqual([
      "server/discover",
      "initialize",
      "notifications/initialized",
      "tools/list",
    ]);
  }, 25_000);

  test("plain-text discovery auth rejection fails closed without aborting reirin", async () => {
    fixture = startModernMcpHttpFixture("legacy_plaintext_auth_rejection");
    const root = createRoot("plaintext-auth-rejection", fixture);

    const result = await runReirin(
      [...root.traceArgs, "mcp", "list", "--connect"],
      {
        cwd: root.workspace,
        env: { HOME: root.home },
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(result.stdout).toMatch(/fixture[\s\S]{0,240}auth=required/);
    expect(result.stdout).not.toContain("InvalidJsonResponse");
    expect(fixture.requests.map((entry) => entry.message.method)).toEqual([
      "server/discover",
    ]);
  }, 25_000);

  test("top-level mcp add persists HTTP and a later ask calls it", async () => {
    fixture = startModernMcpHttpFixture("json");
    const root = createRoot("top-level-add");
    const added = await runReirin(
      ["mcp", "add", "--transport", "http", "fixture", fixture.url],
      {
        cwd: root.workspace,
        env: {
          HOME: root.home,
        },
      },
    );
    expect(added.code).toBe(0);
    expect(added.stdout).toContain("Saved MCP server 'fixture'");
    expect(fixture.requests).toHaveLength(0);

    gateway = startFakeProvider([
      fakeProviderToolCall("top_level_select", "mcp_select_tool", { name: TOOL_NAME }),
      fakeProviderToolCall("top_level_call", TOOL_NAME, { text: "hello" }),
      fakeProviderFinalText("TOP_LEVEL_HTTP_MCP_READY"),
    ]);
    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Use the HTTP MCP echo tool."],
      { cwd: root.workspace, env: gateway.env(root.home), timeoutMs: 20_000 },
    );
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOP_LEVEL_HTTP_MCP_READY");
    expect(fixture.requests.map((entry) => entry.message.method)).toEqual([
      "server/discover",
      "tools/list",
      "tools/call",
    ]);
  }, 25_000);

  for (
    const responseType of ["json", "sse"] as const satisfies readonly ContentLengthResponseType[]
  ) {
    test(`fixed-length ${responseType} responses complete on one-shot connections`, async () => {
      contentLengthFixture = await startContentLengthMcpHttpFixture(responseType);
      const root = createRoot(`content-length-${responseType}`, contentLengthFixture);
      gateway = startToolGateway(`Fixed-length ${responseType} complete.`);

      const result = await runReirin(
        [
          ...root.traceArgs,
          "ask",
          "--json",
          "--auto",
          "--no-save",
          `Call the fixed-length ${responseType} fixture.`,
        ],
        {
          cwd: root.workspace,
          env: gateway.env(root.home),
          timeoutMs: 20_000,
        },
      );

      if (result.code !== 0) {
        const signal = result.signal ?? "none";
        throw new Error(
          `fixed-length ${responseType} failed signal=${signal} ` +
            `stderr=${JSON.stringify(result.stderr)}`,
        );
      }
      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain(
        `Fixed-length ${responseType} complete.`,
      );
      expect(contentLengthFixture.failure).toBeUndefined();
      expect(
        contentLengthFixture.requests.map((entry) => entry.message.method),
      ).toEqual(["server/discover", "tools/list", "tools/call"]);
      for (const request of contentLengthFixture.requests) {
        expect(request.headers.connection).toBe("close");
        expect(request.finalFlushed).toBe(responseType === "sse");
        if (request.disconnect) {
          expect(responseType).toBe("sse");
          expect(request.disconnect.finalFlushed).toBe(true);
          expect(["ECONNRESET", "EPIPE"]).toContain(request.disconnect.code);
        }
      }
    }, 30_000);
  }

  test.skipIf(!tmuxAvailable())(
    "/mcp add --transport http persists and reloads a remote server",
    async () => {
      fixture = startModernMcpHttpFixture("json");
      const root = createRoot("add-command");
      gateway = startFakeProvider([]);
      const stderrPath = join(root.root, "stderr.log");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 150,
        height: 36,
        stderrPath,
        cmd: [REIRIN_BIN, ...root.traceArgs].map(shellQuote).join(" "),
        env: gateway.env(root.home),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText(
        `/mcp add --transport http prisma ${fixture.url}`,
      );
      const saved = await tui.waitForText("Saved MCP server 'prisma'.", 10_000);
      expect(saved).toContain("MCP reconnection started");
      await tui.waitForText("MCP configuration reloaded successfully.", 15_000);
      await tui.sendText("/mcp list");
      const menu = await tui.waitForText("[Servers]", 10_000);
      expect(menu).toMatch(/prisma[\s\S]{0,120}Ready/);
      await tui.sendKeys("Enter");
      const details = await tui.waitForText("Protocol", 5_000);
      expect(details).toMatch(/Transport\s+HTTP/);
      expect(details).toMatch(/Protocol\s+2026-07-28/);

      const profile = JSON.parse(
        readFileSync(join(root.home, ".reirin", "mcp.json"), "utf8"),
      );
      expect(profile.mcp.prisma).toMatchObject({
        type: "http",
        url: fixture.url,
        enabled: true,
      });
      expect(fixture.requests.map((entry) => entry.message.method)).toEqual([
        "server/discover",
        "tools/list",
      ]);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    30_000,
  );

  test("resource list-change storms coalesce to one complete refresh", async () => {
    fixture = startModernMcpHttpFixture("features");
    const root = createRoot("feature-update-storm", fixture);
    gateway = startFakeProvider([
      fakeProviderToolCall("storm_resource_list_initial", "mcp_features", {
        action: "resource_list",
        server: "fixture",
      }),
      async () => {
        await fixture!.waitForSubscription();
        fixture!.stormResourceListChanges(25);
        await Bun.sleep(50);
        return fakeProviderToolCall("storm_resource_list_refreshed", "mcp_features", {
          action: "resource_list",
          server: "fixture",
        });
      },
      fakeProviderFinalText("Resource storm coalesced."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Refresh after the MCP resource update storm."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 25_000,
      },
    );

    expect(result.code).toBe(0);
    expect(fixture.resourcesListCalls).toBe(4);
  }, 30_000);

  test("failed feature refresh retains stale snapshot and retries with a bound", async () => {
    fixture = startModernMcpHttpFixture("features");
    const root = createRoot("feature-failed-refresh", fixture);
    gateway = startFakeProvider([
      fakeProviderToolCall("failed_resource_list_initial", "mcp_features", {
        action: "resource_list",
        server: "fixture",
      }),
      async () => {
        await fixture!.waitForSubscription();
        fixture!.failNextResourceRefresh();
        await Bun.sleep(25);
        return fakeProviderToolCall("failed_resource_list_stale", "mcp_features", {
          action: "resource_list",
          server: "fixture",
        });
      },
      fakeProviderToolCall("failed_resource_list_bounded", "mcp_features", {
        action: "resource_list",
        server: "fixture",
      }),
      async () => {
        await Bun.sleep(250);
        return fakeProviderToolCall("failed_resource_list_recovered", "mcp_features", {
          action: "resource_list",
          server: "fixture",
        });
      },
      fakeProviderFinalText("Feature refresh recovered."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Recover the failed MCP resource refresh."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 25_000,
      },
    );

    expect(result.code).toBe(0);
    expect(fixture.resourcesListCalls).toBe(5);
    const bodies = gateway.requests.map((request) => request.body).join("\n");
    expect(bodies.match(/custom:\/\/alpha/g)?.length).toBeGreaterThanOrEqual(4);
    const trace = readTelemetry(root.telemetryLogPath).logs;
    expect(findLog(trace, { scope: "mcp", bodyIncludes: "feature cache refresh failed server=fixture feature=resources" })).toBeDefined();
    expect(findLog(trace, { scope: "mcp", bodyIncludes: "feature cache snapshot replaced server=fixture feature=resources" })).toBeDefined();
  }, 30_000);

  test("feature catalog TTL expiry refreshes the complete paginated snapshot", async () => {
    fixture = startModernMcpHttpFixture("features_ttl_expiry");
    const root = createRoot("feature-ttl-expiry", fixture);
    gateway = startFakeProvider([
      fakeProviderToolCall("ttl_resource_list_one", "mcp_features", {
        action: "resource_list",
        server: "fixture",
      }),
      async () => {
        await Bun.sleep(50);
        return fakeProviderToolCall("ttl_resource_list_two", "mcp_features", {
          action: "resource_list",
          server: "fixture",
        });
      },
      fakeProviderFinalText("Feature TTL refresh complete."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Refresh the expired MCP resource catalog."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 25_000,
      },
    );

    expect(result.code).toBe(0);
    const pages = fixture.requests.filter((entry) =>
      entry.message.method === "resources/list"
    );
    expect(pages).toHaveLength(4);
    expect(pages.map((entry) => entry.message.params?.cursor)).toEqual([
      undefined,
      "",
      undefined,
      "",
    ]);
  }, 30_000);

  test("removed resource and prompt identities fail before transport send", async () => {
    fixture = startModernMcpHttpFixture("features");
    const root = createRoot("removed-feature-identities", fixture);
    gateway = startFakeProvider([
      fakeProviderToolCall("removed_resource_list", "mcp_features", {
        action: "resource_list",
        server: "fixture",
      }),
      fakeProviderToolCall("removed_prompt_list", "mcp_features", {
        action: "prompt_list",
        server: "fixture",
      }),
      fakeProviderToolCall("removed_resource_seed", "mcp_features", {
        action: "resource_read",
        server: "fixture",
        uri: "custom://alpha",
      }),
      async () => {
        fixture!.removeFeatureIdentities();
        await Bun.sleep(50);
        return fakeProviderToolCall("removed_resource_read", "mcp_features", {
          action: "resource_read",
          server: "fixture",
          uri: "custom://alpha",
        });
      },
      fakeProviderToolCall("removed_prompt_get", "mcp_features", {
        action: "prompt_get",
        server: "fixture",
        prompt: "review",
        arguments: { tone: "brief" },
      }),
      fakeProviderFinalText("Removed identities rejected."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Try the removed MCP identities."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 25_000,
      },
    );

    expect(result.code).toBe(0);
    const bodies = gateway.requests.map((request) => request.body).join("\n");
    expect(bodies).toContain("McpResourceNotFound");
    expect(bodies).toContain("McpPromptNotFound");
    expect(fixture.requests.filter((entry) =>
      entry.message.method === "resources/read"
    )).toHaveLength(1);
    expect(fixture.requests.filter((entry) =>
      entry.message.method === "prompts/get"
    )).toHaveLength(0);
  }, 30_000);

  test("RFC 6570 matches reach resource reads and near misses are rejected before send", async () => {
    fixture = startModernMcpHttpFixture("features");
    const root = createRoot("resource-template-near-miss", fixture);
    gateway = startFakeProvider([
      fakeProviderToolCall("template_catalog", "mcp_features", {
        action: "resource_templates",
        server: "fixture",
      }),
      fakeProviderToolCall("template_match", "mcp_features", {
        action: "resource_read",
        server: "fixture",
        uri: "db:///users/records/7",
      }),
      fakeProviderToolCall("template_near_miss", "mcp_features", {
        action: "resource_read",
        server: "fixture",
        uri: "db:///anything",
      }),
      fakeProviderFinalText("Template near miss rejected."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Reject the invalid MCP resource template match."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 25_000,
      },
    );

    preserveHttpFailure("resource-template-near-miss", root, result, fixture, gateway);
    expect(result.code).toBe(0);
    const bodies = gateway.requests.map((request) => request.body).join("\n");
    expect(bodies).toContain("db:///{table}/records/{id}");
    expect(bodies).toContain("HTTP_RESOURCE_TEXT");
    expect(bodies).toContain("McpResourceNotFound");
    expect(fixture.requests.filter((entry) =>
      entry.message.method === "resources/read"
    ).map((entry) => entry.message.params?.uri)).toEqual([
      "db:///users/records/7",
    ]);
  }, 30_000);

  test("deep feature metadata is rejected without crashing the fresh binary", async () => {
    fixture = startModernMcpHttpFixture("features_deep_nesting");
    const root = createRoot("feature-deep-nesting", fixture);
    gateway = startFakeProvider([
      fakeProviderToolCall("deep_resource_list", "mcp_features", {
        action: "resource_list",
        server: "fixture",
      }),
      fakeProviderFinalText("Deep feature metadata rejected."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Read the deeply nested MCP catalog."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 25_000,
      },
    );

    expect(result.code).toBe(0);
    expect(gateway.requests.map((request) => request.body).join("\n")).toContain(
      "JsonDepthLimitExceeded",
    );
    expect(fixture.resourcesListCalls).toBe(1);
  }, 30_000);

  test("private resource caches isolate servers and URIs with identical credentials", async () => {
    fixture = startModernMcpHttpFixture("features", "FIRST_SERVER_RESOURCE");
    const second = startModernMcpHttpFixture("features", "SECOND_SERVER_RESOURCE");
    try {
      const root = createRoot("private-server-isolation", fixture);
      const profilePath = join(root.home, ".reirin", "mcp.json");
      const profile = JSON.parse(readFileSync(profilePath, "utf8"));
      profile.mcp.fixture.bearer_token_env = "MCP_TEST_SHARED_TOKEN";
      profile.mcp.second = { ...profile.mcp.fixture, url: second.url };
      writeFileSync(profilePath, JSON.stringify(profile));
      const calls = [
        ["first_read", "fixture", "FIRST_SERVER_RESOURCE", "custom://alpha"],
        ["second_read", "second", "SECOND_SERVER_RESOURCE", "custom://alpha"],
        ["first_beta", "fixture", "FIRST_SERVER_RESOURCE", "custom://beta"],
        ["second_beta", "second", "SECOND_SERVER_RESOURCE", "custom://beta"],
        ["first_cached", "fixture", "FIRST_SERVER_RESOURCE", "custom://alpha"],
        ["second_cached", "second", "SECOND_SERVER_RESOURCE", "custom://alpha"],
        ["first_beta_cached", "fixture", "FIRST_SERVER_RESOURCE", "custom://beta"],
        ["second_beta_cached", "second", "SECOND_SERVER_RESOURCE", "custom://beta"],
      ];
      gateway = startFakeProvider([
        ...calls.map(([id, server, , uri]) => fakeProviderToolCall(id, "mcp_features", {
          action: "resource_read", server, uri,
        })),
        fakeProviderFinalText("Private resource caches stayed separate."),
      ]);
      const result = await runReirin(
        [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Read the same resource on both configured servers twice."],
        {
          cwd: root.workspace,
          env: { ...gateway.env(root.home), MCP_TEST_SHARED_TOKEN: "shared-fixture-token" },
          timeoutMs: 25_000,
        },
      );
      preserveHttpFailure("private-server-isolation", root, result, fixture, gateway);
      expect(result.code).toBe(0);
      expect(gateway.requests).toHaveLength(calls.length + 1);
      const finalRequest = gateway.requests.at(-1)!.body;
      for (const [id, , expected, uri] of calls) {
        const text = toolResultText(finalRequest, id);
        expect(text).toContain(expected);
        expect(JSON.parse(text).contents[0].uri).toBe(uri);
        expect(text).not.toContain(expected === "FIRST_SERVER_RESOURCE" ? "SECOND_SERVER_RESOURCE" : "FIRST_SERVER_RESOURCE");
      }
      for (const source of [fixture, second]) {
        const reads = source.requests.filter((entry) => entry.message.method === "resources/read");
        // Watching beta replaces the subscription and expires alpha; the final beta read stays cached.
        expect(reads.map((entry) => entry.message.params?.uri)).toEqual(["custom://alpha", "custom://beta", "custom://alpha"]);
        expect(reads[0].headers.authorization).toBe("Bearer shared-fixture-token");
      }
    } finally {
      second.stop();
    }
  }, 30_000);

  test("typed Resources Prompts Completion and resource updates use modern HTTP", async () => {
    fixture = startModernMcpHttpFixture("features");
    const root = createRoot("features", fixture);
    gateway = startFakeProvider([
      fakeProviderToolCall("http_resource_list", "mcp_features", {
        action: "resource_list",
        server: "fixture",
      }),
      fakeProviderToolCall("http_resource_read_one", "mcp_features", {
        action: "resource_read",
        server: "fixture",
        uri: "custom://alpha",
      }),
      async () => {
        const deadline = Date.now() + 5_000;
        while (!fixture!.subscriptionActive && Date.now() < deadline) {
          await Bun.sleep(5);
        }
        fixture!.invalidateResource("custom://alpha");
        await Bun.sleep(50);
        return fakeProviderToolCall("http_resource_read_two", "mcp_features", {
          action: "resource_read",
          server: "fixture",
          uri: "custom://alpha",
        });
      },
      fakeProviderToolCall("http_prompt_list", "mcp_features", {
        action: "prompt_list",
        server: "fixture",
      }),
      fakeProviderToolCall("http_prompt_get", "mcp_features", {
        action: "prompt_get",
        server: "fixture",
        prompt: "review",
        arguments: { tone: "brief" },
      }),
      fakeProviderToolCall("http_prompt_complete", "mcp_features", {
        action: "prompt_complete",
        server: "fixture",
        prompt: "review",
        argument: "tone",
        value: "b",
      }),
      fakeProviderFinalText("Modern HTTP MCP features complete."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Use the modern HTTP MCP resource and prompt features."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 25_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Modern HTTP MCP features complete.",
    );
    const bodies = gateway.requests.map((request) => request.body).join("\n");
    expect(bodies).toContain('\\"trust\\":\\"untrusted_external\\"');
    expect(bodies).toContain("HTTP_RESOURCE_TEXT");
    expect(bodies).toContain("HTTP_PROMPT_TEXT");
    const resourceReads = fixture.requests.filter((entry) =>
      entry.message.method === "resources/read"
    );
    expect(resourceReads).toHaveLength(2);
    for (const entry of resourceReads) {
      expect(entry.headers["mcp-name"]).toBe("custom://alpha");
    }
    const promptGet = fixture.requests.find((entry) =>
      entry.message.method === "prompts/get"
    );
    expect(promptGet?.headers["mcp-name"]).toBe("review");
    for (const entry of fixture.requests.filter((request) =>
      ["resources/list", "prompts/list"].includes(request.message.method)
    )) {
      expect(entry.headers["mcp-name"]).toBeUndefined();
    }
    expect(fixture.requests.filter((entry) =>
      entry.message.method === "completion/complete"
    )).toHaveLength(1);
    const listen = fixture.requests.filter((entry) =>
      entry.message.method === "subscriptions/listen"
    );
    expect(listen.length).toBeGreaterThanOrEqual(2);
    expect(listen.at(-1)?.message.params?.notifications).toMatchObject({
      toolsListChanged: true,
      resourcesListChanged: true,
      promptsListChanged: true,
      resourceSubscriptions: ["custom://alpha"],
    });
    expect(findLog(readTelemetry(root.telemetryLogPath).logs, { scope: "mcp", bodyIncludes: "resource read cache invalidated server=fixture" })).toBeDefined();
  }, 30_000);

  test("stale HTTP resource data never masks a cancelled refresh", async () => {
    fixture = startModernMcpHttpFixture("features_stale_read");
    const root = createRoot("feature-cancel", fixture, 200);
    gateway = startFakeProvider([
      fakeProviderToolCall("http_resource_stale_seed", "mcp_features", {
        action: "resource_read",
        server: "fixture",
        uri: "custom://stall",
      }),
      fakeProviderToolCall("http_resource_stall", "mcp_features", {
        action: "resource_read",
        server: "fixture",
        uri: "custom://stall",
      }),
      fakeProviderFinalText("Modern HTTP resource cancellation complete."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Read the stalled HTTP MCP resource."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Modern HTTP resource cancellation complete.",
    );
    expect(fixture.cancelledCalls).toBeGreaterThanOrEqual(1);
    expect(fixture.requests.some((entry) =>
      entry.message.method === "resources/read" &&
      entry.message.params?.uri === "custom://stall"
    )).toBe(true);
    expect(fixture.requests.filter((entry) =>
      entry.message.method === "resources/read" &&
      entry.message.params?.uri === "custom://stall"
    )).toHaveLength(2);
    const bodies = gateway.requests.map((request) => request.body).join("\n");
    expect(bodies).toContain("HTTP_RESOURCE_TEXT");
    const cancelled = toolResultText(gateway.requests.at(-1)!.body, "http_resource_stall");
    expect(cancelled).toContain("tool_execution_failed");
    expect(cancelled).not.toContain("HTTP_RESOURCE_TEXT");
  }, 30_000);

  test("stalled HTTP completion is deadline-cancelled", async () => {
    fixture = startModernMcpHttpFixture("features");
    const root = createRoot("completion-cancel", fixture, 200);
    gateway = startFakeProvider([
      fakeProviderToolCall("http_completion_stall", "mcp_features", {
        action: "prompt_complete",
        server: "fixture",
        prompt: "review",
        argument: "tone",
        value: "stall",
      }),
      fakeProviderFinalText("Modern HTTP completion cancellation complete."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Complete the stalled HTTP MCP prompt argument."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );
    expect(result.code).toBe(0);
    expect(fixture.cancelledCalls).toBeGreaterThanOrEqual(1);
    expect(fixture.requests.some((entry) =>
      entry.message.method === "completion/complete" &&
      entry.message.params?.argument?.value === "stall"
    )).toBe(true);
  }, 30_000);

  test("live Tools subscription coalesces a storm and atomically exposes the changed tool", async () => {
    fixture = startModernMcpHttpFixture("cache_subscription");
    const root = createRoot("cache-subscription", fixture);
    const freshTool = "mcp_fixture_fresh";
    gateway = startFakeProvider([
      fakeProviderToolCall("activate_subscription", "find_tool", {
        query: "echo",
      }),
      async () => {
        await Bun.sleep(100);
        return fakeProviderToolCall("search_fresh", "find_tool", {
          query: "fresh",
        });
      },
      fakeProviderToolCall("select_fresh", "mcp_select_tool", {
        name: freshTool,
      }),
      fakeProviderToolCall("call_fresh", freshTool, { text: "changed" }),
      fakeProviderFinalText("Live cache refresh complete."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Use the live MCP tool."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Live cache refresh complete.",
    );
    expect(fixture.currentToolName).toBe("fresh");
    expect(fixture.toolsListCalls).toBe(2);
    expect(fixture.requests.filter((entry) =>
      entry.message.method === "subscriptions/listen"
    )).toHaveLength(1);
    const toolCalls = fixture.requests.filter((entry) =>
      entry.message.method === "tools/call"
    );
    expect(toolCalls).toHaveLength(1);
    expect(toolCalls[0]?.message.params?.name).toBe("fresh");
    expect(gateway.requests.some((entry) => entry.body.includes(freshTool)))
      .toBe(true);
    const trace = readTelemetry(root.telemetryLogPath).logs;
    expect(findLog(trace, { scope: "mcp", bodyIncludes: "tool cache snapshot replaced server=fixture catalog_generation=2 tools=1 notifications_seen=10 notifications_coalesced=9" })).toBeDefined();
    const cancellationDeadline = Date.now() + 5_000;
    while (fixture.cancelledCalls === 0 && Date.now() < cancellationDeadline) {
      await Bun.sleep(25);
    }
    expect(fixture.cancelledCalls).toBe(1);
  }, 30_000);

  test("failed subscription refresh retains the last valid stale snapshot", async () => {
    fixture = startModernMcpHttpFixture("cache_failed_refresh");
    const root = createRoot("cache-failed-refresh", fixture);
    gateway = startFakeProvider([
      fakeProviderToolCall("activate_failed_refresh", "find_tool", {
        query: "echo",
      }),
      async () => {
        await Bun.sleep(100);
        return fakeProviderToolCall("search_stale", "find_tool", {
          query: "echo",
        });
      },
      fakeProviderToolCall("select_stale", "mcp_select_tool", {
        name: TOOL_NAME,
      }),
      fakeProviderToolCall("call_stale", TOOL_NAME, { text: "stale" }),
      fakeProviderFinalText("Stale cache fallback complete."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Use the stale MCP tool."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Stale cache fallback complete.",
    );
    const toolsListRequests = fixture.requests.filter((entry) =>
      entry.message.method === "tools/list"
    );
    expect(toolsListRequests.length).toBeGreaterThanOrEqual(2);
    expect(toolsListRequests.length).toBeLessThanOrEqual(3);
    expect(new Set(toolsListRequests.map((entry) => entry.message.id)).size)
      .toBe(toolsListRequests.length);
    expect(gateway.requests.some((entry) => entry.body.includes(TOOL_NAME)))
      .toBe(true);
    const trace = readTelemetry(root.telemetryLogPath).logs;
    expect(findLog(trace, { scope: "mcp", bodyIncludes: "tool cache refresh failed server=fixture freshness=failed_refresh" })).toBeDefined();
    expect(trace.filter((log) => matchesLog(log, {
      scope: "mcp",
      bodyIncludes: "tool cache refresh failed server=fixture freshness=failed_refresh",
    }))).toHaveLength(toolsListRequests.length - 1);
    expect(result.stderr).not.toContain("Bearer");
  }, 30_000);

  test("partial subscription acknowledgement closes the listener and falls back to TTL", async () => {
    fixture = startModernMcpHttpFixture("cache_partial_ack");
    const root = createRoot("cache-partial-ack", fixture);
    let callsAfterFirstSearch = 0;
    gateway = startFakeProvider([
      fakeProviderToolCall("activate_partial_ack", "find_tool", {
        query: "echo",
      }),
      async () => {
        callsAfterFirstSearch = fixture!.toolsListCalls;
        await Bun.sleep(100);
        return fakeProviderToolCall("search_after_ttl", "find_tool", {
          query: "echo",
        });
      },
      fakeProviderFinalText("TTL fallback complete."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Use TTL after the unsupported filter."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(callsAfterFirstSearch).toBeGreaterThanOrEqual(1);
    expect(fixture.toolsListCalls).toBe(callsAfterFirstSearch + 1);
    expect(fixture.cancelledCalls).toBe(1);
    expect(findLog(readTelemetry(root.telemetryLogPath).logs, { scope: "mcp", bodyIncludes: "tool subscription filter unsupported" })).toBeDefined();
  }, 30_000);

  test("server subscription cancellation is traced before TTL fallback", async () => {
    fixture = startModernMcpHttpFixture("cache_server_cancel");
    const root = createRoot("cache-server-cancel", fixture);
    let callsAfterFirstSearch = 0;
    gateway = startFakeProvider([
      fakeProviderToolCall("activate_server_cancel", "find_tool", {
        query: "echo",
      }),
      async () => {
        callsAfterFirstSearch = fixture!.toolsListCalls;
        await Bun.sleep(100);
        return fakeProviderToolCall("search_after_server_cancel", "find_tool", {
          query: "echo",
        });
      },
      fakeProviderFinalText("Server cancellation TTL fallback complete."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Use TTL after server cancellation."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(callsAfterFirstSearch).toBeGreaterThanOrEqual(1);
    expect(fixture.toolsListCalls).toBe(callsAfterFirstSearch + 1);
    expect(fixture.requests.filter((entry) =>
      entry.message.method === "subscriptions/listen"
    )).toHaveLength(1);
    expect(fixture.cancelledCalls).toBe(1);
    expect(findLog(readTelemetry(root.telemetryLogPath).logs, { scope: "mcp", bodyIncludes: "tool subscription cancelled by server" })).toBeDefined();
  }, 30_000);

  test("unexpected subscription acknowledgement filter closes once and falls back to TTL", async () => {
    fixture = startModernMcpHttpFixture("cache_unexpected_ack");
    const root = createRoot("cache-unexpected-ack", fixture);
    let callsAfterFirstSearch = 0;
    gateway = startFakeProvider([
      fakeProviderToolCall("activate_unexpected_ack", "find_tool", {
        query: "echo",
      }),
      async () => {
        callsAfterFirstSearch = fixture!.toolsListCalls;
        await Bun.sleep(100);
        return fakeProviderToolCall("search_after_unexpected_ack", "find_tool", {
          query: "echo",
        });
      },
      fakeProviderFinalText("Unexpected acknowledgement TTL fallback complete."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Use TTL after the unexpected filter."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(callsAfterFirstSearch).toBeGreaterThanOrEqual(1);
    expect(fixture.toolsListCalls).toBe(callsAfterFirstSearch + 1);
    expect(fixture.requests.filter((entry) =>
      entry.message.method === "subscriptions/listen"
    )).toHaveLength(1);
    expect(fixture.cancelledCalls).toBe(1);
    expect(findLog(readTelemetry(root.telemetryLogPath).logs, { scope: "mcp", bodyIncludes: "tool subscription filter unsupported" })).toBeDefined();
  }, 30_000);

  test("list invalidation before send rejects the frozen old tool", async () => {
    fixture = startModernMcpHttpFixture("cache_invalidate_before_send");
    const root = createRoot("cache-invalidate-before-send", fixture);
    const freshTool = "mcp_fixture_fresh";
    gateway = startFakeProvider([
      fakeProviderToolCall("select_old", "mcp_select_tool", {
        name: TOOL_NAME,
      }),
      async () => {
        await fixture!.waitForSubscription();
        fixture!.invalidateTools();
        await Bun.sleep(100);
        return fakeProviderToolCall("call_old", TOOL_NAME, { text: "old" });
      },
      fakeProviderToolCall("search_fresh", "find_tool", {
        query: "fresh",
      }),
      fakeProviderToolCall("select_fresh", "mcp_select_tool", {
        name: freshTool,
      }),
      fakeProviderToolCall("call_fresh", freshTool, { text: "new" }),
      fakeProviderFinalText("Pre-send invalidation complete."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Do not send the invalidated tool."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    const calls = fixture.requests.filter((entry) =>
      entry.message.method === "tools/call"
    );
    expect(calls).toHaveLength(1);
    expect(calls[0]?.message.params?.name).toBe("fresh");
    expect(fixture.toolsListCalls).toBe(2);
    expect(toolResultText(gateway.requests[2]!.body, "call_old")).toContain("before execution");
    expect(gateway.requests.some((entry) => entry.body.includes(freshTool)))
      .toBe(true);
    const trace = readTelemetry(root.telemetryLogPath).logs;
    expect(
      trace.filter((log) => matchesLog(log, { scope: "mcp", bodyIncludes: "tool cache snapshot replaced server=fixture" })),
    ).toHaveLength(1);
  }, 30_000);

  for (
    const cacheCase of [
      { mode: "cache_fresh", delayMs: 0, expectedLists: 1 },
      { mode: "cache_ttl_zero", delayMs: 0, expectedLists: 2 },
      { mode: "cache_ttl_negative", delayMs: 0, expectedLists: 2 },
      { mode: "cache_ttl_expiry", delayMs: 100, expectedLists: 2 },
    ] as const
  ) {
    test(`${cacheCase.mode} uses the expected Tools cache snapshot`, async () => {
      fixture = startModernMcpHttpFixture(cacheCase.mode);
      const root = createRoot(cacheCase.mode, fixture);
      gateway = startFakeProvider([
        fakeProviderToolCall("activate_cache", "find_tool", {
          query: "echo",
        }),
        ...(cacheCase.delayMs > 0
          ? [async () => {
              await Bun.sleep(cacheCase.delayMs);
              return fakeProviderToolCall("search_cache", "find_tool", {
                query: "echo",
              });
            }]
          : []),
        fakeProviderFinalText("Cache timing observed."),
      ]);

      const result = await runReirin(
        [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Search the MCP cache."],
        {
          cwd: root.workspace,
          env: gateway.env(root.home),
          timeoutMs: 20_000,
        },
      );

      preserveHttpFailure(
        cacheCase.mode,
        root,
        result,
        fixture,
        gateway,
        fixture.toolsListCalls !== cacheCase.expectedLists,
      );
      expect(result.code).toBe(0);
      expect(fixture.toolsListCalls).toBe(cacheCase.expectedLists);
      const trace = readTelemetry(root.telemetryLogPath).logs;
      expect(findLog(trace, { scope: "mcp", bodyIncludes: cacheCase.mode === "cache_fresh"
        ? "tool cache decision server=fixture action=hit freshness=fresh catalog_generation=1"
        : "tool cache refreshed without schema change server=fixture catalog_generation=1" })).toBeDefined();
    }, 30_000);
  }

  test("delayed pagination preserves the first page absolute expiry", async () => {
    fixture = startModernMcpHttpFixture("cache_delayed_pagination");
    const root = createRoot("cache-delayed-pagination", fixture);
    gateway = startFakeProvider([
      fakeProviderToolCall("search_delayed_catalog", "find_tool", {
        query: "second",
      }),
      fakeProviderFinalText("Delayed pagination expiry observed."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Search the delayed MCP catalog."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(fixture.toolsListCalls).toBe(4);
    expect(fixture.toolPageResponses.map((page) => page.cursor)).toEqual([
      undefined,
      "p2",
      undefined,
      "p2",
    ]);
    expect(
      fixture.toolPageResponses[1]!.sentAtMs -
        fixture.toolPageResponses[0]!.sentAtMs,
    ).toBeGreaterThanOrEqual(200);
    expect(
      fixture.toolPageResponses[3]!.sentAtMs -
        fixture.toolPageResponses[2]!.sentAtMs,
    ).toBeGreaterThanOrEqual(200);
    const trace = readTelemetry(root.telemetryLogPath).logs;
    const refreshed = findLog(trace, {
      scope: "mcp",
      bodyIncludes: "tool cache refreshed without schema change server=fixture catalog_generation=1",
    });
    expect(refreshed).toBeDefined();
    const timing = refreshed!.body.match(/fetched_at_ms=(\d+) expiry_ms=(\d+)/);
    expect(timing).not.toBeNull();
    expect(Number(timing![2]) - Number(timing![1])).toBe(100);
  }, 30_000);

  test("empty nextCursor is transmitted unchanged and completes pagination", async () => {
    fixture = startModernMcpHttpFixture("cache_empty_cursor");
    const root = createRoot("cache-empty-cursor", fixture);
    gateway = startFakeProvider([
      fakeProviderToolCall("search_empty_cursor_catalog", "find_tool", {
        query: "second",
      }),
      fakeProviderFinalText("Empty cursor pagination complete."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Search the empty-cursor MCP catalog."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    const pages = fixture.requests.filter((entry) =>
      entry.message.method === "tools/list"
    );
    expect(pages).toHaveLength(2);
    expect(pages[0]?.message.params?.cursor).toBeUndefined();
    expect(pages[1]?.message.params?.cursor).toBe("");
  }, 30_000);

  for (const mode of ["json", "sse"] as ModernHttpMode[]) {
    test(`fresh reirin ask calls the request-scoped ${mode.toUpperCase()} fixture`, async () => {
      fixture = startModernMcpHttpFixture(mode);
      const root = createRoot(`ask-${mode}`, fixture);
      gateway = startToolGateway(`${mode} MCP HTTP complete.`);

      const result = await runReirin(
        [...root.traceArgs, "ask", "--json", "--auto", "--no-save", `Call the ${mode} HTTP fixture.`],
        {
          cwd: root.workspace,
          env: gateway.env(root.home),
          timeoutMs: 20_000,
        },
      );

      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain(
        `${mode} MCP HTTP complete.`,
      );
      expect(gateway.requests[2]?.body).toContain(
        `${MODERN_HTTP_TOOL_RESULT}:hello`,
      );
      assertModernWire(fixture);
    }, 30_000);
  }

  test("fresh reirin ask delegates unsupported input and output schema assertions", async () => {
    fixture = startModernMcpHttpFixture("server_authoritative_schema");
    const root = createRoot("server-authoritative-schema", fixture, 5_000, true);
    gateway = startToolGateway("Server-authoritative schema complete.");

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Call the schema fixture."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    preserveHttpFailure(
      "server-authoritative-schema",
      root,
      result,
      fixture,
      gateway,
    );
    expect(JSON.parse(result.stdout).output).toContain(
      "Server-authoritative schema complete.",
    );
    expect(gateway.requests[2]?.body).toContain(
      `${MODERN_HTTP_TOOL_RESULT}:hello`,
    );
    expect(gateway.requests.some((request) =>
      request.body.includes('"pattern":"^(?!blocked$).+$"')
    )).toBe(true);
    expect(fixture.requests[2]?.message.params?.arguments).toEqual({
      text: "hello",
    });
    expect(findLog(readTelemetry(root.telemetryLogPath).logs, { scope: "mcp", bodyIncludes: "connection failed for server fixture: InvalidSchema" })).toBeUndefined();
    assertModernWire(fixture);
  }, 30_000);

  test.skipIf(!tmuxAvailable())(
    "the TUI resumes a modern HTTP operation after validated form elicitation",
    async () => {
      fixture = startModernMcpHttpFixture("mrtr_form");
      const root = createRoot("tui-mrtr-form", fixture);
      gateway = startToolGateway("HTTP form elicitation complete.");
      const stderrPath = join(root.root, "stderr.log");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 110,
        height: 32,
        stderrPath,
        cmd: [REIRIN_BIN, ...root.traceArgs].map(shellQuote).join(" "),
        env: gateway.env(root.home),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the HTTP MCP fixture.");
      await tui.waitForText("MCP server fixture requests confirmed", 20_000);
      await tui.sendKeys("1");
      await tui.waitForText("Current values:", 20_000);
      await tui.sendKeys("1");
      await tui.waitForText("HTTP form elicitation complete.", 20_000);

      const calls = fixture.requests.filter((entry) =>
        entry.message.method === "tools/call"
      );
      expect(calls).toHaveLength(2);
      expect(calls[1]?.message.id).not.toBe(calls[0]?.message.id);
      expect(calls[1]?.message.params?.name).toBe(calls[0]?.message.params?.name);
      expect(calls[1]?.message.params?.arguments).toEqual(
        calls[0]?.message.params?.arguments,
      );
      expect(calls[1]?.message.params?.inputResponses).toEqual({
        confirm: { action: "accept", content: { confirmed: true } },
      });
      expect(calls[1]?.message.params?.requestState).toEqual({
        transport: "http",
        opaque: true,
      });
      expect(calls[0]?.message.params?._meta?.[
        "io.modelcontextprotocol/clientCapabilities"
      ]).toEqual({ elicitation: { form: {}, url: {} } });
      expect(calls[1]?.message.params?._meta?.[
        "io.modelcontextprotocol/clientCapabilities"
      ]).toEqual({ elicitation: { form: {}, url: {} } });
      expect(gateway.requests[2]?.body).toContain(
        "HTTP continued after elicitation",
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    30_000,
  );

  test("mixed SSE delimiters complete across chunks without waiting for EOF", async () => {
    fixture = startModernMcpHttpFixture("sse_mixed_delimiters");
    const root = createRoot("mixed-sse-delimiters", fixture, 1_000);
    gateway = startToolGateway("Mixed SSE delimiters complete.");

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Call the mixed SSE fixture."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Mixed SSE delimiters complete.",
    );
    expect(gateway.requests[2]?.body).toContain(
      `${MODERN_HTTP_TOOL_RESULT}:hello`,
    );
    const deadline = Date.now() + 5_000;
    while (fixture.cancelledCalls === 0 && Date.now() < deadline) {
      await Bun.sleep(25);
    }
    expect(fixture.cancelledCalls).toBe(1);
  }, 30_000);

  test("environment-backed headers and bearer references reach modern HTTP", async () => {
    fixture = startModernMcpHttpFixture("json");
    const root = createRoot("environment-headers", fixture);
    writeFileSync(
      join(root.home, ".reirin", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "http",
            url: fixture.url,
            header_env: { "X-Workspace": "MCP_WORKSPACE" },
            bearer_token_env: "MCP_BEARER_TOKEN",
          },
        },
      }),
    );
    gateway = startToolGateway("Environment-backed MCP complete.");

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Call the environment-backed fixture."],
      {
        cwd: root.workspace,
        env: {
          ...gateway.env(root.home),
          MCP_WORKSPACE: "environment-workspace",
          MCP_BEARER_TOKEN: "environment-bearer-secret",
        },
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(fixture.requests).toHaveLength(3);
    for (const request of fixture.requests) {
      expect(request.headers["x-workspace"]).toBe("environment-workspace");
      expect(request.headers.authorization).toBe(
        "Bearer environment-bearer-secret",
      );
    }
    expect(result.stdout).not.toContain("environment-bearer-secret");
    expect(result.stderr).not.toContain("environment-bearer-secret");
    expect(readFileSync(join(root.home, ".reirin", "mcp.json"), "utf8")).not
      .toContain("environment-bearer-secret");
  }, 30_000);

  test("workspace MCP expands static HTTP headers without changing profile syntax", async () => {
    fixture = startModernMcpHttpFixture("json");
    const root = createRoot("workspace-expanded-headers", fixture);
    writeFileSync(
      join(root.home, ".reirin", "mcp.json"),
      JSON.stringify({ mcp: {} }),
    );
    writeFileSync(
      join(root.workspace, ".mcp.json"),
      JSON.stringify({
        mcpServers: {
          fixture: {
            type: "http",
            url: fixture.url,
            headers: {
              Authorization: "Bearer ${WORKSPACE_HTTP_TOKEN}",
              "X-Workspace": "${WORKSPACE_HTTP_NAME:-project-default}",
            },
          },
        },
      }),
    );
    gateway = startToolGateway("Workspace-expanded HTTP MCP complete.");
    const env = {
      ...gateway.env(root.home),
      WORKSPACE_HTTP_TOKEN: "workspace-http-secret",
    };
    const trusted = await runReirin(
      [...root.traceArgs, "mcp", "trust", "approve", "fixture"],
      { cwd: root.workspace, env },
    );
    expect(trusted.code).toBe(0);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Call the workspace HTTP fixture."],
      {
        cwd: root.workspace,
        env,
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(fixture.requests).toHaveLength(3);
    for (const request of fixture.requests) {
      expect(request.headers.authorization).toBe("Bearer workspace-http-secret");
      expect(request.headers["x-workspace"]).toBe("project-default");
    }
    expect(result.stdout).not.toContain("workspace-http-secret");
    expect(result.stderr).not.toContain("workspace-http-secret");
  }, 30_000);

  test("modern HTTP excludes tools with invalid header projection schemas", async () => {
    fixture = startModernMcpHttpFixture("invalid_header_schema");
    const root = createRoot("invalid-header-schema", fixture);
    gateway = startFakeProvider([
      fakeProviderToolCall("inspect_invalid_schema", "find_tool", {
        query: "echo",
      }),
      fakeProviderFinalText("Invalid modern schema isolated."),
    ]);

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Do not call the invalid tool."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(gateway.requests.every((request) => !request.body.includes(TOOL_NAME)))
      .toBe(true);
    expect(fixture.requests.map((entry) => entry.message.method)).toEqual([
      "server/discover",
      "tools/list",
    ]);
  }, 30_000);

  test("matching final SSE response closes a held-open response body", async () => {
    fixture = startModernMcpHttpFixture("held_open_final");
    const root = createRoot("held-open-final", fixture, 1_000);
    gateway = startToolGateway("Held-open SSE complete.");

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Call the held-open HTTP fixture."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Held-open SSE complete.",
    );
    expect(gateway.requests[2]?.body).toContain(
      `${MODERN_HTTP_TOOL_RESULT}:hello`,
    );
    assertModernWire(fixture);
    const deadline = Date.now() + 5_000;
    while (fixture.cancelledCalls === 0 && Date.now() < deadline) {
      await Bun.sleep(25);
    }
    expect(fixture.cancelledCalls).toBe(1);
  }, 30_000);

  test("operation timeout closes a stalled request-scoped SSE response", async () => {
    fixture = startModernMcpHttpFixture("stall_call");
    const root = createRoot("timeout", fixture, 100);
    gateway = startToolGateway("HTTP timeout recovered.");

    const result = await runReirin(
      [...root.traceArgs, "ask", "--json", "--auto", "--no-save", "Call the stalled HTTP fixture."],
      {
        cwd: root.workspace,
        env: gateway.env(root.home),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(gateway.requests[2]?.body).toContain("McpRequestTimedOut");
    const deadline = Date.now() + 5_000;
    while (fixture.cancelledCalls === 0 && Date.now() < deadline) {
      await Bun.sleep(25);
    }
    expect(fixture.cancelledCalls).toBe(1);
  }, 30_000);

  test.skipIf(!tmuxAvailable())(
    "TUI cancellation closes the in-flight HTTP response",
    async () => {
      fixture = startModernMcpHttpFixture("stall_call");
      const root = createRoot("cancel", fixture, 30_000);
      gateway = startToolGateway("Cancelled HTTP MCP complete.");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 30,
        cmd: [REIRIN_BIN, ...root.traceArgs].map(shellQuote).join(" "),
        env: gateway.env(root.home),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the stalled HTTP fixture.");
      const callDeadline = Date.now() + 15_000;
      while (
        !fixture.requests.some((entry) => entry.message.method === "tools/call") &&
        Date.now() < callDeadline
      ) {
        await Bun.sleep(25);
      }
      expect(
        fixture.requests.some((entry) => entry.message.method === "tools/call"),
      ).toBe(true);

      await tui.sendInterruptEscapePair(10_000);
      await tui.waitForText(`Cancelled ${TOOL_NAME}`, 10_000);
      const cancelDeadline = Date.now() + 5_000;
      while (fixture.cancelledCalls === 0 && Date.now() < cancelDeadline) {
        await Bun.sleep(25);
      }
      expect(fixture.cancelledCalls).toBe(1);
    },
    40_000,
  );

});
