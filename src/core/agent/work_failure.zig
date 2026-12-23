//! Client-independent failure presentation for one admitted work item.
//! Only exact compaction provenance suppresses an already-presented error.
const std = @import("std");
const worker_runtime = @import("worker_runtime.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const localized_text = @import("../i18n/localized_text.zig");

pub fn body(
    alloc: std.mem.Allocator,
    work: worker_runtime.WorkItem,
    provenance: ?compaction_activity.ErrorProvenance,
    err: anyerror,
) !?localized_text.LocalizedText {
    if (provenance) |failure| {
        const matches = failure.err == err and switch (work) {
            .prompt => |job| failure.turn_id == job.turn_id,
            .compact_context => |task| failure.turn_id == task.turn_id and task.operation_id == failure.operation_id,
        };
        if (matches) return null;
    }
    if (err == error.RouteRecoveryStopped) return null;
    return try requestBody(alloc, err);
}

pub fn invalidProviderStreamBody(err: anyerror) ?localized_text.LocalizedText {
    return switch (err) {
        error.InvalidChunk, error.InvalidFinishReason => localized_text.text(.app_input, "invalid_provider_stream"),
        else => null,
    };
}

/// Canonical request failure text, also used before a work item is admitted.
/// Caller owns the returned text and releases it with deinit(alloc).
pub fn requestBody(alloc: std.mem.Allocator, err: anyerror) !localized_text.LocalizedText {
    if (invalidProviderStreamBody(err)) |message| return try message.clone(alloc);
    const fixed: ?[]const u8 = switch (err) {
        error.ConnectionSetupTimedOut => "connection_timeout",
        error.TlsInitializationFailed => "tls_failed",
        error.ModelImageCapabilityUnavailable => "image_capability",
        error.InvalidCompactionHandoff => "compaction_handoff",
        error.CompactionResultStorageUnavailable => "compaction_storage",
        else => null,
    };
    if (fixed) |id| return try localized_text.text(.app_input, id).clone(alloc);
    const detail: ?[]const u8 = switch (err) {
        error.StreamInterrupted => "stream_interrupted",
        error.UnexpectedEndOfInput => "json_incomplete",
        error.SyntaxError => "json_syntax",
        error.MissingField => "json_missing",
        error.InvalidEnumTag => "json_enum",
        error.UnknownField => "json_unknown",
        error.ImageTooLarge => "image_too_large",
        error.McpInputTimedOut => "mcp_input_timeout",
        else => null,
    };
    const context = localized_text.text(.app_input, "request_failed");
    if (detail) |id| return try (localized_text.LocalizedText{ .concat = &.{
        context,
        .{ .literal = ": " },
        localized_text.text(.app_input, id),
        .{ .literal = " (" },
        .{ .literal = @errorName(err) },
        .{ .literal = ")" },
    } }).clone(alloc);
    return try (localized_text.LocalizedText{ .concat = &.{ context, .{ .literal = ": " }, .{ .literal = @errorName(err) } } }).clone(alloc);
}
