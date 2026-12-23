const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const io_mod = @import("../shared/io.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const generation_fact_codec = @import("generation_fact_codec.zig");
const usage_report = @import("usage_report.zig");
const test_tier = @import("test_tier");

const Allocator = std.mem.Allocator;
const usage_file = profile_paths.usage_file_name;
const usage_lock_file = "usage.lock";
const lock_deadline_ms: u64 = 2000;
const max_file_bytes: usize = 32 * 1024 * 1024;
const max_record_bytes: usize = 16 * 1024;
const max_records: usize = 200_000;
const compaction_threshold_bytes: u64 = 8 * 1024 * 1024;
const retention_ms: i64 = std.time.ms_per_day * 35;
const compaction_slack_ms: i64 = std.time.ms_per_day;
const private_dir_permissions = io_mod.private_dir_permissions;
const private_file_permissions = io_mod.private_file_permissions;

pub const AppendOutcome = enum {
    appended,
    duplicate,
    conflict,
};

pub const Loaded = struct {
    coverage_started_at_ms: ?i64,
    facts: []usage_report.GenerationFact,
    pending: []usage_report.PendingMarker,
    incidents: []usage_report.Incident,
    record_count: usize,

    pub fn deinit(self: *Loaded, alloc: Allocator) void {
        for (self.facts) |*fact| fact.deinit(alloc);
        mem_utils.free(alloc, self.facts);
        for (self.pending) |*marker| marker.deinit(alloc);
        mem_utils.free(alloc, self.pending);
        mem_utils.free(alloc, self.incidents);
        self.* = undefined;
    }
};

const ParsedRecord = union(enum) {
    coverage: i64,
    generation: usage_report.GenerationFact,
    pending: usage_report.PendingMarker,
    incident: usage_report.Incident,

    fn deinit(self: *ParsedRecord, alloc: Allocator) void {
        switch (self.*) {
            .generation => |*fact| fact.deinit(alloc),
            .pending => |*marker| marker.deinit(alloc),
            .coverage, .incident => {},
        }
        self.* = undefined;
    }
};

const AppendDecision = struct {
    outcome: AppendOutcome,
    write: bool,
};

const VariantIndexes = struct {
    first: usize,
    second: ?usize = null,
};

/// Hard bound on incident records kept in the ledger file. Incidents mark
/// coverage gaps; an unbounded flood of them adds parse cost to every append
/// without adding signal.
const max_file_incidents: usize = 4096;

/// Suffix bytes ending at the indexed boundary, used to detect a foreign
/// replace (compaction or tail repair from another process) that kept or grew
/// the file length.
const tail_sample_bytes: usize = 32;

/// One durable parse of the usage ledger, kept across appends so steady-state
/// publication reads only the bytes appended since the last boundary instead
/// of re-parsing the whole file.
const RecordIndex = struct {
    coverage_started_at_ms: ?i64 = null,
    facts: std.ArrayList(usage_report.GenerationFact) = .empty,
    pending: std.ArrayList(usage_report.PendingMarker) = .empty,
    incidents: std.ArrayList(usage_report.Incident) = .empty,
    fact_indexes: std.StringHashMapUnmanaged(VariantIndexes) = .empty,
    pending_indexes: std.StringHashMapUnmanaged(VariantIndexes) = .empty,
    record_count: usize = 0,
    /// Offset just past the last absorbed byte. Appends are whole lines, so
    /// this always points at the start of a line.
    boundary: u64 = 0,
    tail_sample: [tail_sample_bytes]u8 = undefined,
    tail_sample_len: usize = 0,

    fn deinit(self: *RecordIndex, alloc: Allocator) void {
        for (self.facts.items) |*fact| fact.deinit(alloc);
        self.facts.deinit(alloc);
        for (self.pending.items) |*marker| marker.deinit(alloc);
        self.pending.deinit(alloc);
        self.incidents.deinit(alloc);
        self.fact_indexes.deinit(alloc);
        self.pending_indexes.deinit(alloc);
        self.* = undefined;
    }

    /// Moves the record lists into a caller-owned Loaded for one-shot reads.
    fn toLoaded(self: *RecordIndex, alloc: Allocator) !Loaded {
        var built: Loaded = .{
            .coverage_started_at_ms = null,
            .facts = &.{},
            .pending = &.{},
            .incidents = &.{},
            .record_count = 0,
        };
        errdefer built.deinit(alloc);
        built.coverage_started_at_ms = self.coverage_started_at_ms;
        built.facts = try self.facts.toOwnedSlice(alloc);
        built.pending = try self.pending.toOwnedSlice(alloc);
        built.incidents = try self.incidents.toOwnedSlice(alloc);
        built.record_count = self.record_count;
        return built;
    }

    fn captureTailSample(self: *RecordIndex, bytes: []const u8) void {
        const n = @min(tail_sample_bytes, bytes.len);
        @memcpy(self.tail_sample[0..n], bytes[bytes.len - n ..]);
        self.tail_sample_len = n;
    }
};

fn absorbRecord(index: *RecordIndex, alloc: Allocator, record: ParsedRecord) !void {
    switch (record) {
        .coverage => |started_at_ms| {
            if (index.coverage_started_at_ms) |existing| {
                if (existing != started_at_ms) return error.InvalidUsageStore;
            } else {
                index.coverage_started_at_ms = started_at_ms;
            }
        },
        .generation => |fact| {
            if (index.coverage_started_at_ms == null) return error.InvalidUsageStore;
            if (index.fact_indexes.getPtr(fact.id)) |indexes| {
                if (usage_report.GenerationFact.eql(
                    index.facts.items[indexes.first],
                    fact,
                ) or (indexes.second != null and
                    usage_report.GenerationFact.eql(
                        index.facts.items[indexes.second.?],
                        fact,
                    )))
                {
                    return;
                }
                if (indexes.second == null) {
                    var owned = try fact.dupe(alloc);
                    index.facts.append(alloc, owned) catch |err| {
                        owned.deinit(alloc);
                        return err;
                    };
                    indexes.second = index.facts.items.len - 1;
                }
            } else {
                var owned = try fact.dupe(alloc);
                index.facts.append(alloc, owned) catch |err| {
                    owned.deinit(alloc);
                    return err;
                };
                try index.fact_indexes.put(
                    alloc,
                    index.facts.items[index.facts.items.len - 1].id,
                    .{ .first = index.facts.items.len - 1 },
                );
            }
        },
        .pending => |marker| {
            if (index.coverage_started_at_ms == null) return error.InvalidUsageStore;
            if (index.pending_indexes.getPtr(marker.id)) |indexes| {
                if (usage_report.PendingMarker.eql(
                    index.pending.items[indexes.first],
                    marker,
                ) or (indexes.second != null and
                    usage_report.PendingMarker.eql(
                        index.pending.items[indexes.second.?],
                        marker,
                    )))
                {
                    return;
                }
                if (indexes.second == null) {
                    var owned = try marker.dupe(alloc);
                    index.pending.append(alloc, owned) catch |err| {
                        owned.deinit(alloc);
                        return err;
                    };
                    indexes.second = index.pending.items.len - 1;
                    try index.incidents.append(alloc, .{
                        .occurred_at_ms = marker.observed_at_ms,
                        .completeness = .incomplete,
                        .feature_origin = marker.feature_origin,
                    });
                    const previous_origin = index.pending.items[indexes.first].feature_origin;
                    if (previous_origin != marker.feature_origin) {
                        try index.incidents.append(alloc, .{
                            .occurred_at_ms = marker.observed_at_ms,
                            .completeness = .incomplete,
                            .feature_origin = previous_origin,
                        });
                    }
                }
            } else {
                var owned = try marker.dupe(alloc);
                index.pending.append(alloc, owned) catch |err| {
                    owned.deinit(alloc);
                    return err;
                };
                try index.pending_indexes.put(
                    alloc,
                    index.pending.items[index.pending.items.len - 1].id,
                    .{ .first = index.pending.items.len - 1 },
                );
            }
        },
        .incident => |incident| try index.incidents.append(alloc, incident),
    }
}

fn absorbBytes(index: *RecordIndex, alloc: Allocator, bytes: []const u8) !void {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        index.record_count += 1;
        if (index.record_count > max_records or line.len > max_record_bytes) {
            return error.UsageCapacityExceeded;
        }
        var record = try parseRecord(alloc, line);
        defer record.deinit(alloc);
        try absorbRecord(index, alloc, record);
    }
}

fn verifyTailSample(index: *const RecordIndex, file: std.Io.File) bool {
    if (index.tail_sample_len == 0) return false;
    var buf: [tail_sample_bytes]u8 = undefined;
    const start = index.boundary - index.tail_sample_len;
    const count = file.readPositionalAll(io_mod.getIo(), buf[0..index.tail_sample_len], start) catch |err| {
        telemetry.log(.warn, "session", .{}, "usage profile tail verification failed err={s}", .{@errorName(err)});
        return false;
    };
    if (count != index.tail_sample_len) return false;
    return std.mem.eql(u8, buf[0..index.tail_sample_len], index.tail_sample[0..index.tail_sample_len]);
}

const TailBoundary = struct {
    length: u64,
    incomplete: bool,
};

pub const Store = struct {
    home_path: []u8,
    durable_home: ?io_mod.VerifiedDir = null,
    lock_ops: io_mod.LockOps = .{},
    clock_ms: *const fn () i64 = io_mod.milliTimestamp,
    index: ?RecordIndex = null,
    /// Owns every allocation in `index`. Per-call allocators only back
    /// temporaries: allocator identity cannot be compared across calls
    /// because `std.heap.c_allocator.ptr` is undefined.
    index_alloc: Allocator,
    lock_abandoned: std.atomic.Value(bool) = .init(false),

    pub fn initFromHome(alloc: Allocator, home_path: []const u8) !Store {
        const owned_home = try mem_utils.dupe(alloc, home_path);
        errdefer mem_utils.free(alloc, owned_home);
        return .{
            .home_path = owned_home,
            .durable_home = try openExistingDurableHome(home_path),
            .index_alloc = alloc,
        };
    }

    pub fn deinit(self: *Store, alloc: Allocator) void {
        self.invalidateIndex();
        if (self.durable_home) |*dir| dir.close();
        mem_utils.free(alloc, self.home_path);
        self.* = undefined;
    }

    fn appendFact(
        self: *Store,
        alloc: Allocator,
        fact: usage_report.GenerationFact,
    ) !AppendOutcome {
        return self.appendEvent(alloc, .{ .generation = fact });
    }

    pub fn appendEvent(
        self: *Store,
        alloc: Allocator,
        event: usage_report.ProfileEvent,
    ) !AppendOutcome {
        try validateEvent(event);
        const event_line = try serializeEvent(alloc, event);
        defer mem_utils.free(alloc, event_line);
        if (event_line.len > max_record_bytes) return error.UsageRecordTooLarge;

        try self.ensureWritable();
        var lock = self.acquireLock() catch |err| switch (err) {
            error.LockBusy => return error.UsageLockBusy,
            error.LockUnsupported => return error.UsageLockUnsupported,
            error.Cancelled => return error.UsageLockAbandoned,
            else => return err,
        };
        defer lock.release();

        var file: ?std.Io.File = (try self.openUsage(true, true)).?;
        defer if (file) |open_file| open_file.close(io_mod.getIo());
        const tail = try inspectTail(file.?);
        const has_incomplete_tail = tail.incomplete;
        var boundary = tail.length;
        const index = try self.ensureIndex(alloc, file.?, boundary);

        const decision = classifyEvent(index, event);

        const now_ms = @max(self.clock_ms(), 0);
        var append_bytes: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&append_bytes);
        var append_record_count: usize = 0;
        if (index.coverage_started_at_ms == null) {
            try writeCoverage(&append_bytes.writer, now_ms);
            append_record_count += 1;
        }
        if (has_incomplete_tail) {
            try writeIncident(&append_bytes.writer, .{
                .occurred_at_ms = now_ms,
                .completeness = .incomplete,
            });
            append_record_count += 1;
        }
        if (decision.write) {
            try append_bytes.writer.writeAll(event_line);
            append_record_count += 1;
        }
        if (append_bytes.written().len == 0) return decision.outcome;

        var next_length = std.math.add(
            u64,
            boundary,
            std.math.cast(u64, append_bytes.written().len) orelse
                return error.UsageCapacityExceeded,
        ) catch return error.UsageCapacityExceeded;
        var compacted_before_append = false;
        var append_committed = false;
        var base_record_count = index.record_count;
        if (shouldCompactBeforeAppend(
            next_length,
            base_record_count,
            append_record_count,
            index,
            now_ms,
        )) {
            compacted_before_append = true;
            base_record_count = retainedRecordCount(index, now_ms);
            if (has_incomplete_tail) {
                var replacement: std.Io.Writer.Allocating = .init(alloc);
                defer mem_utils.deinitWriter(&replacement);
                try writeRetainedRecords(&replacement.writer, index, now_ms);
                try replacement.writer.writeAll(append_bytes.written());
                next_length = std.math.cast(u64, replacement.written().len) orelse
                    return error.UsageCapacityExceeded;
                if (next_length > max_file_bytes) return error.UsageCapacityExceeded;
                _ = try checkedRecordCount(base_record_count, append_record_count);
                try self.replaceUsageLocked(alloc, replacement.written());
                file.?.close(io_mod.getIo());
                file = null;
                append_committed = true;
            } else {
                file.?.close(io_mod.getIo());
                file = null;
                try self.compactLocked(alloc, now_ms);
                file = (try self.openUsage(true, false)) orelse
                    return error.UsageReadFailed;
                boundary = try file.?.length(io_mod.getIo());
                next_length = std.math.add(
                    u64,
                    boundary,
                    std.math.cast(u64, append_bytes.written().len) orelse
                        return error.UsageCapacityExceeded,
                ) catch return error.UsageCapacityExceeded;
            }
        }
        if (next_length > max_file_bytes) return error.UsageCapacityExceeded;
        _ = try checkedRecordCount(base_record_count, append_record_count);
        if (!append_committed) {
            if (has_incomplete_tail) {
                var replacement: std.Io.Writer.Allocating = .init(alloc);
                defer mem_utils.deinitWriter(&replacement);
                try copyFilePrefix(
                    &replacement.writer,
                    file.?,
                    boundary,
                );
                try replacement.writer.writeAll(append_bytes.written());
                try self.replaceUsageLocked(alloc, replacement.written());
                file.?.close(io_mod.getIo());
                file = null;
            } else {
                try file.?.writePositionalAll(io_mod.getIo(), append_bytes.written(), boundary);
                io_mod.syncFile(file.?) catch return error.UsageWriteFailed;
            }
        }

        const compact_after = shouldCompactAfterAppend(
            next_length,
            index,
            eventTimestamp(event),
            now_ms,
            compacted_before_append,
        );
        self.noteAppendedRecords(append_bytes.written(), next_length, compacted_before_append);
        if (compact_after) {
            if (file) |open_file| {
                open_file.close(io_mod.getIo());
                file = null;
            }
            try self.compactLocked(alloc, now_ms);
            self.invalidateIndex();
        }
        return decision.outcome;
    }

    /// Rebuilds or incrementally extends the resident parse of the ledger so an
    /// append pays for new bytes only. The store lock is already held by the
    /// caller; other processes may have appended since our last boundary.
    fn ensureIndex(
        self: *Store,
        alloc: Allocator,
        file: std.Io.File,
        boundary: u64,
    ) !*RecordIndex {
        if (self.index) |*index| {
            if (boundary == index.boundary and verifyTailSample(index, file)) return index;
            if (boundary > index.boundary and self.tryAbsorbTail(alloc, index, file, boundary)) {
                return index;
            }
            self.invalidateIndex();
        }
        if (boundary > max_file_bytes) return error.UsageCapacityExceeded;
        var fresh: RecordIndex = .{};
        errdefer fresh.deinit(self.index_alloc);
        if (boundary > 0) {
            const byte_len = std.math.cast(usize, boundary) orelse
                return error.UsageCapacityExceeded;
            const bytes = try alloc.alloc(u8, byte_len);
            defer mem_utils.free(alloc, bytes);
            const read_count = try file.readPositionalAll(io_mod.getIo(), bytes, 0);
            if (read_count != byte_len) return error.UsageReadFailed;
            if (bytes[bytes.len - 1] != '\n') return error.UsageStoreIncomplete;
            try absorbBytes(&fresh, self.index_alloc, bytes);
            fresh.boundary = boundary;
            fresh.captureTailSample(bytes);
        }
        self.index = fresh;
        return &self.index.?;
    }

    fn tryAbsorbTail(
        self: *Store,
        alloc: Allocator,
        index: *RecordIndex,
        file: std.Io.File,
        boundary: u64,
    ) bool {
        if (boundary - index.boundary > max_file_bytes) return false;
        if (!verifyTailSample(index, file)) return false;
        const start = index.boundary;
        const tail_len: usize = @intCast(boundary - start);
        const bytes = alloc.alloc(u8, tail_len) catch |err| {
            telemetry.log(.warn, "session", .{}, "usage profile tail allocation failed err={s}", .{@errorName(err)});
            return false;
        };
        defer mem_utils.free(alloc, bytes);
        const read_count = file.readPositionalAll(io_mod.getIo(), bytes, start) catch |err| {
            telemetry.log(.warn, "session", .{}, "usage profile tail read failed err={s}", .{@errorName(err)});
            return false;
        };
        if (read_count != tail_len) return false;
        if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') return false;
        absorbBytes(index, self.index_alloc, bytes) catch |err| {
            telemetry.log(.warn, "session", .{}, "usage profile tail indexing failed err={s}", .{@errorName(err)});
            return false;
        };
        index.boundary = boundary;
        index.captureTailSample(bytes);
        return true;
    }

    /// After a committed append the index tracks the file by absorbing the
    /// lines we wrote; a compaction replaced the content instead.
    fn noteAppendedRecords(
        self: *Store,
        written: []const u8,
        final_length: u64,
        content_replaced: bool,
    ) void {
        if (content_replaced) {
            self.invalidateIndex();
            return;
        }
        const index = &(self.index orelse return);
        absorbBytes(index, self.index_alloc, written) catch |err| {
            telemetry.log(.warn, "session", .{}, "usage profile append indexing failed err={s}", .{@errorName(err)});
            self.invalidateIndex();
            return;
        };
        index.boundary = final_length;
        index.captureTailSample(written);
    }

    fn invalidateIndex(self: *Store) void {
        if (self.index) |*index| index.deinit(self.index_alloc);
        self.index = null;
    }

    /// Loads one stable read-only boundary without creating profile state.
    pub fn load(self: *Store, alloc: Allocator) !Loaded {
        if (self.durable_home == null) {
            self.durable_home = try openExistingDurableHome(self.home_path);
        }
        try self.validateReadable();
        while (true) {
            const existing_lock = self.acquireExistingLock() catch |err| switch (err) {
                error.LockBusy => return error.UsageLockBusy,
                error.LockUnsupported => return error.UsageLockUnsupported,
                else => return err,
            };
            if (existing_lock) |held| {
                var lock = held;
                defer lock.release();
                return self.loadUnlocked(alloc);
            }

            var loaded = try self.loadUnlocked(alloc);
            if (!try self.lockFileExists()) return loaded;
            loaded.deinit(alloc);
        }
    }

    fn loadUnlocked(self: *Store, alloc: Allocator) !Loaded {
        var file = (try self.openUsage(false, false)) orelse return .{
            .coverage_started_at_ms = null,
            .facts = try alloc.alloc(usage_report.GenerationFact, 0),
            .pending = try alloc.alloc(usage_report.PendingMarker, 0),
            .incidents = try alloc.alloc(usage_report.Incident, 0),
            .record_count = 0,
        };
        defer file.close(io_mod.getIo());
        const boundary = try file.length(io_mod.getIo());
        return self.loadFromFile(alloc, file, boundary);
    }

    fn validateReadable(self: *Store) !void {
        const durable_home = self.durable_home orelse return;
        const stat = try durable_home.dir.stat(io_mod.getIo());
        if (stat.kind != .directory) return error.DurablePathUnsafe;
        if ((@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o700)) {
            return error.PrivateStatePermissionsUnsupported;
        }
    }

    fn ensureWritable(self: *Store) !void {
        if (self.durable_home == null) {
            const zio = io_mod.getIo();
            var home = io_mod.VerifiedDir{
                .dir = std.Io.Dir.openDirAbsolute(zio, self.home_path, .{
                    .iterate = true,
                }) catch return error.DurableLayoutFailed,
            };
            defer home.close();
            self.durable_home = io_mod.openOrCreateVerifiedPrivateDir(
                &home,
                profile_paths.root_dir_name,
            ) catch |err| switch (err) {
                error.PrivateStatePermissionsUnsupported, error.DurablePathUnsafe => return err,
                else => return error.DurableLayoutFailed,
            };
        }
        self.durable_home.?.dir.setPermissions(
            io_mod.getIo(),
            private_dir_permissions,
        ) catch return error.PrivateStatePermissionsUnsupported;
        const stat = try self.durable_home.?.dir.stat(io_mod.getIo());
        if (stat.kind != .directory) return error.DurablePathUnsafe;
        if ((@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o700)) {
            return error.PrivateStatePermissionsUnsupported;
        }
    }

    fn acquireLock(self: *Store) !io_mod.TimedAdvisoryLock {
        return io_mod.acquireTimedAdvisoryLockCancellableWithOps(
            &self.durable_home.?,
            usage_lock_file,
            lock_deadline_ms,
            &self.lock_abandoned,
            self.lock_ops,
        );
    }

    /// Stops acquiring the profile-wide ledger lock and ends a wait that is
    /// already in progress. Unpublished usage stays in the session state and
    /// the usage recovery registry.
    pub fn abandonLock(self: *Store) void {
        self.lock_abandoned.store(true, .release);
    }

    fn acquireExistingLock(self: *Store) !?io_mod.TimedAdvisoryLock {
        const durable_home = self.durable_home orelse return null;
        const zio = io_mod.getIo();
        const file = durable_home.dir.openFile(zio, usage_lock_file, .{
            .mode = .read_write,
            .allow_directory = false,
            .follow_symlinks = false,
            .resolve_beneath = true,
        }) catch |err| switch (err) {
            error.FileNotFound => return null,
            error.SymLinkLoop, error.IsDir, error.NotDir => return error.DurablePathUnsafe,
            else => return err,
        };
        errdefer file.close(zio);
        const stat = try file.stat(zio);
        if (stat.kind != .file or stat.nlink != 1) {
            return error.DurablePathUnsafe;
        }
        if ((@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o600)) {
            return error.PrivateStatePermissionsUnsupported;
        }

        const started = self.lock_ops.now_ms(self.lock_ops.ctx);
        const deadline = started + @as(i64, @intCast(lock_deadline_ms));
        while (true) {
            const locked = self.lock_ops.try_lock(
                self.lock_ops.ctx,
                file,
            ) catch |err| switch (err) {
                error.FileLocksUnsupported => return error.LockUnsupported,
                else => return err,
            };
            if (locked) return .{ .file = file };
            if (self.lock_ops.now_ms(self.lock_ops.ctx) >= deadline) {
                return error.LockBusy;
            }
            try self.lock_ops.sleep_ms(
                self.lock_ops.ctx,
                @min(@as(u64, 10), lock_deadline_ms),
            );
        }
    }

    fn lockFileExists(self: *Store) !bool {
        const durable_home = self.durable_home orelse return false;
        const stat = durable_home.dir.statFile(io_mod.getIo(), usage_lock_file, .{
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return false,
            error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
            else => return err,
        };
        if (stat.kind != .file or stat.nlink != 1) {
            return error.DurablePathUnsafe;
        }
        if ((@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o600)) {
            return error.PrivateStatePermissionsUnsupported;
        }
        return true;
    }

    fn openUsage(
        self: *Store,
        writable: bool,
        create: bool,
    ) !?std.Io.File {
        if (self.durable_home == null) return null;
        const zio = io_mod.getIo();
        var created = false;
        var file = openExistingUsageFile(
            self.durable_home.?.dir,
            if (writable) .read_write else .read_only,
        ) catch |err| switch (err) {
            error.FileNotFound => create_file: {
                if (!create) return null;
                const new_file = self.durable_home.?.dir.createFile(zio, usage_file, .{
                    .read = true,
                    .truncate = false,
                    .exclusive = true,
                    .permissions = private_file_permissions,
                    .resolve_beneath = true,
                }) catch |create_err| switch (create_err) {
                    error.PathAlreadyExists => return self.openUsage(writable, false),
                    else => return create_err,
                };
                created = true;
                break :create_file new_file;
            },
            error.SymLinkLoop, error.IsDir, error.NotDir => return error.DurablePathUnsafe,
            else => return err,
        };
        errdefer file.close(zio);

        const initial = try file.stat(zio);
        try io_mod.verifyOpenedRegularFile(
            initial,
            if (writable) .read_write else .read_only,
        );
        if (writable) {
            file.setPermissions(zio, private_file_permissions) catch
                return error.PrivateStatePermissionsUnsupported;
        }
        const verified = if (writable) try file.stat(zio) else initial;
        if ((@import("builtin").os.tag != .windows and verified.permissions.toMode() & 0o777 != 0o600)) {
            return error.PrivateStatePermissionsUnsupported;
        }
        if (created) {
            io_mod.syncVerifiedDir(self.durable_home.?.dir) catch
                return error.DurableLayoutFailed;
        }
        return file;
    }

    fn loadFromFile(
        self: *Store,
        alloc: Allocator,
        file: std.Io.File,
        boundary: u64,
    ) !Loaded {
        _ = self;
        if (boundary > max_file_bytes) return error.UsageCapacityExceeded;
        if (boundary == 0) {
            return .{
                .coverage_started_at_ms = null,
                .facts = try alloc.alloc(usage_report.GenerationFact, 0),
                .pending = try alloc.alloc(usage_report.PendingMarker, 0),
                .incidents = try alloc.alloc(usage_report.Incident, 0),
                .record_count = 0,
            };
        }
        const byte_len = std.math.cast(usize, boundary) orelse
            return error.UsageCapacityExceeded;
        const bytes = try alloc.alloc(u8, byte_len);
        defer mem_utils.free(alloc, bytes);
        const read_count = try file.readPositionalAll(io_mod.getIo(), bytes, 0);
        if (read_count != byte_len) return error.UsageReadFailed;
        if (bytes[bytes.len - 1] != '\n') return error.UsageStoreIncomplete;

        var index: RecordIndex = .{};
        defer index.deinit(alloc);
        try absorbBytes(&index, alloc, bytes);
        return index.toLoaded(alloc);
    }

    fn compactLocked(self: *Store, alloc: Allocator, now_ms: i64) !void {
        var file = (try self.openUsage(false, false)) orelse return;
        defer file.close(io_mod.getIo());
        const boundary = try file.length(io_mod.getIo());
        const index = try self.ensureIndex(alloc, file, boundary);

        var replacement: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&replacement);
        try writeRetainedRecords(&replacement.writer, index, now_ms);
        try self.replaceUsageLocked(alloc, replacement.written());
    }

    fn replaceUsageLocked(
        self: *Store,
        alloc: Allocator,
        contents: []const u8,
    ) !void {
        io_mod.durableReplaceVerified(
            alloc,
            &self.durable_home.?,
            usage_file,
            contents,
        ) catch |err| switch (err) {
            error.DurableReplacePostRenameFailed => return error.UsageCommitIndeterminate,
            error.DurableReplacePreRenameFailed => return error.UsageWriteFailed,
            else => return err,
        };
    }
};

fn openExistingUsageFile(
    dir: std.Io.Dir,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) !std.Io.File {
    return io_mod.openExistingRegularFile(dir, usage_file, mode) catch |err| switch (err) {
        error.FileControlFailed => error.UsageReadFailed,
        else => err,
    };
}

fn openExistingDurableHome(home_path: []const u8) !?io_mod.VerifiedDir {
    const zio = io_mod.getIo();
    var home = try std.Io.Dir.openDirAbsolute(zio, home_path, .{ .iterate = true });
    defer home.close(zio);

    if (home.openDir(zio, profile_paths.root_dir_name, .{
        .iterate = true,
        .follow_symlinks = false,
    })) |dir| {
        errdefer dir.close(zio);
        const stat = try dir.stat(zio);
        if (stat.kind != .directory) return error.DurablePathUnsafe;
        return .{ .dir = dir };
    } else |err| switch (err) {
        error.FileNotFound => return null,
        error.NotDir, error.SymLinkLoop => return error.DurablePathUnsafe,
        else => return err,
    }
}

fn retentionCutoff(now_ms: i64) i64 {
    return std.math.sub(i64, now_ms, retention_ms) catch 0;
}

fn hasExpiredRecords(index: *const RecordIndex, now_ms: i64) bool {
    const cutoff_ms = retentionCutoff(now_ms);
    for (index.facts.items) |fact| {
        if (fact.created_at_ms < cutoff_ms) return true;
    }
    for (index.pending.items) |marker| {
        if (marker.observed_at_ms < cutoff_ms or pendingResolved(index, marker.id)) {
            return true;
        }
    }
    for (index.incidents.items) |incident| {
        if (incident.occurred_at_ms < cutoff_ms) return true;
    }
    return false;
}

/// Age-only expiry for the after-append check. A resolved pending marker is
/// redundant, but it is a ~100 byte line; rewriting the whole ledger to drop it
/// right after every turn would cost far more than keeping it until genuinely
/// aged records accumulate. Records age past retention continuously, so the
/// check waits for `compaction_slack_ms` of aged records; otherwise every
/// append would rewrite the ledger.
fn hasAgedRecords(index: *const RecordIndex, now_ms: i64) bool {
    const cutoff_ms = std.math.sub(i64, retentionCutoff(now_ms), compaction_slack_ms) catch 0;
    for (index.facts.items) |fact| {
        if (fact.created_at_ms < cutoff_ms) return true;
    }
    for (index.pending.items) |marker| {
        if (marker.observed_at_ms < cutoff_ms) return true;
    }
    for (index.incidents.items) |incident| {
        if (incident.occurred_at_ms < cutoff_ms) return true;
    }
    return false;
}

fn pendingResolved(index: *const RecordIndex, id: []const u8) bool {
    return index.fact_indexes.contains(id);
}

fn checkedRecordCount(current: usize, additional: usize) !usize {
    const next = std.math.add(usize, current, additional) catch
        return error.UsageCapacityExceeded;
    if (next > max_records) return error.UsageCapacityExceeded;
    return next;
}

fn exceedsRecordCapacity(current: usize, additional: usize) bool {
    _ = checkedRecordCount(current, additional) catch return true;
    return false;
}

fn retainedRecordCount(index: *const RecordIndex, now_ms: i64) usize {
    const cutoff_ms = retentionCutoff(now_ms);
    var count: usize = @intFromBool(index.coverage_started_at_ms != null);
    for (index.facts.items) |fact| {
        if (fact.created_at_ms >= cutoff_ms) count += 1;
    }
    for (index.pending.items) |marker| {
        if (marker.observed_at_ms >= cutoff_ms and
            !pendingResolved(index, marker.id))
        {
            count += 1;
        }
    }
    for (index.incidents.items) |incident| {
        if (incident.occurred_at_ms >= cutoff_ms) count += 1;
    }
    return count;
}

fn shouldCompactBeforeAppend(
    next_length: u64,
    record_count: usize,
    append_record_count: usize,
    index: *const RecordIndex,
    now_ms: i64,
) bool {
    return (next_length > max_file_bytes or
        exceedsRecordCapacity(record_count, append_record_count)) and
        hasExpiredRecords(index, now_ms);
}

fn shouldCompactAfterAppend(
    next_length: u64,
    index: *const RecordIndex,
    appended_at_ms: i64,
    now_ms: i64,
    compacted_before_append: bool,
) bool {
    return !compacted_before_append and
        next_length > compaction_threshold_bytes and
        (hasAgedRecords(index, now_ms) or
            appended_at_ms < retentionCutoff(now_ms));
}

fn inspectTail(file: std.Io.File) !TailBoundary {
    const length = try file.length(io_mod.getIo());
    if (length == 0) return .{ .length = 0, .incomplete = false };
    var last: [1]u8 = undefined;
    const count = try file.readPositionalAll(io_mod.getIo(), &last, length - 1);
    if (count == 1 and last[0] == '\n') {
        return .{ .length = length, .incomplete = false };
    }

    var cursor = length;
    var buffer: [8192]u8 = undefined;
    while (cursor > 0) {
        const start = cursor - @min(cursor, buffer.len);
        const read_len: usize = @intCast(cursor - start);
        const read_count = try file.readPositionalAll(
            io_mod.getIo(),
            buffer[0..read_len],
            start,
        );
        if (read_count != read_len) return error.UsageWriteFailed;
        if (std.mem.lastIndexOfScalar(u8, buffer[0..read_count], '\n')) |newline| {
            return .{
                .length = start + newline + 1,
                .incomplete = true,
            };
        }
        cursor = start;
    }
    return .{ .length = 0, .incomplete = true };
}

fn copyFilePrefix(
    writer: *std.Io.Writer,
    file: std.Io.File,
    boundary: u64,
) !void {
    var offset: u64 = 0;
    var buffer: [8192]u8 = undefined;
    while (offset < boundary) {
        const remaining = boundary - offset;
        const read_len: usize = @intCast(@min(remaining, buffer.len));
        const read_count = try file.readPositionalAll(
            io_mod.getIo(),
            buffer[0..read_len],
            offset,
        );
        if (read_count != read_len) return error.UsageReadFailed;
        try writer.writeAll(buffer[0..read_count]);
        offset += read_count;
    }
}

fn writeRetainedRecords(
    writer: *std.Io.Writer,
    index: *const RecordIndex,
    now_ms: i64,
) !void {
    const cutoff_ms = retentionCutoff(now_ms);
    if (index.coverage_started_at_ms) |started_at_ms| {
        try writeCoverage(writer, started_at_ms);
    }
    for (index.facts.items) |fact| {
        if (fact.created_at_ms < cutoff_ms) continue;
        try writeGeneration(writer, fact);
    }
    for (index.pending.items) |marker| {
        if (marker.observed_at_ms < cutoff_ms or
            pendingResolved(index, marker.id))
        {
            continue;
        }
        try writePending(writer, marker);
    }
    for (index.incidents.items) |incident| {
        if (incident.occurred_at_ms < cutoff_ms) continue;
        try writeIncident(writer, incident);
    }
}

fn validateEvent(event: usage_report.ProfileEvent) !void {
    switch (event) {
        .generation => |fact| try usage_report.validateFact(fact),
        .pending => |marker| try usage_report.validatePendingMarker(marker),
        .incident => |incident| try usage_report.validateIncident(incident),
    }
}

fn classifyEvent(
    index: *const RecordIndex,
    event: usage_report.ProfileEvent,
) AppendDecision {
    return switch (event) {
        .generation => |fact| classifyGeneration(index, fact),
        .pending => |marker| classifyPending(index, marker),
        .incident => |incident| blk: {
            if (index.incidents.items.len >= max_file_incidents) {
                telemetry.log(.warn, "session", .{}, "usage profile incident dropped reason=cap limit={d}", .{max_file_incidents});
                break :blk .{ .outcome = .duplicate, .write = false };
            }
            for (index.incidents.items) |existing| {
                if (existing.occurred_at_ms == incident.occurred_at_ms and
                    existing.completeness == incident.completeness and
                    existing.feature_origin == incident.feature_origin)
                {
                    break :blk .{ .outcome = .duplicate, .write = false };
                }
            }
            break :blk .{ .outcome = .appended, .write = true };
        },
    };
}

fn classifyGeneration(
    index: *const RecordIndex,
    fact: usage_report.GenerationFact,
) AppendDecision {
    const indexes = index.fact_indexes.get(fact.id) orelse
        return .{ .outcome = .appended, .write = true };
    if (usage_report.GenerationFact.eql(index.facts.items[indexes.first], fact)) {
        return .{ .outcome = .duplicate, .write = false };
    }
    if (indexes.second) |second| {
        if (usage_report.GenerationFact.eql(index.facts.items[second], fact)) {
            return .{ .outcome = .duplicate, .write = false };
        }
        return .{ .outcome = .conflict, .write = false };
    }
    return .{ .outcome = .conflict, .write = true };
}

fn classifyPending(
    index: *const RecordIndex,
    marker: usage_report.PendingMarker,
) AppendDecision {
    const indexes = index.pending_indexes.get(marker.id) orelse
        return .{ .outcome = .appended, .write = true };
    if (usage_report.PendingMarker.eql(index.pending.items[indexes.first], marker)) {
        return .{ .outcome = .duplicate, .write = false };
    }
    if (indexes.second) |second| {
        if (usage_report.PendingMarker.eql(index.pending.items[second], marker)) {
            return .{ .outcome = .duplicate, .write = false };
        }
        return .{ .outcome = .conflict, .write = false };
    }
    return .{ .outcome = .conflict, .write = true };
}

fn eventTimestamp(event: usage_report.ProfileEvent) i64 {
    return switch (event) {
        .generation => |fact| fact.created_at_ms,
        .pending => |marker| marker.observed_at_ms,
        .incident => |incident| incident.occurred_at_ms,
    };
}

fn serializeEvent(
    alloc: Allocator,
    event: usage_report.ProfileEvent,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&writer);
    switch (event) {
        .generation => |fact| try writeGeneration(&writer.writer, fact),
        .pending => |marker| try writePending(&writer.writer, marker),
        .incident => |incident| try writeIncident(&writer.writer, incident),
    }
    return writer.toOwnedSlice();
}

fn writeCoverage(writer: *std.Io.Writer, started_at_ms: i64) !void {
    try writer.print(
        "{{\"schema_version\":1,\"kind\":\"coverage\",\"started_at_ms\":{d}}}\n",
        .{started_at_ms},
    );
}

fn writeGeneration(
    writer: *std.Io.Writer,
    fact: usage_report.GenerationFact,
) !void {
    try writer.writeAll(
        "{\"schema_version\":1,\"kind\":\"generation\",\"fact\":",
    );
    try generation_fact_codec.write(writer, fact);
    try writer.writeAll("}\n");
}

fn writePending(
    writer: *std.Io.Writer,
    marker: usage_report.PendingMarker,
) !void {
    try writer.writeAll("{\"schema_version\":1,\"kind\":\"pending\",\"id\":");
    try std.json.Stringify.value(marker.id, .{}, writer);
    try writer.print(",\"observed_at_ms\":{d}", .{marker.observed_at_ms});
    try generation_fact_codec.writeFeatureOrigin(writer, marker.feature_origin);
    try writer.writeAll("}\n");
}

fn writeIncident(
    writer: *std.Io.Writer,
    incident: usage_report.Incident,
) !void {
    try writer.print(
        "{{\"schema_version\":1,\"kind\":\"incident\",\"occurred_at_ms\":{d},\"completeness\":",
        .{incident.occurred_at_ms},
    );
    try std.json.Stringify.value(@tagName(incident.completeness), .{}, writer);
    try generation_fact_codec.writeFeatureOrigin(writer, incident.feature_origin);
    try writer.writeAll("}\n");
}

fn parseRecord(alloc: Allocator, line: []const u8) !ParsedRecord {
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        alloc,
        line,
        .{ .allocate = .alloc_always, .parse_numbers = false },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidUsageStore,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidUsageStore;
    const schema = try parseU64(parsed.value.object.get("schema_version"));
    const kind_value = parsed.value.object.get("kind") orelse
        return error.InvalidUsageStore;
    if (schema != 1 or kind_value != .string) return error.InvalidUsageStore;

    if (std.mem.eql(u8, kind_value.string, "coverage")) {
        if (parsed.value.object.count() != 3) return error.InvalidUsageStore;
        return .{ .coverage = try parseI64(parsed.value.object.get("started_at_ms")) };
    }
    if (std.mem.eql(u8, kind_value.string, "pending")) {
        if (parsed.value.object.count() != 4 + @as(usize, @intFromBool(parsed.value.object.contains("feature_origin")))) return error.InvalidUsageStore;
        const id_value = parsed.value.object.get("id") orelse
            return error.InvalidUsageStore;
        if (id_value != .string) return error.InvalidUsageStore;
        const id = try mem_utils.dupe(alloc, id_value.string);
        errdefer mem_utils.free(alloc, id);
        const marker = usage_report.PendingMarker{
            .id = id,
            .observed_at_ms = try parseI64(
                parsed.value.object.get("observed_at_ms"),
            ),
            .feature_origin = generation_fact_codec.parseFeatureOrigin(parsed.value.object.get("feature_origin")) catch return error.InvalidUsageStore,
        };
        usage_report.validatePendingMarker(marker) catch
            return error.InvalidUsageStore;
        return .{ .pending = marker };
    }
    if (std.mem.eql(u8, kind_value.string, "incident")) {
        if (parsed.value.object.count() != 4 + @as(usize, @intFromBool(parsed.value.object.contains("feature_origin")))) return error.InvalidUsageStore;
        const completeness_value = parsed.value.object.get("completeness") orelse
            return error.InvalidUsageStore;
        if (completeness_value != .string) return error.InvalidUsageStore;
        const completeness = std.meta.stringToEnum(
            usage_report.Completeness,
            completeness_value.string,
        ) orelse return error.InvalidUsageStore;
        if (completeness != .pending and completeness != .incomplete) {
            return error.InvalidUsageStore;
        }
        return .{ .incident = .{
            .occurred_at_ms = try parseI64(parsed.value.object.get("occurred_at_ms")),
            .completeness = completeness,
            .feature_origin = generation_fact_codec.parseFeatureOrigin(parsed.value.object.get("feature_origin")) catch return error.InvalidUsageStore,
        } };
    }
    if (!std.mem.eql(u8, kind_value.string, "generation") or
        parsed.value.object.count() != 3)
    {
        return error.InvalidUsageStore;
    }
    const fact_value = parsed.value.object.get("fact") orelse
        return error.InvalidUsageStore;
    return .{ .generation = generation_fact_codec.parse(
        alloc,
        fact_value,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGenerationFact => return error.InvalidUsageStore,
    } };
}

fn parseU64(value: ?std.json.Value) !u64 {
    const actual = value orelse return error.InvalidUsageStore;
    return switch (actual) {
        .integer => |number| if (number >= 0)
            std.math.cast(u64, number) orelse error.InvalidUsageStore
        else
            error.InvalidUsageStore,
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch
            error.InvalidUsageStore,
        else => error.InvalidUsageStore,
    };
}

fn parseI64(value: ?std.json.Value) !i64 {
    const number = try parseU64(value);
    return std.math.cast(i64, number) orelse error.InvalidUsageStore;
}

fn makeTestFact(
    alloc: Allocator,
    id: []const u8,
    created_at_ms: i64,
    input_tokens: u64,
) !usage_report.GenerationFact {
    const id_copy = try mem_utils.dupe(alloc, id);
    errdefer mem_utils.free(alloc, id_copy);
    return .{
        .id = id_copy,
        .created_at_ms = created_at_ms,
        .model = try mem_utils.dupe(alloc, "provider/model"),
        .input_tokens = input_tokens,
        .output_tokens = 2,
        .cache_read_tokens = 1,
        .cache_write_tokens = 0,
        .reasoning_tokens = 1,
        .total_cost = 0.25,
    };
}

fn testTimestamp() i64 {
    return 100 * std.time.ms_per_day;
}

const TestLockWait = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    waiting: std.atomic.Value(bool) = .init(false),

    fn now(_: ?*anyopaque) i64 {
        return 0;
    }

    fn wait(raw: ?*anyopaque, _: u64) std.Io.Cancelable!void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.waiting.store(true, .release);
        self.entered.set(io_mod.getIo());
        self.release.waitUncancelable(io_mod.getIo());
    }
};

test "profile usage store is read-only until first fact and dedupes exact replay" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    store.clock_ms = testTimestamp;

    var empty = try store.load(alloc);
    defer empty.deinit(alloc);
    try std.testing.expect(empty.coverage_started_at_ms == null);

    var fact = try makeTestFact(
        alloc,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        1000,
        10,
    );
    defer fact.deinit(alloc);
    try std.testing.expectEqual(AppendOutcome.appended, try store.appendFact(alloc, fact));
    try std.testing.expectEqual(AppendOutcome.duplicate, try store.appendFact(alloc, fact));

    var loaded = try store.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(?i64, testTimestamp()), loaded.coverage_started_at_ms);
    try std.testing.expectEqual(@as(usize, 1), loaded.facts.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.incidents.len);
}

test "profile usage store discovers profile state created after initialization" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var observer = try Store.initFromHome(alloc, home);
    defer observer.deinit(alloc);
    var writer = try Store.initFromHome(alloc, home);
    defer writer.deinit(alloc);

    var fact = try makeTestFact(
        alloc,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        1000,
        10,
    );
    defer fact.deinit(alloc);
    try std.testing.expectEqual(
        AppendOutcome.appended,
        try writer.appendFact(alloc, fact),
    );

    var loaded = try observer.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.coverage_started_at_ms != null);
    try std.testing.expectEqual(@as(usize, 1), loaded.facts.len);
    try std.testing.expect(usage_report.GenerationFact.eql(
        fact,
        loaded.facts[0],
    ));
}

test "profile usage readers wait for the cross-process writer boundary" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var writer = try Store.initFromHome(alloc, home);
    defer writer.deinit(alloc);
    var reader = try Store.initFromHome(alloc, home);
    defer reader.deinit(alloc);
    var fact = try makeTestFact(
        alloc,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        1000,
        10,
    );
    defer fact.deinit(alloc);
    try std.testing.expectEqual(
        AppendOutcome.appended,
        try writer.appendFact(alloc, fact),
    );

    const Worker = struct {
        store: *Store,
        wait: *TestLockWait,
        done: std.atomic.Value(bool) = .init(false),
        fact_count: usize = 0,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            defer self.wait.entered.set(io_mod.getIo());
            var loaded = self.store.load(std.heap.c_allocator) catch |err| {
                self.failure = err;
                self.done.store(true, .seq_cst);
                return;
            };
            defer loaded.deinit(std.heap.c_allocator);
            self.fact_count = loaded.facts.len;
            self.done.store(true, .seq_cst);
        }
    };
    var wait: TestLockWait = .{};
    reader.lock_ops = .{ .ctx = &wait, .now_ms = TestLockWait.now, .sleep_ms = TestLockWait.wait };
    var worker = Worker{ .store = &reader, .wait = &wait };
    var lock = try writer.acquireLock();
    const thread = std.Thread.spawn(.{}, Worker.run, .{&worker}) catch |err| {
        lock.release();
        return err;
    };
    wait.entered.waitUncancelable(io_mod.getIo());
    const blocked_at_boundary = wait.waiting.load(.acquire) and !worker.done.load(.seq_cst);
    lock.release();
    wait.release.set(io_mod.getIo());
    thread.join();

    try std.testing.expect(blocked_at_boundary);
    try std.testing.expect(worker.failure == null);
    try std.testing.expectEqual(@as(usize, 1), worker.fact_count);
}

test "profile reload preserves historical architecture facts and rolling totals" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const now = testTimestamp();
    var historical = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", now - 2, 10);
    defer historical.deinit(alloc);
    historical.feature_origin = .architecture;
    var planner = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW", now - 1, 20);
    defer planner.deinit(alloc);
    planner.feature_origin = .planner;
    {
        var writer = try Store.initFromHome(alloc, home);
        defer writer.deinit(alloc);
        writer.clock_ms = testTimestamp;
        try std.testing.expectEqual(AppendOutcome.appended, try writer.appendFact(alloc, historical));
        try std.testing.expectEqual(AppendOutcome.duplicate, try writer.appendFact(alloc, historical));
        try std.testing.expectEqual(AppendOutcome.appended, try writer.appendFact(alloc, planner));
    }
    var reader = try Store.initFromHome(alloc, home);
    defer reader.deinit(alloc);
    var loaded = try reader.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.facts.len);
    try std.testing.expect(usage_report.GenerationFact.eql(historical, loaded.facts[0]));
    try std.testing.expect(usage_report.GenerationFact.eql(planner, loaded.facts[1]));
    var report = try usage_report.buildRollingSnapshot(alloc, .days_30, now, now - 3, loaded.facts, loaded.incidents);
    defer report.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 34), report.totals.?.total_tokens);
    try std.testing.expectEqual(@as(?u64, 2), report.totals.?.request_count);
    try std.testing.expectEqual(@as(f64, 0.5), report.totals.?.total_cost);
    try std.testing.expectEqual(@as(u64, 12), (try report.origins.get(.architecture).totals()).total_tokens);
    try std.testing.expectEqual(@as(u64, 22), (try report.origins.get(.planner).totals()).total_tokens);
    try std.testing.expect(report.origins.get(.architecture).costComplete());
}

test "profile pending conflicts preserve planner and architecture attribution" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    const marker = usage_report.PendingMarker{
        .id = @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"),
        .observed_at_ms = 1000,
        .feature_origin = .planner,
    };
    try std.testing.expectEqual(AppendOutcome.appended, try store.appendEvent(alloc, .{ .pending = marker }));
    var conflict = marker;
    conflict.feature_origin = .architecture;
    try std.testing.expectEqual(AppendOutcome.conflict, try store.appendEvent(alloc, .{ .pending = conflict }));
    var loaded = try store.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.incidents.len);
    var report = try usage_report.buildRollingSnapshot(alloc, .days_30, 2000, 0, loaded.facts, loaded.incidents);
    defer report.deinit(alloc);
    try std.testing.expect(!report.origins.get(.planner).costComplete());
    try std.testing.expect(!report.origins.get(.architecture).costComplete());
    try std.testing.expect(report.origins.get(.general).costComplete());
    try std.testing.expectEqual(@as(u64, 0), report.totals.?.total_tokens);
}

test "profile usage store preserves conflicting duplicates as incomplete evidence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);

    var first = try makeTestFact(
        alloc,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        1000,
        10,
    );
    defer first.deinit(alloc);
    var conflict = try makeTestFact(
        alloc,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        1000,
        11,
    );
    defer conflict.deinit(alloc);
    try std.testing.expectEqual(AppendOutcome.appended, try store.appendFact(alloc, first));
    try std.testing.expectEqual(AppendOutcome.conflict, try store.appendFact(alloc, conflict));
    var file = (try store.openUsage(false, false)).?;
    const conflicted_length = try file.length(io_mod.getIo());
    file.close(io_mod.getIo());
    try std.testing.expectEqual(AppendOutcome.duplicate, try store.appendFact(alloc, conflict));
    file = (try store.openUsage(false, false)).?;
    defer file.close(io_mod.getIo());
    try std.testing.expectEqual(conflicted_length, try file.length(io_mod.getIo()));

    var loaded = try store.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.facts.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.incidents.len);

    var report = try usage_report.buildRollingSnapshot(
        alloc,
        .hours_24,
        2000,
        0,
        loaded.facts,
        loaded.incidents,
    );
    defer report.deinit(alloc);
    try std.testing.expectEqual(
        usage_report.Completeness.incomplete,
        report.completeness,
    );
}

test "profile usage store repairs incomplete tails for new and replayed facts" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |replay| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        var store = try Store.initFromHome(alloc, home);
        defer store.deinit(alloc);
        store.clock_ms = testTimestamp;

        var first = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", 1000, 10);
        defer first.deinit(alloc);
        try std.testing.expectEqual(AppendOutcome.appended, try store.appendFact(alloc, first));

        var file = (try store.openUsage(true, false)).?;
        const length = try file.length(io_mod.getIo());
        try file.writePositionalAll(io_mod.getIo(), "{\"schema_version\":1", length);
        try io_mod.syncFile(file);
        file.close(io_mod.getIo());
        try std.testing.expectError(error.UsageStoreIncomplete, store.load(alloc));

        var second = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW", 2000, 20);
        defer second.deinit(alloc);
        try std.testing.expectEqual(
            if (replay) AppendOutcome.duplicate else AppendOutcome.appended,
            try store.appendFact(alloc, if (replay) first else second),
        );
        var loaded = try store.load(alloc);
        defer loaded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, if (replay) 1 else 2), loaded.facts.len);
        try std.testing.expect(usage_report.GenerationFact.eql(first, loaded.facts[0]));
        if (!replay) try std.testing.expect(usage_report.GenerationFact.eql(second, loaded.facts[1]));
        try std.testing.expectEqual(@as(usize, 1), loaded.incidents.len);
        try std.testing.expectEqual(usage_report.Completeness.incomplete, loaded.incidents[0].completeness);
        try std.testing.expectEqual(testTimestamp(), loaded.incidents[0].occurred_at_ms);
    }
}

test "profile usage store leaves an incomplete tail intact when repair exceeds record capacity" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        ".reirin",
        io_mod.private_dir_permissions,
    );
    var profile = try tmp.dir.openDir(io_mod.getIo(), ".reirin", .{ .iterate = true });
    defer profile.close(io_mod.getIo());
    try profile.setPermissions(io_mod.getIo(), io_mod.private_dir_permissions);

    var contents: std.Io.Writer.Allocating = .init(alloc);
    defer contents.deinit();
    for (0..max_records) |_| try writeCoverage(&contents.writer, 1);
    try contents.writer.writeAll("{\"schema_version\":1");
    var file = try profile.createFile(io_mod.getIo(), usage_file, .{
        .permissions = private_file_permissions,
    });
    try file.writeStreamingAll(io_mod.getIo(), contents.written());
    const original_length = try file.length(io_mod.getIo());
    file.close(io_mod.getIo());
    var lock = try profile.createFile(io_mod.getIo(), usage_lock_file, .{
        .permissions = private_file_permissions,
    });
    lock.close(io_mod.getIo());

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    var fact = try makeTestFact(
        alloc,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        2,
        1,
    );
    defer fact.deinit(alloc);
    try std.testing.expectError(
        error.UsageCapacityExceeded,
        store.appendFact(alloc, fact),
    );

    var unchanged = (try store.openUsage(false, false)).?;
    defer unchanged.close(io_mod.getIo());
    try std.testing.expectEqual(
        original_length,
        try unchanged.length(io_mod.getIo()),
    );
    try std.testing.expectError(error.UsageStoreIncomplete, store.load(alloc));
}

test "profile usage store repairs an existing profile directory to private mode" {
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX profile directory permissions");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        ".reirin",
        std.Io.File.Permissions.fromMode(0o755),
    );
    var profile = try tmp.dir.openDir(io_mod.getIo(), ".reirin", .{ .iterate = true });
    defer profile.close(io_mod.getIo());
    try profile.setPermissions(io_mod.getIo(), .fromMode(0o755));

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    var fact = try makeTestFact(
        alloc,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        1000,
        10,
    );
    defer fact.deinit(alloc);
    try std.testing.expectEqual(
        AppendOutcome.appended,
        try store.appendFact(alloc, fact),
    );

    const stat = try profile.stat(io_mod.getIo());
    try std.testing.expectEqual(@as(u32, 0o700), stat.permissions.toMode() & 0o777);
}

test "profile usage reads reject an unsafe profile directory without repairing it" {
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX profile directory permissions");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        ".reirin",
        std.Io.File.Permissions.fromMode(0o755),
    );
    var profile = try tmp.dir.openDir(io_mod.getIo(), ".reirin", .{ .iterate = true });
    defer profile.close(io_mod.getIo());
    try profile.setPermissions(io_mod.getIo(), .fromMode(0o755));

    var contents: std.Io.Writer.Allocating = .init(alloc);
    defer contents.deinit();
    try writeCoverage(&contents.writer, 1);
    try writeGeneration(&contents.writer, .{
        .id = @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"),
        .created_at_ms = 1,
        .model = @constCast("provider/model"),
        .input_tokens = 1,
        .output_tokens = 1,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .reasoning_tokens = null,
        .total_cost = 0.001,
    });
    var file = try profile.createFile(io_mod.getIo(), usage_file, .{
        .permissions = private_file_permissions,
    });
    try file.writeStreamingAll(io_mod.getIo(), contents.written());
    file.close(io_mod.getIo());

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    try std.testing.expectError(
        error.PrivateStatePermissionsUnsupported,
        store.load(alloc),
    );

    const stat = try profile.stat(io_mod.getIo());
    try std.testing.expectEqual(@as(u32, 0o755), stat.permissions.toMode() & 0o777);
}

test "profile usage store decodes distinct ids and dedupes ledger replay" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        ".reirin",
        io_mod.private_dir_permissions,
    );
    var profile = try tmp.dir.openDir(io_mod.getIo(), ".reirin", .{ .iterate = true });
    defer profile.close(io_mod.getIo());
    try profile.setPermissions(io_mod.getIo(), io_mod.private_dir_permissions);

    const record_count: usize = 33;
    const now_ms = testTimestamp();
    var contents: std.Io.Writer.Allocating = .init(alloc);
    defer contents.deinit();
    try writeCoverage(&contents.writer, now_ms - 1);
    const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
    for (0..record_count) |index| {
        var id = "gen_00000000000000000000000000".*;
        var value = index;
        for (0..3) |digit| {
            id[id.len - 1 - digit] = alphabet[value & 31];
            value >>= 5;
        }
        try writeGeneration(&contents.writer, .{
            .id = &id,
            .created_at_ms = now_ms - 1,
            .model = @constCast("provider/model"),
            .input_tokens = 1,
            .output_tokens = 1,
            .cache_read_tokens = 0,
            .cache_write_tokens = 0,
            .reasoning_tokens = null,
            .total_cost = 0.001,
        });
    }
    var file = try profile.createFile(io_mod.getIo(), usage_file, .{
        .permissions = private_file_permissions,
    });
    try file.writeStreamingAll(io_mod.getIo(), contents.written());
    file.close(io_mod.getIo());
    var lock = try profile.createFile(io_mod.getIo(), usage_lock_file, .{
        .permissions = private_file_permissions,
    });
    lock.close(io_mod.getIo());

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    store.clock_ms = testTimestamp;
    var loaded = try store.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(record_count, loaded.facts.len);
    for (loaded.facts, 0..) |fact, index| {
        var expected_id = "gen_00000000000000000000000000".*;
        expected_id[expected_id.len - 1] = alphabet[index & 31];
        expected_id[expected_id.len - 2] = alphabet[(index >> 5) & 31];
        try std.testing.expectEqualStrings(&expected_id, fact.id);
        try std.testing.expectEqual(@as(u64, 1), fact.input_tokens);
    }
    try std.testing.expectEqual(AppendOutcome.duplicate, try store.appendFact(alloc, loaded.facts[0]));
    try std.testing.expectEqual(AppendOutcome.duplicate, try store.appendFact(alloc, loaded.facts[record_count - 1]));
}

test "profile usage compaction eligibility requires expired records" {
    const alloc = std.testing.allocator;
    const now_ms = std.time.ms_per_day * 100;
    var recent_fact = usage_report.GenerationFact{
        .id = @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"),
        .created_at_ms = now_ms - std.time.ms_per_day,
        .model = @constCast("provider/model"),
        .input_tokens = 1,
        .output_tokens = 1,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .reasoning_tokens = null,
        .total_cost = 0.001,
    };
    var loaded = Loaded{
        .coverage_started_at_ms = 0,
        .facts = (&recent_fact)[0..1],
        .pending = &.{},
        .incidents = &.{},
        .record_count = 2,
    };
    var index = try testIndexFromLoaded(alloc, loaded);
    defer index.deinit(alloc);
    try std.testing.expect(!hasExpiredRecords(&index, now_ms));
    try std.testing.expect(!shouldCompactAfterAppend(
        compaction_threshold_bytes + 1,
        &index,
        recent_fact.created_at_ms,
        now_ms,
        false,
    ));
    try std.testing.expect(!shouldCompactBeforeAppend(
        max_file_bytes + 1,
        index.record_count,
        1,
        &index,
        now_ms,
    ));
    // A resolved pending marker alone must not trigger an after-append rewrite.
    var resolved_marker = usage_report.PendingMarker{
        .id = @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"),
        .observed_at_ms = now_ms - 1000,
    };
    loaded.pending = (&resolved_marker)[0..1];
    loaded.record_count += 1;
    index.deinit(alloc);
    index = try testIndexFromLoaded(alloc, loaded);
    try std.testing.expect(!shouldCompactAfterAppend(
        compaction_threshold_bytes + 1,
        &index,
        now_ms,
        now_ms,
        false,
    ));
    loaded.pending = &.{};
    // Records age past retention continuously. One that only just crossed it
    // can be reclaimed at capacity, but must not rewrite the ledger after
    // every append.
    loaded.facts[0].created_at_ms = now_ms - retention_ms - std.time.ms_per_hour;
    index.deinit(alloc);
    index = try testIndexFromLoaded(alloc, loaded);
    try std.testing.expect(hasExpiredRecords(&index, now_ms));
    try std.testing.expect(!shouldCompactAfterAppend(
        compaction_threshold_bytes + 1,
        &index,
        now_ms,
        now_ms,
        false,
    ));
    loaded.facts[0].created_at_ms = now_ms - retention_ms - compaction_slack_ms - 1;
    index.deinit(alloc);
    index = try testIndexFromLoaded(alloc, loaded);
    try std.testing.expect(hasExpiredRecords(&index, now_ms));
    try std.testing.expect(shouldCompactAfterAppend(
        compaction_threshold_bytes + 1,
        &index,
        now_ms - 1,
        now_ms,
        false,
    ));
    try std.testing.expect(shouldCompactBeforeAppend(
        max_file_bytes + 1,
        index.record_count,
        1,
        &index,
        now_ms,
    ));
    try std.testing.expect(shouldCompactBeforeAppend(
        0,
        max_records,
        1,
        &index,
        now_ms,
    ));
}

fn testIndexFromLoaded(alloc: Allocator, loaded: Loaded) !RecordIndex {
    var index: RecordIndex = .{};
    errdefer index.deinit(alloc);
    index.coverage_started_at_ms = loaded.coverage_started_at_ms;
    index.record_count = loaded.record_count;
    for (loaded.facts) |fact| try absorbRecord(&index, alloc, .{ .generation = fact });
    for (loaded.pending) |marker| try absorbRecord(&index, alloc, .{ .pending = marker });
    for (loaded.incidents) |incident| try absorbRecord(&index, alloc, .{ .incident = incident });
    return index;
}

test "profile usage record capacity is checked before append" {
    try std.testing.expectEqual(
        max_records,
        try checkedRecordCount(max_records - 2, 2),
    );
    try std.testing.expectError(
        error.UsageCapacityExceeded,
        checkedRecordCount(max_records, 1),
    );
    try std.testing.expectError(
        error.UsageCapacityExceeded,
        checkedRecordCount(max_records - 1, 2),
    );
}

test "concurrent profile usage writers serialize without losing facts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var first_store = try Store.initFromHome(alloc, home);
    defer first_store.deinit(alloc);
    var second_store = try Store.initFromHome(alloc, home);
    defer second_store.deinit(alloc);

    const Worker = struct {
        store: *Store,
        fact: usage_report.GenerationFact,
        outcome: ?AppendOutcome = null,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.outcome = self.store.appendFact(
                std.heap.c_allocator,
                self.fact,
            ) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    var first = Worker{
        .store = &first_store,
        .fact = .{
            .id = @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"),
            .created_at_ms = 1000,
            .model = @constCast("provider/a"),
            .input_tokens = 10,
            .output_tokens = 2,
            .cache_read_tokens = 0,
            .cache_write_tokens = 0,
            .reasoning_tokens = null,
            .total_cost = 0.1,
        },
    };
    var second = Worker{
        .store = &second_store,
        .fact = .{
            .id = @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAW"),
            .created_at_ms = 1001,
            .model = @constCast("provider/b"),
            .input_tokens = 20,
            .output_tokens = 4,
            .cache_read_tokens = 1,
            .cache_write_tokens = 0,
            .reasoning_tokens = 1,
            .total_cost = 0.2,
        },
    };
    const first_thread = try std.Thread.spawn(.{}, Worker.run, .{&first});
    const second_thread = try std.Thread.spawn(.{}, Worker.run, .{&second});
    first_thread.join();
    second_thread.join();

    try std.testing.expect(first.failure == null);
    try std.testing.expect(second.failure == null);
    try std.testing.expectEqual(AppendOutcome.appended, first.outcome.?);
    try std.testing.expectEqual(AppendOutcome.appended, second.outcome.?);
    var loaded = try first_store.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.facts.len);
}

test "profile usage store refuses a symlinked ledger leaf" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);

    var first = try makeTestFact(
        alloc,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        1000,
        10,
    );
    defer first.deinit(alloc);
    try std.testing.expectEqual(
        AppendOutcome.appended,
        try store.appendFact(alloc, first),
    );
    try tmp.dir.deleteFile(io_mod.getIo(), ".reirin/usage.jsonl");
    var outside = try tmp.dir.createFile(io_mod.getIo(), "outside-usage", .{});
    try outside.writeStreamingAll(io_mod.getIo(), "outside");
    outside.close(io_mod.getIo());
    tmp.dir.symLink(
        io_mod.getIo(),
        "../outside-usage",
        ".reirin/usage.jsonl",
        .{ .is_directory = false },
    ) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
        else => return err,
    };

    try std.testing.expectError(error.DurablePathUnsafe, store.load(alloc));
    try std.testing.expectError(
        error.DurablePathUnsafe,
        store.appendFact(alloc, first),
    );
    const outside_bytes = try tmp.dir.readFileAlloc(
        io_mod.getIo(),
        "outside-usage",
        alloc,
        .limited(32),
    );
    defer alloc.free(outside_bytes);
    try std.testing.expectEqualStrings("outside", outside_bytes);
}

test "profile usage store merges foreign appends incrementally" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var first = try Store.initFromHome(alloc, home);
    defer first.deinit(alloc);
    var second = try Store.initFromHome(alloc, home);
    defer second.deinit(alloc);

    var fact_one = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", 1000, 10);
    defer fact_one.deinit(alloc);
    var fact_two = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW", 2000, 20);
    defer fact_two.deinit(alloc);
    var fact_three = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAX", 3000, 30);
    defer fact_three.deinit(alloc);

    try std.testing.expectEqual(AppendOutcome.appended, try first.appendFact(alloc, fact_one));
    try std.testing.expectEqual(AppendOutcome.appended, try second.appendFact(alloc, fact_two));
    // The first store's index is stale here; the duplicate verdict must come
    // from the incrementally absorbed tail.
    try std.testing.expectEqual(AppendOutcome.duplicate, try first.appendFact(alloc, fact_one));
    try std.testing.expectEqual(AppendOutcome.appended, try first.appendFact(alloc, fact_three));

    var loaded = try first.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), loaded.facts.len);
    var ids = std.StringHashMap(void).init(alloc);
    defer ids.deinit();
    for (loaded.facts) |fact| try ids.put(fact.id, {});
    try std.testing.expect(ids.contains("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"));
    try std.testing.expect(ids.contains("gen_01ARZ3NDEKTSV4RRFFQ69G5FAW"));
    try std.testing.expect(ids.contains("gen_01ARZ3NDEKTSV4RRFFQ69G5FAX"));
}

test "abandoning the profile usage lock ends a wait on another holder" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var holder = try Store.initFromHome(alloc, home);
    defer holder.deinit(alloc);
    var exiting = try Store.initFromHome(alloc, home);
    defer exiting.deinit(alloc);

    var first = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", 1000, 10);
    defer first.deinit(alloc);
    var second = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW", 2000, 20);
    defer second.deinit(alloc);
    try std.testing.expectEqual(AppendOutcome.appended, try holder.appendFact(alloc, first));

    const Worker = struct {
        store: *Store,
        fact: usage_report.GenerationFact,
        wait: *TestLockWait,
        result: ?anyerror = null,

        fn run(self: *@This()) void {
            defer self.wait.entered.set(io_mod.getIo());
            _ = self.store.appendFact(std.heap.c_allocator, self.fact) catch |err| {
                self.result = err;
            };
        }
    };
    var wait: TestLockWait = .{};
    exiting.lock_ops = .{ .ctx = &wait, .now_ms = TestLockWait.now, .sleep_ms = TestLockWait.wait };
    var worker = Worker{ .store = &exiting, .fact = second, .wait = &wait };
    {
        var lock = try holder.acquireLock();
        defer lock.release();
        const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
        wait.entered.waitUncancelable(io_mod.getIo());
        exiting.abandonLock();
        wait.release.set(io_mod.getIo());
        thread.join();
    }

    try std.testing.expectEqual(@as(?anyerror, error.UsageLockAbandoned), worker.result);
    var loaded = try holder.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), loaded.facts.len);
}

test "profile usage store caps incident records in the ledger file" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);

    var fact = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", 1000, 10);
    defer fact.deinit(alloc);
    try std.testing.expectEqual(AppendOutcome.appended, try store.appendFact(alloc, fact));

    var seeded: std.Io.Writer.Allocating = .init(alloc);
    defer seeded.deinit();
    for (0..max_file_incidents - 1) |i| {
        try writeIncident(&seeded.writer, .{
            .occurred_at_ms = @intCast(10_000 + i),
            .completeness = .incomplete,
        });
    }
    var file = (try store.openUsage(true, false)).?;
    try file.writePositionalAll(io_mod.getIo(), seeded.written(), try file.length(io_mod.getIo()));
    try io_mod.syncFile(file);
    file.close(io_mod.getIo());

    for (0..5) |i| {
        try std.testing.expectEqual(
            if (i == 0) AppendOutcome.appended else AppendOutcome.duplicate,
            try store.appendEvent(alloc, .{ .incident = .{
                .occurred_at_ms = @intCast(10_000 + max_file_incidents - 1 + i),
                .completeness = .incomplete,
            } }),
        );
    }

    var loaded = try store.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(max_file_incidents, loaded.incidents.len);
    try std.testing.expectEqual(@as(usize, max_file_incidents + 2), loaded.record_count);
    try std.testing.expectEqual(@as(i64, 10_000 + max_file_incidents - 1), loaded.incidents[max_file_incidents - 1].occurred_at_ms);
}

test "profile usage store fully re-parses after a foreign replace fools the length check" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var first = try Store.initFromHome(alloc, home);
    defer first.deinit(alloc);

    var fact_one = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", 1000, 10);
    defer fact_one.deinit(alloc);
    var fact_two = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW", 2000, 20);
    defer fact_two.deinit(alloc);

    try std.testing.expectEqual(AppendOutcome.appended, try first.appendFact(alloc, fact_one));

    // A foreign process compacts and then appends, growing the file while
    // replacing the bytes the resident index parsed.
    var profile = try tmp.dir.openDir(io_mod.getIo(), ".reirin", .{ .iterate = true });
    defer profile.close(io_mod.getIo());
    var contents: std.Io.Writer.Allocating = .init(alloc);
    defer contents.deinit();
    try writeCoverage(&contents.writer, 1);
    try writeGeneration(&contents.writer, fact_two);
    try writeGeneration(&contents.writer, fact_two);
    var file = try profile.createFile(io_mod.getIo(), usage_file, .{
        .permissions = private_file_permissions,
        .truncate = true,
    });
    try file.writeStreamingAll(io_mod.getIo(), contents.written());
    file.close(io_mod.getIo());

    try std.testing.expectEqual(AppendOutcome.appended, try first.appendFact(alloc, fact_one));

    var loaded = try first.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.facts.len);
}

test "profile usage store reopens mixed numeric and unknown costs without losing cache counts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    store.clock_ms = testTimestamp;
    const now_ms = testTimestamp();
    var billed = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", now_ms - 3, 10);
    defer billed.deinit(alloc);
    var estimated = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW", now_ms - 2, 8);
    defer estimated.deinit(alloc);
    estimated.total_cost = 0.5;
    estimated.estimated = true;
    var unpriced = try makeTestFact(alloc, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAX", now_ms - 1, 12);
    defer unpriced.deinit(alloc);
    unpriced.total_cost = null;
    unpriced.cache_read_tokens = 7;
    unpriced.cache_write_tokens = 4;
    for ([_]usage_report.GenerationFact{ billed, estimated, unpriced }) |fact| {
        try std.testing.expectEqual(AppendOutcome.appended, try store.appendEvent(alloc, .{ .generation = fact }));
    }

    var reopened = try Store.initFromHome(alloc, home);
    defer reopened.deinit(alloc);
    try std.testing.expectEqual(AppendOutcome.duplicate, try reopened.appendEvent(alloc, .{ .generation = unpriced }));
    var loaded = try reopened.load(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), loaded.facts.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.incidents.len);
    for ([_]usage_report.GenerationFact{ billed, estimated, unpriced }, loaded.facts) |expected, actual| {
        try std.testing.expect(usage_report.GenerationFact.eql(expected, actual));
    }
    var snapshot = try usage_report.buildRollingSnapshot(
        alloc,
        .days_30,
        now_ms + 1,
        loaded.coverage_started_at_ms,
        loaded.facts,
        loaded.incidents,
    );
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(usage_report.Completeness.incomplete, snapshot.completeness);
    try std.testing.expectEqual(@as(u64, 36), snapshot.totals.?.total_tokens);
    try std.testing.expectEqual(@as(u64, 9), snapshot.totals.?.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 4), snapshot.totals.?.cache_write_tokens);
    try std.testing.expectEqual(@as(f64, 0.75), snapshot.totals.?.total_cost);
    try std.testing.expect(snapshot.totals.?.cost_estimated);
}
