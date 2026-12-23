import { dlopen } from "bun:ffi";
import { afterEach, describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { chmod, copyFile, mkdir, mkdtemp, open, readFile, realpath, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { inheritedEnv, prepareTestHome, REIRIN_BIN, REPO_ROOT } from "../evals/eval-helpers";
import { debugArgs, FAKE_PROVIDER_ID, FAKE_PROVIDER_KEY, FAKE_PROVIDER_MODEL, fakeProviderSettings, TmuxSession, tmuxAvailable, writeTestConfig } from "./tmux-helpers";

const TIMEOUT = 60_000;
// The startup consent prompt's last choice; its presence means every choice is shown.
// The offer is a choice interaction; options use the question panel ordinals.
const SKIP_CHOICE = "3. Skip this version";
const nativeTarget = process.platform === "darwin" && process.arch === "arm64" ? "aarch64-macos"
  : process.platform === "linux" && process.arch === "x64" ? "x86_64-linux-gnu"
  : process.platform === "linux" && process.arch === "arm64" ? "aarch64-linux-gnu" : null;
const roots: string[] = [];
const servers: { stop(): void }[] = [];
let session: TmuxSession | null = null;

afterEach(async () => {
  if (session) { await session.kill(); session = null; }
  for (const server of servers.splice(0)) server.stop();
  for (const root of roots.splice(0)) await rm(root, { recursive: true, force: true });
});

function sha256(bytes: Uint8Array): string {
  return createHash("sha256").update(bytes).digest("hex");
}

/** Fixed USTAR metadata and gzip mtime, with real native executable payloads. */
function archive(entries: { name: string; bytes: Buffer; mode: number }[]): Uint8Array {
  const blocks: Buffer[] = [];
  for (const entry of entries) {
    const header = Buffer.alloc(512);
    const octal = (offset: number, width: number, value: number) => header.write(value.toString(8).padStart(width - 1, "0") + "\0", offset, width, "ascii");
    header.write(entry.name, 0, 100, "utf8");
    octal(100, 8, entry.mode); octal(108, 8, 0); octal(116, 8, 0);
    octal(124, 12, entry.bytes.length); octal(136, 12, 0);
    header.fill(0x20, 148, 156);
    header.write("0", 156, 1, "ascii");
    header.write("ustar\0", 257, 6, "ascii"); header.write("00", 263, 2, "ascii");
    const checksum = header.reduce((sum, byte) => sum + byte, 0);
    header.write(checksum.toString(8).padStart(6, "0") + "\0 ", 148, 8, "ascii");
    blocks.push(header, entry.bytes, Buffer.alloc((512 - entry.bytes.length % 512) % 512));
  }
  blocks.push(Buffer.alloc(1024));
  return Bun.gzipSync(Buffer.concat(blocks));
}

type UpdateSnapshot = {
  kind: "update";
  current_version: string;
  nightly_version: string | null;
  available: boolean;
  status: "available" | "up_to_date" | "installed" | "declined" | "error";
  installed: boolean;
  restart_required: boolean;
  error: string | null;
  code: string | null;
};

async function run(binary: string, args: string[], cwd: string, env: Record<string, string | undefined>) {
  // Async spawning is essential: the parent must continue serving fixture HTTP.
  const child = Bun.spawn([binary, ...args], { cwd, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
  // This watchdog bounds a real child process; fake timers cannot stop its I/O.
  const timer = setTimeout(() => child.kill("SIGKILL"), 30_000);
  try {
    const [stdout, stderr, exit] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
    return { stdout, stderr, exit };
  } finally { clearTimeout(timer); }
}

async function fixture(options: { corruptChecksum?: boolean; updateCheck?: boolean; noUpdateCheck?: boolean } = {}) {
  const root = await realpath(await mkdtemp(join(tmpdir(), "reirin-e2e-self-update-")));
  roots.push(root);
  const home = join(root, "home"), bin = join(home, ".reirin", "bin");
  const binary = join(bin, "reirin"), companion = join(bin, "reirin-computer");
  await mkdir(bin, { recursive: true });
  await copyFile(REIRIN_BIN, binary);
  await copyFile(join(dirname(REIRIN_BIN), "reirin-computer"), companion);
  await chmod(binary, 0o755); await chmod(companion, 0o755);
  const settings = fakeProviderSettings({
    providerDefinition: () => ({
      protocol: "openai-chat-completions", base_url: "http://127.0.0.1:9/v1",
      auth: { type: "bearer" },
      model_metadata: { [FAKE_PROVIDER_MODEL]: { context_window: 200_000 } },
    }),
  });
  await writeFile(join(home, ".reirin", "settings.json"), JSON.stringify({
    ...settings, update_check: options.updateCheck ?? true,
  }), { mode: 0o600 });
  await writeFile(join(home, ".reirin", "credentials.json"), JSON.stringify({
    providers: { [FAKE_PROVIDER_ID]: { api_key: FAKE_PROVIDER_KEY } },
  }), { mode: 0o600 });
  const original = await readFile(binary), originalCompanion = await readFile(companion);
  const entries = [
    { name: "reirin", bytes: original, mode: 0o755 },
    { name: "reirin-computer", bytes: originalCompanion, mode: 0o755 },
  ];
  if (process.platform === "darwin") {
    entries.push({ name: "reirin-computer.app/Contents/MacOS/reirin-computer", bytes: originalCompanion, mode: 0o755 });
    entries.push({ name: "reirin-computer.app/Contents/Info.plist", mode: 0o644, bytes: Buffer.from(
      '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>cc.reirin.computer</string><key>CFBundleExecutable</key><string>reirin-computer</string><key>CFBundlePackageType</key><string>APPL</string><key>LSUIElement</key><true/></dict></plist>',
    ) });
  }
  for (const name of ["LICENSE", "THIRD_PARTY_NOTICES.md"]) entries.push({ name, bytes: await readFile(join(REPO_ROOT, name)), mode: 0o644 });
  const bytes = archive(entries), archiveName = `reirin-nightly-${nativeTarget}.tar.gz`;
  const requests: { path: string; method: string; authorization: string | null; cookie: string | null }[] = [];
  let advertisedVersion = "000000000000";
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(request) {
    const url = new URL(request.url);
    requests.push({ path: url.pathname, method: request.method, authorization: request.headers.get("Authorization"), cookie: request.headers.get("Cookie") });
    if (url.pathname === "/api/v1/repos/somnus/reirin-releases/releases/tags/nightly") {
      return Response.json({ id: 1, tag_name: "nightly", draft: false, prerelease: true,
        target_commitish: "c".repeat(40),
        body: `version: ${advertisedVersion}\nNightly build ${advertisedVersion}. Offline native fixture.`,
        assets: [
          { id: 1, name: archiveName, size: bytes.length, browser_download_url: `${url.origin}/assets/${archiveName}` },
          { id: 2, name: "SHA256SUMS", browser_download_url: `${url.origin}/assets/SHA256SUMS` },
        ],
      });
    }
    if (url.pathname === `/assets/${archiveName}`) return new Response(new Blob([bytes as Uint8Array<ArrayBuffer>]));
    if (url.pathname === "/assets/SHA256SUMS") return new Response(`${options.corruptChecksum ? "0".repeat(64) : sha256(bytes)}  ${archiveName}\n`);
    return new Response("Unknown fixture route", { status: 404 });
  } });
  servers.push({ stop: () => server.stop(true) });
  writeTestConfig(home, {
    no_update_check: options.noUpdateCheck ?? false,
    update_base_url: server.url.origin,
    models_dev_url: `${server.url.origin}/models-dev.json`,
  });
  prepareTestHome(home);
  const env: Record<string, string | undefined> = {
    ...inheritedEnv(), HOME: home,
    HTTP_PROXY: undefined, HTTPS_PROXY: undefined, ALL_PROXY: undefined,
    http_proxy: undefined, https_proxy: undefined, all_proxy: undefined, NO_PROXY: "127.0.0.1", no_proxy: "127.0.0.1",
  };
  const versionResult = await run(binary, ["--version"], root, env);
  expect(versionResult.exit).toBe(0); expect(versionResult.stderr).toBe("");
  const current = versionResult.stdout.trim();
  expect(current).toMatch(/^[0-9a-f]{12}$/);
  advertisedVersion = current === "000000000000" ? "111111111111" : "000000000000";
  const available = advertisedVersion;
  const checks = () => requests.filter(request => request.path.endsWith("/releases/tags/nightly")).length;
  async function update(args: string[], expectedExit = 0) {
    const result = await run(binary, ["update", ...args, "--json"], root, env);
    expect(result.exit).toBe(expectedExit); expect(result.stderr).toBe("");
    expect(result.stdout.trim().split("\n")).toHaveLength(1);
    const snapshot = JSON.parse(result.stdout) as UpdateSnapshot;
    expect(snapshot.kind).toBe("update"); expect(snapshot.current_version).toBe(current);
    expect(requests.every(request => request.method === "GET" && request.authorization === null && request.cookie === null)).toBe(true);
    return snapshot;
  }
  async function start() {
    const stderrPath = join(root, `stderr-${checks()}.log`);
    await writeFile(stderrPath, "");
    session = await TmuxSession.create({ cmd: `'${binary.replaceAll("'", "'\\''")}'`, cwd: root, env, stderrPath, isolated: true });
    return { tui: session, stderrPath };
  }
  return { root, home, binary, companion, current, available, original, originalCompanion, requests, checks, env, update, start,
    advertise(version: string) { advertisedVersion = version; } };
}

async function quit(tui: TmuxSession, stderrPath: string) {
  await tui.sendText("/quit");
  expect(await tui.waitForSessionEnd(5_000)).toBe(true);
  expect(await readFile(stderrPath, "utf8")).toBe("");
  await tui.kill(); session = null;
}

async function waitForCheck(checks: () => number, previous: number) {
  const deadline = Date.now() + 5_000;
  // The native worker and tmux are separate processes, outside Bun fake time.
  while (checks() <= previous && Date.now() < deadline) await Bun.sleep(20);
  expect(checks()).toBeGreaterThan(previous);
}

// Native Unix archives are exercised here. Windows replacement needs its native
// process/file-lock verification; tmux is not a Windows runtime substitute.
describe.skipIf(nativeTarget === null)("self-update: offline native installation", () => {
  test("noninteractive surfaces never request nightly metadata", async () => {
    const f = await fixture();
    await rm(join(f.home, ".reirin", "credentials.json"));
    const surfaces: { name: string; args: string[]; bench?: boolean }[] = [
      { name: "version", args: ["--version"] },
      { name: "help", args: ["help"] },
      { name: "status JSON", args: ["status", "--json"] },
      { name: "keyless ask JSON", args: ["ask", "--json", "--no-save", "offline update-scope probe"] },
      { name: "non-TTY startup", args: [] },
      { name: "benchmark startup", args: [], bench: true },
      // stdin: ignore supplies immediate EOF to ACP; MCP list is passive and
      // cannot launch a server in this fixture's empty MCP configuration.
      { name: "ACP EOF", args: ["acp"] },
      { name: "passive MCP list", args: ["mcp", "list"] },
    ];
    for (const surface of surfaces) {
      const result = await run(f.binary, [...surface.args, ...debugArgs({ bench: surface.bench })], f.root, f.env);
      // Missing credentials and rejected non-TTY admission may exit nonzero.
      // A watchdog kill or native abort is not a successful negative assertion.
      expect(result.exit, surface.name).toBeGreaterThanOrEqual(0);
      expect(result.exit, surface.name).toBeLessThan(128);
      expect({ surface: surface.name, nightlyCalls: f.checks() }).toEqual({ surface: surface.name, nightlyCalls: 0 });
      expect(f.requests.some(request => request.path.startsWith("/assets/"))).toBe(false);
    }
  }, TIMEOUT);

  test("--check --json distinguishes available and up-to-date without replacing binaries", async () => {
    const f = await fixture();
    expect(await f.update(["--check"])).toMatchObject({ nightly_version: f.available, available: true, status: "available", installed: false, restart_required: false, error: null, code: null });
    f.advertise(f.current);
    expect(await f.update(["--check"])).toMatchObject({ nightly_version: f.current, available: false, status: "up_to_date", installed: false, restart_required: false, error: null, code: null });
    expect(sha256(await readFile(f.binary))).toBe(sha256(f.original));
    expect(sha256(await readFile(f.companion))).toBe(sha256(f.originalCompanion));
    expect(f.requests.every(request => !request.path.startsWith("/assets/"))).toBe(true);
  }, TIMEOUT);

  test("--yes replaces the copied installation and the installed native binary runs", async () => {
    const f = await fixture(), before = await stat(f.binary), companionBefore = await stat(f.companion);
    expect(await f.update(["--yes"])).toMatchObject({ nightly_version: f.available, available: true, status: "installed", installed: true, restart_required: true, error: null, code: null });
    expect((await stat(f.binary)).ino).not.toBe(before.ino);
    expect((await stat(f.companion)).ino).not.toBe(companionBefore.ino);
    expect(sha256(await readFile(f.binary))).toBe(sha256(f.original));
    expect(sha256(await readFile(f.companion))).toBe(sha256(f.originalCompanion));
    // Metadata controls availability; payload is the actual checkout build, not
    // a shell stub or a fabricated executable with a claimed nightly version.
    const restarted = await run(f.binary, ["--version"], f.root, f.env);
    expect(restarted).toEqual({ exit: 0, stdout: `${f.current}\n`, stderr: "" });
  }, TIMEOUT);

  test("a shared install lock fails fast before any assets are downloaded", async () => {
    const f = await fixture();
    const native = dlopen(process.platform === "darwin" ? "/usr/lib/libSystem.B.dylib" : "libc.so.6", {
      flock: { args: ["i32", "i32"], returns: "i32" },
    });
    try {
      const file = await open(join(dirname(f.binary), ".reirin-update.lock"), "a+", 0o600);
      try {
        const LOCK_SH = 1;
        expect(native.symbols.flock(file.fd, LOCK_SH)).toBe(0);
        expect(await f.update(["--yes"], 1)).toMatchObject({ status: "error", installed: false, code: "UpdateInProgress" });
        expect(f.checks()).toBe(1);
        expect(f.requests.some(request => request.path.startsWith("/assets/"))).toBe(false);
      } finally {
        await file.close();
      }
    } finally {
      native.close();
    }
  }, TIMEOUT);

  test("checksum mismatch leaves both original executable bytes and identities unchanged", async () => {
    const f = await fixture({ corruptChecksum: true }), before = await stat(f.binary), companionBefore = await stat(f.companion);
    expect(await f.update(["--yes"], 1)).toMatchObject({ status: "error", installed: false, restart_required: false, code: "ChecksumMismatch" });
    expect((await stat(f.binary)).ino).toBe(before.ino);
    expect((await stat(f.companion)).ino).toBe(companionBefore.ino);
    expect(sha256(await readFile(f.binary))).toBe(sha256(f.original));
    expect(sha256(await readFile(f.companion))).toBe(sha256(f.originalCompanion));
  }, TIMEOUT);
});

describe.skipIf(nativeTarget === null || !tmuxAvailable())("self-update: startup consent", () => {
  test("update now installs both executables and leaves the current session usable", async () => {
    const f = await fixture();
    const before = await stat(f.binary), companionBefore = await stat(f.companion);
    const started = await f.start();
    await started.tui.waitForText(SKIP_CHOICE, 10_000);
    await started.tui.sendKeys("1");
    await started.tui.waitForText(`Updated reirin to ${f.available}. Restart reirin to use the new version.`, 30_000);
    expect((await stat(f.binary)).ino).not.toBe(before.ino);
    expect((await stat(f.companion)).ino).not.toBe(companionBefore.ino);
    expect(sha256(await readFile(f.binary))).toBe(sha256(f.original));
    expect(sha256(await readFile(f.companion))).toBe(sha256(f.originalCompanion));
    const restarted = await run(f.binary, ["--version"], f.root, f.env);
    expect(restarted).toEqual({ exit: 0, stdout: `${f.current}\n`, stderr: "" });
    await quit(started.tui, started.stderrPath);
  }, TIMEOUT);

  test("skip survives restart while /update checks the skipped nightly explicitly", async () => {
    const f = await fixture();
    let started = await f.start();
    const prompt = await started.tui.waitForText(SKIP_CHOICE, 10_000);
    // Every choice stays visible, each on its own row.
    expect(prompt).toContain(f.available); expect(prompt).toContain("1. Update now"); expect(prompt).toContain("2. Later");
    await started.tui.sendKeys("3");
    await started.tui.waitForText(`Skipped reirin ${f.available}`, 5_000);
    await quit(started.tui, started.stderrPath);
    const persisted = JSON.parse(await readFile(join(f.home, ".reirin", "cache", "update.json"), "utf8"));
    expect(persisted.skipped_hash).toBe(f.available);
    expect(persisted.last_check_time).toBeGreaterThan(0);
    const previous = f.checks();
    started = await f.start();
    await started.tui.waitForComposer(5_000);
    await waitForCheck(f.checks, previous);
    // Observe real terminal stability after the native background response.
    await started.tui.waitForStableComposer(5_000, 300);
    expect(await started.tui.capturePane()).not.toContain(SKIP_CHOICE);
    await started.tui.sendText("/update");
    await started.tui.waitForText(SKIP_CHOICE, 5_000);
    await started.tui.sendKeys("2");
    await started.tui.waitForText("Update postponed.", 5_000);
    await quit(started.tui, started.stderrPath);
  }, TIMEOUT);

  test.each(["test config", "profile"])("%s suppression keeps startup offline but permits /update", async source => {
    const f = await fixture({ updateCheck: source !== "profile", noUpdateCheck: source === "test config" });
    const started = await f.start();
    // Real terminal stability bounds this negative startup-network assertion.
    await started.tui.waitForStableComposer(5_000, 300);
    expect(f.checks()).toBe(0);
    expect(await started.tui.capturePane()).not.toContain(SKIP_CHOICE);
    await started.tui.sendText("/update");
    await started.tui.waitForText(SKIP_CHOICE, 5_000);
    expect(f.checks()).toBe(1);
    await started.tui.sendKeys("2");
    await started.tui.waitForText("Update postponed.", 5_000);
    await quit(started.tui, started.stderrPath);
  }, TIMEOUT);
});
