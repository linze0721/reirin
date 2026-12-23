const host_stream_provider = @import("host_stream_provider.zig");

extern "reirin" fn reirin_http_stream_open(
    method_ptr: [*]const u8,
    method_len: usize,
    url_ptr: [*]const u8,
    url_len: usize,
    headers_ptr: [*]const u8,
    headers_len: usize,
    body_ptr: [*]const u8,
    body_len: usize,
) i32;
extern "reirin" fn reirin_http_stream_status(handle: i32, status_out: *u16) i32;
extern "reirin" fn reirin_http_stream_next(handle: i32, out_ptr: [*]u8, out_cap: usize) i32;
extern "reirin" fn reirin_http_stream_close(handle: i32) void;

/// One WASM instance serves one embedding host, so its configured-provider
/// transport is process-global.
var host = host_stream_provider.Host.init(.{
    .context = null,
    .open_fn = open,
    .status_fn = status,
    .next_fn = next,
    .close_fn = close,
});

pub fn factory() @import("../core/providers/provider_set.zig").ConfiguredFactory {
    return host.factory();
}

fn open(_: ?*anyopaque, method: []const u8, url: []const u8, headers: []const u8, body: []const u8) !i32 {
    const handle = reirin_http_stream_open(method.ptr, method.len, url.ptr, url.len, headers.ptr, headers.len, body.ptr, body.len);
    if (handle < 0) return error.HostStreamFailed;
    return handle;
}

fn status(_: ?*anyopaque, handle: i32, status_out: *u16) i32 {
    return reirin_http_stream_status(handle, status_out);
}

fn next(_: ?*anyopaque, handle: i32, out: []u8) i32 {
    return reirin_http_stream_next(handle, out.ptr, out.len);
}

fn close(_: ?*anyopaque, handle: i32) void {
    reirin_http_stream_close(handle);
}
