const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const cancel_wait = @import("../shared/cancel_wait.zig");
const file_picker_path = @import("../input/file_picker_path.zig");
const builtin = @import("builtin");
const telemetry = @import("../telemetry/telemetry.zig");
const display_width = @import("../shared/display_width.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const pathing = @import("../workspace/pathing.zig");
const test_env = @import("../shared/test_env.zig");
const i18n = @import("../i18n/i18n.zig");
const test_tier = @import("test_tier");
const localized_text = @import("../i18n/localized_text.zig");

pub const max_image_bytes: usize = 20 * 1024 * 1024;
const max_encoded_image_bytes: usize = 5 * 1024 * 1024;
pub const image_too_large_notice = "image exceeds the 20 MiB limit";
pub const image_preparation_failed_notice = "Unable to prepare this image for upload. Use a smaller image.";
const Sha256 = std.crypto.hash.sha2.Sha256;
const snapshot_digest_hex_len = Sha256.digest_length * 2;
const transfer_buffer_bytes = 64 * 1024;
const image_normalization_timeout = std.Io.Clock.Duration{
    .clock = .awake,
    .raw = .fromSeconds(5),
};

pub fn findById(
    attachments: []const types.ImageAttachment,
    id: usize,
) ?types.ImageAttachment {
    for (attachments) |attachment| {
        if (attachment.id == id) return attachment;
    }
    return null;
}

pub fn projectOffsetThroughPlaceholderRewrite(
    source_tokens: []const entity_spans.ImageTokenSpan,
    target_tokens: []const entity_spans.ImageTokenSpan,
    source_len: usize,
    raw_offset: usize,
) ?usize {
    if (source_tokens.len != target_tokens.len or raw_offset > source_len) return null;

    var source_cursor: usize = 0;
    var target_cursor: usize = 0;
    for (source_tokens, target_tokens) |source, target| {
        if (!source.span.isValid(source_len) or
            source.span.raw_start < source_cursor or
            target.span.raw_start < target_cursor or
            target.span.raw_start >= target.span.raw_end)
        {
            return null;
        }
        if (raw_offset <= source.span.raw_start) {
            return std.math.add(
                usize,
                target_cursor,
                raw_offset - source_cursor,
            ) catch null;
        }
        if (raw_offset < source.span.raw_end) return null;

        target_cursor = std.math.add(
            usize,
            target_cursor,
            source.span.raw_start - source_cursor,
        ) catch return null;
        target_cursor = std.math.add(
            usize,
            target_cursor,
            target.span.raw_end - target.span.raw_start,
        ) catch return null;
        source_cursor = source.span.raw_end;
    }
    return std.math.add(
        usize,
        target_cursor,
        raw_offset - source_cursor,
    ) catch null;
}

test "image placeholder rewrite projects boundaries and rejects interiors" {
    const source = [_]entity_spans.ImageTokenSpan{.{
        .id = 8,
        .span = .{ .raw_start = 3, .raw_end = 13 },
    }};
    const target = [_]entity_spans.ImageTokenSpan{.{
        .id = 100,
        .span = .{ .raw_start = 3, .raw_end = 15 },
    }};

    try std.testing.expectEqual(
        @as(?usize, 3),
        projectOffsetThroughPlaceholderRewrite(&source, &target, 20, 3),
    );
    try std.testing.expect(
        projectOffsetThroughPlaceholderRewrite(&source, &target, 20, 8) == null,
    );
    try std.testing.expectEqual(
        @as(?usize, 15),
        projectOffsetThroughPlaceholderRewrite(&source, &target, 20, 13),
    );
    try std.testing.expectEqual(
        @as(?usize, 22),
        projectOffsetThroughPlaceholderRewrite(&source, &target, 20, 20),
    );
}

/// The source covers consumed path syntax, not its outside punctuation. Both
/// ranges are byte offsets; later placeholder-ID changes never mutate this map.
pub const InlineImageEdit = struct {
    source: entity_spans.Span,
    output: entity_spans.Span,
    id: usize,
};

pub const ExtractedInlineImages = struct {
    text: []u8,
    images: []types.ImageAttachment,
    edits: []InlineImageEdit,

    pub fn deinit(self: ExtractedInlineImages, alloc: std.mem.Allocator) void {
        mem_utils.free(alloc, self.text);
        types.freeImageAttachmentSlice(alloc, self.images);
        mem_utils.free(alloc, self.edits);
    }

    pub fn discard(self: ExtractedInlineImages, alloc: std.mem.Allocator) void {
        mem_utils.free(alloc, self.text);
        discardImageAttachmentSlice(alloc, self.images);
        mem_utils.free(alloc, self.edits);
    }
};

const InlineImageReplacement = struct {
    source: entity_spans.Span,
    id: usize,
};

/// Pure byte transformation. The caller owns both returned allocations.
fn rewrite_inline_images(alloc: std.mem.Allocator, source: []const u8, replacements: []const InlineImageReplacement) !struct { text: []u8, edits: []InlineImageEdit } {
    const edits = try alloc.alloc(InlineImageEdit, replacements.len);
    errdefer mem_utils.free(alloc, edits);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var cursor: usize = 0;
    for (replacements, edits) |replacement, *edit| {
        try out.appendSlice(alloc, source[cursor..replacement.source.raw_start]);
        const start = out.items.len;
        var buffer: [64]u8 = undefined;
        try out.appendSlice(alloc, try formatImagePlaceholder(&buffer, replacement.id));
        edit.* = .{
            .source = replacement.source,
            .output = .{ .raw_start = start, .raw_end = out.items.len },
            .id = replacement.id,
        };
        cursor = replacement.source.raw_end;
    }
    try out.appendSlice(alloc, source[cursor..]);
    return .{ .text = try out.toOwnedSlice(alloc), .edits = edits };
}

/// Projects an existing entity through admitted edits. Consumed entities do not
/// survive. Edits borrow immutable source/output coordinates from extraction.
pub fn project_inline_image_span(source_len: usize, span: entity_spans.Span, edits: []const InlineImageEdit) ?entity_spans.Span {
    if (!span.isValid(source_len)) return null;
    var projected = span;
    var index = edits.len;
    while (index > 0) {
        index -= 1;
        const edit = edits[index];
        projected = entity_spans.afterDelete(projected, edit.source.raw_start, edit.source.raw_end) orelse return null;
        projected = entity_spans.afterInsert(projected, edit.source.raw_start, edit.output.raw_end - edit.output.raw_start) orelse return null;
    }
    return projected;
}

pub fn loadImageAttachment(alloc: std.mem.Allocator, path_input: []const u8) !types.ImageAttachment {
    const normalized_path = try normalizePathInput(alloc, path_input);
    defer mem_utils.free(alloc, normalized_path);

    const resolved_path = try io_mod.realpathAlloc(alloc, normalized_path);
    return loadResolvedImageAttachment(alloc, resolved_path);
}

pub fn loadUserImageAttachment(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    path_input: []const u8,
) !types.ImageAttachment {
    return loadUserImageAttachmentWithPolicy(alloc, workspace_root, path_input, null);
}

/// Hosts supply ordinary read authority before image headers or bytes are read.
/// Client-side user selection has no session authority and passes null.
pub fn loadUserImageAttachmentWithPolicy(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    path_input: []const u8,
    policy: ?@import("../workspace/checkpoint_policy.zig").Policy,
) !types.ImageAttachment {
    const normalized_path = try normalizePathInput(alloc, path_input);
    defer mem_utils.free(alloc, normalized_path);
    return load_user_image_literal(alloc, workspace_root, std.mem.trim(u8, normalized_path, " \t\r\n"), policy);
}

/// Reads a decoded path without changing filename bytes. Caller owns the result.
fn load_user_image_literal(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    path: []const u8,
    policy: ?@import("../workspace/checkpoint_policy.zig").Policy,
) !types.ImageAttachment {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const resolved_path = try pathing.resolve_workspace_or_external_literal_path(
        scratch_state.allocator(),
        workspace_root,
        path,
    );
    if (policy) |authority| try authority.require_read_path(alloc, resolved_path);
    const owned_path = try mem_utils.dupe(alloc, resolved_path);
    return loadResolvedImageAttachment(alloc, owned_path);
}

fn loadResolvedImageAttachment(
    alloc: std.mem.Allocator,
    resolved_path: []u8,
) !types.ImageAttachment {
    errdefer mem_utils.free(alloc, resolved_path);

    var header: [64]u8 = undefined;
    const bytes = try readImageHeaderBytes(resolved_path, &header);

    const media_type = try mem_utils.dupe(alloc, detectMediaTypeFromBytes(bytes) orelse return error.UnsupportedImageType);

    return .{
        .path = resolved_path,
        .media_type = media_type,
    };
}

pub fn createTempSnapshotDir(alloc: std.mem.Allocator) ![]u8 {
    const temp_root = try io_mod.realpathAlloc(alloc, io_mod.getenv("TMPDIR") orelse "/tmp");
    defer mem_utils.free(alloc, temp_root);
    for (0..16) |_| {
        var suffix: u64 = undefined;
        io_mod.getIo().random(std.mem.asBytes(&suffix));
        const path = try std.fmt.allocPrint(
            alloc,
            "{s}/reirin-image-snapshots-{x}",
            .{ temp_root, suffix },
        );
        errdefer mem_utils.free(alloc, path);
        std.Io.Dir.createDirAbsolute(
            io_mod.getIo(),
            path,
            io_mod.private_dir_permissions,
        ) catch |err| switch (err) {
            error.PathAlreadyExists => {
                mem_utils.free(alloc, path);
                continue;
            },
            else => return err,
        };
        return path;
    }
    return error.PathAlreadyExists;
}

pub fn cleanupSnapshotDir(path: []const u8) void {
    if (path.len == 0) return;
    const parent_path = std.fs.path.dirname(path) orelse return;
    const name = std.fs.path.basename(path);
    var parent = openDirectoryNoFollow(parent_path) catch |err| {
        telemetry.event(.err, "images", "snapshot_directory_cleanup_failed", .{}, "err={s}", .{@errorName(err)});
        return;
    };
    defer parent.close(io_mod.getIo());
    parent.deleteTree(io_mod.getIo(), name) catch |err| {
        telemetry.event(.err, "images", "snapshot_directory_cleanup_failed", .{}, "err={s}", .{@errorName(err)});
    };
}

pub const CaptureBudget = struct {
    cancel_flag: ?*std.atomic.Value(bool) = null,
    deadline: ?std.Io.Clock.Timestamp = null,
    test_hook: if (builtin.is_test) ?TestBudgetHook else void = if (builtin.is_test) null else {},

    pub fn check(self: CaptureBudget) !void {
        if (comptime builtin.is_test) {
            if (self.test_hook) |hook| try hook.check(hook.ctx);
        }
        if (self.cancel_flag) |flag| {
            if (flag.load(.seq_cst)) return error.Cancelled;
        }
        if (self.deadline) |deadline| {
            const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
            if (now.raw.nanoseconds >= deadline.raw.nanoseconds) return error.TimedOut;
        }
    }
};

pub const CaptureAdmissionResult = enum {
    captured,
    rejected,
};

fn captureRejectionNotice(err: anyerror) ?localized_text.LocalizedText {
    return switch (err) {
        error.ImageTooLarge => localized_text.text(.app_input, "image_too_large"),
        error.ImagePreparationFailed => localized_text.text(.cli, "ask_image_prepare"),
        else => null,
    };
}

pub fn captureImageAttachmentForAdmission(
    comptime App: type,
    app: *App,
    attachment: *types.ImageAttachment,
) !CaptureAdmissionResult {
    App.captureImageAttachment(app, attachment) catch |err| {
        const notice = captureRejectionNotice(err) orelse return err;
        if (comptime !@hasDecl(App, "writeDomainNotice")) return err;
        try app.writeDomainNotice(.{
            .topic = "images",
            .tone = .@"error",
            .body = notice,
        }, true);
        return .rejected;
    };
    return .captured;
}

pub fn captureImageAttachmentsForAdmission(
    comptime App: type,
    app: *App,
    attachments: []types.ImageAttachment,
) !CaptureAdmissionResult {
    var captured: usize = 0;
    errdefer {
        discardImageSnapshots(app.alloc, attachments[0..captured]);
    }
    for (attachments) |*attachment| {
        switch (try captureImageAttachmentForAdmission(App, app, attachment)) {
            .captured => captured += 1,
            .rejected => {
                discardImageSnapshots(app.alloc, attachments[0..captured]);
                return .rejected;
            },
        }
    }
    return .captured;
}

const TestBudgetHook = struct {
    ctx: *anyopaque,
    check: *const fn (*anyopaque) anyerror!void,
};

pub fn captureImageSnapshot(
    alloc: std.mem.Allocator,
    attachment: *types.ImageAttachment,
    snapshot_dir: []const u8,
) !void {
    return captureImageSnapshotWithBudget(alloc, attachment, snapshot_dir, .{});
}

pub fn captureImageSnapshotWithBudget(
    alloc: std.mem.Allocator,
    attachment: *types.ImageAttachment,
    snapshot_dir: []const u8,
    budget: CaptureBudget,
) !void {
    if (attachment.id == 0) return error.InvalidImageId;
    try budget.check();

    var source = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), attachment.path, .{});
    defer source.close(io_mod.getIo());
    const source_stat = try source.stat(io_mod.getIo());
    return captureImageSnapshotFromOpenFileWithBudget(
        alloc,
        attachment,
        snapshot_dir,
        budget,
        &source,
        source_stat,
    );
}

pub const VisionRegularFile = struct {
    file: std.Io.File,
    identity: file_mutation_contract.FileIdentity,

    pub fn close(self: *VisionRegularFile) void {
        self.file.close(io_mod.getIo());
        self.* = undefined;
    }
};

/// Opens a read-only image source without following the final symlink or
/// blocking on a special file. Hard-linked regular files remain valid inputs.
/// The caller owns the returned descriptor and must close it.
pub fn openVisionRegularFile(canonical_path: []const u8) !VisionRegularFile {
    if (!std.fs.path.isAbsolute(canonical_path)) return error.InvalidPath;

    const cwd = std.Io.Dir.cwd();
    const initial = cwd.statFile(io_mod.getIo(), canonical_path, .{
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.NotDir, error.SymLinkLoop => return error.NotRegularFile,
        else => return err,
    };
    if (initial.kind != .file) return error.NotRegularFile;

    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        var file = io_mod.openFileNoFollow(cwd, canonical_path, .{
            .mode = .read_only,
            .allow_directory = false,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.IsDir, error.SymLinkLoop, error.NotDir => return error.NotRegularFile,
            else => return err,
        };
        errdefer file.close(io_mod.getIo());
        const stat = try file.stat(io_mod.getIo());
        if (stat.kind != .file) return error.NotRegularFile;
        return .{
            .file = file,
            .identity = pathing.fileIdentity(
                try pathing.descriptorDevice(file.handle),
                stat,
            ),
        };
    }

    var flags: std.posix.O = .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    };
    if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;

    const fd = std.posix.openat(cwd.handle, canonical_path, flags, 0) catch |err| switch (err) {
        error.NoDevice, error.SymLinkLoop, error.NotDir => return error.NotRegularFile,
        else => return err,
    };
    var file = std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = true },
    };
    errdefer file.close(io_mod.getIo());
    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file) return error.NotRegularFile;
    const identity = pathing.fileIdentity(
        try pathing.descriptorDevice(file.handle),
        stat,
    );
    try io_mod.makeFileBlocking(&file);
    return .{ .file = file, .identity = identity };
}

pub fn captureBoundImageAttachment(
    alloc: std.mem.Allocator,
    canonical_path: []const u8,
    expected_identity: file_mutation_contract.FileIdentity,
    image_id: usize,
    snapshot_dir: []const u8,
    budget: CaptureBudget,
) !types.ImageAttachment {
    if (image_id == 0) return error.InvalidImageId;
    try budget.check();

    var source = openVisionRegularFile(canonical_path) catch |err| switch (err) {
        error.NotRegularFile => return error.ImageTargetChanged,
        else => return err,
    };
    defer source.close();
    if (!std.meta.eql(source.identity, expected_identity)) {
        return error.ImageTargetChanged;
    }
    const source_stat = try source.file.stat(io_mod.getIo());

    var attachment: types.ImageAttachment = blk: {
        const owned_path = try mem_utils.dupe(alloc, canonical_path);
        errdefer mem_utils.free(alloc, owned_path);
        break :blk .{
            .id = image_id,
            .path = owned_path,
            .media_type = try mem_utils.dupe(alloc, ""),
        };
    };
    errdefer discardImageAttachment(alloc, attachment);
    try captureImageSnapshotFromOpenFileWithBudget(
        alloc,
        &attachment,
        snapshot_dir,
        budget,
        &source.file,
        source_stat,
    );
    return attachment;
}

/// Captures caller-supplied image bytes into the immutable session snapshot
/// contract. The caller owns the returned attachment and must release it with
/// `types.freeImageAttachment` or `discardImageAttachment`.
pub fn captureInlineImageBytes(
    alloc: std.mem.Allocator,
    image_id: usize,
    declared_media_type: []const u8,
    bytes: []const u8,
    snapshot_dir: []const u8,
) !types.ImageAttachment {
    if (image_id == 0) return error.InvalidImageId;
    if (bytes.len == 0 or declared_media_type.len == 0) return error.UnsupportedImageType;
    if (bytes.len > max_image_bytes or !fitsEncodedLimit(bytes.len)) return error.ImageTooLarge;

    var snapshot_dir_handle = try openOrCreateSnapshotDirectoryNoFollow(snapshot_dir);
    defer snapshot_dir_handle.close(io_mod.getIo());
    var random_suffix: u64 = undefined;
    io_mod.getIo().random(std.mem.asBytes(&random_suffix));
    const source_name = try std.fmt.allocPrint(
        alloc,
        "image-{d}.acp-source.{x}",
        .{ image_id, random_suffix },
    );
    defer mem_utils.free(alloc, source_name);
    defer deleteSnapshotFile(snapshot_dir_handle, source_name, "capture_acp_source");

    {
        var source = try snapshot_dir_handle.createFile(
            io_mod.getIo(),
            source_name,
            .{
                .truncate = false,
                .exclusive = true,
                .permissions = io_mod.private_file_permissions,
                .resolve_beneath = true,
            },
        );
        defer source.close(io_mod.getIo());
        try source.writeStreamingAll(io_mod.getIo(), bytes);
        try io_mod.syncFile(source);
    }

    const source_path = try std.fs.path.join(alloc, &.{ snapshot_dir, source_name });
    defer mem_utils.free(alloc, source_path);
    const path = try mem_utils.dupe(alloc, source_path);
    const media_type = mem_utils.dupe(alloc, declared_media_type) catch |err| {
        mem_utils.free(alloc, path);
        return err;
    };
    var attachment = types.ImageAttachment{ .id = image_id, .path = path, .media_type = media_type };
    errdefer discardImageAttachment(alloc, attachment);
    try captureImageSnapshot(alloc, &attachment, snapshot_dir);
    if (!std.mem.eql(u8, attachment.media_type, declared_media_type)) {
        return error.ImageSnapshotMediaTypeMismatch;
    }

    const durable_path = try alloc.dupe(
        u8,
        attachment.snapshot_path orelse return error.MissingImageSnapshot,
    );
    mem_utils.free(alloc, attachment.path);
    attachment.path = durable_path;
    return attachment;
}

/// Captures caller-supplied image bytes for sessions without a filesystem
/// snapshot backend (libreirin kernel sessions on native and wasm). Applies the
/// same size, media-type, and digest validation as the filesystem capture,
/// but retains the decoded bytes on the attachment itself so request building
/// and checkpoint serialization never touch a filesystem.
/// The caller owns the returned attachment and must release it with
/// `types.freeImageAttachment` or `discardImageAttachment`.
pub fn captureInlineImageBytesInMemory(
    alloc: std.mem.Allocator,
    image_id: usize,
    declared_media_type: []const u8,
    bytes: []const u8,
) !types.ImageAttachment {
    if (image_id == 0) return error.InvalidImageId;
    if (bytes.len == 0 or declared_media_type.len == 0) return error.UnsupportedImageType;
    if (bytes.len > max_image_bytes or !fitsEncodedLimit(bytes.len)) return error.ImageTooLarge;
    const detected = detectMediaTypeFromBytes(bytes) orelse return error.UnsupportedImageType;
    if (!std.mem.eql(u8, detected, declared_media_type)) return error.ImageSnapshotMediaTypeMismatch;

    const owned_path = try std.fmt.allocPrint(alloc, inline_image_path_prefix ++ "{d}", .{image_id});
    errdefer mem_utils.free(alloc, owned_path);
    const owned_media_type = try mem_utils.dupe(alloc, declared_media_type);
    errdefer mem_utils.free(alloc, owned_media_type);
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    const digest_hex = try mem_utils.dupe(alloc, &std.fmt.bytesToHex(digest, .lower));
    errdefer mem_utils.free(alloc, digest_hex);
    const owned_bytes = try mem_utils.dupe(alloc, bytes);
    return .{
        .id = image_id,
        .path = owned_path,
        .media_type = owned_media_type,
        .snapshot_sha256 = digest_hex,
        .inline_data = owned_bytes,
    };
}

pub const inline_image_path_prefix = "inline://image-";

fn captureImageSnapshotFromOpenFileWithBudget(
    alloc: std.mem.Allocator,
    attachment: *types.ImageAttachment,
    snapshot_dir: []const u8,
    budget: CaptureBudget,
    source: *std.Io.File,
    source_stat: std.Io.File.Stat,
) !void {
    if (source_stat.kind != .file) return error.NotRegularFile;
    if (source_stat.size > max_image_bytes) return error.ImageTooLarge;

    var snapshot_dir_handle = try openOrCreateSnapshotDirectoryNoFollow(snapshot_dir);
    defer snapshot_dir_handle.close(io_mod.getIo());

    const source_temp_name = try std.fmt.allocPrint(
        alloc,
        "image-{d}.source.{d}",
        .{ attachment.id, io_mod.nanoTimestamp() },
    );
    defer mem_utils.free(alloc, source_temp_name);
    var cleanup_source_temp = true;
    defer if (cleanup_source_temp) {
        deleteSnapshotFile(snapshot_dir_handle, source_temp_name, "capture_source_temp");
    };

    const source_metadata = try streamSourceToFile(
        source,
        snapshot_dir_handle,
        source_temp_name,
        max_image_bytes,
        budget,
    );
    try budget.check();

    var selected_temp_name: []const u8 = source_temp_name;
    var metadata = source_metadata;
    var candidate_temp_name: ?[]u8 = null;
    defer if (candidate_temp_name) |name| mem_utils.free(alloc, name);
    var cleanup_candidate_temp = false;
    defer if (cleanup_candidate_temp) {
        deleteSnapshotFile(
            snapshot_dir_handle,
            candidate_temp_name.?,
            "capture_candidate_temp",
        );
    };

    if (!fitsEncodedLimit(source_metadata.size_bytes)) {
        if (comptime builtin.os.tag != .macos) return error.ImagePreparationFailed;

        var candidate_suffix: u64 = undefined;
        io_mod.getIo().random(std.mem.asBytes(&candidate_suffix));
        candidate_temp_name = try std.fmt.allocPrint(
            alloc,
            "image-{d}.candidate.{x}",
            .{ attachment.id, candidate_suffix },
        );
        cleanup_candidate_temp = true;
        var candidate_placeholder = try snapshot_dir_handle.createFile(
            io_mod.getIo(),
            candidate_temp_name.?,
            .{
                .truncate = false,
                .exclusive = true,
                .permissions = io_mod.private_file_permissions,
                .resolve_beneath = true,
            },
        );
        candidate_placeholder.close(io_mod.getIo());

        const source_temp_path = try std.fs.path.join(
            alloc,
            &.{ snapshot_dir, source_temp_name },
        );
        defer mem_utils.free(alloc, source_temp_path);
        const candidate_temp_path = try std.fs.path.join(
            alloc,
            &.{ snapshot_dir, candidate_temp_name.? },
        );
        defer mem_utils.free(alloc, candidate_temp_path);

        prepareImageCandidate(source_temp_path, candidate_temp_path, budget) catch |err| switch (err) {
            error.FileNotFound => return error.ImagePreparationFailed,
            else => return err,
        };
        metadata = try inspectImageCandidate(
            snapshot_dir_handle,
            candidate_temp_name.?,
            budget,
        );
        selected_temp_name = candidate_temp_name.?;
    }

    const media_type = try mem_utils.dupe(alloc, metadata.media_type);
    errdefer mem_utils.free(alloc, media_type);

    const final_name = try std.fmt.allocPrint(
        alloc,
        "image-{d}-{s}.bin",
        .{ attachment.id, metadata.digest_hex[0..16] },
    );
    defer mem_utils.free(alloc, final_name);
    const final_path = try std.fs.path.join(alloc, &.{ snapshot_dir, final_name });
    errdefer mem_utils.free(alloc, final_path);
    try budget.check();
    try snapshot_dir_handle.rename(
        selected_temp_name,
        snapshot_dir_handle,
        final_name,
        io_mod.getIo(),
    );
    if (std.mem.eql(u8, selected_temp_name, source_temp_name)) {
        cleanup_source_temp = false;
    } else {
        cleanup_candidate_temp = false;
    }
    errdefer {
        deleteSnapshotFile(snapshot_dir_handle, final_name, "capture_final");
    }

    try syncSnapshotDirectory(snapshot_dir_handle);
    try budget.check();
    const digest_hex = try mem_utils.dupe(alloc, &metadata.digest_hex);
    errdefer mem_utils.free(alloc, digest_hex);

    const old_snapshot_path = attachment.snapshot_path;
    const old_snapshot_sha256 = attachment.snapshot_sha256;
    const old_media_type = attachment.media_type;
    attachment.media_type = media_type;
    attachment.snapshot_path = final_path;
    attachment.snapshot_sha256 = digest_hex;

    mem_utils.free(alloc, old_media_type);
    if (old_snapshot_path) |old| {
        if (!std.mem.eql(u8, old, final_path)) deleteSnapshotPath(old, "replaced_snapshot");
        mem_utils.free(alloc, old);
    }
    if (old_snapshot_sha256) |old| mem_utils.free(alloc, old);
}

fn streamSourceToFile(
    source: *std.Io.File,
    destination_dir: std.Io.Dir,
    destination_name: []const u8,
    limit: usize,
    budget: CaptureBudget,
) !SnapshotMetadata {
    var destination = try destination_dir.createFile(
        io_mod.getIo(),
        destination_name,
        .{
            .truncate = false,
            .exclusive = true,
            .permissions = io_mod.private_file_permissions,
            .resolve_beneath = true,
        },
    );
    defer destination.close(io_mod.getIo());

    var hasher = Sha256.init(.{});
    var header: [64]u8 = undefined;
    var header_len: usize = 0;
    var read_buffer: [8192]u8 = undefined;
    var reader = source.readerStreaming(io_mod.getIo(), &read_buffer);
    var transfer_buffer: [transfer_buffer_bytes]u8 = undefined;
    var written: usize = 0;
    while (true) {
        try budget.check();
        const n = try reader.interface.readSliceShort(&transfer_buffer);
        if (n == 0) break;
        if (n > limit - written) return error.ImageTooLarge;
        const header_bytes = @min(n, header.len - header_len);
        @memcpy(header[header_len..][0..header_bytes], transfer_buffer[0..header_bytes]);
        header_len += header_bytes;
        hasher.update(transfer_buffer[0..n]);
        try destination.writeStreamingAll(io_mod.getIo(), transfer_buffer[0..n]);
        written += n;
    }
    try budget.check();
    try io_mod.syncFile(destination);

    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const media_type = detectMediaTypeFromBytes(header[0..header_len]) orelse
        return error.UnsupportedImageType;
    return .{
        .digest_hex = std.fmt.bytesToHex(digest, .lower),
        .media_type = media_type,
        .size_bytes = written,
    };
}

const SnapshotMetadata = struct {
    digest_hex: [snapshot_digest_hex_len]u8,
    media_type: []const u8,
    size_bytes: usize,
};

fn fitsEncodedLimit(raw_bytes: usize) bool {
    const rounded = std.math.add(usize, raw_bytes, 2) catch return false;
    const groups = @divTrunc(rounded, 3);
    const encoded_bytes = std.math.mul(usize, groups, 4) catch return false;
    return encoded_bytes <= max_encoded_image_bytes;
}

const ImageNormalizerEvent = union(enum) {
    wait: anyerror!std.process.Child.Term,
    timeout: anyerror!void,
    cancelled: anyerror!void,
};

fn waitForImageNormalizerChild(child: *std.process.Child) anyerror!std.process.Child.Term {
    return child.wait(io_mod.getIo());
}

fn waitForImageNormalizerTimeout(deadline: std.Io.Clock.Timestamp) anyerror!void {
    return std.Io.Timeout.sleep(.{ .deadline = deadline }, io_mod.getIo());
}

fn waitForImageNormalizer(
    child: *std.process.Child,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: ?*const std.atomic.Value(bool),
) !std.process.Child.Term {
    var select_buffer: [3]ImageNormalizerEvent = undefined;
    var select: std.Io.Select(ImageNormalizerEvent) = .init(
        io_mod.getIo(),
        &select_buffer,
    );
    select.concurrent(.wait, waitForImageNormalizerChild, .{child}) catch |err|
        return err;
    select.concurrent(
        .timeout,
        waitForImageNormalizerTimeout,
        .{deadline},
    ) catch |err| {
        select.cancelDiscard();
        return err;
    };
    if (cancel_flag) |flag| {
        select.concurrent(
            .cancelled,
            cancel_wait.waitForCancellation,
            .{flag},
        ) catch |err| {
            select.cancelDiscard();
            return err;
        };
    }

    const event = select.await() catch |err| {
        select.cancelDiscard();
        return err;
    };
    return switch (event) {
        .wait => |result| blk: {
            select.cancelDiscard();
            break :blk result catch |err| return err;
        },
        .timeout => |result| {
            result catch |err| {
                select.cancelDiscard();
                return err;
            };
            select.cancelDiscard();
            return error.TimedOut;
        },
        .cancelled => |result| {
            result catch |err| {
                select.cancelDiscard();
                return err;
            };
            select.cancelDiscard();
            return error.Cancelled;
        },
    };
}

fn runImageNormalizerProcess(
    argv: []const []const u8,
    budget: CaptureBudget,
) !void {
    try budget.check();
    var child = try std.process.spawn(io_mod.getIo(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io_mod.getIo());

    const deadline = budget.deadline orelse
        std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), image_normalization_timeout);
    const term = try waitForImageNormalizer(&child, deadline, budget.cancel_flag);
    switch (term) {
        .exited => |code| if (code != 0) return error.ImagePreparationFailed,
        .signal, .stopped, .unknown => return error.ImagePreparationFailed,
    }
}

fn prepareImageCandidate(
    source_path: []const u8,
    candidate_path: []const u8,
    budget: CaptureBudget,
) !void {
    const argv = [_][]const u8{
        "/usr/bin/sips",
        "-s",
        "format",
        "jpeg",
        "-s",
        "formatOptions",
        "85",
        "-Z",
        "2000",
        source_path,
        "--out",
        candidate_path,
    };
    try runImageNormalizerProcess(&argv, budget);
}

fn inspectImageCandidate(
    snapshot_dir: std.Io.Dir,
    candidate_name: []const u8,
    budget: CaptureBudget,
) !SnapshotMetadata {
    try budget.check();
    var candidate = io_mod.openFileNoFollow(snapshot_dir, candidate_name, .{
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound, error.IsDir, error.NotDir, error.SymLinkLoop => return error.ImagePreparationFailed,
        else => return err,
    };
    defer candidate.close(io_mod.getIo());
    const stat = try candidate.stat(io_mod.getIo());
    if (stat.kind != .file or stat.nlink != 1) return error.ImagePreparationFailed;
    const size_bytes = std.math.cast(usize, stat.size) orelse
        return error.ImagePreparationFailed;
    if (size_bytes > max_image_bytes or !fitsEncodedLimit(size_bytes)) {
        return error.ImagePreparationFailed;
    }

    var hasher = Sha256.init(.{});
    var header: [64]u8 = undefined;
    var header_len: usize = 0;
    var read_buffer: [8192]u8 = undefined;
    var reader = candidate.readerStreaming(io_mod.getIo(), &read_buffer);
    var transfer_buffer: [transfer_buffer_bytes]u8 = undefined;
    var read_bytes: usize = 0;
    while (true) {
        try budget.check();
        const n = try reader.interface.readSliceShort(&transfer_buffer);
        if (n == 0) break;
        if (n > max_image_bytes - read_bytes) return error.ImagePreparationFailed;
        const header_bytes = @min(n, header.len - header_len);
        @memcpy(header[header_len..][0..header_bytes], transfer_buffer[0..header_bytes]);
        header_len += header_bytes;
        hasher.update(transfer_buffer[0..n]);
        read_bytes += n;
    }
    if (read_bytes != size_bytes or !fitsEncodedLimit(read_bytes)) {
        return error.ImagePreparationFailed;
    }

    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const media_type = detectMediaTypeFromBytes(header[0..header_len]) orelse
        return error.ImagePreparationFailed;
    return .{
        .digest_hex = std.fmt.bytesToHex(digest, .lower),
        .media_type = media_type,
        .size_bytes = read_bytes,
    };
}

fn syncSnapshotDirectory(snapshot_dir: std.Io.Dir) !void {
    io_mod.syncVerifiedDir(snapshot_dir) catch |err| switch (err) {
        error.OperationUnsupported => {},
        else => return err,
    };
}

fn deleteSnapshotFile(dir: std.Io.Dir, name: []const u8, reason: []const u8) void {
    dir.deleteFile(io_mod.getIo(), name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => telemetry.event(.err, "images", "snapshot_cleanup_failed", .{}, "reason={s} err={s}", .{ reason, @errorName(err) }),
    };
}

fn deleteSnapshotPath(path: []const u8, reason: []const u8) void {
    const parent_path = std.fs.path.dirname(path) orelse {
        telemetry.event(.err, "images", "snapshot_cleanup_failed", .{}, "reason={s} err=ImageSnapshotPathUnsafe", .{reason});
        return;
    };
    const name = std.fs.path.basename(path);
    var parent = openDirectoryNoFollow(parent_path) catch |err| {
        telemetry.event(.err, "images", "snapshot_cleanup_failed", .{}, "reason={s} err={s}", .{ reason, @errorName(err) });
        return;
    };
    defer parent.close(io_mod.getIo());
    deleteSnapshotFile(parent, name, reason);
}

pub const VerifiedSnapshot = struct {
    bytes: []u8,
    media_type: []const u8,

    pub fn deinit(self: *VerifiedSnapshot, alloc: std.mem.Allocator) void {
        mem_utils.free(alloc, self.bytes);
        self.* = undefined;
    }
};

fn unsafeSnapshotPathError(err: anyerror) anyerror {
    return switch (err) {
        error.SymLinkLoop, error.NotDir, error.IsDir => error.ImageSnapshotPathUnsafe,
        else => err,
    };
}

fn validateSnapshotPathComponent(component: []const u8) !void {
    if (component.len == 0 or
        std.mem.eql(u8, component, ".") or
        std.mem.eql(u8, component, "..") or
        std.mem.indexOfAny(u8, component, "/\\") != null)
    {
        return error.ImageSnapshotPathUnsafe;
    }
}

fn openDirectoryNoFollow(path: []const u8) !std.Io.Dir {
    if (!std.fs.path.isAbsolute(path)) return error.ImageSnapshotPathUnsafe;

    var components = std.fs.path.componentIterator(path);
    const root = components.root() orelse return error.ImageSnapshotPathUnsafe;
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), root, .{
        .follow_symlinks = false,
    }) catch |err| return unsafeSnapshotPathError(err);
    errdefer dir.close(io_mod.getIo());

    while (components.next()) |component| {
        try validateSnapshotPathComponent(component.name);
        const next = dir.openDir(io_mod.getIo(), component.name, .{
            .follow_symlinks = false,
        }) catch |err| return unsafeSnapshotPathError(err);
        dir.close(io_mod.getIo());
        dir = next;
    }
    return dir;
}

/// Iteration is requested so the handle is a real descriptor. Linux returns an `O_PATH`
/// descriptor otherwise, which serves `openat` and `renameat` but rejects the `fsync`
/// this directory needs after the snapshot rename.
const snapshot_dir_open_options: std.Io.Dir.OpenOptions = .{
    .iterate = true,
    .follow_symlinks = false,
};

fn openOrCreateSnapshotDirectoryNoFollow(path: []const u8) !std.Io.Dir {
    if (!std.fs.path.isAbsolute(path)) return error.ImageSnapshotPathUnsafe;
    const parent_path = std.fs.path.dirname(path) orelse return error.ImageSnapshotPathUnsafe;
    const name = std.fs.path.basename(path);
    try validateSnapshotPathComponent(name);

    var parent = try openDirectoryNoFollow(parent_path);
    defer parent.close(io_mod.getIo());
    return parent.openDir(
        io_mod.getIo(),
        name,
        snapshot_dir_open_options,
    ) catch |err| switch (err) {
        error.FileNotFound => blk: {
            parent.createDir(
                io_mod.getIo(),
                name,
                io_mod.private_dir_permissions,
            ) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => {},
                else => return unsafeSnapshotPathError(create_err),
            };
            break :blk parent.openDir(
                io_mod.getIo(),
                name,
                snapshot_dir_open_options,
            ) catch |open_err| return unsafeSnapshotPathError(open_err);
        },
        else => return unsafeSnapshotPathError(err),
    };
}

fn openSnapshotFileNoFollow(path: []const u8) !std.Io.File {
    if (!std.fs.path.isAbsolute(path)) return error.ImageSnapshotPathUnsafe;
    const parent_path = std.fs.path.dirname(path) orelse return error.ImageSnapshotPathUnsafe;
    const name = std.fs.path.basename(path);
    try validateSnapshotPathComponent(name);

    var parent = try openDirectoryNoFollow(parent_path);
    defer parent.close(io_mod.getIo());
    return io_mod.openFileNoFollow(parent, name, .{
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| return unsafeSnapshotPathError(err);
}

/// Describes only explicit snapshot authority. It never opens an original input
/// path or reads image bytes; the lazy fetch still verifies digest and MIME.
pub fn snapshotSize(attachment: types.ImageAttachment) !usize {
    const digest = attachment.snapshot_sha256 orelse return error.MissingImageSnapshot;
    if (digest.len != snapshot_digest_hex_len) return error.InvalidImageSnapshotDigest;
    if (attachment.snapshot_path) |path| {
        var file = try openSnapshotFileNoFollow(path);
        defer file.close(io_mod.getIo());
        return snapshotFileSize(&file);
    }
    const bytes = attachment.inline_data orelse return error.MissingImageSnapshot;
    if (bytes.len > max_image_bytes) return error.ImageTooLarge;
    return bytes.len;
}

fn snapshotFileSize(file: *std.Io.File) !usize {
    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file or stat.nlink != 1) return error.NotRegularFile;
    const size = std.math.cast(usize, stat.size) orelse return error.ImageTooLarge;
    if (size > max_image_bytes) return error.ImageTooLarge;
    return size;
}

test "snapshot size describes explicit verified authority without falling back to original paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const png = "\x89PNG\r\n\x1a\nmetadata-only";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "source.png", .data = png });
    const source = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source.png");
    defer alloc.free(source);
    const captured = try testCapturedAttachment(alloc, &tmp, source, 1, "image/png");
    defer types.freeImageAttachment(alloc, captured);
    try std.testing.expectEqual(png.len, try snapshotSize(captured));
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, captured.snapshot_path.?);
    try std.testing.expectError(error.FileNotFound, snapshotSize(captured));
    const memory = try captureInlineImageBytesInMemory(alloc, 2, "image/png", png);
    defer types.freeImageAttachment(alloc, memory);
    try std.testing.expectEqual(png.len, try snapshotSize(memory));
    try std.testing.expectError(error.MissingImageSnapshot, snapshotSize(.{ .id = 3, .path = @constCast(source), .media_type = @constCast("image/png") }));
}

pub fn loadVerifiedSnapshot(
    alloc: std.mem.Allocator,
    attachment: types.ImageAttachment,
    budget: CaptureBudget,
) !VerifiedSnapshot {
    if (attachment.inline_data) |inline_bytes| {
        const expected_inline = attachment.snapshot_sha256 orelse return error.MissingImageSnapshot;
        if (expected_inline.len != snapshot_digest_hex_len) return error.InvalidImageSnapshotDigest;
        try budget.check();
        if (inline_bytes.len > max_image_bytes) return error.ImageTooLarge;
        var actual: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(inline_bytes, &actual, .{});
        const actual_hex = std.fmt.bytesToHex(actual, .lower);
        if (!std.mem.eql(u8, actual_hex[0..], expected_inline)) return error.ImageSnapshotCorrupt;
        const detected = detectMediaTypeFromBytes(inline_bytes) orelse
            return error.UnsupportedImageType;
        if (!std.mem.eql(u8, detected, attachment.media_type)) return error.ImageSnapshotMediaTypeMismatch;
        return .{
            .bytes = try mem_utils.dupe(alloc, inline_bytes),
            .media_type = detected,
        };
    }
    const path = attachment.snapshot_path orelse return error.MissingImageSnapshot;
    const expected = attachment.snapshot_sha256 orelse return error.MissingImageSnapshot;
    if (expected.len != snapshot_digest_hex_len) return error.InvalidImageSnapshotDigest;
    try budget.check();

    var file = try openSnapshotFileNoFollow(path);
    defer file.close(io_mod.getIo());
    const size = try snapshotFileSize(&file);

    var hasher = Sha256.init(.{});
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);
    try bytes.ensureTotalCapacity(alloc, size);
    var read_buf: [8192]u8 = undefined;
    var reader = file.readerStreaming(io_mod.getIo(), &read_buf);
    var transfer_buf: [transfer_buffer_bytes]u8 = undefined;
    while (true) {
        try budget.check();
        const n = try reader.interface.readSliceShort(&transfer_buf);
        if (n == 0) break;
        if (n > max_image_bytes - bytes.items.len) return error.ImageTooLarge;
        try bytes.appendSlice(alloc, transfer_buf[0..n]);
        hasher.update(transfer_buf[0..n]);
    }
    var actual: [Sha256.digest_length]u8 = undefined;
    hasher.final(&actual);
    const actual_hex = std.fmt.bytesToHex(actual, .lower);
    if (!std.mem.eql(u8, actual_hex[0..], expected)) return error.ImageSnapshotCorrupt;

    const detected = detectMediaTypeFromBytes(bytes.items) orelse
        return error.UnsupportedImageType;
    if (!std.mem.eql(u8, detected, attachment.media_type)) return error.ImageSnapshotMediaTypeMismatch;
    return .{
        .bytes = try bytes.toOwnedSlice(alloc),
        .media_type = detected,
    };
}

/// Returns a new attachment with independently owned snapshot bytes for `new_id`.
/// The source snapshot remains owned by the caller.
pub fn cloneVerifiedImageAttachment(
    alloc: std.mem.Allocator,
    attachment: types.ImageAttachment,
    new_id: usize,
) !types.ImageAttachment {
    const source_snapshot_path = attachment.snapshot_path orelse
        return error.MissingImageSnapshot;
    const snapshot_dir = std.fs.path.dirname(source_snapshot_path) orelse
        return error.ImageSnapshotPathUnsafe;
    return copyVerifiedImageAttachmentToDir(
        alloc,
        attachment,
        new_id,
        snapshot_dir,
    );
}

pub fn copyVerifiedImageAttachmentToDir(
    alloc: std.mem.Allocator,
    attachment: types.ImageAttachment,
    new_id: usize,
    snapshot_dir: []const u8,
) !types.ImageAttachment {
    if (new_id == 0) return error.InvalidImageId;
    const source_digest = attachment.snapshot_sha256 orelse
        return error.MissingImageSnapshot;
    var verified = try loadVerifiedSnapshot(alloc, attachment, .{});
    defer verified.deinit(alloc);

    const path = try mem_utils.dupe(alloc, attachment.path);
    errdefer mem_utils.free(alloc, path);
    const media_type = try mem_utils.dupe(alloc, verified.media_type);
    errdefer mem_utils.free(alloc, media_type);
    const digest = try mem_utils.dupe(alloc, source_digest);
    errdefer mem_utils.free(alloc, digest);

    const final_name = try std.fmt.allocPrint(
        alloc,
        "image-{d}-{s}.bin",
        .{ new_id, source_digest[0..16] },
    );
    defer mem_utils.free(alloc, final_name);
    const final_path = try std.fs.path.join(alloc, &.{ snapshot_dir, final_name });
    errdefer mem_utils.free(alloc, final_path);

    const temp_name = try std.fmt.allocPrint(
        alloc,
        "image-{d}.clone.{d}",
        .{ new_id, io_mod.nanoTimestamp() },
    );
    defer mem_utils.free(alloc, temp_name);

    var snapshot_dir_handle = try openOrCreateSnapshotDirectoryNoFollow(snapshot_dir);
    defer snapshot_dir_handle.close(io_mod.getIo());
    var cleanup_temp = true;
    defer if (cleanup_temp) {
        deleteSnapshotFile(snapshot_dir_handle, temp_name, "clone_snapshot_temp");
    };

    var destination = try snapshot_dir_handle.createFile(
        io_mod.getIo(),
        temp_name,
        .{
            .truncate = false,
            .exclusive = true,
            .permissions = io_mod.private_file_permissions,
            .resolve_beneath = true,
        },
    );
    defer destination.close(io_mod.getIo());
    try destination.writeStreamingAll(io_mod.getIo(), verified.bytes);
    try io_mod.syncFile(destination);
    try snapshot_dir_handle.rename(
        temp_name,
        snapshot_dir_handle,
        final_name,
        io_mod.getIo(),
    );
    cleanup_temp = false;
    errdefer {
        deleteSnapshotFile(snapshot_dir_handle, final_name, "clone_snapshot_final");
    }
    try syncSnapshotDirectory(snapshot_dir_handle);

    return .{
        .id = new_id,
        .path = path,
        .media_type = media_type,
        .snapshot_path = final_path,
        .snapshot_sha256 = digest,
    };
}

pub fn captureImageSnapshots(
    alloc: std.mem.Allocator,
    attachments: []types.ImageAttachment,
    snapshot_dir: []const u8,
    budget: CaptureBudget,
) !void {
    var captured: usize = 0;
    errdefer {
        for (attachments[0..captured]) |*attachment| discardImageSnapshot(alloc, attachment);
    }
    for (attachments) |*attachment| {
        try captureImageSnapshotWithBudget(alloc, attachment, snapshot_dir, budget);
        captured += 1;
    }
}

pub fn discardImageSnapshot(alloc: std.mem.Allocator, attachment: *types.ImageAttachment) void {
    if (attachment.snapshot_path) |path| {
        deleteSnapshotPath(path, "discard_snapshot");
        mem_utils.free(alloc, path);
        attachment.snapshot_path = null;
    }
    if (attachment.snapshot_sha256) |digest| {
        mem_utils.free(alloc, digest);
        attachment.snapshot_sha256 = null;
    }
}

pub fn discardImageSnapshots(alloc: std.mem.Allocator, attachments: []types.ImageAttachment) void {
    for (attachments, 0..) |*attachment, index| {
        if (attachment.snapshot_path) |path| {
            var duplicate = false;
            for (attachments[0..index]) |previous| {
                if (previous.snapshot_path) |previous_path| {
                    if (std.mem.eql(u8, path, previous_path)) {
                        duplicate = true;
                        break;
                    }
                }
            }
            if (!duplicate) deleteSnapshotPath(path, "discard_snapshot_slice");
        }
        if (attachment.snapshot_path) |owned| mem_utils.free(alloc, owned);
        if (attachment.snapshot_sha256) |owned| mem_utils.free(alloc, owned);
        attachment.snapshot_path = null;
        attachment.snapshot_sha256 = null;
    }
}

pub fn deleteUnreferencedImageSnapshots(
    candidates: []const types.ImageAttachment,
    retained: []const types.ImageAttachment,
) void {
    for (candidates, 0..) |candidate, index| {
        const path = candidate.snapshot_path orelse continue;
        var duplicate = false;
        for (candidates[0..index]) |previous| {
            if (previous.snapshot_path) |previous_path| {
                if (std.mem.eql(u8, path, previous_path)) {
                    duplicate = true;
                    break;
                }
            }
        }
        if (duplicate) continue;

        for (retained) |attachment| {
            if (attachment.snapshot_path) |retained_path| {
                if (std.mem.eql(u8, path, retained_path)) break;
            }
        } else {
            deleteSnapshotPath(path, "discard_unreferenced_snapshot");
        }
    }
}

pub fn discardImageAttachment(alloc: std.mem.Allocator, attachment: types.ImageAttachment) void {
    var owned = attachment;
    discardImageSnapshot(alloc, &owned);
    types.freeImageAttachment(alloc, owned);
}

pub fn discardImageAttachmentSlice(alloc: std.mem.Allocator, attachments: []types.ImageAttachment) void {
    discardImageSnapshots(alloc, attachments);
    types.freeImageAttachmentSlice(alloc, attachments);
}

/// Human-facing badge only; model/input placeholders remain canonical.
pub fn writeImageBadge(writer: *std.Io.Writer, image_id: usize, abs_path: []const u8, locale: i18n.Locale) !void {
    try writer.writeAll("\x1b]8;;file://");
    try writePercentEncodedPath(writer, abs_path);
    try writer.writeAll("\x1b\\");
    try i18n.ui_footer.format(writer, locale, .image_badge, .{image_id});
    try writer.writeAll("\x1b]8;;\x1b\\");
}

pub fn writeImageBadgeClipped(writer: *std.Io.Writer, image_id: usize, abs_path: []const u8, max_cells: usize, locale: i18n.Locale) !void {
    if (max_cells == 0) return;

    var label_buf: [64]u8 = undefined;
    const label = try formatImageBadgeLabel(&label_buf, image_id, locale);
    const clipped_label = display_width.prefixByWidth(label, max_cells);

    try writer.writeAll("\x1b]8;;file://");
    try writePercentEncodedPath(writer, abs_path);
    try writer.writeAll("\x1b\\");
    try writer.writeAll(clipped_label);
    try writer.writeAll("\x1b]8;;\x1b\\");
}

fn formatImageBadgeLabel(buf: []u8, image_id: usize, locale: i18n.Locale) std.fmt.BufPrintError![]const u8 {
    return switch (locale) {
        inline else => |language| std.fmt.bufPrint(buf, i18n.ui_footer.text(language, .image_badge), .{image_id}),
    };
}

pub fn imageBadgeVisibleWidth(image_id: usize, locale: i18n.Locale) usize {
    const chrome_widths = comptime blk: {
        @setEvalBranchQuota(10_000);
        var widths: [std.meta.fields(i18n.Locale).len]usize = undefined;
        for (std.meta.tags(i18n.Locale)) |language| {
            widths[@intFromEnum(language)] = display_width.visibleWidth(i18n.ui_footer.text(language, .image_badge)) - "{d}".len;
        }
        break :blk widths;
    };
    var digits: usize = 1;
    var n = image_id;
    while (n >= 10) {
        digits += 1;
        n /= 10;
    }
    return chrome_widths[@intFromEnum(locale)] + digits;
}

pub fn allocateImageId(counter: *usize) usize {
    const id = counter.*;
    counter.* += 1;
    return id;
}

const ImagePlaceholderMatch = struct { id: usize, length: usize };

const image_placeholder_prefix = "[Image #";

pub fn writeImagePlaceholder(writer: *std.Io.Writer, id: usize) std.Io.Writer.Error!void {
    return writer.print("{s}{d}]", .{ image_placeholder_prefix, id });
}

pub fn formatImagePlaceholder(buf: []u8, id: usize) error{NoSpaceLeft}![]const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    writeImagePlaceholder(&writer, id) catch return error.NoSpaceLeft;
    return writer.buffered();
}

pub fn matchImagePlaceholder(text: []const u8, start: usize) ?ImagePlaceholderMatch {
    if (start > text.len or text.len - start < image_placeholder_prefix.len) return null;
    if (!std.mem.eql(u8, text[start .. start + image_placeholder_prefix.len], image_placeholder_prefix)) return null;

    var i = start + image_placeholder_prefix.len;
    var id: usize = 0;
    var digits: usize = 0;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {
        id = std.math.mul(usize, id, 10) catch return null;
        id = std.math.add(usize, id, text[i] - '0') catch return null;
        digits += 1;
    }
    if (digits == 0) return null;
    if (i >= text.len or text[i] != ']') return null;
    return .{ .id = id, .length = i + 1 - start };
}

pub fn imageAttachmentsSortedById(images: []const types.ImageAttachment) bool {
    var previous: ?usize = null;
    for (images) |image| {
        if (previous) |id| {
            if (image.id <= id) return false;
        }
        previous = image.id;
    }
    return true;
}

fn findImageIndexByIdSorted(images: []const types.ImageAttachment, id: usize) ?usize {
    var left: usize = 0;
    var right: usize = images.len;
    while (left < right) {
        const mid = left + (right - left) / 2;
        const mid_id = images[mid].id;
        if (mid_id == id) return mid;
        if (mid_id < id) {
            left = mid + 1;
        } else {
            right = mid;
        }
    }
    return null;
}

pub fn findImageIndexById(images: []const types.ImageAttachment, id: usize) ?usize {
    for (images, 0..) |image, index| {
        if (image.id == id) return index;
    }
    return null;
}

pub const ImageIdBounds = struct {
    maximum_id: ?usize,
    next_id: usize,
};

pub fn validate_image_ids(image_ids: []const usize) error{ EmptyImageIds, InvalidImageId, DuplicateImageId }!void {
    if (image_ids.len == 0) return error.EmptyImageIds;
    for (image_ids, 0..) |image_id, index| {
        if (image_id == 0) return error.InvalidImageId;
        for (image_ids[0..index]) |previous_id| {
            if (image_id == previous_id) return error.DuplicateImageId;
        }
    }
}

/// Returns a caller-owned slice of pointers borrowed from `catalog`. The
/// caller frees only the returned slice with `alloc`.
pub fn resolve_authorized_images(
    alloc: std.mem.Allocator,
    catalog: []const types.ImageAttachment,
    requested_ids: []const usize,
) (std.mem.Allocator.Error || error{
    EmptyImageIds,
    InvalidImageId,
    DuplicateImageId,
    InvalidImageCatalog,
    UnauthorizedImageId,
})![]const *const types.ImageAttachment {
    try validate_image_ids(requested_ids);
    if (!imageAttachmentsSortedById(catalog)) return error.InvalidImageCatalog;

    const resolved = try alloc.alloc(*const types.ImageAttachment, requested_ids.len);
    errdefer mem_utils.free(alloc, resolved);
    for (requested_ids, 0..) |image_id, index| {
        const catalog_index = findImageIndexByIdSorted(catalog, image_id) orelse
            return error.UnauthorizedImageId;
        resolved[index] = &catalog[catalog_index];
    }
    return resolved;
}

pub fn calculate_next_image_id(
    images: []const types.ImageAttachment,
) error{ InvalidImageId, ImageIdOverflow }!ImageIdBounds {
    var maximum_id: ?usize = null;
    for (images) |image| {
        if (image.id == 0) return error.InvalidImageId;
        if (maximum_id == null or image.id > maximum_id.?) maximum_id = image.id;
    }
    if (maximum_id) |value| {
        return .{
            .maximum_id = value,
            .next_id = std.math.add(usize, value, 1) catch return error.ImageIdOverflow,
        };
    }
    return .{ .maximum_id = null, .next_id = 1 };
}

pub const ExpandWithBadgesResult = struct { cursor_out: ?usize, expanded_any: bool };

/// Replaces known image placeholders with path-free badges keyed by attachment ID.
/// Unknown placeholders pass through; `cursor_out` maps `cursor_in` to output bytes.
pub fn expandPlaceholdersWithBadges(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
    images: []const types.ImageAttachment,
    cursor_in: ?usize,
    locale: i18n.Locale,
) !ExpandWithBadgesResult {
    return expandPlaceholdersWithBadgeMode(
        alloc,
        writer,
        text,
        images,
        cursor_in,
        false,
        locale,
    );
}

pub fn expandPlaceholdersWithLinkedBadges(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
    images: []const types.ImageAttachment,
    cursor_in: ?usize,
    locale: i18n.Locale,
) !ExpandWithBadgesResult {
    return expandPlaceholdersWithBadgeMode(
        alloc,
        writer,
        text,
        images,
        cursor_in,
        true,
        locale,
    );
}

fn expandPlaceholdersWithBadgeMode(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
    images: []const types.ImageAttachment,
    cursor_in: ?usize,
    linked: bool,
    locale: i18n.Locale,
) !ExpandWithBadgesResult {
    var cursor_out: ?usize = null;
    var written: usize = 0;
    var expanded_any = false;
    var i: usize = 0;
    while (i < text.len) {
        if (cursor_in) |c| {
            if (cursor_out == null and i >= c) cursor_out = written;
        }
        if (text[i] == '[') {
            if (matchImagePlaceholder(text, i)) |match| {
                if (findById(images, match.id)) |img| {
                    expanded_any = true;
                    var badge_buf: std.Io.Writer.Allocating = .init(alloc);
                    defer mem_utils.deinitWriter(&badge_buf);
                    if (linked and std.fs.path.isAbsolute(img.path)) {
                        try writeImageBadge(&badge_buf.writer, img.id, img.path, locale);
                    } else {
                        try i18n.ui_footer.format(&badge_buf.writer, locale, .image_badge, .{img.id});
                    }
                    const badge_bytes = badge_buf.written();
                    try writer.writeAll(badge_bytes);
                    written += badge_bytes.len;
                } else {
                    try writer.writeAll(text[i .. i + match.length]);
                    written += match.length;
                }
                i += match.length;
                continue;
            }
        }
        try writer.writeByte(text[i]);
        written += 1;
        i += 1;
    }
    if (cursor_in) |c| {
        if (cursor_out == null and c >= text.len) cursor_out = written;
    }
    return .{ .cursor_out = cursor_out, .expanded_any = expanded_any };
}

fn writePercentEncodedPath(writer: *std.Io.Writer, path: []const u8) !void {
    for (path) |byte| {
        if (isUriPathSafe(byte)) {
            try writer.writeByte(byte);
        } else {
            try writer.print("%{X:0>2}", .{byte});
        }
    }
}

fn isUriPathSafe(byte: u8) bool {
    return (byte >= 'A' and byte <= 'Z') or
        (byte >= 'a' and byte <= 'z') or
        (byte >= '0' and byte <= '9') or
        byte == '-' or
        byte == '.' or
        byte == '_' or
        byte == '~' or
        byte == '/';
}

pub fn writeImageFilePartJson(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    attachment: types.ImageAttachment,
) !void {
    return writeImageFilePartJsonWithBudget(alloc, writer, attachment, .{});
}

pub fn writeImageFilePartJsonWithBudget(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    attachment: types.ImageAttachment,
    budget: CaptureBudget,
) !void {
    var snapshot = try loadVerifiedSnapshot(alloc, attachment, budget);
    defer snapshot.deinit(alloc);
    try writeVerifiedImageFilePartJsonWithBudget(writer, snapshot, budget);
}

pub fn writeReviewImageFilePartJson(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    attachment: types.ImageAttachment,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) !void {
    return writeImageFilePartJsonWithBudget(alloc, writer, attachment, .{
        .deadline = deadline,
        .cancel_flag = cancel_flag,
    });
}

pub fn writeVerifiedImageFilePartJsonWithBudget(
    writer: *std.Io.Writer,
    snapshot: VerifiedSnapshot,
    budget: CaptureBudget,
) !void {
    try budget.check();

    try writer.writeAll("{\"type\":\"file\",\"mediaType\":\"");
    try writer.writeAll(snapshot.media_type);
    try writer.writeAll("\",\"data\":{\"type\":\"data\",\"data\":\"");

    var offset: usize = 0;
    while (offset < snapshot.bytes.len) {
        try budget.check();
        const end = @min(offset + 3 * 1024, snapshot.bytes.len);
        try std.base64.standard.Encoder.encodeWriter(writer, snapshot.bytes[offset..end]);
        offset = end;
    }

    try writer.writeAll("\"}}");
    try budget.check();
}

pub fn extractInlineImageAttachments(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    text: []const u8,
    first_image_id: usize,
) !ExtractedInlineImages {
    var images: std.ArrayList(types.ImageAttachment) = .empty;
    errdefer {
        for (images.items) |image| types.freeImageAttachment(alloc, image);
        images.deinit(alloc);
    }
    var replacements: std.ArrayList(InlineImageReplacement) = .empty;
    defer replacements.deinit(alloc);

    var index: usize = 0;
    while (true) {
        while (index < text.len and isWhitespace(text[index])) : (index += 1) {}
        if (index == text.len) break;
        const start = index;
        index = nextShellTokenEnd(text, start);
        const token = splitImagePathToken(text[start..index]) orelse continue;
        var image = load_inline_image_attachment(alloc, workspace_root, token) catch |err| switch (err) {
            error.FileNotFound,
            error.HomeNotSet,
            error.InvalidPath,
            error.NotRegularFile,
            error.UnsupportedImageType,
            => {
                telemetry.event(.info, "images", "inline_image_promotion_skipped", .{}, "reason={s}", .{@errorName(err)});
                continue;
            },
            else => return err,
        };
        var owns_image = true;
        errdefer if (owns_image) types.freeImageAttachment(alloc, image);
        image.id = std.math.add(usize, first_image_id, images.items.len) catch return error.ImageIdOverflow;
        if (image.id == 0) return error.InvalidImageId;
        _ = std.math.add(usize, image.id, 1) catch return error.ImageIdOverflow;
        try images.ensureUnusedCapacity(alloc, 1);
        try replacements.append(alloc, .{
            .source = .{ .raw_start = start, .raw_end = index - token.suffix.len },
            .id = image.id,
        });
        images.appendAssumeCapacity(image);
        owns_image = false;
    }

    const owned_images = try images.toOwnedSlice(alloc);
    errdefer types.freeImageAttachmentSlice(alloc, owned_images);
    const rewritten = try rewrite_inline_images(alloc, text, replacements.items);
    return .{ .text = rewritten.text, .images = owned_images, .edits = rewritten.edits };
}

pub const ClipboardImageAttachment = struct {
    attachment: ?types.ImageAttachment,
    source_dir: []u8,

    pub fn takeAttachment(self: *ClipboardImageAttachment) types.ImageAttachment {
        const attachment = self.attachment orelse unreachable;
        self.attachment = null;
        return attachment;
    }

    pub fn deinit(self: *ClipboardImageAttachment, alloc: std.mem.Allocator) void {
        if (self.attachment) |attachment| types.freeImageAttachment(alloc, attachment);
        cleanupSnapshotDir(self.source_dir);
        mem_utils.free(alloc, self.source_dir);
        self.* = undefined;
    }
};

pub fn loadClipboardImageAttachment(alloc: std.mem.Allocator) !ClipboardImageAttachment {
    if (builtin.os.tag != .macos) return error.Unsupported;

    const source_dir = try createTempSnapshotDir(alloc);
    errdefer {
        cleanupSnapshotDir(source_dir);
        mem_utils.free(alloc, source_dir);
    }
    const temp_path = try std.fs.path.join(alloc, &.{ source_dir, "clipboard.png" });
    defer mem_utils.free(alloc, temp_path);

    const write_script = try std.fmt.allocPrint(
        alloc,
        "set outFile to POSIX file \"{s}\"\n" ++
            "set pngData to the clipboard as «class PNGf»\n" ++
            "set fileRef to open for access outFile with write permission\n" ++
            "set eof fileRef to 0\n" ++
            "write pngData to fileRef\n" ++
            "close access fileRef\n",
        .{temp_path},
    );
    defer mem_utils.free(alloc, write_script);

    const argv = [_][]const u8{ "osascript", "-e", write_script };
    const result = try std.process.run(alloc, io_mod.getIo(), .{
        .argv = &argv,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    defer mem_utils.free(alloc, result.stdout);
    defer mem_utils.free(alloc, result.stderr);

    switch (result.term) {
        .exited => |code| if (code == 0) {
            const attachment = try loadImageAttachment(alloc, temp_path);
            return .{
                .attachment = attachment,
                .source_dir = source_dir,
            };
        },
        else => {},
    }

    return error.NoClipboardImage;
}

fn readImageHeaderBytes(path: []const u8, out: []u8) ![]const u8 {
    const zio = io_mod.getIo();
    var file = try std.Io.Dir.openFileAbsolute(zio, path, .{});
    defer file.close(zio);

    const stat = try file.stat(zio);
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.size > max_image_bytes) return error.ImageTooLarge;
    return readImageHeaderFromFile(&file, @intCast(stat.size), out);
}

fn readImageHeaderFromFile(
    file: *std.Io.File,
    expected_size: usize,
    out: []u8,
) ![]const u8 {
    const zio = io_mod.getIo();
    const header_len = @min(expected_size, out.len);

    var read_buf: [4096]u8 = undefined;
    var r = file.reader(zio, &read_buf);
    const n = try r.interface.readSliceShort(out[0..header_len]);
    return out[0..n];
}

fn normalizePathInput(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    const slice = stripBalancedOuterQuotes(trimmed);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    var i: usize = 0;
    while (i < slice.len) : (i += 1) {
        if (slice[i] == '\\' and i + 1 < slice.len) {
            i += 1;
            out.writer.writeByte(slice[i]) catch return error.OutOfMemory;
            continue;
        }
        out.writer.writeByte(slice[i]) catch return error.OutOfMemory;
    }

    return out.toOwnedSlice();
}

const detectMediaTypeFromBytes = @import("image_data.zig").detectMediaTypeFromBytes;

pub const ImagePathToken = struct {
    path: []const u8,
    suffix: []const u8,
    /// Canonical @ payload without quotes; decode once before literal loading.
    literal_payload: bool = false,
};

/// Loads one parsed image token. Caller owns the returned attachment.
pub fn load_inline_image_attachment(alloc: std.mem.Allocator, workspace_root: []const u8, token: ImagePathToken) !types.ImageAttachment {
    if (!token.literal_payload) return loadUserImageAttachment(alloc, workspace_root, token.path);
    const path = try file_picker_path.decode_alloc(alloc, token.path);
    defer mem_utils.free(alloc, path);
    return load_user_image_literal(alloc, workspace_root, path, null);
}

pub fn splitImagePathToken(raw: []const u8) ?ImagePathToken {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "@\"")) {
        const token = file_picker_path.parse_at(trimmed, 0) orelse return null;
        if (token.status != .complete or token.end != trimmed.len) return null;
        if (token.canonical_escapes) {
            const payload = trimmed[token.path_start..token.path_end];
            var storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const decoded = file_picker_path.decode_into(payload, &storage) catch return null;
            const dot = std.mem.lastIndexOfScalar(u8, decoded, '.') orelse return null;
            if (!supported_path_extension(decoded[dot..])) return null;
            return .{ .path = payload, .suffix = trimmed[token.quote_end.?..], .literal_payload = true };
        }
        // Noncanonical escapes keep legacy eligibility (notably backslash-dot).
    }
    const path_start: usize = if (std.mem.startsWith(u8, trimmed, "@")) 1 else 0;
    if (path_start == 1 and std.mem.startsWith(u8, trimmed[path_start..], "@")) return null;
    const suffix_start = trailingSentencePunctuationStart(trimmed);
    if (path_start >= suffix_start) return null;
    const path = trimmed[path_start..suffix_start];
    const ext = extensionIgnoringEscapes(stripBalancedOuterQuotes(path));
    if (!supported_path_extension(ext)) return null;
    return .{ .path = path, .suffix = trimmed[suffix_start..] };
}

fn supported_path_extension(ext: []const u8) bool {
    return std.ascii.eqlIgnoreCase(ext, ".png") or
        std.ascii.eqlIgnoreCase(ext, ".jpg") or
        std.ascii.eqlIgnoreCase(ext, ".jpeg") or
        std.ascii.eqlIgnoreCase(ext, ".gif") or
        std.ascii.eqlIgnoreCase(ext, ".webp");
}

fn trailingSentencePunctuationStart(bytes: []const u8) usize {
    var suffix_start = bytes.len;
    var quote: ?u8 = null;
    var escaped = false;
    for (bytes, 0..) |byte, index| {
        if (escaped) {
            suffix_start = index + 1;
            escaped = false;
            continue;
        }
        if (byte == '\\') {
            suffix_start = index + 1;
            escaped = true;
            continue;
        }
        if (quote) |active| {
            suffix_start = index + 1;
            if (byte == active) quote = null;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            suffix_start = index + 1;
            quote = byte;
            continue;
        }
        if (!isSentencePunctuation(byte)) suffix_start = index + 1;
    }
    return suffix_start;
}

fn isSentencePunctuation(byte: u8) bool {
    return byte == ',' or byte == '.' or byte == ';' or
        byte == ':' or byte == '!' or byte == '?';
}

fn stripBalancedOuterQuotes(bytes: []const u8) []const u8 {
    if (bytes.len < 2) return bytes;
    if ((bytes[0] == '"' and bytes[bytes.len - 1] == '"') or
        (bytes[0] == '\'' and bytes[bytes.len - 1] == '\''))
    {
        return bytes[1 .. bytes.len - 1];
    }
    return bytes;
}

pub fn hasImagePathToken(bytes: []const u8) bool {
    var i: usize = 0;
    while (i < bytes.len) {
        while (i < bytes.len and isWhitespace(bytes[i])) : (i += 1) {}
        if (i >= bytes.len) break;
        const start = i;
        i = nextShellTokenEnd(bytes, start);
        if (splitImagePathToken(bytes[start..i]) != null) return true;
    }
    return false;
}

fn extensionIgnoringEscapes(raw: []const u8) []const u8 {
    var dot_index: ?usize = null;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            continue;
        }
        if (raw[i] == '.') dot_index = i;
    }
    return if (dot_index) |idx| raw[idx..] else "";
}

pub const nextShellTokenEnd = file_picker_path.token_end;

pub fn isWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

test "matchImagePlaceholder validates syntax offsets and representable ids" {
    var buf: [64]u8 = undefined;
    const maximum = try formatImagePlaceholder(&buf, std.math.maxInt(usize));
    const valid = [_]struct { text: []const u8, offset: usize, id: usize, length: usize }{
        .{ .text = "[Image #7]", .offset = 0, .id = 7, .length = 10 },
        .{ .text = "prefix [Image #3] suffix", .offset = 7, .id = 3, .length = 10 },
        .{ .text = maximum, .offset = 0, .id = std.math.maxInt(usize), .length = maximum.len },
    };
    for (valid) |case| {
        const matched = matchImagePlaceholder(case.text, case.offset).?;
        try std.testing.expectEqual(case.id, matched.id);
        try std.testing.expectEqual(case.length, matched.length);
    }
    const invalid = [_][]const u8{
        "[Image #]",                                           "[Image 1]", "[image #1]", "[Image #1",
        "[Image #999999999999999999999999999999999999999999]",
    };
    for (invalid) |text| try std.testing.expect(matchImagePlaceholder(text, 0) == null);
}

test "sorted image attachment helpers find ids and validate uniqueness" {
    const images = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/tmp/one.png"), .media_type = @constCast("image/png") },
        .{ .id = 4, .path = @constCast("/tmp/four.png"), .media_type = @constCast("image/png") },
        .{ .id = 9, .path = @constCast("/tmp/nine.png"), .media_type = @constCast("image/png") },
    };

    try std.testing.expect(imageAttachmentsSortedById(&images));
    try std.testing.expectEqual(@as(?usize, 0), findImageIndexByIdSorted(&images, 1));
    try std.testing.expectEqual(@as(?usize, 1), findImageIndexByIdSorted(&images, 4));
    try std.testing.expectEqual(@as(?usize, 2), findImageIndexByIdSorted(&images, 9));
    try std.testing.expectEqual(@as(?usize, null), findImageIndexByIdSorted(&images, 5));

    const descending = [_]types.ImageAttachment{
        .{ .id = 2, .path = @constCast("/tmp/two.png"), .media_type = @constCast("image/png") },
        .{ .id = 1, .path = @constCast("/tmp/one.png"), .media_type = @constCast("image/png") },
    };
    const duplicate = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/tmp/a.png"), .media_type = @constCast("image/png") },
        .{ .id = 1, .path = @constCast("/tmp/b.png"), .media_type = @constCast("image/png") },
    };
    try std.testing.expect(!imageAttachmentsSortedById(&descending));
    try std.testing.expect(!imageAttachmentsSortedById(&duplicate));
}

test "authorized image lookup preserves requested order and rejects invalid ids" {
    const catalog = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/tmp/one.png"), .media_type = @constCast("image/png") },
        .{ .id = 4, .path = @constCast("/tmp/four.png"), .media_type = @constCast("image/png") },
        .{ .id = 9, .path = @constCast("/tmp/nine.png"), .media_type = @constCast("image/png") },
    };

    const resolved = try resolve_authorized_images(std.testing.allocator, &catalog, &.{ 9, 1 });
    defer std.testing.allocator.free(resolved);
    try std.testing.expectEqual(@as(usize, 9), resolved[0].id);
    try std.testing.expectEqual(@as(usize, 1), resolved[1].id);

    try std.testing.expectError(
        error.DuplicateImageId,
        resolve_authorized_images(std.testing.allocator, &catalog, &.{ 1, 1 }),
    );
    try std.testing.expectError(
        error.InvalidImageId,
        resolve_authorized_images(std.testing.allocator, &catalog, &.{0}),
    );
    try std.testing.expectError(
        error.UnauthorizedImageId,
        resolve_authorized_images(std.testing.allocator, &catalog, &.{7}),
    );
}

test "next image counter reports maximum next value and overflow" {
    const empty = try calculate_next_image_id(&.{});
    try std.testing.expectEqual(@as(?usize, null), empty.maximum_id);
    try std.testing.expectEqual(@as(usize, 1), empty.next_id);

    const catalog = [_]types.ImageAttachment{
        .{ .id = 41, .path = @constCast("/tmp/forty-one.png"), .media_type = @constCast("image/png") },
        .{ .id = 7, .path = @constCast("/tmp/seven.png"), .media_type = @constCast("image/png") },
    };
    const restored = try calculate_next_image_id(&catalog);
    try std.testing.expectEqual(@as(?usize, 41), restored.maximum_id);
    try std.testing.expectEqual(@as(usize, 42), restored.next_id);

    const overflow = [_]types.ImageAttachment{.{
        .id = std.math.maxInt(usize),
        .path = @constCast("/tmp/maximum.png"),
        .media_type = @constCast("image/png"),
    }};
    try std.testing.expectError(error.ImageIdOverflow, calculate_next_image_id(&overflow));
}

test "authorized image lookup cleans up allocation failure" {
    const catalog = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/one.png"),
        .media_type = @constCast("image/png"),
    }};
    var failing = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        resolve_authorized_images(failing.allocator(), &catalog, &.{1}),
    );
}

test "loadImageAttachment uses captured signatures rather than filename extensions" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { name: []const u8, bytes: []const u8, media_type: ?[]const u8 }{
        .{ .name = "png.jpg", .bytes = "\x89PNG\r\n\x1a\n" ++ "a" ** 256, .media_type = "image/png" },
        .{ .name = "jpeg.png", .bytes = "\xff\xd8\xffrest", .media_type = "image/jpeg" },
        .{ .name = "gif.png", .bytes = "GIF89arest", .media_type = "image/gif" },
        .{ .name = "webp.png", .bytes = "RIFFxxxxWEBPrest", .media_type = "image/webp" },
        .{ .name = "plain.png", .bytes = "not an image", .media_type = null },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = case.name, .data = case.bytes });
        const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, case.name);
        defer alloc.free(path);
        if (case.media_type) |media_type| {
            const attachment = try loadImageAttachment(alloc, path);
            defer types.freeImageAttachment(alloc, attachment);
            try std.testing.expectEqualStrings(media_type, attachment.media_type);
            try std.testing.expectEqualStrings(path, attachment.path);
        } else {
            try std.testing.expectError(error.UnsupportedImageType, loadImageAttachment(alloc, path));
        }
    }
}

test "loadUserImageAttachment and workspace-relative mentions resolve paths from the workspace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "workspace");
    {
        var file = try tmp.dir.createFile(std.testing.io, "workspace/photo.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nrest");
    }

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const expected = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/photo.png");
    defer alloc.free(expected);

    const attachment = try loadUserImageAttachment(alloc, workspace, "photo.png");
    defer types.freeImageAttachment(alloc, attachment);
    try std.testing.expectEqualStrings(expected, attachment.path);
    try std.testing.expectEqualStrings("image/png", attachment.media_type);

    const mention = try extractInlineImageAttachments(alloc, workspace, "inspect @photo.png now", 1);
    defer mention.deinit(alloc);
    try std.testing.expectEqualStrings("inspect [Image #1] now", mention.text);
    try std.testing.expectEqual(@as(usize, 1), mention.images.len);

    // Missing, unsupported, tilde-user, and directory tokens are left untouched.
    try tmp.dir.createDirPath(std.testing.io, "workspace/photos.png");
    for ([_][]const u8{ "look @missing.png and notes.txt", "look at ~other/test.png and explain it", "look at @~other/test.png and explain it", "look at @photos.png and explain it" }) |input| {
        const untouched = try extractInlineImageAttachments(alloc, workspace, input, 1);
        defer untouched.deinit(alloc);
        try std.testing.expectEqualStrings(input, untouched.text);
        try std.testing.expectEqual(@as(usize, 0), untouched.images.len);
    }
}

test "hasImagePathToken detects image-looking shell tokens without filesystem access" {
    for ([_][]const u8{ "hello /tmp/CleanShot\\ 2026.png", "/tmp/photo.JPG,", "\"/tmp/quoted image.webp\"!", "'/tmp/quoted image.gif'" }) |input| try std.testing.expect(hasImagePathToken(input));
    try std.testing.expect(!hasImagePathToken("hello /tmp/not-image.txt"));
}

test "normalizePathInput unescapes finder style spaces" {
    const normalized = try normalizePathInput(std.testing.allocator, "/Users/me/CleanShot\\ 2026-04-08\\ at\\ 12.16.27.png");
    defer std.testing.allocator.free(normalized);
    try std.testing.expectEqualStrings("/Users/me/CleanShot 2026-04-08 at 12.16.27.png", normalized);
}

test "normalizePathInput preserves OutOfMemory across allocating writer failures" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "photo.png", "\\photo.png", "folder\\ with\\ spaces/photo.png" }) |path| {
        var probe = std.testing.FailingAllocator.init(alloc, .{});
        const normalized = try normalizePathInput(probe.allocator(), path);
        probe.allocator().free(normalized);
        try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);
        for (0..probe.alloc_index) |fail_index| {
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
            try std.testing.expectError(error.OutOfMemory, normalizePathInput(failing.allocator(), path));
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}

test "extractInlineImageAttachments replaces supported paths with matching placeholders" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const file_name = "CleanShot 2026-04-08 at 12.16.27.png";
    {
        var file = try tmp.dir.createFile(std.testing.io, file_name, .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "\x89PNG\r\n\x1a\nrest");
    }
    const path = try io_mod.dirRealpathAlloc(arena, tmp.dir, file_name);
    const escaped = try std.mem.replaceOwned(u8, arena, path, " ", "\\ ");

    const inputs = [_]struct { text: []const u8, expected: []const u8 }{
        .{ .text = try std.fmt.allocPrint(arena, "look this {s} now", .{escaped}), .expected = "look this [Image #1] now" },
        .{ .text = try std.fmt.allocPrint(arena, "look this \"{s}\" now", .{path}), .expected = "look this [Image #1] now" },
        .{ .text = try std.fmt.allocPrint(arena, "look this '{s}' now", .{path}), .expected = "look this [Image #1] now" },
        // Sentence punctuation after a bare path stays outside the placeholder.
        .{ .text = try std.fmt.allocPrint(arena, "look this {s}, now", .{escaped}), .expected = "look this [Image #1], now" },
    };
    for (inputs) |input| {
        const result = try extractInlineImageAttachments(arena, "/", input.text, 1);
        defer result.deinit(arena);

        try std.testing.expectEqualStrings(input.expected, result.text);
        try std.testing.expectEqual(@as(usize, 1), result.images.len);
        try std.testing.expectEqual(@as(usize, 1), result.images[0].id);
        try std.testing.expectEqualStrings(path, result.images[0].path);
        try std.testing.expectEqualStrings("image/png", result.images[0].media_type);
    }
}

test "inline image edits preserve outer multiline whitespace and stable digit boundaries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "first.png", "second.png" }) |path| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "\x89PNG\r\n\x1a\nfixture" });
    }
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const source = " \tExplain\n  block @./first.png,\n$review @./second.png  \r\n";
    const result = try extractInlineImageAttachments(alloc, root, source, 9);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings(" \tExplain\n  block [Image #9],\n$review [Image #10]  \r\n", result.text);
    try std.testing.expectEqual(@as(usize, 2), result.images.len);
    try std.testing.expectEqual(@as(usize, 9), result.images[0].id);
    try std.testing.expectEqual(@as(usize, 10), result.images[1].id);
    try std.testing.expectEqual(@as(usize, 2), result.edits.len);
    for (result.edits, [_][]const u8{ "@./first.png", "@./second.png" }, [_][]const u8{ "[Image #9]", "[Image #10]" }) |edit, raw, placeholder| {
        try std.testing.expectEqualStrings(raw, source[edit.source.raw_start..edit.source.raw_end]);
        try std.testing.expectEqualStrings(placeholder, result.text[edit.output.raw_start..edit.output.raw_end]);
    }
    const skill_start = std.mem.find(u8, source, "$review").?;
    const skill = project_inline_image_span(source.len, .{ .raw_start = skill_start, .raw_end = skill_start + "$review".len }, result.edits).?;
    try std.testing.expectEqualStrings("$review", result.text[skill.raw_start..skill.raw_end]);
    try std.testing.expectError(error.ImageIdOverflow, extractInlineImageAttachments(alloc, root, "@./first.png", std.math.maxInt(usize)));
    try std.testing.expectError(error.InvalidImageId, extractInlineImageAttachments(alloc, root, "@./first.png", 0));
}

test "inline image edits are pure lossless replacements with half open maps" {
    const alloc = std.testing.allocator;
    const source = "aXbYYc";
    const replacements = [_]InlineImageReplacement{
        .{ .source = .{ .raw_start = 1, .raw_end = 2 }, .id = 9 },
        .{ .source = .{ .raw_start = 3, .raw_end = 5 }, .id = 10 },
    };
    const result = try rewrite_inline_images(alloc, source, &replacements);
    defer alloc.free(result.text);
    defer alloc.free(result.edits);
    try std.testing.expectEqualStrings("a[Image #9]b[Image #10]c", result.text);
    for ([_]usize{ 0, 2, 5 }, [_][]const u8{ "a", "b", "c" }) |start, expected| {
        const projected = project_inline_image_span(source.len, .{ .raw_start = start, .raw_end = start + 1 }, result.edits).?;
        try std.testing.expectEqualStrings(expected, result.text[projected.raw_start..projected.raw_end]);
    }
    try std.testing.expect(project_inline_image_span(source.len, replacements[0].source, result.edits) == null);
    try std.testing.expect(project_inline_image_span(source.len, .{ .raw_start = 0, .raw_end = 2 }, result.edits) == null);
    const unchanged = try rewrite_inline_images(alloc, " \t\r\n[Image #9] \n", &.{});
    defer alloc.free(unchanged.text);
    defer alloc.free(unchanged.edits);
    try std.testing.expectEqualStrings(" \t\r\n[Image #9] \n", unchanged.text);
    try std.testing.expectEqual(@as(usize, 0), unchanged.edits.len);
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(a: std.mem.Allocator, text: []const u8, edits: []const InlineImageReplacement) !void {
            const rewritten = try rewrite_inline_images(a, text, edits);
            defer a.free(rewritten.text);
            defer a.free(rewritten.edits);
        }
    }.check, .{ source, @as([]const InlineImageReplacement, &replacements) });
}

test "canonical at images load exact filenames and preserve legacy eligibility" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const names = [_][]const u8{ "photo.png", ".png", "a\\b.png", "a\"b.png", " leading.png" };
    for (names) |name| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "\x89PNG\r\n\x1a\nfixture" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ab.png", .data = "alternate is not an image" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "photo.png,", .data = "selected is plain text" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    for (names) |name| {
        const encoded = try file_picker_path.encode(alloc, name, .{ .quoted = true });
        defer alloc.free(encoded);
        const token = splitImagePathToken(encoded).?;
        try std.testing.expect(token.literal_payload);
        const image = try load_inline_image_attachment(alloc, root, token);
        defer types.freeImageAttachment(alloc, image);
        const expected = try std.fs.path.join(alloc, &.{ root, name });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, image.path);
    }
    const selected = try file_picker_path.encode(alloc, "photo.png,", .{});
    defer alloc.free(selected);
    try std.testing.expect(splitImagePathToken(selected) == null);
    const unchanged = try extractInlineImageAttachments(alloc, root, selected, 1);
    defer unchanged.deinit(alloc);
    try std.testing.expectEqualStrings(selected, unchanged.text);
    try std.testing.expectEqual(@as(usize, 0), unchanged.images.len);
    for ([_][]const u8{ "@\"photo.png\"other.png", "@\"photo.png", "@\"photo\\.png\"", "(@\"photo.png\")" }) |invalid| {
        try std.testing.expect(splitImagePathToken(invalid) == null);
    }
    const legacy = splitImagePathToken("@photo.png,").?;
    try std.testing.expect(!legacy.literal_payload);
    try std.testing.expectEqualStrings("photo.png", legacy.path);
    try std.testing.expectEqualStrings(",", legacy.suffix);
}

test "splitImagePathToken preserves only unquoted sentence punctuation" {
    const comma = splitImagePathToken("/tmp/photo.png,").?;
    try std.testing.expectEqualStrings("/tmp/photo.png", comma.path);
    try std.testing.expectEqualStrings(",", comma.suffix);

    const mention = splitImagePathToken("@~/Desktop/test.png").?;
    try std.testing.expectEqualStrings("~/Desktop/test.png", mention.path);
    try std.testing.expectEqualStrings("", mention.suffix);

    const quoted_mention = splitImagePathToken("@\"/tmp/quoted image.webp\"?!").?;
    try std.testing.expectEqualStrings("/tmp/quoted image.webp", quoted_mention.path);
    try std.testing.expect(quoted_mention.literal_payload);
    try std.testing.expectEqualStrings("?!", quoted_mention.suffix);

    const quoted = splitImagePathToken("\"/tmp/quoted image.webp\"?!").?;
    try std.testing.expectEqualStrings("\"/tmp/quoted image.webp\"", quoted.path);
    try std.testing.expectEqualStrings("?!", quoted.suffix);

    try std.testing.expect(splitImagePathToken("@@/tmp/photo.png") == null);
    try std.testing.expect(splitImagePathToken("\"/tmp/photo.png,\"") == null);
    try std.testing.expect(splitImagePathToken("/tmp/photo.png\\,") == null);
    try std.testing.expect(splitImagePathToken("/tmp/photo.txt,") == null);
}

fn testCapturedAttachment(
    alloc: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    image_path: []const u8,
    id: usize,
    media_type: []const u8,
) !types.ImageAttachment {
    const source = [_]types.ImageAttachment{.{
        .id = id,
        .path = @constCast(image_path),
        .media_type = @constCast(media_type),
    }};
    const owned = try types.dupeImageAttachmentSlice(alloc, &source);
    defer mem_utils.free(alloc, owned);

    var attachment = owned[0];
    errdefer types.freeImageAttachment(alloc, attachment);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer mem_utils.free(alloc, snapshot_dir);
    try captureImageSnapshot(alloc, &attachment, snapshot_dir);
    return attachment;
}

const SnapshotMutatingWriter = struct {
    snapshot_path: []const u8,
    replacement: []const u8,
    output: [4096]u8 = undefined,
    output_len: usize = 0,
    buffer: [1]u8 = undefined,
    interface: std.Io.Writer = undefined,
    mutated: bool = false,
    mutation_failed: bool = false,

    fn init(self: *SnapshotMutatingWriter, snapshot_path: []const u8, replacement: []const u8) void {
        self.* = .{
            .snapshot_path = snapshot_path,
            .replacement = replacement,
        };
        self.interface = .{
            .vtable = &.{ .drain = drain },
            .buffer = &self.buffer,
            .end = 0,
        };
    }

    fn drain(
        writer: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        const self: *SnapshotMutatingWriter = @alignCast(@fieldParentPtr("interface", writer));
        if (!self.mutated) {
            self.mutated = true;
            var file = std.Io.Dir.createFileAbsolute(
                std.testing.io,
                self.snapshot_path,
                .{ .truncate = true },
            ) catch {
                self.mutation_failed = true;
                return error.WriteFailed;
            };
            defer file.close(std.testing.io);
            file.writeStreamingAll(std.testing.io, self.replacement) catch {
                self.mutation_failed = true;
                return error.WriteFailed;
            };
        }

        const buffered = writer.buffered();
        if (self.output.len - self.output_len < buffered.len) return error.WriteFailed;
        @memcpy(self.output[self.output_len..][0..buffered.len], buffered);
        self.output_len += buffered.len;
        writer.end = 0;

        var consumed: usize = 0;
        for (data, 0..) |part, index| {
            const repeat = if (index == data.len - 1) splat else 1;
            for (0..repeat) |_| {
                if (self.output.len - self.output_len < part.len) return error.WriteFailed;
                @memcpy(self.output[self.output_len..][0..part.len], part);
                self.output_len += part.len;
                consumed += part.len;
            }
        }
        return consumed;
    }

    fn written(self: *const SnapshotMutatingWriter) []const u8 {
        return self.output[0..self.output_len];
    }
};

const SnapshotReplacementHook = struct {
    snapshot_path: []const u8,
    replacement_path: []const u8,
    checks: usize = 0,

    fn check(raw: *anyopaque) !void {
        const self: *SnapshotReplacementHook = @ptrCast(@alignCast(raw));
        self.checks += 1;
        if (self.checks != 2) return;
        try std.Io.Dir.renameAbsolute(
            self.replacement_path,
            self.snapshot_path,
            std.testing.io,
        );
    }
};

fn countSnapshotFiles(snapshot_dir: []const u8) !usize {
    var dir = std.Io.Dir.openDirAbsolute(std.testing.io, snapshot_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(std.testing.io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(std.testing.io)) |entry| {
        if (entry.kind == .file or entry.kind == .sym_link) count += 1;
    }
    return count;
}

fn testSha256Hex(bytes: []const u8) [snapshot_digest_hex_len]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "inline capture rejects one byte beyond encoded limit before directory effects" {
    const alloc = std.testing.allocator;
    const largest_fitting_raw_image = (max_encoded_image_bytes / 4) * 3;
    const bytes = try alloc.alloc(u8, largest_fitting_raw_image + 1);
    defer alloc.free(bytes);
    @memset(bytes, 0);

    try std.testing.expectError(
        error.ImageTooLarge,
        captureInlineImageBytes(
            alloc,
            1,
            "image/png",
            bytes,
            "/path/that/does/not/exist",
        ),
    );
}

test "image normalizer process requires success and preserves operational errors" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell");

    const success_argv = [_][]const u8{ "/bin/sh", "-c", "exit 0" };
    try runImageNormalizerProcess(&success_argv, .{});

    const failure_argv = [_][]const u8{ "/bin/sh", "-c", "exit 7" };
    try std.testing.expectError(
        error.ImagePreparationFailed,
        runImageNormalizerProcess(&failure_argv, .{}),
    );

    const signaled_argv = [_][]const u8{ "/bin/sh", "-c", "kill -TERM $$" };
    try std.testing.expectError(
        error.ImagePreparationFailed,
        runImageNormalizerProcess(&signaled_argv, .{}),
    );

    const sleeping_argv = [_][]const u8{ "/bin/sh", "-c", "exec sleep 10" };
    try std.testing.expectError(
        error.TimedOut,
        runImageNormalizerProcess(&sleeping_argv, .{
            .deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
                .clock = .awake,
                .raw = .fromMilliseconds(10),
            }),
        }),
    );

    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(
        error.Cancelled,
        runImageNormalizerProcess(&sleeping_argv, .{ .cancel_flag = &cancelled }),
    );
}

test "source limit plus one is rejected at admission and at capture without snapshot residue" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "too-large.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\n");
        try file.setLength(std.testing.io, max_image_bytes + 1);
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "too-large.png");
    defer alloc.free(image_path);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer alloc.free(snapshot_dir);
    var attachment = types.ImageAttachment{
        .id = 1,
        .path = @constCast(image_path),
        .media_type = @constCast("image/png"),
    };

    try std.testing.expectError(error.ImageTooLarge, loadImageAttachment(alloc, image_path));
    try std.testing.expectError(error.ImageTooLarge, captureImageSnapshot(alloc, &attachment, snapshot_dir));
    try std.testing.expectEqual(@as(usize, 0), try countSnapshotFiles(snapshot_dir));
}

test "bound capture rejects replacement of the approved file identity" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "approved.png", "replacement.png" }) |name| {
        var file = try tmp.dir.createFile(std.testing.io, name, .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\n" ++ name);
    }
    const approved_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "approved.png");
    defer alloc.free(approved_path);
    const replacement_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "replacement.png");
    defer alloc.free(replacement_path);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer alloc.free(snapshot_dir);

    var approved = try std.Io.Dir.openFileAbsolute(std.testing.io, approved_path, .{
        .follow_symlinks = false,
    });
    const approved_stat = try approved.stat(std.testing.io);
    const approved_identity = pathing.fileIdentity(
        try pathing.descriptorDevice(approved.handle),
        approved_stat,
    );
    approved.close(std.testing.io);

    try std.Io.Dir.renameAbsolute(replacement_path, approved_path, std.testing.io);
    try std.testing.expectError(
        error.ImageTargetChanged,
        captureBoundImageAttachment(
            alloc,
            approved_path,
            approved_identity,
            1,
            snapshot_dir,
            .{},
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), try countSnapshotFiles(snapshot_dir));
}

test "cancelled capture removes every partial artifact" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "cancel.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\ncancel");
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "cancel.png");
    defer alloc.free(image_path);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer alloc.free(snapshot_dir);
    var attachment = types.ImageAttachment{
        .id = 1,
        .path = @constCast(image_path),
        .media_type = @constCast("image/png"),
    };
    const CancelState = struct {
        checks: usize = 0,

        fn check(raw: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.checks += 1;
            if (self.checks == 3) return error.Cancelled;
        }
    };
    var state = CancelState{};

    try std.testing.expectError(
        error.Cancelled,
        captureImageSnapshotWithBudget(
            alloc,
            &attachment,
            snapshot_dir,
            .{ .test_hook = .{ .ctx = &state, .check = CancelState.check } },
        ),
    );
    try std.testing.expectEqual(@as(usize, 3), state.checks);
    try std.testing.expectEqual(@as(usize, 0), try countSnapshotFiles(snapshot_dir));
    try std.testing.expect(attachment.snapshot_path == null);
}

test "capture preserves a source at the exact encoded byte limit" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const largest_fitting_raw_image = (max_encoded_image_bytes / 4) * 3;
    {
        var file = try tmp.dir.createFile(std.testing.io, "exact.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\n");
        try file.setLength(std.testing.io, largest_fitting_raw_image);
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "exact.png");
    defer alloc.free(image_path);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer alloc.free(snapshot_dir);
    var attachment = types.ImageAttachment{
        .id = 1,
        .path = try alloc.dupe(u8, image_path),
        .media_type = try alloc.dupe(u8, "image/png"),
    };
    defer types.freeImageAttachment(alloc, attachment);

    try captureImageSnapshot(alloc, &attachment, snapshot_dir);

    var snapshot = try std.Io.Dir.openFileAbsolute(
        std.testing.io,
        attachment.snapshot_path.?,
        .{},
    );
    defer snapshot.close(std.testing.io);
    try std.testing.expectEqual(
        @as(u64, largest_fitting_raw_image),
        (try snapshot.stat(std.testing.io)).size,
    );
}

test "capture normalizes an oversized encoded image on macOS or rejects locally" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const largest_fitting_raw_image = (max_encoded_image_bytes / 4) * 3;
    const source_size = largest_fitting_raw_image + 1;
    const encoded_png = "iVBORw0KGgoAAAANSUhEUgAAAQAAAACQBAMAAAAVTaiiAAAAMFBMVEUAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABaPxwLAAAAD3RSTlMA3yCAQMAQ759gUDBwkK/koHcMAAABqElEQVR42u3YvUozURAG4Dcnuvoln3w/hSAWuxaCnQFFywRsBYM34IIXoChY2ETtBMGAjY2od2DuwMLCW/AqdP3HwvFEg6ybbUSYAX0fmOY0Oww77J4XREREREREREREREREXxOcX8Sw1BIZhiHXEHmIYKdfvDrs9Im3DDt/xLvCJ3y3CQyItwE7LhRJIhgaEZmHqZkzGCo14fWcwErhMQLcwiCsVKUCFOUGRgJJ4IUJrIw9wZsz3IMavDJ+qmIFHYunsDCeHOFVOVyBhV3pNNAjdzDgwkd0XCYxDBTfBz8yBRMxLAXWzfRvIWW0Dm2H0sS7UuMW2sL0hcQ11Pcg2L1BSvU5grJSHSm9NfwwLkZGEEFTYQgZx4PQVJUjfPBL98/QSZK3loqmn5AxtwpNromM3xH0zE4ix8wklIyK/EeXVvtUhQvbyVReXqXzQegkU7mnFWgoiLeWGxf9hYK3R11jbyJK17heXtUn3j0WpJauJb0JDIhXzzbQq5dXtd93qWHz34cqi15e1RJZR5djxdz6YCdGF7e/HYOIiIiIiIiIiIiIiOjzXgA1X7Msl1OuJQAAAABJRU5ErkJggg==";
    const png = try alloc.alloc(
        u8,
        try std.base64.standard.Decoder.calcSizeForSlice(encoded_png),
    );
    defer alloc.free(png);
    try std.base64.standard.Decoder.decode(png, encoded_png);
    {
        var file = try tmp.dir.createFile(std.testing.io, "normalize.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, png);
        try file.setLength(std.testing.io, source_size);
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "normalize.png");
    defer alloc.free(image_path);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer alloc.free(snapshot_dir);
    var attachment = types.ImageAttachment{
        .id = 1,
        .path = try alloc.dupe(u8, image_path),
        .media_type = try alloc.dupe(u8, "image/png"),
    };
    defer types.freeImageAttachment(alloc, attachment);

    if (comptime builtin.os.tag != .macos) {
        try std.testing.expectError(
            error.ImagePreparationFailed,
            captureImageSnapshot(alloc, &attachment, snapshot_dir),
        );
        try std.testing.expectEqual(@as(usize, 0), try countSnapshotFiles(snapshot_dir));
        try std.testing.expect(attachment.snapshot_path == null);
        return;
    }

    try captureImageSnapshot(alloc, &attachment, snapshot_dir);
    try std.testing.expectEqualStrings("image/jpeg", attachment.media_type);
    var verified = try loadVerifiedSnapshot(alloc, attachment, .{});
    defer verified.deinit(alloc);
    try std.testing.expect(fitsEncodedLimit(verified.bytes.len));
    try std.testing.expectEqual(
        @as(u64, source_size),
        (try std.Io.Dir.cwd().statFile(std.testing.io, image_path, .{})).size,
    );
    try std.testing.expectEqual(@as(usize, 1), try countSnapshotFiles(snapshot_dir));
}

test "capture rejects invalid normalization output without snapshot residue" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const largest_fitting_raw_image = (max_encoded_image_bytes / 4) * 3;
    {
        var file = try tmp.dir.createFile(std.testing.io, "invalid-large.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\n");
        try file.setLength(std.testing.io, largest_fitting_raw_image + 1);
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "invalid-large.png");
    defer alloc.free(image_path);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer alloc.free(snapshot_dir);
    var attachment = types.ImageAttachment{
        .id = 1,
        .path = @constCast(image_path),
        .media_type = @constCast("image/png"),
    };

    try std.testing.expectError(
        error.ImagePreparationFailed,
        captureImageSnapshot(alloc, &attachment, snapshot_dir),
    );
    try std.testing.expectEqual(@as(usize, 0), try countSnapshotFiles(snapshot_dir));
    try std.testing.expect(attachment.snapshot_path == null);
}

test "capture rejects a file that grows past the source limit while streaming" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "growing.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\n");
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "growing.png");
    defer alloc.free(image_path);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer alloc.free(snapshot_dir);
    var attachment = types.ImageAttachment{
        .id = 1,
        .path = @constCast(image_path),
        .media_type = @constCast("image/png"),
    };
    const GrowState = struct {
        path: []const u8,
        checks: usize = 0,

        fn check(raw: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.checks += 1;
            if (self.checks != 2) return;
            var file = try std.Io.Dir.openFileAbsolute(
                std.testing.io,
                self.path,
                .{ .mode = .read_write },
            );
            defer file.close(std.testing.io);
            try file.setLength(std.testing.io, max_image_bytes + 1);
        }
    };
    var state = GrowState{ .path = image_path };

    try std.testing.expectError(
        error.ImageTooLarge,
        captureImageSnapshotWithBudget(
            alloc,
            &attachment,
            snapshot_dir,
            .{ .test_hook = .{ .ctx = &state, .check = GrowState.check } },
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), try countSnapshotFiles(snapshot_dir));
}

test "partial multi-image capture rolls back earlier snapshots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "first.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nfirst");
    }
    const first_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "first.png");
    defer alloc.free(first_path);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const missing_path = try std.fs.path.join(alloc, &.{ root, "missing.png" });
    defer alloc.free(missing_path);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer alloc.free(snapshot_dir);
    const attachment_values = [_]types.ImageAttachment{
        .{
            .id = 1,
            .path = @constCast(first_path),
            .media_type = @constCast("image/png"),
        },
        .{
            .id = 2,
            .path = @constCast(missing_path),
            .media_type = @constCast("image/png"),
        },
    };
    const attachments = try types.dupeImageAttachmentSlice(alloc, &attachment_values);
    defer types.freeImageAttachmentSlice(alloc, attachments);

    try std.testing.expectError(
        error.FileNotFound,
        captureImageSnapshots(alloc, attachments, snapshot_dir, .{}),
    );
    try std.testing.expectEqual(@as(usize, 0), try countSnapshotFiles(snapshot_dir));
    for (attachments) |attachment| {
        try std.testing.expect(attachment.snapshot_path == null);
        try std.testing.expect(attachment.snapshot_sha256 == null);
    }
}

test "snapshot capture rejects a symlinked destination directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "session", .default_dir);
    try tmp.dir.createDir(std.testing.io, "outside", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "outside/sentinel",
        .data = "unchanged",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "source.png",
        .data = "\x89PNG\r\n\x1a\nsource",
    });

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const outside_path = try std.fs.path.join(alloc, &.{ root, "outside" });
    defer alloc.free(outside_path);
    var session_dir = try tmp.dir.openDir(std.testing.io, "session", .{});
    defer session_dir.close(std.testing.io);
    session_dir.symLink(std.testing.io, outside_path, "images", .{
        .is_directory = true,
    }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "filesystem does not permit symlinks"),
        else => return err,
    };

    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source.png");
    defer alloc.free(source_path);
    const snapshot_dir = try std.fs.path.join(alloc, &.{ root, "session", "images" });
    defer alloc.free(snapshot_dir);
    var attachment = try loadImageAttachment(alloc, source_path);
    defer types.freeImageAttachment(alloc, attachment);
    attachment.id = 1;

    try std.testing.expectError(
        error.ImageSnapshotPathUnsafe,
        captureImageSnapshot(alloc, &attachment, snapshot_dir),
    );
    try std.testing.expect(attachment.snapshot_path == null);
    try std.testing.expect(attachment.snapshot_sha256 == null);
    try std.testing.expectEqual(@as(usize, 1), try countSnapshotFiles(outside_path));
}

test "snapshot discard does not follow a replaced destination directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "session", .default_dir);
    try tmp.dir.createDir(std.testing.io, "outside", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "source.png",
        .data = "\x89PNG\r\n\x1a\nsource",
    });

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source.png");
    defer alloc.free(source_path);
    const snapshot_dir = try std.fs.path.join(alloc, &.{ root, "session", "images" });
    defer alloc.free(snapshot_dir);
    var attachment = try loadImageAttachment(alloc, source_path);
    defer types.freeImageAttachment(alloc, attachment);
    attachment.id = 1;
    try captureImageSnapshot(alloc, &attachment, snapshot_dir);

    const leaf = try alloc.dupe(u8, std.fs.path.basename(attachment.snapshot_path.?));
    defer alloc.free(leaf);
    var session_dir = try tmp.dir.openDir(std.testing.io, "session", .{});
    defer session_dir.close(std.testing.io);
    try session_dir.rename("images", session_dir, "images-owned", std.testing.io);
    var outside_dir = try tmp.dir.openDir(std.testing.io, "outside", .{});
    defer outside_dir.close(std.testing.io);
    try outside_dir.writeFile(std.testing.io, .{
        .sub_path = leaf,
        .data = "outside-sentinel",
    });
    const outside_path = try std.fs.path.join(alloc, &.{ root, "outside" });
    defer alloc.free(outside_path);
    session_dir.symLink(std.testing.io, outside_path, "images", .{
        .is_directory = true,
    }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "filesystem does not permit symlinks"),
        else => return err,
    };

    discardImageSnapshot(alloc, &attachment);
    var sentinel = try outside_dir.openFile(std.testing.io, leaf, .{});
    defer sentinel.close(std.testing.io);
    const bytes = try io_mod.readFileToEnd(alloc, &sentinel, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("outside-sentinel", bytes);
}

test "verified snapshot loading rejects a symlink before and after retargeting" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "\x89PNG\r\n\x1a\nsymlink-a";
    const replacement = "\x89PNG\r\n\x1a\nsymlink-b";
    {
        var file = try tmp.dir.createFile(std.testing.io, "a.bin", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, original);
    }
    {
        var file = try tmp.dir.createFile(std.testing.io, "b.bin", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, replacement);
    }
    const path_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "a.bin");
    defer alloc.free(path_a);
    const path_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "b.bin");
    defer alloc.free(path_b);
    tmp.dir.symLink(std.testing.io, path_a, "snapshot-link.bin", .{ .is_directory = false }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "filesystem does not permit symlinks"),
        else => return err,
    };
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const link_path = try std.fs.path.join(alloc, &.{ root, "snapshot-link.bin" });
    defer alloc.free(link_path);
    const digest = testSha256Hex(original);
    const attachment = types.ImageAttachment{
        .id = 1,
        .path = @constCast(path_a),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast(link_path),
        .snapshot_sha256 = @constCast(digest[0..]),
    };

    try std.testing.expectError(
        error.ImageSnapshotPathUnsafe,
        loadVerifiedSnapshot(alloc, attachment, .{}),
    );
    try tmp.dir.deleteFile(std.testing.io, "snapshot-link.bin");
    try tmp.dir.symLink(std.testing.io, path_b, "snapshot-link.bin", .{ .is_directory = false });
    try std.testing.expectError(
        error.ImageSnapshotPathUnsafe,
        loadVerifiedSnapshot(alloc, attachment, .{}),
    );
}

test "verified snapshot loading rejects a symlinked directory component" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "\x89PNG\r\n\x1a\nsymlink-directory";
    try tmp.dir.createDir(std.testing.io, "owned", io_mod.private_dir_permissions);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "owned/snapshot.bin", .data = original });
    const owned_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "owned");
    defer alloc.free(owned_path);
    tmp.dir.symLink(std.testing.io, owned_path, "images-link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "filesystem does not permit symlinks"),
        else => return err,
    };
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const snapshot_path = try std.fs.path.join(alloc, &.{ root, "images-link", "snapshot.bin" });
    defer alloc.free(snapshot_path);
    const digest = testSha256Hex(original);
    const attachment = types.ImageAttachment{
        .id = 1,
        .path = @constCast(snapshot_path),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast(snapshot_path),
        .snapshot_sha256 = @constCast(digest[0..]),
    };
    try std.testing.expectError(error.ImageSnapshotPathUnsafe, loadVerifiedSnapshot(alloc, attachment, .{}));
}

test "image attachment rejects directories before header reads" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    try std.testing.expectError(
        error.NotRegularFile,
        loadImageAttachment(alloc, root),
    );
}

test "verified snapshot loading reads the opened handle after path replacement" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "\x89PNG\r\n\x1a\nopened-handle";
    const replacement = "\x89PNG\r\n\x1a\nreplacement";
    {
        var file = try tmp.dir.createFile(std.testing.io, "snapshot.bin", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, original);
    }
    {
        var file = try tmp.dir.createFile(std.testing.io, "replacement.bin", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, replacement);
    }
    const snapshot_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "snapshot.bin");
    defer alloc.free(snapshot_path);
    const replacement_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "replacement.bin");
    defer alloc.free(replacement_path);
    const digest = testSha256Hex(original);
    const attachment = types.ImageAttachment{
        .id = 1,
        .path = @constCast(snapshot_path),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast(snapshot_path),
        .snapshot_sha256 = @constCast(digest[0..]),
    };
    var hook = SnapshotReplacementHook{
        .snapshot_path = snapshot_path,
        .replacement_path = replacement_path,
    };

    var verified = try loadVerifiedSnapshot(alloc, attachment, .{
        .test_hook = .{ .ctx = &hook, .check = SnapshotReplacementHook.check },
    });
    defer verified.deinit(alloc);

    try std.testing.expectEqualStrings(original, verified.bytes);
    const current = try tmp.dir.readFileAlloc(
        std.testing.io,
        "snapshot.bin",
        alloc,
        .limited(1024),
    );
    defer alloc.free(current);
    try std.testing.expectEqualStrings(replacement, current);
}

test "native serialization keeps verified bytes after same-inode mutation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const original = "\x89PNG\r\n\x1a\nverified-native";
    const replacement = "\x89PNG\r\n\x1a\nreplaced-native";
    {
        var file = try tmp.dir.createFile(std.testing.io, "native.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, original);
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "native.png");
    defer alloc.free(image_path);
    const attachment = try testCapturedAttachment(alloc, &tmp, image_path, 1, "image/png");
    defer types.freeImageAttachment(alloc, attachment);

    var writer = SnapshotMutatingWriter{
        .snapshot_path = attachment.snapshot_path.?,
        .replacement = replacement,
    };
    writer.init(attachment.snapshot_path.?, replacement);
    try writeImageFilePartJson(alloc, &writer.interface, attachment);
    try writer.interface.flush();

    var expected_buf: [128]u8 = undefined;
    const expected = std.base64.standard.Encoder.encode(&expected_buf, original);
    var unexpected_buf: [128]u8 = undefined;
    const unexpected = std.base64.standard.Encoder.encode(&unexpected_buf, replacement);
    try std.testing.expect(writer.mutated);
    try std.testing.expect(!writer.mutation_failed);
    try std.testing.expect(std.mem.find(u8, writer.written(), expected) != null);
    try std.testing.expect(std.mem.find(u8, writer.written(), unexpected) == null);
}

test "capture derives media type from captured bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var file = try tmp.dir.createFile(std.testing.io, "mislabeled.jpg", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\xff\xd8\xfforiginal-jpeg");
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "mislabeled.jpg");
    defer alloc.free(image_path);
    var attachment = types.ImageAttachment{
        .id = 1,
        .path = try alloc.dupe(u8, image_path),
        .media_type = try alloc.dupe(u8, "image/jpeg"),
    };
    defer types.freeImageAttachment(alloc, attachment);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer alloc.free(snapshot_dir);
    const MutationState = struct {
        path: []const u8,
        checks: usize = 0,

        fn check(raw: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.checks += 1;
            if (self.checks != 2) return;
            var file = try std.Io.Dir.createFileAbsolute(
                std.testing.io,
                self.path,
                .{ .truncate = true },
            );
            defer file.close(std.testing.io);
            try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\ncaptured");
        }
    };
    var state = MutationState{ .path = image_path };

    try captureImageSnapshotWithBudget(
        alloc,
        &attachment,
        snapshot_dir,
        .{ .test_hook = .{ .ctx = &state, .check = MutationState.check } },
    );

    try std.testing.expectEqualStrings("image/png", attachment.media_type);
}

test "capture removes final snapshot when digest allocation fails after rename" {
    const base_alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "oom.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\noom");
    }
    const image_path = try io_mod.dirRealpathAlloc(base_alloc, tmp.dir, "oom.png");
    defer base_alloc.free(image_path);
    const snapshot_dir = try test_env.dirJoinPath(base_alloc, tmp.dir, "snapshots");
    defer base_alloc.free(snapshot_dir);
    var attachment = types.ImageAttachment{
        .id = 1,
        .path = @constCast(image_path),
        .media_type = @constCast("image/png"),
    };
    var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = 3 });

    try std.testing.expectError(
        error.OutOfMemory,
        captureImageSnapshot(failing.allocator(), &attachment, snapshot_dir),
    );
    try std.testing.expectEqual(@as(usize, 0), try countSnapshotFiles(snapshot_dir));
    try std.testing.expect(attachment.snapshot_path == null);
    try std.testing.expect(attachment.snapshot_sha256 == null);
}

test "writeImageFilePartJson preserves attached bytes after source replacement or deletion" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const png_a = "\x89PNG\r\n\x1a\nimage-a";
    const png_b = "\x89PNG\r\n\x1a\nimage-b";
    {
        var file = try tmp.dir.createFile(std.testing.io, "image.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, png_a);
    }

    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "image.png");
    defer alloc.free(image_path);
    const attachment = try testCapturedAttachment(alloc, &tmp, image_path, 1, "image/png");
    defer types.freeImageAttachment(alloc, attachment);

    for ([_]enum { replace, delete }{ .replace, .delete }) |change| {
        switch (change) {
            .replace => {
                var file = try tmp.dir.createFile(std.testing.io, "image.png", .{ .truncate = true });
                defer file.close(std.testing.io);
                try file.writeStreamingAll(std.testing.io, png_b);
            },
            .delete => try tmp.dir.deleteFile(std.testing.io, "image.png"),
        }
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeImageFilePartJson(alloc, &out.writer, attachment);
        var expected_buf: [128]u8 = undefined;
        const expected = std.base64.standard.Encoder.encode(&expected_buf, png_a);
        try std.testing.expect(std.mem.find(u8, out.written(), expected) != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "aW1hZ2UtYg==") == null);
    }
}

test "image file part serialization obeys the caller allocator and releases scratch between images" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image_bytes: [32 * 1024]u8 = undefined;
    @memset(&image_bytes, 'x');
    @memcpy(image_bytes[0..8], "\x89PNG\r\n\x1a\n");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "image.png", .data = &image_bytes });
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "image.png");
    defer alloc.free(image_path);
    const attachment = try testCapturedAttachment(alloc, &tmp, image_path, 1, "image/png");
    defer types.freeImageAttachment(alloc, attachment);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, writeImageFilePartJson(failing.allocator(), &out.writer, attachment));
    var scratch_bytes: [96 * 1024]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&scratch_bytes);
    try writeImageFilePartJson(scratch.allocator(), &out.writer, attachment);
    try std.testing.expectEqual(@as(usize, 0), scratch.end_index);
    try writeImageFilePartJson(scratch.allocator(), &out.writer, attachment);
    try std.testing.expectEqual(@as(usize, 0), scratch.end_index);
}

test "writeImageFilePartJson rejects a missing or modified captured snapshot without source fallback" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "image.png", .data = "\x89PNG\r\n\x1a\nimage-a" });
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "image.png");
    defer alloc.free(image_path);
    const attachment = try testCapturedAttachment(alloc, &tmp, image_path, 1, "image/png");
    defer types.freeImageAttachment(alloc, attachment);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    {
        var file = try std.Io.Dir.createFileAbsolute(std.testing.io, attachment.snapshot_path.?, .{ .truncate = true });
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nimage-b");
    }
    try std.testing.expectError(error.ImageSnapshotCorrupt, writeImageFilePartJson(alloc, &out.writer, attachment));
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, attachment.snapshot_path.?);
    try std.testing.expectError(error.FileNotFound, writeImageFilePartJson(alloc, &out.writer, attachment));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "review image replay rejects oversized source before writing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var file = try tmp.dir.createFile(std.testing.io, "oversized.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nsmall");
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "oversized.png");
    defer alloc.free(image_path);
    const attachment = try testCapturedAttachment(alloc, &tmp, image_path, 1, "image/png");
    defer types.freeImageAttachment(alloc, attachment);
    {
        var snapshot = try std.Io.Dir.openFileAbsolute(
            std.testing.io,
            attachment.snapshot_path.?,
            .{ .mode = .read_write },
        );
        defer snapshot.close(std.testing.io);
        try snapshot.setLength(std.testing.io, max_image_bytes + 1);
    }

    var cancel_flag = std.atomic.Value(bool).init(false);
    const deadline = test_env.awakeTimestamp(std.math.maxInt(i64));
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try std.testing.expectError(error.ImageTooLarge, writeReviewImageFilePartJson(
        alloc,
        &out.writer,
        attachment,
        deadline,
        &cancel_flag,
    ));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "review image replay observes cancellation between base64 chunks" {
    const CancelWriter = struct {
        cancel_flag: *std.atomic.Value(bool),
        total_written: usize = 0,
        buffer: [64]u8 = undefined,
        interface: std.Io.Writer = undefined,

        fn init(self: *@This(), cancel_flag: *std.atomic.Value(bool)) void {
            self.* = .{ .cancel_flag = cancel_flag };
            self.interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = &self.buffer,
                .end = 0,
            };
        }

        fn drain(
            writer: *std.Io.Writer,
            data: []const []const u8,
            splat: usize,
        ) std.Io.Writer.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("interface", writer));
            self.total_written += writer.end;
            writer.end = 0;

            var consumed: usize = 0;
            for (data, 0..) |part, index| {
                const repeat = if (index == data.len - 1) splat else 1;
                consumed += part.len * repeat;
            }
            self.total_written += consumed;
            if (self.total_written > 5 * 1024) self.cancel_flag.store(true, .seq_cst);
            return consumed;
        }
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "multi-chunk.png", .{});
        defer file.close(std.testing.io);
        var bytes: [12 * 1024]u8 = undefined;
        @memset(&bytes, 'x');
        @memcpy(bytes[0..8], "\x89PNG\r\n\x1a\n");
        try file.writeStreamingAll(std.testing.io, &bytes);
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "multi-chunk.png");
    defer alloc.free(image_path);
    const attachment = try testCapturedAttachment(alloc, &tmp, image_path, 1, "image/png");
    defer types.freeImageAttachment(alloc, attachment);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var writer = CancelWriter{ .cancel_flag = &cancel_flag };
    writer.init(&cancel_flag);
    const deadline = test_env.awakeTimestamp(std.math.maxInt(i64));

    try std.testing.expectError(error.Cancelled, writeReviewImageFilePartJson(
        alloc,
        &writer.interface,
        attachment,
        deadline,
        &cancel_flag,
    ));
    try std.testing.expect(writer.total_written > 3 * 1024);
    try std.testing.expect(writer.total_written < 16 * 1024);
}

test "in-memory inline capture validates and retains image bytes without a filesystem" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\ninline-payload";
    const attachment = try captureInlineImageBytesInMemory(alloc, 3, "image/png", png);
    defer types.freeImageAttachment(alloc, attachment);

    try std.testing.expectEqual(@as(usize, 3), attachment.id);
    try std.testing.expectEqualStrings("image/png", attachment.media_type);
    try std.testing.expectEqualStrings("inline://image-3", attachment.path);
    try std.testing.expectEqual(@as(?[]const u8, null), attachment.snapshot_path);
    try std.testing.expectEqualStrings(png, attachment.inline_data.?);
    try std.testing.expectEqual(@as(usize, snapshot_digest_hex_len), attachment.snapshot_sha256.?.len);

    var verified = try loadVerifiedSnapshot(alloc, attachment, .{});
    defer verified.deinit(alloc);
    try std.testing.expectEqualStrings(png, verified.bytes);
    try std.testing.expectEqualStrings("image/png", verified.media_type);
}

test "in-memory inline capture rejects invalid input before retaining bytes" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\ninline-payload";

    try std.testing.expectError(error.InvalidImageId, captureInlineImageBytesInMemory(alloc, 0, "image/png", png));
    try std.testing.expectError(error.UnsupportedImageType, captureInlineImageBytesInMemory(alloc, 1, "image/png", ""));
    try std.testing.expectError(error.UnsupportedImageType, captureInlineImageBytesInMemory(alloc, 1, "", png));
    try std.testing.expectError(error.UnsupportedImageType, captureInlineImageBytesInMemory(alloc, 1, "image/png", "not an image"));
    try std.testing.expectError(
        error.ImageSnapshotMediaTypeMismatch,
        captureInlineImageBytesInMemory(alloc, 1, "image/jpeg", png),
    );
    const oversized = try alloc.alloc(u8, max_image_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, 'x');
    @memcpy(oversized[0..8], "\x89PNG\r\n\x1a\n");
    try std.testing.expectError(error.ImageTooLarge, captureInlineImageBytesInMemory(alloc, 1, "image/png", oversized));
}

test "inline snapshot verification rejects corrupted retained bytes" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\ninline-payload";
    const attachment = try captureInlineImageBytesInMemory(alloc, 1, "image/png", png);
    defer types.freeImageAttachment(alloc, attachment);

    var corrupted = attachment;
    corrupted.inline_data = try alloc.dupe(u8, attachment.inline_data.?);
    defer alloc.free(corrupted.inline_data.?);
    corrupted.inline_data.?[9] ^= 1;
    try std.testing.expectError(error.ImageSnapshotCorrupt, loadVerifiedSnapshot(alloc, corrupted, .{}));

    var wrong_type = attachment;
    wrong_type.media_type = @constCast("image/jpeg");
    try std.testing.expectError(error.ImageSnapshotMediaTypeMismatch, loadVerifiedSnapshot(alloc, wrong_type, .{}));

    var missing_digest = attachment;
    missing_digest.snapshot_sha256 = null;
    try std.testing.expectError(error.MissingImageSnapshot, loadVerifiedSnapshot(alloc, missing_digest, .{}));
}

test "localized image badge clipping balances hyperlinks without splitting CJK glyphs" {
    const alloc = std.testing.allocator;
    const close = "\x1b]8;;\x1b\\";
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        for ([_]usize{ 2, 10, 100, std.math.maxInt(usize) }) |id| {
            var label_buf: [64]u8 = undefined;
            const label = try formatImageBadgeLabel(&label_buf, id, locale);
            const cells = display_width.visibleWidth(label);
            try std.testing.expectEqual(cells, imageBadgeVisibleWidth(id, locale));
            for (0..cells + 2) |budget| {
                var out: std.Io.Writer.Allocating = .init(alloc);
                defer out.deinit();
                try writeImageBadgeClipped(&out.writer, id, "/tmp/原图 a#b.png", budget, locale);
                if (budget == 0) {
                    try std.testing.expectEqualStrings("", out.written());
                    continue;
                }
                try std.testing.expect(std.mem.startsWith(u8, out.written(), "\x1b]8;;file:///tmp/%E5%8E%9F%E5%9B%BE%20a%23b.png"));
                try std.testing.expect(std.mem.endsWith(u8, out.written(), close));
                const opener_end = std.mem.find(u8, out.written(), "\x1b\\").? + 2;
                const visible = out.written()[opener_end .. out.written().len - close.len];
                try std.testing.expectEqualStrings(display_width.prefixByWidth(label, budget), visible);
                try std.testing.expect(std.unicode.utf8ValidateSlice(visible));
                try std.testing.expect(display_width.visibleWidth(visible) <= budget);
            }
        }
    }
}

test "localized badge expansion preserves canonical tokens and cursor byte mapping" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{.{ .id = 2, .path = @constCast("/tmp/two.png"), .media_type = @constCast("image/png") }};
    const input = "[Image #2] [Image #99] RAW_TEXT";
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        var placeholder_buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings("[Image #2]", try formatImagePlaceholder(&placeholder_buf, 2));
        var label_buf: [64]u8 = undefined;
        const label = try formatImageBadgeLabel(&label_buf, 2, locale);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const expanded = try expandPlaceholdersWithBadges(alloc, &out.writer, input, &images, "[Image #2]".len, locale);
        try std.testing.expect(expanded.expanded_any);
        try std.testing.expectEqual(@as(?usize, label.len), expanded.cursor_out);
        try std.testing.expect(std.mem.startsWith(u8, out.written(), label));
        try std.testing.expect(std.mem.endsWith(u8, out.written(), " [Image #99] RAW_TEXT"));
        try std.testing.expectEqualStrings("[Image #2] [Image #99] RAW_TEXT", input);
    }
}

test "linked image badges retain local paths but never invent blob file links" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/tmp/local image.png"), .media_type = @constCast("image/png") },
        .{ .id = 2, .path = @constCast(""), .media_type = @constCast("image/png") },
        .{ .id = 3, .path = @constCast("image-sha256-blob"), .media_type = @constCast("image/png") },
        .{ .id = 4, .path = @constCast("inline://image-4"), .media_type = @constCast("image/png") },
    };
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const result = try expandPlaceholdersWithLinkedBadges(alloc, &out.writer, "[Image #1] [Image #2] [Image #3] [Image #4]", &images, null, locale);
        try std.testing.expect(result.expanded_any);
        var expected: std.Io.Writer.Allocating = .init(alloc);
        defer expected.deinit();
        try writeImageBadge(&expected.writer, 1, images[0].path, locale);
        for (images[1..]) |image| {
            try expected.writer.writeByte(' ');
            try i18n.ui_footer.format(&expected.writer, locale, .image_badge, .{image.id});
        }
        try std.testing.expectEqualStrings(expected.written(), out.written());
        try std.testing.expect(std.mem.find(u8, out.written(), "file:///tmp/local%20image.png") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "file://image-") == null);
        try std.testing.expect(std.mem.find(u8, out.written(), "file://inline:") == null);
    }
}
