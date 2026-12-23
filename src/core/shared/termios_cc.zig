const builtin = @import("builtin");

/// Index of VMIN in the platform `termios.cc` array.
pub fn vminIndex() usize {
    return switch (builtin.os.tag) {
        .linux => 6,
        else => 16,
    };
}

/// Index of VTIME in the platform `termios.cc` array.
pub fn vtimeIndex() usize {
    return switch (builtin.os.tag) {
        .linux => 5,
        else => 17,
    };
}
