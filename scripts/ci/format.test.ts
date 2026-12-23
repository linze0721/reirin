import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const script = join(import.meta.dir, "format.ts");
const roots: string[] = [];
const zero = "0".repeat(40);
const typeLabels = [
  "type: bug", "type: feature", "type: improvement", "type: docs",
  "type: maintenance", "type: release", "type: security",
];

afterEach(() => {
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

interface CliResult {
  code: number;
  stdout: string;
  stderr: string;
}

async function cli(args: string[], cwd = import.meta.dir, env: Record<string, string> = {}): Promise<CliResult> {
  const child = Bun.spawn([process.execPath, script, ...args], {
    cwd,
    env: { ...process.env, ...env },
    stdout: "pipe",
    stderr: "pipe",
  });
  const [code, stdout, stderr] = await Promise.all([
    child.exited,
    new Response(child.stdout).text(),
    new Response(child.stderr).text(),
  ]);
  return { code, stdout, stderr };
}

function git(cwd: string, ...args: string[]) {
  const result = Bun.spawnSync(["git", ...args], {
    cwd,
    env: {
      ...process.env,
      GIT_CONFIG_NOSYSTEM: "1",
      GIT_CONFIG_GLOBAL: "/dev/null",
      GIT_AUTHOR_NAME: "Format test",
      GIT_AUTHOR_EMAIL: "format@example.test",
      GIT_COMMITTER_NAME: "Format test",
      GIT_COMMITTER_EMAIL: "format@example.test",
    },
    stdout: "pipe",
    stderr: "pipe",
  });
  if (result.exitCode !== 0) throw new Error(result.stderr.toString());
  return result.stdout.toString().trim();
}

function commit(cwd: string, subject: string) {
  git(cwd, "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", subject);
  return git(cwd, "rev-parse", "HEAD");
}

function repository() {
  const cwd = mkdtempSync(join(tmpdir(), "reirin-format-"));
  roots.push(cwd);
  git(cwd, "init", "-b", "main");
  commit(cwd, "[legacy] existing history");
  const base = commit(cwd, "legacy: existing main");
  git(cwd, "update-ref", "refs/remotes/origin/main", base);
  return { cwd, base };
}

async function event(cwd: string, name: string, payload: unknown, env: Record<string, string> = {}) {
  const path = join(cwd, "event.json");
  writeFileSync(path, JSON.stringify(payload));
  return cli(["event"], cwd, { ...env, GITHUB_EVENT_PATH: path, GITHUB_EVENT_NAME: name });
}

function expectPassed(result: CliResult) {
  expect(result.code).toBe(0);
  expect(result.stderr).toBe("");
  expect(result.stdout).toContain("Format checks passed");
}

describe("title", () => {
  test.each([
    "Restore feedback report file clipboard",
    "Address Windows shell startup",
    "Process terminal input",
    `Add ${"a".repeat(68)}`,
    `Add ${"界".repeat(68)}`,
  ])("accepts %s", async subject => {
    expectPassed(await cli(["title", subject]));
  });

  test.each([
    ["[bug] Restore clipboard", "bracket"],
    ["fix: Restore clipboard", "conventional"],
    ["Fix(ui)!: Restore clipboard", "conventional"],
    ["restore clipboard", "uppercase"],
    ["Restore clipboard.", "period"],
    [`Add ${"a".repeat(69)}`, "72"],
    [" Restore clipboard", "whitespace"],
    ["Restore  clipboard", "whitespace"],
    ["Restore\nclipboard", "single line"],
    ["Restore\tclipboard", "whitespace"],
    ["", "empty"],
    ["Added clipboard support", "imperative"],
    ["Fixing clipboard support", "imperative"],
    ["Restores clipboard support", "imperative"],
    ["This restores clipboard support", "imperative"],
  ])("rejects %s", async (subject, reason) => {
    const result = await cli(["title", subject]);
    expect(result.code).toBe(1);
    expect(result.stderr).toContain(reason);
  });
});

describe("labels", () => {
  test.each(typeLabels)("accepts %s with unrelated labels", async label => {
    expectPassed(await cli(["labels", "platform: windows", label]));
  });

  test.each([
    [],
    ["platform: windows"],
    ["type: bug", "type: feature"],
    ["type: bug", "type: bug"],
    ["type: unknown"],
    ["type: bug", "type: unknown"],
  ])("rejects missing, duplicate, or unknown type labels: %j", async (...labels) => {
    const result = await cli(["labels", ...labels]);
    expect(result.code).toBe(1);
    expect(result.stderr).toContain("exactly one");
  });
});

describe("range", () => {
  test("checks only commits beyond base and allows an empty range", async () => {
    const { cwd, base } = repository();
    const head = commit(cwd, "Restore clipboard");
    expectPassed(await cli(["range", base, head], cwd));
    expectPassed(await cli(["range", base, base], cwd));
  });

  test("checks every commit, not only the latest subject", async () => {
    const { cwd, base } = repository();
    const bad = commit(cwd, "[bug] Restore clipboard");
    const head = commit(cwd, "Restore Windows shell");
    const result = await cli(["range", base, head], cwd);
    expect(result.code).toBe(1);
    expect(result.stderr).toContain(bad);
    expect(result.stderr).toContain("bracket");
  });

  test("rejects an actual merge even with a valid subject", async () => {
    const { cwd, base } = repository();
    git(cwd, "checkout", "-b", "topic");
    commit(cwd, "Restore clipboard");
    git(cwd, "checkout", "main");
    commit(cwd, "Update shell configuration");
    git(cwd, "-c", "commit.gpgsign=false", "merge", "--no-ff", "topic", "-m", "Integrate clipboard changes");
    const head = git(cwd, "rev-parse", "HEAD");
    const result = await cli(["range", base, head], cwd);
    expect(result.code).toBe(1);
    expect(result.stderr).toContain(head);
    expect(result.stderr).toContain("merge commit");
  });

  test("fails loudly when a revision is missing", async () => {
    const { cwd, base } = repository();
    const result = await cli(["range", base, "missing-ref"], cwd);
    expect(result.code).toBe(1);
    expect(result.stderr).toContain("git");
  });
});

describe("push event", () => {
  test("uses before..after without inspecting historical main", async () => {
    const { cwd, base } = repository();
    const head = commit(cwd, "Restore clipboard");
    expectPassed(await event(cwd, "push", { before: base, after: head, ref: "refs/heads/main" }));
    const bad = commit(cwd, "fix: Restore clipboard");
    const result = await event(cwd, "push", { before: head, after: bad, ref: "refs/heads/main" });
    expect(result.code).toBe(1);
    expect(result.stderr).toContain("conventional");
  });

  test("compares a new branch to origin/main, not all history", async () => {
    const { cwd } = repository();
    git(cwd, "checkout", "-b", "topic");
    const head = commit(cwd, "Restore clipboard");
    expectPassed(await event(cwd, "push", { before: zero, after: head, ref: "refs/heads/topic" }));
    const bad = commit(cwd, "[bug] Restore shell");
    const result = await event(cwd, "push", { before: zero, after: bad, ref: "refs/heads/topic" });
    expect(result.code).toBe(1);
    expect(result.stderr).toContain("bracket");
  });

  test("checks only the tip on initial main creation", async () => {
    const { cwd } = repository();
    const head = commit(cwd, "Restore clipboard");
    expectPassed(await event(cwd, "push", { before: zero, after: head, ref: "refs/heads/main" }));
    const bad = commit(cwd, "[bug] Restore shell");
    const result = await event(cwd, "push", { before: zero, after: bad, ref: "refs/heads/main" });
    expect(result.code).toBe(1);
    expect(result.stderr).toContain("bracket");
  });

  test("accepts an initial root commit and ignores branch deletion", async () => {
    const cwd = mkdtempSync(join(tmpdir(), "reirin-format-root-"));
    roots.push(cwd);
    git(cwd, "init", "-b", "main");
    const head = commit(cwd, "Initialize repository");
    expectPassed(await event(cwd, "push", { before: zero, after: head, ref: "refs/heads/main" }));
    expectPassed(await event(cwd, "push", { before: head, after: zero, ref: "refs/heads/topic" }));
  });
});

describe("pull request event", () => {
  test("fetches current labels for opened, labeled, unlabeled, and edited actions", async () => {
    const { cwd, base } = repository();
    const head = commit(cwd, "Restore clipboard");
    const requests: { path: string; authorization: string | null; userAgent: string | null }[] = [];
    let labels = ["type: bug"];
    let status = 200;
    const server = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request) {
        const url = new URL(request.url);
        requests.push({
          path: url.pathname + url.search,
          authorization: request.headers.get("authorization"),
          userAgent: request.headers.get("user-agent"),
        });
        return Response.json(labels.map(name => ({ name })), { status });
      },
    });
    const env = {
      GITEA_SERVER_URL: `http://127.0.0.1:${server.port}`,
      GITEA_REPOSITORY: "owner/reirin",
      GITEA_TOKEN: "private-test-token",
    };
    const payload = {
      number: 12,
      pull_request: {
        title: "Restore clipboard",
        base: { sha: base },
        head: { sha: head },
        labels: [{ name: "type: unknown" }],
      },
    };
    try {
      for (const action of ["opened", "labeled", "edited"]) {
        expectPassed(await event(cwd, "pull_request", { ...payload, action }, env));
      }
      labels = [];
      const unlabeled = await event(cwd, "pull_request", { ...payload, action: "unlabeled" }, env);
      expect(unlabeled.code).toBe(1);
      expect(unlabeled.stderr).toContain("exactly one");
      labels = ["type: bug", "type: feature"];
      const duplicate = await event(cwd, "pull_request", { ...payload, action: "labeled" }, env);
      expect(duplicate.code).toBe(1);
      expect(duplicate.stderr).toContain("exactly one");
      labels = ["type: bug"];
      const edited = await event(cwd, "pull_request", {
        ...payload, action: "edited", pull_request: { ...payload.pull_request, title: "[bug] Restore clipboard" },
      }, env);
      expect(edited.code).toBe(1);
      expect(edited.stderr).toContain("bracket");
      const bad = commit(cwd, "fix: Restore clipboard");
      const badCommit = await event(cwd, "pull_request", {
        ...payload, pull_request: { ...payload.pull_request, head: { sha: bad } },
      }, env);
      expect(badCommit.code).toBe(1);
      expect(badCommit.stderr).toContain("conventional");
      status = 401;
      const unauthorized = await event(cwd, "pull_request", payload, env);
      expect(unauthorized.code).toBe(1);
      expect(unauthorized.stderr).toContain("401");
      expect(unauthorized.stderr).not.toContain(env.GITEA_TOKEN);
      expect(requests.length).toBeGreaterThanOrEqual(6);
      for (const request of requests) {
        expect(request.path).toBe("/api/v1/repos/owner/reirin/issues/12/labels");
        expect(request.authorization).toBe(`token ${env.GITEA_TOKEN}`);
        expect(request.userAgent).toBe("Mozilla/5.0");
      }
      const missingToken = await event(cwd, "pull_request", payload, { ...env, GITEA_TOKEN: "" });
      expect(missingToken.code).toBe(1);
      expect(missingToken.stderr).toContain("GITEA_TOKEN");
    } finally {
      server.stop(true);
    }
  });
});
