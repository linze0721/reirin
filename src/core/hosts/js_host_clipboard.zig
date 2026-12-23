const host = @import("host.zig");

extern "reirin" fn reirin_clipboard_copy(text_ptr: [*]const u8, text_len: usize) i32;

pub const clipboard: host.Clipboard = .{ .copy_fn = copy };

fn copy(_: ?*anyopaque, text: []const u8) host.ClipboardError!bool {
    return reirin_clipboard_copy(text.ptr, text.len) == 1;
}
