import { describe, expect, test } from "bun:test";
import { copyFileSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { REPO_ROOT, runReirin, type ReirinRunResult } from "../evals/eval-helpers";
import { completion, toolCompletion } from "./fixtures/chat-completions";
import {
  advertisedTools,
  chatToolResult,
  createConfiguredRoutesFixture,
  MAIN_MODEL,
  responsesText,
  VISION_MODEL,
  type Protocol,
} from "./fixtures/configured-routes";

const TIMEOUT = 30_000;
const IMAGE_FIXTURE = join(REPO_ROOT, "tests/e2e/fixtures/placeholder-logo.png");
const VISION_RESULT = JSON.stringify({
  images: [{ image_id: 1, status: "ok", summary: "REIRIN logo in a square mark", visible_text: ["REIRIN LOGO"], details: ["square layout"] }],
});

type AskJson = { output: string; tool_calls: Array<{ name: string; status: string }> };

function parseAsk(result: ReirinRunResult): AskJson {
  if (result.code !== 0) throw new Error(`reirin ask failed (${result.code}): ${result.stdout}\n${result.stderr}`);
  return JSON.parse(result.stdout.trim()) as AskJson;
}

describe("look through the configured vision_model", () => {
  test.each([
    ["openai-chat-completions", "/vision/v1/chat/completions"],
    ["openai-responses", "/vision/v1/responses"],
  ] as const)("images to a text-only main model route to a %s vision_model", async (protocol: Protocol, endpoint) => {
    const f = createConfiguredRoutesFixture({
      settings: { tool_call_mode: "native" },
      main: (body, index) => index === 0
        ? toolCompletion(body.model, "look", { image_ids: [1], focus: "describe the image" }, "look_call_1")
        : completion(body.model, "final image answer"),
      vision: {
        protocol,
        respond: body => protocol === "openai-responses" ? responsesText(VISION_RESULT) : completion(body.model, VISION_RESULT),
      },
    });
    try {
      const imagePath = join(f.workspace, "logo.png");
      copyFileSync(IMAGE_FIXTURE, imagePath);
      const imageBase64 = readFileSync(imagePath).toString("base64");
      const json = parseAsk(await runReirin(["ask", "--json", "--no-save", "--image", imagePath, "Describe the attached image."], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT }));
      expect(json.output).toBe("final image answer");
      expect(json.tool_calls).toContainEqual({ name: "look", status: "success" });
      expect(f.requests.unexpected).toEqual([]);

      // Pending attachments allow only look. Once settled, ordinary tools return.
      expect(f.requests.main).toHaveLength(2);
      const first = JSON.stringify(f.requests.main[0].body);
      expect(advertisedTools(f.requests.main[0].body)).toEqual(["look"]);
      const followupTools = advertisedTools(f.requests.main[1].body);
      expect(followupTools).toContain("find_tool");
      for (const name of ["ask_model", "llm", "capability_search", "vision"]) {
        expect(followupTools).not.toContain(name);
      }
      expect(first).toContain("[Image #1]");
      expect(first).not.toContain(imageBase64);
      expect(first).not.toContain(imagePath);
      expect(f.requests.main.every(request => request.body.model === MAIN_MODEL)).toBe(true);

      // The vision_model receives the image payload through its own adapter.
      expect(f.requests.vision).toHaveLength(1);
      const vision = f.requests.vision[0];
      expect(vision.path).toBe(endpoint);
      expect(vision.authorization).toBe("Bearer vision-provider-token");
      expect(vision.body.model).toBe(VISION_MODEL);
      const visionWire = JSON.stringify(vision.body);
      expect(visionWire).toContain(`data:image/png;base64,${imageBase64}`);
      expect(visionWire).toContain(protocol === "openai-responses" ? '"type":"input_image"' : '"type":"image_url"');
      expect(visionWire).toContain("reirin_vision_evidence");
      expect(visionWire).not.toContain(imagePath);

      // The extracted evidence reaches the main model as the look tool result.
      const result = chatToolResult(f.requests.main[1].body, "look_call_1");
      expect(result).toContain("REIRIN LOGO");
      expect(JSON.stringify(f.requests.main[1].body)).not.toContain(imageBase64);
    } finally { f.close(); }
  }, TIMEOUT);

  test("without vision_model images to a text-only main model fail before any provider request", async () => {
    const f = createConfiguredRoutesFixture({ main: body => completion(body.model, "cannot see images") });
    try {
      expect(f.settings.vision_model).toBeUndefined();
      const imagePath = join(f.workspace, "logo.png");
      copyFileSync(IMAGE_FIXTURE, imagePath);
      const args = ["--no-save", "--image", imagePath, "Describe the attached image."];

      const text = await runReirin(["ask", ...args], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT });
      expect(text.code).toBe(1);
      expect(text.stdout).toBe("");
      expect(text.stderr).toBe("reirin: SubscriptionNativeImageUnavailable\n");

      const json = await runReirin(["ask", "--json", ...args], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT });
      expect(json.code).toBe(1);
      expect(JSON.parse(json.stdout.trim())).toMatchObject({ output: "", exit_code: 1, tool_calls: [], error: "SubscriptionNativeImageUnavailable" });

      expect(f.requests.main).toEqual([]);
      expect(f.requests.vision).toEqual([]);
      expect(f.requests.unexpected).toEqual([]);
    } finally { f.close(); }
  }, TIMEOUT);
});
