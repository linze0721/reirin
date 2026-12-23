const std = @import("std");
const i18n = @import("../i18n/i18n.zig");
const localized_text = @import("../i18n/localized_text.zig");
const skill_contract = @import("skill_contract.zig");
const skill_runtime = @import("skill_runtime.zig");
const context_limits = @import("../config/context_limits.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const test_tier = @import("test_tier");
const Allocator = std.mem.Allocator;

const LocalizedText = localized_text.LocalizedText;

/// Returns independently owned human presentation. No locale is chosen until a
/// terminal or connection renders it; canonical model output never enters it.
pub fn explicitLoadNotice(alloc: Allocator, rows: []const skill_contract.ExplicitLoadRow) !skill_contract.ExplicitLoadNotice {
    var failed: usize = 0;
    for (rows) |row| if (row.failure != null) {
        failed += 1;
    };
    var summary: std.ArrayList(LocalizedText) = .empty;
    errdefer freeParts(alloc, &summary);
    var details: std.ArrayList(LocalizedText) = .empty;
    errdefer freeParts(alloc, &details);
    const loaded = rows.len - failed;
    const suffix: LocalizedText = if (loaded == 1) .{ .literal = "" } else localized_text.text(.app_commands, "plural_suffix");
    try appendOwned(alloc, &summary, if (failed == 0)
        try localized_text.formatTuple(alloc, .app_skills, "requested_loaded", .{ loaded, suffix })
    else
        try localized_text.formatTuple(alloc, .app_skills, "requested_failed", .{ loaded, failed }));
    for (rows, 0..) |row, index| {
        try appendBorrowed(alloc, &summary, .{ .literal = if (index + 1 == rows.len) "\n└ " else "\n├ " });
        const name = try safeRowText(alloc, row.name);
        defer mem_utils.free(alloc, name);
        if (row.failure) |failure| {
            try appendOwned(alloc, &summary, if (failure == .ambiguous)
                try localized_text.formatTuple(alloc, .app_skills, "failed_detail_row", .{ name, localized_text.text(.app_skills, "ambiguous_row") })
            else
                try localized_text.formatTuple(alloc, .app_skills, "failed_row", .{name}));
            try appendOwned(alloc, &details, try explicitFailureDetail(alloc, row, name, failure));
            try appendBorrowed(alloc, &details, .{ .literal = "\n" });
        } else {
            try appendOwned(alloc, &summary, try localized_text.formatTuple(alloc, .app_skills, "loaded_row", .{name}));
        }
    }
    const owned_summary: LocalizedText = .{ .concat = try summary.toOwnedSlice(alloc) };
    errdefer owned_summary.deinit(alloc);
    return .{
        .summary = owned_summary,
        .details = if (details.items.len > 0) .{ .concat = try details.toOwnedSlice(alloc) } else null,
        .failed = failed,
    };
}

fn explicitFailureDetail(alloc: Allocator, row: skill_contract.ExplicitLoadRow, name: []const u8, failure: skill_contract.ExplicitLoadFailure) !LocalizedText {
    const reason = try explicitFailureReason(alloc, row, name, failure);
    errdefer reason.deinit(alloc);
    const owned_name = try mem_utils.dupe(alloc, name);
    errdefer mem_utils.free(alloc, owned_name);
    const id = try mem_utils.dupe(alloc, "failed_detail_row");
    errdefer mem_utils.free(alloc, id);
    const args = try alloc.alloc(localized_text.Arg, 2);
    args[0] = .{ .string = owned_name };
    args[1] = .{ .text = reason };
    return localized_text.format(.app_skills, id, args);
}

fn explicitFailureReason(alloc: Allocator, row: skill_contract.ExplicitLoadRow, name: []const u8, failure: skill_contract.ExplicitLoadFailure) !LocalizedText {
    return switch (failure) {
        .missing, .name_mismatch => blk: {
            const location = try safeRowText(alloc, row.location.?);
            defer mem_utils.free(alloc, location);
            break :blk if (failure == .missing)
                try localized_text.formatTuple(alloc, .app_skills, "explicit_missing", .{ name, location })
            else
                try localized_text.formatTuple(alloc, .app_skills, "explicit_mismatch", .{ name, location });
        },
        .ambiguous => blk: {
            var parts: std.ArrayList(LocalizedText) = .empty;
            errdefer freeParts(alloc, &parts);
            try appendOwned(alloc, &parts, try localized_text.formatTuple(alloc, .app_skills, "explicit_ambiguous", .{name}));
            for (row.choices, 0..) |choice, index| {
                try appendBorrowed(alloc, &parts, .{ .literal = if (index == 0) "\"" else ", \"" });
                const encoded = model_context_encoding.scalarAlloc(alloc, choice) catch |err| switch (err) {
                    // scalarAlloc writes only to its allocation-backed buffer.
                    error.WriteFailed => return error.OutOfMemory,
                    else => return err,
                };
                defer mem_utils.free(alloc, encoded);
                try appendOwned(alloc, &parts, .{ .literal = try safeRowText(alloc, encoded) });
                try appendBorrowed(alloc, &parts, .{ .literal = "\"" });
            }
            try appendBorrowed(alloc, &parts, .{ .literal = "." });
            break :blk .{ .concat = try parts.toOwnedSlice(alloc) };
        },
        .incomplete => try localized_text.text(.app_skills, "explicit_incomplete").clone(alloc),
        inline .file_limit, .chunk_limit => |limit, tag| blk: {
            const limit_name = if (tag == .file_limit) "skill_file_bytes" else "skill_chunk_bytes";
            const source = localized_text.text(.app_skills, switch (limit.limit.source) {
                .compiled_default => "limit_compiled",
                .user_global => "limit_global",
                .user_workspace => "limit_workspace",
                .command_line => "limit_command",
            });
            break :blk try localized_text.formatTuple(alloc, .app_skills, "explicit_limit", .{ limit_name, limit.observed_bytes, limit.limit.effectiveBytes(), source, limit_name });
        },
        .result_limit => |limit| try localized_text.formatTuple(alloc, .app_skills, "explicit_result_limit", .{limit}),
    };
}

fn safeRowText(alloc: Allocator, value: []const u8) ![]u8 {
    const sanitized = try tool_result_limits.prepareSanitizedOutput(alloc, value);
    defer mem_utils.free(alloc, sanitized);
    return (try text_utils.encodeTerminalSafe(alloc, sanitized, context_limits.emergency_ceiling_bytes)).bytes;
}

fn appendOwned(alloc: Allocator, parts: *std.ArrayList(LocalizedText), value: LocalizedText) !void {
    errdefer value.deinit(alloc);
    try parts.append(alloc, value);
}

fn appendBorrowed(alloc: Allocator, parts: *std.ArrayList(LocalizedText), value: LocalizedText) !void {
    try appendOwned(alloc, parts, try value.clone(alloc));
}

fn freeParts(alloc: Allocator, parts: *std.ArrayList(LocalizedText)) void {
    for (parts.items) |part| part.deinit(alloc);
    parts.deinit(alloc);
}

/// Returns an independently owned semantic summary, retaining catalog IDs and
/// typed arguments until each consuming terminal or connection chooses a locale.
pub fn discoverySummary(alloc: Allocator, diagnostics: []const skill_contract.SkillDiagnostic, telemetry_ctx: telemetry.Context) !LocalizedText {
    var parts: std.ArrayList(LocalizedText) = .empty;
    errdefer freeParts(alloc, &parts);
    if (diagnostics.len == 0) return .{ .concat = try parts.toOwnedSlice(alloc) };
    try appendBorrowed(alloc, &parts, localized_text.text(.app_runtime, "skill_warning"));
    const shown_count = @min(diagnostics.len, 4);
    for (diagnostics[0..shown_count], 0..) |diagnostic, index| {
        if (index > 0) try appendBorrowed(alloc, &parts, .{ .literal = "; " });
        var path: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&path);
        // This writer has no output sink: WriteFailed means buffer allocation failed.
        model_context_encoding.writeScalar(&path.writer, diagnostic.path) catch return error.OutOfMemory;
        var prefix_len = context_limits.utf8PrefixLength(path.written(), 4 * 1024);
        if (std.mem.lastIndexOfScalar(u8, path.written()[0..prefix_len], '&')) |amp_index| {
            if (std.mem.indexOfScalar(u8, path.written()[amp_index..prefix_len], ';') == null) prefix_len = amp_index;
        }
        if (path.written().len > prefix_len) {
            path.writer.end = prefix_len;
            path.writer.writeAll("...") catch return error.OutOfMemory;
        }
        switch (diagnostic.scope) {
            .root => try appendOwned(alloc, &parts, try localized_text.formatTuple(alloc, .app_runtime, "skill_root", .{path.written()})),
            .candidate => {
                try appendOwned(alloc, &parts, try localized_text.formatTuple(alloc, .app_runtime, "skill_candidate", .{path.written()}));
                switch (diagnostic.cause) {
                    .invalid_metadata => |cause| try appendOwned(alloc, &parts, try localized_text.formatTuple(alloc, .app_runtime, "skill_metadata_invalid", .{@tagName(cause)})),
                    .linked_candidate_unavailable => try appendBorrowed(alloc, &parts, localized_text.text(.app_runtime, "skill_link_unavailable")),
                    .unreadable => try appendBorrowed(alloc, &parts, localized_text.text(.app_runtime, "skill_unreadable")),
                    .oversized => try appendOwned(alloc, &parts, try localized_text.formatTuple(alloc, .app_runtime, "skill_oversized", .{skill_contract.max_frontmatter_bytes})),
                }
            },
        }
    }
    if (diagnostics.len > shown_count) {
        const omitted = diagnostics.len - shown_count;
        const suffix: LocalizedText = if (omitted == 1) .{ .literal = "" } else localized_text.text(.app_commands, "plural_suffix");
        try appendOwned(alloc, &parts, try localized_text.formatTuple(alloc, .app_runtime, "skill_omitted", .{ omitted, suffix }));
    }
    var path_buffer: [telemetry.max_path_bytes]u8 = undefined;
    if (telemetry.currentPath(telemetry_ctx, &path_buffer)) |trace_path| {
        const escaped_path = try std.fmt.allocPrint(alloc, "{f}", .{std.zig.fmtString(trace_path)});
        defer mem_utils.free(alloc, escaped_path);
        try appendOwned(alloc, &parts, try localized_text.formatTuple(alloc, .app_runtime, "skill_trace_path", .{escaped_path}));
    } else {
        try appendBorrowed(alloc, &parts, localized_text.text(.app_runtime, "skill_trace_enable"));
    }
    return .{ .concat = try parts.toOwnedSlice(alloc) };
}

/// Canonical text remains a deduplication identity, never a source of message IDs.
/// Only its trailing newline contributes to the human presentation's structure.
pub fn discoveryNotice(alloc: Allocator, notice: skill_contract.DiscoveryNotice, telemetry_ctx: telemetry.Context) !LocalizedText {
    const summary = try discoverySummary(alloc, notice.diagnostics, telemetry_ctx);
    if (!std.mem.endsWith(u8, notice.canonical_text, "\n")) return summary;
    var parts: std.ArrayList(LocalizedText) = .empty;
    errdefer freeParts(alloc, &parts);
    try appendOwned(alloc, &parts, summary);
    try appendBorrowed(alloc, &parts, .{ .literal = "\n" });
    return .{ .concat = try parts.toOwnedSlice(alloc) };
}

/// Terminal byte boundary; canonical English diagnostic protocol stays unchanged.
pub fn writeDiscoverySummary(alloc: Allocator, writer: *std.Io.Writer, locale: i18n.Locale, diagnostics: []const skill_contract.SkillDiagnostic, telemetry_ctx: telemetry.Context) !void {
    if (locale == .en) return skill_runtime.writeDiagnosticSummary(alloc, writer, diagnostics, telemetry_ctx);
    const summary = try discoverySummary(alloc, diagnostics, telemetry_ctx);
    defer summary.deinit(alloc);
    const bytes = try summary.render(alloc, locale);
    defer mem_utils.free(alloc, bytes);
    try writer.writeAll(bytes);
}

/// Returns owned human bytes; free with alloc. Canonical identity is never changed.
pub fn renderDiscoveryNotice(alloc: Allocator, locale: i18n.Locale, notice: skill_contract.DiscoveryNotice, telemetry_ctx: telemetry.Context) ![]u8 {
    if (locale == .en) return mem_utils.dupe(alloc, notice.canonical_text);
    const display = try discoveryNotice(alloc, notice, telemetry_ctx);
    defer display.deinit(alloc);
    return display.render(alloc, locale);
}

test "i18n skill discovery display covers typed causes and preserves canonical English diagnostics" {
    const alloc = std.testing.allocator;
    const diagnostics = [_]skill_contract.SkillDiagnostic{
        .{ .path = "/raw/root", .source = .global_reirin, .scope = .root, .cause = .unreadable },
        .{ .path = "/tmp/unsafe\npath", .source = .workspace_reirin, .scope = .candidate, .cause = .{ .invalid_metadata = .missing_name } },
        .{ .path = "/raw/link", .source = .workspace_reirin, .scope = .candidate, .cause = .linked_candidate_unavailable },
        .{ .path = "/raw/unreadable", .source = .workspace_reirin, .scope = .candidate, .cause = .unreadable },
        .{ .path = "/raw/oversized", .source = .workspace_reirin, .scope = .candidate, .cause = .oversized },
    };
    const canonical = "canonical identity\n";
    const english = try renderDiscoveryNotice(alloc, .en, .{ .canonical_text = canonical, .diagnostics = &diagnostics }, .{});
    defer alloc.free(english);
    try std.testing.expectEqualStrings(canonical, english);
    const cause_ids = [_][]const u8{ "skill_root", "skill_metadata_invalid", "skill_link_unavailable", "skill_unreadable", "skill_oversized" };
    for (diagnostics, cause_ids) |diagnostic, id| {
        const summary = try discoverySummary(alloc, &.{diagnostic}, .{});
        defer summary.deinit(alloc);
        const cause = summary.concat[if (diagnostic.scope == .root) 1 else 2];
        try std.testing.expectEqualStrings(id, cause.catalog.id);
    }
    const bounded_summary = try discoverySummary(alloc, &diagnostics, .{});
    defer bounded_summary.deinit(alloc);
    const omitted_count = for (bounded_summary.concat) |part| {
        if (part == .catalog and std.mem.eql(u8, part.catalog.id, "skill_omitted")) break part.catalog.args[0].unsigned;
    } else return error.MissingOmissionCount;
    try std.testing.expectEqual(@as(u64, 1), omitted_count);
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        for (diagnostics) |diagnostic| {
            const display = try renderDiscoveryNotice(alloc, locale, .{ .canonical_text = canonical, .diagnostics = &.{diagnostic} }, .{});
            defer alloc.free(display);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, display, "\n"));
            try std.testing.expect(std.mem.endsWith(u8, display, "\n"));
            if (diagnostic.cause == .invalid_metadata) {
                try std.testing.expect(std.mem.find(u8, display, "&#x0a;") != null);
                var out: std.Io.Writer.Allocating = .init(alloc);
                defer out.deinit();
                try writeDiscoverySummary(alloc, &out.writer, locale, &.{diagnostic}, .{});
                try std.testing.expect(std.mem.find(u8, out.written(), "/tmp/unsafe&#x0a;path") != null);
                try std.testing.expect(std.mem.findScalar(u8, out.written(), '\n') == null);
            }
        }
        const bounded = try renderDiscoveryNotice(alloc, locale, .{ .canonical_text = canonical, .diagnostics = &diagnostics }, .{});
        defer alloc.free(bounded);
        try std.testing.expect(std.mem.find(u8, bounded, "/raw/oversized") == null);
    }
}

const test_explicit_rows = [_]skill_contract.ExplicitLoadRow{
    .{ .name = "raw\n\x1b[2J", .location = "/raw/path", .failure = .name_mismatch },
    .{ .name = "review", .choices = &.{ "/one<&\n", "/two\"" }, .failure = .ambiguous },
    .{ .name = "missing", .location = "/raw/missing", .failure = .missing },
    .{ .name = "limited", .location = "/raw/path", .failure = .{ .file_limit = .{ .observed_bytes = 2048, .limit = .{ .value = .{ .bytes = 128 }, .source = .command_line } } } },
    .{ .name = "chunk", .location = "/raw/path", .failure = .{ .chunk_limit = .{ .observed_bytes = 2048, .limit = .{ .value = .{ .bytes = 128 }, .source = .user_workspace } } } },
    .{ .name = "result", .location = "/raw/path", .failure = .{ .result_limit = 1024 } },
    .{ .name = "incomplete", .failure = .incomplete },
    .{ .name = "loaded" },
};

test "semantic explicit skill notices render hostile fields safely in every locale" {
    const alloc = std.testing.allocator;
    const notice = try explicitLoadNotice(alloc, &test_explicit_rows);
    defer notice.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 7), notice.failed);
    try std.testing.expectEqualStrings("requested_failed", notice.summary.concat[0].catalog.id);
    try std.testing.expectEqual(@as(u64, 1), notice.summary.concat[0].catalog.args[0].unsigned);
    try std.testing.expectEqual(@as(u64, 7), notice.summary.concat[0].catalog.args[1].unsigned);
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const summary = try notice.summary.render(alloc, locale);
        defer alloc.free(summary);
        const details = try notice.details.?.render(alloc, locale);
        defer alloc.free(details);
        var summary_lines = std.mem.splitScalar(u8, summary, '\n');
        while (summary_lines.next()) |line| try std.testing.expect(text_utils.isTerminalSafe(line));
        var detail_lines = std.mem.splitScalar(u8, details, '\n');
        while (detail_lines.next()) |line| try std.testing.expect(text_utils.isTerminalSafe(line));
        try std.testing.expect(std.mem.find(u8, details, "/one&lt;&amp;&#x0a;") != null);
        try std.testing.expect(std.mem.find(u8, details, "/two&quot;") != null);
        try std.testing.expect(std.mem.findScalar(u8, summary, '\x1b') == null);
        try std.testing.expect(std.mem.findScalar(u8, details, '\x1b') == null);
    }
}

test "retained explicit skill notices preserve nested catalog arguments after their producer is released" {
    const alloc = std.testing.allocator;
    const retained = blk: {
        const name = try alloc.dupe(u8, "retained skill");
        defer alloc.free(name);
        const original = try explicitLoadNotice(alloc, &.{.{
            .name = name,
            .failure = .{ .file_limit = .{ .observed_bytes = 2048, .limit = .{ .value = .{ .bytes = 128 }, .source = .command_line } } },
        }});
        defer original.deinit(alloc);
        break :blk try original.clone(alloc);
    };
    defer retained.deinit(alloc);
    const reason = retained.details.?.concat[0].catalog.args[1].text;
    try std.testing.expectEqualStrings("explicit_limit", reason.catalog.id);
    try std.testing.expectEqual(@as(u64, 2048), reason.catalog.args[1].unsigned);
    try std.testing.expectEqual(@as(u64, 128), reason.catalog.args[2].unsigned);
    try std.testing.expectEqualStrings("limit_command", reason.catalog.args[3].text.catalog.id);
    for (std.meta.tags(i18n.Locale)) |locale| {
        const details = try retained.details.?.render(alloc, locale);
        defer alloc.free(details);
        try std.testing.expect(std.mem.find(u8, details, "retained skill") != null);
    }
}

test "successful semantic skill notices retain locale dependent plural chrome" {
    const alloc = std.testing.allocator;
    const notice = try explicitLoadNotice(alloc, &.{ .{ .name = "one" }, .{ .name = "two" } });
    defer notice.deinit(alloc);
    try std.testing.expect(notice.details == null);
    try std.testing.expectEqual(@as(usize, 0), notice.failed);
    const heading = notice.summary.concat[0].catalog;
    try std.testing.expectEqualStrings("requested_loaded", heading.id);
    try std.testing.expectEqual(@as(u64, 2), heading.args[0].unsigned);
    try std.testing.expectEqual(localized_text.Catalog.app_commands, heading.args[1].text.catalog.catalog);
    try std.testing.expectEqualStrings("plural_suffix", heading.args[1].text.catalog.id);
}

test "semantic discovery notices retain paths and catalog identities independently of canonical model text" {
    const alloc = std.testing.allocator;
    const notice = blk: {
        const path = try alloc.dupe(u8, "/raw/root\n");
        defer alloc.free(path);
        break :blk try discoveryNotice(alloc, .{
            .canonical_text = "canonical identity stays outside presentation\n",
            .diagnostics = &.{.{ .path = path, .source = .global_reirin, .scope = .root, .cause = .unreadable }},
        }, .{});
    };
    defer notice.deinit(alloc);
    const summary = notice.concat[0];
    try std.testing.expectEqualStrings("skill_warning", summary.concat[0].catalog.id);
    try std.testing.expectEqualStrings("skill_root", summary.concat[1].catalog.id);
    try std.testing.expectEqualStrings("/raw/root&#x0a;", summary.concat[1].catalog.args[0].string);
    for (std.meta.tags(i18n.Locale)) |locale| {
        const bytes = try notice.render(alloc, locale);
        defer alloc.free(bytes);
        try std.testing.expect(std.mem.find(u8, bytes, "/raw/root&#x0a;") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\n"));
        try std.testing.expect(std.mem.find(u8, bytes, "canonical identity") == null);
    }
}

fn checkExplicitNoticeAllocations(alloc: Allocator, rows: []const skill_contract.ExplicitLoadRow) !void {
    const notice = try explicitLoadNotice(alloc, rows);
    defer notice.deinit(alloc);
    const retained = try notice.clone(alloc);
    defer retained.deinit(alloc);
}

fn checkDiscoveryNoticeAllocations(alloc: Allocator, locale: i18n.Locale) !void {
    const diagnostics = [_]skill_contract.SkillDiagnostic{.{ .path = "/raw/path\n", .source = .workspace_reirin, .scope = .candidate, .cause = .oversized }};
    const discovery = try renderDiscoveryNotice(alloc, locale, .{ .canonical_text = "canonical diagnostic", .diagnostics = &diagnostics }, .{});
    defer alloc.free(discovery);
}

fn checkSemanticDiscoveryNoticeAllocations(alloc: Allocator) !void {
    const diagnostics = [_]skill_contract.SkillDiagnostic{.{ .path = "/raw/path\n", .source = .workspace_reirin, .scope = .candidate, .cause = .oversized }};
    const notice = try discoveryNotice(alloc, .{ .canonical_text = "canonical diagnostic\n", .diagnostics = &diagnostics }, .{});
    defer notice.deinit(alloc);
    const retained = try notice.clone(alloc);
    defer retained.deinit(alloc);
}

test "i18n skill notices preserve allocation errors and release partial display bytes" {
    try test_tier.requireSlow();
    // Locale variants share allocator paths. Isolate rows so each failure index
    // replays one branch rather than all earlier rows and renderers.
    for (0..test_explicit_rows.len) |index| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, checkExplicitNoticeAllocations, .{test_explicit_rows[index .. index + 1]});
    }
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkExplicitNoticeAllocations, .{test_explicit_rows[0..2]});
    for ([_]i18n.Locale{ .en, .zh }) |locale| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, checkDiscoveryNoticeAllocations, .{locale});
    }
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkSemanticDiscoveryNoticeAllocations, .{});
}

test "localized skill discovery truncates encoded paths without splitting entities" {
    const alloc = std.testing.allocator;
    const prefix = "p" ** (4 * 1024 - 1);
    const diagnostics = [_]skill_contract.SkillDiagnostic{.{
        .path = prefix ++ "<&\nTAIL_MUST_BE_OMITTED",
        .source = .workspace_reirin,
        .scope = .candidate,
        .cause = .unreadable,
    }};
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        const display = try renderDiscoveryNotice(alloc, locale, .{ .canonical_text = "canonical", .diagnostics = &diagnostics }, .{});
        defer alloc.free(display);
        try std.testing.expect(std.mem.find(u8, display, prefix ++ "...") != null);
        try std.testing.expect(std.mem.find(u8, display, "TAIL_MUST_BE_OMITTED") == null);
        try std.testing.expect(std.mem.findScalar(u8, display, '&') == null);
        try std.testing.expect(std.mem.findScalar(u8, display, '\n') == null);
        try std.testing.expect(std.unicode.utf8ValidateSlice(display));
    }
}

test "skill discovery summaries keep explicit session log paths across locales" {
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var previous_buffer: [telemetry.max_path_bytes]u8 = undefined;
    const previous = telemetry.logPathOverride(&previous_buffer);
    telemetry.setLogPath("");
    defer telemetry.setLogPath(previous);
    try home.tmp.dir.createDirPath(std.testing.io, ".reirin/sessions/summary-a");
    try home.tmp.dir.createDirPath(std.testing.io, ".reirin/sessions/summary-b");
    const diagnostics = [_]skill_contract.SkillDiagnostic{.{
        .path = "candidate/SKILL.md",
        .source = .workspace_reirin,
        .scope = .candidate,
        .cause = .unreadable,
    }};
    for ([_]i18n.Locale{ .en, .zh, .ja }) |selected| {
        for ([_][]const u8{ "summary-a", "summary-b" }) |session_id| {
            var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer out.deinit();
            try writeDiscoverySummary(std.testing.allocator, &out.writer, selected, &diagnostics, .{ .session_id = session_id });
            const expected = try std.fmt.allocPrint(std.testing.allocator, "/.reirin/sessions/{s}/logs/telemetry.jsonl", .{session_id});
            defer std.testing.allocator.free(expected);
            try std.testing.expect(std.mem.find(u8, out.written(), expected) != null);
            try std.testing.expect(std.mem.find(u8, out.written(), "/.reirin/logs/telemetry.jsonl") == null);
        }
    }
}
