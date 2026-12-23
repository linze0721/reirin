//! Per-session visual store: the authoritative scene, state, revision, and
//! bound data snapshots of every visual in one session.
//!
//! Scenes and states are kept as validated JSON text so records are cheap to
//! copy onto the wire and into session restore files. Every mutation builds
//! the new text first and swaps it in only on success, so a rejected update
//! leaves the record untouched. Scripted visuals reduce through an injected
//! `SandboxRunner`; this file never imports the sandbox itself.

const std = @import("std");
const schema = @import("schema.zig");
const snapshot = @import("snapshot.zig");
const raster_mod = @import("raster.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Diagnostic = schema.Diagnostic;

pub const max_visuals = 64;
pub const max_id_bytes = 128;
pub const max_text_bytes = 4096;
pub const max_scene_bytes = 2 * 1024 * 1024;
pub const max_state_bytes = 2 * 1024 * 1024;
pub const max_script_bytes = 64 * 1024;
pub const min_tick_ms = 50;
pub const max_tick_ms = 60_000;
const export_version = 1;

pub const StoreError = error{
    OutOfMemory,
    UnknownVisual,
    DuplicateVisual,
    TooManyVisuals,
    VisualClosed,
    StaleRevision,
    NoSandbox,
};

pub const SandboxMode = enum { init, reduce, view };

/// `ctx.query(source, opts)` for scripts, bound to one visual's snapshots.
pub const QueryHook = struct {
    snapshots: *const snapshot.SnapshotSet,

    /// Never fails except on allocation: unknown sources and bad options
    /// come back as `{"error":"..."}`. Caller frees with `alloc`.
    pub fn queryJson(self: QueryHook, alloc: Allocator, source: []const u8, opts_json: []const u8) Allocator.Error![]u8 {
        return self.snapshots.queryJsonSource(alloc, source, opts_json);
    }
};

pub const SandboxRequest = struct {
    source: []const u8,
    mode: SandboxMode,
    /// `{}` when the visual has no state yet.
    state_json: []const u8,
    /// `{}` for init; `{"type":event,"payload":...}` for reduce.
    event_json: []const u8,
    /// Session-wide shared state JSON object (`{}` when empty).
    shared_state_json: []const u8 = "{}",
    query: QueryHook,
};

pub const SandboxOutput = union(enum) {
    /// `{"state":...,"scene":...}`, owned by the allocator passed to `eval_fn`.
    ok: []u8,
    /// Script failure message, owned by the allocator passed to `eval_fn`.
    err: []u8,
};

pub const SandboxRunner = struct {
    ctx: ?*anyopaque,
    eval_fn: *const fn (ctx: ?*anyopaque, alloc: Allocator, req: SandboxRequest) Allocator.Error!SandboxOutput,

    fn eval(r: SandboxRunner, alloc: Allocator, req: SandboxRequest) Allocator.Error!SandboxOutput {
        return r.eval_fn(r.ctx, alloc, req);
    }
};

/// All strings are owned by the store allocator.
pub const VisualRecord = struct {
    visual_id: []u8,
    title: []u8,
    summary: []u8,
    placement: schema.Placement,
    mode: schema.Mode,
    state_rev: u64,
    has_script: bool,
    closed: bool,
    streaming: bool = false,
    user_interacted: bool = false,
    uses_shared: bool = false,
    tick_ms: ?u64,
    tick_count: u64 = 0,
    next_tick_ms: i64 = 0,
    interaction_id: ?[]u8,
    scene_json: []u8,
    state_json: []u8,
    script_source: ?[]u8,
    snapshots: snapshot.SnapshotSet,

    fn destroy(rec: *VisualRecord, gpa: Allocator) void {
        gpa.free(rec.visual_id);
        gpa.free(rec.title);
        gpa.free(rec.summary);
        if (rec.interaction_id) |id| gpa.free(id);
        gpa.free(rec.scene_json);
        gpa.free(rec.state_json);
        if (rec.script_source) |s| gpa.free(s);
        rec.snapshots.deinit(gpa);
        gpa.destroy(rec);
    }

    /// Writes the record's wire fields into an object the caller has begun:
    /// `visual_id`, `title`, `summary`, `placement`, `mode`, `state_rev`,
    /// `has_script`, `closed`, optional `tick_ms` and `interaction_id`,
    /// `scene`, `state`, and `data_sources`.
    pub fn writeFields(rec: *const VisualRecord, jw: *std.json.Stringify) std.json.Stringify.Error!void {
        try jw.objectField("visual_id");
        try jw.write(rec.visual_id);
        try jw.objectField("title");
        try jw.write(rec.title);
        try jw.objectField("summary");
        try jw.write(rec.summary);
        try jw.objectField("placement");
        try jw.write(rec.placement.wireName());
        try jw.objectField("mode");
        try jw.write(rec.mode.wireName());
        try jw.objectField("state_rev");
        try jw.write(rec.state_rev);
        try jw.objectField("has_script");
        try jw.write(rec.has_script);
        try jw.objectField("closed");
        try jw.write(rec.closed);
        if (rec.streaming) {
            try jw.objectField("streaming");
            try jw.write(true);
        }
        if (rec.uses_shared) {
            try jw.objectField("uses_shared");
            try jw.write(true);
        }
        if (rec.tick_ms) |t| {
            try jw.objectField("tick_ms");
            try jw.write(t);
        }
        if (rec.interaction_id) |id| {
            try jw.objectField("interaction_id");
            try jw.write(id);
        }
        try jw.objectField("scene");
        try writeRaw(jw, rec.scene_json);
        try jw.objectField("state");
        try writeRaw(jw, rec.state_json);
        try jw.objectField("data_sources");
        try jw.write(rec.snapshots.names());
    }
};

fn writeRaw(jw: *std.json.Stringify, json: []const u8) std.json.Stringify.Error!void {
    try jw.beginWriteRaw();
    try jw.writer.writeAll(json);
    jw.endWriteRaw();
}

pub const NamedSnapshot = struct {
    alias: []const u8,
    snapshot: *snapshot.DataSnapshot,
};

pub const CreateParams = struct {
    visual_id: []const u8,
    title: []const u8,
    summary: []const u8 = "",
    placement: schema.Placement = .inline_card,
    mode: schema.Mode = .passive,
    /// Required unless `script` builds the scene in `init`.
    scene: ?Value = null,
    state: ?Value = null,
    script: ?[]const u8 = null,
    tick_ms: ?u64 = null,
    interaction_id: ?[]const u8 = null,
    /// Ownership moves to the store once `create` is called, whatever the outcome.
    sources: []const NamedSnapshot = &.{},
};

/// Replaces only the fields given. A new `script` re-runs `init`.
pub const UpdateParams = struct {
    title: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    placement: ?schema.Placement = null,
    mode: ?schema.Mode = null,
    scene: ?Value = null,
    state: ?Value = null,
    script: ?[]const u8 = null,
    tick_ms: ?u64 = null,
    base_rev: ?u64 = null,
};

pub const DispatchParams = struct {
    event: []const u8,
    payload: ?Value = null,
    base_rev: ?u64 = null,
};

/// `ok` borrows the record until the next store mutation; a rejection's
/// diagnostic is owned by the caller.
pub const Outcome = union(enum) {
    ok: *const VisualRecord,
    rejected: Diagnostic,

    pub fn deinit(o: Outcome, gpa: Allocator) void {
        if (o == .rejected) o.rejected.deinit(gpa);
    }
};

pub const VisualStore = struct {
    gpa: Allocator,
    runner: ?SandboxRunner = null,
    records: std.StringHashMapUnmanaged(*VisualRecord) = .empty,
    /// Session-wide shared state JSON object (`null` means `{}`).
    shared_state_json: ?[]u8 = null,
    /// Bumped whenever `shared_state_json` changes so callers know whether to
    /// propagate updates to subscribed visuals.
    shared_rev: u64 = 0,

    pub fn init(gpa: Allocator, runner: ?SandboxRunner) VisualStore {
        return .{ .gpa = gpa, .runner = runner };
    }

    pub fn deinit(store: *VisualStore) void {
        var it = store.records.valueIterator();
        while (it.next()) |rec| rec.*.destroy(store.gpa);
        store.records.deinit(store.gpa);
        if (store.shared_state_json) |s| store.gpa.free(s);
        store.* = undefined;
    }

    pub fn sharedStateJson(store: *const VisualStore) []const u8 {
        return store.shared_state_json orelse "{}";
    }

    pub fn get(store: *const VisualStore, visual_id: []const u8) ?*const VisualRecord {
        return store.records.get(visual_id);
    }

    /// Records sorted by `visual_id`; caller frees the slice.
    pub fn list(store: *const VisualStore, alloc: Allocator) Allocator.Error![]*const VisualRecord {
        const out = try alloc.alloc(*const VisualRecord, store.records.count());
        var it = store.records.valueIterator();
        var i: usize = 0;
        while (it.next()) |rec| : (i += 1) out[i] = rec.*;
        std.mem.sort(*const VisualRecord, out, {}, struct {
            fn lessThan(_: void, a: *const VisualRecord, b: *const VisualRecord) bool {
                return std.mem.order(u8, a.visual_id, b.visual_id) == .lt;
            }
        }.lessThan);
        return out;
    }

    pub fn create(store: *VisualStore, params: CreateParams) StoreError!Outcome {
        var sources_owned = true;
        defer if (sources_owned) for (params.sources) |s| s.snapshot.destroy(store.gpa);
        if (store.records.get(params.visual_id)) |existing| {
            // Finalizing a visual that was progressively streamed upgrades it in place
            // without losing user-interacted state or triggering DuplicateVisual.
            if (existing.streaming and !existing.closed) {
                sources_owned = false;
                return store.upgradeStreamingRecord(existing, params);
            }
            return error.DuplicateVisual;
        }
        if (store.records.count() >= max_visuals) return error.TooManyVisuals;
        if (try checkMeta(store.gpa, params.visual_id, params.title, params.summary, params.interaction_id)) |diag| return .{ .rejected = diag };
        if (params.script != null and store.runner == null) return error.NoSandbox;
        if (try checkScriptFields(store.gpa, params.script, params.tick_ms, params.scene == null)) |diag| return .{ .rejected = diag };

        const rec = try store.gpa.create(VisualRecord);
        rec.* = .{
            .visual_id = &.{},
            .title = &.{},
            .summary = &.{},
            .placement = params.placement,
            .mode = params.mode,
            .state_rev = 1,
            .has_script = params.script != null,
            .closed = false,
            .tick_ms = params.tick_ms,
            .interaction_id = null,
            .scene_json = &.{},
            .state_json = &.{},
            .script_source = null,
            .snapshots = .{},
        };
        var keep = false;
        defer if (!keep) rec.destroy(store.gpa);
        sources_owned = false;
        for (params.sources, 0..) |s, i| {
            rec.snapshots.add(store.gpa, s.alias, s.snapshot) catch |err| {
                for (params.sources[i..]) |rest| rest.snapshot.destroy(store.gpa);
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.DuplicateSource => .{ .rejected = try Diagnostic.init(store.gpa, "$.sources", "duplicate data source alias \"{s}\"", .{s.alias}) },
                    error.TooManySources => .{ .rejected = try Diagnostic.init(store.gpa, "$.sources", "at most {d} data sources per visual", .{snapshot.max_sources}) },
                    error.InvalidAlias => .{ .rejected = try Diagnostic.init(store.gpa, "$.sources", "data source alias must be 1 to 128 bytes", .{}) },
                };
            };
        }

        var next = switch (try store.buildContent(rec, params.scene, params.state, params.script, null)) {
            .ok => |c| c,
            .rejected => |diag| return .{ .rejected = diag },
        };
        defer next.deinit(store.gpa);
        rec.visual_id = try store.gpa.dupe(u8, params.visual_id);
        rec.title = try store.gpa.dupe(u8, params.title);
        rec.summary = try store.gpa.dupe(u8, params.summary);
        if (params.interaction_id) |id| rec.interaction_id = try store.gpa.dupe(u8, id);
        if (params.script) |s| rec.script_source = try store.gpa.dupe(u8, s);
        try store.records.ensureUnusedCapacity(store.gpa, 1);
        next.install(store.gpa, rec);
        if (next.shared_patch_json) |patch_json| try store.applySharedPatchJson(patch_json);
        store.records.putAssumeCapacityNoClobber(rec.visual_id, rec);
        keep = true;
        return .{ .ok = rec };
    }

    fn upgradeStreamingRecord(store: *VisualStore, rec: *VisualRecord, params: CreateParams) StoreError!Outcome {
        var sources_owned = true;
        defer if (sources_owned) for (params.sources) |s| s.snapshot.destroy(store.gpa);
        if (try checkMeta(store.gpa, params.visual_id, params.title, params.summary, params.interaction_id)) |diag| return .{ .rejected = diag };
        if (params.script != null and store.runner == null) return error.NoSandbox;
        if (try checkScriptFields(store.gpa, params.script, params.tick_ms, params.scene == null)) |diag| return .{ .rejected = diag };

        var staged_snapshots: snapshot.SnapshotSet = .{};
        defer staged_snapshots.deinit(store.gpa);
        sources_owned = false;
        for (params.sources, 0..) |s, i| {
            if (rec.snapshots.entries.contains(s.alias)) {
                for (params.sources[i..]) |rest| rest.snapshot.destroy(store.gpa);
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.sources", "duplicate data source alias \"{s}\"", .{s.alias}) };
            }
            if (rec.snapshots.entries.count() + staged_snapshots.entries.count() >= snapshot.max_sources) {
                for (params.sources[i..]) |rest| rest.snapshot.destroy(store.gpa);
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.sources", "at most {d} data sources per visual", .{snapshot.max_sources}) };
            }
            staged_snapshots.add(store.gpa, s.alias, s.snapshot) catch |err| {
                for (params.sources[i..]) |rest| rest.snapshot.destroy(store.gpa);
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.DuplicateSource => .{ .rejected = try Diagnostic.init(store.gpa, "$.sources", "duplicate data source alias \"{s}\"", .{s.alias}) },
                    error.TooManySources => .{ .rejected = try Diagnostic.init(store.gpa, "$.sources", "at most {d} data sources per visual", .{snapshot.max_sources}) },
                    error.InvalidAlias => .{ .rejected = try Diagnostic.init(store.gpa, "$.sources", "data source alias must be 1 to 128 bytes", .{}) },
                };
            };
        }

        var eval_rec = rec.*;
        if (rec.snapshots.entries.count() == 0) {
            eval_rec.snapshots = staged_snapshots;
        }
        var next = switch (try store.buildStreamingPreservingContent(&eval_rec, params.scene, params.state, params.script)) {
            .ok => |c| c,
            .rejected => |diag| return .{ .rejected = diag },
        };
        defer next.deinit(store.gpa);

        const title = try store.gpa.dupe(u8, params.title);
        errdefer store.gpa.free(title);
        const summary = try store.gpa.dupe(u8, params.summary);
        errdefer store.gpa.free(summary);
        const script = if (params.script) |s| try store.gpa.dupe(u8, s) else null;
        errdefer if (script) |s| store.gpa.free(s);
        const interaction_id = if (params.interaction_id) |id| try store.gpa.dupe(u8, id) else null;
        errdefer if (interaction_id) |id| store.gpa.free(id);

        if (staged_snapshots.entries.count() > 0) {
            if (rec.snapshots.entries.count() == 0) {
                rec.snapshots = staged_snapshots;
                staged_snapshots = .{};
            } else {
                try rec.snapshots.entries.ensureUnusedCapacity(store.gpa, staged_snapshots.entries.count());
                var it = staged_snapshots.entries.iterator();
                while (it.next()) |entry| {
                    rec.snapshots.entries.putAssumeCapacityNoClobber(entry.key_ptr.*, entry.value_ptr.*);
                }
                staged_snapshots.entries.clearAndFree(store.gpa);
            }
        }

        replace(store.gpa, &rec.title, title);
        replace(store.gpa, &rec.summary, summary);
        if (interaction_id) |id| {
            if (rec.interaction_id) |old| store.gpa.free(old);
            rec.interaction_id = id;
        }
        if (script) |s| {
            if (rec.script_source) |old| store.gpa.free(old);
            rec.script_source = s;
            rec.has_script = true;
        } else if (params.scene != null) {
            if (rec.script_source) |old| store.gpa.free(old);
            rec.script_source = null;
            rec.has_script = false;
        }
        rec.placement = params.placement;
        rec.mode = params.mode;
        rec.tick_ms = params.tick_ms;
        rec.streaming = false;
        next.install(store.gpa, rec);
        if (next.shared_patch_json) |patch_json| try store.applySharedPatchJson(patch_json);
        rec.state_rev += 1;
        return .{ .ok = rec };
    }

    pub const StreamingParams = struct {
        visual_id: []const u8,
        title: []const u8,
        summary: []const u8 = "",
        placement: schema.Placement = .inline_card,
        mode: schema.Mode = .interactive,
        scene: ?Value = null,
        state: ?Value = null,
        script: ?[]const u8 = null,
        tick_ms: ?u64 = null,
        complete: bool = false,
    };

    /// Progressively creates or updates a streaming visual in place while
    /// preserving any user-interacted state across incoming chunks and completion.
    pub fn upsertStreaming(store: *VisualStore, params: StreamingParams) StoreError!Outcome {
        if (store.records.get(params.visual_id)) |rec| {
            if (rec.closed) return error.VisualClosed;
            const title_val = if (params.title.len > 0) params.title else rec.title;
            const summary_val = if (params.summary.len > 0) params.summary else rec.summary;
            if (try checkMeta(store.gpa, params.visual_id, title_val, summary_val, null)) |diag| return .{ .rejected = diag };
            if (params.script != null and store.runner == null) return error.NoSandbox;
            const eff_tick = if (params.script != null or rec.has_script) params.tick_ms orelse rec.tick_ms else null;
            if (eff_tick) |t| if (t < min_tick_ms or t > max_tick_ms) {
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.tick_ms", "\"tick_ms\" must be between {d} and {d}", .{ min_tick_ms, max_tick_ms }) };
            };

            var next: Content = .{};
            defer next.deinit(store.gpa);
            if (params.script != null or params.scene != null or params.state != null) {
                next = switch (try store.buildStreamingPreservingContent(rec, params.scene, params.state, params.script)) {
                    .ok => |c| c,
                    .rejected => |diag| return .{ .rejected = diag },
                };
            }

            const title = if (params.title.len > 0 and !std.mem.eql(u8, params.title, rec.title)) try store.gpa.dupe(u8, params.title) else null;
            errdefer if (title) |t| store.gpa.free(t);
            const summary = if (params.summary.len > 0 and !std.mem.eql(u8, params.summary, rec.summary)) try store.gpa.dupe(u8, params.summary) else null;
            errdefer if (summary) |s| store.gpa.free(s);
            const script = if (params.script) |s| try store.gpa.dupe(u8, s) else null;

            const scene_same = if (next.scene_json) |sj| std.mem.eql(u8, sj, rec.scene_json) else true;
            const state_same = if (next.state_json) |st| std.mem.eql(u8, st, rec.state_json) else true;
            const streaming_same = (rec.streaming == !params.complete);
            const meta_same = title == null and summary == null and rec.placement == params.placement and rec.mode == params.mode and rec.tick_ms == eff_tick;

            if (title) |t| replace(store.gpa, &rec.title, t);
            if (summary) |s| replace(store.gpa, &rec.summary, s);
            if (script) |s| {
                if (rec.script_source) |old| store.gpa.free(old);
                rec.script_source = s;
                rec.has_script = true;
            }
            rec.placement = params.placement;
            rec.mode = params.mode;
            rec.tick_ms = eff_tick;
            rec.streaming = !params.complete;
            next.install(store.gpa, rec);
            if (next.shared_patch_json) |patch_json| try store.applySharedPatchJson(patch_json);
            if (!scene_same or !state_same or !streaming_same or !meta_same) {
                rec.state_rev += 1;
            }
            return .{ .ok = rec };
        }

        const effective_title = if (params.title.len > 0) params.title else params.visual_id;
        const effective_tick = if (params.script != null) params.tick_ms else null;
        var placeholder_arena: std.heap.ArenaAllocator = .init(store.gpa);
        defer placeholder_arena.deinit();
        const fallback_scene: ?Value = if (params.scene == null and params.script == null)
            std.json.parseFromSliceLeaky(Value, placeholder_arena.allocator(), "{\"type\":\"text\",\"id\":\"__streaming\",\"text\":\"…\",\"tone\":\"muted\"}", .{}) catch return error.OutOfMemory
        else
            params.scene;

        const created = try store.create(.{
            .visual_id = params.visual_id,
            .title = effective_title,
            .summary = params.summary,
            .placement = params.placement,
            .mode = params.mode,
            .scene = fallback_scene,
            .state = params.state,
            .script = params.script,
            .tick_ms = effective_tick,
        });
        if (created == .ok) {
            if (store.records.get(params.visual_id)) |rec| {
                rec.streaming = !params.complete;
            }
        }
        return created;
    }

    fn buildStreamingPreservingContent(store: *VisualStore, rec: *const VisualRecord, scene: ?Value, state: ?Value, script: ?[]const u8) StoreError!ContentOutcome {
        if (script) |source| {
            // Preserve live state once the user has interacted or ticks have advanced,
            // or when the same script already initialized and no new seed `state` arrived.
            const same_script = rec.has_script and rec.script_source != null and std.mem.eql(u8, rec.script_source.?, source);
            const keep_state = rec.user_interacted or rec.tick_count > 0 or (same_script and state == null);
            if (keep_state) {
                return store.runScript(rec, source, .view, rec.state_json, "{}");
            }
            const seed = if (state) |s| try encodeCapped(store.gpa, s, max_state_bytes) orelse
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.state", "state exceeds {d} bytes", .{max_state_bytes}) } else null;
            defer if (seed) |s| store.gpa.free(s);
            return store.runScript(rec, source, .init, seed orelse "{}", "{}");
        }
        var next: Content = .{};
        errdefer next.deinit(store.gpa);
        if (scene) |s| {
            if (rec.user_interacted) {
                // Re-apply user-mutated control values, active tabs, and collapse open
                // states onto matching nodes in the incoming scene.
                var arena_state: std.heap.ArenaAllocator = .init(store.gpa);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var copy = schema.cloneValue(arena, s) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooDeep => return .{ .rejected = try Diagnostic.init(store.gpa, "$", "scene nesting exceeds limit", .{}) },
                };
                if (rec.state_json.len > 2) {
                    const existing_state = try parseStored(arena, rec.state_json);
                    if (existing_state == .object) {
                        var it = existing_state.object.iterator();
                        while (it.next()) |entry| {
                            if (schema.findControlPtr(&copy, entry.key_ptr.*)) |control| {
                                if (!schema.isSecretControl(control.*)) {
                                    if (control.get("kind")) |k| if (k == .string and std.mem.eql(u8, k.string, "stepper")) {
                                        try control.put(arena, "step", entry.value_ptr.*);
                                    } else {
                                        try control.put(arena, "value", entry.value_ptr.*);
                                    };
                                }
                            }
                        }
                    }
                }
                if (rec.scene_json.len > 2) {
                    const existing_scene = try parseStored(arena, rec.scene_json);
                    try preserveSceneInteractiveState(arena, existing_scene, &copy, 0);
                }
                next.scene_json = switch (try encodeScene(store.gpa, copy)) {
                    .ok => |text| text,
                    .rejected => |diag| return .{ .rejected = diag },
                };
            } else {
                next.scene_json = switch (try encodeScene(store.gpa, s)) {
                    .ok => |text| text,
                    .rejected => |diag| return .{ .rejected = diag },
                };
            }
        }
        if (state != null and !rec.user_interacted) {
            if (state.? != .object) return .{ .rejected = try Diagnostic.init(store.gpa, "$.state", "\"state\" must be an object", .{}) };
            next.state_json = try encodeCapped(store.gpa, state.?, max_state_bytes) orelse
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.state", "state exceeds {d} bytes", .{max_state_bytes}) };
        }
        return .{ .ok = next };
    }

    pub fn update(store: *VisualStore, visual_id: []const u8, params: UpdateParams) StoreError!Outcome {
        const rec = try store.open(visual_id, params.base_rev);
        if (try checkMeta(store.gpa, visual_id, params.title orelse rec.title, params.summary orelse rec.summary, null)) |diag| return .{ .rejected = diag };
        if (params.script != null and store.runner == null) return error.NoSandbox;
        const scripted = params.script != null or (rec.has_script and params.scene == null);
        if (try checkScriptFields(store.gpa, if (scripted) params.script orelse rec.script_source else null, params.tick_ms, false)) |diag| return .{ .rejected = diag };

        var next: Content = .{};
        defer next.deinit(store.gpa);
        if (params.script != null or params.scene != null or params.state != null) {
            next = switch (try store.buildContent(rec, params.scene, params.state, params.script, rec)) {
                .ok => |c| c,
                .rejected => |diag| return .{ .rejected = diag },
            };
        }
        const title = if (params.title) |t| try store.gpa.dupe(u8, t) else null;
        errdefer if (title) |t| store.gpa.free(t);
        const summary = if (params.summary) |s| try store.gpa.dupe(u8, s) else null;
        errdefer if (summary) |s| store.gpa.free(s);
        const script = if (params.script) |s| try store.gpa.dupe(u8, s) else null;

        if (title) |t| replace(store.gpa, &rec.title, t);
        if (summary) |s| replace(store.gpa, &rec.summary, s);
        if (script) |s| {
            if (rec.script_source) |old| store.gpa.free(old);
            rec.script_source = s;
            rec.has_script = true;
        } else if (params.scene != null and params.script == null and rec.has_script) {
            // An explicit scene without a script turns the visual declarative.
            if (rec.script_source) |old| store.gpa.free(old);
            rec.script_source = null;
            rec.has_script = false;
            rec.tick_ms = null;
        }
        if (params.placement) |p| rec.placement = p;
        if (params.mode) |m| rec.mode = m;
        if (params.tick_ms) |t| rec.tick_ms = t;
        rec.streaming = false;
        next.install(store.gpa, rec);
        if (next.shared_patch_json) |patch_json| try store.applySharedPatchJson(patch_json);
        rec.state_rev += 1;
        return .{ .ok = rec };
    }

    /// Apply `ops` (an array of patch operations) to the scene and state.
    pub fn patch(store: *VisualStore, visual_id: []const u8, ops: Value, base_rev: ?u64) StoreError!Outcome {
        const rec = try store.open(visual_id, base_rev);
        var arena_state: std.heap.ArenaAllocator = .init(store.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var scene = try parseStored(arena, rec.scene_json);
        var state = try parseStored(arena, rec.state_json);
        const result = try schema.applyPatchOps(arena, &scene, &state, ops);
        if (result.diagnostic) |diag| return .{ .rejected = try Diagnostic.init(store.gpa, diag.path, "{s}", .{diag.message}) };
        var next: Content = .{};
        defer next.deinit(store.gpa);
        if (result.scene_changed) {
            schema.stripSecretValues(&scene);
            next.scene_json = try encodeCapped(store.gpa, scene, max_scene_bytes) orelse
                return .{ .rejected = try Diagnostic.init(store.gpa, "$", "patched scene exceeds {d} bytes", .{max_scene_bytes}) };
        }
        if (result.state_changed) {
            next.state_json = try encodeCapped(store.gpa, state, max_state_bytes) orelse
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.state", "patched state exceeds {d} bytes", .{max_state_bytes}) };
        }
        next.install(store.gpa, rec);
        rec.state_rev += 1;
        return .{ .ok = rec };
    }

    pub fn close(store: *VisualStore, visual_id: []const u8) StoreError!*const VisualRecord {
        const rec = store.records.get(visual_id) orelse return error.UnknownVisual;
        if (!rec.closed) {
            rec.closed = true;
            rec.streaming = false;
            rec.state_rev += 1;
        }
        return rec;
    }

    /// Clears `streaming` on any visual left streaming when a turn ends,
    /// cancels, or fails so clients never get stuck on a "Streaming" badge.
    pub fn finalizeAllStreaming(store: *VisualStore, alloc: Allocator) Allocator.Error![]*const VisualRecord {
        var settled: std.ArrayList(*const VisualRecord) = .empty;
        errdefer settled.deinit(alloc);
        var it = store.records.valueIterator();
        while (it.next()) |rec_ptr| {
            const rec = rec_ptr.*;
            if (rec.streaming) {
                rec.streaming = false;
                rec.state_rev += 1;
                try settled.append(alloc, rec);
            }
        }
        return settled.toOwnedSlice(alloc);
    }

    /// Run the script's `reduce` for scripted visuals; declarative visuals
    /// fold `payload.control_id` + `payload.value` into the control and
    /// state (never for secret inputs) and merge `payload.state` into state.
    pub fn dispatch(store: *VisualStore, visual_id: []const u8, params: DispatchParams) StoreError!Outcome {
        const rec = try store.open(visual_id, params.base_rev);
        if (params.event.len == 0 or params.event.len > max_id_bytes) {
            return .{ .rejected = try Diagnostic.init(store.gpa, "$.event", "\"event\" must be 1 to {d} bytes", .{max_id_bytes}) };
        }
        var next: Content = .{};
        defer next.deinit(store.gpa);
        if (rec.has_script) {
            const event_json = try std.json.Stringify.valueAlloc(store.gpa, .{ .type = params.event, .payload = params.payload orelse .null }, .{});
            defer store.gpa.free(event_json);
            next = switch (try store.runScript(rec, rec.script_source.?, .reduce, rec.state_json, event_json)) {
                .ok => |c| c,
                .rejected => |diag| return .{ .rejected = diag },
            };
        } else {
            next = switch (try store.reduceDeclarative(rec, params.event, params.payload)) {
                .ok => |c| c,
                .rejected => |diag| return .{ .rejected = diag },
            };
        }
        next.install(store.gpa, rec);
        if (next.shared_patch_json) |patch_json| try store.applySharedPatchJson(patch_json);
        if (!std.mem.eql(u8, params.event, "tick")) {
            rec.user_interacted = true;
        }
        rec.state_rev += 1;
        return .{ .ok = rec };
    }

    /// Re-renders every other open scripted visual that reads session shared
    /// state after `shared_state_json` changed. Caller owns the returned slice.
    pub fn propagateShared(store: *VisualStore, alloc: Allocator, exclude_visual_id: ?[]const u8) Allocator.Error![]*const VisualRecord {
        if (store.runner == null) return alloc.alloc(*const VisualRecord, 0);
        const all = try store.list(alloc);
        defer alloc.free(all);
        var updated: std.ArrayList(*const VisualRecord) = .empty;
        errdefer updated.deinit(alloc);
        for (all) |const_rec| {
            if (exclude_visual_id) |ex| if (std.mem.eql(u8, const_rec.visual_id, ex)) continue;
            if (const_rec.closed or !const_rec.has_script or !const_rec.uses_shared) continue;
            const rec = store.records.get(const_rec.visual_id) orelse continue;
            var next = switch (store.runScript(rec, rec.script_source.?, .view, rec.state_json, "{}") catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            }) {
                .ok => |c| c,
                .rejected => |diag| {
                    diag.deinit(store.gpa);
                    continue;
                },
            };
            defer next.deinit(store.gpa);
            const changed = if (next.scene_json) |sj| !std.mem.eql(u8, sj, rec.scene_json) else false;
            next.install(store.gpa, rec);
            if (changed) {
                rec.state_rev += 1;
                try updated.append(alloc, rec);
            }
        }
        return updated.toOwnedSlice(alloc);
    }

    /// Active tick interval for `rec`, or `null` when closed, non-scripted,
    /// or paused (`state.playing == false` or `state.paused == true`).
    /// Honors a dynamic `state.tick_ms` override clamped to `[min_tick_ms, max_tick_ms]`.
    pub fn effectiveTickMs(store: *const VisualStore, rec: *const VisualRecord) ?u64 {
        if (rec.closed or !rec.has_script or store.runner == null) return null;
        var base = rec.tick_ms;
        var arena_state: std.heap.ArenaAllocator = .init(store.gpa);
        defer arena_state.deinit();
        if (std.json.parseFromSliceLeaky(Value, arena_state.allocator(), rec.state_json, .{})) |state_val| {
            if (state_val == .object) {
                if (state_val.object.get("playing")) |p| if (p == .bool and !p.bool) return null;
                if (state_val.object.get("paused")) |p| if (p == .bool and p.bool) return null;
                if (state_val.object.get("tick_ms")) |tm| {
                    if (tm == .null) return null;
                    if (tm == .integer) {
                        if (tm.integer <= 0) return null;
                        base = std.math.clamp(@as(u64, @intCast(tm.integer)), min_tick_ms, max_tick_ms);
                    }
                }
            }
        } else |_| {}
        return base;
    }

    /// Earliest epoch timestamp (ms) at which any active visual is due to tick,
    /// or `null` when no visuals are actively ticking.
    pub fn nextTickDeadlineMs(store: *VisualStore, now_ms: i64) ?i64 {
        var earliest: ?i64 = null;
        var it = store.records.valueIterator();
        while (it.next()) |rec_ptr| {
            const rec = rec_ptr.*;
            const interval = store.effectiveTickMs(rec) orelse continue;
            if (rec.next_tick_ms == 0) {
                rec.next_tick_ms = now_ms + @as(i64, @intCast(interval));
            }
            if (earliest == null or rec.next_tick_ms < earliest.?) {
                earliest = rec.next_tick_ms;
            }
        }
        return earliest;
    }

    /// Dispatches `"tick"` with `{"dt_ms": interval, "tick": count}` for every
    /// active visual whose tick deadline is `<= now_ms`, returning all updated
    /// records (including any shared-state subscribers). Caller owns the slice.
    pub fn tickDue(store: *VisualStore, alloc: Allocator, now_ms: i64) Allocator.Error![]*const VisualRecord {
        const all = try store.list(alloc);
        defer alloc.free(all);
        var updated: std.ArrayList(*const VisualRecord) = .empty;
        errdefer updated.deinit(alloc);
        var shared_changed = false;

        for (all) |const_rec| {
            const rec = store.records.get(const_rec.visual_id) orelse continue;
            const interval = store.effectiveTickMs(rec) orelse {
                rec.next_tick_ms = 0;
                continue;
            };
            if (rec.next_tick_ms == 0) {
                rec.next_tick_ms = now_ms + @as(i64, @intCast(interval));
                continue;
            }
            if (now_ms < rec.next_tick_ms) continue;

            const prev_shared_rev = store.shared_rev;
            rec.tick_count += 1;
            var payload_arena: std.heap.ArenaAllocator = .init(alloc);
            defer payload_arena.deinit();
            var payload_obj: std.json.ObjectMap = .empty;
            try payload_obj.put(payload_arena.allocator(), "dt_ms", .{ .integer = @intCast(interval) });
            try payload_obj.put(payload_arena.allocator(), "tick", .{ .integer = @intCast(rec.tick_count) });

            const outcome = store.dispatch(rec.visual_id, .{
                .event = "tick",
                .payload = .{ .object = payload_obj },
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    rec.next_tick_ms = now_ms + @as(i64, @intCast(interval));
                    continue;
                },
            };
            switch (outcome) {
                .ok => |updated_rec| {
                    try updated.append(alloc, updated_rec);
                    if (store.shared_rev != prev_shared_rev) shared_changed = true;
                },
                .rejected => |diag| diag.deinit(store.gpa),
            }
            const next_interval = store.effectiveTickMs(rec) orelse {
                rec.next_tick_ms = 0;
                continue;
            };
            rec.next_tick_ms = now_ms + @as(i64, @intCast(next_interval));
        }

        if (shared_changed) {
            const propagated = try store.propagateShared(alloc, null);
            defer alloc.free(propagated);
            for (propagated) |p| {
                var already = false;
                for (updated.items) |u| if (std.mem.eql(u8, u.visual_id, p.visual_id)) {
                    already = true;
                    break;
                };
                if (!already) try updated.append(alloc, p);
            }
        }
        return updated.toOwnedSlice(alloc);
    }

    fn applySharedPatchJson(store: *VisualStore, patch_json: []const u8) Allocator.Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(store.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const patch_val = std.json.parseFromSliceLeaky(Value, arena, patch_json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        if (patch_val != .object or patch_val.object.count() == 0) return;
        var current = try parseStored(arena, store.sharedStateJson());
        schema.mergePatch(arena, &current, patch_val) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooDeep => return,
        };
        const encoded = (try encodeCapped(store.gpa, current, max_state_bytes)) orelse return;
        if (store.shared_state_json) |old| store.gpa.free(old);
        store.shared_state_json = encoded;
        store.shared_rev += 1;
    }

    pub fn query(store: *const VisualStore, alloc: Allocator, visual_id: []const u8, req: snapshot.QueryRequest) error{ OutOfMemory, UnknownVisual, UnknownSource }!snapshot.QueryResult {
        const rec = store.records.get(visual_id) orelse return error.UnknownVisual;
        return rec.snapshots.query(alloc, req);
    }

    pub const RasterRequest = struct {
        node_id: []const u8,
        width_px: u32,
        height_px: u32,
        theme: raster_mod.Theme = .light,
        encoding: raster_mod.Encoding = .png,
        image_id: u32 = 1,
    };

    /// Render the node `node_id` of the current scene; caller owns the bytes.
    pub fn raster(store: *const VisualStore, alloc: Allocator, visual_id: []const u8, req: RasterRequest) (raster_mod.RenderError || error{ UnknownVisual, UnknownNode })![]u8 {
        const rec = store.records.get(visual_id) orelse return error.UnknownVisual;
        var arena_state: std.heap.ArenaAllocator = .init(alloc);
        defer arena_state.deinit();
        const scene = try parseStored(arena_state.allocator(), rec.scene_json);
        const node = schema.findNodeById(scene, req.node_id) orelse return error.UnknownNode;
        return raster_mod.rasterize(alloc, node, req.width_px, req.height_px, req.theme, req.encoding, req.image_id);
    }

    /// Every record with its snapshots' rows, for session restore.
    pub fn exportStateJson(store: *const VisualStore, alloc: Allocator) Allocator.Error![]u8 {
        const records = try store.list(alloc);
        defer alloc.free(records);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        writeExport(&jw, records, store.shared_state_json) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    /// Add every visual in an export; existing ids are left alone.
    pub fn importStateJson(store: *VisualStore, json: []const u8) error{ OutOfMemory, InvalidExport, TooManyVisuals }!void {
        var arena_state: std.heap.ArenaAllocator = .init(store.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const doc = std.json.parseFromSliceLeaky(Value, arena, json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidExport,
        };
        if (doc != .object) return error.InvalidExport;
        const version = doc.object.get("version") orelse return error.InvalidExport;
        if (version != .integer or version.integer != export_version) return error.InvalidExport;
        if (doc.object.get("shared_state")) |ss| {
            if (ss != .object) return error.InvalidExport;
            const encoded = (try encodeCapped(store.gpa, ss, max_state_bytes)) orelse return error.InvalidExport;
            if (store.shared_state_json) |old| store.gpa.free(old);
            store.shared_state_json = encoded;
        }
        const visuals = doc.object.get("visuals") orelse return error.InvalidExport;
        if (visuals != .array) return error.InvalidExport;
        for (visuals.array.items) |item| {
            const rec = try store.decodeRecord(item);
            if (store.records.contains(rec.visual_id) or store.records.count() >= max_visuals) {
                const full = !store.records.contains(rec.visual_id);
                rec.destroy(store.gpa);
                if (full) return error.TooManyVisuals;
                continue;
            }
            store.records.put(store.gpa, rec.visual_id, rec) catch |err| {
                rec.destroy(store.gpa);
                return err;
            };
        }
    }

    fn open(store: *VisualStore, visual_id: []const u8, base_rev: ?u64) StoreError!*VisualRecord {
        const rec = store.records.get(visual_id) orelse return error.UnknownVisual;
        if (rec.closed) return error.VisualClosed;
        if (base_rev) |rev| if (rev != rec.state_rev) return error.StaleRevision;
        return rec;
    }

    const ContentOutcome = union(enum) { ok: Content, rejected: Diagnostic };

    /// Validated scene and state text for create or update. With a script,
    /// `init` builds both (seeded by `state` when given).
    fn buildContent(store: *VisualStore, rec: *const VisualRecord, scene: ?Value, state: ?Value, script: ?[]const u8, current: ?*const VisualRecord) StoreError!ContentOutcome {
        if (script) |source| {
            const seed = if (state) |s| try encodeCapped(store.gpa, s, max_state_bytes) orelse
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.state", "state exceeds {d} bytes", .{max_state_bytes}) } else null;
            defer if (seed) |s| store.gpa.free(s);
            return store.runScript(rec, source, .init, seed orelse "{}", "{}");
        }
        var next: Content = .{};
        errdefer next.deinit(store.gpa);
        if (scene) |s| {
            next.scene_json = switch (try encodeScene(store.gpa, s)) {
                .ok => |text| text,
                .rejected => |diag| return .{ .rejected = diag },
            };
        } else if (current == null) {
            return .{ .rejected = try Diagnostic.init(store.gpa, "$.scene", "missing required \"scene\" (or a \"script\" whose init returns one)", .{}) };
        }
        if (state) |s| {
            if (s != .object) return .{ .rejected = try Diagnostic.init(store.gpa, "$.state", "\"state\" must be an object", .{}) };
            next.state_json = try encodeCapped(store.gpa, s, max_state_bytes) orelse
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.state", "state exceeds {d} bytes", .{max_state_bytes}) };
        } else if (current == null) {
            next.state_json = try store.gpa.dupe(u8, "{}");
        }
        return .{ .ok = next };
    }

    fn runScript(store: *VisualStore, rec: *const VisualRecord, source: []const u8, mode: SandboxMode, state_json: []const u8, event_json: []const u8) StoreError!ContentOutcome {
        const runner = store.runner orelse return error.NoSandbox;
        const output = try runner.eval(store.gpa, .{
            .source = source,
            .mode = mode,
            .state_json = state_json,
            .event_json = event_json,
            .shared_state_json = store.sharedStateJson(),
            .query = .{ .snapshots = &rec.snapshots },
        });
        switch (output) {
            .err => |message| {
                defer store.gpa.free(message);
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.script", "script {s} failed: {s}", .{ @tagName(mode), message }) };
            },
            .ok => |json| {
                defer store.gpa.free(json);
                var arena_state: std.heap.ArenaAllocator = .init(store.gpa);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                const value = std.json.parseFromSliceLeaky(Value, arena, json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .rejected = try Diagnostic.init(store.gpa, "$.script", "script output is not valid JSON", .{}) },
                };
                const obj = if (value == .object) value.object else return .{ .rejected = try Diagnostic.init(store.gpa, "$.script", "script must return {{\"state\": object, \"scene\": SceneNode}}", .{}) };
                const scene = obj.get("scene") orelse
                    return .{ .rejected = try Diagnostic.init(store.gpa, "$.script", "view(state, ctx) must return a scene", .{}) };
                const state = obj.get("state") orelse Value{ .object = .empty };
                if (state != .object) return .{ .rejected = try Diagnostic.init(store.gpa, "$.script", "script state must be an object", .{}) };
                var next: Content = .{};
                errdefer next.deinit(store.gpa);
                next.scene_json = switch (try encodeScene(store.gpa, scene)) {
                    .ok => |text| text,
                    .rejected => |diag| {
                        defer diag.deinit(store.gpa);
                        return .{ .rejected = try Diagnostic.init(store.gpa, diag.path, "script view returned an invalid scene: {s}", .{diag.message}) };
                    },
                };
                next.state_json = try encodeCapped(store.gpa, state, max_state_bytes) orelse
                    return .{ .rejected = try Diagnostic.init(store.gpa, "$.script", "script state exceeds {d} bytes", .{max_state_bytes}) };
                if (obj.get("uses_shared")) |us| if (us == .bool and us.bool) {
                    next.uses_shared = true;
                };
                if (obj.get("shared_patch")) |sp| if (sp == .object and sp.object.count() > 0) {
                    next.uses_shared = true;
                    next.shared_patch_json = try encodeCapped(store.gpa, sp, max_state_bytes) orelse
                        return .{ .rejected = try Diagnostic.init(store.gpa, "$.script", "shared state patch exceeds {d} bytes", .{max_state_bytes}) };
                };
                return .{ .ok = next };
            },
        }
    }

    fn reduceDeclarative(store: *VisualStore, rec: *const VisualRecord, event: []const u8, payload: ?Value) StoreError!ContentOutcome {
        const p = payload orelse return .{ .ok = .{} };
        if (p != .object) return .{ .ok = .{} };
        var arena_state: std.heap.ArenaAllocator = .init(store.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var scene = try parseStored(arena, rec.scene_json);
        var state = try parseStored(arena, rec.state_json);
        var scene_changed = false;
        var state_changed = false;
        var shared_patch_json: ?[]u8 = null;
        errdefer if (shared_patch_json) |sp| store.gpa.free(sp);

        if (std.mem.eql(u8, event, "tab_select")) {
            const target_id = if (p.object.get("node_id") orelse p.object.get("control_id")) |v| if (v == .string) v.string else null else null;
            const tab_val = if (p.object.get("value")) |v| if (v == .string) v.string else null else null;
            if (target_id != null and tab_val != null) {
                if (findNodePtrById(&scene, target_id.?, 0)) |node_ptr| {
                    if (node_ptr.* == .object) {
                        if (node_ptr.object.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, "tabs")) {
                            try node_ptr.object.put(arena, "active", .{ .string = try arena.dupe(u8, tab_val.?) });
                            scene_changed = true;
                        };
                    }
                }
            }
        } else if (std.mem.eql(u8, event, "collapse_toggle")) {
            const target_id = if (p.object.get("node_id") orelse p.object.get("control_id")) |v| if (v == .string) v.string else null else null;
            if (target_id) |tid| {
                if (findNodePtrById(&scene, tid, 0)) |node_ptr| {
                    if (node_ptr.* == .object) {
                        if (node_ptr.object.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, "collapse")) {
                            const next_open: bool = if (p.object.get("value")) |v|
                                (if (v == .bool) v.bool else !(if (node_ptr.object.get("open")) |o| (o == .bool and o.bool) else false))
                            else
                                !(if (node_ptr.object.get("open")) |o| (o == .bool and o.bool) else false);
                            try node_ptr.object.put(arena, "open", .{ .bool = next_open });
                            scene_changed = true;
                        };
                    }
                }
            }
        } else if (p.object.get("control_id")) |cid| {
            if (cid != .string) return .{ .rejected = try Diagnostic.init(store.gpa, "$.payload.control_id", "\"control_id\" must be a string", .{}) };
            const control = schema.findControlPtr(&scene, cid.string) orelse
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.payload.control_id", "no control has id \"{s}\"", .{cid.string}) };
            if (!schema.isSecretControl(control.*)) {
                if (p.object.get("value")) |raw| {
                    const value = schema.cloneValue(arena, raw) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.TooDeep => return .{ .rejected = try Diagnostic.init(store.gpa, "$.payload.value", "value nesting is too deep", .{}) },
                    };
                    if (control.get("kind")) |k| if (k == .string and std.mem.eql(u8, k.string, "stepper")) {
                        try control.put(arena, "step", value);
                    } else {
                        try control.put(arena, "value", value);
                    };
                    try state.object.put(arena, cid.string, value);
                    scene_changed = true;
                    state_changed = true;
                }
            }
        }
        if (p.object.get("state")) |patch_val| {
            if (patch_val != .object) return .{ .rejected = try Diagnostic.init(store.gpa, "$.payload.state", "\"state\" must be an object merge patch", .{}) };
            schema.mergePatch(arena, &state, patch_val) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooDeep => return .{ .rejected = try Diagnostic.init(store.gpa, "$.payload.state", "state nesting is too deep", .{}) },
            };
            state_changed = true;
        }
        if (p.object.get("shared")) |shared_val| {
            if (shared_val != .object) return .{ .rejected = try Diagnostic.init(store.gpa, "$.payload.shared", "\"shared\" must be an object merge patch", .{}) };
            shared_patch_json = try encodeCapped(store.gpa, shared_val, max_state_bytes) orelse
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.payload.shared", "shared state exceeds {d} bytes", .{max_state_bytes}) };
        }

        var next: Content = .{ .shared_patch_json = shared_patch_json };
        shared_patch_json = null;
        errdefer next.deinit(store.gpa);
        if (scene_changed) {
            next.scene_json = switch (try encodeScene(store.gpa, scene)) {
                .ok => |text| text,
                .rejected => |diag| return .{ .rejected = diag },
            };
        }
        if (state_changed) {
            next.state_json = try encodeCapped(store.gpa, state, max_state_bytes) orelse
                return .{ .rejected = try Diagnostic.init(store.gpa, "$.state", "state exceeds {d} bytes", .{max_state_bytes}) };
        }
        return .{ .ok = next };
    }

    fn decodeRecord(store: *VisualStore, item: Value) error{ OutOfMemory, InvalidExport }!*VisualRecord {
        if (item != .object) return error.InvalidExport;
        const obj = item.object;
        const gpa = store.gpa;
        const rec = try gpa.create(VisualRecord);
        rec.* = .{
            .visual_id = &.{},
            .title = &.{},
            .summary = &.{},
            .placement = .inline_card,
            .mode = .passive,
            .state_rev = 0,
            .has_script = false,
            .closed = false,
            .tick_ms = null,
            .interaction_id = null,
            .scene_json = &.{},
            .state_json = &.{},
            .script_source = null,
            .snapshots = .{},
        };
        errdefer rec.destroy(gpa);
        rec.visual_id = try gpa.dupe(u8, try exportString(obj, "visual_id"));
        rec.title = try gpa.dupe(u8, try exportString(obj, "title"));
        rec.summary = try gpa.dupe(u8, try exportString(obj, "summary"));
        rec.placement = schema.Placement.parse(try exportString(obj, "placement")) orelse return error.InvalidExport;
        rec.mode = schema.Mode.parse(try exportString(obj, "mode")) orelse return error.InvalidExport;
        rec.state_rev = try exportU64(obj.get("state_rev") orelse return error.InvalidExport);
        rec.closed = try exportBool(obj, "closed");
        if (obj.get("uses_shared")) |us| if (us == .bool) {
            rec.uses_shared = us.bool;
        };
        if (obj.get("tick_ms")) |t| rec.tick_ms = try exportU64(t);
        if (obj.get("interaction_id")) |id| {
            if (id != .string) return error.InvalidExport;
            rec.interaction_id = try gpa.dupe(u8, id.string);
        }
        if (obj.get("script")) |s| {
            if (s != .string) return error.InvalidExport;
            rec.script_source = try gpa.dupe(u8, s.string);
            rec.has_script = true;
        }
        if (try exportBool(obj, "has_script") != rec.has_script) return error.InvalidExport;
        const scene = obj.get("scene") orelse return error.InvalidExport;
        rec.scene_json = switch (try encodeScene(gpa, scene)) {
            .ok => |text| text,
            .rejected => |diag| {
                diag.deinit(gpa);
                return error.InvalidExport;
            },
        };
        const state = obj.get("state") orelse return error.InvalidExport;
        if (state != .object) return error.InvalidExport;
        rec.state_json = try encodeCapped(gpa, state, max_state_bytes) orelse return error.InvalidExport;
        if (obj.get("snapshots")) |snaps| {
            if (snaps != .object) return error.InvalidExport;
            var it = snaps.object.iterator();
            while (it.next()) |entry| {
                const rows = entry.value_ptr.*;
                if (rows != .array) return error.InvalidExport;
                const snap = snapshot.DataSnapshot.fromValue(gpa, rows) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidExport,
                };
                rec.snapshots.add(gpa, entry.key_ptr.*, snap) catch |err| {
                    snap.destroy(gpa);
                    return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => error.InvalidExport,
                    };
                };
            }
        }
        return rec;
    }
};

/// New scene and state text; null keeps the current value.
const Content = struct {
    scene_json: ?[]u8 = null,
    state_json: ?[]u8 = null,
    shared_patch_json: ?[]u8 = null,
    uses_shared: bool = false,

    fn deinit(c: *Content, gpa: Allocator) void {
        if (c.scene_json) |s| gpa.free(s);
        if (c.state_json) |s| gpa.free(s);
        if (c.shared_patch_json) |s| gpa.free(s);
        c.* = .{};
    }

    /// Moves the text into `rec`, freeing what it replaces.
    fn install(c: *Content, gpa: Allocator, rec: *VisualRecord) void {
        if (c.scene_json) |s| replace(gpa, &rec.scene_json, s);
        if (c.state_json) |s| replace(gpa, &rec.state_json, s);
        if (c.uses_shared) rec.uses_shared = true;
        c.scene_json = null;
        c.state_json = null;
    }
};

fn findNodePtrById(node: *Value, target_id: []const u8, depth: usize) ?*Value {
    if (depth > schema.max_depth or node.* != .object) return null;
    if (node.object.get("id")) |id| if (id == .string and std.mem.eql(u8, id.string, target_id)) return node;
    if (node.object.getPtr("children")) |kids| if (kids.* == .array) {
        for (kids.array.items) |*child| {
            if (findNodePtrById(child, target_id, depth + 1)) |found| return found;
        }
    };
    inline for (.{ "primary", "secondary", "content" }) |k| {
        if (node.object.getPtr(k)) |child| {
            if (findNodePtrById(child, target_id, depth + 1)) |found| return found;
        }
    }
    if (node.object.getPtr("tabs")) |tabs| if (tabs.* == .array) {
        for (tabs.array.items) |*tab| {
            if (tab.* == .object) {
                if (tab.object.getPtr("content")) |child| {
                    if (findNodePtrById(child, target_id, depth + 1)) |found| return found;
                }
            }
        }
    };
    return null;
}

fn preserveSceneInteractiveState(arena: Allocator, old_node: Value, new_root: *Value, depth: usize) Allocator.Error!void {
    if (depth > schema.max_depth or old_node != .object) return;
    const obj = old_node.object;
    if (obj.get("type")) |t| if (t == .string) {
        if (obj.get("id")) |id_val| if (id_val == .string and id_val.string.len > 0) {
            if (std.mem.eql(u8, t.string, "tabs")) {
                if (obj.get("active")) |active_val| if (active_val == .string) {
                    if (findNodePtrById(new_root, id_val.string, 0)) |target| {
                        if (target.* == .object) {
                            if (target.object.get("type")) |tt| if (tt == .string and std.mem.eql(u8, tt.string, "tabs")) {
                                if (target.object.get("tabs")) |tabs_val| if (tabs_val == .array) {
                                    for (tabs_val.array.items) |tab| {
                                        if (tab == .object) {
                                            if (tab.object.get("id")) |tid| if (tid == .string and std.mem.eql(u8, tid.string, active_val.string)) {
                                                try target.object.put(arena, "active", .{ .string = try arena.dupe(u8, active_val.string) });
                                                break;
                                            };
                                        }
                                    }
                                };
                            };
                        }
                    }
                };
            } else if (std.mem.eql(u8, t.string, "collapse")) {
                if (obj.get("open")) |open_val| if (open_val == .bool) {
                    if (findNodePtrById(new_root, id_val.string, 0)) |target| {
                        if (target.* == .object) {
                            if (target.object.get("type")) |tt| if (tt == .string and std.mem.eql(u8, tt.string, "collapse")) {
                                try target.object.put(arena, "open", .{ .bool = open_val.bool });
                            };
                        }
                    }
                };
            }
        };
    };
    if (obj.get("children")) |kids| if (kids == .array) {
        for (kids.array.items) |child| try preserveSceneInteractiveState(arena, child, new_root, depth + 1);
    };
    inline for (.{ "primary", "secondary", "content" }) |k| {
        if (obj.get(k)) |child| try preserveSceneInteractiveState(arena, child, new_root, depth + 1);
    }
    if (obj.get("tabs")) |tabs_val| if (tabs_val == .array) {
        for (tabs_val.array.items) |tab| {
            if (tab == .object) {
                if (tab.object.get("content")) |child| try preserveSceneInteractiveState(arena, child, new_root, depth + 1);
            }
        }
    };
}

fn replace(gpa: Allocator, slot: *[]u8, value: []u8) void {
    gpa.free(slot.*);
    slot.* = value;
}

fn writeExport(jw: *std.json.Stringify, records: []const *const VisualRecord, shared_state_json: ?[]const u8) std.json.Stringify.Error!void {
    try jw.beginObject();
    try jw.objectField("version");
    try jw.write(export_version);
    if (shared_state_json) |ss| {
        try jw.objectField("shared_state");
        try writeRaw(jw, ss);
    }
    try jw.objectField("visuals");
    try jw.beginArray();
    for (records) |rec| {
        try jw.beginObject();
        try rec.writeFields(jw);
        if (rec.script_source) |s| {
            try jw.objectField("script");
            try jw.write(s);
        }
        try jw.objectField("snapshots");
        try jw.beginObject();
        var it = rec.snapshots.entries.iterator();
        while (it.next()) |entry| {
            try jw.objectField(entry.key_ptr.*);
            try entry.value_ptr.*.writeRows(jw);
        }
        try jw.endObject();
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
}

fn exportString(obj: std.json.ObjectMap, key: []const u8) error{InvalidExport}![]const u8 {
    const v = obj.get(key) orelse return error.InvalidExport;
    return if (v == .string) v.string else error.InvalidExport;
}

fn exportBool(obj: std.json.ObjectMap, key: []const u8) error{InvalidExport}!bool {
    const v = obj.get(key) orelse return error.InvalidExport;
    return if (v == .bool) v.bool else error.InvalidExport;
}

fn exportU64(v: Value) error{InvalidExport}!u64 {
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else error.InvalidExport;
}

fn parseStored(arena: Allocator, json: []const u8) Allocator.Error!Value {
    return std.json.parseFromSliceLeaky(Value, arena, json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Stored text was produced by this file from validated values.
        else => unreachable,
    };
}

/// JSON text of `value`, or null when it exceeds `cap` bytes.
fn encodeCapped(gpa: Allocator, value: Value, cap: usize) Allocator.Error!?[]u8 {
    const text = try std.json.Stringify.valueAlloc(gpa, value, .{});
    if (text.len > cap) {
        gpa.free(text);
        return null;
    }
    return text;
}

const SceneText = union(enum) { ok: []u8, rejected: Diagnostic };

/// Normalize common aliases, validate, strip secret values, and encode a scene.
fn encodeScene(gpa: Allocator, scene: Value) Allocator.Error!SceneText {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var copy = schema.cloneValue(arena_state.allocator(), scene) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooDeep => return .{ .rejected = (try schema.validateScene(gpa, scene)).? },
    };
    try schema.normalizeScene(arena_state.allocator(), &copy);
    if (try schema.validateScene(gpa, copy)) |diag| return .{ .rejected = diag };
    schema.stripSecretValues(&copy);
    const text = try encodeCapped(gpa, copy, max_scene_bytes) orelse
        return .{ .rejected = try Diagnostic.init(gpa, "$", "scene exceeds {d} bytes; bind large data with a source", .{max_scene_bytes}) };
    return .{ .ok = text };
}

fn checkMeta(gpa: Allocator, visual_id: []const u8, title: []const u8, summary: []const u8, interaction_id: ?[]const u8) Allocator.Error!?Diagnostic {
    if (visual_id.len == 0 or visual_id.len > max_id_bytes) return try Diagnostic.init(gpa, "$.visual_id", "\"visual_id\" must be 1 to {d} bytes", .{max_id_bytes});
    for (visual_id) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) {
            return try Diagnostic.init(gpa, "$.visual_id", "\"visual_id\" may use only letters, digits, '-', '_', and '.'", .{});
        }
    }
    if (title.len == 0 or title.len > max_text_bytes) return try Diagnostic.init(gpa, "$.title", "\"title\" must be 1 to {d} bytes", .{max_text_bytes});
    if (summary.len > max_text_bytes) return try Diagnostic.init(gpa, "$.summary", "\"summary\" exceeds {d} bytes", .{max_text_bytes});
    if (std.mem.findScalar(u8, title, 0x1b) != null) return try Diagnostic.init(gpa, "$.title", "\"title\" contains a terminal escape sequence", .{});
    if (std.mem.findScalar(u8, summary, 0x1b) != null) return try Diagnostic.init(gpa, "$.summary", "\"summary\" contains a terminal escape sequence", .{});
    if (interaction_id) |id| if (id.len == 0 or id.len > max_id_bytes) return try Diagnostic.init(gpa, "$.interaction_id", "\"interaction_id\" must be 1 to {d} bytes", .{max_id_bytes});
    return null;
}

fn checkScriptFields(gpa: Allocator, script: ?[]const u8, tick_ms: ?u64, scene_missing: bool) Allocator.Error!?Diagnostic {
    if (script) |s| {
        if (s.len == 0 or s.len > max_script_bytes) return try Diagnostic.init(gpa, "$.script", "\"script\" must be 1 to {d} bytes", .{max_script_bytes});
    } else {
        if (tick_ms != null) return try Diagnostic.init(gpa, "$.tick_ms", "\"tick_ms\" needs a \"script\" whose reduce handles \"tick\"", .{});
        if (scene_missing) return try Diagnostic.init(gpa, "$.scene", "missing required \"scene\" (or a \"script\" whose init returns one)", .{});
    }
    if (tick_ms) |t| if (t < min_tick_ms or t > max_tick_ms) return try Diagnostic.init(gpa, "$.tick_ms", "\"tick_ms\" must be between {d} and {d}", .{ min_tick_ms, max_tick_ms });
    return null;
}

const testing = std.testing;

fn parseTest(arena: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{ .allocate = .alloc_always });
}

fn expectOk(outcome: Outcome) !*const VisualRecord {
    switch (outcome) {
        .ok => |rec| return rec,
        .rejected => |diag| {
            defer diag.deinit(testing.allocator);
            std.debug.print("rejected at {s}: {s}\n", .{ diag.path, diag.message });
            return error.TestUnexpectedResult;
        },
    }
}

/// Counter script stand-in: init seeds `n`, reduce adds one and records the
/// row count its `ctx.query` saw.
const FakeSandbox = struct {
    calls: usize = 0,

    fn eval(ctx: ?*anyopaque, alloc: Allocator, req: SandboxRequest) Allocator.Error!SandboxOutput {
        const self: *FakeSandbox = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        if (std.mem.eql(u8, req.source, "throw")) return .{ .err = try alloc.dupe(u8, "runtime: boom") };
        if (std.mem.eql(u8, req.source, "bad scene")) return .{ .ok = try alloc.dupe(u8, "{\"state\":{},\"scene\":{\"type\":\"text\",\"text\":\"x\",\"tone\":\"#fff\"}}") };
        var arena_state: std.heap.ArenaAllocator = .init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const state = std.json.parseFromSliceLeaky(Value, arena, req.state_json, .{}) catch unreachable;
        var n: i64 = if (state.object.get("n")) |v| v.integer else 0;
        if (req.mode == .reduce) n += 1;
        const q = try req.query.queryJson(alloc, "rows", "{\"limit\":1}");
        defer alloc.free(q);
        const total = std.json.parseFromSliceLeaky(Value, arena, q, .{}) catch unreachable;
        return .{ .ok = try std.fmt.allocPrint(alloc, "{{\"state\":{{\"n\":{d},\"total\":{d}}},\"scene\":{{\"type\":\"text\",\"id\":\"count\",\"text\":\"{d}\"}}}}", .{ n, total.object.get("total").?.integer, n }) };
    }

    fn runner(self: *FakeSandbox) SandboxRunner {
        return .{ .ctx = self, .eval_fn = eval };
    }
};

const declarative_scene =
    \\{"type":"stack","id":"root","children":[
    \\ {"type":"chart","id":"chart","kind":"bar","series":[{"name":"s","points":[{"x":"a","y":1},{"x":"b","y":2}]}]},
    \\ {"type":"controls","id":"ctl","items":[
    \\   {"kind":"slider","id":"zoom","label":"Zoom","min":0,"max":10,"value":1},
    \\   {"kind":"text_input","id":"token","label":"Token","secret":true,"value":"hunter2"}]}]}
;

test "visual store declarative lifecycle" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var store: VisualStore = .init(gpa, null);
    defer store.deinit();

    const rows = try snapshot.DataSnapshot.parse(gpa, .csv, "k,v\na,1\nb,2\n");
    const rec = try expectOk(try store.create(.{
        .visual_id = "dash",
        .title = "Dashboard",
        .mode = .interactive,
        .placement = .inspector,
        .scene = try parseTest(a, declarative_scene),
        .sources = &.{.{ .alias = "rows", .snapshot = rows }},
    }));
    try testing.expectEqual(@as(u64, 1), rec.state_rev);
    try testing.expectEqualStrings("{}", rec.state_json);
    // Secrets never persist in the stored scene.
    try testing.expect(std.mem.find(u8, rec.scene_json, "hunter2") == null);
    try testing.expectError(error.DuplicateVisual, store.create(.{ .visual_id = "dash", .title = "x", .scene = try parseTest(a, "{\"type\":\"text\",\"text\":\"x\"}") }));

    const bad = try store.create(.{ .visual_id = "bad", .title = "Bad", .scene = try parseTest(a, "{\"type\":\"text\",\"text\":\"x\",\"tone\":\"#abc\"}") });
    defer bad.deinit(gpa);
    try testing.expectEqualStrings("$.tone", bad.rejected.path);
    try testing.expect(store.get("bad") == null);

    const slid = try expectOk(try store.dispatch("dash", .{ .event = "zoom", .payload = try parseTest(a, "{\"control_id\":\"zoom\",\"value\":7}"), .base_rev = 1 }));
    try testing.expectEqual(@as(u64, 2), slid.state_rev);
    try testing.expectEqualStrings("{\"zoom\":7}", slid.state_json);
    try testing.expect(std.mem.find(u8, slid.scene_json, "\"value\":7") != null);
    const secret = try expectOk(try store.dispatch("dash", .{ .event = "token", .payload = try parseTest(a, "{\"control_id\":\"token\",\"value\":\"s3cret\"}") }));
    try testing.expect(std.mem.find(u8, secret.state_json, "s3cret") == null);
    try testing.expect(std.mem.find(u8, secret.scene_json, "s3cret") == null);
    try testing.expectError(error.StaleRevision, store.dispatch("dash", .{ .event = "zoom", .base_rev = 1 }));

    const out_of_range = try store.dispatch("dash", .{ .event = "zoom", .payload = try parseTest(a, "{\"control_id\":\"zoom\",\"value\":70}") });
    defer out_of_range.deinit(gpa);
    try testing.expectEqualStrings("$.children[1].items[0].value", out_of_range.rejected.path);

    const patched = try expectOk(try store.patch("dash", try parseTest(a,
        \\[{"op":"set_props","node_id":"chart","props":{"title":"Throughput"}},{"op":"merge_state","patch":{"mode":"fast"}}]
    ), null));
    try testing.expect(std.mem.find(u8, patched.scene_json, "Throughput") != null);
    try testing.expect(std.mem.find(u8, patched.state_json, "\"mode\":\"fast\"") != null);
    const rev_before = patched.state_rev;
    const rejected_patch = try store.patch("dash", try parseTest(a, "[{\"op\":\"remove_node\",\"node_id\":\"nope\"}]"), null);
    defer rejected_patch.deinit(gpa);
    try testing.expectEqual(rev_before, store.get("dash").?.state_rev);

    const updated = try expectOk(try store.update("dash", .{ .title = "Renamed", .placement = .fullscreen }));
    try testing.expectEqualStrings("Renamed", updated.title);
    try testing.expectEqual(schema.Placement.fullscreen, updated.placement);

    const result = try store.query(gpa, "dash", .{ .source = "rows", .sort_by = "v", .sort_desc = true });
    defer result.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), result.total);
    try testing.expectError(error.UnknownSource, store.query(gpa, "dash", .{ .source = "nope" }));

    const png = try store.raster(gpa, "dash", .{ .node_id = "chart", .width_px = 120, .height_px = 80, .theme = .dark });
    defer gpa.free(png);
    try testing.expect(std.mem.startsWith(u8, png, "\x89PNG"));
    try testing.expectError(error.UnknownNode, store.raster(gpa, "dash", .{ .node_id = "missing", .width_px = 10, .height_px = 10 }));

    const closed = try store.close("dash");
    try testing.expect(closed.closed);
    try testing.expectError(error.VisualClosed, store.dispatch("dash", .{ .event = "zoom" }));
    try testing.expectError(error.UnknownVisual, store.close("ghost"));

    const listed = try store.list(gpa);
    defer gpa.free(listed);
    try testing.expectEqual(@as(usize, 1), listed.len);
}

test "visual store runs scripts through the injected sandbox" {
    const gpa = testing.allocator;
    var fake: FakeSandbox = .{};
    var store: VisualStore = .init(gpa, fake.runner());
    defer store.deinit();

    var no_sandbox: VisualStore = .init(gpa, null);
    defer no_sandbox.deinit();
    try testing.expectError(error.NoSandbox, no_sandbox.create(.{ .visual_id = "c", .title = "C", .script = "counter" }));

    const rows = try snapshot.DataSnapshot.parse(gpa, .lines, "a\nb\nc\n");
    const rec = try expectOk(try store.create(.{
        .visual_id = "counter",
        .title = "Counter",
        .script = "counter",
        .tick_ms = 100,
        .sources = &.{.{ .alias = "rows", .snapshot = rows }},
    }));
    try testing.expect(rec.has_script);
    try testing.expectEqualStrings("{\"n\":0,\"total\":3}", rec.state_json);
    const stepped = try expectOk(try store.dispatch("counter", .{ .event = "tick" }));
    try testing.expectEqualStrings("{\"n\":1,\"total\":3}", stepped.state_json);
    try testing.expectEqualStrings("{\"type\":\"text\",\"id\":\"count\",\"text\":\"1\"}", stepped.scene_json);
    try testing.expectEqual(@as(u64, 2), stepped.state_rev);

    const failing = try store.update("counter", .{ .script = "throw" });
    defer failing.deinit(gpa);
    try testing.expect(std.mem.find(u8, failing.rejected.message, "boom") != null);
    try testing.expectEqualStrings("counter", store.get("counter").?.script_source.?);

    const invalid = try store.update("counter", .{ .script = "bad scene" });
    defer invalid.deinit(gpa);
    try testing.expectEqualStrings("$.tone", invalid.rejected.path);

    const no_tick = try store.create(.{ .visual_id = "x", .title = "X", .tick_ms = 100, .scene = .{ .object = .empty } });
    defer no_tick.deinit(gpa);
    try testing.expectEqualStrings("$.tick_ms", no_tick.rejected.path);
}

test "visual store export and import round-trip" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fake: FakeSandbox = .{};
    var store: VisualStore = .init(gpa, fake.runner());
    defer store.deinit();

    const rows = try snapshot.DataSnapshot.parse(gpa, .jsonl, "{\"k\":\"a\",\"n\":1}\n{\"k\":\"b\",\"n\":2}\n");
    _ = try expectOk(try store.create(.{
        .visual_id = "dash",
        .title = "Dash",
        .summary = "two rows",
        .mode = .blocking,
        .interaction_id = "int-1",
        .scene = try parseTest(a, declarative_scene),
        .state = try parseTest(a, "{\"zoom\":1}"),
        .sources = &.{.{ .alias = "rows", .snapshot = rows }},
    }));
    const rows2 = try snapshot.DataSnapshot.parse(gpa, .lines, "x\n");
    _ = try expectOk(try store.create(.{ .visual_id = "counter", .title = "Counter", .script = "counter", .tick_ms = 200, .sources = &.{.{ .alias = "rows", .snapshot = rows2 }} }));
    _ = try store.close("counter");

    const exported = try store.exportStateJson(gpa);
    defer gpa.free(exported);
    try testing.expect(std.mem.find(u8, exported, "hunter2") == null);

    var restored: VisualStore = .init(gpa, fake.runner());
    defer restored.deinit();
    try restored.importStateJson(exported);
    const again = try restored.exportStateJson(gpa);
    defer gpa.free(again);
    try testing.expectEqualStrings(exported, again);

    const dash = restored.get("dash").?;
    try testing.expectEqual(schema.Mode.blocking, dash.mode);
    try testing.expectEqualStrings("int-1", dash.interaction_id.?);
    const result = try restored.query(gpa, "dash", .{ .source = "rows", .filter_field = "n", .filter_op = .gt, .filter_value = "1" });
    defer result.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), result.total);
    const counter = restored.get("counter").?;
    try testing.expect(counter.closed and counter.has_script);
    try testing.expectEqual(@as(?u64, 200), counter.tick_ms);

    // Importing again skips existing ids.
    try restored.importStateJson(exported);
    try testing.expectEqual(@as(u32, 2), restored.records.count());
    try testing.expectError(error.InvalidExport, restored.importStateJson("{\"version\":9,\"visuals\":[]}"));
    try testing.expectError(error.InvalidExport, restored.importStateJson("{\"version\":1,\"visuals\":[{\"visual_id\":\"z\"}]}"));
}

test "visual store propagates session shared state across visuals and ticks active scripts" {
    const sandbox_mod = @import("sandbox.zig");
    const test_tier = @import("test_tier");
    if (comptime !sandbox_mod.supported) return test_tier.skip(.platform_unsupported, "QuickJS-ng is not linked on this target");

    const gpa = testing.allocator;
    var store: VisualStore = .init(gpa, sandbox_mod.runner());
    defer store.deinit();

    // Visual A (section 02): counter that writes to session shared state.
    const script_a =
        \\function init(ctx) {
        \\  ctx.setShared("counter", 0);
        \\  return { local: 0 };
        \\}
        \\function reduce(state, event, ctx) {
        \\  if (event.type === "inc") {
        \\    const next = (ctx.getShared("counter") || 0) + 1;
        \\    ctx.setShared("counter", next);
        \\    return { ...state, local: next };
        \\  }
        \\  return state;
        \\}
        \\function view(state, ctx) {
        \\  return { type: "text", id: "val", text: "A=" + (ctx.shared.counter || 0) };
        \\}
    ;
    // Visual B (section 08): separate component reading AND mutating Visual A's counter.
    const script_b =
        \\function init(ctx) { return {}; }
        \\function reduce(state, event, ctx) {
        \\  if (event.type === "add10") {
        \\    ctx.setShared("counter", (ctx.getShared("counter") || 0) + 10);
        \\  }
        \\  return state;
        \\}
        \\function view(state, ctx) {
        \\  return { type: "text", id: "val", text: "B=" + (ctx.shared.counter || 0) };
        \\}
    ;
    // Visual C (section 07): continuous animated visual with tick_ms + pause toggle.
    const script_c =
        \\function init(ctx) { return { phase: 0, playing: true, speed: 1 }; }
        \\function reduce(state, event, ctx) {
        \\  if (event.type === "tick") return { ...state, phase: state.phase + state.speed };
        \\  if (event.type === "pause") return { ...state, playing: false };
        \\  if (event.type === "fast") return { ...state, tick_ms: 50, speed: 2 };
        \\  return state;
        \\}
        \\function view(state, ctx) {
        \\  return { type: "text", id: "wave", text: "phase=" + state.phase };
        \\}
    ;

    const a = try expectOk(try store.create(.{ .visual_id = "sec-02", .title = "Counter", .script = script_a }));
    try testing.expect(a.uses_shared);
    const b = try expectOk(try store.create(.{ .visual_id = "sec-08", .title = "Mirror", .script = script_b }));
    try testing.expect(b.uses_shared);
    try testing.expect(std.mem.find(u8, b.scene_json, "\"B=0\"") != null);

    // Mutate in A -> propagate updates B.
    _ = try expectOk(try store.dispatch("sec-02", .{ .event = "inc" }));
    const affected_b = try store.propagateShared(gpa, "sec-02");
    defer gpa.free(affected_b);
    try testing.expectEqual(@as(usize, 1), affected_b.len);
    try testing.expectEqualStrings("sec-08", affected_b[0].visual_id);
    try testing.expect(std.mem.find(u8, store.get("sec-08").?.scene_json, "\"B=1\"") != null);

    // Mutate in B -> propagate updates A.
    _ = try expectOk(try store.dispatch("sec-08", .{ .event = "add10" }));
    const affected_a = try store.propagateShared(gpa, "sec-08");
    defer gpa.free(affected_a);
    try testing.expectEqual(@as(usize, 1), affected_a.len);
    try testing.expectEqualStrings("sec-02", affected_a[0].visual_id);
    try testing.expect(std.mem.find(u8, store.get("sec-02").?.scene_json, "\"A=11\"") != null);

    // Export/import preserves shared_state.
    const exported = try store.exportStateJson(gpa);
    defer gpa.free(exported);
    try testing.expect(std.mem.find(u8, exported, "\"shared_state\":{\"counter\":11}") != null);

    // Active tick_ms scheduling, dynamic tick_ms override, and pause.
    const c = try expectOk(try store.create(.{ .visual_id = "sec-07", .title = "Wave", .script = script_c, .tick_ms = 100 }));
    try testing.expectEqual(@as(?u64, 100), store.effectiveTickMs(c));
    const first_deadline = store.nextTickDeadlineMs(1000).?;
    try testing.expectEqual(@as(i64, 1100), first_deadline);

    const none_due = try store.tickDue(gpa, 1050);
    defer gpa.free(none_due);
    try testing.expectEqual(@as(usize, 0), none_due.len);

    const ticked = try store.tickDue(gpa, 1100);
    defer gpa.free(ticked);
    try testing.expectEqual(@as(usize, 1), ticked.len);
    try testing.expect(std.mem.find(u8, store.get("sec-07").?.scene_json, "\"phase=1\"") != null);

    // Speed change adjusts tick_ms dynamically.
    _ = try expectOk(try store.dispatch("sec-07", .{ .event = "fast" }));
    try testing.expectEqual(@as(?u64, 50), store.effectiveTickMs(store.get("sec-07").?));

    // Pausing stops ticking (effectiveTickMs == null, nextTickDeadlineMs == null).
    _ = try expectOk(try store.dispatch("sec-07", .{ .event = "pause" }));
    try testing.expect(store.effectiveTickMs(store.get("sec-07").?) == null);
    try testing.expect(store.nextTickDeadlineMs(2000) == null);
}

test "visual store streaming upsert preserves user state across chunks and completion" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var store: VisualStore = .init(gpa, null);
    defer store.deinit();

    // Chunk 1: slider starts at 2.
    const s1 = try parseTest(a,
        \\{"type":"stack","id":"root","children":[
        \\ {"type":"controls","id":"ctl","items":[{"kind":"slider","id":"gain","label":"Gain","min":0,"max":10,"value":2}]}]}
    );
    const v1 = try expectOk(try store.upsertStreaming(.{
        .visual_id = "live",
        .title = "Live",
        .scene = s1,
        .complete = false,
    }));
    try testing.expect(v1.streaming);

    // User drags slider to 8 while still streaming!
    _ = try expectOk(try store.dispatch("live", .{
        .event = "change",
        .payload = try parseTest(a, "{\"control_id\":\"gain\",\"value\":8}"),
    }));
    try testing.expect(store.get("live").?.user_interacted);

    // Chunk 2 arrives with an extra child and default slider value 2 -> must keep value 8!
    const s2 = try parseTest(a,
        \\{"type":"stack","id":"root","children":[
        \\ {"type":"controls","id":"ctl","items":[{"kind":"slider","id":"gain","label":"Gain","min":0,"max":10,"value":2}]},
        \\ {"type":"progress","id":"pg","label":"Loaded","value":100,"max":100}]}
    );
    const v2 = try expectOk(try store.upsertStreaming(.{
        .visual_id = "live",
        .title = "Live",
        .scene = s2,
        .complete = false,
    }));
    try testing.expect(std.mem.find(u8, v2.scene_json, "\"value\":8") != null);
    try testing.expect(std.mem.find(u8, v2.scene_json, "\"Loaded\"") != null);

    // Final tool `create` upgrades in place instead of DuplicateVisual and keeps value 8!
    const finalized = try expectOk(try store.create(.{
        .visual_id = "live",
        .title = "Live Final",
        .scene = s2,
    }));
    try testing.expect(!finalized.streaming);
    try testing.expectEqualStrings("Live Final", finalized.title);
    try testing.expect(std.mem.find(u8, finalized.scene_json, "\"value\":8") != null);
}

test "visual store streaming preserves declarative tab_select, collapse_toggle, update clears streaming, and late state seeds script" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sandbox_mod = @import("sandbox.zig");
    const runner = if (sandbox_mod.supported) sandbox_mod.runner() else null;
    var store: VisualStore = .init(gpa, runner);
    defer store.deinit();

    const s1 = try parseTest(a,
        \\{"type":"stack","id":"root","children":[
        \\ {"type":"tabs","id":"charts","active":"a","tabs":[
        \\   {"id":"a","label":"A","content":{"type":"text","text":"Tab A"}},
        \\   {"id":"b","label":"B","content":{"type":"text","text":"Tab B"}}]},
        \\ {"type":"collapse","id":"sec","title":"Nested","open":false,"content":{"type":"progress","value":50,"max":100}}]}
    );
    _ = try expectOk(try store.upsertStreaming(.{ .visual_id = "ui", .title = "UI", .scene = s1, .complete = false }));

    // User switches tab to "b" and opens collapse while streaming!
    _ = try expectOk(try store.dispatch("ui", .{
        .event = "tab_select",
        .payload = try parseTest(a, "{\"node_id\":\"charts\",\"value\":\"b\"}"),
    }));
    _ = try expectOk(try store.dispatch("ui", .{
        .event = "collapse_toggle",
        .payload = try parseTest(a, "{\"node_id\":\"sec\",\"value\":true}"),
    }));

    // Next streaming chunk & final create arrive with original defaults ("active":"a", "open":false).
    const s2 = try parseTest(a,
        \\{"type":"stack","id":"root","children":[
        \\ {"type":"tabs","id":"charts","active":"a","tabs":[
        \\   {"id":"a","label":"A","content":{"type":"text","text":"Tab A"}},
        \\   {"id":"b","label":"B","content":{"type":"text","text":"Tab B"}}]},
        \\ {"type":"collapse","id":"sec","title":"Nested","open":false,"content":{"type":"progress","value":80,"max":100}},
        \\ {"type":"text","id":"tail","text":"More"}]}
    );
    const mid = try expectOk(try store.upsertStreaming(.{ .visual_id = "ui", .title = "UI", .scene = s2, .complete = false }));
    try testing.expect(std.mem.find(u8, mid.scene_json, "\"active\":\"b\"") != null);
    try testing.expect(std.mem.find(u8, mid.scene_json, "\"open\":true") != null);

    const fin = try expectOk(try store.create(.{ .visual_id = "ui", .title = "UI Final", .scene = s2 }));
    try testing.expect(!fin.streaming);
    try testing.expect(std.mem.find(u8, fin.scene_json, "\"active\":\"b\"") != null);
    try testing.expect(std.mem.find(u8, fin.scene_json, "\"open\":true") != null);

    // Streaming an update sets streaming=true, and final store.update() clears streaming=false.
    _ = try expectOk(try store.upsertStreaming(.{ .visual_id = "ui", .title = "UI Updating", .scene = s2, .complete = false }));
    try testing.expect(store.get("ui").?.streaming);
    const updated = try expectOk(try store.update("ui", .{ .title = "UI Updated" }));
    try testing.expect(!updated.streaming);

    // Late seed state arriving after script (before user interaction) is applied.
    if (sandbox_mod.supported) {
        const script = "function view(s){return {type:'text',id:'t',text:'n='+(s.n||0)};}";
        _ = try expectOk(try store.upsertStreaming(.{ .visual_id = "late", .title = "Late", .script = script, .complete = false }));
        try testing.expect(std.mem.find(u8, store.get("late").?.scene_json, "\"n=0\"") != null);
        const seeded = try expectOk(try store.upsertStreaming(.{
            .visual_id = "late",
            .title = "Late",
            .script = script,
            .state = try parseTest(a, "{\"n\":42}"),
            .complete = true,
        }));
        try testing.expect(std.mem.find(u8, seeded.scene_json, "\"n=42\"") != null);
    }
}
