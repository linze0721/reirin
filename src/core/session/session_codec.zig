const std = @import("std");
const test_tier = @import("test_tier");
const image_attachments = @import("../images/image_attachments.zig");
const image_data = @import("../images/image_data.zig");
const result_store = @import("result_store.zig");
const session = @import("session.zig");
const session_usage = @import("session_usage.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const types = @import("../shared/types.zig");
const captured_command = @import("../tooling/captured_command.zig");
const model_provider = @import("../config/model_provider.zig");
const context_limits = @import("../config/context_limits.zig");
const credential_authority = @import("../auth/credential_authority.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const DurableSessionPreferences = struct {
    provider: model_provider.ProviderId = .unselected,
    model: []u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,

    pub fn deinit(self: *DurableSessionPreferences, alloc: Allocator) void {
        mem_utils.free(alloc, self.model);
        self.* = undefined;
    }

    pub fn dupe(self: DurableSessionPreferences, alloc: Allocator) !DurableSessionPreferences {
        return .{
            .provider = self.provider,
            .model = try mem_utils.dupe(alloc, self.model),
            .effort = self.effort,
            .fast_mode = self.fast_mode,
        };
    }
};

/// Decodes persisted preferences; the caller owns the returned model.
pub fn parse_preferences(alloc: Allocator, value: std.json.Value) !DurableSessionPreferences {
    const raw = try requireObject(value);
    const object = if (raw.contains("provider"))
        try exactObject(value, &.{ "provider", "model", "effort", "fast_mode" })
    else
        try exactObject(value, &.{ "model", "effort", "fast_mode" });
    const provider: model_provider.ProviderId = if (object.contains("provider"))
        model_provider.parse_saved(object.get("provider").?) catch return error.InvalidDurableField
    else
        .unselected;
    const model = try requireString(object, "model");
    if (provider.isSelected() or model.len != 0) try validateModel(model);
    const effort = types.ReasoningEffort.parse(try requireString(object, "effort")) orelse return error.InvalidDurableField;
    const fast_mode = try requireBool(object, "fast_mode");
    return .{ .provider = provider, .model = try mem_utils.dupe(alloc, model), .effort = effort, .fast_mode = fast_mode };
}

/// Durable identities are always bound; test fixtures mirror production.
const test_bound_provider = model_provider.ProviderId.boundForTest("local");
pub const RecoveryToolState = enum {
    none,
    proven_unexecuted,
    confirmed,
    uncertain,
};

pub const TurnAuthority = struct {
    provider: model_provider.ProviderId,
    model: []u8,
    credential_source: ?types.CredentialSource = null,
    credential_identity: ?credential_authority.Identity = null,

    pub fn deinit(self: *TurnAuthority, alloc: Allocator) void {
        mem_utils.free(alloc, self.model);
        self.* = undefined;
    }

    pub fn dupe(self: TurnAuthority, alloc: Allocator) !TurnAuthority {
        return .{
            .provider = self.provider,
            .model = try mem_utils.dupe(alloc, self.model),
            .credential_source = self.credential_source,
            .credential_identity = self.credential_identity,
        };
    }
};

pub const max_recovery_skill_bindings: usize = 1024;

/// Exact selected skill identity, not a display span or a newly resolved name.
pub const RecoverySkillBinding = struct {
    name: []u8,
    path: []u8,

    pub fn deinit(self: *RecoverySkillBinding, alloc: Allocator) void {
        mem_utils.free(alloc, self.name);
        mem_utils.free(alloc, self.path);
        self.* = undefined;
    }

    pub fn dupe(self: RecoverySkillBinding, alloc: Allocator) !RecoverySkillBinding {
        const name = try mem_utils.dupe(alloc, self.name);
        errdefer mem_utils.free(alloc, name);
        return .{ .name = name, .path = try mem_utils.dupe(alloc, self.path) };
    }
};

pub const RecoveryCheckpoint = struct {
    version: u8 = 2,
    turn_id: u64,
    user: session.UserTurn,
    assistant_source: []u8,
    execution: session.ExecutionMemory = .{},
    cause: types.ModelRecoveryCause,
    action: types.ModelRecoveryAction,
    tool_state: RecoveryToolState = .none,
    authority: TurnAuthority,
    requested_fast_mode: bool,
    fast_mode: bool,
    max_provider_attempts: usize,
    consumed_provider_attempts: usize,
    outstanding_reservation: bool = false,
    skill_bindings: []RecoverySkillBinding = &.{},
    skill_ambiguities: []const []const u8 = &.{},
    /// Distinguishes immutable empty admissions from pre-capture checkpoints.
    skill_selection_captured: bool = false,

    /// Borrows the checkpoint's exact user and uncommitted response suffix.
    pub fn interruptedTurn(self: RecoveryCheckpoint) types.HistoryTurn {
        return .{ .interrupted = .{
            .user = self.user,
            .assistant = if (self.assistant_source.len > 0) self.assistant_source else null,
            .execution = self.execution,
            .terminal_reason = .failed,
        } };
    }

    pub fn deinit(self: *RecoveryCheckpoint, alloc: Allocator) void {
        session.freeUserTurn(alloc, self.user);
        mem_utils.free(alloc, self.assistant_source);
        session.freeExecutionMemory(alloc, self.execution);
        self.authority.deinit(alloc);
        freeRecoverySkillBindings(alloc, self.skill_bindings);
        freeSkillNames(alloc, self.skill_ambiguities);
        self.* = undefined;
    }

    pub fn dupe(self: RecoveryCheckpoint, alloc: Allocator) !RecoveryCheckpoint {
        const user = try session.dupeUserTurn(alloc, self.user);
        errdefer session.freeUserTurn(alloc, user);
        const assistant_source = try mem_utils.dupe(alloc, self.assistant_source);
        errdefer mem_utils.free(alloc, assistant_source);
        const execution = try types.dupeExecutionMemory(alloc, self.execution);
        errdefer session.freeExecutionMemory(alloc, execution);
        const skill_bindings = try dupeRecoverySkillBindings(alloc, self.skill_bindings);
        errdefer freeRecoverySkillBindings(alloc, skill_bindings);
        const skill_ambiguities = try dupeSkillNames(alloc, self.skill_ambiguities);
        errdefer freeSkillNames(alloc, skill_ambiguities);
        const authority = try self.authority.dupe(alloc);
        return .{
            .version = self.version,
            .turn_id = self.turn_id,
            .user = user,
            .assistant_source = assistant_source,
            .execution = execution,
            .cause = self.cause,
            .action = self.action,
            .tool_state = self.tool_state,
            .authority = authority,
            .requested_fast_mode = self.requested_fast_mode,
            .fast_mode = self.fast_mode,
            .max_provider_attempts = self.max_provider_attempts,
            .consumed_provider_attempts = self.consumed_provider_attempts,
            .outstanding_reservation = self.outstanding_reservation,
            .skill_bindings = skill_bindings,
            .skill_ambiguities = skill_ambiguities,
            .skill_selection_captured = self.skill_selection_captured,
        };
    }
};

fn validateRecoverySkillBindings(bindings: []const RecoverySkillBinding) !void {
    if (bindings.len > max_recovery_skill_bindings) return error.InvalidDurableField;
    for (bindings) |binding| {
        if (@import("../skills/skill_contract.zig").invalidSkillNameCause(binding.name) != null) return error.InvalidDurableField;
        if (binding.path.len == 0 or binding.path.len > std.Io.Dir.max_path_bytes or std.mem.findScalar(u8, binding.path, 0) != null) return error.InvalidDurableField;
    }
}

fn freeRecoverySkillBindings(alloc: Allocator, bindings: []RecoverySkillBinding) void {
    for (bindings) |*binding| binding.deinit(alloc);
    if (bindings.len != 0) mem_utils.free(alloc, bindings);
}

fn dupeRecoverySkillBindings(alloc: Allocator, bindings: []const RecoverySkillBinding) ![]RecoverySkillBinding {
    try validateRecoverySkillBindings(bindings);
    if (bindings.len == 0) return &.{};
    const copy = try alloc.alloc(RecoverySkillBinding, bindings.len);
    var filled: usize = 0;
    errdefer {
        for (copy[0..filled]) |*binding| binding.deinit(alloc);
        mem_utils.free(alloc, copy);
    }
    for (bindings, 0..) |binding, index| {
        copy[index] = try binding.dupe(alloc);
        filled += 1;
    }
    return copy;
}

fn parseRecoverySkillBindings(alloc: Allocator, value: std.json.Value) ![]RecoverySkillBinding {
    if (value != .array or value.array.items.len > max_recovery_skill_bindings) return error.InvalidDurableField;
    if (value.array.items.len == 0) return &.{};
    const bindings = try alloc.alloc(RecoverySkillBinding, value.array.items.len);
    var filled: usize = 0;
    errdefer {
        for (bindings[0..filled]) |*binding| binding.deinit(alloc);
        mem_utils.free(alloc, bindings);
    }
    for (value.array.items, 0..) |item, index| {
        const object = try exactObject(item, &.{ "name", "path" });
        const name = try parseDurableBytes(alloc, object.get("name").?);
        errdefer mem_utils.free(alloc, name);
        const path = try parseDurableBytes(alloc, object.get("path").?);
        errdefer mem_utils.free(alloc, path);
        const binding: RecoverySkillBinding = .{ .name = name, .path = path };
        try validateRecoverySkillBindings(&.{binding});
        bindings[index] = binding;
        filled += 1;
    }
    return bindings;
}

pub const DurableSessionState = struct {
    id: []u8,
    origin_workspace_root: []u8,
    workspace_root: []u8,
    created_at_ms: i64,
    updated_at_ms: i64,
    conversation_language: session.ConversationLanguage,
    preferences: DurableSessionPreferences,
    history: []session.HistoryTurn,
    context_history_start: usize = 0,
    total_input_tokens: u64,
    total_output_tokens: u64,
    permission_state: session_permission_state.State = .{},
    /// Last ordinary history commit correlated to durable subagent work. This
    /// control-only marker is not included in model history.
    last_subagent_work_id: ?[]u8 = null,
    /// True only for a parent-owned subagent session. This durable identity
    /// keeps the session private even if owner sidecar publication is
    /// interrupted immediately after creation.
    subagent_child: bool = false,
    /// Null only for sessions written before durable usage accounting.
    usage: ?session_usage.Snapshot = null,
    /// Active control state. It is never projected into model history and a
    /// restored checkpoint requires explicit host authority before any send.
    recovery_checkpoint: ?RecoveryCheckpoint = null,

    pub fn deinit(self: *DurableSessionState, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        mem_utils.free(alloc, self.origin_workspace_root);
        mem_utils.free(alloc, self.workspace_root);
        self.preferences.deinit(alloc);
        session.freeHistoryTurnSlice(alloc, self.history);
        self.permission_state.deinit(alloc);
        if (self.last_subagent_work_id) |id| mem_utils.free(alloc, id);
        if (self.usage) |*usage| usage.deinit(alloc);
        if (self.recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
        self.* = undefined;
    }

    pub fn dupe(self: DurableSessionState, alloc: Allocator) !DurableSessionState {
        const id = try mem_utils.dupe(alloc, self.id);
        errdefer mem_utils.free(alloc, id);
        const origin_workspace_root = try mem_utils.dupe(alloc, self.origin_workspace_root);
        errdefer mem_utils.free(alloc, origin_workspace_root);
        const workspace_root = try mem_utils.dupe(alloc, self.workspace_root);
        errdefer mem_utils.free(alloc, workspace_root);
        const preferences = try self.preferences.dupe(alloc);
        errdefer {
            var owned_preferences = preferences;
            owned_preferences.deinit(alloc);
        }
        const history = try dupeHistory(alloc, self.history);
        errdefer session.freeHistoryTurnSlice(alloc, history);
        const last_subagent_work_id = if (self.last_subagent_work_id) |work_id|
            try mem_utils.dupe(alloc, work_id)
        else
            null;
        errdefer if (last_subagent_work_id) |work_id| mem_utils.free(alloc, work_id);
        var usage = if (self.usage) |snapshot|
            try session_usage.dupeSnapshotOwned(alloc, snapshot)
        else
            null;
        errdefer if (usage) |*snapshot| snapshot.deinit(alloc);
        const recovery_checkpoint = if (self.recovery_checkpoint) |checkpoint|
            try checkpoint.dupe(alloc)
        else
            null;
        const permission_state = try session_permission_state.dupe(
            alloc,
            self.permission_state,
        );

        return .{
            .id = id,
            .origin_workspace_root = origin_workspace_root,
            .workspace_root = workspace_root,
            .created_at_ms = self.created_at_ms,
            .updated_at_ms = self.updated_at_ms,
            .conversation_language = self.conversation_language,
            .preferences = preferences,
            .history = history,
            .context_history_start = self.context_history_start,
            .total_input_tokens = self.total_input_tokens,
            .total_output_tokens = self.total_output_tokens,
            .permission_state = permission_state,
            .last_subagent_work_id = last_subagent_work_id,
            .subagent_child = self.subagent_child,
            .usage = usage,
            .recovery_checkpoint = recovery_checkpoint,
        };
    }
};

pub const session_metadata_schema_version: u8 = 4;
pub const max_session_metadata_bytes: usize = 64 * 1024;
pub const max_session_title_bytes: usize = 240;

pub const SessionMetadata = struct {
    schema_version: u8 = session_metadata_schema_version,
    id: []const u8,
    origin_workspace_root: []const u8,
    workspace_root: []const u8,
    created_at_ms: i64,
    updated_at_ms: i64,
    conversation_language: []const u8,
    /// Omitted on disk while unselected; decodes back as `.unselected`.
    provider: model_provider.ProviderId = .unselected,
    model: []const u8,
    effort: []const u8,
    fast_mode: bool,
    title: ?[]const u8 = null,
    subagent_child: bool = false,
    /// True only after opting into authoritative conversation tree storage.
    /// Older strict readers reject this field rather than use the legacy log.
    conversation_tree: bool = false,

    pub fn jsonStringify(self: SessionMetadata, writer: anytype) !void {
        try writer.beginObject();
        inline for (std.meta.fields(SessionMetadata)) |field| {
            const value = @field(self, field.name);
            const omit = if (comptime std.mem.eql(u8, field.name, "provider"))
                !value.isSelected()
            else if (comptime std.mem.eql(u8, field.name, "conversation_tree"))
                !value
            else
                false;
            if (!omit) {
                try writer.objectField(field.name);
                try writer.write(value);
            }
        }
        try writer.endObject();
    }
};

pub const DecodedSessionMetadata = std.json.Parsed(SessionMetadata);
pub const max_permission_state_bytes: usize = 1024 * 1024;
pub const max_recovery_checkpoint_bytes: usize = context_limits.emergency_ceiling_bytes;

pub fn encodeSessionMetadata(
    alloc: Allocator,
    metadata: SessionMetadata,
) ![]u8 {
    try validateSessionMetadata(metadata);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try std.json.Stringify.value(metadata, .{}, &out.writer);
    if (out.written().len > max_session_metadata_bytes) {
        return error.SessionMetadataTooLarge;
    }
    return out.toOwnedSlice();
}

pub fn decodeSessionMetadata(
    alloc: Allocator,
    bytes: []const u8,
) !DecodedSessionMetadata {
    if (bytes.len == 0 or bytes.len > max_session_metadata_bytes) {
        return error.SessionMetadataTooLarge;
    }
    var parsed = std.json.parseFromSlice(SessionMetadata, alloc, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
        .max_value_len = max_session_metadata_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSessionMetadata,
    };
    errdefer parsed.deinit();
    validateSessionMetadata(parsed.value) catch return error.InvalidSessionMetadata;
    return parsed;
}

pub fn encodePermissionState(
    alloc: Allocator,
    state: session_permission_state.State,
) ![]u8 {
    try session_permission_state.validate(state);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try writePermissionState(&out.writer, state);
    if (out.written().len > max_permission_state_bytes) {
        return error.PermissionStateTooLarge;
    }
    return out.toOwnedSlice();
}

pub fn decodePermissionState(
    alloc: Allocator,
    bytes: []const u8,
) !session_permission_state.State {
    if (bytes.len == 0 or bytes.len > max_permission_state_bytes) {
        return error.PermissionStateTooLarge;
    }
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{
        .max_value_len = max_permission_state_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPermissionState,
    };
    defer parsed.deinit();
    return parsePermissionState(alloc, parsed.value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPermissionState,
    };
}

pub fn encodeRecoveryCheckpoint(
    alloc: Allocator,
    checkpoint: RecoveryCheckpoint,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try writeRecoveryCheckpoint(&out.writer, checkpoint);
    if (out.written().len > max_recovery_checkpoint_bytes) {
        return error.RecoveryCheckpointTooLarge;
    }
    return out.toOwnedSlice();
}

fn validateSessionMetadata(metadata: SessionMetadata) !void {
    if (metadata.schema_version != session_metadata_schema_version) {
        return error.UnsupportedSessionSchema;
    }
    try validateSessionId(metadata.id);
    try validateWorkspaceRoot(metadata.origin_workspace_root);
    try validateWorkspaceRoot(metadata.workspace_root);
    if (metadata.created_at_ms < 0 or metadata.updated_at_ms < metadata.created_at_ms) {
        return error.InvalidSessionMetadata;
    }
    try validateConversationLanguageBytes(metadata.conversation_language);
    if (metadata.provider.isSelected() and metadata.provider.configured.binding == null) return error.InvalidSessionMetadata;
    // A pristine native interactive session can own drafts and broker requests
    // before it has a model route. Full-state validation enforces its emptiness.
    if (metadata.provider.isSelected() or metadata.model.len != 0) try validateModel(metadata.model);
    if (!metadata.provider.isSelected() and metadata.model.len == 0 and metadata.fast_mode) return error.InvalidSessionMetadata;
    if (types.ReasoningEffort.parse(metadata.effort) == null) {
        return error.InvalidSessionMetadata;
    }
    if (metadata.title) |title| {
        if (title.len == 0 or
            title.len > max_session_title_bytes or
            !std.unicode.utf8ValidateSlice(title))
        {
            return error.InvalidSessionMetadata;
        }
    }
}

pub const EncodeSummary = struct {
    encoded_bytes: u64,
    sha256: [Sha256.digest_length]u8,
};

pub const DecodeLimits = struct {
    max_history_turns: usize = std.math.maxInt(usize),
    max_value_bytes: usize = std.math.maxInt(usize) / 2,
};

const CountingSha256 = struct {
    sha256: Sha256 = Sha256.init(.{}),
    bytes: u64 = 0,

    pub fn update(self: *CountingSha256, bytes: []const u8) void {
        self.sha256.update(bytes);
        self.bytes += bytes.len;
    }
};

pub fn writeDurableBytes(writer: *std.Io.Writer, bytes: []const u8) !void {
    if (std.unicode.utf8ValidateSlice(bytes)) {
        return writeJsonString(writer, bytes);
    }

    try writer.writeAll("{\"encoding\":\"base64\",\"data\":\"");
    try std.base64.standard.Encoder.encodeWriter(writer, bytes);
    try writer.writeAll("\"}");
}

pub fn parseDurableBytes(alloc: Allocator, value: std.json.Value) ![]u8 {
    switch (value) {
        .string => |text| return try mem_utils.dupe(alloc, text),
        .object => |object| {
            if (object.count() != 2) return error.InvalidDurableBytes;
            var iterator = object.iterator();
            const encoding_entry = iterator.next().?;
            const data_entry = iterator.next().?;
            if (!std.mem.eql(u8, encoding_entry.key_ptr.*, "encoding") or
                !std.mem.eql(u8, data_entry.key_ptr.*, "data"))
            {
                return error.InvalidDurableBytes;
            }
            if (encoding_entry.value_ptr.* != .string or
                !std.mem.eql(u8, encoding_entry.value_ptr.string, "base64") or
                data_entry.value_ptr.* != .string)
            {
                return error.InvalidDurableBytes;
            }

            const encoded = data_entry.value_ptr.string;
            const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch
                return error.InvalidDurableBytes;
            const decoded = try alloc.alloc(u8, decoded_len);
            errdefer mem_utils.free(alloc, decoded);
            std.base64.standard.Decoder.decode(decoded, encoded) catch
                return error.InvalidDurableBytes;
            if (std.unicode.utf8ValidateSlice(decoded)) return error.InvalidDurableBytes;

            const canonical_len = std.base64.standard.Encoder.calcSize(decoded.len);
            const canonical = try alloc.alloc(u8, canonical_len);
            defer mem_utils.free(alloc, canonical);
            const written = std.base64.standard.Encoder.encode(canonical, decoded);
            if (!std.mem.eql(u8, written, encoded)) return error.InvalidDurableBytes;
            return decoded;
        },
        else => return error.InvalidDurableBytes,
    }
}

pub fn encodeState(state: DurableSessionState, writer: *std.Io.Writer) !EncodeSummary {
    try validateState(state);

    var hash_buffer: [4096]u8 = undefined;
    var hashed = std.Io.Writer.hashed(writer, CountingSha256{}, &hash_buffer);
    try writeState(&hashed.writer, state);
    try hashed.writer.flush();

    return .{
        .encoded_bytes = hashed.hasher.bytes,
        .sha256 = hashed.hasher.sha256.finalResult(),
    };
}

pub fn decodeState(alloc: Allocator, source: *std.Io.Reader, limits: DecodeLimits) !DurableSessionState {
    return decodeStateImpl(alloc, source, limits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidDurableField => return error.InvalidDurableField,
        error.InvalidDurableBytes => return error.InvalidDurableBytes,
        else => return error.InvalidSessionFormat,
    };
}

pub fn writeHistoryTurn(writer: *std.Io.Writer, turn: session.HistoryTurn) !void {
    switch (turn) {
        .compacted_summary => |entry| {
            try writer.writeAll("{\"kind\":\"compacted_summary\",\"summary\":");
            try writeDurableBytes(writer, entry.summary);
            try writer.print(",\"removed_turn_count\":{d},\"compaction_count\":{d}", .{
                entry.removed_turn_count,
                entry.compaction_count,
            });
            if (entry.frames.len > 0) {
                try writer.writeAll(",\"frames\":");
                try writeImageAttachments(writer, entry.frames);
            }
            if (entry.snapcompact_archive) |archive| {
                try writer.writeAll(",\"snapcompact_archive\":");
                try writeSnapcompactArchive(writer, archive);
            }
            try writer.writeByte('}');
        },
        .assistant => |entry| {
            try writer.writeAll("{\"kind\":\"assistant\",\"user\":");
            try writeUserTurn(writer, entry.user);
            try writer.writeAll(",\"assistant\":");
            try writeDurableBytes(writer, entry.assistant);
            if (entry.assistant_created_at_ms) |timestamp| {
                if (timestamp <= 0) return error.InvalidDurableField;
                try writer.print(",\"assistant_created_at_ms\":{d}", .{timestamp});
            }
            try writer.writeAll(",\"provider_replay\":");
            try std.json.Stringify.value(entry.provider_replay, .{}, writer);
            try writer.writeAll(",\"execution\":");
            try writeExecutionMemoryJson(writer, entry.execution, .durable);
            try writer.writeByte('}');
        },
        .interrupted => |entry| {
            try writer.writeAll("{\"kind\":\"interrupted\",\"user\":");
            try writeUserTurn(writer, entry.user);
            try writer.writeAll(",\"assistant\":");
            try writeOptionalDurableBytes(writer, entry.assistant);
            if (entry.assistant_created_at_ms) |timestamp| {
                if (timestamp <= 0) return error.InvalidDurableField;
                try writer.print(",\"assistant_created_at_ms\":{d}", .{timestamp});
            }
            try writer.writeAll(",\"tool_call\":");
            if (entry.tool_call) |tool_call| {
                try writeExecutionToolCall(writer, tool_call, .durable);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"completed_tool_names\":[");
            for (entry.completed_tool_names, 0..) |name, i| {
                if (i > 0) try writer.writeByte(',');
                try writeDurableBytes(writer, name);
            }
            try writer.writeByte(']');
            try writer.writeAll(",\"terminal_reason\":");
            try writeJsonString(writer, @tagName(entry.terminal_reason));
            if (entry.cancellation_origin == .compaction) {
                try writer.writeAll(",\"cancellation_origin\":\"compaction\"");
            }
            if (hasDurableExecutionMemory(entry.execution)) {
                try writer.writeAll(",\"execution\":");
                try writeExecutionMemoryJson(writer, entry.execution, .durable);
            }
            if (entry.cancelled_command) |presentation| {
                try writer.writeAll(",\"cancelled_command\":");
                try writeCancelledCommandPresentation(writer, presentation);
            }
            try writer.writeByte('}');
        },
    }
}

pub fn writeSnapcompactArchive(writer: *std.Io.Writer, archive: types.SnapcompactArchive) !void {
    try writer.writeAll("{\"source_text\":");
    try writeDurableBytes(writer, archive.source_text);
    try writer.writeAll(",\"initial_request\":");
    try writeDurableBytes(writer, archive.initial_request);
    try writer.writeAll(",\"older_summary\":");
    try writeDurableBytes(writer, archive.older_summary);
    try writer.print(",\"legacy_frames\":{d},\"dropped_bytes\":{d},\"dropped_frames\":{d}}}", .{ archive.legacy_frames, archive.dropped_bytes, archive.dropped_frames });
}

pub fn parseSnapcompactArchive(alloc: Allocator, value: std.json.Value) !types.SnapcompactArchive {
    const object = try exactObject(value, &.{ "source_text", "initial_request", "legacy_frames", "older_summary", "dropped_bytes", "dropped_frames" });
    const source_text = try parseRequiredDurableBytes(alloc, object, "source_text");
    errdefer mem_utils.free(alloc, source_text);
    const initial_request = try parseRequiredDurableBytes(alloc, object, "initial_request");
    errdefer mem_utils.free(alloc, initial_request);
    const older_summary = try parseRequiredDurableBytes(alloc, object, "older_summary");
    errdefer mem_utils.free(alloc, older_summary);
    return .{
        .source_text = source_text,
        .initial_request = initial_request,
        .legacy_frames = try requireUsize(object, "legacy_frames"),
        .older_summary = older_summary,
        .dropped_bytes = try requireUsize(object, "dropped_bytes"),
        .dropped_frames = try requireUsize(object, "dropped_frames"),
    };
}

pub fn parseHistoryTurn(alloc: Allocator, value: std.json.Value) !session.HistoryTurn {
    const kind = try requireString(try requireObject(value), "kind");
    if (std.mem.eql(u8, kind, "compacted_summary")) {
        const raw_object = try requireObject(value);
        var keys: [6][]const u8 = .{ "kind", "summary", "removed_turn_count", "compaction_count", undefined, undefined };
        var key_count: usize = 4;
        for ([_][]const u8{ "frames", "snapcompact_archive" }) |key| {
            if (raw_object.contains(key)) {
                keys[key_count] = key;
                key_count += 1;
            }
        }
        const object = try exactObject(value, keys[0..key_count]);
        const summary = try parseRequiredDurableBytes(alloc, object, "summary");
        errdefer mem_utils.free(alloc, summary);
        const frames: []session.ImageAttachment = if (object.get("frames")) |frames_value| try parseImageAttachments(alloc, frames_value) else &.{};
        errdefer types.freeImageAttachmentSlice(alloc, frames);
        const archive = if (object.get("snapcompact_archive")) |item| try parseSnapcompactArchive(alloc, item) else null;
        errdefer if (archive) |item| types.freeSnapcompactArchive(alloc, item);
        const removed_turn_count = try requireUsize(object, "removed_turn_count");
        // The record keeps no root-message or permission-feedback evidence, so
        // a summary that removed turns can never claim to be complete.
        return .{ .compacted_summary = .{
            .summary = summary,
            .removed_turn_count = removed_turn_count,
            .compaction_count = try requireUsize(object, "compaction_count"),
            .root_user_messages_complete = removed_turn_count == 0,
            .permission_feedback_complete = removed_turn_count == 0,
            .frames = frames,
            .snapcompact_archive = archive,
        } };
    }
    if (std.mem.eql(u8, kind, "assistant")) {
        const source = try requireObject(value);
        var keys: [6][]const u8 = .{ "kind", "user", "assistant", "execution", undefined, undefined };
        var key_count: usize = 4;
        for ([_][]const u8{ "provider_replay", "assistant_created_at_ms" }) |key| {
            if (source.contains(key)) {
                keys[key_count] = key;
                key_count += 1;
            }
        }
        const object = try exactObject(value, keys[0..key_count]);
        const assistant_created_at_ms = try parseOptionalEventTimestamp(object.get("assistant_created_at_ms"));
        const user = try parseUserTurn(alloc, object.get("user").?);
        errdefer session.freeUserTurn(alloc, user);
        const assistant = try parseRequiredDurableBytes(alloc, object, "assistant");
        errdefer mem_utils.free(alloc, assistant);
        const execution = try parseExecutionMemory(alloc, object.get("execution").?);
        errdefer session.freeExecutionMemory(alloc, execution);
        const replay = try parseProviderReplay(alloc, object.get("provider_replay") orelse .null);
        return .{ .assistant = .{
            .user = user,
            .assistant = assistant,
            .assistant_created_at_ms = assistant_created_at_ms,
            .execution = execution,
            .provider_replay = replay,
        } };
    }
    if (std.mem.eql(u8, kind, "interrupted")) {
        const source = try requireObject(value);
        const has_execution = source.get("execution") != null;
        const has_presentation = source.get("cancelled_command") != null;
        const has_cancellation_origin = source.get("cancellation_origin") != null;
        const object = try exactInterruptedHistoryObject(
            value,
            has_execution,
            has_presentation,
            has_cancellation_origin,
        );
        const assistant_created_at_ms = try parseOptionalEventTimestamp(object.get("assistant_created_at_ms"));
        const user = try parseUserTurn(alloc, object.get("user") orelse return error.InvalidSessionFormat);
        errdefer session.freeUserTurn(alloc, user);
        const assistant = try parseOptionalDurableBytes(alloc, object.get("assistant") orelse return error.InvalidSessionFormat);
        errdefer if (assistant) |owned| mem_utils.free(alloc, owned);
        const tool_call = try parseOptionalToolCall(alloc, object.get("tool_call") orelse return error.InvalidSessionFormat);
        errdefer if (tool_call) |call| session.freeToolCall(alloc, call);
        const completed_tool_names = try parseDurableBytesArray(
            alloc,
            object.get("completed_tool_names") orelse return error.InvalidSessionFormat,
        );
        errdefer session.freeCompletedToolNames(alloc, completed_tool_names);
        const terminal_reason = try parseInterruptedTerminalReason(object, "terminal_reason");
        const cancellation_origin: types.CancellationOrigin = if (has_cancellation_origin)
            std.meta.stringToEnum(types.CancellationOrigin, try requireString(object, "cancellation_origin")) orelse
                return error.InvalidSessionFormat
        else
            .turn;
        const execution = if (has_execution)
            try parseExecutionMemory(alloc, object.get("execution") orelse return error.InvalidSessionFormat)
        else
            session.ExecutionMemory{};
        errdefer session.freeExecutionMemory(alloc, execution);
        const cancelled_command = if (has_presentation)
            try parseCancelledCommandPresentation(
                alloc,
                object.get("cancelled_command") orelse return error.InvalidSessionFormat,
            )
        else
            null;
        errdefer if (cancelled_command) |presentation| {
            types.freeCancelledCommandPresentation(alloc, presentation);
        };
        if (cancelled_command != null and
            (terminal_reason != .cancelled or
                tool_call == null or
                !try isCapturedCommandToolCall(alloc, tool_call.?)))
        {
            return error.InvalidSessionFormat;
        }
        return .{ .interrupted = .{
            .user = user,
            .assistant = assistant,
            .assistant_created_at_ms = assistant_created_at_ms,
            .tool_call = tool_call,
            .completed_tool_names = completed_tool_names,
            .execution = execution,
            .cancelled_command = cancelled_command,
            .terminal_reason = terminal_reason,
            .cancellation_origin = cancellation_origin,
        } };
    }
    return error.InvalidSessionFormat;
}

fn isCapturedCommandToolCall(alloc: Allocator, call: types.ToolCall) !bool {
    return captured_command.isToolCall(alloc, call.name, call.arguments_json);
}

pub fn validateState(state: DurableSessionState) !void {
    try validateSessionId(state.id);
    try validateWorkspaceRoot(state.origin_workspace_root);
    try validateWorkspaceRoot(state.workspace_root);
    if (state.created_at_ms < 0 or state.updated_at_ms < 0) return error.InvalidDurableField;
    try validateConversationLanguage(state.conversation_language);
    const unconfigured = !state.preferences.provider.isSelected() and state.preferences.model.len == 0;
    if (unconfigured) {
        if (state.history.len != 0 or state.recovery_checkpoint != null or state.total_input_tokens != 0 or state.total_output_tokens != 0 or state.preferences.fast_mode) return error.InvalidDurableField;
    } else try validateModel(state.preferences.model);
    if (state.context_history_start > state.history.len) return error.InvalidDurableField;
    if (state.last_subagent_work_id) |id| {
        session.validateWorkId(id) catch return error.InvalidDurableField;
    }
    for (state.history) |turn| {
        if (session.historyTurnWorkId(turn)) |id| {
            session.validateWorkId(id) catch return error.InvalidDurableField;
        }
        if (historyTurnRuntimeContext(turn)) |context| {
            validateRuntimeContext(context) catch return error.InvalidDurableField;
        }
        const correction = switch (turn) {
            .assistant => |entry| entry.user.correction,
            .interrupted => |entry| entry.user.correction,
            .compacted_summary => null,
        };
        if (correction) |value| {
            if (value.original.len == 0 or value.edits.len > types.PromptCorrection.max_edits) return error.InvalidDurableField;
        }
        if (types.historyTurnSummary(turn)) |summary| {
            if (summary.started_at_ms < 0 or
                summary.completed_at_ms < summary.started_at_ms)
            {
                return error.InvalidDurableField;
            }
        }
    }
    if (state.usage) |usage| try session_usage.validateSnapshot(usage);
    session_permission_state.validate(state.permission_state) catch
        return error.InvalidDurableField;
    if (state.recovery_checkpoint) |checkpoint| {
        try validateRecoverySkillBindings(checkpoint.skill_bindings);
        try validateSkillNames(checkpoint.skill_ambiguities);
        if (checkpoint.version != 2 or
            checkpoint.turn_id == 0 or
            checkpoint.max_provider_attempts == 0 or
            checkpoint.consumed_provider_attempts > checkpoint.max_provider_attempts or
            (checkpoint.outstanding_reservation and
                checkpoint.consumed_provider_attempts >= checkpoint.max_provider_attempts))
        {
            return error.InvalidDurableField;
        }
        try validateModel(checkpoint.authority.model);
        if (checkpoint.authority.credential_identity != null and
            checkpoint.authority.credential_source == null)
        {
            return error.InvalidDurableField;
        }
        if (checkpoint.authority.credential_source) |source| {
            if (!model_provider.authorizesCredential(checkpoint.authority.provider, source)) {
                return error.InvalidDurableField;
            }
        }
    }
}

pub fn validateModelPreference(value: []const u8) !void {
    try validateModel(value);
}

pub fn parseConversationLanguage(raw: []const u8) !session.ConversationLanguage {
    try validateConversationLanguageBytes(raw);
    return session.ConversationLanguage.fromSlice(raw) catch error.InvalidDurableField;
}

fn writeState(writer: *std.Io.Writer, state: DurableSessionState) !void {
    try writer.writeAll("{\"id\":");
    try writeJsonString(writer, state.id);
    try writer.writeAll(",\"origin_workspace_root\":");
    try writeJsonString(writer, state.origin_workspace_root);
    try writer.writeAll(",\"workspace_root\":");
    try writeJsonString(writer, state.workspace_root);
    try writer.print(",\"created_at_ms\":{d},\"updated_at_ms\":{d}", .{
        state.created_at_ms,
        state.updated_at_ms,
    });
    try writer.writeAll(",\"conversation_language\":");
    try writeJsonString(writer, state.conversation_language.view());
    try writer.writeAll(",\"preferences\":");
    try writePreferences(writer, state.preferences);
    try writer.writeAll(",\"history\":[");
    for (state.history, 0..) |turn, i| {
        if (i > 0) try writer.writeByte(',');
        try writeHistoryTurn(writer, turn);
    }
    try writer.print("],\"total_input_tokens\":{d},\"total_output_tokens\":{d},\"context_history_start\":{d}", .{
        state.total_input_tokens,
        state.total_output_tokens,
        state.context_history_start,
    });
    try writer.writeAll(",\"permission_state\":");
    try writePermissionState(writer, state.permission_state);
    if (state.usage) |usage| {
        try writer.writeAll(",\"usage\":");
        try session_usage.writeSnapshot(writer, usage);
    }
    if (state.last_subagent_work_id) |id| {
        try writer.writeAll(",\"last_subagent_work_id\":");
        try writeJsonString(writer, id);
    }
    if (state.subagent_child) {
        try writer.writeAll(",\"subagent_child\":true");
    }
    if (state.recovery_checkpoint) |checkpoint| {
        try writer.writeAll(",\"recovery_checkpoint\":");
        try writeRecoveryCheckpoint(writer, checkpoint);
    }
    try writer.writeByte('}');
}

fn writePermissionState(
    writer: *std.Io.Writer,
    state: session_permission_state.State,
) !void {
    try writer.print("{{\"schema_version\":{d},\"next_generation\":{d},\"rules\":[", .{
        state.version,
        state.next_generation,
    });
    for (state.rules.items, 0..) |rule, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print("{{\"id\":{d},\"kind\":", .{rule.id.value});
        try writeJsonString(writer, @tagName(rule.key.kind));
        try writer.writeAll(",\"canonical\":");
        try writeDurableBytes(writer, rule.key.canonical);
        try writer.writeAll(",\"display_identity\":");
        try writeDurableBytes(writer, rule.display_identity);
        try writer.writeAll(",\"decision\":");
        try writeJsonString(writer, @tagName(rule.decision));
        try writer.print(",\"generation\":{d}}}", .{rule.generation});
    }
    try writer.writeAll("]}");
}

fn parsePermissionState(
    alloc: Allocator,
    value: std.json.Value,
) !session_permission_state.State {
    const object = try exactObject(value, &.{
        "schema_version",
        "next_generation",
        "rules",
    });
    const version = std.math.cast(
        u8,
        try requireU64(object, "schema_version"),
    ) orelse return error.InvalidDurableField;
    const rules_value = object.get("rules") orelse
        return error.InvalidSessionFormat;
    if (rules_value != .array) return error.InvalidSessionFormat;

    var state: session_permission_state.State = .{
        .version = version,
        .next_generation = try requireU64(object, "next_generation"),
    };
    errdefer state.deinit(alloc);
    try state.rules.ensureTotalCapacity(
        alloc,
        @min(rules_value.array.items.len, session_permission_state.max_rules),
    );
    for (rules_value.array.items) |rule_value| {
        if (state.rules.items.len == session_permission_state.max_rules) {
            return error.InvalidDurableField;
        }
        const rule_object = try exactObject(rule_value, &.{
            "id",
            "kind",
            "canonical",
            "display_identity",
            "decision",
            "generation",
        });
        const kind = std.meta.stringToEnum(
            session_permission_state.RuleKey.Kind,
            try requireString(rule_object, "kind"),
        ) orelse return error.InvalidDurableField;
        const canonical = try parseRequiredDurableBytes(
            alloc,
            rule_object,
            "canonical",
        );
        errdefer mem_utils.free(alloc, canonical);
        const key = session_permission_state.RuleKey.init(
            kind,
            canonical,
        ) catch return error.InvalidDurableField;
        const display_identity = try parseRequiredDurableBytes(
            alloc,
            rule_object,
            "display_identity",
        );
        errdefer mem_utils.free(alloc, display_identity);
        const decision = std.meta.stringToEnum(
            session_permission_state.Decision,
            try requireString(rule_object, "decision"),
        ) orelse return error.InvalidDurableField;
        try state.rules.append(alloc, .{
            .id = .{ .value = try requireU64(rule_object, "id") },
            .key = key,
            .display_identity = display_identity,
            .decision = decision,
            .generation = try requireU64(rule_object, "generation"),
        });
    }
    session_permission_state.validate(state) catch
        return error.InvalidDurableField;
    return state;
}

pub fn writeRecoveryCheckpoint(writer: *std.Io.Writer, checkpoint: RecoveryCheckpoint) !void {
    try validateRecoverySkillBindings(checkpoint.skill_bindings);
    try validateSkillNames(checkpoint.skill_ambiguities);
    try writer.print("{{\"version\":{d},\"turn_id\":{d},\"user\":", .{
        checkpoint.version,
        checkpoint.turn_id,
    });
    try writeUserTurn(writer, checkpoint.user);
    try writer.writeAll(",\"assistant_source\":");
    try writeDurableBytes(writer, checkpoint.assistant_source);
    try writer.writeAll(",\"execution\":");
    try writeExecutionMemoryJson(writer, checkpoint.execution, .durable);
    try writer.writeAll(",\"cause\":");
    try writeJsonString(writer, @tagName(checkpoint.cause));
    try writer.writeAll(",\"action\":");
    try writeJsonString(writer, @tagName(checkpoint.action));
    try writer.writeAll(",\"tool_state\":");
    try writeJsonString(writer, @tagName(checkpoint.tool_state));
    try writer.writeAll(",\"authority\":{\"provider\":");
    try std.json.Stringify.value(checkpoint.authority.provider, .{}, writer);
    try writer.writeAll(",\"model\":");
    try writeDurableBytes(writer, checkpoint.authority.model);
    try writer.writeAll(",\"credential_source\":");
    if (checkpoint.authority.credential_source) |source| {
        try writeJsonString(writer, @tagName(source));
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"credential_identity\":");
    if (checkpoint.authority.credential_identity) |identity| {
        const hex = std.fmt.bytesToHex(identity.bytes, .lower);
        try writeJsonString(writer, &hex);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeByte('}');
    try writer.print(",\"requested_fast_mode\":{s},\"fast_mode\":{s},\"max_provider_attempts\":{d},\"consumed_provider_attempts\":{d},\"outstanding_reservation\":{s}", .{
        if (checkpoint.requested_fast_mode) "true" else "false",
        if (checkpoint.fast_mode) "true" else "false",
        checkpoint.max_provider_attempts,
        checkpoint.consumed_provider_attempts,
        if (checkpoint.outstanding_reservation) "true" else "false",
    });
    if (checkpoint.skill_bindings.len != 0) {
        try writer.writeAll(",\"skill_bindings\":[");
        for (checkpoint.skill_bindings, 0..) |binding, index| {
            if (index != 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            try writeDurableBytes(writer, binding.name);
            try writer.writeAll(",\"path\":");
            try writeDurableBytes(writer, binding.path);
            try writer.writeByte('}');
        }
        try writer.writeByte(']');
    }
    if (checkpoint.skill_ambiguities.len != 0) {
        try writer.writeAll(",\"skill_ambiguities\":");
        try std.json.Stringify.value(checkpoint.skill_ambiguities, .{}, writer);
    }
    if (checkpoint.skill_selection_captured) try writer.writeAll(",\"skill_selection_captured\":true");
    try writer.writeByte('}');
}

const DecodedStateTail = struct {
    total_input_tokens: u64,
    total_output_tokens: u64,
    context_history_start: usize,
    permission_state: session_permission_state.State,
    usage: ?session_usage.Snapshot,
    last_subagent_work_id: ?[]u8,
    subagent_child: bool,
    recovery_checkpoint: ?RecoveryCheckpoint,

    fn deinit(self: *DecodedStateTail, alloc: Allocator) void {
        if (self.recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
        if (self.last_subagent_work_id) |work_id| mem_utils.free(alloc, work_id);
        if (self.usage) |*snapshot| snapshot.deinit(alloc);
        self.permission_state.deinit(alloc);
        self.* = undefined;
    }
};

fn decodeHistory(
    alloc: Allocator,
    json_reader: *std.json.Reader,
    limits: DecodeLimits,
) ![]session.HistoryTurn {
    try expectKey(json_reader, alloc, "history");
    try expectToken(try json_reader.next(), .array_begin);
    var history: std.ArrayList(session.HistoryTurn) = .empty;
    errdefer {
        for (history.items) |turn| session.freeHistoryTurn(alloc, turn);
        mem_utils.deinitList(alloc, &history);
    }
    while (try json_reader.peekNextTokenType() != .array_end) {
        if (history.items.len == limits.max_history_turns) {
            return error.InvalidSessionFormat;
        }
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena(arena);
        const value = try std.json.Value.jsonParse(arena.allocator(), json_reader, .{
            .max_value_len = limits.max_value_bytes,
            .allocate = .alloc_always,
            .parse_numbers = false,
        });
        const turn = try parseHistoryTurn(alloc, value);
        errdefer session.freeHistoryTurn(alloc, turn);
        try history.append(alloc, turn);
    }
    try expectToken(try json_reader.next(), .array_end);
    return history.toOwnedSlice(alloc);
}

fn decodeStateTail(
    alloc: Allocator,
    json_reader: *std.json.Reader,
    limits: DecodeLimits,
) !DecodedStateTail {
    try expectKey(json_reader, alloc, "total_input_tokens");
    const total_input_tokens = try readU64(json_reader, alloc);
    try expectKey(json_reader, alloc, "total_output_tokens");
    const total_output_tokens = try readU64(json_reader, alloc);
    try expectKey(json_reader, alloc, "context_history_start");
    const context_history_start = std.math.cast(usize, try readU64(json_reader, alloc)) orelse
        return error.InvalidSessionFormat;
    try expectKey(json_reader, alloc, "permission_state");
    var permission_state = permission_state: {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena(arena);
        const value = try std.json.Value.jsonParse(arena.allocator(), json_reader, .{
            .max_value_len = limits.max_value_bytes,
            .allocate = .alloc_always,
            .parse_numbers = false,
        });
        break :permission_state try parsePermissionState(alloc, value);
    };
    errdefer permission_state.deinit(alloc);
    var usage: ?session_usage.Snapshot = null;
    errdefer if (usage) |*snapshot| snapshot.deinit(alloc);
    var usage_seen = false;
    var last_subagent_work_id: ?[]u8 = null;
    errdefer if (last_subagent_work_id) |work_id| mem_utils.free(alloc, work_id);
    var subagent_child = false;
    var subagent_child_seen = false;
    var recovery_checkpoint: ?RecoveryCheckpoint = null;
    errdefer if (recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
    while (try json_reader.peekNextTokenType() != .object_end) {
        const key = try readStringOwned(json_reader, alloc, 64);
        defer mem_utils.free(alloc, key);
        if (std.mem.eql(u8, key, "usage")) {
            if (usage_seen or last_subagent_work_id != null or subagent_child_seen or recovery_checkpoint != null) return error.InvalidSessionFormat;
            const parse_limit = @min(
                limits.max_value_bytes,
                session_usage.max_snapshot_bytes,
            );
            const parse_buffer = try alloc.alloc(u8, parse_limit);
            defer mem_utils.free(alloc, parse_buffer);
            var fixed = std.heap.FixedBufferAllocator.init(parse_buffer);
            const value = try std.json.Value.jsonParse(fixed.allocator(), json_reader, .{
                .max_value_len = parse_limit,
                .allocate = .alloc_always,
                .parse_numbers = false,
            });
            usage = try session_usage.parseSnapshotValue(alloc, value);
            usage_seen = true;
        } else if (std.mem.eql(u8, key, "last_subagent_work_id")) {
            if (last_subagent_work_id != null or subagent_child_seen or recovery_checkpoint != null) return error.InvalidSessionFormat;
            last_subagent_work_id = try readStringOwned(json_reader, alloc, 128);
        } else if (std.mem.eql(u8, key, "subagent_child")) {
            if (subagent_child_seen or recovery_checkpoint != null) return error.InvalidSessionFormat;
            subagent_child = try readBool(json_reader);
            if (!subagent_child) return error.InvalidDurableField;
            subagent_child_seen = true;
        } else if (std.mem.eql(u8, key, "recovery_checkpoint")) {
            if (recovery_checkpoint != null) return error.InvalidSessionFormat;
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer mem_utils.deinit_arena(arena);
            const value = try std.json.Value.jsonParse(arena.allocator(), json_reader, .{
                .max_value_len = limits.max_value_bytes,
                .allocate = .alloc_always,
                .parse_numbers = false,
            });
            recovery_checkpoint = try parseRecoveryCheckpoint(alloc, value);
        } else return error.InvalidSessionFormat;
    }
    try expectToken(try json_reader.next(), .object_end);
    try expectToken(try json_reader.next(), .end_of_document);
    return .{
        .total_input_tokens = total_input_tokens,
        .total_output_tokens = total_output_tokens,
        .context_history_start = context_history_start,
        .permission_state = permission_state,
        .usage = usage,
        .last_subagent_work_id = last_subagent_work_id,
        .subagent_child = subagent_child,
        .recovery_checkpoint = recovery_checkpoint,
    };
}

fn decodeStateImpl(alloc: Allocator, source: *std.Io.Reader, limits: DecodeLimits) !DurableSessionState {
    var json_reader = std.json.Reader.init(alloc, source);
    defer json_reader.deinit();

    try expectToken(try json_reader.next(), .object_begin);
    try expectKey(&json_reader, alloc, "id");
    const id = try readStringOwned(&json_reader, alloc, 255);
    errdefer mem_utils.free(alloc, id);
    try expectKey(&json_reader, alloc, "origin_workspace_root");
    const origin_workspace_root = try readStringOwned(&json_reader, alloc, std.Io.Dir.max_path_bytes);
    errdefer mem_utils.free(alloc, origin_workspace_root);
    try expectKey(&json_reader, alloc, "workspace_root");
    const workspace_root = try readStringOwned(&json_reader, alloc, std.Io.Dir.max_path_bytes);
    errdefer mem_utils.free(alloc, workspace_root);
    try expectKey(&json_reader, alloc, "created_at_ms");
    const created_at_ms = try readI64(&json_reader, alloc);
    try expectKey(&json_reader, alloc, "updated_at_ms");
    const updated_at_ms = try readI64(&json_reader, alloc);
    try expectKey(&json_reader, alloc, "conversation_language");
    const language_raw = try readStringOwned(&json_reader, alloc, session.ConversationLanguage.max_len);
    defer mem_utils.free(alloc, language_raw);
    const conversation_language = try parseConversationLanguage(language_raw);

    try expectKey(&json_reader, alloc, "preferences");
    var preferences = preferences: {
        var buffer: [8 * 1024]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const value = std.json.Value.jsonParse(fixed.allocator(), &json_reader, .{
            .max_value_len = 1024,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.InvalidSessionFormat,
            else => return err,
        };
        break :preferences try parse_preferences(alloc, value);
    };
    errdefer preferences.deinit(alloc);

    const history = try decodeHistory(alloc, &json_reader, limits);
    errdefer session.freeHistoryTurnSlice(alloc, history);
    var tail = try decodeStateTail(alloc, &json_reader, limits);
    errdefer tail.deinit(alloc);
    const state = DurableSessionState{
        .id = id,
        .origin_workspace_root = origin_workspace_root,
        .workspace_root = workspace_root,
        .created_at_ms = created_at_ms,
        .updated_at_ms = updated_at_ms,
        .conversation_language = conversation_language,
        .preferences = preferences,
        .history = history,
        .context_history_start = tail.context_history_start,
        .total_input_tokens = tail.total_input_tokens,
        .total_output_tokens = tail.total_output_tokens,
        .permission_state = tail.permission_state,
        .last_subagent_work_id = tail.last_subagent_work_id,
        .subagent_child = tail.subagent_child,
        .usage = tail.usage,
        .recovery_checkpoint = tail.recovery_checkpoint,
    };
    try validateState(state);
    return state;
}

pub fn parseRecoveryCheckpoint(alloc: Allocator, value: std.json.Value) !RecoveryCheckpoint {
    const raw_object = try requireObject(value);
    if (try requireU64(raw_object, "version") != 2) return error.InvalidDurableField;
    var keys: [17][]const u8 = undefined;
    const required = [_][]const u8{
        "version",   "turn_id",             "user",      "assistant_source",      "execution",                  "cause",                   "action", "tool_state",
        "authority", "requested_fast_mode", "fast_mode", "max_provider_attempts", "consumed_provider_attempts", "outstanding_reservation",
    };
    @memcpy(keys[0..required.len], &required);
    var count: usize = required.len;
    for ([_][]const u8{ "skill_bindings", "skill_ambiguities", "skill_selection_captured" }) |key| {
        if (raw_object.contains(key)) {
            keys[count] = key;
            count += 1;
        }
    }
    const object = try exactObject(value, keys[0..count]);
    const user = try parseUserTurn(alloc, object.get("user") orelse return error.InvalidSessionFormat);
    errdefer session.freeUserTurn(alloc, user);
    const assistant_source = try parseDurableBytes(alloc, object.get("assistant_source") orelse return error.InvalidSessionFormat);
    errdefer mem_utils.free(alloc, assistant_source);
    const execution = try parseExecutionMemory(alloc, object.get("execution") orelse return error.InvalidSessionFormat);
    errdefer session.freeExecutionMemory(alloc, execution);
    const authority = try parseTurnAuthority(alloc, object.get("authority") orelse return error.InvalidSessionFormat);
    errdefer {
        var owned_authority = authority;
        owned_authority.deinit(alloc);
    }
    const max_provider_attempts = std.math.cast(usize, try requireU64(object, "max_provider_attempts")) orelse
        return error.InvalidDurableField;
    const consumed_provider_attempts = std.math.cast(usize, try requireU64(object, "consumed_provider_attempts")) orelse
        return error.InvalidDurableField;
    const skill_bindings: []RecoverySkillBinding = if (object.get("skill_bindings")) |bindings| try parseRecoverySkillBindings(alloc, bindings) else &.{};
    errdefer freeRecoverySkillBindings(alloc, skill_bindings);
    const skill_ambiguities = if (object.get("skill_ambiguities")) |names| try parseSkillNames(alloc, names) else &.{};
    errdefer freeSkillNames(alloc, skill_ambiguities);
    return .{
        .version = 2,
        .turn_id = try requireU64(object, "turn_id"),
        .user = user,
        .assistant_source = assistant_source,
        .execution = execution,
        .cause = std.meta.stringToEnum(types.ModelRecoveryCause, try requireString(object, "cause")) orelse
            return error.InvalidDurableField,
        .action = std.meta.stringToEnum(types.ModelRecoveryAction, try requireString(object, "action")) orelse
            return error.InvalidDurableField,
        .tool_state = std.meta.stringToEnum(RecoveryToolState, try requireString(object, "tool_state")) orelse
            return error.InvalidDurableField,
        .authority = authority,
        .requested_fast_mode = try requireBool(object, "requested_fast_mode"),
        .fast_mode = try requireBool(object, "fast_mode"),
        .max_provider_attempts = max_provider_attempts,
        .consumed_provider_attempts = consumed_provider_attempts,
        .outstanding_reservation = try requireBool(object, "outstanding_reservation"),
        .skill_bindings = skill_bindings,
        .skill_ambiguities = skill_ambiguities,
        .skill_selection_captured = if (object.contains("skill_selection_captured")) try requireBool(object, "skill_selection_captured") else false,
    };
}

fn parseTurnAuthority(alloc: Allocator, value: std.json.Value) !TurnAuthority {
    const object = try exactObject(value, &.{
        "provider",
        "model",
        "credential_source",
        "credential_identity",
    });
    const provider = model_provider.parse_saved(object.get("provider").?) catch return error.InvalidDurableField;
    const model = try parseDurableBytes(alloc, object.get("model").?);
    errdefer mem_utils.free(alloc, model);
    const credential_source = switch (object.get("credential_source").?) {
        .null => null,
        .string => |text| types.parseRuntimeCredentialSource(text) orelse return error.InvalidDurableField,
        else => return error.InvalidDurableField,
    };
    const credential_identity = switch (object.get("credential_identity").?) {
        .null => null,
        .string => |hex| identity: {
            var bytes: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
            _ = std.fmt.hexToBytes(&bytes, hex) catch return error.InvalidDurableField;
            const canonical = std.fmt.bytesToHex(bytes, .lower);
            if (!std.mem.eql(u8, &canonical, hex)) return error.InvalidDurableField;
            break :identity credential_authority.Identity{ .bytes = bytes };
        },
        else => return error.InvalidDurableField,
    };
    if (credential_identity != null and credential_source == null) {
        return error.InvalidDurableField;
    }
    return .{
        .provider = provider,
        .model = model,
        .credential_source = credential_source,
        .credential_identity = credential_identity,
    };
}

fn writeUserTurn(writer: *std.Io.Writer, user: session.UserTurn) !void {
    try writer.writeAll("{\"text\":");
    try writeDurableBytes(writer, user.text);
    try writer.writeAll(",\"images\":");
    try writeImageAttachments(writer, user.images);
    if (user.skills.len != 0) {
        try validateSkillNames(user.skills);
        try writer.writeAll(",\"skills\":");
        try std.json.Stringify.value(user.skills, .{}, writer);
    }
    if (user.presentation_id) |id| {
        if (types.ConversationIdentity.invalidReason(id) != null) return error.InvalidSessionFormat;
        try writer.writeAll(",\"presentation_id\":");
        try writeJsonString(writer, id);
    }
    if (user.root_turn_id) |id| {
        if (id == 0) return error.InvalidSessionFormat;
        try writer.print(",\"root_turn_id\":{d}", .{id});
    }
    if (user.continuation) try writer.writeAll(",\"continuation\":true");
    if (user.host_continuation) try writer.writeAll(",\"host_continuation\":true");
    if (user.work_id) |work_id| {
        try writer.writeAll(",\"work_id\":");
        try writeJsonString(writer, work_id);
    }
    if (user.runtime_context) |context| {
        try writer.writeAll(",\"runtime_context\":");
        try writeJsonString(writer, context);
    }
    if (user.correction) |correction| {
        try writer.writeAll(",\"correction\":{\"original\":");
        try writeDurableBytes(writer, correction.original);
        try writer.writeAll(",\"edits\":[");
        for (correction.edits, 0..) |edit, index| {
            if (index > 0) try writer.writeByte(',');
            try writer.writeAll("{\"from\":");
            try writeDurableBytes(writer, edit.from);
            try writer.writeAll(",\"to\":");
            try writeDurableBytes(writer, edit.to);
            try writer.writeByte('}');
        }
        try writer.writeAll("]}");
    }
    try writer.writeByte('}');
}

fn historyTurnRuntimeContext(turn: session.HistoryTurn) ?[]const u8 {
    return switch (turn) {
        .assistant => |entry| entry.user.runtime_context,
        .interrupted => |entry| entry.user.runtime_context,
        .compacted_summary => null,
    };
}

fn validateRuntimeContext(context: []const u8) error{InvalidSessionFormat}!void {
    if (context.len == 0 or !std.unicode.utf8ValidateSlice(context)) return error.InvalidSessionFormat;
}

fn writeImageAttachments(writer: *std.Io.Writer, images: []const session.ImageAttachment) !void {
    try writer.writeByte('[');
    for (images, 0..) |image, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.print("{{\"id\":{d},\"path\":", .{image.id});
        try writeDurableBytes(writer, image.path);
        try writer.writeAll(",\"media_type\":");
        try writeDurableBytes(writer, image.media_type);
        try writer.writeAll(",\"snapshot_path\":");
        try writeSnapshotLocator(writer, image.snapshot_path);
        try writer.writeAll(",\"snapshot_sha256\":");
        try writeOptionalDurableBytes(writer, image.snapshot_sha256);
        // Inline image bytes appear only for sessions without a filesystem
        // snapshot backend, so durable sessions keep their exact format.
        if (image.inline_data) |inline_data| {
            try writer.writeAll(",\"inline_data\":");
            try writeDurableBytes(writer, inline_data);
        }
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

fn writeSnapshotLocator(writer: *std.Io.Writer, value: ?[]const u8) !void {
    const path = value orelse {
        try writer.writeAll("null");
        return;
    };
    var locator_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const locator = try session.projectSnapshotLocator(&locator_buffer, path);
    try writeDurableBytes(writer, locator);
}

pub const ExecutionMemoryJsonFormat = enum {
    durable,
    presentation,
};

pub noinline fn writeExecutionMemoryJson(
    writer: *std.Io.Writer,
    execution: session.ExecutionMemory,
    format: ExecutionMemoryJsonFormat,
) !void {
    const durable_prefix = if (execution.provider_error != null)
        "{\"schema_version\":14,\"tool_steps\":["
    else if (execution.cot_reviews.len > 0)
        "{\"schema_version\":13,\"tool_steps\":["
    else if (execution.conversation_pins != null)
        "{\"schema_version\":12,\"tool_steps\":["
    else
        "{\"schema_version\":11,\"tool_steps\":[";
    try writer.writeAll(if (format == .durable) durable_prefix else "{\"schema_version\":3,\"tool_steps\":[");
    for (execution.tool_steps, 0..) |step, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"assistant\":");
        try writeOptionalExecutionBytes(writer, step.assistant, format);
        if (step.created_at_ms) |timestamp| {
            if (timestamp <= 0) return error.InvalidDurableField;
            try writer.print(",\"created_at_ms\":{d}", .{timestamp});
        }
        if (step.assistant_created_at_ms) |timestamp| {
            if (timestamp <= 0) return error.InvalidDurableField;
            try writer.print(",\"assistant_created_at_ms\":{d}", .{timestamp});
        }
        if (format == .durable) {
            try writer.writeAll(",\"provider_replay\":");
            try std.json.Stringify.value(step.provider_replay, .{}, writer);
        }
        try writer.writeAll(",\"tool_calls\":[");
        for (step.tool_calls, 0..) |tool_call, call_index| {
            if (call_index > 0) try writer.writeByte(',');
            try writeExecutionToolCall(writer, tool_call, format);
        }
        try writer.writeAll("],\"tool_results\":[");
        for (step.tool_results, 0..) |result, result_index| {
            if (result_index > 0) try writer.writeByte(',');
            try writeExecutionToolResult(writer, result, format);
        }
        try writer.writeAll("]}");
    }
    try writer.writeAll("],\"files\":[");
    for (execution.files, 0..) |file, i| {
        if (i > 0) try writer.writeByte(',');
        try writeExecutionFileEvidence(writer, file, format);
    }
    try writer.writeAll("],\"steering\":[");
    for (execution.steering, 0..) |steering, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"text\":");
        try writeExecutionBytes(writer, steering.text, format);
        try writer.writeAll(",\"assistant_prefix\":");
        try writeOptionalExecutionBytes(writer, steering.assistant_prefix, format);
        if (steering.created_at_ms) |timestamp| {
            if (timestamp <= 0) return error.InvalidDurableField;
            try writer.print(",\"created_at_ms\":{d}", .{timestamp});
        }
        if (steering.assistant_prefix_created_at_ms) |timestamp| {
            if (timestamp <= 0) return error.InvalidDurableField;
            try writer.print(",\"assistant_prefix_created_at_ms\":{d}", .{timestamp});
        }
        try writer.print(",\"after_tool_step_count\":{d}", .{steering.after_tool_step_count});
        if (steering.delivery != .plain) try writer.print(",\"delivery\":\"{s}\"", .{@tagName(steering.delivery)});
        // Omit absent provenance so legacy unmarked steering keeps its shape.
        if (steering.root_user_authority and steering.host_reminder != null) return error.InvalidDurableField;
        if (format == .durable and steering.root_user_authority) try writer.writeAll(",\"root_user_authority\":true");
        if (format == .durable) if (steering.host_reminder) |meta| {
            try writer.print(",\"host_reminder\":{{\"kind\":\"{s}\",\"id\":", .{@tagName(meta.kind)});
            try writeDurableBytes(writer, meta.id);
            try writer.writeByte('}');
        };
        if (steering.host_reminder_notice) |notice| {
            if (steering.host_reminder == null) return error.InvalidDurableField;
            try writer.writeAll(",\"host_reminder_notice\":");
            try writeExecutionBytes(writer, notice, format);
        }
        try writer.writeByte('}');
    }
    if (format == .durable) {
        try writer.writeAll("],\"turn_summary\":");
        if (execution.turn_summary) |summary| {
            try writeTurnSummary(writer, summary);
        } else {
            try writer.writeAll("null");
        }
    } else {
        try writer.writeByte(']');
    }
    if (execution.conversation_pins != null or (format == .durable and (execution.cot_reviews.len > 0 or execution.provider_error != null))) {
        try writer.writeAll(",\"conversation_pins\":");
        try std.json.Stringify.value(execution.conversation_pins, .{}, writer);
    }
    if (execution.cot_reviews.len > 0 or (format == .durable and execution.provider_error != null)) {
        try writer.writeAll(",\"cot_reviews\":");
        for (execution.cot_reviews) |item| try validatePersistedCotReview(item, execution.tool_steps.len);
        try std.json.Stringify.value(execution.cot_reviews, .{}, writer);
    }
    if (format == .durable) if (execution.provider_error) |message| {
        try writer.writeAll(",\"provider_error\":");
        try std.json.Stringify.value(message, .{}, writer);
    };
    try writer.writeByte('}');
}

fn hasDurableExecutionMemory(execution: session.ExecutionMemory) bool {
    return !execution.isEmpty() or execution.turn_summary != null or execution.conversation_pins != null or execution.provider_error != null;
}

fn writeTurnSummary(writer: *std.Io.Writer, summary: types.TurnSummary) !void {
    try writer.print(
        "{{\"started_at_ms\":{d},\"completed_at_ms\":{d},\"thinking_duration_ms\":{d},\"turn_duration_ms\":{d},\"token_progress\":{{\"input_tokens\":{d},\"output_tokens\":{d},\"input_exact\":{s},\"output_exact\":{s}",
        .{
            summary.started_at_ms,
            summary.completed_at_ms,
            summary.thinking_duration_ms,
            summary.turn_duration_ms,
            summary.token_progress.input_tokens,
            summary.token_progress.output_tokens,
            if (summary.token_progress.input_exact) "true" else "false",
            if (summary.token_progress.output_exact) "true" else "false",
        },
    );
    // Unreported cache counts are omitted so summaries without them keep their bytes.
    if (summary.token_progress.cache_read_tokens) |tokens| {
        try writer.print(",\"cache_read_tokens\":{d}", .{tokens});
    }
    if (summary.token_progress.cache_write_tokens) |tokens| {
        try writer.print(",\"cache_write_tokens\":{d}", .{tokens});
    }
    try writer.writeAll("}}");
}

fn writeExecutionBytes(
    writer: *std.Io.Writer,
    bytes: []const u8,
    format: ExecutionMemoryJsonFormat,
) !void {
    if (format == .durable) {
        try writeDurableBytes(writer, bytes);
    } else {
        try writeJsonString(writer, bytes);
    }
}

fn writeOptionalExecutionBytes(
    writer: *std.Io.Writer,
    value: ?[]const u8,
    format: ExecutionMemoryJsonFormat,
) !void {
    if (value) |bytes| {
        try writeExecutionBytes(writer, bytes, format);
    } else {
        try writer.writeAll("null");
    }
}

fn writeExecutionToolCall(
    writer: *std.Io.Writer,
    tool_call: session.ToolCall,
    format: ExecutionMemoryJsonFormat,
) !void {
    try writer.writeAll("{\"id\":");
    try writeExecutionBytes(writer, tool_call.id, format);
    try writer.writeAll(",\"name\":");
    try writeExecutionBytes(writer, tool_call.name, format);
    try writer.writeAll(",\"arguments_json\":");
    try writeExecutionBytes(writer, tool_call.arguments_json, format);
    try writer.writeAll(",\"provider_result\":");
    try writeOptionalExecutionBytes(writer, tool_call.provider_result, format);
    if (tool_call.native) |native| {
        try writer.writeAll(",\"native\":{\"kind\":");
        try writeJsonString(writer, @tagName(native.kind));
        try writer.writeAll(",\"raw_json\":");
        try writeExecutionBytes(writer, native.raw_json, format);
        try writer.writeByte('}');
    }
    if (tool_call.code_origin) |origin| {
        try writer.writeAll(",\"code_origin\":");
        try std.json.Stringify.value(origin, .{}, writer);
    }
    try writer.writeByte('}');
}

fn writeExecutionToolResult(
    writer: *std.Io.Writer,
    result: session.PersistedToolResult,
    format: ExecutionMemoryJsonFormat,
) !void {
    if (format == .durable and
        result.review_feedback and
        (result.status != .failure or result.provider_native))
    {
        return error.InvalidSessionFormat;
    }
    try writer.writeAll("{\"tool_call_id\":");
    try writeExecutionBytes(writer, result.tool_call_id, format);
    try writer.writeAll(",\"tool_name\":");
    try writeExecutionBytes(writer, result.tool_name, format);
    try writer.writeAll(",\"status\":");
    try writeJsonString(writer, @tagName(result.status));
    try writer.writeAll(",\"output\":");
    try writeExecutionBytes(writer, result.output, format);
    if (format == .durable or result.output_handle != null) {
        try writer.writeAll(",\"output_handle\":");
        try writeOptionalExecutionBytes(writer, result.output_handle, format);
    }
    if (format == .durable or result.preview != null) {
        try writer.writeAll(",\"preview\":");
        try writeOptionalExecutionBytes(writer, result.preview, format);
    }
    try writer.print(
        ",\"output_bytes\":{d},\"stored_output_bytes\":{d},\"truncated\":{s},\"provider_native\":{s}",
        .{
            result.output_bytes,
            result.stored_output_bytes,
            if (result.truncated) "true" else "false",
            if (result.provider_native) "true" else "false",
        },
    );
    if (format == .durable) {
        try writer.print(",\"review_feedback\":{s}", .{if (result.review_feedback) "true" else "false"});
    }
    if (result.native) |native| {
        try writer.writeAll(",\"native\":{\"kind\":");
        try writeJsonString(writer, @tagName(native.kind));
        try writer.writeAll(",\"acknowledged_safety_checks_json\":");
        try writeOptionalExecutionBytes(writer, native.acknowledged_safety_checks_json, format);
        try writer.writeByte('}');
    }
    try writer.print(",\"created_at_ms\":{d}", .{result.created_at_ms});
    try writer.writeAll(",\"permission_feedback\":[");
    for (result.permission_feedback, 0..) |feedback, i| {
        if (i > 0) try writer.writeByte(',');
        try writeExecutionBytes(writer, feedback, format);
    }
    if (result.committed_file_presentation) |presentation| {
        try writer.writeAll("],\"committed_file_presentation\":");
        try writeExecutionFilePresentation(writer, presentation, format);
    } else if (format == .durable) {
        try writer.writeAll("],\"committed_file_presentation\":null");
    } else {
        try writer.writeByte(']');
    }
    if (format == .durable) {
        try writer.writeAll(",\"command_output_replay\":");
        try writeOptionalCommandOutputReplay(writer, result.command_output_replay);
        try writer.writeAll(",\"command_process_presentation\":");
        try writeOptionalCommandProcessPresentation(
            writer,
            result.command_process_presentation,
        );
        try writer.writeAll(",\"terminal_action_presentation\":");
        try writeOptionalTerminalActionPresentation(
            writer,
            result.terminal_action_presentation,
        );
        if (result.tool_image_handle) |handle| {
            try writer.writeAll(",\"tool_image_handle\":");
            try writeDurableBytes(writer, handle);
        } else if (result.tool_images.len > 0) {
            try writer.writeAll(",\"tool_images\":[");
            for (result.tool_images, 0..) |image, index| {
                if (index > 0) try writer.writeByte(',');
                try writer.writeAll("{\"type\":\"image\",\"mimeType\":");
                try std.json.Stringify.value(image.mime_type, .{}, writer);
                try writer.writeAll(",\"data\":");
                try std.json.Stringify.value(image.data, .{}, writer);
                if (image.machine) |machine| {
                    try writer.writeAll(",\"machine\":");
                    try std.json.Stringify.value(machine, .{}, writer);
                }
                try writer.writeByte('}');
            }
            try writer.writeByte(']');
        }
    }
    try writer.writeByte('}');
}

fn writeCancelledCommandPresentation(
    writer: *std.Io.Writer,
    presentation: session.CancelledCommandPresentation,
) !void {
    try writer.writeAll("{\"output_replay\":");
    try writeOptionalCommandOutputReplay(writer, presentation.output_replay);
    try writer.writeAll(",\"command_artifact_handle\":");
    try writeOptionalDurableBytes(writer, presentation.command_artifact_handle);
    try writer.writeByte('}');
}

fn parseCancelledCommandPresentation(
    alloc: Allocator,
    value: std.json.Value,
) !session.CancelledCommandPresentation {
    const object = try exactObject(value, &.{
        "output_replay",
        "command_artifact_handle",
    });
    const output_replay = try parseOptionalCommandOutputReplay(
        alloc,
        object.get("output_replay") orelse return error.InvalidSessionFormat,
    );
    errdefer if (output_replay) |replay| types.freeCommandOutputReplay(alloc, replay);
    return .{
        .output_replay = output_replay,
        .command_artifact_handle = try parseOptionalDurableBytes(
            alloc,
            object.get("command_artifact_handle") orelse return error.InvalidSessionFormat,
        ),
    };
}

fn writeOptionalCommandOutputReplay(
    writer: *std.Io.Writer,
    replay: ?types.CommandOutputReplay,
) !void {
    const value = replay orelse {
        try writer.writeAll("null");
        return;
    };
    switch (value) {
        .available => |descriptor| {
            try writer.writeAll("{\"kind\":\"available\",\"handle\":");
            try writeDurableBytes(writer, descriptor.handle);
            try writer.print(",\"framed_bytes\":{d}}}", .{descriptor.framed_bytes});
        },
        .unavailable => try writer.writeAll("{\"kind\":\"unavailable\"}"),
    }
}

fn writeOptionalCommandProcessPresentation(
    writer: *std.Io.Writer,
    presentation: ?types.CommandProcessPresentation,
) !void {
    const value = presentation orelse {
        try writer.writeAll("null");
        return;
    };
    switch (value) {
        .exit_code => |exit_code| try writer.print(
            "{{\"kind\":\"exit_code\",\"value\":{d}}}",
            .{exit_code},
        ),
        .signal => |signal| try writer.print(
            "{{\"kind\":\"signal\",\"value\":{d}}}",
            .{signal},
        ),
        .timed_out => try writer.writeAll("{\"kind\":\"timed_out\",\"value\":null}"),
        .output_capture_failed => try writer.writeAll("{\"kind\":\"output_capture_failed\",\"value\":null}"),
    }
}

fn writeOptionalTerminalActionPresentation(
    writer: *std.Io.Writer,
    presentation: ?types.TerminalActionPresentation,
) !void {
    const value = presentation orelse {
        try writer.writeAll("null");
        return;
    };
    switch (value) {
        .returned => |returned| {
            try writer.writeAll("{\"kind\":\"returned\",\"outcome\":");
            try writeTerminalReturnPresentation(writer, returned);
            try writer.writeByte('}');
        },
        .failed => |failed| {
            try writer.writeAll("{\"kind\":\"failed\",\"code\":");
            try writeJsonString(writer, @tagName(failed));
            try writer.writeByte('}');
        },
    }
}

fn writeTerminalReturnPresentation(
    writer: *std.Io.Writer,
    outcome: types.TerminalReturnPresentation,
) !void {
    switch (outcome) {
        .started, .condition_met, .safety_ceiling, .cancelled => {
            try writer.writeAll("{\"kind\":");
            try writeJsonString(writer, @tagName(outcome));
            try writer.writeAll(",\"value\":null}");
        },
        .exited => |code| try writer.print(
            "{{\"kind\":\"exited\",\"value\":{d}}}",
            .{code},
        ),
        .signal => |signal| try writer.print(
            "{{\"kind\":\"signal\",\"value\":{d}}}",
            .{signal},
        ),
    }
}

fn writeExecutionFilePresentation(
    writer: *std.Io.Writer,
    presentation: types.CommittedFilePresentation,
    format: ExecutionMemoryJsonFormat,
) !void {
    if (!types.committedFilePresentationContentSourceValid(presentation)) {
        return error.InvalidSessionFormat;
    }
    try writer.writeAll("{\"path\":");
    try writeExecutionBytes(writer, presentation.path, format);
    try writer.writeAll(",\"kind\":");
    try writeJsonString(writer, @tagName(presentation.kind));
    try writer.writeAll(",\"lines\":[");
    for (presentation.lines, 0..) |line, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"kind\":");
        try writeJsonString(writer, @tagName(line.kind));
        try writer.writeAll(",\"old_line\":");
        try writeOptionalU32(writer, line.old_line);
        try writer.writeAll(",\"new_line\":");
        try writeOptionalU32(writer, line.new_line);
        try writer.writeAll(",\"text\":");
        try writeExecutionBytes(writer, line.text, format);
        try writer.writeByte('}');
    }
    try writer.print(
        "],\"additions\":{d},\"deletions\":{d},\"truncated\":{s},\"previous_content\":",
        .{
            presentation.additions,
            presentation.deletions,
            if (presentation.truncated) "true" else "false",
        },
    );
    try writeOptionalExecutionBytes(writer, presentation.previous_content, format);
    try writer.writeAll(",\"after_content\":");
    try writeOptionalExecutionBytes(writer, presentation.after_content, format);
    try writer.writeAll(",\"lifecycle_id\":");
    if (presentation.lifecycle_id) |lifecycle_id| {
        try writer.print("{{\"turn_id\":{d},\"call_id\":", .{lifecycle_id.turn_id});
        try writeExecutionBytes(writer, lifecycle_id.call_id, format);
        try writer.writeByte('}');
    } else {
        try writer.writeAll("null");
    }
    // Durable records omit an absent handle for compatibility with the
    // shipped 9-key shape. Presentation JSON always includes the key.
    if (presentation.content_handle) |handle| {
        try writer.writeAll(",\"content_handle\":");
        try writeExecutionBytes(writer, handle, format);
    } else if (format == .presentation) {
        try writer.writeAll(",\"content_handle\":null");
    }
    try writer.writeByte('}');
}

fn writeExecutionFileEvidence(
    writer: *std.Io.Writer,
    file: session.FileEvidence,
    format: ExecutionMemoryJsonFormat,
) !void {
    try writer.writeAll("{\"path\":");
    try writeExecutionBytes(writer, file.path, format);
    try writer.writeAll(",\"new_path\":");
    try writeOptionalExecutionBytes(writer, file.new_path, format);
    try writer.writeAll(",\"tool_call_id\":");
    try writeExecutionBytes(writer, file.tool_call_id, format);
    try writer.writeAll(",\"tool_name\":");
    try writeExecutionBytes(writer, file.tool_name, format);
    try writer.writeAll(",\"action\":");
    try writeJsonString(writer, @tagName(file.action));
    try writer.writeAll(",\"status\":");
    try writeJsonString(writer, @tagName(file.status));
    try writer.print(",\"model_view_covers_full_file\":{s},\"stale\":{s}", .{
        if (file.model_view_covers_full_file) "true" else "false",
        if (file.stale) "true" else "false",
    });
    try writer.writeByte('}');
}

fn parseUserTurn(alloc: Allocator, value: std.json.Value) !session.UserTurn {
    const source = try requireObject(value);
    const has_work_id = source.get("work_id") != null;
    const has_runtime_context = source.get("runtime_context") != null;
    const has_correction = source.get("correction") != null;
    const has_host_continuation = source.get("host_continuation") != null;
    const has_continuation = source.get("continuation") != null;
    const has_skills = source.get("skills") != null;
    const has_presentation_id = source.get("presentation_id") != null;
    const has_root_turn_id = source.get("root_turn_id") != null;
    var keys_buffer: [10][]const u8 = .{ "text", "images", undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined };
    var key_count: usize = 2;
    if (has_work_id) {
        keys_buffer[key_count] = "work_id";
        key_count += 1;
    }
    if (has_runtime_context) {
        keys_buffer[key_count] = "runtime_context";
        key_count += 1;
    }
    if (has_correction) {
        keys_buffer[key_count] = "correction";
        key_count += 1;
    }
    if (has_host_continuation) {
        keys_buffer[key_count] = "host_continuation";
        key_count += 1;
    }
    if (has_continuation) {
        keys_buffer[key_count] = "continuation";
        key_count += 1;
    }
    if (has_skills) {
        keys_buffer[key_count] = "skills";
        key_count += 1;
    }
    if (has_presentation_id) {
        keys_buffer[key_count] = "presentation_id";
        key_count += 1;
    }
    if (has_root_turn_id) {
        keys_buffer[key_count] = "root_turn_id";
        key_count += 1;
    }
    const object = try exactObject(value, keys_buffer[0..key_count]);
    const host_continuation = if (has_host_continuation) try requireBool(object, "host_continuation") else false;
    const continuation = if (has_continuation) try requireBool(object, "continuation") else false;
    const root_turn_id = if (has_root_turn_id) try requireU64(object, "root_turn_id") else null;
    if (root_turn_id == 0) return error.InvalidSessionFormat;
    const text = try parseRequiredDurableBytes(alloc, object, "text");
    errdefer mem_utils.free(alloc, text);
    const skills = if (has_skills) try parseSkillNames(alloc, object.get("skills").?) else &.{};
    errdefer freeSkillNames(alloc, skills);
    const presentation_id = if (has_presentation_id) blk: {
        const id = try requireString(object, "presentation_id");
        if (types.ConversationIdentity.invalidReason(id) != null) return error.InvalidSessionFormat;
        break :blk try mem_utils.dupe(alloc, id);
    } else null;
    errdefer if (presentation_id) |id| mem_utils.free(alloc, id);
    const work_id = if (has_work_id)
        try mem_utils.dupe(alloc, try requireString(object, "work_id"))
    else
        null;
    errdefer if (work_id) |id| mem_utils.free(alloc, id);
    if (work_id) |id| session.validateWorkId(id) catch return error.InvalidSessionFormat;
    const runtime_context = if (has_runtime_context) blk: {
        const context = try requireString(object, "runtime_context");
        try validateRuntimeContext(context);
        break :blk try mem_utils.dupe(alloc, context);
    } else null;
    errdefer if (runtime_context) |context| mem_utils.free(alloc, context);
    const correction = if (has_correction) try parsePromptCorrection(alloc, object.get("correction").?) else null;
    errdefer if (correction) |owned| types.freePromptCorrection(alloc, owned);
    const images = try parseImageAttachments(alloc, object.get("images") orelse return error.InvalidSessionFormat);
    return .{ .text = text, .images = images, .skills = skills, .presentation_id = presentation_id, .root_turn_id = root_turn_id, .continuation = continuation, .host_continuation = host_continuation, .work_id = work_id, .runtime_context = runtime_context, .correction = correction };
}

/// Caller owns the result; free with `types.freePromptCorrection`.
fn parsePromptCorrection(alloc: Allocator, value: std.json.Value) !types.PromptCorrection {
    const object = try exactObject(value, &.{ "original", "edits" });
    const edits_value = object.get("edits").?;
    if (edits_value != .array or edits_value.array.items.len > types.PromptCorrection.max_edits) return error.InvalidSessionFormat;
    const original = try parseRequiredDurableBytes(alloc, object, "original");
    errdefer mem_utils.free(alloc, original);
    if (original.len == 0) return error.InvalidSessionFormat;
    const edits = try alloc.alloc(types.PromptEdit, edits_value.array.items.len);
    var filled: usize = 0;
    errdefer {
        for (edits[0..filled]) |edit| {
            mem_utils.free(alloc, edit.from);
            mem_utils.free(alloc, edit.to);
        }
        mem_utils.free(alloc, edits);
    }
    for (edits_value.array.items, edits) |item, *edit| {
        const edit_object = try exactObject(item, &.{ "from", "to" });
        const from = try parseRequiredDurableBytes(alloc, edit_object, "from");
        errdefer mem_utils.free(alloc, from);
        edit.* = .{ .from = from, .to = try parseRequiredDurableBytes(alloc, edit_object, "to") };
        filled += 1;
    }
    return .{ .original = original, .edits = edits };
}

fn parseImageAttachments(alloc: Allocator, images_value: std.json.Value) ![]session.ImageAttachment {
    if (images_value != .array) return error.InvalidSessionFormat;
    if (images_value.array.items.len == 0) return &.{};

    const images = try alloc.alloc(session.ImageAttachment, images_value.array.items.len);
    errdefer mem_utils.free(alloc, images);
    var parsed_count: usize = 0;
    errdefer {
        for (images[0..parsed_count]) |image| {
            types.freeImageAttachment(alloc, image);
        }
    }
    for (images_value.array.items, 0..) |image_value, i| {
        const image = try imageAttachmentObject(image_value);
        const path = try parseRequiredDurableBytes(alloc, image, "path");
        errdefer mem_utils.free(alloc, path);
        const media_type = try parseRequiredDurableBytes(alloc, image, "media_type");
        errdefer mem_utils.free(alloc, media_type);
        const snapshot_path = try parseOptionalDurableBytes(
            alloc,
            image.get("snapshot_path") orelse .null,
        );
        errdefer if (snapshot_path) |path_bytes| mem_utils.free(alloc, path_bytes);
        const snapshot_sha256 = try parseOptionalDurableBytes(
            alloc,
            image.get("snapshot_sha256") orelse .null,
        );
        errdefer if (snapshot_sha256) |sha256_bytes| mem_utils.free(alloc, sha256_bytes);
        const inline_data = try parseOptionalDurableBytes(
            alloc,
            image.get("inline_data") orelse .null,
        );
        errdefer if (inline_data) |inline_bytes| mem_utils.free(alloc, inline_bytes);
        if (inline_data) |inline_bytes| {
            // Inline images carry their own bytes: no snapshot file, but the
            // digest stays so request-time verification is unchanged.
            if (snapshot_path != null or snapshot_sha256 == null) return error.InvalidSessionFormat;
            try validateInlineImageBytes(inline_bytes, media_type);
        } else if ((snapshot_path == null) != (snapshot_sha256 == null)) return error.InvalidSessionFormat;
        images[i] = .{
            .id = try requireUsize(image, "id"),
            .path = path,
            .media_type = media_type,
            .snapshot_path = snapshot_path,
            .snapshot_sha256 = snapshot_sha256,
            .inline_data = inline_data,
        };
        parsed_count += 1;
    }
    return images;
}

fn imageAttachmentObject(value: std.json.Value) !std.json.ObjectMap {
    if (value != .object) return error.InvalidSessionFormat;
    var has_id = false;
    var has_path = false;
    var has_media_type = false;
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "id")) {
            has_id = true;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "path")) {
            has_path = true;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "media_type")) {
            has_media_type = true;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "snapshot_path") or
            std.mem.eql(u8, entry.key_ptr.*, "snapshot_sha256") or
            std.mem.eql(u8, entry.key_ptr.*, "inline_data"))
        {
            continue;
        } else {
            return error.InvalidSessionFormat;
        }
    }
    if (!has_id or !has_path or !has_media_type) return error.InvalidSessionFormat;
    return value.object;
}

/// Format-level validation for image bytes embedded in a checkpoint or host
/// session: bounded, non-empty, and sniffing to the declared media type.
/// Content integrity beyond the payload envelope is verified at request time
/// by `loadVerifiedSnapshot`.
fn validateInlineImageBytes(bytes: []const u8, media_type: []const u8) !void {
    if (bytes.len == 0 or bytes.len > image_attachments.max_image_bytes) {
        return error.InvalidSessionFormat;
    }
    const detected = image_data.detectMediaTypeFromBytes(bytes) orelse
        return error.InvalidSessionFormat;
    if (!std.mem.eql(u8, detected, media_type)) return error.InvalidSessionFormat;
}

fn parseExecutionMemory(alloc: Allocator, value: std.json.Value) !session.ExecutionMemory {
    const source = try requireObject(value);
    const schema_version = try requireU64(source, "schema_version");
    const object = switch (schema_version) {
        11 => try exactObject(value, &.{ "schema_version", "tool_steps", "files", "steering", "turn_summary" }),
        12 => try exactObject(value, &.{ "schema_version", "tool_steps", "files", "steering", "turn_summary", "conversation_pins" }),
        13 => try exactObject(value, &.{ "schema_version", "tool_steps", "files", "steering", "turn_summary", "conversation_pins", "cot_reviews" }),
        14 => try exactObject(value, &.{ "schema_version", "tool_steps", "files", "steering", "turn_summary", "conversation_pins", "cot_reviews", "provider_error" }),
        else => return error.InvalidSessionFormat,
    };
    const tool_steps = try parseToolSteps(
        alloc,
        object.get("tool_steps") orelse return error.InvalidSessionFormat,
    );
    errdefer session.freeExecutionMemory(alloc, .{ .tool_steps = tool_steps });
    const files = try parseFiles(alloc, object.get("files") orelse return error.InvalidSessionFormat);
    errdefer types.freeFileEvidenceSlice(alloc, files);
    const steering = try parsePersistedSteering(
        alloc,
        object.get("steering") orelse return error.InvalidSessionFormat,
        tool_steps.len,
    );
    errdefer types.freePersistedSteering(alloc, steering);
    const cot_reviews: []types.PersistedCotReview = if (schema_version >= 13) try parsePersistedCotReviews(alloc, object.get("cot_reviews").?, tool_steps.len) else &.{};
    errdefer types.freePersistedCotReviews(alloc, cot_reviews);
    const turn_summary = try parseOptionalTurnSummary(object.get("turn_summary").?);
    const provider_error = if (schema_version >= 14)
        try @import("../i18n/localized_text.zig").LocalizedText.jsonParseFromValue(alloc, object.get("provider_error").?, .{})
    else
        null;
    errdefer if (provider_error) |message| message.deinit(alloc);
    return .{
        .tool_steps = tool_steps,
        .files = files,
        .steering = steering,
        .cot_reviews = cot_reviews,
        .turn_summary = turn_summary,
        .provider_error = provider_error,
        .conversation_pins = if (schema_version >= 12) try parseConversationPins(alloc, object.get("conversation_pins")) else null,
    };
}

fn validatePersistedCotReview(item: types.PersistedCotReview, tool_step_count: usize) !void {
    if (item.after_tool_step_count > tool_step_count) return error.InvalidDurableField;
    if (item.created_at_ms) |timestamp| if (timestamp <= 0) return error.InvalidDurableField;
    for ([_]f64{ item.review.signals.conflict, item.review.signals.overthinking }) |signal| {
        if (!std.math.isFinite(signal) or signal < 0 or signal > 1) return error.InvalidDurableField;
    }
    for ([_][]const u8{ item.review.original_reasoning, item.review.revised_reasoning }) |text| {
        if (text.len == 0 or text.len > context_limits.emergency_ceiling_bytes or !std.unicode.utf8ValidateSlice(text)) return error.InvalidDurableField;
    }
    for (item.review.problems) |problem| for ([_][]const u8{ problem.quote, problem.evidence }) |text| {
        if (text.len == 0 or text.len > context_limits.emergency_ceiling_bytes or !std.unicode.utf8ValidateSlice(text)) return error.InvalidDurableField;
    };
}

pub fn parsePersistedCotReviews(alloc: Allocator, value: std.json.Value, tool_step_count: usize) ![]types.PersistedCotReview {
    var parsed = std.json.parseFromValue([]types.PersistedCotReview, alloc, value, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSessionFormat,
    };
    defer parsed.deinit();
    var prior: usize = 0;
    for (parsed.value) |item| {
        try validatePersistedCotReview(item, tool_step_count);
        if (item.after_tool_step_count < prior) return error.InvalidDurableField;
        prior = item.after_tool_step_count;
    }
    return types.dupePersistedCotReviews(alloc, parsed.value);
}

/// Both durable and presentation readers own an independently allocated value.
pub fn parseConversationPins(alloc: Allocator, value: ?std.json.Value) !?types.ConversationPins {
    const source = value orelse return null;
    if (source == .null) return null;
    var parsed = std.json.parseFromValue(types.ConversationPins, alloc, source, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSessionFormat,
    };
    defer parsed.deinit();
    parsed.value.validate(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSessionFormat,
    };
    return try parsed.value.dupe(alloc);
}

fn parsePersistedSteering(
    alloc: Allocator,
    value: std.json.Value,
    tool_step_count: usize,
) ![]types.PersistedSteering {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const steering = try alloc.alloc(types.PersistedSteering, value.array.items.len);
    errdefer mem_utils.free(alloc, steering);
    var parsed_count: usize = 0;
    errdefer for (steering[0..parsed_count]) |item| types.freePersistedSteeringItem(alloc, item);
    var prior_tool_step_count: usize = 0;
    for (value.array.items, 0..) |item, index| {
        const parsed = blk: {
            const has_reminder = if (item == .object) item.object.get("host_reminder") != null else false;
            const has_authority = if (item == .object) item.object.get("root_user_authority") != null else false;
            const has_delivery = if (item == .object) item.object.get("delivery") != null else false;
            var keys: [10][]const u8 = .{ "text", "assistant_prefix", "after_tool_step_count", undefined, undefined, undefined, undefined, undefined, undefined, undefined };
            var key_count: usize = 3;
            if (has_reminder) {
                keys[key_count] = "host_reminder";
                key_count += 1;
            }
            if (has_authority) {
                keys[key_count] = "root_user_authority";
                key_count += 1;
            }
            if (has_delivery) {
                keys[key_count] = "delivery";
                key_count += 1;
            }
            for ([_][]const u8{ "created_at_ms", "assistant_prefix_created_at_ms", "host_reminder_notice", "presentation_id" }) |key| {
                if (item == .object and item.object.contains(key)) {
                    keys[key_count] = key;
                    key_count += 1;
                }
            }
            const object = try exactObject(item, keys[0..key_count]);
            const root_user_authority = if (has_authority) try requireBool(object, "root_user_authority") else false;
            const delivery = if (has_delivery)
                std.meta.stringToEnum(types.SteeringDeliveryForm, try requireString(object, "delivery")) orelse return error.InvalidSessionFormat
            else
                .plain;
            if (root_user_authority and has_reminder) return error.InvalidSessionFormat;
            const after_tool_step_count = try requireUsize(object, "after_tool_step_count");
            if (after_tool_step_count > tool_step_count or
                (index > 0 and after_tool_step_count < prior_tool_step_count))
            {
                return error.InvalidSessionFormat;
            }
            const text = try parseDurableBytes(
                alloc,
                object.get("text") orelse return error.InvalidSessionFormat,
            );
            const assistant_prefix = parseOptionalDurableBytes(
                alloc,
                object.get("assistant_prefix") orelse return error.InvalidSessionFormat,
            ) catch |err| {
                mem_utils.free(alloc, text);
                return err;
            };
            errdefer if (assistant_prefix) |prefix| mem_utils.free(alloc, prefix);
            errdefer mem_utils.free(alloc, text);
            const presentation_id = if (object.get("presentation_id")) |_| identity: {
                const id = try requireString(object, "presentation_id");
                if (types.ConversationIdentity.invalidReason(id) != null) return error.InvalidSessionFormat;
                break :identity try mem_utils.dupe(alloc, id);
            } else null;
            errdefer if (presentation_id) |id| mem_utils.free(alloc, id);
            const created_at_ms = try parseOptionalEventTimestamp(object.get("created_at_ms"));
            const prefix_created_at_ms = try parseOptionalEventTimestamp(object.get("assistant_prefix_created_at_ms"));
            const notice = if (object.get("host_reminder_notice")) |notice_value| try parseDurableBytes(alloc, notice_value) else null;
            errdefer if (notice) |text_value| mem_utils.free(alloc, text_value);
            if (notice != null and !has_reminder) return error.InvalidSessionFormat;
            const host_reminder: ?types.HostReminderMeta = if (has_reminder) reminder: {
                const meta = try exactObject(object.get("host_reminder").?, &.{ "kind", "id" });
                const kind_value = meta.get("kind").?;
                if (kind_value != .string) return error.InvalidSessionFormat;
                const kind = std.meta.stringToEnum(types.HostReminderKind, kind_value.string) orelse
                    return error.InvalidSessionFormat;
                const id = try parseDurableBytes(alloc, meta.get("id").?);
                if (id.len == 0) {
                    mem_utils.free(alloc, id);
                    return error.InvalidSessionFormat;
                }
                break :reminder .{ .kind = kind, .id = id };
            } else null;
            break :blk types.PersistedSteering{
                .text = text,
                .presentation_id = presentation_id,
                .created_at_ms = created_at_ms,
                .assistant_prefix = assistant_prefix,
                .assistant_prefix_created_at_ms = prefix_created_at_ms,
                .after_tool_step_count = after_tool_step_count,
                .delivery = delivery,
                .root_user_authority = root_user_authority,
                .host_reminder = host_reminder,
                .host_reminder_notice = notice,
            };
        };
        steering[index] = parsed;
        parsed_count += 1;
        prior_tool_step_count = parsed.after_tool_step_count;
    }
    return steering;
}

fn parseOptionalEventTimestamp(value: ?std.json.Value) !?i64 {
    const timestamp = value orelse return null;
    if (timestamp == .null) return null;
    const parsed = switch (timestamp) {
        .integer => |number| number,
        .number_string => |number| std.fmt.parseInt(i64, number, 10) catch return error.InvalidSessionFormat,
        else => return error.InvalidSessionFormat,
    };
    if (parsed <= 0) return error.InvalidSessionFormat;
    return parsed;
}

fn parseOptionalTurnSummary(value: std.json.Value) !?types.TurnSummary {
    if (value == .null) return null;
    const object = try exactObject(value, &.{
        "started_at_ms",
        "completed_at_ms",
        "thinking_duration_ms",
        "turn_duration_ms",
        "token_progress",
    });
    const token_progress_value = object.get("token_progress") orelse return error.InvalidSessionFormat;
    const token_progress_source = try requireObject(token_progress_value);
    const has_cache_read = token_progress_source.get("cache_read_tokens") != null;
    const has_cache_write = token_progress_source.get("cache_write_tokens") != null;
    var token_progress_keys_buf = [_][]const u8{ "input_tokens", "output_tokens", "input_exact", "output_exact", "", "" };
    var token_progress_key_count: usize = 4;
    if (has_cache_read) {
        token_progress_keys_buf[token_progress_key_count] = "cache_read_tokens";
        token_progress_key_count += 1;
    }
    if (has_cache_write) {
        token_progress_keys_buf[token_progress_key_count] = "cache_write_tokens";
        token_progress_key_count += 1;
    }
    const token_progress = try exactObject(
        token_progress_value,
        token_progress_keys_buf[0..token_progress_key_count],
    );
    const summary = types.TurnSummary{
        .started_at_ms = try requireI64(object, "started_at_ms"),
        .completed_at_ms = try requireI64(object, "completed_at_ms"),
        .thinking_duration_ms = try requireU64(object, "thinking_duration_ms"),
        .turn_duration_ms = try requireU64(object, "turn_duration_ms"),
        .token_progress = .{
            .input_tokens = try requireU64(token_progress, "input_tokens"),
            .output_tokens = try requireU64(token_progress, "output_tokens"),
            .input_exact = try requireBool(token_progress, "input_exact"),
            .output_exact = try requireBool(token_progress, "output_exact"),
            .cache_read_tokens = if (has_cache_read) try requireU64(token_progress, "cache_read_tokens") else null,
            .cache_write_tokens = if (has_cache_write) try requireU64(token_progress, "cache_write_tokens") else null,
        },
    };
    if (summary.started_at_ms < 0 or
        summary.completed_at_ms < summary.started_at_ms)
    {
        return error.InvalidSessionFormat;
    }
    return summary;
}

fn parseToolSteps(
    alloc: Allocator,
    value: std.json.Value,
) ![]session.ToolExecutionStep {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const steps = try alloc.alloc(session.ToolExecutionStep, value.array.items.len);
    errdefer mem_utils.free(alloc, steps);
    var parsed_count: usize = 0;
    errdefer for (steps[0..parsed_count]) |step| {
        if (step.assistant) |assistant| mem_utils.free(alloc, assistant);
        if (step.provider_replay) |replay| types.freeProviderReplay(alloc, replay);
        session.freeToolCallSlice(alloc, step.tool_calls);
        session.freePersistedToolResults(alloc, step.tool_results);
    };
    for (value.array.items, 0..) |step_value, i| {
        var keys: [6][]const u8 = .{ "assistant", "tool_calls", "tool_results", "provider_replay", undefined, undefined };
        var key_count: usize = 4;
        if (step_value == .object and step_value.object.contains("assistant_created_at_ms")) {
            keys[key_count] = "assistant_created_at_ms";
            key_count += 1;
        }
        if (step_value == .object and step_value.object.contains("created_at_ms")) {
            keys[key_count] = "created_at_ms";
            key_count += 1;
        }
        const object = try exactObject(step_value, keys[0..key_count]);
        const assistant_created_at_ms = try parseOptionalEventTimestamp(object.get("assistant_created_at_ms"));
        const created_at_ms = try parseOptionalEventTimestamp(object.get("created_at_ms"));
        const assistant = try parseOptionalDurableBytes(alloc, object.get("assistant").?);
        errdefer if (assistant) |owned| mem_utils.free(alloc, owned);
        const tool_calls = try parseToolCalls(alloc, object.get("tool_calls").?);
        errdefer session.freeToolCallSlice(alloc, tool_calls);
        const tool_results = try parseToolResults(
            alloc,
            object.get("tool_results").?,
        );
        errdefer session.freePersistedToolResults(alloc, tool_results);
        try session.repairPersistedToolArguments(alloc, tool_calls, tool_results);
        const replay = try parseProviderReplay(alloc, object.get("provider_replay") orelse .null);
        steps[i] = .{
            .assistant = assistant,
            .created_at_ms = created_at_ms,
            .assistant_created_at_ms = assistant_created_at_ms,
            .provider_replay = replay,
            .tool_calls = tool_calls,
            .tool_results = tool_results,
        };
        parsed_count += 1;
    }
    return steps;
}

fn parseProviderReplay(alloc: Allocator, value: std.json.Value) !?types.ProviderReplay {
    if (value == .null) return null;
    const parsed = std.json.parseFromValue(types.ProviderReplay, alloc, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidSessionFormat,
    };
    defer parsed.deinit();
    const replay = parsed.value;
    if (types.ConversationIdentity.invalidReason(replay.source.model) != null or
        replay.parts_json.len == 0 or replay.parts_json.len > types.ProviderReplay.max_bytes or
        !std.unicode.utf8ValidateSlice(replay.parts_json)) return error.InvalidSessionFormat;
    return try types.dupeProviderReplay(alloc, replay);
}

fn parseToolCalls(alloc: Allocator, value: std.json.Value) ![]session.ToolCall {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const calls = try alloc.alloc(session.ToolCall, value.array.items.len);
    errdefer mem_utils.free(alloc, calls);
    var parsed_count: usize = 0;
    errdefer for (calls[0..parsed_count]) |call| session.freeToolCall(alloc, call);
    for (value.array.items, 0..) |call_value, i| {
        calls[i] = try parseToolCall(alloc, call_value);
        parsed_count += 1;
    }
    return calls;
}

fn parseToolCall(alloc: Allocator, value: std.json.Value) !session.ToolCall {
    const base_keys = [_][]const u8{ "id", "name", "arguments_json", "provider_result" };
    const raw = try requireObject(value);
    const object = if (raw.contains("native")) blk: {
        const native_keys = base_keys ++ [_][]const u8{"native"};
        break :blk if (raw.contains("code_origin"))
            try exactObject(value, &(native_keys ++ [_][]const u8{"code_origin"}))
        else
            try exactObject(value, &native_keys);
    } else if (raw.contains("code_origin"))
        try exactObject(value, &(base_keys ++ [_][]const u8{"code_origin"}))
    else
        try exactObject(value, &base_keys);
    const code_origin: ?types.CodeCallOrigin = if (object.get("code_origin")) |origin| blk: {
        const fields = try exactObject(origin, &.{ "action_id", "ordinal" });
        const id = try requireU64(fields, "action_id");
        const ordinal = std.math.cast(u32, try requireU64(fields, "ordinal")) orelse return error.InvalidDurableField;
        if (id == 0 or ordinal == 0 or ordinal > 64) return error.InvalidDurableField;
        if (object.get("provider_result").? != .null) return error.InvalidDurableField;
        break :blk .{ .action_id = id, .ordinal = ordinal };
    } else null;
    const id = try parseRequiredDurableBytes(alloc, object, "id");
    errdefer mem_utils.free(alloc, id);
    const name = try parseRequiredDurableBytes(alloc, object, "name");
    errdefer mem_utils.free(alloc, name);
    var arguments_json = try parseRequiredDurableBytes(alloc, object, "arguments_json");
    errdefer mem_utils.free(alloc, arguments_json);
    const argument_integrity = try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, arguments_json);
    if (argument_integrity == .malformed_json) {
        const safe_arguments = try mem_utils.dupe(alloc, "{}");
        mem_utils.free(alloc, arguments_json);
        arguments_json = safe_arguments;
    }
    const provider_result = try parseOptionalDurableBytes(
        alloc,
        object.get("provider_result") orelse return error.InvalidSessionFormat,
    );
    errdefer if (provider_result) |result| mem_utils.free(alloc, result);
    const native = try parseNativeToolCall(alloc, object.get("native") orelse .null);
    return .{
        .id = id,
        .name = name,
        .arguments_json = arguments_json,
        .argument_integrity = argument_integrity,
        .provider_result = provider_result,
        .native = native,
        .code_origin = code_origin,
    };
}

pub fn parseNativeToolCall(alloc: Allocator, value: std.json.Value) !?types.NativeToolCall {
    if (value == .null) return null;
    const object = try exactObject(value, &.{ "kind", "raw_json" });
    const kind = std.meta.stringToEnum(types.NativeComputerKind, try requireString(object, "kind")) orelse return error.InvalidSessionFormat;
    return .{ .kind = kind, .raw_json = try parseRequiredDurableBytes(alloc, object, "raw_json") };
}

pub fn parseNativeToolResult(alloc: Allocator, value: std.json.Value) !?types.NativeToolResult {
    if (value == .null) return null;
    const object = try exactObject(value, &.{ "kind", "acknowledged_safety_checks_json" });
    const kind = std.meta.stringToEnum(types.NativeComputerKind, try requireString(object, "kind")) orelse return error.InvalidSessionFormat;
    return .{ .kind = kind, .acknowledged_safety_checks_json = try parseOptionalDurableBytes(alloc, object.get("acknowledged_safety_checks_json").?) };
}

test "native computer durable call metadata golden" {
    const alloc = std.testing.allocator;
    for (std.meta.tags(types.NativeComputerKind)) |kind| {
        const call: types.ToolCall = .{ .id = "native/call:1", .name = "computer", .arguments_json = "{}", .native = .{ .kind = kind, .raw_json = " { \"call_id\": \"native/call:1\" }\n" } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeExecutionToolCall(&encoded.writer, call, .durable);
        const expected = try std.mem.concat(alloc, u8, &.{
            "{\"id\":\"native/call:1\",\"name\":\"computer\",\"arguments_json\":\"{}\",\"provider_result\":null,\"native\":{\"kind\":\"",
            @tagName(kind),
            "\",\"raw_json\":\" { \\\"call_id\\\": \\\"native/call:1\\\" }\\n\"}}",
        });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, encoded.written());
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const restored = try parseToolCall(alloc, parsed.value);
        defer types.freeToolCall(alloc, restored);
        try std.testing.expectEqual(kind, restored.native.?.kind);
        try std.testing.expectEqualStrings(call.native.?.raw_json, restored.native.?.raw_json);
        try std.testing.expectEqual(types.ToolExecutionProvenance.reirin_local, restored.provenance);
    }
}

test "native computer durable execution hydrates complete result metadata" {
    const alloc = std.testing.allocator;
    for (std.meta.tags(types.NativeComputerKind)) |kind| {
        for ([_]?[]const u8{ null, " [ { \"id\": \"check_1\" } ] " }) |checks| {
            var calls = [_]types.ToolCall{.{ .id = "native/call:1", .name = "computer", .arguments_json = "{}", .native = .{ .kind = kind, .raw_json = "{ \"call_id\": \"native/call:1\" }" } }};
            var results = [_]types.PersistedToolResult{persistedResultForTest("native/call:1", "computer")};
            results[0].native = .{ .kind = kind, .acknowledged_safety_checks_json = checks };
            results[0].tool_image_handle = @constCast("image-result-native");
            var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
            var encoded: std.Io.Writer.Allocating = .init(alloc);
            defer encoded.deinit();
            try writeExecutionMemoryJson(&encoded.writer, .{ .tool_steps = &steps }, .durable);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
            defer parsed.deinit();
            const restored = try parseExecutionMemory(alloc, parsed.value);
            defer types.freeExecutionMemory(alloc, restored);
            var messages: std.ArrayList(types.ChatMessage) = .empty;
            defer messages.deinit(alloc);
            try session.appendExecutionMemoryChatMessages(alloc, &messages, restored);
            try std.testing.expectEqual(@as(usize, 2), messages.items.len);
            try std.testing.expectEqual(kind, messages.items[0].tool_calls[0].native.?.kind);
            try std.testing.expectEqualStrings(calls[0].native.?.raw_json, messages.items[0].tool_calls[0].native.?.raw_json);
            try std.testing.expectEqualStrings(calls[0].id, messages.items[1].tool_call_id.?);
            const memory = messages.items[1].tool_result_memory.?;
            try std.testing.expectEqual(kind, memory.native.?.kind);
            try std.testing.expectEqualStrings("image-result-native", memory.tool_image_handle.?);
            if (checks) |json| try std.testing.expectEqualStrings(json, memory.native.?.acknowledged_safety_checks_json.?) else try std.testing.expect(memory.native.?.acknowledged_safety_checks_json == null);
        }
    }
}

test "native interrupted computer calls retain replay metadata and result provenance" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (std.meta.tags(types.NativeComputerKind)) |kind| {
        const call: types.ToolCall = .{ .id = "native/call:1", .name = "computer", .arguments_json = "{}", .native = .{ .kind = kind, .raw_json = "{ \"call_id\": \"native/call:1\" }" } };
        const turn: types.HistoryTurn = .{ .interrupted = .{ .user = .{ .text = @constCast("Observe the active machine.") }, .tool_call = call } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const restored = try parseHistoryTurn(alloc, parsed.value);
        defer types.freeHistoryTurn(alloc, restored);
        try std.testing.expectEqualStrings(call.native.?.raw_json, restored.interrupted.tool_call.?.native.?.raw_json);
        var messages: std.ArrayList(types.ChatMessage) = .empty;
        try session.appendHistoryChatMessages(arena, &messages, &.{restored});
        try std.testing.expectEqual(@as(usize, 4), messages.items.len);
        try std.testing.expectEqual(kind, messages.items[1].tool_calls[0].native.?.kind);
        try std.testing.expectEqual(kind, messages.items[2].tool_result_memory.?.native.?.kind);
        try std.testing.expectEqualStrings(call.id, messages.items[2].tool_call_id.?);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, messages.items[2].tool_result_status.?);
        try std.testing.expect(messages.items[2].tool_result_memory.?.native.?.acknowledged_safety_checks_json == null);
    }
}

test "code mode durable call origin round trips without provider provenance" {
    const alloc = std.testing.allocator;
    const call: types.ToolCall = .{ .id = "code_7_1", .name = "read_file", .arguments_json = "{\"path\":\"x\"}", .code_origin = .{ .action_id = 7, .ordinal = 1 } };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeExecutionToolCall(&out.writer, call, .durable);
    var json = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
    defer json.deinit();
    const restored = try parseToolCall(alloc, json.value);
    defer types.freeToolCall(alloc, restored);
    try std.testing.expectEqualDeep(call.code_origin, restored.code_origin);
    try std.testing.expectEqual(types.ToolExecutionProvenance.reirin_local, restored.provenance);
    try std.testing.expect(restored.provider_result == null);
    try std.testing.expectEqualStrings(call.arguments_json, restored.arguments_json);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const calls = [_]types.ToolCall{restored};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = restored.id, .tool_name = restored.name, .content = "canonical output", .tool_result_status = .success },
    };
    const projected = try @import("../agent/runtime/code_action.zig").project(arena, &messages, .{ .provider = model_provider.ProviderId.named("local"), .model = "test" });
    // A child of an action with no terminal record is shown once, as untrusted
    // host data with no native tool identity.
    try std.testing.expectEqual(@as(usize, 1), projected.len);
    try std.testing.expectEqual(types.ChatRole.user, projected[0].role);
    try std.testing.expect(projected[0].tool_call_id == null);
    try std.testing.expectEqual(@as(usize, 0), projected[0].tool_calls.len);
    try std.testing.expect(std.mem.find(u8, projected[0].content.?, "canonical output") != null);
    try std.testing.expectEqual(@as(usize, 1), messages[0].tool_calls.len);
    try std.testing.expectEqual(types.ChatRole.tool, messages[1].role);
}

fn parseOptionalToolCall(alloc: Allocator, value: std.json.Value) !?session.ToolCall {
    return switch (value) {
        .null => null,
        .object => blk: {
            var call = try parseToolCall(alloc, value);
            errdefer session.freeToolCall(alloc, call);
            try session.repairPersistedInterruptedToolArguments(alloc, &call);
            break :blk call;
        },
        else => error.InvalidSessionFormat,
    };
}

fn parseToolResults(
    alloc: Allocator,
    value: std.json.Value,
) ![]session.PersistedToolResult {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const results = try alloc.alloc(session.PersistedToolResult, value.array.items.len);
    errdefer mem_utils.free(alloc, results);
    var parsed_count: usize = 0;
    errdefer for (results[0..parsed_count]) |result| {
        mem_utils.free(alloc, result.tool_call_id);
        mem_utils.free(alloc, result.tool_name);
        mem_utils.free(alloc, result.output);
        types.freeToolImages(alloc, result.tool_images);
        if (result.tool_image_handle) |handle| mem_utils.free(alloc, handle);
        if (result.output_handle) |handle| mem_utils.free(alloc, handle);
        if (result.preview) |preview| mem_utils.free(alloc, preview);
        types.freePermissionFeedback(alloc, result.permission_feedback);
        if (result.committed_file_presentation) |presentation| {
            types.freeCommittedFilePresentation(alloc, presentation);
        }
        if (result.command_output_replay) |replay| {
            types.freeCommandOutputReplay(alloc, replay);
        }
        if (result.native) |native| types.freeNativeToolResult(alloc, native);
    };
    for (value.array.items, 0..) |result_value, i| {
        results[i] = try parseToolResult(alloc, result_value);
        parsed_count += 1;
    }
    return results;
}

fn parseToolResult(
    alloc: Allocator,
    value: std.json.Value,
) !session.PersistedToolResult {
    const base_keys = [_][]const u8{
        "tool_call_id",
        "tool_name",
        "status",
        "output",
        "output_handle",
        "preview",
        "output_bytes",
        "stored_output_bytes",
        "truncated",
        "provider_native",
        "created_at_ms",
        "permission_feedback",
        "committed_file_presentation",
        "command_output_replay",
        "command_process_presentation",
        "terminal_action_presentation",
        "review_feedback",
    };
    var keys: [base_keys.len + 2][]const u8 = undefined;
    @memcpy(keys[0..base_keys.len], &base_keys);
    var key_count: usize = base_keys.len;
    const raw = try requireObject(value);
    if (raw.contains("tool_images") and raw.contains("tool_image_handle")) return error.InvalidSessionFormat;
    for ([_][]const u8{ "native", "tool_images", "tool_image_handle" }) |key| {
        if (raw.contains(key)) {
            keys[key_count] = key;
            key_count += 1;
        }
    }
    const object = try exactObject(value, keys[0..key_count]);
    const status = std.meta.stringToEnum(
        session.PersistedToolStatus,
        try requireString(object, "status"),
    ) orelse return error.InvalidSessionFormat;
    const provider_native = try requireBool(object, "provider_native");
    const review_feedback = try requireBool(object, "review_feedback");
    if (review_feedback and (status != .failure or provider_native)) return error.InvalidSessionFormat;
    var text = try parseToolResultText(alloc, object);
    errdefer text.deinit(alloc);
    var presentations = try parseToolResultPresentations(alloc, object);
    errdefer presentations.deinit(alloc);
    var images = try parseToolResultImages(alloc, object, &text.output);
    errdefer images.deinit(alloc);
    const native = try parseNativeToolResult(alloc, object.get("native") orelse .null);
    errdefer if (native) |metadata| types.freeNativeToolResult(alloc, metadata);
    return .{
        .tool_images = images.items,
        .tool_image_handle = images.handle,
        .tool_call_id = text.tool_call_id,
        .tool_name = text.tool_name,
        .status = status,
        .output = text.output,
        .output_handle = text.output_handle,
        .preview = text.preview,
        .output_bytes = try requireUsize(object, "output_bytes"),
        .stored_output_bytes = try requireUsize(object, "stored_output_bytes"),
        .truncated = try requireBool(object, "truncated"),
        .provider_native = provider_native,
        .native = native,
        .review_feedback = review_feedback,
        .created_at_ms = try requireI64(object, "created_at_ms"),
        .permission_feedback = text.permission_feedback,
        .committed_file_presentation = presentations.committed_file,
        .command_output_replay = presentations.command_output_replay,
        .command_process_presentation = presentations.command_process,
        .terminal_action_presentation = presentations.terminal_action,
    };
}

const ParsedToolResultText = struct {
    tool_call_id: []u8,
    tool_name: []u8,
    output: []u8,
    output_handle: ?[]u8,
    preview: ?[]u8,
    permission_feedback: [][]u8,

    fn deinit(self: *ParsedToolResultText, alloc: Allocator) void {
        types.freePermissionFeedback(alloc, self.permission_feedback);
        if (self.preview) |preview| mem_utils.free(alloc, preview);
        if (self.output_handle) |handle| mem_utils.free(alloc, handle);
        mem_utils.free(alloc, self.output);
        mem_utils.free(alloc, self.tool_name);
        mem_utils.free(alloc, self.tool_call_id);
        self.* = undefined;
    }
};

fn parseToolResultText(
    alloc: Allocator,
    object: std.json.ObjectMap,
) !ParsedToolResultText {
    const tool_call_id = try parseRequiredDurableBytes(alloc, object, "tool_call_id");
    errdefer mem_utils.free(alloc, tool_call_id);
    const tool_name = try parseRequiredDurableBytes(alloc, object, "tool_name");
    errdefer mem_utils.free(alloc, tool_name);
    const output = try parseRequiredDurableBytes(alloc, object, "output");
    errdefer mem_utils.free(alloc, output);
    const output_handle = try parseOptionalDurableBytes(
        alloc,
        object.get("output_handle") orelse return error.InvalidSessionFormat,
    );
    errdefer if (output_handle) |owned| mem_utils.free(alloc, owned);
    const preview = try parseOptionalDurableBytes(
        alloc,
        object.get("preview") orelse return error.InvalidSessionFormat,
    );
    errdefer if (preview) |owned| mem_utils.free(alloc, owned);
    const permission_feedback = try parseDurableBytesArray(
        alloc,
        object.get("permission_feedback") orelse return error.InvalidSessionFormat,
    );
    return .{
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .output = output,
        .output_handle = output_handle,
        .preview = preview,
        .permission_feedback = permission_feedback,
    };
}

const ParsedToolResultPresentations = struct {
    committed_file: ?types.CommittedFilePresentation,
    command_output_replay: ?types.CommandOutputReplay,
    command_process: ?types.CommandProcessPresentation,
    terminal_action: ?types.TerminalActionPresentation,

    fn deinit(self: *ParsedToolResultPresentations, alloc: Allocator) void {
        if (self.command_output_replay) |replay| {
            types.freeCommandOutputReplay(alloc, replay);
        }
        if (self.committed_file) |presentation| {
            types.freeCommittedFilePresentation(alloc, presentation);
        }
        self.* = undefined;
    }
};

fn parseToolResultPresentations(
    alloc: Allocator,
    object: std.json.ObjectMap,
) !ParsedToolResultPresentations {
    const committed_file = try parseOptionalCommittedFilePresentation(
        alloc,
        object.get("committed_file_presentation") orelse return error.InvalidSessionFormat,
    );
    errdefer if (committed_file) |presentation| {
        types.freeCommittedFilePresentation(alloc, presentation);
    };
    const command_output_replay = try parseOptionalCommandOutputReplay(
        alloc,
        object.get("command_output_replay") orelse return error.InvalidSessionFormat,
    );
    errdefer if (command_output_replay) |replay| {
        types.freeCommandOutputReplay(alloc, replay);
    };
    return .{
        .committed_file = committed_file,
        .command_output_replay = command_output_replay,
        .command_process = try parseOptionalCommandProcessPresentation(
            object.get("command_process_presentation") orelse return error.InvalidSessionFormat,
        ),
        .terminal_action = try parseOptionalTerminalActionPresentation(
            object.get("terminal_action_presentation") orelse return error.InvalidSessionFormat,
        ),
    };
}

const ParsedToolResultImages = struct {
    handle: ?[]u8,
    items: []types.ToolImage,

    fn deinit(self: *ParsedToolResultImages, alloc: Allocator) void {
        types.freeToolImages(alloc, self.items);
        if (self.handle) |handle| mem_utils.free(alloc, handle);
        self.* = undefined;
    }
};

fn parseToolResultImages(
    alloc: Allocator,
    object: std.json.ObjectMap,
    output: *[]u8,
) !ParsedToolResultImages {
    const handle = if (object.get("tool_image_handle")) |value|
        try parseOptionalDurableBytes(alloc, value)
    else
        null;
    errdefer if (handle) |owned| mem_utils.free(alloc, owned);
    const items = if (object.get("tool_images")) |images| items: {
        if (images != .array) return error.InvalidSessionFormat;
        const parsed = result_store.parseStoredToolImages(alloc, images.array.items) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const notice = try std.fmt.allocPrint(
                alloc,
                "{s}\n[Saved tool image unavailable: {s}]",
                .{ output.*, @errorName(err) },
            );
            mem_utils.free(alloc, output.*);
            output.* = notice;
            break :items try alloc.alloc(types.ToolImage, 0);
        };
        break :items parsed;
    } else try alloc.alloc(types.ToolImage, 0);
    return .{ .handle = handle, .items = items };
}

fn parseOptionalCommandOutputReplay(
    alloc: Allocator,
    value: std.json.Value,
) !?types.CommandOutputReplay {
    if (value == .null) return null;
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidSessionFormat,
    };
    const kind = try requireString(object, "kind");
    if (std.mem.eql(u8, kind, "unavailable")) {
        _ = try exactObject(value, &.{"kind"});
        return .unavailable;
    }
    if (!std.mem.eql(u8, kind, "available")) return error.InvalidSessionFormat;
    const exact = try exactObject(value, &.{ "kind", "handle", "framed_bytes" });
    const handle = try parseRequiredDurableBytes(alloc, exact, "handle");
    errdefer mem_utils.free(alloc, handle);
    return .{ .available = .{
        .handle = handle,
        .framed_bytes = try requireUsize(exact, "framed_bytes"),
    } };
}

fn parseOptionalCommandProcessPresentation(
    value: std.json.Value,
) !?types.CommandProcessPresentation {
    if (value == .null) return null;
    const object = try exactObject(value, &.{ "kind", "value" });
    const kind = try requireString(object, "kind");
    if (std.mem.eql(u8, kind, "exit_code")) {
        return .{ .exit_code = try requireI64(object, "value") };
    }
    if (std.mem.eql(u8, kind, "signal")) {
        const signal = try requireU64(object, "value");
        return .{ .signal = std.math.cast(u32, signal) orelse
            return error.InvalidSessionFormat };
    }
    if (std.mem.eql(u8, kind, "timed_out")) {
        if (object.get("value").? != .null) return error.InvalidSessionFormat;
        return .timed_out;
    }
    if (std.mem.eql(u8, kind, "output_capture_failed")) {
        if (object.get("value").? != .null) return error.InvalidSessionFormat;
        return .output_capture_failed;
    }
    return error.InvalidSessionFormat;
}

fn parseOptionalTerminalActionPresentation(
    value: std.json.Value,
) !?types.TerminalActionPresentation {
    if (value == .null) return null;
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidSessionFormat,
    };
    const kind = try requireString(object, "kind");
    if (std.mem.eql(u8, kind, "returned")) {
        _ = try exactObject(value, &.{ "kind", "outcome" });
        return .{ .returned = try parseTerminalReturnPresentation(
            object.get("outcome") orelse return error.InvalidSessionFormat,
        ) };
    }
    if (std.mem.eql(u8, kind, "failed")) {
        _ = try exactObject(value, &.{ "kind", "code" });
        const code = std.meta.stringToEnum(
            types.TerminalFailurePresentation,
            try requireString(object, "code"),
        ) orelse return error.InvalidSessionFormat;
        return .{ .failed = code };
    }
    return error.InvalidSessionFormat;
}

fn parseTerminalReturnPresentation(
    value: std.json.Value,
) !types.TerminalReturnPresentation {
    const object = try exactObject(value, &.{ "kind", "value" });
    const kind = try requireString(object, "kind");
    if (std.mem.eql(u8, kind, "started") or
        std.mem.eql(u8, kind, "condition_met") or
        std.mem.eql(u8, kind, "safety_ceiling") or
        std.mem.eql(u8, kind, "cancelled"))
    {
        if (object.get("value").? != .null) return error.InvalidSessionFormat;
        if (std.mem.eql(u8, kind, "started")) return .started;
        if (std.mem.eql(u8, kind, "condition_met")) return .condition_met;
        if (std.mem.eql(u8, kind, "safety_ceiling")) return .safety_ceiling;
        return .cancelled;
    }
    if (std.mem.eql(u8, kind, "exited")) {
        return .{ .exited = std.math.cast(i32, try requireI64(object, "value")) orelse
            return error.InvalidSessionFormat };
    }
    if (std.mem.eql(u8, kind, "signal")) {
        return .{ .signal = std.math.cast(u32, try requireU64(object, "value")) orelse
            return error.InvalidSessionFormat };
    }
    return error.InvalidSessionFormat;
}

fn parseOptionalCommittedFilePresentation(
    alloc: Allocator,
    value: std.json.Value,
) !?types.CommittedFilePresentation {
    return switch (value) {
        .null => null,
        .object => try parseCommittedFilePresentation(alloc, value),
        else => error.InvalidSessionFormat,
    };
}

fn parseCommittedFilePresentation(
    alloc: Allocator,
    value: std.json.Value,
) !types.CommittedFilePresentation {
    const presentation_keys = [_][]const u8{
        "path",
        "kind",
        "lines",
        "additions",
        "deletions",
        "truncated",
        "previous_content",
        "after_content",
        "lifecycle_id",
        "content_handle",
    };
    // The writer omits an absent content_handle; every other key is required.
    const object = try exactObject(
        value,
        presentation_keys[0 .. presentation_keys.len - @intFromBool(!(try requireObject(value)).contains("content_handle"))],
    );
    const path = try parseRequiredDurableBytes(alloc, object, "path");
    errdefer mem_utils.free(alloc, path);
    const lines = try parseCommittedFilePresentationLines(
        alloc,
        object.get("lines") orelse return error.InvalidSessionFormat,
    );
    errdefer freeCommittedFilePresentationLines(alloc, lines);
    const previous_content = try parseOptionalDurableBytes(
        alloc,
        object.get("previous_content") orelse return error.InvalidSessionFormat,
    );
    errdefer if (previous_content) |content| mem_utils.free(alloc, content);
    const after_content = try parseOptionalDurableBytes(
        alloc,
        object.get("after_content") orelse return error.InvalidSessionFormat,
    );
    errdefer if (after_content) |content| mem_utils.free(alloc, content);
    const lifecycle_id = try parseOptionalToolLifecycleId(
        alloc,
        object.get("lifecycle_id") orelse return error.InvalidSessionFormat,
    );
    errdefer if (lifecycle_id) |id| mem_utils.free(alloc, id.call_id);
    // Older records predate externalized diff snapshots and carry no key.
    const content_handle = if (object.get("content_handle")) |handle_value|
        try parseOptionalDurableBytes(alloc, handle_value)
    else
        null;
    errdefer if (content_handle) |handle| mem_utils.free(alloc, handle);
    const presentation = types.CommittedFilePresentation{
        .path = path,
        .kind = std.meta.stringToEnum(
            types.CommittedFilePresentationKind,
            try requireString(object, "kind"),
        ) orelse return error.InvalidSessionFormat,
        .lines = lines,
        .additions = try requireUsize(object, "additions"),
        .deletions = try requireUsize(object, "deletions"),
        .truncated = try requireBool(object, "truncated"),
        .previous_content = previous_content,
        .after_content = after_content,
        .lifecycle_id = lifecycle_id,
        .content_handle = content_handle,
    };
    if (!types.committedFilePresentationContentSourceValid(presentation)) {
        return error.InvalidSessionFormat;
    }
    return presentation;
}

fn parseCommittedFilePresentationLines(
    alloc: Allocator,
    value: std.json.Value,
) ![]types.CommittedFilePresentationLine {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const lines = try alloc.alloc(types.CommittedFilePresentationLine, value.array.items.len);
    var parsed_count: usize = 0;
    errdefer {
        for (lines[0..parsed_count]) |line| mem_utils.free(alloc, @constCast(line.text));
        mem_utils.free(alloc, lines);
    }
    for (value.array.items, 0..) |line_value, index| {
        const object = try exactObject(line_value, &.{ "kind", "old_line", "new_line", "text" });
        const text = try parseRequiredDurableBytes(alloc, object, "text");
        errdefer mem_utils.free(alloc, text);
        lines[index] = .{
            .kind = std.meta.stringToEnum(
                types.CommittedFilePresentationLineKind,
                try requireString(object, "kind"),
            ) orelse return error.InvalidSessionFormat,
            .old_line = try parseOptionalU32(object.get("old_line") orelse return error.InvalidSessionFormat),
            .new_line = try parseOptionalU32(object.get("new_line") orelse return error.InvalidSessionFormat),
            .text = text,
        };
        parsed_count += 1;
    }
    return lines;
}

fn freeCommittedFilePresentationLines(
    alloc: Allocator,
    lines: []const types.CommittedFilePresentationLine,
) void {
    for (lines) |line| mem_utils.free(alloc, @constCast(line.text));
    if (lines.len > 0) mem_utils.free(alloc, @constCast(lines));
}

fn parseOptionalToolLifecycleId(
    alloc: Allocator,
    value: std.json.Value,
) !?types.ToolLifecycleId {
    return switch (value) {
        .null => null,
        .object => {
            const object = try exactObject(value, &.{ "turn_id", "call_id" });
            const call_id = try parseRequiredDurableBytes(alloc, object, "call_id");
            errdefer mem_utils.free(alloc, call_id);
            return .{
                .turn_id = try requireU64(object, "turn_id"),
                .call_id = call_id,
            };
        },
        else => error.InvalidSessionFormat,
    };
}

fn parseFiles(alloc: Allocator, value: std.json.Value) ![]session.FileEvidence {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const files = try alloc.alloc(session.FileEvidence, value.array.items.len);
    errdefer mem_utils.free(alloc, files);
    var parsed_count: usize = 0;
    errdefer for (files[0..parsed_count]) |file| {
        mem_utils.free(alloc, file.path);
        if (file.new_path) |new_path| mem_utils.free(alloc, new_path);
        mem_utils.free(alloc, file.tool_call_id);
        mem_utils.free(alloc, file.tool_name);
    };
    for (value.array.items, 0..) |file_value, i| {
        files[i] = try parseFile(alloc, file_value);
        parsed_count += 1;
    }
    return files;
}

fn parseFile(alloc: Allocator, value: std.json.Value) !session.FileEvidence {
    const object = try exactObject(value, &.{
        "path",
        "new_path",
        "tool_call_id",
        "tool_name",
        "action",
        "status",
        "model_view_covers_full_file",
        "stale",
    });
    const path = try parseRequiredDurableBytes(alloc, object, "path");
    errdefer mem_utils.free(alloc, path);
    const new_path = try parseOptionalDurableBytes(
        alloc,
        object.get("new_path").?,
    );
    errdefer if (new_path) |owned| mem_utils.free(alloc, owned);
    const tool_call_id = try parseRequiredDurableBytes(alloc, object, "tool_call_id");
    errdefer mem_utils.free(alloc, tool_call_id);
    const tool_name = try parseRequiredDurableBytes(alloc, object, "tool_name");
    errdefer mem_utils.free(alloc, tool_name);
    return .{
        .path = path,
        .new_path = new_path,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .action = std.meta.stringToEnum(
            session.FileEvidenceAction,
            try requireString(object, "action"),
        ) orelse return error.InvalidSessionFormat,
        .status = std.meta.stringToEnum(
            session.PersistedToolStatus,
            try requireString(object, "status"),
        ) orelse return error.InvalidSessionFormat,
        .model_view_covers_full_file = try requireBool(object, "model_view_covers_full_file"),
        .stale = try requireBool(object, "stale"),
    };
}

fn parseDurableBytesArray(alloc: Allocator, value: std.json.Value) ![][]u8 {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const items = try alloc.alloc([]u8, value.array.items.len);
    errdefer mem_utils.free(alloc, items);
    var parsed_count: usize = 0;
    errdefer for (items[0..parsed_count]) |item| mem_utils.free(alloc, item);
    for (value.array.items, 0..) |item, i| {
        items[i] = try parseDurableBytes(alloc, item);
        parsed_count += 1;
    }
    return items;
}

fn validateSkillNames(names: []const []const u8) !void {
    for (names) |name| {
        if (@import("../skills/skill_contract.zig").invalidSkillNameCause(name) != null) return error.InvalidSessionFormat;
    }
}

fn freeSkillNames(alloc: Allocator, names: []const []const u8) void {
    for (names) |name| mem_utils.free(alloc, name);
    mem_utils.free(alloc, names);
}

fn dupeSkillNames(alloc: Allocator, names: []const []const u8) ![]const []const u8 {
    try validateSkillNames(names);
    if (names.len == 0) return &.{};
    const copy = try alloc.alloc([]const u8, names.len);
    var copied: usize = 0;
    errdefer {
        for (copy[0..copied]) |name| mem_utils.free(alloc, name);
        mem_utils.free(alloc, copy);
    }
    for (names, copy) |name, *dest| {
        dest.* = try mem_utils.dupe(alloc, name);
        copied += 1;
    }
    return copy;
}

fn parseSkillNames(alloc: Allocator, value: std.json.Value) ![]const []const u8 {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const names = try alloc.alloc([]const u8, value.array.items.len);
    var parsed_count: usize = 0;
    errdefer {
        for (names[0..parsed_count]) |name| mem_utils.free(alloc, name);
        mem_utils.free(alloc, names);
    }
    for (value.array.items, names) |item, *dest| {
        if (item != .string) return error.InvalidSessionFormat;
        try validateSkillNames(&.{item.string});
        dest.* = try mem_utils.dupe(alloc, item.string);
        parsed_count += 1;
    }
    return names;
}

noinline fn parseRequiredDurableBytes(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    return parseDurableBytes(alloc, object.get(key) orelse return error.InvalidSessionFormat);
}

noinline fn parseOptionalDurableBytes(alloc: Allocator, value: std.json.Value) !?[]u8 {
    return switch (value) {
        .null => null,
        .string, .object => try parseDurableBytes(alloc, value),
        else => error.InvalidSessionFormat,
    };
}

fn parseOptionalIdentifier(value: std.json.Value) !?[16]u8 {
    return switch (value) {
        .null => null,
        .string => |hex| try parseHexIdentifier(hex),
        else => error.InvalidSessionFormat,
    };
}

fn parseHexIdentifier(hex: []const u8) ![16]u8 {
    if (hex.len != 32) return error.InvalidSessionFormat;
    var result: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, hex) catch return error.InvalidSessionFormat;
    const canonical = std.fmt.bytesToHex(result, .lower);
    if (!std.mem.eql(u8, &canonical, hex)) return error.InvalidSessionFormat;
    return result;
}

noinline fn writeOptionalDurableBytes(writer: *std.Io.Writer, value: anytype) !void {
    if (value) |bytes| {
        try writeDurableBytes(writer, bytes);
    } else {
        try writer.writeAll("null");
    }
}

fn writeOptionalU32(writer: *std.Io.Writer, value: ?u32) !void {
    if (value) |number| {
        try writer.print("{d}", .{number});
    } else {
        try writer.writeAll("null");
    }
}

noinline fn writeJsonString(writer: *std.Io.Writer, bytes: []const u8) !void {
    try std.json.Stringify.value(bytes, .{}, writer);
}

noinline fn validateSessionId(value: []const u8) !void {
    if (value.len == 0 or value.len > 255 or
        std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, ".."))
    {
        return error.InvalidDurableField;
    }
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') {
            return error.InvalidDurableField;
        }
    }
}

fn validateWorkspaceRoot(value: []const u8) !void {
    if (value.len == 0 or value.len > std.Io.Dir.max_path_bytes or
        !std.unicode.utf8ValidateSlice(value) or !std.Io.Dir.path.isAbsolute(value))
    {
        return error.InvalidDurableField;
    }
}

fn validateModel(value: []const u8) !void {
    if (value.len == 0 or value.len > 1024 or !std.unicode.utf8ValidateSlice(value)) {
        return error.InvalidDurableField;
    }
    if (std.ascii.isWhitespace(value[0]) or std.ascii.isWhitespace(value[value.len - 1])) {
        return error.InvalidDurableField;
    }
    for (value) |byte| if (std.ascii.isControl(byte)) return error.InvalidDurableField;
}

fn validateConversationLanguage(language: session.ConversationLanguage) !void {
    try validateConversationLanguageBytes(language.view());
}

fn validateConversationLanguageBytes(value: []const u8) !void {
    if (value.len == 0 or value.len > session.ConversationLanguage.max_len or
        !std.unicode.utf8ValidateSlice(value) or
        !std.mem.eql(u8, value, std.mem.trim(u8, value, " \t\r\n")))
    {
        return error.InvalidDurableField;
    }
    for (value) |byte| if (std.ascii.isControl(byte)) return error.InvalidDurableField;
}

fn dupeHistory(alloc: Allocator, history: []const session.HistoryTurn) ![]session.HistoryTurn {
    if (history.len == 0) return &.{};
    const copy = try alloc.alloc(session.HistoryTurn, history.len);
    errdefer mem_utils.free(alloc, copy);
    var copied: usize = 0;
    errdefer for (copy[0..copied]) |turn| session.freeHistoryTurn(alloc, turn);
    for (history, 0..) |turn, i| {
        copy[i] = try session.dupeHistoryTurn(alloc, turn);
        copied += 1;
    }
    return copy;
}

fn expectKey(reader: *std.json.Reader, alloc: Allocator, expected: []const u8) !void {
    const token = try reader.nextAllocMax(alloc, .alloc_if_needed, 64);
    defer freeToken(alloc, token);
    const actual = switch (token) {
        .string => |value| value,
        .allocated_string => |value| value,
        else => return error.InvalidSessionFormat,
    };
    if (!std.mem.eql(u8, actual, expected)) return error.InvalidSessionFormat;
}

fn readStringOwned(reader: *std.json.Reader, alloc: Allocator, max_len: usize) ![]u8 {
    const token = try reader.nextAllocMax(alloc, .alloc_always, max_len);
    return switch (token) {
        .allocated_string => |value| value,
        .string => |value| try mem_utils.dupe(alloc, value),
        else => {
            freeToken(alloc, token);
            return error.InvalidSessionFormat;
        },
    };
}

pub fn readI64(reader: *std.json.Reader, alloc: Allocator) !i64 {
    const token = try reader.nextAllocMax(alloc, .alloc_if_needed, 32);
    defer freeToken(alloc, token);
    const raw = switch (token) {
        .number => |value| value,
        .allocated_number => |value| value,
        else => return error.InvalidSessionFormat,
    };
    return std.fmt.parseInt(i64, raw, 10) catch error.InvalidSessionFormat;
}

pub fn readU64(reader: *std.json.Reader, alloc: Allocator) !u64 {
    const token = try reader.nextAllocMax(alloc, .alloc_if_needed, 32);
    defer freeToken(alloc, token);
    const raw = switch (token) {
        .number => |value| value,
        .allocated_number => |value| value,
        else => return error.InvalidSessionFormat,
    };
    return std.fmt.parseUnsigned(u64, raw, 10) catch error.InvalidSessionFormat;
}

fn readBool(reader: *std.json.Reader) !bool {
    return switch (try reader.next()) {
        .true => true,
        .false => false,
        else => error.InvalidSessionFormat,
    };
}

pub fn freeToken(alloc: Allocator, token: std.json.Token) void {
    switch (token) {
        .allocated_number => |value| mem_utils.free(alloc, value),
        .allocated_string => |value| mem_utils.free(alloc, value),
        else => {},
    }
}

fn expectToken(actual: std.json.Token, comptime expected: std.meta.Tag(std.json.Token)) !void {
    if (std.meta.activeTag(actual) != expected) return error.InvalidSessionFormat;
}

noinline fn requireObject(value: std.json.Value) !std.json.ObjectMap {
    if (value != .object) return error.InvalidSessionFormat;
    return value.object;
}

pub fn exactObject(value: std.json.Value, keys: []const []const u8) !std.json.ObjectMap {
    const object = try requireObject(value);
    if (object.count() != keys.len) return error.InvalidSessionFormat;
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        var known = false;
        for (keys) |key| {
            if (std.mem.eql(u8, entry.key_ptr.*, key)) {
                known = true;
                break;
            }
        }
        if (!known) return error.InvalidSessionFormat;
    }
    return object;
}

fn exactInterruptedHistoryObject(
    value: std.json.Value,
    has_execution: bool,
    has_presentation: bool,
    has_cancellation_origin: bool,
) !std.json.ObjectMap {
    var keys: [10][]const u8 = undefined;
    keys[0] = "kind";
    keys[1] = "user";
    keys[2] = "assistant";
    keys[3] = "tool_call";
    keys[4] = "completed_tool_names";
    keys[5] = "terminal_reason";
    var len: usize = 6;
    if (has_execution) {
        keys[len] = "execution";
        len += 1;
    }
    if (has_presentation) {
        keys[len] = "cancelled_command";
        len += 1;
    }
    if (has_cancellation_origin) {
        keys[len] = "cancellation_origin";
        len += 1;
    }
    if ((try requireObject(value)).contains("assistant_created_at_ms")) {
        keys[len] = "assistant_created_at_ms";
        len += 1;
    }
    return exactObject(value, keys[0..len]);
}

fn parseInterruptedTerminalReason(
    object: std.json.ObjectMap,
    key: []const u8,
) !types.InterruptedTerminalReason {
    const raw = try requireString(object, key);
    if (std.mem.eql(u8, raw, "cancelled")) return .cancelled;
    if (std.mem.eql(u8, raw, "failed")) return .failed;
    return error.InvalidSessionFormat;
}

pub fn requireString(object: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = object.get(key) orelse return error.InvalidSessionFormat;
    if (value != .string) return error.InvalidSessionFormat;
    return value.string;
}

pub fn writePreferences(writer: *std.Io.Writer, preferences: DurableSessionPreferences) !void {
    try writer.writeAll("{\"model\":");
    try writeJsonString(writer, preferences.model);
    try writer.writeAll(",\"effort\":");
    try writeJsonString(writer, preferences.effort.label());
    try writer.print(",\"fast_mode\":{s}", .{
        if (preferences.fast_mode) "true" else "false",
    });
    // Only a bound configured provider is durable; an unselected or unbound
    // preference is omitted and decodes back as unselected.
    if (preferences.provider.configured.binding != null) {
        try writer.writeAll(",\"provider\":");
        try std.json.Stringify.value(preferences.provider, .{}, writer);
    }
    try writer.writeByte('}');
}

pub fn requireBool(object: std.json.ObjectMap, key: []const u8) !bool {
    const value = object.get(key) orelse return error.InvalidSessionFormat;
    if (value != .bool) return error.InvalidSessionFormat;
    return value.bool;
}

fn requireI64(object: std.json.ObjectMap, key: []const u8) !i64 {
    const value = object.get(key) orelse return error.InvalidSessionFormat;
    return switch (value) {
        .integer => |number| number,
        .number_string => |raw| std.fmt.parseInt(i64, raw, 10) catch error.InvalidSessionFormat,
        else => error.InvalidSessionFormat,
    };
}

fn requireU64(object: std.json.ObjectMap, key: []const u8) !u64 {
    const value = object.get(key) orelse return error.InvalidSessionFormat;
    return switch (value) {
        .integer => |number| if (number >= 0) @intCast(number) else error.InvalidSessionFormat,
        .number_string => |raw| std.fmt.parseUnsigned(u64, raw, 10) catch error.InvalidSessionFormat,
        else => error.InvalidSessionFormat,
    };
}

noinline fn requireUsize(object: std.json.ObjectMap, key: []const u8) !usize {
    const number = try requireU64(object, key);
    if (number > std.math.maxInt(usize)) return error.InvalidSessionFormat;
    return @intCast(number);
}

fn parseOptionalU32(value: std.json.Value) !?u32 {
    const number: u64 = switch (value) {
        .null => return null,
        .integer => |integer| if (integer >= 0) @intCast(integer) else return error.InvalidSessionFormat,
        .number_string => |raw| std.fmt.parseUnsigned(u64, raw, 10) catch return error.InvalidSessionFormat,
        else => return error.InvalidSessionFormat,
    };
    if (number > std.math.maxInt(u32)) return error.InvalidSessionFormat;
    return @intCast(number);
}

test "durable byte fields use canonical string or padded base64 representation" {
    const alloc = std.testing.allocator;

    var utf8_out: std.Io.Writer.Allocating = .init(alloc);
    defer utf8_out.deinit();
    try writeDurableBytes(&utf8_out.writer, "hello\nworld");
    try std.testing.expectEqualStrings("\"hello\\nworld\"", utf8_out.written());

    const invalid = [_]u8{ 0xff, 0x00 };
    var binary_out: std.Io.Writer.Allocating = .init(alloc);
    defer binary_out.deinit();
    try writeDurableBytes(&binary_out.writer, &invalid);
    try std.testing.expectEqualStrings("{\"encoding\":\"base64\",\"data\":\"/wA=\"}", binary_out.written());

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, binary_out.written(), .{});
    defer parsed.deinit();
    const decoded = try parseDurableBytes(alloc, parsed.value);
    defer alloc.free(decoded);
    try std.testing.expectEqualSlices(u8, &invalid, decoded);

    const invalid_values = [_][]const u8{
        "{\"encoding\":\"base64\",\"data\":\"/wA\"}",
        "{\"encoding\":\"base64\",\"data\":\"***=\"}",
        "{\"encoding\":\"base64\",\"data\":\"aGk=\"}",
        "{\"data\":\"/wA=\",\"encoding\":\"base64\"}",
        "{\"encoding\":\"base64\",\"data\":\"/wA=\",\"extra\":true}",
    };
    for (invalid_values) |json_text| {
        var bad = try std.json.parseFromSlice(std.json.Value, alloc, json_text, .{});
        defer bad.deinit();
        try std.testing.expectError(error.InvalidDurableBytes, parseDurableBytes(alloc, bad.value));
    }
}

const test_empty_execution = "{\"schema_version\":11,\"tool_steps\":[],\"files\":[],\"steering\":[],\"turn_summary\":null}";
const test_state_tail = ",\"total_input_tokens\":0,\"total_output_tokens\":0,\"context_history_start\":0,\"permission_state\":{\"schema_version\":2,\"next_generation\":1,\"rules\":[]}}";
const test_state_head = "{\"id\":\"session\",\"origin_workspace_root\":\"/tmp/origin\",\"workspace_root\":\"/tmp/current\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"test/model\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":";

test "durable state round trips live history" {
    const alloc = std.testing.allocator;
    const invalid_a = [_]u8{ 'a', 0xff };
    const invalid_b = [_]u8{ 0xfe, 'b', 0x00 };
    const invalid_c = [_]u8{ 'c', 0xf8 };
    const exact_arguments = " \n{\"number\":1e+02}\t";
    var images = [_]session.ImageAttachment{.{
        .id = 7,
        .path = @constCast(invalid_a[0..]),
        .media_type = @constCast(invalid_b[0..]),
        .snapshot_path = @constCast(invalid_c[0..]),
        .snapshot_sha256 = @constCast(invalid_a[0..]),
    }};
    var tool_calls = [_]session.ToolCall{.{
        .id = invalid_a[0..],
        .name = invalid_b[0..],
        .arguments_json = @constCast(exact_arguments),
        .provider_result = invalid_a[0..],
    }};
    var tool_results = [_]session.PersistedToolResult{.{
        .tool_call_id = @constCast(invalid_a[0..]),
        .tool_name = @constCast(invalid_b[0..]),
        .status = .failure,
        .output = @constCast(invalid_c[0..]),
        .output_handle = @constCast(invalid_a[0..]),
        .preview = @constCast(invalid_b[0..]),
        .output_bytes = 99,
        .stored_output_bytes = 42,
        .truncated = true,
        .provider_native = true,
        .created_at_ms = 123,
    }};
    var tool_steps = [_]session.ToolExecutionStep{.{
        .assistant = @constCast(invalid_c[0..]),
        .tool_calls = tool_calls[0..],
        .tool_results = tool_results[0..],
    }};
    var files = [_]session.FileEvidence{.{
        .path = @constCast(invalid_a[0..]),
        .new_path = @constCast(invalid_b[0..]),
        .tool_call_id = @constCast(invalid_c[0..]),
        .tool_name = @constCast(invalid_a[0..]),
        .action = .rename,
        .status = .failure,
        .model_view_covers_full_file = true,
        .stale = true,
    }};
    var completed_tool_names = [_][]u8{
        @constCast(invalid_a[0..]),
        @constCast(invalid_b[0..]),
    };
    const history = [_]session.HistoryTurn{
        .{ .assistant = .{
            .user = .{
                .text = @constCast(invalid_a[0..]),
                .images = images[0..],
                .work_id = @constCast("work-assistant"),
            },
            .assistant = @constCast(invalid_b[0..]),
            .execution = .{
                .tool_steps = tool_steps[0..],
                .files = files[0..],
            },
        } },
        .{ .assistant = .{
            .user = .{
                .text = @constCast(invalid_b[0..]),
                .work_id = @constCast("work-background"),
            },
            .assistant = @constCast(invalid_a[0..]),
            .execution = .{
                .tool_steps = tool_steps[0..],
                .files = files[0..],
            },
        } },
        .{ .interrupted = .{
            .user = .{
                .text = @constCast(invalid_c[0..]),
                .work_id = @constCast("work-interrupted"),
            },
            .assistant = @constCast(invalid_a[0..]),
            .tool_call = tool_calls[0],
            .completed_tool_names = completed_tool_names[0..],
            .execution = .{
                .tool_steps = tool_steps[0..],
                .files = files[0..],
            },
        } },
        .{ .compacted_summary = .{
            .summary = @constCast(invalid_b[0..]),
            .removed_turn_count = 3,
            .compaction_count = 2,
            .root_user_messages = completed_tool_names[0..],
        } },
    };
    var usage_runtime = session_usage.Usage.initFresh();
    defer usage_runtime.deinit(alloc);
    const usage_sequence = try usage_runtime.reserveInvocation(.general);
    try usage_runtime.finishObservedInvocation(
        alloc,
        usage_sequence,
        25,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    var usage = try usage_runtime.snapshot(alloc);
    defer usage.deinit(alloc);
    const state = DurableSessionState{
        .id = @constCast("1700000000000-42-session"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 100,
        .updated_at_ms = 90,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = @constCast("openai/gpt-test"),
            .effort = types.ReasoningEffort.literal("future-tier"),
            .fast_mode = true,
        },
        .history = @constCast(history[0..]),
        .context_history_start = 3,
        .total_input_tokens = 1234,
        .total_output_tokens = 567,
        .last_subagent_work_id = @constCast("work-17"),
        .subagent_child = true,
        .usage = usage,
    };

    var first: std.Io.Writer.Allocating = .init(alloc);
    defer first.deinit();
    const first_summary = try encodeState(state, &first.writer);
    try std.testing.expectEqual(@as(u64, first.written().len), first_summary.encoded_bytes);
    try std.testing.expect(first.written().len > 0);
    try std.testing.expect(first.written()[first.written().len - 1] != '\n');

    var second: std.Io.Writer.Allocating = .init(alloc);
    defer second.deinit();
    _ = try encodeState(state, &second.writer);
    try std.testing.expectEqualStrings(first.written(), second.written());

    var source = std.Io.Reader.fixed(first.written());
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);
    try expectStateEqual(state, decoded);
}

test "durable state repairs duplicate-key execution and interrupted tool arguments" {
    const alloc = std.testing.allocator;
    const duplicate_arguments = "{\"depth\":1,\"depth\":2}";

    var calls = [_]session.ToolCall{.{
        .id = "call_bad",
        .name = "read_file",
        .arguments_json = duplicate_arguments,
    }};
    var results = [_]session.PersistedToolResult{.{
        .tool_call_id = @constCast("call_bad"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("stale success"),
        .output_bytes = 13,
        .stored_output_bytes = 13,
        .truncated = false,
        .provider_native = false,
        .created_at_ms = 1,
    }};
    var steps = [_]session.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]session.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("inspect") },
            .assistant = @constCast("failed"),
            .execution = .{ .tool_steps = steps[0..] },
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("continue") },
            .tool_call = .{
                .id = "call_interrupted",
                .name = "glob_files",
                .arguments_json = duplicate_arguments,
            },
        } },
    };
    const state = DurableSessionState{
        .id = @constCast("session-1"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = @constCast("openai/gpt-test"),
            .effort = .auto,
            .fast_mode = false,
        },
        .history = @constCast(history[0..]),
        .total_input_tokens = 3,
        .total_output_tokens = 4,
    };

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    _ = try encodeState(state, &encoded.writer);

    var source = std.Io.Reader.fixed(encoded.written());
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);

    const decoded_step = decoded.history[0].assistant.execution.tool_steps[0];
    try std.testing.expectEqualStrings("{}", decoded_step.tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, decoded_step.tool_calls[0].argument_integrity);
    try std.testing.expectEqual(session.PersistedToolStatus.failure, decoded_step.tool_results[0].status);
    try std.testing.expect(std.mem.find(u8, decoded_step.tool_results[0].output, "tool_execution_failed") != null);
    try std.testing.expect(std.mem.find(u8, decoded_step.tool_results[0].output, duplicate_arguments) == null);

    const interrupted = decoded.history[1].interrupted.tool_call.?;
    try std.testing.expectEqualStrings("{}", interrupted.arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, interrupted.argument_integrity);
}

test "non-object saved function inputs are repaired without changing recorded outcomes" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "[]", "42", "null", "true", "\"text\"" }) |arguments| {
        for ([_]session.PersistedToolStatus{ .success, .failure }) |status| {
            for (0..3) |native_kind| {
                var calls = [_]session.ToolCall{.{ .id = "call", .name = "read_file", .arguments_json = arguments }};
                calls[0].provider_result = if (native_kind == 1) "provider result" else null;
                var results = [_]session.PersistedToolResult{persistedResultForTest("call", "read_file")};
                results[0].status = status;
                results[0].provider_native = native_kind == 2;
                results[0].output_handle = @constCast("retained-handle");
                results[0].preview = @constCast("retained-preview");
                var steps = [_]session.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
                const turn: session.HistoryTurn = .{ .assistant = .{
                    .user = .{ .text = @constCast("read") },
                    .assistant = @constCast("done"),
                    .execution = .{ .tool_steps = &steps },
                } };
                var encoded: std.Io.Writer.Allocating = .init(alloc);
                defer encoded.deinit();
                try writeHistoryTurn(&encoded.writer, turn);
                var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
                defer parsed.deinit();
                const decoded = try parseHistoryTurn(alloc, parsed.value);
                defer session.freeHistoryTurn(alloc, decoded);
                const step = decoded.assistant.execution.tool_steps[0];
                try std.testing.expectEqualStrings(if (native_kind == 0) "{}" else arguments, step.tool_calls[0].arguments_json);
                try std.testing.expectEqual(if (native_kind == 0) types.ToolExecutionProvenance.reirin_local else .provider_executed, step.tool_calls[0].provenance);
                try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, step.tool_calls[0].argument_integrity);
                try std.testing.expectEqual(status, step.tool_results[0].status);
                try std.testing.expectEqualStrings("stale", step.tool_results[0].output);
                try std.testing.expectEqualStrings("retained-handle", step.tool_results[0].output_handle.?);
                try std.testing.expectEqualStrings("retained-preview", step.tool_results[0].preview.?);
                try std.testing.expectEqualStrings(arguments, calls[0].arguments_json);
                try session.repairPersistedToolArguments(alloc, step.tool_calls, step.tool_results);
                try std.testing.expectEqualStrings(if (native_kind == 0) "{}" else arguments, step.tool_calls[0].arguments_json);
                if (native_kind == 0 and status == .failure and std.mem.eql(u8, arguments, "[]")) {
                    try std.testing.checkAllAllocationFailures(alloc, checkNonObjectHistoryAllocationFailures, .{parsed.value});
                }
            }
        }
    }
}

fn checkNonObjectHistoryAllocationFailures(alloc: Allocator, value: std.json.Value) !void {
    const decoded = try parseHistoryTurn(alloc, value);
    defer session.freeHistoryTurn(alloc, decoded);
    try std.testing.expectEqualStrings("{}", decoded.assistant.execution.tool_steps[0].tool_calls[0].arguments_json);
    try std.testing.expectEqual(session.PersistedToolStatus.failure, decoded.assistant.execution.tool_steps[0].tool_results[0].status);
}

test "non-object interrupted inputs repair locally and preserve provider-owned records" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |native| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeExecutionToolCall(&out.writer, .{
            .id = "interrupted",
            .name = "read_file",
            .arguments_json = "[]",
            .provider_result = if (native) "provider result" else null,
        }, .durable);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
        defer parsed.deinit();
        const repaired = (try parseOptionalToolCall(alloc, parsed.value)).?;
        defer session.freeToolCall(alloc, repaired);
        try std.testing.expectEqualStrings(if (native) "[]" else "{}", repaired.arguments_json);
        if (!native) try std.testing.checkAllAllocationFailures(alloc, repairedEmptyArgumentsCheck(parseOptionalToolCall), .{parsed.value});
    }
}

/// Test support: builds an allocation-failure check that a non-object tool input repairs to `{}`.
pub fn repairedEmptyArgumentsCheck(comptime parse: anytype) fn (Allocator, std.json.Value) anyerror!void {
    return struct {
        fn check(alloc: Allocator, value: std.json.Value) anyerror!void {
            const call = (try parse(alloc, value)).?;
            defer session.freeToolCall(alloc, call);
            try std.testing.expectEqualStrings("{}", call.arguments_json);
        }
    }.check;
}

test "current history decode rejects ambiguous malformed tool result pairings" {
    var duplicate_calls = [_]session.ToolCall{
        .{ .id = "call_bad", .name = "read_file", .arguments_json = "{]" },
        .{ .id = "call_bad", .name = "read_file", .arguments_json = "{]" },
    };
    var one_result = [_]session.PersistedToolResult{persistedResultForTest("call_bad", "read_file")};
    try expectMalformedPairRejected(duplicate_calls[0..], one_result[0..]);

    var missing_call = [_]session.ToolCall{
        .{ .id = "call_bad", .name = "read_file", .arguments_json = "{]" },
    };
    var no_results = [_]session.PersistedToolResult{};
    try expectMalformedPairRejected(missing_call[0..], no_results[0..]);

    var multiple_call = [_]session.ToolCall{
        .{ .id = "call_bad", .name = "read_file", .arguments_json = "{]" },
    };
    var multiple_results = [_]session.PersistedToolResult{
        persistedResultForTest("call_bad", "read_file"),
        persistedResultForTest("call_bad", "read_file"),
    };
    try expectMalformedPairRejected(multiple_call[0..], multiple_results[0..]);

    var mismatched_call = [_]session.ToolCall{
        .{ .id = "call_bad", .name = "read_file", .arguments_json = "{]" },
    };
    var mismatched_result = [_]session.PersistedToolResult{persistedResultForTest("call_bad", "glob_files")};
    try expectMalformedPairRejected(mismatched_call[0..], mismatched_result[0..]);
}

test "current history duplicate-key repair preserves allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkCurrentToolArgumentRepairAllocationFailures,
        .{},
    );
}

test "per-turn work provenance is strict and ordinary state omits it" {
    const alloc = std.testing.allocator;
    const ordinary =
        test_state_head ++ "[{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[]},\"assistant\":\"world\",\"execution\":" ++ test_empty_execution ++ "}]" ++ test_state_tail;
    var ordinary_source = std.Io.Reader.fixed(ordinary);
    var state = try decodeState(alloc, &ordinary_source, .{});
    defer state.deinit(alloc);
    try std.testing.expect(state.history[0].assistant.user.work_id == null);

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    _ = try encodeState(state, &encoded.writer);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "work_id") == null);

    const invalid = [_][]const u8{
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[],\"work_id\":\"\"},\"assistant\":\"world\",\"execution\":" ++ test_empty_execution ++ "}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[],\"work_id\":null},\"assistant\":\"world\",\"execution\":" ++ test_empty_execution ++ "}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[],\"work_id\":\"bad\\u0000id\"},\"assistant\":\"world\",\"execution\":" ++ test_empty_execution ++ "}",
    };
    for (invalid) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(
            error.InvalidSessionFormat,
            parseHistoryTurn(alloc, parsed.value),
        );
    }

    var too_long: [session.max_work_id_bytes + 1]u8 = undefined;
    @memset(&too_long, 'x');
    state.history[0].assistant.user.work_id = &too_long;
    try std.testing.expectError(error.InvalidDurableField, validateState(state));
    state.history[0].assistant.user.work_id = null;
}

test "stamped runtime context round trips through durable state and stays strict" {
    const alloc = std.testing.allocator;
    const ordinary =
        test_state_head ++ "[{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[]},\"assistant\":\"world\",\"execution\":" ++ test_empty_execution ++ "}]" ++ test_state_tail;
    var ordinary_source = std.Io.Reader.fixed(ordinary);
    var state = try decodeState(alloc, &ordinary_source, .{});
    defer state.deinit(alloc);
    try std.testing.expect(state.history[0].assistant.user.runtime_context == null);

    var unstamped: std.Io.Writer.Allocating = .init(alloc);
    defer unstamped.deinit();
    _ = try encodeState(state, &unstamped.writer);
    try std.testing.expect(std.mem.find(u8, unstamped.written(), "runtime_context") == null);

    const context = "<runtime_context>\nbranch: main\n</runtime_context>";
    state.history[0].assistant.user.runtime_context = try alloc.dupe(u8, context);
    state.history[0].assistant.user.work_id = try alloc.dupe(u8, "work-1");
    var stamped: std.Io.Writer.Allocating = .init(alloc);
    defer stamped.deinit();
    _ = try encodeState(state, &stamped.writer);
    var stamped_source = std.Io.Reader.fixed(stamped.written());
    var restored = try decodeState(alloc, &stamped_source, .{});
    defer restored.deinit(alloc);
    try expectUserTurnEqual(state.history[0].assistant.user, restored.history[0].assistant.user);

    const without_work = session.HistoryTurn{ .interrupted = .{
        .user = .{ .text = @constCast("stop"), .runtime_context = @constCast(context) },
    } };
    var turn_bytes: std.Io.Writer.Allocating = .init(alloc);
    defer turn_bytes.deinit();
    try writeHistoryTurn(&turn_bytes.writer, without_work);
    var turn_value = try std.json.parseFromSlice(std.json.Value, alloc, turn_bytes.written(), .{});
    defer turn_value.deinit();
    const decoded = try parseHistoryTurn(alloc, turn_value.value);
    defer types.freeHistoryTurn(alloc, decoded);
    try expectUserTurnEqual(without_work.interrupted.user, decoded.interrupted.user);

    const invalid = [_][]const u8{
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[],\"runtime_context\":\"\"},\"assistant\":\"world\",\"execution\":" ++ test_empty_execution ++ "}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[],\"runtime_context\":null},\"assistant\":\"world\",\"execution\":" ++ test_empty_execution ++ "}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[],\"runtime_context\":\"ctx\",\"future\":1},\"assistant\":\"world\",\"execution\":" ++ test_empty_execution ++ "}",
    };
    for (invalid) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, parsed.value));
    }

    const stored = state.history[0].assistant.user.runtime_context.?;
    state.history[0].assistant.user.runtime_context = stored[0..0];
    try std.testing.expectError(error.InvalidDurableField, validateState(state));
    state.history[0].assistant.user.runtime_context = stored;
}

test "prompt correction metadata round trips through durable state and stays optional" {
    const alloc = std.testing.allocator;
    const ordinary =
        test_state_head ++ "[{\"kind\":\"assistant\",\"user\":{\"text\":\"open the file\",\"images\":[]},\"assistant\":\"done\",\"execution\":" ++ test_empty_execution ++ "}]" ++ test_state_tail;
    var ordinary_source = std.Io.Reader.fixed(ordinary);
    var state = try decodeState(alloc, &ordinary_source, .{});
    defer state.deinit(alloc);
    try std.testing.expect(state.history[0].assistant.user.correction == null);

    var uncorrected: std.Io.Writer.Allocating = .init(alloc);
    defer uncorrected.deinit();
    _ = try encodeState(state, &uncorrected.writer);
    try std.testing.expect(std.mem.find(u8, uncorrected.written(), "correction") == null);

    const edits = [_]types.PromptEdit{ .{ .from = "teh", .to = "the" }, .{ .from = "fiel", .to = "file" } };
    state.history[0].assistant.user.correction = try types.dupePromptCorrection(alloc, .{ .original = "open teh fiel", .edits = &edits });
    var corrected: std.Io.Writer.Allocating = .init(alloc);
    defer corrected.deinit();
    _ = try encodeState(state, &corrected.writer);
    var corrected_source = std.Io.Reader.fixed(corrected.written());
    var restored = try decodeState(alloc, &corrected_source, .{});
    defer restored.deinit(alloc);
    try expectUserTurnEqual(state.history[0].assistant.user, restored.history[0].assistant.user);
    try std.testing.expectEqualStrings("open the file", restored.history[0].assistant.user.text);
    try std.testing.expectEqualStrings("open teh fiel", restored.history[0].assistant.user.correction.?.original);

    const interrupted = session.HistoryTurn{ .interrupted = .{
        .user = .{ .text = @constCast("stop"), .correction = .{ .original = "stpo", .edits = &.{.{ .from = "stpo", .to = "stop" }} } },
    } };
    var turn_bytes: std.Io.Writer.Allocating = .init(alloc);
    defer turn_bytes.deinit();
    try writeHistoryTurn(&turn_bytes.writer, interrupted);
    var turn_value = try std.json.parseFromSlice(std.json.Value, alloc, turn_bytes.written(), .{});
    defer turn_value.deinit();
    const decoded = try parseHistoryTurn(alloc, turn_value.value);
    defer types.freeHistoryTurn(alloc, decoded);
    try expectUserTurnEqual(interrupted.interrupted.user, decoded.interrupted.user);

    const invalid = [_][]const u8{
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hi\",\"images\":[],\"correction\":null},\"assistant\":\"a\",\"execution\":" ++ test_empty_execution ++ "}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hi\",\"images\":[],\"correction\":{\"original\":\"\",\"edits\":[]}},\"assistant\":\"a\",\"execution\":" ++ test_empty_execution ++ "}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hi\",\"images\":[],\"correction\":{\"original\":\"hii\"}},\"assistant\":\"a\",\"execution\":" ++ test_empty_execution ++ "}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hi\",\"images\":[],\"correction\":{\"original\":\"hii\",\"edits\":[{\"from\":\"hii\"}]}},\"assistant\":\"a\",\"execution\":" ++ test_empty_execution ++ "}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hi\",\"images\":[],\"correction\":{\"original\":\"hii\",\"edits\":[],\"future\":1}},\"assistant\":\"a\",\"execution\":" ++ test_empty_execution ++ "}",
    };
    for (invalid) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, parsed.value));
    }
}

test "host turn origin round trips completed and interrupted history" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |host_continuation| {
        const user: session.UserTurn = .{
            .text = @constCast("Report the background result."),
            .host_continuation = host_continuation,
        };
        const turns = [_]session.HistoryTurn{
            .{ .assistant = .{ .user = user, .assistant = @constCast("Reported.") } },
            .{ .interrupted = .{ .user = user } },
        };
        for (turns) |turn| {
            var encoded: std.Io.Writer.Allocating = .init(alloc);
            defer encoded.deinit();
            try writeHistoryTurn(&encoded.writer, turn);
            try std.testing.expectEqual(host_continuation, std.mem.find(u8, encoded.written(), "\"host_continuation\":true") != null);
            const value = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
            defer value.deinit();
            const restored = try parseHistoryTurn(alloc, value.value);
            defer types.freeHistoryTurn(alloc, restored);
            try expectHistoryTurnEqual(turn, restored);
        }
    }
    for ([_][]const u8{ "null", "\"true\"", "1" }) |invalid| {
        const json = try std.fmt.allocPrint(alloc, "{{\"text\":\"report\",\"images\":[],\"host_continuation\":{s}}}", .{invalid});
        defer alloc.free(json);
        const value = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer value.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parseUserTurn(alloc, value.value));
    }
}

test "durable session IDs accept safe opaque basenames" {
    const valid_ids = [_][]const u8{
        "session.v3",
        ".hidden-session",
        "session..branch",
    };
    for (valid_ids) |id| try validateSessionId(id);

    var max_id: [255]u8 = undefined;
    @memset(&max_id, 'a');
    try validateSessionId(&max_id);

    const state = DurableSessionState{
        .id = max_id[0..],
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = @constCast("model"),
            .effort = .auto,
            .fast_mode = false,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    _ = try encodeState(state, &encoded.writer);

    var source = std.Io.Reader.fixed(encoded.written());
    var decoded = try decodeState(std.testing.allocator, &source, .{});
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &max_id, decoded.id);
}

test "durable session IDs reject unsafe basenames" {
    const invalid_ids = [_][]const u8{
        "",
        ".",
        "..",
        "path/session",
        "path\\session",
        "session:name",
        "session name",
    };
    for (invalid_ids) |id| {
        try std.testing.expectError(error.InvalidDurableField, validateSessionId(id));
    }

    const unsupported = [_]u8{ 0xff, 'a' };
    try std.testing.expectError(error.InvalidDurableField, validateSessionId(&unsupported));

    var too_long: [256]u8 = undefined;
    @memset(&too_long, 'a');
    try std.testing.expectError(error.InvalidDurableField, validateSessionId(&too_long));
}

test "durable state rejects invalid metadata fields before returning" {
    const alloc = std.testing.allocator;
    const invalid_documents = [_][]const u8{
        "{\"id\":\"../bad\",\"origin_workspace_root\":\"/tmp/a\",\"workspace_root\":\"/tmp/a\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"m\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[]" ++ test_state_tail,
        "{\"id\":\"good\",\"origin_workspace_root\":\"relative\",\"workspace_root\":\"/tmp/a\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"m\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[]" ++ test_state_tail,
        "{\"id\":\"good\",\"origin_workspace_root\":\"/tmp/a\",\"workspace_root\":\"/tmp/a\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\" en \",\"preferences\":{\"model\":\"m\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[]" ++ test_state_tail,
        "{\"id\":\"good\",\"origin_workspace_root\":\"/tmp/a\",\"workspace_root\":\"/tmp/a\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"m\",\"effort\":\"not valid\",\"fast_mode\":false},\"history\":[]" ++ test_state_tail,
        "{\"id\":\"good\",\"origin_workspace_root\":\"/tmp/a\",\"workspace_root\":\"/tmp/a\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\" m\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[]" ++ test_state_tail,
    };

    for (invalid_documents) |document| {
        var source = std.Io.Reader.fixed(document);
        try std.testing.expectError(error.InvalidDurableField, decodeState(alloc, &source, .{}));
    }
}

test "durable state rejects a context history start beyond the history" {
    const alloc = std.testing.allocator;
    const bytes = test_state_head ++ "[]" ++ ",\"total_input_tokens\":0,\"total_output_tokens\":0,\"context_history_start\":1,\"permission_state\":{\"schema_version\":2,\"next_generation\":1,\"rules\":[]}}";
    var source = std.Io.Reader.fixed(bytes);
    try std.testing.expectError(error.InvalidDurableField, decodeState(alloc, &source, .{}));
}

test "durable inline tool images preserve paired machines and unnamed provenance" {
    const alloc = std.testing.allocator;
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
    var images = [_]types.ToolImage{
        .{ .data = @constCast(png), .mime_type = @constCast("image/png"), .machine = @constCast("buildbox") },
        .{ .data = @constCast(png), .mime_type = @constCast("image/png"), .machine = @constCast("workstation") },
        .{ .data = @constCast(png), .mime_type = @constCast("image/png") },
    };
    var calls = [_]session.ToolCall{.{ .id = "capture", .name = "desktop", .arguments_json = "{}" }};
    var results = [_]session.PersistedToolResult{.{
        .tool_call_id = @constCast("capture"),
        .tool_name = @constCast("desktop"),
        .status = .success,
        .output = @constCast("snapshot"),
        .output_bytes = "snapshot".len,
        .stored_output_bytes = "snapshot".len,
        .tool_images = &images,
    }};
    var steps = [_]session.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeExecutionMemoryJson(&encoded.writer, .{ .tool_steps = &steps }, .durable);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    const decoded = try parseExecutionMemory(alloc, parsed.value);
    defer session.freeExecutionMemory(alloc, decoded);
    const stored = decoded.tool_steps[0].tool_results[0].tool_images;
    try std.testing.expectEqual(@as(usize, 3), stored.len);
    try std.testing.expectEqualStrings("buildbox", stored[0].machine.?);
    try std.testing.expectEqualStrings("workstation", stored[1].machine.?);
    try std.testing.expect(stored[2].machine == null);
    for (stored) |image| try std.testing.expectEqualStrings(png, image.data);
}

test "review feedback survives durable execution memory round trip" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |review_feedback| {
        var calls = [_]session.ToolCall{.{
            .id = "call-review",
            .name = "shell",
            .arguments_json = "{}",
        }};
        var results = [_]session.PersistedToolResult{.{
            .tool_call_id = @constCast("call-review"),
            .tool_name = @constCast("shell"),
            .status = .failure,
            .output = @constCast("Security review held this action."),
            .output_bytes = "Security review held this action.".len,
            .stored_output_bytes = "Security review held this action.".len,
            .review_feedback = review_feedback,
        }};
        var steps = [_]session.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeExecutionMemoryJson(&encoded.writer, .{ .tool_steps = &steps }, .durable);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseExecutionMemory(alloc, parsed.value);
        defer session.freeExecutionMemory(alloc, decoded);
        const result = decoded.tool_steps[0].tool_results[0];
        try std.testing.expectEqual(review_feedback, result.review_feedback);
        try std.testing.expectEqualStrings("Security review held this action.", result.output);
        try std.testing.expectEqual(session.PersistedToolStatus.failure, result.status);
    }
}

test "review feedback durable codec rejects invalid provenance and unknown fields" {
    const alloc = std.testing.allocator;
    var result = persistedResultForTest("call-review", "shell");
    result.status = .failure;
    result.review_feedback = true;
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeExecutionToolResult(&encoded.writer, result, .durable);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    const cases = [_]struct { status: []const u8, provider_native: bool, marker: std.json.Value }{
        .{ .status = "success", .provider_native = false, .marker = .{ .bool = true } },
        .{ .status = "failure", .provider_native = true, .marker = .{ .bool = true } },
        .{ .status = "failure", .provider_native = false, .marker = .null },
        .{ .status = "failure", .provider_native = false, .marker = .{ .integer = 1 } },
        .{ .status = "failure", .provider_native = false, .marker = .{ .string = "true" } },
    };
    for (cases) |case| {
        parsed.value.object.getPtr("status").?.* = .{ .string = case.status };
        parsed.value.object.getPtr("provider_native").?.* = .{ .bool = case.provider_native };
        parsed.value.object.getPtr("review_feedback").?.* = case.marker;
        try std.testing.expectError(error.InvalidSessionFormat, parseToolResult(alloc, parsed.value));
    }
    parsed.value.object.getPtr("status").?.* = .{ .string = "failure" };
    parsed.value.object.getPtr("review_feedback").?.* = .{ .bool = true };
    try parsed.value.object.put(parsed.arena.allocator(), "unknown_feedback", .{ .bool = true });
    try std.testing.expectError(error.InvalidSessionFormat, parseToolResult(alloc, parsed.value));
    for ([_]bool{ false, true }) |native| {
        var invalid = result;
        invalid.status = if (native) .failure else .success;
        invalid.provider_native = native;
        try std.testing.expectError(
            error.InvalidSessionFormat,
            writeExecutionToolResult(&encoded.writer, invalid, .durable),
        );
    }
}

test "execution memory codec preserves feedback replay summaries and presentations" {
    const alloc = std.testing.allocator;
    const provider_state = types.ProviderReplay{ .source = .{ .provider = test_bound_provider, .model = "test" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"kept\"}]" };
    var feedback = [_][]u8{@constCast("read it after writing")};
    const presentation_lines = [_]types.CommittedFilePresentationLine{
        .{ .kind = .addition, .new_line = 1, .text = "persisted line" },
        .{ .kind = .notice, .text = "… 118 lines omitted" },
    };
    var calls = [_]session.ToolCall{.{
        .id = @constCast("call_feedback"),
        .name = @constCast("write_file"),
        .arguments_json = @constCast("{\"path\":\"note.txt\"}"),
    }};
    var results = [_]session.PersistedToolResult{.{
        .tool_call_id = @constCast("call_feedback"),
        .tool_name = @constCast("write_file"),
        .status = .success,
        .output = @constCast("wrote note.txt"),
        .tool_image_handle = @constCast("saved-tool-image"),
        .output_bytes = 15,
        .stored_output_bytes = 15,
        .permission_feedback = feedback[0..],
        .committed_file_presentation = .{
            .path = "note.txt",
            .kind = .added,
            .lines = presentation_lines[0..],
            .additions = 120,
            .deletions = 0,
            .truncated = true,
            .after_content = "persisted line\n",
            .lifecycle_id = .{
                .turn_id = 9,
                .call_id = "call_feedback",
            },
        },
        .command_output_replay = .{ .available = .{
            .handle = "reirin-command-replay-private.bin",
            .framed_bytes = 321,
        } },
        .command_process_presentation = .{ .exit_code = 7 },
    }};
    var steps = [_]session.ToolExecutionStep{.{
        .provider_replay = provider_state,
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    var steering = [_]types.PersistedSteering{.{
        .text = @constCast("focus on persistence"),
        .assistant_prefix = @constCast("partial assistant"),
        .after_tool_step_count = 1,
    }};
    const turn: session.HistoryTurn = .{ .assistant = .{
        .provider_replay = provider_state,
        .user = .{ .text = @constCast("write a note") },
        .assistant = @constCast("done"),
        .execution = .{
            .tool_steps = steps[0..],
            .steering = steering[0..],
            .turn_summary = .{
                .started_at_ms = 100,
                .completed_at_ms = 250,
                .thinking_duration_ms = 40,
                .turn_duration_ms = 150,
                .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
            },
        },
    } };

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeHistoryTurn(&encoded.writer, turn);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"schema_version\":11") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"text\":\"focus on persistence\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"assistant_prefix\":\"partial assistant\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"after_tool_step_count\":1") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"permission_feedback\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"committed_file_presentation\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"command_output_replay\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "reirin-command-replay-private.bin") != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    const decoded = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, decoded);
    const decoded_result = decoded.assistant.execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqualStrings(provider_state.parts_json, decoded.assistant.provider_replay.?.parts_json);
    try std.testing.expectEqualStrings(provider_state.parts_json, decoded.assistant.execution.tool_steps[0].provider_replay.?.parts_json);
    try std.testing.expectEqualStrings("saved-tool-image", decoded_result.tool_image_handle.?);
    try std.testing.expectEqual(
        turn.assistant.execution.turn_summary,
        decoded.assistant.execution.turn_summary,
    );
    try std.testing.expectEqual(@as(usize, 1), decoded.assistant.execution.steering.len);
    try std.testing.expectEqualStrings(
        "focus on persistence",
        decoded.assistant.execution.steering[0].text,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        decoded.assistant.execution.steering[0].after_tool_step_count,
    );
    try std.testing.expectEqualStrings(
        "partial assistant",
        decoded.assistant.execution.steering[0].assistant_prefix.?,
    );
    try std.testing.expectEqual(@as(usize, 1), decoded_result.permission_feedback.len);
    try std.testing.expectEqualStrings("read it after writing", decoded_result.permission_feedback[0]);
    const presentation = decoded_result.committed_file_presentation orelse return error.TestExpectedPresentation;
    try std.testing.expectEqualStrings("note.txt", presentation.path);
    try std.testing.expectEqual(types.CommittedFilePresentationKind.added, presentation.kind);
    try std.testing.expectEqual(@as(usize, 2), presentation.lines.len);
    try std.testing.expectEqual(types.CommittedFilePresentationLineKind.notice, presentation.lines[1].kind);
    try std.testing.expectEqualStrings("… 118 lines omitted", presentation.lines[1].text);
    try std.testing.expectEqual(@as(usize, 120), presentation.additions);
    try std.testing.expectEqualStrings("persisted line\n", presentation.after_content.?);
    try std.testing.expectEqual(@as(u64, 9), presentation.lifecycle_id.?.turn_id);
    try std.testing.expectEqualStrings("call_feedback", presentation.lifecycle_id.?.call_id);
    const replay = decoded_result.command_output_replay orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expectEqualStrings("reirin-command-replay-private.bin", descriptor.handle);
    try std.testing.expectEqual(@as(usize, 321), descriptor.framed_bytes);
    try std.testing.expectEqual(
        types.CommandProcessPresentation{ .exit_code = 7 },
        decoded_result.command_process_presentation.?,
    );

    const invalid_steering = try std.mem.concat(alloc, u8, &.{
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[]},\"assistant\":\"done\",\"execution\":",
        "{\"schema_version\":11,\"tool_steps\":[],\"files\":[],\"steering\":[{\"text\":\"invalid\",\"assistant_prefix\":null,\"after_tool_step_count\":1}],\"turn_summary\":null}}",
    });
    defer alloc.free(invalid_steering);
    var invalid_parsed = try std.json.parseFromSlice(std.json.Value, alloc, invalid_steering, .{});
    defer invalid_parsed.deinit();
    try std.testing.expectError(
        error.InvalidSessionFormat,
        parseHistoryTurn(alloc, invalid_parsed.value),
    );
}

test "committed file presentation codec reads shipped and spilled shapes" {
    const alloc = std.testing.allocator;

    // Shipped shape: every record written by released reirin has exactly these
    // nine keys, with the snapshots inline and no content_handle key.
    const shipped =
        "{\"path\":\"note.txt\",\"kind\":\"added\",\"lines\":[{\"kind\":\"addition\",\"old_line\":null,\"new_line\":1,\"text\":\"line\"}],\"additions\":1,\"deletions\":0,\"truncated\":false,\"previous_content\":null,\"after_content\":\"line\\n\",\"lifecycle_id\":{\"turn_id\":9,\"call_id\":\"call_write\"}}";
    var shipped_parsed = try std.json.parseFromSlice(std.json.Value, alloc, shipped, .{});
    defer shipped_parsed.deinit();
    const shipped_presentation = try parseCommittedFilePresentation(alloc, shipped_parsed.value);
    defer types.freeCommittedFilePresentation(alloc, shipped_presentation);
    try std.testing.expectEqualStrings("note.txt", shipped_presentation.path);
    try std.testing.expectEqualStrings("line\n", shipped_presentation.after_content.?);
    try std.testing.expect(shipped_presentation.content_handle == null);

    // Spilled shape: snapshots live in the result store and the record
    // carries only the handle.
    const spilled =
        "{\"path\":\"note.txt\",\"kind\":\"edited\",\"lines\":[],\"additions\":1,\"deletions\":1,\"truncated\":false,\"previous_content\":null,\"after_content\":null,\"lifecycle_id\":null,\"content_handle\":\"diff-0123456789abcdef-0123456789abcdef.json\"}";
    var spilled_parsed = try std.json.parseFromSlice(std.json.Value, alloc, spilled, .{});
    defer spilled_parsed.deinit();
    const spilled_presentation = try parseCommittedFilePresentation(alloc, spilled_parsed.value);
    defer types.freeCommittedFilePresentation(alloc, spilled_presentation);
    try std.testing.expectEqualStrings(
        "diff-0123456789abcdef-0123456789abcdef.json",
        spilled_presentation.content_handle.?,
    );
    try std.testing.expect(spilled_presentation.previous_content == null);
    try std.testing.expect(spilled_presentation.after_content == null);

    const competing_sources =
        "{\"path\":\"note.txt\",\"kind\":\"edited\",\"lines\":[],\"additions\":1,\"deletions\":1,\"truncated\":false,\"previous_content\":\"inline\",\"after_content\":null,\"lifecycle_id\":null,\"content_handle\":\"diff-0123456789abcdef-0123456789abcdef.json\"}";
    var competing_parsed = try std.json.parseFromSlice(std.json.Value, alloc, competing_sources, .{});
    defer competing_parsed.deinit();
    try std.testing.expectError(
        error.InvalidSessionFormat,
        parseCommittedFilePresentation(alloc, competing_parsed.value),
    );

    // Unknown keys still fail closed.
    const unknown_key =
        "{\"path\":\"note.txt\",\"kind\":\"added\",\"lines\":[],\"additions\":1,\"deletions\":0,\"truncated\":false,\"previous_content\":null,\"after_content\":null,\"lifecycle_id\":null,\"surprise\":true}";
    var unknown_parsed = try std.json.parseFromSlice(std.json.Value, alloc, unknown_key, .{});
    defer unknown_parsed.deinit();
    try std.testing.expectError(
        error.InvalidSessionFormat,
        parseCommittedFilePresentation(alloc, unknown_parsed.value),
    );

    // The writer omits content_handle for unspilled presentations, keeping
    // the shipped 9-key shape readable by older builds.
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeExecutionFilePresentation(&out.writer, shipped_presentation, .durable);
    try std.testing.expect(std.mem.find(u8, out.written(), "content_handle") == null);
    var roundtrip_parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
    defer roundtrip_parsed.deinit();
    const roundtrip = try parseCommittedFilePresentation(alloc, roundtrip_parsed.value);
    defer types.freeCommittedFilePresentation(alloc, roundtrip);
    try std.testing.expectEqualStrings("line\n", roundtrip.after_content.?);
    try std.testing.expect(roundtrip.content_handle == null);

    // The writer emits the handle only when present, and it roundtrips.
    out.clearRetainingCapacity();
    try writeExecutionFilePresentation(&out.writer, spilled_presentation, .durable);
    try std.testing.expect(std.mem.find(
        u8,
        out.written(),
        "\"content_handle\":\"diff-0123456789abcdef-0123456789abcdef.json\"",
    ) != null);
    var spilled_roundtrip_parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
    defer spilled_roundtrip_parsed.deinit();
    const spilled_roundtrip = try parseCommittedFilePresentation(alloc, spilled_roundtrip_parsed.value);
    defer types.freeCommittedFilePresentation(alloc, spilled_roundtrip);
    try std.testing.expectEqualStrings(
        "diff-0123456789abcdef-0123456789abcdef.json",
        spilled_roundtrip.content_handle.?,
    );
}

fn checkSteeringAllocationFailures(alloc: Allocator) !void {
    const json =
        "[{\"text\":\"first\",\"assistant_prefix\":\"prefix one\",\"after_tool_step_count\":0}," ++
        "{\"text\":\"second\",\"assistant_prefix\":\"prefix two\",\"after_tool_step_count\":1}]";
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const steering = try parsePersistedSteering(alloc, parsed.value, 1);
    defer types.freePersistedSteering(alloc, steering);
    try std.testing.expectEqual(@as(usize, 2), steering.len);
}

test "steering parsing cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkSteeringAllocationFailures,
        .{},
    );
}

test "private codec preserves summary-only interrupted turns" {
    const alloc = std.testing.allocator;
    const summary = types.TurnSummary{
        .started_at_ms = 100,
        .completed_at_ms = 250,
        .thinking_duration_ms = 40,
        .turn_duration_ms = 150,
        .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
    };

    const turns = [_]session.HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("inspect repository") },
        .execution = .{ .turn_summary = summary },
    } }};

    for (turns) |turn| {
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, decoded);
        try std.testing.expectEqual(summary, types.historyTurnSummary(decoded).?);
    }
}

test "durable turn summary preserves reported cache counts and omits unreported ones" {
    const alloc = std.testing.allocator;
    const without_cache = "{\"started_at_ms\":100,\"completed_at_ms\":250,\"thinking_duration_ms\":40,\"turn_duration_ms\":150,\"token_progress\":{\"input_tokens\":12,\"output_tokens\":34,\"input_exact\":true,\"output_exact\":true}}";
    const cases = [_]struct { summary: types.TurnSummary, json: []const u8 }{
        .{
            .summary = .{
                .started_at_ms = 100,
                .completed_at_ms = 250,
                .thinking_duration_ms = 40,
                .turn_duration_ms = 150,
                .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
            },
            .json = without_cache,
        },
        .{
            .summary = .{
                .started_at_ms = 100,
                .completed_at_ms = 250,
                .thinking_duration_ms = 40,
                .turn_duration_ms = 150,
                .token_progress = .{ .input_tokens = 12, .output_tokens = 34, .cache_read_tokens = 640, .cache_write_tokens = 80 },
            },
            .json = "{\"started_at_ms\":100,\"completed_at_ms\":250,\"thinking_duration_ms\":40,\"turn_duration_ms\":150,\"token_progress\":{\"input_tokens\":12,\"output_tokens\":34,\"input_exact\":true,\"output_exact\":true,\"cache_read_tokens\":640,\"cache_write_tokens\":80}}",
        },
        .{
            .summary = .{
                .started_at_ms = 100,
                .completed_at_ms = 250,
                .thinking_duration_ms = 40,
                .turn_duration_ms = 150,
                .token_progress = .{ .input_tokens = 12, .output_tokens = 34, .cache_write_tokens = 0 },
            },
            .json = "{\"started_at_ms\":100,\"completed_at_ms\":250,\"thinking_duration_ms\":40,\"turn_duration_ms\":150,\"token_progress\":{\"input_tokens\":12,\"output_tokens\":34,\"input_exact\":true,\"output_exact\":true,\"cache_write_tokens\":0}}",
        },
    };
    for (cases) |case| {
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeTurnSummary(&encoded.writer, case.summary);
        try std.testing.expectEqualStrings(case.json, encoded.written());

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.summary, (try parseOptionalTurnSummary(parsed.value)).?);

        // The event log stores the same summary through std.json.
        const event_json = try std.json.Stringify.valueAlloc(alloc, case.summary, .{});
        defer alloc.free(event_json);
        try std.testing.expectEqualStrings(case.json, event_json);
        const event_decoded = try std.json.parseFromSlice(types.TurnSummary, alloc, event_json, .{});
        defer event_decoded.deinit();
        try std.testing.expectEqual(case.summary, event_decoded.value);
    }

    const unknown = "{\"started_at_ms\":100,\"completed_at_ms\":250,\"thinking_duration_ms\":40,\"turn_duration_ms\":150,\"token_progress\":{\"input_tokens\":12,\"output_tokens\":34,\"input_exact\":true,\"output_exact\":true,\"cache_tokens\":1}}";
    var parsed_unknown = try std.json.parseFromSlice(std.json.Value, alloc, unknown, .{});
    defer parsed_unknown.deinit();
    try std.testing.expectError(error.InvalidSessionFormat, parseOptionalTurnSummary(parsed_unknown.value));
    const null_cache = "{\"started_at_ms\":100,\"completed_at_ms\":250,\"thinking_duration_ms\":40,\"turn_duration_ms\":150,\"token_progress\":{\"input_tokens\":12,\"output_tokens\":34,\"input_exact\":true,\"output_exact\":true,\"cache_read_tokens\":null}}";
    var parsed_null = try std.json.parseFromSlice(std.json.Value, alloc, null_cache, .{});
    defer parsed_null.deinit();
    try std.testing.expectError(error.InvalidSessionFormat, parseOptionalTurnSummary(parsed_null.value));
}

test "evidence history codec preserves observed zero separately from unknown command status" {
    const alloc = std.testing.allocator;
    for ([_]?types.CommandProcessPresentation{ null, .{ .exit_code = 0 } }) |raw| {
        var calls = [_]session.ToolCall{.{
            .id = @constCast("call-zero"),
            .name = @constCast("shell"),
            .arguments_json = @constCast("{\"action\":\"run\",\"command\":\"true\"}"),
        }};
        var results = [_]session.PersistedToolResult{persistedResultForTest("call-zero", "shell")};
        results[0].command_process_presentation = raw;
        var steps = [_]session.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("run true") },
            .assistant = @constCast("done"),
            .execution = .{ .tool_steps = &steps },
        } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, decoded);
        try std.testing.expectEqualDeep(
            raw,
            decoded.assistant.execution.tool_steps[0].tool_results[0].command_process_presentation,
        );
    }
}

test "evidence command process presentation codec preserves every terminal cause" {
    const alloc = std.testing.allocator;
    const cases = [_]types.CommandProcessPresentation{
        .{ .exit_code = 0 },
        .{ .exit_code = 7 },
        .{ .signal = 9 },
        .timed_out,
        .output_capture_failed,
    };
    for (cases) |case| {
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeOptionalCommandProcessPresentation(&encoded.writer, case);

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(
            case,
            (try parseOptionalCommandProcessPresentation(parsed.value)).?,
        );
    }
}

test "terminal action presentation codec preserves return and failure causes" {
    const alloc = std.testing.allocator;
    const cases = [_]types.TerminalActionPresentation{
        .{ .returned = .started },
        .{ .returned = .condition_met },
        .{ .returned = .safety_ceiling },
        .{ .returned = .cancelled },
        .{ .returned = .{ .exited = 7 } },
        .{ .returned = .{ .signal = 9 } },
        .{ .failed = .session_not_found },
        .{ .failed = .capacity_exceeded },
    };
    for (cases) |case| {
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeOptionalTerminalActionPresentation(&encoded.writer, case);

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(
            case,
            (try parseOptionalTerminalActionPresentation(parsed.value)).?,
        );
    }
}

test "durable cancellation provenance omits the default origin and keeps the terminal reason" {
    const alloc = std.testing.allocator;
    const record = "{\"kind\":\"interrupted\",\"user\":{\"text\":\"request\",\"images\":[]},\"assistant\":\"partial\",\"tool_call\":null,\"completed_tool_names\":[],\"terminal_reason\":\"cancelled\"}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, record, .{});
    defer parsed.deinit();
    const turn = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, turn);
    try std.testing.expectEqual(types.CancellationOrigin.turn, turn.interrupted.cancellation_origin);
    try std.testing.expectEqual(types.InterruptedTerminalReason.cancelled, turn.interrupted.terminal_reason);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeHistoryTurn(&out.writer, turn);
    try std.testing.expectEqualStrings(record, out.written());

    const without_reason = "{\"kind\":\"interrupted\",\"user\":{\"text\":\"request\",\"images\":[]},\"assistant\":\"partial\",\"tool_call\":null,\"completed_tool_names\":[]}";
    var missing = try std.json.parseFromSlice(std.json.Value, alloc, without_reason, .{});
    defer missing.deinit();
    try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, missing.value));
}

test "durable cancellation provenance roundtrips and cleans allocation failures" {
    const Case = struct {
        fn run(alloc: Allocator, origin: types.CancellationOrigin, reason: types.InterruptedTerminalReason) !void {
            const turn: session.HistoryTurn = .{ .interrupted = .{
                .user = .{ .text = @constCast("request") },
                .assistant = @constCast("partial"),
                .terminal_reason = reason,
                .cancellation_origin = origin,
            } };
            const copy = try session.dupeHistoryTurn(alloc, turn);
            defer session.freeHistoryTurn(alloc, copy);
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            // This in-memory writer reports injected allocation failure as WriteFailed.
            writeHistoryTurn(&out.writer, copy) catch |err|
                return if (err == error.WriteFailed) error.OutOfMemory else err;
            try std.testing.expectEqual(origin == .compaction, std.mem.find(u8, out.written(), "\"cancellation_origin\"") != null);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
            defer parsed.deinit();
            const decoded = try parseHistoryTurn(alloc, parsed.value);
            defer session.freeHistoryTurn(alloc, decoded);
            try std.testing.expectEqual(origin, decoded.interrupted.cancellation_origin);
            try std.testing.expectEqual(reason, decoded.interrupted.terminal_reason);
            try std.testing.expectEqualStrings("request", decoded.interrupted.user.text);
            try std.testing.expectEqualStrings("partial", decoded.interrupted.assistant.?);
            var again: std.Io.Writer.Allocating = .init(alloc);
            defer again.deinit();
            writeHistoryTurn(&again.writer, decoded) catch |err|
                return if (err == error.WriteFailed) error.OutOfMemory else err;
            try std.testing.expectEqualStrings(out.written(), again.written());
        }
    };
    for (std.enums.values(types.CancellationOrigin)) |origin| {
        for (std.enums.values(types.InterruptedTerminalReason)) |reason| {
            try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{ origin, reason });
        }
    }
}

test "durable cancellation provenance accepts explicit turn and rejects invalid or unknown fields" {
    const alloc = std.testing.allocator;
    const prefix = "{\"kind\":\"interrupted\",\"user\":{\"text\":\"request\",\"images\":[]},\"assistant\":\"partial\",\"tool_call\":null,\"completed_tool_names\":[\"read_file\"],\"terminal_reason\":\"cancelled\",\"cancellation_origin\":";
    for ([_][]const u8{ "\"turn\"", "\"compaction\"", "\"unknown\"", "null", "0", "true", "{}", "[]", "\"compaction\",\"unknown_field\":true" }, 0..) |value, i| {
        const bytes = try std.fmt.allocPrint(alloc, "{s}{s}}}", .{ prefix, value });
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        if (i < 2) {
            const turn = try parseHistoryTurn(alloc, parsed.value);
            defer session.freeHistoryTurn(alloc, turn);
            try std.testing.expectEqual(if (i == 0) types.CancellationOrigin.turn else .compaction, turn.interrupted.cancellation_origin);
        } else {
            try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, parsed.value));
        }
    }
}

test "durable history rejects unknown fields instead of silently dropping bytes" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"kind\":\"compacted_summary\",\"summary\":\"kept\",\"removed_turn_count\":1,\"compaction_count\":1,\"future_bytes\":\"lost\"}",
        .{},
    );
    defer parsed.deinit();

    try std.testing.expectError(
        error.InvalidSessionFormat,
        parseHistoryTurn(alloc, parsed.value),
    );
}

test "durable compacted summary round-trips snapcompact frame references" {
    const alloc = std.testing.allocator;
    var frames = [_]types.ImageAttachment{.{
        .id = 4,
        .path = @constCast("snapcompact://frame-4"),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast("/home/u/.reirin/sessions/s/images/image-4-aaaaaaaaaaaaaaaa.bin"),
        .snapshot_sha256 = @constCast("a" ** 64),
    }};
    const turn: session.HistoryTurn = .{ .compacted_summary = .{
        .summary = @constCast("<context_handoff>guide</context_handoff>"),
        .removed_turn_count = 2,
        .compaction_count = 1,
        .frames = &frames,
    } };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeHistoryTurn(&encoded.writer, turn);
    // Only the session-relative locator is written, never the absolute path.
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"snapshot_path\":\"images/image-4-aaaaaaaaaaaaaaaa.bin\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "/home/u") == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    const decoded = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, decoded);
    try std.testing.expect(decoded.compacted_summary.snapcompact_archive == null);
    const frame = decoded.compacted_summary.frames[0];
    try std.testing.expectEqual(@as(usize, 1), decoded.compacted_summary.frames.len);
    try std.testing.expectEqual(@as(usize, 4), frame.id);
    try std.testing.expectEqualStrings("images/image-4-aaaaaaaaaaaaaaaa.bin", frame.snapshot_path.?);
    try std.testing.expectEqualStrings("a" ** 64, frame.snapshot_sha256.?);
    try std.testing.expectEqualStrings("image/png", frame.media_type);

    // Text-only summaries keep their exact legacy encoding.
    var plain: std.Io.Writer.Allocating = .init(alloc);
    defer plain.deinit();
    var no_frames = turn;
    no_frames.compacted_summary.frames = &.{};
    try writeHistoryTurn(&plain.writer, no_frames);
    try std.testing.expect(std.mem.find(u8, plain.written(), "frames") == null);
}

test "compacted summaries that removed turns reload as incomplete" {
    const alloc = std.testing.allocator;
    var known_messages = [_][]u8{@constCast("newer exact request")};
    const incomplete: session.HistoryTurn = .{ .compacted_summary = .{
        .summary = @constCast("summary of removed turns"),
        .removed_turn_count = 3,
        .compaction_count = 2,
        .root_user_messages = &known_messages,
        .root_user_messages_complete = true,
        .permission_feedback = &known_messages,
        .permission_feedback_complete = true,
    } };
    const untouched: session.HistoryTurn = .{ .compacted_summary = .{
        .summary = @constCast("nothing removed"),
        .removed_turn_count = 0,
        .compaction_count = 1,
    } };
    for ([_]struct { turn: session.HistoryTurn, complete: bool }{
        .{ .turn = incomplete, .complete = false },
        .{ .turn = untouched, .complete = true },
    }) |case| {
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, case.turn);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const reloaded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, reloaded);
        try std.testing.expectEqual(case.complete, reloaded.compacted_summary.root_user_messages_complete);
        try std.testing.expectEqual(case.complete, reloaded.compacted_summary.permission_feedback_complete);
        try std.testing.expectEqual(@as(usize, 0), reloaded.compacted_summary.root_user_messages.len);
        try std.testing.expectEqual(@as(usize, 0), reloaded.compacted_summary.permission_feedback.len);
    }
}

fn persistedResultForTest(call_id: []const u8, tool_name: []const u8) session.PersistedToolResult {
    return .{
        .tool_call_id = @constCast(call_id),
        .tool_name = @constCast(tool_name),
        .status = .success,
        .output = @constCast("stale"),
        .output_bytes = 5,
        .stored_output_bytes = 5,
        .truncated = false,
        .provider_native = false,
        .created_at_ms = 1,
    };
}

fn expectMalformedPairRejected(
    calls: []session.ToolCall,
    results: []session.PersistedToolResult,
) !void {
    var steps = [_]session.ToolExecutionStep{.{
        .tool_calls = calls,
        .tool_results = results,
    }};
    const turn: session.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("inspect") },
        .assistant = @constCast("failed"),
        .execution = .{ .tool_steps = steps[0..] },
    } };

    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer mem_utils.deinitWriter(&encoded);
    try writeHistoryTurn(&encoded.writer, turn);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded.written(), .{});
    defer parsed.deinit();
    try std.testing.expectError(
        error.InvalidSessionFormat,
        parseHistoryTurn(std.testing.allocator, parsed.value),
    );
}

fn checkCurrentToolArgumentRepairAllocationFailures(alloc: Allocator) !void {
    var feedback = [_][]u8{@constCast("read the repaired file")};
    var calls = [_]session.ToolCall{.{
        .id = @constCast("call_bad"),
        .name = @constCast("read_file"),
        .arguments_json = @constCast("{\"depth\":1,\"depth\":2}"),
    }};
    var results = [_]session.PersistedToolResult{persistedResultForTest("call_bad", "read_file")};
    results[0].permission_feedback = feedback[0..];
    var steps = [_]session.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const turn: session.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("inspect") },
        .assistant = @constCast("failed"),
        .execution = .{ .tool_steps = steps[0..] },
    } };

    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer mem_utils.deinitWriter(&encoded);
    try writeHistoryTurn(&encoded.writer, turn);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        encoded.written(),
        .{},
    );
    defer parsed.deinit();

    const decoded = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, decoded);
    const step = decoded.assistant.execution.tool_steps[0];
    try std.testing.expectEqualStrings("{}", step.tool_calls[0].arguments_json);
    try std.testing.expectEqual(session.PersistedToolStatus.failure, step.tool_results[0].status);
    try std.testing.expectEqual(@as(usize, 1), step.tool_results[0].permission_feedback.len);
}

test "durable history rejects retired kinds and unknown interrupted fields" {
    const alloc = std.testing.allocator;
    const invalid = [_][]const u8{
        "{\"kind\":\"background_command\",\"user\":{\"text\":\"run\",\"images\":[]},\"log_path\":\"/tmp/log\",\"expect_url\":false,\"url\":null,\"background_record_id\":null}",
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":null,\"completed_tool_names\":[],\"terminal_reason\":\"cancelled\",\"future\":true}",
    };
    for (invalid) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, parsed.value));
    }

    const interrupted = "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":\"candidate\",\"tool_call\":null,\"completed_tool_names\":[],\"terminal_reason\":\"cancelled\",\"execution\":" ++ test_empty_execution ++ "}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, interrupted, .{});
    defer parsed.deinit();
    const turn = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, turn);
    try std.testing.expectEqualStrings("candidate", turn.interrupted.assistant.?);
    try std.testing.expect(turn.interrupted.execution.isEmpty());
}

test "interrupted command presentation is strict and round trips" {
    const alloc = std.testing.allocator;
    const turn: session.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("stop") },
        .tool_call = .{
            .id = "call-command",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"slow\"}",
        },
        .cancelled_command = .{
            .output_replay = .{ .available = .{
                .handle = "reirin-command-replay.bin",
                .framed_bytes = 42,
            } },
            .command_artifact_handle = "reirin-command.log",
        },
    } };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeHistoryTurn(&encoded.writer, turn);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    const decoded = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, decoded);
    const presentation = decoded.interrupted.cancelled_command.?;
    const descriptor = switch (presentation.output_replay.?) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expectEqualStrings("reirin-command-replay.bin", descriptor.handle);
    try std.testing.expectEqual(@as(usize, 42), descriptor.framed_bytes);
    try std.testing.expectEqualStrings("reirin-command.log", presentation.command_artifact_handle.?);
    try std.testing.expectEqual(types.InterruptedTerminalReason.cancelled, decoded.interrupted.terminal_reason);

    const failed_turn: session.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("stream") },
        .assistant = @constCast("partial"),
        .terminal_reason = .failed,
    } };
    var failed_encoded: std.Io.Writer.Allocating = .init(alloc);
    defer failed_encoded.deinit();
    try writeHistoryTurn(&failed_encoded.writer, failed_turn);
    try std.testing.expect(std.mem.find(u8, failed_encoded.written(), "\"terminal_reason\":\"failed\"") != null);
    var failed_parsed = try std.json.parseFromSlice(std.json.Value, alloc, failed_encoded.written(), .{});
    defer failed_parsed.deinit();
    const failed_decoded = try parseHistoryTurn(alloc, failed_parsed.value);
    defer session.freeHistoryTurn(alloc, failed_decoded);
    try std.testing.expectEqual(types.InterruptedTerminalReason.failed, failed_decoded.interrupted.terminal_reason);

    const zero_output =
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]}," ++
        "\"assistant\":null,\"tool_call\":{\"id\":\"call\",\"name\":\"shell\"," ++
        "\"arguments_json\":\"{\\\"action\\\":\\\"run\\\"}\",\"provider_result\":null},\"completed_tool_names\":[],\"terminal_reason\":\"cancelled\"," ++
        "\"cancelled_command\":{\"output_replay\":null,\"command_artifact_handle\":null}}";
    var zero_parsed = try std.json.parseFromSlice(std.json.Value, alloc, zero_output, .{});
    defer zero_parsed.deinit();
    const zero_turn = try parseHistoryTurn(alloc, zero_parsed.value);
    defer session.freeHistoryTurn(alloc, zero_turn);
    try std.testing.expect(zero_turn.interrupted.cancelled_command != null);
    try std.testing.expectEqual(types.InterruptedTerminalReason.cancelled, zero_turn.interrupted.terminal_reason);

    const invalid = [_][]const u8{
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":null,\"completed_tool_names\":[],\"terminal_reason\":\"cancelled\",\"cancelled_command\":{\"output_replay\":null,\"command_artifact_handle\":null}}",
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":{\"id\":\"call\",\"name\":\"read_file\",\"arguments_json\":\"{}\",\"provider_result\":null},\"completed_tool_names\":[],\"terminal_reason\":\"cancelled\",\"cancelled_command\":{\"output_replay\":null,\"command_artifact_handle\":null}}",
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":{\"id\":\"call\",\"name\":\"shell\",\"arguments_json\":\"{\\\"action\\\":\\\"run\\\"}\",\"provider_result\":null},\"completed_tool_names\":[],\"terminal_reason\":\"cancelled\",\"cancelled_command\":{\"output_replay\":null,\"command_artifact_handle\":null,\"future\":true}}",
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":{\"id\":\"call\",\"name\":\"shell\",\"arguments_json\":\"{\\\"action\\\":\\\"run\\\"}\",\"provider_result\":null},\"completed_tool_names\":[],\"terminal_reason\":\"failed\",\"cancelled_command\":{\"output_replay\":null,\"command_artifact_handle\":null}}",
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":null,\"completed_tool_names\":[],\"terminal_reason\":\"future\"}",
    };
    for (invalid) |json| {
        var invalid_parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer invalid_parsed.deinit();
        try std.testing.expectError(
            error.InvalidSessionFormat,
            parseHistoryTurn(alloc, invalid_parsed.value),
        );
    }
}

fn expectStateEqual(expected: DurableSessionState, actual: DurableSessionState) !void {
    try std.testing.expectEqualStrings(expected.id, actual.id);
    try std.testing.expectEqualStrings(expected.origin_workspace_root, actual.origin_workspace_root);
    try std.testing.expectEqualStrings(expected.workspace_root, actual.workspace_root);
    try std.testing.expectEqual(expected.created_at_ms, actual.created_at_ms);
    try std.testing.expectEqual(expected.updated_at_ms, actual.updated_at_ms);
    try std.testing.expectEqualStrings(expected.conversation_language.view(), actual.conversation_language.view());
    try std.testing.expectEqualStrings(expected.preferences.model, actual.preferences.model);
    try std.testing.expectEqual(expected.preferences.provider, actual.preferences.provider);
    try std.testing.expectEqual(expected.preferences.effort, actual.preferences.effort);
    try std.testing.expectEqual(expected.preferences.fast_mode, actual.preferences.fast_mode);
    try std.testing.expectEqual(expected.context_history_start, actual.context_history_start);
    try std.testing.expectEqual(expected.total_input_tokens, actual.total_input_tokens);
    try std.testing.expectEqual(expected.total_output_tokens, actual.total_output_tokens);
    try std.testing.expectEqual(expected.subagent_child, actual.subagent_child);
    try expectPermissionStateEqual(expected.permission_state, actual.permission_state);
    try std.testing.expectEqual(expected.last_subagent_work_id != null, actual.last_subagent_work_id != null);
    if (expected.last_subagent_work_id) |work_id| {
        try std.testing.expectEqualStrings(work_id, actual.last_subagent_work_id.?);
    }
    try std.testing.expectEqual(expected.usage != null, actual.usage != null);
    if (expected.usage) |expected_usage| {
        var expected_json: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer mem_utils.deinitWriter(&expected_json);
        try session_usage.writeSnapshot(&expected_json.writer, expected_usage);
        var actual_json: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer mem_utils.deinitWriter(&actual_json);
        try session_usage.writeSnapshot(&actual_json.writer, actual.usage.?);
        try std.testing.expectEqualStrings(expected_json.written(), actual_json.written());
    }
    try std.testing.expectEqual(expected.history.len, actual.history.len);
    for (expected.history, actual.history) |expected_turn, actual_turn| {
        try expectHistoryTurnEqual(expected_turn, actual_turn);
    }
}

fn expectPermissionStateEqual(
    expected: session_permission_state.State,
    actual: session_permission_state.State,
) !void {
    try std.testing.expectEqual(expected.version, actual.version);
    try std.testing.expectEqual(expected.next_generation, actual.next_generation);
    try std.testing.expectEqual(expected.rules.items.len, actual.rules.items.len);
    for (expected.rules.items, actual.rules.items) |expected_rule, actual_rule| {
        try std.testing.expectEqual(expected_rule.id, actual_rule.id);
        try std.testing.expectEqual(expected_rule.key.kind, actual_rule.key.kind);
        try std.testing.expectEqualSlices(u8, &expected_rule.key.digest, &actual_rule.key.digest);
        try std.testing.expectEqualSlices(u8, expected_rule.key.canonical, actual_rule.key.canonical);
        try std.testing.expectEqualStrings(expected_rule.display_identity, actual_rule.display_identity);
        try std.testing.expectEqual(expected_rule.decision, actual_rule.decision);
        try std.testing.expectEqual(expected_rule.generation, actual_rule.generation);
    }
}

fn expectHistoryTurnEqual(expected: session.HistoryTurn, actual: session.HistoryTurn) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .compacted_summary => |entry| {
            try std.testing.expectEqualSlices(u8, entry.summary, actual.compacted_summary.summary);
            try std.testing.expectEqual(entry.removed_turn_count, actual.compacted_summary.removed_turn_count);
            try std.testing.expectEqual(entry.compaction_count, actual.compacted_summary.compaction_count);
            try std.testing.expect(!actual.compacted_summary.root_user_messages_complete);
            try std.testing.expectEqual(
                @as(usize, 0),
                actual.compacted_summary.root_user_messages.len,
            );
            try std.testing.expect(!actual.compacted_summary.permission_feedback_complete);
            try std.testing.expectEqual(
                @as(usize, 0),
                actual.compacted_summary.permission_feedback.len,
            );
        },
        .assistant => |entry| {
            const got = actual.assistant;
            try expectUserTurnEqual(entry.user, got.user);
            try std.testing.expectEqualSlices(u8, entry.assistant, got.assistant);
            try std.testing.expectEqual(entry.assistant_created_at_ms, got.assistant_created_at_ms);
            try expectExecutionMemoryEqual(entry.execution, got.execution);
        },
        .interrupted => |entry| {
            const got = actual.interrupted;
            try expectUserTurnEqual(entry.user, got.user);
            try expectOptionalBytesEqual(entry.assistant, got.assistant);
            try std.testing.expectEqual(entry.assistant_created_at_ms, got.assistant_created_at_ms);
            try std.testing.expectEqual(entry.tool_call != null, got.tool_call != null);
            if (entry.tool_call) |call| try expectToolCallEqual(call, got.tool_call.?);
            try std.testing.expectEqual(entry.completed_tool_names.len, got.completed_tool_names.len);
            for (entry.completed_tool_names, got.completed_tool_names) |name, got_name| {
                try std.testing.expectEqualSlices(u8, name, got_name);
            }
            try expectExecutionMemoryEqual(entry.execution, got.execution);
            try std.testing.expectEqualDeep(entry.cancelled_command, got.cancelled_command);
            try std.testing.expectEqual(entry.terminal_reason, got.terminal_reason);
        },
    }
}

fn expectExecutionMemoryEqual(expected: session.ExecutionMemory, actual: session.ExecutionMemory) !void {
    try std.testing.expectEqual(expected.turn_summary, actual.turn_summary);
    try std.testing.expectEqualDeep(expected.cot_reviews, actual.cot_reviews);
    try std.testing.expectEqual(expected.steering.len, actual.steering.len);
    for (expected.steering, actual.steering) |steering, got_steering| {
        try std.testing.expectEqualSlices(u8, steering.text, got_steering.text);
        try expectOptionalBytesEqual(steering.assistant_prefix, got_steering.assistant_prefix);
        try std.testing.expectEqual(steering.created_at_ms, got_steering.created_at_ms);
        try std.testing.expectEqual(steering.assistant_prefix_created_at_ms, got_steering.assistant_prefix_created_at_ms);
        try expectOptionalBytesEqual(steering.host_reminder_notice, got_steering.host_reminder_notice);
        try expectOptionalBytesEqual(steering.presentation_id, got_steering.presentation_id);
        try std.testing.expectEqual(steering.after_tool_step_count, got_steering.after_tool_step_count);
        try std.testing.expectEqual(steering.delivery, got_steering.delivery);
        try std.testing.expectEqual(steering.root_user_authority, got_steering.root_user_authority);
    }
    try std.testing.expectEqual(expected.tool_steps.len, actual.tool_steps.len);
    for (expected.tool_steps, actual.tool_steps) |step, got_step| {
        try expectOptionalBytesEqual(step.assistant, got_step.assistant);
        try std.testing.expectEqual(step.created_at_ms, got_step.created_at_ms);
        try std.testing.expectEqual(step.assistant_created_at_ms, got_step.assistant_created_at_ms);
        try std.testing.expectEqual(step.tool_calls.len, got_step.tool_calls.len);
        for (step.tool_calls, got_step.tool_calls) |call, got_call| try expectToolCallEqual(call, got_call);
        try std.testing.expectEqual(step.tool_results.len, got_step.tool_results.len);
        for (step.tool_results, got_step.tool_results) |result, got_result| {
            try std.testing.expectEqualSlices(u8, result.tool_call_id, got_result.tool_call_id);
            try std.testing.expectEqualSlices(u8, result.tool_name, got_result.tool_name);
            try std.testing.expectEqual(result.status, got_result.status);
            try std.testing.expectEqualSlices(u8, result.output, got_result.output);
            try expectOptionalBytesEqual(result.output_handle, got_result.output_handle);
            try expectOptionalBytesEqual(result.preview, got_result.preview);
            try std.testing.expectEqual(result.output_bytes, got_result.output_bytes);
            try std.testing.expectEqual(result.stored_output_bytes, got_result.stored_output_bytes);
            try std.testing.expectEqual(result.truncated, got_result.truncated);
            try std.testing.expectEqual(result.provider_native, got_result.provider_native);
            try std.testing.expectEqual(result.review_feedback, got_result.review_feedback);
            try std.testing.expectEqual(result.created_at_ms, got_result.created_at_ms);
        }
    }
    try std.testing.expectEqual(expected.files.len, actual.files.len);
    for (expected.files, actual.files) |file, got_file| {
        try std.testing.expectEqualSlices(u8, file.path, got_file.path);
        try expectOptionalBytesEqual(file.new_path, got_file.new_path);
        try std.testing.expectEqualSlices(u8, file.tool_call_id, got_file.tool_call_id);
        try std.testing.expectEqualSlices(u8, file.tool_name, got_file.tool_name);
        try std.testing.expectEqual(file.action, got_file.action);
        try std.testing.expectEqual(file.status, got_file.status);
        try std.testing.expectEqual(file.model_view_covers_full_file, got_file.model_view_covers_full_file);
        try std.testing.expectEqual(file.stale, got_file.stale);
    }
}

fn expectUserTurnEqual(expected: session.UserTurn, actual: session.UserTurn) !void {
    try std.testing.expectEqualSlices(u8, expected.text, actual.text);
    try std.testing.expectEqual(expected.skills.len, actual.skills.len);
    for (expected.skills, actual.skills) |name, got| try std.testing.expectEqualStrings(name, got);
    try expectOptionalBytesEqual(expected.presentation_id, actual.presentation_id);
    try std.testing.expectEqual(expected.root_turn_id, actual.root_turn_id);
    try std.testing.expectEqual(expected.continuation, actual.continuation);
    try std.testing.expectEqual(expected.host_continuation, actual.host_continuation);
    try expectOptionalBytesEqual(expected.work_id, actual.work_id);
    try expectOptionalBytesEqual(expected.runtime_context, actual.runtime_context);
    try std.testing.expectEqual(expected.correction == null, actual.correction == null);
    if (expected.correction) |correction| {
        const got = actual.correction.?;
        try std.testing.expectEqualSlices(u8, correction.original, got.original);
        try std.testing.expectEqual(correction.edits.len, got.edits.len);
        for (correction.edits, got.edits) |edit, got_edit| {
            try std.testing.expectEqualSlices(u8, edit.from, got_edit.from);
            try std.testing.expectEqualSlices(u8, edit.to, got_edit.to);
        }
    }
    try std.testing.expectEqual(expected.images.len, actual.images.len);
    for (expected.images, actual.images) |image, got| {
        try std.testing.expectEqual(image.id, got.id);
        try std.testing.expectEqualSlices(u8, image.path, got.path);
        try std.testing.expectEqualSlices(u8, image.media_type, got.media_type);
        try expectOptionalBytesEqual(image.snapshot_path, got.snapshot_path);
        try expectOptionalBytesEqual(image.snapshot_sha256, got.snapshot_sha256);
        try expectOptionalBytesEqual(image.inline_data, got.inline_data);
    }
}

fn expectToolCallEqual(expected: session.ToolCall, actual: session.ToolCall) !void {
    try std.testing.expectEqualSlices(u8, expected.id, actual.id);
    try std.testing.expectEqualSlices(u8, expected.name, actual.name);
    try std.testing.expectEqualSlices(u8, expected.arguments_json, actual.arguments_json);
    try expectOptionalBytesEqual(expected.provider_result, actual.provider_result);
}

fn expectOptionalBytesEqual(expected: anytype, actual: @TypeOf(expected)) !void {
    try std.testing.expectEqual(expected != null, actual != null);
    if (expected) |bytes| try std.testing.expectEqualSlices(u8, bytes, actual.?);
}

test "durable image snapshots serialize as session-relative locators" {
    const alloc = std.testing.allocator;
    var images = [_]session.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/Users/private/source.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast("/tmp/reirin/sessions/session-id/images/image-1-deadbeef.bin"),
        .snapshot_sha256 = @constCast("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"),
    }};
    const turn: session.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("[Image #1]"), .images = &images },
        .assistant = @constCast("done"),
    } };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();

    try writeHistoryTurn(&encoded.writer, turn);

    try std.testing.expect(std.mem.find(
        u8,
        encoded.written(),
        "/tmp/reirin/sessions/session-id/images",
    ) == null);
    try std.testing.expect(std.mem.find(
        u8,
        encoded.written(),
        "\"snapshot_path\":\"images/image-1-deadbeef.bin\"",
    ) != null);
}

test "inline image bytes round trip through the history turn codec" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\ninline-bytes";
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(png, &digest, .{});
    const digest_hex = std.fmt.bytesToHex(digest, .lower);
    var images = [_]session.ImageAttachment{.{
        .id = 2,
        .path = @constCast("inline://image-2"),
        .media_type = @constCast("image/png"),
        .snapshot_sha256 = @constCast(&digest_hex),
        .inline_data = @constCast(png),
    }};
    const turn: session.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("look [Image #2]"), .images = &images },
        .assistant = @constCast("done"),
    } };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();

    try writeHistoryTurn(&encoded.writer, turn);
    // Inline bytes are embedded base64; no filesystem locator appears.
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"inline_data\":{") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"snapshot_path\":null") != null);

    var parsed_value = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed_value.deinit();
    const decoded = try parseHistoryTurn(alloc, parsed_value.value);
    defer types.freeHistoryTurn(alloc, decoded);
    try expectUserTurnEqual(turn.assistant.user, decoded.assistant.user);
}

test "inline image parsing rejects missing digest and mismatched bytes" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\ninline-bytes";
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(png, &digest, .{});
    const digest_hex = std.fmt.bytesToHex(digest, .lower);
    const wrong_digest = "0" ** (Sha256.digest_length * 2);

    const Template = struct {
        snapshot_sha256: ?[]const u8,
        media_type: []const u8,
        bytes: []const u8,
    };
    const cases = [_]Template{
        // Inline bytes without their digest cannot be verified at request time.
        .{ .snapshot_sha256 = null, .media_type = "image/png", .bytes = png },
        // Bytes must sniff to the declared media type.
        .{ .snapshot_sha256 = &digest_hex, .media_type = "image/jpeg", .bytes = png },
        // Empty and un sniffable payloads are not images.
        .{ .snapshot_sha256 = &digest_hex, .media_type = "image/png", .bytes = "" },
        .{ .snapshot_sha256 = &digest_hex, .media_type = "image/png", .bytes = "plain text" },
        // A digest mismatch alone does not fail the codec parse (the payload
        // envelope covers integrity), but the bytes must stay image-shaped.
        .{ .snapshot_sha256 = wrong_digest, .media_type = "image/png", .bytes = png },
    };
    const expect_failure = [_]bool{ true, true, true, true, false };
    for (cases, expect_failure) |case, should_fail| {
        var images = [_]session.ImageAttachment{.{
            .id = 1,
            .path = @constCast("inline://image-1"),
            .media_type = @constCast(case.media_type),
            .snapshot_sha256 = if (case.snapshot_sha256) |value| @constCast(value) else null,
            .inline_data = @constCast(case.bytes),
        }};
        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("[Image #1]"), .images = &images },
            .assistant = @constCast("done"),
        } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        var parsed_value = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed_value.deinit();
        if (should_fail) {
            try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, parsed_value.value));
        } else {
            const decoded = try parseHistoryTurn(alloc, parsed_value.value);
            types.freeHistoryTurn(alloc, decoded);
        }
    }
}

test "recovery checkpoint round trips through durable state" {
    const alloc = std.testing.allocator;
    var remote = model_provider.ProviderId.named("remote");
    remote.configured.binding = @splat(2);
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast("raw feedback"), .created_at_ms = 303, .assistant_prefix = @constCast("prefix"), .assistant_prefix_created_at_ms = 202, .after_tool_step_count = 0, .delivery = .parent_agent },
        .{ .text = @constCast("model-only instructions"), .created_at_ms = 404, .after_tool_step_count = 0, .host_reminder = .{ .kind = .continuation, .id = "continuation:42:1" }, .host_reminder_notice = "Continuing: update README" },
    };
    const checkpoint = RecoveryCheckpoint{
        .turn_id = 42,
        .user = .{ .text = @constCast("keep working"), .host_continuation = true, .continuation = true },
        .assistant_source = @constCast("partial answer"),
        .execution = .{ .steering = &steering },
        .cause = .response_interrupted,
        .action = .continuing_response,
        .tool_state = .confirmed,
        .authority = .{
            .provider = remote,
            .model = @constCast("gpt-5.4-mini"),
            .credential_source = .configured,
            .credential_identity = credential_authority.derive(.configured),
        },
        .requested_fast_mode = true,
        .fast_mode = true,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 4,
        .outstanding_reservation = true,
    };
    const state = DurableSessionState{
        .id = @constCast("session-recovery"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .provider = remote,
            .model = @constCast("gpt-5.4-mini"),
            .effort = .auto,
            .fast_mode = false,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .recovery_checkpoint = checkpoint,
    };

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    _ = try encodeState(state, &encoded.writer);
    var source = std.Io.Reader.fixed(encoded.written());
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);

    const restored = decoded.recovery_checkpoint.?;
    try std.testing.expectEqual(@as(u64, 42), restored.turn_id);
    try std.testing.expectEqualStrings("keep working", restored.user.text);
    try std.testing.expect(restored.user.host_continuation);
    try std.testing.expect(restored.interruptedTurn().interrupted.user.host_continuation);
    try std.testing.expect(restored.user.continuation);
    try std.testing.expect(restored.interruptedTurn().interrupted.user.continuation);
    try std.testing.expectEqual(types.SteeringDeliveryForm.parent_agent, restored.execution.steering[0].delivery);
    try std.testing.expectEqualStrings("raw feedback", restored.execution.steering[0].text);
    var copied = try restored.dupe(alloc);
    defer copied.deinit(alloc);
    try std.testing.expect(copied.user.host_continuation);
    try std.testing.expect(copied.user.continuation);
    try std.testing.expectEqual(types.SteeringDeliveryForm.parent_agent, copied.execution.steering[0].delivery);
    try std.testing.expectEqual(@as(?i64, 303), copied.execution.steering[0].created_at_ms);
    try std.testing.expectEqual(@as(?i64, 202), copied.execution.steering[0].assistant_prefix_created_at_ms);
    try std.testing.expectEqualStrings("Continuing: update README", copied.execution.steering[1].host_reminder_notice.?);
    try std.testing.expectEqualStrings("partial answer", restored.assistant_source);
    try std.testing.expectEqual(types.ModelRecoveryCause.response_interrupted, restored.cause);
    try std.testing.expectEqual(types.ModelRecoveryAction.continuing_response, restored.action);
    try std.testing.expectEqual(RecoveryToolState.confirmed, restored.tool_state);
    try std.testing.expect(remote.same_authority(restored.authority.provider));
    try std.testing.expectEqualStrings("gpt-5.4-mini", restored.authority.model);
    try std.testing.expectEqual(types.CredentialSource.configured, restored.authority.credential_source.?);
    try std.testing.expect(restored.authority.credential_identity != null);
    try std.testing.expect(remote.same_authority(decoded.preferences.provider));
    try std.testing.expect(restored.requested_fast_mode);
    try std.testing.expect(restored.fast_mode);
    try std.testing.expectEqual(@as(usize, 4), restored.consumed_provider_attempts);
    try std.testing.expect(restored.outstanding_reservation);
}

test "recovery checkpoint accepts the exact composer byte limit" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const prompt = try alloc.alloc(u8, 8 * 1024 * 1024);
    defer alloc.free(prompt);
    @memset(prompt, 'x');
    const checkpoint = RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = prompt },
        .assistant_source = @constCast(""),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = test_bound_provider, .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 0,
    };
    const encoded = try encodeRecoveryCheckpoint(alloc, checkpoint);
    defer alloc.free(encoded);
    try std.testing.expect(encoded.len > prompt.len);
    try std.testing.expect(encoded.len <= max_recovery_checkpoint_bytes);
    var value = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{ .max_value_len = max_recovery_checkpoint_bytes });
    defer value.deinit();
    var restored = try parseRecoveryCheckpoint(alloc, value.value);
    defer restored.deinit(alloc);
    try std.testing.expectEqualStrings(prompt, restored.user.text);
}

test "session permission state round trips through durable state" {
    const alloc = std.testing.allocator;
    const key = try session_permission_state.RuleKey.init(
        .command,
        "command\x00/workspace\x00git status",
    );
    var empty_permission_state: session_permission_state.State = .{};
    defer empty_permission_state.deinit(alloc);
    var applied = try session_permission_state.apply(
        alloc,
        empty_permission_state,
        .{ .set = .{
            .key = key,
            .display_identity = "git status in /workspace",
            .decision = .deny,
            .expected_generation = null,
        } },
    );
    var permission_state = applied.takeApplied() orelse
        return error.TestExpectedAppliedState;
    defer permission_state.deinit(alloc);

    const state = DurableSessionState{
        .id = @constCast("session-permission-state"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = @constCast("openai/gpt-test"),
            .effort = .auto,
            .fast_mode = false,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .permission_state = permission_state,
    };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    _ = try encodeState(state, &encoded.writer);
    var source = std.Io.Reader.fixed(encoded.written());
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(
        session_permission_state.StateDecision.deny,
        session_permission_state.decide(decoded.permission_state, key),
    );
}

test "durable state requires the context start and permission state tail" {
    const alloc = std.testing.allocator;
    const documents = [_][]const u8{
        test_state_head ++ "[],\"total_input_tokens\":0,\"total_output_tokens\":0}",
        test_state_head ++ "[],\"total_input_tokens\":0,\"total_output_tokens\":0,\"context_history_start\":0}",
        test_state_head ++ "[],\"total_input_tokens\":0,\"total_output_tokens\":0,\"permission_state\":{\"schema_version\":2,\"next_generation\":1,\"rules\":[]}}",
    };
    for (documents) |document| {
        var source = std.Io.Reader.fixed(document);
        try std.testing.expectError(error.InvalidSessionFormat, decodeState(alloc, &source, .{}));
    }
}

test "recovery checkpoint rejects an outstanding attempt beyond its budget" {
    const invalid = DurableSessionState{
        .id = @constCast("session-recovery"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = @constCast("openai/gpt-test"),
            .effort = .auto,
            .fast_mode = false,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .recovery_checkpoint = .{
            .turn_id = 1,
            .user = .{ .text = @constCast("prompt") },
            .assistant_source = @constCast(""),
            .cause = .network_interrupted,
            .action = .retrying_request,
            .authority = .{ .provider = test_bound_provider, .model = @constCast("openai/gpt-test") },
            .requested_fast_mode = false,
            .fast_mode = false,
            .max_provider_attempts = 1,
            .consumed_provider_attempts = 1,
            .outstanding_reservation = true,
        },
    };
    try std.testing.expectError(error.InvalidDurableField, validateState(invalid));
}

test "permission state schema two round trips before activation" {
    const alloc = std.testing.allocator;
    var state: session_permission_state.State = .{
        .version = session_permission_state.schema_version,
        .next_generation = 2,
    };
    defer state.deinit(alloc);
    const key = try session_permission_state.commandKeyV2(
        alloc,
        "git status",
        "/workspace",
        "foreground",
        "macos",
    );
    try state.rules.append(alloc, .{
        .id = .{ .value = 1 },
        .key = key,
        .display_identity = try alloc.dupe(u8, "git status"),
        .decision = .deny,
        .generation = 1,
    });

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writePermissionState(&encoded.writer, state);
    var json = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        encoded.written(),
        .{},
    );
    defer json.deinit();
    var decoded = try parsePermissionState(alloc, json.value);
    defer decoded.deinit(alloc);

    try std.testing.expectEqual(session_permission_state.schema_version, decoded.version);
    try std.testing.expectEqual(@as(usize, 1), decoded.rules.items.len);
    try std.testing.expectEqual(session_permission_state.StateDecision.deny, session_permission_state.decide(decoded, key));
}

test "durable state usage remains strict and releases partial allocations" {
    const alloc = std.testing.allocator;
    const state_json =
        \\{"id":"usage-state","origin_workspace_root":"/workspace","workspace_root":"/workspace","created_at_ms":1,"updated_at_ms":2,
        \\"conversation_language":"en","preferences":{"model":"test/model","effort":"auto","fast_mode":false},"history":[],"total_input_tokens":0,"total_output_tokens":0,
        \\"context_history_start":0,"permission_state":{"schema_version":2,"next_generation":1,"rules":[]},
        \\"usage":{"billing":"complete","api_duration_complete":true,"wall_duration_complete":true,"code_complete":true,"next_sequence":2,"settled_through_sequence":1,
        \\"api_duration_ms":10,"wall_duration_ms":20,"total_cost":1,"input_tokens":10,"output_tokens":3,"cache_read_tokens":2,"cache_write_tokens":0,"billable_web_search_calls":0,"lines_added":0,"lines_removed":0,
        \\"models":[{"model":"test/model","first_sequence":1,"total_cost":1,"input_tokens":10,"output_tokens":3,"cache_read_tokens":2,"cache_write_tokens":0,"billable_web_search_calls":0}],"pending":[]},
        \\"last_subagent_work_id":"work-1"}
    ;
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(a: Allocator, bytes: []const u8) !void {
            var source = std.Io.Reader.fixed(bytes);
            var decoded = try decodeState(a, &source, .{});
            defer decoded.deinit(a);
            try std.testing.expectEqual(@as(u64, 10), decoded.usage.?.input_tokens);
            try std.testing.expectEqualStrings("work-1", decoded.last_subagent_work_id.?);
        }
    }.check, .{state_json});
    const incompatible = try std.mem.replaceOwned(u8, alloc, state_json, "\"cache_read_tokens\":2", "\"cache_read_tokens\":11");
    defer alloc.free(incompatible);
    var strict_source = std.Io.Reader.fixed(incompatible);
    try std.testing.expectError(error.InvalidSessionFormat, decodeState(alloc, &strict_source, .{}));
}

test "durable session optional fields handle fuzzed ownership paths" {
    try std.testing.fuzz({}, fuzzDurableSessionOptionalFields, .{ .corpus = &.{
        test_state_head ++ "[]" ++ test_state_tail,
        test_state_head ++ "[],\"total_input_tokens\":0,\"total_output_tokens\":0,\"context_history_start\":0,\"permission_state\":{\"schema_version\":2,\"next_generation\":1,\"rules\":[]},\"last_subagent_work_id\":\"work\"}",
        test_state_head ++ "[],\"total_input_tokens\":0,\"total_output_tokens\":0,\"context_history_start\":0,\"permission_state\":{\"schema_version\":2,\"next_generation\":1,\"rules\":[]},\"subagent_child\":true,\"last_subagent_work_id\":\"work\"}",
        "",
        "{}",
        "{\"last_subagent_work_id\":null}",
        "{\"usage\":null,\"last_subagent_work_id\":\"work\"}",
        "{\"last_subagent_work_id\":\"work\",\"usage\":null}",
    } });
}

test "per-turn work provenance parser handles fuzzed ownership paths" {
    try std.testing.fuzz({}, fuzzWorkProvenanceHistoryTurn, .{ .corpus = &.{
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[],\"work_id\":\"work-1\"},\"assistant\":\"reply\",\"execution\":" ++ test_empty_execution ++ "}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[]},\"assistant\":\"reply\",\"execution\":" ++ test_empty_execution ++ "}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[],\"work_id\":\"\"}}",
        "",
        "{}",
    } });
}

fn fuzzWorkProvenanceHistoryTurn(_: void, smith: *std.testing.Smith) !void {
    var buffer: [4096]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        buffer[0..len],
        .{ .allocate = .alloc_always },
    ) catch return;
    defer parsed.deinit();
    const turn = parseHistoryTurn(std.testing.allocator, parsed.value) catch return;
    session.freeHistoryTurn(std.testing.allocator, turn);
}

fn fuzzDurableSessionOptionalFields(_: void, smith: *std.testing.Smith) !void {
    var buffer: [8192]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var source = std.Io.Reader.fixed(buffer[0..len]);
    var state = decodeState(std.testing.allocator, &source, .{
        .max_history_turns = 8,
        .max_value_bytes = buffer.len,
    }) catch return;
    state.deinit(std.testing.allocator);
}

test "session metadata round trips without conversation or control state" {
    const alloc = std.testing.allocator;
    const encoded = try encodeSessionMetadata(alloc, .{
        .id = "session-1",
        .origin_workspace_root = "/tmp/origin",
        .workspace_root = "/tmp/current",
        .created_at_ms = 10,
        .updated_at_ms = 20,
        .conversation_language = "en",
        .provider = test_bound_provider,
        .model = "openai/gpt-5.6",
        .effort = "high",
        .fast_mode = false,
        .title = "Compaction work",
        .subagent_child = false,
    });
    defer alloc.free(encoded);
    try std.testing.expect(std.mem.find(u8, encoded, "history") == null);
    try std.testing.expect(std.mem.find(u8, encoded, "usage") == null);
    try std.testing.expect(std.mem.find(u8, encoded, "permission") == null);
    try std.testing.expect(std.mem.find(u8, encoded, "checkpoint") == null);

    var decoded = try decodeSessionMetadata(alloc, encoded);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("session-1", decoded.value.id);
    try std.testing.expectEqualStrings("/tmp/current", decoded.value.workspace_root);
    try std.testing.expectEqualStrings("openai/gpt-5.6", decoded.value.model);
    try std.testing.expectEqualStrings("Compaction work", decoded.value.title.?);
}

test "session_codec snapcompact source survives durable round trip and cloning" {
    const alloc = std.testing.allocator;
    const turn: session.HistoryTurn = .{ .compacted_summary = .{
        .summary = @constCast("<context_handoff>guide</context_handoff>"),
        .removed_turn_count = 2,
        .compaction_count = 2,
        .snapcompact_archive = .{ .source_text = "### Assistant\n> exact source\n", .initial_request = "keep  exact\nspacing", .legacy_frames = 1 },
    } };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeHistoryTurn(&encoded.writer, turn);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    const decoded = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, decoded);
    const cloned = try types.dupeHistoryTurn(alloc, decoded);
    defer types.freeHistoryTurn(alloc, cloned);
    const archive = cloned.compacted_summary.snapcompact_archive.?;
    try std.testing.expectEqualStrings(turn.compacted_summary.snapcompact_archive.?.source_text, archive.source_text);
    try std.testing.expectEqualStrings(turn.compacted_summary.snapcompact_archive.?.initial_request, archive.initial_request);
    try std.testing.expectEqual(@as(usize, 1), archive.legacy_frames);
}

test "final assistant occurrence time survives history codec and cloning" {
    const alloc = std.testing.allocator;
    for ([_]?i64{ null, 123 }) |timestamp| {
        for ([_]session.HistoryTurn{
            .{ .assistant = .{ .user = .{ .text = @constCast("request") }, .assistant = @constCast("reply"), .assistant_created_at_ms = timestamp } },
            .{ .interrupted = .{ .user = .{ .text = @constCast("request") }, .assistant = @constCast("partial"), .assistant_created_at_ms = timestamp } },
        }) |turn| {
            var bytes: std.Io.Writer.Allocating = .init(alloc);
            defer bytes.deinit();
            try writeHistoryTurn(&bytes.writer, turn);
            const value = try std.json.parseFromSlice(std.json.Value, alloc, bytes.written(), .{ .parse_numbers = false });
            defer value.deinit();
            const restored = try parseHistoryTurn(alloc, value.value);
            defer types.freeHistoryTurn(alloc, restored);
            const cloned = try types.dupeHistoryTurn(alloc, restored);
            defer types.freeHistoryTurn(alloc, cloned);
            try expectHistoryTurnEqual(turn, cloned);
            const got = switch (cloned) {
                .assistant => |entry| entry.assistant_created_at_ms,
                .interrupted => |entry| entry.assistant_created_at_ms,
                else => unreachable,
            };
            try std.testing.expectEqual(timestamp, got);
        }
    }
}

test "execution timestamps and published reminder notice survive persistence and cloning" {
    const alloc = std.testing.allocator;
    var steps = [_]types.ToolExecutionStep{.{ .assistant = @constCast("Checking."), .created_at_ms = 100, .assistant_created_at_ms = 101 }};
    var steering = [_]types.PersistedSteering{.{
        .text = @constCast("<system-reminder>model-only instructions</system-reminder>"),
        .created_at_ms = 303,
        .assistant_prefix = @constCast("Continuing."),
        .assistant_prefix_created_at_ms = 202,
        .after_tool_step_count = 1,
        .host_reminder = .{ .kind = .continuation, .id = "continuation:1:1" },
        .host_reminder_notice = "Continuing: update README",
    }};
    const turn: session.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("request") },
        .execution = .{ .tool_steps = &steps, .steering = &steering },
    } };
    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();
    try writeHistoryTurn(&bytes.writer, turn);
    const value = try std.json.parseFromSlice(std.json.Value, alloc, bytes.written(), .{});
    defer value.deinit();
    const restored = try parseHistoryTurn(alloc, value.value);
    defer types.freeHistoryTurn(alloc, restored);
    const copied = try types.dupeHistoryTurn(alloc, restored);
    defer types.freeHistoryTurn(alloc, copied);
    const execution = copied.interrupted.execution;
    try std.testing.expectEqual(@as(?i64, 100), execution.tool_steps[0].created_at_ms);
    try std.testing.expectEqual(@as(?i64, 101), execution.tool_steps[0].assistant_created_at_ms);
    try std.testing.expectEqual(@as(?i64, 202), execution.steering[0].assistant_prefix_created_at_ms);
    try std.testing.expectEqual(@as(?i64, 303), execution.steering[0].created_at_ms);
    try std.testing.expectEqualStrings("Continuing: update README", execution.steering[0].host_reminder_notice.?);
    // Optional timestamps and the reminder notice stay absent when never recorded.
    const plain = try std.json.parseFromSlice(std.json.Value, alloc, "{\"schema_version\":11,\"tool_steps\":[{\"assistant\":\"plain\",\"tool_calls\":[],\"tool_results\":[],\"provider_replay\":null}],\"files\":[],\"steering\":[{\"text\":\"plain\",\"assistant_prefix\":\"plain prefix\",\"after_tool_step_count\":1}],\"turn_summary\":null}", .{});
    defer plain.deinit();
    const unstamped = try parseExecutionMemory(alloc, plain.value);
    defer types.freeExecutionMemory(alloc, unstamped);
    try std.testing.expect(unstamped.tool_steps[0].created_at_ms == null);
    try std.testing.expect(unstamped.tool_steps[0].assistant_created_at_ms == null);
    try std.testing.expect(unstamped.steering[0].created_at_ms == null);
    try std.testing.expect(unstamped.steering[0].assistant_prefix_created_at_ms == null);
    try std.testing.expect(unstamped.steering[0].host_reminder_notice == null);
    try std.testing.expect(unstamped.steering[0].presentation_id == null);
}

test "durable steering omits runtime identity while owned runtime copies retain it" {
    const alloc = std.testing.allocator;
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast("same"), .presentation_id = "draft-origin-A-7", .after_tool_step_count = 0 },
        .{ .text = @constCast("same"), .presentation_id = "draft-origin-B-7", .after_tool_step_count = 0, .root_user_authority = true },
    };
    const source: types.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("request") },
        .execution = .{ .steering = &steering },
    } };
    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();
    try writeHistoryTurn(&bytes.writer, source);
    try std.testing.expect(std.mem.find(u8, bytes.written(), "presentation_id") == null);
    const json = try std.json.parseFromSlice(std.json.Value, alloc, bytes.written(), .{});
    defer json.deinit();
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(a: Allocator, value: std.json.Value, expected: types.HistoryTurn) !void {
            const restored = try parseHistoryTurn(a, value);
            defer types.freeHistoryTurn(a, restored);
            for (restored.interrupted.execution.steering) |entry| try std.testing.expect(entry.presentation_id == null);
            try std.testing.expect(!restored.interrupted.execution.steering[0].root_user_authority);
            try std.testing.expect(restored.interrupted.execution.steering[1].root_user_authority);
            const copied = try types.dupeHistoryTurn(a, expected);
            defer types.freeHistoryTurn(a, copied);
            try expectHistoryTurnEqual(expected, copied);
            try std.testing.expectEqualStrings("draft-origin-A-7", copied.interrupted.execution.steering[0].presentation_id.?);
            try std.testing.expectEqualStrings("draft-origin-B-7", copied.interrupted.execution.steering[1].presentation_id.?);
            try std.testing.expect(copied.interrupted.execution.steering[0].presentation_id.?.ptr != expected.interrupted.execution.steering[0].presentation_id.?.ptr);
        }
    }.check, .{ json.value, source });
}

test "durable steering authority is explicit strict and cloned" {
    const alloc = std.testing.allocator;
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast("same update"), .after_tool_step_count = 0 },
        .{ .text = @constCast("same update"), .after_tool_step_count = 0, .root_user_authority = true },
        .{ .text = @constCast("same update"), .after_tool_step_count = 0, .host_reminder = .{ .kind = .background_turn_result, .id = "same-text" } },
    };
    const turn: session.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("host report"), .host_continuation = true },
        .execution = .{ .steering = &steering },
    } };
    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();
    try writeHistoryTurn(&bytes.writer, turn);
    const value = try std.json.parseFromSlice(std.json.Value, alloc, bytes.written(), .{});
    defer value.deinit();
    const restored = try parseHistoryTurn(alloc, value.value);
    defer types.freeHistoryTurn(alloc, restored);
    const copied = try types.dupeHistoryTurn(alloc, restored);
    defer types.freeHistoryTurn(alloc, copied);
    try expectHistoryTurnEqual(turn, copied);
    for ([_][]const u8{ "null", "1", "\"true\"" }) |invalid| {
        const json = try std.fmt.allocPrint(alloc, "[{{\"text\":\"same update\",\"assistant_prefix\":null,\"after_tool_step_count\":0,\"root_user_authority\":{s}}}]", .{invalid});
        defer alloc.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parsePersistedSteering(alloc, parsed.value, 0));
    }
}

test "steering delivery and continuation round trip without changing raw history text" {
    const alloc = std.testing.allocator;
    for (std.enums.values(types.SteeringDeliveryForm)) |delivery| {
        for ([_]bool{ false, true }) |continuation| {
            var steering = [_]types.PersistedSteering{.{
                .text = @constCast("raw update"),
                .assistant_prefix = @constCast("partial answer"),
                .after_tool_step_count = 0,
                .delivery = delivery,
            }};
            const user: types.UserTurn = .{ .text = @constCast("raw prompt"), .continuation = continuation };
            const turns = [_]types.HistoryTurn{
                .{ .assistant = .{ .user = user, .assistant = @constCast("answer"), .execution = .{ .steering = &steering } } },
                .{ .interrupted = .{ .user = user, .execution = .{ .steering = &steering } } },
            };
            for (turns) |turn| {
                var bytes: std.Io.Writer.Allocating = .init(alloc);
                defer bytes.deinit();
                try writeHistoryTurn(&bytes.writer, turn);
                try std.testing.expectEqual(continuation, std.mem.find(u8, bytes.written(), "\"continuation\":true") != null);
                try std.testing.expectEqual(delivery != .plain, std.mem.find(u8, bytes.written(), "\"delivery\"") != null);
                const value = try std.json.parseFromSlice(std.json.Value, alloc, bytes.written(), .{});
                defer value.deinit();
                const restored = try parseHistoryTurn(alloc, value.value);
                defer types.freeHistoryTurn(alloc, restored);
                const copied = try types.dupeHistoryTurn(alloc, restored);
                defer types.freeHistoryTurn(alloc, copied);
                try expectHistoryTurnEqual(turn, copied);
            }
        }
    }
}

test "durable steering delivery and user continuation reject invalid metadata" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "null", "1", "true", "\"queued\"", "\"future\"" }) |invalid| {
        const json = try std.fmt.allocPrint(alloc, "[{{\"text\":\"raw update\",\"assistant_prefix\":null,\"after_tool_step_count\":0,\"delivery\":{s}}}]", .{invalid});
        defer alloc.free(json);
        const value = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer value.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parsePersistedSteering(alloc, value.value, 0));
    }
    for ([_][]const u8{ "null", "1", "\"true\"" }) |invalid| {
        const json = try std.fmt.allocPrint(alloc, "{{\"text\":\"raw prompt\",\"images\":[],\"continuation\":{s}}}", .{invalid});
        defer alloc.free(json);
        const value = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer value.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parseUserTurn(alloc, value.value));
    }
}

fn skillCheckpointForTest(bindings: []RecoverySkillBinding) RecoveryCheckpoint {
    return .{
        .turn_id = 7,
        .user = .{ .text = @constCast("use the selected skills") },
        .assistant_source = @constCast(""),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = test_bound_provider, .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 0,
        .skill_bindings = bindings,
    };
}

test "durable user skills round trip completed and interrupted owning clones" {
    const alloc = std.testing.allocator;
    const user: types.UserTurn = .{
        .text = @constCast("literal prompt without references"),
        .skills = &.{ "review", "zig" },
        .presentation_id = "queued:1",
        .root_turn_id = 42,
    };
    const turns = [_]types.HistoryTurn{
        .{ .assistant = .{ .user = user, .assistant = @constCast("answer") } },
        .{ .interrupted = .{ .user = user } },
    };
    for (turns) |turn| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeHistoryTurn(&out.writer, turn);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
        defer parsed.deinit();
        try std.testing.checkAllAllocationFailures(alloc, struct {
            fn check(a: Allocator, value: std.json.Value, expected: types.HistoryTurn) !void {
                const restored = try parseHistoryTurn(a, value);
                defer types.freeHistoryTurn(a, restored);
                try expectHistoryTurnEqual(expected, restored);
                const clone = try types.dupeHistoryTurn(a, restored);
                defer types.freeHistoryTurn(a, clone);
                try expectHistoryTurnEqual(expected, clone);
                const restored_user = switch (restored) {
                    .assistant => |entry| entry.user,
                    .interrupted => |entry| entry.user,
                    else => unreachable,
                };
                const cloned_user = switch (clone) {
                    .assistant => |entry| entry.user,
                    .interrupted => |entry| entry.user,
                    else => unreachable,
                };
                try std.testing.expect(restored_user.skills.ptr != cloned_user.skills.ptr);
                try std.testing.expect(restored_user.skills[0].ptr != cloned_user.skills[0].ptr);
                @constCast(restored_user.skills[0])[0] = 'X';
                @constCast(restored_user.presentation_id.?)[0] = 'X';
                try std.testing.expectEqualStrings("review", cloned_user.skills[0]);
                try std.testing.expectEqualStrings("queued:1", cloned_user.presentation_id.?);
            }
        }.check, .{ parsed.value, turn });
    }
    const legacy = "{\"kind\":\"assistant\",\"user\":{\"text\":\"use $review\",\"images\":[]},\"assistant\":\"answer\",\"execution\":" ++ test_empty_execution ++ "}";
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, legacy, .{});
    defer parsed.deinit();
    const restored = try parseHistoryTurn(alloc, parsed.value);
    defer types.freeHistoryTurn(alloc, restored);
    try std.testing.expectEqual(@as(usize, 0), restored.assistant.user.skills.len);
    try std.testing.expect(restored.assistant.user.presentation_id == null);
    try std.testing.expect(restored.assistant.user.root_turn_id == null);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeHistoryTurn(&out.writer, restored);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"skills\"") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"presentation_id\"") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"root_turn_id\"") == null);
}

test "recovery checkpoint owns admitted names and captured skill ambiguities" {
    const alloc = std.testing.allocator;
    var checkpoint = skillCheckpointForTest(&.{});
    checkpoint.user.skills = &.{ "review", "zig" };
    checkpoint.user.presentation_id = "queued:1";
    checkpoint.user.root_turn_id = 42;
    checkpoint.skill_ambiguities = &.{ "shared", "workflow" };
    const bytes = try encodeRecoveryCheckpoint(alloc, checkpoint);
    defer alloc.free(bytes);
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(a: Allocator, input: []const u8) !void {
            const parsed = try std.json.parseFromSlice(std.json.Value, a, input, .{});
            defer parsed.deinit();
            var restored = try parseRecoveryCheckpoint(a, parsed.value);
            defer restored.deinit(a);
            var clone = try restored.dupe(a);
            defer clone.deinit(a);
            try std.testing.expectEqual(@as(usize, 2), clone.user.skills.len);
            try std.testing.expectEqual(@as(usize, 2), clone.skill_ambiguities.len);
            try std.testing.expectEqualStrings("zig", clone.user.skills[1]);
            try std.testing.expectEqualStrings("workflow", clone.skill_ambiguities[1]);
            try std.testing.expectEqualStrings("queued:1", clone.user.presentation_id.?);
            try std.testing.expectEqual(@as(?u64, 42), clone.user.root_turn_id);
            try std.testing.expectEqual(@as(?u64, 42), clone.interruptedTurn().interrupted.user.root_turn_id);
            try std.testing.expectEqualStrings("review", clone.interruptedTurn().interrupted.user.skills[0]);
            @constCast(restored.user.skills[0])[0] = 'X';
            @constCast(restored.skill_ambiguities[0])[0] = 'X';
            try std.testing.expectEqualStrings("review", clone.user.skills[0]);
            try std.testing.expectEqualStrings("shared", clone.skill_ambiguities[0]);
        }
    }.check, .{bytes});
    const legacy_bytes = try encodeRecoveryCheckpoint(alloc, skillCheckpointForTest(&.{}));
    defer alloc.free(legacy_bytes);
    try std.testing.expect(std.mem.find(u8, legacy_bytes, "skill_ambiguities") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, legacy_bytes, .{});
    defer parsed.deinit();
    var restored = try parseRecoveryCheckpoint(alloc, parsed.value);
    defer restored.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), restored.user.skills.len);
    try std.testing.expectEqual(@as(usize, 0), restored.skill_ambiguities.len);
    try std.testing.expect(!restored.skill_selection_captured);
    var captured_empty = skillCheckpointForTest(&.{});
    captured_empty.skill_selection_captured = true;
    const captured_bytes = try encodeRecoveryCheckpoint(alloc, captured_empty);
    defer alloc.free(captured_bytes);
    const captured_value = try std.json.parseFromSlice(std.json.Value, alloc, captured_bytes, .{});
    defer captured_value.deinit();
    var captured = try parseRecoveryCheckpoint(alloc, captured_value.value);
    defer captured.deinit(alloc);
    var copy = try captured.dupe(alloc);
    defer copy.deinit(alloc);
    try std.testing.expect(copy.skill_selection_captured);
    try std.testing.expectEqual(@as(usize, 0), copy.skill_bindings.len);
    try std.testing.expectEqual(@as(usize, 0), copy.skill_ambiguities.len);
}

test "background turn recovery skill bindings roundtrip exact selected paths and owned copies" {
    const alloc = std.testing.allocator;
    var bindings = [_]RecoverySkillBinding{
        .{ .name = @constCast("review"), .path = @constCast("/workspace/skills/review") },
        .{ .name = @constCast("workflow"), .path = @constCast("/private/\xff/workflow") },
    };
    const checkpoint = skillCheckpointForTest(&bindings);
    var copied = try checkpoint.dupe(alloc);
    defer copied.deinit(alloc);
    try std.testing.expect(copied.skill_bindings.ptr != checkpoint.skill_bindings.ptr);
    try std.testing.expect(copied.skill_bindings[0].name.ptr != checkpoint.skill_bindings[0].name.ptr);
    try std.testing.expect(copied.skill_bindings[1].path.ptr != checkpoint.skill_bindings[1].path.ptr);
    const bytes = try encodeRecoveryCheckpoint(alloc, copied);
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    var restored = try parseRecoveryCheckpoint(alloc, parsed.value);
    defer restored.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), restored.skill_bindings.len);
    for (bindings, restored.skill_bindings) |expected, actual| {
        try std.testing.expectEqualStrings(expected.name, actual.name);
        try std.testing.expectEqualStrings(expected.path, actual.path);
    }
    const encoded_again = try encodeRecoveryCheckpoint(alloc, restored);
    defer alloc.free(encoded_again);
    try std.testing.expectEqualStrings(bytes, encoded_again);
}

test "background turn empty recovery skill bindings retain the existing encoded shape" {
    const alloc = std.testing.allocator;
    const bytes = try encodeRecoveryCheckpoint(alloc, skillCheckpointForTest(&.{}));
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "skill_bindings") == null);
    const with_empty = try std.fmt.allocPrint(alloc, "{s},\"skill_bindings\":[]}}", .{bytes[0 .. bytes.len - 1]});
    defer alloc.free(with_empty);
    for ([_][]const u8{ bytes, with_empty }) |input| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, input, .{});
        defer parsed.deinit();
        var restored = try parseRecoveryCheckpoint(alloc, parsed.value);
        defer restored.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), restored.skill_bindings.len);
        const normalized = try encodeRecoveryCheckpoint(alloc, restored);
        defer alloc.free(normalized);
        try std.testing.expectEqualStrings(bytes, normalized);
    }
}

test "background turn recovery skill binding bounds reject malformed durable selections" {
    const alloc = std.testing.allocator;
    var invalid = [_]RecoverySkillBinding{.{ .name = @constCast("review"), .path = @constCast("/skills/review") }};
    const long_name = try alloc.alloc(u8, @import("../skills/skill_contract.zig").max_name_bytes + 1);
    defer alloc.free(long_name);
    @memset(long_name, 'a');
    const long_path = try alloc.alloc(u8, std.Io.Dir.max_path_bytes + 1);
    defer alloc.free(long_path);
    @memset(long_path, 'p');
    for ([_]RecoverySkillBinding{
        .{ .name = @constCast(""), .path = @constCast("/skills/review") },
        .{ .name = @constCast("../review"), .path = @constCast("/skills/review") },
        .{ .name = long_name, .path = @constCast("/skills/review") },
        .{ .name = @constCast("review"), .path = @constCast("") },
        .{ .name = @constCast("review"), .path = @constCast("bad\x00path") },
        .{ .name = @constCast("review"), .path = long_path },
    }) |binding| {
        invalid[0] = binding;
        try std.testing.expectError(error.InvalidDurableField, encodeRecoveryCheckpoint(alloc, skillCheckpointForTest(&invalid)));
    }
    const too_many = try alloc.alloc(RecoverySkillBinding, max_recovery_skill_bindings + 1);
    defer alloc.free(too_many);
    @memset(too_many, .{ .name = @constCast("review"), .path = @constCast("/skills/review") });
    try std.testing.expectError(error.InvalidDurableField, encodeRecoveryCheckpoint(alloc, skillCheckpointForTest(too_many)));
    const at_limit = try encodeRecoveryCheckpoint(alloc, skillCheckpointForTest(too_many[0..max_recovery_skill_bindings]));
    defer alloc.free(at_limit);

    const base = try encodeRecoveryCheckpoint(alloc, skillCheckpointForTest(&.{}));
    defer alloc.free(base);
    for ([_][]const u8{
        "null",                                                "{}",                                                                 "[{}]", "[{\"name\":\"review\"}]", "[{\"name\":\"review\",\"path\":\"\"}]",
        "[{\"name\":\"review\",\"path\":\"bad\\u0000path\"}]", "[{\"name\":\"review\",\"path\":\"/skills/review\",\"extra\":true}]",
    }) |field| {
        const bytes = try std.fmt.allocPrint(alloc, "{s},\"skill_bindings\":{s}}}", .{ base[0 .. base.len - 1], field });
        defer alloc.free(bytes);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        if (parseRecoveryCheckpoint(alloc, parsed.value)) |value| {
            var unexpected = value;
            unexpected.deinit(alloc);
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expect(err == error.InvalidDurableField or err == error.InvalidSessionFormat);
    }
}

test "background turn recovery skill binding clone and parse are allocation failure atomic" {
    const Check = struct {
        fn clone(alloc: Allocator) !void {
            var bindings = [_]RecoverySkillBinding{ .{ .name = @constCast("review"), .path = @constCast("/skills/review") }, .{ .name = @constCast("workflow"), .path = @constCast("/skills/workflow") } };
            var owned = try skillCheckpointForTest(&bindings).dupe(alloc);
            defer owned.deinit(alloc);
        }

        fn parse(alloc: Allocator, bytes: []const u8) !void {
            const value = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
            defer value.deinit();
            var owned = try parseRecoveryCheckpoint(alloc, value.value);
            defer owned.deinit(alloc);
        }
    };
    const alloc = std.testing.allocator;
    try std.testing.checkAllAllocationFailures(alloc, Check.clone, .{});
    var bindings = [_]RecoverySkillBinding{.{ .name = @constCast("review"), .path = @constCast("/skills/review") }};
    const bytes = try encodeRecoveryCheckpoint(alloc, skillCheckpointForTest(&bindings));
    defer alloc.free(bytes);
    try std.testing.checkAllAllocationFailures(alloc, Check.parse, .{bytes});
}

test "durable completed interrupted and recovery boundaries round trip conversation pins" {
    const alloc = std.testing.allocator;
    const pins: types.ConversationPins = .{
        .prefix = .{ .provider = "provider", .model = "model", .messages = &.{ "stable\nbytes", null, "" } },
        .response_language = .en,
        .parts = &.{
            .{ .key = "runtime_overlay", .pinned = "initial\x00registry", .last = "announced\x00registry" },
            .{ .key = "code_mode_prompt", .pinned = "JavaScript and original schemas", .last = "Python and current schemas" },
        },
        .dynamic_tools = &.{.{ .name = "mcp_echo", .description = "Echo", .input_schema_json = "{\"type\":\"object\"}" }},
    };
    for ([_]types.HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("request") }, .assistant = @constCast("answer"), .execution = .{ .conversation_pins = pins } } },
        .{ .interrupted = .{ .user = .{ .text = @constCast("request") }, .execution = .{ .conversation_pins = pins } } },
    }) |turn| {
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        try std.testing.expect(std.mem.find(u8, encoded.written(), "\"schema_version\":12") != null);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const restored = try parseHistoryTurn(alloc, parsed.value);
        defer types.freeHistoryTurn(alloc, restored);
        const memory = switch (restored) {
            .assistant => |value| value.execution,
            .interrupted => |value| value.execution,
            .compacted_summary => unreachable,
        };
        try std.testing.expectEqualDeep(pins, memory.conversation_pins.?);
    }
    var checkpoint = skillCheckpointForTest(&.{});
    checkpoint.execution.conversation_pins = pins;
    const encoded = try encodeRecoveryCheckpoint(alloc, checkpoint);
    defer alloc.free(encoded);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
    defer parsed.deinit();
    var restored = try parseRecoveryCheckpoint(alloc, parsed.value);
    defer restored.deinit(alloc);
    try std.testing.expectEqualDeep(pins, restored.execution.conversation_pins.?);
}

test "durable execution boundaries default to absent pins and invalid pin versions fail" {
    const alloc = std.testing.allocator;
    const turn_json = "{\"kind\":\"assistant\",\"user\":{\"text\":\"request\",\"images\":[]},\"assistant\":\"answer\",\"execution\":" ++ test_empty_execution ++ "}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, turn_json, .{});
    defer parsed.deinit();
    const restored = try parseHistoryTurn(alloc, parsed.value);
    defer types.freeHistoryTurn(alloc, restored);
    try std.testing.expect(restored.assistant.execution.conversation_pins == null);
    var bad = try std.json.parseFromSlice(std.json.Value, alloc, "{\"version\":99}", .{});
    defer bad.deinit();
    try std.testing.expectError(error.InvalidSessionFormat, parseConversationPins(alloc, bad.value));
}

test "CoT review checkpoint codec retains display-only correction data" {
    const alloc = std.testing.allocator;
    var reviews = [_]types.PersistedCotReview{.{ .review = .{
        .signals = .{ .conflict = 0.9, .overthinking = 0.1 },
        .problems = &.{.{ .type = .unsupported_claim, .quote = "Verified", .evidence = "No check was run." }},
        .original_reasoning = "Verified without checking.",
        .revised_reasoning = "Inspect the evidence before making the claim.",
    }, .created_at_ms = 123 }};
    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();
    try writeExecutionMemoryJson(&bytes.writer, .{ .cot_reviews = &reviews }, .durable);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes.written(), .{});
    defer parsed.deinit();
    const decoded = try parseExecutionMemory(alloc, parsed.value);
    defer types.freeExecutionMemory(alloc, decoded);
    try std.testing.expectEqualDeep(reviews[0], decoded.cot_reviews[0]);
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &messages, decoded);
    try std.testing.expectEqual(@as(usize, 0), messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), decoded.steering.len);
}

test "pristine unconfigured session route round trips but cannot carry model work" {
    const alloc = std.testing.allocator;
    var state = DurableSessionState{
        .id = @constCast("session-setup"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session.ConversationLanguage.default(),
        .preferences = .{ .model = &.{}, .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    _ = try encodeState(state, &out.writer);
    var source: std.Io.Reader = .fixed(out.written());
    var restored = try decodeState(alloc, &source, .{});
    defer restored.deinit(alloc);
    try std.testing.expect(!restored.preferences.provider.isSelected());
    try std.testing.expectEqualStrings("", restored.preferences.model);
    state.total_input_tokens = 1;
    try std.testing.expectError(error.InvalidDurableField, validateState(state));
    state.total_input_tokens = 0;
    state.preferences.fast_mode = true;
    try std.testing.expectError(error.InvalidDurableField, validateState(state));
    state.preferences.fast_mode = false;
    state.preferences.provider = test_bound_provider;
    try std.testing.expectError(error.InvalidDurableField, validateState(state));
}

test "presentation execution memory JSON carries tool steps files and steering" {
    const alloc = std.testing.allocator;

    var feedback = [_][]u8{@constCast("read it after writing")};
    var calls = [_]session.ToolCall{.{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    }};
    var results = [_]session.PersistedToolResult{.{
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("<path>src/main.zig</path>\nconst std = @import(\"std\");"),
        .output_bytes = 54,
        .stored_output_bytes = 54,
        .truncated = false,
        .provider_native = false,
        .created_at_ms = 1234,
        .permission_feedback = feedback[0..],
    }};
    var steps = [_]session.ToolExecutionStep{.{
        .assistant = @constCast("I'll inspect it."),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    var steering = [_]types.PersistedSteering{.{
        .text = @constCast("focus on rendering"),
        .assistant_prefix = @constCast("partial assistant"),
        .after_tool_step_count = 1,
    }};
    var files = [_]session.FileEvidence{.{
        .path = @constCast("src/main.zig"),
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .action = .read,
        .status = .success,
        .model_view_covers_full_file = true,
        .stale = false,
    }};

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeExecutionMemoryJson(&out.writer, .{ .tool_steps = steps[0..], .files = files[0..], .steering = steering[0..] }, .presentation);
    const json = out.written();
    try std.testing.expect(std.mem.find(u8, json, "\"tool_steps\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"files\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"permission_feedback\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"text\":\"focus on rendering\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"assistant_prefix\":\"partial assistant\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"after_tool_step_count\":1") != null);
}
