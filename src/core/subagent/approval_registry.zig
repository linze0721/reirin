const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const hashString = @import("../shared/hash_frame.zig").hashString;
const io_mod = @import("../shared/io.zig");
const ui_wake = @import("../shared/ui_wake.zig");
const permission_request = @import("../permissions/permission_request.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");

const Allocator = std.mem.Allocator;
const max_pending: usize = 64;

pub const Error = error{
    OutOfMemory,
    CapacityExceeded,
    CommitFailed,
    RegistryClosed,
    RequestConflict,
    RequestNotFound,
    StaleRequest,
    WrongChild,
};

pub const ResolveResult = enum { accepted, rejected };

pub const WorkerRoute = struct {
    context: *anyopaque,
    submit_fn: *const fn (
        *anyopaque,
        u64,
        permission_request.OwnedPermissionResponse,
        ?worker_runtime.WorkerRuntime.PermissionCommit,
    ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult,
    cancel_fn: *const fn (*anyopaque) void,
    pin_fn: *const fn (*anyopaque, u64, []const u8, []const u8) bool,
    release_fn: *const fn (*anyopaque) void,

    fn eql(self: WorkerRoute, other: WorkerRoute) bool {
        return self.context == other.context and
            self.submit_fn == other.submit_fn and
            self.cancel_fn == other.cancel_fn and
            self.pin_fn == other.pin_fn and
            self.release_fn == other.release_fn;
    }

    fn submit(
        self: WorkerRoute,
        request_id: u64,
        response: permission_request.OwnedPermissionResponse,
        commit: ?worker_runtime.WorkerRuntime.PermissionCommit,
    ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
        return self.submit_fn(self.context, request_id, response, commit);
    }

    fn cancel(self: WorkerRoute) void {
        self.cancel_fn(self.context);
    }

    fn pin(self: WorkerRoute, root_turn_id: u64, child_id: []const u8, work_id: []const u8) bool {
        return self.pin_fn(self.context, root_turn_id, child_id, work_id);
    }

    fn release(self: WorkerRoute) void {
        self.release_fn(self.context);
    }
};

const Binding = struct {
    request_id: []u8,
    child_id: []u8,
    root_id: []u8,
    work_id: []u8,
    request: permission_request.OwnedPermissionRequest,
    worker: WorkerRoute,
    worker_request_id: u64,

    fn deinit(self: *Binding, alloc: Allocator) void {
        mem_utils.free(alloc, self.request_id);
        mem_utils.free(alloc, self.child_id);
        mem_utils.free(alloc, self.root_id);
        mem_utils.free(alloc, self.work_id);
        self.request.deinit(alloc);
        self.* = undefined;
    }
};

pub const PendingRequest = struct {
    request_id: []u8,
    child_id: []u8,
    request: permission_request.OwnedPermissionRequest,

    pub fn deinit(self: *PendingRequest, alloc: Allocator) void {
        mem_utils.free(alloc, self.request_id);
        mem_utils.free(alloc, self.child_id);
        self.request.deinit(alloc);
        self.* = undefined;
    }
};

pub const Registry = struct {
    alloc: Allocator,
    mutex: std.Io.Mutex = .init,
    bindings: std.ArrayList(Binding) = .empty,
    pending_revision: u64 = 0,
    /// A daemon host relays pending requests itself; without one the
    /// in-process UI loop is woken.
    observer: ?Observer = null,

    pub const Observer = struct {
        ctx: *anyopaque,
        /// May run under the registry mutex; schedule work only.
        notify_fn: *const fn (*anyopaque) void,
    };

    fn notifyChanged(self: *Registry) void {
        if (self.observer) |observer| observer.notify_fn(observer.ctx) else ui_wake.notify();
    }

    pub fn pendingRevision(self: *Registry) u64 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.pending_revision;
    }

    pub fn setObserver(self: *Registry, observer: Observer) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.observer = observer;
    }

    pub fn hasRequest(self: *Registry, request_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.find(request_id) != null;
    }

    pub fn firstPendingRequest(
        self: *Registry,
        alloc: Allocator,
        root_id: []const u8,
    ) Error!?PendingRequest {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.bindings.items) |*binding| {
            if (!std.mem.eql(u8, binding.root_id, root_id)) continue;
            const request_id = try mem_utils.dupe(alloc, binding.request_id);
            errdefer mem_utils.free(alloc, request_id);
            const child_id = try mem_utils.dupe(alloc, binding.child_id);
            errdefer mem_utils.free(alloc, child_id);
            var projected = binding.request.view();
            projected.child_work = .{ .request_id = binding.request_id, .child_id = binding.child_id, .work_id = binding.work_id };
            const request = permission_request.OwnedPermissionRequest.dupe(
                alloc,
                projected,
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.CommitFailed,
            };
            return .{
                .request_id = request_id,
                .child_id = child_id,
                .request = request,
            };
        }
        return null;
    }

    pub fn registerTool(
        self: *Registry,
        stable_request_id: []const u8,
        child_id: []const u8,
        origin: []const u8,
        root_id: []const u8,
        work_id: []const u8,
        request: permission_request.PermissionRequest,
        worker: WorkerRoute,
    ) Error!void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.find(stable_request_id)) |index| {
            const existing = self.bindings.items[index];
            if (!std.mem.eql(u8, existing.child_id, child_id) or
                !std.mem.eql(u8, existing.work_id, work_id) or
                existing.request.view().root_turn_id != request.root_turn_id or
                !std.mem.eql(u8, existing.root_id, root_id) or
                !existing.worker.eql(worker) or
                existing.worker_request_id != request.id)
            {
                return error.RequestConflict;
            }
            return;
        }
        if (self.bindings.items.len >= max_pending) return error.CapacityExceeded;
        var projected = request;
        projected.origin = .{ .subagent = origin[0..text_utils.utf8BackwardBoundary(origin, @min(origin.len, 128))] };
        projected.child_work = null;
        const owned_request = permission_request.OwnedPermissionRequest.dupe(
            self.alloc,
            projected,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.CommitFailed,
        };
        errdefer {
            var value = owned_request;
            value.deinit(self.alloc);
        }
        const owned_request_id = try mem_utils.dupe(self.alloc, stable_request_id);
        errdefer mem_utils.free(self.alloc, owned_request_id);
        const owned_child_id = try mem_utils.dupe(self.alloc, child_id);
        errdefer mem_utils.free(self.alloc, owned_child_id);
        const owned_root_id = try mem_utils.dupe(self.alloc, root_id);
        errdefer mem_utils.free(self.alloc, owned_root_id);
        const owned_work_id = try mem_utils.dupe(self.alloc, work_id);
        errdefer mem_utils.free(self.alloc, owned_work_id);
        try self.bindings.append(self.alloc, .{
            .request_id = owned_request_id,
            .child_id = owned_child_id,
            .root_id = owned_root_id,
            .work_id = owned_work_id,
            .request = owned_request,
            .worker = worker,
            .worker_request_id = request.id,
        });
        self.pending_revision +|= 1;
        self.notifyChanged();
    }

    pub fn resolve(
        self: *Registry,
        root_turn_id: u64,
        request_id: []const u8,
        child_id: []const u8,
        work_id: []const u8,
        decision: types.ToolPermissionDecision,
        feedback: ?[]const u8,
    ) Error!ResolveResult {
        const owned_feedback = if (feedback) |value|
            try mem_utils.dupe(self.alloc, value)
        else
            null;
        var feedback_owned = owned_feedback != null;
        errdefer if (feedback_owned) mem_utils.free(self.alloc, owned_feedback.?);

        self.mutex.lockUncancelable(io_mod.getIo());
        const index = self.find(request_id) orelse {
            self.mutex.unlock(io_mod.getIo());
            return error.RequestNotFound;
        };
        const binding = &self.bindings.items[index];
        if (!std.mem.eql(u8, binding.child_id, child_id)) {
            self.mutex.unlock(io_mod.getIo());
            return error.WrongChild;
        }
        if (binding.request.view().root_turn_id != root_turn_id or !std.mem.eql(u8, binding.work_id, work_id)) {
            self.mutex.unlock(io_mod.getIo());
            return error.StaleRequest;
        }
        if (!binding.worker.pin(root_turn_id, child_id, work_id)) {
            var removed = self.bindings.orderedRemove(index);
            self.pending_revision +|= 1;
            self.mutex.unlock(io_mod.getIo());
            self.notifyChanged();
            defer removed.deinit(self.alloc);
            if (feedback_owned) {
                mem_utils.free(self.alloc, owned_feedback.?);
                feedback_owned = false;
            }
            return .rejected;
        }
        var removed = self.bindings.orderedRemove(index);
        self.pending_revision +|= 1;
        self.mutex.unlock(io_mod.getIo());
        self.notifyChanged();
        defer removed.deinit(self.alloc);
        defer removed.worker.release();

        const submission = removed.worker.submit(
            removed.worker_request_id,
            permission_request.OwnedPermissionResponse.init(
                self.alloc,
                decision,
                owned_feedback,
            ),
            .{ .context = self, .commit_fn = commitNoop },
        ) catch |err| {
            feedback_owned = false;
            removed.worker.cancel();
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.PermissionCapacityExceeded => error.CapacityExceeded,
                error.PermissionCommitFailed => error.CommitFailed,
            };
        };
        feedback_owned = false;
        if (submission != .accepted) return .rejected;
        return .accepted;
    }

    pub fn invalidateWork(
        self: *Registry,
        root_turn_id: u64,
        child_id: []const u8,
        work_id: []const u8,
    ) Error!usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var changed: usize = 0;
        var index = self.bindings.items.len;
        while (index > 0) {
            index -= 1;
            const binding = &self.bindings.items[index];
            if (binding.request.view().root_turn_id != root_turn_id or !std.mem.eql(u8, binding.child_id, child_id) or !std.mem.eql(u8, binding.work_id, work_id)) continue;
            var removed = self.bindings.orderedRemove(index);
            removed.worker.cancel();
            removed.deinit(self.alloc);
            changed += 1;
        }
        if (changed > 0) {
            self.pending_revision +|= 1;
            self.notifyChanged();
        }
        return changed;
    }

    pub fn deinit(self: *Registry) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        for (self.bindings.items) |*binding| {
            binding.worker.cancel();
            binding.deinit(self.alloc);
        }
        self.bindings.deinit(self.alloc);
        self.mutex.unlock(io_mod.getIo());
        self.* = undefined;
    }

    fn find(self: *Registry, request_id: []const u8) ?usize {
        for (self.bindings.items, 0..) |binding, index| {
            if (std.mem.eql(u8, binding.request_id, request_id)) return index;
        }
        return null;
    }

    fn commitNoop(_: *anyopaque) error{
        OutOfMemory,
        PermissionCapacityExceeded,
        PermissionCommitFailed,
    }!void {}
};

pub fn preparedRequestFingerprint(
    request: permission_request.PermissionRequest,
) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("reirin.subagent.approval.v1\x00");
    hashString(&hash, request.label);
    hashOptional(&hash, request.explanation);
    hashOptional(&hash, request.tool_arguments_preview);
    hashOptional(&hash, request.command);
    var result: [32]u8 = undefined;
    hash.final(&result);
    return result;
}

pub fn stableApprovalId(
    child_id: []const u8,
    work_id: []const u8,
    prepared: [32]u8,
) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("reirin.subagent.approval-id.v1\x00");
    hashString(&hash, child_id);
    hashString(&hash, work_id);
    hash.update(&prepared);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

fn hashOptional(hash: *std.crypto.hash.sha2.Sha256, value: ?[]const u8) void {
    if (value) |text| hashString(hash, text) else hash.update("none\x00");
}
