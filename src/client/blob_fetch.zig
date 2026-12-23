//! Callback-driven `_reirin/blob/get` fetching and owned result adaptation.
//! No transport, host, or UI imports. Call from one owner thread; send_fn queues
//! a request and must not reenter the Fetcher. Callback context must outlive its
//! fetch. Cancellation releases local state only; late replies are unhandled.
//! Fetcher success transfers the exact byte allocation to its caller, who must
//! wipe sensitive bytes and free it with the allocator passed to init. Failed
//! fetches and all Runtime-owned completed payloads are wiped before freeing.
const std = @import("std");
const test_tier = @import("test_tier");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Keeps each base64 response comfortably below the protocol frame bound. This
/// limits individual requests, not the size of a blob or concurrent fetches.
pub const chunk_bytes: u64 = 256 * 1024;
pub const SendFn = *const fn (context: *anyopaque, blob_id: []const u8, offset: u64, length: u64) anyerror!u64;

pub const Completion = struct {
    tag: u64,
    /// Owned by the caller; free with the Fetcher's allocator, after wiping if
    /// sensitive. Fetcher.deinit/cancel_all never touch a completed allocation.
    bytes: []u8,
};

pub const Outcome = union(enum) {
    unhandled,
    pending,
    complete: Completion,
};

/// In addition to OutOfMemory and errors propagated from send_fn, operations
/// report InvalidBlobReference, InvalidBlobSize, BlobSizeOverflow,
/// InvalidBlobResponse, InvalidBlobBase64, BlobChunkTooLarge,
/// BlobSizeMismatch, BlobEarlyEof, BlobMissingEof, BlobNoProgress, and
/// BlobRequestCollision. Any known response error destroys that fetch; other
/// active fetches remain owned. Unknown responses are never inspected.
pub const Fetcher = struct {
    alloc: Allocator,
    requests: std.AutoHashMapUnmanaged(u64, Fetch) = .empty,

    const Metadata = struct {
        blob_id: []u8,
        mime_type: []u8,
        size: usize,
        name: ?[]u8,

        fn clone(alloc: Allocator, blob: Value) !Metadata {
            if (blob != .object) return error.InvalidBlobReference;
            const id = blob.object.get("blob_id") orelse return error.InvalidBlobReference;
            const mime = blob.object.get("mime_type") orelse return error.InvalidBlobReference;
            const size_value = blob.object.get("size") orelse return error.InvalidBlobReference;
            if (id != .string or id.string.len == 0 or mime != .string or mime.string.len == 0)
                return error.InvalidBlobReference;
            const size_u64 = try declaredSize(size_value);
            const size = std.math.cast(usize, size_u64) orelse return error.BlobSizeOverflow;
            const name_value = blob.object.get("name");
            if (name_value) |name| {
                if (name != .string and name != .null) return error.InvalidBlobReference;
            }
            const owned_id = try alloc.dupe(u8, id.string);
            errdefer alloc.free(owned_id);
            const owned_mime = try alloc.dupe(u8, mime.string);
            errdefer alloc.free(owned_mime);
            const owned_name = if (name_value) |name|
                if (name == .string) try alloc.dupe(u8, name.string) else null
            else
                null;
            return .{ .blob_id = owned_id, .mime_type = owned_mime, .size = size, .name = owned_name };
        }

        fn deinit(self: *Metadata, alloc: Allocator) void {
            alloc.free(self.blob_id);
            alloc.free(self.mime_type);
            if (self.name) |name| alloc.free(name);
            self.* = undefined;
        }
    };

    const Fetch = struct {
        metadata: Metadata,
        tag: u64,
        context: *anyopaque,
        send_fn: SendFn,
        bytes: []u8,
        offset: usize = 0,
        /// Includes the current decode destination, so a decoder error also
        /// wipes any bytes it wrote before rejecting the input.
        wipe_len: usize = 0,
        requested: u64 = 0,

        fn deinit(self: *Fetch, alloc: Allocator) void {
            wipeFreeBytes(alloc, self.bytes, self.wipe_len);
            self.metadata.deinit(alloc);
            self.* = undefined;
        }

        fn send(self: *Fetch) !u64 {
            self.requested = @min(chunk_bytes, self.metadata.size - self.offset);
            return self.send_fn(self.context, self.metadata.blob_id, @intCast(self.offset), self.requested);
        }
    };

    pub fn init(alloc: Allocator) Fetcher {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Fetcher) void {
        self.cancel_all();
        self.requests.deinit(self.alloc);
        self.* = undefined;
    }

    /// Clones all BlobRef metadata and reserves the declared byte allocation
    /// before sending. On error retains no ownership of this new fetch.
    pub fn begin(self: *Fetcher, blob: Value, tag: u64, context: *anyopaque, send_fn: SendFn) !void {
        var metadata = try Metadata.clone(self.alloc, blob);
        errdefer metadata.deinit(self.alloc);
        const bytes = try self.alloc.alloc(u8, metadata.size);
        errdefer self.alloc.free(bytes);
        // No allocation may fail after the request has been queued.
        try self.requests.ensureUnusedCapacity(self.alloc, 1);
        var fetch: Fetch = .{ .metadata = metadata, .tag = tag, .context = context, .send_fn = send_fn, .bytes = bytes };
        const id = try fetch.send();
        if (self.requests.contains(id)) return error.BlobRequestCollision;
        self.requests.putAssumeCapacityNoClobber(id, fetch);
    }

    pub fn owns_request(self: *const Fetcher, id: u64) bool {
        return self.requests.contains(id);
    }

    /// A known response is consumed exactly once. A response error cancels the
    /// fetch, including failures queueing its next chunk. The caller already
    /// knows the request's purpose/tag; no bytes survive such errors.
    pub fn handle_response(self: *Fetcher, id: u64, result: Value) !Outcome {
        const entry = self.requests.fetchRemove(id) orelse return .unhandled;
        var fetch = entry.value;
        errdefer fetch.deinit(self.alloc);
        if (result != .object) return error.InvalidBlobResponse;
        const data = result.object.get("data_b64") orelse return error.InvalidBlobResponse;
        const eof = result.object.get("eof") orelse return error.InvalidBlobResponse;
        if (data != .string or eof != .bool) return error.InvalidBlobResponse;
        const decoder = std.base64.standard.Decoder;
        const decoded_len = decoder.calcSizeForSlice(data.string) catch return error.InvalidBlobBase64;
        if (decoded_len > fetch.metadata.size - fetch.offset) return error.BlobSizeMismatch;
        if (decoded_len > fetch.requested) return error.BlobChunkTooLarge;
        const end = fetch.offset + decoded_len; // bounded above by declared size
        if (eof.bool and end != fetch.metadata.size) return error.BlobEarlyEof;
        if (!eof.bool and end == fetch.metadata.size) return error.BlobMissingEof;
        if (!eof.bool and decoded_len == 0) return error.BlobNoProgress;
        fetch.wipe_len = end;
        decoder.decode(fetch.bytes[fetch.offset..end], data.string) catch return error.InvalidBlobBase64;
        fetch.offset = end;
        if (eof.bool) {
            const completion: Completion = .{ .tag = fetch.tag, .bytes = fetch.bytes };
            fetch.metadata.deinit(self.alloc);
            return .{ .complete = completion };
        }
        const next_id = try fetch.send();
        if (next_id == id or self.requests.contains(next_id)) return error.BlobRequestCollision;
        // Removing this request left room, and send_fn cannot reenter Fetcher.
        self.requests.putAssumeCapacityNoClobber(next_id, fetch);
        return .pending;
    }

    pub fn fail_request(self: *Fetcher, id: u64) ?u64 {
        const entry = self.requests.fetchRemove(id) orelse return null;
        var fetch = entry.value;
        const tag = fetch.tag;
        fetch.deinit(self.alloc);
        return tag;
    }

    pub fn cancel_all(self: *Fetcher) void {
        var iterator = self.requests.valueIterator();
        while (iterator.next()) |fetch| fetch.deinit(self.alloc);
        self.requests.clearRetainingCapacity();
    }
};

fn declaredSize(value: Value) !u64 {
    return switch (value) {
        .integer => |size| std.math.cast(u64, size) orelse error.InvalidBlobSize,
        .number_string => |text| blk: {
            if (text.len == 0) return error.InvalidBlobSize;
            for (text) |byte| if (byte < '0' or byte > '9') return error.InvalidBlobSize;
            break :blk std.fmt.parseInt(u64, text, 10) catch return error.BlobSizeOverflow;
        },
        else => error.InvalidBlobSize,
    };
}

/// Default-initializable ownership for Runtime(App). The App supplies `alloc`,
/// `blob_fetch: State`, nonblocking `send(method, params) !u64`, and the three
/// materialized_* callbacks. All values passed to callbacks are borrowed until
/// the callback returns; the App must clone anything it retains.
pub const State = struct {
    fetcher: ?Fetcher = null,
    deliveries: std.AutoHashMapUnmanaged(u64, *Delivery) = .empty,
    chunks: std.AutoHashMapUnmanaged(u64, *Delivery) = .empty,

    pub fn deinit(self: *State, alloc: Allocator) void {
        if (self.fetcher) |*fetcher| fetcher.deinit();
        var iterator = self.deliveries.valueIterator();
        while (iterator.next()) |delivery| delivery.*.destroy(alloc);
        self.deliveries.deinit(alloc);
        self.chunks.deinit(alloc);
        self.* = .{};
    }

    /// Cancels one in-flight root snapshot delivery and returns its original
    /// attach request id so the caller can retire its pending entry.
    pub fn cancel_one_root(self: *State, alloc: Allocator) ?u64 {
        var target: ?*Delivery = null;
        var iterator = self.deliveries.valueIterator();
        while (iterator.next()) |entry| {
            if (entry.*.kind == .root_snapshot) {
                target = entry.*;
                break;
            }
        }
        const delivery = target orelse return null;
        const original_id = delivery.original_id;
        _ = self.deliveries.remove(original_id);
        var chunk_it = self.chunks.iterator();
        while (chunk_it.next()) |entry| {
            if (entry.value_ptr.* == delivery) {
                const id = entry.key_ptr.*;
                _ = self.chunks.remove(id);
                if (self.fetcher) |*fetcher| _ = fetcher.fail_request(id);
                break;
            }
        }
        delivery.destroy(alloc);
        return original_id;
    }

    /// Cancels every in-flight root snapshot delivery and discards its
    /// buffered events so a superseded attach cannot replay into a newer one.
    pub fn cancel_root(self: *State, alloc: Allocator) void {
        while (self.cancel_one_root(alloc) != null) {}
    }
};

const DeliveryKind = enum { root_snapshot, child_snapshot, background_snapshot, detail, file_review };
const BufferedEvent = struct { seq: u64, params: Value };

/// Events buffered behind an in-flight snapshot share the daemon replay ring's
/// bounds. Past either one the client resynchronizes from a fresh snapshot
/// instead of retaining more.
pub const max_buffered_events = 4096;
const max_buffered_bytes = 16 * 1024 * 1024;

pub const EventBudget = struct {
    events: usize = 0,
    bytes: usize = 0,
    exhausted: bool = false,

    /// Charges one event about to be cloned; false once it would exceed a bound.
    pub fn admit(self: *EventBudget, event: Value) bool {
        if (self.exhausted) return false;
        const size = clonedBytes(event);
        if (self.events == max_buffered_events or size > max_buffered_bytes - self.bytes) {
            self.exhausted = true;
            return false;
        }
        self.events += 1;
        self.bytes += size;
        return true;
    }
};

/// Approximate bytes a cloneInArena copy of value retains.
fn clonedBytes(value: Value) usize {
    return @sizeOf(Value) +| switch (value) {
        .string, .number_string => |text| text.len,
        .array => |array| blk: {
            var total: usize = 0;
            for (array.items) |item| total +|= clonedBytes(item);
            break :blk total;
        },
        .object => |object| blk: {
            var total: usize = 0;
            var iterator = object.iterator();
            while (iterator.next()) |entry| total +|= entry.key_ptr.len +| clonedBytes(entry.value_ptr.*);
            break :blk total;
        },
        else => 0,
    };
}

const DeliveryField = struct {
    source: []const u8,
    target: []const u8,
    blob: Value,
    bytes: ?[]u8 = null,
};
const Delivery = struct {
    app: *anyopaque,
    original_id: u64,
    kind: DeliveryKind,
    arena: std.heap.ArenaAllocator,
    result: Value = .null,
    fields: std.ArrayList(DeliveryField) = .empty,
    active_field: usize = 0,
    session_id: ?[]const u8 = null,
    snapshot_seq: u64 = 0,
    events: std.ArrayList(BufferedEvent) = .empty,
    budget: EventBudget = .{},

    fn create(alloc: Allocator, app: *anyopaque, id: u64, kind: DeliveryKind, result: Value) !*Delivery {
        const self = try alloc.create(Delivery);
        self.* = .{ .app = app, .original_id = id, .kind = kind, .arena = .init(alloc) };
        errdefer self.destroy(alloc);
        const arena = self.arena.allocator();
        self.result = try cloneInArena(arena, result);
        if (kind == .detail) {
            var iterator = self.result.object.iterator();
            while (iterator.next()) |entry| {
                const key = entry.key_ptr.*;
                if (!std.mem.endsWith(u8, key, "_blob")) continue;
                const target = key[0 .. key.len - "_blob".len];
                if (target.len == 0 or self.result.object.contains(target)) return error.InvalidBlobEnvelope;
                try self.fields.append(arena, .{ .source = key, .target = target, .blob = entry.value_ptr.* });
            }
        } else if (kind == .file_review) {
            const blob = self.result.object.get("review_blob") orelse return error.InvalidBlobEnvelope;
            if (!std.mem.eql(u8, stringField(blob, "mime_type") orelse return error.InvalidBlobEnvelope, "application/json")) return error.InvalidBlobEnvelope;
            try self.fields.append(arena, .{ .source = "review_blob", .target = "review", .blob = blob });
        } else {
            if (self.result.object.contains("snapshot")) return error.InvalidBlobEnvelope;
            self.snapshot_seq = unsignedField(self.result, "snapshot_seq") orelse return error.InvalidBlobEnvelope;
            const identity_field = if (kind == .root_snapshot) "session_id" else if (kind == .child_snapshot) "child_session_id" else "turn_id";
            self.session_id = stringField(self.result, identity_field) orelse return error.InvalidBlobEnvelope;
            const blob = self.result.object.get("snapshot_blob") orelse return error.InvalidBlobEnvelope;
            const mime = stringField(blob, "mime_type") orelse return error.InvalidBlobEnvelope;
            if (!std.mem.eql(u8, mime, "application/json")) return error.InvalidBlobEnvelope;
            try self.fields.append(arena, .{ .source = "snapshot_blob", .target = "snapshot", .blob = blob });
        }
        return self;
    }

    fn destroy(self: *Delivery, alloc: Allocator) void {
        for (self.fields.items) |field| {
            if (field.bytes) |bytes| {
                wipeFreeBytes(alloc, bytes, bytes.len);
            }
        }
        self.arena.deinit();
        alloc.destroy(self);
    }

    // Completed allocations stay separate from the JSON arena so cleanup can
    // erase exact payload bytes before releasing any borrowed parsed strings.

    fn accept(self: *Delivery, alloc: Allocator, bytes: []u8) !void {
        const field = &self.fields.items[self.active_field];
        field.bytes = bytes; // takes ownership even when parsing fails
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidBlobUtf8;
        const arena = self.arena.allocator();
        if (self.kind == .detail) {
            _ = self.result.object.swapRemove(field.source);
            try self.result.object.put(arena, field.target, .{ .string = bytes });
        } else if (self.kind == .file_review) {
            const review = try std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .allocate = .alloc_always });
            wipeFreeBytes(alloc, bytes, bytes.len);
            field.bytes = null;
            if (review != .object) return error.InvalidBlobEnvelope;
            self.result = review;
        } else {
            const snapshot = try std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .allocate = .alloc_always });
            wipeFreeBytes(alloc, bytes, bytes.len);
            field.bytes = null;
            if ((unsignedField(snapshot, "seq") orelse return error.InvalidSnapshotSequence) != self.snapshot_seq)
                return error.SnapshotSequenceMismatch;
            if (self.kind == .background_snapshot) {
                const turn_id = stringField(snapshot, "turn_id") orelse return error.InvalidBlobEnvelope;
                if (!std.mem.eql(u8, turn_id, self.session_id.?)) return error.InvalidBlobEnvelope;
            }
            if (self.kind == .child_snapshot or self.kind == .background_snapshot) {
                self.result = snapshot;
            } else {
                _ = self.result.object.swapRemove("snapshot_blob");
                _ = self.result.object.swapRemove("snapshot_seq");
                try self.result.object.put(arena, "snapshot", snapshot);
            }
        }
        self.active_field += 1;
    }
};

/// Native framed result adaptation only. Hook on_response before removing the
/// original App pending request; blob/get requests are ordinary App sends, but
/// the original pending request survives until a materialized_* callback.
pub fn Runtime(comptime App: type) type {
    return struct {
        pub fn on_response(app: *App, id: u64, method: []const u8, result: Value) !bool {
            const state = &app.blob_fetch;
            if (state.chunks.fetchRemove(id)) |entry| {
                const delivery = entry.value;
                const outcome = state.fetcher.?.handle_response(id, result) catch |err| {
                    try failed(app, delivery, err);
                    return true;
                };
                switch (outcome) {
                    .pending => {},
                    .unhandled => try failed(app, delivery, error.BlobRequestNotOwned),
                    .complete => |completion| {
                        delivery.accept(app.alloc, completion.bytes) catch |err| {
                            try failed(app, delivery, err);
                            return true;
                        };
                        if (delivery.active_field < delivery.fields.items.len) {
                            startField(app, delivery) catch |err| try failed(app, delivery, err);
                        } else {
                            try finished(app, delivery);
                        }
                    },
                }
                return true;
            }
            const kind = envelopeKind(method, result) orelse return false;
            if (state.deliveries.contains(id)) return error.BlobRequestCollision;
            const delivery = Delivery.create(app.alloc, app, id, kind, result) catch |err| {
                try app.materialization_failed(id, err);
                return true;
            };
            state.deliveries.ensureUnusedCapacity(app.alloc, 1) catch |err| {
                delivery.destroy(app.alloc);
                try app.materialization_failed(id, err);
                return true;
            };
            state.deliveries.putAssumeCapacityNoClobber(id, delivery);
            if (state.fetcher == null) state.fetcher = Fetcher.init(app.alloc);
            startField(app, delivery) catch |err| try failed(app, delivery, err);
            return true;
        }

        pub fn request_failed(app: *App, id: u64, err: anyerror) !bool {
            if (app.blob_fetch.chunks.fetchRemove(id)) |entry| {
                _ = app.blob_fetch.fetcher.?.fail_request(id);
                try failed(app, entry.value, err);
                return true;
            }
            if (app.blob_fetch.deliveries.get(id)) |delivery| {
                try failed(app, delivery, err);
                return true;
            }
            return false;
        }

        /// Captures only root attach events. Events at/before the snapshot are
        /// already represented by it and are swallowed; newer events are owned
        /// until the whole snapshot has passed sequence validation. Child
        /// snapshots never create a live subscription or consume notifications.
        pub fn buffer_session_event(app: *App, params: Value) !bool {
            const session_id = stringField(params, "session_id") orelse return false;
            const seq = unsignedField(params, "seq") orelse return false;
            var buffered = false;
            var iterator = app.blob_fetch.deliveries.valueIterator();
            while (iterator.next()) |item| {
                const delivery = item.*;
                if (delivery.kind != .root_snapshot or !std.mem.eql(u8, delivery.session_id.?, session_id)) continue;
                buffered = true;
                if (seq <= delivery.snapshot_seq) continue;
                // Past the budget a fresh attach replaces this snapshot and its replay.
                const buffered_event = if (delivery.budget.admit(params)) bufferEvent(delivery, seq, params) else error.SnapshotEventBufferFull;
                buffered_event catch |err| {
                    try failed(app, delivery, err);
                    return true;
                };
            }
            return buffered;
        }

        fn bufferEvent(delivery: *Delivery, seq: u64, params: Value) !void {
            const arena = delivery.arena.allocator();
            const owned = try cloneInArena(arena, params);
            try delivery.events.append(arena, .{ .seq = seq, .params = owned });
        }

        fn startField(app: *App, delivery: *Delivery) !void {
            try app.blob_fetch.fetcher.?.begin(delivery.fields.items[delivery.active_field].blob, delivery.original_id, delivery, sendBlob);
        }

        fn sendBlob(context: *anyopaque, blob_id: []const u8, offset: u64, length: u64) anyerror!u64 {
            const delivery: *Delivery = @ptrCast(@alignCast(context));
            const app: *App = @ptrCast(@alignCast(delivery.app));
            const state = &app.blob_fetch;
            try state.chunks.ensureUnusedCapacity(app.alloc, 1);
            const id = try app.send("_reirin/blob/get", .{ .blob_id = blob_id, .offset = offset, .length = length });
            if (state.chunks.contains(id) or state.deliveries.contains(id)) return error.BlobRequestCollision;
            state.chunks.putAssumeCapacityNoClobber(id, delivery);
            return id;
        }

        fn remove(app: *App, delivery: *Delivery) void {
            _ = app.blob_fetch.deliveries.remove(delivery.original_id);
            // A delivery has one in-flight chunk, including when a fetch's
            // callback queued a colliding/reused request id before rejecting it.
            var iterator = app.blob_fetch.chunks.iterator();
            while (iterator.next()) |entry| {
                if (entry.value_ptr.* == delivery) {
                    const id = entry.key_ptr.*;
                    _ = app.blob_fetch.chunks.remove(id);
                    _ = app.blob_fetch.fetcher.?.fail_request(id);
                    break;
                }
            }
        }

        fn failed(app: *App, delivery: *Delivery, err: anyerror) !void {
            const original_id = delivery.original_id;
            remove(app, delivery);
            defer delivery.destroy(app.alloc);
            try app.materialization_failed(original_id, err);
        }

        fn finished(app: *App, delivery: *Delivery) !void {
            remove(app, delivery);
            defer delivery.destroy(app.alloc);
            std.mem.sort(BufferedEvent, delivery.events.items, {}, struct {
                fn lessThan(_: void, left: BufferedEvent, right: BufferedEvent) bool {
                    return left.seq < right.seq;
                }
            }.lessThan);
            try app.materialized_response(delivery.original_id, delivery.result);
            if (delivery.events.items.len > 0) {
                if (comptime @hasDecl(App, "materialized_session_events")) {
                    const batch = try delivery.arena.allocator().alloc(Value, delivery.events.items.len);
                    for (delivery.events.items, batch) |event, *slot| slot.* = event.params;
                    try app.materialized_session_events(batch);
                } else {
                    for (delivery.events.items) |event| try app.materialized_session_event(event.params);
                }
            }
        }
    };
}

fn envelopeKind(method: []const u8, result: Value) ?DeliveryKind {
    if (result != .object) return null;
    if (std.mem.eql(u8, method, "_reirin/session/attach") and result.object.contains("snapshot_blob")) return .root_snapshot;
    if (std.mem.eql(u8, method, "_reirin/session/child_snapshot") and result.object.contains("snapshot_blob")) return .child_snapshot;
    if (std.mem.eql(u8, method, "_reirin/session/background_snapshot") and result.object.contains("snapshot_blob")) return .background_snapshot;
    if (std.mem.eql(u8, method, "_reirin/interaction/file_review") and result.object.contains("review_blob")) return .file_review;
    if (std.mem.eql(u8, method, "_reirin/session/block_detail")) {
        var iterator = result.object.iterator();
        while (iterator.next()) |entry| if (std.mem.endsWith(u8, entry.key_ptr.*, "_blob")) return .detail;
    }
    return null;
}

fn stringField(value: Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

fn unsignedField(value: Value, key: []const u8) ?u64 {
    if (value != .object) return null;
    return declaredSize(value.object.get(key) orelse return null) catch null;
}

// All allocations are retained by the destination arena, including partial
// clones on OOM. This avoids serializing/copying entire large event documents.
pub fn cloneInArena(alloc: Allocator, value: Value) Allocator.Error!Value {
    return switch (value) {
        .string => |text| .{ .string = try alloc.dupe(u8, text) },
        .number_string => |text| .{ .number_string = try alloc.dupe(u8, text) },
        .array => |array| blk: {
            var copy = std.json.Array.init(alloc);
            try copy.ensureTotalCapacity(array.items.len);
            for (array.items) |item| copy.appendAssumeCapacity(try cloneInArena(alloc, item));
            break :blk .{ .array = copy };
        },
        .object => |object| blk: {
            var copy: std.json.ObjectMap = .empty;
            try copy.ensureTotalCapacity(alloc, object.count());
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const key = try alloc.dupe(u8, entry.key_ptr.*);
                const item = try cloneInArena(alloc, entry.value_ptr.*);
                copy.putAssumeCapacity(key, item);
            }
            break :blk .{ .object = copy };
        },
        else => value,
    };
}

const TestSender = struct {
    const Request = struct {
        id: u64 = 0,
        offset: u64 = 0,
        length: u64 = 0,
        blob_id: [64]u8 = undefined,
        blob_id_len: usize = 0,
    };
    next_id: u64 = 100,
    calls: usize = 0,
    fail_at: ?usize = null,
    send_error: anyerror = error.TestSendFailed,
    forced_id: ?u64 = null,
    last: Request = .{},

    fn send(context: *anyopaque, blob_id: []const u8, offset: u64, length: u64) anyerror!u64 {
        const self: *TestSender = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (self.fail_at == self.calls) return self.send_error;
        if (blob_id.len > self.last.blob_id.len) return error.TestBlobIdTooLong;
        const id = self.forced_id orelse self.next_id;
        self.next_id += 1;
        self.last = .{ .id = id, .offset = offset, .length = length, .blob_id_len = blob_id.len };
        @memcpy(self.last.blob_id[0..blob_id.len], blob_id);
        return id;
    }
};

fn testBlob(size: u64) !std.json.Parsed(Value) {
    const text = try std.fmt.allocPrint(std.testing.allocator, "{{\"blob_id\":\"fetch-blob\",\"mime_type\":\"application/json\",\"size\":{d},\"name\":\"capture.json\"}}", .{size});
    defer std.testing.allocator.free(text);
    return std.json.parseFromSlice(Value, std.testing.allocator, text, .{ .allocate = .alloc_always });
}

fn testResponse(fetcher: *Fetcher, id: u64, encoded: []const u8, eof: bool) !Outcome {
    var object: std.json.ObjectMap = .empty;
    defer object.deinit(std.testing.allocator);
    try object.put(std.testing.allocator, "data_b64", .{ .string = encoded });
    try object.put(std.testing.allocator, "eof", .{ .bool = eof });
    return fetcher.handle_response(id, .{ .object = object });
}

test "blob fetch reconstructs fragmented UTF8 and binary bytes without borrowing source metadata" {
    const alloc = std.testing.allocator;
    var fetcher = Fetcher.init(alloc);
    defer fetcher.deinit();
    var sender: TestSender = .{};
    {
        const blob = try testBlob(7);
        defer blob.deinit();
        try fetcher.begin(blob.value, 55, &sender, TestSender.send);
        // A later chunk must use the cloned id, not this mutable input value.
        @memset(@constCast(blob.value.object.get("blob_id").?.string), 'x');
    }
    const first_id = sender.last.id;
    try std.testing.expect(fetcher.owns_request(first_id));
    try std.testing.expectEqual(@as(u64, 0), sender.last.offset);
    try std.testing.expectEqual(@as(u64, 7), sender.last.length);
    try std.testing.expectEqual(@as(usize, 1), sender.calls);
    try std.testing.expectEqual(Outcome.unhandled, try fetcher.handle_response(999, .null));
    // Split the U+1F642 scalar across base64 chunks; these are bytes, not
    // independently UTF8-valid strings. Include embedded NUL and trailing LF.
    try std.testing.expectEqual(Outcome.pending, try testResponse(&fetcher, first_id, "QfA=", false));
    try std.testing.expect(!fetcher.owns_request(first_id));
    try std.testing.expectEqualStrings("fetch-blob", sender.last.blob_id[0..sender.last.blob_id_len]);
    try std.testing.expectEqual(@as(u64, 2), sender.last.offset);
    try std.testing.expectEqual(@as(u64, 5), sender.last.length);
    try std.testing.expectEqual(Outcome.pending, try testResponse(&fetcher, sender.last.id, "n5k=", false));
    try std.testing.expectEqual(@as(u64, 4), sender.last.offset);
    const final_id = sender.last.id;
    const outcome = try testResponse(&fetcher, final_id, "ggAK", true);
    try std.testing.expect(outcome == .complete);
    defer alloc.free(outcome.complete.bytes);
    try std.testing.expectEqual(@as(u64, 55), outcome.complete.tag);
    try std.testing.expectEqualSlices(u8, "A\xf0\x9f\x99\x82\x00\n", outcome.complete.bytes);
    try std.testing.expect(!fetcher.owns_request(final_id));
    try std.testing.expectEqual(Outcome.unhandled, try testResponse(&fetcher, final_id, "", true));
    fetcher.cancel_all();
    // Cancellation must not wipe or free an allocation already transferred.
    try std.testing.expectEqualSlices(u8, "A\xf0\x9f\x99\x82\x00\n", outcome.complete.bytes);
}

test "blob fetch supports empty blobs and parallel independent request ownership" {
    const alloc = std.testing.allocator;
    var fetcher = Fetcher.init(alloc);
    defer fetcher.deinit();
    var sender: TestSender = .{};
    const empty_blob = try testBlob(0);
    defer empty_blob.deinit();
    const other_blob = try testBlob(3);
    defer other_blob.deinit();
    try fetcher.begin(empty_blob.value, 1, &sender, TestSender.send);
    const empty_id = sender.last.id;
    try std.testing.expectEqual(@as(u64, 0), sender.last.length);
    try fetcher.begin(other_blob.value, 2, &sender, TestSender.send);
    const other_id = sender.last.id;
    const empty = try testResponse(&fetcher, empty_id, "", true);
    defer alloc.free(empty.complete.bytes);
    try std.testing.expectEqual(@as(usize, 0), empty.complete.bytes.len);
    try std.testing.expectEqual(@as(u64, 1), empty.complete.tag);
    try std.testing.expect(fetcher.owns_request(other_id));
    const other = try testResponse(&fetcher, other_id, "YWJj", true);
    defer alloc.free(other.complete.bytes);
    try std.testing.expectEqualStrings("abc", other.complete.bytes);
    try std.testing.expectEqual(@as(u64, 2), other.complete.tag);
    try std.testing.expect(fetcher.fail_request(other_id) == null);
}

test "blob fetch validates response shape base64 exact size EOF and progress" {
    const cases = [_]struct { size: u64, response: []const u8, err: anyerror }{
        .{ .size = 3, .response = "null", .err = error.InvalidBlobResponse },
        .{ .size = 3, .response = "{}", .err = error.InvalidBlobResponse },
        .{ .size = 3, .response = "{\"data_b64\":4,\"eof\":true}", .err = error.InvalidBlobResponse },
        .{ .size = 3, .response = "{\"data_b64\":\"YWJj\",\"eof\":1}", .err = error.InvalidBlobResponse },
        .{ .size = 3, .response = "{\"data_b64\":\"YQ\",\"eof\":false}", .err = error.InvalidBlobBase64 },
        .{ .size = 3, .response = "{\"data_b64\":\"!!!!\",\"eof\":true}", .err = error.InvalidBlobBase64 },
        .{ .size = 2, .response = "{\"data_b64\":\"YWJj\",\"eof\":true}", .err = error.BlobSizeMismatch },
        .{ .size = 4, .response = "{\"data_b64\":\"YWJj\",\"eof\":true}", .err = error.BlobEarlyEof },
        .{ .size = 3, .response = "{\"data_b64\":\"YWJj\",\"eof\":false}", .err = error.BlobMissingEof },
        .{ .size = 3, .response = "{\"data_b64\":\"\",\"eof\":false}", .err = error.BlobNoProgress },
        .{ .size = 0, .response = "{\"data_b64\":\"YQ==\",\"eof\":true}", .err = error.BlobSizeMismatch },
    };
    for (cases) |case| {
        var fetcher = Fetcher.init(std.testing.allocator);
        defer fetcher.deinit();
        var sender: TestSender = .{};
        const blob = try testBlob(case.size);
        defer blob.deinit();
        const response = try std.json.parseFromSlice(Value, std.testing.allocator, case.response, .{});
        defer response.deinit();
        try fetcher.begin(blob.value, 9, &sender, TestSender.send);
        const id = sender.last.id;
        try std.testing.expectError(case.err, fetcher.handle_response(id, response.value));
        try std.testing.expect(!fetcher.owns_request(id));
        try std.testing.expectEqual(@as(usize, 1), sender.calls);
        try std.testing.expectEqual(Outcome.unhandled, try fetcher.handle_response(id, response.value));
    }
}

test "blob fetch rejects invalid metadata before sending" {
    const invalid = [_][]const u8{
        "null",                                               "{}",                                                                     "{\"blob_id\":\"\",\"mime_type\":\"text/plain\",\"size\":0}",
        "{\"blob_id\":\"b\",\"mime_type\":false,\"size\":0}", "{\"blob_id\":\"b\",\"mime_type\":\"text/plain\",\"size\":0,\"name\":3}",
    };
    var fetcher = Fetcher.init(std.testing.allocator);
    defer fetcher.deinit();
    var sender: TestSender = .{};
    for (invalid) |text| {
        const blob = try std.json.parseFromSlice(Value, std.testing.allocator, text, .{});
        defer blob.deinit();
        try std.testing.expectError(error.InvalidBlobReference, fetcher.begin(blob.value, 1, &sender, TestSender.send));
    }
    const blob = try testBlob(0);
    defer blob.deinit();
    const size = blob.value.object.getPtr("size").?;
    for ([_]Value{ .{ .integer = -1 }, .{ .float = 3.0 }, .{ .string = "3" }, .{ .number_string = "-1" }, .{ .number_string = "1.5" } }) |value| {
        size.* = value;
        try std.testing.expectError(error.InvalidBlobSize, fetcher.begin(blob.value, 1, &sender, TestSender.send));
    }
    size.* = .{ .number_string = "18446744073709551616" };
    try std.testing.expectError(error.BlobSizeOverflow, fetcher.begin(blob.value, 1, &sender, TestSender.send));
    try std.testing.expectEqual(@as(usize, 0), sender.calls);
}

test "blob fetch rejects correlation collisions without damaging another fetch" {
    const alloc = std.testing.allocator;
    var fetcher = Fetcher.init(alloc);
    defer fetcher.deinit();
    var sender: TestSender = .{};
    const blob = try testBlob(6);
    defer blob.deinit();
    try fetcher.begin(blob.value, 1, &sender, TestSender.send);
    const first_id = sender.last.id;
    sender.forced_id = first_id;
    try std.testing.expectError(error.BlobRequestCollision, fetcher.begin(blob.value, 2, &sender, TestSender.send));
    try std.testing.expect(fetcher.owns_request(first_id));
    sender.forced_id = null;
    try fetcher.begin(blob.value, 3, &sender, TestSender.send);
    const second_id = sender.last.id;
    sender.forced_id = second_id;
    try std.testing.expectError(error.BlobRequestCollision, testResponse(&fetcher, first_id, "YWJj", false));
    try std.testing.expect(!fetcher.owns_request(first_id));
    try std.testing.expect(fetcher.owns_request(second_id));
    sender.forced_id = null;
    const complete = try testResponse(&fetcher, second_id, "YWJjZGVm", true);
    defer alloc.free(complete.complete.bytes);
    try std.testing.expectEqual(@as(u64, 3), complete.complete.tag);
    try std.testing.expectEqualStrings("abcdef", complete.complete.bytes);
    try fetcher.begin(blob.value, 4, &sender, TestSender.send);
    const reused_id = sender.last.id;
    sender.forced_id = reused_id;
    try std.testing.expectError(error.BlobRequestCollision, testResponse(&fetcher, reused_id, "YWJj", false));
    try std.testing.expect(!fetcher.owns_request(reused_id));
}

const TestWipeAllocator = struct {
    child: Allocator,
    watch_size: usize = 19,
    wipe_len: usize = 3,
    watched: ?[*]u8 = null,
    observed: bool = false,
    zeroed: bool = false,

    fn allocator(self: *TestWipeAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = release,
        } };
    }

    fn allocate(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TestWipeAllocator = @ptrCast(@alignCast(context));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        if (len == self.watch_size) {
            self.watched = memory;
            @memset(memory[0..len], 0xa5);
        }
        return memory;
    }

    fn release(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TestWipeAllocator = @ptrCast(@alignCast(context));
        if (self.watched != null and self.watched.? == memory.ptr) {
            self.observed = true;
            self.zeroed = std.mem.allEqual(u8, memory[0..self.wipe_len], 0);
            self.watched = null;
        }
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "blob fetch wipes partial decoded bytes on invalid base64 send failure cancellation and deinit" {
    const End = enum { invalid_base64, send_failure, failed_request, cancel_all, deinit };
    for (std.enums.values(End)) |end| {
        var boundary: TestWipeAllocator = .{ .child = std.testing.allocator };
        var fetcher = Fetcher.init(boundary.allocator());
        var destroyed = false;
        defer if (!destroyed) fetcher.deinit();
        var sender: TestSender = .{};
        const blob = try testBlob(19);
        defer blob.deinit();
        try fetcher.begin(blob.value, 42, &sender, TestSender.send);
        try std.testing.expectEqual(Outcome.pending, try testResponse(&fetcher, sender.last.id, "c2Vj", false));
        const id = sender.last.id;
        switch (end) {
            .invalid_base64 => {
                boundary.wipe_len = 9;
                try std.testing.expectError(error.InvalidBlobBase64, testResponse(&fetcher, id, "cmV0!!!!", false));
            },
            .send_failure => {
                sender.fail_at = 3;
                boundary.wipe_len = 6;
                try std.testing.expectError(error.TestSendFailed, testResponse(&fetcher, id, "cmV0", false));
            },
            .failed_request => {
                try std.testing.expect(fetcher.fail_request(999) == null);
                try std.testing.expectEqual(@as(?u64, 42), fetcher.fail_request(id));
                try std.testing.expect(fetcher.fail_request(id) == null);
            },
            .cancel_all => {
                fetcher.cancel_all();
                fetcher.cancel_all();
            },
            .deinit => {
                fetcher.deinit();
                destroyed = true;
            },
        }
        try std.testing.expect(boundary.observed and boundary.zeroed);
        if (!destroyed) {
            try std.testing.expect(!fetcher.owns_request(id));
            try std.testing.expectEqual(Outcome.unhandled, try testResponse(&fetcher, id, "cmV0", false));
        }
    }
}

fn testAllocationFailures(alloc: Allocator) !void {
    var fetcher = Fetcher.init(alloc);
    defer fetcher.deinit();
    var sender: TestSender = .{};
    const blob = try testBlob(6);
    defer blob.deinit();
    for (0..12) |index| {
        const before = sender.calls;
        fetcher.begin(blob.value, @intCast(index), &sender, TestSender.send) catch |err| {
            // Reservation failures cannot enqueue an unowned request, and
            // earlier parallel fetches must survive failed map growth.
            try std.testing.expectEqual(before, sender.calls);
            for (0..index) |prior| try std.testing.expect(fetcher.owns_request(100 + @as(u64, @intCast(prior))));
            return err;
        };
    }
    try std.testing.expectEqual(Outcome.pending, try testResponse(&fetcher, 100, "YWJj", false));
    const complete = try testResponse(&fetcher, sender.last.id, "ZGVm", true);
    defer alloc.free(complete.complete.bytes);
    try std.testing.expectEqualStrings("abcdef", complete.complete.bytes);
    try std.testing.expectEqual(@as(?u64, 1), fetcher.fail_request(101));
    fetcher.cancel_all();
}

test "blob fetch releases every partial allocation on OOM before initial and parallel requests" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testAllocationFailures, .{});
    var fetcher = Fetcher.init(std.testing.allocator);
    defer fetcher.deinit();
    var sender: TestSender = .{ .fail_at = 1, .send_error = error.OutOfMemory };
    const blob = try testBlob(3);
    defer blob.deinit();
    try std.testing.expectError(error.OutOfMemory, fetcher.begin(blob.value, 1, &sender, TestSender.send));
    sender.fail_at = null;
    try fetcher.begin(blob.value, 2, &sender, TestSender.send);
    try std.testing.expectEqual(@as(?u64, 2), fetcher.fail_request(sender.last.id));
}

test "blob fetch keeps bounded frames for snapshots larger than fifty MiB without response allocations" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tracked = std.testing.FailingAllocator.init(alloc, .{});
    var fetcher = Fetcher.init(tracked.allocator());
    defer fetcher.deinit();
    var sender: TestSender = .{};
    const count = 201;
    const size = chunk_bytes * count;
    const blob = try testBlob(size);
    defer blob.deinit();
    const bytes = try alloc.alloc(u8, @intCast(chunk_bytes));
    defer alloc.free(bytes);
    @memset(bytes, 'x');
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, bytes);
    try fetcher.begin(blob.value, 77, &sender, TestSender.send);
    tracked.fail_index = tracked.alloc_index;
    for (0..count) |index| {
        try std.testing.expectEqual(chunk_bytes, sender.last.length);
        try std.testing.expectEqual(@as(u64, @intCast(index)) * chunk_bytes, sender.last.offset);
        const outcome = try testResponse(&fetcher, sender.last.id, encoded, index == count - 1);
        if (index == count - 1) {
            defer tracked.allocator().free(outcome.complete.bytes);
            try std.testing.expectEqual(@as(usize, @intCast(size)), outcome.complete.bytes.len);
            try std.testing.expectEqual(@as(u64, 77), outcome.complete.tag);
            try std.testing.expect(std.mem.allEqual(u8, outcome.complete.bytes, 'x'));
        } else try std.testing.expectEqual(Outcome.pending, outcome);
    }
    try std.testing.expectEqual(@as(usize, count), sender.calls);
}

test "blob fetch does not introduce a sixty four MiB blob cap" {
    var fetcher = Fetcher.init(std.testing.allocator);
    defer fetcher.deinit();
    var sender: TestSender = .{};
    const blob = try testBlob(65 * 1024 * 1024);
    defer blob.deinit();
    try fetcher.begin(blob.value, 9, &sender, TestSender.send);
    try std.testing.expectEqual(chunk_bytes, sender.last.length);
    try std.testing.expectEqual(@as(?u64, 9), fetcher.fail_request(sender.last.id));
}

test "blob fetch rejects chunks exceeding the requested bounded length" {
    const alloc = std.testing.allocator;
    var fetcher = Fetcher.init(alloc);
    defer fetcher.deinit();
    var sender: TestSender = .{};
    const blob = try testBlob(chunk_bytes + 2);
    defer blob.deinit();
    const bytes = try alloc.alloc(u8, @intCast(chunk_bytes + 1));
    defer alloc.free(bytes);
    @memset(bytes, 'a');
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, bytes);
    try fetcher.begin(blob.value, 1, &sender, TestSender.send);
    try std.testing.expectError(error.BlobChunkTooLarge, testResponse(&fetcher, sender.last.id, encoded, false));
    try std.testing.expect(!fetcher.owns_request(sender.last.id));
}

test "completed blob allocation survives Fetcher destruction until its caller wipes and frees it" {
    var boundary: TestWipeAllocator = .{ .child = std.testing.allocator, .wipe_len = 19 };
    const alloc = boundary.allocator();
    var fetcher = Fetcher.init(alloc);
    var destroyed = false;
    defer if (!destroyed) fetcher.deinit();
    var sender: TestSender = .{};
    const blob = try testBlob(19);
    defer blob.deinit();
    try fetcher.begin(blob.value, 1, &sender, TestSender.send);
    const complete = try testResponse(&fetcher, sender.last.id, "MDEyMzQ1Njc4OWFiY2RlZmdoaQ==", true);
    fetcher.deinit();
    destroyed = true;
    try std.testing.expect(!boundary.observed);
    try std.testing.expectEqualStrings("0123456789abcdefghi", complete.complete.bytes);
    wipeFreeBytes(alloc, complete.complete.bytes, complete.complete.bytes.len);
    try std.testing.expect(boundary.observed and boundary.zeroed);
}

const TestApp = struct {
    alloc: Allocator,
    blob_fetch: State = .{},
    sender: TestSender = .{},
    capture: std.heap.ArenaAllocator,
    response_count: usize = 0,
    response_id: ?u64 = null,
    response: ?Value = null,
    failure_count: usize = 0,
    failure_id: ?u64 = null,
    failure: ?anyerror = null,
    callbacks: [16]u64 = undefined,
    callback_count: usize = 0,
    last_event: ?Value = null,

    fn init(alloc: Allocator) TestApp {
        return .{ .alloc = alloc, .capture = .init(std.testing.allocator) };
    }

    fn deinit(self: *TestApp) void {
        self.blob_fetch.deinit(self.alloc);
        self.capture.deinit();
    }

    pub fn send(self: *TestApp, method: []const u8, params: anytype) !u64 {
        try std.testing.expectEqualStrings("_reirin/blob/get", method);
        return TestSender.send(&self.sender, params.blob_id, params.offset, params.length);
    }

    pub fn materialized_response(self: *TestApp, original_id: u64, result: Value) !void {
        self.response = try cloneInArena(self.capture.allocator(), result);
        self.response_id = original_id;
        self.response_count += 1;
        self.callbacks[self.callback_count] = 0;
        self.callback_count += 1;
    }

    pub fn materialization_failed(self: *TestApp, original_id: u64, err: anyerror) !void {
        self.failure_count += 1;
        self.failure_id = original_id;
        self.failure = err;
    }

    pub fn materialized_session_event(self: *TestApp, params: Value) !void {
        self.last_event = try cloneInArena(self.capture.allocator(), params);
        self.callbacks[self.callback_count] = unsignedField(params, "seq").?;
        self.callback_count += 1;
    }
};

fn testEnvelope(size: usize, seq: u64, child: bool) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, "{{\"{s}\":\"{s}\",\"snapshot_seq\":{d},\"snapshot_blob\":{{\"blob_id\":\"snapshot\",\"mime_type\":\"application/json\",\"size\":{d}}},\"crew\":{{\"label\":\"preserved\"}}}}", .{ if (child) "child_session_id" else "session_id", if (child) "child" else "root", seq, size });
}

fn testBeginEnvelope(app: *TestApp, id: u64, method: []const u8, text: []const u8) !bool {
    const result = try std.json.parseFromSlice(Value, std.testing.allocator, text, .{ .allocate = .alloc_always });
    defer result.deinit();
    return Runtime(TestApp).on_response(app, id, method, result.value);
}

fn testRuntimeBytes(app: *TestApp, id: u64, bytes: []const u8, eof: bool) !bool {
    const encoded = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    defer std.testing.allocator.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, bytes);
    var object: std.json.ObjectMap = .empty;
    defer object.deinit(std.testing.allocator);
    try object.put(std.testing.allocator, "data_b64", .{ .string = encoded });
    try object.put(std.testing.allocator, "eof", .{ .bool = eof });
    return Runtime(TestApp).on_response(app, id, "_reirin/blob/get", .{ .object = object });
}

fn testBufferedEvent(app: *TestApp, text: []const u8) !bool {
    const event = try std.json.parseFromSlice(Value, std.testing.allocator, text, .{ .allocate = .alloc_always });
    defer event.deinit();
    return Runtime(TestApp).buffer_session_event(app, event.value);
}

test "runtime materializes root snapshot then replays owned matching events in sequence order" {
    const alloc = std.testing.allocator;
    var app = TestApp.init(alloc);
    defer app.deinit();
    const snapshot = "{\"seq\":5,\"session\":{\"session_id\":\"root\"},\"blocks\":[]}";
    const envelope = try testEnvelope(snapshot.len, 5, false);
    defer alloc.free(envelope);
    try std.testing.expect(try testBeginEnvelope(&app, 40, "_reirin/session/attach", envelope));
    try std.testing.expectEqual(@as(usize, 0), app.response_count);
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, snapshot[0..7], false));
    try std.testing.expectEqual(@as(u64, 7), app.sender.last.offset);
    try std.testing.expectEqual(@as(usize, 0), app.response_count);
    try std.testing.expect(try testBufferedEvent(&app, "{\"session_id\":\"root\",\"seq\":7,\"type\":\"notice\",\"text\":\"owned-seven\"}"));
    try std.testing.expect(try testBufferedEvent(&app, "{\"session_id\":\"root\",\"seq\":4,\"type\":\"notice\"}"));
    try std.testing.expect(try testBufferedEvent(&app, "{\"session_id\":\"root\",\"seq\":6,\"type\":\"notice\",\"text\":\"owned-six\"}"));
    try std.testing.expect(!try testBufferedEvent(&app, "{\"session_id\":\"elsewhere\",\"seq\":6}"));
    try std.testing.expectEqual(@as(usize, 0), app.callback_count);
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, snapshot[7..], true));
    try std.testing.expectEqual(@as(?u64, 40), app.response_id);
    try std.testing.expectEqual(@as(usize, 1), app.response_count);
    try std.testing.expectEqualSlices(u64, &.{ 0, 6, 7 }, app.callbacks[0..app.callback_count]);
    const result = app.response.?;
    try std.testing.expectEqualStrings("root", stringField(result, "session_id").?);
    try std.testing.expectEqual(@as(?u64, 5), unsignedField(result.object.get("snapshot").?, "seq"));
    try std.testing.expectEqualStrings("preserved", stringField(result.object.get("crew").?, "label").?);
    try std.testing.expect(!result.object.contains("snapshot_blob") and !result.object.contains("snapshot_seq"));
    try std.testing.expectEqualStrings("owned-seven", stringField(app.last_event.?, "text").?);
    try std.testing.expect(!try testBufferedEvent(&app, "{\"session_id\":\"root\",\"seq\":8}"));
}

test "runtime child snapshot is one shot and inline forms pass through untouched" {
    const alloc = std.testing.allocator;
    var app = TestApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(!try testBeginEnvelope(&app, 1, "_reirin/session/attach", "{\"session_id\":\"root\",\"snapshot\":{\"seq\":1}}"));
    try std.testing.expect(!try testBeginEnvelope(&app, 2, "_reirin/session/child_snapshot", "{\"seq\":1}"));
    try std.testing.expect(!try testBeginEnvelope(&app, 3, "_reirin/session/block_detail", "{\"output\":\"inline\"}"));
    try std.testing.expectEqual(@as(usize, 0), app.sender.calls);
    const snapshot = "{\"seq\":9,\"session\":{\"session_id\":\"child\"},\"blocks\":[]}";
    const envelope = try testEnvelope(snapshot.len, 9, true);
    defer alloc.free(envelope);
    try std.testing.expect(try testBeginEnvelope(&app, 41, "_reirin/session/child_snapshot", envelope));
    try std.testing.expect(!try testBufferedEvent(&app, "{\"session_id\":\"child\",\"seq\":10}"));
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, snapshot, true));
    try std.testing.expectEqual(@as(?u64, 41), app.response_id);
    try std.testing.expectEqual(@as(?u64, 9), unsignedField(app.response.?, "seq"));
    try std.testing.expect(!app.response.?.object.contains("snapshot"));
    try std.testing.expectEqual(@as(usize, 1), app.callback_count);
}

test "runtime materializes every detail blob as exact raw UTF8 before one callback" {
    const alloc = std.testing.allocator;
    var app = TestApp.init(alloc);
    defer app.deinit();
    const output = "line \"quoted\"\n\xf0\x9f\x99\x82";
    const raw_result = "{not JSON}\n\\\x00";
    const envelope = try std.fmt.allocPrint(alloc, "{{\"output_blob\":{{\"blob_id\":\"output\",\"mime_type\":\"text/plain\",\"size\":{d}}},\"raw_input\":\"retained\",\"raw_result_blob\":{{\"blob_id\":\"result\",\"mime_type\":\"text/plain\",\"size\":{d}}}}}", .{ output.len, raw_result.len });
    defer alloc.free(envelope);
    try std.testing.expect(try testBeginEnvelope(&app, 42, "_reirin/session/block_detail", envelope));
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, output[0 .. output.len - 2], false));
    try std.testing.expectEqual(@as(usize, 0), app.response_count);
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, output[output.len - 2 ..], true));
    try std.testing.expectEqual(@as(usize, 0), app.response_count);
    try std.testing.expectEqualStrings("result", app.sender.last.blob_id[0..app.sender.last.blob_id_len]);
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, raw_result, true));
    try std.testing.expectEqual(@as(usize, 1), app.response_count);
    const result = app.response.?;
    try std.testing.expectEqualStrings(output, stringField(result, "output").?);
    try std.testing.expectEqualStrings(raw_result, stringField(result, "raw_result").?);
    try std.testing.expectEqualStrings("retained", stringField(result, "raw_input").?);
    try std.testing.expect(!result.object.contains("output_blob") and !result.object.contains("raw_result_blob"));
}

test "runtime rejects snapshot sequence mismatch without publishing snapshot or buffered events" {
    const alloc = std.testing.allocator;
    var app = TestApp.init(alloc);
    defer app.deinit();
    const snapshot = "{\"seq\":6}";
    const envelope = try testEnvelope(snapshot.len, 5, false);
    defer alloc.free(envelope);
    try std.testing.expect(try testBeginEnvelope(&app, 43, "_reirin/session/attach", envelope));
    try std.testing.expect(try testBufferedEvent(&app, "{\"session_id\":\"root\",\"seq\":6}"));
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, snapshot, true));
    try std.testing.expectEqual(@as(usize, 0), app.callback_count);
    try std.testing.expectEqual(@as(usize, 1), app.failure_count);
    try std.testing.expectEqual(@as(?u64, 43), app.failure_id);
    try std.testing.expectEqual(error.SnapshotSequenceMismatch, app.failure.?);
    try std.testing.expect(!try testBufferedEvent(&app, "{\"session_id\":\"root\",\"seq\":7}"));
}

test "runtime abandons a snapshot whose buffered events exceed the replay budget" {
    const alloc = std.testing.allocator;
    var app = TestApp.init(alloc);
    defer app.deinit();
    const envelope = try testEnvelope(20, 5, false);
    defer alloc.free(envelope);
    try std.testing.expect(try testBeginEnvelope(&app, 44, "_reirin/session/attach", envelope));
    const event = try std.json.parseFromSlice(Value, alloc, "{\"session_id\":\"root\",\"seq\":6,\"type\":\"notice\"}", .{});
    defer event.deinit();
    for (0..max_buffered_events) |_| try std.testing.expect(try Runtime(TestApp).buffer_session_event(&app, event.value));
    try std.testing.expectEqual(@as(usize, 0), app.failure_count);
    // One event past the bound fails the delivery so its owner reattaches.
    try std.testing.expect(try Runtime(TestApp).buffer_session_event(&app, event.value));
    try std.testing.expectEqual(@as(usize, 1), app.failure_count);
    try std.testing.expectEqual(@as(?u64, 44), app.failure_id);
    try std.testing.expectEqual(error.SnapshotEventBufferFull, app.failure.?);
    try std.testing.expectEqual(@as(u32, 0), app.blob_fetch.deliveries.count());
    try std.testing.expectEqual(@as(u32, 0), app.blob_fetch.chunks.count());
    try std.testing.expectEqual(@as(usize, 0), app.callback_count);
    try std.testing.expect(!try testBufferedEvent(&app, "{\"session_id\":\"root\",\"seq\":7}"));
}

test "event budget charges cloned bytes and stays exhausted" {
    var budget: EventBudget = .{};
    const big = try std.testing.allocator.alloc(u8, max_buffered_bytes / 2);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    try std.testing.expect(budget.admit(.{ .string = big }));
    try std.testing.expect(!budget.admit(.{ .string = big }));
    try std.testing.expect(!budget.admit(.null));
    try std.testing.expectEqual(@as(usize, 1), budget.events);
}

test "runtime routes failed chunks and original cancellation to the owning original request" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |original_failed| {
        var app = TestApp.init(alloc);
        defer app.deinit();
        const envelope = try testEnvelope(20, 5, false);
        defer alloc.free(envelope);
        try std.testing.expect(try testBeginEnvelope(&app, 44, "_reirin/session/attach", envelope));
        try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, "{", false));
        const chunk_id = app.sender.last.id;
        try std.testing.expect(!try Runtime(TestApp).request_failed(&app, 999, error.TestDisconnected));
        try std.testing.expect(try Runtime(TestApp).request_failed(&app, if (original_failed) 44 else chunk_id, error.TestDisconnected));
        try std.testing.expectEqual(@as(?u64, 44), app.failure_id);
        try std.testing.expectEqual(error.TestDisconnected, app.failure.?);
        try std.testing.expectEqual(@as(usize, 0), app.response_count);
        try std.testing.expect(!try testRuntimeBytes(&app, chunk_id, "remaining", true));
        try std.testing.expect(!try Runtime(TestApp).request_failed(&app, chunk_id, error.TestDisconnected));
    }
}

test "runtime rejects malformed envelopes invalid UTF8 and invalid snapshot JSON" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { method: []const u8, envelope: []const u8, bytes: ?[]const u8, err: ?anyerror }{
        .{ .method = "_reirin/session/attach", .envelope = "{\"session_id\":\"root\",\"snapshot_blob\":{}}", .bytes = null, .err = error.InvalidBlobEnvelope },
        .{ .method = "_reirin/session/attach", .envelope = "{\"session_id\":\"root\",\"snapshot_seq\":1,\"snapshot_blob\":{\"mime_type\":\"text/plain\"}}", .bytes = null, .err = error.InvalidBlobEnvelope },
        .{ .method = "_reirin/session/block_detail", .envelope = "{\"output\":\"conflict\",\"output_blob\":{}}", .bytes = null, .err = error.InvalidBlobEnvelope },
        .{ .method = "_reirin/session/block_detail", .envelope = "{\"output_blob\":{\"blob_id\":\"invalid\",\"mime_type\":\"text/plain\",\"size\":1}}", .bytes = "\xff", .err = error.InvalidBlobUtf8 },
        .{ .method = "_reirin/session/attach", .envelope = "{\"session_id\":\"root\",\"snapshot_seq\":1,\"snapshot_blob\":{\"blob_id\":\"invalid\",\"mime_type\":\"application/json\",\"size\":2}}", .bytes = "[]", .err = error.InvalidSnapshotSequence },
        .{ .method = "_reirin/session/attach", .envelope = "{\"session_id\":\"root\",\"snapshot_seq\":1,\"snapshot_blob\":{\"blob_id\":\"invalid\",\"mime_type\":\"application/json\",\"size\":1}}", .bytes = "{", .err = null },
    };
    for (cases) |case| {
        var app = TestApp.init(alloc);
        defer app.deinit();
        try std.testing.expect(try testBeginEnvelope(&app, 45, case.method, case.envelope));
        if (case.bytes) |bytes| try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, bytes, true));
        try std.testing.expectEqual(@as(usize, 1), app.failure_count);
        try std.testing.expectEqual(@as(?u64, 45), app.failure_id);
        if (case.err) |err| try std.testing.expectEqual(err, app.failure.?);
        try std.testing.expectEqual(@as(usize, 0), app.callback_count);
    }
}

fn testRuntimeAllocationFailures(alloc: Allocator) !void {
    var app = TestApp.init(alloc);
    defer app.deinit();
    const snapshot = "{\"seq\":5,\"session\":{\"session_id\":\"root\"},\"blocks\":[]}";
    const envelope = try testEnvelope(snapshot.len, 5, false);
    defer std.testing.allocator.free(envelope);
    _ = try testBeginEnvelope(&app, 46, "_reirin/session/attach", envelope);
    if (app.failure) |err| return err;
    _ = try testBufferedEvent(&app, "{\"session_id\":\"root\",\"seq\":6,\"type\":\"notice\"}");
    if (app.failure) |err| return err;
    _ = try testRuntimeBytes(&app, app.sender.last.id, snapshot[0..3], false);
    if (app.failure) |err| return err;
    _ = try testRuntimeBytes(&app, app.sender.last.id, snapshot[3..], true);
    if (app.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 1), app.response_count);
    try std.testing.expectEqualSlices(u64, &.{ 0, 6 }, app.callbacks[0..app.callback_count]);
}

test "runtime releases envelopes buffers decoded bytes and event clones at every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testRuntimeAllocationFailures, .{});
}

test "runtime keeps parallel delivery ownership isolated when one request fails" {
    const alloc = std.testing.allocator;
    var app = TestApp.init(alloc);
    defer app.deinit();
    const envelope = "{\"output_blob\":{\"blob_id\":\"output\",\"mime_type\":\"text/plain\",\"size\":3}}";
    try std.testing.expect(try testBeginEnvelope(&app, 70, "_reirin/session/block_detail", envelope));
    const first_id = app.sender.last.id;
    try std.testing.expect(try testBeginEnvelope(&app, 71, "_reirin/session/block_detail", envelope));
    const second_id = app.sender.last.id;
    try std.testing.expect(try Runtime(TestApp).request_failed(&app, first_id, error.TestDisconnected));
    try std.testing.expectEqual(@as(?u64, 70), app.failure_id);
    try std.testing.expect(try testRuntimeBytes(&app, second_id, "abc", true));
    try std.testing.expectEqual(@as(?u64, 71), app.response_id);
    try std.testing.expectEqualStrings("abc", stringField(app.response.?, "output").?);
    try std.testing.expectEqual(@as(usize, 1), app.response_count);
    try std.testing.expectEqual(@as(usize, 1), app.failure_count);
}

test "runtime state teardown wipes an unfinished fetch and is safe before first use" {
    var boundary: TestWipeAllocator = .{ .child = std.testing.allocator };
    var app = TestApp.init(boundary.allocator());
    defer app.deinit();
    app.blob_fetch.deinit(app.alloc);
    const envelope = "{\"output_blob\":{\"blob_id\":\"output\",\"mime_type\":\"text/plain\",\"size\":19}}";
    try std.testing.expect(try testBeginEnvelope(&app, 72, "_reirin/session/block_detail", envelope));
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, "sec", false));
    const id = app.sender.last.id;
    app.blob_fetch.deinit(app.alloc);
    try std.testing.expect(boundary.observed and boundary.zeroed);
    try std.testing.expect(!try testRuntimeBytes(&app, id, "late", true));
    try std.testing.expectEqual(@as(usize, 0), app.callback_count);
}

fn wipeFreeBytes(alloc: Allocator, bytes: []u8, wipe_len: usize) void {
    if (bytes.len == 0) return;
    std.crypto.secureZero(u8, @volatileCast(bytes[0..wipe_len]));
    // Allocator.free poisons the slice in safety builds before calling free.
    // Release directly so the allocator boundary observes the actual wipe.
    alloc.rawFree(bytes, .of(u8), @returnAddress());
}

test "runtime materializes complete file review JSON before delivering surface result" {
    const alloc = std.testing.allocator;
    var app = TestApp.init(alloc);
    defer app.deinit();
    const review = "{\"lines\":[{\"kind\":\"add\",\"text\":\"exact review\"}],\"additions\":1,\"deletions\":0}";
    const envelope = try std.fmt.allocPrint(alloc, "{{\"review_blob\":{{\"blob_id\":\"review\",\"mime_type\":\"application/json\",\"size\":{d}}}}}", .{review.len});
    defer alloc.free(envelope);
    try std.testing.expect(try testBeginEnvelope(&app, 70, "_reirin/interaction/file_review", envelope));
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, review[0..12], false));
    try std.testing.expectEqual(@as(usize, 0), app.response_count);
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, review[12..], true));
    try std.testing.expectEqual(@as(?u64, 70), app.response_id);
    try std.testing.expectEqual(@as(usize, 1), app.response_count);
    try std.testing.expectEqual(@as(?u64, 1), unsignedField(app.response.?, "additions"));
    const line = app.response.?.object.get("lines").?.array.items[0];
    try std.testing.expectEqualStrings("exact review", stringField(line, "text").?);
    try std.testing.expect(!app.response.?.object.contains("review_blob"));
}

test "runtime rejects nonobject file review JSON without delivering a partial result" {
    var app = TestApp.init(std.testing.allocator);
    defer app.deinit();
    try std.testing.expect(try testBeginEnvelope(&app, 71, "_reirin/interaction/file_review", "{\"review_blob\":{\"blob_id\":\"review\",\"mime_type\":\"application/json\",\"size\":2}}"));
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, "[]", true));
    try std.testing.expectEqual(@as(usize, 0), app.response_count);
    try std.testing.expectEqual(@as(?u64, 71), app.failure_id);
    try std.testing.expectEqual(error.InvalidBlobEnvelope, app.failure.?);
}

test "runtime materializes complete background snapshot without consuming root session events" {
    const alloc = std.testing.allocator;
    var app = TestApp.init(alloc);
    defer app.deinit();
    const snapshot = "{\"turn_id\":\"background-1\",\"seq\":5,\"blocks\":[]}";
    const envelope = try std.fmt.allocPrint(alloc, "{{\"turn_id\":\"background-1\",\"snapshot_seq\":5,\"snapshot_blob\":{{\"blob_id\":\"background\",\"mime_type\":\"application/json\",\"size\":{d}}}}}", .{snapshot.len});
    defer alloc.free(envelope);
    try std.testing.expect(try testBeginEnvelope(&app, 80, "_reirin/session/background_snapshot", envelope));
    try std.testing.expect(!try testBufferedEvent(&app, "{\"session_id\":\"root\",\"seq\":6,\"background\":true,\"type\":\"block_added\"}"));
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, snapshot[0..12], false));
    try std.testing.expectEqual(@as(usize, 0), app.response_count);
    try std.testing.expect(try testRuntimeBytes(&app, app.sender.last.id, snapshot[12..], true));
    try std.testing.expectEqual(@as(?u64, 80), app.response_id);
    try std.testing.expectEqualStrings("background-1", stringField(app.response.?, "turn_id").?);
    try std.testing.expectEqual(@as(?u64, 5), unsignedField(app.response.?, "seq"));
    try std.testing.expect(app.response.?.object.get("blocks").? == .array);
    try std.testing.expect(!app.response.?.object.contains("snapshot_blob"));
}

test "state cancel_root drops stale root snapshot delivery and buffered events without harming details" {
    const alloc = std.testing.allocator;
    var app = TestApp.init(alloc);
    defer app.deinit();
    const snapshot = "{\"seq\":5,\"session\":{\"session_id\":\"root\"},\"blocks\":[]}";
    const root_envelope = try testEnvelope(snapshot.len, 5, false);
    defer alloc.free(root_envelope);
    try std.testing.expect(try testBeginEnvelope(&app, 90, "_reirin/session/attach", root_envelope));
    const root_chunk_id = app.sender.last.id;
    try std.testing.expect(try testBufferedEvent(&app, "{\"session_id\":\"root\",\"seq\":6,\"type\":\"notice\",\"text\":\"stale\"}"));

    const detail_envelope = "{\"output_blob\":{\"blob_id\":\"output\",\"mime_type\":\"text/plain\",\"size\":3}}";
    try std.testing.expect(try testBeginEnvelope(&app, 91, "_reirin/session/block_detail", detail_envelope));
    const detail_chunk_id = app.sender.last.id;

    app.blob_fetch.cancel_root(alloc);
    try std.testing.expect(!try testBufferedEvent(&app, "{\"session_id\":\"root\",\"seq\":7,\"type\":\"notice\"}"));
    try std.testing.expect(!try testRuntimeBytes(&app, root_chunk_id, snapshot, true));
    try std.testing.expectEqual(@as(usize, 0), app.response_count);
    try std.testing.expectEqual(@as(usize, 0), app.callback_count);

    try std.testing.expect(try testRuntimeBytes(&app, detail_chunk_id, "abc", true));
    try std.testing.expectEqual(@as(usize, 1), app.response_count);
    try std.testing.expectEqual(@as(?u64, 91), app.response_id);
    try std.testing.expectEqualStrings("abc", stringField(app.response.?, "output").?);
}
