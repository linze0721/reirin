//! Daemon-client terminal input: byte demux, composer editing, gestures,
//! completion queries, client image uploads, and the frozen submit outbox.
//! Product decisions stay in the daemon; this module only edits the local
//! composer and sends semantic requests through the controller.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../core/shared/io.zig");
const types = @import("../core/shared/types.zig");
const i18n = @import("../core/i18n/i18n.zig");
const app_input_messages = @import("../core/i18n/messages/app_input.zig");
const app_settings_messages = @import("../core/i18n/messages/app_settings.zig");
const app_commands_messages = @import("../core/i18n/messages/app_commands.zig");
const input_action = @import("../core/input/input_action.zig");
const input_reset = @import("../core/input/input_reset.zig");
const input_limit_rejection = @import("../core/input/input_limit_rejection.zig");
const gesture_state = @import("../core/input/gesture_state.zig");
const paste_framing = @import("../core/input/paste_framing.zig");
const pasted_blocks = @import("../core/input/pasted_blocks.zig");
const text_scalar = @import("../core/input/text_scalar.zig");
const composer_history = @import("../core/input/composer_history.zig");
const composer_stash = @import("../core/input/composer_stash.zig");
const composer_insertion = @import("../core/input/composer_insertion.zig");
const file_picker_path = @import("../core/input/file_picker_path.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const image_commands = @import("../core/images/image_commands.zig");
const native_host = @import("../core/hosts/native.zig");
const js_host_clipboard = @import("../core/hosts/js_host_clipboard.zig");
const runtime_profile = @import("../core/hosts/runtime_profile.zig");
const host = @import("../core/hosts/host.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const trace_report = @import("../core/workspace/trace_report.zig");
const file_index = @import("../core/workspace/file_index.zig");
const command_specs = @import("../core/slash_commands/command_specs.zig");
const builtin_commands = @import("../builtins/commands.zig");
const skill_contract = @import("../core/skills/skill_contract.zig");
const app_render_messages = @import("../core/i18n/messages/app_render.zig");
const render_input = @import("footer/render_input.zig");
const editor_state = @import("../core/input/editor_state.zig");
const registered_entities = @import("../core/input/registered_entities.zig");
const draft_merge = @import("../core/input/draft_merge.zig");
const ui_input = @import("input/runtime.zig");
const shell_runtime = @import("shell_runtime.zig");
const cursor_probe = @import("terminal/cursor_probe.zig");
const ui_render = @import("render.zig");
const daemon_render = @import("daemon_render.zig");
const daemon_surfaces = @import("daemon_surfaces.zig");
const picker_presentation = @import("footer/picker_presentation.zig");
const selection_motion = @import("footer/selection_motion.zig");
const tsp_bridge = @import("tsp/app_bridge.zig");
const skill_runtime = @import("../core/skills/skill_runtime.zig");
const daemon_catalogs = @import("daemon_catalogs.zig");
const daemon_catalog_provider = @import("daemon_catalog_provider.zig");
const skill_catalog = @import("daemon_catalog_mcp_skills.zig");
const skills_menu_presentation = @import("footer/skills_menu_presentation.zig");
const list_window = @import("../core/shared/list_window.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Matches the old terminal decoder Escape timeout.
pub const input_escape_timeout_ms: i64 = 30;
/// Default and maximum `_reirin/history/list` limit.
pub const max_prompt_history: usize = 100;
pub const input_limits = paste_framing.default_input_limits;
/// Raw bytes per `_reirin/blob/chunk`; base64 framing stays far below 16 MiB.
pub const blob_chunk_bytes: usize = 4 * 1024 * 1024;
/// Trace download window per `_reirin/blob/get`.
pub const blob_get_bytes: usize = 4 * 1024 * 1024;
pub const completion_limit: usize = 50;

/// Wire `BlobRef`. Strings borrow Input-owned metadata.
pub const Attachment = struct {
    blob_id: []const u8,
    mime_type: []const u8,
    size: u64,
    name: ?[]const u8 = null,
    source_path: ?[]const u8 = null,
    /// Authoritative UTF-8 byte range in the projected draft text.
    span: struct { start: usize, end: usize },

    pub fn jsonStringify(self: Attachment, writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("blob_id");
        try writer.write(self.blob_id);
        try writer.objectField("mime_type");
        try writer.write(self.mime_type);
        try writer.objectField("size");
        try writer.write(self.size);
        if (self.name) |name| {
            try writer.objectField("name");
            try writer.write(name);
        }
        if (self.source_path) |path| {
            try writer.objectField("source_path");
            try writer.write(path);
        }
        try writer.objectField("span");
        try writer.write(self.span);
        try writer.endObject();
    }
};

/// Wire Draft.skill_tokens. Strings borrow the registered composer tokens;
/// callers own only the returned projection array.
pub const SkillToken = struct {
    start: u32,
    end: u32,
    name: []const u8,
    path: []const u8,
    display_source: ?skill_contract.SkillSource = null,
    owns_trailing_separator: bool = false,
};

/// Execution authority for explicitly chosen duplicate-name skill locations.
pub const SkillPath = struct { name: []const u8, path: []const u8 };

pub const SubmitIntentMode = enum { prompt, background, steer, follow_up };

/// Client-side upload/availability of one composer image.
const BlobStatus = enum { uploading, ready, unavailable };

/// Blob metadata for one composer image, keyed by the local image id.
const Blob = struct {
    image_id: usize,
    status: BlobStatus = .uploading,
    blob_id: ?[]u8 = null,
    mime_type: []u8,
    name: ?[]u8 = null,
    source_path: ?[]u8 = null,
    size: u64,
    /// Upload bytes; released once the final chunk is acknowledged.
    bytes: ?[]u8 = null,
    sha256_hex: [64]u8 = undefined,
    offset: u64 = 0,
    request: ?u64 = null,

    fn deinit(self: *Blob, alloc: Allocator) void {
        if (self.blob_id) |id| alloc.free(id);
        alloc.free(self.mime_type);
        if (self.name) |name| alloc.free(name);
        if (self.source_path) |path| alloc.free(path);
        if (self.bytes) |bytes| {
            std.crypto.secureZero(u8, bytes);
            alloc.free(bytes);
        }
        self.* = undefined;
    }

    fn clone(self: *const Blob, alloc: Allocator, image_id: usize) !Blob {
        const mime = try alloc.dupe(u8, self.mime_type);
        errdefer alloc.free(mime);
        const name = if (self.name) |value| try alloc.dupe(u8, value) else null;
        errdefer if (name) |value| alloc.free(value);
        const blob_id = if (self.blob_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (blob_id) |value| alloc.free(value);
        const source_path = if (self.source_path) |value| try alloc.dupe(u8, value) else null;
        errdefer if (source_path) |value| alloc.free(value);
        const bytes = if (self.bytes) |value| try alloc.dupe(u8, value) else null;
        return .{
            .image_id = image_id,
            .status = self.status,
            .blob_id = blob_id,
            .mime_type = mime,
            .name = name,
            .source_path = source_path,
            .size = self.size,
            .bytes = bytes,
            .sha256_hex = self.sha256_hex,
            .offset = self.offset,
            .request = null,
        };
    }
};

/// One composer frozen at an explicit submit keypress. Restored only to call
/// `App.submit(mode)` once every upload it references is ready.
const FrozenComposer = struct {
    stash: composer_stash.State,
    images: std.ArrayList(types.ImageAttachment) = .empty,
    blobs: std.ArrayList(Blob) = .empty,

    fn deinit(self: *FrozenComposer, alloc: Allocator) void {
        self.stash.deinit(alloc);
        for (self.images.items) |image| types.freeImageAttachment(alloc, image);
        self.images.deinit(alloc);
        for (self.blobs.items) |*blob| blob.deinit(alloc);
        self.blobs.deinit(alloc);
    }

    fn pending_uploads(self: *const FrozenComposer) bool {
        for (self.blobs.items) |blob| if (blob.status == .uploading) return true;
        return false;
    }
};

const RetainedSubmission = struct {
    id: u64,
    composer: FrozenComposer,
};

/// Ordered unsent user intents. A sent mutation is never replayed.
const Intent = union(enum) {
    submit: struct { mode: SubmitIntentMode, composer: FrozenComposer },
    command: []u8,

    fn deinit(self: *Intent, alloc: Allocator) void {
        switch (self.*) {
            .submit => |*submit| submit.composer.deinit(alloc),
            .command => |line| alloc.free(line),
        }
    }
};

const CompletionKind = enum { file, command, skill, model };

const CompletionItem = struct {
    label: []u8,
    insert: []u8,
    detail: ?[]u8 = null,
    path: ?[]u8 = null,
    display_source: ?skill_contract.SkillSource = null,
    /// File rows: the host's fuzzy-match byte ranges in `label`, bolded by the picker.
    matched_spans: []const file_index.MatchSpan = &.{},

    fn from_wire(alloc: Allocator, kind: CompletionKind, value: Value) !?CompletionItem {
        const label = string(field(value, "label")) orelse return null;
        const insert = string(field(value, "insert")) orelse return null;
        var path: ?[]const u8 = null;
        var display_source: ?skill_contract.SkillSource = null;
        if (kind == .skill) {
            path = string(field(value, "path")) orelse return null;
            if (path.?.len == 0) return null;
            if (string(field(value, "display_source"))) |source| {
                display_source = std.meta.stringToEnum(skill_contract.SkillSource, source) orelse return null;
            }
        }
        const owned_label = try alloc.dupe(u8, label);
        errdefer alloc.free(owned_label);
        const owned_insert = try alloc.dupe(u8, insert);
        errdefer alloc.free(owned_insert);
        const detail = if (string(field(value, "detail"))) |text| try alloc.dupe(u8, text) else null;
        errdefer if (detail) |text| alloc.free(text);
        const owned_path = if (path) |text| try alloc.dupe(u8, text) else null;
        errdefer if (owned_path) |text| alloc.free(text);
        const spans = if (kind == .file) try matched_spans_from_wire(alloc, field(value, "matched_spans"), label.len) else &.{};
        return .{ .label = owned_label, .insert = owned_insert, .detail = detail, .path = owned_path, .display_source = display_source, .matched_spans = spans };
    }

    /// Ascending in-bounds `{byte_start, byte_end}` ranges; anything else
    /// renders the row unhighlighted rather than slicing out of bounds.
    fn matched_spans_from_wire(alloc: Allocator, value: ?Value, label_len: usize) ![]const file_index.MatchSpan {
        const list = value orelse return &.{};
        if (list != .array or list.array.items.len == 0) return &.{};
        const spans = try alloc.alloc(file_index.MatchSpan, list.array.items.len);
        var previous_end: u64 = 0;
        for (list.array.items, spans) |item, *span| {
            const start = unsigned(field(item, "byte_start")) orelse break;
            const end = unsigned(field(item, "byte_end")) orelse break;
            if (start < previous_end or end <= start or end > label_len) break;
            span.* = .{ .byte_start = @intCast(start), .byte_end = @intCast(end) };
            previous_end = end;
        } else return spans;
        alloc.free(spans);
        return &.{};
    }

    fn bind_skill(self: *const CompletionItem, alloc: Allocator, input: *@import("../core/input/runtime.zig").Runtime, start: usize, end: usize) !editor_state.InsertResult {
        const path = self.path orelse return .inactive;
        if (path.len == 0) return .inactive;
        const inserted_len = input.entities.skillTokenInsertedLen(input.edit_state.input.items, end, self.label);
        if (!input.insertionState().canReplaceRange(start, end, inserted_len, input_limits.composer_bytes)) return .limit_exceeded;
        try input.skillBindingState().bindSkillToken(alloc, start, end, self.label, path, self.display_source);
        if (self.display_source != null) input.entities.markSkillPathSelected(start);
        return .inserted;
    }

    fn deinit(self: *CompletionItem, alloc: Allocator) void {
        alloc.free(self.label);
        alloc.free(self.insert);
        if (self.detail) |detail| alloc.free(detail);
        if (self.path) |path| alloc.free(path);
        if (self.matched_spans.len != 0) alloc.free(self.matched_spans);
    }
};

const Completion = struct {
    kind: CompletionKind,
    /// Token including its `@`, `/`, `$` prefix.
    query: []u8,
    start: usize,
    end: usize,
    generation: u64,
    request: ?u64 = null,
    loaded: bool = false,
    failed: bool = false,
    selection_missing: bool = false,
    refresh_index: bool = false,
    refresh_after_ms: ?i64 = null,
    source_generation: ?u64 = null,
    source_count: ?u64 = null,
    directory: bool = false,
    index: usize = 0,
    items: std.ArrayList(CompletionItem) = .empty,
    /// Footer projections borrowing `items` strings.
    labels: std.ArrayList([]const u8) = .empty,
    file_rows: std.ArrayList(file_index.SearchResult) = .empty,

    fn deinit(self: *Completion, alloc: Allocator) void {
        alloc.free(self.query);
        for (self.items.items) |*item| item.deinit(alloc);
        self.items.deinit(alloc);
        self.labels.deinit(alloc);
        self.file_rows.deinit(alloc);
    }
};

/// Inline `$` skills menu selection over the cached host catalog; the
/// composer bytes between `$` and the cursor are its query.
const SkillMention = struct {
    source_filter: skill_runtime.SkillMenuSourceFilter = .all,
    selected_index: usize = 0,
    window_start: usize = 0,
    query_hash: ?u64 = null,
};

const SlashCommand = struct {
    name: []u8,
    aliases: [][]u8,
    args: []u8,
    description: []u8,
    category: []u8,
    help: []u8,

    fn deinit(self: *SlashCommand, alloc: Allocator) void {
        alloc.free(self.name);
        for (self.aliases) |alias| alloc.free(alias);
        alloc.free(self.aliases);
        alloc.free(self.args);
        alloc.free(self.description);
        alloc.free(self.category);
        alloc.free(self.help);
    }
};

const TraceDownload = struct {
    blob_id: []u8,
    mime_type: []u8,
    name: ?[]u8,
    size: u64,
    bytes: std.ArrayList(u8) = .empty,
    request: ?u64 = null,

    /// Publishes the finalized payload itself, never a blob id or file reference.
    fn copy(self: *const TraceDownload, destination: host.Clipboard) host.ClipboardError!bool {
        return destination.copy(self.bytes.items);
    }

    fn deinit(self: *TraceDownload, alloc: Allocator) void {
        alloc.free(self.blob_id);
        alloc.free(self.mime_type);
        if (self.name) |name| alloc.free(name);
        std.crypto.secureZero(u8, self.bytes.items);
        self.bytes.deinit(alloc);
    }
};

const RequestKind = union(enum) {
    history_list,
    command_list: i18n.Locale,
    complete: u64,
    suggest: u64,
    cancel: u64,
    retract: u64,
    blob_put: usize,
    blob_chunk: usize,
    trace_get,
    permission_mode,
};

pub const State = struct {
    requests: std.AutoHashMapUnmanaged(u64, RequestKind) = .empty,
    outbox: std.ArrayList(Intent) = .empty,
    /// Originals awaiting a definite admission outcome, keyed by intent identity.
    submitted: std.ArrayList(RetainedSubmission) = .empty,
    /// Blob metadata for images in the live composer.
    blobs: std.ArrayList(Blob) = .empty,
    next_image_id: usize = 1,
    image_snapshot_dir: ?[]u8 = null,
    commands: std.ArrayList(SlashCommand) = .empty,
    command_specs: std.ArrayList(command_specs.SlashSpec) = .empty,
    commands_locale: ?i18n.Locale = null,
    skills_session: ?[]u8 = null,
    skill_mention: SkillMention = .{},
    commands_loaded: bool = false,
    commands_requested: bool = false,
    slash_picker_rows: u16 = 1,
    /// Inline skills menu row budget of the last footer frame, the same
    /// budget the renderer lays the menu out in; navigation scrolls against it.
    skills_picker_budget: u16 = 1,
    history_requested: bool = false,
    /// Effective profile `prompt_history`; off stops local recall recording.
    prompt_history_enabled: bool = true,
    completion: ?Completion = null,
    retained_file_completion: ?Completion = null,
    completion_generation: u64 = 0,
    /// Completion token deferred until the session is attached.
    completion_deferred: bool = false,
    suggest_deferred: bool = false,
    suggest_inflight: ?u64 = null,
    cancel_inflight: ?u64 = null,
    retract_inflight: ?u64 = null,
    /// Mode requested by the newest unanswered Shift+Tab, so repeated presses
    /// cycle from it rather than from a config event that has not arrived.
    permission_mode_pending: ?types.PermissionMode = null,
    trace: ?TraceDownload = null,
    /// Draft fingerprint used to report semantic mutations exactly once.
    fingerprint: u64 = 0,
    file_picker_painted: bool = false,

    pub fn deinit(self: *State, alloc: Allocator) void {
        if (self.skills_session) |session| alloc.free(session);
        self.requests.deinit(alloc);
        for (self.outbox.items) |*intent| intent.deinit(alloc);
        self.outbox.deinit(alloc);
        for (self.submitted.items) |*submission| submission.composer.deinit(alloc);
        self.submitted.deinit(alloc);
        for (self.blobs.items) |*blob| blob.deinit(alloc);
        self.blobs.deinit(alloc);
        for (self.commands.items) |*command| command.deinit(alloc);
        self.commands.deinit(alloc);
        self.command_specs.deinit(alloc);
        if (self.completion) |*completion| completion.deinit(alloc);
        if (self.retained_file_completion) |*completion| completion.deinit(alloc);
        if (self.trace) |*trace| trace.deinit(alloc);
        if (self.image_snapshot_dir) |path| {
            image_attachments.cleanupSnapshotDir(path);
            alloc.free(path);
        }
        self.* = .{};
    }
};

fn field(value: Value, name: []const u8) ?Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn string(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn unsigned(value: ?Value) ?u64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

fn transport_error(err: anyerror) bool {
    return err == error.ClientDisconnected or err == error.OutboundQueueFull or err == error.TooManyRequests;
}

/// OSC52 is a terminal control, not transcript content. Encode in bounded
/// three-byte-aligned chunks so large finalized traces need no extra allocation.
fn write_osc52(writer: *std.Io.Writer, bytes: []const u8) !void {
    try writer.writeAll("\x1b]52;c;");
    var encoded: [4096]u8 = undefined;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = offset + @min(bytes.len - offset, encoded.len / 4 * 3);
        try writer.writeAll(std.base64.standard.Encoder.encode(&encoded, bytes[offset..end]));
        offset = end;
    }
    try writer.writeAll("\x07");
}

fn copy_osc52(_: ?*anyopaque, bytes: []const u8) host.ClipboardError!bool {
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(io_mod.getIo(), &buffer);
    write_osc52(&output.interface, bytes) catch return error.CopyFailed;
    output.interface.flush() catch return error.CopyFailed;
    return true;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const Renderer = daemon_render.Runtime(App);
        const Surfaces = daemon_surfaces.Runtime(App);
        const Catalogs = daemon_catalogs.Runtime(App);
        const Provider = daemon_catalog_provider.Runtime(App);
        const Skills = skill_catalog.Runtime(App);
        const Settings = @import("daemon_catalog_settings.zig").Runtime(App);

        fn app_from(raw: *anyopaque) *App {
            return @ptrCast(@alignCast(raw));
        }

        fn ready(app: *const App) bool {
            return app.attached and app.connection_state == .connected and app.session_id() != null;
        }

        // ── Event-loop callbacks ────────────────────────────────────────

        pub fn loop_next_collected_byte(raw: *anyopaque) ?u8 {
            const app = app_from(raw);
            return app.terminal_input_runtime.takeDeferredTerminalInputByte();
        }

        pub fn loop_handle_byte(raw: *anyopaque, byte: u8) !void {
            const app = app_from(raw);
            if (app.tsp) |*session| {
                switch (try session.feedInputByte(app.alloc, byte)) {
                    .pending => return,
                    .message => |msg_val| {
                        var msg = msg_val;
                        defer msg.deinit(app.alloc);
                        try tsp_bridge.Runtime(App).handleIncomingMessage(app, msg);
                        return;
                    },
                    .forward => |forwarded| {
                        for (forwarded.slice()) |fwd_byte| {
                            try handle_non_tsp_input_byte(app, fwd_byte);
                            if (app.should_exit) return;
                        }
                        return;
                    },
                }
            }
            try handle_non_tsp_input_byte(app, byte);
        }

        fn handle_non_tsp_input_byte(app: *App, byte: u8) !void {
            if (app.terminal_input_runtime.consumeDeferredTerminalInputDispatch()) |source| {
                switch (source) {
                    .cursor_probe => {
                        if (try route_active_paste_transport_byte(app, byte)) return;
                        try handle_cursor_deferred_input_byte(app, byte);
                    },
                    .theme_monitor => {
                        const standalone_escape = app.terminal_input_runtime.terminal_theme_monitor.takeDeferredStandaloneEscape();
                        try handle_after_theme_monitor_byte(app, byte);
                        if (standalone_escape and !app.should_exit) {
                            try flush_terminal_action(app, io_mod.milliTimestamp(), 0);
                        }
                    },
                }
                return;
            }
            switch (ui_input.terminalInputOwner(&app.terminal_input_runtime.terminal_theme_monitor, paste_active(app))) {
                .theme_monitor => return handle_theme_monitor_byte(app, byte),
                .paste => {
                    _ = try route_active_paste_transport_byte(app, byte);
                    return;
                },
                .reirin_input => {},
            }
            if (app.terminal_input_runtime.terminal_theme_monitor.enabled) return handle_theme_monitor_byte(app, byte);
            try handle_after_theme_monitor_byte(app, byte);
        }

        pub fn loop_settle_delivery_epoch(raw: *anyopaque) !void {
            const app = app_from(raw);
            if (!paste_active(app)) return;
            defer if (!paste_active(app)) {
                shell_runtime.resumeResizeCursorProbeAfterPaste(&app.terminal_input_runtime.terminal_cursor_probe, io_mod.milliTimestamp());
            };
            try settle_paste(app);
        }

        fn paste_active(app: *const App) bool {
            return app.input_runtime.paste.active();
        }

        fn handle_theme_monitor_byte(app: *App, byte: u8) anyerror!void {
            switch (app.terminal_input_runtime.terminal_theme_monitor.feed(byte, io_mod.milliTimestamp())) {
                .pending, .consumed => {},
                .forward => |forwarded| for (forwarded.slice()) |forwarded_byte| {
                    try handle_after_theme_monitor_byte(app, forwarded_byte);
                    if (app.should_exit) return;
                },
            }
        }

        fn handle_cursor_deferred_input_byte(app: *App, byte: u8) anyerror!void {
            const probe = &app.terminal_input_runtime.native_clear_probe;
            if (probe.active()) {
                if (probe.canRetainBytes(1)) return probe.retainBytes(app.alloc, &.{byte});
                _ = app.terminal_input_runtime.terminal_cursor_probe.expire(io_mod.milliTimestamp());
                probe.disable(true);
                try finish_native_clear_probe(app, false);
            }
            try handle_terminal_byte(app, byte);
        }

        fn handle_after_theme_monitor_byte(app: *App, byte: u8) anyerror!void {
            if (try route_active_paste_transport_byte(app, byte)) return;
            const cursor = &app.terminal_input_runtime.terminal_cursor_probe;
            if (!cursor.interceptsInput()) {
                if (try begin_native_clear_probe(app, byte)) return;
                return handle_terminal_byte(app, byte);
            }
            if (app.terminal_input_runtime.native_clear_probe.active()) return handle_native_clear_probe_input(app, byte);
            cursor.noteInputActivity(io_mod.milliTimestamp());
            switch (cursor.feed(byte)) {
                .pending => {},
                .position => |position| shell_runtime.completeResizeCursorProbe(&app.shell, position),
                .late_response => {
                    if (app.terminal_input_runtime.native_clear_probe.awaitingLateResponse()) {
                        app.terminal_input_runtime.native_clear_probe.finishLateResponse();
                    }
                },
                .forward => |forwarded| for (forwarded.slice()) |forwarded_byte| {
                    try handle_terminal_byte(app, forwarded_byte);
                    if (app.should_exit) return;
                },
            }
        }

        // ── Native clear probe (old main 3311-3487) ─────────────────────

        fn native_clear_probe_eligible(app: *App, byte: u8) bool {
            if (byte < 32 or byte == 127) return false;
            if (app.environment.get("TMUX") != null) return false;
            if (app.terminal.alternate_screen_owner != .none) return false;
            const runtime = &app.terminal_input_runtime;
            if (runtime.native_clear_probe.disabled() or
                runtime.native_clear_probe.active() or
                paste_active(app) or
                runtime.hasPendingTerminalAction() or
                Surfaces.active(app) or
                !app.shell.has_committed_frame or
                !app.shell.footer_viewport.has_frame or
                app.shell.footer_viewport.cursor.row == 0 or
                app.shell.layout.cols < cursor_probe.confirmation_tag_column or
                !shell_runtime.resizeLifecycleIdle(&app.shell) or
                app.resize_pending() or
                !runtime.terminal_cursor_probe.canBegin())
            {
                return false;
            }
            return true;
        }

        fn replay_native_clear_probe_input(app: *App) anyerror!void {
            const probe = &app.terminal_input_runtime.native_clear_probe;
            const retained = probe.settle();
            defer probe.clearSettledInput();
            for (retained) |retained_byte| {
                try handle_terminal_byte(app, retained_byte);
                if (app.should_exit) return;
            }
            try loop_settle_delivery_epoch(app);
        }

        fn finish_native_clear_probe(app: *App, reset: bool) anyerror!void {
            if (reset) _ = try Renderer.reset_visual_epoch(app, .native_clear_probe);
            try replay_native_clear_probe_input(app);
        }

        fn retain_deferred_native_clear_probe_input(app: *App) anyerror!bool {
            const runtime = &app.terminal_input_runtime;
            while (runtime.terminal_cursor_probe.takeDeferredByte()) |deferred| {
                if (!runtime.native_clear_probe.canRetainBytes(1)) {
                    _ = runtime.terminal_cursor_probe.consumeDeferredInputDispatch();
                    try finish_native_clear_probe(app, false);
                    try handle_terminal_byte(app, deferred);
                    while (runtime.terminal_cursor_probe.takeDeferredByte()) |remaining| {
                        _ = runtime.terminal_cursor_probe.consumeDeferredInputDispatch();
                        try handle_terminal_byte(app, remaining);
                        if (app.should_exit) break;
                    }
                    return false;
                }
                try runtime.native_clear_probe.retainBytes(app.alloc, &.{deferred});
                _ = runtime.terminal_cursor_probe.consumeDeferredInputDispatch();
            }
            return true;
        }

        fn begin_native_clear_probe(app: *App, byte: u8) anyerror!bool {
            if (!native_clear_probe_eligible(app, byte)) return false;
            const runtime = &app.terminal_input_runtime;
            const expected_row = app.shell.footer_viewport.cursor.row;
            try runtime.native_clear_probe.begin(app.alloc, expected_row, byte);
            runtime.terminal_cursor_probe.begin(.ansi_tagged, io_mod.milliTimestamp() + cursor_probe.response_idle_timeout_ms) catch {
                try replay_native_clear_probe_input(app);
                return true;
            };
            app.terminal.requestResizeCursorPosition(app.shell.stdout_file, .ansi_tagged) catch {
                runtime.terminal_cursor_probe.cancel();
                runtime.native_clear_probe.disable(false);
                try replay_native_clear_probe_input(app);
                return true;
            };
            telemetry.log(.debug, "native_clear", .{}, "native_clear_probe requested expected_row={d}", .{expected_row});
            return true;
        }

        fn handle_native_clear_probe_input(app: *App, byte: u8) anyerror!void {
            const runtime = &app.terminal_input_runtime;
            runtime.terminal_cursor_probe.noteInputActivity(io_mod.milliTimestamp());
            switch (runtime.terminal_cursor_probe.feed(byte)) {
                .pending, .late_response => {},
                .position => |position| {
                    const expected = runtime.native_clear_probe.expectedRow();
                    const reset = position.row != expected;
                    telemetry.log(.debug, "native_clear", .{}, "native_clear_probe {s} expected_row={d} observed_row={d}", .{ if (reset) "mismatch" else "match", expected, position.row });
                    try finish_native_clear_probe(app, reset);
                },
                .forward => |forwarded| {
                    if (runtime.native_clear_probe.canRetainBytes(forwarded.slice().len)) {
                        return runtime.native_clear_probe.retainBytes(app.alloc, forwarded.slice());
                    }
                    _ = runtime.terminal_cursor_probe.expire(io_mod.milliTimestamp());
                    runtime.native_clear_probe.disable(true);
                    if (try retain_deferred_native_clear_probe_input(app)) try finish_native_clear_probe(app, false);
                    for (forwarded.slice()) |forwarded_byte| {
                        try handle_terminal_byte(app, forwarded_byte);
                        if (app.should_exit) return;
                    }
                },
            }
        }

        fn collect_native_clear_probe_facts(app: *App, now_ms: i64) !void {
            const runtime = &app.terminal_input_runtime;
            // Resize and native-clear share the parser. Leave resize-owned
            // deadlines for collectResizeFacts; only native-clear owns held input.
            if (!runtime.native_clear_probe.active() and !runtime.native_clear_probe.awaitingLateResponse()) return;
            switch (runtime.terminal_cursor_probe.poll(now_ms)) {
                .none => {},
                .probe_timed_out => {
                    runtime.native_clear_probe.disable(true);
                    if (!try retain_deferred_native_clear_probe_input(app)) return;
                    try finish_native_clear_probe(app, false);
                },
                .late_window_expired => runtime.native_clear_probe.finishLateResponse(),
            }
        }

        // ── Decode and route ────────────────────────────────────────────

        fn decode_context(app: *App) input_action.TerminalDecodeContext {
            if (paste_active(app)) return .{ .now_ms = 0, .paste_active = true, .cancel_pending = false };
            return .{
                .now_ms = io_mod.milliTimestamp(),
                .paste_active = false,
                .cancel_pending = app.running(),
                .question_freeform_selected = Surfaces.question_freeform_selected(app),
            };
        }

        fn handle_terminal_byte(app: *App, byte: u8) anyerror!void {
            var ingress = app.terminal_input_runtime.decodeTerminalByte(byte, decode_context(app));
            while (true) {
                const replay = try route_ingress(app, ingress) orelse return;
                if (app.should_exit) return;
                ingress = app.terminal_input_runtime.decodeTerminalByte(replay, decode_context(app));
            }
        }

        fn route_active_paste_transport_byte(app: *App, byte: u8) !bool {
            if (!paste_active(app)) return false;
            _ = try route_ingress(app, .{ .event = .{ .paste_byte = byte } });
            return true;
        }

        /// Input event boundary: transport and ordinary request errors become a
        /// localized notice and never unwind the event loop or lose the draft.
        fn route_ingress(app: *App, ingress: input_action.TerminalInputIngress) anyerror!?u8 {
            if (!ingress.has_routing_work()) return null;
            const paste_was_active = paste_active(app);
            defer {
                const paste_is_active = paste_active(app);
                if (!paste_was_active and paste_is_active) {
                    shell_runtime.suspendResizeCursorProbeForPaste(&app.terminal_input_runtime.terminal_cursor_probe);
                } else if (paste_was_active and !paste_is_active) {
                    shell_runtime.resumeResizeCursorProbeAfterPaste(&app.terminal_input_runtime.terminal_cursor_probe, io_mod.milliTimestamp());
                }
            }
            if (ingress.interrupts_pending_text and text_scalar.hasPending(app.input_runtime.text_scalar)) {
                input_reset.resetPendingTextScalarWithTrace(&app.input_runtime.text_scalar, "interrupted_by_non_text_input");
            }
            var replay = ingress.replay_byte_after_routing;
            const event = ingress.event orelse return replay;
            if (event == .paste_byte) {
                // Capture is not a composer edit. In particular, do not hash an
                // already-expanded multi-MiB paste for every byte of the next
                // paste; finish_paste owns the single semantic edit boundary.
                _ = route_event(app, event) catch |err| {
                    try report_error(app, err);
                    return replay;
                };
                return replay;
            }
            const before = fingerprint(app);
            const remapped = route_event(app, event) catch |err| blk: {
                try report_error(app, err);
                break :blk null;
            };
            if (remapped) |byte| replay = byte;
            try after_edit(app, before);
            return replay;
        }

        fn report_error(app: *App, err: anyerror) !void {
            if (err == error.OutOfMemory) return err;
            telemetry.log(.warn, "input", .{}, "input request failed err={s}", .{@errorName(err)});
            try Renderer.notice(app, "warning", app_input_messages.text(app.locale, .request_failed));
        }

        fn route_event(app: *App, event: input_action.TerminalInputEvent) !?u8 {
            switch (event) {
                .paste_byte => |byte| {
                    try consume_paste_byte(app, byte);
                    return null;
                },
                .raw => |raw| {
                    try route_raw(app, raw);
                    return null;
                },
                .action => |decoded| return route_action(app, decoded),
            }
        }

        fn route_raw(app: *App, raw: input_action.RawTerminalInput) !void {
            const byte = raw.byte;
            if (byte != 3 and byte != 0x1b) disarm_ctrl_c(app, "raw_input");
            if (byte != 0x1b) {
                if (disarm_escape_clear(app)) app.shell.render_requests.request(.footer);
                _ = disarm_escape_interrupt(app);
            }
            if (byte == 26) return app.suspend_to_job_control();
            if (try Surfaces.route_input(app, .{ .raw = raw })) return;
            const previous_focus_cursor = progress_focus_cursor(app);
            if (try Renderer.route_byte(app, byte)) {
                queue_progress_focus_move(app, previous_focus_cursor);
                return;
            }
            if (Surfaces.active(app)) {
                if (byte >= 0x80) try route_surface_text_byte(app, byte);
                return;
            }
            if (byte >= 0x80) return handle_text_byte(app, byte);
            if (try route_completion_control_byte(app, byte)) return;
            try handle_composer_byte(app, byte, raw.composer_shortcut);
        }

        fn progress_focus_cursor(app: *const App) ?u16 {
            const focus = &app.render.progress_focus;
            return if (focus.focused) focus.cursor else null;
        }

        fn queue_progress_focus_move(app: *App, previous: ?u16) void {
            const before = previous orelse return;
            const after = progress_focus_cursor(app) orelse return;
            if (before != after) selection_motion.queueMove(&app.shell.render_requests, .progress_focus);
        }

        fn route_surface_text_byte(app: *App, byte: u8) !void {
            const owner = Surfaces.paste_owner(app);
            const scalar_owner: text_scalar.Owner = switch (owner) {
                .question_freeform => .question_freeform,
                .approval_amendment => .approval_amendment,
                else => {
                    input_reset.resetPendingTextScalarWithTrace(&app.input_runtime.text_scalar, "surface_decision_active");
                    return;
                },
            };
            const transition = text_scalar.advance(app.input_runtime.text_scalar, scalar_owner, byte);
            app.input_runtime.text_scalar = transition.next;
            const scalar = transition.step.scalar orelse return;
            switch (try Surfaces.insert_paste(app, owner, scalar.slice())) {
                .inserted => app.input_runtime.input_limit_rejection = input_limit_rejection.clear(),
                .inactive => {},
                .limit_exceeded => try report_decision_limit(app, scalar_owner, scalar.slice().len),
            }
        }

        fn route_action(app: *App, decoded: @FieldType(input_action.TerminalInputEvent, "action")) !?u8 {
            const action = decoded.action;
            switch (action) {
                .remapped_byte, .paste_start, .paste_end, .ignore => {},
                else => disarm_ctrl_c(app, "semantic_action"),
            }
            switch (action) {
                .remapped_byte, .paste_start, .paste_end, .ignore, .escape => {},
                else => _ = disarm_escape_interrupt(app),
            }
            switch (action) {
                .paste_start => {
                    begin_paste(app);
                    return null;
                },
                .paste_end => return null,
                .remapped_byte => |byte| return byte,
                .submit_follow_up => return 17,
                else => {},
            }
            if (try Surfaces.route_input(app, .{ .action = decoded })) {
                if (action == .escape) {
                    _ = disarm_escape_clear(app);
                    _ = disarm_escape_interrupt(app);
                }
                return null;
            }
            const previous_focus_cursor = progress_focus_cursor(app);
            if (try Renderer.route_action(app, action)) {
                queue_progress_focus_move(app, previous_focus_cursor);
                return null;
            }
            if (Surfaces.active(app)) return null;
            if (action == .escape) {
                const now = io_mod.milliTimestamp();
                expire_escape_clear(app, now);
                try resolve_escape(app, decoded.cancel_pending, now);
                return null;
            }
            if (decoded.composer_shortcut) |shortcut| {
                try route_shortcut(app, shortcut);
                return null;
            }
            switch (action) {
                .history_up, .history_down => try modified_history(app, if (action == .history_up) -1 else 1),
                .cursor_up, .cursor_down => {
                    const delta: i32 = if (action == .cursor_up) -1 else 1;
                    if (!move_completion(app, delta)) try vertical_or_history(app, delta);
                },
                .toggle_permission_mode => if (!cycle_skill_mention(app, -1)) try toggle_permission_mode(app),
                .clear_line => if (draft_has_state(app)) try clear_draft_state(app, "clear_line"),
                // Reached only while no surface owns input; the open pickers
                // handle their own repeat (Ctrl+P closes, Cmd+R switches scope).
                .open_model_catalog => _ = try Settings.open_shortcut(app),
                .open_all_sessions => _ = try Catalogs.open(app, "all_sessions"),
                else => {},
            }
            app.shell.render_requests.request(.footer);
            return null;
        }

        // ── Composer bytes (old app_input_dispatch.handleComposerByte) ──

        fn handle_composer_byte(app: *App, byte: u8, shortcut: ?input_action.ShortcutAction) !void {
            if (byte == 2 and app.running()) return submit_background(app);
            switch (byte) {
                3 => try handle_ctrl_c(app),
                4 => try handle_ctrl_d(app),
                '\t' => try handle_tab(app),
                22 => try attach_clipboard_image(app, false),
                18 => try request_suggestion(app),
                24 => {},
                daemon_surfaces.visual_toggle_byte => try Surfaces.open_visual_viewer(app, null),
                19 => try submit(app, ordinary_submit_mode(app)),
                17 => try submit(app, .follow_up),
                '\r' => try handle_enter(app),
                else => {
                    if (shortcut) |action| return route_shortcut(app, action);
                    if (byte >= 32 and byte != 127) try insert_composer(app, &.{byte});
                },
            }
        }

        fn ordinary_submit_mode(app: *const App) SubmitIntentMode {
            // Cancellation releases this root's input authority before its
            // worker settles. Preserve running presentation without steering
            // newer input into a root that already rejected further delivery.
            if (!app.running() or app.input.cancel_inflight != null) return .prompt;
            const status = field(app.snapshot() orelse return .prompt, "status") orelse return .steer;
            const phase = string(field(status, "phase")) orelse return .steer;
            return if (std.mem.eql(u8, phase, "cancelling")) .prompt else .steer;
        }

        fn handle_enter(app: *App) !void {
            if (daemon_stopped(app) and !Surfaces.composer_owned(app)) {
                if (is_exit_command(app)) {
                    close_completion(app);
                    return submit(app, .prompt);
                }
                if (comptime @hasField(App, "connection")) app.connection.reconnect();
                app.shell.render_requests.request(.footer);
                return;
            }
            // a provider row canonicalizes `/provider <id>` and submits it
            // without slash acceptance of the `/provider` prefix.
            if (Provider.has_query(app)) {
                if (try Provider.submit(app)) return;
                return submit(app, .prompt);
            }
            if (try submit_skill_mention(app)) return;
            if (try accept_completion(app, true)) return;
            if (try app.input_runtime.lineContinuationState().replaceBackslashBeforeCursorWithNewline(app.alloc)) {
                app.shell.render_requests.request(.footer);
                return;
            }
            const running = app.running();
            if (app.input_runtime.edit_state.input.items.len == 0 and app.pending_images.items.len == 0 and !running) {
                if (suggestion_suffix(app)) |suffix| {
                    const owned = try app.alloc.dupe(u8, suffix);
                    defer app.alloc.free(owned);
                    switch (try app.input_runtime.insertionState().insertSliceBounded(app.alloc, owned, input_limits.composer_bytes, .preserve)) {
                        .inserted => {},
                        .inactive => return,
                        .limit_exceeded => return report_input_limit(app),
                    }
                }
            }
            app.input_runtime.prompt_suggestion.clearRetainingCapacity();
            try submit(app, ordinary_submit_mode(app));
        }

        fn suggestion_suffix(app: *App) ?[]const u8 {
            if (app.input_runtime.prompt_suggestion.items.len > 0) return app.input_runtime.prompt_suggestion.items;
            const suggestion = app.store.suggestion orelse return null;
            return if (suggestion.len > 0) suggestion else null;
        }

        fn insert_composer(app: *App, bytes: []const u8) !void {
            switch (try app.input_runtime.replacementState(&app.pending_images).replaceSelectionOrInsertSliceBounded(app.alloc, bytes, input_limits.composer_bytes, .clear)) {
                .inserted => {
                    app.input_runtime.picker.resetFilePickerIndex();
                    app.shell.render_requests.request(.footer);
                },
                .inactive => {},
                .limit_exceeded => try report_input_limit(app),
            }
        }

        fn handle_text_byte(app: *App, byte: u8) !void {
            const transition = text_scalar.advance(app.input_runtime.text_scalar, .composer, byte);
            app.input_runtime.text_scalar = transition.next;
            const scalar = transition.step.scalar orelse return;
            try insert_composer(app, scalar.slice());
        }

        fn report_input_limit(app: *App) !void {
            app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
            try Renderer.domain_notice(app, "input", .neutral, app_input_messages.text(app.locale, .prompt_limit));
            app.shell.render_requests.request(.footer);
        }

        /// A rejected decision-editor edit: traced every time, the notice once
        /// per owner until an edit lands.
        fn report_decision_limit(app: *App, owner: text_scalar.Owner, attempted_bytes: usize) !void {
            telemetry.log(.debug, "input", .{}, "edit rejected owner={s} bytes={d} boundary=decision_input reason=input_limit", .{ @tagName(owner), attempted_bytes });
            const transition = input_limit_rejection.begin(app.input_runtime.input_limit_rejection, owner);
            app.input_runtime.input_limit_rejection = transition.next;
            if (!transition.should_report) return;
            errdefer app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
            app.shell.render_requests.request(.modal);
            try Renderer.domain_notice(app, "input", .@"error", app_input_messages.text(app.locale, .input_limit));
        }

        fn finish_decision_paste(app: *App, owner: paste_framing.Owner) !void {
            const scalar_owner: text_scalar.Owner = switch (owner) {
                .question_freeform => .question_freeform,
                .approval_amendment => .approval_amendment,
                else => unreachable,
            };
            errdefer |err| app.input_runtime.paste.resetWithTrace(.{ .finalize_failed = .{
                .owner = owner,
                .error_name = @errorName(err),
            } });
            switch (try Surfaces.insert_paste(app, owner, app.input_runtime.paste.buffer.items)) {
                .inserted => {
                    app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
                    app.input_runtime.paste.finishHandled();
                },
                .inactive => app.input_runtime.paste.resetWithTrace(.session_reset),
                .limit_exceeded => {
                    const attempted_bytes = app.input_runtime.paste.buffer.items.len;
                    app.input_runtime.paste.resetWithTrace(.{ .input_limit = owner });
                    try report_decision_limit(app, scalar_owner, attempted_bytes);
                },
            }
        }

        fn route_shortcut(app: *App, action: input_action.ShortcutAction) !void {
            const images = &app.pending_images;
            switch (action) {
                .move => |intent| {
                    switch (intent.kind) {
                        .character_right => if (!intent.extend_selection and app.input_runtime.edit_state.selectionRange() == null and
                            app.input_runtime.edit_state.cursor == app.input_runtime.edit_state.input.items.len)
                        {
                            if (try accept_inline_suggestion(app)) return;
                        },
                        .visual_up, .visual_down, .page_up, .page_down => {
                            const up = intent.kind == .visual_up or intent.kind == .page_up;
                            const page = intent.kind == .page_up or intent.kind == .page_down;
                            const direction: @import("input/visual_layout.zig").Direction = if (up) .up else .down;
                            const delta: i32 = if (up) -1 else 1;
                            const rows = if (page)
                                @import("footer/input_presentation.zig").inputRowLimit(app.shell.layout.content_bottom)
                            else
                                @as(usize, 1);
                            if (!intent.extend_selection and move_completion(app, delta * @as(i32, @intCast(rows)))) {
                                app.input_runtime.vertical_navigation.reset();
                                return;
                            }
                            const scan = if (page)
                                ui_input.scanInputCursorRows(
                                    &app.input_runtime,
                                    direction,
                                    rows,
                                    app.shell.layout.cols,
                                    images.items,
                                )
                            else
                                ui_input.scanInputCursorVertical(
                                    &app.input_runtime,
                                    direction,
                                    app.shell.layout.cols,
                                    images.items,
                                );
                            const moved = app.input_runtime.vertical_navigation.applyTargetWithSelection(
                                &app.input_runtime.edit_state,
                                &app.input_runtime.entities,
                                if (scan.target) |target| target.raw_offset else null,
                                scan.preferred_column,
                                intent.extend_selection,
                            );
                            if (!moved and !page and !intent.extend_selection) {
                                const edge: usize = if (up) 0 else app.input_runtime.edit_state.input.items.len;
                                if (app.input_runtime.edit_state.cursor != edge) {
                                    _ = app.input_runtime.moveInputCursor(.{ .kind = if (up) .draft_start else .draft_end });
                                } else {
                                    try navigate_history(app, delta);
                                }
                            }
                            app.shell.render_requests.request(.footer);
                            return;
                        },
                        else => {},
                    }
                    app.input_runtime.vertical_navigation.reset();
                    _ = app.input_runtime.moveInputCursor(intent);
                },
                .select_all => _ = app.input_runtime.selectionState().selectAll(),
                .copy_selection => {
                    if (app.input_runtime.edit_state.selectedText()) |text| _ = clipboard().copy(text) catch false;
                },
                .cut_selection => {
                    if (app.input_runtime.edit_state.selectedText()) |text| {
                        const copied = clipboard().copy(text) catch false;
                        if (copied) _ = try app.input_runtime.deletionState(images).delete(app.alloc, .character_left, .clear);
                    }
                },
                .undo => _ = try app.input_runtime.undoState().undo(app.alloc),
                .redo => _ = try app.input_runtime.undoState().redo(app.alloc),
                .redraw => _ = try Renderer.reset_visual_epoch(app, .ctrl_l),
                .history_next => try navigate_history(app, 1),
                .delete_backward => if (app.input_runtime.edit_state.input.items.len > 0) {
                    if (try app.input_runtime.deletionState(images).delete(app.alloc, .character_left, .clear)) app.input_runtime.picker.resetFilePickerIndex();
                },
                .delete_forward => _ = try app.input_runtime.deletionState(images).delete(app.alloc, .character_right, .clear),
                .delete_word_left => _ = try app.input_runtime.deletionState(images).delete(app.alloc, .word_left, .clear),
                .delete_word_right => _ = try app.input_runtime.deletionState(images).delete(app.alloc, .word_right, .clear),
                .delete_whitespace_word_left => _ = try app.input_runtime.killRingState(images).delete(app.alloc, .whitespace_word_left),
                .delete_to_line_start => _ = try app.input_runtime.killRingState(images).delete(app.alloc, .line_start),
                .delete_to_line_end => _ = try app.input_runtime.killRingState(images).delete(app.alloc, .line_end),
                .yank => try yank(app),
                .insert_newline => try insert_composer(app, "\n"),
            }
            app.shell.render_requests.request(.footer);
        }

        fn clipboard() host.Clipboard {
            if (comptime runtime_profile.allows(App, .clipboard)) {
                if (io_mod.getenv("SSH_CONNECTION") != null or io_mod.getenv("SSH_TTY") != null or io_mod.getenv("SSH_CLIENT") != null) {
                    return .{ .copy_fn = copy_osc52 };
                }
                return native_host.clipboard;
            } else if (comptime runtime_profile.allows(App, .js_host_clipboard)) {
                return js_host_clipboard.clipboard;
            } else {
                return host.unavailable_clipboard;
            }
        }

        /// Yank clones verified image snapshots; images restored from the host
        /// draft carry only a BlobRef, so their blob metadata is cloned too.
        fn yank(app: *App) !void {
            const first = peek_image_id(app);
            const before = app.pending_images.items.len;
            const result = app.input_runtime.killRingState(&app.pending_images).yank(app.alloc, first, input_limits.composer_bytes) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    try notice_upload_unavailable(app, err);
                    return;
                },
            };
            switch (result) {
                .inactive => {},
                .limit_exceeded => try report_input_limit(app),
                .inserted => |count| {
                    app.input.next_image_id = first + count;
                    for (app.pending_images.items[before..]) |image| try adopt_image_blob(app, image);
                },
            }
        }

        // ── Gestures (old app_input_gestures) ───────────────────────────

        fn disarm_ctrl_c(app: *App, reason: []const u8) void {
            const transition = gesture_state.disarmCtrlCExit(app.input_runtime.gestures);
            app.input_runtime.gestures = transition.next;
            if (transition.cleared) {
                telemetry.event(.debug, "input", "ctrl_c_exit_disarmed", .{}, "reason={s}", .{reason});
                app.shell.render_requests.request(.footer);
            }
        }

        fn disarm_escape_clear(app: *App) bool {
            const transition = gesture_state.disarmEscapeClear(app.input_runtime.gestures);
            app.input_runtime.gestures = transition.next;
            return transition.cleared;
        }

        fn disarm_escape_interrupt(app: *App) bool {
            const transition = gesture_state.disarmEscapeInterrupt(app.input_runtime.gestures);
            app.input_runtime.gestures = transition.next;
            if (transition.cleared) app.shell.render_requests.request(.footer);
            return transition.cleared;
        }

        fn expire_escape_clear(app: *App, now: i64) void {
            const transition = gesture_state.expireEscapeClear(app.input_runtime.gestures, now);
            app.input_runtime.gestures = transition.next;
            if (transition.cleared) app.shell.render_requests.request(.footer);
        }

        fn expire_gestures(app: *App, now: i64) void {
            var transition = gesture_state.expireCtrlCExit(app.input_runtime.gestures, now);
            app.input_runtime.gestures = transition.next;
            if (transition.cleared) {
                telemetry.event(.debug, "input", "ctrl_c_exit_disarmed", .{}, "reason=timeout", .{});
                app.shell.render_requests.request(.footer);
            }
            expire_escape_clear(app, now);
            if (app.input_runtime.gestures.escapeInterruptArmed() and !app.running()) {
                _ = disarm_escape_interrupt(app);
                return;
            }
            transition = gesture_state.expireEscapeInterrupt(app.input_runtime.gestures, now);
            app.input_runtime.gestures = transition.next;
            if (transition.cleared) app.shell.render_requests.request(.footer);
        }

        /// Main's semantic Ctrl+C: also reached from catalog menus, which
        /// stay open while it clears their query and arms the exit hint.
        pub fn handle_ctrl_c(app: *App) !void {
            if (comptime @hasDecl(App, "cancel_pending_auth")) {
                if (try app.cancel_pending_auth()) return;
            }
            if (app.running() and draft_has_state(app)) return clear_draft_state(app, "ctrl_c");
            const transition = gesture_state.pressCtrlCExit(app.input_runtime.gestures, io_mod.milliTimestamp());
            app.input_runtime.gestures = transition.next;
            if (transition.result == .activated) {
                app.should_exit = true;
                return;
            }
            app.shell.render_requests.request(.footer);
            if (app.running()) return cancel_turn(app);
            if (draft_has_state(app)) try clear_draft_state(app, "ctrl_c");
        }

        fn handle_ctrl_d(app: *App) !void {
            if (app.input_runtime.edit_state.input.items.len > 0) return route_shortcut(app, .delete_forward);
            if (app.running()) return;
            app.should_exit = true;
        }

        fn resolve_escape(app: *App, was_cancel_pending: bool, now: i64) !void {
            if (Provider.dismiss(app)) {
                _ = disarm_escape_clear(app);
                _ = disarm_escape_interrupt(app);
                return;
            }
            if (skill_mention(app) != null) {
                app.input_runtime.picker.dismissInlinePicker(.skill);
                app.input.skill_mention = .{};
                close_completion(app);
                _ = disarm_escape_clear(app);
                _ = disarm_escape_interrupt(app);
                app.shell.render_requests.request(.footer);
                return;
            }
            if (inline_slash_suffix(app) != null) {
                app.input_runtime.picker.dismissInlinePicker(.slash);
                _ = disarm_escape_clear(app);
                _ = disarm_escape_interrupt(app);
                app.shell.render_requests.request(.footer);
                return;
            }
            if (@import("daemon_footer.zig").Runtime(App).dismiss_compaction_notice(app)) return;
            if (dismiss_completion(app)) {
                _ = disarm_escape_clear(app);
                _ = disarm_escape_interrupt(app);
                app.shell.render_requests.request(.footer);
                return;
            }
            if (comptime @hasDecl(App, "cancel_pending_auth")) {
                if (try app.cancel_pending_auth()) return;
            }
            // Main's single Esc parks a turn that waits for connectivity
            // instead of arming the cancel gesture.
            if (app.running() and connectivity_wait_active(app)) {
                _ = disarm_escape_clear(app);
                _ = disarm_escape_interrupt(app);
                try pause_recovery(app);
                return;
            }
            if (app.running() and app.shell.lifecycle_state.desktopControlActive()) {
                _ = disarm_escape_clear(app);
                _ = disarm_escape_interrupt(app);
                try cancel_turn(app);
                return;
            }
            if (was_cancel_pending or app.running()) {
                const transition = gesture_state.pressEscapeInterrupt(app.input_runtime.gestures, now);
                app.input_runtime.gestures = transition.next;
                if (transition.result == .activated) try cancel_turn(app);
                _ = disarm_escape_clear(app);
                app.shell.render_requests.request(.footer);
                return;
            }
            // Main's idle Esc stops a running /comic before touching the draft,
            // and with an empty draft every other background service too.
            if (service_running(app, "comic")) return cancel_turn(app);
            if (!draft_has_state(app)) {
                _ = disarm_escape_clear(app);
                if (service_running(app, null)) try cancel_turn(app);
                return;
            }
            const transition = gesture_state.pressEscapeClear(app.input_runtime.gestures, now);
            app.input_runtime.gestures = transition.next;
            if (transition.result == .activated) {
                try clear_draft_state(app, "double_escape");
                app.play_cue(.release, true);
            }
            app.shell.render_requests.request(.footer);
        }

        fn cancel_turn(app: *App) !void {
            if (app.input.cancel_inflight != null) return;
            const id = app.session_id() orelse return;
            if (!ready(app)) return;
            try app.input.requests.ensureUnusedCapacity(app.alloc, 1);
            const request = app.send("_reirin/turn/cancel", .{ .session_id = id }) catch |err| {
                if (transport_error(err)) return;
                return err;
            };
            app.input.requests.putAssumeCapacity(request, .{ .cancel = app.edit_generation });
            app.input.cancel_inflight = request;
            // Same event and source as the in-process TUI; stream internals
            // live in the daemon, so only client-known facts are reported.
            telemetry.event(.debug, "interrupt", "cancel_requested", .{}, "source=input_active_stream approval_prompt={s}", .{if (app.surfaces.approval_prompt.isActive()) "true" else "false"});
            app.play_cue(.press, false);
        }

        fn connectivity_wait_active(app: *App) bool {
            const status = field(app.snapshot() orelse return false, "status") orelse return false;
            const recovery = field(status, "route_recovery") orelse return false;
            return std.mem.eql(u8, string(field(recovery, "action")) orelse return false, "waiting_for_connectivity");
        }

        fn pause_recovery(app: *App) !void {
            const id = app.session_id() orelse return;
            if (!ready(app)) return;
            _ = app.send("_reirin/turn/pause_recovery", .{ .session_id = id }) catch |err| {
                if (transport_error(err)) return;
                return err;
            };
            telemetry.log(.debug, "input", .{}, "model recovery pause requested", .{});
            app.play_cue(.press, false);
        }

        /// Host `status.services[]` lists live work; a settled review (with
        /// `outcome`) no longer runs. `kind` null matches any service.
        fn service_running(app: *App, kind: ?[]const u8) bool {
            const status = field(app.snapshot() orelse return false, "status") orelse return false;
            const services = field(status, "services") orelse return false;
            if (services != .array) return false;
            for (services.array.items) |item| {
                const name = string(field(item, "kind")) orelse continue;
                if (std.mem.eql(u8, name, "review") and string(field(item, "outcome")) != null) continue;
                if (kind == null or std.mem.eql(u8, name, kind.?)) return true;
            }
            return false;
        }

        fn draft_has_state(app: *App) bool {
            return app.input_runtime.edit_state.input.items.len > 0 or
                app.input_runtime.entities.pasted_blocks.items.len > 0 or
                app.input_runtime.entities.detached_skills.items.len > 0 or
                app.pending_images.items.len > 0;
        }

        fn clear_draft_state(app: *App, reason: []const u8) !void {
            telemetry.log(.debug, "input", .{}, "draft cleared reason={s}", .{reason});
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            pasted_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
            release_images(app);
            close_completion(app);
            try Provider.refresh(app);
            app.shell.render_requests.request(.footer);
        }

        pub fn release_images(app: *App) void {
            app.input_runtime.vertical_navigation.reset();
            app.input_runtime.entities.image_tokens.clearRetainingCapacity();
            image_attachments.discardImageSnapshots(app.alloc, app.pending_images.items);
            for (app.pending_images.items) |image| types.freeImageAttachment(app.alloc, image);
            app.pending_images.clearRetainingCapacity();
            for (app.input.blobs.items) |*blob| blob.deinit(app.alloc);
            app.input.blobs.clearRetainingCapacity();
        }

        // ── History ─────────────────────────────────────────────────────

        fn vertical_or_history(app: *App, delta: i32) !void {
            try route_shortcut(app, .{ .move = .{ .kind = if (delta < 0) .visual_up else .visual_down } });
        }

        fn modified_history(app: *App, delta: i32) !void {
            app.input_runtime.vertical_navigation.reset();
            if (move_completion(app, delta)) return;
            if (app.input_runtime.composer_history.activeIndex() != null) {
                try recall_history(app, delta);
                return;
            }
            const edge: usize = if (delta < 0) 0 else app.input_runtime.edit_state.input.items.len;
            if (app.input_runtime.edit_state.cursor != edge) {
                _ = app.input_runtime.moveInputCursor(.{ .kind = if (delta < 0) .draft_start else .draft_end });
            } else {
                try recall_history(app, delta);
            }
            app.shell.render_requests.request(.footer);
        }

        fn navigate_history(app: *App, delta: i32) !void {
            if (delta < 0 and app.running() and !draft_has_state(app) and
                app.input_runtime.composer_history.activeIndex() == null and ready(app))
            {
                if (app.input.retract_inflight != null) return;
                try app.input.requests.ensureUnusedCapacity(app.alloc, 1);
                const request = app.send("_reirin/turn/retract", .{ .session_id = app.session_id().? }) catch |err| {
                    if (transport_error(err)) return;
                    return err;
                };
                app.input.requests.putAssumeCapacity(request, .{ .retract = app.edit_generation });
                app.input.retract_inflight = request;
                return;
            }
            try recall_history(app, delta);
        }

        fn recall_history(app: *App, delta: i32) !void {
            const first = peek_image_id(app);
            const before = app.pending_images.items.len;
            const result = app.input_runtime.composer_history.navigate(app.alloc, delta, .{
                .edit = &app.input_runtime.edit_state,
                .entities = &app.input_runtime.entities,
                .picker = &app.input_runtime.picker,
                .vertical_navigation = &app.input_runtime.vertical_navigation,
                .input_limit_rejection = &app.input_runtime.input_limit_rejection,
                .images = &app.pending_images,
            }, first, input_limits.composer_bytes) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    telemetry.event(.err, "prompt_history", "recall_rejected", .{}, "err={s}", .{@errorName(err)});
                    return;
                },
            };
            switch (result) {
                .unchanged => {},
                .limit_exceeded => try report_input_limit(app),
                .moved => |count| {
                    if (app.pending_images.items.len >= before) app.input.next_image_id = first + count;
                    try prune_blobs(app);
                    for (app.pending_images.items) |image| try adopt_image_blob(app, image);
                },
            }
            app.shell.render_requests.request(.footer);
        }

        fn record_history(app: *App) !void {
            // Main's composer: recall honors the host's prompt_history setting.
            if (app.input.prompt_history_enabled) try app.input_runtime.composer_history.record(
                app.alloc,
                max_prompt_history,
                app.input_runtime.edit_state.input.items,
                app.input_runtime.entities.pasted_blocks.items,
                app.pending_images.items,
                app.input_runtime.entities.image_tokens.items,
                app.input_runtime.entities.skill_tokens.items,
                app.input_runtime.entities.detached_skills.items,
            );
            app.input_runtime.composer_history.resetNavigation(app.alloc);
        }

        /// A client-local slash command never reaches `command/execute`, so the
        /// host records it explicitly; the host alone owns durable recall.
        fn record_local_command(app: *App, line: []const u8) !void {
            const session = app.session_id() orelse return;
            _ = app.send("_reirin/history/record", .{ .session_id = session, .text = line }) catch |err| {
                if (transport_error(err)) return;
                return err;
            };
        }

        /// Receives the effective profile `prompt_history` value from settings.
        pub fn set_prompt_history_enabled(app: *App, enabled: bool) void {
            app.input.prompt_history_enabled = enabled;
        }

        // ── Draft projection ────────────────────────────────────────────

        fn find_blob(app: *App, image_id: usize) ?*Blob {
            for (app.input.blobs.items) |*blob| if (blob.image_id == image_id) return blob;
            return null;
        }

        fn find_image(app: *App, image_id: usize) ?types.ImageAttachment {
            for (app.pending_images.items) |image| if (image.id == image_id) return image;
            return null;
        }

        fn ready_image(app: *App, image_id: usize) bool {
            return blob_ready(app.input.blobs.items, image_id);
        }

        fn blob_ready(blobs: []const Blob, image_id: usize) bool {
            const blob = blob_in(blobs, image_id) orelse return false;
            return blob.status == .ready and blob.blob_id != null;
        }

        fn blob_in(blobs: []const Blob, image_id: usize) ?*const Blob {
            for (blobs) |*blob| if (blob.image_id == image_id) return blob;
            return null;
        }

        /// Exact composer text: pasted blocks expanded, bound skills kept as
        /// literal `$name`, ready images preserving their registered IDs.
        pub fn draft_text(app: *App, alloc: Allocator) ![]u8 {
            return project_text(alloc, &app.input_runtime.edit_state, &app.input_runtime.entities, app.input.blobs.items);
        }

        fn project_text(alloc: Allocator, edit: *const editor_state.State, entities: *const registered_entities.State, blobs: []const Blob) ![]u8 {
            const raw = edit.input.items;
            const images = entities.image_tokens.items;
            const blocks = entities.pasted_blocks.items;
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            var offset: usize = 0;
            var image_index: usize = 0;
            var block_index: usize = 0;
            // Image and pasted-block spans are both sorted and disjoint; walk
            // them together so raw offsets stay valid while expanding.
            while (image_index < images.len or block_index < blocks.len) {
                const take_image = block_index >= blocks.len or
                    (image_index < images.len and images[image_index].span.raw_start < blocks[block_index].span.raw_start);
                if (take_image) {
                    const token = images[image_index];
                    image_index += 1;
                    try out.appendSlice(alloc, raw[offset..token.span.raw_start]);
                    offset = token.span.raw_end;
                    if (!blob_ready(blobs, token.id)) continue;
                    var buf: [32]u8 = undefined;
                    try out.appendSlice(alloc, image_attachments.formatImagePlaceholder(&buf, token.id) catch unreachable);
                } else {
                    const block = blocks[block_index];
                    block_index += 1;
                    try out.appendSlice(alloc, raw[offset..block.span.raw_start]);
                    try out.appendSlice(alloc, block.text);
                    offset = block.span.raw_end;
                }
            }
            try out.appendSlice(alloc, raw[offset..]);
            return out.toOwnedSlice(alloc);
        }

        pub fn draft_skills(app: *App, alloc: Allocator) ![][]const u8 {
            return project_skills(alloc, &app.input_runtime.entities);
        }

        fn ordered_skill_selections(alloc: Allocator, entities: *const registered_entities.State) ![]registered_entities.SkillSelection {
            const tokens = entities.skill_tokens.items;
            const detached = entities.detached_skills.items;
            const ordered = try alloc.alloc(registered_entities.SkillSelection, tokens.len + detached.len);
            for (tokens, ordered[0..tokens.len]) |token, *selection| selection.* = .{
                .name = token.name,
                .path = if (token.path_selected) token.path else null,
                .selection_order = token.selection_order,
            };
            @memcpy(ordered[tokens.len..], detached);
            std.mem.sort(registered_entities.SkillSelection, ordered, {}, struct {
                fn less(_: void, left: registered_entities.SkillSelection, right: registered_entities.SkillSelection) bool {
                    return (left.selection_order orelse std.math.maxInt(usize)) < (right.selection_order orelse std.math.maxInt(usize));
                }
            }.less);
            return ordered;
        }

        fn project_skills(alloc: Allocator, entities: *const registered_entities.State) ![][]const u8 {
            const ordered = try ordered_skill_selections(alloc, entities);
            defer alloc.free(ordered);
            return project_skill_names(alloc, ordered);
        }

        fn project_skill_names(alloc: Allocator, ordered: []const registered_entities.SkillSelection) ![][]const u8 {
            var names: std.ArrayList([]const u8) = .empty;
            errdefer {
                for (names.items) |name| alloc.free(name);
                names.deinit(alloc);
            }
            outer: for (ordered) |selection| {
                for (names.items) |name| if (std.ascii.eqlIgnoreCase(name, selection.name)) continue :outer;
                try names.ensureUnusedCapacity(alloc, 1);
                names.appendAssumeCapacity(try alloc.dupe(u8, selection.name));
            }
            return names.toOwnedSlice(alloc);
        }

        pub fn free_skills(alloc: Allocator, skills: []const []const u8) void {
            for (skills) |name| alloc.free(name);
            alloc.free(skills);
        }

        pub fn draft_attachments(app: *App, alloc: Allocator) ![]Attachment {
            return project_attachments(alloc, &app.input_runtime.entities, app.input.blobs.items);
        }

        fn project_attachments(alloc: Allocator, entities: *const registered_entities.State, blobs: []const Blob) ![]Attachment {
            var out: std.ArrayList(Attachment) = .empty;
            errdefer out.deinit(alloc);
            var raw_offset: usize = 0;
            var output_offset: usize = 0;
            var block_index: usize = 0;
            for (entities.image_tokens.items) |token| {
                while (block_index < entities.pasted_blocks.items.len and
                    entities.pasted_blocks.items[block_index].span.raw_start < token.span.raw_start)
                {
                    const block = entities.pasted_blocks.items[block_index];
                    output_offset += block.span.raw_start - raw_offset + block.text.len;
                    raw_offset = block.span.raw_end;
                    block_index += 1;
                }
                output_offset += token.span.raw_start - raw_offset;
                raw_offset = token.span.raw_end;
                const blob = blob_in(blobs, token.id) orelse continue;
                if (blob.status != .ready or blob.blob_id == null) continue;
                var buf: [32]u8 = undefined;
                const placeholder = try image_attachments.formatImagePlaceholder(&buf, token.id);
                try out.append(alloc, .{
                    .blob_id = blob.blob_id.?,
                    .mime_type = blob.mime_type,
                    .size = blob.size,
                    .name = blob.name,
                    .source_path = blob.source_path,
                    .span = .{ .start = output_offset, .end = output_offset + placeholder.len },
                });
                output_offset += placeholder.len;
            }
            return out.toOwnedSlice(alloc);
        }

        pub fn draft_skill_tokens(app: *App, alloc: Allocator) ![]SkillToken {
            return project_skill_tokens(alloc, &app.input_runtime.entities, app.input.blobs.items);
        }

        /// Walk the same sorted image/paste transformations as project_text so
        /// metadata addresses the expanded wire text rather than local badges.
        fn project_skill_tokens(alloc: Allocator, entities: *const registered_entities.State, blobs: []const Blob) ![]SkillToken {
            const out = try alloc.alloc(SkillToken, entities.skill_tokens.items.len);
            errdefer alloc.free(out);
            const images = entities.image_tokens.items;
            const blocks = entities.pasted_blocks.items;
            var image_index: usize = 0;
            var block_index: usize = 0;
            var raw_offset: usize = 0;
            var output_offset: usize = 0;
            for (entities.skill_tokens.items, out) |token, *projected| {
                while (image_index < images.len or block_index < blocks.len) {
                    const take_image = block_index >= blocks.len or
                        (image_index < images.len and images[image_index].span.raw_start < blocks[block_index].span.raw_start);
                    if (take_image) {
                        const image = images[image_index];
                        if (image.span.raw_start >= token.raw_start) break;
                        image_index += 1;
                        output_offset += image.span.raw_start - raw_offset;
                        raw_offset = image.span.raw_end;
                        if (!blob_ready(blobs, image.id)) continue;
                        var buf: [32]u8 = undefined;
                        output_offset += (try image_attachments.formatImagePlaceholder(&buf, image.id)).len;
                    } else {
                        const block = blocks[block_index];
                        if (block.span.raw_start >= token.raw_start) break;
                        block_index += 1;
                        output_offset += block.span.raw_start - raw_offset + block.text.len;
                        raw_offset = block.span.raw_end;
                    }
                }
                const token_start = output_offset + token.raw_start - raw_offset;
                const token_end = token_start + token.raw_end - token.raw_start;
                projected.* = .{
                    .start = std.math.cast(u32, token_start) orelse return error.InvalidDraft,
                    .end = std.math.cast(u32, token_end) orelse return error.InvalidDraft,
                    .name = token.name,
                    .path = token.path,
                    .display_source = token.display_source,
                    .owns_trailing_separator = token.owns_trailing_separator,
                };
                raw_offset = token.raw_end;
                output_offset = token_end;
            }
            return out;
        }

        pub fn draft_skill_paths(app: *App, alloc: Allocator) ![]SkillPath {
            return project_skill_paths(alloc, &app.input_runtime.entities);
        }

        fn project_skill_paths(alloc: Allocator, entities: *const registered_entities.State) ![]SkillPath {
            const ordered = try ordered_skill_selections(alloc, entities);
            defer alloc.free(ordered);
            return project_skill_path_list(alloc, ordered);
        }

        fn project_skill_path_list(alloc: Allocator, ordered: []const registered_entities.SkillSelection) ![]SkillPath {
            var paths: std.ArrayList(SkillPath) = .empty;
            errdefer paths.deinit(alloc);
            outer: for (ordered) |selection| {
                const selected_path = selection.path orelse continue;
                for (paths.items) |path| {
                    if (std.ascii.eqlIgnoreCase(path.name, selection.name) and std.mem.eql(u8, path.path, selected_path)) continue :outer;
                }
                try paths.append(alloc, .{ .name = selection.name, .path = selected_path });
            }
            return paths.toOwnedSlice(alloc);
        }

        /// Owned canonical Draft JSON for one composer view.
        fn project_draft(alloc: Allocator, edit: *const editor_state.State, entities: *const registered_entities.State, blobs: []const Blob) !std.json.Parsed(Value) {
            const text = try project_text(alloc, edit, entities, blobs);
            defer alloc.free(text);
            const ordered = try ordered_skill_selections(alloc, entities);
            defer alloc.free(ordered);
            const skills = try project_skill_names(alloc, ordered);
            defer free_skills(alloc, skills);
            const attachments = try project_attachments(alloc, entities, blobs);
            defer alloc.free(attachments);
            const skill_tokens = try project_skill_tokens(alloc, entities, blobs);
            defer alloc.free(skill_tokens);
            const skill_paths = try project_skill_path_list(alloc, ordered);
            defer alloc.free(skill_paths);
            var json: std.Io.Writer.Allocating = .init(alloc);
            defer json.deinit();
            try std.json.Stringify.value(.{ .text = text, .attachments = attachments, .skills = skills, .skill_tokens = skill_tokens, .skill_paths = skill_paths }, .{}, &json.writer);
            return std.json.parseFromSlice(Value, alloc, json.written(), .{ .allocate = .alloc_always });
        }

        /// Owned canonical Draft JSON for the real composer: the stash while a
        /// borrowing query owns the live editor, otherwise the live composer.
        /// Never touches the live editor or the stash. Caller deinits.
        pub fn draft_snapshot(app: *App, alloc: Allocator, stashed: ?*const composer_stash.State) !std.json.Parsed(Value) {
            if (stashed) |stash| return project_draft(alloc, &stash.edit, &stash.entities, app.input.blobs.items);
            return project_draft(alloc, &app.input_runtime.edit_state, &app.input_runtime.entities, app.input.blobs.items);
        }

        fn fingerprint(app: *App) u64 {
            var hasher = std.hash.Wyhash.init(0);
            hasher.update(app.input_runtime.edit_state.input.items);
            for (app.input_runtime.entities.image_tokens.items) |token| {
                std.hash.autoHash(&hasher, token.id);
                std.hash.autoHash(&hasher, token.span.raw_start);
                std.hash.autoHash(&hasher, token.span.raw_end);
                std.hash.autoHash(&hasher, ready_image(app, token.id));
            }
            for (app.input_runtime.entities.skill_tokens.items) |token| {
                hasher.update(token.name);
                std.hash.autoHash(&hasher, token.raw_start);
                std.hash.autoHash(&hasher, token.raw_end);
                hasher.update(token.path);
                std.hash.autoHash(&hasher, token.display_source);
                std.hash.autoHash(&hasher, token.owns_trailing_separator);
                std.hash.autoHash(&hasher, token.path_selected);
                std.hash.autoHash(&hasher, token.selection_order);
            }
            for (app.input_runtime.entities.detached_skills.items) |selection| {
                hasher.update(selection.name);
                std.hash.autoHash(&hasher, selection.path != null);
                if (selection.path) |path| hasher.update(path);
                std.hash.autoHash(&hasher, selection.selection_order);
            }
            for (app.input_runtime.entities.pasted_blocks.items) |block| hasher.update(block.text);
            return hasher.final();
        }

        fn after_edit(app: *App, before: u64) !void {
            const after = fingerprint(app);
            try refresh_completion(app);
            try Provider.refresh(app);
            sync_skill_mention(app);
            if (after == before) return;
            app.input.fingerprint = after;
            app.input_runtime.prompt_suggestion.clearRetainingCapacity();
            if (app.store.suggestion) |suggestion| app.store.allocator.free(suggestion);
            app.store.suggestion = null;
            if (!Surfaces.composer_owned(app)) app.draft_edited();
        }

        /// UI-only install of a host draft: no network, no `draft_changed`.
        pub fn replace_draft(app: *App, draft: Value) !void {
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            pasted_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
            app.input_runtime.entities.clearImageAndSkillTokens(app.alloc);
            release_images(app);
            close_completion(app);
            _ = try append_draft(app, draft);
            app.input.fingerprint = fingerprint(app);
            app.input_runtime.historyBoundary(app.alloc);
            try Provider.refresh(app);
            app.shell.render_requests.request(.footer);
        }

        pub const Rebased = enum { merged, overlapped, unsupported };

        /// Applies a peer's concurrent text edit to the live composer in place,
        /// mapping the caret like any other edit and keeping local edits.
        /// `unsupported` changes nothing: the peer edit reaches a registered
        /// entity (pasted block, image or skill token), whose projected offsets
        /// differ from raw ones. `overlapped` kept both versions of a region.
        pub fn rebase_draft(app: *App, base: []const u8, remote: Value) !Rebased {
            const remote_text = string(field(remote, "text")) orelse return .unsupported;
            const local = try draft_text(app, app.alloc);
            defer app.alloc.free(local);
            const edit = draft_merge.rebase(base, local, remote_text) orelse return .merged;
            const input = &app.input_runtime;
            // Raw composer offsets equal projected offsets only before the first
            // registered entity.
            if (edit.end > first_entity_start(app)) return .unsupported;
            const cursor = edit.map(input.edit_state.cursor);
            const anchor = if (input.edit_state.selection_anchor) |value| edit.map(value) else null;
            switch (try input.replacementState(&app.pending_images).replaceRangeBounded(app.alloc, .{ .start = edit.start, .end = edit.end }, edit.inserted, cursor, input_limits.composer_bytes)) {
                .inserted => {},
                .inactive, .limit_exceeded => return .unsupported,
            }
            // A peer edit is not a local undo step.
            input.historyBoundary(app.alloc);
            input.edit_state.cursor = cursor;
            input.edit_state.selection_anchor = anchor;
            input.vertical_navigation.reset();
            app.input.fingerprint = fingerprint(app);
            app.shell.render_requests.request(.footer);
            return if (edit.conflict) .overlapped else .merged;
        }

        fn first_entity_start(app: *App) usize {
            const entities = &app.input_runtime.entities;
            var start = app.input_runtime.edit_state.input.items.len;
            for (entities.pasted_blocks.items) |block| start = @min(start, block.span.raw_start);
            for (entities.image_tokens.items) |token| start = @min(start, token.span.raw_start);
            for (entities.skill_tokens.items) |token| start = @min(start, token.raw_start);
            return start;
        }

        /// Restores a frozen or cancelled submission ahead of newer edits.
        pub fn restore_submission(app: *App, draft: Value) !void {
            const input = &app.input_runtime;
            const newer_len = input.edit_state.input.items.len;
            const newer_cursor = input.edit_state.cursor;
            const newer_anchor = input.edit_state.selection_anchor;
            const pending_separator = input.entities.pending_auto_separator;
            // Prefix insertion preserves the newer draft's selection and undo
            // coordinates, including when a fallible attachment install fails.
            defer {
                const prefix_len = input.edit_state.input.items.len - newer_len;
                input.edit_state.cursor = newer_cursor + prefix_len;
                input.edit_state.selection_anchor = if (newer_anchor) |anchor| anchor + prefix_len else null;
                input.entities.pending_auto_separator = pending_separator;
                if (input.entities.pending_auto_separator) |*separator| {
                    separator.raw_offset += prefix_len;
                    switch (separator.owner) {
                        .file => {},
                        .skill => |*offset| offset.* += prefix_len,
                    }
                }
                inline for (.{ &input.edit_history.undo_stack, &input.edit_history.redo_stack }) |stack| {
                    for (stack.items) |*entry| {
                        entry.start += prefix_len;
                        entry.cursor_before += prefix_len;
                        entry.cursor_after += prefix_len;
                    }
                }
                if (prefix_len > 0) input.vertical_navigation.reset();
            }
            input.edit_state.cursor = 0;
            _ = input.edit_state.clearSelection();
            if (field(draft, "skills")) |skills| {
                if (skills == .array) try input.entities.prependSelectionOrder(skills.array.items.len);
            }
            const inserted = try append_draft(app, draft);
            // Match queue-cancel restoration: one blank line always separates
            // originals from newer text, even beside existing newline bytes.
            if (inserted > 0 and newer_len > 0) _ = try insert_plain(app, "\n\n");
            app.input.fingerprint = fingerprint(app);
            try Provider.refresh(app);
            app.shell.render_requests.request(.footer);
        }

        fn attachment_span(attachment: Value) ?Value {
            const span = field(attachment, "span") orelse return null;
            return if (span == .null) null else span;
        }

        /// Only explicit attachment spans bind image text. Unspanned attachments
        /// get leading badges; textual lookalikes are never interpreted as authority.
        /// Returns the inserted raw byte count.
        fn append_draft(app: *App, draft: Value) !usize {
            const text = string(field(draft, "text")) orelse "";
            const attachments_value = field(draft, "attachments");
            const attachments: []const Value = if (attachments_value) |v| (if (v == .array) v.array.items else &.{}) else &.{};
            const start = app.input_runtime.edit_state.cursor;
            // Validate the complete ordered span map before editing the composer.
            var previous_end: usize = 0;
            for (attachments) |attachment| {
                const span = attachment_span(attachment) orelse continue;
                const span_start = unsigned(field(span, "start")) orelse return error.InvalidDraft;
                const span_end = unsigned(field(span, "end")) orelse return error.InvalidDraft;
                if (span_start < previous_end or span_start >= span_end or span_end > text.len) return error.InvalidDraft;
                const match = image_attachments.matchImagePlaceholder(text, @intCast(span_start)) orelse return error.InvalidDraft;
                if (match.length != span_end - span_start) return error.InvalidDraft;
                previous_end = @intCast(span_end);
            }
            var written: usize = 0;
            for (attachments) |attachment| {
                if (attachment_span(attachment) == null) written += try insert_remote_image(app, attachment);
            }
            const text_start = start + written;
            var offset: usize = 0;
            for (attachments) |attachment| {
                const span = attachment_span(attachment) orelse continue;
                const span_start: usize = @intCast(unsigned(field(span, "start")).?);
                const span_end: usize = @intCast(unsigned(field(span, "end")).?);
                written += try insert_plain(app, text[offset..span_start]);
                written += try insert_remote_image(app, attachment);
                offset = span_end;
            }
            written += try insert_plain(app, text[offset..]);
            try bind_draft_skills(app, draft, text_start, start + written);
            try restore_detached_skills(app, draft);
            return written;
        }

        fn insert_plain(app: *App, bytes: []const u8) !usize {
            if (bytes.len == 0) return 0;
            try app.input_runtime.edit_state.input.ensureUnusedCapacity(app.alloc, bytes.len);
            app.input_runtime.insertionState().insertSliceAssumeCapacity(app.alloc, bytes);
            return bytes.len;
        }

        fn insert_remote_image(app: *App, attachment: Value) !usize {
            const blob_id = string(field(attachment, "blob_id")) orelse return error.InvalidDraft;
            const mime = string(field(attachment, "mime_type")) orelse return error.InvalidDraft;
            const size = unsigned(field(attachment, "size")) orelse return error.InvalidDraft;
            const name = string(field(attachment, "name"));
            const id = peek_image_id(app);
            var buf: [32]u8 = undefined;
            const placeholder = image_attachments.formatImagePlaceholder(&buf, id) catch unreachable;
            try app.input_runtime.edit_state.input.ensureUnusedCapacity(app.alloc, placeholder.len);
            try app.pending_images.ensureUnusedCapacity(app.alloc, 1);
            try app.input_runtime.entities.image_tokens.ensureUnusedCapacity(app.alloc, 1);
            try app.input.blobs.ensureUnusedCapacity(app.alloc, 1);
            const source_path = string(field(attachment, "source_path"));
            const path = try app.alloc.dupe(u8, source_path orelse name orelse blob_id);
            errdefer app.alloc.free(path);
            const media_type = try app.alloc.dupe(u8, mime);
            errdefer app.alloc.free(media_type);
            const blob_mime = try app.alloc.dupe(u8, mime);
            errdefer app.alloc.free(blob_mime);
            const owned_id = try app.alloc.dupe(u8, blob_id);
            errdefer app.alloc.free(owned_id);
            const owned_name = if (name) |value| try app.alloc.dupe(u8, value) else null;
            errdefer if (owned_name) |value| app.alloc.free(value);
            const owned_source_path = if (source_path) |value| try app.alloc.dupe(u8, value) else null;
            const raw_start = app.input_runtime.edit_state.cursor;
            app.input_runtime.insertionState().insertSliceAssumeCapacity(app.alloc, placeholder);
            app.input_runtime.entities.registerImageTokenAssumeCapacity(.{ .id = id, .span = .{ .raw_start = raw_start, .raw_end = raw_start + placeholder.len } });
            app.pending_images.appendAssumeCapacity(.{ .id = id, .path = path, .media_type = media_type });
            sort_images(app);
            app.input.blobs.appendAssumeCapacity(.{ .image_id = id, .status = .ready, .blob_id = owned_id, .mime_type = blob_mime, .name = owned_name, .source_path = owned_source_path, .size = size });
            app.input.next_image_id = id + 1;
            return placeholder.len;
        }

        fn sort_images(app: *App) void {
            std.mem.sort(types.ImageAttachment, app.pending_images.items, {}, struct {
                fn less(_: void, a: types.ImageAttachment, b: types.ImageAttachment) bool {
                    return a.id < b.id;
                }
            }.less);
        }

        /// Only explicit host spans bind skills. Name-only draft.skills remains
        /// submission metadata, never authority to reinterpret textual lookalikes.
        /// `start` excludes any leading unspanned attachment badges.
        fn bind_draft_skills(app: *App, draft: Value, start: usize, end: usize) !void {
            const value = field(draft, "skill_tokens") orelse return;
            if (value == .null) return;
            const paths_value = field(draft, "skill_paths");
            const paths: []const Value = if (paths_value) |v| switch (v) {
                .array => v.array.items,
                .null => &.{},
                else => return error.InvalidDraft,
            } else &.{};
            var parsed = std.json.parseFromValue([]SkillToken, app.alloc, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return error.InvalidDraft,
            };
            defer parsed.deinit();
            const tokens = parsed.value;
            std.mem.sort(SkillToken, tokens, {}, struct {
                fn less(_: void, a: SkillToken, b: SkillToken) bool {
                    return a.start < b.start;
                }
            }.less);
            const text = string(field(draft, "text")) orelse "";
            const attachments_value = field(draft, "attachments");
            const attachments: []const Value = if (attachments_value) |v| (if (v == .array) v.array.items else &.{}) else &.{};
            const images = app.input_runtime.entities.image_tokens.items;
            var image_index: usize = 0;
            while (image_index < images.len and images[image_index].span.raw_start < start) image_index += 1;
            var attachment_index: usize = 0;
            var source_offset: usize = 0;
            var raw_offset = start;
            var previous_end: usize = 0;
            for (tokens) |token| {
                if (token.start < previous_end or token.start >= token.end or token.end > text.len or
                    token.name.len == 0 or token.path.len == 0 or token.end - token.start != token.name.len + 1 or
                    text[token.start] != '$' or !std.mem.eql(u8, text[token.start + 1 .. token.end], token.name)) return error.InvalidDraft;
                if (token.owns_trailing_separator and (token.end == text.len or text[token.end] != ' ')) return error.InvalidDraft;
                previous_end = token.end;
                // Renumbered image badges can change length. Merge the original
                // attachment spans with actual inserted badges before each skill.
                while (attachment_index < attachments.len) {
                    const span = attachment_span(attachments[attachment_index]) orelse {
                        attachment_index += 1;
                        continue;
                    };
                    const span_start: usize = @intCast(unsigned(field(span, "start")).?);
                    const span_end: usize = @intCast(unsigned(field(span, "end")).?);
                    if (span_start >= token.end) break;
                    if (span_end > token.start or image_index == images.len) return error.InvalidDraft;
                    const image = images[image_index];
                    if (image.span.raw_start != raw_offset + span_start - source_offset or image.span.raw_end > end) return error.InvalidDraft;
                    raw_offset = image.span.raw_end;
                    source_offset = span_end;
                    image_index += 1;
                    attachment_index += 1;
                }
                const raw_start = raw_offset + token.start - source_offset;
                const raw_end = raw_start + token.end - token.start;
                const input = app.input_runtime.edit_state.input.items;
                if (raw_end > end or input[raw_start] != '$' or !std.mem.eql(u8, input[raw_start + 1 .. raw_end], token.name)) return error.InvalidDraft;
                try app.input_runtime.entities.skill_tokens.ensureUnusedCapacity(app.alloc, 1);
                const name = try app.alloc.dupe(u8, token.name);
                errdefer app.alloc.free(name);
                const path = try app.alloc.dupe(u8, token.path);
                app.input_runtime.entities.registerSkillTokenAssumeCapacity(.{
                    .raw_start = raw_start,
                    .raw_end = raw_end,
                    .name = name,
                    .path = path,
                    .display_source = token.display_source,
                    .owns_trailing_separator = token.owns_trailing_separator,
                    .path_selected = selected: {
                        for (paths) |binding| {
                            const binding_name = string(field(binding, "name")) orelse return error.InvalidDraft;
                            const binding_path = string(field(binding, "path")) orelse return error.InvalidDraft;
                            if (std.ascii.eqlIgnoreCase(binding_name, token.name) and std.mem.eql(u8, binding_path, token.path)) break :selected true;
                        }
                        break :selected false;
                    },
                });
                app.input_runtime.entities.promoteDetachedSkill(app.alloc, raw_start);
            }
        }

        /// Selected host names and paths without spans remain independent
        /// composer authority; never manufacture text tokens to display them.
        fn restore_detached_skills(app: *App, draft: Value) !void {
            const skills = field(draft, "skills") orelse return;
            if (skills != .array) return error.InvalidDraft;
            const paths_value = field(draft, "skill_paths");
            const paths: []const Value = if (paths_value) |value| switch (value) {
                .array => value.array.items,
                .null => &.{},
                else => return error.InvalidDraft,
            } else &.{};
            const entities = &app.input_runtime.entities;
            for (skills.array.items, 0..) |skill, selection_order| {
                const name = string(skill) orelse return error.InvalidDraft;
                var has_path = false;
                for (paths) |binding| {
                    const selected_name = string(field(binding, "name")) orelse return error.InvalidDraft;
                    const selected_path = string(field(binding, "path")) orelse return error.InvalidDraft;
                    if (!std.ascii.eqlIgnoreCase(name, selected_name)) continue;
                    has_path = true;
                    var represented = false;
                    for (entities.skill_tokens.items) |*token| {
                        if (std.ascii.eqlIgnoreCase(name, token.name) and std.mem.eql(u8, selected_path, token.path)) {
                            token.path_selected = true;
                            token.selection_order = selection_order;
                            represented = true;
                        }
                    }
                    if (!represented) try entities.appendDetachedSkill(app.alloc, .{ .name = name, .path = selected_path, .selection_order = selection_order });
                }
                if (has_path) continue;
                var represented = false;
                for (entities.skill_tokens.items) |*token| {
                    if (std.ascii.eqlIgnoreCase(name, token.name)) {
                        token.selection_order = selection_order;
                        represented = true;
                    }
                }
                if (!represented) try entities.appendDetachedSkill(app.alloc, .{ .name = name, .selection_order = selection_order });
            }
        }

        // ── Images and uploads ──────────────────────────────────────────

        pub fn capture_image(app: *App, image: *types.ImageAttachment) !void {
            if (app.input.image_snapshot_dir == null) app.input.image_snapshot_dir = try image_attachments.createTempSnapshotDir(app.alloc);
            try image_attachments.captureImageSnapshot(app.alloc, image, app.input.image_snapshot_dir.?);
        }

        fn peek_image_id(app: *App) usize {
            var next = app.input.next_image_id;
            for (app.pending_images.items) |image| next = @max(next, image.id + 1);
            return next;
        }

        fn prune_blobs(app: *App) !void {
            var index: usize = 0;
            while (index < app.input.blobs.items.len) {
                if (find_image(app, app.input.blobs.items[index].image_id) == null) {
                    var removed = app.input.blobs.orderedRemove(index);
                    removed.deinit(app.alloc);
                } else index += 1;
            }
        }

        /// Ensures a composer image has blob metadata, uploading local bytes
        /// when it has none yet.
        fn adopt_image_blob(app: *App, image: types.ImageAttachment) !void {
            if (find_blob(app, image.id) != null) return;
            try start_upload(app, image);
        }

        fn read_image_bytes(alloc: Allocator, image: types.ImageAttachment) ![]u8 {
            if (image.inline_data) |bytes| return alloc.dupe(u8, bytes);
            if (image.snapshot_sha256 != null and image.snapshot_path != null) {
                var verified = try image_attachments.loadVerifiedSnapshot(alloc, image, .{});
                const bytes = verified.bytes;
                verified.bytes = &.{};
                verified.deinit(alloc);
                return bytes;
            }
            var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), image.path, .{});
            defer file.close(io_mod.getIo());
            return io_mod.readFileToEnd(alloc, &file, image_attachments.max_image_bytes);
        }

        fn start_upload(app: *App, image: types.ImageAttachment) !void {
            try app.input.blobs.ensureUnusedCapacity(app.alloc, 1);
            var unavailable: ?anyerror = null;
            const blob = prepare_pasted_blob(app.alloc, image) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                unavailable = err;
                break :blk try prepare_unavailable_blob(app.alloc, image);
            };
            // The list owns the blob from here; later failures leave it queued
            // for the next pump instead of unwinding its strings.
            app.input.blobs.appendAssumeCapacity(blob);
            if (unavailable) |err| return notice_upload_unavailable(app, err);
            try pump_uploads(app);
        }

        fn prepare_unavailable_blob(alloc: Allocator, image: types.ImageAttachment) !Blob {
            const mime = try alloc.dupe(u8, image.media_type);
            errdefer alloc.free(mime);
            const name = try alloc.dupe(u8, std.fs.path.basename(image.path));
            errdefer alloc.free(name);
            const source_path = try alloc.dupe(u8, image.path);
            return .{ .image_id = image.id, .status = .unavailable, .mime_type = mime, .name = name, .source_path = source_path, .size = 0 };
        }

        fn notice_upload_unavailable(app: *App, err: anyerror) !void {
            var buf: [256]u8 = undefined;
            const body = std.fmt.bufPrint(&buf, "{s}", .{app_input_messages.text(app.locale, .image_attach_failed)}) catch "";
            _ = body;
            var out: std.Io.Writer.Allocating = .init(app.alloc);
            defer out.deinit();
            try app_input_messages.format(&out.writer, app.locale, .image_attach_failed, .{@errorName(err)});
            try Renderer.domain_notice(app, "images", .@"error", out.written());
        }

        /// Uploads proceed while connected, before attach as well; blob storage
        /// is connection-scoped, not session-scoped.
        fn pump_uploads(app: *App) !void {
            if (app.connection_state != .connected) return;
            try pump_blob_list(app, app.input.blobs.items);
            for (app.input.outbox.items) |*intent| switch (intent.*) {
                .submit => |*queued| try pump_blob_list(app, queued.composer.blobs.items),
                else => {},
            };
        }

        fn pump_blob_list(app: *App, blobs: []Blob) !void {
            for (blobs) |*blob| {
                if (blob.status != .uploading or blob.request != null) continue;
                const bytes = blob.bytes orelse continue;
                const request = if (blob.blob_id == null)
                    app.send("_reirin/blob/put", .{ .mime_type = blob.mime_type, .name = blob.name, .size = blob.size, .sha256 = &blob.sha256_hex })
                else blk: {
                    const start: usize = @intCast(blob.offset);
                    const end = @min(bytes.len, start + blob_chunk_bytes);
                    const encoder = std.base64.standard.Encoder;
                    const encoded = try app.alloc.alloc(u8, encoder.calcSize(end - start));
                    defer app.alloc.free(encoded);
                    _ = encoder.encode(encoded, bytes[start..end]);
                    break :blk app.send("_reirin/blob/chunk", .{ .blob_id = blob.blob_id.?, .offset = blob.offset, .data_b64 = encoded });
                };
                const id = request catch |err| {
                    if (transport_error(err)) return;
                    return err;
                };
                blob.request = id;
                try app.input.requests.put(app.alloc, id, if (blob.blob_id == null) .{ .blob_put = blob.image_id } else .{ .blob_chunk = blob.image_id });
            }
        }

        fn blob_by_request(app: *App, request: u64) ?*Blob {
            for (app.input.blobs.items) |*blob| if (blob.request == request) return blob;
            for (app.input.outbox.items) |*intent| switch (intent.*) {
                .submit => |*queued| for (queued.composer.blobs.items) |*blob| if (blob.request == request) return blob,
                else => {},
            };
            return null;
        }

        fn on_blob_put(app: *App, request: u64, result: Value) !void {
            const blob = blob_by_request(app, request) orelse return;
            blob.request = null;
            const blob_id = string(field(result, "blob_id")) orelse return fail_blob(app, blob, error.InvalidRpcResponse);
            blob.blob_id = try app.alloc.dupe(u8, blob_id);
            blob.offset = 0;
            if (blob.size == 0) return finish_blob(app, blob);
            try pump_uploads(app);
        }

        fn on_blob_chunk(app: *App, request: u64) !void {
            const blob = blob_by_request(app, request) orelse return;
            blob.request = null;
            blob.offset = @min(blob.size, blob.offset + blob_chunk_bytes);
            if (blob.offset >= blob.size) return finish_blob(app, blob);
            try pump_uploads(app);
        }

        fn finish_blob(app: *App, blob: *Blob) !void {
            blob.status = .ready;
            if (blob.bytes) |bytes| {
                std.crypto.secureZero(u8, bytes);
                app.alloc.free(bytes);
                blob.bytes = null;
            }
            const before = app.input.fingerprint;
            try after_edit(app, before);
            try pump_uploads(app);
            try pump_outbox(app);
        }

        fn fail_blob(app: *App, blob: *Blob, err: anyerror) !void {
            blob.request = null;
            blob.status = .unavailable;
            if (blob.bytes) |bytes| {
                std.crypto.secureZero(u8, bytes);
                app.alloc.free(bytes);
                blob.bytes = null;
            }
            try notice_upload_unavailable(app, err);
            try pump_outbox(app);
        }

        /// Clipboard access and local snapshot admission share the native TUI
        /// command path; only the subsequent blob transfer is daemon-specific.
        fn attach_clipboard_image(app: *App, report_unsupported: bool) !void {
            if (Surfaces.composer_owned(app)) return;
            const before = app.pending_images.items.len;
            try image_commands.Commands(App).attachClipboard(app, report_unsupported);
            for (app.pending_images.items[before..]) |image| try adopt_image_blob(app, image);
        }

        // ── Paste ───────────────────────────────────────────────────────

        fn begin_paste(app: *App) void {
            // The Ctrl-O viewer is read-only: its pastes are discarded, never
            // inserted into the hidden composer (approvals keep their owner).
            const viewer = app.terminal.fullTranscriptScreenActive() and !app.surfaces.approval_prompt.isActive();
            const owner: paste_framing.Owner = if (viewer) .decision_prompt else if (Surfaces.active(app)) Surfaces.paste_owner(app) else .composer;
            // Decision editors capture up to the composer cap and apply their own
            // bound at finish, so an over-limit paste is traced at its full size.
            app.input_runtime.paste.begin(owner, input_limits.composer_bytes);
            telemetry.log(.debug, "input", .{}, "paste begin owner={s}", .{@tagName(owner)});
        }

        fn consume_paste_byte(app: *App, byte: u8) !void {
            try app.input_runtime.paste.consumeByte(app.alloc, byte);
        }

        fn settle_paste(app: *App) !void {
            switch (app.input_runtime.paste.settleDeliveryEpoch()) {
                .none => return,
                .finish => {
                    telemetry.log(.debug, "input", .{}, "paste end owner={s} bytes={d}", .{ @tagName(app.input_runtime.paste.owner), app.input_runtime.paste.byteCount() });
                    try finish_paste(app);
                },
                .reject => {
                    app.input_runtime.paste.resetWithTrace(.unsafe_suffix);
                    app.shell.render_requests.request(.footer);
                    try Renderer.domain_notice(app, "input", .@"error", app_input_messages.text(app.locale, .paste_suffix));
                },
            }
        }

        fn finish_paste(app: *App) !void {
            const owner = app.input_runtime.paste.owner;
            if (app.input_runtime.paste.overflow_bytes > 0) {
                const attempted_bytes = app.input_runtime.paste.attemptedBytes();
                app.input_runtime.paste.resetWithTrace(.{ .input_limit = owner });
                return switch (owner) {
                    .question_freeform => report_decision_limit(app, .question_freeform, attempted_bytes),
                    .approval_amendment => report_decision_limit(app, .approval_amendment, attempted_bytes),
                    else => report_input_limit(app),
                };
            }
            const normalized = text_utils.normalizeLineEndingsInPlace(app.input_runtime.paste.buffer.items);
            app.input_runtime.paste.buffer.items.len = normalized.len;
            // An amendment is one line: pasted newlines and tabs become spaces.
            if (owner == .approval_amendment) {
                for (normalized) |*byte| {
                    if (byte.* == '\n' or byte.* == '\t') byte.* = ' ';
                }
            }
            if (owner != .none and owner != .decision_prompt and !text_utils.isModelSafeText(normalized)) {
                app.input_runtime.paste.resetWithTrace(.invalid_utf8);
                app.shell.render_requests.request(if (owner == .composer) .footer else .modal);
                return Renderer.domain_notice(app, "input", .@"error", app_input_messages.text(app.locale, .paste_bytes));
            }
            switch (owner) {
                .none => return,
                .decision_prompt => return app.input_runtime.paste.resetWithTrace(.decision_prompt_active),
                .question_freeform, .approval_amendment => return finish_decision_paste(app, owner),
                .composer => {},
            }
            app.input_runtime.paste.beginHandling();
            const text = try app.alloc.dupe(u8, app.input_runtime.paste.buffer.items);
            defer app.alloc.free(text);
            app.input_runtime.paste.finishHandled();
            if (Surfaces.composer_owned(app)) {
                _ = try Surfaces.insert_paste(app, owner, text);
                return;
            }
            const before = fingerprint(app);
            if (try paste_image_path(app, text)) return after_edit(app, before);
            if (pasted_blocks.shouldUsePlaceholder(text)) {
                try insert_pasted_block(app, text);
            } else {
                try insert_composer(app, text);
            }
            app.input_runtime.historyBoundary(app.alloc);
            try after_edit(app, before);
        }

        fn insert_pasted_block(app: *App, content: []const u8) !void {
            const id = app.input_runtime.entities.next_paste_id;
            const line_count = pasted_blocks.countLines(content);
            var buf: [96]u8 = undefined;
            const placeholder = try pasted_blocks.formatPlaceholderForLocale(&buf, app.locale, id, line_count);
            const replacement = app.input_runtime.replacementState(&app.pending_images);
            if (!replacement.canReplaceSelectionOrInsert(content.len, input_limits.composer_bytes)) return report_input_limit(app);
            try app.input_runtime.entities.pasted_blocks.ensureUnusedCapacity(app.alloc, 1);
            try app.input_runtime.edit_state.input.ensureUnusedCapacity(app.alloc, placeholder.len);
            const owned = try app.alloc.dupe(u8, content);
            errdefer app.alloc.free(owned);
            const raw_start = if (app.input_runtime.edit_state.selectionRange()) |selection| selection.start else app.input_runtime.edit_state.cursor;
            switch (try replacement.replaceSelectionOrInsertSliceBounded(app.alloc, placeholder, input_limits.composer_bytes, .preserve)) {
                .inserted => {},
                .inactive, .limit_exceeded => {
                    app.alloc.free(owned);
                    return report_input_limit(app);
                },
            }
            app.input_runtime.entities.registerPastedBlockAssumeCapacity(.{
                .id = id,
                .text = owned,
                .line_count = line_count,
                .span = .{ .raw_start = raw_start, .raw_end = raw_start + placeholder.len },
            });
            app.input_runtime.entities.next_paste_id += 1;
            app.shell.render_requests.request(.footer);
        }

        /// Stages the complete structured edit, including immutable upload bytes,
        /// before changing text, selection, registered entities, or image IDs.
        /// Token parsing and punctuation follow the shared image-path grammar.
        fn paste_image_path(app: *App, text: []const u8) !bool {
            const Token = @import("../core/shared/entity_spans.zig").ImageTokenSpan;
            var replacement: std.ArrayList(u8) = .empty;
            defer replacement.deinit(app.alloc);
            var images: std.ArrayList(types.ImageAttachment) = .empty;
            defer {
                for (images.items) |image| image_attachments.discardImageAttachment(app.alloc, image);
                images.deinit(app.alloc);
            }
            var blobs: std.ArrayList(Blob) = .empty;
            defer {
                for (blobs.items) |*blob| blob.deinit(app.alloc);
                blobs.deinit(app.alloc);
            }
            var tokens: std.ArrayList(Token) = .empty;
            defer tokens.deinit(app.alloc);
            const first_id = peek_image_id(app);
            var previous: usize = 0;
            var offset: usize = 0;
            while (offset < text.len) {
                while (offset < text.len and image_attachments.isWhitespace(text[offset])) : (offset += 1) {}
                if (offset == text.len) break;
                const start = offset;
                offset = image_attachments.nextShellTokenEnd(text, start);
                const token = image_attachments.splitImagePathToken(text[start..offset]) orelse continue;
                var image = image_attachments.load_inline_image_attachment(app.alloc, app.workspace_root, token) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    error.ImageTooLarge => {
                        try Renderer.domain_notice(app, "images", .@"error", app_input_messages.text(app.locale, .image_too_large));
                        continue;
                    },
                    else => continue,
                };
                var owns_image = true;
                defer if (owns_image) image_attachments.discardImageAttachment(app.alloc, image);
                image.id = std.math.add(usize, first_id, images.items.len) catch return error.ImageIdOverflow;
                try capture_image(app, &image);
                var blob = try prepare_pasted_blob(app.alloc, image);
                var owns_blob = true;
                defer if (owns_blob) blob.deinit(app.alloc);
                var buf: [32]u8 = undefined;
                const placeholder = try image_attachments.formatImagePlaceholder(&buf, image.id);
                try replacement.appendSlice(app.alloc, text[previous..start]);
                const raw_start = replacement.items.len;
                try replacement.appendSlice(app.alloc, placeholder);
                try replacement.appendSlice(app.alloc, token.suffix);
                try tokens.append(app.alloc, .{ .id = image.id, .span = .{ .raw_start = raw_start, .raw_end = raw_start + placeholder.len } });
                try images.append(app.alloc, image);
                owns_image = false;
                try blobs.append(app.alloc, blob);
                owns_blob = false;
                previous = offset;
            }
            if (images.items.len == 0) return false;
            try replacement.appendSlice(app.alloc, text[previous..]);
            const state = app.input_runtime.replacementState(&app.pending_images);
            if (!state.canReplaceSelectionOrInsert(replacement.items.len, input_limits.composer_bytes)) {
                try report_input_limit(app);
                return true;
            }
            const next_id = std.math.add(usize, first_id, images.items.len) catch return error.ImageIdOverflow;
            try app.input_runtime.edit_state.input.ensureUnusedCapacity(app.alloc, replacement.items.len);
            try app.pending_images.ensureUnusedCapacity(app.alloc, images.items.len);
            try app.input.blobs.ensureUnusedCapacity(app.alloc, blobs.items.len);
            try app.input_runtime.entities.image_tokens.ensureUnusedCapacity(app.alloc, tokens.items.len);
            const start = if (app.input_runtime.edit_state.selectionRange()) |selection| selection.start else app.input_runtime.edit_state.cursor;
            switch (try state.replaceSelectionOrInsertSliceBounded(app.alloc, replacement.items, input_limits.composer_bytes, .preserve)) {
                .inserted => {},
                .inactive, .limit_exceeded => unreachable,
            }
            app.pending_images.appendSliceAssumeCapacity(images.items);
            images.clearRetainingCapacity();
            app.input.blobs.appendSliceAssumeCapacity(blobs.items);
            blobs.clearRetainingCapacity();
            for (tokens.items) |token| {
                app.input_runtime.entities.registerImageTokenAssumeCapacity(.{
                    .id = token.id,
                    .span = .{ .raw_start = start + token.span.raw_start, .raw_end = start + token.span.raw_end },
                });
            }
            app.input.next_image_id = next_id;
            sort_images(app);
            app.input_runtime.historyBoundary(app.alloc);
            app.input_runtime.vertical_navigation.reset();
            app.input_runtime.picker.clearModelPickerFlow();
            app.input_runtime.picker.resetFilePickerIndex();
            app.shell.render_requests.request(.footer);
            // tick pumps uploads after the atomic local edit has committed.
            return true;
        }

        fn prepare_pasted_blob(alloc: Allocator, image: types.ImageAttachment) !Blob {
            const mime = try alloc.dupe(u8, image.media_type);
            errdefer alloc.free(mime);
            const name = try alloc.dupe(u8, std.fs.path.basename(image.path));
            errdefer alloc.free(name);
            const bytes = try read_image_bytes(alloc, image);
            errdefer alloc.free(bytes);
            var digest: [Sha256.digest_length]u8 = undefined;
            const source_path = try alloc.dupe(u8, image.path);
            errdefer alloc.free(source_path);
            Sha256.hash(bytes, &digest, .{});
            return .{
                .image_id = image.id,
                .mime_type = mime,
                .name = name,
                .source_path = source_path,
                .size = bytes.len,
                .bytes = bytes,
                .sha256_hex = std.fmt.bytesToHex(digest, .lower),
            };
        }

        // ── Completion ──────────────────────────────────────────────────

        fn completion_token(app: *App) ?struct { kind: CompletionKind, start: usize, end: usize } {
            const input = app.input_runtime.edit_state.input.items;
            const cursor = app.input_runtime.edit_state.cursor;
            if (app.input_runtime.edit_state.selectionRange() != null) return null;
            if (Provider.has_query(app)) return null;
            // `/model <query>` owns the composer like main's inline model
            // picker: it outranks the `/model` argument slash row, and an
            // Escape dismissal holds until the model trigger changes.
            const picker = &app.input_runtime.picker;
            if (picker.inlinePickerTriggerKind(&app.input_runtime.edit_state) == .model) {
                const query = picker.activeModelPickerQuery(&app.input_runtime.edit_state) orelse return null;
                if (query.stage != .model or cursor != input.len) return null;
                return .{ .kind = .model, .start = query.token_start, .end = input.len };
            }
            if (cursor == input.len) {
                if (command_specs.slashCompletionPrefix(slash_registry(app), input)) |prefix| {
                    if (!app.input_runtime.picker.isInlinePickerSuppressed(.slash)) return .{ .kind = .command, .start = input.len - prefix.len, .end = input.len };
                }
            }
            if (app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state)) |query| {
                return .{ .kind = .file, .start = query.at_offset, .end = query.replace_end };
            }
            var start = cursor;
            while (start > 0 and !std.ascii.isWhitespace(input[start - 1])) start -= 1;
            if (start >= cursor) return null;
            const kind: CompletionKind = switch (input[start]) {
                '@' => .file,
                '$' => .skill,
                '/' => if (start == 0) .command else return null,
                else => {
                    if (std.mem.startsWith(u8, input, "/model ") and start == "/model ".len) return .{ .kind = .model, .start = start, .end = cursor };
                    return null;
                },
            };
            if (kind == .file and app.input_runtime.picker.isInlinePickerSuppressed(.file)) return null;
            if (kind == .skill) {
                for (app.input_runtime.entities.skill_tokens.items) |token| if (token.raw_start == start) return null;
            }
            if (kind == .skill and skill_mention(app) != null) return null;
            return .{ .kind = kind, .start = start, .end = cursor };
        }

        pub fn reset_completions(app: *App) void {
            close_completion(app);
            if (app.input.retained_file_completion) |*retained| retained.deinit(app.alloc);
            app.input.retained_file_completion = null;
        }

        fn close_completion(app: *App) void {
            if (app.input.completion) |*completion| {
                const retain_previous = if (app.input.retained_file_completion) |retained|
                    retained.query.len > completion.query.len and std.mem.startsWith(u8, retained.query, completion.query)
                else
                    false;
                if (completion.kind == .file and completion.loaded and completion.items.items.len > 0 and !retain_previous) {
                    if (app.input.retained_file_completion) |*retained| retained.deinit(app.alloc);
                    completion.request = null;
                    app.input.retained_file_completion = completion.*;
                } else completion.deinit(app.alloc);
            }
            app.input.completion = null;
            app.input.completion_deferred = false;
        }

        fn refresh_completion(app: *App) !void {
            const token = completion_token(app) orelse {
                close_completion(app);
                return;
            };
            const query = app.input_runtime.edit_state.input.items[token.start..token.end];
            if (app.input.completion) |*current| {
                if (current.kind == token.kind and current.start == token.start and std.mem.eql(u8, current.query, query)) return;
            }
            const refresh_index = token.kind == .file and (if (app.input.completion) |current| current.kind != .file or current.start != token.start or current.refresh_index else true);
            close_completion(app);
            app.input.completion_generation +%= 1;
            app.input.completion = .{
                .kind = token.kind,
                .query = try app.alloc.dupe(u8, query),
                .start = token.start,
                .end = token.end,
                .generation = app.input.completion_generation,
                .refresh_index = refresh_index,
            };
            if (token.kind == .file) {
                if (app.input.retained_file_completion) |retained| {
                    if (std.mem.eql(u8, retained.query, query)) {
                        app.input.completion.?.deinit(app.alloc);
                        app.input.completion = retained;
                        app.input.retained_file_completion = null;
                        app.input.completion.?.start = token.start;
                        app.input.completion.?.end = token.end;
                        app.input.completion.?.generation = app.input.completion_generation;
                        app.input.completion.?.refresh_index = refresh_index;
                        app.input.completion.?.refresh_after_ms = 0;
                    }
                }
            }
            if (token.kind == .file) app.input.completion_deferred = true else try send_completion(app);
        }

        fn send_completion(app: *App) !void {
            const completion = &(app.input.completion orelse return);
            if (completion.request != null) return;
            if (completion.refresh_after_ms) |deadline| {
                if (io_mod.milliTimestamp() < deadline) return;
            } else if (completion.loaded) return;
            if (!ready(app)) {
                app.input.completion_deferred = true;
                return;
            }
            const id = app.send("_reirin/complete", .{
                .session_id = app.session_id().?,
                .kind = @tagName(completion.kind),
                .query = completion.query,
                .limit = completion_limit,
                .refresh = completion.refresh_index,
            }) catch |err| {
                if (transport_error(err)) {
                    app.input.completion_deferred = true;
                    return;
                }
                return err;
            };
            app.input.completion_deferred = false;
            completion.refresh_index = false;
            completion.refresh_after_ms = null;
            completion.request = id;
            try app.input.requests.put(app.alloc, id, .{ .complete = completion.generation });
        }

        fn completion_matches(app: *App, completion: *const Completion) bool {
            const token = completion_token(app) orelse return false;
            return token.kind == completion.kind and token.start == completion.start and token.end == completion.end and
                std.mem.eql(u8, app.input_runtime.edit_state.input.items[token.start..token.end], completion.query);
        }

        fn apply_completion(app: *App, generation: u64, result: Value) !void {
            const completion = &(app.input.completion orelse return);
            if (completion.generation != generation) return;
            if (!completion_matches(app, completion)) {
                close_completion(app);
                try refresh_completion(app);
                return;
            }
            completion.request = null;
            const items = field(result, "items") orelse return;
            if (items != .array) return;
            const loading = if (field(result, "loading")) |value| value == .bool and value.bool else false;
            const unavailable = if (field(result, "unavailable")) |value| value == .bool and value.bool else false;
            completion.loaded = !loading or items.array.items.len > 0;
            completion.failed = unavailable;
            completion.directory = if (field(result, "indexed")) |value| value == .bool and !value.bool else false;
            completion.refresh_after_ms = if (loading) io_mod.milliTimestamp() + 50 else null;
            app.input.completion_deferred = loading;
            app.shell.render_requests.request(.footer);
            const source_generation = unsigned(field(result, "generation"));
            const source_count = unsigned(field(result, "source_count"));
            if (source_generation != null and completion.source_generation == source_generation and completion.source_count == source_count and completion.items.items.len == items.array.items.len) return;
            completion.source_generation = source_generation;
            completion.source_count = source_count;
            completion.labels.clearRetainingCapacity();
            completion.file_rows.clearRetainingCapacity();
            for (completion.items.items) |*item| item.deinit(app.alloc);
            completion.items.clearRetainingCapacity();
            for (items.array.items) |item| {
                try completion.items.ensureUnusedCapacity(app.alloc, 1);
                const owned = try CompletionItem.from_wire(app.alloc, completion.kind, item) orelse continue;
                completion.items.appendAssumeCapacity(owned);
            }
            try completion.labels.ensureTotalCapacity(app.alloc, completion.items.items.len);
            try completion.file_rows.ensureTotalCapacity(app.alloc, completion.items.items.len);
            for (completion.items.items) |item| {
                completion.labels.appendAssumeCapacity(item.label);
                const directory = if (item.detail) |detail| std.mem.eql(u8, detail, "directory") else false;
                completion.file_rows.appendAssumeCapacity(.{ .path = item.label, .kind = if (directory) .directory else .file, .matched_spans = item.matched_spans });
            }
            app.shell.render_requests.request(.footer);
            if (completion.kind == .model and app.input_runtime.picker.model_completion_anchor_current) {
                const config = field(app.snapshot() orelse .null, "config") orelse .null;
                const current = string(field(config, "model")) orelse "";
                for (completion.labels.items, 0..) |label, index| {
                    if (std.mem.eql(u8, label, current)) completion.index = index;
                }
            }
            if (completion.kind == .file) telemetry.log(.debug, "input", .{}, "file picker prepared revision={d} count={d} indexed={}", .{ completion.generation, completion.items.items.len, !completion.directory });
        }

        fn slash_prefix(app: *App) ?[]const u8 {
            if (Surfaces.active(app) or app.input_runtime.edit_state.selectionRange() != null or
                app.input_runtime.picker.isInlinePickerSuppressed(.slash)) return null;
            if (Provider.has_query(app)) return null;
            if (app.input.completion) |completion| if (completion.kind == .file or completion.kind == .model) return null;
            // Ownership follows the footer's slash menu, not the cursor: a
            // wrapped-composer arrow may have left it mid-draft.
            if (app.input_runtime.picker.inlinePickerTriggerKind(&app.input_runtime.edit_state) != .slash) return null;
            return command_specs.slashCompletionPrefix(slash_registry(app), app.input_runtime.edit_state.input.items);
        }

        fn accept_slash_completion(app: *App, enter: bool) !bool {
            const prefix = slash_prefix(app) orelse return false;
            const registry = slash_registry(app);
            const skills = Skills.skills(app);
            const count = picker_presentation.mixedSlashCompletionCount(registry, prefix, skills);
            if (count == 0) return false;
            if (enter and registry.matchExact(prefix) != null) return false;
            const index = app.input_runtime.picker.slash_completion_index % count;
            if (picker_presentation.nthMixedSlashCompletionSkill(registry, prefix, skills, index)) |skill| {
                const end = app.input_runtime.edit_state.input.items.len;
                try bind_menu_skill(app, skills, skill, end - prefix.len, end);
                return true;
            }
            const selected = picker_presentation.nthMixedSlashCompletionText(registry, prefix, skills, index) orelse return false;
            const has_args = command_specs.slashCompletionHasArgs(registry, selected);
            const spec = registry.lookup(selected);
            const kind = if (spec) |value| value.kind else null;
            const opens_catalog = if (kind) |value| switch (value) {
                .help, .model, .skills, .settings, .resume_session, .session_tree, .mcp, .provider => true,
                else => false,
            } else false;
            const replacement = if (!enter or (has_args and !opens_catalog))
                try std.fmt.allocPrint(app.alloc, "{s} ", .{selected})
            else
                try app.alloc.dupe(u8, selected);
            defer app.alloc.free(replacement);
            const end = app.input_runtime.edit_state.input.items.len;
            const start = end - prefix.len;
            close_completion(app);
            _ = app.input_runtime.edit_state.beginSelection(start);
            _ = app.input_runtime.edit_state.extendSelection(end);
            try insert_composer(app, replacement);
            app.input_runtime.picker.slash_completion_index = 0;
            app.input_runtime.picker.slash_completion_window_start = 0;
            if (enter and (!has_args or opens_catalog)) try submit(app, ordinary_submit_mode(app));
            return true;
        }

        /// Binds a skill picked from a cached-catalog menu over `[start, end)`.
        /// Only a duplicate-name pick carries a display source, and that
        /// explicit choice is the execution path authority.
        fn bind_menu_skill(app: *App, skills: []const skill_runtime.Skill, skill: skill_runtime.Skill, start: usize, end: usize) !void {
            const input = &app.input_runtime;
            const inserted_len = input.entities.skillTokenInsertedLen(input.edit_state.input.items, end, skill.name);
            if (!input.insertionState().canReplaceRange(start, end, inserted_len, input_limits.composer_bytes)) return report_input_limit(app);
            const source = skill_runtime.skillDisplaySource(skills, skill);
            try input.skillBindingState().bindSkillToken(app.alloc, start, end, skill.name, skill.path, source);
            if (source != null) input.entities.markSkillPathSelected(start);
            close_completion(app);
            input.picker.resetInlinePickerEpisode();
            app.shell.render_requests.request(.footer);
        }

        const Mention = struct { start: usize, query: []const u8, count: usize };

        /// The `$` menu owns the composer row while idle, unborrowed, outside
        /// the provider picker, and matching at least one cached skill.
        fn skill_mention(app: *App) ?Mention {
            if (Provider.has_query(app)) return null;
            return skill_mention_query(app);
        }

        fn skill_mention_query(app: *App) ?Mention {
            if (Surfaces.active(app)) return null;
            const edit = &app.input_runtime.edit_state;
            if (edit.selectionRange() != null) return null;
            const active = app.input_runtime.picker.activeInlineSkillQuery(edit) orelse return null;
            for (app.input_runtime.entities.skill_tokens.items) |token| if (token.raw_start == active.dollar_offset) return null;
            const skills = Skills.skills(app);
            const all = skill_runtime.skillMenuFilterQueryCount(skills, .all, active.query);
            if (all == 0) return null;
            const filter = app.input.skill_mention.source_filter;
            return .{
                .start = active.dollar_offset,
                .query = active.query,
                .count = if (filter == .all) all else skill_runtime.skillMenuFilterQueryCount(skills, filter, active.query),
            };
        }

        /// A changed query restarts selection at the best match; a hidden
        /// menu forgets its filter like the in-process menu's close.
        fn sync_skill_mention(app: *App) void {
            const mention = skill_mention(app) orelse {
                app.input.skill_mention = .{};
                return;
            };
            const menu = &app.input.skill_mention;
            const hash = std.hash.Wyhash.hash(0, mention.query);
            if (menu.query_hash == hash) return;
            menu.query_hash = hash;
            menu.selected_index = 0;
            menu.window_start = 0;
        }

        fn skill_mention_projection(app: *App, mention: Mention) render_input.SkillsMenuProjection {
            const menu = app.input.skill_mention;
            return .{
                .active = true,
                .items = Skills.skills(app),
                .source_filter = menu.source_filter,
                .selected_index = if (mention.count > 0) menu.selected_index % mention.count else 0,
                .window_start = menu.window_start,
                .query = mention.query,
            };
        }

        /// Clamps at both ends and edge-scrolls, like the `/skills` menu.
        fn move_skill_mention(app: *App, delta: i32) bool {
            const mention = skill_mention(app) orelse return false;
            const menu = &app.input.skill_mention;
            if (mention.count > 0) {
                const current: i64 = @intCast(menu.selected_index % mention.count);
                menu.selected_index = @intCast(std.math.clamp(current + delta, 0, @as(i64, @intCast(mention.count)) - 1));
                const rows = skills_menu_presentation.inlineVisibleNavigationRowsForBudget(skill_mention_projection(app, mention), app.input.skills_picker_budget);
                menu.window_start = list_window.updateEdgeStart(menu.window_start, mention.count, menu.selected_index, @max(rows, 1));
            }
            app.input_runtime.vertical_navigation.reset();
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Tab and Shift+Tab wrap over `skill_menu_source_filters`.
        fn cycle_skill_mention(app: *App, delta: i32) bool {
            if (skill_mention(app) == null) return false;
            const menu = &app.input.skill_mention;
            const filters = skill_runtime.skill_menu_source_filters;
            const current = for (filters, 0..) |filter, index| {
                if (filter == menu.source_filter) break index;
            } else 0;
            const next = @mod(@as(i64, @intCast(current)) + delta, @as(i64, filters.len));
            menu.source_filter = filters[@intCast(next)];
            menu.selected_index = 0;
            menu.window_start = 0;
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Shift+Tab outside a menu cycles ask, auto, full access. The host
        /// persists the profile preference and applies it to live sessions,
        /// including a running turn's later tool calls.
        fn toggle_permission_mode(app: *App) !void {
            const config = field(app.snapshot() orelse return, "config") orelse return;
            const current = app.input.permission_mode_pending orelse
                types.PermissionMode.parse(string(field(config, "permission_mode")) orelse return) orelse return;
            const next: types.PermissionMode = switch (current) {
                .ask => .auto,
                .auto => .full_access,
                .full_access => .ask,
            };
            try app.input.requests.ensureUnusedCapacity(app.alloc, 1);
            const id = app.send("_reirin/settings/set", .{
                .session_id = app.session_id(),
                .scope = "profile",
                .workspace_root = app.workspace_root,
                .id = "permission_mode",
                .value = next.id(),
            }) catch |err| {
                if (transport_error(err)) return;
                return err;
            };
            app.input.requests.putAssumeCapacity(id, .permission_mode);
            app.input.permission_mode_pending = next;
        }

        /// Enter binds the highlighted cached skill over `$query`. A filter
        /// with no rows closes the menu and lets Enter submit the draft.
        fn submit_skill_mention(app: *App) !bool {
            const mention = skill_mention(app) orelse return false;
            const menu = app.input.skill_mention;
            app.input.skill_mention = .{};
            const skills = Skills.skills(app);
            const skill = if (mention.count > 0)
                skill_runtime.skillMenuSkillAtQuery(skills, menu.source_filter, mention.query, menu.selected_index % mention.count)
            else
                null;
            const selected = skill orelse {
                app.input_runtime.picker.dismissInlinePicker(.skill);
                return false;
            };
            try bind_menu_skill(app, skills, selected, mention.start, app.input_runtime.edit_state.input.items.len);
            return true;
        }

        fn move_completion(app: *App, delta: i32) bool {
            if (Provider.move(app, delta)) return true;
            if (move_skill_mention(app, delta)) return true;
            const scan = ui_input.scanInputCursorVertical(&app.input_runtime, .down, app.shell.layout.cols, app.pending_images.items);
            const capped = @import("footer/input_presentation.zig").cappedInputRows(scan.total_rows, app.shell.layout.content_bottom, true);
            if (if (capped.input_extra == 0) slash_prefix(app) else null) |prefix| {
                const count = picker_presentation.mixedSlashCompletionCount(slash_registry(app), prefix, Skills.skills(app));
                if (count > 0) {
                    @import("../core/shared/list_window.zig").advanceSelectionRows(
                        &app.input_runtime.picker.slash_completion_index,
                        &app.input_runtime.picker.slash_completion_window_start,
                        count,
                        delta,
                        app.input.slash_picker_rows,
                    );
                    app.input_runtime.vertical_navigation.reset();
                    app.shell.render_requests.request(.footer);
                    return true;
                }
            }
            const completion = &(app.input.completion orelse return false);
            if (completion.kind == .command) return false;
            const count = completion.items.items.len;
            if (count == 0) return completion.kind == .file;
            const current: i64 = @intCast(completion.index);
            completion.index = if (completion.selection_missing) 0 else @intCast(@mod(current + delta, @as(i64, @intCast(count))));
            if (completion.kind == .model) app.input_runtime.picker.model_completion_anchor_current = false;
            completion.selection_missing = false;
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn route_completion_control_byte(app: *App, byte: u8) !bool {
            return switch (byte) {
                10 => move_completion(app, 1),
                11 => move_completion(app, -1),
                else => false,
            };
        }

        fn dismiss_completion(app: *App) bool {
            if (app.input.completion == null) return false;
            const kind: @import("../core/input/picker_state.zig").InlinePickerKind = switch (app.input.completion.?.kind) {
                .file => .file,
                .command => .slash,
                .skill => .skill,
                .model => .model,
            };
            app.input_runtime.picker.dismissInlinePicker(kind);
            close_completion(app);
            return true;
        }

        /// Replaces the completion token with the selected host `insert`.
        fn accept_completion(app: *App, enter: bool) !bool {
            if (try accept_slash_completion(app, enter)) return true;
            const completion = &(app.input.completion orelse return false);
            if (!completion_matches(app, completion)) {
                close_completion(app);
                try refresh_completion(app);
                return true;
            }
            if (completion.kind == .file and (!completion.loaded or !app.input.file_picker_painted)) return true;
            if (completion.kind == .file and (completion.failed or completion.selection_missing)) {
                if (!enter) {
                    completion.loaded = false;
                    completion.failed = false;
                    completion.refresh_index = true;
                    completion.refresh_after_ms = 0;
                    app.input.completion_deferred = true;
                }
                return true;
            }
            if (completion.items.items.len == 0) return false;
            const item = completion.items.items[completion.index % completion.items.items.len];
            if (completion.kind == .file) return accept_file_completion(app, completion, item, enter);
            if (enter and (completion.kind == .command or completion.kind == .model)) {
                // Enter on a complete command name or exact model id submits
                // the typed line; the host commits the model as main does.
                if (std.mem.eql(u8, std.mem.trimEnd(u8, item.insert, " "), std.mem.trim(u8, completion.query, " \t"))) return false;
            }
            if (enter and completion.kind == .model) {
                // Main: Enter on a row chosen from the list opens its effort
                // and Fast steps; the catalog reads the row's capabilities.
                const model = try app.alloc.dupe(u8, item.insert);
                defer app.alloc.free(model);
                try clear_draft_state(app, "model_picker");
                try Settings.open_model_options(app, model);
                return true;
            }
            const start = completion.start;
            const end = completion.end;
            if (completion.kind == .skill) {
                switch (try item.bind_skill(app.alloc, &app.input_runtime, start, end)) {
                    .inactive => return false,
                    .limit_exceeded => try report_input_limit(app),
                    .inserted => {
                        close_completion(app);
                        app.input_runtime.picker.resetInlinePickerEpisode();
                        app.shell.render_requests.request(.footer);
                    },
                }
                return true;
            }
            var replacement: std.ArrayList(u8) = .empty;
            defer replacement.deinit(app.alloc);
            try replacement.appendSlice(app.alloc, item.insert);
            // A completed model id stays at the line end, ready for Enter.
            if (!std.mem.endsWith(u8, item.insert, " ") and completion.kind != .command and completion.kind != .model) try replacement.append(app.alloc, ' ');
            close_completion(app);
            _ = app.input_runtime.edit_state.setCursor(end);
            _ = app.input_runtime.edit_state.beginSelection(start);
            _ = app.input_runtime.edit_state.extendSelection(end);
            try insert_composer(app, replacement.items);
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn accept_file_completion(app: *App, completion: *Completion, item: CompletionItem, enter: bool) !bool {
            const query = app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) orelse return true;
            const directory = if (item.detail) |detail| std.mem.eql(u8, detail, "directory") else false;
            const root = string(field(field(app.snapshot() orelse .null, "session") orelse .null, "workspace_root")) orelse app.workspace_root;
            if (!@import("../core/workspace/path_completion.zig").isCurrentCandidateKind(root, item.label, if (directory) .directory else .file)) {
                completion.selection_missing = true;
                app.shell.render_requests.request(.footer);
                return true;
            }
            const tail = app.input_runtime.edit_state.input.items[query.replace_end..];
            const reuses_terminator = tail.len > 0 and @import("../core/input/picker_state.zig").isFilePickerTerminator(tail[0]);
            const adds_terminator = !directory and !reuses_terminator;
            const encoded = try file_picker_path.encode(app.alloc, item.label, .{
                .quoted = query.quoted,
                .directory = directory,
                .workspace_relative = !completion.directory,
            });
            var replacement = std.ArrayList(u8).fromOwnedSlice(encoded);
            defer replacement.deinit(app.alloc);
            const separator_offset = query.at_offset + replacement.items.len;
            if (adds_terminator) try replacement.append(app.alloc, ' ');
            const cursor = query.at_offset + replacement.items.len + @intFromBool(!directory and reuses_terminator);
            const result = try app.input_runtime.replacementState(&app.pending_images).replaceRangeBounded(app.alloc, .{ .start = query.at_offset, .end = query.replace_end }, replacement.items, cursor, input_limits.composer_bytes);
            if (result == .inserted) {
                if (adds_terminator) app.input_runtime.entities.markFileCompletionSeparator(separator_offset);
                close_completion(app);
                app.shell.render_requests.request(.footer);
            } else if (result == .limit_exceeded) try report_input_limit(app);
            telemetry.log(.debug, "input", .{}, "file picker {s} consumed selected={s}", .{ if (enter) "Enter" else "Tab", if (result == .inserted) "true" else "false" });
            return true;
        }

        fn handle_tab(app: *App) !void {
            if (try Provider.autocomplete(app)) return;
            if (try open_model_picker(app)) return;
            if (cycle_skill_mention(app, 1)) return;
            if (try accept_completion(app, false)) return;
            if (try accept_inline_suggestion(app)) return;
        }

        /// Tab on a bare `/model` stages `/model ` and lists models inline
        /// with the current one preselected, like main; Enter opens the catalog.
        fn open_model_picker(app: *App) !bool {
            if (!@import("../core/input/picker_state.zig").isBareModelCommandAtCursor(&app.input_runtime.edit_state)) return false;
            const before = fingerprint(app);
            close_completion(app);
            try app.input_runtime.textReplacementState().replace(app.alloc, "/model ");
            app.input_runtime.picker.model_completion_anchor_current = true;
            try after_edit(app, before);
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Tab and Right at the end accept the visible ghost suffix: a
        /// non-root `/command` first, then the prompt prediction.
        fn accept_inline_suggestion(app: *App) !bool {
            if (inline_slash_suffix(app)) |suffix| {
                switch (try app.input_runtime.insertionState().insertSliceBounded(app.alloc, suffix, input_limits.composer_bytes, .preserve)) {
                    .inserted, .inactive => {},
                    .limit_exceeded => try report_input_limit(app),
                }
                app.shell.render_requests.request(.footer);
                return true;
            }
            if (app.pending_images.items.len != 0 or app.input_runtime.edit_state.cursor != app.input_runtime.edit_state.input.items.len) return false;
            const suffix = suggestion_suffix(app) orelse return false;
            const owned = try app.alloc.dupe(u8, suffix);
            defer app.alloc.free(owned);
            try insert_composer(app, owned);
            app.input_runtime.prompt_suggestion.clearRetainingCapacity();
            return true;
        }

        /// Ghost completion for a `/command` typed after prose, from the
        /// installed registry. Root slashes belong to the slash menu instead.
        /// The returned suffix borrows the installed command metadata.
        fn inline_slash_suffix(app: *App) ?[]const u8 {
            if (Surfaces.active(app) or Provider.has_query(app)) return null;
            const edit = &app.input_runtime.edit_state;
            if (edit.selectionRange() != null) return null;
            const picker = &app.input_runtime.picker;
            if (picker.inlinePickerTriggerKind(edit) != .slash) return null;
            const query = picker.activeInlineSlashQuery(edit) orelse return null;
            const command = command_specs.firstSlashCompletion(slash_registry(app), query.prefix) orelse return null;
            return command[query.prefix.len..];
        }

        fn request_suggestion(app: *App) !void {
            if (app.input.suggest_inflight != null) {
                app.input.suggest_deferred = true;
                return;
            }
            if (!ready(app)) {
                app.input.suggest_deferred = true;
                return;
            }
            const id = app.send("_reirin/suggest", .{ .session_id = app.session_id().? }) catch |err| {
                if (transport_error(err)) {
                    app.input.suggest_deferred = true;
                    return;
                }
                return err;
            };
            app.input.suggest_deferred = false;
            app.input.suggest_inflight = id;
            try app.input.requests.put(app.alloc, id, .{ .suggest = fingerprint(app) });
        }

        // ── Submit outbox ───────────────────────────────────────────────

        fn is_command_line(text: []const u8) bool {
            if (text.len < 2 or text[0] != '/') return false;
            const end = std.mem.indexOfAny(u8, text, " \t\n") orelse text.len;
            const name = text[1..end];
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return false;
            return true;
        }

        fn command_start(app: *App) ?usize {
            const raw = app.input_runtime.edit_state.input.items;
            var offset: usize = 0;
            while (offset < raw.len and std.ascii.isWhitespace(raw[offset])) : (offset += 1) {}
            for (app.input_runtime.entities.image_tokens.items) |token| {
                if (token.span.raw_start != offset) break;
                offset = token.span.raw_end;
                while (offset < raw.len and std.ascii.isWhitespace(raw[offset])) : (offset += 1) {}
            }
            const text = raw[offset..];
            if (!is_command_line(text)) return null;
            const end = std.mem.indexOfAny(u8, text, " \t\r\n") orelse text.len;
            const known = slash_registry(app).lookup(text[0..end]) != null or std.mem.eql(u8, text[0..end], "/visual");
            // Like main, an unknown `/word` followed by arguments is prose for
            // the model; only a bare unknown `/word` reaches the host notice.
            if (!known and app.input.commands_loaded and std.mem.trim(u8, text[end..], " \t\r\n").len != 0) return null;
            if (offset > 0 and app.pending_images.items.len > 0 and !known) return null;
            return offset;
        }

        fn is_exit_command(app: *App) bool {
            const start = command_start(app) orelse return false;
            const trimmed = std.mem.trim(u8, app.input_runtime.edit_state.input.items[start..], " \t\r\n");
            var words = std.mem.tokenizeAny(u8, trimmed, " \t");
            const command = words.next() orelse return false;
            return std.mem.eql(u8, command, "/quit") or std.mem.eql(u8, command, "/exit");
        }

        fn convert_typed_images(app: *App) !void {
            var offset: usize = 0;
            while (offset < app.input_runtime.edit_state.input.items.len) {
                const raw = app.input_runtime.edit_state.input.items;
                if (std.ascii.isWhitespace(raw[offset])) {
                    offset += 1;
                    continue;
                }
                const end = image_attachments.nextShellTokenEnd(raw, offset);
                if (image_attachments.splitImagePathToken(raw[offset..end]) != null) {
                    const token = try app.alloc.dupe(u8, raw[offset..end]);
                    defer app.alloc.free(token);
                    const cursor = app.input_runtime.edit_state.cursor;
                    _ = app.input_runtime.edit_state.beginSelection(offset);
                    _ = app.input_runtime.edit_state.extendSelection(end);
                    if (try paste_image_path(app, token)) {
                        offset = app.input_runtime.edit_state.cursor;
                        continue;
                    }
                    _ = app.input_runtime.edit_state.setCursor(cursor);
                }
                offset = end;
            }
        }

        fn submit(app: *App, mode: SubmitIntentMode) !void {
            if (Surfaces.composer_owned(app)) return;
            if (daemon_unreachable(app) and command_start(app) == null) return;
            if (!draft_has_state(app)) {
                if (comptime @hasDecl(App, "retry_pending_auth")) app.retry_pending_auth();
                return;
            }
            app.input_runtime.prompt_suggestion.clearRetainingCapacity();
            close_completion(app);
            const raw = app.input_runtime.edit_state.input.items;
            const start = command_start(app);
            if (start) |command_offset| {
                const line = try app.alloc.dupe(u8, std.mem.trim(u8, raw[command_offset..], " \t\r\n"));
                var owns_line = true;
                defer if (owns_line) app.alloc.free(line);
                if (app.input.prompt_history_enabled) try app.input_runtime.composer_history.record(app.alloc, max_prompt_history, line, &.{}, &.{}, &.{}, &.{}, &.{});
                app.input_runtime.composer_history.resetNavigation(app.alloc);
                if (app.pending_images.items.len > 0 and command_offset > 0) {
                    _ = try app.input_runtime.replacementState(&app.pending_images).replaceRangeBounded(app.alloc, .{ .start = command_offset, .end = raw.len }, "", command_offset, input_limits.composer_bytes);
                } else try clear_draft_state(app, "command");
                app.input.fingerprint = fingerprint(app);
                if (try execute_local_command(app, line)) return record_local_command(app, line);
                try app.draft_changed();
                try app.input.outbox.append(app.alloc, .{ .command = line });
                owns_line = false;
                return pump_outbox(app);
            }
            if (comptime @hasDecl(App, "awaiting_auth")) {
                if (app.awaiting_auth()) return;
            }
            if (std.mem.trim(u8, raw, " \t\r\n").len == 0 and app.pending_images.items.len == 0) return;
            try convert_typed_images(app);
            try record_history(app);
            try freeze_submit(app, mode);
            try pump_outbox(app);
        }

        /// Freezes the composer at the keypress and clears it immediately, so
        /// subsequent typing belongs to the next draft.
        fn freeze_submit(app: *App, mode: SubmitIntentMode) !void {
            try app.input.outbox.ensureUnusedCapacity(app.alloc, 1);
            var frozen: FrozenComposer = .{ .stash = composer_stash.State.capture(app.input_runtime.composerStashView()) };
            app.input_runtime.entities.next_paste_id = frozen.stash.entities.next_paste_id;
            frozen.images = app.pending_images;
            app.pending_images = .empty;
            frozen.blobs = app.input.blobs;
            app.input.blobs = .empty;
            app.input.outbox.appendAssumeCapacity(.{ .submit = .{ .mode = mode, .composer = frozen } });
            app.input.fingerprint = fingerprint(app);
            app.shell.render_requests.request(.footer);
        }

        /// Prompts keep the composer while no daemon can take them; local
        /// commands (`/quit`) still run.
        fn daemon_unreachable(app: *const App) bool {
            return if (comptime @hasDecl(App, "daemon_unreachable")) app.daemon_unreachable() else false;
        }

        fn daemon_stopped(app: *const App) bool {
            return if (comptime @hasField(App, "connection_state")) app.connection_state == .stopped else false;
        }

        fn submit_background(app: *App) !void {
            if (Surfaces.composer_owned(app)) return;
            if (daemon_unreachable(app)) return;
            if (comptime @hasDecl(App, "awaiting_auth")) {
                if (app.awaiting_auth()) return;
            }
            const text = try draft_text(app, app.alloc);
            defer app.alloc.free(text);
            if (std.mem.trim(u8, text, " \t\r\n").len == 0 and app.pending_images.items.len == 0) {
                try Renderer.domain_notice(app, "input", .neutral, app_settings_messages.text(app.locale, .background_needs_draft));
                app.shell.render_requests.request(.footer);
                return;
            }
            app.input_runtime.prompt_suggestion.clearRetainingCapacity();
            try record_history(app);
            try freeze_submit(app, .background);
            try pump_outbox(app);
        }

        /// Dispatches unsent intents in order once uploads and attach are ready.
        fn pump_outbox(app: *App) !void {
            while (app.input.outbox.items.len > 0) {
                if (!ready(app) or Surfaces.active(app)) return;
                if (app.submit_inflight != null) return;
                const head = &app.input.outbox.items[0];
                switch (head.*) {
                    .command => |line| {
                        app.execute_command(line) catch |err| {
                            if (transport_error(err)) return;
                            var removed = app.input.outbox.orderedRemove(0);
                            removed.deinit(app.alloc);
                            return err;
                        };
                        var removed = app.input.outbox.orderedRemove(0);
                        removed.deinit(app.alloc);
                    },
                    .submit => |*pending| {
                        if (pending.composer.pending_uploads()) return;
                        try dispatch_submit(app);
                    },
                }
            }
        }

        /// Hands the immutable payload frozen at the original keypress to the
        /// controller; the newer live composer is never read or replaced.
        fn dispatch_submit(app: *App) !void {
            const queued = &app.input.outbox.items[0].submit;
            var draft = try project_draft(app.alloc, &queued.composer.stash.edit, &queued.composer.stash.entities, queued.composer.blobs.items);
            defer draft.deinit();
            const mode: App.SubmitMode = switch (queued.mode) {
                .prompt => .prompt,
                .background => .background,
                .steer => .steer,
                .follow_up => .follow_up,
            };
            try app.input.submitted.ensureUnusedCapacity(app.alloc, 1);
            const id = app.submit_draft(mode, draft.value) catch |err| {
                if (err == error.OutOfMemory) return err;
                try restore_frozen(app, &app.input.outbox.items[0].submit.composer);
                var failed = app.input.outbox.orderedRemove(0);
                failed.deinit(app.alloc);
                try report_error(app, err);
                try app.draft_changed();
                return;
            };
            const sent = app.input.outbox.orderedRemove(0);
            app.input.submitted.appendAssumeCapacity(.{ .id = id, .composer = sent.submit.composer });
        }

        /// A definite admission consumes only that exact retained original.
        pub fn submission_admitted(app: *App, id: u64) void {
            for (app.input.submitted.items, 0..) |submission, index| {
                if (submission.id != id) continue;
                var admitted = app.input.submitted.orderedRemove(index);
                admitted.composer.deinit(app.alloc);
                return;
            }
        }

        /// Restores the original local entities, never their expanded wire text.
        /// Direct protocol submissions have no retained composer and return false.
        pub fn restore_submitted(app: *App, id: u64) !bool {
            for (app.input.submitted.items, 0..) |*submission, index| {
                if (submission.id != id) continue;
                try restore_frozen(app, &submission.composer);
                var restored = app.input.submitted.orderedRemove(index);
                restored.composer.deinit(app.alloc);
                return true;
            }
            return false;
        }

        /// Moves the frozen editor back verbatim, or prefixes its registered raw
        /// representation before newer edits. All fallible reserves precede moves.
        fn restore_frozen(app: *App, frozen: *FrozenComposer) !void {
            if (frozen.stash.edit.input.items.len == 0 and frozen.images.items.len == 0 and frozen.stash.entities.detached_skills.items.len == 0) return;
            const input = &app.input_runtime;
            if (!draft_has_state(app)) {
                const next_paste_id = input.entities.next_paste_id;
                release_images(app);
                frozen.stash.restore(app.alloc, input.composerStashView());
                input.entities.next_paste_id = @max(input.entities.next_paste_id, next_paste_id);
                app.pending_images = frozen.images;
                frozen.images = .empty;
                app.input.blobs = frozen.blobs;
                frozen.blobs = .empty;
            } else {
                const newer_len = input.edit_state.input.items.len;
                const text = frozen.stash.edit.input.items;
                const separator: []const u8 = if (newer_len > 0) "\n\n" else "";
                const prefix_len = try std.math.add(usize, text.len, separator.len);
                const merged_len = try std.math.add(usize, newer_len, prefix_len);
                const entities = &frozen.stash.entities;
                try input.edit_state.input.ensureTotalCapacity(app.alloc, merged_len);
                try input.entities.pasted_blocks.ensureUnusedCapacity(app.alloc, entities.pasted_blocks.items.len);
                try input.entities.image_tokens.ensureUnusedCapacity(app.alloc, entities.image_tokens.items.len);
                try input.entities.skill_tokens.ensureUnusedCapacity(app.alloc, entities.skill_tokens.items.len);
                try input.entities.detached_skills.ensureUnusedCapacity(app.alloc, entities.detached_skills.items.len);
                try app.pending_images.ensureUnusedCapacity(app.alloc, frozen.images.items.len);
                try app.input.blobs.ensureUnusedCapacity(app.alloc, frozen.blobs.items.len);
                try input.entities.prependSelectionOrder(try entities.nextSelectionOrder());

                input.edit_state.input.items.len = merged_len;
                std.mem.copyBackwards(u8, input.edit_state.input.items[prefix_len..], input.edit_state.input.items[0..newer_len]);
                @memcpy(input.edit_state.input.items[0..text.len], text);
                @memcpy(input.edit_state.input.items[text.len..prefix_len], separator);
                input.edit_state.cursor += prefix_len;
                if (input.edit_state.selection_anchor) |*anchor| anchor.* += prefix_len;
                input.entities.shiftForInsert(app.alloc, 0, prefix_len);
                if (input.entities.pending_auto_separator) |*pending| {
                    pending.raw_offset += prefix_len;
                    switch (pending.owner) {
                        .file => {},
                        .skill => |*offset| offset.* += prefix_len,
                    }
                }
                inline for (.{ &input.edit_history.undo_stack, &input.edit_history.redo_stack }) |stack| {
                    for (stack.items) |*entry| {
                        entry.start += prefix_len;
                        entry.cursor_before += prefix_len;
                        entry.cursor_after += prefix_len;
                    }
                }
                input.entities.pasted_blocks.insertSliceAssumeCapacity(0, entities.pasted_blocks.items);
                input.entities.image_tokens.insertSliceAssumeCapacity(0, entities.image_tokens.items);
                input.entities.skill_tokens.insertSliceAssumeCapacity(0, entities.skill_tokens.items);
                input.entities.detached_skills.insertSliceAssumeCapacity(0, entities.detached_skills.items);
                input.entities.next_paste_id = @max(input.entities.next_paste_id, entities.next_paste_id);
                entities.pasted_blocks.clearRetainingCapacity();
                entities.image_tokens.clearRetainingCapacity();
                entities.skill_tokens.clearRetainingCapacity();
                entities.detached_skills.clearRetainingCapacity();
                app.pending_images.appendSliceAssumeCapacity(frozen.images.items);
                frozen.images.clearRetainingCapacity();
                app.input.blobs.appendSliceAssumeCapacity(frozen.blobs.items);
                frozen.blobs.clearRetainingCapacity();
                sort_images(app);
                input.vertical_navigation.reset();
            }
            app.input.fingerprint = fingerprint(app);
            try Provider.refresh(app);
            app.shell.render_requests.request(.footer);
        }

        // ── Local commands ──────────────────────────────────────────────

        pub fn execute_local_command(app: *App, line: []const u8) !bool {
            if (try Catalogs.execute_local_command(app, line)) return true;
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            var words = std.mem.tokenizeAny(u8, trimmed, " \t");
            const command = words.next() orelse return false;
            if (slash_registry(app).lookup(command)) |spec| {
                switch (spec.kind orelse return false) {
                    .image => {
                        const arg = std.mem.trim(u8, trimmed[command.len..], " \t\r\n");
                        if (arg.len == 0) {
                            try attach_clipboard_image(app, true);
                        } else if (std.mem.eql(u8, arg, "clear")) {
                            try image_commands.Commands(App).clearPending(app);
                        } else {
                            const before = app.pending_images.items.len;
                            try image_commands.Commands(App).attachPath(app, arg);
                            for (app.pending_images.items[before..]) |image| try adopt_image_blob(app, image);
                        }
                        return true;
                    },
                    else => {},
                }
            }
            // Bare `/model` opens the picker locally even mid-turn; the host
            // command FIFO would hold it until the turn settles. The picker
            // still reads host models, and its commit is an ordinary command.
            if (std.ascii.eqlIgnoreCase(command, "/model") and words.next() == null) return Catalogs.open(app, "model_picker");
            if (std.mem.eql(u8, command, "/quit") or std.mem.eql(u8, command, "/exit")) {
                app.should_exit = true;
                return true;
            }
            if (std.mem.eql(u8, command, "/copy")) {
                try copy_last_reply(app);
                return true;
            }
            // The viewer is client-local: `/visual [id]` never reaches the host.
            if (std.mem.eql(u8, command, "/visual")) {
                const id = words.next();
                try Surfaces.open_visual_viewer(app, id);
                return true;
            }
            return false;
        }

        fn copy_last_reply(app: *App) !void {
            const text = last_assistant_text(app) orelse
                return Renderer.domain_notice(app, "clipboard", .neutral, app_commands_messages.text(app.locale, .copy_no_reply));
            const copied = clipboard().copy(text) catch false;
            if (copied) {
                try Renderer.domain_notice(app, "clipboard", .neutral, app_commands_messages.text(app.locale, .copy_success));
            } else {
                try Renderer.domain_notice(app, "clipboard", .@"error", app_commands_messages.text(app.locale, .copy_failed));
            }
        }

        fn last_assistant_text(app: *App) ?[]const u8 {
            const snapshot = app.snapshot() orelse return null;
            const blocks = field(snapshot, "blocks") orelse return null;
            if (blocks != .array) return null;
            var index = blocks.array.items.len;
            while (index > 0) {
                index -= 1;
                const block = blocks.array.items[index];
                const kind = string(field(block, "kind")) orelse continue;
                if (!std.mem.eql(u8, kind, "assistant")) continue;
                const text = string(field(block, "text")) orelse continue;
                if (text.len > 0) return text;
            }
            return null;
        }

        /// Approved `/trace` BlobRef: download the finalized bytes through
        /// `_reirin/blob/get`, then copy those exact bytes on the client.
        pub fn copy_trace(app: *App, blob: Value) !void {
            const blob_id = string(field(blob, "blob_id")) orelse return error.InvalidCommandOutcome;
            const mime = string(field(blob, "mime_type")) orelse return error.InvalidCommandOutcome;
            const size = unsigned(field(blob, "size")) orelse return error.InvalidCommandOutcome;
            if (app.input.trace) |*old| old.deinit(app.alloc);
            app.input.trace = null;
            const owned_id = try app.alloc.dupe(u8, blob_id);
            errdefer app.alloc.free(owned_id);
            const owned_mime = try app.alloc.dupe(u8, mime);
            errdefer app.alloc.free(owned_mime);
            const name = if (string(field(blob, "name"))) |value| try app.alloc.dupe(u8, value) else null;
            app.input.trace = .{ .blob_id = owned_id, .mime_type = owned_mime, .name = name, .size = size };
            try request_trace_window(app);
        }

        fn request_trace_window(app: *App) !void {
            const trace = &(app.input.trace orelse return);
            const offset: u64 = trace.bytes.items.len;
            const id = app.send("_reirin/blob/get", .{ .blob_id = trace.blob_id, .offset = offset, .length = blob_get_bytes }) catch |err| {
                if (transport_error(err)) {
                    try trace_failed(app);
                    return;
                }
                return err;
            };
            trace.request = id;
            try app.input.requests.put(app.alloc, id, .trace_get);
        }

        fn trace_failed(app: *App) !void {
            if (app.input.trace) |*trace| trace.deinit(app.alloc);
            app.input.trace = null;
            try Renderer.domain_notice(app, "trace", .@"error", app_commands_messages.text(app.locale, .trace_unavailable));
        }

        fn apply_trace_window(app: *App, result: Value) !void {
            const trace = &(app.input.trace orelse return);
            trace.request = null;
            const data = string(field(result, "data_b64")) orelse return trace_failed(app);
            const eof = if (field(result, "eof")) |v| v == .bool and v.bool else false;
            const decoder = std.base64.standard.Decoder;
            const len = decoder.calcSizeForSlice(data) catch return trace_failed(app);
            if (trace.bytes.items.len + len > trace.size) return trace_failed(app);
            try trace.bytes.ensureUnusedCapacity(app.alloc, len);
            const dest = trace.bytes.unusedCapacitySlice()[0..len];
            decoder.decode(dest, data) catch return trace_failed(app);
            trace.bytes.items.len += len;
            if (!eof) return request_trace_window(app);
            if (trace.bytes.items.len != trace.size) return trace_failed(app);
            try publish_trace(app);
        }

        /// Copy finalized Markdown bytes through native, JS-host, or SSH OSC52
        /// text clipboard delivery; no temporary file or file reference.
        fn publish_trace(app: *App) !void {
            var trace = app.input.trace.?;
            app.input.trace = null;
            defer trace.deinit(app.alloc);
            const copied = trace.copy(clipboard()) catch false;
            if (copied) {
                try Renderer.domain_notice(app, "trace", .neutral, app_commands_messages.text(app.locale, .trace_copied));
            } else {
                try Renderer.domain_notice(app, "trace", .@"error", app_commands_messages.text(app.locale, .copy_failed));
            }
        }

        /// The renderer sections only this terminal knows, sent with `/trace`
        /// so the host's report carries them where main writes them.
        pub fn trace_client_sections(app: *App, alloc: Allocator) ![]u8 {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try trace_report.writeRendererState(app.locale, &out.writer, alloc, &app.shell);
            try trace_report.writeRendererEvents(app.locale, &out.writer, alloc);
            return out.toOwnedSlice();
        }

        // ── Controller callbacks ────────────────────────────────────────

        pub fn on_connected(app: *App) !void {
            app.input.history_requested = false;
            app.input.commands_requested = false;
            if (app.input.skills_session) |session| app.alloc.free(session);
            app.input.skills_session = null;
            if (app.send("_reirin/history/list", .{ .workspace_root = app.workspace_root, .limit = max_prompt_history })) |id| {
                try app.input.requests.put(app.alloc, id, .history_list);
                app.input.history_requested = true;
            } else |err| if (!transport_error(err)) return err;
            try request_commands(app);
            try pump_uploads(app);
        }

        pub fn on_response(app: *App, id: u64, result: Value) !bool {
            const removed = app.input.requests.fetchRemove(id) orelse return false;
            switch (removed.value) {
                .history_list => try install_history(app, result),
                .command_list => |locale| if (locale == app.locale) {
                    try install_commands(app, result);
                },
                .complete => |generation| try apply_completion(app, generation, result),
                .suggest => |requested_fingerprint| {
                    app.input.suggest_inflight = null;
                    app.input_runtime.prompt_suggestion.clearRetainingCapacity();
                    if (requested_fingerprint == fingerprint(app)) {
                        if (string(field(result, "text"))) |text| try app.input_runtime.prompt_suggestion.appendSlice(app.alloc, text);
                    }
                    app.shell.render_requests.request(.footer);
                },
                .cancel, .retract => |generation| {
                    const retract = removed.value == .retract;
                    if (retract) app.input.retract_inflight = null else app.input.cancel_inflight = null;
                    if (field(result, "restored_draft")) |draft| {
                        if (draft == .object) {
                            try install_restored_response(app, result, generation);
                        } else if (retract and generation == app.edit_generation and !draft_has_state(app)) {
                            try recall_history(app, -1);
                        }
                    }
                },
                .blob_put => try on_blob_put(app, id, result),
                .blob_chunk => try on_blob_chunk(app, id),
                .trace_get => try apply_trace_window(app, result),
                .permission_mode => app.input.permission_mode_pending = null,
            }
            return true;
        }

        pub fn on_request_failed(app: *App, id: u64, err: anyerror) !bool {
            const removed = app.input.requests.fetchRemove(id) orelse return false;
            switch (removed.value) {
                .history_list, .command_list => {},
                .complete => |generation| if (app.input.completion) |*completion| {
                    if (completion.generation == generation) {
                        completion.request = null;
                        completion.failed = true;
                        completion.loaded = true;
                        app.shell.render_requests.request(.footer);
                    }
                },
                .suggest => app.input.suggest_inflight = null,
                .cancel => {
                    app.input.cancel_inflight = null;
                    return false;
                },
                .retract => {
                    app.input.retract_inflight = null;
                    return false;
                },
                .blob_put, .blob_chunk => {
                    if (blob_by_request(app, id)) |blob| try fail_blob(app, blob, err);
                },
                .trace_get => try trace_failed(app),
                .permission_mode => {
                    // The caller reports the host's localized settings failure.
                    app.input.permission_mode_pending = null;
                    return false;
                },
            }
            return true;
        }

        fn install_restored_response(app: *App, result: Value, generation: u64) !void {
            const draft = field(result, "restored_draft") orelse return;
            if (draft != .object) return;
            const revision = unsigned(field(draft, "revision")) orelse return error.InvalidDraft;
            // A broadcast can precede the response. Never prepend originals a
            // second time after that authoritative revision was installed.
            if (app.installed_draft_revision) |installed| if (installed >= revision) return;
            app.draft_revision = @max(app.draft_revision, revision);
            if (!app.draft_dirty and generation == app.edit_generation and
                app.draft_inflight == null and app.submit_inflight == null)
            {
                try replace_draft(app, draft);
                app.installed_draft_revision = revision;
                return;
            }
            // These are original queue segments, not the authoritative draft's
            // already-merged suffix, which may belong to another client.
            const restored = field(result, "restored") orelse return error.InvalidDraft;
            if (restored != .array) return error.InvalidDraft;
            var index = restored.array.items.len;
            while (index > 0) {
                index -= 1;
                try restore_submission(app, restored.array.items[index]);
            }
            app.installed_draft_revision = revision;
            if (restored.array.items.len > 0) try app.draft_changed();
        }

        fn install_history(app: *App, result: Value) !void {
            const entries = field(result, "entries") orelse return;
            if (entries != .array) return;
            var texts: std.ArrayList([]const u8) = .empty;
            defer texts.deinit(app.alloc);
            for (entries.array.items) |entry| {
                const text = string(field(entry, "text")) orelse continue;
                try texts.append(app.alloc, text);
            }
            try app.input_runtime.composer_history.installTextEntries(app.alloc, texts.items);
        }

        pub fn install_commands(app: *App, result: Value) !void {
            const commands = field(result, "commands") orelse return;
            if (commands != .array) return;
            var installed: std.ArrayList(SlashCommand) = .empty;
            errdefer {
                for (installed.items) |*command| command.deinit(app.alloc);
                installed.deinit(app.alloc);
            }
            for (commands.array.items) |command| {
                const name = string(field(command, "name")) orelse continue;
                var aliases: std.ArrayList([]u8) = .empty;
                errdefer {
                    for (aliases.items) |alias| app.alloc.free(alias);
                    aliases.deinit(app.alloc);
                }
                if (field(command, "aliases")) |list| if (list == .array) for (list.array.items) |alias| {
                    const value = string(alias) orelse continue;
                    try aliases.append(app.alloc, try app.alloc.dupe(u8, value));
                };
                try installed.ensureUnusedCapacity(app.alloc, 1);
                const owned_name = try app.alloc.dupe(u8, name);
                errdefer app.alloc.free(owned_name);
                const args = try app.alloc.dupe(u8, string(field(command, "args")) orelse "");
                errdefer app.alloc.free(args);
                const description = try app.alloc.dupe(u8, string(field(command, "description")) orelse "");
                errdefer app.alloc.free(description);
                const category = try app.alloc.dupe(u8, string(field(command, "category")) orelse "");
                errdefer app.alloc.free(category);
                const help = if (args.len > 0) try std.fmt.allocPrint(app.alloc, "{s} {s}", .{ name, args }) else try app.alloc.dupe(u8, name);
                errdefer app.alloc.free(help);
                const owned_aliases = try aliases.toOwnedSlice(app.alloc);
                installed.appendAssumeCapacity(.{ .name = owned_name, .aliases = owned_aliases, .args = args, .description = description, .category = category, .help = help });
            }
            var specs: std.ArrayList(command_specs.SlashSpec) = .empty;
            errdefer specs.deinit(app.alloc);
            try specs.ensureTotalCapacity(app.alloc, installed.items.len);
            for (installed.items) |command| {
                // The local kind is only a rendering tag. Rows, labels, aliases,
                // and execution always come from the installed host catalog.
                const known = builtin_commands.slash_registry.lookup(command.name);
                specs.appendAssumeCapacity(.{
                    .kind = if (known) |spec| spec.kind else null,
                    .command = command.name,
                    .aliases = command.aliases,
                    .show_aliases_in_completion = if (known) |spec| spec.show_aliases_in_completion else true,
                    .help_entry = command.help,
                    .completion_description = command.description,
                    .presentation_category = std.meta.stringToEnum(command_specs.SlashPresentationCategory, command.category),
                    .has_args = command.args.len > 0,
                });
            }
            for (app.input.commands.items) |*command| command.deinit(app.alloc);
            app.input.commands.deinit(app.alloc);
            app.input.commands = installed;
            app.input.command_specs.deinit(app.alloc);
            app.input.command_specs = specs;
            app.input.commands_locale = app.locale;
            app.input.commands_loaded = true;
            app.shell.render_requests.request(.footer);
        }

        pub fn slash_registry(app: *const App) command_specs.SlashRegistry {
            return .{ .commands = app.input.command_specs.items };
        }

        fn request_commands(app: *App) !void {
            if (app.send("_reirin/command/list", @as(struct {}, .{}))) |id| {
                try app.input.requests.put(app.alloc, id, .{ .command_list = app.locale });
                app.input.commands_requested = true;
                app.input.commands_locale = app.locale;
            } else |err| if (!transport_error(err)) return err;
        }

        pub fn tick(app: *App, now_ms: i64) !void {
            if (app.tsp) |*session| {
                if (session.flushPendingInputOnTimeout()) |forwarded| {
                    for (forwarded.slice()) |fwd_byte| {
                        try handle_non_tsp_input_byte(app, fwd_byte);
                        if (app.should_exit) return;
                    }
                }
            }
            expire_gestures(app, now_ms);
            if (app.connection_state == .connected and app.input.commands_locale != app.locale) try request_commands(app);
            try flush_terminal_action(app, now_ms, input_escape_timeout_ms);
            try collect_native_clear_probe_facts(app, now_ms);
            if (ready(app)) {
                if (app.input.completion_deferred) try send_completion(app);
                if (app.input.suggest_deferred) try request_suggestion(app);
                try sync_skills(app);
                try pump_outbox(app);
            }
            if (app.connection_state == .connected) try pump_uploads(app);
        }

        fn flush_terminal_action(app: *App, now_ms: i64, timeout_ms: i64) !void {
            const flush_now_ms = if (timeout_ms == 0)
                @max(now_ms, app.terminal_input_runtime.terminal_action_decoder.started_ms)
            else
                now_ms;
            const ingress = app.terminal_input_runtime.flushTerminalAction(flush_now_ms, timeout_ms, paste_active(app));
            if (ingress.event) |event| switch (event) {
                .action => |decoded| if (decoded.action == .escape) {
                    disarm_ctrl_c(app, "semantic_action");
                    if (!(try Surfaces.route_input(app, event)) and !(try Renderer.route_action(app, .escape)) and !Surfaces.active(app)) {
                        try resolve_escape(app, decoded.cancel_pending, now_ms);
                    }
                },
                else => _ = try route_ingress(app, ingress),
            };
        }

        /// Requests the host skills catalog once per attached session; the
        /// slash menu and its acceptance share that one cache.
        fn sync_skills(app: *App) !void {
            const session = app.session_id() orelse return;
            if (app.input.skills_session) |current| if (std.mem.eql(u8, current, session)) return;
            const owned = try app.alloc.dupe(u8, session);
            errdefer app.alloc.free(owned);
            Skills.request_skills(app) catch |err| {
                if (!transport_error(err)) return err;
                app.alloc.free(owned);
                return;
            };
            if (app.input.skills_session) |previous| app.alloc.free(previous);
            app.input.skills_session = owned;
        }

        pub fn next_wake_ms(app: *App) ?i64 {
            var next: ?i64 = gesture_state.nextExpiryMs(app.input_runtime.gestures);
            if (app.terminal_input_runtime.terminal_action_decoder.flushDeadlineMs(input_escape_timeout_ms)) |deadline| {
                next = if (next) |current| @min(current, deadline) else deadline;
            }
            if (app.connection_state == .connected) if (app.input.completion) |completion| if (completion.refresh_after_ms) |deadline| {
                next = if (next) |current| @min(current, deadline) else deadline;
            };
            return next;
        }

        /// Projects composer-owned footer state. Host command metadata comes
        /// from the installed `_reirin/command/list` response.
        pub fn fill_footer(app: *App, ctx: *render_input.RenderContext) void {
            ctx.slash_registry = slash_registry(app);
            ctx.skills_menu.items = Skills.skills(app);
            // The provider picker and the `$` menu own the composer row, so
            // neither shares it with a prediction or host skill ghost suffix.
            const provider_active = Provider.has_query(app);
            const mention = if (provider_active) null else skill_mention_query(app);
            if (mention) |active| ctx.skills_menu = skill_mention_projection(app, active);
            const scan = ui_input.scanInputCursorVertical(&app.input_runtime, .down, app.shell.layout.cols, app.pending_images.items);
            const capped = @import("footer/input_presentation.zig").cappedInputRows(scan.total_rows, app.shell.layout.content_bottom, true);
            const banner_rows = @import("footer/surface_frame.zig").clampSteeringBannerRows(
                render_input.pendingBannerRows(ctx.*, app.shell.layout.cols),
                app.shell.layout.rows,
                true,
                @import("footer/paint_plan.zig").composerTopChromeRows(),
                capped.input_extra,
            );
            app.input.slash_picker_rows = @import("footer/picker_presentation.zig").slashMenuSelectableRows(app.shell.layout.rows, capped.input_extra, banner_rows);
            app.input.skills_picker_budget = picker_presentation.inlinePickerRowBudget(app.shell.layout.rows, capped.input_extra, banner_rows);
            ctx.ctrl_c_pending = app.input_runtime.gestures.ctrlCExitArmed();
            ctx.esc_clear_armed = app.input_runtime.gestures.escapeClearArmed();
            ctx.esc_interrupt_armed = app.input_runtime.gestures.escapeInterruptArmed();
            // A non-root `/command` ghost outranks the prompt prediction.
            if (!provider_active and mention == null) {
                if (inline_slash_suffix(app)) |suffix| {
                    ctx.inline_completion_suffix = suffix;
                } else if (app.pending_images.items.len == 0 and !app.running() and app.input_runtime.edit_state.cursor == app.input_runtime.edit_state.input.items.len) {
                    ctx.inline_completion_suffix = suggestion_suffix(app) orelse "";
                }
            }
            const completion = &(app.input.completion orelse return);
            switch (completion.kind) {
                .file => {
                    ctx.file_query_active = true;
                    ctx.file_completions = completion.file_rows.items;
                    ctx.file_completion_index = if (completion.items.items.len > 0) completion.index % completion.items.items.len else 0;
                    ctx.file_completion_has_selection = completion.items.items.len > 0;
                    ctx.file_completion_anchor = completion.start;
                    ctx.file_completion_window_start = app.input_runtime.picker.file_completion_window_start;
                    ctx.file_completions_loading = !completion.loaded;
                    ctx.file_completions_failed = completion.failed;
                    if (completion.failed) ctx.file_completion_status = if (completion.directory) app_render_messages.text(app.locale, .directory_unavailable) else app_render_messages.text(app.locale, .files_unavailable);
                    if (completion.selection_missing) {
                        ctx.file_completion_has_selection = false;
                        ctx.file_completion_status = app_render_messages.text(app.locale, .selection_unavailable);
                    }
                },
                .model => {
                    ctx.model_query_active = true;
                    ctx.model_completions = completion.labels.items;
                    ctx.model_completion_index = if (completion.items.items.len > 0) completion.index % completion.items.items.len else 0;
                    ctx.model_completion_window_start = app.input_runtime.picker.model_completion_window_start;
                    ctx.model_completion_anchor = completion.start;
                    ctx.model_completions_loading = !completion.loaded;
                    ctx.model_completions_failed = completion.failed;
                },
                // Root slash rows render from `slash_registry` and own the
                // composer row without a ghost suffix, like main.
                .command => {},
                .skill => {
                    // A single host `$` match offers its ghost suffix.
                    if (completion.items.items.len == 0) return;
                    const item = completion.items.items[completion.index % completion.items.items.len];
                    if (std.mem.startsWith(u8, item.insert, completion.query) and completion.end == app.input_runtime.edit_state.input.items.len) {
                        ctx.inline_completion_suffix = item.insert[completion.query.len..];
                    }
                },
            }
        }

        pub fn footer_committed(app: *App, committed: bool, file_picker_painted: bool) void {
            if (committed) app.input.file_picker_painted = file_picker_painted;
        }
    };
}

// Real client/controller fixtures; no terminal or transport is started.
fn image_test_app(alloc: Allocator, workspace: []const u8) !@import("../core/app/daemon_app.zig").App {
    const connection = try @import("../client/connection.zig").Connection.create(alloc, .{});
    errdefer connection.destroy();
    const root = try alloc.dupe(u8, workspace);
    return .{
        .alloc = alloc,
        .connection = connection,
        .shell = @import("transcript/runtime.zig").TranscriptRuntime.init(std.Io.File.stdout()),
        .store = @import("../client/store.zig").SessionStore.init(alloc),
        .workspace_root = root,
        .environment = std.process.Environ.Map.init(alloc),
        .locale = .en,
    };
}

fn image_test_attachment(alloc: Allocator) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, alloc,
        \\{"blob_id":"image-blob","mime_type":"image/png","size":12,"name":"photo.png"}
    , .{});
}

test "daemon input empty CtrlB keeps the running turn and explains it needs a message" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "", " \t\r\n " }) |text| {
        var snapshot = try std.json.parseFromSlice(Value, alloc, "{\"session\":{\"session_id\":\"empty-background\",\"running\":true}}", .{});
        defer snapshot.deinit();
        var app = try image_test_app(alloc, "/tmp");
        defer app.deinit();
        app.store.snapshot = snapshot.value;
        defer app.store.snapshot = null;
        try app.input_runtime.edit_state.setText(alloc, text);
        try Runtime(@TypeOf(app)).loop_handle_byte(&app, 2);
        try std.testing.expectEqualStrings(text, app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.input.outbox.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.intents.queue.items.len);
        // Like main: `* input: Type a message before starting a new foreground turn with Ctrl+B.`
        try std.testing.expectEqual(@as(usize, 1), app.render.notices.items.len);
        try std.testing.expectEqualStrings("input", app.render.notices.items[0].topic);
        try std.testing.expectEqualStrings(app_settings_messages.text(.en, .background_needs_draft), app.render.notices.items[0].body);
        try std.testing.expect(app.running());
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    }
}

test "daemon input one Escape cancels desktop control but not an ordinary running turn" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |desktop| {
        var snapshot = try std.json.parseFromSlice(Value, alloc, "{\"session\":{\"session_id\":\"escape-test\",\"running\":true}}", .{});
        defer snapshot.deinit();
        var app = try image_test_app(alloc, "/tmp");
        defer app.deinit();
        app.store.snapshot = snapshot.value;
        defer app.store.snapshot = null;
        app.attached = true;
        app.connection_state = .connected;
        if (desktop) {
            try app.shell.lifecycle_state.ensureRecordCapacity(alloc);
            const call_id = try alloc.dupe(u8, "desktop-call");
            app.shell.lifecycle_state.putOwnedRecord(.{ .turn_id = 1, .call_id = call_id }, null, .desktop, 1, .authoritative);
        }
        try Runtime(@TypeOf(app)).resolve_escape(&app, false, 1);
        try std.testing.expectEqual(desktop, app.input.cancel_inflight != null);
        try std.testing.expectEqual(!desktop, app.input_runtime.gestures.escapeInterruptArmed());
    }
}

test "daemon input image paste preserves multiple paths suffix punctuation and missing paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "one.png", .data = "\x89PNG\r\n\x1a\nrest" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "two image.png", .data = "\x89PNG\r\n\x1a\nrest" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var app = try image_test_app(alloc, root);
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try std.testing.expect(try Input.paste_image_path(&app, "before one.png,\n@\"two image.png\"?! missing.png after"));
    try std.testing.expectEqualStrings("before [Image #1],\n[Image #2]?! missing.png after", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), app.pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 3), app.input.next_image_id);
    try std.testing.expectEqual(@as(usize, 2), app.input.blobs.items.len);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\nrest", app.input.blobs.items[0].bytes.?);
    for (app.input_runtime.entities.image_tokens.items) |token| {
        const bytes = app.input_runtime.edit_state.input.items[token.span.raw_start..token.span.raw_end];
        try std.testing.expectEqual(@as(usize, "[Image #1]".len), bytes.len);
        try std.testing.expectEqual(@as(u8, ']'), bytes[bytes.len - 1]);
    }
}

test "daemon input image draft roundtrip binds exact spans not repeated typed lookalikes" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    var attachment = try image_test_attachment(alloc);
    defer attachment.deinit();
    _ = try Input.insert_plain(&app, "[Image #1] ");
    _ = try Input.insert_remote_image(&app, attachment.value);
    _ = try Input.insert_plain(&app, " [Image #1] ");
    _ = try Input.insert_remote_image(&app, attachment.value);
    var draft = try Input.project_draft(alloc, &app.input_runtime.edit_state, &app.input_runtime.entities, app.input.blobs.items);
    defer draft.deinit();
    const expected = "[Image #1] [Image #1] [Image #1] [Image #2]";
    try std.testing.expectEqualStrings(expected, string(field(draft.value, "text")).?);
    const attachments = field(draft.value, "attachments").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), attachments.len);
    try std.testing.expectEqual(@as(?u64, 11), unsigned(field(field(attachments[0], "span").?, "start")));
    try std.testing.expectEqual(@as(?u64, 21), unsigned(field(field(attachments[0], "span").?, "end")));
    try std.testing.expectEqual(@as(?u64, 33), unsigned(field(field(attachments[1], "span").?, "start")));
    try Input.replace_draft(&app, draft.value);
    const roundtrip = try Input.draft_text(&app, alloc);
    defer alloc.free(roundtrip);
    try std.testing.expectEqualStrings("[Image #1] [Image #3] [Image #1] [Image #4]", roundtrip);
    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 11), app.input_runtime.entities.image_tokens.items[0].span.raw_start);
    try std.testing.expectEqual(@as(usize, 33), app.input_runtime.entities.image_tokens.items[1].span.raw_start);
}

test "daemon input image projection spans follow expanded paste and omitted unavailable images" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    var attachment = try image_test_attachment(alloc);
    defer attachment.deinit();
    try Input.insert_pasted_block(&app, "expanded\ntext ");
    _ = try Input.insert_remote_image(&app, attachment.value);
    app.input.blobs.items[0].status = .unavailable;
    _ = try Input.insert_remote_image(&app, attachment.value);
    var draft = try Input.project_draft(alloc, &app.input_runtime.edit_state, &app.input_runtime.entities, app.input.blobs.items);
    defer draft.deinit();
    try std.testing.expectEqualStrings("expanded\ntext [Image #2]", string(field(draft.value, "text")).?);
    const attachments = field(draft.value, "attachments").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), attachments.len);
    try std.testing.expectEqual(@as(?u64, "expanded\ntext ".len), unsigned(field(field(attachments[0], "span").?, "start")));
    try std.testing.expectEqual(@as(?u64, "expanded\ntext [Image #2]".len), unsigned(field(field(attachments[0], "span").?, "end")));
}

test "daemon input image draft without authoritative spans leaves typed badges literal" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    var draft = try std.json.parseFromSlice(Value, alloc,
        \\{"text":"typed [Image #1] [Image #1]","attachments":[{"blob_id":"b","mime_type":"image/png","size":1,"span":null}],"skills":[]}
    , .{});
    defer draft.deinit();
    try Input.replace_draft(&app, draft.value);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
    const text = try Input.draft_text(&app, alloc);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("[Image #1]typed [Image #1] [Image #1]", text);
}

test "daemon input image preattach submit freezes payload and reaches submit_draft with history exclusion metadata" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    var attachment = try image_test_attachment(alloc);
    defer attachment.deinit();
    _ = try Input.insert_plain(&app, "frozen ");
    _ = try Input.insert_remote_image(&app, attachment.value);
    try Input.submit(&app, .follow_up);
    try std.testing.expect(!app.attached);
    try std.testing.expectEqual(@as(usize, 1), app.input.outbox.items.len);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    _ = try Input.insert_plain(&app, "newer [Image #1]");
    try Input.dispatch_submit(&app);
    try std.testing.expectEqual(@as(usize, 0), app.input.outbox.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.intents.queue.items.len);
    const submission = app.intents.queue.items[0].submission;
    try std.testing.expectEqual(@TypeOf(app).SubmitMode.follow_up, submission.mode);
    try std.testing.expectEqualStrings("frozen [Image #1]", string(field(submission.draft.value, "text")).?);
    // The host excludes durable history by this array, not placeholder text.
    const attachments = field(submission.draft.value, "attachments").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), attachments.len);
    try std.testing.expectEqualStrings("image-blob", string(field(attachments[0], "blob_id")).?);
    try std.testing.expectEqual(@as(?u64, 7), unsigned(field(field(attachments[0], "span").?, "start")));
    try std.testing.expectEqualStrings("newer [Image #1]", app.input_runtime.edit_state.input.items);
}

fn image_paste_allocation_case(alloc: Allocator, root: []const u8) !void {
    var app = try image_test_app(alloc, root);
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.input_runtime.edit_state.setText(alloc, "abcde");
    _ = app.input_runtime.selectionState().begin(1);
    _ = app.input_runtime.selectionState().extend(4);
    app.input.next_image_id = 7;
    const pasted = Input.paste_image_path(&app, "one.png, one.png?!") catch |err| {
        try std.testing.expectEqualStrings("abcde", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 4), app.input_runtime.edit_state.cursor);
        const selection = app.input_runtime.edit_state.selectionRange().?;
        try std.testing.expectEqual(@as(usize, 1), selection.start);
        try std.testing.expectEqual(@as(usize, 4), selection.end);
        try std.testing.expectEqual(@as(usize, 0), app.pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.input.blobs.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.image_tokens.items.len);
        try std.testing.expectEqual(@as(usize, 7), app.input.next_image_id);
        return err;
    };
    try std.testing.expect(pasted);
    try std.testing.expectEqualStrings("a[Image #7], [Image #8]?!e", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.edit_state.selectionRange() == null);
    try std.testing.expectEqual(@as(usize, 2), app.pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 9), app.input.next_image_id);
}

test "daemon input image paste stays atomic across every allocation failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "one.png", .data = "\x89PNG\r\n\x1a\nrest" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var probe = std.testing.FailingAllocator.init(alloc, .{});
    try image_paste_allocation_case(probe.allocator(), root);
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);
    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        image_paste_allocation_case(failing.allocator(), root) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        };
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "daemon input image paste rejects the whole overbudget edit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "one.png", .data = "\x89PNG\r\n\x1a\nrest" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var app = try image_test_app(alloc, root);
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.input_runtime.edit_state.input.resize(alloc, input_limits.composer_bytes - "[Image #1]".len);
    @memset(app.input_runtime.edit_state.input.items, 'x');
    app.input_runtime.edit_state.cursor = 2;
    app.input.next_image_id = 7;
    try std.testing.expect(try Input.paste_image_path(&app, "one.png one.png"));
    try std.testing.expectEqual(@as(usize, input_limits.composer_bytes - "[Image #1]".len), app.input_runtime.edit_state.input.items.len);
    try std.testing.expect(std.mem.allEqual(u8, app.input_runtime.edit_state.input.items, 'x'));
    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 7), app.input.next_image_id);
    try std.testing.expectEqual(@as(usize, 0), app.pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input.blobs.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.image_tokens.items.len);
}

fn start_upload_allocation_case(alloc: Allocator, path: []const u8) !void {
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    // Connected without a started transport: pump_uploads really sends.
    app.connection_state = .connected;
    var media_type = "image/png".*;
    var image_path: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(image_path[0..path.len], path);
    const image: types.ImageAttachment = .{ .id = 3, .path = image_path[0..path.len], .media_type = &media_type };
    Input.start_upload(&app, image) catch |err| {
        // Once appended, the blob alone owns its strings; they stay readable.
        if (Input.find_blob(&app, image.id)) |blob| {
            try std.testing.expectEqualStrings("image/png", blob.mime_type);
            try std.testing.expectEqualStrings(std.fs.path.basename(path), blob.name.?);
            try std.testing.expectEqualStrings(path, blob.source_path.?);
        }
        return err;
    };
    try std.testing.expectEqual(@as(usize, 1), app.input.blobs.items.len);
}

test "daemon input start_upload keeps appended blob ownership across every allocation failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "one.png", .data = "\x89PNG\r\n\x1a\nrest" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const present = try std.fs.path.join(alloc, &.{ root, "one.png" });
    defer alloc.free(present);
    const missing = try std.fs.path.join(alloc, &.{ root, "missing.png" });
    defer alloc.free(missing);
    for ([_][]const u8{ present, missing }) |path| {
        var probe = std.testing.FailingAllocator.init(alloc, .{});
        try start_upload_allocation_case(probe.allocator(), path);
        try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);
        for (0..probe.alloc_index) |fail_index| {
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
            start_upload_allocation_case(failing.allocator(), path) catch |err| {
                // The unavailable notice formats through an allocating writer.
                try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
            };
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}

test "OSC52 clipboard preserves exact bytes across base64 chunk boundaries" {
    const alloc = std.testing.allocator;
    var payload: [8194]u8 = undefined;
    for (&payload, 0..) |*byte, index| byte.* = @truncate(index);
    for ([_]usize{ 0, 1, 2, 3, 3071, 3072, 3073, payload.len }) |len| {
        var output: std.Io.Writer.Allocating = .init(alloc);
        defer output.deinit();
        try write_osc52(&output.writer, payload[0..len]);
        const bytes = output.written();
        try std.testing.expect(std.mem.startsWith(u8, bytes, "\x1b]52;c;"));
        try std.testing.expectEqual(@as(u8, 7), bytes[bytes.len - 1]);
        const encoded = bytes["\x1b]52;c;".len .. bytes.len - 1];
        const decoder = std.base64.standard.Decoder;
        const decoded = try alloc.alloc(u8, try decoder.calcSizeForSlice(encoded));
        defer alloc.free(decoded);
        try decoder.decode(decoded, encoded);
        try std.testing.expectEqualSlices(u8, payload[0..len], decoded);
    }
}

test "native profile uses OSC52 over SSH and unavailable profile stays unavailable" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const Native = Runtime(struct {});
    try std.testing.expect(Native.clipboard().copy_fn == native_host.clipboard.copy_fn);
    try environment.put("SSH_CONNECTION", "client 123 server 22");
    try std.testing.expect(Native.clipboard().copy_fn == copy_osc52);
    const Disabled = Runtime(struct {
        pub const host_profile = blk: {
            var profile = runtime_profile.native;
            profile.clipboard = false;
            profile.js_host_clipboard = false;
            break :blk profile;
        };
    });
    try std.testing.expect(Disabled.clipboard().copy_fn == host.unavailable_clipboard.copy_fn);
}

test "finalized trace publishes payload bytes rather than file or blob references" {
    const Capture = struct {
        expected: []const u8,
        copied: bool = false,
        copied_file: bool = false,

        fn copy(raw: ?*anyopaque, bytes: []const u8) host.ClipboardError!bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.copied = std.mem.eql(u8, self.expected, bytes);
            return self.copied;
        }

        fn copy_file(raw: ?*anyopaque, _: Allocator, _: []const u8) host.ClipboardError!bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.copied_file = true;
            return false;
        }
    };
    const alloc = std.testing.allocator;
    const payload = "# Final trace\n\nExact bytes: 界\x00\xff\r\n";
    var trace: TraceDownload = .{
        .blob_id = try alloc.dupe(u8, "blob-not-the-payload"),
        .mime_type = try alloc.dupe(u8, "text/markdown"),
        .name = try alloc.dupe(u8, "/private/not-a-file-reference.md"),
        .size = payload.len,
    };
    defer trace.deinit(alloc);
    try trace.bytes.appendSlice(alloc, payload);
    var capture: Capture = .{ .expected = payload };
    try std.testing.expect(try trace.copy(.{ .context = &capture, .copy_fn = Capture.copy, .copy_file_fn = Capture.copy_file }));
    try std.testing.expect(capture.copied);
    try std.testing.expect(!capture.copied_file);
}

test "skill completion owns host metadata and binds the authoritative path and source" {
    const alloc = std.testing.allocator;
    var item = blk: {
        var parsed = try std.json.parseFromSlice(Value, alloc,
            \\{"label":"review","insert":"$review","detail":"workspace review","path":"/workspace/.reirin/skills/review/SKILL.md","display_source":"workspace_reirin"}
        , .{ .allocate = .alloc_always });
        defer parsed.deinit();
        break :blk (try CompletionItem.from_wire(alloc, .skill, parsed.value)).?;
    };
    defer item.deinit(alloc);
    var input: @import("../core/input/runtime.zig").Runtime = .{};
    defer input.deinit(alloc);
    try input.textReplacementState().replace(alloc, "use $rev");
    try std.testing.expectEqual(editor_state.InsertResult.inserted, try item.bind_skill(alloc, &input, 4, 8));
    try std.testing.expectEqualStrings("use $review ", input.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), input.entities.skill_tokens.items.len);
    const token = input.entities.skill_tokens.items[0];
    try std.testing.expectEqualStrings("review", token.name);
    try std.testing.expectEqualStrings("/workspace/.reirin/skills/review/SKILL.md", token.path);
    try std.testing.expectEqual(@as(?skill_contract.SkillSource, .workspace_reirin), token.display_source);
    try std.testing.expectEqual(@as(usize, 4), token.raw_start);
    try std.testing.expectEqual(@as(usize, 11), token.raw_end);
    try std.testing.expect(token.owns_trailing_separator);
}

test "skill completion never invents an absent or empty host token path" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        \\{"label":"review","insert":"$review"}
        ,
        \\{"label":"review","insert":"$review","path":""}
        ,
        \\{"label":"review","insert":"$review","path":"/real/review","display_source":"invented_source"}
        ,
    }) |json| {
        var parsed = try std.json.parseFromSlice(Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expect((try CompletionItem.from_wire(alloc, .skill, parsed.value)) == null);
    }
}

test "daemon input vertical shortcuts keep sticky columns and extend selection" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    app.shell.layout.cols = 80;
    app.shell.layout.content_bottom = 20;
    try app.input_runtime.edit_state.setText(app.alloc, "abcdef\nxy\nabcdef");
    try Input.route_shortcut(&app, .{ .move = .{ .kind = .visual_up } });
    try std.testing.expectEqual(@as(usize, "abcdef\nxy".len), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, 6), app.input_runtime.vertical_navigation.preferredColumn());
    try Input.route_shortcut(&app, .{ .move = .{ .kind = .visual_up } });
    try std.testing.expectEqual(@as(usize, 6), app.input_runtime.edit_state.cursor);
    try Input.route_shortcut(&app, .{ .move = .{ .kind = .visual_down, .extend_selection = true } });
    try Input.route_shortcut(&app, .{ .move = .{ .kind = .visual_down, .extend_selection = true } });
    try std.testing.expectEqual(app.input_runtime.edit_state.input.items.len, app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, 6), app.input_runtime.edit_state.selection_anchor);
    try Input.route_shortcut(&app, .{ .move = .{ .kind = .line_start } });
    try std.testing.expectEqual(@as(?usize, null), app.input_runtime.vertical_navigation.preferredColumn());
}

test "daemon input page shortcuts use visible row budget and never recall history" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    app.shell.layout.cols = 80;
    app.shell.layout.content_bottom = 10;
    try app.input_runtime.composer_history.installTextEntries(app.alloc, &.{"history"});
    try app.input_runtime.edit_state.setText(app.alloc, "line0\nline1\nline2\nline3\nline4\nline5\nline6");
    const end = app.input_runtime.edit_state.cursor;
    try Input.route_shortcut(&app, .{ .move = .{ .kind = .page_up, .extend_selection = true } });
    try std.testing.expectEqual(@as(usize, "line0".len), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, end), app.input_runtime.edit_state.selection_anchor);
    _ = app.input_runtime.edit_state.setCursor(0);
    try Input.route_shortcut(&app, .{ .move = .{ .kind = .page_up } });
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
    try std.testing.expect(app.input_runtime.composer_history.activeIndex() == null);
}

test "daemon input plain arrows traverse multiline recall before crossing history entries" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    app.shell.layout.cols = 80;
    app.shell.layout.content_bottom = 20;
    try app.input_runtime.composer_history.installTextEntries(app.alloc, &.{ "older", "first\nsecond" });
    try app.input_runtime.edit_state.setText(app.alloc, "draft");
    _ = app.input_runtime.edit_state.setCursor(0);
    try Input.vertical_or_history(&app, -1);
    try std.testing.expectEqualStrings("first\nsecond", app.input_runtime.edit_state.input.items);
    try Input.vertical_or_history(&app, -1);
    try std.testing.expectEqual(@as(usize, "first".len), app.input_runtime.edit_state.cursor);
    try Input.vertical_or_history(&app, -1);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
    try Input.vertical_or_history(&app, -1);
    try std.testing.expectEqualStrings("older", app.input_runtime.edit_state.input.items);
    try Input.modified_history(&app, 1);
    try std.testing.expectEqualStrings("first\nsecond", app.input_runtime.edit_state.input.items);
}

test "daemon input submission restoration preserves newer selection undo and literal newline joins" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.input_runtime.edit_state.setText(app.alloc, "newer draft");
    try app.input_runtime.insertionState().insertSlice(app.alloc, "!", .preserve);
    _ = app.input_runtime.edit_state.beginSelection(2);
    _ = app.input_runtime.edit_state.extendSelection(7);
    app.input_runtime.vertical_navigation.preferred_column = 5;
    app.input_runtime.entities.pending_auto_separator = .{ .raw_offset = 5, .owner = .{ .skill = 1 } };
    var draft = try std.json.parseFromSlice(Value, app.alloc,
        \\{"text":"first\n\nsecond\n","attachments":[],"skills":[]}
    , .{});
    defer draft.deinit();
    try Input.restore_submission(&app, draft.value);
    const prefix = "first\n\nsecond\n\n\n";
    try std.testing.expectEqualStrings(prefix ++ "newer draft!", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, prefix.len + 7), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, prefix.len + 2), app.input_runtime.edit_state.selection_anchor);
    const entry = app.input_runtime.edit_history.peekUndo().?;
    try std.testing.expectEqual(@as(usize, prefix.len + "newer draft".len), entry.start);
    try std.testing.expectEqual(@as(usize, prefix.len + "newer draft".len), entry.cursor_before);
    try std.testing.expectEqual(@as(usize, prefix.len + "newer draft!".len), entry.cursor_after);
    try std.testing.expectEqual(@as(usize, prefix.len + 5), app.input_runtime.entities.pending_auto_separator.?.raw_offset);
    try std.testing.expectEqual(@as(usize, prefix.len + 1), app.input_runtime.entities.pending_auto_separator.?.owner.skill);
    try std.testing.expectEqual(@as(?usize, null), app.input_runtime.vertical_navigation.preferredColumn());
    try std.testing.expect(try app.input_runtime.undoState().undo(app.alloc));
    try std.testing.expectEqualStrings(prefix ++ "newer draft", app.input_runtime.edit_state.input.items);
}

test "daemon input empty submission restoration places cursor at restored end" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    var draft = try std.json.parseFromSlice(Value, app.alloc,
        \\{"text":"queued\n","attachments":[],"skills":[]}
    , .{});
    defer draft.deinit();
    try Runtime(@TypeOf(app)).restore_submission(&app, draft.value);
    try std.testing.expectEqualStrings("queued\n", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "queued\n".len), app.input_runtime.edit_state.cursor);
}

test "daemon input authoritative restored response replaces unchanged draft without duplicating suffix" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.input_runtime.edit_state.setText(app.alloc, "shared draft");
    var result = try std.json.parseFromSlice(Value, app.alloc,
        \\{"restored_draft":{"revision":7,"text":"queued\n\nshared draft","attachments":[],"skills":[]},"restored":[{"text":"queued","attachments":[],"skills":[]}]}
    , .{});
    defer result.deinit();
    try Input.install_restored_response(&app, result.value, app.edit_generation);
    try std.testing.expectEqualStrings("queued\n\nshared draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?u64, 7), app.installed_draft_revision);
    try std.testing.expectEqual(@as(u64, 7), app.draft_revision);
    try std.testing.expect(!app.draft_dirty);
}

test "daemon input restored response prepends only original segments before newer local edits" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.input_runtime.edit_state.setText(app.alloc, "local edit");
    app.edit_generation = 2;
    app.draft_dirty = true;
    var result = try std.json.parseFromSlice(Value, app.alloc,
        \\{"restored_draft":{"revision":7,"text":"first\n\nsecond\n\nother window","attachments":[],"skills":[]},"restored":[{"text":"first","attachments":[],"skills":[]},{"text":"second","attachments":[],"skills":[]}]}
    , .{});
    defer result.deinit();
    try Input.install_restored_response(&app, result.value, 1);
    try std.testing.expectEqualStrings("first\n\nsecond\n\nlocal edit", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(u64, 3), app.edit_generation);
    try std.testing.expectEqual(@as(?u64, 7), app.installed_draft_revision);
    try std.testing.expect(app.draft_dirty);
}

test "daemon input broadcast before restored response does not duplicate restored originals" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    var result = try std.json.parseFromSlice(Value, app.alloc,
        \\{"restored_draft":{"revision":7,"text":"queued\n\nshared draft","attachments":[],"skills":[]},"restored":[{"text":"queued","attachments":[],"skills":[]}]}
    , .{});
    defer result.deinit();
    try Input.replace_draft(&app, field(result.value, "restored_draft").?);
    app.installed_draft_revision = 7;
    app.draft_revision = 7;
    try app.input_runtime.insertionState().insertSlice(app.alloc, " newer", .preserve);
    app.edit_generation = 1;
    app.draft_dirty = true;
    try Input.install_restored_response(&app, result.value, 0);
    try std.testing.expectEqualStrings("queued\n\nshared draft newer", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(u64, 1), app.edit_generation);
}

test "daemon input empty retract response falls back to history without a second retract" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.input_runtime.composer_history.installTextEntries(app.alloc, &.{"recalled"});
    const request: u64 = 42;
    try app.input.requests.put(app.alloc, request, .{ .retract = app.edit_generation });
    app.input.retract_inflight = request;
    var result = try std.json.parseFromSlice(Value, app.alloc,
        \\{"restored_draft":null,"restored":[]}
    , .{});
    defer result.deinit();
    try std.testing.expect(try Input.on_response(&app, request, result.value));
    try std.testing.expectEqualStrings("recalled", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input.retract_inflight == null);
    try std.testing.expectEqual(@as(usize, 0), app.input.requests.count());
}

test "daemon input empty retract response preserves edits typed while request was pending" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.input_runtime.composer_history.installTextEntries(app.alloc, &.{"recalled"});
    const request: u64 = 42;
    try app.input.requests.put(app.alloc, request, .{ .retract = app.edit_generation });
    app.input.retract_inflight = request;
    try app.input_runtime.edit_state.setText(app.alloc, "newer local text");
    app.edit_generation += 1;
    app.draft_dirty = true;
    var result = try std.json.parseFromSlice(Value, app.alloc,
        \\{"restored_draft":null,"restored":[]}
    , .{});
    defer result.deinit();
    try std.testing.expect(try Input.on_response(&app, request, result.value));
    try std.testing.expectEqualStrings("newer local text", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.composer_history.activeIndex() == null);
    try std.testing.expect(app.input.retract_inflight == null);
}

test "daemon input native clear leaves resize-owned parser deadlines untouched" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.terminal_input_runtime.terminal_cursor_probe.begin(.ansi_tagged, 0);
    try Input.collect_native_clear_probe_facts(&app, 1000);
    try std.testing.expectEqual(.probe_timed_out, app.terminal_input_runtime.terminal_cursor_probe.poll(1000));
    try std.testing.expect(!app.terminal_input_runtime.native_clear_probe.disabled());
}

test "daemon input native clear timeout replays held composer exactly once" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.terminal_input_runtime.native_clear_probe.begin(app.alloc, 1, 'x');
    try app.terminal_input_runtime.terminal_cursor_probe.begin(.ansi_tagged, 0);
    try Input.collect_native_clear_probe_facts(&app, 1000);
    try std.testing.expectEqualStrings("x", app.input_runtime.edit_state.input.items);
    try std.testing.expect(!app.terminal_input_runtime.native_clear_probe.active());
    try Input.collect_native_clear_probe_facts(&app, 1001);
    try std.testing.expectEqualStrings("x", app.input_runtime.edit_state.input.items);
}

test "daemon input installed slash rows retain host metadata and replace old catalog" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    var result = try std.json.parseFromSlice(Value, app.alloc,
        \\{"commands":[{"name":"/installed-only","aliases":["/installed"],"args":"[target]","description":"host description","category":"extensions"}]}
    , .{});
    defer result.deinit();
    try Input.install_commands(&app, result.value);
    const registry = Input.slash_registry(&app);
    try std.testing.expectEqual(@as(usize, 1), registry.commands.len);
    try std.testing.expect(registry.lookup("/help") == null);
    const installed = registry.lookup("/installed").?;
    try std.testing.expectEqualStrings("host description", installed.completion_description.?);
    try std.testing.expectEqualStrings("/installed-only [target]", installed.help_entry.?);
    try std.testing.expectEqual(command_specs.SlashPresentationCategory.extensions, installed.presentation_category.?);
    var empty = try std.json.parseFromSlice(Value, app.alloc, "{\"commands\":[]}", .{});
    defer empty.deinit();
    try Input.install_commands(&app, empty.value);
    try std.testing.expectEqual(@as(usize, 0), Input.slash_registry(&app).commands.len);
}

test "daemon input sends an unknown slash word with arguments as a prompt like main" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    var result = try std.json.parseFromSlice(Value, app.alloc,
        \\{"commands":[{"name":"/model","aliases":["/m"],"args":"[id]","description":"model","category":"session"}]}
    , .{});
    defer result.deinit();
    try Input.install_commands(&app, result.value);
    const cases = [_]struct { text: []const u8, command: bool }{
        .{ .text = "/foo bar baz", .command = false },
        .{ .text = "  /foo\tbar", .command = false },
        .{ .text = "/foo", .command = true },
        .{ .text = "/foo  ", .command = true },
        .{ .text = "/model local/m2", .command = true },
        .{ .text = "/m local/m2", .command = true },
    };
    for (cases) |case| {
        try app.input_runtime.edit_state.setText(app.alloc, case.text);
        try std.testing.expectEqual(case.command, Input.command_start(&app) != null);
    }
    // Until the host catalog arrives no slash line can be judged unknown.
    app.input.commands_loaded = false;
    try app.input_runtime.edit_state.setText(app.alloc, "/foo bar baz");
    try std.testing.expect(Input.command_start(&app) != null);
}

test "daemon input ignores stale contextual prediction response" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.input_runtime.edit_state.setText(app.alloc, "rename");
    try app.input.requests.put(app.alloc, 17, .{ .suggest = Input.fingerprint(&app) });
    try app.input_runtime.edit_state.setText(app.alloc, "rename x");
    var result = try std.json.parseFromSlice(Value, app.alloc, "{\"text\":\" the helper\"}", .{});
    defer result.deinit();
    try std.testing.expect(try Input.on_response(&app, 17, result.value));
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.prompt_suggestion.items.len);
}

test "skill draft spans roundtrip through expanded paste omitted images and preserved IDs" {
    const alloc = std.testing.allocator;
    var source = try image_test_app(alloc, "/tmp");
    defer source.deinit();
    const Input = Runtime(@TypeOf(source));
    var attachment = try image_test_attachment(alloc);
    defer attachment.deinit();
    source.input.next_image_id = 9;
    _ = try Input.insert_remote_image(&source, attachment.value);
    source.input.blobs.items[0].status = .unavailable;
    try Input.insert_pasted_block(&source, "literal $review\n");
    _ = try Input.insert_remote_image(&source, attachment.value);
    _ = try Input.insert_plain(&source, " ");
    const position = source.input_runtime.edit_state.cursor;
    try source.input_runtime.skillBindingState().bindSkillToken(alloc, position, position, "review", "/workspace/review/SKILL.md", .workspace_reirin);
    _ = try Input.insert_plain(&source, "tail $review");
    var target = try image_test_app(alloc, "/tmp");
    defer target.deinit();
    target.input.next_image_id = 123;
    {
        var draft = try Input.project_draft(alloc, &source.input_runtime.edit_state, &source.input_runtime.entities, source.input.blobs.items);
        defer draft.deinit();
        const text = "literal $review\n[Image #10] $review tail $review";
        try std.testing.expectEqualStrings(text, string(field(draft.value, "text")).?);
        const tokens = field(draft.value, "skill_tokens").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), tokens.len);
        try std.testing.expectEqual(@as(?u64, "literal $review\n[Image #10] ".len), unsigned(field(tokens[0], "start")));
        try std.testing.expectEqual(@as(?u64, "literal $review\n[Image #10] $review".len), unsigned(field(tokens[0], "end")));
        try std.testing.expectEqualStrings("/workspace/review/SKILL.md", string(field(tokens[0], "path")).?);
        try Input.replace_draft(&target, draft.value);
    }
    try std.testing.expectEqualStrings("literal $review\n[Image #123] $review tail $review", target.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), target.input_runtime.entities.skill_tokens.items.len);
    const token = target.input_runtime.entities.skill_tokens.items[0];
    try std.testing.expectEqual("literal $review\n[Image #123] ".len, token.raw_start);
    try std.testing.expectEqualStrings("review", token.name);
    try std.testing.expectEqualStrings("/workspace/review/SKILL.md", token.path);
    try std.testing.expectEqual(@as(?skill_contract.SkillSource, .workspace_reirin), token.display_source);
    try std.testing.expect(token.owns_trailing_separator);
    const projected = try Input.draft_skill_tokens(&target, alloc);
    defer alloc.free(projected);
    try std.testing.expectEqual(@as(u32, "literal $review\n[Image #123] ".len), projected[0].start);
}

test "draft snapshot projects the borrowed real draft rather than the active query" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    for ([_][]const u8{ "", "real draft" }) |real| {
        try app.input_runtime.edit_state.setText(alloc, real);
        var stash = composer_stash.State.capture(app.input_runtime.composerStashView());
        defer stash.deinit(alloc);
        try app.input_runtime.edit_state.setText(alloc, "resume query");
        const query_cursor = app.input_runtime.edit_state.cursor;
        {
            var draft = try Input.draft_snapshot(&app, alloc, &stash);
            defer draft.deinit();
            try std.testing.expectEqualStrings(real, string(field(draft.value, "text")).?);
            try std.testing.expectEqual(@as(usize, 0), field(draft.value, "attachments").?.array.items.len);
            try std.testing.expectEqual(@as(usize, 0), field(draft.value, "skills").?.array.items.len);
        }
        {
            var live = try Input.draft_snapshot(&app, alloc, null);
            defer live.deinit();
            try std.testing.expectEqualStrings("resume query", string(field(live.value, "text")).?);
        }
        try std.testing.expectEqualStrings("resume query", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(query_cursor, app.input_runtime.edit_state.cursor);
        try std.testing.expectEqualStrings(real, stash.edit.input.items);
        app.input_runtime.inputResetState().clearCurrent(alloc);
    }
}

test "draft snapshot of a stash preserves rich entities exactly as the live projection" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    var attachment = try image_test_attachment(alloc);
    defer attachment.deinit();
    app.input.next_image_id = 9;
    _ = try Input.insert_remote_image(&app, attachment.value);
    app.input.blobs.items[0].status = .unavailable;
    try Input.insert_pasted_block(&app, "literal $review\n");
    _ = try Input.insert_remote_image(&app, attachment.value);
    _ = try Input.insert_plain(&app, " ");
    const position = app.input_runtime.edit_state.cursor;
    try app.input_runtime.skillBindingState().bindSkillToken(alloc, position, position, "review", "/workspace/review/SKILL.md", .workspace_reirin);
    _ = try Input.insert_plain(&app, "tail $review");
    try app.input_runtime.entities.appendDetachedSkill(alloc, .{ .name = "write", .path = "/global/write/SKILL.md" });
    var expected = try Input.draft_snapshot(&app, alloc, null);
    defer expected.deinit();
    const expected_json = try std.json.Stringify.valueAlloc(alloc, expected.value, .{});
    defer alloc.free(expected_json);
    try std.testing.expectEqualStrings("literal $review\n[Image #10] $review tail $review", string(field(expected.value, "text")).?);
    try std.testing.expectEqual(@as(usize, 1), field(expected.value, "skill_tokens").?.array.items.len);
    const skills = field(expected.value, "skills").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), skills.len);
    try std.testing.expectEqualStrings("review", skills[0].string);
    try std.testing.expectEqualStrings("write", skills[1].string);
    const skill_paths = field(expected.value, "skill_paths").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), skill_paths.len);
    try std.testing.expectEqualStrings("/global/write/SKILL.md", string(field(skill_paths[0], "path")).?);
    try std.testing.expectEqual(@as(usize, 1), field(expected.value, "attachments").?.array.items.len);

    var stash = composer_stash.State.capture(app.input_runtime.composerStashView());
    defer stash.deinit(alloc);
    try app.input_runtime.edit_state.setText(alloc, "resume query");
    var borrowed = try Input.draft_snapshot(&app, alloc, &stash);
    defer borrowed.deinit();
    const borrowed_json = try std.json.Stringify.valueAlloc(alloc, borrowed.value, .{});
    defer alloc.free(borrowed_json);
    try std.testing.expectEqualStrings(expected_json, borrowed_json);
    try std.testing.expectEqualStrings("resume query", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.detached_skills.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), stash.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 2), stash.entities.image_tokens.items.len);
}

test "name-only draft skills never invent registered token identities" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    for ([_][]const u8{
        \\{"text":"$review $review","attachments":[],"skills":["review"]}
        ,
        \\{"text":"$review $review","attachments":[],"skills":["review"],"skill_tokens":null}
        ,
    }) |json| {
        var draft = try std.json.parseFromSlice(Value, alloc, json, .{});
        defer draft.deinit();
        try Input.replace_draft(&app, draft.value);
        try std.testing.expectEqualStrings("$review $review", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
    }
}

test "explicit unsorted draft skills preserve exact occurrences and newer token identities" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.input_runtime.skillBindingState().bindSkillToken(alloc, 0, 0, "later", "/global/later/SKILL.md", .global_reirin);
    {
        var draft = try std.json.parseFromSlice(Value, alloc,
            \\{"text":"$review $review $review","attachments":[],"skills":["review"],"skill_tokens":[{"start":16,"end":23,"name":"review","path":"/global/review/SKILL.md","display_source":"global_reirin"},{"start":0,"end":7,"name":"review","path":"/workspace/review/SKILL.md","display_source":"workspace_reirin","owns_trailing_separator":true}]}
        , .{});
        defer draft.deinit();
        try Input.restore_submission(&app, draft.value);
    }
    try std.testing.expectEqualStrings("$review $review $review\n\n$later ", app.input_runtime.edit_state.input.items);
    const tokens = app.input_runtime.entities.skill_tokens.items;
    try std.testing.expectEqual(@as(usize, 3), tokens.len);
    try std.testing.expectEqual(@as(usize, 0), tokens[0].raw_start);
    try std.testing.expectEqualStrings("/workspace/review/SKILL.md", tokens[0].path);
    try std.testing.expect(tokens[0].owns_trailing_separator);
    try std.testing.expectEqual(@as(usize, 16), tokens[1].raw_start);
    try std.testing.expectEqualStrings("/global/review/SKILL.md", tokens[1].path);
    try std.testing.expect(!tokens[1].owns_trailing_separator);
    try std.testing.expectEqual(@as(usize, 25), tokens[2].raw_start);
    try std.testing.expectEqualStrings("/global/later/SKILL.md", tokens[2].path);
}

test "daemon input rejected frozen multiline paste restores registration and Ctrl U deletes it atomically" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    const Intents = @import("../core/app/daemon_intents.zig").Runtime(@TypeOf(app));
    var content: std.Io.Writer.Allocating = .init(alloc);
    defer content.deinit();
    for (1..34) |line| try content.writer.print("line {d}: immutable multiline paste preserves original registered backing text\n", .{line});
    try std.testing.expect(pasted_blocks.shouldUsePlaceholder(content.written()));
    try Input.insert_pasted_block(&app, content.written());
    const raw_address = @intFromPtr(app.input_runtime.edit_state.input.items.ptr);
    const backing_address = @intFromPtr(app.input_runtime.entities.pasted_blocks.items[0].text.ptr);
    const cursor = app.input_runtime.edit_state.cursor;
    try Input.submit(&app, .prompt);
    try Input.dispatch_submit(&app);
    try std.testing.expectEqual(@as(usize, 1), app.input.submitted.items.len);
    app.intents.active = .{ .request_id = 42, .phase = .submit };
    app.submit_inflight = 42;
    var failure = try std.json.parseFromSlice(Value, alloc,
        \\{"message":"Authentication required","data":{"code":"credentials_required"}}
    , .{});
    defer failure.deinit();
    try std.testing.expect(try Intents.on_error(&app, 42, failure.value));
    try std.testing.expectEqual(@as(usize, 0), app.input.submitted.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.intents.queue.items.len);
    try std.testing.expectEqual(raw_address, @intFromPtr(app.input_runtime.edit_state.input.items.ptr));
    try std.testing.expectEqual(backing_address, @intFromPtr(app.input_runtime.entities.pasted_blocks.items[0].text.ptr));
    try std.testing.expectEqual(@as(usize, 33), app.input_runtime.entities.pasted_blocks.items[0].line_count);
    try std.testing.expectEqual(cursor, app.input_runtime.edit_state.cursor);
    try std.testing.expectEqualStrings(content.written(), app.input_runtime.entities.pasted_blocks.items[0].text);
    try Input.route_shortcut(&app, .delete_to_line_start);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
    _ = try Input.insert_plain(&app, "/quit");
    try std.testing.expectEqualStrings("/quit", app.input_runtime.edit_state.input.items);
}

test "daemon input rejected frozen identical submissions retain FIFO entities and newer selection" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    const Intents = @import("../core/app/daemon_intents.zig").Runtime(@TypeOf(app));
    try Input.insert_pasted_block(&app, "same expanded\ncontent");
    const first_id = app.input_runtime.entities.pasted_blocks.items[0].id;
    const first_backing = @intFromPtr(app.input_runtime.entities.pasted_blocks.items[0].text.ptr);
    try Input.freeze_submit(&app, .prompt);
    try Input.dispatch_submit(&app);
    try Input.insert_pasted_block(&app, "same expanded\ncontent");
    const second_id = app.input_runtime.entities.pasted_blocks.items[0].id;
    const second_backing = @intFromPtr(app.input_runtime.entities.pasted_blocks.items[0].text.ptr);
    try std.testing.expect(first_id != second_id);
    try Input.freeze_submit(&app, .follow_up);
    try Input.dispatch_submit(&app);
    try std.testing.expect(app.input.submitted.items[0].id != app.input.submitted.items[1].id);
    try std.testing.expectEqualStrings(string(field(app.intents.queue.items[0].submission.draft.value, "text")).?, string(field(app.intents.queue.items[1].submission.draft.value, "text")).?);
    _ = try Input.insert_plain(&app, "newer");
    _ = app.input_runtime.edit_state.beginSelection(1);
    _ = app.input_runtime.edit_state.extendSelection(3);
    app.intents.active = .{ .request_id = 43, .phase = .draft_update };
    app.draft_inflight = 43;
    var failure = try std.json.parseFromSlice(Value, alloc,
        \\{"message":"Draft rejected","data":{"code":"request_failed"}}
    , .{});
    defer failure.deinit();
    try std.testing.expect(try Intents.on_error(&app, 43, failure.value));
    const blocks = app.input_runtime.entities.pasted_blocks.items;
    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    try std.testing.expectEqual(first_id, blocks[0].id);
    try std.testing.expectEqual(second_id, blocks[1].id);
    try std.testing.expectEqual(first_backing, @intFromPtr(blocks[0].text.ptr));
    try std.testing.expectEqual(second_backing, @intFromPtr(blocks[1].text.ptr));
    const prefix_len = app.input_runtime.edit_state.input.items.len - "newer".len;
    try std.testing.expectEqual(prefix_len + 3, app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, prefix_len + 1), app.input_runtime.edit_state.selection_anchor);
    try std.testing.expect(app.input_runtime.entities.next_paste_id > second_id);
    const expanded = try Input.draft_text(&app, alloc);
    defer alloc.free(expanded);
    try std.testing.expectEqualStrings("same expanded\ncontent\n\nsame expanded\ncontent\n\nnewer", expanded);
    try std.testing.expectEqual(@as(usize, 0), app.input.submitted.items.len);
}

test "daemon input rejected frozen composer keeps image and skill ownership before newer text" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    const Intents = @import("../core/app/daemon_intents.zig").Runtime(@TypeOf(app));
    _ = try Input.insert_plain(&app, "$review ");
    try app.input_runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = 0,
        .raw_end = "$review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/skills/review/SKILL.md"),
        .path_selected = true,
    });
    var attachment = try image_test_attachment(alloc);
    defer attachment.deinit();
    _ = try Input.insert_remote_image(&app, attachment.value);
    const skill_path = @intFromPtr(app.input_runtime.entities.skill_tokens.items[0].path.ptr);
    const image_path = @intFromPtr(app.pending_images.items[0].path.ptr);
    const blob_id = @intFromPtr(app.input.blobs.items[0].blob_id.?.ptr);
    const image_id = app.pending_images.items[0].id;
    try Input.freeze_submit(&app, .prompt);
    try Input.dispatch_submit(&app);
    _ = try Input.insert_plain(&app, "tail");
    app.intents.active = .{ .request_id = 44, .phase = .submit };
    app.submit_inflight = 44;
    var failure = try std.json.parseFromSlice(Value, alloc,
        \\{"message":"Authentication required","data":{"code":"credentials_required"}}
    , .{});
    defer failure.deinit();
    try std.testing.expect(try Intents.on_error(&app, 44, failure.value));
    const token = app.input_runtime.entities.skill_tokens.items[0];
    try std.testing.expectEqual(skill_path, @intFromPtr(token.path.ptr));
    try std.testing.expect(token.path_selected);
    try std.testing.expectEqualStrings("/skills/review/SKILL.md", token.path);
    try std.testing.expectEqual(image_path, @intFromPtr(app.pending_images.items[0].path.ptr));
    try std.testing.expectEqual(blob_id, @intFromPtr(app.input.blobs.items[0].blob_id.?.ptr));
    try std.testing.expectEqual(image_id, app.input_runtime.entities.image_tokens.items[0].id);
    try std.testing.expectEqualStrings("$review [Image #1]\n\ntail", app.input_runtime.edit_state.input.items);
}

test "daemon input accepted frozen submission retires only its exact retained identity" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    const Intents = @import("../core/app/daemon_intents.zig").Runtime(@TypeOf(app));
    try Input.insert_pasted_block(&app, "same\ntext");
    try Input.freeze_submit(&app, .prompt);
    try Input.dispatch_submit(&app);
    const admitted_id = app.input.submitted.items[0].id;
    try Input.insert_pasted_block(&app, "same\ntext");
    const second_backing = @intFromPtr(app.input_runtime.entities.pasted_blocks.items[0].text.ptr);
    try Input.freeze_submit(&app, .follow_up);
    try Input.dispatch_submit(&app);
    const pending_id = app.input.submitted.items[1].id;
    app.intents.queue.items[0].submission.revision = 3;
    app.intents.active = .{ .request_id = 45, .phase = .submit };
    app.submit_inflight = 45;
    try std.testing.expect(try Intents.on_response(&app, 45, .null));
    try std.testing.expectEqual(@as(usize, 1), app.input.submitted.items.len);
    try std.testing.expectEqual(pending_id, app.input.submitted.items[0].id);
    try std.testing.expect(!try Input.restore_submitted(&app, admitted_id));
    try std.testing.expect(try Input.restore_submitted(&app, pending_id));
    try std.testing.expectEqual(second_backing, @intFromPtr(app.input_runtime.entities.pasted_blocks.items[0].text.ptr));
    try std.testing.expectEqual(@as(usize, 0), app.input.submitted.items.len);
}

test "actual daemon App clipboard selection follows its runtime profile" {
    const App = @import("../core/app/daemon_app.zig").App;
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const selected = Runtime(App).clipboard();
    if (comptime App.host_profile.clipboard) {
        try std.testing.expect(selected.copy_fn == native_host.clipboard.copy_fn);
        try environment.put("SSH_TTY", "/dev/pts/12");
        try std.testing.expect(Runtime(App).clipboard().copy_fn == copy_osc52);
    } else if (comptime App.host_profile.js_host_clipboard) {
        try std.testing.expect(selected.copy_fn == js_host_clipboard.clipboard.copy_fn);
    } else {
        try std.testing.expect(selected.copy_fn == host.unavailable_clipboard.copy_fn);
    }
}

test "detached host skill authority survives projection history freeze restore and clear without spans" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    {
        var draft = try std.json.parseFromSlice(Value, alloc,
            \\{"text":"unchanged prompt","attachments":[],"skills":["review","write","REVIEW"],"skill_paths":[{"name":"review","path":"/workspace/review/SKILL.md"},{"name":"review","path":"/global/review/SKILL.md"}]}
        , .{});
        defer draft.deinit();
        try Input.replace_draft(&app, draft.value);
    }
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 3), app.input_runtime.entities.detached_skills.items.len);
    {
        var draft = try Input.project_draft(alloc, &app.input_runtime.edit_state, &app.input_runtime.entities, app.input.blobs.items);
        defer draft.deinit();
        try std.testing.expectEqualStrings("unchanged prompt", string(field(draft.value, "text")).?);
        const names = field(draft.value, "skills").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), names.len);
        try std.testing.expectEqualStrings("review", names[0].string);
        try std.testing.expectEqualStrings("write", names[1].string);
        try std.testing.expectEqual(@as(usize, 2), field(draft.value, "skill_paths").?.array.items.len);
        try std.testing.expectEqual(@as(usize, 0), field(draft.value, "skill_tokens").?.array.items.len);
    }
    try Input.record_history(&app);
    app.input_runtime.inputResetState().clearCurrent(alloc);
    try Input.recall_history(&app, -1);
    try std.testing.expectEqual(@as(usize, 3), app.input_runtime.entities.detached_skills.items.len);
    try Input.freeze_submit(&app, .prompt);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.detached_skills.items.len);
    try app.input_runtime.edit_state.setText(alloc, "newer prompt");
    try app.input_runtime.entities.appendDetachedSkill(alloc, .{ .name = "newer" });
    try Input.restore_frozen(&app, &app.input.outbox.items[0].submit.composer);
    try std.testing.expectEqualStrings("unchanged prompt\n\nnewer prompt", app.input_runtime.edit_state.input.items);
    const paths = try Input.draft_skill_paths(&app, alloc);
    defer alloc.free(paths);
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("/workspace/review/SKILL.md", paths[0].path);
    try std.testing.expectEqualStrings("/global/review/SKILL.md", paths[1].path);
    app.input_runtime.inputResetState().clearCurrent(alloc);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.detached_skills.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
}

test "matching skill completion promotes detached authority without inventing path choices" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |explicit_path| {
        var app = try image_test_app(alloc, "/tmp");
        defer app.deinit();
        try app.input_runtime.edit_state.setText(alloc, "$rev");
        try app.input_runtime.entities.appendDetachedSkill(alloc, .{ .name = "review", .path = if (explicit_path) "/workspace/review/SKILL.md" else null });
        var parsed = try std.json.parseFromSlice(Value, alloc,
            \\{"label":"review","insert":"$review","path":"/workspace/review/SKILL.md"}
        , .{});
        defer parsed.deinit();
        var item = (try CompletionItem.from_wire(alloc, .skill, parsed.value)).?;
        defer item.deinit(alloc);
        try std.testing.expectEqual(editor_state.InsertResult.inserted, try item.bind_skill(alloc, &app.input_runtime, 0, 4));
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.detached_skills.items.len);
        try std.testing.expectEqual(explicit_path, app.input_runtime.entities.skill_tokens.items[0].path_selected);
        const paths = try Runtime(@TypeOf(app)).draft_skill_paths(&app, alloc);
        defer alloc.free(paths);
        try std.testing.expectEqual(@as(usize, @intFromBool(explicit_path)), paths.len);
    }
}

test "restored display skill metadata never implies execution path authority" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    var draft = try std.json.parseFromSlice(Value, alloc,
        \\{"text":"$review ","attachments":[],"skills":["review"],"skill_tokens":[{"start":0,"end":7,"name":"review","path":"/workspace/review/SKILL.md","display_source":"workspace_reirin","owns_trailing_separator":true}]}
    , .{});
    defer draft.deinit();
    try Input.replace_draft(&app, draft.value);
    try std.testing.expect(!app.input_runtime.entities.skill_tokens.items[0].path_selected);
    const paths = try Input.draft_skill_paths(&app, alloc);
    defer alloc.free(paths);
    try std.testing.expectEqual(@as(usize, 0), paths.len);
    var omitted = try std.json.parseFromSlice(Value, alloc, "{\"text\":\"unchanged\",\"attachments\":[],\"skills\":[]}", .{});
    defer omitted.deinit();
    try Input.replace_draft(&app, omitted.value);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.detached_skills.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
}

test "daemon file picker Escape stays dismissed through same-trigger edits" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.input_runtime.edit_state.setText(app.alloc, "@AG");
    try Input.refresh_completion(&app);
    try std.testing.expectEqual(CompletionKind.file, app.input.completion.?.kind);
    try Input.resolve_escape(&app, false, 0);
    try std.testing.expect(app.input.completion == null);
    try std.testing.expect(app.input_runtime.picker.isInlinePickerSuppressed(.file));
    try Input.loop_handle_byte(&app, 'x');
    try std.testing.expectEqualStrings("@AGx", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input.completion == null);
    try std.testing.expect(app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) == null);
    try Input.loop_handle_byte(&app, ' ');
    try std.testing.expect(!app.input_runtime.picker.isInlinePickerSuppressed(.file));
    try Input.loop_handle_byte(&app, '@');
    try Input.loop_handle_byte(&app, 'A');
    try std.testing.expectEqualStrings("@AGx @A", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(CompletionKind.file, app.input.completion.?.kind);
    try std.testing.expectEqualStrings("@A", app.input.completion.?.query);
}

test "daemon file completion refreshes loading source without duplicating ready rows" {
    var app = try image_test_app(std.testing.allocator, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    try app.input_runtime.edit_state.setText(app.alloc, "@target");
    try Input.refresh_completion(&app);
    const generation = app.input.completion.?.generation;
    try std.testing.expect(try Input.accept_completion(&app, true));
    try std.testing.expectEqual(@as(usize, 0), app.intents.queue.items.len);
    var loading = try std.json.parseFromSlice(Value, app.alloc,
        \\{"items":[],"loading":true,"unavailable":false,"indexed":true,"generation":1,"source_count":0}
    , .{});
    defer loading.deinit();
    try Input.apply_completion(&app, generation, loading.value);
    try std.testing.expect(!app.input.completion.?.loaded);
    try std.testing.expect(app.input.completion_deferred);
    try std.testing.expect(app.input.completion.?.refresh_after_ms != null);
    var ready = try std.json.parseFromSlice(Value, app.alloc,
        \\{"items":[{"label":"target.txt","insert":"@target.txt","detail":"file"}],"loading":false,"unavailable":false,"indexed":true,"generation":1,"source_count":1}
    , .{});
    defer ready.deinit();
    try Input.apply_completion(&app, generation, ready.value);
    try std.testing.expect(app.input.completion.?.loaded);
    try std.testing.expect(!app.input.completion_deferred);
    const address = @intFromPtr(app.input.completion.?.items.items[0].label.ptr);
    try Input.apply_completion(&app, generation, ready.value);
    try std.testing.expectEqual(@as(usize, 1), app.input.completion.?.items.items.len);
    try std.testing.expectEqual(address, @intFromPtr(app.input.completion.?.items.items[0].label.ptr));
}

test "daemon input timed out standalone Escape from theme monitor flushes without stacking decoder timeout" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    app.terminal_input_runtime.terminal_theme_monitor.start();
    try app.input_runtime.edit_state.setText(alloc, "draft");

    try Input.loop_handle_byte(&app, 0x1b);
    try std.testing.expect(app.terminal_input_runtime.terminal_theme_monitor.hasPendingInput());
    try std.testing.expect(!app.terminal_input_runtime.hasPendingTerminalAction());
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());

    const deadline = app.terminal_input_runtime.terminal_theme_monitor.pollDeadlineMs().?;
    app.terminal_input_runtime.terminal_theme_monitor.poll(deadline);
    while (Input.loop_next_collected_byte(&app)) |byte| {
        try Input.loop_handle_byte(&app, byte);
    }

    // Theme monitor already waited response_idle_timeout_ms; the decoder must
    // not hold Escape for another input_escape_timeout_ms.
    try std.testing.expect(!app.terminal_input_runtime.hasPendingTerminalAction());
    try std.testing.expect(app.input_runtime.gestures.escapeClearArmed());
}

test "daemon input Enter while stopped keeps slash commands for reconnect and lets quit or exit leave" {
    const alloc = std.testing.allocator;
    var app = try image_test_app(alloc, "/tmp");
    defer app.deinit();
    const Input = Runtime(@TypeOf(app));
    app.connection_state = .stopped;

    try app.input_runtime.edit_state.setText(alloc, "/status");
    try Input.loop_handle_byte(&app, '\r');
    try std.testing.expectEqualStrings("/status", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input.outbox.items.len);
    try std.testing.expectEqual(false, app.should_exit);

    for ([_][]const u8{ "/quit", "/exit", "  /quit  " }) |cmd| {
        app.should_exit = false;
        try app.input_runtime.edit_state.setText(alloc, cmd);
        try Input.loop_handle_byte(&app, '\r');
        try std.testing.expectEqual(true, app.should_exit);
        try std.testing.expectEqual(@as(usize, 0), app.input.outbox.items.len);
    }
}
