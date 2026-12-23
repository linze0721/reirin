const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const types = @import("session_store_types.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;
const SessionSummary = types.SessionSummary;
const ResumableSessionContinuation = types.ResumableSessionContinuation;
const ResumableSessionPage = types.ResumableSessionPage;

test "checkpoint-only summaries are resumable without changing turn counts" {
    const alloc = std.testing.allocator;
    const checkpoint = SessionSummary{
        .id = @constCast("checkpoint"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = .literal("en"),
        .history_len = 0,
        .has_checkpoint = true,
    };
    var empty = checkpoint;
    empty.id = @constCast("empty");
    empty.has_checkpoint = false;
    var page = try resumablePageFromSummaries(alloc, &.{ checkpoint, empty }, null, null, null, 10);
    defer page.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), page.summaries.items.len);
    try std.testing.expectEqualStrings("checkpoint", page.summaries.items[0].id);
    try std.testing.expect(page.summaries.items[0].has_checkpoint);
    try std.testing.expectEqual(@as(usize, 0), page.summaries.items[0].history_len);
}

pub fn freeSummaries(
    alloc: Allocator,
    sessions: *std.ArrayList(SessionSummary),
) void {
    for (sessions.items) |*summary| summary.deinit(alloc);
    sessions.deinit(alloc);
}

pub fn cloneSessionSummary(
    alloc: Allocator,
    source: SessionSummary,
) !SessionSummary {
    const id = try mem_utils.dupe(alloc, source.id);
    errdefer mem_utils.free(alloc, id);
    const workspace_root = if (source.workspace_root) |value|
        try mem_utils.dupe(alloc, value)
    else
        null;
    errdefer if (workspace_root) |value| mem_utils.free(alloc, value);
    const origin_workspace_root = if (source.origin_workspace_root) |value|
        try mem_utils.dupe(alloc, value)
    else
        null;
    errdefer if (origin_workspace_root) |value| mem_utils.free(alloc, value);
    const title = if (source.title) |value| try mem_utils.dupe(alloc, value) else null;
    errdefer if (title) |value| mem_utils.free(alloc, value);
    const preview = if (source.preview) |value| try mem_utils.dupe(alloc, value) else null;
    errdefer if (preview) |value| mem_utils.free(alloc, value);
    const omp_path = if (source.omp_path) |value| try mem_utils.dupe(alloc, value) else null;
    errdefer if (omp_path) |value| mem_utils.free(alloc, value);
    return .{
        .id = id,
        .workspace_root = workspace_root,
        .origin_workspace_root = origin_workspace_root,
        .title = title,
        .preview = preview,
        .display_metadata_present = source.display_metadata_present,
        .created_at_ms = source.created_at_ms,
        .updated_at_ms = source.updated_at_ms,
        .conversation_language = source.conversation_language,
        .history_len = source.history_len,
        .has_checkpoint = source.has_checkpoint,
        .has_managed_children = source.has_managed_children,
        .source = source.source,
        .omp_path = omp_path,
    };
}

pub fn resumablePageFromSummaries(
    alloc: Allocator,
    summaries: []const SessionSummary,
    workspace_root: ?[]const u8,
    active_id: ?[]const u8,
    continuation: ?ResumableSessionContinuation,
    limit: usize,
) !ResumableSessionPage {
    const page_limit = @max(limit, 1);
    var page: ResumableSessionPage = .{};
    errdefer page.deinit(alloc);
    for (summaries) |summary| {
        if (workspace_root) |root| {
            const summary_workspace = summary.workspace_root orelse continue;
            if (!std.mem.eql(u8, summary_workspace, root)) continue;
        }
        if (!summary.hasResumableContent()) continue;
        if (active_id) |id| {
            if (std.mem.eql(u8, summary.id, id)) continue;
        }
        if (continuation) |position| {
            if (!summaryFollowsContinuation(summary, position)) continue;
        }
        if (page.summaries.items.len >= page_limit) {
            page.has_more = true;
            break;
        }
        var copied = try cloneSessionSummary(alloc, summary);
        page.summaries.append(alloc, copied) catch |err| {
            copied.deinit(alloc);
            return err;
        };
    }
    return page;
}

pub fn sessionListPageFromSummaries(
    alloc: Allocator,
    summaries: []const SessionSummary,
    workspace_root: ?[]const u8,
    continuation: ?ResumableSessionContinuation,
    limit: usize,
) !types.SessionListPage {
    var page: types.SessionListPage = .{};
    errdefer page.deinit(alloc);
    for (summaries) |summary| {
        if (workspace_root) |root| {
            const summary_workspace = summary.workspace_root orelse continue;
            if (!std.mem.eql(u8, summary_workspace, root)) continue;
        }
        if (continuation) |position| {
            if (!summaryFollowsContinuation(summary, position)) continue;
        }
        if (page.summaries.items.len == limit) {
            page.has_more = true;
            break;
        }
        var copied = try cloneSessionSummary(alloc, summary);
        page.summaries.append(alloc, copied) catch |err| {
            copied.deinit(alloc);
            return err;
        };
    }
    return page;
}

/// True when `summary` sorts strictly after `continuation` in listing order.
pub fn summaryFollowsContinuation(
    summary: SessionSummary,
    continuation: ResumableSessionContinuation,
) bool {
    if (summary.updated_at_ms != continuation.updated_at_ms) {
        return summary.updated_at_ms < continuation.updated_at_ms;
    }
    return std.mem.order(u8, summary.id, continuation.id) == .lt;
}

pub fn sortSummariesNewestFirst(items: []SessionSummary) void {
    sort_utils.sort(SessionSummary, items, {}, lessSummaryNewerFirst);
}

/// Listing order: newer `updated_at_ms` first, ties by descending id.
pub fn lessSummaryNewerFirst(_: void, a: SessionSummary, b: SessionSummary) bool {
    if (a.updated_at_ms != b.updated_at_ms) return a.updated_at_ms > b.updated_at_ms;
    return std.mem.order(u8, a.id, b.id) == .gt;
}
