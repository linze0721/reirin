import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runReirin } from "../evals/eval-helpers";
import { type FakeProvider, startFakeProvider, writeFakeProviderSettings, writeTestConfig } from "./tmux-helpers";

const TIMEOUT = 30_000;

describe("host-managed authentication", () => {
  let root = "";
  let home = "";
  let workspace = "";
  let provider: FakeProvider;
  let settingsPath = "";

  beforeAll(() => {
    root = mkdtempSync(join(tmpdir(), "reirin-host-managed-auth-"));
    home = join(root, "home");
    workspace = join(root, "workspace");
    mkdirSync(home, { recursive: true });
    mkdirSync(workspace, { recursive: true });
    provider = startFakeProvider([]);
    settingsPath = writeFakeProviderSettings(home, provider);
    writeTestConfig(home, { disable_keychain: true });
  });

  afterAll(() => {
    provider.stop();
    rmSync(root, { recursive: true, force: true });
  });

  test("status reports host-managed auth for a configured provider without a local key", async () => {
    const status = await runReirin(["status", "--json", "--auth-mode", "host-managed"], {
      cwd: workspace,
      env: { HOME: home },
    });
    expect(status.code).toBe(0);
    expect(status.stderr).toBe("");
    const json = JSON.parse(status.stdout);
    expect(json).toMatchObject({ auth: "host managed", model_source: "fake" });
    expect(json).not.toHaveProperty("auth_help");
    expect(provider.requestCount()).toBe(0);
  }, TIMEOUT);

  test("rejects malformed auth mode before provider I/O or profile writes", async () => {
    const settings = readFileSync(settingsPath, "utf8");
    const result = await runReirin(["--auth-mode=host_managed", "ask", "--json", "--no-save", "Do nothing."], {
      cwd: workspace,
      env: { HOME: home },
      timeoutMs: TIMEOUT,
    });
    expect(result.code).toBe(1);
    expect(result.stdout).toBe("");
    expect(result.stderr).toBe("reirin: --auth-mode must be local or host-managed\n");
    expect(provider.requestCount()).toBe(0);
    expect(readFileSync(settingsPath, "utf8")).toBe(settings);
  }, TIMEOUT);
});
