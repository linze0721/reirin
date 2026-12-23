const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const domain = @import("domain.zig");
const types = @import("../shared/types.zig");
const model_query = @import("../config/model_query.zig");
const json_comparison = @import("../shared/json_comparison.zig");
const resource_contract = @import("resource_contract.zig");
const memorial = @import("../crew/memorial.zig");

const Allocator = std.mem.Allocator;

const max_error_code_bytes: usize = 64;

/// Catalog candidates surfaced for ambiguous or unknown model overrides.
pub const max_model_match_candidates: usize = 4;
/// Catalog IDs listed when an override resembles nothing, so the caller can
/// pick a real model instead of probing with guesses.
pub const max_listed_catalog_models: usize = 32;

/// Outcome of matching a requested model override against the cached catalog.
/// Returned slices are allocated from the allocator passed to
/// `matchCatalogModel`; the caller owns them.
pub const ModelCatalogMatch = union(enum) {
    /// No catalog entries were available; the override passes through unchanged.
    no_catalog,
    /// Exactly one catalog entry is the best match.
    matched: []const u8,
    /// Several entries tie as the best confident match.
    ambiguous: []const []const u8,
    /// No confident match; carries close but inconclusive entries (never empty).
    unknown: []const []const u8,
    /// Nothing resembles the query; carries the catalog IDs (bounded by
    /// `max_listed_catalog_models`) so the caller can choose one.
    unmatched: []const []const u8,
};

/// Matches a model override against catalog IDs using the same scoring as
/// interactive `/model` selection. Exact (case-insensitive) IDs and unique
/// confident matches resolve; confident ties and weak matches do not.
pub fn matchCatalogModel(
    alloc: Allocator,
    ids: []const []const u8,
    query: []const u8,
) Allocator.Error!ModelCatalogMatch {
    if (ids.len == 0) return .no_catalog;
    for (ids) |id| {
        if (std.ascii.eqlIgnoreCase(id, query)) {
            return .{ .matched = try mem_utils.dupe(alloc, id) };
        }
    }
    // Confident matches contain the query verbatim (case-insensitive). Every
    // model_query.score band that may resolve (prefix, substring, suffix after
    // the provider slash) requires substring membership, while its weaker
    // token and subsequence bands can reach the same numeric scores without
    // it, so a score threshold alone would let scrambled paraphrases resolve.
    var confident_best: i32 = 0;
    var confident_count: usize = 0;
    var confident_id: ?[]const u8 = null;
    var weak_best: i32 = 0;
    for (ids) |id| {
        const score = model_query.score(id, query);
        if (containsIgnoreCase(id, query)) {
            if (confident_id == null or score > confident_best) {
                confident_best = score;
                confident_count = 1;
                confident_id = id;
            } else if (score == confident_best) {
                confident_count += 1;
            }
        } else if (score > weak_best) {
            weak_best = score;
        }
    }
    if (confident_id) |id| {
        if (confident_count == 1) return .{ .matched = try mem_utils.dupe(alloc, id) };
        return .{ .ambiguous = try collectScoredMatches(alloc, ids, query, confident_best, true) };
    }
    if (weak_best == 0) {
        const listed = ids[0..@min(ids.len, max_listed_catalog_models)];
        const out = try alloc.alloc([]const u8, listed.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |item| mem_utils.free(alloc, item);
            mem_utils.free(alloc, out);
        }
        for (listed) |id| {
            out[filled] = try mem_utils.dupe(alloc, id);
            filled += 1;
        }
        return .{ .unmatched = out };
    }
    return .{ .unknown = try collectScoredMatches(alloc, ids, query, weak_best, false) };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return true;
    }
    return false;
}

/// Collects up to `max_model_match_candidates` IDs at the target score,
/// optionally restricted to substring matches. Returned slices are owned by
/// the caller.
fn collectScoredMatches(
    alloc: Allocator,
    ids: []const []const u8,
    query: []const u8,
    target_score: i32,
    require_substring: bool,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |item| mem_utils.free(alloc, item);
        out.deinit(alloc);
    }
    for (ids) |id| {
        if (out.items.len == max_model_match_candidates) break;
        if (require_substring and !containsIgnoreCase(id, query)) continue;
        if (model_query.score(id, query) != target_score) continue;
        try out.append(alloc, try mem_utils.dupe(alloc, id));
    }
    return out.toOwnedSlice(alloc);
}

pub const Action = enum { run, message, wait, cancel, snapshot, snapshots, fork, publish, assets, use, comment, comments, asset_comment, asset_comments, memorial };

pub const default_list_limit: u32 = 50;
pub const max_list_limit: u32 = resource_contract.max_page_items;
pub const max_identifier_bytes: usize = resource_contract.max_identifier_bytes;
pub const max_opaque_identifier_bytes: usize = resource_contract.max_opaque_identifier_bytes;
pub const max_label_bytes: usize = 256;
pub const max_description_bytes: usize = 4096;
pub const max_comment_bytes: usize = 16 * 1024;

pub fn isChildControlAction(action: Action) bool {
    return action == .comment or action == .comments or action == .memorial;
}

pub const SnapshotInput = struct { agent: []const u8, label: ?[]const u8 = null };
pub const SnapshotsInput = struct { agent: ?[]const u8 = null, limit: u32 = default_list_limit, cursor: ?[]const u8 = null };
pub const ForkInput = struct { snapshot: []const u8, agent: []const u8 };
pub const PublishInput = struct { snapshot: []const u8, asset: []const u8, version: []const u8, description: ?[]const u8 = null };
pub const AssetsInput = struct { asset: ?[]const u8 = null, limit: u32 = default_list_limit, cursor: ?[]const u8 = null };
pub const UseInput = struct { asset: []const u8, version: []const u8, agent: []const u8 };
pub const CommentInput = struct { agent: []const u8, message: []const u8, snapshot: ?[]const u8 = null };
pub const CommentsInput = struct { agent: ?[]const u8 = null, after: ?[]const u8 = null, limit: u32 = default_list_limit };
pub const AssetCommentInput = struct { asset: []const u8, version: []const u8, message: []const u8 };
pub const AssetCommentsInput = struct { asset: []const u8, version: []const u8, after: ?[]const u8 = null, limit: u32 = default_list_limit };
pub const MemorialInput = struct { cause: []const u8, bio: []const u8, last_words: []const u8 };
pub const WaitInput = struct {};
pub const CancelInput = struct { agent: []const u8 };

pub const RunInput = struct {
    task: []const u8,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
};
pub const MessageInput = struct {
    agent: []const u8,
    instructions: ?[]const u8 = null,
    message: []const u8,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
};
pub const RequestInput = union(Action) {
    run: RunInput,
    message: MessageInput,
    wait: WaitInput,
    cancel: CancelInput,
    snapshot: SnapshotInput,
    snapshots: SnapshotsInput,
    fork: ForkInput,
    publish: PublishInput,
    assets: AssetsInput,
    use: UseInput,
    comment: CommentInput,
    comments: CommentsInput,
    asset_comment: AssetCommentInput,
    asset_comments: AssetCommentsInput,
    memorial: MemorialInput,
};

/// Creation-time routing overrides carried by a request. Both default to the
/// parent's values; overrides apply only when a child session is created.
pub const Override = struct {
    model: ?[]const u8 = null,
    effort: ?types.ReasoningEffort = null,

    pub fn present(self: Override) bool {
        return self.model != null or self.effort != null;
    }
};

pub const Request = union(Action) {
    run: struct {
        task: []u8,
        model: ?[]u8 = null,
        effort: ?types.ReasoningEffort = null,
    },
    message: struct {
        agent: []u8,
        instructions: ?[]u8 = null,
        message: []u8,
        model: ?[]u8 = null,
        effort: ?types.ReasoningEffort = null,
    },
    wait: WaitInput,
    cancel: CancelInput,
    // These payload types borrow in RequestInput and own their copied strings in Request.
    snapshot: SnapshotInput,
    snapshots: SnapshotsInput,
    fork: ForkInput,
    publish: PublishInput,
    assets: AssetsInput,
    use: UseInput,
    comment: CommentInput,
    comments: CommentsInput,
    asset_comment: AssetCommentInput,
    asset_comments: AssetCommentsInput,
    memorial: MemorialInput,
    pub fn deinit(self: *Request, alloc: Allocator) void {
        switch (self.*) {
            inline else => |value| inline for (std.meta.fields(@TypeOf(value))) |field| {
                const item = @field(value, field.name);
                if (field.type == []u8 or field.type == []const u8) {
                    mem_utils.free(alloc, item);
                } else if (field.type == ?[]u8 or field.type == ?[]const u8) {
                    if (item) |text| mem_utils.free(alloc, text);
                }
            },
        }
        self.* = undefined;
    }

    pub fn action(self: Request) Action {
        return std.meta.activeTag(self);
    }

    pub fn agentName(self: Request) ?[]const u8 {
        return switch (self) {
            inline .message, .cancel, .snapshot, .fork, .use, .comment => |value| value.agent,
            inline .snapshots, .comments => |value| value.agent,
            else => null,
        };
    }

    /// Borrows from the request; the request must outlive the returned value.
    pub fn override(self: Request) Override {
        return switch (self) {
            .run => |value| .{ .model = value.model, .effort = value.effort },
            .message => |value| .{ .model = value.model, .effort = value.effort },
            else => .{},
        };
    }
};

pub const ValidationError = error{
    OutOfMemory,
    InvalidTask,
    InvalidAgent,
    InvalidInstructions,
    InvalidMessage,
    InvalidModel,
    InvalidEffort,
    InvalidSnapshot,
    InvalidAsset,
    InvalidVersion,
    InvalidLabel,
    InvalidDescription,
    InvalidAfter,
    InvalidCursor,
    InvalidLimit,
    InvalidMemorial,
};

pub fn validateRequest(
    alloc: Allocator,
    input: RequestInput,
) ValidationError!Request {
    return switch (input) {
        .run => |value| blk: {
            try validateText(value.task, domain.max_prompt_bytes, error.InvalidTask);
            const effort = try validateOverrideText(value.model, value.effort);
            const task = try mem_utils.dupe(alloc, value.task);
            errdefer mem_utils.free(alloc, task);
            break :blk .{ .run = .{
                .task = task,
                .model = try dupeOptional(alloc, value.model),
                .effort = effort,
            } };
        },
        .message => |value| blk: {
            if (!domain.validAgentName(value.agent)) return error.InvalidAgent;
            if (value.instructions) |instructions| {
                if (instructions.len == 0 or
                    !domain.validInstructions(instructions))
                {
                    return error.InvalidInstructions;
                }
            }
            try validateText(value.message, domain.max_message_bytes, error.InvalidMessage);
            const effort = try validateOverrideText(value.model, value.effort);
            const agent = try mem_utils.dupe(alloc, value.agent);
            errdefer mem_utils.free(alloc, agent);
            const instructions = if (value.instructions) |instructions|
                try mem_utils.dupe(alloc, instructions)
            else
                null;
            errdefer if (instructions) |owned| mem_utils.free(alloc, owned);
            const message = try mem_utils.dupe(alloc, value.message);
            errdefer mem_utils.free(alloc, message);
            break :blk .{ .message = .{
                .agent = agent,
                .instructions = instructions,
                .message = message,
                .model = try dupeOptional(alloc, value.model),
                .effort = effort,
            } };
        },
        inline else => |value, tag| @unionInit(Request, @tagName(tag), try validateControlInput(alloc, value, tag == .fork or tag == .use)),
    };
}

const validIdentifier = resource_contract.validIdentifier;

fn validateResourceString(comptime name: []const u8, value: []const u8, new_agent: bool) ValidationError!void {
    if (comptime std.mem.eql(u8, name, "agent")) {
        if (new_agent) {
            if (!domain.validAgentName(value)) return error.InvalidAgent;
        } else if (!resource_contract.validOpaqueId(value)) return error.InvalidAgent;
    } else if (comptime std.mem.eql(u8, name, "message")) {
        try validateText(value, max_comment_bytes, error.InvalidMessage);
        if (std.mem.trim(u8, value, " \t\r\n").len == 0) return error.InvalidMessage;
    } else if (comptime std.mem.eql(u8, name, "label")) {
        try validateText(value, max_label_bytes, error.InvalidLabel);
        if (std.mem.trim(u8, value, " \t\r\n").len == 0) return error.InvalidLabel;
    } else if (comptime std.mem.eql(u8, name, "description")) {
        try validateText(value, max_description_bytes, error.InvalidDescription);
        if (std.mem.trim(u8, value, " \t\r\n").len == 0) return error.InvalidDescription;
    } else {
        const invalid = comptime if (std.mem.eql(u8, name, "snapshot")) error.InvalidSnapshot else if (std.mem.eql(u8, name, "asset")) error.InvalidAsset else if (std.mem.eql(u8, name, "version")) error.InvalidVersion else if (std.mem.eql(u8, name, "after")) error.InvalidAfter else if (std.mem.eql(u8, name, "cursor")) error.InvalidCursor else @compileError("Unvalidated subagent resource string field: " ++ name);
        const valid = if (comptime std.mem.eql(u8, name, "asset") or std.mem.eql(u8, name, "version")) validIdentifier(value) else resource_contract.validOpaqueId(value);
        if (!valid) return invalid;
    }
}

fn validateControlInput(alloc: Allocator, input: anytype, new_agent: bool) ValidationError!@TypeOf(input) {
    if (@TypeOf(input) == MemorialInput) {
        _ = try memorial.Report.init(input.cause, input.bio, input.last_words);
    } else {
        inline for (std.meta.fields(@TypeOf(input))) |field| {
            const value = @field(input, field.name);
            if (field.type == []const u8) {
                try validateResourceString(field.name, value, new_agent);
            } else if (field.type == ?[]const u8) {
                if (value) |text| try validateResourceString(field.name, text, new_agent);
            } else if (field.type == u32) {
                if (value == 0 or value > max_list_limit) return error.InvalidLimit;
            } else @compileError("Unsupported subagent control field type: " ++ field.name);
        }
    }
    var owned: @TypeOf(input) = input;
    // Reset borrowed strings before copying so partial allocation cleanup owns only copies.
    inline for (std.meta.fields(@TypeOf(input))) |field| {
        if (field.type == []const u8) @field(owned, field.name) = &.{};
        if (field.type == ?[]const u8) @field(owned, field.name) = null;
    }
    errdefer {
        inline for (std.meta.fields(@TypeOf(input))) |field| {
            if (field.type == []const u8) {
                const value = @field(owned, field.name);
                mem_utils.free(alloc, value);
            } else if (field.type == ?[]const u8) {
                if (@field(owned, field.name)) |value| mem_utils.free(alloc, value);
            }
        }
    }
    inline for (std.meta.fields(@TypeOf(input))) |field| {
        if (field.type == []const u8) {
            @field(owned, field.name) = try mem_utils.dupe(alloc, @field(input, field.name));
        } else if (field.type == ?[]const u8) {
            @field(owned, field.name) = try dupeOptional(alloc, @field(input, field.name));
        }
    }
    return owned;
}

/// Validates override text without allocating. Returns the parsed effort.
fn validateOverrideText(
    model: ?[]const u8,
    effort: ?[]const u8,
) ValidationError!?types.ReasoningEffort {
    if (model) |raw| try validateText(raw, domain.max_model_bytes, error.InvalidModel);
    if (effort) |raw| {
        return types.ReasoningEffort.parse(raw) orelse error.InvalidEffort;
    }
    return null;
}

/// Returns an owned copy the caller frees, or null. Never fails on null.
fn dupeOptional(alloc: Allocator, value: ?[]const u8) ValidationError!?[]u8 {
    return if (value) |raw| try mem_utils.dupe(alloc, raw) else null;
}

fn validateText(
    value: []const u8,
    max_bytes: usize,
    invalid: ValidationError,
) ValidationError!void {
    if (value.len == 0 or value.len > max_bytes or
        !std.unicode.utf8ValidateSlice(value) or
        std.mem.findScalar(u8, value, 0) != null)
    {
        return invalid;
    }
}

pub const Kind = enum { one_off, persistent };
pub const Phase = @import("child_state.zig").Phase;
pub const ExecutionState = struct {
    kind: Kind,
    phase: Phase,
    has_started: bool = false,
};

pub const RejectCode = enum {
    child_unavailable,
    child_busy,
    child_not_persistent,
    child_finished,
};

pub const Plan = union(enum) {
    create_one_off,
    create_persistent,
    start_idle_persistent,
    steer_persistent,
    control,
    reject: RejectCode,
};

pub fn plan(request: Request, state: ?ExecutionState) Plan {
    return switch (request) {
        .run => .create_one_off,
        .message => if (state) |child| if (child.phase == .finished or child.phase == .interrupted or
            (child.phase == .idle and child.has_started))
            .{ .reject = .child_finished }
        else switch (child.kind) {
            .one_off => .{ .reject = .child_not_persistent },
            .persistent => switch (child.phase) {
                .idle => .start_idle_persistent,
                .queued, .running, .awaiting_approval => if (request.message.instructions != null)
                    .{ .reject = .child_busy }
                else
                    .steer_persistent,
                .finished, .interrupted => unreachable,
            },
        } else .create_persistent,
        else => .control,
    };
}

pub fn requestFingerprint(request: Request) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("reirin.subagent.request.v1\x00");
    hash.update(@tagName(request.action()));
    hash.update("\x00");
    switch (request) {
        .run => |value| hash.update(value.task),
        .message => |value| {
            hash.update(value.agent);
            hash.update("\x00");
            if (value.instructions) |instructions| {
                hash.update("\x01");
                hash.update(instructions);
            } else {
                hash.update("\x00");
            }
            hash.update("\x00");
            hash.update(value.message);
        },
        inline else => |value| inline for (std.meta.fields(@TypeOf(value))) |field| {
            hash.update(field.name);
            hash.update("\x00");
            const item = @field(value, field.name);
            if (field.type == []const u8) {
                hash.update(item);
            } else if (field.type == ?[]const u8) {
                if (item) |text| {
                    hash.update("\x01");
                    hash.update(text);
                } else hash.update("\x00");
            } else if (field.type == u32) {
                var bytes: [4]u8 = undefined;
                std.mem.writeInt(u32, &bytes, item, .little);
                hash.update(&bytes);
            } else @compileError("Unsupported subagent fingerprint field type: " ++ field.name);
            hash.update("\x00");
        },
    }
    // Overrides extend the identity only when present so that override-less
    // requests keep their pre-override fingerprints in persisted registries.
    // The leading NUL is unambiguous: validated request text never contains
    // NUL, so the override section cannot be confused with task or message
    // content.
    const override = request.override();
    if (override.present()) {
        hash.update("\x00\x01");
        if (override.model) |model| {
            hash.update("\x01");
            hash.update(model);
        } else {
            hash.update("\x00");
        }
        hash.update("\x00");
        if (override.effort) |effort| {
            hash.update("\x01");
            hash.update(effort.label());
        } else {
            hash.update("\x00");
        }
    }
    return hash.finalResult();
}

pub const ResultData = resource_contract.Data;

pub const Result = struct {
    ok: bool,
    pending: bool = false,
    result: ?[]const u8 = null,
    error_code: ?[]const u8 = null,
    delivery: ?types.SteeringDelivery = null,
    child_id: ?[]const u8 = null,
    work_id: ?[]const u8 = null,
    snapshot_id: ?[]const u8 = null,
    asset: ?[]const u8 = null,
    version: ?[]const u8 = null,
    comment_id: ?[]const u8 = null,
    data: ?ResultData = null,
};

pub fn feedbackResult(delivery: types.SteeringDelivery) Result {
    return .{
        .ok = delivery != .not_applied,
        .delivery = delivery,
        .result = switch (delivery) {
            .queued => "Feedback queued for the running child. Its result will arrive automatically.",
            .applied => "Feedback consumed at the child's safe boundary. This is not a task-completion result.",
            .not_applied => "Feedback was not applied before the child stopped.",
        },
        .error_code = if (delivery == .not_applied) "feedback_not_applied" else null,
    };
}

pub fn encodeResultAlloc(alloc: Allocator, result: Result) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try out.writer.print("{{\"ok\":{s},\"result\":", .{
        if (result.ok) "true" else "false",
    });
    try json_comparison.writeOptionalString(&out.writer, result.result);
    try out.writer.writeAll(",\"error_code\":");
    try json_comparison.writeOptionalString(
        &out.writer,
        if (result.error_code) |code| code[0..@min(code.len, max_error_code_bytes)] else null,
    );
    if (result.pending) try out.writer.writeAll(",\"pending\":true");
    if (result.delivery) |delivery| try out.writer.print(",\"delivery\":\"{s}\"", .{@tagName(delivery)});
    inline for (.{ "child_id", "work_id", "snapshot_id", "asset", "version", "comment_id" }) |field| {
        if (@field(result, field)) |value| {
            try out.writer.print(",\"{s}\":", .{field});
            try std.json.Stringify.value(value, .{}, &out.writer);
        }
    }
    if (result.data) |data| {
        try out.writer.writeAll(",\"data\":");
        switch (data) {
            inline else => |page| try std.json.Stringify.value(page, .{}, &out.writer),
        }
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

test "subagent minimal request validation owns one-off and persistent intent" {
    const alloc = std.testing.allocator;
    var run = try validateRequest(alloc, .{ .run = .{ .task = "review this" } });
    defer run.deinit(alloc);
    try std.testing.expectEqual(Action.run, run.action());
    try std.testing.expectEqual(Plan.create_one_off, plan(run, null));

    var message = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .instructions = "Review strictly.",
        .message = "review this",
    } });
    defer message.deinit(alloc);
    try std.testing.expectEqual(Action.message, message.action());
    try std.testing.expectEqual(Plan.create_persistent, plan(message, null));
    try std.testing.expectEqualStrings(
        "Review strictly.",
        message.message.instructions.?,
    );
    try std.testing.expectError(
        error.InvalidInstructions,
        validateRequest(alloc, .{ .message = .{
            .agent = "reviewer",
            .instructions = "",
            .message = "review this",
        } }),
    );
}

test "persistent instruction updates participate in operation identity" {
    const alloc = std.testing.allocator;
    var inherited = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .message = "review this",
    } });
    defer inherited.deinit(alloc);
    var strict = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .instructions = "Review strictly.",
        .message = "review this",
    } });
    defer strict.deinit(alloc);
    var security = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .instructions = "Review security.",
        .message = "review this",
    } });
    defer security.deinit(alloc);
    const inherited_fingerprint = requestFingerprint(inherited);
    const strict_fingerprint = requestFingerprint(strict);
    const security_fingerprint = requestFingerprint(security);
    try std.testing.expect(!std.mem.eql(
        u8,
        &inherited_fingerprint,
        &strict_fingerprint,
    ));
    try std.testing.expect(!std.mem.eql(
        u8,
        &strict_fingerprint,
        &security_fingerprint,
    ));
}

test "subagent creation overrides validate and participate in operation identity" {
    const alloc = std.testing.allocator;
    var plain = try validateRequest(alloc, .{ .run = .{ .task = "review this" } });
    defer plain.deinit(alloc);
    var routed = try validateRequest(alloc, .{ .run = .{
        .task = "review this",
        .model = "gpt-5.6-sol-fast",
        .effort = "medium",
    } });
    defer routed.deinit(alloc);
    try std.testing.expectEqualStrings("gpt-5.6-sol-fast", routed.run.model.?);
    try std.testing.expectEqualStrings("medium", routed.run.effort.?.label());
    try std.testing.expect(plain.override().present() == false);
    try std.testing.expect(routed.override().present());
    const plain_digest = requestFingerprint(plain);
    const routed_digest = requestFingerprint(routed);
    try std.testing.expect(!std.mem.eql(u8, &plain_digest, &routed_digest));

    var rerouted = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .message = "review this",
        .effort = "high",
    } });
    defer rerouted.deinit(alloc);
    try std.testing.expect(rerouted.message.model == null);
    try std.testing.expectEqualStrings("high", rerouted.message.effort.?.label());

    try std.testing.expectError(
        error.InvalidModel,
        validateRequest(alloc, .{ .run = .{ .task = "t", .model = "" } }),
    );
    try std.testing.expectError(
        error.InvalidEffort,
        validateRequest(alloc, .{ .run = .{ .task = "t", .effort = "not an effort!" } }),
    );
}

test "model override catalog matching resolves, rejects, and suggests" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{
        "anthropic/claude-fable-5.1",
        "openai/gpt-5.6-terra",
        "openai/gpt-5.6-terra-fast",
        "openai/gpt-6-astra",
    };

    try std.testing.expectEqual(ModelCatalogMatch.no_catalog, try matchCatalogModel(alloc, &.{}, "terra"));

    const exact = try matchCatalogModel(alloc, &ids, "OpenAI/GPT-6-ASTRA");
    try std.testing.expectEqualStrings("openai/gpt-6-astra", exact.matched);
    alloc.free(exact.matched);

    const unique = try matchCatalogModel(alloc, &ids, "gpt-5.6-terra-fast");
    try std.testing.expectEqualStrings("openai/gpt-5.6-terra-fast", unique.matched);
    alloc.free(unique.matched);

    const ambiguous = try matchCatalogModel(alloc, &ids, "terra");
    try std.testing.expectEqual(@as(usize, 2), ambiguous.ambiguous.len);
    try std.testing.expectEqualStrings("openai/gpt-5.6-terra", ambiguous.ambiguous[0]);
    try std.testing.expectEqualStrings("openai/gpt-5.6-terra-fast", ambiguous.ambiguous[1]);
    for (ambiguous.ambiguous) |item| alloc.free(item);
    alloc.free(ambiguous.ambiguous);

    const unmatched = try matchCatalogModel(alloc, &ids, "skldjf");
    try std.testing.expectEqual(ids.len, unmatched.unmatched.len);
    try std.testing.expectEqualStrings("openai/gpt-6-astra", unmatched.unmatched[3]);
    for (unmatched.unmatched) |item| alloc.free(item);
    alloc.free(unmatched.unmatched);
}

test "model override catalog keeps token and subsequence matches as suggestions" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { ids: []const []const u8, query: []const u8, expected: []const []const u8 }{
        .{ .ids = &.{ "openai/gpt-5.6-terra-fast", "anthropic/claude-fable-5.1" }, .query = "gpt 5.6 terra fast", .expected = &.{"openai/gpt-5.6-terra-fast"} },
        .{ .ids = &.{ "openai/gpt-6-astra", "openai/gpt-5.6-terra" }, .query = "ogpt", .expected = &.{ "openai/gpt-6-astra", "openai/gpt-5.6-terra" } },
    };
    for (cases) |case| {
        const result = try matchCatalogModel(alloc, case.ids, case.query);
        defer {
            for (result.unknown) |item| alloc.free(item);
            alloc.free(result.unknown);
        }
        try std.testing.expectEqual(case.expected.len, result.unknown.len);
        for (case.expected, result.unknown) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    }
}

test "subagent resource validation bounds identifiers comments labels descriptions and pages" {
    const alloc = std.testing.allocator;
    var maximum = try validateRequest(alloc, .{ .publish = .{
        .snapshot = "s" ** max_opaque_identifier_bytes,
        .asset = "a" ** max_identifier_bytes,
        .version = "v" ** max_identifier_bytes,
        .description = "d" ** max_description_bytes,
    } });
    defer maximum.deinit(alloc);
    var comment = try validateRequest(alloc, .{ .comment = .{ .agent = "child", .message = "m" ** max_comment_bytes } });
    defer comment.deinit(alloc);
    var snapshot = try validateRequest(alloc, .{ .snapshot = .{ .agent = "CHILD-ID", .label = "l" ** max_label_bytes } });
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Plan.control, plan(snapshot, null));
    try std.testing.expect(!snapshot.override().present());
    try std.testing.expectEqualStrings("CHILD-ID", snapshot.agentName().?);
    try std.testing.expectError(error.InvalidSnapshot, validateRequest(alloc, .{ .fork = .{ .snapshot = "s" ** (max_opaque_identifier_bytes + 1), .agent = "child" } }));
    try std.testing.expectError(error.InvalidAsset, validateRequest(alloc, .{ .assets = .{ .asset = "a" ** (max_identifier_bytes + 1) } }));
    try std.testing.expectError(error.InvalidVersion, validateRequest(alloc, .{ .use = .{ .asset = "a", .version = "v" ** (max_identifier_bytes + 1), .agent = "child" } }));
    try std.testing.expectError(error.InvalidLabel, validateRequest(alloc, .{ .snapshot = .{ .agent = "child", .label = "l" ** (max_label_bytes + 1) } }));
    try std.testing.expectError(error.InvalidDescription, validateRequest(alloc, .{ .publish = .{ .snapshot = "s", .asset = "a", .version = "v", .description = "d" ** (max_description_bytes + 1) } }));
    try std.testing.expectError(error.InvalidMessage, validateRequest(alloc, .{ .comment = .{ .agent = "child", .message = "m" ** (max_comment_bytes + 1) } }));
    for ([_][]const u8{ "", " \n\t", "x\x00y", "\xff" }) |text| {
        try std.testing.expectError(error.InvalidMessage, validateRequest(alloc, .{ .asset_comment = .{ .asset = "a", .version = "v", .message = text } }));
    }
    try std.testing.expectError(error.InvalidLimit, validateRequest(alloc, .{ .snapshots = .{ .limit = 0 } }));
    try std.testing.expectError(error.InvalidLimit, validateRequest(alloc, .{ .comments = .{ .limit = max_list_limit + 1 } }));
}

test "opaque control identifiers preserve leading punctuation without relaxing asset names" {
    const alloc = std.testing.allocator;
    var snapshot = try validateRequest(alloc, .{ .snapshot = .{ .agent = "_child" } });
    defer snapshot.deinit(alloc);
    var forked = try validateRequest(alloc, .{ .fork = .{ .snapshot = "-snapshot", .agent = "derived" } });
    defer forked.deinit(alloc);
    var comments = try validateRequest(alloc, .{ .comments = .{ .agent = "-child", .after = "_comment" } });
    defer comments.deinit(alloc);
    var snapshots = try validateRequest(alloc, .{ .snapshots = .{ .cursor = "-cursor" } });
    defer snapshots.deinit(alloc);
    try std.testing.expectError(error.InvalidAsset, validateRequest(alloc, .{ .assets = .{ .asset = "_asset" } }));
    try std.testing.expectError(error.InvalidVersion, validateRequest(alloc, .{ .use = .{ .asset = "asset", .version = "-version", .agent = "derived" } }));
}

test "subagent control validation rejects traversal in artifact names and cursors" {
    for ([_][]const u8{ "..", "../sibling", "a/b", "a\\b", "x\x00y", "\xff" }) |invalid| {
        const cases = [_]struct { input: RequestInput, expected: ValidationError }{
            .{ .input = .{ .snapshot = .{ .agent = invalid } }, .expected = error.InvalidAgent },
            .{ .input = .{ .snapshots = .{ .cursor = invalid } }, .expected = error.InvalidCursor },
            .{ .input = .{ .fork = .{ .snapshot = invalid, .agent = "reviewer" } }, .expected = error.InvalidSnapshot },
            .{ .input = .{ .publish = .{ .snapshot = invalid, .asset = "asset", .version = "v1" } }, .expected = error.InvalidSnapshot },
            .{ .input = .{ .publish = .{ .snapshot = "snapshot", .asset = invalid, .version = "v1" } }, .expected = error.InvalidAsset },
            .{ .input = .{ .publish = .{ .snapshot = "snapshot", .asset = "asset", .version = invalid } }, .expected = error.InvalidVersion },
            .{ .input = .{ .assets = .{ .asset = invalid } }, .expected = error.InvalidAsset },
            .{ .input = .{ .assets = .{ .cursor = invalid } }, .expected = error.InvalidCursor },
            .{ .input = .{ .use = .{ .asset = invalid, .version = "v1", .agent = "reviewer" } }, .expected = error.InvalidAsset },
            .{ .input = .{ .use = .{ .asset = "asset", .version = invalid, .agent = "reviewer" } }, .expected = error.InvalidVersion },
            .{ .input = .{ .comment = .{ .agent = "child", .message = "comment", .snapshot = invalid } }, .expected = error.InvalidSnapshot },
            .{ .input = .{ .comments = .{ .after = invalid } }, .expected = error.InvalidAfter },
            .{ .input = .{ .asset_comments = .{ .asset = "asset", .version = "v1", .after = invalid } }, .expected = error.InvalidAfter },
        };
        for (cases) |case| try std.testing.expectError(case.expected, validateRequest(std.testing.allocator, case.input));
    }
}

test "memorial requests validate exact short single-line fields and own their payload" {
    const Check = struct {
        fn run(alloc: Allocator) !void {
            var request = try validateRequest(alloc, .{ .memorial = .{ .cause = "\u{20000}" ** 24, .bio = "\u{20000}" ** 48, .last_words = "\u{20000}" ** 24 } });
            defer request.deinit(alloc);
            try std.testing.expectEqualStrings("\u{20000}" ** 48, request.memorial.bio);
            try std.testing.expectEqual(Action.memorial, request.action());
            try std.testing.expect(isChildControlAction(request.action()));
            try std.testing.expectEqual(Plan.control, plan(request, null));
            try std.testing.expect(request.agentName() == null);
            try std.testing.expect(!request.override().present());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
    const invalid = [_]MemorialInput{
        .{ .cause = "a" ** 25, .bio = "bio", .last_words = "bye" },
        .{ .cause = "cause", .bio = "b" ** 49, .last_words = "bye" },
        .{ .cause = "cause", .bio = "bio", .last_words = "w" ** 25 },
        .{ .cause = "好" ** 25, .bio = "bio", .last_words = "bye" },
        .{ .cause = "\u{20000}" ** 25, .bio = "bio", .last_words = "bye" },
        .{ .cause = "cause", .bio = "\u{20000}" ** 49, .last_words = "bye" },
        .{ .cause = "cause", .bio = "bio", .last_words = "\u{20000}" ** 25 },
        .{ .cause = "cause", .bio = "line\nbreak", .last_words = "bye" },
        .{ .cause = "cause", .bio = "bio", .last_words = "\x1b[31m" },
        .{ .cause = "cause", .bio = "\u{3000}", .last_words = "bye" },
        .{ .cause = "cause", .bio = "bio", .last_words = "\xff" },
    };
    for (invalid) |input| try std.testing.expectError(error.InvalidMemorial, validateRequest(std.testing.allocator, .{ .memorial = input }));
}

test "memorial operation identity includes every authored field" {
    const alloc = std.testing.allocator;
    var original = try validateRequest(alloc, .{ .memorial = .{ .cause = "done", .bio = "reviewed", .last_words = "bye" } });
    defer original.deinit(alloc);
    const original_digest = requestFingerprint(original);
    const variants = [_]MemorialInput{
        .{ .cause = "failed", .bio = "reviewed", .last_words = "bye" },
        .{ .cause = "done", .bio = "implemented", .last_words = "bye" },
        .{ .cause = "done", .bio = "reviewed", .last_words = "farewell" },
    };
    for (variants) |input| {
        var variant = try validateRequest(alloc, .{ .memorial = input });
        defer variant.deinit(alloc);
        const digest = requestFingerprint(variant);
        try std.testing.expect(!std.mem.eql(u8, &original_digest, &digest));
    }
}

test "subagent resource requests own strings and unwind partial allocations" {
    const Check = struct {
        fn run(alloc: Allocator) !void {
            var request = try validateRequest(alloc, .{ .publish = .{ .snapshot = "snapshot-1", .asset = "reviewer", .version = "v1", .description = "Saved context" } });
            defer request.deinit(alloc);
            try std.testing.expectEqualStrings("Saved context", request.publish.description.?);
            var list = try validateRequest(alloc, .{ .snapshots = .{ .agent = "reviewer", .cursor = "snapshot-1" } });
            defer list.deinit(alloc);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "subagent structured results serialize typed pages as JSON objects not quoted JSON" {
    const alloc = std.testing.allocator;
    const encoded = try encodeResultAlloc(alloc, .{
        .ok = true,
        .result = "Comments listed.",
        .child_id = "child-1",
        .snapshot_id = "snapshot-1",
        .asset = "reviewer",
        .version = "v1",
        .comment_id = "comment-1",
        .data = .{ .comments = .{ .items = &.{.{ .comment_id = "comment-1", .sender = "root", .agent = "reviewer", .message = "Untrusted \"comment\"\ntext", .created_at_ms = 123 }}, .next_after = "comment-1" } },
    });
    defer alloc.free(encoded);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("child-1", root.get("child_id").?.string);
    try std.testing.expectEqualStrings("snapshot-1", root.get("snapshot_id").?.string);
    try std.testing.expectEqualStrings("reviewer", root.get("asset").?.string);
    try std.testing.expectEqualStrings("v1", root.get("version").?.string);
    try std.testing.expectEqualStrings("comment-1", root.get("comment_id").?.string);
    const data = root.get("data").?.object;
    try std.testing.expect(data.get("comments") == null);
    try std.testing.expectEqualStrings("comment-1", data.get("next_after").?.string);
    const item = data.get("items").?.array.items[0].object;
    try std.testing.expectEqualStrings("Untrusted \"comment\"\ntext", item.get("message").?.string);
    try std.testing.expectEqual(@as(i64, 123), item.get("created_at_ms").?.integer);
    try std.testing.expect(item.get("snapshot_id").? == .null);
    const minimal = try encodeResultAlloc(alloc, .{ .ok = true, .result = "done" });
    defer alloc.free(minimal);
    try std.testing.expectEqualStrings("{\"ok\":true,\"result\":\"done\",\"error_code\":null}", minimal);
}
