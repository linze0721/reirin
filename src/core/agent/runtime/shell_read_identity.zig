const std = @import("std");
const command_lex = @import("../../shell_command/command_lex.zig");

const Allocator = std.mem.Allocator;

pub const LineRange = struct {
    start: usize,
    end: usize,
};

pub const Identity = struct {
    /// Owned lexical identity, not a realpath or an assertion about symlinks.
    path: []const u8,
    /// Actual observed source lines, one-based and inclusive, when known.
    range: ?LineRange,
    /// Whether this observation demonstrably includes the entire source.
    full: bool,

    pub fn deinit(self: *Identity, alloc: Allocator) void {
        alloc.free(self.path);
        self.* = undefined;
    }
};

const Arguments = struct {
    action: []const u8 = "run",
    command: []const u8,
    cwd: ?[]const u8 = null,
    workdir: ?[]const u8 = null,
    tty: bool = false,
    detach: bool = false,
    profile: ?[]const u8 = null,
    shell: ?std.json.Value = null,

    fn effectiveCwd(self: Arguments) ?[]const u8 {
        return self.cwd orelse self.workdir;
    }
};

const Result = struct {
    state: []const u8,
    backend: []const u8,
    exit_code: ?i64 = null,
    signal: ?std.json.Value = null,
    termination_indeterminate: bool = false,
    output_truncated: bool = false,
    output_incomplete: bool = false,
    @"error": ?std.json.Value = null,
    output_delta: []const u8,
    timed_out: bool = false,
};

pub const RunIdentity = union(enum) {
    read: Identity,
    write: []const u8,
};

fn decode(comptime T: type, alloc: Allocator, json: []const u8) error{OutOfMemory}!?std.json.Parsed(T) {
    return std.json.parseFromSlice(T, alloc, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn fileIdentityMode(args: Arguments) bool {
    // User startup files can change cwd or redefine the named commands.
    // Flat shell calls omit `profile` and execute in the clean default environment.
    if (args.tty or args.detach or args.shell != null) return false;
    if (args.profile) |profile| {
        return std.mem.eql(u8, profile, "clean");
    }
    return true;
}

fn successfulCompletion(result: Result) bool {
    return std.mem.eql(u8, result.state, "completed") and result.exit_code == 0 and result.signal == null and
        !result.termination_indeterminate and !result.output_incomplete and
        result.@"error" == null and !result.timed_out;
}

fn literalArgv(alloc: Allocator, command: []const u8) error{OutOfMemory}!?command_lex.Argv {
    // The lexer treats CR as whitespace; POSIX shells can use it in names.
    if (std.mem.findScalar(u8, command, '\r') != null or command_lex.unsafe_compound_indicator(command)) return null;
    return command_lex.tokenize_argv(alloc, command) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

const Read = struct {
    path: []const u8,
    kind: enum { full, from_start, range, from_end },
    start: usize = 1,
    end: usize = 0,
    numbered: bool = false,
};

/// Classifies native shell arguments and their unwrapped model-visible result.
/// The caller must also establish ToolResultStatus.success and call/result
/// pairing. Missing success/completeness fields are not evidence of success.
/// Only OutOfMemory escapes; unsupported syntax and malformed JSON return null.
/// The returned identity owns its path and must be deinitialized by the caller.
/// Omitted/null/"." cwd keeps relative operands relative, matching native
/// read_file's default-primary input identity. Explicit absolute cwd creates an
/// absolute identity. Other relative cwd values and '..' components fail closed.
const ParsedShellResult = struct {
    output_delta: []const u8,
    output_truncated: bool,
    json_backing: ?std.json.Parsed(Result) = null,

    fn deinit(self: *ParsedShellResult) void {
        if (self.json_backing) |*backing| backing.deinit();
    }
};

fn xmlShellAttr(header: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + name.len + 3 < header.len) : (i += 1) {
        if (header[i] != ' ') continue;
        if (std.mem.startsWith(u8, header[i + 1 ..], name)) {
            const after = i + 1 + name.len;
            if (after + 1 < header.len and header[after] == '=' and header[after + 1] == '"') {
                const start = after + 2;
                const close = std.mem.indexOfScalarPos(u8, header, start, '"') orelse return null;
                return header[start..close];
            }
        }
    }
    return null;
}

fn parseSuccessfulCapturedResult(alloc: Allocator, result_body: []const u8) error{OutOfMemory}!?ParsedShellResult {
    if (std.mem.startsWith(u8, result_body, "<shell ")) {
        const gt = std.mem.indexOfScalar(u8, result_body, '>') orelse return null;
        const header = result_body[0..gt];
        if (xmlShellAttr(header, "state") != null) return null;
        if (xmlShellAttr(header, "signal") != null) return null;
        if (xmlShellAttr(header, "error") != null) return null;
        const ec = xmlShellAttr(header, "exit_code") orelse return null;
        if (!std.mem.eql(u8, ec, "0")) return null;
        const truncated = if (xmlShellAttr(header, "truncated")) |v| std.mem.eql(u8, v, "true") else false;
        if (gt > 0 and result_body[gt - 1] == '/') {
            return .{ .output_delta = "", .output_truncated = truncated };
        }
        const close_tag = "</shell>";
        if (!std.mem.endsWith(u8, result_body, close_tag)) return null;
        var body = result_body[gt + 1 .. result_body.len - close_tag.len];
        if (body.len > 0 and body[0] == '\n') body = body[1..];
        if (body.len > 0 and body[body.len - 1] == '\n') body = body[0 .. body.len - 1];
        return .{ .output_delta = body, .output_truncated = truncated };
    }
    const parsed_result = try decode(Result, alloc, result_body) orelse return null;
    const result = parsed_result.value;
    if (!successfulCompletion(result) or !std.mem.eql(u8, result.backend, "captured")) {
        parsed_result.deinit();
        return null;
    }
    return .{
        .output_delta = result.output_delta,
        .output_truncated = result.output_truncated,
        .json_backing = parsed_result,
    };
}

/// No filesystem access, shell-effect admission, or shell-write inference occurs.
pub fn classify(alloc: Allocator, arguments: []const u8, result_body: []const u8) error{OutOfMemory}!?Identity {
    const parsed_args = try decode(Arguments, alloc, arguments) orelse return null;
    defer parsed_args.deinit();
    const args = parsed_args.value;
    if (!std.mem.eql(u8, args.action, "run") or !fileIdentityMode(args)) return null;
    var argv = try literalArgv(alloc, args.command) orelse return null;
    defer argv.deinit(alloc);
    const read = parseRead(argv.tokens) orelse return null;
    var outcome = try parseSuccessfulCapturedResult(alloc, result_body) orelse return null;
    defer outcome.deinit();
    if (outcome.output_truncated) return null;
    return readIdentity(alloc, args.effectiveCwd(), read, outcome.output_delta);
}

fn parseRunArguments(alloc: Allocator, arguments: []const u8) std.json.ParseError(std.json.Scanner)!Arguments {
    var scanner = std.json.Scanner.initCompleteInput(alloc, arguments);
    defer scanner.deinit();
    if (try scanner.next() != .object_begin) return error.UnexpectedToken;
    const token = try scanner.nextAllocMax(alloc, .alloc_if_needed, arguments.len);
    defer if (token == .allocated_string) alloc.free(token.allocated_string);
    const key: []const u8 = switch (token) {
        inline .string, .allocated_string => |text| text,
        else => return error.UnexpectedToken,
    };
    if (!std.mem.eql(u8, key, "request")) {
        return std.json.parseFromSliceLeaky(Arguments, alloc, arguments, .{ .ignore_unknown_fields = true });
    }

    // The provider history projection wraps the input in a single request field.
    const args = try std.json.innerParse(Arguments, alloc, &scanner, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_if_needed,
        .max_value_len = arguments.len,
    });
    if (try scanner.next() != .object_end or try scanner.next() != .end_of_document) return error.UnexpectedToken;
    return args;
}

/// Classifies a completed, successful captured run for request projection.
/// Parsed arguments and returned identities belong to the caller's request arena.
pub fn classifyRun(alloc: Allocator, arguments: []const u8, result_body: []const u8) error{OutOfMemory}!?RunIdentity {
    const args = parseRunArguments(alloc, arguments) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!std.mem.eql(u8, args.action, "run") or !fileIdentityMode(args)) return null;
    var argv = try literalArgv(alloc, args.command) orelse return null;
    defer argv.deinit(alloc);
    const read = parseRead(argv.tokens);
    const write = if (read == null) parseWrite(argv.tokens) else null;
    if (read == null and write == null) return null;
    var outcome = try parseSuccessfulCapturedResult(alloc, result_body) orelse return null;
    defer outcome.deinit();
    if (read) |view| {
        if (outcome.output_truncated) return null;
        return .{ .read = (try readIdentity(alloc, args.effectiveCwd(), view, outcome.output_delta)) orelse return null };
    }
    return .{ .write = (try normalizeWritePath(alloc, write.?, args.effectiveCwd())) orelse return null };
}

/// Returns an owned lexical target for a literal single-file shell write.
/// The caller must independently establish successful command completion.
pub fn classifyWriteTarget(alloc: Allocator, arguments_json: []const u8) error{OutOfMemory}!?[]const u8 {
    const parsed_args = try decode(Arguments, alloc, arguments_json) orelse return null;
    defer parsed_args.deinit();
    const args = parsed_args.value;
    if (!std.mem.eql(u8, args.action, "run") or !fileIdentityMode(args)) return null;
    var argv = try literalArgv(alloc, args.command) orelse return null;
    defer argv.deinit(alloc);
    return normalizeWritePath(alloc, parseWrite(argv.tokens) orelse return null, args.effectiveCwd());
}

fn readIdentity(alloc: Allocator, cwd: ?[]const u8, read: Read, output: []const u8) error{OutOfMemory}!?Identity {
    var range: ?LineRange = null;
    var full = read.kind == .full;
    if (!full) {
        // The shell formatter may encode binary output, including every LF,
        // as visible \\xNN tokens without marking whether encoding occurred.
        // Such output cannot establish source line counts or EOF.
        if (std.mem.find(u8, output, "\\x") != null) return null;
        if (read.numbered and !numberedOutput(output, read.start)) return null;
        const count = lineCount(output);
        const requested = read.end - read.start + 1;
        if (count > requested) return null;
        switch (read.kind) {
            .full => unreachable,
            .from_start, .range => {
                if (count > 0) range = .{ .start = read.start, .end = read.start + count - 1 };
                full = read.start == 1 and count < requested;
            },
            // Exactly N output lines cannot distinguish a whole N-line file
            // from the last N lines of a longer file. Keep an unknown range so
            // an edit/full reread may supersede this read, never the reverse.
            .from_end => {
                full = count < requested;
                if (full and count > 0) range = .{ .start = 1, .end = count };
            },
        }
    }

    const path = try normalizePath(alloc, read.path, cwd) orelse return null;
    return .{ .path = path, .range = range, .full = full };
}

fn parseRead(tokens: []const command_lex.ArgvToken) ?Read {
    // Only one literal pipeline is admitted, and only in this exact shape.
    var pipe: ?usize = null;
    for (tokens, 0..) |token, index| {
        if (std.mem.eql(u8, token.raw, "|")) {
            if (pipe != null) return null;
            pipe = index;
        } else if (!literalToken(token.raw)) return null;
    }
    if (pipe) |index| {
        const left = tokens[0..index];
        const right = tokens[index + 1 ..];
        if (left.len < 3 or right.len != 3 or
            !word(left[0], "nl") or !word(left[1], "-ba") or
            !word(right[0], "sed") or !word(right[1], "-n")) return null;
        const path = sourceOperand(left[2..]) orelse return null;
        const range = sedRange(right[2].value) orelse return null;
        return .{ .path = path, .kind = .range, .start = range.start, .end = range.end, .numbered = true };
    }
    if (tokens.len < 2) return null;
    if (word(tokens[0], "cat")) {
        return .{ .path = sourceOperand(tokens[1..]) orelse return null, .kind = .full };
    }
    if (word(tokens[0], "sed")) {
        if (tokens.len < 4 or !word(tokens[1], "-n")) return null;
        const range = sedRange(tokens[2].value) orelse return null;
        return .{
            .path = sourceOperand(tokens[3..]) orelse return null,
            .kind = .range,
            .start = range.start,
            .end = range.end,
        };
    }
    const head = word(tokens[0], "head");
    if (head or word(tokens[0], "tail")) {
        if (tokens.len < 4 or !word(tokens[1], "-n")) return null;
        const count = positiveInteger(tokens[2].value) orelse return null;
        return .{
            .path = sourceOperand(tokens[3..]) orelse return null,
            .kind = if (head) .from_start else .from_end,
            .end = count,
        };
    }
    return null;
}

fn parseWrite(tokens: []const command_lex.ArgvToken) ?[]const u8 {
    if (tokens.len < 2) return null;
    var redirect: ?usize = null;
    for (tokens, 0..) |token, index| {
        if (std.mem.eql(u8, token.raw, ">") or std.mem.eql(u8, token.raw, ">>")) {
            if (redirect != null) return null;
            redirect = index;
        } else if (!literalToken(token.raw)) return null;
    }
    if (redirect) |index| {
        if (index == 0 or index != tokens.len - 2) return null;
        if (word(tokens[0], "cat")) {
            if (index > 1 and sourceOperand(tokens[1..index]) == null) return null;
        } else if (!word(tokens[0], "echo") and !word(tokens[0], "printf")) return null;

        // A bare number immediately before the operator is an I/O descriptor,
        // not an argument. Only ordinary stdout redirects are admitted.
        const prior = tokens[index - 1];
        if (prior.end == tokens[index].start and prior.raw.len > 0) {
            for (prior.raw) |byte| {
                if (!std.ascii.isDigit(byte)) break;
            } else return null;
        }
        return tokens[index + 1].value;
    }
    if (word(tokens[0], "tee")) {
        const append = word(tokens[1], "-a") or word(tokens[1], "--append");
        return sourceOperand(tokens[1 + @as(usize, @intFromBool(append)) ..]);
    }
    if (tokens.len == 4 and word(tokens[0], "sed") and word(tokens[1], "-i") and simpleSedEdit(tokens[2].value)) {
        return sourceOperand(tokens[3..]);
    }
    return null;
}

/// Admit only one substitution or unconditional deletion, not arbitrary sed
/// programs (whose e, r, and w commands can have secondary filesystem effects).
fn simpleSedEdit(script: []const u8) bool {
    if (std.mem.eql(u8, script, "d")) return true;
    if (script.len < 4 or script[0] != 's' or std.mem.findScalar(u8, "/|#@:%,", script[1]) == null) return false;
    const delimiter = script[1];
    var separators: usize = 0;
    var at: usize = 2;
    while (at < script.len) : (at += 1) {
        const byte = script[at];
        if (byte == '\\') {
            at += 1;
            if (at == script.len) return false;
        } else if (byte == delimiter) {
            separators += 1;
            if (separators == 2) {
                for (script[at + 1 ..]) |flag| {
                    if (!std.ascii.isDigit(flag) and std.mem.findScalar(u8, "gipIMm", flag) == null) return false;
                }
                return true;
            }
        }
    }
    return false;
}

fn normalizeWritePath(alloc: Allocator, source: []const u8, cwd: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    if (source.len == 0 or std.mem.eql(u8, source, ".") or std.mem.endsWith(u8, source, "/.") or std.mem.endsWith(u8, source, "/")) return null;
    const path = try normalizePath(alloc, source, cwd) orelse return null;
    if (std.mem.startsWith(u8, path, "/dev/") or std.mem.startsWith(u8, path, "/proc/")) {
        alloc.free(path);
        return null;
    }
    return path;
}

fn word(token: command_lex.ArgvToken, expected: []const u8) bool {
    return std.mem.eql(u8, token.value, expected);
}

fn sourceOperand(tokens: []const command_lex.ArgvToken) ?[]const u8 {
    const source = if (tokens.len == 2 and word(tokens[0], "--"))
        tokens[1].value
    else if (tokens.len == 1 and !std.mem.startsWith(u8, tokens[0].value, "-"))
        tokens[0].value
    else
        return null;
    if (source.len == 0 or std.mem.eql(u8, source, "-")) return null;
    return source;
}

fn positiveInteger(text: []const u8) ?usize {
    if (text.len == 0) return null;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
    const value = std.fmt.parseInt(usize, text, 10) catch return null;
    return if (value > 0) value else null;
}

fn sedRange(text: []const u8) ?LineRange {
    if (text.len < 4 or text[text.len - 1] != 'p') return null;
    const comma = std.mem.findScalar(u8, text, ',') orelse return null;
    const start = positiveInteger(text[0..comma]) orelse return null;
    const end = positiveInteger(text[comma + 1 .. text.len - 1]) orelse return null;
    if (end < start) return null;
    return .{ .start = start, .end = end };
}

/// The shared lexer owns token boundaries/decoding. This only excludes shell
/// evaluation that its argv decoding intentionally does not model. In double
/// quotes it also rejects escapes that the lexer and POSIX shell decode
/// differently (for example, "a\\qb" must not become the identity "aqb").
fn literalToken(raw: []const u8) bool {
    var single = false;
    var double = false;
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        const byte = raw[index];
        if (byte == '\n' or byte == '\r' or byte == 0) return false;
        if (single) {
            if (byte == '\'') single = false;
            continue;
        }
        if (byte == '\\') {
            index += 1;
            if (index >= raw.len or raw[index] == '\n' or raw[index] == '\r') return false;
            if (double and std.mem.findScalar(u8, "\\\"$`", raw[index]) == null) return false;
            continue;
        }
        if (byte == '\'' and !double) {
            single = true;
            continue;
        }
        if (byte == '"') {
            double = !double;
            continue;
        }
        if (byte == '$' or byte == '`') return false;
        if (!double and std.mem.findScalar(u8, ";&|(){}<>*?[~#!", byte) != null) return false;
    }
    return !single and !double;
}

fn lineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    var count: usize = 0;
    for (text) |byte| if (byte == '\n') {
        count += 1;
    };
    return count + @intFromBool(text[text.len - 1] != '\n');
}

fn numberedOutput(text: []const u8, start: usize) bool {
    // A pipeline's exit status proves only sed succeeded. Require nl's actual
    // source-line prefixes, not merged diagnostics or an empty failed source.
    // Logical-page delimiters/reset numbering are deliberately unsupported.
    if (text.len == 0) return false;
    var rest = text;
    var expected = start;
    while (rest.len > 0) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line = rest[0..end];
        const tab = std.mem.findScalar(u8, line, '\t') orelse return false;
        const digits = std.mem.trimStart(u8, line[0..tab], " ");
        if ((positiveInteger(digits) orelse return false) != expected) return false;
        rest = if (end < rest.len) rest[end + 1 ..] else "";
        if (rest.len > 0) expected = std.math.add(usize, expected, 1) catch return false;
    }
    return true;
}

fn normalizePath(alloc: Allocator, source: []const u8, cwd: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(alloc);
    if (std.mem.startsWith(u8, source, "/")) {
        if (std.mem.startsWith(u8, source, "//")) return null;
        try normalized.append(alloc, '/');
    } else if (cwd) |base| {
        if (!std.mem.eql(u8, base, ".")) {
            if (!std.mem.startsWith(u8, base, "/") or std.mem.startsWith(u8, base, "//")) return null;
            try normalized.append(alloc, '/');
            if (!try appendComponents(alloc, &normalized, base)) return null;
        }
    }
    if (!try appendComponents(alloc, &normalized, source)) return null;
    if (normalized.items.len == 0) return null;
    return try normalized.toOwnedSlice(alloc);
}

fn appendComponents(alloc: Allocator, normalized: *std.ArrayList(u8), path: []const u8) error{OutOfMemory}!bool {
    if (std.mem.findScalar(u8, path, 0) != null or
        std.mem.findScalar(u8, path, '\n') != null or
        std.mem.findScalar(u8, path, '\r') != null) return false;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".")) continue;
        // Collapsing a/.. would be unsound when a is a symlink. No historical
        // filesystem lookup can safely reconstruct that path at read time.
        if (std.mem.eql(u8, component, "..")) return false;
        if (normalized.items.len > 0 and normalized.items[normalized.items.len - 1] != '/') try normalized.append(alloc, '/');
        try normalized.appendSlice(alloc, component);
    }
    return true;
}

const testing_result = Result{
    .state = "completed",
    .backend = "captured",
    .exit_code = 0,
    .signal = null,
    .termination_indeterminate = false,
    .output_truncated = false,
    .output_incomplete = false,
    .@"error" = null,
    .output_delta = "",
};

fn testClassify(command: []const u8, cwd: ?[]const u8, result: Result) !?Identity {
    const alloc = std.testing.allocator;
    const arguments = try std.json.Stringify.valueAlloc(alloc, .{
        .action = "run",
        .command = command,
        .cwd = cwd,
        .profile = "clean",
    }, .{});
    defer alloc.free(arguments);
    const body = try std.json.Stringify.valueAlloc(alloc, result, .{});
    defer alloc.free(body);
    return classify(alloc, arguments, body);
}

test "shell read identity accepts literal single-source forms and observed ranges" {
    const cases = [_]struct {
        command: []const u8,
        output: []const u8,
        path: []const u8 = "/work/source.txt",
        range: ?LineRange,
        full: bool,
    }{
        .{ .command = "cat source.txt", .output = "one\ntwo\n", .range = null, .full = true },
        .{ .command = "cat -- source.txt", .output = "", .range = null, .full = true },
        .{ .command = "sed -n '4,8p' source.txt", .output = "four\nfive\n", .range = .{ .start = 4, .end = 5 }, .full = false },
        .{ .command = "sed -n \"1,8p\" source.txt", .output = "one\ntwo", .range = .{ .start = 1, .end = 2 }, .full = true },
        .{ .command = "nl -ba source.txt | sed -n '4,8p'", .output = "     4\tfour\n     5\tfive\n", .range = .{ .start = 4, .end = 5 }, .full = false },
        .{ .command = "head -n 2 source.txt", .output = "one\ntwo\n", .range = .{ .start = 1, .end = 2 }, .full = false },
        .{ .command = "head -n 8 source.txt", .output = "one\ntwo", .range = .{ .start = 1, .end = 2 }, .full = true },
        .{ .command = "tail -n 2 source.txt", .output = "last\nlines\n", .range = null, .full = false },
        .{ .command = "tail -n 8 source.txt", .output = "one\ntwo", .range = .{ .start = 1, .end = 2 }, .full = true },
        .{ .command = "tail -n 8 source.txt", .output = "", .range = null, .full = true },
        .{ .command = "cat './source.txt'", .output = "", .range = null, .full = true },
        .{ .command = "cat /work//./source.txt", .output = "", .range = null, .full = true },
        .{ .command = "cat 'some file.txt'", .output = "", .path = "/work/some file.txt", .range = null, .full = true },
        .{ .command = "cat some\\ file.txt", .output = "", .path = "/work/some file.txt", .range = null, .full = true },
        .{ .command = "cat 'literal$*.txt'", .output = "", .path = "/work/literal$*.txt", .range = null, .full = true },
        .{ .command = "cat -- -file", .output = "", .path = "/work/-file", .range = null, .full = true },
    };
    for (cases) |case| {
        var result = testing_result;
        result.output_delta = case.output;
        var identity = (try testClassify(case.command, "/work/./", result)) orelse return error.TestUnexpectedResult;
        defer identity.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.path, identity.path);
        try std.testing.expectEqualDeep(case.range, identity.range);
        try std.testing.expectEqual(case.full, identity.full);
    }
}

test "shell read identity rejects shell evaluation and ambiguous source syntax" {
    const commands = [_][]const u8{
        "",                                   "cat",                                         "cat -",                                   "cat -- -",                        "cat -n source.txt",             "cat --number source.txt",
        "cat source.txt other.txt",           "cat *.txt",                                   "cat source?.txt",                         "cat [ab].txt",                    "cat ~/source.txt",              "cat $FILE",
        "cat \"$FILE\"",                      "cat $(pwd)/source.txt",                       "cat `pwd`/source.txt",                    "cat source.txt > copy.txt",       "cat < source.txt",              "cat source.txt 2>/dev/null",
        "cat source.txt; true",               "cat source.txt && true",                      "cat source.txt || true",                  "cat source.txt &",                "cat source.txt\ncat other.txt", "cat source.txt # comment",
        "cat source.txt | cat",               "cd /work && cat source.txt",                  "env cat source.txt",                      "command cat source.txt",          "/bin/cat source.txt",           "sed -n '1,3p;5,8p' source.txt",
        "sed -n '1,3p' source.txt other.txt", "sed -n '0,3p' source.txt",                    "sed -n '8,3p' source.txt",                "sed -n '1,3p;w copy' source.txt", "sed -i -n '1,3p' source.txt",   "head -n 0 source.txt",
        "head -n +3 source.txt",              "head -n -3 source.txt",                       "head -c 3 source.txt",                    "head -3 source.txt",              "tail -n +3 source.txt",         "tail -f -n 3 source.txt",
        "nl source.txt | sed -n '1,3p'",      "nl -ba source.txt other.txt | sed -n '1,3p'", "nl -ba source.txt | sed -n '1,3p' | cat", "cat \"a\\qb\"",                   "cat 'unterminated",             "cat source.txt\\",
        "cat source\x00.txt",                 "cat \xff",                                    "cat ../source.txt",                       "cat /work/link/../source.txt",    "cat //work/source.txt",
    };
    for (commands) |command| {
        try std.testing.expect((try testClassify(command, "/work", testing_result)) == null);
    }
}

test "shell read identity requires explicit complete successful captured result" {
    const alloc = std.testing.allocator;
    const args = "{\"action\":\"run\",\"command\":\"cat /work/source.txt\",\"profile\":\"clean\"}";
    const missing = [_][]const u8{
        "{}", "{\"exit_code\":0}", "plain output", "{\"state\":\"completed\",\"backend\":\"captured\",\"exit_code\":0}",
    };
    for (missing) |body| try std.testing.expect((try classify(alloc, args, body)) == null);
    inline for (.{ "output_truncated", "output_incomplete", "termination_indeterminate", "timed_out" }) |field| {
        var result = testing_result;
        @field(result, field) = true;
        try std.testing.expect((try testClassify("cat /work/source.txt", null, result)) == null);
    }
    var result = testing_result;
    result.exit_code = 1;
    try std.testing.expect((try testClassify("cat /work/source.txt", null, result)) == null);
    result.exit_code = null;
    try std.testing.expect((try testClassify("cat /work/source.txt", null, result)) == null);
    result = testing_result;
    result.state = "running";
    try std.testing.expect((try testClassify("cat /work/source.txt", null, result)) == null);
    result.state = "stopped";
    try std.testing.expect((try testClassify("cat /work/source.txt", null, result)) == null);
    result = testing_result;
    result.backend = "tty";
    try std.testing.expect((try testClassify("cat /work/source.txt", null, result)) == null);
    result = testing_result;
    result.signal = .{ .integer = 9 };
    try std.testing.expect((try testClassify("cat /work/source.txt", null, result)) == null);
    result = testing_result;
    result.@"error" = .{ .string = "TimeoutExpired" };
    try std.testing.expect((try testClassify("cat /work/source.txt", null, result)) == null);
}

test "shell run identity recognizes clean reads and writes in either argument envelope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const body = try std.json.Stringify.valueAlloc(alloc, testing_result, .{});
    for ([_]struct { command: []const u8, write: bool }{
        .{ .command = "cat source.txt", .write = false },
        .{ .command = "printf x > target.txt", .write = true },
    }) |case| {
        const request = .{ .action = "run", .command = case.command, .cwd = "/work", .profile = "clean" };
        const flat = try std.json.Stringify.valueAlloc(alloc, request, .{});
        const wrapped = try std.json.Stringify.valueAlloc(alloc, .{ .request = request }, .{});
        for ([_][]const u8{ flat, wrapped }) |args| {
            const identity = (try classifyRun(alloc, args, body)) orelse return error.TestUnexpectedResult;
            if (case.write) {
                try std.testing.expect(identity == .write);
                try std.testing.expectEqualStrings("/work/target.txt", identity.write);
            } else {
                try std.testing.expect(identity == .read);
                try std.testing.expectEqualStrings("/work/source.txt", identity.read.path);
            }
        }
    }
}

test "shell run identity excludes nonzero exits and explicit user profile while accepting flat default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var failed = testing_result;
    failed.exit_code = 1;
    const failed_body = try std.json.Stringify.valueAlloc(alloc, failed, .{});
    const body = try std.json.Stringify.valueAlloc(alloc, testing_result, .{});
    for ([_][]const u8{ "cat source.txt", "printf x > target.txt" }) |command| {
        const clean = try std.json.Stringify.valueAlloc(alloc, .{ .action = "run", .command = command, .profile = "clean" }, .{});
        try std.testing.expect((try classifyRun(alloc, clean, failed_body)) == null);
        const flat = try std.json.Stringify.valueAlloc(alloc, .{ .command = command }, .{});
        try std.testing.expect((try classifyRun(alloc, flat, body)) != null);
        const default = try std.json.Stringify.valueAlloc(alloc, .{ .request = .{ .action = "run", .command = command } }, .{});
        try std.testing.expect((try classifyRun(alloc, default, body)) != null);
        const user = try std.json.Stringify.valueAlloc(alloc, .{ .action = "run", .command = command, .profile = "user" }, .{});
        try std.testing.expect((try classifyRun(alloc, user, body)) == null);
    }
}

test "shell read identity rejects incompatible native call modes" {
    const alloc = std.testing.allocator;
    const body = try std.json.Stringify.valueAlloc(alloc, testing_result, .{});
    defer alloc.free(body);
    const arguments = [_][]const u8{
        "{\"action\":\"interact\",\"command\":\"cat /work/source.txt\",\"profile\":\"clean\"}",
        "{\"action\":\"run\",\"command\":\"cat /work/source.txt\",\"tty\":true,\"profile\":\"clean\"}",
        "{\"action\":\"run\",\"command\":\"cat /work/source.txt\",\"profile\":\"user\"}",
        "{\"action\":\"run\",\"command\":\"cat /work/source.txt\",\"profile\":\"clean\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/custom\"}}",
    };
    for (arguments) |args| try std.testing.expect((try classify(alloc, args, body)) == null);
    var flat = (try classify(alloc, "{\"command\":\"cat /work/source.txt\"}", "<shell exit_code=\"0\">\nhello\n</shell>")) orelse return error.TestUnexpectedResult;
    defer flat.deinit(alloc);
    try std.testing.expectEqualStrings("/work/source.txt", flat.path);
    try std.testing.expect(flat.full);
}

test "shell read identity does not invent ranges from escaped or impossible output" {
    var result = testing_result;
    result.output_delta = "one\\x0atwo\\x0a";
    try std.testing.expect((try testClassify("tail -n 8 source.txt", "/work", result)) == null);
    try std.testing.expect((try testClassify("head -n 8 source.txt", "/work", result)) == null);
    var cat = (try testClassify("cat source.txt", "/work", result)) orelse return error.TestUnexpectedResult;
    defer cat.deinit(std.testing.allocator);
    try std.testing.expect(cat.full);
    result.output_delta = "one\ntwo\nthree\n";
    try std.testing.expect((try testClassify("sed -n '1,2p' source.txt", "/work", result)) == null);
    try std.testing.expect((try testClassify("head -n 2 source.txt", "/work", result)) == null);
}

test "shell read identity rejects unproven upstream pipeline reads" {
    const outputs = [_][]const u8{
        "",                                                  "nl: source.txt: No such file or directory\n", "one\ntwo\n",
        "     1\tone\n     1\ttwo\n",                        "\n",                                          "     2\ttwo\n",
        "     1\tone\nnl: source.txt: Input/output error\n",
    };
    for (outputs) |output| {
        var result = testing_result;
        result.output_delta = output;
        try std.testing.expect((try testClassify("nl -ba source.txt | sed -n '1,8p'", "/work", result)) == null);
    }
}

test "shell read identity matches default-relative paths without guessing a workspace" {
    const relative = [_]struct { command: []const u8, cwd: ?[]const u8, expected: []const u8 }{
        .{ .command = "cat source.txt", .cwd = null, .expected = "source.txt" },
        .{ .command = "cat ./source.txt", .cwd = ".", .expected = "source.txt" },
        .{ .command = "cat a//./b", .cwd = null, .expected = "a/b" },
    };
    for (relative) |case| {
        var identity = (try testClassify(case.command, case.cwd, testing_result)) orelse return error.TestUnexpectedResult;
        defer identity.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.expected, identity.path);
    }
    try std.testing.expect((try testClassify("cat source.txt", "subdir", testing_result)) == null);
    try std.testing.expect((try testClassify("cat source.txt", "/work/link/..", testing_result)) == null);
    var identity = (try testClassify("cat /work/source.txt", null, testing_result)) orelse return error.TestUnexpectedResult;
    defer identity.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/work/source.txt", identity.path);
}

test "shell write identity normalizes literal single-file targets" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { command: []const u8, expected: []const u8 }{
        .{ .command = "cat > ./dir//file", .expected = "/work/dir/file" },
        .{ .command = "cat source>>'some file'", .expected = "/work/some file" },
        .{ .command = "printf '%s' 'a | b' >file", .expected = "/work/file" },
        .{ .command = "tee -a -- -file", .expected = "/work/-file" },
        .{ .command = "sed -i 's|old|new|g' /work/file", .expected = "/work/file" },
    };
    for (cases) |case| {
        const arguments = try std.json.Stringify.valueAlloc(alloc, .{ .action = "run", .command = case.command, .cwd = "/work/.", .profile = "clean" }, .{});
        defer alloc.free(arguments);
        const path = (try classifyWriteTarget(alloc, arguments)) orelse return error.TestUnexpectedResult;
        defer alloc.free(path);
        try std.testing.expectEqualStrings(case.expected, path);
    }
}

test "shell write identity refuses ambiguous syntax and execution modes" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "cat > file | cat",           "cat > file && true", "cat > file\necho no", "cat > file > other",       "cat > $FILE",           "cat > *.zig",                "cat > ../file",
        "cat > file\r",               "cat > /dev/stdout",  "cat > .",             "cat > dir/.",              "tee dir/",              "echo 2> file",               "cat >& 2",
        "cat > file # comment",       "tee first second",   "tee file | cat",      "sed -i.bak 's/a/b/' file", "sed -i 's/a/b/e' file", "sed -i 's/a/b/w copy' file", "sed -i 's/a/b/;w copy' file",
        "sed -i 's/a/b/' file other",
    }) |command| {
        const arguments = try std.json.Stringify.valueAlloc(alloc, .{ .action = "run", .command = command, .profile = "clean" }, .{});
        defer alloc.free(arguments);
        try std.testing.expect((try classifyWriteTarget(alloc, arguments)) == null);
    }
    for ([_][]const u8{
        "{\"action\":\"interact\",\"command\":\"cat > file\",\"profile\":\"clean\"}",
        "{\"action\":\"run\",\"command\":\"cat > file\",\"cwd\":\"relative\",\"profile\":\"clean\"}",
        "{\"action\":\"run\",\"command\":\"cat > file\",\"profile\":\"user\"}",
        "{\"action\":\"run\",\"command\":\"cat > file\",\"tty\":true,\"profile\":\"clean\"}",
    }) |arguments| try std.testing.expect((try classifyWriteTarget(alloc, arguments)) == null);
    const flat_write = (try classifyWriteTarget(alloc, "{\"command\":\"cat > /work/file\"}")) orelse return error.TestUnexpectedResult;
    defer alloc.free(flat_write);
    try std.testing.expectEqualStrings("/work/file", flat_write);
}
