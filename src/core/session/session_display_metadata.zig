const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const session = @import("session.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/app_sessions.zig");

const Allocator = std.mem.Allocator;

pub const sidecar_file = "display.json";
pub const max_sidecar_bytes: usize = 16 * 1024;
const max_title_words: usize = 8;
pub const max_title_bytes: usize = 240;
const max_preview_lines: usize = 2;
pub const max_preview_bytes: usize = 240;
// Canonical placeholders stay English in sidecars, history and JSON. Only
// structurally known fallbacks are translated at the presentation boundary.
pub const fallback_title = "Untitled session";
pub const image_title = "Image session";

pub const TitleOrigin = enum { literal, untitled_fallback, image_fallback };

/// Borrowed title bytes with presentation-only provenance, never serialized.
pub const Title = struct {
    text: []const u8,
    origin: TitleOrigin = .literal,

    pub fn fromOptional(title: ?[]const u8) Title {
        return if (title) |text| .{ .text = text } else .{
            .text = fallback_title,
            .origin = .untitled_fallback,
        };
    }
};

pub fn displayTitle(locale: i18n.Locale, title: Title) []const u8 {
    return switch (title.origin) {
        .literal => title.text,
        .untitled_fallback => messages.text(locale, .untitled),
        .image_fallback => messages.text(locale, .image_title),
    };
}

/// Validates an explicit name at the user-facing rename boundary.
/// The returned trimmed title borrows `raw`; derived titles use cappedTitle.
pub fn validateTitle(raw: []const u8) error{ EmptyTitle, TitleTooLong, InvalidTitle }![]const u8 {
    const title = std.mem.trim(u8, raw, " \t\r\n");
    if (title.len == 0) return error.EmptyTitle;
    if (title.len > max_title_bytes) return error.TitleTooLong;
    if (!std.unicode.utf8ValidateSlice(title)) return error.InvalidTitle;
    for (title) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidTitle;
    return title;
}

pub const DisplayMetadata = struct {
    present: bool = false,
    title: []u8,
    /// Only derivation proves a fallback. Existing sidecars have no origin,
    /// so decoded titles remain literal regardless of their spelling.
    title_origin: TitleOrigin = .literal,
    preview: ?[]u8 = null,
    origin_workspace_root: ?[]u8 = null,

    pub fn presentationTitle(self: DisplayMetadata) Title {
        return .{ .text = self.title, .origin = self.title_origin };
    }

    /// Native metadata stores only literal titles. Display-only fallbacks stay
    /// null so resume can regenerate their provenance from canonical history;
    /// neither their English spelling nor a translation becomes a saved name.
    pub fn durableTitle(self: DisplayMetadata) ?[]const u8 {
        return if (self.present and self.title_origin == .literal) self.title else null;
    }

    pub fn deinit(self: *DisplayMetadata, alloc: Allocator) void {
        mem_utils.free(alloc, self.title);
        if (self.preview) |preview| mem_utils.free(alloc, preview);
        if (self.origin_workspace_root) |root| mem_utils.free(alloc, root);
        self.* = undefined;
    }
};

pub fn missingFallback(alloc: Allocator) !DisplayMetadata {
    return .{
        .present = false,
        .title = try mem_utils.dupe(alloc, fallback_title),
        .title_origin = .untitled_fallback,
    };
}

pub fn deriveFromHistory(alloc: Allocator, history: []const session.HistoryTurn) !DisplayMetadata {
    const candidate = firstPromptCandidate(history) orelse {
        return if (history.len == 0) missingFallback(alloc) else missingFallbackPresent(alloc);
    };
    switch (candidate) {
        .text => |prompt| {
            if (!std.unicode.utf8ValidateSlice(prompt)) return missingFallbackPresent(alloc);

            const first_line = firstNonEmptyLine(prompt) orelse return missingFallbackPresent(alloc);
            const title = try cappedTitle(alloc, first_line);
            errdefer mem_utils.free(alloc, title);
            const preview = try boundedPreview(alloc, prompt);
            errdefer if (preview) |value| mem_utils.free(alloc, value);

            return .{
                .present = true,
                .title = title,
                .preview = preview,
            };
        },
        .image_only => return .{
            .present = true,
            .title = try mem_utils.dupe(alloc, image_title),
            .title_origin = .image_fallback,
        },
    }
}

fn missingFallbackPresent(alloc: Allocator) !DisplayMetadata {
    return .{
        .present = true,
        .title = try mem_utils.dupe(alloc, fallback_title),
        .title_origin = .untitled_fallback,
    };
}

const PromptCandidate = union(enum) {
    text: []const u8,
    image_only,
};

fn firstPromptCandidate(history: []const session.HistoryTurn) ?PromptCandidate {
    for (history) |turn| {
        switch (turn) {
            .assistant => |entry| if (promptCandidateFromUser(entry.user)) |candidate| return candidate,
            .interrupted => |entry| if (promptCandidateFromUser(entry.user)) |candidate| return candidate,
            .compacted_summary => {},
        }
    }
    return null;
}

pub fn previewFromUser(out: *[max_preview_bytes]u8, user: session.UserTurn) usize {
    const candidate = promptCandidateFromUser(user) orelse return 0;
    return switch (candidate) {
        .text => |text| if (std.unicode.utf8ValidateSlice(text)) boundedPreviewInto(out, text) else 0,
        .image_only => 0,
    };
}

fn promptCandidateFromUser(user: session.UserTurn) ?PromptCandidate {
    const trimmed = std.mem.trim(u8, user.text, " \t\r\n");
    if (isCanonicalImageOnlyText(user.text, user.images)) return .image_only;
    if (trimmed.len > 0 and !isSlashCommandOnly(trimmed)) return .{ .text = user.text };
    if (user.images.len > 0) return .image_only;
    return null;
}

fn isCanonicalImageOnlyText(text: []const u8, images: []const session.ImageAttachment) bool {
    if (images.len == 0) return false;

    var text_offset: usize = 0;
    for (images, 0..) |image, index| {
        if (index > 0) {
            if (text_offset >= text.len or text[text_offset] != '\n') return false;
            text_offset += 1;
        }
        const placeholder = image_attachments.matchImagePlaceholder(text, text_offset) orelse return false;
        if (placeholder.id != image.id) return false;
        text_offset += placeholder.length;
    }
    return text_offset == text.len;
}

fn isSlashCommandOnly(trimmed: []const u8) bool {
    return trimmed[0] == '/' and std.mem.findScalar(u8, trimmed, '\n') == null;
}

pub fn firstNonEmptyLine(text: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

/// Caps a derived title to its first words and `max_title_bytes`. Caller owns.
pub fn cappedTitle(alloc: Allocator, line: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var words: usize = 0;
    var index: usize = 0;
    while (index < line.len and words < max_title_words) {
        while (index < line.len and std.ascii.isWhitespace(line[index])) index += 1;
        const start = index;
        while (index < line.len and !std.ascii.isWhitespace(line[index])) index += 1;
        if (index == start) break;
        const separator: usize = if (words > 0) 1 else 0;
        const remaining = max_title_bytes - @min(max_title_bytes, out.items.len + separator);
        const take = validUtf8PrefixLen(line[start..index], remaining);
        if (take == 0) break;
        if (words > 0) try out.append(alloc, ' ');
        try out.appendSlice(alloc, line[start .. start + take]);
        words += 1;
    }

    if (out.items.len == 0) return try mem_utils.dupe(alloc, fallback_title);
    return try out.toOwnedSlice(alloc);
}

/// Bounds a prompt preview to two non-empty lines and a byte cap. Caller owns.
pub fn boundedPreview(alloc: Allocator, text: []const u8) !?[]u8 {
    var out: [max_preview_bytes]u8 = undefined;
    const len = boundedPreviewInto(&out, text);
    return if (len == 0) null else try mem_utils.dupe(alloc, out[0..len]);
}

fn boundedPreviewInto(out: *[max_preview_bytes]u8, text: []const u8) usize {
    var len: usize = 0;

    var line_count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line_count == max_preview_lines) break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (len > 0) {
            out[len] = '\n';
            len += 1;
        }
        const remaining = out.len - len;
        if (remaining == 0) break;
        const take = validUtf8PrefixLen(trimmed, remaining);
        @memcpy(out[len .. len + take], trimmed[0..take]);
        len += take;
        line_count += 1;
        if (take < trimmed.len or len >= out.len) break;
    }

    return len;
}

pub fn validUtf8PrefixLen(text: []const u8, max_bytes: usize) usize {
    var end = @min(text.len, max_bytes);
    while (end > 0 and !std.unicode.utf8ValidateSlice(text[0..end])) {
        end -= 1;
    }
    return end;
}

pub fn encodeSidecar(alloc: Allocator, metadata: DisplayMetadata) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    try out.writer.writeAll("{\"schema_version\":1,\"title\":");
    try std.json.Stringify.value(metadata.title, .{}, &out.writer);
    try out.writer.writeAll(",\"preview\":");
    if (metadata.preview) |preview| {
        try std.json.Stringify.value(preview, .{}, &out.writer);
    } else {
        try out.writer.writeAll("null");
    }
    try out.writer.writeAll(",\"origin_workspace_root\":");
    if (metadata.origin_workspace_root) |root| {
        try std.json.Stringify.value(root, .{}, &out.writer);
    } else {
        try out.writer.writeAll("null");
    }
    try out.writer.writeByte('}');

    if (out.written().len > max_sidecar_bytes) return error.DisplayMetadataTooLarge;
    return try out.toOwnedSlice();
}

pub fn decodeSidecar(alloc: Allocator, bytes: []const u8) !DisplayMetadata {
    if (bytes.len == 0 or bytes.len > max_sidecar_bytes) return error.InvalidDisplayMetadata;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidDisplayMetadata,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidDisplayMetadata;
    const root = parsed.value.object;
    const schema = root.get("schema_version") orelse return error.InvalidDisplayMetadata;
    if (schema != .integer or schema.integer != 1) return error.InvalidDisplayMetadata;

    const title = try requiredStringDup(alloc, root.get("title"));
    errdefer mem_utils.free(alloc, title);
    if (title.len == 0 or !std.unicode.utf8ValidateSlice(title)) {
        return error.InvalidDisplayMetadata;
    }
    const preview = try optionalStringDup(alloc, root.get("preview"));
    errdefer if (preview) |value| mem_utils.free(alloc, value);
    const origin = try optionalStringDup(alloc, root.get("origin_workspace_root"));
    errdefer if (origin) |value| mem_utils.free(alloc, value);

    return .{
        .present = true,
        .title = title,
        .preview = preview,
        .origin_workspace_root = origin,
    };
}

pub fn decodeSidecarOrFallback(alloc: Allocator, bytes: []const u8) !DisplayMetadata {
    return decodeSidecar(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            telemetry.event(.warn, "session", "display_sidecar_invalid", .{}, "err={s}", .{@errorName(err)});
            return missingFallback(alloc);
        },
    };
}

pub fn readSidecarOrFallback(
    alloc: Allocator,
    session_dir: *io_mod.VerifiedDir,
) !DisplayMetadata {
    var file = io_mod.openFileNoFollow(session_dir.dir, sidecar_file, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return missingFallback(alloc),
        error.NotDir, error.SymLinkLoop, error.IsDir => return missingFallback(alloc),
        else => return err,
    };
    defer file.close(io_mod.getIo());
    const bytes = io_mod.readFileToEnd(alloc, &file, max_sidecar_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            telemetry.event(.info, "session", "display_sidecar_unreadable", .{}, "err={s}", .{@errorName(err)});
            return missingFallback(alloc);
        },
    };
    defer mem_utils.free(alloc, bytes);
    return decodeSidecarOrFallback(alloc, bytes);
}

fn requiredStringDup(alloc: Allocator, maybe_value: ?std.json.Value) ![]u8 {
    const value = maybe_value orelse return error.InvalidDisplayMetadata;
    if (value != .string) return error.InvalidDisplayMetadata;
    return try mem_utils.dupe(alloc, value.string);
}

fn optionalStringDup(alloc: Allocator, maybe_value: ?std.json.Value) !?[]u8 {
    const value = maybe_value orelse return error.InvalidDisplayMetadata;
    switch (value) {
        .null => return null,
        .string => |text| {
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidDisplayMetadata;
            return try mem_utils.dupe(alloc, text);
        },
        else => return error.InvalidDisplayMetadata,
    }
}

test "display metadata skips slash commands and caps the first usable prompt" {
    const alloc = std.testing.allocator;
    const history = [_]session.HistoryTurn{
        makeAssistantTurn("/resume"),
        makeAssistantTurn(
            "one two three four five six seven eight nine ten\nsecond line kept\nthird line dropped",
        ),
    };

    var metadata = try deriveFromHistory(alloc, &history);
    defer metadata.deinit(alloc);

    try std.testing.expect(metadata.present);
    try std.testing.expectEqualStrings("one two three four five six seven eight", metadata.title);
    try std.testing.expectEqualStrings(
        "one two three four five six seven eight nine ten\nsecond line kept",
        metadata.preview.?,
    );
}

test "display metadata distinguishes image-only syntax from literal prompt text" {
    const alloc = std.testing.allocator;
    var images = [_]session.ImageAttachment{
        .{ .id = 7, .path = @constCast("/tmp/first.png"), .media_type = @constCast("image/png") },
        .{ .id = 9, .path = @constCast("/tmp/second.png"), .media_type = @constCast("image/png") },
    };
    for ([_]struct { text: []const u8, title: []const u8, image_only: bool }{
        .{ .text = "", .title = image_title, .image_only = true },
        .{ .text = "[Image #7]\n[Image #9]", .title = image_title, .image_only = true },
        .{ .text = "Describe [Image #7]", .title = "Describe [Image #7]", .image_only = false },
        .{ .text = "[Image #8]", .title = "[Image #8]", .image_only = false },
    }) |case| {
        const history = [_]session.HistoryTurn{makeAssistantTurnWithImages(case.text, &images)};
        var metadata = try deriveFromHistory(alloc, &history);
        defer metadata.deinit(alloc);
        try std.testing.expect(metadata.present);
        try std.testing.expectEqualStrings(case.title, metadata.title);
        if (case.image_only) {
            try std.testing.expect(metadata.preview == null);
            try std.testing.expect(metadata.durableTitle() == null);
        } else {
            try std.testing.expectEqualStrings(case.text, metadata.preview.?);
            try std.testing.expectEqualStrings(case.title, metadata.durableTitle().?);
        }
    }
}

test "display metadata sidecar round trips and invalid sidecar falls back" {
    const alloc = std.testing.allocator;
    const source = DisplayMetadata{
        .present = true,
        .title = @constCast("Plan release notes"),
        .preview = @constCast("Plan release notes\nship checklist"),
        .origin_workspace_root = @constCast("/tmp/origin"),
    };

    const bytes = try encodeSidecar(alloc, source);
    defer alloc.free(bytes);

    var decoded = try decodeSidecar(alloc, bytes);
    defer decoded.deinit(alloc);

    try std.testing.expect(decoded.present);
    try std.testing.expectEqualStrings("Plan release notes", decoded.title);
    try std.testing.expectEqualStrings("Plan release notes\nship checklist", decoded.preview.?);
    try std.testing.expectEqualStrings("/tmp/origin", decoded.origin_workspace_root.?);

    var fallback = try decodeSidecarOrFallback(alloc, "{\"schema_version\":1,\"title\":42}");
    defer fallback.deinit(alloc);
    try std.testing.expect(!fallback.present);
    try std.testing.expectEqualStrings("Untitled session", fallback.title);
    try std.testing.expect(fallback.preview == null);
}

fn makeAssistantTurn(text: []const u8) session.HistoryTurn {
    return makeAssistantTurnWithImages(text, &.{});
}

fn makeAssistantTurnWithImages(text: []const u8, images: []session.ImageAttachment) session.HistoryTurn {
    return .{ .assistant = .{
        .user = .{ .text = @constCast(text), .images = images },
        .assistant = @constCast("reply"),
        .execution = .{},
    } };
}

test "history and sidecar titles matching fallback spelling remain literal" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ fallback_title, image_title }) |text| {
        const history = [_]session.HistoryTurn{makeAssistantTurn(text)};
        var derived = try deriveFromHistory(alloc, &history);
        defer derived.deinit(alloc);
        try std.testing.expectEqual(TitleOrigin.literal, derived.title_origin);
        try std.testing.expectEqualStrings(text, derived.durableTitle().?);
        const bytes = try encodeSidecar(alloc, derived);
        defer alloc.free(bytes);
        var decoded = try decodeSidecar(alloc, bytes);
        defer decoded.deinit(alloc);
        try std.testing.expectEqual(TitleOrigin.literal, decoded.title_origin);
        try std.testing.expectEqualStrings(text, decoded.durableTitle().?);
        for ([_]i18n.Locale{ .zh, .ja }) |locale| {
            try std.testing.expectEqualStrings(text, displayTitle(locale, derived.presentationTitle()));
            try std.testing.expectEqualStrings(text, displayTitle(locale, decoded.presentationTitle()));
        }
    }
}

test "explicit session titles trim printable UTF-8 and reject malformed input" {
    try std.testing.expectEqualStrings("hello world", try validateTitle("  hello world \n"));
    try std.testing.expectEqualStrings("héllo ✓", try validateTitle("héllo ✓"));
    try std.testing.expectError(error.EmptyTitle, validateTitle("   "));
    for ([_][]const u8{ "bad\ttitle", "bad\x07title", "bad\x7ftitle", "bad\xfftitle" }) |title| {
        try std.testing.expectError(error.InvalidTitle, validateTitle(title));
    }
    const maximum = "x" ** max_title_bytes;
    try std.testing.expectEqualStrings(maximum, try validateTitle(maximum));
    try std.testing.expectError(error.TitleTooLong, validateTitle("x" ** (max_title_bytes + 1)));
}
