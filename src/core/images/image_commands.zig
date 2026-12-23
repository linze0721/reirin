const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const image_attachments = @import("image_attachments.zig");
const types = @import("../shared/types.zig");
const input_runtime = @import("../input/runtime.zig");
const test_tier = @import("test_tier");
const localized_text = @import("../i18n/localized_text.zig");
const app_state = @import("../app/app_state.zig");

const InsertImageResult = enum { inserted, rejected, input_full };
const ImageSourceLifetime = enum { retained, temporary };

fn writeInputFullNotice(app: anytype) !void {
    try app.writeDomainNotice(.{
        .topic = "images",
        .tone = .neutral,
        .body = localized_text.text(.app_input, "image_input_full"),
    }, true);
}

pub fn Commands(comptime App: type) type {
    return struct {
        pub fn attachPath(app: *App, trimmed: []const u8) !void {
            const image = image_attachments.loadUserImageAttachment(
                app.alloc,
                app_state.state(app).workspace_root,
                trimmed,
            ) catch |err| {
                const body = switch (err) {
                    error.UnsupportedImageType => localized_text.text(.app_input, "image_unsupported"),
                    error.FileNotFound => localized_text.text(.app_input, "image_missing"),
                    error.ImageTooLarge => localized_text.text(.app_input, "image_too_large"),
                    else => localized_text.format(.app_input, "image_attach_failed", &.{.{ .string = @errorName(err) }}),
                };
                try app.writeDomainNotice(.{ .topic = "images", .tone = .@"error", .body = body }, true);
                return;
            };
            switch (try insertImageAtCursor(App, app, image, .retained)) {
                .inserted => {},
                .rejected => return,
                .input_full => {
                    try writeInputFullNotice(app);
                    return;
                },
            }

            try app.writeDomainNotice(.{ .topic = "images", .tone = .neutral, .body = localized_text.format(.app_input, "image_attached", &.{.{ .string = std.fs.path.basename(image.path) }}) }, true);
        }

        pub fn clearPending(app: *App) !void {
            app.clearPendingImages();
            try app.writeDomainNotice(.{ .topic = "images", .tone = .neutral, .body = localized_text.text(.app_input, "images_cleared") }, true);
        }

        pub fn attachClipboard(app: *App, report_unsupported: bool) !void {
            var loaded = image_attachments.loadClipboardImageAttachment(app.alloc) catch |err| {
                if (err == error.NoClipboardImage) {
                    try app.writeDomainNotice(.{ .topic = "images", .tone = .neutral, .body = localized_text.text(.app_input, "image_clipboard_empty") }, true);
                } else if (err == error.Unsupported) {
                    if (report_unsupported) try app.writeDomainNotice(.{ .topic = "images", .tone = .neutral, .body = localized_text.text(.app_input, "image_clipboard_unsupported") }, true);
                } else {
                    try app.writeDomainNotice(.{ .topic = "images", .tone = .@"error", .body = localized_text.format(.app_input, "image_clipboard_failed", &.{.{ .string = @errorName(err) }}) }, true);
                }
                return;
            };
            defer loaded.deinit(app.alloc);
            switch (try insertImageAtCursor(App, app, loaded.takeAttachment(), .temporary)) {
                .inserted => app.shell.render_requests.request(.footer),
                .rejected => {},
                .input_full => try writeInputFullNotice(app),
            }
        }

        fn insertImageAtCursor(
            comptime A: type,
            app: *A,
            image: types.ImageAttachment,
            source_lifetime: ImageSourceLifetime,
        ) !InsertImageResult {
            var attached = image;
            var owns_attached = true;
            defer if (owns_attached) image_attachments.discardImageAttachment(app.alloc, attached);

            const id = app.peekNextImageId();
            _ = try std.math.add(usize, id, 1);
            attached.id = id;

            var buf: [32]u8 = undefined;
            const placeholder = image_attachments.formatImagePlaceholder(&buf, id) catch unreachable;
            const max_input_len = if (comptime @hasDecl(A, "input_limits"))
                A.input_limits.composer_bytes
            else
                A.input_byte_limit;
            if (!app.input_runtime.insertionState().canInsert(placeholder.len, max_input_len)) {
                return .input_full;
            }

            try app.input_runtime.edit_state.input.ensureUnusedCapacity(
                app.alloc,
                placeholder.len,
            );
            try app.pending_images.ensureUnusedCapacity(app.alloc, 1);
            try app.input_runtime.entities.image_tokens.ensureUnusedCapacity(app.alloc, 1);
            switch (try image_attachments.captureImageAttachmentForAdmission(A, app, &attached)) {
                .captured => {},
                .rejected => return .rejected,
            }
            if (source_lifetime == .temporary) {
                const snapshot_path = attached.snapshot_path orelse return error.MissingImageSnapshot;
                const display_path = try app.alloc.dupe(u8, snapshot_path);
                app.alloc.free(attached.path);
                attached.path = display_path;
            }

            const raw_start = app.input_runtime.edit_state.cursor;
            app.input_runtime.vertical_navigation.reset();
            app.input_runtime.insertionState().insertSliceAssumeCapacity(
                app.alloc,
                placeholder,
            );
            app.input_runtime.entities.registerImageTokenAssumeCapacity(.{
                .id = id,
                .span = .{
                    .raw_start = raw_start,
                    .raw_end = raw_start + placeholder.len,
                },
            });
            if (app.pending_images.items.len > 0) {
                std.debug.assert(app.pending_images.items[app.pending_images.items.len - 1].id < attached.id);
            }
            app.pending_images.appendAssumeCapacity(attached);
            const committed_id = app.nextImageId();
            std.debug.assert(committed_id == id);
            app.input_runtime.historyBoundary(app.alloc);
            owns_attached = false;
            return .inserted;
        }
    };
}

const FakeApp = struct {
    pub const input_byte_limit: usize = 4096;

    alloc: std.mem.Allocator,
    workspace_root: []const u8 = "/",
    pending_images: std.ArrayList(types.ImageAttachment) = .empty,
    transcript: std.ArrayList(u8) = .empty,
    next_image_id_counter: usize = 1,
    input_runtime: input_runtime.Runtime = .{},
    last_tone: ?types.NoticeTone = null,
    notice_count: usize = 0,
    capture_error: ?anyerror = null,
    snapshot_dir: ?[]const u8 = null,

    fn deinit(self: *FakeApp) void {
        self.clearPendingImages();
        self.pending_images.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
    }

    fn clearPendingImages(self: *FakeApp) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        image_attachments.discardImageSnapshots(self.alloc, self.pending_images.items);
        for (self.pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.pending_images.clearRetainingCapacity();
    }

    pub fn writeDomainNotice(self: *FakeApp, notice: types.SemanticNotice, _: bool) !void {
        self.notice_count += 1;
        self.last_tone = notice.tone;
        const body = try notice.body.render(self.alloc, .en);
        defer self.alloc.free(body);
        try self.transcript.appendSlice(self.alloc, body);
        try self.transcript.append(self.alloc, '\n');
    }

    fn text(self: *const FakeApp) []const u8 {
        return self.transcript.items;
    }

    fn nextImageId(self: *FakeApp) usize {
        return image_attachments.allocateImageId(&self.next_image_id_counter);
    }

    fn peekNextImageId(self: *const FakeApp) usize {
        return self.next_image_id_counter;
    }

    pub fn captureImageAttachment(self: *FakeApp, attachment: *types.ImageAttachment) !void {
        if (self.capture_error) |err| return err;
        const snapshot_dir = self.snapshot_dir orelse return;
        try image_attachments.captureImageSnapshot(self.alloc, attachment, snapshot_dir);
    }
};

fn expectTranscriptContains(app: *const FakeApp, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, app.text(), needle) != null);
}

pub fn writeTestImage(tmp: *std.testing.TmpDir, name: []const u8) !void {
    var file = try tmp.dir.createFile(std.testing.io, name, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nrest");
}

fn realTmpPath(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, name);
}

fn ownedTestAttachment(alloc: std.mem.Allocator, path: []const u8) !types.ImageAttachment {
    return .{
        .path = try mem_utils.dupe(alloc, path),
        .media_type = try mem_utils.dupe(alloc, "image/png"),
    };
}

fn testClipboardImage(
    alloc: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    source_dir_name: []const u8,
) !image_attachments.ClipboardImageAttachment {
    try tmp.dir.createDir(std.testing.io, source_dir_name, .default_dir);
    const source_sub_path = try std.fs.path.join(alloc, &.{ source_dir_name, "clipboard.png" });
    defer mem_utils.free(alloc, source_sub_path);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = source_sub_path,
        .data = "\x89PNG\r\n\x1a\nclipboard",
    });
    const source_path = try realTmpPath(alloc, tmp, source_sub_path);
    defer mem_utils.free(alloc, source_path);
    return .{
        .attachment = try image_attachments.loadImageAttachment(alloc, source_path),
        .source_dir = try realTmpPath(alloc, tmp, source_dir_name),
    };
}

fn countSnapshotFiles(snapshot_dir: []const u8) !usize {
    var dir = std.Io.Dir.openDirAbsolute(std.testing.io, snapshot_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(std.testing.io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(std.testing.io)) |entry| {
        if (entry.kind == .file) count += 1;
    }
    return count;
}

test "path and clipboard insertion recover from provider size rejection without mutating the draft" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "provider-too-large.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\n");
        try file.setLength(std.testing.io, image_attachments.max_image_bytes + 1);
    }
    try writeTestImage(&tmp, "next.png");

    const rejected_path = try realTmpPath(alloc, &tmp, "provider-too-large.png");
    defer alloc.free(rejected_path);
    const next_path = try realTmpPath(alloc, &tmp, "next.png");
    defer alloc.free(next_path);
    const root = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.fs.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var app = FakeApp{
        .alloc = alloc,
        .next_image_id_counter = 8,
        .snapshot_dir = snapshot_dir,
    };
    defer app.deinit();
    var existing = try ownedTestAttachment(alloc, "/tmp/existing.png");
    existing.id = 7;
    try app.pending_images.append(alloc, existing);
    try app.input_runtime.edit_state.input.appendSlice(alloc, "draft [Image #7]");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Commands(FakeApp).attachPath(&app, rejected_path);

    try std.testing.expectEqualStrings("draft [Image #7]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 7), app.pending_images.items[0].id);
    try std.testing.expectEqualStrings("/tmp/existing.png", app.pending_images.items[0].path);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.last_tone.?);
    try std.testing.expectEqualStrings(
        "image exceeds the 20 MiB limit\n",
        app.text(),
    );
    try std.testing.expectEqual(@as(usize, 0), try countSnapshotFiles(snapshot_dir));

    app.transcript.clearRetainingCapacity();
    try Commands(FakeApp).attachPath(&app, next_path);

    try std.testing.expectEqual(@as(usize, 2), app.pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 8), app.pending_images.items[1].id);
    try std.testing.expect(std.mem.find(u8, app.input_runtime.edit_state.input.items, "[Image #8]") != null);
    try std.testing.expectEqual(@as(usize, 1), try countSnapshotFiles(snapshot_dir));
}

test "attachPath rejects when placeholder is one byte too long without mutating input or metadata" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "full.png");

    const path = try realTmpPath(alloc, &tmp, "full.png");
    defer alloc.free(path);

    var app = FakeApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendNTimes(alloc, 'x', FakeApp.input_byte_limit - "[Image #1]".len + 1);
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    const before = try alloc.dupe(u8, app.input_runtime.edit_state.input.items);
    defer alloc.free(before);

    try Commands(FakeApp).attachPath(&app, path);

    try std.testing.expectEqualStrings(before, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.next_image_id_counter);
    try expectTranscriptContains(&app, "input is full");
    try tmp.dir.access(std.testing.io, "full.png", .{});
}

fn checkImageInsertionAllocationFailureIsAtomic(
    failing: *std.testing.FailingAllocator,
    fail_offset: ?usize,
    allocation_count: *usize,
) !void {
    const alloc = failing.allocator();
    var app = FakeApp{ .alloc = alloc };
    defer app.deinit();
    app.next_image_id_counter = 7;

    const image = try ownedTestAttachment(alloc, "/tmp/reserved.png");
    const start_alloc_index = failing.alloc_index;
    if (fail_offset) |offset| {
        failing.fail_index = try std.math.add(
            usize,
            start_alloc_index,
            offset,
        );
    }

    _ = Commands(FakeApp).insertImageAtCursor(FakeApp, &app, image, .retained) catch |err| {
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
        try std.testing.expectEqual(@as(usize, 0), app.pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.image_tokens.items.len);
        try std.testing.expectEqual(@as(usize, 7), app.next_image_id_counter);
        return err;
    };

    allocation_count.* = failing.alloc_index - start_alloc_index;
    try std.testing.expectEqualStrings("[Image #7]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 8), app.next_image_id_counter);
}

test "insertImageAtCursor stays atomic across allocation failures" {
    var probe = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var allocation_count: usize = 0;
    try checkImageInsertionAllocationFailureIsAtomic(
        &probe,
        null,
        &allocation_count,
    );
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..allocation_count) |fail_offset| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{},
        );
        var ignored_count: usize = 0;
        checkImageInsertionAllocationFailureIsAtomic(
            &failing,
            fail_offset,
            &ignored_count,
        ) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        };
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "insertImageAtCursor rejects image id overflow without mutation" {
    const alloc = std.testing.allocator;
    var app = FakeApp{ .alloc = alloc };
    defer app.deinit();
    app.next_image_id_counter = std.math.maxInt(usize);
    const image = try ownedTestAttachment(alloc, "/tmp/overflow.png");

    try std.testing.expectError(
        error.Overflow,
        Commands(FakeApp).insertImageAtCursor(FakeApp, &app, image, .retained),
    );
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.pending_images.items.len);
    try std.testing.expectEqual(std.math.maxInt(usize), app.next_image_id_counter);
}

test "temporary image source is removed after insertion and remapped to its snapshot" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.fs.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);
    var loaded = try testClipboardImage(alloc, &tmp, "clipboard-source");
    const source_dir = try alloc.dupe(u8, loaded.source_dir);
    defer alloc.free(source_dir);

    var app = FakeApp{
        .alloc = alloc,
        .snapshot_dir = snapshot_dir,
    };
    defer app.deinit();
    const result = try Commands(FakeApp).insertImageAtCursor(
        FakeApp,
        &app,
        loaded.takeAttachment(),
        .temporary,
    );
    loaded.deinit(alloc);

    try std.testing.expectEqual(InsertImageResult.inserted, result);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(std.testing.io, source_dir, .{}),
    );
    try std.testing.expectEqual(@as(usize, 1), app.pending_images.items.len);
    const pending = app.pending_images.items[0];
    try std.testing.expectEqualStrings(pending.snapshot_path.?, pending.path);
    var verified = try image_attachments.loadVerifiedSnapshot(
        alloc,
        pending,
        .{},
    );
    defer verified.deinit(alloc);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\nclipboard", verified.bytes);
}

test "temporary image source is removed on input full rejection and capture failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.fs.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    {
        var loaded = try testClipboardImage(alloc, &tmp, "clipboard-full");
        const source_dir = try alloc.dupe(u8, loaded.source_dir);
        defer alloc.free(source_dir);
        var app = FakeApp{
            .alloc = alloc,
            .snapshot_dir = snapshot_dir,
        };
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendNTimes(alloc, 'x', FakeApp.input_byte_limit);
        app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

        const result = try Commands(FakeApp).insertImageAtCursor(
            FakeApp,
            &app,
            loaded.takeAttachment(),
            .temporary,
        );
        loaded.deinit(alloc);

        try std.testing.expectEqual(InsertImageResult.input_full, result);
        try std.testing.expectError(
            error.FileNotFound,
            std.Io.Dir.accessAbsolute(std.testing.io, source_dir, .{}),
        );
    }

    for ([_]anyerror{ error.ImageTooLarge, error.OutOfMemory }) |capture_error| {
        const source_name = if (capture_error == error.ImageTooLarge)
            "clipboard-rejected"
        else
            "clipboard-oom";
        var loaded = try testClipboardImage(alloc, &tmp, source_name);
        const source_dir = try alloc.dupe(u8, loaded.source_dir);
        defer alloc.free(source_dir);
        var app = FakeApp{
            .alloc = alloc,
            .capture_error = capture_error,
            .snapshot_dir = snapshot_dir,
        };
        defer app.deinit();

        if (capture_error == error.ImageTooLarge) {
            const result = try Commands(FakeApp).insertImageAtCursor(
                FakeApp,
                &app,
                loaded.takeAttachment(),
                .temporary,
            );
            try std.testing.expectEqual(InsertImageResult.rejected, result);
        } else {
            try std.testing.expectError(
                capture_error,
                Commands(FakeApp).insertImageAtCursor(
                    FakeApp,
                    &app,
                    loaded.takeAttachment(),
                    .temporary,
                ),
            );
        }
        loaded.deinit(alloc);

        try std.testing.expectError(
            error.FileNotFound,
            std.Io.Dir.accessAbsolute(std.testing.io, source_dir, .{}),
        );
        try std.testing.expectEqual(@as(usize, 0), app.pending_images.items.len);
    }
}
