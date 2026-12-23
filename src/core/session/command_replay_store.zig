const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const command_output_content = @import("../tooling/command_output_content.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const artifact_digest = @import("artifact_digest.zig");
const session_child_store = @import("session_child_store.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Stream = command_output_content.Stream;
const replay_magic = "FXRPLY01";
const frame_header_bytes: usize = 9;
const max_frame_payload_bytes: usize = 1024 * 1024;
const max_agent_line_bytes: usize = max_frame_payload_bytes;
pub const max_public_handle_bytes: usize = 128;
pub const CapturePolicy = enum {
    best_effort,
    required,
};
const model_handle_prefix = "\n<command_output_handle>";
const model_handle_suffix = "</command_output_handle>\n" ++
    "Full captured command output is available through read_tool_result with this handle.";
pub const model_handle_notice_reserve_bytes = model_handle_prefix.len +
    max_public_handle_bytes +
    model_handle_suffix.len;

pub fn appendModelHandleNotice(
    alloc: Allocator,
    model_output: []const u8,
    handle: []const u8,
) ![]u8 {
    if (handle.len > max_public_handle_bytes) return error.InvalidReplayHandle;
    return std.fmt.allocPrint(
        alloc,
        "{s}{s}{s}{s}",
        .{ model_output, model_handle_prefix, handle, model_handle_suffix },
    );
}

const DecodedFrameHeader = struct {
    stream: Stream,
    payload_len: usize,
};

fn decodeFrameHeader(header: []const u8) !DecodedFrameHeader {
    std.debug.assert(header.len == frame_header_bytes);
    const stream: Stream = switch (header[0]) {
        0 => .stdout,
        1 => .stderr,
        else => return error.InvalidReplayStream,
    };
    const payload_len_u64 = std.mem.readInt(u64, header[1..][0..8], .little);
    const payload_len = std.math.cast(usize, payload_len_u64) orelse
        return error.ReplayFrameTooLarge;
    if (payload_len == 0) return error.EmptyReplayFrame;
    if (payload_len > max_frame_payload_bytes) return error.ReplayFrameTooLarge;
    return .{ .stream = stream, .payload_len = payload_len };
}

const ReplayFile = union(enum) {
    saved: session_child_store.ManagedFile,
    ephemeral: std.Io.File,

    fn deinit(self: *ReplayFile) void {
        switch (self.*) {
            .saved => |*file| file.deinit(),
            .ephemeral => |file| file.close(io_mod.getIo()),
        }
        self.* = undefined;
    }

    fn writeAll(self: *ReplayFile, bytes: []const u8) !void {
        switch (self.*) {
            .saved => |*file| try file.writeAll(bytes),
            .ephemeral => |file| try file.writeStreamingAll(io_mod.getIo(), bytes),
        }
    }

    fn sync(self: *ReplayFile) !void {
        switch (self.*) {
            .saved => |*file| try file.sync(),
            .ephemeral => |file| try io_mod.syncFile(file),
        }
    }

    fn size(self: *ReplayFile) !usize {
        const raw_size = switch (self.*) {
            .saved => |*file| (try file.stat()).size,
            .ephemeral => |file| (try file.stat(io_mod.getIo())).size,
        };
        return std.math.cast(usize, raw_size) orelse error.ReplayTooLarge;
    }

    fn readRange(
        self: *ReplayFile,
        alloc: Allocator,
        start: u64,
        len: usize,
    ) ![]u8 {
        return switch (self.*) {
            .saved => |*file| file.readRange(alloc, start, len),
            .ephemeral => |file| readFileRange(alloc, file, start, len),
        };
    }

    fn readRangeInto(self: *ReplayFile, start: u64, out: []u8) !usize {
        return switch (self.*) {
            .saved => |*file| file.readRangeInto(start, out),
            .ephemeral => |file| readFileRangeInto(file, start, out),
        };
    }
};

fn readFileRange(
    alloc: Allocator,
    file: std.Io.File,
    start: u64,
    len: usize,
) ![]u8 {
    if (len == 0) return mem_utils.dupe(alloc, "");
    const out = try alloc.alloc(u8, len);
    errdefer mem_utils.free(alloc, out);
    const read_len = try readFileRangeInto(file, start, out);
    if (read_len == out.len) return out;
    return alloc.realloc(out, read_len);
}

fn readFileRangeInto(file: std.Io.File, start: u64, out: []u8) !usize {
    if (out.len == 0) return 0;
    return file.readPositionalAll(io_mod.getIo(), out, start);
}

pub const EphemeralStore = struct {
    alloc: Allocator,
    temp_dir: []const u8,
    files: std.StringHashMapUnmanaged(std.Io.File) = .empty,
    mutex: std.Io.Mutex = .init,

    pub fn init(alloc: Allocator) EphemeralStore {
        return .{ .alloc = alloc, .temp_dir = "/tmp" };
    }

    pub fn initForTesting(alloc: Allocator, temp_dir: []const u8) EphemeralStore {
        return .{ .alloc = alloc, .temp_dir = temp_dir };
    }

    pub fn deinit(self: *EphemeralStore) void {
        var iterator = self.files.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.*.close(io_mod.getIo());
            mem_utils.free(self.alloc, entry.key_ptr.*);
        }
        self.files.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn maxShortOrdinal(self: *EphemeralStore) u64 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var max_n: u64 = 0;
        var it = self.files.keyIterator();
        while (it.next()) |key_ptr| {
            if (extractShortOrdinal(key_ptr.*)) |n| {
                if (n > max_n) max_n = n;
            }
        }
        return max_n;
    }

    pub fn renameKey(self: *EphemeralStore, old_handle: []const u8, new_handle: []const u8) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.files.contains(new_handle)) return error.ReplayNameCollision;
        const removed = self.files.fetchRemove(old_handle) orelse return error.ResultHandleNotFound;
        const owned_new = mem_utils.dupe(self.alloc, new_handle) catch |err| {
            self.files.put(self.alloc, removed.key, removed.value) catch {};
            return err;
        };
        self.files.put(self.alloc, owned_new, removed.value) catch |err| {
            mem_utils.free(self.alloc, owned_new);
            self.files.put(self.alloc, removed.key, removed.value) catch {};
            return err;
        };
        mem_utils.free(self.alloc, removed.key);
    }

    fn createSpoolWithStem(
        self: *EphemeralStore,
        alloc: Allocator,
        stem: []const u8,
    ) !OpenSpool {
        if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) {
            return error.EphemeralReplayUnavailable;
        }
        const handle = try std.fmt.allocPrint(alloc, "{s}.bin", .{stem});
        errdefer mem_utils.free(alloc, handle);
        var nonce: [4]u8 = undefined;
        try std.Io.randomSecure(io_mod.getIo(), &nonce);
        const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
        const temp_name = try std.fmt.allocPrint(alloc, ".{s}-{s}.tmp", .{ stem, &nonce_hex });
        defer mem_utils.free(alloc, temp_name);
        const temp_path = try std.fs.path.join(alloc, &.{ self.temp_dir, temp_name });
        defer mem_utils.free(alloc, temp_path);
        var writer_file = std.Io.Dir.createFileAbsolute(io_mod.getIo(), temp_path, .{
            .read = true,
            .exclusive = true,
            .permissions = io_mod.private_file_permissions,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => return error.ReplayNameCollision,
            else => return error.EphemeralReplayUnavailable,
        };
        errdefer writer_file.close(io_mod.getIo());
        std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), temp_path) catch
            return error.EphemeralReplayUnavailable;
        const stored_file = try duplicateFile(writer_file);
        errdefer stored_file.close(io_mod.getIo());
        const owned_handle = try mem_utils.dupe(self.alloc, handle);
        errdefer mem_utils.free(self.alloc, owned_handle);

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.files.contains(handle)) return error.ReplayNameCollision;
        try self.files.put(self.alloc, owned_handle, stored_file);
        @import("../telemetry/telemetry.zig").log(.debug, "session", .{}, "command replay ephemeral backing opened handle_bytes={d}", .{handle.len});
        return .{
            .file = .{ .ephemeral = writer_file },
            .handle = handle,
            .framed_bytes = 0,
        };
    }

    fn open(self: *EphemeralStore, handle: []const u8) !ReplayFile {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const file = self.files.get(handle) orelse return error.ResultHandleNotFound;
        return .{ .ephemeral = try duplicateFile(file) };
    }

    fn delete(self: *EphemeralStore, handle: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const removed = self.files.fetchRemove(handle) orelse return;
        removed.value.close(io);
        mem_utils.free(self.alloc, removed.key);
    }
};

fn duplicateFile(file: std.Io.File) !std.Io.File {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        return error.EphemeralReplayUnavailable;
    }
    const duplicated = std.c.fcntl(file.handle, std.c.F.DUPFD_CLOEXEC, @as(std.c.fd_t, 0));
    if (duplicated < 0) return error.EphemeralReplayUnavailable;
    return .{
        .handle = @intCast(duplicated),
        .flags = file.flags,
    };
}

const ReplayBacking = union(enum) {
    saved: *session_child_store.SessionChildCapability,
    ephemeral: *EphemeralStore,
};

const OpenSpool = struct {
    file: ReplayFile,
    handle: []u8,
    framed_bytes: usize,
};

const OwnedDescriptor = struct {
    handle: []u8,
    framed_bytes: usize,

    fn view(self: OwnedDescriptor) types.CommandOutputReplayDescriptor {
        return .{
            .handle = self.handle,
            .framed_bytes = self.framed_bytes,
        };
    }
};

const CaptureState = union(enum) {
    buffered: std.ArrayList(u8),
    streaming: OpenSpool,
    sealed_file: OwnedDescriptor,
    unavailable,
    retained: ?OwnedDescriptor,
    consumed,
};

/// Arena-lived single-owner handoff. The pointer may be copied with a tool
/// result, but state transitions consume storage at most once.
pub const Capture = struct {
    inline_limit: usize,
    comparison_limit: usize,
    backing: ?ReplayBacking,
    capture_policy: CapturePolicy = .best_effort,
    state: CaptureState = .{ .buffered = .empty },
    had_output: bool = false,
    sealed: bool = false,
    content_hasher: Sha256 = Sha256.init(.{}),
    digest_started: bool = false,

    pub fn create(
        alloc: Allocator,
        inline_limit: usize,
        capability: ?*session_child_store.SessionChildCapability,
    ) !*Capture {
        const capture = try alloc.create(Capture);
        capture.* = .{
            .inline_limit = inline_limit,
            .comparison_limit = inline_limit,
            .backing = if (capability) |value| .{ .saved = value } else null,
        };
        return capture;
    }

    pub fn createEphemeral(
        alloc: Allocator,
        inline_limit: usize,
        store: *EphemeralStore,
    ) !*Capture {
        const capture = try alloc.create(Capture);
        capture.* = .{
            .inline_limit = inline_limit,
            .comparison_limit = inline_limit,
            .backing = .{ .ephemeral = store },
        };
        return capture;
    }

    pub fn setPolicyBeforeCapture(self: *Capture, replay_policy: CapturePolicy) void {
        std.debug.assert(!self.had_output and !self.sealed);
        self.capture_policy = replay_policy;
    }

    pub fn policy(self: *const Capture) CapturePolicy {
        return self.capture_policy;
    }

    /// Records bytes only after the downstream callback accepted them.
    /// Storage failures degrade replay without changing command execution.
    pub fn appendAccepted(
        self: *Capture,
        alloc: Allocator,
        stream: Stream,
        bytes: []const u8,
    ) void {
        if (bytes.len == 0 or self.sealed) return;
        self.had_output = true;
        self.appendAcceptedFallible(alloc, stream, bytes) catch |err| {
            self.makeUnavailable(alloc, err);
            return;
        };
        self.updateDigest(stream, bytes);
    }

    /// Records required command output. Any storage failure becomes visible so
    /// the execution owner can stop the command instead of losing later bytes.
    pub fn appendAcceptedRequired(
        self: *Capture,
        alloc: Allocator,
        stream: Stream,
        bytes: []const u8,
    ) !void {
        if (bytes.len == 0 or self.sealed) return;
        if (self.state == .unavailable) return error.CommandOutputCaptureFailed;
        self.had_output = true;
        self.appendAcceptedFallible(alloc, stream, bytes) catch |err| {
            self.makeUnavailable(alloc, err);
            return error.CommandOutputCaptureFailed;
        };
        self.updateDigest(stream, bytes);
    }

    fn updateDigest(self: *Capture, stream: Stream, bytes: []const u8) void {
        if (!self.digest_started) {
            self.content_hasher.update(replay_magic);
            self.digest_started = true;
        }
        var header: [frame_header_bytes]u8 = undefined;
        header[0] = @intFromEnum(stream);
        std.mem.writeInt(u64, header[1..], @intCast(bytes.len), .little);
        self.content_hasher.update(&header);
        self.content_hasher.update(bytes);
    }

    fn appendAcceptedFallible(
        self: *Capture,
        alloc: Allocator,
        stream: Stream,
        bytes: []const u8,
    ) !void {
        var header: [frame_header_bytes]u8 = undefined;
        header[0] = @intFromEnum(stream);
        const payload_len: u64 = @intCast(bytes.len);
        std.mem.writeInt(u64, header[1..], payload_len, .little);

        switch (self.state) {
            .buffered => |*buffered| {
                const base_len = if (buffered.items.len == 0)
                    replay_magic.len
                else
                    buffered.items.len;
                const with_header = try std.math.add(usize, base_len, header.len);
                const required = try std.math.add(usize, with_header, bytes.len);
                if (required <= self.inline_limit) {
                    try buffered.ensureTotalCapacityPrecise(alloc, required);
                    if (buffered.items.len == 0) buffered.appendSliceAssumeCapacity(replay_magic);
                    buffered.appendSliceAssumeCapacity(&header);
                    buffered.appendSliceAssumeCapacity(bytes);
                    return;
                }
                try self.promoteAndAppend(alloc, buffered, &header, bytes);
            },
            .streaming => |*spool| {
                try spool.file.writeAll(&header);
                try spool.file.writeAll(bytes);
                spool.framed_bytes = try std.math.add(
                    usize,
                    spool.framed_bytes,
                    try std.math.add(usize, header.len, bytes.len),
                );
            },
            .unavailable, .retained, .consumed, .sealed_file => {},
        }
    }

    fn promoteAndAppend(
        self: *Capture,
        alloc: Allocator,
        buffered: *std.ArrayList(u8),
        header: []const u8,
        bytes: []const u8,
    ) !void {
        const backing = self.backing orelse return error.ReplayStoreUnavailable;
        var spool = try createSpool(alloc, backing);
        var transferred = false;
        errdefer if (!transferred) {
            spool.file.deinit();
            self.deleteSpool(spool.handle);
            mem_utils.free(alloc, spool.handle);
        };
        if (buffered.items.len > 0) {
            try spool.file.writeAll(buffered.items);
            spool.framed_bytes = buffered.items.len;
        } else {
            try spool.file.writeAll(replay_magic);
            spool.framed_bytes = replay_magic.len;
        }
        try spool.file.writeAll(header);
        try spool.file.writeAll(bytes);
        spool.framed_bytes = try std.math.add(
            usize,
            spool.framed_bytes,
            try std.math.add(usize, header.len, bytes.len),
        );
        buffered.deinit(alloc);
        self.state = .{ .streaming = spool };
        transferred = true;
    }

    fn sealFallible(self: *Capture, alloc: Allocator) !void {
        if (self.sealed) return;
        self.sealed = true;
        switch (self.state) {
            .streaming => |*spool| {
                try spool.file.sync();
                var digest: [Sha256.digest_length]u8 = undefined;
                var hasher = self.content_hasher;
                hasher.final(&digest);
                try self.contentAddressSpool(alloc, spool, digest);
                const descriptor = OwnedDescriptor{
                    .handle = spool.handle,
                    .framed_bytes = spool.framed_bytes,
                };
                spool.file.deinit();
                self.state = .{ .sealed_file = descriptor };
            },
            else => {},
        }
    }

    /// Closes and synchronizes any spool before the capture leaves tool runtime.
    pub fn seal(self: *Capture, alloc: Allocator) void {
        self.sealFallible(alloc) catch |err| self.makeUnavailable(alloc, err);
    }

    pub fn sealRequired(self: *Capture, alloc: Allocator) !void {
        self.sealFallible(alloc) catch |err| {
            self.makeUnavailable(alloc, err);
            return error.CommandOutputCaptureFailed;
        };
        if (self.state == .unavailable) return error.CommandOutputCaptureFailed;
    }

    pub fn hasOutput(self: *const Capture) bool {
        return self.had_output;
    }

    pub fn setComparisonLimit(self: *Capture, limit: usize) void {
        self.comparison_limit = @max(self.inline_limit, limit);
    }

    pub fn comparisonLimit(self: *const Capture) usize {
        return self.comparison_limit;
    }

    /// Returns a canonical comparison view only when accepted payload stays
    /// within the route's bounded ordinary-result limit. Inline capture still
    /// never exceeds `inline_limit`; a route may compare a larger private spool
    /// when its executor can return more bytes in an ordinary exact result.
    pub fn canonicalizeForComparison(
        self: *Capture,
        alloc: Allocator,
    ) !?command_output_content.CanonicalOutput {
        self.seal(alloc);
        if (!self.had_output) {
            var empty: command_output_content.CanonicalOutput = .{};
            try empty.finish(alloc);
            return empty;
        }
        return switch (self.state) {
            .buffered => |*buffered| try canonicalizeFramedBytes(
                alloc,
                buffered.items,
                self.comparison_limit,
            ),
            .sealed_file => |descriptor| try self.canonicalizeSpool(
                alloc,
                descriptor,
                self.comparison_limit,
            ),
            else => null,
        };
    }

    fn canonicalizeSpool(
        self: *Capture,
        alloc: Allocator,
        descriptor: OwnedDescriptor,
        max_payload_bytes: usize,
    ) !command_output_content.CanonicalOutput {
        const backing = self.backing orelse return error.ReplayStoreUnavailable;
        var reader = try Reader.openBacking(alloc, backing, descriptor.view());
        defer reader.deinit();
        var output: command_output_content.CanonicalOutput = .{};
        errdefer output.deinit(alloc);
        var payload_bytes: usize = 0;
        while (try reader.next(alloc)) |frame| {
            defer mem_utils.free(alloc, frame.payload);
            payload_bytes = try std.math.add(usize, payload_bytes, frame.payload.len);
            if (payload_bytes > max_payload_bytes) return error.ReplayComparisonTooLarge;
            try output.append(alloc, frame.stream, frame.payload);
        }
        try output.finish(alloc);
        return output;
    }

    fn canonicalizeFramedBytes(
        alloc: Allocator,
        bytes: []const u8,
        max_payload_bytes: usize,
    ) !command_output_content.CanonicalOutput {
        if (bytes.len < replay_magic.len or
            !std.mem.eql(u8, bytes[0..replay_magic.len], replay_magic))
        {
            return error.InvalidReplayHeader;
        }
        var output: command_output_content.CanonicalOutput = .{};
        errdefer output.deinit(alloc);
        var offset = replay_magic.len;
        var payload_bytes: usize = 0;
        while (offset < bytes.len) {
            if (bytes.len - offset < frame_header_bytes) {
                return error.TruncatedReplayFrame;
            }
            const header = try decodeFrameHeader(
                bytes[offset..][0..frame_header_bytes],
            );
            const payload_start = try std.math.add(usize, offset, frame_header_bytes);
            const next_offset = try std.math.add(
                usize,
                payload_start,
                header.payload_len,
            );
            if (next_offset > bytes.len) return error.TruncatedReplayFrame;
            payload_bytes = try std.math.add(
                usize,
                payload_bytes,
                header.payload_len,
            );
            if (payload_bytes > max_payload_bytes) return error.ReplayComparisonTooLarge;
            try output.append(
                alloc,
                header.stream,
                bytes[payload_start..next_offset],
            );
            offset = next_offset;
        }
        try output.finish(alloc);
        return output;
    }

    /// Stages a durable descriptor in result memory. The capture remains the
    /// cleanup owner until the caller publishes that memory successfully.
    pub fn retain(
        self: *Capture,
        alloc: Allocator,
    ) ?types.CommandOutputReplay {
        self.seal(alloc);
        if (!self.had_output) {
            self.abort(alloc);
            return null;
        }
        return switch (self.state) {
            .buffered => |*buffered| blk: {
                const descriptor = self.materializeInline(alloc, buffered) catch |err| {
                    self.makeUnavailable(alloc, err);
                    self.state = .{ .retained = null };
                    break :blk .unavailable;
                };
                self.state = .{ .retained = descriptor };
                break :blk .{ .available = descriptor.view() };
            },
            .sealed_file => |descriptor| blk: {
                self.state = .{ .retained = descriptor };
                break :blk .{ .available = descriptor.view() };
            },
            .unavailable => blk: {
                self.state = .{ .retained = null };
                break :blk .unavailable;
            },
            .retained => |descriptor| if (descriptor) |value|
                .{ .available = value.view() }
            else
                .unavailable,
            .streaming => unreachable,
            .consumed => null,
        };
    }

    /// Retains required replay as one durable descriptor. The caller receives
    /// a borrowed view and the capture remains the cleanup owner until handoff.
    pub fn retainRequired(
        self: *Capture,
        alloc: Allocator,
    ) !?types.CommandOutputReplayDescriptor {
        try self.sealRequired(alloc);
        if (!self.had_output) {
            self.abort(alloc);
            return null;
        }
        return switch (self.state) {
            .buffered => |*buffered| blk: {
                const descriptor = self.materializeInline(alloc, buffered) catch |err| {
                    self.makeUnavailable(alloc, err);
                    return error.CommandOutputCaptureFailed;
                };
                self.state = .{ .retained = descriptor };
                break :blk descriptor.view();
            },
            .sealed_file => |descriptor| blk: {
                self.state = .{ .retained = descriptor };
                break :blk descriptor.view();
            },
            .retained => |descriptor| if (descriptor) |value|
                value.view()
            else
                return error.CommandOutputCaptureFailed,
            .unavailable => return error.CommandOutputCaptureFailed,
            .streaming => unreachable,
            .consumed => null,
        };
    }

    fn materializeInline(
        self: *Capture,
        alloc: Allocator,
        buffered: *std.ArrayList(u8),
    ) !OwnedDescriptor {
        const backing = self.backing orelse return error.ReplayStoreUnavailable;
        var spool = try createSpool(alloc, backing);
        var transferred = false;
        errdefer if (!transferred) {
            spool.file.deinit();
            self.deleteSpool(spool.handle);
            mem_utils.free(alloc, spool.handle);
        };
        const framed_bytes = buffered.items.len;
        try spool.file.writeAll(buffered.items);
        try spool.file.sync();
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(buffered.items, &digest, .{});
        try self.contentAddressSpool(alloc, &spool, digest);
        spool.file.deinit();
        buffered.deinit(alloc);
        transferred = true;
        return .{
            .handle = spool.handle,
            .framed_bytes = framed_bytes,
        };
    }

    fn contentAddressSpool(
        self: *Capture,
        alloc: Allocator,
        spool: *OpenSpool,
        digest: [Sha256.digest_length]u8,
    ) !void {
        const backing = self.backing orelse return error.ReplayStoreUnavailable;
        if (backing == .ephemeral) return;
        const capability = backing.saved;
        const target_handle = try contentAddressedHandle(
            alloc,
            spool.handle,
            digest,
        );
        capability.rename(
            .command_artifacts,
            spool.handle,
            target_handle,
        ) catch |err| {
            if (capability.hasIndeterminateEntry(
                .command_artifacts,
                target_handle,
            )) {
                mem_utils.free(alloc, spool.handle);
                spool.handle = target_handle;
            } else {
                mem_utils.free(alloc, target_handle);
            }
            return err;
        };
        mem_utils.free(alloc, spool.handle);
        spool.handle = target_handle;
    }

    /// Deletes a capture before result memory is staged. Safe to invoke repeatedly.
    pub fn abort(self: *Capture, alloc: Allocator) void {
        switch (self.state) {
            .buffered => |*buffered| buffered.deinit(alloc),
            .streaming => |*spool| {
                spool.file.deinit();
                self.deleteSpool(spool.handle);
                mem_utils.free(alloc, spool.handle);
            },
            .sealed_file => |descriptor| {
                self.deleteSpool(descriptor.handle);
                mem_utils.free(alloc, descriptor.handle);
            },
            .unavailable => {},
            .retained => {},
            .consumed => return,
        }
        self.state = .consumed;
    }

    /// Deletes a capture even when `retain` already staged its descriptor.
    /// Callers use this to roll back a failed result-memory publication.
    pub fn discard(self: *Capture, alloc: Allocator) void {
        switch (self.state) {
            .retained => |descriptor| {
                if (descriptor) |value| {
                    self.deleteSpool(value.handle);
                    mem_utils.free(alloc, value.handle);
                }
                self.state = .consumed;
            },
            else => self.abort(alloc),
        }
    }

    /// Releases retained descriptor storage after publication or external
    /// rollback without deleting the session-owned sidecar.
    pub fn releaseRetained(self: *Capture, alloc: Allocator) void {
        switch (self.state) {
            .retained => |descriptor| {
                if (descriptor) |value| mem_utils.free(alloc, value.handle);
                self.state = .consumed;
            },
            .consumed => {},
            else => self.abort(alloc),
        }
    }

    fn makeUnavailable(self: *Capture, alloc: Allocator, err: anyerror) void {
        switch (self.state) {
            .buffered => |*buffered| buffered.deinit(alloc),
            .streaming => |*spool| {
                spool.file.deinit();
                self.deleteSpool(spool.handle);
                mem_utils.free(alloc, spool.handle);
            },
            .sealed_file => |descriptor| {
                self.deleteSpool(descriptor.handle);
                mem_utils.free(alloc, descriptor.handle);
            },
            .unavailable, .retained, .consumed => {},
        }
        self.state = .unavailable;
        @import("../telemetry/telemetry.zig").log(.warn, "session", .{}, "command replay capture unavailable err={s}", .{@errorName(err)});
    }

    fn deleteSpool(self: *Capture, handle: []const u8) void {
        const backing = self.backing orelse return;
        switch (backing) {
            .saved => |capability| capability.delete(.command_artifacts, handle) catch |err| {
                @import("../telemetry/telemetry.zig").log(.err, "session", .{}, "command replay orphan cleanup failed handle_bytes={d} err={s}", .{ handle.len, @errorName(err) });
            },
            .ephemeral => |store| store.delete(handle),
        }
    }
};

fn createSpool(
    alloc: Allocator,
    backing: ReplayBacking,
) !OpenSpool {
    for (0..8) |_| {
        const stem = try randomReplayStem(alloc);
        defer mem_utils.free(alloc, stem);
        return createSpoolWithStem(alloc, backing, stem) catch |err| switch (err) {
            error.ReplayNameCollision => continue,
            else => return err,
        };
    }
    return error.ReplayNameCollision;
}

fn randomReplayStem(alloc: Allocator) ![]u8 {
    var random: [4]u8 = undefined;
    try std.Io.randomSecure(io_mod.getIo(), &random);
    const random_hex = std.fmt.bytesToHex(random, .lower);
    // Prefix with 'r' + 7 hex chars (`cmd-r<7hex>.bin` = exact 16 bytes) so
    // random stems are 100% disjoint from promoted short handles (`cmd-c{N}-*`).
    return std.fmt.allocPrint(
        alloc,
        "cmd-r{s}",
        .{random_hex[0..7]},
    );
}

fn createSpoolWithStem(
    alloc: Allocator,
    backing: ReplayBacking,
    stem: []const u8,
) !OpenSpool {
    return switch (backing) {
        .ephemeral => |store| store.createSpoolWithStem(alloc, stem),
        .saved => |capability| blk: {
            const handle = try std.fmt.allocPrint(alloc, "{s}.bin", .{stem});
            errdefer mem_utils.free(alloc, handle);
            const file = capability.createExclusiveFile(
                alloc,
                .command_artifacts,
                handle,
            ) catch |err| switch (err) {
                error.PathAlreadyExists => return error.ReplayNameCollision,
                else => return err,
            };
            break :blk .{
                .file = .{ .saved = file },
                .handle = handle,
                .framed_bytes = 0,
            };
        },
    };
}

fn contentAddressedHandle(
    alloc: Allocator,
    source_handle: []const u8,
    digest: [Sha256.digest_length]u8,
) ![]u8 {
    return artifact_digest.contentAddressedHandle(
        alloc,
        source_handle,
        ".bin",
        digest,
    ) catch |err| switch (err) {
        error.InvalidArtifactHandle => error.InvalidReplayHandle,
        else => return err,
    };
}

pub fn isReplayHandle(handle: []const u8) bool {
    return (std.mem.startsWith(u8, handle, "cmd-") or
        std.mem.startsWith(u8, handle, "reirin-command-replay-")) and
        std.mem.endsWith(u8, handle, ".bin");
}

pub fn handleMatchesContentDigest(
    handle: []const u8,
    digest: [Sha256.digest_length]u8,
) bool {
    return isReplayHandle(handle) and
        artifact_digest.handleMatchesContentDigest(
            handle,
            ".bin",
            digest,
        );
}

pub fn hasContentDigest(handle: []const u8) bool {
    return artifact_digest.hasContentDigest(handle, ".bin");
}

/// Extracts the 1-based decimal short handle ordinal `N` from any short or
/// promoted replay handle (`"c1"`, `"C1"`, `"cmd-c1"`, `"c1.bin"`, `"cmd-c1.bin"`,
/// or `"cmd-c1-<16hex>.bin"`). Returns null for random stems (`cmd-r...`).
pub fn extractShortOrdinal(handle: []const u8) ?u64 {
    var s = std.mem.trim(u8, handle, " \t\r\n");
    if (std.mem.startsWith(u8, s, "cmd-")) s = s[4..];
    if (s.len < 2 or (s[0] != 'c' and s[0] != 'C')) return null;
    s = s[1..];
    if (s.len == 0 or s[0] == '0') return null;
    var end: usize = 0;
    while (end < s.len and std.ascii.isDigit(s[end])) : (end += 1) {}
    if (end == 0) return null;
    const rest = s[end..];
    if (rest.len == 0 or std.mem.eql(u8, rest, ".bin")) {
        return std.fmt.parseInt(u64, s[0..end], 10) catch null;
    }
    if (rest[0] == '-' and std.mem.endsWith(u8, rest, ".bin")) {
        const hex = rest[1 .. rest.len - 4];
        if (hex.len == 16) {
            for (hex) |ch| {
                if (!std.ascii.isHex(ch)) return null;
            }
            return std.fmt.parseInt(u64, s[0..end], 10) catch null;
        }
    }
    return null;
}

/// Projects a promoted on-disk handle (`"cmd-c1-<16hex>.bin"` or `"cmd-c1.bin"`)
/// to its short model-visible token (`"c1"`), returning a zero-alloc slice into
/// `handle`. Unpromoted/legacy handles are returned unchanged.
pub fn displayReplayHandle(handle: []const u8) []const u8 {
    if (std.mem.startsWith(u8, handle, "cmd-c")) {
        const after_prefix = handle[4..]; // starts with 'c'
        if (after_prefix.len >= 2 and after_prefix[1] >= '1' and after_prefix[1] <= '9') {
            var end: usize = 1;
            while (end < after_prefix.len and std.ascii.isDigit(after_prefix[end])) : (end += 1) {}
            const rest = after_prefix[end..];
            if (rest.len == 0 or std.mem.eql(u8, rest, ".bin") or (rest[0] == '-' and std.mem.endsWith(u8, rest, ".bin"))) {
                return after_prefix[0..end];
            }
        }
    }
    if (extractShortOrdinal(handle) != null and (handle[0] == 'c' or handle[0] == 'C')) {
        var end: usize = 1;
        while (end < handle.len and std.ascii.isDigit(handle[end])) : (end += 1) {}
        return handle[0..end];
    }
    return handle;
}

/// Resolves either a full content-addressed handle or a short handle (`"c1"`,
/// `"cmd-c1"`, etc.) against the session's `.command_artifacts` directory.
/// Completely stateless: survives 200K compaction and `--session` resume.
pub fn resolveReplayHandleManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    raw_handle: []const u8,
) ![]u8 {
    if (hasContentDigest(raw_handle)) {
        return try mem_utils.dupe(alloc, raw_handle);
    }
    const ordinal = extractShortOrdinal(raw_handle) orelse return error.ResultHandleNotFound;
    var prefix_buf: [32]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "cmd-c{d}-", .{ordinal}) catch return error.ResultHandleNotFound;
    var entries = capability.iterate(alloc, .command_artifacts) catch |err| switch (err) {
        error.FileNotFound => return error.ResultHandleNotFound,
        else => return err,
    };
    defer entries.deinit();
    for (entries.names) |name| {
        if (std.mem.startsWith(u8, name, prefix) and hasContentDigest(name)) {
            return try mem_utils.dupe(alloc, name);
        }
    }
    return error.ResultHandleNotFound;
}

pub fn resolveReplayHandleEphemeral(
    alloc: Allocator,
    store: *EphemeralStore,
    raw_handle: []const u8,
) ![]u8 {
    const io = io_mod.getIo();
    store.mutex.lockUncancelable(io);
    defer store.mutex.unlock(io);
    if (store.files.contains(raw_handle)) {
        return try mem_utils.dupe(alloc, raw_handle);
    }
    const ordinal = extractShortOrdinal(raw_handle) orelse return error.ResultHandleNotFound;
    var exact_buf: [32]u8 = undefined;
    const exact = std.fmt.bufPrint(&exact_buf, "cmd-c{d}.bin", .{ordinal}) catch return error.ResultHandleNotFound;
    if (store.files.contains(exact)) {
        return try mem_utils.dupe(alloc, exact);
    }
    var prefix_buf: [32]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "cmd-c{d}-", .{ordinal}) catch return error.ResultHandleNotFound;
    var it = store.files.keyIterator();
    while (it.next()) |key_ptr| {
        if (std.mem.startsWith(u8, key_ptr.*, prefix)) {
            return try mem_utils.dupe(alloc, key_ptr.*);
        }
    }
    return error.ResultHandleNotFound;
}

pub const Frame = struct {
    stream: Stream,
    payload: []u8,
};

pub const Byte = struct {
    stream: Stream,
    value: u8,
};

pub const Reader = struct {
    file: ReplayFile,
    size: usize,
    offset: usize,
    byte_buffer: [8192]u8 = undefined,
    byte_buffer_index: usize = 0,
    byte_buffer_len: usize = 0,
    byte_stream: Stream = .stdout,
    frame_remaining: usize = 0,

    // Fallible constructors use noinline out-parameter boundaries so errors do
    // not materialize Reader's unused 8 KiB payload.
    pub fn open(
        alloc: Allocator,
        capability: *session_child_store.SessionChildCapability,
        descriptor: types.CommandOutputReplayDescriptor,
    ) !Reader {
        var reader: Reader = undefined;
        try openBackingInto(&reader, alloc, .{ .saved = capability }, descriptor);
        return reader;
    }

    fn openBacking(
        alloc: Allocator,
        backing: ReplayBacking,
        descriptor: types.CommandOutputReplayDescriptor,
    ) !Reader {
        var reader: Reader = undefined;
        try openBackingInto(&reader, alloc, backing, descriptor);
        return reader;
    }

    noinline fn openBackingInto(
        out: *Reader,
        alloc: Allocator,
        backing: ReplayBacking,
        descriptor: types.CommandOutputReplayDescriptor,
    ) !void {
        var file = switch (backing) {
            .saved => |capability| ReplayFile{ .saved = try capability.openFileReadOnly(
                alloc,
                .command_artifacts,
                descriptor.handle,
            ) },
            .ephemeral => |store| try store.open(descriptor.handle),
        };
        const size = file.size() catch |err| {
            file.deinit();
            return err;
        };
        if (size != descriptor.framed_bytes) {
            file.deinit();
            return error.ReplaySizeMismatch;
        }
        try initializeInto(out, alloc, file, size);
    }

    pub fn openHandle(
        alloc: Allocator,
        capability: *session_child_store.SessionChildCapability,
        handle: []const u8,
    ) !Reader {
        var reader: Reader = undefined;
        try openHandleInto(&reader, alloc, capability, handle);
        return reader;
    }

    noinline fn openHandleInto(
        out: *Reader,
        alloc: Allocator,
        capability: *session_child_store.SessionChildCapability,
        handle: []const u8,
    ) !void {
        if (!hasContentDigest(handle)) return error.ResultHandleNotFound;
        var file = ReplayFile{ .saved = capability.openFileReadOnly(
            alloc,
            .command_artifacts,
            handle,
        ) catch |err| switch (err) {
            error.FileNotFound => return error.ResultHandleNotFound,
            else => return err,
        } };
        const size = file.size() catch |err| {
            file.deinit();
            return err;
        };
        try initializeInto(out, alloc, file, size);
    }

    pub fn openEphemeralHandle(
        alloc: Allocator,
        store: *EphemeralStore,
        handle: []const u8,
    ) !Reader {
        var reader: Reader = undefined;
        try openEphemeralHandleInto(&reader, alloc, store, handle);
        return reader;
    }

    noinline fn openEphemeralHandleInto(
        out: *Reader,
        alloc: Allocator,
        store: *EphemeralStore,
        handle: []const u8,
    ) !void {
        var file = try store.open(handle);
        const size = file.size() catch |err| {
            file.deinit();
            return err;
        };
        try initializeInto(out, alloc, file, size);
    }

    noinline fn initializeInto(
        out: *Reader,
        alloc: Allocator,
        file: ReplayFile,
        size: usize,
    ) !void {
        var owned_file = file;
        errdefer owned_file.deinit();
        if (size < replay_magic.len) return error.InvalidReplayHeader;
        const magic = try readExactRange(alloc, &owned_file, 0, replay_magic.len);
        defer mem_utils.free(alloc, magic);
        if (!std.mem.eql(u8, magic, replay_magic)) return error.InvalidReplayHeader;
        out.* = .{
            .file = owned_file,
            .size = size,
            .offset = replay_magic.len,
        };
    }

    pub fn deinit(self: *Reader) void {
        self.file.deinit();
        self.* = undefined;
    }

    /// Returns one owned callback frame; caller frees `payload`.
    pub fn next(self: *Reader, alloc: Allocator) !?Frame {
        if (self.byte_buffer_index != self.byte_buffer_len or self.frame_remaining != 0) {
            return error.ReplayReaderModeConflict;
        }
        if (self.offset == self.size) return null;
        if (self.size - self.offset < frame_header_bytes) {
            return error.TruncatedReplayFrame;
        }
        const header = try readExactRange(
            alloc,
            &self.file,
            self.offset,
            frame_header_bytes,
        );
        defer mem_utils.free(alloc, header);
        const decoded = try decodeFrameHeader(header);
        const payload_start = try std.math.add(usize, self.offset, frame_header_bytes);
        const next_offset = try std.math.add(
            usize,
            payload_start,
            decoded.payload_len,
        );
        if (next_offset > self.size) return error.TruncatedReplayFrame;
        const payload = try readExactRange(
            alloc,
            &self.file,
            payload_start,
            decoded.payload_len,
        );
        self.offset = next_offset;
        return .{ .stream = decoded.stream, .payload = payload };
    }

    /// Returns one validated callback byte without allocating frame payloads.
    /// The fixed internal page keeps full-transcript replay memory independent
    /// of callback count and frame size.
    pub fn nextByte(self: *Reader) !?Byte {
        while (true) {
            if (self.byte_buffer_index < self.byte_buffer_len) {
                const value = self.byte_buffer[self.byte_buffer_index];
                self.byte_buffer_index += 1;
                return .{ .stream = self.byte_stream, .value = value };
            }
            self.byte_buffer_index = 0;
            self.byte_buffer_len = 0;

            if (self.frame_remaining == 0) {
                if (self.offset == self.size) return null;
                if (self.size - self.offset < frame_header_bytes) {
                    return error.TruncatedReplayFrame;
                }
                var header: [frame_header_bytes]u8 = undefined;
                try readExactInto(&self.file, self.offset, &header);
                const decoded = try decodeFrameHeader(&header);
                self.byte_stream = decoded.stream;
                self.offset = try std.math.add(usize, self.offset, frame_header_bytes);
                const payload_end = try std.math.add(
                    usize,
                    self.offset,
                    decoded.payload_len,
                );
                if (payload_end > self.size) return error.TruncatedReplayFrame;
                self.frame_remaining = decoded.payload_len;
            }

            const read_len = @min(self.byte_buffer.len, self.frame_remaining);
            try readExactInto(
                &self.file,
                self.offset,
                self.byte_buffer[0..read_len],
            );
            self.offset = try std.math.add(usize, self.offset, read_len);
            self.frame_remaining -= read_len;
            self.byte_buffer_len = read_len;
        }
    }
};

const max_coalesced_chunk_bytes: usize = 16 * 1024;

/// Preserves valid UTF-8, real newlines, and tabs while escaping control bytes
/// (other than \n/\t) and invalid UTF-8 sequences as \xHH.
fn sanitizeReplayText(alloc: Allocator, payload: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, payload.len);
    var i: usize = 0;
    while (i < payload.len) {
        const b = payload[i];
        if (b == '\n' or b == '\t' or (b >= 0x20 and b <= 0x7e)) {
            try out.append(alloc, b);
            i += 1;
            continue;
        }
        if (b == '\r' and i + 1 < payload.len and payload[i + 1] == '\n') {
            i += 1;
            continue;
        }
        if (b >= 0x80) {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
            if (seq_len > 0 and seq_len <= payload.len - i) {
                if (std.unicode.utf8Decode(payload[i..][0..seq_len])) |cp| {
                    if (cp >= 0xa0) {
                        try out.appendSlice(alloc, payload[i..][0..seq_len]);
                        i += seq_len;
                        continue;
                    }
                } else |_| {}
            }
        }
        var esc: [4]u8 = undefined;
        const written = std.fmt.bufPrint(&esc, "\\x{x:0>2}", .{b}) catch unreachable;
        try out.appendSlice(alloc, written);
        i += 1;
    }
    return try out.toOwnedSlice(alloc);
}

const AgentProjectionMode = enum {
    coalesced,
    lines,
};

const AgentProjectionReader = struct {
    reader: *Reader,
    mode: AgentProjectionMode = .coalesced,
    line: std.ArrayList(u8) = .empty,
    stream: ?Stream = null,
    last_emitted_stream: ?Stream = null,
    last_ended_with_newline: bool = true,
    pending_byte: ?Byte = null,

    fn deinit(self: *AgentProjectionReader, alloc: Allocator) void {
        self.line.deinit(alloc);
        self.* = undefined;
    }

    /// Projects clean output while keeping memory bounded.
    /// In `.coalesced` mode (paging), consecutive same-stream lines are emitted
    /// directly with real newlines and stream headers only on stderr switches.
    /// In `.lines` mode (query search), each logical line is yielded cleanly.
    fn next(self: *AgentProjectionReader, alloc: Allocator) !?[]u8 {
        const chunk_limit = switch (self.mode) {
            .coalesced => max_coalesced_chunk_bytes,
            .lines => max_agent_line_bytes,
        };
        while (true) {
            const next_byte = if (self.pending_byte) |byte| blk: {
                self.pending_byte = null;
                break :blk byte;
            } else (try self.reader.nextByte()) orelse {
                if (self.stream == null) return null;
                return try self.flush(alloc, true);
            };

            if (self.stream) |stream| {
                if (stream != next_byte.stream) {
                    self.pending_byte = next_byte;
                    return try self.flush(alloc, true);
                }
            } else {
                self.stream = next_byte.stream;
            }

            const at_limit = switch (self.mode) {
                .coalesced => self.line.items.len >= chunk_limit and (next_byte.value & 0xc0) != 0x80,
                .lines => self.line.items.len >= chunk_limit,
            };
            if (at_limit) {
                self.pending_byte = next_byte;
                return try self.flush(alloc, false);
            }
            try self.line.append(alloc, next_byte.value);
            if (self.mode == .lines and next_byte.value == '\n') {
                return try self.flush(alloc, true);
            }
        }
    }

    fn flush(self: *AgentProjectionReader, alloc: Allocator, reset_stream: bool) ![]u8 {
        const stream = self.stream.?;
        defer {
            self.line.clearRetainingCapacity();
            if (reset_stream) self.stream = null;
        }
        const sanitized = try sanitizeReplayText(alloc, self.line.items);
        defer mem_utils.free(alloc, sanitized);

        switch (self.mode) {
            .coalesced => {
                const prev_stream = self.last_emitted_stream;
                const need_header = (stream == .stderr and prev_stream != .stderr) or
                    (stream == .stdout and prev_stream == .stderr);
                const need_leading_nl = need_header and !self.last_ended_with_newline;
                self.last_emitted_stream = stream;
                if (sanitized.len > 0) {
                    self.last_ended_with_newline = sanitized[sanitized.len - 1] == '\n';
                } else if (need_header) {
                    self.last_ended_with_newline = true;
                }
                if (!need_header) {
                    return try mem_utils.dupe(alloc, sanitized);
                }
                const header = if (stream == .stderr) "[stderr]\n" else "[stdout]\n";
                return std.fmt.allocPrint(
                    alloc,
                    "{s}{s}{s}",
                    .{ if (need_leading_nl) "\n" else "", header, sanitized },
                );
            },
            .lines => {
                const need_nl = sanitized.len == 0 or sanitized[sanitized.len - 1] != '\n';
                return switch (stream) {
                    .stdout => if (need_nl)
                        std.fmt.allocPrint(alloc, "{s}\n", .{sanitized})
                    else
                        mem_utils.dupe(alloc, sanitized),
                    .stderr => std.fmt.allocPrint(
                        alloc,
                        "[stderr] {s}{s}",
                        .{ sanitized, if (need_nl) "\n" else "" },
                    ),
                };
            },
        }
    }
};

/// One byte range of a replay's agent projection. `start_byte` is 1-based
/// and `end_byte` inclusive; `text` is caller-owned.
pub const AgentPage = struct {
    start_byte: usize,
    end_byte: usize,
    total_bytes: usize,
    text: []u8,

    pub fn deinit(self: AgentPage, alloc: Allocator) void {
        mem_utils.free(alloc, self.text);
    }
};

/// Projected blocks containing a literal query. `query` is the trimmed
/// query borrowed from the caller; `truncated` means a cap stopped the scan.
pub const AgentMatches = struct {
    query: []const u8,
    text: []u8,
    match_count: usize,
    truncated: bool,

    pub fn deinit(self: AgentMatches, alloc: Allocator) void {
        mem_utils.free(alloc, self.text);
    }
};

pub fn readAgentPageManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    start_byte: usize,
    byte_count: usize,
) ![]u8 {
    const page = try agentPageManaged(alloc, capability, handle, start_byte, byte_count);
    defer page.deinit(alloc);
    return formatAgentPage(alloc, handle, page);
}

pub fn readAgentPageEphemeral(
    alloc: Allocator,
    store: *EphemeralStore,
    handle: []const u8,
    start_byte: usize,
    byte_count: usize,
) ![]u8 {
    const page = try agentPageEphemeral(alloc, store, handle, start_byte, byte_count);
    defer page.deinit(alloc);
    return formatAgentPage(alloc, handle, page);
}

pub fn agentPageManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    start_byte: usize,
    byte_count: usize,
) !AgentPage {
    const resolved = try resolveReplayHandleManaged(alloc, capability, handle);
    defer mem_utils.free(alloc, resolved);
    var reader = try Reader.openHandle(alloc, capability, resolved);
    defer reader.deinit();
    return readAgentPage(alloc, &reader, start_byte, byte_count);
}

pub fn agentPageEphemeral(
    alloc: Allocator,
    store: *EphemeralStore,
    handle: []const u8,
    start_byte: usize,
    byte_count: usize,
) !AgentPage {
    const resolved = try resolveReplayHandleEphemeral(alloc, store, handle);
    defer mem_utils.free(alloc, resolved);
    var reader = try Reader.openEphemeralHandle(alloc, store, resolved);
    defer reader.deinit();
    return readAgentPage(alloc, &reader, start_byte, byte_count);
}

/// The model-visible `<command_output>` view of one page.
pub fn formatAgentPage(alloc: Allocator, handle: []const u8, page: AgentPage) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "<command_output handle=\"{s}\" start_byte=\"{d}\" end_byte=\"{d}\" total_bytes=\"{d}\">\n{s}</command_output>",
        .{ handle, page.start_byte, page.end_byte, page.total_bytes, page.text },
    );
}

fn readAgentPage(
    alloc: Allocator,
    reader: *Reader,
    start_byte: usize,
    byte_count: usize,
) !AgentPage {
    const requested_start = if (start_byte == 0) 0 else start_byte - 1;
    var projected_offset: usize = 0;
    var page_start: ?usize = null;
    var page_closed = false;
    var page: std.ArrayList(u8) = .empty;
    defer page.deinit(alloc);
    var projector: AgentProjectionReader = .{ .reader = reader };
    defer projector.deinit(alloc);

    while (try projector.next(alloc)) |block| {
        defer mem_utils.free(alloc, block);
        const block_end = try std.math.add(usize, projected_offset, block.len);
        if (!page_closed and block_end > requested_start and page.items.len < byte_count) {
            const local_start = if (requested_start > projected_offset)
                requested_start - projected_offset
            else
                0;
            const safe_start = text_utils.utf8ForwardBoundary(block, local_start);
            if (page_start == null) page_start = projected_offset + safe_start;
            const available = block.len - safe_start;
            const remaining = byte_count - page.items.len;
            const raw_end = safe_start + @min(available, remaining);
            const safe_end = text_utils.utf8BackwardBoundary(block, raw_end);
            if (safe_end > safe_start) {
                try page.appendSlice(alloc, block[safe_start..safe_end]);
            }
            if (safe_end < raw_end or page.items.len == byte_count) {
                page_closed = true;
            }
        }
        projected_offset = block_end;
    }

    const response_start = page_start orelse @min(requested_start, projected_offset);
    const response_end = try std.math.add(usize, response_start, page.items.len);
    return .{
        .start_byte = response_start + 1,
        .end_byte = response_end,
        .total_bytes = projected_offset,
        .text = try page.toOwnedSlice(alloc),
    };
}

pub fn searchAgentQueryManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    query: []const u8,
    max_response_bytes: usize,
) ![]u8 {
    const found = try agentMatchesManaged(alloc, capability, handle, query, max_response_bytes);
    defer found.deinit(alloc);
    return formatAgentMatches(alloc, handle, found);
}

pub fn searchAgentQueryEphemeral(
    alloc: Allocator,
    store: *EphemeralStore,
    handle: []const u8,
    query: []const u8,
    max_response_bytes: usize,
) ![]u8 {
    const found = try agentMatchesEphemeral(alloc, store, handle, query, max_response_bytes);
    defer found.deinit(alloc);
    return formatAgentMatches(alloc, handle, found);
}

pub fn agentMatchesManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    query: []const u8,
    max_response_bytes: usize,
) !AgentMatches {
    const trimmed_query = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed_query.len == 0) return error.InvalidQuery;
    const resolved = try resolveReplayHandleManaged(alloc, capability, handle);
    defer mem_utils.free(alloc, resolved);
    var reader = try Reader.openHandle(alloc, capability, resolved);
    defer reader.deinit();
    return searchAgentQuery(alloc, &reader, trimmed_query, max_response_bytes);
}

pub fn agentMatchesEphemeral(
    alloc: Allocator,
    store: *EphemeralStore,
    handle: []const u8,
    query: []const u8,
    max_response_bytes: usize,
) !AgentMatches {
    const trimmed_query = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed_query.len == 0) return error.InvalidQuery;
    const resolved = try resolveReplayHandleEphemeral(alloc, store, handle);
    defer mem_utils.free(alloc, resolved);
    var reader = try Reader.openEphemeralHandle(alloc, store, resolved);
    defer reader.deinit();
    return searchAgentQuery(alloc, &reader, trimmed_query, max_response_bytes);
}

/// The model-visible `<command_output_query>` view of a query's matches.
pub fn formatAgentMatches(alloc: Allocator, handle: []const u8, found: AgentMatches) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "<command_output_query handle=\"{s}\">\nquery: {f}\n{s}{s}</command_output_query>",
        .{ handle, std.json.fmt(found.query, .{}), found.text, if (found.match_count == 0) "(no matches)\n" else "" },
    );
}

fn appendBoundedQueryLine(
    alloc: Allocator,
    matches: *std.ArrayList(u8),
    line_no: usize,
    raw_line: []const u8,
    max_response_bytes: usize,
    truncated: *bool,
) !bool {
    var prefix_buf: [32]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "{d} ", .{line_no}) catch return false;
    const remaining = max_response_bytes -| matches.items.len;
    if (remaining <= prefix.len) {
        truncated.* = true;
        return false;
    }
    try matches.appendSlice(alloc, prefix);
    const body_rem = max_response_bytes -| matches.items.len;
    const end = text_utils.utf8BackwardBoundary(raw_line, @min(raw_line.len, body_rem));
    if (end < raw_line.len) truncated.* = true;
    if (end > 0) try matches.appendSlice(alloc, raw_line[0..end]);
    if (end == raw_line.len and (raw_line.len == 0 or raw_line[raw_line.len - 1] != '\n')) {
        if (matches.items.len < max_response_bytes) {
            try matches.append(alloc, '\n');
        }
    }
    return true;
}

fn appendQueryLineWithSeparator(
    alloc: Allocator,
    matches: *std.ArrayList(u8),
    last_emitted_line: *usize,
    line_no: usize,
    raw_line: []const u8,
    max_response_bytes: usize,
    truncated: *bool,
) !bool {
    const saved_len = matches.items.len;
    if (last_emitted_line.* > 0 and line_no > last_emitted_line.* + 1) {
        if (matches.items.len + 4 >= max_response_bytes) {
            truncated.* = true;
            return false;
        }
        try matches.appendSlice(alloc, "---\n");
    }
    if (try appendBoundedQueryLine(alloc, matches, line_no, raw_line, max_response_bytes, truncated)) {
        last_emitted_line.* = line_no;
        return true;
    }
    matches.shrinkRetainingCapacity(saved_len);
    return false;
}

fn searchAgentQuery(
    alloc: Allocator,
    reader: *Reader,
    trimmed_query: []const u8,
    max_response_bytes: usize,
) !AgentMatches {
    var matches: std.ArrayList(u8) = .empty;
    defer matches.deinit(alloc);
    var match_count: usize = 0;
    var truncated = false;
    var projector: AgentProjectionReader = .{ .reader = reader, .mode = .lines };
    defer projector.deinit(alloc);

    // Emit merged -1/+4 context windows with space-only `{d} {s}` line numbers
    // (O(1) streaming memory; proven on 40L ablation: P:F 0:4 -> 3:2, CE 3.1x).
    const context_line_max_bytes: usize = 4 * 1024;
    var line_no: usize = 0;
    var last_emitted_line: usize = 0;
    var after_remaining: usize = 0;
    var prev_line: ?[]u8 = null;
    defer if (prev_line) |p| mem_utils.free(alloc, p);

    while (try projector.next(alloc)) |block| {
        line_no += 1;
        const is_match = std.mem.find(u8, block, trimmed_query) != null;
        if (is_match) {
            if (match_count >= 50 or matches.items.len >= max_response_bytes) {
                mem_utils.free(alloc, block);
                truncated = true;
                break;
            }
            if (prev_line) |prev| {
                const prev_no = line_no - 1;
                if (prev_no > last_emitted_line) {
                    _ = try appendQueryLineWithSeparator(
                        alloc,
                        &matches,
                        &last_emitted_line,
                        prev_no,
                        prev,
                        max_response_bytes,
                        &truncated,
                    );
                }
            }
            _ = try appendQueryLineWithSeparator(
                alloc,
                &matches,
                &last_emitted_line,
                line_no,
                block,
                max_response_bytes,
                &truncated,
            );
            match_count += 1;
            after_remaining = 4;
        } else if (after_remaining > 0) {
            if (block.len <= context_line_max_bytes) {
                if (matches.items.len < max_response_bytes) {
                    _ = try appendQueryLineWithSeparator(
                        alloc,
                        &matches,
                        &last_emitted_line,
                        line_no,
                        block,
                        max_response_bytes,
                        &truncated,
                    );
                } else {
                    truncated = true;
                }
            }
            after_remaining -= 1;
        }
        if (prev_line) |old_prev| mem_utils.free(alloc, old_prev);
        if (block.len <= context_line_max_bytes) {
            prev_line = block;
        } else {
            mem_utils.free(alloc, block);
            prev_line = null;
        }
    }
    return .{
        .query = trimmed_query,
        .text = try matches.toOwnedSlice(alloc),
        .match_count = match_count,
        .truncated = truncated,
    };
}

fn readExactInto(
    file: *ReplayFile,
    start: usize,
    out: []u8,
) !void {
    const start_u64 = std.math.cast(u64, start) orelse
        return error.ReplayOffsetTooLarge;
    const read_len = try file.readRangeInto(start_u64, out);
    if (read_len != out.len) return error.UnexpectedEndOfReplay;
}

fn readExactRange(
    alloc: Allocator,
    file: *ReplayFile,
    start: usize,
    len: usize,
) ![]u8 {
    const start_u64 = std.math.cast(u64, start) orelse
        return error.ReplayOffsetTooLarge;
    const bytes = try file.readRange(alloc, start_u64, len);
    if (bytes.len != len) {
        mem_utils.free(alloc, bytes);
        return error.UnexpectedEndOfReplay;
    }
    return bytes;
}

test "command replay capture spills without losing callback order" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var capture_arena = std.heap.ArenaAllocator.init(alloc);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const capture = try Capture.create(capture_alloc, 20, &capability);
    defer capture.abort(capture_alloc);
    capture.appendAccepted(capture_alloc, .stdout, "A");
    capture.appendAccepted(capture_alloc, .stderr, "B\n");
    capture.appendAccepted(capture_alloc, .stdout, "C\n");
    capture.seal(capture_alloc);

    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    const replay_path = try std.fs.path.join(
        alloc,
        &.{ "logs", "commands", descriptor.handle },
    );
    defer alloc.free(replay_path);
    const replay_stat = try session_dir.statFile(
        io_mod.getIo(),
        replay_path,
        .{ .follow_symlinks = false },
    );
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o600), replay_stat.permissions.toMode() & 0o777);
    var reader = try Reader.open(alloc, &capability, descriptor);
    defer reader.deinit();

    const first = (try reader.next(alloc)).?;
    defer alloc.free(first.payload);
    try std.testing.expectEqual(Stream.stdout, first.stream);
    try std.testing.expectEqualStrings("A", first.payload);
    const second = (try reader.next(alloc)).?;
    defer alloc.free(second.payload);
    try std.testing.expectEqual(Stream.stderr, second.stream);
    try std.testing.expectEqualStrings("B\n", second.payload);
    const third = (try reader.next(alloc)).?;
    defer alloc.free(third.payload);
    try std.testing.expectEqual(Stream.stdout, third.stream);
    try std.testing.expectEqualStrings("C\n", third.payload);
    try std.testing.expect((try reader.next(alloc)) == null);

    var byte_reader = try Reader.open(alloc, &capability, descriptor);
    defer byte_reader.deinit();
    const expected = [_]Byte{
        .{ .stream = .stdout, .value = 'A' },
        .{ .stream = .stderr, .value = 'B' },
        .{ .stream = .stderr, .value = '\n' },
        .{ .stream = .stdout, .value = 'C' },
        .{ .stream = .stdout, .value = '\n' },
    };
    for (expected) |expected_byte| {
        const actual = (try byte_reader.nextByte()).?;
        try std.testing.expectEqual(expected_byte.stream, actual.stream);
        try std.testing.expectEqual(expected_byte.value, actual.value);
    }
    try std.testing.expect((try byte_reader.nextByte()) == null);
}

test "required command replay reports unavailable backing instead of dropping output" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const capture = try Capture.create(arena, 0, null);
    defer capture.abort(arena);

    try std.testing.expectError(
        error.CommandOutputCaptureFailed,
        capture.appendAcceptedRequired(arena, .stdout, "required\n"),
    );
    try std.testing.expectError(
        error.CommandOutputCaptureFailed,
        capture.appendAcceptedRequired(arena, .stderr, "still required\n"),
    );
}

test "saved and ephemeral replay backings share collision handling" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const stem = "reirin-command-replay-fixed-collision";
    var saved = try createSpoolWithStem(alloc, .{ .saved = &capability }, stem);
    defer {
        saved.file.deinit();
        capability.delete(.command_artifacts, saved.handle) catch {};
        alloc.free(saved.handle);
    }
    try std.testing.expectError(
        error.ReplayNameCollision,
        createSpoolWithStem(alloc, .{ .saved = &capability }, stem),
    );

    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var ephemeral_store = EphemeralStore.initForTesting(alloc, temp_path);
    defer ephemeral_store.deinit();
    var ephemeral = try createSpoolWithStem(
        alloc,
        .{ .ephemeral = &ephemeral_store },
        stem,
    );
    defer {
        ephemeral.file.deinit();
        ephemeral_store.delete(ephemeral.handle);
        alloc.free(ephemeral.handle);
    }
    try std.testing.expectError(
        error.ReplayNameCollision,
        createSpoolWithStem(
            alloc,
            .{ .ephemeral = &ephemeral_store },
            stem,
        ),
    );
}

test "ephemeral command replay unlinks backing before publication and remains readable" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, "TOKEN=private-value\nephemeral needle\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    var inspect_dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), temp_path, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer inspect_dir.close(io_mod.getIo());
    var entries = inspect_dir.iterate();
    try std.testing.expect(try entries.next(io_mod.getIo()) == null);

    var reader = try Reader.openEphemeralHandle(alloc, &store, descriptor.handle);
    defer reader.deinit();
    const frame = (try reader.next(alloc)) orelse return error.TestExpectedReplay;
    defer alloc.free(frame.payload);
    try std.testing.expectEqual(Stream.stdout, frame.stream);
    try std.testing.expectEqualStrings(
        "TOKEN=private-value\nephemeral needle\n",
        frame.payload,
    );

    const page = try readAgentPageEphemeral(
        alloc,
        &store,
        descriptor.handle,
        1,
        4096,
    );
    defer alloc.free(page);
    try std.testing.expect(std.mem.find(u8, page, "TOKEN=private-value") != null);
    try std.testing.expect(std.mem.find(u8, page, "[redacted]") == null);
    try std.testing.expect(std.mem.find(u8, page, "ephemeral needle") != null);
}

test "agent command replay preserves secrets split across callback frames" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, "TOKEN=private-");
    try capture.appendAcceptedRequired(arena, .stdout, "value\nneedle split across frames\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const page = try readAgentPageEphemeral(
        alloc,
        &store,
        descriptor.handle,
        1,
        4096,
    );
    defer alloc.free(page);
    try std.testing.expect(std.mem.find(u8, page, "TOKEN=private-value") != null);
    try std.testing.expect(std.mem.find(u8, page, "[redacted]") == null);

    const query = try searchAgentQueryEphemeral(
        alloc,
        &store,
        descriptor.handle,
        "split across frames",
        4096,
    );
    defer alloc.free(query);
    try std.testing.expect(std.mem.find(u8, query, "needle split across frames") != null);
}

test "agent command replay pages stay contiguous across utf8 boundaries" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, "ab\xe2\x98\x83cd\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const first = try readAgentPageEphemeral(
        alloc,
        &store,
        descriptor.handle,
        1,
        3,
    );
    defer alloc.free(first);
    try std.testing.expect(std.mem.find(u8, first, "start_byte=\"1\"") != null);
    try std.testing.expect(std.mem.find(u8, first, "end_byte=\"2\"") != null);
    try std.testing.expect(std.mem.find(u8, first, "[stdout]") == null);
    try std.testing.expect(std.mem.find(u8, first, "\\x0a") == null);
    const first_body_start = (std.mem.find(u8, first, ">\n") orelse
        return error.TestExpectedReplay) + 2;
    const first_body_end = std.mem.findPos(
        u8,
        first,
        first_body_start,
        "</command_output>",
    ) orelse return error.TestExpectedReplay;
    const first_body = first[first_body_start..first_body_end];
    try std.testing.expectEqualStrings("ab", first_body);

    const second = try readAgentPageEphemeral(
        alloc,
        &store,
        descriptor.handle,
        3,
        4096,
    );
    defer alloc.free(second);
    try std.testing.expect(std.mem.find(u8, second, "start_byte=\"3\"") != null);
    try std.testing.expect(std.mem.find(u8, second, "\xe2\x98\x83cd\n") != null);
}

test "agent command replay keeps split utf8 valid and streams oversized secret-bearing lines" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, "utf8 split \xe2");
    try capture.appendAcceptedRequired(arena, .stdout, "\x98\x83\nTOKEN=");
    const oversized = try arena.alloc(u8, max_agent_line_bytes / 2 + 1);
    @memset(oversized, 's');
    try capture.appendAcceptedRequired(arena, .stdout, oversized);
    try capture.appendAcceptedRequired(arena, .stdout, oversized);
    try capture.appendAcceptedRequired(arena, .stdout, "\nafter oversized line\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const page = try readAgentPageEphemeral(
        alloc,
        &store,
        descriptor.handle,
        1,
        4096,
    );
    defer alloc.free(page);
    try std.testing.expect(std.unicode.utf8ValidateSlice(page));
    try std.testing.expect(std.mem.find(u8, page, "utf8 split \xe2\x98\x83") != null);
    try std.testing.expect(std.mem.find(u8, page, "output line omitted") == null);
    try std.testing.expect(std.mem.find(u8, page, "TOKEN=ssssssss") != null);

    const query = try searchAgentQueryEphemeral(
        alloc,
        &store,
        descriptor.handle,
        "after oversized line",
        4096,
    );
    defer alloc.free(query);
    try std.testing.expect(std.mem.find(u8, query, "after oversized line") != null);
    try std.testing.expect(std.mem.find(u8, query, "output line omitted") == null);
}

test "agent command replay query inserts gap separator around skipped oversized context lines" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const capture = try Capture.createEphemeral(arena, 0, &store);
    const huge = "z" ** (5 * 1024);
    try capture.appendAcceptedRequired(arena, .stdout, huge ++ "\nMATCH_LINE\n" ++ huge ++ "\nafter_gap\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const query = try searchAgentQueryEphemeral(alloc, &store, descriptor.handle, "MATCH_LINE", 4096);
    defer alloc.free(query);
    try std.testing.expect(std.mem.find(u8, query, "\n2 MATCH_LINE\n---\n4 after_gap\n") != null);
    try std.testing.expect(std.mem.find(u8, query, "\n---\n2 MATCH_LINE") == null);

    // Budget too tight to fit separator + next line must not leave a trailing "---\n".
    const tight = try searchAgentQueryEphemeral(alloc, &store, descriptor.handle, "MATCH_LINE", 17);
    defer alloc.free(tight);
    try std.testing.expect(std.mem.find(u8, tight, "2 MATCH_LINE\n</command_output_query>") != null);
}

test "agent command replay streams oversized sensitive and non-secret lines across callback boundaries" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const cases = [_]struct { delimiter: ?[]const u8, needle: []const u8 }{
        .{ .delimiter = "=", .needle = "secret-after-boundary" },
        .{ .delimiter = "=\"", .needle = "secret-after-boundary" },
        .{ .delimiter = "='", .needle = "secret-after-boundary" },
        .{ .delimiter = null, .needle = "NONSECRET-LATE-SENTINEL" },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(temp_path);
        var store = EphemeralStore.initForTesting(alloc, temp_path);
        defer store.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const capture = try Capture.createEphemeral(arena, 0, &store);
        if (case.delimiter) |delimiter| {
            const key =
                "MY_VERY_LONG_TOKEN_KEY_THAT_CONTINUES_BEYOND_THE_RETAINED_" ++
                "SIXTY_FOUR_BYTE_SUFFIX";
            const prefix = try arena.alloc(u8, max_agent_line_bytes - key.len - delimiter.len);
            @memset(prefix, 'x');
            try capture.appendAcceptedRequired(arena, .stdout, prefix);
            try capture.appendAcceptedRequired(arena, .stdout, key);
            try capture.appendAcceptedRequired(arena, .stdout, delimiter);
            try capture.appendAcceptedRequired(arena, .stdout, "secret-after-boundary\nafter line\n");
        } else {
            const chunk = try arena.alloc(u8, max_agent_line_bytes / 2);
            @memset(chunk, 'x');
            try capture.appendAcceptedRequired(arena, .stdout, "https://example.com ");
            try capture.appendAcceptedRequired(arena, .stdout, chunk);
            try capture.appendAcceptedRequired(arena, .stdout, chunk);
            try capture.appendAcceptedRequired(arena, .stdout, "NONSECRET-LATE-SENTINEL\n");
        }
        const descriptor = (try capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer capture.releaseRetained(arena);

        const query = try searchAgentQueryEphemeral(
            alloc,
            &store,
            descriptor.handle,
            case.needle,
            4096,
        );
        defer alloc.free(query);
        try std.testing.expect(std.mem.find(u8, query, case.needle) != null);
        try std.testing.expect(std.mem.find(u8, query, "output line omitted") == null);
        try std.testing.expect(std.mem.find(u8, query, "(no matches)") == null);
        try std.testing.expect(std.mem.find(u8, query, "[/stdout]") == null);
        try std.testing.expect(std.mem.find(u8, query, "\\x0a") == null);
    }
}

test "saved command replay pages and searches beyond eight mebibytes with bounded memory" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const capture = try Capture.create(arena, 1024, &capability);
    var chunk = [_]u8{'x'} ** 8192;
    chunk[chunk.len - 1] = '\n';
    for (0..1025) |_| try capture.appendAcceptedRequired(arena, .stdout, &chunk);
    try capture.appendAcceptedRequired(arena, .stderr, "TAIL-SENTINEL-9MIB\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const page = try readAgentPageManaged(
        alloc,
        &capability,
        descriptor.handle,
        4 * 1024 * 1024,
        4096,
    );
    defer alloc.free(page);
    try std.testing.expect(page.len < 5000);
    try std.testing.expect(std.mem.findScalar(u8, page, 'x') != null);

    const query = try searchAgentQueryManaged(
        alloc,
        &capability,
        descriptor.handle,
        "TAIL-SENTINEL-9MIB",
        64 * 1024,
    );
    defer alloc.free(query);
    try std.testing.expect(std.mem.find(u8, query, "TAIL-SENTINEL-9MIB") != null);
}

test "command replay reader rejects descriptor and frame corruption" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var malformed = try capability.createExclusiveFile(
        alloc,
        .command_artifacts,
        "reirin-command-replay-malformed.bin",
    );
    defer malformed.deinit();
    try malformed.writeAll("not-a-replay");
    try malformed.sync();

    try std.testing.expectError(
        error.InvalidReplayHeader,
        Reader.open(alloc, &capability, .{
            .handle = "reirin-command-replay-malformed.bin",
            .framed_bytes = "not-a-replay".len,
        }),
    );
    try std.testing.expectError(
        error.ReplaySizeMismatch,
        Reader.open(alloc, &capability, .{
            .handle = "reirin-command-replay-malformed.bin",
            .framed_bytes = 1,
        }),
    );

    const empty_handle = "reirin-command-replay-empty-frame.bin";
    var empty_replay = [_]u8{0} ** (replay_magic.len + frame_header_bytes);
    @memcpy(empty_replay[0..replay_magic.len], replay_magic);
    var empty_file = try capability.createExclusiveFile(
        alloc,
        .command_artifacts,
        empty_handle,
    );
    defer empty_file.deinit();
    try empty_file.writeAll(&empty_replay);
    try empty_file.sync();
    const empty_descriptor: types.CommandOutputReplayDescriptor = .{
        .handle = empty_handle,
        .framed_bytes = empty_replay.len,
    };

    var frame_reader = try Reader.open(alloc, &capability, empty_descriptor);
    defer frame_reader.deinit();
    try std.testing.expectError(error.EmptyReplayFrame, frame_reader.next(alloc));

    var byte_reader = try Reader.open(alloc, &capability, empty_descriptor);
    defer byte_reader.deinit();
    try std.testing.expectError(error.EmptyReplayFrame, byte_reader.nextByte());

    try std.testing.expectError(
        error.EmptyReplayFrame,
        Capture.canonicalizeFramedBytes(
            alloc,
            &empty_replay,
            max_frame_payload_bytes,
        ),
    );
}

test "failed ephemeral replay reader construction leaves its backing reusable" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();

    var spool = try store.createSpoolWithStem(alloc, "reirin-command-replay-invalid-header");
    defer {
        spool.file.deinit();
        store.delete(spool.handle);
        alloc.free(spool.handle);
    }
    try spool.file.writeAll("not-a-replay");
    try spool.file.sync();

    try std.testing.expectError(
        error.InvalidReplayHeader,
        Reader.openEphemeralHandle(alloc, &store, spool.handle),
    );
    try std.testing.expectError(
        error.InvalidReplayHeader,
        Reader.openEphemeralHandle(alloc, &store, spool.handle),
    );
}

test "command replay cleanup removes tentative and retained spools exactly once" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var capture_arena = std.heap.ArenaAllocator.init(alloc);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const capture = try Capture.create(capture_alloc, 1, &capability);
    capture.appendAccepted(capture_alloc, .stdout, "spilled");
    capture.seal(capture_alloc);
    var before = try capability.iterate(alloc, .command_artifacts);
    defer before.deinit();
    try std.testing.expectEqual(@as(usize, 1), before.names.len);

    capture.abort(capture_alloc);
    capture.abort(capture_alloc);
    var after = try capability.iterate(alloc, .command_artifacts);
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 0), after.names.len);

    const retained_capture = try Capture.create(capture_alloc, 1, &capability);
    retained_capture.appendAccepted(capture_alloc, .stdout, "retained");
    const retained_replay = retained_capture.retain(capture_alloc) orelse
        return error.TestExpectedReplay;
    const retained_descriptor = switch (retained_replay) {
        .available => |descriptor| descriptor,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expect(hasContentDigest(retained_descriptor.handle));
    var retained = try capability.iterate(alloc, .command_artifacts);
    defer retained.deinit();
    try std.testing.expectEqual(@as(usize, 1), retained.names.len);

    retained_capture.discard(capture_alloc);
    retained_capture.discard(capture_alloc);
    var discarded = try capability.iterate(alloc, .command_artifacts);
    defer discarded.deinit();
    try std.testing.expectEqual(@as(usize, 0), discarded.names.len);
}

test "command replay uses compact cmd handles and coalesces streams with real newlines" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, "line1\nline2\n");
    try capture.appendAcceptedRequired(arena, .stderr, "err1\nerr2\n");
    try capture.appendAcceptedRequired(arena, .stdout, "line3\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    try std.testing.expect(std.mem.startsWith(u8, descriptor.handle, "cmd-"));
    try std.testing.expectEqual(@as(usize, 16), descriptor.handle.len);
    try std.testing.expect(isReplayHandle(descriptor.handle));
    try std.testing.expect(isReplayHandle("reirin-command-replay-legacy.bin"));
    try std.testing.expect(!hasContentDigest(descriptor.handle));

    const page = try agentPageEphemeral(alloc, &store, descriptor.handle, 1, 4096);
    defer page.deinit(alloc);
    try std.testing.expectEqualStrings(
        "line1\nline2\n[stderr]\nerr1\nerr2\n[stdout]\nline3\n",
        page.text,
    );

    const found = try agentMatchesEphemeral(alloc, &store, descriptor.handle, "err2", 4096);
    defer found.deinit(alloc);
    try std.testing.expectEqualStrings("3 [stderr] err1\n4 [stderr] err2\n5 line3\n", found.text);
}
