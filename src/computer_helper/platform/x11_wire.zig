//! Local X11 wire client. Replies, events, window strings, and capture pixels are
//! caller-owned. Only this module interprets server byte order and setup layouts.
//! Keyboard and mapping events remain ordinary events; cancellation is controller-owned.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const protocol = @import("computer_protocol");
const Allocator = std.mem.Allocator;
const max_packet_bytes = 256 * 1024 * 1024;
const max_tree_depth = 256;

pub fn put16(bytes: []u8, value: u16) void {
    std.mem.writeInt(u16, bytes[0..2], value, .little);
}
pub fn put32(bytes: []u8, value: u32) void {
    std.mem.writeInt(u32, bytes[0..4], value, .little);
}
pub fn get16(bytes: []const u8) u16 {
    return std.mem.readInt(u16, bytes[0..2], .little);
}
pub fn get32(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .little);
}
fn signed16(bytes: []const u8) i32 {
    return @as(i16, @bitCast(get16(bytes)));
}
fn padded(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

const LocalDisplay = struct {
    number: u16,
    screen: u16,

    fn parse(text: []const u8) !LocalDisplay {
        const rest = if (std.mem.startsWith(u8, text, ":")) text[1..] else if (std.mem.startsWith(u8, text, "unix:")) text[5..] else return error.NoDisplay;
        var parts = std.mem.splitScalar(u8, rest, '.');
        const number = parts.next().?;
        if (!digits(number)) return error.NoDisplay;
        const screen = parts.next();
        if (parts.next() != null) return error.NoDisplay;
        if (screen) |s| if (!digits(s)) return error.NoDisplay;
        return .{
            .number = std.fmt.parseInt(u16, number, 10) catch return error.NoDisplay,
            .screen = if (screen) |s| std.fmt.parseInt(u16, s, 10) catch return error.NoDisplay else 0,
        };
    }
};
fn digits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (c < '0' or c > '9') return false;
    return true;
}

const AuthorityReader = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn number(self: *AuthorityReader) !u16 {
        if (self.bytes.len - self.offset < 2) return error.NoDisplay;
        const value = std.mem.readInt(u16, self.bytes[self.offset..][0..2], .big);
        self.offset += 2;
        return value;
    }
    fn field(self: *AuthorityReader) ![]const u8 {
        const len = try self.number();
        if (self.bytes.len - self.offset < len) return error.NoDisplay;
        const value = self.bytes[self.offset..][0..len];
        self.offset += len;
        return value;
    }
};

fn authorityCookie(bytes: []const u8, display: u16, hostname: []const u8) !?[16]u8 {
    var reader: AuthorityReader = .{ .bytes = bytes };
    var wildcard: ?[16]u8 = null;
    var display_buffer: [8]u8 = undefined;
    const display_text = try std.fmt.bufPrint(&display_buffer, "{d}", .{display});
    while (reader.offset < bytes.len) {
        const family = try reader.number();
        const address = try reader.field();
        const number = try reader.field();
        const name = try reader.field();
        const data = try reader.field();
        if (!std.mem.eql(u8, name, "MIT-MAGIC-COOKIE-1") or data.len != 16) continue;
        if (number.len != 0 and !std.mem.eql(u8, number, display_text)) continue;
        if (family == 256 and std.mem.eql(u8, address, hostname)) return data[0..16].*;
        if (family == 65535) wildcard = data[0..16].*;
    }
    return wildcard;
}

fn loadCookie(alloc: Allocator, io: std.Io, environ: std.process.Environ, display: u16) !?[16]u8 {
    const explicit = environ.getPosix("XAUTHORITY");
    const home = environ.getPosix("HOME");
    const path = if (explicit) |p| try alloc.dupe(u8, p) else if (home) |h| try std.fs.path.join(alloc, &.{ h, ".Xauthority" }) else return null;
    defer alloc.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return error.NoDisplay,
    };
    defer alloc.free(bytes);
    var uts: std.os.linux.utsname = undefined;
    if (std.os.linux.errno(std.os.linux.uname(&uts)) != .SUCCESS) return error.NoDisplay;
    return authorityCookie(bytes, display, std.mem.sliceTo(&uts.nodename, 0));
}

const PixelFormat = struct { depth: u8, bits: u8, pad: u8 };
const Visual = struct { id: u32, class: u8, red: u32, green: u32, blue: u32 };
const Atoms = struct {
    clients: u32 = 0,
    stacking: u32 = 0,
    wm_check: u32 = 0,
    active: u32 = 0,
    name: u32 = 0,
    utf8: u32 = 0,
    pid: u32 = 0,
};

pub const Client = struct {
    alloc: Allocator,
    io: std.Io,
    /// Linux socket descriptor, also usable to wake an idle fixture on SIGTERM.
    fd: i32 = -1,
    stream: ?std.Io.net.Stream = null,
    /// Awake-clock deadline, set by the backend for each request.
    deadline: ?std.Io.Timestamp = null,
    root: u32 = 0,
    root_visual: u32 = 0,
    root_depth: u8 = 0,
    width: u16 = 0,
    height: u16 = 0,
    min_keycode: u8 = 0,
    max_keycode: u8 = 0,
    resource_base: u32 = 0,
    resource_mask: u32 = 0,
    xtest_opcode: u8 = 0,
    randr_opcode: u8 = 0,
    randr_major: u32 = 0,
    randr_minor: u32 = 0,
    image_little_endian: bool = true,
    max_request_units: u16 = 65535,
    formats: std.ArrayList(PixelFormat) = .empty,
    visuals: std.ArrayList(Visual) = .empty,
    atoms: Atoms = .{},
    next_resource: u32 = 1,
    sequence: u16 = 0,
    broken: bool = false,
    abandoned_replies: std.ArrayList(u16) = .empty,
    rx: std.ArrayList(u8) = .empty,
    rx_start: usize = 0,
    /// Disable when no caller consumes events, so persistent sessions cannot backlog them.
    retain_events: bool = true,
    events: std.ArrayList([32]u8) = .empty,

    pub fn init(alloc: Allocator, io: std.Io, environ: std.process.Environ) !Client {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        const display = try LocalDisplay.parse(environ.getPosix("DISPLAY") orelse return error.NoDisplay);
        const cookie = try loadCookie(alloc, io, environ, display.number);
        var path_buffer: [108]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "/tmp/.X11-unix/X{d}", .{display.number});
        const address = try std.Io.net.UnixAddress.init(path);
        const stream = address.connect(io) catch return error.NoDisplay;
        var self: Client = .{ .alloc = alloc, .io = io, .stream = stream, .fd = stream.socket.handle, .deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(30)) };
        errdefer self.deinit();
        var setup: [48]u8 = @splat(0);
        setup[0] = 'l';
        put16(setup[2..], 11);
        const auth_name = "MIT-MAGIC-COOKIE-1";
        const setup_len: usize = if (cookie != null) 12 + padded(auth_name.len) + 16 else 12;
        if (cookie) |value| {
            put16(setup[6..], auth_name.len);
            put16(setup[8..], value.len);
            @memcpy(setup[12..][0..auth_name.len], auth_name);
            @memcpy(setup[12 + padded(auth_name.len) ..][0..16], &value);
        }
        try self.writeAll(setup[0..setup_len]);
        var prefix: [8]u8 = undefined;
        try self.readExact(&prefix);
        const body = try alloc.alloc(u8, @as(usize, get16(prefix[6..])) * 4);
        defer alloc.free(body);
        try self.readExact(body);
        if (prefix[0] != 1 or get16(prefix[2..]) != 11) return error.NoDisplay;
        try self.parseSetup(body, display.screen);
        self.xtest_opcode = try self.extension("XTEST");
        self.randr_opcode = try self.extension("RANDR");
        if (self.randr_opcode != 0) {
            var version_body: [8]u8 = @splat(0);
            put32(&version_body, 1);
            put32(version_body[4..], 5);
            const reply = try self.roundTrip(self.randr_opcode, 0, &version_body);
            defer alloc.free(reply);
            self.randr_major = get32(reply[8..]);
            self.randr_minor = get32(reply[12..]);
        }
        self.atoms = .{
            .clients = try self.intern("_NET_CLIENT_LIST"),
            .stacking = try self.intern("_NET_CLIENT_LIST_STACKING"),
            .wm_check = try self.intern("_NET_SUPPORTING_WM_CHECK"),
            .active = try self.intern("_NET_ACTIVE_WINDOW"),
            .name = try self.intern("_NET_WM_NAME"),
            .utf8 = try self.intern("UTF8_STRING"),
            .pid = try self.intern("_NET_WM_PID"),
        };
        self.deadline = null;
        return self;
    }

    pub fn deinit(self: *Client) void {
        if (self.stream) |stream| stream.close(self.io);
        self.stream = null;
        self.fd = -1;
        self.rx.deinit(self.alloc);
        self.events.deinit(self.alloc);
        self.abandoned_replies.deinit(self.alloc);
        self.formats.deinit(self.alloc);
        self.visuals.deinit(self.alloc);
    }

    fn checkDeadline(self: *const Client) !void {
        if (self.broken) return error.NoDisplay;
        if (self.deadline) |deadline| {
            if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= deadline.nanoseconds) return error.Timeout;
        }
    }

    fn waitSocket(self: *Client, events: i16) !void {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        while (true) {
            try self.checkDeadline();
            var descriptor: [1]std.os.linux.pollfd = .{.{ .fd = self.fd, .events = events, .revents = 0 }};
            const result = std.os.linux.poll(&descriptor, 1, 10);
            switch (std.os.linux.errno(result)) {
                .SUCCESS => {
                    if (result != 0) return;
                },
                .INTR => continue,
                else => return error.NoDisplay,
            }
        }
    }

    fn writeAll(self: *Client, bytes: []const u8) !void {
        return self.writeVectors(&.{bytes});
    }

    fn writeVectors(self: *Client, slices: []const []const u8) !void {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        var vectors: [3]std.posix.iovec_const = undefined;
        var count: usize = 0;
        for (slices) |slice| {
            if (slice.len == 0) continue;
            vectors[count] = .{ .base = slice.ptr, .len = slice.len };
            count += 1;
        }
        var first: usize = 0;
        var sent: usize = 0;
        // A truncated ordinary request cannot be resumed by a different caller.
        // Refuse further traffic rather than interpreting new bytes as its tail.
        errdefer if (sent != 0) {
            self.broken = true;
        };
        while (first < count) {
            try self.checkDeadline();
            const message: std.os.linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = vectors[first..].ptr, .iovlen = count - first, .control = null, .controllen = 0, .flags = 0 };
            const result = std.os.linux.sendmsg(self.fd, &message, std.os.linux.MSG.DONTWAIT | std.os.linux.MSG.NOSIGNAL);
            switch (std.os.linux.errno(result)) {
                .SUCCESS => {
                    if (result == 0) return error.EndOfStream;
                    sent += result;
                    var consumed = result;
                    while (first < count and consumed >= vectors[first].len) {
                        consumed -= vectors[first].len;
                        first += 1;
                    }
                    if (first < count) {
                        vectors[first].base += consumed;
                        vectors[first].len -= consumed;
                    }
                },
                .AGAIN => try self.waitSocket(std.os.linux.POLL.OUT),
                .INTR => continue,
                else => return error.NoDisplay,
            }
        }
    }

    fn receive(self: *Client, bytes: []u8, blocking: bool) !?usize {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        while (true) {
            try self.checkDeadline();
            const result = std.os.linux.recvfrom(self.fd, bytes.ptr, bytes.len, std.os.linux.MSG.DONTWAIT, null, null);
            switch (std.os.linux.errno(result)) {
                .SUCCESS => {
                    if (result == 0) return error.EndOfStream;
                    return result;
                },
                .AGAIN => {
                    if (!blocking) return null;
                    try self.waitSocket(std.os.linux.POLL.IN);
                },
                .INTR => continue,
                else => return error.NoDisplay,
            }
        }
    }

    fn readExact(self: *Client, bytes: []u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) offset += (try self.receive(bytes[offset..], true)).?;
    }

    fn parseSetup(self: *Client, bytes: []const u8, screen_index: u16) !void {
        if (bytes.len < 32 or bytes[20] <= screen_index) return error.NoDisplay;
        self.resource_base = get32(bytes[4..]);
        self.resource_mask = get32(bytes[8..]);
        self.max_request_units = get16(bytes[18..]);
        self.image_little_endian = bytes[22] == 0;
        self.min_keycode = bytes[26];
        self.max_keycode = bytes[27];
        if (self.min_keycode < 8 or self.min_keycode > self.max_keycode or self.resource_mask == 0 or self.max_request_units == 0 or bytes[22] > 1) return error.NoDisplay;
        var offset: usize = 32 + padded(get16(bytes[16..]));
        for (0..bytes[21]) |_| {
            if (bytes.len -| offset < 8) return error.NoDisplay;
            try self.formats.append(self.alloc, .{ .depth = bytes[offset], .bits = bytes[offset + 1], .pad = bytes[offset + 2] });
            offset += 8;
        }
        for (0..bytes[20]) |screen| {
            if (bytes.len -| offset < 40) return error.NoDisplay;
            const header = bytes[offset..][0..40];
            if (screen == screen_index) {
                self.root = get32(header);
                self.width = get16(header[20..]);
                self.height = get16(header[22..]);
                self.root_visual = get32(header[32..]);
                self.root_depth = header[38];
            }
            const depth_count = header[39];
            offset += 40;
            for (0..depth_count) |_| {
                if (bytes.len -| offset < 8) return error.NoDisplay;
                const visual_count = get16(bytes[offset + 2 ..]);
                offset += 8;
                for (0..visual_count) |_| {
                    if (bytes.len -| offset < 24) return error.NoDisplay;
                    const visual = bytes[offset..][0..24];
                    if (screen == screen_index) try self.visuals.append(self.alloc, .{
                        .id = get32(visual),
                        .class = visual[4],
                        .red = get32(visual[8..]),
                        .green = get32(visual[12..]),
                        .blue = get32(visual[16..]),
                    });
                    offset += 24;
                }
            }
        }
        if (self.root == 0 or self.width == 0 or self.height == 0) return error.NoDisplay;
    }

    pub fn newId(self: *Client) u32 {
        const id = self.resource_base | depositBits(self.next_resource, self.resource_mask);
        self.next_resource +%= 1;
        return id;
    }

    pub fn request(self: *Client, opcode: u8, detail: u8, body: []const u8) !void {
        const units = (padded(body.len) + 4) / 4;
        if (units > self.max_request_units) return error.BadRequest;
        var header: [4]u8 = .{ opcode, detail, 0, 0 };
        put16(header[2..], @intCast(units));
        const zeros: [3]u8 = @splat(0);
        try self.writeVectors(&.{ &header, body, zeros[0 .. padded(body.len) - body.len] });
        self.sequence +%= 1;
    }

    pub fn roundTrip(self: *Client, opcode: u8, detail: u8, body: []const u8) ![]u8 {
        try self.request(opcode, detail, body);
        const expected = self.sequence;
        var first_error: ?anyerror = null;
        while (true) {
            const packet = (self.readPacket(true) catch |err| {
                if (err == error.Timeout) try self.abandoned_replies.append(self.alloc, expected);
                return err;
            }).?;
            if (packet[0] == 0) {
                const err = wireError(packet[1]);
                const sequence = get16(packet[2..]);
                self.alloc.free(packet);
                if (sequence == expected) return err;
                if (first_error == null) first_error = err;
                continue;
            }
            if (packet[0] == 1) {
                if (get16(packet[2..]) != expected) {
                    self.alloc.free(packet);
                    return error.Internal;
                }
                if (first_error) |err| {
                    self.alloc.free(packet);
                    return err;
                }
                return packet;
            }
            try self.queueEvent(packet);
        }
    }

    /// Returns one complete packet without ever blocking when `blocking` is false.
    /// Partial headers and payloads survive across calls, including GenericEvents.
    fn readPacket(self: *Client, blocking: bool) !?[]u8 {
        while (true) {
            try self.checkDeadline();
            if (try packetLength(self.rx.items[self.rx_start..])) |length| {
                if (self.rx.items.len - self.rx_start >= length) {
                    const candidate = self.rx.items[self.rx_start..][0..length];
                    if (candidate[0] > 1 and !self.retain_events) {
                        self.rx_start += length;
                        continue;
                    }
                    if (candidate[0] <= 1) {
                        if (std.mem.findScalar(u16, self.abandoned_replies.items, get16(candidate[2..]))) |index| {
                            _ = self.abandoned_replies.swapRemove(index);
                            self.rx_start += length;
                            continue;
                        }
                    }
                    const packet = try self.alloc.dupe(u8, self.rx.items[self.rx_start..][0..length]);
                    self.rx_start += length;
                    if (self.rx_start == self.rx.items.len) {
                        self.rx.clearRetainingCapacity();
                        self.rx_start = 0;
                    }
                    return packet;
                }
            }
            if (self.rx_start != 0) {
                const remaining = self.rx.items.len - self.rx_start;
                std.mem.copyForwards(u8, self.rx.items[0..remaining], self.rx.items[self.rx_start..]);
                self.rx.items.len = remaining;
                self.rx_start = 0;
            }
            var buffer: [8192]u8 = undefined;
            const count = (try self.receive(&buffer, blocking)) orelse return null;
            try self.rx.appendSlice(self.alloc, buffer[0..count]);
        }
    }

    fn queueEvent(self: *Client, packet: []u8) !void {
        defer self.alloc.free(packet);
        const event = packet[0..32].*;
        try self.events.append(self.alloc, event);
    }

    /// Only meaningful with `retain_events = true`; otherwise incoming events are discarded.
    pub fn nextEvent(self: *Client) ![]u8 {
        try self.checkDeadline();
        while (self.events.items.len == 0) {
            const packet = (try self.readPacket(true)).?;
            if (packet[0] == 0) {
                const err = wireError(packet[1]);
                self.alloc.free(packet);
                return err;
            }
            if (packet[0] == 1) {
                self.alloc.free(packet);
                return error.Internal;
            }
            try self.queueEvent(packet);
        }
        const result = try self.alloc.dupe(u8, &self.events.items[0]);
        _ = self.events.orderedRemove(0);
        return result;
    }

    fn extension(self: *Client, name: []const u8) !u8 {
        var body: [128]u8 = @splat(0);
        if (name.len > body.len - 4) return error.BadRequest;
        put16(&body, @intCast(name.len));
        @memcpy(body[4..][0..name.len], name);
        const reply = try self.roundTrip(98, 0, body[0 .. 4 + name.len]);
        defer self.alloc.free(reply);
        return if (reply[8] != 0) reply[9] else 0;
    }
    fn intern(self: *Client, name: []const u8) !u32 {
        var body: [128]u8 = @splat(0);
        if (name.len > body.len - 4) return error.BadRequest;
        put16(&body, @intCast(name.len));
        @memcpy(body[4..][0..name.len], name);
        const reply = try self.roundTrip(16, 0, body[0 .. 4 + name.len]);
        defer self.alloc.free(reply);
        return get32(reply[8..]);
    }
    fn property(self: *Client, window: u32, atom: u32, limit: u32) ![]u8 {
        var body: [20]u8 = @splat(0);
        put32(&body, window);
        put32(body[4..], atom);
        put32(body[16..], limit);
        const reply = try self.roundTrip(20, 0, &body);
        errdefer self.alloc.free(reply);
        const format = reply[1];
        const count: u64 = get32(reply[16..]);
        if (format != 0 and format != 8 and format != 16 and format != 32) return error.Internal;
        if (count * (format / 8) > reply.len - 32) return error.Internal;
        return reply;
    }
    fn pid(self: *Client, window: u32) !?u32 {
        const reply = try self.property(window, self.atoms.pid, 1);
        defer self.alloc.free(reply);
        return if (reply[1] == 32 and get32(reply[8..]) == 6 and get32(reply[16..]) >= 1) get32(reply[32..]) else null;
    }
    fn wmExists(self: *Client) !bool {
        const reply = try self.property(self.root, self.atoms.wm_check, 1);
        defer self.alloc.free(reply);
        if (reply[1] != 32 or get32(reply[8..]) != 33 or get32(reply[16..]) != 1) return false;
        const check_window = get32(reply[32..]);
        if (check_window == 0) return false;
        const check = self.property(check_window, self.atoms.wm_check, 1) catch |err| switch (err) {
            error.NoSuchWindow => return false,
            else => return err,
        };
        defer self.alloc.free(check);
        return check[1] == 32 and get32(check[8..]) == 33 and get32(check[16..]) == 1 and get32(check[32..]) == check_window;
    }
    fn queryTree(self: *Client, window: u32) ![]u8 {
        var body: [4]u8 = undefined;
        put32(&body, window);
        const reply = try self.roundTrip(15, 0, &body);
        errdefer self.alloc.free(reply);
        if (reply.len < 32 + @as(usize, get16(reply[16..])) * 4) return error.Internal;
        return reply;
    }
    fn parent(self: *Client, window: u32) !u32 {
        const reply = try self.queryTree(window);
        defer self.alloc.free(reply);
        return get32(reply[12..]);
    }
    fn mapped(self: *Client, window: u32) !bool {
        var body: [4]u8 = undefined;
        put32(&body, window);
        const reply = try self.roundTrip(3, 0, &body);
        defer self.alloc.free(reply);
        return reply[26] == 2;
    }

    pub fn frame(self: *Client, window: u32) !protocol.Rect {
        var body: [12]u8 = @splat(0);
        put32(&body, window);
        const geometry = try self.roundTrip(14, 0, body[0..4]);
        defer self.alloc.free(geometry);
        put32(body[4..], self.root);
        const translated = try self.roundTrip(40, 0, &body);
        defer self.alloc.free(translated);
        if (translated[1] == 0) return error.NoSuchWindow;
        return .{ .x = signed16(translated[12..]), .y = signed16(translated[14..]), .width = get16(geometry[16..]), .height = get16(geometry[18..]) };
    }
    pub fn focused(self: *Client) !u32 {
        const reply = try self.roundTrip(43, 0, &.{});
        defer self.alloc.free(reply);
        const window = get32(reply[8..]);
        return if (window == 1) self.root else window;
    }
    pub fn focus(self: *Client, window: u32) !void {
        _ = try self.frame(window);
        if (!try self.mapped(window)) return error.FocusFailed;
        if (try self.wmExists()) {
            var body: [40]u8 = @splat(0);
            put32(&body, self.root);
            put32(body[4..], (1 << 20) | (1 << 19));
            body[8] = 33;
            body[9] = 32;
            put32(body[12..], window);
            put32(body[16..], self.atoms.active);
            put32(body[20..], 2);
            put32(body[28..], try self.focused());
            try self.request(25, 0, &body);
        } else {
            var focus_body: [8]u8 = @splat(0);
            put32(&focus_body, window);
            try self.request(42, 1, &focus_body);
            var raise_body: [12]u8 = @splat(0);
            put32(&raise_body, window);
            put16(raise_body[4..], 1 << 6);
            try self.request(12, 0, &raise_body);
        }
        for (0..25) |attempt| {
            const actual = try self.focused();
            if (actual == window or (actual > 1 and try self.isDescendant(actual, window))) return;
            if (attempt != 24) try self.io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.FocusFailed;
    }
    pub fn isDescendant(self: *Client, window: u32, ancestor: u32) !bool {
        var current = window;
        for (0..max_tree_depth) |_| {
            if (current == ancestor) return true;
            if (current == 0 or current == self.root) return false;
            const next = try self.parent(current);
            if (next == current) return error.Internal;
            current = next;
        }
        return error.Internal;
    }
    pub fn isProtected(self: *Client, window: u32, protected_pids: []const u32) !bool {
        if (protected_pids.len == 0) return false;
        var current = window;
        for (0..max_tree_depth) |_| {
            if (current == 0) return false;
            if (try self.pid(current)) |owner_pid| {
                for (protected_pids) |protected_pid| if (protected_pid == owner_pid) return true;
            }
            if (current == self.root) return false;
            const next = try self.parent(current);
            if (next == current) return error.Internal;
            current = next;
        }
        return error.Internal;
    }
    pub fn ownerAt(self: *Client, point: protocol.Point) !u32 {
        const bounds: protocol.Rect = .{ .x = 0, .y = 0, .width = self.width, .height = self.height };
        if (!bounds.contains(point) or point.x > std.math.maxInt(i16) or point.y > std.math.maxInt(i16)) return error.OutOfBounds;
        var current = self.root;
        for (0..max_tree_depth) |_| {
            var body: [12]u8 = @splat(0);
            put32(&body, self.root);
            put32(body[4..], current);
            put16(body[8..], @intCast(point.x));
            put16(body[10..], @intCast(point.y));
            const reply = try self.roundTrip(40, 0, &body);
            defer self.alloc.free(reply);
            if (reply[1] == 0) return error.OutOfBounds;
            const child = get32(reply[8..]);
            if (child == 0) return current;
            if (child == current) return error.Internal;
            current = child;
        }
        return error.Internal;
    }

    fn windowInfo(self: *Client, alloc: Allocator, window: u32, focus_window: u32, protected_pids: []const u32) !protocol.Window {
        const rect = try self.frame(window);
        const viewable = try self.mapped(window);
        const owner_pid = try self.pid(window);
        const protected = try self.isProtected(window, protected_pids);
        const class_reply = try self.property(window, 67, (protocol.max_text_bytes + 3) / 4);
        defer self.alloc.free(class_reply);
        const class_data = propertyBytes(class_reply);
        var class: []const u8 = "";
        if (class_reply[1] == 8 and get32(class_reply[8..]) == 31) {
            const first_end = std.mem.findScalar(u8, class_data, 0) orelse class_data.len;
            const second = if (first_end < class_data.len) std.mem.sliceTo(class_data[first_end + 1 ..], 0) else "";
            class = if (second.len != 0) second else class_data[0..first_end];
        }
        const app = try copyText(alloc, class, true);
        errdefer alloc.free(app);
        var title_reply = try self.property(window, self.atoms.name, (protocol.max_text_bytes + 3) / 4);
        if (title_reply[1] != 8 or get32(title_reply[8..]) != self.atoms.utf8) {
            self.alloc.free(title_reply);
            title_reply = try self.property(window, 39, (protocol.max_text_bytes + 3) / 4);
        }
        defer self.alloc.free(title_reply);
        const title_bytes = if (title_reply[1] == 8) propertyBytes(title_reply) else "";
        const title = try copyText(alloc, std.mem.sliceTo(title_bytes, 0), get32(title_reply[8..]) == 31);
        errdefer alloc.free(title);
        return .{
            .id = window,
            .pid = owner_pid,
            .app = app,
            .title = title,
            .frame = rect,
            .focused = focus_window == window or (focus_window > 1 and try self.isDescendant(focus_window, window)),
            .minimized = !viewable,
            .protected = protected,
        };
    }

    pub fn windows(self: *Client, alloc: Allocator, all: bool, protected_pids: []const u32) ![]protocol.Window {
        var result: std.ArrayList(protocol.Window) = .empty;
        errdefer {
            for (result.items) |window| {
                alloc.free(window.app);
                alloc.free(window.title);
            }
            result.deinit(alloc);
        }
        const focus_window = try self.focused();
        var clients = try self.property(self.root, self.atoms.stacking, 65536);
        if (clients[1] != 32 or get32(clients[8..]) != 33) {
            self.alloc.free(clients);
            clients = try self.property(self.root, self.atoms.clients, 65536);
        }
        defer self.alloc.free(clients);
        const ewmh = clients[1] == 32 and get32(clients[8..]) == 33 and try self.wmExists();
        const root_tree = if (!ewmh or (all and protected_pids.len != 0)) try self.queryTree(self.root) else null;
        defer if (root_tree) |tree| self.alloc.free(tree);
        const ids = if (ewmh) propertyBytes(clients) else root_tree.?[32 .. 32 + @as(usize, get16(root_tree.?[16..])) * 4];
        var index: usize = 0;
        while (index + 4 <= ids.len) : (index += 4) {
            const id = get32(ids[index..]);
            if (id == 0 or hasWindow(result.items, id)) continue;
            const info = self.windowInfo(alloc, id, focus_window, protected_pids) catch |err| switch (err) {
                error.NoSuchWindow => continue,
                else => return err,
            };
            const screen: protocol.Rect = .{ .x = 0, .y = 0, .width = self.width, .height = self.height };
            if (!all and (info.minimized or !intersects(info.frame, screen))) {
                alloc.free(info.app);
                alloc.free(info.title);
                continue;
            }
            result.append(alloc, info) catch |err| {
                alloc.free(info.app);
                alloc.free(info.title);
                return err;
            };
        }
        // A child may declare a protected PID while its top-level parent does not.
        // Include its visible frame in the all=true paint-out view, even under EWMH.
        if (all and protected_pids.len != 0) {
            var pending: std.ArrayList(u32) = .empty;
            defer pending.deinit(self.alloc);
            const tree = root_tree.?;
            for (0..get16(tree[16..])) |i| try pending.append(self.alloc, get32(tree[32 + i * 4 ..]));
            var cursor: usize = 0;
            while (cursor < pending.items.len) : (cursor += 1) {
                const id = pending.items[cursor];
                const visible = self.mapped(id) catch |err| switch (err) {
                    error.NoSuchWindow => continue,
                    else => return err,
                };
                if (!visible) continue;
                if (!hasWindow(result.items, id) and try self.isProtected(id, protected_pids)) {
                    const info = self.windowInfo(alloc, id, focus_window, protected_pids) catch |err| switch (err) {
                        error.NoSuchWindow => continue,
                        else => return err,
                    };
                    result.append(alloc, info) catch |err| {
                        alloc.free(info.app);
                        alloc.free(info.title);
                        return err;
                    };
                }
                const children = self.queryTree(id) catch |err| switch (err) {
                    error.NoSuchWindow => continue,
                    else => return err,
                };
                defer self.alloc.free(children);
                for (0..get16(children[16..])) |i| {
                    const child = get32(children[32 + i * 4 ..]);
                    if (std.mem.findScalar(u32, pending.items, child) != null) return error.Internal;
                    try pending.append(self.alloc, child);
                }
            }
        }
        return result.toOwnedSlice(alloc);
    }

    pub fn capture(self: *Client, alloc: Allocator, rect: protocol.Rect) ![]u8 {
        if (rect.width == 0 or rect.height == 0 or rect.x < 0 or rect.y < 0 or rect.x > std.math.maxInt(i16) or rect.y > std.math.maxInt(i16) or @as(u64, @intCast(rect.x)) + rect.width > self.width or @as(u64, @intCast(rect.y)) + rect.height > self.height) return error.OutOfBounds;
        var body: [16]u8 = @splat(0);
        put32(&body, self.root);
        put16(body[4..], @intCast(rect.x));
        put16(body[6..], @intCast(rect.y));
        put16(body[8..], @intCast(rect.width));
        put16(body[10..], @intCast(rect.height));
        put32(body[12..], 0xffffffff);
        const reply = try self.roundTrip(73, 2, &body);
        defer self.alloc.free(reply);
        const format = for (self.formats.items) |value| {
            if (value.depth == reply[1]) break value;
        } else return error.Unsupported;
        const visual_id = get32(reply[8..]);
        const visual = for (self.visuals.items) |value| {
            if (value.id == visual_id) break value;
        } else return error.Unsupported;
        return decodePixels(alloc, reply[32..], rect.width, rect.height, format, visual, self.image_little_endian);
    }

    pub fn displays(self: *Client, alloc: Allocator) ![]protocol.Display {
        if (self.randr_opcode != 0 and (self.randr_major > 1 or (self.randr_major == 1 and self.randr_minor >= 5))) {
            var body: [8]u8 = @splat(0);
            put32(&body, self.root);
            body[4] = 1;
            const reply = try self.roundTrip(self.randr_opcode, 42, &body);
            defer self.alloc.free(reply);
            const monitors = try decodeMonitors(alloc, reply);
            if (monitors.len != 0) return monitors;
            alloc.free(monitors);
        } else if (self.randr_opcode != 0 and (self.randr_major > 1 or (self.randr_major == 1 and self.randr_minor >= 2))) {
            const displays_result = try self.legacyDisplays(alloc);
            if (displays_result.len != 0) return displays_result;
            alloc.free(displays_result);
        }
        const result = try alloc.alloc(protocol.Display, 1);
        result[0] = .{ .id = self.root, .frame = .{ .x = 0, .y = 0, .width = self.width, .height = self.height }, .primary = true };
        return result;
    }

    fn legacyDisplays(self: *Client, alloc: Allocator) ![]protocol.Display {
        var body: [8]u8 = @splat(0);
        put32(&body, self.root);
        const minor: u8 = if (self.randr_major > 1 or self.randr_minor >= 3) 25 else 8;
        const resources = try self.roundTrip(self.randr_opcode, minor, body[0..4]);
        defer self.alloc.free(resources);
        const count = get16(resources[16..]);
        if (resources.len < 32 + @as(usize, count) * 4) return error.Internal;
        var primary_output: u32 = 0;
        if (self.randr_major > 1 or self.randr_minor >= 3) {
            const primary_reply = try self.roundTrip(self.randr_opcode, 31, body[0..4]);
            defer self.alloc.free(primary_reply);
            primary_output = get32(primary_reply[8..]);
        }
        var result: std.ArrayList(protocol.Display) = .empty;
        errdefer result.deinit(alloc);
        var has_primary = false;
        for (0..count) |i| {
            const crtc = get32(resources[32 + i * 4 ..]);
            put32(&body, crtc);
            put32(body[4..], get32(resources[12..]));
            const reply = try self.roundTrip(self.randr_opcode, 20, &body);
            defer self.alloc.free(reply);
            if (reply[1] != 0) return error.Internal;
            const width = get16(reply[16..]);
            const height = get16(reply[18..]);
            if (width == 0 or height == 0 or get32(reply[20..]) == 0) continue;
            const output_count = get16(reply[28..]);
            if (reply.len < 32 + @as(usize, output_count) * 4) return error.Internal;
            var primary = false;
            for (0..output_count) |output| {
                if (primary_output != 0 and get32(reply[32 + output * 4 ..]) == primary_output) primary = true;
            }
            has_primary = has_primary or primary;
            try result.append(alloc, .{ .id = crtc, .frame = .{ .x = signed16(reply[12..]), .y = signed16(reply[14..]), .width = width, .height = height }, .primary = primary });
        }
        if (!has_primary and result.items.len != 0) result.items[0].primary = true;
        return result.toOwnedSlice(alloc);
    }
};

fn wireError(code: u8) anyerror {
    return switch (code) {
        2 => error.BadRequest,
        3, 9 => error.NoSuchWindow,
        10 => error.PermissionDenied,
        11 => error.OutOfMemory,
        else => error.Internal,
    };
}
fn packetLength(bytes: []const u8) !?usize {
    if (bytes.len < 32) return null;
    const kind = bytes[0] & 0x7f;
    const extra: u64 = if (kind == 1 or kind == 35) @as(u64, get32(bytes[4..])) * 4 else 0;
    if (extra > max_packet_bytes - 32) return error.Internal;
    return 32 + @as(usize, @intCast(extra));
}
fn depositBits(value: u32, mask: u32) u32 {
    var remaining = mask;
    var source = value;
    var result: u32 = 0;
    while (remaining != 0) {
        const bit = remaining & (0 -% remaining);
        if (source & 1 != 0) result |= bit;
        source >>= 1;
        remaining &= remaining - 1;
    }
    return result;
}
fn propertyBytes(reply: []const u8) []const u8 {
    return reply[32..][0 .. @as(usize, get32(reply[16..])) * (reply[1] / 8)];
}

/// ICCCM STRING is Latin-1, whereas EWMH UTF8_STRING may contain a malformed
/// client value or end mid-codepoint at our property limit. Never emit bad JSON.
fn copyText(alloc: Allocator, bytes: []const u8, latin1: bool) ![]u8 {
    var buffer: [protocol.max_text_bytes]u8 = undefined;
    var source: usize = 0;
    var target: usize = 0;
    while (source < bytes.len and target < buffer.len) {
        const byte = bytes[source];
        if (byte < 0x80) {
            buffer[target] = byte;
            target += 1;
            source += 1;
        } else if (latin1) {
            if (buffer.len - target < 2) break;
            buffer[target] = 0xc0 | (byte >> 6);
            buffer[target + 1] = 0x80 | (byte & 0x3f);
            target += 2;
            source += 1;
        } else {
            const count: usize = std.unicode.utf8ByteSequenceLength(byte) catch 0;
            const valid = count != 0 and bytes.len - source >= count and validUtf8(bytes[source..][0..count]);
            if (valid) {
                if (buffer.len - target < count) break;
                @memcpy(buffer[target..][0..count], bytes[source..][0..count]);
                source += count;
                target += count;
            } else {
                if (buffer.len - target < 3) break;
                @memcpy(buffer[target..][0..3], "\xef\xbf\xbd");
                source += 1;
                target += 3;
            }
        }
    }
    return alloc.dupe(u8, buffer[0..target]);
}
fn validUtf8(bytes: []const u8) bool {
    _ = std.unicode.utf8Decode(bytes) catch return false;
    return true;
}
fn hasWindow(windows: []const protocol.Window, id: u32) bool {
    for (windows) |window| if (window.id == id) return true;
    return false;
}
fn intersects(a: protocol.Rect, b: protocol.Rect) bool {
    return @as(i64, a.x) < @as(i64, b.x) + b.width and @as(i64, b.x) < @as(i64, a.x) + a.width and @as(i64, a.y) < @as(i64, b.y) + b.height and @as(i64, b.y) < @as(i64, a.y) + a.height;
}
fn channel(pixel: u32, mask: u32) u8 {
    var remaining = mask;
    var gathered: u64 = 0;
    var weight: u64 = 1;
    while (remaining != 0) {
        const bit = remaining & (0 -% remaining);
        if (pixel & bit != 0) gathered |= weight;
        weight <<= 1;
        remaining &= remaining - 1;
    }
    const maximum = weight - 1;
    return if (maximum == 0) 0 else @intCast((gathered * 255 + maximum / 2) / maximum);
}
fn decodePixels(alloc: Allocator, bytes: []const u8, width: u32, height: u32, format: PixelFormat, visual: Visual, little: bool) ![]u8 {
    if (visual.class != 4 or visual.red == 0 or visual.green == 0 or visual.blue == 0 or (visual.red & visual.green) != 0 or (visual.red & visual.blue) != 0 or (visual.green & visual.blue) != 0) return error.Unsupported;
    if ((format.bits != 8 and format.bits != 16 and format.bits != 24 and format.bits != 32) or (format.pad != 8 and format.pad != 16 and format.pad != 32)) return error.Unsupported;
    const stride: u64 = ((@as(u64, width) * format.bits + format.pad - 1) / format.pad) * (format.pad / 8);
    if (stride * height > bytes.len) return error.Internal;
    const length = @as(u64, width) * height * 3;
    if (length > std.math.maxInt(usize)) return error.OutOfMemory;
    const result = try alloc.alloc(u8, @intCast(length));
    const pixel_bytes = format.bits / 8;
    for (0..height) |y| {
        for (0..width) |x| {
            const offset: usize = @intCast(y * stride + x * pixel_bytes);
            var pixel: u32 = 0;
            for (0..pixel_bytes) |i| {
                const shift: u5 = @intCast(8 * (if (little) i else pixel_bytes - 1 - i));
                pixel |= @as(u32, bytes[offset + i]) << shift;
            }
            const target = (y * width + x) * 3;
            result[target] = channel(pixel, visual.red);
            result[target + 1] = channel(pixel, visual.green);
            result[target + 2] = channel(pixel, visual.blue);
        }
    }
    return result;
}
fn decodeMonitors(alloc: Allocator, reply: []const u8) ![]protocol.Display {
    const count = get32(reply[12..]);
    if (count > (reply.len - 32) / 24) return error.Internal;
    var result: std.ArrayList(protocol.Display) = .empty;
    errdefer result.deinit(alloc);
    var offset: usize = 32;
    var has_primary = false;
    for (0..count) |_| {
        if (reply.len -| offset < 24) return error.Internal;
        const monitor = reply[offset..][0..24];
        const outputs = get16(monitor[6..]);
        const length = 24 + @as(usize, outputs) * 4;
        if (reply.len - offset < length) return error.Internal;
        offset += length;
        const width = get16(monitor[12..]);
        const height = get16(monitor[14..]);
        if (width == 0 or height == 0) continue;
        const primary = monitor[4] != 0;
        has_primary = has_primary or primary;
        try result.append(alloc, .{ .id = get32(monitor), .frame = .{ .x = signed16(monitor[8..]), .y = signed16(monitor[10..]), .width = width, .height = height }, .primary = primary });
    }
    if (!has_primary and result.items.len != 0) result.items[0].primary = true;
    return result.toOwnedSlice(alloc);
}

test "computer x11 accepts only local display syntax" {
    const expect = std.testing.expect;
    const display = try LocalDisplay.parse("unix:91.2");
    try std.testing.expectEqual(@as(u16, 91), display.number);
    try std.testing.expectEqual(@as(u16, 2), display.screen);
    try std.testing.expectEqual(@as(u16, 0), (try LocalDisplay.parse(":0")).screen);
    for ([_][]const u8{ "localhost:0", "127.0.0.1:0", "host/unix:0", ":", ":-1", ":0.", ":0.1.2", ":65536", ": 1" }) |text| try std.testing.expectError(error.NoDisplay, LocalDisplay.parse(text));
    try expect(!digits(""));
}

test "computer x11 auth selects matching local family and display" {
    const bytes = "\x01\x00\x00\x04host\x00\x0291\x00\x12MIT-MAGIC-COOKIE-1\x00\x10abcdefghijklmnop";
    const cookie = (try authorityCookie(bytes, 91, "host")).?;
    try std.testing.expectEqualStrings("abcdefghijklmnop", &cookie);
    try std.testing.expectEqual(@as(?[16]u8, null), try authorityCookie(bytes, 90, "host"));
    try std.testing.expectEqual(@as(?[16]u8, null), try authorityCookie(bytes, 91, "other"));
    try std.testing.expectError(error.NoDisplay, authorityCookie(bytes[0 .. bytes.len - 1], 91, "host"));
}

test "computer x11 image decoding respects masks byte order and scanline padding" {
    const alloc = std.testing.allocator;
    const visual: Visual = .{ .id = 1, .class = 4, .red = 0xf800, .green = 0x07e0, .blue = 0x001f };
    const rgb = try decodePixels(alloc, &.{ 0x00, 0xf8, 0xaa, 0xaa, 0xe0, 0x07, 0xbb, 0xbb }, 1, 2, .{ .depth = 16, .bits = 16, .pad = 32 }, visual, true);
    defer alloc.free(rgb);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 255, 0 }, rgb);
    const big = try decodePixels(alloc, &.{ 0x00, 0x1f, 0, 0 }, 1, 1, .{ .depth = 16, .bits = 16, .pad = 32 }, visual, false);
    defer alloc.free(big);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255 }, big);
    const rgb24 = try decodePixels(alloc, &.{ 0x12, 0x34, 0x56, 0xff }, 1, 1, .{ .depth = 24, .bits = 24, .pad = 32 }, .{ .id = 2, .class = 4, .red = 0xff0000, .green = 0xff00, .blue = 0xff }, false);
    defer alloc.free(rgb24);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x56 }, rgb24);
    try std.testing.expectEqual(@as(u8, 182), channel(0b1001, 0b1101));
    try std.testing.expectError(error.Internal, decodePixels(alloc, &.{0}, 2, 1, .{ .depth = 16, .bits = 16, .pad = 32 }, visual, true));
}

test "computer x11 packets retain reply and generic event lengths" {
    var header: [32]u8 = @splat(0);
    try std.testing.expectEqual(@as(?usize, null), try packetLength(header[0..31]));
    header[0] = 1;
    put32(header[4..], 7);
    try std.testing.expectEqual(@as(?usize, 60), try packetLength(&header));
    header[0] = 35;
    try std.testing.expectEqual(@as(?usize, 60), try packetLength(&header));
    header[0] = 2;
    try std.testing.expectEqual(@as(?usize, 32), try packetLength(&header));
    header[0] = 1;
    put32(header[4..], 0xffffffff);
    try std.testing.expectError(error.Internal, packetLength(&header));
    try std.testing.expectEqual(@as(u32, 0x101), depositBits(3, 0x10101));
}

test "computer x11 RANDR monitors keep signed origins and output padding" {
    var reply: [84]u8 = @splat(0);
    put32(reply[12..], 2);
    put32(reply[32..], 17);
    put16(reply[38..], 1);
    put16(reply[40..], @bitCast(@as(i16, -1920)));
    put16(reply[44..], 1920);
    put16(reply[46..], 1080);
    put32(reply[60..], 19);
    reply[64] = 1;
    put16(reply[72..], 1280);
    put16(reply[74..], 800);
    const monitors = try decodeMonitors(std.testing.allocator, &reply);
    defer std.testing.allocator.free(monitors);
    try std.testing.expectEqual(@as(usize, 2), monitors.len);
    try std.testing.expectEqual(@as(i32, -1920), monitors[0].frame.x);
    try std.testing.expect(!monitors[0].primary);
    try std.testing.expect(monitors[1].primary);
    try std.testing.expectEqual(@as(u32, 19), monitors[1].id);
}

/// The test peer is a real Unix stream containing recorded X11 packets. It
/// replaces only the external server, not any Client collaborator.
const WireTest = struct {
    client: Client,
    server_fd: i32,

    fn init() !WireTest {
        if (comptime builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "X11 socket fixtures require Linux");
        var pair: [2]i32 = undefined;
        if (std.os.linux.errno(std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC, 0, &pair)) != .SUCCESS) return error.SocketPairFailed;
        return .{
            .client = .{ .alloc = std.testing.allocator, .io = std.testing.io, .fd = pair[0], .deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromSeconds(2)), .root = 1, .width = 1280, .height = 800 },
            .server_fd = pair[1],
        };
    }

    fn deinit(self: *WireTest) void {
        _ = std.os.linux.close(self.client.fd);
        _ = std.os.linux.close(self.server_fd);
        self.client.deinit();
    }

    fn send(self: *WireTest, bytes: []const u8) !void {
        var peer: Client = .{ .alloc = std.testing.allocator, .io = std.testing.io, .fd = self.server_fd, .deadline = self.client.deadline };
        try peer.writeAll(bytes);
    }

    fn reply(self: *WireTest, sequence: u16, fields: [32]u8, payload: []const u8) !void {
        var header = fields;
        header[0] = 1;
        put16(header[2..], sequence);
        put32(header[4..], @intCast(padded(payload.len) / 4));
        const zeros: [3]u8 = @splat(0);
        var peer: Client = .{ .alloc = std.testing.allocator, .io = std.testing.io, .fd = self.server_fd, .deadline = self.client.deadline };
        try peer.writeVectors(&.{ &header, payload, zeros[0 .. padded(payload.len) - payload.len] });
    }

    fn read(self: *WireTest, bytes: []u8) !void {
        var peer: Client = .{ .alloc = std.testing.allocator, .io = std.testing.io, .fd = self.server_fd, .deadline = self.client.deadline };
        try peer.readExact(bytes);
    }

    fn property(self: *WireTest, sequence: u16, format: u8, type_atom: u32, data: []const u8) !void {
        var header: [32]u8 = @splat(0);
        header[1] = format;
        put32(header[8..], type_atom);
        put32(header[16..], if (format == 0) 0 else @intCast(data.len / (format / 8)));
        try self.reply(sequence, header, data);
    }
};

test "computer x11 public roundTrip drains void errors and preserves events" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    var event: [32]u8 = @splat(0);
    event[0] = 12;
    put32(event[4..], 77);
    try wire.send(&event);
    var failure: [32]u8 = @splat(0);
    failure[1] = 10;
    put16(failure[2..], 1);
    try wire.send(&failure);
    try wire.reply(2, @splat(0), &.{});
    try wire.client.request(8, 0, &.{ 77, 0, 0, 0 });
    try std.testing.expectError(error.PermissionDenied, wire.client.roundTrip(43, 0, &.{}));
    var focus_reply: [32]u8 = @splat(0);
    put32(focus_reply[8..], 77);
    try wire.reply(3, focus_reply, &.{});
    try std.testing.expectEqual(@as(u32, 77), try wire.client.focused());
    const queued = try wire.client.nextEvent();
    defer std.testing.allocator.free(queued);
    try std.testing.expectEqualSlices(u8, &event, queued);
    var requests: [16]u8 = undefined;
    try wire.read(&requests);
    try std.testing.expectEqual(@as(u8, 8), requests[0]);
    try std.testing.expectEqual(@as(u8, 43), requests[8]);
    try std.testing.expectEqual(@as(u8, 43), requests[12]);
}

test "computer x11 public request pads bytes and wraps wire sequence" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    wire.client.sequence = 65535;
    try wire.reply(0, @splat(0), &.{});
    const reply = try wire.client.roundTrip(98, 7, "abc");
    defer std.testing.allocator.free(reply);
    try std.testing.expectEqual(@as(u16, 0), get16(reply[2..]));
    var request_bytes: [8]u8 = undefined;
    try wire.read(&request_bytes);
    try std.testing.expectEqualSlices(u8, &.{ 98, 7, 2, 0, 'a', 'b', 'c', 0 }, &request_bytes);
}

test "computer x11 nonblocking readPacket retains fragmented headers and generic event payloads" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    try std.testing.expect((try wire.client.readPacket(false)) == null);
    var key: [32]u8 = @splat(0);
    key[0] = 2;
    key[1] = 41;
    try wire.send(key[0..11]);
    try std.testing.expect((try wire.client.readPacket(false)) == null);
    try wire.send(key[11..]);
    const key_packet = (try wire.client.readPacket(false)).?;
    defer std.testing.allocator.free(key_packet);
    try std.testing.expectEqualSlices(u8, &key, key_packet);
    try std.testing.expect((try wire.client.readPacket(false)) == null);

    var generic: [40]u8 = @splat(0);
    generic[0] = 35;
    put32(generic[4..], 2);
    @memcpy(generic[32..], "payload!");
    try wire.send(generic[0..17]);
    try std.testing.expect((try wire.client.readPacket(false)) == null);
    try wire.send(generic[17..36]);
    try std.testing.expect((try wire.client.readPacket(false)) == null);
    try wire.send(generic[36..]);
    const generic_packet = (try wire.client.readPacket(false)).?;
    defer std.testing.allocator.free(generic_packet);
    try std.testing.expectEqualSlices(u8, &generic, generic_packet);
    try std.testing.expect((try wire.client.readPacket(false)) == null);
}

test "computer x11 public capture decodes recorded GetImage and encodes region" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    try wire.client.formats.append(std.testing.allocator, .{ .depth = 16, .bits = 16, .pad = 32 });
    try wire.client.visuals.append(std.testing.allocator, .{ .id = 77, .class = 4, .red = 0xf800, .green = 0x07e0, .blue = 0x001f });
    var header: [32]u8 = @splat(0);
    header[1] = 16;
    put32(header[8..], 77);
    try wire.reply(1, header, &.{ 0x00, 0xf8, 0xcc, 0xcc, 0x1f, 0x00, 0xdd, 0xdd });
    const pixels = try wire.client.capture(std.testing.allocator, .{ .x = 20, .y = 30, .width = 1, .height = 2 });
    defer std.testing.allocator.free(pixels);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 0, 255 }, pixels);
    var request_bytes: [20]u8 = undefined;
    try wire.read(&request_bytes);
    try std.testing.expectEqualSlices(u8, &.{ 73, 2, 5, 0, 1, 0, 0, 0, 20, 0, 30, 0, 1, 0, 2, 0, 255, 255, 255, 255 }, &request_bytes);
}

test "computer x11 public ownerAt follows deepest root-relative child chain" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    var header: [32]u8 = @splat(0);
    header[1] = 1;
    put32(header[8..], 33);
    try wire.reply(1, header, &.{});
    put32(header[8..], 44);
    try wire.reply(2, header, &.{});
    put32(header[8..], 0);
    try wire.reply(3, header, &.{});
    try std.testing.expectEqual(@as(u32, 44), try wire.client.ownerAt(.{ .x = 100, .y = 120 }));
    var requests: [48]u8 = undefined;
    try wire.read(&requests);
    for ([_]u32{ 1, 33, 44 }, 0..) |destination, i| {
        const request_bytes = requests[i * 16 ..][0..16];
        try std.testing.expectEqual(@as(u8, 40), request_bytes[0]);
        try std.testing.expectEqual(@as(u32, 1), get32(request_bytes[4..]));
        try std.testing.expectEqual(destination, get32(request_bytes[8..]));
        try std.testing.expectEqual(@as(u16, 100), get16(request_bytes[12..]));
        try std.testing.expectEqual(@as(u16, 120), get16(request_bytes[14..]));
    }
}

test "computer x11 public protection inherits PID through parent windows" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    try wire.reply(1, @splat(0), &.{});
    var tree: [32]u8 = @splat(0);
    put32(tree[8..], 1);
    put32(tree[12..], 77);
    try wire.reply(2, tree, &.{});
    var property_header: [32]u8 = @splat(0);
    property_header[1] = 32;
    put32(property_header[8..], 6);
    put32(property_header[16..], 1);
    try wire.reply(3, property_header, &.{ 123, 0, 0, 0 });
    try std.testing.expect(try wire.client.isProtected(88, &.{123}));
}

test "computer x11 public frame translates geometry to desktop coordinates" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    var geometry: [32]u8 = @splat(0);
    put16(geometry[16..], 80);
    put16(geometry[18..], 40);
    try wire.reply(1, geometry, &.{});
    var translation: [32]u8 = @splat(0);
    translation[1] = 1;
    put16(translation[12..], @bitCast(@as(i16, -10)));
    put16(translation[14..], 17);
    try wire.reply(2, translation, &.{});
    try std.testing.expectEqualDeep(protocol.Rect{ .x = -10, .y = 17, .width = 80, .height = 40 }, try wire.client.frame(77));
}

test "computer x11 public transport checks expired deadlines before waiting" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    wire.client.deadline = .zero;
    try std.testing.expectError(error.Timeout, wire.client.nextEvent());
    try std.testing.expectError(error.Timeout, wire.client.request(43, 0, &.{}));
    try std.testing.expectError(error.Timeout, wire.client.readPacket(false));
}

test "computer x11 public windows falls back from stale EWMH and decodes metadata" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    wire.client.atoms = .{ .clients = 100, .stacking = 105, .wm_check = 101, .name = 102, .utf8 = 103, .pid = 104 };
    var header: [32]u8 = @splat(0);
    put32(header[8..], 77);
    try wire.reply(1, header, &.{});
    try wire.property(2, 32, 33, &.{ 88, 0, 0, 0 });
    try wire.property(3, 0, 0, &.{});
    header = @splat(0);
    put32(header[8..], 1);
    put16(header[16..], 1);
    try wire.reply(4, header, &.{ 77, 0, 0, 0 });
    header = @splat(0);
    put16(header[16..], 300);
    put16(header[18..], 200);
    try wire.reply(5, header, &.{});
    header = @splat(0);
    header[1] = 1;
    put16(header[12..], 50);
    put16(header[14..], 60);
    try wire.reply(6, header, &.{});
    header = @splat(0);
    header[26] = 2;
    try wire.reply(7, header, &.{});
    try wire.property(8, 32, 6, &.{ 123, 0, 0, 0 });
    try wire.property(9, 32, 6, &.{ 123, 0, 0, 0 });
    try wire.property(10, 8, 31, "instance\x00Fixture\x00");
    try wire.property(11, 8, 103, "Fixture\xc3\xa9");
    const windows = try wire.client.windows(std.testing.allocator, false, &.{123});
    defer {
        for (windows) |window| {
            std.testing.allocator.free(window.app);
            std.testing.allocator.free(window.title);
        }
        std.testing.allocator.free(windows);
    }
    try std.testing.expectEqual(@as(usize, 1), windows.len);
    try std.testing.expectEqual(@as(u64, 77), windows[0].id);
    try std.testing.expectEqual(@as(?u32, 123), windows[0].pid);
    try std.testing.expectEqualStrings("Fixture", windows[0].app);
    try std.testing.expectEqualStrings("Fixture\xc3\xa9", windows[0].title);
    try std.testing.expectEqualDeep(protocol.Rect{ .x = 50, .y = 60, .width = 300, .height = 200 }, windows[0].frame);
    try std.testing.expect(windows[0].focused);
    try std.testing.expect(windows[0].protected);
    try std.testing.expect(!windows[0].minimized);
}

test "computer x11 setup walks screen depths and honors selected visual and format" {
    var client: Client = .{ .alloc = std.testing.allocator, .io = std.testing.io };
    defer client.deinit();
    var body: [188]u8 = @splat(0);
    put32(body[4..], 0x200000);
    put32(body[8..], 0x1fffff);
    put16(body[16..], 1);
    put16(body[18..], 65535);
    body[20] = 2;
    body[21] = 1;
    body[22] = 1;
    body[26] = 8;
    body[27] = 255;
    body[32] = 'X';
    body[36] = 24;
    body[37] = 32;
    body[38] = 32;
    for ([_]usize{ 44, 116 }, 0..) |offset, i| {
        put32(body[offset..], @intCast(i + 1));
        put16(body[offset + 20 ..], 1280);
        put16(body[offset + 22 ..], 800);
        put32(body[offset + 32 ..], @intCast((i + 1) * 11));
        body[offset + 38] = 24;
        body[offset + 39] = 1;
        body[offset + 40] = 24;
        put16(body[offset + 42 ..], 1);
        put32(body[offset + 48 ..], @intCast((i + 1) * 11));
        body[offset + 52] = 4;
        put32(body[offset + 56 ..], 0xff0000);
        put32(body[offset + 60 ..], 0xff00);
        put32(body[offset + 64 ..], 0xff);
    }
    try client.parseSetup(&body, 1);
    try std.testing.expectEqual(@as(u32, 2), client.root);
    try std.testing.expectEqual(@as(u32, 22), client.root_visual);
    try std.testing.expectEqual(@as(u8, 24), client.root_depth);
    try std.testing.expectEqual(@as(u16, 1280), client.width);
    try std.testing.expectEqual(@as(u16, 800), client.height);
    try std.testing.expect(!client.image_little_endian);
    try std.testing.expectEqual(@as(usize, 1), client.formats.items.len);
    try std.testing.expectEqual(@as(u8, 32), client.formats.items[0].bits);
    try std.testing.expectEqual(@as(usize, 1), client.visuals.items.len);
    try std.testing.expectEqual(@as(u32, 22), client.visuals.items[0].id);
    try std.testing.expectEqual(@as(u32, 0xff0000), client.visuals.items[0].red);
    try std.testing.expectEqual(@as(u32, 0x200001), client.newId());
}

test "computer x11 metadata strings remain valid bounded UTF8" {
    const alloc = std.testing.allocator;
    const latin = try copyText(alloc, "caf\xe9", true);
    defer alloc.free(latin);
    try std.testing.expectEqualStrings("caf\xc3\xa9", latin);
    const invalid = try copyText(alloc, "bad\xff", false);
    defer alloc.free(invalid);
    try std.testing.expectEqualStrings("bad\xef\xbf\xbd", invalid);
    var long: [protocol.max_text_bytes + 1]u8 = @splat('a');
    long[protocol.max_text_bytes - 1] = 0xc3;
    long[protocol.max_text_bytes] = 0xa9;
    const bounded = try copyText(alloc, &long, false);
    defer alloc.free(bounded);
    try std.testing.expectEqual(@as(usize, protocol.max_text_bytes - 1), bounded.len);
}

test "computer x11 public roundTrip discards a late reply after deadline" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    // Only the external clock is replaced: permit the write, then expire at
    // the first packet read, with no wall-clock scheduling assumption.
    const Clock = struct {
        fn now(context: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            const count: *i96 = @ptrCast(@alignCast(context.?));
            const value = count.*;
            count.* += 1;
            return .fromNanoseconds(value);
        }
    };
    var ticks: i96 = 0;
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    wire.client.io = .{ .userdata = &ticks, .vtable = &vtable };
    wire.client.deadline = .fromNanoseconds(1);
    try std.testing.expectError(error.Timeout, wire.client.roundTrip(43, 0, &.{}));
    wire.client.io = std.testing.io;
    wire.client.deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromSeconds(2));
    var header: [32]u8 = @splat(0);
    put32(header[8..], 88);
    try wire.reply(1, header, &.{});
    put32(header[8..], 77);
    try wire.reply(2, header, &.{});
    try std.testing.expectEqual(@as(u32, 77), try wire.client.focused());
}

test "computer x11 public all windows discovers protected children outside EWMH list" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    wire.client.atoms = .{ .clients = 100, .stacking = 105, .wm_check = 101, .name = 102, .utf8 = 103, .pid = 104 };
    var header: [32]u8 = @splat(0);
    put32(header[8..], 1);
    try wire.reply(1, header, &.{});
    try wire.property(2, 32, 33, &.{});
    try wire.property(3, 32, 33, &.{ 99, 0, 0, 0 });
    try wire.property(4, 32, 33, &.{ 99, 0, 0, 0 });
    header = @splat(0);
    put32(header[8..], 1);
    put16(header[16..], 1);
    try wire.reply(5, header, &.{ 77, 0, 0, 0 });
    header = @splat(0);
    header[26] = 2;
    try wire.reply(6, header, &.{});
    try wire.property(7, 0, 0, &.{});
    header = @splat(0);
    put32(header[8..], 1);
    put32(header[12..], 1);
    put16(header[16..], 1);
    try wire.reply(8, header, &.{ 88, 0, 0, 0 });
    try wire.property(9, 0, 0, &.{});
    try wire.reply(10, header, &.{ 88, 0, 0, 0 });
    header = @splat(0);
    header[26] = 2;
    try wire.reply(11, header, &.{});
    try wire.property(12, 32, 6, &.{ 123, 0, 0, 0 });
    header = @splat(0);
    put16(header[16..], 80);
    put16(header[18..], 40);
    try wire.reply(13, header, &.{});
    header = @splat(0);
    header[1] = 1;
    put16(header[12..], 100);
    put16(header[14..], 80);
    try wire.reply(14, header, &.{});
    header = @splat(0);
    header[26] = 2;
    try wire.reply(15, header, &.{});
    try wire.property(16, 32, 6, &.{ 123, 0, 0, 0 });
    try wire.property(17, 32, 6, &.{ 123, 0, 0, 0 });
    try wire.property(18, 8, 31, "instance\x00Child\x00");
    try wire.property(19, 8, 103, "Protected child");
    header = @splat(0);
    put32(header[8..], 1);
    put32(header[12..], 77);
    try wire.reply(20, header, &.{});
    const windows = try wire.client.windows(std.testing.allocator, true, &.{123});
    defer {
        for (windows) |window| {
            std.testing.allocator.free(window.app);
            std.testing.allocator.free(window.title);
        }
        std.testing.allocator.free(windows);
    }
    try std.testing.expectEqual(@as(usize, 1), windows.len);
    try std.testing.expectEqual(@as(u64, 88), windows[0].id);
    try std.testing.expect(windows[0].protected);
    try std.testing.expect(!windows[0].minimized);
    try std.testing.expectEqualDeep(protocol.Rect{ .x = 100, .y = 80, .width = 80, .height = 40 }, windows[0].frame);
}
