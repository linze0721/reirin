const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin_mod = @import("builtin");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");

const PathScope = enum {
    workspace_only,
    workspace_or_external,
    workspace_or_external_create,
};

const ResolvedInput = struct {
    absolute: []const u8,
    external_intent: bool,
};

const ExternalPathInput = union(enum) {
    absolute: []const u8,
    home_relative: []const u8,
    workspace_relative: []const u8,
};

pub const BoundedFileTargetComponent = struct {
    start: usize,
    end: usize,
};

pub const BoundedFileTargetResolution = struct {
    canonical_target_path: []const u8,
    anchor_path_end: usize,
    anchor_is_external: bool,
    relative_components: []const BoundedFileTargetComponent,
};

const FileTargetResolveError = error{
    PathOutsideWorkspace,
    FileNotFound,
    HomeNotSet,
    InvalidPath,
    WorkspaceUnavailable,
    TooManyPathComponents,
    AccessDenied,
    PermissionDenied,
    NotDir,
    SymLinkLoop,
    NameTooLong,
    BadPathName,
    NotLink,
    IsDir,
    PathAlreadyExists,
    OperationUnsupported,
    UnsupportedReparsePointType,
    NoDevice,
    NetworkNotFound,
    UnrecognizedVolume,
    InputOutput,
    FileSystem,
    FileTooBig,
    NoSpaceLeft,
    ReadOnlyFileSystem,
    DeviceBusy,
    FileBusy,
    PipeBusy,
    FileLocksUnsupported,
    WouldBlock,
    AntivirusInterference,
    Streaming,
    Canceled,
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

const path_entry_whitespace = " \t\r\n";
const max_symbolic_link_expansions: usize = 40;

const FileIdentityError = error{
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

pub fn fileIdentity(
    device: u64,
    stat: std.Io.File.Stat,
) file_mutation_contract.FileIdentity {
    return .{
        .device = device,
        .inode = @intCast(stat.inode),
        .kind = stat.kind,
    };
}

pub fn directoryIdentity(
    dir: std.Io.Dir,
) (FileIdentityError || std.Io.Dir.StatFileError)!file_mutation_contract.FileIdentity {
    const stat = try dir.statFile(io_mod.getIo(), ".", .{ .follow_symlinks = false });
    return fileIdentity(try descriptorDevice(dir.handle), stat);
}

pub fn descriptorDevice(handle: std.Io.File.Handle) FileIdentityError!u64 {
    return switch (builtin_mod.os.tag) {
        .linux => blk: {
            const linux = std.os.linux;
            while (true) {
                var statx = std.mem.zeroes(linux.Statx);
                switch (linux.errno(linux.statx(
                    handle,
                    "",
                    linux.AT.EMPTY_PATH,
                    linux.STATX.BASIC_STATS,
                    &statx,
                ))) {
                    .SUCCESS => break :blk linuxDevice(statx.dev_major, statx.dev_minor),
                    .INTR => {},
                    .NOMEM => return error.SystemResources,
                    .MFILE => return error.ProcessFdQuotaExceeded,
                    .NFILE => return error.SystemFdQuotaExceeded,
                    else => return error.Unexpected,
                }
            }
        },
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => blk: {
            while (true) {
                var native = std.mem.zeroes(std.c.Stat);
                switch (std.c.errno(std.c.fstat(handle, &native))) {
                    .SUCCESS => break :blk @intCast(native.dev),
                    .INTR => {},
                    .NOMEM => return error.SystemResources,
                    .MFILE => return error.ProcessFdQuotaExceeded,
                    .NFILE => return error.SystemFdQuotaExceeded,
                    else => return error.Unexpected,
                }
            }
        },
        else => 0,
    };
}

pub fn directoryEntryDevice(
    dir: std.Io.Dir,
    component: []const u8,
) FileIdentityError!u64 {
    if (component.len > std.Io.Dir.max_path_bytes) return error.Unexpected;
    var component_z_buffer: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    @memcpy(component_z_buffer[0..component.len], component);
    component_z_buffer[component.len] = 0;
    const component_z = component_z_buffer[0..component.len :0];

    return switch (builtin_mod.os.tag) {
        .linux => blk: {
            const linux = std.os.linux;
            while (true) {
                var statx = std.mem.zeroes(linux.Statx);
                switch (linux.errno(linux.statx(
                    dir.handle,
                    component_z.ptr,
                    linux.AT.SYMLINK_NOFOLLOW,
                    linux.STATX.BASIC_STATS,
                    &statx,
                ))) {
                    .SUCCESS => break :blk linuxDevice(statx.dev_major, statx.dev_minor),
                    .INTR => {},
                    .NOMEM => return error.SystemResources,
                    .MFILE => return error.ProcessFdQuotaExceeded,
                    .NFILE => return error.SystemFdQuotaExceeded,
                    else => return error.Unexpected,
                }
            }
        },
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => blk: {
            while (true) {
                var native = std.mem.zeroes(std.c.Stat);
                switch (std.c.errno(std.c.fstatat(
                    dir.handle,
                    component_z.ptr,
                    &native,
                    std.c.AT.SYMLINK_NOFOLLOW,
                ))) {
                    .SUCCESS => break :blk @intCast(native.dev),
                    .INTR => {},
                    .NOMEM => return error.SystemResources,
                    .MFILE => return error.ProcessFdQuotaExceeded,
                    .NFILE => return error.SystemFdQuotaExceeded,
                    else => return error.Unexpected,
                }
            }
        },
        else => 0,
    };
}

fn linuxDevice(major: u32, minor: u32) u64 {
    return (@as(u64, minor) & 0xff) |
        ((@as(u64, major) & 0xfff) << 8) |
        ((@as(u64, minor) & ~@as(u64, 0xff)) << 12) |
        ((@as(u64, major) & ~@as(u64, 0xfff)) << 32);
}

pub fn pathIsWithinDir(candidate_raw: []const u8, root_raw: []const u8) bool {
    const root = if (root_raw.len > 1) std.mem.trimEnd(u8, root_raw, "/\\") else root_raw;
    const candidate = if (candidate_raw.len > 1) std.mem.trimEnd(u8, candidate_raw, "/\\") else candidate_raw;
    if (root.len == 0 or candidate.len < root.len) return false;
    if (std.mem.eql(u8, candidate, root)) return true;
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    if (std.mem.eql(u8, root, "/")) return true;
    const sep = candidate[root.len];
    return sep == '/' or sep == '\\';
}

pub fn isWithinAnyDir(candidate_raw: []const u8, roots: []const []const u8) bool {
    for (roots) |root| {
        if (pathIsWithinDir(candidate_raw, root)) return true;
    }
    return false;
}

pub fn protectedHarnessRoots(arena: std.mem.Allocator, workspace_root: []const u8) ![]const []const u8 {
    return protectedHarnessRootsWithHome(arena, workspace_root, io_mod.getenv("HOME") orelse io_mod.getenv("USERPROFILE"));
}

pub fn protectedHarnessRootsWithHome(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    home_dir: ?[]const u8,
) ![]const []const u8 {
    const normalized_ws = if (workspace_root.len > 0)
        try std.fs.path.resolve(arena, &.{workspace_root})
    else
        "";
    const real_ws: ?[]const u8 = if (workspace_root.len > 0)
        io_mod.realpathAlloc(arena, workspace_root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        }
    else
        null;

    var roots: std.ArrayList([]const u8) = .empty;
    errdefer roots.deinit(arena);

    if (builtin_mod.os.tag != .windows) {
        try appendProtectedRootIfOutsideWorkspace(arena, &roots, normalized_ws, real_ws, "/logs/agent");
        try appendProtectedRootIfOutsideWorkspace(arena, &roots, normalized_ws, real_ws, "/root/.reirin");
    }
    if (home_dir) |home| {
        if (home.len > 0) {
            const home_reirin = try std.fs.path.resolve(arena, &.{ home, ".reirin" });
            try appendProtectedRootIfOutsideWorkspace(arena, &roots, normalized_ws, real_ws, home_reirin);
        }
    }

    return try roots.toOwnedSlice(arena);
}

fn appendProtectedRootIfOutsideWorkspace(
    arena: std.mem.Allocator,
    roots: *std.ArrayList([]const u8),
    normalized_ws: []const u8,
    real_ws: ?[]const u8,
    protected_root: []const u8,
) !void {
    if (pathIsWithinDir(normalized_ws, protected_root)) return;
    const real_protected: ?[]const u8 = io_mod.realpathAlloc(arena, protected_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (real_protected) |real_root| {
        if (real_ws) |ws| {
            if (pathIsWithinDir(ws, real_root)) return;
        }
        if (pathIsWithinDir(normalized_ws, real_root)) return;
    }
    try appendUniquePath(arena, roots, protected_root);
    if (real_protected) |real_root| {
        try appendUniquePath(arena, roots, real_root);
    }
}

fn appendUniquePath(
    arena: std.mem.Allocator,
    roots: *std.ArrayList([]const u8),
    candidate: []const u8,
) !void {
    for (roots.items) |existing| {
        if (std.mem.eql(u8, existing, candidate)) return;
    }
    try roots.append(arena, candidate);
}

pub fn isProtectedHarnessPath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    resolved_target: []const u8,
) !bool {
    const roots = try protectedHarnessRoots(arena, workspace_root);
    return isWithinAnyDir(resolved_target, roots);
}

pub fn resolveWorkspacePath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
    mode: types.ResolveMode,
) ![]const u8 {
    return resolvePath(arena, workspace_root, input_path, null, mode, .workspace_only);
}

pub fn resolveWorkspaceOrExternalPath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
) ![]const u8 {
    return resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace_root,
        input_path,
        io_mod.getenv("HOME"),
        .existing,
    );
}

/// Resolves decoded filename bytes without trimming or unescaping them.
/// The returned path is owned by `arena`; root and containment policy are unchanged.
pub fn resolve_workspace_or_external_literal_path(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    path: []const u8,
) ![]const u8 {
    return resolve_workspace_or_external_literal_path_with_home(arena, workspace_root, path, io_mod.getenv("HOME"));
}

/// Same literal policy with captured HOME bytes. The caller owns the result.
pub fn resolve_workspace_or_external_literal_path_with_home(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    path: []const u8,
    home_dir: ?[]const u8,
) ![]const u8 {
    return resolve_literal_path(arena, workspace_root, path, home_dir, .existing, .workspace_or_external);
}

pub fn resolveWorkspaceOrExternalCreatePath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
) ![]const u8 {
    return resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace_root,
        input_path,
        io_mod.getenv("HOME"),
        .create,
    );
}

pub fn resolveFileMutationTargetBounded(
    workspace_root: []const u8,
    input_path: []const u8,
    mode: types.ResolveMode,
    primary_path_scratch: []u8,
    secondary_path_scratch: []u8,
    component_scratch: []BoundedFileTargetComponent,
) FileTargetResolveError!BoundedFileTargetResolution {
    const cleaned = std.mem.trim(u8, input_path, path_entry_whitespace);
    if (cleaned.len == 0) return error.InvalidPath;

    const input = try resolveBoundedFileTargetInput(workspace_root, cleaned, secondary_path_scratch);
    return resolveBoundedAbsoluteFileTarget(
        workspace_root,
        input.absolute,
        input.external_intent,
        mode,
        primary_path_scratch,
        secondary_path_scratch,
        component_scratch,
    );
}

fn resolveWorkspaceOrExternalPathWithHome(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
    home_dir: ?[]const u8,
    mode: types.ResolveMode,
) ![]const u8 {
    const scope: PathScope = switch (mode) {
        .existing => .workspace_or_external,
        .create => .workspace_or_external_create,
    };
    return resolvePath(arena, workspace_root, input_path, home_dir, mode, scope);
}

fn resolvePath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
    home_dir: ?[]const u8,
    mode: types.ResolveMode,
    scope: PathScope,
) ![]const u8 {
    return resolve_literal_path(arena, workspace_root, std.mem.trim(u8, input_path, path_entry_whitespace), home_dir, mode, scope);
}

fn resolve_literal_path(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    path: []const u8,
    home_dir: ?[]const u8,
    mode: types.ResolveMode,
    scope: PathScope,
) ![]const u8 {
    if (path.len == 0) return error.InvalidPath;
    const input = try resolveInput(arena, workspace_root, path, home_dir, scope);

    const resolved = switch (mode) {
        .existing => try io_mod.realpathAlloc(arena, input.absolute),
        .create => if (scope == .workspace_or_external_create and input.external_intent)
            try resolveAbsoluteCreateTargetPath(arena, input.absolute, 0)
        else
            try resolveCreateTargetPath(arena, workspace_root, input.absolute),
    };

    if (!input.external_intent) try ensurePathInsideWorkspace(workspace_root, resolved);
    return resolved;
}

fn resolveInput(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    cleaned: []const u8,
    home_dir: ?[]const u8,
    scope: PathScope,
) !ResolvedInput {
    if (scope == .workspace_only) {
        return .{
            .absolute = if (std.fs.path.isAbsolute(cleaned))
                try std.fs.path.resolve(arena, &.{cleaned})
            else
                try std.fs.path.resolve(arena, &.{ workspace_root, cleaned }),
            .external_intent = false,
        };
    }

    return switch (try classifyExternalPathInput(cleaned)) {
        .absolute => |absolute| .{
            .absolute = try std.fs.path.resolve(arena, &.{absolute}),
            .external_intent = true,
        },
        .home_relative => |relative| blk: {
            const home = home_dir orelse return error.HomeNotSet;
            if (home.len == 0 or !std.fs.path.isAbsolute(home)) return error.InvalidPath;

            const expanded = if (relative.len == 0)
                home
            else
                try std.mem.concat(arena, u8, &.{ home, relative });
            break :blk .{
                .absolute = try std.fs.path.resolve(arena, &.{expanded}),
                .external_intent = true,
            };
        },
        .workspace_relative => |relative| blk: {
            const absolute = try std.fs.path.resolve(arena, &.{ workspace_root, relative });
            break :blk .{
                .absolute = absolute,
                .external_intent = !pathInside(workspace_root, absolute),
            };
        },
    };
}

fn classifyExternalPathInput(cleaned: []const u8) error{InvalidPath}!ExternalPathInput {
    if (std.fs.path.isAbsolute(cleaned)) return .{ .absolute = cleaned };
    if (std.mem.eql(u8, cleaned, "~")) return .{ .home_relative = "" };
    if (std.mem.startsWith(u8, cleaned, "~/")) {
        return .{ .home_relative = cleaned[1..] };
    }
    if (cleaned[0] == '~') return error.InvalidPath;
    return .{ .workspace_relative = cleaned };
}

fn resolveBoundedFileTargetInput(
    workspace_root: []const u8,
    cleaned: []const u8,
    scratch: []u8,
) FileTargetResolveError!ResolvedInput {
    return switch (try classifyExternalPathInput(cleaned)) {
        .absolute => |absolute| .{
            .absolute = try normalizeAbsolutePathInto(scratch, absolute),
            .external_intent = true,
        },
        .home_relative => |relative| blk: {
            const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
            if (home.len == 0 or !std.fs.path.isAbsolute(home)) return error.InvalidPath;
            break :blk .{
                .absolute = try normalizeBaseRelativePathInto(scratch, home, relative),
                .external_intent = true,
            };
        },
        .workspace_relative => |relative| blk: {
            if (workspace_root.len == 0 or !std.fs.path.isAbsolute(workspace_root)) {
                return error.WorkspaceUnavailable;
            }
            const absolute = try normalizeBaseRelativePathInto(scratch, workspace_root, relative);
            break :blk .{
                .absolute = absolute,
                .external_intent = !pathInside(workspace_root, absolute),
            };
        },
    };
}

fn resolveBoundedAbsoluteFileTarget(
    workspace_root: []const u8,
    initial_absolute: []const u8,
    external_intent: bool,
    mode: types.ResolveMode,
    primary_path_scratch: []u8,
    secondary_path_scratch: []u8,
    component_scratch: []BoundedFileTargetComponent,
) FileTargetResolveError!BoundedFileTargetResolution {
    if (primary_path_scratch.len == 0 or secondary_path_scratch.len == 0) return error.InvalidPath;

    var pending_scratch = secondary_path_scratch;
    var output_scratch = primary_path_scratch;
    var pending_path_len = initial_absolute.len;
    var symbolic_link_expansions: usize = 0;

    while (true) {
        const step = try traverseBoundedAbsoluteFileTarget(
            workspace_root,
            pending_scratch,
            pending_path_len,
            mode,
            output_scratch,
            component_scratch,
            &symbolic_link_expansions,
        );

        switch (step) {
            .restart_path_len => |restart_path_len| {
                if (!external_intent and !pathInside(workspace_root, output_scratch[0..restart_path_len])) {
                    return error.PathOutsideWorkspace;
                }

                const previous_pending = pending_scratch;
                pending_scratch = output_scratch;
                output_scratch = previous_pending;
                pending_path_len = restart_path_len;
            },
            .complete => |complete| {
                const canonical_target_path = output_scratch[0..complete.path_len];
                if (!external_intent and !pathInside(workspace_root, canonical_target_path)) {
                    return error.PathOutsideWorkspace;
                }

                if (output_scratch.ptr != primary_path_scratch.ptr) {
                    if (complete.path_len > primary_path_scratch.len) return error.InvalidPath;
                    @memmove(primary_path_scratch[0..complete.path_len], canonical_target_path);
                }

                return boundedResolution(
                    workspace_root,
                    primary_path_scratch[0..complete.path_len],
                    complete.anchor_path_end,
                    component_scratch[0..complete.component_count],
                );
            },
        }
    }
}

const BoundedTraversalStep = union(enum) {
    restart_path_len: usize,
    complete: struct {
        path_len: usize,
        anchor_path_end: usize,
        component_count: usize,
    },
};

fn traverseBoundedAbsoluteFileTarget(
    workspace_root: []const u8,
    pending_scratch: []u8,
    pending_path_len: usize,
    mode: types.ResolveMode,
    path_scratch: []u8,
    component_scratch: []BoundedFileTargetComponent,
    symbolic_link_expansions: *usize,
) FileTargetResolveError!BoundedTraversalStep {
    if (pending_path_len == 0 or pending_path_len > pending_scratch.len or path_scratch.len == 0) {
        return error.InvalidPath;
    }

    const absolute = pending_scratch[0..pending_path_len];
    path_scratch[0] = std.fs.path.sep;
    var path_len: usize = 1;
    var component_count: usize = 0;
    const workspace_target = pathInside(workspace_root, absolute);
    var workspace_anchor_end: ?usize = if (workspace_target and std.mem.eql(u8, workspace_root, "/"))
        1
    else
        null;

    const zio = io_mod.getIo();
    var current_dir = std.Io.Dir.openDirAbsolute(zio, "/", .{ .follow_symlinks = false }) catch |err| {
        return mapDirOpenError(err);
    };
    defer current_dir.close(zio);

    var iter = PathComponentIterator.init(absolute);
    if (!iter.hasNext()) {
        return .{ .complete = .{
            .path_len = path_len,
            .anchor_path_end = path_len,
            .component_count = 0,
        } };
    }

    while (iter.next()) |component| {
        const parent_path_end = path_len;
        const span = try appendBoundedPathComponent(path_scratch, &path_len, component);
        const is_final = !iter.hasNext();

        if (is_final) {
            _ = current_dir.statFile(zio, component, .{ .follow_symlinks = false }) catch |err| switch (mapStatFileError(err)) {
                error.FileNotFound => {
                    if (mode == .existing) return error.FileNotFound;
                    try appendBoundedRelativeComponent(component_scratch, &component_count, span);
                    return .{ .complete = .{
                        .path_len = path_len,
                        .anchor_path_end = if (workspace_target)
                            workspace_anchor_end orelse return error.PathOutsideWorkspace
                        else
                            parent_path_end,
                        .component_count = component_count,
                    } };
                },
                else => |mapped| return mapped,
            };

            if (workspace_target and std.mem.eql(u8, path_scratch[0..path_len], workspace_root)) {
                return .{ .complete = .{
                    .path_len = path_len,
                    .anchor_path_end = path_len,
                    .component_count = 0,
                } };
            }

            try appendBoundedRelativeComponent(component_scratch, &component_count, span);
            return .{ .complete = .{
                .path_len = path_len,
                .anchor_path_end = if (workspace_target)
                    workspace_anchor_end orelse return error.PathOutsideWorkspace
                else
                    parent_path_end,
                .component_count = component_count,
            } };
        }

        const next_dir = openBoundedChildDirNoFollow(current_dir, component) catch |err| switch (err) {
            error.FileNotFound => {
                if (mode == .existing) return error.FileNotFound;
                try appendBoundedRelativeComponent(component_scratch, &component_count, span);
                while (iter.next()) |missing_component| {
                    const missing_span = try appendBoundedPathComponent(path_scratch, &path_len, missing_component);
                    try appendBoundedRelativeComponent(component_scratch, &component_count, missing_span);
                }
                return .{ .complete = .{
                    .path_len = path_len,
                    .anchor_path_end = if (workspace_target)
                        workspace_anchor_end orelse return error.PathOutsideWorkspace
                    else
                        parent_path_end,
                    .component_count = component_count,
                } };
            },
            else => |mapped| return mapped,
        };

        if (next_dir == null) {
            const restart_path_len = try resolveBoundedIntermediateSymlink(
                current_dir,
                component,
                parent_path_end,
                iter.index,
                pending_scratch,
                pending_path_len,
                path_scratch,
                symbolic_link_expansions,
            );
            return .{ .restart_path_len = restart_path_len };
        }

        current_dir.close(zio);
        current_dir = next_dir.?;

        if (workspace_target) {
            if (workspace_anchor_end == null) {
                if (std.mem.eql(u8, path_scratch[0..path_len], workspace_root)) {
                    workspace_anchor_end = path_len;
                }
            } else {
                try appendBoundedRelativeComponent(component_scratch, &component_count, span);
            }
        }
    }

    return error.InvalidPath;
}

fn resolveBoundedIntermediateSymlink(
    parent: std.Io.Dir,
    component: []const u8,
    parent_path_end: usize,
    suffix_offset: usize,
    pending_scratch: []u8,
    pending_path_len: usize,
    output_scratch: []u8,
    symbolic_link_expansions: *usize,
) FileTargetResolveError!usize {
    if (symbolic_link_expansions.* >= max_symbolic_link_expansions) return error.SymLinkLoop;
    symbolic_link_expansions.* += 1;

    if (suffix_offset > pending_path_len) return error.InvalidPath;
    const suffix_len = pending_path_len - suffix_offset;
    if (suffix_len > pending_scratch.len) return error.InvalidPath;
    const suffix_start = pending_scratch.len - suffix_len;
    @memmove(
        pending_scratch[suffix_start .. suffix_start + suffix_len],
        pending_scratch[suffix_offset..pending_path_len],
    );

    const zio = io_mod.getIo();
    const link_len = parent.readLink(zio, component, pending_scratch[0..suffix_start]) catch |err| {
        return mapReadLinkError(err);
    };
    if (link_len == 0) return error.InvalidPath;

    const link_target = pending_scratch[0..link_len];
    var resolved_len: usize = if (std.fs.path.isAbsolute(link_target)) absolute: {
        if (output_scratch.len == 0) return error.InvalidPath;
        output_scratch[0] = std.fs.path.sep;
        break :absolute 1;
    } else parent_path_end;

    if (resolved_len > output_scratch.len) return error.InvalidPath;
    try normalizeRelativePathPartInto(output_scratch, &resolved_len, link_target);
    try normalizeRelativePathPartInto(
        output_scratch,
        &resolved_len,
        pending_scratch[suffix_start .. suffix_start + suffix_len],
    );
    return resolved_len;
}

const PathComponentIterator = struct {
    path: []const u8,
    index: usize,

    fn init(path: []const u8) PathComponentIterator {
        return .{
            .path = path,
            .index = if (path.len > 0 and path[0] == std.fs.path.sep) 1 else 0,
        };
    }

    fn next(self: *PathComponentIterator) ?[]const u8 {
        while (self.index < self.path.len and self.path[self.index] == std.fs.path.sep) {
            self.index += 1;
        }
        if (self.index >= self.path.len) return null;

        const start = self.index;
        while (self.index < self.path.len and self.path[self.index] != std.fs.path.sep) {
            self.index += 1;
        }
        const end = self.index;
        if (self.index < self.path.len) self.index += 1;
        return self.path[start..end];
    }

    fn hasNext(self: *const PathComponentIterator) bool {
        var copy = self.*;
        return copy.next() != null;
    }
};

fn boundedResolution(
    workspace_root: []const u8,
    canonical_target_path: []const u8,
    anchor_path_end: usize,
    relative_components: []const BoundedFileTargetComponent,
) BoundedFileTargetResolution {
    return .{
        .canonical_target_path = canonical_target_path,
        .anchor_path_end = anchor_path_end,
        .anchor_is_external = !pathInside(workspace_root, canonical_target_path[0..anchor_path_end]),
        .relative_components = relative_components,
    };
}

fn normalizeAbsolutePathInto(scratch: []u8, raw_path: []const u8) FileTargetResolveError![]const u8 {
    if (scratch.len == 0) return error.InvalidPath;

    scratch[0] = std.fs.path.sep;
    var len: usize = 1;
    try normalizeRelativePathPartInto(scratch, &len, raw_path);
    return scratch[0..len];
}

fn normalizeBaseRelativePathInto(
    scratch: []u8,
    base_abs: []const u8,
    relative_path: []const u8,
) FileTargetResolveError![]const u8 {
    if (scratch.len == 0) return error.InvalidPath;

    scratch[0] = std.fs.path.sep;
    var len: usize = 1;
    try normalizeRelativePathPartInto(scratch, &len, base_abs);
    try normalizeRelativePathPartInto(scratch, &len, relative_path);
    return scratch[0..len];
}

fn normalizeRelativePathPartInto(
    scratch: []u8,
    path_len: *usize,
    raw_path: []const u8,
) FileTargetResolveError!void {
    var index: usize = 0;
    while (index < raw_path.len) {
        while (index < raw_path.len and raw_path[index] == std.fs.path.sep) {
            index += 1;
        }
        if (index >= raw_path.len) return;

        const start = index;
        while (index < raw_path.len and raw_path[index] != std.fs.path.sep) : (index += 1) {
            if (raw_path[index] == 0) return error.InvalidPath;
        }
        const component = raw_path[start..index];

        if (std.mem.eql(u8, component, ".")) {
            continue;
        } else if (std.mem.eql(u8, component, "..")) {
            popNormalizedPathComponent(scratch, path_len);
        } else {
            _ = try appendBoundedPathComponent(scratch, path_len, component);
        }
    }
}

fn popNormalizedPathComponent(path: []const u8, path_len: *usize) void {
    if (path_len.* <= 1) return;

    var index = path_len.* - 1;
    while (index > 0 and path[index] != std.fs.path.sep) {
        index -= 1;
    }
    path_len.* = if (index == 0) 1 else index;
}

fn appendBoundedPathComponent(
    scratch: []u8,
    path_len: *usize,
    component: []const u8,
) FileTargetResolveError!BoundedFileTargetComponent {
    if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) {
        return error.InvalidPath;
    }

    const needs_separator = path_len.* > 1;
    const required_len = path_len.* + component.len + @intFromBool(needs_separator);
    if (required_len > scratch.len) return error.InvalidPath;

    if (needs_separator) {
        scratch[path_len.*] = std.fs.path.sep;
        path_len.* += 1;
    }

    const start = path_len.*;
    @memcpy(scratch[start .. start + component.len], component);
    path_len.* += component.len;
    return .{ .start = start, .end = path_len.* };
}

fn appendBoundedRelativeComponent(
    component_scratch: []BoundedFileTargetComponent,
    component_count: *usize,
    span: BoundedFileTargetComponent,
) FileTargetResolveError!void {
    if (component_count.* >= component_scratch.len) return error.TooManyPathComponents;
    component_scratch[component_count.*] = span;
    component_count.* += 1;
}

fn openBoundedChildDirNoFollow(parent: std.Io.Dir, component: []const u8) FileTargetResolveError!?std.Io.Dir {
    const zio = io_mod.getIo();
    return parent.openDir(zio, component, .{ .follow_symlinks = false }) catch |err| {
        const mapped = mapDirOpenError(err);
        if (mapped == error.NotDir) {
            const stat = parent.statFile(zio, component, .{ .follow_symlinks = false }) catch |stat_err| {
                return mapStatFileError(stat_err);
            };
            if (stat.kind == .sym_link) return null;
        }
        return mapped;
    };
}

fn mapDirOpenError(err: std.Io.Dir.OpenError) FileTargetResolveError {
    return switch (err) {
        error.FileNotFound => error.FileNotFound,
        error.NotDir => error.NotDir,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.SymLinkLoop => error.SymLinkLoop,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
        error.NoDevice => error.NoDevice,
        error.SystemResources => error.SystemResources,
        error.NetworkNotFound => error.NetworkNotFound,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
    };
}

fn mapStatFileError(err: std.Io.Dir.StatFileError) FileTargetResolveError {
    return switch (err) {
        error.PipeBusy => error.PipeBusy,
        error.NoDevice => error.NoDevice,
        error.NetworkNotFound => error.NetworkNotFound,
        error.AntivirusInterference => error.AntivirusInterference,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.SymLinkLoop => error.SymLinkLoop,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
        error.FileNotFound => error.FileNotFound,
        error.SystemResources => error.SystemResources,
        error.FileTooBig => error.FileTooBig,
        error.IsDir => error.IsDir,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.NotDir => error.NotDir,
        error.PathAlreadyExists => error.PathAlreadyExists,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.DeviceBusy => error.DeviceBusy,
        error.FileLocksUnsupported => error.FileLocksUnsupported,
        error.FileBusy => error.FileBusy,
        error.WouldBlock => error.WouldBlock,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
        error.Streaming => error.Streaming,
    };
}

fn mapReadLinkError(err: std.Io.Dir.ReadLinkError) FileTargetResolveError {
    return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.FileSystem => error.FileSystem,
        error.SymLinkLoop => error.SymLinkLoop,
        error.FileNotFound => error.FileNotFound,
        error.SystemResources => error.SystemResources,
        error.NotLink => error.NotLink,
        error.NotDir => error.NotDir,
        error.UnsupportedReparsePointType => error.UnsupportedReparsePointType,
        error.NetworkNotFound => error.NetworkNotFound,
        error.AntivirusInterference => error.AntivirusInterference,
        error.FileBusy => error.FileBusy,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
    };
}

fn resolveCreateTargetPath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    absolute: []const u8,
) ![]const u8 {
    return io_mod.realpathAlloc(arena, absolute) catch |err| switch (err) {
        error.FileNotFound => try resolveCreateTargetFromNearestExisting(arena, workspace_root, absolute),
        else => return err,
    };
}

pub fn resolveCreateTargetFromNearestExisting(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    absolute: []const u8,
) ![]const u8 {
    try ensureCreateTargetSymlinksInsideWorkspace(arena, workspace_root, absolute, 0);

    var missing_components: std.ArrayList([]const u8) = .empty;
    defer missing_components.deinit(arena);

    var current = absolute;
    while (true) {
        if (io_mod.realpathAlloc(arena, current)) |existing| {
            try ensurePathInsideWorkspace(workspace_root, existing);

            if (missing_components.items.len > 0) {
                var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), existing, .{});
                dir.close(io_mod.getIo());
            }

            var resolved = existing;
            var i = missing_components.items.len;
            while (i > 0) {
                i -= 1;
                resolved = try std.fs.path.join(arena, &.{ resolved, missing_components.items[i] });
            }
            return resolved;
        } else |err| switch (err) {
            error.FileNotFound => {
                const basename = std.fs.path.basename(current);
                if (basename.len == 0) return err;
                try missing_components.append(arena, basename);

                const parent = std.fs.path.dirname(current) orelse return err;
                if (std.mem.eql(u8, parent, current)) return err;
                current = parent;
            },
            else => return err,
        }
    }
}

fn resolveAbsoluteCreateTargetPath(
    arena: std.mem.Allocator,
    absolute: []const u8,
    depth: usize,
) anyerror![]const u8 {
    if (depth > 16) return error.PathOutsideWorkspace;

    return io_mod.realpathAlloc(arena, absolute) catch |err| switch (err) {
        error.FileNotFound => try resolveAbsoluteCreateTargetFromNearestExisting(arena, absolute, depth),
        else => return err,
    };
}

fn resolveAbsoluteCreateTargetFromNearestExisting(
    arena: std.mem.Allocator,
    absolute: []const u8,
    depth: usize,
) anyerror![]const u8 {
    var missing_components: std.ArrayList([]const u8) = .empty;
    defer missing_components.deinit(arena);

    var current = absolute;
    while (true) {
        if (io_mod.realpathAlloc(arena, current)) |existing| {
            if (missing_components.items.len > 0) {
                var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), existing, .{});
                dir.close(io_mod.getIo());
            }

            var resolved = existing;
            var i = missing_components.items.len;
            while (i > 0) {
                i -= 1;
                resolved = try std.fs.path.join(arena, &.{ resolved, missing_components.items[i] });
            }
            return resolved;
        } else |err| switch (err) {
            error.FileNotFound => {
                if (try symlinkTargetAbsolute(arena, current)) |target| {
                    var resolved_target = target;
                    var i = missing_components.items.len;
                    while (i > 0) {
                        i -= 1;
                        resolved_target = try std.fs.path.join(arena, &.{ resolved_target, missing_components.items[i] });
                    }
                    return resolveAbsoluteCreateTargetPath(arena, resolved_target, depth + 1);
                }

                const basename = std.fs.path.basename(current);
                if (basename.len == 0) return err;
                try missing_components.append(arena, basename);

                const parent = std.fs.path.dirname(current) orelse return err;
                if (std.mem.eql(u8, parent, current)) return err;
                current = parent;
            },
            else => return err,
        }
    }
}

fn ensureCreateTargetSymlinksInsideWorkspace(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    absolute: []const u8,
    depth: usize,
) !void {
    if (depth > 16) return error.PathOutsideWorkspace;

    var current = absolute;
    while (true) {
        if (io_mod.realpathAlloc(arena, current)) |existing| {
            try ensurePathInsideWorkspace(workspace_root, existing);
            return;
        } else |err| switch (err) {
            error.FileNotFound => {
                if (try symlinkTargetAbsolute(arena, current)) |target| {
                    try ensureCreateTargetSymlinksInsideWorkspace(arena, workspace_root, target, depth + 1);
                }

                const basename = std.fs.path.basename(current);
                if (basename.len == 0) return err;
                const parent = std.fs.path.dirname(current) orelse return err;
                if (std.mem.eql(u8, parent, current)) return err;
                current = parent;
            },
            else => return err,
        }
    }
}

fn symlinkTargetAbsolute(arena: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .sym_link) return null;

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.readLinkAbsolute(io_mod.getIo(), path, &buf);
    const target = buf[0..len];
    if (std.fs.path.isAbsolute(target)) {
        return try std.fs.path.resolve(arena, &.{target});
    }

    const parent = std.fs.path.dirname(path) orelse return error.PathOutsideWorkspace;
    return try std.fs.path.resolve(arena, &.{ parent, target });
}

pub fn ensurePathInsideWorkspace(workspace_root: []const u8, absolute: []const u8) !void {
    if (workspace_root.len == 0) return error.WorkspaceUnavailable;
    if (!pathInside(workspace_root, absolute)) return error.PathOutsideWorkspace;
}

pub fn workspaceRelativePath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    absolute: []const u8,
) ![]const u8 {
    if (!pathInside(workspace_root, absolute)) return mem_utils.dupe(arena, absolute);
    return std.fs.path.relative(arena, "/", null, workspace_root, absolute);
}

pub fn pathInside(root: []const u8, candidate: []const u8) bool {
    if (std.mem.eql(u8, root, candidate)) return true;
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    if (root.len == 0) return false;
    if (root[root.len - 1] == std.fs.path.sep) return true;
    return candidate.len > root.len and candidate[root.len] == std.fs.path.sep;
}

test "pathInside preserves exact child empty-root and prefix semantics" {
    try std.testing.expect(pathInside("/workspace", "/workspace"));
    try std.testing.expect(pathInside("/workspace", "/workspace/file.txt"));
    try std.testing.expect(pathInside("/workspace/", "/workspace/file.txt"));
    try std.testing.expect(pathInside("", ""));
    try std.testing.expect(!pathInside("", "/workspace"));
    try std.testing.expect(!pathInside("/workspace", "/workspace-evil/file.txt"));
}

fn writeTestFile(dir: std.Io.Dir, path: []const u8, content: []const u8) !void {
    var file = try dir.createFile(io_mod.getIo(), path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

fn createTestSymlinkOrSkip(dir: std.Io.Dir, target_path: []const u8, link_path: []const u8, is_directory: bool) !void {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "symlink fixtures require POSIX support");
    dir.symLink(io_mod.getIo(), target_path, link_path, .{ .is_directory = is_directory }) catch |err| {
        if (err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "Permission" ++ "Denied")) {
            return test_tier.skip(.platform_unsupported, "symlink creation is not permitted");
        }
        return err;
    };
}

test "bounded resolver anchors existing workspace target at workspace root" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/src");
    try writeTestFile(tmp.dir, "workspace/src/file.txt", "inside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const expected = try std.fs.path.join(arena, &.{ workspace, "src", "file.txt" });

    var primary: [std.fs.max_path_bytes]u8 = undefined;
    var secondary: [std.fs.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    const resolved = try resolveFileMutationTargetBounded(
        workspace,
        "src/file.txt",
        .existing,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(expected, resolved.canonical_target_path);
    try std.testing.expectEqual(workspace.len, resolved.anchor_path_end);
    try std.testing.expect(!resolved.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 2), resolved.relative_components.len);
    try std.testing.expectEqualStrings("src", resolved.canonical_target_path[resolved.relative_components[0].start..resolved.relative_components[0].end]);
    try std.testing.expectEqualStrings("file.txt", resolved.canonical_target_path[resolved.relative_components[1].start..resolved.relative_components[1].end]);
}

test "bounded resolver anchors existing explicit external target at parent" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "external/file.txt", "outside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external_parent = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external_parent);
    const external = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/file.txt");

    var primary: [std.fs.max_path_bytes]u8 = undefined;
    var secondary: [std.fs.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    const resolved = try resolveFileMutationTargetBounded(
        workspace,
        external,
        .existing,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(external, resolved.canonical_target_path);
    try std.testing.expectEqual(external_parent.len, resolved.anchor_path_end);
    try std.testing.expect(resolved.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 1), resolved.relative_components.len);
    try std.testing.expectEqualStrings("file.txt", resolved.canonical_target_path[resolved.relative_components[0].start..resolved.relative_components[0].end]);
}

test "bounded resolver resolves missing external targets below existing parents without creating anything" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var primary: [std.fs.max_path_bytes]u8 = undefined;
    var secondary: [std.fs.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    const expected_final = try std.fs.path.join(arena, &.{ external, "missing.txt" });
    const final = try resolveFileMutationTargetBounded(workspace, expected_final, .create, &primary, &secondary, &components);
    try std.testing.expectEqualStrings(expected_final, final.canonical_target_path);
    try std.testing.expectEqual(external.len, final.anchor_path_end);
    try std.testing.expect(final.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 1), final.relative_components.len);
    try std.testing.expectEqualStrings("missing.txt", final.canonical_target_path[final.relative_components[0].start..final.relative_components[0].end]);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), expected_final, .{ .follow_symlinks = false }));

    const expected_nested = try std.fs.path.join(arena, &.{ external, "new-parent", "target.txt" });
    const nested = try resolveFileMutationTargetBounded(workspace, expected_nested, .create, &primary, &secondary, &components);
    try std.testing.expectEqualStrings(expected_nested, nested.canonical_target_path);
    try std.testing.expectEqual(external.len, nested.anchor_path_end);
    try std.testing.expectEqual(@as(usize, 2), nested.relative_components.len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "external/new-parent", .{ .follow_symlinks = false }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), expected_nested, .{ .follow_symlinks = false }));
}

test "bounded resolver rejects component scratch overflow" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var primary: [std.fs.max_path_bytes]u8 = undefined;
    var secondary: [std.fs.max_path_bytes]u8 = undefined;
    var components: [2]BoundedFileTargetComponent = undefined;

    try std.testing.expectError(
        error.TooManyPathComponents,
        resolveFileMutationTargetBounded(
            workspace,
            "missing/parent/file.txt",
            .create,
            &primary,
            &secondary,
            &components,
        ),
    );
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "workspace/missing", .{ .follow_symlinks = false }));
}

test "bounded resolver resolves contained intermediate symlinks and preserves final symlink entry" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "symlink fixtures require POSIX support");

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/real");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "workspace/real/target.txt", "inside");
    try writeTestFile(tmp.dir, "external/target.txt", "outside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const expected_contained = try std.fs.path.join(arena, &.{ workspace, "real", "target.txt" });
    const external_file = try std.fs.path.join(arena, &.{ external, "target.txt" });
    const expected_missing = try std.fs.path.join(arena, &.{ workspace, "real", "missing-parent", "target.txt" });
    const expected_final_link = try std.fs.path.join(arena, &.{ workspace, "final-link.txt" });

    try createTestSymlinkOrSkip(tmp.dir, "real", "workspace/contained-dir-link", true);
    try createTestSymlinkOrSkip(tmp.dir, "real/missing-parent", "workspace/missing-dir-link", true);
    try createTestSymlinkOrSkip(tmp.dir, external, "workspace/external-dir-link", true);
    try createTestSymlinkOrSkip(tmp.dir, external_file, "workspace/final-link.txt", false);

    var primary: [std.fs.max_path_bytes]u8 = undefined;
    var secondary: [std.fs.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    const contained = try resolveFileMutationTargetBounded(
        workspace,
        "contained-dir-link/target.txt",
        .existing,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(expected_contained, contained.canonical_target_path);
    try std.testing.expectEqual(workspace.len, contained.anchor_path_end);
    try std.testing.expect(!contained.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 2), contained.relative_components.len);
    try std.testing.expectEqualStrings("real", contained.canonical_target_path[contained.relative_components[0].start..contained.relative_components[0].end]);
    try std.testing.expectEqualStrings("target.txt", contained.canonical_target_path[contained.relative_components[1].start..contained.relative_components[1].end]);

    const missing = try resolveFileMutationTargetBounded(
        workspace,
        "missing-dir-link/target.txt",
        .create,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(expected_missing, missing.canonical_target_path);
    try std.testing.expectEqual(workspace.len, missing.anchor_path_end);
    try std.testing.expect(!missing.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 3), missing.relative_components.len);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), expected_missing, .{ .follow_symlinks = false }));

    try std.testing.expectError(
        error.PathOutsideWorkspace,
        resolveFileMutationTargetBounded(
            workspace,
            "external-dir-link/target.txt",
            .existing,
            &primary,
            &secondary,
            &components,
        ),
    );

    const resolved = try resolveFileMutationTargetBounded(
        workspace,
        "final-link.txt",
        .existing,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(expected_final_link, resolved.canonical_target_path);
    try std.testing.expect(!std.mem.eql(u8, external_file, resolved.canonical_target_path));
    try std.testing.expectEqual(workspace.len, resolved.anchor_path_end);
    try std.testing.expect(!resolved.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 1), resolved.relative_components.len);
    try std.testing.expectEqualStrings("final-link.txt", resolved.canonical_target_path[resolved.relative_components[0].start..resolved.relative_components[0].end]);
}

test "bounded resolver reports intermediate symlink loops" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "symlink fixtures require POSIX support");

    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    try createTestSymlinkOrSkip(tmp.dir, "loop-b", "workspace/loop-a", true);
    try createTestSymlinkOrSkip(tmp.dir, "loop-a", "workspace/loop-b", true);

    var primary: [std.fs.max_path_bytes]u8 = undefined;
    var secondary: [std.fs.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    try std.testing.expectError(
        error.SymLinkLoop,
        resolveFileMutationTargetBounded(
            workspace,
            "loop-a/target.txt",
            .existing,
            &primary,
            &secondary,
            &components,
        ),
    );
}

test "ensurePathInsideWorkspace enforces root and component boundaries" {
    const cases = [_]struct { root: []const u8, path: []const u8, inside: bool }{
        .{ .root = "/home/user/project", .path = "/home/user/project", .inside = true },
        .{ .root = "/home/user/project", .path = "/home/user/project/src/main.zig", .inside = true },
        .{ .root = "/home/user/project/", .path = "/home/user/project/src/main.zig", .inside = true },
        .{ .root = "/home/user/project/", .path = "/home/user/project-other/src/main.zig", .inside = false },
        .{ .root = "/home/user/project", .path = "/home/user/other/file.txt", .inside = false },
        .{ .root = "/home/user/proj", .path = "/home/user/project/file.txt", .inside = false },
    };
    for (cases) |case| {
        if (case.inside) {
            try ensurePathInsideWorkspace(case.root, case.path);
        } else {
            try std.testing.expectError(error.PathOutsideWorkspace, ensurePathInsideWorkspace(case.root, case.path));
        }
    }
    try std.testing.expectError(error.WorkspaceUnavailable, ensurePathInsideWorkspace("", "/some/path"));
}

test "workspaceRelativePath returns relative paths inside workspace and absolute paths outside" {
    const alloc = std.testing.allocator;

    const relative = try workspaceRelativePath(alloc, "/home/user/project", "/home/user/project/src/main.zig");
    defer alloc.free(relative);
    try std.testing.expectEqualStrings("src/main.zig", relative);

    const outside = try workspaceRelativePath(alloc, "/home/user/project", "/etc/passwd");
    defer alloc.free(outside);
    try std.testing.expectEqualStrings("/etc/passwd", outside);
}

test "resolveWorkspacePath rejects empty and whitespace-only inputs" {
    const alloc = std.testing.allocator;

    const empty = resolveWorkspacePath(alloc, "/tmp/ws", "", .create);
    try std.testing.expectError(error.InvalidPath, empty);

    const whitespace = resolveWorkspacePath(alloc, "/tmp/ws", "   \t\n  ", .create);
    try std.testing.expectError(error.InvalidPath, whitespace);
}

test "workspace resolvers reject traversal absolute and sibling-prefix escapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "workspace-other");
    try tmp.dir.createDirPath(std.testing.io, "external");
    try writeTestFile(tmp.dir, "external/file.txt", "outside");
    try writeTestFile(tmp.dir, "workspace-other/file.txt", "sibling");
    const workspace = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace");
    const outside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/file.txt");
    const sibling = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace-other/file.txt");
    for ([_]types.ResolveMode{ .existing, .create }) |mode| {
        for ([_][]const u8{ "../external/file.txt", "nested/../../external/file.txt", "../workspace-other/file.txt", outside, sibling }) |input| {
            try std.testing.expectError(error.PathOutsideWorkspace, resolveWorkspacePath(arena, workspace, input, mode));
        }
    }
    const missing_outside = try std.fs.path.join(arena, &.{ std.fs.path.dirname(outside).?, "new", "file.txt" });
    for ([_][]const u8{ "../external/new/file.txt", missing_outside }) |input| {
        try std.testing.expectError(error.PathOutsideWorkspace, resolveWorkspacePath(arena, workspace, input, .create));
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "external/new", .{}));
}

test "workspace resolvers reject intermediate symlink escapes for reads and creates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/inside");
    try tmp.dir.createDirPath(std.testing.io, "external");
    try writeTestFile(tmp.dir, "external/file.txt", "outside");
    try writeTestFile(tmp.dir, "workspace/inside/file.txt", "inside");
    try createTestSymlinkOrSkip(tmp.dir, "../external", "workspace/escape", true);
    try createTestSymlinkOrSkip(tmp.dir, "inside", "workspace/contained", true);
    const workspace = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace");
    const inside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace/inside/file.txt");
    for ([_]types.ResolveMode{ .existing, .create }) |mode| {
        try std.testing.expectEqualStrings(inside, try resolveWorkspacePath(arena, workspace, "contained/file.txt", mode));
        try std.testing.expectError(error.PathOutsideWorkspace, resolveWorkspacePath(arena, workspace, "escape/file.txt", mode));
    }
    try std.testing.expectError(error.PathOutsideWorkspace, resolveWorkspacePath(arena, workspace, "escape/missing/file.txt", .create));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "external/missing", .{}));
}

test "literal path resolution preserves filename spaces while raw entry trims" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = " name ", .data = "literal" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "name", .data = "raw" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const literal = try resolve_workspace_or_external_literal_path(alloc, root, " name ");
    defer alloc.free(literal);
    const raw = try resolveWorkspaceOrExternalPath(alloc, root, " name ");
    defer alloc.free(raw);
    const expected = try std.fs.path.join(alloc, &.{ root, " name " });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, literal);
    try std.testing.expectEqualStrings("name", std.fs.path.basename(raw));
    try std.testing.expectError(error.InvalidPath, resolve_workspace_or_external_literal_path(alloc, root, ""));
}

test "external resolver expands home and canonicalizes relative and absolute aliases" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "home/reirin-path-fixture.txt", "home");
    try writeTestFile(tmp.dir, "external/reirin-path-fixture.txt", "external");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const home_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home/reirin-path-fixture.txt");
    const external_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/reirin-path-fixture.txt");

    const from_home = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~/reirin-path-fixture.txt",
        home,
        .existing,
    );
    const from_relative = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "../external/reirin-path-fixture.txt",
        home,
        .existing,
    );
    const from_absolute = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        external_file,
        home,
        .existing,
    );

    try std.testing.expectEqualStrings(home_file, from_home);
    try std.testing.expectEqualStrings(external_file, from_relative);
    try std.testing.expectEqualStrings(external_file, from_absolute);
}

test "external resolver supports create targets below home and outside workspace" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "external/existing.txt", "outside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const external_target = try std.fs.path.join(arena, &.{ external, "new", "nested.txt" });
    const home_target = try std.fs.path.join(arena, &.{ home, "new", "nested.txt" });

    const from_relative = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "../external/new/nested.txt",
        home,
        .create,
    );
    const from_absolute = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        external_target,
        home,
        .create,
    );
    const from_home = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~/new/nested.txt",
        home,
        .create,
    );

    try std.testing.expectEqualStrings(external_target, from_relative);
    try std.testing.expectEqualStrings(external_target, from_absolute);
    try std.testing.expectEqualStrings(home_target, from_home);

    const existing_outside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/existing.txt");
    const missing_inside = try std.fs.path.join(arena, &.{ workspace, "missing", "new.txt" });
    try std.testing.expectEqualStrings(
        existing_outside,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, existing_outside, null, .create),
    );
    try std.testing.expectEqualStrings(
        missing_inside,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, missing_inside, null, .create),
    );
}

test "external resolver handles exact home root and normalized home escapes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "home/reirin-path-fixture.txt", "home");
    try writeTestFile(tmp.dir, "external/reirin-path-fixture.txt", "external");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const home_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home/reirin-path-fixture.txt");
    const external_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/reirin-path-fixture.txt");

    const exact_home = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "~", home, .existing);
    const slash_home = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "~/", home, .existing);
    const escaped_home = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~/../external/reirin-path-fixture.txt",
        home,
        .existing,
    );
    const redundant_separator = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~//reirin-path-fixture.txt",
        home,
        .existing,
    );
    const filesystem_root = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "~", "/", .existing);

    try std.testing.expectEqualStrings(home, exact_home);
    try std.testing.expectEqualStrings(home, slash_home);
    try std.testing.expectEqualStrings(external_file, escaped_home);
    try std.testing.expectEqualStrings(home_file, redundant_separator);
    try std.testing.expectEqualStrings("/", filesystem_root);
}

test "external resolver rejects invalid home inputs and unsupported tilde forms" {
    const alloc = std.testing.allocator;

    try std.testing.expectError(
        error.HomeNotSet,
        resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", "~", null, .existing),
    );
    try std.testing.expectError(
        error.InvalidPath,
        resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", "~", "", .existing),
    );
    try std.testing.expectError(
        error.InvalidPath,
        resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", "~", "relative/home", .existing),
    );
    try std.testing.expectError(
        error.HomeNotSet,
        resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", "~/file.txt", null, .existing),
    );
    try std.testing.expectError(
        error.HomeNotSet,
        resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", "~//file.txt", null, .existing),
    );

    const invalid_paths = [_][]const u8{
        "~other",
        "~other/file.txt",
        "~notes.txt",
        "~+",
        "~-",
        "~~",
        "~\\file.txt",
        "~ user/file.txt",
        "",
        " \t\r\n ",
    };
    for (invalid_paths) |input_path| {
        try std.testing.expectError(
            error.InvalidPath,
            resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", input_path, "/tmp/home", .existing),
        );
    }
}

test "external resolver follows home symlinks but rejects workspace-relative symlink escapes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "external/reirin-path-fixture.txt", "external");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const external_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/reirin-path-fixture.txt");

    try createTestSymlinkOrSkip(tmp.dir, external, "home/external-link", true);
    try createTestSymlinkOrSkip(tmp.dir, external, "workspace/external-link", true);

    const from_home_link = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~/external-link/reirin-path-fixture.txt",
        home,
        .existing,
    );
    try std.testing.expectEqualStrings(external_file, from_home_link);

    try std.testing.expectError(
        error.PathOutsideWorkspace,
        resolveWorkspaceOrExternalPathWithHome(
            arena,
            workspace,
            "external-link/reirin-path-fixture.txt",
            home,
            .existing,
        ),
    );
}

test "external resolver preserves workspace intent for lexical re-entry" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "workspace/inside.txt", "inside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const inside_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace/inside.txt");
    const create_target = try std.fs.path.join(arena, &.{ workspace, "new", "nested.txt" });

    const existing = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "../workspace/inside.txt",
        null,
        .existing,
    );
    const create = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "../workspace/new/nested.txt",
        null,
        .create,
    );

    try std.testing.expectEqualStrings(inside_file, existing);
    try std.testing.expectEqualStrings(create_target, create);

    try createTestSymlinkOrSkip(tmp.dir, external, "workspace/outside-link", true);
    try std.testing.expectError(
        error.PathOutsideWorkspace,
        resolveWorkspaceOrExternalPathWithHome(
            arena,
            workspace,
            "../workspace/outside-link/new.txt",
            null,
            .create,
        ),
    );
}

test "external resolver normalizes aliases without shell expansion" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/$HOME");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/*");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "workspace/inside.txt", "inside");
    try writeTestFile(tmp.dir, "workspace/$HOME/literal.txt", "literal-home");
    try writeTestFile(tmp.dir, "workspace/*/literal.txt", "literal-star");
    try writeTestFile(tmp.dir, "home/home.txt", "home");
    try writeTestFile(tmp.dir, "external/outside.txt", "outside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const home_with_separator = try std.fmt.allocPrint(arena, "{s}/", .{home});
    const inside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace/inside.txt");
    const literal_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace/$HOME/literal.txt");
    const literal_star = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace/*/literal.txt");
    const home_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home/home.txt");
    const external_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/outside.txt");

    try std.testing.expectEqualStrings(
        inside,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, " ./nested/../inside.txt ", home, .existing),
    );
    try std.testing.expectEqualStrings(
        external_file,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "../external/./nested/../outside.txt", home, .existing),
    );
    try std.testing.expectEqualStrings(
        home_file,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "~///./home.txt", home_with_separator, .existing),
    );
    try std.testing.expectEqualStrings(
        literal_home,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "$HOME/literal.txt", home, .existing),
    );
    try std.testing.expectEqualStrings(
        literal_star,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "*/literal.txt", home, .existing),
    );
}

test "external resolver accepts deep lexical traversal to filesystem root" {
    const alloc = std.testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    for (0..128) |_| try input.appendSlice(alloc, "../");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const resolved = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        "/tmp/reirin/deep/workspace",
        input.items,
        null,
        .existing,
    );
    try std.testing.expectEqualStrings("/", resolved);
}

test "external resolver canonicalizes a symlinked home root" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try writeTestFile(tmp.dir, "home/file.txt", "home");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    try createTestSymlinkOrSkip(tmp.dir, home, "home-link", true);

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const home_link = try std.fs.path.join(arena, &.{ root, "home-link" });
    const home_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home/file.txt");

    const resolved = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~/file.txt",
        home_link,
        .existing,
    );
    try std.testing.expectEqualStrings(home_file, resolved);
}

test "workspace-only resolver keeps tilde literal and rejects relative escapes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/~");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "workspace/~/literal.txt", "literal");
    try writeTestFile(tmp.dir, "external/outside.txt", "outside");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const literal = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace/~/literal.txt");

    try std.testing.expectEqualStrings(
        literal,
        try resolveWorkspacePath(arena, workspace, "~/literal.txt", .existing),
    );
    try std.testing.expectError(
        error.PathOutsideWorkspace,
        resolveWorkspacePath(arena, workspace, "../external/outside.txt", .existing),
    );
}

test "resolveWorkspaceOrExternalCreatePath resolves dangling symlink targets outside workspace" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "allowed");
    try tmp.dir.createDirPath(io_mod.getIo(), "actual");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const actual_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "actual");
    defer alloc.free(actual_dir);
    const actual_missing = try std.fs.path.join(arena, &.{ actual_dir, "missing.txt" });
    try createTestSymlinkOrSkip(tmp.dir, actual_missing, "allowed/link.txt", false);

    const link_path = try io_mod.dirRealpathAlloc(arena, tmp.dir, "allowed");
    const requested = try std.fs.path.join(arena, &.{ link_path, "link.txt" });

    const resolved = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, requested, null, .create);
    try std.testing.expectEqualStrings(actual_missing, resolved);
}

test "resolveWorkspacePath create judges dangling symlinks by their final target" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const external_missing = try std.fs.path.join(arena, &.{ external, "missing.txt" });
    try createTestSymlinkOrSkip(tmp.dir, external_missing, "workspace/outside-link", false);
    try createTestSymlinkOrSkip(tmp.dir, external, "workspace/inner", true);
    try createTestSymlinkOrSkip(tmp.dir, "inner/missing.txt", "workspace/outer-link", false);
    try createTestSymlinkOrSkip(tmp.dir, "missing-inside.txt", "workspace/inside-link", false);

    try std.testing.expectError(error.PathOutsideWorkspace, resolveWorkspacePath(arena, workspace, "outside-link", .create));
    try std.testing.expectError(error.PathOutsideWorkspace, resolveWorkspacePath(arena, workspace, "outer-link", .create));

    const resolved = try resolveWorkspacePath(arena, workspace, "inside-link", .create);
    const expected = try std.fs.path.join(arena, &.{ workspace, "inside-link" });
    try std.testing.expectEqualStrings(expected, resolved);
}

test "protectedHarnessRoots respects workspace inside protected directory exception" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const normal_roots = try protectedHarnessRootsWithHome(arena, "/app/project", "/tmp/reirin-test-home");
    try std.testing.expect(isWithinAnyDir("/tmp/reirin-test-home/.reirin/canary.txt", normal_roots));
    try std.testing.expect(!isWithinAnyDir("/tmp/reirin-test-home/.reirin-other/canary.txt", normal_roots));
    if (builtin_mod.os.tag != .windows) {
        try std.testing.expect(isWithinAnyDir("/logs/agent/run.log", normal_roots));
        try std.testing.expect(!isWithinAnyDir("/logs/urgent/run.log", normal_roots));
        try std.testing.expect(isWithinAnyDir("/root/.reirin/config.json", normal_roots));
    }

    const inside_home_reirin = try protectedHarnessRootsWithHome(arena, "/tmp/reirin-test-home/.reirin/sub", "/tmp/reirin-test-home");
    try std.testing.expect(!isWithinAnyDir("/tmp/reirin-test-home/.reirin/canary.txt", inside_home_reirin));
    if (builtin_mod.os.tag != .windows) {
        try std.testing.expect(isWithinAnyDir("/logs/agent/run.log", inside_home_reirin));
    }
}
