const std = @import("std");
const build_options = @import("build_options");
const acp_adapter = @import("core/host/acp.zig");
const js_host_stream_provider = @import("providers/js_host_stream_provider.zig");
const restricted = @import("core/host/restricted.zig");
const io_mod = @import("core/shared/io.zig");
const http_proxy = @import("http_proxy");

comptime {
    if (build_options.wasm_surface != .core) {
        @compileError("reirin-core requires -Dwasm-surface=core");
    }
}

pub const panic = @import("core/hosts/wasm_panic.zig").panic;

pub fn main(init: std.process.Init) !void {
    io_mod.setIo(init.io);
    io_mod.setEnvironMap(init.environ_map);
    http_proxy.getenv = io_mod.getenv;
    const alloc = std.heap.c_allocator;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args.deinit();
    _ = args.skip();
    var inputs: restricted.WasmInputs = .{};
    if (args.next()) |first| {
        if (!std.mem.eql(u8, first, "acp") and !try inputs.consume(first)) return error.InvalidCoreArgument;
    }
    while (args.next()) |arg| {
        if (!try inputs.consume(arg)) return error.InvalidCoreArgument;
    }
    try acp_adapter.runRestricted(alloc, restricted.config(.{
        .providers = .{
            .host_configured = js_host_stream_provider.factory(),
            .host_settings_json = inputs.provider_settings,
        },
        .effort = inputs.effort,
        .fast = inputs.fast,
    }));
}
