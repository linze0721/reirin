const std = @import("std");
const types = @import("../shared/types.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Identity = struct {
    bytes: [Sha256.digest_length]u8,

    pub fn eql(self: Identity, other: Identity) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }
};

/// Derives a persistable, non-secret identity for the credential slot. The
/// configured provider's binding identity already covers the endpoint and the
/// environment variable name, so the slot is the source tag alone.
pub fn derive(source: types.CredentialSource) Identity {
    var hash = Sha256.init(.{});
    hash.update("reirin-credential-authority-v1\x00");
    hash.update(@tagName(source));
    hash.update("\x00slot\x00");
    var bytes: [Sha256.digest_length]u8 = undefined;
    hash.final(&bytes);
    return .{ .bytes = bytes };
}

test "credential authority uses non-secret credential slots" {
    const configured = derive(.configured);
    try std.testing.expect(!configured.eql(derive(.host_managed)));
}
