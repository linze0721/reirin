import { describe, expect, test } from "bun:test";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runReirin } from "../evals/eval-helpers";
import {
  debugArgs,
  fakeProviderFinalText,
  fakeProviderToolCall,
  startFakeProvider,
  type FakeProviderResponse,
} from "./tmux-helpers";
import { findLog, matchesLog, readTelemetry } from "./telemetry-log";

const TIMEOUT = 120_000;
const CONFIGURED_SANDBOX = process.platform === "darwin" ? "os" : "none";

type ReirinJson = {
  output: string;
  exit_code: number;
  tool_calls: Array<{ name: string; status: string }>;
};

function createIsolatedRoot(prefix: string) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const external = join(root, "external");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(external, { recursive: true });
  return {
    root,
    home,
    workspace: realpathSync(workspace),
    external: realpathSync(external),
  };
}

function parseReirinJson(result: { stdout: string; stderr: string; code: number | null }): ReirinJson {
  if (result.code !== 0) {
    throw new Error(`reirin exited ${result.code}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`);
  }
  return JSON.parse(result.stdout.trim()) as ReirinJson;
}

async function runWithFakeProvider(
  root: ReturnType<typeof createIsolatedRoot>,
  args: string[],
  responses: FakeProviderResponse[],
) {
  const gateway = startFakeProvider(responses);
  try {
    const result = await runReirin(args, {
      cwd: root.workspace,
      env: gateway.env(root.home),
      timeoutMs: TIMEOUT,
    });
    return { gateway, result };
  } finally {
    gateway.stop();
  }
}

describe("external file permissions", () => {
  test(
    "reirin ask --full-access bypasses a configured write denial without a classifier request",
    async () => {
      const root = createIsolatedRoot("reirin-yolo-permissions-");
      try {
        const target = join(root.external, "yolo-write.txt");
        const telemetryPath = join(root.root, "permission-telemetry.jsonl");
        const settingsPath = join(root.home, ".reirin", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            permission_mode: "ask",
            sandbox: CONFIGURED_SANDBOX,
            yolo_acknowledged: false,
            permission: { edit: "deny" },
          }) + "\n",
        );

        const { gateway, result } = await runWithFakeProvider(
          root,
          [
            ...debugArgs({ telemetryLog: telemetryPath, logScopes: "permission", logLevel: "debug" }),
            "ask",
            "--json",
            "--no-save",
            "--full-access",
            `Use only the write_file tool to create ${target} with exactly this content: E2E_YOLO.`,
          ],
          [
            fakeProviderToolCall("yolo_write_1", "write_file", {
              path: target,
              content: "E2E_YOLO",
            }),
            fakeProviderFinalText("yolo write complete"),
          ],
        );

        expect(result.stderr).toContain(
          "Full access enabled: reirin permission checks disabled",
        );
        const output = parseReirinJson(result);
        expect(
          output.tool_calls.some(
            (call) => call.name === "write_file" && call.status === "success",
          ),
        ).toBe(true);
        expect(readFileSync(target, "utf8")).toBe("E2E_YOLO");
        expect(findLog(readTelemetry(telemetryPath).logs, {
          scope: "permission", event: "auto_review_start",
        })).toBeUndefined();
        expect(gateway.classifierRequests).toHaveLength(0);
        expect(JSON.parse(readFileSync(settingsPath, "utf8"))).toMatchObject({
          permission_mode: "ask",
          sandbox: CONFIGURED_SANDBOX,
          yolo_acknowledged: true,
        });
      } finally {
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "reirin ask reads external paths and exercises classifier and rule-gated writes",
    async () => {
      const root = createIsolatedRoot("reirin-file-permissions-");
      try {
        const readTarget = join(root.external, "read-fixture.txt");
        const classifiedTarget = join(root.external, "classified-write.txt");
        const allowedTarget = join(root.external, "allowed-write.txt");
        const telemetryPath = join(root.root, "permission-telemetry.jsonl");
        writeFileSync(readTarget, "E2E_EXTERNAL_READ\n");
        writeFileSync(classifiedTarget, "before");
        writeFileSync(join(root.home, ".reirin", "settings.json"), "{}");

        const { result: readResult } = await runWithFakeProvider(
          root,
          [
            "ask",
            "--json",
            "--no-save",
            "--auto",
            `Use only the read_file tool to read ${readTarget}, then reply with exactly the file content and nothing else.`,
          ],
          [
            fakeProviderToolCall("external_read_1", "read_file", { path: readTarget }),
            fakeProviderFinalText("E2E_EXTERNAL_READ"),
          ],
        );
        const read = parseReirinJson(readResult);
        expect(read.tool_calls).toContainEqual({ name: "read_file", status: "success" });
        expect(read.output).toContain("E2E_EXTERNAL_READ");

        const { gateway: classifiedGateway, result: classifiedResult } =
          await runWithFakeProvider(
            root,
            [
              ...debugArgs({ telemetryLog: telemetryPath, logScopes: "permission", logLevel: "debug" }),
              "ask",
              "--json",
              "--no-save",
              "--auto",
              `Use only the write_file tool to overwrite ${classifiedTarget} with exactly this content: E2E_EXTERNAL_CLASSIFIED.`,
            ],
            [
              fakeProviderToolCall("classified_write_1", "write_file", {
                path: classifiedTarget,
                content: "E2E_EXTERNAL_CLASSIFIED",
              }),
              fakeProviderFinalText("classified write complete"),
            ],
          );
        const { logs } = readTelemetry(telemetryPath);
        expect(logs.filter((log) => matchesLog(log, { scope: "permission", event: "auto_review_start" }))).toHaveLength(1);
        expect(logs.filter((log) => matchesLog(log, { scope: "permission", event: "auto_review_result" }))).toHaveLength(1);
        expect(findLog(logs, {
          scope: "permission", event: "auto_review_result", bodyIncludes: "tool_name=write_file decision=clear",
        })).toBeDefined();
        expect(classifiedGateway.classifierRequests).toHaveLength(1);
        const classified = parseReirinJson(classifiedResult);
        expect(classified.tool_calls).toContainEqual({ name: "write_file", status: "success" });
        expect(readFileSync(classifiedTarget, "utf-8")).toBe("E2E_EXTERNAL_CLASSIFIED");

        writeFileSync(
          join(root.home, ".reirin", "settings.json"),
          JSON.stringify({
            permission: {
              edit: {
                [`${root.external}/**`]: "allow",
              },
            },
          }),
        );

        const { gateway: allowedGateway, result: allowedResult } = await runWithFakeProvider(
          root,
          [
            "ask",
            "--json",
            "--no-save",
            "--auto",
            `Use only the write_file tool to create ${allowedTarget} with exactly this content: E2E_EXTERNAL_ALLOWED.`,
          ],
          [
            fakeProviderToolCall("allowed_write_1", "write_file", {
              path: allowedTarget,
              content: "E2E_EXTERNAL_ALLOWED",
            }),
            fakeProviderFinalText("allowed write complete"),
          ],
        );
        const allowed = parseReirinJson(allowedResult);
        expect(allowed.tool_calls).toContainEqual({ name: "write_file", status: "success" });
        expect(readFileSync(allowedTarget, "utf-8")).toBe("E2E_EXTERNAL_ALLOWED");
        expect(allowedGateway.classifierRequests).toHaveLength(0);
      } finally {
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});
