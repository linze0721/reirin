const std = @import("std");
const test_tier = @import("test_tier");
const i18n = @import("../../i18n/i18n.zig");
const messages = i18n.tools;
const mem_utils = @import("../../shared/mem_utils.zig");
const command_admission = @import("../../permissions/command_admission.zig");
const managed_execution = @import("../../execution/managed_execution.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const types = @import("../../shared/types.zig");
const shared_theme = @import("../../shared/theme.zig");
const text_utils = @import("../../shared/text_utils.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_args = @import("../../tooling/tool_args.zig");
const tool_projection = @import("../../tooling/tool_projection.zig");
const tooling_presentation = @import("../../tooling/tool_presentation.zig");
const otel = @import("../../telemetry/telemetry.zig");
const diff = @import("../../output/diff.zig");
const file_mutation_contract = @import("../../tooling/file_mutation_contract.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");
const test_builtin_tools = @import("../../../builtins/tools.zig");

const runtime_deps = @import("deps.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const collections = @import("../../shared/collections.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const DiffEntryPayload = runtime_tool_contracts.DiffEntryPayload;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

fn allocMessage(alloc: Allocator, locale: i18n.Locale, comptime key: messages.Msg, args: anytype) Allocator.Error![]u8 {
    return switch (locale) {
        inline else => |selected| std.fmt.allocPrint(alloc, messages.text(selected, key), args),
    };
}

pub fn isProviderSearchAlias(tool_name: []const u8) bool {
    return tooling_presentation.isProviderSearchAlias(tool_name);
}

pub fn streamStartMayHaveExecutedAtProvider(
    registry: tool_dispatch.Registry,
    tool_name: []const u8,
) bool {
    if (isProviderSearchAlias(tool_name)) return true;
    const spec = registry.lookup(tool_name) orelse return false;
    return spec.provider_executed;
}

fn fallbackToolDisplay(
    locale: i18n.Locale,
    registry: tool_dispatch.Registry,
    tool_name: []const u8,
) []const u8 {
    // Provider-executed search backends are never registered locally; their
    // stream names (exa_search, ...) are internal identifiers, not display copy.
    if (tooling_presentation.isProviderSearchAlias(tool_name)) return messages.text(locale, .runtime_web_search);
    return if (registry.lookup(tool_name) != null) messages.text(locale, .tool_call) else tool_name;
}

pub const ProvisionalToolStatuses = struct {
    const TrackedStatus = struct {
        id: []u8,
        tool_name: []u8,
        label_value: ?[]u8,

        fn deinit(self: *TrackedStatus, alloc: Allocator) void {
            mem_utils.free(alloc, self.id);
            mem_utils.free(alloc, self.tool_name);
            if (self.label_value) |value| mem_utils.free(alloc, value);
            self.* = undefined;
        }
    };

    tracked: std.ArrayList(TrackedStatus) = .empty,
    terminal_ids: std.ArrayList([]u8) = .empty,
    presentation_group_id: ?types.ToolPresentationGroupId = null,
    model_step_id: ?u64 = null,

    pub const StartPreflight = union(enum) {
        ineligible,
        eligible: struct {
            action_label: []const u8,
            activity_kind: types.ToolActivityKind,
        },
    };

    pub fn deinit(self: *ProvisionalToolStatuses, alloc: Allocator) void {
        for (self.tracked.items) |*status| status.deinit(alloc);
        self.tracked.deinit(alloc);
        for (self.terminal_ids.items) |id| mem_utils.free(alloc, id);
        self.terminal_ids.deinit(alloc);
    }

    // Admission metadata stays canonical; publish localizes only the visible label.
    pub fn preflight(registry: tool_dispatch.Registry, tool_name: []const u8) ?StartPreflight {
        if (tooling_presentation.isProviderSearchAlias(tool_name)) {
            return .{ .eligible = .{
                .action_label = "Searching",
                .activity_kind = .read,
            } };
        }
        const spec = registry.lookup(tool_name) orelse return null;
        if (spec.executor_kind == .terminal) return .ineligible;
        return switch (spec.activity_kind) {
            .ask, .write, .edit => .ineligible,
            else => .{ .eligible = .{
                .action_label = spec.action_label,
                .activity_kind = spec.activity_kind,
            } },
        };
    }

    pub fn publish(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        turn_id: u64,
        tool_id: []const u8,
        tool_name: []const u8,
        activity_kind: types.ToolActivityKind,
        action_label: []const u8,
        label_value: ?[]const u8,
        arguments_json: ?[]const u8,
    ) !void {
        if (tool_id.len == 0) {
            otel.log(
                .warn,
                "ui_activity",
                .{ .turn_id = turn_id },
                "suppressed provisional lifecycle with missing identity turn_id={d}",
                .{turn_id},
            );
            return;
        }

        var buf: [512]u8 = undefined;
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena(scratch);
        const is_skill = std.mem.eql(u8, tool_name, "skill");
        var observed_label = if (is_skill) null else label_value;
        var observed_kind = activity_kind;
        const resource_label: ?[]const u8 = if (is_skill) resource: {
            const json = arguments_json orelse break :resource null;
            const args = tool_args.parseToolArgsObject(scratch.allocator(), json) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => break :resource null,
            };
            const spec = hooks.tool_registry.lookup(tool_name) orelse break :resource null;
            const presentation = tool_dispatch.presentationForArgs(spec.*, args);
            if (presentation.label_arg_kind != .resource) break :resource null;
            const value = tool_dispatch.presentationLabelValue(presentation, args) orelse break :resource null;
            const encoded = try text_utils.encodeTerminalSafe(scratch.allocator(), value, buf.len);
            if (encoded.truncated) break :resource null;
            const formatted = formatProvisionalProgressLabel(&buf, tooling_presentation.staticLabel(hooks.locale, presentation.action_label), encoded.bytes) catch break :resource null;
            observed_label = value;
            observed_kind = presentation.activity_kind;
            break :resource formatted;
        } else null;
        // A stream may report a start again once its arguments are complete;
        // a repeat that resolves no label changes nothing that was shown.
        if (resource_label == null and observed_label == null and self.has(tool_id)) return;
        const label = resource_label orelse try formatProvisionalProgressLabel(&buf, tooling_presentation.staticLabel(hooks.locale, action_label), observed_label);
        const recorded = try self.recordTracked(
            alloc,
            tool_id,
            tool_name,
            observed_label,
        );
        hooks.push_tool_lifecycle(hooks.ctx, .{
            .provisional = .{
                .id = .{ .turn_id = turn_id, .call_id = tool_id },
                .presentation_group_id = self.presentation_group_id,
                .tool_name = tool_name,
                .activity_kind = observed_kind,
            },
        }) catch |err| {
            if (recorded) self.forget(alloc, tool_id);
            return err;
        };
        hooks.push_tool_lifecycle(hooks.ctx, .{
            .progress = .{
                .id = .{ .turn_id = turn_id, .call_id = tool_id },
                .text = label,
            },
        }) catch {};
    }

    fn finishMalformedToolArguments(
        self: *const ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
    ) !void {
        const call_id = self.visibleId(call) orelse return;
        const summary = try allocMessage(
            arena,
            hooks.locale,
            .runtime_failed_detail,
            .{ fallbackToolDisplay(hooks.locale, hooks.tool_registry, call.name), if (call.argument_integrity == .non_object_json) messages.text(hooks.locale, .runtime_non_object_arguments) else messages.text(hooks.locale, .runtime_invalid_json_arguments) },
        );
        try hooks.push_tool_lifecycle(hooks.ctx, .{
            .terminal = .{
                .id = .{ .turn_id = turn_id, .call_id = call_id },
                .outcome = .{ .kind = .failed, .summary = summary },
            },
        });
    }

    pub fn finishMalformedProviderToolArguments(
        self: *const ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        arena: Allocator,
        turn_id: u64,
        calls: []const ToolCall,
    ) !void {
        for (calls) |call| {
            if (call.provenance != .provider_executed or call.argument_integrity != .malformed_json) continue;
            try self.finishMalformedToolArguments(hooks, arena, turn_id, call);
        }
    }

    pub fn finishRejectedCompletions(
        self: *const ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        arena: Allocator,
        turn_id: u64,
        calls: []const ToolCall,
        advertised_dynamic_tool_names: []const []const u8,
    ) !void {
        for (calls) |call| {
            if (!self.has(call.id)) continue;
            try finishDeniedToolStatus(
                hooks,
                arena,
                turn_id,
                call,
                true,
                null,
                "Failed",
                advertised_dynamic_tool_names,
            );
        }
    }

    /// Settles one admitted call against its tracked final or provisional id.
    /// The tracked id is consumed only after terminal publication succeeds.
    pub fn settleAdmittedCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        label: []const u8,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        return self.finishDeniedCall(
            hooks,
            alloc,
            arena,
            turn_id,
            call,
            false,
            null,
            label,
            advertised_dynamic_tool_names,
        );
    }

    pub fn settleDeferredCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        const recorded_terminal = try self.recordTerminal(alloc, call.id);
        if (!recorded_terminal) return false;
        errdefer self.forgetTerminal(alloc, call.id);
        const target = try self.ensureTerminalTarget(
            hooks,
            arena,
            turn_id,
            call,
            false,
            null,
            advertised_dynamic_tool_names,
        ) orelse {
            self.forgetTerminal(alloc, call.id);
            return false;
        };
        try finishDeferredToolStatus(
            hooks,
            arena,
            turn_id,
            target.call,
            advertised_dynamic_tool_names,
        );
        if (target.tracked_id) |tracked_id| self.forget(alloc, tracked_id);
        return true;
    }

    pub fn finishDeniedCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        authoritative_started: bool,
        display_target: ?[]const u8,
        label: []const u8,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        const recorded_terminal = try self.recordTerminal(alloc, call.id);
        if (!recorded_terminal) return false;
        errdefer self.forgetTerminal(alloc, call.id);
        const target = try self.ensureTerminalTarget(
            hooks,
            arena,
            turn_id,
            call,
            authoritative_started,
            display_target,
            advertised_dynamic_tool_names,
        ) orelse {
            self.forgetTerminal(alloc, call.id);
            return false;
        };
        try finishDeniedToolStatus(
            hooks,
            arena,
            turn_id,
            target.call,
            true,
            display_target,
            label,
            advertised_dynamic_tool_names,
        );
        if (target.tracked_id) |tracked_id| self.forget(alloc, tracked_id);
        return true;
    }

    pub fn finishExecutedCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        authoritative_started: bool,
        display_target: ?[]const u8,
        result: ToolExecutionResult,
        safe_result: []const u8,
        result_memory: types.ToolResultMemory,
        diff_entry: ?DiffEntryPayload,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        const recorded_terminal = try self.recordTerminal(alloc, call.id);
        if (!recorded_terminal) return false;
        errdefer self.forgetTerminal(alloc, call.id);
        const target = try self.ensureTerminalTarget(
            hooks,
            arena,
            turn_id,
            call,
            authoritative_started,
            display_target,
            advertised_dynamic_tool_names,
        ) orelse {
            self.forgetTerminal(alloc, call.id);
            return false;
        };
        try finishExecutedToolStatus(
            hooks,
            arena,
            turn_id,
            target.call,
            true,
            display_target,
            result,
            safe_result,
            result_memory,
            diff_entry,
            advertised_dynamic_tool_names,
        );
        if (target.tracked_id) |tracked_id| self.forget(alloc, tracked_id);
        return true;
    }

    pub fn finishCancelledCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        authoritative_started: bool,
        display_target: ?[]const u8,
        result: ToolExecutionResult,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        const recorded_terminal = try self.recordTerminal(alloc, call.id);
        if (!recorded_terminal) return false;
        errdefer self.forgetTerminal(alloc, call.id);
        const target = try self.ensureTerminalTarget(
            hooks,
            arena,
            turn_id,
            call,
            authoritative_started,
            display_target,
            advertised_dynamic_tool_names,
        ) orelse {
            self.forgetTerminal(alloc, call.id);
            return false;
        };
        try finishCancelledToolStatus(
            hooks,
            arena,
            turn_id,
            target.call,
            true,
            display_target,
            result,
            advertised_dynamic_tool_names,
        );
        if (target.tracked_id) |tracked_id| self.forget(alloc, tracked_id);
        return true;
    }

    pub fn finishTrackedCancelled(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
    ) !void {
        while (self.tracked.items.len > 0) {
            const status = &self.tracked.items[self.tracked.items.len - 1];
            const recorded_terminal = try self.recordTerminal(alloc, status.id);
            if (!recorded_terminal) {
                self.forget(alloc, status.id);
                continue;
            }
            errdefer self.forgetTerminal(alloc, status.id);
            const detail = status.label_value orelse
                fallbackToolDisplay(hooks.locale, hooks.tool_registry, status.tool_name);
            const encoded = try text_utils.encodeTerminalSafe(
                arena,
                detail,
                diff.max_encoded_label_bytes,
            );
            const summary = try allocMessage(arena, hooks.locale, .runtime_cancelled_target, .{encoded.bytes});
            try hooks.push_tool_lifecycle(hooks.ctx, .{ .terminal = .{
                .id = .{ .turn_id = turn_id, .call_id = status.id },
                .outcome = .{ .kind = .cancelled, .summary = summary },
            } });
            self.forget(alloc, status.id);
        }
    }

    /// Settles provisional starts from an interrupted, proven-unexecuted
    /// stream unless the recovered completion retained their identity.
    pub fn finishUnmatchedRecoveryStarts(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        recovered_calls: []const ToolCall,
    ) !void {
        var index = self.tracked.items.len;
        while (index > 0) {
            index -= 1;
            const status = &self.tracked.items[index];
            if (trackedStatusMatchesCalls(status.*, recovered_calls)) continue;
            if (streamStartMayHaveExecutedAtProvider(
                hooks.tool_registry,
                status.tool_name,
            )) continue;
            const recorded_terminal = try self.recordTerminal(alloc, status.id);
            if (!recorded_terminal) {
                self.forget(alloc, status.id);
                continue;
            }
            errdefer self.forgetTerminal(alloc, status.id);
            const detail = status.label_value orelse
                fallbackToolDisplay(hooks.locale, hooks.tool_registry, status.tool_name);
            const encoded = try text_utils.encodeTerminalSafe(
                arena,
                detail,
                diff.max_encoded_label_bytes,
            );
            const summary = try allocMessage(
                arena,
                hooks.locale,
                .runtime_recovery_interrupted,
                .{encoded.bytes},
            );
            try hooks.push_tool_lifecycle(hooks.ctx, .{ .terminal = .{
                .id = .{ .turn_id = turn_id, .call_id = status.id },
                .outcome = .{ .kind = .failed, .summary = summary },
                .presentation = .{ .interrupted_before_execution = true },
            } });
            self.forget(alloc, status.id);
        }
    }

    pub fn visibleId(self: *const ProvisionalToolStatuses, call: ToolCall) ?[]const u8 {
        if (self.has(call.id)) return call.id;
        if (call.provisional_id) |provisional_id| {
            if (self.has(provisional_id)) return provisional_id;
        }
        return null;
    }

    fn record(self: *ProvisionalToolStatuses, alloc: Allocator, id: []const u8) !bool {
        return self.recordTracked(alloc, id, "", null);
    }

    fn recordTracked(
        self: *ProvisionalToolStatuses,
        alloc: Allocator,
        id: []const u8,
        tool_name: []const u8,
        label_value: ?[]const u8,
    ) !bool {
        if (self.findTracked(id)) |index| {
            const status = &self.tracked.items[index];
            if (label_value) |value| {
                const owned_value = try mem_utils.dupe(alloc, value);
                if (status.label_value) |prior| mem_utils.free(alloc, prior);
                status.label_value = owned_value;
            }
            return false;
        }
        const owned_id = try mem_utils.dupe(alloc, id);
        errdefer mem_utils.free(alloc, owned_id);
        const owned_tool_name = try mem_utils.dupe(alloc, tool_name);
        errdefer mem_utils.free(alloc, owned_tool_name);
        const owned_label_value = if (label_value) |value| try mem_utils.dupe(alloc, value) else null;
        errdefer if (owned_label_value) |value| mem_utils.free(alloc, value);
        try self.tracked.append(alloc, .{
            .id = owned_id,
            .tool_name = owned_tool_name,
            .label_value = owned_label_value,
        });
        return true;
    }

    fn has(self: *const ProvisionalToolStatuses, id: []const u8) bool {
        return self.findTracked(id) != null;
    }

    fn findTracked(self: *const ProvisionalToolStatuses, id: []const u8) ?usize {
        for (self.tracked.items, 0..) |status, i| {
            if (std.mem.eql(u8, status.id, id)) return i;
        }
        return null;
    }

    fn trackedStatusMatchesCalls(
        status: TrackedStatus,
        calls: []const ToolCall,
    ) bool {
        for (calls) |call| {
            if (std.mem.eql(u8, status.id, call.id)) return true;
            if (call.provisional_id) |provisional_id| {
                if (std.mem.eql(u8, status.id, provisional_id)) return true;
            }
        }
        return false;
    }

    fn recordTerminal(self: *ProvisionalToolStatuses, alloc: Allocator, id: []const u8) !bool {
        if (id.len == 0 or self.hasTerminal(id)) return false;
        const owned_id = try mem_utils.dupe(alloc, id);
        errdefer mem_utils.free(alloc, owned_id);
        try self.terminal_ids.append(alloc, owned_id);
        return true;
    }

    fn hasTerminal(self: *const ProvisionalToolStatuses, id: []const u8) bool {
        for (self.terminal_ids.items) |existing| {
            if (std.mem.eql(u8, existing, id)) return true;
        }
        return false;
    }

    const TerminalTarget = struct {
        call: ToolCall,
        tracked_id: ?[]const u8,
    };

    fn terminalTarget(
        self: *const ProvisionalToolStatuses,
        call: ToolCall,
        authoritative_started: bool,
    ) ?TerminalTarget {
        const visible_id = self.visibleId(call);
        if (authoritative_started) {
            return .{ .call = call, .tracked_id = visible_id };
        }
        const provisional_id = visible_id orelse return null;
        var visible_call = call;
        visible_call.id = provisional_id;
        return .{ .call = visible_call, .tracked_id = provisional_id };
    }

    fn ensureTerminalTarget(
        self: *const ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        authoritative_started: bool,
        display_target: ?[]const u8,
        advertised_dynamic_tool_names: []const []const u8,
    ) !?TerminalTarget {
        if (self.terminalTarget(call, authoritative_started)) |target| return target;
        const started = try startToolVisibleLifecycle(
            hooks,
            arena,
            .{ .turn_id = turn_id, .step_id = self.model_step_id orelse 0 },
            self.presentation_group_id,
            call,
            display_target,
            advertised_dynamic_tool_names,
        );
        if (!started) return null;
        return .{ .call = call, .tracked_id = null };
    }

    fn forget(self: *ProvisionalToolStatuses, alloc: Allocator, id: []const u8) void {
        const index = self.findTracked(id) orelse return;
        self.tracked.items[index].deinit(alloc);
        _ = self.tracked.swapRemove(index);
    }

    fn forgetTerminal(self: *ProvisionalToolStatuses, alloc: Allocator, id: []const u8) void {
        for (self.terminal_ids.items, 0..) |existing, i| {
            if (!std.mem.eql(u8, existing, id)) continue;
            mem_utils.free(alloc, existing);
            _ = self.terminal_ids.swapRemove(i);
            return;
        }
    }
};

pub const ToolPresentationGroupObservation = struct {
    has_visible_tool_calls: bool,
    has_visible_text: bool,
    saw_tool_start: bool,
    saw_visible_text_after_tool_start: bool,
};

pub const ToolPresentationGroupTransition = struct {
    tool_group_id: ?types.ToolPresentationGroupId,
    active_group_id: ?types.ToolPresentationGroupId,
};

pub fn presentationGroupForStep(
    active_group_id: ?types.ToolPresentationGroupId,
    turn_id: u64,
    step_id: u64,
) types.ToolPresentationGroupId {
    if (active_group_id) |group_id| {
        if (group_id.turn_id == turn_id) return group_id;
    }
    return .{ .turn_id = turn_id, .anchor_step_id = step_id };
}

pub fn transitionPresentationGroup(
    active_group_id: ?types.ToolPresentationGroupId,
    tool_group_id: ?types.ToolPresentationGroupId,
    turn_id: u64,
    step_id: u64,
    observation: ToolPresentationGroupObservation,
) ToolPresentationGroupTransition {
    var resolved_tool_group_id = tool_group_id;
    if (observation.has_visible_tool_calls and
        (resolved_tool_group_id == null or
            (!observation.saw_tool_start and observation.has_visible_text)))
    {
        resolved_tool_group_id = .{
            .turn_id = turn_id,
            .anchor_step_id = step_id,
        };
    }

    var next_active_group_id = active_group_id;
    if (observation.has_visible_tool_calls) {
        next_active_group_id = resolved_tool_group_id;
    }
    if (observation.saw_visible_text_after_tool_start or
        (observation.has_visible_text and !observation.has_visible_tool_calls))
    {
        next_active_group_id = null;
    }
    return .{
        .tool_group_id = resolved_tool_group_id,
        .active_group_id = next_active_group_id,
    };
}

pub fn activityKind(registry: tool_dispatch.Registry, tool_name: []const u8) types.ToolActivityKind {
    if (tooling_presentation.isProviderSearchAlias(tool_name)) return .read;
    return tool_dispatch.toolActivityKind(registry, tool_name);
}

pub fn activityKindForCall(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) types.ToolActivityKind {
    if (tooling_presentation.isProviderSearchAlias(call.name)) return .read;
    return tool_dispatch.toolActivityKindForCall(alloc, registry, call);
}

fn formatProvisionalProgressLabel(
    buf: []u8,
    action_label: []const u8,
    label_value: ?[]const u8,
) ![]const u8 {
    if (label_value) |value| {
        return std.fmt.bufPrint(buf, "● {s}\x1b[0m {s}{s}\x1b[0m", .{ action_label, shared_theme.current().tool_stdout_style, value });
    }
    return std.fmt.bufPrint(buf, "● {s}\x1b[0m", .{action_label});
}

pub fn fileMutationDisplayPath(
    arena: Allocator,
    authority: command_admission.ToolExecutionAuthority,
) !?[]const u8 {
    return switch (authority) {
        .file_mutation => |file_authority| if (file_authority.prepared) |prepared|
            prepared.display_path
        else blk: {
            const encoded = try text_utils.encodeTerminalSafe(
                arena,
                file_authority.input.path(),
                diff.max_encoded_label_bytes,
            );
            break :blk encoded.bytes;
        },
        else => null,
    };
}

/// A code request is fully formed, so the ordinary batch owns its canonical
/// promotion and settlement rather than the provider's partial-input tracker.
pub fn provisionCodeCall(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    presentation_group_id: ?types.ToolPresentationGroupId,
    call: ToolCall,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    const display_target = if (hooks.resolve_tool_action_display_target) |resolve|
        try resolve(hooks.ctx, arena, call)
    else
        null;
    const activity_line = if (call.argument_integrity == .valid) try hooks.describe_tool_action(
        hooks.ctx,
        arena,
        call,
        display_target,
        advertised_dynamic_tool_names,
    ) else null;
    try hooks.push_tool_lifecycle(hooks.ctx, .{ .provisional = .{
        .id = .{ .turn_id = turn_id, .call_id = call.id },
        .presentation_group_id = presentation_group_id,
        .tool_name = call.name,
        .activity_kind = activityKindForCall(arena, hooks.tool_registry, call),
    } });
    if (activity_line) |line| {
        try hooks.push_tool_lifecycle(hooks.ctx, .{ .progress = .{
            .id = .{ .turn_id = turn_id, .call_id = call.id },
            .text = line,
        } });
    }
}

pub noinline fn startToolVisibleLifecycle(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    step_ctx: otel.Context,
    presentation_group_id: ?types.ToolPresentationGroupId,
    call: ToolCall,
    display_target: ?[]const u8,
    advertised_dynamic_tool_names: []const []const u8,
) !bool {
    const activity_kind = activityKindForCall(arena, hooks.tool_registry, call);
    if (activity_kind == .ask and call.code_origin == null) return false;
    const redacted_arguments = try text_utils.maskSecrets(arena, call.arguments_json);
    const activity_line = if (call.argument_integrity == .valid) try hooks.describe_tool_action(
        hooks.ctx,
        arena,
        call,
        display_target,
        advertised_dynamic_tool_names,
    ) else null;
    const reflow_target = if (hooks.resolve_tool_action_reflow_target) |resolve| try resolve(hooks.ctx, arena, call) else display_target;
    const presented_target = reflow_target orelse try resolvedSkillTarget(hooks.tool_registry, arena, call);
    try hooks.push_tool_lifecycle(hooks.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = step_ctx.turn_id, .call_id = call.id },
        .presentation_group_id = presentation_group_id,
        .model_step_id = if (step_ctx.step_id != 0) step_ctx.step_id else null,
        .reconciles_provisional_call_id = call.provisional_id,
        .tool_name = call.name,
        .activity_kind = activity_kind,
        .arguments_json = redacted_arguments,
        .presentation = if (presented_target) |target| .{ .display_target = target } else null,
        .place_after_current_transcript = false,
    } });
    if (activity_line) |line| {
        try hooks.push_tool_lifecycle(hooks.ctx, .{ .progress = .{
            .id = .{ .turn_id = step_ctx.turn_id, .call_id = call.id },
            .text = line,
        } });
    }
    return true;
}

/// Lifecycle consumers rebuild the call from its arguments, which never carry
/// the prepared skill identity behind an opaque location.
fn resolvedSkillTarget(registry: tool_dispatch.Registry, arena: Allocator, call: ToolCall) !?[]const u8 {
    if (call.resolved_skill == null) return null;
    const spec = registry.lookup(call.name) orelse return null;
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    return tooling_presentation.resolvedSkillName(call, tool_dispatch.presentationForArgs(spec.*, args));
}

pub fn finishDeniedToolStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    label: []const u8,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    return finishDeniedToolStatusInternal(
        hooks,
        arena,
        turn_id,
        call,
        status_started,
        display_target,
        label,
        advertised_dynamic_tool_names,
        null,
        null,
        null,
    );
}

fn finishDeferredToolStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    const line = try hooks.describe_tool_action_denied(
        hooks.ctx,
        arena,
        call,
        null,
        messages.text(hooks.locale, .runtime_deferred),
        advertised_dynamic_tool_names,
    );
    try hooks.push_tool_lifecycle(hooks.ctx, .{ .terminal = .{
        .id = .{ .turn_id = turn_id, .call_id = call.id },
        .outcome = .{
            .kind = .deferred,
            .summary = line,
        },
    } });
}

fn finishDeniedToolStatusInternal(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    label: []const u8,
    advertised_dynamic_tool_names: []const []const u8,
    safe_result: ?[]const u8,
    result_memory: ?types.ToolResultMemory,
    command_result_json: ?[]const u8,
) !void {
    if (!status_started) return;
    const denied_line = try hooks.describe_tool_action_denied(
        hooks.ctx,
        arena,
        call,
        display_target,
        tooling_presentation.staticLabel(hooks.locale, label),
        advertised_dynamic_tool_names,
    );
    const command_artifact_handle = if (activityKindForCall(arena, hooks.tool_registry, call) == .command)
        try commandArtifactHandle(arena, command_result_json)
    else
        null;
    try hooks.push_tool_lifecycle(hooks.ctx, .{
        .terminal = .{
            .id = .{ .turn_id = turn_id, .call_id = call.id },
            .outcome = .{
                .kind = if (std.mem.eql(u8, label, "Cancelled"))
                    .cancelled
                else if (std.mem.eql(u8, label, "Failed"))
                    .failed
                else
                    .denied,
                .summary = denied_line,
            },
            .result = safe_result,
            .result_memory = result_memory,
            .command_artifact_handle = command_artifact_handle,
        },
    });
}

pub fn finishCancelledToolStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    result: ToolExecutionResult,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    if (!status_started) return;
    const label = if (try isShellWaitCall(arena, call))
        messages.text(hooks.locale, .runtime_stopped_waiting)
    else
        messages.text(hooks.locale, .cancelled_label);
    const line = try hooks.describe_tool_action_denied(
        hooks.ctx,
        arena,
        call,
        display_target,
        label,
        advertised_dynamic_tool_names,
    );
    const command_activity = activityKindForCall(
        arena,
        hooks.tool_registry,
        call,
    ) == .command;
    const shell_command = command_activity and std.mem.eql(u8, call.name, "shell");
    const command_artifact_handle = if (command_activity and !shell_command)
        commandArtifactHandle(arena, result.command_result_json) catch |err| blk: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            otel.log(.warn, "tool", .{}, "cancelled command artifact handle omitted err={s}", .{@errorName(err)});
            break :blk null;
        }
    else
        null;
    try hooks.push_tool_lifecycle(hooks.ctx, .{ .terminal = .{
        .id = .{ .turn_id = turn_id, .call_id = call.id },
        .outcome = .{
            .kind = .cancelled,
            .summary = line,
        },
        .result_memory = result.tool_result_memory,
        .command_artifact_handle = command_artifact_handle,
    } });
}

fn isShellWaitCall(arena: Allocator, call: ToolCall) Allocator.Error!bool {
    if (!std.mem.eql(u8, call.name, "shell")) return false;
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        arena,
        call.arguments_json,
        .{},
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    defer parsed.deinit();
    const outer = switch (parsed.value) {
        .object => |object| object,
        else => return false,
    };
    const object = if (outer.get("request")) |request| switch (request) {
        .object => |value| value,
        else => return false,
    } else outer;
    const action = switch (object.get("action") orelse return false) {
        .string => |value| value,
        else => return false,
    };
    return std.mem.eql(u8, action, "wait");
}

/// Settles a subagent row: state glyph, name, task, metadata or reason, and
/// the answer preview. The full model-facing result stays in the detail.
fn finishSubagentStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    result: ToolExecutionResult,
    safe_result: []const u8,
    result_memory: types.ToolResultMemory,
) !bool {
    const line = try tooling_presentation.subagentTerminalRow(
        arena,
        hooks.locale,
        call,
        result.model_output,
        result.status == .success,
        0,
    ) orelse return false;
    const outcome = try tooling_presentation.subagentOutcome(arena, hooks.locale, result.model_output, result.status == .success);
    try hooks.push_tool_lifecycle(hooks.ctx, .{ .terminal = .{
        .id = .{ .turn_id = turn_id, .call_id = call.id },
        .outcome = .{
            .kind = switch (outcome.state) {
                .done, .running => .completed,
                .failed => .failed,
                .cancelled => .cancelled,
            },
            .summary = line,
        },
        .result = safe_result,
        .result_memory = result_memory,
        .subagent_result = if (outcome.state == .running) .pending else .settled,
    } });
    return true;
}

/// Localizes generated human rows, never model output, result memory, or tool JSON.
/// Canonical no-op results and third-party diagnostics remain verbatim when quoted.
pub fn finishExecutedToolStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    result: ToolExecutionResult,
    safe_result: []const u8,
    result_memory: types.ToolResultMemory,
    diff_entry: ?DiffEntryPayload,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    if (!status_started) return;
    if (std.mem.eql(u8, call.name, "subagent") and
        try finishSubagentStatus(hooks, arena, turn_id, call, result, safe_result, result_memory)) return;
    const activity_kind = activityKindForCall(arena, hooks.tool_registry, call);
    const terminal_action_decision = if (std.mem.eql(u8, call.name, "shell"))
        try terminalActionOutcomeDecision(arena, hooks.locale, result_memory.terminal_action_presentation)
    else
        null;
    // Cancellation owns the action outcome; an unwind exit or signal stays
    // in result memory as process evidence, not a replacement failure.
    const outcome_decision = if (terminal_action_decision != null and terminal_action_decision.?.outcome == .cancelled)
        terminal_action_decision
    else if (activity_kind == .command)
        try commandOutcomeDecision(arena, hooks.locale, result_memory.command_process_presentation) orelse terminal_action_decision
    else
        terminal_action_decision;
    const base_line = if (try tooling_presentation.subagentStatusLine(arena, hooks.locale, call, result.model_output)) |line|
        line
    else if (outcome_decision) |decision| blk: {
        const base = try hooks.describe_tool_action_denied(
            hooks.ctx,
            arena,
            call,
            display_target,
            decision.label,
            advertised_dynamic_tool_names,
        );
        break :blk if (decision.detail) |detail|
            try std.fmt.allocPrint(arena, "{s}: {s}", .{ base, detail })
        else
            base;
    } else switch (result.status) {
        .success => if (file_mutation_contract.resultIsNoop(call.name, result.model_output))
            result.model_output
        else
            try hooks.describe_tool_action_completed(
                hooks.ctx,
                arena,
                call,
                display_target,
                advertised_dynamic_tool_names,
            ),
        .failure => blk: {
            const base = try hooks.describe_tool_action_denied(
                hooks.ctx,
                arena,
                call,
                display_target,
                try tooling_presentation.subagentFailureLabel(arena, hooks.locale, call, safe_result),
                advertised_dynamic_tool_names,
            );
            if (std.mem.eql(u8, call.name, "shell")) {
                if (try tool_result_errors.inspectTerminalActionFieldCorrection(
                    arena,
                    safe_result,
                )) |correction| {
                    break :blk try allocMessage(
                        arena,
                        hooks.locale,
                        .runtime_invalid_fields,
                        .{
                            base,
                            correction.invalid_field_count,
                            if (hooks.locale != .en or correction.invalid_field_count == 1) "" else "s",
                        },
                    );
                }
            }
            const detail = (try failureStatusDetail(
                arena,
                hooks.locale,
                call,
                result,
                safe_result,
                advertised_dynamic_tool_names,
            )) orelse break :blk base;
            if (detail.len == 0) break :blk base;
            break :blk try std.fmt.allocPrint(arena, "{s}: {s}", .{ base, detail });
        },
    };
    const summary_line = if (result.web_fetch_completion) |completion|
        try formatWebFetchCompletion(arena, hooks.locale, base_line, completion)
    else if (result.web_search_completion) |completion|
        try formatWebSearchCompletion(arena, hooks.locale, base_line, completion)
    else
        base_line;
    const line = if (diff_entry) |payload| blk: {
        break :blk try formatToolStatusWithStats(arena, summary_line, payload.additions, payload.deletions, hooks.diff_marker_styles);
    } else summary_line;
    const shell_command = activity_kind == .command and
        std.mem.eql(u8, call.name, "shell");
    const presentation_result = try presentedToolResult(
        arena,
        call,
        activity_kind,
        if (shell_command) result.model_output else safe_result,
    );
    var presentation_memory = result_memory;
    if (shell_command) {
        presentation_memory.output_handle = null;
        presentation_memory.preview = presentation_result;
    }
    const command_artifact_handle = if (activity_kind == .command and
        !shell_command)
        try commandArtifactHandle(arena, result.command_result_json)
    else
        null;
    try hooks.push_tool_lifecycle(hooks.ctx, .{
        .terminal = .{
            .id = .{ .turn_id = turn_id, .call_id = call.id },
            .outcome = .{
                .kind = if (outcome_decision) |decision|
                    decision.outcome
                else if (result.status == .success)
                    .completed
                else
                    .failed,
                .summary = line,
            },
            .result = presentation_result,
            .result_memory = presentation_memory,
            .command_artifact_handle = command_artifact_handle,
            .subagent_result = try tooling_presentation.subagentResultKind(arena, call, result.model_output),
            .command_exit_code = try commandExitCode(arena, result.command_result_json),
        },
    });
}

fn presentedToolResult(
    arena: Allocator,
    call: ToolCall,
    activity_kind: types.ToolActivityKind,
    safe_result: []const u8,
) Allocator.Error![]const u8 {
    if (activity_kind != .command or !std.mem.eql(u8, call.name, "shell")) {
        return safe_result;
    }
    return try managed_execution.modelOutputDelta(arena, safe_result) orelse
        safe_result;
}

test "shell command presentation projects output delta without changing other results" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shell_call = ToolCall{
        .id = "shell-result",
        .name = "shell",
        .arguments_json = "{}",
    };
    try std.testing.expectEqualStrings(
        "visible output\n",
        try presentedToolResult(
            arena,
            shell_call,
            .command,
            "{\"output_delta\":\"visible output\\n\",\"exit_code\":0}",
        ),
    );
    try std.testing.expectEqualStrings(
        "visible xml output\n",
        try presentedToolResult(
            arena,
            shell_call,
            .command,
            "<shell exit_code=\"0\">\nvisible xml output\n</shell>",
        ),
    );
    try std.testing.expectEqualStrings(
        "",
        try presentedToolResult(
            arena,
            shell_call,
            .command,
            "<shell exit_code=\"0\" cmd=\"true\">\n(no output)\n</shell>",
        ),
    );
    const malformed = "not-json";
    try std.testing.expectEqualStrings(
        malformed,
        try presentedToolResult(arena, shell_call, .command, malformed),
    );
    const read_call = ToolCall{
        .id = "read-result",
        .name = "read_file",
        .arguments_json = "{}",
    };
    try std.testing.expectEqualStrings(
        "unchanged",
        try presentedToolResult(arena, read_call, .read, "unchanged"),
    );
}

pub const ToolOutcomeDecision = struct {
    outcome: types.ToolOutcomeKind,
    label: []const u8,
    detail: ?[]const u8 = null,
};

pub fn commandOutcomeDecision(
    arena: Allocator,
    locale: i18n.Locale,
    presentation: ?types.CommandProcessPresentation,
) !?ToolOutcomeDecision {
    const value = types.CommandProcessPresentation.displayed(presentation) orelse return null;
    return switch (value) {
        .exit_code => |code| .{
            .outcome = .failed,
            .label = try allocMessage(arena, locale, .runtime_exited, .{code}),
        },
        .signal => |signal| .{
            .outcome = .failed,
            .label = try allocMessage(arena, locale, .runtime_signaled, .{signal}),
        },
        .timed_out => .{ .outcome = .failed, .label = messages.text(locale, .runtime_timed_out) },
        .output_capture_failed => .{
            .outcome = .failed,
            .label = messages.text(locale, .runtime_output_capture_failed),
        },
    };
}

test "evidence command outcome omits observed zero without changing failure labels" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(try commandOutcomeDecision(arena, .en, null) == null);
    try std.testing.expect(try commandOutcomeDecision(arena, .en, .{ .exit_code = 0 }) == null);
    const cases = [_]struct { value: types.CommandProcessPresentation, label: []const u8 }{
        .{ .value = .{ .exit_code = -1 }, .label = "Exited -1" },
        .{ .value = .{ .exit_code = 7 }, .label = "Exited 7" },
        .{ .value = .{ .signal = 9 }, .label = "Signaled 9" },
        .{ .value = .timed_out, .label = "Timed out" },
        .{ .value = .output_capture_failed, .label = "Output capture failed" },
    };
    for (cases) |case| {
        const decision = (try commandOutcomeDecision(arena, .en, case.value)).?;
        try std.testing.expectEqual(types.ToolOutcomeKind.failed, decision.outcome);
        try std.testing.expectEqualStrings(case.label, decision.label);
        try std.testing.expect(decision.detail == null);
    }
}

test "evidence observed zero retains raw metadata without changing shell status labels" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    for ([_]bool{ false, true }) |failed| {
        for ([_]?types.CommandProcessPresentation{ null, .{ .exit_code = 0 } }) |raw| {
            try finishExecutedToolStatus(
                &hooks,
                arena_state.allocator(),
                1,
                .{ .id = "zero-exit", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"printf done\"}" },
                true,
                null,
                .{
                    .status = if (failed) .failure else .success,
                    .model_output = "{\"output_delta\":\"done\",\"exit_code\":0}",
                },
                "done",
                .{ .output_bytes = 4, .stored_output_bytes = 4, .command_process_presentation = raw },
                null,
                &.{},
            );
        }
        const baseline = capture.events.items[capture.events.items.len - 2].terminal;
        const observed = capture.events.items[capture.events.items.len - 1].terminal;
        try std.testing.expectEqual(
            @as(types.ToolOutcomeKind, if (failed) .failed else .completed),
            observed.outcome.kind,
        );
        try std.testing.expectEqualStrings(baseline.outcome.summary, observed.outcome.summary);
        try std.testing.expectEqual(
            types.CommandProcessPresentation{ .exit_code = 0 },
            observed.result_memory.?.command_process_presentation.?,
        );
    }
}

test "shell cancellation takes precedence over unwind exit and signal" {
    const CommandAction = struct {
        fn denied(_: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
            const action = try tooling_presentation.formatPlainAction(arena, .{
                .tool_registry = test_tool_registry,
                .call = call,
                .display_target = display_target,
            });
            return std.fmt.allocPrint(arena, "{s}: {s}", .{ label, action });
        }
    };
    const cases = [_]struct {
        process: types.CommandProcessPresentation,
        terminal: ?types.TerminalActionPresentation,
        outcome: types.ToolOutcomeKind = .cancelled,
        label: []const u8 = "Cancelled",
    }{
        .{ .process = .{ .exit_code = 130 }, .terminal = .{ .returned = .cancelled } },
        .{ .process = .{ .exit_code = 130 }, .terminal = .{ .failed = .cancelled } },
        .{ .process = .{ .signal = 15 }, .terminal = .{ .returned = .cancelled } },
        .{ .process = .{ .signal = 15 }, .terminal = .{ .failed = .cancelled } },
        .{ .process = .{ .exit_code = 130 }, .terminal = .{ .returned = .{ .exited = 130 } }, .outcome = .failed, .label = "Exited 130" },
        .{ .process = .{ .exit_code = 130 }, .terminal = null, .outcome = .failed, .label = "Exited 130" },
    };
    const command = "./hold-workspace-cancel.sh";
    const call: ToolCall = .{
        .id = "workspace-cancel-hold",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"./hold-workspace-cancel.sh\"}",
    };
    const output = "{\"output_delta\":\"command tail\\n\",\"exit_code\":130}";
    const alloc = std.testing.allocator;
    for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        var hooks = capture.hooks();
        hooks.describe_tool_action_denied = CommandAction.denied;
        try finishExecutedToolStatus(
            &hooks,
            arena_state.allocator(),
            7,
            call,
            true,
            command,
            .{ .status = .failure, .model_output = output },
            "command tail\n",
            .{
                .output_bytes = 13,
                .stored_output_bytes = 13,
                .command_process_presentation = case.process,
                .terminal_action_presentation = case.terminal,
            },
            null,
            &.{},
        );

        try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
        const terminal = capture.events.items[0].terminal;
        try std.testing.expectEqual(@as(u64, 7), terminal.id.turn_id);
        try std.testing.expectEqualStrings(call.id, terminal.id.call_id);
        try std.testing.expectEqual(case.outcome, terminal.outcome.kind);
        try std.testing.expectEqualStrings(
            try std.fmt.allocPrint(arena_state.allocator(), "{s}: Running {s}", .{ case.label, command }),
            terminal.outcome.summary,
        );
        try std.testing.expectEqualStrings("command tail\n", terminal.result.?);
        try std.testing.expectEqualDeep(case.process, terminal.result_memory.?.command_process_presentation.?);
        try std.testing.expectEqualDeep(case.terminal, terminal.result_memory.?.terminal_action_presentation);
    }
}

test "registered shell cancellation retains managed exit evidence and cancelled presentation" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag == .wasi or @import("builtin").os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const test_env = @import("../../shared/test_env.zig");
    const shell_resolver = @import("../../terminal/shell_resolver.zig");
    const command_contract = @import("../../execution/command_contract.zig");
    const Producer = struct {
        cancel: std.atomic.Value(bool) = .init(false),
        cancel_on_output: bool,

        fn output(raw: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, chunk: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            // Output follows trap installation (the runner forwards whole
            // lines); the shell stays alive until managed execution observes
            // this cancellation and signals it.
            if (self.cancel_on_output and chunk.len != 0) self.cancel.store(true, .seq_cst);
        }

        fn denied(_: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
            const action = try tooling_presentation.formatPlainAction(arena, .{
                .tool_registry = test_tool_registry,
                .call = call,
                .display_target = display_target,
            });
            return std.fmt.allocPrint(arena, "{s}: {s}", .{ label, action });
        }
    };
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    for ([_]struct { cancel: bool, exit_code: i32 }{
        .{ .cancel = true, .exit_code = 130 },
        .{ .cancel = true, .exit_code = 0 },
        .{ .cancel = false, .exit_code = 130 },
    }) |case| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var runtime = managed_execution.Runtime.init(alloc);
        defer runtime.deinit();
        var producer = Producer{ .cancel_on_output = case.cancel };
        const command = if (case.cancel)
            try std.fmt.allocPrint(arena, "trap 'exit {d}' TERM; printf 'cancellation-ready\\n'; while :; do :; done", .{case.exit_code})
        else
            try std.fmt.allocPrint(arena, "printf natural-exit; exit {d}", .{case.exit_code});
        var login_shell_buffer: [4096]u8 = undefined;
        const environment = try shell_resolver.environment(arena, shell_resolver.configuredLoginShellInto(&login_shell_buffer), .clean);
        const authority = command_admission.CommandExecutionAuthority{ .shell_allowed = .{
            .fingerprint = .init(.{
                .command = command,
                .resolved_cwd = lease_home.root,
                .target_os = @import("builtin").os.tag,
                .environment = environment,
            }),
            .source = .yolo,
        } };
        const call: ToolCall = .{
            .id = "managed-cancellation",
            .name = "shell",
            .arguments_json = try std.json.Stringify.valueAlloc(arena, .{
                .action = "run",
                .command = command,
                .profile = "clean",
                .yield_time_ms = 30_000,
            }, .{}),
        };
        var status_detail: ?[]u8 = null;
        // Authorized dispatch reports memory and the command result only
        // through the context sinks, never on its returned body.
        var result_memory: ?types.ToolResultMemory = null;
        var command_result_json: ?[]const u8 = null;
        const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(.{
            .allocator = arena,
            .workspace_root = lease_home.root,
            .tool_call_id = call.id,
            .managed_executions = &runtime,
            .execution_authority = .{ .run_command = authority },
            .cancel_flag = &producer.cancel,
            .max_command_output_bytes = 4096,
            .output_chunk_ctx = &producer,
            .on_output_chunk = Producer.output,
            .tool_result_memory_sink = &result_memory,
            .command_result_json_sink = &command_result_json,
        }, test_tool_registry, call, &status_detail);
        try std.testing.expectEqual(tool_dispatch.DispatchResult.Status.failure, dispatched.status);
        const memory = result_memory orelse return error.TestExpectedResultMemory;
        try std.testing.expectEqual(types.CommandProcessPresentation{ .exit_code = case.exit_code }, memory.command_process_presentation.?);
        if (case.cancel) {
            try std.testing.expectEqualDeep(types.TerminalActionPresentation{ .returned = .cancelled }, memory.terminal_action_presentation.?);
        } else {
            try std.testing.expect(memory.terminal_action_presentation == null);
        }
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        var hooks = capture.hooks();
        hooks.describe_tool_action_denied = Producer.denied;
        try finishExecutedToolStatus(&hooks, arena, 7, call, true, command, .{
            .status = .failure,
            .model_output = dispatched.body,
            .command_result_json = command_result_json,
            .tool_result_memory = memory,
        }, dispatched.body, memory, null, &.{});
        try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
        const terminal = capture.events.items[0].terminal;
        try std.testing.expectEqual(@as(types.ToolOutcomeKind, if (case.cancel) .cancelled else .failed), terminal.outcome.kind);
        try std.testing.expectEqualStrings(
            try std.fmt.allocPrint(arena, "{s}: Running {s}", .{ if (case.cancel) "Cancelled" else "Exited 130", command }),
            terminal.outcome.summary,
        );
        try std.testing.expectEqualStrings(if (case.cancel) "cancellation-ready\n" else "natural-exit\n", terminal.result.?);
        try std.testing.expectEqualDeep(memory.terminal_action_presentation, terminal.result_memory.?.terminal_action_presentation);
        try std.testing.expectEqualDeep(memory.command_process_presentation, terminal.result_memory.?.command_process_presentation);
    }
}

pub fn terminalActionOutcomeDecision(
    arena: Allocator,
    locale: i18n.Locale,
    presentation: ?types.TerminalActionPresentation,
) !?ToolOutcomeDecision {
    const value = presentation orelse return null;
    return switch (value) {
        .returned => |returned| switch (returned) {
            .started => .{ .outcome = .completed, .label = messages.text(locale, .runtime_started) },
            .condition_met => .{ .outcome = .completed, .label = messages.text(locale, .runtime_condition_met) },
            .safety_ceiling => .{ .outcome = .completed, .label = messages.text(locale, .runtime_wait_limit) },
            .cancelled => .{ .outcome = .cancelled, .label = messages.text(locale, .cancelled_label) },
            .exited => |code| .{
                .outcome = if (code == 0) .completed else .failed,
                .label = try allocMessage(arena, locale, .runtime_exited, .{code}),
            },
            .signal => |signal| .{
                .outcome = .failed,
                .label = try allocMessage(arena, locale, .runtime_terminated_signal, .{signal}),
            },
        },
        .failed => |failed| if (failed == .cancelled)
            .{ .outcome = .cancelled, .label = messages.text(locale, .cancelled_label) }
        else
            .{
                .outcome = .failed,
                .label = messages.text(locale, .failed_label),
                // Keep TerminalFailurePresentation.detail() English for protocol/model consumers.
                .detail = switch (failed) {
                    inline else => |failure| messages.text(locale, @field(messages.Msg, "runtime_" ++ @tagName(failure))),
                    .cancelled => unreachable,
                },
            },
    };
}

fn failureStatusDetail(
    arena: Allocator,
    locale: i18n.Locale,
    call: ToolCall,
    result: ToolExecutionResult,
    safe_result: []const u8,
    advertised_dynamic_tool_names: []const []const u8,
) !?[]const u8 {
    switch (call.argument_integrity) {
        .malformed_json => return messages.text(locale, .runtime_invalid_json_arguments),
        .non_object_json => return messages.text(locale, .runtime_non_object_arguments),
        .valid => {},
    }
    if (result.status_detail) |detail| {
        // status_detail can be protocol/model-facing; only our fallback is display copy.
        if (!std.mem.eql(u8, detail, "preflight failed")) return detail;
        const fallback = messages.text(locale, .runtime_preflight_failed);

        if (file_mutation_contract.isToolName(call.name) and
            std.mem.startsWith(u8, safe_result, call.name))
        {
            const failure_prefix = " failed: ";
            const remainder = safe_result[call.name.len..];
            if (std.mem.startsWith(u8, remainder, failure_prefix)) {
                const actionable = remainder[failure_prefix.len..];
                if (actionable.len > 0 and
                    std.mem.findScalar(u8, actionable, '\n') == null and
                    std.mem.findScalar(u8, actionable, '\r') == null)
                {
                    const masked = try text_utils.maskSecrets(arena, actionable);
                    const encoded = try text_utils.encodeTerminalSafeInline(arena, masked, 256);
                    return if (encoded.bytes.len == 0) fallback else encoded.bytes;
                }
            }
        }

        if (safe_result.len == 0) return fallback;
        const masked = try text_utils.maskSecrets(arena, safe_result);
        const encoded = try text_utils.encodeTerminalSafeInline(arena, masked, 256);
        return if (encoded.bytes.len == 0) fallback else encoded.bytes;
    }

    if (safe_result.len == 0 or
        !collections.containsString(advertised_dynamic_tool_names, call.name))
    {
        return null;
    }
    const detail = try mcpFailureEnvelopeText(arena, safe_result) orelse safe_result;
    const masked_detail = try text_utils.maskSecrets(arena, detail);
    const encoded = try text_utils.encodeTerminalSafeInline(arena, masked_detail, 256);
    return if (encoded.bytes.len == 0) null else encoded.bytes;
}

pub fn mcpFailureEnvelopeText(
    arena: Allocator,
    safe_result: []const u8,
) Allocator.Error!?[]const u8 {
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        arena,
        safe_result,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const envelope = switch (parsed.value) {
        .object => |object| object,
        else => return null,
    };
    const payload = envelope.get("result") orelse envelope.get("error") orelse
        return null;
    const payload_object = switch (payload) {
        .object => |object| object,
        else => return null,
    };
    if (payload_object.get("content")) |content| {
        if (content == .array) {
            for (content.array.items) |item| {
                if (item != .object) continue;
                const text = item.object.get("text") orelse continue;
                if (text == .string and text.string.len > 0) {
                    const owned: []const u8 = try mem_utils.dupe(arena, text.string);
                    return owned;
                }
            }
        }
    }
    const message = payload_object.get("message") orelse return null;
    if (message != .string or message.string.len == 0) return null;
    const owned: []const u8 = try mem_utils.dupe(arena, message.string);
    return owned;
}

fn commandArtifactHandle(
    arena: Allocator,
    command_result_json: ?[]const u8,
) !?[]const u8 {
    const json = command_result_json orelse return null;
    var parsed = try std.json.parseFromSlice(std.json.Value, arena, json, .{});
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const kind = switch (object.get("kind") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    if (!std.mem.eql(u8, kind, "command") and
        !std.mem.eql(u8, kind, "foreground")) return null;
    const output_file = switch (object.get("output_file") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    const handle = std.fs.path.basename(output_file);
    if (!std.mem.startsWith(u8, handle, "reirin-command-") or
        !std.mem.endsWith(u8, handle, ".log") or
        std.mem.endsWith(u8, handle, ".stdout.log") or
        std.mem.endsWith(u8, handle, ".stderr.log")) return null;
    const owned: []const u8 = try mem_utils.dupe(arena, handle);
    return owned;
}

/// Exit code of a command that ran to completion: an integer `exit_code`,
/// no signal, no timeout, and a known termination. Unparseable JSON and
/// every other shape are null, never a guess.
fn commandExitCode(arena: Allocator, command_result_json: ?[]const u8) Allocator.Error!?i64 {
    const json = command_result_json orelse return null;
    var parsed = std.json.parseFromSlice(std.json.Value, arena, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const exit_code = switch (object.get("exit_code") orelse return null) {
        .integer => |value| value,
        else => return null,
    };
    if (object.get("signal")) |signal| if (signal != .null) return null;
    if (object.get("timed_out")) |timed_out| switch (timed_out) {
        .bool => |value| if (value) return null,
        else => return null,
    };
    if (object.get("termination_indeterminate")) |indeterminate| switch (indeterminate) {
        .bool => |value| if (value) return null,
        else => return null,
    };
    return exit_code;
}

/// The terminal carries the committed result and its file presentation, so
/// live projection already shows the change summary and diff that finishing
/// the turn would otherwise add from durable history.
pub fn finishCommittedFileStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    preview: diff.FileChangePreview,
    result: []const u8,
    result_memory: types.ToolResultMemory,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    if (!status_started) return;
    const base_line = try hooks.describe_tool_action_completed(
        hooks.ctx,
        arena,
        call,
        display_target,
        advertised_dynamic_tool_names,
    );
    const line = try formatToolStatusWithStats(
        arena,
        base_line,
        preview.additions,
        preview.deletions,
        hooks.diff_marker_styles,
    );
    try hooks.push_tool_lifecycle(hooks.ctx, .{
        .terminal = .{
            .id = .{ .turn_id = turn_id, .call_id = call.id },
            .outcome = .{
                .kind = .completed,
                .summary = line,
            },
            .result = result,
            .result_memory = result_memory,
        },
    });
}

fn formatWebSearchCompletion(arena: Allocator, locale: i18n.Locale, base: []const u8, completion: types.WebSearchCompletion) ![]const u8 {
    return allocMessage(
        arena,
        locale,
        .runtime_web_search_stats,
        .{ base, completion.searches, if (locale != .en or completion.searches == 1) "" else "es", completion.duration_ms },
    );
}

fn formatWebFetchCompletion(arena: Allocator, locale: i18n.Locale, base: []const u8, completion: types.WebFetchCompletion) ![]const u8 {
    const cache = if (completion.cache_hit) messages.text(locale, .runtime_cache_hit) else messages.text(locale, .runtime_fetched);
    const artifact = switch (completion.artifact_state) {
        .none => "",
        .stored => messages.text(locale, .runtime_artifact_stored),
        .unavailable => messages.text(locale, .runtime_artifact_unavailable),
    };
    return allocMessage(
        arena,
        locale,
        .runtime_web_fetch_stats,
        .{ base, completion.url(), completion.bytes, completion.status, completion.duration_ms, cache, artifact },
    );
}

pub fn formatToolStatusWithStats(
    arena: Allocator,
    base: []const u8,
    additions: usize,
    deletions: usize,
    markers: runtime_deps.DiffMarkerStyles,
) ![]const u8 {
    const accent = "\x1b[38;5;252m";
    const dim = "\x1b[38;5;245m";
    const reset = "\x1b[0m";
    // Fall back to the neutral accent when no marker color is supplied.
    const add_style = if (markers.added.len != 0) markers.added else accent;
    const rem_style = if (markers.removed.len != 0) markers.removed else accent;
    if (additions > 0 and deletions > 0) {
        return std.fmt.allocPrint(arena, "{s} {s}+{d}{s} {s}/{s} {s}-{d}{s}", .{ base, add_style, additions, reset, dim, reset, rem_style, deletions, reset });
    } else if (additions > 0) {
        return std.fmt.allocPrint(arena, "{s} {s}+{d}{s}", .{ base, add_style, additions, reset });
    } else if (deletions > 0) {
        return std.fmt.allocPrint(arena, "{s} {s}-{d}{s}", .{ base, rem_style, deletions, reset });
    }
    return base;
}

const test_tools = [_]tool_dispatch.Tool{
    test_builtin_tools.read_file,
    test_builtin_tools.shell,
    test_builtin_tools.skill,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };

const ProvisionalStatusTestCapture = struct {
    alloc: Allocator,
    events: std.ArrayList(types.ToolLifecycleEvent) = .empty,
    fail_provisional: bool = false,
    fail_progress: bool = false,
    fail_terminal: bool = false,
    retain_events: bool = true,

    fn deinit(self: *ProvisionalStatusTestCapture) void {
        const worker_runtime = @import("../worker_runtime.zig");
        for (self.events.items) |event| worker_runtime.freeToolLifecycleEvent(self.alloc, event);
        self.events.deinit(self.alloc);
    }

    fn hooks(self: *ProvisionalStatusTestCapture) AgentRuntimeDeps {
        return .{
            .ctx = self,
            .tool_registry = test_tool_registry,
            .append_runtime_context = noopAppendRuntimeContext,
            .request_tool_permission = noopRequestPermission,
            .describe_tool_action = describeToolAction,
            .describe_tool_action_completed = describeToolAction,
            .describe_tool_action_denied = describeDeniedToolAction,
            .permission_target_for_call = noopPermissionTarget,
            .execute_tool_call = noopExecuteToolCall,
            .publish_committed_file_handoff = runtime_tool_contracts.skipCommittedFileHandoff,
            .propagate_history_turn = noopPropagateHistoryTurn,
            .propagate_grant = noopPropagateGrant,
            .push_event = noopPushEvent,
            .push_text = noopPushText,
            .push_tool_lifecycle = captureToolLifecycle,
            .push_diff_block = noopPushDiffBlock,
            .push_system_notice = noopPushSystemNotice,
            .push_command_output_complete = noopPushCommandOutputComplete,
            .push_http_error = noopPushHttpError,
            .format_tool_execution_error = noopFormatToolExecutionError,
        };
    }

    fn noopAppendRuntimeContext(_: *anyopaque, _: Allocator, _: *std.ArrayList(types.ChatMessage)) !void {}
    fn noopRequestPermission(_: *anyopaque, _: Allocator, _: ToolCall, _: permission_auto_classifier.ReviewTurnContext, _: types.PermissionMode, _: []const types.PermissionGrant, _: ?runtime_tool_contracts.LiveToolAuthority, _: ?runtime_tool_contracts.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        return .{ .decision = .once, .execution_authority = .ordinary };
    }
    fn describeToolAction(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "started {s}", .{call.name});
    }
    fn describeDeniedToolAction(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s} {s}", .{ label, call.name });
    }
    fn noopPermissionTarget(_: *anyopaque, arena: Allocator, _: ToolCall, _: []const []const u8) ![]const u8 {
        return mem_utils.dupe(arena, "");
    }
    fn noopExecuteToolCall(_: *anyopaque, _: runtime_tool_contracts.ToolExecutionRequest) !ToolExecutionResult {
        return .{ .model_output = "" };
    }
    fn noopPropagateHistoryTurn(_: *anyopaque, _: types.HistoryTurn) !void {}
    fn noopPropagateGrant(_: *anyopaque, _: []const u8, _: []const u8) !void {}
    fn noopPushEvent(_: *anyopaque, _: @import("../worker_runtime.zig").WorkerEvent) !void {}
    fn noopPushText(_: *anyopaque, _: runtime_deps.TextEmission) !void {}
    fn noopPushDiffBlock(_: *anyopaque, _: DiffEntryPayload) !void {}
    fn noopPushSystemNotice(_: *anyopaque, _: []const u8) !void {}
    fn noopPushCommandOutputComplete(_: *anyopaque, _: ?types.ToolLifecycleId) !void {}
    fn noopPushHttpError(_: *anyopaque, _: Allocator, _: std.http.Status, _: []const u8, _: ?types.CredentialSource, _: ?[]const u8) !?@import("../../i18n/localized_text.zig").LocalizedText {
        return null;
    }
    fn noopFormatToolExecutionError(_: *anyopaque, arena: Allocator, _: []const u8, err: anyerror) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}", .{@errorName(err)});
    }

    fn captureToolLifecycle(raw: *anyopaque, event: types.ToolLifecycleEvent) !void {
        const self: *ProvisionalStatusTestCapture = @ptrCast(@alignCast(raw));
        switch (event) {
            .provisional => if (self.fail_provisional) return error.TestProvisionalPublicationFailure,
            .progress => if (self.fail_progress) return error.TestProgressPublicationFailure,
            .terminal => if (self.fail_terminal) return error.TestTerminalPublicationFailure,
            else => {},
        }
        if (!self.retain_events) return;

        const worker_runtime = @import("../worker_runtime.zig");
        const owned = try worker_runtime.dupeToolLifecycleEvent(self.alloc, event);
        errdefer worker_runtime.freeToolLifecycleEvent(self.alloc, owned);
        try self.events.append(self.alloc, owned);
    }
};

fn eligibleActionLabel(tool_name: []const u8) []const u8 {
    return switch (ProvisionalToolStatuses.preflight(test_tool_registry, tool_name) orelse unreachable) {
        .eligible => |metadata| metadata.action_label,
        .ineligible => unreachable,
    };
}

test "provisional skill labels select complete resource arguments and ignore opaque hints" {
    const cases = [_]struct {
        arguments_json: ?[]const u8,
        hint: ?[]const u8 = "skill:opaque/location",
        resource: ?[]const u8 = null,
    }{
        .{ .arguments_json = "{\"location\":\"skill:opaque/location\",\"resource\":\"references/types.md\"}", .resource = "references/types.md" },
        .{ .arguments_json = "{\"resource\":\"references/types.md\",\"location\":\"skill:opaque/location\"}", .resource = "references/types.md" },
        .{ .arguments_json = "{\"resource\":\"references/types.md\"}", .hint = null, .resource = "references/types.md" },
        .{ .arguments_json = null },
        .{ .arguments_json = "" },
        .{ .arguments_json = "{\"resource\":\"partial" },
        .{ .arguments_json = "[]" },
        .{ .arguments_json = "null" },
        .{ .arguments_json = "\"references/types.md\"" },
        .{ .arguments_json = "{\"resource\":null}" },
        .{ .arguments_json = "{\"resource\":42}" },
        .{ .arguments_json = "{\"resource\":false}" },
        .{ .arguments_json = "{\"resource\":[]}" },
        .{ .arguments_json = "{\"resource\":{}}" },
        .{ .arguments_json = "{\"resource\":\"\"}" },
        .{ .arguments_json = "{\"resource\":\"SKILL.md\"}" },
        .{ .arguments_json = "{\"resource\":\"SKILL.md\",\"offset\":1}" },
        .{ .arguments_json = "{\"location\":\"skill:opaque/location\"}" },
        .{ .arguments_json = "{\"name\":\"root-skill\"}" },
        .{ .arguments_json = "{}" },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        try statuses.publish(&hooks, alloc, 7, "skill_1", "skill", .read, eligibleActionLabel("skill"), case.hint, case.arguments_json);
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        try std.testing.expectEqual(types.ToolActivityKind.read, capture.events.items[0].provisional.activity_kind);
        try std.testing.expectEqualStrings("skill_1", capture.events.items[1].progress.id.call_id);
        var expected_buf: [512]u8 = undefined;
        const expected = try formatProvisionalProgressLabel(&expected_buf, if (case.resource != null) "Reading skill resource" else "Loading skill", case.resource);
        try std.testing.expectEqualStrings(expected, capture.events.items[1].progress.text);
        if (case.resource) |resource| {
            try std.testing.expectEqualStrings(resource, statuses.tracked.items[0].label_value.?);
        } else {
            try std.testing.expect(statuses.tracked.items[0].label_value == null);
        }
    }
}

test "provisional skill labels decode escaped UTF-8 and encode terminal controls before copying" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    {
        const json = try alloc.dupe(u8, "{\"location\":\"skill:opaque/location\",\"resource\":\"r/\\u00e9\\u4e2d\\\"\\u001b[31m\\n\\r\\t\\u0000\\u0080.md\"}");
        defer alloc.free(json);
        try statuses.publish(&hooks, alloc, 7, "skill_1", "skill", .read, eligibleActionLabel("skill"), "skill:opaque/location", json);
    }
    const expected_progress = try std.fmt.allocPrint(
        alloc,
        "● Reading skill resource\x1b[0m {s}r/é中\"\\x1b[31m\\x0a\\x0d\\x09\\x00\\u{{0080}}.md\x1b[0m",
        .{shared_theme.current().tool_stdout_style},
    );
    defer alloc.free(expected_progress);
    try std.testing.expectEqualStrings(expected_progress, capture.events.items[1].progress.text);
    try std.testing.expectEqualStrings("r/é中\"\x1b[31m\n\r\t\x00\u{0080}.md", statuses.tracked.items[0].label_value.?);
}

test "provisional skill labels fall back when encoded resource exceeds the progress buffer" {
    const alloc = std.testing.allocator;
    const max_detail = 512 - ("● Reading skill resource\x1b[0m \x1b[0m".len + shared_theme.current().tool_stdout_style.len);
    for ([_]usize{ max_detail, max_detail + 1, 512, 513, 4096 }) |len| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        const resource = try alloc.alloc(u8, len);
        defer alloc.free(resource);
        @memset(resource, 'a');
        const json = try std.fmt.allocPrint(alloc, "{{\"resource\":\"{s}\"}}", .{resource});
        defer alloc.free(json);
        try statuses.publish(&hooks, alloc, 7, "skill_1", "skill", .read, eligibleActionLabel("skill"), "skill:opaque/location", json);
        const text = capture.events.items[1].progress.text;
        if (len == max_detail) {
            try std.testing.expectEqual(@as(usize, 512), text.len);
            try std.testing.expectEqualStrings(resource, statuses.tracked.items[0].label_value.?);
        } else {
            try std.testing.expectEqualStrings("● Loading skill\x1b[0m", text);
            try std.testing.expect(statuses.tracked.items[0].label_value == null);
        }
    }
}

test "tracked provisional cancellation retains labels without exposing registered names" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try statuses.publish(&hooks, alloc, 9, "read_1", "read_file", .read, "Reading", null, null);
    try statuses.publish(&hooks, alloc, 9, "read_1", "read_file", .read, "Reading", "src/main.zig", null);
    try statuses.publish(&hooks, alloc, 9, "command_1", "shell", .command, "Running", null, null);
    try statuses.publish(&hooks, alloc, 9, "mcp_1", "mcp_custom", .read, "Running", null, null);
    try statuses.publish(&hooks, alloc, 9, "search_1", "exa_search", .read, "Searching", null, null);
    try statuses.publish(&hooks, alloc, 9, "search_2", "perplexity_search", .read, "Searching", null, null);
    try statuses.publish(&hooks, alloc, 9, "search_3", "exa_search", .read, "Searching", "cmux theme docs", null);
    try statuses.finishTrackedCancelled(&hooks, alloc, arena, 9);

    var terminal_count: usize = 0;
    for (capture.events.items) |event| {
        if (event != .terminal) continue;
        terminal_count += 1;
        try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, event.terminal.outcome.kind);
        const id = event.terminal.id.call_id;
        const target = if (std.mem.eql(u8, id, "read_1"))
            "src/main.zig"
        else if (std.mem.eql(u8, id, "command_1"))
            messages.text(hooks.locale, .tool_call)
        else if (std.mem.eql(u8, id, "mcp_1"))
            "mcp_custom"
        else if (std.mem.eql(u8, id, "search_1") or std.mem.eql(u8, id, "search_2"))
            messages.text(hooks.locale, .runtime_web_search)
        else if (std.mem.eql(u8, id, "search_3"))
            "cmux theme docs"
        else
            return error.TestUnexpectedToolCallId;
        const summary = event.terminal.outcome.summary;
        try std.testing.expect(std.mem.find(u8, summary, target) != null);
        for ([_][]const u8{ "read_file", "shell", "exa_search", "perplexity_search" }) |private_name| {
            try std.testing.expect(std.mem.find(u8, summary, private_name) == null);
        }
    }
    try std.testing.expectEqual(@as(usize, 6), terminal_count);
    try std.testing.expectEqual(@as(usize, 0), statuses.tracked.items.len);

    const event_count = capture.events.items.len;
    try statuses.finishTrackedCancelled(&hooks, alloc, arena, 9);
    try std.testing.expectEqual(event_count, capture.events.items.len);
}

test "provisional lifecycle rolls back a newly tracked id when provisional publication fails" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .fail_provisional = true };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try std.testing.expectError(
        error.TestProvisionalPublicationFailure,
        statuses.publish(&hooks, alloc, 1, "read_1", "read_file", activityKind(hooks.tool_registry, "read_file"), eligibleActionLabel("read_file"), null, null),
    );
    try std.testing.expect(!statuses.has("read_1"));
    try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
}

test "provisional lifecycle keeps a tracked id when progress publication fails" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .fail_progress = true };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try statuses.publish(&hooks, alloc, 1, "read_1", "read_file", activityKind(hooks.tool_registry, "read_file"), eligibleActionLabel("read_file"), null, null);
    try std.testing.expect(statuses.has("read_1"));
    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    try std.testing.expect(capture.events.items[0] == .provisional);
}

test "rejected completion ignores a tracked provisional id when final id is untracked" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    _ = try statuses.record(alloc, "provisional_read");
    const calls = [_]ToolCall{.{
        .id = "final_read",
        .provisional_id = "provisional_read",
        .name = "read_file",
        .arguments_json = "{}",
    }};
    try statuses.finishRejectedCompletions(&hooks, arena, 1, &calls, &.{});

    try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);

    _ = try statuses.record(alloc, "final_read");
    try statuses.finishRejectedCompletions(&hooks, arena, 1, &calls, &.{});
    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    switch (capture.events.items[0]) {
        .terminal => |terminal| try std.testing.expectEqualStrings("final_read", terminal.id.call_id),
        else => return error.TestExpectedEqual,
    }
}

test "admitted provisional settlement consumes visible identity exactly once" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    _ = try statuses.record(alloc, "provisional_read");
    const call = ToolCall{
        .id = "final_read",
        .provisional_id = "provisional_read",
        .name = "read_file",
        .arguments_json = "{}",
    };
    try std.testing.expect(try statuses.settleAdmittedCall(
        &hooks,
        alloc,
        arena,
        7,
        call,
        "Not executed",
        &.{},
    ));
    try std.testing.expect(!try statuses.settleAdmittedCall(
        &hooks,
        alloc,
        arena,
        7,
        call,
        "Not executed",
        &.{},
    ));
    try std.testing.expectEqual(@as(usize, 0), statuses.tracked.items.len);
    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    switch (capture.events.items[0]) {
        .terminal => |terminal| {
            try std.testing.expectEqualStrings("provisional_read", terminal.id.call_id);
            try std.testing.expectEqual(types.ToolOutcomeKind.denied, terminal.outcome.kind);
            try std.testing.expect(std.mem.find(u8, terminal.outcome.summary, "Not executed") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

test "malformed final settlement retains diagnostics and consumes identity once" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |streamed| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        if (streamed) _ = try statuses.record(alloc, "streamed_id");
        const call: ToolCall = .{
            .id = "final_id",
            .name = "shell",
            .arguments_json = "{}",
            .argument_integrity = .malformed_json,
            .provisional_id = if (streamed) "streamed_id" else null,
        };
        const result: ToolExecutionResult = .{ .status = .failure, .model_output = "safe diagnostic" };
        const memory: types.ToolResultMemory = .{ .output_bytes = 15, .stored_output_bytes = 15 };
        capture.fail_terminal = true;
        try std.testing.expectError(error.TestTerminalPublicationFailure, statuses.finishExecutedCall(
            &hooks,
            alloc,
            arena,
            1,
            call,
            false,
            null,
            result,
            result.model_output,
            memory,
            null,
            &.{},
        ));
        try std.testing.expect(!statuses.hasTerminal(call.id));
        if (streamed) try std.testing.expect(statuses.has("streamed_id"));
        capture.fail_terminal = false;
        try std.testing.expect(try statuses.finishExecutedCall(
            &hooks,
            alloc,
            arena,
            1,
            call,
            false,
            null,
            result,
            result.model_output,
            memory,
            null,
            &.{},
        ));
        try std.testing.expect(!try statuses.finishExecutedCall(
            &hooks,
            alloc,
            arena,
            1,
            call,
            false,
            null,
            result,
            result.model_output,
            memory,
            null,
            &.{},
        ));
        try std.testing.expectEqual(@as(usize, 0), statuses.tracked.items.len);
        var terminal_count: usize = 0;
        for (capture.events.items) |event| switch (event) {
            .terminal => |terminal| {
                terminal_count += 1;
                try std.testing.expectEqualStrings(if (streamed) "streamed_id" else "final_id", terminal.id.call_id);
                try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
                try std.testing.expectEqualStrings("Failed shell: invalid JSON arguments", terminal.outcome.summary);
                try std.testing.expectEqualStrings(result.model_output, terminal.result.?);
                try std.testing.expectEqual(@as(usize, 15), terminal.result_memory.?.output_bytes);
            },
            .progress => return error.TestUnexpectedResult,
            else => {},
        };
        try std.testing.expectEqual(@as(usize, 1), terminal_count);
    }
}

test "failed admitted settlement keeps identity when terminal publication fails" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .fail_terminal = true };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    _ = try statuses.record(alloc, "read_1");
    const call: ToolCall = .{ .id = "read_1", .name = "read_file", .arguments_json = "{}" };
    try std.testing.expectError(
        error.TestTerminalPublicationFailure,
        statuses.settleAdmittedCall(&hooks, alloc, arena, 1, call, "Failed", &.{}),
    );
    try std.testing.expect(statuses.has("read_1"));
}

fn checkProvisionalLifecycleAllocationFailures(alloc: Allocator) !void {
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .retain_events = false };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try statuses.publish(&hooks, alloc, 1, "read_1", "read_file", activityKind(hooks.tool_registry, "read_file"), eligibleActionLabel("read_file"), null, null);
    try std.testing.expect(statuses.has("read_1"));
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    try std.testing.expect(try statuses.finishExecutedCall(
        &hooks,
        alloc,
        arena_state.allocator(),
        1,
        .{ .id = "read_1", .name = "read_file", .arguments_json = "{}", .argument_integrity = .malformed_json },
        false,
        null,
        .{ .status = .failure, .model_output = "diagnostic" },
        "diagnostic",
        .{},
        null,
        &.{},
    ));
}

test "provisional lifecycle cleans up every copied-id allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkProvisionalLifecycleAllocationFailures,
        .{},
    );
}

test "dynamic MCP failure flattens a multi-line detail into a terminal-safe summary" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const failure =
        \\{"server":"plain","tool":"mcp_plain_getThreads","result":{"resultType":"complete","isError":true,"content":[{"type":"text","text":"Invalid input:\u001b[31m labels require at least one item\nretry rejected\n"}]}}
    ;
    const advertised = [_][]const u8{"mcp_plain_getThreads"};

    try finishExecutedToolStatus(
        &hooks,
        arena,
        7,
        .{
            .id = "plain_failure",
            .name = "mcp_plain_getThreads",
            .arguments_json = "{}",
        },
        true,
        null,
        .{ .status = .failure, .model_output = failure },
        failure,
        .{ .output_bytes = failure.len, .stored_output_bytes = failure.len },
        null,
        &advertised,
    );

    const terminal = capture.events.items[0].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
    try std.testing.expectEqualStrings(
        "Failed mcp_plain_getThreads: Invalid input:\\x1b[31m labels require at least one item retry rejected",
        terminal.outcome.summary,
    );
    try std.testing.expect(std.mem.indexOfScalar(u8, terminal.outcome.summary, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, terminal.outcome.summary, '\n') == null);
}

test "shell terminal carries the exit code only for commands that ran to completion" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();

    const cases = [_]struct { json: ?[]const u8, expected: ?i64 }{
        .{ .json = "{\"kind\":\"command\",\"exit_code\":0,\"signal\":null,\"timed_out\":false}", .expected = 0 },
        .{ .json = "{\"kind\":\"command\",\"exit_code\":7,\"signal\":null,\"timed_out\":false}", .expected = 7 },
        .{ .json = "{\"kind\":\"command\",\"exit_code\":null,\"signal\":null,\"timed_out\":true}", .expected = null },
        .{ .json = "{\"kind\":\"command\",\"exit_code\":0,\"signal\":null,\"timed_out\":true}", .expected = null },
        .{ .json = "{\"kind\":\"command\",\"exit_code\":null,\"signal\":9,\"timed_out\":false}", .expected = null },
        .{ .json = "{\"exit_code\":1,\"signal\":null,\"timed_out\":false,\"termination_indeterminate\":true}", .expected = null },
        .{ .json = "{", .expected = null },
        .{ .json = null, .expected = null },
    };
    for (cases) |case| {
        try finishExecutedToolStatus(
            &hooks,
            arena,
            4,
            .{ .id = "exit", .name = "shell", .arguments_json = "{\"command\":\"make test\"}" },
            true,
            null,
            .{ .model_output = "output", .command_result_json = case.json },
            "output",
            .{},
            null,
            &.{},
        );
    }
    try std.testing.expectEqual(cases.len, capture.events.items.len);
    for (cases, capture.events.items) |case, event| {
        try std.testing.expectEqual(case.expected, event.terminal.command_exit_code);
    }
}

test "committed file terminal carries the result and file presentation for live projection" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const preview: diff.FileChangePreview = .{ .path = "second.txt", .lines = &.{}, .additions = 1, .deletions = 0, .truncated = false };
    const presentation: types.CommittedFilePresentation = .{
        .path = "second.txt",
        .kind = .added,
        .lines = &.{},
        .additions = 1,
        .deletions = 0,
        .truncated = false,
        .previous_content = null,
        .after_content = "AFTER\n",
    };
    try finishCommittedFileStatus(
        &hooks,
        arena,
        5,
        .{ .id = "write-second", .name = "write_file", .arguments_json = "{\"path\":\"second.txt\"}" },
        true,
        null,
        preview,
        "Wrote second.txt",
        .{ .committed_file_presentation = presentation },
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    const terminal = capture.events.items[0].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.completed, terminal.outcome.kind);
    try std.testing.expectEqualStrings("Wrote second.txt", terminal.result.?);
    const carried = terminal.result_memory.?.committed_file_presentation.?;
    try std.testing.expectEqualStrings("second.txt", carried.path);
    try std.testing.expectEqual(@as(usize, 1), carried.additions);
    try std.testing.expectEqualStrings("AFTER\n", carried.after_content.?);
}

test "cancelled command ignores malformed artifact metadata" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();

    try finishCancelledToolStatus(
        &hooks,
        arena_state.allocator(),
        5,
        .{ .id = "command", .name = "shell", .arguments_json = "{}" },
        true,
        null,
        .{
            .status = .failure,
            .cancelled = true,
            .model_output = "command cancelled\n",
            .command_result_json = "{",
        },
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    const terminal = capture.events.items[0].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, terminal.outcome.kind);
    try std.testing.expect(terminal.command_artifact_handle == null);
}

// Secret-shaped test needles are written as concatenated fragments so
// interactive tool-result masking never rewrites the literal in flight.
test "failure status detail masks secrets and terminal controls across preflight paths" {
    const cases = [_]struct { name: []const u8, output: []const u8, expected: []const u8 }{
        .{ .name = "mcp__fixture__echo", .output = "MY_NOTE_" ++ "TOKEN=abcdefgh", .expected = "MY_NOTE_" ++ "TOKEN=[redacted]" },
        .{ .name = "edit_file", .output = "edit_file failed: MY_NOTE_" ++ "TOKEN=abcdefgh", .expected = "MY_NOTE_" ++ "TOKEN=[redacted]" },
        .{ .name = "edit_file", .output = "edit_file failed: reset terminal\x1b[2J", .expected = "reset terminal\\x1b[2J" },
    };
    for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const call: ToolCall = .{ .id = "failure", .name = case.name, .arguments_json = "{}" };
        const result: ToolExecutionResult = .{ .model_output = "", .status = .failure, .status_detail = "preflight failed" };
        const detail = (try failureStatusDetail(arena_state.allocator(), .en, call, result, case.output, &.{})).?;
        try std.testing.expectEqualStrings(case.expected, detail);
        try std.testing.expect(std.mem.find(u8, detail, "abcdefgh") == null);
        try std.testing.expect(std.mem.findScalar(u8, detail, 0x1b) == null);
    }
}
