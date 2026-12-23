//! Platform-selected desktop backend. All returned protocol data belongs to the
//! request allocator. Each implementation owns and replays its input journal.
//!
//! Required interface:
//! init(Allocator, std.Io, std.process.Environ, ?[]const u8) !Backend
//! deinit(*Backend) void
//! hello(*Backend, Allocator, []const u32, ?protocol.DesktopMode, *const Control) !protocol.HelloResult
//! execute(*Backend, Allocator, protocol.Op, *const Control) !protocol.Result
//! releaseAll(*Backend) !void
//!
//! The journal path, when supplied, is absolute and must outlive the backend.
//! Windows requires it; standalone POSIX serving may use an in-memory journal.
//! hello receives trusted, agent-computed protected process ids and the requested
//! desktop mode. Unsupported virtual mode must fail rather than use the real
//! desktop. releaseAll retains failed releases in the durable journal so the
//! next process retries.
const builtin = @import("builtin");

const platform = switch (builtin.os.tag) {
    .linux => @import("platform/x11.zig"),
    .macos => @import("platform/macos.zig"),
    .windows => @import("platform/windows.zig"),
    else => @compileError("reirin-computer supports Linux X11, macOS, and Windows"),
};
pub const Backend = platform.Backend;
