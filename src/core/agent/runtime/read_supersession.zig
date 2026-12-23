//! Request-only replacement of superseded native tool-result text. Session messages
//! and every provider pairing/replay field remain untouched.
const std = @import("std");
const types = @import("../../shared/types.zig");
const shell_read_identity = @import("shell_read_identity.zig");
const Allocator = std.mem.Allocator;
const LineRange = shell_read_identity.LineRange;
pub const default_epoch_bytes: usize = 32 * 1024;
pub const reasoning_epoch_bytes: usize = 96 * 1024;
pub const replay_signed_epoch_bytes: usize = 128 * 1024;
const shell_keep_recent_steps: usize = 8;
const min_shell_fold_bytes: usize = 1024;
/// Minimum accumulated savings before non-replay body amortization can bypass
/// massive replayed `reasoning_content` suffixes in long-horizon sessions.
const min_body_amortized_savings_bytes: usize = 96 * 1024;

pub const Projection = struct {
    messages: []const types.ChatMessage,
    /// Original model-facing content bytes replaced, not net bytes saved.
    stubbed_bytes: usize = 0,
    stubbed_results: usize = 0,
    epochs: usize = 0,
};

const ReadView = struct {
    path: []const u8,
    range: ?LineRange,
    full: bool,
    /// Only complete, unclipped lines may cover another read.
    coverage: ?LineRange,
};

const ShellFold = struct {
    exit_code: []const u8,
    bytes: usize,
    handle: ?[]const u8,
};

const Output = union(enum) {
    read: ReadView,
    edit: []const u8,
    shell_fold: ShellFold,
};

const Entry = struct {
    message_index: usize,
    step: usize,
    output: Output,
    next: ?usize,
    replacement_len: usize = 0,
};

const Operation = union(enum) {
    read: ReadView,
    edit: []const u8,
    shell_write: []const u8,
};

const Competition = union(enum) {
    read: ReadView,
    mutation: enum { native_edit, shell_write },
};

const Tracker = struct {
    alloc: Allocator,
    messages: []const types.ChatMessage,
    entries: std.ArrayList(Entry) = .empty,
    paths: std.StringHashMap(?usize),
    active_shells: std.ArrayList(usize) = .empty,
    pending: std.ArrayList(usize) = .empty,
    pending_bytes: usize = 0,

    fn observeShell(self: *Tracker, fold: ShellFold, index: usize, step: usize) !void {
        const entry_index = self.entries.items.len;
        try self.entries.append(self.alloc, .{
            .message_index = index,
            .step = step,
            .output = .{ .shell_fold = fold },
            .next = null,
        });
        try self.active_shells.append(self.alloc, entry_index);
    }

    fn retireStaleShells(self: *Tracker, step: usize) !void {
        var write_idx: usize = 0;
        for (self.active_shells.items) |entry_index| {
            const entry = &self.entries.items[entry_index];
            if (entry.step + shell_keep_recent_steps <= step) {
                const original_len = self.messages[entry.message_index].content.?.len;
                const replacement_len = std.fmt.count("{f}", .{Stub{ .output = entry.output }});
                if (replacement_len < original_len) {
                    try self.pending.append(self.alloc, entry_index);
                    entry.replacement_len = replacement_len;
                    self.pending_bytes += original_len;
                }
            } else {
                self.active_shells.items[write_idx] = entry_index;
                write_idx += 1;
            }
        }
        self.active_shells.shrinkRetainingCapacity(write_idx);
    }

    fn observeFile(self: *Tracker, path: []const u8, competition: Competition, output: ?Output, index: usize, step: usize) !void {
        const head = if (output != null) blk: {
            const found = try self.paths.getOrPut(path);
            if (!found.found_existing) found.value_ptr.* = null;
            break :blk found.value_ptr;
        } else self.paths.getPtr(path) orelse return;
        try self.retire(head, competition, step);
        if (output) |value| try self.record(head, value, index, step);
    }

    fn retire(self: *Tracker, head: *?usize, competition: Competition, step: usize) !void {
        var link = head;
        while (link.*) |entry_index| {
            const entry = &self.entries.items[entry_index];
            const superseded = entry.step < step and switch (competition) {
                .read => |view| entry.output == .read and covers(view, entry.output.read),
                .mutation => |kind| entry.output == .read or kind == .native_edit,
            };
            if (superseded) {
                const original_len = self.messages[entry.message_index].content.?.len;
                const replacement_len = std.fmt.count("{f}", .{Stub{ .output = entry.output }});
                link.* = entry.next;
                if (replacement_len >= original_len) continue;
                try self.pending.append(self.alloc, entry_index);
                entry.replacement_len = replacement_len;
                self.pending_bytes += original_len;
            } else link = &entry.next;
        }
    }

    fn record(self: *Tracker, head: *?usize, output: Output, index: usize, step: usize) !void {
        const entry_index = self.entries.items.len;
        try self.entries.append(self.alloc, .{ .message_index = index, .step = step, .output = output, .next = head.* });
        head.* = entry_index;
    }
};

/// Replays deterministic epochs from the active history, without persisted state.
/// At each complete assistant tool-step boundary, qualified results can
/// supersede results from strictly earlier steps. Parallel siblings never
/// supersede each other, so the latest tool-step remains intact. A pending
/// suffix commits only when it exceeds 32 KiB and amortizes its rewrite.
/// Retired results never re-enter the pending set. Growing histories preserve
/// earlier commits rather than recomputing one moving batch.
/// Compaction starts a new active history and resets epochs; resuming the same
/// active history reproduces the same projection. Only .content is rewritten.
/// Allocations belong to the caller's request arena; unchanged input is returned
/// as the original slice, with no writes to any input message or content bytes.
pub fn project(alloc: Allocator, messages: []const types.ChatMessage) !Projection {
    return projectWithEpochBytes(alloc, messages, default_epoch_bytes);
}

pub fn projectWithEpochBytes(
    alloc: Allocator,
    messages: []const types.ChatMessage,
    threshold_bytes: usize,
) !Projection {
    var projection: Projection = .{ .messages = messages };
    var rewritten: ?[]types.ChatMessage = null;
    var tracker: Tracker = .{ .alloc = alloc, .messages = messages, .paths = .init(alloc) };
    var step: usize = 0;
    var at: usize = 0;
    while (at < messages.len) {
        const assistant = messages[at];
        if (assistant.role != .assistant or assistant.tool_calls.len == 0) {
            at += 1;
            continue;
        }
        const start = at + 1;
        var end = start;
        while (end < messages.len and messages[end].role != .assistant and messages[end].role != .user) : (end += 1) {}
        for (messages[start..end], start..) |result, result_index| {
            if (result.role != .tool or result.tool_result_status == null) continue;
            const call = paired_call(assistant.tool_calls, messages[start..end], result) orelse continue;
            if (call.code_origin != null or call.provenance != .reirin_local or call.native != null or
                call.argument_integrity != .valid or call.final_identity != .valid) continue;
            if (try classify(alloc, call, result)) |operation| {
                switch (operation) {
                    .read => |view| try tracker.observeFile(view.path, .{ .read = view }, .{ .read = view }, result_index, step),
                    .edit => |path| try tracker.observeFile(path, .{ .mutation = .native_edit }, .{ .edit = path }, result_index, step),
                    .shell_write => |path| {
                        try tracker.observeFile(path, .{ .mutation = .shell_write }, null, result_index, step);
                        if (classifyFoldableShell(call, result)) |fold| {
                            try tracker.observeShell(fold, result_index, step);
                        }
                    },
                }
            } else if (classifyFoldableShell(call, result)) |fold| {
                try tracker.observeShell(fold, result_index, step);
            }
        }
        try tracker.retireStaleShells(step);
        if (tracker.pending_bytes > threshold_bytes and complete_step(assistant.tool_calls, messages[start..end])) {
            const active: []const types.ChatMessage = if (rewritten) |copy| copy else messages;
            if (amortized_suffix_start(active[0..end], tracker.pending.items, tracker.entries.items, threshold_bytes)) |commit_start| {
                if (rewritten == null) rewritten = try alloc.dupe(types.ChatMessage, messages);
                const committed = tracker.pending.items[commit_start..];
                for (committed) |index| {
                    const entry = tracker.entries.items[index];
                    const original_bytes = messages[entry.message_index].content.?.len;
                    const replacement = try alloc.alloc(u8, entry.replacement_len);
                    rewritten.?[entry.message_index].content = std.fmt.bufPrint(replacement, "{f}", .{Stub{ .output = entry.output }}) catch unreachable;
                    projection.stubbed_bytes += original_bytes;
                    tracker.pending_bytes -= original_bytes;
                }
                projection.stubbed_results += committed.len;
                projection.epochs += 1;
                tracker.pending.shrinkRetainingCapacity(commit_start);
            }
        }
        step += 1;
        at = end;
    }
    if (rewritten) |copy| projection.messages = copy;
    return projection;
}

/// IDs are scoped to their immediate assistant frame. Ambiguous duplicate calls
/// or results are not evidence, and an ID reused by a later step is unrelated.
fn paired_call(calls: []const types.ToolCall, results: []const types.ChatMessage, result: types.ChatMessage) ?types.ToolCall {
    const id = result.tool_call_id orelse return null;
    if (id.len == 0) return null;
    var found: ?types.ToolCall = null;
    for (calls) |call| {
        if (!std.mem.eql(u8, call.id, id)) continue;
        if (found != null) return null;
        found = call;
    }
    const call = found orelse return null;
    if (result.tool_name) |name| if (!std.mem.eql(u8, name, call.name)) return null;
    var matches: usize = 0;
    for (results) |candidate| {
        if (candidate.role != .tool) continue;
        const candidate_id = candidate.tool_call_id orelse continue;
        if (std.mem.eql(u8, candidate_id, id)) matches += 1;
    }
    return if (matches == 1) call else null;
}

fn complete_step(calls: []const types.ToolCall, results: []const types.ChatMessage) bool {
    var matched: usize = 0;
    for (calls) |call| {
        if (call.provenance == .provider_executed and call.provider_result != null) matched += 1;
    }
    for (results) |result| {
        if (result.role != .tool) continue;
        const call = paired_call(calls, results, result) orelse continue;
        if (call.provenance != .provider_executed or call.provider_result == null) matched += 1;
    }
    return matched == calls.len;
}

fn body_wire_bytes(message: types.ChatMessage) usize {
    var bytes: usize = if (message.content) |content| content.len else 0;
    for (message.tool_calls) |call| bytes +|= call.arguments_json.len;
    return bytes;
}

/// Bytes a message contributes to the serialized request suffix that causal
/// attention must re-prefill if an earlier message is mutated: text content,
/// tool-call arguments, and replayed provider reasoning.
fn wire_bytes(message: types.ChatMessage) usize {
    var bytes = body_wire_bytes(message);
    if (message.provider_replay) |replay| bytes +|= replay.parts_json.len;
    return bytes;
}

/// Return the earliest pending split that amortizes KV-cache invalidation.
/// Rewriting retained suffix bytes costs about 0.9x at a 90% cache discount,
/// while saving about 0.1x of retired bytes per subsequent step. The 4:3 ratio
/// breaks even within roughly 12 steps. Once stale tool outputs accumulate past
/// `min_body_amortized_savings_bytes`, amortize against body+tool-arg bytes so
/// large preserved `reasoning_content` blocks do not permanently deadlock
/// long-horizon folding.
fn amortized_suffix_start(
    active: []const types.ChatMessage,
    pending: []usize,
    entries: []const Entry,
    threshold_bytes: usize,
) ?usize {
    // Entry indexes are assigned in message order, not in retirement order.
    std.mem.sortUnstable(usize, pending, {}, std.sort.asc(usize));
    var start: ?usize = null;
    var suffix_bytes: usize = 0;
    var body_suffix_bytes: usize = 0;
    var pending_bytes: usize = 0;
    var saved_bytes: usize = 0;
    var at = active.len;
    var k = pending.len;
    while (k > 0) {
        k -= 1;
        const entry = entries[pending[k]];
        const index = entry.message_index;
        while (at > index) {
            at -= 1;
            suffix_bytes +|= wire_bytes(active[at]);
            body_suffix_bytes +|= body_wire_bytes(active[at]);
        }
        const original_len = active[index].content.?.len;
        pending_bytes += original_len;
        saved_bytes += original_len - entry.replacement_len;
        const retained_suffix = suffix_bytes -| saved_bytes;
        const retained_body_suffix = body_suffix_bytes -| saved_bytes;
        const full_amortized = saved_bytes *| 4 > retained_suffix *| 3;
        const body_amortized = saved_bytes >= min_body_amortized_savings_bytes and saved_bytes *| 4 > retained_body_suffix *| 3;
        if (pending_bytes > threshold_bytes and (full_amortized or body_amortized)) start = k;
    }
    return start;
}

fn covers(later: ReadView, earlier: ReadView) bool {
    if (later.full) return true;
    if (earlier.full) return false;
    const old = earlier.range orelse return false;
    const new = later.coverage orelse return false;
    return new.start <= old.start and new.end >= old.end;
}

const Stub = struct {
    output: Output,

    pub fn format(self: Stub, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.output) {
            .edit => |path| try writer.print("[Superseded: {f} was modified again later.]", .{DisplayPath{ .bytes = path }}),
            .read => |view| {
                const path: DisplayPath = .{ .bytes = view.path };
                if (!view.full) {
                    if (view.range) |range| return writer.print("[Superseded: later read or modification of {f}, lines {d}-{d}.]", .{ path, range.start, range.end });
                }
                try writer.print("[Superseded: later read or modification of {f}.]", .{path});
            },
            .shell_fold => |fold| {
                if (fold.handle) |handle| {
                    try writer.print("<shell exit_code=\"{s}\" folded=\"true\" bytes=\"{d}\" full_output_handle=\"{s}\">stale output folded; inspect with read_tool_result</shell>", .{
                        fold.exit_code,
                        fold.bytes,
                        handle,
                    });
                } else {
                    try writer.print("<shell exit_code=\"{s}\" folded=\"true\" bytes=\"{d}\">stale output folded</shell>", .{
                        fold.exit_code,
                        fold.bytes,
                    });
                }
            },
        }
    }
};

fn shellHeaderAttr(header: []const u8, name: []const u8) ?[]const u8 {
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

fn classifyFoldableShell(call: types.ToolCall, result: types.ChatMessage) ?ShellFold {
    if (!std.mem.eql(u8, call.name, "shell")) return null;
    const content = result.content orelse return null;
    if (content.len < min_shell_fold_bytes) return null;
    if (!std.mem.startsWith(u8, content, "<shell ")) return null;
    const gt = std.mem.indexOfScalar(u8, content, '>') orelse return null;
    const header = content[0..gt];
    if (shellHeaderAttr(header, "folded") != null) return null;
    if (shellHeaderAttr(header, "state") != null) return null;
    const exit_code = shellHeaderAttr(header, "exit_code") orelse "?";
    const handle = shellHeaderAttr(header, "id") orelse
        shellHeaderAttr(header, "full_output_handle") orelse
        (if (result.tool_result_memory) |mem| mem.output_handle else null);
    return .{
        .exit_code = exit_code,
        .bytes = content.len,
        .handle = handle,
    };
}

const DisplayPath = struct {
    bytes: []const u8,

    pub fn format(self: DisplayPath, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const hex = "0123456789abcdef";
        var start: usize = 0;
        for (self.bytes, 0..) |byte, at| {
            if (byte < 0x20 or byte == 0x7f) {
                try writer.writeAll(self.bytes[start..at]);
                try writer.writeAll(&.{ '\\', 'x', hex[byte >> 4], hex[byte & 0xf] });
                start = at + 1;
            }
        }
        try writer.writeAll(self.bytes[start..]);
    }
};

fn classify(alloc: Allocator, call: types.ToolCall, result: types.ChatMessage) !?Operation {
    const content = result.content orelse return null;
    if (result.tool_result_status != .success) return null;
    if (std.mem.eql(u8, call.name, "shell")) {
        const run = try shell_read_identity.classifyRun(alloc, call.arguments_json, content) orelse return null;
        return switch (run) {
            .read => |identity| .{ .read = .{ .path = identity.path, .range = identity.range, .full = identity.full, .coverage = identity.range } },
            .write => |path| .{ .shell_write = path },
        };
    }
    const is_read = std.mem.eql(u8, call.name, "read_file");
    if (!is_read and !std.mem.eql(u8, call.name, "edit_file") and !std.mem.eql(u8, call.name, "write_file")) return null;
    const args = std.json.parseFromSliceLeaky(std.json.Value, alloc, call.arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    if (args != .object or args.object.get("query") != null) return null;
    const value = args.object.get("path") orelse return null;
    if (value != .string) return null;
    // read_file trims paths; mutation paths do not. Do not invent equivalence.
    const raw = if (is_read) std.mem.trim(u8, value.string, " \t\r\n") else value.string;
    const path = try normalize_path(alloc, raw) orelse return null;
    if (!is_read) return .{ .edit = path };
    const view = read_file_view(path, content) orelse return null;
    return .{ .read = view };
}

/// Normalize only identity-preserving POSIX spelling, never resolve '..' across
/// a possible symlink or guess a workspace/current directory.
fn normalize_path(alloc: Allocator, path: []const u8) !?[]const u8 {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return null;
    var parts = std.mem.splitScalar(u8, path, '/');
    var length: usize = if (path[0] == '/') 1 else 0;
    var count: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        length += part.len + @intFromBool(count > 0);
        count += 1;
    }
    if (count == 0) return null;
    if (length == path.len) return path;
    const normalized = try alloc.alloc(u8, length);
    var used: usize = 0;
    if (path[0] == '/') {
        normalized[0] = '/';
        used = 1;
    }
    parts = std.mem.splitScalar(u8, path, '/');
    count = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (count > 0) {
            normalized[used] = '/';
            used += 1;
        }
        @memcpy(normalized[used..][0..part.len], part);
        used += part.len;
        count += 1;
    }
    return normalized;
}

/// read_file defaults to 400 lines and additionally caps requested lines, line
/// lengths, snapshots and output bytes. Requests cannot prove actual coverage.
/// Parse its durable host-numbered envelope instead: partial/capped snapshots
/// carry a sentinel, clipped lines carry a suffix, and capped result bodies lack
/// a complete closing envelope. Full coverage requires this output metadata,
/// not transient model_view_covers_full_file (which is not persisted). A clipped
/// or incomplete row belongs to the footprint but cannot cover an older row.
fn read_file_view(path: []const u8, content: []const u8) ?ReadView {
    if (!std.mem.startsWith(u8, content, "<path>")) return null;
    const header = std.mem.find(u8, content, "</path>\n<content>\n") orelse return null;
    var at = header + "</path>\n<content>\n".len;
    var range: ?LineRange = null;
    var coverage: ?LineRange = null;
    var clipped = false;
    var sentinel = false;
    var closed = false;
    while (at < content.len) {
        if (std.mem.eql(u8, content[at..], "</content>")) {
            closed = true;
            break;
        }
        const newline = std.mem.findScalarPos(u8, content, at, '\n');
        const line = content[at .. newline orelse content.len];
        if (std.mem.startsWith(u8, line, "... [showing ") or std.mem.startsWith(u8, line, "... [start_line ") or std.mem.startsWith(u8, line, "<truncated ") or std.mem.startsWith(u8, line, "<out_of_range ")) {
            sentinel = true;
            at = if (newline) |end| end + 1 else content.len;
            continue;
        }
        var digits_end: usize = 0;
        while (digits_end < line.len and std.ascii.isDigit(line[digits_end])) : (digits_end += 1) {}
        if (digits_end == 0 or digits_end >= line.len) break;
        var sep = digits_end;
        if (line[sep] == ' ') {
            // Support both live space-numbered (`1 text`) and legacy right-padded tab (`1  \ttext`) lines.
            var probe = sep;
            while (probe < line.len and line[probe] == ' ') : (probe += 1) {}
            if (probe < line.len and line[probe] == '\t') sep = probe;
        } else if (line[sep] != '\t') {
            break;
        }
        const n = std.fmt.parseInt(usize, line[0..digits_end], 10) catch break;
        if (n == 0 or sentinel) break;
        if (range) |previous| {
            if (previous.end == std.math.maxInt(usize) or n != previous.end + 1) break;
            range.?.end = n;
        } else range = .{ .start = n, .end = n };
        const line_clipped = std.mem.endsWith(u8, line[sep + 1 ..], "... (line truncated)");
        if (!clipped and !line_clipped and newline != null) {
            if (coverage != null) coverage.?.end = n else coverage = .{ .start = n, .end = n };
        }
        clipped = clipped or line_clipped or newline == null;
        at = if (newline) |end| end + 1 else content.len;
    }
    const full = closed and !sentinel and !clipped and (range == null or range.?.start == 1);
    if (range == null and !full) return null;
    return .{ .path = path, .range = range, .full = full, .coverage = coverage };
}

const Fixture = struct {
    alloc: Allocator,
    messages: std.ArrayList(types.ChatMessage) = .empty,

    fn step(self: *Fixture, call: types.ToolCall, content: []const u8, status: ?types.PersistedToolStatus, memory: ?types.ToolResultMemory) !usize {
        const calls = try self.alloc.dupe(types.ToolCall, &.{call});
        try self.messages.append(self.alloc, .{ .role = .assistant, .content = "calling", .tool_calls = calls });
        const index = self.messages.items.len;
        try self.messages.append(self.alloc, .{ .role = .tool, .content = content, .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = status, .tool_result_memory = memory });
        return index;
    }

    fn read(self: *Fixture, path: []const u8, first: usize, count: usize, bytes_per_line: usize, full: bool) !usize {
        const body = try read_body(self.alloc, first, count, bytes_per_line);
        const shown = if (full) body else try std.fmt.allocPrint(self.alloc, "{s}... [showing {d} of {d} lines; use start_line/line_count to read more.]\n</content>", .{ body[0 .. body.len - "</content>".len], count, first + count });
        return self.step(.{ .id = "read", .name = "read_file", .arguments_json = try std.json.Stringify.valueAlloc(self.alloc, .{ .path = path }, .{}) }, shown, .success, .{ .model_view_covers_full_file = full });
    }

    fn modify(self: *Fixture, path: []const u8, name: []const u8) !void {
        _ = try self.step(.{ .id = "modify", .name = name, .arguments_json = try std.json.Stringify.valueAlloc(self.alloc, .{ .path = path }, .{}) }, "modified", .success, null);
    }
};

fn read_body(alloc: Allocator, first: usize, count: usize, bytes_per_line: usize) ![]const u8 {
    const text = try alloc.alloc(u8, bytes_per_line);
    @memset(text, 'x');
    var output: std.Io.Writer.Allocating = .init(alloc);
    try output.writer.writeAll("<path>file</path>\n<content>\n");
    for (0..count) |offset| try output.writer.print("{d}\t{s}\n", .{ first + offset, text });
    try output.writer.writeAll("</content>");
    return output.toOwnedSlice();
}

fn expect_unchanged(messages: []const types.ChatMessage, projection: Projection) !void {
    try std.testing.expect(messages.ptr == projection.messages.ptr);
    try std.testing.expectEqual(@as(usize, 0), projection.stubbed_bytes);
    try std.testing.expectEqual(@as(usize, 0), projection.stubbed_results);
    try std.testing.expectEqual(@as(usize, 0), projection.epochs);
}

test "read supersession strict threshold counts only original bytes of the superseded read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]usize{ default_epoch_bytes, default_epoch_bytes + 1 }) |bytes| {
        var fixture: Fixture = .{ .alloc = alloc };
        const overhead = (try read_body(alloc, 1, 1, 0)).len;
        const read = try fixture.read("file", 1, 1, bytes - overhead, true);
        try fixture.modify("file", "write_file");
        const projection = try project(alloc, fixture.messages.items);
        if (bytes == default_epoch_bytes) {
            try expect_unchanged(fixture.messages.items, projection);
        } else {
            try std.testing.expectEqual(bytes, projection.stubbed_bytes);
            try std.testing.expectEqual(@as(usize, 1), projection.stubbed_results);
            try std.testing.expectEqual(@as(usize, 1), projection.epochs);
            try std.testing.expectEqualStrings("[Superseded: later read or modification of file.]", projection.messages[read].content.?);
            try std.testing.expectEqual(bytes, fixture.messages.items[read].content.?.len);
        }
    }
    // Bytes of an unrelated path or of the latest read do not count toward the threshold.
    var unrelated: Fixture = .{ .alloc = alloc };
    _ = try unrelated.read("file", 1, 1, 100, true);
    try unrelated.modify("file", "edit_file");
    _ = try unrelated.read("unrelated", 1, 1, 34000, true);
    try expect_unchanged(unrelated.messages.items, try project(alloc, unrelated.messages.items));
}

test "read supersession covering reread preserves latest step and formats actual range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    const old = try fixture.read("./file", 5, 2, 17000, false);
    const latest = try fixture.read("file", 4, 4, 2, false);
    const projection = try project(alloc, fixture.messages.items);
    try std.testing.expectEqualStrings("[Superseded: later read or modification of file, lines 5-6.]", projection.messages[old].content.?);
    try std.testing.expect(fixture.messages.items[latest].content.?.ptr == projection.messages[latest].content.?.ptr);
    try std.testing.expectEqual(@as(usize, 1), projection.stubbed_results);
}

test "read supersession partial rereads cannot cover missing lines or full reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]bool{ false, true }) |full| {
        var fixture: Fixture = .{ .alloc = alloc };
        _ = try fixture.read("file", 1, 2, 17000, full);
        _ = try fixture.read("file", if (full) 1 else 2, if (full) 2 else 1, 2, false);
        try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    }
}

test "read supersession commits all pending reads only at deterministic epoch crossings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    const first = try fixture.read("first", 1, 1, 17000, true);
    try fixture.modify("first", "edit_file");
    const second = try fixture.read("second", 1, 1, 17000, true);
    try fixture.modify("second", "write_file");
    const boundary = fixture.messages.items.len;
    const third = try fixture.read("third", 1, 1, 100, true);
    try fixture.modify("third", "edit_file");
    const fourth = try fixture.read("fourth", 1, 1, 34000, true);
    try fixture.modify("fourth", "edit_file");
    const original = fixture.messages.items;
    const committed = try project(alloc, original[0..boundary]);
    try std.testing.expectEqual(@as(usize, 2), committed.stubbed_results);
    try std.testing.expectEqual(@as(usize, 1), committed.epochs);
    for (boundary..original.len + 1) |prefix| {
        const growing = try project(alloc, original[0..prefix]);
        try std.testing.expectEqualStrings(committed.messages[first].content.?, growing.messages[first].content.?);
        try std.testing.expectEqualStrings(committed.messages[second].content.?, growing.messages[second].content.?);
    }
    const final = try project(alloc, original);
    try std.testing.expectEqual(@as(usize, 4), final.stubbed_results);
    try std.testing.expectEqual(@as(usize, 2), final.epochs);
    try std.testing.expect(std.mem.startsWith(u8, final.messages[third].content.?, "[Superseded:"));
    try std.testing.expect(std.mem.startsWith(u8, final.messages[fourth].content.?, "[Superseded:"));
    // A newly allocated active-history copy models resume without any epoch state.
    const restored = try alloc.dupe(types.ChatMessage, original);
    for (restored) |*message| message.tool_result_memory = null;
    const replay = try project(alloc, restored);
    try std.testing.expectEqual(final.stubbed_bytes, replay.stubbed_bytes);
    try std.testing.expectEqual(final.epochs, replay.epochs);
    for (final.messages, replay.messages) |left, right| try std.testing.expectEqualStrings(left.content orelse "", right.content orelse "");
}

test "read supersession keeps parallel sibling reads and pairing fields intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    const old = try fixture.read("file", 1, 1, 34000, true);
    const replay: types.ProviderReplay = .{ .source = .{ .provider = @import("../../config/model_provider.zig").ProviderId.boundForTest("local"), .model = "test" }, .parts_json = "[]" };
    fixture.messages.items[old].provider_replay = replay;
    fixture.messages.items[old].created_at_ms = 123;
    fixture.messages.items[old].tool_step_created_at_ms = 456;
    fixture.messages.items[old].tool_result_memory.?.output_handle = "stored.txt";
    const calls = try alloc.dupe(types.ToolCall, &.{
        .{ .id = "parallel-read", .name = "read_file", .arguments_json = "{\"path\":\"file\"}" },
        .{ .id = "parallel-edit", .name = "edit_file", .arguments_json = "{\"path\":\"file\"}" },
    });
    try fixture.messages.append(alloc, .{ .role = .assistant, .tool_calls = calls, .provider_replay = replay });
    const latest = fixture.messages.items.len;
    try fixture.messages.append(alloc, .{ .role = .tool, .content = try read_body(alloc, 1, 1, 34000), .tool_call_id = "parallel-read", .tool_name = "read_file", .tool_result_status = .success, .tool_result_memory = .{ .model_view_covers_full_file = true } });
    try fixture.messages.append(alloc, .{ .role = .tool, .content = "modified", .tool_call_id = "parallel-edit", .tool_name = "edit_file", .tool_result_status = .success });
    const projection = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 1), projection.stubbed_results);
    try std.testing.expect(fixture.messages.items[latest].content.?.ptr == projection.messages[latest].content.?.ptr);
    var expected = fixture.messages.items[old];
    expected.content = projection.messages[old].content;
    try std.testing.expectEqualDeep(expected, projection.messages[old]);
    for (fixture.messages.items, projection.messages, 0..) |source, projected, index| {
        if (index == old) continue;
        try std.testing.expectEqualDeep(source, projected);
    }
}

test "read supersession requires successful paired native tools and ignores code values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (0..8) |case| {
        var fixture: Fixture = .{ .alloc = alloc };
        const old = try fixture.read("file", 1, 1, 34000, true);
        try fixture.modify("file", "edit_file");
        const result = fixture.messages.items.len - 1;
        const assistant = result - 1;
        const changed_calls = try alloc.dupe(types.ToolCall, fixture.messages.items[assistant].tool_calls);
        fixture.messages.items[assistant].tool_calls = changed_calls;
        switch (case) {
            0 => fixture.messages.items[result].tool_result_status = .failure,
            1 => fixture.messages.items[result].tool_result_status = null,
            2 => fixture.messages.items[result].tool_call_id = "unpaired",
            3 => fixture.messages.items[result].tool_name = "write_file",
            4 => changed_calls[0].code_origin = .{ .action_id = 1, .ordinal = 1 },
            5 => {
                const old_calls = try alloc.dupe(types.ToolCall, fixture.messages.items[old - 1].tool_calls);
                old_calls[0].code_origin = .{ .action_id = 1, .ordinal = 2 };
                fixture.messages.items[old - 1].tool_calls = old_calls;
            },
            6 => {
                const old_calls = try alloc.dupe(types.ToolCall, fixture.messages.items[old - 1].tool_calls);
                old_calls[0].name = "code_action";
                fixture.messages.items[old - 1].tool_calls = old_calls;
                fixture.messages.items[old].tool_name = "code_action";
            },
            7 => fixture.messages.items[old].tool_result_status = .failure,
            else => unreachable,
        }
        try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    }
}

test "read supersession scopes reused IDs and rejects duplicate results or calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    const old = try fixture.read("first", 1, 1, 34000, true);
    _ = try fixture.step(.{ .id = "read", .name = "edit_file", .arguments_json = "{\"path\":\"other\"}" }, "modified", .success, null);
    try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    _ = try fixture.step(.{ .id = "read", .name = "edit_file", .arguments_json = "{\"path\":\"first\"}" }, "modified", .success, null);
    try std.testing.expectEqual(@as(usize, 1), (try project(alloc, fixture.messages.items)).stubbed_results);
    const result = fixture.messages.items[fixture.messages.items.len - 1];
    try fixture.messages.append(alloc, result);
    try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    fixture.messages.items.len -= 1;
    const assistant = fixture.messages.items.len - 2;
    const call = fixture.messages.items[assistant].tool_calls[0];
    fixture.messages.items[assistant].tool_calls = try alloc.dupe(types.ToolCall, &.{ call, call });
    try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    try std.testing.expectEqual(@as(usize, 34041), fixture.messages.items[old].content.?.len);
}

test "read supersession capped request never implies full coverage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    _ = try fixture.read("file", 401, 1, 34000, false);
    const capped = try read_body(alloc, 1, 400, 1);
    const shown = try std.mem.concat(alloc, u8, &.{ capped[0 .. capped.len - "</content>".len], "... [showing 400 of 999 lines; use start_line/line_count to read more.]\n</content>" });
    _ = try fixture.step(.{ .id = "capped", .name = "read_file", .arguments_json = "{\"path\":\"file\",\"line_count\":999999}" }, shown, .success, .{ .model_view_covers_full_file = false });
    try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
}

test "read supersession uses only complete unclipped output lines for coverage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (0..4) |case| {
        var fixture: Fixture = .{ .alloc = alloc };
        _ = try fixture.read("file", 1, 2, 17000, false);
        const body = switch (case) {
            0 => "<path>file</path>\n<content>\n1\tx\n2\tpartial",
            1 => "<path>file</path>\n<content>\n1\tx\n2\tx... (line truncated)\n</content>",
            2 => "<path>file</path>\n<content>\n1\tx\n... [showing 1 of at least 2 lines; file snapshot was capped before EOF.]\n</content>",
            3 => "<path>file</path>\n<content>\n1\tx\n... [tool result truncated for read_file: original 99999 bytes; cap is 50 bytes]\n",
            else => unreachable,
        };
        _ = try fixture.step(.{ .id = "truncated", .name = "read_file", .arguments_json = "{\"path\":\"file\"}" }, body, .success, .{ .model_view_covers_full_file = true, .truncated = true });
        try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    }
    var fixture: Fixture = .{ .alloc = alloc };
    const old = try fixture.read("file", 1, 1, 34000, false);
    _ = try fixture.step(.{ .id = "prefix", .name = "read_file", .arguments_json = "{\"path\":\"file\"}" }, "<path>file</path>\n<content>\n1\tx\n2\tpartial", .success, .{ .truncated = true });
    const projection = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 1), projection.stubbed_results);
    try std.testing.expectEqualStrings("[Superseded: later read or modification of file, lines 1-1.]", projection.messages[old].content.?);
}

test "read supersession durable full coverage survives truncated older results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    const body = try read_body(alloc, 5, 2, 17000);
    const old = try fixture.step(.{ .id = "old", .name = "read_file", .arguments_json = "{\"path\":\"file\",\"start_line\":5,\"line_count\":1000}" }, body[0 .. body.len - "</content>".len - 1], .success, .{ .truncated = true });
    _ = try fixture.read("file", 1, 1, 1, true);
    const projection = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 1), projection.stubbed_results);
    try std.testing.expectEqualStrings("[Superseded: later read or modification of file, lines 5-6.]", projection.messages[old].content.?);
}

test "read supersession waits for complete parallel tool step before epoch commit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    _ = try fixture.read("file", 1, 1, 34000, true);
    const calls = try alloc.dupe(types.ToolCall, &.{
        .{ .id = "edit", .name = "edit_file", .arguments_json = "{\"path\":\"file\"}" },
        .{ .id = "other", .name = "glob_files", .arguments_json = "{}" },
    });
    try fixture.messages.append(alloc, .{ .role = .assistant, .tool_calls = calls });
    try fixture.messages.append(alloc, .{ .role = .tool, .content = "modified", .tool_call_id = "edit", .tool_name = "edit_file", .tool_result_status = .success });
    try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    try fixture.messages.append(alloc, .{ .role = .tool, .content = "failed", .tool_call_id = "other", .tool_name = "glob_files", .tool_result_status = .failure });
    try std.testing.expectEqual(@as(usize, 1), (try project(alloc, fixture.messages.items)).stubbed_results);
}

fn shell_body(alloc: Allocator, text: []const u8, exit_code: i64, truncated: bool) ![]const u8 {
    return std.json.Stringify.valueAlloc(alloc, .{
        .backend = "captured",
        .state = "completed",
        .output_truncated = truncated,
        .output_incomplete = false,
        .output_terminal_safe = true,
        .exit_code = exit_code,
        .signal = @as(?u8, null),
        .termination_indeterminate = false,
        .@"error" = @as(?u8, null),
        .output_delta = text,
    }, .{});
}

test "read supersession integrates safe shell reads with native edits and ranges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    const text = try alloc.alloc(u8, 34000);
    @memset(text, 'x');
    const old = try fixture.step(.{ .id = "cat", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"cat './file'\",\"profile\":\"clean\"}" }, try shell_body(alloc, text, 0, false), .success, null);
    try fixture.modify("file", "edit_file");
    const projection = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 1), projection.stubbed_results);
    try std.testing.expectEqualStrings("[Superseded: later read or modification of file.]", projection.messages[old].content.?);

    var ranges: Fixture = .{ .alloc = alloc };
    const earlier = try ranges.read("file", 5, 2, 17000, false);
    const later = try ranges.step(.{ .id = "sed", .name = "shell", .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"sed -n '5,6p' file\",\"profile\":\"clean\"}}" }, try shell_body(alloc, "x\ny\n", 0, false), .success, null);
    const covered = try project(alloc, ranges.messages.items);
    try std.testing.expectEqual(@as(usize, 1), covered.stubbed_results);
    try std.testing.expectEqualStrings("[Superseded: later read or modification of file, lines 5-6.]", covered.messages[earlier].content.?);
    try std.testing.expect(ranges.messages.items[later].content.?.ptr == covered.messages[later].content.?.ptr);
}

test "read supersession rejects unsuccessful truncated and compound shell evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (0..4) |case| {
        var fixture: Fixture = .{ .alloc = alloc };
        _ = try fixture.read("file", 1, 1, 34000, true);
        const command = if (case == 2) "cat file; echo extra" else "cat file";
        const arguments = try std.json.Stringify.valueAlloc(alloc, .{
            .action = "run",
            .command = command,
            .profile = if (case == 3) "user" else "clean",
        }, .{ .emit_null_optional_fields = false });
        _ = try fixture.step(.{ .id = "shell", .name = "shell", .arguments_json = arguments }, try shell_body(alloc, "x\n", if (case == 0) 1 else 0, case == 1), .success, null);
        try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    }
    // Flat shell calls omit `profile` and run in the clean default environment,
    // so completed XML output supersedes an earlier full read.
    var flat_fixture: Fixture = .{ .alloc = alloc };
    const old_flat = try flat_fixture.read("file", 1, 1, 34000, true);
    _ = try flat_fixture.step(
        .{ .id = "flat-shell", .name = "shell", .arguments_json = "{\"command\":\"cat file\"}" },
        "<shell exit_code=\"0\">\nx\n</shell>",
        .success,
        null,
    );
    const flat_projection = try project(alloc, flat_fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 1), flat_projection.stubbed_results);
    try std.testing.expectEqualStrings("[Superseded: later read or modification of file.]", flat_projection.messages[old_flat].content.?);
}

test "read supersession escapes control bytes without changing path identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    const path = "dir/new\nline\r\t\x1b.zig";
    const old = try fixture.read(path, 1, 1, 34000, true);
    try fixture.modify(path, "edit_file");
    const projection = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 1), projection.stubbed_results);
    try std.testing.expectEqualStrings("[Superseded: later read or modification of dir/new\\x0aline\\x0d\\x09\\x1b.zig.]", projection.messages[old].content.?);
    try std.testing.expect(std.mem.findAny(u8, projection.messages[old].content.?, "\r\n\t\x1b") == null);
}

test "read supersession excludes binary image omitted and query results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (0..3) |case| {
        var fixture: Fixture = .{ .alloc = alloc };
        const filler = try alloc.alloc(u8, 34000);
        @memset(filler, 'x');
        const body = if (case == 0)
            try std.fmt.allocPrint(alloc, "<path>file</path>\n<content>binary or non-utf8 file omitted ({s} bytes)</content>", .{filler})
        else if (case == 1)
            try std.fmt.allocPrint(alloc, "<path>file</path>\n<content>image attached ({s})</content>", .{filler})
        else
            try read_body(alloc, 1, 1, 34000);
        _ = try fixture.step(.{ .id = "read", .name = "read_file", .arguments_json = if (case == 2) "{\"query\":\"file\"}" else "{\"path\":\"file\"}" }, body, .success, .{ .model_view_covers_full_file = true });
        try fixture.modify("file", "edit_file");
        try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    }
}

test "read supersession rejects failed and missing success for rereads and writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][]const u8{ "read_file", "write_file" }) |name| {
        for ([_]?types.PersistedToolStatus{ .failure, null }) |status| {
            var fixture: Fixture = .{ .alloc = alloc };
            _ = try fixture.read("file", 1, 1, 34000, true);
            _ = try fixture.step(.{ .id = "failed", .name = name, .arguments_json = "{\"path\":\"file\"}" }, try read_body(alloc, 1, 1, 2), status, .{ .model_view_covers_full_file = true });
            try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
        }
    }
}

test "read supersession pairs absent tool names by ID without crossing a user boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    const old = try fixture.read("file", 1, 1, 34000, true);
    fixture.messages.items[old].tool_name = null;
    try fixture.messages.append(alloc, .{ .role = .user, .content = "continue" });
    try fixture.messages.append(alloc, .{ .role = .tool, .content = "unpaired edit", .tool_call_id = "read", .tool_name = "edit_file", .tool_result_status = .success });
    try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    try fixture.modify("file", "edit_file");
    fixture.messages.items[fixture.messages.items.len - 1].tool_name = null;
    const projection = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 1), projection.stubbed_results);
    try std.testing.expect(projection.messages[old].tool_call_id.?.ptr == fixture.messages.items[old].tool_call_id.?.ptr);
    try std.testing.expect(projection.messages[old].tool_name == null);
}

test "read supersession defers rewriting an ancient read buried behind a large live suffix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    _ = try fixture.read("ancient", 1, 1, 34000, true);
    // 100 KiB of live unrelated context accumulates after the ancient read.
    _ = try fixture.read("live_a", 1, 1, 50000, true);
    _ = try fixture.read("live_b", 1, 1, 50000, true);
    try fixture.modify("ancient", "edit_file");
    // Stubbing 34 KiB would invalidate ~100 KiB of hot suffix; hold it back.
    try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    // Once live_a is also superseded, combined dead bytes (84 KiB) justify rebasing against 50 KiB live_b.
    try fixture.modify("live_a", "edit_file");
    const first_rebase = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 2), first_rebase.stubbed_results);
    try std.testing.expectEqual(@as(usize, 1), first_rebase.epochs);
    // Modifying live_b then commits epoch 2 cleanly.
    try fixture.modify("live_b", "edit_file");
    const rebased = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 3), rebased.stubbed_results);
    try std.testing.expectEqual(@as(usize, 2), rebased.epochs);
}

test "read supersession commits an amortized tail while an older small read remains pending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    const early = try fixture.read("early", 1, 1, 100, true);
    const live = try fixture.read("live", 1, 1, 100000, true);
    const late_a = try fixture.read("late_a", 1, 1, 17000, true);
    const late_b = try fixture.read("late_b", 1, 1, 17000, true);
    try fixture.modify("late_b", "edit_file");
    try fixture.modify("early", "edit_file");
    try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));

    try fixture.modify("late_a", "edit_file");
    const tail = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 1), tail.epochs);
    try std.testing.expectEqual(@as(usize, 2), tail.stubbed_results);
    try std.testing.expectEqual(fixture.messages.items[late_a].content.?.len + fixture.messages.items[late_b].content.?.len, tail.stubbed_bytes);
    try std.testing.expectEqualDeep(fixture.messages.items[early], tail.messages[early]);
    try std.testing.expectEqualDeep(fixture.messages.items[live], tail.messages[live]);
    for ([_]usize{ late_a, late_b }) |index| {
        try std.testing.expect(std.mem.startsWith(u8, tail.messages[index].content.?, "[Superseded:"));
    }

    try fixture.modify("live", "edit_file");
    const extended = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 2), extended.epochs);
    try std.testing.expectEqual(@as(usize, 4), extended.stubbed_results);
    try std.testing.expect(std.mem.startsWith(u8, extended.messages[early].content.?, "[Superseded:"));
    for ([_]usize{ late_a, late_b }) |index| {
        try std.testing.expectEqualDeep(tail.messages[index], extended.messages[index]);
    }
}

test "read supersession retains distinct runs of a repeated shell command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]i64{ 0, 1 }) |exit_code| {
        var fixture: Fixture = .{ .alloc = alloc };
        const call: types.ToolCall = .{ .id = "shell", .name = "shell", .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"zig build test\",\"profile\":\"clean\"}}" };
        const status: types.PersistedToolStatus = if (exit_code == 0) .success else .failure;
        for ([_][]const u8{ "x" ** 34000, "y" ** 600, "z" ** 600 }) |output| {
            _ = try fixture.step(call, try shell_body(alloc, output, exit_code, false), status, null);
        }
        try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    }
}

test "read supersession replaces only results with a strictly shorter stub" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    const empty_body = "<path>empty</path>\n<content>\n</content>";
    const empty = try fixture.step(.{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"empty\"}" }, empty_body, .success, null);
    const long_path = "a" ** 300;
    const long_args = try std.json.Stringify.valueAlloc(alloc, .{ .path = long_path }, .{});
    const long_diff = "a" ** 260;
    const long = try fixture.step(.{ .id = "long", .name = "edit_file", .arguments_json = long_args }, long_diff, .success, null);
    const shorter = try fixture.step(.{ .id = "short", .name = "edit_file", .arguments_json = "{\"path\":\"brief\"}" }, "x" ** 80, .success, null);
    const unchanged = "[Superseded: equal was modified again later.]";
    const equal = try fixture.step(.{ .id = "equal", .name = "edit_file", .arguments_json = "{\"path\":\"equal\"}" }, "y" ** unchanged.len, .success, null);
    _ = try fixture.read("large", 1, 1, 34000, true);
    for ([_][]const u8{ "empty", long_path, "brief", "equal", "large" }) |path| try fixture.modify(path, "write_file");
    const projection = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 2), projection.stubbed_results);
    try std.testing.expectEqualStrings("[Superseded: brief was modified again later.]", projection.messages[shorter].content.?);
    for ([_]usize{ empty, long, equal }) |index| {
        try std.testing.expectEqualDeep(fixture.messages.items[index], projection.messages[index]);
    }
}

test "read supersession amortizes repeated native edits and writes on the same normalized path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture: Fixture = .{ .alloc = alloc };
    const diff = "x" ** 17000;
    const old = try fixture.step(.{ .id = "edit", .name = "edit_file", .arguments_json = "{\"path\":\"./dir//file\"}" }, diff, .success, null);
    const second = try fixture.step(.{ .id = "edit", .name = "edit_file", .arguments_json = "{\"path\":\"dir/./file\"}" }, diff, .success, null);
    try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));
    const unrelated = try fixture.step(.{ .id = "edit", .name = "edit_file", .arguments_json = "{\"path\":\"other\"}" }, diff, .success, null);
    try fixture.modify("dir/file", "write_file");
    const projection = try project(alloc, fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 1), projection.epochs);
    try std.testing.expectEqual(@as(usize, 2), projection.stubbed_results);
    try std.testing.expectEqual(@as(usize, 34000), projection.stubbed_bytes);
    for ([_]usize{ old, second }) |index| {
        try std.testing.expectEqualStrings("[Superseded: dir/file was modified again later.]", projection.messages[index].content.?);
    }
    try std.testing.expectEqualStrings(diff, projection.messages[unrelated].content.?);
    try std.testing.expectEqualStrings("modified", projection.messages[projection.messages.len - 1].content.?);
}

test "read supersession uses only a completed literal shell write to invalidate a file read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const success = try shell_body(alloc, "", 0, false);
    for (0..4) |case| {
        var fixture: Fixture = .{ .alloc = alloc };
        const old = try fixture.read("dir/file", 1, 1, 34000, true);
        const command = if (case == 2) "cat > ./dir//file | cat" else "cat > ./dir//file";
        const arguments = try std.json.Stringify.valueAlloc(alloc, .{ .request = .{
            .action = "run",
            .command = command,
            .profile = if (case == 3) "user" else "clean",
        } }, .{ .emit_null_optional_fields = false });
        const later = try fixture.step(.{ .id = "shell", .name = "shell", .arguments_json = arguments }, if (case == 1) try shell_body(alloc, "", 1, false) else success, .success, null);
        const projection = try project(alloc, fixture.messages.items);
        if (case == 0) {
            try std.testing.expectEqual(@as(usize, 1), projection.stubbed_results);
            try std.testing.expectEqualStrings("[Superseded: later read or modification of dir/file.]", projection.messages[old].content.?);
            try std.testing.expectEqualDeep(fixture.messages.items[later], projection.messages[later]);
        } else try expect_unchanged(fixture.messages.items, projection);
    }
    // Flat shell write with omitted profile and XML completion invalidates cleanly.
    var flat_fixture: Fixture = .{ .alloc = alloc };
    const old_flat = try flat_fixture.read("dir/file", 1, 1, 34000, true);
    const flat_later = try flat_fixture.step(
        .{ .id = "shell-flat", .name = "shell", .arguments_json = "{\"command\":\"cat > ./dir//file\"}" },
        "<shell exit_code=\"0\"></shell>",
        .success,
        null,
    );
    const flat_projection = try project(alloc, flat_fixture.messages.items);
    try std.testing.expectEqual(@as(usize, 1), flat_projection.stubbed_results);
    try std.testing.expectEqualStrings("[Superseded: later read or modification of dir/file.]", flat_projection.messages[old_flat].content.?);
    try std.testing.expectEqualDeep(flat_fixture.messages.items[flat_later], flat_projection.messages[flat_later]);
}

test "read supersession replay_signed_epoch_bytes holds 40 KiB and commits above 128 KiB when 4:3 amortized" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // 40 KiB stale read triggers under default 32 KiB, but stays unchanged under 128 KiB.
    var fixture: Fixture = .{ .alloc = alloc };
    const first = try fixture.read("first", 1, 1, 40 * 1024, true);
    try fixture.modify("first", "edit_file");
    try std.testing.expectEqual(@as(usize, 1), (try project(alloc, fixture.messages.items)).epochs);
    try expect_unchanged(
        fixture.messages.items,
        try projectWithEpochBytes(alloc, fixture.messages.items, replay_signed_epoch_bytes),
    );

    // Exceeding 128 KiB (~136 KiB dead) behind a 200 KiB live read fails 4:3 (136*4 < 200*3) and stays deferred.
    const second = try fixture.read("second", 1, 1, 96 * 1024, true);
    const blocker = try fixture.read("blocker", 1, 1, 200 * 1024, true);
    try fixture.modify("second", "edit_file");
    try expect_unchanged(
        fixture.messages.items,
        try projectWithEpochBytes(alloc, fixture.messages.items, replay_signed_epoch_bytes),
    );

    // Retiring blocker too pushes dead bytes to ~336 KiB against a tiny suffix, satisfying 4:3.
    try fixture.modify("blocker", "edit_file");
    const committed = try projectWithEpochBytes(alloc, fixture.messages.items, replay_signed_epoch_bytes);
    try std.testing.expectEqual(@as(usize, 1), committed.epochs);
    try std.testing.expectEqual(@as(usize, 3), committed.stubbed_results);
    for ([_]usize{ first, second, blocker }) |index| {
        try std.testing.expect(std.mem.startsWith(u8, committed.messages[index].content.?, "[Superseded:"));
    }

    // Above 128 KiB (~136 KiB dead) with a 100 KiB live tail satisfies 4:3 (136*4 > 100*3) and keeps the live tail intact.
    var amortized: Fixture = .{ .alloc = alloc };
    const a = try amortized.read("a", 1, 1, 40 * 1024, true);
    try amortized.modify("a", "edit_file");
    const b = try amortized.read("b", 1, 1, 96 * 1024, true);
    const live = try amortized.read("live", 1, 1, 100 * 1024, true);
    try amortized.modify("b", "edit_file");
    const projected = try projectWithEpochBytes(alloc, amortized.messages.items, replay_signed_epoch_bytes);
    try std.testing.expectEqual(@as(usize, 1), projected.epochs);
    try std.testing.expectEqual(@as(usize, 2), projected.stubbed_results);
    try std.testing.expect(std.mem.startsWith(u8, projected.messages[a].content.?, "[Superseded:"));
    try std.testing.expect(std.mem.startsWith(u8, projected.messages[b].content.?, "[Superseded:"));
    try std.testing.expectEqualDeep(amortized.messages.items[live], projected.messages[live]);
}

test "read supersession counts suffix tool arguments and provider replay in KV-cache amortization" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const selection = @import("../../config/model_provider.zig").ProviderSelection{
        .provider = @import("../../config/model_provider.zig").ProviderId.boundForTest("local"),
        .model = "deepseek-reasoner",
    };

    // Case 1: Large replayed reasoning_content in the suffix protects the warm prefix.
    var with_reasoning: Fixture = .{ .alloc = alloc };
    _ = try with_reasoning.read("ancient", 1, 1, 34_000, true);
    const reasoning_text = try alloc.alloc(u8, 80_000);
    @memset(reasoning_text, 'r');
    const replay_json = try std.fmt.allocPrint(alloc, "{{\"reasoning_content\":\"{s}\",\"_tool_call_ids\":[\"modify\"]}}", .{reasoning_text});
    const modify_calls = try alloc.dupe(types.ToolCall, &.{.{ .id = "modify", .name = "edit_file", .arguments_json = "{\"path\":\"ancient\"}" }});
    try with_reasoning.messages.append(alloc, .{
        .role = .assistant,
        .content = null,
        .tool_calls = modify_calls,
        .provider_replay = .{ .source = selection, .parts_json = replay_json },
    });
    try with_reasoning.messages.append(alloc, .{
        .role = .tool,
        .content = "modified",
        .tool_call_id = "modify",
        .tool_name = "edit_file",
        .tool_result_status = .success,
    });
    try expect_unchanged(with_reasoning.messages.items, try project(alloc, with_reasoning.messages.items));

    // Case 2: Large tool-call arguments (e.g., write_file payload) in the suffix also defer premature rewrites.
    var with_large_args: Fixture = .{ .alloc = alloc };
    _ = try with_large_args.read("ancient", 1, 1, 34_000, true);
    const large_payload = try alloc.alloc(u8, 80_000);
    @memset(large_payload, 'w');
    const write_args = try std.fmt.allocPrint(alloc, "{{\"path\":\"ancient\",\"content\":\"{s}\"}}", .{large_payload});
    _ = try with_large_args.step(.{ .id = "write", .name = "write_file", .arguments_json = write_args }, "wrote", .success, null);
    try expect_unchanged(with_large_args.messages.items, try project(alloc, with_large_args.messages.items));
}

test "read supersession folds stale XML shell outputs in amortized epochs while keeping recent steps intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var fixture: Fixture = .{ .alloc = alloc };
    const pad = try alloc.alloc(u8, 12_000);
    @memset(pad, 'x');
    const big_shell = try std.fmt.allocPrint(alloc, "<shell exit_code=\"0\">\n{s}\n</shell>", .{pad});

    // Emit 4 large shell outputs at steps 0..3 (>32 KiB total).
    var old_indices: [4]usize = undefined;
    for (0..4) |i| {
        const id = try std.fmt.allocPrint(alloc, "sh-{d}", .{i});
        const handle = try std.fmt.allocPrint(alloc, "result-shell-{d}.txt", .{i});
        old_indices[i] = try fixture.step(
            .{ .id = id, .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"pytest\"}" },
            big_shell,
            .success,
            .{ .output_handle = handle },
        );
    }
    // Still within keep_recent window -> unchanged.
    try expect_unchanged(fixture.messages.items, try project(alloc, fixture.messages.items));

    // Advance 9 small steps (steps 4..12) so steps 0..3 all exceed shell_keep_recent_steps=8.
    for (4..13) |i| {
        const id = try std.fmt.allocPrint(alloc, "sh-{d}", .{i});
        _ = try fixture.step(
            .{ .id = id, .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"echo ok\"}" },
            "<shell exit_code=\"0\">\nok\n</shell>",
            .success,
            null,
        );
    }
    const projected = try project(alloc, fixture.messages.items);
    try std.testing.expect(projected.epochs >= 1);
    try std.testing.expect(projected.stubbed_results >= 3);
    try std.testing.expect(std.mem.find(u8, projected.messages[old_indices[0]].content.?, "folded=\"true\"") != null);
    try std.testing.expect(std.mem.find(u8, projected.messages[old_indices[0]].content.?, "full_output_handle=\"result-shell-0.txt\"") != null);
    // Recent step must remain untouched.
    try std.testing.expectEqualStrings("<shell exit_code=\"0\">\nok\n</shell>", projected.messages[projected.messages.len - 1].content.?);
}

test "read supersession parses live space-numbered read_file output and XML truncated sentinels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const pad = try alloc.alloc(u8, 34_000);
    @memset(pad, 'a');

    // Partial read with `<truncated .../>` must NOT supersede disjoint lines (5-6),
    // but DOES supersede covered lines (1-2).
    var partial: Fixture = .{ .alloc = alloc };
    const old_far = try partial.step(
        .{ .id = "r1", .name = "read_file", .arguments_json = "{\"path\":\"live.zig\",\"start_line\":5,\"line_count\":2}" },
        try std.fmt.allocPrint(alloc, "<path>live.zig</path>\n<content>\n5 {s}\n6 b\n<truncated shown_lines=\"5-6\" total_lines=\"20\"/>\n</content>", .{pad}),
        .success,
        .{ .model_view_covers_full_file = false },
    );
    const old_near = try partial.step(
        .{ .id = "r2", .name = "read_file", .arguments_json = "{\"path\":\"live.zig\",\"start_line\":1,\"line_count\":2}" },
        "<path>live.zig</path>\n<content>\n1 first\n2 second\n<truncated shown_lines=\"1-2\" total_lines=\"20\"/>\n</content>",
        .success,
        .{ .model_view_covers_full_file = false },
    );
    try expect_unchanged(partial.messages.items, try project(alloc, partial.messages.items));

    // An out_of_range read (full or capped snapshot) must NOT count as full-file coverage or supersede earlier reads.
    _ = try partial.step(
        .{ .id = "r_oor", .name = "read_file", .arguments_json = "{\"path\":\"live.zig\",\"start_line\":50,\"line_count\":10}" },
        "<path>live.zig</path>\n<content>\n<out_of_range start_line=\"50\" total_lines=\"20\"/>\n</content>",
        .success,
        .{ .model_view_covers_full_file = false },
    );
    try expect_unchanged(partial.messages.items, try project(alloc, partial.messages.items));
    _ = try partial.step(
        .{ .id = "r_oor_capped", .name = "read_file", .arguments_json = "{\"path\":\"live.zig\",\"start_line\":50,\"line_count\":10}" },
        "<path>live.zig</path>\n<content>\n<out_of_range start_line=\"50\" total_lines=\"20+\" snapshot_capped=\"true\"/>\n</content>",
        .success,
        .{ .model_view_covers_full_file = false },
    );
    try expect_unchanged(partial.messages.items, try project(alloc, partial.messages.items));

    // A later full space-numbered read supersedes both earlier partial space-numbered reads.
    _ = try partial.step(
        .{ .id = "r3", .name = "read_file", .arguments_json = "{\"path\":\"live.zig\"}" },
        "<path>live.zig</path>\n<content>\n1 first\n2 second\n3 third\n</content>",
        .success,
        .{ .model_view_covers_full_file = true },
    );
    const projected = try project(alloc, partial.messages.items);
    try std.testing.expectEqual(@as(usize, 2), projected.stubbed_results);
    try std.testing.expectEqualStrings(
        "[Superseded: later read or modification of live.zig, lines 5-6.]",
        projected.messages[old_far].content.?,
    );
    try std.testing.expectEqualStrings(
        "[Superseded: later read or modification of live.zig, lines 1-2.]",
        projected.messages[old_near].content.?,
    );
}
