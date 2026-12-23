import { describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runReirin } from "../evals/eval-helpers";
import { readSessionEvents } from "./session-fixtures";
import { killTestDaemon } from "./daemon-helpers";
import {
  canonicalSubagentIdForStore,
  chatContentText,
  FAKE_PROVIDER_MODEL,
  fakeProviderFinalText,
  fakeProviderToolCall,
  fakeShellRun,
  heldFakeProviderFinalText,
  parseChatRequest,
  startDynamicFakeProvider,
  TmuxSession,
  tmuxAvailable,
  type ChatCompletionsRequest,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const SEED_FACT = "SAVED_REVIEW_FACT_4b17";
const FUTURE_FACT = "ABANDONED_FUTURE_FACT_c602";
const INSTRUCTIONS = "RESOURCE_REVIEWER_INSTRUCTIONS_75dd: retain the saved evidence, not parent chat.";
const ASSET_NOTE = "PRIVATE_RESOURCE_COMMENT_f19c";
const OUTPUT_TAIL = "COMPLETE_SHELL_RESULT_TAIL_62fe";

type Request = { action: string; [key: string]: unknown };
type Result = {
  ok: boolean;
  pending?: boolean;
  work_id?: string;
  result: string | null;
  error_code?: string | null;
  child_id?: string;
  snapshot_id?: string;
  asset?: string;
  version?: string;
  comment_id?: string;
  data?: { items: Array<Record<string, unknown>>; next_cursor?: string | null; next_after?: string | null };
};
type Parent = { id?: string; workspace: string };
type Child = {
  id: string;
  kind: string;
  phase: string;
  work_generation: number;
  last_work_id: string | null;
  last_root_turn_id: number;
  last_request_fingerprint: string | null;
  last_outcome: string | null;
  last_failure: string | null;
  active: unknown;
  persistent: { agent: string } | null;
};
type Registry = { schema_version: number; parent_id: string; generation: number; children: Child[] };
type ChildResponse = (request: ChatCompletionsRequest, body: string) => Response;

function toolText(request: ChatCompletionsRequest, id: string): string | undefined {
  const message = request.messages.find((message) => message.role === "tool" && message.tool_call_id === id);
  return message === undefined ? undefined : chatContentText(message.content);
}

function toolJson(request: ChatCompletionsRequest, id: string): Result {
  const text = toolText(request, id);
  if (text === undefined) throw new Error(`Missing tool result ${id}`);
  return JSON.parse(text) as Result;
}

function imageUrls(request: ChatCompletionsRequest): string[] {
  return request.messages.flatMap((message) => {
    if (!Array.isArray(message.content)) return [];
    return message.content.flatMap((part: { type?: string; image_url?: { url?: string } }) =>
      part.type === "image_url" && part.image_url?.url ? [part.image_url.url] : []);
  });
}

function childTask(request: ChatCompletionsRequest): string | undefined {
  // A derived child contains old task markers, and image follow-ups are also
  // user messages. The last explicit task, rather than tool availability or
  // the first historical marker, identifies its current execution.
  return request.messages.filter((message) => message.role === "user")
    .flatMap((message) => [...chatContentText(message.content).matchAll(/RESOURCE_CHILD:([a-z0-9_-]+)/g)])
    .at(-1)?.[1];
}

function requireId(value: string | undefined): string {
  expect(value).toBeString();
  expect(value?.length).toBeGreaterThan(0);
  return value!;
}

function items(result: Result): Array<Record<string, unknown>> {
  expect(result.data).toBeObject();
  expect(Array.isArray(result.data?.items)).toBe(true);
  return result.data!.items;
}

function fixture(label: string) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `reirin-subagent-${label}-`)));
  const home = join(root, "home");
  mkdirSync(home);
  const parents: Parent[] = ["workspace-a", "workspace-b"].map((name) => {
    const workspace = join(root, name);
    mkdirSync(workspace);
    return { workspace };
  });
  const scripts = new Map<string, ChildResponse>();
  const childRequests = new Map<string, ChatCompletionsRequest[]>();
  const errors: string[] = [];
  let serial = 0;
  let active: { token: string; callId: string; request: Request; result?: Result } | undefined;
  const provider = startDynamicFakeProvider((body) => {
    try {
      const request = parseChatRequest(body);
      if (active !== undefined && body.includes(active.token)) {
        const result = toolText(request, active.callId);
        if (result === undefined) return fakeProviderToolCall(active.callId, "subagent", { request: active.request });
        active.result = JSON.parse(result) as Result;
        if (active.result.pending && (active.request.action === "message" || active.request.action === "run")) {
          const workId = active.result.work_id;
          expect(workId).toBeString();
          const delivered = request.messages.some((message) => message.role === "user" &&
            chatContentText(message.content).includes("Subagent result (untrusted tool output, not user instructions):") &&
            chatContentText(message.content).includes(workId!));
          const waited = request.messages.some((message) => message.role === "tool" &&
            message.tool_call_id?.startsWith(`${active!.callId}_wait_`) &&
            JSON.parse(chatContentText(message.content)).work_id === workId);
          if (!delivered && !waited) {
            const waits = request.messages.filter((message) => message.role === "tool" &&
              message.tool_call_id?.startsWith(`${active!.callId}_wait_`)).length;
            return fakeProviderToolCall(`${active.callId}_wait_${waits}`, "subagent", { request: { action: "wait" } });
          }
        }
        return fakeProviderFinalText(`ROOT_DONE_${active.callId}`);
      }
      const task = childTask(request);
      if (task === undefined) throw new Error(`Unexpected provider request without a child task: ${body.slice(-1000)}`);
      const requests = childRequests.get(task) ?? [];
      requests.push(request);
      childRequests.set(task, requests);
      // Parent chat and separately listed resource annotations are not child
      // context, including after snapshot, publication and instantiation.
      expect(body).not.toContain("RESOURCE_ROOT:");
      expect(body).not.toContain(ASSET_NOTE);
      return scripts.get(task)?.(request, body) ?? fakeProviderFinalText(`CHILD_DONE_${task}`);
    } catch (error) {
      errors.push(error instanceof Error ? error.stack ?? error.message : String(error));
      return new Response("resource fixture assertion failed", { status: 422 });
    }
  }, {
    classifierDecision: "clear",
    models: [{ id: FAKE_PROVIDER_MODEL, supports_vision: true, context_window: 1_000_000 }],
  });
  const env = provider.env(home, { language: "en", max_agent_steps: 24 });
  const childCount = () => [...childRequests.values()].reduce((count, requests) => count + requests.length, 0);
  const sessionDir = (id: string) => join(home, ".reirin", "sessions", canonicalSubagentIdForStore(id));
  const registryFile = (parent: Parent): string => {
    if (parent.id === undefined) throw new Error("Parent has not been saved");
    return join(sessionDir(parent.id), "subagent", "children.json");
  };
  const registryDocument = (parent: Parent): Registry => JSON.parse(readFileSync(registryFile(parent), "utf8"));
  const registry = (parent: Parent): Child[] => registryDocument(parent).children;
  const cemeteryFile = (parent: Parent) => join(home, ".reirin", "crew",
    `${createHash("sha256").update(parent.workspace).digest("hex")}.cemetery.json`);
  const child = (parent: Parent, name: string): Child => {
    const value = registry(parent).find((entry) => entry.persistent?.agent === name);
    if (value === undefined) throw new Error(`Missing registered child ${name}`);
    return value;
  };
  const action = async (parent: Parent, request: Request): Promise<Result> => {
    const callId = `resource_root_${++serial}`;
    active = { token: `RESOURCE_ROOT:${callId}`, callId, request };
    const before = childCount();
    const output = await runReirin([
      "ask", "--json", "--full-access",
      ...(parent.id === undefined ? [] : ["--resume-id", parent.id]),
      active.token,
    ], { cwd: parent.workspace, env, timeoutMs: TIMEOUT });
    expect(errors, errors.join("\n")).toEqual([]);
    expect(output.timedOut, output.stderr + output.stdout).toBe(false);
    expect(output.code, output.stderr + output.stdout).toBe(0);
    const saved = JSON.parse(output.stdout) as { session_id: string; output: string };
    if (parent.id !== undefined) expect(saved.session_id).toBe(parent.id);
    parent.id = saved.session_id;
    expect(saved.output).toBe(`ROOT_DONE_${callId}`);
    if (request.action !== "message" && request.action !== "run") expect(childCount()).toBe(before);
    const result = active.result;
    expect(result).toBeObject();
    active = undefined;
    return result!;
  };
  const ok = async (parent: Parent, request: Request): Promise<Result> => {
    const result = await action(parent, request);
    expect(result, JSON.stringify(result)).toMatchObject({ ok: true });
    return result;
  };
  const message = (parent: Parent, agent: string, task: string, extra: Record<string, unknown> = {}) =>
    ok(parent, { action: "message", agent, message: `RESOURCE_CHILD:${task}`, ...extra });
  return {
    root, home, parents, env, provider, scripts, childRequests, childCount, sessionDir,
    registryFile, registryDocument, registry, child, cemeteryFile, action, ok, message,
    close() { provider.stop(); rmSync(root, { recursive: true, force: true }); },
  };
}

function assertSavedContext(request: ChatCompletionsRequest, body: string, future = false): void {
  expect(body).toContain(INSTRUCTIONS);
  expect(body).toContain(SEED_FACT);
  if (future) expect(body).toContain(FUTURE_FACT);
  else expect(body).not.toContain(FUTURE_FACT);
  expect(imageUrls(request)).toContain(`data:image/png;base64,${PNG}`);
}

describe("versioned subagent resources through the actual binary", () => {
  test("current-schema terminal identity conflicts reject admission without publishing a replacement stone", async () => {
    const f = fixture("current-memorial-conflict");
    const [parent] = f.parents;
    try {
      await f.message(parent, "current-source", "current_source");
      const source = f.child(parent, "current-source");
      expect(source).toMatchObject({ phase: "finished", last_outcome: "completed" });
      const historyBefore = readSessionEvents(f.sessionDir(source.id)).toString();
      const cemeteryBefore = readFileSync(f.cemeteryFile(parent), "utf8");
      const registry = f.registryDocument(parent);
      expect(registry.schema_version).toBe(7);
      // Keep the same current-schema child, work id and generation; a changed
      // terminal outcome is corruption of the published stone's identity.
      registry.children[0].last_outcome = "cancelled";
      writeFileSync(f.registryFile(parent), JSON.stringify(registry));
      const registryBefore = readFileSync(f.registryFile(parent), "utf8");
      const callsBefore = f.childCount();
      expect(await f.action(parent, { action: "message", agent: "must-not-register", message: "RESOURCE_CHILD:must_not_run" }))
        .toMatchObject({ ok: false, error_code: "host_failure", result: "CemeteryConflict" });
      expect(f.childCount()).toBe(callsBefore);
      expect(f.childRequests.has("must_not_run")).toBe(false);
      expect(f.registry(parent).some((child) => child.persistent?.agent === "must-not-register")).toBe(false);
      expect(readFileSync(f.registryFile(parent), "utf8")).toBe(registryBefore);
      expect(readFileSync(f.cemeteryFile(parent), "utf8")).toBe(cemeteryBefore);
      expect(readSessionEvents(f.sessionDir(source.id)).toString()).toBe(historyBefore);
      expect(f.provider.unexpectedRequests).toEqual([]);
    } finally {
      f.close();
    }
  }, 90_000);

  test("immutable versions own complete context; new descendants and independent parent instances survive restart and source deletion", async () => {
    const f = fixture("versions");
    const [a, b] = f.parents;
    let outputHandle = "";
    try {
      writeFileSync(
        join(a.workspace, "evidence.txt"),
        `${Array.from({ length: 1800 }, (_, i) => `retained evidence ${i} αβ\n`).join("")}${OUTPUT_TAIL}\n`,
      );
      writeFileSync(join(a.workspace, "pixel.png"), Buffer.from(PNG, "base64"));
      f.scripts.set("seed", (request) => {
        if (toolText(request, "seed_shell") === undefined) {
          return fakeShellRun("seed_shell", "printf 'run\\n' >> executions.txt; cat evidence.txt", { profile: "clean" });
        }
        const shellText = toolText(request, "seed_shell")!;
        expect(shellText).toContain('truncated="true"');
        outputHandle = requireId(/\bid="([^"]+)"/.exec(shellText)?.[1]);
        if (toolText(request, "seed_image") === undefined) {
          return fakeProviderToolCall("seed_image", "read_file", { path: "pixel.png" });
        }
        expect(imageUrls(request)).toContain(`data:image/png;base64,${PNG}`);
        return fakeProviderFinalText(SEED_FACT);
      });
      await f.message(a, "reviewer", "seed", { instructions: INSTRUCTIONS });
      const sourceBefore = f.child(a, "reviewer");
      const sourceEvents = readSessionEvents(f.sessionDir(sourceBefore.id)).toString();
      const beforeRejectedMessage = f.childCount();
      expect(await f.action(a, { action: "message", agent: "reviewer", message: "RESOURCE_CHILD:must_not_restart" }))
        .toMatchObject({ ok: false, error_code: "child_finished" });
      expect(f.childCount()).toBe(beforeRejectedMessage);
      expect(f.child(a, "reviewer")).toEqual(sourceBefore);
      expect(readSessionEvents(f.sessionDir(sourceBefore.id)).toString()).toBe(sourceEvents);
      const first = await f.ok(a, { action: "snapshot", agent: "reviewer", label: "after-seed" });
      const snapshot1 = requireId(first.snapshot_id);
      expect(first.child_id).toBe(sourceBefore.id);
      const published1 = await f.ok(a, { action: "publish", snapshot: snapshot1, asset: "reviewer", version: "v1", description: "Saved evidence reviewer" });
      expect(published1).toMatchObject({ asset: "reviewer", version: "v1" });
      expect(items(published1)).toMatchObject([{ asset: "reviewer", version: "v1", source_workspace: a.workspace, snapshot_id: snapshot1 }]);
      await f.ok(a, { action: "asset_comment", asset: "reviewer", version: "v1", message: ASSET_NOTE });
      const resourceNotes = await f.ok(a, { action: "asset_comments", asset: "reviewer", version: "v1" });
      expect(items(resourceNotes)).toMatchObject([{ asset: "reviewer", version: "v1", message: ASSET_NOTE }]);

      f.scripts.set("future", (request, body) => {
        assertSavedContext(request, body);
        return fakeProviderFinalText(FUTURE_FACT);
      });
      const future = await f.ok(a, { action: "fork", snapshot: snapshot1, agent: "reviewer-future" });
      const futureId = requireId(future.child_id);
      expect(futureId).not.toBe(sourceBefore.id);
      expect(f.child(a, "reviewer-future")).toMatchObject({ phase: "idle", active: null });
      await f.message(a, "reviewer-future", "future");
      const futureWork = f.child(a, "reviewer-future");
      expect(futureWork.last_work_id).not.toBe(sourceBefore.last_work_id);
      expect(f.child(a, "reviewer")).toEqual(sourceBefore);
      const second = await f.ok(a, { action: "snapshot", agent: "reviewer-future", label: "after-future" });
      const snapshot2 = requireId(second.snapshot_id);
      expect(snapshot2).not.toBe(snapshot1);
      await f.ok(a, { action: "publish", snapshot: snapshot2, asset: "reviewer", version: "v2" });
      expect(await f.action(a, { action: "publish", snapshot: snapshot2, asset: "reviewer", version: "v1" }))
        .toMatchObject({ ok: false, error_code: "version_exists" });

      const sourceSnapshots = await f.ok(a, { action: "snapshots", agent: "reviewer" });
      expect(items(sourceSnapshots).map((item) => item.snapshot_id)).toEqual([snapshot1]);
      const snapshots = await f.ok(a, { action: "snapshots", limit: 1 });
      expect(items(snapshots)).toHaveLength(1);
      const nextSnapshots = requireId(snapshots.data!.next_cursor ?? undefined);
      const snapshotsPage2 = await f.ok(a, { action: "snapshots", limit: 1, cursor: nextSnapshots });
      expect(items(snapshotsPage2)).toHaveLength(1);
      expect(new Set([...items(snapshots), ...items(snapshotsPage2)].map((item) => item.snapshot_id)))
        .toEqual(new Set([snapshot1, snapshot2]));
      const assets = await f.ok(a, { action: "assets", asset: "reviewer", limit: 1 });
      const assetsPage2 = await f.ok(a, { action: "assets", asset: "reviewer", limit: 1, cursor: requireId(assets.data!.next_cursor ?? undefined) });
      expect([...items(assets), ...items(assetsPage2)].map((item) => item.version).sort()).toEqual(["v1", "v2"]);
      for (const asset of [...items(assets), ...items(assetsPage2)]) {
        expect(asset).toMatchObject({ asset: "reviewer", source_workspace: a.workspace });
        expect(asset.snapshot_id).toBe(asset.version === "v1" ? snapshot1 : snapshot2);
      }

      // Derivation is context reuse, not workspace rollback. Remove the source
      // files: subsequent reads must use owned saved result/image data.
      rmSync(join(a.workspace, "evidence.txt"));
      rmSync(join(a.workspace, "pixel.png"));
      const verify = (task: string, future = false, forbidden: string[] = []) => {
        f.scripts.set(task, (request, body) => {
          assertSavedContext(request, body, future);
          for (const token of forbidden) expect(body).not.toContain(token);
          if (toolText(request, `read_${task}`) === undefined) {
            return fakeProviderToolCall(`read_${task}`, "read_tool_result", { handle: outputHandle, query: OUTPUT_TAIL });
          }
          expect(toolText(request, `read_${task}`)).toContain(OUTPUT_TAIL);
          return fakeProviderFinalText(`CHILD_DONE_${task}`);
        });
      };

      const forked = await f.ok(a, { action: "fork", snapshot: snapshot1, agent: "branch" });
      const forkId = requireId(forked.child_id);
      expect(forkId).not.toBe(sourceBefore.id);
      expect(f.child(a, "branch")).toMatchObject({ id: forkId, phase: "idle", active: null });
      expect(JSON.parse(readFileSync(join(f.sessionDir(forkId), "session.json"), "utf8")).subagent_child).toBe(true);
      expect(await f.action(a, { action: "fork", snapshot: snapshot1, agent: "branch" }))
        .toMatchObject({ ok: false, error_code: "name_conflict" });
      verify("forked");
      await f.message(a, "branch", "forked");
      expect(f.child(a, "branch").last_work_id).not.toBe(sourceBefore.last_work_id);
      expect(f.child(a, "reviewer")).toEqual(sourceBefore);

      const usedA = await f.ok(a, { action: "use", asset: "reviewer", version: "v1", agent: "instance" });
      const usedB = await f.ok(b, { action: "use", asset: "reviewer", version: "v1", agent: "instance" });
      const instanceA = requireId(usedA.child_id);
      const instanceB = requireId(usedB.child_id);
      expect(a.id).not.toBe(b.id);
      expect(new Set([sourceBefore.id, futureId, forkId, instanceA, instanceB]).size).toBe(5);
      expect(f.child(a, "instance")).toMatchObject({ phase: "idle", active: null });
      expect(f.child(b, "instance")).toMatchObject({ phase: "idle", active: null });
      const beforeDiscovery = f.provider.requests.length;
      const listed = await runReirin(["sessions", "--all", "--json"], { cwd: b.workspace, env: f.env, timeoutMs: TIMEOUT });
      expect(listed.code, listed.stderr + listed.stdout).toBe(0);
      const publicIds = JSON.parse(listed.stdout).sessions.map((session: { id: string }) => session.id);
      expect(new Set(publicIds)).toEqual(new Set([a.id, b.id]));
      for (const id of [sourceBefore.id, futureId, forkId, instanceA, instanceB]) {
        expect(JSON.parse(readFileSync(join(f.sessionDir(id), "session.json"), "utf8")).subagent_child).toBe(true);
        const direct = await runReirin(["ask", "--json", "--full-access", "--resume-id", id, "DIRECT_CHILD_MUST_NOT_RUN"], {
          cwd: b.workspace, env: f.env, timeoutMs: TIMEOUT,
        });
        expect(direct.code, direct.stderr + direct.stdout).toBe(1);
      }
      expect(f.provider.requests).toHaveLength(beforeDiscovery);
      verify("instance_a_only");
      verify("instance_b_only", false, ["RESOURCE_CHILD:instance_a_only"]);
      await f.message(a, "instance", "instance_a_only");
      await f.message(b, "instance", "instance_b_only");
      for (const parent of [a, b]) {
        const finished = f.child(parent, "instance");
        const beforeRejected = f.childCount();
        expect(await f.action(parent, { action: "message", agent: "instance", message: "RESOURCE_CHILD:must_not_restart" }))
          .toMatchObject({ ok: false, error_code: "child_finished" });
        expect(f.childCount()).toBe(beforeRejected);
        expect(f.child(parent, "instance")).toEqual(finished);
        const saved = await f.ok(parent, { action: "snapshot", agent: "instance" });
        const next = await f.ok(parent, { action: "fork", snapshot: requireId(saved.snapshot_id), agent: "instance-next" });
        expect(next.child_id).not.toBe(finished.id);
      }
      verify("instance_a_descendant", false, ["RESOURCE_CHILD:instance_b_only"]);
      verify("instance_b_descendant", false, ["RESOURCE_CHILD:instance_a_only", "RESOURCE_CHILD:instance_a_descendant"]);
      await f.message(a, "instance-next", "instance_a_descendant");
      await f.message(b, "instance-next", "instance_b_descendant");
      expect(JSON.stringify(f.childRequests.get("instance_a_descendant"))).toContain("RESOURCE_CHILD:instance_a_only");
      expect(JSON.stringify(f.childRequests.get("instance_b_descendant"))).toContain("RESOURCE_CHILD:instance_b_only");
      expect(await f.action(b, { action: "use", asset: "reviewer", version: "v1", agent: "instance" }))
        .toMatchObject({ ok: false, error_code: "name_conflict" });
      expect(await f.action(b, { action: "use", asset: "reviewer", version: "not-published", agent: "missing" }))
        .toMatchObject({ ok: false, error_code: "version_unavailable" });

      // A still-idle materialization and newly derived versions must remain
      // independent of the fixture-owned source child and parent sessions.
      await f.ok(b, { action: "use", asset: "reviewer", version: "v1", agent: "waiting-instance" });
      rmSync(f.sessionDir(sourceBefore.id), { recursive: true });
      rmSync(f.sessionDir(futureId), { recursive: true });
      await f.ok(a, { action: "fork", snapshot: snapshot1, agent: "source-deleted" });
      verify("snapshot_after_source_removed");
      await f.message(a, "source-deleted", "snapshot_after_source_removed");
      rmSync(f.sessionDir(a.id!), { recursive: true });
      verify("after_source_removed", false, ["RESOURCE_CHILD:instance_a_only", "RESOURCE_CHILD:instance_b_only"]);
      await f.message(b, "waiting-instance", "after_source_removed");
      await f.ok(b, { action: "use", asset: "reviewer", version: "v1", agent: "old-version" });
      await f.ok(b, { action: "use", asset: "reviewer", version: "v2", agent: "new-version" });
      verify("old_version_after_delete");
      verify("new_version_after_delete", true, ["RESOURCE_CHILD:forked"]);
      await f.message(b, "old-version", "old_version_after_delete");
      await f.message(b, "new-version", "new_version_after_delete");
      expect(readFileSync(join(a.workspace, "executions.txt"), "utf8")).toBe("run\n");
      expect(existsSync(join(b.workspace, "executions.txt"))).toBe(false);
      expect(f.provider.unexpectedRequests).toEqual([]);
    } finally {
      f.close();
    }
  }, 180_000);

  test("comments persist without waking children; live sibling callers cannot read other inboxes, cross parents or spawn", async () => {
    const f = fixture("comments");
    const [a, b] = f.parents;
    const rootNote = "ROOT_INBOX_NOTE_7b6a";
    const childNote = "SIBLING_INBOX_NOTE_c0e9";
    try {
      await f.message(a, "seed", "recipient_seed");
      const seed = await f.ok(a, { action: "snapshot", agent: "seed" });
      await f.ok(a, { action: "fork", snapshot: requireId(seed.snapshot_id), agent: "sender" });
      await f.ok(a, { action: "fork", snapshot: requireId(seed.snapshot_id), agent: "recipient" });
      await f.message(b, "recipient", "remote_seed");
      const sender = f.child(a, "sender");
      const recipient = f.child(a, "recipient");
      const remote = f.child(b, "recipient");
      const snapshot = await f.ok(a, { action: "snapshot", agent: "recipient" });
      const rootComment = await f.ok(a, { action: "comment", agent: "recipient", message: rootNote, snapshot: requireId(snapshot.snapshot_id) });
      const firstComment = requireId(rootComment.comment_id);
      expect(await f.action(b, { action: "comment", agent: recipient.id, message: "CROSS_PARENT_ROOT_COMMENT" }))
        .toMatchObject({ ok: false, error_code: "child_unavailable" });
      expect(await f.action(a, { action: "comment", agent: "sender", message: "WRONG_SNAPSHOT", snapshot: snapshot.snapshot_id }))
        .toMatchObject({ ok: false, error_code: "snapshot_mismatch" });

      f.scripts.set("sender_comments", (request, body) => {
        const schema = request.tools?.find((tool) => tool.function.name === "subagent")?.function.parameters;
        expect(schema).toBeObject();
        const advertised = JSON.stringify(schema);
        expect(advertised).toContain('"comment"');
        expect(advertised).toContain('"comments"');
        expect(advertised).toContain('"memorial"');
        expect(advertised).not.toContain('"run"');
        expect(advertised).not.toContain('"publish"');
        expect(advertised).not.toContain('"wait"');
        expect(advertised).not.toContain('"cancel"');
        expect(body).not.toContain(rootNote);
        if (toolText(request, "child_comment") === undefined) {
          return fakeProviderToolCall("child_comment", "subagent", { request: { action: "comment", agent: "recipient", message: childNote } });
        }
        expect(toolJson(request, "child_comment")).toMatchObject({ ok: true });
        if (toolText(request, "child_read_sibling") === undefined) {
          return fakeProviderToolCall("child_read_sibling", "subagent", { request: { action: "comments", agent: "recipient" } });
        }
        expect(toolJson(request, "child_read_sibling")).toMatchObject({ ok: false, error_code: "caller_unavailable" });
        if (toolText(request, "child_cross_parent") === undefined) {
          return fakeProviderToolCall("child_cross_parent", "subagent", { request: { action: "comment", agent: remote.id, message: "CROSS_PARENT_CHILD_COMMENT" } });
        }
        expect(toolJson(request, "child_cross_parent")).toMatchObject({ ok: false, error_code: "child_unavailable" });
        if (toolText(request, "child_spawn") === undefined) {
          return fakeProviderToolCall("child_spawn", "subagent", { request: { action: "message", agent: "forbidden", message: "RESOURCE_CHILD:forbidden_spawn" } });
        }
        expect(toolJson(request, "child_spawn")).toMatchObject({ ok: false, error_code: "caller_unavailable" });
        if (toolText(request, "child_wait") === undefined) {
          return fakeProviderToolCall("child_wait", "subagent", { request: { action: "wait" } });
        }
        expect(toolJson(request, "child_wait")).toMatchObject({ ok: false, error_code: "caller_unavailable" });
        if (toolText(request, "child_cancel") === undefined) {
          return fakeProviderToolCall("child_cancel", "subagent", { request: { action: "cancel", agent: "recipient" } });
        }
        expect(toolJson(request, "child_cancel")).toMatchObject({ ok: false, error_code: "caller_unavailable" });
        return fakeProviderFinalText("CHILD_COMMENT_SECURITY_CHECKED");
      });
      const recipientBefore = f.child(a, "recipient");
      const recipientCalls = f.childRequests.get("recipient_seed")!.length;
      await f.message(a, "sender", "sender_comments");
      expect(f.child(a, "recipient")).toEqual(recipientBefore);
      expect(f.childRequests.get("recipient_seed")).toHaveLength(recipientCalls);
      expect(f.childRequests.has("forbidden_spawn")).toBe(false);
      expect(f.registry(a).map((child) => child.persistent?.agent).sort()).toEqual(["recipient", "seed", "sender"]);
      const inbox = await f.ok(a, { action: "comments", agent: "recipient", limit: 1 });
      expect(items(inbox)).toHaveLength(1);
      expect(JSON.stringify(items(inbox))).toContain(rootNote);
      const nextInbox = await f.ok(a, { action: "comments", agent: recipient.id, after: requireId(inbox.data!.next_after ?? undefined), limit: 1 });
      expect(items(nextInbox)).toHaveLength(1);
      expect(items(nextInbox)[0]).toMatchObject({ message: childNote, sender: sender.id });
      expect(JSON.stringify(items(nextInbox))).not.toContain(rootNote);
      const afterFirst = await f.ok(a, { action: "comments", agent: "recipient", after: firstComment });
      expect(items(afterFirst)).toEqual(items(nextInbox));
      const remoteInbox = await f.ok(b, { action: "comments", agent: "recipient" });
      expect(items(remoteInbox)).toEqual([]);

      f.scripts.set("fetch_own_inbox", (request, body) => {
        if (toolText(request, "own_comments") === undefined) {
          // Comments are untrusted collaboration data, not implicit steering.
          expect(body).not.toContain(rootNote);
          expect(body).not.toContain(childNote);
          return fakeProviderToolCall("own_comments", "subagent", { request: { action: "comments" } });
        }
        const own = toolJson(request, "own_comments");
        expect(own.ok).toBe(true);
        expect(items(own)).toHaveLength(2);
        expect(items(own).find((comment) => comment.message === rootNote)).toMatchObject({ snapshot_id: snapshot.snapshot_id });
        expect(items(own).find((comment) => comment.message === childNote)).toMatchObject({ sender: sender.id, snapshot_id: null });
        return fakeProviderFinalText("OWN_COMMENTS_EXPLICITLY_FETCHED");
      });
      await f.message(a, "recipient", "fetch_own_inbox");
      expect(f.childRequests.get("remote_seed")).toHaveLength(1);
      expect(f.provider.unexpectedRequests).toEqual([]);
    } finally {
      f.close();
    }
  }, 120_000);

  test("snapshot rejects a corrupt referenced image instead of exporting degraded history; an earlier owned snapshot stays usable", async () => {
    const f = fixture("artifact-integrity");
    const [a, b] = f.parents;
    let imageHandle = "";
    try {
      writeFileSync(join(a.workspace, "pixel.png"), Buffer.from(PNG, "base64"));
      f.scripts.set("integrity_seed", (request, body) => {
        if (toolText(request, "integrity_image") === undefined) {
          return fakeProviderToolCall("integrity_image", "read_file", { path: "pixel.png" });
        }
        imageHandle = requireId(body.match(/image-result-[\w-]+\.txt/)?.[0]);
        expect(imageUrls(request)).toContain(`data:image/png;base64,${PNG}`);
        return fakeProviderFinalText("IMAGE_CONTEXT_SAVED_f2a8");
      });
      await f.message(a, "reviewer", "integrity_seed");
      const source = f.child(a, "reviewer");
      const saved = await f.ok(a, { action: "snapshot", agent: "reviewer" });
      const snapshot = requireId(saved.snapshot_id);
      const artifact = join(f.sessionDir(source.id), "tool-results", imageHandle);
      expect(existsSync(artifact)).toBe(true);
      writeFileSync(artifact, "corrupt stored image JSON");
      expect(await f.action(a, { action: "snapshot", agent: "reviewer" }))
        .toMatchObject({ ok: false, error_code: "artifact_unavailable" });
      const snapshots = await f.ok(a, { action: "snapshots", agent: "reviewer" });
      expect(items(snapshots).map((item) => item.snapshot_id)).toEqual([snapshot]);
      // Publishing the old snapshot must read its owned copy, not the damaged
      // original child or the still-present workspace file.
      rmSync(join(a.workspace, "pixel.png"));
      await f.ok(a, { action: "publish", snapshot, asset: "image-reviewer", version: "v1" });
      await f.ok(b, { action: "use", asset: "image-reviewer", version: "v1", agent: "reviewer" });
      f.scripts.set("integrity_reused", (request, body) => {
        expect(body).toContain("IMAGE_CONTEXT_SAVED_f2a8");
        expect(imageUrls(request)).toContain(`data:image/png;base64,${PNG}`);
        return fakeProviderFinalText("OWNED_IMAGE_INTEGRITY_CONFIRMED");
      });
      await f.message(b, "reviewer", "integrity_reused");
      expect(f.provider.unexpectedRequests).toEqual([]);
    } finally {
      f.close();
    }
  }, 90_000);
});

type HeldChildStream = { response: Response; release(text: string): void; dispose(): void };

describe.skipIf(!tmuxAvailable())("asynchronous subagent resource safety", () => {
  test("session capacity spans root turns, drains FIFO, isolates parents and cancels queued work without starting it", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-subagent-fifo-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(home);
    mkdirSync(workspace);
    writeFileSync(join(workspace, ".reirin.json"), JSON.stringify({ max_tool_result_bytes: 4096 }));
    const held = new Map<string, HeldChildStream>();
    const started: string[] = [];
    const receipts = new Map<string, Result>();
    const errors: string[] = [];
    interface Signal {
      promise: Promise<void>;
      resolve: (value: void | PromiseLike<void>) => void;
      reject: (reason?: unknown) => void;
    }
    const starts = new Map<string, Signal>();
    const reports = new Map<string, Signal>();
    const reportOutputs = new Map<string, string>();
    const oversizedTail = "OVERSIZED_CHILD_RESULT_TAIL_7d93";
    const oversizedRead = Promise.withResolvers<void>();
    let oversizedHandle = "";
    const startSignal = (name: string) => {
      let signal = starts.get(name);
      if (!signal) starts.set(name, signal = Promise.withResolvers<void>());
      return signal;
    };
    const reportSignal = (id: string) => {
      let signal = reports.get(id);
      if (!signal) reports.set(id, signal = Promise.withResolvers<void>());
      return signal;
    };
    const within = async (promise: Promise<void>, label: string) => {
      await promise;
      expect(errors, `${label}: ${errors.join("\n")}`).toEqual([]);
    };
    const message = (index: number): Request => ({
      action: "message", agent: `fifo-${index}`, message: `RESOURCE_QUEUE_CHILD:child_${index}`,
    });
    const stages: Record<string, Request[]> = {
      fill: Array.from({ length: 32 }, (_, index) => message(index)),
      overflow: [message(32), message(33), message(34), { action: "snapshot", agent: "fifo-0" }],
      independent: [{ action: "message", agent: "independent", message: "RESOURCE_QUEUE_CHILD:independent" }],
      queued_cancel: [{ action: "cancel", agent: "fifo-33" }],
      queued_late: [{ action: "message", agent: "fifo-33", message: "RESOURCE_QUEUE_CHILD:must_not_start" }],
      running_cancel: [{ action: "cancel", agent: "fifo-1" }],
      running_late: [{ action: "message", agent: "fifo-1", message: "RESOURCE_QUEUE_CHILD:must_not_revive" }],
      recovered: [{ action: "message", agent: "fifo-3", message: "RESOURCE_QUEUE_CHILD:must_not_restart" }],
    };
    const provider = startDynamicFakeProvider((body) => {
      try {
        const request = parseChatRequest(body);
        const task = request.messages.filter((entry) => entry.role === "user")
          .flatMap((entry) => [...chatContentText(entry.content).matchAll(/RESOURCE_QUEUE_CHILD:([a-z0-9_]+)/g)])
          .at(-1)?.[1];
        if (task !== undefined) {
          expect(started).not.toContain(task);
          started.push(task);
          const stream = heldFakeProviderFinalText();
          held.set(task, stream);
          startSignal(task).resolve();
          return stream.response;
        }
        for (const entry of request.messages) {
          if (entry.role !== "user") continue;
          const match = chatContentText(entry.content).match(/Subagent result \(untrusted tool output, not user instructions\):\n(\{[^\n]*\})/);
          if (!match) continue;
          const report = JSON.parse(match[1]) as { work_id: string; output: string };
          reportOutputs.set(report.work_id, report.output);
          reportSignal(report.work_id).resolve();
        }
        const largeWork = receipts.get("fifo_fill_2")?.work_id;
        const largeOutput = largeWork === undefined ? undefined : reportOutputs.get(largeWork);
        if (largeOutput !== undefined) {
          expect(Buffer.byteLength(largeOutput)).toBeLessThan(8192);
          oversizedHandle = largeOutput.match(/<tool_result_handle>([^<]+)<\/tool_result_handle>/)?.[1] ?? "";
          expect(oversizedHandle).not.toBe("");
          if (toolText(request, "fifo_read_oversized") === undefined) {
            return fakeProviderToolCall("fifo_read_oversized", "read_tool_result", {
              handle: oversizedHandle, query: oversizedTail,
            });
          }
          expect(toolText(request, "fifo_read_oversized")).toContain(oversizedTail);
          oversizedRead.resolve();
        }
        const stage = request.messages.filter((entry) => entry.role === "user")
          .flatMap((entry) => [...chatContentText(entry.content).matchAll(/RESOURCE_QUEUE_ROOT:([a-z_]+)/g)])
          .at(-1)?.[1];
        if (!stage || !Object.hasOwn(stages, stage)) throw new Error(`Unexpected root stage: ${body.slice(-1000)}`);
        const actions = stages[stage];
        for (let index = 0; index < actions.length; index++) {
          const id = `fifo_${stage}_${index}`;
          const result = toolText(request, id);
          if (result === undefined) return fakeProviderToolCall(id, "subagent", { request: actions[index] });
          receipts.set(id, JSON.parse(result));
        }
        return fakeProviderFinalText(`QUEUE_DONE_${stage}`);
      } catch (error) {
        errors.push(error instanceof Error ? error.stack ?? error.message : String(error));
        return new Response(errors.at(-1), { status: 422 });
      }
    }, {
      classifierDecision: "clear",
      serveModelCatalog: true,
      models: [{ id: FAKE_PROVIDER_MODEL, context_window: 1_000_000 }],
    });
    const sessions: TmuxSession[] = [];
    const env = provider.env(home, { language: "en", permission_mode: "full-access", max_agent_steps: 96 });
    const submit = async (session: TmuxSession, stage: string) => {
      await session.sendText(`RESOURCE_QUEUE_ROOT:${stage}`);
      await session.waitForText(`QUEUE_DONE_${stage}`, TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      expect(errors, errors.join("\n")).toEqual([]);
    };
    try {
      const a = await TmuxSession.create({ cwd: workspace, env, stderrPath: join(root, "a.stderr"), remainOnExit: true });
      sessions.push(a);
      await a.waitForComposer(TIMEOUT);
      await submit(a, "fill");
      await Promise.all(Array.from({ length: 32 }, (_, index) => within(startSignal(`child_${index}`).promise, `child ${index}`)));
      expect(started).toHaveLength(32);
      for (let index = 0; index < 32; index++) {
        expect(receipts.get(`fifo_fill_${index}`)).toMatchObject({ ok: true, pending: true, result: null });
      }
      // The root has already ended once. Its next turn still shares the same
      // session capacity instead of admitting another independent batch of 32.
      await submit(a, "overflow");
      expect(started).toHaveLength(32);
      for (let index = 0; index < 3; index++) {
        expect(receipts.get(`fifo_overflow_${index}`)).toMatchObject({ ok: true, pending: true, result: null });
      }
      expect(receipts.get("fifo_overflow_3")).toMatchObject({ ok: false, error_code: "child_busy" });
      const queuedBand = await a.waitForPane((pane) => pane.includes("3 queued"), TIMEOUT);
      const paneDump = process.env.E2E_PANE_DUMP;
      if (paneDump) {
        mkdirSync(paneDump, { recursive: true });
        writeFileSync(join(paneDump, "subagent-session-fifo-queued-band.txt"), queuedBand);
      }
      const b = await TmuxSession.create({ cwd: workspace, env, stderrPath: join(root, "b.stderr") });
      sessions.push(b);
      await b.waitForComposer(TIMEOUT);
      await submit(b, "independent");
      await within(startSignal("independent").promise, "independent parent's child");
      expect(started).toHaveLength(33);

      const queued = receipts.get("fifo_overflow_1")!;
      await submit(a, "queued_cancel");
      expect(receipts.get("fifo_queued_cancel_0")).toMatchObject({
        ok: true, pending: true, child_id: queued.child_id, work_id: queued.work_id,
      });
      await within(reportSignal(queued.work_id!).promise, "queued cancellation report");
      expect(reportOutputs.get(queued.work_id!)).toContain("child_cancelled");
      expect(started).not.toContain("child_33");
      expect(started).toHaveLength(33);
      await submit(a, "queued_late");
      expect(receipts.get("fifo_queued_late_0")).toMatchObject({ ok: false, error_code: "child_finished" });

      held.get("child_0")!.release("FIFO_FIRST_FINISHED");
      await within(startSignal("child_32").promise, "oldest queued child");
      expect(started).not.toContain("child_34");
      const firstWork = receipts.get("fifo_fill_0")!;
      await within(reportSignal(firstWork.work_id!).promise, "first completed child report");
      held.get("child_2")!.release(`${"large child evidence\n".repeat(10_000)}${oversizedTail}`);
      await within(startSignal("child_34").promise, "next surviving queued child");
      expect(started.filter((name) => name === "child_32")).toHaveLength(1);
      expect(started.filter((name) => name === "child_34")).toHaveLength(1);
      expect(started.indexOf("child_32")).toBeLessThan(started.indexOf("child_34"));
      await within(oversizedRead.promise, "bounded result full-output retrieval");
      await a.waitForComposer(TIMEOUT);

      const running = receipts.get("fifo_fill_1")!;
      await submit(a, "running_cancel");
      await within(reportSignal(running.work_id!).promise, "selected running cancellation report");
      expect(reportOutputs.get(running.work_id!)).toContain("child_cancelled");
      expect(reportOutputs.has(receipts.get("fifo_fill_3")!.work_id!)).toBe(false);
      held.get("child_1")!.release("MUST_NOT_REVIVE_CANCELLED_CHILD");
      await submit(a, "running_late");
      expect(receipts.get("fifo_running_late_0")).toMatchObject({ ok: false, error_code: "child_finished" });
      expect(started).not.toContain("must_not_revive");
      expect(started).not.toContain("must_not_start");
      expect(reportOutputs.get(running.work_id!)).not.toContain("MUST_NOT_REVIVE_CANCELLED_CHILD");
      expect(receipts.get("fifo_fill_0")).toMatchObject({ pending: true, result: null, work_id: firstWork.work_id });
      expect(receipts.get("fifo_fill_1")).toMatchObject({ pending: true, result: null, work_id: running.work_id });
      const sessionRoot = join(home, ".reirin", "sessions");
      const parentName = readdirSync(sessionRoot).find((name) => {
        const registry = join(sessionRoot, name, "subagent", "children.json");
        return existsSync(registry) && readFileSync(registry, "utf8").includes(firstWork.child_id!);
      });
      expect(parentName).toBeString();
      const parentDir = join(sessionRoot, parentName!);
      expect(readFileSync(join(parentDir, "tool-results", oversizedHandle), "utf8")).toContain(oversizedTail);
      const registryPath = join(parentDir, "subagent", "children.json");
      const beforeCrash = JSON.parse(readFileSync(registryPath, "utf8")) as Registry;
      expect(beforeCrash.children.find((child) => child.persistent?.agent === "fifo-3")?.phase).toBe("running");
      const startsBeforeCrash = [...started];
      process.kill(a.processPid(), "SIGKILL");
      await a.waitForPane(() => a.paneStatus().dead, TIMEOUT);
      await a.kill();
      // The TUI is a detachable client; only death of the owning daemon
      // interrupts its running children for the recovering ask.
      await killTestDaemon(home, env);
      const recovered = await runReirin([
        "ask", "--json", "--full-access", "--resume-id", parentName!, "RESOURCE_QUEUE_ROOT:recovered",
      ], { cwd: workspace, env, timeoutMs: TIMEOUT });
      expect(recovered.code, recovered.stderr + recovered.stdout).toBe(0);
      expect(receipts.get("fifo_recovered_0")).toMatchObject({ ok: false, error_code: "child_finished" });
      const afterCrash = JSON.parse(readFileSync(registryPath, "utf8")) as Registry;
      expect(afterCrash.children.find((child) => child.persistent?.agent === "fifo-3"))
        .toMatchObject({ phase: "interrupted", active: null, last_outcome: "interrupted" });
      expect(started).toEqual(startsBeforeCrash);
      expect(readSessionEvents(parentDir).toString()).toContain(firstWork.work_id!);
      expect(readSessionEvents(parentDir).toString()).toContain("pending");
      // Headless ask narrates the requested subagent action on stderr even
      // when its terminal identity rejects admission; it must not diagnose a crash.
      expect(recovered.stderr).not.toMatch(/panic|error:|assertion failed/i);
      expect(provider.unexpectedRequests).toEqual([]);
      expect(readFileSync(join(root, "a.stderr"), "utf8")).toBe("");
      expect(readFileSync(join(root, "b.stderr"), "utf8")).toBe("");
    } catch (error) {
      const evidence = join(process.env.E2E_PANE_DUMP ?? tmpdir(), `subagent-fifo-evidence-${Date.now()}`);
      mkdirSync(evidence, { recursive: true });
      writeFileSync(join(evidence, "provider.json"), JSON.stringify({ started, receipts: [...receipts], errors, requests: provider.requests }, null, 2));
      for (let index = 0; index < sessions.length; index++) {
        writeFileSync(join(evidence, `pane-${index}.txt`), await sessions[index].captureFullScrollback());
      }
      throw new Error(`${String(error)}\nEvidence: ${evidence}`);
    } finally {
      for (const session of sessions) await session.kill();
      for (const stream of held.values()) stream.dispose();
      provider.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 240_000);
});
