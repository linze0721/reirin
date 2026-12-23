const std = @import("std");

pub const ActivityPlacement = union(enum) {
    const Transient = struct {
        row: u16,
        row_count: u16 = 1,
        gap_above_rows: u16,
        footer_clearance_rows: u16 = 0,
    };

    none,
    transient_row: Transient,
    overlay_entry: u16,

    pub fn reservedFooterRows(self: ActivityPlacement) u16 {
        return switch (self) {
            .transient_row => |activity| activity.footer_clearance_rows,
            .overlay_entry, .none => 0,
        };
    }

    pub fn transcriptReservationRows(self: ActivityPlacement) u16 {
        return switch (self) {
            .transient_row => |activity| activity.gap_above_rows +| activity.row_count +| activity.footer_clearance_rows,
            .overlay_entry, .none => 0,
        };
    }

    pub fn row(self: ActivityPlacement) ?u16 {
        return switch (self) {
            .transient_row => |activity| activity.row,
            .overlay_entry => |r| r,
            .none => null,
        };
    }

    pub fn primaryRowCount(self: ActivityPlacement) u16 {
        return switch (self) {
            .transient_row => |activity| activity.row_count,
            .overlay_entry => 1,
            .none => 0,
        };
    }
};

pub const Input = struct {
    active_label_present: bool,
    activity_rows: u16 = 1,
    cursor_row: u16,
    cursor_col: u16,
    transient_gap_rows: u16,
    place_mid_line_active: bool,
    entry_bound_active: bool,
    stream_active: bool,
    footer_top_for_extra: u16,
    footer_clearance_rows: u16 = 0,
};

pub fn resolve(input: Input) ActivityPlacement {
    if (input.active_label_present) {
        const gap_rows = input.transient_gap_rows;
        if (input.cursor_col == 1) {
            return .{ .transient_row = .{
                .row = input.cursor_row +| gap_rows,
                .row_count = input.activity_rows,
                .gap_above_rows = gap_rows,
                .footer_clearance_rows = input.footer_clearance_rows,
            } };
        }
        if (input.place_mid_line_active) {
            return .{ .transient_row = .{
                .row = input.cursor_row +| gap_rows +| 1,
                .row_count = input.activity_rows,
                .gap_above_rows = gap_rows,
                .footer_clearance_rows = input.footer_clearance_rows,
            } };
        }
    }

    if (!input.active_label_present and input.entry_bound_active and input.stream_active) {
        if (input.cursor_col == 1) {
            return .{ .transient_row = .{ .row = input.cursor_row, .gap_above_rows = 0, .footer_clearance_rows = input.footer_clearance_rows } };
        }
        const sticky_row = if (input.footer_top_for_extra > 1) input.footer_top_for_extra - 1 else input.footer_top_for_extra;
        return .{ .transient_row = .{ .row = sticky_row, .gap_above_rows = 0, .footer_clearance_rows = input.footer_clearance_rows } };
    }

    return .none;
}

test "transient activity reserves its leading gap plus status row, one row lower mid-line" {
    const cases = [_]struct { cursor_row: u16, cursor_col: u16, mid_line: bool, row: u16 }{
        .{ .cursor_row = 3, .cursor_col = 1, .mid_line = false, .row = 4 },
        .{ .cursor_row = 5, .cursor_col = 12, .mid_line = true, .row = 7 },
    };
    for (cases) |case| {
        const activity = resolve(.{
            .active_label_present = true,
            .cursor_row = case.cursor_row,
            .cursor_col = case.cursor_col,
            .transient_gap_rows = 1,
            .place_mid_line_active = case.mid_line,
            .entry_bound_active = false,
            .stream_active = false,
            .footer_top_for_extra = 6,
        });

        try std.testing.expectEqual(case.row, activity.row().?);
        try std.testing.expectEqual(@as(u16, 2), activity.transcriptReservationRows());
    }
}
