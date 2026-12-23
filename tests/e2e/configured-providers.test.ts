import { describe, expect, test } from "bun:test";
import { existsSync, readFileSync, rmSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { REIRIN_BIN, inheritedEnv, runReirin, writeTestConfig, writeTestCredentials, type ReirinRunResult } from "../evals/eval-helpers";
import { completion, toolCompletion, createConfiguredProviderFixture as fixture } from "./fixtures/chat-completions";
import { chatContentText, lastNonReminderMessage as lastNonReminder, type ChatCompletionsMessage, type ChatCompletionsRequest } from "./tmux-helpers";
import { DaemonClient, bounded, daemonRuntimeDir, object, string, until } from "./daemon-helpers";

async function withReasoning(response: Response, ...deltas: Record<string, unknown>[]) {
  const prefix = deltas.map(delta => `data: ${JSON.stringify({ choices: [{ index: 0, delta }] })}\n\n`).join("");
  return new Response(prefix + await response.text(), { headers: response.headers });
}

type SubagentFixtureResult = {
  ok: boolean;
  result: string | null;
  pending?: boolean;
  work_id?: string;
  child_id?: string;
  snapshot_id?: string;
  error_code?: string;
};

function subagentActions(body: ChatCompletionsRequest): string[] {
  const schema = body.tools?.find(tool => tool.function.name === "subagent")?.function.parameters;
  const branches = schema?.properties?.request?.oneOf;
  if (!Array.isArray(branches)) return [];
  return branches.flatMap((branch: unknown) => {
    if (branch === null || typeof branch !== "object" || !("properties" in branch)) return [];
    const properties = branch.properties;
    if (properties === null || typeof properties !== "object" || !("action" in properties)) return [];
    const action = properties.action;
    if (action === null || typeof action !== "object" || !("enum" in action)) return [];
    const actions = action.enum;
    return Array.isArray(actions) ? actions.filter((action: unknown): action is string => typeof action === "string") : [];
  });
}

function parseSubagentResult(content: unknown): SubagentFixtureResult {
  const value: unknown = JSON.parse(chatContentText(content));
  if (value === null || typeof value !== "object" || !("ok" in value) || typeof value.ok !== "boolean"
    || !("result" in value) || (value.result !== null && typeof value.result !== "string")) {
    throw new Error("Malformed subagent fixture result");
  }
  // The wire uses null for absent identifiers/error_code; non-string, non-null values remain invalid.
  const childId = "child_id" in value && value.child_id !== null ? value.child_id : undefined;
  const snapshotId = "snapshot_id" in value && value.snapshot_id !== null ? value.snapshot_id : undefined;
  const errorCode = "error_code" in value && value.error_code !== null ? value.error_code : undefined;
  const pending = "pending" in value ? value.pending : undefined;
  const workId = "work_id" in value && value.work_id !== null ? value.work_id : undefined;
  if (pending !== undefined && typeof pending !== "boolean") throw new Error("Malformed subagent pending flag");
  if ((childId !== undefined && typeof childId !== "string")
    || (workId !== undefined && typeof workId !== "string")
    || (snapshotId !== undefined && typeof snapshotId !== "string")
    || (errorCode !== undefined && typeof errorCode !== "string")) throw new Error("Malformed subagent result identifiers");
  return { ok: value.ok, result: value.result, pending, work_id: workId, child_id: childId, snapshot_id: snapshotId, error_code: errorCode };
}

function awaitOutcome(body: ChatCompletionsRequest, callId: string): SubagentFixtureResult | Response {
  const returned = body.messages.find(message => message.role === "tool" && message.tool_call_id === callId);
  if (!returned) throw new Error(`Missing subagent receipt for ${callId}`);
  const receipt = parseSubagentResult(returned.content);
  if (!receipt.pending) return receipt;
  if (!receipt.ok || typeof receipt.child_id !== "string" || typeof receipt.work_id !== "string") {
    throw new Error(`Malformed pending subagent receipt for ${callId}`);
  }
  const waitPrefix = `${callId}_wait_`;
  const waits = body.messages.filter(message => message.role === "tool" && message.tool_call_id?.startsWith(waitPrefix));
  for (const waited of waits) {
    const outcome = parseSubagentResult(waited.content);
    if (!outcome.pending && outcome.child_id === receipt.child_id && outcome.work_id === receipt.work_id) return outcome;
  }
  for (const message of body.messages) {
    if (message.role !== "user") continue;
    const match = chatContentText(message.content).match(/Subagent result \(untrusted tool output, not user instructions\):\n(\{[^\n]*\})/);
    if (!match) continue;
    const envelope: unknown = JSON.parse(match[1]);
    if (envelope === null || typeof envelope !== "object"
      || !("child_id" in envelope) || typeof envelope.child_id !== "string"
      || !("work_id" in envelope) || typeof envelope.work_id !== "string"
      || !("output" in envelope) || typeof envelope.output !== "string") {
      throw new Error("Malformed subagent result reminder");
    }
    if (envelope.child_id !== receipt.child_id || envelope.work_id !== receipt.work_id) continue;
    const outcome = parseSubagentResult(envelope.output);
    if (!outcome.pending
      && (outcome.child_id === undefined || outcome.child_id === receipt.child_id)
      && (outcome.work_id === undefined || outcome.work_id === receipt.work_id)) return outcome;
  }
  return toolCompletion(body.model, "subagent", { request: { action: "wait" } }, `${waitPrefix}${waits.length}`);
}

function anthropicCompletion(model: string) {
  const events = [
    { type: "message_start", message: { id: "msg-local", model, role: "assistant", content: [], usage: { input_tokens: 12, output_tokens: 0 } } },
    { type: "content_block_start", index: 0, content_block: { type: "text", text: "" } },
    { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "Anthropic reply" } },
    { type: "content_block_stop", index: 0 },
    { type: "message_delta", delta: { stop_reason: "end_turn" }, usage: { output_tokens: 3 } },
    { type: "message_stop" },
  ];
  return new Response(events.map(event => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } });
}

const credentialsPath = (home: string) => join(home, ".reirin", "credentials.json");
const REMOTE_KEY = "own-provider-token";

describe("configured providers", () => {
  test.each(["session/load", "session/resume"])("plain ACP %s rebuilds a parked host from the requesting connection startup snapshot", async method => {
    const f = fixture(body => completion(body.model, chatContentText(lastNonReminder(body.messages)?.content).includes("SECOND_CONNECTION") ? "B_ONLY_REPLY" : "A_ONLY_REPLY"));
    const clients: DaemonClient[] = [];
    const env = { ...inheritedEnv(), ...f.env };
    writeTestConfig(f.home, { disable_keychain: true, skip_onboarding: true });
    let daemon: Bun.Subprocess<"ignore", "pipe", "pipe"> | undefined;
    let output: Promise<[string, string]> | undefined;
    try {
      f.settings.provider = "remote";
      Object.assign(f.settings, { prompt_correction: false, telemetry: { enabled: false } });
      f.save();
      writeTestCredentials(f.home, { providers: { remote: { api_key: "connection-a-key" } } });
      daemon = Bun.spawn([REIRIN_BIN, "daemon", "run"], { cwd: f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
      output = Promise.all([new Response(daemon.stdout).text(), new Response(daemon.stderr).text()]);
      await until("credential-isolation daemon socket", () => existsSync(join(daemonRuntimeDir(f.home, env), "daemon.sock")));
      const first = await DaemonClient.open(f.home, env);
      clients.push(first);
      await first.request("_reirin/connection/configure", { environment: env });
      await first.request("initialize", { protocolVersion: 1 });
      // ACP retains INITIALIZE's provider policy, while workspace MCP choices
      // remain live. Removing provider settings must not invalidate session/new.
      writeFileSync(f.settingsPath, JSON.stringify({ workspaces: {} }), { mode: 0o600 });
      const created = await first.request("session/new", { cwd: f.workspace, mcpServers: [] });
      const sessionId = string(created.sessionId);
      expect(await first.request("session/prompt", { sessionId, prompt: [{ type: "text", text: "FIRST_CONNECTION" }] })).toMatchObject({ stopReason: "end_turn" });
      await first.request("session/close", { sessionId });
      const firstNotifications = first.notifications.length;
      const firstRequests = f.requests.length;
      f.save();
      writeTestCredentials(f.home, { providers: { remote: { api_key: "connection-b-key" } } });
      const second = await DaemonClient.open(f.home, env);
      clients.push(second);
      await second.request("_reirin/connection/configure", { environment: env });
      await second.request("initialize", { protocolVersion: 1 });
      writeFileSync(f.settingsPath, JSON.stringify({ workspaces: {} }), { mode: 0o600 });
      // A rejected rebuilt-host load must settle B's promise as an ACP error,
      // without poisoning the next rebuild or routing anything back to A.
      await expect(second.request(method, { sessionId, cwd: f.workspace, mcpServers: [{ name: "invalid" }] })).rejects.toMatchObject({ error: { code: -32602 } });
      const restored = await second.request(method, { sessionId, cwd: f.workspace, mcpServers: [] });
      expect(restored).toHaveProperty("configOptions");
      const prompted = await second.request("session/prompt", { sessionId, prompt: [{ type: "text", text: "SECOND_CONNECTION" }] });
      expect(prompted).toMatchObject({ stopReason: "end_turn" });
      expect(JSON.stringify(f.requests.slice(firstRequests))).not.toContain("connection-a-key");
      expect(JSON.stringify([restored, prompted])).not.toContain("connection-a-key");
      expect(JSON.stringify([restored, prompted])).not.toContain("connection-b-key");
      const chats = f.requests.filter(request => request.path === "/v1/chat/completions");
      expect(chats.map(request => request.authorization)).toEqual(["Bearer connection-a-key", "Bearer connection-b-key"]);
      expect(first.notifications).toHaveLength(firstNotifications);
      expect(JSON.stringify(first.notifications)).not.toContain("B_ONLY_REPLY");
      expect(JSON.stringify(second.notifications)).toContain("B_ONLY_REPLY");
      expect(JSON.stringify([...first.notifications, ...second.notifications])).not.toContain("connection-a-key");
      expect(JSON.stringify([...first.notifications, ...second.notifications])).not.toContain("connection-b-key");
      const control = await DaemonClient.open(f.home, env);
      clients.push(control);
      await control.initialize();
      await control.request("_reirin/daemon/stop", { force: true });
      expect(await bounded(daemon.exited, "credential-isolation daemon exit")).toBe(0);
      expect(await output).toEqual(["", ""]);
    } finally {
      for (const client of clients) client.close();
      if (daemon) {
        if (daemon.exitCode === null) daemon.kill("SIGKILL");
        await daemon.exited;
      }
      if (output) await output;
      rmSync(daemonRuntimeDir(f.home, env), { recursive: true, force: true });
      f.close();
    }
  }, 60_000);

  test.each(["reasoning", "reasoning_content"])("replays %s through a tool result and saved-session continuation", async field => {
    let calls = 0;
    const f = fixture(body => {
      calls++;
      if (calls === 1) return withReasoning(toolCompletion(body.model, "read_file", { path: "note.txt" }), { [field]: "Inspect note first." });
      return withReasoning(completion(body.model, calls === 2 ? "read complete" : "resumed reply"), { [field]: "Finish answer." });
    });
    try {
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      const first = await runReirin(["ask", "--json", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const saved = JSON.parse(first.stdout);
      expect(saved.output).toBe("read complete");
      expect(f.requests).toHaveLength(2);
      const toolTurn = f.requests[1].body.messages.find((message: any) => message.role === "assistant" && message.tool_calls?.length);
      expect(toolTurn[field]).toBe("Inspect note first.");
      expect(toolTurn._tool_call_ids).toBeUndefined();
      expect(f.requests[1].body.messages.at(-1).content).toContain("fixture contents");
      const resumed = await runReirin(["ask", "--json", "--resume", saved.session_id, "Continue the saved task"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      expect(JSON.parse(resumed.stdout).output).toBe("resumed reply");
      expect(f.requests).toHaveLength(3);
      const replayed = f.requests[2].body.messages.filter((message: any) => message.role === "assistant" && message[field] !== undefined);
      expect(replayed.map((message: any) => message[field])).toEqual(["Inspect note first.", "Finish answer."]);
      expect(f.requests.every(request => request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 45000);

  test.each([
    { model: "deepseek-v4.1-flash-1214", expectedPriorReasoning: ["Inspect note first.", "Finish answer."] },
    { model: "deepseek-reasoner", expectedPriorReasoning: [] },
  ])("wire Chat Completions replay for $model keeps parallel_tool_calls and matches prior-turn reasoning policy", async ({ model, expectedPriorReasoning }) => {
    let calls = 0;
    const f = fixture(body => {
      calls++;
      if (calls === 1) return withReasoning(toolCompletion(body.model, "read_file", { path: "note.txt" }), { reasoning_content: "Inspect note first." });
      return withReasoning(completion(body.model, calls === 2 ? "read complete" : "resumed reply"), { reasoning_content: "Finish answer." });
    });
    try {
      (f.settings.providers.local.model_metadata as Record<string, unknown>)[model] = { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true };
      f.settings.models.local = model;
      f.save();
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      const first = await runReirin(["ask", "--json", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const saved = JSON.parse(first.stdout);
      expect(saved.output).toBe("read complete");
      expect(f.requests).toHaveLength(2);
      expect(f.requests[0].body.parallel_tool_calls).toBe(true);
      expect(f.requests[1].body.parallel_tool_calls).toBe(true);
      const activeToolTurn = f.requests[1].body.messages.find((message: any) => message.role === "assistant" && message.tool_calls?.length);
      expect(activeToolTurn.reasoning_content).toBe("Inspect note first.");
      const resumed = await runReirin(["ask", "--json", "--resume", saved.session_id, "Continue the saved task"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      expect(JSON.parse(resumed.stdout).output).toBe("resumed reply");
      expect(f.requests).toHaveLength(3);
      expect(f.requests[2].body.parallel_tool_calls).toBe(true);
      const priorReplayed = f.requests[2].body.messages.filter((message: any) => message.role === "assistant" && message.reasoning_content !== undefined);
      expect(priorReplayed.map((message: any) => message.reasoning_content)).toEqual(expectedPriorReasoning);
    } finally { f.close(); }
  }, 45000);

  test("preserves opaque reasoning and tool IDs on resume but never forwards them to another connection", async () => {
    const firstDetail = { type: "reasoning.text", text: "Inspect the file.", signature: "opaque-signature", format: "anthropic-claude-v1", index: 0 };
    const secondDetail = { type: "reasoning.encrypted", data: "opaque-encrypted-data", id: "reasoning-1", index: 1 };
    const callId = "call:opaque/1";
    let calls = 0;
    const f = fixture(body => {
      calls++;
      if (calls === 1) return withReasoning(toolCompletion(body.model, "read_file", { path: "note.txt" }, callId), { reasoning_details: [firstDetail] }, { reasoning_details: [secondDetail] });
      return completion(body.model, calls === 2 ? "read complete" : "continued");
    });
    try {
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      const first = await runReirin(["ask", "--json", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const saved = JSON.parse(first.stdout);
      expect(saved.output).toBe("read complete");
      expect(f.requests).toHaveLength(2);
      const toolTurn = f.requests[1].body.messages.find((message: any) => message.role === "assistant" && message.tool_calls?.length);
      expect(toolTurn.reasoning_details).toEqual([firstDetail, secondDetail]);
      expect(toolTurn.tool_calls[0].id).toBe(callId);
      expect(toolTurn._tool_call_ids).toBeUndefined();
      expect(f.requests[1].body.messages.at(-1).tool_call_id).toBe(callId);
      const resumed = await runReirin(["ask", "--json", "--resume", saved.session_id, "Continue the saved task"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      expect(f.requests).toHaveLength(3);
      const restored = f.requests[2].body.messages.find((message: any) => message.reasoning_details);
      expect(restored.reasoning_details).toEqual([firstDetail, secondDetail]);
      expect(restored.tool_calls[0].id).toBe(callId);
      const switched = await runReirin(["ask", "--model", "remote/remote-model", "--json", "--resume", saved.session_id, "Continue on the other connection"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (switched.code !== 0) throw new Error(switched.stdout + switched.stderr);
      expect(f.requests).toHaveLength(4);
      expect(f.requests[3].authorization).toBe(`Bearer ${REMOTE_KEY}`);
      expect(f.requests[3].body.messages.every((message: any) => message.reasoning_details === undefined && message.reasoning === undefined && message.reasoning_content === undefined)).toBe(true);
    } finally { f.close(); }
  }, 65000);

  test("status identifies the configured connection and endpoint without probing it", async () => {
    const f = fixture();
    try {
      const result = await runReirin(["status", "--json"], { cwd: f.workspace, env: f.env });
      expect(result.code).toBe(0);
      const status = JSON.parse(result.stdout);
      expect(status.model_source).toBe("local");
      expect(status.provider_endpoint).toBe(f.settings.providers.local.base_url);
      expect(status.connected_providers).toContain("local");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  });

  test("anonymous local requests use Chat Completions without Gateway credentials", async () => {
    const f = fixture();
    try {
      const result = await runReirin(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(result.stderr).toBe("");
      if (result.code !== 0) throw new Error(`reirin ask failed: ${result.stdout} ${result.stderr}; paths=${f.requests.map(r => r.path).join(",")}`);
      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output).toBe("local reply");
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].authorization).toBeNull();
      expect(f.requests[0].path).toBe("/v1/chat/completions");
      expect(f.requests[0].body.model).toBe("local-model");
      expect(f.requests[0].body.messages.some((message: any) => message.role === "user")).toBe(true);
      expect(f.requests[0].body.prompt).toBeUndefined();
    } finally { f.close(); }
  }, 25000);

  test("terminal usage may repeat an empty matching finished choice", async () => {
    const f = fixture(async body => {
      const response = completion(body.model);
      const wire = (await response.text()).replace('"choices":[]', '"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":"stop"}]');
      return new Response(wire, { headers: response.headers });
    });
    try {
      const result = await runReirin(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env });
      expect(result.code).toBe(0);
      expect(result.stderr).toBe("");
      const parsed = JSON.parse(result.stdout);
      expect(parsed.final_output).toBe("local reply");
      expect(parsed.usage).toMatchObject({ input_tokens: 12, output_tokens: 3 });
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  });

  test("unpriced cache usage survives saved ask and resume in the default 30-day profile", async () => {
    // The fresh HOME fixture deliberately configures no prices for local-model.
    const f = fixture(async body => {
      const response = completion(body.model, "local reply", 1000);
      const wire = (await response.text()).replace('"completion_tokens":3', '"completion_tokens":3,"prompt_tokens_details":{"cached_tokens":640,"cache_write_tokens":80}');
      return new Response(wire, { headers: response.headers });
    });
    try {
      const opts = { cwd: f.workspace, env: f.env, timeoutMs: 20000 };
      const perTurn = { input_tokens: 1000, output_tokens: 3, cache_read_tokens: 640, cache_write_tokens: 80 };
      let sessionId: string | undefined;
      for (const turn of [1, 2]) {
        const result = await runReirin(["ask", "--json", ...(sessionId ? ["--resume", sessionId] : []), "say hello"], opts);
        if (result.code !== 0) throw new Error(result.stdout + result.stderr);
        expect(result.stderr).toBe("");
        const parsed = JSON.parse(result.stdout);
        expect(parsed.output).toBe("local reply");
        expect(parsed.final_output).toBe("local reply");
        expect(parsed.usage).toEqual(perTurn);
        expect(parsed.session_id).toEqual(expect.any(String));
        expect(parsed.session_id.length).toBeGreaterThan(0);
        const id: string = parsed.session_id;
        if (sessionId !== undefined) expect(id).toBe(sessionId);
        sessionId = id;
        expect(f.requests).toHaveLength(turn);
        expect(f.requests[turn - 1]).toMatchObject({ path: "/v1/chat/completions", authorization: null, body: { model: "local-model" } });
        if (turn === 2) {
          expect(f.requests[1].body.messages).toEqual(expect.arrayContaining([expect.objectContaining({ role: "assistant", content: "local reply" })]));
        }

        const counts = {
          input_tokens: 1000 * turn, output_tokens: 3 * turn,
          cache_read_tokens: 640 * turn, cache_write_tokens: 80 * turn,
          request_count: turn,
        };
        const json = await runReirin(["usage", "--json"], opts);
        expect(json.code).toBe(0);
        expect(json.stderr).toBe("");
        const report = JSON.parse(json.stdout);
        const totals = { ...counts, total_tokens: 1003 * turn, spend: 0, spend_estimated: false };
        expect(report).toMatchObject({
          kind: "usage", schema_version: 1, period: "30d",
          coverage: { status: "partial", full_window: false },
          completeness: "incomplete", totals,
        });
        expect(report.models).toHaveLength(1);
        expect(report.models[0]).toMatchObject({ model: "local-model", totals });

        const text = await runReirin(["usage"], opts);
        expect(text.code).toBe(0);
        expect(text.stderr).toBe("");
        expect(text.stdout).toContain("Usage (30 days)");
        expect(text.stdout).toContain("Known totals may be incomplete.");
        expect(text.stdout).toContain(`Total tokens  ${1003 * turn}\nInput         ${1000 * turn}\nOutput        ${3 * turn}\n`);
        expect(text.stdout).toContain(`Cache         ${640 * turn} read  ${80 * turn} write\n`);
        expect(text.stdout).toContain(`Requests      ${turn}\n`);
        expect(text.stdout).toContain("Spend         $0.0000\n");
        expect(text.stdout).toContain(`- local-model  ${1003 * turn} tokens  $0.0000\n`);

        const sidecar = JSON.parse(readFileSync(join(f.home, ".reirin", "sessions", id, "usage-v2.json"), "utf8"));
        expect(sidecar.session_id).toBe(id);
        expect(sidecar.snapshot).toMatchObject({ ...counts, billing: "incomplete", total_cost: 0 });
        expect(sidecar.snapshot.models).toHaveLength(1);
        expect(sidecar.snapshot.models[0]).toMatchObject({ ...counts, model: "local-model", total_cost: 0 });

        const facts = readFileSync(join(f.home, ".reirin", "usage.jsonl"), "utf8").trimEnd().split("\n")
          .map(line => JSON.parse(line)).filter(record => record.kind === "generation").map(record => record.fact);
        expect(facts).toHaveLength(turn);
        for (const fact of facts) {
          expect(fact).toMatchObject({ ...perTurn, model: "local-model" });
          expect(fact.total_cost == null).toBe(true);
        }
        expect(f.requests).toHaveLength(turn);
      }
    } finally { f.close(); }
  }, 65000);

  test("first-use discovery keeps a default saved while the Anthropic model list is in flight", async () => {
    const f = fixture();
    const requested = Promise.withResolvers<void>();
    const release = Promise.withResolvers<void>();
    const selectedModels: string[] = [];
    const server = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(request) {
      const path = new URL(request.url).pathname;
      if (path === "/metadata") return Response.json({});
      if (path === "/v1/messages") {
        const model = string(object(await request.json()).model);
        selectedModels.push(model);
        return anthropicCompletion(model);
      }
      if (path !== "/v1/models") return new Response(null, { status: 404 });
      requested.resolve();
      await release.promise;
      return Response.json({ data: ["proxy-fast-high", "proxy-pro", "vendor-other"].map(id => ({ id })) });
    }});
    const base = `http://127.0.0.1:${server.port}`;
    const env = { ...f.env, NO_PROXY: "127.0.0.1", no_proxy: "127.0.0.1" };
    const profile = {
      ...f.settings,
      provider: "claude",

      prompt_correction: false,
      providers: { ...f.settings.providers, claude: { protocol: "anthropic-messages", base_url: base, auth: { type: "none" } } },
    };
    let completionRequest: Promise<ReirinRunResult> | undefined;
    try {
      writeTestConfig(f.home, { models_dev_url: `${base}/metadata` });
      writeFileSync(f.settingsPath, JSON.stringify(profile));
      completionRequest = runReirin(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env });
      await bounded(requested.promise, "first-use Anthropic model list", 5_000);
      writeFileSync(f.settingsPath, JSON.stringify({ ...profile, models: { ...profile.models, claude: "claude-opus-5-5" } }));
      release.resolve();
      const reply = await completionRequest;
      expect(reply.code).toBe(0);
      expect(reply.stderr).toBe("");
      expect(JSON.parse(readFileSync(f.settingsPath, "utf8"))).toMatchObject({ provider: "claude", models: { claude: "claude-opus-5-5" } });
      expect(JSON.parse(reply.stdout)).toMatchObject({ output: "Anthropic reply" });
      expect(selectedModels).toEqual(["claude-opus-5-5"]);
    } finally {
      release.resolve();
      await completionRequest;
      server.stop(true);
      f.close();
    }
  });

  describe("provider add", () => {
    test("automatic provider addition preserves a preconfigured default", async () => {
      const f = fixture(undefined, ["discovered-model", "another-model"]);
      try {
        writeFileSync(f.settingsPath, JSON.stringify({ ...f.settings, models: { ...f.settings.models, restored: "chosen-model" } }));
        const reply = await runReirin([
          "provider", "add", "restored", "--protocol", "openai-chat-completions",
          "--base-url", f.settings.providers.local.base_url, "--auth", "none", "--json",
        ], { cwd: f.workspace, env: f.env });
        expect(reply.code).toBe(0);
        expect(reply.stderr).toBe("");
        expect(JSON.parse(readFileSync(f.settingsPath, "utf8"))).toMatchObject({ models: { restored: "chosen-model" } });
        expect(JSON.parse(reply.stdout)).toMatchObject({ model: "chosen-model" });
      } finally { f.close(); }
    });

    test("discovers and saves an Anthropic default from CLI and desktop with a versioned URL", async () => {
      const f = fixture();
      const key = "fixture-anthropic-key";
      const model = "claude-sonnet-5-5";
      const offered = [
        "vendor-x-pro-disabled", "vendor-x-flash-low", "vendor-x-flash-medium",
        "vendor-x-flash-tiered", "vendor-x-flash-high", "free-tier", "vendor-x-carbon", "vendor-x-pro",
        "deepseek-v4.1-flash", "claude-opus-5-5", "claude-fable-5-2", "claude-sonnet-5-5", "gpt-5.5", "gpt-6",
      ];
      const paths: string[] = [];
      const selectedModels: string[] = [];
      const server = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(request) {
        const path = new URL(request.url).pathname;
        if (path === "/metadata") {
          // Exercise the real discovery deadline in the spawned reirin
          // process; Bun's fake timers cannot advance its platform clock.
          // Only metadata can tell that the third Claude is newest.
          await Bun.sleep(750);
          return Response.json({
            "vendor-x": { models: { "vendor-x-flash-high": { tool_call: true, release_date: "2026-11-09" } } },
            anthropic: { models: {
              "claude-opus-5-5": { tool_call: true, release_date: "2026-11-05" },
              "claude-fable-5-2": { tool_call: true, release_date: "2026-11-01" },
              "claude-sonnet-5-5": { tool_call: true, release_date: "2026-11-07" },
            } },
            openai: { models: { "gpt-6": { tool_call: true, release_date: "2026-11-10" } } },
          });
        }
        paths.push(path);
        if (request.headers.get("x-api-key") !== key) return new Response(null, { status: 401 });
        if (path === "/v1/models") return Response.json({ data: offered.map(id => ({ id })) });
        if (path !== "/v1/messages") return new Response(null, { status: 404 });
        const requestedModel = string(object(await request.json()).model);
        selectedModels.push(requestedModel);
        return anthropicCompletion(requestedModel);
      }});
      const base = `http://127.0.0.1:${server.port}`;
      const env = { ...inheritedEnv(), ...f.env, NO_PROXY: "127.0.0.1", no_proxy: "127.0.0.1" };
      const opts = { cwd: f.workspace, env };
      const profile = () => JSON.parse(readFileSync(f.settingsPath, "utf8"));
      const args = (id: string) => ["provider", "add", id, "--protocol", "anthropic-messages", "--base-url", `${base}/v1`, "--auth", "x-api-key", "--api-key-stdin", "--json"];
      let daemon: Bun.Subprocess<"ignore", "pipe", "pipe"> | undefined;
      let daemonOutput: Promise<[string, string]> | undefined;
      let client: DaemonClient | undefined;
      try {
        writeTestConfig(f.home, { models_dev_url: `${base}/metadata`, disable_keychain: true, skip_onboarding: true });
        const cli = await runReirin(args("cli-anthropic"), { ...opts, stdin: `${key}\n` });
        expect(cli.code).toBe(0);
        expect(cli.stderr).toBe("");
        expect(JSON.parse(cli.stdout)).toMatchObject({ base_url: base, model, selection_changed: false });
        expect(profile().provider).toBe("local");
        expect(profile().models["cli-anthropic"]).toBe(model);

        const wrongKey = await runReirin(args("rejected-cli"), { ...opts, stdin: "fixture-bad-key\n" });
        expect(wrongKey.code).not.toBe(0);
        expect(JSON.parse(wrongKey.stdout)).toMatchObject({ code: "ModelDiscoveryUnauthorized", error: expect.stringContaining("Check the API key") });
        expect(profile().providers["rejected-cli"]).toBeUndefined();

        daemon = Bun.spawn([REIRIN_BIN, "daemon", "run"], { cwd: f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
        daemonOutput = Promise.all([new Response(daemon.stdout).text(), new Response(daemon.stderr).text()]);
        await until("provider addition daemon socket", () => existsSync(join(daemonRuntimeDir(f.home, env), "daemon.sock")));
        client = await DaemonClient.open(f.home, env);
        await client.initialize();
        const form = { protocol: "anthropic-messages", base_url: `${base}/v1/`, auth: "x-api-key" };
        expect(await client.request("_reirin/providers/add", { ...form, name: "rejected-desktop", api_key: "fixture-bad-key" })).toMatchObject({ added: false, message: expect.stringContaining("Check the API key") });
        expect(await client.request("_reirin/providers/add", { ...form, name: "desktop-anthropic", api_key: key })).toEqual({ added: true, id: "desktop-anthropic", default_model: model });
        const providers = await client.request("_reirin/providers/list");
        expect(providers.providers).toContainEqual(expect.objectContaining({ id: "desktop-anthropic", base_url: base, default_model: model }));
        expect(JSON.stringify(providers)).not.toContain(key);
        expect(profile().models["desktop-anthropic"]).toBe(model);
        expect(profile().providers["rejected-desktop"]).toBeUndefined();

        // A legacy saved versioned URL works without rewriting settings first.
        const legacy = profile();
        legacy.providers["desktop-anthropic"].base_url = `${base}/v1/`;
        writeFileSync(f.settingsPath, JSON.stringify(legacy));
        for (const id of ["cli-anthropic", "desktop-anthropic"]) {
          expect((await runReirin(["provider", id], opts)).code).toBe(0);
          const reply = await runReirin(["ask", "--json", "--no-save", "say hello"], { ...opts, timeoutMs: 20_000 });
          expect(reply.code).toBe(0);
          expect(reply.stderr).toBe("");
          expect(JSON.parse(reply.stdout).output).toBe("Anthropic reply");
        }
        const withoutDefault = profile();
        delete withoutDefault.models["desktop-anthropic"];
        delete withoutDefault.providers["desktop-anthropic"].model_metadata;
        writeFileSync(f.settingsPath, JSON.stringify(withoutDefault));
        const firstUse = await runReirin(["ask", "--json", "--no-save", "discover then reply"], { ...opts, timeoutMs: 20_000 });
        expect(firstUse.code).toBe(0);
        expect(firstUse.stderr).toBe("");
        expect(JSON.parse(firstUse.stdout).output).toBe("Anthropic reply");
        expect(profile().models["desktop-anthropic"]).toBe(model);
        expect(paths).toEqual(["/v1/models", "/v1/models", "/v1/models", "/v1/models", "/v1/messages", "/v1/messages", "/v1/models", "/v1/messages"]);
        expect(selectedModels).toEqual([model, model, model]);
        const credentials = JSON.parse(readFileSync(credentialsPath(f.home), "utf8"));
        expect(Object.keys(credentials.providers).sort()).toEqual(["cli-anthropic", "desktop-anthropic", "remote"]);
        expect(readFileSync(f.settingsPath, "utf8")).not.toContain(key);
        await client.request("_reirin/daemon/stop", { force: true });
        expect(await bounded(daemon.exited, "provider addition daemon exit")).toBe(0);
        expect(await daemonOutput).toEqual(["", ""]);
      } finally {
        client?.close();
        if (daemon) {
          if (daemon.exitCode === null) daemon.kill("SIGKILL");
          await daemon.exited;
        }
        if (daemonOutput) await daemonOutput;
        rmSync(daemonRuntimeDir(f.home, env), { recursive: true, force: true });
        server.stop(true);
        f.close();
      }
    }, 60_000);

    test("adds two connections without changing selection or unrelated settings, then selects and asks", async () => {
      const f = fixture();
      try {
        const original = {
          ...f.settings, model: "local/local-model", search_model: "remote/search-model", vision_model: "local/vision-model",
          effort: "low", workspaces: { [f.workspace]: { custom_setting: "keep-workspace" } }, custom_setting: { keep: [1, "two"] },
        };
        writeFileSync(f.settingsPath, JSON.stringify(original));
        const baseUrl = f.settings.providers.local.base_url;
        const opts = { cwd: f.workspace, env: f.env };
        const anonymous = await runReirin(["provider", "add", "second-local", "--protocol", "openai-chat-completions", "--base-url", baseUrl, "--auth", "none", "--model", "second-model"], opts);
        expect(anonymous.code).toBe(0);
        expect(anonymous.stderr).toBe("");
        expect(anonymous.stdout).toStartWith("Added provider second-local.");
        expect(anonymous.stdout).toMatch(/selection.*unchanged/i);
        expect(anonymous.stdout).toContain("reirin provider second-local");
        const auth = { type: "bearer" };
        const key = "second-remote-key";
        const bearer = await runReirin(["provider", "add", "second-remote", "--protocol", "openai-chat-completions", "--base-url", baseUrl, "--auth", auth.type, "--api-key-stdin", "--model", "opaque/custom:v1", "--json"], { ...opts, stdin: `${key}\n` });
        expect(bearer.code).toBe(0);
        expect(bearer.stderr).toBe("");
        expect(JSON.parse(bearer.stdout)).toEqual({ kind: "provider", action: "add", id: "second-remote", protocol: "openai-chat-completions", base_url: baseUrl, auth, model: "opaque/custom:v1", selection_changed: false });
        const saved = readFileSync(f.settingsPath, "utf8");
        expect(JSON.parse(saved)).toEqual({
          ...original,
          models: { ...original.models, "second-local": "second-model", "second-remote": "opaque/custom:v1" },
          providers: {
            ...original.providers,
            "second-local": { protocol: "openai-chat-completions", base_url: baseUrl, auth: { type: "none" }, model_metadata: { "second-model": {} } },
            "second-remote": { protocol: "openai-chat-completions", base_url: baseUrl, auth, model_metadata: { "opaque/custom:v1": {} } },
          },
        });
        expect(saved + bearer.stdout).not.toContain(key);
        const status = await runReirin(["status", "--json"], opts);
        expect(status.code).toBe(0);
        expect(JSON.parse(status.stdout)).toMatchObject({ model_source: "local", model: "local-model" });
        expect(f.requests).toHaveLength(0);
        const selection = await runReirin(["provider", "second-remote"], opts);
        expect(selection.code).toBe(0);
        expect(selection.stderr).toBe("");
        const reply = await runReirin(["ask", "--json", "--no-save", "say hello"], { ...opts, timeoutMs: 20000 });
        expect(reply.code).toBe(0);
        expect(reply.stderr).toBe("");
        expect(JSON.parse(reply.stdout).output).toBe("local reply");
        expect(f.requests).toHaveLength(1);
        expect(f.requests[0]).toMatchObject({ path: "/v1/chat/completions", authorization: `Bearer ${key}`, body: { model: "opaque/custom:v1" } });
      } finally { f.close(); }
    }, 30000);

    test.each([
      ["openai-responses", "bearer"],
      ["anthropic-messages", "x-api-key"],
    ])("selects %s with %s after its key is removed, but ask fails before contacting the endpoint", async (protocol, authType) => {
      const f = fixture();
      try {
        const auth = { type: authType };
        const opts = { cwd: f.workspace, env: f.env };
        const originalCredentials = readFileSync(credentialsPath(f.home));
        const baseUrl = f.settings.providers.local.base_url;
        const result = await runReirin(["provider", "add", "pending", "--protocol", protocol, "--base-url", baseUrl, "--auth", authType, "--api-key-stdin", "--model", "pending-model", "--json"], { ...opts, stdin: "pending-fixture-key\n" });
        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        const base_url = protocol === "anthropic-messages" ? baseUrl.slice(0, -3) : baseUrl;
        expect(JSON.parse(result.stdout)).toEqual({ kind: "provider", action: "add", id: "pending", protocol, base_url, auth, model: "pending-model", selection_changed: false });
        const beforeSelection = readFileSync(f.settingsPath, "utf8");
        expect(JSON.parse(beforeSelection)).toEqual({
          ...f.settings,
          models: { ...f.settings.models, pending: "pending-model" },
          providers: { ...f.settings.providers, pending: { protocol, base_url, auth, model_metadata: { "pending-model": {} } } },
        });
        writeFileSync(credentialsPath(f.home), originalCredentials);
        const selection = await runReirin(["provider", "pending"], opts);
        expect(selection.code).toBe(0);
        expect(selection.stderr).toBe("");
        const status = await runReirin(["status", "--json"], opts);
        expect(status.code).toBe(0);
        expect(JSON.parse(status.stdout)).toMatchObject({ model_source: "pending", model: "pending-model" });
        expect(f.requests).toHaveLength(0);
        const afterSelection = readFileSync(f.settingsPath, "utf8");
        const reply = await runReirin(["ask", "--json", "--no-save", "say hello"], opts);
        expect(reply.code).toBeGreaterThan(0);
        expect(reply.signal).toBeNull();
        expect(reply.timedOut).toBe(false);
        expect(readFileSync(f.settingsPath, "utf8")).toBe(afterSelection);
        expect(f.requests).toHaveLength(0);
      } finally { f.close(); }
    }, 20000);

    test("stores a stdin key outside settings and sends it to the endpoint", async () => {
      const f = fixture();
      try {
        const key = "sk-direct-stdin-key-7c1f";
        const opts = { cwd: f.workspace, env: f.env };
        const baseUrl = f.settings.providers.local.base_url;
        const added = await runReirin(["provider", "add", "direct", "--protocol", "openai-chat-completions", "--base-url", baseUrl, "--auth", "bearer", "--api-key-stdin", "--model", "direct-model", "--json"], { ...opts, stdin: `${key}\n` });
        expect(added.code).toBe(0);
        expect(added.stderr).toBe("");
        expect(JSON.parse(added.stdout)).toEqual({ kind: "provider", action: "add", id: "direct", protocol: "openai-chat-completions", base_url: baseUrl, auth: { type: "bearer" }, model: "direct-model", selection_changed: false });
        const saved = readFileSync(f.settingsPath, "utf8");
        expect(saved + added.stdout).not.toContain(key);
        expect(JSON.parse(saved).providers.direct).toEqual({ protocol: "openai-chat-completions", base_url: baseUrl, auth: { type: "bearer" }, model_metadata: { "direct-model": {} } });
        expect(statSync(credentialsPath(f.home)).mode & 0o777).toBe(0o600);
        expect(JSON.parse(readFileSync(credentialsPath(f.home), "utf8"))).toEqual({ providers: { remote: { api_key: REMOTE_KEY }, direct: { api_key: key } } });
        expect(f.requests).toHaveLength(0);

        const selection = await runReirin(["provider", "direct"], opts);
        expect(selection.code).toBe(0);
        const reply = await runReirin(["ask", "--json", "--no-save", "say hello"], { ...opts, timeoutMs: 20000 });
        expect(reply.code).toBe(0);
        expect(reply.stderr).toBe("");
        expect(reply.stdout).not.toContain(key);
        expect(f.requests.at(-1)).toMatchObject({ path: "/v1/chat/completions", authorization: `Bearer ${key}`, body: { model: "direct-model" } });
      } finally { f.close(); }
    }, 30000);

    test("requires stdin for a keyed provider and rejects removed credential flags", async () => {
      const f = fixture();
      try {
        unlinkSync(credentialsPath(f.home));
        writeFileSync(f.settingsPath, JSON.stringify(f.settings, null, 2) + "\n");
        const before = readFileSync(f.settingsPath, "utf8");
        const base = ["provider", "add", "keyed", "--protocol", "openai-chat-completions", "--base-url", f.settings.providers.local.base_url, "--auth", "bearer", "--model", "m", "--json"];
        const cases = [
          { args: base, stdin: "", code: "MissingCredentialSource", mentions: ["--api-key-stdin"] },
          { args: [...base, "--api-key-stdin"], stdin: "\n", code: "MissingApiKey" },
          { args: [...base, "--api-key-stdin", "--auth-env", "LEGACY_FIXTURE_TOKEN"], stdin: "sk-x\n", code: "UnknownFlag" },
          { args: [...base, "--key-env", "LEGACY_FIXTURE_TOKEN"], stdin: "", code: "UnknownFlag" },
          { args: [...base, "--api-key", "sk-in-argv"], stdin: "", code: "ApiKeyArgument", mentions: ["--api-key-stdin"] },
        ];
        for (const entry of cases) {
          const result = await runReirin(entry.args, { cwd: f.workspace, env: f.env, stdin: entry.stdin });
          expect(result.code).not.toBe(0);
          const error = JSON.parse(result.stdout);
          expect(error.code).toBe(entry.code);
          for (const text of entry.mentions ?? []) expect(error.error).toContain(text);
          expect(result.stdout + result.stderr).not.toContain("sk-in-argv");
          expect(readFileSync(f.settingsPath, "utf8")).toBe(before);
          expect(existsSync(credentialsPath(f.home))).toBe(false);
        }
      } finally { f.close(); }
    }, 30000);

    test("duplicate and invalid additions return JSON errors and preserve profile bytes", async () => {
      const f = fixture();
      try {
        // Retain noncanonical whitespace so an accidental rewrite is observable.
        writeFileSync(f.settingsPath, JSON.stringify(f.settings, null, 2) + "\n");
        const before = readFileSync(f.settingsPath, "utf8");
        const valid = ["provider", "add", "new-connection", "--protocol", "openai-chat-completions", "--base-url", f.settings.providers.local.base_url, "--auth", "none", "--model", "new-model"];
        const replace = (flag: string, value: string) => valid.map((arg, index) => index === valid.indexOf(flag) + 1 ? value : arg);
        const cases = [
          { args: valid.map((arg, index) => index === 2 ? "local" : arg), code: "ProviderAlreadyExists" },
          ...["--protocol", "--base-url", "--auth"].map(flag => ({ args: valid.filter((_, index) => index !== valid.indexOf(flag) && index !== valid.indexOf(flag) + 1) })),
          { args: valid.filter((_, index) => index !== 2) },
          { args: replace("--protocol", "invalid") },
          { args: replace("--base-url", "not-a-url") },
          { args: replace("--auth", "secret-token-value") },
          { args: replace("--auth", "bearer") },
          { args: replace("--auth", "x-api-key") },
          { args: [...valid, "--auth-env", "LEGACY_FIXTURE_TOKEN"], code: "UnknownFlag" },
          { args: [...valid, "--api-key-stdin"] },
          { args: [...replace("--auth", "bearer"), "--auth-env", "secret-token-value"], code: "UnknownFlag" },
        ];
        for (const entry of cases) {
          const result = await runReirin([...entry.args, "--json"], { cwd: f.workspace, env: f.env });
          expect(result.code).not.toBe(0);
          const error = JSON.parse(result.stdout);
          expect(error).toEqual({ kind: "provider", error: expect.any(String), code: expect.any(String) });
          expect(error.error.length).toBeGreaterThan(0);
          expect(error.code).toMatch(/^[A-Z][A-Za-z0-9]+$/);
          if ("code" in entry) expect(error.code).toBe(entry.code);
          expect(result.stdout).not.toContain("Added provider");
          expect(readFileSync(f.settingsPath, "utf8")).toBe(before);
          expect(f.requests).toHaveLength(0);
        }
      } finally { f.close(); }
    }, 30000);

    test("bootstraps an empty profile and keeps a single add usable as a provider ID", async () => {
      const f = fixture();
      try {
        unlinkSync(f.settingsPath);
        const opts = { cwd: f.workspace, env: f.env };
        const addition = await runReirin(["provider", "add", "add", "--protocol", "openai-chat-completions", "--base-url", f.settings.providers.local.base_url, "--auth", "none", "--model", "first-model", "--json"], opts);
        expect(addition.code).toBe(0);
        expect(addition.stderr).toBe("");
        expect(JSON.parse(addition.stdout)).toMatchObject({ id: "add", selection_changed: false });
        const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
        expect(saved.provider).toBeUndefined();
        expect(saved.model).toBeUndefined();
        expect(saved.models).toEqual({ add: "first-model" });
        expect(f.requests).toHaveLength(0);
        const selection = await runReirin(["provider", "add"], opts);
        expect(selection.code).toBe(0);
        expect(selection.stderr).toBe("");
        const reply = await runReirin(["ask", "--json", "--no-save", "say hello"], { ...opts, timeoutMs: 20000 });
        expect(reply.code).toBe(0);
        expect(reply.stderr).toBe("");
        expect(JSON.parse(reply.stdout).output).toBe("local reply");
        expect(f.requests).toHaveLength(1);
        expect(f.requests[0]).toMatchObject({ path: "/v1/chat/completions", authorization: null, body: { model: "first-model" } });
      } finally { f.close(); }
    }, 25000);
  });

  test("CLI selection persists a configured name and uses only its credential", async () => {
    const f = fixture();
    try {
      const selection = await runReirin(["provider", "remote"], { cwd: f.workspace, env: f.env });
      expect(selection.code).toBe(0);
      expect(JSON.parse(readFileSync(f.settingsPath, "utf8")).provider).toBe("remote");
      const result = await runReirin(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(`reirin ask failed: ${result.stdout} ${result.stderr}; paths=${f.requests.map(r => r.path).join(",")}`);
      expect(result.code).toBe(0);
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].authorization).toBe("Bearer own-provider-token");
      expect(f.requests[0].body.model).toBe("remote-model");
    } finally { f.close(); }
  }, 25000);

  test.each([false, true])("CLI selection preserves a saved default and fills only an unset one (already saved: %s)", async alreadySaved => {
    const f = fixture();
    try {
      writeFileSync(f.settingsPath, JSON.stringify({
        ...f.settings,
        models: alreadySaved ? f.settings.models : { local: "local-model" },
        workspaces: { [f.workspace]: { models: { remote: "workspace-model" } } },
      }));
      const selection = await runReirin(["provider", "remote"], { cwd: f.workspace, env: f.env });
      if (selection.code !== 0) throw new Error(selection.stdout + selection.stderr);
      const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
      expect(saved.provider).toBe("remote");
      expect(saved.models).toEqual({ local: "local-model", remote: alreadySaved ? "remote-model" : "workspace-model" });
      expect(saved.workspaces[f.workspace].models.remote).toBe("workspace-model");
      expect(saved.providers).toEqual(f.settings.providers);
    } finally { f.close(); }
  });

  test("catalog listing and file model selection do not require a catalog login", async () => {
    const f = fixture();
    try {
      f.settings.provider = "remote";
      f.save();
      unlinkSync(credentialsPath(f.home));
      const env = f.env;
      const catalog = await runReirin(["models"], { cwd: f.workspace, env });
      if (catalog.code !== 0) throw new Error(catalog.stdout + catalog.stderr);
      expect(catalog.stdout).toContain("remote-model");
      f.settings.models.remote = "opaque/custom:v1";
      f.save();
      const selection = await runReirin(["status", "--json"], { cwd: f.workspace, env });
      if (selection.code !== 0) throw new Error(selection.stdout + selection.stderr);
      expect(JSON.parse(selection.stdout).model).toBe("opaque/custom:v1");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  });

  test("executes a tool and returns its result to the same connection", async () => {
    const f = fixture(body => body.messages.some((message: any) => message.role === "tool")
      ? completion(body.model, "read succeeded")
      : toolCompletion(body.model, "read_file", { path: "note.txt" }));
    try {
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      const result = await runReirin(["ask", "--json", "--no-save", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).output).toBe("read succeeded");
      expect(f.requests).toHaveLength(2);
      const returned = f.requests[1].body.messages.find((message: any) => message.role === "tool");
      expect(returned.tool_call_id).toBe("call-local");
      expect(returned.content).toContain("fixture contents");
      expect(f.requests.every(request => request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 25000);

  test("saved sessions resume the named connection and reject endpoint rebinding", async () => {
    const f = fixture();
    try {
      const first = await runReirin(["ask", "--json", "remember this"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const session = JSON.parse(first.stdout).session_id;
      expect(session.length).toBeGreaterThan(0);
      const second = await runReirin(["ask", "--json", "--resume", session, "continue"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (second.code !== 0) throw new Error(second.stdout + second.stderr);
      expect(f.requests).toHaveLength(2);
      expect(f.requests[1].body.messages.some((message: any) => message.content?.includes("remember this"))).toBe(true);
      f.settings.providers.local.base_url += "/changed";
      f.save();
      const rebound = await runReirin(["ask", "--json", "--resume", session, "continue again"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(rebound.code).not.toBe(0);
      expect(f.requests).toHaveLength(2);
    } finally { f.close(); }
  }, 60000);

  // OpenAI-protocol requests no longer carry an output-token cap (b1dd621; CHANGELOG: "reirin no longer sends an
  // output-token cap on any `openai-responses` or `openai-chat-completions` request"), so max_tokens is absent on
  // every request. A model's declared reasoning_efforts still decide whether the selected effort reaches the wire, so
  // reasoning_effort shows which model's capabilities each request resolved.
  test.each(["inherited", "override"])("subagent requests preserve connection and %s model capabilities", async mode => {
    const childModel = mode === "inherited" ? "local-model" : "child-model";
    const callId = `capability-child-${mode}`;
    const isParent = (body: ChatCompletionsRequest) => !subagentActions(body).includes("memorial");
    let childResult: SubagentFixtureResult | undefined;
    const f = fixture(body => {
      if (!isParent(body)) return completion(body.model, "child reply");
      const returned = body.messages.find((message: ChatCompletionsMessage) => message.role === "tool" && message.tool_call_id === callId);
      if (!returned) return toolCompletion(body.model, "subagent", {
        request: { action: "run", task: "child-marker", ...(mode === "inherited" ? {} : { model: childModel }) },
      }, callId);
      const outcome = awaitOutcome(body, callId);
      if (outcome instanceof Response) return outcome;
      childResult = outcome;
      return completion(body.model, "parent reply");
    });
    Object.assign(f.settings, { effort: "high" });
    Object.assign(f.settings.providers.local.model_metadata["local-model"], { reasoning_efforts: ["low", "high"] });
    (f.settings.providers.local.model_metadata as any)["child-model"] = { context_window: 32768, max_output_tokens: 1024, supports_tool_use: true, reasoning_efforts: ["low"] };
    f.save();
    try {
      const result = await runReirin(["ask", "--json", "Delegate a task"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).output).toBe("parent reply");
      expect(childResult).toMatchObject({ ok: true, result: "child reply" });
      const children = f.requests.filter(request => !isParent(request.body));
      const parents = f.requests.filter(request => isParent(request.body));
      expect(children).toHaveLength(1);
      expect(children[0]!.body.model).toBe(childModel);
      expect(children[0]!.body.reasoning_effort).toBe(mode === "override" ? undefined : "high");
      expect(parents.length).toBeGreaterThanOrEqual(2);
      expect(parents.every(request => request.body.model === "local-model" && request.body.reasoning_effort === "high")).toBe(true);
      expect(parents.some(request => request.body.messages.some((message: ChatCompletionsMessage) => message.role === "tool" && message.tool_call_id === callId))).toBe(true);
      expect(f.requests.every(request => request.body.max_tokens === undefined)).toBe(true);
      expect(f.requests.every(request => request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 35000);

  // A model override is resolved against the connection's configured catalog before any child session exists, so an
  // unknown name fails fast with guidance instead of spending a provider request in the child
  // (src/core/subagent/tool_host.zig resolveOverrideModel).
  test("subagent requests reject an unknown model override on the same connection before contacting it", async () => {
    const f = fixture(body => {
      if (body.messages.some((message: any) => message.role === "user" && message.content?.includes("child-marker"))) return completion(body.model, "child reply");
      if (body.messages.some((message: any) => message.role === "tool")) return completion(body.model, "parent reply");
      return toolCompletion(body.model, "subagent", { request: { action: "run", task: "child-marker", model: "unknown-model" } });
    });
    try {
      const result = await runReirin(["ask", "--json", "Delegate a task"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).output).toBe("parent reply");
      expect(f.requests.map(request => request.body.model)).toEqual(["local-model", "local-model"]);
      const rejected = JSON.parse(f.requests[1].body.messages.at(-1).content);
      expect(rejected).toMatchObject({ ok: false, error_code: "unknown_model" });
      expect(rejected.result).toContain("unknown-model");
      expect(rejected.result).toContain("local-model");
      expect(f.requests.every(request => request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 35000);

  test("idle child forks preserve provider capabilities across parent switches and reject endpoint rebinding", async () => {
    let serial = 0;
    let active: { callId: string; request: Record<string, unknown>; result?: SubagentFixtureResult } | undefined;
    const routeErrors: string[] = [];
    const f = fixture(body => {
      try {
        // Headless `reirin ask` omits parent `subagent` from Turn-1 advertisement,
        // while child sessions still advertise `memorial`.
        if (subagentActions(body).includes("memorial")) return completion(body.model, "child reply");
        if (!active) throw new Error("Unexpected root request without an active action");
        const returned = body.messages.find((message: ChatCompletionsMessage) => message.role === "tool" && message.tool_call_id === active!.callId);
        if (!returned) return toolCompletion(body.model, "subagent", { request: active.request }, active.callId);
        // Pending admissions must settle before the parent finalizes, or shutdown cancels the child work.
        const outcome = awaitOutcome(body, active.callId);
        if (outcome instanceof Response) return outcome;
        active.result = outcome;
        return completion(body.model, `parent reply ${active.callId}`);
      } catch (error) {
        routeErrors.push(error instanceof Error ? error.stack ?? error.message : String(error));
        return new Response("provider binding fixture route failed", { status: 422 });
      }
    });
    f.settings.models.local = "shared-model";
    f.settings.models.remote = "shared-model";
    Object.assign(f.settings, { effort: "high" });
    Object.assign(f.settings.providers.local, { model_metadata: { "shared-model": { context_window: 32768, max_output_tokens: 512, supports_tool_use: true, reasoning_efforts: ["low"] } } });
    Object.assign(f.settings.providers.remote, { model_metadata: { "shared-model": { context_window: 65536, max_output_tokens: 1024, supports_tool_use: true, reasoning_efforts: ["low", "high"] } } });
    f.save();
    let session: string | undefined;
    const action = async (provider: "local" | "remote", request: Record<string, unknown>) => {
      const callId = `provider-child-${++serial}`;
      active = { callId, request };
      const result = await runReirin(["ask", "--model", `${provider}/shared-model`, "--json", ...(session ? ["--resume", session] : []), `PROVIDER_ROOT:${callId}`], {
        cwd: f.workspace, env: f.env, timeoutMs: 30000,
      });
      expect(routeErrors, routeErrors.join("\n")).toEqual([]);
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const saved: unknown = JSON.parse(result.stdout);
      if (saved === null || typeof saved !== "object" || !("session_id" in saved) || typeof saved.session_id !== "string"
        || !("output" in saved) || typeof saved.output !== "string") throw new Error("Malformed saved parent response");
      if (session) expect(saved.session_id).toBe(session);
      session = saved.session_id;
      expect(saved.output).toBe(`parent reply ${callId}`);
      if (!active.result) throw new Error(`Missing consumer-visible result for ${callId}`);
      const returned = active.result;
      active = undefined;
      return returned;
    };
    const ok = async (provider: "local" | "remote", request: Record<string, unknown>) => {
      const result = await action(provider, request);
      expect(result).toMatchObject({ ok: true });
      return result;
    };
    const childRequests = () => f.requests.filter(request => subagentActions(request.body).includes("memorial"));
    try {
      const seed = await ok("remote", { action: "message", agent: "reader", message: "PROVIDER_CHILD:seed" });
      const snapshot = await ok("remote", { action: "snapshot", agent: "reader" });
      expect(seed.result).toContain("child reply");
      expect(snapshot.child_id).toBeString();
      expect(snapshot.snapshot_id).toBeString();
      const beforeForks = childRequests().length;
      const bound = await ok("remote", { action: "fork", snapshot: snapshot.snapshot_id, agent: "bound-reader" });
      const rebound = await ok("remote", { action: "fork", snapshot: snapshot.snapshot_id, agent: "rebound-reader" });
      expect(new Set([snapshot.child_id, bound.child_id, rebound.child_id]).size).toBe(3);
      for (const id of [snapshot.child_id, bound.child_id, rebound.child_id]) expect(id).toBeString();
      expect(childRequests().length).toBe(beforeForks); // Forking materializes idle identities without starting work.
      const beforeSwitch = f.requests.length;
      const resumed = await ok("local", { action: "message", agent: "bound-reader", message: "PROVIDER_CHILD:bound" });
      expect(resumed.result).toContain("child reply");
      const switched = f.requests.slice(beforeSwitch);
      const child = switched.filter(request => subagentActions(request.body).includes("memorial"));
      const parent = switched.filter(request => !subagentActions(request.body).includes("memorial"));
      expect(child.length).toBeGreaterThan(0);
      expect(parent.length).toBeGreaterThan(0);
      expect(child.every(request => request.body.messages.some((message: ChatCompletionsMessage) => message.role === "user" && chatContentText(message.content).includes("PROVIDER_CHILD:bound")))).toBe(true);
      // The identical model id resolves remote "high" for the child, but not for the local parent.
      expect(child.every(request => request.body.reasoning_effort === "high" && request.authorization === `Bearer ${REMOTE_KEY}`)).toBe(true);
      expect(parent.every(request => request.body.reasoning_effort === undefined && request.authorization === null)).toBe(true);
      const beforeFinished = childRequests().length;
      expect(await action("local", { action: "message", agent: "bound-reader", message: "MUST_NOT_REVIVE" }))
        .toMatchObject({ ok: false, error_code: "child_finished", child_id: bound.child_id });
      expect(childRequests().length).toBe(beforeFinished);
      f.settings.providers.remote.base_url += "/changed";
      f.save();
      const beforeRebound = f.requests.length;
      expect(await action("local", { action: "message", agent: "rebound-reader", message: "MUST_NOT_REBIND" }))
        .toMatchObject({ ok: false, error_code: "child_failed" });
      const rejected = f.requests.slice(beforeRebound);
      expect(rejected.length).toBeGreaterThan(0);
      expect(rejected.every(request => !subagentActions(request.body).includes("memorial") && request.authorization === null)).toBe(true);
      expect(childRequests().length).toBe(beforeFinished);
      expect(f.requests.every(request => request.path === "/v1/chat/completions" && request.body.model === "shared-model" && request.body.max_tokens === undefined)).toBe(true);
      expect(f.requests.slice(0, beforeSwitch).every(request => request.body.reasoning_effort === "high" && request.authorization === `Bearer ${REMOTE_KEY}`)).toBe(true);
    } finally { f.close(); }
  }, 180000);

  test("configured child compacts real reads within one work item and continues with child model capabilities", async () => {
    const fileCount = 24;
    const linesPerFile = 100;
    const summaryMarker = "COMPACTED_CHILD_READ_EVIDENCE_73a1";
    const observedReads = new Set<string>();
    let issuedReads = 0;
    let summaries = 0;
    let readsAfterSummary = 0;
    let childResult: SubagentFixtureResult | undefined;
    const routeErrors: string[] = [];
    const f = fixture((body: ChatCompletionsRequest) => {
      try {
        if (body.model === "child-model") {
          for (const message of body.messages) {
            if (message.role !== "tool" || !message.tool_call_id?.startsWith("child-read-")) continue;
            const index = message.tool_call_id.slice("child-read-".length);
            if (chatContentText(message.content).includes(`CHILD_READ_${index}_TAIL`)) observedReads.add(index);
          }
          if (body.tool_choice === "none" || body.messages.some(message => chatContentText(message.content).includes("HOST COMPACTION DIRECTIVE"))) {
            summaries++;
            expect(observedReads.has("1")).toBe(true);
            // Retain a real earlier read fact without making the synthetic summary grow with the workload.
            const summary = `${summaryMarker} CHILD_READ_1_TAIL`;
            return completion(body.model, summary);
          }
          // Keep progress outside compacted history: old tool calls are legitimately removed.
          if (issuedReads < fileCount) {
            if (summaries > 0) {
              expect(body.messages.some(message => chatContentText(message.content).includes(summaryMarker))).toBe(true);
              readsAfterSummary++;
            }
            const index = ++issuedReads;
            return toolCompletion(body.model, "read_file", { path: `child-context-${index}.txt` }, `child-read-${index}`);
          }
          expect(observedReads.has(String(fileCount))).toBe(true);
          return completion(body.model, `child completed after compaction: CHILD_READ_${fileCount}_TAIL`);
        }
        expect(subagentActions(body)).toEqual([]);
        const returned = body.messages.find(message => message.role === "tool" && message.tool_call_id === "compact-child");
        if (!returned) return toolCompletion(body.model, "subagent", {
          request: { action: "message", agent: "reader", model: "child-model", message: `Read child-context-1.txt through child-context-${fileCount}.txt in order during this work item, retain their evidence, and report the final tail.` },
        }, "compact-child");
        const outcome = awaitOutcome(body, "compact-child");
        if (outcome instanceof Response) return outcome;
        childResult = outcome;
        return completion(body.model, "parent received compacted child result");
      } catch (error) {
        routeErrors.push(error instanceof Error ? error.stack ?? error.message : String(error));
        return new Response("child compaction fixture route failed", { status: 422 });
      }
    });
    Object.assign(f.settings.providers.local.model_metadata, {
      "child-model": { context_window: 65536, max_output_tokens: 512, supports_tool_use: true },
    });
    Object.assign(f.settings, { max_agent_steps: fileCount + 8 });
    f.save();
    try {
      for (let index = 1; index <= fileCount; index++) {
        // Each ~14 KB result stays below the 16 KiB offload threshold; its >3600 text tokens also exceed
        // the child's 3251-token recent-tail target, keeping the same indivisible-step retention path.
        // 24 reads provide 86400 detail-word tokens alone, above the 52019-token compaction high-water.
        // The 65536 child window is only 1/4 of the parent's, but doubles the handoff soft ceiling to 16256.
        writeFileSync(join(f.workspace, `child-context-${index}.txt`),
          Array.from({ length: linesPerFile }, (_, line) => `evidence ${index}:${line} ${"detail ".repeat(18)}\n`).join("") + `CHILD_READ_${index}_TAIL\n`);
      }
      const result = await runReirin(["ask", "--json", "Read the evidence in one child work item"], {
        cwd: f.workspace, env: f.env, timeoutMs: 60000,
      });
      expect(routeErrors, routeErrors.join("\n")).toEqual([]);
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const saved: unknown = JSON.parse(result.stdout);
      expect(saved).toMatchObject({ output: "parent received compacted child result" });
      expect(childResult).toMatchObject({ ok: true });
      expect(childResult?.result).toContain(`CHILD_READ_${fileCount}_TAIL`);
      expect(observedReads.size).toBe(fileCount);
      expect(summaries).toBeGreaterThan(0);
      expect(readsAfterSummary).toBeGreaterThan(0);
      const childRequests = f.requests.filter(request => request.body.model === "child-model");
      const summaryRequests = childRequests.filter(request => request.body.tool_choice === "none");
      expect(summaryRequests.length).toBeGreaterThan(0);
      expect(childRequests.filter(request => request.body.tool_choice !== "none").every(request => subagentActions(request.body).includes("memorial"))).toBe(true);
      const parentRequests = f.requests.filter(request => request.body.model === "local-model");
      // Only the child's declared 65536-token window compacts; the parent's window remains 262144.
      expect(parentRequests.every(request => request.body.tool_choice !== "none" && !subagentActions(request.body).includes("memorial"))).toBe(true);
      expect(f.requests.every(request => request.body.max_tokens === undefined && request.path === "/v1/chat/completions" && request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 90000);

  test("automatic permission review uses the custom connection", async () => {
    const f = fixture(body => {
      if (body.tools?.some((tool: any) => tool.function?.name === "permission_decision")) return toolCompletion(body.model, "permission_decision", { decision: "clear", rationale: "fixture review" });
      if (body.messages.some((message: any) => message.role === "tool")) return completion(body.model, "edit finished");
      return toolCompletion(body.model, "shell", { command: "python3 -c 'print(42)'" });
    });
    try {
      f.settings.permission_mode = "auto";
      (f.settings.providers.local as any).reviewer_model = "review-model";
      (f.settings.providers.local.model_metadata as any)["review-model"] = { context_window: 262144, max_output_tokens: 512 };
      f.save();
      const result = await runReirin(["ask", "--json", "--no-save", "Run the Python snippet"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const review = f.requests.find(request => request.body.tools?.some((tool: any) => tool.function?.name === "permission_decision"));
      expect(review?.body.model).toBe("review-model");
      // The reviewer model's metadata applies, but no output cap is sent (b1dd621).
      expect(review?.body.max_tokens).toBeUndefined();
      expect(f.requests.every(request => request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 35000);

  test.each(["clear", "caution", "missing", "refused", "truncated", "incomplete"])("custom review response recovery preserves %s outcome", async outcome => {
    let marker = "";
    let reviews = 0;
    const f = fixture(body => {
      if (body.tools?.some((tool: any) => tool.function?.name === "permission_decision")) {
        reviews++;
        if (reviews === 1 || (outcome === "missing" && reviews === 2)) {
          if (outcome === "refused" || outcome === "truncated" || outcome === "incomplete") {
            const chunks = [
              { id: "review", model: body.model, choices: [{ index: 0, delta: outcome === "refused" ? { refusal: "Cannot review this." } : { content: "Incomplete review." }, finish_reason: null }] },
              // "incomplete" ends at EOF with neither finish_reason nor [DONE].
              ...(outcome === "incomplete" ? [] : [{ id: "review", model: body.model, choices: [{ index: 0, delta: {}, finish_reason: outcome === "truncated" ? "length" : "stop" }] }]),
            ];
            return new Response(chunks.map(chunk => `data: ${JSON.stringify(chunk)}\n\n`).join("") + (outcome === "incomplete" ? "" : "data: [DONE]\n\n"), { headers: { "content-type": "text/event-stream" } });
          }
          return completion(body.model, "The action looks safe.");
        }
        return toolCompletion(body.model, "permission_decision", { decision: outcome === "caution" ? "caution" : "clear" });
      }
      if (body.messages.some((message: any) => message.role === "tool")) return completion(body.model, "review finished");
      return toolCompletion(body.model, "shell", { command: `python3 -c 'from pathlib import Path; p=Path(${JSON.stringify(marker)}); p.write_text(p.read_text()+"one\\n")'` });
    });
    try {
      marker = join(f.workspace, "review-effects.txt");
      writeFileSync(marker, "");
      f.settings.permission_mode = "auto";
      f.save();
      const result = await runReirin(["ask", "--json", "--no-save", "Run the local fixture once."], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      // An interrupted review carries no verdict, so it is asked again like a
      // reply without the decision tool; the retry's clear verdict authorizes.
      expect(readFileSync(marker, "utf8")).toBe(["clear", "incomplete"].includes(outcome) ? "one\n" : "");
      expect(reviews).toBe(["clear", "caution", "missing", "incomplete"].includes(outcome) ? 2 : 1);
      const requests = f.requests.filter(request => request.body.tools?.some((tool: any) => tool.function?.name === "permission_decision"));
      if (reviews === 2) expect(requests[1].body).toEqual(requests[0].body);
      expect(f.requests.every(request => request.path === "/v1/chat/completions")).toBe(true);
    } finally { f.close(); }
  }, 20000);

  test.each(["caution", "invalid"])("%s custom permission reviews never authorize execution", async decision => {
    let marker = "";
    const f = fixture(body => {
      if (body.tools?.some((tool: any) => tool.function?.name === "permission_decision")) return toolCompletion(body.model, "permission_decision", { decision, rationale: "fixture review" });
      if (body.messages.some((message: any) => message.role === "tool")) return completion(body.model, "action held");
      return toolCompletion(body.model, "shell", { command: `python3 -c 'open("${marker}", "w").write("bad")'` });
    });
    try {
      marker = join(f.workspace, "review-must-not-run.txt");
      f.settings.permission_mode = "auto";
      f.save();
      const result = await runReirin(["ask", "--json", "--no-save", "Run the Python snippet"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests.some(request => request.body.tools?.some((tool: any) => tool.function?.name === "permission_decision"))).toBe(true);
      expect(existsSync(marker)).toBe(false);
      expect(f.requests.every(request => request.path === "/v1/chat/completions")).toBe(true);
    } finally { f.close(); }
  }, 20000);

  test("resume uses its own key when a different bearer connection is the default", async () => {
    const f = fixture();
    try {
      f.settings.providers.local.auth = { type: "bearer" };
      f.settings.provider = "remote";
      f.save();
      writeTestCredentials(f.home, { providers: { local: { api_key: "local-only-token" } } });
      const env = f.env;
      const first = await runReirin(["ask", "--json", "remember remote"], { cwd: f.workspace, env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const id = JSON.parse(first.stdout).session_id;
      expect(f.requests[0].authorization).toBe("Bearer own-provider-token");
      f.settings.provider = "local";
      f.save();
      const resumed = await runReirin(["ask", "--json", "--resume", id, "continue"], { cwd: f.workspace, env, timeoutMs: 20000 });
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      expect(f.requests).toHaveLength(2);
      expect(f.requests[1].body.model).toBe("remote-model");
      expect(f.requests[1].authorization).toBe("Bearer own-provider-token");
    } finally { f.close(); }
  }, 45000);

  test("malformed workspace provider overrides fail before any network request", async () => {
    const f = fixture();
    try {
      f.settings.provider = "gateway";
      (f.settings as any).workspaces = { [f.workspace]: { provider: "local", permission_mode: "invalid" } };
      f.save();
      const result = await runReirin(["ask", "--json", "--no-save", "local-only prompt"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      expect(result.code).not.toBe(0);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 15000);

  test("truncated tool streams cannot execute a partially delivered call", async () => {
    // No finish_reason and no [DONE]: the call's arguments never closed.
    const f = fixture(() => new Response(`data: ${JSON.stringify({ choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: "partial", type: "function", function: { name: "write_file", arguments: JSON.stringify({ path: "must-not-exist.txt", content: "unsafe" }).slice(0, -2) } }] }, finish_reason: null }] })}\n\n`, { headers: { "content-type": "text/event-stream" } }));
    try {
      f.settings.permission_mode = "full-access";
      (f.settings as any).yolo_acknowledged = true;
      f.save();
      const result = await runReirin(["ask", "--json", "--no-save", "Write must-not-exist.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      expect(result.code).not.toBe(0);
      expect(existsSync(join(f.workspace, "must-not-exist.txt"))).toBe(false);
      // Interrupted responses retry, but no request ever returns a tool result.
      expect(f.requests.length).toBeGreaterThanOrEqual(1);
      expect(f.requests.every(request => request.body.messages.every((message: any) => message.role !== "tool"))).toBe(true);
    } finally { f.close(); }
  }, 15000);

  test.each(["headers", "stream"])("cancellation stops stalled custom %s without replaying the POST", async phase => {
    const f = fixture(() => phase === "headers" ? new Promise<Response>(() => {}) : new Response(new ReadableStream({ start(controller) { controller.enqueue(new TextEncoder().encode('data: {"choices":[{"index":0,"delta":{"content":"partial"}}]}\n\n')); } }), { headers: { "content-type": "text/event-stream" } }));
    const env = { ...inheritedEnv(), ...f.env };
    const child = Bun.spawn([REIRIN_BIN, "ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const output = Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text()]);
    let forced = false;
    const timer = setTimeout(() => { forced = true; child.kill("SIGKILL"); }, 8000);
    try {
      const until = Date.now() + 5000;
      while (f.requests.length === 0 && child.exitCode === null && Date.now() < until) await Bun.sleep(10);
      expect(f.requests).toHaveLength(1);
      child.kill("SIGINT");
      expect(await child.exited).toBe(130);
      await output;
      expect(forced).toBe(false);
      expect(f.requests).toHaveLength(1);
    } finally {
      clearTimeout(timer);
      if (child.exitCode === null) child.kill("SIGKILL");
      await child.exited;
      await output;
      f.close();
    }
  }, 12000);

  test("redirects cannot forward credentials to another connection", async () => {
    const target = fixture();
    const f = fixture(() => new Response("redirect", { status: 307, headers: { location: `${target.settings.providers.local.base_url}/chat/completions` } }));
    try {
      const result = await runReirin(["ask", "--model", "remote/remote-model", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env });
      expect(result.code).not.toBe(0);
      expect(f.requests).toHaveLength(1);
      expect(target.requests).toHaveLength(0);
    } finally { f.close(); target.close(); }
  });

  test("provider error diagnostics redact the selected key", async () => {
    const f = fixture(() => Response.json({ error: { message: "rejected own-provider-token" } }, { status: 401, headers: { "retry-after": "3" } }));
    try {
      const result = await runReirin(["ask", "--model", "remote/remote-model", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      expect(result.code).toBe(1);
      expect(() => JSON.parse(result.stdout)).not.toThrow();
      expect(result.stderr).not.toContain("panic");
      expect(result.stdout + result.stderr).not.toContain("own-provider-token");
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  }, 15000);

  test.each(["slashes", "unicode", "plain", "duplicate"])("provider errors redact opaque credentials encoded as %s", async encoding => {
    const token = "alpha/beta/gamma";
    const encoded = encoding === "slashes" ? token.replaceAll("/", "\\/") : [...token].map(char => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`).join("");
    const body = encoding === "plain" ? `rejected ${token}` : encoding === "duplicate" ? `{"error":{"message":"rejected ${encoded}"},"${token}":0,"${encoded}":1}` : `{"error":{"message":"rejected ${encoded}","code":"${encoded}"}}`;
    const f = fixture(() => new Response(body, { status: 400 }));
    try {
      writeTestCredentials(f.home, { providers: { remote: { api_key: token } } });
      const result = await runReirin(["ask", "--model", "remote/remote-model", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env });
      expect(result.code).toBe(1);
      expect(() => JSON.parse(result.stdout)).not.toThrow();
      expect(result.stdout + result.stderr).not.toContain(token);
      expect(result.stdout + result.stderr).toContain(encoding === "duplicate" ? "could not be decoded" : "rejected");
    } finally { f.close(); }
  });

  test("corrupt profile JSON cannot silently choose Gateway", async () => {
    const f = fixture();
    try {
      writeFileSync(f.settingsPath, '{"provider":"local",');
      const result = await runReirin(["ask", "--json", "--no-save", "local-only prompt"], { cwd: f.workspace, env: f.env, timeoutMs: 8000, prepareHome: false });
      expect(result.code).not.toBe(0);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 12000);

  test("invalid bearer header bytes are rejected before sending", async () => {
    const f = fixture();
    try {
      writeTestCredentials(f.home, { providers: { remote: { api_key: "bad\nheader" } } });
      const result = await runReirin(["ask", "--model", "remote/remote-model", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env });
      expect(result.code).not.toBe(0);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  });

  test("launch flags select a connection and opaque model without rewriting settings", async () => {
    const f = fixture();
    try {
      const before = readFileSync(f.settingsPath, "utf8");
      const result = await runReirin(["ask", "--model", "remote/unlisted-model", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].body.model).toBe("unlisted-model");
      expect(f.requests[0].authorization).toBe("Bearer own-provider-token");
      expect(readFileSync(f.settingsPath, "utf8")).toBe(before);
    } finally { f.close(); }
  });

  test("project files cannot replace profile connections", async () => {
    const f = fixture();
    try {
      writeFileSync(join(f.workspace, ".reirin.json"), JSON.stringify({ provider: "remote", providers: { local: "invalid" } }));
      const result = await runReirin(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].body.model).toBe("local-model");
      expect(f.requests[0].authorization).toBeNull();
    } finally { f.close(); }
  });

  test("saved history remains readable after its connection is removed", async () => {
    const f = fixture();
    try {
      const saved = await runReirin(["ask", "--json", "remember this"], { cwd: f.workspace, env: f.env });
      if (saved.code !== 0) throw new Error(saved.stdout + saved.stderr);
      const id = JSON.parse(saved.stdout).session_id;
      delete (f.settings.providers as any).local;
      f.save();
      const history = await runReirin(["session", id, "--json"], { cwd: f.workspace, env: f.env });
      if (history.code !== 0) throw new Error(history.stdout + history.stderr);
      expect(history.stdout).toContain("remember this");
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  }, 25000);

  test("ignored workspace provider definitions stay inert when a sibling workspace field is malformed", async () => {
    const f = fixture();
    try {
      (f.settings as any).workspaces = {
        [f.workspace]: {
          providers: { shadow: { protocol: "openai-chat-completions", base_url: "http://127.0.0.1:1/v1", auth: { type: "none" } } },
          effort: 42,
        },
      };
      f.save();
      const result = await runReirin(["status", "--json"], { cwd: f.workspace, env: f.env });
      expect(result.code).toBe(0);
      const status = JSON.parse(result.stdout);
      expect(status.model_source).toBe("local");
      expect(status.provider_endpoint).toBe(f.settings.providers.local.base_url);
      expect(status.connected_providers).toContain("local");
      expect(status.connected_providers).not.toContain("shadow");
      expect(result.stderr).toContain("malformed_settings");
    } finally { f.close(); }
  });

  test("ignored workspace provider definitions with broken protocols stay inert during recovery", async () => {
    const f = fixture();
    try {
      (f.settings as any).workspaces = {
        [f.workspace]: {
          providers: { shadow: { protocol: "bogus", base_url: "http://127.0.0.1:1/v1", auth: { type: "none" } } },
          effort: 42,
        },
      };
      f.save();
      const result = await runReirin(["status", "--json"], { cwd: f.workspace, env: f.env });
      expect(result.code).toBe(0);
      const status = JSON.parse(result.stdout);
      expect(status.provider_endpoint).toBe(f.settings.providers.local.base_url);
      expect(result.stderr).toContain("malformed_settings");
    } finally { f.close(); }
  });

  test.each([
    ["provider auth.env", /wizard.*--api-key-stdin|--api-key-stdin.*wizard/i],
  ] as const)("rejects legacy %s settings with credential recovery guidance", async (_field, recovery) => {
    const f = fixture();
    try {
      const envName = "LEGACY_FIXTURE_TOKEN";
      const legacyAuth = { type: "bearer", env: envName };
      const legacy = { provider: "remote", providers: { ...f.settings.providers, remote: { ...f.settings.providers.remote, auth: legacyAuth } } };
      const settings = JSON.stringify({ ...f.settings, ...legacy });
      writeFileSync(f.settingsPath, settings);
      const opts = { cwd: f.workspace, env: { ...f.env, [envName]: "legacy-fixture-secret" }, prepareHome: false };

      const doctor = await runReirin(["--language", "en", "doctor", "--json"], opts);
      expect(doctor.code).toBe(0);
      expect(doctor.stdout).toContain("InvalidAuth");
      expect(doctor.stdout).toMatch(recovery);
      expect(doctor.stdout + doctor.stderr).not.toContain("legacy-fixture-secret");

      const ask = await runReirin(["ask", "--json", "--no-save", "hello"], opts);
      expect(ask.code).toBeGreaterThan(0);
      expect(ask.signal).toBeNull();
      expect(ask.timedOut).toBe(false);
      expect(readFileSync(f.settingsPath, "utf8")).toBe(settings);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  });

  test("unknown connections and missing keys fail without a Gateway fallback", async () => {
    const f = fixture();
    try {
      const unknown = await runReirin(["--provider", "missing", "ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env });
      expect(unknown.code).not.toBe(0);
      unlinkSync(credentialsPath(f.home));
      const missingKey = await runReirin(["--provider", "remote", "ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env });
      expect(missingKey.code).not.toBe(0);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 25000);
});
