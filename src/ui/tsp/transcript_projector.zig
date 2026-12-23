//! Incremental projector from SessionStore wire blocks (all 16 BlockKinds)
//! to Stencil Tern Surface Protocol (TSP) `main` region frame ops.
//!
//! Streaming `assistant` markdown and `command_output` ANSI blocks emit
//! suffix-only `["text", id, "append", delta]` ops. Completed turns emit
//! `["settle", id]` so Tern can virtualize and evict oldest history within
//! its 64 MiB retention budget. `visual` blocks delegate to `visual_hook`
//! for live native inline rendering.
const std = @import("std");
const protocol = @import("protocol.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Options = struct {
    dark: bool = true,
    reduce_motion: bool = false,
    active_turn_id: ?[]const u8 = null,
    supports_settle: bool = true,
};

const BlockKind = enum {
    user,
    assistant,
    tool,
    code_action,
    command_output,
    diff,
    notice,
    question_resolution,
    subagent,
    turn_summary,
    checklist,
    welcome,
    visual,
    context,
    unknown,

    fn parse(kind: []const u8) BlockKind {
        return std.meta.stringToEnum(BlockKind, kind) orelse .unknown;
    }
};

const ProjectedBlock = struct {
    block_id: []u8,
    node_id: []u8,
    kind: BlockKind,
    /// Bytes of `text` (assistant) or `output` (command_output) already sent.
    streamed_len: usize = 0,
    /// Prefix hash of streamed text so non-suffix edits trigger a clean replace.
    streamed_hash: u64 = 0,
    /// Structural fingerprint of the rendered block (non-streaming fields or full block).
    fingerprint: u64 = 0,
    /// Whether the block currently owns a mounted node in `main`.
    mounted: bool = false,
    /// Whether `["settle", node_id]` was emitted for this top-level block.
    settled: bool = false,
    /// Marked evicted when Tern sends a `gone` event naming `node_id`.
    evicted: bool = false,

    fn deinit(self: *ProjectedBlock, alloc: Allocator) void {
        alloc.free(self.block_id);
        alloc.free(self.node_id);
        self.* = undefined;
    }
};

pub const Projector = struct {
    entries: std.StringHashMapUnmanaged(ProjectedBlock) = .empty,
    /// Ordered list of mounted `block_id`s matching Tern's `main` children.
    mounted_order: std.ArrayList([]u8) = .empty,
    next_seq: u64 = 1,
    local_notice_seq: u64 = 1,

    pub fn init() Projector {
        return .{};
    }

    pub fn deinit(self: *Projector, alloc: Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| entry.deinit(alloc);
        self.entries.deinit(alloc);
        for (self.mounted_order.items) |id| alloc.free(id);
        self.mounted_order.deinit(alloc);
        self.* = .{};
    }

    pub fn reset(self: *Projector, alloc: Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| entry.deinit(alloc);
        self.entries.clearRetainingCapacity();
        for (self.mounted_order.items) |id| alloc.free(id);
        self.mounted_order.clearRetainingCapacity();
    }

    /// Records nodes evicted by Tern under its 64 MiB retention budget so
    /// subsequent ops never address unknown node ids.
    pub fn handleGone(self: *Projector, alloc: Allocator, gone_ids: []const []const u8) void {
        for (gone_ids) |gid| {
            var it = self.entries.valueIterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.node_id, gid)) {
                    entry.evicted = true;
                    entry.mounted = false;
                    removeMountedOrder(alloc, &self.mounted_order, entry.block_id);
                    break;
                }
            }
        }
    }

    /// Emits a standalone client-local notice at the tail of `main`, styled
    /// exactly like a wire `notice` block.
    pub fn emitLocalNotice(
        self: *Projector,
        alloc: Allocator,
        tone: []const u8,
        body: []const u8,
        op_sink: anytype,
    ) !void {
        const nid = try std.fmt.allocPrint(alloc, "ln{d}", .{self.local_notice_seq});
        defer alloc.free(nid);
        self.local_notice_seq += 1;

        var obj: ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "text", .{ .string = body });
        try obj.put(alloc, "tone", .{ .string = tone });

        var w: std.Io.Writer.Allocating = .init(alloc);
        defer w.deinit();
        var jw: std.json.Stringify = .{ .writer = &w.writer };
        try writeNoticeBlock(alloc, &jw, nid, obj);
        try emitAddOp(alloc, nid, "main", null, w.written(), op_sink);
    }

    /// Projects `blocks` incrementally into `main` region ops via `op_sink`
    /// (`pushRawOp([]const u8) !void`), delegating `visual` blocks to
    /// `visual_hook` (`writeVisualNodeJson(alloc, out, node_id, block) !void`).
    pub fn sync(
        self: *Projector,
        alloc: Allocator,
        blocks: []const Value,
        opts: Options,
        op_sink: anytype,
        visual_hook: anytype,
    ) !void {
        // Collect tool_call_ids whose tool block already carries output so
        // duplicate command_output echoes never clutter the inline stream.
        var covered_tool_calls: std.StringHashMapUnmanaged(void) = .empty;
        defer covered_tool_calls.deinit(alloc);
        for (blocks) |block| {
            if (block != .object) continue;
            if (BlockKind.parse(getStr(block.object, "kind") orelse "") != .tool) continue;
            const out_text = getStr(block.object, "output") orelse "";
            if (out_text.len == 0) continue;
            if (getStr(block.object, "tool_call_id")) |tcid| {
                if (tcid.len > 0) try covered_tool_calls.put(alloc, tcid, {});
            }
        }

        // 1. Collect desired mounted block ids in order to detect deletions/reorders.
        var desired_ids: std.StringHashMapUnmanaged(void) = .empty;
        defer desired_ids.deinit(alloc);
        for (blocks) |block| {
            if (block != .object) continue;
            const bid = getStr(block.object, "block_id") orelse continue;
            if (!shouldMount(block.object, &covered_tool_calls)) continue;
            try desired_ids.put(alloc, bid, {});
        }

        // Remove stale nodes no longer in `blocks` (e.g. session switch, rewind, clear).
        var keep_idx: usize = 0;
        while (keep_idx < self.mounted_order.items.len) {
            const bid = self.mounted_order.items[keep_idx];
            if (!desired_ids.contains(bid)) {
                if (self.entries.getPtr(bid)) |entry| {
                    if (entry.mounted and !entry.evicted) {
                        try emitDelOp(alloc, entry.node_id, op_sink);
                    }
                    entry.mounted = false;
                }
                alloc.free(bid);
                _ = self.mounted_order.orderedRemove(keep_idx);
            } else {
                keep_idx += 1;
            }
        }

        // 2. Project each block in wire order.
        for (blocks) |block| {
            if (block != .object) continue;
            const obj = block.object;
            const bid = getStr(obj, "block_id") orelse continue;
            const kind = BlockKind.parse(getStr(obj, "kind") orelse "unknown");
            const mountable = shouldMount(obj, &covered_tool_calls);

            const entry = try self.ensureEntry(alloc, bid, kind);
            if (entry.evicted) continue;

            if (!mountable) {
                if (entry.mounted) {
                    try emitDelOp(alloc, entry.node_id, op_sink);
                    entry.mounted = false;
                    removeMountedOrder(alloc, &self.mounted_order, bid);
                }
                continue;
            }

            const turn_id = getStr(obj, "turn_id");
            const is_active_turn = if (opts.active_turn_id) |active|
                (if (turn_id) |tid| std.mem.eql(u8, active, tid) else false)
            else
                false;

            // Fast path: assistant markdown suffix streaming.
            if (entry.mounted and kind == .assistant) {
                const text = getStr(obj, "text") orelse "";
                if (text.len == entry.streamed_len and hashBytes(text) == entry.streamed_hash) {
                    try maybeSettle(alloc, entry, opts, is_active_turn, false, op_sink);
                    continue;
                }
                if (text.len > entry.streamed_len and hashBytes(text[0..entry.streamed_len]) == entry.streamed_hash) {
                    const delta = text[entry.streamed_len..];
                    const md_id = try std.fmt.allocPrint(alloc, "{s}.md", .{entry.node_id});
                    defer alloc.free(md_id);
                    try emitTextAppendOp(alloc, md_id, delta, op_sink);
                    entry.streamed_len = text.len;
                    entry.streamed_hash = hashBytes(text);
                    entry.settled = false;
                    continue;
                }
            }

            // Fast path: command_output ANSI suffix streaming.
            if (entry.mounted and kind == .command_output) {
                const output = getStr(obj, "output") orelse getStr(obj, "text") orelse "";
                const meta_fp = commandMetaFingerprint(obj);
                if (meta_fp == entry.fingerprint) {
                    if (output.len == entry.streamed_len and hashBytes(output) == entry.streamed_hash) {
                        const running = isBlockRunning(obj);
                        try maybeSettle(alloc, entry, opts, is_active_turn, running, op_sink);
                        continue;
                    }
                    if (output.len > entry.streamed_len and hashBytes(output[0..entry.streamed_len]) == entry.streamed_hash) {
                        const delta = output[entry.streamed_len..];
                        const ansi_id = try std.fmt.allocPrint(alloc, "{s}.ansi", .{entry.node_id});
                        defer alloc.free(ansi_id);
                        try emitTextAppendOp(alloc, ansi_id, delta, op_sink);
                        entry.streamed_len = output.len;
                        entry.streamed_hash = hashBytes(output);
                        entry.settled = false;
                        continue;
                    }
                }
            }

            // General fingerprint check for all blocks.
            const fp = try blockFingerprint(alloc, block, opts.dark);
            if (entry.mounted and fp == entry.fingerprint) {
                const keep_live = (kind == .visual) or isBlockRunning(obj);
                try maybeSettle(alloc, entry, opts, is_active_turn, keep_live, op_sink);
                continue;
            }

            // Build full node JSON.
            var node_json: std.ArrayList(u8) = .empty;
            defer node_json.deinit(alloc);
            if (kind == .visual) {
                try visual_hook.writeVisualNodeJson(alloc, &node_json, entry.node_id, block);
            } else {
                try buildBlockNodeJson(alloc, &node_json, entry.node_id, kind, obj);
            }

            if (entry.mounted) {
                // Replace in place while preserving sibling order in `main`.
                const before_node_id = self.nextMountedNodeIdAfter(bid);
                try emitDelOp(alloc, entry.node_id, op_sink);
                try emitAddOp(alloc, entry.node_id, "main", before_node_id, node_json.items, op_sink);
            } else {
                try emitAddOp(alloc, entry.node_id, "main", null, node_json.items, op_sink);
                entry.mounted = true;
                try self.mounted_order.append(alloc, try alloc.dupe(u8, bid));
            }

            entry.kind = kind;
            entry.fingerprint = if (kind == .command_output) commandMetaFingerprint(obj) else fp;
            entry.settled = false;
            if (kind == .assistant) {
                const text = getStr(obj, "text") orelse "";
                entry.streamed_len = text.len;
                entry.streamed_hash = hashBytes(text);
            } else if (kind == .command_output) {
                const output = getStr(obj, "output") orelse getStr(obj, "text") orelse "";
                entry.streamed_len = output.len;
                entry.streamed_hash = hashBytes(output);
            }

            const keep_live = (kind == .visual) or isBlockRunning(obj);
            try maybeSettle(alloc, entry, opts, is_active_turn, keep_live, op_sink);
        }
    }

    fn ensureEntry(self: *Projector, alloc: Allocator, block_id: []const u8, kind: BlockKind) !*ProjectedBlock {
        if (self.entries.getPtr(block_id)) |existing| return existing;
        const owned_bid = try alloc.dupe(u8, block_id);
        errdefer alloc.free(owned_bid);
        const nid = try std.fmt.allocPrint(alloc, "b{d}", .{self.next_seq});
        errdefer alloc.free(nid);
        self.next_seq += 1;

        try self.entries.put(alloc, owned_bid, .{
            .block_id = owned_bid,
            .node_id = nid,
            .kind = kind,
        });
        return self.entries.getPtr(owned_bid).?;
    }

    fn nextMountedNodeIdAfter(self: *const Projector, block_id: []const u8) ?[]const u8 {
        for (self.mounted_order.items, 0..) |bid, idx| {
            if (std.mem.eql(u8, bid, block_id)) {
                var j = idx + 1;
                while (j < self.mounted_order.items.len) : (j += 1) {
                    if (self.entries.get(self.mounted_order.items[j])) |next_entry| {
                        if (next_entry.mounted and !next_entry.evicted) return next_entry.node_id;
                    }
                }
                return null;
            }
        }
        return null;
    }
};

fn shouldMount(obj: ObjectMap, covered_tool_calls: *const std.StringHashMapUnmanaged(void)) bool {
    const kind = BlockKind.parse(getStr(obj, "kind") orelse "unknown");
    if (kind == .context or kind == .turn_summary) return false;
    if (kind == .code_action) {
        const st = mapToolStatus(getStr(obj, "status") orelse getStr(obj, "state") orelse "done");
        const outcome = getStr(obj, "outcome") orelse "";
        const failed = std.mem.eql(u8, st, "error") or std.mem.eql(u8, outcome, "failed") or std.mem.eql(u8, outcome, "error");
        if (!failed) return false;
    }
    if (kind == .tool) {
        const tool_name = getStr(obj, "tool") orelse getStr(obj, "name") orelse "";
        const st = mapToolStatus(getStr(obj, "status") orelse getStr(obj, "state") orelse "done");
        if (std.mem.eql(u8, tool_name, "visual") and std.mem.eql(u8, st, "done")) return false;
    }
    if (kind == .user) {
        if (obj.get("queued")) |q| {
            if (q != .null) return false;
        }
    }
    if (kind == .notice and std.mem.eql(u8, getStr(obj, "visibility") orelse "", "full_only")) return false;
    if (kind == .unknown and unknownBlockText(obj).len == 0) return false;
    if (kind == .command_output) {
        if (getStr(obj, "tool_call_id")) |tcid| {
            if (covered_tool_calls.contains(tcid)) return false;
        }
    }
    return true;
}

fn isBlockRunning(obj: ObjectMap) bool {
    if (getBool(obj, "streaming") orelse false) return true;
    const status = getStr(obj, "status") orelse getStr(obj, "state") orelse "";
    return std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "pending") or std.mem.eql(u8, status, "streaming") or std.mem.eql(u8, status, "started");
}

fn maybeSettle(
    alloc: Allocator,
    entry: *ProjectedBlock,
    opts: Options,
    is_active_turn: bool,
    keep_live: bool,
    op_sink: anytype,
) !void {
    if (!opts.supports_settle or entry.settled or !entry.mounted or entry.evicted) return;
    if (is_active_turn or keep_live) return;
    try emitSettleOp(alloc, entry.node_id, op_sink);
    entry.settled = true;
}

fn buildBlockNodeJson(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    node_id: []const u8,
    kind: BlockKind,
    obj: ObjectMap,
) !void {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };

    try writeBlockNode(alloc, &jw, node_id, kind, obj);
    try out.appendSlice(alloc, w.written());
}

/// Static projection for the transcript archive. Pending prompts are omitted;
/// activity stays still. The caller owns the returned node JSON.
pub fn buildArchiveBlockNodeJson(alloc: Allocator, node_id: []const u8, block: Value) !?[]const u8 {
    if (block != .object) return null;
    const obj = block.object;
    const kind = BlockKind.parse(getStr(obj, "kind") orelse "unknown");
    switch (kind) {
        .user => if (obj.get("queued")) |queued| {
            if (queued != .null) return null;
        },
        .assistant => if (getStr(obj, "text")) |t| {
            if (t.len == 0) return null;
        } else return null,
        .context, .unknown => if (unknownBlockText(obj).len == 0) return null,
        else => {},
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    switch (kind) {
        .tool, .command_output, .code_action, .subagent, .visual => try writeArchiveActivity(alloc, &jw, node_id, kind, obj),
        else => try writeBlockNode(alloc, &jw, node_id, kind, obj),
    }
    return try out.toOwnedSlice();
}

fn writeBlockNode(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, kind: BlockKind, obj: ObjectMap) !void {
    switch (kind) {
        .user => try writeUserBlock(alloc, jw, node_id, obj),
        .assistant => try writeAssistantBlock(alloc, jw, node_id, obj),
        .tool, .code_action => try writeToolBlock(alloc, jw, node_id, obj),
        .command_output => try writeCommandOutputBlock(alloc, jw, node_id, obj),
        .diff => try writeDiffBlock(jw, node_id, obj),
        .subagent => try writeSubagentBlock(alloc, jw, node_id, obj),
        .checklist => try writeChecklistBlock(jw, node_id, obj),
        .notice => try writeNoticeBlock(alloc, jw, node_id, obj),
        .question_resolution => try writeQuestionResolutionBlock(jw, node_id, obj),
        .turn_summary => try writeTurnSummaryBlock(jw, node_id, obj),
        .welcome => try writeWelcomeBlock(alloc, jw, node_id, obj),
        .unknown, .context, .visual => try writeUnknownBlock(jw, node_id, obj),
    }
}

fn writeArchiveActivity(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, kind: BlockKind, obj: ObjectMap) !void {
    const label = getStr(obj, "title") orelse switch (kind) {
        .tool => getStr(obj, "name") orelse getStr(obj, "tool") orelse "Tool",
        .command_output => getStr(obj, "command") orelse "Command output",
        .code_action => "Code action",
        .subagent => getStr(obj, "name") orelse "Subagent",
        .visual => "Visual",
        else => unreachable,
    };
    const description = getStr(obj, "text") orelse getStr(obj, "summary") orelse getStr(obj, "task") orelse "";
    const output = if (kind == .code_action)
        getStr(obj, "source") orelse getStr(obj, "output") orelse ""
    else
        getStr(obj, "output") orelse "";
    const TextNode = struct {
        id: []const u8,
        k: []const u8,
        p: struct { text: []const u8 },
    };
    const caption_id = try std.fmt.allocPrint(alloc, "{s}.caption", .{node_id});
    defer alloc.free(caption_id);
    const body_id = if (description.len > 0 and !std.mem.eql(u8, description, label))
        try std.fmt.allocPrint(alloc, "{s}.body", .{node_id})
    else
        null;
    defer if (body_id) |id| alloc.free(id);
    const output_id = if (output.len > 0 and !std.mem.eql(u8, output, description))
        try std.fmt.allocPrint(alloc, "{s}.output", .{node_id})
    else
        null;
    defer if (output_id) |id| alloc.free(id);
    var children: [3]TextNode = undefined;
    children[0] = .{ .id = caption_id, .k = "text", .p = .{ .text = label } };
    var len: usize = 1;
    if (body_id) |id| {
        children[len] = .{ .id = id, .k = "md", .p = .{ .text = description } };
        len += 1;
    }
    if (output_id) |id| {
        children[len] = .{ .id = id, .k = "ansi", .p = .{ .text = output } };
        len += 1;
    }
    try jw.write(.{ .id = node_id, .k = "col", .p = .{ .gap = "xs" }, .c = children[0..len] });
}

fn writeUserBlock(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const md_id = try std.fmt.allocPrint(alloc, "{s}.md", .{node_id});
    defer alloc.free(md_id);
    const text = getStr(obj, "text") orelse "";
    const images = getArr(obj, "images");
    const skills = getArr(obj, "skills");

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("col");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("role");
    try jw.write("reirin.user");
    try jw.objectField("gap");
    try jw.write("xs");
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(md_id);
    try jw.objectField("k");
    try jw.write("md");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("text");
    try jw.write(text);
    try jw.endObject();
    try jw.endObject();

    if (images.len > 0 or skills.len > 0) {
        const meta_id = try std.fmt.allocPrint(alloc, "{s}.meta", .{node_id});
        defer alloc.free(meta_id);
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(meta_id);
        try jw.objectField("k");
        try jw.write("row");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("gap");
        try jw.write("xs");
        try jw.endObject();
        try jw.objectField("c");
        try jw.beginArray();

        for (images, 0..) |img, i| {
            if (img != .object) continue;
            const aid = try std.fmt.allocPrint(alloc, "{s}.img{d}", .{ node_id, i });
            defer alloc.free(aid);
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(aid);
            try jw.objectField("k");
            try jw.write("attachment");
            try jw.objectField("p");
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(getStr(img.object, "name") orelse "image.png");
            try jw.objectField("variant");
            try jw.write("chip");
            try jw.endObject();
            try jw.endObject();
        }
        for (skills, 0..) |sk, i| {
            if (sk != .string) continue;
            const sid = try std.fmt.allocPrint(alloc, "{s}.sk{d}", .{ node_id, i });
            defer alloc.free(sid);
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(sid);
            try jw.objectField("k");
            try jw.write("text");
            try jw.objectField("p");
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(sk.string);
            try jw.objectField("tone");
            try jw.write("muted");
            try jw.endObject();
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
    }

    try jw.endArray();
    try jw.endObject();
}

fn writeAssistantBlock(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const md_id = try std.fmt.allocPrint(alloc, "{s}.md", .{node_id});
    defer alloc.free(md_id);
    const text = getStr(obj, "text") orelse "";

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("message");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("role");
    try jw.write("reirin.assistant");
    try jw.objectField("variant");
    try jw.write("auto");
    try jw.objectField("side");
    try jw.write("start");
    try jw.objectField("actions");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("act");
    try jw.write("copy");
    try jw.endObject();
    try jw.endArray();
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(md_id);
    try jw.objectField("k");
    try jw.write("md");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("text");
    try jw.write(text);
    try jw.endObject();
    try jw.endObject();
    try jw.endArray();
    try jw.endObject();
}

fn writeToolBlock(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const pres = if (obj.get("presentation")) |p| if (p == .object) p.object else obj else obj;
    const tool_name = getStr(obj, "tool") orelse getStr(obj, "name") orelse "tool";
    const title = getStr(pres, "title") orelse getStr(obj, "title") orelse getStr(pres, "summary") orelse getStr(obj, "summary") orelse tool_name;
    const target = getStr(pres, "command") orelse getStr(pres, "path") orelse getStr(pres, "target") orelse getStr(obj, "target") orelse getStr(obj, "command") orelse getStr(obj, "path") orelse getStr(obj, "args_summary") orelse "";
    const status = mapToolStatus(getStr(obj, "status") orelse getStr(obj, "state") orelse "done");
    const target_kind = inferTargetKind(tool_name, pres);
    const body_text = getStr(obj, "output") orelse getStr(obj, "source") orelse getStr(obj, "detail") orelse getStr(obj, "result") orelse "";
    const diff_text = getStr(obj, "diff") orelse getStr(obj, "patch");
    const has_body = body_text.len > 0 or (diff_text != null and diff_text.?.len > 0);
    const is_done = std.mem.eql(u8, status, "done");
    const is_error = std.mem.eql(u8, status, "error");
    const is_running = std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "pending");
    const is_quiet_read = std.mem.eql(u8, tool_name, "read_file") or std.mem.eql(u8, tool_name, "read") or
        std.mem.eql(u8, tool_name, "glob_files") or std.mem.eql(u8, tool_name, "grep_files") or
        std.mem.eql(u8, tool_name, "web_fetch") or std.mem.eql(u8, tool_name, "web_search") or
        std.mem.eql(u8, tool_name, "session_search");

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("tool");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("name");
    try jw.write(tool_name);
    try jw.objectField("title");
    try jw.write(title);
    if (target.len > 0 and !std.mem.eql(u8, target, title)) {
        try jw.objectField("target");
        try jw.write(target);
        try jw.objectField("targetKind");
        try jw.write(target_kind);
    }
    try jw.objectField("status");
    try jw.write(status);
    if (is_quiet_read and !is_error) {
        try jw.objectField("frame");
        try jw.write("inline");
    }
    if (getInt(obj, "duration_ms") orelse getInt(obj, "elapsed_ms")) |ms| {
        if (ms >= 0) {
            try jw.objectField(if (is_running) "age" else "took");
            try jw.write(ms);
        }
    }
    if (getInt(obj, "exit_code")) |code| {
        if (code != 0) {
            try jw.objectField("exit");
            try jw.write(code);
        }
    }
    if (has_body) {
        try jw.objectField("collapsible");
        try jw.write(true);
        try jw.objectField("collapsed");
        try jw.write(is_done);
        if (is_running or is_error) {
            try jw.objectField("preview");
            try jw.beginObject();
            try jw.objectField("tail");
            try jw.write(@as(u32, 4));
            try jw.endObject();
        }
    }
    try jw.endObject();

    if (has_body) {
        try jw.objectField("c");
        try jw.beginArray();
        if (diff_text) |dt| {
            if (dt.len > 0) {
                const did = try std.fmt.allocPrint(alloc, "{s}.diff", .{node_id});
                defer alloc.free(did);
                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(did);
                try jw.objectField("k");
                try jw.write("diff");
                try jw.objectField("p");
                try jw.beginObject();
                try jw.objectField("text");
                try jw.write(dt);
                try jw.endObject();
                try jw.endObject();
            }
        }
        if (body_text.len > 0) {
            const bid = try std.fmt.allocPrint(alloc, "{s}.out", .{node_id});
            defer alloc.free(bid);
            const is_code = obj.get("source") != null;
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(bid);
            try jw.objectField("k");
            try jw.write(if (is_code) "code" else "ansi");
            try jw.objectField("p");
            try jw.beginObject();
            if (is_code) {
                try jw.objectField("lang");
                try jw.write("text");
            }
            try jw.objectField("text");
            try jw.write(body_text);
            try jw.endObject();
            try jw.endObject();
        }
        try jw.endArray();
    }
    try jw.endObject();
}

fn writeCommandOutputBlock(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const ansi_id = try std.fmt.allocPrint(alloc, "{s}.ansi", .{node_id});
    defer alloc.free(ansi_id);
    const cmd = getStr(obj, "command") orelse getStr(obj, "title") orelse "shell";
    const output = getStr(obj, "output") orelse getStr(obj, "text") orelse "";
    const status = mapToolStatus(getStr(obj, "status") orelse getStr(obj, "state") orelse "running");

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("tool");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("name");
    try jw.write("bash");
    try jw.objectField("title");
    try jw.write("Run");
    try jw.objectField("target");
    try jw.write(cmd);
    try jw.objectField("targetKind");
    try jw.write("command");
    try jw.objectField("status");
    try jw.write(status);
    try jw.objectField("collapsible");
    try jw.write(true);
    try jw.objectField("collapsed");
    try jw.write(std.mem.eql(u8, status, "done"));
    try jw.objectField("preview");
    try jw.beginObject();
    try jw.objectField("tail");
    try jw.write(@as(u32, 8));
    try jw.endObject();
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(ansi_id);
    try jw.objectField("k");
    try jw.write("ansi");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("text");
    try jw.write(output);
    try jw.endObject();
    try jw.endObject();
    try jw.endArray();
    try jw.endObject();
}

fn writeDiffBlock(jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("diff");
    try jw.objectField("p");
    try jw.beginObject();
    if (getStr(obj, "path")) |p| {
        try jw.objectField("path");
        try jw.write(p);
    }
    try jw.objectField("text");
    try jw.write(getStr(obj, "patch") orelse getStr(obj, "diff") orelse getStr(obj, "text") orelse "");
    try jw.endObject();
    try jw.endObject();
}

fn writeSubagentBlock(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const agent_kind = getStr(obj, "agent") orelse getStr(obj, "role");
    const name = getStr(obj, "name") orelse getStr(obj, "label") orelse agent_kind orelse "Subagent";
    const task = getStr(obj, "task") orelse getStr(obj, "summary") orelse "";
    const status = mapAgentStatus(getStr(obj, "status") orelse getStr(obj, "state") orelse "running");
    const detail = getStr(obj, "output") orelse getStr(obj, "detail") orelse "";
    const tool_calls = getInt(obj, "tool_calls") orelse 0;
    const tokens = getInt(obj, "tokens") orelse 0;
    const cost = getNum(obj, "cost_usd") orelse 0;
    const elapsed = getInt(obj, "elapsed_ms") orelse getInt(obj, "duration_ms");
    const has_elapsed = if (elapsed) |ms| ms > 0 else false;

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("agent");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("name");
    try jw.write(name);
    if (agent_kind) |ak| {
        if (ak.len > 0 and !std.mem.eql(u8, ak, name)) {
            try jw.objectField("agent");
            try jw.write(ak);
        }
    }
    if (task.len > 0) {
        try jw.objectField("task");
        try jw.write(task);
    }
    try jw.objectField("status");
    try jw.write(status);
    if (getStr(obj, "model")) |m| {
        try jw.objectField("model");
        try jw.write(m);
    }
    if (tool_calls > 0 or tokens > 0 or cost > 0 or has_elapsed) {
        try jw.objectField("stats");
        try jw.beginObject();
        if (tool_calls > 0) {
            try jw.objectField("tools");
            try jw.write(tool_calls);
        }
        if (tokens > 0) {
            try jw.objectField("tokens");
            try jw.write(tokens);
        }
        if (cost > 0) {
            try jw.objectField("cost");
            try jw.write(cost);
        }
        if (has_elapsed) {
            try jw.objectField(if (std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "pending")) "age" else "took");
            try jw.write(elapsed.?);
        }
        try jw.endObject();
    }
    if (detail.len > 0) {
        try jw.objectField("collapsible");
        try jw.write(true);
        try jw.objectField("collapsed");
        try jw.write(true);
    }
    try jw.endObject();

    if (detail.len > 0) {
        const md_id = try std.fmt.allocPrint(alloc, "{s}.md", .{node_id});
        defer alloc.free(md_id);
        try jw.objectField("c");
        try jw.beginArray();
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(md_id);
        try jw.objectField("k");
        try jw.write("md");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("text");
        try jw.write(detail);
        try jw.endObject();
        try jw.endObject();
        try jw.endArray();
    }
    try jw.endObject();
}

fn writeChecklistBlock(jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("checklist");
    try jw.objectField("p");
    try jw.beginObject();
    if (getStr(obj, "title")) |t| {
        try jw.objectField("title");
        try jw.write(t);
    }
    try jw.objectField("items");
    try jw.beginArray();
    for (getArr(obj, "items")) |item| {
        if (item != .object) continue;
        const st = getStr(item.object, "status") orelse "";
        const done = (getBool(item.object, "done") orelse false) or std.mem.eql(u8, st, "completed") or std.mem.eql(u8, st, "done");
        const active = (getBool(item.object, "active") orelse false) or std.mem.eql(u8, st, "in_progress") or std.mem.eql(u8, st, "running");
        try jw.beginObject();
        try jw.objectField("text");
        try jw.write(getStr(item.object, "text") orelse getStr(item.object, "label") orelse "");
        try jw.objectField("done");
        try jw.write(done);
        try jw.objectField("active");
        try jw.write(active);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    try jw.endObject();
}

fn writeNoticeBlock(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const raw_body = getStr(obj, "text") orelse getStr(obj, "message") orelse getStr(obj, "body") orelse "";
    const body = try stripAnsi(alloc, raw_body);
    defer alloc.free(body);
    // Only an explicit title becomes a header; internal `topic` slugs never surface.
    const title = getStr(obj, "title") orelse "";
    const tone = mapTone(getStr(obj, "tone") orelse getStr(obj, "level") orelse "info");

    if (!std.mem.eql(u8, tone, "warning") and !std.mem.eql(u8, tone, "error")) {
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        const label = if (trimmed.len > 0) trimmed else title;
        if (std.mem.findScalar(u8, label, '\n') == null and label.len <= 120) {
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(node_id);
            try jw.objectField("k");
            try jw.write("rule");
            try jw.objectField("p");
            try jw.beginObject();
            try jw.objectField("variant");
            try jw.write("note");
            try jw.objectField("label");
            try jw.write(label);
            try jw.endObject();
            try jw.endObject();
            return;
        }
        // Multiline info notices (such as startup session details) render cleanly as
        // a quiet borderless inline kv strip or muted markdown, never a loud card.
        var pairs: std.ArrayList(struct { k: []const u8, v: []const u8 }) = .empty;
        defer pairs.deinit(alloc);
        var lines_it = std.mem.splitScalar(u8, label, '\n');
        var all_kv = true;
        while (lines_it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (std.mem.find(u8, line, "  ")) |gap| {
                const k = std.mem.trim(u8, line[0..gap], " \t:");
                const v = std.mem.trim(u8, line[gap..], " \t");
                if (k.len > 0 and v.len > 0) {
                    try pairs.append(alloc, .{ .k = k, .v = v });
                    continue;
                }
            }
            all_kv = false;
            break;
        }
        if (all_kv and pairs.items.len > 0) {
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(node_id);
            try jw.objectField("k");
            try jw.write("kv");
            try jw.objectField("p");
            try jw.beginObject();
            try jw.objectField("layout");
            try jw.write("inline");
            try jw.objectField("items");
            try jw.beginArray();
            for (pairs.items) |pair| {
                try jw.beginObject();
                try jw.objectField("k");
                try jw.write(pair.k);
                try jw.objectField("v");
                try jw.write(pair.v);
                try jw.endObject();
            }
            try jw.endArray();
            try jw.endObject();
            try jw.endObject();
            return;
        }
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(node_id);
        try jw.objectField("k");
        try jw.write("md");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("text");
        try jw.write(label);
        try jw.objectField("tone");
        try jw.write("muted");
        try jw.endObject();
        try jw.endObject();
        return;
    }

    const md_id = try std.fmt.allocPrint(alloc, "{s}.md", .{node_id});
    defer alloc.free(md_id);
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("card");
    try jw.objectField("p");
    try jw.beginObject();
    if (title.len > 0) {
        try jw.objectField("head");
        try jw.write(title);
    }
    try jw.objectField("tone");
    try jw.write(tone);
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(md_id);
    try jw.objectField("k");
    try jw.write("md");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("text");
    try jw.write(body);
    try jw.endObject();
    try jw.endObject();
    try jw.endArray();
    try jw.endObject();
}

fn writeQuestionResolutionBlock(jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const answers = getArr(obj, "answers");

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    if (answers.len > 0) {
        // Quiet borderless summary of the answers, no success card.
        try jw.objectField("k");
        try jw.write("kv");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("items");
        try jw.beginArray();
        for (answers) |ans| {
            if (ans != .object) continue;
            try jw.beginObject();
            try jw.objectField("k");
            try jw.write(getStr(ans.object, "question") orelse getStr(ans.object, "label") orelse "");
            try jw.objectField("v");
            try jw.write(getStr(ans.object, "answer") orelse getStr(ans.object, "value") orelse "");
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
    } else {
        try jw.objectField("k");
        try jw.write("text");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("text");
        try jw.write(getStr(obj, "summary") orelse getStr(obj, "text") orelse getStr(obj, "title") orelse "");
        try jw.objectField("tone");
        try jw.write("muted");
        try jw.endObject();
    }
    try jw.endObject();
}

fn writeTurnSummaryBlock(jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const label = getStr(obj, "summary") orelse getStr(obj, "text") orelse "Turn complete";
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("rule");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("variant");
    try jw.write("note");
    try jw.objectField("label");
    try jw.write(label);
    try jw.endObject();
    try jw.endObject();
}

fn writeWelcomeBlock(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const title_id = try std.fmt.allocPrint(alloc, "{s}.title", .{node_id});
    defer alloc.free(title_id);
    const subtitle_id = try std.fmt.allocPrint(alloc, "{s}.subtitle", .{node_id});
    defer alloc.free(subtitle_id);
    const title = getStr(obj, "title") orelse "reirin";
    const subtitle = getStr(obj, "subtitle") orelse getStr(obj, "model") orelse "";
    const WelcomeLine = struct {
        id: []const u8,
        k: []const u8 = "text",
        p: struct { spans: [1]struct { t: []const u8, s: []const u8 } },
    };
    const lines = [_]WelcomeLine{
        .{ .id = title_id, .p = .{ .spans = .{.{ .t = title, .s = "title" }} } },
        .{ .id = subtitle_id, .p = .{ .spans = .{.{ .t = subtitle, .s = "muted" }} } },
    };
    try jw.write(.{ .id = node_id, .k = "col", .p = .{ .role = "reirin.welcome", .gap = "xs" }, .c = lines[0..if (subtitle.len > 0) @as(usize, 2) else 1] });
}

fn stripAnsi(alloc: Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == 0x1b and i + 1 < input.len) {
            const next = input[i + 1];
            if (next == '[') {
                i += 2;
                while (i < input.len and !(input[i] >= 0x40 and input[i] <= 0x7e)) : (i += 1) {}
                if (i < input.len) i += 1;
                continue;
            } else if (next == ']' or next == '_') {
                i += 2;
                while (i < input.len) : (i += 1) {
                    if (input[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
                continue;
            }
        }
        try out.append(alloc, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// Readable text of a block kind this client does not know; empty when the
/// block carries none, so it stays out of the transcript.
fn unknownBlockText(obj: ObjectMap) []const u8 {
    return getStr(obj, "text") orelse getStr(obj, "summary") orelse "";
}

fn writeUnknownBlock(jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("text");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("text");
    try jw.write(unknownBlockText(obj));
    try jw.objectField("tone");
    try jw.write("muted");
    try jw.endObject();
    try jw.endObject();
}

fn emitAddOp(alloc: Allocator, id: []const u8, parent: []const u8, before: ?[]const u8, node_json: []const u8, op_sink: anytype) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "[\"add\",");
    try protocol.appendJsonString(alloc, &out, id);
    try out.append(alloc, ',');
    try protocol.appendJsonString(alloc, &out, parent);
    try out.append(alloc, ',');
    if (before) |b| {
        try protocol.appendJsonString(alloc, &out, b);
    } else {
        try out.appendSlice(alloc, "null");
    }
    try out.append(alloc, ',');
    try out.appendSlice(alloc, node_json);
    try out.append(alloc, ']');
    try op_sink.pushRawOp(out.items);
}

fn emitDelOp(alloc: Allocator, id: []const u8, op_sink: anytype) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "[\"del\",");
    try protocol.appendJsonString(alloc, &out, id);
    try out.append(alloc, ']');
    try op_sink.pushRawOp(out.items);
}

fn emitSettleOp(alloc: Allocator, id: []const u8, op_sink: anytype) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "[\"settle\",");
    try protocol.appendJsonString(alloc, &out, id);
    try out.append(alloc, ']');
    try op_sink.pushRawOp(out.items);
}

fn emitTextAppendOp(alloc: Allocator, id: []const u8, delta: []const u8, op_sink: anytype) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "[\"text\",");
    try protocol.appendJsonString(alloc, &out, id);
    try out.appendSlice(alloc, ",\"append\",");
    try protocol.appendJsonString(alloc, &out, delta);
    try out.append(alloc, ']');
    try op_sink.pushRawOp(out.items);
}

fn removeMountedOrder(alloc: Allocator, order: *std.ArrayList([]u8), block_id: []const u8) void {
    for (order.items, 0..) |bid, idx| {
        if (std.mem.eql(u8, bid, block_id)) {
            alloc.free(bid);
            _ = order.orderedRemove(idx);
            return;
        }
    }
}

fn hashBytes(s: []const u8) u64 {
    return std.hash.Wyhash.hash(0, s);
}

fn commandMetaFingerprint(obj: ObjectMap) u64 {
    var h = std.hash.Wyhash.init(0x51a7);
    h.update(getStr(obj, "command") orelse "");
    h.update("\x00");
    h.update(getStr(obj, "status") orelse getStr(obj, "state") orelse "");
    return h.final();
}

fn blockFingerprint(alloc: Allocator, block: Value, dark: bool) !u64 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };
    try jw.write(block);
    var h = std.hash.Wyhash.init(if (dark) 1 else 0);
    h.update(w.written());
    return h.final();
}

fn mapTone(raw: []const u8) []const u8 {
    if (std.mem.eql(u8, raw, "error") or std.mem.eql(u8, raw, "danger") or std.mem.eql(u8, raw, "bad")) return "error";
    if (std.mem.eql(u8, raw, "warning") or std.mem.eql(u8, raw, "warn")) return "warning";
    if (std.mem.eql(u8, raw, "success") or std.mem.eql(u8, raw, "good") or std.mem.eql(u8, raw, "ok")) return "success";
    if (std.mem.eql(u8, raw, "accent")) return "accent";
    if (std.mem.eql(u8, raw, "muted")) return "muted";
    return "info";
}

fn mapToolStatus(raw: []const u8) []const u8 {
    if (std.mem.eql(u8, raw, "pending") or std.mem.eql(u8, raw, "queued")) return "pending";
    if (std.mem.eql(u8, raw, "running") or std.mem.eql(u8, raw, "started") or std.mem.eql(u8, raw, "in_progress")) return "running";
    if (std.mem.eql(u8, raw, "error") or std.mem.eql(u8, raw, "failed")) return "error";
    if (std.mem.eql(u8, raw, "cancelled") or std.mem.eql(u8, raw, "aborted")) return "cancelled";
    if (std.mem.eql(u8, raw, "ask")) return "ask";
    return "done";
}

fn mapAgentStatus(raw: []const u8) []const u8 {
    if (std.mem.eql(u8, raw, "running") or std.mem.eql(u8, raw, "thinking") or std.mem.eql(u8, raw, "tool")) return "running";
    if (std.mem.eql(u8, raw, "completed") or std.mem.eql(u8, raw, "done")) return "done";
    if (std.mem.eql(u8, raw, "failed") or std.mem.eql(u8, raw, "error")) return "failed";
    if (std.mem.eql(u8, raw, "cancelled") or std.mem.eql(u8, raw, "aborted")) return "aborted";
    if (std.mem.eql(u8, raw, "idle")) return "idle";
    return "pending";
}

fn inferTargetKind(tool_name: []const u8, obj: ObjectMap) []const u8 {
    if (obj.get("command") != null or std.mem.eql(u8, tool_name, "bash") or std.mem.eql(u8, tool_name, "shell")) return "command";
    if (obj.get("path") != null or std.mem.eql(u8, tool_name, "read") or std.mem.eql(u8, tool_name, "edit") or std.mem.eql(u8, tool_name, "write")) return "path";
    if (std.mem.eql(u8, tool_name, "grep") or std.mem.eql(u8, tool_name, "glob")) return "pattern";
    if (std.mem.eql(u8, tool_name, "search") or std.mem.eql(u8, tool_name, "web_search")) return "query";
    return "text";
}

fn getStr(obj: ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getBool(obj: ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn getInt(obj: ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn getNum(obj: ObjectMap, key: []const u8) ?f64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

fn getArr(obj: ObjectMap, key: []const u8) []const Value {
    const v = obj.get(key) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

test "Projector streams assistant markdown via text append and settles completed turns" {
    const Sink = struct {
        alloc: Allocator,
        ops: std.ArrayList([]u8) = .empty,
        pub fn pushRawOp(self: *@This(), op: []const u8) !void {
            try self.ops.append(self.alloc, try self.alloc.dupe(u8, op));
        }
        fn clear(self: *@This()) void {
            for (self.ops.items) |op| self.alloc.free(op);
            self.ops.clearRetainingCapacity();
        }
        fn deinit(self: *@This()) void {
            self.clear();
            self.ops.deinit(self.alloc);
        }
    };
    const VisualStub = struct {
        calls: usize = 0,
        pub fn writeVisualNodeJson(self: *@This(), alloc: Allocator, out: *std.ArrayList(u8), node_id: []const u8, _: Value) !void {
            self.calls += 1;
            const json = try std.fmt.allocPrint(alloc, "{{\"id\":\"{s}\",\"k\":\"col\",\"c\":[]}}", .{node_id});
            defer alloc.free(json);
            try out.appendSlice(alloc, json);
        }
    };

    var proj = Projector.init();
    defer proj.deinit(std.testing.allocator);
    var sink: Sink = .{ .alloc = std.testing.allocator };
    defer sink.deinit();
    var vis: VisualStub = .{};

    // Frame 1: streaming assistant message in turn t1.
    var p1 = try std.json.parseFromSlice(Value, std.testing.allocator, "[{\"block_id\":\"a1\",\"kind\":\"assistant\",\"turn_id\":\"t1\",\"text\":\"Hello\"}]", .{});
    defer p1.deinit();
    try proj.sync(std.testing.allocator, p1.value.array.items, .{ .active_turn_id = "t1" }, &sink, &vis);
    try std.testing.expectEqual(@as(usize, 1), sink.ops.items.len);
    try std.testing.expect(std.mem.startsWith(u8, sink.ops.items[0], "[\"add\",\"b1\",\"main\",null,"));

    // Frame 2: suffix delta emits ONLY text append!
    sink.clear();
    var p2 = try std.json.parseFromSlice(Value, std.testing.allocator, "[{\"block_id\":\"a1\",\"kind\":\"assistant\",\"turn_id\":\"t1\",\"text\":\"Hello world!\"}]", .{});
    defer p2.deinit();
    try proj.sync(std.testing.allocator, p2.value.array.items, .{ .active_turn_id = "t1" }, &sink, &vis);
    try std.testing.expectEqual(@as(usize, 1), sink.ops.items.len);
    try std.testing.expectEqualStrings("[\"text\",\"b1.md\",\"append\",\" world!\"]", sink.ops.items[0]);

    // Frame 3: turn t1 completes (active_turn_id moves to t2) -> emits settle for b1.
    sink.clear();
    try proj.sync(std.testing.allocator, p2.value.array.items, .{ .active_turn_id = "t2" }, &sink, &vis);
    try std.testing.expectEqual(@as(usize, 1), sink.ops.items.len);
    try std.testing.expectEqualStrings("[\"settle\",\"b1\"]", sink.ops.items[0]);

    // Eviction via `gone` prevents any further ops on b1.
    proj.handleGone(std.testing.allocator, &.{"b1"});
    sink.clear();
    try proj.sync(std.testing.allocator, p2.value.array.items, .{ .active_turn_id = "t2" }, &sink, &vis);
    try std.testing.expectEqual(@as(usize, 0), sink.ops.items.len);
}

test "Projector maps all 15 wire BlockKinds cleanly and delegates visual blocks" {
    const sample =
        \\[
        \\  {"block_id":"w1","kind":"welcome","title":"reirin","subtitle":"opus"},
        \\  {"block_id":"u1","kind":"user","text":"Inspect pipeline","skills":["audit"]},
        \\  {"block_id":"a1","kind":"assistant","text":"Checking now."},
        \\  {"block_id":"t1","kind":"tool","tool":"read","title":"Read","path":"src/main.zig","status":"done","duration_ms":12,"output":"const std = @import(\"std\");"},
        \\  {"block_id":"c1","kind":"code_action","tool":"eval","title":"Eval","status":"done","source":"return 1;"},
        \\  {"block_id":"o1","kind":"command_output","command":"zig build","status":"done","output":"ok"},
        \\  {"block_id":"d1","kind":"diff","path":"src/a.zig","patch":"@@ -1 +1 @@\n-a\n+b"},
        \\  {"block_id":"n1","kind":"notice","tone":"warning","title":"Rate limit","text":"Retrying"},
        \\  {"block_id":"q1","kind":"question_resolution","title":"Picked","answers":[{"question":"Mode","answer":"Fast"}]},
        \\  {"block_id":"s1","kind":"subagent","name":"Scout","agent":"scout","task":"Map UI","status":"done","tool_calls":4},
        \\  {"block_id":"ts1","kind":"turn_summary","summary":"Completed in 1.2s"},
        \\  {"block_id":"ch1","kind":"checklist","title":"Plan","items":[{"text":"Step 1","done":true}]},
        \\  {"block_id":"v1","kind":"visual","visual_id":"vis1","state_rev":1},
        \\  {"block_id":"ctx1","kind":"context","summary":"ignored"},
        \\  {"block_id":"unk1","kind":"future_kind","foo":"bar"}
        \\]
    ;
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, sample, .{});
    defer parsed.deinit();

    const Sink = struct {
        alloc: Allocator,
        count: usize = 0,
        saw_welcome: bool = false,
        saw_user_rail: bool = false,
        pub fn pushRawOp(self: *@This(), op: []const u8) !void {
            // Every emitted op must be valid JSON.
            var check = try std.json.parseFromSlice(Value, self.alloc, op, .{});
            defer check.deinit();
            self.count += 1;
            self.saw_welcome = self.saw_welcome or std.mem.find(u8, op, "\"role\":\"reirin.welcome\"") != null;
            if (std.mem.find(u8, op, "\"role\":\"reirin.user\"") != null) {
                try std.testing.expect(std.mem.find(u8, op, "\"side\":\"end\"") == null);
                self.saw_user_rail = true;
            }
        }
    };
    const VisualStub = struct {
        calls: usize = 0,
        pub fn writeVisualNodeJson(self: *@This(), alloc: Allocator, out: *std.ArrayList(u8), node_id: []const u8, _: Value) !void {
            self.calls += 1;
            const json = try std.fmt.allocPrint(alloc, "{{\"id\":\"{s}\",\"k\":\"col\",\"c\":[]}}", .{node_id});
            defer alloc.free(json);
            try out.appendSlice(alloc, json);
        }
    };

    var proj = Projector.init();
    defer proj.deinit(std.testing.allocator);
    var sink: Sink = .{ .alloc = std.testing.allocator };
    var vis: VisualStub = .{};

    try proj.sync(std.testing.allocator, parsed.value.array.items, .{ .supports_settle = false }, &sink, &vis);
    // Context, standalone turn_summary, succeeded code_action, and text-less
    // unknown kinds stay out of inline main.
    try std.testing.expectEqual(@as(usize, 11), sink.count);
    try std.testing.expect(sink.saw_welcome);
    try std.testing.expect(sink.saw_user_rail);
    try std.testing.expectEqual(@as(usize, 1), vis.calls);
}

test "Projector renders answers, subagents, unknown kinds, and local notices quietly" {
    const sample =
        \\[
        \\  {"block_id":"q1","kind":"question_resolution","title":"Picked","answers":[{"question":"Mode","answer":"Fast"}]},
        \\  {"block_id":"s1","kind":"subagent","name":"scout","agent":"scout","status":"done"},
        \\  {"block_id":"unk1","kind":"future_kind","text":"Future note","foo":"bar"},
        \\  {"block_id":"n1","kind":"notice","topic":"recording","tone":"info","text":"Saved"}
        \\]
    ;
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, sample, .{});
    defer parsed.deinit();

    const Sink = struct {
        alloc: Allocator,
        buf: std.ArrayList(u8) = .empty,
        pub fn pushRawOp(self: *@This(), op: []const u8) !void {
            try self.buf.appendSlice(self.alloc, op);
            try self.buf.append(self.alloc, '\n');
        }
        fn has(self: *const @This(), needle: []const u8) bool {
            return std.mem.find(u8, self.buf.items, needle) != null;
        }
    };
    const VisualStub = struct {
        pub fn writeVisualNodeJson(_: *@This(), _: Allocator, _: *std.ArrayList(u8), _: []const u8, _: Value) !void {}
    };

    var proj = Projector.init();
    defer proj.deinit(std.testing.allocator);
    var sink: Sink = .{ .alloc = std.testing.allocator };
    defer sink.buf.deinit(std.testing.allocator);
    var vis: VisualStub = .{};

    try proj.sync(std.testing.allocator, parsed.value.array.items, .{ .supports_settle = false }, &sink, &vis);
    try proj.emitLocalNotice(std.testing.allocator, "info", "Recording saved", &sink);

    try std.testing.expect(!sink.has("\"k\":\"card\""));
    try std.testing.expect(!sink.has("\"lang\":\"json\""));
    try std.testing.expect(!sink.has("\"stats\""));
    try std.testing.expect(!sink.has("\"agent\":\"scout\""));
    try std.testing.expect(!sink.has("recording\""));
    try std.testing.expect(sink.has("{\"k\":\"Mode\",\"v\":\"Fast\"}"));
    try std.testing.expect(sink.has("\"text\":\"Future note\",\"tone\":\"muted\""));
    try std.testing.expect(sink.has("\"variant\":\"note\",\"label\":\"Recording saved\""));
}
