const std = @import("std");
const io_mod = @import("io.zig");

/// Polls `cancel_flag` every 5ms and returns once it is set; intended as a
/// `std.Io.Select` arm that races child-process work against cancellation.
pub fn waitForCancellation(cancel_flag: *const std.atomic.Value(bool)) anyerror!void {
    while (!cancel_flag.load(.acquire)) {
        try io_mod.getIo().sleep(.fromMilliseconds(5), .awake);
    }
}
