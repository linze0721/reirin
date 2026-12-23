const std = @import("std");
const model_capabilities = @import("../../config/model_capabilities.zig");
const token_estimate = @import("../../shared/token_estimate.zig");
const types = @import("../../shared/types.zig");
const session_runtime = @import("../../session/session.zig");
const stream_provider = @import("../stream_provider.zig");
const model_provider = @import("../../config/model_provider.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;

const compaction_high_water_numerator: usize = 4;
const compaction_ratio_denominator: usize = 5;
// Absolute ceiling on default automatic compaction high-water mark. Small
// windows keep usable * 4 / 5; large windows stop growing here unless an
// explicit automatic_trigger_tokens override is configured.
pub const compaction_high_water_ceiling_tokens: usize = 200_000;
const compaction_target_denominator: usize = 10;
// Absolute ceiling on a text handoff (summary or handoff fields, and the
// oldest-part summary riding a snapcompact archive). Small windows keep
// usable/10; large windows stop growing here. Snapcompact image pages are not
// bound by it: see `accepted_snapcompact_tokens`.
// Measured on a 1.05M-window gpt-6.1-sol snapcompact session (≈880k source
// chars) with a three-fact recall probe: 105k (old usable/10) → 110.8k next
// input, 50k → 56.3k (two runs, first request and 127.0.0.1:3333 recalled),
// 40k → 47.7k and 30k → 36.7k/39.2k lost the gdb host in at least one run,
// 25k/20k/15k lost it in every run. 50k is the lowest reliable value.
const compaction_target_ceiling_tokens: usize = 50_000;
const compaction_recent_denominator: usize = 20;
// Absolute ceiling on verbatim recent turns kept after compaction. Halving it
// to 8k on the same session saved nothing measurable (57.1k/51.7k vs
// 56.3k/56.5k next input) and lost the gdb host in one of two runs, so it
// stays at the earlier 16k.
const compaction_recent_ceiling_tokens: usize = 16_000;
const compaction_min_retained_tool_steps: usize = 2;
const compaction_soft_ceiling_denominator: usize = 4;
const compaction_source_reduction_denominator: usize = 8;

pub const CompactionTrigger = enum {
    automatic,
    manual,
};

pub const CompactionDecision = enum {
    no_op,
    compact,
};

pub const CompactionPlanInput = struct {
    trigger: CompactionTrigger,
    automatic_enabled: bool = true,
    automatic_trigger_tokens: ?usize = null,
    capabilities: model_capabilities.Capabilities,
    request_tokens: usize,
    source_tokens: usize,
    protected_tokens: usize = 0,
    newest_exchange_tokens: usize = 0,
};

pub const CompactionPlan = struct {
    decision: CompactionDecision,
    usable_input_tokens: ?usize,
    high_water_tokens: ?usize,
    session_target_tokens: ?usize,
    /// Text handoff budget: the session target, bounded by request room.
    accepted_handoff_tokens: ?usize,
    /// Snapcompact archive budget: all request room beside protected context.
    /// Pages are bounded by image limits and this ceiling, never the text
    /// handoff target, so history stays images until those limits bind.
    accepted_snapcompact_tokens: ?usize,
};

pub fn planCompaction(input: CompactionPlanInput) CompactionPlan {
    const usable = usableInputTokens(input.capabilities);
    const high_water: ?usize = if (input.automatic_trigger_tokens) |trigger|
        if (usable) |tokens| @min(trigger, tokens) else trigger
    else if (usable) |tokens|
        @min(
            @as(usize, @intCast(@as(u64, tokens) * compaction_high_water_numerator / compaction_ratio_denominator)),
            compaction_high_water_ceiling_tokens,
        )
    else
        null;
    const session_target: ?usize = if (usable) |tokens|
        @min(tokens / compaction_target_denominator, compaction_target_ceiling_tokens)
    else
        null;
    const should_compact = input.source_tokens > 0 and switch (input.trigger) {
        .manual => true,
        .automatic => input.automatic_enabled and if (high_water) |tokens| input.request_tokens >= tokens else false,
    };
    if (!should_compact) return .{
        .decision = .no_op,
        .usable_input_tokens = usable,
        .high_water_tokens = high_water,
        .session_target_tokens = session_target,
        .accepted_handoff_tokens = null,
        .accepted_snapcompact_tokens = null,
    };

    const source_target = @max(
        @as(usize, 1),
        (input.source_tokens +| (compaction_source_reduction_denominator - 1)) /
            compaction_source_reduction_denominator,
    );
    const total_target = if (session_target) |target|
        @max(@as(usize, 1), target)
    else
        source_target;
    const soft_ceiling = if (usable) |tokens| tokens / compaction_soft_ceiling_denominator else total_target *| 2;
    const oversized_exchange = if (usable) |tokens|
        input.newest_exchange_tokens > tokens / compaction_recent_denominator and input.protected_tokens > soft_ceiling
    else
        false;
    const request_ceiling = if (oversized_exchange) usable.? else soft_ceiling;
    if (input.protected_tokens >= request_ceiling) return .{
        .decision = .no_op,
        .usable_input_tokens = usable,
        .high_water_tokens = high_water,
        .session_target_tokens = session_target,
        .accepted_handoff_tokens = null,
        .accepted_snapcompact_tokens = null,
    };
    const accepted = @min(total_target, request_ceiling - input.protected_tokens);
    return .{
        .decision = .compact,
        .usable_input_tokens = usable,
        .high_water_tokens = high_water,
        .session_target_tokens = session_target,
        .accepted_handoff_tokens = accepted,
        .accepted_snapcompact_tokens = request_ceiling - input.protected_tokens,
    };
}

pub fn recentContextTarget(capabilities: model_capabilities.Capabilities, source_tokens: usize) usize {
    return @min(
        (usableInputTokens(capabilities) orelse source_tokens) / compaction_recent_denominator,
        compaction_recent_ceiling_tokens,
    );
}

pub const RetainedContext = struct {
    cut: types.ContextHistoryCut,
    newest_exchange_tokens: usize,
    estimated_tokens: usize,
};

/// Selects complete execution steps. Payloads are measured, never shortened.
pub fn selectRecentContext(history: []const HistoryTurn, target: usize, input_capacity: ?usize, options: struct {
    provider: ?model_provider.ProviderSelection = null,
    reject_oversized_tool_step: bool = false,
}) RetainedContext {
    var raw_count = session_runtime.rawHistoryTurnCount(history);
    var selected = types.ContextHistoryCut{ .turns = raw_count };
    var total: usize = 0;
    var newest: usize = 0;
    var selected_any = false;
    var selected_tool_steps: usize = 0;
    // Allow up to `compaction_min_retained_tool_steps` recent tool steps to
    // ride past the nominal recent-context target (bounded cleanly by
    // `usable / 4`, the high-water quarter ceiling, and `target * 4` so
    // `refine_budget` halving always converges). Prevents cold-start `tail=0`
    // compactions when a single reasoning-heavy tool step exceeds 16K tokens.
    const min_tool_step_budget: usize = if (input_capacity) |capacity|
        @max(target, @min(capacity / compaction_soft_ceiling_denominator, @min(compaction_high_water_ceiling_tokens / compaction_soft_ceiling_denominator, target *| 4)))
    else
        target;
    var index = history.len;
    history_scan: while (index > 0) {
        index -= 1;
        const turn = history[index];
        if (turn == .compacted_summary) continue;
        raw_count -= 1;
        const user = switch (turn) {
            .assistant => |entry| entry.user.text,
            .interrupted => |entry| entry.user.text,
            .compacted_summary => unreachable,
        };
        const reply = switch (turn) {
            .assistant => |entry| entry.assistant,
            .interrupted => |entry| entry.assistant orelse "",
            .compacted_summary => unreachable,
        };
        const execution = switch (turn) {
            .assistant => |entry| entry.execution,
            .interrupted => |entry| entry.execution,
            .compacted_summary => unreachable,
        };
        const replay = switch (turn) {
            .assistant => |entry| entry.provider_replay,
            .interrupted => null,
            .compacted_summary => unreachable,
        };
        var base = textTokens(user) +| textTokens(reply) +| replay_tokens(replay, options.provider) +| 8;
        var steering_index = execution.steering.len;
        var step_index = execution.tool_steps.len;
        if (step_index == 0) {
            for (execution.steering) |entry| {
                base +|= textTokens(entry.text);
                if (entry.assistant_prefix) |prefix| base +|= textTokens(prefix);
            }
            if (input_capacity) |capacity| {
                if (!selected_any and base >= capacity) break :history_scan;
            }
            if (selected_any and (raw_count == 0 or total +| base > target)) break;
            total +|= base;
            selected = .{ .turns = raw_count };
            if (!selected_any) newest = total;
            selected_any = true;
            continue;
        }
        while (step_index > 0) {
            step_index -= 1;
            var cost = base +| executionStepTokens(execution.tool_steps[step_index], options.provider);
            var next_steering = steering_index;
            while (next_steering > 0 and execution.steering[next_steering - 1].after_tool_step_count >= step_index) {
                next_steering -= 1;
                cost +|= textTokens(execution.steering[next_steering].text);
                if (execution.steering[next_steering].assistant_prefix) |prefix| cost +|= textTokens(prefix);
            }
            const step_budget = if (selected_tool_steps < compaction_min_retained_tool_steps) min_tool_step_budget else target;
            if (!selected_any and options.reject_oversized_tool_step and cost > step_budget) break :history_scan;
            if (input_capacity) |capacity| {
                if (!selected_any and cost >= capacity) break :history_scan;
            }
            if (selected_any and ((raw_count == 0 and step_index == 0) or total +| cost > step_budget)) return .{
                .cut = selected,
                .newest_exchange_tokens = newest,
                .estimated_tokens = total,
            };
            total +|= cost;
            selected = .{ .turns = raw_count, .tool_steps = step_index, .steering = next_steering };
            if (!selected_any) newest = total;
            selected_any = true;
            selected_tool_steps += 1;
            steering_index = next_steering;
            base = 0;
        }
    }
    return .{ .cut = selected, .newest_exchange_tokens = newest, .estimated_tokens = total };
}

fn textTokens(text: []const u8) usize {
    var estimator = token_estimate.StreamingEstimator{};
    estimator.consume(text);
    return @intCast(@min(estimator.estimate(), std.math.maxInt(usize)));
}

fn replay_tokens(replay: ?types.ProviderReplay, provider: ?model_provider.ProviderSelection) usize {
    const value = replay orelse return 0;
    if (provider) |selection| if (!value.matches(selection)) return 0;
    return textTokens(value.parts_json);
}

fn executionStepTokens(step: types.ToolExecutionStep, provider: ?model_provider.ProviderSelection) usize {
    var total: usize = 8 +| replay_tokens(step.provider_replay, provider);
    if (step.assistant) |text| total +|= textTokens(text);
    for (step.tool_calls) |call| {
        total +|= textTokens(call.id) +| textTokens(call.name) +| textTokens(call.arguments_json) +| 8;
    }
    for (step.tool_results) |result| {
        total +|= textTokens(result.tool_call_id) +| textTokens(result.tool_name) +| textTokens(result.output) +| 8;
    }
    return total;
}

pub const CompactionHandoffError = error{
    EmptyCompactionHandoff,
    InvalidCompactionHandoff,
    CompactionHandoffTooLarge,
};

pub fn validateCompactionHandoff(
    text: []const u8,
    accepted_tokens: usize,
) CompactionHandoffError!void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidCompactionHandoff;
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
        return error.EmptyCompactionHandoff;
    }
    var estimator = token_estimate.StreamingEstimator{};
    estimator.consume(text);
    if (estimator.estimate() > accepted_tokens) {
        return error.CompactionHandoffTooLarge;
    }
}

pub const RequestCost = struct {
    serialized_bytes: usize,
    /// Uncalibrated serialization estimate; non-image usage may replace it.
    text_tokens: usize,
    /// Null means no image parts. Otherwise visual cost needs applicable usage.
    image_identity: ?[32]u8 = null,
    estimated_input_tokens: usize,
};

pub const RequestTokenCalibration = struct {
    request: RequestCost,
    exact_input_tokens: usize,

    pub fn applies(self: RequestTokenCalibration, cost: RequestCost) bool {
        return self.request.serialized_bytes != 0 and self.exact_input_tokens != 0 and
            std.meta.eql(cost.image_identity, self.request.image_identity);
    }
};

const ImagePartData = struct {
    type: []const u8 = "",
    data: ?[]const u8 = null,
};

/// Responses writes `image_url` as a data-URL string; Chat Completions wraps
/// it as `{"url":…,"detail":…}`.
const ImageUrl = struct {
    url: []const u8 = "",
    detail: ?[]const u8 = null,

    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!ImageUrl {
        if (try source.peekNextTokenType() == .string) {
            return .{ .url = try std.json.innerParse([]const u8, alloc, source, options) };
        }
        const Wrapped = struct { url: []const u8 = "", detail: ?[]const u8 = null };
        const wrapped = try std.json.innerParse(Wrapped, alloc, source, options);
        return .{ .url = wrapped.url, .detail = wrapped.detail };
    }
};

/// Anthropic `image` block source.
const ImageSource = struct {
    type: []const u8 = "",
    media_type: ?[]const u8 = null,
    data: ?[]const u8 = null,
};

const ImagePart = struct {
    type: []const u8 = "",
    mediaType: ?[]const u8 = null,
    detail: ?[]const u8 = null,
    data: ?ImagePartData = null,
    image_url: ?ImageUrl = null,
    source: ?ImageSource = null,
    /// Anthropic `tool_result` blocks nest their own content parts.
    content: MessageContent = .{},
};

// Object-valued tool outputs may contain arbitrary JSON. Extract only the
// string fields needed for a native screenshot without constraining the rest.
const ObjectImagePart = struct {
    type: ObjectString = .{},
    image_url: ObjectString = .{},
};

const ObjectString = struct {
    value: ?[]const u8 = null,

    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!ObjectString {
        if (try source.peekNextTokenType() == .string) {
            return .{ .value = try std.json.innerParse([]const u8, alloc, source, options) };
        }
        try source.skipValue();
        return .{};
    }
};

const MessageContent = struct {
    parts: []const ImagePart = &.{},
    object: ?ObjectImagePart = null,

    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!MessageContent {
        if (try source.peekNextTokenType() == .array_begin) {
            return .{ .parts = try std.json.innerParse([]const ImagePart, alloc, source, options) };
        }
        if (try source.peekNextTokenType() == .object_begin) {
            var object_options = options;
            object_options.duplicate_field_behavior = .use_last;
            return .{ .object = try std.json.innerParse(ObjectImagePart, alloc, source, object_options) };
        }
        try source.skipValue();
        return .{};
    }
};

const CostMessage = struct {
    role: []const u8 = "",
    type: []const u8 = "",
    content: MessageContent = .{},
    output: MessageContent = .{},
};

/// `prompt`: legacy AI SDK envelope; `input`: OpenAI Responses; `messages`:
/// Chat Completions and Anthropic Messages.
const CostRequest = struct {
    prompt: ?[]const CostMessage = null,
    input: ?[]const CostMessage = null,
    messages: ?[]const CostMessage = null,
};

const Envelope = enum { prompt, input, messages };

/// Splits a body into text runs and image payloads. Payloads are borrowed
/// slices of `body`, so their offsets place them in serialization order.
const ImageScan = struct {
    body: []const u8,
    envelope: Envelope,
    estimator: token_estimate.StreamingEstimator = .{},
    identity: std.crypto.hash.sha2.Sha256 = .init(.{}),
    cursor: usize = 0,
    found_image: bool = false,

    fn scan(self: *ImageScan, parts: []const ImagePart) MeasurementError!void {
        for (parts) |part| {
            if (self.envelope == .messages and std.mem.eql(u8, part.type, "tool_result")) {
                try self.scan(part.content.parts);
                continue;
            }
            const image = try self.payload(part) orelse continue;
            const address = @intFromPtr(image.bytes.ptr);
            if (address < @intFromPtr(self.body.ptr)) return error.InvalidRequestMeasurement;
            const offset = address - @intFromPtr(self.body.ptr);
            if (offset < self.cursor or offset > self.body.len or image.bytes.len > self.body.len - offset) return error.InvalidRequestMeasurement;
            self.estimator.consume(self.body[self.cursor..offset]);
            self.cursor = offset + image.bytes.len;
            for ([_][]const u8{ part.type, image.media_type, image.detail, image.bytes }) |value| {
                self.identity.update(std.mem.asBytes(&value.len));
                self.identity.update(value);
            }
            self.found_image = true;
        }
    }

    const Payload = struct { bytes: []const u8, media_type: []const u8 = "", detail: []const u8 = "" };

    fn payload(self: *const ImageScan, part: ImagePart) MeasurementError!?Payload {
        switch (self.envelope) {
            .input => if (std.mem.eql(u8, part.type, "input_image") or std.mem.eql(u8, part.type, "computer_screenshot")) {
                const url = part.image_url orelse return error.InvalidRequestMeasurement;
                return .{ .bytes = url.url, .detail = part.detail orelse "" };
            },
            .prompt => if (std.mem.eql(u8, part.type, "file") and
                std.mem.startsWith(u8, part.mediaType orelse "", "image/"))
            {
                const data = part.data orelse return error.InvalidRequestMeasurement;
                if (!std.mem.eql(u8, data.type, "data")) return error.InvalidRequestMeasurement;
                return .{
                    .bytes = data.data orelse return error.InvalidRequestMeasurement,
                    .media_type = part.mediaType.?,
                    .detail = part.detail orelse "",
                };
            },
            .messages => if (std.mem.eql(u8, part.type, "image_url")) {
                const url = part.image_url orelse return error.InvalidRequestMeasurement;
                return .{ .bytes = url.url, .detail = url.detail orelse "" };
            } else if (std.mem.eql(u8, part.type, "image")) {
                const source = part.source orelse return error.InvalidRequestMeasurement;
                if (!std.mem.eql(u8, source.type, "base64")) return null;
                return .{
                    .bytes = source.data orelse return error.InvalidRequestMeasurement,
                    .media_type = source.media_type orelse "",
                };
            },
        }
        return null;
    }
};

pub const MeasurementError = error{ OutOfMemory, InvalidRequestMeasurement };

/// Borrows the prepared body and request; releases parsing scratch before returning.
/// Image payloads are transport bytes, not text. Their initial token cost is unknown.
pub fn measureProviderRequest(alloc: Allocator, body: []const u8, request: stream_provider.RequestData) MeasurementError!RequestCost {
    const has_images = image_input: {
        if (request.verified_images) |images| if (images.len != 0) break :image_input true;
        for (request.messages) |message| {
            if (message.images.len != 0) break :image_input true;
            // Retained tool images serialize as follow-up user-message file
            // parts, so they never appear in message.images. Count them as
            // image input or their base64 payloads are priced as text.
            if (message.tool_result_memory) |memory| if (memory.tool_images.len != 0) break :image_input true;
        }
        break :image_input false;
    };
    if (!has_images) {
        const tokens = textTokens(body);
        return .{ .serialized_bytes = body.len, .text_tokens = tokens, .estimated_input_tokens = tokens };
    }

    // Typed parsing borrows unescaped payload strings. Value parsing copies them.
    const parsed = std.json.parseFromSlice(CostRequest, alloc, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_if_needed,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidRequestMeasurement,
    };
    defer parsed.deinit();
    const envelopes = [_]?[]const CostMessage{ parsed.value.prompt, parsed.value.input, parsed.value.messages };
    var envelope: ?Envelope = null;
    for (envelopes, 0..) |candidate, index| if (candidate != null) {
        if (envelope != null) return error.InvalidRequestMeasurement;
        envelope = @enumFromInt(index);
    };
    const selected = envelope orelse {
        // Unrecognized envelope: degrade to the conservative text estimate
        // rather than fail the request over a shape this measurer does not know.
        const tokens = textTokens(body);
        return .{ .serialized_bytes = body.len, .text_tokens = tokens, .estimated_input_tokens = tokens };
    };
    var image_scan = ImageScan{ .body = body, .envelope = selected };
    for (envelopes[@intFromEnum(selected)].?) |message| {
        // Images ride in user content (Anthropic nests tool-result images in
        // user `tool_result` blocks; Chat Completions moves them to a follow-up
        // user message). Responses writes ordinary tool images as input_image
        // arrays and native computer screenshots as a single output object.
        if (std.mem.eql(u8, message.role, "user")) {
            try image_scan.scan(message.content.parts);
        } else if (selected == .input and std.mem.eql(u8, message.type, "function_call_output")) {
            try image_scan.scan(message.output.parts);
        } else if (selected == .input and std.mem.eql(u8, message.type, "computer_call_output")) {
            const output = message.output.object orelse continue;
            if (!std.mem.eql(u8, output.type.value orelse "", "computer_screenshot")) continue;
            try image_scan.scan(&.{.{
                .type = "computer_screenshot",
                .image_url = if (output.image_url.value) |url| ImageUrl{ .url = url } else null,
            }});
        }
    }
    image_scan.estimator.consume(body[image_scan.cursor..]);
    const tokens: usize = @intCast(@min(image_scan.estimator.estimate(), std.math.maxInt(usize)));
    return .{
        .serialized_bytes = body.len,
        .text_tokens = tokens,
        .image_identity = if (image_scan.found_image) image_scan.identity.finalResult() else null,
        .estimated_input_tokens = tokens,
    };
}

pub fn calibrateProviderRequest(
    cost: RequestCost,
    calibration: RequestTokenCalibration,
) RequestCost {
    if (!calibration.applies(cost)) return cost;
    const calibrated_tokens = if (cost.image_identity != null)
        if (cost.text_tokens >= calibration.request.text_tokens)
            calibration.exact_input_tokens +| (cost.text_tokens - calibration.request.text_tokens)
        else
            calibration.exact_input_tokens -| (calibration.request.text_tokens - cost.text_tokens)
    else
        multiplyDivideCeilSaturating(cost.serialized_bytes, calibration.exact_input_tokens, calibration.request.serialized_bytes);
    var result = cost;
    result.estimated_input_tokens = if (cost.image_identity != null)
        @max(cost.text_tokens, calibrated_tokens)
    else
        @max(1, calibrated_tokens);
    return result;
}

fn multiplyDivideCeilSaturating(
    value: usize,
    numerator: usize,
    denominator: usize,
) usize {
    const whole = std.math.mul(
        usize,
        value / denominator,
        numerator,
    ) catch return std.math.maxInt(usize);
    const remainder_product = std.math.mul(
        usize,
        value % denominator,
        numerator,
    ) catch return std.math.maxInt(usize);
    const partial = remainder_product / denominator +
        @intFromBool(remainder_product % denominator != 0);
    return std.math.add(usize, whole, partial) catch std.math.maxInt(usize);
}

pub fn estimateCompactionSourceTokens(messages: []const ChatMessage) usize {
    var estimator = token_estimate.StreamingEstimator{};
    for (messages) |message| {
        estimator.consume(@tagName(message.role));
        if (message.content) |content| estimator.consume(content);
        if (message.tool_call_id) |id| estimator.consume(id);
        if (message.tool_name) |name| estimator.consume(name);
        for (message.tool_calls) |call| {
            estimator.consume(call.id);
            estimator.consume(call.name);
            estimator.consume(call.arguments_json);
        }
    }
    return @intCast(@min(estimator.estimate(), std.math.maxInt(usize)));
}

pub fn usableInputTokens(
    capabilities: model_capabilities.Capabilities,
) ?usize {
    const context_window = capabilities.context_window orelse return null;
    const context_tokens: usize = @intCast(context_window);
    if (capabilities.max_output_tokens) |output| {
        const output_tokens: usize = @intCast(output);
        if (output_tokens < context_tokens) return context_tokens - output_tokens;
    }
    return context_tokens;
}

pub const ProviderPrompt = struct {
    instructions: std.ArrayList(ChatMessage),
    messages: std.ArrayList(ChatMessage),

    pub fn deinit(self: *ProviderPrompt, alloc: Allocator) void {
        self.instructions.deinit(alloc);
        self.messages.deinit(alloc);
        self.* = undefined;
    }
};

pub fn buildProviderPrompt(
    alloc: Allocator,
    stable_prefix: []const ChatMessage,
    ephemeral_overlay: []const ChatMessage,
    durable_history: []const ChatMessage,
    current_user_message: ChatMessage,
    within_turn_suffix: []const ChatMessage,
) !ProviderPrompt {
    var instructions: std.ArrayList(ChatMessage) = try .initCapacity(alloc, stable_prefix.len + ephemeral_overlay.len);
    errdefer instructions.deinit(alloc);
    var messages: std.ArrayList(ChatMessage) = try .initCapacity(alloc, durable_history.len + 1 + within_turn_suffix.len);
    errdefer messages.deinit(alloc);

    instructions.appendSliceAssumeCapacity(stable_prefix);
    instructions.appendSliceAssumeCapacity(ephemeral_overlay);
    messages.appendSliceAssumeCapacity(durable_history);
    messages.appendAssumeCapacity(current_user_message);
    messages.appendSliceAssumeCapacity(within_turn_suffix);
    return .{
        .instructions = instructions,
        .messages = messages,
    };
}

/// Caller owns the host boundary description. Turn counts survive wire projection.
pub fn describe_compaction_boundary(alloc: Allocator, cut: types.ContextHistoryCut, retained_turns: usize) ![]u8 {
    if (cut.tool_steps == 0 and cut.steering == 0) {
        return std.fmt.allocPrint(
            alloc,
            "Summarize everything before the last {d} original user turns. Those {d} turns are kept verbatim after compaction and must not be summarized. " ++
                "A turn starts at an original user request; host notices, tool results, and code observations do not start turns. Include the previous handoff as older source.",
            .{ retained_turns, retained_turns },
        );
    }
    return std.fmt.allocPrint(
        alloc,
        "Summarize everything before the last {d} original user turns, plus only the first {d} completed tool steps and {d} steering messages of {s}. " ++
            "The original user request and everything after those completed steps and steering messages stay verbatim. Do not summarize that retained material. " ++
            "A turn starts at an original user request; host notices, tool results, and code observations do not start turns. Include the previous handoff as older source.",
        .{ retained_turns, cut.tool_steps, cut.steering, if (retained_turns == 1) "the current request" else "the oldest of those retained turns" },
    );
}

test "buildProviderPrompt keeps compacted session context out of instructions" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var calls = [_]types.ToolCall{.{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/portable.zig\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("portable contents"),
        .output_bytes = 17,
        .stored_output_bytes = 17,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Reading the file."),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    var files = [_]types.FileEvidence{.{
        .path = @constCast("src/portable.zig"),
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .action = .read,
        .status = .success,
        .model_view_covers_full_file = true,
    }};
    const history = [_]HistoryTurn{
        .{ .compacted_summary = .{
            .summary = @constCast("LEADING_SUMMARY_ONLY"),
            .removed_turn_count = 2,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("inspect portable history") },
            .assistant = @constCast("inspection complete"),
            .execution = .{ .tool_steps = steps[0..], .files = files[0..] },
        } },
        .{ .compacted_summary = .{
            .summary = @constCast("LATE_SUMMARY_ONLY"),
            .removed_turn_count = 1,
            .compaction_count = 2,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("run portable server") },
            .assistant = @constCast("server history is inert"),
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("stop portable work") },
            .assistant = @constCast("partial portable work"),
        } },
    };

    var projected_history: std.ArrayList(ChatMessage) = .empty;
    defer projected_history.deinit(arena);
    try session_runtime.appendHistoryChatMessages(arena, &projected_history, &history);

    const stable_prefix = [_]ChatMessage{
        .{ .role = .system, .content = "stable system prompt" },
        .{ .role = .system, .content = "stable project context" },
    };
    const overlay = [_]ChatMessage{.{ .role = .system, .content = "ephemeral overlay" }};
    const current = ChatMessage{ .role = .user, .content = "current portable prompt" };
    const suffix = [_]ChatMessage{.{ .role = .assistant, .content = "within-turn suffix" }};
    var prompt = try buildProviderPrompt(
        arena,
        &stable_prefix,
        &overlay,
        projected_history.items,
        current,
        &suffix,
    );
    defer prompt.deinit(arena);

    var leading_summary_count: usize = 0;
    var late_summary_count: usize = 0;
    var file_evidence_count: usize = 0;
    var interruption_count: usize = 0;
    for (prompt.instructions.items) |entry| try std.testing.expectEqual(types.ChatRole.system, entry.role);
    for (prompt.messages.items) |entry| {
        try std.testing.expect(entry.role != .system);
        const content = entry.content orelse continue;
        if (std.mem.find(u8, content, "LEADING_SUMMARY_ONLY") != null) {
            try std.testing.expectEqual(types.ChatRole.user, entry.role);
            leading_summary_count += 1;
        }
        if (std.mem.find(u8, content, "LATE_SUMMARY_ONLY") != null) {
            try std.testing.expectEqual(types.ChatRole.user, entry.role);
            late_summary_count += 1;
        }
        if (std.mem.find(u8, content, "src/portable.zig") != null and
            std.mem.find(u8, content, "Session file evidence") != null)
        {
            try std.testing.expectEqual(types.ChatRole.user, entry.role);
            file_evidence_count += 1;
        }
        if (std.mem.find(u8, content, "<turn_aborted>") != null) {
            try std.testing.expectEqual(types.ChatRole.user, entry.role);
            interruption_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), leading_summary_count);
    try std.testing.expectEqual(@as(usize, 1), late_summary_count);
    try std.testing.expectEqual(@as(usize, 1), file_evidence_count);
    try std.testing.expectEqual(@as(usize, 1), interruption_count);
    try std.testing.expectEqualStrings("current portable prompt", prompt.messages.items[prompt.messages.items.len - 2].content.?);
    try std.testing.expectEqualStrings("within-turn suffix", prompt.messages.items[prompt.messages.items.len - 1].content.?);
}

test "provider request image accounting excludes encoded payload length" {
    const Case = struct { prefix: []const u8, suffix: []const u8 };
    const cases = [_]Case{
        .{ .prefix = "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,", .suffix = "\"}]}]}" },
        .{ .prefix = "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"", .suffix = "\"}}]}]}" },
    };
    inline for (cases) |case| {
        const small = try measureProviderRequest(std.testing.allocator, case.prefix ++ "AAAA" ++ case.suffix, measurement_test_request(true));
        const large = try measureProviderRequest(std.testing.allocator, case.prefix ++ ("AAAA" ** 1000) ++ case.suffix, measurement_test_request(true));
        try std.testing.expect(large.serialized_bytes > small.serialized_bytes);
        try std.testing.expectEqual(small.text_tokens, large.text_tokens);
        try std.testing.expectEqual(small.estimated_input_tokens, large.estimated_input_tokens);
        try std.testing.expect(small.image_identity != null);
        try std.testing.expect(!std.meta.eql(small.image_identity, large.image_identity));
    }
}

test "retained context budgets provider replay on completed exchanges" {
    const replay = types.ProviderReplay{ .source = .{ .provider = model_provider.ProviderId.named("local"), .model = "fixture/model" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"" ++ ("r" ** 80_000) ++ "\"}}}]" };
    var steps = [_]types.ToolExecutionStep{
        .{ .assistant = @constCast("one"), .provider_replay = replay },
        .{ .assistant = @constCast("two"), .provider_replay = replay },
        .{ .assistant = @constCast("three"), .provider_replay = replay },
    };
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("continue") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = &steps },
    } }};
    const selected = selectRecentContext(&history, 5_990, 119_808, .{});
    try std.testing.expectEqual(@as(usize, 2), selected.cut.tool_steps);
    try std.testing.expect(selected.newest_exchange_tokens >= 20_000);
    const changed_model = selectRecentContext(&history, 5_990, 119_808, .{ .provider = .{ .provider = model_provider.ProviderId.named("local"), .model = "fixture/other" } });
    try std.testing.expectEqual(@as(usize, 1), changed_model.cut.tool_steps);
    try std.testing.expect(changed_model.newest_exchange_tokens < 100);
}

test "retained context budgets replay on standalone assistant replies" {
    const turn = types.AssistantHistoryTurn{
        .user = .{ .text = @constCast("continue") },
        .assistant = @constCast("small reply"),
        .provider_replay = .{ .source = .{ .provider = model_provider.ProviderId.named("local"), .model = "fixture/model" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"" ++ ("r" ** 80_000) ++ "\"}}}]" },
    };
    const history = [_]HistoryTurn{ .{ .assistant = turn }, .{ .assistant = turn }, .{ .assistant = turn } };
    const selected = selectRecentContext(&history, 5_990, 119_808, .{});
    try std.testing.expectEqual(@as(usize, 2), selected.cut.turns);
    try std.testing.expect(selected.newest_exchange_tokens >= 20_000);
}

fn measurement_test_request(with_images: bool) stream_provider.RequestData {
    return .{
        .model = "fixture/model",
        .messages = if (with_images) &.{.{
            .role = .user,
            .images = &.{.{ .path = @constCast("fixture.png"), .media_type = @constCast("image/png") }},
        }} else &.{},
        .tool_choice = .none,
        .provider_options = .{},
    };
}

test "provider request image accounting preserves text and tool payloads" {
    const body =
        \\{"input":[{"role":"user","content":[{"type":"input_text","text":"data:image/png;base64,AAAA"},{"image_url":"data:image/png;base64,BBBB","type":"input_image"}]},{"type":"function_call","arguments":"{\"image_url\":\"AAAA\"}"},{"type":"function_call_output","output":"data:image/png;base64,AAAA"}]}
    ;
    const measured = try measureProviderRequest(std.testing.allocator, body, measurement_test_request(true));
    const without_image_payload =
        \\{"input":[{"role":"user","content":[{"type":"input_text","text":"data:image/png;base64,AAAA"},{"image_url":"","type":"input_image"}]},{"type":"function_call","arguments":"{\"image_url\":\"AAAA\"}"},{"type":"function_call_output","output":"data:image/png;base64,AAAA"}]}
    ;
    try std.testing.expectEqual(textTokens(without_image_payload), measured.text_tokens);

    const file_text = "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"text/plain\",\"data\":{\"type\":\"data\",\"data\":\"AAAA\"}}]}]}";
    const non_image = try measureProviderRequest(std.testing.allocator, file_text, measurement_test_request(true));
    try std.testing.expectEqual(textTokens(file_text), non_image.text_tokens);
    try std.testing.expectEqual(@as(?[32]u8, null), non_image.image_identity);
}

test "provider request measurement prices retained tool images as image input" {
    const body =
        \\{"prompt":[{"role":"tool","content":[{"type":"tool-result","toolCallId":"call_1","output":{"type":"content","value":[{"type":"text","text":"capture"}]}}]},{"role":"user","content":[{"type":"text","text":"Attached image(s) from the tool result."},{"type":"file","mediaType":"image/png","data":{"type":"data","data":"AAAABBBBCCCCDDDD"}}]}]}
    ;
    var request = measurement_test_request(false);
    request.messages = &.{.{
        .role = .tool,
        .content = "capture",
        .tool_result_memory = .{
            .tool_images = &.{.{ .data = @constCast("AAAABBBBCCCCDDDD"), .mime_type = @constCast("image/png") }},
        },
    }};
    const measured = try measureProviderRequest(std.testing.allocator, body, request);
    try std.testing.expect(measured.image_identity != null);
    const without_image_payload =
        \\{"prompt":[{"role":"tool","content":[{"type":"tool-result","toolCallId":"call_1","output":{"type":"content","value":[{"type":"text","text":"capture"}]}}]},{"role":"user","content":[{"type":"text","text":"Attached image(s) from the tool result."},{"type":"file","mediaType":"image/png","data":{"type":"data","data":""}}]}]}
    ;
    try std.testing.expectEqual(textTokens(without_image_payload), measured.text_tokens);

    // Tool images must not be priced as text: their encoded payload inflates
    // the estimate by roughly bytes/4 phantom tokens.
    const text_only = try measureProviderRequest(std.testing.allocator, body, measurement_test_request(false));
    try std.testing.expect(text_only.estimated_input_tokens > measured.estimated_input_tokens);
}

test "provider request measurement excludes responses, chat-completions, and anthropic image payloads" {
    const cases = [_]struct {
        body: []const u8,
        without_image_payload: []const u8,
        tool_image: bool = false,
    }{
        // The responses protocol writes retained tool images as input_image parts
        // inside function_call_output items, which carry no role.
        .{
            .body =
            \\{"input":[{"type":"function_call_output","call_id":"call_1","output":[{"type":"input_text","text":"capture"},{"type":"input_image","image_url":"data:image/png;base64,AAAABBBBCCCCDDDD"}]},{"role":"user","content":[{"type":"input_text","text":"next"}]}]}
            ,
            .without_image_payload =
            \\{"input":[{"type":"function_call_output","call_id":"call_1","output":[{"type":"input_text","text":"capture"},{"type":"input_image","image_url":""}]},{"role":"user","content":[{"type":"input_text","text":"next"}]}]}
            ,
            .tool_image = true,
        },
        // Chat Completions wraps the data URL in an object; tool images arrive in
        // a follow-up user message.
        .{
            .body =
            \\{"model":"fixture/model","messages":[{"role":"tool","tool_call_id":"call_1","content":"capture"},{"role":"user","content":[{"type":"text","text":"The tool returned 1 image(s)."},{"type":"image_url","image_url":{"url":"data:image/png;base64,AAAABBBBCCCCDDDD"}}]}]}
            ,
            .without_image_payload =
            \\{"model":"fixture/model","messages":[{"role":"tool","tool_call_id":"call_1","content":"capture"},{"role":"user","content":[{"type":"text","text":"The tool returned 1 image(s)."},{"type":"image_url","image_url":{"url":""}}]}]}
            ,
        },
        .{
            .body =
            \\{"model":"fixture/model","messages":[{"role":"user","content":[{"type":"text","text":"look"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AAAABBBB"}}]},{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":[{"type":"text","text":"shot"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"CCCCDDDD"}}]}]}]}
            ,
            .without_image_payload =
            \\{"model":"fixture/model","messages":[{"role":"user","content":[{"type":"text","text":"look"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":""}}]},{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":[{"type":"text","text":"shot"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":""}}]}]}]}
            ,
        },
    };
    for (cases) |case| {
        var request = measurement_test_request(!case.tool_image);
        if (case.tool_image) request.messages = &.{.{
            .role = .tool,
            .content = "capture",
            .tool_result_memory = .{
                .tool_images = &.{.{ .data = @constCast("AAAABBBBCCCCDDDD"), .mime_type = @constCast("image/png") }},
            },
        }};
        const measured = try measureProviderRequest(std.testing.allocator, case.body, request);
        try std.testing.expect(measured.image_identity != null);
        try std.testing.expectEqual(textTokens(case.without_image_payload), measured.text_tokens);
    }
}

test "provider request measurement native computer golden excludes screenshot payloads and invalidates calibration" {
    // Responses SDK computer_call_output uses one object, not an input_image array.
    const prefix = "{\"model\":\"fixture/model\",\"input\":[{\"type\":\"computer_call_output\",\"call_id\":\"call_computer\",\"output\":{\"type\":\"computer_screenshot\",\"image_url\":\"";
    const suffix = "\"},\"acknowledged_safety_checks\":[{\"id\":\"check_1\",\"code\":\"sensitive_domain\",\"message\":\"Confirm access\"}]},{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"next\"}]}]}";
    const body = prefix ++ "data:image/png;base64,cG5n" ++ suffix;
    var request = measurement_test_request(false);
    request.messages = &.{.{
        .role = .tool,
        .tool_call_id = "call_computer",
        .tool_name = "computer",
        .content = "OK",
        .tool_result_memory = .{
            .tool_images = &.{.{ .data = @constCast("cG5n"), .mime_type = @constCast("image/png") }},
            .native = .{ .kind = .openai_computer },
        },
    }};
    const measured = try measureProviderRequest(std.testing.allocator, body, request);
    try std.testing.expectEqual(body.len, measured.serialized_bytes);
    try std.testing.expectEqual(textTokens(prefix ++ suffix), measured.text_tokens);
    try std.testing.expect(measured.image_identity != null);

    const large = try measureProviderRequest(std.testing.allocator, prefix ++ "data:image/png;base64," ++ ("cG5n" ** 1000) ++ suffix, request);
    try std.testing.expect(large.serialized_bytes > measured.serialized_bytes);
    try std.testing.expectEqual(measured.text_tokens, large.text_tokens);
    try std.testing.expectEqual(measured.estimated_input_tokens, large.estimated_input_tokens);

    const calibration = RequestTokenCalibration{ .request = measured, .exact_input_tokens = 1000 };
    try std.testing.expectEqual(@as(usize, 1000), calibrateProviderRequest(measured, calibration).estimated_input_tokens);
    const changed = try measureProviderRequest(std.testing.allocator, prefix ++ "data:image/png;base64,cG5o" ++ suffix, request);
    try std.testing.expectEqual(measured.serialized_bytes, changed.serialized_bytes);
    try std.testing.expectEqual(measured.text_tokens, changed.text_tokens);
    try std.testing.expect(!std.meta.eql(measured.image_identity, changed.image_identity));
    try std.testing.expectEqual(changed, calibrateProviderRequest(changed, calibration));
    try std.testing.expectEqual(large, calibrateProviderRequest(large, calibration));
}

test "provider request measurement preserves non-computer object outputs" {
    inline for (.{
        "{\"type\":\"text\",\"value\":\"data:image/png;base64,AAAA\"}",
        "{\"type\":\"json\",\"value\":{\"image_url\":\"data:image/png;base64,AAAA\"}}",
        "{\"type\":\"content\",\"value\":[{\"type\":\"image\",\"data\":\"AAAA\",\"mediaType\":\"image/png\"}]}",
        "{\"type\":\"error-text\",\"value\":\"failed\"}",
        "{\"type\":\"error-json\",\"value\":{\"message\":\"failed\"}}",
        "{\"type\":\"computer_screenshot\",\"image_url\":\"data:image/png;base64,AAAA\"}",
        "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\"}",
        "{\"type\":{\"name\":\"result\"},\"image_url\":[\"AAAA\"],\"data\":\"BBBB\",\"content\":42}",
        "{\"type\":\"text\",\"type\":{\"name\":\"result\"},\"image_url\":\"AAAA\",\"image_url\":[\"BBBB\"]}",
    }) |output| {
        inline for (.{
            "{\"input\":[{\"type\":\"function_call_output\",\"call_id\":\"call_1\",\"output\":",
            "{\"prompt\":[{\"role\":\"tool\",\"output\":",
            "{\"messages\":[{\"role\":\"tool\",\"output\":",
        }) |prefix| {
            const body = prefix ++ output ++ "}]}";
            const measured = try measureProviderRequest(std.testing.allocator, body, measurement_test_request(true));
            try std.testing.expectEqual(textTokens(body), measured.text_tokens);
            try std.testing.expectEqual(textTokens(body), measured.estimated_input_tokens);
            try std.testing.expectEqual(@as(?[32]u8, null), measured.image_identity);
        }
    }
}

test "provider request measurement degrades to text estimate on unknown envelopes" {
    // An image-bearing request in a shape this measurer does not know must
    // degrade to the conservative text estimate, never fail the request.
    const body =
        \\{"model":"fixture/model","contents":[{"role":"user","parts":[{"inline_data":{"data":"AAAA"}}]}]}
    ;
    const measured = try measureProviderRequest(std.testing.allocator, body, measurement_test_request(true));
    try std.testing.expectEqual(textTokens(body), measured.estimated_input_tokens);
    try std.testing.expectEqual(@as(?[32]u8, null), measured.image_identity);
}

test "provider request image calibration uses exact usage plus text growth without compounding" {
    const first = RequestCost{ .serialized_bytes = 4_000_000, .text_tokens = 100, .image_identity = [_]u8{1} ** 32, .estimated_input_tokens = 100 };
    var next = first;
    next.text_tokens = 150;
    next.estimated_input_tokens = 150;
    next.serialized_bytes += 200;
    const calibrated = calibrateProviderRequest(next, .{ .request = first, .exact_input_tokens = 1000 });
    try std.testing.expectEqual(@as(usize, 1050), calibrated.estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 150), calibrated.text_tokens);
    var third = next;
    third.text_tokens = 200;
    third.estimated_input_tokens = 200;
    const repeated = calibrateProviderRequest(third, .{ .request = calibrated, .exact_input_tokens = 1050 });
    try std.testing.expectEqual(@as(usize, 1100), repeated.estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 1000), calibrateProviderRequest(first, .{ .request = calibrated, .exact_input_tokens = 1050 }).estimated_input_tokens);

    next.image_identity = [_]u8{2} ** 32;
    try std.testing.expectEqual(next, calibrateProviderRequest(next, .{ .request = first, .exact_input_tokens = 1000 }));
    next.image_identity = null;
    try std.testing.expectEqual(next, calibrateProviderRequest(next, .{ .request = first, .exact_input_tokens = 1000 }));
    try std.testing.expectEqual(first, calibrateProviderRequest(first, .{ .request = next, .exact_input_tokens = 1000 }));
    try std.testing.expectEqual(first, calibrateProviderRequest(first, .{ .request = first, .exact_input_tokens = 0 }));
    try std.testing.expectEqual(@as(usize, 150), calibrateProviderRequest(calibrated, .{ .request = third, .exact_input_tokens = 1 }).estimated_input_tokens);
    try std.testing.expectEqual(std.math.maxInt(usize), calibrateProviderRequest(calibrated, .{ .request = first, .exact_input_tokens = std.math.maxInt(usize) }).estimated_input_tokens);

    const serialized = RequestCost{ .serialized_bytes = 34_210, .text_tokens = 8_892, .estimated_input_tokens = 8_892 };
    const corrected = calibrateProviderRequest(serialized, .{ .request = serialized, .exact_input_tokens = 6_030 });
    try std.testing.expectEqual(@as(usize, 6_030), corrected.estimated_input_tokens);
    try std.testing.expectEqual(serialized.text_tokens, corrected.text_tokens);
}

test "provider request image accounting borrows large payloads and releases scratch" {
    const alloc = std.testing.allocator;
    // Still larger than scratch: copying the payload cannot fit.
    const payload = try alloc.alloc(u8, 32 * 1024);
    defer alloc.free(payload);
    @memset(payload, 'A');
    const body = try std.fmt.allocPrint(alloc, "{{\"input\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,{s}\"}}]}}]}}", .{payload});
    defer alloc.free(body);
    var storage: [8192]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&storage);
    var tracked = std.testing.FailingAllocator.init(scratch.allocator(), .{});
    const cost = try measureProviderRequest(tracked.allocator(), body, measurement_test_request(true));
    try std.testing.expect(cost.text_tokens < 100);
    try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
}

test "provider request image identity includes ordering media type and detail" {
    const alloc = std.testing.allocator;
    const first = "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\",\"detail\":\"auto\"}";
    const second = "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,BBBB\"}";
    const reference = try measureProviderRequest(alloc, "{\"input\":[{\"role\":\"user\",\"content\":[" ++ first ++ "," ++ second ++ "]}]}", measurement_test_request(true));
    inline for (.{
        "{\"input\":[{\"role\":\"user\",\"content\":[" ++ second ++ "," ++ first ++ "]}]}",
        "{\"input\":[{\"role\":\"user\",\"content\":[" ++ first ++ "]}]}",
        "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\",\"detail\":\"high\"}," ++ second ++ "]}]}",
        "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/jpeg;base64,AAAA\",\"detail\":\"auto\"}," ++ second ++ "]}]}",
    }) |body| {
        const changed = try measureProviderRequest(alloc, body, measurement_test_request(true));
        try std.testing.expect(!std.meta.eql(reference.image_identity, changed.image_identity));
    }
    var no_storage: [0]u8 = .{};
    var scratch = std.heap.FixedBufferAllocator.init(&no_storage);
    const text = try measureProviderRequest(scratch.allocator(), "{\"input\":[]}", measurement_test_request(false));
    try std.testing.expectEqual(textTokens("{\"input\":[]}"), text.text_tokens);
}

test "provider request image accounting handles allocation and malformed input failures" {
    const Probe = struct {
        fn run(alloc: Allocator) !void {
            _ = try measureProviderRequest(alloc, "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\"}]}]}", measurement_test_request(true));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
    for ([_][]const u8{
        "{",
        "{\"input\":[],\"prompt\":[]}",
        "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\"}]}]}",
        "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"escaped\\nimage\"}]}]}",
        "{\"input\":[{\"type\":\"computer_call_output\",\"call_id\":\"call_computer\",\"output\":{\"type\":\"computer_screenshot\"}}]}",
        "{\"input\":[{\"type\":\"computer_call_output\",\"call_id\":\"call_computer\",\"output\":{\"type\":\"computer_screenshot\",\"image_url\":null}}]}",
        "{\"input\":[{\"type\":\"computer_call_output\",\"call_id\":\"call_computer\",\"output\":{\"type\":\"computer_screenshot\",\"image_url\":\"escaped\\nimage\"}}]}",
        // Prompt-shape file parts must carry the nested v4 data object; every
        // other shape is rejected rather than mis-measured.
        "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":\"AAAA\"}]}]}",
        "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\"}]}]}",
        "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"url\",\"url\":\"https://x/y.png\"}}]}]}",
        "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\"}}]}]}",
        "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"escaped\\nimage\"}}]}]}",
    }) |body| {
        try std.testing.expectError(error.InvalidRequestMeasurement, measureProviderRequest(std.testing.allocator, body, measurement_test_request(true)));
    }
}

test "compaction v2 triggers automatic work at eighty percent and targets ten percent" {
    const capabilities = model_capabilities.Capabilities{
        .context_window = 1_000,
        .max_output_tokens = 200,
    };
    const below = planCompaction(.{
        .trigger = .automatic,
        .capabilities = capabilities,
        .request_tokens = 639,
        .source_tokens = 640,
    });
    try std.testing.expectEqual(CompactionDecision.no_op, below.decision);

    const at_boundary = planCompaction(.{
        .trigger = .automatic,
        .capabilities = capabilities,
        .request_tokens = 640,
        .source_tokens = 640,
    });
    try std.testing.expectEqual(CompactionDecision.compact, at_boundary.decision);
    try std.testing.expectEqual(@as(?usize, 800), at_boundary.usable_input_tokens);
    try std.testing.expectEqual(@as(?usize, 640), at_boundary.high_water_tokens);
    try std.testing.expectEqual(@as(?usize, 80), at_boundary.session_target_tokens);
    try std.testing.expectEqual(@as(?usize, 80), at_boundary.accepted_handoff_tokens);

    const protected_prompt = planCompaction(.{
        .trigger = .automatic,
        .capabilities = capabilities,
        .request_tokens = 640,
        .source_tokens = 640,
        .protected_tokens = 20,
    });
    try std.testing.expectEqual(@as(?usize, 80), protected_prompt.accepted_handoff_tokens);

    const oversized_protected_prompt = planCompaction(.{
        .trigger = .automatic,
        .capabilities = capabilities,
        .request_tokens = 640,
        .source_tokens = 640,
        .protected_tokens = 200,
    });
    try std.testing.expectEqual(CompactionDecision.no_op, oversized_protected_prompt.decision);
}

test "default automatic compaction uses eighty percent of usable input on smaller windows" {
    const cases = [_]struct {
        capabilities: model_capabilities.Capabilities,
        boundary: usize,
    }{
        .{ .capabilities = .{ .context_window = 128_000, .max_output_tokens = 8_000 }, .boundary = 96_000 },
        .{ .capabilities = .{ .context_window = 200_000, .max_output_tokens = 10_000 }, .boundary = 152_000 },
    };
    for (cases) |case| {
        const plan = planCompaction(.{
            .trigger = .automatic,
            .capabilities = case.capabilities,
            .request_tokens = case.boundary,
            .source_tokens = case.boundary,
        });
        try std.testing.expectEqual(@as(?usize, case.boundary), plan.high_water_tokens);
        try std.testing.expectEqual(CompactionDecision.compact, plan.decision);
    }
}

test "long-window automatic compaction caps default high water unless overridden" {
    const capabilities = model_capabilities.Capabilities{
        .context_window = 1_048_576,
        .max_output_tokens = 131_072,
    };
    const cases = [_]struct {
        trigger: ?usize,
        boundary: usize,
        expected_handoff: usize,
        expected_snapcompact: usize,
    }{
        .{ .trigger = null, .boundary = compaction_high_water_ceiling_tokens, .expected_handoff = 50_000, .expected_snapcompact = 213_376 },
        .{ .trigger = 400_000, .boundary = 400_000, .expected_handoff = 50_000, .expected_snapcompact = 213_376 },
        .{ .trigger = 700_000, .boundary = 700_000, .expected_handoff = 50_000, .expected_snapcompact = 213_376 },
    };
    const protected_tokens: usize = 16_000;
    for (cases) |case| {
        for ([_]usize{ case.boundary - 1, case.boundary }) |request_tokens| {
            const plan = planCompaction(.{
                .trigger = .automatic,
                .automatic_trigger_tokens = case.trigger,
                .capabilities = capabilities,
                .request_tokens = request_tokens,
                .source_tokens = request_tokens - protected_tokens,
                .protected_tokens = protected_tokens,
            });
            try std.testing.expectEqual(@as(?usize, 917_504), plan.usable_input_tokens);
            try std.testing.expectEqual(@as(?usize, case.boundary), plan.high_water_tokens);
            if (request_tokens == case.boundary) {
                try std.testing.expectEqual(CompactionDecision.compact, plan.decision);
                try std.testing.expectEqual(@as(?usize, case.expected_handoff), plan.accepted_handoff_tokens);
                try std.testing.expectEqual(@as(?usize, case.expected_snapcompact), plan.accepted_snapcompact_tokens);
            } else {
                try std.testing.expectEqual(CompactionDecision.no_op, plan.decision);
            }
        }
    }
}

test "automatic compaction high-water ceiling caps 1M default, keeps 128k at eighty percent, and respects explicit trigger" {
    const one_million = model_capabilities.Capabilities{ .context_window = 1_000_000 };
    const default_below = planCompaction(.{
        .trigger = .automatic,
        .capabilities = one_million,
        .request_tokens = compaction_high_water_ceiling_tokens - 1,
        .source_tokens = compaction_high_water_ceiling_tokens - 1,
    });
    try std.testing.expectEqual(@as(?usize, compaction_high_water_ceiling_tokens), default_below.high_water_tokens);
    try std.testing.expectEqual(CompactionDecision.no_op, default_below.decision);

    const default_at = planCompaction(.{
        .trigger = .automatic,
        .capabilities = one_million,
        .request_tokens = compaction_high_water_ceiling_tokens,
        .source_tokens = compaction_high_water_ceiling_tokens,
    });
    try std.testing.expectEqual(@as(?usize, compaction_high_water_ceiling_tokens), default_at.high_water_tokens);
    try std.testing.expectEqual(CompactionDecision.compact, default_at.decision);

    const explicit_below = planCompaction(.{
        .trigger = .automatic,
        .automatic_trigger_tokens = 400_000,
        .capabilities = one_million,
        .request_tokens = 399_999,
        .source_tokens = 399_999,
    });
    try std.testing.expectEqual(@as(?usize, 400_000), explicit_below.high_water_tokens);
    try std.testing.expectEqual(CompactionDecision.no_op, explicit_below.decision);

    const explicit_at = planCompaction(.{
        .trigger = .automatic,
        .automatic_trigger_tokens = 400_000,
        .capabilities = one_million,
        .request_tokens = 400_000,
        .source_tokens = 400_000,
    });
    try std.testing.expectEqual(@as(?usize, 400_000), explicit_at.high_water_tokens);
    try std.testing.expectEqual(CompactionDecision.compact, explicit_at.decision);

    const window_128k = model_capabilities.Capabilities{ .context_window = 128_000 };
    const small_below = planCompaction(.{
        .trigger = .automatic,
        .capabilities = window_128k,
        .request_tokens = 102_399,
        .source_tokens = 102_399,
    });
    try std.testing.expectEqual(@as(?usize, 102_400), small_below.high_water_tokens);
    try std.testing.expectEqual(CompactionDecision.no_op, small_below.decision);

    const small_at = planCompaction(.{
        .trigger = .automatic,
        .capabilities = window_128k,
        .request_tokens = 102_400,
        .source_tokens = 102_400,
    });
    try std.testing.expectEqual(@as(?usize, 102_400), small_at.high_water_tokens);
    try std.testing.expectEqual(CompactionDecision.compact, small_at.decision);
}

test "automatic compaction respects custom boundaries with known capped and unknown windows" {
    const cases = [_]struct {
        capabilities: model_capabilities.Capabilities,
        requested: usize,
        boundary: usize,
        usable: ?usize,
    }{
        .{ .capabilities = .{ .context_window = 1_000, .max_output_tokens = 200 }, .requested = 400, .boundary = 400, .usable = 800 },
        .{ .capabilities = .{ .context_window = 1_000, .max_output_tokens = 200 }, .requested = 900, .boundary = 800, .usable = 800 },
        .{ .capabilities = .{}, .requested = 400, .boundary = 400, .usable = null },
    };
    for (cases) |case| {
        for ([_]usize{ case.boundary - 1, case.boundary }) |request_tokens| {
            const plan = planCompaction(.{
                .trigger = .automatic,
                .automatic_trigger_tokens = case.requested,
                .capabilities = case.capabilities,
                .request_tokens = request_tokens,
                .source_tokens = 800,
            });
            try std.testing.expectEqual(if (request_tokens == case.boundary) CompactionDecision.compact else CompactionDecision.no_op, plan.decision);
            try std.testing.expectEqual(case.usable, plan.usable_input_tokens);
            try std.testing.expectEqual(@as(?usize, case.boundary), plan.high_water_tokens);
            if (case.usable != null) try std.testing.expectEqual(@as(?usize, 80), plan.session_target_tokens);
        }
    }
}

test "disabling automatic compaction leaves manual compaction available" {
    for ([_]CompactionTrigger{ .automatic, .manual }) |trigger| {
        const plan = planCompaction(.{
            .trigger = trigger,
            .automatic_enabled = false,
            .automatic_trigger_tokens = 900,
            .capabilities = .{ .context_window = 1_000, .max_output_tokens = 200 },
            .request_tokens = if (trigger == .automatic) 1_000 else 100,
            .source_tokens = 400,
        });
        try std.testing.expectEqual(if (trigger == .manual) CompactionDecision.compact else CompactionDecision.no_op, plan.decision);
        try std.testing.expectEqual(@as(?usize, if (trigger == .manual) 80 else null), plan.accepted_handoff_tokens);
    }
}

test "compaction targets scale with small windows and stop at absolute ceilings" {
    const small = model_capabilities.Capabilities{ .context_window = 128_000 };
    const small_plan = planCompaction(.{ .trigger = .manual, .capabilities = small, .request_tokens = 100_000, .source_tokens = 100_000, .protected_tokens = 10_000 });
    try std.testing.expectEqual(@as(?usize, 12_800), small_plan.accepted_handoff_tokens);
    // Snapcompact pages get the whole request room, not the text handoff cap.
    try std.testing.expectEqual(@as(?usize, 22_000), small_plan.accepted_snapcompact_tokens);
    try std.testing.expectEqual(@as(usize, 6_400), recentContextTarget(small, 0));

    const huge = model_capabilities.Capabilities{ .context_window = 1_050_000 };
    const huge_plan = planCompaction(.{ .trigger = .manual, .capabilities = huge, .request_tokens = 900_000, .source_tokens = 900_000, .protected_tokens = 30_000 });
    try std.testing.expectEqual(@as(?usize, 50_000), huge_plan.session_target_tokens);
    try std.testing.expectEqual(@as(?usize, 50_000), huge_plan.accepted_handoff_tokens);
    try std.testing.expectEqual(@as(?usize, 232_500), huge_plan.accepted_snapcompact_tokens);
    try std.testing.expectEqual(@as(usize, 16_000), recentContextTarget(huge, 0));
}

test "retained context budgets preserve an oversized newest exchange" {
    const caps = model_capabilities.Capabilities{ .context_window = 100_000 };
    try std.testing.expectEqual(@as(usize, 5_000), recentContextTarget(caps, 0));
    const ordinary = planCompaction(.{
        .trigger = .automatic,
        .capabilities = caps,
        .request_tokens = 80_000,
        .source_tokens = 80_000,
        .protected_tokens = 12_000,
        .newest_exchange_tokens = 4_000,
    });
    try std.testing.expectEqual(@as(?usize, 10_000), ordinary.accepted_handoff_tokens);
    const near_ceiling = planCompaction(.{
        .trigger = .automatic,
        .capabilities = caps,
        .request_tokens = 80_000,
        .source_tokens = 80_000,
        .protected_tokens = 20_000,
        .newest_exchange_tokens = 4_000,
    });
    try std.testing.expectEqual(@as(?usize, 5_000), near_ceiling.accepted_handoff_tokens);
    const oversized = planCompaction(.{
        .trigger = .automatic,
        .capabilities = caps,
        .request_tokens = 80_000,
        .source_tokens = 80_000,
        .protected_tokens = 43_000,
        .newest_exchange_tokens = 35_000,
    });
    try std.testing.expectEqual(@as(?usize, 10_000), oversized.accepted_handoff_tokens);
    const impossible = planCompaction(.{
        .trigger = .automatic,
        .capabilities = caps,
        .request_tokens = 110_000,
        .source_tokens = 110_000,
        .protected_tokens = 100_000,
        .newest_exchange_tokens = 90_000,
    });
    try std.testing.expect(impossible.accepted_handoff_tokens == null);
}

test "retained context selects whole parallel tool exchanges without shortening results" {
    const body = "large output " ** 2000;
    const calls = [_]types.ToolCall{
        .{ .id = "one", .name = "read_file", .arguments_json = "{}" },
        .{ .id = "two", .name = "read_file", .arguments_json = "{}" },
    };
    const results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("one"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast(body), .output_bytes = body.len, .stored_output_bytes = body.len },
        .{ .tool_call_id = @constCast("two"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast(body), .output_bytes = body.len, .stored_output_bytes = body.len },
    };
    const steps = [_]types.ToolExecutionStep{
        .{ .assistant = @constCast("earlier work") },
        .{ .tool_calls = @constCast(&calls), .tool_results = @constCast(&results) },
    };
    const history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("old request") }, .assistant = @constCast("old answer") } },
        .{ .assistant = .{ .user = .{ .text = @constCast("current request") }, .assistant = @constCast(""), .execution = .{ .tool_steps = @constCast(&steps) } } },
    };
    const selected = selectRecentContext(&history, 5000, null, .{});
    try std.testing.expectEqual(@as(usize, 1), selected.cut.turns);
    try std.testing.expectEqual(@as(usize, 1), selected.cut.tool_steps);
    try std.testing.expect(selected.newest_exchange_tokens > 5000);
    try std.testing.expectEqualStrings(body, results[0].output);
    try std.testing.expectEqualStrings(body, results[1].output);
    const over_capacity = selectRecentContext(&history, 5000, 10_000, .{});
    try std.testing.expectEqual(@as(usize, 2), over_capacity.cut.turns);
    try std.testing.expectEqual(@as(usize, 0), over_capacity.cut.tool_steps);
    try std.testing.expectEqual(@as(usize, 0), over_capacity.estimated_tokens);
    try std.testing.expectEqualStrings(body, results[0].output);
    try std.testing.expectEqualStrings(body, results[1].output);
}

test "retained context keeps at least two recent tool steps within usable/4 even when newest step exceeds 16K target" {
    const big_cot = types.ProviderReplay{
        .source = .{ .provider = model_provider.ProviderId.named("local"), .model = "deepseek" },
        .parts_json = "{\"reasoning_content\":\"" ++ ("r" ** 80_000) ++ "\"}",
    };
    const med_cot = types.ProviderReplay{
        .source = .{ .provider = model_provider.ProviderId.named("local"), .model = "deepseek" },
        .parts_json = "{\"reasoning_content\":\"" ++ ("m" ** 32_000) ++ "\"}",
    };
    var steps = [_]types.ToolExecutionStep{
        .{ .assistant = @constCast("step 0 compacted"), .provider_replay = med_cot },
        .{ .assistant = @constCast("step 1 compacted"), .provider_replay = med_cot },
        .{ .assistant = @constCast("step 2 retained"), .provider_replay = med_cot },
        .{ .assistant = @constCast("step 3 retained"), .provider_replay = big_cot },
    };
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("fix bug") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = &steps },
    } }};
    const selected = selectRecentContext(&history, 16_000, 917_504, .{ .reject_oversized_tool_step = true });
    // Steps 2 and 3 are retained (~28K <= 50K <= usable/4), avoiding cold tail=0 while steps 0..1 compact cleanly.
    try std.testing.expectEqual(@as(usize, 0), selected.cut.turns);
    try std.testing.expectEqual(@as(usize, 2), selected.cut.tool_steps);
    try std.testing.expect(selected.estimated_tokens > 16_000 and selected.estimated_tokens <= 50_000);
}

test "manual compaction with no source tokens is a no-op" {
    const plan = planCompaction(.{
        .trigger = .manual,
        .capabilities = .{ .context_window = 1_000 },
        .request_tokens = 0,
        .source_tokens = 0,
    });
    try std.testing.expectEqual(CompactionDecision.no_op, plan.decision);
}

test "handoff acceptance is structural and bounded" {
    try std.testing.expectError(
        error.EmptyCompactionHandoff,
        validateCompactionHandoff(" \n\t", 10),
    );
    try std.testing.expectError(
        error.CompactionHandoffTooLarge,
        validateCompactionHandoff("one two three four five six seven eight nine ten eleven", 4),
    );
    try validateCompactionHandoff("# Objective\nContinue safely.", 16);
}
