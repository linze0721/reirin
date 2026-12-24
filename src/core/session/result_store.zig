const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const image_data = @import("../images/image_data.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const artifact_digest = @import("artifact_digest.zig");
const session_child_store = @import("session_child_store.zig");
const json_comparison = @import("../shared/json_comparison.zig");

const Allocator = std.mem.Allocator;

pub const large_result_threshold_bytes: usize = 24 * 1024;
pub const preview_bytes: usize = 16 * 1024;
const inline_metadata_preview_bytes: usize = 4 * 1024;
pub const read_default_bytes: usize = 8 * 1024;
pub const read_max_bytes: usize = 64 * 1024;
pub const full_read_chunk_bytes: usize = 64 * 1024;
// FOFA gateway responses can reach 32 MiB; leave room for rendered text
// overhead so the full stored result remains readable by range and query.
pub const stored_text_max_bytes: usize = 64 * 1024 * 1024;

pub const PreparedResult = struct {
    model_output: []const u8,
    memory: types.ToolResultMemory,
};

const StorageTarget = union(enum) {
    legacy_dir: []const u8,
    managed: *session_child_store.SessionChildCapability,
};

/// Read-only, validated access to persisted tool-result text. The
/// caller chooses bounded raw pages and owns each returned allocation.
pub const ResultReader = struct {
    file: session_child_store.ManagedFile,
    size: usize,

    pub fn deinit(self: *ResultReader) void {
        self.file.deinit();
        self.* = undefined;
    }

    pub fn readPage(
        self: *ResultReader,
        alloc: Allocator,
        offset: usize,
        max_bytes: usize,
    ) ![]u8 {
        if (offset >= self.size or max_bytes == 0) return mem_utils.dupe(alloc, "");
        return self.file.readRange(alloc, offset, @min(max_bytes, self.size - offset));
    }
};

pub fn prepare(
    alloc: Allocator,
    result_dir: ?[]const u8,
    tool_call_id: []const u8,
    tool_name: []const u8,
    output_bytes: usize,
    durable_output: []const u8,
    inline_cap: usize,
) !PreparedResult {
    if (result_dir) |dir| {
        if (output_bytes > large_result_threshold_bytes or
            durable_output.len > inline_cap)
        {
            return prepareStoredResult(
                alloc,
                .{ .legacy_dir = dir },
                tool_call_id,
                tool_name,
                output_bytes,
                durable_output,
            );
        }
        return prepareExternallyBackedInlineResult(
            alloc,
            .{ .legacy_dir = dir },
            tool_call_id,
            tool_name,
            output_bytes,
            durable_output,
        );
    }
    const capped = try cappedInlineOutput(alloc, tool_name, durable_output, inline_cap);
    return .{
        .model_output = capped,
        .memory = .{
            .output_bytes = output_bytes,
            .stored_output_bytes = durable_output.len,
            .truncated = capped.len < durable_output.len,
        },
    };
}

pub fn prepareManaged(
    alloc: Allocator,
    capability: ?*session_child_store.SessionChildCapability,
    tool_call_id: []const u8,
    tool_name: []const u8,
    output_bytes: usize,
    durable_output: []const u8,
    inline_cap: usize,
) !PreparedResult {
    if (capability) |managed| {
        if (output_bytes > large_result_threshold_bytes or
            durable_output.len > inline_cap)
        {
            return prepareStoredResult(
                alloc,
                .{ .managed = managed },
                tool_call_id,
                tool_name,
                output_bytes,
                durable_output,
            );
        }
        return prepareExternallyBackedInlineResult(
            alloc,
            .{ .managed = managed },
            tool_call_id,
            tool_name,
            output_bytes,
            durable_output,
        );
    }
    const capped = try cappedInlineOutput(alloc, tool_name, durable_output, inline_cap);
    return .{
        .model_output = capped,
        .memory = .{
            .output_bytes = output_bytes,
            .stored_output_bytes = durable_output.len,
            .truncated = capped.len < durable_output.len,
        },
    };
}

fn prepareExternallyBackedInlineResult(
    alloc: Allocator,
    target: StorageTarget,
    tool_call_id: []const u8,
    tool_name: []const u8,
    output_bytes: usize,
    durable_output: []const u8,
) !PreparedResult {
    const handle = try makeHandle(alloc, tool_call_id, tool_name, durable_output);
    errdefer mem_utils.free(alloc, handle);
    const model_output = try mem_utils.dupe(alloc, durable_output);
    errdefer mem_utils.free(alloc, model_output);
    const preview = try previewText(alloc, durable_output, inline_metadata_preview_bytes);
    errdefer mem_utils.free(alloc, preview);
    switch (target) {
        .legacy_dir => |dir| try storeLargeResultAtHandle(
            alloc,
            dir,
            handle,
            durable_output,
        ),
        .managed => |capability| try storeLargeResultAtHandleManaged(
            alloc,
            capability,
            handle,
            durable_output,
        ),
    }
    return .{
        .model_output = model_output,
        .memory = .{
            .output_handle = handle,
            .preview = preview,
            .output_bytes = output_bytes,
            .stored_output_bytes = durable_output.len,
            .truncated = false,
        },
    };
}

fn prepareStoredResult(
    alloc: Allocator,
    target: StorageTarget,
    tool_call_id: []const u8,
    tool_name: []const u8,
    output_bytes: usize,
    durable_output: []const u8,
) !PreparedResult {
    const handle = try makeHandle(
        alloc,
        tool_call_id,
        tool_name,
        durable_output,
    );
    errdefer mem_utils.free(alloc, handle);
    const preview = try previewText(alloc, durable_output, preview_bytes);
    errdefer mem_utils.free(alloc, preview);
    const model_output = try formatStoredResultOutput(
        alloc,
        handle,
        preview,
        durable_output.len,
    );
    errdefer mem_utils.free(alloc, model_output);
    switch (target) {
        .legacy_dir => |dir| try storeLargeResultAtHandle(
            alloc,
            dir,
            handle,
            durable_output,
        ),
        .managed => |capability| try storeLargeResultAtHandleManaged(
            alloc,
            capability,
            handle,
            durable_output,
        ),
    }
    return .{
        .model_output = model_output,
        .memory = .{
            .output_handle = handle,
            .preview = preview,
            .output_bytes = output_bytes,
            .stored_output_bytes = durable_output.len,
            .truncated = true,
        },
    };
}

pub fn storeLargeResult(
    alloc: Allocator,
    result_dir: []const u8,
    tool_call_id: []const u8,
    tool_name: []const u8,
    text: []const u8,
) ![]u8 {
    const handle = try makeHandle(alloc, tool_call_id, tool_name, text);
    errdefer mem_utils.free(alloc, handle);
    try storeLargeResultAtHandle(alloc, result_dir, handle, text);
    return handle;
}

fn storeLargeResultAtHandle(
    alloc: Allocator,
    result_dir: []const u8,
    handle: []const u8,
    text: []const u8,
) !void {
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();
    return storeLargeResultAtHandleManaged(
        alloc,
        &capability,
        handle,
        text,
    );
}

pub fn storeToolImages(alloc: Allocator, capability: *session_child_store.SessionChildCapability, call_id: []const u8, tool_name: []const u8, images: []const types.ToolImage) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeByte('[');
    for (images, 0..) |image, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.writeAll("{\"type\":\"image\",\"mimeType\":");
        try std.json.Stringify.value(image.mime_type, .{}, &out.writer);
        try out.writer.writeAll(",\"data\":");
        try std.json.Stringify.value(image.data, .{}, &out.writer);
        if (image.machine) |machine| {
            try out.writer.writeAll(",\"machine\":");
            try std.json.Stringify.value(machine, .{}, &out.writer);
        }
        try out.writer.writeByte('}');
    }
    try out.writer.writeByte(']');
    if (out.written().len > image_data.max_result_frame_bytes) return error.ResultTooLarge;
    const base = try makeHandle(alloc, call_id, tool_name, out.written());
    defer mem_utils.free(alloc, base);
    const handle = try std.fmt.allocPrint(alloc, "image-{s}", .{base});
    errdefer mem_utils.free(alloc, handle);
    try storeLargeResultAtHandleManaged(alloc, capability, handle, out.written());
    return handle;
}

pub fn isImageHandle(handle: []const u8) bool {
    return std.mem.startsWith(u8, handle, "image-result-");
}

pub fn loadToolImages(alloc: Allocator, capability: *session_child_store.SessionChildCapability, handle: []const u8) ![]types.ToolImage {
    if (!isImageHandle(handle)) return error.InvalidResultHandle;
    var reader = try openReaderManaged(alloc, capability, handle);
    defer reader.deinit();
    if (reader.size > image_data.max_result_frame_bytes) return error.ResultTooLarge;
    const bytes = try reader.readPage(alloc, 0, image_data.max_result_frame_bytes);
    defer mem_utils.free(alloc, bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    if (!handleMatchesContentDigest(handle, digest)) return error.ImageArtifactChanged;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return error.InvalidImageArtifact;
    return parseStoredToolImages(alloc, parsed.value.array.items);
}

/// Parses host-owned persisted images. External tool content must instead use
/// image_data.parseToolImages, which cannot assign authenticated machine scope.
pub fn parseStoredToolImages(alloc: Allocator, content: []const std.json.Value) ![]types.ToolImage {
    const images = try image_data.parseToolImages(alloc, content);
    errdefer types.freeToolImages(alloc, images);
    if (images.len != content.len) return error.InvalidImageArtifact;
    for (images, content) |*image, item| {
        if (item.object.get("machine")) |machine| {
            image.machine = switch (machine) {
                .null => null,
                .string => |name| try mem_utils.dupe(alloc, name),
                else => return error.InvalidImageArtifact,
            };
        }
    }
    return images;
}

pub fn storeLargeResultManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    tool_call_id: []const u8,
    tool_name: []const u8,
    text: []const u8,
) ![]u8 {
    const handle = try makeHandle(alloc, tool_call_id, tool_name, text);
    errdefer mem_utils.free(alloc, handle);
    try storeLargeResultAtHandleManaged(alloc, capability, handle, text);
    return handle;
}

/// Bound on one serialized diff content pack (previous + after snapshots of
/// a committed file edit). Oversized packs stay inline and the enclosing
/// record's own size guard covers them.
pub const diff_content_max_bytes: usize = 2 * stored_text_max_bytes;

/// Restored previous/after contents of a committed file presentation.
/// The caller owns both slices; release with deinit.
pub const DiffContentPack = struct {
    previous_content: ?[]u8 = null,
    after_content: ?[]u8 = null,

    pub fn deinit(self: *DiffContentPack, alloc: Allocator) void {
        if (self.previous_content) |content| mem_utils.free(alloc, content);
        if (self.after_content) |content| mem_utils.free(alloc, content);
        self.* = undefined;
    }
};

const diff_content_handle_prefix = "diff-";
const diff_content_handle_suffix = ".json";
const diff_content_digest_hex_bytes = 16;
const diff_content_handle_bytes = diff_content_handle_prefix.len +
    diff_content_digest_hex_bytes + 1 + diff_content_digest_hex_bytes +
    diff_content_handle_suffix.len;

fn isLowerHex(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return false;
    }
    return true;
}

pub fn isDiffContentHandle(handle: []const u8) bool {
    if (handle.len != diff_content_handle_bytes or
        !std.mem.startsWith(u8, handle, diff_content_handle_prefix) or
        !std.mem.endsWith(u8, handle, diff_content_handle_suffix))
    {
        return false;
    }
    const call_start = diff_content_handle_prefix.len;
    const call_end = call_start + diff_content_digest_hex_bytes;
    const content_start = call_end + 1;
    const content_end = content_start + diff_content_digest_hex_bytes;
    return handle[call_end] == '-' and
        isLowerHex(handle[call_start..call_end]) and
        isLowerHex(handle[content_start..content_end]);
}

pub fn diffContentHandleMatchesCall(
    handle: []const u8,
    tool_call_id: []const u8,
) bool {
    if (!isDiffContentHandle(handle)) return false;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tool_call_id, &digest, .{});
    const expected = std.fmt.bytesToHex(digest[0..8].*, .lower);
    const start = diff_content_handle_prefix.len;
    return std.mem.eql(
        u8,
        handle[start .. start + diff_content_digest_hex_bytes],
        &expected,
    );
}

pub fn diffContentHandleMatchesContentDigest(
    handle: []const u8,
    digest: [32]u8,
) bool {
    return isDiffContentHandle(handle) and
        artifact_digest.handleMatchesContentDigest(
            handle,
            diff_content_handle_suffix,
            digest,
        );
}

/// Persists one edit's previous/after snapshots as a single content-addressed
/// artifact in the session result store and returns its handle. Keeping the
/// snapshots out of the event log and recovery checkpoint keeps those records
/// small; readers resolve the handle on demand. `max_bytes` may lower, but
/// never raise, the production serialized-pack limit.
pub fn storeDiffContent(
    alloc: Allocator,
    result_dir: []const u8,
    tool_call_id: []const u8,
    previous_content: ?[]const u8,
    after_content: ?[]const u8,
    max_bytes: usize,
) ![]u8 {
    const pack = try encodeDiffContentPack(alloc, previous_content, after_content, max_bytes);
    defer mem_utils.free(alloc, pack);
    const handle = try makeDiffContentHandle(alloc, tool_call_id, pack);
    errdefer mem_utils.free(alloc, handle);
    try storeLargeResultAtHandle(alloc, result_dir, handle, pack);
    return handle;
}

pub fn storeDiffContentManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    tool_call_id: []const u8,
    previous_content: ?[]const u8,
    after_content: ?[]const u8,
    max_bytes: usize,
) ![]u8 {
    const pack = try encodeDiffContentPack(alloc, previous_content, after_content, max_bytes);
    defer mem_utils.free(alloc, pack);
    const handle = try makeDiffContentHandle(alloc, tool_call_id, pack);
    errdefer mem_utils.free(alloc, handle);
    try storeLargeResultAtHandleManaged(alloc, capability, handle, pack);
    return handle;
}

/// Loads and digest-verifies a pack written by storeDiffContent.
pub fn loadDiffContentManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    tool_call_id: []const u8,
    handle: []const u8,
) !DiffContentPack {
    if (!diffContentHandleMatchesCall(handle, tool_call_id)) {
        return error.InvalidResultHandle;
    }
    var reader = try openReaderManaged(alloc, capability, handle);
    defer reader.deinit();
    if (reader.size > diff_content_max_bytes) return error.ResultTooLarge;
    const bytes = try reader.readPage(alloc, 0, diff_content_max_bytes);
    defer mem_utils.free(alloc, bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    if (!diffContentHandleMatchesContentDigest(handle, digest)) {
        return error.DiffContentArtifactChanged;
    }
    const Wire = struct {
        previous_content: ?[]const u8 = null,
        after_content: ?[]const u8 = null,
    };
    var parsed = std.json.parseFromSlice(Wire, alloc, bytes, .{
        .allocate = .alloc_always,
        .max_value_len = diff_content_max_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidDiffContentArtifact,
    };
    defer parsed.deinit();
    var pack: DiffContentPack = .{};
    errdefer pack.deinit(alloc);
    if (parsed.value.previous_content) |content| {
        pack.previous_content = try mem_utils.dupe(alloc, content);
    }
    if (parsed.value.after_content) |content| {
        pack.after_content = try mem_utils.dupe(alloc, content);
    }
    return pack;
}

fn encodeDiffContentPack(
    alloc: Allocator,
    previous_content: ?[]const u8,
    after_content: ?[]const u8,
    max_bytes: usize,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.writeAll("{\"previous_content\":") catch return error.OutOfMemory;
    json_comparison.writeOptionalString(&out.writer, previous_content) catch return error.OutOfMemory;
    out.writer.writeAll(",\"after_content\":") catch return error.OutOfMemory;
    json_comparison.writeOptionalString(&out.writer, after_content) catch return error.OutOfMemory;
    out.writer.writeByte('}') catch return error.OutOfMemory;
    if (out.written().len > @min(max_bytes, diff_content_max_bytes)) return error.DiffContentTooLarge;
    return try out.toOwnedSlice();
}

fn makeDiffContentHandle(alloc: Allocator, tool_call_id: []const u8, pack: []const u8) ![]u8 {
    var content_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(pack, &content_digest, .{});
    const content_hex = std.fmt.bytesToHex(content_digest[0..8].*, .lower);
    var call_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tool_call_id, &call_digest, .{});
    const call_hex = std.fmt.bytesToHex(call_digest[0..8].*, .lower);
    return std.fmt.allocPrint(
        alloc,
        "diff-{s}-{s}.json",
        .{ &call_hex, &content_hex },
    );
}

fn storeLargeResultAtHandleManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    text: []const u8,
) !void {
    var entry = try capability.ensureFileWithSize(
        alloc,
        .tool_results,
        handle,
        text,
    );
    entry.deinit(alloc);
}

pub fn formatStoredResultOutput(alloc: Allocator, handle: []const u8, preview: []const u8, stored_bytes: usize) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "<tool_result_preview handle=\"{s}\" stored_bytes=\"{d}\">\n{s}\n</tool_result_preview>",
        .{ handle, stored_bytes, preview },
    );
}

pub fn readByRange(alloc: Allocator, result_dir: []const u8, handle: []const u8, start_byte: usize, byte_count: usize) ![]u8 {
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .read_only,
    );
    defer capability.deinit();
    return readByRangeManaged(
        alloc,
        &capability,
        handle,
        start_byte,
        byte_count,
    );
}

pub fn readByRangeManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    start_byte: usize,
    byte_count: usize,
) ![]u8 {
    const page = try readPageManaged(alloc, capability, handle, start_byte, byte_count);
    defer page.deinit(alloc);
    return formatPage(alloc, handle, page);
}

/// One byte range of a stored result. `start_byte` is 1-based and
/// `end_byte` inclusive, both on UTF-8 boundaries; `text` is caller-owned.
pub const Page = struct {
    start_byte: usize,
    end_byte: usize,
    total_bytes: usize,
    text: []u8,

    pub fn deinit(self: Page, alloc: Allocator) void {
        mem_utils.free(alloc, self.text);
    }
};

pub fn readPageManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    start_byte: usize,
    byte_count: usize,
) !Page {
    try validateHandle(handle);
    const text = try readStoredTextManaged(alloc, capability, handle);
    defer mem_utils.free(alloc, text);
    const start = if (start_byte == 0) 0 else @min(start_byte - 1, text.len);
    const requested = @min(if (byte_count == 0) read_default_bytes else byte_count, read_max_bytes);
    const end = @min(text.len, start + requested);
    const safe_start = text_utils.utf8ForwardBoundary(text, start);
    const safe_end = text_utils.utf8BackwardBoundary(text, end);
    return .{
        .start_byte = safe_start + 1,
        .end_byte = safe_end,
        .total_bytes = text.len,
        .text = try mem_utils.dupe(alloc, text[safe_start..safe_end]),
    };
}

/// The model-visible `<stored_result_page>` view of one page.
pub fn formatPage(alloc: Allocator, handle: []const u8, page: Page) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "<stored_result_page handle=\"{s}\" start_byte=\"{d}\" end_byte=\"{d}\" total_bytes=\"{d}\">\n{s}\n</stored_result_page>",
        .{ handle, page.start_byte, page.end_byte, page.total_bytes, page.text },
    );
}

pub fn readForReplayManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    expected_bytes: usize,
) ![]u8 {
    if (expected_bytes > stored_text_max_bytes) return error.ResultSizeUnsupported;
    const stat = try statManaged(capability, handle);
    if (stat.size != expected_bytes) return error.ResultSizeMismatch;
    const text = try readStoredTextManaged(alloc, capability, handle);
    if (text.len != expected_bytes) {
        mem_utils.free(alloc, text);
        return error.ResultSizeMismatch;
    }
    return text;
}

pub fn searchByQuery(alloc: Allocator, result_dir: []const u8, handle: []const u8, query: []const u8) ![]u8 {
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .read_only,
    );
    defer capability.deinit();
    return searchByQueryManaged(alloc, &capability, handle, query);
}

pub fn searchByQueryManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    query: []const u8,
) ![]u8 {
    const found = try searchMatchesManaged(alloc, capability, handle, query);
    defer found.deinit(alloc);
    return formatMatches(alloc, handle, found);
}

/// Lines of a stored result containing a literal query, as `N line\n`
/// rows. `truncated` means the match or byte cap stopped the scan.
/// `query` is the trimmed query, borrowed from the caller's input.
pub const Matches = struct {
    query: []const u8,
    text: []u8,
    match_count: usize,
    truncated: bool,

    pub fn deinit(self: Matches, alloc: Allocator) void {
        mem_utils.free(alloc, self.text);
    }
};

const query_max_matches = 50;

pub fn searchMatchesManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    query: []const u8,
) !Matches {
    try validateHandle(handle);
    const trimmed_query = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed_query.len == 0) return error.InvalidQuery;
    const text = try readStoredTextManaged(alloc, capability, handle);
    defer mem_utils.free(alloc, text);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    var line_iter = std.mem.splitScalar(u8, text, '\n');
    while (line_iter.next()) |line| {
        try lines.append(alloc, line);
    }
    // Drop trailing empty sentinel produced by trailing '\n' so EOF line count is exact.
    if (lines.items.len > 0 and text.len > 0 and text[text.len - 1] == '\n') {
        _ = lines.pop();
    }

    const Window = struct { start: usize, end: usize };
    var windows: std.ArrayList(Window) = .empty;
    defer windows.deinit(alloc);
    var matches: usize = 0;
    var truncated = false;
    for (lines.items, 0..) |line, idx| {
        if (std.mem.find(u8, line, trimmed_query) == null) continue;
        if (matches >= query_max_matches) {
            truncated = true;
            break;
        }
        matches += 1;
        const w_start = if (idx > 0) idx - 1 else 0;
        const w_end = @min(lines.items.len - 1, idx + 4);
        if (windows.items.len > 0 and w_start <= windows.items[windows.items.len - 1].end + 1) {
            windows.items[windows.items.len - 1].end = @max(windows.items[windows.items.len - 1].end, w_end);
        } else {
            try windows.append(alloc, .{ .start = w_start, .end = w_end });
        }
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    var last_emitted_idx: ?usize = null;
    outer: for (windows.items) |win| {
        var idx = win.start;
        while (idx <= win.end) : (idx += 1) {
            const raw_line = lines.items[idx];
            const is_match = std.mem.find(u8, raw_line, trimmed_query) != null;
            // Oversized non-matching context lines (e.g., minified single-line JSON
            // blobs) must not exhaust the response budget and starve the matching line.
            if (!is_match and raw_line.len > 4 * 1024) continue;
            if (out.written().len >= read_max_bytes) {
                truncated = true;
                break :outer;
            }
            var prefix_buf: [32]u8 = undefined;
            const prefix = std.fmt.bufPrint(&prefix_buf, "{d} ", .{idx + 1}) catch unreachable;
            const needs_sep = if (last_emitted_idx) |prev| idx > prev + 1 else false;
            const sep_len: usize = if (needs_sep) 4 else 0;
            const rem = read_max_bytes -| out.written().len;
            if (rem <= sep_len + prefix.len) {
                truncated = true;
                break :outer;
            }
            if (needs_sep) try out.writer.writeAll("---\n");
            try out.writer.writeAll(prefix);
            const body_rem = read_max_bytes -| out.written().len;
            const cut = text_utils.utf8BackwardBoundary(raw_line, @min(raw_line.len, body_rem));
            if (cut < raw_line.len) truncated = true;
            if (cut > 0) try out.writer.writeAll(raw_line[0..cut]);
            if (out.written().len < read_max_bytes) {
                try out.writer.writeByte('\n');
            }
            last_emitted_idx = idx;
        }
    }
    return .{ .query = trimmed_query, .text = try out.toOwnedSlice(), .match_count = matches, .truncated = truncated };
}

/// The model-visible `<tool_result_query>` view of a query's matches.
pub fn formatMatches(alloc: Allocator, handle: []const u8, found: Matches) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try out.writer.print("<tool_result_query handle=\"{s}\">\nquery: ", .{handle});
    try std.json.Stringify.value(found.query, .{}, &out.writer);
    try out.writer.writeAll("\n");
    try out.writer.writeAll(found.text);
    if (found.match_count == 0) try out.writer.writeAll("(no matches)\n");
    try out.writer.writeAll("</tool_result_query>");
    return try out.toOwnedSlice();
}

pub fn statManaged(
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
) !session_child_store.ManagedStat {
    try validateHandle(handle);
    return capability.stat(.tool_results, handle) catch |err| switch (err) {
        error.FileNotFound => error.ResultHandleNotFound,
        else => err,
    };
}

/// Opens a persisted tool result for bounded read-only pages. This never
/// materializes the full sidecar in memory.
pub fn openReaderManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
) !ResultReader {
    try validateHandle(handle);
    var file = capability.openFileReadOnly(alloc, .tool_results, handle) catch |err| switch (err) {
        error.FileNotFound => return error.ResultHandleNotFound,
        else => return err,
    };
    errdefer file.deinit();
    const stat = try file.stat();
    const size = std.math.cast(usize, stat.size) orelse {
        return error.ResultTooLarge;
    };
    return .{ .file = file, .size = size };
}

pub fn deleteManaged(
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
) !void {
    try validateHandle(handle);
    capability.delete(.tool_results, handle) catch |err| switch (err) {
        error.FileNotFound => return error.ResultHandleNotFound,
        else => return err,
    };
}

fn cappedInlineOutput(alloc: Allocator, tool_name: []const u8, text: []const u8, max_bytes: usize) ![]u8 {
    const marker = try std.fmt.allocPrint(
        alloc,
        "\n... [tool result truncated for {s}: original {d} bytes; cap is {d} bytes]\n",
        .{ tool_name, text.len, max_bytes },
    );
    defer mem_utils.free(alloc, marker);
    if (text.len <= max_bytes) return try mem_utils.dupe(alloc, text);
    const prefix_cap = if (max_bytes > marker.len) max_bytes - marker.len else 0;
    const prefix_len = text_utils.utf8BackwardBoundary(text, prefix_cap);
    if (prefix_len == 0) return try mem_utils.dupe(alloc, marker);
    return try std.mem.concat(alloc, u8, &.{ text[0..prefix_len], marker });
}

pub fn previewText(alloc: Allocator, text: []const u8, max_bytes: usize) ![]u8 {
    if (text.len <= max_bytes) return try mem_utils.dupe(alloc, text);
    var marker_buf: [96]u8 = undefined;
    const max_marker = std.fmt.bufPrint(
        &marker_buf,
        "\n<truncated omitted_bytes=\"{d}\"/>\n",
        .{text.len},
    ) catch unreachable;
    if (max_bytes < max_marker.len + 32) {
        return try mem_utils.dupe(alloc, text_utils.utf8PrefixByBytes(text, max_bytes));
    }
    const avail = max_bytes - max_marker.len;
    const head_target = avail / 2;
    const tail_target = avail - head_target;

    var head_end = text_utils.utf8BackwardBoundary(text, @min(head_target, text.len));
    if (std.mem.lastIndexOfScalar(u8, text[0..head_end], '\n')) |nl| {
        if (nl > head_end / 2) head_end = nl;
    }
    var tail_start = if (text.len > tail_target) text.len - tail_target else head_end;
    if (tail_start < head_end) tail_start = head_end;
    tail_start = text_utils.utf8ForwardBoundary(text, tail_start);
    if (std.mem.indexOfScalarPos(u8, text, tail_start, '\n')) |nl| {
        if (nl + 1 < text.len and (nl - tail_start) < (text.len - tail_start) / 2) {
            tail_start = nl + 1;
        }
    }
    if (tail_start < head_end) tail_start = head_end;
    const omitted = tail_start - head_end;
    const marker = std.fmt.bufPrint(
        &marker_buf,
        "\n<truncated omitted_bytes=\"{d}\"/>\n",
        .{omitted},
    ) catch unreachable;
    return try std.mem.concat(alloc, u8, &.{ text[0..head_end], marker, text[tail_start..] });
}

fn makeHandle(alloc: Allocator, tool_call_id: []const u8, tool_name: []const u8, text: []const u8) ![]u8 {
    var content_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &content_digest, .{});
    const content_hex = std.fmt.bytesToHex(content_digest[0..8].*, .lower);
    var call_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tool_call_id, &call_digest, .{});
    const call_hex = std.fmt.bytesToHex(call_digest[0..8].*, .lower);
    const safe_tool = try safeHandlePart(alloc, tool_name);
    defer mem_utils.free(alloc, safe_tool);
    return std.fmt.allocPrint(
        alloc,
        "result-{s}-{s}-{s}.txt",
        .{ safe_tool, &call_hex, &content_hex },
    );
}

pub fn isStoredTextHandle(handle: []const u8) bool {
    return std.mem.startsWith(u8, handle, "result-") and
        std.mem.endsWith(u8, handle, ".txt");
}

pub fn handleMatchesContentDigest(
    handle: []const u8,
    digest: [32]u8,
) bool {
    return artifact_digest.handleMatchesContentDigest(
        handle,
        ".txt",
        digest,
    );
}

fn safeHandlePart(alloc: Allocator, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    var wrote = false;
    for (text) |byte| {
        if (out.written().len >= 48) break;
        const safe = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
        try out.writer.writeByte(if (safe) byte else '-');
        wrote = true;
    }
    if (!wrote) try out.writer.writeAll("call");
    return try out.toOwnedSlice();
}

fn readStoredTextManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
) ![]u8 {
    var file = capability.openFileReadOnly(
        alloc,
        .tool_results,
        handle,
    ) catch |err| switch (err) {
        error.FileNotFound => return error.ResultHandleNotFound,
        else => return err,
    };
    defer file.deinit();
    return file.readToEnd(alloc, stored_text_max_bytes);
}

fn validateHandle(handle: []const u8) !void {
    if (isImageHandle(handle)) return validateHandle(handle[6..]);
    if (handle.len == 0 or handle.len > 160) return error.InvalidHandle;
    if (std.mem.find(u8, handle, "..") != null) return error.InvalidHandle;
    for (handle) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.';
        if (!ok) return error.InvalidHandle;
    }
}

test "diff content packs round trip, bound, and reject tampering" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const handle = try storeDiffContent(alloc, dir, "call-edit-1", "line one\nline two\n", "line one\nline 2\n", diff_content_max_bytes);
    defer alloc.free(handle);
    try std.testing.expect(isDiffContentHandle(handle));
    try std.testing.expect(!isDiffContentHandle("result-shell.txt"));

    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();
    var pack = try loadDiffContentManaged(
        alloc,
        &capability,
        "call-edit-1",
        handle,
    );
    defer pack.deinit(alloc);
    try std.testing.expectEqualStrings("line one\nline two\n", pack.previous_content.?);
    try std.testing.expectEqualStrings("line one\nline 2\n", pack.after_content.?);
    try std.testing.expectError(
        error.InvalidResultHandle,
        loadDiffContentManaged(alloc, &capability, "call-edit-2", handle),
    );

    // Null snapshots survive the round trip.
    const partial = try storeDiffContent(alloc, dir, "call-edit-2", null, "created\n", diff_content_max_bytes);
    defer alloc.free(partial);
    var partial_pack = try loadDiffContentManaged(
        alloc,
        &capability,
        "call-edit-2",
        partial,
    );
    defer partial_pack.deinit(alloc);
    try std.testing.expect(partial_pack.previous_content == null);
    try std.testing.expectEqualStrings("created\n", partial_pack.after_content.?);

    // A tampered artifact fails the content digest check.
    var rewritten = try capability.atomicReplace(alloc, .tool_results, handle, "{\"previous_content\":\"forged\",\"after_content\":null}");
    rewritten.deinit(alloc);
    try std.testing.expectError(
        error.DiffContentArtifactChanged,
        loadDiffContentManaged(alloc, &capability, "call-edit-1", handle),
    );

    // Handles from other artifact families are rejected before any read.
    try std.testing.expectError(
        error.InvalidResultHandle,
        loadDiffContentManaged(
            alloc,
            &capability,
            "call-edit-1",
            "result-shell.txt",
        ),
    );
}

test "diff content pack limit includes serialized JSON overhead" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const encoded = "{\"previous_content\":null,\"after_content\":\"\\n\"}";
    try std.testing.expectError(
        error.DiffContentTooLarge,
        storeDiffContent(alloc, dir, "call-boundary", null, "\n", encoded.len - 1),
    );
    const handle = try storeDiffContent(alloc, dir, "call-boundary", null, "\n", encoded.len);
    defer alloc.free(handle);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        dir,
        .tool_results,
        .read_only,
    );
    defer capability.deinit();
    const stored = try readStoredTextManaged(alloc, &capability, handle);
    defer alloc.free(stored);
    try std.testing.expectEqualStrings(encoded, stored);
}

test "diff content encoding propagates every allocation failure" {
    const backing = std.testing.allocator;
    const previous = "before\n" ** 800;
    const after = "after\n" ** 800;
    var probe = std.testing.FailingAllocator.init(backing, .{});
    const encoded = try encodeDiffContentPack(
        probe.allocator(),
        previous,
        after,
        diff_content_max_bytes,
    );
    probe.allocator().free(encoded);
    const allocation_count = probe.alloc_index;
    try std.testing.expect(allocation_count > 1);

    for (0..allocation_count) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            backing,
            .{ .fail_index = fail_index },
        );
        try std.testing.expectError(
            error.OutOfMemory,
            encodeDiffContentPack(failing.allocator(), previous, after, diff_content_max_bytes),
        );
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "saved preparation externalizes small results" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const prepared = try prepare(
        alloc,
        dir,
        "call-small",
        "read_file",
        4,
        "done",
        64 * 1024,
    );
    defer alloc.free(prepared.model_output);
    defer if (prepared.memory.output_handle) |handle| alloc.free(@constCast(handle));
    defer if (prepared.memory.preview) |preview| alloc.free(@constCast(preview));

    const handle = prepared.memory.output_handle orelse return error.TestExpectedResultHandle;
    const stored = try readByRange(
        alloc,
        dir,
        handle,
        0,
        16,
    );
    defer alloc.free(stored);
    try std.testing.expect(std.mem.find(u8, stored, "total_bytes=\"4\"") != null);
    try std.testing.expect(std.mem.find(u8, stored, "\ndone\n") != null);
}

test "inline cap and stored preview keep complete codepoints" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;

    const inline_text = "x" ++ ("\xc3\xa9" ** 300);
    for ([_]usize{ 128, 129 }) |cap| {
        const prepared = try prepare(alloc, null, "call/2", "grep_files", inline_text.len, inline_text, cap);
        defer alloc.free(prepared.model_output);
        const marker_start = std.mem.find(u8, prepared.model_output, "\n... [tool result truncated").?;
        const prefix = prepared.model_output[0..marker_start];
        try std.testing.expect(std.unicode.utf8ValidateSlice(prefix));
        try std.testing.expect(std.mem.endsWith(u8, prefix, "\xc3\xa9"));
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const stored_text = "x" ++ ("\xc3\xa9" ** 13000);
    const stored = try prepare(alloc, dir, "call/3", "run_command", stored_text.len, stored_text, 64 * 1024);
    defer alloc.free(stored.model_output);
    defer alloc.free(@constCast(stored.memory.output_handle.?));
    defer alloc.free(@constCast(stored.memory.preview.?));
    try std.testing.expect(stored.memory.truncated);
    try std.testing.expect(stored.memory.preview.?.len <= preview_bytes);
    try std.testing.expect(stored.memory.preview.?.len > 15 * 1024);
    try std.testing.expect(std.mem.startsWith(u8, stored.memory.preview.?, "x\xc3\xa9"));
    try std.testing.expect(std.mem.endsWith(u8, stored.memory.preview.?, "\xc3\xa9"));
    try std.testing.expect(std.mem.find(u8, stored.memory.preview.?, "<truncated omitted_bytes=\"") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(stored.memory.preview.?));
}

test "large result handles never expose token-shaped call ids" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    var bytes = [_]u8{'x'} ** (large_result_threshold_bytes + 1);
    const secret_id = "sk-abcdefghijklmnop";
    const prepared = try prepare(
        alloc,
        dir,
        secret_id,
        "read_file",
        bytes.len,
        bytes[0..],
        bytes.len,
    );
    defer alloc.free(prepared.model_output);
    defer alloc.free(@constCast(prepared.memory.output_handle.?));
    defer alloc.free(@constCast(prepared.memory.preview.?));

    try std.testing.expect(
        std.mem.find(u8, prepared.memory.output_handle.?, secret_id) == null,
    );
    try std.testing.expect(
        std.mem.find(u8, prepared.model_output, secret_id) == null,
    );
}

const PrepareRoute = enum {
    legacy,
    managed,
};

fn expectStoredResultPreparationLeavesNoOrphan(route: PrepareRoute) !void {
    const base = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const dir = try io_mod.dirRealpathAlloc(base, tmp.dir, "results");
    defer base.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        base,
        dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    // A zero inline cap enters stored preparation without a large payload in
    // every allocation-failure iteration.
    const bytes = "stored result";
    var reached_success = false;
    var fail_index: usize = 0;
    while (fail_index < 128) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(
            base,
            .{ .fail_index = fail_index },
        );
        const alloc = failing.allocator();
        const prepared_result = switch (route) {
            .legacy => prepare(
                alloc,
                dir,
                "call",
                "read_file",
                bytes.len,
                bytes[0..],
                0,
            ),
            .managed => prepareManaged(
                alloc,
                &capability,
                "call",
                "read_file",
                bytes.len,
                bytes[0..],
                0,
            ),
        };
        if (prepared_result) |prepared| {
            defer mem_utils.free(alloc, @constCast(prepared.model_output));
            defer if (prepared.memory.output_handle) |handle| {
                mem_utils.free(alloc, @constCast(handle));
            };
            defer if (prepared.memory.preview) |preview| {
                mem_utils.free(alloc, @constCast(preview));
            };
            if (prepared.memory.output_handle) |handle| {
                try deleteManaged(&capability, handle);
            }
            reached_success = true;
            break;
        } else |_| {
            var entries = try capability.iterate(base, .tool_results);
            defer entries.deinit();
            try std.testing.expectEqual(@as(usize, 0), entries.names.len);
        }
    }
    try std.testing.expect(reached_success);
}

test "stored result preparation removes committed files on later allocation failure across storage routes" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    for (std.enums.values(PrepareRoute)) |route| {
        try expectStoredResultPreparationLeavesNoOrphan(route);
    }
}

fn expectExistingStoredResultSurvivesPreparationFailure(
    route: PrepareRoute,
) !void {
    const base = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const dir = try io_mod.dirRealpathAlloc(base, tmp.dir, "results");
    defer base.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        base,
        dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    // Exercise the same stored-preparation transaction via the inline cap;
    // payload size is unrelated to preserving a preexisting handle.
    const bytes = "existing stored result";
    const seeded_handle = try storeLargeResultManaged(
        base,
        &capability,
        "call",
        "read_file",
        bytes[0..],
    );
    defer base.free(seeded_handle);
    defer deleteManaged(&capability, seeded_handle) catch {};

    var reached_success = false;
    var fail_index: usize = 0;
    while (fail_index < 128) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(
            base,
            .{ .fail_index = fail_index },
        );
        const alloc = failing.allocator();
        const prepared_result = switch (route) {
            .legacy => prepare(
                alloc,
                dir,
                "call",
                "read_file",
                bytes.len,
                bytes[0..],
                0,
            ),
            .managed => prepareManaged(
                alloc,
                &capability,
                "call",
                "read_file",
                bytes.len,
                bytes[0..],
                0,
            ),
        };
        if (prepared_result) |prepared| {
            defer mem_utils.free(alloc, @constCast(prepared.model_output));
            defer if (prepared.memory.output_handle) |handle| {
                mem_utils.free(alloc, @constCast(handle));
            };
            defer if (prepared.memory.preview) |preview| {
                mem_utils.free(alloc, @constCast(preview));
            };
            reached_success = true;
            break;
        } else |_| {
            const stored = try readPageManaged(
                base,
                &capability,
                seeded_handle,
                1,
                bytes.len,
            );
            defer stored.deinit(base);
            try std.testing.expectEqualStrings(bytes, stored.text);
        }
    }
    try std.testing.expect(reached_success);
}

test "preparation failure preserves an existing deterministic handle across storage routes" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    for (std.enums.values(PrepareRoute)) |route| {
        try expectExistingStoredResultSurvivesPreparationFailure(route);
    }
}

test "stored result reads support ranges and literal queries" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const handle = try storeLargeResult(alloc, dir, "call", "grep_files", "alpha\nneedle one\nbeta\nneedle two\n");
    defer alloc.free(handle);
    const ranged = try readByRange(alloc, dir, handle, 1, 5);
    defer alloc.free(ranged);
    try std.testing.expect(std.mem.find(u8, ranged, "alpha") != null);

    const queried = try searchByQuery(alloc, dir, handle, "needle");
    defer alloc.free(queried);
    try std.testing.expect(std.mem.find(u8, queried, "needle one") != null);
    try std.testing.expect(std.mem.find(u8, queried, "needle two") != null);
}

test "web_search FOFA stored results above 8 MiB remain readable" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const padding_bytes: usize = 8 * 1024 * 1024;
    const tail_marker = "FOFA_STORED_RESULT_TAIL";
    const output = try alloc.alloc(u8, padding_bytes + 1 + tail_marker.len);
    defer alloc.free(output);
    @memset(output[0..padding_bytes], 'x');
    output[padding_bytes] = '\n';
    @memcpy(output[padding_bytes + 1 ..], tail_marker);

    const prepared = try prepare(alloc, dir, "fofa-large", "web_search", output.len, output, read_max_bytes);
    defer alloc.free(prepared.model_output);
    defer alloc.free(@constCast(prepared.memory.output_handle.?));
    defer alloc.free(@constCast(prepared.memory.preview.?));
    try std.testing.expectEqual(output.len, prepared.memory.stored_output_bytes);
    try std.testing.expect(prepared.memory.truncated);
    const handle = prepared.memory.output_handle.?;

    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        dir,
        .tool_results,
        .read_only,
    );
    defer capability.deinit();

    const tail = try readPageManaged(alloc, &capability, handle, padding_bytes + 2, tail_marker.len);
    defer tail.deinit(alloc);
    try std.testing.expectEqual(padding_bytes + 2, tail.start_byte);
    try std.testing.expectEqual(output.len, tail.end_byte);
    try std.testing.expectEqual(output.len, tail.total_bytes);
    try std.testing.expectEqualStrings(tail_marker, tail.text);

    const found = try searchMatchesManaged(alloc, &capability, handle, tail_marker);
    defer found.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), found.match_count);
    try std.testing.expect(!found.truncated);
    try std.testing.expectEqualStrings("2 " ++ tail_marker ++ "\n", found.text);
}

test "searchMatchesManaged inserts gap separators around skipped oversized context lines" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const huge = "z" ** (5 * 1024);
    const content = huge ++ "\nMATCH_ONE\n" ++ huge ++ "\nafter_line\n";
    const handle = try storeLargeResult(alloc, dir, "call-gap", "grep_files", content);
    defer alloc.free(handle);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        dir,
        .tool_results,
        .read_only,
    );
    defer capability.deinit();

    const found = try searchMatchesManaged(alloc, &capability, handle, "MATCH_ONE");
    defer found.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), found.match_count);
    try std.testing.expect(!found.truncated);
    try std.testing.expectEqualStrings("2 MATCH_ONE\n---\n4 after_line\n", found.text);
}

test "range reads snap to utf8 rune boundaries" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const handle = try storeLargeResult(alloc, dir, "call", "grep_files", "ab\xc3\xa9\xc3\xa9cd");
    defer alloc.free(handle);

    const tail = try readByRange(alloc, dir, handle, 4, 3);
    defer alloc.free(tail);
    try std.testing.expect(std.mem.find(u8, tail, "start_byte=\"5\" end_byte=\"6\"") != null);
    try std.testing.expect(std.mem.find(u8, tail, "\n\xc3\xa9\n") != null);

    const head = try readByRange(alloc, dir, handle, 1, 3);
    defer alloc.free(head);
    try std.testing.expect(std.mem.find(u8, head, "start_byte=\"1\" end_byte=\"2\"") != null);
    try std.testing.expect(std.mem.find(u8, head, "\nab\n") != null);
}

test "managed result reader reaches head middle and tail through bounded pages" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    try content.appendSlice(alloc, "FULL_READER_HEAD\n");
    try content.appendNTimes(alloc, 'x', 3 * full_read_chunk_bytes);
    try content.appendSlice(alloc, "\nFULL_READER_TAIL\n");
    const handle = try storeLargeResultManaged(
        alloc,
        &capability,
        "full-reader",
        "read_file",
        content.items,
    );
    defer alloc.free(handle);
    defer deleteManaged(&capability, handle) catch {};

    var reader = try openReaderManaged(alloc, &capability, handle);
    defer reader.deinit();
    try std.testing.expectEqual(content.items.len, reader.size);

    const head = try reader.readPage(alloc, 0, full_read_chunk_bytes);
    defer alloc.free(head);
    try std.testing.expect(std.mem.startsWith(u8, head, "FULL_READER_HEAD\n"));

    const middle = try reader.readPage(alloc, reader.size / 2, full_read_chunk_bytes);
    defer alloc.free(middle);
    try std.testing.expectEqual(@as(usize, full_read_chunk_bytes), middle.len);
    try std.testing.expectEqualSlices(u8, content.items[reader.size / 2 ..][0..full_read_chunk_bytes], middle);

    const tail_offset = reader.size - "\nFULL_READER_TAIL\n".len;
    const tail = try reader.readPage(alloc, tail_offset, full_read_chunk_bytes);
    defer alloc.free(tail);
    try std.testing.expectEqualStrings("\nFULL_READER_TAIL\n", tail);

    const at_end = try reader.readPage(alloc, reader.size, full_read_chunk_bytes);
    defer alloc.free(at_end);
    try std.testing.expectEqual(@as(usize, 0), at_end.len);
    const empty = try reader.readPage(alloc, 0, 0);
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "managed replay reads a complete result whose close tag is beyond the range limit" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(alloc);
    try output.appendSlice(alloc, "<stdout>\n");
    try output.appendNTimes(alloc, 'x', read_max_bytes);
    try output.appendSlice(alloc, "\n</stdout>\n");

    const handle = try storeLargeResultManaged(
        alloc,
        &capability,
        "replay",
        "run_command",
        output.items,
    );
    defer alloc.free(handle);

    const ranged = try readByRangeManaged(
        alloc,
        &capability,
        handle,
        1,
        read_max_bytes,
    );
    defer alloc.free(ranged);
    try std.testing.expect(std.mem.find(u8, ranged, "</stdout>") == null);

    const replayed = try readForReplayManaged(
        alloc,
        &capability,
        handle,
        output.items.len,
    );
    defer alloc.free(replayed);
    try std.testing.expectEqualStrings(output.items, replayed);
    try std.testing.expectError(
        error.ResultSizeMismatch,
        readForReplayManaged(alloc, &capability, handle, output.items.len - 1),
    );
    try std.testing.expectError(
        error.ResultSizeUnsupported,
        readForReplayManaged(alloc, &capability, handle, stored_text_max_bytes + 1),
    );
}

test "managed result create read stat delete remains contained after route swap" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    try tmp.dir.rename(
        "results",
        tmp.dir,
        "retained-results",
        io_mod.getIo(),
    );
    try tmp.dir.symLink(
        io_mod.getIo(),
        "outside",
        "results",
        .{ .is_directory = true },
    );

    const handle = try storeLargeResultManaged(
        alloc,
        &capability,
        "managed",
        "grep_files",
        "alpha\nneedle\n",
    );
    defer alloc.free(handle);
    const stat = try statManaged(&capability, handle);
    try std.testing.expectEqual(@as(u64, 13), stat.size);
    const ranged = try readByRangeManaged(
        alloc,
        &capability,
        handle,
        1,
        5,
    );
    defer alloc.free(ranged);
    try std.testing.expect(std.mem.find(u8, ranged, "alpha") != null);
    const outside_path = try std.fs.path.join(
        alloc,
        &.{ "outside", handle },
    );
    defer alloc.free(outside_path);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io_mod.getIo(), outside_path, .{}),
    );

    try deleteManaged(&capability, handle);
    try std.testing.expectError(
        error.ResultHandleNotFound,
        readByRangeManaged(alloc, &capability, handle, 1, 5),
    );
}

test "managed result read only absence does not create route" {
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
    const session_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "session",
    );
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .read_only,
        .{},
    );
    defer capability.deinit();

    try std.testing.expectError(
        error.ResultHandleNotFound,
        readByRangeManaged(alloc, &capability, "missing.txt", 1, 5),
    );
    try std.testing.expectError(
        error.FileNotFound,
        session_dir.statFile(io_mod.getIo(), "tool-results", .{}),
    );
}

test "managed result handles authenticate stored content" {
    const alloc = std.testing.allocator;
    const content = "authenticated result";
    const handle = try makeHandle(
        alloc,
        "call-authenticated",
        "run_command",
        content,
    );
    defer alloc.free(handle);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    try std.testing.expect(isStoredTextHandle(handle));
    try std.testing.expect(!isStoredTextHandle("image-result-shell-0123456789abcdef.txt"));
    try std.testing.expect(!isStoredTextHandle("other-0123456789abcdef.txt"));
    try std.testing.expect(handleMatchesContentDigest(handle, digest));
    std.crypto.hash.sha2.Sha256.hash("xuthenticated result", &digest, .{});
    try std.testing.expect(!handleMatchesContentDigest(handle, digest));
    try std.testing.expect(!handleMatchesContentDigest(
        "result-run_command-legacy.txt",
        digest,
    ));
}

test "stored tool images round trip and reject changed artifacts" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "images");
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "images");
    defer alloc.free(path);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, path, .tool_results, .writable);
    defer capability.deinit();
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
    const handle = try storeToolImages(alloc, &capability, "screenshot", "desktop", &.{
        .{ .data = @constCast(png), .mime_type = @constCast("image/png"), .machine = @constCast("buildbox") },
        .{ .data = @constCast(png), .mime_type = @constCast("image/png") },
    });
    defer alloc.free(handle);
    const loaded = try loadToolImages(alloc, &capability, handle);
    defer types.freeToolImages(alloc, loaded);
    try std.testing.expectEqual(@as(usize, 2), loaded.len);
    try std.testing.expectEqualStrings(png, loaded[0].data);
    try std.testing.expectEqualStrings("image/png", loaded[0].mime_type);
    try std.testing.expectEqualStrings("buildbox", loaded[0].machine.?);
    try std.testing.expect(loaded[1].machine == null);
    var entry = try capability.atomicReplace(alloc, .tool_results, handle, "[]");
    entry.deinit(alloc);
    try std.testing.expectError(error.ImageArtifactChanged, loadToolImages(alloc, &capability, handle));
    try std.testing.expectError(error.InvalidHandle, loadToolImages(alloc, &capability, "image-result-../../elsewhere"));
}

test "stored tool images preserve optional machine scope and clean partial metadata copies" {
    const alloc = std.testing.allocator;
    const content = "[" ++
        "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"iVBORw0KGgo=\",\"machine\":\"buildbox\"}," ++
        "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"iVBORw0KGgo=\",\"machine\":null}," ++
        "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"iVBORw0KGgo=\"}]";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, content, .{});
    defer parsed.deinit();
    const images = try parseStoredToolImages(alloc, parsed.value.array.items);
    defer types.freeToolImages(alloc, images);
    try std.testing.expectEqualStrings("buildbox", images[0].machine.?);
    try std.testing.expect(images[1].machine == null);
    try std.testing.expect(images[2].machine == null);
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(failing: Allocator, items: []const std.json.Value) !void {
            const copied = try parseStoredToolImages(failing, items);
            defer types.freeToolImages(failing, copied);
        }
    }.check, .{parsed.value.array.items});
    try parsed.value.array.items[2].object.put(parsed.arena.allocator(), "machine", .{ .integer = 7 });
    try std.testing.expectError(error.InvalidImageArtifact, parseStoredToolImages(alloc, parsed.value.array.items));
}

test "managed result and diff stores skip duplicate content-addressed writes" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io_mod.getIo(), "session", io_mod.private_dir_permissions);
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);

    const Counter = struct {
        file_syncs: usize = 0,
        dir_syncs: usize = 0,

        fn syncFile(ctx: ?*anyopaque, file: std.Io.File) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.file_syncs += 1;
            try io_mod.syncFile(file);
        }

        fn syncDir(ctx: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.dir_syncs += 1;
            try io_mod.syncVerifiedDir(dir);
        }
    };

    var counter = Counter{};
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{
            .replace_ops = .{
                .ctx = &counter,
                .sync_file = Counter.syncFile,
                .sync_dir = Counter.syncDir,
            },
        },
    );
    defer capability.deinit();

    const large_output = "repeated-large-output-line\n" ** 1024;
    var expected_handle: ?[]u8 = null;
    defer if (expected_handle) |handle| alloc.free(handle);
    for (0..5) |_| {
        const handle = try storeLargeResultManaged(
            alloc,
            &capability,
            "call-idempotent-output",
            "shell",
            large_output,
        );
        if (expected_handle) |existing| {
            defer alloc.free(handle);
            try std.testing.expectEqualStrings(existing, handle);
        } else {
            expected_handle = handle;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), counter.file_syncs);
    try std.testing.expectEqual(@as(usize, 1), counter.dir_syncs);

    const previous_snapshot = "before-diff-line\n" ** 512;
    const after_snapshot = "after-diff-line\n" ** 512;
    var expected_diff_handle: ?[]u8 = null;
    defer if (expected_diff_handle) |handle| alloc.free(handle);
    for (0..5) |_| {
        const handle = try storeDiffContentManaged(
            alloc,
            &capability,
            "call-idempotent-diff",
            previous_snapshot,
            after_snapshot,
            diff_content_max_bytes,
        );
        if (expected_diff_handle) |existing| {
            defer alloc.free(handle);
            try std.testing.expectEqualStrings(existing, handle);
        } else {
            expected_diff_handle = handle;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), counter.file_syncs);
    try std.testing.expectEqual(@as(usize, 2), counter.dir_syncs);

    var restored = try loadDiffContentManaged(
        alloc,
        &capability,
        "call-idempotent-diff",
        expected_diff_handle.?,
    );
    defer restored.deinit(alloc);
    try std.testing.expectEqualStrings(previous_snapshot, restored.previous_content.?);
    try std.testing.expectEqualStrings(after_snapshot, restored.after_content.?);
}
