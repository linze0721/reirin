import { afterEach, describe, expect, test } from "bun:test";
import {
  copyFileSync,
  mkdirSync,
  mkdtempSync,
  realpathSync,
  rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  HAS_LIVE_PROVIDER,
  REPO_ROOT,
  buildEvalProcessEnv,
  installLiveProviderSettings,
  runReirin,
  type ReirinRunResult,
  type HeadlessResult,
} from "./eval-helpers";
import { findLog, readTelemetry } from "../e2e/telemetry-log";

// Live gate: E2E_LIVE_SETTINGS must select a provider that declares
// these model ids in `model_metadata` (Kimi with supports_vision, GLM without,
// the probe id absent). The GLM look fallback cases require `vision_model`
// pointing to a model that supports image input.
const TIMEOUT = 180_000;
const KIMI_MODEL = "moonshotai/kimi-k3";
const GLM_MODEL = "zai/glm-5.2-fast";
const UNKNOWN_MODEL = "unknown/reirin-vision-capability-probe-not-real";
const IMAGE_FIXTURE = join(REPO_ROOT, "tests/e2e/fixtures/favicon.png");

type Root = {
  root: string;
  home: string;
  workspace: string;
  tracePath: string;
};

const roots: string[] = [];

afterEach(() => {
  for (const root of roots.splice(0)) {
    rmSync(root, { recursive: true, force: true });
  }
});

function createRoot(name: string): Root {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `${name}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace);
  roots.push(root);
  return {
    root,
    home,
    workspace: realpathSync(workspace),
    tracePath: join(root, "telemetry.jsonl"),
  };
}

function runVisionAsk(root: Root, model: string, args: string[]): Promise<ReirinRunResult> {
  installLiveProviderSettings(root.home);
  return runReirin([
    "--log-level", "debug", "--log-scopes", "agent,gateway,catalog,tool",
    "--telemetry-log", root.tracePath,
    "ask", "--full-access", "--json", "--no-save", "--no-color", ...args,
  ], {
    cwd: root.workspace,
    env: buildEvalProcessEnv(root.home, model),
    timeoutMs: TIMEOUT,
  });
}

type AskJson = HeadlessResult & { final_output?: string };

function parseResult(result: ReirinRunResult): AskJson {
  expect(result.timedOut, result.processStateAtTimeout).toBe(false);
  expect(result.signal).toBeNull();
  return JSON.parse(result.stdout.trim()) as AskJson;
}

function normalizedLetters(output: string): string {
  return output.toLowerCase().replace(/[^a-z]/g, "");
}

function successfulLookCalls(json: HeadlessResult) {
  return json.tool_calls.filter(
    (call) => call.name === "look" && call.status === "success",
  );
}

describe.skipIf(!HAS_LIVE_PROVIDER)("eval: live Vision capability routing", () => {
  test(
    "Kimi reads native image input while look remains unavailable",
    async () => {
      const root = createRoot("reirin-live-native-vision");
      const imagePath = join(root.workspace, "glyph.png");
      copyFileSync(IMAGE_FIXTURE, imagePath);

      const result = await runVisionAsk(root, KIMI_MODEL, [
        "--image", imagePath,
        "Read the two white Latin letters shown on the black background. Reply with those two letters only.",
      ]);

      const json = parseResult(result);
      expect(result.code, result.stderr).toBe(0);
      expect(json.exit_code).toBe(0);
      expect(json.model).toBe(KIMI_MODEL);
      expect(normalizedLetters(json.final_output || json.output)).toBe("reirin");
      expect(json.tool_calls.filter((call) => call.name === "look")).toEqual([]);

      const { logs } = readTelemetry(root.tracePath);
      expect(findLog(logs, { scope: "gateway", bodyIncludes: "model catalog lookup outcome=ready_hit model=moonshotai/kimi-k3" })).toBeDefined();
      expect(findLog(logs, { scope: "agent", event: "vision_policy" })?.body).toMatch(/image_support=native route=native mode=unavailable/);
      expect(findLog(logs, { scope: "tool", event: "execution_result", bodyIncludes: "name=look result_kind=model_output" })).toBeUndefined();
    },
    TIMEOUT,
  );

  test(
    "GLM uses required look for attached image input",
    async () => {
      const root = createRoot("reirin-live-required-vision");
      const imagePath = join(root.workspace, "glyph.png");
      copyFileSync(IMAGE_FIXTURE, imagePath);

      const result = await runVisionAsk(root, GLM_MODEL, [
        "--image", imagePath,
        "Read the two white Latin letters shown on the black background. Reply with those two letters only.",
      ]);

      const json = parseResult(result);
      expect(result.code, result.stderr).toBe(0);
      expect(json.exit_code).toBe(0);
      expect(json.model).toBe(GLM_MODEL);
      expect(normalizedLetters(json.final_output || json.output)).toBe("reirin");
      expect(successfulLookCalls(json)).toHaveLength(1);

      const { logs } = readTelemetry(root.tracePath);
      expect(findLog(logs, { scope: "gateway", bodyIncludes: "model catalog lookup outcome=ready_hit model=zai/glm-5.2-fast" })).toBeDefined();
      expect(findLog(logs, { scope: "agent", event: "vision_policy", bodyIncludes: "image_support=non_native route=fallback mode=required" })).toBeDefined();
      expect(findLog(logs, { scope: "agent", event: "vision_policy", bodyIncludes: "image_support=non_native route=fallback mode=optional" })).toBeDefined();
      expect(findLog(logs, { scope: "tool", event: "execution_result", bodyIncludes: "name=look result_kind=model_output" })).toBeDefined();
    },
    TIMEOUT,
  );

  test(
    "GLM exposes optional look for a workspace image path",
    async () => {
      const root = createRoot("reirin-live-optional-vision");
      const imagePath = join(root.workspace, "glyph.png");
      copyFileSync(IMAGE_FIXTURE, imagePath);

      const result = await runVisionAsk(root, GLM_MODEL, [
        `Call look to inspect the image file at ${imagePath}. Read the two white Latin letters and reply with those letters only.`,
      ]);

      const json = parseResult(result);
      expect(result.code, result.stderr).toBe(0);
      expect(json.exit_code).toBe(0);
      expect(json.model).toBe(GLM_MODEL);
      expect(normalizedLetters(json.final_output || json.output)).toBe("reirin");
      expect(successfulLookCalls(json)).toHaveLength(1);

      const { logs } = readTelemetry(root.tracePath);
      expect(findLog(logs, { scope: "agent", event: "vision_policy", bodyIncludes: "image_support=non_native route=fallback mode=optional" })).toBeDefined();
      expect(findLog(logs, { scope: "agent", event: "vision_policy", bodyIncludes: "mode=required" })).toBeUndefined();
      expect(findLog(logs, { scope: "tool", event: "execution_result", bodyIncludes: "name=look result_kind=model_output" })).toBeDefined();
    },
    TIMEOUT,
  );

  test(
    "unknown model capability rejects image input after a real catalog lookup",
    async () => {
      const root = createRoot("reirin-live-unknown-vision");
      const imagePath = join(root.workspace, "glyph.png");
      copyFileSync(IMAGE_FIXTURE, imagePath);

      const result = await runVisionAsk(root, UNKNOWN_MODEL, ["--image", imagePath, "Read the image."]);

      const json = parseResult(result);
      expect(result.code).toBe(1);
      expect(json.exit_code).toBe(1);
      expect(json.model).toBe(UNKNOWN_MODEL);
      expect(json.error).toContain("ModelImageCapabilityUnavailable");

      const { logs } = readTelemetry(root.tracePath);
      expect(findLog(logs, { scope: "gateway", bodyIncludes: `model catalog lookup outcome=missing_entry model=${UNKNOWN_MODEL}` })).toBeDefined();
      expect(findLog(logs, { scope: "agent", event: "vision_policy" })?.body).toMatch(/image_support=unknown route=unavailable mode=unavailable/);
      expect(findLog(logs, { scope: "agent", event: "provider_admitted" })).toBeUndefined();
    },
    TIMEOUT,
  );
});
