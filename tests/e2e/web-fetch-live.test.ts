import { describe, expect, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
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
} from "./tmux-helpers";
import { readTelemetry } from "./telemetry-log";

const TIMEOUT = 60_000;
const LIVE_URL = "https://example.com/";
const LIVE_ROBOTS_URL = "https://vercel.com/robots.txt";
const LIVE_BINARY_URL =
  "https://www.w3.org/WAI/ER/tests/xhtml/testfiles/resources/pdf/dummy.pdf";

function outerWebFetchCall(url = LIVE_URL) {
  return fakeProviderToolCall("fetch_live_1", "web_fetch", { url });
}

function createIsolatedRoot(domains = ["example.com"]) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-web-fetch-live-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".reirin", "settings.json"),
    JSON.stringify({
      permission: {
        web_fetch: Object.fromEntries(domains.map((domain) => [`domain:${domain}`, "allow"])),
      },
    }),
  );
  return { root, home, workspace: realpathSync(workspace) };
}

describe.skipIf(process.env.E2E_WEB_FETCH_LIVE !== "1")("live web_fetch public URL", () => {
  // These mutable endpoints are operational probes, not deterministic HTTP
  // framing proof. The transport/framing contract is covered by Zig fixtures.
  test(
    "robots endpoint returns non-empty content through the fresh binary",
    async () => {
      const root = createIsolatedRoot(["vercel.com"]);
      const telemetryPath = join(root.root, "robots-telemetry.jsonl");
      const gateway = startFakeProvider([
        outerWebFetchCall(LIVE_ROBOTS_URL),
        fakeProviderFinalText("Final: robots endpoint fetched successfully."),
      ]);
      try {
        const result = await runReirin(
          ["ask", "--auto", "--json", "--no-save", `Fetch ${LIVE_ROBOTS_URL} exactly once.`,
            ...debugArgs({ telemetryLog: telemetryPath, logScopes: "tool", logLevel: "debug" })],
          {
            cwd: root.workspace,
            env: gateway.env(root.home),
            timeoutMs: TIMEOUT,
          },
        );

        if (result.code !== 0) {
          throw new Error(
            `reirin exited ${result.code}\nstdout: ${result.stdout.slice(-4000)}\nstderr: ${result.stderr.slice(-4000)}`,
          );
        }
        const json = JSON.parse(result.stdout.trim()) as {
          output: string;
          tool_calls: Array<{
            name: string;
            status: string;
            web_fetch?: {
              url: string;
              bytes: number;
              status: number;
            };
          }>;
        };
        const fetches = json.tool_calls.filter((call) => call.name === "web_fetch");
        expect(fetches).toHaveLength(1);
        if (fetches[0].status !== "success") {
          const telemetry = readTelemetry(telemetryPath);
          throw new Error(
            `web_fetch probe failed\nstdout: ${result.stdout.slice(-4000)}\nstderr: ${result.stderr.slice(-4000)}\ntelemetry: ${JSON.stringify(telemetry).slice(-8000)}`,
          );
        }
        expect(fetches[0].status).toBe("success");
        expect(fetches[0].web_fetch?.url).toBe(LIVE_ROBOTS_URL);
        expect(fetches[0].web_fetch?.status).toBe(200);
        expect(fetches[0].web_fetch?.bytes).toBeGreaterThan(0);
        expect(json.tool_calls.every((call) => call.name === "web_fetch")).toBe(true);
        expect(result.stderr).toContain("Fetching ");
        expect(result.stderr).toContain("Converting ");
        expect(result.stderr).not.toContain("Extracting ");
        expect(result.stderr).not.toContain("panic");
        expect(result.stderr).not.toContain("abort");
        expect(result.stderr).not.toContain("python");
        expect(result.stderr).not.toContain("curl");
        expect(gateway.requests).toHaveLength(2);
        expect(json.output).toContain("robots endpoint");

        console.log(
          `[live-web-fetch-probe] label=robots url=${fetches[0].web_fetch!.url} bytes=${fetches[0].web_fetch!.bytes}`,
        );
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "authorized public HTML URL reports progress and cache metadata",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeProvider([
        outerWebFetchCall(),
        outerWebFetchCall(),
        fakeProviderFinalText("Final: Example Domain was fetched and cached."),
      ]);
      try {
        const result = await runReirin(
          ["ask", "--auto", "--json", "--no-save", "Fetch and then refetch https://example.com/."],
          {
            cwd: root.workspace,
            env: gateway.env(root.home),
            timeoutMs: TIMEOUT,
          },
        );

        if (result.code !== 0) {
          throw new Error(
            `reirin exited ${result.code}\nstdout: ${result.stdout.slice(-4000)}\nstderr: ${result.stderr.slice(-4000)}`,
          );
        }
        const json = JSON.parse(result.stdout.trim()) as {
          output: string;
          tool_calls: Array<{
            name: string;
            status: string;
            web_fetch?: {
              url: string;
              bytes: number;
              status: number;
              duration_ms: number;
              cache_hit: boolean;
              artifact: string;
            };
          }>;
        };
        const fetches = json.tool_calls.filter((call) => call.name === "web_fetch");
        expect(fetches).toHaveLength(2);
        expect(fetches[0].status).toBe("success");
        expect(fetches[0].web_fetch?.url).toBe(LIVE_URL);
        expect(fetches[0].web_fetch?.status).toBe(200);
        expect(fetches[0].web_fetch?.bytes).toBeGreaterThan(0);
        expect(fetches[0].web_fetch?.cache_hit).toBe(false);
        expect(fetches[1].status).toBe("success");
        expect(fetches[1].web_fetch?.cache_hit).toBe(true);
        expect(fetches[1].web_fetch?.artifact).toBe("none");
        expect(result.stderr).toContain("Fetching ");
        expect(result.stderr).toContain("Converting ");
        expect(result.stderr).not.toContain("Extracting ");
        expect(gateway.requests).toHaveLength(3);
        expect(gateway.requests[2].body).toContain("<cache_hit>true</cache_hit>");
        expect(json.output).toContain("Example Domain");

        console.log(
          `[live-web-fetch] url=${fetches[0].web_fetch!.url} bytes=${fetches[0].web_fetch!.bytes} first_cache_hit=${fetches[0].web_fetch!.cache_hit} second_cache_hit=${fetches[1].web_fetch!.cache_hit}`,
        );
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "authorized public binary URL stores a durable artifact without raw bytes in session JSON",
    async () => {
      const root = createIsolatedRoot(["www.w3.org"]);
      const gateway = startFakeProvider([
        outerWebFetchCall(LIVE_BINARY_URL),
        fakeProviderFinalText("Final: PDF artifact metadata was recorded."),
      ]);
      try {
        const result = await runReirin(
          ["ask", "--auto", "--json", "Fetch the public PDF artifact."],
          {
            cwd: root.workspace,
            env: gateway.env(root.home),
            timeoutMs: TIMEOUT,
          },
        );

        if (result.code !== 0) {
          throw new Error(
            `reirin exited ${result.code}\nstdout: ${result.stdout.slice(-4000)}\nstderr: ${result.stderr.slice(-4000)}`,
          );
        }
        const json = JSON.parse(result.stdout.trim()) as {
          session_id: string;
          tool_calls: Array<{
            name: string;
            status: string;
            web_fetch?: {
              url: string;
              bytes: number;
              status: number;
              duration_ms: number;
              cache_hit: boolean;
              artifact: string;
            };
          }>;
        };
        const fetch = json.tool_calls.find((call) => call.name === "web_fetch");
        expect(fetch?.status).toBe("success");
        expect(fetch?.web_fetch?.url).toBe(LIVE_BINARY_URL);
        expect(fetch?.web_fetch?.status).toBe(200);
        expect(fetch?.web_fetch?.bytes).toBeGreaterThan(0);
        expect(fetch?.web_fetch?.cache_hit).toBe(false);
        expect(fetch?.web_fetch?.artifact).toBe("stored");

        const sessionDir = join(root.home, ".reirin", "sessions", json.session_id);
        const artifactDir = join(sessionDir, "artifacts", "web-fetch");
        expect(existsSync(artifactDir)).toBe(true);
        const files = readdirSync(artifactDir).filter((name) => name.startsWith("artifact-"));
        expect(files).toHaveLength(1);
        const artifactPath = join(artifactDir, files[0]!);
        const artifactBytes = readFileSync(artifactPath);
        expect(artifactBytes.length).toBe(fetch!.web_fetch!.bytes);
        expect(artifactBytes.subarray(0, 5).toString()).toBe("%PDF-");

        const artifactBase64Prefix = artifactBytes.toString("base64").slice(0, 16);
        const sessionJson = readFileSync(join(sessionDir, "session.json"), "utf8");
        expect(sessionJson).not.toContain("%PDF-");
        expect(sessionJson).not.toContain(artifactBase64Prefix);
        expect(sessionJson).not.toContain("Store the file and summarize safe metadata only.");
        const sessionEvents = readFileSync(join(sessionDir, "events.jsonl"), "utf8");
        expect(sessionEvents).not.toContain("%PDF-");
        expect(sessionEvents).not.toContain(artifactBase64Prefix);
        expect(sessionEvents).not.toContain("Store the file and summarize safe metadata only.");
        const detail = await runReirin(["session", "--id", json.session_id, "--json"], {
          cwd: root.workspace,
          env: gateway.env(root.home),
          timeoutMs: TIMEOUT,
        });
        expect(detail.code).toBe(0);
        expect(detail.stderr).toBe("");
        expect(detail.stdout).toContain(files[0]!);
        expect(detail.stdout).toContain("<artifact_handle>");
        expect(detail.stdout).not.toContain("%PDF-");
        expect(detail.stdout).not.toContain(artifactBase64Prefix);
        expect(detail.stdout).not.toContain("Store the file and summarize safe metadata only.");
        expect(result.stderr).toContain("Fetching ");
        expect(result.stderr).toContain("Converting ");
        expect(result.stderr).not.toContain("Extracting ");
        expect(gateway.requests).toHaveLength(2);

        console.log(
          `[live-web-fetch-binary] url=${fetch!.web_fetch!.url} bytes=${fetch!.web_fetch!.bytes} artifact=${files[0]}`,
        );
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});
