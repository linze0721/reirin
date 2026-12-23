//! Workspace composer recall is durable host state, never client-owned state.
const std = @import("std");
const config = @import("../config/config_runtime.zig");
const runtime_mod = @import("../app/prompt_history_runtime.zig");
const store_mod = @import("../session/prompt_history_store.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const Allocator = std.mem.Allocator;

// The former composer installed the newest 100 durable entries.
pub const max_entries: usize = 100;
pub const Runtime = runtime_mod.PromptHistoryRuntime;

pub const Service = struct {
    alloc: Allocator,
    home_dir: ?[]const u8,
    workspace_root: []const u8,
    environment: *const std.process.Environ.Map,
    browser_terminal: bool = false,

    /// Caller owns the JSON. Reads do not create or clear durable state.
    pub fn list(self: Service, limit: usize) ![]u8 {
        try self.validateWorkspace();
        const bounded_limit = @min(limit, max_entries);
        if (bounded_limit == 0) return self.alloc.dupe(u8, "{\"entries\":[]}");
        var runtime: Runtime = .{};
        defer runtime.deinit(self.alloc);
        try self.configure(&runtime);
        const entries = try runtime.loadRecent(self.alloc, self.workspace_root, bounded_limit);
        defer store_mod.freeLoadedEntries(self.alloc, entries);
        const shown = entries[entries.len - @min(entries.len, bounded_limit) ..];
        return std.json.Stringify.valueAlloc(self.alloc, .{ .entries = shown }, .{});
    }

    /// Call only after root/queue admission succeeds. Original text and its
    /// whitespace are retained; image-bearing and empty drafts are not recall.
    /// A session retains runtime to preserve append warning/lock availability.
    pub fn recordAccepted(self: Service, runtime: *Runtime, timestamp_ms: i64, text: []const u8, has_images: bool) !runtime_mod.RecordOutcome {
        if (has_images or std.mem.trim(u8, text, " \t\r\n").len == 0) return .skipped_unavailable;
        try self.validateWorkspace();
        try self.configure(runtime);
        return runtime.recordAccepted(self.alloc, timestamp_ms, self.workspace_root, text);
    }

    fn configure(self: Service, runtime: *Runtime) !void {
        if (comptime host_target.is_wasm) {
            runtime.enabled = false;
            if (self.browser_terminal) {
                const js_history = @import("../session/js_host_prompt_history.zig");
                if (js_history.available()) {
                    if (runtime.provider == null) _ = runtime.initializeWithProvider(true, js_history.provider);
                    runtime.enabled = true;
                }
            }
            return;
        }
        if (self.browser_terminal) return;
        var detailed = try config.loadMergedSettingsDetailedFromHome(self.alloc, self.home_dir, self.workspace_root);
        defer detailed.deinit(self.alloc);
        runtime.enabled = (detailed.settings.prompt_history_enabled orelse true) and detailed.prompt_history_store_allowed;
        if (!runtime.enabled) return;
        if (runtime.store == null and runtime.provider == null) {
            _ = try runtime.initialize(self.alloc, self.home_dir, true, true);
        }
    }

    fn validateWorkspace(self: Service) !void {
        if (!std.fs.path.isAbsolute(self.workspace_root) or std.mem.findScalar(u8, self.workspace_root, 0) != null) return error.InvalidParams;
    }
};

test "host history reloads durable workspace entries oldest first with timestamps and bounded limits" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    const service: Service = .{ .alloc = alloc, .home_dir = home, .workspace_root = "/workspace-a", .environment = &environment };
    {
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        try std.testing.expectEqual(runtime_mod.RecordOutcome.appended, try service.recordAccepted(&runtime, 31, "  original\ntext  ", false));
        try std.testing.expectEqual(runtime_mod.RecordOutcome.duplicate, try service.recordAccepted(&runtime, 32, "  original\ntext  ", false));
        const other: Service = .{ .alloc = alloc, .home_dir = home, .workspace_root = "/workspace-b", .environment = &environment };
        _ = try other.recordAccepted(&runtime, 40, "other workspace", false);
        _ = try service.recordAccepted(&runtime, 19, "second", false);
        _ = try service.recordAccepted(&runtime, 9, "third", false);
    }
    // A new service/runtime represents another window or daemon restart. Order
    // follows durable acceptance, not sorting wall clocks that may move back.
    const json = try service.list(2);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const entries = parsed.value.object.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("second", entries[0].object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 19), entries[0].object.get("timestamp_ms").?.integer);
    try std.testing.expectEqualStrings("third", entries[1].object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 9), entries[1].object.get("timestamp_ms").?.integer);
    const empty = try service.list(0);
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("{\"entries\":[]}", empty);
    const all = try service.list(max_entries + 1);
    defer alloc.free(all);
    const complete = try std.json.parseFromSlice(std.json.Value, alloc, all, .{});
    defer complete.deinit();
    const first = complete.value.object.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), first.len);
    try std.testing.expectEqualStrings("  original\ntext  ", first[0].object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 31), first[0].object.get("timestamp_ms").?.integer);
}

test "host history disabled and image submissions never append or erase existing recall" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    const service: Service = .{ .alloc = alloc, .home_dir = home, .workspace_root = "/workspace", .environment = &environment };
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    _ = try service.recordAccepted(&runtime, 1, "kept", false);
    _ = try service.recordAccepted(&runtime, 2, "image must not persist", true);
    _ = try service.recordAccepted(&runtime, 3, "", false);
    _ = try service.recordAccepted(&runtime, 3, " \t\r\n ", false);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".reirin/settings.json", .data = "{\"prompt_history\":{\"enabled\":false}}" });
    try std.testing.expectEqual(runtime_mod.RecordOutcome.skipped_disabled, try service.recordAccepted(&runtime, 4, "disabled must not persist", false));
    const disabled = try service.list(max_entries);
    defer alloc.free(disabled);
    try std.testing.expectEqualStrings("{\"entries\":[]}", disabled);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".reirin/settings.json", .data = "{\"prompt_history\":{\"enabled\":true}}" });
    _ = try service.recordAccepted(&runtime, 5, "enabled again", false);
    const enabled = try service.list(max_entries);
    defer alloc.free(enabled);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, enabled, .{});
    defer parsed.deinit();
    const entries = parsed.value.object.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("kept", entries[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("enabled again", entries[1].object.get("text").?.string);
}

test "host history caps the newest durable recall at the former composer limit" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try store_mod.Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    for (0..max_entries + 1) |index| {
        var text: [32]u8 = undefined;
        _ = try store.append(alloc, @intCast(index), "/workspace", try std.fmt.bufPrint(&text, "prompt-{d}", .{index}));
    }
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    const service: Service = .{ .alloc = alloc, .home_dir = home, .workspace_root = "/workspace", .environment = &environment };
    const json = try service.list(max_entries + 1);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const entries = parsed.value.object.get("entries").?.array.items;
    try std.testing.expectEqual(max_entries, entries.len);
    try std.testing.expectEqualStrings("prompt-1", entries[0].object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 1), entries[0].object.get("timestamp_ms").?.integer);
    try std.testing.expectEqualStrings("prompt-100", entries[max_entries - 1].object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 100), entries[max_entries - 1].object.get("timestamp_ms").?.integer);
}
