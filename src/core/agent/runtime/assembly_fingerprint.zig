//! Deterministic 16-hex SHA-256 `assembly-fingerprint` prefix-drift audit and
//! compaction-window `tools[]` declaration freeze.
//!
//! Within a single compaction window (same provider, model, and compaction
//! epoch), the wire prefix (`system_prompt` / `instructions` + ordered
//! `tools[]` declarations) must remain byte-stable (`RS = 0`) so provider KV
//! caches are never invalidated mid-window.
//!
//! - `AssemblyFingerprint` hashes exact `instructions` bytes and canonical
//!   ordered `tools[]` declarations (canonicalizing JSON object key order while
//!   preserving declaration and array order) into a deterministic 16-hex
//!   SHA-256 digest plus separate `system_hash` and `tools_hash` sub-digests.
//! - `WindowAudit` tracks the compaction window's baseline fingerprint and
//!   emits structured diagnostic telemetry whenever `system_changed` or
//!   `tools_changed` occurs mid-window. The baseline resets ONLY on a new
//!   session, a genuine compaction boundary, or a provider/model switch.
//! - `FrozenToolWindow` snapshots the first-request wire `tools[]`
//!   declarations for a compaction window and enforces exact wire bytes on
//!   subsequent requests until compaction or provider/model switch, handling
//!   calls to removed tools cleanly via admission rejection and deferring new
//!   or mutated declarations without ever injecting synthetic `.role = .user`
//!   messages mid-tool-loop.

const std = @import("std");
const mem_utils = @import("../../shared/mem_utils.zig");
const types = @import("../../shared/types.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const model_tool_schema = @import("../../tooling/model_tool_schema.zig");
const otel = @import("../../telemetry/telemetry.zig");
const stream_provider = @import("../stream_provider.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const DigestHex = [16]u8;

pub const unavailable_frozen_tool_message = "This tool is currently unavailable: it was removed or disabled after this compaction window's tool declarations were frozen. Tool declarations stay frozen to preserve prompt cache until the next compaction or model switch.";

pub const AssemblyFingerprint = struct {
    /// 16 lowercase hex chars of SHA-256("reirin-assembly-v1\x00" || system_hash || tools_hash)[0..8].
    hex: DigestHex,
    /// 16 lowercase hex chars of `system_hash[0..8]`.
    system_hex: DigestHex,
    /// 16 lowercase hex chars of `tools_hash[0..8]`.
    tools_hex: DigestHex,
    system_hash: [Sha256.digest_length]u8,
    tools_hash: [Sha256.digest_length]u8,
    system_message_count: usize,
    system_bytes: usize,
    tool_count: usize,

    pub fn eql(self: AssemblyFingerprint, other: AssemblyFingerprint) bool {
        return std.mem.eql(u8, &self.system_hash, &other.system_hash) and
            std.mem.eql(u8, &self.tools_hash, &other.tools_hash);
    }
};

pub const WindowKey = struct {
    provider: []const u8,
    model: []const u8,
    compaction_count: usize,
};

pub const ResetReason = enum {
    none,
    initial,
    provider_or_model_switch,
    compaction_boundary,
};

pub const AuditObservation = struct {
    fingerprint: AssemblyFingerprint,
    baseline: AssemblyFingerprint,
    window_reset: bool,
    reset_reason: ResetReason,
    system_changed: bool,
    tools_changed: bool,
    request_index_in_window: u64,
    window_drift_count: u64,
};

/// Compaction-window SHA-256 assembly-fingerprint baseline and drift tracker.
/// Owned by `Agent` (worker thread only) and transferred across root turns in
/// `Agent.ConversationState`.
pub const WindowAudit = struct {
    provider: []u8,
    model: []u8,
    compaction_count: usize,
    baseline: AssemblyFingerprint,
    last: AssemblyFingerprint,
    /// True when the window's first request had narrowed tools (`tool_choice == .none`
    /// or `vision_mode == .required`), so the first full-toolset request promotes
    /// `baseline.tools_hash` without triggering false-positive drift.
    provisional_tools_baseline: bool = false,
    request_count: u64 = 1,
    drift_count: u64 = 0,
    frozen_mutations_suppressed: u64 = 0,
    deferred_tools: std.ArrayList([]u8) = .empty,

    const audit_alloc = std.heap.c_allocator;

    pub fn init(key: WindowKey, baseline: AssemblyFingerprint, provisional_tools_baseline: bool) Allocator.Error!WindowAudit {
        const provider = try mem_utils.dupe(audit_alloc, key.provider);
        errdefer mem_utils.free(audit_alloc, provider);
        const model = try mem_utils.dupe(audit_alloc, key.model);
        return .{
            .provider = provider,
            .model = model,
            .compaction_count = key.compaction_count,
            .baseline = baseline,
            .last = baseline,
            .provisional_tools_baseline = provisional_tools_baseline,
        };
    }

    pub fn deinit(self: *WindowAudit) void {
        mem_utils.free(audit_alloc, self.provider);
        mem_utils.free(audit_alloc, self.model);
        for (self.deferred_tools.items) |name| mem_utils.free(audit_alloc, name);
        self.deferred_tools.deinit(audit_alloc);
        self.* = undefined;
    }

    pub fn dupe(self: *const WindowAudit) Allocator.Error!WindowAudit {
        const provider = try mem_utils.dupe(audit_alloc, self.provider);
        errdefer mem_utils.free(audit_alloc, provider);
        const model = try mem_utils.dupe(audit_alloc, self.model);
        errdefer mem_utils.free(audit_alloc, model);
        var deferred: std.ArrayList([]u8) = .empty;
        errdefer {
            for (deferred.items) |name| mem_utils.free(audit_alloc, name);
            deferred.deinit(audit_alloc);
        }
        try deferred.ensureTotalCapacity(audit_alloc, self.deferred_tools.items.len);
        for (self.deferred_tools.items) |name| {
            deferred.appendAssumeCapacity(try mem_utils.dupe(audit_alloc, name));
        }
        return .{
            .provider = provider,
            .model = model,
            .compaction_count = self.compaction_count,
            .baseline = self.baseline,
            .last = self.last,
            .provisional_tools_baseline = self.provisional_tools_baseline,
            .request_count = self.request_count,
            .drift_count = self.drift_count,
            .frozen_mutations_suppressed = self.frozen_mutations_suppressed,
            .deferred_tools = deferred,
        };
    }

    pub fn matchesKey(self: *const WindowAudit, key: WindowKey) bool {
        return self.compaction_count == key.compaction_count and
            std.mem.eql(u8, self.provider, key.provider) and
            std.mem.eql(u8, self.model, key.model);
    }

    /// Records deferred tool names for this window, returning strictly the
    /// newly recorded names (allocated in `scratch`) for deduplicated
    /// non-prefix-breaking notices.
    pub fn recordDeferredTools(
        self: *WindowAudit,
        scratch: Allocator,
        names: []const []const u8,
    ) Allocator.Error![]const []const u8 {
        var newly_added: std.ArrayList([]const u8) = .empty;
        outer: for (names) |name| {
            for (self.deferred_tools.items) |existing| {
                if (std.mem.eql(u8, existing, name)) continue :outer;
            }
            const owned = try mem_utils.dupe(audit_alloc, name);
            errdefer mem_utils.free(audit_alloc, owned);
            try self.deferred_tools.append(audit_alloc, owned);
            try newly_added.append(scratch, try scratch.dupe(u8, name));
        }
        return newly_added.items;
    }

    /// Evaluates `fp` against the active compaction window, resetting the
    /// baseline ONLY on initial request, provider/model switch, or genuine
    /// compaction boundary. Emits structured diagnostic telemetry on every
    /// window reset and mid-window drift.
    pub fn observe(
        slot: *?WindowAudit,
        key: WindowKey,
        fp: AssemblyFingerprint,
        tools_baseline_eligible: bool,
        trace_ctx: otel.Context,
    ) Allocator.Error!AuditObservation {
        if (slot.*) |*existing| {
            const provider_or_model_changed = !std.mem.eql(u8, existing.provider, key.provider) or
                !std.mem.eql(u8, existing.model, key.model);
            const compaction_changed = existing.compaction_count != key.compaction_count;
            if (!provider_or_model_changed and !compaction_changed) {
                existing.request_count += 1;
                existing.last = fp;
                const system_changed = !std.mem.eql(u8, &fp.system_hash, &existing.baseline.system_hash);
                var tools_changed = false;
                if (existing.provisional_tools_baseline and tools_baseline_eligible) {
                    existing.baseline.tools_hash = fp.tools_hash;
                    existing.baseline.tools_hex = fp.tools_hex;
                    existing.baseline.tool_count = fp.tool_count;
                    existing.baseline.hex = combinedHex(existing.baseline.system_hash, existing.baseline.tools_hash);
                    existing.provisional_tools_baseline = false;
                } else {
                    tools_changed = !std.mem.eql(u8, &fp.tools_hash, &existing.baseline.tools_hash);
                }
                if (system_changed or tools_changed) {
                    existing.drift_count += 1;
                    otel.event(
                        .warn,
                        "agent",
                        "assembly_prefix_drift",
                        trace_ctx,
                        "assembly_fingerprint={s} baseline_fingerprint={s} system_changed={} tools_changed={} system_hash={s} baseline_system_hash={s} tools_hash={s} baseline_tools_hash={s} compaction_count={d} request_in_window={d} drift_count={d} model={s}",
                        .{
                            &fp.hex,
                            &existing.baseline.hex,
                            system_changed,
                            tools_changed,
                            &fp.system_hex,
                            &existing.baseline.system_hex,
                            &fp.tools_hex,
                            &existing.baseline.tools_hex,
                            key.compaction_count,
                            existing.request_count,
                            existing.drift_count,
                            key.model,
                        },
                    );
                    otel.count(
                        "reirin.assembly.prefix_drift",
                        trace_ctx,
                        1,
                        .{
                            .model = key.model,
                            .system_changed = if (system_changed) "true" else "false",
                            .tools_changed = if (tools_changed) "true" else "false",
                        },
                    );
                } else {
                    otel.event(
                        .debug,
                        "agent",
                        "assembly_fingerprint",
                        trace_ctx,
                        "assembly_fingerprint={s} system_hash={s} tools_hash={s} system_changed=false tools_changed=false compaction_count={d} request_in_window={d} model={s}",
                        .{
                            &fp.hex,
                            &fp.system_hex,
                            &fp.tools_hex,
                            key.compaction_count,
                            existing.request_count,
                            key.model,
                        },
                    );
                }
                return .{
                    .fingerprint = fp,
                    .baseline = existing.baseline,
                    .window_reset = false,
                    .reset_reason = .none,
                    .system_changed = system_changed,
                    .tools_changed = tools_changed,
                    .request_index_in_window = existing.request_count,
                    .window_drift_count = existing.drift_count,
                };
            }
            const reason: ResetReason = if (provider_or_model_changed) .provider_or_model_switch else .compaction_boundary;
            const prev_fp = existing.baseline.hex;
            const next = try WindowAudit.init(key, fp, !tools_baseline_eligible);
            existing.deinit();
            slot.* = next;
            otel.event(
                .info,
                "agent",
                "assembly_window_reset",
                trace_ctx,
                "reason={s} assembly_fingerprint={s} previous_fingerprint={s} system_hash={s} tools_hash={s} system_bytes={d} tool_count={d} compaction_count={d} model={s}",
                .{
                    @tagName(reason),
                    &fp.hex,
                    &prev_fp,
                    &fp.system_hex,
                    &fp.tools_hex,
                    fp.system_bytes,
                    fp.tool_count,
                    key.compaction_count,
                    key.model,
                },
            );
            return .{
                .fingerprint = fp,
                .baseline = fp,
                .window_reset = true,
                .reset_reason = reason,
                .system_changed = false,
                .tools_changed = false,
                .request_index_in_window = 1,
                .window_drift_count = 0,
            };
        }

        slot.* = try WindowAudit.init(key, fp, !tools_baseline_eligible);
        otel.event(
            .info,
            "agent",
            "assembly_window_reset",
            trace_ctx,
            "reason=initial assembly_fingerprint={s} system_hash={s} tools_hash={s} system_bytes={d} tool_count={d} compaction_count={d} model={s}",
            .{
                &fp.hex,
                &fp.system_hex,
                &fp.tools_hex,
                fp.system_bytes,
                fp.tool_count,
                key.compaction_count,
                key.model,
            },
        );
        return .{
            .fingerprint = fp,
            .baseline = fp,
            .window_reset = true,
            .reset_reason = .initial,
            .system_changed = false,
            .tools_changed = false,
            .request_index_in_window = 1,
            .window_drift_count = 0,
        };
    }
};

pub const FrozenDynamicTool = struct {
    name: []const u8,
    description: []const u8,
    wire_schema_json: []const u8,
    canonical_schema_json: []const u8,
    input_schema: std.json.Value,
    mcp_binding: ?types.McpToolBinding,
};

pub const FreezeEnforceResult = struct {
    enforced: bool = false,
    removed_names: []const []const u8 = &.{},
    deferred_added_names: []const []const u8 = &.{},
    schema_or_config_suppressed: bool = false,
};

pub const DynamicFreezeDelta = struct {
    removed_names: []const []const u8 = &.{},
    deferred_added_names: []const []const u8 = &.{},
    schema_or_desc_suppressed: bool = false,
    mutated_names: []const []const u8 = &.{},

    pub fn anySuppressed(self: DynamicFreezeDelta) bool {
        return self.removed_names.len > 0 or self.deferred_added_names.len > 0 or self.schema_or_desc_suppressed;
    }
};

/// Compaction-window frozen snapshot of wire `tools[]` declarations.
/// All owned strings, schemas, and JSON AST nodes live in `arena` so `deinit()`
/// releases everything deterministically in one step.
pub const FrozenToolWindow = struct {
    arena: std.heap.ArenaAllocator,
    provider: []const u8,
    model: []const u8,
    compaction_count: usize,
    advertised_names: []const []const u8,
    advertised_functions: []const model_tool_schema.FunctionSchema,
    computer: model_capabilities.Computer,
    computer_display_width: u32,
    computer_display_height: u32,
    initial_dynamic_tools: []const FrozenDynamicTool,

    pub fn init(
        key: WindowKey,
        tools: stream_provider.ToolSelection,
    ) Allocator.Error!FrozenToolWindow {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const provider = try a.dupe(u8, key.provider);
        const model = try a.dupe(u8, key.model);

        const names = if (tools.advertised_names.len == 0) &.{} else blk: {
            const out = try a.alloc([]const u8, tools.advertised_names.len);
            for (tools.advertised_names, out) |name, *dest| dest.* = try a.dupe(u8, name);
            break :blk out;
        };

        const functions = if (tools.advertised_functions.len == 0) &.{} else blk: {
            const out = try a.alloc(model_tool_schema.FunctionSchema, tools.advertised_functions.len);
            for (tools.advertised_functions, out) |func, *dest| {
                dest.* = try cloneFunctionSchema(a, func);
            }
            break :blk out;
        };

        const dynamic = if (tools.selected_dynamic.len == 0) &.{} else blk: {
            const out = try a.alloc(FrozenDynamicTool, tools.selected_dynamic.len);
            for (tools.selected_dynamic, out) |tool, *dest| {
                const wire = try std.json.Stringify.valueAlloc(a, tool.input_schema, .{});
                const canonical = try canonicalJsonAlloc(a, tool.input_schema);
                const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, wire, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => unreachable,
                };
                dest.* = .{
                    .name = try a.dupe(u8, tool.name),
                    .description = try a.dupe(u8, tool.description),
                    .wire_schema_json = wire,
                    .canonical_schema_json = canonical,
                    .input_schema = parsed,
                    .mcp_binding = tool.mcp_binding,
                };
            }
            break :blk out;
        };

        return .{
            .arena = arena,
            .provider = provider,
            .model = model,
            .compaction_count = key.compaction_count,
            .advertised_names = names,
            .advertised_functions = functions,
            .computer = tools.computer,
            .computer_display_width = tools.computer_display_width,
            .computer_display_height = tools.computer_display_height,
            .initial_dynamic_tools = dynamic,
        };
    }

    pub fn deinit(self: *FrozenToolWindow) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn dupe(self: *const FrozenToolWindow) Allocator.Error!FrozenToolWindow {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const provider = try a.dupe(u8, self.provider);
        const model = try a.dupe(u8, self.model);

        const names = if (self.advertised_names.len == 0) &.{} else blk: {
            const out = try a.alloc([]const u8, self.advertised_names.len);
            for (self.advertised_names, out) |name, *dest| dest.* = try a.dupe(u8, name);
            break :blk out;
        };

        const functions = if (self.advertised_functions.len == 0) &.{} else blk: {
            const out = try a.alloc(model_tool_schema.FunctionSchema, self.advertised_functions.len);
            for (self.advertised_functions, out) |func, *dest| dest.* = try cloneFunctionSchema(a, func);
            break :blk out;
        };

        const dynamic = if (self.initial_dynamic_tools.len == 0) &.{} else blk: {
            const out = try a.alloc(FrozenDynamicTool, self.initial_dynamic_tools.len);
            for (self.initial_dynamic_tools, out) |tool, *dest| {
                const wire = try a.dupe(u8, tool.wire_schema_json);
                const canonical = try a.dupe(u8, tool.canonical_schema_json);
                const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, wire, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => unreachable,
                };
                dest.* = .{
                    .name = try a.dupe(u8, tool.name),
                    .description = try a.dupe(u8, tool.description),
                    .wire_schema_json = wire,
                    .canonical_schema_json = canonical,
                    .input_schema = parsed,
                    .mcp_binding = tool.mcp_binding,
                };
            }
            break :blk out;
        };

        return .{
            .arena = arena,
            .provider = provider,
            .model = model,
            .compaction_count = self.compaction_count,
            .advertised_names = names,
            .advertised_functions = functions,
            .computer = self.computer,
            .computer_display_width = self.computer_display_width,
            .computer_display_height = self.computer_display_height,
            .initial_dynamic_tools = dynamic,
        };
    }

    pub fn matchesKey(self: *const FrozenToolWindow, key: WindowKey) bool {
        return self.compaction_count == key.compaction_count and
            std.mem.eql(u8, self.provider, key.provider) and
            std.mem.eql(u8, self.model, key.model);
    }

    /// Enforces this window's frozen advertised tools and computer config on
    /// `candidate`. When `candidate` already matches byte-for-byte, `candidate`
    /// is left untouched (preserving exact slice pointers). Otherwise,
    /// `candidate` is restored to the frozen declarations and removed/added
    /// names are returned in `scratch` so admission can reject removed tools
    /// cleanly while deferring new tools to the next compaction/model switch.
    pub fn applyToToolSelection(
        self: *const FrozenToolWindow,
        scratch: Allocator,
        candidate: *stream_provider.ToolSelection,
        current_advertised_names: []const []const u8,
    ) Allocator.Error!FreezeEnforceResult {
        var differs = false;
        var schema_or_config_suppressed = false;

        if (candidate.computer != self.computer or
            (self.computer != .none and (candidate.computer_display_width != self.computer_display_width or
                candidate.computer_display_height != self.computer_display_height)))
        {
            differs = true;
            schema_or_config_suppressed = true;
        }

        if (candidate.advertised_names.len != self.advertised_names.len) {
            differs = true;
        } else {
            for (candidate.advertised_names, self.advertised_names) |a_name, b_name| {
                if (!std.mem.eql(u8, a_name, b_name)) {
                    differs = true;
                    schema_or_config_suppressed = true;
                    break;
                }
            }
        }

        if (candidate.advertised_functions.len != self.advertised_functions.len) {
            differs = true;
            schema_or_config_suppressed = true;
        } else {
            for (candidate.advertised_functions, self.advertised_functions) |func, frozen_func| {
                if (!eqlFunctionSchema(func, frozen_func)) {
                    differs = true;
                    schema_or_config_suppressed = true;
                    break;
                }
            }
        }

        if (!differs) return .{};

        // Enforce exact frozen wire declarations for this compaction window.
        candidate.advertised_names = self.advertised_names;
        candidate.advertised_functions = self.advertised_functions;
        candidate.computer = self.computer;
        candidate.computer_display_width = self.computer_display_width;
        candidate.computer_display_height = self.computer_display_height;

        var removed: std.ArrayList([]const u8) = .empty;
        for (self.advertised_names) |frozen_name| {
            if (!containsName(current_advertised_names, frozen_name)) {
                try removed.append(scratch, try scratch.dupe(u8, frozen_name));
            }
        }

        var deferred_added: std.ArrayList([]const u8) = .empty;
        for (current_advertised_names) |curr_name| {
            if (!containsName(self.advertised_names, curr_name)) {
                try deferred_added.append(scratch, try scratch.dupe(u8, curr_name));
            }
        }

        return .{
            .enforced = true,
            .removed_names = removed.items,
            .deferred_added_names = deferred_added.items,
            .schema_or_config_suppressed = schema_or_config_suppressed,
        };
    }

    /// Reconciles `current_initial` (`config.initial_dynamic_tools`) against an
    /// already-frozen compaction window's `out` list (`selected_dynamic_tools`):
    /// - Existing frozen wire declarations are NEVER mutated in place.
    /// - Initial tools removed from `current_initial` remain in `out` with
    ///   `unavailable = true` (handled cleanly at admission).
    /// - Newly added tools in `current_initial` are NOT appended mid-window;
    ///   they are deferred to the next compaction boundary or model switch.
    pub fn reconcileInitialDynamicTools(
        self: *const FrozenToolWindow,
        arena: Allocator,
        current_initial: []const stream_provider.DynamicFunctionTool,
        out: *std.ArrayList(stream_provider.DynamicFunctionTool),
    ) Allocator.Error!DynamicFreezeDelta {
        var removed: std.ArrayList([]const u8) = .empty;
        var deferred_added: std.ArrayList([]const u8) = .empty;
        var mutated: std.ArrayList([]const u8) = .empty;
        var schema_or_desc_suppressed = false;

        // Ensure every frozen initial dynamic tool is present in `out` with its
        // exact frozen bytes, in original order.
        for (self.initial_dynamic_tools) |frozen_tool| {
            const existing = findDynamicToolMut(out.items, frozen_tool.name);
            if (existing == null) {
                const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, frozen_tool.wire_schema_json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => unreachable,
                };
                try out.append(arena, .{
                    .name = try arena.dupe(u8, frozen_tool.name),
                    .description = try arena.dupe(u8, frozen_tool.description),
                    .input_schema = parsed,
                    .mcp_binding = frozen_tool.mcp_binding,
                });
            }
        }

        // Check each frozen initial tool against `current_initial`.
        for (self.initial_dynamic_tools) |frozen_tool| {
            const target = findDynamicToolMut(out.items, frozen_tool.name) orelse continue;
            const live = findDynamicToolConst(current_initial, frozen_tool.name);
            if (live) |curr| {
                // Keep exact frozen wire bytes; only refresh runtime binding.
                const live_canonical = try canonicalJsonAlloc(arena, curr.input_schema);
                const desc_changed = !std.mem.eql(u8, target.description, curr.description);
                const schema_changed = !std.mem.eql(u8, frozen_tool.canonical_schema_json, live_canonical);
                if (desc_changed or schema_changed) {
                    schema_or_desc_suppressed = true;
                    try mutated.append(arena, try arena.dupe(u8, frozen_tool.name));
                }
                target.mcp_binding = curr.mcp_binding;
                target.unavailable = curr.unavailable;
            } else {
                // Tool removed mid-window: keep frozen wire bytes, reject calls.
                target.unavailable = true;
                try removed.append(arena, try arena.dupe(u8, frozen_tool.name));
            }
        }

        // Check for any newly added tool in `current_initial` not yet in `out`.
        for (current_initial) |curr| {
            if (findDynamicToolConst(out.items, curr.name) != null) {
                // Already checked if in `initial_dynamic_tools`; if it was added
                // via `find_tool` earlier in this window, still protect its
                // wire bytes from being overwritten in place.
                if (findFrozenDynamicTool(self.initial_dynamic_tools, curr.name) == null) {
                    const target = findDynamicToolMut(out.items, curr.name).?;
                    const target_canonical = try canonicalJsonAlloc(arena, target.input_schema);
                    const live_canonical = try canonicalJsonAlloc(arena, curr.input_schema);
                    if (!std.mem.eql(u8, target.description, curr.description) or
                        !std.mem.eql(u8, target_canonical, live_canonical))
                    {
                        schema_or_desc_suppressed = true;
                        try mutated.append(arena, try arena.dupe(u8, curr.name));
                    }
                    target.mcp_binding = curr.mcp_binding;
                    target.unavailable = curr.unavailable;
                }
                continue;
            }
            // Newly available mid-window: defer wire refresh until compaction/model switch.
            try deferred_added.append(arena, try arena.dupe(u8, curr.name));
        }

        return .{
            .removed_names = removed.items,
            .deferred_added_names = deferred_added.items,
            .schema_or_desc_suppressed = schema_or_desc_suppressed,
            .mutated_names = mutated.items,
        };
    }
};

pub fn isUnavailableFrozenTool(unavailable_names: []const []const u8, name: []const u8) bool {
    return containsName(unavailable_names, name);
}

/// Re-applies `.unavailable = true` for host-removed frozen dynamic tools so
/// `snapshotDynamicTools` returning `.current` or `.updated` from a still-alive
/// MCP server cannot re-enable a tool removed from `initial_dynamic_tools`
/// mid-window.
pub fn markRemovedDynamicToolsUnavailable(
    tools: []stream_provider.DynamicFunctionTool,
    removed_names: []const []const u8,
) void {
    if (removed_names.len == 0) return;
    for (tools) |*tool| {
        if (containsName(removed_names, tool.name)) tool.unavailable = true;
    }
}

/// Computes the deterministic 16-hex SHA-256 `assembly-fingerprint` over exact
/// `instructions` bytes and canonical ordered wire `tools[]` declarations.
pub fn compute(alloc: Allocator, request: stream_provider.RequestData) Allocator.Error!AssemblyFingerprint {
    // 1. Exact system_prompt / instructions hash.
    var sys_hasher: BufferedSha256 = .{};
    sys_hasher.update("reirin-system-v1\x00");
    sys_hasher.updateU64(request.instructions.len);
    var system_bytes: usize = 0;
    for (request.instructions) |msg| {
        const role_byte = [_]u8{@intFromEnum(msg.role)};
        sys_hasher.update(&role_byte);
        if (msg.content) |content| {
            sys_hasher.update(&.{1});
            sys_hasher.updateLenPrefixed(content);
            system_bytes += content.len;
        } else {
            sys_hasher.update(&.{0});
        }
    }
    const system_hash = sys_hasher.final();

    // 2. Canonical ordered wire tools[] hash.
    var tools_hasher: BufferedSha256 = .{};
    tools_hasher.update("reirin-tools-v1\x00");
    var tool_count: usize = 0;

    if (request.tool_choice == .none) {
        tools_hasher.update("choice:none\x00");
    } else if (request.vision_mode == .required) {
        tools_hasher.update("vision:required\x00");
        if (request.tools.registry.lookup("look")) |look_tool| {
            hashBuiltinToolEntry(&tools_hasher, look_tool.model_schema);
            tool_count += 1;
        }
    } else {
        tools_hasher.update("choice:active\x00");
        const tools = request.tools;
        tools_hasher.updateLenPrefixed(@tagName(tools.computer));
        if (tools.computer != .none) {
            tools_hasher.updateU64(tools.computer_display_width);
            tools_hasher.updateU64(tools.computer_display_height);
        }

        for (tools.advertised_names) |name| {
            if (tools.advertisedFunction(name)) |func| {
                hashBuiltinToolEntry(&tools_hasher, func);
                tool_count += 1;
            } else if (tools.registry.lookup(name)) |registered| {
                if (registered.provider_executed) continue;
                hashBuiltinToolEntry(&tools_hasher, registered.model_schema);
                tool_count += 1;
            } else {
                tools_hasher.update("named\x00");
                tools_hasher.updateLenPrefixed(name);
                tool_count += 1;
            }
        }

        for (tools.additional_functions) |func| {
            if (containsName(tools.advertised_names, func.name)) continue;
            hashBuiltinToolEntry(&tools_hasher, func);
            tool_count += 1;
        }

        if (request.vision_mode == .optional and
            !containsName(tools.advertised_names, "look") and
            tools.advertisedFunction("look") == null and
            tools.additional_functions.len == 0)
        {
            if (tools.registry.lookup("look")) |look_tool| {
                hashBuiltinToolEntry(&tools_hasher, look_tool.model_schema);
                tool_count += 1;
            }
        }

        for (tools.selected_dynamic) |dyn| {
            if (containsName(tools.advertised_names, dyn.name)) continue;
            try hashDynamicToolEntry(alloc, &tools_hasher, dyn);
            tool_count += 1;
        }
    }
    tools_hasher.updateU64(tool_count);

    const tools_hash = tools_hasher.final();

    // 3. Combined assembly-fingerprint (16 lowercase hex chars).
    return .{
        .hex = combinedHex(system_hash, tools_hash),
        .system_hex = firstEightHex(system_hash),
        .tools_hex = firstEightHex(tools_hash),
        .system_hash = system_hash,
        .tools_hash = tools_hash,
        .system_message_count = request.instructions.len,
        .system_bytes = system_bytes,
        .tool_count = tool_count,
    };
}

fn combinedHex(system_hash: [Sha256.digest_length]u8, tools_hash: [Sha256.digest_length]u8) DigestHex {
    var combined_hasher = Sha256.init(.{});
    combined_hasher.update("reirin-assembly-v1\x00");
    combined_hasher.update(&system_hash);
    combined_hasher.update(&tools_hash);
    var combined: [Sha256.digest_length]u8 = undefined;
    combined_hasher.final(&combined);
    return firstEightHex(combined);
}

/// Writes `value` as deterministic canonical JSON: object keys are sorted
/// lexicographically at every nesting depth while array order is preserved.
pub fn writeCanonicalJson(alloc: Allocator, writer: *std.Io.Writer, value: std.json.Value) Allocator.Error!void {
    switch (value) {
        .null => writer.writeAll("null") catch return error.OutOfMemory,
        .bool => |b| writer.writeAll(if (b) "true" else "false") catch return error.OutOfMemory,
        .integer => |n| writer.print("{d}", .{n}) catch return error.OutOfMemory,
        .float => |f| std.json.Stringify.value(f, .{}, writer) catch return error.OutOfMemory,
        .number_string => |s| writer.writeAll(s) catch return error.OutOfMemory,
        .string => |s| std.json.Stringify.value(s, .{}, writer) catch return error.OutOfMemory,
        .array => |arr| {
            writer.writeByte('[') catch return error.OutOfMemory;
            for (arr.items, 0..) |item, index| {
                if (index > 0) writer.writeByte(',') catch return error.OutOfMemory;
                try writeCanonicalJson(alloc, writer, item);
            }
            writer.writeByte(']') catch return error.OutOfMemory;
        },
        .object => |obj| {
            const count = obj.count();
            const keys = try alloc.alloc([]const u8, count);
            defer alloc.free(keys);
            var it = obj.iterator();
            var idx: usize = 0;
            while (it.next()) |entry| : (idx += 1) {
                keys[idx] = entry.key_ptr.*;
            }
            std.mem.sort([]const u8, keys, {}, lessThanString);
            writer.writeByte('{') catch return error.OutOfMemory;
            for (keys, 0..) |key, i| {
                if (i > 0) writer.writeByte(',') catch return error.OutOfMemory;
                std.json.Stringify.value(key, .{}, writer) catch return error.OutOfMemory;
                writer.writeByte(':') catch return error.OutOfMemory;
                try writeCanonicalJson(alloc, writer, obj.get(key).?);
            }
            writer.writeByte('}') catch return error.OutOfMemory;
        },
    }
}

pub fn canonicalJsonAlloc(alloc: Allocator, value: std.json.Value) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try writeCanonicalJson(alloc, &out.writer, value);
    return out.toOwnedSlice();
}

pub fn canonicalJsonEql(alloc: Allocator, a: std.json.Value, b: std.json.Value) Allocator.Error!bool {
    const left = try canonicalJsonAlloc(alloc, a);
    defer alloc.free(left);
    const right = try canonicalJsonAlloc(alloc, b);
    defer alloc.free(right);
    return std.mem.eql(u8, left, right);
}

fn firstEightHex(digest: [Sha256.digest_length]u8) DigestHex {
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const BufferedSha256 = struct {
    hasher: Sha256 = Sha256.init(.{}),
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn update(self: *BufferedSha256, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (self.len + bytes.len <= self.buf.len) {
            @memcpy(self.buf[self.len..][0..bytes.len], bytes);
            self.len += bytes.len;
            return;
        }
        if (self.len > 0) {
            self.hasher.update(self.buf[0..self.len]);
            self.len = 0;
        }
        if (bytes.len >= self.buf.len) {
            self.hasher.update(bytes);
        } else {
            @memcpy(self.buf[0..bytes.len], bytes);
            self.len = bytes.len;
        }
    }

    fn updateU64(self: *BufferedSha256, value: u64) void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, value, .little);
        self.update(&bytes);
    }

    fn updateLenPrefixed(self: *BufferedSha256, bytes: []const u8) void {
        self.updateU64(bytes.len);
        self.update(bytes);
    }

    fn final(self: *BufferedSha256) [Sha256.digest_length]u8 {
        if (self.len > 0) {
            self.hasher.update(self.buf[0..self.len]);
            self.len = 0;
        }
        var digest: [Sha256.digest_length]u8 = undefined;
        self.hasher.final(&digest);
        return digest;
    }
};

/// Zero-allocation deterministic structural hash of a builtin `FunctionSchema`.
/// Matches `model_tool_schema.writeBuiltinFunctionSchema` semantics exactly
/// without allocating intermediate JSON strings or AST nodes.
fn hashBuiltinToolEntry(hasher: *BufferedSha256, func: model_tool_schema.FunctionSchema) void {
    hasher.update("builtin\x00");
    hasher.updateLenPrefixed(func.name);
    hasher.updateLenPrefixed(func.description);
    hashObjectSchema(hasher, func.input_schema);
}

fn hashObjectSchema(hasher: *BufferedSha256, schema: model_tool_schema.ObjectSchema) void {
    hasher.updateU64(schema.properties.len);
    for (schema.properties) |prop| hashProperty(hasher, prop);
    hasher.updateU64(schema.required.len);
    for (schema.required) |req| hasher.updateLenPrefixed(req);
    if (schema.additional_properties) |ap| {
        hasher.update(if (ap) &.{ 1, 1 } else &.{ 1, 0 });
    } else {
        hasher.update(&.{0});
    }
    hasher.updateU64(schema.min_properties);
    hasher.updateU64(schema.max_properties);
    hasher.updateU64(schema.one_of.len);
    for (schema.one_of) |branch| hashObjectSchema(hasher, branch);
}

fn hashProperty(hasher: *BufferedSha256, prop: model_tool_schema.Property) void {
    hasher.updateLenPrefixed(prop.name);
    hasher.updateLenPrefixed(prop.description);
    const type_byte = [_]u8{@intFromEnum(prop.json_type)};
    hasher.update(&type_byte);
    if (prop.shape) |shape_ptr| {
        hasher.update(&.{1});
        switch (shape_ptr.*) {
            .enum_values => |vals| {
                hasher.update(&.{1});
                hasher.updateU64(vals.len);
                for (vals) |v| hasher.updateLenPrefixed(v);
            },
            .object => |obj_ptr| {
                hasher.update(&.{2});
                hashObjectSchema(hasher, obj_ptr.*);
            },
            .array_values => |av| {
                hasher.update(&.{3});
                const av_byte = [_]u8{@intFromEnum(av.json_type)};
                hasher.update(&av_byte);
                hasher.updateU64(av.enum_values.len);
                for (av.enum_values) |v| hasher.updateLenPrefixed(v);
            },
            .array_objects => |obj_ptr| {
                hasher.update(&.{4});
                hashObjectSchema(hasher, obj_ptr.*);
            },
            .array_items => |item_ptr| {
                hasher.update(&.{5});
                hashProperty(hasher, item_ptr.*);
            },
        }
    } else {
        hasher.update(&.{0});
    }
    if (prop.bounds) |bounds_ptr| {
        hasher.update(&.{1});
        hasher.updateU64(bounds_ptr.min_length);
        hasher.updateU64(bounds_ptr.max_length);
        hasher.updateU64(bounds_ptr.minimum);
        hasher.updateU64(bounds_ptr.maximum);
        hasher.updateU64(bounds_ptr.min_items);
        hasher.updateU64(bounds_ptr.max_items);
    } else {
        hasher.update(&.{0});
    }
    if (prop.nullable) |null_ptr| {
        hasher.update(&.{1});
        hasher.updateLenPrefixed(null_ptr.description);
    } else {
        hasher.update(&.{0});
    }
}

fn hashDynamicToolEntry(alloc: Allocator, hasher: *BufferedSha256, tool: stream_provider.DynamicFunctionTool) Allocator.Error!void {
    const canonical_schema = try canonicalJsonAlloc(alloc, tool.input_schema);
    defer alloc.free(canonical_schema);
    hasher.update("dynamic\x00");
    hasher.updateLenPrefixed(tool.name);
    hasher.updateLenPrefixed(tool.description);
    hasher.updateLenPrefixed(canonical_schema);
}

fn containsName(names: []const []const u8, needle: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, needle)) return true;
    }
    return false;
}

fn findDynamicToolMut(tools: []stream_provider.DynamicFunctionTool, name: []const u8) ?*stream_provider.DynamicFunctionTool {
    for (tools) |*tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

fn findDynamicToolConst(tools: []const stream_provider.DynamicFunctionTool, name: []const u8) ?stream_provider.DynamicFunctionTool {
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

fn findFrozenDynamicTool(tools: []const FrozenDynamicTool, name: []const u8) ?FrozenDynamicTool {
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

fn eqlFunctionSchema(a: model_tool_schema.FunctionSchema, b: model_tool_schema.FunctionSchema) bool {
    return std.mem.eql(u8, a.name, b.name) and
        std.mem.eql(u8, a.description, b.description) and
        eqlObjectSchema(a.input_schema, b.input_schema);
}

fn eqlObjectSchema(a: model_tool_schema.ObjectSchema, b: model_tool_schema.ObjectSchema) bool {
    if (a.additional_properties != b.additional_properties or
        a.min_properties != b.min_properties or
        a.max_properties != b.max_properties or
        a.properties.len != b.properties.len or
        a.required.len != b.required.len or
        a.one_of.len != b.one_of.len)
    {
        return false;
    }
    if (a.properties.ptr != b.properties.ptr) {
        for (a.properties, b.properties) |pa, pb| {
            if (!eqlProperty(pa, pb)) return false;
        }
    }
    if (a.required.ptr != b.required.ptr) {
        for (a.required, b.required) |ra, rb| {
            if (!std.mem.eql(u8, ra, rb)) return false;
        }
    }
    if (a.one_of.ptr != b.one_of.ptr) {
        for (a.one_of, b.one_of) |oa, ob| {
            if (!eqlObjectSchema(oa, ob)) return false;
        }
    }
    return true;
}

fn eqlProperty(a: model_tool_schema.Property, b: model_tool_schema.Property) bool {
    if (a.json_type != b.json_type or
        !std.mem.eql(u8, a.name, b.name) or
        !std.mem.eql(u8, a.description, b.description))
    {
        return false;
    }
    if (a.shape != b.shape) {
        if (a.shape == null or b.shape == null) return false;
        const sa = a.shape.?.*;
        const sb = b.shape.?.*;
        if (std.meta.activeTag(sa) != std.meta.activeTag(sb)) return false;
        switch (sa) {
            .enum_values => |va| if (!eqlStringSlices(va, sb.enum_values)) return false,
            .object => |oa| if (!eqlObjectSchema(oa.*, sb.object.*)) return false,
            .array_values => |ava| {
                const avb = sb.array_values;
                if (ava.json_type != avb.json_type or !eqlStringSlices(ava.enum_values, avb.enum_values)) return false;
            },
            .array_objects => |oa| if (!eqlObjectSchema(oa.*, sb.array_objects.*)) return false,
            .array_items => |ia| if (!eqlProperty(ia.*, sb.array_items.*)) return false,
        }
    }
    if (a.bounds != b.bounds) {
        if (a.bounds == null or b.bounds == null) return false;
        if (!std.meta.eql(a.bounds.?.*, b.bounds.?.*)) return false;
    }
    if (a.nullable != b.nullable) {
        if (a.nullable == null or b.nullable == null) return false;
        if (!std.mem.eql(u8, a.nullable.?.description, b.nullable.?.description)) return false;
    }
    return true;
}

fn eqlStringSlices(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    if (a.ptr == b.ptr) return true;
    for (a, b) |sa, sb| {
        if (!std.mem.eql(u8, sa, sb)) return false;
    }
    return true;
}

fn cloneFunctionSchema(arena: Allocator, schema: model_tool_schema.FunctionSchema) Allocator.Error!model_tool_schema.FunctionSchema {
    return .{
        .name = try dupeNonEmpty(arena, schema.name),
        .description = try dupeNonEmpty(arena, schema.description),
        .input_schema = try cloneObjectSchema(arena, schema.input_schema),
        .code_result_shape = if (schema.code_result_shape) |shape| try dupeNonEmpty(arena, shape) else null,
    };
}

fn cloneObjectSchema(arena: Allocator, schema: model_tool_schema.ObjectSchema) Allocator.Error!model_tool_schema.ObjectSchema {
    const props = if (schema.properties.len == 0) &.{} else blk: {
        const out = try arena.alloc(model_tool_schema.Property, schema.properties.len);
        for (schema.properties, out) |prop, *dest| dest.* = try cloneProperty(arena, prop);
        break :blk out;
    };
    const req = try cloneStringSlice(arena, schema.required);
    const one_of = if (schema.one_of.len == 0) &.{} else blk: {
        const out = try arena.alloc(model_tool_schema.ObjectSchema, schema.one_of.len);
        for (schema.one_of, out) |branch, *dest| dest.* = try cloneObjectSchema(arena, branch);
        break :blk out;
    };
    return .{
        .properties = props,
        .required = req,
        .additional_properties = schema.additional_properties,
        .min_properties = schema.min_properties,
        .max_properties = schema.max_properties,
        .one_of = one_of,
    };
}

fn cloneProperty(arena: Allocator, prop: model_tool_schema.Property) Allocator.Error!model_tool_schema.Property {
    const shape_copy = if (prop.shape) |shape_ptr| blk: {
        const ShapeType = @TypeOf(shape_ptr.*);
        const copy = try arena.create(ShapeType);
        copy.* = switch (shape_ptr.*) {
            .enum_values => |vals| .{ .enum_values = try cloneStringSlice(arena, vals) },
            .object => |obj_ptr| obj: {
                const cloned = try arena.create(model_tool_schema.ObjectSchema);
                cloned.* = try cloneObjectSchema(arena, obj_ptr.*);
                break :obj .{ .object = cloned };
            },
            .array_values => |av| .{ .array_values = .{
                .json_type = av.json_type,
                .enum_values = try cloneStringSlice(arena, av.enum_values),
            } },
            .array_objects => |obj_ptr| obj: {
                const cloned = try arena.create(model_tool_schema.ObjectSchema);
                cloned.* = try cloneObjectSchema(arena, obj_ptr.*);
                break :obj .{ .array_objects = cloned };
            },
            .array_items => |item_ptr| item: {
                const cloned = try arena.create(model_tool_schema.Property);
                cloned.* = try cloneProperty(arena, item_ptr.*);
                break :item .{ .array_items = cloned };
            },
        };
        break :blk copy;
    } else null;

    const bounds_copy = if (prop.bounds) |bounds_ptr| blk: {
        const copy = try arena.create(@TypeOf(bounds_ptr.*));
        copy.* = bounds_ptr.*;
        break :blk copy;
    } else null;

    const nullable_copy = if (prop.nullable) |null_ptr| blk: {
        const copy = try arena.create(@TypeOf(null_ptr.*));
        copy.* = .{ .description = try dupeNonEmpty(arena, null_ptr.description) };
        break :blk copy;
    } else null;

    return .{
        .name = try dupeNonEmpty(arena, prop.name),
        .description = try dupeNonEmpty(arena, prop.description),
        .shape = shape_copy,
        .bounds = bounds_copy,
        .nullable = nullable_copy,
        .json_type = prop.json_type,
    };
}

fn dupeNonEmpty(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (text.len == 0) return "";
    return arena.dupe(u8, text);
}

fn cloneStringSlice(arena: Allocator, values: []const []const u8) Allocator.Error![]const []const u8 {
    if (values.len == 0) return &.{};
    const out = try arena.alloc([]const u8, values.len);
    for (values, out) |v, *dest| dest.* = try dupeNonEmpty(arena, v);
    return out;
}

test "assembly fingerprint is deterministic 16-hex, canonicalizes JSON key order, and preserves tool order" {
    const alloc = std.testing.allocator;
    const schema_a = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"type":"object","properties":{"z":{"type":"string"},"a":{"type":"integer"}},"required":["z","a"]}
    , .{});
    defer schema_a.deinit();
    const schema_b = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"required":["z","a"],"properties":{"a":{"type":"integer"},"z":{"type":"string"}},"type":"object"}
    , .{});
    defer schema_b.deinit();
    const schema_reordered_array = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"required":["a","z"],"properties":{"a":{"type":"integer"},"z":{"type":"string"}},"type":"object"}
    , .{});
    defer schema_reordered_array.deinit();

    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "exact system prompt" }};
    const dyn_a = [_]stream_provider.DynamicFunctionTool{
        .{ .name = "mcp_alpha", .description = "Alpha", .input_schema = schema_a.value, .unavailable = false },
        .{ .name = "mcp_beta", .description = "Beta", .input_schema = schema_a.value, .unavailable = false },
    };
    const dyn_b = [_]stream_provider.DynamicFunctionTool{
        .{ .name = "mcp_alpha", .description = "Alpha", .input_schema = schema_b.value, .unavailable = true },
        .{ .name = "mcp_beta", .description = "Beta", .input_schema = schema_b.value, .unavailable = false },
    };
    const dyn_reordered_tools = [_]stream_provider.DynamicFunctionTool{
        .{ .name = "mcp_beta", .description = "Beta", .input_schema = schema_a.value },
        .{ .name = "mcp_alpha", .description = "Alpha", .input_schema = schema_a.value },
    };
    const dyn_reordered_array = [_]stream_provider.DynamicFunctionTool{
        .{ .name = "mcp_alpha", .description = "Alpha", .input_schema = schema_reordered_array.value },
        .{ .name = "mcp_beta", .description = "Beta", .input_schema = schema_a.value },
    };

    const req_a: stream_provider.RequestData = .{
        .model = "deepseek/v4.1",
        .instructions = &instructions,
        .messages = &.{},
        .tools = .{ .selected_dynamic = &dyn_a },
        .tool_choice = .auto,
        .provider_options = .{},
    };
    var req_b = req_a;
    req_b.tools.selected_dynamic = &dyn_b;
    var req_reordered_tools = req_a;
    req_reordered_tools.tools.selected_dynamic = &dyn_reordered_tools;
    var req_reordered_array = req_a;
    req_reordered_array.tools.selected_dynamic = &dyn_reordered_array;

    const fp_a = try compute(alloc, req_a);
    const fp_b = try compute(alloc, req_b);
    const fp_reordered_tools = try compute(alloc, req_reordered_tools);
    const fp_reordered_array = try compute(alloc, req_reordered_array);

    try std.testing.expectEqual(@as(usize, 16), fp_a.hex.len);
    for (fp_a.hex) |ch| try std.testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
    // Canonical JSON key ordering + runtime-only `unavailable` flag produce identical fingerprints.
    try std.testing.expectEqualStrings(&fp_a.hex, &fp_b.hex);
    try std.testing.expectEqualStrings(&fp_a.system_hex, &fp_b.system_hex);
    try std.testing.expectEqualStrings(&fp_a.tools_hex, &fp_b.tools_hex);
    // Reordering tools[] changes tools_hash and combined fingerprint, not system_hash.
    try std.testing.expectEqualStrings(&fp_a.system_hex, &fp_reordered_tools.system_hex);
    try std.testing.expect(!std.mem.eql(u8, &fp_a.tools_hex, &fp_reordered_tools.tools_hex));
    try std.testing.expect(!std.mem.eql(u8, &fp_a.hex, &fp_reordered_tools.hex));
    // Reordering JSON array elements inside input_schema changes tools_hash.
    try std.testing.expect(!std.mem.eql(u8, &fp_a.tools_hex, &fp_reordered_array.tools_hex));
}

test "assembly fingerprint distinguishes system_changed vs tools_changed and resets only on compaction or model switch" {
    const alloc = std.testing.allocator;
    const sys_1 = [_]types.ChatMessage{.{ .role = .system, .content = "system v1" }};
    const sys_2 = [_]types.ChatMessage{.{ .role = .system, .content = "system v2" }};
    const fn_1 = [_]model_tool_schema.FunctionSchema{.{ .name = "read_file", .description = "Read a file." }};
    const fn_2 = [_]model_tool_schema.FunctionSchema{.{ .name = "read_file", .description = "Read a file (mutated)." }};

    const fp_base = try compute(alloc, .{
        .model = "m1",
        .instructions = &sys_1,
        .messages = &.{},
        .tools = .{ .advertised_names = &.{"read_file"}, .advertised_functions = &fn_1 },
        .tool_choice = .auto,
        .provider_options = .{},
    });
    const fp_sys_drift = try compute(alloc, .{
        .model = "m1",
        .instructions = &sys_2,
        .messages = &.{},
        .tools = .{ .advertised_names = &.{"read_file"}, .advertised_functions = &fn_1 },
        .tool_choice = .auto,
        .provider_options = .{},
    });
    const fp_tools_drift = try compute(alloc, .{
        .model = "m1",
        .instructions = &sys_1,
        .messages = &.{},
        .tools = .{ .advertised_names = &.{"read_file"}, .advertised_functions = &fn_2 },
        .tool_choice = .auto,
        .provider_options = .{},
    });

    var audit: ?WindowAudit = null;
    defer if (audit) |*a| a.deinit();

    const key_w0: WindowKey = .{ .provider = "deepseek", .model = "m1", .compaction_count = 0 };
    const obs1 = try WindowAudit.observe(&audit, key_w0, fp_base, true, .{});
    try std.testing.expect(obs1.window_reset);
    try std.testing.expectEqual(ResetReason.initial, obs1.reset_reason);
    try std.testing.expect(!obs1.system_changed and !obs1.tools_changed);

    // Same window, identical fingerprint.
    const obs2 = try WindowAudit.observe(&audit, key_w0, fp_base, true, .{});
    try std.testing.expect(!obs2.window_reset);
    try std.testing.expect(!obs2.system_changed and !obs2.tools_changed);
    try std.testing.expectEqual(@as(u64, 2), obs2.request_index_in_window);
    try std.testing.expectEqual(@as(u64, 0), obs2.window_drift_count);

    // Mid-window system drift.
    const obs3 = try WindowAudit.observe(&audit, key_w0, fp_sys_drift, true, .{});
    try std.testing.expect(!obs3.window_reset);
    try std.testing.expect(obs3.system_changed);
    try std.testing.expect(!obs3.tools_changed);
    try std.testing.expectEqual(@as(u64, 1), obs3.window_drift_count);

    // Mid-window tools drift.
    const obs4 = try WindowAudit.observe(&audit, key_w0, fp_tools_drift, true, .{});
    try std.testing.expect(!obs4.window_reset);
    try std.testing.expect(!obs4.system_changed);
    try std.testing.expect(obs4.tools_changed);
    try std.testing.expectEqual(@as(u64, 2), obs4.window_drift_count);

    // Compaction boundary cleanly resets baseline.
    const key_w1: WindowKey = .{ .provider = "deepseek", .model = "m1", .compaction_count = 1 };
    const obs5 = try WindowAudit.observe(&audit, key_w1, fp_tools_drift, true, .{});
    try std.testing.expect(obs5.window_reset);
    try std.testing.expectEqual(ResetReason.compaction_boundary, obs5.reset_reason);
    try std.testing.expect(!obs5.system_changed and !obs5.tools_changed);
    try std.testing.expectEqual(@as(u64, 0), obs5.window_drift_count);

    // Model switch cleanly resets baseline.
    const key_m2: WindowKey = .{ .provider = "deepseek", .model = "m2", .compaction_count = 1 };
    const obs6 = try WindowAudit.observe(&audit, key_m2, fp_sys_drift, true, .{});
    try std.testing.expect(obs6.window_reset);
    try std.testing.expectEqual(ResetReason.provider_or_model_switch, obs6.reset_reason);
    try std.testing.expect(!obs6.system_changed and !obs6.tools_changed);
}

test "provisional tools baseline on vision:required or choice:none promotes cleanly without false drift while still catching system drift" {
    const alloc = std.testing.allocator;
    const sys_1 = [_]types.ChatMessage{.{ .role = .system, .content = "system v1" }};
    const sys_2 = [_]types.ChatMessage{.{ .role = .system, .content = "system v2" }};
    const fn_1 = [_]model_tool_schema.FunctionSchema{.{ .name = "read_file", .description = "Read a file." }};
    const fn_2 = [_]model_tool_schema.FunctionSchema{.{ .name = "write_file", .description = "Write a file." }};

    const fp_narrow = try compute(alloc, .{
        .model = "m1",
        .instructions = &sys_1,
        .messages = &.{},
        .tools = .{ .advertised_names = &.{"read_file"}, .advertised_functions = &fn_1 },
        .tool_choice = .none,
        .provider_options = .{},
    });
    const fp_normal = try compute(alloc, .{
        .model = "m1",
        .instructions = &sys_1,
        .messages = &.{},
        .tools = .{ .advertised_names = &.{"read_file"}, .advertised_functions = &fn_1 },
        .tool_choice = .auto,
        .provider_options = .{},
    });
    const fp_normal_sys_drift = try compute(alloc, .{
        .model = "m1",
        .instructions = &sys_2,
        .messages = &.{},
        .tools = .{ .advertised_names = &.{"read_file"}, .advertised_functions = &fn_1 },
        .tool_choice = .auto,
        .provider_options = .{},
    });
    const fp_normal_tools_drift = try compute(alloc, .{
        .model = "m1",
        .instructions = &sys_1,
        .messages = &.{},
        .tools = .{ .advertised_names = &.{"write_file"}, .advertised_functions = &fn_2 },
        .tool_choice = .auto,
        .provider_options = .{},
    });

    // Case A: provisional Request 1 -> normal Request 2 promotes tools baseline cleanly.
    var audit: ?WindowAudit = null;
    defer if (audit) |*a| a.deinit();
    const key: WindowKey = .{ .provider = "deepseek", .model = "m1", .compaction_count = 0 };

    const obs1 = try WindowAudit.observe(&audit, key, fp_narrow, false, .{});
    try std.testing.expect(obs1.window_reset);
    try std.testing.expect(audit.?.provisional_tools_baseline);

    const obs2 = try WindowAudit.observe(&audit, key, fp_normal, true, .{});
    try std.testing.expect(!obs2.window_reset);
    try std.testing.expect(!obs2.system_changed);
    try std.testing.expect(!obs2.tools_changed);
    try std.testing.expect(!audit.?.provisional_tools_baseline);
    try std.testing.expectEqual(@as(u64, 0), obs2.window_drift_count);
    try std.testing.expectEqualStrings(&fp_normal.hex, &obs2.baseline.hex);

    // Subsequent normal request matches promoted baseline with zero drift.
    const obs3 = try WindowAudit.observe(&audit, key, fp_normal, true, .{});
    try std.testing.expect(!obs3.system_changed and !obs3.tools_changed);
    try std.testing.expectEqual(@as(u64, 0), obs3.window_drift_count);

    // Real tools drift after promotion IS caught.
    const obs4 = try WindowAudit.observe(&audit, key, fp_normal_tools_drift, true, .{});
    try std.testing.expect(obs4.tools_changed);
    try std.testing.expectEqual(@as(u64, 1), obs4.window_drift_count);

    // Case B: system drift on the promotion step is still caught.
    var audit_b: ?WindowAudit = null;
    defer if (audit_b) |*a| a.deinit();
    _ = try WindowAudit.observe(&audit_b, key, fp_narrow, false, .{});
    const obs_sys = try WindowAudit.observe(&audit_b, key, fp_normal_sys_drift, true, .{});
    try std.testing.expect(obs_sys.system_changed);
    try std.testing.expect(!obs_sys.tools_changed);
    try std.testing.expectEqual(@as(u64, 1), obs_sys.window_drift_count);
}

test "compute ignores unadvertised functions when advertised_names is empty and recordDeferredTools returns strictly newly added names" {
    const alloc = std.testing.allocator;
    const sys = [_]types.ChatMessage{.{ .role = .system, .content = "sys" }};
    const fn_unused = [_]model_tool_schema.FunctionSchema{.{ .name = "read_file", .description = "Unused" }};

    const fp_empty = try compute(alloc, .{
        .model = "m1",
        .instructions = &sys,
        .messages = &.{},
        .tools = .{},
        .tool_choice = .auto,
        .provider_options = .{},
    });
    const fp_unadvertised = try compute(alloc, .{
        .model = "m1",
        .instructions = &sys,
        .messages = &.{},
        .tools = .{ .advertised_names = &.{}, .advertised_functions = &fn_unused },
        .tool_choice = .auto,
        .provider_options = .{},
    });
    try std.testing.expectEqualStrings(&fp_empty.hex, &fp_unadvertised.hex);
    try std.testing.expectEqual(@as(usize, 0), fp_unadvertised.tool_count);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    var audit = try WindowAudit.init(.{ .provider = "p", .model = "m", .compaction_count = 0 }, fp_empty, false);
    defer audit.deinit();
    const first = try audit.recordDeferredTools(scratch, &.{"write_file"});
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqualStrings("write_file", first[0]);
    const second = try audit.recordDeferredTools(scratch, &.{ "write_file", "edit_file" });
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expectEqualStrings("edit_file", second[0]);
    const third = try audit.recordDeferredTools(scratch, &.{ "write_file", "edit_file" });
    try std.testing.expectEqual(@as(usize, 0), third.len);
}

test "frozen tool window preserves exact declarations and reports removed/deferred tools cleanly" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();

    const builtin_tools = @import("../../../builtins/tools.zig");
    const initial_names = [_][]const u8{ "read_file", "edit_file" };
    const initial_funcs = [_]model_tool_schema.FunctionSchema{
        builtin_tools.read_file.model_schema,
        builtin_tools.edit_file.model_schema,
    };

    var frozen = try FrozenToolWindow.init(
        .{ .provider = "local", .model = "m1", .compaction_count = 0 },
        .{
            .advertised_names = &initial_names,
            .advertised_functions = &initial_funcs,
        },
    );
    defer frozen.deinit();

    // Unchanged selection leaves candidate slice pointers untouched.
    var unchanged: stream_provider.ToolSelection = .{
        .advertised_names = &initial_names,
        .advertised_functions = &initial_funcs,
    };
    const no_change = try frozen.applyToToolSelection(scratch, &unchanged, &initial_names);
    try std.testing.expect(!no_change.enforced);
    try std.testing.expectEqual(@as([*]const model_tool_schema.FunctionSchema, &initial_funcs), unchanged.advertised_functions.ptr);

    // Mid-window removal of edit_file + addition of write_file stays frozen.
    const mutated_names = [_][]const u8{ "read_file", "write_file" };
    const mutated_funcs = [_]model_tool_schema.FunctionSchema{
        builtin_tools.read_file.model_schema,
        builtin_tools.write_file.model_schema,
    };
    var candidate: stream_provider.ToolSelection = .{
        .advertised_names = &mutated_names,
        .advertised_functions = &mutated_funcs,
    };
    const enforced = try frozen.applyToToolSelection(scratch, &candidate, &mutated_names);
    try std.testing.expect(enforced.enforced);
    try std.testing.expectEqual(@as(usize, 2), candidate.advertised_names.len);
    try std.testing.expectEqualStrings("read_file", candidate.advertised_names[0]);
    try std.testing.expectEqualStrings("edit_file", candidate.advertised_names[1]);
    try std.testing.expectEqual(@as(usize, 1), enforced.removed_names.len);
    try std.testing.expectEqualStrings("edit_file", enforced.removed_names[0]);
    try std.testing.expectEqual(@as(usize, 1), enforced.deferred_added_names.len);
    try std.testing.expectEqualStrings("write_file", enforced.deferred_added_names[0]);
    try std.testing.expect(isUnavailableFrozenTool(enforced.removed_names, "edit_file"));
    try std.testing.expect(!isUnavailableFrozenTool(enforced.removed_names, "read_file"));
}
