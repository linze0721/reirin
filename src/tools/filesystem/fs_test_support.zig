const std = @import("std");

pub fn countEmittedResultLines(body: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or !std.ascii.isDigit(line[0])) continue;
        var i: usize = 0;
        while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {}
        if (i < line.len and line[i] == ' ') count += 1;
    }
    return count;
}
