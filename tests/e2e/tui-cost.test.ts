import { afterEach, expect, test } from "bun:test";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { readSessionEvents } from "./session-fixtures";
import { REIRIN_BIN, inheritedEnv, prepareTestHome } from "../evals/eval-helpers";
import { type FakeProvider, fakeProviderSse, startFakeProvider } from "./tmux-helpers";

const RESPONSE_TEXT = "COST_ACCOUNTING_COMPLETE";

let provider: FakeProvider | null = null;
let root: string | null = null;

afterEach(() => {
  provider?.stop();
  provider = null;
  if (root) {
    rmSync(root, { recursive: true, force: true });
    root = null;
  }
});

function filesNamed(directory: string, name: string): string[] {
  const files: string[] = [];
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    const path = join(directory, entry.name);
    if (entry.isDirectory()) files.push(...filesNamed(path, name));
    if (entry.isFile() && entry.name === name) files.push(path);
  }
  return files;
}

test(
  "reirin ask settles authoritative stream usage without delayed reconciliation",
  async () => {
    root = mkdtempSync(join(tmpdir(), "reirin-cost-ask-exit-"));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(home, { recursive: true });
    mkdirSync(workspace, { recursive: true });
    provider = startFakeProvider([
      fakeProviderSse([
        { type: "response-metadata", id: "chatcmpl_cost" },
        { type: "text-delta", id: "answer_1", delta: RESPONSE_TEXT },
        {
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: {
            inputTokens: { total: 130 },
            outputTokens: { total: 25 },
          },
        },
      ]),
    ]);
    prepareTestHome(home);

    const proc = Bun.spawn(
      [REIRIN_BIN, "ask", "--json", "Reply with the sentinel."],
      {
        cwd: workspace,
        env: { ...inheritedEnv(), ...provider.env(home) },
        stdout: "pipe",
        stderr: "pipe",
      },
    );
    // The subject is that exit does not wait on delayed usage work, so the
    // process must finish within a real-time bound rather than a fake clock.
    const exitCode = await Promise.race([
      proc.exited,
      Bun.sleep(2_000).then(() => null),
    ]);
    if (exitCode === null) {
      proc.kill();
      await proc.exited;
    }
    const stderr = await new Response(proc.stderr).text();

    expect(exitCode, stderr).toBe(0);
    const output = JSON.parse(await new Response(proc.stdout).text());
    expect(output.final_output).toBe(RESPONSE_TEXT);
    expect(output.usage).toEqual({
      input_tokens: 130,
      output_tokens: 25,
      cache_read_tokens: null,
      cache_write_tokens: null,
    });
    expect(provider.requests).toHaveLength(1);
    expect(provider.unexpectedRequests).toEqual([]);
    const events = filesNamed(home, "events.jsonl")
      .map((path) => readSessionEvents(dirname(path)).toString("utf8"))
      .join("\n");
    expect(events).toContain('"turn_completed"');
    const sidecars = filesNamed(home, "usage-v2.json");
    expect(sidecars).toHaveLength(1);
    const usage = JSON.parse(readFileSync(sidecars[0]!, "utf8")).snapshot;
    expect(usage.pending).toEqual([]);
    expect(usage.publication_backlog).toEqual([]);
  },
  10_000,
);
