import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { HAS_LIVE_PROVIDER, installLiveProviderSettings } from "../evals/eval-helpers";
import { TmuxSession, tmuxAvailable } from "./tmux-helpers";

const SKIP = !tmuxAvailable() || !HAS_LIVE_PROVIDER;
const TIMEOUT = 120_000;

let session: TmuxSession | null = null;

afterEach(async () => {
  if (session) { await session.kill(); session = null; }
});

describe.skipIf(SKIP)("tui: agent prompt", () => {
  test(
    "agent responds to a simple question",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "reirin-tui-agent-live-"));
      installLiveProviderSettings(home);
      session = await TmuxSession.create({ env: { HOME: home } });
      await session.waitForComposer(10_000);

      await session.sendText("What is 2+2? Reply with just the number.");

      const pane = await session.waitForText("4", 60_000);
      expect(pane).toContain("4");
    },
    TIMEOUT,
  );
});
