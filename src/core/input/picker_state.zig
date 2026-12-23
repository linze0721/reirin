const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const file_picker_path = @import("file_picker_path.zig");
const file_completion_state = @import("file_completion_state.zig");
const editor_state = @import("editor_state.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const ModelPickerStage = enum {
    model,
    effort,
    fast,
};

pub const InlinePickerKind = enum {
    slash,
    model,
    provider,
    file,
    skill,
};

const InlinePickerSuppression = union(enum) {
    dismissed_until_trigger_change: InlinePickerKind,
    history_slash_recall_until_edit,

    fn kind(self: InlinePickerSuppression) InlinePickerKind {
        return switch (self) {
            .dismissed_until_trigger_change => |suppressed_kind| suppressed_kind,
            .history_slash_recall_until_edit => .slash,
        };
    }
};

pub const model_picker_fast_options = [_][]const u8{ "normal", "fast" };

/// Typing this prefix opens the inline `/provider` picker over the configured
/// provider ids.
pub const provider_prefix = "/provider ";

pub const ModelPickerQuery = struct {
    stage: ModelPickerStage,
    query: []const u8,
    token_start: usize,
};

pub const ProviderPickerQuery = struct {
    /// The `/provider ` prefix as typed, kept verbatim so rewriting the
    /// composer preserves its case.
    prefix: []const u8,
    query: []const u8,
    token_start: usize,
};

pub const FilePickerQuery = file_picker_path.Query;

pub const InlineSkillQuery = struct {
    /// Bytes between `$` and the cursor, without the leading `$`.
    query: []const u8,
    /// Byte offset of the `$` in the composer text.
    dollar_offset: usize,
    /// Byte offset where `query` begins.
    token_start: usize,
};

pub const InlineSlashQuery = struct {
    /// Slash command prefix through the cursor, including the leading `/`.
    prefix: []const u8,
};

/// Owns layout-independent composer picker state. Call `deinit` with the
/// allocator used by `beginModelPickerFlow`.
pub const State = struct {
    slash_completion_index: usize = 0,
    slash_completion_window_start: usize = 0,
    inline_picker_suppression: ?InlinePickerSuppression = null,
    model_completion_index: usize = 0,
    model_completion_window_start: usize = 0,
    model_completion_anchor_current: bool = false,
    model_picker_stage: ModelPickerStage = .model,
    model_picker_pending_model: std.ArrayList(u8) = .empty,
    model_picker_effort_index: usize = 0,
    model_picker_effort_window_start: usize = 0,
    model_picker_fast_index: usize = 0,
    model_picker_fast_window_start: usize = 0,
    provider_column_index: usize = 0,
    provider_column_window_start: usize = 0,
    file_completion: file_completion_state.State = .{},
    // The ordinal is meaningful only within file_completion's presented rows.
    file_completion_index: usize = 0,
    file_completion_window_start: usize = 0,
    file_picker_episode_seen: bool = false,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.file_completion.deinit(alloc);
        self.model_picker_pending_model.deinit(alloc);
        inline for (std.meta.fields(State)) |field| {
            // The child's owner already restored its defaults.
            if (comptime std.mem.eql(u8, field.name, "file_completion")) continue;
            @field(self.*, field.name) = field.defaultValue().?;
        }
    }

    pub fn resetInlinePickerEpisode(self: *State) void {
        self.file_completion.invalidate();
        self.slash_completion_index = 0;
        self.slash_completion_window_start = 0;
        self.inline_picker_suppression = null;
    }

    pub fn resetInlinePickerForHistoryRecall(self: *State, editor: *const editor_state.State) void {
        self.resetInlinePickerEpisode();
        self.inline_picker_suppression = suppressionForHistoryRecall(
            self.inlinePickerTriggerKind(editor),
        );
    }

    pub fn dismissInlinePicker(self: *State, kind: InlinePickerKind) void {
        if (kind == .file) self.file_completion.invalidate();
        self.inline_picker_suppression = .{ .dismissed_until_trigger_change = kind };
    }

    pub fn isInlinePickerDismissed(self: *const State, kind: InlinePickerKind) bool {
        const suppression = self.inline_picker_suppression orelse return false;
        return switch (suppression) {
            .dismissed_until_trigger_change => |dismissed| dismissed == kind,
            .history_slash_recall_until_edit => false,
        };
    }

    pub fn isInlinePickerSuppressed(self: *const State, kind: InlinePickerKind) bool {
        const suppression = self.inline_picker_suppression orelse return false;
        return suppression.kind() == kind;
    }

    pub fn reconcileInlinePickerAfterEdit(self: *State, editor: *const editor_state.State) void {
        self.slash_completion_index = 0;
        self.slash_completion_window_start = 0;
        self.inline_picker_suppression = suppressionAfterEdit(
            self.inline_picker_suppression,
            self.inlinePickerTriggerKind(editor),
        );
    }

    pub fn resetFilePickerIndex(self: *State) void {
        self.file_completion_index = 0;
        self.file_completion_window_start = 0;
    }

    pub fn activeFilePickerQuery(self: *const State, editor: *const editor_state.State) ?FilePickerQuery {
        if (self.isInlinePickerSuppressed(.file)) return null;
        return self.rawFilePickerQuery(editor);
    }

    pub fn activeModelPickerQuery(self: *const State, editor: *const editor_state.State) ?ModelPickerQuery {
        if (self.isInlinePickerSuppressed(.model)) return null;
        return self.rawModelPickerQuery(editor);
    }

    pub fn activeProviderPickerQuery(self: *const State, editor: *const editor_state.State) ?ProviderPickerQuery {
        if (self.isInlinePickerDismissed(.provider)) return null;
        return self.rawProviderPickerQuery(editor);
    }

    pub fn activeInlineSkillQuery(self: *const State, editor: *const editor_state.State) ?InlineSkillQuery {
        if (self.isInlinePickerSuppressed(.skill)) return null;
        return findInlineSkillQuery(editor.input.items, editor.cursor);
    }

    pub fn activeInlineSlashQuery(self: *const State, editor: *const editor_state.State) ?InlineSlashQuery {
        if (self.isInlinePickerSuppressed(.slash)) return null;
        return findInlineSlashQuery(editor.input.items, editor.cursor);
    }

    fn rawFilePickerQuery(self: *const State, editor: *const editor_state.State) ?FilePickerQuery {
        if (self.rawModelPickerQuery(editor) != null) return null;
        if (self.rawProviderPickerQuery(editor) != null) return null;
        const command_text = std.mem.trimStart(u8, editor.input.items, " \t\r\n");
        if (tokenMatchesAt(command_text, 0, "/mcp")) return null;
        return file_picker_path.query_at(editor.input.items, editor.cursor);
    }

    pub fn inlinePickerTriggerKind(self: *const State, editor: *const editor_state.State) ?InlinePickerKind {
        if (self.rawModelPickerQuery(editor) != null) return .model;
        if (self.rawProviderPickerQuery(editor) != null) return .provider;
        if (self.rawFilePickerQuery(editor) != null) return .file;
        if (findInlineSkillQuery(editor.input.items, editor.cursor) != null) return .skill;
        if (findInlineSlashQuery(editor.input.items, editor.cursor) != null) return .slash;
        const trimmed = std.mem.trimStart(u8, editor.input.items, " \t\r\n");
        if (trimmed.len > 0 and trimmed[0] == '/') return .slash;
        return null;
    }

    fn rawModelPickerQuery(self: *const State, editor: *const editor_state.State) ?ModelPickerQuery {
        const items = editor.input.items;
        const trim_start = leadingWhitespaceLen(items);
        const trimmed = items[trim_start..];
        const prefix = "/model ";
        if (trimmed.len < prefix.len or !std.ascii.eqlIgnoreCase(trimmed[0..prefix.len], prefix)) return null;

        switch (self.model_picker_stage) {
            .model => return .{
                .stage = .model,
                .query = trimmed[prefix.len..],
                .token_start = trim_start + prefix.len,
            },
            .effort => {
                const token_start = modelPickerTokenStart(trimmed, self.model_picker_pending_model.items, .effort) orelse return null;
                return .{
                    .stage = .effort,
                    .query = trimmed[token_start..],
                    .token_start = trim_start + token_start,
                };
            },
            .fast => {
                const token_start = modelPickerTokenStart(trimmed, self.model_picker_pending_model.items, .fast) orelse return null;
                return .{
                    .stage = .fast,
                    .query = trimmed[token_start..],
                    .token_start = trim_start + token_start,
                };
            },
        }
    }

    fn rawProviderPickerQuery(_: *const State, editor: *const editor_state.State) ?ProviderPickerQuery {
        const items = editor.input.items;
        const trim_start = leadingWhitespaceLen(items);
        const trimmed = items[trim_start..];
        const prefix_len = providerPickerPrefixLen(trimmed) orelse return null;
        return .{
            .prefix = trimmed[0..prefix_len],
            .query = trimmed[prefix_len..],
            .token_start = trim_start + prefix_len,
        };
    }

    /// The composer text changed, so whichever column is open no longer has a
    /// trustworthy highlighted row.
    pub fn resetActiveCompletionIndex(self: *State) void {
        self.resetActiveModelPickerIndex();
        self.clearProviderPickerFlow();
    }

    pub fn clearProviderPickerFlow(self: *State) void {
        self.provider_column_index = 0;
        self.provider_column_window_start = 0;
    }

    pub fn isModelShapedInput(self: *const State, editor: *const editor_state.State) bool {
        return isBareModelCommandAtCursor(editor) or self.rawModelPickerQuery(editor) != null;
    }

    fn resetActiveModelPickerIndex(self: *State) void {
        switch (self.model_picker_stage) {
            .model => {
                self.model_completion_index = 0;
                self.model_completion_window_start = 0;
                self.model_completion_anchor_current = false;
            },
            .effort => {
                self.model_picker_effort_index = 0;
                self.model_picker_effort_window_start = 0;
            },
            .fast => {
                self.model_picker_fast_index = 0;
                self.model_picker_fast_window_start = 0;
            },
        }
    }

    pub fn beginModelPickerFlow(
        self: *State,
        alloc: Allocator,
        model: []const u8,
        effort_index: usize,
        fast_mode: bool,
        stage: ModelPickerStage,
    ) Allocator.Error!void {
        const stable_model = try mem_utils.dupe(alloc, model);
        defer mem_utils.free(alloc, stable_model);

        try self.model_picker_pending_model.ensureTotalCapacity(alloc, stable_model.len);
        self.model_picker_pending_model.clearRetainingCapacity();
        self.model_picker_pending_model.appendSliceAssumeCapacity(stable_model);
        self.model_picker_stage = stage;
        self.model_picker_effort_index = effort_index;
        self.model_picker_effort_window_start = 0;
        self.model_picker_fast_index = if (fast_mode) 1 else 0;
        self.model_picker_fast_window_start = 0;
    }

    pub fn clearModelPickerFlow(self: *State) void {
        self.model_picker_stage = .model;
        self.model_picker_pending_model.clearRetainingCapacity();
        self.model_picker_effort_index = 0;
        self.model_picker_effort_window_start = 0;
        self.model_picker_fast_index = 0;
        self.model_picker_fast_window_start = 0;
        self.model_completion_index = 0;
        self.model_completion_window_start = 0;
        self.model_completion_anchor_current = false;
    }

    pub fn hasPendingModelPickerSelection(self: *const State) bool {
        return self.model_picker_pending_model.items.len > 0;
    }
};

fn suppressionForHistoryRecall(trigger: ?InlinePickerKind) ?InlinePickerSuppression {
    if (trigger != .slash) return null;
    return .history_slash_recall_until_edit;
}

fn suppressionAfterEdit(
    current: ?InlinePickerSuppression,
    trigger: ?InlinePickerKind,
) ?InlinePickerSuppression {
    const suppression = current orelse return null;
    return switch (suppression) {
        .dismissed_until_trigger_change => |dismissed| if (trigger == dismissed)
            suppression
        else
            null,
        .history_slash_recall_until_edit => null,
    };
}

pub fn isBareModelCommandAtCursor(editor: *const editor_state.State) bool {
    if (editor.cursor != editor.input.items.len) return false;
    const trimmed = std.mem.trimStart(u8, editor.input.items, " \t");
    return std.ascii.eqlIgnoreCase(trimmed, "/model");
}

pub fn filterCompletionLabels(query: []const u8, options: []const []const u8, out: [][]const u8) usize {
    const normalized_query = std.mem.trim(u8, query, " \t");
    var count: usize = 0;
    for (options) |option| {
        if (count >= out.len) break;
        if (normalized_query.len == 0 or text_utils.containsIgnoreCase(option, normalized_query)) {
            out[count] = option;
            count += 1;
        }
    }
    return count;
}

/// Compacts `labels` and its parallel `annotations` in place to the entries
/// matching `query`, keeping the two arrays aligned.
pub fn filterAnnotatedLabels(
    query: []const u8,
    labels: [][]const u8,
    annotations: [][]const u8,
    count: usize,
) usize {
    const normalized_query = std.mem.trim(u8, query, " \t");
    if (normalized_query.len == 0) return count;

    var kept: usize = 0;
    for (0..count) |i| {
        if (!text_utils.containsIgnoreCase(labels[i], normalized_query)) continue;
        labels[kept] = labels[i];
        annotations[kept] = annotations[i];
        kept += 1;
    }
    return kept;
}

pub fn isFilePickerTerminator(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn leadingWhitespaceLen(bytes: []const u8) usize {
    var index: usize = 0;
    while (index < bytes.len and (bytes[index] == ' ' or bytes[index] == '\t')) : (index += 1) {}
    return index;
}

fn findInlineSkillQuery(items: []const u8, cursor: usize) ?InlineSkillQuery {
    if (cursor != items.len) return null;

    var index = cursor;
    while (index > 0) {
        const byte = items[index - 1];
        if (isFilePickerTerminator(byte)) return null;
        index -= 1;
        if (byte != '$') continue;
        if (file_picker_path.contains_position(items, index)) return null;
        return .{
            .query = items[index + 1 .. cursor],
            .dollar_offset = index,
            .token_start = index + 1,
        };
    }
    return null;
}

fn findInlineSlashQuery(items: []const u8, cursor: usize) ?InlineSlashQuery {
    if (cursor != items.len) return null;

    var token_start = cursor;
    while (token_start > 0 and !isFilePickerTerminator(items[token_start - 1])) {
        token_start -= 1;
    }
    if (token_start == 0 or token_start + 1 >= cursor or items[token_start] != '/') return null;
    if (std.mem.trim(u8, items[0..token_start], " \t\r\n").len == 0) return null;

    return .{ .prefix = items[token_start..cursor] };
}

fn modelPickerTokenStart(trimmed: []const u8, model: []const u8, stage: ModelPickerStage) ?usize {
    const prefix = "/model ";
    if (trimmed.len < prefix.len or !std.ascii.eqlIgnoreCase(trimmed[0..prefix.len], prefix)) return null;
    if (model.len == 0) return null;

    const after_prefix = trimmed[prefix.len..];
    if (after_prefix.len < model.len or !std.mem.eql(u8, after_prefix[0..model.len], model)) return null;

    const after_model = prefix.len + model.len;
    if (stage == .effort) return skipPickerSpaces(trimmed, after_model);

    const effort_start = skipPickerSpaces(trimmed, after_model);
    if (effort_start >= trimmed.len) return null;

    var effort_end = effort_start;
    while (effort_end < trimmed.len and trimmed[effort_end] != ' ' and trimmed[effort_end] != '\t') : (effort_end += 1) {}
    return skipPickerSpaces(trimmed, effort_end);
}

fn providerPickerPrefixLen(trimmed: []const u8) ?usize {
    if (trimmed.len < provider_prefix.len) return null;
    if (!std.ascii.eqlIgnoreCase(trimmed[0..provider_prefix.len], provider_prefix)) return null;
    return provider_prefix.len;
}

/// True when `token` sits at `start` as a whole word.
fn tokenMatchesAt(bytes: []const u8, start: usize, token: []const u8) bool {
    if (bytes.len - start < token.len) return false;
    if (!std.mem.eql(u8, bytes[start..][0..token.len], token)) return false;
    const end = start + token.len;
    return end == bytes.len or bytes[end] == ' ' or bytes[end] == '\t';
}

fn skipPickerSpaces(bytes: []const u8, start: usize) usize {
    var index = start;
    while (index < bytes.len and (bytes[index] == ' ' or bytes[index] == '\t')) : (index += 1) {}
    return index;
}

test "picker state resolves model file skill and slash queries" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "/model gpt");
    const model_query = state.activeModelPickerQuery(&editor).?;
    try std.testing.expectEqual(ModelPickerStage.model, model_query.stage);
    try std.testing.expectEqualStrings("gpt", model_query.query);

    try editor.setText(alloc, "open (@src/main.zig");
    const file_query = state.activeFilePickerQuery(&editor).?;
    try std.testing.expectEqualStrings("src/main.zig", file_query.query);

    try editor.setText(alloc, "use $blueprint");
    try std.testing.expectEqualStrings("blueprint", state.activeInlineSkillQuery(&editor).?.query);

    try editor.setText(alloc, "then /help");
    try std.testing.expectEqualStrings("/help", state.activeInlineSlashQuery(&editor).?.prefix);
}

test "skill query binds the nearest dollar anywhere at the cursor" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    const cases = [_]struct {
        input: []const u8,
        query: []const u8,
        dollar_offset: usize,
    }{
        .{ .input = "$", .query = "", .dollar_offset = 0 },
        .{ .input = "$blue", .query = "blue", .dollar_offset = 0 },
        .{ .input = "use $", .query = "", .dollar_offset = "use ".len },
        .{ .input = "price$100", .query = "100", .dollar_offset = "price".len },
        .{ .input = "one$two$three", .query = "three", .dollar_offset = "one$two".len },
    };

    for (cases) |case| {
        try editor.setText(alloc, case.input);
        const maybe_query = state.activeInlineSkillQuery(&editor);
        try std.testing.expect(maybe_query != null);
        const query = maybe_query.?;
        try std.testing.expectEqualStrings(case.query, query.query);
        try std.testing.expectEqual(case.dollar_offset, query.dollar_offset);
        try std.testing.expectEqual(case.dollar_offset + 1, query.token_start);
    }

    try editor.setText(alloc, "price$100 tail");
    try std.testing.expect(state.activeInlineSkillQuery(&editor) == null);
    _ = editor.setCursor("price$10".len);
    try std.testing.expect(state.activeInlineSkillQuery(&editor) == null);
}

test "MCP arguments stay literal while ordinary file queries remain eligible" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    const literal_inputs = [_][]const u8{
        "/mcp add memory npx -y @modelcontextprotocol/server-memory@2026.8.31",
        " \t/mcp\tadd memory npx @scope/package",
        "\n/mcp add memory npx @scope/package",
    };
    for (literal_inputs) |input| {
        try editor.setText(alloc, input);
        try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
        try std.testing.expect(state.inlinePickerTriggerKind(&editor) != .file);
        _ = editor.setCursor(input.len - 1);
        try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
    }

    const file_inputs = [_][]const u8{
        "read @src/main.zig",
        "/mcpx @src/main.zig",
        "explain /mcp @src/main.zig",
        "/review @src/main.zig",
    };
    for (file_inputs) |input| {
        try editor.setText(alloc, input);
        try std.testing.expectEqualStrings("src/main.zig", state.activeFilePickerQuery(&editor).?.query);
        try std.testing.expectEqual(InlinePickerKind.file, state.inlinePickerTriggerKind(&editor).?);
    }
}

test "MCP argument edits and history do not retain file picker ownership" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "read @scope/package");
    state.dismissInlinePicker(.file);
    try editor.setText(alloc, "/mcp add memory npx @scope/package");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expect(!state.isInlinePickerSuppressed(.file));
    state.resetInlinePickerForHistoryRecall(&editor);
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
    try std.testing.expect(state.inlinePickerTriggerKind(&editor) != .file);

    try editor.setText(alloc, "read @scope/package");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expectEqualStrings("scope/package", state.activeFilePickerQuery(&editor).?.query);
}

test "file picker state transitions activation dismissal and recovery" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "plain text");
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);

    try editor.setText(alloc, "@");
    try std.testing.expectEqualStrings("", state.activeFilePickerQuery(&editor).?.query);

    try editor.setText(alloc, "@./scoped/@types");
    try std.testing.expectEqualStrings("./scoped/@types", state.activeFilePickerQuery(&editor).?.query);

    try editor.setText(alloc, "@\"./space dir/item");
    const quoted = state.activeFilePickerQuery(&editor).?;
    try std.testing.expect(quoted.quoted);
    try std.testing.expectEqualStrings("./space dir/item", quoted.query);

    state.dismissInlinePicker(.file);
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);

    try editor.setText(alloc, "@\"./space dir/item.txt");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expect(state.isInlinePickerDismissed(.file));

    try editor.setText(alloc, "plain text");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expect(!state.isInlinePickerDismissed(.file));

    try editor.setText(alloc, "@~/Downloads");
    try std.testing.expectEqualStrings("~/Downloads", state.activeFilePickerQuery(&editor).?.query);

    try editor.setText(alloc, "@~/Downloads/file.txt ");
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
}

test "model picker flow is safe for aliased input and preserves state when allocation fails" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);

    try state.beginModelPickerFlow(alloc, "openai/gpt-5", 2, false, .effort);
    const aliased_model = state.model_picker_pending_model.items;
    try state.beginModelPickerFlow(alloc, aliased_model, 3, true, .fast);
    try std.testing.expectEqual(ModelPickerStage.fast, state.model_picker_stage);
    try std.testing.expectEqualStrings("openai/gpt-5", state.model_picker_pending_model.items);
    try std.testing.expectEqual(@as(usize, 3), state.model_picker_effort_index);
    try std.testing.expectEqual(@as(usize, 1), state.model_picker_fast_index);

    var failing = std.testing.FailingAllocator.init(alloc, .{
        .fail_index = 1,
        .resize_fail_index = 0,
    });
    var large_model: [4096]u8 = undefined;
    @memset(&large_model, 'x');
    try std.testing.expectError(
        error.OutOfMemory,
        state.beginModelPickerFlow(
            failing.allocator(),
            &large_model,
            5,
            false,
            .effort,
        ),
    );
    try std.testing.expectEqual(ModelPickerStage.fast, state.model_picker_stage);
    try std.testing.expectEqualStrings("openai/gpt-5", state.model_picker_pending_model.items);
    try std.testing.expectEqual(@as(usize, 3), state.model_picker_effort_index);
    try std.testing.expectEqual(@as(usize, 1), state.model_picker_fast_index);
}

test "provider picker opens on the provider prefix and keeps its typed case" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    for ([_][]const u8{ provider_prefix, "/PROVIDER " }) |prefix| {
        try editor.setText(alloc, prefix);
        const query = state.activeProviderPickerQuery(&editor).?;
        try std.testing.expectEqualStrings(prefix, query.prefix);
        try std.testing.expectEqualStrings("", query.query);
        try std.testing.expectEqual(prefix.len, query.token_start);
        try std.testing.expectEqual(InlinePickerKind.provider, state.inlinePickerTriggerKind(&editor).?);
    }

    try editor.setText(alloc, "/provider loc");
    try std.testing.expectEqualStrings("loc", state.activeProviderPickerQuery(&editor).?.query);
    for ([_][]const u8{ "/login ", "/setup " }) |removed| {
        try editor.setText(alloc, removed);
        try std.testing.expect(state.activeProviderPickerQuery(&editor) == null);
    }
}

test "model and provider pickers take the composer back from the file picker" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "/model @provider");
    try std.testing.expect(state.activeModelPickerQuery(&editor) != null);
    try std.testing.expectEqual(@as(?FilePickerQuery, null), state.activeFilePickerQuery(&editor));

    try editor.setText(alloc, "/provider @local");
    try std.testing.expect(state.activeProviderPickerQuery(&editor) != null);
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);

    state.dismissInlinePicker(.provider);
    try std.testing.expect(state.activeProviderPickerQuery(&editor) == null);
}
