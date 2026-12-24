//! Owned root-request snapshots shared by review and existing side agents.
const std = @import("std");
const streams = @import("../stream_provider.zig");
const types = @import("../../shared/types.zig");
const session_usage = @import("../../session/session_usage.zig");
const schema = @import("../../tooling/model_tool_schema.zig");
const images = @import("../../images/image_attachments.zig");
const model_provider = @import("../../config/model_provider.zig");
const assembly_fingerprint = @import("assembly_fingerprint.zig");
const Allocator = std.mem.Allocator;

pub const UsageTarget = struct {
    ledger: *session_usage.Usage,
    allocator: Allocator,
};

const Shared = struct {
    backing: Allocator,
    ref_count: std.atomic.Value(usize),
    parent: ?*Shared = null,
    arena: std.heap.ArenaAllocator,
    source_provider_context: ?*anyopaque = null,
    assembly_fingerprint: ?assembly_fingerprint.AssemblyFingerprint = null,
    provider: streams.Provider,
    credential: streams.CredentialLease,
    session_id: ?[]const u8,
    data: streams.RequestData,

    fn retain(self: *Shared) *Shared {
        const previous = self.ref_count.fetchAdd(1, .monotonic);
        std.debug.assert(previous > 0);
        return self;
    }

    fn release(self: *Shared) void {
        var current: ?*Shared = self;
        while (current) |node| {
            if (node.ref_count.fetchSub(1, .acq_rel) != 1) return;
            const parent = node.parent;
            const backing = node.backing;
            node.arena.deinit();
            backing.destroy(node);
            current = parent;
        }
    }
};

pub const Snapshot = struct {
    shared: *Shared,
    /// Empty handle-local arena kept for `arena.child_allocator` callers.
    arena: std.heap.ArenaAllocator,
    provider: streams.Provider,
    credential: streams.CredentialLease,
    session_id: ?[]const u8,
    data: streams.RequestData,

    pub fn init(backing: Allocator, provider: streams.Provider, credential: streams.CredentialLease, session_id: ?[]const u8, data: streams.RequestData) !Snapshot {
        return initWithFingerprint(backing, provider, credential, session_id, data, null);
    }

    pub fn initWithFingerprint(
        backing: Allocator,
        provider: streams.Provider,
        credential: streams.CredentialLease,
        session_id: ?[]const u8,
        data: streams.RequestData,
        fingerprint: ?assembly_fingerprint.AssemblyFingerprint,
    ) !Snapshot {
        const shared = try backing.create(Shared);
        errdefer backing.destroy(shared);
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const owned_provider = try provider.snapshot(alloc);
        const owned_credential: streams.CredentialLease = switch (credential) {
            .host_managed => .host_managed,
            .direct => |direct| .{ .direct = .{
                .secret_bytes = try alloc.dupe(u8, direct.secret_bytes),
                .source = direct.source,
                .account_id = try optionalBytes(alloc, direct.account_id),
                .tenant_context = try optionalBytes(alloc, direct.tenant_context),
            } },
        };
        const owned_session_id = try optionalBytes(alloc, session_id);
        const owned_data = try copyRequest(alloc, data);
        shared.* = .{
            .backing = backing,
            .ref_count = .init(1),
            .arena = arena,
            .source_provider_context = provider.context,
            .assembly_fingerprint = fingerprint,
            .provider = owned_provider,
            .credential = owned_credential,
            .session_id = owned_session_id,
            .data = owned_data,
        };
        return fromShared(shared);
    }

    fn fromShared(shared: *Shared) Snapshot {
        return .{
            .shared = shared,
            .arena = std.heap.ArenaAllocator.init(shared.backing),
            .provider = shared.provider,
            .credential = shared.credential,
            .session_id = shared.session_id,
            .data = shared.data,
        };
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.shared.release();
        self.* = undefined;
    }

    /// O(1), zero-allocation atomic reference-count increment.
    pub fn retain(self: *const Snapshot) Snapshot {
        return fromShared(self.shared.retain());
    }

    /// Shares the immutable arena payload via atomic ref-count while giving
    /// callers a distinct `data.messages` header slice when non-empty.
    pub fn dupe(self: *const Snapshot) !Snapshot {
        if (self.data.messages.len == 0) return self.retain();
        const backing = self.shared.backing;
        const child = try backing.create(Shared);
        errdefer backing.destroy(child);
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        var data = self.data;
        data.messages = try arena.allocator().dupe(types.ChatMessage, self.data.messages);
        child.* = .{
            .backing = backing,
            .ref_count = .init(1),
            .parent = self.shared.retain(),
            .arena = arena,
            .source_provider_context = self.shared.source_provider_context,
            .assembly_fingerprint = self.shared.assembly_fingerprint,
            .provider = self.provider,
            .credential = self.credential,
            .session_id = self.session_id,
            .data = data,
        };
        return fromShared(child);
    }

    /// Deep-copies only the suffix into a new child node; retained prefix
    /// content stays immutable in the shared parent arena.
    pub fn appendMessages(self: *Snapshot, messages: []const types.ChatMessage) !void {
        if (messages.len == 0) return;
        const backing = self.shared.backing;
        const child = try backing.create(Shared);
        errdefer backing.destroy(child);
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const combined = try alloc.alloc(types.ChatMessage, self.data.messages.len + messages.len);
        @memcpy(combined[0..self.data.messages.len], self.data.messages);
        const suffix = combined[self.data.messages.len..];
        @memcpy(suffix, messages);
        try copyMessageContents(alloc, suffix);
        var data = self.data;
        data.messages = combined;
        child.* = .{
            .backing = backing,
            .ref_count = .init(1),
            .parent = self.shared,
            .arena = arena,
            .source_provider_context = self.shared.source_provider_context,
            .assembly_fingerprint = self.shared.assembly_fingerprint,
            .provider = self.provider,
            .credential = self.credential,
            .session_id = self.session_id,
            .data = data,
        };
        self.shared = child;
        self.data = data;
    }

    /// Returns true when the incoming request has the exact same provider,
    /// credential, session, request configuration, instructions, tools, and
    /// message prefix as this snapshot (`data.messages.len >= self.data.messages.len`).
    pub fn matchesPrefix(
        self: *const Snapshot,
        provider: streams.Provider,
        credential: streams.CredentialLease,
        session_id: ?[]const u8,
        data: streams.RequestData,
        fingerprint: ?assembly_fingerprint.AssemblyFingerprint,
    ) bool {
        if (data.messages.len < self.data.messages.len) return false;
        if (!providerEql(self.provider, self.shared.source_provider_context, provider)) return false;
        if (!credentialEql(self.credential, credential)) return false;
        if (!optionalBytesEql(self.session_id, session_id)) return false;
        if (!std.mem.eql(u8, self.data.model, data.model)) return false;
        if (self.data.tool_choice != data.tool_choice) return false;
        if (self.data.vision_mode != data.vision_mode) return false;
        if (!valueEql(self.data.provider_options, data.provider_options)) return false;
        if (self.data.json_object != data.json_object) return false;
        if (self.data.image_detail != data.image_detail) return false;
        if (!verifiedImagesEql(self.data.verified_images, data.verified_images)) return false;
        if (!responseFormatEql(self.data.response_format, data.response_format)) return false;

        if (self.shared.assembly_fingerprint != null and fingerprint != null) {
            if (!self.shared.assembly_fingerprint.?.eql(fingerprint.?)) return false;
            if (data.tool_choice == .none or data.vision_mode == .required) {
                if (!toolsEql(self.data.tools, data.tools)) return false;
            } else if (!dynamicToolMetadataEql(self.data.tools.selected_dynamic, data.tools.selected_dynamic)) {
                return false;
            }
        } else {
            if (!chatMessagesEql(self.data.instructions, data.instructions)) return false;
            if (!toolsEql(self.data.tools, data.tools)) return false;
        }

        return chatMessagesEql(self.data.messages, data.messages[0..self.data.messages.len]);
    }

    /// Copies every retained original user message into arena in projection order.
    /// Host feedback and compacted-away messages are not reconstructed as requests.
    pub fn originalRequests(self: *const Snapshot, arena: Allocator) ![]const []const u8 {
        var requests: std.ArrayList([]const u8) = .empty;
        for (self.data.messages) |message| {
            if (message.role != .user or message.host_continuation or message.host_reminder != null or
                message.permission_feedback or message.context_origin == .handoff or message.steering_delivery == .parent_agent) continue;
            const content = message.content orelse continue;
            if (!std.unicode.utf8ValidateSlice(content) or std.mem.findScalar(u8, content, 0) != null) return error.InvalidCodeReviewRequest;
            try requests.append(arena, try arena.dupe(u8, content));
        }
        return requests.toOwnedSlice(arena);
    }
};

fn optionalBytes(arena: Allocator, bytes: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (bytes) |value| try arena.dupe(u8, value) else null;
}

fn copyMessages(arena: Allocator, messages: []const types.ChatMessage) ![]const types.ChatMessage {
    const copies = try arena.dupe(types.ChatMessage, messages);
    try copyMessageContents(arena, copies);
    return copies;
}

fn copyMessageContents(arena: Allocator, copies: []types.ChatMessage) !void {
    for (copies) |*message| {
        message.content = try optionalBytes(arena, message.content);
        message.images = try types.dupeImageAttachmentSlice(arena, message.images);
        message.tool_call_id = try optionalBytes(arena, message.tool_call_id);
        message.tool_name = try optionalBytes(arena, message.tool_name);
        message.tool_calls = try types.dupeToolCallSlice(arena, message.tool_calls);
        if (message.provider_replay) |replay| message.provider_replay = try types.dupeProviderReplay(arena, replay);
        if (message.tool_result_memory) |memory| {
            var source = memory;
            var aliased_preview: ?[]const u8 = null;
            if (source.output_handle != null) {
                if (source.preview) |preview| {
                    if (preview.len > 0) {
                        if (message.content) |content| {
                            if (std.mem.find(u8, content, preview)) |start| {
                                aliased_preview = content[start .. start + preview.len];
                                source.preview = null;
                            }
                        }
                    }
                }
            }
            var copied = try types.dupeToolResultMemory(arena, source);
            if (aliased_preview) |preview| copied.preview = preview;
            message.tool_result_memory = copied;
        }
        if (message.host_reminder) |*reminder| reminder.id = try arena.dupe(u8, reminder.id);
        message.host_reminder_notice = try optionalBytes(arena, message.host_reminder_notice);
        message.root_user_steering = try optionalBytes(arena, message.root_user_steering);
        message.presentation_id = try optionalBytes(arena, message.presentation_id);
        if (message.snapcompact_archive) |archive| message.snapcompact_archive = try types.dupeSnapcompactArchive(arena, archive);
    }
}

// Model schemas are immutable value trees of structs, tagged unions, and
// pointers/slices. Recursing over their declared shape preserves exact schema
// semantics without serializing and reconstructing a second schema dialect.
fn copySchema(comptime T: type, arena: Allocator, source: T) Allocator.Error!T {
    return switch (@typeInfo(T)) {
        .pointer => |pointer| switch (pointer.size) {
            .slice => blk: {
                const copies = try arena.alloc(pointer.child, source.len);
                for (source, copies) |item, *copy| copy.* = try copySchema(pointer.child, arena, item);
                break :blk copies;
            },
            .one => blk: {
                if (@typeInfo(pointer.child) == .@"fn") break :blk source;
                const copy = try arena.create(pointer.child);
                copy.* = try copySchema(pointer.child, arena, source.*);
                break :blk copy;
            },
            else => @compileError("Unexpected model schema pointer"),
        },
        .optional => |optional| if (source) |value| try copySchema(optional.child, arena, value) else null,
        .@"struct" => |info| blk: {
            var copy = source;
            inline for (info.fields) |field| @field(copy, field.name) = try copySchema(field.type, arena, @field(source, field.name));
            break :blk copy;
        },
        .@"union" => blk: {
            switch (source) {
                inline else => |value, tag| break :blk @unionInit(T, @tagName(tag), try copySchema(@TypeOf(value), arena, value)),
            }
        },
        else => source,
    };
}

fn copyJson(arena: Allocator, value: std.json.Value) Allocator.Error!std.json.Value {
    return switch (value) {
        .string => |text| .{ .string = try arena.dupe(u8, text) },
        .number_string => |text| .{ .number_string = try arena.dupe(u8, text) },
        .array => |items| blk: {
            var copies = std.json.Array.init(arena);
            try copies.ensureTotalCapacity(items.items.len);
            for (items.items) |item| copies.appendAssumeCapacity(try copyJson(arena, item));
            break :blk .{ .array = copies };
        },
        .object => |object| blk: {
            var copy: std.json.ObjectMap = .empty;
            try copy.ensureTotalCapacity(arena, object.count());
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                try copy.put(arena, try arena.dupe(u8, entry.key_ptr.*), try copyJson(arena, entry.value_ptr.*));
            }
            break :blk .{ .object = copy };
        },
        else => value,
    };
}

fn copyRequest(arena: Allocator, source: streams.RequestData) !streams.RequestData {
    var data = source;
    data.model = try arena.dupe(u8, source.model);
    data.instructions = try copyMessages(arena, source.instructions);
    data.messages = try copyMessages(arena, source.messages);
    // Serializers also consult registry metadata for native tools and look.
    // Callback addresses are static code; all registry data is arena-owned.
    data.tools.registry.tools = try copySchema(@TypeOf(source.tools.registry.tools), arena, source.tools.registry.tools);
    data.tools.advertised_names = try copySchema([]const []const u8, arena, source.tools.advertised_names);
    data.tools.advertised_functions = try copySchema([]const schema.FunctionSchema, arena, source.tools.advertised_functions);
    data.tools.additional_functions = try copySchema([]const schema.FunctionSchema, arena, source.tools.additional_functions);
    const dynamic = try arena.dupe(streams.DynamicFunctionTool, source.tools.selected_dynamic);
    for (dynamic) |*tool| {
        tool.name = try arena.dupe(u8, tool.name);
        tool.description = try arena.dupe(u8, tool.description);
        tool.input_schema = try copyJson(arena, tool.input_schema);
    }
    data.tools.selected_dynamic = dynamic;
    if (source.verified_images) |verified| {
        const copies = try arena.dupe(images.VerifiedSnapshot, verified);
        for (copies) |*image| {
            image.bytes = try arena.dupe(u8, image.bytes);
            image.media_type = try arena.dupe(u8, image.media_type);
        }
        data.verified_images = copies;
    }
    if (source.response_format) |format| data.response_format = .{
        .name = try arena.dupe(u8, format.name),
        .description = try arena.dupe(u8, format.description),
        .schema = try copyJson(arena, format.schema),
    };
    // The foreground cancellation flag belongs to the retired execution.
    // Every fork installs its own cancellation state at run time.
    data.budget = null;
    return data;
}

fn optionalBytesEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn providerIdEql(a: model_provider.ProviderId, b: model_provider.ProviderId) bool {
    if (!a.eql(b)) return false;
    const ab = a.configured.binding;
    const bb = b.configured.binding;
    if (ab == null and bb == null) return true;
    if (ab == null or bb == null) return false;
    return std.mem.eql(u8, &ab.?, &bb.?);
}

fn providerEql(a: streams.Provider, source_context: ?*anyopaque, b: streams.Provider) bool {
    if (a.stream_fn != b.stream_fn) return false;
    if (a.build_request_fn != b.build_request_fn) return false;
    if (a.project_replay_fn != b.project_replay_fn) return false;
    if (a.snapshot_context_fn != b.snapshot_context_fn) return false;
    if (!std.mem.eql(u8, a.name, b.name)) return false;
    if (a.provider_id == null and b.provider_id == null) {
        return source_context == b.context;
    }
    if (a.provider_id == null or b.provider_id == null) return false;
    const a_id = a.provider_id.?;
    const b_id = b.provider_id.?;
    if (!providerIdEql(a_id, b_id)) return false;
    if (source_context == b.context) return true;
    return a_id.same_authority(b_id);
}

fn credentialEql(a: streams.CredentialLease, b: streams.CredentialLease) bool {
    if (@intFromEnum(a) != @intFromEnum(b)) return false;
    return switch (a) {
        .host_managed => true,
        .direct => |ad| blk: {
            const bd = b.direct;
            break :blk std.mem.eql(u8, ad.secret_bytes, bd.secret_bytes) and
                ad.source == bd.source and
                optionalBytesEql(ad.account_id, bd.account_id) and
                optionalBytesEql(ad.tenant_context, bd.tenant_context);
        },
    };
}

fn verifiedImagesEql(a: ?[]const images.VerifiedSnapshot, b: ?[]const images.VerifiedSnapshot) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    const av = a.?;
    const bv = b.?;
    if (av.len != bv.len) return false;
    for (av, bv) |x, y| {
        if (!std.mem.eql(u8, x.bytes, y.bytes) or !std.mem.eql(u8, x.media_type, y.media_type)) return false;
    }
    return true;
}

fn responseFormatEql(a: ?streams.StructuredResponseFormat, b: ?streams.StructuredResponseFormat) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    const af = a.?;
    const bf = b.?;
    return std.mem.eql(u8, af.name, bf.name) and
        std.mem.eql(u8, af.description, bf.description) and
        jsonEql(af.schema, bf.schema);
}

fn dynamicToolMetadataEql(a: []const streams.DynamicFunctionTool, b: []const streams.DynamicFunctionTool) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.unavailable != y.unavailable) return false;
        if (!valueEql(x.mcp_binding, y.mcp_binding)) return false;
    }
    return true;
}

fn toolsEql(a: streams.ToolSelection, b: streams.ToolSelection) bool {
    if (a.computer != b.computer or
        a.computer_display_width != b.computer_display_width or
        a.computer_display_height != b.computer_display_height)
    {
        return false;
    }
    if (!valueEql(a.advertised_names, b.advertised_names)) return false;
    if (!valueEql(a.advertised_functions, b.advertised_functions)) return false;
    if (!valueEql(a.additional_functions, b.additional_functions)) return false;
    if (!valueEql(a.selected_dynamic, b.selected_dynamic)) return false;
    return valueEql(a.registry.tools, b.registry.tools);
}

fn chatMessagesEql(a: []const types.ChatMessage, b: []const types.ChatMessage) bool {
    if (a.len != b.len) return false;
    if (a.ptr == b.ptr) return true;
    for (a, b) |x, y| {
        if (!valueEql(x, y)) return false;
    }
    return true;
}

fn jsonEql(a: std.json.Value, b: std.json.Value) bool {
    if (@intFromEnum(a) != @intFromEnum(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |v| v == b.bool,
        .integer => |v| v == b.integer,
        .float => |v| @as(u64, @bitCast(v)) == @as(u64, @bitCast(b.float)),
        .number_string => |v| std.mem.eql(u8, v, b.number_string),
        .string => |v| std.mem.eql(u8, v, b.string),
        .array => |arr| blk: {
            const other = b.array;
            if (arr.items.len != other.items.len) break :blk false;
            for (arr.items, other.items) |x, y| {
                if (!jsonEql(x, y)) break :blk false;
            }
            break :blk true;
        },
        .object => |obj| blk: {
            const other = b.object;
            if (obj.count() != other.count()) break :blk false;
            var it = obj.iterator();
            while (it.next()) |entry| {
                const other_val = other.get(entry.key_ptr.*) orelse break :blk false;
                if (!jsonEql(entry.value_ptr.*, other_val)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn valueEql(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    if (T == std.json.Value) return jsonEql(a, b);
    if (T == model_provider.ProviderId) return providerIdEql(a, b);
    if (T == types.ToolCall) {
        inline for (@typeInfo(types.ToolCall).@"struct".fields) |field| {
            if (comptime std.mem.eql(u8, field.name, "resolved_skill")) continue;
            if (!valueEql(@field(a, field.name), @field(b, field.name))) return false;
        }
        return true;
    }
    return switch (@typeInfo(T)) {
        .pointer => |pointer| switch (pointer.size) {
            .slice => blk: {
                if (a.len != b.len) break :blk false;
                if (a.ptr == b.ptr) break :blk true;
                if (pointer.child == u8) break :blk std.mem.eql(u8, a, b);
                for (a, b) |x, y| {
                    if (!valueEql(x, y)) break :blk false;
                }
                break :blk true;
            },
            .one => blk: {
                if (@typeInfo(pointer.child) == .@"fn") break :blk a == b;
                if (a == b) break :blk true;
                break :blk valueEql(a.*, b.*);
            },
            else => @compileError("Unexpected pointer type in review_scope valueEql"),
        },
        .optional => blk: {
            if (a == null and b == null) break :blk true;
            if (a == null or b == null) break :blk false;
            break :blk valueEql(a.?, b.?);
        },
        .@"struct" => |info| blk: {
            inline for (info.fields) |field| {
                if (!valueEql(@field(a, field.name), @field(b, field.name))) break :blk false;
            }
            break :blk true;
        },
        .@"union" => blk: {
            if (@intFromEnum(a) != @intFromEnum(b)) break :blk false;
            switch (a) {
                inline else => |av, tag| break :blk valueEql(av, @field(b, @tagName(tag))),
            }
        },
        .array => |array| blk: {
            if (array.child == u8) break :blk std.mem.eql(u8, &a, &b);
            for (a, b) |x, y| {
                if (!valueEql(x, y)) break :blk false;
            }
            break :blk true;
        },
        else => a == b,
    };
}
