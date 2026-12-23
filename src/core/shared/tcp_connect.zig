//! TCP establishment for the HTTP client, including the first hop to a proxy.
const std = @import("std");
const Io = std.Io;
const net = Io.net;

pub const Error = net.HostName.ConnectError || std.mem.Allocator.Error;

pub const Connected = struct {
    stream: net.Stream,
    address: net.IpAddress,
};

const tls_demotion_ttl_ns: i96 = 60 * std.time.ns_per_s;
const tls_demotion_slots: usize = 16;

const TlsDemotionEntry = struct {
    address: net.IpAddress,
    expires_at_ns: i96,
};

const TlsDemotionCache = struct {
    mutex: Io.Mutex = .init,
    entries: [tls_demotion_slots]?TlsDemotionEntry = @splat(null),
    next_slot: usize = 0,

    fn markFailed(self: *TlsDemotionCache, io: Io, address: net.IpAddress) void {
        const now_ns = Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
        const expires = now_ns + tls_demotion_ttl_ns;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (&self.entries) |*slot| {
            if (slot.*) |*entry| {
                if (entry.address.eql(&address)) {
                    entry.expires_at_ns = expires;
                    return;
                }
            }
        }
        self.entries[self.next_slot] = .{ .address = address, .expires_at_ns = expires };
        self.next_slot = (self.next_slot + 1) % tls_demotion_slots;
    }

    fn partitionDemoted(self: *TlsDemotionCache, io: Io, addresses: []net.IpAddress) void {
        if (addresses.len <= 1) return;
        const now_ns = Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
        var demoted: [tls_demotion_slots]net.IpAddress = undefined;
        var demoted_len: usize = 0;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            for (&self.entries) |*slot| {
                const entry = slot.* orelse continue;
                if (entry.expires_at_ns <= now_ns) {
                    slot.* = null;
                    continue;
                }
                demoted[demoted_len] = entry.address;
                demoted_len += 1;
            }
        }
        if (demoted_len == 0) return;
        // Stable insertion partition: keep healthy addresses ahead of recently
        // TLS-failed addresses while preserving resolver order in each group.
        var write_idx: usize = 0;
        for (0..addresses.len) |read_idx| {
            if (!containsAddress(demoted[0..demoted_len], addresses[read_idx])) {
                if (read_idx != write_idx) {
                    const healthy = addresses[read_idx];
                    var shift = read_idx;
                    while (shift > write_idx) : (shift -= 1) {
                        addresses[shift] = addresses[shift - 1];
                    }
                    addresses[write_idx] = healthy;
                }
                write_idx += 1;
            }
        }
    }
};

var tls_demotion_cache: TlsDemotionCache = .{};

fn containsAddress(haystack: []const net.IpAddress, needle: net.IpAddress) bool {
    for (haystack) |candidate| {
        if (candidate.eql(&needle)) return true;
    }
    return false;
}

/// Temporarily demotes an IP address that accepted TCP but failed TLS handshake
/// so subsequent attempts prefer alternate resolved edge addresses.
pub fn markTlsFailed(io: Io, address: net.IpAddress) void {
    tls_demotion_cache.markFailed(io, address);
}

/// Resolves candidate IP addresses for `host:port`, placing recently TLS-failed
/// addresses after healthy candidates while keeping them as fallback.
pub fn resolve(alloc: std.mem.Allocator, io: Io, host: net.HostName, port: u16) Error![]net.IpAddress {
    if (net.IpAddress.parse(host.bytes, port)) |address| {
        const single = try alloc.alloc(net.IpAddress, 1);
        single[0] = address;
        return single;
    } else |_| {}

    var addresses: std.ArrayList(net.IpAddress) = .empty;
    errdefer addresses.deinit(alloc);
    {
        // Drain while the resolver runs: some backends enqueue more results
        // than fit in a single queue buffer.
        var buffer: [16]net.HostName.LookupResult = undefined;
        var results: Io.Queue(net.HostName.LookupResult) = .init(&buffer);
        var lookup = io.concurrent(net.HostName.lookup, .{ host, io, &results, .{ .port = port } }) catch return error.SystemResources;
        defer lookup.cancel(io) catch {};
        while (results.getOne(io)) |result| switch (result) {
            .address => |address| try addresses.append(alloc, address),
            .canonical_name => {},
        } else |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => {},
        }
        try lookup.await(io);
    }
    if (addresses.items.len == 0) return error.UnknownHostName;
    tls_demotion_cache.partitionDemoted(io, addresses.items);
    return addresses.toOwnedSlice(alloc);
}

/// Connects to the first reachable address in `addresses` and returns both the
/// connected stream and the winning peer IP address.
pub fn connectAddresses(io: Io, addresses: []const net.IpAddress) net.IpAddress.ConnectError!Connected {
    const options: net.IpAddress.ConnectOptions = .{ .mode = .stream };
    if (addresses.len == 0) return error.ConnectionRefused;
    if (addresses.len == 1) return .{
        .stream = try addresses[0].connect(io, options),
        .address = addresses[0],
    };
    return race(io, addresses, options);
}

/// Returns the first connected stream. The caller's Io cancellation covers
/// resolution and all attempts; any other connected streams are closed here.
pub fn connect(alloc: std.mem.Allocator, io: Io, host: net.HostName, port: u16) Error!net.Stream {
    const options: net.IpAddress.ConnectOptions = .{ .mode = .stream };
    if (net.IpAddress.parse(host.bytes, port)) |address| return address.connect(io, options) else |_| {}

    var scratch = std.heap.stackFallback(16 * @sizeOf(net.IpAddress), alloc);
    const address_alloc = scratch.get();
    const addresses = try resolve(address_alloc, io, host, port);
    defer address_alloc.free(addresses);
    return (try connectAddresses(io, addresses)).stream;
}

const Result = net.IpAddress.ConnectError!Connected;
const Results = struct {
    queue: Io.Queue(Result),
    ready: Io.Event = .unset,

    fn dial(self: *Results, io: Io, address: net.IpAddress, options: net.IpAddress.ConnectOptions) Io.Cancelable!void {
        const result: Result = if (address.connect(io, options)) |stream|
            .{ .stream = stream, .address = address }
        else |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => |failure| failure,
        };
        errdefer if (result) |connected| connected.stream.close(io) else |_| {};
        self.queue.putOne(io, result) catch |err| switch (err) {
            error.Closed => unreachable,
            error.Canceled => return error.Canceled,
        };
        self.ready.set(io);
    }
};

fn race(io: Io, addresses: []const net.IpAddress, options: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!Connected {
    const attempt_delay: Io.Clock.Duration = .{ .clock = .awake, .raw = .fromMilliseconds(250) };
    var buffer: [1]Result = undefined;
    var results: Results = .{ .queue = .init(&buffer) };
    var attempts: Io.Group = .init;
    defer {
        attempts.cancel(io);
        results.queue.close(io);
        while (results.queue.getOneUncancelable(io)) |result| {
            if (result) |connected| connected.stream.close(io) else |_| {}
        } else |_| {}
    }

    var candidates: Candidates = .{ .addresses = addresses, .family = std.meta.activeTag(addresses[0]) };
    var next = candidates.next();
    var active: usize = 0;
    var last_error: net.IpAddress.ConnectError = error.ConnectionRefused;
    var launch_at: Io.Clock.Timestamp = undefined;
    while (true) {
        // Reset before draining, so a completion racing the drain either gets
        // consumed now or wakes the next wait.
        results.ready.reset();
        var completed: [1]Result = undefined;
        while ((results.queue.get(io, &completed, 0) catch |err| switch (err) {
            error.Closed => unreachable,
            error.Canceled => return error.Canceled,
        }) == 1) {
            active -= 1;
            if (completed[0]) |connected| return connected else |err| last_error = err;
        }

        if (next) |address| {
            if (active == 0 or launch_at.durationFromNow(io).raw.nanoseconds <= 0) {
                // async is allowed to run inline; concurrent never is.
                attempts.concurrent(io, Results.dial, .{ &results, io, address, options }) catch return error.SystemResources;
                active += 1;
                next = candidates.next();
                launch_at = .fromNow(io, attempt_delay);
                continue;
            }
            results.ready.waitTimeout(io, .{ .deadline = launch_at }) catch |err| switch (err) {
                error.Timeout => {}, // It can wake spuriously; recheck the clock above.
                error.Canceled => return error.Canceled,
            };
        } else {
            if (active == 0) return last_error;
            try results.ready.wait(io);
        }
    }
}

/// Preserve resolver order within each family, but give the other family the
/// second slot even if the resolver grouped all preferred-family addresses.
const Candidates = struct {
    addresses: []const net.IpAddress,
    family: net.IpAddress.Family,
    next_v4: usize = 0,
    next_v6: usize = 0,

    fn next(self: *Candidates) ?net.IpAddress {
        const preferred = self.family;
        self.family = if (preferred == .ip4) .ip6 else .ip4;
        return self.take(preferred) orelse self.take(self.family);
    }

    fn take(self: *Candidates, family: net.IpAddress.Family) ?net.IpAddress {
        const index = if (family == .ip4) &self.next_v4 else &self.next_v6;
        while (index.* < self.addresses.len) {
            const address = self.addresses[index.*];
            index.* += 1;
            if (address == family) return address;
        }
        return null;
    }
};

test "tls demotion moves failed addresses behind healthy ones while keeping fallback" {
    var backend = std.Io.Threaded.init(std.testing.allocator, .{});
    defer backend.deinit();
    const io = backend.io();
    var cache: TlsDemotionCache = .{};
    const ip1 = try net.IpAddress.parse("192.0.2.1", 443);
    const ip2 = try net.IpAddress.parse("192.0.2.2", 443);
    const ip3 = try net.IpAddress.parse("192.0.2.3", 443);
    cache.markFailed(io, ip1);

    var list = [_]net.IpAddress{ ip1, ip2, ip3 };
    cache.partitionDemoted(io, &list);
    try std.testing.expect(list[0].eql(&ip2));
    try std.testing.expect(list[1].eql(&ip3));
    try std.testing.expect(list[2].eql(&ip1));
}
