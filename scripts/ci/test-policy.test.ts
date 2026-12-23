import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { scanDiscovery, scanSource, summarize } from "./test-policy";

const roots: string[] = [];
const script = join(import.meta.dir, "test-policy.ts");
const fixture = (body: string, name = "parser rejects invalid input") => `test "${name}" {\n${body}\n}\n`;
const rules = (source: string, path = "src/fixture.zig") => scanSource(path, source).map(item => item.rule);

afterEach(() => {
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

async function cli(args: string[], cwd: string, stdin?: string) {
  const child = Bun.spawn([process.execPath, script, ...args], {
    cwd,
    stdin: stdin === undefined ? "ignore" : new Blob([stdin]),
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

function directory() {
  const root = mkdtempSync(join(tmpdir(), "reirin-test-policy-"));
  roots.push(root);
  return root;
}

function discoveryFixture(): Record<string, string> {
  return {
    "src/fixture.zig": fixture("    event.wait();"),
    "src/test_discovery.zig": 'comptime {\n    _ = @import("fixture.zig");\n}\n',
    "src/test_discovery.json": JSON.stringify({
      version: 1,
      roots: { reirin: { source: "src/main.zig", discovery: "src/test_discovery.zig", tier: "fast+full" } },
      modules: {},
      files: { "src/fixture.zig": { root: "reirin", import: "fixture.zig" } },
    }),
  };
}

describe("discovery inventory", () => {
  test("accepts a complete manifest and main-root import", () => {
    expect(scanDiscovery(discoveryFixture())).toEqual([]);
  });
  test("rejects named-test files omitted from the manifest in src", () => {
    const path = "src/new.zig";
    const sources = discoveryFixture();
    sources[path] = fixture("");
    expect(scanDiscovery(sources)).toEqual([{ path, line: 1, rule: "discovery", message: expect.stringContaining("absent") }]);
  });
  test.each(["missing", "testless"])("rejects %s manifest files", state => {
    const sources = discoveryFixture();
    if (state === "missing") delete sources["src/fixture.zig"];
    else sources["src/fixture.zig"] = "pub const value = 1;";
    expect(scanDiscovery(sources).map(item => item.message)).toEqual([expect.stringContaining(state === "missing" ? "does not exist" : "contains no tests")]);
  });
  test.each([
    '// _ = @import("fixture.zig");',
    String.raw`const sample =
        \\_ = @import("fixture.zig");
    ;`,
  ])("ignores non-code discovery imports: %s", source => {
    const sources = discoveryFixture();
    sources["src/test_discovery.zig"] = source;
    expect(scanDiscovery(sources).map(item => item.message)).toEqual([expect.stringContaining("missing main-root import")]);
  });
  test("allows anonymous test declarations for listed files", () => {
    const sources = discoveryFixture();
    sources["src/fixture.zig"] = "test {\n    _ = @import(\"module\");\n}\n";
    expect(scanDiscovery(sources)).toEqual([]);
  });
  test("does not require self imports or imports owned by other roots", () => {
    const sources = discoveryFixture();
    const manifest = JSON.parse(sources["src/test_discovery.json"]);
    sources["src/main.zig"] = fixture("");
    sources["src/other_root.zig"] = fixture("");
    manifest.files["src/main.zig"] = { root: "reirin", import: null };
    manifest.files["src/other_root.zig"] = { root: "other", import: null };
    sources["src/test_discovery.json"] = JSON.stringify(manifest);
    expect(scanDiscovery(sources)).toEqual([]);
  });
  test("rejects null imports for main-owned leaf files", () => {
    const sources = discoveryFixture();
    const manifest = JSON.parse(sources["src/test_discovery.json"]);
    manifest.files["src/fixture.zig"].import = null;
    sources["src/test_discovery.json"] = JSON.stringify(manifest);
    expect(scanDiscovery(sources).map(item => item.message)).toEqual([expect.stringContaining("no import declared")]);
  });
  test("fails closed on missing and malformed manifests", () => {
    for (const value of [undefined, "{", "null", "{}", '{"files":[],"roots":{}}']) {
      const sources: Record<string, string> = {};
      if (value !== undefined) sources["src/test_discovery.json"] = value;
      expect(scanDiscovery(sources).map(item => item.rule)).toEqual(["discovery"]);
    }
  });
});

describe("forbidden test patterns", () => {
  test.each([
    ["rule-1", "    return error.SkipZigTest;", '    return test_tier.skip(.missing_tool, "git absent");'],
    ["rule-2", "    io_mod.sleep(100);", "    event.wait();"],
    ["rule-3", "    const now = io_mod.milliTimestamp();", "    const now = test_env.awakeTimestamp(42);"],
    ["rule-4", '    _ = try std.Io.Dir.cwd().openFile(io, "/tmp/reirin", .{});', '    var tmp = std.testing.tmpDir(.{});\n    _ = try tmp.dir.openFile(io, "reirin", .{});'],
    ["rule-5", '    const home = io_mod.getenv("HOME");', '    const home = test_env.home;'],
    ["rule-6", "    _ = try std.process.spawn(io, .{});", "    try test_tier.requireSlow();\n    _ = try std.process.spawn(io, .{});"],
  ])("%s rejects its pattern and accepts its replacement", (rule, bad, good) => {
    expect(rules(fixture(bad))).toContain(rule);
    expect(rules(fixture(good))).not.toContain(rule);
  });

  test("raw skips apply outside tests except the two infrastructure files", () => {
    const source = "fn helper() !void { return error.SkipZigTest; }\n";
    expect(rules(source)).toEqual(["rule-1"]);
    expect(rules(source, "src/test_tier.zig")).toEqual([]);
    expect(rules(source, "src/test_runner.zig")).toEqual([]);
    expect(rules(source, "gateway/src/test_tier.zig")).toEqual(["rule-1"]);
  });

  test("direct file fsync in product code must use io_mod.syncFile", () => {
    for (const call of ["file.sync(io_mod.getIo())", "atomic.file.sync(self.io)", "file.sync(zio)", "file.sync(io)"]) {
      expect(rules(`fn persist(file: std.Io.File) !void { try ${call}; }\n`)).toEqual(["rule-7"]);
    }
    const direct = "fn persist(file: std.Io.File) !void { try file.sync(io_mod.getIo()); }\n";
    expect(rules(direct, "src/core/shared/io.zig")).toEqual([]);
    expect(rules(direct, "src/computer_helper/journal.zig")).toEqual([]);
    expect(rules(direct, "gateway/src/store.zig")).toEqual([]);
    expect(rules(fixture("    try file.sync(io_mod.getIo());"))).toEqual([]);
    expect(rules("fn fixture(file: std.Io.File) !void { try file.sync(std.testing.io); }\n")).toEqual([]);
    expect(rules("fn flush(self: *Artifact) !void { try self.sync(); _ = state.sync(&snapshot); }\n")).toEqual([]);
    expect(rules("fn persist(file: std.Io.File) !void { try io_mod.syncFile(file); }\n")).toEqual([]);
  });

  test.each(["io_mod.sleep", "std.Thread.sleep", "std.Io.sleep", "io.sleep"])("rejects %s synchronization", operation => {
    expect(rules(fixture(`    ${operation}(1);`))).toEqual(["rule-2"]);
  });

  test.each(["milliTimestamp", "nanoTimestamp", "awakeMillis", "Clock.real.now", "Clock.Timestamp.now", "Clock.awake.now"])("rejects %s clock reads", operation => {
    expect(rules(fixture(`    _ = ${operation}();`))).toEqual(["rule-3"]);
  });

  test.each(["42", "0xFF", "0o12", "0b10"])("rejects fixed net-address port %s", value => {
    expect(rules(fixture(`    _ = IpAddress{ .port = ${value} };`))).toEqual(["rule-4"]);
  });

  test.each(["0", "0x0", "0o0", "0b0", "0_0"])("allows ephemeral net-address port %s", value => {
    expect(rules(fixture(`    _ = IpAddress{ .port = ${value} };`))).toEqual([]);
  });

  test.each(["listen", "connect"])("rejects localhost fixture ports used with %s", operation => {
    expect(rules(fixture(`    try test_tier.requireSlow();\n    const url = "localhost:123";\n    _ = try server.${operation}(io, url);`))).toEqual(["rule-4"]);
    expect(rules(fixture(`    try test_tier.requireSlow();\n    const url = "localhost:0";\n    _ = try server.${operation}(io, url);`))).toEqual([]);
  });

  test("allows fake absolute paths, URLs and unrelated port fields as pure data", () => {
    expect(rules(fixture('    _ = parse("http://127.0.0.1:8080");\n    _ = .{ .port = 42, .path = "/tmp/fake" };\n    _ = std.fs.path.isAbsolute("/tmp/fake");'))).toEqual([]);
  });

  test.each([
    "std.Io.Dir.cwd()", "std.Io.Dir.openFileAbsolute(io, path, .{})",
    "directory.createFile(io, path, .{})", "directory.openFile(io, path, .{})",
    "directory.makePath(io, path)", "directory.deleteTree(io, path)",
    "directory.realpathAlloc(io, path, alloc)",
  ])("rejects literal /tmp paths in blocks accessing filesystem through %s", operation => {
    expect(rules(fixture(`    const path = "/tmp/reirin";\n    _ = try ${operation};`))).toEqual(["rule-4"]);
  });

  test.each(["createFile", "openFile", "makePath", "deleteTree", "realpathAlloc"])("excludes tmpDir handle %s calls", operation => {
    expect(rules(fixture(`    var temporary = std.testing.tmpDir(.{});\n    const dir = temporary.dir;\n    _ = try temporary.dir.${operation}(io, "fixture", .{});\n    _ = try dir.${operation}(io, "fixture", .{});\n    _ = parse("/tmp/fake");`))).toEqual([]);
  });

  test("does not treat filesystem API names inside strings as real filesystem access", () => {
    expect(rules(fixture('    _ = "Dir.cwd() createFile( /tmp/fake";'))).toEqual([]);
  });

  test("uses the whole block rather than matching a URL to an unrelated pure parse", () => {
    expect(rules(fixture('    const address = IpAddress{ .port = 1 };\n    _ = "localhost:123";'))).toEqual(["rule-4", "rule-4"]);
  });

  test.each(['"~/.reirin"', '"USERPROFILE"'])("rejects real user fixture %s", value => {
    expect(rules(fixture(`    _ = ${value};`))).toEqual(["rule-5"]);
  });

  test.each([
    "std.process.run(a, io, .{})", "std.process.Child", "std.Io.net.Stream", "net.Server",
    "net.Stream", "std.Io.net.Server",
    "std.Io.net.IpAddress.listen(address, io, .{})", "std.Io.net.IpAddress.connect(address, io, .{})",
    "std.http.Client{ .io = io }", "std.http.Client.init(io)", "std.http.Client.fetch(&client, .{})", "std.http.Server.init(reader, writer)",
  ])("requires slow tier for %s", operation => {
    expect(rules(fixture(`    _ = ${operation};`))).toEqual(["rule-6"]);
    expect(rules(fixture(`    // explanation\n    try test_tier.requireSlow();\n    _ = ${operation};`))).toEqual([]);
  });

  test("requires slow tier for a connection through a parsed network address", () => {
    const parse = "    const address = try std.Io.net.IpAddress.parse(input, 0);";
    const connect = "    _ = try address.connect(io, .{});";
    expect(rules(fixture(parse))).toEqual([]);
    expect(rules(fixture(`${parse}\n${connect}`))).toEqual(["rule-6"]);
    expect(rules(fixture(`    try test_tier.requireSlow();\n${parse}\n${connect}`))).toEqual([]);
  });

  test("requires slow tier for a typed HTTP client initializer but not a type reference", () => {
    const initialize = "    var client: std.http.Client = .{ .io = io };";
    expect(rules(fixture(initialize))).toEqual(["rule-6"]);
    expect(rules(fixture(`    try test_tier.requireSlow();\n${initialize}`))).toEqual([]);
    expect(rules(fixture("    _ = std.http.Client;"))).toEqual([]);
  });

  test.each([
    "draft.accept(x)", "reducer.accept(json)", "reader.stream(writer, .{})",
    "server.listen(io, .{})", "address.connect(io, .{})", "server.accept(io)",
  ])("allows unrelated method names regardless of network context: %s", operation => {
    expect(rules(fixture(`    _ = ${operation};`))).toEqual([]);
    for (const context of [
      "const options = net.Options;",
      "const headers = http.Headers;",
      "const limit = std.Io.net.HostName.max_len;",
      "const server: IpAddress = setup();",
      "const server: Stream = setup();",
      "const server: Server = setup();",
    ]) {
      expect(rules(fixture(`    ${context}\n    _ = ${operation};`))).toEqual([]);
    }
  });

  test("does not classify a same-file accept helper as network I/O", () => {
    const helper = "fn test_accept() !void {\n    _ = try reducer.accept(json);\n}\n";
    expect(rules(helper + fixture("    try test_accept();"))).toEqual([]);
  });

  test.each([
    "std.Io.net.HostName.max_len", "std.Io.net.IpAddress", "std.Io.net.IpAddress.parse(text, 0)",
    "std.http.Client", "std.http.Client.Options", "std.http.Server",
  ])("allows pure network constants, address parsing and HTTP type references: %s", expression => {
    expect(rules(fixture(`    _ = ${expression};`))).toEqual([]);
  });

  test("does not classify a same-file pure address helper as socket I/O", () => {
    const helper = "fn parseAddress(text: []const u8) !void {\n    _ = std.Io.net.HostName.max_len;\n    _ = try std.Io.net.IpAddress.parse(text, 0);\n}\n";
    expect(rules(helper + fixture("    try parseAddress(input);"))).toEqual([]);
  });

  test("requires the slow guard before any other statement", () => {
    expect(rules(fixture("    const io = setup();\n    try test_tier.requireSlow();\n    _ = std.process.run(a, io, .{});"))).toEqual(["rule-6"]);
  });

  test("finds a direct process/socket operation in a same-file helper", () => {
    const helper = "fn serve() !void {\n    _ = try std.Io.net.IpAddress.listen(address, io, .{});\n}\n";
    expect(rules(helper + fixture("    try serve();"))).toEqual(["rule-6"]);
    expect(rules(helper + fixture("    try test_tier.requireSlow();\n    try serve();"))).toEqual([]);
  });

  test("ignores unrelated helpers and helper names in strings", () => {
    expect(rules("fn serve() !void { _ = std.process.spawn(io, .{}); }\n" + fixture('    _ = "serve()";\n    try parse();'))).toEqual([]);
  });

  test("ignores comments, API strings and character literals", () => {
    expect(rules(fixture(String.raw`    // error.SkipZigTest; io_mod.sleep(1); std.process.run();
    _ = "error.SkipZigTest std.Thread.sleep() Clock.real.now std.http.Client";
    _ = '\'';
    _ = "getenv(\"HOME\")";`))).toEqual([]);
  });

  test("scans Zig multiline fixture strings for forbidden literal paths", () => {
    expect(rules(fixture(String.raw`    const path =
        \\/tmp/fixture
    ;
    _ = std.Io.Dir.cwd();`))).toEqual(["rule-4"]);
  });

  test("does not treat multiline string contents as test declarations", () => {
    expect(rules(String.raw`const sample =
    \\test "BAD" {
    \\    return error.SkipZigTest;
    \\}
;
`)).toEqual([]);
  });

  test("limits rules 2 through 6 to test blocks and reports source lines", () => {
    const source = 'fn helper() void { io_mod.sleep(1); }\n\n' + fixture("    io.sleep(1);") + fixture("    io_mod.nanoTimestamp();", "clock captures injected time");
    expect(scanSource("src/example.zig", source)).toEqual([
      { path: "src/example.zig", line: 4, rule: "rule-2", message: expect.any(String) },
      { path: "src/example.zig", line: 7, rule: "rule-3", message: expect.any(String) },
    ]);
  });
});

describe("test names", () => {
  test("accepts distinct behavior names including proper nouns and protocol names", () => {
    expect(rules(fixture("", "Responses rejects empty input") + fixture("", "MCP preserves escaped quotes") + fixture("", "ACP rejects missing methods"))).toEqual([]);
  });
  test.each([
    ["", "name-empty"],
    ["basic works test", "name-vague"],
  ])("rejects %j names", (name, rule) => {
    expect(rules(fixture("", name))).toContain(rule);
  });
  test("rejects duplicate names within one file", () => {
    expect(rules(fixture("") + fixture(""))).toEqual(["name-duplicate"]);
  });
  test("decodes escaped names before checking duplicates", () => {
    expect(rules(fixture("", "parser rejects input") + fixture("", String.raw`\x70arser rejects input`))).toEqual(["name-duplicate"]);
  });
});

describe("CLI and summaries", () => {
  test("prints machine-readable violations and exits nonzero", async () => {
    const root = directory();
    writeFileSync(join(root, "bad.zig"), fixture("    io.sleep(1);"));
    const result = await cli(["--json", "bad.zig"], root);
    expect(result.code).toBe(1);
    expect(result.stderr).toBe("");
    expect(JSON.parse(result.stdout)).toEqual([{ path: "bad.zig", line: 2, rule: "rule-2", message: expect.any(String) }]);
  });
  test("scans directories and deduplicates explicit paths", async () => {
    const root = directory();
    writeFileSync(join(root, "good.zig"), fixture("    event.wait();"));
    const result = await cli([root, "good.zig"], root);
    expect(result).toEqual({ code: 0, stdout: "", stderr: "" });
  });
  test("ignores an explicitly named markdown file containing a raw skip", async () => {
    const root = directory();
    writeFileSync(join(root, "policy.md"), "return error.SkipZigTest;\n");
    expect(await cli(["policy.md"], root)).toEqual({ code: 0, stdout: "", stderr: "" });
  });
  test("recurses through directories but scans only Zig files", async () => {
    const root = directory();
    mkdirSync(join(root, "nested"));
    writeFileSync(join(root, "policy.md"), "return error.SkipZigTest;\n");
    writeFileSync(join(root, "nested", "policy.md"), "return error.SkipZigTest;\n");
    writeFileSync(join(root, "nested", "bad.zig"), fixture("    io.sleep(1);"));
    const result = await cli(["--json", root], root);
    expect(result.code).toBe(1);
    expect(result.stderr).toBe("");
    expect(JSON.parse(result.stdout)).toEqual([{ path: "nested/bad.zig", line: 2, rule: "rule-2", message: expect.any(String) }]);
  });
  test("prints text diagnostics and directory/rule/top-file counts", async () => {
    const root = directory();
    writeFileSync(join(root, "bad.zig"), fixture("    io.sleep(1);"));
    const result = await cli(["--summary", "bad.zig"], root);
    expect(result.code).toBe(1);
    expect(result.stdout).toContain("bad.zig:2 rule-2");
    expect(result.stdout).toContain("Per-directory violations:\n.: 1");
    expect(result.stdout).toContain("Per-rule totals:\nrule-2: 1");
    expect(result.stdout).toContain("Top 40 files:\nbad.zig: 1");
  });
  test("scans default source root recursively", async () => {
    const root = directory();
    mkdirSync(join(root, "src", "nested"), { recursive: true });
    writeFileSync(join(root, "src", "nested", "client.zig"), fixture("    io.sleep(1);"));
    writeFileSync(join(root, "src", "test_discovery.json"), JSON.stringify({
      roots: { reirin: { source: "src/main.zig" } },
      files: {
        "src/nested/client.zig": { root: "reirin", import: "nested/client.zig" },
      },
    }));
    writeFileSync(join(root, "src", "test_discovery.zig"), '_ = @import("nested/client.zig");');
    const result = await cli(["--json"], root);
    expect(result.code).toBe(1);
    expect(JSON.parse(result.stdout).map((item: { path: string }) => item.path)).toEqual([
      "src/nested/client.zig",
    ]);
  });
  test("scans staged stdin instead of the working tree", async () => {
    const root = directory();
    writeFileSync(join(root, "staged.zig"), fixture("    io.sleep(1);"));
    const result = await cli(["--stdin", "staged.zig", "--json", "--summary"], root, fixture("    event.wait();"));
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).summary.total).toBe(0);
  });
  test("validates discovery and changed bodies from the index, not working files", async () => {
    const root = directory();
    mkdirSync(join(root, "src"));
    const sources = discoveryFixture();
    for (const [path, content] of Object.entries(sources)) writeFileSync(join(root, path), content);
    for (const args of [["init", "-q"], ["add", "src"]]) {
      const result = Bun.spawnSync(["git", ...args], { cwd: root, stdout: "pipe", stderr: "pipe" });
      expect(result.exitCode).toBe(0);
    }
    writeFileSync(join(root, "src", "fixture.zig"), fixture("    io.sleep(1);"));
    writeFileSync(join(root, "src", "test_discovery.json"), "{}");
    expect(await cli(["--staged", "--json"], root)).toEqual({ code: 0, stdout: "[]\n", stderr: "" });
    writeFileSync(join(root, "src", "new.zig"), fixture("    io.sleep(1);"));
    expect(Bun.spawnSync(["git", "add", "src/new.zig"], { cwd: root }).exitCode).toBe(0);
    const result = await cli(["--staged", "--json"], root);
    expect(result.code).toBe(1);
    expect(JSON.parse(result.stdout).map((item: { rule: string }) => item.rule)).toEqual(["rule-2", "discovery"]);
  });
  test("fails loudly on missing files and unknown options", async () => {
    const root = directory();
    for (const args of [["missing.zig"], ["--missing"], ["--stdin"]]) {
      const result = await cli(args, root);
      expect(result.code).toBe(1);
      expect(result.stderr).toContain("test-policy:");
    }
  });
  test("summarizes all files but limits the ranked list to forty", () => {
    const items = Array.from({ length: 45 }, (_, i) => ({ path: `src/${i}.zig`, line: 1, rule: "rule-2", message: "sleep" }));
    const result = summarize(items);
    expect(result.total).toBe(45);
    expect(result.directories).toEqual({ src: 45 });
    expect(result.rules).toEqual({ "rule-2": 45 });
    expect(Object.keys(result.top_files)).toHaveLength(40);
  });
});
