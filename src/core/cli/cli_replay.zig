//! `reirin replay <tape>` implementation.
//!
//! This module keeps tape parsing and virtual-terminal replay isolated from
//! the top-level CLI dispatch.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const output_contracts = @import("../output/output_contracts.zig");
const record_tape = @import("../workspace/record_tape.zig");
const vt_emulator = @import("../terminal/engine.zig");
const test_env = @import("../shared/test_env.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/cli.zig");

const Allocator = std.mem.Allocator;

const Options = struct {
    path: []const u8 = "",
    frames: bool = false,
    json: bool = false,
    golden_path: ?[]const u8 = null,
    frames_dir: ?[]const u8 = null,
};

const Error = error{
    MissingTapePath,
    TooManyArgs,
    UnknownFlag,
    MissingGoldenPath,
    MissingFramesDirPath,
};

fn parseArgs(args: []const [:0]const u8) Error!Options {
    var opts: Options = .{};
    var positional_seen = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--frames")) {
            opts.frames = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            opts.json = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--golden")) {
            i += 1;
            if (i >= args.len) return Error.MissingGoldenPath;
            opts.golden_path = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--frames-dir")) {
            i += 1;
            if (i >= args.len) return Error.MissingFramesDirPath;
            opts.frames_dir = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--")) return Error.UnknownFlag;
        if (positional_seen) return Error.TooManyArgs;
        opts.path = arg;
        positional_seen = true;
    }
    if (!positional_seen) return Error.MissingTapePath;
    return opts;
}

/// The caller resolves the presentation locale; tape data and JSON stay unchanged.
pub fn run(alloc: std.mem.Allocator, args: []const [:0]const u8, locale: i18n.Locale) !u8 {
    var output: ProcessOutput = .{};
    return runWithOutput(alloc, args, &output, locale);
}

fn runWithOutput(alloc: Allocator, args: []const [:0]const u8, output: anytype, locale: i18n.Locale) !u8 {
    const opts = parseArgs(args) catch |err| {
        return replyParseError(alloc, output, err, argsContainJson(args), locale);
    };

    telemetry.log(.info, "render", .{}, "replay_start json={s} frames={s} golden={s} frames_dir={s}", .{
        if (opts.json) "true" else "false",
        if (opts.frames) "true" else "false",
        if (opts.golden_path != null) "true" else "false",
        if (opts.frames_dir != null) "true" else "false",
    });

    const file = std.Io.Dir.cwd().openFile(io_mod.getIo(), opts.path, .{}) catch |err| {
        return replyFormattedError(alloc, output, opts.json, locale, @errorName(err), 512, .replay_cannot_open, .{ opts.path, @errorName(err) }, .replay_open_failed);
    };
    var file_mut = file;
    defer file_mut.close(io_mod.getIo());

    const bytes = io_mod.readFileToEnd(alloc, &file_mut, 64 * 1024 * 1024) catch |err| {
        return replyFormattedError(alloc, output, opts.json, locale, @errorName(err), 256, .replay_read_error, .{@errorName(err)}, .replay_read_failed);
    };
    defer mem_utils.free(alloc, bytes);

    var parser = record_tape.Parser.init(bytes) catch |err| {
        return replyFormattedError(alloc, output, opts.json, locale, @errorName(err), 256, .replay_bad_tape_error, .{@errorName(err)}, .replay_bad_tape);
    };
    telemetry.log(.debug, "render", .{}, "replay_header cols={d} rows={d} version_bytes={d}", .{
        parser.header.cols,
        parser.header.rows,
        parser.header.version.len,
    });

    var summary: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&summary);

    var grid = try vt_emulator.Grid.init(alloc, parser.header.cols, parser.header.rows);
    defer grid.deinit();

    if (opts.json) {
        try summary.writer.print(
            "{{\"cols\":{d},\"rows\":{d},\"epoch_ms\":{d},\"version\":",
            .{ parser.header.cols, parser.header.rows, parser.header.epoch_ms },
        );
        try std.json.Stringify.value(parser.header.version, .{}, &summary.writer);
        try summary.writer.writeAll(",\"frames\":[");
    }

    var frame_count: usize = 0;
    var resize_count: usize = 0;
    var stdout_bytes: usize = 0;
    var first_json_frame = true;
    var elapsed_ms: i64 = 0;
    var markers: std.ArrayList([]const u8) = .empty;
    defer markers.deinit(alloc);
    var ignored_incomplete_tail = false;

    if (opts.frames_dir) |dir| {
        prepareFramesDir(alloc, dir) catch |err| {
            return replyFormattedError(alloc, output, opts.json, locale, @errorName(err), 512, .replay_cannot_prepare_frames_dir_error, .{ dir, @errorName(err) }, .replay_cannot_prepare_frames_dir);
        };
    }

    while (true) {
        const maybe_frame = parser.next() catch |err| switch (err) {
            error.TruncatedFrameHeader, error.TruncatedFramePayload => {
                ignored_incomplete_tail = true;
                break;
            },
        };
        const frame = maybe_frame orelse break;
        frame_count += 1;
        elapsed_ms += frame.delta_ms;

        switch (frame.kind) {
            .stdout => {
                stdout_bytes += frame.payload.len;
                try grid.feed(frame.payload);
            },
            .resize => {
                if (frame.payload.len >= 4) {
                    const cols = std.mem.readInt(u16, frame.payload[0..2], .little);
                    const rows = std.mem.readInt(u16, frame.payload[2..4], .little);
                    try grid.resize(cols, rows);
                    resize_count += 1;
                }
            },
            .marker => try markers.append(alloc, frame.payload),
            .stdin, .sigint => {},
            _ => {},
        }

        if (opts.json) {
            if (!first_json_frame) try summary.writer.writeAll(",");
            first_json_frame = false;
            try summary.writer.print("{{\"delta_ms\":{d},\"kind\":", .{frame.delta_ms});
            try std.json.Stringify.value(frameKindName(frame.kind), .{}, &summary.writer);
            try summary.writer.print(",\"len\":{d}}}", .{frame.payload.len});
        }

        if (opts.frames and frame.kind != .marker) {
            var header_buf: [128]u8 = undefined;
            var header: std.Io.Writer = .fixed(&header_buf);
            try messages.format(&header, if (opts.json) .en else locale, .replay_frame_header, .{ frame_count, frameKindName(frame.kind), frame.delta_ms });
            try output.writeStdout(header.buffered());
            var snapshot: std.ArrayList(u8) = .empty;
            defer snapshot.deinit(alloc);
            try grid.snapshot(&snapshot);
            try output.writeStdout(snapshot.items);
        }

        if (opts.frames_dir) |dir| {
            writeFrameArtifacts(alloc, dir, frame_count, frame, elapsed_ms, grid, markers.items) catch |err| {
                return replyFormattedError(alloc, output, opts.json, locale, @errorName(err), 512, .replay_cannot_write_frame_artifacts_error, .{ dir, @errorName(err) }, .replay_cannot_write_frame_artifacts);
            };
        }
    }
    telemetry.log(.info, "frame_diff", .{}, "replay_complete frames={d} resizes={d} stdout_bytes={d}", .{
        frame_count,
        resize_count,
        stdout_bytes,
    });

    if (opts.json) {
        try summary.writer.print(
            "],\"frame_count\":{d},\"resize_count\":{d},\"stdout_bytes\":{d}}}\n",
            .{ frame_count, resize_count, stdout_bytes },
        );
        try output.writeStdout(summary.written());
    }
    if (ignored_incomplete_tail) {
        try output.writeStderr(messages.text(locale, .replay_ignored_incomplete_tail));
    }

    if (opts.frames_dir) |dir| {
        writeFramesManifest(alloc, dir, parser.header, frame_count, resize_count, stdout_bytes) catch |err| {
            return replyFormattedError(alloc, output, opts.json, locale, @errorName(err), 512, .replay_cannot_write_frames_manifest_error, .{ dir, @errorName(err) }, .replay_cannot_write_frames_manifest);
        };
    }

    var final: std.ArrayList(u8) = .empty;
    defer final.deinit(alloc);
    try grid.snapshot(&final);

    if (opts.golden_path) |out_path| {
        var out_file = std.Io.Dir.cwd().createFile(io_mod.getIo(), out_path, .{ .truncate = true }) catch |err| {
            return replyFormattedError(alloc, output, opts.json, locale, @errorName(err), 256, .replay_cannot_write, .{ out_path, @errorName(err) }, .replay_write_failed);
        };
        defer out_file.close(io_mod.getIo());
        try out_file.writeStreamingAll(io_mod.getIo(), final.items);
        return 0;
    }

    if (!opts.frames and !opts.json) {
        try output.writeStdout(final.items);
    }
    return 0;
}

fn frameKindName(kind: record_tape.Kind) []const u8 {
    return std.enums.tagName(record_tape.Kind, kind) orelse "unknown";
}

fn prepareFramesDir(alloc: Allocator, root: []const u8) !void {
    try io_mod.makeDirRecursive(root);
    const frames_path = try std.fs.path.join(alloc, &.{ root, "frames" });
    defer mem_utils.free(alloc, frames_path);
    try io_mod.makeDirRecursive(frames_path);
}

fn writeFrameArtifacts(
    alloc: Allocator,
    root: []const u8,
    index: usize,
    frame: record_tape.ReplayFrame,
    elapsed_ms: i64,
    grid: vt_emulator.Grid,
    markers: []const []const u8,
) !void {
    var snapshot: std.ArrayList(u8) = .empty;
    defer snapshot.deinit(alloc);
    try grid.snapshot(&snapshot);

    const stem = try std.fmt.allocPrint(alloc, "{d:0>4}", .{index});
    defer mem_utils.free(alloc, stem);
    const json_name = try std.fmt.allocPrint(alloc, "{s}.json", .{stem});
    defer mem_utils.free(alloc, json_name);
    const grid_name = try std.fmt.allocPrint(alloc, "{s}.grid.txt", .{stem});
    defer mem_utils.free(alloc, grid_name);
    const json_path = try std.fs.path.join(alloc, &.{ root, "frames", json_name });
    defer mem_utils.free(alloc, json_path);
    const grid_path = try std.fs.path.join(alloc, &.{ root, "frames", grid_name });
    defer mem_utils.free(alloc, grid_path);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.print(
        "{{\"index\":{d},\"delta_ms\":{d},\"elapsed_ms\":{d},\"kind\":",
        .{ index, frame.delta_ms, elapsed_ms },
    );
    try std.json.Stringify.value(frameKindName(frame.kind), .{}, &out.writer);
    try out.writer.print(
        ",\"payload_len\":{d},\"size\":{{\"cols\":{d},\"rows\":{d}}},\"cursor\":{{\"row\":{d},\"col\":{d},\"visible\":{s}}},\"footer_candidates\":",
        .{
            frame.payload.len,
            grid.cols,
            grid.rows,
            grid.cursor_row,
            grid.cursor_col,
            if (grid.cursor_visible) "true" else "false",
        },
    );
    try writeFooterCandidates(&out.writer, alloc, snapshot.items);
    try out.writer.writeAll(",\"visible_markers\":");
    try writeVisibleMarkers(&out.writer, snapshot.items, markers);
    try out.writer.writeAll("}\n");

    try writeFile(json_path, out.written());
    try writeFile(grid_path, snapshot.items);
}

fn writeFramesManifest(
    alloc: Allocator,
    root: []const u8,
    header: record_tape.ReplayHeader,
    frame_count: usize,
    resize_count: usize,
    stdout_bytes: usize,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.print(
        "{{\"cols\":{d},\"rows\":{d},\"epoch_ms\":{d},\"version\":",
        .{ header.cols, header.rows, header.epoch_ms },
    );
    try std.json.Stringify.value(header.version, .{}, &out.writer);
    try out.writer.print(
        ",\"frame_count\":{d},\"resize_count\":{d},\"stdout_bytes\":{d},\"frames_dir\":\"frames\"}}\n",
        .{ frame_count, resize_count, stdout_bytes },
    );

    const manifest_path = try std.fs.path.join(alloc, &.{ root, "manifest.json" });
    defer mem_utils.free(alloc, manifest_path);
    try writeFile(manifest_path, out.written());
}

fn writeFooterCandidates(writer: anytype, alloc: Allocator, snapshot: []const u8) !void {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);

    var it = std.mem.splitScalar(u8, snapshot, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try lines.append(alloc, line);
    }

    try writer.writeByte('[');
    var first = true;
    for (lines.items, 0..) |line, i| {
        if (!isInputSnapshotRow(line)) continue;
        if (i == 0 or i + 1 >= lines.items.len) continue;
        if (!isDividerSnapshotRow(lines.items[i - 1]) or !isDividerSnapshotRow(lines.items[i + 1])) continue;
        if (!first) try writer.writeByte(',');
        first = false;
        try writer.print(
            "{{\"top_divider\":{d},\"input\":{d},\"bottom_divider\":{d}}}",
            .{ i, i + 1, i + 2 },
        );
    }
    try writer.writeByte(']');
}

fn writeVisibleMarkers(writer: anytype, snapshot: []const u8, markers: []const []const u8) !void {
    try writer.writeByte('[');
    var first = true;
    for (markers) |marker| {
        if (marker.len == 0) continue;
        if (std.mem.find(u8, snapshot, marker) == null) continue;
        if (!first) try writer.writeByte(',');
        first = false;
        try std.json.Stringify.value(marker, .{}, writer);
    }
    try writer.writeByte(']');
}

fn isInputSnapshotRow(line: []const u8) bool {
    const text = trimSnapshotFrame(line);
    return std.mem.startsWith(u8, text, "❯") or
        std.mem.startsWith(u8, text, ">") or
        (std.mem.startsWith(u8, text, "[") and std.mem.find(u8, text, "] ❯") != null) or
        (std.mem.startsWith(u8, text, "[") and std.mem.find(u8, text, "] >") != null);
}

fn isDividerSnapshotRow(line: []const u8) bool {
    const text = trimSnapshotFrame(line);
    return std.mem.find(u8, text, "──") != null or
        std.mem.find(u8, text, "━━") != null or
        std.mem.find(u8, text, "══") != null;
}

fn trimSnapshotFrame(line: []const u8) []const u8 {
    if (line.len >= 2 and line[0] == '|' and line[line.len - 1] == '|') {
        return std.mem.trimEnd(u8, line[1 .. line.len - 1], " ");
    }
    return std.mem.trimEnd(u8, line, " ");
}

fn writeFile(path: []const u8, bytes: []const u8) !void {
    const zio = io_mod.getIo();
    var file = try std.Io.Dir.cwd().createFile(zio, path, .{ .truncate = true });
    defer file.close(zio);
    try file.writeStreamingAll(zio, bytes);
}

fn replyFormattedError(
    alloc: Allocator,
    output: anytype,
    json: bool,
    locale: i18n.Locale,
    code: []const u8,
    comptime buffer_len: usize,
    comptime msg: messages.Msg,
    args: anytype,
    comptime fallback: messages.Msg,
) !u8 {
    var buf: [buffer_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const output_locale = if (json) .en else locale;
    messages.format(&writer, output_locale, msg, args) catch {
        return replyError(alloc, output, json, code, messages.text(output_locale, fallback));
    };
    return replyError(alloc, output, json, code, writer.buffered());
}

fn replyError(
    alloc: Allocator,
    output: anytype,
    json: bool,
    code: []const u8,
    message: []const u8,
) !u8 {
    if (!json) {
        try output.writeStderr(message);
        return 1;
    }
    const rendered = try (output_contracts.CommandFailureSnapshot{
        .kind = "replay",
        .message = std.mem.trimEnd(u8, message, "\r\n"),
        .code = code,
    }).renderJson(alloc);
    defer mem_utils.free(alloc, rendered);
    try output.writeStdout(rendered);
    try output.writeStdout("\n");
    return 1;
}

fn replyParseError(
    alloc: Allocator,
    output: anytype,
    err: Error,
    json: bool,
    locale: i18n.Locale,
) !u8 {
    const output_locale = if (json) .en else locale;
    const msg = switch (err) {
        Error.MissingTapePath => messages.text(output_locale, .replay_missing_tape_path),
        Error.TooManyArgs => messages.text(output_locale, .replay_too_many_args),
        Error.UnknownFlag => messages.text(output_locale, .replay_unknown_flag),
        Error.MissingGoldenPath => messages.text(output_locale, .replay_missing_golden_path),
        Error.MissingFramesDirPath => messages.text(output_locale, .replay_missing_frames_dir_path),
    };
    return replyError(alloc, output, json, @errorName(err), msg);
}

fn argsContainJson(args: []const [:0]const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) return true;
    }
    return false;
}

const ProcessOutput = struct {
    fn writeStdout(_: *@This(), text: []const u8) !void {
        try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
    }

    fn writeStderr(_: *@This(), text: []const u8) !void {
        try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
    }
};

const CaptureOutput = struct {
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,

    fn init(alloc: Allocator) CaptureOutput {
        return .{
            .stdout = .init(alloc),
            .stderr = .init(alloc),
        };
    }

    fn deinit(self: *@This()) void {
        self.stdout.deinit();
        self.stderr.deinit();
    }

    fn writeStdout(self: *@This(), text: []const u8) !void {
        try self.stdout.writer.writeAll(text);
    }

    fn writeStderr(self: *@This(), text: []const u8) !void {
        try self.stderr.writer.writeAll(text);
    }
};

fn buildTape(alloc: Allocator, cols: u16, rows: u16, version: []const u8, frames: []const TestFrame) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    try out.writer.writeAll(record_tape.magic);
    var header: [2 + 2 + 8 + 1]u8 = undefined;
    std.mem.writeInt(u16, header[0..2], cols, .little);
    std.mem.writeInt(u16, header[2..4], rows, .little);
    std.mem.writeInt(i64, header[4..12], 123456789, .little);
    header[12] = @intCast(@min(version.len, @as(usize, 255)));
    try out.writer.writeAll(&header);
    try out.writer.writeAll(version[0..@min(version.len, 255)]);

    for (frames) |frame| {
        var frame_header: [9]u8 = undefined;
        std.mem.writeInt(i32, frame_header[0..4], frame.delta_ms, .little);
        frame_header[4] = @intFromEnum(frame.kind);
        std.mem.writeInt(u32, frame_header[5..9], @intCast(frame.payload.len), .little);
        try out.writer.writeAll(&frame_header);
        try out.writer.writeAll(frame.payload);
    }

    return try out.toOwnedSlice();
}

const TestFrame = struct {
    delta_ms: i32,
    kind: record_tape.Kind,
    payload: []const u8,
};

fn resizePayload(cols: u16, rows: u16) [4]u8 {
    var payload: [4]u8 = undefined;
    std.mem.writeInt(u16, payload[0..2], cols, .little);
    std.mem.writeInt(u16, payload[2..4], rows, .little);
    return payload;
}

fn runCaptured(alloc: Allocator, args: []const [:0]const u8, capture: *CaptureOutput) !u8 {
    return runWithOutput(alloc, args, capture, .en);
}

const testing = std.testing;

/// Absolute path of `name` inside `tmp`, as an argv entry.
fn tmpArg(alloc: Allocator, tmp: *testing.TmpDir, name: []const u8) ![:0]u8 {
    const path = try test_env.dirJoinPath(alloc, tmp.dir, name);
    defer alloc.free(path);
    return alloc.dupeZ(u8, path);
}

fn parseJson(alloc: Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, bytes, " \t\r\n"), .{});
}

fn parseJsonFile(alloc: Allocator, path: []const u8) !std.json.Parsed(std.json.Value) {
    const bytes = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(bytes);
    return parseJson(alloc, bytes);
}

fn parseFrameJson(alloc: Allocator, frames_dir: []const u8, name: []const u8) !std.json.Parsed(std.json.Value) {
    const path = try std.fs.path.join(alloc, &.{ frames_dir, "frames", name });
    defer alloc.free(path);
    return parseJsonFile(alloc, path);
}

fn expectJsonFailure(alloc: Allocator, args: []const [:0]const u8, code: []const u8) !void {
    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    try testing.expectEqual(@as(u8, 1), try runCaptured(alloc, args, &capture));
    try testing.expectEqualStrings("", capture.stderr.written());
    var parsed = try parseJson(alloc, capture.stdout.written());
    defer parsed.deinit();
    try testing.expectEqualStrings("replay", parsed.value.object.get("kind").?.string);
    try testing.expectEqualStrings(code, parsed.value.object.get("code").?.string);
}

test "parseArgs accepts supported flags and rejects malformed operands" {
    const opts = try parseArgs(&.{ "--frames", "t.reirintape", "--json", "--golden", "out.txt", "--frames-dir", "frames-out" });
    try testing.expectEqualStrings("t.reirintape", opts.path);
    try testing.expect(opts.frames);
    try testing.expect(opts.json);
    try testing.expectEqualStrings("out.txt", opts.golden_path.?);
    try testing.expectEqualStrings("frames-out", opts.frames_dir.?);

    const cases = [_]struct { args: []const [:0]const u8, err: Error }{
        .{ .args = &.{}, .err = Error.MissingTapePath },
        .{ .args = &.{ "--frames", "--json" }, .err = Error.MissingTapePath },
        .{ .args = &.{ "a.reirintape", "b.reirintape" }, .err = Error.TooManyArgs },
        .{ .args = &.{ "a.reirintape", "--unknown" }, .err = Error.UnknownFlag },
        .{ .args = &.{ "a.reirintape", "--golden" }, .err = Error.MissingGoldenPath },
        .{ .args = &.{ "a.reirintape", "--frames-dir" }, .err = Error.MissingFramesDirPath },
    };
    for (cases) |case| try testing.expectError(case.err, parseArgs(case.args));
}

test "json output includes unknown frame metadata without altering grid" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape = try buildTape(alloc, 3, 1, "vtest", &.{
        .{ .delta_ms = 5, .kind = @as(record_tape.Kind, @enumFromInt(200)), .payload = "ignored" },
    });
    defer alloc.free(tape);
    const tape_arg = try tmpArg(alloc, &tmp, "unknown-json.reirintape");
    defer alloc.free(tape_arg);
    try test_env.writeAbsoluteFile(tape_arg, tape);
    const golden_arg = try tmpArg(alloc, &tmp, "unknown-grid.txt");
    defer alloc.free(golden_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    try testing.expectEqual(@as(u8, 0), try runCaptured(alloc, &.{ tape_arg, "--json", "--golden", golden_arg }, &capture));

    try testing.expectEqualStrings("{\"cols\":3,\"rows\":1,\"epoch_ms\":123456789,\"version\":\"vtest\",\"frames\":[{\"delta_ms\":5,\"kind\":\"unknown\",\"len\":7}],\"frame_count\":1,\"resize_count\":0,\"stdout_bytes\":0}\n", capture.stdout.written());
    const grid = try test_env.readAbsoluteFile(alloc, golden_arg, 1024);
    defer alloc.free(grid);
    try testing.expectEqualStrings("|   |\n", grid);
}

test "json replay recovers an incomplete final frame through stderr" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape = try buildTape(alloc, 4, 1, "vtest", &.{
        .{ .delta_ms = 0, .kind = .stdout, .payload = "ok" },
    });
    defer alloc.free(tape);
    const damaged = try std.mem.concat(alloc, u8, &.{ tape, &[_]u8{ 1, 2, 3 } });
    defer alloc.free(damaged);
    const tape_arg = try tmpArg(alloc, &tmp, "truncated-tail.reirintape");
    defer alloc.free(tape_arg);
    try test_env.writeAbsoluteFile(tape_arg, damaged);
    const golden_arg = try tmpArg(alloc, &tmp, "recovered-grid.txt");
    defer alloc.free(golden_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    try testing.expectEqual(@as(u8, 0), try runCaptured(alloc, &.{ tape_arg, "--json", "--golden", golden_arg }, &capture));
    var parsed = try parseJson(alloc, capture.stdout.written());
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, 1), parsed.value.object.get("frame_count").?.integer);
    try testing.expectEqualStrings("reirin replay: ignored incomplete final tape frame\n", capture.stderr.written());
    const grid = try test_env.readAbsoluteFile(alloc, golden_arg, 1024);
    defer alloc.free(grid);
    try testing.expectEqualStrings("|ok  |\n", grid);
}

test "golden path writes final snapshot and suppresses final stdout" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape = try buildTape(alloc, 4, 1, "vtest", &.{
        .{ .delta_ms = 0, .kind = .stdout, .payload = "ok" },
    });
    defer alloc.free(tape);
    const tape_arg = try tmpArg(alloc, &tmp, "golden.reirintape");
    defer alloc.free(tape_arg);
    try test_env.writeAbsoluteFile(tape_arg, tape);
    const golden_arg = try tmpArg(alloc, &tmp, "golden.txt");
    defer alloc.free(golden_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    try testing.expectEqual(@as(u8, 0), try runCaptured(alloc, &.{ tape_arg, "--golden", golden_arg }, &capture));
    try testing.expectEqualStrings("", capture.stdout.written());

    const golden = try test_env.readAbsoluteFile(alloc, golden_arg, 1024 * 1024);
    defer alloc.free(golden);
    try testing.expectEqualStrings("|ok  |\n", golden);
}

test "frames-dir writes manifest and per-frame grid artifacts" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const resize = resizePayload(6, 2);
    const tape = try buildTape(alloc, 5, 2, "vtest", &.{
        .{ .delta_ms = 1, .kind = .stdout, .payload = "hello" },
        .{ .delta_ms = 2, .kind = .marker, .payload = "hello" },
        .{ .delta_ms = 3, .kind = .resize, .payload = &resize },
    });
    defer alloc.free(tape);
    const tape_arg = try tmpArg(alloc, &tmp, "frames-dir.reirintape");
    defer alloc.free(tape_arg);
    try test_env.writeAbsoluteFile(tape_arg, tape);
    const frames_dir = try tmpArg(alloc, &tmp, "frames-dir-out");
    defer alloc.free(frames_dir);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    try testing.expectEqual(@as(u8, 0), try runCaptured(alloc, &.{ tape_arg, "--frames-dir", frames_dir }, &capture));

    const manifest_path = try std.fs.path.join(alloc, &.{ frames_dir, "manifest.json" });
    defer alloc.free(manifest_path);
    var manifest = try parseJsonFile(alloc, manifest_path);
    defer manifest.deinit();
    try testing.expectEqual(@as(i64, 3), manifest.value.object.get("frame_count").?.integer);
    try testing.expectEqual(@as(i64, 1), manifest.value.object.get("resize_count").?.integer);
    try testing.expectEqual(@as(i64, 5), manifest.value.object.get("stdout_bytes").?.integer);

    var first_frame = try parseFrameJson(alloc, frames_dir, "0001.json");
    defer first_frame.deinit();
    try testing.expectEqual(@as(i64, 1), first_frame.value.object.get("index").?.integer);
    try testing.expectEqualStrings("stdout", first_frame.value.object.get("kind").?.string);
    try testing.expectEqual(@as(i64, 5), first_frame.value.object.get("payload_len").?.integer);
    try testing.expectEqual(@as(i64, 1), first_frame.value.object.get("elapsed_ms").?.integer);

    var marker_frame = try parseFrameJson(alloc, frames_dir, "0002.json");
    defer marker_frame.deinit();
    const visible_markers = marker_frame.value.object.get("visible_markers").?.array.items;
    try testing.expectEqual(@as(usize, 1), visible_markers.len);
    try testing.expectEqualStrings("hello", visible_markers[0].string);

    var resized_frame = try parseFrameJson(alloc, frames_dir, "0003.json");
    defer resized_frame.deinit();
    try testing.expectEqualStrings("resize", resized_frame.value.object.get("kind").?.string);
    try testing.expectEqual(@as(i64, 6), resized_frame.value.object.get("elapsed_ms").?.integer);
    const size = resized_frame.value.object.get("size").?.object;
    try testing.expectEqual(@as(i64, 6), size.get("cols").?.integer);
    try testing.expectEqual(@as(i64, 2), size.get("rows").?.integer);

    const frame_grid_path = try std.fs.path.join(alloc, &.{ frames_dir, "frames", "0001.grid.txt" });
    defer alloc.free(frame_grid_path);
    const frame_grid = try test_env.readAbsoluteFile(alloc, frame_grid_path, 1024 * 1024);
    defer alloc.free(frame_grid);
    try testing.expectEqualStrings("|hello|\n|     |\n", frame_grid);
}

test "json failures use stdout for missing arguments files and malformed tapes" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try expectJsonFailure(alloc, &.{"--json"}, "MissingTapePath");

    const missing_arg = try tmpArg(alloc, &tmp, "missing.reirintape");
    defer alloc.free(missing_arg);
    try expectJsonFailure(alloc, &.{ missing_arg, "--json" }, "FileNotFound");

    const malformed_arg = try tmpArg(alloc, &tmp, "bad-json.reirintape");
    defer alloc.free(malformed_arg);
    try test_env.writeAbsoluteFile(malformed_arg, "not a tape");
    try expectJsonFailure(alloc, &.{ malformed_arg, "--json" }, "TapeTooShort");
}
