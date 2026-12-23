import { describe, expect, test } from "bun:test";
import { matchesLog, readTelemetry } from "./telemetry-log";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  appendFileSync,
  chmodSync,
  existsSync,
  lstatSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  realpathSync,
  statSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN, runReirin } from "../evals/eval-helpers";
import {
  type FakeProvider,
  debugArgs,
  fakeProviderFinalText,
  fakeProviderToolCall,
  fakeShellRun,
  startFakeProvider,
  runningAsRoot,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;

function savedFileHashes(root: string): Record<string, string> {
  const hashes: Record<string, string> = {};
  function visit(directory: string, prefix = "") {
    for (const entry of readdirSync(directory, { withFileTypes: true })) {
      if (entry.name === "session.lock") continue;
      const relative = join(prefix, entry.name);
      if (entry.isDirectory()) visit(join(directory, entry.name), relative);
      else hashes[relative] = createHash("sha256")
        .update(readFileSync(join(directory, entry.name)))
        .digest("hex");
    }
  }
  visit(root);
  return hashes;
}

function createFixture(prefix: string) {
  const root = mkdtempSync(join(tmpdir(), prefix));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  return {
    root,
    home: realpathSync(home),
    workspace: realpathSync(workspace),
  };
}

async function createSavedSession(
  fixture: ReturnType<typeof createFixture>,
  gateway: FakeProvider,
): Promise<string> {
  const created = await runReirin(
    ["ask", "--json", "--auto", "Create the first saved turn."],
    {
      cwd: fixture.workspace,
      env: gateway.env(fixture.home),
      timeoutMs: TIMEOUT,
    },
  );
  expect(created.code).toBe(0);
  expect(created.stderr).toBe("");
  return JSON.parse(created.stdout).session_id;
}

async function continueSession(
  fixture: ReturnType<typeof createFixture>,
  gateway: FakeProvider,
  sessionId: string,
  latest = false,
) {
  return runReirin(
    [
      "ask",
      "--json",
      "--auto",
      ...(latest ? ["--resume", "last"] : ["--resume-id", sessionId]),
      "Continue after recovery.",
    ],
    {
      cwd: fixture.workspace,
      env: gateway.env(fixture.home),
      timeoutMs: TIMEOUT,
    },
  );
}

test("resume writes a replay cache and replays identically with it corrupt or missing", async () => {
  const fixture = createFixture("reirin-history-cache-");
  const gateway = startFakeProvider([
    fakeProviderFinalText("CACHE_BASELINE_TURN"),
    fakeProviderFinalText("CACHE_CONTINUED_TURN"),
    fakeProviderFinalText("CACHE_CORRUPTED_TURN"),
    fakeProviderFinalText("CACHE_REBUILT_TURN"),
  ]);
  try {
    const id = await createSavedSession(fixture, gateway);
    const sessionDir = join(fixture.home, ".reirin", "sessions", id);
    const cachePath = join(sessionDir, "history-cache.bin");

    // Fresh sessions keep the minimal footprint; the first writable resume
    // builds the cache.
    expect(existsSync(cachePath)).toBe(false);

    const continued = await continueSession(fixture, gateway, id);
    expect(continued.code).toBe(0);
    expect(continued.stderr).toBe("");
    expect(JSON.parse(continued.stdout).output).toBe("CACHE_CONTINUED_TURN");
    expect(gateway.requests[1]!.body).toContain("CACHE_BASELINE_TURN");
    expect(existsSync(cachePath)).toBe(true);
    const baselineSize = statSync(cachePath).size;
    expect(baselineSize).toBeGreaterThan(0);

    // Corrupt one cache payload byte: the next resume must stay correct via
    // the log fallback (prefix CRC rejection or full rebuild).
    const bytes = readFileSync(cachePath);
    bytes[bytes.byteLength - 4] = bytes[bytes.byteLength - 4]! ^ 0xff;
    writeFileSync(cachePath, bytes, { mode: 0o600 });
    const corrupted = await continueSession(fixture, gateway, id);
    expect(corrupted.code).toBe(0);
    expect(corrupted.stderr).toBe("");
    expect(JSON.parse(corrupted.stdout).output).toBe("CACHE_CORRUPTED_TURN");
    expect(gateway.requests[2]!.body).toContain("CACHE_CONTINUED_TURN");
    expect(existsSync(cachePath)).toBe(true);

    // A deleted cache is rebuilt by the next writable resume.
    rmSync(cachePath);
    const rebuilt = await continueSession(fixture, gateway, id);
    expect(rebuilt.code).toBe(0);
    expect(rebuilt.stderr).toBe("");
    expect(JSON.parse(rebuilt.stdout).output).toBe("CACHE_REBUILT_TURN");
    expect(gateway.requests[3]!.body).toContain("CACHE_CORRUPTED_TURN");
    expect(existsSync(cachePath)).toBe(true);
    expect(statSync(cachePath).size).toBeGreaterThan(baselineSize);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
});

test("resume keeps conversation history when accounting is damaged", async () => {
  const fixture = createFixture("reirin-accounting-resume-");
  const gateway = startFakeProvider([
    fakeProviderFinalText("ACCOUNTING_HISTORY_RETAINED"),
    fakeProviderFinalText("ACCOUNTING_RESUME_COMPLETED"),
  ]);
  try {
    const id = await createSavedSession(fixture, gateway);
    const dir = join(fixture.home, ".reirin", "sessions", id);
    const events = join(dir, "events.jsonl");
    const before = readFileSync(events);
    writeFileSync(join(dir, "usage-v2.json"), "{broken accounting", { mode: 0o600 });
    const resumed = await continueSession(fixture, gateway, id);
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).toBe("");
    expect(JSON.parse(resumed.stdout).session_id).toBe(id);
    expect(gateway.requests.at(-1)?.body).toContain("ACCOUNTING_HISTORY_RETAINED");
    expect(readFileSync(events).subarray(0, before.length).equals(before)).toBe(true);
    expect(JSON.parse(readFileSync(join(dir, "usage-v2.json"), "utf8")).snapshot.billing).toBe("incomplete");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("conversation language survives an ordinary saved turn and resume", async () => {
  const fixture = createFixture("reirin-language-resume-");
  const gateway = startFakeProvider([
    fakeProviderFinalText("こんにちは。"),
    fakeProviderFinalText("完了しました。"),
  ]);
  try {
    // Auto keeps following the conversation language; an explicit language would expect it on the emoji resume.
    const env = gateway.env(fixture.home);
    const seeded = await runReirin(["ask", "--json", "--language=auto", "こんにちは。日本語で返答してください。"], {
      cwd: fixture.workspace, env, timeoutMs: TIMEOUT,
    });
    expect(seeded.code).toBe(0);
    const id = JSON.parse(seeded.stdout).session_id;
    const metadata = join(fixture.home, ".reirin", "sessions", id, "session.json");
    expect(JSON.parse(readFileSync(metadata, "utf8")).conversation_language).toBe("ja");
    const resumed = await runReirin(["ask", "--json", "--language=auto", "--resume-id", id, "👍"], {
      cwd: fixture.workspace, env, timeoutMs: TIMEOUT,
    });
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).toBe("");
    expect(JSON.parse(readFileSync(metadata, "utf8")).conversation_language).toBe("ja");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

describe("session recovery", () => {
  test("unsupported accounting snapshot versions refuse recovery without changing the source", async () => {
    const fixture = createFixture("reirin-session-future-usage-");
    const gateway = startFakeProvider([fakeProviderFinalText("SAVED_ACCOUNTING_VERSION")]);
    try {
      const id = await createSavedSession(fixture, gateway);
      const sessions = join(fixture.home, ".reirin", "sessions");
      const source = join(sessions, id);
      const usagePath = join(source, "usage-v2.json");
      const usage = JSON.parse(readFileSync(usagePath, "utf8"));
      usage.snapshot.schema_version = 4;
      writeFileSync(usagePath, JSON.stringify(usage), { mode: 0o600 });
      const before = savedFileHashes(source);
      const sessionNames = readdirSync(sessions).sort();
      const result = await runReirin(["session", "recover", id, "--json"], {
        cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
      });
      expect(result.code).toBe(1);
      expect(result.stdout + result.stderr).toContain("UnsupportedUsageSidecar");
      expect(savedFileHashes(source)).toEqual(before);
      expect(readdirSync(sessions).sort()).toEqual(sessionNames);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  for (const damagedTail of [false, true]) {
    test(`corrupt accounting recovers a source-preserving copy, damaged tail=${damagedTail}`, async () => {
      const fixture = createFixture("reirin-session-usage-copy-");
      const gateway = startFakeProvider([
        fakeProviderFinalText("ACCOUNTING_RECOVERY_SAVED"),
        fakeProviderFinalText("ACCOUNTING_RECOVERY_CONTINUED"),
      ]);
      try {
        const id = await createSavedSession(fixture, gateway);
        const source = join(fixture.home, ".reirin", "sessions", id);
        const committed = readFileSync(join(source, "events.jsonl"));
        writeFileSync(join(source, "usage-v2.json"), "{broken usage", { mode: 0o600 });
        if (damagedTail) appendFileSync(join(source, "events.jsonl"), "{broken tail");
        const before = savedFileHashes(source);
        const result = await runReirin(["session", "recover", id, "--json"], {
          cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
        });
        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        const recovered = JSON.parse(result.stdout);
        expect(recovered).toMatchObject({ status: "recovered", usage_incomplete: true, source_id: id });
        expect(recovered.recovered_id).not.toBe(id);
        expect(savedFileHashes(source)).toEqual(before);
        const copy = join(fixture.home, ".reirin", "sessions", recovered.recovered_id);
        expect(readFileSync(join(copy, "events.jsonl"))).toEqual(committed);
        expect(JSON.parse(readFileSync(join(copy, "usage-v2.json"), "utf8")).snapshot.billing).toBe("incomplete");
        const continued = await continueSession(fixture, gateway, recovered.recovered_id);
        expect(continued.code).toBe(0);
        expect(continued.stderr).toBe("");
        expect(gateway.requests.at(-1)!.body).toContain("ACCOUNTING_RECOVERY_SAVED");
        expect(JSON.parse(readFileSync(join(copy, "usage-v2.json"), "utf8")).snapshot.billing).toBe("incomplete");
        expect(savedFileHashes(source)).toEqual(before);
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  test("recovery no-op requires a loadable current conversation", async () => {
    const fixture = createFixture("reirin-session-current-healthy-");
    const gateway = startFakeProvider([fakeProviderFinalText("SAVED_HEALTHY")]);
    try {
      const id = await createSavedSession(fixture, gateway);
      const source = join(fixture.home, ".reirin", "sessions", id);
      const before = savedFileHashes(source);
      const result = await runReirin(["session", "recover", id, "--json"], {
        cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
      });
      expect(result.code).toBe(1);
      expect(result.stderr).toBe("");
      expect(JSON.parse(result.stdout).code).toBe("SessionRecoveryNotNeeded");
      expect(savedFileHashes(source)).toEqual(before);
      expect(readdirSync(join(fixture.home, ".reirin", "sessions"))).toEqual([id]);
      expect(gateway.requests).toHaveLength(1);
      async function expectRefused(code: string) {
        const damaged = savedFileHashes(source);
        const refused = await runReirin(["session", "recover", id, "--json"], {
          cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
        });
        expect(refused.code).toBe(1);
        expect(refused.stderr).toBe("");
        expect(JSON.parse(refused.stdout).code).toBe(code);
        expect(refused.stdout).not.toContain("resume it normally");
        expect(savedFileHashes(source)).toEqual(damaged);
        expect(readdirSync(join(fixture.home, ".reirin", "sessions"))).toEqual([id]);
        expect(gateway.requests).toHaveLength(1);
      }
      const permissionPath = join(source, "permissions.json");
      const permissions = readFileSync(permissionPath);
      writeFileSync(permissionPath, "{broken", { mode: 0o600 });
      await expectRefused("InvalidPermissionState");
      writeFileSync(permissionPath, "", { mode: 0o600 });
      await expectRefused("PermissionStateTooLarge");
      writeFileSync(permissionPath, permissions, { mode: 0o600 });
      const usagePath = join(source, "usage-v2.json");
      rmSync(usagePath);
      mkdirSync(usagePath, { mode: 0o700 });
      await expectRefused("InvalidUsageSidecar");
      expect(readdirSync(usagePath)).toEqual([]);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  for (const { checkpointedTurn, missingUsage, fullCoverage } of [
    { checkpointedTurn: false, missingUsage: false, fullCoverage: false },
    { checkpointedTurn: true, missingUsage: false, fullCoverage: false },
    { checkpointedTurn: false, missingUsage: true, fullCoverage: false },
    { checkpointedTurn: false, missingUsage: false, fullCoverage: true },
  ]) {
    test(`current conversation recovery preserves exact checkpoints and artifacts with open=${checkpointedTurn} missing usage=${missingUsage} full coverage=${fullCoverage}`, async () => {
      const fixture = createFixture("reirin-session-current-copy-");
      const responses = [
        fakeShellRun("saved-effect", "printf 'ONCE_RECOVERY_731\\n' >> effect.log; printf 'RESULT_RECOVERY_982\\n'"),
        fakeProviderFinalText("WORK_SAVED"),
      ];
      const gateway = startFakeProvider(responses);
      try {
        const created = await runReirin(["ask", "--json", "--full-access", "Save one command result."], {
          cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
        });
        expect(created.code).toBe(0);
        const id = JSON.parse(created.stdout).session_id;
        const source = join(fixture.home, ".reirin", "sessions", id);
        const eventPath = join(source, "events.jsonl");
        const metadataPath = join(source, "session.json");
        const metadata = JSON.parse(readFileSync(metadataPath, "utf8"));
        metadata.title = "Recovered work keeps its chosen title";
        writeFileSync(metadataPath, JSON.stringify(metadata), { mode: 0o600 });
        if (missingUsage) rmSync(join(source, "usage-v2.json"));
        const records = readFileSync(eventPath, "utf8").trimEnd().split("\n").map((line) => JSON.parse(line));
        if (fullCoverage) records[0].event.user.work_id = "covered-recovery-work";
        const stored = records.find((record) => record.event.tool_result).event.tool_result;
        const coverage = fullCoverage ? records[records.length - 1].seq : 1;
        const append = (event: object) => records.push({
          schema_version: 5, seq: records.length + 1, timestamp_ms: Date.now(), event,
        });
        append({ context_checkpoint: { covers_through_seq: coverage, summary: "<context_handoff>Saved command completed.</context_handoff>" } });
        append({ context_checkpoint: { covers_through_seq: coverage, summary: "<context_handoff>Retain the completed command and its result.</context_handoff>" } });
        if (checkpointedTurn) {
          append({ user: { text: "Keep the already completed stored read.", work_id: "checkpointed-recovery-work" } });
          append({ tool_call: { call_id: "checkpointed-read", tool_name: "read_tool_result", arguments_json: JSON.stringify({ handle: stored.artifact_ref }) } });
          append({ tool_result: { ...stored, call_id: "checkpointed-read", tool_name: "read_tool_result" } });
          append({ context_checkpoint: { covers_through_seq: 1, summary: "<context_handoff>Checkpointed read is already complete.</context_handoff>" } });
        }
        const prefix = records.map((record) => JSON.stringify(record)).join("\n") + "\n";
        writeFileSync(eventPath, prefix + "invalid CORRUPT_TAIL_MUST_NOT_REPLAY\n", { mode: 0o600 });
        const before = savedFileHashes(source);
        const recovered = await runReirin(["session", "recover", id, "--json"], {
          cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
        });
        expect(recovered.code).toBe(0);
        expect(recovered.stderr).toBe("");
        const result = JSON.parse(recovered.stdout);
        expect(result).toMatchObject({ kind: "session_recovery", source_id: id, status: "recovered" });
        expect(result.recovered_id).not.toBe(id);
        expect(gateway.requests).toHaveLength(2);
        expect(savedFileHashes(source)).toEqual(before);
        const target = join(fixture.home, ".reirin", "sessions", result.recovered_id);
        if (missingUsage) {
          const usage = JSON.parse(readFileSync(join(target, "usage-v2.json"), "utf8")).snapshot;
          expect(usage.billing).toBe("incomplete");
          expect(usage.api_duration_complete).toBe(false);
          expect(usage.wall_duration_complete).toBe(false);
          expect(usage.code_complete).toBe(false);
          expect(usage.incidents.length).toBeGreaterThan(0);
        }
        expect(JSON.parse(readFileSync(join(target, "session.json"), "utf8")).title).toBe(metadata.title);
        const targetEvents = readFileSync(join(target, "events.jsonl"), "utf8");
        expect(targetEvents.startsWith(prefix)).toBe(true);
        expect(targetEvents).not.toContain("CORRUPT_TAIL_MUST_NOT_REPLAY");
        const suffix = targetEvents.slice(prefix.length);
        if (checkpointedTurn) expect(JSON.parse(suffix).event).toEqual({ interrupted: expect.objectContaining({ reason: "failed" }) });
        else expect(suffix).toBe("");
        for (const [path, digest] of Object.entries(before)) {
          if (path.startsWith("tool-results/") || path.startsWith("logs/commands/")) {
            expect(savedFileHashes(target)[path]).toBe(digest);
          }
        }

        responses.push(
          fakeProviderToolCall("read-recovered", "read_tool_result", { request: { handle: stored.artifact_ref, query: "RESULT_RECOVERY_982" } }),
          fakeProviderFinalText("RECOVERED_CONTINUATION_SAVED"),
        );
        const tracePath = join(fixture.root, "continue.telemetry.jsonl");
        const continued = await runReirin([
          ...debugArgs({ telemetryLog: tracePath, logScopes: "tool,session,agent", logLevel: "debug" }),
          "ask", "--json", "--full-access", "--resume-id", result.recovered_id,
          "Read the retained result. Do not repeat completed commands.",
        ], {
          cwd: fixture.workspace,
          env: gateway.env(fixture.home, { telemetry: { enabled: false } }),
          timeoutMs: TIMEOUT,
        });
        expect(continued.code).toBe(0);
        expect(JSON.parse(continued.stdout)).toMatchObject({ output: "RECOVERED_CONTINUATION_SAVED", tool_calls: [{ name: "read_tool_result", status: "success" }] });
        expect(gateway.requests).toHaveLength(4);
        const executionStarts = readTelemetry(tracePath).logs.filter(log => matchesLog(log, { scope: "tool", event: "execution_start" }));
        expect(executionStarts).toHaveLength(1);
        expect(executionStarts[0]!.body).toContain("call_id=read-recovered name=read_tool_result");
        const after = readFileSync(join(target, "events.jsonl"), "utf8").trimEnd().split("\n").map((line) => JSON.parse(line));
        const readResult = after.find((record) => record.event.tool_result?.call_id === "read-recovered").event.tool_result;
        expect(readResult.status).toBe("success");
        expect(readFileSync(join(target, "tool-results", readResult.artifact_ref), "utf8")).toContain("RESULT_RECOVERY_982");
        expect(readFileSync(join(fixture.workspace, "effect.log"), "utf8")).toBe("ONCE_RECOVERY_731\n");
        expect(savedFileHashes(source)).toEqual(before);
        const inspected = await runReirin(["session", "--id", result.recovered_id, "--json"], {
          cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
        });
        expect(inspected.code).toBe(0);
        expect(inspected.stderr).toBe("");
        expect(inspected.stdout).toContain("RECOVERED_CONTINUATION_SAVED");
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  for (const tail of ["", "invalid tail\n"]) {
    test(`current recovery excludes checkpoint splitting a call/result pair with tail=${tail.length > 0}`, async () => {
      const fixture = createFixture("reirin-session-current-cut-");
      const responses = [fakeShellRun("cut-call", "printf 'CUT_RESULT_619\\n'"), fakeProviderFinalText("CUT_SAVED")];
      const gateway = startFakeProvider(responses);
      try {
        const created = await runReirin(["ask", "--json", "--full-access", "Save one result."], {
          cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
        });
        expect(created.code).toBe(0);
        const id = JSON.parse(created.stdout).session_id;
        const source = join(fixture.home, ".reirin", "sessions", id);
        const eventPath = join(source, "events.jsonl");
        const prefix = readFileSync(eventPath, "utf8");
        const records = prefix.trimEnd().split("\n").map((line) => JSON.parse(line));
        const callSeq = records.find((record) => record.event.tool_call).seq;
        appendFileSync(eventPath, JSON.stringify({ schema_version: 5, seq: records.at(-1).seq + 1, timestamp_ms: Date.now(), event: {
          context_checkpoint: { covers_through_seq: callSeq, summary: "INVALID_SPLIT_CHECKPOINT" },
        } }) + "\n" + tail);
        const before = savedFileHashes(source);
        const recovered = await runReirin(["session", "recover", id, "--json"], {
          cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
        });
        expect(recovered.code).toBe(0);
        expect(recovered.stderr).toBe("");
        const result = JSON.parse(recovered.stdout);
        expect(result.status).toBe("recovered");
        const target = join(fixture.home, ".reirin", "sessions", result.recovered_id);
        expect(readFileSync(join(target, "events.jsonl"), "utf8")).toBe(prefix);
        expect(savedFileHashes(source)).toEqual(before);
        const inspected = await runReirin(["session", "--id", result.recovered_id, "--json"], {
          cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
        });
        expect(inspected.code).toBe(0);
        expect(inspected.stderr).toBe("");
        expect(inspected.stdout).toContain("CUT_SAVED");
        responses.push(fakeProviderFinalText("CUT_CONTINUED"));
        const continued = await continueSession(fixture, gateway, result.recovered_id);
        expect(continued.code).toBe(0);
        expect(JSON.parse(continued.stdout).output).toBe("CUT_CONTINUED");
        expect(gateway.requests).toHaveLength(3);
        expect(savedFileHashes(source)).toEqual(before);
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  for (const damage of ["metadata", "private-child", "private-marker", "first-record", "missing-result", "changed-result"] as const) {
    test(`current conversation recovery refuses ${damage} without publishing a copy`, async () => {
      const fixture = createFixture("reirin-session-current-refusal-");
      const gateway = startFakeProvider([
        fakeShellRun("retained-result", "printf 'REQUIRED_RESULT_619\\n'"),
        fakeProviderFinalText("RESULT_SAVED"),
      ]);
      try {
        const created = await runReirin(["ask", "--json", "--full-access", "Save a result."], {
          cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
        });
        expect(created.code).toBe(0);
        const id = JSON.parse(created.stdout).session_id;
        const source = join(fixture.home, ".reirin", "sessions", id);
        const eventPath = join(source, "events.jsonl");
        const committed = readFileSync(eventPath, "utf8");
        if (damage === "metadata" || damage === "private-child") {
          const metadataPath = join(source, "session.json");
          const metadata = JSON.parse(readFileSync(metadataPath, "utf8"));
          if (damage === "metadata") metadata.id = "different-session";
          else metadata.subagent_child = true;
          writeFileSync(metadataPath, JSON.stringify(metadata), { mode: 0o600 });
        } else if (damage === "private-marker") {
          mkdirSync(join(source, "subagent"), { recursive: true, mode: 0o700 });
          writeFileSync(join(source, "subagent", "owner.json"), "{}", { mode: 0o600 });
          appendFileSync(eventPath, "invalid tail\n");
        } else if (damage === "first-record") {
          writeFileSync(eventPath, "[" + committed.slice(1), { mode: 0o600 });
        } else {
          appendFileSync(eventPath, "invalid tail\n");
          const record = committed.trimEnd().split("\n").map((line) => JSON.parse(line))
            .find((frame) => frame.event.tool_result).event.tool_result;
          const artifactPath = join(source, "tool-results", record.artifact_ref);
          if (damage === "missing-result") rmSync(artifactPath);
          else {
            const bytes = readFileSync(artifactPath);
            bytes[0] ^= 1;
            writeFileSync(artifactPath, bytes);
          }
        }
        const before = savedFileHashes(source);
        const result = await runReirin(["session", "recover", id, "--json"], {
          cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
        });
        expect(result.code).toBe(1);
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout).code).toBe(damage === "private-child" || damage === "private-marker" ? "SessionNotFound" : "SessionRecoveryBoundaryInvalid");
        expect(savedFileHashes(source)).toEqual(before);
        const sessionRoot = join(fixture.home, ".reirin", "sessions");
        expect(readdirSync(sessionRoot).filter((name) => existsSync(join(sessionRoot, name, "session.json")))).toEqual([id]);
        expect(gateway.requests).toHaveLength(2);
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  test.skipIf(!tmuxAvailable())("resume picker discovers a checkpoint from an unfinished first turn", async () => {
    const fixture = createFixture("reirin-session-first-checkpoint-");
    const gateway = startFakeProvider([
      fakeProviderFinalText("FIRST_TURN_SAVED"),
      fakeProviderFinalText("CHECKPOINT_TURN_RECOVERED"),
    ]);
    let tui: TmuxSession | null = null;
    try {
      const sessionId = await createSavedSession(fixture, gateway);
      const eventsPath = join(fixture.home, ".reirin", "sessions", sessionId, "events.jsonl");
      const checkpoint = [
        { user: { text: "unfinished first request", images: [], work_id: null } },
        { context_checkpoint: { covers_through_seq: 1, summary: "<context_handoff>FIRST_CHECKPOINT_FACT</context_handoff>" } },
      ].map((event, index) => JSON.stringify({
        schema_version: 5, seq: index + 1, timestamp_ms: Date.now(), event,
      })).join("\n") + "\n";
      writeFileSync(eventsPath, checkpoint, { mode: 0o600 });
      const listed = await runReirin(["sessions", "--json"], {
        cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: TIMEOUT,
      });
      expect(listed.code).toBe(0);
      expect(JSON.parse(listed.stdout).sessions.map((entry: { id: string }) => entry.id))
        .toContain(sessionId);
      expect(JSON.parse(listed.stdout).sessions[0].history_len).toBe(0);
      expect(JSON.parse(listed.stdout).sessions[0]).not.toHaveProperty("has_checkpoint");
      expect(readFileSync(eventsPath, "utf8")).toBe(checkpoint);

      const stderrPath = join(fixture.root, "tui.stderr");
      tui = await TmuxSession.create({ cwd: fixture.workspace, env: gateway.env(fixture.home), stderrPath });
      await tui.waitForComposer(TIMEOUT);
      await tui.sendText("/resume");
      await tui.waitForText("Create the first saved turn.", TIMEOUT);
      expect(readFileSync(eventsPath, "utf8")).toBe(checkpoint);
      await tui.sendKeys("Enter");
      await tui.waitForText("unfinished first request", TIMEOUT);
      await tui.waitForComposer(TIMEOUT);
      await tui.sendText("Continue after checkpoint.");
      await tui.waitForPane(() => readFileSync(eventsPath, "utf8").includes("CHECKPOINT_TURN_RECOVERED"), TIMEOUT);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).toContain("FIRST_CHECKPOINT_FACT");
    } finally {
      await tui?.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("latest resume ignores unpublished and foreign session directories", async () => {
    const fixture = createFixture("reirin-continue-isolated-discovery-");
    const gateway = startFakeProvider([
      fakeProviderFinalText("LOCAL_HISTORY_KEPT"),
      fakeProviderFinalText("CONTINUE_DISCOVERY_OK"),
    ]);
    let tui: TmuxSession | null = null;
    try {
      const id = await createSavedSession(fixture, gateway);
      const sessions = join(fixture.home, ".reirin", "sessions");
      const unpublished = join(sessions, "unpublished");
      mkdirSync(unpublished, { mode: 0o700 });
      writeFileSync(join(unpublished, "session.lock"), "", { mode: 0o600 });
      const metadata = JSON.parse(readFileSync(join(sessions, id, "session.json"), "utf8"));
      const foreign = join(sessions, "foreign-history");
      mkdirSync(foreign, { mode: 0o700 });
      writeFileSync(join(foreign, "session.json"), JSON.stringify({
        ...metadata, id: "foreign-history", workspace_root: "/another-workspace",
      }), { mode: 0o600 });
      writeFileSync(join(foreign, "events.jsonl"), "UNRELATED_UNREADABLE_HISTORY\n", { mode: 0o600 });
      const foreignBefore = savedFileHashes(foreign);
      const stderrPath = join(fixture.root, "continue.stderr");
      tui = await TmuxSession.create({
        cmd: `${JSON.stringify(REIRIN_BIN)} --resume last`,
        cwd: fixture.workspace, env: gateway.env(fixture.home), stderrPath,
      });
      await tui.waitForComposer(TIMEOUT);
      await tui.waitForText("LOCAL_HISTORY_KEPT", TIMEOUT);
      await tui.sendText("Continue the same conversation.");
      await tui.waitForText("CONTINUE_DISCOVERY_OK", TIMEOUT);
      await tui.waitForComposer(TIMEOUT);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).toContain("LOCAL_HISTORY_KEPT");
      expect(readFileSync(join(sessions, id, "events.jsonl"), "utf8")).toContain("CONTINUE_DISCOVERY_OK");
      expect(savedFileHashes(foreign)).toEqual(foreignBefore);
    } finally {
      await tui?.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test.skipIf(process.platform === "win32")("ask resume last rejects a FIFO event log promptly without writes", async () => {
    const fixture = createFixture("reirin-session-fifo-");
    const gateway = startFakeProvider([fakeProviderFinalText("FIFO_SOURCE_SAVED")]);
    try {
      const id = await createSavedSession(fixture, gateway);
      const source = join(fixture.home, ".reirin", "sessions", id);
      const fifoPath = join(source, "events.jsonl");
      const before = savedFileHashes(source);
      delete before["events.jsonl"];
      rmSync(fifoPath);
      execFileSync("mkfifo", ["-m", "600", fifoPath]);
      const fifoBefore = lstatSync(fifoPath);
      expect(fifoBefore.isFIFO()).toBe(true);
      const namesBefore = readdirSync(source, { recursive: true }).sort();
      const result = await runReirin(["ask", "--json", "--auto", "--resume", "last", "Never open the FIFO."], {
        cwd: fixture.workspace, env: gateway.env(fixture.home), timeoutMs: 5_000,
      });
      expect(result.timedOut).toBe(false);
      expect(result.killSent).toBe(false);
      expect(result.code).toBe(1);
      expect(result.elapsedMs).toBeLessThan(5_000);
      expect(result.stdout + result.stderr).toContain("SessionPathUnsafe");
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.classifierRequests).toHaveLength(0);
      expect(readdirSync(source, { recursive: true }).sort()).toEqual(namesBefore);
      const fifoAfter = lstatSync(fifoPath);
      expect(fifoAfter.isFIFO()).toBe(true);
      expect([fifoAfter.ino, fifoAfter.size, fifoAfter.mtimeMs, fifoAfter.ctimeMs])
        .toEqual([fifoBefore.ino, fifoBefore.size, fifoBefore.mtimeMs, fifoBefore.ctimeMs]);
      // Never hash/read the FIFO: retain the regular-file and directory evidence separately.
      for (const [path, digest] of Object.entries(before)) {
        expect(createHash("sha256").update(readFileSync(join(source, path))).digest("hex")).toBe(digest);
      }
      expect(readdirSync(join(fixture.home, ".reirin", "sessions"))).toEqual([id]);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("latest resume discovers and repairs a partial final JSONL record", async () => {
    const fixture = createFixture("reirin-session-partial-record-");
    const gateway = startFakeProvider([
      fakeProviderFinalText("FIRST_TURN_SAVED"),
      fakeProviderFinalText("PARTIAL_RECORD_RECOVERED"),
    ]);
    try {
      const sessionId = await createSavedSession(fixture, gateway);
      const sessionDir = join(fixture.home, ".reirin", "sessions", sessionId);
      const eventsPath = join(sessionDir, "events.jsonl");
      const committed = readFileSync(eventsPath, "utf8");
      appendFileSync(eventsPath, '{"schema_version":5,"partial-tail"');

      const listed = await runReirin(["sessions", "--json"], {
        cwd: fixture.workspace,
        env: gateway.env(fixture.home),
        timeoutMs: TIMEOUT,
      });
      expect(listed.code).toBe(0);
      expect(listed.stderr).toBe("");
      expect(JSON.parse(listed.stdout).sessions.map((entry: { id: string }) => entry.id))
        .toContain(sessionId);
      expect(readFileSync(eventsPath, "utf8")).toBe(committed + '{"schema_version":5,"partial-tail"');

      const resumed = await continueSession(fixture, gateway, sessionId, true);
      expect(resumed.code).toBe(0);
      expect(resumed.stderr).toBe("");
      expect(JSON.parse(resumed.stdout).session_id).toBe(sessionId);
      expect(JSON.parse(resumed.stdout).output).toBe("PARTIAL_RECORD_RECOVERED");
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).not.toContain("partial-tail");

      const repaired = readFileSync(eventsPath, "utf8");
      expect(repaired.startsWith(committed)).toBe(true);
      expect(repaired).not.toContain("partial-tail");
      const files = readdirSync(sessionDir, { withFileTypes: true })
        .filter((entry) => entry.isFile())
        .map((entry) => entry.name)
        .sort();
      expect(files).toEqual([
        // Listing projection; derived from events.jsonl and rebuilt when stale.
        "discovery.json",
        "events.jsonl",
        // Replay cache built by the writable resume; derived from events.jsonl.
        "history-cache.bin",
        "permissions.json",
        "session.json",
        "session.lock",
        "usage-v2.json",
        // Branch-only user metadata kept beside main-shaped records.
        "user-meta.jsonl",
      ]);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  for (const partialNextRecord of [false, true]) {
    test(`writable resume truncates an unfinished turn with partial next record=${partialNextRecord}`, async () => {
      const fixture = createFixture("reirin-session-unfinished-turn-");
      const gateway = startFakeProvider([
        fakeProviderFinalText("FIRST_TURN_SAVED"),
        fakeProviderFinalText("UNFINISHED_TURN_RECOVERED"),
      ]);
      try {
        const sessionId = await createSavedSession(fixture, gateway);
        const eventsPath = join(
          fixture.home,
          ".reirin",
          "sessions",
          sessionId,
          "events.jsonl",
        );
        const committed = readFileSync(eventsPath, "utf8");
        const lines = committed.trimEnd().split("\n");
        const last = JSON.parse(lines[lines.length - 1]!);
        appendFileSync(eventsPath, JSON.stringify({
          schema_version: 5,
          seq: last.seq + 1,
          timestamp_ms: Date.now(),
          event: {
            user: {
              text: "DANGLING_USER_MUST_NOT_REPLAY",
              images: [],
              work_id: null,
            },
          },
        }) + "\n");
        if (partialNextRecord) appendFileSync(eventsPath, '{"schema_version":5,"event":');

        const resumed = await continueSession(fixture, gateway, sessionId);
        expect(resumed.code).toBe(0);
        expect(resumed.stderr).toBe("");
        expect(JSON.parse(resumed.stdout).output).toBe("UNFINISHED_TURN_RECOVERED");
        expect(gateway.requests).toHaveLength(2);
        expect(gateway.requests[1]!.body).not.toContain(
          "DANGLING_USER_MUST_NOT_REPLAY",
        );
        expect(readFileSync(eventsPath, "utf8")).not.toContain(
          "DANGLING_USER_MUST_NOT_REPLAY",
        );
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  for (const fault of ["malformed", "oversized", "unreadable"]) {
    // chmod 0 cannot deny root, so the unreadable premise does not hold for uid 0.
    test.skipIf(fault === "unreadable" && runningAsRoot)(`committed-history corruption (${fault}) fails closed without rewriting JSONL`, async () => {
      const fixture = createFixture("reirin-session-middle-corruption-");
      const gateway = startFakeProvider([
        fakeProviderFinalText("FIRST_TURN_SAVED"),
      ]);
      try {
        const sessionId = await createSavedSession(fixture, gateway);
        const eventsPath = join(
          fixture.home,
          ".reirin",
          "sessions",
          sessionId,
          "events.jsonl",
        );
        const committed = readFileSync(eventsPath, "utf8");
        const corrupted = fault === "malformed"
          ? `[${committed.slice(1)}`
          : fault === "oversized" ? "x".repeat(64 * 1024 * 1024 + 1) + "\n" : committed;
        writeFileSync(eventsPath, corrupted, { mode: 0o600 });
        if (fault === "unreadable") chmodSync(eventsPath, 0);

        const detail = await runReirin(
          ["session", "--id", sessionId, "--json"],
          {
            cwd: fixture.workspace,
            env: { HOME: fixture.home },
            timeoutMs: TIMEOUT,
          },
        );
        expect(detail.code).toBe(1);
        // An unreadable log is reported as such (cli.test.ts pins the same
        // contract); malformed and oversized logs are not found.
        expect(detail.stderr).toBe(fault === "unreadable" ? "reirin session: AccessDenied\n" : "");
        expect(JSON.parse(detail.stdout)).toMatchObject({
          code: fault === "unreadable" ? "SessionUnreadable" : "SessionNotFound",
        });
        if (fault === "unreadable") chmodSync(eventsPath, 0o600);
        expect(readFileSync(eventsPath, "utf8")).toBe(corrupted);
        expect(gateway.requests).toHaveLength(1);
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }
});
