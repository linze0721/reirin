//! The one pre-connection settings projection permitted in the terminal client.
//! Values outside this allowlist are skipped by the JSON scanner, never decoded
//! into product configuration. All three keys are profile-only in the shared
//! resolver, so the safe project layer contributes none of them.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const settings_store = @import("../config/settings_store.zig");
const motion_level = @import("../config/motion_level.zig");
const config_runtime = @import("../config/config_runtime.zig");
const i18n = @import("../i18n/i18n.zig");
const test_tier = @import("test_tier");
const Allocator = std.mem.Allocator;
const max_settings_bytes = settings_store.max_settings_bytes;

pub const PreframePresentation = struct {
    animations: motion_level.MotionLevel = .full,
    theme: ?[]u8 = null,
    /// Saved interface language; the first frame paints in its locale.
    language: ?i18n.Language = null,
    tsp: ?config_runtime.TspSetting = null,

    pub fn deinit(self: *PreframePresentation, alloc: Allocator) void {
        if (self.theme) |theme| alloc.free(theme);
        self.* = .{};
    }

    /// workspace_root is the client's canonical absolute workspace. The shared
    /// settings store enforces private paths, bounded reads, and read-only mode.
    /// An unsafe or non-private profile leaves built-in defaults.
    pub fn load(alloc: Allocator, workspace_root: []const u8, home: ?[]const u8) !PreframePresentation {
        var result: PreframePresentation = .{};
        errdefer result.deinit(alloc);
        if (comptime builtin.os.tag == .wasi) return result;
        if (home) |profile_home| {
            var primary = try read_profile(alloc, profile_home);
            defer primary.deinit(alloc);
            switch (primary) {
                .absent => {},
                .oversized => return error.SettingsPrimaryTooLarge,
                .bytes => |bytes| try result.apply_profile(alloc, workspace_root, bytes),
            }
        }
        return result;
    }

    /// The embedded terminal receives its profile from its host at startup.
    pub fn load_with_host_profile(alloc: Allocator, workspace_root: []const u8, bytes: []const u8) !PreframePresentation {
        var result: PreframePresentation = .{};
        errdefer result.deinit(alloc);
        try result.apply_profile(alloc, workspace_root, bytes);
        return result;
    }

    /// The read-only store opens `~/.reirin` and `settings.json` without
    /// following symlinks and never repairs permissions. Its unsafe-path and
    /// non-private rejections make the profile unavailable to presentation so
    /// the terminal can start; the rejected path is not followed or modified.
    /// Allocation and every other failure still propagate.
    fn read_profile(alloc: Allocator, home: []const u8) !settings_store.RawPrimary {
        var store = settings_store.Store.initFromHome(alloc, home, .read_only) catch |err| switch (err) {
            error.DurablePathUnsafe, error.PrivateStatePermissionsUnsupported => return .absent,
            else => return err,
        };
        defer store.deinit(alloc);
        return store.loadRawPrimary(alloc) catch |err| switch (err) {
            error.DurablePathUnsafe, error.PrivateStatePermissionsUnsupported => .absent,
            else => return err,
        };
    }

    fn apply_profile(self: *PreframePresentation, alloc: Allocator, workspace_root: []const u8, bytes: []const u8) !void {
        if (bytes.len > max_settings_bytes) return error.SettingsPrimaryTooLarge;
        var scanner = std.json.Scanner.initCompleteInput(alloc, bytes);
        defer scanner.deinit();
        var workspace: Overrides = .{};
        defer workspace.deinit(alloc);
        var global = try parse_object(&scanner, alloc, workspace_root, &workspace);
        defer global.deinit(alloc);
        if (try scanner.next() != .end_of_document) return error.InvalidSettingsShape;
        self.apply(alloc, &global);
        self.apply(alloc, &workspace);
    }

    fn apply(self: *PreframePresentation, alloc: Allocator, incoming: *Overrides) void {
        if (incoming.animations) |value| self.animations = value;
        if (incoming.language) |value| self.language = value;
        if (incoming.tsp) |value| self.tsp = value;
        if (incoming.theme) |theme| {
            if (self.theme) |previous| alloc.free(previous);
            incoming.theme = null;
            // `auto` is the settings row's choice to follow the terminal, not a theme file.
            if (std.ascii.eqlIgnoreCase(theme, "auto")) {
                alloc.free(theme);
                self.theme = null;
            } else self.theme = theme;
        }
    }
};

const Overrides = struct {
    animations: ?motion_level.MotionLevel = null,
    theme: ?[]u8 = null,
    language: ?i18n.Language = null,
    tsp: ?config_runtime.TspSetting = null,

    fn deinit(self: *Overrides, alloc: Allocator) void {
        if (self.theme) |theme| alloc.free(theme);
    }
};

fn parse_object(scanner: *std.json.Scanner, alloc: Allocator, workspace_root: ?[]const u8, workspace: ?*Overrides) anyerror!Overrides {
    if (try scanner.next() != .object_begin) return error.InvalidSettingsShape;
    var result: Overrides = .{};
    errdefer result.deinit(alloc);
    while (true) {
        const token = try scanner.nextAlloc(alloc, .alloc_if_needed);
        defer free_token(alloc, token);
        if (token == .object_end) return result;
        const key = token_string(token) orelse return error.InvalidSettingsShape;
        if (std.mem.eql(u8, key, "animations")) {
            const value = try scanner.nextAlloc(alloc, .alloc_if_needed);
            defer free_token(alloc, value);
            result.animations = switch (value) {
                .true => .full,
                .false => .off,
                .string, .allocated_string => motion_level.MotionLevel.parse(token_string(value).?) orelse return error.InvalidAnimationsType,
                else => return error.InvalidAnimationsType,
            };
        } else if (std.mem.eql(u8, key, "tsp")) {
            const value = try scanner.nextAlloc(alloc, .alloc_if_needed);
            defer free_token(alloc, value);
            result.tsp = switch (value) {
                .true => .on,
                .false => .off,
                .string, .allocated_string => std.meta.stringToEnum(config_runtime.TspSetting, token_string(value).?) orelse return error.InvalidTspType,
                else => return error.InvalidTspType,
            };
        } else if (std.mem.eql(u8, key, "language") and try scanner.peekNextTokenType() == .string) {
            const value = try scanner.nextAlloc(alloc, .alloc_if_needed);
            defer free_token(alloc, value);
            // The host reports an invalid saved language; presentation keeps auto.
            result.language = i18n.Language.parse(token_string(value).?);
        } else if (std.mem.eql(u8, key, "theme")) {
            const value = try scanner.nextAlloc(alloc, .alloc_if_needed);
            defer free_token(alloc, value);
            const text = token_string(value) orelse return error.InvalidThemeType;
            if (text.len > 0) {
                const replacement = try alloc.dupe(u8, text);
                if (result.theme) |previous| alloc.free(previous);
                result.theme = replacement;
            }
        } else if (workspace_root != null and std.mem.eql(u8, key, "workspaces")) {
            try read_workspace(scanner, alloc, workspace_root.?, workspace.?);
        } else {
            try scanner.skipValue();
        }
    }
}

fn read_workspace(scanner: *std.json.Scanner, alloc: Allocator, workspace_root: []const u8, result: *Overrides) anyerror!void {
    if (try scanner.peekNextTokenType() != .object_begin) {
        try scanner.skipValue();
        return;
    }
    _ = try scanner.next();
    while (true) {
        const token = try scanner.nextAlloc(alloc, .alloc_if_needed);
        defer free_token(alloc, token);
        if (token == .object_end) return;
        const key = token_string(token) orelse return error.InvalidSettingsShape;
        if (std.mem.eql(u8, key, workspace_root)) {
            if (try scanner.peekNextTokenType() != .object_begin) {
                try scanner.skipValue();
                continue;
            }
            const replacement = try parse_object(scanner, alloc, null, null);
            result.deinit(alloc);
            result.* = replacement;
        } else {
            try scanner.skipValue();
        }
    }
}

fn token_string(token: std.json.Token) ?[]const u8 {
    return switch (token) {
        .string, .allocated_string => |value| value,
        else => null,
    };
}

fn free_token(alloc: Allocator, token: std.json.Token) void {
    switch (token) {
        .allocated_string, .allocated_number => |value| alloc.free(value),
        else => {},
    }
}

test "preframe presentation honors workspace precedence without decoding product values" {
    const alloc = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try temporary.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, temporary.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, temporary.dir, "workspace");
    defer alloc.free(workspace);
    var bytes = std.Io.Writer.Allocating.init(alloc);
    defer bytes.deinit();
    try bytes.writer.writeAll("{\"startup_scrollback\":true,\"animations\":\"full\",\"theme\":\"dark\",\"language\":\"zh\",\"providers\":{\"deliberately-invalid-product-value\":42},\"credentials\":false,\"workspaces\":{");
    try std.json.Stringify.value(workspace, .{}, &bytes.writer);
    try bytes.writer.writeAll(":{\"startup_scrollback\":false,\"animations\":\"subtle\",\"diffusion_text\":7,\"theme\":\"light\",\"language\":\"ja\",\"model\":false}}}");
    try @import("../shared/test_fixtures.zig").writeFixtureFile(temporary.dir, "home/.reirin/settings.json", bytes.written());
    // Presentation is profile-only: unsafe project values are never read, and
    // removed presentation keys are skipped whatever their type.
    try @import("../shared/test_fixtures.zig").writeFixtureFile(temporary.dir, "workspace/.reirin.json", "{\"startup_scrollback\":true,\"theme\":7}");
    var saved = try PreframePresentation.load(alloc, workspace, home);
    defer saved.deinit(alloc);
    try std.testing.expectEqual(motion_level.MotionLevel.subtle, saved.animations);
    try std.testing.expectEqualStrings("light", saved.theme.?);
    try std.testing.expectEqual(@as(?i18n.Language, .ja), saved.language);
}

const non_default_profile = "{\"animations\":\"subtle\",\"theme\":\"light\"}\n";

fn expect_plain_defaults(alloc: Allocator, workspace: []const u8, home: []const u8) !void {
    var presentation = try PreframePresentation.load(alloc, workspace, home);
    defer presentation.deinit(alloc);
    try std.testing.expectEqual(motion_level.MotionLevel.full, presentation.animations);
    try std.testing.expect(presentation.theme == null);
    try std.testing.expect(presentation.language == null);
}

/// `outside/` must still hold only the original `settings.json`, with its
/// bytes and the 0755/0644 modes the fixture set: nothing was written,
/// created, or repaired through the rejected link.
fn expect_untouched_target(alloc: Allocator, root: std.Io.Dir) !void {
    const zio = io_mod.getIo();
    var outside = try root.openDir(zio, "outside", .{ .iterate = true });
    defer outside.close(zio);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try outside.stat(zio)).permissions.toMode() & 0o777);
    var iterator = outside.iterate();
    var entries: usize = 0;
    while (try iterator.next(zio)) |entry| {
        entries += 1;
        try std.testing.expectEqualStrings("settings.json", entry.name);
    }
    try std.testing.expectEqual(@as(usize, 1), entries);
    const stat = try outside.statFile(zio, "settings.json", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), stat.permissions.toMode() & 0o777);
    var file = try outside.openFile(zio, "settings.json", .{});
    defer file.close(zio);
    const bytes = try io_mod.readFileToEnd(alloc, &file, 256);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings(non_default_profile, bytes);
}

test "preframe presentation starts with defaults behind a symlinked profile" {
    if (builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "requires POSIX symlink and mode behavior");
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    const links = [_]struct { target: []const u8, link: []const u8, is_directory: bool }{
        .{ .target = "../outside", .link = "home/.reirin", .is_directory = true },
        .{ .target = "../../outside/settings.json", .link = "home/.reirin/settings.json", .is_directory = false },
    };
    for (links) |case| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        try temporary.dir.createDirPath(zio, if (case.is_directory) "home" else "home/.reirin");
        try temporary.dir.createDirPath(zio, "workspace");
        try temporary.dir.createDirPath(zio, "outside");
        try @import("../shared/test_fixtures.zig").writeFixtureFile(temporary.dir, "outside/settings.json", non_default_profile);
        {
            var outside = try temporary.dir.openDir(zio, "outside", .{ .iterate = true });
            defer outside.close(zio);
            try outside.setPermissions(zio, .fromMode(0o755));
            var file = try outside.openFile(zio, "settings.json", .{ .mode = .read_write });
            defer file.close(zio);
            try file.setPermissions(zio, .fromMode(0o644));
            if (!case.is_directory) {
                // Keep the real profile private so only the link is rejected.
                var profile = try temporary.dir.openDir(zio, "home/.reirin", .{ .iterate = true });
                defer profile.close(zio);
                try profile.setPermissions(zio, .fromMode(0o700));
            }
        }
        temporary.dir.symLink(zio, case.target, case.link, .{ .is_directory = case.is_directory }) catch |err| switch (err) {
            error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
            else => return err,
        };
        const home = try io_mod.dirRealpathAlloc(alloc, temporary.dir, "home");
        defer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, temporary.dir, "workspace");
        defer alloc.free(workspace);

        // Store path allocations must surface OutOfMemory, never defaults.
        try std.testing.checkAllAllocationFailures(alloc, expect_plain_defaults, .{ workspace, home });
        try expect_untouched_target(alloc, temporary.dir);
        const link = try temporary.dir.statFile(zio, case.link, .{ .follow_symlinks = false });
        try std.testing.expectEqual(std.Io.File.Kind.sym_link, link.kind);
    }
}

test "preframe presentation starts with defaults behind a non-private profile without repairing it" {
    if (builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX policy permissions are unavailable on Windows");
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    const Case = struct { dir_mode: std.posix.mode_t, file_mode: std.posix.mode_t };
    for ([_]Case{ .{ .dir_mode = 0o777, .file_mode = 0o600 }, .{ .dir_mode = 0o700, .file_mode = 0o666 } }) |case| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        try temporary.dir.createDirPath(zio, "home/.reirin");
        try temporary.dir.createDirPath(zio, "workspace");
        try @import("../shared/test_fixtures.zig").writeFixtureFile(temporary.dir, "home/.reirin/settings.json", non_default_profile);
        var profile = try temporary.dir.openDir(zio, "home/.reirin", .{ .iterate = true });
        defer profile.close(zio);
        {
            var file = try profile.openFile(zio, "settings.json", .{ .mode = .read_write });
            defer file.close(zio);
            try file.setPermissions(zio, .fromMode(case.file_mode));
        }
        try profile.setPermissions(zio, .fromMode(case.dir_mode));
        const home = try io_mod.dirRealpathAlloc(alloc, temporary.dir, "home");
        defer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, temporary.dir, "workspace");
        defer alloc.free(workspace);

        try std.testing.checkAllAllocationFailures(alloc, expect_plain_defaults, .{ workspace, home });
        try std.testing.expectEqual(case.dir_mode, (try profile.stat(zio)).permissions.toMode() & 0o777);
        const stat = try profile.statFile(zio, "settings.json", .{ .follow_symlinks = false });
        try std.testing.expectEqual(case.file_mode, stat.permissions.toMode() & 0o777);
        var file = try profile.openFile(zio, "settings.json", .{});
        defer file.close(zio);
        const bytes = try io_mod.readFileToEnd(alloc, &file, 256);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings(non_default_profile, bytes);
    }
}

test "preframe presentation still fails on oversized malformed or unrelated profile failures" {
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(zio, "home/.reirin");
    try temporary.dir.createDirPath(zio, "workspace");
    try @import("../shared/test_fixtures.zig").writeFixtureFile(temporary.dir, "not-a-home", "");
    const home = try io_mod.dirRealpathAlloc(alloc, temporary.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, temporary.dir, "workspace");
    defer alloc.free(workspace);
    const file_home = try io_mod.dirRealpathAlloc(alloc, temporary.dir, "not-a-home");
    defer alloc.free(file_home);
    var profile = try temporary.dir.openDir(zio, "home/.reirin", .{ .iterate = true });
    defer profile.close(zio);
    if (builtin.os.tag != .windows) try profile.setPermissions(zio, .fromMode(0o700));
    // A HOME that cannot be opened is not an unsafe-profile rejection.
    try std.testing.expectError(error.NotDir, PreframePresentation.load(alloc, workspace, file_home));
    const oversized = try alloc.alloc(u8, max_settings_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    for ([_][]const u8{ "[]", oversized }) |bytes| {
        try @import("../shared/test_fixtures.zig").writeFixtureFile(temporary.dir, "home/.reirin/settings.json", bytes);
        if (builtin.os.tag != .windows) {
            var file = try profile.openFile(zio, "settings.json", .{ .mode = .read_write });
            defer file.close(zio);
            try file.setPermissions(zio, .fromMode(0o600));
        }
        const expected: anyerror = if (bytes.len > max_settings_bytes) error.SettingsPrimaryTooLarge else error.InvalidSettingsShape;
        try std.testing.expectError(expected, PreframePresentation.load(alloc, workspace, home));
    }
}
