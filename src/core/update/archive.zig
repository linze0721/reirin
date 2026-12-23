const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");

const bundle = "reirin-computer.app";
const bundle_executable = bundle ++ "/Contents/MacOS/reirin-computer";
const bundle_plist = bundle ++ "/Contents/Info.plist";
const targets = [_][]const u8{ "aarch64-macos", "x86_64-linux-gnu", "aarch64-linux-gnu", "x86_64-windows-gnu" };

/// Extract only the release's known regular members into a fresh, private stage
/// directory. The caller owns the stage and removes it after any extraction error.
/// LICENSE and THIRD_PARTY_NOTICES.md are approved archive members, not install
/// destinations. reirin-mcp is approved but skipped: the updater does not install
/// it. No archive-provided permissions, links, or paths are trusted.
pub fn extract(alloc: std.mem.Allocator, archive_file: std.Io.File, stage_dir: std.Io.Dir, target: []const u8) !void {
    var manifest = try Manifest.init(target);
    var input_buffer: [32 * 1024]u8 = undefined;
    var input = archive_file.reader(io_mod.getIo(), &input_buffer);
    try input.seekTo(0);
    if (manifest.windows()) {
        try extractZip(&input, stage_dir, &manifest);
    } else {
        try extractTar(&input, stage_dir, &manifest);
    }
    if (manifest.seen & manifest.required() != manifest.required()) return error.MissingArchiveMember;
    for (0..4) |index| {
        if (manifest.required() & (@as(u8, 1) << @intCast(index)) == 0) continue;
        if (index == 3) {
            const data = try stage_dir.readFileAlloc(io_mod.getIo(), manifest.path(index), alloc, .limited(64 * 1024));
            defer alloc.free(data);
            try validatePlist(data);
        } else {
            try validateExecutable(stage_dir, manifest.path(index), target);
        }
    }
}

const Manifest = struct {
    target: []const u8,
    seen: u8 = 0,
    seen_dirs: u8 = 0,

    fn init(target: []const u8) !Manifest {
        for (targets) |supported| {
            if (std.mem.eql(u8, target, supported)) return .{ .target = target };
        }
        return error.UnsupportedTarget;
    }

    fn windows(self: Manifest) bool {
        return std.mem.eql(u8, self.target, "x86_64-windows-gnu");
    }

    fn macos(self: Manifest) bool {
        return std.mem.eql(u8, self.target, "aarch64-macos");
    }

    fn required(self: Manifest) u8 {
        return if (self.macos()) 0x0f else 0x03;
    }

    fn path(self: Manifest, index: usize) []const u8 {
        return switch (index) {
            0 => if (self.windows()) "reirin.exe" else "reirin",
            1 => if (self.windows()) "reirin-computer.exe" else "reirin-computer",
            2 => bundle_executable,
            3 => bundle_plist,
            4 => "LICENSE",
            5 => "THIRD_PARTY_NOTICES.md",
            else => unreachable,
        };
    }

    fn accept(self: *Manifest, raw_name: []const u8, directory: bool, size: u64) !?usize {
        const name = if (directory and std.mem.endsWith(u8, raw_name, "/")) raw_name[0 .. raw_name.len - 1] else raw_name;
        if (!(directory and std.mem.eql(u8, name, "."))) try validatePath(name);
        if (directory) {
            if (size != 0) return error.InvalidArchiveDirectory;
            const directories = [_][]const u8{ ".", bundle, bundle ++ "/Contents", bundle ++ "/Contents/MacOS" };
            for (directories, 0..) |known, index| {
                if (index != 0 and !self.macos()) continue;
                if (!std.mem.eql(u8, name, known)) continue;
                const bit = @as(u8, 1) << @intCast(index);
                if (self.seen_dirs & bit != 0) return error.DuplicateArchiveMember;
                self.seen_dirs |= bit;
                return null;
            }
            return error.UnexpectedArchiveMember;
        }
        if (std.mem.eql(u8, name, if (self.windows()) "reirin-mcp.exe" else "reirin-mcp")) {
            const bit: u8 = 1 << 6;
            if (self.seen & bit != 0) return error.DuplicateArchiveMember;
            if (size < 64 or size > 512 * 1024 * 1024) return error.InvalidArchiveMemberSize;
            self.seen |= bit;
            return null;
        }
        for (0..6) |index| {
            if ((index == 2 or index == 3) and !self.macos()) continue;
            if (!std.mem.eql(u8, name, self.path(index))) continue;
            const bit = @as(u8, 1) << @intCast(index);
            if (self.seen & bit != 0) return error.DuplicateArchiveMember;
            const minimum: u64 = if (index >= 4) 1 else 64;
            const maximum: u64 = if (index == 3) 64 * 1024 else if (index >= 4) 1024 * 1024 else 512 * 1024 * 1024;
            if (size < minimum or size > maximum) return error.InvalidArchiveMemberSize;
            self.seen |= bit;
            return index;
        }
        return error.UnexpectedArchiveMember;
    }
};

fn validatePath(name: []const u8) !void {
    if (name.len == 0 or name[0] == '/') return error.UnsafeArchivePath;
    for (name) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '\\' or byte == ':') return error.UnsafeArchivePath;
    }
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.UnsafeArchivePath;
    }
}

const GzipHash = struct {
    crc: std.hash.Crc32 = .init(),
    count: u32 = 0,

    pub fn update(self: *GzipHash, bytes: []const u8) void {
        self.crc.update(bytes);
        self.count +%= @truncate(bytes.len);
    }
};

fn extractTar(input: *std.Io.File.Reader, stage: std.Io.Dir, manifest: *Manifest) !void {
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decoder: std.compress.flate.Decompress = .init(&input.interface, .gzip, &window);
    var hash: GzipHash = .{};
    var hash_buffer: [8192]u8 = undefined;
    var limit_buffer: [8192]u8 = undefined;
    var limited = decoder.reader.limited(.limited64(2 * 1024 * 1024 * 1024), &limit_buffer);
    var hashed = limited.interface.hashed(&hash, &hash_buffer);
    var name_buffer: [512]u8 = undefined;
    var link_buffer: [512]u8 = undefined;
    var iterator: std.tar.Iterator = .init(&hashed.reader, .{ .file_name_buffer = &name_buffer, .link_name_buffer = &link_buffer });
    while (true) {
        // The published format is USTAR with regular files/directories only.
        // Inspect the size before std.tar computes block alignment, so a
        // hostile u64 size cannot overflow inside its iterator. Reject hidden
        // extension records rather than letting them override checked names.
        if (iterator.padding != 0) {
            try hashed.reader.discardAll(iterator.padding);
            iterator.padding = 0;
        }
        const header = hashed.reader.peek(512) catch |err| switch (err) {
            error.EndOfStream => if (hashed.reader.bufferedLen() == 0) break else return error.UnexpectedEndOfStream,
            else => return err,
        };
        switch (header[156]) {
            0, '0', '5' => {},
            '1', '2' => return error.ArchiveLinkNotAllowed,
            else => return error.UnexpectedArchiveMember,
        }
        const size_text = std.mem.trim(u8, header[124..136], " \x00");
        const header_size = if (size_text.len == 0) 0 else std.fmt.parseInt(u64, size_text, 8) catch return error.InvalidArchiveMemberSize;
        if (header_size > 512 * 1024 * 1024) return error.InvalidArchiveMemberSize;
        const entry = try iterator.next() orelse break;
        if (entry.kind == .sym_link or entry.link_name.len != 0) return error.ArchiveLinkNotAllowed;
        const index = try manifest.accept(entry.name, entry.kind == .directory, entry.size) orelse {
            // Skipped members' data precedes the next header this loop peeks.
            try hashed.reader.discardAll64(entry.size);
            iterator.unread_file_bytes = 0;
            continue;
        };
        const file = try createMember(stage, manifest.path(index), index);
        defer file.close(io_mod.getIo());
        try copyMember(&hashed.reader, file, entry.size, null);
        iterator.unread_file_bytes = 0;
    }
    // std.tar stops at the first zero header. A hidden second archive must not
    // evade the allowlist, and finishing the decoder must consume its footer.
    var trailing: [8192]u8 = undefined;
    var trailing_size: usize = 0;
    while (true) {
        const count = try hashed.reader.readSliceShort(&trailing);
        if (count == 0) break;
        trailing_size += count;
        if (trailing_size > 64 * 1024) return error.ArchiveTooLarge;
        for (trailing[0..count]) |byte| if (byte != 0) return error.UnexpectedArchiveMember;
    }
    if (limited.remaining == .nothing) return error.ArchiveTooLarge;
    if (hash.crc.final() != decoder.container_metadata.gzip.crc) return error.WrongGzipChecksum;
    if (hash.count != decoder.container_metadata.gzip.count) return error.WrongGzipSize;
    var extra: [1]u8 = undefined;
    if (try input.interface.readSliceShort(&extra) != 0) return error.TrailingArchiveData;
}

fn extractZip(input: *std.Io.File.Reader, stage: std.Io.Dir, manifest: *Manifest) !void {
    var iterator = try std.zip.Iterator.init(input);
    const central_end = std.math.add(u64, iterator.cd_zip_offset, iterator.cd_size) catch return error.InvalidZipLocalHeader;
    if (central_end > (try input.getSize()) or iterator.cd_record_count > 10) return error.InvalidZipLocalHeader;
    var name_buffer: [512]u8 = undefined;
    var local_name_buffer: [512]u8 = undefined;
    while (try iterator.next()) |entry| {
        if (entry.filename_len > name_buffer.len or entry.filename_len == 0) return error.UnsafeArchivePath;
        if (entry.file_offset > iterator.cd_zip_offset or entry.compressed_size > iterator.cd_zip_offset) return error.InvalidZipLocalHeader;
        try input.seekTo(entry.header_zip_offset);
        const header = try input.interface.takeStruct(std.zip.CentralDirectoryFileHeader, .little);
        const name = name_buffer[0..entry.filename_len];
        try input.interface.readSliceAll(name);
        const unix_type = (header.external_file_attributes >> 16) & 0xf000;
        const directory = std.mem.endsWith(u8, name, "/");
        // Unix modes are meaningful even in an archive destined for Windows.
        // Reparse points, symlinks, devices, FIFOs and sockets are never files.
        if (header.external_file_attributes & 0x400 != 0 or
            (unix_type != 0 and unix_type != (if (directory) @as(u32, 0x4000) else @as(u32, 0x8000)))) return error.ArchiveLinkNotAllowed;
        if (!directory and header.external_file_attributes & 0x10 != 0) return error.InvalidArchiveDirectory;
        const index = try manifest.accept(name, directory, entry.uncompressed_size);
        switch (entry.compression_method) {
            .store, .deflate => {},
            else => return error.UnsupportedCompressionMethod,
        }
        try input.seekTo(entry.file_offset);
        const local = try input.interface.takeStruct(std.zip.LocalFileHeader, .little);
        if (!std.mem.eql(u8, &local.signature, &std.zip.local_file_header_sig) or
            local.filename_len != entry.filename_len or local.compression_method != entry.compression_method or
            @as(u16, @bitCast(local.flags)) != @as(u16, @bitCast(entry.flags)) or
            (local.crc32 != 0 and local.crc32 != entry.crc32) or
            (local.compressed_size != 0 and local.compressed_size != entry.compressed_size) or
            (local.uncompressed_size != 0 and local.uncompressed_size != entry.uncompressed_size)) return error.InvalidZipLocalHeader;
        const local_name = local_name_buffer[0..local.filename_len];
        try input.interface.readSliceAll(local_name);
        if (!std.mem.eql(u8, name, local_name)) return error.InvalidZipLocalHeader;
        const data_offset = std.math.add(u64, entry.file_offset, @as(u64, @sizeOf(std.zip.LocalFileHeader)) + local.filename_len + local.extra_len) catch return error.InvalidZipLocalHeader;
        const data_end = std.math.add(u64, data_offset, entry.compressed_size) catch return error.InvalidZipLocalHeader;
        if (data_end > iterator.cd_zip_offset) return error.InvalidZipLocalHeader;
        try input.seekTo(data_offset);
        if (directory) {
            if (entry.crc32 != 0) return error.InvalidArchiveDirectory;
            if (entry.compression_method == .store) {
                if (entry.compressed_size != 0) return error.InvalidArchiveDirectory;
            } else {
                var compressed_buffer: [8192]u8 = undefined;
                var limited = input.interface.limited(.limited64(entry.compressed_size), &compressed_buffer);
                var window: [std.compress.flate.max_window_len]u8 = undefined;
                var decoder: std.compress.flate.Decompress = .init(&limited.interface, .raw, &window);
                var extra: [1]u8 = undefined;
                if (try decoder.reader.readSliceShort(&extra) != 0 or limited.remaining != .nothing or limited.interface.bufferedLen() != 0) return error.InvalidArchiveDirectory;
            }
            continue;
        }
        const member_index = index orelse continue;
        const file = try createMember(stage, manifest.path(member_index), member_index);
        defer file.close(io_mod.getIo());
        var compressed_buffer: [8192]u8 = undefined;
        var limited = input.interface.limited(.limited64(entry.compressed_size), &compressed_buffer);
        if (entry.compression_method == .store) {
            if (entry.compressed_size != entry.uncompressed_size) return error.InvalidZipLocalHeader;
            try copyMember(&limited.interface, file, entry.uncompressed_size, entry.crc32);
        } else {
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var decoder: std.compress.flate.Decompress = .init(&limited.interface, .raw, &window);
            try copyMember(&decoder.reader, file, entry.uncompressed_size, entry.crc32);
            var extra: [1]u8 = undefined;
            if (try decoder.reader.readSliceShort(&extra) != 0) return error.InvalidArchiveMemberSize;
        }
        if (limited.remaining != .nothing or limited.interface.bufferedLen() != 0) return error.InvalidZipLocalHeader;
    }
}

fn createMember(stage: std.Io.Dir, name: []const u8, index: usize) !std.Io.File {
    const io = io_mod.getIo();
    if (std.fs.path.dirname(name)) |parent| try stage.createDirPath(io, parent);
    const permissions: std.Io.File.Permissions = if (comptime builtin.os.tag == .windows)
        .default_file
    else
        .fromMode(if (index == 3 or index >= 4) 0o644 else 0o755);
    const file = try stage.createFile(io, name, .{ .exclusive = true, .permissions = permissions });
    errdefer file.close(io);
    try file.setPermissions(io, permissions);
    return file;
}

fn copyMember(reader: *std.Io.Reader, file: std.Io.File, size: u64, expected_crc: ?u32) !void {
    var remaining = size;
    var crc: std.hash.Crc32 = .init();
    var buffer: [64 * 1024]u8 = undefined;
    while (remaining != 0) {
        const bytes = buffer[0..@min(remaining, buffer.len)];
        try reader.readSliceAll(bytes);
        if (expected_crc != null) crc.update(bytes);
        try file.writeStreamingAll(io_mod.getIo(), bytes);
        remaining -= bytes.len;
    }
    if (expected_crc) |expected| if (crc.final() != expected) return error.ZipChecksumMismatch;
    try io_mod.syncFile(file);
}

fn validateExecutable(stage: std.Io.Dir, name: []const u8, target: []const u8) !void {
    const io = io_mod.getIo();
    const file = try io_mod.openFileNoFollow(stage, name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size < 64) return error.InvalidExecutable;
    var header: [64]u8 = undefined;
    if (try file.readPositionalAll(io, &header, 0) != header.len) return error.InvalidExecutable;
    if (std.mem.eql(u8, target, "x86_64-windows-gnu")) {
        if (!std.mem.eql(u8, header[0..2], "MZ")) return error.InvalidExecutable;
        const offset = std.mem.readInt(u32, header[60..64], .little);
        if (offset > stat.size - 26) return error.InvalidExecutable;
        var pe: [6]u8 = undefined;
        if (try file.readPositionalAll(io, &pe, offset) != pe.len or
            !std.mem.eql(u8, pe[0..4], "PE\x00\x00") or std.mem.readInt(u16, pe[4..6], .little) != 0x8664) return error.InvalidExecutable;
    } else if (std.mem.eql(u8, target, "aarch64-macos")) {
        if (!std.mem.eql(u8, header[0..4], "\xcf\xfa\xed\xfe") or std.mem.readInt(u32, header[4..8], .little) != 0x100000c) return error.InvalidExecutable;
    } else {
        const architecture: u16 = if (std.mem.startsWith(u8, target, "aarch64")) 183 else 62;
        if (!std.mem.eql(u8, header[0..6], "\x7fELF\x02\x01") or std.mem.readInt(u16, header[18..20], .little) != architecture) return error.InvalidExecutable;
    }
}

// Release packaging emits a small XML dictionary. Parse that grammar rather
// than searching for identity substrings (which accepts comments and duplicates).
// No entities, external definitions, nested objects or binary plists are used by
// the publisher; rejecting them also avoids any XML entity expansion surface.
fn validatePlist(data: []const u8) !void {
    var xml: PlistXml = .{ .remaining = data };
    xml.space();
    if (std.mem.startsWith(u8, xml.remaining, "<?xml ")) {
        try xml.take("<?xml version=\"1.0\" encoding=\"UTF-8\"?>");
    }
    xml.space();
    if (std.mem.startsWith(u8, xml.remaining, "<!DOCTYPE")) {
        try xml.take("<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">");
    }
    try xml.take("<plist version=\"1.0\">");
    try xml.take("<dict>");
    var seen: u8 = 0;
    while (true) {
        xml.space();
        if (std.mem.startsWith(u8, xml.remaining, "</dict>")) break;
        const key = try xml.text("<key>", "</key>");
        const keys = [_][]const u8{ "CFBundleIdentifier", "CFBundleExecutable", "CFBundlePackageType", "LSUIElement", "CFBundleName", "LSMinimumSystemVersion" };
        var index: ?usize = null;
        for (keys, 0..) |known, i| if (std.mem.eql(u8, key, known)) {
            index = i;
            break;
        };
        const i = index orelse return error.InvalidBundlePlist;
        const bit = @as(u8, 1) << @intCast(i);
        if (seen & bit != 0) return error.InvalidBundlePlist;
        seen |= bit;
        if (i == 3) {
            try xml.take("<true/>");
        } else {
            const value = try xml.text("<string>", "</string>");
            const expected: ?[]const u8 = switch (i) {
                0 => "cc.reirin.computer",
                1 => "reirin-computer",
                2 => "APPL",
                else => null,
            };
            if (expected) |identity| if (!std.mem.eql(u8, value, identity)) return error.InvalidBundlePlist;
        }
    }
    try xml.take("</dict>");
    try xml.take("</plist>");
    xml.space();
    if (seen & 0x0f != 0x0f or xml.remaining.len != 0) return error.InvalidBundlePlist;
}

const PlistXml = struct {
    remaining: []const u8,

    fn space(self: *PlistXml) void {
        self.remaining = std.mem.trimStart(u8, self.remaining, " \t\r\n");
    }

    fn take(self: *PlistXml, token: []const u8) !void {
        self.space();
        if (!std.mem.startsWith(u8, self.remaining, token)) return error.InvalidBundlePlist;
        self.remaining = self.remaining[token.len..];
    }

    fn text(self: *PlistXml, open: []const u8, close: []const u8) ![]const u8 {
        try self.take(open);
        const end = std.mem.find(u8, self.remaining, close) orelse return error.InvalidBundlePlist;
        const value = self.remaining[0..end];
        if (std.mem.findAny(u8, value, "<&\x00") != null) return error.InvalidBundlePlist;
        self.remaining = self.remaining[end + close.len ..];
        return value;
    }
};

const TestMember = struct {
    name: []const u8,
    data: []const u8 = "",
    link: ?[]const u8 = null,
    directory: bool = false,
    deflate: bool = false,
    declared_size: ?u64 = null,
};

fn testTar(dir: std.Io.Dir, members: []const TestMember) !std.Io.File {
    const io = io_mod.getIo();
    const file = try dir.createFile(io, "archive.tar.gz", .{ .read = true });
    errdefer file.close(io);
    var output_buffer: [8192]u8 = undefined;
    var output = file.writer(io, &output_buffer);
    var compression_buffer: [std.compress.flate.max_window_len]u8 = undefined;
    var compression = try std.compress.flate.Compress.init(&output.interface, &compression_buffer, .gzip, .fastest);
    var tar: std.tar.Writer = .{ .underlying_writer = &compression.writer };
    for (members) |member| {
        if (member.link) |link| {
            try tar.writeLink(member.name, link, .{});
        } else if (member.directory) {
            try tar.writeDir(member.name, .{});
        } else if (member.declared_size) |size| {
            var header: std.tar.Writer.Header = .init(.regular);
            try header.setPath("", member.name);
            try header.setSize(size);
            try header.write(&compression.writer);
        } else {
            try tar.writeFileBytes(member.name, member.data, .{});
        }
    }
    try tar.finishPedantically();
    try compression.finish();
    try output.end();
    return file;
}

fn testElf(architecture: u16) [64]u8 {
    var bytes: [64]u8 = @splat(0);
    @memcpy(bytes[0..6], "\x7fELF\x02\x01");
    std.mem.writeInt(u16, bytes[18..20], architecture, .little);
    return bytes;
}

const test_plist = "<plist version=\"1.0\"><dict>" ++
    "<key>CFBundleIdentifier</key><string>cc.reirin.computer</string>" ++
    "<key>CFBundleExecutable</key><string>reirin-computer</string>" ++
    "<key>CFBundlePackageType</key><string>APPL</string>" ++
    "<key>LSUIElement</key><true/></dict></plist>";

test "update archive extracts both binaries, skips reirin-mcp, and accepts legal members from file start" {
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
    defer stage.close(io_mod.getIo());
    const elf = testElf(62);
    const file = try testTar(tmp.dir, &.{
        .{ .name = "reirin", .data = &elf },
        .{ .name = "reirin-computer", .data = &elf },
        .{ .name = "reirin-mcp", .data = &elf },
        .{ .name = "LICENSE", .data = "license" },
        .{ .name = "THIRD_PARTY_NOTICES.md", .data = "notices" },
    });
    defer file.close(io_mod.getIo());
    var read_buffer: [32]u8 = undefined;
    var consumed = file.readerStreaming(io_mod.getIo(), &read_buffer);
    _ = try consumed.interface.discardRemaining();
    try extract(std.testing.allocator, file, stage, "x86_64-linux-gnu");
    for ([_][]const u8{ "reirin", "reirin-computer" }) |name| {
        var bytes: [64]u8 = undefined;
        try std.testing.expectEqualSlices(u8, &elf, try stage.readFile(io_mod.getIo(), name, &bytes));
    }
    try std.testing.expectError(error.FileNotFound, stage.statFile(io_mod.getIo(), "reirin-mcp", .{}));
}

test "update archive rejects traversal symlinks unexpected members and duplicates" {
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const elf = testElf(62);
    for ([_]struct { member: TestMember, expected: anyerror }{
        .{ .member = .{ .name = "../outside", .data = &elf }, .expected = error.UnsafeArchivePath },
        .{ .member = .{ .name = "/outside", .data = &elf }, .expected = error.UnsafeArchivePath },
        .{ .member = .{ .name = "reirin", .link = "../outside" }, .expected = error.ArchiveLinkNotAllowed },
        .{ .member = .{ .name = "unexpected", .data = &elf }, .expected = error.UnexpectedArchiveMember },
        .{ .member = .{ .name = "reirin-computer", .data = &elf }, .expected = error.DuplicateArchiveMember },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
        defer stage.close(io_mod.getIo());
        const file = try testTar(tmp.dir, &.{ case.member, .{ .name = "reirin", .data = &elf }, .{ .name = "reirin-computer", .data = &elf } });
        defer file.close(io_mod.getIo());
        try std.testing.expectError(case.expected, extract(std.testing.allocator, file, stage, "x86_64-linux-gnu"));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "outside", .{}));
    }
}

test "update archive requires companion and target executable headers" {
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    for ([_]bool{ false, true }) |wrong_header| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
        defer stage.close(io_mod.getIo());
        const elf = testElf(if (wrong_header) 183 else 62);
        const members = [_]TestMember{ .{ .name = "reirin", .data = &elf }, .{ .name = "reirin-computer", .data = &elf } };
        const file = try testTar(tmp.dir, members[0..if (wrong_header) @as(usize, 2) else 1]);
        defer file.close(io_mod.getIo());
        try std.testing.expectError(if (wrong_header) error.InvalidExecutable else error.MissingArchiveMember, extract(std.testing.allocator, file, stage, "x86_64-linux-gnu"));
    }
}

test "update archive requires validated macOS bundle metadata" {
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var macho: [64]u8 = @splat(0);
    @memcpy(macho[0..4], "\xcf\xfa\xed\xfe");
    std.mem.writeInt(u32, macho[4..8], 0x100000c, .little);
    for ([_][]const u8{
        test_plist,
        "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>bad</string></dict></plist>",
        "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>cc.reirin.computer</string>" ++ test_plist,
        "<!--" ++ test_plist ++ "-->",
    }) |plist| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
        defer stage.close(io_mod.getIo());
        const file = try testTar(tmp.dir, &.{
            .{ .name = bundle, .directory = true },
            .{ .name = bundle ++ "/Contents", .directory = true },
            .{ .name = bundle ++ "/Contents/MacOS", .directory = true },
            .{ .name = "reirin", .data = &macho },
            .{ .name = "reirin-computer", .data = &macho },
            .{ .name = bundle_executable, .data = &macho },
            .{ .name = bundle_plist, .data = plist },
        });
        defer file.close(io_mod.getIo());
        if (std.mem.eql(u8, plist, test_plist)) {
            try extract(std.testing.allocator, file, stage, "aarch64-macos");
        } else {
            try std.testing.expectError(error.InvalidBundlePlist, extract(std.testing.allocator, file, stage, "aarch64-macos"));
        }
    }
}

fn testZip(dir: std.Io.Dir, members: []const TestMember, bad_crc: bool) !std.Io.File {
    const io = io_mod.getIo();
    const file = try dir.createFile(io, "archive.zip", .{ .read = true });
    errdefer file.close(io);
    var buffer: [8192]u8 = undefined;
    var output = file.writer(io, &buffer);
    var headers: [16]std.zip.CentralDirectoryFileHeader = undefined;
    var offset: u32 = 0;
    std.debug.assert(members.len <= headers.len);
    for (members, 0..) |member, index| {
        const plain = member.link orelse member.data;
        var compressed: [512]u8 = undefined;
        const data = if (member.deflate) blk: {
            // One final stored DEFLATE block is a real raw DEFLATE stream.
            std.debug.assert(plain.len <= compressed.len - 5);
            compressed[0] = 1;
            const size: u16 = @intCast(plain.len);
            std.mem.writeInt(u16, compressed[1..3], size, .little);
            std.mem.writeInt(u16, compressed[3..5], ~size, .little);
            @memcpy(compressed[5..][0..plain.len], plain);
            break :blk compressed[0 .. plain.len + 5];
        } else plain;
        const method: std.zip.CompressionMethod = if (member.deflate) .deflate else .store;
        const crc = std.hash.Crc32.hash(plain) ^ @as(u32, if (bad_crc) 1 else 0);
        const local: std.zip.LocalFileHeader = .{
            .signature = std.zip.local_file_header_sig,
            .version_needed_to_extract = 20,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = method,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = crc,
            .compressed_size = @intCast(data.len),
            .uncompressed_size = @intCast(member.declared_size orelse plain.len),
            .filename_len = @intCast(member.name.len),
            .extra_len = 0,
        };
        try output.interface.writeStruct(local, .little);
        try output.interface.writeAll(member.name);
        try output.interface.writeAll(data);
        headers[index] = .{
            .signature = std.zip.central_file_header_sig,
            .version_made_by = (3 << 8) | 20,
            .version_needed_to_extract = 20,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = method,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = crc,
            .compressed_size = @intCast(data.len),
            .uncompressed_size = @intCast(member.declared_size orelse plain.len),
            .filename_len = @intCast(member.name.len),
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = @as(u32, if (member.link != null) 0o120777 else 0o100755) << 16,
            .local_file_header_offset = offset,
        };
        offset += @intCast(@sizeOf(std.zip.LocalFileHeader) + member.name.len + data.len);
    }
    const central_offset = offset;
    for (members, headers[0..members.len]) |member, header| {
        try output.interface.writeStruct(header, .little);
        try output.interface.writeAll(member.name);
        offset += @intCast(@sizeOf(std.zip.CentralDirectoryFileHeader) + member.name.len);
    }
    const end: std.zip.EndRecord = .{
        .signature = std.zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(members.len),
        .record_count_total = @intCast(members.len),
        .central_directory_size = offset - central_offset,
        .central_directory_offset = central_offset,
        .comment_len = 0,
    };
    try output.interface.writeStruct(end, .little);
    try output.end();
    return file;
}

fn testPe() [128]u8 {
    var bytes: [128]u8 = @splat(0);
    @memcpy(bytes[0..2], "MZ");
    std.mem.writeInt(u32, bytes[60..64], 64, .little);
    @memcpy(bytes[64..68], "PE\x00\x00");
    std.mem.writeInt(u16, bytes[68..70], 0x8664, .little);
    return bytes;
}

test "update archive extracts Windows executables and verifies ZIP checksums" {
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    for ([_]struct { bad_crc: bool, deflate: bool }{
        .{ .bad_crc = false, .deflate = false },
        .{ .bad_crc = true, .deflate = false },
        .{ .bad_crc = false, .deflate = true },
        .{ .bad_crc = true, .deflate = true },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
        defer stage.close(io_mod.getIo());
        const pe = testPe();
        const file = try testZip(tmp.dir, &.{
            .{ .name = "reirin.exe", .data = &pe, .deflate = case.deflate },
            .{ .name = "reirin-mcp.exe", .data = &pe, .deflate = case.deflate },
            .{ .name = "reirin-computer.exe", .data = &pe, .deflate = case.deflate },
        }, case.bad_crc);
        defer file.close(io_mod.getIo());
        if (case.bad_crc) {
            try std.testing.expectError(error.ZipChecksumMismatch, extract(std.testing.allocator, file, stage, "x86_64-windows-gnu"));
        } else {
            try extract(std.testing.allocator, file, stage, "x86_64-windows-gnu");
            for ([_][]const u8{ "reirin.exe", "reirin-computer.exe" }) |name| {
                var bytes: [128]u8 = undefined;
                try std.testing.expectEqualSlices(u8, &pe, try stage.readFile(io_mod.getIo(), name, &bytes));
            }
        }
    }
}

test "update archive rejects ZIP traversal symlinks unexpected and duplicate members" {
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const pe = testPe();
    for ([_]struct { member: TestMember, expected: anyerror }{
        .{ .member = .{ .name = "../outside.exe", .data = &pe }, .expected = error.UnsafeArchivePath },
        .{ .member = .{ .name = "..\\outside.exe", .data = &pe }, .expected = error.UnsafeArchivePath },
        .{ .member = .{ .name = "C:outside.exe", .data = &pe }, .expected = error.UnsafeArchivePath },
        .{ .member = .{ .name = "reirin.exe", .link = "outside.exe" }, .expected = error.ArchiveLinkNotAllowed },
        .{ .member = .{ .name = "unexpected.exe", .data = &pe }, .expected = error.UnexpectedArchiveMember },
        .{ .member = .{ .name = "reirin-computer.exe", .data = &pe }, .expected = error.DuplicateArchiveMember },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
        defer stage.close(io_mod.getIo());
        const file = try testZip(tmp.dir, &.{ case.member, .{ .name = "reirin.exe", .data = &pe }, .{ .name = "reirin-computer.exe", .data = &pe } }, false);
        defer file.close(io_mod.getIo());
        try std.testing.expectError(case.expected, extract(std.testing.allocator, file, stage, "x86_64-windows-gnu"));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "outside.exe", .{}));
    }
}

test "update archive refuses oversized executables and legal members before writing" {
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    for ([_]bool{ false, true }) |zip| {
        for ([_]bool{ false, true }) |legal| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
            defer stage.close(io_mod.getIo());
            const name = if (legal) "LICENSE" else if (zip) "reirin.exe" else "reirin";
            const member: TestMember = .{ .name = name, .declared_size = (if (legal) @as(u64, 1024 * 1024) else 512 * 1024 * 1024) + 1 };
            const file = if (zip) try testZip(tmp.dir, &.{member}, false) else try testTar(tmp.dir, &.{member});
            defer file.close(io_mod.getIo());
            try std.testing.expectError(error.InvalidArchiveMemberSize, extract(std.testing.allocator, file, stage, if (zip) "x86_64-windows-gnu" else "x86_64-linux-gnu"));
            try std.testing.expectError(error.FileNotFound, stage.statFile(io_mod.getIo(), name, .{}));
        }
    }
}
