//! Visual domain: Scene IR schema and patching, immutable data snapshots
//! and their query engine, the pure-Zig rasterizer and terminal image
//! encoders, and the per-session `VisualStore`. Free of UI, client, and
//! daemon imports; scripted visuals reach the sandbox through
//! `store.SandboxRunner`.

const std = @import("std");

pub const schema = @import("schema.zig");
pub const snapshot = @import("snapshot.zig");
pub const raster = @import("raster.zig");
pub const svg = @import("svg.zig");
pub const math = @import("math.zig");
pub const stream_parser = @import("stream_parser.zig");
pub const inline_stream = @import("inline_stream.zig");
pub const store = @import("store.zig");
pub const sandbox = @import("sandbox.zig");

pub const VisualStore = store.VisualStore;
pub const VisualRecord = store.VisualRecord;
pub const SandboxRunner = store.SandboxRunner;
pub const DataSnapshot = snapshot.DataSnapshot;
pub const SnapshotSet = snapshot.SnapshotSet;
pub const QueryRequest = snapshot.QueryRequest;
pub const Framebuffer = raster.Framebuffer;

test {
    _ = schema;
    _ = snapshot;
    _ = raster;
    _ = svg;
    _ = math;
    _ = stream_parser;
    _ = inline_stream;
    _ = store;
    _ = sandbox;
}

const testing = std.testing;

test "visual root wires a snapshot-backed chart from create to Kitty raster" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var visuals: VisualStore = .init(gpa, null);
    defer visuals.deinit();
    const data = try DataSnapshot.parse(gpa, .csv, "day,count\nmon,3\ntue,5\nwed,2\n");
    const scene = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"type":"chart","id":"c","kind":"line","title":"Counts","series":[{"name":"count","points":[{"x":1,"y":3},{"x":2,"y":5},{"x":3,"y":2}]}]}
    , .{});
    const created = try visuals.create(.{ .visual_id = "counts", .title = "Counts", .scene = scene, .sources = &.{.{ .alias = "days", .snapshot = data }} });
    try testing.expect(created == .ok);

    const rec = visuals.get("counts").?;
    const top = try rec.snapshots.queryJsonSource(gpa, "days", "{\"sort_by\":\"count\",\"sort_desc\":true,\"limit\":1}");
    defer gpa.free(top);
    try testing.expect(std.mem.find(u8, top, "\"rows\":[{\"day\":\"tue\",\"count\":\"5\"}]") != null);

    const kitty = try visuals.raster(gpa, "counts", .{ .node_id = "c", .width_px = 96, .height_px = 64, .encoding = .kitty, .image_id = 7 });
    defer gpa.free(kitty);
    try testing.expect(std.mem.startsWith(u8, kitty, "\x1b_Ga=T,f=100,q=2,i=7,"));
    try testing.expect(std.mem.endsWith(u8, kitty, "\x1b\\"));
    const sixel = try visuals.raster(gpa, "counts", .{ .node_id = "c", .width_px = 96, .height_px = 64, .encoding = .sixel });
    defer gpa.free(sixel);
    try testing.expect(std.mem.startsWith(u8, sixel, "\x1bP"));
}
