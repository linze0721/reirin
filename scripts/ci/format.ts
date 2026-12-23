#!/usr/bin/env bun

const typeLabels: Record<string, true> = {
  "type: bug": true,
  "type: feature": true,
  "type: improvement": true,
  "type: docs": true,
  "type: maintenance": true,
  "type: release": true,
  "type: security": true,
};

// Reject common non-imperative openings without restricting valid verbs to a vocabulary.
// Nuanced English grammar still needs review.
const nonImperativeOpening = /^(?:I|We|It|This|These|The|A|An|There|Added|Adding|Adds|Fixed|Fixing|Fixes|Updated|Updating|Updates|Removed|Removing|Removes|Changed|Changing|Changes|Improved|Improving|Improves|Restored|Restoring|Restores|Refactored|Refactoring|Refactors|Implemented|Implementing|Implements|Enabled|Enabling|Enables|Disabled|Disabling|Disables|Resolved|Resolving|Resolves|Supported|Supporting|Supports)\b/;

function checkTitle(subject: string) {
  if (subject.length === 0) throw new Error("The subject must not be empty");
  if (/[\r\n\u2028\u2029]/u.test(subject)) throw new Error("The subject must be a single line");
  if (subject !== subject.trim() || /[^\S ]| {2}|[\u0000-\u001f\u007f]/u.test(subject)) {
    throw new Error("The subject must use clean whitespace: single spaces, no padding or control characters");
  }
  if (subject.startsWith("[")) throw new Error("Do not use a bracket prefix; put the type in a PR label");
  if (/^[a-z][\w-]*(?:\([^)]*\))?!?:/i.test(subject)) {
    throw new Error("Do not use a conventional prefix; write a clean imperative sentence");
  }
  if (!/^\p{Lu}/u.test(subject)) throw new Error("The subject must start with an uppercase letter");
  if (subject.endsWith(".")) throw new Error("The subject must not end with a period");
  if ([...subject].length > 72) throw new Error("The subject must be at most 72 characters");
  if (nonImperativeOpening.test(subject)) {
    throw new Error("Use an imperative opening verb, for example Restore rather than Restored");
  }
}

function checkLabels(labels: string[]) {
  const types = labels.filter(label => label.startsWith("type:"));
  if (types.length !== 1 || !Object.hasOwn(typeLabels, types[0]!)) {
    throw new Error(`A PR must have exactly one supported type label: ${Object.keys(typeLabels).join(", ")}; found ${types.join(", ") || "none"}`);
  }
}

function git(...args: string[]) {
  const result = Bun.spawnSync(["git", ...args], { stdout: "pipe", stderr: "pipe" });
  if (result.exitCode !== 0) {
    throw new Error(`git ${args.join(" ")} failed: ${result.stderr.toString().trim()}`);
  }
  return result.stdout.toString();
}

function revision(ref: string) {
  return git("rev-parse", "--verify", "--end-of-options", `${ref}^{commit}`).trim();
}

function checkCommits(revisions: string[]) {
  const fields = git("log", "--format=%H%x00%P%x00%s", "-z", ...revisions, "--").split("\0");
  fields.pop();
  for (let index = 0; index < fields.length; index += 3) {
    const sha = fields[index]!;
    const parents = fields[index + 1]!;
    const subject = fields[index + 2]!;
    if (parents.includes(" ")) throw new Error(`Commit ${sha} is a merge commit; use a linear history`);
    try {
      checkTitle(subject);
    } catch (error) {
      if (!(error instanceof Error)) throw error;
      throw new Error(`Commit ${sha}: ${error.message}`);
    }
  }
}

function checkRange(base: string, head: string) {
  checkCommits([`${revision(base)}..${revision(head)}`]);
}

function object(value: unknown, name: string): Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new Error(`${name} must be an object`);
  }
  return value as Record<string, unknown>;
}

function string(value: unknown, name: string): string {
  if (typeof value !== "string" || value.length === 0) throw new Error(`${name} must be a nonempty string`);
  return value;
}

function env(name: string) {
  return string(process.env[name], name);
}

function sha(value: unknown, name: string) {
  const result = string(value, name);
  if (!/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/i.test(result)) throw new Error(`${name} must be a full Git SHA`);
  return result;
}

async function pullRequestLabels(number: unknown) {
  if (typeof number !== "number" || !Number.isSafeInteger(number) || number < 1) {
    throw new Error("The pull request number must be a positive integer");
  }
  const url = new URL(env("GITEA_SERVER_URL"));
  if (!["http:", "https:"].includes(url.protocol) || url.username || url.password || url.search || url.hash) {
    throw new Error("GITEA_SERVER_URL must be an HTTP(S) server URL without credentials, query, or fragment");
  }
  const repository = env("GITEA_REPOSITORY");
  if (!/^[\w.-]+\/[\w.-]+$/.test(repository)) throw new Error("GITEA_REPOSITORY must be owner/repo");
  const token = env("GITEA_TOKEN");
  url.pathname = `${url.pathname.replace(/\/$/, "")}/api/v1/repos/${repository}/issues/${number}/labels`;
  const response = await fetch(url, {
    headers: {
      Authorization: `token ${token}`,
      Accept: "application/json",
      "User-Agent": "Mozilla/5.0",
    },
    redirect: "error",
  });
  if (!response.ok) throw new Error(`Gitea labels API returned HTTP ${response.status}`);
  const labels: unknown = await response.json();
  if (!Array.isArray(labels)) throw new Error("Gitea labels API must return an array");
  return labels.map((label: unknown) => string(object(label, "Gitea label").name, "Gitea label name"));
}

async function checkEvent() {
  const name = env("GITHUB_EVENT_NAME");
  const payload: unknown = await Bun.file(env("GITHUB_EVENT_PATH")).json();
  const event = object(payload, "Event");
  if (name === "pull_request") {
    const pr = object(event.pull_request, "pull_request");
    checkTitle(string(pr.title, "pull_request.title"));
    checkLabels(await pullRequestLabels(event.number));
    const base = object(pr.base, "pull_request.base");
    const head = object(pr.head, "pull_request.head");
    checkRange(sha(base.sha, "pull_request.base.sha"), sha(head.sha, "pull_request.head.sha"));
  } else if (name === "push") {
    const before = sha(event.before, "before");
    const after = sha(event.after, "after");
    if (/^0+$/.test(after)) return; // A deleted branch has no new commits.
    if (!/^0+$/.test(before)) {
      checkRange(before, after);
    } else if (string(event.ref, "ref") === "refs/heads/main") {
      // Initial main creation must not sweep imported historical commits.
      checkCommits(["-1", revision(after)]);
    } else {
      checkRange("refs/remotes/origin/main", after);
    }
  } else {
    throw new Error(`Unsupported event: ${name}; expected pull_request or push`);
  }
}

async function main() {
  const [command, ...args] = process.argv.slice(2);
  if (command === "title" && args.length === 1) {
    checkTitle(args[0]!);
  } else if (command === "labels") {
    checkLabels(args);
  } else if (command === "range" && args.length === 2) {
    checkRange(args[0]!, args[1]!);
  } else if (command === "event" && args.length === 0) {
    await checkEvent();
  } else {
    throw new Error("Usage: bun scripts/ci/format.ts title <subject> | labels <label>... | range <base> <head> | event");
  }
  console.log("Format checks passed");
}

try {
  await main();
} catch (error) {
  console.error(`format: ${error instanceof Error ? error.message : String(error)}`);
  process.exitCode = 1;
}
