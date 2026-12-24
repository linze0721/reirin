//! Environment-selected HTTP CONNECT tunnels. The vendored Zig 0.16 client has
//! one connection hook so its private Connection.Tls, CA bundle, origin SNI and
//! certificate verification remain unchanged, including on redirects. The
//! vendored TLS client only adds IP-literal hosts: no SNI, iPAddress SAN match,
//! full CA chain verification. CONNECT reads are bounded to 8 KiB and use the
//! caller's cancelable Io; existing operation deadlines cancel DNS, TCP, and
//! tunnel negotiation together.
const std = @import("std");
const test_tier = @import("test_tier");
const tcp_connect = @import("tcp_connect.zig");
// Installed from each executable's existing environment setup, never scanned at startup.
pub var getenv: *const fn ([]const u8) ?[]const u8 = emptyEnvironment;

fn emptyEnvironment(_: []const u8) ?[]const u8 {
    return null;
}

pub const Client = @import("http_proxy_client.zig");
pub const TlsClient = @import("tls_client.zig");

comptime {
    if (@import("builtin").is_test) {
        _ = @import("http_proxy_client.zig");
        _ = @import("tcp_connect.zig");
        _ = @import("tls_client.zig");
    }
}
pub const Error = std.mem.Allocator.Error || std.Io.net.HostName.ConnectError ||
    std.Io.net.Stream.Reader.Error || std.Io.net.Stream.Writer.Error || error{
    InvalidProxyUrl,
    UnsupportedProxyScheme,
    HttpsProxyUnsupported,
    ProxyAuthenticationFailed,
    ProxyRefused,
    ProxyResponseInvalid,
    ProxyResponseHeadTooLarge,
    ProxyConnectionClosed,
};

/// Borrowed immutable proxy values. Keep their environment alive while in use.
pub const Environment = struct {
    http_lower: ?[]const u8 = null,
    http_upper: ?[]const u8 = null,
    https_lower: ?[]const u8 = null,
    https_upper: ?[]const u8 = null,
    no_lower: ?[]const u8 = null,
    no_upper: ?[]const u8 = null,

    pub fn selected(self: Environment, tls: bool, host: []const u8, port: u16) ?[]const u8 {
        if (bypassed(self.no_lower orelse self.no_upper orelse "", host, port)) return null;
        const value = if (tls) self.https_lower orelse self.https_upper else self.http_lower orelse self.http_upper;
        const proxy = value orelse return null;
        return if (proxy.len == 0) null else proxy;
    }

    /// Opens a route from this snapshot without consulting the current thread.
    pub fn connect(self: Environment, alloc: std.mem.Allocator, io: std.Io, origin: []const u8, pinned: []const u8, port: u16, tls: bool) Error!?std.Io.net.Stream {
        const text = self.selected(tls, origin, port) orelse return null;
        return try openTunnel(alloc, io, text, pinned, port);
    }
};

pub fn captureEnvironment() Environment {
    return .{
        .http_lower = getenv("http_proxy"),
        .http_upper = getenv("HTTP_PROXY"),
        .https_lower = getenv("https_proxy"),
        .https_upper = getenv("HTTPS_PROXY"),
        .no_lower = getenv("no_proxy"),
        .no_upper = getenv("NO_PROXY"),
    };
}

fn unbracket(host: []const u8) []const u8 {
    return if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
}

fn bypassed(list: []const u8, raw_host: []const u8, port: u16) bool {
    const host = unbracket(raw_host);
    var entries = std.mem.splitScalar(u8, list, ',');
    while (entries.next()) |raw_entry| {
        var entry = std.mem.trim(u8, raw_entry, " \t");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (entry[0] == '[') {
            const close = std.mem.findScalar(u8, entry, ']') orelse continue;
            if (close + 1 < entry.len) {
                if (entry[close + 1] != ':') continue;
                const required = std.fmt.parseInt(u16, entry[close + 2 ..], 10) catch continue;
                if (required != port) continue;
            }
            entry = entry[1..close];
        } else if (std.mem.countScalar(u8, entry, ':') == 1) {
            const colon = std.mem.findScalar(u8, entry, ':').?;
            const required = std.fmt.parseInt(u16, entry[colon + 1 ..], 10) catch continue;
            if (required != port) continue;
            entry = entry[0..colon];
        }
        if (entry.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, entry)) return true;
        // IP literals compare as addresses, not domain suffixes.
        const entry_ip = std.Io.net.IpAddress.parse(entry, 0) catch null;
        const host_ip = std.Io.net.IpAddress.parse(host, 0) catch null;
        if (entry_ip != null or host_ip != null) {
            if (entry_ip != null and host_ip != null and entry_ip.?.eql(&host_ip.?)) return true;
            continue;
        }
        if (entry[0] == '.') entry = entry[1..];
        if (entry.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, entry)) return true;
        if (host.len > entry.len and host[host.len - entry.len - 1] == '.' and
            std.ascii.eqlIgnoreCase(host[host.len - entry.len ..], entry)) return true;
    }
    return false;
}

const Proxy = struct {
    host: []const u8,
    port: u16,
    authorization: ?[]const u8,

    fn parse(alloc: std.mem.Allocator, text: []const u8) Error!Proxy {
        const uri = if (std.mem.find(u8, text, "://") != null)
            std.Uri.parse(text) catch return error.InvalidProxyUrl
        else
            std.Uri.parse(try std.fmt.allocPrint(alloc, "http://{s}", .{text})) catch return error.InvalidProxyUrl;
        const tls = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        if (!tls and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.UnsupportedProxyScheme;
        if (tls) return error.HttpsProxyUnsupported;
        const host_name = uri.getHostAlloc(alloc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidProxyUrl,
        };
        const host = unbracket(host_name.bytes);
        if (host.len == 0 or host.len > std.Io.net.HostName.max_len) return error.InvalidProxyUrl;
        for (host) |c| if (c <= 32 or c == 127 or c == '/' or c == '@') return error.InvalidProxyUrl;
        if (uri.port == 0 or uri.query != null or uri.fragment != null) return error.InvalidProxyUrl;
        const path = uri.path.percent_encoded;
        if (path.len != 0 and !std.mem.eql(u8, path, "/")) return error.InvalidProxyUrl;
        const port = uri.port orelse 80;
        var authorization: ?[]const u8 = null;
        if (uri.user != null or uri.password != null) {
            const user = try decode(alloc, uri.user orelse .empty);
            const password = try decode(alloc, uri.password orelse .empty);
            const credentials = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ user, password });
            const size = std.base64.standard.Encoder.calcSize(credentials.len);
            const value = try alloc.alloc(u8, "Basic ".len + size);
            @memcpy(value[0..6], "Basic ");
            _ = std.base64.standard.Encoder.encode(value[6..], credentials);
            authorization = value;
        }
        return .{ .host = host, .port = port, .authorization = authorization };
    }
};

fn decode(alloc: std.mem.Allocator, component: std.Uri.Component) Error![]const u8 {
    return switch (component) {
        .raw => |raw| raw,
        .percent_encoded => |encoded| blk: {
            const result = try alloc.alloc(u8, encoded.len);
            var len: usize = 0;
            var index: usize = 0;
            while (index < encoded.len) : (index += 1) {
                if (encoded[index] == '%') {
                    if (index + 2 >= encoded.len) return error.InvalidProxyUrl;
                    result[len] = std.fmt.parseInt(u8, encoded[index + 1 .. index + 3], 16) catch return error.InvalidProxyUrl;
                    index += 2;
                } else result[len] = encoded[index];
                len += 1;
            }
            break :blk result[0..len];
        },
    };
}

/// Returns null for a direct route. Caller owns the returned tunnel stream.
pub fn connect(alloc: std.mem.Allocator, io: std.Io, host: []const u8, port: u16, tls: bool) Error!?std.Io.net.Stream {
    return connectPinned(alloc, io, host, host, port, tls);
}

/// Selects bypass/proxy by origin, but CONNECTs the already validated pinned IP.
/// Caller owns the returned tunnel stream; origin TLS is the caller's responsibility.
pub fn connectPinned(alloc: std.mem.Allocator, io: std.Io, origin: []const u8, pinned: []const u8, port: u16, tls: bool) Error!?std.Io.net.Stream {
    return captureEnvironment().connect(alloc, io, origin, pinned, port, tls);
}

fn writeConnect(writer: *std.Io.Writer, host: []const u8, port: u16, authorization: ?[]const u8) std.Io.Writer.Error!void {
    const ipv6 = std.mem.findScalar(u8, host, ':') != null;
    const before: []const u8 = if (ipv6) "[" else "";
    const after: []const u8 = if (ipv6) "]" else "";
    try writer.print("CONNECT {s}{s}{s}:{d} HTTP/1.1\r\nHost: {s}{s}{s}:{d}\r\n", .{ before, host, after, port, before, host, after, port });
    if (authorization) |value| try writer.print("Proxy-Authorization: {s}\r\n", .{value});
    try writer.writeAll("\r\n");
}

fn responseStatus(head: []const u8) Error!void {
    const end = std.mem.find(u8, head, "\r\n") orelse return error.ProxyResponseInvalid;
    const line = head[0..end];
    if (line.len < 12 or (!std.mem.startsWith(u8, line, "HTTP/1.1 ") and !std.mem.startsWith(u8, line, "HTTP/1.0 ")) or
        (line.len > 12 and line[12] != ' ')) return error.ProxyResponseInvalid;
    const status = std.fmt.parseInt(u16, line[9..12], 10) catch return error.ProxyResponseInvalid;
    if (status == 407) return error.ProxyAuthenticationFailed;
    if (status < 200 or status >= 300) return error.ProxyRefused;
}

fn openTunnel(alloc: std.mem.Allocator, io: std.Io, text: []const u8, host: []const u8, port: u16) Error!std.Io.net.Stream {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const proxy = try Proxy.parse(arena.allocator(), text);
    const proxy_host: std.Io.net.HostName = if (std.Io.net.IpAddress.parse(proxy.host, 0)) |_|
        .{ .bytes = proxy.host }
    else |_|
        std.Io.net.HostName.init(proxy.host) catch return error.InvalidProxyUrl;
    var stream = try tcp_connect.connect(alloc, io, proxy_host, proxy.port);
    errdefer stream.close(io);
    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    writeConnect(&writer.interface, unbracket(host), port, proxy.authorization) catch return writer.err orelse error.ProxyConnectionClosed;
    writer.interface.flush() catch return writer.err orelse error.ProxyConnectionClosed;
    // A one-byte underlying buffer cannot read any TLS/application bytes beyond
    // the CONNECT head. No untrusted proxy body is retained or logged.
    var read_buffer: [1]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var head: [8192]u8 = undefined;
    var len: usize = 0;
    while (len < head.len) {
        head[len] = reader.interface.takeByte() catch return reader.err orelse error.ProxyConnectionClosed;
        len += 1;
        if (std.mem.endsWith(u8, head[0..len], "\r\n\r\n")) {
            try responseStatus(head[0..len]);
            return stream;
        }
    }
    return error.ProxyResponseHeadTooLarge;
}

test "http proxy lowercase environment precedence and empty override" {
    const env: Environment = .{ .http_lower = "lower", .http_upper = "upper", .https_lower = "tls-lower", .https_upper = "tls-upper" };
    try std.testing.expectEqualStrings("lower", env.selected(false, "origin.test", 80).?);
    try std.testing.expectEqualStrings("tls-lower", env.selected(true, "origin.test", 443).?);
    try std.testing.expectEqualStrings("upper", (Environment{ .http_upper = "upper" }).selected(false, "origin.test", 80).?);
    try std.testing.expect((Environment{ .http_lower = "", .http_upper = "upper" }).selected(false, "origin.test", 80) == null);
    try std.testing.expect((Environment{ .http_upper = "upper", .no_lower = "", .no_upper = "*" }).selected(false, "origin.test", 80) != null);
}

test "http proxy NO_PROXY matching table" {
    const Case = struct { list: []const u8, host: []const u8, port: u16 = 443, expected: bool };
    const cases = [_]Case{
        .{ .list = "", .host = "localhost", .expected = false },
        .{ .list = "*", .host = "anywhere", .expected = true },
        .{ .list = "example.com", .host = "EXAMPLE.COM", .expected = true },
        .{ .list = ".example.com", .host = "example.com", .expected = true },
        .{ .list = "example.com", .host = "sub.example.com", .expected = true },
        .{ .list = "example.com", .host = "notexample.com", .expected = false },
        .{ .list = "example.com:443", .host = "sub.example.com", .expected = true },
        .{ .list = "example.com:80", .host = "example.com", .expected = false },
        .{ .list = " localhost, 127.0.0.1 ", .host = "127.0.0.1", .expected = true },
        .{ .list = "127.0.0.1", .host = "127.0.0.2", .expected = false },
        .{ .list = "::1", .host = "::1", .expected = true },
        .{ .list = "[::1]:443", .host = "::1", .expected = true },
        .{ .list = "[::1]:80", .host = "::1", .expected = false },
        .{ .list = "::1", .host = "0:0:0:0:0:0:0:1", .expected = true },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, bypassed(case.list, case.host, case.port));
}

test "http proxy CONNECT exact bytes and decoded credentials" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proxy = try Proxy.parse(arena.allocator(), "http://us%65r:p%40ss@localhost:3128");
    try std.testing.expectEqualStrings("Basic dXNlcjpwQHNz", proxy.authorization.?);
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeConnect(&writer, "origin.test", 443, proxy.authorization);
    try std.testing.expectEqualStrings("CONNECT origin.test:443 HTTP/1.1\r\nHost: origin.test:443\r\nProxy-Authorization: Basic dXNlcjpwQHNz\r\n\r\n", writer.buffered());
}

test "http proxy errors never contain credentials or response text" {
    try std.testing.expectError(error.ProxyAuthenticationFailed, responseStatus("HTTP/1.1 407 secret-password\r\n\r\n"));
    try std.testing.expectError(error.ProxyRefused, responseStatus("HTTP/1.1 403 secret-password\r\n\r\n"));
    try std.testing.expectError(error.HttpsProxyUnsupported, Proxy.parse(std.testing.allocator, "https://secret-user:secret-password@localhost"));
}

/// One loopback reply, or a CONNECT followed by forwarding one bodyless request.
const TunnelTestServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server = undefined,
    reply: []const u8,
    forward_to: ?std.Io.net.IpAddress,
    head: [8192]u8 = undefined,
    head_len: usize = 0,
    thread: ?std.Thread = null,
    failure: ?anyerror = null,

    fn start(self: *TunnelTestServer, reply: []const u8, forward_to: ?std.Io.net.IpAddress) !void {
        self.* = .{ .reply = reply, .forward_to = forward_to };
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        const io = self.io_backend.io();
        self.server = try address.listen(io, .{ .reuse_address = true });
        errdefer self.server.deinit(io);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *TunnelTestServer) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn serve(self: *TunnelTestServer) !void {
        const io = self.io_backend.io();
        const connection = try self.server.accept(io);
        defer connection.close(io);
        var read_buffer: [1024]u8 = undefined;
        var reader = connection.reader(io, &read_buffer);
        self.head_len = try read_head(&reader.interface, &self.head);
        if (self.forward_to) |address| {
            const origin = try address.connect(io, .{ .mode = .stream });
            defer origin.close(io);
            try write_all(io, connection, self.reply);

            var forwarded_head: [8192]u8 = undefined;
            const request_len = try read_head(&reader.interface, &forwarded_head);
            try write_all(io, origin, forwarded_head[0..request_len]);

            var origin_buffer: [4096]u8 = undefined;
            var origin_reader = origin.reader(io, &origin_buffer);
            var write_buffer: [4096]u8 = undefined;
            var writer = connection.writer(io, &write_buffer);
            _ = try origin_reader.interface.streamRemaining(&writer.interface);
            try writer.interface.flush();
        } else {
            try write_all(io, connection, self.reply);
        }
    }

    fn read_head(reader: *std.Io.Reader, buffer: []u8) !usize {
        var len: usize = 0;
        while (len < buffer.len) {
            buffer[len] = try reader.takeByte();
            len += 1;
            if (std.mem.endsWith(u8, buffer[0..len], "\r\n\r\n")) return len;
        }
        return error.TestRequestHeadTooLarge;
    }

    fn write_all(io: std.Io, stream: std.Io.net.Stream, bytes: []const u8) !void {
        var buffer: [4096]u8 = undefined;
        var writer = stream.writer(io, &buffer);
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
    }

    fn finish(self: *TunnelTestServer) !void {
        const io = self.io_backend.io();
        // A missing CONNECT or an earlier failure may leave accept waiting.
        // Wake it without racing listener close, so unused proxies fail too.
        if (self.thread != null) {
            if (self.server.socket.address.connect(io, .{ .mode = .stream })) |wakeup| {
                wakeup.close(io);
            } else |_| {}
        }
        if (self.thread) |thread| thread.join();
        self.thread = null;
        if (self.failure) |err| return err;
    }

    fn deinit(self: *TunnelTestServer) void {
        const io = self.io_backend.io();
        self.finish() catch {};
        self.server.deinit(io);
    }

    fn port(self: *const TunnelTestServer) u16 {
        return self.server.socket.address.getPort();
    }

    fn request_head(self: *const TunnelTestServer) []const u8 {
        return self.head[0..self.head_len];
    }
};

fn expect_loopback_tunnel_error(reply: []const u8, expected: anyerror) !void {
    var server: TunnelTestServer = undefined;
    try server.start(reply, null);
    defer server.deinit();
    var url_buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}", .{server.port()});
    const result = openTunnel(std.testing.allocator, std.testing.io, url, "origin.test", 443);
    // Also close an unexpectedly accepted tunnel before reporting the failure.
    if (result) |stream| stream.close(std.testing.io) else |_| {}
    try server.finish();
    try std.testing.expectError(expected, result);
    try std.testing.expectEqualStrings("CONNECT origin.test:443 HTTP/1.1\r\nHost: origin.test:443\r\n\r\n", server.request_head());
}

test "http proxy loopback rejects refused malformed and oversized response heads" {
    try test_tier.requireSlow();
    const prefix = "HTTP/1.1 200 Connection Established\r\nX-Fill: ";
    const cases = [_]struct { reply: []const u8, expected: anyerror }{
        .{ .reply = "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=loopback\r\nContent-Length: 0\r\n\r\n", .expected = error.ProxyAuthenticationFailed },
        .{ .reply = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n", .expected = error.ProxyRefused },
        .{ .reply = "NOTHTTP 200 OK\r\n\r\n", .expected = error.ProxyResponseInvalid },
        .{ .reply = "HTTP/1.1 2xx Invalid\r\n\r\n", .expected = error.ProxyResponseInvalid },
        .{ .reply = "HTTP/1.1 200X\r\n\r\n", .expected = error.ProxyResponseInvalid },
        .{ .reply = prefix ++ ("x" ** (8192 - prefix.len)), .expected = error.ProxyResponseHeadTooLarge },
    };
    for (cases) |case| try expect_loopback_tunnel_error(case.reply, case.expected);
}

test "http proxy loopback 200 accepts tunnel without consuming origin bytes" {
    try test_tier.requireSlow();
    const payload = "first-origin-bytes";
    var server: TunnelTestServer = undefined;
    try server.start("HTTP/1.1 200 Connection Established\r\n\r\n" ++ payload, null);
    defer server.deinit();
    var url_buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}", .{server.port()});
    const stream = try openTunnel(std.testing.allocator, std.testing.io, url, "origin.test", 443);
    defer stream.close(std.testing.io);
    var read_buffer: [64]u8 = undefined;
    var reader = stream.reader(std.testing.io, &read_buffer);
    var body: [payload.len]u8 = undefined;
    try reader.interface.readSliceAll(&body);
    try std.testing.expectEqualStrings(payload, &body);
    try server.finish();
    try std.testing.expectEqualStrings("CONNECT origin.test:443 HTTP/1.1\r\nHost: origin.test:443\r\n\r\n", server.request_head());
}

test "http proxy Client request forwards through CONNECT to loopback HTTP origin" {
    try test_tier.requireSlow();
    const body = "loopback origin through CONNECT";
    const origin_reply = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    );
    var origin: TunnelTestServer = undefined;
    try origin.start(origin_reply, null);
    defer origin.deinit();
    var proxy: TunnelTestServer = undefined;
    try proxy.start("HTTP/1.1 200 Connection Established\r\n\r\n", origin.server.socket.address);
    defer proxy.deinit();

    const FixtureEnvironment = struct {
        var proxy_url: ?[]const u8 = null;

        fn get(name: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, name, "http_proxy")) proxy_url else null;
        }
    };
    var proxy_url_buffer: [128]u8 = undefined;
    const selected_proxy_url = try std.fmt.bufPrint(&proxy_url_buffer, "http://user:pass@127.0.0.1:{d}", .{proxy.port()});
    const previous_getenv = getenv;
    const previous_proxy_url = FixtureEnvironment.proxy_url;
    FixtureEnvironment.proxy_url = selected_proxy_url;
    getenv = FixtureEnvironment.get;
    defer {
        getenv = previous_getenv;
        FixtureEnvironment.proxy_url = previous_proxy_url;
    }

    var client: Client = .{ .allocator = std.testing.allocator, .io = std.testing.io, .proxy_environment = captureEnvironment() };
    FixtureEnvironment.proxy_url = "https://another-session.invalid";
    defer client.deinit();
    var origin_url_buffer: [128]u8 = undefined;
    const origin_url = try std.fmt.bufPrint(&origin_url_buffer, "http://127.0.0.1:{d}/through-tunnel?mode=loopback", .{origin.port()});
    var request = try client.request(.GET, try std.Uri.parse(origin_url), .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
    });
    defer request.deinit();
    try request.sendBodiless();
    var response = try request.receiveHead(&.{});
    try std.testing.expectEqual(std.http.Status.ok, response.head.status);
    var transfer_buffer: [256]u8 = undefined;
    const received = try response.reader(&transfer_buffer).allocRemaining(std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(received);
    try std.testing.expectEqualStrings(body, received);
    try proxy.finish();
    try origin.finish();

    var expected_connect_buffer: [256]u8 = undefined;
    const expected_connect = try std.fmt.bufPrint(
        &expected_connect_buffer,
        "CONNECT 127.0.0.1:{d} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nProxy-Authorization: Basic dXNlcjpwYXNz\r\n\r\n",
        .{ origin.port(), origin.port() },
    );
    try std.testing.expectEqualStrings(expected_connect, proxy.request_head());
    try std.testing.expect(std.mem.startsWith(u8, origin.request_head(), "GET /through-tunnel?mode=loopback HTTP/1.1\r\n"));
    var host_buffer: [64]u8 = undefined;
    const host_header = try std.fmt.bufPrint(&host_buffer, "\r\nhost: 127.0.0.1:{d}\r\n", .{origin.port()});
    try std.testing.expect(std.ascii.findIgnoreCase(origin.request_head(), host_header) != null);
    try std.testing.expect(std.ascii.findIgnoreCase(origin.request_head(), "proxy-authorization:") == null);
}

test "http proxy CONNECT brackets IPv6 authority and Host exactly" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeConnect(&writer, "2001:db8::1", 8443, null);
    try std.testing.expectEqualStrings(
        "CONNECT [2001:db8::1]:8443 HTTP/1.1\r\nHost: [2001:db8::1]:8443\r\n\r\n",
        writer.buffered(),
    );
}

test "http client reaches a loopback listener despite a dual-stack black hole" {
    try test_tier.requireSlow();
    const Fixture = struct {
        fn lookup(userdata: ?*anyopaque, _: std.Io.net.HostName, results: *std.Io.Queue(std.Io.net.HostName.LookupResult), options: std.Io.net.HostName.LookupOptions) std.Io.net.HostName.LookupError!void {
            const io = backendIo(userdata);
            defer results.close(io);
            const black_hole = std.Io.net.IpAddress.parse("2001:db8::1", options.port) catch unreachable;
            results.putAll(io, &.{ .{ .address = black_hole }, .{ .address = .{ .ip4 = .loopback(options.port) } } }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Closed => unreachable,
            };
        }

        fn dial(userdata: ?*anyopaque, address: *const std.Io.net.IpAddress, options: std.Io.net.IpAddress.ConnectOptions) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
            const io = backendIo(userdata);
            // A routed documentation address could fail fast on some hosts. Model a
            // black hole that never answers until the caller cancels its connect.
            if (address.* == .ip6) {
                var never: std.Io.Event = .unset;
                try never.wait(io);
                unreachable;
            }
            return io.vtable.netConnectIp(io.userdata, address, options);
        }

        fn backendIo(userdata: ?*anyopaque) std.Io {
            const backend: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
            return backend.io();
        }

        fn get(client: *Client, url: []const u8, finished: *std.Io.Event) !std.http.Status {
            defer finished.set(client.io);
            var request = try client.request(.GET, try std.Uri.parse(url), .{ .keep_alive = false });
            defer request.deinit();
            try request.sendBodiless();
            return (try request.receiveHead(&.{})).head.status;
        }
    };
    var listener: TunnelTestServer = undefined;
    try listener.start("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n", null);
    defer listener.deinit();

    // Inline async is legal even when explicitly concurrent work can run.
    var backend = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing });
    defer backend.deinit();
    var io = backend.io();
    var vtable = io.vtable.*;
    vtable.netLookup = Fixture.lookup;
    vtable.netConnectIp = Fixture.dial;
    io.vtable = &vtable;
    var client: Client = .{ .allocator = std.testing.allocator, .io = io, .proxy_environment = .{} };
    defer client.deinit();

    var url_buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://dual-stack.test:{d}/", .{listener.port()});
    var finished: std.Io.Event = .unset;
    var attempt = try io.concurrent(Fixture.get, .{ &client, url, &finished });
    defer _ = attempt.cancel(io) catch {};
    try finished.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(1_500), .clock = .awake } });
    try std.testing.expectEqual(std.http.Status.no_content, try attempt.await(io));
    try listener.finish();
}
