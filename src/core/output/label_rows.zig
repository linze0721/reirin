//! Aligned `label  value` rows for human command and notice text. Labels are
//! measured in display cells, so CJK labels align with Latin ones.

const std = @import("std");
const display_width = @import("../shared/display_width.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// Cells between the widest label and the value column.
const column_gap = 2;

/// A notice body that opens with '\n' followed by these rows renders as a row
/// block: each wrapped value hangs under the end of its line's label gap.
pub const Rows = struct {
    alloc: Allocator,
    rows: std.ArrayList(Row) = .empty,
    values: std.Io.Writer.Allocating,

    const Row = struct {
        /// Borrowed; must outlive `write`. Empty continues the previous label.
        label: []const u8,
        start: usize,
        gap: bool = false,
    };

    pub fn init(alloc: Allocator) Rows {
        return .{ .alloc = alloc, .values = .init(alloc) };
    }

    pub fn deinit(self: *Rows) void {
        self.rows.deinit(self.alloc);
        self.values.deinit();
    }

    /// Starts a row and returns the writer for its value. The value ends where
    /// the next row starts and must not contain line breaks.
    pub fn row(self: *Rows, label: []const u8) error{OutOfMemory}!*std.Io.Writer {
        try self.rows.append(self.alloc, .{ .label = label, .start = self.values.written().len });
        return &self.values.writer;
    }

    pub fn add(self: *Rows, label: []const u8, comptime fmt: []const u8, args: anytype) !void {
        try (try self.row(label)).print(fmt, args);
    }

    /// Adds a row whose value is untrusted text, terminal-encoded on one line.
    pub fn addSafe(self: *Rows, label: []const u8, raw: []const u8) !void {
        var encoded = try text_utils.encodeTerminalSafe(self.alloc, raw, std.math.maxInt(usize));
        defer encoded.deinit(self.alloc);
        try self.add(label, "{s}", .{encoded.bytes});
    }

    /// One blank row between groups. Leading, repeated and trailing gaps are dropped.
    pub fn gap(self: *Rows) error{OutOfMemory}!void {
        const last = self.rows.getLastOrNull() orelse return;
        if (last.gap) return;
        try self.rows.append(self.alloc, .{ .label = "", .start = self.values.written().len, .gap = true });
    }

    /// Writes every row as `label<pad>  value\n`.
    pub fn write(self: *Rows, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var rows = self.rows.items;
        while (rows.len > 0 and rows[rows.len - 1].gap) rows = rows[0 .. rows.len - 1];
        var width: usize = 0;
        for (rows) |entry| width = @max(width, display_width.visibleWidth(entry.label));
        const values = self.values.written();
        for (rows, 0..) |entry, index| {
            if (!entry.gap) {
                const end = if (index + 1 < self.rows.items.len) self.rows.items[index + 1].start else values.len;
                const value = values[entry.start..end];
                try writer.writeAll(entry.label);
                if (value.len > 0) {
                    try writer.splatByteAll(' ', width - display_width.visibleWidth(entry.label) + column_gap);
                    try writer.writeAll(value);
                }
            }
            try writer.writeByte('\n');
        }
    }
};

test "label rows align values after wide CJK labels" {
    const alloc = std.testing.allocator;
    var rows = Rows.init(alloc);
    defer rows.deinit();
    try rows.gap();
    try rows.add("模型", "{s}", .{"alpha"});
    try rows.add("工作区", "{s}", .{"/tmp"});
    try rows.gap();
    try rows.gap();
    try rows.add("", "{s}", .{"continued"});
    try rows.addSafe("Auth", "bad\x1b[2J");
    try rows.gap();

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try rows.write(&out.writer);
    try std.testing.expectEqualStrings(
        "模型    alpha\n" ++
            "工作区  /tmp\n" ++
            "\n" ++
            "        continued\n" ++
            "Auth    bad\\x1b[2J\n",
        out.written(),
    );
}
