const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const notification_contract = @import("notification_contract.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");

const macos_player_path = "/usr/bin/afplay";

// Sound defaults on only where a real audio player exists (macOS). Elsewhere
// the fallback is the terminal bell, so notifications stay opt-in.
pub const default_enabled: bool = notification_contract.native_default_enabled;

// One-shot notifications still construct Player directly. Keep these aliases
// until that path moves behind its own provider boundary.
pub const Cue = notification_contract.Cue;
pub const Kind = notification_contract.Kind;

// Chimes derived from cuelume's MIT-licensed recipes by Daniel Belyi, rendered
// at 48kHz and encoded as AAC. `click` has no recipe to re-render from, so it
// stays the original IMA4 CAF.
fn embeddedChime(cue: Cue) []const u8 {
    return switch (cue) {
        .click => @embedFile("click.caf"),
        inline else => |named_cue| @embedFile(@tagName(named_cue) ++ ".m4a"),
    };
}

fn materializedName(cue: Cue) []const u8 {
    return switch (cue) {
        .click => "reirin-click.caf",
        inline else => |named_cue| "reirin-" ++ @tagName(named_cue) ++ ".m4a",
    };
}

var sound_path_mutex: std.Io.Mutex = .init;
var materialized_paths = [_]?[]const u8{null} ** std.enums.values(Cue).len;
var sound_path_bufs: [std.enums.values(Cue).len][std.fs.max_path_bytes]u8 = undefined;

// Materialize lazily to protect startup latency. Atomic replacement avoids following symlinks.
fn ensureCueSoundPath(cue: Cue) ?[]const u8 {
    const idx = @intFromEnum(cue);
    sound_path_mutex.lockUncancelable(io_mod.getIo());
    defer sound_path_mutex.unlock(io_mod.getIo());
    if (materialized_paths[idx]) |path| return path;

    const dir = io_mod.getenv("TMPDIR") orelse "/tmp";
    const sep: []const u8 = if (dir.len > 0 and dir[dir.len - 1] == '/') "" else "/";
    const path = std.fmt.bufPrint(&sound_path_bufs[idx], "{s}{s}{s}", .{ dir, sep, materializedName(cue) }) catch |err| {
        telemetry.log(.warn, "notifications", .{}, "sound materialize path failed cue={s} err={s}; using terminal bell", .{ @tagName(cue), @errorName(err) });
        return null;
    };
    const chime = embeddedChime(cue);

    const reusable = cueFileMatches(path, chime);
    if (!reusable) writeCueFile(path, chime) catch |err| {
        telemetry.log(.err, "notifications", .{}, "sound materialize failed cue={s} err={s}; using terminal bell", .{ @tagName(cue), @errorName(err) });
        return null;
    };
    materialized_paths[idx] = path;
    return path;
}

fn cueFileMatches(path: []const u8, expected: []const u8) bool {
    const io = io_mod.getIo();
    const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| {
        if (err != error.FileNotFound) telemetry.log(.warn, "notifications", .{}, "sound cache probe failed err={s}", .{@errorName(err)});
        return false;
    };
    if (stat.kind != .file or stat.size != expected.len) return false;

    var file = io_mod.openFileNoFollow(std.Io.Dir.cwd(), path, .{
        .allow_directory = false,
        .follow_symlinks = false,
    }) catch |err| {
        if (err != error.FileNotFound) telemetry.log(.warn, "notifications", .{}, "sound cache open failed err={s}", .{@errorName(err)});
        return false;
    };
    defer file.close(io);
    const opened_stat = file.stat(io) catch |err| {
        telemetry.log(.warn, "notifications", .{}, "sound cache stat failed err={s}", .{@errorName(err)});
        return false;
    };
    if (opened_stat.kind != .file or opened_stat.size != expected.len) return false;

    var reader_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &reader_buffer);
    var chunk: [4096]u8 = undefined;
    var offset: usize = 0;
    while (true) {
        const read_len = reader.interface.readSliceShort(&chunk) catch |err| {
            telemetry.log(.warn, "notifications", .{}, "sound cache read failed err={s}", .{@errorName(err)});
            return false;
        };
        if (read_len == 0) return offset == expected.len;
        if (read_len > expected.len - offset) return false;
        if (!std.mem.eql(u8, chunk[0..read_len], expected[offset .. offset + read_len])) return false;
        offset += read_len;
    }
}

fn writeCueFile(path: []const u8, bytes: []const u8) !void {
    var atomic_file = try std.Io.Dir.cwd().createFileAtomic(io_mod.getIo(), path, .{ .replace = true });
    defer atomic_file.deinit(io_mod.getIo());
    try atomic_file.file.writeStreamingAll(io_mod.getIo(), bytes);
    try atomic_file.replace(io_mod.getIo());
}

pub const BellSink = struct {
    ctx: *anyopaque,
    emit: *const fn (*anyopaque) void,
};

pub const Player = struct {
    bell: BellSink,

    pub fn init(bell: BellSink) Player {
        return .{ .bell = bell };
    }

    pub fn play(self: *Player, cue: Cue) void {
        if (builtin.os.tag == .macos) {
            self.playMacos(cue, true);
        } else {
            self.emitBell();
        }
    }

    // Attention notifications always include a terminal BEL so multiplexers
    // can mark the pane, even when macOS also plays the configured chime.
    pub fn playAttention(self: *Player, cue: Cue) void {
        self.emitBell();
        if (builtin.os.tag == .macos) {
            self.playMacos(cue, false);
        }
    }

    fn playMacos(self: *Player, cue: Cue, bell_on_failure: bool) void {
        const sound_path = ensureCueSoundPath(cue) orelse {
            if (bell_on_failure) self.emitBell();
            return;
        };
        const argv = [_][]const u8{ macos_player_path, sound_path };
        const process = spawnSoundProcess(&argv) catch |err| {
            if (bell_on_failure) {
                telemetry.log(.err, "notifications", .{}, "sound spawn failed err={s}; using terminal bell", .{@errorName(err)});
                self.emitBell();
            } else {
                telemetry.log(.err, "notifications", .{}, "sound spawn failed err={s}; terminal bell already emitted", .{@errorName(err)});
            }
            return;
        };
        startDetachedWaiter(process) catch |err| {
            telemetry.log(.err, "notifications", .{}, "sound waiter start failed err={s}; reaping synchronously", .{@errorName(err)});
            process.reap();
        };
    }

    fn emitBell(self: *Player) void {
        self.bell.emit(self.bell.ctx);
    }
};

const ChildWaiter = struct {
    child: std.process.Child,

    fn reap(self: *ChildWaiter) void {
        const term = self.child.wait(io_mod.getIo()) catch |err| {
            telemetry.log(.err, "notifications", .{}, "sound child wait failed err={s}", .{@errorName(err)});
            std.heap.c_allocator.destroy(self);
            return;
        };
        switch (term) {
            .exited => |code| {
                if (code != 0) {
                    telemetry.log(.info, "notifications", .{}, "sound child exited status={d}", .{code});
                }
            },
            .signal => |signal| telemetry.log(.info, "notifications", .{}, "sound child signaled signal={d}", .{@intFromEnum(signal)}),
            .stopped => |signal| telemetry.log(.info, "notifications", .{}, "sound child stopped signal={d}", .{@intFromEnum(signal)}),
            .unknown => |status| telemetry.log(.info, "notifications", .{}, "sound child ended with unknown status={d}", .{status}),
        }
        std.heap.c_allocator.destroy(self);
    }
};

fn spawnSoundProcess(argv: []const []const u8) std.process.SpawnError!*ChildWaiter {
    const waiter = try std.heap.c_allocator.create(ChildWaiter);
    errdefer std.heap.c_allocator.destroy(waiter);
    waiter.* = .{
        .child = try std.process.spawn(io_mod.getIo(), .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }),
    };
    return waiter;
}

fn startDetachedWaiter(process: *ChildWaiter) std.Thread.SpawnError!void {
    const thread = try std.Thread.spawn(.{}, ChildWaiter.reap, .{process});
    thread.detach();
}

test "cue file write replaces a symlink without modifying its target" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "victim.txt",
        .data = "original",
    });
    tmp.dir.symLink(
        io_mod.getIo(),
        "victim.txt",
        "cue.wav",
        .{ .is_directory = false },
    ) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "creating test symlinks requires platform privileges"),
        else => return err,
    };

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const cue_path = try std.fs.path.join(alloc, &.{ root, "cue.wav" });
    defer alloc.free(cue_path);

    try writeCueFile(cue_path, "replacement");

    var victim_file = try tmp.dir.openFile(io_mod.getIo(), "victim.txt", .{});
    defer victim_file.close(io_mod.getIo());
    const victim = try io_mod.readFileToEnd(alloc, &victim_file, 64);
    defer alloc.free(victim);
    try std.testing.expectEqualStrings("original", victim);

    const cue_stat = try tmp.dir.statFile(io_mod.getIo(), "cue.wav", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.file, cue_stat.kind);
    var cue_file = try tmp.dir.openFile(io_mod.getIo(), "cue.wav", .{});
    defer cue_file.close(io_mod.getIo());
    const cue = try io_mod.readFileToEnd(alloc, &cue_file, 64);
    defer alloc.free(cue);
    try std.testing.expectEqualStrings("replacement", cue);
}

test "cue cache match verifies content, not only size" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "cue.wav",
        .data = "wrong",
    });

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const cue_path = try std.fs.path.join(alloc, &.{ root, "cue.wav" });
    defer alloc.free(cue_path);

    try std.testing.expect(!cueFileMatches(cue_path, "sound"));
    try writeCueFile(cue_path, "sound");
    try std.testing.expect(cueFileMatches(cue_path, "sound"));
}
