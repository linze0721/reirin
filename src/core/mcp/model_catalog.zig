const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const health = @import("health.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

const max_prompt_bytes: usize = 4 * 1024;
const header =
    "Configured MCP servers visible to this model turn are listed below.\n" ++
    "A listed server is not a reason to use MCP. Use find_tool only when the task clearly needs a capability not already available locally. Pass a query (and optional exact server name) to search, or pass an exact name to select a discovered tool directly. Call advertised tools on the next step.\n" ++
    "<mcp_servers>\n";
const footer = "</mcp_servers>\n";
const empty_entry = "  <none />\n";

pub const Availability = enum {
    ready,
    discovering,
    available_on_demand,
    authentication_required,
    disabled,
    failed,
    unavailable,
};

pub const ServerSummary = struct {
    name: []u8,
    availability: Availability,
    tool_count: ?usize = null,
};

pub const Snapshot = struct {
    servers: []ServerSummary,

    /// Returns an owned empty snapshot. The caller releases it with `deinit`.
    pub fn empty(alloc: Allocator) !Snapshot {
        return .{ .servers = try alloc.alloc(ServerSummary, 0) };
    }

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        for (self.servers) |server| mem_utils.free(alloc, server.name);
        mem_utils.free(alloc, self.servers);
        self.* = undefined;
    }
};

const PromptSection = struct {
    text: []u8,
    notice: ?[]u8 = null,

    pub fn deinit(self: *PromptSection, alloc: Allocator) void {
        mem_utils.free(alloc, self.text);
        if (self.notice) |notice| mem_utils.free(alloc, notice);
        self.* = undefined;
    }
};

/// A catalog snapshot paired with an optional model-visible note describing
/// how server availability or tool counts changed since the previously
/// reported snapshot. Ownership follows the `render` convention: callers
/// using a request arena may skip deinit and let the arena retain both
/// values; a caller that frees the snapshot itself must keep `change_notice`
/// alive for as long as it is referenced.
pub const Report = struct {
    snapshot: Snapshot,
    change_notice: ?[]u8 = null,
};

/// One server's availability and tool count as previously shown to the
/// model. Names are owned by the caller's long-lived baseline allocator.
pub const BaselineEntry = struct {
    name: []u8,
    availability: Availability,
    tool_count: ?usize = null,
};

/// Session-owned last settled catalog. The baseline allocator outlives requests;
/// returned reminder bytes belong to the request allocator.
pub const Baseline = struct {
    mutex: std.Io.Mutex = .init,
    entries: ?[]BaselineEntry = null,

    pub fn deinit(self: *Baseline, alloc: Allocator) void {
        if (self.entries) |entries| {
            for (entries) |entry| alloc.free(entry.name);
            alloc.free(entries);
        }
        self.entries = null;
    }

    pub fn observe(self: *Baseline, alloc: Allocator, baseline_alloc: Allocator, current: []const ServerSummary) !?[]u8 {
        for (current) |server| if (server.availability == .discovering) return null;
        const io = @import("../shared/io.zig").getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const notice = if (self.entries) |entries| try renderChangeNotice(alloc, entries, current) else null;
        if (self.entries != null and notice == null) return null;
        errdefer if (notice) |text| alloc.free(text);
        const next = try baseline_alloc.alloc(BaselineEntry, current.len);
        var initialized: usize = 0;
        errdefer {
            for (next[0..initialized]) |entry| baseline_alloc.free(entry.name);
            baseline_alloc.free(next);
        }
        for (current, 0..) |server, index| {
            next[index] = .{ .name = try baseline_alloc.dupe(u8, server.name), .availability = server.availability, .tool_count = server.tool_count };
            initialized += 1;
        }
        self.deinit(baseline_alloc);
        self.entries = next;
        return notice;
    }
};

const max_change_notice_transitions: usize = 8;

/// Renders a model-visible note describing availability and tool-count
/// changes between the previously reported baseline and the current
/// snapshot. Returns null when nothing changed. The caller owns the result.
/// Hosts deliver it as an appended `mcp` host reminder: the `<mcp_servers>`
/// section stays exactly as first sent so the cached prompt prefix holds.
pub fn renderChangeNotice(
    alloc: Allocator,
    baseline: []const BaselineEntry,
    current: []const ServerSummary,
) Allocator.Error!?[]u8 {
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&body);
    var transitions: usize = 0;
    var omitted: usize = 0;

    for (current) |server| {
        const entry = findBaselineEntry(baseline, server.name) orelse {
            try renderAdditionLine(&body.writer, &transitions, &omitted, server.name, server.availability);
            continue;
        };
        if (entry.availability == server.availability) {
            if (entry.tool_count == server.tool_count) continue;
            try renderToolCountLine(&body.writer, &transitions, &omitted, server.name, entry.tool_count, server.tool_count);
            continue;
        }
        try renderTransitionLine(&body.writer, &transitions, &omitted, server.name, entry.availability, server.availability, server.tool_count);
    }
    for (baseline) |entry| {
        if (findCurrentEntry(current, entry.name) != null) continue;
        try renderRemovalLine(&body.writer, &transitions, &omitted, entry.name);
    }
    if (transitions == 0) return null;
    if (omitted > 0) {
        body.writer.print("  and {d} more change{s}\n", .{ omitted, if (omitted == 1) "" else "s" }) catch return error.OutOfMemory;
    }
    const change_header = "MCP servers changed since earlier in this session:\n";
    const change_footer = "This supersedes the <mcp_servers> listing earlier in this conversation for these servers. Treat earlier claims in this conversation that a listed server required authentication or was unavailable as outdated; re-run find_tool before concluding a server cannot be used.\n";
    return std.mem.concat(alloc, u8, &.{ change_header, body.written(), change_footer }) catch return error.OutOfMemory;
}

fn renderAdditionLine(
    writer: *std.Io.Writer,
    transitions: *usize,
    omitted: *usize,
    name: []const u8,
    availability: Availability,
) Allocator.Error!void {
    if (transitions.* == max_change_notice_transitions) {
        omitted.* += 1;
        return;
    }
    writer.writeAll("  ") catch return error.OutOfMemory;
    model_context_encoding.writeScalar(writer, name) catch return error.OutOfMemory;
    writer.print(": added ({s})\n", .{@tagName(availability)}) catch return error.OutOfMemory;
    transitions.* += 1;
}

fn renderTransitionLine(
    writer: *std.Io.Writer,
    transitions: *usize,
    omitted: *usize,
    name: []const u8,
    before: Availability,
    after: Availability,
    tool_count: ?usize,
) Allocator.Error!void {
    if (transitions.* == max_change_notice_transitions) {
        omitted.* += 1;
        return;
    }
    writer.writeAll("  ") catch return error.OutOfMemory;
    model_context_encoding.writeScalar(writer, name) catch return error.OutOfMemory;
    writer.print(": {s} -> {s}", .{ @tagName(before), @tagName(after) }) catch return error.OutOfMemory;
    if (tool_count) |count| {
        writer.print(" ({d} tools)\n", .{count}) catch return error.OutOfMemory;
    } else {
        writer.writeByte('\n') catch return error.OutOfMemory;
    }
    transitions.* += 1;
}

fn renderToolCountLine(
    writer: *std.Io.Writer,
    transitions: *usize,
    omitted: *usize,
    name: []const u8,
    before: ?usize,
    after: ?usize,
) Allocator.Error!void {
    if (transitions.* == max_change_notice_transitions) {
        omitted.* += 1;
        return;
    }
    writer.writeAll("  ") catch return error.OutOfMemory;
    model_context_encoding.writeScalar(writer, name) catch return error.OutOfMemory;
    writer.writeAll(": tools ") catch return error.OutOfMemory;
    if (before) |count| writer.print("{d}", .{count}) catch return error.OutOfMemory else writer.writeAll("unknown") catch return error.OutOfMemory;
    writer.writeAll(" -> ") catch return error.OutOfMemory;
    if (after) |count| writer.print("{d}\n", .{count}) catch return error.OutOfMemory else writer.writeAll("unknown\n") catch return error.OutOfMemory;
    transitions.* += 1;
}

fn renderRemovalLine(
    writer: *std.Io.Writer,
    transitions: *usize,
    omitted: *usize,
    name: []const u8,
) Allocator.Error!void {
    if (transitions.* == max_change_notice_transitions) {
        omitted.* += 1;
        return;
    }
    writer.writeAll("  ") catch return error.OutOfMemory;
    model_context_encoding.writeScalar(writer, name) catch return error.OutOfMemory;
    writer.writeAll(": removed\n") catch return error.OutOfMemory;
    transitions.* += 1;
}

fn findBaselineEntry(baseline: []const BaselineEntry, name: []const u8) ?BaselineEntry {
    for (baseline) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

fn findCurrentEntry(current: []const ServerSummary, name: []const u8) ?ServerSummary {
    for (current) |server| {
        if (std.mem.eql(u8, server.name, name)) return server;
    }
    return null;
}

pub fn classifyAvailability(
    connection: health.ConnectionState,
    authentication: health.AuthenticationState,
    deferred_for_ask: bool,
) Availability {
    return switch (health.classify(connection, authentication, deferred_for_ask)) {
        .disabled => .disabled,
        .connecting => .discovering,
        .ready => .ready,
        .needs_auth => .authentication_required,
        .failed => .failed,
        .unavailable => .unavailable,
        .on_demand => .available_on_demand,
    };
}

/// Returns an owned prompt section. The caller releases it with `deinit` unless
/// both values are intentionally retained by the supplied request arena.
pub fn render(alloc: Allocator, snapshot: Snapshot) Allocator.Error!PromptSection {
    return renderWithLimit(alloc, snapshot, max_prompt_bytes);
}

fn renderWithLimit(alloc: Allocator, snapshot: Snapshot, limit: usize) Allocator.Error!PromptSection {
    if (snapshot.servers.len == 0) {
        if (!partsFit(limit, &.{ header, empty_entry, footer })) {
            return .{ .text = try mem_utils.dupe(alloc, "") };
        }
        return .{ .text = try std.mem.concat(alloc, u8, &.{ header, empty_entry, footer }) };
    }

    const sorted = try alloc.alloc(*const ServerSummary, snapshot.servers.len);
    defer mem_utils.free(alloc, sorted);
    for (snapshot.servers, 0..) |*server, index| sorted[index] = server;
    sort_utils.sort(*const ServerSummary, sorted, {}, lessServerSummary);

    const entries = try alloc.alloc([]u8, sorted.len);
    var initialized: usize = 0;
    defer {
        for (entries[0..initialized]) |entry| mem_utils.free(alloc, entry);
        mem_utils.free(alloc, entries);
    }
    for (sorted, 0..) |server, index| {
        entries[index] = try renderEntry(alloc, server.*);
        initialized += 1;
    }

    if (entriesFit(limit, entries, null)) {
        return .{ .text = try joinEntries(alloc, entries, null) };
    }

    var retained_count: usize = 0;
    for (0..entries.len + 1) |candidate_count| {
        const marker = try truncationMarker(alloc, entries.len - candidate_count);
        defer mem_utils.free(alloc, marker);
        if (!entriesFit(limit, entries[0..candidate_count], marker)) break;
        retained_count = candidate_count;
    }
    const omitted_count = entries.len - retained_count;
    const marker = try truncationMarker(alloc, omitted_count);
    defer mem_utils.free(alloc, marker);
    const text = if (entriesFit(limit, entries[0..retained_count], marker))
        try joinEntries(alloc, entries[0..retained_count], marker)
    else
        try mem_utils.dupe(alloc, "");
    errdefer mem_utils.free(alloc, text);
    return .{
        .text = text,
        .notice = try std.fmt.allocPrint(
            alloc,
            "[context] omitted {d} MCP server{s} from the model catalog because the fixed {d}-byte budget was reached",
            .{ omitted_count, if (omitted_count == 1) "" else "s", limit },
        ),
    };
}

fn lessServerSummary(_: void, lhs: *const ServerSummary, rhs: *const ServerSummary) bool {
    return std.mem.lessThan(u8, lhs.name, rhs.name);
}

fn renderEntry(alloc: Allocator, server: ServerSummary) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    out.writer.writeAll("  <server name=\"") catch return error.OutOfMemory;
    model_context_encoding.writeScalar(&out.writer, server.name) catch return error.OutOfMemory;
    out.writer.print("\" state=\"{s}\"", .{@tagName(server.availability)}) catch return error.OutOfMemory;
    if (server.tool_count) |count| {
        out.writer.print(" tools=\"{d}\"", .{count}) catch return error.OutOfMemory;
    }
    out.writer.writeAll(" />\n") catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn truncationMarker(alloc: Allocator, omitted_count: usize) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "  <catalog_truncated omitted_count=\"{d}\" />\n",
        .{omitted_count},
    );
}

fn entriesFit(limit: usize, entries: []const []const u8, marker: ?[]const u8) bool {
    var remaining = limit;
    if (!consume(&remaining, header.len)) return false;
    for (entries) |entry| {
        if (!consume(&remaining, entry.len)) return false;
    }
    if (marker) |value| {
        if (!consume(&remaining, value.len)) return false;
    }
    return consume(&remaining, footer.len);
}

fn partsFit(limit: usize, parts: []const []const u8) bool {
    var remaining = limit;
    for (parts) |part| {
        if (!consume(&remaining, part.len)) return false;
    }
    return true;
}

fn consume(remaining: *usize, bytes: usize) bool {
    if (bytes > remaining.*) return false;
    remaining.* -= bytes;
    return true;
}

fn joinEntries(alloc: Allocator, entries: []const []const u8, marker: ?[]const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    out.writer.writeAll(header) catch return error.OutOfMemory;
    for (entries) |entry| out.writer.writeAll(entry) catch return error.OutOfMemory;
    if (marker) |value| out.writer.writeAll(value) catch return error.OutOfMemory;
    out.writer.writeAll(footer) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

test "render encodes names and bounds omissions without revealing omitted aliases" {
    const alloc = std.testing.allocator;
    var servers = [_]ServerSummary{
        .{ .name = @constCast("alpha"), .availability = .ready, .tool_count = 1 },
        .{ .name = @constCast("bravo"), .availability = .ready, .tool_count = 2 },
        .{ .name = @constCast("hidden<&\""), .availability = .failed },
    };

    var section = try renderWithLimit(alloc, .{ .servers = &servers }, 280);
    defer section.deinit(alloc);
    try std.testing.expect(section.text.len <= 280);
    try std.testing.expect(section.notice != null);
    try std.testing.expect(std.mem.find(u8, section.notice.?, "omitted 3 MCP servers") != null);
    try std.testing.expect(std.mem.find(u8, section.notice.?, "hidden") == null);
    try std.testing.expect(std.mem.find(u8, section.text, "hidden<&\"") == null);
}

fn checkRenderAllocationFailures(alloc: Allocator) !void {
    var servers = [_]ServerSummary{
        .{ .name = @constCast("alpha"), .availability = .ready, .tool_count = 2 },
        .{ .name = @constCast("beta"), .availability = .failed },
    };
    var section = try render(alloc, .{ .servers = &servers });
    section.deinit(alloc);
}

test "render cleans up every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkRenderAllocationFailures,
        .{},
    );
}

test "renderChangeNotice bounds the transition list and encodes names" {
    const alloc = std.testing.allocator;
    var baseline: [10]BaselineEntry = undefined;
    var current: [10]ServerSummary = undefined;
    var names: [10][]u8 = undefined;
    for (0..10) |index| {
        names[index] = try std.fmt.allocPrint(alloc, "server<{d}>", .{index});
    }
    defer for (names) |name| alloc.free(name);
    for (0..10) |index| {
        baseline[index] = .{ .name = names[index], .availability = .failed };
        current[index] = .{ .name = names[index], .availability = .ready };
    }

    const notice = try renderChangeNotice(alloc, &baseline, &current);
    defer alloc.free(notice.?);

    try std.testing.expect(std.mem.find(u8, notice.?, "server&lt;0&gt;: failed -> ready") != null);
    try std.testing.expect(std.mem.find(u8, notice.?, "server&lt;7&gt;: failed -> ready") != null);
    try std.testing.expect(std.mem.find(u8, notice.?, "server&lt;8&gt;") == null);
    try std.testing.expect(std.mem.find(u8, notice.?, "and 2 more changes") != null);
}

test "model catalog baseline records settled availability changes once and waits out discovery" {
    const alloc = std.testing.allocator;
    var baseline: Baseline = .{};
    defer baseline.deinit(alloc);
    const discovering = [_]ServerSummary{.{ .name = @constCast("linear"), .availability = .discovering }};
    try std.testing.expect((try baseline.observe(alloc, alloc, &discovering)) == null);
    try std.testing.expect(baseline.entries == null);
    const before = [_]ServerSummary{.{ .name = @constCast("linear"), .availability = .authentication_required }};
    try std.testing.expect((try baseline.observe(alloc, alloc, &before)) == null);
    const after = [_]ServerSummary{.{ .name = @constCast("linear"), .availability = .ready, .tool_count = 74 }};
    const changed = (try baseline.observe(alloc, alloc, &after)).?;
    defer alloc.free(changed);
    try std.testing.expect(std.mem.find(u8, changed, "linear: authentication_required -> ready (74 tools)") != null);
    const stable_entries = baseline.entries.?.ptr;
    try std.testing.expect((try baseline.observe(alloc, alloc, &after)) == null);
    try std.testing.expect(baseline.entries.?.ptr == stable_entries);
    const failed = [_]ServerSummary{.{ .name = @constCast("linear"), .availability = .failed }};
    const outage = (try baseline.observe(alloc, alloc, &failed)).?;
    defer alloc.free(outage);
    try std.testing.expect(std.mem.find(u8, outage, "linear: ready -> failed") != null);
}
