//! Lifecycle shared by the one-shot feature jobs (Plan, comic, retro,
//! review). The owning collector freezes a job's inputs, starts
//! it once, and a single worker thread runs `perform`. The worker publishes
//! `done` with release ordering after every result field is written, so an
//! observer that acquires `done` may read them, then calls the owner's `wake`.
//! The owner joins before freeing the job; `join` is idempotent and safe from
//! whichever side owns the job. Feature work, result adoption and persistence
//! stay with the feature.
//!
//! A job type embeds `life: Lifecycle` and `failure: ?[]const u8`.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");

pub const Lifecycle = struct {
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// Owner-supplied notification; hosted workers never touch the UI wake.
    wake: ?*const fn () void = null,

    /// Acquire-loads `done`: results are readable once this returns true and
    /// the thread has been joined.
    pub fn finished(self: *const Lifecycle) bool {
        return self.done.load(.acquire);
    }

    /// True after the worker finished; the thread is joined, so the owner may
    /// read results and adopt or free them.
    pub fn collect(self: *Lifecycle) bool {
        if (!self.finished()) return false;
        self.join();
        return true;
    }

    pub fn join(self: *Lifecycle) void {
        if (comptime builtin.single_threaded) return;
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
    }

    pub fn cancelled(self: *const Lifecycle) bool {
        return self.cancel.load(.acquire);
    }

    /// True only for the call that raised the flag.
    pub fn requestCancel(self: *Lifecycle) bool {
        return !self.cancel.swap(true, .acq_rel);
    }

    pub fn forceCancel(self: *Lifecycle) void {
        self.cancel.store(true, .release);
    }
};

/// Worker body. An error from `perform` becomes `failure` unless the job
/// already recorded a more specific detail.
pub fn execute(comptime Job: type, job: *Job, comptime perform: anytype) void {
    perform(job) catch |err| {
        if (job.failure == null) job.failure = @errorName(err);
    };
    job.life.done.store(true, .release);
    if (job.life.wake) |notify| notify();
}

pub fn start(comptime Job: type, job: *Job, comptime perform: anytype) !void {
    const Worker = struct {
        fn main(owned: *Job) void {
            execute(Job, owned, perform);
        }
    };
    job.life.thread = try io_mod.spawnThread(.{}, Worker.main, .{job});
}

test "feature job records worker errors without replacing a recorded failure detail" {
    const Mode = enum { succeed, bare_error, detailed_error };
    const Job = struct {
        life: Lifecycle = .{},
        failure: ?[]const u8 = null,
        mode: Mode,
        value: u32 = 0,

        fn perform(self: *@This()) !void {
            self.value = 7;
            switch (self.mode) {
                .succeed => {},
                .bare_error => return error.ProviderRejected,
                .detailed_error => {
                    self.failure = "provider detail";
                    return error.ProviderRejected;
                },
            }
        }
    };
    for ([_]struct { mode: Mode, failure: ?[]const u8 }{
        .{ .mode = .succeed, .failure = null },
        .{ .mode = .bare_error, .failure = "ProviderRejected" },
        .{ .mode = .detailed_error, .failure = "provider detail" },
    }) |case| {
        var job: Job = .{ .mode = case.mode };
        try std.testing.expect(!job.life.collect());
        try start(Job, &job, Job.perform);
        try std.testing.expect(job.life.thread != null);
        job.life.join();
        try std.testing.expect(job.life.thread == null);
        try std.testing.expect(job.life.collect());
        try std.testing.expectEqual(@as(u32, 7), job.value);
        try std.testing.expectEqualDeep(case.failure, job.failure);
    }
}
