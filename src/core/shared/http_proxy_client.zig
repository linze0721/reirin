// reirin: Vendored Zig 0.16.0 lib/std/http/Client.zig; private TLS construction requires a local CONNECT hook.
//! HTTP(S) Client implementation.
//!
//! Connections are opened in a thread-safe manner, but individual Requests are not.
//!
//! TLS support may be disabled via `std.options.http_disable_tls`.
//!
//! TODO all the lockUncancelable in this file should be changed to regular lock and
//! `error.Canceled` added to more error sets.
const Client = @This();

const builtin = @import("builtin");

// reirin: project imports.
const std = @import("std");
const test_tier = @import("test_tier");
const proxy_support = @import("http_proxy.zig");
const TlsClient = @import("tls_client.zig");
// reirin: end project imports.
const Io = std.Io;
const testing = std.testing;
const http = std.http;
const mem = std.mem;
const Uri = std.Uri;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;
const HostName = std.Io.net.HostName;
const tcp_connect = @import("tcp_connect.zig");

pub const disable_tls = std.options.http_disable_tls;

/// Used for all client allocations. Must be thread-safe.
allocator: Allocator,
/// Used for opening TCP connections.
io: Io,
// reirin: Standalone pooled transports capture proxy selection before dispatch.
// Borrowed strings must outlive this client; null selects the executing scope.
proxy_environment: ?proxy_support.Environment = null,

ca_bundle_lock: if (disable_tls) void else Io.RwLock = if (disable_tls) {} else .init,
ca_bundle: if (disable_tls) void else std.crypto.Certificate.Bundle = if (disable_tls) {} else .empty,
/// When true, TLS certificate verification reads the process-wide cached system
/// CA bundle instead of rescanning `/etc/ssl/certs` on every client instance.
use_shared_ca_bundle: bool = false,
/// Used both for the reader and writer buffers.
tls_buffer_size: if (disable_tls) u0 else usize = if (disable_tls) 0 else TlsClient.min_buffer_len,
/// If non-null, ssl secrets are logged to a stream. Creating such a stream
/// allows other processes with access to that stream to decrypt all
/// traffic over connections created with this `Client`.
ssl_key_log: ?*TlsClient.SslKeyLog = null,

/// The time used to decide whether certificates are expired.
///
/// When this is `null`, the next time this client performs an HTTPS request,
/// it will use (and lazily refresh) the shared system root certificate bundle.
now: ?Io.Timestamp = null,
/// The pool of connections that can be reused (and currently in use).
connection_pool: ConnectionPool = .{},
/// Each `Connection` allocates this amount for the reader buffer.
///
/// If the entire HTTP header cannot fit in this amount of bytes,
/// `error.HttpHeadersOversize` will be returned from `Request.wait`.
read_buffer_size: usize = 8192,
/// Each `Connection` allocates this amount for the writer buffer.
write_buffer_size: usize = 1024,

const shared_ca_ttl_ns: i96 = 5 * 60 * std.time.ns_per_s;
const shared_ca_allocator: Allocator = if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
const SharedCaBundle = struct {
    lock: Io.RwLock = .init,
    bundle: std.crypto.Certificate.Bundle = .empty,
    loaded_at: ?Io.Timestamp = null,
};
var shared_ca: if (disable_tls) void else SharedCaBundle = if (disable_tls) {} else .{};

/// A Least-Recently-Used cache of open connections to be reused.
pub const ConnectionPool = struct {
    mutex: Io.Mutex = .init,
    /// Open connections that are currently in use.
    used: std.DoublyLinkedList = .{},
    /// Open connections that are not currently in use.
    free: std.DoublyLinkedList = .{},
    free_len: usize = 0,
    free_size: usize = 32,
    /// Idle connections older than this bound are evicted before reuse.
    /// Null disables TTL-based eviction.
    idle_ttl_ns: ?i96 = 60 * std.time.ns_per_s,

    /// The criteria for a connection to be considered a match.
    pub const Criteria = struct {
        host: HostName,
        port: u16,
        protocol: Protocol,
        proxy: []const u8 = "",
    };

    fn isExpired(pool: *const ConnectionPool, connection: *const Connection, now: Io.Clock.Timestamp) bool {
        const ttl_ns = pool.idle_ttl_ns orelse return false;
        const since = connection.idle_since orelse return false;
        return (now.raw.toNanoseconds() - since.raw.toNanoseconds()) >= ttl_ns;
    }

    fn evictExpiredUnsafe(pool: *ConnectionPool, io: Io, now: Io.Clock.Timestamp) void {
        if (pool.idle_ttl_ns == null) return;
        // `free` is LRU-ordered: oldest idle connections sit at `first`.
        while (pool.free.first) |node| {
            const connection: *Connection = @alignCast(@fieldParentPtr("pool_node", node));
            if (!pool.isExpired(connection, now)) break;
            pool.free.remove(node);
            pool.free_len -= 1;
            connection.destroy(io);
        }
    }

    /// Finds and acquires a connection from the connection pool matching the criteria.
    /// If no connection is found, null is returned.
    ///
    /// Threadsafe.
    pub fn findConnection(pool: *ConnectionPool, io: Io, criteria: Criteria) ?*Connection {
        pool.mutex.lockUncancelable(io);
        defer pool.mutex.unlock(io);

        if (pool.idle_ttl_ns != null) {
            pool.evictExpiredUnsafe(io, Io.Clock.Timestamp.now(io, .awake));
        }

        var next = pool.free.last;
        while (next) |node| : (next = node.prev) {
            const connection: *Connection = @alignCast(@fieldParentPtr("pool_node", node));
            if (connection.protocol != criteria.protocol) continue;
            if (connection.port != criteria.port) continue;
            if (!mem.eql(u8, connection.proxy(), criteria.proxy)) continue;

            // Domain names are case-insensitive (RFC 5890, Section 2.3.2.4)
            if (!connection.host().eql(criteria.host)) continue;

            pool.acquireUnsafe(connection);
            connection.reused = true;
            connection.idle_since = null;
            return connection;
        }

        return null;
    }

    /// Acquires an existing connection from the connection pool. This function is not threadsafe.
    fn acquireUnsafe(pool: *ConnectionPool, connection: *Connection) void {
        pool.free.remove(&connection.pool_node);
        pool.free_len -= 1;

        pool.used.append(&connection.pool_node);
    }

    /// Tries to release a connection back to the connection pool.
    /// If the connection is marked as closing, it will be closed instead.
    ///
    /// Threadsafe.
    pub fn release(pool: *ConnectionPool, connection: *Connection, io: Io) void {
        pool.mutex.lockUncancelable(io);
        defer pool.mutex.unlock(io);

        pool.used.remove(&connection.pool_node);

        if (connection.closing or pool.free_size == 0) return connection.destroy(io);

        const now = if (pool.idle_ttl_ns != null) Io.Clock.Timestamp.now(io, .awake) else null;
        if (now) |ts| pool.evictExpiredUnsafe(io, ts);

        if (pool.free_len >= pool.free_size) {
            const popped: *Connection = @alignCast(@fieldParentPtr("pool_node", pool.free.popFirst().?));
            pool.free_len -= 1;

            popped.destroy(io);
        }

        connection.idle_since = now;
        pool.free.append(&connection.pool_node);

        pool.free_len += 1;
    }

    /// Closes all currently idle connections while keeping the pool usable.
    ///
    /// Threadsafe.
    pub fn drainIdle(pool: *ConnectionPool, io: Io) void {
        pool.mutex.lockUncancelable(io);
        defer pool.mutex.unlock(io);

        while (pool.free.popFirst()) |node| {
            const connection: *Connection = @alignCast(@fieldParentPtr("pool_node", node));
            pool.free_len -= 1;
            connection.destroy(io);
        }
    }

    /// Returns the number of currently idle connections in the pool.
    ///
    /// Threadsafe.
    pub fn idleCount(pool: *ConnectionPool, io: Io) usize {
        pool.mutex.lockUncancelable(io);
        defer pool.mutex.unlock(io);
        return pool.free_len;
    }

    /// Adds a newly created node to the pool of used connections. This function is threadsafe.
    pub fn addUsed(pool: *ConnectionPool, io: Io, connection: *Connection) void {
        pool.mutex.lockUncancelable(io);
        defer pool.mutex.unlock(io);

        pool.used.append(&connection.pool_node);
    }

    /// Frees the connection pool and closes all connections within.
    ///
    /// All future operations on the connection pool will deadlock.
    ///
    /// Threadsafe.
    pub fn deinit(pool: *ConnectionPool, io: Io) void {
        pool.mutex.lockUncancelable(io);

        var next = pool.free.first;
        while (next) |node| {
            const connection: *Connection = @alignCast(@fieldParentPtr("pool_node", node));
            next = node.next;
            connection.destroy(io);
        }

        next = pool.used.first;
        while (next) |node| {
            const connection: *Connection = @alignCast(@fieldParentPtr("pool_node", node));
            next = node.next;
            connection.destroy(io);
        }

        pool.* = undefined;
    }
};

pub const Protocol = enum {
    plain,
    tls,

    fn port(protocol: Protocol) u16 {
        return switch (protocol) {
            .plain => 80,
            .tls => 443,
        };
    }

    pub fn fromScheme(scheme: []const u8) ?Protocol {
        const protocol_map = std.StaticStringMap(Protocol).initComptime(.{
            .{ "http", .plain },
            .{ "ws", .plain },
            .{ "https", .tls },
            .{ "wss", .tls },
        });
        return protocol_map.get(scheme);
    }

    pub fn fromUri(uri: Uri) ?Protocol {
        return fromScheme(uri.scheme);
    }
};

pub const Connection = struct {
    client: *Client,
    stream_writer: Io.net.Stream.Writer,
    stream_reader: Io.net.Stream.Reader,
    /// Entry in `ConnectionPool.used` or `ConnectionPool.free`.
    pool_node: std.DoublyLinkedList.Node,
    port: u16,
    host_len: u8,
    proxy_len: u32 = 0,
    closing: bool,
    reused: bool = false,
    idle_since: ?Io.Clock.Timestamp = null,
    protocol: Protocol,

    const Plain = struct {
        connection: Connection,

        fn create(
            client: *Client,
            remote_host: HostName,
            port: u16,
            proxy_route: []const u8,
            stream: Io.net.Stream,
        ) error{OutOfMemory}!*Plain {
            const io = client.io;
            const gpa = client.allocator;
            const alloc_len = allocLen(client, remote_host.bytes.len, proxy_route.len);
            const base = try gpa.alignedAlloc(u8, .of(Plain), alloc_len);
            errdefer gpa.free(base);
            const host_buffer = base[@sizeOf(Plain)..][0..remote_host.bytes.len];
            const proxy_buffer = host_buffer.ptr[host_buffer.len..][0..proxy_route.len];
            const socket_read_buffer = proxy_buffer.ptr[proxy_buffer.len..][0..client.read_buffer_size];
            const socket_write_buffer = socket_read_buffer.ptr[socket_read_buffer.len..][0..client.write_buffer_size];
            assert(base.ptr + alloc_len == socket_write_buffer.ptr + socket_write_buffer.len);
            @memcpy(host_buffer, remote_host.bytes);
            @memcpy(proxy_buffer, proxy_route);
            const plain: *Plain = @ptrCast(base);
            plain.* = .{
                .connection = .{
                    .client = client,
                    .stream_writer = stream.writer(io, socket_write_buffer),
                    .stream_reader = stream.reader(io, socket_read_buffer),
                    .pool_node = .{},
                    .port = port,
                    .host_len = @intCast(remote_host.bytes.len),
                    .proxy_len = @intCast(proxy_route.len),
                    .closing = false,
                    .protocol = .plain,
                },
            };
            return plain;
        }

        fn destroy(plain: *Plain) void {
            const c = &plain.connection;
            const gpa = c.client.allocator;
            const base: [*]align(@alignOf(Plain)) u8 = @ptrCast(plain);
            gpa.free(base[0..allocLen(c.client, c.host_len, c.proxy_len)]);
        }

        fn allocLen(client: *Client, host_len: usize, proxy_len: usize) usize {
            return @sizeOf(Plain) + host_len + proxy_len + client.read_buffer_size + client.write_buffer_size;
        }

        fn host(plain: *Plain) HostName {
            const base: [*]u8 = @ptrCast(plain);
            return .{ .bytes = base[@sizeOf(Plain)..][0..plain.connection.host_len] };
        }

        fn proxy(plain: *Plain) []const u8 {
            const base: [*]u8 = @ptrCast(plain);
            return base[@sizeOf(Plain) + @as(usize, plain.connection.host_len) ..][0..plain.connection.proxy_len];
        }
    };

    const Tls = struct {
        client: TlsClient,
        connection: Connection,

        /// Asserts that `client.now` is non-null.
        fn create(
            client: *Client,
            remote_host: HostName,
            port: u16,
            proxy_route: []const u8,
            stream: Io.net.Stream,
        ) !*Tls {
            const io = client.io;
            const gpa = client.allocator;
            const alloc_len = allocLen(client, remote_host.bytes.len, proxy_route.len);
            const base = try gpa.alignedAlloc(u8, .of(Tls), alloc_len);
            errdefer gpa.free(base);
            const host_buffer = base[@sizeOf(Tls)..][0..remote_host.bytes.len];
            const proxy_buffer = host_buffer.ptr[host_buffer.len..][0..proxy_route.len];
            // The TLS client wants enough buffer for the max encrypted frame
            // size, and the HTTP body reader wants enough buffer for the
            // entire HTTP header. This means we need a combined upper bound.
            const tls_read_buffer_len = client.tls_buffer_size + client.read_buffer_size;
            const tls_read_buffer = proxy_buffer.ptr[proxy_buffer.len..][0..tls_read_buffer_len];
            const tls_write_buffer = tls_read_buffer.ptr[tls_read_buffer.len..][0..client.tls_buffer_size];
            const socket_write_buffer = tls_write_buffer.ptr[tls_write_buffer.len..][0..client.write_buffer_size];
            const socket_read_buffer = socket_write_buffer.ptr[socket_write_buffer.len..][0..client.tls_buffer_size];
            assert(base.ptr + alloc_len == socket_read_buffer.ptr + socket_read_buffer.len);
            @memcpy(host_buffer, remote_host.bytes);
            @memcpy(proxy_buffer, proxy_route);
            const tls: *Tls = @ptrCast(base);
            var random_buffer: [TlsClient.Options.entropy_len]u8 = undefined;
            io.random(&random_buffer);
            var handshake_alert: std.crypto.tls.Alert = undefined;
            tls.* = .{
                .connection = .{
                    .client = client,
                    .stream_writer = stream.writer(io, tls_write_buffer),
                    .stream_reader = stream.reader(io, socket_read_buffer),
                    .pool_node = .{},
                    .port = port,
                    .host_len = @intCast(remote_host.bytes.len),
                    .proxy_len = @intCast(proxy_route.len),
                    .closing = false,
                    .protocol = .tls,
                },
                // TODO data race here on ca_bundle if the user sets `now` to null
                .client = TlsClient.init(
                    &tls.connection.stream_reader.interface,
                    &tls.connection.stream_writer.interface,
                    .{
                        .host = .{ .explicit = remote_host.bytes },
                        .ca = .{ .bundle = if (client.use_shared_ca_bundle) .{
                            .gpa = shared_ca_allocator,
                            .io = client.io,
                            .lock = &shared_ca.lock,
                            .bundle = &shared_ca.bundle,
                        } else .{
                            .gpa = client.allocator,
                            .io = client.io,
                            .lock = &client.ca_bundle_lock,
                            .bundle = &client.ca_bundle,
                        } },
                        .ssl_key_log = client.ssl_key_log,
                        .read_buffer = tls_read_buffer,
                        .write_buffer = socket_write_buffer,
                        .entropy = &random_buffer,
                        .realtime_now = client.now.?,
                        // This is appropriate for HTTPS because the HTTP headers contain
                        // the content length which is used to detect truncation attacks.
                        .allow_truncation_attacks = true,
                        .alert = &handshake_alert,
                    },
                ) catch |err| switch (err) {
                    error.WriteFailed => return tls.connection.stream_writer.err.?,
                    error.ReadFailed => return tls.connection.stream_reader.err.?,
                    error.TlsAlert => switch (handshake_alert.description) {
                        .close_notify, .user_canceled => return error.TlsConnectionTruncated,
                        else => |desc| {
                            desc.toError() catch |alert_err| return alert_err;
                            return error.TlsAlert;
                        },
                    },
                    else => |e| return e,
                },
            };
            return tls;
        }

        fn destroy(tls: *Tls) void {
            const c = &tls.connection;
            const gpa = c.client.allocator;
            const base: [*]align(@alignOf(Tls)) u8 = @ptrCast(tls);
            gpa.free(base[0..allocLen(c.client, c.host_len, c.proxy_len)]);
        }

        fn allocLen(client: *Client, host_len: usize, proxy_len: usize) usize {
            const tls_read_buffer_len = client.tls_buffer_size + client.read_buffer_size;
            return @sizeOf(Tls) + host_len + proxy_len + tls_read_buffer_len + client.tls_buffer_size +
                client.write_buffer_size + client.tls_buffer_size;
        }

        fn host(tls: *Tls) HostName {
            const base: [*]u8 = @ptrCast(tls);
            return .{ .bytes = base[@sizeOf(Tls)..][0..tls.connection.host_len] };
        }

        fn proxy(tls: *Tls) []const u8 {
            const base: [*]u8 = @ptrCast(tls);
            return base[@sizeOf(Tls) + @as(usize, tls.connection.host_len) ..][0..tls.connection.proxy_len];
        }
    };

    pub const ReadError = TlsClient.ReadError || Io.net.Stream.Reader.Error;

    pub fn getReadError(c: *const Connection) ?ReadError {
        return switch (c.protocol) {
            .tls => {
                if (disable_tls) unreachable;
                const tls: *const Tls = @alignCast(@fieldParentPtr("connection", c));
                return tls.client.read_err orelse c.stream_reader.err.?;
            },
            .plain => {
                return c.stream_reader.err.?;
            },
        };
    }

    pub fn host(c: *Connection) HostName {
        return switch (c.protocol) {
            .tls => {
                if (disable_tls) unreachable;
                const tls: *Tls = @alignCast(@fieldParentPtr("connection", c));
                return tls.host();
            },
            .plain => {
                const plain: *Plain = @alignCast(@fieldParentPtr("connection", c));
                return plain.host();
            },
        };
    }

    pub fn proxy(c: *Connection) []const u8 {
        return switch (c.protocol) {
            .tls => {
                if (disable_tls) unreachable;
                const tls: *Tls = @alignCast(@fieldParentPtr("connection", c));
                return tls.proxy();
            },
            .plain => {
                const plain: *Plain = @alignCast(@fieldParentPtr("connection", c));
                return plain.proxy();
            },
        };
    }

    /// If this is called without calling `flush` or `end`, data will be
    /// dropped unsent.
    pub fn destroy(c: *Connection, io: Io) void {
        c.stream_reader.stream.close(io);
        switch (c.protocol) {
            .tls => {
                if (disable_tls) unreachable;
                const tls: *Tls = @alignCast(@fieldParentPtr("connection", c));
                tls.destroy();
            },
            .plain => {
                const plain: *Plain = @alignCast(@fieldParentPtr("connection", c));
                plain.destroy();
            },
        }
    }

    /// HTTP protocol from client to server.
    /// This either goes directly to `stream_writer`, or to a TLS client.
    pub fn writer(c: *Connection) *Writer {
        return switch (c.protocol) {
            .tls => {
                if (disable_tls) unreachable;
                const tls: *Tls = @alignCast(@fieldParentPtr("connection", c));
                return &tls.client.writer;
            },
            .plain => &c.stream_writer.interface,
        };
    }

    /// HTTP protocol from server to client.
    /// This either comes directly from `stream_reader`, or from a TLS client.
    pub fn reader(c: *Connection) *Reader {
        return switch (c.protocol) {
            .tls => {
                if (disable_tls) unreachable;
                const tls: *Tls = @alignCast(@fieldParentPtr("connection", c));
                return &tls.client.reader;
            },
            .plain => &c.stream_reader.interface,
        };
    }

    pub fn flush(c: *Connection) Writer.Error!void {
        if (c.protocol == .tls) {
            if (disable_tls) unreachable;
            const tls: *Tls = @alignCast(@fieldParentPtr("connection", c));
            try tls.client.writer.flush();
        }
        try c.stream_writer.interface.flush();
    }

    /// If the connection is a TLS connection, sends the close_notify alert.
    ///
    /// Flushes all buffers.
    pub fn end(c: *Connection) Writer.Error!void {
        if (c.protocol == .tls) {
            if (disable_tls) unreachable;
            const tls: *Tls = @alignCast(@fieldParentPtr("connection", c));
            try tls.client.end();
        }
        try c.stream_writer.interface.flush();
    }
};

pub const Response = struct {
    request: *Request,
    /// Pointers in this struct are invalidated when the response body stream
    /// is initialized.
    head: Head,

    pub const Head = struct {
        bytes: []const u8,
        version: http.Version,
        status: http.Status,
        reason: []const u8,
        location: ?[]const u8 = null,
        content_type: ?[]const u8 = null,
        content_disposition: ?[]const u8 = null,

        keep_alive: bool,

        /// If present, the number of bytes in the response body.
        content_length: ?u64 = null,

        transfer_encoding: http.TransferEncoding = .none,
        content_encoding: http.ContentEncoding = .identity,

        pub const ParseError = error{
            HttpConnectionHeaderUnsupported,
            HttpContentEncodingUnsupported,
            HttpHeaderContinuationsUnsupported,
            HttpHeadersInvalid,
            HttpTransferEncodingUnsupported,
            InvalidContentLength,
        };

        pub fn parse(bytes: []const u8) ParseError!Head {
            var res: Head = .{
                .bytes = bytes,
                .status = undefined,
                .reason = undefined,
                .version = undefined,
                .keep_alive = false,
            };
            var it = mem.splitSequence(u8, bytes, "\r\n");

            const first_line = it.first();
            if (first_line.len < 12) return error.HttpHeadersInvalid;

            const version: http.Version = switch (int64(first_line[0..8])) {
                int64("HTTP/1.0") => .@"HTTP/1.0",
                int64("HTTP/1.1") => .@"HTTP/1.1",
                else => return error.HttpHeadersInvalid,
            };
            if (first_line[8] != ' ') return error.HttpHeadersInvalid;
            const status: http.Status = @enumFromInt(parseInt3(first_line[9..12]));
            const reason = mem.trimStart(u8, first_line[12..], " ");

            res.version = version;
            res.status = status;
            res.reason = reason;
            res.keep_alive = switch (version) {
                .@"HTTP/1.0" => false,
                .@"HTTP/1.1" => true,
            };

            while (it.next()) |line| {
                if (line.len == 0) return res;
                switch (line[0]) {
                    ' ', '\t' => return error.HttpHeaderContinuationsUnsupported,
                    else => {},
                }

                var line_it = mem.splitScalar(u8, line, ':');
                const header_name = line_it.next().?;
                const header_value = mem.trim(u8, line_it.rest(), " \t");
                if (header_name.len == 0) return error.HttpHeadersInvalid;

                if (std.ascii.eqlIgnoreCase(header_name, "connection")) {
                    res.keep_alive = !std.ascii.eqlIgnoreCase(header_value, "close");
                } else if (std.ascii.eqlIgnoreCase(header_name, "content-type")) {
                    res.content_type = header_value;
                } else if (std.ascii.eqlIgnoreCase(header_name, "location")) {
                    res.location = header_value;
                } else if (std.ascii.eqlIgnoreCase(header_name, "content-disposition")) {
                    res.content_disposition = header_value;
                } else if (std.ascii.eqlIgnoreCase(header_name, "transfer-encoding")) {
                    // Transfer-Encoding: second, first
                    // Transfer-Encoding: deflate, chunked
                    var iter = mem.splitBackwardsScalar(u8, header_value, ',');

                    const first = iter.first();
                    const trimmed_first = mem.trim(u8, first, " ");

                    var next: ?[]const u8 = first;
                    if (std.meta.stringToEnum(http.TransferEncoding, trimmed_first)) |transfer| {
                        if (res.transfer_encoding != .none) return error.HttpHeadersInvalid; // we already have a transfer encoding
                        res.transfer_encoding = transfer;

                        next = iter.next();
                    }

                    if (next) |second| {
                        const trimmed_second = mem.trim(u8, second, " ");

                        if (http.ContentEncoding.fromString(trimmed_second)) |transfer| {
                            if (res.content_encoding != .identity) return error.HttpHeadersInvalid; // double compression is not supported
                            res.content_encoding = transfer;
                        } else {
                            return error.HttpTransferEncodingUnsupported;
                        }
                    }

                    if (iter.next()) |_| return error.HttpTransferEncodingUnsupported;
                } else if (std.ascii.eqlIgnoreCase(header_name, "content-length")) {
                    const content_length = std.fmt.parseInt(u64, header_value, 10) catch return error.InvalidContentLength;

                    if (res.content_length != null and res.content_length != content_length) return error.HttpHeadersInvalid;

                    res.content_length = content_length;
                } else if (std.ascii.eqlIgnoreCase(header_name, "content-encoding")) {
                    if (res.content_encoding != .identity) return error.HttpHeadersInvalid;

                    const trimmed = mem.trim(u8, header_value, " ");

                    if (http.ContentEncoding.fromString(trimmed)) |ce| {
                        res.content_encoding = ce;
                    } else {
                        return error.HttpContentEncodingUnsupported;
                    }
                }
            }
            return error.HttpHeadersInvalid; // missing empty line
        }

        test parse {
            const response_bytes = "HTTP/1.1 200 OK\r\n" ++
                "LOcation:url\r\n" ++
                "content-tYpe: text/plain\r\n" ++
                "content-disposition:attachment; filename=example.txt \r\n" ++
                "content-Length:10\r\n" ++
                "TRansfer-encoding:\tdeflate, chunked \r\n" ++
                "connectioN:\t keep-alive \r\n\r\n";

            const head = try Head.parse(response_bytes);

            try testing.expectEqual(.@"HTTP/1.1", head.version);
            try testing.expectEqualStrings("OK", head.reason);
            try testing.expectEqual(.ok, head.status);

            try testing.expectEqualStrings("url", head.location.?);
            try testing.expectEqualStrings("text/plain", head.content_type.?);
            try testing.expectEqualStrings("attachment; filename=example.txt", head.content_disposition.?);

            try testing.expectEqual(true, head.keep_alive);
            try testing.expectEqual(10, head.content_length.?);
            try testing.expectEqual(.chunked, head.transfer_encoding);
            try testing.expectEqual(.deflate, head.content_encoding);
        }

        pub fn iterateHeaders(h: Head) http.HeaderIterator {
            return .init(h.bytes);
        }

        inline fn int64(array: *const [8]u8) u64 {
            return @bitCast(array.*);
        }

        fn parseInt3(text: *const [3]u8) u10 {
            const nnn: @Vector(3, u8) = text.*;
            const zero: @Vector(3, u8) = .{ '0', '0', '0' };
            const mmm: @Vector(3, u10) = .{ 100, 10, 1 };
            return @reduce(.Add, (nnn -% zero) *% mmm);
        }
    };

    /// If compressed body has been negotiated this will return compressed bytes.
    ///
    /// If the returned `Reader` returns `error.ReadFailed` the error is
    /// available via `bodyErr`.
    ///
    /// Asserts that this function is only called once.
    ///
    /// See also:
    /// * `readerDecompressing`
    pub fn reader(response: *Response, transfer_buffer: []u8) *Reader {
        const req = response.request;
        if (!req.method.responseHasBody()) return .ending;
        const head = &response.head;
        return req.reader.bodyReader(transfer_buffer, head.transfer_encoding, head.content_length);
    }

    /// If compressed body has been negotiated this will return decompressed bytes.
    ///
    /// If the returned `Reader` returns `error.ReadFailed` the error is
    /// available via `bodyErr`.
    ///
    /// Asserts that this function is only called once.
    ///
    /// See also:
    /// * `reader`
    pub fn readerDecompressing(
        response: *Response,
        transfer_buffer: []u8,
        decompress: *http.Decompress,
        decompress_buffer: []u8,
    ) *Reader {
        const head = &response.head;
        return response.request.reader.bodyReaderDecompressing(
            transfer_buffer,
            head.transfer_encoding,
            head.content_length,
            head.content_encoding,
            decompress,
            decompress_buffer,
        );
    }

    /// After receiving `error.ReadFailed` from the `Reader` returned by
    /// `reader` or `readerDecompressing`, this function accesses the
    /// more specific error code.
    pub fn bodyErr(response: *const Response) ?http.Reader.BodyError {
        return response.request.reader.body_err;
    }
};

pub const Request = struct {
    /// This field is provided so that clients can observe redirected URIs.
    ///
    /// Its backing memory is externally provided by API users when creating a
    /// request, and then again provided externally via `redirect_buffer` to
    /// `receiveHead`.
    uri: Uri,
    client: *Client,
    /// This is null when the connection is released.
    connection: ?*Connection,
    reader: http.Reader,
    keep_alive: bool,

    method: http.Method,
    version: http.Version = .@"HTTP/1.1",
    transfer_encoding: TransferEncoding,
    redirect_behavior: RedirectBehavior,
    accept_encoding: @TypeOf(default_accept_encoding) = default_accept_encoding,

    /// Whether the request should handle a 100-continue response before sending the request body.
    handle_continue: bool,

    /// Standard headers that have default, but overridable, behavior.
    headers: Headers,

    /// Populated in `receiveHead`; used in `deinit` to determine whether to
    /// discard the body to reuse the connection.
    response_content_length: ?u64 = null,
    /// Populated in `receiveHead`; used in `deinit` to determine whether to
    /// discard the body to reuse the connection.
    response_transfer_encoding: http.TransferEncoding = .none,

    /// These headers are kept including when following a redirect to a
    /// different domain.
    /// Externally-owned; must outlive the Request.
    extra_headers: []const http.Header,

    /// These headers are stripped when following a redirect to a different
    /// domain.
    /// Externally-owned; must outlive the Request.
    privileged_headers: []const http.Header,

    pub const default_accept_encoding: [@typeInfo(http.ContentEncoding).@"enum".fields.len]bool = b: {
        var result: [@typeInfo(http.ContentEncoding).@"enum".fields.len]bool = @splat(false);
        result[@intFromEnum(http.ContentEncoding.gzip)] = true;
        result[@intFromEnum(http.ContentEncoding.deflate)] = true;
        result[@intFromEnum(http.ContentEncoding.identity)] = true;
        break :b result;
    };

    pub const TransferEncoding = union(enum) {
        content_length: u64,
        chunked: void,
        none: void,
    };

    pub const Headers = struct {
        host: Value = .default,
        authorization: Value = .default,
        user_agent: Value = .default,
        connection: Value = .default,
        accept_encoding: Value = .default,
        content_type: Value = .default,

        pub const Value = union(enum) {
            default,
            omit,
            override: []const u8,
        };
    };

    /// Any value other than `not_allowed` or `unhandled` means that integer represents
    /// how many remaining redirects are allowed.
    pub const RedirectBehavior = enum(u16) {
        /// The next redirect will cause an error.
        not_allowed = 0,
        /// Redirects are passed to the client to analyze the redirect response
        /// directly.
        unhandled = std.math.maxInt(u16),
        _,

        pub fn init(n: u16) RedirectBehavior {
            assert(n != std.math.maxInt(u16));
            return @enumFromInt(n);
        }

        pub fn subtractOne(rb: *RedirectBehavior) void {
            switch (rb.*) {
                .not_allowed => unreachable,
                .unhandled => unreachable,
                _ => rb.* = @enumFromInt(@intFromEnum(rb.*) - 1),
            }
        }

        pub fn remaining(rb: RedirectBehavior) u16 {
            assert(rb != .unhandled);
            return @intFromEnum(rb);
        }
    };

    /// Returns the request's `Connection` back to the pool of the `Client`.
    pub fn deinit(r: *Request) void {
        const io = r.client.io;
        if (r.connection) |connection| {
            connection.closing = connection.closing or switch (r.reader.state) {
                .ready => false,
                .received_head => c: {
                    if (r.method.requestHasBody()) break :c true;
                    if (!r.method.responseHasBody()) break :c false;
                    const reader = r.reader.bodyReader(&.{}, r.response_transfer_encoding, r.response_content_length);
                    _ = reader.discardRemaining() catch |err| switch (err) {
                        error.ReadFailed => break :c true,
                    };
                    break :c r.reader.state != .ready;
                },
                else => true,
            };
            r.client.connection_pool.release(connection, io);
        }
        r.* = undefined;
    }

    /// Sends and flushes a complete request as only HTTP head, no body.
    pub fn sendBodiless(r: *Request) Writer.Error!void {
        try sendBodilessUnflushed(r);
        try r.connection.?.flush();
    }

    /// Sends but does not flush a complete request as only HTTP head, no body.
    fn sendBodilessUnflushed(r: *Request) Writer.Error!void {
        assert(r.transfer_encoding == .none);
        assert(!r.method.requestHasBody());
        try sendHead(r);
    }

    /// Transfers the HTTP head and body over the connection and flushes.
    pub fn sendBodyComplete(r: *Request, body: []u8) Writer.Error!void {
        r.transfer_encoding = .{ .content_length = body.len };
        var bw = try sendBodyUnflushed(r, body);
        bw.writer.end = body.len;
        try bw.end();
        try r.connection.?.flush();
    }

    /// Transfers the HTTP head over the connection, which is not flushed until
    /// `BodyWriter.flush` or `BodyWriter.end` is called.
    pub fn sendBodyUnflushed(r: *Request, buffer: []u8) Writer.Error!http.BodyWriter {
        assert(r.method.requestHasBody());
        try sendHead(r);
        const http_protocol_output = r.connection.?.writer();
        return switch (r.transfer_encoding) {
            .chunked => .{
                .http_protocol_output = http_protocol_output,
                .state = .init_chunked,
                .writer = .{
                    .buffer = buffer,
                    .vtable = &.{
                        .drain = http.BodyWriter.chunkedDrain,
                        .sendFile = http.BodyWriter.chunkedSendFile,
                    },
                },
            },
            .content_length => |len| .{
                .http_protocol_output = http_protocol_output,
                .state = .{ .content_length = len },
                .writer = .{
                    .buffer = buffer,
                    .vtable = &.{
                        .drain = http.BodyWriter.contentLengthDrain,
                        .sendFile = http.BodyWriter.contentLengthSendFile,
                    },
                },
            },
            .none => .{
                .http_protocol_output = http_protocol_output,
                .state = .none,
                .writer = .{
                    .buffer = buffer,
                    .vtable = &.{
                        .drain = http.BodyWriter.noneDrain,
                        .sendFile = http.BodyWriter.noneSendFile,
                    },
                },
            },
        };
    }

    /// Sends HTTP headers without flushing.
    fn sendHead(r: *Request) Writer.Error!void {
        const uri = r.uri;
        const connection = r.connection.?;
        const w = connection.writer();

        try w.writeAll(@tagName(r.method));
        try w.writeByte(' ');

        if (r.method == .CONNECT) {
            try uri.writeToStream(w, .{ .authority = true });
        } else {
            try uri.writeToStream(w, .{
                .path = true,
                .query = true,
            });
        }
        try w.writeByte(' ');
        try w.writeAll(@tagName(r.version));
        try w.writeAll("\r\n");

        if (try emitOverridableHeader("host: ", r.headers.host, w)) {
            try w.writeAll("host: ");
            try uri.writeToStream(w, .{ .authority = true });
            try w.writeAll("\r\n");
        }

        if (try emitOverridableHeader("authorization: ", r.headers.authorization, w)) {
            if (uri.user != null or uri.password != null) {
                try w.writeAll("authorization: ");
                try basic_authorization.write(uri, w);
                try w.writeAll("\r\n");
            }
        }

        if (try emitOverridableHeader("user-agent: ", r.headers.user_agent, w)) {
            try w.writeAll("user-agent: zig/");
            try w.writeAll(builtin.zig_version_string);
            try w.writeAll(" (std.http)\r\n");
        }

        if (try emitOverridableHeader("connection: ", r.headers.connection, w)) {
            if (r.keep_alive) {
                try w.writeAll("connection: keep-alive\r\n");
            } else {
                try w.writeAll("connection: close\r\n");
            }
        }

        if (try emitOverridableHeader("accept-encoding: ", r.headers.accept_encoding, w)) {
            try w.writeAll("accept-encoding: ");
            for (r.accept_encoding, 0..) |enabled, i| {
                if (!enabled) continue;
                const tag: http.ContentEncoding = @enumFromInt(i);
                if (tag == .identity) continue;
                const tag_name = @tagName(tag);
                try w.ensureUnusedCapacity(tag_name.len + 2);
                try w.writeAll(tag_name);
                try w.writeAll(", ");
            }
            w.undo(2);
            try w.writeAll("\r\n");
        }

        switch (r.transfer_encoding) {
            .chunked => try w.writeAll("transfer-encoding: chunked\r\n"),
            .content_length => |len| try w.print("content-length: {d}\r\n", .{len}),
            .none => {},
        }

        if (try emitOverridableHeader("content-type: ", r.headers.content_type, w)) {
            // The default is to omit content-type if not provided because
            // "application/octet-stream" is redundant.
        }

        for (r.extra_headers) |header| {
            try w.writeAll(header.name);
            try w.writeAll(": ");
            try w.writeAll(header.value);
            try w.writeAll("\r\n");
        }

        try w.writeAll("\r\n");
    }

    pub const ReceiveHeadError = http.Reader.HeadError || ConnectError || error{
        /// Server sent headers that did not conform to the HTTP protocol.
        ///
        /// To find out more detailed diagnostics, `http.Reader.head_buffer` can be
        /// passed directly to `Request.Head.parse`.
        HttpHeadersInvalid,
        TooManyHttpRedirects,
        /// This can be avoided by calling `receiveHead` before sending the
        /// request body.
        RedirectRequiresResend,
        HttpRedirectLocationMissing,
        HttpRedirectLocationOversize,
        HttpRedirectLocationInvalid,
        UriMissingHost,
        HttpContentEncodingUnsupported,
        HttpChunkInvalid,
        HttpChunkTruncated,
        HttpHeadersOversize,
        UnsupportedUriScheme,

        /// Sending the request failed. Error code can be found on the
        /// `Connection` object.
        WriteFailed,
    };

    /// If handling redirects and the request has no payload, then this
    /// function will automatically follow redirects.
    ///
    /// If a request payload is present, then this function will error with
    /// `error.RedirectRequiresResend`.
    ///
    /// This function takes an auxiliary buffer to store the arbitrarily large
    /// URI which may need to be merged with the previous URI, and that data
    /// needs to survive across different connections, which is where the input
    /// buffer lives.
    ///
    /// `redirect_buffer` must outlive accesses to `Request.uri`. If this
    /// buffer capacity would be exceeded, `error.HttpRedirectLocationOversize`
    /// is returned instead. This buffer may be empty if no redirects are to be
    /// handled. RFC 9110 recommends making this at least 8000 bytes.
    ///
    /// If this fails with `error.ReadFailed` then the `Connection.getReadError`
    /// method of `r.connection` can be used to get more detailed information.
    pub fn receiveHead(r: *Request, redirect_buffer: []u8) ReceiveHeadError!Response {
        var aux_buf = redirect_buffer;
        while (true) {
            // This while loop is for handling redirects, which means the request's
            // connection may be different than the previous iteration. However, it
            // is still guaranteed to be non-null with each iteration of this loop.
            const connection = r.connection.?;

            const head_buffer = r.reader.receiveHead() catch |err| {
                // Failure here means the connection can no longer be reused.
                connection.closing = true;
                return err;
            };
            const response: Response = .{
                .request = r,
                .head = Response.Head.parse(head_buffer) catch return error.HttpHeadersInvalid,
            };
            const head = &response.head;

            if (head.status == .@"continue") {
                if (r.handle_continue) continue;
                r.response_transfer_encoding = head.transfer_encoding;
                r.response_content_length = head.content_length;
                return response; // we're not handling the 100-continue
            }

            if (r.method == .CONNECT and head.status.class() == .success) {
                // This connection is no longer doing HTTP.
                connection.closing = false;
                r.response_transfer_encoding = head.transfer_encoding;
                r.response_content_length = head.content_length;
                return response;
            }

            connection.closing = !head.keep_alive or !r.keep_alive;

            // Any response to a HEAD request and any response with a 1xx
            // (Informational), 204 (No Content), or 304 (Not Modified) status
            // code is always terminated by the first empty line after the
            // header fields, regardless of the header fields present in the
            // message.
            if (r.method == .HEAD or head.status.class() == .informational or
                head.status == .no_content or head.status == .not_modified)
            {
                r.response_transfer_encoding = head.transfer_encoding;
                r.response_content_length = head.content_length;
                return response;
            }

            if (head.status.class() == .redirect and r.redirect_behavior != .unhandled) {
                if (r.redirect_behavior == .not_allowed) {
                    // Connection can still be reused by skipping the body.
                    const reader = r.reader.bodyReader(&.{}, head.transfer_encoding, head.content_length);
                    _ = reader.discardRemaining() catch |err| switch (err) {
                        error.ReadFailed => connection.closing = true,
                    };
                    return error.TooManyHttpRedirects;
                }
                try r.redirect(head, &aux_buf);
                try r.sendBodiless();
                continue;
            }

            if (!r.accept_encoding[@intFromEnum(head.content_encoding)])
                return error.HttpContentEncodingUnsupported;

            r.response_transfer_encoding = head.transfer_encoding;
            r.response_content_length = head.content_length;
            return response;
        }
    }

    /// This function takes an auxiliary buffer to store the arbitrarily large
    /// URI which may need to be merged with the previous URI, and that data
    /// needs to survive across different connections, which is where the input
    /// buffer lives.
    ///
    /// `aux_buf` must outlive accesses to `Request.uri`.
    fn redirect(r: *Request, head: *const Response.Head, aux_buf: *[]u8) !void {
        const io = r.client.io;
        const new_location = head.location orelse return error.HttpRedirectLocationMissing;
        if (new_location.len > aux_buf.*.len) return error.HttpRedirectLocationOversize;
        const location = aux_buf.*[0..new_location.len];
        @memcpy(location, new_location);
        {
            // Skip the body of the redirect response to leave the connection in
            // the correct state. This causes `new_location` to be invalidated.
            const reader = r.reader.bodyReader(&.{}, head.transfer_encoding, head.content_length);
            _ = reader.discardRemaining() catch |err| switch (err) {
                error.ReadFailed => return r.reader.body_err.?,
            };
        }
        const new_uri = r.uri.resolveInPlace(location.len, aux_buf) catch |err| switch (err) {
            error.UnexpectedCharacter => return error.HttpRedirectLocationInvalid,
            error.InvalidFormat => return error.HttpRedirectLocationInvalid,
            error.InvalidPort => return error.HttpRedirectLocationInvalid,
            error.InvalidHostName => return error.HttpRedirectLocationInvalid,
            error.NoSpaceLeft => return error.HttpRedirectLocationOversize,
        };

        const protocol = Protocol.fromUri(new_uri) orelse return error.UnsupportedUriScheme;
        const old_connection = r.connection.?;
        const old_host = old_connection.host();
        var new_host_name_buffer: [HostName.max_len]u8 = undefined;
        const new_host = try new_uri.getHost(&new_host_name_buffer);
        const keep_privileged_headers =
            std.ascii.eqlIgnoreCase(r.uri.scheme, new_uri.scheme) and
            old_host.sameParentDomain(new_host);

        r.client.connection_pool.release(old_connection, io);
        r.connection = null;

        if (!keep_privileged_headers) {
            // When redirecting to a different domain, strip privileged headers.
            r.privileged_headers = &.{};
        }

        if (switch (head.status) {
            .see_other => true,
            .moved_permanently, .found => r.method == .POST,
            else => false,
        }) {
            // A redirect to a GET must change the method and remove the body.
            r.method = .GET;
            r.transfer_encoding = .none;
            r.headers.content_type = .omit;
        }

        if (r.transfer_encoding != .none) {
            // The request body has already been sent. The request is
            // still in a valid state, but the redirect must be handled
            // manually.
            return error.RedirectRequiresResend;
        }

        const new_connection = try r.client.connect(new_host, uriPort(new_uri, protocol), protocol);
        r.uri = new_uri;
        r.connection = new_connection;
        r.reader = .{
            .in = new_connection.reader(),
            .state = .ready,
            // Populated when `http.Reader.bodyReader` is called.
            .interface = undefined,
            .max_head_len = r.client.read_buffer_size,
        };
        r.redirect_behavior.subtractOne();
    }

    /// Returns true if the default behavior is required, otherwise handles
    /// writing (or not writing) the header.
    fn emitOverridableHeader(prefix: []const u8, v: Headers.Value, bw: *Writer) Writer.Error!bool {
        switch (v) {
            .default => return true,
            .omit => return false,
            .override => |x| {
                var vecs: [3][]const u8 = .{ prefix, x, "\r\n" };
                try bw.writeVecAll(&vecs);
                return false;
            },
        }
    }
};

/// Release all associated resources with the client.
///
/// All pending requests must be de-initialized and all active connections released
/// before calling this function.
pub fn deinit(client: *Client) void {
    const io = client.io;
    assert(client.connection_pool.used.first == null); // There are still active requests.

    client.connection_pool.deinit(io);
    if (!disable_tls and !client.use_shared_ca_bundle) client.ca_bundle.deinit(client.allocator);

    client.* = undefined;
}

const basic_authorization = struct {
    const max_user_len = 255;
    const max_password_len = 255;

    fn write(uri: Uri, out: *Writer) Writer.Error!void {
        var buf: [max_user_len + 1 + max_password_len]u8 = undefined;
        var w: Writer = .fixed(&buf);
        const user: Uri.Component = uri.user orelse .empty;
        const password: Uri.Component = uri.password orelse .empty;
        user.formatUser(&w) catch unreachable;
        w.writeByte(':') catch unreachable;
        password.formatPassword(&w) catch unreachable;
        try out.print("Basic {b64}", .{w.buffered()});
    }
};

pub const ConnectError = error{
    TlsInitializationFailed,
    TlsConnectionTruncated,
} || Allocator.Error || HostName.ConnectError || proxy_support.Error; // reirin: typed proxy failures.

fn classifyTlsCreateError(err: anyerror) ConnectError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unexpected => error.Unexpected,
        error.Canceled => error.Canceled,
        error.ConnectionResetByPeer => error.ConnectionResetByPeer,
        error.Timeout => error.Timeout,
        error.NetworkDown => error.NetworkDown,
        error.NetworkUnreachable => error.NetworkUnreachable,
        error.HostUnreachable => error.HostUnreachable,
        error.ConnectionRefused => error.ConnectionRefused,
        error.SocketUnconnected => error.SocketUnconnected,
        error.TlsConnectionTruncated => error.TlsConnectionTruncated,
        else => error.TlsInitializationFailed,
    };
}

const ConnectOptions = struct {
    reuse_connection: bool = true,
    tls_error: ?*?[]const u8 = null,
};

/// Reuses a connection matching `host`, `port`, `protocol`, and effective proxy route.
/// This function is threadsafe.
pub fn connect(client: *Client, host: HostName, port: u16, protocol: Protocol) ConnectError!*Connection {
    return client.connectWithOptions(host, port, protocol, .{});
}

fn connectWithOptions(client: *Client, host: HostName, port: u16, protocol: Protocol, options: ConnectOptions) ConnectError!*Connection {
    const io = client.io;
    if (options.tls_error) |slot| slot.* = null;

    const env = client.proxy_environment orelse proxy_support.captureEnvironment();
    const proxy_route = env.selected(protocol == .tls, host.bytes, port) orelse "";

    if (options.reuse_connection) {
        if (client.connection_pool.findConnection(io, .{
            .host = host,
            .port = port,
            .protocol = protocol,
            .proxy = proxy_route,
        })) |conn| return conn;
    }

    // reirin: CONNECT first; the unchanged TLS branch below authenticates the origin.
    const proxied_stream = try env.connect(client.allocator, io, host.bytes, host.bytes, port, protocol == .tls);
    if (proxied_stream == null and protocol == .tls) {
        if (disable_tls) return error.TlsInitializationFailed;
        var scratch = std.heap.stackFallback(16 * @sizeOf(std.Io.net.IpAddress), client.allocator);
        const addr_alloc = scratch.get();
        const resolved = try tcp_connect.resolve(addr_alloc, io, host, port);
        defer addr_alloc.free(resolved);
        var remaining_len = resolved.len;
        const max_tls_attempts: usize = @min(remaining_len, 3);
        var last_err: ConnectError = error.TlsInitializationFailed;
        var attempt: usize = 0;
        while (attempt < max_tls_attempts and remaining_len > 0) : (attempt += 1) {
            const connected = try tcp_connect.connectAddresses(io, resolved[0..remaining_len]);
            var stream = connected.stream;
            const tc = Connection.Tls.create(client, host, port, proxy_route, stream) catch |err| switch (err) {
                error.OutOfMemory => |e| {
                    stream.close(io);
                    return e;
                },
                error.Unexpected => |e| {
                    stream.close(io);
                    return e;
                },
                error.Canceled => |e| {
                    stream.close(io);
                    return e;
                },
                else => {
                    if (options.tls_error) |slot| slot.* = @errorName(err);
                    last_err = classifyTlsCreateError(err);
                    stream.close(io);
                    tcp_connect.markTlsFailed(io, connected.address);
                    // Remove failed address from remaining candidates before next fallback.
                    var write_idx: usize = 0;
                    for (resolved[0..remaining_len]) |candidate| {
                        if (!candidate.eql(&connected.address)) {
                            resolved[write_idx] = candidate;
                            write_idx += 1;
                        }
                    }
                    remaining_len = write_idx;
                    continue;
                },
            };
            client.connection_pool.addUsed(io, &tc.connection);
            return &tc.connection;
        }
        return last_err;
    }

    var stream = proxied_stream orelse try tcp_connect.connect(client.allocator, io, host, port);
    // reirin: end CONNECT hook.
    errdefer stream.close(io);

    switch (protocol) {
        .tls => {
            if (disable_tls) return error.TlsInitializationFailed;
            const tc = Connection.Tls.create(client, host, port, proxy_route, stream) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.Unexpected => |e| return e,
                error.Canceled => |e| return e,
                else => {
                    if (options.tls_error) |slot| slot.* = @errorName(err);
                    return classifyTlsCreateError(err);
                },
            };
            client.connection_pool.addUsed(io, &tc.connection);
            return &tc.connection;
        },
        .plain => {
            const pc = try Connection.Plain.create(client, host, port, proxy_route, stream);
            client.connection_pool.addUsed(io, &pc.connection);
            return &pc.connection;
        },
    }
}

pub const RequestError = ConnectError || error{
    UnsupportedUriScheme,
    UriMissingHost,
    CertificateBundleLoadFailure,
};

pub const RequestOptions = struct {
    version: http.Version = .@"HTTP/1.1",

    /// Automatically ignore 100 Continue responses. This assumes you don't
    /// care, and will have sent the body before you wait for the response.
    ///
    /// If this is not the case AND you know the server will send a 100
    /// Continue, set this to false and wait for a response before sending the
    /// body. If you wait AND the server does not send a 100 Continue before
    /// you finish the request, then the request *will* deadlock.
    handle_continue: bool = true,

    /// If false, close the connection after the one request. If true,
    /// participate in the client connection pool.
    keep_alive: bool = true,

    /// This field specifies whether to automatically follow redirects, and if
    /// so, how many redirects to follow before returning an error.
    ///
    /// This will only follow redirects for repeatable requests (ie. with no
    /// payload or the server has acknowledged the payload).
    redirect_behavior: Request.RedirectBehavior = @enumFromInt(3),

    /// Must be an already acquired connection.
    connection: ?*Connection = null,

    /// When false, bypasses idle pooled connections and opens a fresh socket.
    reuse_connection: bool = true,

    /// Optional per-request output slot populated with the underlying TLS
    /// handshake error name (static lifetime) when TLS handshake fails.
    tls_error: ?*?[]const u8 = null,

    /// Standard headers that have default, but overridable, behavior.
    headers: Request.Headers = .{},
    /// These headers are kept including when following a redirect to a
    /// different domain.
    /// Externally-owned; must outlive the Request.
    extra_headers: []const http.Header = &.{},
    /// These headers are stripped when following a redirect to a different
    /// domain.
    /// Externally-owned; must outlive the Request.
    privileged_headers: []const http.Header = &.{},
};

fn uriPort(uri: Uri, protocol: Protocol) u16 {
    return uri.port orelse protocol.port();
}

/// Open a connection to the host specified by `uri` and prepare to send a HTTP request.
///
/// The caller is responsible for calling `deinit()` on the `Request`.
/// This function is threadsafe.
///
/// Asserts that "\r\n" does not occur in any header name or value.
pub fn request(
    client: *Client,
    method: http.Method,
    uri: Uri,
    options: RequestOptions,
) RequestError!Request {
    const io = client.io;

    if (std.debug.runtime_safety) {
        for (options.extra_headers) |header| {
            assert(header.name.len != 0);
            assert(std.mem.findScalar(u8, header.name, ':') == null);
            assert(std.mem.findPosLinear(u8, header.name, 0, "\r\n") == null);
            assert(std.mem.findPosLinear(u8, header.value, 0, "\r\n") == null);
        }
        for (options.privileged_headers) |header| {
            assert(header.name.len != 0);
            assert(std.mem.findPosLinear(u8, header.name, 0, "\r\n") == null);
            assert(std.mem.findPosLinear(u8, header.value, 0, "\r\n") == null);
        }
    }

    const protocol = Protocol.fromUri(uri) orelse return error.UnsupportedUriScheme;

    if (protocol == .tls) tls: {
        if (disable_tls) unreachable;
        {
            try client.ca_bundle_lock.lockShared(io);
            defer client.ca_bundle_lock.unlockShared(io);
            if (client.now != null) break :tls;
        }
        const now = Io.Clock.real.now(io);
        var needs_rescan = false;
        {
            try shared_ca.lock.lockShared(io);
            defer shared_ca.lock.unlockShared(io);
            if (shared_ca.loaded_at) |loaded| {
                needs_rescan = (now.nanoseconds - loaded.nanoseconds) >= shared_ca_ttl_ns;
            } else {
                needs_rescan = true;
            }
        }
        if (needs_rescan) {
            var bundle: std.crypto.Certificate.Bundle = .empty;
            defer bundle.deinit(shared_ca_allocator);
            bundle.rescan(shared_ca_allocator, io, now) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => return error.CertificateBundleLoadFailure,
            };
            try shared_ca.lock.lock(io);
            defer shared_ca.lock.unlock(io);
            shared_ca.loaded_at = now;
            std.mem.swap(std.crypto.Certificate.Bundle, &shared_ca.bundle, &bundle);
        }
        try client.ca_bundle_lock.lock(io);
        defer client.ca_bundle_lock.unlock(io);
        client.use_shared_ca_bundle = true;
        client.now = now;
    }

    const connection = options.connection orelse c: {
        var host_name_buffer: [HostName.max_len]u8 = undefined;
        const host_name = try uri.getHost(&host_name_buffer);
        break :c try client.connectWithOptions(host_name, uriPort(uri, protocol), protocol, .{
            .reuse_connection = options.reuse_connection,
            .tls_error = options.tls_error,
        });
    };

    return .{
        .uri = uri,
        .client = client,
        .connection = connection,
        .reader = .{
            .in = connection.reader(),
            .state = .ready,
            // Populated when `http.Reader.bodyReader` is called.
            .interface = undefined,
            .max_head_len = client.read_buffer_size,
        },
        .keep_alive = options.keep_alive,
        .method = method,
        .version = options.version,
        .transfer_encoding = .none,
        .redirect_behavior = options.redirect_behavior,
        .handle_continue = options.handle_continue,
        .headers = options.headers,
        .extra_headers = options.extra_headers,
        .privileged_headers = options.privileged_headers,
    };
}

test {
    _ = Response;
}

test "tls handshake error classification preserves transient transport errors" {
    try testing.expectEqual(error.ConnectionResetByPeer, classifyTlsCreateError(error.ConnectionResetByPeer));
    try testing.expectEqual(error.Timeout, classifyTlsCreateError(error.Timeout));
    try testing.expectEqual(error.NetworkDown, classifyTlsCreateError(error.NetworkDown));
    try testing.expectEqual(error.NetworkUnreachable, classifyTlsCreateError(error.NetworkUnreachable));
    try testing.expectEqual(error.HostUnreachable, classifyTlsCreateError(error.HostUnreachable));
    try testing.expectEqual(error.ConnectionRefused, classifyTlsCreateError(error.ConnectionRefused));
    try testing.expectEqual(error.SocketUnconnected, classifyTlsCreateError(error.SocketUnconnected));
    try testing.expectEqual(error.TlsConnectionTruncated, classifyTlsCreateError(error.TlsConnectionTruncated));
    try testing.expectEqual(error.OutOfMemory, classifyTlsCreateError(error.OutOfMemory));
    try testing.expectEqual(error.Canceled, classifyTlsCreateError(error.Canceled));
    try testing.expectEqual(error.Unexpected, classifyTlsCreateError(error.Unexpected));

    try testing.expectEqual(error.TlsInitializationFailed, classifyTlsCreateError(error.CertificateHostMismatch));
    try testing.expectEqual(error.TlsInitializationFailed, classifyTlsCreateError(error.TlsCertificateNotVerified));
    try testing.expectEqual(error.TlsInitializationFailed, classifyTlsCreateError(error.CertificateExpired));
    try testing.expectEqual(error.TlsInitializationFailed, classifyTlsCreateError(error.TlsIllegalParameter));
    try testing.expectEqual(error.TlsInitializationFailed, classifyTlsCreateError(error.TlsUnexpectedMessage));
    try testing.expectEqual(error.TlsInitializationFailed, classifyTlsCreateError(error.TlsAlertHandshakeFailure));
    try testing.expectEqual(error.TlsInitializationFailed, classifyTlsCreateError(error.TlsAlertInternalError));
}

const LoopbackTlsServer = struct {
    server: Io.net.Server,
    io: Io,
    reply: []const u8,
    proxy_connect: bool,
    thread: ?std.Thread = null,

    fn start(self: *LoopbackTlsServer, io: Io, reply: []const u8, proxy_connect: bool) !void {
        const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
        self.* = .{
            .server = try addr.listen(io, .{ .reuse_address = true }),
            .io = io,
            .reply = reply,
            .proxy_connect = proxy_connect,
        };
        errdefer self.server.deinit(io);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *LoopbackTlsServer) void {
        const connection = self.server.accept(self.io) catch return;
        defer connection.close(self.io);

        if (self.proxy_connect) {
            var read_buf: [1024]u8 = undefined;
            var reader = connection.reader(self.io, &read_buf);
            var head: [512]u8 = undefined;
            var len: usize = 0;
            while (len < head.len) {
                head[len] = reader.interface.takeByte() catch return;
                len += 1;
                if (mem.endsWith(u8, head[0..len], "\r\n\r\n")) break;
            }
            var write_buf: [256]u8 = undefined;
            var writer = connection.writer(self.io, &write_buf);
            writer.interface.writeAll("HTTP/1.1 200 Connection Established\r\n\r\n") catch return;
            writer.interface.flush() catch return;
        }

        // Drain the incoming ClientHello record so closing the socket sends a
        // clean FIN rather than an unread-data RST on loopback.
        var tls_read_buf: [2048]u8 = undefined;
        var tls_reader = connection.reader(self.io, &tls_read_buf);
        const record_hdr = tls_reader.interface.take(5) catch return;
        const record_len = mem.readInt(u16, record_hdr[3..5], .big);
        tls_reader.interface.discardAll(record_len) catch {};

        if (self.reply.len > 0) {
            var write_buf: [64]u8 = undefined;
            var writer = connection.writer(self.io, &write_buf);
            writer.interface.writeAll(self.reply) catch return;
            writer.interface.flush() catch return;
        }
    }

    fn port(self: *const LoopbackTlsServer) u16 {
        return self.server.socket.address.getPort();
    }

    fn deinit(self: *LoopbackTlsServer) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.server.deinit(self.io);
    }
};

test "direct TLS handshake distinguishes truncated EOF and close_notify from fatal alert" {
    try test_tier.requireSlow();
    if (disable_tls) return;
    const io = testing.io;
    const cases = [_]struct {
        reply: []const u8,
        expected_err: ConnectError,
        expected_detail: []const u8,
    }{
        .{
            .reply = "",
            .expected_err = error.TlsConnectionTruncated,
            .expected_detail = "TlsConnectionTruncated",
        },
        .{
            // TLS alert: warning (1), close_notify (0)
            .reply = "\x15\x03\x03\x00\x02\x01\x00",
            .expected_err = error.TlsConnectionTruncated,
            .expected_detail = "TlsConnectionTruncated",
        },
        .{
            // TLS alert: fatal (2), handshake_failure (40 = 0x28)
            .reply = "\x15\x03\x03\x00\x02\x02\x28",
            .expected_err = error.TlsInitializationFailed,
            .expected_detail = "TlsAlertHandshakeFailure",
        },
    };

    for (cases) |case| {
        var server: LoopbackTlsServer = undefined;
        try server.start(io, case.reply, false);
        defer server.deinit();

        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/test", .{server.port()});
        const uri = try Uri.parse(url);

        var client: Client = .{
            .allocator = testing.allocator,
            .io = io,
            .proxy_environment = .{},
            .now = .{ .nanoseconds = 1_700_000_000 * std.time.ns_per_s },
        };
        defer client.deinit();

        var tls_err: ?[]const u8 = null;
        try testing.expectError(case.expected_err, client.request(.GET, uri, .{ .keep_alive = false, .tls_error = &tls_err }));
        try testing.expectEqualStrings(case.expected_detail, tls_err orelse "");
    }
}

test "proxied TLS handshake preserves TlsConnectionTruncated on tunnel EOF" {
    try test_tier.requireSlow();
    if (disable_tls) return;
    const io = testing.io;
    var proxy: LoopbackTlsServer = undefined;
    try proxy.start(io, "", true);
    defer proxy.deinit();

    var proxy_buf: [64]u8 = undefined;
    const proxy_url = try std.fmt.bufPrint(&proxy_buf, "http://127.0.0.1:{d}", .{proxy.port()});
    const uri = try Uri.parse("https://origin.test/v1/test");

    var client: Client = .{
        .allocator = testing.allocator,
        .io = io,
        .proxy_environment = .{ .https_lower = proxy_url },
        .now = .{ .nanoseconds = 1_700_000_000 * std.time.ns_per_s },
    };
    defer client.deinit();

    var tls_err: ?[]const u8 = null;
    try testing.expectError(error.TlsConnectionTruncated, client.request(.GET, uri, .{ .keep_alive = false, .tls_error = &tls_err }));
    try testing.expectEqualStrings("TlsConnectionTruncated", tls_err orelse "");
}

const MultiAcceptTlsServer = struct {
    server: Io.net.Server,
    io: Io,
    reply: []const u8,
    expected_accepts: usize,
    thread: ?std.Thread = null,

    fn start(self: *MultiAcceptTlsServer, io: Io, reply: []const u8, expected_accepts: usize) !void {
        const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
        self.* = .{
            .server = try addr.listen(io, .{ .reuse_address = true }),
            .io = io,
            .reply = reply,
            .expected_accepts = expected_accepts,
        };
        errdefer self.server.deinit(io);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *MultiAcceptTlsServer) void {
        var i: usize = 0;
        while (i < self.expected_accepts) : (i += 1) {
            const connection = self.server.accept(self.io) catch return;
            defer connection.close(self.io);
            var tls_read_buf: [2048]u8 = undefined;
            var tls_reader = connection.reader(self.io, &tls_read_buf);
            const record_hdr = tls_reader.interface.take(5) catch continue;
            const record_len = mem.readInt(u16, record_hdr[3..5], .big);
            tls_reader.interface.discardAll(record_len) catch {};
            if (self.reply.len > 0) {
                var write_buf: [64]u8 = undefined;
                var writer = connection.writer(self.io, &write_buf);
                writer.interface.writeAll(self.reply) catch continue;
                writer.interface.flush() catch continue;
            }
        }
    }

    fn port(self: *const MultiAcceptTlsServer) u16 {
        return self.server.socket.address.getPort();
    }

    fn deinit(self: *MultiAcceptTlsServer) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.server.deinit(self.io);
    }
};

test "concurrent TLS handshakes report per-request errors without racing" {
    try test_tier.requireSlow();
    if (disable_tls) return;
    const io = testing.io;
    const per_server: usize = 4;

    var truncated_server: MultiAcceptTlsServer = undefined;
    try truncated_server.start(io, "\x15\x03\x03\x00\x02\x01\x00", per_server);
    defer truncated_server.deinit();

    var alert_server: MultiAcceptTlsServer = undefined;
    try alert_server.start(io, "\x15\x03\x03\x00\x02\x02\x28", per_server);
    defer alert_server.deinit();

    var client: Client = .{
        .allocator = testing.allocator,
        .io = io,
        .proxy_environment = .{},
        .now = .{ .nanoseconds = 1_700_000_000 * std.time.ns_per_s },
    };
    defer client.deinit();

    const Worker = struct {
        client: *Client,
        port: u16,
        expected_err: ConnectError,
        expected_detail: []const u8,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            var url_buf: [64]u8 = undefined;
            const url = std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/test", .{self.port}) catch {
                self.failed.store(true, .seq_cst);
                return;
            };
            const uri = Uri.parse(url) catch {
                self.failed.store(true, .seq_cst);
                return;
            };
            var tls_err: ?[]const u8 = null;
            if (self.client.request(.GET, uri, .{ .keep_alive = false, .tls_error = &tls_err })) |req| {
                var r = req;
                r.deinit();
                self.failed.store(true, .seq_cst);
                return;
            } else |err| {
                if (err != self.expected_err or !mem.eql(u8, tls_err orelse "", self.expected_detail)) {
                    self.failed.store(true, .seq_cst);
                }
            }
        }
    };

    var workers: [per_server * 2]Worker = undefined;
    var threads: [per_server * 2]std.Thread = undefined;
    for (0..per_server) |i| {
        workers[i * 2] = .{
            .client = &client,
            .port = truncated_server.port(),
            .expected_err = error.TlsConnectionTruncated,
            .expected_detail = "TlsConnectionTruncated",
        };
        workers[i * 2 + 1] = .{
            .client = &client,
            .port = alert_server.port(),
            .expected_err = error.TlsInitializationFailed,
            .expected_detail = "TlsAlertHandshakeFailure",
        };
    }
    for (0..workers.len) |i| {
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
    }
    for (threads) |thread| thread.join();
    for (&workers) |*worker| {
        try testing.expect(!worker.failed.load(.seq_cst));
    }
}

test "ConnectionPool evicts idle connections past idle_ttl_ns and drainIdle empties free list" {
    try test_tier.requireSlow();
    const io = testing.io;
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: Io.net.Server = undefined,
        accepts: std.atomic.Value(usize) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,

        fn start(self: *@This()) !void {
            const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
            self.server = try addr.listen(self.io_backend.io(), .{ .reuse_address = true });
            self.thread = try std.Thread.spawn(.{}, run, .{self});
        }

        fn run(self: *@This()) void {
            const sio = self.io_backend.io();
            while (!self.stop.load(.seq_cst)) {
                const conn = self.server.accept(sio) catch return;
                defer conn.close(sio);
                if (self.stop.load(.seq_cst)) return;
                _ = self.accepts.fetchAdd(1, .seq_cst);
                var rbuf: [1024]u8 = undefined;
                var reader = conn.reader(sio, &rbuf);
                while (!self.stop.load(.seq_cst)) {
                    var tail: [4]u8 = .{ 0, 0, 0, 0 };
                    while (!mem.eql(u8, &tail, "\r\n\r\n")) {
                        mem.copyForwards(u8, tail[0..3], tail[1..4]);
                        tail[3] = reader.interface.takeByte() catch break;
                    }
                    if (!mem.eql(u8, &tail, "\r\n\r\n")) break;
                    var wbuf: [256]u8 = undefined;
                    var writer = conn.writer(sio, &wbuf);
                    writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok") catch break;
                    writer.interface.flush() catch break;
                }
            }
        }

        fn deinit(self: *@This()) void {
            const sio = self.io_backend.io();
            self.stop.store(true, .seq_cst);
            if (self.server.socket.address.connect(sio, .{ .mode = .stream })) |wake| wake.close(sio) else |_| {}
            if (self.thread) |thread| thread.join();
            self.server.deinit(sio);
        }
    };

    var server: Server = .{};
    try server.start();
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ping", .{server.server.socket.address.getPort()});
    const uri = try Uri.parse(url);

    var client: Client = .{
        .allocator = testing.allocator,
        .io = io,
        .proxy_environment = .{},
        .connection_pool = .{ .idle_ttl_ns = 30 * std.time.ns_per_ms },
    };
    defer client.deinit();

    // First request opens socket #1 and pools it.
    {
        var req = try client.request(.GET, uri, .{ .keep_alive = true });
        defer req.deinit();
        try testing.expect(!req.connection.?.reused);
        try req.sendBodiless();
        var resp = try req.receiveHead(&.{});
        var tbuf: [64]u8 = undefined;
        const body = try resp.reader(&tbuf).allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("ok", body);
    }
    try testing.expectEqual(@as(usize, 1), server.accepts.load(.seq_cst));
    try testing.expectEqual(@as(usize, 1), client.connection_pool.idleCount(io));

    // Immediate second request reuses socket #1.
    {
        var req = try client.request(.GET, uri, .{ .keep_alive = true });
        defer req.deinit();
        try testing.expect(req.connection.?.reused);
        try req.sendBodiless();
        var resp = try req.receiveHead(&.{});
        var tbuf: [64]u8 = undefined;
        const body = try resp.reader(&tbuf).allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("ok", body);
    }
    try testing.expectEqual(@as(usize, 1), server.accepts.load(.seq_cst));

    // Expire the idle entry deterministically via idle_ttl_ns = 0: third request evicts socket #1 and opens socket #2.
    client.connection_pool.idle_ttl_ns = 0;
    {
        var req = try client.request(.GET, uri, .{ .keep_alive = true });
        defer req.deinit();
        try testing.expect(!req.connection.?.reused);
        try req.sendBodiless();
        var resp = try req.receiveHead(&.{});
        var tbuf: [64]u8 = undefined;
        const body = try resp.reader(&tbuf).allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("ok", body);
    }
    try testing.expectEqual(@as(usize, 2), server.accepts.load(.seq_cst));
    try testing.expectEqual(@as(usize, 1), client.connection_pool.idleCount(io));

    client.connection_pool.drainIdle(io);
    try testing.expectEqual(@as(usize, 0), client.connection_pool.idleCount(io));
}
