//! Lossless in-memory deflate compression for cold transcript payloads
//! (sealed command output blocks and settled tool detail arguments/results).
const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const command_output_content = @import("../../core/tooling/command_output_content.zig");

const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

/// Payloads smaller than this stay uncompressed to avoid deflate overhead.
pub const min_compress_bytes: usize = 512;

/// Sealed command output blocks with fewer total text bytes stay uncompressed.
pub const min_command_block_compress_bytes: usize = 2048;

pub const BorrowedOrOwned = struct {
    bytes: []const u8,
    owned: bool,

    pub fn deinit(self: BorrowedOrOwned, alloc: Allocator) void {
        if (self.owned) mem_utils.free(alloc, @constCast(self.bytes));
    }
};

pub const CompressedBytes = struct {
    data: []u8,
    raw_len: usize,

    /// Compresses `plain` with raw fastest deflate when `plain.len >= min_compress_bytes`
    /// and the compressed bytes are strictly smaller than `plain.len`.
    pub fn compress(alloc: Allocator, plain: []const u8) !?CompressedBytes {
        return compressWithThreshold(alloc, plain, min_compress_bytes);
    }

    pub fn compressWithThreshold(alloc: Allocator, plain: []const u8, threshold: usize) !?CompressedBytes {
        if (plain.len < threshold) return null;
        var output = try std.Io.Writer.Allocating.initCapacity(alloc, @min(plain.len, 4096));
        defer output.deinit();
        const window = try alloc.alloc(u8, flate.max_window_len);
        defer mem_utils.free(alloc, window);
        var compressor = try flate.Compress.init(&output.writer, window, .raw, .fastest);
        try compressor.writer.writeAll(plain);
        try compressor.finish();
        if (output.written().len >= plain.len) return null;
        return .{
            .data = try output.toOwnedSlice(),
            .raw_len = plain.len,
        };
    }

    pub fn decompress(self: CompressedBytes, alloc: Allocator) ![]u8 {
        const out = try alloc.alloc(u8, self.raw_len);
        errdefer mem_utils.free(alloc, out);
        if (self.raw_len == 0) return out;
        const window = try alloc.alloc(u8, flate.max_window_len);
        defer mem_utils.free(alloc, window);
        var reader = std.Io.Reader.fixed(self.data);
        var decoder: flate.Decompress = .init(&reader, .raw, window);
        try decoder.reader.readSliceAll(out);
        return out;
    }

    pub fn clone(self: CompressedBytes, alloc: Allocator) !CompressedBytes {
        return .{
            .data = try mem_utils.dupe(alloc, self.data),
            .raw_len = self.raw_len,
        };
    }

    pub fn deinit(self: *CompressedBytes, alloc: Allocator) void {
        mem_utils.free(alloc, self.data);
        self.* = undefined;
    }
};

pub const PackedCommandLine = struct {
    stream: command_output_content.Stream,
    text: []u8,
    record_ordinal: usize = 0,
    entry_id: ?u32 = null,
    terminated: bool = false,
    visible: bool = true,
};

const flag_terminated: u8 = 1 << 0;
const flag_visible: u8 = 1 << 1;
const flag_has_entry_id: u8 = 1 << 2;
const line_header_bytes: usize = 1 + 1 + 8 + 4 + 4;

pub const CompressedCommandLines = struct {
    payload: CompressedBytes,
    line_count: usize,
    uncompressed_text_bytes: usize,

    pub fn compress(alloc: Allocator, lines: anytype) !?CompressedCommandLines {
        if (lines.len == 0) return null;
        var text_bytes: usize = 0;
        for (lines) |line| text_bytes +|= line.text.len;
        if (text_bytes < min_command_block_compress_bytes) return null;

        const raw_packed_len = 4 + lines.len * line_header_bytes + text_bytes;
        var buf = try alloc.alloc(u8, raw_packed_len);
        defer mem_utils.free(alloc, buf);

        var offset: usize = 0;
        std.mem.writeInt(u32, buf[offset..][0..4], @intCast(lines.len), .little);
        offset += 4;
        for (lines) |line| {
            buf[offset] = @intFromEnum(line.stream);
            offset += 1;
            var flags: u8 = 0;
            if (line.terminated) flags |= flag_terminated;
            if (line.visible) flags |= flag_visible;
            if (line.entry_id != null) flags |= flag_has_entry_id;
            buf[offset] = flags;
            offset += 1;
            std.mem.writeInt(u64, buf[offset..][0..8], @intCast(line.record_ordinal), .little);
            offset += 8;
            std.mem.writeInt(u32, buf[offset..][0..4], line.entry_id orelse 0, .little);
            offset += 4;
            std.mem.writeInt(u32, buf[offset..][0..4], @intCast(line.text.len), .little);
            offset += 4;
            @memcpy(buf[offset..][0..line.text.len], line.text);
            offset += line.text.len;
        }

        const compressed = try CompressedBytes.compressWithThreshold(alloc, buf[0..offset], min_command_block_compress_bytes) orelse return null;
        return .{
            .payload = compressed,
            .line_count = lines.len,
            .uncompressed_text_bytes = text_bytes,
        };
    }

    pub fn decompress(self: CompressedCommandLines, alloc: Allocator, comptime LineType: type) ![]LineType {
        const raw = try self.payload.decompress(alloc);
        defer mem_utils.free(alloc, raw);
        if (raw.len < 4) return error.InvalidCompressedCommandLines;
        var offset: usize = 0;
        const count = std.mem.readInt(u32, raw[offset..][0..4], .little);
        offset += 4;
        var result = try alloc.alloc(LineType, count);
        var built: usize = 0;
        errdefer {
            for (result[0..built]) |line| mem_utils.free(alloc, line.text);
            mem_utils.free(alloc, result);
        }
        while (built < count) : (built += 1) {
            if (offset + line_header_bytes > raw.len) return error.InvalidCompressedCommandLines;
            const stream: command_output_content.Stream = switch (raw[offset]) {
                0 => .stdout,
                1 => .stderr,
                else => return error.InvalidCompressedCommandLines,
            };
            offset += 1;
            const flags = raw[offset];
            offset += 1;
            const record_ordinal: usize = @intCast(std.mem.readInt(u64, raw[offset..][0..8], .little));
            offset += 8;
            const entry_id_raw = std.mem.readInt(u32, raw[offset..][0..4], .little);
            offset += 4;
            const text_len: usize = std.mem.readInt(u32, raw[offset..][0..4], .little);
            offset += 4;
            if (offset + text_len > raw.len) return error.InvalidCompressedCommandLines;
            const text = try mem_utils.dupe(alloc, raw[offset..][0..text_len]);
            offset += text_len;
            result[built] = .{
                .stream = stream,
                .text = text,
                .record_ordinal = record_ordinal,
                .entry_id = if ((flags & flag_has_entry_id) != 0) entry_id_raw else null,
                .terminated = (flags & flag_terminated) != 0,
                .visible = (flags & flag_visible) != 0,
            };
        }
        return result;
    }

    pub fn retainedBytes(self: CompressedCommandLines) usize {
        return self.payload.data.len;
    }

    pub fn clone(self: CompressedCommandLines, alloc: Allocator) !CompressedCommandLines {
        return .{
            .payload = try self.payload.clone(alloc),
            .line_count = self.line_count,
            .uncompressed_text_bytes = self.uncompressed_text_bytes,
        };
    }

    pub fn deinit(self: *CompressedCommandLines, alloc: Allocator) void {
        self.payload.deinit(alloc);
        self.* = undefined;
    }
};

test "CompressedBytes round-trips large repetitive payloads with strong compression" {
    const alloc = std.testing.allocator;
    const sample = "warning: build step output line with repetitive text\n" ** 120;
    var compressed = (try CompressedBytes.compress(alloc, sample)).?;
    defer compressed.deinit(alloc);
    try std.testing.expect(compressed.data.len < sample.len / 4);
    const restored = try compressed.decompress(alloc);
    defer alloc.free(restored);
    try std.testing.expectEqualStrings(sample, restored);
}

test "CompressedBytes skips tiny payloads below threshold" {
    const alloc = std.testing.allocator;
    try std.testing.expect((try CompressedBytes.compress(alloc, "short text")) == null);
}

test "CompressedCommandLines losslessly preserves every line field and shrinks memory" {
    const alloc = std.testing.allocator;
    var lines: [64]PackedCommandLine = undefined;
    for (&lines, 0..) |*line, index| {
        line.* = .{
            .stream = if (index % 3 == 0) .stderr else .stdout,
            .text = try std.fmt.allocPrint(alloc, "line {d}: repeated log payload for command output verification", .{index}),
            .record_ordinal = index,
            .entry_id = if (index % 2 == 0) @intCast(index + 10) else null,
            .terminated = index != 63,
            .visible = index % 5 != 0,
        };
    }
    defer for (lines) |line| alloc.free(line.text);

    var compressed = (try CompressedCommandLines.compress(alloc, &lines)).?;
    defer compressed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 64), compressed.line_count);
    try std.testing.expect(compressed.retainedBytes() < compressed.uncompressed_text_bytes / 2);

    const decoded = try compressed.decompress(alloc, PackedCommandLine);
    defer {
        for (decoded) |line| alloc.free(line.text);
        alloc.free(decoded);
    }
    try std.testing.expectEqual(lines.len, decoded.len);
    for (lines, decoded) |expected, actual| {
        try std.testing.expectEqual(expected.stream, actual.stream);
        try std.testing.expectEqualStrings(expected.text, actual.text);
        try std.testing.expectEqual(expected.record_ordinal, actual.record_ordinal);
        try std.testing.expectEqual(expected.entry_id, actual.entry_id);
        try std.testing.expectEqual(expected.terminated, actual.terminated);
        try std.testing.expectEqual(expected.visible, actual.visible);
    }
}
