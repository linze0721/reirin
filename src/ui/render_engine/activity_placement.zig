const activity_runtime = @import("../../core/output/activity_runtime.zig");
const activity_overlay = @import("activity_overlay.zig");
const frame_layout = @import("frame_layout.zig");

pub fn resolve(
    projection: activity_runtime.ActivityProjection,
    activity: frame_layout.ActivityState,
    layout: frame_layout.FrameLayout,
) activity_overlay.ActivityPlacement {
    return switch (projection) {
        .none, .tool_slot => .none,
        .turn_thinking => resolveTransient(activity, layout),
    };
}

fn resolveTransient(
    activity: frame_layout.ActivityState,
    layout: frame_layout.FrameLayout,
) activity_overlay.ActivityPlacement {
    return switch (activity) {
        .thinking => |thinking| if (layout.activity_row) |row|
            .{ .transient_row = .{
                .row = row,
                .row_count = layout.activity_rows,
                .gap_above_rows = thinking.gap_above_activity,
                .footer_clearance_rows = thinking.footer_gap_after_activity,
            } }
        else
            .none,
        .overlay_entry => |row| if (layout.transcript_area.containsRow(row))
            .{ .overlay_entry = row }
        else
            .none,
        .none => .none,
    };
}
