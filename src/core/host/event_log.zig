const std = @import("std");
const builtin = @import("builtin");

pub const max_entries = 4096;
pub const max_bytes = 16 * 1024 * 1024;
const initial_capacity = 16;

pub const Entry = struct {
    seq: u64,
    event: std.json.Value,
};

pub const RawEntry = struct {
    seq: u64,
    json: []const u8,
};

pub const Replay = union(enum) {
    events: []const Entry,
    snapshot: void,
};

const Slot = struct {
    seq: u64,
    /// Single allocation: compact UTF-8 JSON bytes followed by optional
    /// unescaped `block_id` bytes when `is_delta` is true.
    buf: []u8,
    json_len: usize,
    is_delta: bool,

    fn json(self: Slot) []const u8 {
        return self.buf[0..self.json_len];
    }

    fn isBlockDelta(self: Slot, block_id: []const u8) bool {
        return self.is_delta and std.mem.eql(u8, self.buf[self.json_len..], block_id);
    }
};

pub const RawReplayIterator = struct {
    slots: []const Slot = &.{},
    index: usize = 0,
    remaining: usize = 0,

    pub fn len(self: *const RawReplayIterator) usize {
        return self.remaining;
    }

    pub fn next(self: *RawReplayIterator) ?RawEntry {
        if (self.remaining == 0) return null;
        const slot = self.slots[self.index];
        self.index = (self.index + 1) % self.slots.len;
        self.remaining -= 1;
        return .{ .seq = slot.seq, .json = slot.json() };
    }
};

pub const RawReplay = union(enum) {
    events: RawReplayIterator,
    snapshot: void,
};

/// Session-local semantic events, independent of connection locale and framing.
/// Production stores compact UTF-8 JSON bytes in a dynamically growing ring
/// without per-entry AST arenas; test builds additionally project a mirrored
/// Entry view for unit-test assertions that inspect parsed values directly.
pub const EventLog = EventLogImpl(builtin.is_test);

/// Production byte-only log type, exposed so tests can verify exact compact
/// memory usage and replay behavior without test-only AST projections.
pub const CompactEventLog = EventLogImpl(false);

fn EventLogImpl(comptime test_ast_view: bool) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        last_seq: u64 = 0,
        serialized_bytes: usize = 0,
        snapshot_watermark: u64 = 0,
        start: usize = 0,
        len: usize = 0,
        slots: []Slot = &.{},
        // Test-only mirrored AST view for existing host unit tests.
        entries: if (test_ast_view) []Entry else void = if (test_ast_view) &.{} else {},
        test_arenas: if (test_ast_view) []?*std.heap.ArenaAllocator else void = if (test_ast_view) &.{} else {},

        /// Preparation owns the payload and reserves ring storage, but changes no
        /// sequence or replay state. Serialize the log until commit or cancellation.
        pub const PreparedAppend = struct {
            allocator: std.mem.Allocator,
            buf: []u8 = &.{},
            json_len: usize = 0,
            is_delta: bool = false,
            oversized: bool = false,
            finalized_block_id: ?[]u8 = null,
            test_arena: if (test_ast_view) ?*std.heap.ArenaAllocator else void = if (test_ast_view) null else {},
            test_payload: if (test_ast_view) std.json.Value else void = if (test_ast_view) .null else {},
            bytes: usize = 0,
            next_seq: u64 = 0,

            pub fn json(self: *const PreparedAppend) []const u8 {
                return self.buf[0..self.json_len];
            }

            pub fn deinit(self: *PreparedAppend) void {
                if (self.buf.len != 0) {
                    self.allocator.free(self.buf);
                    self.buf = &.{};
                    self.json_len = 0;
                }
                if (self.finalized_block_id) |id| {
                    self.allocator.free(id);
                    self.finalized_block_id = null;
                }
                if (comptime test_ast_view) {
                    if (self.test_arena) |arena| {
                        arena.deinit();
                        self.allocator.destroy(arena);
                        self.test_arena = null;
                    }
                }
            }
        };

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.clear();
            self.* = .{ .allocator = self.allocator };
        }

        /// Releases all buffered events and ring storage while preserving
        /// `last_seq` and advancing `snapshot_watermark = last_seq`, so parked
        /// sessions retain zero ring memory and older reconnects take a snapshot.
        pub fn clear(self: *Self) void {
            self.evictPrefix(self.len);
            if (self.slots.len != 0) {
                self.allocator.free(self.slots);
                self.slots = &.{};
            }
            if (comptime test_ast_view) {
                if (self.entries.len != 0) {
                    self.allocator.free(self.entries);
                    self.entries = &.{};
                }
                if (self.test_arenas.len != 0) {
                    self.allocator.free(self.test_arenas);
                    self.test_arenas = &.{};
                }
            }
            self.start = 0;
            self.len = 0;
            self.serialized_bytes = 0;
            self.snapshot_watermark = self.last_seq;
        }

        /// Payloads are objects with a string `type`, without transport fields
        /// `session_id` or `seq`. Failed appends do not advance the sequence.
        /// A single payload over the byte limit is live-only: it advances the
        /// watermark and requires older reconnects to take a fresh snapshot.
        pub fn append(self: *Self, payload: std.json.Value) !u64 {
            const bytes = try self.payloadBytes(payload, 1);
            if (bytes > max_bytes) return self.recordOversized();
            var prepared = try self.prepareSized(payload, bytes, 1);
            defer prepared.deinit();
            return self.commitPrepared(&prepared);
        }

        pub fn prepareAppend(self: *Self, payload: std.json.Value) !PreparedAppend {
            return self.prepareAppendAt(payload, 1);
        }

        /// Reserves capacity for a batch of queued prepared appends whose commits
        /// will land at `last_seq + sequence_offset`.
        pub fn prepareAppendAt(self: *Self, payload: std.json.Value, sequence_offset: u64) !PreparedAppend {
            const bytes = try self.payloadBytes(payload, sequence_offset);
            return self.prepareSized(payload, bytes, sequence_offset);
        }

        fn prepareSized(self: *Self, payload: std.json.Value, bytes: u64, sequence_offset: u64) !PreparedAppend {
            const next_seq = try std.math.add(u64, self.last_seq, sequence_offset);
            if (bytes > max_bytes) {
                return .{
                    .allocator = self.allocator,
                    .oversized = true,
                    .bytes = @intCast(@min(bytes, std.math.maxInt(usize))),
                    .next_seq = next_seq,
                };
            }
            const reserve_extra: usize = @intCast(@min(sequence_offset, max_entries));
            try self.ensureCapacityFor(self.len +| reserve_extra);

            const delta_block_id = deltaBlockId(payload);
            const delta_len: usize = if (delta_block_id) |id| id.len else 0;
            var out: std.Io.Writer.Allocating = .init(self.allocator);
            defer out.deinit();
            try out.ensureTotalCapacity(@as(usize, @intCast(bytes)) + delta_len);
            var json: std.json.Stringify = .{ .writer = &out.writer };
            try writeCompactValue(&json, payload);
            const json_len = out.written().len;
            if (json_len > max_bytes) {
                return .{
                    .allocator = self.allocator,
                    .oversized = true,
                    .bytes = json_len,
                    .next_seq = next_seq,
                };
            }
            if (delta_block_id) |id| try out.writer.writeAll(id);
            const buf = try out.toOwnedSlice();
            errdefer self.allocator.free(buf);

            const finalized_id = if (finalizedBlock(payload)) |id| try self.allocator.dupe(u8, id) else null;
            errdefer if (finalized_id) |id| self.allocator.free(id);

            if (comptime test_ast_view) {
                const arena = try self.allocator.create(std.heap.ArenaAllocator);
                errdefer self.allocator.destroy(arena);
                arena.* = .init(self.allocator);
                errdefer arena.deinit();
                const owned_payload = try copyValue(arena.allocator(), payload);
                return .{
                    .allocator = self.allocator,
                    .buf = buf,
                    .json_len = json_len,
                    .is_delta = delta_block_id != null,
                    .finalized_block_id = finalized_id,
                    .test_arena = arena,
                    .test_payload = owned_payload,
                    .bytes = json_len,
                    .next_seq = next_seq,
                };
            } else {
                return .{
                    .allocator = self.allocator,
                    .buf = buf,
                    .json_len = json_len,
                    .is_delta = delta_block_id != null,
                    .finalized_block_id = finalized_id,
                    .bytes = json_len,
                    .next_seq = next_seq,
                };
            }
        }

        /// No allocation or fallible work may follow an authoritative queue commit.
        /// The caller must not mutate this log between prepareAppend and this call.
        pub fn commitPrepared(self: *Self, prepared: *PreparedAppend) u64 {
            std.debug.assert(prepared.next_seq == self.last_seq + 1);
            if (prepared.oversized or prepared.bytes > max_bytes) {
                prepared.deinit();
                return self.recordOversized();
            }
            const buf = prepared.buf;
            const json_len = prepared.json_len;
            const is_delta = prepared.is_delta;
            const finalized_id = prepared.finalized_block_id;
            prepared.buf = &.{};
            prepared.json_len = 0;
            prepared.finalized_block_id = null;
            defer if (finalized_id) |id| self.allocator.free(id);

            if (comptime test_ast_view) {
                const arena = prepared.test_arena.?;
                const payload = prepared.test_payload;
                prepared.test_arena = null;
                prepared.test_payload = .null;
                return self.commit(buf, json_len, is_delta, finalized_id, payload, arena);
            } else {
                return self.commit(buf, json_len, is_delta, finalized_id, {}, {});
            }
        }

        fn commit(
            self: *Self,
            buf: []u8,
            json_len: usize,
            is_delta: bool,
            finalized_block_id: ?[]const u8,
            test_payload: if (test_ast_view) std.json.Value else void,
            test_arena: if (test_ast_view) *std.heap.ArenaAllocator else void,
        ) u64 {
            const seq = self.last_seq + 1;

            // Only drop obsolete deltas at the ring head so unrelated earlier
            // events survive finalization without creating replay gaps.
            if (finalized_block_id) |block_id| {
                while (self.len > 0 and self.slots[self.start].isBlockDelta(block_id))
                    self.evictPrefix(1);
            }
            while (self.len == max_entries or json_len > max_bytes - self.serialized_bytes)
                self.evictPrefix(1);

            const cap = self.slots.len;
            std.debug.assert(self.len < cap);
            const slot_idx = (self.start + self.len) % cap;
            self.slots[slot_idx] = .{
                .seq = seq,
                .buf = buf,
                .json_len = json_len,
                .is_delta = is_delta,
            };
            if (comptime test_ast_view) {
                const entry: Entry = .{ .seq = seq, .event = test_payload };
                self.entries[slot_idx] = entry;
                self.entries[slot_idx + cap] = entry;
                self.test_arenas[slot_idx] = test_arena;
            }
            self.len += 1;
            self.serialized_bytes += json_len;
            self.last_seq = seq;
            return seq;
        }

        pub fn appendJson(self: *Self, payload_json: []const u8) !u64 {
            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload_json, .{ .allocate = .alloc_always });
            defer parsed.deinit();
            return self.append(parsed.value);
        }

        /// Zero-allocation replay over stored compact JSON bytes.
        /// `since_seq` is exclusive. Future, evicted, or coalesced cursors require
        /// a snapshot; an up-to-date cursor returns an empty iterator.
        pub fn replayRaw(self: *const Self, since_seq: u64) RawReplay {
            if (since_seq < self.snapshot_watermark or since_seq > self.last_seq)
                return .snapshot;
            if (self.len == 0) return .{ .events = .{} };
            const offset: usize = @intCast(since_seq - self.snapshot_watermark);
            const remaining = self.len - offset;
            if (remaining == 0) return .{ .events = .{} };
            return .{ .events = .{
                .slots = self.slots,
                .index = (self.start + offset) % self.slots.len,
                .remaining = remaining,
            } };
        }

        /// Test-only AST replay view. Production code uses `replayRaw`.
        pub fn replay(self: *const Self, since_seq: u64) Replay {
            comptime {
                if (!test_ast_view) @compileError("replay() returning parsed ASTs is test-only; use replayRaw()");
            }
            if (since_seq < self.snapshot_watermark or since_seq > self.last_seq)
                return .snapshot;
            if (self.len == 0) return .{ .events = &.{} };
            const offset: usize = @intCast(since_seq - self.snapshot_watermark);
            return .{ .events = self.entries[self.start + offset .. self.start + self.len] };
        }

        fn payloadBytes(self: *const Self, payload: std.json.Value, sequence_offset: u64) !u64 {
            if (payload != .object or payload.object.contains("session_id") or payload.object.contains("seq"))
                return error.InvalidEventPayload;
            const event_type = payload.object.get("type") orelse return error.InvalidEventPayload;
            if (event_type != .string or event_type.string.len == 0) return error.InvalidEventPayload;
            if (sequence_offset == 0 or std.math.maxInt(u64) - self.last_seq < sequence_offset) return error.SequenceOverflow;
            return jsonValueBytes(payload);
        }

        fn recordOversized(self: *Self) u64 {
            self.evictPrefix(self.len);
            self.last_seq += 1;
            self.snapshot_watermark = self.last_seq;
            return self.last_seq;
        }

        fn ensureCapacityFor(self: *Self, needed_len: usize) !void {
            const target = @min(max_entries, needed_len);
            if (target <= self.slots.len) return;
            var new_cap: usize = if (self.slots.len == 0) initial_capacity else self.slots.len;
            while (new_cap < target) new_cap = @min(max_entries, new_cap * 2);

            const new_slots = try self.allocator.alloc(Slot, new_cap);
            errdefer self.allocator.free(new_slots);

            if (comptime test_ast_view) {
                const new_entries = try self.allocator.alloc(Entry, new_cap * 2);
                errdefer self.allocator.free(new_entries);
                const new_arenas = try self.allocator.alloc(?*std.heap.ArenaAllocator, new_cap);
                @memset(new_arenas, null);

                const old_cap = self.slots.len;
                for (0..self.len) |i| {
                    const old_idx = (self.start + i) % old_cap;
                    new_slots[i] = self.slots[old_idx];
                    new_entries[i] = self.entries[old_idx];
                    new_entries[i + new_cap] = self.entries[old_idx];
                    new_arenas[i] = self.test_arenas[old_idx];
                }
                if (self.slots.len != 0) self.allocator.free(self.slots);
                if (self.entries.len != 0) self.allocator.free(self.entries);
                if (self.test_arenas.len != 0) self.allocator.free(self.test_arenas);
                self.slots = new_slots;
                self.entries = new_entries;
                self.test_arenas = new_arenas;
                self.start = 0;
            } else {
                const old_cap = self.slots.len;
                for (0..self.len) |i| {
                    const old_idx = (self.start + i) % old_cap;
                    new_slots[i] = self.slots[old_idx];
                }
                if (self.slots.len != 0) self.allocator.free(self.slots);
                self.slots = new_slots;
                self.start = 0;
            }
        }

        fn evictPrefix(self: *Self, count: usize) void {
            if (count == 0) return;
            const cap = self.slots.len;
            for (0..count) |_| {
                const slot = self.slots[self.start];
                self.snapshot_watermark = slot.seq;
                self.serialized_bytes -= slot.json_len;
                self.allocator.free(slot.buf);
                if (comptime test_ast_view) {
                    if (self.test_arenas[self.start]) |arena| {
                        arena.deinit();
                        self.allocator.destroy(arena);
                        self.test_arenas[self.start] = null;
                    }
                }
                self.start = (self.start + 1) % cap;
                self.len -= 1;
            }
        }
    };
}

fn jsonStringBytes(text: []const u8) u64 {
    var total: u64 = 2;
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte >= 0x80) {
            const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch 0;
            const valid = if (seq_len > 0 and seq_len <= text.len - index) blk: {
                _ = std.unicode.utf8Decode(text[index..][0..seq_len]) catch break :blk false;
                break :blk true;
            } else false;
            if (valid) {
                total += seq_len;
                index += seq_len;
            } else {
                // Invalid UTF-8 bytes are stored as UTF-8 U+FFFD (3 bytes) so
                // stored JSON is always valid UTF-8 for streaming replay parse.
                total += 3;
                index += 1;
            }
        } else {
            total += switch (byte) {
                0x20...0x21, 0x23...0x5B, 0x5D...0x7F => 1,
                '\\', '\"', 0x08, 0x0C, '\n', '\r', '\t' => 2,
                else => 6,
            };
            index += 1;
        }
    }
    return total;
}

fn writeSanitizedJsonString(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    var start: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] >= 0x80) {
            const seq_len = std.unicode.utf8ByteSequenceLength(text[index]) catch 0;
            const valid = if (seq_len > 0 and seq_len <= text.len - index) blk: {
                _ = std.unicode.utf8Decode(text[index..][0..seq_len]) catch break :blk false;
                break :blk true;
            } else false;
            if (valid) {
                index += seq_len;
            } else {
                try std.json.Stringify.encodeJsonStringChars(text[start..index], .{}, writer);
                try writer.writeAll("\xef\xbf\xbd");
                index += 1;
                start = index;
            }
        } else {
            index += 1;
        }
    }
    try std.json.Stringify.encodeJsonStringChars(text[start..], .{}, writer);
    try writer.writeByte('"');
}

fn writeCompactValue(json: *std.json.Stringify, value: std.json.Value) std.Io.Writer.Error!void {
    switch (value) {
        .null, .bool, .integer, .float => try json.write(value),
        .number_string => |s| {
            try json.beginWriteRaw();
            try json.writer.writeAll(s);
            json.endWriteRaw();
        },
        .string => |s| {
            try json.beginWriteRaw();
            try writeSanitizedJsonString(json.writer, s);
            json.endWriteRaw();
        },
        .array => |array| {
            try json.beginArray();
            for (array.items) |item| try writeCompactValue(json, item);
            try json.endArray();
        },
        .object => |object| {
            try json.beginObject();
            var iterator = object.iterator();
            while (iterator.next()) |field| {
                try json.beginObjectFieldRaw();
                try writeSanitizedJsonString(json.writer, field.key_ptr.*);
                json.endObjectFieldRaw();
                try writeCompactValue(json, field.value_ptr.*);
            }
            try json.endObject();
        },
    }
}

fn jsonIntBytes(value: i64) u64 {
    var mag: u64 = @abs(value);
    var digits: u64 = if (value < 0) 2 else 1;
    while (mag >= 10) : (mag /= 10) digits += 1;
    return digits;
}

fn jsonValueBytes(value: std.json.Value) std.Io.Writer.Error!u64 {
    return switch (value) {
        .null => 4,
        .bool => |b| if (b) 4 else 5,
        .integer => |n| jsonIntBytes(n),
        .float => |f| blk: {
            var buffer: [64]u8 = undefined;
            var counter: std.Io.Writer.Discarding = .init(&buffer);
            try std.json.Stringify.value(f, .{}, &counter.writer);
            break :blk counter.fullCount();
        },
        .number_string => |s| s.len,
        .string => |s| jsonStringBytes(s),
        .array => |array| blk: {
            var total: u64 = 2;
            if (array.items.len > 1) total += array.items.len - 1;
            for (array.items) |item| total += try jsonValueBytes(item);
            break :blk total;
        },
        .object => |object| blk: {
            var total: u64 = 2;
            const count = object.count();
            if (count > 1) total += count - 1;
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                total += jsonStringBytes(entry.key_ptr.*) + 1 + try jsonValueBytes(entry.value_ptr.*);
            }
            break :blk total;
        },
    };
}

fn copyValue(allocator: std.mem.Allocator, value: std.json.Value) std.mem.Allocator.Error!std.json.Value {
    return switch (value) {
        .string => |text| .{ .string = try allocator.dupe(u8, text) },
        .number_string => |text| .{ .number_string = try allocator.dupe(u8, text) },
        .array => |items| blk: {
            var copy = std.json.Array.init(allocator);
            try copy.ensureTotalCapacity(items.items.len);
            for (items.items) |item| copy.appendAssumeCapacity(try copyValue(allocator, item));
            break :blk .{ .array = copy };
        },
        .object => |object| blk: {
            var copy: std.json.ObjectMap = .empty;
            try copy.ensureTotalCapacity(allocator, object.count());
            var iterator = object.iterator();
            while (iterator.next()) |field|
                try copy.put(allocator, try allocator.dupe(u8, field.key_ptr.*), try copyValue(allocator, field.value_ptr.*));
            break :blk .{ .object = copy };
        },
        else => value,
    };
}

fn deltaBlockId(payload: std.json.Value) ?[]const u8 {
    if (!stringEquals(payload.object.get("type"), "block_text_delta")) return null;
    const id = payload.object.get("block_id") orelse return null;
    return if (id == .string) id.string else null;
}

fn finalizedBlock(payload: std.json.Value) ?[]const u8 {
    if (!stringEquals(payload.object.get("type"), "block_updated")) return null;
    const block = payload.object.get("block") orelse return null;
    if (block != .object) return null;
    const id = block.object.get("block_id") orelse return null;
    if (id != .string) return null;
    if (block.object.get("streaming")) |streaming| {
        if (streaming == .bool and !streaming.bool) return id.string;
    }
    if (stringEquals(block.object.get("kind"), "tool")) {
        const status = block.object.get("status");
        for ([_][]const u8{ "completed", "failed", "held" }) |terminal|
            if (stringEquals(status, terminal)) return id.string;
    }
    return null;
}

fn stringEquals(value: ?std.json.Value, text: []const u8) bool {
    const present = value orelse return false;
    return present == .string and std.mem.eql(u8, present.string, text);
}

test "event log owns nested values and object keys after caller release" {
    var log = EventLog.init(std.testing.allocator);
    defer log.deinit();
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
            \\{"type":"unknown","nested":{"values":["caller",18446744073709551616,true,null]}}
        , .{ .allocate = .alloc_always });
        defer parsed.deinit();
        try std.testing.expectEqual(@as(u64, 1), try log.append(parsed.value));
    }
    const entries = log.replay(0).events;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    const values = entries[0].event.object.get("nested").?.object.get("values").?.array.items;
    try std.testing.expectEqualStrings("caller", values[0].string);
    try std.testing.expectEqualStrings("18446744073709551616", values[1].number_string);
    try std.testing.expect(values[2].bool);
    try std.testing.expect(values[3] == .null);
    try std.testing.expectEqual(@as(usize, 0), log.replay(1).events.len);
    try std.testing.expect(log.replay(2) == .snapshot);
}

test "event log count eviction preserves contiguous replay across ring wraps" {
    try @import("test_tier").requireSlow();
    var log = EventLog.init(std.testing.allocator);
    defer log.deinit();
    for (0..max_entries * 2 + 3) |_| _ = try log.appendJson("{\"type\":\"usage\",\"usage\":{}}");
    try std.testing.expectEqual(@as(u64, max_entries * 2 + 3), log.last_seq);
    try std.testing.expect(log.replay(max_entries + 2) == .snapshot);
    const entries = log.replay(max_entries + 3).events;
    try std.testing.expectEqual(@as(usize, max_entries), entries.len);
    for (entries, 0..) |entry, index|
        try std.testing.expectEqual(@as(u64, max_entries + 4 + index), entry.seq);
    try std.testing.expectEqual(@as(usize, 1), log.replay(log.last_seq - 1).events.len);
}

test "event log byte budget counts serialized semantic JSON and snapshots evicted cursors" {
    try @import("test_tier").requireSlow();
    const allocator = std.testing.allocator;
    var log = EventLog.init(allocator);
    defer log.deinit();
    const text = try allocator.alloc(u8, max_bytes / 2);
    defer allocator.free(text);
    @memset(text, 'x');
    var payload: std.json.Value = .{ .object = .empty };
    defer payload.object.deinit(allocator);
    try payload.object.put(allocator, "type", .{ .string = "notice" });
    try payload.object.put(allocator, "text", .{ .string = text });
    _ = try log.append(payload);
    _ = try log.append(payload);
    try std.testing.expect(log.serialized_bytes <= max_bytes);
    try std.testing.expect(log.replay(0) == .snapshot);
    try std.testing.expectEqual(@as(usize, 1), log.replay(1).events.len);
    try std.testing.expectEqual(@as(u64, 2), log.replay(1).events[0].seq);

    var small = EventLog.init(allocator);
    defer small.deinit();
    _ = try small.appendJson("  { \"type\" : \"usage\", \"usage\" : { } } \n");
    try std.testing.expectEqual(@as(usize, "{\"type\":\"usage\",\"usage\":{}}".len), small.serialized_bytes);
}

test "event log oversized event advances snapshot watermark without retaining bytes" {
    try @import("test_tier").requireSlow();
    const allocator = std.testing.allocator;
    var log = EventLog.init(allocator);
    defer log.deinit();
    _ = try log.appendJson("{\"type\":\"usage\",\"usage\":{}}");
    const text = try allocator.alloc(u8, max_bytes);
    defer allocator.free(text);
    @memset(text, 'x');
    var payload: std.json.Value = .{ .object = .empty };
    defer payload.object.deinit(allocator);
    try payload.object.put(allocator, "type", .{ .string = "notice" });
    try payload.object.put(allocator, "text", .{ .string = text });
    try std.testing.expectEqual(@as(u64, 2), try log.append(payload));
    try std.testing.expectEqual(@as(usize, 0), log.serialized_bytes);
    try std.testing.expect(log.replay(1) == .snapshot);
    try std.testing.expectEqual(@as(usize, 0), log.replay(2).events.len);
    _ = try log.appendJson("{\"type\":\"usage\",\"usage\":{}}");
    try std.testing.expectEqual(@as(u64, 3), log.replay(2).events[0].seq);
}

test "event log final block preserves unrelated earlier events and coalesces head deltas without gaps" {
    var log = EventLog.init(std.testing.allocator);
    defer log.deinit();
    const payloads = [_][]const u8{
        \\{"type":"block_added","block":{"block_id":"a","kind":"assistant","streaming":true,"text":""}}
        ,
        \\{"type":"block_text_delta","block_id":"a","field":"text","delta":"a"}
        ,
        \\{"type":"block_text_delta","block_id":"b","field":"text","delta":"b"}
        ,
        \\{"type":"block_text_delta","block_id":"a","field":"text","delta":"z"}
        ,
        \\{"type":"usage","usage":{}}
        ,
        \\{"type":"block_updated","block":{"block_id":"a","kind":"assistant","streaming":false,"text":"az"}}
        ,
    };
    for (payloads[0..5]) |payload| _ = try log.appendJson(payload);
    try std.testing.expectEqual(@as(usize, 5), log.replay(0).events.len);
    _ = try log.appendJson(payloads[5]);
    try std.testing.expectEqual(@as(u64, 0), log.snapshot_watermark);
    const retained = log.replay(0).events;
    try std.testing.expectEqual(@as(usize, 6), retained.len);
    for (retained, 0..) |entry, index|
        try std.testing.expectEqual(@as(u64, index + 1), entry.seq);

    var head_deltas = EventLog.init(std.testing.allocator);
    defer head_deltas.deinit();
    _ = try head_deltas.appendJson(payloads[1]);
    _ = try head_deltas.appendJson(payloads[3]);
    _ = try head_deltas.appendJson(payloads[4]);
    _ = try head_deltas.appendJson(payloads[5]);
    try std.testing.expect(head_deltas.replay(0) == .snapshot);
    try std.testing.expect(head_deltas.replay(1) == .snapshot);
    const entries = head_deltas.replay(2).events;
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqual(@as(u64, 3), entries[0].seq);
    try std.testing.expectEqual(@as(u64, 4), entries[1].seq);
}

test "event log tool terminal states coalesce only their own obsolete deltas" {
    for ([_][]const u8{ "completed", "failed", "held" }) |status| {
        var log = EventLog.init(std.testing.allocator);
        defer log.deinit();
        _ = try log.appendJson("{\"type\":\"block_text_delta\",\"block_id\":\"tool\",\"field\":\"output\",\"delta\":\"x\"}");
        _ = try log.appendJson("{\"type\":\"block_text_delta\",\"block_id\":\"other\",\"field\":\"text\",\"delta\":\"y\"}");
        const terminal = try std.fmt.allocPrint(std.testing.allocator, "{{\"type\":\"block_updated\",\"block\":{{\"block_id\":\"tool\",\"kind\":\"tool\",\"status\":\"{s}\"}}}}", .{status});
        defer std.testing.allocator.free(terminal);
        _ = try log.appendJson(terminal);
        try std.testing.expect(log.replay(0) == .snapshot);
        const entries = log.replay(1).events;
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expectEqual(@as(u64, 2), entries[0].seq);
        try std.testing.expectEqual(@as(u64, 3), entries[1].seq);
    }
}

test "event log rejects transport fields and malformed payloads without advancing sequence" {
    var log = EventLog.init(std.testing.allocator);
    defer log.deinit();
    for ([_][]const u8{ "[]", "{}", "{\"type\":2}", "{\"type\":\"\"}", "{\"type\":\"usage\",\"seq\":1}", "{\"type\":\"usage\",\"session_id\":\"s\"}" }) |payload|
        try std.testing.expectError(error.InvalidEventPayload, log.appendJson(payload));
    try std.testing.expectEqual(@as(u64, 0), log.last_seq);
    try std.testing.expectEqual(@as(usize, 0), log.replay(0).events.len);
}

test "event log streaming replacements and unrelated final blocks retain deltas" {
    var log = EventLog.init(std.testing.allocator);
    defer log.deinit();
    const payloads = [_][]const u8{
        "{\"type\":\"block_text_delta\",\"block_id\":\"a\",\"field\":\"text\",\"delta\":\"x\"}",
        "{\"type\":\"block_updated\",\"block\":{\"block_id\":\"a\",\"kind\":\"assistant\",\"streaming\":true,\"text\":\"x\"}}",
        "{\"type\":\"block_updated\",\"block\":{\"block_id\":\"b\",\"kind\":\"assistant\",\"streaming\":false,\"text\":\"y\"}}",
        "{\"type\":\"block_updated\",\"block\":{\"block_id\":\"a\",\"kind\":\"tool\",\"status\":\"in_progress\"}}",
    };
    for (payloads) |payload| _ = try log.appendJson(payload);
    const entries = log.replay(0).events;
    try std.testing.expectEqual(payloads.len, entries.len);
    for (entries, 0..) |entry, index| try std.testing.expectEqual(@as(u64, index + 1), entry.seq);
}

test "event log failed append preserves owned replay and coalescing watermark" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            var log = EventLog.init(allocator);
            defer log.deinit();
            _ = try log.appendJson("{\"type\":\"block_text_delta\",\"block_id\":\"a\",\"field\":\"text\",\"delta\":\"x\"}");
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
                \\{"type":"block_updated","block":{"block_id":"a","kind":"assistant","streaming":false,"text":"x","nested":[{"values":["owned",true,null]}]}}
            , .{});
            defer parsed.deinit();
            _ = log.append(parsed.value) catch |err| {
                try std.testing.expectEqual(@as(u64, 1), log.last_seq);
                const entries = log.replay(0).events;
                try std.testing.expectEqual(@as(usize, 1), entries.len);
                try std.testing.expectEqualStrings("x", entries[0].event.object.get("delta").?.string);
                return err;
            };
            try std.testing.expect(log.replay(0) == .snapshot);
            try std.testing.expectEqual(@as(u64, 2), log.replay(1).events[0].seq);
        }
    }.check, .{});
}

test "event log prepared append cancellation preserves replay and owns borrowed payload" {
    const alloc = std.testing.allocator;
    var log = EventLog.init(alloc);
    defer log.deinit();
    _ = try log.appendJson("{\"type\":\"usage\",\"usage\":{}}");
    var prepared = blk: {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"block_added\",\"block\":{\"block_id\":\"draft-origin-7\",\"kind\":\"user\",\"queued\":\"follow_up\",\"text\":\"owned\"}}", .{});
        defer parsed.deinit();
        break :blk try log.prepareAppend(parsed.value);
    };
    try std.testing.expectEqual(@as(u64, 1), log.last_seq);
    try std.testing.expectEqual(@as(usize, 1), log.replay(0).events.len);
    try std.testing.expect(std.mem.find(u8, prepared.json(), "\"text\":\"owned\"") != null);
    prepared.deinit();
    try std.testing.expectEqual(@as(u64, 1), log.last_seq);
    try std.testing.expectEqual(@as(usize, 1), log.replay(0).events.len);
}

test "event log prepared append commits without allocation after reservation" {
    const alloc = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(alloc, .{});
    var log = EventLog.init(failing.allocator());
    defer log.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"block_added\",\"block\":{\"block_id\":\"draft-origin-9\",\"kind\":\"user\",\"queued\":\"steer\"}}", .{});
    defer parsed.deinit();
    var prepared = try log.prepareAppend(parsed.value);
    defer prepared.deinit();
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectEqual(@as(u64, 1), log.commitPrepared(&prepared));
    try std.testing.expectEqualStrings("draft-origin-9", log.replay(0).events[0].event.object.get("block").?.object.get("block_id").?.string);
    try std.testing.expect(!failing.has_induced_failure);
}

test "compact event log stores raw bytes with dynamic ring growth and releases all memory on clear" {
    const TrackingAllocator = struct {
        child: std.mem.Allocator,
        live_bytes: usize = 0,
        peak_bytes: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
            self.live_bytes += len;
            if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
            return ptr;
        }

        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
            self.live_bytes = self.live_bytes - memory.len + new_len;
            if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
            return true;
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            self.live_bytes = self.live_bytes - memory.len + new_len;
            if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
            return ptr;
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.live_bytes -= memory.len;
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };

    var tracker: TrackingAllocator = .{ .child = std.testing.allocator };
    var log = CompactEventLog.init(tracker.allocator());
    defer log.deinit();

    // Empty log retains zero heap memory.
    try std.testing.expectEqual(@as(usize, 0), tracker.live_bytes);

    // Append 10 events: ring starts at 16 slots (well below 4096).
    for (0..10) |i| {
        const payload = try std.fmt.allocPrint(std.testing.allocator, "{{\"type\":\"block_text_delta\",\"block_id\":\"b\",\"field\":\"text\",\"delta\":\"chunk-{d}\"}}", .{i});
        defer std.testing.allocator.free(payload);
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
        defer parsed.deinit();
        _ = try log.append(parsed.value);
    }
    try std.testing.expectEqual(@as(usize, initial_capacity), log.slots.len);
    // Compact storage uses far less than the old 393 KiB upfront table + 10 AST arenas.
    try std.testing.expect(tracker.live_bytes < 4 * 1024);

    // Finalizing block `b` coalesces all 10 head deltas without parsing JSON.
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
            \\{"type":"block_updated","block":{"block_id":"b","kind":"assistant","streaming":false,"text":"done"}}
        , .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(u64, 11), try log.append(parsed.value));
    }
    try std.testing.expectEqual(@as(u64, 10), log.snapshot_watermark);
    try std.testing.expect(log.replayRaw(9) == .snapshot);
    var replay_iter = log.replayRaw(10).events;
    try std.testing.expectEqual(@as(usize, 1), replay_iter.len());
    const only = replay_iter.next().?;
    try std.testing.expectEqual(@as(u64, 11), only.seq);
    try std.testing.expect(std.mem.find(u8, only.json, "\"text\":\"done\"") != null);
    try std.testing.expect(replay_iter.next() == null);

    // Ring grows dynamically past 16 slots and preserves order across wraps.
    for (0..40) |_| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"type\":\"usage\",\"usage\":{\"input_tokens\":1}}", .{});
        defer parsed.deinit();
        _ = try log.append(parsed.value);
    }
    try std.testing.expectEqual(@as(usize, 64), log.slots.len);
    try std.testing.expectEqual(@as(u64, 51), log.last_seq);

    // Parking/clearing releases 100% of allocated memory while preserving last_seq
    // and advancing snapshot_watermark = last_seq.
    log.clear();
    try std.testing.expectEqual(@as(usize, 0), tracker.live_bytes);
    try std.testing.expectEqual(@as(u64, 51), log.last_seq);
    try std.testing.expectEqual(@as(u64, 51), log.snapshot_watermark);
    try std.testing.expect(log.replayRaw(0) == .snapshot);
    try std.testing.expect(log.replayRaw(50) == .snapshot);
    var empty_iter = log.replayRaw(51).events;
    try std.testing.expectEqual(@as(usize, 0), empty_iter.len());

    // Appending after clear grows cleanly from 16 slots again and replays from 51.
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"type\":\"usage\",\"usage\":{}}", .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(u64, 52), try log.append(parsed.value));
    }
    try std.testing.expectEqual(@as(usize, initial_capacity), log.slots.len);
    var after_clear = log.replayRaw(51).events;
    try std.testing.expectEqual(@as(usize, 1), after_clear.len());
    try std.testing.expectEqual(@as(u64, 52), after_clear.next().?.seq);
}
