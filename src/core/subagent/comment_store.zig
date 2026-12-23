const std = @import("std");
const contract = @import("resource_contract.zig");
const session_store = @import("../session/session_store.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const domain = @import("domain.zig");

const Allocator = std.mem.Allocator;
const file_name = "comments.json";
const max_bytes = 4 * 1024 * 1024;
const max_comments = 4096;
const OwnedCommentPage = contract.OwnedPage(contract.CommentPage);

/// Parent-local collaboration metadata. The caller holds the parent's registry
/// lock through authorization and mutation; these records are never prompt data.
pub const Store = struct {
    sessions: *session_store.Store,
    parent_id: []const u8,

    fn load(self: Store, alloc: Allocator) ![]const contract.Comment {
        var capability = try self.sessions.openSubagentControlCapabilityReadOnly(alloc, self.parent_id, .{});
        defer capability.deinit();
        var file = capability.openFileReadOnly(alloc, .subagent_control, file_name) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer file.deinit();
        const bytes = try file.readToEnd(alloc, max_bytes);
        const records = try std.json.parseFromSliceLeaky([]const contract.Comment, alloc, bytes, .{});
        if (records.len > max_comments) return error.InvalidComments;
        var ids = std.StringHashMap(void).init(alloc);
        defer ids.deinit();
        for (records) |record| {
            if (!contract.validOpaqueId(record.comment_id) or record.message.len == 0 or record.message.len > 16 * 1024 or !std.unicode.utf8ValidateSlice(record.message)) return error.InvalidComments;
            domain.validateId(record.sender) catch return error.InvalidComments;
            domain.validateId(record.agent) catch return error.InvalidComments;
            if (record.snapshot_id) |id| if (!contract.validOpaqueId(id)) return error.InvalidComments;
            const entry = try ids.getOrPut(record.comment_id);
            if (entry.found_existing) return error.InvalidComments;
        }
        return records;
    }

    pub fn add(self: Store, alloc: Allocator, sender: []const u8, recipient: []const u8, message: []const u8, snapshot_id: ?[]const u8, timestamp_ms: i64) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const scratch = arena.allocator();
        const prior = try self.load(scratch);
        if (prior.len >= max_comments) return error.CommentCapacity;
        const id = try session_store.generateSessionId(alloc);
        errdefer mem_utils.free(alloc, id);
        const records = try scratch.alloc(contract.Comment, prior.len + 1);
        @memcpy(records[0..prior.len], prior);
        records[prior.len] = .{ .comment_id = id, .sender = sender, .agent = recipient, .message = message, .snapshot_id = snapshot_id, .created_at_ms = timestamp_ms };
        const bytes = try std.json.Stringify.valueAlloc(scratch, records, .{});
        if (bytes.len > max_bytes) return error.CommentCapacity;
        var capability = try self.sessions.openSubagentControlCapabilityWritable(alloc, self.parent_id, .{});
        defer capability.deinit();
        var entry = try capability.atomicReplace(alloc, .subagent_control, file_name, bytes);
        entry.deinit(alloc);
        return id;
    }

    pub fn list(self: Store, alloc: Allocator, recipient: ?[]const u8, after: ?[]const u8, limit: u32) !OwnedCommentPage {
        var page = OwnedCommentPage{ .arena = std.heap.ArenaAllocator.init(alloc), .value = .{ .items = &.{} } };
        errdefer page.deinit();
        const scratch = page.arena.allocator();
        const records = try self.load(scratch);
        var start: usize = 0;
        if (after) |cursor| {
            var found = false;
            for (records, 0..) |record, index| {
                if (recipient) |id| if (!std.mem.eql(u8, record.agent, id)) continue;
                if (std.mem.eql(u8, record.comment_id, cursor)) {
                    start = index + 1;
                    found = true;
                    break;
                }
            }
            if (!found) return error.InvalidCursor;
        }
        var selected: std.ArrayList(contract.Comment) = .empty;
        for (records[start..]) |record| {
            if (recipient) |id| if (!std.mem.eql(u8, record.agent, id)) continue;
            if (selected.items.len == limit) {
                page.value.next_after = selected.items[selected.items.len - 1].comment_id;
                break;
            }
            try selected.append(scratch, record);
        }
        page.value.items = try selected.toOwnedSlice(scratch);
        return page;
    }
};
