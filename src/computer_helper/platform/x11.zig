//! Desktop backend. Returned protocol data belongs to the request allocator.
//! The durable input journal contains keycodes/buttons, never typed text.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const protocol = @import("computer_protocol");
const x11 = @import("computer_x11");
const image = @import("../image.zig");
const Control = @import("../control.zig").Control;
const Client = if (builtin.os.tag == .linux) x11.Client else void;
const A11y = if (builtin.os.tag == .linux) @import("atspi.zig").Session else void;
const image_limit = 5 * 1024 * 1024;
const journal_mod = @import("../journal.zig");
const Journal = journal_mod.Journal;
const SavedMapping = journal_mod.SavedMapping;

pub const Backend = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    client: ?Client = null,
    a11y: ?A11y = null,
    wayland: bool = false,
    protected_pids: []const u32 = &.{},
    journal: Journal,
    // Scoped to one action; every keyboard press must still reach this window
    // (or a descendant), including modifiers accompanying pointer actions.
    keyboard_window: ?u32 = null,
    ocr_snapshot: u32 = 0,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, journal_path: ?[]const u8) !Backend {
        var self: Backend = .{ .alloc = alloc, .io = io, .journal = .{ .io = io } };
        errdefer self.deinit();
        if (comptime builtin.os.tag == .linux) {
            const explicit_wayland = if (environ.getPosix("XDG_SESSION_TYPE")) |session| std.mem.eql(u8, session, "wayland") else false;
            self.wayland = explicit_wayland or environ.getPosix("WAYLAND_DISPLAY") != null;
            if (journal_path) |path| self.journal = try Journal.open(io, path);
            if (explicit_wayland) {
                if (!self.journal.state.idle()) return error.UnsupportedWayland;
                return self;
            }
            self.client = x11.Client.init(alloc, io, environ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (self.client != null) {
                if (environ.getPosix("DBUS_SESSION_BUS_ADDRESS")) |address| self.a11y = try A11y.init(alloc, io, address);
            }
            if (self.client) |*client| {
                // This backend uses explicit queries, not the fixture's event
                // API. In particular, Unicode mapping notifications must not
                // accumulate across long-lived agent sessions.
                client.retain_events = false;
                try self.releaseAll();
            }
            if (self.client == null and !self.journal.state.idle()) return error.NoDisplay;
        }
        return self;
    }

    pub fn deinit(self: *Backend) void {
        self.releaseAll() catch {};
        if (comptime builtin.os.tag == .linux) {
            if (self.client) |*client| client.deinit();
            if (self.a11y) |*a11y| a11y.deinit();
        }
        self.journal.deinit();
        self.alloc.free(self.protected_pids);
        self.* = undefined;
    }

    pub fn hello(self: *Backend, alloc: std.mem.Allocator, protected_pids: []const u32, desktop: ?protocol.DesktopMode, control: *const Control) !protocol.HelloResult {
        try control.check();
        if (desktop == .virtual) return error.UnsupportedVirtualDesktop;
        if (comptime builtin.os.tag == .linux) {
            if (self.client == null and !self.journal.state.idle()) return if (self.wayland) error.UnsupportedWayland else error.NoDisplay;
            if (self.client) |*client| client.deadline = control.deadline;
        }
        defer {
            if (comptime builtin.os.tag == .linux) {
                if (self.client) |*client| client.deadline = null;
            }
        }
        const copied = try self.alloc.dupe(u32, protected_pids);
        self.alloc.free(self.protected_pids);
        self.protected_pids = copied;
        if (comptime builtin.os.tag == .linux) {
            if (self.a11y) |*a11y| a11y.protected_pids = self.protected_pids;
        }
        const available = self.client != null;
        const accessibility = if (comptime builtin.os.tag == .linux) blk: {
            if (self.a11y) |*a11y| {
                // An absent/stalled accessibility service must not disable the
                // otherwise usable X11 pixel backend or consume its full deadline.
                var probe = control.*;
                const probe_deadline = std.Io.Timestamp.now(self.io, .awake).addDuration(.fromMilliseconds(1000));
                if (probe_deadline.nanoseconds < probe.deadline.nanoseconds) probe.deadline = probe_deadline;
                a11y.connect(&probe) catch |err| switch (err) {
                    error.OutOfMemory, error.Cancelled => return err,
                    else => {
                        try control.check();
                        break :blk false;
                    },
                };
                break :blk true;
            }
            break :blk false;
        } else false;
        return .{
            .protocol = protocol.version,
            .helper_version = @import("build_options").version,
            .platform = switch (builtin.os.tag) {
                .macos => .macos,
                .windows => .windows,
                else => .linux,
            },
            .session = switch (builtin.os.tag) {
                .linux => if (available) "x11" else if (self.wayland) "wayland" else "none",
                .macos => "aqua",
                .windows => "windows",
                else => "none",
            },
            .displays = if (comptime builtin.os.tag == .linux) if (self.client) |*client| try client.displays(alloc) else &.{} else &.{},
            .permissions = .{
                .screen_capture = if (available) .not_required else .unknown,
                .input = if (available) .not_required else .unknown,
                .accessibility = if (accessibility) .not_required else .unknown,
            },
            .capabilities = .{ .tree = accessibility, .element_actions = accessibility, .unicode_text = available, .jpeg = false },
        };
    }

    pub fn execute(self: *Backend, alloc: std.mem.Allocator, op: protocol.Op, control: *const Control) !protocol.Result {
        if (op == .hello) return .{ .hello = try self.hello(alloc, op.hello.protected_pids, op.hello.desktop, control) };
        if (op == .settle or op == .observe) return error.Unsupported;
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        try control.check();
        if (self.client == null) return if (self.wayland) error.UnsupportedWayland else error.NoDisplay;
        self.client.?.deadline = control.deadline;
        defer {
            if (self.client) |*client| client.deadline = null;
        }
        return switch (op) {
            .hello => unreachable,
            .capture => |args| .{ .image = try self.capture(alloc, args, control) },
            .windows => |args| .{ .windows = try self.client.?.windows(alloc, args.all, self.protected_pids) },
            .tree => |args| .{ .tree = try self.tree(alloc, args, control) },
            .act => |action| try self.act(action, control),
            .release_all, .shutdown => blk: {
                try self.releaseAll();
                break :blk .{ .done = .{} };
            },
            .cancel => .{ .done = .{} },
            .settle, .observe => error.Unsupported,
        };
    }

    fn tree(self: *Backend, alloc: std.mem.Allocator, args: protocol.Tree, control: *const Control) !protocol.TreeResult {
        const id = try windowId(args.window);
        if (try self.client.?.isProtected(id, self.protected_pids)) return error.ProtectedTarget;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const windows = try self.client.?.windows(arena.allocator(), true, self.protected_pids);
        for (windows) |window| {
            if (window.id != args.window) continue;
            if (window.protected) return error.ProtectedTarget;
            if (self.a11y) |*a11y| return a11y.tree(alloc, window, args, control);
            return error.Unsupported;
        }
        return error.NoSuchWindow;
    }

    fn elementWindowProtected(self: *Backend, id: u32) !bool {
        return self.client.?.isProtected(id, self.protected_pids) catch |err| switch (err) {
            error.NoSuchWindow => error.NoSuchElement,
            else => return err,
        };
    }

    fn element(self: *Backend, args: protocol.ElementAction, control: *const Control) !protocol.Result {
        const a11y = if (self.a11y) |*a11y| a11y else return error.Unsupported;
        const retained_window = try windowId(try a11y.snapshotWindow(args));
        if (try self.elementWindowProtected(retained_window)) return error.ProtectedTarget;
        const target = try a11y.target(args, control);
        const id = try windowId(target.window);
        if (try self.elementWindowProtected(id)) return error.ProtectedTarget;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const windows = try self.client.?.windows(arena.allocator(), true, self.protected_pids);
        var exists = false;
        for (windows) |window| {
            if (window.id != target.window) continue;
            if (window.protected) return error.ProtectedTarget;
            if (window.pid != target.pid) return error.NoSuchElement;
            if (args.kind == .locate and window.minimized) return error.ElementNotVisible;
            exists = true;
        }
        if (!exists) return error.NoSuchElement;
        if (args.kind == .locate) return .{ .done = .{ .window = target.window, .frame = try visibleElementFrame(target.frame, self.client.?.width, self.client.?.height) } };
        if (args.kind == .press) {
            const frame = target.frame orelse return error.Unsupported;
            const center: protocol.Point = .{ .x = std.math.cast(i32, @as(i64, frame.x) + frame.width / 2) orelse return error.OutOfBounds, .y = std.math.cast(i32, @as(i64, frame.y) + frame.height / 2) orelse return error.OutOfBounds };
            _ = self.checkPoint(center, id) catch |err| switch (err) {
                error.NoSuchWindow => return error.NoSuchElement,
                else => return err,
            };
        }
        try a11y.act(args, control);
        return .{ .done = .{ .window = target.window } };
    }

    pub fn releaseAll(self: *Backend) !void {
        if (comptime builtin.os.tag != .linux) return;
        if (self.client == null) {
            if (!self.journal.state.idle()) return if (self.wayland) error.UnsupportedWayland else error.NoDisplay;
            return;
        }
        const old_deadline = self.client.?.deadline;
        self.client.?.deadline = std.Io.Timestamp.now(self.io, .awake).addDuration(.fromMilliseconds(500));
        defer self.client.?.deadline = old_deadline;
        // Keep failed releases in the journal. A later helper can retry them.
        var failure: ?anyerror = null;
        for (self.journal.state.keys, 0..) |pressed, code| {
            if (pressed) {
                const keycode = std.math.cast(u8, code) orelse {
                    failure = error.InvalidJournal;
                    continue;
                };
                self.keyUp(keycode) catch |err| {
                    failure = err;
                };
            }
        }
        for (self.journal.state.buttons, 0..) |pressed, code| {
            if (pressed) self.buttonUp(@intCast(code)) catch |err| {
                failure = err;
            };
        }
        self.restoreMapping() catch |err| {
            failure = err;
        };
        if (failure) |err| return err;
        try self.journal.clearIfIdle();
    }

    fn sync(self: *Backend) !void {
        const reply = try self.client.?.roundTrip(43, 0, &.{}); // GetInputFocus is an ordering barrier.
        self.alloc.free(reply);
    }

    fn safePoint(self: *Backend, control: *const Control) !void {
        try control.check();
        if (self.keyboard_window != null) _ = try self.keyboardTarget();
    }

    fn sleep(self: *Backend, control: *const Control, ms: u32) !void {
        var remaining = ms;
        while (remaining != 0) {
            try self.safePoint(control);
            const step = @min(remaining, 10);
            try control.sleep(step);
            remaining -= step;
        }
        try self.safePoint(control);
    }

    fn fake(self: *Backend, kind: u8, detail: u8, point: ?protocol.Point) !void {
        var body = [_]u8{0} ** 32;
        body[0] = kind;
        body[1] = detail;
        if (point) |at| {
            x11.put32(body[8..12], self.client.?.root);
            x11.put16(body[20..22], @bitCast(std.math.cast(i16, at.x) orelse return error.OutOfBounds));
            x11.put16(body[22..24], @bitCast(std.math.cast(i16, at.y) orelse return error.OutOfBounds));
        }
        try self.client.?.request(self.client.?.xtest_opcode, 2, &body);
        try self.sync();
    }

    fn keyDown(self: *Backend, code: u8) !void {
        if (self.journal.state.keys[code]) return;
        try self.journal.record(.key_down, code);
        _ = try self.keyboardTarget();
        try self.fake(2, code, null);
    }

    fn keyUp(self: *Backend, code: u8) !void {
        try self.fake(3, code, null);
        try self.journal.record(.key_up, code);
    }

    fn buttonDown(self: *Backend, code: u8) !void {
        if (self.journal.state.buttons[code]) return;
        try self.journal.record(.button_down, code);
        try self.fake(4, code, null);
    }

    fn buttonUp(self: *Backend, code: u8) !void {
        try self.fake(5, code, null);
        try self.journal.record(.button_up, code);
    }

    fn cursor(self: *Backend) !protocol.Point {
        var body: [4]u8 = undefined;
        x11.put32(&body, self.client.?.root);
        const reply = try self.client.?.roundTrip(38, 0, &body);
        defer self.alloc.free(reply);
        if (reply[1] == 0) return error.NoDisplay;
        return .{ .x = @as(i16, @bitCast(x11.get16(reply[16..18]))), .y = @as(i16, @bitCast(x11.get16(reply[18..20]))) };
    }

    fn probePointer(self: *Backend) !void {
        var body = [_]u8{0} ** 20;
        x11.put32(body[0..4], self.client.?.root);
        body[6] = 1; // Async pointer; empty event mask.
        body[7] = 1; // Async keyboard.
        const reply = try self.client.?.roundTrip(26, 0, &body);
        defer self.alloc.free(reply);
        if (reply[1] != 0) return if (reply[1] == 1 or reply[1] == 4) error.PointerGrabbed else error.Internal;
        try self.client.?.request(27, 0, &.{ 0, 0, 0, 0 });
        try self.sync();
    }

    fn checkPoint(self: *Backend, at: protocol.Point, target: ?u32) !u32 {
        const client = &self.client.?;
        if (at.x < 0 or at.y < 0 or at.x >= client.width or at.y >= client.height) return error.OutOfBounds;
        const owner = try client.ownerAt(at);
        if (owner == 0) return error.TargetOccluded;
        if (try client.isProtected(owner, self.protected_pids)) return error.ProtectedTarget;
        if (target) |window| {
            if (try client.isProtected(window, self.protected_pids)) return error.ProtectedTarget;
            if (!(try client.frame(window)).contains(at)) return error.OutOfBounds;
            if (owner != window and !try client.isDescendant(owner, window)) return error.TargetOccluded;
        }
        return owner;
    }

    fn pointerTarget(self: *Backend, at: protocol.Point, target: ?u64, activate: bool) !u32 {
        const window: ?u32 = if (target) |id| try windowId(id) else null;
        // Never raise a window through an already-visible overlay.
        _ = try self.checkPoint(at, window);
        if (activate) {
            if (window) |id| try self.client.?.focus(id);
        }
        const owner = try self.checkPoint(at, window);
        // A button we pressed may create the receiver's normal implicit grab.
        // The initial down was probed; subsequent moves/releases must work.
        var own_button_held = false;
        for (self.journal.state.buttons) |pressed| own_button_held = own_button_held or pressed;
        if (!own_button_held) try self.probePointer();
        self.keyboard_window = window;
        return owner;
    }

    fn keyboardTarget(self: *Backend) !u32 {
        // Metadata normalizes PointerRoot; input must retain and reject it.
        const reply = try self.client.?.roundTrip(43, 0, &.{});
        defer self.alloc.free(reply);
        const focused = x11.get32(reply[8..12]);
        if (focused <= 1) return error.FocusFailed;
        if (self.keyboard_window) |target| {
            if (focused != target and !try self.client.?.isDescendant(focused, target)) return error.FocusFailed;
            if (try self.client.?.isProtected(target, self.protected_pids)) return error.ProtectedTarget;
        }
        if (try self.client.?.isProtected(focused, self.protected_pids)) return error.ProtectedTarget;
        // Core X11 routes keys to the pointer's descendant when focus is its
        // ancestor. A protected child must not bypass its unprotected parent.
        const owner = try self.client.?.ownerAt(try self.cursor());
        const recipient = if (owner != 0 and (owner == focused or try self.client.?.isDescendant(owner, focused))) owner else focused;
        if (try self.client.?.isProtected(recipient, self.protected_pids)) return error.ProtectedTarget;
        return recipient;
    }

    fn activateKeyboard(self: *Backend, requested: ?u64) !u32 {
        if (requested) |id| {
            const target = try windowId(id);
            if (try self.client.?.isProtected(target, self.protected_pids)) return error.ProtectedTarget;
            self.keyboard_window = target;
            try self.client.?.focus(target);
        }
        return self.keyboardTarget();
    }

    fn modifiers(self: *Backend, keyboard: *const Keyboard, requested: []const protocol.Modifier, down: bool) !void {
        if (requested.len > 4) return error.BadRequest;
        if (down) {
            for (requested) |modifier| {
                const key = keyboard.find(modifierSymbol(modifier)) orelse return error.Unsupported;
                try self.keyDown(key.code);
            }
        } else {
            var i = requested.len;
            while (i != 0) {
                i -= 1;
                const key = keyboard.find(modifierSymbol(requested[i])) orelse return error.Unsupported;
                _ = try self.keyboardTarget();
                try self.keyUp(key.code);
            }
        }
    }

    fn act(self: *Backend, action: protocol.Action, control: *const Control) !protocol.Result {
        switch (action) {
            .element => |args| return self.element(args, control),
            .cursor => return .{ .cursor = try self.cursor() },
            // Only a Windows virtual desktop session can launch applications.
            .launch => return error.Unsupported,
            .mouse_up => |args| {
                // Releasing input must not depend on focus or ownership.
                try self.buttonUp(buttonCode(args.button));
                try self.journal.clearIfIdle();
                return .{ .done = .{ .window = args.window } };
            },
            else => {},
        }
        defer self.keyboard_window = null;
        var keyboard = try Keyboard.load(self.alloc, &self.client.?);
        defer keyboard.deinit();
        try self.safePoint(control);
        var recipient: ?u64 = null;
        switch (action) {
            .focus => |args| {
                const window = try windowId(args.window);
                if (try self.client.?.isProtected(window, self.protected_pids)) return error.ProtectedTarget;
                try self.client.?.focus(window);
                recipient = window;
            },
            .click => |args| {
                if (args.count < 1 or args.count > 3) return error.BadRequest;
                recipient = try self.pointerTarget(args.at, args.window, true);
                try self.fake(6, 0, args.at);
                try self.modifiers(&keyboard, args.modifiers, true);
                for (0..args.count) |i| {
                    try self.safePoint(control);
                    recipient = try self.pointerTarget(args.at, args.window, false);
                    try self.buttonDown(buttonCode(args.button));
                    try self.sleep(control, 15);
                    try self.buttonUp(buttonCode(args.button));
                    if (i + 1 < args.count) try self.sleep(control, 50);
                }
                try self.modifiers(&keyboard, args.modifiers, false);
            },
            .move => |args| {
                recipient = try self.pointerTarget(args.at, args.window, true);
                var modifier_buffer: [4]protocol.Modifier = undefined;
                const added = try newMoveModifiers(&keyboard, &self.journal.state, args.modifiers, &modifier_buffer);
                errdefer self.modifiers(&keyboard, added, false) catch {};
                try self.modifiers(&keyboard, added, true);
                try self.fake(6, 0, args.at);
                try self.modifiers(&keyboard, added, false);
            },
            .drag => |args| {
                if (args.path.len < 2 or args.path.len > protocol.max_drag_points) return error.BadRequest;
                // Check the entire path before sending any input.
                for (args.path) |point| {
                    try self.safePoint(control);
                    _ = try self.checkPoint(point, if (args.window) |id| try windowId(id) else null);
                }
                recipient = try self.pointerTarget(args.path[0], args.window, true);
                try self.fake(6, 0, args.path[0]);
                try self.modifiers(&keyboard, args.modifiers, true);
                try self.buttonDown(buttonCode(args.button));
                for (args.path[1..]) |point| {
                    try self.safePoint(control);
                    // Our own pressed button may activate the application's grab;
                    // probe external grabs before pressing, not during that grab.
                    recipient = try self.checkPoint(point, if (args.window) |id| try windowId(id) else null);
                    try self.fake(6, 0, point);
                    try self.sleep(control, 20);
                }
                try self.buttonUp(buttonCode(args.button));
                try self.modifiers(&keyboard, args.modifiers, false);
            },
            .mouse_down => |args| {
                recipient = try self.pointerTarget(try self.cursor(), args.window, true);
                try self.buttonDown(buttonCode(args.button));
            },
            .scroll => |args| {
                recipient = try self.pointerTarget(args.at, args.window, true);
                try self.fake(6, 0, args.at);
                try self.modifiers(&keyboard, args.modifiers, true);
                const axes = [_]struct { amount: i32, negative: u8, positive: u8 }{
                    .{ .amount = args.dy, .negative = 4, .positive = 5 },
                    .{ .amount = args.dx, .negative = 6, .positive = 7 },
                };
                for (axes) |axis| {
                    const code = if (axis.amount < 0) axis.negative else axis.positive;
                    for (0..@abs(axis.amount)) |_| {
                        try self.safePoint(control);
                        _ = try self.pointerTarget(args.at, args.window, false);
                        try self.buttonDown(code);
                        try self.buttonUp(code);
                    }
                }
                try self.modifiers(&keyboard, args.modifiers, false);
            },
            .type => |args| {
                var end = @min(args.text.len, protocol.max_text_bytes);
                if (end < args.text.len) {
                    while (end != 0 and args.text[end] & 0xc0 == 0x80) end -= 1;
                }
                const view = std.unicode.Utf8View.init(args.text[0..end]) catch return error.BadRequest;
                var iter = view.iterator();
                recipient = try self.activateKeyboard(args.window);
                const caps_lock = try self.capsLock();
                while (iter.nextCodepoint()) |cp| {
                    try self.safePoint(control);
                    recipient = try self.keyboardTarget();
                    try self.typeCodepoint(&keyboard, cp, caps_lock, control);
                }
            },
            .key => |args| {
                if (args.repeat < 1 or args.repeat > 100) return error.BadRequest;
                recipient = try self.activateKeyboard(args.window);
                for (0..args.repeat) |_| {
                    try self.safePoint(control);
                    recipient = try self.keyboardTarget();
                    try self.chord(&keyboard, args.keys, 0, control);
                }
            },
            .hold_key => |args| {
                if (args.ms > 300_000) return error.BadRequest;
                recipient = try self.activateKeyboard(args.window);
                try self.chord(&keyboard, args.keys, args.ms, control);
            },
            .wait => |args| {
                if (args.ms > 300_000) return error.BadRequest;
                try self.sleep(control, args.ms);
            },
            .element, .cursor, .mouse_up, .launch => unreachable,
        }
        try self.safePoint(control);
        try self.journal.clearIfIdle();
        return .{ .done = .{ .window = recipient } };
    }

    fn chord(self: *Backend, keyboard: *const Keyboard, names: []const []const u8, ms: u32, control: *const Control) !void {
        if (names.len == 0) return error.BadRequest;
        var codes: [256]u8 = undefined;
        var count: usize = 0;
        var needs_shift = false;
        for (names) |name| {
            try self.safePoint(control);
            const symbol = keySymbol(name) orelse return error.BadRequest;
            const key = keyboard.find(symbol) orelse return error.Unsupported;
            if (std.mem.findScalar(u8, codes[0..count], key.code) != null) continue;
            codes[count] = key.code;
            count += 1;
            needs_shift = needs_shift or key.shift;
        }
        const shift = if (needs_shift) (keyboard.find(0xffe1) orelse return error.Unsupported).code else 0;
        const add_shift = needs_shift and std.mem.findScalar(u8, codes[0..count], shift) == null and !self.journal.state.keys[shift];
        if (add_shift) try self.keyDown(shift);
        for (codes[0..count]) |code| {
            try self.safePoint(control);
            _ = try self.keyboardTarget();
            try self.keyDown(code);
        }
        try self.sleep(control, ms);
        while (count != 0) {
            count -= 1;
            try self.safePoint(control);
            try self.keyUp(codes[count]);
        }
        if (add_shift) {
            try self.safePoint(control);
            try self.keyUp(shift);
        }
    }

    fn capsLock(self: *Backend) !bool {
        var body: [4]u8 = undefined;
        x11.put32(&body, self.client.?.root);
        const reply = try self.client.?.roundTrip(38, 0, &body); // QueryPointer includes the current modifier mask.
        defer self.alloc.free(reply);
        if (reply[1] == 0) return error.NoDisplay;
        return x11.get16(reply[24..26]) & 2 != 0; // LockMask.
    }

    fn typeCodepoint(self: *Backend, keyboard: *const Keyboard, cp: u21, caps_lock: bool, control: *const Control) !void {
        if (keyboard.findForTyping(cp, caps_lock)) |key| {
            const shift = if (key.shift) (keyboard.find(0xffe1) orelse return error.Unsupported).code else 0;
            const add_shift = key.shift and !self.journal.state.keys[shift];
            if (add_shift) try self.keyDown(shift);
            try self.safePoint(control);
            try self.keyDown(key.code);
            try self.safePoint(control);
            try self.keyUp(key.code);
            if (add_shift) {
                try self.safePoint(control);
                try self.keyUp(shift);
            }
            return;
        }
        const symbol = literalSymbol(cp);
        const code = try self.spareKeycode(keyboard);
        var saved: SavedMapping = .{ .keycode = code, .width = keyboard.width };
        for (0..keyboard.width) |col| saved.symbols[col] = keyboard.symbol(code, col);
        try self.journal.saveMapping(saved);
        var symbols: [255]u32 = undefined;
        // Identical Unicode keysyms in every shift level and all four XKB
        // groups make literal text independent of Caps Lock and active layout.
        const columns = @max(keyboard.width, 8);
        @memset(symbols[0..columns], symbol);
        try self.changeMapping(code, symbols[0..columns]);
        // MappingNotify only tells recipients to refresh; allow them to query
        // the live mapping before input, and to consume input before restoring.
        try self.sleep(control, 30);
        try self.keyDown(code);
        try self.safePoint(control);
        try self.keyUp(code);
        try self.sleep(control, 30);
        try self.restoreMapping();
    }

    fn spareKeycode(self: *Backend, keyboard: *const Keyboard) !u8 {
        const pressed = try self.client.?.roundTrip(44, 0, &.{}); // QueryKeymap.
        defer self.alloc.free(pressed);
        const modifiers_reply = try self.client.?.roundTrip(119, 0, &.{}); // GetModifierMapping.
        defer self.alloc.free(modifiers_reply);
        if (pressed.len < 40 or modifiers_reply.len < 32 + @as(usize, modifiers_reply[1]) * 8) return error.Internal;
        var fallback: ?u8 = null;
        var code: u16 = keyboard.max;
        while (code >= keyboard.min) : (code -= 1) {
            const candidate: u8 = @intCast(code);
            if (self.journal.state.keys[candidate]) continue;
            if (pressed[8 + code / 8] & (@as(u8, 1) << @as(u3, @intCast(code % 8))) != 0) continue;
            if (std.mem.findScalar(u8, modifiers_reply[32..][0 .. @as(usize, modifiers_reply[1]) * 8], candidate) != null) continue;
            var unused = true;
            for (0..keyboard.width) |col| unused = unused and keyboard.symbol(candidate, col) == 0;
            if (unused) return candidate;
            if (fallback == null) fallback = candidate;
        }
        return fallback orelse error.Unsupported;
    }

    fn changeMapping(self: *Backend, code: u8, symbols: []const u32) !void {
        var body = [_]u8{0} ** (4 + 255 * 4);
        body[0] = code;
        body[1] = @intCast(symbols.len);
        for (symbols, 0..) |symbol, i| x11.put32(body[4 + i * 4 ..][0..4], symbol);
        try self.client.?.request(100, 1, body[0 .. 4 + symbols.len * 4]);
        try self.sync();
    }

    fn restoreMapping(self: *Backend) !void {
        const saved = if (self.journal.state.mapping) |*mapping| mapping else return;
        try self.changeMapping(saved.keycode, saved.symbols[0..saved.width]);
        try self.journal.record(.mapping_restored, 0);
    }

    fn ungrabServer(self: *Backend) !void {
        if (self.client == null) return;
        const deadline = self.client.?.deadline;
        self.client.?.deadline = std.Io.Timestamp.now(self.io, .awake).addDuration(.fromMilliseconds(500));
        defer {
            if (self.client) |*client| client.deadline = deadline;
        }
        errdefer {
            // Closing the connection is the only reliable final release if a
            // timed-out socket cannot acknowledge UngrabServer.
            self.client.?.deinit();
            self.client = null;
            self.keyboard_window = null;
        }
        try self.client.?.request(37, 0, &.{});
        try self.sync();
    }

    /// Return caller-owned, masked RGB8 pixels without encoding.
    pub fn sample(self: *Backend, alloc: std.mem.Allocator, args: protocol.Capture, control: *const Control) !image.Image {
        const captured = try self.capturePixels(alloc, args, control);
        if (@max(captured.rgb.width, captured.rgb.height) <= args.max_long_edge and @as(u64, captured.rgb.width) * captured.rgb.height <= args.max_pixels) return captured.rgb;
        defer alloc.free(captured.rgb.pixels);
        return image.resize(alloc, captured.rgb.pixels, captured.rgb.width, captured.rgb.height, args.max_long_edge, args.max_pixels);
    }

    /// Allocate an OCR-only scene id from the same counter as accessibility trees.
    pub fn nextSnapshot(self: *Backend) !u32 {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        if (self.a11y) |*a11y| return a11y.nextSnapshot();
        if (self.ocr_snapshot == std.math.maxInt(u32)) return error.Unsupported;
        self.ocr_snapshot += 1;
        return self.ocr_snapshot;
    }

    fn capture(self: *Backend, alloc: std.mem.Allocator, args: protocol.Capture, control: *const Control) !protocol.Image {
        if (args.format != .png) return error.Unsupported;
        const captured = try self.capturePixels(alloc, args, control);
        const rect = captured.source;
        const pixels = captured.rgb.pixels;
        defer alloc.free(pixels);
        var long_edge = args.max_long_edge;
        var max_pixels = args.max_pixels;
        while (true) {
            try self.safePoint(control);
            const resized = try image.resize(alloc, pixels, rect.width, rect.height, long_edge, max_pixels);
            defer alloc.free(resized.pixels);
            const png = try image.encodePng(alloc, resized.pixels, resized.width, resized.height);
            defer alloc.free(png);
            try self.safePoint(control);
            if (png.len <= image_limit) {
                const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
                _ = std.base64.standard.Encoder.encode(encoded, png);
                return .{ .format = .png, .data = encoded, .width = resized.width, .height = resized.height, .source = rect };
            }
            if (resized.width == 1 and resized.height == 1) return error.Internal;
            long_edge = @max(1, @max(resized.width, resized.height) * 3 / 4);
            max_pixels = @max(1, @as(u32, @intCast(@as(u64, resized.width) * resized.height * 9 / 16)));
        }
    }

    fn capturePixels(self: *Backend, alloc: std.mem.Allocator, args: protocol.Capture, control: *const Control) !struct { rgb: image.Image, source: protocol.Rect } {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        try control.check();
        if (self.client == null) return if (self.wayland) error.UnsupportedWayland else error.NoDisplay;
        const deadline = self.client.?.deadline;
        self.client.?.deadline = control.deadline;
        defer if (self.client) |*client| {
            client.deadline = deadline;
        };
        if (args.max_long_edge == 0 or args.max_pixels == 0) return error.BadRequest;
        const displays = try self.client.?.displays(alloc);
        defer alloc.free(displays);
        var selected: ?protocol.Display = null;
        for (displays) |display| {
            if (args.display) |id| {
                if (display.id == id) {
                    selected = display;
                    break;
                }
            } else if (selected == null or display.primary) selected = display;
        }
        const display = selected orelse return error.NoDisplay;
        const rect = args.region orelse display.frame;
        if (rect.width == 0 or rect.height == 0 or rect.x < display.frame.x or rect.y < display.frame.y or
            @as(i64, rect.x) + rect.width > @as(i64, display.frame.x) + display.frame.width or
            @as(i64, rect.y) + rect.height > @as(i64, display.frame.y) + display.frame.height) return error.OutOfBounds;
        try self.safePoint(control);
        const pixels = snapshot: {
            const previous_deadline = self.client.?.deadline;
            const snapshot_deadline = std.Io.Timestamp.now(self.io, .awake).addDuration(.fromSeconds(1));
            self.client.?.deadline = if (previous_deadline) |request_deadline|
                if (request_deadline.nanoseconds < snapshot_deadline.nanoseconds) request_deadline else snapshot_deadline
            else
                snapshot_deadline;
            defer {
                if (self.client) |*client| client.deadline = previous_deadline;
            }
            var grabbed = true;
            defer if (grabbed) self.ungrabServer() catch {};
            // Pixels and every protected frame must describe one server state.
            try self.client.?.request(36, 0, &.{});
            try self.sync();
            const captured = try self.client.?.capture(alloc, rect);
            errdefer alloc.free(captured);
            const windows = try self.client.?.windows(alloc, true, self.protected_pids);
            defer freeWindows(alloc, windows);
            try control.check();
            for (windows) |window| {
                if (!window.protected or window.minimized) continue;
                paintOut(captured, rect, window.frame);
            }
            try self.ungrabServer();
            grabbed = false;
            break :snapshot captured;
        };
        return .{ .rgb = .{ .pixels = pixels, .width = rect.width, .height = rect.height }, .source = rect };
    }
};

const Keyboard = struct {
    const Key = struct { code: u8, shift: bool };

    alloc: std.mem.Allocator,
    reply: []u8,
    min: u8,
    max: u8,
    width: u8,

    fn load(alloc: std.mem.Allocator, client: *Client) !Keyboard {
        const count = @as(u16, client.max_keycode) - client.min_keycode + 1;
        const body = [_]u8{ client.min_keycode, @intCast(count), 0, 0 };
        const reply = try client.roundTrip(101, 0, &body);
        errdefer alloc.free(reply);
        if (reply[1] == 0 or reply.len < 32 + @as(usize, count) * reply[1] * 4) return error.Internal;
        return .{ .alloc = alloc, .reply = reply, .min = client.min_keycode, .max = client.max_keycode, .width = reply[1] };
    }

    fn deinit(self: *Keyboard) void {
        self.alloc.free(self.reply);
    }

    fn symbol(self: *const Keyboard, code: u8, col: usize) u32 {
        const offset = 32 + ((@as(usize, code) - self.min) * self.width + col) * 4;
        return x11.get32(self.reply[offset..][0..4]);
    }

    fn find(self: *const Keyboard, requested: u32) ?Key {
        var code: u16 = self.min;
        while (code <= self.max) : (code += 1) {
            for (0..@min(self.width, 2)) |col| {
                if (self.symbol(@intCast(code), col) == requested) return .{ .code = @intCast(code), .shift = col == 1 };
            }
        }
        return null;
    }

    fn findForTyping(self: *const Keyboard, cp: u21, caps_lock: bool) ?Key {
        if (caps_lock) {
            // Core mappings lack XKB case metadata. Use literal input for
            // cased Latin-1 and conservatively for non-Latin-1 text under Lock.
            const case_sensitive = switch (cp) {
                'A'...'Z', 'a'...'z', 0xb5, 0xc0...0xd6, 0xd8...0xf6, 0xf8...0xff => true,
                else => cp > 0xff,
            };
            if (case_sensitive) return null;
        }
        return self.find(layoutSymbol(cp));
    }
};

fn windowId(id: u64) !u32 {
    return std.math.cast(u32, id) orelse error.NoSuchWindow;
}
fn buttonCode(button: protocol.Button) u8 {
    return switch (button) {
        .left => 1,
        .middle => 2,
        .right => 3,
        .back => 8,
        .forward => 9,
    };
}
fn modifierSymbol(modifier: protocol.Modifier) u32 {
    return switch (modifier) {
        .shift => 0xffe1,
        .ctrl => 0xffe3,
        .alt => 0xffe9,
        .super => 0xffeb,
    };
}

fn layoutSymbol(cp: u21) u32 {
    return switch (cp) {
        '\n', '\r' => 0xff0d,
        '\t' => 0xff09,
        0x20...0x7e, 0xa0...0xff => cp,
        else => 0x01000000 + @as(u32, cp),
    };
}

fn literalSymbol(cp: u21) u32 {
    return switch (cp) {
        '\n', '\r' => 0xff0d,
        '\t' => 0xff09,
        else => 0x01000000 | @as(u32, cp),
    };
}

fn keySymbol(name: []const u8) ?u32 {
    if (name.len == 1 and name[0] >= 0x20 and name[0] <= 0x7e) return name[0];
    const aliases = .{
        .{ "ctrl", 0xffe3 },      .{ "control", 0xffe3 },    .{ "control_l", 0xffe3 },  .{ "ctrl_l", 0xffe3 },    .{ "control_r", 0xffe4 },
        .{ "shift", 0xffe1 },     .{ "shift_l", 0xffe1 },    .{ "shift_r", 0xffe2 },    .{ "alt", 0xffe9 },       .{ "option", 0xffe9 },
        .{ "alt_l", 0xffe9 },     .{ "alt_r", 0xffea },      .{ "super", 0xffeb },      .{ "cmd", 0xffeb },       .{ "command", 0xffeb },
        .{ "meta", 0xffeb },      .{ "win", 0xffeb },        .{ "windows", 0xffeb },    .{ "super_l", 0xffeb },   .{ "super_r", 0xffec },
        .{ "return", 0xff0d },    .{ "enter", 0xff0d },      .{ "tab", 0xff09 },        .{ "escape", 0xff1b },    .{ "esc", 0xff1b },
        .{ "backspace", 0xff08 }, .{ "back_space", 0xff08 }, .{ "bs", 0xff08 },         .{ "delete", 0xffff },    .{ "del", 0xffff },
        .{ "insert", 0xff63 },    .{ "ins", 0xff63 },        .{ "left", 0xff51 },       .{ "arrowleft", 0xff51 }, .{ "up", 0xff52 },
        .{ "arrowup", 0xff52 },   .{ "right", 0xff53 },      .{ "arrowright", 0xff53 }, .{ "down", 0xff54 },      .{ "arrowdown", 0xff54 },
        .{ "home", 0xff50 },      .{ "end", 0xff57 },        .{ "page_up", 0xff55 },    .{ "pageup", 0xff55 },    .{ "pgup", 0xff55 },
        .{ "prior", 0xff55 },     .{ "page_down", 0xff56 },  .{ "pagedown", 0xff56 },   .{ "pgdn", 0xff56 },      .{ "next", 0xff56 },
        .{ "space", 0x20 },       .{ "spacebar", 0x20 },     .{ "capslock", 0xffe5 },   .{ "caps_lock", 0xffe5 }, .{ "minus", '-' },
        .{ "equal", '=' },        .{ "plus", '+' },          .{ "comma", ',' },         .{ "period", '.' },       .{ "slash", '/' },
        .{ "backslash", '\\' },   .{ "semicolon", ';' },     .{ "apostrophe", '\'' },   .{ "quote", '\'' },       .{ "grave", '`' },
        .{ "bracketleft", '[' },  .{ "bracketright", ']' },
    };
    inline for (aliases) |entry| if (std.ascii.eqlIgnoreCase(name, entry[0])) return entry[1];
    if (name.len >= 2 and name.len <= 3 and std.ascii.toLower(name[0]) == 'f') {
        const number = std.fmt.parseInt(u8, name[1..], 10) catch return null;
        if (number >= 1 and number <= 24) return @as(u32, 0xffbd) + number;
    }
    return null;
}

fn freeWindows(alloc: std.mem.Allocator, windows: []const protocol.Window) void {
    for (windows) |window| {
        alloc.free(window.app);
        alloc.free(window.title);
    }
    alloc.free(windows);
}

fn paintOut(pixels: []u8, source: protocol.Rect, protected: protocol.Rect) void {
    const left = @max(@as(i64, source.x), protected.x);
    const top = @max(@as(i64, source.y), protected.y);
    const right = @min(@as(i64, source.x) + source.width, @as(i64, protected.x) + protected.width);
    const bottom = @min(@as(i64, source.y) + source.height, @as(i64, protected.y) + protected.height);
    if (left >= right or top >= bottom) return;
    var row = top;
    while (row < bottom) : (row += 1) {
        const offset: usize = @intCast(((row - source.y) * source.width + left - source.x) * 3);
        const length: usize = @intCast((right - left) * 3);
        @memset(pixels[offset..][0..length], 0);
    }
}

fn visibleElementFrame(frame: ?protocol.Rect, width: u32, height: u32) !protocol.Rect {
    const rect = frame orelse return error.ElementNotVisible;
    if (rect.width == 0 or rect.height == 0 or rect.x >= @as(i64, width) or rect.y >= @as(i64, height) or @as(i64, rect.x) + rect.width <= 0 or @as(i64, rect.y) + rect.height <= 0) return error.ElementNotVisible;
    return rect;
}

test "computer helper locate rejects invisible current frames" {
    try std.testing.expectError(error.ElementNotVisible, visibleElementFrame(null, 800, 600));
    try std.testing.expectError(error.ElementNotVisible, visibleElementFrame(.{ .x = 0, .y = 0, .width = 0, .height = 10 }, 800, 600));
    try std.testing.expectError(error.ElementNotVisible, visibleElementFrame(.{ .x = 800, .y = 0, .width = 20, .height = 20 }, 800, 600));
    try std.testing.expectError(error.ElementNotVisible, visibleElementFrame(.{ .x = -20, .y = 0, .width = 20, .height = 20 }, 800, 600));
    const moved: protocol.Rect = .{ .x = 340, .y = 280, .width = 40, .height = 30 };
    try std.testing.expectEqual(moved, try visibleElementFrame(moved, 800, 600));
}

fn newMoveModifiers(keyboard: *const Keyboard, state: *const journal_mod.InputState, requested: []const protocol.Modifier, out: *[4]protocol.Modifier) ![]const protocol.Modifier {
    if (requested.len > out.len) return error.BadRequest;
    var seen = [_]bool{false} ** 4;
    var count: usize = 0;
    for (requested) |modifier| {
        const key = keyboard.find(modifierSymbol(modifier)) orelse return error.Unsupported;
        const index = @intFromEnum(modifier);
        if (state.keys[key.code] or seen[index]) continue;
        seen[index] = true;
        out[count] = modifier;
        count += 1;
    }
    return out[0..count];
}

test "computer helper move modifiers preserve mouse_down and preexisting keys until mouse_up" {
    var reply = [_]u8{0} ** (32 + 2 * 4);
    x11.put32(reply[32..36], modifierSymbol(.shift));
    x11.put32(reply[36..40], modifierSymbol(.ctrl));
    const keyboard: Keyboard = .{ .alloc = std.testing.allocator, .reply = &reply, .min = 8, .max = 9, .width = 1 };
    var journal: Journal = .{ .io = std.testing.io };
    defer journal.deinit();
    try journal.record(.button_down, 1);
    try journal.record(.key_down, 9);
    var buffer: [4]protocol.Modifier = undefined;
    const added = try newMoveModifiers(&keyboard, &journal.state, &.{ .ctrl, .shift, .shift }, &buffer);
    try std.testing.expectEqualSlices(protocol.Modifier, &.{.shift}, added);
    for (added) |modifier| try journal.record(.key_down, keyboard.find(modifierSymbol(modifier)).?.code);
    try std.testing.expect(journal.state.buttons[1]);
    for (added) |modifier| try journal.record(.key_up, keyboard.find(modifierSymbol(modifier)).?.code);
    try std.testing.expect(journal.state.buttons[1]);
    try std.testing.expect(journal.state.keys[9]);
    try std.testing.expect(!journal.state.keys[8]);
    try std.testing.expectEqual(@as(usize, 0), (try newMoveModifiers(&keyboard, &journal.state, &.{}, &buffer)).len);
    try std.testing.expect(journal.state.buttons[1]);
    try journal.record(.button_up, 1);
    try std.testing.expect(!journal.state.buttons[1]);
    try std.testing.expect(journal.state.keys[9]);
}

test "computer helper typing selection prefers layout symbols and shifted columns" {
    var reply = [_]u8{0} ** (32 + 7 * 2 * 4);
    const symbols = [_][2]u32{
        .{ 'a', 'A' },
        .{ '=', '+' },
        .{ 0xe9, 0xc9 },
        .{ 0x010003bb, 0x0100039b },
        .{ 0xff0d, 0xff0d },
        .{ 0xff09, 0xff09 },
        .{ 0xa0, 0xa0 },
    };
    for (symbols, 0..) |columns, row| {
        for (columns, 0..) |symbol, col| x11.put32(reply[32 + (row * 2 + col) * 4 ..][0..4], symbol);
    }
    const keyboard: Keyboard = .{ .alloc = std.testing.allocator, .reply = &reply, .min = 8, .max = 14, .width = 2 };
    const cases = [_]struct { cp: u21, code: u8, shift: bool }{
        .{ .cp = 'a', .code = 8, .shift = false },
        .{ .cp = 'A', .code = 8, .shift = true },
        .{ .cp = '+', .code = 9, .shift = true },
        .{ .cp = 'é', .code = 10, .shift = false },
        .{ .cp = 'É', .code = 10, .shift = true },
        .{ .cp = 'λ', .code = 11, .shift = false },
        .{ .cp = 'Λ', .code = 11, .shift = true },
        .{ .cp = '\n', .code = 12, .shift = false },
        .{ .cp = '\r', .code = 12, .shift = false },
        .{ .cp = '\t', .code = 13, .shift = false },
        .{ .cp = 0xa0, .code = 14, .shift = false },
    };
    for (cases) |case| {
        const key = keyboard.findForTyping(case.cp, false).?;
        try std.testing.expectEqual(case.code, key.code);
        try std.testing.expectEqual(case.shift, key.shift);
    }
    try std.testing.expect(keyboard.findForTyping('ß', false) == null);
    try std.testing.expect(keyboard.findForTyping('Ж', false) == null);
    for ([_]u21{ 'a', 'A', 'é', 'λ' }) |cp| try std.testing.expect(keyboard.findForTyping(cp, true) == null);
    for ([_]u21{ '+', '\n', '\r', '\t', 0xa0 }) |cp| {
        const ordinary = keyboard.findForTyping(cp, false).?;
        const locked = keyboard.findForTyping(cp, true).?;
        try std.testing.expectEqual(ordinary.code, locked.code);
        try std.testing.expectEqual(ordinary.shift, locked.shift);
    }
}

test "computer helper typing keysyms use Latin-1 and Unicode boundaries" {
    const cases = [_]struct { cp: u21, symbol: u32 }{
        .{ .cp = 0x1f, .symbol = 0x0100001f },
        .{ .cp = 0x20, .symbol = 0x20 },
        .{ .cp = 0x7e, .symbol = 0x7e },
        .{ .cp = 0x7f, .symbol = 0x0100007f },
        .{ .cp = 0x9f, .symbol = 0x0100009f },
        .{ .cp = 0xa0, .symbol = 0xa0 },
        .{ .cp = 0xff, .symbol = 0xff },
        .{ .cp = 0x100, .symbol = 0x01000100 },
        .{ .cp = 'é', .symbol = 0xe9 },
        .{ .cp = 'λ', .symbol = 0x010003bb },
        .{ .cp = 0x10ffff, .symbol = 0x0110ffff },
        .{ .cp = '\n', .symbol = 0xff0d },
        .{ .cp = '\r', .symbol = 0xff0d },
        .{ .cp = '\t', .symbol = 0xff09 },
    };
    for (cases) |case| try std.testing.expectEqual(case.symbol, layoutSymbol(case.cp));
}

test "computer helper protected capture intersection paints only target pixels" {
    var pixels = [_]u8{255} ** (4 * 3 * 3);
    paintOut(&pixels, .{ .x = 10, .y = 20, .width = 4, .height = 3 }, .{ .x = 12, .y = 19, .width = 4, .height = 3 });
    try std.testing.expectEqual(@as(u8, 255), pixels[0]);
    try std.testing.expectEqual(@as(u8, 0), pixels[6]);
    try std.testing.expectEqual(@as(u8, 0), pixels[18]);
    try std.testing.expectEqual(@as(u8, 255), pixels[30]);
}

test "computer helper hello rejects virtual desktops without a display" {
    var backend: Backend = .{ .alloc = std.testing.allocator, .io = std.testing.io, .journal = .{ .io = std.testing.io } };
    defer backend.deinit();
    var cancel: std.atomic.Value(bool) = .init(false);
    const control: Control = .{
        .io = std.testing.io,
        .cancel = &cancel,
        .deadline = .fromNanoseconds(std.math.maxInt(i96)),
    };
    try std.testing.expectError(error.UnsupportedVirtualDesktop, backend.hello(std.testing.allocator, &.{123}, .virtual, &control));
    try std.testing.expectError(error.UnsupportedVirtualDesktop, backend.execute(std.testing.allocator, .{ .hello = .{ .desktop = .virtual, .protected_pids = &.{456} } }, &control));
    try std.testing.expectEqual(@as(usize, 0), backend.protected_pids.len);
    for ([_]?protocol.DesktopMode{ null, .real }) |desktop| {
        const hello = try backend.hello(std.testing.allocator, &.{789}, desktop, &control);
        try std.testing.expectEqual(protocol.version, hello.protocol);
        try std.testing.expectEqualStrings(@import("build_options").version, hello.helper_version);
        try std.testing.expect(hello.desktop == null);
        try std.testing.expectEqualSlices(u32, &.{789}, backend.protected_pids);
        try std.testing.expectEqual(@as(usize, 0), hello.displays.len);
    }
}

test "computer helper refuses unreleased journal recovery without a display" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "X11 recovery fixture requires Linux");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "pressed" });
    defer alloc.free(path);
    {
        var journal = try Journal.open(std.testing.io, path);
        defer journal.deinit();
        try journal.record(.key_down, 37);
    }
    const entries = [_:null]?[*:0]const u8{"DISPLAY="};
    const environ: std.process.Environ = .{ .block = .{ .slice = &entries } };
    try std.testing.expectError(error.NoDisplay, Backend.init(alloc, std.testing.io, environ, path));
    var preserved = try Journal.open(std.testing.io, path);
    defer preserved.deinit();
    try std.testing.expect(preserved.state.keys[37]);
}
