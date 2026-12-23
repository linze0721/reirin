const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const diff_mod = @import("../output/diff.zig");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const types = @import("../shared/types.zig");
const telemetry = @import("../telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;

pub const max_external_scope_tail_bytes =
    file_mutation_contract.max_external_scope_tail_bytes;
pub const max_tool_arguments_preview_bytes = diff_mod.max_encoded_label_bytes;
pub const max_root_request_bytes: usize = 256;
const max_explanation_bytes: usize = 256;
const max_subagent_origin_bytes: usize = 128;
pub const max_desktop_grant_target_bytes = diff_mod.max_encoded_label_bytes;
pub const FileApprovalIntent = file_mutation_contract.FileApprovalIntent;
pub const FileApprovalScope = file_mutation_contract.FileApprovalScope;

pub const FileApprovalRequest = struct {
    kind: file_mutation_contract.Kind,
    intent: FileApprovalIntent,
    preview: diff_mod.FileChangePreview,
    scope: FileApprovalScope,
};

pub const DesktopApprovalAccess = enum { observe, input };

/// Typed desktop-control approval. `grant_target` is the bounded,
/// terminal-safe projection of the exact session-grant target that Always
/// installs for `access` (for example `buildbox/org.example.Editor`);
/// renderers describe that machine-qualified grant, never the window title.
pub const DesktopApprovalRequest = struct {
    access: DesktopApprovalAccess,
    grant_target: []const u8,

    fn eql(a: DesktopApprovalRequest, b: DesktopApprovalRequest) bool {
        return a.access == b.access and std.mem.eql(u8, a.grant_target, b.grant_target);
    }

    /// The session-grant permission Always installs for this access.
    pub fn permissionName(self: DesktopApprovalRequest) []const u8 {
        return switch (self.access) {
            .observe => "desktop(observe)",
            .input => "desktop(input)",
        };
    }
};

pub const RequestOrigin = union(enum) {
    /// Root work in this session, not necessarily the foreground turn.
    active_session,
    subagent: []const u8,
};

/// Immutable route for a child approval, independent of the selected root.
pub const ChildWork = struct {
    request_id: []const u8,
    child_id: []const u8,
    work_id: []const u8,

    fn eql(a: ChildWork, b: ChildWork) bool {
        return std.mem.eql(u8, a.request_id, b.request_id) and
            std.mem.eql(u8, a.child_id, b.child_id) and
            std.mem.eql(u8, a.work_id, b.work_id);
    }

    fn dupe(self: ChildWork, alloc: Allocator) !ChildWork {
        const request_id = try mem_utils.dupe(alloc, self.request_id);
        errdefer mem_utils.free(alloc, request_id);
        const child_id = try mem_utils.dupe(alloc, self.child_id);
        errdefer mem_utils.free(alloc, child_id);
        return .{
            .request_id = request_id,
            .child_id = child_id,
            .work_id = try mem_utils.dupe(alloc, self.work_id),
        };
    }

    fn deinit(self: ChildWork, alloc: Allocator) void {
        mem_utils.free(alloc, self.request_id);
        mem_utils.free(alloc, self.child_id);
        mem_utils.free(alloc, self.work_id);
    }
};

const max_child_work_bytes: usize = 768;

pub const PermissionRequest = struct {
    telemetry_ctx: telemetry.Context = .{},
    id: u64 = 0,
    /// Zero is reserved for local permission-management prompts.
    root_turn_id: u64 = 0,
    /// Bounded display-only prefix of the original root request; render safely.
    root_request: ?[]const u8 = null,
    child_work: ?ChildWork = null,
    label: []const u8,
    origin: RequestOrigin = .active_session,
    /// Optional bounded, terminal-safe text displayed as the approval reason.
    explanation: ?[]const u8 = null,
    /// Optional bounded display projection of dynamic tool arguments.
    /// Renderers must still treat these bytes as untrusted terminal input.
    /// Execution must continue to use the original tool call payload.
    tool_arguments_preview: ?[]const u8 = null,
    command: ?[]const u8 = null,
    file: ?FileApprovalRequest = null,
    desktop: ?DesktopApprovalRequest = null,
    amendment_allowed: bool = true,
    confirmation_only: bool = false,

    pub fn eql(a: PermissionRequest, b: PermissionRequest) bool {
        if (a.id != b.id or a.root_turn_id != b.root_turn_id) return false;
        if ((a.root_request == null) != (b.root_request == null)) return false;
        if (a.root_request) |text| if (!std.mem.eql(u8, text, b.root_request.?)) return false;
        if ((a.child_work == null) != (b.child_work == null)) return false;
        if (a.child_work) |child| if (!child.eql(b.child_work.?)) return false;
        if (!std.mem.eql(u8, a.label, b.label)) return false;
        if (!requestOriginEql(a.origin, b.origin)) return false;
        if ((a.explanation == null) != (b.explanation == null)) return false;
        if (a.explanation) |explanation| if (!std.mem.eql(u8, explanation, b.explanation.?)) return false;
        if ((a.tool_arguments_preview == null) != (b.tool_arguments_preview == null)) return false;
        if (a.tool_arguments_preview) |preview| if (!std.mem.eql(u8, preview, b.tool_arguments_preview.?)) return false;
        if ((a.command == null) != (b.command == null)) return false;
        if (a.command) |command| if (!std.mem.eql(u8, command, b.command.?)) return false;
        if ((a.desktop == null) != (b.desktop == null)) return false;
        if (a.desktop) |desktop| if (!desktop.eql(b.desktop.?)) return false;
        if (a.amendment_allowed != b.amendment_allowed) return false;
        if (a.confirmation_only != b.confirmation_only) return false;
        if (a.file) |a_file| {
            const b_file = b.file orelse return false;
            return fileApprovalRequestEql(a_file, b_file);
        }
        return b.file == null;
    }
};

test "owned permission request carries an independent typed desktop approval" {
    const request: PermissionRequest = .{
        .label = "desktop(input) buildbox/org.example.Editor — Draft",
        .tool_arguments_preview = "{\"action\":\"type\",\"machine\":\"buildbox\",\"text\":\"hi\"}",
        .desktop = .{ .access = .input, .grant_target = "buildbox/org.example.Editor" },
        .amendment_allowed = false,
    };
    var owned = try OwnedPermissionRequest.dupe(std.testing.allocator, request);
    defer owned.deinit(std.testing.allocator);

    const view = owned.view();
    try std.testing.expectEqual(DesktopApprovalAccess.input, view.desktop.?.access);
    try std.testing.expectEqualStrings(request.desktop.?.grant_target, view.desktop.?.grant_target);
    try std.testing.expect(request.desktop.?.grant_target.ptr != view.desktop.?.grant_target.ptr);
    try std.testing.expect(PermissionRequest.eql(request, view));

    var other = request;
    other.desktop.?.access = .observe;
    try std.testing.expect(!PermissionRequest.eql(request, other));
    other = request;
    other.desktop.?.grant_target = "buildbox/org.example.Other";
    try std.testing.expect(!PermissionRequest.eql(request, other));
    other = request;
    other.desktop.?.grant_target = "laptop/org.example.Editor";
    try std.testing.expect(!PermissionRequest.eql(request, other));
    other = request;
    other.desktop = null;
    try std.testing.expect(!PermissionRequest.eql(request, other));
}

fn checkOwnedDesktopRequestAllocFailures(alloc: Allocator) !void {
    var owned = try OwnedPermissionRequest.dupe(alloc, .{
        .label = "desktop(observe) buildbox/org.example.Editor — Draft",
        .explanation = "Auto agent couldn’t approve because the action needs review",
        .tool_arguments_preview = "{\"action\":\"observe\",\"machine\":\"buildbox\"}",
        .command = "observe",
        .desktop = .{ .access = .observe, .grant_target = "buildbox/org.example.Editor" },
    });
    defer owned.deinit(alloc);
}

test "permission request rejects oversized optional projections and accepts their exact limits" {
    const cases = [_]struct {
        request: PermissionRequest,
        expected_error: RequestCloneError,
    }{
        .{ .request = .{ .label = "desktop(input)", .desktop = .{ .access = .input, .grant_target = "x" ** (max_desktop_grant_target_bytes + 1) } }, .expected_error = error.RequestProjectionTooLarge },
        .{ .request = .{ .label = "shell.run touch marker.txt", .explanation = "x" ** (max_explanation_bytes + 1) }, .expected_error = error.ExplanationTooLong },
        .{ .request = .{ .label = "mcp_fixture_echo", .tool_arguments_preview = "x" ** (max_tool_arguments_preview_bytes + 1) }, .expected_error = error.ToolArgumentsPreviewTooLong },
        .{ .request = .{ .label = "shell.run touch marker.txt", .origin = .{ .subagent = "x" ** (max_subagent_origin_bytes + 1) } }, .expected_error = error.SubagentOriginTooLong },
    };
    for (cases) |case| {
        try std.testing.expectError(case.expected_error, OwnedPermissionRequest.dupe(std.testing.allocator, case.request));
        var exact = case.request;
        if (exact.desktop) |*desktop| desktop.grant_target = desktop.grant_target[0..max_desktop_grant_target_bytes];
        if (exact.explanation) |text| exact.explanation = text[0..max_explanation_bytes];
        if (exact.tool_arguments_preview) |text| exact.tool_arguments_preview = text[0..max_tool_arguments_preview_bytes];
        if (exact.origin == .subagent) exact.origin.subagent = exact.origin.subagent[0..max_subagent_origin_bytes];
        var owned = try OwnedPermissionRequest.dupe(std.testing.allocator, exact);
        defer owned.deinit(std.testing.allocator);
        try std.testing.expect(PermissionRequest.eql(exact, owned.view()));
    }
}

pub const PreviewCloneError = diff_mod.PreviewValidationError || error{
    OutOfMemory,
    RequestProjectionTooLarge,
};

pub const RequestCloneError = PreviewCloneError || error{
    ExplanationTooLong,
    LabelTooLong,
    ScopeProjectionTooLarge,
    SubagentOriginTooLong,
    ToolArgumentsPreviewTooLong,
    RequestIdExhausted,
};

pub const OwnedPermissionRequest = struct {
    telemetry_ctx: telemetry.Context = .{},
    id: u64 = 0,
    root_turn_id: u64 = 0,
    root_request: ?[]u8 = null,
    child_work: ?ChildWork = null,
    label: []u8,
    origin: RequestOrigin = .active_session,
    explanation: ?[]u8 = null,
    tool_arguments_preview: ?[]u8 = null,
    command: ?[]u8 = null,
    file: ?FileApprovalRequest = null,
    desktop: ?DesktopApprovalRequest = null,
    amendment_allowed: bool = true,
    confirmation_only: bool = false,

    pub fn dupe(
        alloc: Allocator,
        request: PermissionRequest,
    ) RequestCloneError!OwnedPermissionRequest {
        try preflightRequest(request);

        const label = try mem_utils.dupe(alloc, request.label);
        errdefer mem_utils.free(alloc, label);
        const origin = try dupeRequestOrigin(alloc, request.origin);
        errdefer deinitRequestOrigin(alloc, origin);
        const child_work = if (request.child_work) |child| try child.dupe(alloc) else null;
        errdefer if (child_work) |child| child.deinit(alloc);
        const root_request = if (request.root_request) |text| try mem_utils.dupe(alloc, text) else null;
        errdefer if (root_request) |text| mem_utils.free(alloc, text);
        const explanation = if (request.explanation) |value| try mem_utils.dupe(alloc, value) else null;
        errdefer if (explanation) |value| mem_utils.free(alloc, value);
        const tool_arguments_preview = if (request.tool_arguments_preview) |value|
            try mem_utils.dupe(alloc, value)
        else
            null;
        errdefer if (tool_arguments_preview) |value| mem_utils.free(alloc, value);
        const command = if (request.command) |value| try mem_utils.dupe(alloc, value) else null;
        errdefer if (command) |value| mem_utils.free(alloc, value);
        const desktop: ?DesktopApprovalRequest = if (request.desktop) |value| .{
            .access = value.access,
            .grant_target = try mem_utils.dupe(alloc, value.grant_target),
        } else null;
        errdefer if (desktop) |value| mem_utils.free(alloc, @constCast(value.grant_target));
        const file = if (request.file) |file_request|
            try dupeFileApprovalRequest(alloc, file_request)
        else
            null;

        return .{
            .telemetry_ctx = request.telemetry_ctx,
            .id = request.id,
            .root_turn_id = request.root_turn_id,
            .root_request = root_request,
            .child_work = child_work,
            .label = label,
            .origin = origin,
            .explanation = explanation,
            .tool_arguments_preview = tool_arguments_preview,
            .command = command,
            .file = file,
            .desktop = desktop,
            .amendment_allowed = request.amendment_allowed,
            .confirmation_only = request.confirmation_only,
        };
    }

    pub fn view(self: *const OwnedPermissionRequest) PermissionRequest {
        return .{
            .telemetry_ctx = self.telemetry_ctx,
            .id = self.id,
            .root_turn_id = self.root_turn_id,
            .root_request = self.root_request,
            .child_work = self.child_work,
            .label = self.label,
            .origin = self.origin,
            .explanation = self.explanation,
            .tool_arguments_preview = self.tool_arguments_preview,
            .command = self.command,
            .file = self.file,
            .desktop = self.desktop,
            .amendment_allowed = self.amendment_allowed,
            .confirmation_only = self.confirmation_only,
        };
    }

    pub fn deinit(self: *OwnedPermissionRequest, alloc: Allocator) void {
        if (self.file) |file_request| {
            deinitFileApprovalRequest(alloc, file_request);
        }
        if (self.desktop) |desktop| mem_utils.free(alloc, @constCast(desktop.grant_target));
        if (self.command) |command| mem_utils.free(alloc, command);
        if (self.tool_arguments_preview) |preview| mem_utils.free(alloc, preview);
        if (self.explanation) |explanation| mem_utils.free(alloc, explanation);
        if (self.child_work) |child| child.deinit(alloc);
        if (self.root_request) |text| mem_utils.free(alloc, text);
        deinitRequestOrigin(alloc, self.origin);
        mem_utils.free(alloc, self.label);
        self.* = undefined;
    }
};

fn requestOriginEql(a: RequestOrigin, b: RequestOrigin) bool {
    return switch (a) {
        .active_session => b == .active_session,
        .subagent => |a_name| switch (b) {
            .active_session => false,
            .subagent => |b_name| std.mem.eql(u8, a_name, b_name),
        },
    };
}

fn dupeRequestOrigin(
    alloc: Allocator,
    origin: RequestOrigin,
) error{OutOfMemory}!RequestOrigin {
    return switch (origin) {
        .active_session => .active_session,
        .subagent => |child_name| .{
            .subagent = try mem_utils.dupe(alloc, child_name),
        },
    };
}

fn deinitRequestOrigin(alloc: Allocator, origin: RequestOrigin) void {
    switch (origin) {
        .active_session => {},
        .subagent => |child_name| mem_utils.free(alloc, @constCast(child_name)),
    }
}

pub const OwnedPermissionResponse = struct {
    allocator: Allocator,
    decision: types.ToolPermissionDecision,
    feedback: ?[]u8 = null,

    pub fn init(
        alloc: Allocator,
        decision: types.ToolPermissionDecision,
        feedback: ?[]u8,
    ) OwnedPermissionResponse {
        return .{
            .allocator = alloc,
            .decision = decision,
            .feedback = feedback,
        };
    }

    pub fn deinit(self: *OwnedPermissionResponse) void {
        if (self.feedback) |feedback| mem_utils.free(self.allocator, feedback);
        self.* = undefined;
    }
};

fn checkedConstAdd(comptime a: usize, comptime b: usize) usize {
    return std.math.add(usize, a, b) catch
        @compileError("file permission request capacity overflows usize");
}

fn checkedConstMul(comptime a: usize, comptime b: usize) usize {
    return std.math.mul(usize, a, b) catch
        @compileError("file permission request capacity overflows usize");
}

pub const max_file_request_footprint_bytes = checkedConstAdd(
    checkedConstAdd(
        checkedConstAdd(
            checkedConstAdd(
                checkedConstAdd(
                    checkedConstAdd(
                        checkedConstAdd(
                            checkedConstAdd(
                                @sizeOf(OwnedPermissionRequest),
                                diff_mod.max_encoded_label_bytes,
                            ),
                            max_subagent_origin_bytes + max_child_work_bytes + max_root_request_bytes,
                        ),
                        max_explanation_bytes,
                    ),
                    max_tool_arguments_preview_bytes,
                ),
                diff_mod.max_encoded_path_bytes,
            ),
            max_external_scope_tail_bytes,
        ),
        checkedConstMul(
            diff_mod.max_preview_lines,
            @sizeOf(diff_mod.PreviewLine),
        ),
    ),
    diff_mod.max_encoded_preview_bytes,
);

pub fn fileRequestFootprint(
    request: PermissionRequest,
) RequestCloneError!usize {
    if (request.label.len > diff_mod.max_encoded_label_bytes) {
        return error.LabelTooLong;
    }
    const file_request = request.file orelse
        return error.RequestProjectionTooLarge;
    // A request is a file review or a desktop approval, never both.
    if (request.desktop != null) return error.RequestProjectionTooLarge;
    try file_request.preview.validate();

    var footprint: usize = @sizeOf(OwnedPermissionRequest);
    footprint = try checkedAddFootprint(footprint, request.label.len);
    footprint = try checkedAddFootprint(footprint, try requestOriginLen(request.origin));
    footprint = try checkedAddFootprint(footprint, try childWorkLen(request));
    footprint = try checkedAddFootprint(footprint, try rootRequestLen(request));
    footprint = try checkedAddFootprint(footprint, try explanationLen(request));
    footprint = try checkedAddFootprint(
        footprint,
        try toolArgumentsPreviewLen(request),
    );
    footprint = try checkedAddFootprint(
        footprint,
        file_request.preview.path.len,
    );
    footprint = try checkedAddFootprint(
        footprint,
        switch (file_request.scope) {
            .workspace_files => 0,
            .external_tree => |root_tail| blk: {
                if (root_tail.len > max_external_scope_tail_bytes) {
                    return error.ScopeProjectionTooLarge;
                }
                break :blk root_tail.len;
            },
        },
    );
    footprint = try checkedAddFootprint(
        footprint,
        std.math.mul(
            usize,
            file_request.preview.lines.len,
            @sizeOf(diff_mod.PreviewLine),
        ) catch return error.RequestProjectionTooLarge,
    );
    for (file_request.preview.lines) |line| {
        footprint = try checkedAddFootprint(footprint, line.text.len);
    }
    if (footprint > max_file_request_footprint_bytes) {
        return error.RequestProjectionTooLarge;
    }
    return footprint;
}

fn checkedAddFootprint(a: usize, b: usize) RequestCloneError!usize {
    return std.math.add(usize, a, b) catch
        error.RequestProjectionTooLarge;
}

fn explanationLen(request: PermissionRequest) RequestCloneError!usize {
    const explanation = request.explanation orelse return 0;
    if (explanation.len > max_explanation_bytes) return error.ExplanationTooLong;
    return explanation.len;
}

fn toolArgumentsPreviewLen(request: PermissionRequest) RequestCloneError!usize {
    const preview = request.tool_arguments_preview orelse return 0;
    if (preview.len > max_tool_arguments_preview_bytes) {
        return error.ToolArgumentsPreviewTooLong;
    }
    return preview.len;
}

fn desktopLen(request: PermissionRequest) RequestCloneError!usize {
    const desktop = request.desktop orelse return 0;
    if (desktop.grant_target.len > max_desktop_grant_target_bytes) {
        return error.RequestProjectionTooLarge;
    }
    return desktop.grant_target.len;
}

fn requestOriginLen(origin: RequestOrigin) RequestCloneError!usize {
    return switch (origin) {
        .active_session => 0,
        .subagent => |child_name| blk: {
            if (child_name.len > max_subagent_origin_bytes) {
                return error.SubagentOriginTooLong;
            }
            break :blk child_name.len;
        },
    };
}

fn childWorkLen(request: PermissionRequest) RequestCloneError!usize {
    const child = request.child_work orelse return 0;
    const ids_len = try checkedAddFootprint(child.request_id.len, child.child_id.len);
    const len = try checkedAddFootprint(ids_len, child.work_id.len);
    if (len > max_child_work_bytes) return error.RequestProjectionTooLarge;
    return len;
}

fn rootRequestLen(request: PermissionRequest) RequestCloneError!usize {
    const text = request.root_request orelse return 0;
    if (text.len > max_root_request_bytes) return error.RequestProjectionTooLarge;
    return text.len;
}

pub fn dupeFileApprovalRequest(
    alloc: Allocator,
    request: FileApprovalRequest,
) RequestCloneError!FileApprovalRequest {
    const preview = try dupePreview(alloc, request.preview);
    errdefer deinitPreview(alloc, preview);
    const scope: FileApprovalScope = switch (request.scope) {
        .workspace_files => .workspace_files,
        .external_tree => |root_tail| .{
            .external_tree = try mem_utils.dupe(alloc, root_tail),
        },
    };
    return .{
        .kind = request.kind,
        .intent = request.intent,
        .preview = preview,
        .scope = scope,
    };
}

pub fn deinitFileApprovalRequest(
    alloc: Allocator,
    request: FileApprovalRequest,
) void {
    deinitPreview(alloc, request.preview);
    switch (request.scope) {
        .workspace_files => {},
        .external_tree => |root_tail| mem_utils.free(alloc, @constCast(root_tail)),
    }
}

fn fileApprovalRequestEql(
    a: FileApprovalRequest,
    b: FileApprovalRequest,
) bool {
    if (a.kind != b.kind or a.intent != b.intent) return false;
    if (!diff_mod.FileChangePreview.eql(a.preview, b.preview)) return false;
    return switch (a.scope) {
        .workspace_files => b.scope == .workspace_files,
        .external_tree => |a_root| switch (b.scope) {
            .workspace_files => false,
            .external_tree => |b_root| std.mem.eql(u8, a_root, b_root),
        },
    };
}

fn dupePreview(
    alloc: Allocator,
    preview: diff_mod.FileChangePreview,
) PreviewCloneError!diff_mod.FileChangePreview {
    _ = try previewProjectionCharge(preview);
    const path = try mem_utils.dupe(alloc, preview.path);
    errdefer mem_utils.free(alloc, path);
    const lines = try alloc.alloc(diff_mod.PreviewLine, preview.lines.len);
    errdefer mem_utils.free(alloc, lines);
    var initialized: usize = 0;
    errdefer for (lines[0..initialized]) |line| mem_utils.free(alloc, @constCast(line.text));
    for (preview.lines, lines) |source, *destination| {
        destination.* = source;
        destination.text = try mem_utils.dupe(alloc, source.text);
        initialized += 1;
    }
    return .{
        .path = path,
        .path_basename_start = preview.path_basename_start,
        .path_source_truncated = preview.path_source_truncated,
        .lines = lines,
        .additions = preview.additions,
        .deletions = preview.deletions,
        .truncated = preview.truncated,
    };
}

fn deinitPreview(alloc: Allocator, preview: diff_mod.FileChangePreview) void {
    for (preview.lines) |line| mem_utils.free(alloc, @constCast(line.text));
    mem_utils.free(alloc, @constCast(preview.lines));
    mem_utils.free(alloc, @constCast(preview.path));
}

fn preflightRequest(request: PermissionRequest) RequestCloneError!void {
    if (request.label.len > diff_mod.max_encoded_label_bytes) {
        return error.LabelTooLong;
    }
    if (request.file != null) {
        _ = try fileRequestFootprint(request);
        return;
    }
    var footprint = request.label.len;
    footprint = try checkedAddFootprint(
        footprint,
        try requestOriginLen(request.origin),
    );
    footprint = try checkedAddFootprint(footprint, try explanationLen(request));
    footprint = try checkedAddFootprint(footprint, try childWorkLen(request));
    footprint = try checkedAddFootprint(footprint, try rootRequestLen(request));
    footprint = try checkedAddFootprint(
        footprint,
        try toolArgumentsPreviewLen(request),
    );
    footprint = try checkedAddFootprint(footprint, try desktopLen(request));
    if (footprint > diff_mod.max_request_projection_bytes) {
        return error.RequestProjectionTooLarge;
    }
}

fn previewProjectionCharge(
    preview: diff_mod.FileChangePreview,
) PreviewCloneError!usize {
    try preview.validate();

    var charge = preview.path.len;
    const line_storage = std.math.mul(
        usize,
        @sizeOf(diff_mod.PreviewLine),
        preview.lines.len,
    ) catch return error.RequestProjectionTooLarge;
    charge = std.math.add(usize, charge, line_storage) catch
        return error.RequestProjectionTooLarge;
    for (preview.lines) |line| {
        charge = std.math.add(usize, charge, line.text.len) catch
            return error.RequestProjectionTooLarge;
    }
    if (charge > diff_mod.max_request_projection_bytes) {
        return error.RequestProjectionTooLarge;
    }
    return charge;
}

fn samplePreview() diff_mod.FileChangePreview {
    return .{
        .path = "note.txt",
        .lines = &.{
            .{ .op = .deletion, .old_line = 2, .text = "beta" },
            .{ .op = .addition, .new_line = 2, .text = "BETA" },
        },
        .additions = 1,
        .deletions = 1,
        .truncated = false,
    };
}

fn checkOwnedRequestAllocFailures(alloc: Allocator) !void {
    var owned = try OwnedPermissionRequest.dupe(alloc, .{
        .id = 41,
        .root_turn_id = 12,
        .root_request = "Update the child marker",
        .origin = .{ .subagent = "child" },
        .child_work = .{ .request_id = "approval-41", .child_id = "child-1", .work_id = "work-8" },
        .label = "file_mutation",
        .explanation = "Auto agent couldn’t approve because the action needs review",
        .tool_arguments_preview = "{\"text\":\"allocation failure sentinel\"}",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .preview = samplePreview(),
            .scope = .{ .external_tree = "/tmp/project" },
        },
    });
    defer owned.deinit(alloc);
}

test "owned permission request deep copies every byte range" {
    const preview = samplePreview();
    const request: PermissionRequest = .{
        .id = 41,
        .label = "file_mutation",
        .origin = .{ .subagent = "approval-child" },
        .explanation = "Auto agent couldn’t approve because the action needs review",
        .tool_arguments_preview = "{\"text\":\"sentinel\"}",
        .file = .{
            .kind = .edit,
            .intent = .equality_disclosure,
            .preview = preview,
            .scope = .{ .external_tree = "/tmp/project" },
        },
    };
    var owned = try OwnedPermissionRequest.dupe(std.testing.allocator, request);
    defer owned.deinit(std.testing.allocator);

    const view = owned.view();
    try std.testing.expectEqual(request.id, view.id);
    try std.testing.expectEqualStrings(request.label, view.label);
    try std.testing.expect(request.label.ptr != view.label.ptr);
    try std.testing.expectEqualStrings(request.explanation.?, view.explanation.?);
    try std.testing.expect(request.explanation.?.ptr != view.explanation.?.ptr);
    try std.testing.expectEqualStrings(request.tool_arguments_preview.?, view.tool_arguments_preview.?);
    try std.testing.expect(request.tool_arguments_preview.?.ptr != view.tool_arguments_preview.?.ptr);
    try std.testing.expectEqualStrings(request.origin.subagent, view.origin.subagent);
    try std.testing.expect(request.origin.subagent.ptr != view.origin.subagent.ptr);
    try std.testing.expectEqual(
        file_mutation_contract.Kind.edit,
        view.file.?.kind,
    );
    try std.testing.expectEqual(
        FileApprovalIntent.equality_disclosure,
        view.file.?.intent,
    );
    try std.testing.expect(diff_mod.FileChangePreview.eql(preview, view.file.?.preview));
    try std.testing.expect(preview.path.ptr != view.file.?.preview.path.ptr);
    try std.testing.expect(preview.lines.ptr != view.file.?.preview.lines.ptr);
    for (preview.lines, view.file.?.preview.lines) |source, clone| {
        try std.testing.expect(source.text.ptr != clone.text.ptr);
    }
    try std.testing.expectEqualStrings(
        "/tmp/project",
        view.file.?.scope.external_tree,
    );
    try std.testing.expect(
        request.file.?.scope.external_tree.ptr !=
            view.file.?.scope.external_tree.ptr,
    );
    try std.testing.expect(PermissionRequest.eql(request, view));
}

test "file request accepts exact component and aggregate capacity" {
    const alloc = std.testing.allocator;
    const label = try alloc.alloc(u8, diff_mod.max_encoded_label_bytes);
    defer alloc.free(label);
    @memset(label, 'l');
    const explanation = try alloc.alloc(u8, max_explanation_bytes);
    defer alloc.free(explanation);
    @memset(explanation, 'e');
    const tool_arguments_preview = try alloc.alloc(
        u8,
        max_tool_arguments_preview_bytes,
    );
    defer alloc.free(tool_arguments_preview);
    @memset(tool_arguments_preview, 'a');
    const origin = try alloc.alloc(u8, max_subagent_origin_bytes);
    defer alloc.free(origin);
    @memset(origin, 'o');
    const path = try alloc.alloc(u8, diff_mod.max_encoded_path_bytes);
    defer alloc.free(path);
    @memset(path, 'p');
    const scope = try alloc.alloc(u8, max_external_scope_tail_bytes);
    defer alloc.free(scope);
    @memset(scope, 's');
    const line_text = try alloc.alloc(u8, diff_mod.max_encoded_line_bytes);
    defer alloc.free(line_text);
    @memset(line_text, 'x');
    const root_request = try alloc.alloc(u8, max_root_request_bytes);
    defer alloc.free(root_request);
    @memset(root_request, 'r');
    const child_work_ids = try alloc.alloc(u8, max_child_work_bytes);
    defer alloc.free(child_work_ids);
    @memset(child_work_ids, 'c');
    const child_id_start = max_child_work_bytes / 3;
    const work_id_start = 2 * child_id_start;

    const lines = [_]diff_mod.PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = line_text },
        .{ .op = .addition, .new_line = 1, .text = line_text },
        .{ .op = .deletion, .old_line = 2, .text = line_text },
        .{ .op = .addition, .new_line = 2, .text = line_text },
        .{ .op = .deletion, .old_line = 3, .text = line_text },
        .{ .op = .addition, .new_line = 3, .text = line_text },
    };
    const request: PermissionRequest = .{
        .label = label,
        .origin = .{ .subagent = origin },
        .root_request = root_request,
        .child_work = .{
            .request_id = child_work_ids[0..child_id_start],
            .child_id = child_work_ids[child_id_start..work_id_start],
            .work_id = child_work_ids[work_id_start..],
        },
        .explanation = explanation,
        .tool_arguments_preview = tool_arguments_preview,
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .preview = .{
                .path = path,
                .path_basename_start = path.len - 1,
                .lines = &lines,
                .additions = 3,
                .deletions = 3,
                .truncated = false,
            },
            .scope = .{ .external_tree = scope },
        },
    };

    try std.testing.expectEqual(
        max_file_request_footprint_bytes,
        try fileRequestFootprint(request),
    );
    var owned = try OwnedPermissionRequest.dupe(alloc, request);
    owned.deinit(alloc);
}

test "file request rejects one byte over every owned component boundary" {
    const alloc = std.testing.allocator;
    const over_label = try alloc.alloc(u8, diff_mod.max_encoded_label_bytes + 1);
    defer alloc.free(over_label);
    @memset(over_label, 'l');
    const over_path = try alloc.alloc(u8, diff_mod.max_encoded_path_bytes + 1);
    defer alloc.free(over_path);
    @memset(over_path, 'p');
    const over_scope = try alloc.alloc(u8, max_external_scope_tail_bytes + 1);
    defer alloc.free(over_scope);
    @memset(over_scope, 's');
    const over_line = try alloc.alloc(u8, diff_mod.max_encoded_line_bytes + 1);
    defer alloc.free(over_line);
    @memset(over_line, 'x');

    const base = samplePreview();
    try std.testing.expectError(
        error.LabelTooLong,
        fileRequestFootprint(.{
            .label = over_label,
            .file = .{
                .kind = .write,
                .intent = .mutation,
                .preview = base,
                .scope = .workspace_files,
            },
        }),
    );

    var over_path_preview = base;
    over_path_preview.path = over_path;
    over_path_preview.path_basename_start = over_path.len - 1;
    try std.testing.expectError(
        error.PathTooLong,
        fileRequestFootprint(.{
            .label = "file",
            .file = .{
                .kind = .write,
                .intent = .mutation,
                .preview = over_path_preview,
                .scope = .workspace_files,
            },
        }),
    );

    try std.testing.expectError(
        error.ScopeProjectionTooLarge,
        fileRequestFootprint(.{
            .label = "file",
            .file = .{
                .kind = .write,
                .intent = .mutation,
                .preview = base,
                .scope = .{ .external_tree = over_scope },
            },
        }),
    );

    const lines = [_]diff_mod.PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = over_line },
    };
    var over_line_preview = base;
    over_line_preview.lines = &lines;
    over_line_preview.additions = 1;
    over_line_preview.deletions = 0;
    try std.testing.expectError(
        error.LineTooLong,
        fileRequestFootprint(.{
            .label = "file",
            .file = .{
                .kind = .write,
                .intent = .mutation,
                .preview = over_line_preview,
                .scope = .workspace_files,
            },
        }),
    );
}

test "owned permission request cleans up partial allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkOwnedRequestAllocFailures, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkOwnedDesktopRequestAllocFailures, .{});
}

test "permission request identity includes original root and exact child work and bounds the root request" {
    const alloc = std.testing.allocator;
    const request: PermissionRequest = .{
        .id = 4,
        .root_turn_id = 12,
        .root_request = "BG_APPROVAL_A create marker",
        .label = "shell.run touch marker.txt",
        .origin = .{ .subagent = "child" },
        .child_work = .{ .request_id = "approval-4", .child_id = "child-1", .work_id = "work-8" },
    };
    var owned = try OwnedPermissionRequest.dupe(alloc, request);
    defer owned.deinit(alloc);
    try std.testing.expect(PermissionRequest.eql(request, owned.view()));
    try std.testing.expect(request.child_work.?.work_id.ptr != owned.child_work.?.work_id.ptr);
    try std.testing.expect(request.root_request.?.ptr != owned.root_request.?.ptr);

    var other = request;
    other.root_turn_id = 13;
    try std.testing.expect(!PermissionRequest.eql(request, other));
    other = request;
    other.child_work.?.work_id = "work-9";
    try std.testing.expect(!PermissionRequest.eql(request, other));
    other = request;
    other.root_request = "BG_APPROVAL_B create marker";
    try std.testing.expect(!PermissionRequest.eql(request, other));

    other = request;
    other.root_request = "x" ** (max_root_request_bytes + 1);
    try std.testing.expectError(error.RequestProjectionTooLarge, OwnedPermissionRequest.dupe(alloc, other));
}
