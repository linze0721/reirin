const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const types = @import("../shared/types.zig");
const telemetry = @import("../telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;

/// Opaque provider-owned identity borrowed for the policy and runtime lifetime.
pub const SearchBackendId = struct {
    value: []const u8,

    pub fn eql(self: SearchBackendId, other: SearchBackendId) bool {
        return std.mem.eql(u8, self.value, other.value);
    }
};

pub const BackendFeatureMode = enum {
    unsupported,
    best_effort,
    pass_through,
    post_filter,
};

pub const BackendCapabilities = struct {
    max_uses: BackendFeatureMode = .unsupported,
    allowed_domains: BackendFeatureMode = .unsupported,
    blocked_domains: BackendFeatureMode = .unsupported,
    ordered_sources: bool = false,
    usage: bool = false,
    terminal_incomplete: bool = false,
    timeout: bool = false,
    cancellation: bool = false,
    result_bounds: BackendFeatureMode = .unsupported,
};

pub const Request = struct {
    telemetry_ctx: telemetry.Context = .{},
    query: []const u8,
    allowed_domains: ?[]const []const u8 = null,
    blocked_domains: ?[]const []const u8 = null,
};

pub const ProviderRequest = struct {
    telemetry_ctx: telemetry.Context = .{},
    backend: SearchBackendId,
    query: []const u8,
    allowed_domains: ?[]const []const u8 = null,
    blocked_domains: ?[]const []const u8 = null,
    max_uses: u8 = 8,
    max_results: u8 = 10,
    max_output_tokens: u32 = 4096,
    max_output_chars: usize = 100_000,
    timeout_ms: u32 = 30_000,
    cancel_flag: *const std.atomic.Value(bool),
};

pub const Progress = union(enum) {
    query_update: []const u8,
    results_received: struct {
        query: []const u8,
        result_count: usize,
    },
};

pub const ProgressFn = *const fn (*anyopaque, Progress) anyerror!void;

pub const Source = struct {
    title: []const u8,
    url: []const u8,
    /// Provider-cited excerpt, when the backend reports one.
    snippet: ?[]const u8 = null,

    pub fn deinit(self: Source, alloc: Allocator) void {
        mem_utils.free(alloc, self.title);
        mem_utils.free(alloc, self.url);
        if (self.snippet) |text| mem_utils.free(alloc, text);
    }
};

/// Admits only absolute http(s) URLs with a host, no userinfo, and no
/// whitespace or control bytes, so citations cannot smuggle credentials or
/// break Markdown links.
pub fn isSafeCitationUrl(url: []const u8) bool {
    const authority_start = if (std.mem.startsWith(u8, url, "https://"))
        "https://".len
    else if (std.mem.startsWith(u8, url, "http://"))
        "http://".len
    else
        return false;
    var authority_end = authority_start;
    while (authority_end < url.len) : (authority_end += 1) {
        const char = url[authority_end];
        if (char == '/' or char == '?' or char == '#') break;
    }
    if (authority_end == authority_start) return false;
    if (std.mem.findScalar(u8, url[authority_start..authority_end], '@') != null) return false;
    for (url) |char| {
        if (char < 0x20 or char == 0x7f or std.ascii.isWhitespace(char)) return false;
    }
    return true;
}

pub const SearchBlock = struct {
    tool_use_id: []const u8,
    content: []const Source,

    pub fn deinit(self: SearchBlock, alloc: Allocator) void {
        mem_utils.free(alloc, self.tool_use_id);
        for (self.content) |source| source.deinit(alloc);
        mem_utils.free(alloc, self.content);
    }
};

pub const TerminalIncomplete = struct {
    stop_reason: []const u8,
    message: []const u8,

    pub fn deinit(self: TerminalIncomplete, alloc: Allocator) void {
        mem_utils.free(alloc, self.stop_reason);
        mem_utils.free(alloc, self.message);
    }
};

pub const ResultItem = union(enum) {
    commentary: []const u8,
    search: SearchBlock,
    error_text: []const u8,
    terminal_incomplete: TerminalIncomplete,

    pub fn deinit(self: ResultItem, alloc: Allocator) void {
        switch (self) {
            .commentary => |text| mem_utils.free(alloc, text),
            .search => |search| search.deinit(alloc),
            .error_text => |text| mem_utils.free(alloc, text),
            .terminal_incomplete => |incomplete| incomplete.deinit(alloc),
        }
    }
};

/// Provider output whose content and stop reason are owned by the caller.
pub const ProviderResponse = struct {
    content: []const ResultItem = &.{},
    stop_reason: ?[]const u8 = null,
    usage: ?types.ToolUsage = null,

    pub fn takeContent(self: *ProviderResponse) []const ResultItem {
        const content = self.content;
        self.content = &.{};
        return content;
    }

    pub fn deinit(self: *ProviderResponse, alloc: Allocator) void {
        deinitItems(alloc, self.content);
        if (self.stop_reason) |reason| mem_utils.free(alloc, reason);
        self.* = .{};
    }
};

/// Search output with a borrowed query and owned result allocations. The
/// caller must call `deinit` with the allocator that received the output.
pub const Output = struct {
    query: []const u8,
    results: []const ResultItem,
    incomplete: bool = false,
    duration_ms: u64,
    web_search_requests: u32,

    pub fn deinit(self: *Output, alloc: Allocator) void {
        deinitItems(alloc, self.results);
        self.results = &.{};
    }
};

/// Executor output whose result allocations are owned by the caller.
pub const ExecutionOutput = struct {
    output: Output,
    inner_usage: ?types.ToolUsage = null,

    pub fn deinit(self: *ExecutionOutput, alloc: Allocator) void {
        self.output.deinit(alloc);
        self.* = undefined;
    }
};

fn deinitItems(alloc: Allocator, items: []const ResultItem) void {
    for (items) |item| item.deinit(alloc);
    mem_utils.free(alloc, items);
}

/// One private hosted-search request, independent of wire protocol.
pub const HostedSearchRequest = struct {
    model: []const u8,
    instructions: []const u8,
    query: []const u8,
    allowed_domains: ?[]const []const u8 = null,
    blocked_domains: ?[]const []const u8 = null,
    max_uses: u8,
    /// Sent only as Anthropic's mandatory `max_tokens`; Responses omits it.
    max_output_tokens: u32,
};

/// Borrowed source fields a hosted-search decoder found; `ResultBuilder`
/// copies what it keeps.
pub const SourceView = struct {
    title: ?[]const u8 = null,
    url: []const u8,
    snippet: ?[]const u8 = null,
};

/// Accumulates ordered hosted-search output with owned allocations. Unsafe
/// URLs are dropped, each search keeps at most `max_results` sources, and
/// cited sources are deduplicated by URL into one trailing `citations` block.
pub const ResultBuilder = struct {
    alloc: Allocator,
    max_results: usize,
    items: std.ArrayList(ResultItem) = .empty,
    citations: std.ArrayList(Source) = .empty,
    searches: u32 = 0,

    pub fn init(alloc: Allocator, max_results: usize) ResultBuilder {
        return .{ .alloc = alloc, .max_results = max_results };
    }

    pub fn deinit(self: *ResultBuilder) void {
        for (self.items.items) |item| item.deinit(self.alloc);
        self.items.deinit(self.alloc);
        for (self.citations.items) |source| source.deinit(self.alloc);
        self.citations.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn addCommentary(self: *ResultBuilder, text: []const u8) !void {
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
        try self.appendOwnedText(.commentary, text);
    }

    pub fn addError(self: *ResultBuilder, text: []const u8) !void {
        try self.appendOwnedText(.error_text, text);
    }

    fn appendOwnedText(self: *ResultBuilder, comptime tag: std.meta.Tag(ResultItem), text: []const u8) !void {
        try self.items.ensureUnusedCapacity(self.alloc, 1);
        self.items.appendAssumeCapacity(@unionInit(ResultItem, @tagName(tag), try mem_utils.dupe(self.alloc, text)));
    }

    /// Records one executed search, even when it returned no usable sources.
    pub fn addSearch(self: *ResultBuilder, tool_use_id: []const u8, sources: []const SourceView) !void {
        self.searches +|= 1;
        var kept: std.ArrayList(Source) = .empty;
        errdefer {
            for (kept.items) |source| source.deinit(self.alloc);
            kept.deinit(self.alloc);
        }
        for (sources) |view| {
            if (kept.items.len >= self.max_results) break;
            if (!isSafeCitationUrl(view.url)) continue;
            try kept.ensureUnusedCapacity(self.alloc, 1);
            kept.appendAssumeCapacity(try self.ownSource(view));
        }
        const id = try mem_utils.dupe(self.alloc, tool_use_id);
        errdefer mem_utils.free(self.alloc, id);
        try self.items.ensureUnusedCapacity(self.alloc, 1);
        const content = try kept.toOwnedSlice(self.alloc);
        self.items.appendAssumeCapacity(.{ .search = .{ .tool_use_id = id, .content = content } });
    }

    pub fn addCitation(self: *ResultBuilder, view: SourceView) !void {
        if (!isSafeCitationUrl(view.url)) return;
        for (self.citations.items) |existing| if (std.mem.eql(u8, existing.url, view.url)) return;
        if (self.citations.items.len >= self.max_results) return;
        try self.citations.ensureUnusedCapacity(self.alloc, 1);
        self.citations.appendAssumeCapacity(try self.ownSource(view));
    }

    fn ownSource(self: *ResultBuilder, view: SourceView) !Source {
        const title = try mem_utils.dupe(self.alloc, view.title orelse view.url);
        errdefer mem_utils.free(self.alloc, title);
        const url = try mem_utils.dupe(self.alloc, view.url);
        errdefer mem_utils.free(self.alloc, url);
        const snippet = if (view.snippet) |text| try mem_utils.dupe(self.alloc, text) else null;
        return .{ .title = title, .url = url, .snippet = snippet };
    }

    /// Transfers everything into a response; the builder is left empty.
    pub fn finish(
        self: *ResultBuilder,
        incomplete: ?struct { stop_reason: []const u8, message: []const u8 },
        stop_reason: ?[]const u8,
        usage: types.ToolUsage,
    ) !ProviderResponse {
        if (self.citations.items.len > 0) {
            const id = try mem_utils.dupe(self.alloc, "citations");
            errdefer mem_utils.free(self.alloc, id);
            try self.items.ensureUnusedCapacity(self.alloc, 1);
            const content = try self.citations.toOwnedSlice(self.alloc);
            self.items.appendAssumeCapacity(.{ .search = .{ .tool_use_id = id, .content = content } });
        }
        if (incomplete) |value| {
            const reason = try mem_utils.dupe(self.alloc, value.stop_reason);
            errdefer mem_utils.free(self.alloc, reason);
            const message = try mem_utils.dupe(self.alloc, value.message);
            errdefer mem_utils.free(self.alloc, message);
            try self.items.ensureUnusedCapacity(self.alloc, 1);
            self.items.appendAssumeCapacity(.{ .terminal_incomplete = .{ .stop_reason = reason, .message = message } });
        }
        const owned_stop = if (stop_reason) |value| try mem_utils.dupe(self.alloc, value) else null;
        errdefer if (owned_stop) |value| mem_utils.free(self.alloc, value);
        var total = usage;
        total.web_search_requests = @max(total.web_search_requests, self.searches);
        const content: []const ResultItem = if (self.items.items.len == 0) &.{} else try self.items.toOwnedSlice(self.alloc);
        self.items = .empty;
        return .{ .content = content, .stop_reason = owned_stop, .usage = total };
    }
};
