//! Semantic detail retention shared by hosted roots and observed children.
//! Root append callers hold their coordinator's transition mutex; optional
//! child buffers synchronize themselves. Credentials and grants stay out.
const std = @import("std");
const test_tier = @import("test_tier");
const coordinator = @import("root_turn_coordinator.zig");
const worker_runtime = @import("worker_runtime.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const result_store = @import("../session/result_store.zig");
const command_output_tail = @import("../output/command_output_tail.zig");

const max_inline_arguments = result_store.preview_bytes;
const max_inline_output = 256 * 1024;
const Retention = enum { root, observer };

fn prefix(text: []const u8, limit: usize) []const u8 {
    var end = @min(text.len, limit);
    while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

/// Build a borrowed bounded view before cloning. In particular, never clone a
/// large payload and then discard it. Root ingress supplies immutable source
/// digests from its actual retainer; optional child observation performs no IO,
/// hashing, JSON parsing, or mutation of the canonical event.
fn cloneDetail(alloc: std.mem.Allocator, event: worker_runtime.WorkerEvent, retention: Retention) !worker_runtime.WorkerEvent {
    var bounded = event;
    switch (bounded) {
        .tool_lifecycle => |*lifecycle| switch (lifecycle.*) {
            .authoritative_started => |*started| {
                var presentation = started.presentation orelse types.ToolPresentation{};
                if (presentation.args_summary) |summary| presentation.args_summary = prefix(summary, max_inline_arguments);
                if (started.arguments_json) |arguments| {
                    presentation.raw_input_bytes = arguments.len;
                    if (retention == .observer or arguments.len > max_inline_arguments) started.arguments_json = null;
                }
                if (retention == .observer) presentation.raw_input_sha256 = null;
                started.presentation = presentation;
            },
            .progress => |*progress| {
                progress.text = prefix(progress.text, max_inline_arguments);
                if (progress.full_detail) |detail| progress.full_detail = prefix(detail, max_inline_arguments);
            },
            .terminal => |*terminal| {
                var presentation = terminal.presentation orelse types.ToolPresentation{};
                if (presentation.args_summary) |summary| presentation.args_summary = prefix(summary, max_inline_arguments);
                if (terminal.result) |result| presentation.raw_result_bytes = result.len;
                if (terminal.result_memory) |*memory| {
                    // A persisted sidecar, when present, is the full result's
                    // authority; result is only the model-visible view.
                    if (memory.output_handle != null) presentation.raw_result_bytes = memory.stored_output_bytes;
                    if (memory.preview) |preview| memory.preview = prefix(preview, max_inline_arguments);
                    memory.native = null;
                }
                if (retention == .observer) {
                    presentation.raw_result_sha256 = null;
                    terminal.result = if (terminal.result_memory) |memory| memory.preview else null;
                } else if (terminal.result) |result| {
                    terminal.result = prefix(result, max_inline_output);
                }
                terminal.outcome.summary = prefix(terminal.outcome.summary, max_inline_arguments);
                terminal.presentation = presentation;
            },
            .provisional, .turn_finished => {},
        },
        else => {},
    }
    return worker_runtime.dupeWorkerEvent(alloc, bounded);
}

pub fn append(alloc: std.mem.Allocator, owner: *coordinator.Owner, event: worker_runtime.WorkerEvent) !void {
    if (event == .turn_token_update) {
        owner.input_tokens = event.turn_token_update.input_tokens;
        owner.output_tokens = event.turn_token_update.output_tokens;
        return;
    }
    if (!owner.was_backgrounded and !owner.state.live()) return;
    try appendDetail(alloc, owner, event);
}

fn sameCommand(a: worker_runtime.CommandOutputChunk, b: worker_runtime.CommandOutputChunk) bool {
    if (a.stream != b.stream) return false;
    if (a.lifecycle_id) |left| {
        const right = b.lifecycle_id orelse return false;
        return left.turn_id == right.turn_id and std.mem.eql(u8, left.call_id, right.call_id);
    }
    return b.lifecycle_id == null;
}

fn trimCommandDetail(alloc: std.mem.Allocator, owner: anytype) void {
    var index: usize = 0;
    while (owner.detail_command_bytes > command_output_tail.max_bytes and index < owner.detail_events.items.len) {
        const prior = &owner.detail_events.items[index];
        if (prior.event != .command_output or prior.event.command_output.text.len == 0) {
            index += 1;
            continue;
        }
        const buffer = &prior.command_output_buffer.?;
        const removed = command_output_tail.discardPrefix(buffer, owner.detail_command_bytes - command_output_tail.max_bytes);
        prior.event.command_output.text = buffer.items;
        prior.event.command_output.elided_bytes +|= @intCast(removed);
        owner.detail_command_bytes -= removed;
        if (buffer.items.len == 0) {
            buffer.deinit(alloc);
            prior.command_output_buffer = null;
            prior.event.command_output.text = &.{};
            // Carry one prefix marker to the next retained chunk of that
            // stream, rather than accumulating empty records as output grows.
            var next = index + 1;
            var merged = false;
            while (next < owner.detail_events.items.len) : (next += 1) {
                const candidate = &owner.detail_events.items[next];
                if (candidate.event != .command_output or !sameCommand(prior.event.command_output, candidate.event.command_output)) continue;
                candidate.event.command_output.elided_bytes +|= prior.event.command_output.elided_bytes;
                prior.deinit(alloc);
                _ = owner.detail_events.orderedRemove(index);
                merged = true;
                break;
            }
            if (merged) continue;
        }
        index += 1;
    }
}

fn appendCommandDetail(alloc: std.mem.Allocator, owner: anytype, chunk: worker_runtime.CommandOutputChunk) !void {
    if (chunk.text.len == 0 and chunk.elided_bytes == 0) return;
    if (owner.detail_events.items.len > 0) {
        const last = &owner.detail_events.items[owner.detail_events.items.len - 1];
        if (last.event == .command_output and sameCommand(last.event.command_output, chunk)) {
            const before = last.event.command_output.text.len;
            if (last.command_output_buffer == null) last.command_output_buffer = .fromOwnedSlice(last.event.command_output.text);
            const buffer = &last.command_output_buffer.?;
            const removed = try command_output_tail.append(alloc, buffer, chunk.text);
            last.event.command_output.text = buffer.items;
            last.event.command_output.elided_bytes +|= chunk.elided_bytes +| @as(u64, @intCast(removed));
            owner.detail_command_bytes = owner.detail_command_bytes - before + buffer.items.len;
            trimCommandDetail(alloc, owner);
            owner.detail_generation +%= 1;
            return;
        }
    }
    try owner.detail_events.ensureUnusedCapacity(alloc, 1);
    var metadata = chunk;
    metadata.text = &.{};
    var owned = try worker_runtime.dupeWorkerEvent(alloc, .{ .command_output = metadata });
    errdefer worker_runtime.freeWorkerEvent(alloc, owned);
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(alloc);
    const removed = try command_output_tail.append(alloc, &buffer, chunk.text);
    owned.command_output.text = buffer.items;
    owned.command_output.elided_bytes +|= @intCast(removed);
    owner.detail_events.appendAssumeCapacity(.{ .at_ms = io_mod.milliTimestamp(), .event = owned, .command_output_buffer = buffer });
    owner.detail_command_bytes += buffer.items.len;
    trimCommandDetail(alloc, owner);
    owner.detail_generation +%= 1;
}

fn appendDetail(alloc: std.mem.Allocator, owner: anytype, event: worker_runtime.WorkerEvent) !void {
    switch (event) {
        .begin_prompt, .begin_prompt_with_skill_bindings, .append_user_feedback, .assistant_presentation, .semantic_notice, .full_detail_record, .error_text, .command_output, .command_output_complete, .tool_lifecycle, .diff_block, .context_compaction, .finish_prompt => {},
        else => return,
    }
    const committed = event == .finish_prompt or (event == .context_compaction and event.context_compaction.active_prefix != null);
    if (committed) {
        // Accepted terminal history is already durable. Keep its authoritative
        // rebuild marker, not another execution snapshot with full arguments.
        var kept: usize = 0;
        for (owner.detail_events.items) |*prior| {
            switch (prior.event) {
                .semantic_notice, .full_detail_record, .error_text => {
                    owner.detail_events.items[kept] = prior.*;
                    kept += 1;
                },
                else => prior.deinit(alloc),
            }
        }
        owner.detail_events.shrinkRetainingCapacity(kept);
        owner.detail_command_bytes = 0;
        owner.detail_needs_rebuild = true;
        owner.detail_generation +%= 1;
        return;
    }
    if (event == .command_output) return appendCommandDetail(alloc, owner, event.command_output);
    const retention: Retention = if (@TypeOf(owner) == *ObserverBuffer) .observer else .root;
    var owned = try cloneDetail(alloc, event, retention);
    errdefer worker_runtime.freeWorkerEvent(alloc, owned);
    const at_ms = io_mod.milliTimestamp();
    if (event == .tool_lifecycle and event.tool_lifecycle == .progress) {
        const progress_id = event.tool_lifecycle.progress.id;
        for (owner.detail_events.items) |*prior| {
            if (prior.event != .tool_lifecycle or prior.event.tool_lifecycle != .progress) continue;
            const previous = prior.event.tool_lifecycle.progress.id;
            if (previous.turn_id != progress_id.turn_id or !std.mem.eql(u8, previous.call_id, progress_id.call_id)) continue;
            if (owned.tool_lifecycle.progress.full_detail == null) {
                owned.tool_lifecycle.progress.full_detail = prior.event.tool_lifecycle.progress.full_detail;
                prior.event.tool_lifecycle.progress.full_detail = null;
            }
            if (owned.tool_lifecycle.progress.subagent == null) owned.tool_lifecycle.progress.subagent = prior.event.tool_lifecycle.progress.subagent;
            prior.deinit(alloc);
            prior.* = .{ .at_ms = at_ms, .event = owned };
            owner.detail_generation +%= 1;
            return;
        }
    }
    try owner.detail_events.append(alloc, .{ .at_ms = at_ms, .event = owned });
    owner.detail_generation +%= 1;
    if (owner.detail_started_at_ms == null and (event == .begin_prompt or event == .begin_prompt_with_skill_bindings)) owner.detail_started_at_ms = at_ms;
}

/// The source-only stream is identical for hosted roots and observed children.
/// Rendered text is deliberately excluded; it may contain terminal controls.
pub fn sourceEvent(emission: @import("runtime/deps.zig").TextEmission) ?worker_runtime.WorkerEvent {
    const text = switch (emission) {
        .assistant_source, .operational => |text| text,
        .assistant_restarted => |text| return .{ .assistant_presentation = .{ .restarted = @constCast(text) } },
        .assistant_started, .assistant_rendered => return null,
    };
    if (text.len == 0) return null;
    return .{ .assistant_presentation = .{ .text = @constCast(text) } };
}

/// An optional observer never waits for a reader or allocates from the worker's
/// allocator. Exhaustion or contention invalidates the entire live projection;
/// readers then rebuild from canonical read-only history, never a partial tail.
pub const ObserverBuffer = struct {
    storage: []u8,
    fixed: std.heap.FixedBufferAllocator,
    mutex: std.Io.Mutex = .init,
    stale: std.atomic.Value(bool) = .init(false),
    detail_events: std.ArrayList(coordinator.DetailEvent) = .empty,
    detail_command_bytes: usize = 0,
    detail_generation: u64 = 0,
    detail_started_at_ms: ?i64 = null,
    detail_needs_rebuild: bool = false,

    pub fn init(alloc: std.mem.Allocator, capacity: usize) !ObserverBuffer {
        const storage = try alloc.alloc(u8, capacity);
        return .{ .storage = storage, .fixed = .init(storage) };
    }

    pub fn deinit(self: *ObserverBuffer, alloc: std.mem.Allocator) void {
        // Every retained payload belongs to this one bounded allocation.
        alloc.free(self.storage);
        self.* = undefined;
    }

    pub fn observe(self: *ObserverBuffer, event: worker_runtime.WorkerEvent) void {
        if (self.stale.load(.acquire)) return;
        if (!self.mutex.tryLock()) {
            self.stale.store(true, .release);
            return;
        }
        defer self.mutex.unlock(io_mod.getIo());
        appendDetail(self.fixed.allocator(), self, event) catch {
            self.stale.store(true, .release);
        };
        if (self.detail_needs_rebuild) self.stale.store(true, .release);
    }
};

test "bounded detail observer owns borrowed source and fails closed on overflow" {
    const alloc = std.testing.allocator;
    var observer = try ObserverBuffer.init(alloc, 4096);
    defer observer.deinit(alloc);
    var text = [_]u8{ 'a', 'b', 'c' };
    observer.observe(sourceEvent(.{ .assistant_source = &text }).?);
    text[0] = 'x';
    try std.testing.expectEqualStrings("abc", observer.detail_events.items[0].event.assistant_presentation.text);
    try std.testing.expect(sourceEvent(.{ .assistant_rendered = "ignored" }) == null);
    const huge = try alloc.alloc(u8, 8192);
    defer alloc.free(huge);
    @memset(huge, 'z');
    observer.observe(sourceEvent(.{ .assistant_source = huge }).?);
    try std.testing.expect(observer.stale.load(.acquire));
}

test "bounded detail observer never waits for an active reader" {
    const alloc = std.testing.allocator;
    var observer = try ObserverBuffer.init(alloc, 4096);
    defer observer.deinit(alloc);
    observer.mutex.lockUncancelable(io_mod.getIo());
    observer.observe(.{ .begin_prompt = .{ .text = @constCast("request") } });
    observer.mutex.unlock(io_mod.getIo());
    try std.testing.expect(observer.stale.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), observer.detail_events.items.len);
}

test "root detail ledger retains bounded ten MiB tool sources without changing canonical bytes" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const body = try alloc.alloc(u8, 10 * 1024 * 1024);
    defer alloc.free(body);
    @memset(body, 'a');
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    var storage: [512 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var owner: coordinator.Owner = .{ .id = 7, .request = &.{}, .state = .foreground_running };
    defer owner.clearDetail(fixed.allocator());
    const id: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "large-root-call" };
    const started: worker_runtime.WorkerEvent = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
        .arguments_json = body,
        .presentation = .{ .args_summary = "large.txt", .raw_input_sha256 = digest },
    } } };
    const terminal: worker_runtime.WorkerEvent = .{ .tool_lifecycle = .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Written large.txt" },
        .result = body,
        .presentation = .{ .raw_result_sha256 = digest },
    } } };
    try append(fixed.allocator(), &owner, started);
    try append(fixed.allocator(), &owner, terminal);
    const retained_start = owner.detail_events.items[0].event.tool_lifecycle.authoritative_started;
    const retained_terminal = owner.detail_events.items[1].event.tool_lifecycle.terminal;
    try std.testing.expect(retained_start.arguments_json == null);
    try std.testing.expectEqualStrings(id.call_id, retained_start.id.call_id);
    try std.testing.expectEqualStrings("large.txt", retained_start.presentation.?.args_summary.?);
    try std.testing.expectEqual(body.len, retained_start.presentation.?.raw_input_bytes.?);
    try std.testing.expectEqualDeep(digest, retained_start.presentation.?.raw_input_sha256.?);
    try std.testing.expectEqual(body.len, retained_terminal.presentation.?.raw_result_bytes.?);
    try std.testing.expectEqualDeep(digest, retained_terminal.presentation.?.raw_result_sha256.?);
    try std.testing.expectEqual(@as(usize, max_inline_output), retained_terminal.result.?.len);
    try std.testing.expect(fixed.end_index < storage.len);
    try std.testing.expectEqual(body.ptr, started.tool_lifecycle.authoritative_started.arguments_json.?.ptr);
    try std.testing.expectEqual(body.ptr, terminal.tool_lifecycle.terminal.result.?.ptr);
    try std.testing.expectEqual(body.len, started.tool_lifecycle.authoritative_started.arguments_json.?.len);
    try std.testing.expectEqual(body.len, terminal.tool_lifecycle.terminal.result.?.len);
    try std.testing.expect(std.mem.allEqual(u8, body, 'a'));
}

test "child observer retains ten MiB tool descriptors and verified sidecar sizes without raw hashing" {
    const alloc = std.testing.allocator;
    const body = try alloc.alloc(u8, 10 * 1024 * 1024);
    defer alloc.free(body);
    @memset(body, 'r');
    var observer = try ObserverBuffer.init(alloc, 32 * 1024);
    defer observer.deinit(alloc);
    const id: types.ToolLifecycleId = .{ .turn_id = 3, .call_id = "large-child-call" };
    const started: worker_runtime.WorkerEvent = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = body,
        .presentation = .{ .args_summary = "source.txt" },
    } } };
    const terminal: worker_runtime.WorkerEvent = .{ .tool_lifecycle = .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Read source.txt" },
        .result = body,
        .result_memory = .{
            .output_handle = "result-verified.txt",
            .preview = "bounded persisted preview",
            .output_bytes = body.len + 1,
            .stored_output_bytes = body.len,
        },
    } } };
    observer.observe(started);
    observer.observe(terminal);
    try std.testing.expect(!observer.stale.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), observer.detail_events.items.len);
    const retained_start = observer.detail_events.items[0].event.tool_lifecycle.authoritative_started;
    const retained_terminal = observer.detail_events.items[1].event.tool_lifecycle.terminal;
    try std.testing.expect(retained_start.arguments_json == null);
    try std.testing.expectEqualStrings(id.call_id, retained_start.id.call_id);
    try std.testing.expectEqualStrings("source.txt", retained_start.presentation.?.args_summary.?);
    try std.testing.expectEqual(body.len, retained_start.presentation.?.raw_input_bytes.?);
    try std.testing.expect(retained_start.presentation.?.raw_input_sha256 == null);
    try std.testing.expectEqualStrings("result-verified.txt", retained_terminal.result_memory.?.output_handle.?);
    try std.testing.expectEqual(body.len, retained_terminal.presentation.?.raw_result_bytes.?);
    try std.testing.expect(retained_terminal.presentation.?.raw_result_sha256 == null);
    try std.testing.expectEqualStrings("bounded persisted preview", retained_terminal.result.?);
    try std.testing.expect(observer.fixed.end_index < observer.storage.len);
    try std.testing.expectEqual(body.len, started.tool_lifecycle.authoritative_started.arguments_json.?.len);
    try std.testing.expectEqual(body.len, terminal.tool_lifecycle.terminal.result.?.len);
    try std.testing.expect(std.mem.allEqual(u8, body, 'r'));
}

test "child observer committed history requests canonical rebuild without cloning execution" {
    const alloc = std.testing.allocator;
    const body = try alloc.alloc(u8, 10 * 1024 * 1024);
    defer alloc.free(body);
    @memset(body, 'h');
    var calls = [_]types.ToolCall{.{ .id = "persisted-call", .name = "write_file", .arguments_json = body }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls }};
    var observer = try ObserverBuffer.init(alloc, 4096);
    defer observer.deinit(alloc);
    observer.observe(.{ .finish_prompt = .{ .turn = .{ .assistant = .{
        .user = .{ .text = @constCast("write") },
        .assistant = @constCast("written"),
        .execution = .{ .tool_steps = &steps },
    } } } });
    try std.testing.expect(observer.detail_needs_rebuild);
    try std.testing.expect(observer.stale.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), observer.detail_events.items.len);
    try std.testing.expectEqual(@as(usize, 0), observer.fixed.end_index);
    try std.testing.expectEqual(body.ptr, calls[0].arguments_json.ptr);
}

test "root detail ledger command source retains only the shared command tail budget" {
    const tail = @import("../output/command_output_tail.zig");
    const alloc = std.testing.allocator;
    const source = try alloc.alloc(u8, tail.max_bytes * 2 + 71);
    defer alloc.free(source);
    @memset(source, 'r');
    const suffix = "LEDGER_TAIL_END\n";
    @memcpy(source[source.len - suffix.len ..], suffix);
    var owner: coordinator.Owner = .{ .id = 7, .request = &.{}, .state = .foreground_running };
    defer owner.clearDetail(alloc);
    try append(alloc, &owner, .{ .begin_prompt = .{ .text = @constCast("Show command tail"), .root_turn_id = 7 } });
    try append(alloc, &owner, .{ .command_output = .{
        .lifecycle_id = .{ .turn_id = 7, .call_id = "ledger-command" },
        .stream = .stdout,
        .text = source,
    } });
    const retained = owner.detail_events.items[1].event.command_output;
    try std.testing.expectEqual(tail.max_bytes, retained.text.len);
    try std.testing.expectEqualStrings(source[source.len - tail.max_bytes ..], retained.text);
    try std.testing.expect(source.ptr != retained.text.ptr);
    try std.testing.expectEqual(@as(u64, source.len - tail.max_bytes), retained.elided_bytes);
    try std.testing.expectEqual(tail.max_bytes, owner.detail_command_bytes);
}

test "root detail ledger coalesces UTF8 command chunks and clones exact omission metadata" {
    const alloc = std.testing.allocator;
    const source = try alloc.alloc(u8, (command_output_tail.max_bytes / 3 + 100) * 3);
    defer alloc.free(source);
    for (0..source.len / 3) |index| @memcpy(source[index * 3 ..][0..3], "界");
    var owner: coordinator.Owner = .{ .id = 7, .request = &.{}, .state = .foreground_running };
    defer owner.clearDetail(alloc);
    try append(alloc, &owner, .{ .begin_prompt = .{ .text = @constCast("Show command tail"), .root_turn_id = 7 } });
    var offset: usize = 0;
    while (offset < source.len) {
        const end = @min(source.len, offset + 8190);
        try append(alloc, &owner, .{ .command_output = .{ .lifecycle_id = .{ .turn_id = 7, .call_id = "command" }, .stream = .stdout, .text = source[offset..end] } });
        try std.testing.expect(owner.detail_command_bytes <= command_output_tail.max_bytes);
        try std.testing.expectEqual(@as(usize, 2), owner.detail_events.items.len);
        offset = end;
    }
    const retained = owner.detail_events.items[1].event;
    try std.testing.expectEqual(@as(u64, 300), retained.command_output.elided_bytes);
    try std.testing.expectEqualStrings(source[300..], retained.command_output.text);
    try std.testing.expect(owner.detail_events.items[1].command_output_buffer.?.capacity <= command_output_tail.max_bytes);
    const copied = try worker_runtime.dupeWorkerEvent(alloc, retained);
    defer worker_runtime.freeWorkerEvent(alloc, copied);
    owner.clearDetail(alloc);
    try std.testing.expectEqual(@as(usize, 0), owner.detail_command_bytes);
    try std.testing.expectEqual(@as(usize, 0), owner.detail_events.items.len);
    try std.testing.expectEqual(@as(u64, 300), copied.command_output.elided_bytes);
    try std.testing.expectEqualStrings(source[300..], copied.command_output.text);
    var model = @import("../host/transcript.zig").TranscriptModel.init(alloc);
    defer model.deinit();
    try model.apply(.{ .begin_prompt = .{ .text = @constCast("Show command tail"), .root_turn_id = 7 } });
    try model.apply(copied);
    try std.testing.expectEqual(@as(?u64, 300), model.blocks.items[1].elided_bytes);
    try std.testing.expectEqualStrings(source[300..], model.blocks.items[1].output.?);
}

test "root detail ledger bounds all command calls and retires coalesced buffers at commit" {
    const alloc = std.testing.allocator;
    const size = command_output_tail.max_bytes / 2 + 31;
    const source = try alloc.alloc(u8, size);
    defer alloc.free(source);
    var owner: coordinator.Owner = .{ .id = 7, .request = &.{}, .state = .foreground_running };
    defer owner.clearDetail(alloc);
    for ([_][]const u8{ "first", "second", "third", "second" }, 0..) |call_id, index| {
        @memset(source, @as(u8, '1') + @as(u8, @intCast(index)));
        try append(alloc, &owner, .{ .command_output = .{ .lifecycle_id = .{ .turn_id = 7, .call_id = call_id }, .stream = .stdout, .text = source } });
        try std.testing.expect(owner.detail_command_bytes <= command_output_tail.max_bytes);
    }
    var retained: usize = 0;
    var elided: u64 = 0;
    for (owner.detail_events.items) |entry| {
        const chunk = entry.event.command_output;
        retained += chunk.text.len;
        elided += chunk.elided_bytes;
    }
    try std.testing.expectEqual(command_output_tail.max_bytes, retained);
    try std.testing.expectEqual(retained, owner.detail_command_bytes);
    try std.testing.expectEqual(@as(u64, size * 4 - retained), elided);
    try std.testing.expectEqual(@as(usize, 3), owner.detail_events.items.len);
    try std.testing.expectEqual(@as(u64, size), owner.detail_events.items[2].event.command_output.elided_bytes);
    try std.testing.expect(std.mem.allEqual(u8, owner.detail_events.items[2].event.command_output.text, '4'));
    try append(alloc, &owner, .{ .finish_prompt = .{ .turn = .{ .assistant = .{ .user = .{ .text = @constCast("Show command tail") }, .assistant = @constCast("Done") } } } });
    try std.testing.expect(owner.detail_needs_rebuild);
    try std.testing.expectEqual(@as(usize, 0), owner.detail_command_bytes);
    try std.testing.expectEqual(@as(usize, 0), owner.detail_events.items.len);
}
