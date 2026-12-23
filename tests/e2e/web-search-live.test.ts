import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { HAS_LIVE_PROVIDER, installLiveProviderSettings, runReirin } from "../evals/eval-helpers";
import { findLog, readTelemetry } from "./telemetry-log";
import { debugArgs } from "./tmux-helpers";

const TIMEOUT = 180_000;

function createIsolatedRoot() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-web-search-live-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".reirin", "settings.json"),
    JSON.stringify({
      permission: { web_search: { "*": "allow" } },
    }),
  );
  installLiveProviderSettings(home);
  return { root, home, workspace: realpathSync(workspace) };
}

function linkedSourceUrl(output: string) {
  const linked = /\u001b]8;[^;]*;https?:\/\//.test(output) ||
    /\[[^\]]+\]\(https?:\/\/[^)]+\)/.test(output);
  const source = output.match(/https?:\/\/[^\s)\u001b\u0007]+/)?.[0];
  return { linked, source };
}

describe.skipIf(!HAS_LIVE_PROVIDER)("live web_search", () => {
  test(
    "returns a linked cited source with request diagnostics",
    async () => {
      const root = createIsolatedRoot();
      const telemetryPath = join(root.root, "telemetry.jsonl");
      try {
        const result = await runReirin(
          [
            ...debugArgs({ logLevel: "debug", telemetryLog: telemetryPath, logScopes: "agent,gateway,stream,web_search" }),
            "ask",
            "--auto",
            "--json",
            "--no-save",
            "--timeout",
            String(TIMEOUT),
            "Use web_search exactly once for the latest Zig release information, then answer from the search results only. Do not call web_fetch or any other tool. In your final answer, cite at least one source as a Markdown link in the exact form [source title](https://source-url).",
          ],
          {
            cwd: root.workspace,
            env: { HOME: root.home },
            timeoutMs: TIMEOUT,
          },
        );

        if (result.code !== 0) {
          throw new Error(
            `reirin exited with code ${result.code}\nstdout: ${result.stdout.slice(-4000)}\nstderr: ${result.stderr.slice(0, 8000)}`,
          );
        }
        const json = JSON.parse(result.stdout.trim()) as {
          output: string;
          model: string;
          tool_calls: Array<{
            name: string;
            status: string;
            web_search?: { searches: number; duration_ms: number };
          }>;
        };
        const telemetry = readTelemetry(telemetryPath);
        const sawProviderSearchCall = findLog(telemetry.logs, {
          scope: "agent", event: "assistant_completion", bodyIncludes: "tool_call_count=1",
        });
        const sawAcceptedFinish = ["tool-calls", "stop"].some((reason) => findLog(telemetry.logs, {
          scope: "agent", event: "assistant_completion", bodyIncludes: `finish_reason=${reason}`,
        }));
        const rejectedCalls = findLog(telemetry.logs, { scope: "agent", event: "provider_tool_calls_rejected" });
        if (!sawProviderSearchCall || !sawAcceptedFinish || rejectedCalls) {
          throw new Error(
            `web_search did not succeed\nstdout: ${result.stdout.slice(-4000)}\nstderr: ${result.stderr.slice(0, 8000)}\ntelemetry: ${JSON.stringify(telemetry).slice(-12000)}`,
          );
        }
        expect(json.model).not.toContain("perplexity");
        expect(json.model).not.toContain("parallel");
        expect(json.tool_calls).toHaveLength(0);
        expect(json.tool_calls.some((call) => call.name === "exa_search")).toBe(false);
        expect(json.tool_calls.some((call) => call.name === "perplexity_search")).toBe(false);
        expect(json.tool_calls.some((call) => call.name === "parallel_search")).toBe(false);
        expect(json.tool_calls.some((call) => call.name === "web_fetch")).toBe(false);

        const citation = linkedSourceUrl(json.output);
        expect(citation.source).toBeDefined();
        if (!citation.linked) {
          throw new Error(`final answer source is not linked: ${json.output}`);
        }

        console.log(
          `[live-web-search] outer_model=${json.model} provider_tool_calls=1 source_url=${citation.source} linked_citation=${citation.linked}`,
        );
      } finally {
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});
