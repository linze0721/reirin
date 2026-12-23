//! Shared manual context compaction. The caller owns admission, provider/config
//! lifetimes and the durable commit sink in deps; this function owns no writer.
const std = @import("std");
const agent_runtime = @import("agent_runtime.zig");
const types = @import("../shared/types.zig");
const session = @import("../session/session.zig");
const prompt_context = @import("runtime/prompt_context.zig");
const context_compaction = @import("runtime/context_compaction.zig");
const code_action_runtime = @import("runtime/code_action.zig");
const model_provider = @import("../config/model_provider.zig");
const compaction_activity = @import("../output/compaction_activity.zig");

pub const Request = struct {
    history: []const types.HistoryTurn,
    unversioned_history_count: usize = 0,
    provider: model_provider.ProviderId,
    model: []const u8,
    api_key: []const u8,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    operation_id: ?compaction_activity.OperationId = null,
    result_storage: context_compaction.ResultStorage = .unavailable,
};

/// alloc is the caller's request arena; prepared provider payloads and retained
/// windows live until it is reset after the durable transaction returns.
pub fn run(alloc: std.mem.Allocator, deps: *const agent_runtime.AgentRuntimeDeps, config: agent_runtime.Config, request: Request) !void {
    if (config.cancel_flag.load(.acquire)) return error.Cancelled;
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    defer messages.deinit(alloc);
    const uncertain = @min(request.unversioned_history_count, request.history.len);
    _ = try session.appendCompactionHistoryChatMessages(alloc, &messages, request.history, uncertain);
    const source_tokens = prompt_context.estimateCompactionSourceTokens(messages.items);
    const capabilities = deps.available_model_capabilities(deps.ctx, request.model);
    const base_continuation = try agent_runtime.prepareManualCompactionContinuation(alloc, deps, config, request.model, capabilities);
    var retention_target = prompt_context.recentContextTarget(capabilities, source_tokens);
    while (true) {
        if (config.cancel_flag.load(.acquire)) return error.Cancelled;
        var continuation = base_continuation;
        const window = try agent_runtime.prepareRetainedCompactionWindow(alloc, request.history, null, capabilities, source_tokens, deps.agent_stream_provider, .{ .provider = request.provider, .model = request.model }, .{ .target = retention_target });
        const retained_messages = try agent_runtime.stripCompactionTailReplay(alloc, window.retained_messages, window.retained_messages.len, config.provider_capabilities.protocol);
        const continuation_messages = try alloc.alloc(types.ChatMessage, continuation.request.messages.len + retained_messages.len);
        @memcpy(continuation_messages[0..continuation.request.messages.len], continuation.request.messages);
        @memcpy(continuation_messages[continuation.request.messages.len..], retained_messages);
        continuation.request.messages = try code_action_runtime.project(
            alloc,
            continuation_messages,
            .{ .provider = request.provider, .model = request.model },
        );
        if (try window.refine_budget(alloc, deps.agent_stream_provider, continuation, capabilities, source_tokens, &retention_target)) continue;
        var compaction_count: usize = 0;
        for (request.history) |turn| switch (turn) {
            .compacted_summary => |summary| compaction_count = @max(compaction_count, summary.compaction_count),
            else => {},
        };
        _ = try agent_runtime.compactContextTransaction(alloc, deps, .{
            .trigger = .manual,
            .operation_id = request.operation_id,
            .activity_origin = .manual,
            .provider = request.provider,
            .working_capabilities = capabilities,
            .request_tokens = source_tokens,
            .source_tokens = prompt_context.estimateCompactionSourceTokens(window.source),
            .continuation = continuation,
            .retained_from = window.cut,
            .newest_exchange_tokens = window.newest_exchange_tokens,
            .source_messages = window.source,
            .uncertain_source_message_count = if (uncertain > 0) window.source.len else 0,
            .result_storage = request.result_storage,
            .api_key = request.api_key,
            .credential_source = request.credential_source,
            .account_id = request.account_id,
            .session_id = request.session_id,
            .retry_count = config.gateway_retry_count,
            .cancel_flag = config.cancel_flag,
            .trace_ctx = config.telemetry_ctx,
            .removed_turn_count = window.cut.turns,
            .compaction_count = compaction_count + 1,
            .compaction_strategy = config.compaction_strategy,
            .snapcompact_overflow = config.snapcompact_overflow,
            .provider_protocol = config.provider_capabilities.protocol,
        });
        return;
    }
}
