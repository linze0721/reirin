//! Three-way rebase of one plain-text shared draft. Each side is reduced to the
//! single changed region against their common base. The peer's region becomes
//! one replacement in local coordinates: disjoint regions keep both edits, and
//! overlapping regions insert the peer's version of the union before the local
//! one, so a concurrent edit is never silently dropped.
const std = @import("std");

/// Replace `local[start..end]` with `inserted` (a slice of the remote text).
pub const Rebase = struct {
    start: usize,
    end: usize,
    inserted: []const u8,
    /// Both sides changed overlapping bytes; both versions were kept.
    conflict: bool = false,

    /// Maps a local offset across this replacement. An offset inside the
    /// replaced range, or at a pure insertion point, lands after the inserted
    /// text, so typing continues after a peer's text as it did on main.
    pub fn map(self: Rebase, offset: usize) usize {
        if (offset < self.start or (offset == self.start and self.end > self.start)) return offset;
        if (offset >= self.end) return offset - (self.end - self.start) + self.inserted.len;
        return self.start + self.inserted.len;
    }
};

const Change = struct {
    start: usize,
    end: usize,
    inserted: []const u8,

    fn empty(self: Change) bool {
        return self.start == self.end and self.inserted.len == 0;
    }
};

fn continuation(text: []const u8, offset: usize) bool {
    return offset < text.len and text[offset] & 0xc0 == 0x80;
}

/// The smallest base range whose replacement yields `next`, on UTF-8 boundaries.
fn change(base: []const u8, next: []const u8) Change {
    const limit = @min(base.len, next.len);
    var prefix: usize = 0;
    while (prefix < limit and base[prefix] == next[prefix]) prefix += 1;
    while (prefix > 0 and (continuation(base, prefix) or continuation(next, prefix))) prefix -= 1;
    var suffix: usize = 0;
    while (suffix < limit - prefix and base[base.len - 1 - suffix] == next[next.len - 1 - suffix]) suffix += 1;
    // Equal suffixes share continuation status; back off to a scalar start.
    while (suffix > 0 and continuation(base, base.len - suffix)) suffix -= 1;
    return .{ .start = prefix, .end = base.len - suffix, .inserted = next[prefix .. next.len - suffix] };
}

/// Null when the remote text adds nothing to the local text.
pub fn rebase(base: []const u8, local: []const u8, remote: []const u8) ?Rebase {
    const theirs = change(base, remote);
    if (theirs.empty() or std.mem.eql(u8, local, remote)) return null;
    const ours = change(base, local);
    if (ours.empty()) return .{ .start = theirs.start, .end = theirs.end, .inserted = theirs.inserted };
    // A peer deletion inside text the local side already replaced (such as a
    // consumed submission under newer typing) leaves nothing to apply.
    if (theirs.inserted.len == 0 and theirs.start >= ours.start and theirs.end <= ours.end) return null;
    // Two insertions at one point are disjoint; the peer's text goes first.
    const same_point = ours.start == theirs.start and ours.end == theirs.start and theirs.end == theirs.start;
    if (theirs.end <= ours.start or same_point) return .{ .start = theirs.start, .end = theirs.end, .inserted = theirs.inserted };
    if (ours.end <= theirs.start) {
        const grown = ours.inserted.len + theirs.start - ours.end;
        const removed = theirs.end - theirs.start;
        const start = ours.start + grown;
        return .{ .start = start, .end = start + removed, .inserted = theirs.inserted };
    }
    const start = @min(ours.start, theirs.start);
    const end = @max(ours.end, theirs.end);
    const remote_union_len = (theirs.start - start) + theirs.inserted.len + (end - theirs.end);
    return .{ .start = start, .end = start, .inserted = remote[start .. start + remote_union_len], .conflict = true };
}

fn expectRebase(base: []const u8, local: []const u8, remote: []const u8, cursor: usize, text: []const u8, mapped: usize, conflict: bool) !void {
    const alloc = std.testing.allocator;
    const edit = rebase(base, local, remote) orelse {
        try std.testing.expectEqualStrings(text, local);
        try std.testing.expectEqual(mapped, cursor);
        return;
    };
    const merged = try std.mem.concat(alloc, u8, &.{ local[0..edit.start], edit.inserted, local[edit.end..] });
    defer alloc.free(merged);
    try std.testing.expectEqualStrings(text, merged);
    try std.testing.expectEqual(mapped, edit.map(cursor));
    try std.testing.expectEqual(conflict, edit.conflict);
}

test "draft rebase applies disjoint concurrent edits from both sides" {
    // Two typists appending at the same end keep every character.
    try expectRebase("ab", "abcdefgh", "abWXYZ", 8, "abWXYZcdefgh", 12, false);
    try expectRebase("ab", "abWXYZ", "abcdefgh", 6, "abcdefghWXYZ", 12, false);
    // Peer edits before the local caret shift it; edits after leave it.
    try expectRebase("hello world", "hello world!", "Hi, hello world", 12, "Hi, hello world!", 16, false);
    try expectRebase("hello world", "hello, world", "hello world again", 6, "hello, world again", 6, false);
    // Replacements meeting at one boundary are still disjoint.
    try expectRebase("abc", "aXc", "abY", 2, "aXY", 2, false);
    // Local edit before a peer replacement shifts the peer range.
    try expectRebase("one two three", "one 2 three", "one two 3", 5, "one 2 3", 5, false);
}

test "draft rebase keeps both versions of overlapping edits and reports conflict" {
    try expectRebase("abc", "aXc", "aYc", 2, "aYXc", 3, true);
    try expectRebase("abcdef", "aLef", "abcRf", 2, "abcRLef", 5, true);
}

test "draft rebase maps the caret through peer-only edits on UTF-8 boundaries" {
    try expectRebase("draft", "draft", "my draft", 5, "my draft", 8, false);
    try expectRebase("draft", "draft", "draft text", 2, "draft text", 2, false);
    try expectRebase("draft", "draft", "", 3, "", 0, false);
    // A peer insertion at the caret leaves the caret after it, in an empty
    // composer and at the end alike.
    try expectRebase("", "", "SHARED", 0, "SHARED", 6, false);
    try expectRebase("draft", "draft", "draft text", 5, "draft text", 10, false);
    // A peer replacement starting at the caret keeps the caret before it.
    try expectRebase("draft", "draft", "XYaft", 0, "XYaft", 0, false);
    // A shared lead byte never splits a scalar between two changes.
    try expectRebase("\xc3\xa9", "\xc3\xa9x", "\xc3\xa8", 3, "\xc3\xa8x", 3, false);
    try expectRebase("same", "same!", "same!", 5, "same!", 5, false);
    try expectRebase("same", "same!", "same", 5, "same!", 5, false);
}
