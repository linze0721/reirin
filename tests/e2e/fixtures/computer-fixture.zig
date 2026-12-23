//! Deterministic X11 target for computer-use integration tests.
//!
//! Usage: reirin-computer-fixture TITLE X Y WIDTH HEIGHT LOG [--popup]
//! The first stdout line is {"window":id,"popup":id?,"pid":pid}. LOG is
//! preserved and receives one JSON line per key press, button press/release, or motion.
//! The main background is #204060, with red (20,20,80,40), green
//! (120,20,80,40), and blue (20,80,80,40) rectangles. The optional yellow
//! override-redirect popup is a root sibling at main-relative (100,80,100,80),
//! so it is an occluder, not an allowed descendant of the main window.
const std = @import("std");
const builtin = @import("builtin");
const x11 = @import("computer_x11");
const protocol = @import("computer_protocol");
const linux = std.os.linux;

var stopping = std.atomic.Value(bool).init(false);
var connection_fd = std.atomic.Value(i32).init(-1);

const event_mask: u32 = (1 << 0) | (1 << 2) | (1 << 3) | (1 << 6) | (1 << 15) | (1 << 17);

pub fn main(init: std.process.Init) !void {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if ((argv.len != 7 and argv.len != 8) or
        (argv.len == 8 and !std.mem.eql(u8, argv[7], "--popup")))
    {
        try std.Io.File.stderr().writeStreamingAll(init.io, "Usage: reirin-computer-fixture TITLE X Y WIDTH HEIGHT LOG [--popup]\n");
        return error.InvalidArguments;
    }
    const frame: protocol.Rect = .{
        .x = try std.fmt.parseInt(i16, argv[2], 10),
        .y = try std.fmt.parseInt(i16, argv[3], 10),
        .width = try std.fmt.parseInt(u16, argv[4], 10),
        .height = try std.fmt.parseInt(u16, argv[5], 10),
    };
    if (frame.width == 0 or frame.height == 0) return error.InvalidArguments;
    const want_popup = argv.len == 8;
    if (want_popup and (frame.x + 100 > std.math.maxInt(i16) or
        frame.y + 80 > std.math.maxInt(i16))) return error.InvalidArguments;

    const log = try std.Io.Dir.cwd().createFile(init.io, argv[6], .{ .truncate = false });
    defer log.close(init.io);
    var log_buffer: [512]u8 = undefined;
    var log_writer = log.writer(init.io, &log_buffer);
    log_writer.pos = try log.length(init.io);

    var client = try x11.Client.init(init.gpa, init.io, init.minimal.environ);
    defer client.deinit();
    connection_fd.store(client.fd, .seq_cst);
    defer connection_fd.store(-1, .seq_cst);
    const action: linux.Sigaction = .{
        .handler = .{ .handler = onTerminate },
        .mask = @splat(0),
        .flags = 0,
    };
    var previous_action: linux.Sigaction = undefined;
    if (linux.errno(linux.sigaction(.TERM, &action, &previous_action)) != .SUCCESS)
        return error.SignalHandlerFailed;
    defer _ = linux.sigaction(.TERM, &previous_action, null);

    // shutdown wakes a blocked read; the ordinary unwind still closes the X11
    // connection (and therefore destroys both windows) and the event log.
    run(&client, argv[1], frame, want_popup, &log_writer.interface) catch |err| {
        if (stopping.load(.seq_cst)) return;
        return err;
    };
}

fn onTerminate(_: linux.SIG) callconv(.c) void {
    stopping.store(true, .seq_cst);
    const fd = connection_fd.load(.seq_cst);
    if (fd >= 0) _ = linux.shutdown(fd, linux.SHUT.RD);
}

fn run(client: *x11.Client, title: []const u8, frame: protocol.Rect, want_popup: bool, log: *std.Io.Writer) !void {
    const pid: u32 = @intCast(linux.getpid());
    const utf8_string = try internAtom(client, "UTF8_STRING");
    const net_wm_name = try internAtom(client, "_NET_WM_NAME");
    const net_wm_pid = try internAtom(client, "_NET_WM_PID");
    const window = client.newId();
    try createWindow(client, window, frame, 0x204060, false);
    try setProperties(client, window, title, pid, utf8_string, net_wm_name, net_wm_pid);
    const popup: ?u32 = if (want_popup) client.newId() else null;
    if (popup) |id| {
        try createWindow(client, id, .{
            .x = frame.x + 100,
            .y = frame.y + 80,
            .width = 100,
            .height = 80,
        }, 0xffff00, true);
        try setProperties(client, id, title, pid, utf8_string, net_wm_name, net_wm_pid);
    }

    const gc = client.newId();
    var gc_body: [12]u8 = @splat(0);
    x11.put32(gc_body[0..4], gc);
    x11.put32(gc_body[4..8], window);
    try client.request(55, 0, &gc_body); // CreateGC, default values.
    try windowRequest(client, 8, window); // MapWindow.
    if (popup) |id| try windowRequest(client, 8, id);
    try paintMain(client, window, gc);
    if (popup) |id| try fillRectangle(client, id, gc, 0xffff00, .{
        .x = 0,
        .y = 0,
        .width = 100,
        .height = 80,
    });

    var keymap = try Keymap.load(client);
    defer keymap.deinit(client.alloc);
    // A reply is a server-side barrier: the ready line cannot race creation,
    // mapping, properties, or the initial paint on another X11 connection.
    const barrier = try client.roundTrip(43, 0, &.{}); // GetInputFocus.
    client.alloc.free(barrier);
    var stdout_buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(client.io, &stdout_buffer);
    try std.json.Stringify.value(.{ .window = window, .popup = popup, .pid = pid }, .{
        .emit_null_optional_fields = false,
    }, &stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();

    while (!stopping.load(.seq_cst)) {
        const event = try client.nextEvent();
        defer client.alloc.free(event);
        switch (event[0] & 0x7f) {
            2 => { // KeyPress.
                var text_buffer: [4]u8 = undefined;
                const keysym = keymap.keysym(event[1], x11.get16(event[28..30]));
                try writeEvent(log, .{
                    .event = "key",
                    .keycode = event[1],
                    .keysym = keysym,
                    .text = keysymText(keysym, &text_buffer),
                });
            },
            4 => try writeEvent(log, .{ // ButtonPress.
                .event = "button",
                .button = event[1],
                .x = signed16(event[24..26]),
                .y = signed16(event[26..28]),
            }),
            5 => try writeEvent(log, .{ // ButtonRelease.
                .event = "button_release",
                .button = event[1],
                .x = signed16(event[24..26]),
                .y = signed16(event[26..28]),
            }),
            6 => try writeEvent(log, .{ // MotionNotify.
                .event = "motion",
                .x = signed16(event[24..26]),
                .y = signed16(event[26..28]),
            }),
            12 => { // Expose; only the final event needs to repaint.
                if (x11.get16(event[16..18]) != 0) continue;
                const exposed = x11.get32(event[4..8]);
                if (exposed == window) try paintMain(client, window, gc);
                if (popup) |id| {
                    if (exposed == id) try fillRectangle(client, id, gc, 0xffff00, .{
                        .x = 0,
                        .y = 0,
                        .width = 100,
                        .height = 80,
                    });
                }
            },
            17 => if (x11.get32(event[8..12]) == window) return, // DestroyNotify.
            34 => { // MappingNotify: MappingKeyboard or MappingModifier.
                if (event[4] == 0 or event[4] == 1) {
                    const updated = try Keymap.load(client);
                    keymap.deinit(client.alloc);
                    keymap = updated;
                }
            },
            else => {},
        }
    }
}

fn writeEvent(writer: *std.Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{}, writer);
    try writer.writeByte('\n');
    // Tests can read each event as soon as it happens, without waiting for exit.
    try writer.flush();
}

fn signed16(bytes: []const u8) i16 {
    return @bitCast(x11.get16(bytes));
}

fn internAtom(client: *x11.Client, name: []const u8) !u32 {
    var body: [68]u8 = @splat(0);
    x11.put16(body[0..2], @intCast(name.len));
    @memcpy(body[4..][0..name.len], name);
    const reply = try client.roundTrip(16, 0, body[0..std.mem.alignForward(usize, 4 + name.len, 4)]);
    defer client.alloc.free(reply);
    return x11.get32(reply[8..12]);
}

fn createWindow(client: *x11.Client, id: u32, frame: protocol.Rect, background: u32, override_redirect: bool) !void {
    var body: [40]u8 = @splat(0);
    x11.put32(body[0..4], id);
    x11.put32(body[4..8], client.root);
    x11.put16(body[8..10], @bitCast(@as(i16, @intCast(frame.x))));
    x11.put16(body[10..12], @bitCast(@as(i16, @intCast(frame.y))));
    x11.put16(body[12..14], @intCast(frame.width));
    x11.put16(body[14..16], @intCast(frame.height));
    x11.put16(body[18..20], 1); // InputOutput.
    x11.put32(body[20..24], client.root_visual);
    x11.put32(body[24..28], (1 << 1) | (1 << 11) |
        @as(u32, if (override_redirect) (1 << 9) else 0));
    x11.put32(body[28..32], background);
    if (override_redirect) {
        x11.put32(body[32..36], 1);
        x11.put32(body[36..40], event_mask);
    } else {
        x11.put32(body[32..36], event_mask);
    }
    try client.request(1, client.root_depth, body[0..if (override_redirect) 40 else 36]);
}

fn setProperties(client: *x11.Client, window: u32, title: []const u8, pid: u32, utf8_string: u32, net_wm_name: u32, net_wm_pid: u32) !void {
    try changeProperty(client, window, 67, 31, 8, "reirin-fixture\x00reirin-fixture\x00"); // WM_CLASS, STRING.
    try changeProperty(client, window, 39, 31, 8, title); // WM_NAME, STRING.
    try changeProperty(client, window, net_wm_name, utf8_string, 8, title);
    var pid_bytes: [4]u8 = undefined;
    x11.put32(&pid_bytes, pid);
    try changeProperty(client, window, net_wm_pid, 6, 32, &pid_bytes); // CARDINAL.
}

fn changeProperty(client: *x11.Client, window: u32, property: u32, property_type: u32, format: u8, data: []const u8) !void {
    var fallback = std.heap.stackFallback(512, client.alloc);
    const alloc = fallback.get();
    const body = try alloc.alloc(u8, std.mem.alignForward(usize, 20 + data.len, 4));
    defer alloc.free(body);
    @memset(body, 0);
    x11.put32(body[0..4], window);
    x11.put32(body[4..8], property);
    x11.put32(body[8..12], property_type);
    body[12] = format;
    x11.put32(body[16..20], @intCast(data.len / (format / 8)));
    @memcpy(body[20..][0..data.len], data);
    try client.request(18, 0, body); // ChangeProperty, Replace.
}

fn windowRequest(client: *x11.Client, opcode: u8, window: u32) !void {
    var body: [4]u8 = undefined;
    x11.put32(&body, window);
    try client.request(opcode, 0, &body);
}

fn paintMain(client: *x11.Client, window: u32, gc: u32) !void {
    try fillRectangle(client, window, gc, 0xff0000, .{ .x = 20, .y = 20, .width = 80, .height = 40 });
    try fillRectangle(client, window, gc, 0x00ff00, .{ .x = 120, .y = 20, .width = 80, .height = 40 });
    try fillRectangle(client, window, gc, 0x0000ff, .{ .x = 20, .y = 80, .width = 80, .height = 40 });
}

fn fillRectangle(client: *x11.Client, window: u32, gc: u32, color: u32, rect: protocol.Rect) !void {
    var change: [12]u8 = undefined;
    x11.put32(change[0..4], gc);
    x11.put32(change[4..8], 1 << 2); // GCForeground.
    x11.put32(change[8..12], color);
    try client.request(56, 0, &change); // ChangeGC.
    var body: [16]u8 = undefined;
    x11.put32(body[0..4], window);
    x11.put32(body[4..8], gc);
    x11.put16(body[8..10], @bitCast(@as(i16, @intCast(rect.x))));
    x11.put16(body[10..12], @bitCast(@as(i16, @intCast(rect.y))));
    x11.put16(body[12..14], @intCast(rect.width));
    x11.put16(body[14..16], @intCast(rect.height));
    try client.request(70, 0, &body); // PolyFillRectangle.
}

const Keymap = struct {
    reply: []u8,
    min_keycode: u8,
    max_keycode: u8,
    keysyms_per_keycode: u8,

    fn load(client: *x11.Client) !Keymap {
        const body = [4]u8{ client.min_keycode, @intCast(@as(u16, client.max_keycode) - client.min_keycode + 1), 0, 0 };
        const reply = try client.roundTrip(101, 0, &body);
        errdefer client.alloc.free(reply);
        const count = @as(usize, body[1]) * reply[1];
        if (reply[1] == 0 or reply.len < 32 + count * 4) return error.InvalidKeyboardMapping;
        return .{
            .reply = reply,
            .min_keycode = client.min_keycode,
            .max_keycode = client.max_keycode,
            .keysyms_per_keycode = reply[1],
        };
    }

    fn deinit(self: Keymap, alloc: std.mem.Allocator) void {
        alloc.free(self.reply);
    }

    fn keysym(self: Keymap, keycode: u8, state: u16) u32 {
        if (keycode < self.min_keycode or keycode > self.max_keycode) return 0;
        const row = (@as(usize, keycode) - self.min_keycode) * self.keysyms_per_keycode;
        // XKB encodes the effective group in the upper core-event state bits.
        const group = @as(usize, (state >> 13) & 3) * 2;
        const column = if (group < self.keysyms_per_keycode) group else 0;
        var lower = x11.get32(self.reply[32 + (row + column) * 4 ..][0..4]);
        var upper = if (column + 1 < self.keysyms_per_keycode)
            x11.get32(self.reply[32 + (row + column + 1) * 4 ..][0..4])
        else
            0;
        if (lower == 0) return 0;
        if (upper == 0) {
            upper = toUpperKeysym(lower);
            lower = toLowerKeysym(lower);
        }
        const shift = state & 1 != 0;
        const caps = state & 2 != 0 and toLowerKeysym(lower) != toUpperKeysym(lower);
        return if (shift != caps) upper else lower;
    }
};

fn toUpperKeysym(keysym: u32) u32 {
    return switch (keysym) {
        'a'...'z', 0xe0...0xf6, 0xf8...0xfe => keysym - 0x20,
        else => keysym,
    };
}

fn toLowerKeysym(keysym: u32) u32 {
    return switch (keysym) {
        'A'...'Z', 0xc0...0xd6, 0xd8...0xde => keysym + 0x20,
        else => keysym,
    };
}

fn keysymText(keysym: u32, buffer: *[4]u8) []const u8 {
    const codepoint: u32 = switch (keysym) {
        0x20...0x7e, 0xa0...0xff => keysym,
        0x01000000...0x0110ffff => keysym - 0x01000000,
        0xff08 => 0x08, // BackSpace.
        0xff09 => 0x09, // Tab.
        0xff0d => 0x0d, // Return.
        0xff1b => 0x1b, // Escape.
        0xffff => 0x7f, // Delete.
        0xffb0...0xffb9 => keysym - 0xffb0 + '0', // Keypad digits.
        0xff80 => ' ',
        0xff8d => 0x0d,
        0xffaa => '*',
        0xffab => '+',
        0xffac => ',',
        0xffad => '-',
        0xffae => '.',
        0xffaf => '/',
        0xffbd => '=',
        else => return "",
    };
    const length = std.unicode.utf8Encode(@intCast(codepoint), buffer) catch return "";
    return buffer[0..length];
}
