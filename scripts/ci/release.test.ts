import { afterEach, beforeAll, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { mkdir, mkdtemp, readFile, realpath, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { checkPrivateReleaseRepository, publishNightly, releaseTargets, type NightlyConfig, type ReleaseTarget } from "./release";

const repositoryRoot = resolve(import.meta.dir, "../..");
const roots: string[] = [];
const servers: { stop(): void }[] = [];
afterEach(async () => {
  for (const server of servers.splice(0)) server.stop();
  for (const root of roots.splice(0)) await rm(root, { recursive: true, force: true });
});
function object(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("Expected fixture object");
  return value as Record<string, unknown>;
}

type StoredRelease = { id: number; tag_name: string; draft: boolean };
type StoredAsset = { id: number; name: string; size: number; bytes: Buffer };
type ReleaseMutation = { tag_name: string; target_commitish: string; draft?: boolean; prerelease?: boolean; body?: string };
type ApiRequest = { method: string; path: string; body?: ReleaseMutation };
type GiteaFixture = { serverUrl: string; requests: ApiRequest[]; releases: Map<number, StoredRelease>; assets: Map<number, StoredAsset[]>; tags: Map<string, { id: string; commit: { sha: string } }>; oldBytes: Buffer; publicCommit: string };
function releaseMutation(value: unknown): ReleaseMutation {
  const body = object(value);
  if (typeof body.tag_name !== "string" || typeof body.target_commitish !== "string" || (body.draft !== undefined && typeof body.draft !== "boolean")) throw new Error("Invalid release mutation");
  return { tag_name: body.tag_name, target_commitish: body.target_commitish, ...(body.draft === undefined ? {} : { draft: body.draft }),
    ...(body.prerelease === undefined ? {} : { prerelease: Boolean(body.prerelease) }), ...(typeof body.body === "string" ? { body: body.body } : {}) };
}
// Compilation and Gitea are substituted; archives, hashes and cutover are real.
function gitea(options: { privateSource?: boolean; publicDestination?: boolean; metadataCommit?: string; corruptDownload?: boolean; failUpload?: boolean; failPublish?: boolean; ambiguousPublish?: boolean } = {}) {
  const requests: ApiRequest[] = [];
  const publicCommit = options.metadataCommit ?? "c".repeat(40), oldCommit = "d".repeat(40);
  const releases = new Map<number, StoredRelease>([[1, { id: 1, tag_name: "nightly", draft: false }]]);
  const oldBytes = Buffer.from("retained previous nightly asset");
  const assets = new Map<number, StoredAsset[]>([[1, [{ id: 100, name: "old-nightly.tar.gz", size: oldBytes.length, bytes: oldBytes }]]]);
  const tags = new Map<string, { id: string; commit: { sha: string } }>([["nightly", { id: "old-nightly-ref", commit: { sha: oldCommit } }]]);
  let nextRelease = 2, nextAsset = 101;
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(request) {
    const url = new URL(request.url), path = url.pathname;
    const item: typeof requests[number] = { method: request.method, path }; requests.push(item);
    const source = path.startsWith("/api/v1/repos/owner/source");
    if (request.headers.get("Authorization") !== `token ${source ? "source-token" : "release-token"}`) return new Response(null, { status: 401 });
    if (path === "/api/v1/repos/owner/source") return Response.json({ private: options.privateSource !== false, full_name: "owner/source", default_branch: "main" });
    const root = "/api/v1/repos/owner/releases";
    if (path === root) return Response.json({ private: options.publicDestination === false, full_name: "owner/releases", default_branch: "main" });
    if (path === `${root}/branches/main`) return Response.json({ name: "main", commit: { id: publicCommit } });
    const download = /^\/attachments\/(\d+)$/.exec(path);
    if (download) {
      const asset = [...assets.values()].flat().find(asset => asset.id === Number(download[1]));
      if (!asset) return new Response(null, { status: 404 });
      const bytes = Buffer.from(asset.bytes);
      if (options.corruptDownload && asset.id !== 100) bytes[0] ^= 1;
      return new Response(bytes);
    }
    if (path === `${root}/releases` && request.method === "POST") {
      const body = releaseMutation(await request.json()); item.body = body;
      const release = { id: nextRelease++, tag_name: body.tag_name, draft: body.draft ?? false };
      releases.set(release.id, release); assets.set(release.id, []);
      if (!tags.has(body.tag_name)) tags.set(body.tag_name, { id: `tag-${release.id}`, commit: { sha: body.target_commitish } });
      return Response.json(release, { status: 201 });
    }
    const releaseByTag = path.startsWith(`${root}/releases/tags/`) ? decodeURIComponent(path.slice(`${root}/releases/tags/`.length)) : undefined;
    if (releaseByTag !== undefined) {
      const release = [...releases.values()].find(value => value.tag_name === releaseByTag);
      return release ? Response.json(release) : new Response(null, { status: 404 });
    }
    const tag = path.startsWith(`${root}/tags/`) ? decodeURIComponent(path.slice(`${root}/tags/`.length)) : undefined;
    if (tag !== undefined) {
      if (request.method === "DELETE") { tags.delete(tag); return new Response(null, { status: 204 }); }
      const value = tags.get(tag); return value ? Response.json(value) : new Response(null, { status: 404 });
    }
    const assetPath = new RegExp(`^${root}/releases/(\\d+)/assets$`).exec(path);
    if (assetPath) {
      const id = Number(assetPath[1]), entries = assets.get(id);
      if (!entries) return new Response(null, { status: 404 });
      if (request.method === "POST") {
        if (options.failUpload) return new Response(null, { status: 500 });
        const attachment = (await request.formData()).get("attachment");
        if (!(attachment instanceof Blob)) return new Response(null, { status: 400 });
        const bytes = Buffer.from(await attachment.arrayBuffer());
        entries.push({ id: nextAsset++, name: url.searchParams.get("name")!, size: bytes.length, bytes });
        // A committed upload can still have an ambiguous HTTP response. The
        // publisher must reconcile the inventory rather than upload it twice.
        return new Response(null, { status: 500 });
      }
      return Response.json(entries.map(asset => ({ id: asset.id, name: asset.name, size: asset.size, browser_download_url: `${url.origin}/attachments/${asset.id}` })));
    }
    const releasePath = new RegExp(`^${root}/releases/(\\d+)$`).exec(path);
    if (releasePath) {
      const id = Number(releasePath[1]), release = releases.get(id);
      if (!release) return new Response(null, { status: 404 });
      if (request.method === "DELETE") { releases.delete(id); assets.delete(id); return new Response(null, { status: 204 }); }
      if (request.method === "PATCH") {
        const body = releaseMutation(await request.json()); item.body = body;
        if (body.draft === false && options.failPublish) return new Response(null, { status: 500 });
        release.tag_name = body.tag_name ?? release.tag_name; release.draft = body.draft ?? release.draft;
        tags.set(release.tag_name, { id: `tag-${id}`, commit: { sha: body.target_commitish } });
        if (body.draft === false && options.ambiguousPublish) return new Response(null, { status: 500 });
      }
      return Response.json(release);
    }
    return new Response(null, { status: 404 });
  } });
  servers.push({ stop: () => server.stop(true) });
  return { serverUrl: server.url.origin, requests, releases, assets, tags, oldBytes, publicCommit };
}

let binaryFixtures: Record<string, string> | undefined;
function binaries() {
  if (!binaryFixtures) binaryFixtures = JSON.parse(execFileSync("python3", ["-c", `import base64,json
from scripts.tests.test_release_archive import executable
print(json.dumps({target:base64.b64encode(executable(target)).decode() for target in ${JSON.stringify([...releaseTargets])}}))`], { cwd: repositoryRoot, encoding: "utf8" }));
  return binaryFixtures!;
}
function fixture(serverUrl: string): NightlyConfig {
  return { serverUrl, repository: "owner/source", token: "source-token", releaseRepository: "owner/releases", releaseToken: "release-token",
    commit: execFileSync("git", ["rev-parse", "HEAD"], { cwd: repositoryRoot, encoding: "utf8" }).trim(), runId: "42", ref: "refs/heads/main", repositoryRoot };
}
const nativeHost = process.platform === "darwin" && process.arch === "arm64";
let nativeFixture: Buffer | undefined;
// Compile the native smoke fixture once, outside any single test's timeout.
beforeAll(async () => {
  if (!nativeHost) return;
  const root = await realpath(await mkdtemp(join(tmpdir(), "release-native-fixture-"))); roots.push(root);
  const source = join(root, "version.zig"), output = join(root, "version");
  await writeFile(source, 'const std = @import("std"); pub fn main(init: std.process.Init) !void { try std.Io.File.stdout().writeStreamingAll(init.io, "test-version\\n"); }');
  execFileSync("zig", ["build-exe", source, "-O", "ReleaseSafe", "-fstrip", `-femit-bin=${output}`]);
  nativeFixture = await readFile(output);
}, 120_000);
async function buildFixture(target: ReleaseTarget, prefix: string, taint?: string) {
  expect((await stat(resolve(prefix, ".."))).mode & 0o777).toBe(0o700);
  await mkdir(join(prefix, "bin"), { recursive: true });
  let bytes = Buffer.from(binaries()[target], "base64");
  if (nativeHost && target === "aarch64-macos") bytes = nativeFixture!;
  if (taint) bytes = Buffer.concat([bytes, Buffer.from(taint)]);
  const suffix = target.includes("windows") ? ".exe" : "";
  for (const product of ["reirin", "reirin-computer"]) await writeFile(join(prefix, "bin", `${product}${suffix}`), bytes);
  await writeFile(join(prefix, "bin", "reirin.pdb"), "never packaged");
}
function publish(config: NightlyConfig, buildTarget = buildFixture) {
  return publishNightly(config, { buildTarget, ...(!nativeHost ? { skipNativeSmokeForTests: true } : {}) });
}
function expectOldNightly(remote: GiteaFixture, retained = false) {
  const previous = remote.releases.get(1)!;
  expect(previous.draft).toBe(false);
  expect(previous.tag_name).toMatch(retained ? /^nightly-previous-1-/ : /^nightly$/);
  expect(remote.assets.get(1)).toEqual([{ id: 100, name: "old-nightly.tar.gz", size: remote.oldBytes.length, bytes: remote.oldBytes }]);
  expect(remote.requests.some(request => request.method === "DELETE" && request.path.endsWith("/releases/1"))).toBe(false);
}

describe("nightly publication trust boundaries and transaction", () => {
  test("source stays private and destination is a separate public repository", async () => {
    const remote = gitea(), config = fixture(remote.serverUrl);
    await expect(publish({ ...config, releaseRepository: config.repository })).rejects.toThrow("separate public");
    const exposed = gitea({ privateSource: false });
    await expect(publish({ ...config, serverUrl: exposed.serverUrl })).rejects.toThrow("API-confirmed private repository");
    const hidden = gitea({ publicDestination: false });
    await expect(publish({ ...config, serverUrl: hidden.serverUrl })).rejects.toThrow("public release-only repository");
    expect([...remote.requests, ...exposed.requests, ...hidden.requests].every(request => request.method === "GET")).toBe(true);
  });
  test("public metadata cannot point at the private source commit", async () => {
    const config = fixture(gitea().serverUrl), remote = gitea({ metadataCommit: config.commit });
    await expect(publish({ ...config, serverUrl: remote.serverUrl })).rejects.toThrow("must not be the private source commit");
    expect(remote.requests.every(request => request.method === "GET")).toBe(true);
  });
  test("preflight requires nightly, the default branch and the checked-out commit", async () => {
    const config = fixture(gitea().serverUrl);
    await checkPrivateReleaseRepository({ ...config, event: "nightly" });
    await expect(checkPrivateReleaseRepository({ ...config, event: "tag" })).rejects.toThrow("Only nightly");
    await expect(checkPrivateReleaseRepository({ ...config, event: "nightly", ref: "refs/heads/untrusted" })).rejects.toThrow("default branch");
    await expect(checkPrivateReleaseRepository({ ...config, event: "nightly", commit: "0".repeat(40) })).rejects.toThrow("does not match");
  });
  test("source and release credentials stay separate", async () => {
    const remote = gitea(), config = fixture(remote.serverUrl);
    await expect(publish({ ...config, releaseToken: config.token })).rejects.toThrow("HTTP 401");
    await expect(publish({ ...config, token: config.releaseToken })).rejects.toThrow("HTTP 401");
    expect(remote.requests.every(request => request.method === "GET")).toBe(true);
  });
  test("non-native hosts require the explicit test-only smoke bypass", async () => {
    if (nativeHost) return;
    await expect(publishNightly(fixture(gitea().serverUrl), { buildTarget: buildFixture })).rejects.toThrow("macOS arm64 host");
  });
  test.each(["repository", "temporary"])("%s path leakage fails the real archive audit before any release mutation", async path => {
    const remote = gitea(), config = fixture(remote.serverUrl);
    await expect(publish(config, (target, prefix) => buildFixture(target, prefix, path === "repository" ? config.repositoryRoot : resolve(prefix, "..")))).rejects.toThrow();
    expect(remote.requests.every(request => request.method === "GET")).toBe(true); expectOldNightly(remote);
  });
  test("nightly builds all targets with source hashes and publishes only the complete audited draft", async () => {
    const remote = gitea({ ambiguousPublish: true }), config = fixture(remote.serverUrl), built: string[] = [];
    let temporary = "";
    await publish(config, async (target, prefix) => { built.push(target); temporary = resolve(prefix, ".."); await buildFixture(target, prefix, `${config.commit}\n${config.commit.slice(0, 12)}`); });
    await expect(stat(temporary)).rejects.toMatchObject({ code: "ENOENT" });
    expect(built).toEqual([...releaseTargets]);
    const published = [...remote.releases.values()].find(value => value.id !== 1 && value.tag_name === "nightly")!;
    expect(published.draft).toBe(false);
    const attachments = remote.assets.get(published.id)!;
    expect(attachments).toHaveLength(9);
    expect(attachments.map(asset => asset.name).sort()).toEqual([...releaseTargets.flatMap(target => ["reirin", "reirin-computer"].map(product => `${product}-nightly-${target}.${target.includes("windows") ? "zip" : "tar.gz"}`)), "SHA256SUMS"].sort());
    const inventories = object(JSON.parse(execFileSync("python3", ["-c", `import base64,io,json,sys,tarfile,zipfile
inventories = {}
for name, encoded in json.load(sys.stdin).items():
    stream = io.BytesIO(base64.b64decode(encoded))
    if name.endswith(".zip"):
        with zipfile.ZipFile(stream) as archive:
            inventories[name] = archive.namelist()
    else:
        with tarfile.open(fileobj=stream, mode="r:gz") as archive:
            inventories[name] = archive.getnames()
print(json.dumps(inventories))`], {
      encoding: "utf8", input: JSON.stringify(Object.fromEntries(attachments.filter(asset => asset.name !== "SHA256SUMS").map(asset => [asset.name, asset.bytes.toString("base64")]))),
    })));
    for (const target of releaseTargets) {
      const suffix = target.includes("windows") ? ".exe" : "", extension = target.includes("windows") ? "zip" : "tar.gz";
      const bundle = target === "aarch64-macos" ? ["reirin-computer.app/Contents/Info.plist", "reirin-computer.app/Contents/MacOS/reirin-computer"] : [];
      expect(inventories[`reirin-nightly-${target}.${extension}`]).toEqual([`reirin${suffix}`, `reirin-computer${suffix}`, ...bundle, "LICENSE", "THIRD_PARTY_NOTICES.md"]);
      expect(inventories[`reirin-computer-nightly-${target}.${extension}`]).toEqual([`reirin-computer${suffix}`, ...bundle, "LICENSE", "THIRD_PARTY_NOTICES.md"]);
    }
    expect(remote.tags.get("nightly")!.commit.sha).toBe(remote.publicCommit);
    const candidate = remote.requests.filter(request => request.method !== "GET")[0].body!;
    expect(candidate.draft).toBe(true);
    expect(candidate.prerelease).toBe(true);
    const sourceVersion = config.commit.slice(0, 12);
    const bodyLines = candidate.body!.split("\n");
    expect(bodyLines[0]).toBe(`version: ${sourceVersion}`);
    expect(bodyLines[0]).toMatch(/^version: [0-9a-f]{12}$/);
    expect(bodyLines[1]).toBe(`Nightly build ${sourceVersion}. macOS arm64 products smoke-tested; Linux and Windows cross-compiled and archive-audited.`);
    expect(bodyLines).toHaveLength(2);
    expect(candidate.target_commitish).toBe(remote.publicCommit);
    expect(candidate.target_commitish.slice(0, 12)).not.toBe(sourceVersion);
    expect(remote.requests.filter(request => request.method === "POST" && request.path.endsWith("/assets"))).toHaveLength(9);
    expect(remote.requests.filter(request => request.path.startsWith("/attachments/"))).toHaveLength(9);
    expect(JSON.stringify(remote.requests)).not.toContain(config.commit);
    expect(attachments.some(asset => /private|symbols|\.pdb|manifest\.json/.test(asset.name))).toBe(false);
    expectOldNightly(remote, true);
  });
  test.each(["upload", "download", "publish"])("failed %s never publishes partial assets and retains previous nightly", async failure => {
    const remote = gitea({ failUpload: failure === "upload", corruptDownload: failure === "download", failPublish: failure === "publish" }), config = fixture(remote.serverUrl);
    await expect(publish(config)).rejects.toThrow();
    expect([...remote.releases.values()].filter(value => value.id !== 1).every(value => value.draft)).toBe(true);
    expectOldNightly(remote, failure === "publish");
    if (failure !== "publish") expect(remote.tags.get("nightly")!.id).toBe("old-nightly-ref");
  });
});
