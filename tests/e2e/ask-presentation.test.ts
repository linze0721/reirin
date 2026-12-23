import { afterEach, describe, expect, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir, userInfo } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN, runReirin } from "../evals/eval-helpers";
import {
  chatCompletionSseText,
  chatContentText,
  fakeProviderFinalText,
  fakeProviderPermissionDecision,
  fakeProviderSse,
  fakeProviderSerializedToolCall,
  fakeProviderToolCall,
  fakeShellRun,
  parseChatRequest,
  lastNonReminderMessage,
  startDynamicFakeProvider,
  startFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const MARKDOWN =
  "# Ask presentation\n\n" +
  "**bold** and [docs](https://example.com)\n\n" +
  "- first item\n- second item\n\n---\n\n" +
  "| Name | Value |\n| --- | --- |\n| one | two |\n\n" +
  "```zig\nconst answer: u8 = 42;\n```\n";

const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];
const sessions: TmuxSession[] = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  await Promise.all(roots.map(waitForTerminalHostExit));
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

async function waitForTerminalHostExit(root: string): Promise<void> {
  const identityPath = join(root, "home", ".reirin", "terminal-host-v7", "host.json");
  const deadline = Date.now() + 5_000;
  while (Date.now() < deadline) {
    if (!existsSync(identityPath)) return;
    await Bun.sleep(25);
  }
  throw new Error(`terminal host did not exit for ${root}`);
}

function createRoot() {
  const root = mkdtempSync(join(tmpdir(), "reirin-e2e-ask-presentation-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  roots.push(root);
  return { root, home: realpathSync(home), workspace: realpathSync(workspace) };
}

function providerEnv(
  home: string,
  provider: ReturnType<typeof startFakeProvider>,
  settings: Record<string, unknown> = {},
): Record<string, string> {
  return provider.env(home, { permission_mode: "auto", ...settings });
}

function shellQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

function terminalCommand(args: string[]): string {
  const reirin = [REIRIN_BIN, ...args].map(shellQuote).join(" ");
  const script = `${reirin}; code=$?; printf '\\n__ASK_EXIT_%s__\\n' "$code"; exit "$code"`;
  return `/bin/sh -c ${shellQuote(script)}`;
}

function fakeProviderStreamingText(lines: string[], delayMs: number) {
  const encoder = new TextEncoder();
  return new Response(
    new ReadableStream<Uint8Array>({
      async start(controller) {
        for (const line of lines) {
          controller.enqueue(encoder.encode(chatCompletionSseText([
            { type: "text-delta", id: "answer_1", delta: `${line}\n` },
          ])));
          if (delayMs > 0) await Bun.sleep(delayMs);
        }
        controller.enqueue(encoder.encode(
          `${chatCompletionSseText([{
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
            usage: {
              inputTokens: { total: 3 },
              outputTokens: { total: lines.length },
            },
          }])}data: [DONE]\n\n`,
        ));
        controller.close();
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

describe("reirin ask presentation", () => {
  test("JSON includes a null evidence card for a turn without recorded evidence", async () => {
    const root = createRoot();
    const gateway = startFakeProvider([fakeProviderFinalText("NO_EVIDENCE_RECORDED")]);
    gateways.push(gateway);
    const result = await runReirin(
      ["ask", "--json", "--no-save", "Reply without tools."],
      { cwd: root.workspace, env: providerEnv(root.home, gateway), timeoutMs: TIMEOUT },
    );
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).evidence_card).toBeNull();
    expect(result.stderr).toBe("");
    const missingPrompt = await runReirin(["ask", "--json"], {
      cwd: root.workspace, env: providerEnv(root.home, gateway), timeoutMs: TIMEOUT,
    });
    expect(missingPrompt.code).toBe(1);
    expect(JSON.parse(missingPrompt.stdout).evidence_card).toBeNull();
  }, TIMEOUT);

  test("JSON evidence card records objective commands and files changed relative to the last edit", async () => {
    const root = createRoot();
    const proof = "test -f evidence.txt";
    const gateway = startFakeProvider([
      fakeShellRun("evidence_before_edit", "test -d ."),
      fakeProviderToolCall("evidence_write", "write_file", { path: "evidence.txt", content: "fixture\n" }),
      fakeShellRun("evidence_proof", proof),
      fakeProviderFinalText("EVIDENCE_CAPTURED"),
    ]);
    gateways.push(gateway);
    const result = await runReirin(
      ["ask", "--json", "--full-access", "--no-save", "Create and verify the evidence fixture."],
      { cwd: root.workspace, env: providerEnv(root.home, gateway), timeoutMs: TIMEOUT },
    );
    expect(result.code, result.stderr).toBe(0);
    const output = JSON.parse(result.stdout);
    expect(output.output).toBe("EVIDENCE_CAPTURED");
    expect(output.evidence_card).toMatchObject({
      done: null,
      commands: [
        { command: "test -d .", exit: { kind: "code", code: 0 }, after_last_edit: false },
        { command: proof, exit: { kind: "code", code: 0 }, after_last_edit: true },
      ],
      decisions: [],
    });
    expect(output.evidence_card.files_changed).toEqual(["evidence.txt"]);
    expect(result.stderr).not.toContain("Turn evidence");
  }, TIMEOUT);

  test("JSON evidence card preserves failing command exit codes", async () => {
    const root = createRoot();
    const proof = "exit 7";
    const gateway = startFakeProvider([
      fakeShellRun("failing_proof", proof),
      fakeProviderFinalText("The fixture turn has ended."),
    ]);
    gateways.push(gateway);
    const result = await runReirin(
      ["ask", "--json", "--full-access", "--no-save", "Run the failing command."],
      { cwd: root.workspace, env: providerEnv(root.home, gateway), timeoutMs: TIMEOUT },
    );
    expect(result.code, result.stderr).toBe(0);
    const card = JSON.parse(result.stdout).evidence_card;
    expect(card.done).toBeNull();
    expect(card.commands).toEqual([
      { command: proof, exit: { kind: "code", code: 7 }, after_last_edit: true },
    ]);
  }, TIMEOUT);

  test("a failed resumed ask does not reuse the preceding turn's evidence card", async () => {
    const root = createRoot();
    const gateway = startFakeProvider([
      fakeShellRun("previous_cmd", "test -d ."),
      fakeProviderFinalText("PREVIOUS_EVIDENCE_TURN"),
      new Response("Fixture credential rejected.", { status: 401 }),
    ]);
    gateways.push(gateway);
    const env = providerEnv(root.home, gateway);
    const previous = await runReirin(["ask", "--json", "--full-access", "Check the workspace."], {
      cwd: root.workspace, env, timeoutMs: TIMEOUT,
    });
    expect(previous.code, previous.stderr).toBe(0);
    const saved = JSON.parse(previous.stdout);
    expect(saved.evidence_card.commands).toHaveLength(1);
    expect(saved.session_id).not.toBe("");
    const failed = await runReirin(["ask", "--json", "--resume", saved.session_id, "Attempt the next turn."], {
      cwd: root.workspace, env, timeoutMs: TIMEOUT,
    });
    expect(failed.code).toBe(1);
    expect(JSON.parse(failed.stdout).evidence_card).toBeNull();
  }, TIMEOUT);

  test("text ask writes the shared evidence card to stderr without changing stdout", async () => {
    const root = createRoot();
    const gateway = startFakeProvider([
      fakeShellRun("text_proof", "test -d ."),
      fakeProviderFinalText("TEXT_EVIDENCE_ANSWER\n"),
    ]);
    gateways.push(gateway);
    const result = await runReirin(
      ["ask", "--no-color", "--full-access", "--no-save", "Check the workspace."],
      { cwd: root.workspace, env: providerEnv(root.home, gateway), timeoutMs: TIMEOUT },
    );
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toBe("TEXT_EVIDENCE_ANSWER\n");
    expect(result.stderr).toContain("Turn evidence\nCommands\n");
    expect(result.stderr).toContain("exit 0  test -d .");
    expect(result.stderr).not.toContain("\x1b");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())(
    "TTY ask keeps the evidence card on stderr after the answer",
    async () => {
      const root = createRoot();
      const stderrPath = join(root.root, "evidence.stderr");
      const gateway = startFakeProvider([
        fakeShellRun("tty_cmd", "test -d ."),
        fakeProviderFinalText("TTY_EVIDENCE_ANSWER"),
      ]);
      gateways.push(gateway);
      const session = await TmuxSession.create({
        isolated: true,
        cmd: `${terminalCommand(["ask", "--no-color", "--full-access", "--no-save", "Check the terminal fixture."])} 2>${shellQuote(stderrPath)}`,
        cwd: root.workspace,
        env: { ...providerEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);
      await session.waitForText("__ASK_EXIT_0__", TIMEOUT);
      const transcript = await session.captureFullScrollback();
      expect(transcript).toContain("TTY_EVIDENCE_ANSWER");
      expect(transcript).not.toContain("Turn evidence");
      const stderr = readFileSync(stderrPath, "utf8");
      expect(stderr).toContain("Turn evidence\nCommands\n");
      expect(stderr).toContain("exit 0  test -d .");
      expect(stderr).not.toContain("\x1b");
    },
    TIMEOUT,
  );

  test("redirected command output separates the next tool header", async () => {
    const root = createRoot();
    const gateway = startFakeProvider([
      fakeProviderSse([
        {
          type: "tool-call",
          toolCallId: "no-final-newline",
          toolName: "shell",
          input: { profile: "clean", yield_time_ms: 30_000, command: "printf no-final-newline" },
        },
        {
          type: "tool-call",
          toolCallId: "next-command",
          toolName: "shell",
          input: { profile: "clean", yield_time_ms: 30_000, command: "printf 'next-output\\n'" },
        },
        {
          type: "finish",
          finishReason: { unified: "tool-calls", raw: "tool-calls" },
        },
      ]),
      fakeProviderFinalText("Commands complete.\n"),
    ]);
    gateways.push(gateway);

    const result = await runReirin(
      ["ask", "--json", "--full-access", "--no-save", "--no-color", "Run both commands."],
      {
        cwd: root.workspace,
        env: providerEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    expect(result.stderr).toContain("Running printf no-final-newline\n");
    expect(result.stderr).toContain("Running printf 'next-output\\n'\n");
    expect(JSON.parse(result.stdout).output).toBe("Commands complete.\n");
  }, TIMEOUT);

  test("no-save advertises process-local shell actions and preserves run profiles", async () => {
    const configuredShell = userInfo().shell ?? "";
    if (!configuredShell.endsWith("/bash") && !configuredShell.endsWith("/zsh")) return;

    const root = createRoot();
    if (configuredShell.endsWith("/zsh")) {
      writeFileSync(
        join(root.home, ".zprofile"),
        "export FIXTURE_PROFILE_LOGIN=login\nexport PATH=\"$HOME/profile-bin:$PATH\"\n",
      );
      writeFileSync(
        join(root.home, ".zshrc"),
        "export FIXTURE_PROFILE_RC=rc\nalias reirin_profile_alias='printf alias-user'\n" +
          "reirin_profile_function() { printf function-user; }\n",
      );
    } else {
      writeFileSync(
        join(root.home, ".bash_profile"),
        "export FIXTURE_PROFILE_LOGIN=login\nexport PATH=\"$HOME/profile-bin:$PATH\"\n" +
          "source \"$HOME/.bashrc\"\n",
      );
      writeFileSync(
        join(root.home, ".bashrc"),
        "export FIXTURE_PROFILE_RC=rc\nalias reirin_profile_alias='printf alias-user'\n" +
          "reirin_profile_function() { printf function-user; }\n",
      );
    }

    const profileCommand =
      "printf 'mode=%s:%s:' \"${FIXTURE_PROFILE_LOGIN-unset}\" \"${FIXTURE_PROFILE_RC-unset}\"; " +
      "case :\"$PATH\": in *:\"$HOME/profile-bin\":*) printf 'path-user:';; *) printf 'path-clean:';; esac; " +
      "if alias reirin_profile_alias >/dev/null 2>&1; then reirin_profile_alias; else printf no-alias; fi; printf ':'; " +
      "if command -v reirin_profile_function >/dev/null; then reirin_profile_function; else printf no-function; fi";
    const ttyExecMarker = join(root.workspace, "stale-tty-ran");
    const nestedExecMarker = join(root.workspace, "nested-no-save-ran");
    const gateway = startFakeProvider([
      fakeProviderToolCall("shell-omitted", "shell", {
        command: profileCommand,
        yield_time_ms: 30_000,
      }),
      fakeProviderToolCall("shell-clean", "shell", {
        command: profileCommand,
        profile: "clean",
        yield_time_ms: 30_000,
      }),
      fakeProviderToolCall("shell-user", "shell", {
        command: profileCommand,
        profile: "user",
        yield_time_ms: 30_000,
      }),
      fakeProviderToolCall("shell-stale-tty", "shell", {
        command: `printf tty > ${JSON.stringify(ttyExecMarker)}`,
        tty: true,
      }),
      fakeProviderToolCall("shell-nested-run", "shell", {
        profile: "clean",
        yield_time_ms: 30_000,
        command: `printf nested > ${JSON.stringify(nestedExecMarker)}`,
      }),
      fakeProviderToolCall("shell-neighbor-run", "shell", {
        profile: "clean",
        yield_time_ms: 30_000,
        command: "printf neighbor-exec",
      }),
      fakeProviderFinalText("Shell no-save profiles verified.\n"),
    ]);
    gateways.push(gateway);

    const result = await runReirin(
      ["ask", "--json", "--full-access", "--no-save", "Verify shell run profiles."],
      {
        cwd: root.workspace,
        env: providerEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    const output = JSON.parse(result.stdout) as {
      output: string;
      tool_calls: Array<{ name: string; status: string }>;
    };
    expect(output.output).toBe("Shell no-save profiles verified.\n");
    expect(output.tool_calls.map(({ name, status }) => ({ name, status }))).toEqual([
      { name: "shell", status: "success" },
      { name: "shell", status: "success" },
      { name: "shell", status: "success" },
      { name: "shell", status: "error" },
      { name: "shell", status: "success" },
      { name: "shell", status: "success" },
    ]);
    expect(gateway.requests).toHaveLength(7);

    const firstRequest = parseChatRequest(gateway.requests[0]!.body);
    const shellTool = firstRequest.tools?.find(({ function: fn }) => fn.name === "shell");
    const shellSchema: any = shellTool?.function.parameters;
    expect(Object.keys(shellSchema?.properties ?? {})).toEqual(["command", "cwd", "timeout_ms", "detach"]);
    expect(shellSchema?.required).toEqual(["command"]);
    const serializedShellTool = JSON.stringify(shellTool);
    expect(serializedShellTool).not.toContain('"tty"');
    expect(serializedShellTool).not.toContain('"write"');
    expect(serializedShellTool).not.toContain('"terminal"');

    for (const requestIndex of [1, 3]) {
      expect(gateway.requests[requestIndex]!.body).toContain("mode=login:rc:path-user:");
      expect(gateway.requests[requestIndex]!.body).toContain("alias-user:function-user");
    }
    expect(gateway.requests[2]!.body).toContain("mode=unset:unset:path-clean:");
    expect(gateway.requests[2]!.body).toContain("no-alias:no-function");
    const ttyResult = parseChatRequest(gateway.requests[4]!.body).messages.find(
      (message) => message.role === "tool" && message.tool_call_id === "shell-stale-tty",
    );
    expect(chatContentText(ttyResult?.content)).toBe(
      '<tool_error tool="shell" code="unavailable" retryable="false"/>',
    );
    expect(existsSync(ttyExecMarker)).toBe(false);
    expect(gateway.requests[5]!.body).toContain("nested");
    expect(existsSync(nestedExecMarker)).toBe(true);
    expect(gateway.requests[6]!.body).toContain("neighbor-exec");
    expect(
      existsSync(join(root.home, ".reirin", "terminal-host-v7", "host.json")),
    ).toBe(false);
  }, TIMEOUT);

  test("finished but unread shell sessions never exhaust shell capacity", async () => {
    const root = createRoot();
    const unread = 70;
    let issued = 0;
    const ids: string[] = [];
    const results = new Map<string, string>();
    const gateway = startDynamicFakeProvider((body) => {
      const last = lastNonReminderMessage(parseChatRequest(body).messages);
      if (last?.role === "tool") {
        const content = chatContentText(last.content);
        results.set(String(last.tool_call_id), content);
        const started = /session_id="(shell-\d+)"/.exec(content)?.[1];
        // Failure bodies carry no state, so only started sessions match.
        const running = content.includes('state="running"');
        if (started && running && String(last.tool_call_id).startsWith("unread_")) ids.push(started);
      }
      if (issued < unread) {
        issued += 1;
        // Returns `running` at once and finishes after that result is
        // delivered, so its final output stays unread. Few overlap at once,
        // far below the 64 running slots.
        return fakeProviderToolCall(`unread_${issued}`, "shell", {
          command: `sleep 0.5; printf unread-${issued}`,
          yield_time_ms: 0,
        });
      }
      if (!results.has("after_unread")) {
        return fakeProviderToolCall("after_unread", "shell", {
          command: "echo ok",
          yield_time_ms: 30_000,
        });
      }
      if (!results.has("read_newest")) {
        return fakeProviderToolCall("read_newest", "shell", {
          action: "interact",
          session_id: ids.at(-1),
          yield_time_ms: 5_000,
        });
      }
      return fakeProviderFinalText("UNREAD_CAPACITY_OK");
    });
    gateways.push(gateway);

    const result = await runReirin(
      ["ask", "--json", "--full-access", "--no-save", "Start many background commands."],
      { cwd: root.workspace, env: providerEnv(root.home, gateway), timeoutMs: 120_000 },
    );

    expect(result.code, result.stderr).toBe(0);
    const output = JSON.parse(result.stdout) as {
      output: string;
      tool_calls: Array<{ name: string; status: string }>;
    };
    expect(output.output).toBe("UNREAD_CAPACITY_OK");
    expect(ids).toHaveLength(unread);
    for (let index = 1; index <= unread; index += 1) {
      expect(results.get(`unread_${index}`)).toContain('state="running"');
    }
    const after = results.get("after_unread") ?? "";
    expect(after).not.toContain("ExecutionCapacityExceeded");
    expect(after).toContain('<shell exit_code="0">');
    expect(after).toContain("ok");
    const newest = results.get("read_newest") ?? "";
    expect(newest).toContain('<shell exit_code="0"');
    expect(newest).not.toContain('state="running"');
    expect(newest).toContain(`unread-${unread}`);
    expect(output.tool_calls.every(({ status }) => status === "success")).toBe(true);
    expect(output.tool_calls).toHaveLength(unread + 2);
  }, 150_000);

  test("redirected and JSON stdout preserve raw assistant Markdown", async () => {
    const root = createRoot();
    const rawGateway = startFakeProvider([fakeProviderFinalText(MARKDOWN)]);
    gateways.push(rawGateway);
    const raw = await runReirin(["ask", "--no-save", "Render the fixture."], {
      cwd: root.workspace,
      env: providerEnv(root.home, rawGateway),
      timeoutMs: TIMEOUT,
    });

    expect(raw.code).toBe(0);
    expect(raw.stdout).toBe(MARKDOWN);
    expect(raw.stdout).not.toContain("\x1b");
    expect(raw.stderr).toBe("");

    const jsonGateway = startFakeProvider([fakeProviderFinalText(MARKDOWN)]);
    gateways.push(jsonGateway);
    const json = await runReirin(
      ["ask", "--json", "--no-save", "Render the fixture."],
      {
        cwd: root.workspace,
        env: providerEnv(root.home, jsonGateway),
        timeoutMs: TIMEOUT,
      },
    );

    expect(json.code).toBe(0);
    expect(JSON.parse(json.stdout).output).toBe(MARKDOWN);
    expect(json.stdout).not.toContain("\x1b");
    expect(json.stderr).toBe("");
  }, TIMEOUT);

  test("JSON separates accumulated assistant Markdown from the completed final response", async () => {
    const root = createRoot();
    writeFileSync(join(root.workspace, "fixture.txt"), "fixture contents\n");
    const intermediate = "I will inspect the fixture first.\n";
    const final = "The fixture inspection is complete.";
    const gateway = startFakeProvider([
      fakeProviderSerializedToolCall(
        "read_fixture_for_final_output",
        "read_file",
        JSON.stringify({ path: "fixture.txt" }),
        intermediate,
      ),
      fakeProviderFinalText(final),
    ]);
    gateways.push(gateway);

    const result = await runReirin(
      ["ask", "--json", "--auto", "--no-save", "Inspect fixture.txt."],
      {
        cwd: root.workspace,
        env: providerEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    const output = JSON.parse(result.stdout) as {
      output: string;
      final_output: string;
      tool_calls: Array<{ name: string; status: string }>;
    };
    expect(output.output).toContain(intermediate.trim());
    expect(output.output).toContain(final.trim());
    expect(output.output.indexOf(intermediate.trim())).toBeLessThan(
      output.output.indexOf(final.trim()),
    );
    expect(output.final_output).toBe(final);
    expect(output.final_output).not.toContain(intermediate.trim());
    expect(output.tool_calls).toEqual([
      { name: "read_file", status: "success" },
    ]);
    expect(gateway.requests).toHaveLength(2);
    expect(result.stderr).toContain("Reading fixture.txt");
  }, TIMEOUT);

  test("tool recovery keeps progress updates ordered before the final response", async () => {
    const root = createRoot();
    writeFileSync(join(root.workspace, "fallback.txt"), "fallback contents\n");
    const initial = "I will inspect the requested file first.";
    const recovery = "The requested file was missing, so I will inspect fallback.txt next.";
    const final = "The fallback inspection is complete.";
    const gateway = startFakeProvider([
      fakeProviderSerializedToolCall(
        "read_missing_for_progress",
        "read_file",
        JSON.stringify({ path: "missing.txt" }),
        initial,
      ),
      fakeProviderSerializedToolCall(
        "read_fallback_for_progress",
        "read_file",
        JSON.stringify({ path: "fallback.txt" }),
        recovery,
      ),
      fakeProviderFinalText(final),
    ]);
    gateways.push(gateway);

    const result = await runReirin(
      ["ask", "--json", "--auto", "--no-save", "Inspect missing.txt and recover with fallback.txt."],
      {
        cwd: root.workspace,
        env: providerEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    expect(gateway.requests).toHaveLength(3);
    const firstPrompt = parseChatRequest(gateway.requests[0]!.body)
      .messages
      .filter((message) => message.role === "system")
      .map((message) => chatContentText(message.content))
      .join("\n");
    expect(firstPrompt).toContain(
      readFileSync(join(import.meta.dir, "../../src/builtins/system_prompt.md"), "utf8").trim(),
    );

    const output = JSON.parse(result.stdout) as {
      output: string;
      final_output: string;
      tool_calls: Array<{ name: string; status: string }>;
    };
    expect(output.output).toContain(initial);
    expect(output.output).toContain(recovery);
    expect(output.output).toContain(final);
    expect(output.output.indexOf(initial)).toBeLessThan(
      output.output.indexOf(recovery),
    );
    expect(output.output.indexOf(recovery)).toBeLessThan(
      output.output.indexOf(final),
    );
    expect(output.final_output).toBe(final);
    expect(output.tool_calls).toEqual([
      { name: "read_file", status: "error" },
      { name: "read_file", status: "success" },
    ]);
    expect(gateway.requests[1]!.body).toContain("Path not found: missing.txt");
    expect(gateway.requests[2]!.body).toContain(recovery);
    expect(result.stderr).toContain("Reading missing.txt");
    expect(result.stderr).toContain("Reading fallback.txt");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())(
    "TTY stdout uses the Minimal transcript with ordered folded tool rows",
    async () => {
      const root = createRoot();
      writeFileSync(join(root.workspace, "fixture.txt"), "fixture contents\n");
      let releaseFinal: (() => void) | undefined;
      const finalReady = new Promise<void>((resolve) => {
        releaseFinal = resolve;
      });
      const gateway = startFakeProvider([
        fakeProviderToolCall("read_fixture", "read_file", { path: "fixture.txt" }),
        fakeProviderSerializedToolCall(
          "read_missing",
          "read_file",
          JSON.stringify({ path: "missing.txt" }),
          "Between groups.\n",
        ),
        async () => {
          await finalReady;
          return fakeProviderFinalText(MARKDOWN);
        },
      ]);
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--auto",
          "--no-save",
          "Inspect fixture.txt and render the response.",
        ]),
        cwd: root.workspace,
        env: { ...providerEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("Between groups.", TIMEOUT);
      await session.resizeWindow(104, 36);
      releaseFinal!();
      await session.waitForText("__ASK_EXIT_0__", TIMEOUT);
      const pane = await session.capturePane();
      const scrollback = await session.captureFullScrollback();
      const escaped = await session.captureFullScrollbackEscapes();
      expect(scrollback).toContain("Inspect fixture.txt and render the response.");
      expect(pane).not.toMatch(/tool calls? {2}/);
      expect(pane.split("\n").filter((row) => row.includes("▸") || row.includes("Between groups."))).toEqual([
        "▸ Read 1 file",
        "● Between groups.",
        "▸ Read 1 file  ✗ 1 failed",
      ]);
      expect(gateway.requests[1]?.body).toContain("fixture contents");
      expect(gateway.requests[2]?.body).toContain("Path not found: missing.txt");
      expect(pane).toContain("Ask presentation");
      expect(pane).toContain("bold and docs");
      expect(pane).toContain("first item");
      expect(pane).toContain("const answer: u8 = 42;");
      expect(pane).toMatch(/^    zig$/m);
      expect(pane).toContain("│ const answer: u8 = 42;");
      expect(pane).not.toContain("# Ask presentation");
      expect(pane).not.toContain("**bold**");
      expect(escaped).toContain("\x1b[");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "--no-color keeps the TTY layout without reirin styles or hyperlinks",
    async () => {
      const root = createRoot();
      const gateway = startFakeProvider([fakeProviderFinalText(MARKDOWN)]);
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--no-color",
          "--no-save",
          "Render the no-color fixture.",
        ]),
        cwd: root.workspace,
        env: { ...providerEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("__ASK_EXIT_0__", TIMEOUT);
      const pane = await session.captureFullScrollback();
      const escaped = await session.captureFullScrollbackEscapes();
      expect(pane).toContain("Render the no-color fixture.");
      expect(pane).toContain("Ask presentation");
      expect(pane).toContain("bold and docs");
      expect(pane).toContain("const answer: u8 = 42;");
      expect(escaped).not.toMatch(/\x1b\[[0-9;]*m/);
      expect(escaped).not.toContain("\x1b]8;");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "light theme uses readable syntax colors in TTY code blocks with redirected stdin",
    async () => {
      const root = createRoot();
      const gateway = startFakeProvider([fakeProviderFinalText(MARKDOWN)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: `${terminalCommand([
          "ask",
          "--no-save",
          "Render the light-theme fixture.",
        ])} </dev/null`,
        cwd: root.workspace,
        env: {
          ...providerEnv(root.home, gateway, { theme: "light" }),
          NO_COLOR: undefined,
        },
        width: 120,
        height: 40,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText("__ASK_EXIT_0__", TIMEOUT);
      const escaped = await session.captureFullScrollbackEscapes();
      expect(escaped).toContain("\x1b[38;2;168;82;54mconst\x1b[39m");
      expect(escaped).not.toContain("\x1b[38;2;220;129;99mconst\x1b[39m");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY output taller than the pane survives in native scrollback",
    async () => {
      const root = createRoot();
      const answerLines = Array.from(
        { length: 60 },
        (_, index) => `ANSWER_LINE_${String(index + 1).padStart(2, "0")}`,
      );
      const gateway = startFakeProvider([
        fakeProviderSse([
          ...answerLines.map((line) => ({
            type: "text-delta",
            id: "answer_1",
            delta: `${line}\n`,
          })),
          {
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
            usage: {
              inputTokens: { total: 3 },
              outputTokens: { total: 60 },
            },
          },
        ]),
      ]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--no-save",
          "Render every answer line.",
        ]),
        cwd: root.workspace,
        env: providerEnv(root.home, gateway),
        width: 80,
        height: 12,
        minimumHistoryLines: 200,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText("__ASK_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      let previousIndex = -1;
      for (const line of answerLines) {
        const index = scrollback.indexOf(line);
        expect(index, line).toBeGreaterThan(previousIndex);
        previousIndex = index;
      }
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY prints the header before output and releases while the response is open",
    async () => {
      const root = createRoot();
      const answerLines = Array.from(
        { length: 40 },
        (_, index) => `OPEN_STREAM_LINE_${String(index + 1).padStart(2, "0")}`,
      );
      let releaseOutput = () => {};
      const outputGate = new Promise<void>((resolve) => {
        releaseOutput = resolve;
      });
      let releaseResponse = () => {};
      const responseGate = new Promise<void>((resolve) => {
        releaseResponse = resolve;
      });
      const gateway = startDynamicFakeProvider(() => {
        const encoder = new TextEncoder();
        return new Response(
          new ReadableStream<Uint8Array>({
            async start(controller) {
              await outputGate;
              for (const line of answerLines) {
                controller.enqueue(encoder.encode(chatCompletionSseText([
                  { type: "text-delta", id: "answer_1", delta: `${line}\n` },
                ])));
              }
              await responseGate;
              controller.enqueue(encoder.encode(
                `${chatCompletionSseText([{
                  type: "finish",
                  finishReason: { unified: "stop", raw: "stop" },
                  usage: {
                    inputTokens: { total: 3 },
                    outputTokens: { total: answerLines.length },
                  },
                }])}data: [DONE]\n\n`,
              ));
              controller.close();
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      });
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--no-save",
          "Stream every answer line.",
        ]),
        cwd: root.workspace,
        env: providerEnv(root.home, gateway),
        width: 80,
        height: 12,
        minimumHistoryLines: 200,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      try {
        const requestDeadline = Date.now() + 5_000;
        while (gateway.requestCount() === 0 && Date.now() < requestDeadline) {
          await Bun.sleep(25);
        }
        expect(gateway.requestCount()).toBe(1);

        const headerDeadline = Date.now() + 5_000;
        let initialScrollback = "";
        while (Date.now() < headerDeadline) {
          initialScrollback = await session.captureFullScrollback();
          if (
            initialScrollback.includes("Type a request below to get started.") &&
            initialScrollback.includes("Stream every answer line.")
          ) break;
          await Bun.sleep(25);
        }
        expect(initialScrollback).toContain("Type a request below to get started.");
        expect(initialScrollback).toContain("Stream every answer line.");
        expect(initialScrollback).not.toContain(answerLines[0]!);
        expect(initialScrollback.indexOf("Type a request below to get started.")).toBeLessThan(
          initialScrollback.indexOf("Stream every answer line."),
        );

        releaseOutput();
        const releaseDeadline = Date.now() + 5_000;
        let openScrollback = "";
        while (Date.now() < releaseDeadline) {
          openScrollback = await session.captureFullScrollback();
          if (openScrollback.includes(answerLines[0]!)) break;
          await Bun.sleep(25);
        }
        expect(openScrollback).toContain(answerLines[0]!);
      } finally {
        releaseOutput();
        releaseResponse();
      }

      await session.waitForText("__ASK_EXIT_0__", TIMEOUT);
      const finalScrollback = await session.captureFullScrollback();
      expect(finalScrollback.split("Type a request below to get started.")).toHaveLength(2);
      for (const line of answerLines) {
        expect(finalScrollback.split(line)).toHaveLength(2);
      }
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY wrapped output stays ordered and appears exactly once",
    async () => {
      const root = createRoot();
      const answerLines = Array.from(
        { length: 7 },
        (_, index) =>
          `WRAPPED_LINE_${String(index + 1).padStart(2, "0")} ${"x".repeat(190)}`,
      );
      const gateway = startFakeProvider([
        () => fakeProviderStreamingText(answerLines, 3),
      ]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--no-save",
          "Render every wrapped answer line.",
        ]),
        cwd: root.workspace,
        env: providerEnv(root.home, gateway),
        width: 100,
        height: 20,
        minimumHistoryLines: 100,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText(/__ASK_EXIT_[0-9]+__/, TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("__ASK_EXIT_0__");
      let previousIndex = -1;
      for (const line of answerLines) {
        const marker = line.slice(0, "WRAPPED_LINE_00".length);
        const index = scrollback.indexOf(marker);
        expect(index, marker).toBeGreaterThan(previousIndex);
        expect(scrollback.split(marker)).toHaveLength(2);
        previousIndex = index;
      }
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY Minimal hides context and auto-approval notices",
    async () => {
      const root = createRoot();
      const instructions = join(root.root, "instructions.md");
      writeFileSync(instructions, "# Fixture instructions\n");
      symlinkSync(instructions, join(root.workspace, "AGENTS.md"));
      const gateway = startFakeProvider(
        [
          fakeShellRun("write_fixture", "printf notice-test > ask-notice.txt", {
            timeout_ms: 600_000,
          }),
          fakeProviderFinalText("Notice filtering complete.\n"),
        ],
        { classifierResponses: [fakeProviderPermissionDecision()] },
      );
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--auto",
          "--no-save",
          "Run the notice filtering fixture.",
        ]),
        cwd: root.workspace,
        env: { ...providerEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("__ASK_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("Run the notice filtering fixture.");
      expect(scrollback).toContain("Notice filtering complete.");
      expect(scrollback.match(/^▸ Ran 1 command$/gm)).toEqual(["▸ Ran 1 command"]);
      expect(scrollback.indexOf("▸ Ran 1 command")).toBeLessThan(scrollback.indexOf("Notice filtering complete."));
      expect(scrollback).toContain("✓ exit 0  printf notice-test > ask-notice.txt");
      expect(readFileSync(join(root.workspace, "ask-notice.txt"), "utf8")).toBe("notice-test");
      expect(scrollback).not.toContain("project instructions");
      expect(scrollback).not.toContain("Auto agent approved this request");
      expect(scrollback).not.toMatch(/[*✓!✗⊘i] system:/);
    },
    TIMEOUT,
  );
});
