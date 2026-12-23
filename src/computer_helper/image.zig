//! Caller-owned RGB8 image resizing and PNG encoding for desktop captures.

const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const Control = @import("control.zig").Control;

pub const Image = struct {
    /// Tightly packed RGB8 pixels. The caller frees this slice.
    pixels: []u8,
    width: u32,
    height: u32,
};

/// Area-average downsampling without upscaling. Both limits must be positive.
/// The longest edge sets the scale; the other edge rounds down to at least one
/// pixel. The result always fits both limits, including single-pixel-wide images.
/// The caller owns the returned pixels, even when the dimensions do not change.
pub fn resize(
    alloc: Allocator,
    pixels: []const u8,
    width: u32,
    height: u32,
    max_long_edge: u32,
    max_pixels: u32,
) !Image {
    return resizePixels(alloc, pixels, width, height, max_long_edge, max_pixels, false, null);
}

/// Downsample a top-down, already-masked Windows DIB without allocating a
/// full-resolution RGB copy. The desktop dimension bound makes 64-bit weighted
/// sums sufficient, avoiding software 128-bit division for every output pixel.
pub fn resizeBgra(alloc: Allocator, pixels: []const u8, width: u32, height: u32, max_long_edge: u32, max_pixels: u32, control: *const Control) !Image {
    if (width > 32768 or height > 32768) return error.InvalidArgs;
    return resizePixels(alloc, pixels, width, height, max_long_edge, max_pixels, true, control);
}

fn resizePixels(alloc: Allocator, pixels: []const u8, width: u32, height: u32, max_long_edge: u32, max_pixels: u32, comptime bgra: bool, control: ?*const Control) !Image {
    const byte_len = try pixelBytes(width, height);
    const channels = if (bgra) 4 else 3;
    const source_len = if (bgra) try std.math.mul(usize, byte_len / 3, 4) else byte_len;
    if (pixels.len != source_len or max_long_edge == 0 or max_pixels == 0) return error.InvalidArgs;
    if (control) |value| try value.check();

    const long_edge = @max(width, height);
    const short_edge = @min(width, height);
    var low: u32 = 1;
    var high = @min(long_edge, max_long_edge, max_pixels);
    // Searching integer dimensions avoids floating-point boundary errors and
    // handles the minimum one-pixel short edge without exceeding max_pixels.
    while (low < high) {
        const candidate = low + (high - low + 1) / 2;
        const short = @max(1, @as(u64, short_edge) * candidate / long_edge);
        if (@as(u64, candidate) * short <= max_pixels) {
            low = candidate;
        } else {
            high = candidate - 1;
        }
    }
    const out_short: u32 = @intCast(@max(1, @as(u64, short_edge) * low / long_edge));
    const out_width = if (width >= height) low else out_short;
    const out_height = if (width >= height) out_short else low;
    if (out_width == width and out_height == height) {
        if (!bgra) return .{ .pixels = try alloc.dupe(u8, pixels), .width = width, .height = height };
        const result = try alloc.alloc(u8, byte_len);
        errdefer alloc.free(result);
        for (0..height) |y| {
            if (control) |value| try value.check();
            for (0..width) |x| {
                const source = (y * width + x) * 4;
                const destination = (y * width + x) * 3;
                result[destination..][0..3].* = .{ pixels[source + 2], pixels[source + 1], pixels[source] };
            }
        }
        return .{ .pixels = result, .width = width, .height = height };
    }

    const result = try alloc.alloc(u8, @as(usize, out_width) * out_height * 3);
    errdefer alloc.free(result);
    const src_stride = @as(usize, width) * channels;
    const dst_stride = @as(usize, out_width) * 3;
    // Pixel boundaries use an exact integer grid: horizontal units are
    // 1/out_width source pixels, vertical units are 1/out_height. Every
    // destination footprint therefore has the same area, width * height.
    const Sum = if (bgra) u64 else u128;
    const area: Sum = @as(u64, width) * height;
    for (0..out_height) |y| {
        if (control) |value| try value.check();
        const top = @as(u64, @intCast(y)) * height;
        const bottom = top + height;
        const first_y: usize = @intCast(top / out_height);
        const end_y: usize = @intCast((bottom - 1) / out_height + 1);
        for (0..out_width) |x| {
            const left = @as(u64, @intCast(x)) * width;
            const right = left + width;
            const first_x: usize = @intCast(left / out_width);
            const end_x: usize = @intCast((right - 1) / out_width + 1);
            // Wide sums also cover valid buffers with very large dimensions.
            var sums: [3]Sum = @splat(0);
            for (first_y..end_y) |sy| {
                if (control) |value| if (sy % 64 == 0) try value.check();
                const source_top = @as(u64, @intCast(sy)) * out_height;
                const overlap_y = @min(bottom, source_top + out_height) - @max(top, source_top);
                for (first_x..end_x) |sx| {
                    const source_left = @as(u64, @intCast(sx)) * out_width;
                    const overlap_x = @min(right, source_left + out_width) - @max(left, source_left);
                    const weight: Sum = overlap_x * overlap_y;
                    const source = sy * src_stride + sx * channels;
                    inline for (0..3) |channel| sums[channel] += pixels[source + (if (bgra) 2 - channel else channel)] * weight;
                }
            }
            const destination = y * dst_stride + x * 3;
            inline for (0..3) |channel| result[destination + channel] = @intCast((sums[channel] + area / 2) / area);
        }
    }
    return .{ .pixels = result, .width = out_width, .height = out_height };
}

const png_signature = "\x89PNG\r\n\x1a\n";
const Filter = enum(u8) { none = 0, sub = 1, up = 2 };

/// Encode tightly packed RGB8 pixels as a non-interlaced PNG. Each row chooses
/// None, Sub, or Up by the sum of absolute signed residuals. The caller frees
/// the returned bytes. Input dimensions and the RGB buffer must agree exactly.
pub fn encodePng(alloc: Allocator, pixels: []const u8, width: u32, height: u32) ![]u8 {
    const byte_len = try pixelBytes(width, height);
    if (pixels.len != byte_len or width > std.math.maxInt(u31) or height > std.math.maxInt(u31)) return error.InvalidArgs;
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, @max(1024, byte_len / 16));
    defer out.deinit();
    try out.writer.writeAll(png_signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8..].* = .{ 8, 2, 0, 0, 0 }; // RGB8, deflate, standard filters, no interlace
    try writeChunk(&out.writer, "IHDR", &ihdr);

    // Compress directly into the PNG allocation, then backfill IDAT's length.
    // This avoids retaining and copying a second compressed image buffer.
    const idat_start = out.written().len;
    try out.writer.writeAll("\x00\x00\x00\x00IDAT");
    {
        // std flate has about 224 KiB of state; do not put it on the stack.
        const Compression = struct {
            compressor: flate.Compress,
            window: [flate.max_window_len]u8,
        };
        const state = try alloc.create(Compression);
        defer alloc.destroy(state);
        state.compressor = try flate.Compress.init(&out.writer, &state.window, .zlib, .default);
        const stride = @as(usize, width) * 3;
        const filtered = try alloc.alloc(u8, stride);
        defer alloc.free(filtered);
        for (0..height) |y| {
            const row = pixels[y * stride ..][0..stride];
            const previous: ?[]const u8 = if (y == 0) null else pixels[(y - 1) * stride ..][0..stride];
            const filter = chooseFilter(row, previous);
            try state.compressor.writer.writeByte(@intFromEnum(filter));
            if (filter == .none) {
                try state.compressor.writer.writeAll(row);
            } else {
                for (row, 0..) |value, x| {
                    const predictor = switch (filter) {
                        .none => unreachable,
                        .sub => if (x < 3) 0 else row[x - 3],
                        .up => if (previous) |above| above[x] else 0,
                    };
                    filtered[x] = value -% predictor;
                }
                try state.compressor.writer.writeAll(filtered);
            }
        }
        try state.compressor.finish();
    }
    const idat_len = out.written().len - idat_start - 8;
    if (idat_len > std.math.maxInt(u31)) return error.InvalidArgs;
    std.mem.writeInt(u32, out.written()[idat_start..][0..4], @intCast(idat_len), .big);
    const crc = std.hash.Crc32.hash(out.written()[idat_start + 4 ..]);
    try out.writer.writeInt(u32, crc, .big);
    try writeChunk(&out.writer, "IEND", "");
    return out.toOwnedSlice();
}

fn pixelBytes(width: u32, height: u32) error{InvalidArgs}!usize {
    if (width == 0 or height == 0) return error.InvalidArgs;
    const count = std.math.mul(usize, width, height) catch return error.InvalidArgs;
    return std.math.mul(usize, count, 3) catch return error.InvalidArgs;
}

fn chooseFilter(row: []const u8, previous: ?[]const u8) Filter {
    var scores: [3]u64 = @splat(0);
    for (row, 0..) |value, x| {
        scores[0] += residualMagnitude(value);
        scores[1] += residualMagnitude(value -% (if (x < 3) 0 else row[x - 3]));
        scores[2] += residualMagnitude(value -% (if (previous) |above| above[x] else 0));
    }
    var best: usize = 0;
    for (1..scores.len) |index| {
        if (scores[index] < scores[best]) best = index;
    }
    return @enumFromInt(best);
}

fn residualMagnitude(value: u8) u16 {
    return if (value < 128) value else 256 - @as(u16, value);
}

fn writeChunk(writer: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    try writer.writeInt(u32, @intCast(data.len), .big);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try writer.writeInt(u32, crc.final(), .big);
}

const DecodedPngForTest = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    fn deinit(self: DecodedPngForTest, alloc: Allocator) void {
        alloc.free(self.pixels);
    }
};

/// Independent test decoder: CRC-check every chunk, inflate the zlib stream,
/// reverse each row filter, and consume EOF to validate the zlib trailer.
fn decodePngForTest(alloc: Allocator, png: []const u8) !DecodedPngForTest {
    if (!std.mem.startsWith(u8, png, png_signature)) return error.BadSignature;
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(alloc);
    var width: u32 = 0;
    var height: u32 = 0;
    var offset: usize = png_signature.len;
    var chunks: usize = 0;
    var ended = false;
    while (offset < png.len) {
        if (png.len - offset < 12 or ended) return error.BadChunk;
        const len: usize = std.mem.readInt(u32, png[offset..][0..4], .big);
        if (len > png.len - offset - 12) return error.BadChunk;
        const kind = png[offset + 4 ..][0..4];
        const data = png[offset + 8 ..][0..len];
        const expected_crc = std.mem.readInt(u32, png[offset + 8 + len ..][0..4], .big);
        if (std.hash.Crc32.hash(png[offset + 4 ..][0 .. len + 4]) != expected_crc) return error.BadCrc;
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (chunks != 0 or len != 13) return error.BadChunk;
            width = std.mem.readInt(u32, data[0..4], .big);
            height = std.mem.readInt(u32, data[4..8], .big);
            try std.testing.expectEqualSlices(u8, &.{ 8, 2, 0, 0, 0 }, data[8..13]);
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            if (chunks == 0 or width == 0 or height == 0) return error.BadChunk;
            try compressed.appendSlice(alloc, data);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            if (len != 0 or compressed.items.len == 0) return error.BadChunk;
            ended = true;
        } else {
            return error.BadChunk;
        }
        chunks += 1;
        offset += len + 12;
    }
    if (!ended) return error.MissingIend;
    const pixels = try alloc.alloc(u8, try pixelBytes(width, height));
    errdefer alloc.free(pixels);
    const stride = @as(usize, width) * 3;
    const row = try alloc.alloc(u8, stride + 1);
    defer alloc.free(row);
    var source: std.Io.Reader = .fixed(compressed.items);
    var window: [flate.max_window_len]u8 = undefined;
    var inflate: flate.Decompress = .init(&source, .zlib, &window);
    var adler: std.hash.Adler32 = .{};
    for (0..height) |y| {
        try inflate.reader.readSliceAll(row);
        adler.update(row);
        for (row[1..], 0..) |value, x| {
            const destination = y * stride + x;
            const predictor: u8 = switch (row[0]) {
                0 => 0,
                1 => if (x < 3) 0 else pixels[destination - 3],
                2 => if (y == 0) 0 else pixels[destination - stride],
                else => return error.BadFilter,
            };
            pixels[destination] = value +% predictor;
        }
    }
    var probe: [1]u8 = undefined;
    if (try inflate.reader.readSliceShort(&probe) != 0) return error.ExtraPixels;
    if (adler.adler != inflate.container_metadata.zlib.adler) return error.BadAdler;
    return .{ .width = width, .height = height, .pixels = pixels };
}

test "computer image PNG round-trips RGB8 with None Sub and Up filters" {
    const alloc = std.testing.allocator;
    const pixels = [_]u8{
        1,   0,   0,   0,   1,   0,   0,   0,   1,   0,   0,   0,
        200, 100, 250, 200, 100, 250, 200, 100, 250, 200, 100, 250,
        200, 100, 250, 200, 100, 250, 200, 100, 250, 200, 100, 250,
        1,   0,   0,   0,   1,   0,   0,   0,   1,   0,   0,   0,
        255, 0,   128, 1,   254, 127, 64,  190, 32,  0,   255, 2,
    };
    const png = try encodePng(alloc, &pixels, 4, 5);
    defer alloc.free(png);
    const decoded = try decodePngForTest(alloc, png);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 4), decoded.width);
    try std.testing.expectEqual(@as(u32, 5), decoded.height);
    try std.testing.expectEqualSlices(u8, &pixels, decoded.pixels);
}

test "computer image PNG round-trips beyond the flate history window" {
    const alloc = std.testing.allocator;
    const pixels = try alloc.alloc(u8, 257 * 97 * 3);
    defer alloc.free(pixels);
    var state: u32 = 0x12345678;
    for (pixels) |*value| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        value.* = @truncate(state);
    }
    const png = try encodePng(alloc, pixels, 257, 97);
    defer alloc.free(png);
    const decoded = try decodePngForTest(alloc, png);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 257), decoded.width);
    try std.testing.expectEqual(@as(u32, 97), decoded.height);
    try std.testing.expectEqualSlices(u8, pixels, decoded.pixels);
}

test "computer image resize honors aspect and both dimension limits" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { width: u32, height: u32, edge: u32, pixels: u32, out_width: u32, out_height: u32 }{
        .{ .width = 400, .height = 200, .edge = 160, .pixels = 32000, .out_width = 160, .out_height = 80 },
        .{ .width = 400, .height = 200, .edge = 1000, .pixels = 3200, .out_width = 80, .out_height = 40 },
        .{ .width = 400, .height = 200, .edge = 160, .pixels = 3200, .out_width = 80, .out_height = 40 },
        .{ .width = 200, .height = 400, .edge = 160, .pixels = 3200, .out_width = 40, .out_height = 80 },
        .{ .width = 100, .height = 1, .edge = 100, .pixels = 7, .out_width = 7, .out_height = 1 },
        .{ .width = 1, .height = 100, .edge = 100, .pixels = 7, .out_width = 1, .out_height = 7 },
        .{ .width = 7, .height = 5, .edge = 6, .pixels = 20, .out_width = 5, .out_height = 3 },
        .{ .width = 3, .height = 2, .edge = 1, .pixels = 1, .out_width = 1, .out_height = 1 },
        .{ .width = 2, .height = 3, .edge = 100, .pixels = 100, .out_width = 2, .out_height = 3 },
    };
    for (cases) |case| {
        const pixels = try alloc.alloc(u8, @as(usize, case.width) * case.height * 3);
        defer alloc.free(pixels);
        @memset(pixels, 91);
        const image = try resize(alloc, pixels, case.width, case.height, case.edge, case.pixels);
        defer alloc.free(image.pixels);
        try std.testing.expectEqual(case.out_width, image.width);
        try std.testing.expectEqual(case.out_height, image.height);
        try std.testing.expectEqual(@as(usize, image.width) * image.height * 3, image.pixels.len);
        try std.testing.expect(@max(image.width, image.height) <= case.edge);
        try std.testing.expect(@as(u64, image.width) * image.height <= case.pixels);
        for (image.pixels) |value| try std.testing.expectEqual(@as(u8, 91), value);
        try std.testing.expect(image.pixels.ptr != pixels.ptr);
    }
}

test "computer image resize averages RGB channels and rounds half up" {
    const alloc = std.testing.allocator;
    const pixels = [_]u8{
        0,   10, 100, 100, 20, 200,
        200, 30, 0,   255, 40, 255,
    };
    const image = try resize(alloc, &pixels, 2, 2, 1, 1);
    defer alloc.free(image.pixels);
    try std.testing.expectEqualSlices(u8, &.{ 139, 25, 139 }, image.pixels);
    const half = try resize(alloc, &.{ 0, 0, 0, 1, 1, 1 }, 2, 1, 1, 1);
    defer alloc.free(half.pixels);
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 1 }, half.pixels);
}

test "computer image resize accounts for fractional pixel coverage on both axes" {
    const alloc = std.testing.allocator;
    const pixels = [_]u8{
        0,   10,  255, 30,  40,  225, 90,  100, 165,
        60,  70,  195, 90,  100, 165, 150, 160, 105,
        180, 190, 75,  210, 220, 45,  240, 250, 15,
    };
    const image = try resize(alloc, &pixels, 3, 3, 2, 4);
    defer alloc.free(image.pixels);
    // Each output footprint is 1.5 x 1.5 source pixels: weights are
    // 4/9, 2/9, 2/9, and 1/9, rather than equal samples or nearest-neighbor.
    try std.testing.expectEqual(@as(u32, 2), image.width);
    try std.testing.expectEqual(@as(u32, 2), image.height);
    try std.testing.expectEqualSlices(u8, &.{ 30, 40, 225, 90, 100, 165, 150, 160, 105, 197, 207, 58 }, image.pixels);
}

test "computer image APIs reject invalid dimensions buffers and limits" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidArgs, encodePng(alloc, "", 0, 1));
    try std.testing.expectError(error.InvalidArgs, encodePng(alloc, "", 1, 0));
    try std.testing.expectError(error.InvalidArgs, encodePng(alloc, &.{ 1, 2 }, 1, 1));
    try std.testing.expectError(error.InvalidArgs, encodePng(alloc, &.{ 1, 2, 3, 4 }, 1, 1));
    try std.testing.expectError(error.InvalidArgs, encodePng(alloc, "", std.math.maxInt(u32), std.math.maxInt(u32)));
    try std.testing.expectError(error.InvalidArgs, resize(alloc, "", 0, 1, 1, 1));
    try std.testing.expectError(error.InvalidArgs, resize(alloc, "", 1, 0, 1, 1));
    try std.testing.expectError(error.InvalidArgs, resize(alloc, "", 1, 1, 1, 1));
    try std.testing.expectError(error.InvalidArgs, resize(alloc, &.{ 1, 2, 3 }, 1, 1, 0, 1));
    try std.testing.expectError(error.InvalidArgs, resize(alloc, &.{ 1, 2, 3 }, 1, 1, 1, 0));
}

test "computer BGRA resize preserves RGB area averages and output limits" {
    const alloc = std.testing.allocator;
    var cancel: std.atomic.Value(bool) = .init(false);
    const control: Control = .{ .io = std.testing.io, .cancel = &cancel, .deadline = .fromNanoseconds(std.math.maxInt(i96)) };
    const rgb = [_]u8{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 17, 39, 99, 0, 0, 0, 255, 255, 255 };
    const bgra = [_]u8{ 0, 0, 255, 0, 0, 255, 0, 255, 255, 0, 0, 0, 99, 39, 17, 255, 0, 0, 0, 0, 255, 255, 255, 255 };
    for ([_]u32{ 1, 2, 3, 100 }) |edge| {
        const expected = try resize(alloc, &rgb, 3, 2, edge, 6);
        defer alloc.free(expected.pixels);
        const actual = try resizeBgra(alloc, &bgra, 3, 2, edge, 6, &control);
        defer alloc.free(actual.pixels);
        try std.testing.expectEqual(expected.width, actual.width);
        try std.testing.expectEqual(expected.height, actual.height);
        try std.testing.expectEqualSlices(u8, expected.pixels, actual.pixels);
    }
    cancel.store(true, .release);
    try std.testing.expectError(error.Cancelled, resizeBgra(alloc, &bgra, 3, 2, 2, 6, &control));
    cancel.store(false, .release);
    var expired = control;
    expired.deadline = .{ .nanoseconds = 0 };
    try std.testing.expectError(error.Timeout, resizeBgra(alloc, &bgra, 3, 2, 2, 6, &expired));
    try std.testing.expectError(error.InvalidArgs, resizeBgra(alloc, &bgra, 32769, 1, 2, 6, &control));
}
