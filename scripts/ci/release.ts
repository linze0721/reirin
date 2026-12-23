#!/usr/bin/env bun
/** Build, smoke, audit and transactionally publish the fixed nightly channel.
 * Source API reads and public release writes use separate credentials.
 * Public tags target the release repository's metadata HEAD, not the source SHA.
 * Failed cutovers retain the previous release and its attachments under a backup tag.
 */
import { execFileSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { constants } from "node:fs";
import { appendFile, chmod, mkdir, mkdtemp, open, readdir, realpath, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { releaseAssetParts } from "./release-assets";
export const releaseTargets = ["aarch64-macos", "x86_64-linux-gnu", "aarch64-linux-gnu", "x86_64-windows-gnu"] as const;
export type ReleaseTarget = typeof releaseTargets[number];
type ApiConfig = { serverUrl: string; repository: string; token: string };
export type NightlyConfig = ApiConfig & { releaseRepository: string; releaseToken: string; commit: string; runId: string; ref: string; repositoryRoot: string };
type NightlyOptions = {
  /** Tests may substitute compilation, but packaging and publication remain real. */
  buildTarget?: (target: ReleaseTarget, prefix: string) => Promise<void>;
  /** Only tests on a non-macOS-arm64 host may skip the native smoke. No CLI bypass. */
  skipNativeSmokeForTests?: boolean;
};
type Release = { id: number; tag_name: string; draft: boolean };
type Asset = { id: number; name: string; size: number; browser_download_url: string };
type Upload = { name: string; file: Blob; sha256: string };

function requiredEnv(name: string): string {
  const value = process.env[name];
  if (!value) throw new Error(`${name} is required`);
  return value;
}
function object(value: unknown, label: string): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error(`Invalid Gitea ${label}`);
  return value as Record<string, unknown>;
}
function release(value: unknown): Release {
  const item = object(value, "release");
  if (!Number.isSafeInteger(item.id) || (item.id as number) <= 0 || typeof item.tag_name !== "string" || typeof item.draft !== "boolean") {
    throw new Error("Gitea returned an invalid release identity");
  }
  return item as Release;
}
function api(config: ApiConfig) {
  const server = new URL(config.serverUrl);
  const local = ["127.0.0.1", "localhost", "[::1]"].includes(server.hostname);
  if ((server.protocol !== "https:" && !(local && server.protocol === "http:")) || server.username || server.password || server.search || server.hash || server.pathname !== "/") {
    throw new Error("GITEA_SERVER_URL must be an HTTPS origin (loopback HTTP is allowed for tests)");
  }
  const parts = config.repository.split("/");
  if (parts.length !== 2 || parts.some(part => !/^[A-Za-z0-9_.-]+$/.test(part))) throw new Error("GITEA_REPOSITORY must be owner/repo");
  if (!config.token) throw new Error("GITEA_TOKEN is required");
  const root = `${server.origin}/api/v1/repos/${parts.map(encodeURIComponent).join("/")}`;
  const headers = { Authorization: `token ${config.token}`, Accept: "application/json", "User-Agent": "Mozilla/5.0" };
  async function request(path: string, method = "GET", body?: unknown, expected = 200) {
    const response = await fetch(`${root}${path}`, { method, headers: { ...headers, ...(body === undefined ? {} : { "Content-Type": "application/json" }) },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }), signal: AbortSignal.timeout(120_000) });
    if (response.status !== expected) throw new Error(`Gitea ${method} ${path} failed (HTTP ${response.status})`);
    return expected === 204 ? undefined : response.json();
  }
  async function privateRepository() {
    const repo = object(await request(""), "repository");
    if (repo.private !== true || repo.full_name !== config.repository || typeof repo.default_branch !== "string" || !repo.default_branch) {
      throw new Error("Release artifacts require an API-confirmed private repository with the expected full_name");
    }
    return repo;
  }
  async function publicRepository() {
    const repo = object(await request(""), "release repository");
    if (repo.private !== false || repo.full_name !== config.repository || typeof repo.default_branch !== "string" || !repo.default_branch) throw new Error("Release destination must be the expected public release-only repository");
    return repo;
  }
  async function metadataHead() {
    const repo = await publicRepository();
    const branch = object(await request(`/branches/${encodeURIComponent(String(repo.default_branch))}`), "public metadata branch");
    const commit = object(branch.commit, "public metadata commit").id;
    if (typeof commit !== "string" || !/^[a-f0-9]{40,64}$/.test(commit)) throw new Error("Public metadata branch lacks a full commit ID");
    return commit;
  }
  async function assets(id: number): Promise<Asset[]> {
    const all: Asset[] = [];
    for (let page = 1; ; page += 1) {
      const values = await request(`/releases/${id}/assets?page=${page}&limit=50`);
      if (!Array.isArray(values)) throw new Error("Gitea returned an invalid attachment inventory");
      all.push(...values as Asset[]);
      if (values.length < 50) return all;
    }
  }
  return { server, root, headers, request, privateRepository, publicRepository, metadataHead, assets };
}

/** Validate the private source checkout before building or publishing. */
export async function checkPrivateReleaseRepository(config: ApiConfig & { event: string; commit: string; ref: string; repositoryRoot: string }): Promise<void> {
  const remote = api(config);
  const repo = await remote.privateRepository();
  if (!/^[a-f0-9]{40,64}$/.test(config.commit)) throw new Error("Expected a full source commit SHA");
  if (config.event !== "nightly") throw new Error("Only nightly release events are supported");
  if (config.ref !== `refs/heads/${repo.default_branch}`) throw new Error("Nightly publishing is restricted to the default branch");
  const actual = execFileSync("git", ["rev-parse", "HEAD"], { cwd: config.repositoryRoot, encoding: "utf8" }).trim();
  if (actual !== config.commit) throw new Error("Checked-out source does not match the workflow commit");
}

async function responseDigest(response: Response) {
  if (!response.ok || !response.body) throw new Error(`Gitea attachment download failed (HTTP ${response.status})`);
  const hash = createHash("sha256");
  let size = 0;
  for await (const chunk of response.body) { hash.update(chunk); size += chunk.length; }
  return { sha256: hash.digest("hex"), size };
}
async function snapshotBytes(path: string): Promise<Buffer> {
  if (await realpath(path) !== path) throw new Error("Publication snapshot input contains a symlink");
  const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW);
  try {
    const before = await file.stat({ bigint: true });
    if (!before.isFile() || before.size <= 0n) throw new Error("Publication snapshot requires a nonempty regular file");
    const bytes = await file.readFile();
    const after = await file.stat({ bigint: true });
    if (before.dev !== after.dev || before.ino !== after.ino || before.size !== after.size || before.mtimeNs !== after.mtimeNs || before.ctimeNs !== after.ctimeNs || BigInt(bytes.length) !== before.size) throw new Error("Publication input changed while snapshotting");
    return bytes;
  } finally { await file.close(); }
}

/** Cross-build every target, execute only native macOS products, then publish audited bytes. */
export async function publishNightly(config: NightlyConfig, options: NightlyOptions = {}): Promise<void> {
  if (!/^[a-f0-9]{40,64}$/.test(config.commit) || !/^[0-9]+$/.test(config.runId)) throw new Error("Full source SHA and numeric run ID are required");
  if (!config.releaseRepository || config.releaseRepository.toLowerCase() === config.repository.toLowerCase()) throw new Error("A separate public REIRIN_RELEASE_REPOSITORY is required");
  if (!config.releaseToken) throw new Error("REIRIN_RELEASE_TOKEN is required");
  const nativeHost = process.platform === "darwin" && process.arch === "arm64";
  if (options.skipNativeSmokeForTests && nativeHost) throw new Error("Native smoke cannot be skipped on macOS arm64");
  if (!nativeHost && !options.skipNativeSmokeForTests) throw new Error("Nightly publishing requires a macOS arm64 host");
  await checkPrivateReleaseRepository({ ...config, event: "nightly" });
  const sourceApi = api(config);
  const remote = api({ ...config, repository: config.releaseRepository, token: config.releaseToken });
  const publicCommit = await remote.metadataHead();
  if (publicCommit === config.commit) throw new Error("Public metadata HEAD must not be the private source commit");
  const temporary = await realpath(await mkdtemp(join(tmpdir(), "reirin-nightly-")));
  await chmod(temporary, 0o700);
  try {
    if (process.env.GITHUB_ENV) await appendFile(process.env.GITHUB_ENV, `CI_NIGHTLY_ROOT=${temporary}\n`);
    const snapshot = join(temporary, "stage");
    const trustedLegal = join(temporary, "trusted-legal");
    const auditedPackages = join(temporary, "audited-packages");
    await mkdir(trustedLegal, { mode: 0o700 });
    await mkdir(auditedPackages, { mode: 0o700 });
    const legalBytes = new Map<string, Buffer>();
    for (const name of ["LICENSE", "THIRD_PARTY_NOTICES.md"]) {
      const bytes = execFileSync("git", ["show", `${config.commit}:${name}`], { cwd: config.repositoryRoot, stdio: ["ignore", "pipe", "pipe"] });
      if (!bytes.length) throw new Error("Trusted committed legal file is empty");
      legalBytes.set(name, bytes);
      await writeFile(join(trustedLegal, name), bytes, { flag: "wx", mode: 0o400 });
    }
    for (const target of releaseTargets) {
      const prefix = join(temporary, `${target}-prefix`);
      if (options.buildTarget) await options.buildTarget(target, prefix);
      else execFileSync("zig", ["build", "-Doptimize=ReleaseSafe", `-Dtarget=${target}`, "--prefix", prefix], { cwd: config.repositoryRoot, stdio: "inherit" });
      const suffix = target.includes("windows") ? ".exe" : "";
      const directory = join(snapshot, target);
      await mkdir(directory, { recursive: true, mode: 0o700 });
      for (const [name, bytes] of legalBytes) await writeFile(join(directory, name), bytes, { flag: "wx", mode: 0o400 });
      for (const product of ["reirin", "reirin-computer"]) {
        const name = `${product}${suffix}`;
        await writeFile(join(directory, name), await snapshotBytes(join(prefix, "bin", name)), { flag: "wx", mode: 0o500 });
      }
    }
    if (nativeHost) {
      const home = join(temporary, "smoke-home");
      await mkdir(home, { mode: 0o700 });
      for (const product of ["reirin", "reirin-computer"]) {
        const output = execFileSync(join(snapshot, "aarch64-macos", product), ["--version"], {
          cwd: temporary, env: { HOME: home, TMPDIR: temporary, PATH: "/usr/bin:/bin" }, timeout: 30_000,
          stdio: ["ignore", "pipe", "pipe"],
        });
        if (!output.toString("utf8").trim()) throw new Error(`${product} native smoke returned an empty version`);
      }
    }
    const packages = join(temporary, "packages");
    const archiveScript = join(config.repositoryRoot, "scripts/ci/release_archive.py");
    const auditArgs = ["--trusted-legal-root", trustedLegal, "--forbid", config.repositoryRoot, "--forbid", temporary];
    execFileSync("python3", [archiveScript, "package", "nightly", "--output", packages, "--stage", snapshot, ...auditArgs], { cwd: config.repositoryRoot, stdio: "inherit" });
    const expected = [...releaseTargets.flatMap(target => ["reirin", "reirin-computer"].map(product =>
      `${product}-nightly-${target}.${target.includes("windows") ? "zip" : "tar.gz"}`)), "SHA256SUMS"].sort();
    const actual = (await readdir(packages)).sort();
    if (JSON.stringify(actual) !== JSON.stringify(expected)) throw new Error("Archive output differs from the eight approved release packages and checksum manifest");
    // Freeze complete package bytes before the final audit. Only these memory
    // snapshots may be hashed/uploaded; file-backed Bun.file slices would reopen
    // a TOCTOU between an archive audit and an eventual network upload.
    const frozen = new Map<string, Blob>();
    for (const name of expected) {
      const bytes = await snapshotBytes(join(packages, name));
      frozen.set(name, new Blob([bytes]));
      await writeFile(join(auditedPackages, name), bytes, { flag: "wx", mode: 0o400 });
    }
    execFileSync("python3", [archiveScript, "audit", "nightly", "--directory", auditedPackages, ...auditArgs], { cwd: config.repositoryRoot, stdio: "inherit" });
    await sourceApi.privateRepository();
    if (await remote.metadataHead() !== publicCommit) throw new Error("Public metadata HEAD changed during package verification");
    const uploads: Upload[] = [];
    for (const name of expected) for (const part of releaseAssetParts(name, frozen.get(name)!)) {
      uploads.push({ ...part, sha256: createHash("sha256").update(Buffer.from(await part.file.arrayBuffer())).digest("hex") });
    }
    const transaction = randomBytes(12).toString("hex");
    const candidateTag = `nightly-candidate-${transaction}`;
    // Drafts are private to repository writers; neither partial uploads nor
    // sensitive evidence are ever attached to an already published release.
    const candidate = release(await remote.request("/releases", "POST", {
      tag_name: candidateTag, target_commitish: publicCommit, name: "nightly",
      draft: true, prerelease: true, body: `version: ${config.commit.slice(0, 12)}\nNightly build ${config.commit.slice(0, 12)}. macOS arm64 products smoke-tested; Linux and Windows cross-compiled and archive-audited.`,
    }, 201));
    if (!candidate.draft || candidate.tag_name !== candidateTag) throw new Error("Gitea did not create the requested draft");
    const assetsPath = `/releases/${candidate.id}/assets`;
    for (const upload of uploads) {
      const body = new FormData();
      body.set("attachment", upload.file, upload.name);
      // No blind retry: proxy failures can follow a committed upload. Inventory
      // checks reconcile each response; the complete draft is downloaded once
      // and SHA-verified before any nightly tag or published release is changed.
      await fetch(`${remote.root}${assetsPath}?name=${encodeURIComponent(upload.name)}`, {
        method: "POST", headers: remote.headers, body, signal: AbortSignal.timeout(300_000),
      }).catch(() => undefined);
      await verifyAssets(false, upload.name);
    }
    await verifyAssets(true);
    await sourceApi.privateRepository();
    if (await remote.metadataHead() !== publicCommit) throw new Error("Public metadata HEAD changed before publication");

    async function verifyAssets(complete: boolean, requiredName?: string) {
      const assets = await remote.assets(candidate.id);
      if ((complete && assets.length !== uploads.length) || assets.length > uploads.length) throw new Error("Draft attachment inventory mismatch");
      const seen = new Set<string>();
      for (const asset of assets) {
        const wanted = uploads.find(upload => upload.name === asset.name);
        if (!wanted || seen.has(asset.name) || !Number.isSafeInteger(asset.id) || asset.size !== wanted.file.size) throw new Error("Unexpected, duplicate or truncated draft attachment");
        seen.add(asset.name);
        if (complete) {
          const url = new URL(asset.browser_download_url);
          if (url.origin !== remote.server.origin) throw new Error("Draft attachment URL does not belong to the Gitea origin");
          const actual = await responseDigest(await fetch(url, { headers: remote.headers, signal: AbortSignal.timeout(300_000) }));
          if (actual.size !== wanted.file.size || actual.sha256 !== wanted.sha256) throw new Error("Draft attachment SHA-256 mismatch");
        }
      }
      if (requiredName && !seen.has(requiredName)) throw new Error("Gitea did not retain the uploaded draft attachment");
    }

    {
      const previousResponse = await fetch(`${remote.root}/releases/tags/nightly`, { headers: remote.headers, signal: AbortSignal.timeout(120_000) });
      if (previousResponse.status !== 404) {
        if (previousResponse.status !== 200) throw new Error(`Gitea previous nightly lookup failed (HTTP ${previousResponse.status})`);
        const previous = release(await previousResponse.json());
        if (previous.draft || previous.id === candidate.id) throw new Error("Existing nightly is not a separate published release");
        // Preserve the old release ID and every attachment under a backup tag.
        // Gitea has no atomic fixed-tag swap: failures after this step can leave
        // the /tags/nightly endpoint temporarily unavailable, never partial.
        const oldTag = object(await remote.request("/tags/nightly"), "nightly tag");
        const oldCommit = object(oldTag.commit, "nightly tag commit").sha;
        if (typeof oldCommit !== "string" || !/^[a-f0-9]{40,64}$/.test(oldCommit) || oldCommit === config.commit) throw new Error("Previous nightly lacks a safe public metadata commit");
        const backup = `nightly-previous-${previous.id}-${transaction}`;
        for (const path of [`/tags/${backup}`, `/releases/tags/${backup}`]) {
          const response = await fetch(`${remote.root}${path}`, { headers: remote.headers, signal: AbortSignal.timeout(120_000) });
          if (response.status !== 404) throw new Error("Nightly backup identity must not already exist");
        }
        const oldAssets = await remote.assets(previous.id);
        const retained = release(await remote.request(`/releases/${previous.id}`, "PATCH", { tag_name: backup, target_commitish: publicCommit }));
        if (retained.draft || retained.id !== previous.id || retained.tag_name !== backup) throw new Error("Gitea did not preserve the previous nightly release");
        const retainedTag = object(await remote.request(`/tags/${backup}`), "retained nightly tag");
        if (object(retainedTag.commit, "retained nightly metadata commit").sha !== publicCommit) throw new Error("Retained nightly tag does not point at public metadata HEAD");
        const retainedAssets = await remote.assets(previous.id);
        const assetIdentity = (value: unknown) => {
          if (!Array.isArray(value)) throw new Error("Invalid retained nightly attachment inventory");
          return JSON.stringify(value.map(value => { const asset = object(value, "retained attachment"); return [asset.id, asset.name, asset.size]; }).sort((a, b) => Number(a[0]) - Number(b[0])));
        };
        if (assetIdentity(oldAssets) !== assetIdentity(retainedAssets)) throw new Error("Previous nightly attachments changed during retention");
        // Renaming the previous release can leave an orphan Git ref without the
        // tag database row needed by DELETE. A new EMPTY draft creates that row;
        // deleting that temporary release converts it to is_tag, then tag DELETE runs
        // synchronously. Never use git push deletion: its asynchronous tag-sync
        // worker can later turn the newly published nightly back into a draft.
        const temporaryRelease = release(await remote.request("/releases", "POST", { tag_name: "nightly", target_commitish: publicCommit, name: "nightly cutover", draft: true, prerelease: true }, 201));
        if (!temporaryRelease.draft || temporaryRelease.tag_name !== "nightly" || temporaryRelease.id === previous.id || temporaryRelease.id === candidate.id) throw new Error("Invalid temporary nightly release identity");
        const temporaryAssets = await remote.assets(temporaryRelease.id);
        if (!Array.isArray(temporaryAssets) || temporaryAssets.length) throw new Error("Temporary nightly release must have no attachments");
        const stillOld = object(await remote.request("/tags/nightly"), "pre-cutover nightly tag");
        if (object(stillOld.commit, "pre-cutover nightly commit").sha !== oldCommit || stillOld.id !== oldTag.id) throw new Error("Nightly tag changed outside the exclusive publisher");
        await remote.request(`/releases/${temporaryRelease.id}`, "DELETE", undefined, 204);
        await remote.request("/tags/nightly", "DELETE", undefined, 204);
        const removed = await fetch(`${remote.root}/tags/nightly`, { headers: remote.headers, signal: AbortSignal.timeout(120_000) });
        if (removed.status !== 404) throw new Error("Old nightly ref was not synchronously removed");
      } else {
        // A tag without its published release is not safe to overwrite.
        const tagResponse = await fetch(`${remote.root}/tags/nightly`, { headers: remote.headers, signal: AbortSignal.timeout(120_000) });
        if (tagResponse.status !== 404) throw new Error("A nightly tag exists without a published nightly release");
      }
    }
    if (await remote.metadataHead() !== publicCommit) throw new Error("Public metadata HEAD changed during release cutover");
    let published: Release;
    try {
      published = release(await remote.request(`/releases/${candidate.id}`, "PATCH", { tag_name: "nightly", target_commitish: publicCommit, draft: false }));
    } catch (error) {
      // A timeout can follow a committed publish. Observe the candidate ID; do
      // not delete it or the retained previous nightly on an ambiguous response.
      const observed = release(await remote.request(`/releases/${candidate.id}`));
      if (observed.draft || observed.tag_name !== "nightly") throw error;
      published = observed;
    }
    if (published.draft || published.tag_name !== "nightly" || published.id !== candidate.id) throw new Error("Gitea did not publish the complete candidate release");
    const publishedTag = object(await remote.request("/tags/nightly"), "published metadata tag");
    if (object(publishedTag.commit, "published metadata commit").sha !== publicCommit) throw new Error("Published release tag does not match public metadata HEAD");
    console.log(`Published nightly with ${uploads.length} hash-verified attachments`);
  } finally { await rm(temporary, { recursive: true, force: true }); }
}

if (import.meta.main) {
  const args = Bun.argv.slice(2);
  const first = args.shift();
  const options = new Map<string, string>();
  for (let index = 0; index < args.length; index += 2) {
    if (!args[index]?.startsWith("--") || !args[index + 1] || options.has(args[index])) throw new Error("Expected unique --name value arguments");
    options.set(args[index], args[index + 1]);
  }
  const config = { serverUrl: requiredEnv("GITEA_SERVER_URL"), repository: requiredEnv("GITEA_REPOSITORY"), token: requiredEnv("GITEA_TOKEN"), repositoryRoot: resolve(import.meta.dir, "../..") };
  if (first === "--check-private") {
    if (options.size !== 2 || !options.has("--event") || !options.has("--commit")) throw new Error("Usage: release.ts --check-private --event nightly --commit SHA");
    await checkPrivateReleaseRepository({ ...config, event: options.get("--event")!, commit: options.get("--commit")!, ref: requiredEnv("GITEA_REF") });
  } else {
    const names = ["--commit", "--run-id"];
    if (first !== "nightly" || options.size !== names.length || names.some(name => !options.has(name))) throw new Error("Usage: release.ts nightly --commit SHA --run-id ID");
    await publishNightly({ ...config, releaseRepository: requiredEnv("REIRIN_RELEASE_REPOSITORY"), releaseToken: requiredEnv("REIRIN_RELEASE_TOKEN"),
      commit: options.get("--commit")!, runId: options.get("--run-id")!, ref: requiredEnv("GITEA_REF") });
  }
}
