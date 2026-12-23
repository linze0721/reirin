//! Length-framed hashing helpers so concatenated fields hash unambiguously.
const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;

/// Hashes `value` as a little-endian u64.
pub fn hashU64(hash: *Sha256, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    hash.update(&bytes);
}

/// Hashes `value` prefixed with its length.
pub fn hashString(hash: *Sha256, value: []const u8) void {
    hashU64(hash, value.len);
    hash.update(value);
}
