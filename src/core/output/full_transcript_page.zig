const std = @import("std");

pub const max_source_entries: usize = 256;

pub const Anchor = union(enum) {
    tail,
    entry_index: usize,
};

pub const Request = struct {
    content_revision: u64,
    cols: u16,
    anchor: Anchor,
};

pub const SourceRange = struct {
    start: usize,
    end: usize,

    pub fn len(self: SourceRange) usize {
        return self.end - self.start;
    }
};

pub fn sourceRange(request: Request, total_entries: usize) SourceRange {
    if (total_entries <= max_source_entries) {
        return .{ .start = 0, .end = total_entries };
    }

    const latest_start = total_entries - max_source_entries;
    const start = switch (request.anchor) {
        .tail => latest_start,
        .entry_index => |requested_index| blk: {
            const anchor_index = @min(requested_index, total_entries - 1);
            break :blk @min(anchor_index -| max_source_entries / 2, latest_start);
        },
    };
    return .{ .start = start, .end = start + max_source_entries };
}

pub fn sameRequest(lhs: Request, rhs: Request) bool {
    return lhs.content_revision == rhs.content_revision and
        lhs.cols == rhs.cols and
        std.meta.eql(lhs.anchor, rhs.anchor);
}

pub fn sameSurface(lhs: Request, rhs: Request) bool {
    return lhs.cols == rhs.cols and std.meta.eql(lhs.anchor, rhs.anchor);
}

pub fn previousAnchor(range: SourceRange) ?Anchor {
    if (range.start == 0) return null;
    return .{ .entry_index = range.start - 1 };
}

pub fn nextAnchor(range: SourceRange, total_entries: usize) ?Anchor {
    if (range.end >= total_entries) return null;
    return .{ .entry_index = range.end };
}

test "full transcript page range stays bounded at the tail, around an anchor, and for short transcripts" {
    const tail = sourceRange(.{ .content_revision = 41, .cols = 80, .anchor = .tail }, 10_000);
    try std.testing.expectEqual(@as(usize, 10_000), tail.end);
    try std.testing.expectEqual(max_source_entries, tail.len());

    const middle = sourceRange(.{
        .content_revision = 42,
        .cols = 120,
        .anchor = .{ .entry_index = 5_000 },
    }, 10_000);
    try std.testing.expect(middle.start <= 5_000);
    try std.testing.expect(middle.end > 5_000);
    try std.testing.expectEqual(max_source_entries, middle.len());

    const head = sourceRange(.{
        .content_revision = 42,
        .cols = 120,
        .anchor = .{ .entry_index = 0 },
    }, 3);
    try std.testing.expectEqual(SourceRange{ .start = 0, .end = 3 }, head);
}

test "pinning a tail bookmark keeps its entry in the page as the transcript grows" {
    const bookmark_index: usize = 750;
    const request = Request{
        .content_revision = 42,
        .cols = 80,
        .anchor = .{ .entry_index = bookmark_index },
    };
    for ([_]usize{ 1_000, 1_100, 10_000 }) |total_entries| {
        const pinned = sourceRange(request, total_entries);
        try std.testing.expect(pinned.start <= bookmark_index);
        try std.testing.expect(pinned.end > bookmark_index);
        try std.testing.expectEqual(max_source_entries, pinned.len());
    }
    var following = request;
    following.anchor = .tail;
    try std.testing.expect(sourceRange(following, 10_000).start > bookmark_index);
}
