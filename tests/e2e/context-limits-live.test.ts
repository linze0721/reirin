import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { HAS_LIVE_PROVIDER, installLiveProviderSettings, runReirin } from "../evals/eval-helpers";
import { findLog, readTelemetry } from "./telemetry-log";
import { debugArgs } from "./tmux-helpers";

const LIVE_ENABLED = process.env.E2E_REAL_API === "1";
const TIMEOUT = 180_000;

describe.skipIf(!LIVE_ENABLED || !HAS_LIVE_PROVIDER)("live source context limits", () => {
  test(
    "fresh binary sends a bounded real provider request and returns normally",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-context-limits-live-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const skillDirectory = join(
        workspace,
        ".agents",
        "skills",
        "live-context-probe",
      );
      const telemetryPath = join(root, "telemetry.jsonl");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(skillDirectory, { recursive: true });
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        JSON.stringify({
          context_limits: { skill_description_bytes: 16 },
        }),
      );
      installLiveProviderSettings(home);
      writeFileSync(
        join(workspace, "AGENTS.md"),
        "LIVE_PROJECT_PREFIX\nLIVE_PROJECT_SECOND\nLIVE_PROJECT_TAIL_SENTINEL\n",
      );
      writeFileSync(
        join(skillDirectory, "SKILL.md"),
        `---\nname: live-context-probe\ndescription: ${"live-description-".repeat(10)}\n---\n\nAnswer the user briefly.\n${"live-skill-line\n".repeat(16)}LIVE_SKILL_TAIL_SENTINEL\n`,
      );

      try {
        const result = await runReirin(
          [
            "--context-limit",
            "project_instruction_file_bytes=32",
            "--context-limit",
            "skill_chunk_bytes=240",
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "--timeout",
            String(TIMEOUT),
            "$live-context-probe Reply with exactly LIVE_CONTEXT_LIMIT_OK and do not use tools.",
            ...debugArgs({ telemetryLog: telemetryPath, logScopes: "agent,gateway,stream", logLevel: "debug" }),
          ],
          {
            cwd: workspace,
            env: { HOME: home },
            timeoutMs: TIMEOUT,
          },
        );
        if (result.code !== 0) {
          throw new Error(
            `live context-limit request failed\nstdout: ${result.stdout.slice(-4000)}\nstderr: ${result.stderr.slice(0, 8000)}`,
          );
        }

        const json = JSON.parse(result.stdout.trim()) as {
          output: string;
          exit_code: number;
          model: string;
        };
        const { logs, spans } = readTelemetry(telemetryPath);
        expect(json.exit_code).toBe(0);
        expect(json.model.length).toBeGreaterThan(0);
        expect(json.output.length).toBeGreaterThan(0);
        expect(result.stderr).toContain("project instruction file");
        expect(result.stderr).toContain("skill description");
        expect(result.stderr).toContain('name="skill_chunk_bytes" action="blocked"');
        expect(result.stderr).toContain("source=command line");
        expect(spans.some((span) => span.name.startsWith("chat ") &&
          span.attrs["gen_ai.request.model"] === json.model)).toBe(true);
        expect(findLog(logs, {
          scope: "agent", event: "prompt_finish", bodyIncludes: "outcome_kind=assistant",
        })).toBeDefined();
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});
