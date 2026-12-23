//! Minimal Linux UNIX D-Bus transport for AT-SPI. No connection is shared across
//! concurrent callers. Deadlines use the awake clock; replies own their wire bytes.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const max_message_bytes = 8 * 1024 * 1024;
const max_header_bytes = 64 * 1024;
const max_address_bytes = 16 * 1024;
const max_nesting = 32;

fn padding(offset: usize, alignment: usize) !usize {
    return switch (alignment) {
        1, 2, 4, 8 => (0 -% offset) & (alignment - 1),
        else => error.InvalidAlignment,
    };
}

/// An encoder's alignment starts at the beginning of its body. A struct is
/// alignTo(8), and a variant is writeSignature(type) followed by its typed value.
pub const Encoder = struct {
    allocator: Allocator,
    buffer: std.ArrayList(u8) = .empty,

    const ArrayToken = struct { length_offset: usize, start: usize };

    pub fn init(allocator: Allocator) Encoder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Encoder) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn bytes(self: *const Encoder) []const u8 {
        return self.buffer.items;
    }

    fn writeRaw(self: *Encoder, value: []const u8) !void {
        if (value.len > max_message_bytes - self.buffer.items.len) return error.MessageTooLarge;
        try self.buffer.appendSlice(self.allocator, value);
    }

    fn alignTo(self: *Encoder, alignment: usize) !void {
        const count = try padding(self.buffer.items.len, alignment);
        const zeros: [7]u8 = @splat(0);
        try self.writeRaw(zeros[0..count]);
    }

    fn integer(self: *Encoder, comptime T: type, value: T) !void {
        try self.alignTo(@sizeOf(T));
        var encoded: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &encoded, value, .little);
        try self.writeRaw(&encoded);
    }

    fn writeByte(self: *Encoder, value: u8) !void {
        try self.integer(u8, value);
    }

    pub fn writeU32(self: *Encoder, value: u32) !void {
        try self.integer(u32, value);
    }

    pub fn writeI32(self: *Encoder, value: i32) !void {
        try self.integer(i32, value);
    }

    pub fn writeU64(self: *Encoder, value: u64) !void {
        try self.integer(u64, value);
    }

    pub fn writeString(self: *Encoder, value: []const u8) !void {
        if (value.len > max_message_bytes or std.mem.findScalar(u8, value, 0) != null or !std.unicode.utf8ValidateSlice(value)) return error.InvalidString;
        try self.writeU32(@intCast(value.len));
        try self.writeRaw(value);
        try self.writeByte(0);
    }

    fn writeObjectPath(self: *Encoder, value: []const u8) !void {
        if (!validObjectPath(value)) return error.InvalidObjectPath;
        try self.writeString(value);
    }

    pub fn writeSignature(self: *Encoder, value: []const u8) !void {
        try validateSignature(value);
        try self.writeByte(@intCast(value.len));
        try self.writeRaw(value);
        try self.writeByte(0);
    }

    fn beginArray(self: *Encoder, element_alignment: usize) !ArrayToken {
        try self.alignTo(4);
        const length_offset = self.buffer.items.len;
        try self.writeU32(0);
        try self.alignTo(element_alignment);
        return .{ .length_offset = length_offset, .start = self.buffer.items.len };
    }

    fn endArray(self: *Encoder, token: ArrayToken) void {
        std.mem.writeInt(u32, self.buffer.items[token.length_offset..][0..4], @intCast(self.buffer.items.len - token.start), .little);
    }
};

/// Read values with the matching signature. Subarray decoders retain the parent
/// body's alignment origin, including arrays beginning at non-eight-byte offsets.
pub const Decoder = struct {
    data: []const u8,
    offset: usize = 0,
    base: usize = 0,

    pub fn init(data: []const u8) Decoder {
        return .{ .data = data };
    }

    pub fn remaining(self: *const Decoder) usize {
        return self.data.len - self.offset;
    }

    fn readRaw(self: *Decoder, count: usize) ![]const u8 {
        if (count > self.remaining()) return error.InvalidMessage;
        const result = self.data[self.offset..][0..count];
        self.offset += count;
        return result;
    }

    pub fn alignTo(self: *Decoder, alignment: usize) !void {
        const bytes = try self.readRaw(try padding(self.base + self.offset, alignment));
        for (bytes) |byte| if (byte != 0) return error.InvalidMessage;
    }

    fn integer(self: *Decoder, comptime T: type) !T {
        try self.alignTo(@sizeOf(T));
        const encoded = try self.readRaw(@sizeOf(T));
        return std.mem.readInt(T, encoded[0..@sizeOf(T)], .little);
    }

    fn readByte(self: *Decoder) !u8 {
        return self.integer(u8);
    }

    fn readU16(self: *Decoder) !u16 {
        return self.integer(u16);
    }

    pub fn readU32(self: *Decoder) !u32 {
        return self.integer(u32);
    }

    pub fn readI32(self: *Decoder) !i32 {
        return self.integer(i32);
    }

    pub fn readU64(self: *Decoder) !u64 {
        return self.integer(u64);
    }

    fn readBool(self: *Decoder) !bool {
        return switch (try self.readU32()) {
            0 => false,
            1 => true,
            else => error.InvalidMessage,
        };
    }

    pub fn readString(self: *Decoder) ![]const u8 {
        const length = try self.readU32();
        const value = try self.readRaw(length);
        if (try self.readByte() != 0 or std.mem.findScalar(u8, value, 0) != null or !std.unicode.utf8ValidateSlice(value)) return error.InvalidString;
        return value;
    }

    pub fn readObjectPath(self: *Decoder) ![]const u8 {
        const value = try self.readString();
        if (!validObjectPath(value)) return error.InvalidObjectPath;
        return value;
    }

    pub fn readSignature(self: *Decoder) ![]const u8 {
        const length = try self.readByte();
        const value = try self.readRaw(length);
        if (try self.readByte() != 0) return error.InvalidSignature;
        try validateSignature(value);
        return value;
    }

    pub fn readArray(self: *Decoder, element_alignment: usize) !Decoder {
        const length = try self.readU32();
        if (length > max_message_bytes) return error.MessageTooLarge;
        try self.alignTo(element_alignment);
        const base = self.base + self.offset;
        return .{ .data = try self.readRaw(length), .base = base };
    }

    /// Skip complete values (including variants, arrays, structs and dicts).
    fn skip(self: *Decoder, signature: []const u8) !void {
        var offset: usize = 0;
        while (offset < signature.len) {
            const end = try signatureEnd(signature, offset, 0, false);
            try self.skipOne(signature[offset..end], 0);
            offset = end;
        }
    }

    fn skipOne(self: *Decoder, signature: []const u8, depth: usize) error{ InvalidMessage, InvalidAlignment, InvalidString, InvalidObjectPath, InvalidSignature, MessageTooLarge }!void {
        if (depth >= max_nesting or signature.len == 0) return error.InvalidSignature;
        switch (signature[0]) {
            'y' => _ = try self.readByte(),
            'n', 'q' => _ = try self.readU16(),
            'b' => _ = try self.readBool(),
            'i', 'u', 'h' => _ = try self.readU32(),
            'x', 't', 'd' => _ = try self.readU64(),
            's' => _ = try self.readString(),
            'o' => _ = try self.readObjectPath(),
            'g' => _ = try self.readSignature(),
            'a' => _ = try self.readArray(try typeAlignment(signature[1])),
            'v' => {
                const value_type = try self.readSignature();
                if (value_type.len == 0 or try signatureEnd(value_type, 0, 0, false) != value_type.len) return error.InvalidSignature;
                try self.skipOne(value_type, depth + 1);
            },
            '(', '{' => {
                try self.alignTo(8);
                var offset: usize = 1;
                while (offset < signature.len - 1) {
                    const end = try signatureEnd(signature, offset, 0, false);
                    try self.skipOne(signature[offset..end], depth + 1);
                    offset = end;
                }
            },
            else => return error.InvalidSignature,
        }
    }
};

fn validObjectPath(value: []const u8) bool {
    if (value.len == 0 or value[0] != '/') return false;
    if (value.len == 1) return true;
    var component = false;
    for (value[1..]) |c| {
        if (c == '/') {
            if (!component) return false;
            component = false;
        } else {
            if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
            component = true;
        }
    }
    return component;
}

fn typeAlignment(kind: u8) error{InvalidSignature}!usize {
    return switch (kind) {
        'y', 'g', 'v' => 1,
        'n', 'q' => 2,
        'b', 'i', 'u', 's', 'o', 'a', 'h' => 4,
        'x', 't', 'd', '(', '{' => 8,
        else => error.InvalidSignature,
    };
}

fn signatureEnd(signature: []const u8, start: usize, depth: usize, dictionary: bool) error{InvalidSignature}!usize {
    if (depth >= max_nesting or start >= signature.len) return error.InvalidSignature;
    return switch (signature[start]) {
        'y', 'b', 'n', 'q', 'i', 'u', 'x', 't', 'd', 's', 'o', 'g', 'h', 'v' => start + 1,
        'a' => try signatureEnd(signature, start + 1, depth + 1, true),
        '(' => end: {
            var offset = start + 1;
            if (offset == signature.len or signature[offset] == ')') return error.InvalidSignature;
            while (offset < signature.len and signature[offset] != ')') offset = try signatureEnd(signature, offset, depth + 1, false);
            if (offset == signature.len) return error.InvalidSignature;
            break :end offset + 1;
        },
        '{' => end: {
            if (!dictionary or start + 1 >= signature.len) return error.InvalidSignature;
            switch (signature[start + 1]) {
                'y', 'b', 'n', 'q', 'i', 'u', 'x', 't', 'd', 's', 'o', 'g', 'h' => {},
                else => return error.InvalidSignature,
            }
            const offset = try signatureEnd(signature, start + 2, depth + 1, false);
            if (offset >= signature.len or signature[offset] != '}') return error.InvalidSignature;
            break :end offset + 1;
        },
        else => error.InvalidSignature,
    };
}

fn validateSignature(signature: []const u8) error{InvalidSignature}!void {
    if (signature.len > 255) return error.InvalidSignature;
    var offset: usize = 0;
    while (offset < signature.len) offset = try signatureEnd(signature, offset, 0, false);
}

const UnixEndpoint = struct {
    address: linux.sockaddr.un = .{ .path = @splat(0) },
    length: linux.socklen_t,

    fn parse(text: []const u8) !UnixEndpoint {
        if (!std.mem.startsWith(u8, text, "unix:")) return error.UnsupportedAddress;
        var attributes = std.mem.splitScalar(u8, text[5..], ',');
        var endpoint: ?UnixEndpoint = null;
        while (attributes.next()) |attribute| {
            const equal = std.mem.findScalar(u8, attribute, '=') orelse return error.InvalidAddress;
            const key = attribute[0..equal];
            if (std.mem.eql(u8, key, "guid")) continue;
            const abstract = std.mem.eql(u8, key, "abstract");
            if (!abstract and !std.mem.eql(u8, key, "path")) return error.UnsupportedAddress;
            if (endpoint != null) return error.InvalidAddress;
            var result: UnixEndpoint = .{ .length = 0 };
            const start: usize = if (abstract) 1 else 0;
            const count = try decodeAddress(attribute[equal + 1 ..], result.address.path[start..][0..107]);
            if (count == 0) return error.InvalidAddress;
            if (!abstract and (result.address.path[0] != '/' or std.mem.findScalar(u8, result.address.path[0..count], 0) != null)) return error.InvalidAddress;
            result.length = @intCast(@offsetOf(linux.sockaddr.un, "path") + start + count + @as(usize, if (abstract) 0 else 1));
            endpoint = result;
        }
        return endpoint orelse error.InvalidAddress;
    }
};

fn decodeAddress(encoded: []const u8, output: []u8) !usize {
    var source: usize = 0;
    var target: usize = 0;
    while (source < encoded.len) {
        if (target == output.len) return error.InvalidAddress;
        if (encoded[source] == '%') {
            if (encoded.len - source < 3) return error.InvalidAddress;
            const high = std.fmt.charToDigit(encoded[source + 1], 16) catch return error.InvalidAddress;
            const low = std.fmt.charToDigit(encoded[source + 2], 16) catch return error.InvalidAddress;
            output[target] = (high << 4) | low;
            source += 3;
        } else {
            output[target] = encoded[source];
            source += 1;
        }
        target += 1;
    }
    return target;
}

/// Both slices borrow packet storage owned by this reply, not by the connection.
pub const Reply = struct {
    allocator: Allocator,
    packet: []u8,
    signature: []const u8,
    body: []const u8,

    pub fn deinit(self: *Reply) void {
        self.allocator.free(self.packet);
        self.* = undefined;
    }
};

const Message = struct {
    kind: u8,
    reply_serial: ?u32 = null,
    signature: []const u8 = "",
    error_name: ?[]const u8 = null,
    body: []const u8,
};

fn headerString(encoder: *Encoder, code: u8, signature: []const u8, value: []const u8) !void {
    try encoder.alignTo(8);
    try encoder.writeByte(code);
    try encoder.writeSignature(signature);
    if (std.mem.eql(u8, signature, "o")) {
        try encoder.writeObjectPath(value);
    } else {
        try encoder.writeString(value);
    }
}

fn encodeCall(allocator: Allocator, serial: u32, destination: []const u8, path: []const u8, interface: []const u8, member: []const u8, signature: []const u8, body: []const u8) !Encoder {
    try validateSignature(signature);
    if (body.len > max_message_bytes - 16 or serial == 0 or destination.len == 0 or interface.len == 0 or member.len == 0) return error.InvalidMessage;
    if (signature.len == 0 and body.len != 0) return error.InvalidMessage;
    var encoder = Encoder.init(allocator);
    errdefer encoder.deinit();
    try encoder.writeRaw(&.{ 'l', 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    try headerString(&encoder, 1, "o", path);
    try headerString(&encoder, 2, "s", interface);
    try headerString(&encoder, 3, "s", member);
    try headerString(&encoder, 6, "s", destination);
    if (signature.len != 0) {
        try encoder.alignTo(8);
        try encoder.writeByte(8);
        try encoder.writeSignature("g");
        try encoder.writeSignature(signature);
    }
    const header_length = encoder.bytes().len - 16;
    if (header_length > max_header_bytes) return error.MessageTooLarge;
    try encoder.alignTo(8);
    try encoder.writeRaw(body);
    std.mem.writeInt(u32, encoder.buffer.items[4..8], @intCast(body.len), .little);
    std.mem.writeInt(u32, encoder.buffer.items[8..12], serial, .little);
    std.mem.writeInt(u32, encoder.buffer.items[12..16], @intCast(header_length), .little);
    return encoder;
}

fn packetLength(prefix: *const [16]u8) !usize {
    if (prefix[0] != 'l' or prefix[3] != 1 or prefix[1] < 1 or prefix[1] > 4 or std.mem.readInt(u32, prefix[8..12], .little) == 0) return error.InvalidMessage;
    const body_length: usize = std.mem.readInt(u32, prefix[4..8], .little);
    const header_length: usize = std.mem.readInt(u32, prefix[12..16], .little);
    if (header_length > max_header_bytes or body_length > max_message_bytes) return error.MessageTooLarge;
    const body_start = 16 + header_length + try padding(header_length, 8);
    if (body_length > max_message_bytes - body_start) return error.MessageTooLarge;
    return body_start + body_length;
}

fn parseMessage(packet: []const u8) !Message {
    const header_length: usize = std.mem.readInt(u32, packet[12..16], .little);
    const body_start = 16 + header_length + try padding(header_length, 8);
    var message: Message = .{ .kind = packet[1], .body = packet[body_start..] };
    var fields = Decoder.init(packet[16..][0..header_length]);
    var seen: [256]bool = @splat(false);
    while (fields.remaining() != 0) {
        try fields.alignTo(8);
        const code = try fields.readByte();
        if (code == 0 or seen[code]) return error.InvalidMessage;
        seen[code] = true;
        const kind = try fields.readSignature();
        if (kind.len == 0 or try signatureEnd(kind, 0, 0, false) != kind.len) return error.InvalidSignature;
        switch (code) {
            4 => {
                if (!std.mem.eql(u8, kind, "s")) return error.InvalidMessage;
                message.error_name = try fields.readString();
            },
            5 => {
                if (!std.mem.eql(u8, kind, "u")) return error.InvalidMessage;
                message.reply_serial = try fields.readU32();
                if (message.reply_serial.? == 0) return error.InvalidMessage;
            },
            8 => {
                if (!std.mem.eql(u8, kind, "g")) return error.InvalidMessage;
                message.signature = try fields.readSignature();
            },
            9 => {
                if (!std.mem.eql(u8, kind, "u") or try fields.readU32() != 0) return error.UnsupportedFileDescriptors;
            },
            else => try fields.skip(kind),
        }
    }
    for (packet[16 + header_length .. body_start]) |byte| if (byte != 0) return error.InvalidMessage;
    if ((message.kind == 2 or message.kind == 3) and message.reply_serial == null) return error.InvalidMessage;
    if (message.kind == 3 and message.error_name == null) return error.InvalidMessage;
    if (message.body.len != 0 and message.signature.len == 0) return error.InvalidMessage;
    return message;
}

pub const Client = struct {
    io: std.Io,
    fd: i32 = -1,
    next_serial: u32 = 1,
    broken: bool = false,

    /// Authenticates and registers with Hello before returning a connection.
    pub fn connect(allocator: Allocator, io: std.Io, address: []const u8, deadline: std.Io.Timestamp) !Client {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        try checkDeadline(io, deadline);
        if (address.len == 0 or address.len > max_address_bytes) return error.InvalidAddress;
        var alternatives = std.mem.splitScalar(u8, address, ';');
        var last_error: anyerror = error.UnsupportedAddress;
        while (alternatives.next()) |alternative| {
            try checkDeadline(io, deadline);
            const endpoint = UnixEndpoint.parse(alternative) catch |err| {
                last_error = err;
                continue;
            };
            var client = connectEndpoint(io, endpoint, deadline) catch |err| {
                if (err == error.Timeout) return err;
                last_error = err;
                continue;
            };
            client.authenticate(deadline) catch |err| {
                client.deinit();
                if (err == error.Timeout) return err;
                last_error = err;
                continue;
            };
            var reply = client.call(allocator, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "Hello", "", "", deadline) catch |err| {
                client.deinit();
                if (err == error.Timeout) return err;
                last_error = err;
                continue;
            };
            defer reply.deinit();
            errdefer client.deinit();
            if (!std.mem.eql(u8, reply.signature, "s")) return error.InvalidMessage;
            var decoder = Decoder.init(reply.body);
            const unique_name = try decoder.readString();
            if (unique_name.len < 2 or unique_name[0] != ':' or decoder.remaining() != 0) return error.InvalidMessage;
            return client;
        }
        return last_error;
    }

    pub fn deinit(self: *Client) void {
        if (comptime builtin.os.tag == .linux) {
            if (self.fd >= 0) _ = linux.close(self.fd);
        }
        self.fd = -1;
        self.broken = true;
    }

    /// The caller owns Reply, including its body and signature, until deinit.
    /// Signals and replies to earlier serials are drained, never retained.
    pub fn call(self: *Client, allocator: Allocator, destination: []const u8, path: []const u8, interface: []const u8, member: []const u8, signature: []const u8, body: []const u8, deadline: std.Io.Timestamp) !Reply {
        try checkDeadline(self.io, deadline);
        if (self.broken or self.fd < 0) return error.Disconnected;
        const serial = self.next_serial;
        self.next_serial +%= 1;
        if (self.next_serial == 0) self.next_serial = 1;
        var request = try encodeCall(allocator, serial, destination, path, interface, member, signature, body);
        defer request.deinit();
        // Once bytes are sent, any interrupted frame invalidates the stream.
        // A remote D-Bus error is a complete reply and does not invalidate it.
        const received = self.exchange(allocator, serial, request.bytes(), deadline) catch |err| {
            self.broken = true;
            return err;
        };
        errdefer allocator.free(received.packet);
        if (received.message.kind == 3) return remoteError(received.message.error_name.?);
        return .{ .allocator = allocator, .packet = received.packet, .signature = received.message.signature, .body = received.message.body };
    }

    fn exchange(self: *Client, allocator: Allocator, serial: u32, request: []const u8, deadline: std.Io.Timestamp) !struct { packet: []u8, message: Message } {
        try self.writeAll(request, deadline);
        while (true) {
            try checkDeadline(self.io, deadline);
            var prefix: [16]u8 = undefined;
            try self.readExact(&prefix, deadline);
            const length = try packetLength(&prefix);
            const packet = try allocator.alloc(u8, length);
            errdefer allocator.free(packet);
            @memcpy(packet[0..16], &prefix);
            try self.readExact(packet[16..], deadline);
            const message = try parseMessage(packet);
            if ((message.kind == 2 or message.kind == 3) and message.reply_serial.? == serial) return .{ .packet = packet, .message = message };
            allocator.free(packet);
        }
    }

    fn authenticate(self: *Client, deadline: std.Io.Timestamp) !void {
        var command: [64]u8 = undefined;
        try self.writeAll(try externalAuth(linux.geteuid(), &command), deadline);
        var line: [512]u8 = undefined;
        const response = try self.readLine(&line, deadline);
        if (!validAuthOk(response)) return error.AuthenticationFailed;
        // Do not negotiate UNIX_FD: this transport never accepts descriptor data.
        try self.writeAll("BEGIN\r\n", deadline);
    }

    fn readLine(self: *Client, buffer: []u8, deadline: std.Io.Timestamp) ![]const u8 {
        var count: usize = 0;
        while (count < buffer.len) {
            try self.readExact(buffer[count..][0..1], deadline);
            count += 1;
            if (buffer[count - 1] == '\n') {
                if (count < 2 or buffer[count - 2] != '\r') return error.AuthenticationFailed;
                return buffer[0 .. count - 2];
            }
        }
        return error.AuthenticationFailed;
    }

    fn waitSocket(self: *Client, events: i16, deadline: std.Io.Timestamp) !void {
        while (true) {
            try checkDeadline(self.io, deadline);
            const remaining = deadline.nanoseconds - std.Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (remaining <= 0) return error.Timeout;
            const timeout: i32 = @intCast(@min(10, @divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
            var descriptors: [1]linux.pollfd = .{.{ .fd = self.fd, .events = events, .revents = 0 }};
            const result = linux.poll(&descriptors, 1, timeout);
            switch (linux.errno(result)) {
                .SUCCESS => {
                    if (result != 0) return;
                },
                .INTR => continue,
                else => return error.Disconnected,
            }
        }
    }

    fn writeAll(self: *Client, bytes: []const u8, deadline: std.Io.Timestamp) !void {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        var offset: usize = 0;
        while (offset < bytes.len) {
            try checkDeadline(self.io, deadline);
            var vector: [1]std.posix.iovec_const = .{.{ .base = bytes[offset..].ptr, .len = bytes.len - offset }};
            const message: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &vector, .iovlen = 1, .control = null, .controllen = 0, .flags = 0 };
            const result = linux.sendmsg(self.fd, &message, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL);
            switch (linux.errno(result)) {
                .SUCCESS => {
                    if (result == 0) return error.Disconnected;
                    offset += result;
                },
                .AGAIN => try self.waitSocket(linux.POLL.OUT, deadline),
                .INTR => continue,
                else => return error.Disconnected,
            }
        }
    }

    fn readExact(self: *Client, bytes: []u8, deadline: std.Io.Timestamp) !void {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        var offset: usize = 0;
        while (offset < bytes.len) {
            try checkDeadline(self.io, deadline);
            const result = linux.recvfrom(self.fd, bytes[offset..].ptr, bytes.len - offset, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(result)) {
                .SUCCESS => {
                    if (result == 0) return error.Disconnected;
                    offset += result;
                },
                .AGAIN => try self.waitSocket(linux.POLL.IN, deadline),
                .INTR => continue,
                else => return error.Disconnected,
            }
        }
    }
};

fn checkDeadline(io: std.Io, deadline: std.Io.Timestamp) error{Timeout}!void {
    if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline.nanoseconds) return error.Timeout;
}

fn connectEndpoint(io: std.Io, endpoint: UnixEndpoint, deadline: std.Io.Timestamp) !Client {
    try checkDeadline(io, deadline);
    const socket = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    switch (linux.errno(socket)) {
        .SUCCESS => {},
        .ACCES, .PERM => return error.AccessDenied,
        else => return error.ConnectionFailed,
    }
    var client: Client = .{ .io = io, .fd = @intCast(socket) };
    errdefer client.deinit();
    const result = linux.connect(client.fd, &endpoint.address, endpoint.length);
    switch (linux.errno(result)) {
        .SUCCESS => {},
        .AGAIN, .INPROGRESS, .ALREADY, .INTR => {
            try client.waitSocket(linux.POLL.OUT, deadline);
            var socket_error: i32 = 0;
            var length: linux.socklen_t = @sizeOf(i32);
            const status = linux.getsockopt(client.fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&socket_error).ptr, &length);
            if (linux.errno(status) != .SUCCESS or length != @sizeOf(i32) or socket_error != 0) return error.ConnectionFailed;
        },
        .ACCES, .PERM => return error.AccessDenied,
        else => return error.ConnectionFailed,
    }
    return client;
}

fn externalAuth(uid: u32, buffer: []u8) ![]const u8 {
    var decimal: [10]u8 = undefined;
    const identity = try std.fmt.bufPrint(&decimal, "{d}", .{uid});
    const prefix = "\x00AUTH EXTERNAL ";
    const length = prefix.len + identity.len * 2 + 2;
    if (buffer.len < length) return error.NoSpaceLeft;
    @memcpy(buffer[0..prefix.len], prefix);
    const hex = "0123456789abcdef";
    for (identity, 0..) |byte, index| {
        buffer[prefix.len + index * 2] = hex[byte >> 4];
        buffer[prefix.len + index * 2 + 1] = hex[byte & 15];
    }
    @memcpy(buffer[length - 2 .. length], "\r\n");
    return buffer[0..length];
}

fn validAuthOk(line: []const u8) bool {
    if (line.len != 35 or !std.mem.startsWith(u8, line, "OK ")) return false;
    for (line[3..]) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

fn remoteError(name: []const u8) anyerror {
    if (std.mem.eql(u8, name, "org.freedesktop.DBus.Error.AccessDenied") or std.mem.eql(u8, name, "org.freedesktop.DBus.Error.AuthFailed")) return error.AccessDenied;
    inline for (.{ "UnknownMethod", "UnknownInterface", "UnknownObject", "ServiceUnknown", "NameHasNoOwner" }) |suffix| {
        if (std.mem.eql(u8, name, "org.freedesktop.DBus.Error." ++ suffix)) return error.Unsupported;
    }
    if (std.mem.eql(u8, name, "org.freedesktop.DBus.Error.NoReply") or std.mem.eql(u8, name, "org.freedesktop.DBus.Error.Timeout") or std.mem.eql(u8, name, "org.freedesktop.DBus.Error.TimedOut")) return error.Timeout;
    return error.DBusError;
}

// Recorded little-endian frames. The peer is the system boundary; the public
// call API is exercised without mocking an internal transport collaborator.
const recorded_u32_reply = [_]u8{
    'l', 2, 0,   1, 4, 0, 0, 0, 9, 0, 0,   0, 15, 0,   0, 0,
    5,   1, 'u', 0, 1, 0, 0, 0, 8, 1, 'g', 0, 1,  'u', 0, 0,
    42,  0, 0,   0,
};

const WireTest = struct {
    client: Client,
    peer: Client,
    deadline: std.Io.Timestamp,

    fn init() !WireTest {
        if (comptime builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "D-Bus socket fixtures require Linux");
        var pair: [2]i32 = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &pair)) != .SUCCESS) return error.SocketPairFailed;
        return .{
            .client = .{ .io = std.testing.io, .fd = pair[0] },
            .peer = .{ .io = std.testing.io, .fd = pair[1] },
            .deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromSeconds(2)),
        };
    }

    fn deinit(self: *WireTest) void {
        self.client.deinit();
        self.peer.deinit();
    }
};

test "computer dbus recorded SASL EXTERNAL uid and authentication response" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x00AUTH EXTERNAL 31303030\r\n", try externalAuth(1000, &buffer));
    try std.testing.expectEqualStrings("\x00AUTH EXTERNAL 30\r\n", try externalAuth(0, &buffer));
    try std.testing.expectEqualStrings("\x00AUTH EXTERNAL 34323934393637323935\r\n", try externalAuth(std.math.maxInt(u32), &buffer));
    try std.testing.expect(validAuthOk("OK 0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!validAuthOk("REJECTED EXTERNAL"));
    try std.testing.expect(!validAuthOk("OK 0123456789abcdef0123456789abcdeg"));
}

test "computer dbus percent decoded path and abstract UNIX addresses" {
    const path = try UnixEndpoint.parse("unix:path=/tmp/dbus%20test%2csocket,guid=0123");
    try std.testing.expectEqualStrings("/tmp/dbus test,socket", std.mem.sliceTo(&path.address.path, 0));
    try std.testing.expectEqual(@as(u32, 24), path.length);
    const abstract = try UnixEndpoint.parse("unix:abstract=dbus%2Ftest%3Bname");
    try std.testing.expectEqual(@as(u8, 0), abstract.address.path[0]);
    try std.testing.expectEqualStrings("dbus/test;name", abstract.address.path[1..15]);
    try std.testing.expectEqual(@as(u32, 17), abstract.length);
    try std.testing.expectError(error.InvalidAddress, UnixEndpoint.parse("unix:path=/tmp/%zz"));
    try std.testing.expectError(error.InvalidAddress, UnixEndpoint.parse("unix:path=/tmp/%00bad"));
    try std.testing.expectError(error.InvalidAddress, UnixEndpoint.parse("unix:path=/tmp/a,abstract=b"));
    try std.testing.expectError(error.UnsupportedAddress, UnixEndpoint.parse("tcp:host=localhost,port=1"));
}

test "computer dbus recorded AT-SPI structs arrays and variants" {
    const recorded = [_]u8{
        1,   0, 0, 0,   'x', 0,   0, 0,
        15,  0, 0, 0,   0,   0,   0, 0,
        2,   0, 0, 0,   ':', '1', 0, 0,
        2,   0, 0, 0,   '/', 'a', 0, 1,
        'v', 0, 1, 'u', 0,   0,   0, 0,
        42,  0, 0, 0,
    };
    var encoder = Encoder.init(std.testing.allocator);
    defer encoder.deinit();
    try encoder.writeString("x");
    const array = try encoder.beginArray(8);
    try encoder.alignTo(8);
    try encoder.writeString(":1");
    try encoder.writeObjectPath("/a");
    encoder.endArray(array);
    try encoder.writeSignature("v");
    try encoder.writeSignature("u");
    try encoder.writeU32(42);
    try std.testing.expectEqualSlices(u8, &recorded, encoder.bytes());
    var decoder = Decoder.init(&recorded);
    try std.testing.expectEqualStrings("x", try decoder.readString());
    var children = try decoder.readArray(8);
    try children.alignTo(8);
    try std.testing.expectEqualStrings(":1", try children.readString());
    try std.testing.expectEqualStrings("/a", try children.readObjectPath());
    try std.testing.expectEqual(@as(usize, 0), children.remaining());
    try std.testing.expectEqualStrings("v", try decoder.readSignature());
    try decoder.skip("v");
    try std.testing.expectEqual(@as(usize, 0), decoder.remaining());
}

test "computer dbus array decoders preserve nonzero alignment origins" {
    var encoder = Encoder.init(std.testing.allocator);
    defer encoder.deinit();
    try encoder.writeU32(7);
    try encoder.writeU32(8);
    const array = try encoder.beginArray(1);
    try encoder.writeSignature("t");
    try encoder.writeU64(99);
    encoder.endArray(array);
    try encoder.writeU32(10);
    var decoder = Decoder.init(encoder.bytes());
    try std.testing.expectEqual(@as(u32, 7), try decoder.readU32());
    try std.testing.expectEqual(@as(u32, 8), try decoder.readU32());
    var values = try decoder.readArray(1);
    try std.testing.expectEqualStrings("t", try values.readSignature());
    try std.testing.expectEqual(@as(u64, 99), try values.readU64());
    try std.testing.expectEqual(@as(usize, 0), values.remaining());
    try std.testing.expectEqual(@as(u32, 10), try decoder.readU32());
}

test "computer dbus public call matches serial and ignores signals" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    const signal = [_]u8{ 'l', 4, 0, 1, 0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0 };
    try wire.peer.writeAll(&signal, wire.deadline);
    var unrelated = recorded_u32_reply;
    std.mem.writeInt(u32, unrelated[20..24], 77, .little);
    try wire.peer.writeAll(&unrelated, wire.deadline);
    try wire.peer.writeAll(&recorded_u32_reply, wire.deadline);
    var reply = try wire.client.call(std.testing.allocator, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetConnectionUnixProcessID", "s", &.{ 2, 0, 0, 0, ':', '1', 0 }, wire.deadline);
    defer reply.deinit();
    try std.testing.expectEqualStrings("u", reply.signature);
    var decoder = Decoder.init(reply.body);
    try std.testing.expectEqual(@as(u32, 42), try decoder.readU32());
    var prefix: [16]u8 = undefined;
    try wire.peer.readExact(&prefix, wire.deadline);
    try std.testing.expectEqual(@as(u8, 1), prefix[1]);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, prefix[8..12], .little));
    const rest = try std.testing.allocator.alloc(u8, (try packetLength(&prefix)) - 16);
    defer std.testing.allocator.free(rest);
    try wire.peer.readExact(rest, wire.deadline);
    try std.testing.expect(std.mem.find(u8, rest, "GetConnectionUnixProcessID") != null);
}

test "computer dbus public call rejects expired deadlines and oversized frames" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    try std.testing.expectError(error.Timeout, wire.client.call(std.testing.allocator, "a.b", "/", "a.b", "Get", "", "", .zero));
    var oversized = recorded_u32_reply;
    std.mem.writeInt(u32, oversized[4..8], max_message_bytes, .little);
    try wire.peer.writeAll(oversized[0..16], wire.deadline);
    try std.testing.expectError(error.MessageTooLarge, wire.client.call(std.testing.allocator, "a.b", "/", "a.b", "Get", "", "", wire.deadline));
    try std.testing.expectError(error.Disconnected, wire.client.call(std.testing.allocator, "a.b", "/", "a.b", "Get", "", "", wire.deadline));
}

test "computer dbus malformed signatures padding and terminators are rejected" {
    inline for (.{ "a", "()", "(u", "{sv}", "a{vv}", "a{svv}", ")", "z" }) |signature| {
        var encoder = Encoder.init(std.testing.allocator);
        defer encoder.deinit();
        try std.testing.expectError(error.InvalidSignature, encoder.writeSignature(signature));
    }
    var string = Decoder.init(&.{ 2, 0, 0, 0, 'a', 'b', 1 });
    try std.testing.expectError(error.InvalidString, string.readString());
    var boolean = Decoder.init(&.{ 2, 0, 0, 0 });
    try std.testing.expectError(error.InvalidMessage, boolean.readBool());
    var padded = Decoder.init(&.{ 1, 1, 0, 0, 2, 0, 0, 0 });
    _ = try padded.readByte();
    try std.testing.expectError(error.InvalidMessage, padded.readU32());
}

const RecordedBus = struct {
    listener: Client,
    deadline: std.Io.Timestamp,
    failure: ?anyerror = null,

    fn run(self: *RecordedBus) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn serve(self: *RecordedBus) !void {
        var peer: Client = .{ .io = std.testing.io };
        while (peer.fd < 0) {
            try checkDeadline(std.testing.io, self.deadline);
            const accepted = linux.accept4(self.listener.fd, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
            switch (linux.errno(accepted)) {
                .SUCCESS => peer.fd = @intCast(accepted),
                .AGAIN => try self.listener.waitSocket(linux.POLL.IN, self.deadline),
                .INTR => continue,
                else => return error.AcceptFailed,
            }
        }
        defer peer.deinit();
        var expected: [64]u8 = undefined;
        const auth = try externalAuth(linux.geteuid(), &expected);
        var received: [64]u8 = undefined;
        try peer.readExact(received[0..auth.len], self.deadline);
        try std.testing.expectEqualSlices(u8, auth, received[0..auth.len]);
        // Send the recorded response in two writes, exercising exact reads.
        try peer.writeAll("OK 0123456789abcdef", self.deadline);
        try peer.writeAll("0123456789abcdef\r\n", self.deadline);
        try peer.readExact(received[0..7], self.deadline);
        try std.testing.expectEqualStrings("BEGIN\r\n", received[0..7]);
        var prefix: [16]u8 = undefined;
        try peer.readExact(&prefix, self.deadline);
        const length = try packetLength(&prefix);
        var request: [4096]u8 = undefined;
        if (length > request.len) return error.MessageTooLarge;
        @memcpy(request[0..16], &prefix);
        try peer.readExact(request[16..length], self.deadline);
        try std.testing.expectEqual(@as(u8, 1), prefix[1]);
        try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, prefix[8..12], .little));
        try std.testing.expect(std.mem.find(u8, request[16..length], "Hello\x00") != null);
        const hello_reply = [_]u8{
            'l', 2, 0,   1, 9,   0,   0,   0,   2, 0, 0,   0, 15, 0,   0, 0,
            5,   1, 'u', 0, 1,   0,   0,   0,   8, 1, 'g', 0, 1,  's', 0, 0,
            4,   0, 0,   0, ':', '1', '.', '7', 0,
        };
        try peer.writeAll(&hello_reply, self.deadline);
    }
};

test "computer dbus public connect performs EXTERNAL BEGIN and Hello" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "D-Bus authentication fixture requires Linux");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var address_buffer: [128]u8 = undefined;
    const address = try std.fmt.bufPrint(&address_buffer, "unix:abstract=reirin-dbus-test-{s}", .{tmp.sub_path});
    const endpoint = try UnixEndpoint.parse(address);
    const socket = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(socket) != .SUCCESS) return error.SocketFailed;
    var bus: RecordedBus = .{
        .listener = .{ .io = std.testing.io, .fd = @intCast(socket) },
        .deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromSeconds(2)),
    };
    defer bus.listener.deinit();
    if (linux.errno(linux.bind(bus.listener.fd, @ptrCast(&endpoint.address), endpoint.length)) != .SUCCESS) return error.BindFailed;
    if (linux.errno(linux.listen(bus.listener.fd, 1)) != .SUCCESS) return error.ListenFailed;
    const worker = try std.Thread.spawn(.{}, RecordedBus.run, .{&bus});
    const connected = Client.connect(std.testing.allocator, std.testing.io, address, bus.deadline);
    worker.join();
    var client = connected catch |err| return bus.failure orelse err;
    defer client.deinit();
    if (bus.failure) |err| return err;
    try std.testing.expectEqual(@as(u32, 2), client.next_serial);
    try std.testing.expect(!client.broken);
    try std.testing.expectError(error.Timeout, Client.connect(std.testing.allocator, std.testing.io, address, .zero));
}

test "computer dbus public call propagates remote errors without breaking connection" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    // Error name is a string variant followed by the reply serial header.
    const denied = [_]u8{
        'l', 3,   0,   1,   0,   0,   0,   0,   9,   0,   0,   0,   56,  0,   0,   0,
        4,   1,   's', 0,   39,  0,   0,   0,   'o', 'r', 'g', '.', 'f', 'r', 'e', 'e',
        'd', 'e', 's', 'k', 't', 'o', 'p', '.', 'D', 'B', 'u', 's', '.', 'E', 'r', 'r',
        'o', 'r', '.', 'A', 'c', 'c', 'e', 's', 's', 'D', 'e', 'n', 'i', 'e', 'd', 0,
        5,   1,   'u', 0,   1,   0,   0,   0,
    };
    try wire.peer.writeAll(&denied, wire.deadline);
    try std.testing.expectError(error.AccessDenied, wire.client.call(std.testing.allocator, "a.b", "/", "a.b", "Get", "", "", wire.deadline));
    try std.testing.expect(!wire.client.broken);
    var next_reply = recorded_u32_reply;
    std.mem.writeInt(u32, next_reply[20..24], 2, .little);
    try wire.peer.writeAll(&next_reply, wire.deadline);
    var reply = try wire.client.call(std.testing.allocator, "a.b", "/", "a.b", "Get", "", "", wire.deadline);
    defer reply.deinit();
    try std.testing.expectEqualStrings("u", reply.signature);
}

test "computer dbus public call bounds a stalled partial reply by deadline" {
    try test_tier.requireSlow();
    var wire = try WireTest.init();
    defer wire.deinit();
    try wire.peer.writeAll(recorded_u32_reply[0..19], wire.deadline);
    const deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromMilliseconds(2));
    try std.testing.expectError(error.Timeout, wire.client.call(std.testing.allocator, "a.b", "/", "a.b", "Get", "", "", deadline));
    try std.testing.expect(wire.client.broken);
}
