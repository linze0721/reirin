//! Advisory discovery facts for the selected event log. Detail and resume
//! still use the canonical conversation; a missing or stale sidecar is a miss.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const display = @import("session_display_metadata.zig");
const event_mod = @import("session_event.zig");
const tree = @import("session_tree.zig");

const Allocator = std.mem.Allocator;
pub const file_name = "discovery.json";
const schema_version = 1;
const max_bytes = 4096;

const LogStamp = struct {
    revision: ?u64,
    inode: std.Io.File.INode,
    size: u64,
    mtime_ns: i96,

    fn fromStat(stat: std.Io.File.Stat, revision: ?u64) LogStamp {
        // chmod does not change the projected content. Do not bind to
        // permissions or ctime: a log need not be readable to list it.
        return .{ .revision = revision, .inode = stat.inode, .size = stat.size, .mtime_ns = stat.mtime.nanoseconds };
    }
};

pub const Projection = struct {
    schema_version: u8,
    log: LogStamp,
    last_seq: u64,
    history_len: usize,
    has_checkpoint: bool,
    preview: ?[]const u8,
};

const Preview = struct {
    buf: [display.max_preview_bytes]u8 = undefined,
    len: u8 = 0,

    fn get(self: *const Preview) ?[]const u8 {
        return if (self.len == 0) null else self.buf[0..self.len];
    }
};

pub const Progress = struct {
    history_len: usize = 0,
    has_checkpoint: bool = false,
    preview: Preview = .{},
    pending_preview: Preview = .{},

    pub fn observe(self: *Progress, event: event_mod.ConversationEvent) void {
        switch (event) {
            .user => |user| {
                self.discardOpenTurn();
                if (self.preview.len != 0) return;
                self.pending_preview.len = @intCast(display.previewFromUser(&self.pending_preview.buf, .{
                    .text = @constCast(user.text),
                    .images = @constCast(user.images),
                }));
            },
            .turn_completed, .interrupted => {
                self.history_len += 1;
                if (self.pending_preview.get()) |preview| {
                    @memcpy(self.preview.buf[0..preview.len], preview);
                    self.preview.len = self.pending_preview.len;
                }
                self.discardOpenTurn();
            },
            .context_checkpoint => self.has_checkpoint = true,
            else => {},
        }
    }

    pub fn discardOpenTurn(self: *Progress) void {
        self.pending_preview.len = 0;
    }

    pub fn previewText(self: *const Progress) ?[]const u8 {
        return self.preview.get();
    }

    pub fn save(self: *const Progress, alloc: Allocator, dir: *io_mod.VerifiedDir, events: std.Io.File, revision: ?u64, committed_bytes: u64, last_seq: u64) !void {
        const stat = try events.stat(io_mod.getIo());
        if (stat.kind != .file or stat.nlink != 1 or stat.size != committed_bytes) return;
        const value = Projection{
            .schema_version = schema_version,
            .log = .fromStat(stat, revision),
            .last_seq = last_seq,
            .history_len = self.history_len,
            .has_checkpoint = self.has_checkpoint,
            .preview = self.previewText(),
        };
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        try std.json.Stringify.value(value, .{}, &out.writer);
        try io_mod.durableReplaceVerified(alloc, dir, file_name, out.written());
    }
};

/// Caller owns the parsed projection. Freshness is checked with lstat, not an
/// open of either the standalone event log or the selected tree generation.
pub fn load(alloc: Allocator, dir: *io_mod.VerifiedDir) !?std.json.Parsed(Projection) {
    return loadChecked(alloc, dir) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
}

fn loadChecked(alloc: Allocator, dir: *io_mod.VerifiedDir) !?std.json.Parsed(Projection) {
    var file = try io_mod.openExistingRegularFile(dir.dir, file_name, .read_only);
    defer file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &file, max_bytes);
    defer mem_utils.free(alloc, bytes);
    var parsed = try std.json.parseFromSlice(Projection, alloc, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    const value = parsed.value;
    if (value.schema_version != schema_version or value.history_len > value.last_seq) return error.InvalidDiscoveryProjection;
    if (value.preview) |preview| {
        if (preview.len == 0 or preview.len > display.max_preview_bytes or !std.unicode.utf8ValidateSlice(preview)) return error.InvalidDiscoveryProjection;
    }
    const revision = try tree.revision(dir);
    if (revision != value.log.revision) return error.StaleDiscoveryProjection;
    var name_buf: [64]u8 = undefined;
    const name = try tree.events_name(&name_buf, revision);
    const stat = try dir.dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.nlink != 1 or !std.meta.eql(value.log, LogStamp.fromStat(stat, revision))) return error.StaleDiscoveryProjection;
    return parsed;
}
