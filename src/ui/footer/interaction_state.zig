const std = @import("std");
const approval_decision = @import("../../core/permissions/approval_decision.zig");
const approval_prompt = @import("../../core/permissions/approval_prompt.zig");
const types = @import("../../core/shared/types.zig");
const ui_input = @import("../input/runtime.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const messages = @import("../../core/i18n/messages/ui_approval.zig");

const Allocator = std.mem.Allocator;
const ApprovalPrompt = approval_prompt.ApprovalPrompt;

pub const approval_chrome_rows: u16 = 3;
// Every ladder retains submit/cancel controls, even on narrow terminals. Each
// rung lists keyboard groups two spaces apart; the hint row sets the gap. A
// scrollable review keeps its scroll keys on every rung, so a keyboard-only
// reader always learns how to reach the rest of the action.
pub fn approvalHintVariants(can_amend: bool, scrollable: bool, locale: i18n.Locale) []const []const u8 {
    const ladders = comptime blk: {
        var result: [3][2][2][]const []const u8 = undefined;
        for (std.enums.values(i18n.Locale)) |language| {
            const scroll_tail = [_][]const u8{ messages.text(language, .hint_scroll_navigation), messages.text(language, .hint_scroll_compact), messages.text(language, .hint_scroll_short), messages.text(language, .hint_scroll_minimal) };
            result[@intFromEnum(language)] = .{
                .{
                    &.{ messages.text(language, .hint_options), messages.text(language, .hint_compact), messages.text(language, .hint_minimal) },
                    &([_][]const u8{messages.text(language, .hint_scroll_options)} ++ scroll_tail),
                },
                .{
                    &.{ messages.text(language, .hint_amend), messages.text(language, .hint_compact), messages.text(language, .hint_minimal) },
                    &([_][]const u8{messages.text(language, .hint_scroll_amend)} ++ scroll_tail),
                },
            };
        }
        break :blk result;
    };
    return ladders[@intFromEnum(locale)][@intFromBool(can_amend)][@intFromBool(scrollable)];
}

pub fn confirmationHintVariants(locale: i18n.Locale) []const []const u8 {
    const ladders = comptime blk: {
        var result: [3][]const []const u8 = undefined;
        for (std.enums.values(i18n.Locale)) |language| {
            result[@intFromEnum(language)] = &.{ messages.text(language, .hint_confirmation), messages.text(language, .hint_minimal) };
        }
        break :blk result;
    };
    return ladders[@intFromEnum(locale)];
}

pub const ApprovalScreenCommit = struct {
    request_id: u64,
    request_generation: u64,
    rows: u16,
    cols: u16,
    file_identity_visible: bool,
    all_decision_controls_visible: bool,
    changed_or_notice_visible: bool,
    document_scrollable: bool,
};

pub const ApprovalScreenState = struct {
    locale: i18n.Locale = .en,
    document_scroll_rows: usize = 0,
    /// Extent of the last painted document: scrolling stops at its ends, a
    /// page moves by its visible rows, and `origin` says which end
    /// `document_scroll_rows` counts from.
    document_max_scroll_rows: usize = std.math.maxInt(usize),
    document_page_rows: u16 = 1,
    document_origin: DocumentOrigin = .tail,
    screen_commit: ?ApprovalScreenCommit = null,
    changed_or_notice_observed: bool = false,
    observed_request_generation: ?u64 = null,
    file_document_hydrated: bool = false,

    /// A file review opens at its tail and counts rows hidden below; a
    /// decision review opens at the start of its action and counts rows
    /// hidden above.
    pub const DocumentOrigin = enum { tail, head };

    pub fn clear(self: *ApprovalScreenState) void {
        self.* = .{ .locale = self.locale };
    }

    /// Positive `delta` moves toward the start of the document, negative
    /// toward its end, whichever end the document counts from.
    pub fn scrollDocument(self: *ApprovalScreenState, delta: i32) void {
        const amount: usize = @intCast(@abs(@as(i64, delta)));
        if ((delta > 0) == (self.document_origin == .tail)) {
            self.document_scroll_rows +|= amount;
        } else {
            self.document_scroll_rows -|= amount;
        }
        self.document_scroll_rows = @min(self.document_scroll_rows, self.document_max_scroll_rows);
    }

    /// Rows one page key moves: the visible rows less one kept for context.
    pub fn documentPageDelta(self: *const ApprovalScreenState, toward_start: bool) i32 {
        const rows: i32 = @max(@as(i32, self.document_page_rows) - 1, 1);
        return if (toward_start) rows else -rows;
    }

    pub fn clampDocumentScroll(self: *ApprovalScreenState, max_scroll_rows: usize, page_rows: u16, origin: DocumentOrigin) void {
        self.document_max_scroll_rows = max_scroll_rows;
        self.document_page_rows = page_rows;
        self.document_origin = origin;
        self.document_scroll_rows = @min(self.document_scroll_rows, max_scroll_rows);
    }

    pub fn invalidateScreenCommit(self: *ApprovalScreenState) void {
        self.screen_commit = null;
    }

    pub fn markFileDocumentHydrated(self: *ApprovalScreenState) void {
        self.file_document_hydrated = true;
    }

    pub fn recordScreenCommit(
        self: *ApprovalScreenState,
        request_id: u64,
        commit: ApprovalScreenCommit,
    ) void {
        if (request_id != commit.request_id) return;
        if (self.observed_request_generation != commit.request_generation) {
            self.changed_or_notice_observed = false;
            self.observed_request_generation = commit.request_generation;
        }
        self.screen_commit = commit;
        self.changed_or_notice_observed = self.changed_or_notice_observed or
            commit.changed_or_notice_visible;
    }
};

fn applyApprovalByteForTest(
    prompt: *ApprovalPrompt,
    alloc: Allocator,
    byte: u8,
    max_len: ?usize,
) !approval_decision.Event {
    const action = ui_input.approvalActionFromByte(byte) orelse return .none;
    const amendment_allowed: ?bool = if (prompt.request) |request|
        request.amendment_allowed
    else
        null;
    return prompt.decision.apply(
        alloc,
        action,
        amendment_allowed,
        max_len,
    );
}

test "approval prompt enters amendment with tab and submits selected decision" {
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(std.testing.allocator);

    try std.testing.expect(try prompt.syncRequest(std.testing.allocator, .{ .label = "shell.run npm run dev" }));
    try std.testing.expect(prompt.isActive());
    try std.testing.expect(prompt.can_amend_selected_choice());

    try std.testing.expectEqual(
        approval_decision.Event.redraw,
        try applyApprovalByteForTest(&prompt, std.testing.allocator, '\t', null),
    );
    try std.testing.expectEqual(@as(u8, 0), prompt.decision.choice_index);
    try std.testing.expect(prompt.isAmending());
    for ("amend") |byte| {
        try std.testing.expectEqual(
            approval_decision.Event.redraw,
            try applyApprovalByteForTest(&prompt, std.testing.allocator, byte, null),
        );
    }
    try std.testing.expectEqualStrings("amend", prompt.decision.selectedDraft());

    const event = try applyApprovalByteForTest(
        &prompt,
        std.testing.allocator,
        '\n',
        null,
    );
    switch (event) {
        .decision => |decision| try std.testing.expectEqual(types.ToolPermissionDecision.once, decision),
        else => return error.TestExpectedEqual,
    }
}

test "approval amendment bounded typing rejects without changing its draft" {
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(std.testing.allocator);

    try std.testing.expect(try prompt.syncRequest(std.testing.allocator, .{
        .label = "shell.run npm test",
    }));
    _ = try applyApprovalByteForTest(&prompt, std.testing.allocator, '\t', null);
    try std.testing.expectEqual(
        approval_decision.Event.redraw,
        try applyApprovalByteForTest(&prompt, std.testing.allocator, 'a', 1),
    );
    try std.testing.expectEqual(
        approval_decision.Event.limit_exceeded,
        try applyApprovalByteForTest(&prompt, std.testing.allocator, 'b', 1),
    );
    try std.testing.expectEqual(
        approval_decision.InsertResult.limit_exceeded,
        try prompt.decision.insertAmendmentSlice(std.testing.allocator, "é", 2),
    );
    try std.testing.expectEqualStrings("a", prompt.decision.selectedDraft());
    try std.testing.expectEqual(@as(usize, 1), prompt.draftCursorForChoice(0));
    try std.testing.expectEqual(@as(u8, 0), prompt.decision.choice_index);
}

test "non-amendable approval keeps tab choice navigation" {
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(std.testing.allocator);

    try std.testing.expect(try prompt.syncRequest(std.testing.allocator, .{
        .label = "shell.run sleep 30",
        .amendment_allowed = false,
    }));
    for ([_]u8{ 1, 2, 0 }) |expected_choice| {
        try std.testing.expect(!prompt.can_amend_selected_choice());
        try std.testing.expectEqual(
            approval_decision.Event.redraw,
            try applyApprovalByteForTest(&prompt, std.testing.allocator, '\t', null),
        );
        try std.testing.expectEqual(expected_choice, prompt.decision.choice_index);
        try std.testing.expect(!prompt.isAmending());
    }
    try std.testing.expectEqual(
        approval_decision.Event.none,
        try applyApprovalByteForTest(&prompt, std.testing.allocator, 'x', null),
    );
}

test "approval prompt ignores inert printable bytes without changing choice" {
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(std.testing.allocator);

    try std.testing.expect(try prompt.syncRequest(std.testing.allocator, .{ .label = "shell.run curl -I https://example.com" }));
    prompt.decision.choice_index = 1;

    for ("typing a reply 0456789 YP hjkl") |byte| {
        try std.testing.expectEqual(
            approval_decision.Event.none,
            try applyApprovalByteForTest(&prompt, std.testing.allocator, byte, null),
        );
        try std.testing.expectEqual(@as(u8, 1), prompt.decision.choice_index);
    }
}

test "background turn replacement cannot inherit observed file review proof" {
    var screen: ApprovalScreenState = .{};
    screen.recordScreenCommit(1, .{
        .request_id = 1,
        .request_generation = 1,
        .rows = 24,
        .cols = 80,
        .file_identity_visible = true,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = true,
        .document_scrollable = true,
    });
    screen.invalidateScreenCommit();
    screen.recordScreenCommit(1, .{
        .request_id = 1,
        .request_generation = 2,
        .rows = 24,
        .cols = 80,
        .file_identity_visible = true,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = false,
        .document_scrollable = true,
    });
    try std.testing.expect(!screen.changed_or_notice_observed);
}

test "scrollable approval hint names its scroll keys on every rung down to 40 columns" {
    const display_width = @import("../../core/shared/display_width.zig");
    for (std.enums.values(i18n.Locale)) |locale| {
        for ([_]bool{ false, true }) |can_amend| {
            const rungs = approvalHintVariants(can_amend, true, locale);
            for (rungs) |rung| {
                try std.testing.expect(std.mem.find(u8, rung, "pgup/pgdn") != null);
                try std.testing.expect(std.mem.find(u8, rung, "enter") != null);
                try std.testing.expect(std.mem.find(u8, rung, "esc") != null);
            }
            // The last rung fits the 38 cells a 40-column review leaves it.
            try std.testing.expect(display_width.visibleWidth(rungs[rungs.len - 1]) <= 38);
        }
    }
}
