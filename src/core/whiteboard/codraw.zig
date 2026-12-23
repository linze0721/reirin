//! Prototype Co-Drawer: turns rough wireframe boxes, freehand sketch strokes,
//! laser pointer position, and spoken voice instructions into realized high-fidelity
//! interactive UI components inside the Artboard using the active conversation model.

const std = @import("std");
const state = @import("state.zig");
const side_agent = @import("../agent/side_agent.zig");
const types = @import("../shared/types.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const Allocator = std.mem.Allocator;

pub const system_instructions =
    \\You are Reirin's live UI Prototype Co-Drawer (like tldraw Make Real / Figma AI).
    \\You collaborate on a real Product Screen Artboard (Desktop 1120x680 or Mobile 390x760).
    \\Users draw rough wireframe boxes, circle areas with a pen, point with a laser, and speak what the UI should look like.
    \\Your job is to REALIZE those wireframe boxes into rich, authentic, high-fidelity UI components with realistic copy, metrics, nav items, cards, forms, tables, and charts (never Lorem Ipsum).
    \\
    \\Respond ONLY with a single JSON object (no prose outside JSON):
    \\{
    \\  "reply": "Short natural confirmation in the user's language",
    \\  "cursor_label": "2-4 words describing what your cursor is building",
    \\  "ops": [
    \\    {
    \\      "op": "upsert_box",
    \\      "id": "existing_or_new_id",
    \\      "title": "Section Title",
    \\      "fidelity": "realized",
    \\      "ui_kind": "navbar|sidebar|hero|kpi_row|card_grid|chart|form|table|chat|modal",
    \\      "x": 16, "y": 16, "w": 1088, "h": 56,
    \\      "ui_spec": { ... }
    \\    }
    \\  ]
    \\}
    \\
    \\Supported `ui_kind` + `ui_spec` shapes (use the richest fitting one):
    \\- `navbar`: {"brand":"AppName","tabs":["Overview","Projects","Team"],"active_tab":0,"search":"Search...","cta":"New Item"}
    \\- `sidebar`: {"brand":"Workspace","items":["Inbox","Dashboard","Analytics","Settings"],"active":1,"footer":"Alex · Pro"}
    \\- `hero`: {"eyebrow":"NEW RELEASE","heading":"Headline","subtitle":"Subcopy","primary_cta":"Get Started","secondary_cta":"Live Demo"}
    \\- `kpi_row`: {"items":[{"label":"MRR","value":"$48.2k","delta":"+18%","tone":"good"},{"label":"Active Users","value":"12,480","delta":"+6.4%","tone":"good"},{"label":"Latency","value":"42ms","delta":"-12%","tone":"accent"}]}
    \\- `card_grid`: {"columns":3,"cards":[{"title":"Card 1","subtitle":"Description","tag":"Active","cta":"Open"}]}
    \\- `chart`: {"kind":"line|bar","subtitle":"Last 7 days","points":[{"x":"Mon","y":24},{"x":"Tue","y":38},{"x":"Wed","y":31},{"x":"Thu","y":52},{"x":"Fri","y":64}]}
    \\- `form`: {"subtitle":"Sign in to continue","fields":[{"label":"Email","placeholder":"name@company.com"},{"label":"Password","placeholder":"••••••••"}],"submit":"Continue","secondary":"Forgot password?"}
    \\- `table`: {"columns":["Name","Owner","Status","Updated"],"rows":[["Billing API","Mia","Live","2m ago"],["Auth Flow","Leo","Review","18m ago"]]}
    \\- `chat`: {"messages":[{"role":"user","text":"Show revenue breakdown"},{"role":"assistant","text":"Revenue grew 18% this week driven by enterprise renewals."}],"placeholder":"Ask anything..."}
    \\- `modal`: {"subtitle":"Confirm action","body":"Details here","confirm":"Confirm","cancel":"Cancel"}
    \\
    \\Rules:
    \\1. Reuse existing user-drawn box `id`s whenever the user points at or describes an existing wireframe box! Keep pinned box coordinates intact.
    \\2. Keep every region cleanly aligned inside the Artboard bounds with tidy 12-16px gutters and zero sloppy overlaps.
    \\3. When `full_prototype` is requested, realize EVERY wireframe box on the Artboard into a cohesive, production-grade UI screen AND add `{"op":"set_artboard","mode":"prototype","show_annotations":false}`.
;

pub const CodrawPlan = struct {
    reply: []u8,
    cursor_label: []u8,
    ops_json: []u8,

    pub fn deinit(self: *CodrawPlan, alloc: Allocator) void {
        alloc.free(self.reply);
        alloc.free(self.cursor_label);
        alloc.free(self.ops_json);
        self.* = undefined;
    }
};

pub const CodrawRequest = struct {
    board_json: []const u8,
    instruction: []const u8,
    full_prototype: bool = false,
    pointer_x: ?f32 = null,
    pointer_y: ?f32 = null,
    bound_box_id: ?[]const u8 = null,
    workspace_root: []const u8 = "",
    route: side_agent.RouteSpec,
    cancel_flag: *std.atomic.Value(bool),
    telemetry_ctx: telemetry.Context = .{},
    session_id: ?[]const u8 = null,
};

pub fn buildUserPrompt(
    alloc: Allocator,
    board_json: []const u8,
    instruction: []const u8,
    full_prototype: bool,
    pointer_x: ?f32,
    pointer_y: ?f32,
    bound_box_id: ?[]const u8,
    workspace_root: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    if (workspace_root.len > 0) {
        try w.print("Project workspace: {s}\n", .{workspace_root});
    }
    if (full_prototype) {
        try w.writeAll("MODE: FULL PROTOTYPE RENDER — convert ALL rough wireframe boxes & hand-drawn sketches into a complete, cohesive, high-fidelity interactive screen and set artboard mode to \"prototype\".\n");
    }
    if (pointer_x != null and pointer_y != null) {
        try w.print("User pointer at: ({d:.0}, {d:.0})", .{ pointer_x.?, pointer_y.? });
        if (bound_box_id) |bid| try w.print(" inside region `{s}`", .{bid});
        try w.writeByte('\n');
    } else if (bound_box_id) |bid| {
        try w.print("User focused region: `{s}`\n", .{bid});
    }
    try w.print("User instruction: {s}\n\nCurrent Prototype Canvas JSON:\n{s}\n", .{ instruction, board_json });
    return out.toOwnedSlice();
}

pub fn parsePlan(alloc: Allocator, raw: []const u8) !CodrawPlan {
    const json_slice = extractJsonObject(raw) orelse return error.InvalidCodrawResponse;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_slice, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidCodrawResponse;

    const reply_val = parsed.value.object.get("reply");
    const reply = try alloc.dupe(u8, if (reply_val != null and reply_val.? == .string) reply_val.?.string else "Updated prototype");
    errdefer alloc.free(reply);

    const label_val = parsed.value.object.get("cursor_label");
    const cursor_label = try alloc.dupe(u8, if (label_val != null and label_val.? == .string and label_val.?.string.len > 0) label_val.?.string else "Designing UI");
    errdefer alloc.free(cursor_label);

    const ops_val = parsed.value.object.get("ops");
    const ops_json = if (ops_val != null and ops_val.? == .array)
        try std.json.Stringify.valueAlloc(alloc, ops_val.?, .{})
    else
        try alloc.dupe(u8, "[]");

    return .{
        .reply = reply,
        .cursor_label = cursor_label,
        .ops_json = ops_json,
    };
}

fn extractJsonObject(raw: []const u8) ?[]const u8 {
    const start = std.mem.findScalar(u8, raw, '{') orelse return null;
    const end = std.mem.findScalarLast(u8, raw, '}') orelse return null;
    if (end < start) return null;
    return raw[start .. end + 1];
}

pub fn run(alloc: Allocator, req: CodrawRequest) !CodrawPlan {
    const user_prompt = try buildUserPrompt(
        alloc,
        req.board_json,
        req.instruction,
        req.full_prototype,
        req.pointer_x,
        req.pointer_y,
        req.bound_box_id,
        req.workspace_root,
    );
    defer alloc.free(user_prompt);

    var route = try side_agent.Route.init(alloc, req.route);
    defer route.deinit(alloc);

    const messages = [_]types.ChatMessage{.{ .role = .user, .content = user_prompt }};
    const content = try side_agent.complete(alloc, &route, &messages, .{
        .instructions = system_instructions,
        .cancel_flag = req.cancel_flag,
        .timeout_ms = 60_000,
        .ledger = null,
        .origin = .general,
        .telemetry_ctx = req.telemetry_ctx,
        .session_id = req.session_id,
        .json_object = true,
    });
    defer if (content) |text| alloc.free(text);
    if (req.cancel_flag.load(.acquire)) return error.Cancelled;
    const raw = content orelse return error.EmptyCodrawResponse;
    return parsePlan(alloc, raw);
}

const testing = std.testing;

test "whiteboard codraw parses realized UI component plan onto store" {
    const alloc = testing.allocator;
    const model_output =
        \\```json
        \\{
        \\  "reply": "已把右上角画成指标卡片栏。",
        \\  "cursor_label": "绘制指标卡片",
        \\  "ops": [
        \\    {"op": "upsert_box", "id": "kpi", "title": "Core Metrics", "fidelity": "realized", "ui_kind": "kpi_row", "x": 240, "y": 80, "w": 840, "h": 120, "ui_spec": {"items":[{"label":"DAU","value":"18.4k","delta":"+14%","tone":"good"}]}}
        \\  ]
        \\}
        \\```
    ;
    var plan = try parsePlan(alloc, model_output);
    defer plan.deinit(alloc);
    try testing.expectEqualStrings("已把右上角画成指标卡片栏。", plan.reply);

    var parsed_ops = try std.json.parseFromSlice(std.json.Value, alloc, plan.ops_json, .{});
    defer parsed_ops.deinit();

    var store = state.WhiteboardStore.init(alloc);
    defer store.deinit();
    const stats = try store.applyOps(parsed_ops.value.array.items, .agent, 500);
    try testing.expectEqual(@as(usize, 1), stats.applied);
    try testing.expectEqual(state.UiKind.kpi_row, store.findBox("kpi").?.ui_kind);
    try testing.expectEqual(state.Fidelity.realized, store.findBox("kpi").?.fidelity);
}
