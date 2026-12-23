//! SID-scoped local named pipes. The authority lock stays in the profile;
//! each pipe instance carries a protected, current-user-only DACL.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const Allocator = std.mem.Allocator;
const windows = std.os.windows;
const Handle = windows.HANDLE;
const invalid_handle = windows.INVALID_HANDLE_VALUE;
const winapi: std.builtin.CallingConvention = .winapi;
const accept_poll_ms = 50;
const infinite = 0xffffffff;
const generic_read_write = 0xc0000000;
const overlapped_flag = 0x40000000;
const first_pipe_instance = 0x00080000;
const pipe_reject_remote_clients = 0x00000008;
const error_io_pending = 997;
const error_pipe_connected = 535;

const Overlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u32 = 0,
    offset_high: u32 = 0,
    event: ?Handle = null,
};

const SecurityAttributes = extern struct {
    length: u32 = @sizeOf(SecurityAttributes),
    descriptor: ?*anyopaque,
    inherit: i32 = 0,
};

extern "kernel32" fn CreateNamedPipeW([*:0]const u16, u32, u32, u32, u32, u32, u32, *const SecurityAttributes) callconv(winapi) Handle;
extern "kernel32" fn ConnectNamedPipe(Handle, *Overlapped) callconv(winapi) i32;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*const SecurityAttributes, u32, u32, ?Handle) callconv(winapi) Handle;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, *Overlapped) callconv(winapi) i32;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, *Overlapped) callconv(winapi) i32;
extern "kernel32" fn CancelIoEx(Handle, ?*Overlapped) callconv(winapi) i32;
extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, i32) callconv(winapi) i32;
extern "kernel32" fn CreateEventW(?*const SecurityAttributes, i32, i32, ?[*:0]const u16) callconv(winapi) ?Handle;
extern "kernel32" fn ResetEvent(Handle) callconv(winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(winapi) u32;
extern "kernel32" fn CloseHandle(Handle) callconv(winapi) i32;
extern "kernel32" fn GetLastError() callconv(winapi) u32;
extern "kernel32" fn GetCurrentProcess() callconv(winapi) Handle;
extern "kernel32" fn LocalFree(*anyopaque) callconv(winapi) ?*anyopaque;
extern "advapi32" fn OpenProcessToken(Handle, u32, *Handle) callconv(winapi) i32;
extern "advapi32" fn GetTokenInformation(Handle, u32, ?*anyopaque, u32, *u32) callconv(winapi) i32;
extern "advapi32" fn ConvertSidToStringSidW(*const anyopaque, *[*:0]u16) callconv(winapi) i32;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW([*:0]const u16, u32, *?*anyopaque, ?*u32) callconv(winapi) i32;

pub const Stream = struct {
    handle: Handle,
    read_event: Handle,
    write_event: Handle,
    interrupted: std.atomic.Value(bool) = .init(false),

    fn init(handle: Handle) !Stream {
        errdefer _ = CloseHandle(handle);
        const read_event = try createEvent();
        errdefer _ = CloseHandle(read_event);
        return .{ .handle = handle, .read_event = read_event, .write_event = try createEvent() };
    }

    pub fn read(self: *Stream, buffer: []u8) !usize {
        if (buffer.len == 0) return 0;
        if (self.interrupted.load(.acquire)) return error.ConnectionAborted;
        if (ResetEvent(self.read_event) == 0) return error.Unexpected;
        var operation = Overlapped{ .event = self.read_event };
        var count: u32 = 0;
        if (ReadFile(self.handle, buffer.ptr, @intCast(@min(buffer.len, std.math.maxInt(u32))), &count, &operation) == 0) {
            const code = GetLastError();
            if (code != error_io_pending) return readError(code);
            count = self.finish(&operation) catch |err| switch (err) {
                error.BrokenPipe => return 0,
                else => return err,
            };
        }
        return count;
    }

    pub fn writeAll(self: *Stream, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        if (self.interrupted.load(.acquire)) return error.ConnectionAborted;
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (self.interrupted.load(.acquire)) return error.ConnectionAborted;
            if (ResetEvent(self.write_event) == 0) return error.Unexpected;
            var operation = Overlapped{ .event = self.write_event };
            var count: u32 = 0;
            const length: u32 = @intCast(@min(bytes.len - offset, std.math.maxInt(u32)));
            if (WriteFile(self.handle, bytes[offset..].ptr, length, &count, &operation) == 0) {
                const code = GetLastError();
                if (code != error_io_pending) return pipeError(code);
                count = try self.finish(&operation);
            }
            if (count == 0) return error.BrokenPipe;
            offset += count;
        }
    }

    fn finish(self: *Stream, operation: *Overlapped) !u32 {
        // Cover the race where interrupt() ran after the pre-I/O check but
        // before ReadFile/WriteFile submitted the pending operation.
        if (self.interrupted.load(.acquire)) _ = CancelIoEx(self.handle, operation);
        var count: u32 = 0;
        if (GetOverlappedResult(self.handle, operation, &count, 1) == 0) return pipeError(GetLastError());
        return count;
    }

    /// Cancel pending I/O, retaining the handle until its users have joined.
    pub fn interrupt(self: *Stream) void {
        self.interrupted.store(true, .release);
        _ = CancelIoEx(self.handle, null);
    }

    pub fn close(self: *Stream) void {
        _ = CloseHandle(self.handle);
        _ = CloseHandle(self.read_event);
        _ = CloseHandle(self.write_event);
        self.* = undefined;
    }
};

pub const Listener = struct {
    alloc: Allocator,
    endpoint_path: []const u8,
    /// Unix-only shared anchor state; named pipes have a single endpoint.
    shared_endpoint_unavailable: bool = false,
    endpoint_wide: [:0]u16,
    descriptor: *anyopaque,
    dirs: Directories,
    authority_lock: io_mod.TimedAdvisoryLock,
    pending: *Pending,

    pub fn init(alloc: Allocator) !Listener {
        const sid = try currentSid(alloc);
        defer alloc.free(sid);
        const endpoint_path = try pathForIdentity(alloc, sid, try home());
        errdefer alloc.free(endpoint_path);
        const endpoint_wide = try std.unicode.utf8ToUtf16LeAllocZ(alloc, endpoint_path);
        errdefer alloc.free(endpoint_wide);
        const descriptor = try privateDescriptor(alloc, sid);
        errdefer _ = LocalFree(descriptor);
        var dirs = try Directories.open();
        errdefer dirs.close();
        var authority_lock = try io_mod.acquireTimedAdvisoryLock(&dirs.daemon, "daemon.lock", 0);
        errdefer authority_lock.release();
        const pending = try alloc.create(Pending);
        errdefer alloc.destroy(pending);
        const event = try createEvent();
        errdefer _ = CloseHandle(event);
        pending.* = .{
            .pipe = try createPipe(endpoint_wide, descriptor, true),
            .operation = .{ .event = event },
        };
        return .{
            .alloc = alloc,
            .endpoint_path = endpoint_path,
            .endpoint_wide = endpoint_wide,
            .descriptor = descriptor,
            .dirs = dirs,
            .authority_lock = authority_lock,
            .pending = pending,
        };
    }

    /// The overlapped accept survives WouldBlock; no idle client is required
    /// for the server to observe its stop or idle-retirement deadline.
    pub fn accept(self: *Listener) !Stream {
        const pending = self.pending;
        if (pending.pipe == invalid_handle) pending.pipe = try createPipe(self.endpoint_wide, self.descriptor, false);
        if (!pending.started) {
            const event = pending.operation.event.?;
            if (ResetEvent(event) == 0) return error.Unexpected;
            pending.operation = .{ .event = event };
            if (ConnectNamedPipe(pending.pipe, &pending.operation) == 0) {
                const code = GetLastError();
                switch (code) {
                    error_io_pending => pending.started = true,
                    error_pipe_connected => {},
                    else => {
                        pending.resetPipe();
                        return pipeError(code);
                    },
                }
            }
        }
        if (pending.started) {
            switch (WaitForSingleObject(pending.operation.event.?, accept_poll_ms)) {
                0 => {},
                258 => return error.WouldBlock,
                else => {
                    pending.resetPipe();
                    return error.Unexpected;
                },
            }
            var count: u32 = 0;
            if (GetOverlappedResult(pending.pipe, &pending.operation, &count, 0) == 0) {
                const code = GetLastError();
                pending.resetPipe();
                return pipeError(code);
            }
            pending.started = false;
        }
        const accepted = pending.pipe;
        // Keep an instance alive in the namespace before handing this one to
        // its connection owner; the first-instance reservation never lapses.
        pending.pipe = createPipe(self.endpoint_wide, self.descriptor, false) catch |err| {
            pending.pipe = invalid_handle;
            _ = CloseHandle(accepted);
            return err;
        };
        return Stream.init(accepted);
    }

    /// Call after the accept loop has joined. Active streams own their handles.
    pub fn close(self: *Listener) void {
        self.pending.resetPipe();
        _ = CloseHandle(self.pending.operation.event.?);
        self.alloc.destroy(self.pending);
        self.authority_lock.release();
        self.dirs.close();
        _ = LocalFree(self.descriptor);
        self.alloc.free(self.endpoint_wide);
        self.alloc.free(self.endpoint_path);
        self.* = undefined;
    }
};

const Pending = struct {
    pipe: Handle,
    operation: Overlapped,
    started: bool = false,

    fn resetPipe(self: *Pending) void {
        if (self.pipe == invalid_handle) return;
        if (self.started) {
            _ = CancelIoEx(self.pipe, &self.operation);
            var count: u32 = 0;
            // The kernel must stop referencing operation before it is reused.
            _ = GetOverlappedResult(self.pipe, &self.operation, &count, 1);
            self.started = false;
        }
        _ = CloseHandle(self.pipe);
        self.pipe = invalid_handle;
    }
};

pub fn connect(alloc: Allocator) !Stream {
    const endpoint_path = try path(alloc);
    defer alloc.free(endpoint_path);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(alloc, endpoint_path);
    defer alloc.free(wide);
    // Identification-only SQOS prevents a local server from impersonating the
    // client's token. The pipe's DACL enforces the other direction.
    const handle = CreateFileW(wide, generic_read_write, 0, null, 3, overlapped_flag | 0x00110000, null);
    if (handle == invalid_handle) return pipeError(GetLastError());
    return Stream.init(handle);
}

/// Caller owns the UTF-8 pipe name. USERPROFILE is the Windows profile home.
pub fn path(alloc: Allocator) ![]u8 {
    const sid = try currentSid(alloc);
    defer alloc.free(sid);
    return pathForIdentity(alloc, sid, try home());
}

/// Named pipes have no shared anchor directory.
pub fn anchorDir(alloc: Allocator) ![]u8 {
    _ = alloc;
    return error.DaemonEndpointUnsupported;
}

fn home() ![]const u8 {
    const value = io_mod.getenv("USERPROFILE") orelse return error.HomeNotSet;
    if (value.len == 0) return error.HomeNotSet;
    if (!std.fs.path.isAbsolute(value)) return error.InvalidPath;
    return value;
}

fn pathForIdentity(alloc: Allocator, sid: []const u8, profile_home: []const u8) ![]u8 {
    // Exact cross-language hash input: textual SID UTF-8 followed immediately
    // by profile-home UTF-8, no separator or normalization. First 16 hex chars.
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(sid);
    hasher.update(profile_home);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
    return std.fmt.allocPrint(alloc, "\\\\.\\pipe\\reirin-daemon-{s}", .{hex});
}

fn currentSid(alloc: Allocator) ![]u8 {
    var token: Handle = undefined;
    if (OpenProcessToken(GetCurrentProcess(), 8, &token) == 0) return error.PermissionDenied;
    defer _ = CloseHandle(token);
    // TOKEN_USER plus SECURITY_MAX_SID_SIZE is bounded well below 256 bytes.
    var user: [256]u8 align(@alignOf(usize)) = undefined;
    var needed: u32 = 0;
    if (GetTokenInformation(token, 1, &user, user.len, &needed) == 0) return error.PermissionDenied;
    const TokenUser = extern struct { sid: *const anyopaque, attributes: u32 };
    const info: *const TokenUser = @ptrCast(&user);
    var sid_wide: [*:0]u16 = undefined;
    if (ConvertSidToStringSidW(info.sid, &sid_wide) == 0) return error.PermissionDenied;
    defer _ = LocalFree(@ptrCast(sid_wide));
    return std.unicode.utf16LeToUtf8Alloc(alloc, std.mem.span(sid_wide));
}

fn privateDescriptor(alloc: Allocator, sid: []const u8) !*anyopaque {
    const sddl = try std.fmt.allocPrint(alloc, "D:P(A;;GA;;;{s})", .{sid});
    defer alloc.free(sddl);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(alloc, sddl);
    defer alloc.free(wide);
    var descriptor: ?*anyopaque = null;
    if (ConvertStringSecurityDescriptorToSecurityDescriptorW(wide, 1, &descriptor, null) == 0) return error.PermissionDenied;
    return descriptor orelse error.PermissionDenied;
}

fn createPipe(name: [:0]const u16, descriptor: *anyopaque, first: bool) !Handle {
    const security = SecurityAttributes{ .descriptor = descriptor };
    const handle = CreateNamedPipeW(
        name,
        3 | overlapped_flag | (if (first) first_pipe_instance else @as(u32, 0)),
        pipe_reject_remote_clients, // PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT
        255,
        65536,
        65536,
        0,
        &security,
    );
    if (handle == invalid_handle) return pipeError(GetLastError());
    return handle;
}

fn createEvent() !Handle {
    return CreateEventW(null, 1, 0, null) orelse error.SystemResources;
}

fn readError(code: u32) !usize {
    if (code == 109 or code == 232 or code == 233) return 0;
    return pipeError(code);
}

fn pipeError(code: u32) error{ FileNotFound, PermissionDenied, WouldBlock, BrokenPipe, ConnectionAborted, SystemResources, Unexpected } {
    return switch (code) {
        2, 3 => error.FileNotFound,
        5 => error.PermissionDenied,
        231 => error.WouldBlock,
        109, 232, 233 => error.BrokenPipe,
        995 => error.ConnectionAborted,
        8, 14, 1450 => error.SystemResources,
        else => error.Unexpected,
    };
}

const Directories = struct {
    home: io_mod.VerifiedDir,
    profile: io_mod.VerifiedDir,
    daemon: io_mod.VerifiedDir,

    fn open() !Directories {
        var home_dir = io_mod.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), try home(), .{
            .iterate = true,
            .follow_symlinks = false,
        }) };
        errdefer home_dir.close();
        var profile = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, ".reirin");
        errdefer profile.close();
        var daemon = try io_mod.openOrCreateVerifiedPrivateDir(&profile, "daemon");
        errdefer daemon.close();
        return .{ .home = home_dir, .profile = profile, .daemon = daemon };
    }

    fn close(self: *Directories) void {
        self.daemon.close();
        self.profile.close();
        self.home.close();
        self.* = undefined;
    }
};

test "Windows pipe path hashes UTF-8 SID followed by profile home" {
    const alloc = std.testing.allocator;
    const sid = "S-1-5-21-1234-5678-9012-1001";
    const profile_home = "C:\\Users\\reirin";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(sid ++ profile_home, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
    const expected = try std.fmt.allocPrint(alloc, "\\\\.\\pipe\\reirin-daemon-{s}", .{hex});
    defer alloc.free(expected);
    const actual = try pathForIdentity(alloc, sid, profile_home);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    const other_home = try pathForIdentity(alloc, sid, "C:\\Users\\other");
    defer alloc.free(other_home);
    try std.testing.expect(!std.mem.eql(u8, actual, other_home));
    const other_sid = try pathForIdentity(alloc, "S-1-5-21-1234-5678-9012-1002", profile_home);
    defer alloc.free(other_sid);
    try std.testing.expect(!std.mem.eql(u8, actual, other_sid));
}
