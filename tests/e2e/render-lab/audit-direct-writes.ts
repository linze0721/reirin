import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";

type Category =
  | "frame_commit"
  | "interactive_terminal_owner"
  | "initialization_teardown"
  | "terminal_reset"
  | "crash_recovery"
  | "terminal_probe"
  | "title_control"
  | "clipboard_control"
  | "noninteractive_output"
  | "benchmark_output"
  | "acp_protocol_transport"
  | "stdio_protocol_transport"
  | "subprocess_protocol_transport"
  | "tests";

type Site = {
  path: string;
  line: number;
  functionName: string;
  primitive: string;
  snippet: string;
  category: Category | "unclassified";
  reason: string;
};

type AllowRule = {
  path: string;
  functionName: RegExp;
  primitive: RegExp;
  category: Category;
  reason: string;
  body?: RegExp;
};

type StdioProvenance = {
  acquirers: Set<string>;
  handles: Set<string>;
};

const allowlist: AllowRule[] = [
  rule("src/ui/transcript/io.zig", "writeFrameBytes", /stdio_write/, "frame_commit", "normal interactive frame delivery"),
  rule("src/ui/transcript/runtime.zig", "<top-level>", /stdio_acquisition/, "interactive_terminal_owner", "stored interactive stdout handle"),
  rule("src/core/app/daemon_app.zig", "init_with_backend", /^stdio_acquisition$/, "interactive_terminal_owner", "daemon client initializes the stored TranscriptRuntime stdout handle; frame delivery remains in writeFrameBytes"),
  rule("src/core/app/app_lifecycle.zig", "writeLifecycleTerminalBytes", /stdio_write/, "initialization_teardown", "interactive startup and teardown control"),
  rule("src/ui/shell_runtime.zig", "clearTmuxScreenAndHistory", /stdio_(?:acquisition|write)/, "terminal_reset", "tmux pane reset before history cleanup"),
  rule("src/ui/shell_runtime.zig", "enableThemeNotifications", /stdio_(?:acquisition|write)/, "initialization_teardown", "terminal theme notification control"),
  rule("src/core/app/app_lifecycle.zig", "terminationHandler", /^fixed_fd_write$/, "crash_recovery", "async-signal-safe terminal restoration before a repeated termination signal re-raises", /^_ = std\.c\.write\(std\.posix\.STDOUT_FILENO, restore\.ptr, restore\.len\);$/),
  rule("src/core/hosts/wasm_panic.zig", "panicToStderr", /debug_print/, "crash_recovery", "WASM panic message before trap"),
  rule("src/ui/shell_runtime.zig", "ensureInteractive", /fixed_descriptor/, "terminal_probe", "TTY capability probe"),
  rule("src/ui/shell_runtime.zig", "(?:query|requestResize)CursorPosition", /stdio_(?:acquisition|write)/, "terminal_probe", "cursor-position query"),
  rule("src/ui/shell_runtime.zig", "(?:requestThemeColorScheme|requestThemeResponseFence|requestThemeBackground)", /stdio_(?:acquisition|write)/, "terminal_probe", "terminal theme query"),
  rule("src/ui/terminal/theme_detection.zig", "queryTerminalBackground", /stdio_(?:acquisition|write)/, "terminal_probe", "terminal background query"),
  rule("src/ui/ask_presentation.zig", "init", /fixed_descriptor/, "terminal_probe", "ask stdout geometry probe"),
  rule("src/ui/ask_presentation.zig", "init", /stdio_acquisition/, "interactive_terminal_owner", "stored ask presenter stdout handle"),
  rule("src/ui/ask_presentation.zig", "refreshGeometry", /fixed_descriptor/, "terminal_probe", "ask stdout geometry refresh"),
  rule("src/ui/ask_presentation.zig", "writeTerminalBytes", /stdio_write/, "initialization_teardown", "ask terminal prepare and restore control"),
  rule("src/ui/terminal/terminal.zig", "capture", /^stdio_acquisition$/, "terminal_probe", "Windows console output-mode capture through GetConsoleMode; no bytes are written"),
  rule("src/ui/terminal/terminal.zig", "enable", /^stdio_acquisition$/, "initialization_teardown", "Windows console VT mode setup through SetConsoleMode; no bytes are written"),
  rule("src/ui/terminal/terminal.zig", "restore", /^stdio_acquisition$/, "initialization_teardown", "Windows console output-mode restoration through SetConsoleMode; no bytes are written"),
  rule("src/ui/terminal/terminal.zig", "queryLayout", /^stdio_acquisition$/, "terminal_probe", "Windows console viewport geometry query through GetConsoleScreenBufferInfo"),
  rule("src/ui/render.zig", "(?:setTerminalTitleLabel|clearTerminalTitleProvider)", /stdio_(?:acquisition|write)/, "title_control", "terminal title control"),
  rule("src/core/shared/jsonrpc.zig", "(?:init|initCallback|writeFrame)", /stdio_(?:acquisition|write)/, "acp_protocol_transport", "shared JSON-RPC stdio transport"),
  rule("src/core/execution/command_runner.zig", "(?:runForegroundSessionBootstrap|writeForegroundSessionReplaceFailure)", /stdio_acquisition_write/, "subprocess_protocol_transport", "foreground command bootstrap protocol"),
  rule("src/core/terminal/native_session.zig", "(?:acceptMarker|runLauncher)", /fixed_descriptor/, "subprocess_protocol_transport", "private native launcher PTY and control descriptors"),
  rule("src/core/terminal/tmux_session.zig", "runLauncher", /fixed_descriptor/, "subprocess_protocol_transport", "private tmux launcher PTY descriptor"),
  rule("src/core/terminal/client.zig", "(?:runFixture|writeFixtureJson)", /stdio_acquisition_write/, "tests", "private terminal client fixture output"),
  rule("src/terminal_client_fixture.zig", "(?:writeCompletionJson|writeJson)", /stdio_acquisition_write/, "tests", "private test-fixture output"),
  rule("src/core/shared/darwin_process_spawn.zig", "process_spawn_inheriting_fd", /fixed_descriptor/, "subprocess_protocol_transport", "child stdio and witness file-action mapping"),
  rule("src/core/app/app_entry_runtime.zig", "writeRealStderr", /stdio_acquisition_write/, "noninteractive_output", "pre-interactive CLI failure output"),
  rule("src/core/cli/cli_ask.zig", "(?:writeRealStdout|writeRealStderr)", /stdio_acquisition_write/, "noninteractive_output", "workflow CLI output"),
  rule("src/core/cli/cli_ask.zig", "realStdoutIsTty", /stdio_acquisition/, "terminal_probe", "ask presentation TTY capability probe"),
  rule("src/core/cli/cli_ask.zig", "realStderrIsTty", /stdio_acquisition/, "terminal_probe", "notification fallback TTY capability probe"),
  rule("src/core/cli/cli_replay.zig", "(?:writeStdout|writeStderr)", /stdio_acquisition_write/, "noninteractive_output", "replay process output"),
  rule("src/core/cli/cli_surface.zig", "(?:writeRealStdout|writeRealStderr|writeFdAll)", /(?:stdio_acquisition_write|fixed_fd_write|raw_fd_write|delegated_fd_write)/, "noninteractive_output", "top-level CLI output"),
  rule("src/core/cli/cli_surface.zig", "(?:setupTerminalAvailableDefault|enable)", /fixed_descriptor/, "terminal_probe", "masked setup prompt TTY and raw-mode setup"),
  rule("src/core/cli/cli_surface.zig", "stdoutTerminalColumns", /^fixed_descriptor$/, "terminal_probe", "top-level CLI help stdout width probe through TIOCGWINSZ; no bytes are written"),
  rule("src/core/slash_commands/command_specs.zig", "stderrUsageColumns", /^fixed_descriptor$/, "terminal_probe", "CLI usage-error stderr width probe through TIOCGWINSZ; no bytes are written"),
  rule("src/core/auth/login_flow.zig", "(?:canUseInteractiveTeamPicker|enable)", /fixed_descriptor/, "terminal_probe", "auth login team-picker TTY probe"),
  rule("src/core/auth/login_flow.zig", "writeStdout", /stdio_acquisition_write/, "noninteractive_output", "CLI auth login output"),
  rule("src/core/auth/chatgpt_oauth.zig", "writeStdout", /stdio_acquisition_write/, "noninteractive_output", "Codex CLI login output"),
  rule("src/core/auth/grok_oauth.zig", "writeStdout", /stdio_acquisition_write/, "noninteractive_output", "Grok CLI login output"),
  rule("src/core/telemetry/sink_local.zig", "writeStderr", /stdio_acquisition_write/, "noninteractive_output", "explicit opt-in telemetry stderr mirror"),
  rule("tests/json-schema/corpus_runner.zig", "printLine", /stdio_acquisition/, "noninteractive_output", "JSON Schema corpus report output"),
  rule("src/main.zig", "(?:writeStdoutFast|writeStderrFast)", /(?:stdio_acquisition_write|fixed_fd_write|raw_fd_write)/, "noninteractive_output", "top-level help and CLI validation output"),
  rule("src/main.zig", "(?:stdoutIsTerminal|stdoutTerminalColumns)", /fixed_descriptor/, "terminal_probe", "top-level help terminal capability probe"),
  rule("benchmarks/activity_progress.zig", "main", /stdio_acquisition/, "benchmark_output", "benchmark report output"),
  rule("src/core/shell_command/command_effect.zig", "(?:expectDirect|expectNativePrintfEquivalent)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/agent/runtime/tests/child_interrupt_flow.zig", "expectPrefixThrough", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/agent/runtime/tests/support.zig", "expectPrefixThrough", /^debug_print$/, "tests", "shared runtime prefix-stability assertion diagnostic"),
  rule("src/core/mcp/sse.zig", "expectDelimiterSplits", /^debug_print$/, "tests", "SSE delimiter split assertion diagnostic"),
  rule("src/core/agent/runtime/tests/context_delta_flow.zig", "(?:expectAppendOnly|expectRuntimeAccessDeltas|expectProjectContextDelta|expectSkillDeltas)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/agent/runtime/tests/host_reminder_flow.zig", "expectAppendOnlyAcrossChange", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/agent/runtime/tests/mcp_tool_prefix_flow.zig", "(?:expectPrefixThrough|expectToolsPrefixExtension|expectDynamicToolsAppendOnly)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/agent/runtime/tests/projection_stability_flow.zig", "(?:expectPrefixThrough|expectConversationExtends|expectConversationBytesExtend)", /^debug_print$/, "tests", "test diagnostics"),
  rule("src/core/rr_gateway/client.zig", "expectHeader", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/workspace/workspace_checkpoints.zig", "expect_restored", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/session_search/root.zig", "(?:expectContains|runSqlite)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/sqlite/reader.zig", "runSqlite", /debug_print/, "tests", "test diagnostics"),
  rule("src/ui/footer/progress_panel_presentation.zig", "(?:expectRowPrefix|expectRowContains)", /debug_print/, "tests", "test diagnostics"),
  rule("src/ui/footer/paint_plan.zig", "expectGenericPickerSelectionAtRow", /^stdio_acquisition$/, "tests", "picker paint assertion constructs a transcript fixture without terminal delivery"),
  rule("src/ui/footer/surface_frame.zig", "(?:surfaceTestShell|prepareWithStaleFooter)", /^stdio_acquisition$/, "tests", "footer measurement and frame preparation tests construct a transcript fixture"),
  rule("src/ui/transcript/resume_projection.zig", "checkResumeProjectionAllocationFailures", /^stdio_acquisition$/, "tests", "detached resume projection allocation-failure fixture"),
  rule("src/ui/transcript/resume_projection.zig", "checkLiveResumeProjectionAllocationFailures", /^stdio_acquisition$/, "tests", "detached live resume projection allocation-failure fixture"),
  rule("src/ui/transcript/runtime.zig", "checkAutoPermissionNoticeAllocationFailures", /^stdio_acquisition$/, "tests", "retained permission notice allocation-failure fixture"),
  rule("src/ui/transcript/runtime.zig", "checkToolDetailResultReplacementAllocationFailures", /^stdio_acquisition$/, "tests", "tool detail replacement allocation-failure fixture"),
  rule("src/ui/transcript/runtime.zig", "expectHistoryReplayBoundary", /^stdio_acquisition$/, "tests", "history replay boundary assertion constructs a transcript fixture"),
  rule("src/ui/transcript/runtime.zig", "placedIdsForTest", /^stdio_acquisition$/, "tests", "placed detail id assertion constructs a detached transcript fixture"),
  rule("src/ui/daemon_catalog_provider.zig", "test_app", /^stdio_acquisition$/, "tests", "catalog provider fixture constructs a detached TranscriptRuntime handle"),
  rule("src/ui/transcript/store.zig", "checkRewritePublicationContinuation", /^stdio_acquisition$/, "tests", "rewrite publication continuation and retirement assertion fixture"),
  rule("src/ui/daemon_render.zig", "detailTestShell", /^stdio_acquisition$/, "tests", "detail projection fixture constructs a detached TranscriptRuntime handle"),
  rule("src/ui/daemon_input.zig", "image_test_app", /^stdio_acquisition$/, "tests", "image input fixture constructs a detached TranscriptRuntime handle"),
  rule("src/ui/daemon_input.zig", "copy_osc52", /^stdio_acquisition$/, "clipboard_control", "bounded base64 OSC52 clipboard control; actual encoder and flush bodies are pinned by the authority audit", /^var output = std\.Io\.File\.stdout\(\)\.writer\(io_mod\.getIo\(\), &buffer\);$/),
  rule("src/core/app/daemon_app.zig", "request_error", /^stdio_acquisition_write$/, "noninteractive_output", "explicit resume attach failure after releasing the interactive terminal", /^(?:try std\.Io\.File\.stderr\(\)\.writeStreamingAll\(io_mod\.getIo\(\), text\);|if \(!busy\) try std\.Io\.File\.stderr\(\)\.writeStreamingAll\(io_mod\.getIo\(\), "\\n"\);)$/),
  rule("src/core/session_search/root.zig", "expectContains", /^debug_print$/, "tests", "session-search assertion diagnostic"),
  rule("src/core/host/registry.zig", "acpRoutingResult", /^debug_print$/, "tests", "captured ACP routing assertion diagnostic"),
  rule("src/test_runner.zig", "(?:runTest|printSkip|mainServer|mainTerminal|log|runner_test_run)", /^debug_print$/, "tests", "dedicated Zig test runner diagnostics"),
  rule("src/core/daemon/cli.zig", "(?:writeSnapshot|writeFailure)", /^stdio_acquisition_write$/, "noninteractive_output", "daemon management CLI snapshot and failure output", /^(?:if \(format == \.json\) )?try std\.Io\.File\.(?:stdout|stderr)\(\)\.writeStreamingAll\(io_mod\.getIo\(\), (?:rendered|"\\n"|"usage: reirin " \+\+ command_specs\.daemon_top_level_spec\.usage \+\+ "\\n")\);$/),
  rule("src/core/daemon/server.zig", "run", /^stdio_acquisition_write$/, "noninteractive_output", "standalone daemon invalid idle override warning", /^try std\.Io\.File\.stderr\(\)\.writeStreamingAll\(io_mod\.getIo\(\), (?:warning|"\\n")\);$/),
  rule("src/core/host/queries.zig", "openStorage", /^stdio_acquisition_write$/, "noninteractive_output", "daemon blob-store unsupported schema preservation warning", /^try std\.Io\.File\.stderr\(\)\.writeStreamingAll\(io_mod\.getIo\(\), warning\);$/),
  rule("src/computer_helper/main.zig", "main", /^stdio_acquisition_write$/, "noninteractive_output", "separate computer helper version, usage and startup failure output", /^(?:try std\.Io\.File\.stdout\(\)\.writeStreamingAll\(init\.io, build_options\.version \+\+ "\\n"\);|std\.Io\.File\.stderr\(\)\.writeStreamingAll\(init\.io, message\) catch \{\};|try std\.Io\.File\.stderr\(\)\.writeStreamingAll\(init\.io, "Usage: reirin-computer \[--state-dir PATH\] agent run\|pair\|unpair\|status\|install\|uninstall \| serve \| --version\\n"\);)$/),
  rule("src/computer_helper/server.zig", "send", /^stdio_acquisition_write$/, "subprocess_protocol_transport", "computer helper newline-delimited protocol transport", /^try std\.Io\.File\.stdout\(\)\.writeStreamingAll\(self\.io, (?:frame|"\\n")\);$/),
  rule("src/main.zig", "reportInteractiveError", /^stdio_acquisition_write$/, "crash_recovery", "localized startup or post-teardown interactive failure report", /^std\.Io\.File\.stderr\(\)\.writeStreamingAll\(io_mod\.getIo\(\), writer\.buffered\(\)\) catch \{\};$/),
];

function rule(
  path: string,
  functionName: string,
  primitive: RegExp,
  category: Category,
  reason: string,
  body?: RegExp,
): AllowRule {
  return { path, functionName: new RegExp(`^${functionName}$`), primitive, category, reason, body };
}

function listZigFiles(root: string, directory = "src"): string[] {
  const absolute = join(root, directory);
  if (!existsSync(absolute)) return [];
  const files: string[] = [];
  for (const entry of readdirSync(absolute)) {
    const path = join(directory, entry);
    const metadata = statSync(join(root, path));
    if (metadata.isDirectory()) files.push(...listZigFiles(root, path));
    else if (entry.endsWith(".zig")) files.push(path);
  }
  return files;
}

// Preserve offsets/newlines while hiding non-executable syntax. Tests may be
// interleaved with production declarations, including before Component().
export function productionZig(source: string): string {
  const chars = source.split("");
  const hide = (start: number, end: number): void => {
    for (let i = start; i < end; i += 1) if (chars[i] !== "\n" && chars[i] !== "\r") chars[i] = " ";
  };
  for (let i = 0; i < source.length;) {
    const start = i;
    if (source.startsWith("//", i) || source.startsWith("\\\\", i)) {
      const newline = source.indexOf("\n", i);
      i = newline < 0 ? source.length : newline;
      hide(start, i);
    } else if (source[i] === '"' || source[i] === "'") {
      const quote = source[i++];
      while (i < source.length) {
        if (source[i] === "\\") i += 2;
        else if (source[i++] === quote) break;
      }
      hide(start, i);
    } else i += 1;
  }
  const code = chars.join("");
  for (const match of code.matchAll(/\btest\s*\{/g)) {
    const start = match.index!;
    hide(start, closingBrace(code, code.indexOf("{", start)) + 1);
  }
  return chars.join("");
}

function closingBrace(code: string, open: number): number {
  let depth = 1;
  for (let i = open + 1; i < code.length; i += 1) {
    if (code[i] === "{") depth += 1;
    if (code[i] === "}" && --depth === 0) return i;
  }
  throw new Error("unterminated Zig body in direct-write audit");
}

export function zigFunctionBodies(source: string): Array<{ name: string; body: string; start: number; end: number }> {
  const code = productionZig(source);
  const functions: Array<{ name: string; body: string; start: number; end: number }> = [];
  for (const match of code.matchAll(/\bfn\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(/g)) {
    let cursor = code.indexOf("(", match.index!);
    let depth = 1;
    while (++cursor < code.length && depth > 0) {
      if (code[cursor] === "(") depth += 1;
      if (code[cursor] === ")") depth -= 1;
    }
    const open = code.indexOf("{", cursor);
    const semicolon = code.indexOf(";", cursor);
    if (open < 0 || (semicolon >= 0 && semicolon < open)) continue;
    const end = closingBrace(code, open);
    functions.push({ name: match[1]!, body: code.slice(open + 1, end), start: match.index!, end });
  }
  return functions;
}

function braceDelta(line: string): number {
  let delta = 0;
  for (const character of line) {
    if (character === "{") delta += 1;
    else if (character === "}") delta -= 1;
  }
  return delta;
}

function assignment(line: string): { target: string; expression: string } | null {
  const match = /\b(?:const|var)\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*:[^=;]+)?\s*=\s*([^;]+);/.exec(line);
  return match ? { target: match[1]!, expression: match[2]!.trim() } : null;
}

function hasVisibleName(
  local: Set<string>,
  topLevel: Set<string>,
  name: string,
): boolean {
  return local.has(name) || topLevel.has(name);
}

function callsVisibleName(
  line: string,
  isVisible: (name: string) => boolean,
): boolean {
  for (const match of line.matchAll(/\b([A-Za-z_][A-Za-z0-9_]*)\s*\(/g)) {
    if (isVisible(match[1]!)) return true;
  }
  return false;
}

function recordStdioProvenance(
  line: string,
  scope: StdioProvenance,
  topLevel: StdioProvenance,
): boolean {
  const value = assignment(line);
  if (!value) return false;

  if (/^std\.Io\.File\.(?:stdout|stderr)$/.test(value.expression)) {
    scope.acquirers.add(value.target);
    return true;
  }
  if (/^std\.Io\.File\.(?:stdout|stderr)\s*\(\s*\)$/.test(value.expression)) {
    scope.handles.add(value.target);
    return true;
  }
  if (/^(?:[A-Za-z_][A-Za-z0-9_]*\.)+(?:stdout|stderr|stdout_file|stderr_file)$/.test(value.expression)) {
    scope.handles.add(value.target);
    return false;
  }

  const called = /^([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\)$/.exec(value.expression)?.[1];
  if (called && hasVisibleName(scope.acquirers, topLevel.acquirers, called)) {
    scope.handles.add(value.target);
    return true;
  }

  const source = /^([A-Za-z_][A-Za-z0-9_]*)$/.exec(value.expression)?.[1];
  if (!source) return false;
  if (hasVisibleName(scope.acquirers, topLevel.acquirers, source)) {
    scope.acquirers.add(value.target);
    return true;
  }
  if (hasVisibleName(scope.handles, topLevel.handles, source)) {
    scope.handles.add(value.target);
  }
  return false;
}

function detectPrimitive(
  path: string,
  line: string,
  functionName: string,
  isStdioAcquirer: (name: string) => boolean,
  isStdioHandle: (name: string) => boolean,
  aliasedAcquisition: boolean,
): string | null {
  const snippet = line.trim();

  const stdio = /std\.Io\.File\.(?:stdout|stderr)\b(?:\s*\(\s*\))?/.test(snippet);
  const acquirerCall = callsVisibleName(snippet, isStdioAcquirer);
  const streamingWrite = /\.writeStreaming(?:All)?\b/.test(snippet);
  if (stdio || aliasedAcquisition || acquirerCall) {
    return streamingWrite ? "stdio_acquisition_write" : "stdio_acquisition";
  }

  if (/std\.posix\.(?:STDOUT|STDERR)_FILENO/.test(snippet)) {
    return /std\.c\.write\(|\bwriteFdAll\(/.test(snippet)
      ? "fixed_fd_write"
      : "fixed_descriptor";
  }
  if (/std\.debug\.print\(/.test(snippet)) return "debug_print";
  if (/std\.c\.write\(/.test(snippet) && functionName === "writeFdAll") return "raw_fd_write";
  if (/\bwriteFdAll\(/.test(snippet)) return "delegated_fd_write";
  if (/\bflush_writer\(/.test(snippet)) return "buffered_stdio_write";

  if (/\.initStreaming\(/.test(snippet)) {
    const source = /\.initStreaming\(\s*([A-Za-z_][A-Za-z0-9_]*)/.exec(snippet)?.[1];
    if (source && isStdioHandle(source)) return "buffered_stdio_acquisition";
  }
  if (/\.(?:stdout|stderr)\s*=\s*&[A-Za-z_][A-Za-z0-9_.]*\.interface/.test(snippet)) {
    return "writer_delegation";
  }
  if (streamingWrite) {
    const receiver = /([A-Za-z_][A-Za-z0-9_.?]*)\.writeStreaming(?:All)?\b/.exec(snippet)?.[1];
    const name = receiver?.split(".").at(-1);
    if (name && (isStdioHandle(name) || /^(?:stdout|stderr|stdout_file|stderr_file)$/.test(name))) {
      return "stdio_write";
    }
  }
  return null;
}

function classify(path: string, functionName: string, primitive: string, snippet: string): Pick<Site, "category" | "reason"> {
  const match = allowlist.find((entry) =>
    entry.path === path &&
    entry.functionName.test(functionName) &&
    entry.primitive.test(primitive) &&
    (!entry.body || entry.body.test(snippet))
  );
  return match
    ? { category: match.category, reason: match.reason }
    : { category: "unclassified", reason: "no matching ownership exception" };
}

function scanFile(root: string, path: string): Site[] {
  if (/(?:^|\/)[^/]*_tests\.zig$/.test(path)) return [];
  const source = readFileSync(join(root, path), "utf8");
  const lines = source.split(/\r?\n/);
  const codeLines = productionZig(source).split(/\r?\n/);
  const sites: Site[] = [];
  let depth = 0;
  let pendingFunction: string | null = null;
  const topLevel: StdioProvenance = { acquirers: new Set(), handles: new Set() };
  let activeFunction: { name: string; depth: number; provenance: StdioProvenance } | null = null;

  for (let index = 0; index < lines.length; index += 1) {
    const line = codeLines[index]!;

    const functionMatch = /^\s*(?:(?:pub|export|extern|inline|noinline)\s+)*fn\s+([A-Za-z_][A-Za-z0-9_]*)/.exec(line);
    if (functionMatch) pendingFunction = functionMatch[1]!;
    if (pendingFunction && line.includes("{")) {
      activeFunction = {
        name: pendingFunction,
        depth,
        provenance: { acquirers: new Set(), handles: new Set() },
      };
      pendingFunction = null;
    }
    const functionName = activeFunction?.name ?? "<top-level>";
    const provenance = activeFunction?.provenance ?? topLevel;
    const aliasedAcquisition = recordStdioProvenance(line, provenance, topLevel);
    const isStdioAcquirer = (name: string) =>
      hasVisibleName(provenance.acquirers, topLevel.acquirers, name);
    const isStdioHandle = (name: string) =>
      hasVisibleName(provenance.handles, topLevel.handles, name);

    // A chained write on the following line is not an acquisition-only probe.
    let primitiveLine = line;
    if (!line.includes(";") && (/std\.Io\.File\.(?:stdout|stderr)\b/.test(line) || callsVisibleName(line, isStdioAcquirer))) {
      for (let next = index + 1; next < codeLines.length; next += 1) {
        primitiveLine += `\n${codeLines[next]}`;
        if (codeLines[next]!.includes(";")) break;
      }
    }
    const primitive = detectPrimitive(
      path,
      primitiveLine,
      functionName,
      isStdioAcquirer,
      isStdioHandle,
      aliasedAcquisition,
    );
    if (primitive) {
      sites.push({
        path,
        line: index + 1,
        functionName,
        primitive,
        snippet: lines[index]!.trim(),
        ...classify(path, functionName, primitive, lines[index]!.trim()),
      });
    }

    depth += braceDelta(line);
    if (activeFunction && depth <= activeFunction.depth) activeFunction = null;
  }
  return sites;
}

function parseRepoRoot(): string {
  const index = process.argv.indexOf("--repo-root");
  return index >= 0 ? process.argv[index + 1] ?? "." : ".";
}

if (import.meta.main) {
const root = parseRepoRoot();
const sites = listZigFiles(root).flatMap((path) => scanFile(root, path));
const failures = sites.filter((site) => site.category === "unclassified");
for (const site of failures) {
  console.error(
    `unclassified_direct_write ${site.path}:${site.line} ` +
      `function=${site.functionName} primitive=${site.primitive}: ${site.snippet}`,
  );
}
if (failures.length > 0) {
  throw new Error(`direct-write audit found ${failures.length} unclassified site(s)`);
}

const frameCommits = sites.filter((site) => site.category === "frame_commit");
if (frameCommits.length !== 1) {
  console.error(`frame_commit expected=1 actual=${frameCommits.length}`);
  throw new Error("direct-write audit requires exactly one normal interactive frame commit");
}

if (process.argv.includes("--inventory")) {
  for (const site of sites) {
    if (site.category === "tests") continue;
    console.log(
      `direct_write path=${site.path} line=${site.line} function=${site.functionName} ` +
        `primitive=${site.primitive} category=${site.category} reason=${JSON.stringify(site.reason)}`,
    );
  }
}

console.log(
  `direct-write audit passed ${relative(process.cwd(), root) || "."} ` +
    `frame_commit=1 classified=${sites.length} unclassified=0`,
);
}
