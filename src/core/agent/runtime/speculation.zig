//! One speculative read set per released provider stream. Stream ownership
//! (including retry and teardown) stays on the turn thread. Each worker owns
//! its arena; no worker allocates from the turn or response arena.
const std = @import("std");
const Language = @import("../../config/code_language.zig").Language;
const code_action = @import("code_action.zig");
const scan = @import("speculation_scan.zig");
const deps_mod = @import("deps.zig");
const contracts = @import("tool_contracts.zig");
const stream_provider = @import("../stream_provider.zig");
const io_mod = @import("../../shared/io.zig");
const otel = @import("../../telemetry/telemetry.zig");
const types = @import("../../shared/types.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const ToolExecutionRequest = contracts.ToolExecutionRequest;
const ToolExecutionResult = contracts.ToolExecutionResult;
const Lookup = contracts.SpeculationLookup;
const AgentRuntimeDeps = deps_mod.AgentRuntimeDeps;
const max_launches = 16;
const max_in_flight = 8;

const Work = struct {
    arena: std.heap.ArenaAllocator,
    call: ToolCall,
    binding: ?types.McpToolBinding,
    thread: ?std.Thread = null,
    done: std.Io.Event = .unset,
    start_ns: i96 = 0,
    finish_ns: i96 = 0,
    result: ?ToolExecutionResult = null,
    progress: contracts.SpeculativeProgress,
    claimed: bool = false,
    used: bool = false,
};

pub const Speculation = struct {
    alloc: Allocator,
    scratch: std.heap.ArenaAllocator,
    scanner: scan.Scanner,
    deps: *const AgentRuntimeDeps,
    request: ToolExecutionRequest,
    dynamic_tools: []const stream_provider.DynamicFunctionTool,
    advertised_tool_names: []const []const u8,
    epoch: u64,
    parent_cancel: *const std.atomic.Value(bool),
    cancel: std.atomic.Value(bool) = .init(false),
    span: otel.Span,
    mutex: std.Io.Mutex = .init,
    stopped: bool = false,
    accepted: bool = false,
    hit_count: usize = 0,
    stale_count: usize = 0,
    native_id: ?[]const u8 = null,
    native_deltas: bool = false,
    native_complete_at_start: bool = false,
    text_offset: ?usize = null,
    text_probe_end: usize = 0,
    text_closed: bool = false,
    jobs: std.ArrayList(*Work) = .empty,
    active: usize = 0,

    /// `alloc` must be thread-safe. All request slices are immutable until
    /// destruction; the request's reallocatable message and grant slices are
    /// copied here before any worker starts. The owner must join before reuse.
    pub fn create(alloc: Allocator, deps: *const AgentRuntimeDeps, language: Language, epoch: u64, parent_cancel: *const std.atomic.Value(bool), request: ToolExecutionRequest, advertised_tool_names: []const []const u8, dynamic_tools: []const stream_provider.DynamicFunctionTool) !*Speculation {
        const self = try alloc.create(Speculation);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .scratch = .init(alloc),
            .scanner = scan.Scanner.init(alloc, language),
            .deps = deps,
            .request = request,
            .dynamic_tools = dynamic_tools,
            .advertised_tool_names = advertised_tool_names,
            .epoch = epoch,
            .parent_cancel = parent_cancel,
            .span = undefined,
        };
        errdefer self.scanner.deinit();
        errdefer self.scratch.deinit();
        const scratch = self.scratch.allocator();
        self.request.current_turn_messages = try scratch.dupe(types.ChatMessage, request.current_turn_messages);
        self.request.session_grants = try scratch.dupe(types.PermissionGrant, request.session_grants);
        self.request.speculation_cancel = &self.cancel;
        self.span = otel.startSpan("speculation", request.telemetry_ctx, .internal);
        return self;
    }

    pub fn destroy(self: *Speculation) void {
        self.cancel.store(true, .release);
        for (self.jobs.items) |job| {
            if (job.thread) |thread| thread.join();
            if (job.result) |result| {
                if (!job.used) {
                    if (result.result_commit) |token| token.cancel();
                    if (result.command_replay_capture) |capture| capture.discard(job.arena.allocator());
                    if (result.inner_usage) |usage| {
                        if (self.deps.report_inner_tool_usage) |report| report(self.deps.ctx, job.call.name, usage);
                    }
                }
            }
            job.arena.deinit();
            self.alloc.destroy(job);
        }
        self.span.attr("reirin.speculation.launched", self.jobs.items.len);
        self.span.attr("reirin.speculation.hit", self.hit_count);
        self.span.attr("reirin.speculation.wasted", self.jobs.items.len - self.hit_count);
        self.span.attr("reirin.speculation.stale", self.stale_count);
        self.span.end();
        self.scanner.deinit();
        self.scratch.deinit();
        self.alloc.destroy(self);
    }

    fn invalidate(self: *Speculation) void {
        self.stopped = true;
        self.accepted = false;
        self.cancel.store(true, .release);
    }

    pub fn nativeStart(self: *Speculation, id: []const u8, name: []const u8, arguments: ?[]const u8) void {
        if (self.cancel.load(.acquire)) return;
        if (!std.mem.eql(u8, name, "code_action") or self.text_offset != null) return self.invalidate();
        if (self.native_id) |prior| {
            // Some transports report the same call again when its arguments
            // become complete. Only a distinct invocation invalidates it.
            if (!std.mem.eql(u8, prior, id)) return self.invalidate();
        } else {
            self.native_id = self.scratch.allocator().dupe(u8, id) catch return self.invalidate();
        }
        if (arguments) |json| if (!self.native_deltas and !self.native_complete_at_start) {
            self.nativeInput(json);
            self.native_complete_at_start = true;
        };
    }

    pub fn nativeInput(self: *Speculation, chunk: []const u8) void {
        if (self.cancel.load(.acquire) or chunk.len == 0) return;
        // Code mode advertises exactly one native tool. Some providers send
        // its identity only after all the arguments (e.g. at block stop).
        // Untagged input outside the first object cannot safely be attributed.
        if (self.text_offset != null or self.native_complete_at_start or self.scanner.nativeComplete()) return self.invalidate();
        if (self.stopped) return;
        self.native_deltas = true;
        self.scanner.feedNativeArguments(chunk) catch {
            self.stopped = true;
            return;
        };
        self.launchAvailable();
    }

    pub fn textInput(self: *Speculation, full: []const u8) void {
        if (self.stopped or self.native_id != null or self.native_deltas or self.text_closed) return;
        const start = self.text_offset orelse start: {
            const opener = "<reirin_code>";
            const from = self.text_probe_end -| (opener.len - 1);
            self.text_probe_end = full.len;
            if (std.mem.findPos(u8, full, from, opener) == null) return;
            break :start code_action.streamingBodyStart(full) orelse return;
        };
        self.text_offset = start;
        const close = "</reirin_code>";
        const tail = full[start..];
        const end: usize = if (std.mem.find(u8, tail, close)) |at| end: {
            self.text_closed = true;
            break :end at;
        } else end: {
            // Never hand a partial closing tag to the language scanner.
            var suffix = @min(tail.len, close.len - 1);
            while (suffix > 0 and !std.mem.endsWith(u8, tail, close[0..suffix])) suffix -= 1;
            break :end tail.len - suffix;
        };
        self.text_offset = start + end;
        if (end == 0) return;
        self.scanner.feedCode(tail[0..end]) catch {
            self.stopped = true;
            return;
        };
        self.launchAvailable();
    }

    /// Only the authoritative accepted code action can consume these reads.
    pub fn accept(self: *Speculation, native: ?ToolCall) void {
        if (self.cancel.load(.acquire)) return;
        if (native) |call| {
            if (self.native_id) |id| {
                if (!std.mem.eql(u8, id, call.id)) return self.invalidate();
            } else if (self.text_offset != null) return self.invalidate();
        } else if (self.native_id != null or self.native_deltas) return self.invalidate();
        self.accepted = true;
    }

    fn launchAvailable(self: *Speculation) void {
        if (self.parent_cancel.load(.acquire)) return self.invalidate();
        if (self.deps.allows_speculation == null) {
            self.stopped = true;
            return;
        }
        const io = io_mod.getIo();
        if (self.active != 0) for (self.jobs.items) |job| {
            if (job.thread) |thread| if (job.done.isSet()) {
                thread.join();
                job.thread = null;
                self.active -= 1;
            };
        };
        while (self.scanner.next()) |event| {
            const candidate = switch (event) {
                .call => |call| call,
                .barrier => break,
            };
            var binding: ?types.McpToolBinding = null;
            if (self.deps.tool_registry.lookup(candidate.name)) |tool| {
                if (!tool.speculation_eligible or tool.provider_executed or !tool.model_visible or !@import("../../shared/collections.zig").containsString(self.advertised_tool_names, candidate.name)) break;
            } else {
                for (self.dynamic_tools) |tool| {
                    if (!tool.unavailable and std.mem.eql(u8, tool.name, candidate.name)) {
                        binding = tool.mcp_binding;
                        break;
                    }
                }
                if (binding == null or !binding.?.speculation_eligible) break;
            }
            if (self.active == max_in_flight) continue;
            const call: ToolCall = .{
                .id = "speculative-read",
                .name = candidate.name,
                .arguments_json = candidate.arguments_json,
                .code_origin = .{ .action_id = 0, .ordinal = 0 },
            };
            var preflight_arena = std.heap.ArenaAllocator.init(self.alloc);
            defer preflight_arena.deinit();
            var preflight = self.requestFor(call, binding, preflight_arena.allocator());
            if (self.deps.snapshot_root_permission_mode) |snapshot| preflight.permission_mode = snapshot(self.deps.ctx);
            if (!self.deps.allows_speculation.?(self.deps.ctx, preflight)) continue;
            self.jobs.ensureUnusedCapacity(self.scratch.allocator(), 1) catch break;
            const job = self.alloc.create(Work) catch break;
            job.* = .{ .arena = .init(self.alloc), .call = call, .binding = binding, .progress = undefined };
            job.progress = .{ .alloc = job.arena.allocator() };
            var execute_request = self.requestFor(call, binding, job.arena.allocator());
            execute_request.permission_mode = preflight.permission_mode;
            execute_request.telemetry_ctx = self.span.context();
            execute_request.speculation_progress = &job.progress;
            job.thread = io_mod.spawnThread(.{}, workMain, .{ self.deps, job, execute_request, io }) catch {
                self.alloc.destroy(job);
                break;
            };
            self.jobs.appendAssumeCapacity(job);
            self.active += 1;
            if (self.jobs.items.len == max_launches) break;
        } else return;
        self.stopped = true;
    }

    fn requestFor(self: *const Speculation, call: ToolCall, binding: ?types.McpToolBinding, alloc: Allocator) ToolExecutionRequest {
        var request = self.request;
        request.call_allocator = alloc;
        request.result_allocator = alloc;
        request.call = call;
        request.expected_mcp_binding = binding;
        return request;
    }

    fn workMain(deps: *const AgentRuntimeDeps, job: *Work, request: ToolExecutionRequest, io: std.Io) void {
        defer job.done.set(io);
        if (request.speculation_cancel.?.load(.acquire)) return;
        job.start_ns = std.Io.Clock.awake.now(io).nanoseconds;
        job.result = deps.execute_tool_call(deps.ctx, request) catch null;
        job.finish_ns = std.Io.Clock.awake.now(io).nanoseconds;
    }

    pub fn lookup(self: *Speculation, alloc: Allocator, call: ToolCall, binding: ?types.McpToolBinding, epoch: u64) Lookup {
        if (self.parent_cancel.load(.acquire)) return .{ .cancelled = true };
        if (!self.accepted or call.code_origin == null) return .{};
        if (self.deps.tool_registry.lookup(call.name)) |tool| {
            if (!tool.speculation_eligible or tool.provider_executed) return .{};
        } else if (binding == null or !binding.?.speculation_eligible) return .{};
        if (self.jobs.items.len == 0) return .{ .outcome = .miss };
        const io = io_mod.getIo();
        const lookup_ns = std.Io.Clock.awake.now(io).nanoseconds;
        const json = scan.canonicalJson(alloc, call.arguments_json) catch return .{ .outcome = .miss };
        defer alloc.free(json);
        for (self.jobs.items) |job| {
            if (!std.mem.eql(u8, job.call.name, call.name) or !std.mem.eql(u8, job.call.arguments_json, json) or !sameBinding(job.binding, binding)) continue;
            self.mutex.lockUncancelable(io);
            if (job.claimed) {
                self.mutex.unlock(io);
                continue;
            }
            if (self.epoch != epoch) {
                self.stale_count += 1;
                self.mutex.unlock(io);
                return .{ .outcome = .stale };
            }
            job.claimed = true;
            self.mutex.unlock(io);
            while (!job.done.isSet()) {
                if (self.parent_cancel.load(.acquire)) {
                    self.cancel.store(true, .release);
                    return .{ .cancelled = true };
                }
                job.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(25) } }) catch {};
            }
            if (self.parent_cancel.load(.acquire)) return .{ .cancelled = true };
            const result = job.result orelse continue;
            if (job.progress.capture_failed or result.status != .success or result.cancelled or result.finish_turn or
                result.diff_entry != null or result.committed_file_handoff != null or
                result.result_commit != null or result.command_replay_capture != null or
                result.deferred_tool_completion != null or result.tool_result_memory_prepared or
                result.selected_dynamic_tools.len != 0 or result.retired_dynamic_tool_names.len != 0 or
                (tool_result_errors.isToolOutputError(result.model_output) catch true)) continue;
            self.mutex.lockUncancelable(io);
            job.used = true;
            self.hit_count += 1;
            self.mutex.unlock(io);
            const saved_ns = @max(0, @min(lookup_ns, job.finish_ns) - job.start_ns);
            return .{ .outcome = .hit, .saved_ms = @intCast(@divTrunc(saved_ns, std.time.ns_per_ms)), .result = result, .progress = job.progress.events.items };
        }
        return .{ .outcome = .miss };
    }
};

fn sameBinding(lhs: ?types.McpToolBinding, rhs: ?types.McpToolBinding) bool {
    if (lhs) |binding| return if (rhs) |other| binding.sameDefinition(other) else false;
    return rhs == null;
}

/// A hit takes the host's real publication path, not its tool implementation.
/// Test/embedded adapters without this hook can consume the borrowed result directly.
pub fn dispatch(deps: *const AgentRuntimeDeps, request: ToolExecutionRequest) !ToolExecutionResult {
    if (request.speculation.cancelled) return error.Cancelled;
    if (request.speculation.result) |result| {
        if (deps.publish_speculation_hit) |publish| return publish(deps.ctx, request);
        return result;
    }
    return deps.execute_tool_call(deps.ctx, request);
}
