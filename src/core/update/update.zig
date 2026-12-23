//! Public nightly updates. Only explicit product UI/CLI callers may install;
//! this module is deliberately absent from the agent tool registry.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const test_config = @import("../config/test_config.zig");
const models_dev = @import("../providers/models_dev.zig");
const http_proxy = @import("http_proxy");
const transport = @import("../../providers/client.zig");
const archive = @import("archive.zig");
const replacement = @import("replace.zig");
const Allocator = std.mem.Allocator;
const default_base = "https://git.jsnu.cc";
const release_path = "/api/v1/repos/somnus/reirin-releases/releases/tags/nightly";
const request_timeout_ms = 30_000;
const download_timeout_ms = 10 * 60 * 1000;
const max_archive_bytes: u64 = 4 * 1024 * 1024 * 1024;

pub const Stage = enum { downloading, verifying, extracting, replacing };
pub const Progress = struct {
    context: *anyopaque,
    emit: *const fn (*anyopaque, Stage) void,

    fn report(self: ?Progress, stage: Stage) void {
        if (self) |value| value.emit(value.context, stage);
    }
};

const Asset = struct { name: []const u8, browser_download_url: []const u8 };
const Document = struct {
    tag_name: []const u8,
    body: []const u8 = "",
    assets: []const Asset,
};

/// Owns all release metadata. Call deinit after the prompt/install is finished.
pub const Release = struct {
    arena: std.heap.ArenaAllocator,
    version: [12]u8,
    available: bool,
    target: []const u8,
    archive_name: []const u8,
    parts: []const Asset,
    checksum_url: []const u8,

    pub fn deinit(self: *Release) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn currentVersion() []const u8 {
    return build_options.version;
}

pub fn automaticAllowed(setting: bool) bool {
    return setting and !std.mem.eql(u8, currentVersion(), "unknown") and
        !(test_config.get().no_update_check orelse false);
}

fn hostTarget() ![]const u8 {
    return switch (builtin.os.tag) {
        .linux => switch (builtin.cpu.arch) {
            .x86_64 => "x86_64-linux-gnu",
            .aarch64 => "aarch64-linux-gnu",
            else => error.UnsupportedPlatform,
        },
        .macos => if (builtin.cpu.arch == .aarch64) "aarch64-macos" else error.UnsupportedPlatform,
        .windows => if (builtin.cpu.arch == .x86_64) "x86_64-windows-gnu" else error.UnsupportedPlatform,
        else => error.UnsupportedPlatform,
    };
}

fn parseHash(text: []const u8) ![12]u8 {
    if (text.len != 12) return error.InvalidReleaseVersion;
    var hash: [12]u8 = undefined;
    for (text, 0..) |c, i| {
        if (!std.ascii.isHex(c)) return error.InvalidReleaseVersion;
        hash[i] = std.ascii.toLower(c);
    }
    return hash;
}

/// Publisher contract is the first body line `version: <12hex>`.
fn parseVersion(body: []const u8) ![12]u8 {
    const first = std.mem.trimEnd(u8, body[0 .. std.mem.findScalar(u8, body, '\n') orelse body.len], "\r");
    if (!std.mem.startsWith(u8, first, "version: ")) return error.InvalidReleaseVersion;
    return parseHash(first["version: ".len..]);
}

fn uriHost(uri: std.Uri, buffer: []u8) ![]const u8 {
    const component = uri.host orelse return error.InvalidUpdateUrl;
    const host = component.toRaw(buffer) catch return error.InvalidUpdateUrl;
    if (host.len == 0 or host.len > std.Io.net.HostName.max_len) return error.InvalidUpdateUrl;
    for (host) |c| if (c <= 0x20 or c == 0x7f) return error.InvalidUpdateUrl;
    return host;
}

fn validatedUri(url: []const u8) !std.Uri {
    // Uri.parse preserves raw path/query bytes. Never allow them to inject
    // request-line whitespace or headers when std.http formats the URI.
    for (url) |c| if (c <= 0x20 or c == 0x7f) return error.InvalidUpdateUrl;
    var uri = std.Uri.parse(url) catch return error.InvalidUpdateUrl;
    if (uri.user != null or uri.password != null or uri.fragment != null) return error.InvalidUpdateUrl;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = try uriHost(uri, &host_buf);
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        uri.scheme = "https";
        return uri;
    }
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http") and
        (std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or
            std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "[::1]")))
    {
        uri.scheme = "http";
        return uri;
    }
    return error.InsecureUpdateUrl;
}

fn originPort(uri: std.Uri) u16 {
    return uri.port orelse if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) @as(u16, 443) else 80;
}

fn validateAssetUrl(base: std.Uri, url: []const u8) !void {
    const uri = try validatedUri(url);
    var base_host: [std.Io.net.HostName.max_len]u8 = undefined;
    var asset_host: [std.Io.net.HostName.max_len]u8 = undefined;
    if (!std.ascii.eqlIgnoreCase(base.scheme, uri.scheme) or originPort(base) != originPort(uri) or
        !std.ascii.eqlIgnoreCase(try uriHost(base, &base_host), try uriHost(uri, &asset_host))) return error.CrossOriginUpdateAsset;
}

fn selectParts(alloc: Allocator, assets: []const Asset, name: []const u8) ![]const Asset {
    var whole: ?Asset = null;
    var parts: [999]?Asset = @splat(null);
    var count: usize = 0;
    for (assets) |asset| {
        if (std.mem.eql(u8, asset.name, name)) {
            if (whole != null) return error.DuplicateArchive;
            whole = asset;
        } else if (std.mem.startsWith(u8, asset.name, name) and std.mem.startsWith(u8, asset.name[name.len..], ".part-")) {
            const suffix = asset.name[name.len + ".part-".len ..];
            if (suffix.len != 3) return error.MalformedArchivePart;
            for (suffix) |c| if (!std.ascii.isDigit(c)) return error.MalformedArchivePart;
            const number = try std.fmt.parseInt(usize, suffix, 10);
            if (number == 0 or number > parts.len) return error.MalformedArchivePart;
            if (parts[number - 1] != null) return error.DuplicateArchivePart;
            parts[number - 1] = asset;
            count += 1;
        }
    }
    if (whole != null and count != 0) return error.MixedArchiveParts;
    if (whole) |value| {
        const result = try alloc.alloc(Asset, 1);
        result[0] = value;
        return result;
    }
    if (count == 0) return error.MissingArchive;
    const result = try alloc.alloc(Asset, count);
    errdefer alloc.free(result);
    for (result, 0..) |*value, i| value.* = parts[i] orelse return error.ArchivePartGap;
    return result;
}

fn matchingChecksum(text: []const u8, archive_name: []const u8) ![32]u8 {
    var found: ?[32]u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len < 67 or line[64] != ' ' or (line[65] != ' ' and line[65] != '*') or
            !std.mem.eql(u8, line[66..], archive_name)) continue;
        var digest: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&digest, line[0..64]) catch return error.InvalidChecksum;
        if (found != null) return error.DuplicateChecksum;
        found = digest;
    }
    return found orelse error.MissingChecksum;
}

pub fn check(alloc: Allocator, cancel: *std.atomic.Value(bool)) !Release {
    const target = try hostTarget();
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    const base_text = std.mem.trimEnd(u8, test_config.get().update_base_url orelse default_base, "/");
    const base = try validatedUri(base_text);
    if (base.query != null) return error.InvalidUpdateUrl;
    const url = try std.fmt.allocPrint(a, "{s}{s}", .{ base_text, release_path });
    const response = try models_dev.getBounded(a, url, null, &.{}, cancel, request_timeout_ms, 2 * 1024 * 1024, true);
    if (response.status != .ok) return error.ReleaseRequestFailed;
    const document = try std.json.parseFromSlice(Document, a, response.body, .{ .ignore_unknown_fields = true });
    if (!std.mem.eql(u8, document.value.tag_name, "nightly")) return error.InvalidReleaseTag;
    const version = try parseVersion(document.value.body);
    const archive_name = try std.fmt.allocPrint(a, "reirin-nightly-{s}.{s}", .{ target, if (std.mem.endsWith(u8, target, "windows-gnu")) @as([]const u8, "zip") else "tar.gz" });
    const parts = try selectParts(a, document.value.assets, archive_name);
    for (parts) |asset| try validateAssetUrl(base, asset.browser_download_url);
    var checksum_url: ?[]const u8 = null;
    for (document.value.assets) |asset| if (std.mem.eql(u8, asset.name, "SHA256SUMS")) {
        if (checksum_url != null) return error.DuplicateChecksumAsset;
        try validateAssetUrl(base, asset.browser_download_url);
        checksum_url = asset.browser_download_url;
    };
    if (checksum_url == null) return error.MissingChecksumAsset;
    mutateState(alloc, null, @divFloor(io_mod.milliTimestamp(), 1000)) catch {};
    return .{ .arena = arena, .version = version, .available = !std.mem.eql(u8, &version, currentVersion()), .target = target, .archive_name = archive_name, .parts = parts, .checksum_url = checksum_url.? };
}

const GetOperation = struct {
    client: *http_proxy.Client,
    uri: std.Uri,

    pub fn run(self: *GetOperation) !transport.OpenedPost {
        return .{ .request = try self.client.request(.GET, self.uri, .{
            .headers = .{ .accept_encoding = .omit, .user_agent = .{ .override = transport.user_agent } },
            .keep_alive = false,
            .redirect_behavior = .unhandled,
        }) };
    }
};

fn downloadPart(alloc: Allocator, url: []const u8, file: std.Io.File, hash: *std.crypto.hash.sha2.Sha256, total: *u64, cancel: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp) !void {
    const zio = io_mod.getIo();
    var client: http_proxy.Client = .{ .allocator = alloc, .io = zio };
    defer client.deinit();
    var operation: GetOperation = .{ .client = &client, .uri = try validatedUri(url) };
    var opened = try transport.runBoundedHttpOperation(transport.OpenedPost, alloc, cancel, deadline, &operation, true);
    defer opened.deinit(alloc);
    const http = &opened.request.?;
    var watch: transport.CancelWatch = .{};
    defer watch.stop();
    if (http.connection) |connection| try watch.start(cancel, deadline, connection.stream_writer.stream);
    try http.sendBodiless();
    var response = try http.receiveHead(&.{});
    if (response.head.status != .ok) return error.ArchiveRequestFailed;
    if (response.head.content_encoding != .identity) return error.UnsupportedContentEncoding;
    var read_buffer: [64 * 1024]u8 = undefined;
    const reader = response.reader(&read_buffer);
    var transfer: [64 * 1024]u8 = undefined;
    while (true) {
        if (cancel.load(.acquire)) return error.Cancelled;
        if (!std.Io.Clock.Timestamp.compare(std.Io.Clock.Timestamp.now(zio, .awake), .lt, deadline)) return error.Timeout;
        const n = try reader.readSliceShort(&transfer);
        if (n == 0) break;
        total.* += n;
        if (total.* > max_archive_bytes) return error.ArchiveTooLarge;
        hash.update(transfer[0..n]);
        try file.writeStreamingAll(zio, transfer[0..n]);
    }
}

fn acquireInstallLock(dir: std.Io.Dir) !std.Io.File {
    return dir.createFile(io_mod.getIo(), ".reirin-update.lock", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = io_mod.private_file_permissions,
    }) catch |err| switch (err) {
        error.WouldBlock => error.UpdateInProgress,
        else => err,
    };
}

pub fn install(alloc: Allocator, release: *const Release, cancel: *std.atomic.Value(bool), progress: ?Progress) !void {
    const zio = io_mod.getIo();
    if (cancel.load(.acquire)) return error.Cancelled;
    const executable = try std.process.executablePathAlloc(zio, alloc);
    defer alloc.free(executable);
    const install_path = std.fs.path.dirname(executable) orelse return error.InvalidInstallDirectory;
    const install_dir = try std.Io.Dir.openDirAbsolute(zio, install_path, .{ .iterate = true, .follow_symlinks = false });
    defer install_dir.close(zio);
    // Serialize the whole transaction across CLI/TUI processes. Interleaving
    // two otherwise atomic per-file publications could leave a mixed pair.
    const install_lock = try acquireInstallLock(install_dir);
    defer install_lock.close(zio);
    var random: [8]u8 = undefined;
    zio.random(&random);
    const stage_name = try std.fmt.allocPrint(alloc, ".reirin-update-{s}", .{std.fmt.bytesToHex(random, .lower)});
    defer alloc.free(stage_name);
    try install_dir.createDir(zio, stage_name, io_mod.private_dir_permissions);
    var preserve_stage = false;
    defer if (!preserve_stage) install_dir.deleteTree(zio, stage_name) catch {};
    const stage_dir = try install_dir.openDir(zio, stage_name, .{ .iterate = true, .follow_symlinks = false });
    defer stage_dir.close(zio);
    const file = try stage_dir.createFile(zio, ".archive", .{ .read = true, .exclusive = true, .permissions = io_mod.private_file_permissions });
    defer file.close(zio);
    Progress.report(progress, .downloading);
    const checksums = try models_dev.getBounded(alloc, release.checksum_url, null, &.{}, cancel, request_timeout_ms, 1024 * 1024, true);
    defer alloc.free(checksums.body);
    if (checksums.status != .ok) return error.ChecksumRequestFailed;
    const expected = try matchingChecksum(checksums.body, release.archive_name);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var total: u64 = 0;
    const deadline = std.Io.Clock.Timestamp.fromNow(zio, .{ .clock = .awake, .raw = .fromMilliseconds(download_timeout_ms) });
    for (release.parts) |asset| try downloadPart(alloc, asset.browser_download_url, file, &hash, &total, cancel, deadline);
    Progress.report(progress, .verifying);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    if (!std.mem.eql(u8, &digest, &expected)) return error.ChecksumMismatch;
    if (cancel.load(.acquire)) return error.Cancelled;
    Progress.report(progress, .extracting);
    try archive.extract(alloc, file, stage_dir, release.target);
    if (cancel.load(.acquire)) return error.Cancelled;
    Progress.report(progress, .replacing);
    replacement.install(install_dir, stage_dir, release.target) catch |err| {
        preserve_stage = err == error.RollbackFailed;
        return err;
    };
}

pub fn cleanupOld(alloc: Allocator) void {
    if (comptime builtin.os.tag != .windows) return;
    const zio = io_mod.getIo();
    const executable = std.process.executablePathAlloc(zio, alloc) catch return;
    defer alloc.free(executable);
    const dir = std.Io.Dir.openDirAbsolute(zio, std.fs.path.dirname(executable) orelse return, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(zio);
    const install_lock = acquireInstallLock(dir) catch return;
    defer install_lock.close(zio);
    replacement.cleanupOld(dir);
}

const State = struct { skipped_hash: ?[12]u8 = null, last_check_time: i64 = 0 };
const StateDocument = struct { skipped_hash: ?[]const u8 = null, last_check_time: i64 = 0 };

fn cachePath(alloc: Allocator) ![]u8 {
    const home = io_mod.getenv("HOME") orelse
        (if (builtin.os.tag == .windows) io_mod.getenv("USERPROFILE") else null) orelse return error.HomeNotSet;
    if (!std.fs.path.isAbsolute(home)) return error.InvalidHome;
    return std.fs.path.join(alloc, &.{ home, ".reirin", "cache" });
}

fn readStateAt(alloc: Allocator, dir: std.Io.Dir) !State {
    const zio = io_mod.getIo();
    var file = dir.openFile(zio, "update.json", .{}) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer file.close(zio);
    const text = try io_mod.readFileToEnd(alloc, &file, 4096);
    defer alloc.free(text);
    const parsed = try std.json.parseFromSlice(StateDocument, alloc, text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    return .{ .last_check_time = parsed.value.last_check_time, .skipped_hash = if (parsed.value.skipped_hash) |hash| try parseHash(hash) else null };
}

fn readState(alloc: Allocator) !State {
    const path = try cachePath(alloc);
    defer alloc.free(path);
    const dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer dir.close(io_mod.getIo());
    return readStateAt(alloc, dir);
}

fn writeStateAt(alloc: Allocator, dir: std.Io.Dir, state: State) !void {
    const zio = io_mod.getIo();
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    try std.json.Stringify.value(StateDocument{ .skipped_hash = if (state.skipped_hash) |*hash| hash else null, .last_check_time = state.last_check_time }, .{}, &output.writer);
    var random: [8]u8 = undefined;
    zio.random(&random);
    const staged = try std.fmt.allocPrint(alloc, ".update-{s}.tmp", .{std.fmt.bytesToHex(random, .lower)});
    defer alloc.free(staged);
    defer dir.deleteFile(zio, staged) catch {};
    {
        const file = try dir.createFile(zio, staged, .{ .exclusive = true, .permissions = io_mod.private_file_permissions });
        defer file.close(zio);
        try file.writeStreamingAll(zio, output.written());
        try io_mod.syncFile(file);
    }
    try std.Io.Dir.rename(dir, staged, dir, "update.json", zio);
}

/// A nonblocking lock keeps background checks independent of cache contention.
/// Both writers merge while holding it so a timestamp cannot erase a skip.
fn mutateStateAt(alloc: Allocator, dir: std.Io.Dir, skipped_hash: ?[12]u8, checked_at: ?i64) !void {
    const zio = io_mod.getIo();
    const lock = try dir.createFile(zio, "update.lock", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = io_mod.private_file_permissions,
    });
    defer lock.close(zio);
    var state = readStateAt(alloc, dir) catch State{};
    if (skipped_hash) |hash| state.skipped_hash = hash;
    if (checked_at) |time| state.last_check_time = time;
    try writeStateAt(alloc, dir, state);
}

fn mutateState(alloc: Allocator, skipped_hash: ?[12]u8, checked_at: ?i64) !void {
    const path = try cachePath(alloc);
    defer alloc.free(path);
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io_mod.getIo(), path, .{ .permissions = io_mod.private_dir_permissions, .open_options = .{ .follow_symlinks = false } });
    defer dir.close(io_mod.getIo());
    try mutateStateAt(alloc, dir, skipped_hash, checked_at);
}

pub fn isSkipped(alloc: Allocator, version: [12]u8) bool {
    const state = readState(alloc) catch return false;
    return if (state.skipped_hash) |hash| std.mem.eql(u8, &hash, &version) else false;
}

pub fn skipVersion(alloc: Allocator, version: [12]u8) !void {
    try mutateState(alloc, version, null);
}

test "update checks honor test suppression without overriding the profile setting" {
    const normally_allowed = !std.mem.eql(u8, currentVersion(), "unknown");
    try std.testing.expectEqual(normally_allowed, automaticAllowed(true));
    {
        test_config.setForTest(&.{ .no_update_check = true });
        defer test_config.restoreForTest();
        try std.testing.expect(!automaticAllowed(true));
    }
    test_config.setForTest(&.{ .no_update_check = false });
    defer test_config.restoreForTest();
    try std.testing.expect(!automaticAllowed(false));
    try std.testing.expectEqual(normally_allowed, automaticAllowed(true));
}

test "update version requires the explicit first-line machine contract" {
    try std.testing.expectEqualStrings("abcdef123456", &(try parseVersion("version: ABCDEF123456\nNightly build abcdef123456. details")));
    for ([_][]const u8{
        "version: invalid\nNightly build abcdef123456.",
        "version:abcdef123456",
        "Nightly build abcdef123456. details",
    }) |body| try std.testing.expectError(error.InvalidReleaseVersion, parseVersion(body));
}

test "update part joining order rejects ambiguous and malformed assets" {
    const a = std.testing.allocator;
    const one: Asset = .{ .name = "test.part-001", .browser_download_url = "one" };
    const two: Asset = .{ .name = "test.part-002", .browser_download_url = "two" };
    const whole: Asset = .{ .name = "test", .browser_download_url = "whole" };
    const selected = try selectParts(a, &.{ two, one }, "test");
    defer a.free(selected);
    try std.testing.expectEqualStrings("one", selected[0].browser_download_url);
    try std.testing.expectEqualStrings("two", selected[1].browser_download_url);
    try std.testing.expectError(error.MixedArchiveParts, selectParts(a, &.{ whole, one }, "test"));
    try std.testing.expectError(error.DuplicateArchivePart, selectParts(a, &.{ one, one }, "test"));
    try std.testing.expectError(error.ArchivePartGap, selectParts(a, &.{two}, "test"));
    try std.testing.expectError(error.DuplicateArchive, selectParts(a, &.{ whole, whole }, "test"));
    try std.testing.expectError(error.MalformedArchivePart, selectParts(a, &.{.{ .name = "test.part-00x", .browser_download_url = "x" }}, "test"));
    try std.testing.expectError(error.MalformedArchivePart, selectParts(a, &.{.{ .name = "test.part-000", .browser_download_url = "x" }}, "test"));
}

test "update SHA256SUMS requires exactly one full matching filename" {
    const digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const expected = try matchingChecksum(digest ++ " *archive.tar.gz\n", "archive.tar.gz");
    try std.testing.expectEqual(@as(u8, 1), expected[0]);
    try std.testing.expectError(error.MissingChecksum, matchingChecksum(digest ++ "  archive.tar.gz.other\n", "archive.tar.gz"));
    try std.testing.expectError(error.DuplicateChecksum, matchingChecksum(digest ++ "  archive\n" ++ digest ++ " *archive\n", "archive"));
}

test "update URL scheme and origin policy" {
    const base = try validatedUri("https://git.jsnu.cc");
    try validateAssetUrl(base, "https://git.jsnu.cc/archive");
    try std.testing.expectError(error.CrossOriginUpdateAsset, validateAssetUrl(base, "https://other.example/archive"));
    try std.testing.expectError(error.InsecureUpdateUrl, validatedUri("http://git.jsnu.cc"));
    try std.testing.expectError(error.InvalidUpdateUrl, validatedUri("https://user:pass@git.jsnu.cc"));
    try std.testing.expectError(error.InvalidUpdateUrl, validatedUri("https://git.jsnu.cc/ HTTP/1.1\r\nHost: evil\r\n\r\n"));
    try std.testing.expectError(error.InvalidUpdateUrl, validatedUri("https://" ++ "%61" ** 256 ++ "/archive"));
    _ = try validatedUri("http://127.0.0.1:1234");
    _ = try validatedUri("http://localhost:1234");
}

test "update skip state staged JSON round trip" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state = State{ .skipped_hash = try parseHash("abcdef123456"), .last_check_time = 123456 };
    try writeStateAt(std.testing.allocator, tmp.dir, state);
    const read_back = try readStateAt(std.testing.allocator, tmp.dir);
    try std.testing.expectEqual(state, read_back);
    try mutateStateAt(std.testing.allocator, tmp.dir, null, 654321);
    const merged = try readStateAt(std.testing.allocator, tmp.dir);
    try std.testing.expectEqual(state.skipped_hash, merged.skipped_hash);
    try std.testing.expectEqual(@as(i64, 654321), merged.last_check_time);
    const held_lock = try tmp.dir.createFile(std.testing.io, "update.lock", .{ .truncate = false, .lock = .exclusive });
    defer held_lock.close(std.testing.io);
    try std.testing.expectError(error.WouldBlock, mutateStateAt(std.testing.allocator, tmp.dir, try parseHash("111111111111"), null));
    const unchanged = try readStateAt(std.testing.allocator, tmp.dir);
    try std.testing.expectEqual(merged, unchanged);
}

test "update installation lock excludes another transaction and cleanup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const first = try acquireInstallLock(tmp.dir);
        defer first.close(std.testing.io);
        try std.testing.expectError(error.UpdateInProgress, acquireInstallLock(tmp.dir));
    }
    const next = try acquireInstallLock(tmp.dir);
    next.close(std.testing.io);
}
