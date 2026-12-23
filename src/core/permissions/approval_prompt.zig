const std = @import("std");
const diff_mod = @import("../output/diff.zig");
const approval_decision = @import("approval_decision.zig");
const permission_request = @import("permission_request.zig");
const session_permission_state = @import("session_permission_state.zig");

const Allocator = std.mem.Allocator;

pub const Projection = struct {
    request: permission_request.PermissionRequest,
    request_generation: u64,
    choice_index: u8,
    amendment_choice: ?u8,
    allow_draft: []const u8,
    allow_draft_cursor: usize,
    deny_draft: []const u8,
    deny_draft_cursor: usize,
    review: ?*const diff_mod.FileReview,

    pub fn can_amend_selected_choice(self: Projection) bool {
        return self.request.amendment_allowed and
            (self.choice_index == 0 or self.choice_index == 2);
    }

    pub fn amendmentChoice(self: Projection) ?u8 {
        return self.amendment_choice;
    }

    pub fn draftForChoice(self: Projection, choice: u8) []const u8 {
        return switch (choice) {
            0 => self.allow_draft,
            2 => self.deny_draft,
            else => "",
        };
    }

    pub fn draftCursorForChoice(self: Projection, choice: u8) usize {
        return switch (choice) {
            0 => self.allow_draft_cursor,
            2 => self.deny_draft_cursor,
            else => 0,
        };
    }

    pub fn currentReview(self: Projection) ?*const diff_mod.FileReview {
        return self.review;
    }
};

pub const ApprovalPrompt = struct {
    request: ?permission_request.OwnedPermissionRequest = null,
    request_generation: u64 = 0,
    decision: approval_decision.State = .{},
    review: ?*const diff_mod.FileReview = null,
    review_request_id: u64 = 0,
    rule_management: ?session_permission_state.OwnedConfirmedRuleEvent = null,
    /// Retained when a request settles so child and root queues alternate.
    last_request_was_root: bool = false,

    pub fn prefersChildPending(self: *const ApprovalPrompt, pending: ?permission_request.PermissionRequest) bool {
        const child = pending orelse return false;
        if (self.request) |current| {
            return current.origin == .subagent and permission_request.PermissionRequest.eql(current.view(), child);
        }
        return self.last_request_was_root;
    }

    pub fn deinit(self: *ApprovalPrompt, alloc: Allocator) void {
        self.clearWithReason(alloc, "deinit");
    }

    pub fn isActive(self: ApprovalPrompt) bool {
        return self.request != null;
    }

    /// Returns a borrowed immutable view of the active prompt. Every slice in
    /// the projection remains valid only until the next prompt mutation.
    pub fn projection(self: *const ApprovalPrompt) ?Projection {
        const request = self.request orelse return null;
        return .{
            .request = request.view(),
            .request_generation = self.request_generation,
            .choice_index = self.decision.choice_index,
            .amendment_choice = self.decision.amendmentChoice(),
            .allow_draft = self.decision.draftForChoice(0),
            .allow_draft_cursor = self.decision.draftCursorForChoice(0),
            .deny_draft = self.decision.draftForChoice(2),
            .deny_draft_cursor = self.decision.draftCursorForChoice(2),
            .review = self.currentReview(),
        };
    }

    pub fn clear(self: *ApprovalPrompt, alloc: Allocator) void {
        self.clearWithReason(alloc, "cleared");
    }

    pub fn clearWithReason(self: *ApprovalPrompt, alloc: Allocator, reason: []const u8) void {
        self.request_generation +%= 1;
        if (self.request) |*request| request.deinit(alloc);
        if (self.rule_management) |*event| event.deinit(alloc);
        self.rule_management = null;
        self.request = null;
        self.decision.reset(alloc, reason);
        self.clearReview();
    }

    pub fn syncRequest(
        self: *ApprovalPrompt,
        alloc: Allocator,
        request: ?permission_request.PermissionRequest,
    ) permission_request.RequestCloneError!bool {
        if (request) |value| {
            if (self.request) |*current| {
                if (permission_request.PermissionRequest.eql(current.view(), value)) return false;
            }

            const owned = try permission_request.OwnedPermissionRequest.dupe(alloc, value);
            self.clearWithReason(
                alloc,
                if (self.request != null) "request_replaced" else "request_started",
            );
            self.request = owned;
            self.last_request_was_root = value.origin == .active_session;
            self.decision.setConfirmationOnly(value.confirmation_only);
            return true;
        }

        if (self.request == null) return false;
        self.clearWithReason(alloc, "request_cleared");
        return true;
    }

    pub fn syncRuleManagement(
        self: *ApprovalPrompt,
        alloc: Allocator,
        request: permission_request.PermissionRequest,
        event: session_permission_state.ConfirmedRuleEvent,
    ) !void {
        if (!request.confirmation_only or request.file != null) {
            return error.InvalidRuleManagementRequest;
        }
        const owned_request = try permission_request.OwnedPermissionRequest.dupe(
            alloc,
            request,
        );
        var request_owned = true;
        errdefer if (request_owned) {
            var value = owned_request;
            value.deinit(alloc);
        };
        const owned_event = try session_permission_state.OwnedConfirmedRuleEvent.dupe(
            alloc,
            event,
        );
        self.clearWithReason(alloc, "rule_management_started");
        self.request = owned_request;
        request_owned = false;
        self.rule_management = owned_event;
        self.decision.setConfirmationOnly(true);
    }

    pub fn syncReview(self: *ApprovalPrompt, review: ?*const diff_mod.FileReview) bool {
        const request = self.request orelse {
            const changed = self.review != null or self.review_request_id != 0;
            self.clearReview();
            return changed;
        };
        if (request.file == null) {
            const changed = self.review != null or self.review_request_id != 0;
            self.clearReview();
            return changed;
        }

        if (self.review == review and self.review_request_id == request.id) return false;
        self.review = review;
        self.review_request_id = if (review == null) 0 else request.id;
        return true;
    }

    pub fn currentReview(self: ApprovalPrompt) ?*const diff_mod.FileReview {
        const request = self.request orelse return null;
        if (request.file == null or self.review_request_id != request.id) return null;
        return self.review;
    }

    pub fn isAmending(self: ApprovalPrompt) bool {
        return self.decision.isAmending();
    }

    pub fn can_amend_selected_choice(self: ApprovalPrompt) bool {
        const request = self.request orelse return false;
        return self.decision.canAmend(request.amendment_allowed);
    }

    pub fn amendmentChoice(self: ApprovalPrompt) ?u8 {
        return self.decision.amendmentChoice();
    }

    pub fn draftForChoice(self: ApprovalPrompt, choice: u8) []const u8 {
        return self.decision.draftForChoice(choice);
    }

    pub fn draftCursorForChoice(self: ApprovalPrompt, choice: u8) usize {
        return self.decision.draftCursorForChoice(choice);
    }

    pub fn clearAfterAcceptedSubmission(self: *ApprovalPrompt, alloc: Allocator) void {
        self.request_generation +%= 1;
        if (self.request) |*request| request.deinit(alloc);
        if (self.rule_management) |*event| event.deinit(alloc);
        self.rule_management = null;
        self.request = null;
        self.decision.resetAfterSubmission(alloc);
        self.clearReview();
    }

    fn clearReview(self: *ApprovalPrompt) void {
        self.review = null;
        self.review_request_id = 0;
    }
};

fn approvalPreview() diff_mod.FileChangePreview {
    return .{
        .path = "note.txt",
        .lines = &.{
            .{ .op = .deletion, .old_line = 2, .text = "before" },
            .{ .op = .addition, .new_line = 2, .text = "after" },
        },
        .additions = 1,
        .deletions = 1,
        .truncated = false,
    };
}

pub fn approvalFileRequest(
    preview: diff_mod.FileChangePreview,
) permission_request.FileApprovalRequest {
    return .{
        .kind = .edit,
        .intent = .mutation,
        .preview = preview,
        .scope = .workspace_files,
    };
}

test "approval prompt owns replaces and clears structured requests" {
    const alloc = std.testing.allocator;
    const request: permission_request.PermissionRequest = .{
        .label = "edit_file note.txt",
        .file = approvalFileRequest(approvalPreview()),
    };

    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    try std.testing.expect(try prompt.syncRequest(alloc, request));
    const stored = prompt.request.?;
    try std.testing.expectEqualStrings(request.label, stored.label);
    try std.testing.expect(diff_mod.FileChangePreview.eql(
        request.file.?.preview,
        stored.file.?.preview,
    ));

    prompt.decision.choice_index = 2;
    const stored_label_ptr = prompt.request.?.label.ptr;
    try std.testing.expect(!try prompt.syncRequest(alloc, request));
    try std.testing.expectEqual(stored_label_ptr, prompt.request.?.label.ptr);
    try std.testing.expectEqual(@as(u8, 2), prompt.decision.choice_index);

    try std.testing.expect(try prompt.syncRequest(
        alloc,
        .{ .label = "shell.run npm test" },
    ));
    try std.testing.expectEqualStrings("shell.run npm test", prompt.request.?.label);
    try std.testing.expect(prompt.request.?.file == null);
    try std.testing.expectEqual(@as(u8, 0), prompt.decision.choice_index);

    prompt.decision.choice_index = 1;
    try std.testing.expect(try prompt.syncRequest(alloc, null));
    try std.testing.expect(!prompt.isActive());
    try std.testing.expectEqual(@as(u8, 0), prompt.decision.choice_index);
    try std.testing.expect(!try prompt.syncRequest(alloc, null));
}

test "approval prompt keeps full review request-bound" {
    const alloc = std.testing.allocator;
    var review = try diff_mod.FileReview.init(alloc, "", "one\ntwo\n");
    defer review.deinit(alloc);

    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);

    const request_a: permission_request.PermissionRequest = .{
        .id = 10,
        .label = "file_mutation",
        .file = approvalFileRequest(approvalPreview()),
    };
    try std.testing.expect(try prompt.syncRequest(alloc, request_a));
    prompt.decision.choice_index = 2;
    try std.testing.expect(prompt.syncReview(&review));
    try std.testing.expect(prompt.currentReview() == &review);

    var request_b = request_a;
    request_b.id = 11;
    try std.testing.expect(try prompt.syncRequest(alloc, request_b));
    try std.testing.expect(prompt.currentReview() == null);
    try std.testing.expectEqual(@as(u64, 11), prompt.request.?.id);
    try std.testing.expectEqual(@as(u8, 0), prompt.decision.choice_index);
}

test "background turn approval queue pins exact child work before other roots" {
    const alloc = std.testing.allocator;
    var prompt: ApprovalPrompt = .{};
    defer prompt.deinit(alloc);
    const child: permission_request.PermissionRequest = .{
        .id = 1,
        .root_turn_id = 11,
        .label = "child action",
        .origin = .{ .subagent = "child" },
        .child_work = .{ .request_id = "approval", .child_id = "child", .work_id = "work-1" },
    };
    _ = try prompt.syncRequest(alloc, .{ .id = 1, .root_turn_id = 12, .label = "root action" });
    try std.testing.expect(!prompt.prefersChildPending(child));
    prompt.clearAfterAcceptedSubmission(alloc);
    try std.testing.expect(prompt.prefersChildPending(child));
    _ = try prompt.syncRequest(alloc, child);
    try std.testing.expect(prompt.prefersChildPending(child));
    var replacement = child;
    replacement.child_work.?.work_id = "work-2";
    try std.testing.expect(!prompt.prefersChildPending(replacement));
    prompt.clearAfterAcceptedSubmission(alloc);
    try std.testing.expect(!prompt.prefersChildPending(replacement));
}
