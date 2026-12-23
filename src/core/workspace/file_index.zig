//! Background workspace file index for the @-mention picker.
//!
//! Each generation owns immutable parallel buffers. The loader publishes complete
//! prefixes with release stores; readers acquire `ready_count` before scanning.
//! Replacement generations remain private until the main thread adopts them.
//! Search uses pre-lowercased paths and a per-path ASCII bitmap to reject
//! impossible subsequence matches before scoring.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const file_picker_path = @import("../input/file_picker_path.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const display_width = @import("../shared/display_width.zig");
const io_mod = @import("../shared/io.zig");
const ui_wake = @import("../shared/ui_wake.zig");
const text_utils = @import("../shared/text_utils.zig");
const unicode_simple_fold = @import("unicode_simple_fold.zig");
const pathing = @import("pathing.zig");
const workspace_access = @import("workspace_access.zig");
const workspace_files = @import("workspace_files.zig");
const file_index_cache = @import("file_index_cache.zig");
const test_env = @import("../shared/test_env.zig");
const test_tier = @import("test_tier");

const Allocator = std.mem.Allocator;

pub const max_indexed_files: usize = 100_000;
pub const max_path_len: u32 = 2048;

const sha256_digest_len = std.crypto.hash.sha2.Sha256.digest_length;

fn rootsDigest(roots: []const []const u8) [sha256_digest_len]u8 {
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    for (roots) |root| {
        digest.update(root);
        digest.update(&.{0});
    }
    var sum: [sha256_digest_len]u8 = undefined;
    digest.final(&sum);
    return sum;
}

pub const CandidateKind = enum(u8) {
    file,
    directory,
};

pub const Candidate = struct {
    path: []const u8,
    kind: CandidateKind,
};

pub const MatchSpan = struct {
    byte_start: u16,
    byte_end: u16,
};

pub const SearchResult = struct {
    path: []const u8,
    kind: CandidateKind,
    matched_spans: []const MatchSpan,
};

pub const SearchError = error{ NoSpaceLeft, InvalidIndexData };

pub const State = enum(u8) {
    idle = 0,
    loading = 1,
    ready = 2,
    failed = 3,
};

const GenerationState = enum(u8) {
    loading,
    ready,
    failed,
    canceled,
};

const LoaderFailureStage = enum {
    discovery,
    storage,
};

const LoaderFailure = struct {
    stage: LoaderFailureStage,
    err: anyerror,
};

const LoaderOutcome = union(enum) {
    ready,
    failed: LoaderFailure,
    canceled,

    fn terminalState(self: LoaderOutcome) GenerationState {
        return switch (self) {
            .ready => .ready,
            .failed => .failed,
            .canceled => .canceled,
        };
    }
};

/// Value-only identity of one readable prefix; it grants no borrowed lifetime.
pub const ReadableRevision = struct {
    scope_epoch: u64 = 0,
    generation: usize = 0,
    count: usize = 0,
    state: State = .idle,
};

const Generation = struct {
    id: usize,
    scope_epoch: u64 = 0,
    /// Cache-sourced generations publish fast from the persisted index and
    /// always trigger one real scan behind them.
    from_cache: bool = false,
    paths_buf: []u8 = &.{},
    lower_buf: []u8 = &.{},
    offsets: []u32 = &.{},
    basename_starts: []u32 = &.{},
    kinds: []CandidateKind = &.{},
    /// One `u32` per path; bit `n` is set iff the lower-cased path contains
    /// the letter `'a' + n`. Used as an O(1) reject: a query mask can only
    /// match if `(path_mask & query_mask) == query_mask`, since every letter
    /// in the query must appear somewhere in the path for a subsequence match.
    char_masks: []u32 = &.{},
    /// The loader publishes an immutable prefix with release stores after
    /// every parallel-buffer entry is complete. Search pairs this with an
    /// acquire load before reading that prefix.
    ready_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// A release store publishes the terminal outcome after all generation
    /// writes. The main thread performs an acquire load before deciding
    /// whether joining and adoption are permitted.
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(GenerationState.loading)),
    /// Test waiters observe completion without polling the generation state.
    test_finished: if (@import("builtin").is_test) std.Io.Event else void = if (@import("builtin").is_test) .unset else {},

    fn create(alloc: Allocator, id: usize) !*Generation {
        const generation = try alloc.create(Generation);
        generation.* = .{ .id = id };
        return generation;
    }

    fn destroy(self: *Generation, alloc: Allocator) void {
        self.freeBuffers(alloc);
        alloc.destroy(self);
    }

    fn currentState(self: *const Generation) GenerationState {
        return @enumFromInt(self.state.load(.acquire));
    }

    fn finish(self: *Generation, state: GenerationState) void {
        self.state.store(@intFromEnum(state), .release);
        if (@import("builtin").is_test) self.test_finished.set(std.testing.io);
    }

    fn count(self: *const Generation) usize {
        return self.ready_count.load(.acquire);
    }

    fn pathAt(self: *const Generation, index: usize) []const u8 {
        const start = self.offsets[index];
        const end = self.offsets[index + 1];
        return self.paths_buf[start..end];
    }

    fn kindAt(self: *const Generation, index: usize) CandidateKind {
        return self.kinds[index];
    }

    fn lowerPathAt(self: *const Generation, index: u32) []const u8 {
        const start = self.offsets[index];
        const end = self.offsets[index + 1];
        return self.lower_buf[start..end];
    }

    /// Allocates this generation's complete storage before publishing any
    /// entry. Cancellation retains the published prefix until the main thread
    /// discards the generation after its loader reaches a terminal state.
    fn fillProgressive(
        self: *Generation,
        alloc: Allocator,
        source: CandidateSource,
        stop_requested: ?*std.atomic.Value(bool),
    ) !void {
        if (isStopRequested(stop_requested)) return error.Canceled;

        const totals = countAndSize(source);

        try self.allocateBuffers(alloc, totals);
        if (totals.n == 0) return;

        self.offsets[0] = 0;

        var iterator = source.iterator();
        var candidate_index: u32 = 0;
        var buffer_position: u32 = 0;
        while (iterator.next()) |candidate| {
            if (isStopRequested(stop_requested)) return error.Canceled;
            if (candidate_index >= totals.n) break;
            const accepted = acceptedCandidate(candidate) orelse continue;
            const path = accepted.path;

            const start = buffer_position;
            const len: u32 = @intCast(path.len);
            @memcpy(self.paths_buf[start .. start + len], path);

            var mask: u32 = 0;
            var contains_non_ascii = false;
            for (path, 0..) |byte, byte_index| {
                const lower = asciiToLower(byte);
                self.lower_buf[start + @as(u32, @intCast(byte_index))] = lower;
                if (byte >= 0x80) contains_non_ascii = true;
                if (lower >= 'a' and lower <= 'z') {
                    mask |= @as(u32, 1) << @intCast(lower - 'a');
                }
            }

            const slash = std.mem.findScalarLast(u8, path, '/');
            self.basename_starts[candidate_index] = if (slash) |index|
                start + @as(u32, @intCast(index + 1))
            else
                start;
            if (contains_non_ascii) mask |= non_ascii_mask;
            self.char_masks[candidate_index] = mask;
            self.kinds[candidate_index] = accepted.kind;
            buffer_position += len;
            self.offsets[candidate_index + 1] = buffer_position;

            self.ready_count.store(candidate_index + 1, .release);
            candidate_index += 1;
        }

        if (isStopRequested(stop_requested)) return error.Canceled;
    }

    /// Transfers complete parallel-buffer ownership only after every
    /// allocation succeeds. Later population failure leaves cleanup with the
    /// generation rather than the allocation errdefers in this scope.
    fn allocateBuffers(self: *Generation, alloc: Allocator, totals: RawTotals) !void {
        const paths_buf = try alloc.alloc(u8, totals.bytes);
        errdefer mem_utils.free(alloc, paths_buf);
        const lower_buf = try alloc.alloc(u8, totals.bytes);
        errdefer mem_utils.free(alloc, lower_buf);
        const offsets = try alloc.alloc(u32, totals.n + 1);
        errdefer mem_utils.free(alloc, offsets);
        const basename_starts = try alloc.alloc(u32, totals.n);
        errdefer mem_utils.free(alloc, basename_starts);
        const char_masks = try alloc.alloc(u32, totals.n);
        errdefer mem_utils.free(alloc, char_masks);
        const kinds = try alloc.alloc(CandidateKind, totals.n);
        errdefer mem_utils.free(alloc, kinds);

        self.paths_buf = paths_buf;
        self.lower_buf = lower_buf;
        self.offsets = offsets;
        self.basename_starts = basename_starts;
        self.char_masks = char_masks;
        self.kinds = kinds;
    }

    fn freeBuffers(self: *Generation, alloc: Allocator) void {
        mem_utils.free(alloc, self.paths_buf);
        mem_utils.free(alloc, self.lower_buf);
        mem_utils.free(alloc, self.offsets);
        mem_utils.free(alloc, self.basename_starts);
        mem_utils.free(alloc, self.char_masks);
        mem_utils.free(alloc, self.kinds);
        self.paths_buf = &.{};
        self.lower_buf = &.{};
        self.offsets = &.{};
        self.basename_starts = &.{};
        self.char_masks = &.{};
        self.kinds = &.{};
        self.ready_count.store(0, .release);
    }
};

pub const FileIndex = struct {
    const PendingScope = struct { roots: [][]u8, epoch: u64 };

    /// The main thread is the sole owner allowed to replace or reclaim these
    /// generation pointers. The loader writes only `loading_generation`.
    active_generation: ?*Generation = null,
    loading_generation: ?*Generation = null,
    /// Owned roots for the current generation. The primary root is first;
    /// active additional roots follow in configured order.
    roots: [][]u8 = &.{},
    scope_epoch: u64 = 0,
    /// Roots and their installed-scope identity transfer together.
    pending_scope: ?PendingScope = null,

    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    generation: usize = 0,
    initial_failed: bool = false,
    /// Digest of the roots whose persisted cache this process already consumed.
    /// A scope switch to different roots may load its own cache.
    cache_attempted_digest: ?[sha256_digest_len]u8 = null,

    pub fn requestStop(self: *FileIndex) void {
        self.stop_requested.store(true, .seq_cst);
        telemetry.log(.info, "core", .{}, "file index shutdown requested generation={d} loader={s} active={} loading={} queued={}", .{
            self.generation,
            if (self.thread == null) "none" else "owned",
            self.active_generation != null,
            self.loading_generation != null,
            self.pending_scope != null,
        });
    }

    pub fn deinit(self: *FileIndex, alloc: Allocator) void {
        self.requestStop();
        if (self.thread) |handle| {
            handle.join();
            self.thread = null;
            telemetry.log(.info, "core", .{}, "file index shutdown joined generation={d}", .{self.generation});
        }
        if (self.loading_generation) |generation| {
            telemetry.log(.info, "core", .{}, "file index generation discarded generation={d} state={s}", .{ generation.id, @tagName(generation.currentState()) });
            generation.destroy(alloc);
        }
        self.loading_generation = null;
        if (self.active_generation) |generation| {
            telemetry.log(.info, "core", .{}, "file index shutdown reclaiming generation={d}", .{generation.id});
            generation.destroy(alloc);
        }
        self.active_generation = null;
        freeRoots(alloc, self.roots);
        self.roots = &.{};
        if (self.pending_scope) |pending| freeRoots(alloc, pending.roots);
        self.pending_scope = null;
        telemetry.log(.info, "core", .{}, "file index shutdown complete generation={d}", .{self.generation});
    }

    pub fn currentState(self: *const FileIndex) State {
        if (self.active_generation != null) return .ready;
        const loading = self.loading_generation orelse return if (self.initial_failed) .failed else .idle;
        return switch (loading.currentState()) {
            .loading => .loading,
            .ready => .ready,
            .failed, .canceled => .failed,
        };
    }

    /// Number of path entries currently searchable. During load this grows
    /// as the loader thread publishes more entries; once the build finishes
    /// it holds steady at the final count.
    pub fn count(self: *const FileIndex) usize {
        const generation = self.searchableGeneration() orelse return 0;
        return generation.count();
    }

    /// Kick off one background generation from an immutable access scope.
    pub fn ensureScopeEpoch(self: *FileIndex, alloc: Allocator, scope: workspace_access.AccessScope, epoch: u64) !void {
        if (self.currentState() != .idle) return;
        if (scope.primary_directory.len == 0) return;

        self.roots = try activeRootsAlloc(alloc, scope);
        self.scope_epoch = epoch;
        _ = try self.startLoad(alloc);
    }

    fn startLoad(self: *FileIndex, alloc: Allocator) !bool {
        if (self.roots.len == 0 or
            self.thread != null or
            self.loading_generation != null or
            self.stop_requested.load(.seq_cst)) return false;

        // The persisted cache is consumed at most once per scope: the first
        // generation paints from disk, then a real scan replaces it.
        const roots_digest = rootsDigest(self.roots);
        const allow_cache = if (self.cache_attempted_digest) |attempted|
            !std.mem.eql(u8, &attempted, &roots_digest)
        else
            true;
        if (allow_cache) self.cache_attempted_digest = roots_digest;

        const generation_id = self.generation + 1;
        const loading = Generation.create(alloc, generation_id) catch |err| {
            if (self.active_generation == null) self.initial_failed = true;
            telemetry.log(.err, "core", .{}, "file index generation allocation failed generation={d} err={s}", .{ generation_id, @errorName(err) });
            return err;
        };
        loading.scope_epoch = self.scope_epoch;
        self.loading_generation = loading;
        self.generation = generation_id;
        self.initial_failed = false;
        self.thread = io_mod.spawnThread(.{}, loaderThreadMain, .{
            loading,
            alloc,
            self.roots,
            &self.stop_requested,
            allow_cache,
        }) catch |err| {
            self.loading_generation = null;
            loading.destroy(alloc);
            if (self.active_generation == null) self.initial_failed = true;
            telemetry.log(.err, "core", .{}, "file index generation spawn failed generation={d} err={s}", .{ generation_id, @errorName(err) });
            return err;
        };
        telemetry.log(.info, "core", .{}, "file index generation started generation={d} caller_thread={d} from_cache={}", .{ generation_id, std.Thread.getCurrentId(), allow_cache });
        return true;
    }

    /// Reaps one terminal loader without waiting for incomplete work. Returns
    /// whether candidate or initial-status facts changed and need rendering.
    pub fn joinThreadIfDone(self: *FileIndex, alloc: Allocator) !bool {
        const handle = self.thread orelse return false;
        const loading = self.loading_generation.?;
        const terminal_state = loading.currentState();
        if (terminal_state == .loading) return false;

        handle.join();
        self.thread = null;
        telemetry.log(.info, "core", .{}, "file index generation joined generation={d} state={s}", .{ loading.id, @tagName(terminal_state) });

        var visible_changed = false;
        const adopted_from_cache = terminal_state == .ready and loading.from_cache;
        switch (terminal_state) {
            .loading => unreachable,
            .ready => {
                const previous = self.active_generation;
                self.active_generation = loading;
                self.loading_generation = null;
                self.initial_failed = false;
                telemetry.log(.info, "core", .{}, "file index generation adopted generation={d} count={d} from_cache={}", .{ loading.id, loading.count(), loading.from_cache });
                if (previous) |generation| generation.destroy(alloc);
                visible_changed = true;
            },
            .failed, .canceled => {
                self.loading_generation = null;
                if (self.active_generation == null and terminal_state == .failed) {
                    self.initial_failed = true;
                    visible_changed = true;
                }
                telemetry.log(.info, "core", .{}, "file index generation discarded generation={d} state={s}", .{ loading.id, @tagName(terminal_state) });
                loading.destroy(alloc);
            },
        }

        if (!self.stop_requested.load(.seq_cst)) {
            if (self.pending_scope) |pending| {
                self.pending_scope = null;
                freeRoots(alloc, self.roots);
                self.roots = pending.roots;
                self.scope_epoch = pending.epoch;
                _ = try self.startLoad(alloc);
            }
        }
        // A cache-painted generation is a preview only: one real scan follows
        // it and replaces it, unless a pending scope already started that load.
        if (adopted_from_cache and
            !self.stop_requested.load(.seq_cst) and
            self.thread == null)
        {
            _ = try self.startLoad(alloc);
        }
        return visible_changed;
    }

    /// Requests one replacement generation. A current loader retains its
    /// immutable scope and coalesces only the latest owned replacement scope.
    pub fn refresh(self: *FileIndex, alloc: Allocator) !void {
        const epoch = if (self.pending_scope) |pending| pending.epoch else self.scope_epoch;
        const roots = try cloneRoots(alloc, if (self.pending_scope) |pending| pending.roots else self.roots);
        try self.refreshOwnedRoots(alloc, roots, epoch);
    }

    /// Refreshes from the latest active scope. A loading generation keeps its
    /// immutable roots and receives one owned, coalesced replacement snapshot.
    pub fn refreshScopeEpoch(self: *FileIndex, alloc: Allocator, scope: workspace_access.AccessScope, epoch: u64) !void {
        const roots = try activeRootsAlloc(alloc, scope);
        try self.refreshOwnedRoots(alloc, roots, epoch);
    }

    fn refreshOwnedRoots(self: *FileIndex, alloc: Allocator, roots: [][]u8, epoch: u64) !void {
        if (self.stop_requested.load(.seq_cst)) {
            freeRoots(alloc, roots);
            telemetry.log(.debug, "core", .{}, "file index refresh discarded during shutdown generation={d}", .{self.generation});
            return;
        }
        if (self.thread != null) {
            self.replacePendingRoots(alloc, roots, epoch);
            return;
        }

        freeRoots(alloc, self.roots);
        self.roots = roots;
        self.scope_epoch = epoch;
        const started = try self.startLoad(alloc);
        if (!started) telemetry.log(.debug, "core", .{}, "file index refresh not started generation={d}", .{self.generation});
    }

    fn replacePendingRoots(self: *FileIndex, alloc: Allocator, roots: [][]u8, epoch: u64) void {
        if (self.pending_scope) |pending| {
            if (pending.epoch == epoch and rootsEqual(pending.roots, roots)) {
                freeRoots(alloc, roots);
                telemetry.log(.debug, "core", .{}, "file index refresh coalesced generation={d} identical=true", .{self.generation});
                return;
            }
            freeRoots(alloc, pending.roots);
            telemetry.log(.debug, "core", .{}, "file index pending refresh superseded generation={d}", .{self.generation});
        }
        self.pending_scope = .{ .roots = roots, .epoch = epoch };
        telemetry.log(.debug, "core", .{}, "file index refresh coalesced generation={d} identical=false", .{self.generation});
    }

    pub fn isCurrentCandidateKind(self: *const FileIndex, path: []const u8, expected_kind: CandidateKind) bool {
        const current_roots = if (self.pending_scope) |pending| pending.roots else self.roots;
        if (!text_utils.isTerminalSafe(path) or current_roots.len == 0) return false;
        const root_path, const relative = if (std.fs.path.isAbsolute(path)) resolved: {
            for (current_roots) |root| {
                if (!pathing.pathInside(root, path)) continue;
                const rel = pathing.workspaceRelativePath(std.heap.c_allocator, root, path) catch |err| {
                    telemetry.log(.err, "core", .{}, "file index candidate path resolution failed err={s}", .{@errorName(err)});
                    return false;
                };
                break :resolved .{ root, rel };
            }
            return false;
        } else .{ current_roots[0], path };
        defer if (std.fs.path.isAbsolute(path)) mem_utils.free(std.heap.c_allocator, relative);
        var root = std.Io.Dir.openDirAbsolute(io_mod.getIo(), root_path, .{}) catch |err| {
            switch (err) {
                error.FileNotFound, error.NotDir => {},
                else => telemetry.log(.warn, "core", .{}, "file index candidate root unavailable err={s}", .{@errorName(err)}),
            }
            return false;
        };
        defer root.close(io_mod.getIo());
        const stat = root.statFile(io_mod.getIo(), relative, .{ .follow_symlinks = false }) catch |err| {
            switch (err) {
                error.FileNotFound, error.NotDir => {},
                else => telemetry.log(.warn, "core", .{}, "file index candidate stat failed err={s}", .{@errorName(err)}),
            }
            return false;
        };
        return candidateKindMatchesStat(expected_kind, stat.kind);
    }

    /// Builds a ready index synchronously from NUL- or newline-delimited paths.
    pub fn buildFromRaw(self: *FileIndex, alloc: Allocator, raw_list: []const u8) !void {
        try self.buildFromSource(alloc, .{ .file_raw = raw_list });
    }

    /// Writes typed, ranked results into caller-owned output. Path bytes
    /// borrow this index generation; result records and `matched_spans` borrow
    /// the caller's buffers. Callers must disregard output after an error.
    pub fn searchTyped(
        self: *const FileIndex,
        query: []const u8,
        out: []SearchResult,
        match_spans: []MatchSpan,
    ) SearchError!usize {
        return self.searchAtRevision(self.readableRevision(), query, out, match_spans);
    }

    pub fn readableRevision(self: *const FileIndex) ReadableRevision {
        const generation = self.searchableGeneration() orelse return .{
            .scope_epoch = self.scope_epoch,
            .state = self.currentState(),
        };
        return .{
            .scope_epoch = generation.scope_epoch,
            .generation = generation.id,
            .count = generation.count(),
            .state = self.currentState(),
        };
    }

    /// Main-thread-only search of the captured prefix. Results retain the same
    /// borrowing contract as searchTyped; this revision is not a generation lease.
    pub fn searchAtRevision(
        self: *const FileIndex,
        revision: ReadableRevision,
        query: []const u8,
        out: []SearchResult,
        match_spans: []MatchSpan,
    ) SearchError!usize {
        if (out.len == 0 or revision.count == 0) return 0;
        const generation = self.searchableGeneration() orelse return error.InvalidIndexData;
        if (generation.id != revision.generation or generation.scope_epoch != revision.scope_epoch or
            revision.count > generation.kinds.len) return error.InvalidIndexData;
        const total = revision.count;
        if (query.len > max_path_len) return 0;

        if (query.len == 0) {
            const result_count = @min(total, out.len);
            for (out[0..result_count], 0..) |*result, index| {
                result.* = .{
                    .path = generation.pathAt(index),
                    .kind = generation.kindAt(index),
                    .matched_spans = match_spans[0..0],
                };
            }
            return result_count;
        }

        var query_scratch: QueryScratch = undefined;
        const prepared = prepareQuery(query, &query_scratch) orelse return 0;
        var indices: [max_search_results]u32 = undefined;
        const result_count = rankTopN(generation, total, prepared, indices[0..@min(out.len, max_search_results)]);

        var path_scratch: FoldedPathScratch = undefined;
        var matched_offsets: [max_path_len]u16 = undefined;
        var span_scratch: [max_path_len]MatchSpan = undefined;
        var spans_used: usize = 0;
        for (indices[0..result_count], 0..) |index, result_index| {
            const path = generation.pathAt(index);
            const base_start = generation.basename_starts[index] - generation.offsets[index];
            const span_count = reconstructMatchSpans(
                path,
                base_start,
                prepared.folded,
                &path_scratch,
                &matched_offsets,
                &span_scratch,
            ) orelse return error.InvalidIndexData;
            if (span_count > match_spans.len - spans_used) return error.NoSpaceLeft;
            @memcpy(match_spans[spans_used..][0..span_count], span_scratch[0..span_count]);
            out[result_index] = .{
                .path = path,
                .kind = generation.kindAt(index),
                .matched_spans = match_spans[spans_used..][0..span_count],
            };
            spans_used += span_count;
        }
        return result_count;
    }

    fn searchableGeneration(self: *const FileIndex) ?*const Generation {
        if (self.active_generation) |active| return active;
        const loading = self.loading_generation orelse return null;
        return switch (loading.currentState()) {
            .loading, .ready => loading,
            .failed, .canceled => null,
        };
    }

    fn pathAt(self: *const FileIndex, i: usize) []const u8 {
        return self.searchableGeneration().?.pathAt(i);
    }

    fn kindAt(self: *const FileIndex, i: usize) CandidateKind {
        return self.searchableGeneration().?.kindAt(i);
    }

    fn buildFromSource(self: *FileIndex, alloc: Allocator, source: CandidateSource) !void {
        if (self.thread != null or self.loading_generation != null) return error.LoadInProgress;
        const generation_id = self.generation + 1;
        const generation = try Generation.create(alloc, generation_id);
        errdefer generation.destroy(alloc);
        try generation.fillProgressive(alloc, source, null);
        generation.finish(.ready);

        const previous = self.active_generation;
        self.active_generation = generation;
        self.generation = generation_id;
        self.initial_failed = false;
        if (previous) |active| active.destroy(alloc);
    }
};

const CandidateSource = union(enum) {
    file_raw: []const u8,
    typed: []const Candidate,

    fn iterator(self: CandidateSource) CandidateIterator {
        return switch (self) {
            .file_raw => |raw_list| .{ .file_raw = .{
                .separator = rawPathSeparator(raw_list),
                .iterator = std.mem.splitScalar(u8, raw_list, rawPathSeparator(raw_list)),
            } },
            .typed => |candidates| .{ .typed = .{ .candidates = candidates } },
        };
    }
};

const RawFileCandidateIterator = struct {
    separator: u8,
    iterator: std.mem.SplitIterator(u8, .scalar),

    fn next(self: *RawFileCandidateIterator) ?Candidate {
        const raw = self.iterator.next() orelse return null;
        const path = if (self.separator == '\n') std.mem.trimEnd(u8, raw, "\r") else raw;
        return .{ .path = path, .kind = .file };
    }
};

const TypedCandidateIterator = struct {
    candidates: []const Candidate,
    position: usize = 0,

    fn next(self: *TypedCandidateIterator) ?Candidate {
        if (self.position >= self.candidates.len) return null;
        const candidate = self.candidates[self.position];
        self.position += 1;
        return candidate;
    }
};

const CandidateIterator = union(enum) {
    file_raw: RawFileCandidateIterator,
    typed: TypedCandidateIterator,

    fn next(self: *CandidateIterator) ?Candidate {
        return switch (self.*) {
            .file_raw => |*iterator| iterator.next(),
            .typed => |*iterator| iterator.next(),
        };
    }
};

fn candidateKindMatchesStat(expected: CandidateKind, actual: std.Io.File.Kind) bool {
    return switch (expected) {
        .file => actual == .file or actual == .sym_link,
        .directory => actual == .directory,
    };
}

fn loaderThreadMain(
    generation: *Generation,
    alloc: Allocator,
    roots: []const []const u8,
    stop_requested: *std.atomic.Value(bool),
    allow_cache: bool,
) void {
    telemetry.log(.info, "core", .{}, "file index loader entered generation={d} worker_thread={d}", .{ generation.id, std.Thread.getCurrentId() });
    const outcome = loadGeneration(generation, alloc, roots, stop_requested, allow_cache);
    publishLoaderOutcomeAfterCleanup(generation, outcome);
}

fn loadGeneration(
    generation: *Generation,
    alloc: Allocator,
    roots: []const []const u8,
    stop_requested: *std.atomic.Value(bool),
    allow_cache: bool,
) LoaderOutcome {
    if (isStopRequested(stop_requested)) return .canceled;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();

    if (allow_cache) {
        if (file_index_cache.load(arena, roots) catch |err| blk: {
            if (err == error.OutOfMemory) return .{ .failed = .{ .stage = .discovery, .err = err } };
            telemetry.log(.warn, "core", .{}, "file index cache load failed generation={d} err={s}", .{ generation.id, @errorName(err) });
            break :blk null;
        }) |loaded_value| {
            var loaded = loaded_value;
            defer loaded.deinit(arena);
            generation.from_cache = true;
            generation.fillProgressive(alloc, .{ .typed = loaded.candidates }, stop_requested) catch |err| {
                if (err == error.Canceled or isStopRequested(stop_requested)) return .canceled;
                return .{ .failed = .{ .stage = .storage, .err = err } };
            };
            if (isStopRequested(stop_requested)) return .canceled;
            telemetry.log(.info, "core", .{}, "file index cache painted generation={d} count={d}", .{ generation.id, generation.count() });
            return .ready;
        }
    }

    const candidates = discoverScopeCandidates(arena, roots, stop_requested) catch |err| {
        if (err == error.Canceled or isStopRequested(stop_requested)) return .canceled;
        return .{ .failed = .{ .stage = .discovery, .err = err } };
    };

    // Persist before the fill so even a canceled publish leaves a warm cache.
    file_index_cache.save(arena, roots, candidates) catch |err| {
        telemetry.log(.warn, "core", .{}, "file index cache not saved generation={d} err={s}", .{ generation.id, @errorName(err) });
    };

    generation.fillProgressive(alloc, .{ .typed = candidates }, stop_requested) catch |err| {
        if (err == error.Canceled or isStopRequested(stop_requested)) return .canceled;
        return .{ .failed = .{ .stage = .storage, .err = err } };
    };
    if (isStopRequested(stop_requested)) return .canceled;
    return .ready;
}

/// Publishes the loader's terminal outcome only after its caller has released
/// every worker-owned temporary. The release store is deliberately the final
/// action so an acquire observer may join without waiting for worker cleanup.
fn publishLoaderOutcomeAfterCleanup(generation: *Generation, outcome: LoaderOutcome) void {
    switch (outcome) {
        .ready => telemetry.log(.info, "core", .{}, "file index generation ready generation={d} count={d} worker_cleanup=complete", .{ generation.id, generation.count() }),
        .failed => |failure| telemetry.log(.err, "core", .{}, "file index generation failed generation={d} stage={s} err={s} worker_cleanup=complete", .{ generation.id, @tagName(failure.stage), @errorName(failure.err) }),
        .canceled => telemetry.log(.info, "core", .{}, "file index generation canceled generation={d} worker_cleanup=complete", .{generation.id}),
    }
    generation.finish(outcome.terminalState());
    ui_wake.notify();
}

fn activeRootsAlloc(alloc: Allocator, scope: workspace_access.AccessScope) ![][]u8 {
    var roots: std.ArrayList([]u8) = .empty;
    errdefer {
        for (roots.items) |root| mem_utils.free(alloc, root);
        roots.deinit(alloc);
    }

    try roots.append(alloc, try mem_utils.dupe(alloc, scope.primary_directory));
    for (scope.additional_directories) |entry| {
        if (!entry.active) continue;
        var duplicate = false;
        for (roots.items) |root| {
            if (std.mem.eql(u8, root, entry.path)) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) try roots.append(alloc, try mem_utils.dupe(alloc, entry.path));
    }
    return roots.toOwnedSlice(alloc);
}

fn cloneRoots(alloc: Allocator, source: []const []const u8) ![][]u8 {
    var roots: std.ArrayList([]u8) = .empty;
    errdefer {
        for (roots.items) |root| mem_utils.free(alloc, root);
        roots.deinit(alloc);
    }
    for (source) |root| try roots.append(alloc, try mem_utils.dupe(alloc, root));
    return roots.toOwnedSlice(alloc);
}

fn freeRoots(alloc: Allocator, roots: []const []u8) void {
    for (roots) |root| mem_utils.free(alloc, root);
    mem_utils.free(alloc, roots);
}

fn rootsEqual(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

fn discoverScopeCandidates(
    alloc: Allocator,
    roots: []const []const u8,
    stop_requested: *std.atomic.Value(bool),
) ![]const Candidate {
    return discoverScopeCandidatesWithFallback(alloc, roots, stop_requested, false);
}

fn discoverScopeCandidatesWithFallback(
    alloc: Allocator,
    roots: []const []const u8,
    stop_requested: *std.atomic.Value(bool),
    force_fallback: bool,
) ![]const Candidate {
    if (isStopRequested(stop_requested)) return error.Canceled;

    var candidates: std.ArrayList(Candidate) = .empty;
    errdefer candidates.deinit(alloc);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(alloc);
    var kept: usize = 0;
    var succeeded: usize = 0;

    for (roots, 0..) |root_path, root_index| {
        if (isStopRequested(stop_requested)) return error.Canceled;
        if (kept >= max_indexed_files) break;
        const remaining = max_indexed_files - kept;

        const discovered = workspace_files.discoverCancellable(
            alloc,
            root_path,
            .{
                .candidate_cap = remaining,
                .force_fallback = force_fallback,
                .include_hidden = true,
                .include_untracked = true,
                .sort_paths = true,
                .git_worktree_is_authoritative = true,
            },
            stop_requested,
        ) catch |err| {
            if (err == error.Canceled or isStopRequested(stop_requested)) return error.Canceled;
            telemetry.log(.warn, "core", .{}, "file index root discovery omitted root={d} err={s}", .{ root_index, @errorName(err) });
            continue;
        };
        succeeded += 1;

        const discovered_directories: []const []const u8 = directories: {
            const result = workspace_files.discoverDirectoriesCancellable(
                alloc,
                root_path,
                .{
                    .candidate_cap = remaining,
                    .force_fallback = force_fallback,
                    .include_hidden = true,
                    .sort_paths = true,
                    .git_worktree_is_authoritative = true,
                },
                stop_requested,
            ) catch |err| {
                if (err == error.Canceled or isStopRequested(stop_requested)) return error.Canceled;
                telemetry.log(.warn, "core", .{}, "file index root directory discovery omitted root={d} err={s}", .{ root_index, @errorName(err) });
                break :directories &.{};
            };
            break :directories result.directories;
        };

        var root = std.Io.Dir.openDirAbsolute(io_mod.getIo(), root_path, .{}) catch |err| {
            telemetry.log(.warn, "core", .{}, "file index root admission omitted root={d} err={s}", .{ root_index, @errorName(err) });
            succeeded -= 1;
            continue;
        };
        defer root.close(io_mod.getIo());

        var file_cursor: usize = 0;
        var directory_cursor: usize = 0;
        while (nextSortedDiscoveredCandidate(
            discovered.files,
            discovered_directories,
            &file_cursor,
            &directory_cursor,
        )) |candidate| {
            if (isStopRequested(stop_requested)) return error.Canceled;
            if (kept >= max_indexed_files) break;
            if (workspace_files.pathContainsIgnoredDir(&.{".git"}, candidate.path)) continue;
            if (!text_utils.isTerminalSafe(candidate.path)) {
                telemetry.log(.debug, "core", .{}, "file index omitted unsafe candidate bytes={d} kind={s}", .{ candidate.path.len, @tagName(candidate.kind) });
                continue;
            }
            if (candidate.kind == .file) {
                const stat = root.statFile(io_mod.getIo(), candidate.path, .{ .follow_symlinks = false }) catch |err| {
                    telemetry.log(if (err == error.FileNotFound) .debug else .warn, "core", .{}, "file index omitted missing candidate bytes={d} err={s}", .{ candidate.path.len, @errorName(err) });
                    continue;
                };
                if (stat.kind != .file and stat.kind != .sym_link) continue;
            }

            if (try appendDiscoveredCandidate(
                alloc,
                &candidates,
                &seen,
                root_path,
                root_index,
                candidate.path,
                candidate.kind,
            )) kept += 1;
        }
    }

    if (succeeded == 0 and roots.len > 0) return error.FileNotFound;
    return candidates.toOwnedSlice(alloc);
}

fn nextSortedDiscoveredCandidate(
    files: []const []const u8,
    directories: []const []const u8,
    file_cursor: *usize,
    directory_cursor: *usize,
) ?Candidate {
    if (file_cursor.* >= files.len and directory_cursor.* >= directories.len) return null;
    if (directory_cursor.* >= directories.len or
        (file_cursor.* < files.len and std.mem.order(u8, files[file_cursor.*], directories[directory_cursor.*]) != .gt))
    {
        defer file_cursor.* += 1;
        return .{ .path = files[file_cursor.*], .kind = .file };
    }
    defer directory_cursor.* += 1;
    return .{ .path = directories[directory_cursor.*], .kind = .directory };
}

fn appendDiscoveredCandidate(
    alloc: Allocator,
    candidates: *std.ArrayList(Candidate),
    seen: *std.StringHashMapUnmanaged(void),
    root_path: []const u8,
    root_index: usize,
    relative: []const u8,
    kind: CandidateKind,
) !bool {
    const absolute = try std.fs.path.resolve(alloc, &.{ root_path, relative });
    if (!pathing.pathInside(root_path, absolute)) return false;

    const display = if (root_index == 0) relative else absolute;
    if (acceptedCandidate(.{ .path = display, .kind = kind }) == null) return false;

    const seen_entry = try seen.getOrPut(alloc, absolute);
    if (seen_entry.found_existing) return false;
    try candidates.append(alloc, .{ .path = display, .kind = kind });
    return true;
}

fn isStopRequested(stop_requested: ?*std.atomic.Value(bool)) bool {
    return if (stop_requested) |flag| flag.load(.seq_cst) else false;
}

const RawTotals = struct {
    /// Number of entries in `raw_list` that pass the filters and fit under
    /// `max_indexed_files`.
    n: u32,
    /// Sum of byte lengths of every kept path. The loader pre-allocates
    /// `paths_buf` and `lower_buf` to exactly this size.
    bytes: u32,
};

fn rawPathSeparator(raw_list: []const u8) u8 {
    return if (std.mem.findScalar(u8, raw_list, 0) != null) 0 else '\n';
}

fn acceptedCandidate(candidate: Candidate) ?Candidate {
    if (candidate.path.len == 0) return null;
    if (candidate.path.len > max_path_len) return null;
    if (!text_utils.isTerminalSafe(candidate.path)) return null;
    if (!file_picker_path.isRepresentable(candidate.path)) return null;
    if (candidate.kind == .directory and std.fs.path.isSep(candidate.path[candidate.path.len - 1])) return null;
    return candidate;
}

/// Applies fill-pass filters to size generation buffers before publication.
fn countAndSize(source: CandidateSource) RawTotals {
    var n: u32 = 0;
    var bytes: u32 = 0;

    var iter = source.iterator();
    while (iter.next()) |candidate| {
        const accepted = acceptedCandidate(candidate) orelse continue;
        if (n >= max_indexed_files) break;

        n += 1;
        bytes += @intCast(accepted.path.len);
    }

    return .{ .n = n, .bytes = bytes };
}

/// Returns an a-z presence bitmap. Non-ASCII input cannot cause false rejection.
fn alphaMask(bytes: []const u8) u32 {
    var m: u32 = 0;
    for (bytes) |b| {
        const lower = asciiToLower(b);
        if (lower >= 'a' and lower <= 'z') {
            m |= @as(u32, 1) << @intCast(lower - 'a');
        }
    }
    return m;
}

const non_ascii_mask: u32 = @as(u32, 1) << 31;
pub const max_search_results: usize = 64;

fn asciiToLower(b: u8) u8 {
    return if (b >= 'A' and b <= 'Z') b + 32 else b;
}

fn foldUtf8Into(bytes: []const u8, out: []u21) ?[]const u21 {
    var byte_index: usize = 0;
    var scalar_index: usize = 0;
    while (byte_index < bytes.len) {
        if (scalar_index >= out.len) return null;
        const sequence_len = std.unicode.utf8ByteSequenceLength(bytes[byte_index]) catch return null;
        const end = byte_index + sequence_len;
        if (end > bytes.len) return null;
        const codepoint = std.unicode.utf8Decode(bytes[byte_index..end]) catch return null;
        out[scalar_index] = unicode_simple_fold.fold(codepoint);
        scalar_index += 1;
        byte_index = end;
    }
    return out[0..scalar_index];
}

const QueryScratch = struct {
    folded: [max_path_len]u21,
    ascii: [max_path_len]u8,
};

const PreparedQuery = struct {
    folded: []const u21,
    ascii: ?[]const u8,
};

fn prepareQuery(query: []const u8, scratch: *QueryScratch) ?PreparedQuery {
    const folded = foldUtf8Into(query, &scratch.folded) orelse return null;
    for (folded, 0..) |scalar, index| {
        if (scalar > 0x7f) return .{ .folded = folded, .ascii = null };
        scratch.ascii[index] = @intCast(scalar);
    }
    return .{ .folded = folded, .ascii = scratch.ascii[0..folded.len] };
}

const FoldedPathScratch = struct {
    scalars: [max_path_len]u21,
    byte_offsets: [max_path_len + 1]u16,
};

const DecodedFoldedPath = struct {
    scalar_count: usize,
    basename_scalar_start: usize,
};

fn decodeFoldedPath(
    path: []const u8,
    basename_byte_start: usize,
    scratch: *FoldedPathScratch,
) ?DecodedFoldedPath {
    var byte_index: usize = 0;
    var scalar_index: usize = 0;
    var basename_scalar_start: ?usize = null;
    while (byte_index < path.len) {
        if (byte_index == basename_byte_start) basename_scalar_start = scalar_index;
        const sequence_len = std.unicode.utf8ByteSequenceLength(path[byte_index]) catch return null;
        const end = byte_index + sequence_len;
        if (end > path.len or scalar_index >= scratch.scalars.len) return null;
        const codepoint = std.unicode.utf8Decode(path[byte_index..end]) catch return null;
        scratch.byte_offsets[scalar_index] = @intCast(byte_index);
        scratch.scalars[scalar_index] = unicode_simple_fold.fold(codepoint);
        scalar_index += 1;
        byte_index = end;
    }
    if (byte_index == basename_byte_start) basename_scalar_start = scalar_index;
    scratch.byte_offsets[scalar_index] = @intCast(path.len);
    return .{
        .scalar_count = scalar_index,
        .basename_scalar_start = basename_scalar_start orelse return null,
    };
}

const MatchScore = struct {
    exact_fit: bool,
    basename_fit: bool,
    boundary_matches: usize,
    prefix: bool,
    first_position: usize,
    longest_run: usize,
    consecutive_matches: usize,
    gaps: usize,
};

/// Owns its prepared query without interior pointers. Names are borrowed only
/// during each call; scoring and highlighting share the indexed-search rules.
pub const NameQuery = struct {
    scratch: QueryScratch,
    len: usize,
    ascii: bool,
    ascii_mask: u32,

    pub const Score = MatchScore;

    pub fn init(query: []const u8) ?NameQuery {
        if (query.len > max_path_len) return null;
        var result: NameQuery = undefined;
        const prepared = prepareQuery(query, &result.scratch) orelse return null;
        result.len = prepared.folded.len;
        result.ascii = prepared.ascii != null;
        result.ascii_mask = if (prepared.ascii) |bytes| alphaMask(bytes) else 0;
        return result;
    }

    pub fn score(self: *const NameQuery, name: []const u8) ?Score {
        if (name.len == 0 or name.len > max_path_len) return null;
        if (self.len == 0) return matchScore(false, false, .{});
        for (name) |byte| {
            if (byte >= 0x80) {
                var scratch: FoldedPathScratch = undefined;
                return scoreFoldedMatch(name, 0, self.scratch.folded[0..self.len], &scratch);
            }
        }
        if (!self.ascii or alphaMask(name) & self.ascii_mask != self.ascii_mask) return null;
        var lower: [max_path_len]u8 = undefined;
        for (name, lower[0..name.len]) |byte, *folded| folded.* = asciiToLower(byte);
        return scoreAsciiMatch(name, lower[0..name.len], 0, self.scratch.ascii[0..self.len]);
    }

    pub fn better(self: *const NameQuery, left: Score, left_path: []const u8, right: Score, right_path: []const u8) bool {
        if (self.len > 0) {
            if (scoreBetter(left, right)) return true;
            if (scoreBetter(right, left)) return false;
            if (left_path.len != right_path.len) return left_path.len < right_path.len;
        }
        return std.mem.order(u8, left_path, right_path) == .lt;
    }

    /// Writes name-relative byte spans into caller-owned storage.
    pub fn match_spans(self: *const NameQuery, name: []const u8, out: []MatchSpan) SearchError!usize {
        if (self.len == 0) return 0;
        var scratch: FoldedPathScratch = undefined;
        var offsets: [max_path_len]u16 = undefined;
        var spans: [max_path_len]MatchSpan = undefined;
        const count = reconstructMatchSpans(name, 0, self.scratch.folded[0..self.len], &scratch, &offsets, &spans) orelse return error.InvalidIndexData;
        if (count > out.len) return error.NoSpaceLeft;
        @memcpy(out[0..count], spans[0..count]);
        return count;
    }
};

const SubsequenceFacts = struct {
    boundary_matches: usize = 0,
    prefix: bool = false,
    first_position: usize = 0,
    longest_run: usize = 0,
    consecutive_matches: usize = 0,
    gaps: usize = 0,
};

const RankedCandidate = struct {
    score: MatchScore,
    index: u32,
};

fn rankTopN(generation: *const Generation, total: usize, query: PreparedQuery, out: []u32) usize {
    const top_cap = out.len;

    var ranked: [max_search_results]RankedCandidate = undefined;
    var filled: usize = 0;
    var worst_slot: usize = 0;

    const query_ascii = query.ascii;
    const query_mask = if (query_ascii) |ascii| alphaMask(ascii) else 0;
    var scalar_scratch: FoldedPathScratch = undefined;

    var candidate_index: u32 = 0;
    while (candidate_index < total) : (candidate_index += 1) {
        const path_mask = generation.char_masks[candidate_index];
        const base_start = generation.basename_starts[candidate_index] - generation.offsets[candidate_index];
        const score = if ((path_mask & non_ascii_mask) == 0) ascii_path: {
            const ascii = query_ascii orelse continue;
            if ((path_mask & query_mask) != query_mask) continue;
            break :ascii_path scoreAsciiMatch(
                generation.pathAt(candidate_index),
                generation.lowerPathAt(candidate_index),
                base_start,
                ascii,
            );
        } else scoreFoldedMatch(generation.pathAt(candidate_index), base_start, query.folded, &scalar_scratch);
        const match_score = score orelse continue;
        const candidate: RankedCandidate = .{ .score = match_score, .index = candidate_index };

        if (filled < top_cap) {
            ranked[filled] = candidate;
            filled += 1;
            if (filled == top_cap) worst_slot = findWorstSlot(generation, ranked[0..filled]);
        } else if (rankedCandidateBetter(generation, candidate, ranked[worst_slot])) {
            ranked[worst_slot] = candidate;
            worst_slot = findWorstSlot(generation, ranked[0..filled]);
        }
    }

    sortRanked(generation, ranked[0..filled]);
    for (ranked[0..filled], 0..) |candidate, result_index| out[result_index] = candidate.index;
    return filled;
}

fn scoreAsciiMatch(
    path: []const u8,
    path_lower: []const u8,
    basename_start: u32,
    query: []const u8,
) ?MatchScore {
    const base_start: usize = basename_start;
    const basename = path_lower[base_start..];
    const exact_fit = std.mem.eql(u8, path_lower, query) or std.mem.eql(u8, basename, query);

    if (scoreAsciiRange(path, path_lower, base_start, query)) |facts| {
        return matchScore(exact_fit, true, facts);
    }
    const facts = scoreAsciiRange(path, path_lower, 0, query) orelse return null;
    return matchScore(exact_fit, false, facts);
}

noinline fn scoreAsciiRange(
    path: []const u8,
    path_lower: []const u8,
    range_start: usize,
    query: []const u8,
) ?SubsequenceFacts {
    if (query.len > path_lower.len - range_start) return null;

    var facts: SubsequenceFacts = .{};
    var query_index: usize = 0;
    var previous_position: usize = 0;
    var run_length: usize = 0;
    var position = range_start;
    while (position < path_lower.len and query_index < query.len) : (position += 1) {
        if (path_lower[position] != query[query_index]) continue;

        if (query_index == 0) {
            facts.first_position = position - range_start;
            facts.prefix = position == range_start;
            run_length = 1;
        } else if (position == previous_position + 1) {
            facts.consecutive_matches += 1;
            run_length += 1;
        } else {
            facts.gaps += position - previous_position - 1;
            run_length = 1;
        }
        facts.longest_run = @max(facts.longest_run, run_length);
        facts.boundary_matches += @intFromBool(isMatchBoundary(path, position));
        previous_position = position;
        query_index += 1;
    }
    return if (query_index == query.len) facts else null;
}

noinline fn scoreFoldedMatch(
    path: []const u8,
    basename_byte_start: u32,
    query: []const u21,
    scratch: *FoldedPathScratch,
) ?MatchScore {
    const base_start: usize = basename_byte_start;
    const decoded = decodeFoldedPath(path, base_start, scratch) orelse return null;
    const scalars = scratch.scalars[0..decoded.scalar_count];
    const basename_scalars = scalars[decoded.basename_scalar_start..];
    const exact_fit = std.mem.eql(u21, scalars, query) or std.mem.eql(u21, basename_scalars, query);

    if (scoreFoldedRange(path, scalars, scratch.byte_offsets[0 .. decoded.scalar_count + 1], decoded.basename_scalar_start, query)) |facts| {
        return matchScore(exact_fit, true, facts);
    }
    const facts = scoreFoldedRange(path, scalars, scratch.byte_offsets[0 .. decoded.scalar_count + 1], 0, query) orelse return null;
    return matchScore(exact_fit, false, facts);
}

fn scoreFoldedRange(
    path: []const u8,
    scalars: []const u21,
    byte_offsets: []const u16,
    range_start: usize,
    query: []const u21,
) ?SubsequenceFacts {
    if (query.len > scalars.len - range_start) return null;

    var facts: SubsequenceFacts = .{};
    var query_index: usize = 0;
    var previous_position: usize = 0;
    var run_length: usize = 0;
    var position = range_start;
    while (position < scalars.len and query_index < query.len) : (position += 1) {
        if (scalars[position] != query[query_index]) continue;

        if (query_index == 0) {
            facts.first_position = position - range_start;
            facts.prefix = position == range_start;
            run_length = 1;
        } else if (position == previous_position + 1) {
            facts.consecutive_matches += 1;
            run_length += 1;
        } else {
            facts.gaps += position - previous_position - 1;
            run_length = 1;
        }
        facts.longest_run = @max(facts.longest_run, run_length);
        facts.boundary_matches += @intFromBool(isMatchBoundary(path, byte_offsets[position]));
        previous_position = position;
        query_index += 1;
    }
    return if (query_index == query.len) facts else null;
}

fn matchScore(exact_fit: bool, basename_fit: bool, facts: SubsequenceFacts) MatchScore {
    return .{
        .exact_fit = exact_fit,
        .basename_fit = basename_fit,
        .boundary_matches = facts.boundary_matches,
        .prefix = facts.prefix,
        .first_position = facts.first_position,
        .longest_run = facts.longest_run,
        .consecutive_matches = facts.consecutive_matches,
        .gaps = facts.gaps,
    };
}

fn isMatchBoundary(path: []const u8, byte_index: usize) bool {
    if (byte_index == 0) return true;
    const previous = path[byte_index - 1];
    if (std.fs.path.isSep(previous) or previous == '-' or previous == '_' or previous == '.' or previous == ' ') return true;
    const current = path[byte_index];
    return previous >= 'a' and previous <= 'z' and current >= 'A' and current <= 'Z';
}

inline fn scoreBetter(left: MatchScore, right: MatchScore) bool {
    if (left.exact_fit != right.exact_fit) return left.exact_fit;
    if (left.basename_fit != right.basename_fit) return left.basename_fit;
    if (left.boundary_matches != right.boundary_matches) return left.boundary_matches > right.boundary_matches;
    if (left.prefix != right.prefix) return left.prefix;
    if (left.first_position != right.first_position) return left.first_position < right.first_position;
    if (left.longest_run != right.longest_run) return left.longest_run > right.longest_run;
    if (left.consecutive_matches != right.consecutive_matches) return left.consecutive_matches > right.consecutive_matches;
    if (left.gaps != right.gaps) return left.gaps < right.gaps;
    return false;
}

fn rankedCandidateBetter(generation: *const Generation, left: RankedCandidate, right: RankedCandidate) bool {
    if (scoreBetter(left.score, right.score)) return true;
    if (scoreBetter(right.score, left.score)) return false;
    const left_path = generation.pathAt(left.index);
    const right_path = generation.pathAt(right.index);
    if (left_path.len != right_path.len) return left_path.len < right_path.len;
    return std.mem.order(u8, left_path, right_path) == .lt;
}

fn findWorstSlot(generation: *const Generation, ranked: []const RankedCandidate) usize {
    var worst_slot: usize = 0;
    for (ranked[1..], 1..) |candidate, candidate_index| {
        if (rankedCandidateBetter(generation, ranked[worst_slot], candidate)) worst_slot = candidate_index;
    }
    return worst_slot;
}

fn sortRanked(generation: *const Generation, ranked: []RankedCandidate) void {
    var candidate_index: usize = 1;
    while (candidate_index < ranked.len) : (candidate_index += 1) {
        const candidate = ranked[candidate_index];
        var insertion_index = candidate_index;
        while (insertion_index > 0 and rankedCandidateBetter(generation, candidate, ranked[insertion_index - 1])) : (insertion_index -= 1) {
            ranked[insertion_index] = ranked[insertion_index - 1];
        }
        ranked[insertion_index] = candidate;
    }
}

fn reconstructMatchSpans(
    path: []const u8,
    basename_byte_start: u32,
    query: []const u21,
    path_scratch: *FoldedPathScratch,
    matched_offsets: *[max_path_len]u16,
    span_scratch: *[max_path_len]MatchSpan,
) ?usize {
    const decoded = decodeFoldedPath(path, basename_byte_start, path_scratch) orelse return null;
    const scalars = path_scratch.scalars[0..decoded.scalar_count];
    const byte_offsets = path_scratch.byte_offsets[0 .. decoded.scalar_count + 1];
    const matched_count = collectMatchOffsets(
        scalars,
        byte_offsets,
        decoded.basename_scalar_start,
        query,
        matched_offsets,
    ) orelse collectMatchOffsets(scalars, byte_offsets, 0, query, matched_offsets) orelse return null;
    return spansFromMatchedOffsets(path, matched_offsets[0..matched_count], span_scratch);
}

fn collectMatchOffsets(
    scalars: []const u21,
    byte_offsets: []const u16,
    range_start: usize,
    query: []const u21,
    out: *[max_path_len]u16,
) ?usize {
    if (query.len > scalars.len - range_start) return null;
    var query_index: usize = 0;
    var position = range_start;
    while (position < scalars.len and query_index < query.len) : (position += 1) {
        if (scalars[position] != query[query_index]) continue;
        out[query_index] = byte_offsets[position];
        query_index += 1;
    }
    return if (query_index == query.len) query_index else null;
}

fn spansFromMatchedOffsets(
    path: []const u8,
    matched_offsets: []const u16,
    out: *[max_path_len]MatchSpan,
) ?usize {
    var matched_index: usize = 0;
    var span_count: usize = 0;
    var cursor: usize = 0;
    while (cursor < path.len and matched_index < matched_offsets.len) {
        const cluster_start = cursor;
        const first = display_width.displayUnitAt(path, cursor);
        if (first.byte_len == 0) return null;
        cursor += first.byte_len;
        while (cursor < path.len) {
            const continuation = display_width.displayUnitAt(path, cursor);
            if (continuation.byte_len == 0) return null;
            if (continuation.cell_width != 0) break;
            cursor += continuation.byte_len;
        }
        const cluster_end = cursor;

        var cluster_matched = false;
        while (matched_index < matched_offsets.len and matched_offsets[matched_index] < cluster_end) {
            if (matched_offsets[matched_index] < cluster_start) return null;
            cluster_matched = true;
            matched_index += 1;
        }
        if (!cluster_matched) continue;

        if (span_count > 0 and out[span_count - 1].byte_end == cluster_start) {
            out[span_count - 1].byte_end = @intCast(cluster_end);
            continue;
        }
        out[span_count] = .{
            .byte_start = @intCast(cluster_start),
            .byte_end = @intCast(cluster_end),
        };
        span_count += 1;
    }
    if (matched_index != matched_offsets.len) return null;
    return span_count;
}

test "filename matcher ranks names and highlights original display sequences" {
    const names = [_][]const u8{ "zeta.txt", "beta.txt", "Ärger-file.txt", "Kelvin", "cafe\u{301}.txt" };
    const cases = [_]struct {
        query: []const u8,
        expected: []const []const u8,
        highlighted: []const u8,
    }{
        .{ .query = "ta", .expected = &.{ "beta.txt", "zeta.txt" }, .highlighted = "ta" },
        .{ .query = "ärf", .expected = &.{"Ärger-file.txt"}, .highlighted = "Ärf" },
        .{ .query = "klv", .expected = &.{"Kelvin"}, .highlighted = "Klv" },
        .{ .query = "ce", .expected = &.{"cafe\u{301}.txt"}, .highlighted = "ce\u{301}" },
        .{ .query = "nomatch", .expected = &.{}, .highlighted = "" },
    };
    const RankedName = struct { name: []const u8, score: NameQuery.Score };
    for (cases) |case| {
        const matcher = NameQuery.init(case.query).?;
        var ranked: [names.len]RankedName = undefined;
        var matched: usize = 0;
        for (names) |name| {
            if (matcher.score(name)) |score| {
                ranked[matched] = .{ .name = name, .score = score };
                matched += 1;
            }
        }
        std.mem.sort(RankedName, ranked[0..matched], &matcher, struct {
            fn less(ctx: *const NameQuery, left: RankedName, right: RankedName) bool {
                return ctx.better(left.score, left.name, right.score, right.name);
            }
        }.less);
        try std.testing.expectEqual(case.expected.len, matched);
        for (case.expected, ranked[0..matched]) |expected, result| {
            try std.testing.expectEqualStrings(expected, result.name);
            var spans: [max_path_len]MatchSpan = undefined;
            const span_count = try matcher.match_spans(result.name, &spans);
            var highlighted: [max_path_len]u8 = undefined;
            var used: usize = 0;
            for (spans[0..span_count]) |span| {
                const bytes = result.name[span.byte_start..span.byte_end];
                @memcpy(highlighted[used..][0..bytes.len], bytes);
                used += bytes.len;
            }
            try std.testing.expectEqualStrings(case.highlighted, highlighted[0..used]);
        }
    }
}

fn expectValidSearchSpans(result: SearchResult) !void {
    var previous_end: usize = 0;
    for (result.matched_spans) |span| {
        try std.testing.expect(span.byte_start < span.byte_end);
        try std.testing.expect(span.byte_start >= previous_end);
        try std.testing.expect(span.byte_end <= result.path.len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(result.path[span.byte_start..span.byte_end]));
        previous_end = span.byte_end;
    }
}

fn buildTyped(index: *FileIndex, alloc: Allocator, candidates: []const Candidate) !void {
    try index.buildFromSource(alloc, .{ .typed = candidates });
}

fn TestSearchBuffer(comptime capacity: usize) type {
    return struct {
        results: [capacity]SearchResult = undefined,
        spans: [capacity * max_path_len]MatchSpan = undefined,

        fn run(self: *@This(), index: *const FileIndex, query: []const u8) SearchError![]const SearchResult {
            const count = try index.searchTyped(query, &self.results, &self.spans);
            return self.results[0..count];
        }
    };
}

fn expectFirstSearchPath(raw: []const u8, query: []const u8, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    var index = FileIndex{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, raw);

    var search: TestSearchBuffer(8) = .{};
    const results = try search.run(&index, query);
    try std.testing.expect(results.len > 0);
    try std.testing.expectEqualStrings(expected, results[0].path);
}

fn containsCandidate(candidates: []const Candidate, path: []const u8, kind: CandidateKind) bool {
    for (candidates) |candidate| {
        if (candidate.kind == kind and std.mem.eql(u8, candidate.path, path)) return true;
    }
    return false;
}

fn runGitForFileIndexTest(alloc: Allocator, cwd: []const u8, args: []const []const u8) !void {
    const executable = workspace_files.trustedGitExecutable() orelse return test_tier.skip(.missing_tool, "git is unavailable");
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, executable);
    try argv.appendSlice(alloc, args);
    const result = try std.process.run(alloc, io_mod.getIo(), .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer mem_utils.free(alloc, result.stdout);
    defer mem_utils.free(alloc, result.stderr);
    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        .signal, .stopped, .unknown => return error.TestUnexpectedResult,
    }
}

test "buildFromRaw parses delimiters and rejects unsafe paths" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { raw: []const u8, expected: []const []const u8 }{
        .{ .raw = "src/main.zig\nsrc/core/shared/io.zig\nREADME.md\n", .expected = &.{ "src/main.zig", "src/core/shared/io.zig", "README.md" } },
        .{ .raw = "a/b.zig\x00CAMEL.md\x00", .expected = &.{ "a/b.zig", "CAMEL.md" } },
        .{ .raw = "safe-before\nnewline-path\r\nsafe-after\n", .expected = &.{ "safe-before", "newline-path", "safe-after" } },
        .{ .raw = "safe.txt\x00escape-\x1b[2J.txt\x00cr-path\r\x00invalid-\xff\x00other.txt\x00", .expected = &.{ "safe.txt", "other.txt" } },
    };
    for (cases) |case| {
        var index = FileIndex{};
        defer index.deinit(alloc);
        try index.buildFromRaw(alloc, case.raw);
        var results: [4]SearchResult = undefined;
        const count = try index.searchTyped("", &results, &.{});
        try std.testing.expectEqual(case.expected.len, count);
        try std.testing.expectEqual(case.expected.len, index.count());
        for (case.expected, results[0..count]) |expected, result| {
            try std.testing.expectEqualStrings(expected, result.path);
            try std.testing.expectEqual(CandidateKind.file, result.kind);
        }
    }
}

test "typed candidate build handles empty input and rejects unsafe paths" {
    const alloc = std.testing.allocator;

    var empty = FileIndex{};
    defer empty.deinit(alloc);
    try buildTyped(&empty, alloc, &.{});
    try std.testing.expectEqual(@as(usize, 0), empty.count());

    const long_path = "a" ** (max_path_len + 1);
    const candidates = [_]Candidate{
        .{ .path = "src/", .kind = .directory },
        .{ .path = "escape-\x1b[2J", .kind = .directory },
        .{ .path = "space \" dir", .kind = .directory },
        .{ .path = long_path, .kind = .file },
        .{ .path = "src", .kind = .directory },
        .{ .path = "README.md", .kind = .file },
    };

    var filtered = FileIndex{};
    defer filtered.deinit(alloc);
    try buildTyped(&filtered, alloc, &candidates);
    try std.testing.expectEqual(@as(usize, 3), filtered.count());
    try std.testing.expectEqualStrings("space \" dir", filtered.pathAt(0));
    try std.testing.expectEqual(CandidateKind.directory, filtered.kindAt(0));
    try std.testing.expectEqualStrings("src", filtered.pathAt(1));
    try std.testing.expectEqual(CandidateKind.directory, filtered.kindAt(1));
    try std.testing.expectEqualStrings("README.md", filtered.pathAt(2));
    try std.testing.expectEqual(CandidateKind.file, filtered.kindAt(2));
}

test "typed candidate publication exposes matching immutable kinds" {
    const alloc = std.testing.allocator;
    const candidates = [_]Candidate{
        .{ .path = "src", .kind = .directory },
        .{ .path = "src/wasm_term_main.zig", .kind = .file },
        .{ .path = "src/main.zig", .kind = .file },
        .{ .path = "docs", .kind = .directory },
        .{ .path = "README.md", .kind = .file },
    };
    var index = FileIndex{};
    defer index.deinit(alloc);
    try buildTyped(&index, alloc, &candidates);
    const generation = index.active_generation.?;
    index.active_generation = null;
    index.loading_generation = generation;
    generation.state.store(@intFromEnum(GenerationState.loading), .release);
    generation.ready_count.store(3, .release);
    try std.testing.expectEqual(@as(usize, 3), index.count());

    var search: TestSearchBuffer(5) = .{};
    const prefix = try search.run(&index, "");
    try std.testing.expectEqual(@as(usize, 3), prefix.len);
    for (candidates[0..3], prefix) |candidate, result| {
        try std.testing.expectEqualStrings(candidate.path, result.path);
        try std.testing.expectEqual(candidate.kind, result.kind);
    }
    const main_results = try search.run(&index, "main");
    try std.testing.expectEqual(@as(usize, 2), main_results.len);
    try std.testing.expectEqualStrings("src/main.zig", main_results[0].path);
    try std.testing.expectEqualStrings("src/wasm_term_main.zig", main_results[1].path);
    try std.testing.expectEqual(@as(usize, 0), (try search.run(&index, "docs")).len);
    try std.testing.expectEqual(@as(usize, 0), (try search.run(&index, "README")).len);

    for ([_]usize{ 4, 5 }) |published| {
        generation.ready_count.store(@intCast(published), .release);
        try std.testing.expectEqual(published, index.count());
        const candidate = candidates[published - 1];
        const results = try search.run(&index, candidate.path);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqualStrings(candidate.path, results[0].path);
        try std.testing.expectEqual(candidate.kind, results[0].kind);
    }
}

test "typed candidate cap is shared across files and directories" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const candidate_count = max_indexed_files + 1;
    const path_stride: usize = 32;
    const path_storage_len = try std.math.mul(usize, candidate_count, path_stride);
    const path_storage = try alloc.alloc(u8, path_storage_len);
    defer alloc.free(path_storage);
    const candidates = try alloc.alloc(Candidate, candidate_count);
    defer alloc.free(candidates);

    for (candidates, 0..) |*candidate, index| {
        const slot = path_storage[index * path_stride ..][0..path_stride];
        candidate.* = .{
            .path = try std.fmt.bufPrint(slot, "candidate-{d:0>6}", .{index}),
            .kind = if (index % 2 == 0) .file else .directory,
        };
    }

    var file_index = FileIndex{};
    defer file_index.deinit(alloc);
    try buildTyped(&file_index, alloc, candidates);

    try std.testing.expectEqual(max_indexed_files, file_index.count());
    try std.testing.expectEqualStrings("candidate-099999", file_index.pathAt(max_indexed_files - 1));
    try std.testing.expectEqual(CandidateKind.directory, file_index.kindAt(max_indexed_files - 1));
}

test "sorted discovery merge retains directories at the exact shared cap" {
    const files = try std.testing.allocator.alloc([]const u8, max_indexed_files);
    defer std.testing.allocator.free(files);
    // Only the unconsumed suffix is read at the final shared-cap slot.
    files[max_indexed_files - 1] = "z-file";
    const directories = [_][]const u8{"a-empty-directory"};
    var file_cursor: usize = max_indexed_files - 1;
    var directory_cursor: usize = 0;

    const candidate = nextSortedDiscoveredCandidate(files, &directories, &file_cursor, &directory_cursor).?;
    const saw_directory = candidate.kind == .directory;

    try std.testing.expect(saw_directory);
    try std.testing.expectEqual(max_indexed_files - 1, file_cursor);
    try std.testing.expectEqual(@as(usize, 1), directory_cursor);
}

test "ranking signals follow the accepted descending influence" {
    const cases = [_]struct {
        name: []const u8,
        raw: []const u8,
        query: []const u8,
        expected: []const u8,
    }{
        .{
            .name = "exact full path",
            .raw = "other/src/core/main.zig\nsrc/core/main.zig\n",
            .query = "src/core/main.zig",
            .expected = "src/core/main.zig",
        },
        .{
            .name = "exact basename",
            .raw = "src/main.zig.backup\nsrc/main.zig\n",
            .query = "main.zig",
            .expected = "src/main.zig",
        },
        .{
            .name = "basename",
            .raw = "core/guide.txt\ndocs/core-guide.txt\n",
            .query = "core",
            .expected = "docs/core-guide.txt",
        },
        .{
            .name = "path segment boundaries",
            .raw = "misc/scattered/memo.zig\nsrc/core/main.zig\n",
            .query = "scm",
            .expected = "src/core/main.zig",
        },
        .{
            .name = "basename prefix",
            .raw = "src/xwidget.zig\nsrc/widgetx.zig\n",
            .query = "wid",
            .expected = "src/widgetx.zig",
        },
        .{
            .name = "path prefix",
            .raw = "x/a/b\na/x/b\n",
            .query = "ab",
            .expected = "a/x/b",
        },
        .{
            .name = "earlier position",
            .raw = "src/xxidxx.zig\nsrc/xidxxx.zig\n",
            .query = "id",
            .expected = "src/xidxxx.zig",
        },
        .{
            .name = "consecutive run",
            .raw = "src/axbyc.zig\nsrc/abczz.zig\n",
            .query = "abc",
            .expected = "src/abczz.zig",
        },
        .{
            .name = "smaller gaps",
            .raw = "src/axxxbxc.zig\nsrc/axbxczz.zig\n",
            .query = "abc",
            .expected = "src/axbxczz.zig",
        },
        .{
            .name = "shorter path",
            .raw = "src/abc-long-name.txt\nsrc/abc.txt\n",
            .query = "abc",
            .expected = "src/abc.txt",
        },
    };

    for (cases) |case| {
        try expectFirstSearchPath(case.raw, case.query, case.expected);
    }
}

test "ranking resolves ties bytewise regardless of discovery order or candidate kind" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |reverse_order| {
        for ([_]bool{ false, true }) |reverse_kinds| {
            var candidates = [_]Candidate{
                .{ .path = "src/zeta.txt", .kind = if (reverse_kinds) .directory else .file },
                .{ .path = "src/beta.txt", .kind = if (reverse_kinds) .file else .directory },
            };
            if (reverse_order) std.mem.swap(Candidate, &candidates[0], &candidates[1]);
            var index = FileIndex{};
            defer index.deinit(alloc);
            try buildTyped(&index, alloc, &candidates);
            var results: [2]SearchResult = undefined;
            var spans: [8]MatchSpan = undefined;
            try std.testing.expectEqual(@as(usize, 2), try index.searchTyped("ta", &results, &spans));
            try std.testing.expectEqualStrings("src/beta.txt", results[0].path);
            try std.testing.expectEqualStrings("src/zeta.txt", results[1].path);
            try std.testing.expectEqual(if (reverse_kinds) CandidateKind.file else CandidateKind.directory, results[0].kind);
            try std.testing.expectEqual(if (reverse_kinds) CandidateKind.directory else CandidateKind.file, results[1].kind);
        }
    }
}

test "typed search preserves subsequences and original UTF-8 match spans" {
    const cases = [_]struct { raw: []const u8, query: []const u8, expected: []const u8, highlighted: []const u8 }{
        .{ .raw = "src/API-route.ts\nsrc/api_handler.ts\n", .query = "api-rt", .expected = "src/API-route.ts", .highlighted = "API-rt" },
        .{ .raw = "src/axaya.zig\x00src/alpha.zig\x00", .query = "aaa", .expected = "src/axaya.zig", .highlighted = "aaa" },
        .{ .raw = "docs/123.md\nsrc/main.zig\n", .query = "123", .expected = "docs/123.md", .highlighted = "123" },
        .{ .raw = "docs/Ärger-Kelvin.txt\x00docs/kettle.txt\x00", .query = "ärgk", .expected = "docs/Ärger-Kelvin.txt", .highlighted = "ÄrgK" },
        .{ .raw = "docs/Ärger-Kelvin.txt\x00docs/kettle.txt\x00", .query = "kelvin", .expected = "docs/Ärger-Kelvin.txt", .highlighted = "Kelvin" },
        .{ .raw = "src/core/workspace\nsrc/core/workspace/file_index.zig\nsrc/core/workspace/workspace_files.zig\n", .query = "FIIDX", .expected = "src/core/workspace/file_index.zig", .highlighted = "fiidx" },
    };
    for (cases) |case| {
        var index = FileIndex{};
        defer index.deinit(std.testing.allocator);
        try index.buildFromRaw(std.testing.allocator, case.raw);
        var results: [4]SearchResult = undefined;
        var spans: [32]MatchSpan = undefined;
        try std.testing.expectEqual(@as(usize, 1), try index.searchTyped(case.query, &results, &spans));
        try std.testing.expectEqualStrings(case.expected, results[0].path);
        try expectValidSearchSpans(results[0]);
        var highlighted: [max_path_len]u8 = undefined;
        var used: usize = 0;
        for (results[0].matched_spans) |span| {
            const bytes = results[0].path[span.byte_start..span.byte_end];
            @memcpy(highlighted[used..][0..bytes.len], bytes);
            used += bytes.len;
        }
        try std.testing.expectEqualStrings(case.highlighted, highlighted[0..used]);
    }
}

test "search uses Unicode 17 simple folding and preserves raw spelling" {
    const alloc = std.testing.allocator;
    var index = FileIndex{};
    defer index.deinit(alloc);

    try index.buildFromRaw(alloc, "docs/Ärger-file.txt\x00docs/Σigma.txt\x00docs/ςigma-final.txt\x00docs/Kelvin.txt\x00docs/kettle.txt\x00");

    var search: TestSearchBuffer(8) = .{};
    const arger_results = try search.run(&index, "ärger");
    try std.testing.expectEqual(@as(usize, 1), arger_results.len);
    try std.testing.expectEqualStrings("docs/Ärger-file.txt", arger_results[0].path);

    const sigma_results = try search.run(&index, "σigma");
    try std.testing.expectEqual(@as(usize, 2), sigma_results.len);
    try std.testing.expectEqualStrings("docs/Σigma.txt", sigma_results[0].path);

    const kelvin_results = try search.run(&index, "kelvin");
    try std.testing.expectEqual(@as(usize, 1), kelvin_results.len);
    try std.testing.expectEqualStrings("docs/Kelvin.txt", kelvin_results[0].path);

    const ascii_k_results = try search.run(&index, "k");
    try std.testing.expectEqual(@as(usize, 2), ascii_k_results.len);
    var saw_kelvin = false;
    for (ascii_k_results) |result| {
        if (std.mem.eql(u8, result.path, "docs/Kelvin.txt")) saw_kelvin = true;
    }
    try std.testing.expect(saw_kelvin);

    const kelvin_query_results = try search.run(&index, "K");
    try std.testing.expectEqual(@as(usize, 2), kelvin_query_results.len);
    var saw_ascii_k = false;
    for (kelvin_query_results) |result| {
        if (std.mem.eql(u8, result.path, "docs/kettle.txt")) saw_ascii_k = true;
    }
    try std.testing.expect(saw_ascii_k);

    // Normalization and full case folding stay out of scope.
    var plain: FileIndex = .{};
    defer plain.deinit(alloc);
    try plain.buildFromRaw(alloc, "Ärger.txt\x00Fuß.txt\x00");
    try std.testing.expectEqual(@as(usize, 0), (try search.run(&plain, "A\u{0308}rger")).len);
    try std.testing.expectEqual(@as(usize, 0), (try search.run(&plain, "Fuss")).len);
}

test "typed spans keep combining display sequences intact" {
    const alloc = std.testing.allocator;
    var index = FileIndex{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "docs/Cafe\u{0301}-note.txt\x00");

    var results: [2]SearchResult = undefined;
    var spans: [16]MatchSpan = undefined;
    try std.testing.expectEqual(@as(usize, 1), try index.searchTyped("e\u{0301}n", &results, &spans));
    try std.testing.expectEqualStrings("docs/Cafe\u{0301}-note.txt", results[0].path);
    try expectValidSearchSpans(results[0]);
    try std.testing.expectEqual(@as(usize, 2), results[0].matched_spans.len);
    const first = results[0].matched_spans[0];
    try std.testing.expectEqualStrings("e\u{0301}", results[0].path[first.byte_start..first.byte_end]);

    try std.testing.expectEqual(@as(usize, 1), try index.searchTyped("\u{0301}", &results, &spans));
    try std.testing.expectEqual(@as(usize, 1), results[0].matched_spans.len);
    const combining = results[0].matched_spans[0];
    try std.testing.expectEqualStrings("e\u{0301}", results[0].path[combining.byte_start..combining.byte_end]);
}

test "typed search returns no results for invalid UTF-8 absent and overlong queries" {
    const alloc = std.testing.allocator;
    var index = FileIndex{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "docs/Ärger.txt\x00" ++ ("a" ** max_path_len) ++ "\x00");

    var results: [4]SearchResult = undefined;
    var spans: [16]MatchSpan = undefined;
    try std.testing.expectEqual(@as(usize, 0), try index.searchTyped("\xff", &results, &spans));
    try std.testing.expectEqual(@as(usize, 0), try index.searchTyped("\xc3", &results, &spans));
    try std.testing.expectEqual(@as(usize, 0), try index.searchTyped("not-present", &results, &spans));
    try std.testing.expectEqual(@as(usize, 0), try index.searchTyped(("a" ** max_path_len) ++ "b", &results, &spans));
}

test "interleaved typed searches keep generation and prior caller metadata stable" {
    const alloc = std.testing.allocator;
    var index = FileIndex{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "src/main.zig\x00docs/Ärger.txt\x00src/core/file_index.zig\x00");

    const generation = index.active_generation.?;
    const paths_before = try alloc.dupe(u8, generation.paths_buf);
    defer alloc.free(paths_before);
    const lower_before = try alloc.dupe(u8, generation.lower_buf);
    defer alloc.free(lower_before);

    var first_results: [4]SearchResult = undefined;
    var first_spans: [16]MatchSpan = undefined;
    const first_count = try index.searchTyped("mn", &first_results, &first_spans);
    try std.testing.expectEqual(@as(usize, 1), first_count);
    try std.testing.expectEqualStrings("src/main.zig", first_results[0].path);
    const first_span_count = first_results[0].matched_spans.len;
    var saved_spans: [first_spans.len]MatchSpan = undefined;
    @memcpy(saved_spans[0..first_span_count], first_results[0].matched_spans);

    var repeated_results: [4]SearchResult = undefined;
    var repeated_spans: [16]MatchSpan = undefined;
    const repeated_count = try index.searchTyped("mn", &repeated_results, &repeated_spans);
    try std.testing.expectEqual(first_count, repeated_count);
    for (first_results[0..first_count], repeated_results[0..repeated_count]) |first_result, repeated_result| {
        try std.testing.expectEqualStrings(first_result.path, repeated_result.path);
        try std.testing.expectEqualSlices(MatchSpan, first_result.matched_spans, repeated_result.matched_spans);
    }

    var second_results: [4]SearchResult = undefined;
    var second_spans: [16]MatchSpan = undefined;
    try std.testing.expectEqual(@as(usize, 1), try index.searchTyped("är", &second_results, &second_spans));
    try std.testing.expectEqualStrings("docs/Ärger.txt", second_results[0].path);

    try std.testing.expectEqualStrings("src/main.zig", first_results[0].path);
    try std.testing.expectEqualSlices(MatchSpan, saved_spans[0..first_span_count], first_results[0].matched_spans);
    try expectValidSearchSpans(first_results[0]);
    try std.testing.expectEqualSlices(u8, paths_before, generation.paths_buf);
    try std.testing.expectEqualSlices(u8, lower_before, generation.lower_buf);
}

test "typed search reports insufficient caller span storage" {
    const alloc = std.testing.allocator;
    var index = FileIndex{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "src/axbyc.zig\x00");

    var results: [1]SearchResult = undefined;
    var spans: [2]MatchSpan = undefined;
    try std.testing.expectError(error.NoSpaceLeft, index.searchTyped("abc", &results, &spans));
}

test "Unicode search compares mixed basename and full-path scores" {
    const alloc = std.testing.allocator;
    var index = FileIndex{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "docs/Ärger.txt\x00Ärger/docs.txt\x00");

    var search: TestSearchBuffer(4) = .{};
    const results = try search.run(&index, "ärger");
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("docs/Ärger.txt", results[0].path);
    try std.testing.expectEqualStrings("Ärger/docs.txt", results[1].path);
}

test "search caps ranked results at 64 even with larger output" {
    const alloc = std.testing.allocator;
    var raw_builder: std.Io.Writer.Allocating = .init(alloc);
    errdefer raw_builder.deinit();

    var i: usize = 0;
    while (i < 80) : (i += 1) {
        try raw_builder.writer.print("src/match-{d:0>3}.zig\n", .{i});
    }

    const raw = try raw_builder.toOwnedSlice();
    defer alloc.free(raw);

    var index = FileIndex{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, raw);

    var search: TestSearchBuffer(80) = .{};
    const results = try search.run(&index, "match");
    try std.testing.expectEqual(@as(usize, 64), results.len);

    const generation = index.active_generation.?;
    const paths_start = @intFromPtr(generation.paths_buf.ptr);
    const paths_end = paths_start + generation.paths_buf.len;

    i = 0;
    while (i < results.len) : (i += 1) {
        const ptr = @intFromPtr(results[i].path.ptr);
        try std.testing.expect(ptr >= paths_start);
        try std.testing.expect(ptr + results[i].path.len <= paths_end);

        var expected_buf: [32]u8 = undefined;
        const expected = try std.fmt.bufPrint(&expected_buf, "src/match-{d:0>3}.zig", .{i});
        try std.testing.expectEqualStrings(expected, results[i].path);
        try std.testing.expectEqual(CandidateKind.file, results[i].kind);
        try expectValidSearchSpans(results[i]);
    }
}

test "persisted file index paints a stale preview and the real scan replaces it" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture: test_env.LeaseHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    // A nested worktree keeps the repository containing tmpDir from deciding
    // which fixture paths Git admits.
    try runGitForFileIndexTest(alloc, fixture.root, &.{ "init", "--quiet" });
    const zio = io_mod.getIo();
    var work_dir = try fixture.tmp.dir.openDir(zio, "workspace", .{});
    defer work_dir.close(zio);
    for ([_][]const u8{ "main.zig", "lib.zig" }) |name| {
        var file = try work_dir.createFile(zio, name, .{ .truncate = true });
        file.close(zio);
    }
    const scope = workspace_access.AccessScope.primaryOnly(fixture.root);
    const roots = [_][]const u8{fixture.root};

    var first = FileIndex{};
    defer first.deinit(alloc);
    try first.ensureScopeEpoch(alloc, scope, 1);
    try waitForGenerationState(first.loading_generation.?, .ready);
    try std.testing.expect(try first.joinThreadIfDone(alloc));
    try std.testing.expect(first.thread == null);
    try std.testing.expectEqual(@as(usize, 2), first.count());
    var cached = (try file_index_cache.loadFrom(alloc, fixture.home, &roots)).?;
    defer cached.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), cached.candidates.len);
    try std.testing.expect(containsCandidate(cached.candidates, "main.zig", .file));
    try std.testing.expect(containsCandidate(cached.candidates, "lib.zig", .file));

    var added = try work_dir.createFile(zio, "added.zig", .{ .truncate = true });
    added.close(zio);

    var second = FileIndex{};
    defer second.deinit(alloc);
    try second.ensureScopeEpoch(alloc, scope, 2);
    try waitForGenerationState(second.loading_generation.?, .ready);
    try std.testing.expect(second.loading_generation.?.from_cache);
    try std.testing.expect(try second.joinThreadIfDone(alloc));
    try std.testing.expectEqual(@as(usize, 2), second.count());
    var search: TestSearchBuffer(4) = .{};
    try std.testing.expectEqual(@as(usize, 0), (try search.run(&second, "added.zig")).len);
    try std.testing.expect(second.thread != null);

    try waitForGenerationState(second.loading_generation.?, .ready);
    try std.testing.expect(!second.loading_generation.?.from_cache);
    try std.testing.expect(try second.joinThreadIfDone(alloc));
    try std.testing.expectEqual(@as(usize, 3), second.count());
    const results = try search.run(&second, "added.zig");
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("added.zig", results[0].path);
    try std.testing.expectEqual(CandidateKind.file, results[0].kind);
    try std.testing.expectEqual(.ready, second.currentState());
    try std.testing.expect(second.thread == null);
    try std.testing.expect(!try second.joinThreadIfDone(alloc));
}

test "scope discovery emits primary-relative and added-absolute paths in root order" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "primary");
    try tmp.dir.createDirPath(io_mod.getIo(), "shared/nested");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "primary/main.zig", .{ .truncate = true });
        file.close(io_mod.getIo());
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "shared/nested/lib.zig", .{ .truncate = true });
        file.close(io_mod.getIo());
    }
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared);
    const shared_file = try std.fs.path.join(alloc, &.{ shared, "nested/lib.zig" });
    defer alloc.free(shared_file);
    const shared_directory = try std.fs.path.join(alloc, &.{ shared, "nested" });
    defer alloc.free(shared_directory);
    const roots = [_][]const u8{ primary, shared };
    var stop_requested = std.atomic.Value(bool).init(false);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const candidates = try discoverScopeCandidatesWithFallback(arena_state.allocator(), &roots, &stop_requested, true);

    var index = FileIndex{};
    defer index.deinit(alloc);
    try buildTyped(&index, alloc, candidates);
    try std.testing.expectEqual(@as(usize, 3), index.count());
    try std.testing.expectEqualStrings("main.zig", index.pathAt(0));
    try std.testing.expectEqual(CandidateKind.file, index.kindAt(0));
    try std.testing.expectEqualStrings(shared_directory, index.pathAt(1));
    try std.testing.expectEqual(CandidateKind.directory, index.kindAt(1));
    try std.testing.expectEqualStrings(shared_file, index.pathAt(2));
    try std.testing.expectEqual(CandidateKind.file, index.kindAt(2));
}

test "production scope admits tracked untracked hidden and direct directory candidates" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires POSIX symlink fixtures and subprocesses");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "root/.hidden");
    try tmp.dir.createDirPath(io_mod.getIo(), "root/nested/deep");
    try tmp.dir.createDirPath(io_mod.getIo(), "root/ignored-dir");
    try tmp.dir.createDirPath(io_mod.getIo(), "root/empty-dir");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "root/.gitignore", .{ .truncate = true });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "ignored.txt\nignored-dir/\n");
    }
    const file_paths = [_][]const u8{
        "root/tracked.txt",
        "root/untracked.txt",
        "root/.hidden/tracked.txt",
        "root/.hidden/untracked.txt",
        "root/nested/deep/item.txt",
        "root/ignored.txt",
        "root/ignored-dir/item.txt",
    };
    for (file_paths) |path| {
        var file = try tmp.dir.createFile(io_mod.getIo(), path, .{ .truncate = true });
        file.close(io_mod.getIo());
    }
    for (0..40) |index| {
        var path_storage: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_storage, "root/z-file-{d:0>2}.txt", .{index});
        var file = try tmp.dir.createFile(io_mod.getIo(), path, .{ .truncate = true });
        file.close(io_mod.getIo());
    }
    if (comptime @import("builtin").os.tag != .windows) {
        try tmp.dir.symLink(std.testing.io, "nested", "root/linked-dir", .{ .is_directory = true });
    }

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "root");
    defer alloc.free(root);
    try runGitForFileIndexTest(alloc, root, &.{ "init", "--quiet" });
    try runGitForFileIndexTest(alloc, root, &.{ "add", ".gitignore", "tracked.txt", ".hidden/tracked.txt" });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var stop_requested = std.atomic.Value(bool).init(false);
    const candidates = try discoverScopeCandidates(arena_state.allocator(), &.{root}, &stop_requested);

    try std.testing.expect(containsCandidate(candidates, "tracked.txt", .file));
    try std.testing.expect(containsCandidate(candidates, "untracked.txt", .file));
    try std.testing.expect(containsCandidate(candidates, ".hidden/tracked.txt", .file));
    try std.testing.expect(containsCandidate(candidates, ".hidden/untracked.txt", .file));
    try std.testing.expect(containsCandidate(candidates, ".hidden", .directory));
    try std.testing.expect(containsCandidate(candidates, "nested/deep/item.txt", .file));
    try std.testing.expect(containsCandidate(candidates, "nested/deep", .directory));
    try std.testing.expect(containsCandidate(candidates, "nested", .directory));
    try std.testing.expect(containsCandidate(candidates, "linked-dir", .file));
    try std.testing.expect(!containsCandidate(candidates, "linked-dir", .directory));
    try std.testing.expect(!containsCandidate(candidates, "ignored.txt", .file));
    try std.testing.expect(!containsCandidate(candidates, "ignored-dir", .directory));
    try std.testing.expect(containsCandidate(candidates, "empty-dir", .directory));
    for (candidates) |candidate| {
        try std.testing.expect(!workspace_files.pathContainsIgnoredDir(&.{".git"}, candidate.path));
    }

    var index = FileIndex{};
    defer index.deinit(alloc);
    try buildTyped(&index, alloc, candidates);
    var search: TestSearchBuffer(32) = .{};
    const empty_results = try search.run(&index, "");
    var includes_directory = false;
    for (empty_results) |result| includes_directory = includes_directory or result.kind == .directory;
    try std.testing.expect(includes_directory);
}

test "scope discovery deduplicates overlapping roots and tolerates one failed root" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "primary/nested");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "primary/nested/item.txt", .{ .truncate = true });
        file.close(io_mod.getIo());
    }
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const nested = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary/nested");
    defer alloc.free(nested);
    const missing = try std.fs.path.join(alloc, &.{ primary, "missing" });
    defer alloc.free(missing);
    const roots = [_][]const u8{ primary, nested, missing };
    var stop_requested = std.atomic.Value(bool).init(false);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const candidates = try discoverScopeCandidatesWithFallback(arena_state.allocator(), &roots, &stop_requested, true);

    var index = FileIndex{};
    defer index.deinit(alloc);
    try buildTyped(&index, alloc, candidates);
    try std.testing.expectEqual(@as(usize, 2), index.count());
    try std.testing.expectEqualStrings("nested", index.pathAt(0));
    try std.testing.expectEqual(CandidateKind.directory, index.kindAt(0));
    try std.testing.expectEqualStrings("nested/item.txt", index.pathAt(1));
    try std.testing.expectEqual(CandidateKind.file, index.kindAt(1));
}

test "typed current candidate validation rejects missing and changed kinds" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "primary/folder");
    try tmp.dir.createDirPath(io_mod.getIo(), "primary/directory-to-file");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "primary/file.txt", .{ .truncate = true });
        file.close(io_mod.getIo());
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "primary/file-to-directory", .{ .truncate = true });
        file.close(io_mod.getIo());
    }
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);

    var index = FileIndex{};
    defer index.deinit(alloc);
    index.roots = try cloneRoots(alloc, &.{primary});

    try std.testing.expect(index.isCurrentCandidateKind("file.txt", .file));
    try std.testing.expect(!index.isCurrentCandidateKind("file.txt", .directory));
    try std.testing.expect(index.isCurrentCandidateKind("folder", .directory));
    try std.testing.expect(!index.isCurrentCandidateKind("folder", .file));
    try std.testing.expect(!index.isCurrentCandidateKind("missing", .file));
    try std.testing.expect(!index.isCurrentCandidateKind("unsafe\x1b", .file));

    try tmp.dir.deleteFile(io_mod.getIo(), "primary/file-to-directory");
    try tmp.dir.createDir(io_mod.getIo(), "primary/file-to-directory", .default_dir);
    try std.testing.expect(!index.isCurrentCandidateKind("file-to-directory", .file));
    try std.testing.expect(index.isCurrentCandidateKind("file-to-directory", .directory));

    try tmp.dir.deleteDir(io_mod.getIo(), "primary/directory-to-file");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "primary/directory-to-file", .{ .truncate = true });
        file.close(io_mod.getIo());
    }
    try std.testing.expect(!index.isCurrentCandidateKind("directory-to-file", .directory));
    try std.testing.expect(index.isCurrentCandidateKind("directory-to-file", .file));
}

test "typed current candidate validation keeps symlinks as file references" {
    if (comptime @import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "requires unprivileged symlink creation");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "primary/target-dir");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "primary/target.txt", .{ .truncate = true });
        file.close(io_mod.getIo());
    }
    try tmp.dir.symLink(std.testing.io, "target.txt", "primary/file-link", .{ .is_directory = false });
    try tmp.dir.symLink(std.testing.io, "target-dir", "primary/directory-link", .{ .is_directory = true });
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);

    var index = FileIndex{};
    defer index.deinit(alloc);
    index.roots = try cloneRoots(alloc, &.{primary});

    try std.testing.expect(index.isCurrentCandidateKind("file-link", .file));
    try std.testing.expect(!index.isCurrentCandidateKind("file-link", .directory));
    try std.testing.expect(index.isCurrentCandidateKind("directory-link", .file));
    try std.testing.expect(!index.isCurrentCandidateKind("directory-link", .directory));
}

test "current candidate rejects an added-root selection after scope removal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "primary");
    try tmp.dir.createDirPath(io_mod.getIo(), "shared");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "shared/item.txt", .{ .truncate = true });
        file.close(io_mod.getIo());
    }
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared);
    const shared_file = try std.fs.path.join(alloc, &.{ shared, "item.txt" });
    defer alloc.free(shared_file);
    const entries = [_]workspace_access.Entry{.{
        .path = @constCast(shared),
        .saved = true,
        .command_line = false,
        .available = true,
        .active = true,
    }};

    var index = FileIndex{};
    defer index.deinit(alloc);
    index.roots = try activeRootsAlloc(alloc, .{
        .primary_directory = primary,
        .additional_directories = &entries,
    });
    try std.testing.expect(index.isCurrentCandidateKind(shared_file, .file));

    freeRoots(alloc, index.roots);
    index.roots = try activeRootsAlloc(alloc, workspace_access.AccessScope.primaryOnly(primary));
    try std.testing.expect(!index.isCurrentCandidateKind(shared_file, .file));
}

const TestLoaderGate = struct {
    started: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    cleanup_started: std.Io.Event = .unset,
    cleanup_release: std.Io.Event = .is_set,
    cleanup_finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    publish_count: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    outcome: GenerationState,

    fn unblock(self: *TestLoaderGate) void {
        self.release.set(std.testing.io);
        self.cleanup_release.set(std.testing.io);
    }
};

fn testLoaderThread(generation: *Generation, gate: *TestLoaderGate) void {
    gate.started.set(std.testing.io);
    gate.release.waitUncancelable(std.testing.io);
    gate.cleanup_started.set(std.testing.io);
    gate.cleanup_release.waitUncancelable(std.testing.io);
    gate.cleanup_finished.store(true, .release);
    _ = gate.publish_count.fetchAdd(1, .seq_cst);
    const outcome: LoaderOutcome = switch (gate.outcome) {
        .loading => unreachable,
        .ready => .ready,
        .failed => .{ .failed = .{ .stage = .storage, .err = error.TestLoaderFailure } },
        .canceled => .canceled,
    };
    publishLoaderOutcomeAfterCleanup(generation, outcome);
}

fn waitForTestFlag(event: *std.Io.Event) !void {
    try event.waitTimeout(std.testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
}

fn waitForGenerationState(generation: *Generation, expected: GenerationState) !void {
    try waitForTestFlag(&generation.test_finished);
    try std.testing.expectEqual(expected, generation.currentState());
}

const TestReapAttempt = struct {
    index: *FileIndex,
    alloc: Allocator,
    finished: std.Io.Event = .unset,
    visible_changed: bool = false,
};

fn testReapThread(attempt: *TestReapAttempt) void {
    attempt.visible_changed = attempt.index.joinThreadIfDone(attempt.alloc) catch |err| @panic(@errorName(err));
    attempt.finished.set(std.testing.io);
}

fn expectReapReturnsDuringCleanup(index: *FileIndex, alloc: Allocator, gate: *TestLoaderGate) !void {
    var attempt: TestReapAttempt = .{ .index = index, .alloc = alloc };
    const thread = try io_mod.spawnThread(.{}, testReapThread, .{&attempt});
    waitForTestFlag(&attempt.finished) catch |err| {
        gate.unblock();
        thread.join();
        return err;
    };
    thread.join();
    try std.testing.expect(!attempt.visible_changed);
    try std.testing.expect(!gate.cleanup_release.isSet());
}

fn installTestLoader(
    index: *FileIndex,
    alloc: Allocator,
    raw_list: []const u8,
    gate: *TestLoaderGate,
) !*Generation {
    const generation_id = index.generation + 1;
    const generation = try Generation.create(alloc, generation_id);
    errdefer generation.destroy(alloc);
    try generation.fillProgressive(alloc, .{ .file_raw = raw_list }, null);

    index.loading_generation = generation;
    index.generation = generation_id;
    index.thread = io_mod.spawnThread(.{}, testLoaderThread, .{ generation, gate }) catch |err| {
        index.loading_generation = null;
        return err;
    };
    waitForTestFlag(&gate.started) catch |err| {
        gate.unblock();
        index.thread.?.join();
        index.thread = null;
        index.loading_generation = null;
        return err;
    };
    return generation;
}

test "current candidate uses pending scope while refresh is coalesced" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "primary");
    try tmp.dir.createDirPath(io_mod.getIo(), "shared");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "shared/item.txt", .{ .truncate = true });
        file.close(io_mod.getIo());
    }
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared);
    const shared_file = try std.fs.path.join(alloc, &.{ shared, "item.txt" });
    defer alloc.free(shared_file);

    var index = FileIndex{};
    defer index.deinit(alloc);
    index.roots = try cloneRoots(alloc, &.{ primary, shared });
    var gate: TestLoaderGate = .{ .outcome = .canceled };
    defer gate.unblock();
    _ = try installTestLoader(&index, alloc, "item.txt\x00", &gate);
    try std.testing.expect(index.isCurrentCandidateKind(shared_file, .file));

    try index.refreshScopeEpoch(alloc, workspace_access.AccessScope.primaryOnly(primary), 0);

    try std.testing.expect(!index.isCurrentCandidateKind(shared_file, .file));
    index.requestStop();
    gate.release.set(std.testing.io);
    try waitForGenerationState(index.loading_generation.?, .canceled);
    try std.testing.expect(!try index.joinThreadIfDone(alloc));
}

fn checkBuildFromRawAllocationFailures(alloc: Allocator) !void {
    var index = FileIndex{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "one.txt\x00two.txt\x00");
}

fn checkBuildFromCandidatesAllocationFailures(alloc: Allocator) !void {
    const candidates = [_]Candidate{
        .{ .path = "src", .kind = .directory },
        .{ .path = "src/main.zig", .kind = .file },
    };
    var index = FileIndex{};
    defer index.deinit(alloc);
    try buildTyped(&index, alloc, &candidates);
}

test "file and typed builders free partial state across allocation failures" {
    inline for (.{ checkBuildFromRawAllocationFailures, checkBuildFromCandidatesAllocationFailures }) |build| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, build, .{});
    }
}

test "kind buffer allocation failure retains the existing index" {
    const alloc = std.testing.allocator;
    var index = FileIndex{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "existing.txt\x00");

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 6 });
    try std.testing.expectError(
        error.OutOfMemory,
        index.buildFromRaw(failing.allocator(), "replacement.txt\x00other.txt\x00"),
    );
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 1), index.count());
    try std.testing.expectEqualStrings("existing.txt", index.pathAt(0));
    try std.testing.expectEqual(CandidateKind.file, index.kindAt(0));
}

test "terminal publication follows worker cleanup before ready and failed reap" {
    const alloc = std.testing.allocator;
    for ([_]GenerationState{ .ready, .failed }) |outcome| {
        var index = FileIndex{};
        defer index.deinit(alloc);
        try index.buildFromRaw(alloc, "stable.txt\x00");
        const previous = index.active_generation.?;
        var gate: TestLoaderGate = .{ .outcome = outcome };
        defer gate.unblock();
        gate.cleanup_release.reset();
        const replacement = try installTestLoader(&index, alloc, "replacement.txt\x00", &gate);
        gate.release.set(std.testing.io);
        try waitForTestFlag(&gate.cleanup_started);

        try std.testing.expect(!gate.cleanup_finished.load(.acquire));
        try std.testing.expectEqual(GenerationState.loading, replacement.currentState());
        try expectReapReturnsDuringCleanup(&index, alloc, &gate);
        try std.testing.expect(index.thread != null);
        try std.testing.expect(index.active_generation.? == previous);
        try std.testing.expectEqual(State.ready, index.currentState());
        try std.testing.expectEqual(@as(usize, 1), index.count());

        gate.cleanup_release.set(std.testing.io);
        try waitForGenerationState(replacement, outcome);
        try std.testing.expect(gate.cleanup_finished.load(.acquire));
        try std.testing.expectEqual(@as(u8, 1), gate.publish_count.load(.seq_cst));
        try std.testing.expectEqual(outcome == .ready, try index.joinThreadIfDone(alloc));
        try std.testing.expect(index.thread == null);
        try std.testing.expect(index.loading_generation == null);
        try std.testing.expect(index.active_generation.? == if (outcome == .ready) replacement else previous);
        try std.testing.expectEqual(State.ready, index.currentState());
        try std.testing.expectEqual(@as(usize, 1), index.count());
        var search: TestSearchBuffer(1) = .{};
        const results = try search.run(&index, if (outcome == .ready) "replacement" else "stable");
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqualStrings(if (outcome == .ready) "replacement.txt" else "stable.txt", results[0].path);
        try std.testing.expect(!try index.joinThreadIfDone(alloc));
    }
}

test "active generation remains exclusive while replacement loads and is adopted once" {
    const alloc = std.testing.allocator;
    var index = FileIndex{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "old-one.txt\x00old-two.txt\x00");
    const old_generation = index.active_generation.?;

    var gate: TestLoaderGate = .{ .outcome = .ready };
    defer gate.unblock();
    const replacement = try installTestLoader(&index, alloc, "new-one.txt\x00new-two.txt\x00", &gate);
    replacement.ready_count.store(1, .release);

    var search: TestSearchBuffer(4) = .{};
    var results = try search.run(&index, "");
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("old-one.txt", results[0].path);
    try std.testing.expectEqualStrings("old-two.txt", results[1].path);
    const borrowed_path = results[0].path;
    try std.testing.expect(!try index.joinThreadIfDone(alloc));
    try std.testing.expectEqualStrings("old-one.txt", borrowed_path);
    try std.testing.expect(index.active_generation.? == old_generation);

    replacement.ready_count.store(2, .release);
    gate.release.set(std.testing.io);
    try waitForGenerationState(replacement, .ready);
    results = try search.run(&index, "");
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("old-one.txt", results[0].path);
    try std.testing.expect(try index.joinThreadIfDone(alloc));
    try std.testing.expect(index.thread == null);
    try std.testing.expect(index.active_generation.? == replacement);
    try std.testing.expect(index.active_generation.? != old_generation);
    results = try search.run(&index, "");
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("new-one.txt", results[0].path);
    try std.testing.expectEqualStrings("new-two.txt", results[1].path);
    try std.testing.expect(!try index.joinThreadIfDone(alloc));
}

test "initial allocation failure reports failure and a later load retries" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture: test_env.LeaseHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    try runGitForFileIndexTest(alloc, fixture.root, &.{ "init", "--quiet" });
    try test_env.writeTempFile(&fixture.tmp, "workspace/retry.txt", "retry");

    var index = FileIndex{};
    defer index.deinit(alloc);
    index.roots = try cloneRoots(alloc, &.{fixture.root});
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, index.startLoad(failing.allocator()));
    try std.testing.expectEqual(State.failed, index.currentState());
    try std.testing.expectEqual(@as(usize, 0), index.count());

    try std.testing.expect(try index.startLoad(alloc));
    try waitForGenerationState(index.loading_generation.?, .ready);
    try std.testing.expect(try index.joinThreadIfDone(alloc));
    try std.testing.expectEqual(State.ready, index.currentState());
    var search: TestSearchBuffer(1) = .{};
    const results = try search.run(&index, "retry");
    try std.testing.expectEqual(@as(usize, 1), index.count());
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("retry.txt", results[0].path);
}

test "latest and identical refresh roots coalesce without a second loader" {
    const alloc = std.testing.allocator;
    var index = FileIndex{};
    defer index.deinit(alloc);
    index.roots = try cloneRoots(alloc, &.{"/primary"});
    var gate: TestLoaderGate = .{ .outcome = .canceled };
    defer gate.unblock();
    _ = try installTestLoader(&index, alloc, "item.txt\x00", &gate);
    var entries = [_]workspace_access.Entry{.{
        .path = @constCast("/shared"),
        .saved = true,
        .command_line = false,
        .available = true,
        .active = true,
    }};
    const scope: workspace_access.AccessScope = .{
        .primary_directory = "/primary",
        .additional_directories = &entries,
    };
    try index.refreshScopeEpoch(alloc, scope, 0);
    const first_pending = index.pending_scope.?.roots;
    try index.refreshScopeEpoch(alloc, scope, 0);
    try std.testing.expect(index.pending_scope.?.roots.ptr == first_pending.ptr);
    try index.refresh(alloc);
    try std.testing.expectEqual(@as(usize, 2), index.pending_scope.?.roots.len);
    try std.testing.expectEqualStrings("/shared", index.pending_scope.?.roots[1]);
    try std.testing.expect(index.pending_scope.?.roots.ptr == first_pending.ptr);

    entries[0].path = @constCast("/latest");
    try index.refreshScopeEpoch(alloc, scope, 0);
    try std.testing.expectEqualStrings("/latest", index.pending_scope.?.roots[1]);
    try std.testing.expectEqual(@as(usize, 1), index.generation);

    index.requestStop();
    gate.release.set(std.testing.io);
    try waitForGenerationState(index.loading_generation.?, .canceled);
    try std.testing.expect(!try index.joinThreadIfDone(alloc));
    try std.testing.expect(index.thread == null);
}

test "failed generation starts one queued refresh after reap" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture: test_env.LeaseHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    try runGitForFileIndexTest(alloc, fixture.root, &.{ "init", "--quiet" });
    try test_env.writeTempFile(&fixture.tmp, "workspace/queued.txt", "queued");

    var index = FileIndex{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "stable.txt\x00");
    index.roots = try cloneRoots(alloc, &.{fixture.root});
    var gate: TestLoaderGate = .{ .outcome = .failed };
    defer gate.unblock();
    const failed = try installTestLoader(&index, alloc, "discarded.txt\x00", &gate);
    const previous_active = index.active_generation.?;
    try index.refresh(alloc);
    gate.release.set(std.testing.io);
    try waitForGenerationState(failed, .failed);
    try std.testing.expect(!try index.joinThreadIfDone(alloc));
    try std.testing.expectEqual(@as(usize, 3), index.generation);
    try std.testing.expect(index.thread != null);

    try waitForGenerationState(index.loading_generation.?, .ready);
    try std.testing.expect(try index.joinThreadIfDone(alloc));
    try std.testing.expect(index.active_generation.? != previous_active);
    try std.testing.expectEqual(@as(usize, 1), index.count());
    var search: TestSearchBuffer(1) = .{};
    const results = try search.run(&index, "queued");
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("queued.txt", results[0].path);
    try std.testing.expect(index.thread == null);
    try std.testing.expect(!try index.joinThreadIfDone(alloc));
    try std.testing.expectEqual(@as(usize, 3), index.generation);
}

test "stop before and after completion suppresses queued work" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |stop_before_completion| {
        var index = FileIndex{};
        defer index.deinit(alloc);
        index.roots = try cloneRoots(alloc, &.{"/primary"});
        const outcome: GenerationState = if (stop_before_completion) .canceled else .ready;
        var gate: TestLoaderGate = .{ .outcome = outcome };
        defer gate.unblock();
        const loading = try installTestLoader(&index, alloc, "finished.txt\x00", &gate);
        try index.refresh(alloc);
        if (stop_before_completion) index.requestStop();
        gate.release.set(std.testing.io);
        try waitForGenerationState(loading, outcome);
        if (!stop_before_completion) index.requestStop();
        try std.testing.expectEqual(!stop_before_completion, try index.joinThreadIfDone(alloc));
        try std.testing.expect(index.thread == null);
        try std.testing.expectEqual(@as(usize, 1), index.generation);
        try std.testing.expect(index.pending_scope != null);
        if (!stop_before_completion) try std.testing.expectEqualStrings("finished.txt", index.pathAt(0));
    }
}

test "deinit cancels and joins one loader while suppressing queued refresh" {
    const alloc = std.testing.allocator;
    var index = FileIndex{};
    index.roots = try cloneRoots(alloc, &.{"/primary"});
    index.pending_scope = .{ .roots = try cloneRoots(alloc, &.{ "/primary", "/queued" }), .epoch = 0 };
    const loading = try Generation.create(alloc, 1);
    index.loading_generation = loading;
    index.generation = 1;

    var observed_stop = std.atomic.Value(bool).init(false);
    const WaitForStop = struct {
        fn run(
            generation: *Generation,
            stop_requested: *std.atomic.Value(bool),
            observed: *std.atomic.Value(bool),
        ) void {
            while (!stop_requested.load(.seq_cst)) std.atomic.spinLoopHint();
            observed.store(true, .release);
            generation.finish(.canceled);
        }
    };
    index.thread = try io_mod.spawnThread(.{}, WaitForStop.run, .{ loading, &index.stop_requested, &observed_stop });

    index.deinit(alloc);

    try std.testing.expect(observed_stop.load(.acquire));
    try std.testing.expect(index.stop_requested.load(.seq_cst));
    try std.testing.expect(index.thread == null);
    try std.testing.expect(index.loading_generation == null);
    try std.testing.expect(index.active_generation == null);
    try std.testing.expect(index.pending_scope == null);
}

test "file index raw-list and Unicode query bytes remain bounded" {
    try std.testing.fuzz({}, fuzzRawListAndQuery, .{
        .corpus = &.{
            "safe.txt\x00ärger",
            "escape-\x1b[2J.txt\x00\xff",
            "Ärger-file.txt\x00ärger",
            "docs/Kelvin.txt\x00k",
            "src/core/file_index.zig\x00fiidx",
            "docs/Cafe\u{0301}.txt\x00e\u{0301}",
            "src/axaya.zig\x00aaa",
            "truncated.txt\x00\xc3",
        },
    });
}

fn fuzzRawListAndQuery(_: void, smith: *std.testing.Smith) !void {
    var bytes: [4096]u8 = undefined;
    const len: usize = @intCast(smith.slice(&bytes));
    const split = len / 2;

    var index = FileIndex{};
    defer index.deinit(std.testing.allocator);
    try index.buildFromRaw(std.testing.allocator, bytes[0..split]);

    var typed_results: [8]SearchResult = undefined;
    var span_storage: [8 * max_path_len]MatchSpan = undefined;
    const typed_count = try index.searchTyped(bytes[split..len], &typed_results, &span_storage);
    for (typed_results[0..typed_count]) |typed| {
        try std.testing.expect(typed.path.len <= max_path_len);
        try std.testing.expect(text_utils.isTerminalSafe(typed.path));
        try std.testing.expectEqual(CandidateKind.file, typed.kind);
        try expectValidSearchSpans(typed);
    }
}

test "file picker readable revision captures one prefix and survives equal count replacement" {
    const alloc = std.testing.allocator;
    var index: FileIndex = .{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "a.txt\x00b.txt\x00c.txt\x00");
    const first = index.active_generation.?;
    first.scope_epoch = 7;
    first.ready_count.store(1, .release);
    const revision = index.readableRevision();
    first.ready_count.store(3, .release);
    var results: [4]SearchResult = undefined;
    var spans: [16]MatchSpan = undefined;
    try std.testing.expectEqual(@as(usize, 1), try index.searchAtRevision(revision, "txt", &results, &spans));
    try std.testing.expectEqualStrings("a.txt", results[0].path);
    try std.testing.expectEqual(@as(u64, 7), revision.scope_epoch);
    try std.testing.expectEqual(@as(usize, 3), index.readableRevision().count);
    try index.buildFromRaw(alloc, "d.txt\x00e.txt\x00f.txt\x00");
    try std.testing.expect(index.readableRevision().generation != revision.generation);
    try std.testing.expectError(error.InvalidIndexData, index.searchAtRevision(revision, "txt", &results, &spans));
}

test "file picker pending scope coalesces epochs through A B A and failed refresh" {
    const alloc = std.testing.allocator;
    var index: FileIndex = .{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "stable.txt\x00");
    index.active_generation.?.scope_epoch = 1;
    index.scope_epoch = 1;
    index.roots = try cloneRoots(alloc, &.{"/A"});
    var gate: TestLoaderGate = .{ .outcome = .canceled };
    defer gate.unblock();
    _ = try installTestLoader(&index, alloc, "discarded.txt\x00", &gate);
    try index.refreshScopeEpoch(alloc, workspace_access.AccessScope.primaryOnly("/A"), 1);
    try index.refreshScopeEpoch(alloc, workspace_access.AccessScope.primaryOnly("/B"), 2);
    try index.refreshScopeEpoch(alloc, workspace_access.AccessScope.primaryOnly("/A"), 3);
    try std.testing.expectEqual(@as(u64, 3), index.pending_scope.?.epoch);
    try index.refreshScopeEpoch(alloc, workspace_access.AccessScope.primaryOnly("/A"), 4);
    try std.testing.expectEqual(@as(u64, 4), index.pending_scope.?.epoch);
    const pending = index.pending_scope.?.roots.ptr;
    try index.refreshScopeEpoch(alloc, workspace_access.AccessScope.primaryOnly("/A"), 4);
    try std.testing.expectEqual(pending, index.pending_scope.?.roots.ptr);
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, index.refreshScopeEpoch(failing.allocator(), workspace_access.AccessScope.primaryOnly("/C"), 5));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(u64, 1), index.readableRevision().scope_epoch);
    try std.testing.expectEqual(@as(u64, 4), index.pending_scope.?.epoch);
    try std.testing.expectEqualStrings("/A", index.pending_scope.?.roots[0]);
    index.requestStop();
    gate.release.set(std.testing.io);
    try waitForGenerationState(index.loading_generation.?, .canceled);
    try std.testing.expect(!try index.joinThreadIfDone(alloc));
}
