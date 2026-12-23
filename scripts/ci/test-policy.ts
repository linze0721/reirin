import { readFileSync, realpathSync, statSync } from "node:fs";
import { dirname, relative, resolve } from "node:path";

export interface Violation {
  path: string;
  line: number;
  rule: string;
  message: string;
}

interface Views {
  code: string;
  text: string;
  strings: { value: string; start: number }[];
}

// Preserve offsets/newlines while masking comments and strings. This is a
// lexical policy check, not a Zig parser: aliases, imported helpers, indirect
// calls and transitive helper calls require review. Same-file named functions
// are checked one call deep for direct process/socket operations.
function views(source: string): Views {
  const code = source.split("");
  const text = source.split("");
  const strings: Views["strings"] = [];
  const blank = (chars: string[], start: number, end: number) => {
    for (let i = start; i < end; i++) if (chars[i] !== "\n" && chars[i] !== "\r") chars[i] = " ";
  };
  for (let i = 0; i < source.length;) {
    if (source.startsWith("//", i)) {
      const end = source.indexOf("\n", i);
      const stop = end < 0 ? source.length : end;
      blank(code, i, stop);
      blank(text, i, stop);
      i = stop;
    } else if (source.startsWith("\\\\", i)) {
      const end = source.indexOf("\n", i);
      const stop = end < 0 ? source.length : end;
      strings.push({ value: source.slice(i + 2, stop), start: i });
      blank(code, i, stop);
      i = stop;
    } else if (source[i] === '"' || source[i] === "'") {
      const start = i;
      const quote = source[i++];
      while (i < source.length) {
        if (source[i] === "\\") i += 2;
        else if (source[i++] === quote) break;
      }
      if (quote === '"') strings.push({ value: source.slice(start + 1, i - 1), start });
      blank(code, start, i);
    } else i++;
  }
  return { code: code.join(""), text: text.join(""), strings };
}

// Method names alone are not socket evidence: reducers accept input and readers
// stream bytes. Only explicit APIs or receivers bound from a network API count.
function slowOperation(code: string): RegExpMatchArray | null {
  const direct = /\bstd\s*\.\s*process\s*\.\s*(?:spawn|run|Child)\b|\bnet\s*\.\s*(?:Stream|Server)\b|\bnet\s*\.\s*(?:IpAddress|Ip4Address|Ip6Address)\s*\.\s*(?:listen|connect)\s*\(|\bstd\s*\.\s*http\s*\.\s*Client\s*(?:\{|\.\s*(?:init|fetch)\s*\()|\bstd\s*\.\s*http\s*\.\s*Server\s*\.\s*init\s*\(|\b(?:const|var)\s+\w+\s*:\s*std\s*\.\s*http\s*\.\s*Client\s*=\s*\.?\s*\{/.exec(code);
  if (direct) return direct;
  for (const binding of code.matchAll(/\b(?:const|var)\s+([A-Za-z_]\w*)\b([^;]*);/g)) {
    if (!/\bnet\s*\.\s*(?:IpAddress|Ip4Address|Ip6Address|Stream|Server)\b|\bstd\s*\.\s*http\s*\.\s*(?:Client|Server)\b/.test(binding[2])) continue;
    const operation = new RegExp(`\\b${binding[1]}\\s*\\.\\s*(?:listen|connect|accept|fetch)\\s*\\(`).exec(code);
    if (operation) return operation;
  }
  return null;
}

function directSlowHelpers(code: string): Set<string> {
  const helpers = new Set<string>();
  const declarations = /^[ \t]*(?:pub\s+)?(?:inline\s+)?fn\s+([A-Za-z_]\w*)\s*\(/gm;
  for (const declaration of code.matchAll(declarations)) {
    let cursor = declaration.index! + declaration[0].length;
    let parentheses = 1;
    while (cursor < code.length && parentheses) {
      if (code[cursor] === "(") parentheses++;
      if (code[cursor] === ")") parentheses--;
      cursor++;
    }
    const open = code.indexOf("{", cursor);
    const semicolon = code.indexOf(";", cursor);
    if (open < 0 || (semicolon >= 0 && semicolon < open)) continue;
    cursor = open + 1;
    let braces = 1;
    while (cursor < code.length && braces) {
      if (code[cursor] === "{") braces++;
      if (code[cursor] === "}") braces--;
      cursor++;
    }
    if (slowOperation(code.slice(open + 1, cursor - 1))) helpers.add(declaration[1]);
  }
  return helpers;
}

export function scanSource(path: string, source: string): Violation[] {
  const result: Violation[] = [];
  const lexical = views(source);
  const lines = [0];
  for (let i = 0; i < source.length; i++) if (source[i] === "\n") lines.push(i + 1);
  function add(offset: number, rule: string, message: string) {
    let lo = 0;
    let hi = lines.length;
    while (lo + 1 < hi) {
      const mid = (lo + hi) >>> 1;
      if (lines[mid] <= offset) lo = mid;
      else hi = mid;
    }
    result.push({ path, line: lo + 1, rule, message });
  }
  function matches(value: string, expression: RegExp, start: number, rule: string, message: string) {
    for (const match of value.matchAll(expression)) add(start + match.index!, rule, message);
  }
  const repoPath = relative(process.cwd(), resolve(path)).replaceAll("\\", "/");
  if (repoPath !== "src/test_tier.zig" && repoPath !== "src/test_runner.zig") {
    matches(lexical.code, /\berror\s*\.\s*SkipZigTest\b/g, 0, "rule-1", "use test_tier.skip(reason, detail) or test_tier.requireSlow()");
  }
  const helpers = directSlowHelpers(lexical.code);
  const names = new Set<string>();
  const tests: [number, number][] = [];
  const openers = /^test\s+"((?:[^"\\\n]|\\.)*)"\s*\{/gm;
  for (const opener of lexical.text.matchAll(openers)) {
    const testStart = opener.index!;
    // String contents cannot introduce a test opener or its column-zero closer.
    if (!/^test\b/.test(lexical.code.slice(testStart))) continue;
    const start = testStart + opener[0].length;
    const closer = /^}/gm;
    closer.lastIndex = start;
    const end = closer.exec(lexical.code)?.index ?? source.length;
    tests.push([testStart, end]);
    const code = lexical.code.slice(start, end);
    const text = lexical.text.slice(start, end);
    const name = opener[1].replace(/\\x([0-9a-fA-F]{2})|\\u\{([0-9a-fA-F]+)\}|\\([nrt\\"])/g, (_, hex, unicode, escape) => {
      if (hex || unicode) return String.fromCodePoint(parseInt(hex ?? unicode, 16));
      return ({ n: "\n", r: "\r", t: "\t", "\\": "\\", '"': '"' } as Record<string, string>)[escape];
    });
    if (!name.trim()) add(testStart, "name-empty", "test name must not be empty");
    if (/^(?:works|test|basic)(?:\s+(?:works|test|basic))*$/i.test(name.trim())) add(testStart, "name-vague", "name the subject and observable behavior, not only works/test/basic");
    if (names.has(name)) add(testStart, "name-duplicate", `duplicate test name: ${name}`);
    names.add(name);
    matches(code, /\b(?:io_mod|std\s*\.\s*Thread|std\s*\.\s*Io|io)\s*\.\s*sleep\s*\(/g, start, "rule-2", "replace sleep-based sync with events/conditions/futex or injected timestamps");
    matches(code, /\b(?:milliTimestamp|nanoTimestamp|awakeMillis)\b|\bClock\s*\.\s*(?:real|Timestamp|awake)\s*\.\s*now\b/g, start, "rule-3", "inject timestamps instead of reading a real clock");
    // Rule 4 is a same-block lexical check, not path/URL dataflow analysis.
    // tmpDir bindings and direct .dir aliases are excluded from handle-based
    // filesystem calls; indirect helpers and complex handle aliases need review.
    const temporaryDirs = new Set<string>();
    for (const binding of code.matchAll(/\b(?:const|var)\s+(\w+)\s*=\s*(?:try\s+)?(?:std\s*\.\s*)?testing\s*\.\s*tmpDir\s*\(/g)) temporaryDirs.add(`${binding[1]}.dir`);
    for (const alias of code.matchAll(/\b(?:const|var)\s+(\w+)\s*=\s*&?\s*([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)\s*;/g)) {
      if (temporaryDirs.has(alias[2].replaceAll(/\s/g, ""))) temporaryDirs.add(alias[1]);
    }
    let filesystemAccess = /\bDir\s*\.\s*cwd\s*\(|\b(?:openFile|createFile|openDir|makeDir|makePath|deleteFile|deleteDir|deleteTree|access|statFile|realpath|rename)Absolute\s*\(/.test(code);
    for (const operation of code.matchAll(/\b((?:[A-Za-z_]\w*\s*\.\s*)*)(?:createFile|openFile|makePath|deleteTree|realpathAlloc)\s*\(/g)) {
      const receiver = operation[1].replaceAll(/\s/g, "").replace(/\.$/, "");
      if (!temporaryDirs.has(receiver)) filesystemAccess = true;
    }
    const socketAccess = /\.\s*(?:listen|connect)\s*\(/.test(code);
    let fixedAddressPort = false;
    for (const match of code.matchAll(/\.\s*port\s*=\s*(?:0[xX][0-9a-fA-F_]+|0[oO][0-7_]+|0[bB][01_]+|[0-9][0-9_]*)(?![\w.])/g)) {
      const literal = match[0].slice(match[0].indexOf("=") + 1).trim().replaceAll("_", "");
      const statement = code.slice(code.lastIndexOf(";", match.index!) + 1, match.index!);
      const netAddress = /\b(?:(?:std\s*\.\s*Io\s*\.\s*)?net\s*\.|IpAddress\b|Ip4Address\b|Ip6Address\b)/.test(statement);
      if (socketAccess || netAddress) {
        fixedAddressPort = true;
        if (Number(literal) !== 0) add(start + match.index!, "rule-4", "use port 0 instead of a fixed port");
      }
    }
    for (const literal of lexical.strings) {
      if (literal.start < start || literal.start >= end) continue;
      for (const match of literal.value.matchAll(/\b(?:127\.0\.0\.1|localhost):([0-9]+)/g)) {
        if ((socketAccess || fixedAddressPort) && Number(match[1]) !== 0) add(literal.start + match.index!, "rule-4", "bind localhost fixtures to port 0");
      }
      if (filesystemAccess && literal.value.includes("/tmp/")) add(literal.start, "rule-4", "use std.testing.tmpDir instead of a literal /tmp/ path for real filesystem access");
      if (literal.value.includes("~/.reirin") || literal.value.includes("USERPROFILE")) add(literal.start, "rule-5", "use core/shared/test_env.zig instead of real user state");
    }
    for (const match of text.matchAll(/\bgetenv\s*\(\s*"HOME"\s*\)/g)) {
      if (code.slice(match.index!, match.index! + 6) === "getenv") add(start + match.index!, "rule-5", "use core/shared/test_env.zig instead of HOME");
    }
    let slow = slowOperation(code);
    if (!slow) {
      for (const call of code.matchAll(/(?<![\w.@])([A-Za-z_]\w*)\s*\(/g)) {
        if (helpers.has(call[1])) { slow = call; break; }
      }
    }
    if (slow && !/^\s*try\s+test_tier\s*\.\s*requireSlow\s*\(\s*\)\s*;/.test(text)) {
      add(start + slow.index!, "rule-6", "start this process/socket test with try test_tier.requireSlow();");
    }
  }
  // Product durability fsync goes through io_mod.syncFile so the fast tier
  // skips it. Only calls passing a product Io count: no-arg wrapper syncs and
  // std.testing.io fixtures do not.
  if (repoPath.startsWith("src/") && repoPath !== "src/core/shared/io.zig" && !repoPath.startsWith("src/computer_helper/")) {
    for (const match of lexical.code.matchAll(/\.\s*sync\s*\(\s*(?!(?:std\s*\.\s*)?testing\s*\.\s*io\s*\))(?:[A-Za-z_]\w*\s*\.\s*)*(?:[A-Za-z_]\w*_)?(?:io|zio|getIo\s*\(\s*\))\s*\)/g)) {
      if (!tests.some(([testStart, end]) => match.index! >= testStart && match.index! < end)) add(match.index!, "rule-7", "use io_mod.syncFile(file) so the fast tier skips real fsync");
    }
  }
  return result.sort((a, b) => a.line - b.line || a.rule.localeCompare(b.rule));
}

export function scanDiscovery(sources: Record<string, string>): Violation[] {
  const manifestPath = "src/test_discovery.json";
  const result: Violation[] = [];
  const manifestSource = sources[manifestPath];
  function add(path: string, message: string, line = 1) {
    result.push({ path, line, rule: "discovery", message });
  }
  if (manifestSource === undefined) {
    add(manifestPath, "missing test discovery manifest");
    return result;
  }
  let manifest: { files: Record<string, { root: string; import: string | null }>; roots: Record<string, { source: string; discovery?: string }> };
  try {
    manifest = JSON.parse(manifestSource);
    if (!manifest || !manifest.files || typeof manifest.files !== "object" || Array.isArray(manifest.files) || !manifest.roots || typeof manifest.roots !== "object") throw new Error("expected roots and files objects");
  } catch (error) {
    add(manifestPath, `invalid discovery manifest: ${error instanceof Error ? error.message : error}`);
    return result;
  }
  for (const [path, source] of Object.entries(sources).sort(([a], [b]) => a.localeCompare(b))) {
    if (!/^(?:src|gateway\/src)\/.*\.zig$/.test(path)) continue;
    const text = views(source).text;
    const namedTest = /^test[ \t]+"/m.exec(text);
    if (namedTest && !Object.hasOwn(manifest.files, path)) {
      add(path, "test-bearing file is absent from src/test_discovery.json", text.slice(0, namedTest.index).split("\n").length);
    }
  }
  const discoveryPath = "src/test_discovery.zig";
  const discovery = views(sources[discoveryPath] ?? "");
  const imports = new Set<string>();
  for (const match of discovery.text.matchAll(/\b_\s*=\s*@import\s*\(\s*"([^"\\]+)"\s*\)\s*;/g)) {
    if (discovery.code[match.index!] === "_") imports.add(match[1]);
  }
  for (const [path, entry] of Object.entries(manifest.files)) {
    const offset = manifestSource.indexOf(JSON.stringify(path));
    const line = manifestSource.slice(0, Math.max(offset, 0)).split("\n").length;
    if (sources[path] === undefined) add(manifestPath, `listed test file does not exist: ${path}`, line);
    else if (!/^test(?:[ \t]+"|[ \t]*\{)/m.test(views(sources[path]).text)) add(manifestPath, `listed file contains no tests: ${path}`, line);
    if (!entry || typeof entry.root !== "string" || !(entry.import === null || typeof entry.import === "string")) {
      add(manifestPath, `invalid root/import entry for ${path}`, line);
      continue;
    }
    if (entry.root !== "reirin" || path === manifest.roots.reirin?.source) continue;
    if (entry.import === null || !imports.has(entry.import)) add(discoveryPath, `missing main-root import for ${path}: ${entry.import ?? "no import declared"}`);
  }
  return result;
}

export function summarize(violations: Violation[]) {
  const directories: Record<string, number> = {};
  const rules: Record<string, number> = {};
  const files: Record<string, number> = {};
  for (const violation of violations) {
    const directory = dirname(violation.path);
    directories[directory] = (directories[directory] ?? 0) + 1;
    rules[violation.rule] = (rules[violation.rule] ?? 0) + 1;
    files[violation.path] = (files[violation.path] ?? 0) + 1;
  }
  return {
    total: violations.length,
    directories: Object.fromEntries(Object.entries(directories).sort(([a], [b]) => a.localeCompare(b))),
    rules: Object.fromEntries(Object.entries(rules).sort(([a], [b]) => a.localeCompare(b))),
    top_files: Object.fromEntries(Object.entries(files).sort(([a, n], [b, m]) => m - n || a.localeCompare(b)).slice(0, 40)),
  };
}

function stagedSources(): { sources: Record<string, string>; changed: string[] } {
  function git(args: string[], input?: Buffer): Buffer {
    const result = Bun.spawnSync(["git", ...args], { stdin: input, stdout: "pipe", stderr: "pipe" });
    if (result.exitCode !== 0) throw new Error(result.stderr.toString().trim() || `git ${args[0]} failed`);
    return result.stdout;
  }
  const changed = git(["diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z", "--", "*.zig"]).toString().split("\0").filter(Boolean);
  const indexed = git(["ls-files", "-z", "--", "src"]).toString().split("\0").filter(path => path.endsWith(".zig"));
  const paths = [...new Set([...indexed, ...changed, "src/test_discovery.json", "src/test_discovery.zig"])];
  // One batch reads the index blobs, not potentially different working files.
  const blobs = git(["cat-file", "--batch=%(objectname) %(objecttype) %(objectsize)", "-z"], Buffer.from(paths.map(path => `:${path}\0`).join("")));
  const sources: Record<string, string> = {};
  let offset = 0;
  for (const path of paths) {
    const newline = blobs.indexOf(10, offset);
    if (newline < 0) throw new Error(`incomplete git cat-file response for ${path}`);
    const header = blobs.subarray(offset, newline).toString();
    offset = newline + 1;
    if (header.endsWith(" missing")) continue;
    const match = /^[0-9a-f]+ blob (\d+)$/.exec(header);
    if (!match) throw new Error(`unexpected git object for ${path}: ${header}`);
    const size = Number(match[1]);
    sources[path] = blobs.subarray(offset, offset + size).toString();
    offset += size + 1;
  }
  return { sources, changed };
}

async function main(args: string[]) {
  let json = false;
  let summary = false;
  let staged = false;
  let stdinPath: string | undefined;
  const paths: string[] = [];
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--json") json = true;
    else if (args[i] === "--summary") summary = true;
    else if (args[i] === "--staged") staged = true;
    else if (args[i] === "--stdin") {
      stdinPath = args[++i];
      if (!stdinPath) throw new Error("--stdin requires the staged file path");
    } else if (args[i].startsWith("--")) throw new Error(`unknown option: ${args[i]}`);
    else paths.push(args[i]);
  }
  if (stdinPath && paths.length) throw new Error("--stdin cannot be combined with paths");
  if (staged && (stdinPath || paths.length)) throw new Error("--staged cannot be combined with --stdin or paths");
  const violations: Violation[] = [];
  if (staged) {
    const snapshot = stagedSources();
    for (const path of snapshot.changed) {
      if (snapshot.sources[path] !== undefined) violations.push(...scanSource(path, snapshot.sources[path]));
    }
    violations.push(...scanDiscovery(snapshot.sources));
  } else if (stdinPath) violations.push(...scanSource(stdinPath, await Bun.stdin.text()));
  else {
    const files = new Set<string>();
    // Resolve symlinks on both sides: macOS temp paths (/var -> /private/var) otherwise relativize through `..`.
    const cwd = realpathSync(process.cwd());
    for (const path of paths.length ? paths : ["src"]) {
      if (statSync(path).isDirectory()) {
        for await (const file of new Bun.Glob("**/*.zig").scan({ cwd: path, onlyFiles: true })) files.add(relative(cwd, realpathSync(resolve(path, file))));
      } else if (path.endsWith(".zig")) files.add(relative(cwd, realpathSync(path)));
    }
    const sources: Record<string, string> = {};
    for (const path of [...files].sort()) {
      sources[path] = readFileSync(path, "utf8");
      violations.push(...scanSource(path, sources[path]));
    }
    if (!paths.length) {
      try { sources["src/test_discovery.json"] = readFileSync("src/test_discovery.json", "utf8"); }
      catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
      violations.push(...scanDiscovery(sources));
    }
  }
  if (json) console.log(JSON.stringify(summary ? { violations, summary: summarize(violations) } : violations, null, 2));
  else {
    for (const violation of violations) console.log(`${violation.path}:${violation.line} ${violation.rule} ${violation.message}`);
    if (summary) {
      const counts = summarize(violations);
      for (const [label, entries] of [["Per-directory violations", counts.directories], ["Per-rule totals", counts.rules], ["Top 40 files", counts.top_files]] as const) {
        console.log(`\n${label}:`);
        for (const [name, count] of Object.entries(entries)) console.log(`${name}: ${count}`);
      }
      console.log(`\nTotal violations: ${counts.total}`);
    }
  }
  process.exitCode = violations.length ? 1 : 0;
}

if (import.meta.main) {
  try { await main(process.argv.slice(2)); }
  catch (error) {
    console.error(`test-policy: ${error instanceof Error ? error.message : error}`);
    process.exitCode = 1;
  }
}
