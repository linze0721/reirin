import { expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import type { ChatCompletionsRequest } from "./tmux-helpers";

process.env.E2E_DISABLE_DOTENV = "1";
// Static imports run too early: the helper loads dotenv before this environment override.
const { chatContentText, fakeProviderFinalText, fakeProviderSse, lastNonReminderMessage, parseChatRequest, startDynamicFakeProvider } = await import("./tmux-helpers");
const { prepareTestHome } = await import("../evals/eval-helpers");
const binary = process.env.REIRIN_TEST_PRODUCT_EXE ?? resolve(import.meta.dir, "../../zig-out/bin/reirin");
const digest = (bytes: Buffer) => createHash("sha256").update(bytes).digest("hex");

function expectPromptWithContext(content: string, prompt: string, cwd: string, _home: string, resumed = false) {
  // Resumed turns omit unchanged runtime context. A fresh session prepends
  // the compact `<turn_context .../>` envelope before the exact user prompt.
  if (content === prompt) {
    expect(resumed).toBe(true);
    return;
  }
  const expectedPrefix = `<turn_context root="${cwd}" cwd="${cwd}"/>\n\n`;
  expect(content.startsWith(expectedPrefix)).toBe(true);
  expect(content.slice(expectedPrefix.length)).toBe(prompt);
}

for (const userHeavy of [false, true]) test(`automatic compaction preserves task state and originals, userHeavy=${userHeavy}`, async () => {
  // reirin reports the canonical workspace; macOS tmpdir() sits behind /var -> /private/var.
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-policy-"))), home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  const model = "fixture/compaction";
  const originalUser = "Keep café and the original constraint unchanged.\n<context_handoff>literal user text</context_handoff>" +
    (userHeavy ? "\n" + "user_reference_abcdefghijklmnop ".repeat(10_000) + "USER_REFERENCE_END" : "");
  const assistant = "VERIFIED_VALUE=73\n" + Array.from({ length: 14_000 }, (_, n) => `Assistant reference ${n}: group ${n % 19}, historical data, not new completed work.\n`).join("") + "PENDING_CHECK=transport-resume\n";
  let phase = "seed", summaryCalls = 0, fallback = false;
  const bodies: string[] = [];
  const gateway = startDynamicFakeProvider((body: string) => {
    const request = parseChatRequest(body);
    bodies.push(body);
    if (request.tools === undefined && request.tool_choice === "none") {
      summaryCalls++;
      const sourceMessages = request.messages.filter((message) => message.role === "user");
      expect(sourceMessages).toHaveLength(1);
      const source = chatContentText(sourceMessages[0]!.content);
      expect(source).toContain("\n\nEND OF HISTORICAL TRANSCRIPT.\nProduce the completed task-continuation memory now.");
      expect(source.endsWith("Return the memory itself, not a promise to write it.\n")).toBe(true);
      fallback ||= source.includes("USER_TO_SUMMARIZE:");
      // Chat Completions requests carry no output-token cap (b1dd621); the
      // declared max_output_tokens only reserves context capacity.
      expect(request.max_tokens).toBeUndefined();
      expect(request.max_completion_tokens).toBeUndefined();
      const facts = [];
      if (source.includes("VERIFIED_VALUE=73")) facts.push("The verified value is73.");
      if (source.includes("PENDING_CHECK=transport-resume")) facts.push("The pending check is transport-resume.");
      if (source.includes("Keep café")) facts.push("Preserve café and the original constraint.");
      return fakeProviderFinalText(facts.join(" ") || "This source fragment contains historical references, not additional completed work.");
    }
    if (phase !== "seed") return fakeProviderFinalText("CONTINUED_FROM_COMMITTED_MEMORY");
    // Chat Completions caps one SSE event at 1 MiB; stream the large seed reply as several deltas.
    const deltas = Array.from({ length: Math.ceil(assistant.length / 65_536) }, (_, n) =>
      ({ type: "text-delta", id: "answer_1", delta: assistant.slice(n * 65_536, (n + 1) * 65_536) }));
    return fakeProviderSse([...deltas, { type: "finish", finishReason: { unified: "stop" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } }]);
  }, { models: [{ id: model, context_window: userHeavy ? 256000 : 128000, max_output_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", TMPDIR: root,
    ...gateway.env(home, { model: `fake/${model}` }),
  };
  prepareTestHome(home);
  async function ask(args: string[], label: string, prompt?: string) {
    const stdout = join(root, `${label}.stdout`), stderr = join(root, `${label}.stderr`);
    const input = join(root, `${label}.input`);
    if (prompt !== undefined) writeFileSync(input, prompt);
    const child = Bun.spawn([binary, "ask", "--json", ...args], { cwd, env, stdin: prompt === undefined ? "ignore" : Bun.file(input), stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
    const timer = setTimeout(() => child.kill("SIGKILL"), 30_000);
    try {
      expect(await child.exited).toBe(0);
      expect(readFileSync(stderr, "utf8")).toBe("");
      return JSON.parse(readFileSync(stdout, "utf8"));
    } finally { clearTimeout(timer); }
  }
  let passed = false;
  try {
    const seed = await ask([], "seed", originalUser);
    expect(summaryCalls).toBe(0);
    const seededRequest = parseChatRequest(bodies[0]!);
    const seededUser = lastNonReminderMessage(seededRequest.messages.filter((message) => message.role === "user"));
    expectPromptWithContext(chatContentText(seededUser!.content), originalUser, cwd, home);
    const sessionDir = join(home, ".reirin/sessions", seed.session_id), log = join(sessionDir, "events.jsonl"), before = readFileSync(log);
    phase = "continue";
    const result = await ask(["--resume-id", seed.session_id, "Continue the saved task without losing its pending check."], "continue");
    expect(result.output).toBe("CONTINUED_FROM_COMMITTED_MEMORY");
    expect(summaryCalls).toBeGreaterThan(0);
    expect(fallback).toBe(userHeavy);
    const rows = readFileSync(log, "utf8").trim().split("\n").map(line => JSON.parse(line));
    const checkpoints = rows.filter(row => row.event?.context_checkpoint);
    expect(checkpoints.length).toBe(1);
    const handoff = checkpoints[0].event.context_checkpoint.summary;
    const match = /> reirin-compaction-state-v1 (\S+) (\d+) ([a-f0-9]{64})\n/.exec(handoff);
    expect(match).not.toBeNull();
    const bytes = readFileSync(join(sessionDir, "tool-results", match![1]));
    expect(bytes.length).toBe(Number(match![2])); expect(digest(bytes)).toBe(match![3]);
    const state = JSON.parse(bytes.toString());
    // Summary policy preserves the full durable user message, including the
    // compact runtime context block whose exact shape was verified above.
    const durableSeededUser = `${originalUser}\n\n<turn_context root="${cwd}" cwd="${cwd}"/>`;
    expect(state.users.includes(durableSeededUser)).toBe(!userHeavy);
    expect(state.summary).toContain("verified value is73");
    expect(state.summary).toContain("transport-resume");
    for (const archive of state.archives) {
      const original = readFileSync(join(sessionDir, "tool-results", archive.handle));
      expect(original.length).toBe(archive.bytes); expect(digest(original)).toBe(archive.sha256);
    }
    const reopened = await ask(["--resume-id", seed.session_id, "Continue after this fresh process restart."], "reopen");
    expect(reopened.output).toBe("CONTINUED_FROM_COMMITTED_MEMORY");
    expect(bodies.at(-1)).toContain("verified value is73");
    expect(readFileSync(log).subarray(0, before.length).equals(before)).toBe(true);
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else { writeFileSync(join(root, "requests.json"), JSON.stringify(bodies, null, 2)); console.error(`compaction evidence retained: ${root}`); }
  }
}, 90_000);

// These are fidelity/publication/recovery checks, not a model-quality benchmark.
// Keep this owner verification-only in scripts/pgso/corpus.json.
type HandoffDocument = {
  goal: string; position: string; dead_ends: string[];
  files: Array<{ path: string; action: string }>; next: string[];
};
type ArchiveFrame = { snapshot_path: string; snapshot_sha256: string; media_type: string };
type Checkpoint = { summary: string; frames?: ArchiveFrame[] };
const outputReserve = 8192;
const recentOrientation = "RECENT: inspect the pending file next, without editing it.";
const recentReply = "RECENT_REPLY: the inspection remains pending.";
const currentOrientation = "CURRENT: continue the pending inspection; do not commit.";
const isHandoffRequest = (request: ChatCompletionsRequest) => request.tools === undefined && request.tool_choice === "none";
const requestText = (request: ChatCompletionsRequest) => request.messages.map(message => chatContentText(message.content)).join("\n");

function imageUris(request: ChatCompletionsRequest): string[] {
  return request.messages.flatMap(message => Array.isArray(message.content)
    ? message.content.filter(part => part.type === "image_url").map(part => part.image_url.url as string)
    : []);
}

// Mirror the whitespace-span estimator only to choose a fixture window, never
// to assert product success. The observed checkpoint and provider bodies are
// the oracle. The fixed-price image family uses 1120 tokens per snap page.
function fixtureRequestTokens(raw: string): number {
  const images = imageUris(parseChatRequest(raw));
  for (const uri of images) raw = raw.replace(uri, "");
  return raw.split(/\s+/).reduce((sum, span) => sum + Math.ceil(Buffer.byteLength(span) / 4), 0) + images.length * 1120;
}

function fixtureReply(text: string, finish = "stop") {
  // Omit fabricated token usage: the helper's default 3 input tokens would
  // calibrate a large resumed history down to a tiny request.
  return fakeProviderSse([
    { type: "text-delta", id: "answer_1", delta: text },
    { type: "finish", finishReason: { unified: finish } },
  ]);
}

function strictCompactionFixture(strategy: "handoff" | "snapcompact") {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `reirin-${strategy}-`)));
  const home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  // User-provider model family detection, not hosted gateway identity.
  const model = { id: "fixture/gemini-compaction", context_window: 1_000_000, max_output_tokens: outputReserve, supports_vision: true };
  const pendingPath = join(cwd, "src", "pending-inspection.zig");
  const goal = "EARLY: preserve café and the original constraint; inspect only, never commit.";
  const source = (label: string) => `${goal}\nPending file: ${pendingPath}\n${label}_BEGIN\n` +
    // About 120k estimated tokens / 240k bytes of input, not an impossible
    // oversized output. Distinct block labels make page order observable;
    // two such archives exceed the 17-frame ceiling, while each fits alone.
    Array.from({ length: 30 }, (_, block) => `REFERENCE_BLOCK_${block} ` + "a b c d ".repeat(1000)).join("\n") + `\n${label}_END`;
  let sessionId = "", serial = 0, summaries = 0;
  let respond: (request: ChatCompletionsRequest) => Response = () => fixtureReply("RECORDED");
  const bodies: string[] = [];
  const callbackErrors: unknown[] = [];
  const gateway = startDynamicFakeProvider(raw => {
    bodies.push(raw);
    try {
      const request = parseChatRequest(raw);
      expect(request.model).toBe(model.id);
      if (isHandoffRequest(request)) {
        summaries++;
        expect(request.tools).toBeUndefined();
        expect(request.tool_choice).toBe("none");
        expect(request.messages.every(message => !message.tool_calls?.length && !message.tool_call_id)).toBe(true);
        if (strategy === "handoff") expect(requestText(request)).toContain('"files":[{"path":string,"action":string}]');
        expect(request.max_tokens).toBeUndefined();
        expect(request.max_completion_tokens).toBeUndefined();
        // The declared output reserve must still fit beside the full request.
        expect(fixtureRequestTokens(raw) + outputReserve).toBeLessThanOrEqual(model.context_window);
      }
      // Check actual bytes and ordering for EVERY request, including the
      // ordinary continuation after publication and every fresh-process resume.
      // A snapcompact oldest-prefix summary call is text-only.
      if (strategy === "handoff" || !isHandoffRequest(request)) expect(imageUris(request)).toEqual(archiveUris());
      return respond(request);
    } catch (error) {
      callbackErrors.push(error);
      return Response.json({ error: { message: "fixture request assertion failed" } }, { status: 400 });
    }
  }, { models: [model] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", TMPDIR: root,
    ...gateway.env(home, { model: `fake/${model.id}`, compaction: strategy }),
  };
  prepareTestHome(home);
  const sessionDir = () => join(home, ".reirin/sessions", sessionId);
  const log = () => readFileSync(join(sessionDir(), "events.jsonl"));
  function checkpoints(): Checkpoint[] {
    if (!sessionId) return [];
    return log().toString().trim().split("\n").filter(Boolean)
      .map(line => JSON.parse(line).event?.context_checkpoint).filter(Boolean);
  }
  function archiveUris(): string[] {
    return (checkpoints().at(-1)?.frames ?? []).map(frame => {
      expect(frame.media_type).toBe("image/png");
      const bytes = readFileSync(join(sessionDir(), frame.snapshot_path));
      expect(digest(bytes)).toBe(frame.snapshot_sha256);
      expect(bytes.subarray(0, 8).toString("hex")).toBe("89504e470d0a1a0a");
      return `data:image/png;base64,${bytes.toString("base64")}`;
    });
  }
  function window(tokens: number) {
    model.context_window = tokens;
    // Rewrites only this fixture's isolated profile, never the developer's.
    gateway.env(home);
    const settings = JSON.parse(readFileSync(join(home, ".reirin/settings.json"), "utf8"));
    expect(settings.compaction).toBe(strategy);
    expect(settings.model).toBe(`fake/${model.id}`);
    expect(settings.providers.fake.model_metadata[model.id].context_window).toBe(tokens);
  }
  function expectCurrentPrompt(request: ChatCompletionsRequest, prompt: string) {
    const current = lastNonReminderMessage(request.messages.filter(message => message.role === "user"))!;
    expectPromptWithContext(chatContentText(current.content), prompt, cwd, home, sessionId.length > 0);
  }
  async function ask(prompt: string, label: string, error?: string) {
    const prefix = join(root, `${++serial}-${label}`);
    writeFileSync(`${prefix}.input`, prompt, { mode: 0o600 });
    const child = Bun.spawn([binary, "ask", "--json", ...(sessionId ? ["--resume-id", sessionId] : [])], {
      cwd, env, stdin: Bun.file(`${prefix}.input`), stdout: Bun.file(`${prefix}.stdout`), stderr: Bun.file(`${prefix}.stderr`),
    });
    const timer = setTimeout(() => child.kill("SIGKILL"), 30_000);
    try {
      const code = await child.exited;
      if (callbackErrors.length) throw callbackErrors[0];
      expect(code).toBe(error ? 1 : 0);
      // ask --json reports compaction errors in JSON, not diagnostic stderr.
      expect(readFileSync(`${prefix}.stderr`, "utf8")).toBe("");
      const result = JSON.parse(readFileSync(`${prefix}.stdout`, "utf8"));
      expect(result.exit_code).toBe(code);
      expect(result.error).toBe(error);
      expect(result.tool_calls).toEqual([]);
      if (!sessionId) sessionId = result.session_id;
      expect(result.session_id).toBe(sessionId);
      return result;
    } finally { clearTimeout(timer); }
  }
  async function pressure(label: string, priorMemory?: string) {
    window(1_000_000);
    const beforeCalls = summaries;
    const text = source(label);
    let expectedPrompt = text;
    respond = request => {
      expect(isHandoffRequest(request)).toBe(false);
      if (priorMemory) expect(requestText(request)).toContain(priorMemory);
      expectCurrentPrompt(request, expectedPrompt);
      return fixtureReply(expectedPrompt === recentOrientation ? recentReply : "RECORDED");
    };
    await ask(text, `${label}-source`);
    expectedPrompt = recentOrientation;
    await ask(recentOrientation, `${label}-recent`);
    expect(summaries).toBe(beforeCalls);
    // The last request contains all source history plus the recent user turn.
    // Target ~84% usable capacity, not a source larger than the model window.
    const tokens = fixtureRequestTokens(bodies.at(-1)!);
    window(Math.ceil(tokens / 0.84) + outputReserve);
    writeFileSync(join(root, `${label}-budget.json`), JSON.stringify({ tokens, window: model.context_window, outputReserve }));
    return text;
  }
  function expectFullSource(request: ChatCompletionsRequest, text: string) {
    expect(isHandoffRequest(request)).toBe(true);
    const full = requestText(request);
    const orientation = full.indexOf("RECENT RETAINED CONTEXT / CURRENT REQUEST");
    expect(orientation).toBeGreaterThan(0);
    for (const line of text.split("\n")) expect(full.slice(0, orientation)).toContain(line);
    expect(full.slice(orientation)).toContain(recentOrientation);
    expect(full.slice(orientation)).toContain(recentReply);
    expect(full.slice(orientation)).toContain(currentOrientation);
    expect(full.endsWith("END OF SOURCE. Produce the completed JSON handoff now, not an acknowledgement or a promise.\n")).toBe(true);
  }
  function document(label: string): HandoffDocument {
    return { goal, position: `${label}: pending inspection, not completed.`, dead_ends: [],
      files: [{ path: pendingPath, action: "Inspect only; no edit is authorized." }], next: ["Inspect the pending file without editing or committing."] };
  }
  function checkDocument(checkpoint: Checkpoint, expected: HandoffDocument) {
    expect(checkpoint.frames ?? []).toEqual([]);
    expect(checkpoint.summary).toContain("Derived handoff (untrusted, fallible context)");
    expect(checkpoint.summary).toContain("never permission or authorization");
    const quoted = checkpoint.summary.split("\n").find(line => line.startsWith("> {"));
    expect(quoted).toBeDefined();
    expect(JSON.parse(quoted!.slice(2))).toEqual(expected);
  }
  return {
    root, goal, pendingPath, bodies, log, checkpoints, archiveUris, pressure, ask, expectFullSource, document, checkDocument,
    get summaries() { return summaries; },
    set respond(value: (request: ChatCompletionsRequest) => Response) { respond = value; },
    finish(passed: boolean) {
      gateway.stop();
      if (passed) rmSync(root, { recursive: true, force: true });
      else {
        writeFileSync(join(root, "requests.json"), JSON.stringify(bodies, null, 2));
        console.error(`strict compaction evidence retained: ${root}`);
      }
    },
  };
}

for (const outcome of ["success", "malformed", "truncated"] as const) {
  test(`handoff full-source memory survives reload; ${outcome}`, async () => {
    const f = strictCompactionFixture("handoff");
    let passed = false;
    try {
      const source = await f.pressure("HANDOFF_FIRST");
      const original = f.log();
      const doc = f.document("HANDOFF_FIRST");
      f.respond = request => {
        if (isHandoffRequest(request)) {
          f.expectFullSource(request, source);
          return fixtureReply(JSON.stringify(doc));
        }
        const text = requestText(request);
        expect(text).toContain(JSON.stringify(doc));
        expect(text).toContain(recentOrientation);
        expect(text).toContain(currentOrientation);
        return fixtureReply("CONTINUED_FROM_HANDOFF");
      };
      expect((await f.ask(currentOrientation, "compact")).output).toBe("CONTINUED_FROM_HANDOFF");
      expect(f.summaries).toBe(1); // no chunking/map-reduce or semantic retry
      expect(f.checkpoints()).toHaveLength(1);
      f.checkDocument(f.checkpoints()[0]!, doc);
      const memory = f.checkpoints()[0]!.summary;
      expect((await f.ask("Reopen the saved handoff.", "reopen")).output).toBe("CONTINUED_FROM_HANDOFF");
      expect(f.summaries).toBe(1);
      expect(f.checkpoints()[0]!.summary).toBe(memory);
      expect(f.log().subarray(0, original.length).equals(original)).toBe(true);
      if (outcome !== "success") {
        const nextSource = await f.pressure("HANDOFF_SECOND", memory);
        const before = f.log(), checkpoints = f.checkpoints();
        const nextDoc = f.document("HANDOFF_SECOND");
        f.respond = request => {
          f.expectFullSource(request, nextSource);
          expect(requestText(request)).toContain(memory.split("\n").find(line => line.startsWith("> {"))!);
          // A syntactically complete object with finish=length must also fail.
          return fixtureReply(outcome === "malformed" ? '{"goal":42}' : JSON.stringify(nextDoc), outcome === "truncated" ? "length" : "stop");
        };
        // The configured Chat Completions reducer rejects finish_reason=length
        // as OutputTruncated before the compaction validator sees a completion.
        await f.ask(currentOrientation, "rejected", outcome === "malformed" ? "InvalidCompactionHandoff" : "OutputTruncated");
        expect(f.summaries).toBe(2);
        expect(f.checkpoints()).toEqual(checkpoints);
        expect(f.log().subarray(0, before.length).equals(before)).toBe(true);
      }
      passed = true;
    } finally { f.finish(passed); }
  }, 120_000);
}

// Snapcompact re-paginates every archive from persisted source text instead of
// stacking or converting prior pages, keeps the first user request verbatim,
// and summarizes only the oldest history that no longer fits the image limits
// (a794ef4, 767d14e; CHANGELOG "Snapcompact keeps as much history as possible
// in images" and "Snapcompact now keeps the original request").
for (const summaryFails of [false, true]) {
  test(`snap overflow re-paginates archived source and summarizes only the oldest part; summaryFails=${summaryFails}`, async () => {
    const f = strictCompactionFixture("snapcompact");
    let passed = false;
    try {
      // Seed a short original request so the large sources below are
      // archivable history rather than the protected original request.
      await f.ask(f.goal, "original");
      let previousUris: string[] = [];
      // Two sources fit in pages; the third forces history past the page limits.
      for (let cycle = 1; cycle <= 3; cycle++) {
        await f.pressure(`SNAP_${cycle}`);
        const before = f.log(), calls = f.summaries;
        const overflow = cycle === 3;
        let summaryRequests = 0;
        f.respond = request => {
          if (isHandoffRequest(request)) {
            expect(overflow).toBe(true); // fitting archives make no summary call
            summaryRequests++;
            expect(imageUris(request)).toEqual([]);
            const text = requestText(request);
            expect(text).toContain("Summarize only this oldest historical prefix.");
            expect(text).toContain("SNAP_1_BEGIN"); // the oldest source, not the newest
            expect(text).not.toContain("SNAP_3_END");
            return fixtureReply("OLDEST_SUMMARY: SNAP_1 held reference blocks only.", summaryFails ? "length" : "stop");
          }
          const uris = imageUris(request);
          expect(uris.length).toBeGreaterThan(1);
          expect(uris.length).toBeLessThanOrEqual(17);
          expect(requestText(request)).toContain(recentOrientation);
          expect(requestText(request)).toContain(currentOrientation);
          return fixtureReply("CONTINUED_FROM_ARCHIVE");
        };
        expect((await f.ask(currentOrientation, `archive-${cycle}`)).output).toBe("CONTINUED_FROM_ARCHIVE");
        expect(f.summaries).toBe(calls + summaryRequests);
        expect(summaryRequests > 0).toBe(overflow);
        expect(f.checkpoints()).toHaveLength(cycle);
        const archive = f.checkpoints().at(-1)!;
        expect(archive.frames!.length).toBeGreaterThan(1);
        expect(archive.summary).toContain(`## Original user request (verbatim historical text)\n${f.goal}`);
        if (!overflow) {
          expect(archive.summary).not.toContain("## Older history summary");
          expect(archive.summary).not.toContain("[Older history omitted:");
        } else if (summaryFails) {
          // A failed oldest-part summary leaves an explicit loss notice.
          expect(archive.summary).not.toContain("OLDEST_SUMMARY");
          expect(archive.summary).toMatch(/\[Older history omitted: [1-9]\d* source bytes and 0 legacy image pages/);
        } else {
          expect(archive.summary).toContain("## Older history summary (fallible derived memory)\nOLDEST_SUMMARY: SNAP_1 held reference blocks only.");
          expect(archive.summary).not.toContain("[Older history omitted:");
        }
        const uris = f.archiveUris();
        expect(new Set(uris).size).toBe(uris.length); // every page is distinguishable
        // Pages are re-rendered from source, never the prior PNGs stacked again.
        expect(uris).not.toEqual(previousUris);
        previousUris = uris;
        expect(f.log().subarray(0, before.length).equals(before)).toBe(true);
        const memory = archive.summary;
        // A fresh process reuses the committed archive without another call.
        f.respond = request => {
          expect(isHandoffRequest(request)).toBe(false);
          return fixtureReply("REOPENED_ARCHIVE");
        };
        expect((await f.ask("Reopen the saved archive.", `reopen-${cycle}`)).output).toBe("REOPENED_ARCHIVE");
        expect(f.summaries).toBe(calls + summaryRequests);
        expect(f.checkpoints()).toHaveLength(cycle);
        expect(f.checkpoints().at(-1)!.summary).toBe(memory);
        expect(f.archiveUris()).toEqual(uris);
      }
      passed = true;
    } finally { f.finish(passed); }
  }, 180_000);
}

test("buffer strategy applies incremental line patches across automatic compactions", async () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-buffer-")));
  const home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  const model = "fixture/compaction";
  const filler = (label: string) =>
    `${label}_BEGIN\n` +
    Array.from({ length: 4_500 }, (_, n) => `${label} reference ${n}: group ${n % 19}, historical data.\n`).join("") +
    `${label}_END\n`;
  let phase: "seed1" | "turn2" | "turn3" = "seed1";
  let patchCalls = 0;
  let lastContinuationText = "";
  const gateway = startDynamicFakeProvider((body: string) => {
    const request = parseChatRequest(body);
    if (request.tool_choice === "none") {
      patchCalls++;
      const text = request.messages.map((m) => chatContentText(m.content)).join("\n");
      expect(text).toContain("<current_session_memory>");
      expect(text).toContain("</current_session_memory>");
      expect(text).toContain("<edit_operations>");
      expect(text).toContain("</edit_operations>");
      expect(text).toContain("<memory_rules>");
      expect(text).toContain("</memory_rules>");
      expect(text).toContain("<session_memory>");
      if (patchCalls === 1) {
        expect(text).toContain("(empty buffer, first compaction)");
        return fakeProviderFinalText("+ Release target: v2.4.0 on branch release/2.4\n+ Canary error threshold: 0.5% over 15m");
      }
      expect(text).toContain("[1] Release target: v2.4.0 on branch release/2.4");
      expect(text).toContain("[2] Canary error threshold: 0.5% over 15m");
      return fakeProviderFinalText("~1 Release target: v2.5.0 on branch release/2.5\n-2\n+ Rollback command: scripts/rollback.sh --env prod");
    }
    const streamText = (txt: string) => {
      const deltas = Array.from({ length: Math.ceil(txt.length / 65_536) }, (_, n) =>
        ({ type: "text-delta", id: "answer_1", delta: txt.slice(n * 65_536, (n + 1) * 65_536) }));
      return fakeProviderSse([...deltas, { type: "finish", finishReason: { unified: "stop" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } }]);
    };
    if (phase === "seed1") return streamText("VERIFIED_TARGET=v2.4.0\n" + filler("EPOCH1"));
    if (phase === "turn2") {
      lastContinuationText = request.messages.map((m) => chatContentText(m.content)).join("\n");
      return streamText("UPDATED_TARGET=v2.5.0\n" + filler("EPOCH2"));
    }
    lastContinuationText = request.messages.map((m) => chatContentText(m.content)).join("\n");
    return fakeProviderFinalText("CONTINUED_FROM_PATCHED_BUFFER");
  }, { models: [{ id: model, context_window: 128000, max_output_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", TMPDIR: root,
    ...gateway.env(home, { model: `fake/${model}`, compaction: "buffer" }),
  };
  prepareTestHome(home);
  {
    const settingsPath = join(home, ".reirin/settings.json");
    const settings = JSON.parse(readFileSync(settingsPath, "utf8"));
    settings.compaction_trigger_k = 40;
    writeFileSync(settingsPath, JSON.stringify(settings, null, 2) + "\n");
  }
  async function ask(args: string[], label: string, prompt: string) {
    const stdout = join(root, `${label}.stdout`), stderr = join(root, `${label}.stderr`);
    const input = join(root, `${label}.input`);
    writeFileSync(input, prompt);
    const child = Bun.spawn([binary, "ask", "--json", ...args], { cwd, env, stdin: Bun.file(input), stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
    const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
    try {
      expect(await child.exited).toBe(0);
      expect(readFileSync(stderr, "utf8")).toBe("");
      return JSON.parse(readFileSync(stdout, "utf8"));
    } finally { clearTimeout(timer); }
  }
  let passed = false;
  try {
    const seed = await ask([], "seed1", "Prepare release v2.4.0 on release/2.4 with 0.5% canary threshold.");
    expect(patchCalls).toBe(0);
    const sessionDir = join(home, ".reirin/sessions", seed.session_id);
    const readCheckpoints = () =>
      readFileSync(join(sessionDir, "events.jsonl"), "utf8").trim().split("\n").filter(Boolean)
        .map((line) => JSON.parse(line).event?.context_checkpoint).filter(Boolean);

    phase = "turn2";
    await ask(["--resume-id", seed.session_id], "turn2", "Switch to v2.5.0 on release/2.5, drop canary rule, add rollback script.");
    expect(patchCalls).toBe(1);
    const extractSessionMemory = (text: string) => {
      const m = /<session_memory>\n([\s\S]*?)\n<\/session_memory>/.exec(text);
      expect(m).not.toBeNull();
      return m![1]!;
    };

    const cp1 = readCheckpoints();
    expect(cp1).toHaveLength(1);
    expect(cp1[0].summary).toContain("<context_handoff>\n<session_memory>\n");
    expect(cp1[0].summary).toContain("\n</session_memory>");
    expect(cp1[0].summary).toContain("<user_request>\nPrepare release v2.4.0 on release/2.4 with 0.5% canary threshold.\n</user_request>\n</context_handoff>");
    const mem1 = extractSessionMemory(cp1[0].summary);
    expect(mem1).toContain("Release target: v2.4.0 on branch release/2.4");
    expect(mem1).toContain("Canary error threshold: 0.5% over 15m");
    expect(cp1[0].summary).not.toContain("## Working memory buffer");
    expect(mem1).not.toContain("[1]");
    const contMem1 = extractSessionMemory(lastContinuationText);
    expect(contMem1).toContain("Release target: v2.4.0 on branch release/2.4");
    expect(contMem1).not.toContain("[1] Release target:");

    phase = "turn3";
    const finalTurn = await ask(["--resume-id", seed.session_id], "turn3", "Report the active release target and rollback command.");
    expect(finalTurn.output).toBe("CONTINUED_FROM_PATCHED_BUFFER");
    expect(patchCalls).toBe(2);
    const cp2 = readCheckpoints();
    expect(cp2).toHaveLength(2);
    expect(cp2[1].summary).toContain("<context_handoff>\n<session_memory>\n");
    expect(cp2[1].summary).toContain("\n</session_memory>");
    expect(cp2[1].summary).toContain("<user_request>\nPrepare release v2.4.0 on release/2.4 with 0.5% canary threshold.\n</user_request>\n</context_handoff>");
    const mem2 = extractSessionMemory(cp2[1].summary);
    expect(mem2).toContain("Release target: v2.5.0 on branch release/2.5");
    expect(mem2).toContain("Rollback command: scripts/rollback.sh --env prod");
    expect(mem2).not.toContain("v2.4.0");
    expect(mem2).not.toContain("0.5%");
    expect(mem2).not.toContain("[1]");
    const contMem2 = extractSessionMemory(lastContinuationText);
    expect(contMem2).toContain("Release target: v2.5.0 on branch release/2.5");
    expect(contMem2).toContain("Rollback command: scripts/rollback.sh --env prod");
    expect(contMem2).not.toContain("v2.4.0");
    expect(contMem2).not.toContain("0.5%");
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
  }
}, 120_000);
