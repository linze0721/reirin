const std = @import("std");
const builtin = @import("builtin");
const Language = @import("../../config/code_language.zig").Language;
const jsonrpc = @import("../../shared/jsonrpc.zig");
const test_tier = @import("test_tier");
const Allocator = std.mem.Allocator;

pub const Event = union(enum) {
    /// A literal tool call. Both slices belong to the scanner until deinit.
    call: struct { name: []const u8, arguments_json: []const u8 },
    /// A construct whose tool call the scanner cannot prove.
    barrier,
};

const max_pending = 256 * 1024;
const max_depth = 128;
const max_canonical_depth = 256;
const ParseError = Allocator.Error || error{Ambiguous};

pub const Scanner = struct {
    alloc: Allocator,
    results: std.heap.ArenaAllocator,
    language: Language,
    native: std.json.Scanner,
    native_root_seen: bool = false,
    native_done: bool = false,
    native_code_seen: bool = false,
    native_key_len: u8 = 0,
    native_key_code: bool = false,
    code: std.ArrayList(u8) = .empty,
    origin: usize = 0,
    lex: Lexer = .{},
    candidate: std.ArrayList(Token) = .empty,
    candidate_start: usize = 0,
    call_parens: usize = 0,
    grouping: usize = 0,
    head: enum { start, property, tools, dot, call } = .start,
    events: std.ArrayList(Event) = .empty,
    consumed: usize = 0,
    stopped: bool = false,
    barrier_consumed: bool = false,

    pub fn init(alloc: Allocator, language: Language) Scanner {
        return .{
            .alloc = alloc,
            .results = std.heap.ArenaAllocator.init(alloc),
            .language = language,
            .native = std.json.Scanner.initStreaming(alloc),
        };
    }

    pub fn deinit(self: *Scanner) void {
        self.native.deinit();
        self.code.deinit(self.alloc);
        self.candidate.deinit(self.alloc);
        self.events.deinit(self.alloc);
        self.results.deinit();
    }

    /// Decode the top-level `code` string in streaming native arguments JSON.
    pub fn feedNativeArguments(self: *Scanner, chunk: []const u8) !void {
        if (self.stopped or self.native_done or chunk.len == 0) return;
        self.native.feedInput(chunk);
        while (!self.stopped) {
            const token = self.native.next() catch |err| switch (err) {
                error.BufferUnderrun => return,
                error.OutOfMemory => return err,
                else => return self.stop(),
            };
            const depth = self.native.stackHeight();
            if (!self.native_root_seen) {
                self.native_root_seen = true;
                if (token != .object_begin) return self.stop();
                continue;
            }
            if (depth > max_depth) return self.stop();
            if (depth == 0) {
                self.native_done = true;
                return;
            }
            if (depth != 1) {
                self.native_key_code = false;
                continue;
            }
            switch (token) {
                .partial_string, .string => |s| try self.native_string(s, token == .string),
                inline .partial_string_escaped_1,
                .partial_string_escaped_2,
                .partial_string_escaped_3,
                .partial_string_escaped_4,
                => |s| try self.native_string(&s, false),
                else => self.native_key_code = false,
            }
        }
    }

    /// True once the first native arguments object's closing brace was read.
    pub fn nativeComplete(self: *const Scanner) bool {
        return self.native_done;
    }

    fn native_string(self: *Scanner, text: []const u8, complete: bool) !void {
        if (self.native.string_is_object_key) {
            const key = "code";
            if (self.native_key_len <= key.len) {
                if (std.mem.startsWith(u8, key[self.native_key_len..], text)) {
                    self.native_key_len += @intCast(text.len);
                } else {
                    self.native_key_len = key.len + 1;
                }
            }
            if (complete) {
                self.native_key_code = self.native_key_len == key.len;
                self.native_key_len = 0;
                if (self.native_key_code) {
                    if (self.native_code_seen) return self.stop();
                    self.native_code_seen = true;
                }
            }
        } else if (self.native_key_code) {
            try self.feedCode(text);
            if (complete) self.native_key_code = false;
        }
    }

    /// Feed already-decoded code from a text block.
    pub fn feedCode(self: *Scanner, chunk: []const u8) !void {
        var remaining = chunk;
        while (!self.stopped and remaining.len > 0) {
            const keep = if (self.call_parens != 0) self.candidate_start else self.lex.pending_start();
            const pending = self.origin + self.code.items.len - keep;
            const count = @min(remaining.len, 4096, max_pending - pending);
            if (count == 0) return self.stop();
            const drop = keep - self.origin;
            if (drop == self.code.items.len) {
                self.code.clearRetainingCapacity();
                self.origin = keep;
            } else if (drop >= pending or self.code.items.len + count > max_pending) {
                @memmove(self.code.items[0..pending], self.code.items[drop..]);
                self.code.items.len = pending;
                self.origin = keep;
            }
            try self.code.appendSlice(self.alloc, remaining[0..count]);
            remaining = remaining[count..];
            const source: Source = .{ .origin = self.origin, .bytes = self.code.items };
            while (self.lex.next_token(self.language, source)) |token| {
                try self.accept_token(source, token);
                if (self.stopped) break;
            }
        }
    }

    fn accept_token(self: *Scanner, source: Source, token: Token) !void {
        if (token.kind == .unknown) return self.stop();
        if (token.kind == .newline) {
            if (self.language == .python and self.grouping == 0) self.head = .start;
            return;
        }
        switch (token.symbol) {
            '(', '[', '{' => self.grouping += 1,
            ')', ']', '}' => self.grouping -|= 1,
            else => {},
        }
        if (self.call_parens != 0) {
            if (token.symbol == '(') self.call_parens += 1;
            if (token.symbol == ')') self.call_parens -= 1;
            if (self.call_parens != 0) {
                try self.candidate.append(self.alloc, token);
                return;
            }
            try self.finish_call(source);
            self.head = .start;
            return;
        }
        // The lexer omits comments, whitespace, and explicit line continuations.
        const word = if (token.kind == .identifier) source.span(token.start, token.end) else "";
        self.head = switch (self.head) {
            .start => if (std.mem.eql(u8, word, "tools")) .tools else if (token.symbol == '.') .property else .start,
            .property => if (token.symbol == '.') .property else .start,
            .tools => if (token.symbol == '.') .dot else if (std.mem.eql(u8, word, "tools")) .tools else .start,
            .dot => if (std.mem.eql(u8, word, "call")) .call else if (token.symbol == '.') .property else .start,
            .call => blk: {
                if (token.symbol == '(') {
                    self.call_parens = 1;
                    self.candidate_start = token.end;
                    self.candidate.clearRetainingCapacity();
                } else if (self.language == .lua and (token.kind == .string or token.symbol == '{')) {
                    return self.stop();
                }
                break :blk if (token.symbol == '.') .property else if (std.mem.eql(u8, word, "tools")) .tools else .start;
            },
        };
    }

    fn finish_call(self: *Scanner, source: Source) !void {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        var parser: LiteralParser = .{
            .alloc = scratch.allocator(),
            .language = self.language,
            .source = source,
            .tokens = self.candidate.items,
        };
        const name = parser.string() catch |err| switch (err) {
            error.Ambiguous => return self.stop(),
            else => return err,
        };
        if (name.len == 0 or name.len > 255 or std.mem.findScalar(u8, name, 0) != null or !parser.take(',')) return self.stop();
        const value = parser.value(0) catch |err| switch (err) {
            error.Ambiguous => return self.stop(),
            else => return err,
        };
        if (self.language != .lua) _ = parser.take(',');
        if (parser.index != parser.tokens.len) return self.stop();
        const results = self.results.allocator();
        var output: std.Io.Writer.Allocating = .init(results);
        defer output.deinit();
        value.write(&output.writer, self.language) catch return error.OutOfMemory;
        if (output.written().len > max_pending) return self.stop();
        try self.events.append(self.alloc, .{ .call = .{
            .arguments_json = try output.toOwnedSlice(),
            .name = try results.dupe(u8, name),
        } });
    }

    fn stop(self: *Scanner) void {
        self.stopped = true;
    }

    /// Next event in source order, or null until more input arrives.
    pub fn next(self: *Scanner) ?Event {
        if (self.consumed < self.events.items.len) {
            const event = self.events.items[self.consumed];
            self.consumed += 1;
            if (self.consumed == self.events.items.len) {
                self.events.clearRetainingCapacity();
                self.consumed = 0;
            }
            return event;
        }
        if (self.stopped and !self.barrier_consumed) {
            self.barrier_consumed = true;
            return .barrier;
        }
        return null;
    }
};

const Source = struct {
    origin: usize,
    bytes: []const u8,

    fn end(self: Source) usize {
        return self.origin + self.bytes.len;
    }

    fn at(self: Source, index: usize) u8 {
        return self.bytes[index - self.origin];
    }

    fn span(self: Source, start: usize, stop_at: usize) []const u8 {
        return self.bytes[start - self.origin .. stop_at - self.origin];
    }
};

const StringToken = struct {
    quote: u8,
    start: usize,
    end: usize,
    raw: bool = false,
    long: bool = false,
    multiline: bool = false,
    unsupported: bool = false,
};

const Token = struct {
    kind: enum { identifier, number, string, punctuation, newline, unknown },
    start: usize,
    end: usize,
    symbol: u8 = 0,
    string: ?StringToken = null,
};

const Lexer = struct {
    const Quoted = struct {
        value: StringToken,
        token_start: usize,
        width: u8,
        interpolated: bool = false,
        substitution: bool = false,
        escaped: bool = false,
    };
    const Long = struct {
        level: usize,
        content: usize,
        close_at: ?usize = null,
        close_level: usize = 0,
        comment: bool,
    };
    const Frame = struct { quoted: Quoted, braces: usize = 0 };
    const Slash = enum { expression, division, ambiguous };
    const Mode = union(enum) {
        idle,
        identifier,
        number,
        quoted: Quoted,
        line_comment,
        block_comment,
        long_opener: struct { level: usize = 0, comment: bool },
        long: Long,
        regex: struct { class: bool = false, escaped: bool = false },
        regex_flags,
    };

    cursor: usize = 0,
    start: usize = 0,
    mode: Mode = .idle,
    slash: Slash = .expression,
    frames: [max_depth]Frame = undefined,
    frame_count: usize = 0,

    fn pending_start(self: *const Lexer) usize {
        if (self.frame_count != 0) return self.frames[0].quoted.token_start;
        return switch (self.mode) {
            .idle => self.cursor,
            .quoted => |quoted| quoted.token_start,
            else => self.start,
        };
    }

    fn next_token(self: *Lexer, lang: Language, source: Source) ?Token {
        const end = source.end();
        while (self.cursor < end) {
            const c = source.at(self.cursor);
            switch (self.mode) {
                .idle => {
                    self.start = self.cursor;
                    if (lang == .javascript and c >= 0x80) {
                        if (javascript_space(source, self.cursor)) |width| {
                            if (width == 0) return null;
                            self.cursor += width;
                            continue;
                        }
                    }
                    if (is_space(c)) {
                        self.cursor += 1;
                        if (lang == .python and (c == '\n' or c == '\r') and self.frame_count == 0) {
                            return self.token(.newline, 0);
                        }
                        continue;
                    }
                    if (lang == .python and c == '\\') {
                        if (end - self.cursor < 2) return null;
                        switch (source.at(self.cursor + 1)) {
                            '\n' => self.cursor += 2,
                            '\r' => {
                                if (end - self.cursor < 3) return null;
                                self.cursor += if (source.at(self.cursor + 2) == '\n') @as(usize, 3) else 2;
                            },
                            else => return self.token(.unknown, 0),
                        }
                        continue;
                    }
                    if (lang == .python and c == '#') {
                        self.cursor += 1;
                        self.mode = .line_comment;
                        continue;
                    }
                    if (lang == .javascript and c == '/') {
                        if (end - self.cursor < 2) return null;
                        switch (source.at(self.cursor + 1)) {
                            '/' => {
                                self.cursor += 2;
                                self.mode = .line_comment;
                            },
                            '*' => {
                                self.cursor += 2;
                                self.mode = .block_comment;
                            },
                            else => switch (self.slash) {
                                .expression => {
                                    self.cursor += 1;
                                    self.mode = .{ .regex = .{} };
                                },
                                .division => {
                                    self.cursor += 1;
                                    self.slash = .expression;
                                    if (self.frame_count == 0) return self.token(.punctuation, '/');
                                },
                                .ambiguous => return self.token(.unknown, 0),
                            },
                        }
                        continue;
                    }
                    if (lang == .javascript and c == '\\') return self.token(.unknown, 0);
                    if (lang == .lua and c == '-') {
                        if (end - self.cursor < 2) return null;
                        if (source.at(self.cursor + 1) == '-') {
                            if (end - self.cursor < 3) return null;
                            self.cursor += 2;
                            if (source.at(self.cursor) == '[') {
                                self.cursor += 1;
                                self.mode = .{ .long_opener = .{ .comment = true } };
                            } else {
                                self.mode = .line_comment;
                            }
                            continue;
                        }
                    }
                    if (lang == .lua and c == '[') {
                        self.cursor += 1;
                        self.mode = .{ .long_opener = .{ .comment = false } };
                        continue;
                    }
                    if (is_quote(lang, c)) {
                        if (!self.open_quote(lang, source, "")) return null;
                        continue;
                    }
                    if (is_ident_start(lang, c)) {
                        self.cursor += 1;
                        self.mode = .identifier;
                        continue;
                    }
                    if (c == '.') {
                        if (end - self.cursor < 2) return null;
                        if (lang == .lua and source.at(self.cursor + 1) == '.') {
                            self.cursor += 2;
                            if (self.frame_count == 0) return self.token(.punctuation, 0);
                            continue;
                        }
                    }
                    if (std.ascii.isDigit(c) or (c == '.' and std.ascii.isDigit(source.at(self.cursor + 1)))) {
                        self.cursor += 1;
                        self.mode = .number;
                        continue;
                    }
                    self.cursor += 1;
                    if (lang == .javascript) self.slash = switch (c) {
                        ')', '}' => .ambiguous,
                        ']' => .division,
                        // Post-increment/decrement cannot introduce a regex. Keep the
                        // distinction conservative when their two bytes are not parsed.
                        '+', '-' => if (self.slash == .division) .ambiguous else .expression,
                        else => .expression,
                    };
                    if (self.frame_count == 0) return self.token(.punctuation, c);
                    const frame = &self.frames[self.frame_count - 1];
                    if (c == '{') frame.braces += 1;
                    if (c == '}') {
                        if (frame.braces == 0) {
                            self.frame_count -= 1;
                            self.start = frame.quoted.token_start;
                            self.mode = .{ .quoted = frame.quoted };
                        } else {
                            frame.braces -= 1;
                        }
                    }
                },
                .identifier => {
                    if (lang == .javascript and c >= 0x80) {
                        if (javascript_space(source, self.cursor)) |width| {
                            if (width == 0) return null;
                        } else {
                            self.cursor += 1;
                            continue;
                        }
                    } else if (is_ident_continue(lang, c)) {
                        self.cursor += 1;
                        continue;
                    }
                    const text = source.span(self.start, self.cursor);
                    if (lang == .python and is_quote(lang, c) and python_prefix(text)) {
                        if (!self.open_quote(lang, source, text)) return null;
                        continue;
                    }
                    if (lang == .javascript) {
                        self.slash = if (js_regex_prefix(text)) .expression else .division;
                    }
                    self.mode = .idle;
                    if (self.frame_count == 0) return self.token(.identifier, 0);
                },
                .number => {
                    const previous = source.at(self.cursor - 1);
                    if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or
                        ((c == '+' or c == '-') and (previous == 'e' or previous == 'E' or previous == 'p' or previous == 'P')))
                    {
                        self.cursor += 1;
                        continue;
                    }
                    self.mode = .idle;
                    self.slash = .division;
                    if (self.frame_count == 0) return self.token(.number, 0);
                },
                .quoted => |*quoted| {
                    if (quoted.escaped) {
                        quoted.escaped = false;
                        self.cursor += 1;
                        continue;
                    }
                    if (c == '\\') {
                        quoted.escaped = true;
                        self.cursor += 1;
                        continue;
                    }
                    if (c == quoted.value.quote) {
                        const width: usize = quoted.width;
                        if (end - self.cursor < width) return null;
                        if (width == 1 or (source.at(self.cursor + 1) == c and source.at(self.cursor + 2) == c)) {
                            var value = quoted.value;
                            value.end = self.cursor;
                            value.unsupported = value.unsupported or quoted.substitution;
                            const start = quoted.token_start;
                            self.cursor += width;
                            self.mode = .idle;
                            self.slash = .division;
                            if (self.frame_count == 0) return .{ .kind = .string, .start = start, .end = self.cursor, .string = value };
                            continue;
                        }
                    }
                    if (quoted.interpolated and ((lang == .javascript and c == '$') or (lang == .python and c == '{'))) {
                        if (end - self.cursor < 2) return null;
                        const next = source.at(self.cursor + 1);
                        if (lang == .python and next == '{') {
                            self.cursor += 2;
                            continue;
                        }
                        if (lang == .python or next == '{') {
                            if (self.frame_count == self.frames.len) return self.token(.unknown, 0);
                            quoted.substitution = true;
                            self.frames[self.frame_count] = .{ .quoted = quoted.* };
                            self.frame_count += 1;
                            self.cursor += if (lang == .javascript) @as(usize, 2) else 1;
                            self.mode = .idle;
                            self.slash = .expression;
                            continue;
                        }
                    }
                    self.cursor += 1;
                },
                .line_comment => {
                    if (c == '\r' or c == '\n') {
                        self.mode = .idle;
                        continue;
                    }
                    if (lang == .javascript and c == 0xe2) {
                        if (end - self.cursor < 3) return null;
                        if (source.at(self.cursor + 1) == 0x80 and (source.at(self.cursor + 2) == 0xa8 or source.at(self.cursor + 2) == 0xa9)) {
                            self.cursor += 3;
                            self.mode = .idle;
                            continue;
                        }
                    }
                    self.cursor += 1;
                },
                .block_comment => {
                    if (c == '*') {
                        if (end - self.cursor < 2) return null;
                        if (source.at(self.cursor + 1) == '/') {
                            self.cursor += 2;
                            self.mode = .idle;
                            continue;
                        }
                    }
                    self.cursor += 1;
                },
                .long_opener => |*opener| {
                    switch (c) {
                        '=' => {
                            opener.level += 1;
                            self.cursor += 1;
                        },
                        '[' => {
                            self.cursor += 1;
                            // Copy the opener payload before writing its union storage.
                            const level = opener.level;
                            const comment = opener.comment;
                            self.mode = .{ .long = .{ .level = level, .content = self.cursor, .comment = comment } };
                        },
                        else => {
                            if (opener.comment) {
                                self.mode = .line_comment;
                            } else {
                                self.cursor = self.start + 1;
                                self.mode = .idle;
                                return self.token(.punctuation, '[');
                            }
                        },
                    }
                },
                .long => |*long| {
                    if (long.close_at) |close| {
                        if (c == ']' and long.close_level == long.level) {
                            const is_comment = long.comment;
                            const content = long.content;
                            self.cursor += 1;
                            self.mode = .idle;
                            if (is_comment) continue;
                            var result = self.token(.string, 0);
                            result.string = .{ .quote = '[', .start = content, .end = close, .long = true };
                            return result;
                        }
                        if (c == '=' and long.close_level < long.level) {
                            long.close_level += 1;
                            self.cursor += 1;
                            continue;
                        }
                        long.close_at = null;
                    }
                    if (c == ']') {
                        long.close_at = self.cursor;
                        long.close_level = 0;
                    }
                    self.cursor += 1;
                },
                .regex => |*regex| {
                    self.cursor += 1;
                    if (regex.escaped) {
                        regex.escaped = false;
                    } else switch (c) {
                        '\\' => regex.escaped = true,
                        '[' => regex.class = true,
                        ']' => regex.class = false,
                        '/' => if (!regex.class) {
                            self.mode = .regex_flags;
                        },
                        '\r', '\n' => return self.token(.unknown, 0),
                        else => {},
                    }
                },
                .regex_flags => {
                    if (is_ident_continue(lang, c)) {
                        self.cursor += 1;
                        continue;
                    }
                    self.mode = .idle;
                    self.slash = .division;
                    if (self.frame_count == 0) return self.token(.punctuation, 0);
                },
            }
        }
        return null;
    }

    fn token(self: *const Lexer, kind: @FieldType(Token, "kind"), symbol: u8) Token {
        return .{ .kind = kind, .start = self.start, .end = self.cursor, .symbol = symbol };
    }

    fn open_quote(self: *Lexer, lang: Language, source: Source, prefix: []const u8) bool {
        const quote = source.at(self.cursor);
        var width: u8 = 1;
        if (lang == .python) {
            if (source.end() - self.cursor < 2) return false;
            if (source.at(self.cursor + 1) == quote) {
                if (source.end() - self.cursor < 3) return false;
                if (source.at(self.cursor + 2) == quote) width = 3;
            }
        }
        var raw = false;
        var bytes = false;
        var formatted = false;
        for (prefix) |p| switch (std.ascii.toLower(p)) {
            'r' => raw = true,
            'b' => bytes = true,
            'f' => formatted = true,
            else => {},
        };
        self.cursor += width;
        self.mode = .{ .quoted = .{
            .token_start = self.start,
            .value = .{ .quote = quote, .start = self.cursor, .end = undefined, .raw = raw, .multiline = width == 3, .unsupported = bytes or formatted },
            .width = width,
            .interpolated = formatted or quote == '`',
        } };
        return true;
    }
};

fn is_space(c: u8) bool {
    return std.ascii.isWhitespace(c) or c == 0x0b;
}

fn is_ident_start(lang: Language, c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80 or (lang == .javascript and c == '$');
}

fn is_ident_continue(lang: Language, c: u8) bool {
    return is_ident_start(lang, c) or std.ascii.isDigit(c);
}

fn is_quote(lang: Language, c: u8) bool {
    return c == '\'' or c == '"' or (lang == .javascript and c == '`');
}

fn python_prefix(word: []const u8) bool {
    return switch (word.len) {
        1 => std.mem.findScalar(u8, "rbuf", std.ascii.toLower(word[0])) != null,
        2 => (std.ascii.toLower(word[0]) == 'r' and std.mem.findScalar(u8, "bf", std.ascii.toLower(word[1])) != null) or
            (std.ascii.toLower(word[1]) == 'r' and std.mem.findScalar(u8, "bf", std.ascii.toLower(word[0])) != null),
        else => false,
    };
}

fn js_regex_prefix(word: []const u8) bool {
    return std.StaticStringMap(void).initComptime(.{
        .{"return"}, .{"throw"}, .{"case"}, .{"delete"}, .{"void"},       .{"typeof"},
        .{"yield"},  .{"await"}, .{"in"},   .{"of"},     .{"instanceof"}, .{"else"},
        .{"do"},
    }).has(word);
}

/// Null for non-whitespace, zero for an unfinished UTF-8 character.
fn javascript_space(source: Source, index: usize) ?usize {
    const first = source.at(index);
    const width = std.unicode.utf8ByteSequenceLength(first) catch return null;
    if (source.end() - index < width) return 0;
    const scalar = std.unicode.utf8Decode(source.span(index, index + width)) catch return null;
    return switch (scalar) {
        0x00a0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => width,
        else => null,
    };
}

const Value = union(enum) {
    text: []const u8,
    string: []const u8,
    nil,
    array: []const Value,
    object: []const Member,

    fn write(self: Value, writer: *std.Io.Writer, language: Language) std.Io.Writer.Error!void {
        switch (self) {
            .text => |text| try writer.writeAll(text),
            .string => |text| try write_string(text, writer, language),
            .nil => try writer.writeAll("null"),
            .array => |items| {
                try writer.writeByte('[');
                for (items, 0..) |item, i| {
                    if (i != 0) try writer.writeByte(',');
                    try item.write(writer, language);
                }
                try writer.writeByte(']');
            },
            .object => |members| {
                try writer.writeByte('{');
                for (members, 0..) |member, i| {
                    if (i != 0) try writer.writeByte(',');
                    if (member.raw_key) |raw| try writer.writeAll(raw) else try write_string(member.key, writer, language);
                    try writer.writeByte(':');
                    try member.value.write(writer, language);
                }
                try writer.writeByte('}');
            },
        }
    }
};

const Member = struct {
    key: []const u8,
    raw_key: ?[]const u8 = null,
    value: Value,
    lua_index: ?i64 = null,

    fn less_than(_: void, a: Member, b: Member) bool {
        return std.mem.lessThan(u8, a.key, b.key);
    }
};

fn write_string(text: []const u8, writer: *std.Io.Writer, language: Language) std.Io.Writer.Error!void {
    if (language == .javascript) return jsonrpc.writeJsonStr(text, writer);
    try writer.writeByte('"');
    var start: usize = 0;
    for (text, 0..) |c, i| {
        if (c >= 0x20 and c != '"' and c != '\\') continue;
        try writer.writeAll(text[start..i]);
        start = i + 1;
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            else => if (language == .python and (c == '\n' or c == '\r' or c == '\t')) {
                try writer.writeAll(switch (c) {
                    '\n' => "\\n",
                    '\r' => "\\r",
                    else => "\\t",
                });
            } else try writer.print("\\u{x:0>4}", .{c}),
        }
    }
    try writer.writeAll(text[start..]);
    try writer.writeByte('"');
}

/// Return compact JSON with recursively sorted keys and the original scalar
/// token spellings (including key escapes). The caller owns the returned slice.
pub fn canonicalJson(alloc: Allocator, json: []const u8) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    var scanner = std.json.Scanner.initCompleteInput(scratch.allocator(), json);
    defer scanner.deinit();
    const value = try canonical_value(scratch.allocator(), &scanner, 0);
    if (try scanner.next() != .end_of_document) return error.SyntaxError;
    var output: std.Io.Writer.Allocating = .init(alloc);
    errdefer output.deinit();
    value.write(&output.writer, .javascript) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

const JsonError = std.json.Scanner.NextError || std.json.Scanner.AllocError || error{TooDeep};

fn canonical_value(alloc: Allocator, scanner: *std.json.Scanner, depth: usize) JsonError!Value {
    if (depth > max_canonical_depth) return error.TooDeep;
    const kind = try scanner.peekNextTokenType();
    switch (kind) {
        .object_begin => {
            _ = try scanner.next();
            var members: std.ArrayList(Member) = .empty;
            while (try scanner.peekNextTokenType() != .object_end) {
                const start = scanner.cursor;
                const key = switch (try scanner.nextAllocMax(alloc, .alloc_if_needed, scanner.input.len)) {
                    .string => |s| s,
                    .allocated_string => |s| s,
                    else => return error.SyntaxError,
                };
                const raw = scanner.input[start..scanner.cursor];
                try members.append(alloc, .{ .key = key, .raw_key = raw, .value = try canonical_value(alloc, scanner, depth + 1) });
            }
            _ = try scanner.next();
            std.mem.sort(Member, members.items, {}, Member.less_than);
            return .{ .object = members.items };
        },
        .array_begin => {
            _ = try scanner.next();
            var items: std.ArrayList(Value) = .empty;
            while (try scanner.peekNextTokenType() != .array_end) {
                try items.append(alloc, try canonical_value(alloc, scanner, depth + 1));
            }
            _ = try scanner.next();
            return .{ .array = items.items };
        },
        .string, .number, .true, .false, .null => {
            const start = scanner.cursor;
            try scanner.skipValue();
            return .{ .text = scanner.input[start..scanner.cursor] };
        },
        else => return error.SyntaxError,
    }
}

const LiteralParser = struct {
    alloc: Allocator,
    language: Language,
    source: Source,
    tokens: []const Token,
    index: usize = 0,

    fn peek(self: *const LiteralParser) ?Token {
        return if (self.index < self.tokens.len) self.tokens[self.index] else null;
    }

    fn take(self: *LiteralParser, symbol: u8) bool {
        const token = self.peek() orelse return false;
        if (token.symbol != symbol) return false;
        self.index += 1;
        return true;
    }

    fn text(self: *const LiteralParser, token: Token) []const u8 {
        return self.source.span(token.start, token.end);
    }

    fn word(self: *LiteralParser, expected: []const u8) bool {
        const token = self.peek() orelse return false;
        if (token.kind != .identifier or !std.mem.eql(u8, self.text(token), expected)) return false;
        self.index += 1;
        return true;
    }

    fn string(self: *LiteralParser) ParseError![]const u8 {
        const token = self.peek() orelse return error.Ambiguous;
        const quoted = token.string orelse return error.Ambiguous;
        if (quoted.unsupported) return error.Ambiguous;
        self.index += 1;
        return decode_string(self.alloc, self.language, quoted, self.source.span(quoted.start, quoted.end));
    }

    fn value(self: *LiteralParser, depth: usize) ParseError!Value {
        const depth_limit: usize = if (self.language == .python) 64 else max_depth;
        if (depth >= depth_limit) return error.Ambiguous;
        const token = self.peek() orelse return error.Ambiguous;
        if (token.kind == .string) return .{ .string = try self.string() };
        if (token.kind == .number or token.symbol == '-' or token.symbol == '+') {
            return .{ .text = (try self.number()).text };
        }
        switch (self.language) {
            .javascript => {
                if (self.take('{')) return self.object(depth);
                if (self.take('[')) return self.sequence(depth, ']');
                if (self.word("null")) return .{ .text = "null" };
            },
            .python => {
                if (self.take('{')) return self.object(depth);
                if (self.take('[')) return self.sequence(depth, ']');
                if (self.take('(')) return self.sequence(depth, ')');
                if (self.word("None")) return .{ .text = "null" };
                if (self.word("True")) return .{ .text = "true" };
                if (self.word("False")) return .{ .text = "false" };
                return error.Ambiguous;
            },
            .lua => {
                if (self.take('{')) return self.lua_table(depth);
                if (self.word("nil")) return .nil;
                if (self.word("json") and self.take('.') and self.word("null")) return .{ .text = "null" };
            },
        }
        if (self.word("true")) return .{ .text = "true" };
        if (self.word("false")) return .{ .text = "false" };
        return error.Ambiguous;
    }

    fn sequence(self: *LiteralParser, depth: usize, close: u8) ParseError!Value {
        var items: std.ArrayList(Value) = .empty;
        if (self.take(close)) return .{ .array = &.{} };
        while (true) {
            const item = try self.value(depth + 1);
            if (self.take(close)) {
                if (items.items.len == 0 and close == ')') return item;
                try items.append(self.alloc, item);
                break;
            }
            try items.append(self.alloc, item);
            if (!self.take(',')) return error.Ambiguous;
            if (self.take(close)) break;
        }
        return .{ .array = items.items };
    }

    fn object(self: *LiteralParser, depth: usize) ParseError!Value {
        var members: std.ArrayList(Member) = .empty;
        while (!self.take('}')) {
            const token = self.peek() orelse return error.Ambiguous;
            const key = if (self.language == .javascript and token.kind == .identifier) blk: {
                self.index += 1;
                const key = self.text(token);
                if (!js_identifier(key)) return error.Ambiguous;
                break :blk key;
            } else blk: {
                if (token.string != null and token.string.?.quote == '`') return error.Ambiguous;
                break :blk try self.string();
            };
            // A JavaScript prototype setter is not an own JSON property.
            if (self.language == .javascript and std.mem.eql(u8, key, "__proto__")) return error.Ambiguous;
            if (!self.take(':')) return error.Ambiguous;
            try members.append(self.alloc, .{ .key = key, .value = try self.value(depth + 1) });
            if (self.take('}')) break;
            if (!self.take(',')) return error.Ambiguous;
        }
        std.mem.sort(Member, members.items, {}, Member.less_than);
        // JavaScript and Python keep the last assignment to each key.
        var count: usize = 0;
        for (members.items) |member| {
            if (count == 0 or !std.mem.eql(u8, members.items[count - 1].key, member.key)) count += 1;
            members.items[count - 1] = member;
        }
        return .{ .object = members.items[0..count] };
    }

    fn lua_table(self: *LiteralParser, depth: usize) ParseError!Value {
        var members: std.ArrayList(Member) = .empty;
        var positional_index: i64 = 0;
        while (!self.take('}')) {
            var key: []const u8 = undefined;
            var index: ?i64 = null;
            if (self.take('[')) {
                if ((self.peek() orelse return error.Ambiguous).kind == .string) {
                    key = try self.string();
                } else {
                    const n = try self.number();
                    index = n.integer;
                    key = if (index) |i| try std.fmt.allocPrint(self.alloc, "{d}", .{i}) else n.text;
                }
                if (!self.take(']') or !self.take('=')) return error.Ambiguous;
            } else if (self.peek() != null and self.peek().?.kind == .identifier and
                self.index + 1 < self.tokens.len and self.tokens[self.index + 1].symbol == '=')
            {
                key = self.text(self.peek().?);
                if (!lua_identifier(key)) return error.Ambiguous;
                self.index += 2;
            } else {
                positional_index += 1;
                index = positional_index;
                key = try std.fmt.allocPrint(self.alloc, "{d}", .{positional_index});
            }
            try members.append(self.alloc, .{ .key = key, .value = try self.value(depth + 1), .lua_index = index });
            if (self.take('}')) break;
            if (!self.take(',') and !self.take(';')) return error.Ambiguous;
        }
        std.mem.sort(Member, members.items, {}, Member.less_than);
        for (members.items, 0..) |member, i| {
            // Lua does not define assignment order for repeated table keys. A
            // string/numeric key collision also fails the bridge encoder.
            if (i > 0 and std.mem.eql(u8, members.items[i - 1].key, member.key)) return error.Ambiguous;
        }
        var count: usize = 0;
        var maximum: i64 = 0;
        var sequential = true;
        for (members.items) |member| {
            if (member.value == .nil) continue;
            members.items[count] = member;
            count += 1;
            if (member.lua_index) |i| {
                if (i < 1) sequential = false;
                maximum = @max(maximum, i);
            } else sequential = false;
        }
        if (count == 0) return error.Ambiguous;
        if (sequential and maximum == count) {
            const items = try self.alloc.alloc(Value, count);
            for (members.items[0..count]) |member| items[@as(usize, @intCast(member.lua_index.?)) - 1] = member.value;
            return .{ .array = items };
        }
        return .{ .object = members.items[0..count] };
    }

    fn number(self: *LiteralParser) ParseError!Number {
        const negative = self.take('-');
        if (!negative and self.language != .lua) _ = self.take('+');
        const token = self.peek() orelse return error.Ambiguous;
        if (token.kind != .number) return error.Ambiguous;
        self.index += 1;
        return encode_number(self.alloc, self.language, self.text(token), negative);
    }
};

fn js_identifier(text: []const u8) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    var iter = view.iterator();
    var first = true;
    while (iter.nextCodepoint()) |codepoint| {
        if (codepoint < 0x80) {
            if (!std.ascii.isAlphabetic(@intCast(codepoint)) and codepoint != '_' and codepoint != '$' and
                (first or !std.ascii.isDigit(@intCast(codepoint)))) return false;
        } else if (native_engines) {
            if (first and !lre_is_id_start(codepoint)) return false;
            if (!first and codepoint != 0x200c and codepoint != 0x200d and !lre_is_id_continue(codepoint)) return false;
        }
        first = false;
    }
    return !first;
}

fn lua_identifier(text: []const u8) bool {
    for (text) |c| if (c >= 0x80) return false;
    return !std.StaticStringMap(void).initComptime(.{
        .{"and"},   .{"break"},    .{"do"},     .{"else"},   .{"elseif"}, .{"end"},   .{"false"},
        .{"for"},   .{"function"}, .{"goto"},   .{"if"},     .{"in"},     .{"local"}, .{"nil"},
        .{"not"},   .{"or"},       .{"repeat"}, .{"return"}, .{"then"},   .{"true"},  .{"until"},
        .{"while"},
    }).has(text);
}

extern fn lre_is_id_start(codepoint: u32) bool;
extern fn lre_is_id_continue(codepoint: u32) bool;

fn decode_string(alloc: Allocator, language: Language, quoted: StringToken, body: []const u8) ParseError![]const u8 {
    var source = body;
    if (quoted.long and source.len != 0 and newline(source[0])) source = source[line_width(source, .lua)..];
    if (std.mem.findAny(u8, source, "\\\r\n") == null) {
        if (!std.unicode.utf8ValidateSlice(source)) return error.Ambiguous;
        return source;
    }
    var output: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < source.len) {
        const c = source[i];
        i += 1;
        if (newline(c)) {
            if (!quoted.long and quoted.quote != '`' and (language != .python or !quoted.multiline)) return error.Ambiguous;
            const width = line_width(source[i - 1 ..], language);
            i += width - 1;
            try output.append(alloc, '\n');
            continue;
        }
        if (c != '\\' or quoted.long) {
            try output.append(alloc, c);
            continue;
        }
        if (i == source.len) return error.Ambiguous;
        const esc = source[i];
        i += 1;
        if (quoted.raw) {
            try output.append(alloc, '\\');
            if (newline(esc)) {
                i += line_width(source[i - 1 ..], language) - 1;
                try output.append(alloc, '\n');
            } else try output.append(alloc, esc);
            continue;
        }
        if (newline(esc)) {
            i += line_width(source[i - 1 ..], language) - 1;
            if (language == .lua) try output.append(alloc, '\n');
            continue;
        }
        switch (esc) {
            '\\', '\'', '"' => try output.append(alloc, esc),
            'n' => try output.append(alloc, '\n'),
            'r' => try output.append(alloc, '\r'),
            't' => try output.append(alloc, '\t'),
            'b' => try output.append(alloc, 0x08),
            'f' => try output.append(alloc, 0x0c),
            'v' => try output.append(alloc, 0x0b),
            'a' => try output.append(alloc, if (language == .javascript) 'a' else 0x07),
            'z' => if (language == .lua) {
                while (i < source.len and is_space(source[i])) : (i += 1) {}
            } else try unknown_escape(alloc, &output, language, esc),
            'x' => {
                const n = try hex_digits(source, &i, 2);
                if (language == .lua) try output.append(alloc, @intCast(n)) else try append_scalar(alloc, &output, n);
            },
            'u', 'U' => {
                if (esc == 'U' and language != .python) {
                    try unknown_escape(alloc, &output, language, esc);
                    continue;
                }
                var n: u32 = undefined;
                if (language != .python and i < source.len and source[i] == '{') {
                    i += 1;
                    const start = i;
                    n = 0;
                    while (i < source.len and source[i] != '}') : (i += 1) {
                        const digit = std.fmt.charToDigit(source[i], 16) catch return error.Ambiguous;
                        if (n > 0x10ffff / 16) return error.Ambiguous;
                        n = n * 16 + digit;
                    }
                    if (i == source.len or i == start) return error.Ambiguous;
                    i += 1;
                } else {
                    if (language == .lua) return error.Ambiguous;
                    n = try hex_digits(source, &i, if (esc == 'U') 8 else 4);
                    if (language == .javascript and n >= 0xd800 and n <= 0xdbff) {
                        if (!std.mem.startsWith(u8, source[i..], "\\u")) return error.Ambiguous;
                        i += 2;
                        const low = try hex_digits(source, &i, 4);
                        if (low < 0xdc00 or low > 0xdfff) return error.Ambiguous;
                        n = 0x10000 + ((n - 0xd800) << 10) + low - 0xdc00;
                    }
                }
                try append_scalar(alloc, &output, n);
            },
            '0'...'9' => switch (language) {
                .javascript => {
                    if (esc != '0' or (i < source.len and std.ascii.isDigit(source[i]))) return error.Ambiguous;
                    try output.append(alloc, 0);
                },
                .lua, .python => {
                    const radix: u8 = if (language == .lua) 10 else 8;
                    const first = std.fmt.charToDigit(esc, radix) catch {
                        try unknown_escape(alloc, &output, language, esc);
                        continue;
                    };
                    const stop = @min(source.len, i + 2);
                    var n: u32 = first;
                    while (i < stop) : (i += 1) {
                        const digit = std.fmt.charToDigit(source[i], radix) catch break;
                        n = n * radix + digit;
                    }
                    if (language == .lua) {
                        if (n > 255) return error.Ambiguous;
                        try output.append(alloc, @intCast(n));
                    } else try append_scalar(alloc, &output, n);
                },
            },
            else => try unknown_escape(alloc, &output, language, esc),
        }
    }
    if (!std.unicode.utf8ValidateSlice(output.items)) return error.Ambiguous;
    return output.items;
}

fn unknown_escape(alloc: Allocator, output: *std.ArrayList(u8), language: Language, byte: u8) ParseError!void {
    if (language == .lua or byte >= 0x80 or (language == .python and byte == 'N')) return error.Ambiguous;
    if (language == .python) try output.append(alloc, '\\');
    try output.append(alloc, byte);
}

fn append_scalar(alloc: Allocator, output: *std.ArrayList(u8), value: u32) ParseError!void {
    if (value > 0x10ffff) return error.Ambiguous;
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(@intCast(value), &buffer) catch return error.Ambiguous;
    try output.appendSlice(alloc, buffer[0..len]);
}

fn hex_digits(source: []const u8, index: *usize, count: usize) ParseError!u32 {
    if (count > source.len - index.*) return error.Ambiguous;
    var value: u32 = 0;
    for (source[index.*..][0..count]) |c| {
        value = value * 16 + (std.fmt.charToDigit(c, 16) catch return error.Ambiguous);
    }
    index.* += count;
    return value;
}

fn newline(c: u8) bool {
    return c == '\r' or c == '\n';
}

fn line_width(source: []const u8, language: Language) usize {
    if (source.len < 2 or !newline(source[1]) or source[0] == source[1]) return 1;
    if (source[0] == '\r' or language == .lua) return 2;
    return 1;
}

const Number = struct { text: []const u8, integer: ?i64 = null };
const native_engines = builtin.link_libc and (builtin.os.tag == .linux or builtin.os.tag == .macos) and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);

// Pure conversion helpers from the pinned engines, not context or VM entry
// points. They reproduce the real call's bytes even at rounding boundaries.
extern fn js_dtoa(buffer: [*]u8, value: f64, radix: c_int, digits: c_int, flags: c_int, scratch: *[37]u64) c_int;
extern fn js_atod(text: [*:0]const u8, end: *[*]const u8, radix: c_int, flags: c_int, scratch: *[27]u64) f64;
extern fn mp_parse_float_internal(text: [*]const u8, length: usize, result: *f64) ?[*]const u8;
extern fn mp_format_float(value: f64, buffer: [*]u8, length: usize, format: u8, precision: c_int, sign: u8) c_int;
extern "c" fn snprintf(buffer: [*]u8, length: usize, format: [*:0]const u8, ...) c_int;

fn encode_number(alloc: Allocator, language: Language, token: []const u8, negative: bool) ParseError!Number {
    const base: u8 = if (token.len > 1 and token[0] == '0') switch (std.ascii.toLower(token[1])) {
        'x' => 16,
        'b' => if (language == .lua) 10 else 2,
        'o' => if (language == .lua) 10 else 8,
        else => 10,
    } else 10;
    var pos: usize = if (base == 10) 0 else 2;
    if (base != 10 and language == .python and pos < token.len and token[pos] == '_') pos += 1;
    const leading = number_digits(token, &pos, base, language != .lua);
    var float = false;
    if ((base == 10 or language == .lua) and pos < token.len and token[pos] == '.') {
        pos += 1;
        const trailing = number_digits(token, &pos, base, language != .lua);
        if (!leading and !trailing) return error.Ambiguous;
        float = true;
    } else if (!leading) return error.Ambiguous;
    const marker: u8 = if (base == 10) 'e' else 'p';
    if ((base == 10 or language == .lua) and pos < token.len and std.ascii.toLower(token[pos]) == marker) {
        pos += 1;
        if (pos < token.len and (token[pos] == '-' or token[pos] == '+')) pos += 1;
        if (!number_digits(token, &pos, 10, language != .lua)) return error.Ambiguous;
        float = true;
    }
    if (pos != token.len) return error.Ambiguous;
    if (!float and base == 10 and token.len > 1 and token[0] == '0' and language != .lua) {
        if (language == .javascript) return error.Ambiguous; // Strict-mode action.
        for (token[1..]) |c| if (c != '0' and c != '_') return error.Ambiguous;
    }
    if (language == .javascript and base == 10 and token.len > 1 and token[0] == '0' and
        (std.ascii.isDigit(token[1]) or token[1] == '_')) return error.Ambiguous;

    if (language == .python and !float) {
        if (base == 10) {
            var digits = std.mem.trimStart(u8, token, "0_");
            if (digits.len == 0) return .{ .text = "0" };
            if (negative or std.mem.findScalar(u8, digits, '_') != null) {
                var out: std.ArrayList(u8) = .empty;
                if (negative) try out.append(alloc, '-');
                for (digits) |c| if (c != '_') try out.append(alloc, c);
                digits = out.items;
            }
            return .{ .text = digits };
        }
        var integer = try std.math.big.int.Managed.init(alloc);
        defer integer.deinit();
        integer.setString(base, token[2..]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Ambiguous,
        };
        if (negative and !integer.eqlZero()) integer.negate();
        return .{ .text = try integer.toConst().toStringAlloc(alloc, 10, .lower) };
    }
    if (language == .lua and !float) {
        if (base == 16) {
            // Lua's integer conversion of hexadecimal numerals wraps by word size.
            var raw: u64 = 0;
            for (token[2..]) |c| raw = raw *% 16 +% (std.fmt.charToDigit(c, 16) catch unreachable);
            return integer_number(alloc, @bitCast(if (negative) 0 -% raw else raw));
        }
        if (std.fmt.parseInt(i64, token, 10)) |integer| {
            return integer_number(alloc, if (negative) -integer else integer);
        } else |_| {}
    }

    var value: f64 = undefined;
    if (language == .javascript and native_engines) {
        const text = try alloc.dupeZ(u8, token);
        var end: [*]const u8 = undefined;
        var scratch: [27]u64 = undefined;
        // Accept binary/octal prefixes and digit separators, as QuickJS does.
        value = js_atod(text.ptr, &end, 0, (1 << 1) | (1 << 3), &scratch);
        if (end != text.ptr + token.len) return error.Ambiguous;
    } else if (language == .python and native_engines) {
        const end = mp_parse_float_internal(token.ptr, token.len, &value) orelse return error.Ambiguous;
        if (end != token.ptr + token.len) return error.Ambiguous;
    } else if (base == 16 and std.mem.findAny(u8, token, "pP") == null) {
        value = std.fmt.parseFloat(f64, try std.mem.concat(alloc, u8, &.{ token, "p0" })) catch return error.Ambiguous;
    } else if (base == 2 or base == 8) {
        value = @floatFromInt(std.fmt.parseInt(u64, token[2..], base) catch return error.Ambiguous);
    } else {
        value = std.fmt.parseFloat(f64, token) catch return error.Ambiguous;
    }
    if (negative) value = -value;
    if (!std.math.isFinite(value)) {
        if (language == .javascript) return .{ .text = "null" };
        return error.Ambiguous;
    }
    return .{ .text = try format_float(alloc, language, value), .integer = if (language == .lua) exact_integer(value) else null };
}

fn number_digits(text: []const u8, pos: *usize, base: u8, separators: bool) bool {
    var seen = false;
    while (pos.* < text.len) {
        if (std.fmt.charToDigit(text[pos.*], base)) |_| {
            seen = true;
        } else |_| {
            if (!separators or !seen or text[pos.*] != '_' or pos.* + 1 == text.len) break;
            _ = std.fmt.charToDigit(text[pos.* + 1], base) catch break;
        }
        pos.* += 1;
    }
    return seen;
}

fn integer_number(alloc: Allocator, value: i64) Allocator.Error!Number {
    return .{ .text = try std.fmt.allocPrint(alloc, "{d}", .{value}), .integer = value };
}

fn exact_integer(value: f64) ?i64 {
    if (@trunc(value) != value or value < -0x1p63 or value >= 0x1p63) return null;
    return @intFromFloat(value);
}

fn format_float(alloc: Allocator, language: Language, value: f64) ParseError![]const u8 {
    var buffer: [64]u8 = undefined;
    const count: usize = if (language == .javascript and native_engines) blk: {
        var scratch: [37]u64 = undefined;
        break :blk @intCast(js_dtoa(&buffer, value, 10, 0, 0, &scratch));
    } else if (language == .python and native_engines) blk: {
        // MP_FLOAT_REPR_PREC, with the same buffer length as mp_print_float.
        break :blk @intCast(mp_format_float(value, &buffer, 33, 'g', 99, 0));
    } else if (language == .lua and builtin.link_libc) blk: {
        const len = snprintf(&buffer, buffer.len, "%.17g", value);
        if (len < 0 or len >= buffer.len) return error.Ambiguous;
        break :blk @intCast(len);
    } else blk: {
        const magnitude = @abs(value);
        const compact = magnitude == 0 or (magnitude >= 1e-6 and magnitude < 1e21);
        const text = std.fmt.float.render(&buffer, if (language == .javascript and value == 0) 0.0 else value, .{
            .mode = if (compact) .decimal else .scientific,
        }) catch return error.Ambiguous;
        break :blk text.len;
    };
    if (language != .javascript and std.mem.findAny(u8, buffer[0..count], ".eE") == null) {
        buffer[count..][0..2].* = ".0".*;
        return alloc.dupe(u8, buffer[0 .. count + 2]);
    }
    return alloc.dupe(u8, buffer[0..count]);
}

const TestCase = struct { source: []const u8, events: []const Event };

fn expected_call(name: []const u8, arguments: []const u8) Event {
    return .{ .call = .{ .name = name, .arguments_json = arguments } };
}

fn expect_events(scanner: *Scanner, expected: []const Event) !void {
    for (expected) |want| {
        const actual = scanner.next() orelse return error.MissingEvent;
        try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(actual));
        if (want == .call) {
            try std.testing.expectEqualStrings(want.call.name, actual.call.name);
            try std.testing.expectEqualStrings(want.call.arguments_json, actual.call.arguments_json);
        }
    }
    try std.testing.expectEqual(null, scanner.next());
}

fn check_chunks(language: Language, comptime native: bool, cases: []const TestCase) !void {
    const feed = if (native) Scanner.feedNativeArguments else Scanner.feedCode;
    for (cases) |case| {
        errdefer std.debug.print("\nSource: {s}\n", .{case.source});
        for (0..case.source.len + 1) |split| {
            var scanner = Scanner.init(std.testing.allocator, language);
            defer scanner.deinit();
            try feed(&scanner, case.source[0..split]);
            try feed(&scanner, case.source[split..]);
            try expect_events(&scanner, case.events);
        }
        var scanner = Scanner.init(std.testing.allocator, language);
        defer scanner.deinit();
        for (0..case.source.len) |i| try feed(&scanner, case.source[i..][0..1]);
        try expect_events(&scanner, case.events);
    }
}

test "speculation scanner JavaScript literals and lexical boundaries" {
    try test_tier.requireSlow();
    try check_chunks(.javascript, false, &.{
        .{ .source =
        \\ // tools.call('wrong', {})
        \\ const a = 'tools.call("wrong", {})', b = "tools.call('wrong', {})";
        \\ const c = `tools.call('wrong', {}) ${`nested ${"tools.call('wrong', {})"}`}`;
        \\ any.tools.call('wrong', {});
        \\ const re = /tools.call('wrong', {})/;
        \\ const result = tools /* .call('wrong', {}) */ . call('r\u0065ad', {z: [true, -2, null, {}], a: {'β': `é`, p: '\uD83D\uDE00'}},);
        \\ tools.call("next", {path: "a\\b\n"});
        , .events = &.{ expected_call("read", "{\"a\":{\"p\":\"😀\",\"β\":\"é\"},\"z\":[true,-2,null,{}]}"), expected_call("next", "{\"path\":\"a\\\\b\\n\"}") } },
        .{ .source = "tools.call(name, {}); tools.call('not reached', {});", .events = &.{.barrier} },
        .{ .source = "tools.call('read', value);", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {...value});", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {path: `a${value}`});", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {path: 'a' + 'b'});", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {path: 'incomplete'", .events = &.{} },
        .{ .source = "tools.call('read', {b:0x10,a:1.2e+30,c:.125,d:-0});", .events = &.{expected_call("read", "{\"a\":1.2e+30,\"b\":16,\"c\":0.125,\"d\":0}")} },
        .{ .source = "tools.call(`read`, {雪: 0b10, k: '\\b', k: '\\f'});", .events = &.{expected_call("read", "{\"k\":\"\\f\",\"雪\":2}")} },
    });
}

test "speculation scanner Python literals and lexical boundaries" {
    try test_tier.requireSlow();
    try check_chunks(.python, false, &.{
        .{ .source =
        \\ # tools.call('wrong', {})
        \\ a = r'tools.call("wrong", {})'; b = rb"tools.call('wrong', {})"
        \\ c = U'''tools.call('wrong', {})
        \\ look at "' delimiters'''
        \\ d = f'''{ "tools.call('wrong', {})" }'''
        \\ tools.call('r\x65ad', {'z': (True, False, None, {'n': 9007199254740993}), 'a': r'雪\\n'},)
        \\ tools.call('next', {'p': [0xff, 1_000, -0.5], 'k': '''line
        \\ two'''})
        , .events = &.{ expected_call("read", "{\"a\":\"雪\\\\\\\\n\",\"z\":[true,false,null,{\"n\":9007199254740993}]}"), expected_call("next", "{\"k\":\"line\\n two\",\"p\":[255,1000,-0.5]}") } },
        .{ .source = "tools.call(name, {}); tools.call('not reached', {})", .events = &.{.barrier} },
        .{ .source = "tools.call('read', value)", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {**value})", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {'path': f'{value}'})", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {'path': 'a' 'b'})", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {'path': 'a' + 'b'})", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {'path': 'incomplete'", .events = &.{} },
        .{ .source = "tools.call('read', {'a':(1,), 'b':(1), 'c':(), 'd':'\\x08\\x0c\\x00'})", .events = &.{expected_call("read", "{\"a\":[1],\"b\":1,\"c\":[],\"d\":\"\\u0008\\u000c\\u0000\"}")} },
    });
}

test "speculation scanner Lua literals and lexical boundaries" {
    try test_tier.requireSlow();
    try check_chunks(.lua, false, &.{
        .{ .source =
        \\ -- tools.call('wrong', {})
        \\ --[===[ tools.call('wrong', {}) ]==] ]===]
        \\ local a = [=[ tools.call('wrong', {}) ]=]
        \\ local b = 'tools.call("wrong", {})'
        \\ tools --[[ keep reading ]]
        \\ . call('r\x65ad', {z={true; false; json.null; {key = -2}}, ["a"] = [=[雪]=], p = nil,})
        \\ tools.call('next', {path = 'a\z   b\u{1f600}', n=0.1, m={[3]='three',[1]='first'}})
        , .events = &.{ expected_call("read", "{\"a\":\"雪\",\"z\":[true,false,null,{\"key\":-2}]}"), expected_call("next", "{\"m\":{\"1\":\"first\",\"3\":\"three\"},\"n\":0.10000000000000001,\"path\":\"ab😀\"}") } },
        .{ .source = "tools.call(name, {a = 1}); tools.call('not reached', {a = 1});", .events = &.{.barrier} },
        .{ .source = "tools.call('read', args);", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {...});", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {path = 'a' .. 'b'});", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {path = {}});", .events = &.{.barrier} },
        .{ .source = "tools.call('read', {path = 'incomplete'", .events = &.{} },
        .{ .source = "tools.call([=[read]=], {a={nil, 'x'}, b={[2.0]='x', k='\\n'}, c=0x1.8p1})", .events = &.{expected_call("read", "{\"a\":{\"2\":\"x\"},\"b\":{\"2\":\"x\",\"k\":\"\\u000a\"},\"c\":3.0}")} },
        .{ .source = "tools.call('read', {path={ [1] = 'a', ['1'] = 'b' }})", .events = &.{.barrier} },
    });
}

test "speculation scanner skips trivia between call tokens across languages" {
    const want: []const Event = &.{expected_call("read", "{\"path\":\"a\"}")};
    try check_chunks(.javascript, false, &.{.{ .source = "tools /* first */\n . // second\n call /* third */ ('read', {path:'a'})", .events = want }});
    try check_chunks(.lua, false, &.{.{ .source = "tools --[=[ first ]=]\n . -- second\n call --[[ third ]]\n ('read', {path='a'})", .events = want }});
    try check_chunks(.python, false, &.{.{ .source = "tools \\\n . \\\r\n call \\\n ('read', {'path':'a'})", .events = want }});
    try check_chunks(.python, false, &.{.{ .source = "(tools # first\n . # second\n call # third\n ('read', {'path':'a'}))", .events = want }});
}

test "speculation scanner native arguments decode only the top-level code string" {
    try check_chunks(.javascript, true, &.{.{ .source =
        \\ {"ignored":{"code":"tools.call('wrong',{})"},"c\u006fde":"const a = \"tools.call('wrong',{})\";\ntools.call('read',{z:'\ud83d\ude00',a:'\u96ea',b:'\\n',c:'é'});","later":"tools.call('wrong',{})"}
    , .events = &.{expected_call("read", "{\"a\":\"雪\",\"b\":\"\\n\",\"c\":\"é\",\"z\":\"😀\"}")} }});
}

test "speculation scanner emits calls before the native code string ends" {
    var scanner = Scanner.init(std.testing.allocator, .javascript);
    defer scanner.deinit();
    try scanner.feedNativeArguments("{\"code\":\"tools.call('read',{p:'a'})");
    try std.testing.expect(!scanner.nativeComplete());
    try expect_events(&scanner, &.{expected_call("read", "{\"p\":\"a\"}")});
    try scanner.feedNativeArguments(";tools.call('next',{p:'b'})\"");
    try std.testing.expect(!scanner.nativeComplete());
    try expect_events(&scanner, &.{expected_call("next", "{\"p\":\"b\"}")});
    try scanner.feedNativeArguments("}");
    try std.testing.expect(scanner.nativeComplete());
}

test "speculation scanner recursive canonical JSON preserves source spellings" {
    const source =
        \\ { "z" : [ { "f" : -0.00e+01, "b" : "\u0041\/\n", "\u0061": "雪" } ], "a" : 90071992547409931234567890 }
    ;
    const want =
        \\{"a":90071992547409931234567890,"z":[{"\u0061":"雪","b":"\u0041\/\n","f":-0.00e+01}]}
    ;
    const actual = try canonicalJson(std.testing.allocator, source);
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(want, actual);
    try std.testing.expectError(error.SyntaxError, canonicalJson(std.testing.allocator, "{\"a\":1,}"));
}

test "speculation scanner bounds buffered undecided text" {
    var scanner = Scanner.init(std.testing.allocator, .javascript);
    defer scanner.deinit();
    const text = try std.testing.allocator.alloc(u8, 256 * 1024 + 1);
    defer std.testing.allocator.free(text);
    @memset(text, 'a');
    try scanner.feedCode("tools.call('first', {}); const a = ");
    try scanner.feedCode(text);
    try scanner.feedCode(";tools.call('later', {});");
    try expect_events(&scanner, &.{ expected_call("first", "{}"), .barrier });
}

test "speculation scanner keeps buffer origin valid across multiple template interpolations" {
    const want: []const Event = &.{expected_call("read", "{\"path\":\"ok\"}")};
    try check_chunks(.javascript, false, &.{
        .{ .source = "const s = `a ${x} b ${y} c`; tools.call('read', {path: 'ok'});", .events = want },
        .{ .source = "const s = `${`p ${a} q ${b}`} r ${c}`; tools.call('read', {path: 'ok'});", .events = want },
    });
    try check_chunks(.python, false, &.{
        .{ .source = "s = f'a {x} b {y} c'\ntools.call('read', {'path': 'ok'})", .events = want },
    });
}
