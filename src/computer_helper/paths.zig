//! Path helpers for standalone and local `reirin-computer` serving.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub fn isAbsolutePath(path: []const u8) bool {
    if (builtin.os.tag != .windows) return std.fs.path.isAbsolute(path);
    // A Windows path rooted on the current drive is not stable across launches.
    return switch (std.fs.path.getWin32PathType(u8, path)) {
        .drive_absolute, .unc_absolute, .local_device => true,
        else => false,
    };
}

/// Caller owns the absolute result. Resolving the directory never creates it.
pub fn defaultDir(alloc: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    const path = switch (builtin.os.tag) {
        .windows => try std.fs.path.join(alloc, &.{ env.get("APPDATA") orelse return error.MissingAgentHome, "reirin-computer" }),
        .macos => try std.fs.path.join(alloc, &.{ env.get("HOME") orelse return error.MissingAgentHome, "Library", "Application Support", "reirin-computer" }),
        else => linux_path: {
            if (env.get("XDG_CONFIG_HOME")) |xdg| {
                if (std.fs.path.isAbsolute(xdg)) break :linux_path try std.fs.path.join(alloc, &.{ xdg, "reirin-computer" });
            }
            break :linux_path try std.fs.path.join(alloc, &.{ env.get("HOME") orelse return error.MissingAgentHome, ".config", "reirin-computer" });
        },
    };
    errdefer alloc.free(path);
    if (!isAbsolutePath(path)) return error.InvalidAgentHome;
    return path;
}

/// Caller owns the returned path.
pub fn journalPath(alloc: Allocator, state_dir: []const u8) ![]const u8 {
    return std.fs.path.join(alloc, &.{ state_dir, "journal" });
}
