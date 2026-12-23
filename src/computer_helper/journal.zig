//! Durable input state, shared by every platform backend. Native input codes are
//! unsigned 16-bit values; button codes are unsigned 8-bit values. Record a press
//! before sending it, and record a release only after the OS accepts it.
const std = @import("std");
const test_tier = @import("test_tier");

pub const SavedMapping = struct { keycode: u8, width: u8, symbols: [255]u32 = [_]u32{0} ** 255 };
pub const Record = enum(u8) { key_down = 1, key_up = 2, button_down = 3, button_up = 4, mapping_saved = 5, mapping_restored = 6, unicode_down = 7, unicode_up = 8 };
pub const InputState = struct {
    keys: [65536]bool = [_]bool{false} ** 65536,
    buttons: [256]bool = [_]bool{false} ** 256,
    mapping: ?SavedMapping = null,
    unicode: ?u16 = null,

    fn apply(self: *InputState, kind: Record, code: u16) !void {
        switch (kind) {
            .key_down => self.keys[code] = true,
            .key_up => self.keys[code] = false,
            .button_down => self.buttons[std.math.cast(u8, code) orelse return error.InvalidJournal] = true,
            .button_up => self.buttons[std.math.cast(u8, code) orelse return error.InvalidJournal] = false,
            .mapping_restored => self.mapping = null,
            .mapping_saved => return error.InvalidJournal,
            .unicode_down => self.unicode = code,
            .unicode_up => {
                if (self.unicode == code) self.unicode = null;
            },
        }
    }

    pub fn idle(self: *const InputState) bool {
        for (self.keys) |pressed| if (pressed) return false;
        for (self.buttons) |pressed| if (pressed) return false;
        return self.mapping == null and self.unicode == null;
    }
};

pub const Journal = struct {
    io: std.Io,
    file: ?std.Io.File = null,
    offset: u64 = 0,
    state: InputState = .{},

    /// Opens and replays a journal, ignoring only a torn final append. The caller
    /// must release replayed state before accepting new input.
    pub fn open(io: std.Io, path: []const u8) !Journal {
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
        const permissions: std.Io.File.Permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600);
        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false, .permissions = permissions });
        errdefer file.close(io);
        const size = (try file.stat(io)).size;
        var self: Journal = .{ .io = io, .file = file };
        var offset: u64 = 0;
        var header: [4]u8 = undefined;
        var body: [255 * 4]u8 = undefined;
        while (size - offset >= header.len) {
            if (try file.readPositionalAll(io, &header, offset) != header.len) return error.InvalidJournal;
            const kind = std.enums.fromInt(Record, header[0]) orelse return error.InvalidJournal;
            // Byte 3 used to be reserved; old Linux journals remain readable.
            const code = @as(u16, header[1]) | (@as(u16, header[3]) << 8);
            const width = header[2];
            const body_length: usize = if (kind == .mapping_saved) @as(usize, width) * 4 else 0;
            const length = header.len + body_length;
            if (length > size - offset) break;
            if (kind == .mapping_saved) {
                if (width == 0 or code > 255) return error.InvalidJournal;
                if (try file.readPositionalAll(io, body[0..body_length], offset + header.len) != body_length) return error.InvalidJournal;
                var mapping: SavedMapping = .{ .keycode = @intCast(code), .width = width };
                for (0..width) |i| mapping.symbols[i] = std.mem.readInt(u32, body[i * 4 ..][0..4], .little);
                self.state.mapping = mapping;
            } else try self.state.apply(kind, code);
            offset += length;
        }
        self.offset = offset;
        try file.setLength(io, offset);
        try file.sync(io);
        return self;
    }

    pub fn deinit(self: *Journal) void {
        if (self.file) |file| file.close(self.io);
    }

    fn append(self: *Journal, bytes: []const u8) !void {
        if (self.file) |file| {
            try file.writePositionalAll(self.io, bytes, self.offset);
            try file.sync(self.io);
            self.offset += bytes.len;
        }
    }

    pub fn record(self: *Journal, kind: Record, code: u16) !void {
        if (kind == .mapping_saved or ((kind == .button_down or kind == .button_up) and code > 255)) return error.InvalidJournal;
        if (kind == .unicode_down and self.state.unicode != null) return error.InvalidJournal;
        try self.append(&.{ @intFromEnum(kind), @truncate(code), 0, @intCast(code >> 8) });
        try self.state.apply(kind, code);
    }

    pub fn saveMapping(self: *Journal, mapping: SavedMapping) !void {
        if (self.state.mapping != null or mapping.width == 0) return error.InvalidJournal;
        var bytes = [_]u8{0} ** (4 + 255 * 4);
        bytes[0] = @intFromEnum(Record.mapping_saved);
        bytes[1] = mapping.keycode;
        bytes[2] = mapping.width;
        for (mapping.symbols[0..mapping.width], 0..) |symbol, i| std.mem.writeInt(u32, bytes[4 + i * 4 ..][0..4], symbol, .little);
        try self.append(bytes[0 .. 4 + @as(usize, mapping.width) * 4]);
        self.state.mapping = mapping;
    }

    pub fn clearIfIdle(self: *Journal) !void {
        if (!self.state.idle()) return;
        if (self.file) |file| {
            try file.setLength(self.io, 0);
            try file.sync(self.io);
            self.offset = 0;
        }
    }
};

test "computer helper journal replays native key codes and mapping then clears" {
    try test_tier.requireSlow();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "pressed" });
    defer alloc.free(path);
    {
        var journal = try Journal.open(std.testing.io, path);
        defer journal.deinit();
        try journal.record(.key_down, 37);
        try journal.record(.key_down, 0x8102);
        try journal.record(.key_down, 38);
        try journal.record(.key_up, 38);
        try journal.record(.button_down, 1);
        var mapping: SavedMapping = .{ .keycode = 248, .width = 2 };
        mapping.symbols[0] = 0x010020ac;
        try journal.saveMapping(mapping);
    }
    {
        var replayed = try Journal.open(std.testing.io, path);
        defer replayed.deinit();
        try std.testing.expect(replayed.state.keys[37]);
        try std.testing.expect(replayed.state.keys[0x8102]);
        try std.testing.expect(!replayed.state.keys[38]);
        try std.testing.expect(replayed.state.buttons[1]);
        try std.testing.expectEqual(@as(u32, 0x010020ac), replayed.state.mapping.?.symbols[0]);
        try replayed.clearIfIdle();
        try std.testing.expect(replayed.offset != 0);
        try replayed.record(.key_up, 37);
        try replayed.record(.key_up, 0x8102);
        try replayed.record(.button_up, 1);
        try replayed.record(.mapping_restored, 0);
        try replayed.clearIfIdle();
        try std.testing.expectEqual(@as(u64, 0), replayed.offset);
    }
    var cleared = try Journal.open(std.testing.io, path);
    defer cleared.deinit();
    try std.testing.expect(cleared.state.idle());
}

test "computer helper journal ignores a torn uncommitted record" {
    try test_tier.requireSlow();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "pressed" });
    defer alloc.free(path);
    {
        const file = try tmp.dir.createFile(std.testing.io, "pressed", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, &.{ 1, 37, 0, 0, 5, 248, 4, 0, 0 });
    }
    var replayed = try Journal.open(std.testing.io, path);
    defer replayed.deinit();
    try std.testing.expect(replayed.state.keys[37]);
    try std.testing.expect(replayed.state.mapping == null);
    try std.testing.expectEqual(@as(u64, 4), replayed.offset);
}

test "computer helper journal preserves pending Unicode until release" {
    var journal: Journal = .{ .io = std.testing.io };
    try journal.record(.unicode_down, 0xd83d);
    try std.testing.expect(!journal.state.idle());
    try std.testing.expectError(error.InvalidJournal, journal.record(.unicode_down, 0xde00));
    try journal.record(.unicode_up, 0xde00);
    try std.testing.expectEqual(@as(?u16, 0xd83d), journal.state.unicode);
    try journal.record(.unicode_up, 0xd83d);
    try std.testing.expect(journal.state.idle());
}

test "computer helper journal rejects invalid native records without changing held input" {
    var journal: Journal = .{ .io = std.testing.io };
    try journal.record(.key_down, std.math.maxInt(u16));
    try journal.record(.button_down, std.math.maxInt(u8));
    for ([_]Record{ .button_down, .button_up }) |kind| {
        try std.testing.expectError(error.InvalidJournal, journal.record(kind, 256));
        try std.testing.expectError(error.InvalidJournal, journal.record(kind, std.math.maxInt(u16)));
    }
    try std.testing.expectError(error.InvalidJournal, journal.record(.mapping_saved, 1));
    try std.testing.expectError(error.InvalidJournal, journal.saveMapping(.{ .keycode = 1, .width = 0 }));
    try std.testing.expect(journal.state.keys[std.math.maxInt(u16)]);
    try std.testing.expect(journal.state.buttons[std.math.maxInt(u8)]);
    try std.testing.expect(journal.state.mapping == null);
    try journal.record(.key_up, std.math.maxInt(u16));
    try journal.record(.button_up, std.math.maxInt(u8));
    try std.testing.expect(journal.state.idle());
}
