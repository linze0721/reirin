const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const approval_decision = @import("../../core/permissions/approval_decision.zig");
const paste_blocks = @import("../../core/input/pasted_blocks.zig");
const core_input_runtime = @import("../../core/input/runtime.zig");
const native_clear_probe_runtime = @import("native_clear_probe.zig");
const image_attachments = @import("../../core/images/image_attachments.zig");
const telemetry = @import("../../core/telemetry/telemetry.zig");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const cursor_probe = @import("../terminal/cursor_probe.zig");
const theme_monitor = @import("../terminal/theme_monitor.zig");
const horizontal_navigation = @import("../../core/input/horizontal_navigation.zig");
const picker_state = @import("../../core/input/picker_state.zig");
const composer_history = @import("../../core/input/composer_history.zig");
const composer_insertion = @import("../../core/input/composer_insertion.zig");
const kill_ring = @import("../../core/input/kill_ring.zig");
const entity_spans = @import("../../core/shared/entity_spans.zig");
const input_action = @import("../../core/input/input_action.zig");
const visual_layout = @import("visual_layout.zig");
const escape_parser = @import("escape_parser.zig");
const shortcuts = @import("shortcuts.zig");
const terminal_action_decoder = @import("terminal_action_decoder.zig");
const test_env = @import("../../core/shared/test_env.zig");

const ImageBlocks = kill_ring.ImageBlocks;
const InputRuntime = core_input_runtime.Runtime;

const Allocator = std.mem.Allocator;
const InsertResult = composer_insertion.InsertResult;

const DeferredTerminalInputSource = enum {
    theme_monitor,
    cursor_probe,
};

const TerminalInputOwner = enum {
    theme_monitor,
    paste,
    reirin_input,
};

pub fn terminalInputOwner(
    monitor: *const theme_monitor.Monitor,
    paste_active: bool,
) TerminalInputOwner {
    if (monitor.ownsInput()) return .theme_monitor;
    if (paste_active) return .paste;
    if (monitor.enabled) return .theme_monitor;
    return .reirin_input;
}

const InputEscapeAction = input_action.Action;
const MouseInput = escape_parser.MouseInput;

pub fn approvalActionFromByte(byte: u8) ?approval_decision.Action {
    return switch (byte) {
        3 => .deny,
        '\r', '\n' => .submit,
        '\t' => .tab,
        0x7F, 0x08 => .backspace,
        '1'...'3' => .{ .number = byte - '1' },
        else => if (byte >= 0x20 and byte <= 0x7E)
            .{ .insert_ascii = byte }
        else
            null,
    };
}

fn focusedEditFromShortcut(
    comptime Edit: type,
    action: input_action.ShortcutAction,
) ?Edit {
    return switch (action) {
        .move => |intent| switch (intent.kind) {
            .character_left => .cursor_left,
            .character_right => .cursor_right,
            .line_start, .draft_start => .cursor_home,
            .line_end, .draft_end => .cursor_end,
            .word_left => .cursor_word_left,
            .word_right => .cursor_word_right,
            else => null,
        },
        .delete_forward => .delete_next,
        .delete_word_left => .delete_word_left,
        .delete_whitespace_word_left => .delete_whitespace_word_left,
        .delete_word_right => .delete_word_right,
        .delete_to_line_start => .delete_to_line_start,
        .delete_to_line_end => .delete_to_line_end,
        else => null,
    };
}

fn approvalDraftActionFromControlByte(byte: u8) ?approval_decision.DraftAction {
    const action = shortcuts.fromFocusedEditorControlByte(byte) orelse return null;
    return focusedEditFromShortcut(approval_decision.DraftAction, action);
}

fn approvalActionFromRawByte(byte: u8) ?approval_decision.Action {
    if (approvalDraftActionFromControlByte(byte)) |edit| {
        return .{ .edit_draft = edit };
    }
    return approvalActionFromByte(byte);
}

fn withApprovalInput(
    ingress: input_action.TerminalInputIngress,
) input_action.TerminalInputIngress {
    var typed = ingress;
    const event = typed.event orelse return typed;
    typed.event = switch (event) {
        .raw => |raw| input_action.TerminalInputEvent{ .raw = .{
            .byte = raw.byte,
            .composer_shortcut = raw.composer_shortcut,
            .approval_action = approvalActionFromRawByte(raw.byte),
        } },
        .action => |decoded| input_action.TerminalInputEvent{ .action = .{
            .action = decoded.action,
            .composer_shortcut = decoded.composer_shortcut,
            .approval_focused_edit = if (decoded.composer_shortcut) |shortcut|
                focusedEditFromShortcut(approval_decision.DraftAction, shortcut)
            else
                null,
            .cancel_pending = decoded.cancel_pending,
        } },
        .paste_byte => event,
    };
    return typed;
}

fn questionActionFromByte(
    byte: u8,
    freeform_selected: bool,
) ?question_prompt.Action {
    return switch (byte) {
        3 => .cancel,
        '\r', '\n' => .submit,
        '\t' => .next_entry,
        0x7F, 0x08 => if (freeform_selected) .backspace else null,
        '1'...'9' => if (freeform_selected)
            .{ .insert_ascii = byte }
        else
            .{ .select_ordinal = byte - '1' },
        else => if (freeform_selected and byte >= 0x20 and byte <= 0x7E)
            .{ .insert_ascii = byte }
        else
            null,
    };
}

fn questionActionFromShortcut(
    action: input_action.ShortcutAction,
    freeform_selected: bool,
) ?question_prompt.Action {
    switch (action) {
        .move => |intent| {
            if (intent.extend_selection) {
                switch (intent.kind) {
                    .visual_up => return .{ .move_choice = .previous },
                    .visual_down => return .{ .move_choice = .next },
                    else => {},
                }
            }
        },
        else => {},
    }
    if (!freeform_selected) return null;
    const edit = focusedEditFromShortcut(question_prompt.FreeformAction, action) orelse return null;
    return .{ .edit_freeform = edit };
}

fn questionActionFromRawByte(
    byte: u8,
    freeform_selected: bool,
) ?question_prompt.Action {
    if (freeform_selected) {
        if (shortcuts.fromFocusedEditorControlByte(byte)) |shortcut| {
            return questionActionFromShortcut(shortcut, true);
        }
    }
    return questionActionFromByte(byte, freeform_selected);
}

fn questionActionFromDecoded(
    action: input_action.Action,
    shortcut: ?input_action.ShortcutAction,
    freeform_selected: bool,
) ?question_prompt.Action {
    switch (action) {
        .remapped_byte => |byte| return questionActionFromRawByte(
            byte,
            freeform_selected,
        ),
        else => {},
    }
    return questionActionFromShortcut(
        shortcut orelse return null,
        freeform_selected,
    );
}

fn withQuestionInput(
    ingress: input_action.TerminalInputIngress,
    freeform_selected: bool,
) input_action.TerminalInputIngress {
    var typed = ingress;
    const event = typed.event orelse return typed;
    typed.event = switch (event) {
        .raw => |raw| input_action.TerminalInputEvent{ .raw = .{
            .byte = raw.byte,
            .composer_shortcut = raw.composer_shortcut,
            .approval_action = raw.approval_action,
            .question_action = questionActionFromRawByte(
                raw.byte,
                freeform_selected,
            ),
        } },
        .action => |decoded| input_action.TerminalInputEvent{ .action = .{
            .action = decoded.action,
            .composer_shortcut = decoded.composer_shortcut,
            .approval_focused_edit = decoded.approval_focused_edit,
            .question_action = questionActionFromDecoded(
                decoded.action,
                decoded.composer_shortcut,
                freeform_selected,
            ),
            .cancel_pending = decoded.cancel_pending,
        } },
        .paste_byte => event,
    };
    return typed;
}

test "question bytes translate to typed prompt actions" {
    try std.testing.expectEqual(
        question_prompt.Action.cancel,
        questionActionFromByte(3, false).?,
    );
    try std.testing.expectEqual(
        question_prompt.Action.submit,
        questionActionFromByte('\r', false).?,
    );
    try std.testing.expectEqual(
        question_prompt.Action.next_entry,
        questionActionFromByte('\t', false).?,
    );
    try std.testing.expectEqual(
        question_prompt.Action{ .select_ordinal = 2 },
        questionActionFromByte('3', false).?,
    );
    try std.testing.expectEqual(
        question_prompt.Action{ .insert_ascii = '3' },
        questionActionFromByte('3', true).?,
    );
    try std.testing.expectEqual(
        question_prompt.Action.backspace,
        questionActionFromByte(0x7F, true).?,
    );
    try std.testing.expect(questionActionFromByte('x', false) == null);
    try std.testing.expect(questionActionFromByte(0x7F, false) == null);
    try std.testing.expect(questionActionFromByte(0x80, true) == null);
}

test "terminal input carries typed question decisions and focused edits" {
    var runtime = Runtime{};
    defer runtime.deinit(std.testing.allocator);

    const choice_context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
        .question_freeform_selected = false,
    };
    const choice = runtime.decodeTerminalByte('3', choice_context);
    try std.testing.expectEqual(
        question_prompt.Action{ .select_ordinal = 2 },
        choice.event.?.raw.question_action.?,
    );

    const freeform_context: input_action.TerminalDecodeContext = .{
        .now_ms = 2,
        .paste_active = false,
        .cancel_pending = false,
        .question_freeform_selected = true,
    };
    const digit = runtime.decodeTerminalByte('3', freeform_context);
    try std.testing.expectEqual(
        question_prompt.Action{ .insert_ascii = '3' },
        digit.event.?.raw.question_action.?,
    );
    const focused_control = runtime.decodeTerminalByte(1, freeform_context);
    try std.testing.expectEqual(
        question_prompt.Action{ .edit_freeform = .cursor_home },
        focused_control.event.?.raw.question_action.?,
    );

    var focused_escape = input_action.TerminalInputIngress{};
    for ("\x1bd") |byte| {
        focused_escape = runtime.decodeTerminalByte(byte, freeform_context);
    }
    try std.testing.expectEqual(
        question_prompt.Action{ .edit_freeform = .delete_word_right },
        focused_escape.event.?.action.question_action.?,
    );

    var shifted_option = input_action.TerminalInputIngress{};
    for ("\x1b[1;2A") |byte| {
        shifted_option = runtime.decodeTerminalByte(byte, freeform_context);
    }
    try std.testing.expectEqual(
        question_prompt.Action{ .move_choice = .previous },
        shifted_option.event.?.action.question_action.?,
    );

    var remapped_cancel = input_action.TerminalInputIngress{};
    for ("\x1b[99;5u") |byte| {
        remapped_cancel = runtime.decodeTerminalByte(byte, choice_context);
    }
    try std.testing.expectEqual(
        question_prompt.Action.cancel,
        remapped_cancel.event.?.action.question_action.?,
    );
}

test "terminal reply ownership precedes active paste transport" {
    var monitor = theme_monitor.Monitor{};
    monitor.start();

    try std.testing.expect(monitor.takeQueryRequest(0) == null);
    for ("\x1b[?997;1n") |byte| _ = monitor.feed(byte, 1);
    try std.testing.expectEqual(
        theme_monitor.QueryRequest.response_fence,
        monitor.takeQueryRequest(1000).?,
    );
    try std.testing.expectEqual(
        TerminalInputOwner.theme_monitor,
        terminalInputOwner(&monitor, true),
    );

    for ("\x1b[?1;2;4c") |byte| {
        try std.testing.expect(monitor.feed(byte, 1001) != .forward);
    }
    try std.testing.expectEqual(
        TerminalInputOwner.paste,
        terminalInputOwner(&monitor, true),
    );
}

test "approval bytes translate to typed decision actions" {
    try std.testing.expectEqual(approval_decision.Action.deny, approvalActionFromByte(3).?);
    try std.testing.expectEqual(approval_decision.Action.submit, approvalActionFromByte('\r').?);
    try std.testing.expectEqual(approval_decision.Action.tab, approvalActionFromByte('\t').?);
    try std.testing.expectEqual(approval_decision.Action.backspace, approvalActionFromByte(0x7F).?);
    try std.testing.expectEqual(
        approval_decision.Action{ .number = 2 },
        approvalActionFromByte('3').?,
    );
    try std.testing.expectEqual(
        approval_decision.Action{ .insert_ascii = 'x' },
        approvalActionFromByte('x').?,
    );
    try std.testing.expect(approvalActionFromByte(0x80) == null);
}

test "terminal input carries typed approval decisions and focused edits" {
    var runtime = Runtime{};
    defer runtime.deinit(std.testing.allocator);
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
    };

    const decision = runtime.decodeTerminalByte('3', context);
    try std.testing.expectEqual(
        approval_decision.Action{ .number = 2 },
        decision.event.?.raw.approval_action.?,
    );

    const focused_control = runtime.decodeTerminalByte(1, context);
    try std.testing.expectEqual(
        approval_decision.Action{ .edit_draft = .cursor_home },
        focused_control.event.?.raw.approval_action.?,
    );

    _ = runtime.decodeTerminalByte(0x1b, context);
    const focused_escape = runtime.decodeTerminalByte('d', context);
    try std.testing.expectEqual(
        approval_decision.DraftAction.delete_word_right,
        focused_escape.event.?.action.approval_focused_edit.?,
    );
}

test "deletion families remove forward and reverse selections first" {
    const DeleteKind = enum {
        character_left,
        character_right,
        word_left,
        whitespace_word_left,
        word_right,
        line_start,
        line_end,
    };
    const alloc = std.testing.allocator;

    for ([_]bool{ false, true }) |reverse| {
        for (std.enums.values(DeleteKind)) |kind| {
            var runtime: InputRuntime = .{};
            defer runtime.deinit(alloc);
            try runtime.textReplacementState().replace(alloc, "alpha beta");
            if (reverse) {
                _ = runtime.selectionState().begin(8);
                _ = runtime.selectionState().extend(2);
            } else {
                _ = runtime.selectionState().begin(2);
                _ = runtime.selectionState().extend(8);
            }

            const changed = switch (kind) {
                .character_left => try runtime.deletionState(null).delete(
                    alloc,
                    .character_left,
                    .clear,
                ),
                .character_right => try runtime.deletionState(null).delete(
                    alloc,
                    .character_right,
                    .clear,
                ),
                .word_left => try runtime.deletionState(null).delete(
                    alloc,
                    .word_left,
                    .clear,
                ),
                .whitespace_word_left => try runtime.killRingState(null).delete(
                    alloc,
                    .whitespace_word_left,
                ),
                .word_right => try runtime.deletionState(null).delete(
                    alloc,
                    .word_right,
                    .clear,
                ),
                .line_start => try runtime.killRingState(null).delete(alloc, .line_start),
                .line_end => try runtime.killRingState(null).delete(alloc, .line_end),
            };

            try std.testing.expect(changed);
            try std.testing.expectEqualStrings("alta", runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(usize, 2), runtime.edit_state.cursor);
            try std.testing.expect(runtime.edit_state.selectionRange() == null);
            try std.testing.expect(try runtime.undoState().undo(alloc));
            try std.testing.expectEqualStrings("alpha beta", runtime.edit_state.input.items);
        }
    }
}

test "deletion allocation failure preserves the draft" {
    const alloc = std.testing.allocator;
    var runtime: InputRuntime = .{};
    defer runtime.deinit(alloc);
    try runtime.textReplacementState().replace(alloc, "ab");
    _ = runtime.edit_state.setCursor(0);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, runtime.deletionState(null).delete(
        failing.allocator(),
        .character_right,
        .clear,
    ));
    try std.testing.expectEqualStrings("ab", runtime.edit_state.input.items);
}

test "selection bytes are available to bounded replacement input" {
    const alloc = std.testing.allocator;
    var runtime: InputRuntime = .{};
    defer runtime.deinit(alloc);
    try runtime.textReplacementState().replace(alloc, "abcde");

    try std.testing.expectEqual(
        @as(usize, 0),
        runtime.replacementState(null).availableBytesForSelectionOrInsertion(5),
    );
    _ = runtime.selectionState().begin(1);
    _ = runtime.selectionState().extend(4);
    try std.testing.expectEqual(
        @as(usize, 3),
        runtime.replacementState(null).availableBytesForSelectionOrInsertion(5),
    );
}

pub const Runtime = struct {
    terminal_cursor_probe: cursor_probe.Parser = .{},
    terminal_theme_monitor: theme_monitor.Monitor = .{},
    deferred_terminal_input_source: ?DeferredTerminalInputSource = null,
    native_clear_probe: native_clear_probe_runtime.Runtime = .{},
    terminal_action_decoder: terminal_action_decoder.Decoder = .{},

    pub fn deinit(self: *Runtime, alloc: Allocator) void {
        self.native_clear_probe.deinit(alloc);
    }

    pub fn resetEscapeDecoder(self: *Runtime) void {
        self.terminal_action_decoder.reset();
    }

    pub fn hasPendingTerminalAction(self: *const Runtime) bool {
        return self.terminal_action_decoder.hasPending();
    }

    pub fn hasPendingTerminalInput(self: *const Runtime) bool {
        return self.hasPendingTerminalAction() or
            self.terminal_theme_monitor.hasPendingInput() or
            self.terminal_cursor_probe.hasPendingInput();
    }

    pub fn decodeTerminalByte(
        self: *Runtime,
        byte: u8,
        context: input_action.TerminalDecodeContext,
    ) input_action.TerminalInputIngress {
        if (context.paste_active) return terminal_action_decoder.pasteByteIngress(byte);
        return withQuestionInput(
            withApprovalInput(self.terminal_action_decoder.feed(byte, context)),
            context.question_freeform_selected,
        );
    }

    pub fn flushTerminalAction(
        self: *Runtime,
        now_ms: i64,
        timeout_ms: i64,
        paste_active: bool,
    ) input_action.TerminalInputIngress {
        return self.terminal_action_decoder.flush(now_ms, timeout_ms, paste_active);
    }

    pub fn takeDeferredTerminalInputByte(self: *Runtime) ?u8 {
        std.debug.assert(self.deferred_terminal_input_source == null);
        if (self.terminal_theme_monitor.takeDeferredByte()) |byte| {
            self.deferred_terminal_input_source = .theme_monitor;
            return byte;
        }
        if (self.terminal_cursor_probe.takeDeferredByte()) |byte| {
            self.deferred_terminal_input_source = .cursor_probe;
            return byte;
        }
        return null;
    }

    pub fn consumeDeferredTerminalInputDispatch(self: *Runtime) ?DeferredTerminalInputSource {
        const source = self.deferred_terminal_input_source;
        self.deferred_terminal_input_source = null;
        return switch (source orelse return null) {
            .theme_monitor => blk: {
                std.debug.assert(self.terminal_theme_monitor.consumeDeferredInputDispatch());
                break :blk .theme_monitor;
            },
            .cursor_probe => blk: {
                std.debug.assert(self.terminal_cursor_probe.consumeDeferredInputDispatch());
                break :blk .cursor_probe;
            },
        };
    }
};

pub fn scanInputCursorVertical(
    input: *const InputRuntime,
    direction: visual_layout.Direction,
    terminal_cols: u16,
    pending_images: []const types.ImageAttachment,
) visual_layout.VerticalScan {
    return visual_layout.scanAdjacentRow(.{
        .locale = input.locale,
        .input = input.edit_state.input.items,
        .cursor = input.edit_state.cursor,
        .terminal_cols = terminal_cols,
        .images = pending_images,
        .pasted_blocks = input.entities.pasted_blocks.items,
        .image_tokens = input.entities.image_tokens.items,
        .skill_tokens = input.entities.skill_tokens.items,
    }, direction, input.vertical_navigation.preferredColumn());
}

pub fn scanInputCursorRows(
    input: *const InputRuntime,
    direction: visual_layout.Direction,
    row_count: usize,
    terminal_cols: u16,
    pending_images: []const types.ImageAttachment,
) visual_layout.VerticalScan {
    return visual_layout.scanRowDelta(.{
        .locale = input.locale,
        .input = input.edit_state.input.items,
        .cursor = input.edit_state.cursor,
        .terminal_cols = terminal_cols,
        .images = pending_images,
        .pasted_blocks = input.entities.pasted_blocks.items,
        .image_tokens = input.entities.image_tokens.items,
        .skill_tokens = input.entities.skill_tokens.items,
    }, direction, row_count, input.vertical_navigation.preferredColumn());
}

fn applyVerticalTargetForTest(
    runtime: *InputRuntime,
    scan: visual_layout.VerticalScan,
) bool {
    return runtime.vertical_navigation.applyTarget(
        &runtime.edit_state,
        &runtime.entities,
        if (scan.target) |target| target.raw_offset else null,
        scan.preferred_column,
    );
}

fn moveVerticalForTest(
    runtime: *InputRuntime,
    direction: visual_layout.Direction,
    terminal_cols: u16,
    pending_images: []const types.ImageAttachment,
) bool {
    return applyVerticalTargetForTest(
        runtime,
        scanInputCursorVertical(
            runtime,
            direction,
            terminal_cols,
            pending_images,
        ),
    );
}

fn moveHorizontalForTest(
    runtime: *InputRuntime,
    motion: input_action.MoveKind,
) bool {
    return horizontal_navigation.move(
        motion,
        &runtime.edit_state,
        &runtime.entities,
        &runtime.vertical_navigation,
    );
}

fn navigateComposerHistoryWithEntitiesForTest(
    runtime: *InputRuntime,
    alloc: Allocator,
    delta: i32,
    active_images: ?*ImageBlocks,
    first_image_id: usize,
    max_len: usize,
) !composer_history.NavigationResult {
    return runtime.composer_history.navigate(
        alloc,
        delta,
        .{
            .edit = &runtime.edit_state,
            .entities = &runtime.entities,
            .picker = &runtime.picker,
            .vertical_navigation = &runtime.vertical_navigation,
            .input_limit_rejection = &runtime.input_limit_rejection,
            .images = active_images,
        },
        first_image_id,
        max_len,
    );
}

fn navigateComposerHistoryForTest(
    runtime: *InputRuntime,
    alloc: Allocator,
    delta: i32,
) !void {
    const result = try navigateComposerHistoryWithEntitiesForTest(
        runtime,
        alloc,
        delta,
        null,
        1,
        std.math.maxInt(usize),
    );
    switch (result) {
        .unchanged, .limit_exceeded => {},
        .moved => |image_count| std.debug.assert(image_count == 0),
    }
}

fn primeComposerHistoryDraftForTest(
    runtime: *InputRuntime,
    alloc: Allocator,
    draft_text: []const u8,
) !void {
    try runtime.composer_history.record(
        alloc,
        1,
        "history entry",
        &.{},
        &.{},
        &.{},
        &.{},
        &.{},
    );
    try runtime.edit_state.setText(alloc, draft_text);
    try navigateComposerHistoryForTest(runtime, alloc, -1);
}

const MouseReportDiscardResult = escape_parser.MouseReportDiscardResult;
const isMouseReportDiscardStage = escape_parser.isMouseReportDiscardStage;
const isControlSequenceDiscardStage = escape_parser.isControlSequenceDiscardStage;
const beginMouseReportDiscard = escape_parser.beginMouseReportDiscard;
const consumeMouseReportDiscardByte = escape_parser.consumeMouseReportDiscardByte;
const consumeInputEscapeByte = escape_parser.consumeInputEscapeByte;
const consumeInputEscapeByteWithMouse = escape_parser.consumeInputEscapeByteWithMouse;
const controlByteFeatureAction = escape_parser.controlByteFeatureAction;

test "active model picker query tracks fast token start" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "/model anthropic/claude-opus-4.6 high f");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    try runtime.picker.beginModelPickerFlow(std.testing.allocator, "anthropic/claude-opus-4.6", 3, true, .fast);

    const query = runtime.picker.activeModelPickerQuery(&runtime.edit_state).?;
    try std.testing.expectEqual(picker_state.ModelPickerStage.fast, query.stage);
    try std.testing.expectEqualStrings("f", query.query);
    try std.testing.expectEqual("/model anthropic/claude-opus-4.6 high ".len, query.token_start);
}

test "bare model command and model-shaped predicates follow the cursor and query text" {
    const Case = struct {
        input: []const u8,
        cursor: ?usize = null,
        bare: bool,
        model_query: ?bool = null,
        model_shaped: ?bool = null,
    };
    const cases = [_]Case{
        .{ .input = "  /model", .bare = true },
        .{ .input = "/model", .bare = true, .model_shaped = true },
        .{ .input = "/model claude", .bare = false },
        .{ .input = "/model", .cursor = 3, .bare = false },
        .{ .input = "/model ", .bare = false, .model_query = true, .model_shaped = true },
        .{ .input = "/mo", .bare = false, .model_shaped = false },
    };

    for (cases) |case| {
        var runtime = InputRuntime{};
        defer runtime.deinit(std.testing.allocator);
        try runtime.edit_state.setText(std.testing.allocator, case.input);
        if (case.cursor) |cursor| runtime.edit_state.cursor = cursor;

        try std.testing.expectEqual(
            case.bare,
            picker_state.isBareModelCommandAtCursor(&runtime.edit_state),
        );
        if (case.model_query) |expected| {
            try std.testing.expectEqual(
                expected,
                runtime.picker.activeModelPickerQuery(&runtime.edit_state) != null,
            );
        }
        if (case.model_shaped) |expected| {
            try std.testing.expectEqual(
                expected,
                runtime.picker.isModelShapedInput(&runtime.edit_state),
            );
        }
    }
}

test "active file picker query opens only at token boundaries and reports offsets" {
    const Case = struct {
        input: []const u8,
        query: ?[]const u8,
        at_offset: ?usize = null,
        token_start: ?usize = null,
        quoted: bool = false,
    };
    const cases = [_]Case{
        .{ .input = "@sr", .query = "sr", .at_offset = 0, .token_start = 1 },
        .{ .input = "@", .query = "", .at_offset = 0, .token_start = 1 },
        .{
            .input = "look at @src/main",
            .query = "src/main",
            .at_offset = "look at ".len,
            .token_start = "look at @".len,
        },
        .{ .input = "look at (@src/main", .query = "src/main" },
        .{ .input = "look at [@src/main", .query = "src/main" },
        .{ .input = "look at {@src/main", .query = "src/main" },
        .{ .input = "look at <@src/main", .query = "src/main" },
        .{ .input = "look at '@src/main", .query = "src/main" },
        .{ .input = "look at \"@src/main", .query = "src/main" },
        .{ .input = "look at `@src/main", .query = "src/main" },
        .{ .input = "look at (@dir/file(name", .query = "dir/file(name" },
        .{ .input = "user@host", .query = null },
        .{
            .input = "review @\"space dir/fi",
            .query = "space dir/fi",
            .at_offset = "review ".len,
            .token_start = "review @\"".len,
            .quoted = true,
        },
        .{ .input = "review @\"space dir/file.txt\"", .query = null },
    };

    for (cases) |case| {
        var runtime = InputRuntime{};
        defer runtime.deinit(std.testing.allocator);
        try runtime.edit_state.setText(std.testing.allocator, case.input);

        const maybe_query = runtime.picker.activeFilePickerQuery(&runtime.edit_state);
        const expected_query = case.query orelse {
            try std.testing.expectEqual(@as(?picker_state.FilePickerQuery, null), maybe_query);
            continue;
        };
        const query = maybe_query orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(expected_query, query.query);
        try std.testing.expectEqual(case.quoted, query.quoted);
        if (case.at_offset) |at_offset| try std.testing.expectEqual(at_offset, query.at_offset);
        if (case.token_start) |token_start| try std.testing.expectEqual(token_start, query.token_start);
    }
}

test "inline picker queries recognize a later whitespace-delimited token" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, kind: picker_state.InlinePickerKind }{
        .{ .input = "explain $man", .kind = .skill },
        .{ .input = "explain /he", .kind = .slash },
        .{ .input = "\n   /", .kind = .slash },
    };
    for (cases) |case| {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.textReplacementState().replace(alloc, case.input);
        try std.testing.expectEqual(case.kind, runtime.picker.inlinePickerTriggerKind(&runtime.edit_state).?);
    }

    var skill = InputRuntime{};
    defer skill.deinit(alloc);
    try skill.textReplacementState().replace(alloc, "explain $man");
    const skill_query = skill.picker.activeInlineSkillQuery(&skill.edit_state).?;
    try std.testing.expectEqualStrings("man", skill_query.query);
    try std.testing.expectEqual("explain ".len, skill_query.dollar_offset);
    try std.testing.expectEqual("explain $".len, skill_query.token_start);

    var slash = InputRuntime{};
    defer slash.deinit(alloc);
    try slash.textReplacementState().replace(alloc, "explain /he");
    try std.testing.expectEqualStrings("/he", slash.picker.activeInlineSlashQuery(&slash.edit_state).?.prefix);
}

test "active inline slash query preserves leading menu and rejects incomplete tokens" {
    const cases = [_][]const u8{
        "/he",
        "  /he",
        "explain /",
        "explain/he",
        "explain /help ",
    };
    for (cases) |input| {
        var runtime = InputRuntime{};
        defer runtime.deinit(std.testing.allocator);
        try runtime.textReplacementState().replace(std.testing.allocator, input);
        try std.testing.expectEqual(@as(?picker_state.InlineSlashQuery, null), runtime.picker.activeInlineSlashQuery(&runtime.edit_state));
    }

    var mid_cursor = InputRuntime{};
    defer mid_cursor.deinit(std.testing.allocator);
    try mid_cursor.textReplacementState().replace(std.testing.allocator, "explain /help later");
    mid_cursor.edit_state.cursor = "explain /he".len;
    try std.testing.expectEqual(@as(?picker_state.InlineSlashQuery, null), mid_cursor.picker.activeInlineSlashQuery(&mid_cursor.edit_state));
}

test "inline skill dismissal persists for its token episode and resets after whitespace" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);
    try runtime.textReplacementState().replace(std.testing.allocator, "explain $man");

    runtime.picker.dismissInlinePicker(.skill);
    try runtime.insertionState().insertByte(std.testing.allocator, 'a', .clear);
    try std.testing.expect(runtime.picker.isInlinePickerDismissed(.skill));
    try std.testing.expectEqual(@as(?picker_state.InlineSkillQuery, null), runtime.picker.activeInlineSkillQuery(&runtime.edit_state));

    try runtime.insertionState().insertByte(std.testing.allocator, ' ', .clear);
    try std.testing.expect(!runtime.picker.isInlinePickerDismissed(.skill));
}

test "filter completion labels match trimmed queries case-insensitively" {
    const options = [_][]const u8{ "auto", "low", "medium", "high", "max" };
    const cases = [_]struct { query: []const u8, expected: []const u8 }{
        .{ .query = "H", .expected = "high" },
        .{ .query = " max ", .expected = "max" },
    };

    for (cases) |case| {
        var out: [5][]const u8 = undefined;
        const count = picker_state.filterCompletionLabels(case.query, &options, &out);
        try std.testing.expectEqual(@as(usize, 1), count);
        try std.testing.expectEqualStrings(case.expected, out[0]);
    }
}

test "prompt history recall restores compact paste backing" {
    const alloc = std.testing.allocator;
    const placeholder = "[Pasted text #1, 1 line]";
    const backing = "x" ** (paste_blocks.large_paste_char_threshold + 1);
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.edit_state.input.appendSlice(alloc, placeholder);
    try appendPastedBlockForTest(&runtime, alloc, 1, backing);
    try runtime.composer_history.record(
        alloc,
        100,
        placeholder,
        runtime.entities.pasted_blocks.items,
        &.{},
        &.{},
        &.{},
        &.{},
    );
    runtime.inputResetState().clearCurrent(alloc);
    paste_blocks.clearBlocks(alloc, &runtime.entities.pasted_blocks);

    try navigateComposerHistoryForTest(&runtime, alloc, -1);

    try std.testing.expectEqualStrings(placeholder, runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqualStrings(backing, runtime.entities.pasted_blocks.items[0].text);
}

test "prompt history recall restores image snapshots with fresh ids and exact skills" {
    const alloc = std.testing.allocator;
    const original_bytes = "\x89PNG\r\n\x1a\nhistory";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var source = try tmp.dir.createFile(std.testing.io, "history.png", .{});
        defer source.close(std.testing.io);
        try source.writeStreamingAll(std.testing.io, original_bytes);
    }
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "history.png");
    defer alloc.free(source_path);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.fs.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    const input = "see [Image #8] $review";
    try runtime.edit_state.input.appendSlice(alloc, input);
    try appendCapturedImageBlockForTest(
        &runtime,
        &images,
        alloc,
        source_path,
        snapshot_dir,
        8,
    );
    const skill_start = "see [Image #8] ".len;
    try runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = skill_start,
        .raw_end = skill_start + "$review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/exact/review/SKILL.md"),
    });
    try runtime.composer_history.record(
        alloc,
        100,
        runtime.edit_state.input.items,
        runtime.entities.pasted_blocks.items,
        images.items,
        runtime.entities.image_tokens.items,
        runtime.entities.skill_tokens.items,
        runtime.entities.detached_skills.items,
    );
    {
        var source = try tmp.dir.createFile(
            std.testing.io,
            "history.png",
            .{ .truncate = true },
        );
        defer source.close(std.testing.io);
        try source.writeStreamingAll(
            std.testing.io,
            "\x89PNG\r\n\x1a\nhistory-replaced",
        );
    }
    var replacement_images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&replacement_images, alloc);
    var replacement = try image_attachments.loadImageAttachment(
        alloc,
        source_path,
    );
    var replacement_owned = true;
    errdefer if (replacement_owned) {
        image_attachments.discardImageAttachment(alloc, replacement);
    };
    replacement.id = 8;
    try image_attachments.captureImageSnapshot(
        alloc,
        &replacement,
        snapshot_dir,
    );
    try replacement_images.append(alloc, replacement);
    replacement_owned = false;
    try runtime.composer_history.record(
        alloc,
        100,
        runtime.edit_state.input.items,
        runtime.entities.pasted_blocks.items,
        replacement_images.items,
        runtime.entities.image_tokens.items,
        runtime.entities.skill_tokens.items,
        runtime.entities.detached_skills.items,
    );
    try std.testing.expectEqual(@as(usize, 2), runtime.composer_history.count());
    try std.testing.expect(!std.mem.eql(
        u8,
        runtime.composer_history.viewEntry(0).?.images[0].snapshot_sha256.?,
        runtime.composer_history.viewEntry(1).?.images[0].snapshot_sha256.?,
    ));

    for (images.items) |image| types.freeImageAttachment(alloc, image);
    images.clearRetainingCapacity();
    runtime.inputResetState().clearCurrent(alloc);

    try std.testing.expectEqual(
        composer_history.NavigationResult{ .moved = 1 },
        try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            -1,
            &images,
            100,
            4096,
        ),
    );
    try std.testing.expectEqualStrings("see [Image #100] $review", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
    try std.testing.expectEqual(@as(usize, 100), images.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 100), runtime.entities.image_tokens.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings(
        "/tmp/exact/review/SKILL.md",
        runtime.entities.skill_tokens.items[0].path,
    );
    try std.testing.expect(runtime.entities.isValidSkillToken(
        runtime.edit_state.input.items,
        runtime.entities.skill_tokens.items[0],
    ));
}

test "prompt history semantic dedupe distinguishes paste and skill provenance" {
    const alloc = std.testing.allocator;
    const text = "$review check";
    const codex = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = 0,
        .raw_end = "$review".len,
        .name = "review",
        .path = "/tmp/codex/review/SKILL.md",
    }};
    const claude = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = 0,
        .raw_end = "$review".len,
        .name = "review",
        .path = "/tmp/claude/review/SKILL.md",
    }};
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.composer_history.record(alloc, 100, text, &.{}, &.{}, &.{}, &codex, &.{});
    try runtime.composer_history.record(alloc, 100, text, &.{}, &.{}, &.{}, &codex, &.{});
    try runtime.composer_history.record(alloc, 100, text, &.{}, &.{}, &.{}, &claude, &.{});

    try std.testing.expectEqual(@as(usize, 2), runtime.composer_history.count());
    try std.testing.expectEqualStrings(
        "/tmp/codex/review/SKILL.md",
        runtime.composer_history.viewEntry(0).?.skill_tokens[0].path,
    );
    try std.testing.expectEqualStrings(
        "/tmp/claude/review/SKILL.md",
        runtime.composer_history.viewEntry(1).?.skill_tokens[0].path,
    );

    const placeholder = "[Pasted text #4, 1 line]";
    const first_paste = [_]paste_blocks.PastedBlock{.{
        .id = 4,
        .text = @constCast("first backing"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = placeholder.len },
    }};
    const second_paste = [_]paste_blocks.PastedBlock{.{
        .id = 4,
        .text = @constCast("second backing"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = placeholder.len },
    }};
    var paste_runtime_owner = InputRuntime{};
    defer paste_runtime_owner.deinit(alloc);
    try paste_runtime_owner.composer_history.record(
        alloc,
        100,
        placeholder,
        &first_paste,
        &.{},
        &.{},
        &.{},
        &.{},
    );
    try paste_runtime_owner.composer_history.record(
        alloc,
        100,
        placeholder,
        &second_paste,
        &.{},
        &.{},
        &.{},
        &.{},
    );
    try std.testing.expectEqual(
        @as(usize, 2),
        paste_runtime_owner.composer_history.count(),
    );
}

test "prompt history capture releases partial semantic entries across allocation failures" {
    const backing = std.testing.allocator;
    const text = "[Pasted text #4, 1 line] $review";
    const blocks = [_]paste_blocks.PastedBlock{.{
        .id = 4,
        .text = @constCast("paste backing"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = "[Pasted text #4, 1 line]".len },
    }};
    const skills = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = "[Pasted text #4, 1 line] ".len,
        .raw_end = text.len,
        .name = "review",
        .path = "/tmp/exact/review/SKILL.md",
    }};

    var probe = std.testing.FailingAllocator.init(backing, .{});
    {
        var runtime = InputRuntime{};
        try runtime.composer_history.record(
            probe.allocator(),
            100,
            text,
            &blocks,
            &.{},
            &.{},
            &skills,
            &.{},
        );
        runtime.deinit(probe.allocator());
    }
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            backing,
            .{ .fail_index = fail_index },
        );
        var runtime = InputRuntime{};
        if (runtime.composer_history.record(
            failing.allocator(),
            100,
            text,
            &blocks,
            &.{},
            &.{},
            &skills,
            &.{},
        )) {
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        try std.testing.expectEqual(@as(usize, 0), runtime.composer_history.count());
        runtime.deinit(failing.allocator());
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "prompt history replacement preserves the draft across allocation failures" {
    const Fixture = struct {
        const history_text = "[Pasted text #4, 1 line] $review";
        const history_blocks = [_]paste_blocks.PastedBlock{.{
            .id = 4,
            .text = @constCast("paste backing"),
            .line_count = 1,
            .span = .{
                .raw_start = 0,
                .raw_end = "[Pasted text #4, 1 line]".len,
            },
        }};
        const history_skills = [_]visual_layout.SkillTokenSpan{.{
            .raw_start = "[Pasted text #4, 1 line] ".len,
            .raw_end = history_text.len,
            .name = "review",
            .path = "/tmp/exact/review/SKILL.md",
        }};

        fn init(runtime: *InputRuntime, alloc: Allocator) !void {
            try runtime.composer_history.record(
                alloc,
                100,
                history_text,
                &history_blocks,
                &.{},
                &.{},
                &history_skills,
                &.{},
            );
            try runtime.edit_state.input.appendSlice(alloc, "unsent draft");
            runtime.edit_state.cursor = runtime.edit_state.input.items.len;
        }
    };
    const backing = std.testing.allocator;

    var probe = std.testing.FailingAllocator.init(backing, .{});
    var replacement_allocations: usize = undefined;
    {
        var runtime = InputRuntime{};
        try Fixture.init(&runtime, probe.allocator());
        const first_replacement_allocation = probe.alloc_index;
        _ = try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            probe.allocator(),
            -1,
            null,
            1,
            4096,
        );
        replacement_allocations = probe.alloc_index - first_replacement_allocation;
        runtime.deinit(probe.allocator());
    }
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..replacement_allocations) |replacement_fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{});
        var runtime = InputRuntime{};
        try Fixture.init(&runtime, failing.allocator());
        failing.fail_index = failing.alloc_index + replacement_fail_index;

        if (navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            failing.allocator(),
            -1,
            null,
            1,
            4096,
        )) |_| {
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        try std.testing.expectEqualStrings("unsent draft", runtime.edit_state.input.items);
        try std.testing.expectEqual(
            @as(usize, "unsent draft".len),
            runtime.edit_state.cursor,
        );
        try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
        try std.testing.expect(runtime.composer_history.draftView() == null);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.skill_tokens.items.len);

        runtime.deinit(failing.allocator());
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "prompt history restores the saved draft after editing a recalled entry" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.composer_history.record(alloc, 100, "historical prompt", &.{}, &.{}, &.{}, &.{}, &.{});
    try runtime.edit_state.input.appendSlice(alloc, "unsent draft");

    try navigateComposerHistoryForTest(&runtime, alloc, -1);
    try runtime.insertionState().insertSlice(alloc, "_edited", .preserve);
    try std.testing.expectEqualStrings("historical prompt_edited", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, 0), runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("unsent draft", runtime.composer_history.draftText().?);

    try navigateComposerHistoryForTest(&runtime, alloc, 1);
    try std.testing.expectEqualStrings("unsent draft", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
    try std.testing.expect(runtime.composer_history.draftView() == null);
}

test "prompt history restores the complete saved semantic draft" {
    const alloc = std.testing.allocator;
    const original_bytes = "\x89PNG\r\n\x1a\nsaved-draft";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var source = try tmp.dir.createFile(std.testing.io, "draft.png", .{});
        defer source.close(std.testing.io);
        try source.writeStreamingAll(std.testing.io, original_bytes);
    }
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "draft.png");
    defer alloc.free(source_path);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.fs.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    try runtime.composer_history.record(
        alloc,
        100,
        "historical prompt",
        &.{},
        &.{},
        &.{},
        &.{},
        &.{},
    );
    const draft = "[Pasted text #4, 1 line] [Image #8] $review";
    try runtime.edit_state.input.appendSlice(alloc, draft);
    try appendPastedBlockForTest(&runtime, alloc, 4, "saved paste backing");
    try appendCapturedImageBlockForTest(
        &runtime,
        &images,
        alloc,
        source_path,
        snapshot_dir,
        8,
    );
    const skill_start = draft.len - "$review".len;
    try runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = skill_start,
        .raw_end = draft.len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/exact/review/SKILL.md"),
    });
    runtime.edit_state.cursor = 5;

    try std.testing.expectEqual(
        composer_history.NavigationResult{ .moved = 0 },
        try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            -1,
            &images,
            100,
            4096,
        ),
    );
    try std.testing.expectEqualStrings("historical prompt", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), images.items.len);

    try std.testing.expectEqual(
        composer_history.NavigationResult{ .moved = 0 },
        try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            1,
            &images,
            100,
            4096,
        ),
    );
    try std.testing.expectEqualStrings(draft, runtime.edit_state.input.items);
    try std.testing.expectEqual(draft.len, runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqualStrings(
        "saved paste backing",
        runtime.entities.pasted_blocks.items[0].text,
    );
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
    try std.testing.expectEqual(@as(usize, 8), images.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 8), runtime.entities.image_tokens.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings(
        "/tmp/exact/review/SKILL.md",
        runtime.entities.skill_tokens.items[0].path,
    );
    try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
    try std.testing.expect(runtime.composer_history.draftView() == null);
}

test "prompt history limit counts registered paste backing text" {
    const alloc = std.testing.allocator;
    const placeholder = "[Pasted text #1, 1 line]";
    const backing = "x" ** (paste_blocks.large_paste_char_threshold + 1);
    const blocks = [_]paste_blocks.PastedBlock{.{
        .id = 1,
        .text = @constCast(backing),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = placeholder.len },
    }};
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.composer_history.record(
        alloc,
        100,
        placeholder,
        &blocks,
        &.{},
        &.{},
        &.{},
        &.{},
    );
    try runtime.edit_state.input.appendSlice(alloc, "draft");

    try std.testing.expectEqual(
        composer_history.NavigationResult{ .limit_exceeded = backing.len },
        try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            -1,
            null,
            1,
            backing.len - 1,
        ),
    );
    try std.testing.expectEqualStrings("draft", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
}

test "prompt history corrupt image rejection preserves the active draft" {
    const alloc = std.testing.allocator;
    const original_bytes = "\x89PNG\r\n\x1a\nhistory";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var source = try tmp.dir.createFile(std.testing.io, "history.png", .{});
        defer source.close(std.testing.io);
        try source.writeStreamingAll(std.testing.io, original_bytes);
    }
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "history.png");
    defer alloc.free(source_path);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.fs.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    try runtime.edit_state.input.appendSlice(alloc, "[Image #8]");
    try appendCapturedImageBlockForTest(
        &runtime,
        &images,
        alloc,
        source_path,
        snapshot_dir,
        8,
    );
    try runtime.composer_history.record(
        alloc,
        100,
        runtime.edit_state.input.items,
        &.{},
        images.items,
        runtime.entities.image_tokens.items,
        &.{},
        &.{},
    );
    const snapshot_path = runtime.composer_history.viewEntry(0).?.images[0].snapshot_path.?;
    {
        var snapshot = try std.Io.Dir.createFileAbsolute(
            std.testing.io,
            snapshot_path,
            .{ .truncate = true },
        );
        defer snapshot.close(std.testing.io);
        try snapshot.writeStreamingAll(std.testing.io, "corrupt");
    }
    for (images.items) |image| types.freeImageAttachment(alloc, image);
    images.clearRetainingCapacity();
    runtime.inputResetState().clearCurrent(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "unsent draft");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    runtime.vertical_navigation.preferred_column = 3;

    try std.testing.expectError(
        error.ImageSnapshotCorrupt,
        navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            -1,
            &images,
            100,
            4096,
        ),
    );
    try std.testing.expectEqualStrings("unsent draft", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "unsent draft".len), runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
    try std.testing.expect(runtime.composer_history.draftView() == null);
    try std.testing.expectEqual(@as(usize, 0), images.items.len);
    try std.testing.expectEqual(@as(?usize, 3), runtime.vertical_navigation.preferredColumn());
}

test "backspace removes image placeholder atomically and frees its attachment" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var snapshot = try tmp.dir.createFile(std.testing.io, "snapshot.bin", .{});
        defer snapshot.close(std.testing.io);
        try snapshot.writeStreamingAll(std.testing.io, "snapshot");
    }
    const snapshot_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "snapshot.bin");
    defer alloc.free(snapshot_path);
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    var blocks: ImageBlocks = .empty;
    defer {
        for (blocks.items) |img| {
            alloc.free(img.path);
            alloc.free(img.media_type);
        }
        blocks.deinit(alloc);
    }

    try runtime.edit_state.input.appendSlice(alloc, "ab[Image #7]cd");
    runtime.edit_state.cursor = "ab[Image #7]".len;
    try runtime.entities.image_tokens.append(alloc, .{
        .id = 7,
        .span = .{ .raw_start = "ab".len, .raw_end = "ab[Image #7]".len },
    });
    try blocks.append(alloc, .{
        .id = 7,
        .path = try test_env.dirJoinPath(alloc, tmp.dir, "x.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
        .snapshot_path = try alloc.dupe(u8, snapshot_path),
        .snapshot_sha256 = try alloc.dupe(u8, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"),
    });

    try std.testing.expect(try runtime.deletionState(&blocks).delete(
        alloc,
        .character_left,
        .clear,
    ));
    try std.testing.expectEqualStrings("abcd", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 0), blocks.items.len);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(std.testing.io, snapshot_path, .{}),
    );
}

test "backspace image placeholder removal preserves sorted attachment ids" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    var blocks: ImageBlocks = .empty;
    defer {
        for (blocks.items) |img| {
            alloc.free(img.path);
            alloc.free(img.media_type);
        }
        blocks.deinit(alloc);
    }

    try runtime.edit_state.input.appendSlice(alloc, "[Image #1][Image #2][Image #3]");
    runtime.edit_state.cursor = "[Image #1][Image #2]".len;
    var token_start: usize = 0;
    inline for (.{ 1, 2, 3 }) |id| {
        var token_buf: [32]u8 = undefined;
        const token = try std.fmt.bufPrint(&token_buf, "[Image #{d}]", .{id});
        try runtime.entities.image_tokens.append(alloc, .{
            .id = id,
            .span = .{ .raw_start = token_start, .raw_end = token_start + token.len },
        });
        token_start += token.len;
        try blocks.append(alloc, .{
            .id = id,
            .path = try std.fmt.allocPrint(alloc, "/tmp/{d}.png", .{id}),
            .media_type = try alloc.dupe(u8, "image/png"),
        });
    }

    try std.testing.expect(try runtime.deletionState(&blocks).delete(
        alloc,
        .character_left,
        .clear,
    ));
    try std.testing.expectEqual(@as(usize, 2), blocks.items.len);
    try std.testing.expect(image_attachments.imageAttachmentsSortedById(blocks.items));
    try std.testing.expectEqual(@as(usize, 1), blocks.items[0].id);
    try std.testing.expectEqual(@as(usize, 3), blocks.items[1].id);
}

test "prompt history bulk install preserves chronological bytes and replaces prior entries" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.composer_history.record(alloc, 100, "old", &.{}, &.{}, &.{}, &.{}, &.{});
    const invalid = [_]u8{ 0xff, 0x00, 0xfe };

    try runtime.composer_history.installTextEntries(alloc, &.{ "first", &invalid, "third" });

    try std.testing.expectEqual(@as(usize, 3), runtime.composer_history.count());
    try std.testing.expectEqualStrings("first", runtime.composer_history.entryText(0).?);
    try std.testing.expectEqualSlices(u8, &invalid, runtime.composer_history.entryText(1).?);
    try std.testing.expectEqualStrings("third", runtime.composer_history.entryText(2).?);
    try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
}

test "input escape parser maps key encodings to semantic actions" {
    const Case = struct { []const u8, InputEscapeAction };
    const cases = [_]Case{
        // Plain arrows stay distinct from the Meta and modified history arrows.
        .{ "[A", .cursor_up },
        .{ "[B", .cursor_down },
        .{ "OA", .cursor_up },
        .{ "OB", .cursor_down },
        .{ "[1;1A", .cursor_up },
        .{ "[1;1B", .cursor_down },
        .{ "[57352;1u", .cursor_up },
        .{ "[57353;1u", .cursor_down },
        .{ "[57352u", .cursor_up },
        .{ "[57353u", .cursor_down },
        .{ "[D", .cursor_left },
        .{ "[C", .cursor_right },
        .{ "[H", .home },
        .{ "[1~", .home },
        .{ "[3~", .delete_next },
        .{ "[4~", .end },
        .{ "[5~", .page_up },
        .{ "[6~", .page_down },
        .{ "[7~", .home },
        .{ "[8~", .end },
        // Unmodified kitty Escape ignores lock bits and key-release events.
        .{ "[27u", .escape },
        .{ "[27;1u", .escape },
        .{ "[27;1:1u", .escape },
        .{ "[27;1:2u", .escape },
        .{ "[27;1:3u", .ignore },
        .{ "[27;129u", .escape },
        .{ "[27;129:1u", .escape },
        .{ "[27;65u", .escape },
        .{ "[27;65:1u", .escape },
        // Kitty Backspace, Enter, and Tab resolve to their control bytes.
        .{ "[127u", .{ .remapped_byte = 127 } },
        .{ "[127;1u", .{ .remapped_byte = 127 } },
        .{ "[127;3u", .delete_word_left },
        .{ "[127;9u", .delete_to_line_start },
        .{ "[13u", .{ .remapped_byte = '\r' } },
        .{ "[13;1u", .{ .remapped_byte = '\r' } },
        .{ "[9u", .{ .remapped_byte = '\t' } },
        .{ "[9;1u", .{ .remapped_byte = '\t' } },
        // An unmapped single-parameter CSI u must resolve, or the leading ESC stays armed.
        .{ "[49u", .ignore },
        .{ "[111u", .ignore },
        // Complete unknown CSI and SS3 sequences are consumed.
        .{ "[I", .ignore },
        .{ "[1;2R", .ignore },
        .{ "[>0q", .ignore },
        .{ "O1;2P", .ignore },
        // Modified arrows keep their intent.
        .{ "[57352;2u", moveEscape(.visual_up, true) },
        .{ "[57352;3u", moveEscape(.paragraph_up, false) },
        .{ "[57353;5u", moveEscape(.visual_down, false) },
        .{ "[57353;9u", moveEscape(.draft_end, false) },
        .{ "[1;4D", moveEscape(.word_left, true) },
        // A double escape carries Meta intent.
        .{ "\x1b[A", moveEscape(.paragraph_up, false) },
        .{ "\x1b[B", moveEscape(.paragraph_down, false) },
        .{ "\x1bOA", moveEscape(.paragraph_up, false) },
        .{ "\x1bOB", moveEscape(.paragraph_down, false) },
        .{ "\x1b[D", moveEscape(.word_left, false) },
        .{ "\x1b[C", moveEscape(.word_right, false) },
        .{ "\x1bb", .word_left },
        .{ "\x1bd", .{ .composer_shortcut = .delete_word_right } },
        // Alt+d deletes the next word in every encoding.
        .{ "d", .{ .composer_shortcut = .delete_word_right } },
        .{ "[100;3u", .delete_word_right },
        .{ "[27;3;100~", .delete_word_right },
        // Shift survives enhanced control and alt movement aliases.
        .{ "[97;6u", moveEscape(.line_start, true) },
        .{ "[27;6;97~", moveEscape(.line_start, true) },
        .{ "[98;6u", moveEscape(.character_left, true) },
        .{ "[27;6;98~", moveEscape(.character_left, true) },
        .{ "[101;6u", moveEscape(.line_end, true) },
        .{ "[27;6;101~", moveEscape(.line_end, true) },
        .{ "[102;6u", moveEscape(.character_right, true) },
        .{ "[27;6;102~", moveEscape(.character_right, true) },
        .{ "[98;4u", moveEscape(.word_left, true) },
        .{ "[27;4;98~", moveEscape(.word_left, true) },
        .{ "[102;4u", moveEscape(.word_right, true) },
        .{ "[27;4;102~", moveEscape(.word_right, true) },
        // Meta and modified keys map to word, line, and draft edits.
        .{ "b", .word_left },
        .{ "f", .word_right },
        .{ "\x7f", .delete_word_left },
        .{ "[98;3u", .word_left },
        .{ "[102;3u", .word_right },
        .{ "[1;3D", moveEscape(.word_left, false) },
        .{ "[1;3C", moveEscape(.word_right, false) },
        .{ "[1;5D", moveEscape(.word_left, false) },
        .{ "[1;5C", moveEscape(.word_right, false) },
        .{ "[1;9D", moveEscape(.line_start, false) },
        .{ "[1;9C", moveEscape(.line_end, false) },
        .{ "[1;9A", moveEscape(.draft_start, false) },
        .{ "[1;9B", moveEscape(.draft_end, false) },
        .{ "[3;3~", .delete_word_right },
        .{ "[3;9~", .delete_to_line_end },
        // Alt and Shift Enter insert a newline; Ctrl+Enter submits a follow-up.
        .{ "\r", .insert_newline },
        .{ "[13;3u", .insert_newline },
        .{ "[27;3;13~", .insert_newline },
        .{ "[13;2u", .insert_newline },
        .{ "[27;2;13~", .insert_newline },
        .{ "[13;5u", .submit_follow_up },
        // Enhanced Ctrl+S is its control byte, never a newline; encoded Shift+Space stays text.
        .{ "[115;5u", .{ .remapped_byte = 19 } },
        .{ "[83;5u", .{ .remapped_byte = 19 } },
        .{ "[27;5;115~", .{ .remapped_byte = 19 } },
        .{ "[32;2u", .{ .remapped_byte = ' ' } },
        .{ "[27;2;32~", .{ .remapped_byte = ' ' } },
        // Shift+Tab toggles the permission mode.
        .{ "[Z", .toggle_permission_mode },
        .{ "[1;2Z", .toggle_permission_mode },
        .{ "[9;2u", .toggle_permission_mode },
        .{ "[27;2;9~", .toggle_permission_mode },
        // Delivered command shortcuts.
        .{ "[114;9u", .open_all_sessions },
        .{ "[97;9u", .{ .composer_shortcut = .select_all } },
        .{ "[99;9u", .{ .composer_shortcut = .copy_selection } },
        .{ "[120;9u", .{ .composer_shortcut = .cut_selection } },
        .{ "[122;9u", .{ .composer_shortcut = .undo } },
        .{ "[122;10u", .{ .composer_shortcut = .redo } },
        .{ "[95;5u", .{ .remapped_byte = 31 } },
        .{ "[27;9;97~", .{ .composer_shortcut = .select_all } },
        .{ "[27;9;99~", .{ .composer_shortcut = .copy_selection } },
        .{ "[27;9;120~", .{ .composer_shortcut = .cut_selection } },
        .{ "[27;9;122~", .{ .composer_shortcut = .undo } },
        .{ "[27;10;122~", .{ .composer_shortcut = .redo } },
        .{ "[27;5;95~", .{ .remapped_byte = 31 } },
        // Kitty Ctrl letters map to control bytes.
        .{ "[97;5u", .{ .remapped_byte = 1 } },
        .{ "[99;5u", .{ .remapped_byte = 3 } },
        .{ "[101;5u", .{ .remapped_byte = 5 } },
        .{ "[107;5u", .{ .remapped_byte = 11 } },
        .{ "[117;5u", .{ .remapped_byte = 21 } },
        .{ "[118;5u", .{ .remapped_byte = 22 } },
        .{ "[119;5u", .{ .remapped_byte = 23 } },
        // Only plain Ctrl+o toggles the full transcript.
        .{ "[111;5u", .toggle_full_transcript },
        .{ "[27;5;111~", .toggle_full_transcript },
        .{ "o", .ignore },
        .{ "[111;7u", .ignore },
        // Paste markers are canonical: leading zeros and extra parameters are ignored.
        .{ "[200~", .paste_start },
        .{ "[201~", .paste_end },
        .{ "[0200~", .ignore },
        .{ "[00200~", .ignore },
        .{ "[0201~", .ignore },
        .{ "[200;1~", .ignore },
        .{ "[201;1~", .ignore },
        // Saturated second and third parameters are ignored and leave no residue.
        .{ "[200;999999~", .ignore },
        .{ "[27;2;999999~", .ignore },
    };
    for (cases) |case| try expectEscapeAction(case[0], case[1]);
    try std.testing.expectEqual(@as(?InputEscapeAction, null), controlByteFeatureAction(19));
}

test "vertical movement scans hard newline rows and preserves preferred column" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "abcdef\nxy\nabcdef");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(moveVerticalForTest(&runtime, .up, 80, &.{}));
    try std.testing.expectEqual(@as(usize, "abcdef\nxy".len), runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, 6), runtime.vertical_navigation.preferredColumn());

    try std.testing.expect(moveVerticalForTest(&runtime, .up, 80, &.{}));
    try std.testing.expectEqual(@as(usize, "abcdef".len), runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, 6), runtime.vertical_navigation.preferredColumn());
}

test "vertical movement never targets inside a registered paste" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    const placeholder = "[Pasted text #7, 1 line]";
    const input = "x\n" ++ placeholder;
    try runtime.edit_state.input.appendSlice(alloc, input);
    try runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, "P" ** 1001),
        .line_count = 1,
        .span = .{
            .raw_start = "x\n".len,
            .raw_end = input.len,
        },
    });
    runtime.edit_state.cursor = input.len;

    try std.testing.expect(moveVerticalForTest(&runtime, .up, 80, &.{}));
    _ = moveHorizontalForTest(&runtime, .character_left);
    _ = moveHorizontalForTest(&runtime, .character_right);
    const down = scanInputCursorVertical(&runtime, .down, 80, &.{});
    try std.testing.expect(down.target != null);
    try std.testing.expectEqual(@as(usize, "x\n".len), down.target.?.raw_offset);
    try std.testing.expect(!runtime.entities.pasted_blocks.items[0].span.contains(
        down.target.?.raw_offset,
    ));

    const cursor_before_defensive_rejection = runtime.edit_state.cursor;
    try std.testing.expect(!applyVerticalTargetForTest(&runtime, .{
        .target = .{
            .raw_offset = runtime.entities.pasted_blocks.items[0].span.raw_start + 1,
            .row_index = 1,
            .content_column = 1,
        },
        .preferred_column = 1,
        .total_rows = 2,
        .cursor_row = 0,
    }));
    try std.testing.expectEqual(
        cursor_before_defensive_rejection,
        runtime.edit_state.cursor,
    );
}

test "vertical scan reports null target facts at visual edges" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "abc");
    runtime.edit_state.cursor = 0;

    const scan = scanInputCursorVertical(&runtime, .up, 80, &.{});
    try std.testing.expect(scan.target == null);
    try std.testing.expectEqual(@as(usize, 1), scan.total_rows);
    try std.testing.expectEqual(@as(usize, 0), scan.cursor_row);
    try std.testing.expect(!applyVerticalTargetForTest(&runtime, scan));
    try std.testing.expect(runtime.vertical_navigation.preferredColumn() == null);
}

test "vertical intent resets before nonvertical no-op cursor movement" {
    const alloc = std.testing.allocator;
    var top = InputRuntime{};
    defer top.deinit(alloc);
    try top.edit_state.input.appendSlice(alloc, "abc\n");
    top.edit_state.cursor = top.edit_state.input.items.len;
    try std.testing.expect(moveVerticalForTest(&top, .up, 80, &.{}));
    try std.testing.expectEqual(@as(usize, 0), top.edit_state.cursor);
    try std.testing.expect(top.vertical_navigation.preferredColumn() != null);
    _ = moveHorizontalForTest(&top, .character_left);
    try std.testing.expect(top.vertical_navigation.preferredColumn() == null);
    _ = moveHorizontalForTest(&top, .draft_start);
    try std.testing.expect(top.vertical_navigation.preferredColumn() == null);
    const down = scanInputCursorVertical(&top, .down, 80, &.{});
    try std.testing.expectEqual(@as(usize, 0), down.preferred_column);

    var end = InputRuntime{};
    defer end.deinit(alloc);
    try end.edit_state.input.appendSlice(alloc, "abc\n");
    end.edit_state.cursor = 0;
    try std.testing.expect(moveVerticalForTest(&end, .down, 80, &.{}));
    try std.testing.expectEqual(end.edit_state.input.items.len, end.edit_state.cursor);
    try std.testing.expect(end.vertical_navigation.preferredColumn() != null);
    _ = moveHorizontalForTest(&end, .character_right);
    try std.testing.expect(end.vertical_navigation.preferredColumn() == null);
    _ = moveHorizontalForTest(&end, .draft_end);
    try std.testing.expect(end.vertical_navigation.preferredColumn() == null);
    const up = scanInputCursorVertical(&end, .up, 80, &.{});
    try std.testing.expectEqual(@as(usize, 0), up.preferred_column);
}

test "line boundary cursor movement stays on the current logical line" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "FIRST\nSECOND\n\nTHIRD");

    runtime.edit_state.cursor = "FIRST\nSEC".len;
    runtime.vertical_navigation.preferred_column = 3;
    _ = moveHorizontalForTest(&runtime, .line_start);
    try std.testing.expectEqual(@as(usize, "FIRST\n".len), runtime.edit_state.cursor);
    try std.testing.expect(runtime.vertical_navigation.preferredColumn() == null);

    runtime.edit_state.cursor = "FIRST\nSEC".len;
    _ = moveHorizontalForTest(&runtime, .line_end);
    try std.testing.expectEqual(@as(usize, "FIRST\nSECOND".len), runtime.edit_state.cursor);

    runtime.edit_state.cursor = "FIRST\nSECOND\n".len;
    _ = moveHorizontalForTest(&runtime, .line_start);
    try std.testing.expectEqual(@as(usize, "FIRST\nSECOND\n".len), runtime.edit_state.cursor);
    _ = moveHorizontalForTest(&runtime, .line_end);
    try std.testing.expectEqual(@as(usize, "FIRST\nSECOND\n".len), runtime.edit_state.cursor);
}

fn expectEscapeAction(bytes: []const u8, expected: InputEscapeAction) !void {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    for (bytes[0 .. bytes.len - 1]) |byte| {
        try std.testing.expectEqual(
            @as(?InputEscapeAction, null),
            consumeInputEscapeByte(&stage, &param, &param2, byte),
        );
    }
    try std.testing.expectEqual(
        @as(?InputEscapeAction, expected),
        consumeInputEscapeByte(&stage, &param, &param2, bytes[bytes.len - 1]),
    );
    try std.testing.expectEqual(@as(u8, 0), stage);
    try std.testing.expectEqual(@as(u16, 0), param);
    try std.testing.expectEqual(@as(u16, 0), param2);
}

fn expectMouseEscapeAction(bytes: []const u8, expected: InputEscapeAction) !void {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    var mouse = MouseInput{};
    for (bytes[0 .. bytes.len - 1]) |byte| {
        try std.testing.expectEqual(
            @as(?InputEscapeAction, null),
            consumeInputEscapeByteWithMouse(&stage, &param, &param2, &mouse, byte),
        );
    }
    try std.testing.expectEqual(
        @as(?InputEscapeAction, expected),
        consumeInputEscapeByteWithMouse(&stage, &param, &param2, &mouse, bytes[bytes.len - 1]),
    );
    try std.testing.expectEqual(@as(u8, 0), stage);
}

fn moveEscape(kind: input_action.MoveKind, extend_selection: bool) InputEscapeAction {
    return .{ .composer_shortcut = .{ .move = .{
        .kind = kind,
        .extend_selection = extend_selection,
    } } };
}

test "input escape parser decodes SGR wheel pointer and legacy X10 mouse reports" {
    const cases = [_]struct { bytes: []const u8, expected: InputEscapeAction }{
        .{
            .bytes = "[<64;12;7M",
            .expected = .{ .mouse_wheel = .{ .direction = .up, .column = 12, .row = 7 } },
        },
        .{
            .bytes = "[<65;12;7M",
            .expected = .{ .mouse_wheel = .{ .direction = .down, .column = 12, .row = 7 } },
        },
        .{
            .bytes = "[<0;12;7M",
            .expected = .{ .mouse_pointer = .{ .kind = .press, .column = 12, .row = 7 } },
        },
        .{
            .bytes = "[<32;15;8M",
            .expected = .{ .mouse_pointer = .{ .kind = .drag, .column = 15, .row = 8 } },
        },
        .{
            .bytes = "[<0;15;8m",
            .expected = .{ .mouse_pointer = .{ .kind = .release, .column = 15, .row = 8 } },
        },
        .{
            .bytes = "[M\x60\x2a\x25",
            .expected = .{ .mouse_wheel = .{ .direction = .up, .column = 10, .row = 5 } },
        },
        .{
            .bytes = "[M\x61\x2a\x25",
            .expected = .{ .mouse_wheel = .{ .direction = .down, .column = 10, .row = 5 } },
        },
        .{ .bytes = "[M\x20\x2a\x25", .expected = .ignore },
        .{ .bytes = "[M\x1b\x2a\x25", .expected = .ignore },
    };
    for (cases) |case| try expectMouseEscapeAction(case.bytes, case.expected);
}

const MouseEscapeState = struct {
    stage: u8 = 1,
    param: u16 = 0,
    param2: u16 = 0,
    mouse: MouseInput = .{},

    fn feedPending(self: *MouseEscapeState, bytes: []const u8) !void {
        for (bytes) |byte| {
            try std.testing.expectEqual(
                @as(?InputEscapeAction, null),
                consumeInputEscapeByteWithMouse(&self.stage, &self.param, &self.param2, &self.mouse, byte),
            );
        }
    }

    fn beginDiscard(self: *MouseEscapeState) bool {
        return beginMouseReportDiscard(&self.stage, &self.param, &self.param2, &self.mouse);
    }

    fn discard(self: *MouseEscapeState, byte: u8) MouseReportDiscardResult {
        return consumeMouseReportDiscardByte(&self.stage, &self.param, &self.param2, &self.mouse, byte);
    }
};

test "input escape parser discards expired mouse report tails within bounds and restarts on Escape" {
    // An SGR report cut off mid-parameter discards its tail through the terminator.
    var cut = MouseEscapeState{};
    try cut.feedPending("[<64;79");
    try std.testing.expect(cut.beginDiscard());
    try std.testing.expect(isMouseReportDiscardStage(cut.stage));
    for (";12") |byte| {
        try std.testing.expectEqual(MouseReportDiscardResult.pending, cut.discard(byte));
    }
    try std.testing.expectEqual(MouseReportDiscardResult.report_end, cut.discard('M'));
    try std.testing.expectEqual(@as(u8, 0), cut.stage);

    // An SGR tail without a terminator is bounded.
    var unterminated = MouseEscapeState{};
    try unterminated.feedPending("[<");
    try std.testing.expect(unterminated.beginDiscard());
    const max_sgr_mouse_report_tail_bytes: usize = 18;
    for (0..max_sgr_mouse_report_tail_bytes) |index| {
        const expected: MouseReportDiscardResult = if (index + 1 == max_sgr_mouse_report_tail_bytes)
            .bound
        else
            .pending;
        try std.testing.expectEqual(expected, unterminated.discard('x'));
    }
    try std.testing.expectEqual(@as(u8, 0), unterminated.stage);

    // A legacy X10 report discards exactly its remaining payload bytes.
    var x10 = MouseEscapeState{};
    try x10.feedPending("[M");
    try std.testing.expect(x10.beginDiscard());
    for ("\x60\x2a") |byte| {
        try std.testing.expectEqual(MouseReportDiscardResult.pending, x10.discard(byte));
    }
    try std.testing.expectEqual(MouseReportDiscardResult.bound, x10.discard('\x25'));
    try std.testing.expectEqual(@as(u8, 0), x10.stage);

    // Escape while discarding restarts a fresh sequence.
    var restart = MouseEscapeState{};
    try restart.feedPending("[<64");
    try std.testing.expect(restart.beginDiscard());
    try std.testing.expectEqual(MouseReportDiscardResult.restart, restart.discard(0x1b));
    try std.testing.expectEqual(@as(u8, 1), restart.stage);
    try std.testing.expectEqual(@as(u16, 0), restart.param);
    try std.testing.expectEqual(@as(u16, 0), restart.param2);
}

test "input escape parser keeps private and unknown CSI pending until the final byte" {
    const cases = [_]struct { prefix: []const u8, final: u8 }{
        .{ .prefix = "[?12", .final = 'h' },
        .{ .prefix = "[>0", .final = 'q' },
    };
    for (cases) |case| {
        var stage: u8 = 1;
        var param: u16 = 0;
        var param2: u16 = 0;
        for (case.prefix) |byte| {
            try std.testing.expectEqual(
                @as(?InputEscapeAction, null),
                consumeInputEscapeByte(&stage, &param, &param2, byte),
            );
        }
        try std.testing.expect(isControlSequenceDiscardStage(stage));
        try std.testing.expectEqual(
            @as(?InputEscapeAction, .ignore),
            consumeInputEscapeByte(&stage, &param, &param2, case.final),
        );
        try std.testing.expectEqual(@as(u8, 0), stage);
    }
}

test "input escape parser ignores long leading-zero paste marker without overflowing digit count" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;

    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    var i: usize = 0;
    while (i < @as(usize, std.math.maxInt(u16)) + 4) : (i += 1) {
        try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    }
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .ignore), consumeInputEscapeByte(&stage, &param, &param2, '~'));
    try std.testing.expectEqual(@as(u8, 0), stage);
    try std.testing.expectEqual(@as(u16, 0), param);
    try std.testing.expectEqual(@as(u16, 0), param2);
}

test "input escape parser rearms on fresh escape after incomplete sequence" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;

    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, 0x1b));
    try std.testing.expectEqual(@as(u8, 1), stage);
    try std.testing.expectEqual(@as(u16, 0), param);
    try std.testing.expectEqual(@as(u16, 0), param2);

    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .paste_start), consumeInputEscapeByte(&stage, &param, &param2, '~'));
}

test "slash completion dismissal survives edits until the slash trigger is removed" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "/mo");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    runtime.picker.slash_completion_index = 2;
    runtime.picker.slash_completion_window_start = 1;
    runtime.picker.dismissInlinePicker(.slash);

    _ = moveHorizontalForTest(&runtime, .character_left);
    try std.testing.expect(runtime.picker.isInlinePickerDismissed(.slash));

    try runtime.insertionState().insertByte(alloc, 'd', .clear);
    try std.testing.expect(runtime.picker.isInlinePickerDismissed(.slash));
    try std.testing.expectEqual(@as(usize, 0), runtime.picker.slash_completion_index);
    try std.testing.expectEqual(@as(usize, 0), runtime.picker.slash_completion_window_start);

    runtime.inputResetState().clearCurrent(alloc);
    try std.testing.expect(!runtime.picker.isInlinePickerDismissed(.slash));
}

test "inline picker dismissal follows the active trigger kind" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.textReplacementState().replace(alloc, "/model gpt");
    runtime.picker.dismissInlinePicker(.model);
    try std.testing.expect(runtime.picker.activeModelPickerQuery(&runtime.edit_state) == null);

    try runtime.insertionState().insertByte(alloc, '-', .clear);
    try std.testing.expect(runtime.picker.isInlinePickerDismissed(.model));
    try std.testing.expect(runtime.picker.activeModelPickerQuery(&runtime.edit_state) == null);

    try runtime.textReplacementState().replace(alloc, "@src");
    runtime.picker.dismissInlinePicker(.file);
    try std.testing.expect(runtime.picker.activeFilePickerQuery(&runtime.edit_state) == null);

    try runtime.insertionState().insertByte(alloc, '/', .clear);
    try std.testing.expect(runtime.picker.isInlinePickerDismissed(.file));
    try std.testing.expect(runtime.picker.activeFilePickerQuery(&runtime.edit_state) == null);

    runtime.inputResetState().clearCurrent(alloc);
    try runtime.insertionState().insertSlice(alloc, "/", .preserve);
    try std.testing.expect(runtime.picker.inline_picker_suppression == null);
}

test "registered paste skill and image spans are atomic editor boundaries" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        const placeholder = "[Pasted text #7, 1 line]";
        try runtime.edit_state.input.appendSlice(alloc, "A" ++ placeholder ++ "B");
        try runtime.entities.pasted_blocks.append(alloc, .{
            .id = 7,
            .text = try alloc.dupe(u8, "pasted"),
            .line_count = 1,
            .span = .{ .raw_start = 1, .raw_end = 1 + placeholder.len },
        });

        runtime.edit_state.cursor = 1 + placeholder.len;
        _ = moveHorizontalForTest(&runtime, .character_left);
        try std.testing.expectEqual(@as(usize, 1), runtime.edit_state.cursor);
        _ = moveHorizontalForTest(&runtime, .character_right);
        try std.testing.expectEqual(@as(usize, 1 + placeholder.len), runtime.edit_state.cursor);

        runtime.edit_state.cursor = 1 + placeholder.len - 1;
        try std.testing.expect(try runtime.deletionState(null).delete(
            alloc,
            .character_left,
            .clear,
        ));
        try std.testing.expectEqualStrings("AB", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "review hello");
        try runtime.skillBindingState().bindSkillToken(alloc, 0, "review".len, "review", "/tmp/review/SKILL.md", null);

        runtime.edit_state.cursor = 0;
        _ = moveHorizontalForTest(&runtime, .word_right);
        try std.testing.expectEqual(@as(usize, "$review".len), runtime.edit_state.cursor);
        _ = moveHorizontalForTest(&runtime, .word_left);
        try std.testing.expectEqual(@as(usize, 0), runtime.edit_state.cursor);
        try std.testing.expect(try runtime.deletionState(null).delete(
            alloc,
            .character_right,
            .clear,
        ));
        try std.testing.expectEqualStrings(" hello", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.skill_tokens.items.len);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        var images: ImageBlocks = .empty;
        defer deinitImageBlocksForTest(&images, alloc);
        try runtime.edit_state.input.appendSlice(alloc, "HEAD [Image #1] TAIL");
        try appendImageBlockForTest(&runtime, &images, alloc, 1);

        runtime.edit_state.cursor = 0;
        try std.testing.expect(try runtime.deletionState(&images).delete(
            alloc,
            .word_right,
            .clear,
        ));
        try std.testing.expectEqualStrings("[Image #1] TAIL", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), images.items.len);
        try std.testing.expect(try runtime.deletionState(&images).delete(
            alloc,
            .word_right,
            .clear,
        ));
        try std.testing.expectEqualStrings(" TAIL", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), images.items.len);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        var images: ImageBlocks = .empty;
        defer deinitImageBlocksForTest(&images, alloc);
        try runtime.edit_state.input.appendSlice(alloc, "[Image #1] ");
        try appendImageBlockForTest(&runtime, &images, alloc, 1);
        runtime.edit_state.cursor = runtime.edit_state.input.items.len;

        try std.testing.expect(try runtime.deletionState(&images).delete(
            alloc,
            .word_left,
            .clear,
        ));
        try std.testing.expectEqual(@as(usize, 0), runtime.edit_state.input.items.len);
        try std.testing.expectEqual(@as(usize, 0), images.items.len);
    }
}

test "forward character and word delete remove a skill token with its owned separator" {
    const alloc = std.testing.allocator;
    inline for (.{ .character_right, .word_right }) |kind| {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "review");
        try runtime.skillBindingState().bindSkillToken(
            alloc,
            0,
            "review".len,
            "review",
            "/tmp/review/SKILL.md",
            null,
        );
        try runtime.insertionState().insertSlice(alloc, "hello", .preserve);

        try std.testing.expectEqualStrings("$review hello", runtime.edit_state.input.items);
        try std.testing.expect(runtime.entities.skill_tokens.items[0].owns_trailing_separator);
        runtime.edit_state.cursor = 0;
        try std.testing.expect(try runtime.deletionState(null).delete(alloc, kind, .clear));
        try std.testing.expectEqualStrings("hello", runtime.edit_state.input.items);
    }
}

test "typing a separator claims the skill token gap as user input" {
    const alloc = std.testing.allocator;
    const Variant = enum { byte, slice, after_removed_gap };
    for (std.enums.values(Variant)) |variant| {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "review");
        try runtime.skillBindingState().bindSkillToken(
            alloc,
            0,
            "review".len,
            "review",
            "/tmp/review/SKILL.md",
            null,
        );

        switch (variant) {
            .byte => try std.testing.expectEqual(
                InsertResult.inserted,
                try runtime.insertionState().insertByteBounded(alloc, ' ', 4096, .clear),
            ),
            .slice => try std.testing.expectEqual(
                InsertResult.inserted,
                try runtime.insertionState().insertSliceBounded(alloc, " ", 4096, .preserve),
            ),
            .after_removed_gap => {
                try std.testing.expect(try runtime.deletionState(null).delete(
                    alloc,
                    .character_left,
                    .clear,
                ));
                try runtime.insertionState().insertByte(alloc, ' ', .clear);
            },
        }
        try std.testing.expectEqualStrings("$review ", runtime.edit_state.input.items);
        try std.testing.expect(!runtime.entities.skill_tokens.items[0].owns_trailing_separator);
        runtime.edit_state.cursor = 0;
        try std.testing.expect(try runtime.deletionState(null).delete(
            alloc,
            .character_right,
            .clear,
        ));
        try std.testing.expectEqualStrings(" ", runtime.edit_state.input.items);
    }
}

test "typing a separator claims the file completion gap without duplication" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "@AGENTS.md ");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    runtime.entities.markFileCompletionSeparator(
        runtime.edit_state.input.items.len - 1,
    );

    try std.testing.expectEqual(
        InsertResult.inserted,
        try runtime.insertionState().insertByteBounded(
            alloc,
            ' ',
            runtime.edit_state.input.items.len,
            .clear,
        ),
    );
    try std.testing.expectEqualStrings("@AGENTS.md ", runtime.edit_state.input.items);
    try runtime.insertionState().insertByte(alloc, '@', .clear);
    try std.testing.expectEqualStrings("@AGENTS.md @", runtime.edit_state.input.items);
}

test "unrelated file input clears the pending separator claim" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "@AGENTS.md ");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    runtime.entities.markFileCompletionSeparator(
        runtime.edit_state.input.items.len - 1,
    );

    try runtime.insertionState().insertByte(alloc, 'x', .clear);
    try std.testing.expect(try runtime.deletionState(null).delete(
        alloc,
        .character_left,
        .clear,
    ));
    try runtime.insertionState().insertByte(alloc, ' ', .clear);
    try std.testing.expectEqualStrings("@AGENTS.md  ", runtime.edit_state.input.items);
}

test "word deletion consumes whole words in either direction until the draft is empty" {
    const alloc = std.testing.allocator;
    const cases = .{
        .{ .kind = .word_left, .cursor_at_end = true, .steps = .{ "hello world ", "hello ", "" } },
        .{ .kind = .word_right, .cursor_at_end = false, .steps = .{ "world foo", "foo", "" } },
    };
    inline for (cases) |case| {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "hello world foo");
        runtime.edit_state.cursor = if (case.cursor_at_end) runtime.edit_state.input.items.len else 0;

        inline for (case.steps) |remaining| {
            try std.testing.expect(try runtime.deletionState(null).delete(alloc, case.kind, .clear));
            try std.testing.expectEqualStrings(remaining, runtime.edit_state.input.items);
            const expected_cursor: usize = if (case.cursor_at_end) remaining.len else 0;
            try std.testing.expectEqual(expected_cursor, runtime.edit_state.cursor);
        }
        try std.testing.expect(!try runtime.deletionState(null).delete(alloc, case.kind, .clear));
    }
}

test "deleteWhitespaceDelimitedWordLeft kills a token and preserves history draft" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try primeComposerHistoryDraftForTest(&runtime, alloc, "draft");
    try runtime.textReplacementState().replace(alloc, "foo-bar  ");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    runtime.vertical_navigation.preferred_column = 7;

    try std.testing.expect(try runtime.killRingState(null).delete(
        alloc,
        .whitespace_word_left,
    ));
    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("foo-bar  ", runtime.kill_ring.text.items);
    try std.testing.expectEqual(@as(?usize, 0), runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("draft", runtime.composer_history.draftText().?);
    try std.testing.expectEqual(@as(?usize, null), runtime.vertical_navigation.preferredColumn());
    try std.testing.expectEqual(
        kill_ring.YankResult{ .inserted = 0 },
        try runtime.killRingState(null).yank(alloc, 1, 4096),
    );
    try std.testing.expectEqualStrings("foo-bar  ", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, 0), runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("draft", runtime.composer_history.draftText().?);
}

fn appendPastedBlockForTest(runtime: *InputRuntime, alloc: Allocator, id: usize, text: []const u8) !void {
    const line_count = paste_blocks.countLines(text);
    var placeholder_buf: [128]u8 = undefined;
    const placeholder = try paste_blocks.formatPlaceholder(&placeholder_buf, id, line_count);
    const raw_start = std.mem.find(u8, runtime.edit_state.input.items, placeholder);
    const span = if (raw_start) |start|
        entity_spans.Span{ .raw_start = start, .raw_end = start + placeholder.len }
    else
        entity_spans.Span{ .raw_start = 0, .raw_end = 0 };
    try runtime.entities.pasted_blocks.ensureUnusedCapacity(alloc, 1);
    runtime.entities.registerPastedBlockAssumeCapacity(.{
        .id = id,
        .text = try mem_utils.dupe(alloc, text),
        .line_count = line_count,
        .span = span,
    });
}

fn appendImageBlockForTest(runtime: *InputRuntime, blocks: *ImageBlocks, alloc: Allocator, id: usize) !void {
    try blocks.append(alloc, .{
        .id = id,
        .path = try std.fmt.allocPrint(alloc, "/tmp/{d}.png", .{id}),
        .media_type = try mem_utils.dupe(alloc, "image/png"),
    });
    var placeholder_buf: [64]u8 = undefined;
    const placeholder = try std.fmt.bufPrint(&placeholder_buf, "[Image #{d}]", .{id});
    if (std.mem.find(u8, runtime.edit_state.input.items, placeholder)) |raw_start| {
        try runtime.entities.image_tokens.ensureUnusedCapacity(alloc, 1);
        runtime.entities.registerImageTokenAssumeCapacity(.{
            .id = id,
            .span = .{ .raw_start = raw_start, .raw_end = raw_start + placeholder.len },
        });
    }
}

fn appendCapturedImageBlockForTest(
    runtime: *InputRuntime,
    blocks: *ImageBlocks,
    alloc: Allocator,
    source_path: []const u8,
    snapshot_dir: []const u8,
    id: usize,
) !void {
    var attachment = try image_attachments.loadImageAttachment(alloc, source_path);
    var attachment_owned = true;
    errdefer if (attachment_owned) {
        image_attachments.discardImageAttachment(alloc, attachment);
    };
    attachment.id = id;
    try image_attachments.captureImageSnapshot(alloc, &attachment, snapshot_dir);
    try blocks.append(alloc, attachment);
    attachment_owned = false;

    var placeholder_buf: [64]u8 = undefined;
    const placeholder = try std.fmt.bufPrint(&placeholder_buf, "[Image #{d}]", .{id});
    if (std.mem.find(u8, runtime.edit_state.input.items, placeholder)) |raw_start| {
        try runtime.entities.image_tokens.ensureUnusedCapacity(alloc, 1);
        runtime.entities.registerImageTokenAssumeCapacity(.{
            .id = id,
            .span = .{ .raw_start = raw_start, .raw_end = raw_start + placeholder.len },
        });
    }
}

fn deinitImageBlocksForTest(blocks: *ImageBlocks, alloc: Allocator) void {
    for (blocks.items) |image| {
        image_attachments.discardImageAttachment(alloc, image);
    }
    blocks.deinit(alloc);
}

test "line kill and repeated yank preserve images and exact skill provenance" {
    const alloc = std.testing.allocator;
    const original_bytes = "\x89PNG\r\n\x1a\noriginal";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var source = try tmp.dir.createFile(std.testing.io, "source.png", .{});
        defer source.close(std.testing.io);
        try source.writeStreamingAll(std.testing.io, original_bytes);
    }
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source.png");
    defer alloc.free(source_path);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const skill_path = try std.fs.path.join(alloc, &.{ root, "review", "SKILL.md" });
    defer alloc.free(skill_path);
    const snapshot_dir = try std.fs.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    const input = "pre[Image #8] $review post";
    try runtime.edit_state.input.appendSlice(alloc, input);
    try appendCapturedImageBlockForTest(
        &runtime,
        &images,
        alloc,
        source_path,
        snapshot_dir,
        8,
    );
    const ring_snapshot_path = try alloc.dupe(u8, images.items[0].snapshot_path.?);
    defer alloc.free(ring_snapshot_path);
    try tmp.dir.deleteFile(std.testing.io, "source.png");
    const skill_start = "pre[Image #8] ".len;
    try runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = skill_start,
        .raw_end = skill_start + "$review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, skill_path),
    });
    runtime.edit_state.cursor = input.len;

    try std.testing.expect(try runtime.killRingState(&images).delete(
        alloc,
        .line_start,
    ));
    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
    try std.testing.expectEqualStrings(input, runtime.kill_ring.text.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.kill_ring.images.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.kill_ring.skill_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 0), images.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.entities.skill_tokens.items.len);

    try std.testing.expectEqual(
        kill_ring.YankResult{ .inserted = 1 },
        try runtime.killRingState(&images).yank(alloc, 100, 4096),
    );
    try std.testing.expectEqualStrings(
        "pre[Image #100] $review post",
        runtime.edit_state.input.items,
    );
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
    try std.testing.expectEqual(@as(usize, 100), images.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings(
        skill_path,
        runtime.entities.skill_tokens.items[0].path,
    );
    try std.testing.expect(runtime.entities.isValidSkillToken(
        runtime.edit_state.input.items,
        runtime.entities.skill_tokens.items[0],
    ));

    try std.testing.expectEqual(
        kill_ring.YankResult{ .inserted = 1 },
        try runtime.killRingState(&images).yank(alloc, 101, 4096),
    );
    try std.testing.expectEqualStrings(
        "pre[Image #100] $review postpre[Image #101] $review post",
        runtime.edit_state.input.items,
    );
    try std.testing.expectEqual(@as(usize, 2), images.items.len);
    try std.testing.expectEqual(@as(usize, 100), images.items[0].id);
    try std.testing.expectEqual(@as(usize, 101), images.items[1].id);
    try std.testing.expectEqual(@as(usize, 2), runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 2), runtime.entities.skill_tokens.items.len);
    try std.testing.expect(!std.mem.eql(
        u8,
        images.items[0].snapshot_path.?,
        images.items[1].snapshot_path.?,
    ));
    for (images.items) |image| {
        var verified = try image_attachments.loadVerifiedSnapshot(alloc, image, .{});
        defer verified.deinit(alloc);
        try std.testing.expectEqualSlices(u8, original_bytes, verified.bytes);
    }
    for (runtime.entities.skill_tokens.items) |token| {
        try std.testing.expect(runtime.entities.isValidSkillToken(
            runtime.edit_state.input.items,
            token,
        ));
        try std.testing.expectEqualStrings(
            skill_path,
            token.path,
        );
    }

    runtime.kill_ring.deinit(alloc);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(std.testing.io, ring_snapshot_path, .{}),
    );
    for (images.items) |image| {
        var verified = try image_attachments.loadVerifiedSnapshot(alloc, image, .{});
        defer verified.deinit(alloc);
        try std.testing.expectEqualSlices(u8, original_bytes, verified.bytes);
    }
}

const StructuredKillYankSnapshotFixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    digest_hex: [2 * std.crypto.hash.sha2.Sha256.digest_length]u8,
    snapshot_name_buf: [96]u8 = undefined,
    snapshot_name_len: usize = 0,
    snapshot_relative_buf: [128]u8 = undefined,
    snapshot_relative_len: usize = 0,

    const image_bytes = "\x89PNG\r\n\x1a\noriginal";

    /// Creates one snapshot directory shared by every allocation-failure run;
    /// each run rewrites the snapshot because kill/yank cleanup deletes it.
    fn init(self: *StructuredKillYankSnapshotFixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDir(std.testing.io, "snapshots", .default_dir);
        var digest_bytes: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(image_bytes, &digest_bytes, .{});
        self.digest_hex = std.fmt.bytesToHex(digest_bytes, .lower);
        self.snapshot_name_len = (try std.fmt.bufPrint(
            &self.snapshot_name_buf,
            "image-8-{s}.bin",
            .{self.digest_hex[0..16]},
        )).len;
        self.snapshot_relative_len = (try std.fmt.bufPrint(
            &self.snapshot_relative_buf,
            "snapshots/{s}",
            .{self.snapshotName()},
        )).len;
        self.root = try io_mod.dirRealpathAlloc(std.testing.allocator, self.tmp.dir, ".");
    }

    fn deinit(self: *StructuredKillYankSnapshotFixture) void {
        mem_utils.free(std.testing.allocator, self.root);
        self.tmp.cleanup();
    }

    fn snapshotName(self: *const StructuredKillYankSnapshotFixture) []const u8 {
        return self.snapshot_name_buf[0..self.snapshot_name_len];
    }

    fn writeSnapshot(self: *const StructuredKillYankSnapshotFixture) !void {
        var snapshot_file = try self.tmp.dir.createFile(
            std.testing.io,
            self.snapshot_relative_buf[0..self.snapshot_relative_len],
            .{},
        );
        defer snapshot_file.close(std.testing.io);
        try snapshot_file.writeStreamingAll(std.testing.io, image_bytes);
    }
};

fn checkStructuredKillYankAllocationFailure(
    failing: *std.testing.FailingAllocator,
    fixture: *const StructuredKillYankSnapshotFixture,
) !void {
    const alloc = failing.allocator();
    try fixture.writeSnapshot();
    const root = fixture.root;
    const snapshot_name = fixture.snapshotName();
    const digest_hex = fixture.digest_hex;

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    const input = "[Image #8] $review";
    try runtime.edit_state.input.appendSlice(alloc, input);

    const image_path = try mem_utils.dupe(alloc, "/tmp/8.png");
    var image_path_owned = true;
    errdefer if (image_path_owned) mem_utils.free(alloc, image_path);
    const media_type = try mem_utils.dupe(alloc, "image/png");
    var media_type_owned = true;
    errdefer if (media_type_owned) mem_utils.free(alloc, media_type);
    const snapshot_path = try std.fs.path.join(
        alloc,
        &.{ root, "snapshots", snapshot_name },
    );
    var snapshot_path_owned = true;
    errdefer if (snapshot_path_owned) mem_utils.free(alloc, snapshot_path);
    const snapshot_sha256 = try mem_utils.dupe(alloc, &digest_hex);
    var snapshot_sha256_owned = true;
    errdefer if (snapshot_sha256_owned) mem_utils.free(alloc, snapshot_sha256);
    const attachment = types.ImageAttachment{
        .id = 8,
        .path = image_path,
        .media_type = media_type,
        .snapshot_path = snapshot_path,
        .snapshot_sha256 = snapshot_sha256,
    };
    var attachment_owned = true;
    errdefer if (attachment_owned) {
        image_attachments.discardImageAttachment(alloc, attachment);
    };
    image_path_owned = false;
    media_type_owned = false;
    snapshot_path_owned = false;
    snapshot_sha256_owned = false;
    try images.append(alloc, attachment);
    attachment_owned = false;
    try runtime.entities.image_tokens.append(alloc, .{
        .id = 8,
        .span = .{ .raw_start = 0, .raw_end = "[Image #8]".len },
    });

    const skill_name = try mem_utils.dupe(alloc, "review");
    var skill_name_owned = true;
    errdefer if (skill_name_owned) mem_utils.free(alloc, skill_name);
    const skill_path = try mem_utils.dupe(alloc, "/tmp/review/SKILL.md");
    var skill_path_owned = true;
    errdefer if (skill_path_owned) mem_utils.free(alloc, skill_path);
    try runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = "[Image #8] ".len,
        .raw_end = input.len,
        .name = skill_name,
        .path = skill_path,
    });
    skill_name_owned = false;
    skill_path_owned = false;
    try runtime.kill_ring.text.appendSlice(alloc, "previous kill");
    runtime.edit_state.cursor = input.len;

    const killed = runtime.killRingState(&images).delete(alloc, .line_start) catch |err| {
        try std.testing.expectEqualStrings(input, runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), images.items.len);
        try std.Io.Dir.accessAbsolute(
            std.testing.io,
            images.items[0].snapshot_path.?,
            .{},
        );
        try std.testing.expectEqual(@as(usize, 1), runtime.entities.skill_tokens.items.len);
        try std.testing.expectEqualStrings(
            "previous kill",
            runtime.kill_ring.text.items,
        );
        return err;
    };
    try std.testing.expect(killed);
    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), images.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.entities.skill_tokens.items.len);

    _ = runtime.killRingState(&images).yank(alloc, 100, 4096) catch |err| {
        try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), images.items.len);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.image_tokens.items.len);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.skill_tokens.items.len);
        try std.testing.expectEqualStrings(input, runtime.kill_ring.text.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.kill_ring.images.items.len);
        try std.Io.Dir.accessAbsolute(
            std.testing.io,
            runtime.kill_ring.images.items[0].snapshot_path.?,
            .{},
        );
        try std.testing.expectEqual(@as(usize, 1), runtime.kill_ring.skill_tokens.items.len);
        return err;
    };
    try std.testing.expectEqualStrings("[Image #100] $review", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.skill_tokens.items.len);
}

test "structured kill and yank stay atomic across allocation failures" {
    // Atomicity is about allocation rollback, not crash durability.
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var fixture: StructuredKillYankSnapshotFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var probe = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    try checkStructuredKillYankAllocationFailure(&probe, &fixture);
    const allocation_count = probe.alloc_index;
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..allocation_count) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = fail_index },
        );
        checkStructuredKillYankAllocationFailure(&failing, &fixture) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        };
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "line kills remove only the cursor's side of its logical line and keep newlines and utf8 intact" {
    const alloc = std.testing.allocator;
    const cases = .{
        .{ .input = "alpha\nleftMIDright\ngamma", .cursor = "alpha\nleftMID".len, .kind = .line_start, .remaining = "alpha\nright\ngamma", .after = "alpha\n".len, .killed = "leftMID" },
        .{ .input = "alpha\nleftMIDright\ngamma", .cursor = "alpha\nleftMID".len, .kind = .line_end, .remaining = "alpha\nleftMID\ngamma", .after = "alpha\nleftMID".len, .killed = "right" },
        // At the end of a non-final line the newline itself is killed and the next line joins.
        .{ .input = "alpha\nbeta\ngamma", .cursor = "alpha\nbeta".len, .kind = .line_end, .remaining = "alpha\nbetagamma", .after = "alpha\nbeta".len, .killed = "\n" },
        // A fully killed line keeps the newlines around it.
        .{ .input = "alpha\nbeta\ngamma", .cursor = "alpha\nbeta".len, .kind = .line_start, .remaining = "alpha\n\ngamma", .after = "alpha\n".len, .killed = "beta" },
        .{ .input = "alpha\nbeta\ngamma", .cursor = "alpha\n".len, .kind = .line_end, .remaining = "alpha\n\ngamma", .after = "alpha\n".len, .killed = "beta" },
        .{ .input = "écho\nnaïve😀\n尾", .cursor = "écho\nnaïve".len, .kind = .line_start, .remaining = "écho\n😀\n尾", .after = "écho\n".len, .killed = "naïve" },
    };
    inline for (cases) |case| {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, case.input);
        runtime.edit_state.cursor = case.cursor;

        try std.testing.expect(try runtime.killRingState(null).delete(alloc, case.kind));
        try std.testing.expectEqualStrings(case.remaining, runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, case.after), runtime.edit_state.cursor);
        try std.testing.expectEqualStrings(case.killed, runtime.kill_ring.text.items);
    }
}

test "line deletion no-ops preserve the kill ring and an oversized cursor clamps" {
    const alloc = std.testing.allocator;
    const cases = .{
        .{ .input = "", .cursor = 0, .kind = .line_start },
        .{ .input = "", .cursor = 0, .kind = .line_end },
        .{ .input = "alpha\n", .cursor = "alpha\n".len, .kind = .line_start },
        .{ .input = "alpha\n", .cursor = "alpha\n".len, .kind = .line_end },
        .{ .input = "alpha\nbeta", .cursor = "alpha\n".len, .kind = .line_start },
        .{ .input = "alpha\nbeta", .cursor = "alpha\nbeta".len, .kind = .line_end },
    };
    inline for (cases) |case| {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, case.input);
        try runtime.kill_ring.text.appendSlice(alloc, "existing kill");
        runtime.edit_state.cursor = case.cursor;
        try std.testing.expect(!try runtime.killRingState(null).delete(alloc, case.kind));
        try std.testing.expectEqualStrings(case.input, runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("existing kill", runtime.kill_ring.text.items);
    }

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "alpha");
    runtime.edit_state.cursor = 99;
    try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), runtime.edit_state.cursor);
}

test "registered placeholders expand line deletion atomically and drop matching metadata" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "alpha\npre[Pasted text #7, 1 line]post\ngamma");
        try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
        runtime.edit_state.cursor = "alpha\npre[Pasted text #7".len;

        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings("alpha\npost\ngamma", runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("prepasted", runtime.kill_ring.text.items);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);
        try std.testing.expectEqual(
            kill_ring.YankResult{ .inserted = 0 },
            try runtime.killRingState(null).yank(alloc, 1, 4096),
        );
        try std.testing.expectEqualStrings("alpha\nprepastedpost\ngamma", runtime.edit_state.input.items);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        var images: ImageBlocks = .empty;
        defer deinitImageBlocksForTest(&images, alloc);
        try runtime.edit_state.input.appendSlice(alloc, "alpha\npre[Image #8]post\ngamma");
        try appendImageBlockForTest(&runtime, &images, alloc, 8);
        runtime.edit_state.cursor = "alpha\npre[Image".len;

        try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_end));
        try std.testing.expectEqualStrings("alpha\npre\ngamma", runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("[Image #8]post", runtime.kill_ring.text.items);
        try std.testing.expectEqual(@as(usize, 0), images.items.len);
    }
}

test "same-id surviving placeholder preserves backing metadata" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);

        try runtime.edit_state.input.appendSlice(alloc, "[Pasted text #7, 1 line]\n[Pasted text #7, 1 line]");
        try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
        runtime.entities.pasted_blocks.items[0].span = .{
            .raw_start = "[Pasted text #7, 1 line]\n".len,
            .raw_end = "[Pasted text #7, 1 line]\n[Pasted text #7, 1 line]".len,
        };
        runtime.edit_state.cursor = "[Pasted text #7, 1 line]".len;

        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings("\n[Pasted text #7, 1 line]", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        var images: ImageBlocks = .empty;
        defer deinitImageBlocksForTest(&images, alloc);

        try runtime.edit_state.input.appendSlice(alloc, "[Image #7]\n[Image #7]");
        try appendImageBlockForTest(&runtime, &images, alloc, 7);
        runtime.entities.image_tokens.items[0].span = .{
            .raw_start = "[Image #7]\n".len,
            .raw_end = "[Image #7]\n[Image #7]".len,
        };
        runtime.edit_state.cursor = "[Image #7]".len;

        try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_start));
        try std.testing.expectEqualStrings("\n[Image #7]", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), images.items.len);
    }
}

test "unregistered and truncated placeholder lookalikes remain ordinary text" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "pre[Pasted text #99, 1 line]post");
        runtime.edit_state.cursor = "pre[Pasted text #99".len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings(", 1 line]post", runtime.edit_state.input.items);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "pre[Pasted text #7, 2 lin");
        try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
        runtime.edit_state.cursor = runtime.edit_state.input.items.len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        var images: ImageBlocks = .empty;
        defer deinitImageBlocksForTest(&images, alloc);

        try runtime.edit_state.input.appendSlice(alloc, "pre[Image #99]post\npre[Image #7\npre[Image #999999999999999999999999999999999999999999]post");
        try appendImageBlockForTest(&runtime, &images, alloc, 7);
        runtime.edit_state.cursor = "pre[Image #99".len;
        try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_start));
        try std.testing.expectEqualStrings("]post\npre[Image #7\npre[Image #999999999999999999999999999999999999999999]post", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), images.items.len);

        runtime.edit_state.cursor = "]post\npre[Image #7".len;
        try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_start));
        try std.testing.expectEqual(@as(usize, 1), images.items.len);
    }
}

test "placeholder boundary touching does not expand the deletion range" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        const token = "[Pasted text #7, 1 line]";
        try runtime.edit_state.input.appendSlice(alloc, "pre" ++ token ++ "post");
        try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
        runtime.edit_state.cursor = "pre".len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings(token ++ "post", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        const token = "[Pasted text #7, 1 line]";
        try runtime.edit_state.input.appendSlice(alloc, "pre" ++ token ++ "post");
        try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
        runtime.edit_state.cursor = ("pre" ++ token).len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_end));
        try std.testing.expectEqualStrings("pre" ++ token, runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    }
}

test "registered pasted placeholder crossing a newline makes line deletion a no-op" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.edit_state.input.appendSlice(alloc, "pre[Pasted text #7,\n1 line]post");
    try runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, "pasted"),
        .line_count = 1,
        .span = .{
            .raw_start = "pre".len,
            .raw_end = "pre[Pasted text #7,\n1 line]".len,
        },
    });
    try runtime.kill_ring.text.appendSlice(alloc, "existing kill");
    runtime.edit_state.cursor = "pre".len;

    try std.testing.expect(!try runtime.killRingState(null).delete(alloc, .line_end));
    try std.testing.expectEqualStrings("pre[Pasted text #7,\n1 line]post", runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("existing kill", runtime.kill_ring.text.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
}

test "line deletion removes one same-id backing and preserves unrelated image records" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    try runtime.edit_state.input.appendSlice(alloc, "[Pasted text #7, 1 line][Pasted text #7, 1 line][Image #9]");
    try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
    for (0..1024) |id| try appendImageBlockForTest(&runtime, &images, alloc, id + 100);
    try appendImageBlockForTest(&runtime, &images, alloc, 9);
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_start));
    try std.testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1024), images.items.len);
    for (images.items) |image| {
        try std.testing.expect(image.id != 9);
    }
}

test "known-id pasted scans reject dense different-id prefixes" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.edit_state.input.appendSlice(alloc, "[Pasted text #7, 1 line]");
    for (0..128) |suffix| {
        var buf: [96]u8 = undefined;
        const lookalike = try std.fmt.bufPrint(&buf, "[Pasted text #7{d}, nested ", .{suffix});
        try runtime.edit_state.input.appendSlice(alloc, lookalike);
    }
    try runtime.edit_state.input.append(alloc, ']');
    try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
    try std.testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);
}

test "atomic line deletion telemetry logs dropped backing without sensitive contents" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try test_env.dirJoinPath(alloc, tmp.dir, "telemetry.jsonl");
    defer alloc.free(trace_path);

    const consent = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    const debug = telemetry.overrideDebugForTest(.{ .log_level = .debug, .telemetry_log = trace_path });
    defer debug.restore();

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);
    try runtime.edit_state.input.appendSlice(alloc, "[Pasted text #7, 1 line][Image #8]");
    try appendPastedBlockForTest(&runtime, alloc, 7, "secret pasted content");
    try appendImageBlockForTest(&runtime, &images, alloc, 8);
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_start));

    telemetry.flush();
    const trace = try test_env.readAbsoluteFile(alloc, trace_path, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "placeholder backing dropped kind=paste id=7 backing_bytes=21 reason=atomic_line_delete") != null);
    try std.testing.expect(std.mem.find(u8, trace, "placeholder backing dropped kind=image id=8 reason=atomic_line_delete") != null);
    try std.testing.expect(std.mem.find(u8, trace, "secret pasted content") == null);
    try std.testing.expect(std.mem.find(u8, trace, "/tmp/8.png") == null);
    try std.testing.expect(std.mem.find(u8, trace, "image/png") == null);
}

test "i18n input cursor scans use the composer image badge locale" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{.{ .id = 5, .path = @constCast("/tmp/five.png"), .media_type = @constCast("image/png") }};
    const badge_start = "prefix\n".len;
    const badge_end = "prefix\n[Image #5]".len;
    for ([_]@FieldType(InputRuntime, "locale"){ .zh, .ja }) |locale| {
        var runtime: InputRuntime = .{ .locale = locale };
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "prefix\n[Image #5]\nabcdefgh");
        try runtime.entities.image_tokens.append(alloc, .{ .id = 5, .span = .{ .raw_start = badge_start, .raw_end = badge_end } });
        runtime.edit_state.cursor = runtime.edit_state.input.items.len;
        for ([_]u16{ 8, 10, 14, 80 }) |cols| {
            const source: visual_layout.Source = .{
                .locale = locale,
                .input = runtime.edit_state.input.items,
                .cursor = runtime.edit_state.cursor,
                .terminal_cols = cols,
                .images = &images,
                .image_tokens = runtime.entities.image_tokens.items,
            };
            const expected = visual_layout.scanAdjacentRow(source, .up, null);
            const actual = scanInputCursorVertical(&runtime, .up, cols, &images);
            try std.testing.expectEqualDeep(expected, actual);
            if (cols == 80) try std.testing.expectEqual(badge_end, actual.target.?.raw_offset);
        }
        runtime.edit_state.cursor = badge_end;
        const badge_source: visual_layout.Source = .{
            .locale = locale,
            .input = runtime.edit_state.input.items,
            .cursor = badge_end,
            .terminal_cols = 80,
            .images = &images,
            .image_tokens = runtime.entities.image_tokens.items,
        };
        try std.testing.expectEqualDeep(
            visual_layout.scanRowDelta(badge_source, .down, 1, null),
            scanInputCursorRows(&runtime, .down, 1, 80, &images),
        );
    }
}
