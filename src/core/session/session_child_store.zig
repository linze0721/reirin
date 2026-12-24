const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const config_runtime = @import("../config/config_runtime.zig");
const io_mod = @import("../shared/io.zig");
const test_tier = @import("test_tier");

const Allocator = std.mem.Allocator;
const private_dir_permissions = io_mod.private_dir_permissions;
const private_file_permissions = io_mod.private_file_permissions;

pub const ManagedChildKind = enum {
    command_artifacts,
    browser_artifacts,
    tool_results,
    subagent_control,
    terminal_state,
    terminal_proofs,
};

pub const Mode = enum {
    read_only,
    writable,
};

pub const Options = struct {
    replace_ops: io_mod.DurableOps = .{},
    lock_ops: io_mod.LockOps = .{},
};

pub const SubagentControlInitError = error{
    OutOfMemory,
    SessionPathUnsafe,
    PrivateStatePermissionsUnsupported,
    SessionChildStoreFailed,
};

pub const TerminalInitError = SubagentControlInitError;

pub const AdvisoryLockError = error{
    OutOfMemory,
    InvalidManagedChildName,
    SessionChildReadOnly,
    SessionPathUnsafe,
    PrivateStatePermissionsUnsupported,
    LockBusy,
    LockUnsupported,
    SessionChildStoreFailed,
};

pub const ManagedStat = struct {
    size: u64,
    modified_at_ns: i128,
};

pub const ManagedEntry = struct {
    relative_name: []u8,
    display_path: ?[]u8,

    pub fn deinit(self: *ManagedEntry, alloc: Allocator) void {
        mem_utils.free(alloc, self.relative_name);
        if (self.display_path) |path| mem_utils.free(alloc, path);
        self.* = undefined;
    }
};

pub const ManagedEntryList = struct {
    alloc: Allocator,
    names: [][]u8,

    pub fn deinit(self: *ManagedEntryList) void {
        for (self.names) |name| mem_utils.free(self.alloc, name);
        mem_utils.free(self.alloc, self.names);
        self.* = undefined;
    }
};

const ManagedFileImpl = struct {
    alloc: Allocator,
    file: std.Io.File,
    relative_name: []u8,
    display_path: ?[]u8,
};

pub const ManagedFile = struct {
    impl: *ManagedFileImpl,

    pub fn deinit(self: *ManagedFile) void {
        self.impl.file.close(io_mod.getIo());
        self.impl.alloc.free(self.impl.relative_name);
        if (self.impl.display_path) |path| self.impl.alloc.free(path);
        const alloc = self.impl.alloc;
        alloc.destroy(self.impl);
        self.* = undefined;
    }

    pub fn writeAll(self: *ManagedFile, bytes: []const u8) !void {
        try self.impl.file.writeStreamingAll(io_mod.getIo(), bytes);
    }

    pub fn sync(self: *ManagedFile) !void {
        try io_mod.syncFile(self.impl.file);
    }

    pub fn readToEnd(
        self: *ManagedFile,
        alloc: Allocator,
        max_bytes: usize,
    ) ![]u8 {
        // Reader.allocRemaining rejects when its limit is reached, before
        // observing EOF. Reserve one probe byte so max_bytes is inclusive.
        return io_mod.readFileToEnd(alloc, &self.impl.file, max_bytes +| 1);
    }

    pub fn stat(self: *ManagedFile) !ManagedStat {
        return managedStat(self.impl.file);
    }

    pub fn readRange(
        self: *ManagedFile,
        alloc: Allocator,
        start: u64,
        len: usize,
    ) ![]u8 {
        if (len == 0) return mem_utils.dupe(alloc, "");
        var read_buf: [8192]u8 = undefined;
        var reader = self.impl.file.reader(io_mod.getIo(), &read_buf);
        try reader.seekTo(start);
        const out = try alloc.alloc(u8, len);
        errdefer mem_utils.free(alloc, out);
        const read_len = try reader.interface.readSliceShort(out);
        if (read_len == out.len) return out;
        return alloc.realloc(out, read_len);
    }

    pub fn readRangeInto(
        self: *ManagedFile,
        start: u64,
        out: []u8,
    ) !usize {
        if (out.len == 0) return 0;
        var read_buf: [8192]u8 = undefined;
        var reader = self.impl.file.reader(io_mod.getIo(), &read_buf);
        try reader.seekTo(start);
        var total: usize = 0;
        while (total < out.len) {
            const read_len = try reader.interface.readSliceShort(out[total..]);
            if (read_len == 0) break;
            total += read_len;
        }
        return total;
    }

    pub fn displayPath(self: ManagedFile) ?[]const u8 {
        return self.impl.display_path;
    }
};

const CapabilityImpl = struct {
    alloc: Allocator,
    mode: Mode,
    session_dir: io_mod.VerifiedDir,
    display_session_path: []u8,
    direct_kind: ?ManagedChildKind = null,
    direct_display_route: ?[]u8 = null,
    replace_ops: io_mod.DurableOps,
    lock_ops: io_mod.LockOps,
    allowed_kind: ?ManagedChildKind = null,
    logs_parent: ?io_mod.VerifiedDir = null,
    command_artifacts: ?io_mod.VerifiedDir = null,
    artifacts_parent: ?io_mod.VerifiedDir = null,
    browser_artifacts: ?io_mod.VerifiedDir = null,
    tool_results: ?io_mod.VerifiedDir = null,
    subagent_control: ?io_mod.VerifiedDir = null,
    terminal_parent: ?io_mod.VerifiedDir = null,
    terminal_state: ?io_mod.VerifiedDir = null,
    terminal_proofs: ?io_mod.VerifiedDir = null,
    indeterminate_names: [@typeInfo(ManagedChildKind).@"enum".fields.len]?[]u8 =
        [_]?[]u8{null} ** @typeInfo(ManagedChildKind).@"enum".fields.len,

    fn deinit(self: *CapabilityImpl) void {
        closeOptionalDir(&self.command_artifacts);
        closeOptionalDir(&self.logs_parent);
        closeOptionalDir(&self.browser_artifacts);
        closeOptionalDir(&self.artifacts_parent);
        closeOptionalDir(&self.tool_results);
        closeOptionalDir(&self.subagent_control);
        closeOptionalDir(&self.terminal_state);
        closeOptionalDir(&self.terminal_proofs);
        closeOptionalDir(&self.terminal_parent);
        self.session_dir.close();
        mem_utils.free(self.alloc, self.display_session_path);
        if (self.direct_display_route) |path| mem_utils.free(self.alloc, path);
        for (&self.indeterminate_names) |*name| {
            if (name.*) |owned| mem_utils.free(self.alloc, owned);
            name.* = null;
        }
    }

    fn route(
        self: *CapabilityImpl,
        kind: ManagedChildKind,
        create_if_missing: bool,
    ) !?*io_mod.VerifiedDir {
        if (self.allowed_kind) |allowed| {
            if (kind != allowed) return error.SessionChildStoreFailed;
        }
        if (self.direct_kind) |direct_kind| {
            if (kind != direct_kind) return error.SessionChildStoreFailed;
            return self.directRoute(kind);
        }
        return switch (kind) {
            .command_artifacts => blk: {
                const parent = try self.ensureComponent(
                    &self.session_dir,
                    &self.logs_parent,
                    "logs",
                    create_if_missing,
                ) orelse break :blk null;
                break :blk self.ensureComponent(
                    parent,
                    &self.command_artifacts,
                    "commands",
                    create_if_missing,
                );
            },
            .browser_artifacts => blk: {
                const parent = try self.ensureComponent(
                    &self.session_dir,
                    &self.artifacts_parent,
                    "artifacts",
                    create_if_missing,
                ) orelse break :blk null;
                break :blk self.ensureComponent(
                    parent,
                    &self.browser_artifacts,
                    "browser",
                    create_if_missing,
                );
            },
            .tool_results => self.ensureComponent(
                &self.session_dir,
                &self.tool_results,
                "tool-results",
                create_if_missing,
            ),
            .subagent_control => self.ensureComponent(
                &self.session_dir,
                &self.subagent_control,
                "subagent",
                create_if_missing,
            ),
            .terminal_state, .terminal_proofs => blk: {
                const parent = try self.ensureComponent(
                    &self.session_dir,
                    &self.terminal_parent,
                    "terminal",
                    create_if_missing,
                ) orelse break :blk null;
                break :blk switch (kind) {
                    .terminal_state => self.ensureComponent(
                        parent,
                        &self.terminal_state,
                        "state",
                        create_if_missing,
                    ),
                    .terminal_proofs => self.ensureComponent(
                        parent,
                        &self.terminal_proofs,
                        "proofs",
                        create_if_missing,
                    ),
                    else => unreachable,
                };
            },
        };
    }

    fn directRoute(
        self: *CapabilityImpl,
        kind: ManagedChildKind,
    ) *io_mod.VerifiedDir {
        return switch (kind) {
            .command_artifacts => &self.command_artifacts.?,
            .browser_artifacts => &self.browser_artifacts.?,
            .tool_results => &self.tool_results.?,
            .subagent_control => &self.subagent_control.?,
            .terminal_state => &self.terminal_state.?,
            .terminal_proofs => &self.terminal_proofs.?,
        };
    }

    fn ensureComponent(
        self: *CapabilityImpl,
        parent: *io_mod.VerifiedDir,
        slot: *?io_mod.VerifiedDir,
        name: []const u8,
        create_if_missing: bool,
    ) !?*io_mod.VerifiedDir {
        if (slot.*) |*dir| return dir;

        var created = false;
        var dir = parent.dir.openDir(io_mod.getIo(), name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (!create_if_missing) return null;
                if (self.mode != .writable) return error.SessionChildReadOnly;
                parent.dir.createDir(
                    io_mod.getIo(),
                    name,
                    private_dir_permissions,
                ) catch |create_err| switch (create_err) {
                    error.PathAlreadyExists => {},
                    error.NotDir, error.SymLinkLoop => {
                        return error.SessionPathUnsafe;
                    },
                    else => return error.SessionChildStoreFailed,
                };
                created = true;
                break :blk parent.dir.openDir(io_mod.getIo(), name, .{
                    .iterate = true,
                    .follow_symlinks = false,
                }) catch |open_err| switch (open_err) {
                    error.NotDir, error.SymLinkLoop => {
                        return error.SessionPathUnsafe;
                    },
                    else => return error.SessionChildStoreFailed,
                };
            },
            error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
            else => return error.SessionChildStoreFailed,
        };
        errdefer dir.close(io_mod.getIo());

        if (self.mode == .writable) {
            dir.setPermissions(io_mod.getIo(), private_dir_permissions) catch
                return error.PrivateStatePermissionsUnsupported;
        }
        try verifyPrivateDirectory(dir);
        if (created) {
            io_mod.syncVerifiedDir(parent.dir) catch
                return error.SessionChildStoreFailed;
        }

        slot.* = .{ .dir = dir };
        return &slot.*.?;
    }

    fn displayPath(
        self: *CapabilityImpl,
        alloc: Allocator,
        kind: ManagedChildKind,
        name: []const u8,
    ) ![]u8 {
        const route_path = try self.displayRoutePath(alloc, kind);
        defer mem_utils.free(alloc, route_path);
        return std.fs.path.join(alloc, &.{ route_path, name });
    }

    fn displayRoutePath(
        self: *CapabilityImpl,
        alloc: Allocator,
        kind: ManagedChildKind,
    ) ![]u8 {
        if (self.direct_kind == kind) {
            return mem_utils.dupe(alloc, self.direct_display_route.?);
        }
        return switch (kind) {
            .command_artifacts => std.fs.path.join(
                alloc,
                &.{ self.display_session_path, "logs", "commands" },
            ),
            .browser_artifacts => std.fs.path.join(
                alloc,
                &.{ self.display_session_path, "artifacts", "browser" },
            ),
            .tool_results => std.fs.path.join(
                alloc,
                &.{ self.display_session_path, "tool-results" },
            ),
            .subagent_control => std.fs.path.join(
                alloc,
                &.{ self.display_session_path, "subagent" },
            ),
            .terminal_state => std.fs.path.join(
                alloc,
                &.{ self.display_session_path, "terminal", "state" },
            ),
            .terminal_proofs => std.fs.path.join(
                alloc,
                &.{ self.display_session_path, "terminal", "proofs" },
            ),
        };
    }

    fn setIndeterminate(
        self: *CapabilityImpl,
        kind: ManagedChildKind,
        name: []const u8,
    ) !void {
        const replacement = try mem_utils.dupe(self.alloc, name);
        self.setIndeterminateOwned(kind, replacement);
    }

    fn setIndeterminateOwned(
        self: *CapabilityImpl,
        kind: ManagedChildKind,
        replacement: []u8,
    ) void {
        const index = @intFromEnum(kind);
        if (self.indeterminate_names[index]) |old| mem_utils.free(self.alloc, old);
        self.indeterminate_names[index] = replacement;
    }

    fn clearIndeterminate(self: *CapabilityImpl, kind: ManagedChildKind) void {
        const index = @intFromEnum(kind);
        if (self.indeterminate_names[index]) |name| mem_utils.free(self.alloc, name);
        self.indeterminate_names[index] = null;
    }

    fn resolveIndeterminate(self: *CapabilityImpl, kind: ManagedChildKind) !void {
        const name = self.indeterminate_names[@intFromEnum(kind)] orelse return;
        const route_dir = try self.route(kind, false) orelse
            return error.FileNotFound;
        var file = try openPrivateFile(route_dir, name, .read_only, self.mode);
        file.close(io_mod.getIo());
        self.replace_ops.sync_dir(
            self.replace_ops.ctx,
            route_dir.dir,
        ) catch return error.SessionChildCommitIndeterminate;
        self.clearIndeterminate(kind);
    }
};

pub const SessionChildCapability = struct {
    impl: *CapabilityImpl,

    pub fn duplicate(
        self: *const SessionChildCapability,
        alloc: Allocator,
    ) !SessionChildCapability {
        return initWithOptions(
            alloc,
            self.impl.session_dir.dir,
            self.impl.display_session_path,
            self.impl.mode,
            .{},
        );
    }

    pub fn init(
        alloc: Allocator,
        session_dir: std.Io.Dir,
        display_session_path: []const u8,
        mode: Mode,
    ) !SessionChildCapability {
        if (mode == .writable) io_mod.e2eFailIfDurableMutationAttempted();
        return initWithOptions(
            alloc,
            session_dir,
            display_session_path,
            mode,
            .{},
        );
    }

    pub fn initLegacyRoute(
        alloc: Allocator,
        route_path: []const u8,
        kind: ManagedChildKind,
        mode: Mode,
    ) !SessionChildCapability {
        if (mode == .writable) io_mod.e2eFailIfDurableMutationAttempted();
        if (mode == .writable) try config_runtime.makeAbsolutePath(route_path);
        var route = std.Io.Dir.openDirAbsolute(io_mod.getIo(), route_path, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
            else => return err,
        };
        errdefer route.close(io_mod.getIo());
        if (mode == .writable) {
            route.setPermissions(io_mod.getIo(), private_dir_permissions) catch
                return error.PrivateStatePermissionsUnsupported;
        }
        return initOpenedDirectRoute(alloc, route, route_path, kind, mode);
    }

    fn initOpenedDirectRoute(
        alloc: Allocator,
        route: std.Io.Dir,
        route_path: []const u8,
        kind: ManagedChildKind,
        mode: Mode,
    ) !SessionChildCapability {
        try verifyPrivateDirectory(route);

        var retained = try route.openDir(io_mod.getIo(), ".", .{
            .iterate = true,
            .follow_symlinks = false,
        });
        errdefer retained.close(io_mod.getIo());
        const display = try mem_utils.dupe(alloc, route_path);
        errdefer mem_utils.free(alloc, display);
        const direct_display = try mem_utils.dupe(alloc, route_path);
        errdefer mem_utils.free(alloc, direct_display);
        const impl = try alloc.create(CapabilityImpl);
        impl.* = .{
            .alloc = alloc,
            .mode = mode,
            .session_dir = .{ .dir = retained },
            .display_session_path = display,
            .direct_kind = kind,
            .direct_display_route = direct_display,
            .replace_ops = .{},
            .lock_ops = .{},
        };
        switch (kind) {
            .command_artifacts => impl.command_artifacts = .{ .dir = route },
            .browser_artifacts => impl.browser_artifacts = .{ .dir = route },
            .tool_results => impl.tool_results = .{ .dir = route },
            .subagent_control => impl.subagent_control = .{ .dir = route },
            .terminal_state => impl.terminal_state = .{ .dir = route },
            .terminal_proofs => impl.terminal_proofs = .{ .dir = route },
        }
        return .{ .impl = impl };
    }

    pub fn initForTesting(
        alloc: Allocator,
        session_dir: std.Io.Dir,
        display_session_path: []const u8,
        mode: Mode,
        options: Options,
    ) !SessionChildCapability {
        return initWithOptions(
            alloc,
            session_dir,
            display_session_path,
            mode,
            options,
        );
    }

    fn initWithOptions(
        alloc: Allocator,
        session_dir: std.Io.Dir,
        display_session_path: []const u8,
        mode: Mode,
        options: Options,
    ) !SessionChildCapability {
        if (mode == .writable) io_mod.e2eFailIfDurableMutationAttempted();
        var retained = try session_dir.openDir(io_mod.getIo(), ".", .{
            .iterate = true,
            .follow_symlinks = false,
        });
        errdefer retained.close(io_mod.getIo());
        try verifyPrivateDirectory(retained);
        const display = try mem_utils.dupe(alloc, display_session_path);
        errdefer mem_utils.free(alloc, display);
        const impl = try alloc.create(CapabilityImpl);
        impl.* = .{
            .alloc = alloc,
            .mode = mode,
            .session_dir = .{ .dir = retained },
            .display_session_path = display,
            .replace_ops = options.replace_ops,
            .lock_ops = options.lock_ops,
        };
        return .{ .impl = impl };
    }

    /// Opens a capability restricted to the subagent control route. This does
    /// not acquire or imply authority over the session transcript.
    pub fn initSubagentControl(
        alloc: Allocator,
        session_dir: std.Io.Dir,
        display_session_path: []const u8,
        mode: Mode,
        options: Options,
    ) SubagentControlInitError!SessionChildCapability {
        var capability = initWithOptions(
            alloc,
            session_dir,
            display_session_path,
            mode,
            options,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SessionPathUnsafe => error.SessionPathUnsafe,
            error.PrivateStatePermissionsUnsupported => error.PrivateStatePermissionsUnsupported,
            else => error.SessionChildStoreFailed,
        };
        capability.impl.allowed_kind = .subagent_control;
        return capability;
    }

    /// Opens a capability restricted to host-owned terminal records and
    /// payloads. Holder proofs remain inaccessible through this route.
    pub fn initTerminalState(
        alloc: Allocator,
        session_dir: std.Io.Dir,
        display_session_path: []const u8,
        mode: Mode,
        options: Options,
    ) TerminalInitError!SessionChildCapability {
        var capability = initWithOptions(
            alloc,
            session_dir,
            display_session_path,
            mode,
            options,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SessionPathUnsafe => error.SessionPathUnsafe,
            error.PrivateStatePermissionsUnsupported => error.PrivateStatePermissionsUnsupported,
            else => error.SessionChildStoreFailed,
        };
        capability.impl.allowed_kind = .terminal_state;
        return capability;
    }

    /// Opens a capability restricted to holder proofs in the owning durable
    /// reirin session. It does not imply access to host-owned terminal state.
    pub fn initTerminalProofs(
        alloc: Allocator,
        session_dir: std.Io.Dir,
        display_session_path: []const u8,
        mode: Mode,
        options: Options,
    ) TerminalInitError!SessionChildCapability {
        var capability = initWithOptions(
            alloc,
            session_dir,
            display_session_path,
            mode,
            options,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SessionPathUnsafe => error.SessionPathUnsafe,
            error.PrivateStatePermissionsUnsupported => error.PrivateStatePermissionsUnsupported,
            else => error.SessionChildStoreFailed,
        };
        capability.impl.allowed_kind = .terminal_proofs;
        return capability;
    }

    pub fn deinit(self: *SessionChildCapability) void {
        const alloc = self.impl.alloc;
        self.impl.deinit();
        alloc.destroy(self.impl);
        self.* = undefined;
    }

    pub fn cloneReadOnly(
        self: *const SessionChildCapability,
        alloc: Allocator,
    ) !SessionChildCapability {
        var cloned = try initWithOptions(
            alloc,
            self.impl.session_dir.dir,
            self.impl.display_session_path,
            .read_only,
            .{},
        );
        cloned.impl.allowed_kind = self.impl.allowed_kind;
        return cloned;
    }

    pub fn createExclusiveFile(
        self: *SessionChildCapability,
        alloc: Allocator,
        kind: ManagedChildKind,
        name: []const u8,
    ) !ManagedFile {
        try validateName(name);
        if (self.impl.mode != .writable) return error.SessionChildReadOnly;
        try self.impl.resolveIndeterminate(kind);
        const route_dir = (try self.impl.route(kind, true)).?;
        var file = route_dir.dir.createFile(io_mod.getIo(), name, .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .permissions = private_file_permissions,
            .resolve_beneath = true,
        }) catch |err| switch (err) {
            error.IsDir, error.NotDir, error.SymLinkLoop => {
                return error.SessionPathUnsafe;
            },
            error.PathAlreadyExists => {
                const existing = route_dir.dir.statFile(
                    io_mod.getIo(),
                    name,
                    .{ .follow_symlinks = false },
                ) catch |stat_err| switch (stat_err) {
                    error.NotDir, error.SymLinkLoop => {
                        return error.SessionPathUnsafe;
                    },
                    else => return stat_err,
                };
                try verifyPrivateStat(existing);
                return error.PathAlreadyExists;
            },
            else => return err,
        };
        var file_open = true;
        errdefer if (file_open) file.close(io_mod.getIo());
        file.setPermissions(io_mod.getIo(), private_file_permissions) catch
            return error.PrivateStatePermissionsUnsupported;
        try verifyPrivateRegularFile(file);
        io_mod.syncVerifiedDir(route_dir.dir) catch {
            file.close(io_mod.getIo());
            file_open = false;
            route_dir.dir.deleteFile(io_mod.getIo(), name) catch {};
            return error.SessionChildStoreFailed;
        };
        const managed = wrapManagedFile(
            alloc,
            file,
            name,
            try self.impl.displayPath(alloc, kind, name),
        ) catch |err| {
            file.close(io_mod.getIo());
            file_open = false;
            route_dir.dir.deleteFile(io_mod.getIo(), name) catch {};
            return err;
        };
        file_open = false;
        return managed;
    }

    pub fn openFileReadOnly(
        self: *SessionChildCapability,
        alloc: Allocator,
        kind: ManagedChildKind,
        name: []const u8,
    ) !ManagedFile {
        try validateName(name);
        const route_dir = try self.impl.route(kind, false) orelse
            return error.FileNotFound;
        const file = try openPrivateFile(
            route_dir,
            name,
            .read_only,
            self.impl.mode,
        );
        return wrapManagedFile(
            alloc,
            file,
            name,
            try self.impl.displayPath(alloc, kind, name),
        ) catch |err| {
            file.close(io_mod.getIo());
            return err;
        };
    }

    pub fn stat(
        self: *SessionChildCapability,
        kind: ManagedChildKind,
        name: []const u8,
    ) !ManagedStat {
        try validateName(name);
        const route_dir = try self.impl.route(kind, false) orelse
            return error.FileNotFound;
        var file = try openPrivateFile(
            route_dir,
            name,
            .read_only,
            self.impl.mode,
        );
        defer file.close(io_mod.getIo());
        return managedStat(file);
    }

    pub fn truncate(
        self: *SessionChildCapability,
        kind: ManagedChildKind,
        name: []const u8,
        length: u64,
    ) !void {
        try validateName(name);
        if (self.impl.mode != .writable) return error.SessionChildReadOnly;
        const route_dir = try self.impl.route(kind, false) orelse
            return error.FileNotFound;
        var file = try openPrivateFile(
            route_dir,
            name,
            .read_write,
            self.impl.mode,
        );
        defer file.close(io_mod.getIo());
        try file.setLength(io_mod.getIo(), length);
        try io_mod.syncFile(file);
    }

    pub fn iterate(
        self: *SessionChildCapability,
        alloc: Allocator,
        kind: ManagedChildKind,
    ) !ManagedEntryList {
        const route_dir = try self.impl.route(kind, false) orelse {
            return .{
                .alloc = alloc,
                .names = try alloc.alloc([]u8, 0),
            };
        };

        var names: std.ArrayList([]u8) = .empty;
        errdefer {
            for (names.items) |name| mem_utils.free(alloc, name);
            names.deinit(alloc);
        }
        var iter = route_dir.dir.iterate();
        while (try iter.next(io_mod.getIo())) |entry| {
            try validateName(entry.name);
            const file_stat = route_dir.dir.statFile(io_mod.getIo(), entry.name, .{
                .follow_symlinks = false,
            }) catch |err| switch (err) {
                error.NotDir, error.SymLinkLoop => {
                    return error.SessionPathUnsafe;
                },
                else => return err,
            };
            try verifyPrivateStat(file_stat);
            const owned_name = try mem_utils.dupe(alloc, entry.name);
            errdefer mem_utils.free(alloc, owned_name);
            try names.append(alloc, owned_name);
        }
        return .{
            .alloc = alloc,
            .names = try names.toOwnedSlice(alloc),
        };
    }

    pub fn atomicReplace(
        self: *SessionChildCapability,
        alloc: Allocator,
        kind: ManagedChildKind,
        name: []const u8,
        bytes: []const u8,
    ) !ManagedEntry {
        try validateName(name);
        if (self.impl.mode != .writable) return error.SessionChildReadOnly;
        try self.impl.resolveIndeterminate(kind);
        return self.replaceValidated(alloc, kind, name, bytes);
    }

    /// Ensures a content-addressed managed file exists with the expected byte
    /// length. Resolves any pending indeterminate commit on `kind` first,
    /// returns early when `stat` confirms a valid private regular file of
    /// length `bytes.len`, and otherwise atomically replaces the target.
    pub fn ensureFileWithSize(
        self: *SessionChildCapability,
        alloc: Allocator,
        kind: ManagedChildKind,
        name: []const u8,
        bytes: []const u8,
    ) !ManagedEntry {
        try validateName(name);
        if (self.impl.mode != .writable) return error.SessionChildReadOnly;
        try self.impl.resolveIndeterminate(kind);
        if (self.stat(kind, name)) |existing| {
            if (existing.size == bytes.len) {
                return makeManagedEntry(self.impl, alloc, kind, name);
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        return self.replaceValidated(alloc, kind, name, bytes);
    }

    fn replaceValidated(
        self: *SessionChildCapability,
        alloc: Allocator,
        kind: ManagedChildKind,
        name: []const u8,
        bytes: []const u8,
    ) !ManagedEntry {
        const route_dir = (try self.impl.route(kind, true)).?;
        var entry = try makeManagedEntry(self.impl, alloc, kind, name);
        errdefer entry.deinit(alloc);

        io_mod.durableReplaceVerifiedWithOps(
            alloc,
            route_dir,
            name,
            bytes,
            self.impl.replace_ops,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DurablePathUnsafe => return error.SessionPathUnsafe,
            error.PrivateStatePermissionsUnsupported => return err,
            error.DurableReplacePostRenameFailed => {
                try self.impl.setIndeterminate(kind, name);
                return error.SessionChildCommitIndeterminate;
            },
            else => return error.SessionChildStoreFailed,
        };
        self.impl.clearIndeterminate(kind);
        return entry;
    }

    pub fn acquireTimedAdvisoryLock(
        self: *SessionChildCapability,
        kind: ManagedChildKind,
        name: []const u8,
        deadline_ms: u64,
    ) AdvisoryLockError!io_mod.TimedAdvisoryLock {
        validateName(name) catch return error.InvalidManagedChildName;
        if (self.impl.mode != .writable) return error.SessionChildReadOnly;
        const route_dir = (self.impl.route(kind, true) catch |err| return switch (err) {
            error.SessionChildReadOnly => error.SessionChildReadOnly,
            error.SessionPathUnsafe => error.SessionPathUnsafe,
            error.PrivateStatePermissionsUnsupported => error.PrivateStatePermissionsUnsupported,
            else => error.SessionChildStoreFailed,
        }).?;
        return io_mod.acquireTimedAdvisoryLockWithOps(
            route_dir,
            name,
            deadline_ms,
            self.impl.lock_ops,
        ) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.LockBusy => error.LockBusy,
            error.LockUnsupported => error.LockUnsupported,
            error.DurablePathUnsafe => error.SessionPathUnsafe,
            error.PrivateStatePermissionsUnsupported => error.PrivateStatePermissionsUnsupported,
            else => error.SessionChildStoreFailed,
        };
    }

    pub fn delete(
        self: *SessionChildCapability,
        kind: ManagedChildKind,
        name: []const u8,
    ) !void {
        try validateName(name);
        if (self.impl.mode != .writable) return error.SessionChildReadOnly;
        try self.impl.resolveIndeterminate(kind);
        const route_dir = try self.impl.route(kind, false) orelse
            return error.FileNotFound;
        _ = try self.stat(kind, name);
        route_dir.dir.deleteFile(io_mod.getIo(), name) catch |err| switch (err) {
            error.IsDir, error.NotDir, error.SymLinkLoop => {
                return error.SessionPathUnsafe;
            },
            else => return err,
        };
        io_mod.syncVerifiedDir(route_dir.dir) catch
            return error.SessionChildStoreFailed;
    }

    pub fn rename(
        self: *SessionChildCapability,
        kind: ManagedChildKind,
        source_name: []const u8,
        target_name: []const u8,
    ) !void {
        try validateName(source_name);
        try validateName(target_name);
        if (self.impl.mode != .writable) return error.SessionChildReadOnly;
        try self.impl.resolveIndeterminate(kind);
        const route_dir = try self.impl.route(kind, false) orelse
            return error.FileNotFound;
        _ = try self.stat(kind, source_name);
        if (self.stat(kind, target_name)) |_| {
            return error.PathAlreadyExists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        const pending_name = try self.impl.alloc.dupe(u8, target_name);
        var pending_name_owned = true;
        defer if (pending_name_owned) self.impl.alloc.free(pending_name);
        route_dir.dir.rename(
            source_name,
            route_dir.dir,
            target_name,
            io_mod.getIo(),
        ) catch |err| switch (err) {
            error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
            else => return err,
        };
        self.impl.setIndeterminateOwned(kind, pending_name);
        pending_name_owned = false;
        self.impl.replace_ops.sync_dir(
            self.impl.replace_ops.ctx,
            route_dir.dir,
        ) catch {
            return error.SessionChildCommitIndeterminate;
        };
        self.impl.clearIndeterminate(kind);
    }

    pub fn hasIndeterminateEntry(
        self: SessionChildCapability,
        kind: ManagedChildKind,
        name: []const u8,
    ) bool {
        const pending = self.impl.indeterminate_names[@intFromEnum(kind)] orelse
            return false;
        return std.mem.eql(u8, pending, name);
    }

    pub fn confirmIndeterminateEntry(
        self: *SessionChildCapability,
        kind: ManagedChildKind,
        name: []const u8,
    ) !bool {
        try validateName(name);
        if (self.impl.mode != .writable) return error.SessionChildReadOnly;
        if (!self.hasIndeterminateEntry(kind, name)) return false;
        try self.impl.resolveIndeterminate(kind);
        return true;
    }

    pub fn indeterminateEntryName(
        self: SessionChildCapability,
        kind: ManagedChildKind,
    ) ?[]const u8 {
        return self.impl.indeterminate_names[@intFromEnum(kind)];
    }

    /// Returns non-authoritative metadata for compatibility rendering only.
    pub fn displayRoutePath(
        self: SessionChildCapability,
        alloc: Allocator,
        kind: ManagedChildKind,
    ) ![]u8 {
        return self.impl.displayRoutePath(alloc, kind);
    }
};

fn closeOptionalDir(optional: *?io_mod.VerifiedDir) void {
    if (optional.*) |*dir| dir.close();
    optional.* = null;
}

fn validateName(name: []const u8) !void {
    if (name.len == 0 or name.len > 255 or
        std.mem.eql(u8, name, ".") or
        std.mem.eql(u8, name, ".."))
    {
        return error.InvalidManagedChildName;
    }
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and
            byte != '.' and byte != '_' and byte != '-')
        {
            return error.InvalidManagedChildName;
        }
    }
}

// Capability error mapping stays stable when POSIX mode checks are compiled out.
const VerifyPrivateError = error{ SessionPathUnsafe, PrivateStatePermissionsUnsupported };

fn verifyPrivateDirectory(dir: std.Io.Dir) (std.Io.Dir.StatError || VerifyPrivateError)!void {
    const stat = try dir.stat(io_mod.getIo());
    if (stat.kind != .directory) return error.SessionPathUnsafe;
    if ((@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o700)) {
        return error.PrivateStatePermissionsUnsupported;
    }
}

fn verifyPrivateRegularFile(file: std.Io.File) (std.Io.File.StatError || VerifyPrivateError)!void {
    try verifyPrivateStat(try file.stat(io_mod.getIo()));
}

fn verifyPrivateOpenedStat(
    stat: std.Io.File.Stat,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) VerifyPrivateError!void {
    io_mod.verifyOpenedRegularFile(stat, mode) catch
        return error.SessionPathUnsafe;
    if ((@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o600)) {
        return error.PrivateStatePermissionsUnsupported;
    }
}

fn verifyPrivateStat(stat: std.Io.File.Stat) VerifyPrivateError!void {
    if (stat.kind != .file or stat.nlink != 1) {
        return error.SessionPathUnsafe;
    }
    if ((@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o600)) {
        return error.PrivateStatePermissionsUnsupported;
    }
}

fn openPrivateFile(
    dir: *io_mod.VerifiedDir,
    name: []const u8,
    mode: std.Io.Dir.OpenFileOptions.Mode,
    capability_mode: Mode,
) !std.Io.File {
    var file = io_mod.openExistingRegularFile(
        dir.dir,
        name,
        mode,
    ) catch |err| switch (err) {
        error.DurablePathUnsafe => return error.SessionPathUnsafe,
        else => return err,
    };
    errdefer file.close(io_mod.getIo());
    if (capability_mode == .writable and mode != .read_only) {
        file.setPermissions(io_mod.getIo(), private_file_permissions) catch
            return error.PrivateStatePermissionsUnsupported;
    }
    try verifyPrivateOpenedStat(try file.stat(io_mod.getIo()), mode);
    return file;
}

fn managedStat(file: std.Io.File) !ManagedStat {
    const stat = try file.stat(io_mod.getIo());
    try verifyPrivateStat(stat);
    return .{
        .size = stat.size,
        .modified_at_ns = stat.mtime.nanoseconds,
    };
}

fn wrapManagedFile(
    alloc: Allocator,
    file: std.Io.File,
    name: []const u8,
    display_path: []u8,
) !ManagedFile {
    errdefer mem_utils.free(alloc, display_path);
    const relative_name = try mem_utils.dupe(alloc, name);
    errdefer mem_utils.free(alloc, relative_name);
    const impl = try alloc.create(ManagedFileImpl);
    impl.* = .{
        .alloc = alloc,
        .file = file,
        .relative_name = relative_name,
        .display_path = display_path,
    };
    return .{ .impl = impl };
}

fn makeManagedEntry(
    impl: *CapabilityImpl,
    alloc: Allocator,
    kind: ManagedChildKind,
    name: []const u8,
) !ManagedEntry {
    const relative_name = try mem_utils.dupe(alloc, name);
    errdefer mem_utils.free(alloc, relative_name);
    return .{
        .relative_name = relative_name,
        .display_path = try impl.displayPath(alloc, kind, name),
    };
}

fn openTestSession(
    alloc: Allocator,
    tmp: *std.testing.TmpDir,
) !struct { dir: std.Io.Dir, display_path: []u8 } {
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    errdefer mem_utils.free(alloc, display_path);
    const dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    return .{ .dir = dir, .display_path = display_path };
}

fn countEntries(dir: std.Io.Dir) !usize {
    var count: usize = 0;
    var iter = dir.iterate();
    while (try iter.next(io_mod.getIo()) != null) count += 1;
    return count;
}

test "private read-only file remains valid after atomic replacement unlinks it" {
    if (comptime @import("builtin").os.tag == .windows or
        @import("builtin").os.tag == .wasi)
    {
        return test_tier.skip(.platform_unsupported, "unlinked open-file semantics require POSIX");
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var target = try tmp.dir.createFile(io_mod.getIo(), "target", .{
        .truncate = true,
        .permissions = private_file_permissions,
    });
    target.close(io_mod.getIo());
    var file = try io_mod.openExistingRegularFile(
        tmp.dir,
        "target",
        .read_only,
    );
    defer file.close(io_mod.getIo());
    var replacement = try tmp.dir.createFile(io_mod.getIo(), "replacement", .{
        .truncate = true,
        .permissions = private_file_permissions,
    });
    replacement.close(io_mod.getIo());
    try tmp.dir.rename("replacement", tmp.dir, "target", io_mod.getIo());

    const stat = try file.stat(io_mod.getIo());
    try std.testing.expectEqual(@as(u64, 0), stat.nlink);
    try verifyPrivateOpenedStat(stat, .read_only);
    try std.testing.expectError(
        error.SessionPathUnsafe,
        verifyPrivateOpenedStat(stat, .read_write),
    );
}

test "managed child capability rejects invalid names and unsafe routes" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);
    var capability = try SessionChildCapability.initForTesting(
        alloc,
        session.dir,
        session.display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const invalid_names = [_][]const u8{
        "",
        ".",
        "..",
        "nested/name",
        "nested\\name",
        "nul\x00name",
        "snowman-\xe2\x98\x83",
    };
    for (invalid_names) |name| {
        try std.testing.expectError(
            error.InvalidManagedChildName,
            capability.stat(.tool_results, name),
        );
    }

    var linked = try capability.createExclusiveFile(alloc, .tool_results, "linked.txt");
    linked.deinit();
    var source_buf: [128]u8 = undefined;
    const source = try std.fmt.bufPrintZ(&source_buf, "tool-results/linked.txt", .{});
    var target_buf: [128]u8 = undefined;
    const target = try std.fmt.bufPrintZ(&target_buf, "tool-results/linked-again.txt", .{});
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.linkat(session.dir.handle, source, session.dir.handle, target, 0),
    );
    try std.testing.expectError(
        error.SessionPathUnsafe,
        capability.stat(.tool_results, "linked.txt"),
    );
    try std.testing.expectError(
        error.SessionPathUnsafe,
        capability.createExclusiveFile(
            alloc,
            .tool_results,
            "linked.txt",
        ),
    );
    try session.dir.createDir(
        io_mod.getIo(),
        "tool-results/wrong-kind",
        io_mod.private_dir_permissions,
    );
    try std.testing.expectError(
        error.SessionPathUnsafe,
        capability.createExclusiveFile(
            alloc,
            .tool_results,
            "wrong-kind",
        ),
    );
    try session.dir.symLink(
        io_mod.getIo(),
        "../outside-file",
        "tool-results/linked-path",
        .{},
    );
    try std.testing.expectError(
        error.SessionPathUnsafe,
        capability.createExclusiveFile(
            alloc,
            .tool_results,
            "linked-path",
        ),
    );

    try tmp.dir.createDir(
        io_mod.getIo(),
        "outside",
        io_mod.private_dir_permissions,
    );
    var wrong_kind = try session.dir.createFile(io_mod.getIo(), "artifacts", .{
        .truncate = true,
        .permissions = io_mod.private_file_permissions,
    });
    wrong_kind.close(io_mod.getIo());
    try std.testing.expectError(
        error.SessionPathUnsafe,
        capability.iterate(alloc, .browser_artifacts),
    );
}

test "read-only capability clone owns independent retained routes" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);
    var original = try SessionChildCapability.initForTesting(
        alloc,
        session.dir,
        session.display_path,
        .writable,
        .{},
    );
    var original_open = true;
    defer if (original_open) original.deinit();

    var file = try original.createExclusiveFile(
        alloc,
        .tool_results,
        "result.txt",
    );
    try file.writeAll("retained result");
    try file.sync();
    file.deinit();

    var cloned = try original.cloneReadOnly(alloc);
    defer cloned.deinit();
    original.deinit();
    original_open = false;

    var retained = try cloned.openFileReadOnly(
        alloc,
        .tool_results,
        "result.txt",
    );
    defer retained.deinit();
    const bytes = try retained.readToEnd(alloc, "retained result".len);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("retained result", bytes);
    try std.testing.expectError(
        error.SessionChildReadOnly,
        cloned.createExclusiveFile(alloc, .tool_results, "blocked.txt"),
    );
}

test "retained route handle contains pathname swaps" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);
    var capability = try SessionChildCapability.initForTesting(
        alloc,
        session.dir,
        session.display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var first = try capability.createExclusiveFile(alloc, .tool_results, "first.txt");
    defer first.deinit();
    try first.writeAll("original");
    try first.sync();

    try tmp.dir.createDir(
        io_mod.getIo(),
        "outside",
        io_mod.private_dir_permissions,
    );
    try session.dir.rename(
        "tool-results",
        session.dir,
        "retained-tool-results",
        io_mod.getIo(),
    );
    try session.dir.symLink(
        io_mod.getIo(),
        "../outside",
        "tool-results",
        .{ .is_directory = true },
    );

    var second = try capability.atomicReplace(
        alloc,
        .tool_results,
        "second.txt",
        "contained",
    );
    defer second.deinit(alloc);

    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io_mod.getIo(), "outside/second.txt", .{}),
    );
    const contained = try tmp.dir.statFile(
        io_mod.getIo(),
        "session/retained-tool-results/second.txt",
        .{},
    );
    try std.testing.expectEqual(std.Io.File.Kind.file, contained.kind);
}

test "read only capability leaves every missing fixed route absent" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);
    var capability = try SessionChildCapability.initForTesting(
        alloc,
        session.dir,
        session.display_path,
        .read_only,
        .{},
    );
    defer capability.deinit();

    const kinds = [_]ManagedChildKind{
        .command_artifacts,
        .browser_artifacts,
        .tool_results,
        .subagent_control,
        .terminal_state,
        .terminal_proofs,
    };
    for (kinds) |kind| {
        var entries = try capability.iterate(alloc, kind);
        defer entries.deinit();
        try std.testing.expectEqual(@as(usize, 0), entries.names.len);
    }

    try std.testing.expectEqual(@as(usize, 0), try countEntries(session.dir));
}

test "subagent control capability is route restricted and rejects symlinks" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);
    var capability = try SessionChildCapability.initSubagentControl(
        alloc,
        session.dir,
        session.display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    try std.testing.expectError(
        error.SessionChildStoreFailed,
        capability.createExclusiveFile(alloc, .tool_results, "wrong-route.json"),
    );
    var entry = try capability.atomicReplace(
        alloc,
        .subagent_control,
        "children.json",
        "{}",
    );
    entry.deinit(alloc);
    var lock = try capability.acquireTimedAdvisoryLock(
        .subagent_control,
        "children.lock",
        10,
    );
    lock.release();

    try session.dir.symLink(
        io_mod.getIo(),
        "../outside-control",
        "subagent/linked.json",
        .{},
    );
    try std.testing.expectError(
        error.SessionPathUnsafe,
        capability.openFileReadOnly(alloc, .subagent_control, "linked.json"),
    );
}

test "subagent control capability rejects a symlinked route" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);
    try tmp.dir.createDir(
        io_mod.getIo(),
        "outside",
        io_mod.private_dir_permissions,
    );
    try session.dir.symLink(
        io_mod.getIo(),
        "../outside",
        "subagent",
        .{ .is_directory = true },
    );
    var capability = try SessionChildCapability.initSubagentControl(
        alloc,
        session.dir,
        session.display_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    try std.testing.expectError(
        error.SessionPathUnsafe,
        capability.iterate(alloc, .subagent_control),
    );
}

test "terminal capabilities are private route restricted and reject symlinks" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);
    var state = try SessionChildCapability.initTerminalState(
        alloc,
        session.dir,
        session.display_path,
        .writable,
        .{},
    );
    defer state.deinit();
    var entry = try state.atomicReplace(
        alloc,
        .terminal_state,
        "record.json",
        "{}",
    );
    entry.deinit(alloc);
    try std.testing.expectError(
        error.SessionChildStoreFailed,
        state.atomicReplace(alloc, .terminal_proofs, "proof.bin", "proof"),
    );
    const terminal_stat = try session.dir.statFile(
        io_mod.getIo(),
        "terminal",
        .{ .follow_symlinks = false },
    );
    const state_stat = try session.dir.statFile(
        io_mod.getIo(),
        "terminal/state",
        .{ .follow_symlinks = false },
    );
    const record_stat = try session.dir.statFile(
        io_mod.getIo(),
        "terminal/state/record.json",
        .{ .follow_symlinks = false },
    );
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), terminal_stat.permissions.toMode() & 0o777);
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), state_stat.permissions.toMode() & 0o777);
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), record_stat.permissions.toMode() & 0o777);

    try session.dir.rename(
        "terminal",
        session.dir,
        "terminal-owned",
        io_mod.getIo(),
    );
    try tmp.dir.createDir(
        io_mod.getIo(),
        "outside-terminal",
        io_mod.private_dir_permissions,
    );
    try session.dir.symLink(
        io_mod.getIo(),
        "../outside-terminal",
        "terminal",
        .{ .is_directory = true },
    );
    var fresh = try SessionChildCapability.initTerminalState(
        alloc,
        session.dir,
        session.display_path,
        .writable,
        .{},
    );
    defer fresh.deinit();
    try std.testing.expectError(
        error.SessionPathUnsafe,
        fresh.iterate(alloc, .terminal_state),
    );
}

const FailFirstParentSync = struct {
    calls: usize = 0,

    fn syncDir(raw: ?*anyopaque, _: std.Io.Dir) anyerror!void {
        const self: *FailFirstParentSync = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.calls == 1) return error.InjectedParentSyncFailure;
    }
};

test "post rename parent sync failure is indeterminate and next write reopens" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);
    var sync_state = FailFirstParentSync{};
    var capability = try SessionChildCapability.initForTesting(
        alloc,
        session.dir,
        session.display_path,
        .writable,
        .{
            .replace_ops = .{
                .ctx = &sync_state,
                .sync_dir = FailFirstParentSync.syncDir,
            },
        },
    );
    defer capability.deinit();

    try std.testing.expectError(
        error.SessionChildCommitIndeterminate,
        capability.atomicReplace(alloc, .tool_results, "1.json", "{\"id\":1}"),
    );
    try std.testing.expect(capability.hasIndeterminateEntry(.tool_results, "1.json"));

    var resolved = try capability.atomicReplace(
        alloc,
        .tool_results,
        "1.json",
        "{\"id\":1,\"resolved\":true}",
    );
    defer resolved.deinit(alloc);
    try std.testing.expect(!capability.hasIndeterminateEntry(.tool_results, "1.json"));

    var file = try capability.openFileReadOnly(alloc, .tool_results, "1.json");
    defer file.deinit();
    const bytes = try file.readToEnd(alloc, 1024);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("{\"id\":1,\"resolved\":true}", bytes);
}

test "rename confirms the recorded target before publication" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);
    var sync_state = FailFirstParentSync{};
    var capability = try SessionChildCapability.initForTesting(
        alloc,
        session.dir,
        session.display_path,
        .writable,
        .{
            .replace_ops = .{
                .ctx = &sync_state,
                .sync_dir = FailFirstParentSync.syncDir,
            },
        },
    );
    defer capability.deinit();

    var source = try capability.createExclusiveFile(
        alloc,
        .command_artifacts,
        "source.log",
    );
    try source.writeAll("saved output");
    try source.sync();
    source.deinit();
    try std.testing.expectError(
        error.SessionChildCommitIndeterminate,
        capability.rename(
            .command_artifacts,
            "source.log",
            "target.log",
        ),
    );
    try std.testing.expect(capability.hasIndeterminateEntry(
        .command_artifacts,
        "target.log",
    ));
    try std.testing.expectError(
        error.FileNotFound,
        capability.stat(.command_artifacts, "source.log"),
    );
    const target = try capability.stat(.command_artifacts, "target.log");
    try std.testing.expectEqual(@as(u64, 12), target.size);

    try std.testing.expect(try capability.confirmIndeterminateEntry(
        .command_artifacts,
        "target.log",
    ));
    try std.testing.expectEqual(@as(usize, 2), sync_state.calls);
    try std.testing.expect(!capability.hasIndeterminateEntry(
        .command_artifacts,
        "target.log",
    ));
    try capability.delete(.command_artifacts, "target.log");
}

test "subagent control lock contention preserves the owner until release" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);
    var owner = try SessionChildCapability.initSubagentControl(alloc, session.dir, session.display_path, .writable, .{});
    defer owner.deinit();
    var contender = try SessionChildCapability.initSubagentControl(alloc, session.dir, session.display_path, .writable, .{});
    defer contender.deinit();
    var lock = try owner.acquireTimedAdvisoryLock(.subagent_control, "children.lock", 0);
    var held = true;
    defer if (held) lock.release();
    try std.testing.expectError(error.LockBusy, contender.acquireTimedAdvisoryLock(.subagent_control, "children.lock", 0));
    try std.testing.expectError(error.LockBusy, contender.acquireTimedAdvisoryLock(.subagent_control, "children.lock", 0));
    lock.release();
    held = false;
    var acquired = try contender.acquireTimedAdvisoryLock(.subagent_control, "children.lock", 0);
    defer acquired.release();
}

test "ensureFileWithSize skips matching regular file and rewrites size mismatch" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);

    const Counter = struct {
        file_syncs: usize = 0,
        dir_syncs: usize = 0,

        fn syncFile(ctx: ?*anyopaque, file: std.Io.File) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.file_syncs += 1;
            try io_mod.syncFile(file);
        }

        fn syncDir(ctx: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.dir_syncs += 1;
            try io_mod.syncVerifiedDir(dir);
        }
    };

    var counter = Counter{};
    var capability = try SessionChildCapability.initForTesting(
        alloc,
        session.dir,
        session.display_path,
        .writable,
        .{
            .replace_ops = .{
                .ctx = &counter,
                .sync_file = Counter.syncFile,
                .sync_dir = Counter.syncDir,
            },
        },
    );
    defer capability.deinit();

    const payload = "content-addressed-payload-0123456789";
    for (0..4) |_| {
        var entry = try capability.ensureFileWithSize(alloc, .tool_results, "artifact.txt", payload);
        entry.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 1), counter.file_syncs);
    try std.testing.expectEqual(@as(usize, 1), counter.dir_syncs);

    // Truncating the target triggers an atomic rewrite on the next ensure call.
    try capability.truncate(.tool_results, "artifact.txt", 5);
    var repaired = try capability.ensureFileWithSize(alloc, .tool_results, "artifact.txt", payload);
    defer repaired.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), counter.file_syncs);
    try std.testing.expectEqual(@as(usize, 2), counter.dir_syncs);

    var file = try capability.openFileReadOnly(alloc, .tool_results, "artifact.txt");
    defer file.deinit();
    const content = try file.readToEnd(alloc, 1024);
    defer alloc.free(content);
    try std.testing.expectEqualStrings(payload, content);

    var ro = try capability.cloneReadOnly(alloc);
    defer ro.deinit();
    try std.testing.expectError(
        error.SessionChildReadOnly,
        ro.ensureFileWithSize(alloc, .tool_results, "artifact.txt", payload),
    );
}

test "ensureFileWithSize resolves indeterminate state and propagates unsafe target errors" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try openTestSession(alloc, &tmp);
    defer session.dir.close(io_mod.getIo());
    defer alloc.free(session.display_path);

    var sync_state = FailFirstParentSync{};
    var capability = try SessionChildCapability.initForTesting(
        alloc,
        session.dir,
        session.display_path,
        .writable,
        .{
            .replace_ops = .{
                .ctx = &sync_state,
                .sync_dir = FailFirstParentSync.syncDir,
            },
        },
    );
    defer capability.deinit();

    const payload = "{\"id\":1}";
    try std.testing.expectError(
        error.SessionChildCommitIndeterminate,
        capability.ensureFileWithSize(alloc, .tool_results, "1.json", payload),
    );
    try std.testing.expect(capability.hasIndeterminateEntry(.tool_results, "1.json"));

    var resolved = try capability.ensureFileWithSize(alloc, .tool_results, "1.json", payload);
    defer resolved.deinit(alloc);
    try std.testing.expect(!capability.hasIndeterminateEntry(.tool_results, "1.json"));
    try std.testing.expectEqual(@as(usize, 2), sync_state.calls);

    if (comptime @import("builtin").os.tag != .windows) {
        var results_dir = try session.dir.openDir(io_mod.getIo(), "tool-results", .{
            .iterate = true,
            .follow_symlinks = false,
        });
        defer results_dir.close(io_mod.getIo());
        try results_dir.symLink(io_mod.getIo(), "1.json", "link.json", .{});
        try std.testing.expectError(
            error.SessionPathUnsafe,
            capability.ensureFileWithSize(alloc, .tool_results, "link.json", payload),
        );

        var open_file = try results_dir.openFile(io_mod.getIo(), "1.json", .{ .mode = .read_write });
        defer open_file.close(io_mod.getIo());
        try open_file.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o644));
        try std.testing.expectError(
            error.PrivateStatePermissionsUnsupported,
            capability.ensureFileWithSize(alloc, .tool_results, "1.json", payload),
        );
    }
}
