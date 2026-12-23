const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");

const Allocator = std.mem.Allocator;

pub const max_search_limit: u32 = 20;

pub const SearchScope = enum {
    web,
    images,
    arxiv,
    ssrn,
    fofa,
    fofa_stats,
    fofa_host,

    pub fn isFofa(self: SearchScope) bool {
        return switch (self) {
            .fofa, .fofa_stats, .fofa_host => true,
            else => false,
        };
    }
};

pub const fofa_fields = [_][]const u8{
    "ip",               "port",            "protocol",    "country",         "country_name",
    "region",           "city",            "longitude",   "latitude",        "asn",
    "org",              "host",            "domain",      "os",              "server",
    "icp",              "title",           "jarm",        "header",          "banner",
    "cert",             "base_protocol",   "link",        "cert.issuer.org", "cert.issuer.cn",
    "cert.subject.org", "cert.subject.cn", "tls.ja3s",    "tls.version",     "cert.sn",
    "cert.not_before",  "cert.not_after",  "cert.domain",
};

pub const Input = struct {
    query: []u8,
    allowed_domains: ?[][]u8 = null,
    blocked_domains: ?[][]u8 = null,
    /// Gateway route only: 1-20 results, or a positive u32 size for FOFA search.
    limit: ?u32 = null,
    /// Gateway route only: where to search.
    in: ?SearchScope = null,
    fields: ?[][]u8 = null,
    page: ?u32 = null,
    next: ?[]u8 = null,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        mem_utils.free(alloc, self.query);
        freeOptionalStrings(alloc, self.allowed_domains);
        freeOptionalStrings(alloc, self.blocked_domains);
        freeOptionalStrings(alloc, self.fields);
        if (self.next) |cursor| mem_utils.free(alloc, cursor);
        self.* = .{ .query = &.{} };
    }
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search arguments must be valid JSON") },
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search arguments must be an object") };
    }
    if (unknownField(parsed.value.object)) |field| {
        return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "web_search field \"{s}\" is not supported", .{field}) };
    }

    const query_value = parsed.value.object.get("query") orelse {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search field \"query\" is required") };
    };
    if (query_value != .string) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search field \"query\" must be a string") };
    }
    const query_len = std.unicode.utf8CountCodepoints(query_value.string) catch {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search field \"query\" must be valid UTF-8") };
    };
    if (query_len < 2) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search field \"query\" must contain at least two characters") };
    }

    const in: ?SearchScope = if (parsed.value.object.get("in")) |value| switch (value) {
        .string => |text| std.meta.stringToEnum(SearchScope, text) orelse
            return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search field \"in\" must be one of web, images, arxiv, ssrn, fofa, fofa_stats, fofa_host") },
        else => return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search field \"in\" must be one of web, images, arxiv, ssrn, fofa, fofa_stats, fofa_host") },
    } else null;
    const is_fofa = (in orelse SearchScope.web).isFofa();
    const limit_error = if (is_fofa)
        "web_search field \"limit\" must be an integer from 1 to 4294967295 for FOFA"
    else
        "web_search field \"limit\" must be an integer from 1 to 20";
    const max_limit: u32 = if (is_fofa) std.math.maxInt(u32) else max_search_limit;
    const limit: ?u32 = if (parsed.value.object.get("limit")) |value| switch (value) {
        .integer => |number| if (number >= 1 and number <= max_limit)
            @intCast(number)
        else
            return .{ .failure = try mem_utils.dupe(ctx.allocator, limit_error) },
        else => return .{ .failure = try mem_utils.dupe(ctx.allocator, limit_error) },
    } else null;
    const page: ?u32 = if (parsed.value.object.get("page")) |value| switch (value) {
        .integer => |number| if (number >= 1 and number <= std.math.maxInt(u32))
            @intCast(number)
        else
            return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search field \"page\" must be an integer from 1 to 4294967295") },
        else => return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search field \"page\" must be an integer from 1 to 4294967295") },
    } else null;

    var owned = DecodeOwned{ .alloc = ctx.allocator };
    defer owned.deinit();

    owned.query = try mem_utils.dupe(ctx.allocator, query_value.string);
    owned.limit = limit;
    owned.in = in;
    owned.page = page;
    if (parsed.value.object.get("next")) |value| {
        if (value != .string) return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search field \"next\" must be a string") };
        owned.next = try mem_utils.dupe(ctx.allocator, value.string);
    }

    const allowed_decoded = try decodeOptionalStrings(ctx, parsed.value.object, "allowed_domains");
    owned.allowed_domains = switch (allowed_decoded) {
        .strings => |strings| strings,
        .failure => |reason| return .{ .failure = reason },
    };

    const blocked_decoded = try decodeOptionalStrings(ctx, parsed.value.object, "blocked_domains");
    owned.blocked_domains = switch (blocked_decoded) {
        .strings => |strings| strings,
        .failure => |reason| return .{ .failure = reason },
    };

    const fields_decoded = try decodeOptionalStrings(ctx, parsed.value.object, "fields");
    owned.fields = switch (fields_decoded) {
        .strings => |strings| strings,
        .failure => |reason| return .{ .failure = reason },
    };
    if (parsed.value.object.contains("fields") and owned.fields == null) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "web_search field \"fields\" must contain at least one supported FOFA field") };
    }

    const input = try ctx.allocator.create(Input);
    input.* = owned.take();
    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

pub fn validate(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    const input = erased.as(Input);
    if (hasValues(input.allowed_domains) and hasValues(input.blocked_domains)) {
        return try mem_utils.dupe(ctx.allocator, "web_search accepts only one non-empty domain filter");
    }
    const scope = input.in orelse .web;
    if (input.fields) |fields| {
        if (scope != .fofa and scope != .fofa_stats) {
            return try mem_utils.dupe(ctx.allocator, "web_search field \"fields\" is available only for in=fofa or in=fofa_stats");
        }
        for (fields) |field| {
            var supported = false;
            for (fofa_fields) |candidate| {
                if (std.mem.eql(u8, field, candidate)) {
                    supported = true;
                    break;
                }
            }
            if (!supported) return try std.fmt.allocPrint(ctx.allocator, "web_search FOFA field \"{s}\" is not supported", .{field});
        }
    }
    if ((input.page != null or input.next != null) and scope != .fofa) {
        return try mem_utils.dupe(ctx.allocator, "web_search fields \"page\" and \"next\" are available only for in=fofa");
    }
    if (input.page != null and input.next != null) {
        return try mem_utils.dupe(ctx.allocator, "web_search accepts only one of \"page\" or \"next\"");
    }
    if (input.limit != null and (scope == .fofa_stats or scope == .fofa_host)) {
        return try mem_utils.dupe(ctx.allocator, "web_search field \"limit\" is unavailable for in=fofa_stats and in=fofa_host");
    }
    if (scope == .fofa_host and !isHostQuery(input.query)) {
        return try mem_utils.dupe(ctx.allocator, "web_search in=fofa_host requires a hostname or IP address without a scheme, port, path, or FOFA expression");
    }
    return null;
}

fn isHostQuery(query: []const u8) bool {
    if (std.Io.net.IpAddress.parse(query, 0)) |_| {
        return true;
    } else |_| {}
    const host = if (std.mem.endsWith(u8, query, ".")) query[0 .. query.len - 1] else query;
    if (host.len == 0 or host.len > 253) return false;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (!std.ascii.isAlphanumeric(label[0]) or !std.ascii.isAlphanumeric(label[label.len - 1])) return false;
        for (label) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    }
    return true;
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn freeOptionalStrings(alloc: Allocator, strings: ?[][]u8) void {
    const values = strings orelse return;
    for (values) |value| mem_utils.free(alloc, value);
    mem_utils.free(alloc, values);
}

const OptionalStringsDecodeResult = union(enum) {
    strings: ?[][]u8,
    failure: []u8,
};

const DecodeOwned = struct {
    alloc: Allocator,
    query: ?[]u8 = null,
    allowed_domains: ?[][]u8 = null,
    blocked_domains: ?[][]u8 = null,
    limit: ?u32 = null,
    in: ?SearchScope = null,
    fields: ?[][]u8 = null,
    page: ?u32 = null,
    next: ?[]u8 = null,

    fn deinit(self: *DecodeOwned) void {
        if (self.query) |query| mem_utils.free(self.alloc, query);
        freeOptionalStrings(self.alloc, self.allowed_domains);
        freeOptionalStrings(self.alloc, self.blocked_domains);
        freeOptionalStrings(self.alloc, self.fields);
        if (self.next) |cursor| mem_utils.free(self.alloc, cursor);
    }

    fn take(self: *DecodeOwned) Input {
        const input = Input{
            .query = self.query.?,
            .allowed_domains = self.allowed_domains,
            .blocked_domains = self.blocked_domains,
            .limit = self.limit,
            .in = self.in,
            .fields = self.fields,
            .page = self.page,
            .next = self.next,
        };
        self.query = null;
        self.allowed_domains = null;
        self.blocked_domains = null;
        self.fields = null;
        self.next = null;
        return input;
    }
};

fn decodeOptionalStrings(ctx: tool_dispatch.DispatchContext, object: std.json.ObjectMap, field: []const u8) tool_dispatch.DispatchError!OptionalStringsDecodeResult {
    const value = object.get(field) orelse return .{ .strings = null };
    if (value != .array) {
        return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "web_search field \"{s}\" must be an array of strings", .{field}) };
    }

    const strings = try ctx.allocator.alloc([]u8, value.array.items.len);
    var owned_strings: ?[][]u8 = strings;
    var initialized: usize = 0;
    defer {
        if (owned_strings) |values| {
            for (values[0..initialized]) |string| mem_utils.free(ctx.allocator, string);
            mem_utils.free(ctx.allocator, values);
        }
    }

    for (value.array.items, 0..) |item, index| {
        if (item != .string) {
            return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "web_search field \"{s}\" item {d} must be a string", .{ field, index }) };
        }
        strings[index] = try mem_utils.dupe(ctx.allocator, item.string);
        initialized += 1;
    }
    if (strings.len == 0) {
        return .{ .strings = null };
    }
    owned_strings = null;
    return .{ .strings = strings };
}

fn unknownField(object: std.json.ObjectMap) ?[]const u8 {
    var fields = object.iterator();
    while (fields.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "query")) continue;
        if (std.mem.eql(u8, entry.key_ptr.*, "allowed_domains")) continue;
        if (std.mem.eql(u8, entry.key_ptr.*, "blocked_domains")) continue;
        if (std.mem.eql(u8, entry.key_ptr.*, "limit")) continue;
        if (std.mem.eql(u8, entry.key_ptr.*, "in")) continue;
        if (std.mem.eql(u8, entry.key_ptr.*, "fields")) continue;
        if (std.mem.eql(u8, entry.key_ptr.*, "page")) continue;
        if (std.mem.eql(u8, entry.key_ptr.*, "next")) continue;
        return entry.key_ptr.*;
    }
    return null;
}

fn hasValues(strings: ?[][]u8) bool {
    return if (strings) |values| values.len > 0 else false;
}

fn expectDecodeInput(args_json: []const u8, expected_query: []const u8) !tool_dispatch.ToolInput {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, args_json);
    switch (decoded) {
        .failure => |body| {
            defer mem_utils.free(alloc, body);
            return error.TestExpectedEqual;
        },
        .input => |input| {
            const decoded_input = input.as(Input);
            try std.testing.expectEqualStrings(expected_query, decoded_input.query);
            return input;
        },
    }
}

test "web_search decode rejects invalid argument shapes" {
    try tool_dispatch.expectDecodeFailure(decode, "{", "web_search arguments must be valid JSON");
    try tool_dispatch.expectDecodeFailure(decode, "[]", "web_search arguments must be an object");
    try tool_dispatch.expectDecodeFailure(decode, "{\"query\":\"ok\",\"extra\":true}", "web_search field \"extra\" is not supported");
    try tool_dispatch.expectDecodeFailure(decode, "{}", "web_search field \"query\" is required");
    try tool_dispatch.expectDecodeFailure(decode, "{\"query\":1}", "web_search field \"query\" must be a string");
    try tool_dispatch.expectDecodeFailure(decode, "{\"query\":\"a\"}", "web_search field \"query\" must contain at least two characters");
    try tool_dispatch.expectDecodeFailure(
        decode,
        "{\"query\":\"zig\",\"allowed_domains\":\"example.com\"}",
        "web_search field \"allowed_domains\" must be an array of strings",
    );
    try tool_dispatch.expectDecodeFailure(
        decode,
        "{\"query\":\"zig\",\"blocked_domains\":[\"example.com\",1]}",
        "web_search field \"blocked_domains\" item 1 must be a string",
    );
}

test "web_search decode owns query and optional domain filters" {
    const alloc = std.testing.allocator;
    const input = try expectDecodeInput(
        "{\"query\":\"zig allocators\",\"allowed_domains\":[\"ziglang.org\",\"example.com\"],\"blocked_domains\":[]}",
        "zig allocators",
    );
    defer input.deinit(alloc);

    const decoded = input.as(Input);
    try std.testing.expect(decoded.allowed_domains != null);
    try std.testing.expect(decoded.blocked_domains == null);
    try std.testing.expectEqual(@as(usize, 2), decoded.allowed_domains.?.len);
    try std.testing.expectEqualStrings("ziglang.org", decoded.allowed_domains.?[0]);
    try std.testing.expectEqualStrings("example.com", decoded.allowed_domains.?[1]);
}

test "web_search validation rejects only simultaneous populated domain filters" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, rejected: bool }{
        .{ .json = "{\"query\":\"zig allocators\",\"allowed_domains\":[\"ziglang.org\"],\"blocked_domains\":[\"example.com\"]}", .rejected = true },
        .{ .json = "{\"query\":\"zig allocators\",\"allowed_domains\":[],\"blocked_domains\":[\"example.com\"]}", .rejected = false },
        .{ .json = "{\"query\":\"zig allocators\",\"allowed_domains\":[\"ziglang.org\"],\"blocked_domains\":[]}", .rejected = false },
    };
    for (cases) |case| {
        const input = try expectDecodeInput(case.json, "zig allocators");
        defer input.deinit(alloc);
        const reason = try validate(.{ .allocator = alloc }, input);
        defer if (reason) |body| alloc.free(body);
        if (case.rejected) {
            try std.testing.expectEqualStrings("web_search accepts only one non-empty domain filter", reason.?);
        } else {
            try std.testing.expect(reason == null);
        }
    }
}

fn expectValidationFailure(args_json: []const u8, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, args_json);
    const input = switch (decoded) {
        .input => |input| input,
        .failure => |reason| {
            defer alloc.free(reason);
            return error.TestExpectedEqual;
        },
    };
    defer input.deinit(alloc);
    const reason = try validate(.{ .allocator = alloc }, input);
    defer if (reason) |body| alloc.free(body);
    try std.testing.expectEqualStrings(expected, reason orelse return error.TestExpectedEqual);
}

test "web_search FOFA decode owns fields page and empty next cursor" {
    const alloc = std.testing.allocator;
    const paged = try expectDecodeInput(
        \\{"query":"title=\"nginx\" && country=\"CN\"","in":"fofa","fields":["ip","port","cert.issuer.org","tls.ja3s"],"limit":4294967295,"page":4294967295}
    , "title=\"nginx\" && country=\"CN\"");
    defer paged.deinit(alloc);
    const input = paged.as(Input);
    try std.testing.expectEqual(SearchScope.fofa, input.in.?);
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), input.limit);
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), input.page);
    try std.testing.expectEqual(@as(usize, 4), input.fields.?.len);
    try std.testing.expectEqualStrings("cert.issuer.org", input.fields.?[2]);
    try std.testing.expectEqualStrings("tls.ja3s", input.fields.?[3]);
    try std.testing.expect((try validate(.{ .allocator = alloc }, paged)) == null);

    const next = try expectDecodeInput(
        \\{"query":"port=\"443\"","in":"fofa","next":"","limit":10000}
    , "port=\"443\"");
    defer next.deinit(alloc);
    try std.testing.expect(next.as(Input).next != null);
    try std.testing.expectEqualStrings("", next.as(Input).next.?);
    try std.testing.expect((try validate(.{ .allocator = alloc }, next)) == null);
}

test "web_search FOFA corpora accept stats fields and bare host queries" {
    const alloc = std.testing.allocator;
    const stats = try expectDecodeInput(
        \\{"query":"domain=\"example.com\"","in":"fofa_stats","fields":["country","port"]}
    , "domain=\"example.com\"");
    defer stats.deinit(alloc);
    try std.testing.expectEqual(SearchScope.fofa_stats, stats.as(Input).in.?);
    try std.testing.expect((try validate(.{ .allocator = alloc }, stats)) == null);

    for ([_][]const u8{ "example.com", "sub-domain.example.com.", "192.0.2.1", "2001:db8::1", "::1", "localhost" }) |host| {
        const json = try std.fmt.allocPrint(alloc, "{{\"query\":\"{s}\",\"in\":\"fofa_host\"}}", .{host});
        defer alloc.free(json);
        const input = try expectDecodeInput(json, host);
        defer input.deinit(alloc);
        try std.testing.expectEqual(SearchScope.fofa_host, input.as(Input).in.?);
        try std.testing.expect((try validate(.{ .allocator = alloc }, input)) == null);
    }
}

test "web_search FOFA decode rejects malformed options and request bounds" {
    try tool_dispatch.expectDecodeFailure(decode, "{\"query\":\"ok\",\"in\":\"fofa\",\"fields\":\"ip\"}", "web_search field \"fields\" must be an array of strings");
    try tool_dispatch.expectDecodeFailure(decode, "{\"query\":\"ok\",\"in\":\"fofa\",\"fields\":[1]}", "web_search field \"fields\" item 0 must be a string");
    try tool_dispatch.expectDecodeFailure(decode, "{\"query\":\"ok\",\"in\":\"fofa\",\"fields\":[]}", "web_search field \"fields\" must contain at least one supported FOFA field");
    for ([_][]const u8{ "0", "-1", "4294967296", "1.5", "\"2\"", "null" }) |number| {
        const limit = try std.fmt.allocPrint(std.testing.allocator, "{{\"query\":\"ok\",\"in\":\"fofa\",\"limit\":{s}}}", .{number});
        defer std.testing.allocator.free(limit);
        try tool_dispatch.expectDecodeFailure(decode, limit, "web_search field \"limit\" must be an integer from 1 to 4294967295 for FOFA");
        const page = try std.fmt.allocPrint(std.testing.allocator, "{{\"query\":\"ok\",\"in\":\"fofa\",\"page\":{s}}}", .{number});
        defer std.testing.allocator.free(page);
        try tool_dispatch.expectDecodeFailure(decode, page, "web_search field \"page\" must be an integer from 1 to 4294967295");
    }
    try tool_dispatch.expectDecodeFailure(decode, "{\"query\":\"ok\",\"in\":\"fofa\",\"next\":1}", "web_search field \"next\" must be a string");
    try tool_dispatch.expectDecodeFailure(decode, "{\"query\":\"ok\",\"limit\":21}", "web_search field \"limit\" must be an integer from 1 to 20");
}

test "web_search FOFA validation restricts fields page next and ignored limits" {
    for ([_][]const u8{ "web", "images", "arxiv", "ssrn", "fofa_host" }) |scope| {
        const json = try std.fmt.allocPrint(std.testing.allocator, "{{\"query\":\"example.com\",\"in\":\"{s}\",\"fields\":[\"ip\"]}}", .{scope});
        defer std.testing.allocator.free(json);
        try expectValidationFailure(json, "web_search field \"fields\" is available only for in=fofa or in=fofa_stats");
    }
    try expectValidationFailure("{\"query\":\"ok\",\"fields\":[\"ip\"]}", "web_search field \"fields\" is available only for in=fofa or in=fofa_stats");
    for ([_][]const u8{ "web", "images", "arxiv", "ssrn", "fofa_stats", "fofa_host" }) |scope| {
        for ([_][]const u8{ "\"page\":1", "\"next\":\"\"" }) |option| {
            const json = try std.fmt.allocPrint(std.testing.allocator, "{{\"query\":\"example.com\",\"in\":\"{s}\",{s}}}", .{ scope, option });
            defer std.testing.allocator.free(json);
            try expectValidationFailure(json, "web_search fields \"page\" and \"next\" are available only for in=fofa");
        }
    }
    try expectValidationFailure("{\"query\":\"ok\",\"page\":1}", "web_search fields \"page\" and \"next\" are available only for in=fofa");
    try expectValidationFailure("{\"query\":\"ok\",\"next\":\"\"}", "web_search fields \"page\" and \"next\" are available only for in=fofa");
    try expectValidationFailure("{\"query\":\"ok\",\"in\":\"fofa\",\"page\":1,\"next\":\"\"}", "web_search accepts only one of \"page\" or \"next\"");
    try expectValidationFailure("{\"query\":\"ok\",\"in\":\"fofa_stats\",\"limit\":1}", "web_search field \"limit\" is unavailable for in=fofa_stats and in=fofa_host");
    try expectValidationFailure("{\"query\":\"example.com\",\"in\":\"fofa_host\",\"limit\":1}", "web_search field \"limit\" is unavailable for in=fofa_stats and in=fofa_host");
    try expectValidationFailure("{\"query\":\"ok\",\"in\":\"fofa\",\"fields\":[\"ip\",\"unknown\"]}", "web_search FOFA field \"unknown\" is not supported");
    try expectValidationFailure("{\"query\":\"ok\",\"in\":\"fofa_stats\",\"fields\":[\"\"]}", "web_search FOFA field \"\" is not supported");
}

test "web_search FOFA host validation rejects URLs expressions and malformed hosts" {
    for ([_][]const u8{ "https://example.com", "example.com/path", "example.com:443", "title=nginx", "example com", "bad..example", "-bad.example", "bad-.example", "[2001:db8::1]", "2001:db8::xyz" }) |host| {
        const json = try std.fmt.allocPrint(std.testing.allocator, "{{\"query\":\"{s}\",\"in\":\"fofa_host\"}}", .{host});
        defer std.testing.allocator.free(json);
        try expectValidationFailure(json, "web_search in=fofa_host requires a hostname or IP address without a scheme, port, path, or FOFA expression");
    }
}
