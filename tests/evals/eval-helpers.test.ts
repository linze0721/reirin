import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { buildEvalProcessEnv, cleanupIsolatedTestHome, createIsolatedTestHome, shouldLoadDotEnv } from "./eval-helpers";

describe("eval helpers", () => {
  test("prepares the eval HOME and passes the selected model through settings", () => {
    const home = createIsolatedTestHome();

    try {
      const env = buildEvalProcessEnv(home, "selected/model");

      expect(env.HOME).toBe(home);
      expect(env.NO_COLOR).toBe("1");
      expect(JSON.parse(readFileSync(join(home, ".reirin", "test.json"), "utf8"))).toEqual({
        skip_onboarding: true,
        disable_keychain: true,
        models_dev_url: "http://127.0.0.1:9/api.json",
        no_update_check: true,
      });
      expect(JSON.parse(readFileSync(join(home, ".reirin", "settings.json"), "utf8"))).toEqual({
        language: "en",
        model: "selected/model",
        notifications: { turn_end: false, attention_required: false, max: false },
        telemetry: { enabled: false },
      });
    } finally {
      cleanupIsolatedTestHome(home);
    }
  });

  test("does not load repository dotenv files in a hermetic run", () => {
    expect(shouldLoadDotEnv({ E2E_DISABLE_DOTENV: "1" })).toBe(false);
    expect(shouldLoadDotEnv({})).toBe(true);
  });
});
