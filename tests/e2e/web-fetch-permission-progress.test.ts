import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runReirin } from "../evals/eval-helpers";
import { writeTestConfig } from "./tmux-helpers";

const TIMEOUT = 15_000;
async function runWithoutProvider(args: string[]) {
  const root = mkdtempSync(join(tmpdir(), "reirin-web-fetch-no-auth-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  writeTestConfig(home, { disable_keychain: true });
  try {
    return await runReirin(args, {
      cwd: workspace,
      env: { HOME: home },
    });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

function expectNoFetchProgress(stderr: string) {
  expect(stderr).not.toContain("Fetching ");
  expect(stderr).not.toContain("Converting ");
  expect(stderr).not.toContain("Extracting ");
}

describe("web_fetch permission progress", () => {
  test(
    "default ask emits no native fetch progress without a configured provider",
    async () => {
      const result = await runWithoutProvider([
        "ask",
        "--auto",
        "fetch https://example.com/ and summarize it",
      ]);

      expect(result.code).toBe(1);
      expect(result.stderr).toContain("reirin has no model provider configured.");
      expectNoFetchProgress(result.stderr);
    },
    TIMEOUT,
  );

});
