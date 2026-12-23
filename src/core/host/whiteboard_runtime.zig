//! Host-side runtime orchestration for the shared Whiteboard:
//! state queries, mutations, OpenAI-compatible ASR transcription,
//! active-model Co-Drawing with animated cursor updates, and compiling
//! annotated blueprint PNG + Spatial Engineering Brief into a coding turn.

const std = @import("std");
const session_host = @import("session_host.zig");
const SessionHost = session_host.SessionHost;
const whiteboard_mod = @import("../whiteboard/root.zig");
const side_agent = @import("../agent/side_agent.zig");
const config_runtime = @import("../config/config_runtime.zig");
const io_mod = @import("../shared/io.zig");
const visual_raster = @import("../visual/raster.zig");
const command_runtime = @import("command_runtime.zig");
const Allocator = std.mem.Allocator;

/// Resolve the effective ASR base URL (session override > user profile settings.json).
pub fn effectiveAsrUrl(host: *SessionHost, alloc: Allocator) ?[]u8 {
    {
        host.mutex.lockUncancelable(io_mod.getIo());
        defer host.mutex.unlock(io_mod.getIo());
        if (host.whiteboard.asr_url_override) |url| {
            return alloc.dupe(u8, url) catch null;
        }
    }
    const env = host.environment.map();
    const home = if (host.initial_cfg) |cfg| cfg.home_override orelse env.get("HOME") orelse env.get("USERPROFILE") else env.get("HOME") orelse env.get("USERPROFILE");
    const ws = host.runtime.workspace_root;
    var detailed = config_runtime.loadMergedSettingsDetailedFromHome(alloc, home, ws) catch return null;
    defer detailed.deinit(alloc);
    if (detailed.settings.asr_url) |url| {
        return alloc.dupe(u8, url) catch null;
    }
    return null;
}

pub fn getJson(host: *SessionHost, alloc: Allocator) ![]u8 {
    const asr_url = effectiveAsrUrl(host, alloc);
    defer if (asr_url) |u| alloc.free(u);
    host.mutex.lockUncancelable(io_mod.getIo());
    defer host.mutex.unlock(io_mod.getIo());
    const board_json = try host.whiteboard.exportJson(alloc, asr_url);
    defer alloc.free(board_json);
    return wrapResult(alloc, board_json);
}

pub fn mutate(host: *SessionHost, alloc: Allocator, params: std.json.Value) ![]u8 {
    const now_ms = io_mod.milliTimestamp();
    var ops_slice: []const std.json.Value = &.{};
    var single_op: [1]std.json.Value = undefined;
    if (params == .object) {
        if (params.object.get("ops")) |arr| {
            if (arr != .array) return error.InvalidParams;
            ops_slice = arr.array.items;
        } else if (params.object.get("op") != null) {
            single_op[0] = params;
            ops_slice = &single_op;
        } else return error.InvalidParams;
    } else return error.InvalidParams;

    // Persist profile asr_url if any op is set_asr_url.
    for (ops_slice) |op| {
        if (op == .object) {
            if (op.object.get("op")) |kind| {
                if (kind == .string and std.mem.eql(u8, kind.string, "set_asr_url")) {
                    if (op.object.get("url")) |url_val| {
                        if (url_val == .string) {
                            persistUserAsrUrl(host, alloc, url_val.string);
                        }
                    }
                }
            }
        }
    }

    const asr_url = effectiveAsrUrl(host, alloc);
    defer if (asr_url) |u| alloc.free(u);

    host.mutex.lockUncancelable(io_mod.getIo());
    defer host.mutex.unlock(io_mod.getIo());
    _ = try host.whiteboard.applyOps(ops_slice, .user, now_ms);
    const effective = host.whiteboard.asr_url_override orelse asr_url;
    try host.publishWhiteboardLocked(effective);
    const board_json = try host.whiteboard.exportJson(alloc, effective);
    defer alloc.free(board_json);
    return wrapResult(alloc, board_json);
}

fn persistUserAsrUrl(host: *SessionHost, alloc: Allocator, raw_url: []const u8) void {
    const trimmed = std.mem.trim(u8, raw_url, " \t\r\n");
    var binding = host.environment.bind();
    defer binding.deinit();
    _ = config_runtime.attemptUserPreferences(alloc, .{ .asr_url = trimmed });
}

/// Runs on the background QueryTask thread so HTTP ASR and active-model Co-Drawer
/// never block the JSON-RPC dispatcher.
pub fn transcribe(host: *SessionHost, alloc: Allocator, params: std.json.Value) ![]u8 {
    if (params != .object) return error.InvalidParams;
    const wav_b64 = if (params.object.get("wav_b64")) |v| (if (v == .string) v.string else return error.InvalidParams) else return error.InvalidParams;
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(wav_b64) catch return error.InvalidParams;
    const wav_bytes = try alloc.alloc(u8, decoded_len);
    defer alloc.free(wav_bytes);
    std.base64.standard.Decoder.decode(wav_bytes, wav_b64) catch return error.InvalidParams;

    const param_asr_url = optStr(params, "asr_url");
    const fallback_asr = effectiveAsrUrl(host, alloc);
    defer if (fallback_asr) |u| alloc.free(u);
    const asr_url = param_asr_url orelse fallback_asr orelse return error.InvalidParams;

    const language = optStr(params, "language") orelse "auto";
    const polish = optBool(params, "polish") orelse true;
    const auto_codraw = optBool(params, "auto_codraw") orelse true;
    const pointer_x = optNum(params, "pointer_x");
    const pointer_y = optNum(params, "pointer_y");
    const bound_box_id = optStr(params, "bound_box_id");
    const started_ms = io_mod.milliTimestamp();

    var asr_res = try whiteboard_mod.asr.transcribe(alloc, .{
        .asr_url = asr_url,
        .wav_bytes = wav_bytes,
        .language = language,
        .polish = polish,
    });
    defer asr_res.deinit(alloc);
    const ended_ms = io_mod.milliTimestamp();

    {
        host.mutex.lockUncancelable(io_mod.getIo());
        defer host.mutex.unlock(io_mod.getIo());
        if (param_asr_url) |u| try host.whiteboard.setAsrUrlOverride(u);
        _ = try host.whiteboard.addVoiceSegment(
            asr_res.text,
            asr_res.raw_text,
            started_ms,
            ended_ms,
            pointer_x,
            pointer_y,
            bound_box_id,
        );
        try host.publishWhiteboardLocked(asr_url);
    }

    var codraw_reply: ?[]u8 = null;
    defer if (codraw_reply) |r| alloc.free(r);
    var codraw_applied: usize = 0;
    var codraw_error: ?[]const u8 = null;
    if (auto_codraw and asr_res.text.len > 0) {
        if (codrawInternal(host, alloc, asr_res.text, false, pointer_x, pointer_y, bound_box_id, asr_url)) |outcome| {
            codraw_reply = outcome.reply;
            codraw_applied = outcome.applied;
        } else |err| {
            codraw_error = @errorName(err);
        }
    }

    host.mutex.lockUncancelable(io_mod.getIo());
    defer host.mutex.unlock(io_mod.getIo());
    const board_json = try host.whiteboard.exportJson(alloc, asr_url);
    defer alloc.free(board_json);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"text\":");
    try std.json.Stringify.value(asr_res.text, .{}, w);
    if (asr_res.raw_text) |raw| {
        try w.writeAll(",\"raw_text\":");
        try std.json.Stringify.value(raw, .{}, w);
    }
    if (asr_res.asr_ms) |ms| try w.print(",\"asr_ms\":{d}", .{ms});
    if (codraw_reply) |reply| {
        try w.writeAll(",\"reply\":");
        try std.json.Stringify.value(reply, .{}, w);
        try w.print(",\"applied\":{d}", .{codraw_applied});
    }
    if (codraw_error) |e| {
        try w.writeAll(",\"codraw_error\":");
        try std.json.Stringify.value(e, .{}, w);
    }
    try w.writeAll(",\"whiteboard\":");
    try w.writeAll(board_json);
    try w.writeByte('}');
    return out.toOwnedSlice();
}

/// Runs on the background QueryTask thread.
pub fn codraw(host: *SessionHost, alloc: Allocator, params: std.json.Value) ![]u8 {
    if (params != .object) return error.InvalidParams;
    const instruction = optStr(params, "instruction") orelse "";
    const full_prototype = optBool(params, "full_prototype") orelse false;
    const trimmed = std.mem.trim(u8, instruction, " \t\r\n");
    const effective_instruction = if (trimmed.len > 0)
        trimmed
    else if (full_prototype)
        "Realize all rough wireframe regions and hand-drawn sketches into a complete, cohesive interactive UI prototype."
    else
        return error.InvalidParams;

    const pointer_x = optNum(params, "pointer_x");
    const pointer_y = optNum(params, "pointer_y");
    const bound_box_id = optStr(params, "bound_box_id");
    const record_transcript = optBool(params, "record_transcript") orelse (!full_prototype);
    const asr_url = effectiveAsrUrl(host, alloc);
    defer if (asr_url) |u| alloc.free(u);

    if (record_transcript and trimmed.len > 0) {
        const now = io_mod.milliTimestamp();
        host.mutex.lockUncancelable(io_mod.getIo());
        defer host.mutex.unlock(io_mod.getIo());
        _ = try host.whiteboard.addVoiceSegment(trimmed, null, now, now, pointer_x, pointer_y, bound_box_id);
        try host.publishWhiteboardLocked(asr_url);
    }

    const outcome = try codrawInternal(host, alloc, effective_instruction, full_prototype, pointer_x, pointer_y, bound_box_id, asr_url);
    defer alloc.free(outcome.reply);

    host.mutex.lockUncancelable(io_mod.getIo());
    defer host.mutex.unlock(io_mod.getIo());
    const board_json = try host.whiteboard.exportJson(alloc, asr_url);
    defer alloc.free(board_json);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"reply\":");
    try std.json.Stringify.value(outcome.reply, .{}, w);
    try w.print(",\"applied\":{d},\"skipped_pinned\":{d},\"whiteboard\":", .{ outcome.applied, outcome.skipped_pinned });
    try w.writeAll(board_json);
    try w.writeByte('}');
    return out.toOwnedSlice();
}

const CodrawOutcome = struct {
    reply: []u8,
    applied: usize,
    skipped_pinned: usize,
};

fn codrawInternal(
    host: *SessionHost,
    alloc: Allocator,
    instruction: []const u8,
    full_prototype: bool,
    pointer_x: ?f32,
    pointer_y: ?f32,
    bound_box_id: ?[]const u8,
    asr_url: ?[]const u8,
) !CodrawOutcome {
    var binding = host.environment.bind();
    defer binding.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Mark agent cursor as thinking and publish immediately so UI animates.
    const board_json = blk: {
        host.mutex.lockUncancelable(io_mod.getIo());
        defer host.mutex.unlock(io_mod.getIo());
        host.whiteboard.agent_cursor.visible = true;
        host.whiteboard.agent_cursor.status = .thinking;
        if (pointer_x) |px| host.whiteboard.agent_cursor.target_x = px + 36.0;
        if (pointer_y) |py| host.whiteboard.agent_cursor.target_y = py + 24.0;
        try host.whiteboard.agent_cursor.setLabel(host.whiteboard.alloc, "Thinking...");
        host.whiteboard.agent_cursor.updated_ms = io_mod.milliTimestamp();
        try host.publishWhiteboardLocked(asr_url);
        break :blk try host.whiteboard.exportJson(a, asr_url);
    };

    // 2. Snapshot the active session model route without holding locks across HTTP I/O.
    var route: side_agent.Route = undefined;
    var session_id: []const u8 = "";
    var workspace_root: []const u8 = "";
    {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        const active = host.state() orelse return error.SessionNotFound;
        session_id = try a.dupe(u8, active.session_id);
        workspace_root = try a.dupe(u8, active.workspace_root);
        route = try side_agent.Route.init(alloc, .{
            .stream_provider = host.runtime.cfg.provider_set.select(active.provider).agent_stream_or_unavailable(),
            .model = active.model,
            .api_key = active.api_key,
            .account_id = active.account_id,
            .credential_source = active.credential_source,
            .capabilities = try command_runtime.resolveCapabilitiesPublic(host, a, active.model),
        });
    }
    defer route.deinit(alloc);

    errdefer {
        host.mutex.lockUncancelable(io_mod.getIo());
        defer host.mutex.unlock(io_mod.getIo());
        host.whiteboard.agent_cursor.status = .idle;
        host.whiteboard.agent_cursor.setLabel(host.whiteboard.alloc, "") catch {};
        host.publishWhiteboardLocked(asr_url) catch {};
    }

    // 3. Call active conversation model to plan whiteboard ops.
    var plan = try whiteboard_mod.codraw.run(alloc, .{
        .board_json = board_json,
        .instruction = instruction,
        .full_prototype = full_prototype,
        .pointer_x = pointer_x,
        .pointer_y = pointer_y,
        .bound_box_id = bound_box_id,
        .workspace_root = workspace_root,
        .route = .{
            .stream_provider = route.stream_provider,
            .model = route.model,
            .api_key = route.api_key,
            .account_id = route.account_id,
            .credential_source = route.credential_source,
            .provider_options = route.provider_options,
            .capabilities = route.capabilities,
        },
        .cancel_flag = &host.query_cancel,
        .telemetry_ctx = .{ .session_id = session_id },
        .session_id = session_id,
    });
    defer plan.deinit(alloc);

    var parsed_ops = try std.json.parseFromSlice(std.json.Value, a, plan.ops_json, .{});
    defer parsed_ops.deinit();
    const ops_slice = if (parsed_ops.value == .array) parsed_ops.value.array.items else &.{};

    // 4. Apply ops atomically (respecting pinned boxes) and move agent cursor to the touched target.
    const now = io_mod.milliTimestamp();
    host.mutex.lockUncancelable(io_mod.getIo());
    defer host.mutex.unlock(io_mod.getIo());
    const stats = try host.whiteboard.applyOps(ops_slice, .agent, now);
    try host.whiteboard.setLastReply(plan.reply);
    host.whiteboard.agent_cursor.visible = true;
    host.whiteboard.agent_cursor.status = if (stats.applied > 0) .drawing else .idle;
    if (stats.last_box_center) |pt| {
        host.whiteboard.agent_cursor.x = host.whiteboard.agent_cursor.target_x;
        host.whiteboard.agent_cursor.y = host.whiteboard.agent_cursor.target_y;
        host.whiteboard.agent_cursor.target_x = pt[0];
        host.whiteboard.agent_cursor.target_y = pt[1];
    }
    try host.whiteboard.agent_cursor.setActiveBox(host.whiteboard.alloc, stats.last_box_id);
    try host.whiteboard.agent_cursor.setLabel(host.whiteboard.alloc, plan.cursor_label);
    host.whiteboard.agent_cursor.updated_ms = now;
    try host.publishWhiteboardLocked(asr_url);

    return .{
        .reply = try alloc.dupe(u8, plan.reply),
        .applied = stats.applied,
        .skipped_pinned = stats.skipped_pinned,
    };
}

/// Render the annotated blueprint PNG, compile the Spatial Engineering Brief,
/// store the PNG in the session blob store, and submit a real coding turn!
pub fn implement(host: *SessionHost, alloc: Allocator, params: std.json.Value) ![]u8 {
    const instruction = optStr(params, "instruction");
    const theme = if (optStr(params, "theme")) |t| visual_raster.Theme.parse(t) orelse .light else .light;

    var png_bytes: []u8 = undefined;
    var brief: []u8 = undefined;
    {
        host.mutex.lockUncancelable(io_mod.getIo());
        defer host.mutex.unlock(io_mod.getIo());
        png_bytes = try whiteboard_mod.raster.renderBlueprintPng(
            alloc,
            &host.whiteboard,
            whiteboard_mod.raster.default_png_width,
            whiteboard_mod.raster.default_png_height,
            theme,
        );
        errdefer alloc.free(png_bytes);
        brief = try host.whiteboard.compileEngineeringBrief(alloc, instruction);
    }
    defer alloc.free(png_bytes);
    defer alloc.free(brief);

    var blob_id: ?[]u8 = null;
    defer if (blob_id) |b| alloc.free(b);
    if (host.blobs) |blobs| {
        const entity_id = try std.fmt.allocPrint(alloc, "whiteboard-rev-{d}", .{host.whiteboard.rev});
        defer alloc.free(entity_id);
        const ref = try blobs.importBytesForOwner(.{
            .session_id = host.id(),
            .entity_id = entity_id,
            .lifetime = .durable,
        }, "image/png", "whiteboard-blueprint.png", png_bytes);
        blob_id = try alloc.dupe(u8, ref.blob_id);
    }

    const encoded_png = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(png_bytes.len));
    defer alloc.free(encoded_png);
    _ = std.base64.standard.Encoder.encode(encoded_png, png_bytes);

    var blocks: std.Io.Writer.Allocating = .init(alloc);
    defer blocks.deinit();
    try blocks.writer.writeByte('[');
    try std.json.Stringify.value(.{ .type = "text", .text = brief }, .{}, &blocks.writer);
    try blocks.writer.writeByte(',');
    try std.json.Stringify.value(.{ .type = "image", .mimeType = "image/png", .data = encoded_png }, .{}, &blocks.writer);
    try blocks.writer.writeByte(']');

    try host.pollCommands();
    const turn_id = blk: {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        break :blk try alloc.dupe(u8, try host.submitBlocksLocked(blocks.written()));
    };
    defer alloc.free(turn_id);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(.{
        .turn_id = turn_id,
        .blob_id = blob_id,
        .brief = brief,
    }, .{ .emit_null_optional_fields = false }, &out.writer);
    return out.toOwnedSlice();
}

fn wrapResult(alloc: Allocator, board_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{{\"whiteboard\":{s}}}", .{board_json});
}

fn optStr(val: std.json.Value, key: []const u8) ?[]const u8 {
    if (val != .object) return null;
    const f = val.object.get(key) orelse return null;
    return if (f == .string) f.string else null;
}

fn optBool(val: std.json.Value, key: []const u8) ?bool {
    if (val != .object) return null;
    const f = val.object.get(key) orelse return null;
    return if (f == .bool) f.bool else null;
}

fn optNum(val: std.json.Value, key: []const u8) ?f32 {
    if (val != .object) return null;
    const f = val.object.get(key) orelse return null;
    return switch (f) {
        .float => |n| @floatCast(n),
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}
