//! Session-authorized lazy transcript sources. The model retains only bounded
//! inline strings or verified BlobStore references; sidecars stay capabilities.
const std = @import("std");
const transcript = @import("transcript.zig");
const queries = @import("queries.zig");
const drafts = @import("drafts.zig");
const session_host = @import("session_host.zig");
const child_state = @import("../subagent/child_state.zig");
const domain = @import("../subagent/domain.zig");
const detail_view = @import("../subagent/detail_view.zig");
const conversation_history = @import("conversation_history.zig");
const result_store = @import("../session/result_store.zig");
const command_replay = @import("../session/command_replay_store.zig");
const io_mod = @import("../shared/io.zig");
const jsonrpc = @import("../shared/jsonrpc.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const Allocator = std.mem.Allocator;

pub const max_inline_detail_bytes: usize = 4 * 1024 * 1024;
pub const max_encoded_detail_response_bytes: usize = 12 * 1024 * 1024;
pub const Options = struct {
    inline_limit_bytes: usize = max_inline_detail_bytes,
    response_budget_bytes: usize = max_encoded_detail_response_bytes,
    request_id: ?jsonrpc.RequestId = null,
};
const page_bytes = 64 * 1024;

pub const Detail = struct {
    output: ?[]const u8 = null,
    raw_input: ?[]const u8 = null,
    raw_result: ?[]const u8 = null,
    output_blob: ?drafts.BlobRef = null,
    raw_input_blob: ?drafts.BlobRef = null,
    raw_result_blob: ?drafts.BlobRef = null,
    /// The saved result sidecar exists but no longer reads; clients keep the
    /// preview and mark the full result unavailable. An unreadable command
    /// replay simply omits `output`.
    raw_result_unavailable: ?bool = null,
    /// A root subagent call's child state, calls, and answer, which main's
    /// full transcript resolved in process. Parallel calls settle as a batch,
    /// so the child's own outcome stands in until the parent result lands.
    subagent: ?detail_view.ChildActivity = null,

    pub fn jsonStringify(self: Detail, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (std.meta.fields(Detail)) |field| {
            if (@field(self, field.name)) |value| {
                try writer.objectField(field.name);
                try writer.write(value);
            }
        }
        try writer.endObject();
    }

    pub fn deinit(self: *Detail, alloc: Allocator) void {
        inline for (.{ "output", "raw_input", "raw_result" }) |field| {
            if (@field(self, field)) |text| alloc.free(text);
            if (@field(self, field ++ "_blob")) |ref| {
                alloc.free(ref.blob_id);
                alloc.free(ref.mime_type);
                if (ref.name) |name| alloc.free(name);
            }
        }
        if (self.subagent) |*activity| activity.deinit(alloc);
        self.* = undefined;
    }
};

/// Store and identities are borrowed for the projection/model's use. A root
/// embeds this binding in SessionHost. Read-only child projections keep it on
/// their reader stack and charge references to their attached owning parent.
pub const Binding = struct {
    store: *queries.BlobStore,
    owner_session_id: []const u8,
    source_session_id: []const u8,

    pub fn init(store: *queries.BlobStore, owner_session_id: []const u8, source_session_id: []const u8) Binding {
        return .{ .store = store, .owner_session_id = owner_session_id, .source_session_id = source_session_id };
    }

    pub fn retainer(self: *Binding) transcript.DetailRetainer {
        return .{ .ctx = self, .retain_fn = retain };
    }

    fn entity(self: *const Binding, alloc: Allocator, block_id: []const u8, field: transcript.DetailField, source_identity: []const u8) ![]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source_identity, &digest, .{});
        return self.entityDigest(alloc, block_id, field, digest);
    }

    fn entityDigest(self: *const Binding, alloc: Allocator, block_id: []const u8, field: transcript.DetailField, digest: [32]u8) ![]u8 {
        return std.fmt.allocPrint(alloc, "detail:{s}:{s}:{s}:{s}", .{ self.source_session_id, block_id, @tagName(field), std.fmt.bytesToHex(digest, .lower) });
    }

    fn owner(self: *const Binding, entity_id: []const u8) queries.Owner {
        return .{ .session_id = self.owner_session_id, .entity_id = entity_id, .lifetime = .until_park };
    }

    fn retain(raw: *anyopaque, block_id: []const u8, field: transcript.DetailField, bytes: []const u8) !transcript.RetainedDetail {
        const self: *Binding = @ptrCast(@alignCast(raw));
        const entity_id = try self.entity(self.store.alloc, block_id, field, bytes);
        defer self.store.alloc.free(entity_id);
        // Native publication streams directly from the caller's borrowed bytes
        // and finishes before returning. No WorkerEvent pointer escapes.
        const ref = try self.store.importBytesForOwner(self.owner(entity_id), mime(field), null, bytes);
        return .{ .key = ref.blob_id, .size = ref.size, .mime_type = ref.mime_type, .name = ref.name };
    }
};

fn mime(field: transcript.DetailField) []const u8 {
    return if (field == .raw_input) "application/json" else "text/plain";
}

fn copyRef(alloc: Allocator, ref: drafts.BlobRef) !drafts.BlobRef {
    const id = try alloc.dupe(u8, ref.blob_id);
    errdefer alloc.free(id);
    const mime_type = try alloc.dupe(u8, ref.mime_type);
    errdefer alloc.free(mime_type);
    return .{ .blob_id = id, .mime_type = mime_type, .size = ref.size, .name = if (ref.name) |name| try alloc.dupe(u8, name) else null };
}

const SubagentCall = struct { root_turn_id: u64, call_id: []u8 };

/// The root turn and call of a `subagent` tool block; null for any other block.
fn subagentCall(alloc: Allocator, model: *const transcript.TranscriptModel, block_id: []const u8) !?SubagentCall {
    for (model.blocks.items) |block| {
        if (!std.mem.eql(u8, block.block_id, block_id)) continue;
        if (block.kind != .tool or !std.mem.eql(u8, block.name orelse "", "subagent")) return null;
        const turn = block.turn_id orelse return null;
        // Legacy history (`h<N>`) passes its ordinal; the call's admission
        // receipt binds the real root, as for every cold-resumed call.
        if (turn.len < 2 or (turn[0] != 't' and turn[0] != 'h')) return null;
        const root_turn_id = std.fmt.parseInt(u64, turn[1..], 10) catch return null;
        return .{ .root_turn_id = root_turn_id, .call_id = try alloc.dupe(u8, block.tool_call_id orelse return null) };
    }
    return null;
}

const ChildLookup = struct {
    alloc: Allocator,
    call: SubagentCall,
    arguments: ?[]const u8,
    receipt: ?[]const u8,

    fn resolve(self: ChildLookup, host: ?*@import("../subagent/tool_host.zig").Runtime) !?detail_view.ChildActivity {
        const child_host = host orelse return null;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const request = (try detail_view.parseRequest(arena.allocator(), self.arguments orelse return null)) orelse return null;
        return child_host.childActivity(self.alloc, self.call.root_turn_id, self.call.call_id, request.agent, self.receipt);
    }
};

/// The registry pins an attached root/parent before entry. Child targets are
/// authorized by BOTH the parent's registry and immutable child owner marker.
/// No writable child is opened and no client-controlled filesystem path exists.
pub fn read(parent: *session_host.SessionHost, alloc: Allocator, target_id: []const u8, block_id: []const u8, request_id: ?jsonrpc.RequestId) !Detail {
    parent.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer parent.dispatch_mutex.unlock(io_mod.getIo());
    const active = parent.state() orelse return error.InvalidParams;
    const store = parent.blobs orelse return error.DetailSourceUnavailable;
    if (std.mem.eql(u8, parent.id(), target_id)) {
        var call: ?SubagentCall = null;
        defer if (call) |value| alloc.free(value.call_id);
        var detail = root: {
            parent.mutex.lockUncancelable(io_mod.getIo());
            defer parent.mutex.unlock(io_mod.getIo());
            var binding = Binding.init(store, parent.id(), parent.id());
            if (parent.transcript.blockDetail(block_id) != null) {
                call = try subagentCall(alloc, &parent.transcript, block_id);
                break :root try materializeWithOptions(alloc, &binding, &parent.transcript, block_id, .{ .request_id = request_id });
            }
            var backgrounds = parent.background_presentations.models.valueIterator();
            while (backgrounds.next()) |retained| {
                if (retained.*.model.blockDetail(block_id) != null) return materializeWithOptions(alloc, &binding, &retained.*.model, block_id, .{ .request_id = request_id });
            }
            return error.SessionNotFound;
        };
        errdefer detail.deinit(alloc);
        // The child registry is read outside the transcript lock, as the
        // host's own child projection does.
        if (call) |value| detail.subagent = try parent.withSubagentHost(ChildLookup{ .alloc = alloc, .call = value, .arguments = detail.raw_input, .receipt = detail.raw_result orelse detail.output }, ChildLookup.resolve);
        return detail;
    }
    domain.validateId(target_id) catch return error.SessionNotFound;
    const live_host = parent.runtime.dispatch_subagent_host;
    const sessions = if (live_host) |host| host.sessions else if (active.store) |*sessions| sessions else return error.SessionNotFound;
    const authority: child_state.Store = if (live_host) |host| host.managed.state_store else .{ .sessions = sessions, .parent_id = parent.id() };
    var registry = authority.load(alloc) catch |err| switch (err) {
        error.SessionNotFound, error.FileNotFound => return error.SessionNotFound,
        else => return err,
    };
    defer registry.deinit(alloc);
    _ = registry.findById(target_id) orelse return error.SessionNotFound;
    if (!try authority.ownsChildSession(alloc, target_id)) return error.SessionNotFound;
    var capability = try sessions.openListedChildCapabilityReadOnly(alloc, target_id);
    defer capability.deinit();
    var binding = Binding.init(store, parent.id(), target_id);
    var model = transcript.TranscriptModel.init(alloc);
    defer model.deinit();
    try model.setSession(&capability, active.workspace_root);
    model.setDetailRetainer(binding.retainer());
    try conversation_history.projectReadOnly(alloc, sessions, target_id, &model);
    // A live child's unflushed arguments are deliberately unavailable rather
    // than copied/spooled from its optional nonblocking observer.
    if (model.blockDetail(block_id) == null) return error.SessionNotFound;
    return materializeWithOptions(alloc, &binding, &model, block_id, .{ .request_id = request_id });
}

pub fn materialize(alloc: Allocator, binding: *Binding, model: *const transcript.TranscriptModel, block_id: []const u8) !Detail {
    return materializeWithOptions(alloc, binding, model, block_id, .{});
}

pub fn materializeWithOptions(alloc: Allocator, binding: *Binding, model: *const transcript.TranscriptModel, block_id: []const u8, options: Options) !Detail {
    const sources = model.blockDetail(block_id) orelse return error.InvalidParams;
    var detail: Detail = .{};
    errdefer detail.deinit(alloc);
    inline for (.{ "output", "raw_input", "raw_result" }) |field_name| {
        if (@field(sources, field_name)) |source| {
            const field = @field(transcript.DetailField, field_name);
            if (resolve(alloc, binding, model, block_id, field, source, options.inline_limit_bytes)) |value| switch (value) {
                .inline_text => |text| @field(detail, field_name) = text,
                .blob => |ref| @field(detail, field_name ++ "_blob") = ref,
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    if (field == .raw_input or (source != .sidecar and source != .command_replay)) return err;
                    telemetry.event(.warn, "session", "detail_source_unavailable", .{}, "field={s} err={s}", .{ field_name, @errorName(err) });
                    if (field == .raw_result) detail.raw_result_unavailable = true;
                },
            }
        }
    }
    try fitResponseBudget(alloc, binding, block_id, &detail, options);
    return detail;
}

fn encodedStringBytes(text: []const u8) !u64 {
    var buffer: [256]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&buffer);
    try std.json.Stringify.value(text, .{}, &counter.writer);
    return counter.fullCount();
}

fn encodedResponseBytes(detail: Detail, request_id: ?jsonrpc.RequestId) !u64 {
    var buffer: [256]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&buffer);
    try counter.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (request_id) |id| switch (id) {
        .integer => |number| try std.json.Stringify.value(number, .{}, &counter.writer),
        .string => |text| try jsonrpc.writeJsonStr(text, &counter.writer),
        .null => try counter.writer.writeAll("null"),
    } else try counter.writer.writeAll("null");
    try counter.writer.writeAll(",\"result\":");
    try std.json.Stringify.value(detail, .{ .emit_null_optional_fields = false }, &counter.writer);
    try counter.writer.writeAll("}\n");
    return counter.fullCount();
}

fn fitResponseBudget(alloc: Allocator, binding: *Binding, block_id: []const u8, detail: *Detail, options: Options) !void {
    while (try encodedResponseBytes(detail.*, options.request_id) > options.response_budget_bytes) {
        var largest: ?transcript.DetailField = null;
        var largest_bytes: u64 = 0;
        inline for (.{ "output", "raw_input", "raw_result" }) |field| {
            if (@field(detail, field)) |text| {
                const bytes = try encodedStringBytes(text);
                if (largest == null or bytes > largest_bytes) {
                    largest = @field(transcript.DetailField, field);
                    largest_bytes = bytes;
                }
            }
        }
        const selected = largest orelse return error.DetailResponseTooLarge;
        inline for (.{ "output", "raw_input", "raw_result" }) |field| {
            if (selected == @field(transcript.DetailField, field)) {
                const text = @field(detail, field).?;
                const retained = try Binding.retain(binding, block_id, selected, text);
                var borrowed = try binding.store.borrow(retained.key);
                defer borrowed.deinit();
                @field(detail, field ++ "_blob") = try copyRef(alloc, borrowed.ref);
                alloc.free(text);
                @field(detail, field) = null;
            }
        }
    }
}

const Value = union(enum) { inline_text: []const u8, blob: drafts.BlobRef };

fn resolve(alloc: Allocator, binding: *Binding, model: *const transcript.TranscriptModel, block_id: []const u8, field: transcript.DetailField, source: transcript.DetailSource, inline_limit: usize) !Value {
    switch (source) {
        .inline_text => |text| {
            if (text.len <= inline_limit) return .{ .inline_text = try alloc.dupe(u8, text) };
            const retained = try Binding.retain(binding, block_id, field, text);
            return retainedValue(alloc, binding, block_id, field, retained, inline_limit);
        },
        .retained => |retained| return retainedValue(alloc, binding, block_id, field, retained, inline_limit),
        .entity => |entity| {
            const entity_id = try binding.entityDigest(alloc, block_id, entity.field, entity.sha256);
            defer alloc.free(entity_id);
            var borrowed = try binding.store.borrowForOwner(binding.owner(entity_id));
            defer borrowed.deinit();
            if (borrowed.ref.size != entity.size) return error.DetailSourceUnavailable;
            return borrowedValue(alloc, binding, block_id, field, &borrowed, inline_limit);
        },
        .sidecar => |sidecar| {
            const capability = model.capability orelse return error.DetailSourceUnavailable;
            var reader = try result_store.openReaderManaged(alloc, capability, sidecar.handle);
            defer reader.deinit();
            if (sidecar.stored_bytes != 0 and reader.size != sidecar.stored_bytes) return error.ResultSizeMismatch;
            var source_reader: SourceReader = .{ .source = .{ .result = &reader }, .plain = field == .output, .identity = sidecar.handle };
            return resolveReader(alloc, binding, block_id, field, &source_reader, inline_limit);
        },
        .command_replay => |descriptor| {
            const capability = model.capability orelse return error.DetailSourceUnavailable;
            var reader = try command_replay.Reader.open(alloc, capability, descriptor);
            defer reader.deinit();
            var source_reader: SourceReader = .{ .source = .{ .command = &reader }, .plain = true, .identity = descriptor.handle };
            return resolveReader(alloc, binding, block_id, field, &source_reader, inline_limit);
        },
    }
}

fn retainedValue(alloc: Allocator, binding: *Binding, block_id: []const u8, field: transcript.DetailField, retained: transcript.RetainedDetail, inline_limit: usize) !Value {
    var borrowed = try binding.store.borrow(retained.key);
    defer borrowed.deinit();
    if (borrowed.ref.size != retained.size) return error.DetailSourceUnavailable;
    return borrowedValue(alloc, binding, block_id, field, &borrowed, inline_limit);
}

fn borrowedValue(alloc: Allocator, binding: *Binding, block_id: []const u8, field: transcript.DetailField, borrowed: *queries.BlobBorrow, inline_limit: usize) !Value {
    if (!std.mem.eql(u8, borrowed.ref.mime_type, mime(field))) return error.InvalidParams;
    if (field == .output) {
        var reader: SourceReader = .{ .source = .{ .blob = borrowed }, .plain = true, .identity = borrowed.ref.blob_id };
        return resolveReader(alloc, binding, block_id, field, &reader, inline_limit);
    }
    if (borrowed.ref.size > inline_limit) return .{ .blob = try copyRef(alloc, borrowed.ref) };
    const bytes = try alloc.alloc(u8, @intCast(borrowed.ref.size));
    errdefer alloc.free(bytes);
    if (try borrowed.readRange(0, bytes) != bytes.len) return error.EndOfStream;
    return .{ .inline_text = bytes };
}

const SourceReader = struct {
    source: union(enum) { result: *result_store.ResultReader, command: *command_replay.Reader, blob: *queries.BlobBorrow },
    plain: bool,
    identity: []const u8,
    filter: transcript.PlainFilter = .{},
    offset: u64 = 0,
    buffer: [page_bytes]u8 = undefined,
    cursor: usize = 0,
    available: usize = 0,

    fn next(self: *SourceReader) !?u8 {
        switch (self.source) {
            .command => |reader| return if (try reader.nextByte()) |byte| byte.value else null,
            .blob => |reader| {
                if (self.cursor == self.available) {
                    self.available = try reader.readRange(self.offset, &self.buffer);
                    self.offset += self.available;
                    self.cursor = 0;
                    if (self.available == 0) return null;
                }
                const byte = self.buffer[self.cursor];
                self.cursor += 1;
                return byte;
            },
            .result => |reader| {
                if (self.cursor == self.available) {
                    self.available = try reader.file.readRangeInto(self.offset, &self.buffer);
                    self.offset += self.available;
                    self.cursor = 0;
                    if (self.available == 0) return null;
                }
                const byte = self.buffer[self.cursor];
                self.cursor += 1;
                return byte;
            },
        }
    }

    fn read(self: *SourceReader, out: []u8) !usize {
        var written: usize = 0;
        while (written < out.len) {
            const byte = try self.next() orelse break;
            const visible = if (self.plain) self.filter.push(byte) else byte;
            if (visible) |value| {
                out[written] = value;
                written += 1;
            }
        }
        return written;
    }
};

const PrefixedReader = struct {
    prefix: []const u8,
    cursor: usize = 0,
    source: *SourceReader,

    fn read(raw: ?*anyopaque, _: u64, out: []u8) !usize {
        const self: *PrefixedReader = @ptrCast(@alignCast(raw.?));
        if (self.cursor < self.prefix.len) {
            const count = @min(out.len, self.prefix.len - self.cursor);
            @memcpy(out[0..count], self.prefix[self.cursor..][0..count]);
            self.cursor += count;
            return count;
        }
        return self.source.read(out);
    }
};

fn resolveReader(alloc: Allocator, binding: *Binding, block_id: []const u8, field: transcript.DetailField, reader: *SourceReader, inline_limit: usize) !Value {
    var prefix: std.ArrayList(u8) = .empty;
    defer prefix.deinit(alloc);
    var page: [page_bytes]u8 = undefined;
    while (prefix.items.len < inline_limit) {
        const count = try reader.read(page[0..@min(page.len, inline_limit - prefix.items.len)]);
        if (count == 0) return .{ .inline_text = try prefix.toOwnedSlice(alloc) };
        try prefix.appendSlice(alloc, page[0..count]);
    }
    // Probe exactly one byte, so the bounded prefix never becomes a hidden
    // whole-result allocation. The Store reads this prefix and the tail once.
    var probe: [1]u8 = undefined;
    if (try reader.read(&probe) == 0) return .{ .inline_text = try prefix.toOwnedSlice(alloc) };
    var tail = PrefixedReader{ .prefix = &probe, .source = reader };
    var combined = PrefixChain{ .prefix = prefix.items, .tail = &tail };
    const entity_id = try binding.entity(alloc, block_id, field, reader.identity);
    defer alloc.free(entity_id);
    const ref = try binding.store.importReaderForOwner(binding.owner(entity_id), mime(field), null, null, &combined, PrefixChain.read);
    return .{ .blob = try copyRef(alloc, ref) };
}

const PrefixChain = struct {
    prefix: []const u8,
    cursor: usize = 0,
    tail: *PrefixedReader,

    fn read(raw: ?*anyopaque, offset: u64, out: []u8) !usize {
        const self: *PrefixChain = @ptrCast(@alignCast(raw.?));
        if (self.cursor < self.prefix.len) {
            const count = @min(out.len, self.prefix.len - self.cursor);
            @memcpy(out[0..count], self.prefix[self.cursor..][0..count]);
            self.cursor += count;
            return count;
        }
        return PrefixedReader.read(self.tail, offset, out);
    }
};
