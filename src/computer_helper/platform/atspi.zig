//! AT-SPI2 client. Native references are unique D-Bus owner/object-path pairs;
//! each retained tree owns its references in a bounded, independently freed arena.
const std = @import("std");
const protocol = @import("computer_protocol");
const dbus = @import("dbus.zig");
const Control = @import("../control.zig").Control;
const accessible = "org.a11y.atspi.Accessible";
const component = "org.a11y.atspi.Component";
const action_interface = "org.a11y.atspi.Action";
const editable = "org.a11y.atspi.EditableText";
const value_interface = "org.a11y.atspi.Value";
const properties = "org.freedesktop.DBus.Properties";
const root_path = "/org/a11y/atspi/accessible/root";
const Ref = struct { bus: []const u8, path: []const u8 };
const Handle = struct { ref: Ref, press: bool, edit: bool, value: bool, focus: bool };
const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    id: u32,
    window: u64,
    pid: u32,
    root: Ref,
    handles: []const Handle,
};

pub const Session = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    address: []const u8,
    bus: ?dbus.Client = null,
    /// Borrowed from Backend; refreshed on every trusted hello.
    protected_pids: []const u32 = &.{},
    snapshots: std.ArrayList(Snapshot) = .empty,
    serial: u32 = 0,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, address: []const u8) !Session {
        return .{ .alloc = alloc, .io = io, .address = try alloc.dupe(u8, address) };
    }

    pub fn deinit(self: *Session) void {
        for (self.snapshots.items) |*snapshot| snapshot.arena.deinit();
        self.snapshots.deinit(self.alloc);
        if (self.bus) |*bus| bus.deinit();
        self.alloc.free(self.address);
    }

    pub fn connect(self: *Session, control: *const Control) !void {
        try control.check();
        if (self.bus != null) {
            var reply = self.call(.{ .bus = "org.a11y.atspi.Registry", .path = root_path }, accessible, "GetChildren", "", &.{}, control) catch |err| {
                self.bus.?.deinit();
                self.bus = null;
                for (self.snapshots.items) |*snapshot| snapshot.arena.deinit();
                self.snapshots.clearRetainingCapacity();
                return err;
            };
            reply.deinit();
            return;
        }
        var session = try dbus.Client.connect(self.alloc, self.io, self.address, control.deadline);
        defer session.deinit();
        var address = try session.call(self.alloc, "org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress", "", &.{}, control.deadline);
        defer address.deinit();
        var decoder = dbus.Decoder.init(address.body);
        self.bus = try dbus.Client.connect(self.alloc, self.io, try decoder.readString(), control.deadline);
        errdefer {
            self.bus.?.deinit();
            self.bus = null;
        }
        // Force registry activation before advertising a usable accessibility bus.
        var reply = try self.call(.{ .bus = "org.a11y.atspi.Registry", .path = root_path }, accessible, "GetChildren", "", &.{}, control);
        reply.deinit();
    }

    fn call(self: *Session, ref: Ref, interface: []const u8, member: []const u8, signature: []const u8, body: []const u8, control: *const Control) !dbus.Reply {
        try control.check();
        // Wire replies are scratch storage, never retained in snapshot arenas.
        return self.bus.?.call(self.alloc, ref.bus, ref.path, interface, member, signature, body, control.deadline) catch |err| switch (err) {
            error.AccessDenied => error.PermissionDenied,
            else => return err,
        };
    }

    fn property(self: *Session, alloc: std.mem.Allocator, ref: Ref, interface: []const u8, name: []const u8, control: *const Control) !dbus.Reply {
        var encoder = dbus.Encoder.init(alloc);
        defer encoder.deinit();
        try encoder.writeString(interface);
        try encoder.writeString(name);
        return self.call(ref, properties, "Get", "ss", encoder.bytes(), control);
    }

    fn stringProperty(self: *Session, alloc: std.mem.Allocator, ref: Ref, interface: []const u8, name: []const u8, control: *const Control) ![]const u8 {
        var reply = try self.property(alloc, ref, interface, name, control);
        defer reply.deinit();
        var decoder = dbus.Decoder.init(reply.body);
        if (!std.mem.eql(u8, try decoder.readSignature(), "s")) return error.InvalidDBus;
        return text(alloc, try decoder.readString());
    }

    fn children(self: *Session, alloc: std.mem.Allocator, ref: Ref, limit: u32, control: *const Control) ![]const Ref {
        var reply = try self.call(ref, accessible, "GetChildren", "", &.{}, control);
        defer reply.deinit();
        var decoder = dbus.Decoder.init(reply.body);
        var array = try decoder.readArray(8);
        var refs: std.ArrayList(Ref) = .empty;
        while (array.remaining() != 0) {
            if (refs.items.len >= limit) break;
            try array.alignTo(8);
            const bus = try array.readString();
            const path = try array.readObjectPath();
            if (std.mem.eql(u8, path, "/org/a11y/atspi/null")) continue;
            try refs.append(alloc, .{ .bus = try alloc.dupe(u8, if (bus.len == 0) ref.bus else bus), .path = try alloc.dupe(u8, path) });
        }
        return refs.toOwnedSlice(alloc);
    }

    fn processId(self: *Session, alloc: std.mem.Allocator, bus: []const u8, control: *const Control) !u32 {
        var encoder = dbus.Encoder.init(alloc);
        defer encoder.deinit();
        try encoder.writeString(bus);
        var reply = try self.call(.{ .bus = "org.freedesktop.DBus", .path = "/org/freedesktop/DBus" }, "org.freedesktop.DBus", "GetConnectionUnixProcessID", "s", encoder.bytes(), control);
        defer reply.deinit();
        var decoder = dbus.Decoder.init(reply.body);
        return decoder.readU32();
    }

    fn extents(self: *Session, alloc: std.mem.Allocator, ref: Ref, control: *const Control) !?protocol.Rect {
        var encoder = dbus.Encoder.init(alloc);
        defer encoder.deinit();
        try encoder.writeU32(0); // ATSPI_COORD_TYPE_SCREEN.
        var reply = try self.call(ref, component, "GetExtents", "u", encoder.bytes(), control);
        defer reply.deinit();
        var decoder = dbus.Decoder.init(reply.body);
        try decoder.alignTo(8);
        const x = try decoder.readI32();
        const y = try decoder.readI32();
        const width = try decoder.readI32();
        const height = try decoder.readI32();
        if (width <= 0 or height <= 0 or x == std.math.minInt(i32) or y == std.math.minInt(i32)) return null;
        return .{ .x = x, .y = y, .width = @intCast(width), .height = @intCast(height) };
    }

    fn frameRoot(self: *Session, alloc: std.mem.Allocator, window: protocol.Window, child_limit: u32, control: *const Control) !Ref {
        const pid = window.pid orelse return error.Unsupported;
        const applications = try self.children(alloc, .{ .bus = "org.a11y.atspi.Registry", .path = root_path }, child_limit, control);
        var best: ?Ref = null;
        var score: u8 = 0;
        var ambiguous = false;
        for (applications) |app| {
            if ((self.processId(alloc, app.bus, control) catch |err| switch (err) {
                error.Timeout, error.Cancelled => return err,
                else => continue,
            }) != pid) continue;
            for (try self.children(alloc, app, child_limit, control)) |frame| {
                const name = try self.stringProperty(alloc, frame, accessible, "Name", control);
                const rect = try self.extents(alloc, frame, control) orelse continue;
                const title_match = std.mem.eql(u8, name, window.title);
                const bounds_match = std.meta.eql(rect, window.frame);
                if (!title_match and !bounds_match) continue;
                // Geometry disambiguates multiple frames with identical titles.
                const candidate: u8 = @as(u8, if (title_match) 1 else 0) + @as(u8, if (bounds_match) 2 else 0);
                if (candidate > score) {
                    best = frame;
                    score = candidate;
                    ambiguous = false;
                } else if (candidate == score) ambiguous = true;
            }
        }
        return if (ambiguous) error.Unsupported else best orelse error.Unsupported;
    }

    fn state(self: *Session, ref: Ref, control: *const Control) !u64 {
        var reply = try self.call(ref, accessible, "GetState", "", &.{}, control);
        defer reply.deinit();
        var decoder = dbus.Decoder.init(reply.body);
        var array = try decoder.readArray(4);
        const low = try array.readU32();
        const high = if (array.remaining() >= 4) try array.readU32() else 0;
        const bits = @as(u64, high) << 32 | low;
        if (hasState(bits, 6)) return error.NoSuchElement; // DEFUNCT.
        return bits;
    }

    fn describe(self: *Session, alloc: std.mem.Allocator, ref: Ref, index: u32, parent: ?u32, depth: u32, control: *const Control) !struct { node: protocol.Node, handle: Handle } {
        var role_reply = try self.call(ref, accessible, "GetRole", "", &.{}, control);
        defer role_reply.deinit();
        var role_decoder = dbus.Decoder.init(role_reply.body);
        const role = try role_decoder.readU32();
        const bits = try self.state(ref, control);
        var handle: Handle = .{ .ref = ref, .press = false, .edit = false, .value = false, .focus = false };
        var interfaces = try self.call(ref, accessible, "GetInterfaces", "", &.{}, control);
        defer interfaces.deinit();
        var decoder = dbus.Decoder.init(interfaces.body);
        var array = try decoder.readArray(4);
        var is_component = false;
        var is_text = false;
        var is_action = false;
        var is_value = false;
        while (array.remaining() != 0) {
            const interface = try array.readString();
            if (std.mem.eql(u8, interface, component)) is_component = true;
            if (std.mem.eql(u8, interface, action_interface)) is_action = true;
            if (std.mem.eql(u8, interface, editable)) handle.edit = hasState(bits, 7);
            if (std.mem.eql(u8, interface, value_interface)) is_value = true;
            if (std.mem.eql(u8, interface, "org.a11y.atspi.Text")) is_text = true;
        }
        handle.value = is_value and writableNumericRole(role);
        handle.focus = is_component and hasState(bits, 11);
        if (is_action) {
            var reply = try self.call(ref, action_interface, "GetActions", "", &.{}, control);
            defer reply.deinit();
            var actions_decoder = dbus.Decoder.init(reply.body);
            var actions_array = try actions_decoder.readArray(8);
            handle.press = actions_array.remaining() != 0;
        }
        var actions: std.ArrayList([]const u8) = .empty;
        if (handle.press) try actions.append(alloc, "press");
        if (handle.edit or handle.value) try actions.append(alloc, "set_value");
        if (handle.focus) try actions.append(alloc, "focus");
        var value: ?[]const u8 = null;
        if (is_text and role != 40) { // Never expose password contents.
            var encoder = dbus.Encoder.init(alloc);
            defer encoder.deinit();
            try encoder.writeI32(0);
            try encoder.writeI32(@intCast(protocol.max_text_bytes));
            var reply = try self.call(ref, "org.a11y.atspi.Text", "GetText", "ii", encoder.bytes(), control);
            defer reply.deinit();
            var text_decoder = dbus.Decoder.init(reply.body);
            value = try text(alloc, try text_decoder.readString());
        } else if (is_value) {
            var reply = try self.property(alloc, ref, value_interface, "CurrentValue", control);
            defer reply.deinit();
            var value_decoder = dbus.Decoder.init(reply.body);
            if (!std.mem.eql(u8, try value_decoder.readSignature(), "d")) return error.InvalidDBus;
            value = try std.fmt.allocPrint(alloc, "{d}", .{@as(f64, @bitCast(try value_decoder.readU64()))});
        }
        const role_name = normalizedRole(role) orelse blk: {
            var reply = try self.call(ref, accessible, "GetRoleName", "", &.{}, control);
            defer reply.deinit();
            var role_name_decoder = dbus.Decoder.init(reply.body);
            const name = try text(alloc, try role_name_decoder.readString());
            for (@constCast(name)) |*char| char.* = if (char.* == ' ' or char.* == '-') '_' else std.ascii.toLower(char.*);
            break :blk name;
        };
        return .{ .node = .{ .index = index, .parent = parent, .depth = depth, .role = role_name, .name = try self.stringProperty(alloc, ref, accessible, "Name", control), .value = value, .frame = if (is_component) try self.extents(alloc, ref, control) else null, .actions = try actions.toOwnedSlice(alloc), .focused = hasState(bits, 12), .enabled = hasState(bits, 8) }, .handle = handle };
    }

    pub fn nextSnapshot(self: *Session) !u32 {
        if (self.serial == std.math.maxInt(u32)) return error.Unsupported;
        self.serial += 1;
        return self.serial;
    }

    pub fn tree(self: *Session, alloc: std.mem.Allocator, window: protocol.Window, args: protocol.Tree, control: *const Control) !protocol.TreeResult {
        try self.connect(control);
        // Invalidate at request admission, even if the new observation fails.
        var i: usize = 0;
        while (i < self.snapshots.items.len) {
            if (self.snapshots.items[i].window == window.id) {
                var old = self.snapshots.orderedRemove(i);
                old.arena.deinit();
            } else i += 1;
        }
        const snapshot = try self.nextSnapshot();
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();
        const owned = arena.allocator();
        const root = try self.frameRoot(owned, window, if (args.max_nodes == std.math.maxInt(u32)) args.max_nodes else protocol.max_tree_nodes, control);
        var nodes: std.ArrayList(protocol.Node) = .empty;
        var handles: std.ArrayList(Handle) = .empty;
        var truncated = false;
        try self.walk(owned, root, null, 0, args, &nodes, &handles, &truncated, control);
        const result_nodes = try filterNodes(alloc, nodes.items, args.query);
        if (self.snapshots.items.len == 32) {
            var old = self.snapshots.orderedRemove(0);
            old.arena.deinit();
        }
        try self.snapshots.append(self.alloc, .{ .arena = arena, .id = snapshot, .window = window.id, .pid = window.pid.?, .root = root, .handles = handles.items });
        return .{ .snapshot = snapshot, .window = window.id, .nodes = result_nodes, .truncated = truncated };
    }

    fn walk(self: *Session, alloc: std.mem.Allocator, ref: Ref, parent: ?u32, depth: u32, args: protocol.Tree, nodes: *std.ArrayList(protocol.Node), handles: *std.ArrayList(Handle), truncated: *bool, control: *const Control) anyerror!void {
        try control.check();
        const node_limit = if (args.max_nodes == std.math.maxInt(u32)) args.max_nodes else @min(args.max_nodes, protocol.max_tree_nodes);
        const depth_limit = if (args.max_depth == std.math.maxInt(u32)) args.max_depth else @min(args.max_depth, 128);
        if (nodes.items.len >= node_limit) {
            truncated.* = true;
            return;
        }
        // AT-SPI permits embedded references; reject cycles in malformed trees.
        for (handles.items) |handle| if (sameRef(handle.ref, ref)) return;
        const root_bus = if (handles.items.len == 0) ref.bus else handles.items[0].ref.bus;
        try self.checkEmbeddedOwner(ref, root_bus, control);
        const index: u32 = @intCast(nodes.items.len);
        const described = try self.describe(alloc, ref, index, parent, depth, control);
        try nodes.append(alloc, described.node);
        try handles.append(alloc, described.handle);
        const children_refs = try self.children(alloc, ref, node_limit, control);
        if (depth >= depth_limit) {
            if (children_refs.len != 0) truncated.* = true;
            return;
        }
        for (children_refs) |child| {
            if (nodes.items.len >= node_limit) {
                truncated.* = true;
                break;
            }
            try self.walk(alloc, child, index, depth + 1, args, nodes, handles, truncated, control);
        }
    }

    const Target = struct { window: u64, pid: u32, frame: ?protocol.Rect };

    fn find(self: *Session, args: protocol.ElementAction) !struct { snapshot: *Snapshot, handle: Handle } {
        for (self.snapshots.items) |*snapshot| {
            if (snapshot.id != args.snapshot) continue;
            if (args.index >= snapshot.handles.len) return error.NoSuchElement;
            return .{ .snapshot = snapshot, .handle = snapshot.handles[args.index] };
        }
        return error.StaleSnapshot;
    }

    fn checkEmbeddedOwner(self: *Session, ref: Ref, root_bus: []const u8, control: *const Control) !void {
        if (std.mem.eql(u8, ref.bus, root_bus) or self.protected_pids.len == 0) return;
        const pid = self.processId(self.alloc, ref.bus, control) catch |err| switch (err) {
            error.Unsupported => return error.NoSuchElement,
            else => return err,
        };
        for (self.protected_pids) |protected| if (pid == protected) return error.ProtectedTarget;
    }

    pub fn snapshotWindow(self: *Session, args: protocol.ElementAction) !u64 {
        return (try self.find(args)).snapshot.window;
    }

    pub fn target(self: *Session, args: protocol.ElementAction, control: *const Control) !Target {
        const found = try self.find(args);
        try self.checkEmbeddedOwner(found.handle.ref, found.snapshot.root.bus, control);
        const bits = self.state(found.handle.ref, control) catch |err| switch (err) {
            error.Unsupported => return error.NoSuchElement,
            else => return err,
        };
        if (args.kind == .locate and (!hasState(bits, 25) or !hasState(bits, 30))) return error.ElementNotVisible;
        // Revalidate ancestry: a live object can have moved to a different frame.
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const alloc = arena.allocator();
        var ref = found.handle.ref;
        var reaches_root = false;
        for (0..129) |_| {
            try self.checkEmbeddedOwner(ref, found.snapshot.root.bus, control);
            if (sameRef(ref, found.snapshot.root)) {
                reaches_root = true;
                break;
            }
            var reply = self.property(alloc, ref, accessible, "Parent", control) catch |err| switch (err) {
                error.Unsupported => return error.NoSuchElement,
                else => return err,
            };
            defer reply.deinit();
            var decoder = dbus.Decoder.init(reply.body);
            if (!std.mem.eql(u8, try decoder.readSignature(), "(so)")) return error.InvalidDBus;
            try decoder.alignTo(8);
            const bus = try decoder.readString();
            const path = try decoder.readObjectPath();
            if (std.mem.eql(u8, path, "/org/a11y/atspi/null")) break;
            ref = .{ .bus = try alloc.dupe(u8, if (bus.len == 0) ref.bus else bus), .path = try alloc.dupe(u8, path) };
        }
        if (!reaches_root) return error.NoSuchElement;
        const frame = if (args.kind == .press or args.kind == .locate) self.extents(self.alloc, found.handle.ref, control) catch |err| switch (err) {
            error.Unsupported => if (args.kind == .locate) return error.ElementNotVisible else return err,
            else => return err,
        } else null;
        return .{ .window = found.snapshot.window, .pid = found.snapshot.pid, .frame = frame };
    }

    pub fn act(self: *Session, args: protocol.ElementAction, control: *const Control) !void {
        const found = try self.find(args);
        const handle = found.handle;
        const bits = try self.state(handle.ref, control);
        if (!hasState(bits, 8)) return error.Unsupported;
        var encoder = dbus.Encoder.init(self.alloc);
        defer encoder.deinit();
        var interface: []const u8 = undefined;
        var member: []const u8 = undefined;
        var signature: []const u8 = undefined;
        switch (args.kind) {
            .locate => unreachable, // The X11 backend returns the revalidated frame without input.
            .press => {
                if (!handle.press) return error.Unsupported;
                interface = action_interface;
                member = "DoAction";
                signature = "i";
                try encoder.writeI32(0);
            },
            .focus => {
                if (!handle.focus) return error.Unsupported;
                interface = component;
                member = "GrabFocus";
                signature = "";
            },
            .set_value => {
                const value = args.value orelse return error.BadRequest;
                if (handle.edit and hasState(bits, 7)) {
                    interface = editable;
                    member = "SetTextContents";
                    signature = "s";
                    try encoder.writeString(value);
                } else if (handle.value) {
                    const numeric = std.fmt.parseFloat(f64, value) catch return error.BadRequest;
                    if (!std.math.isFinite(numeric)) return error.BadRequest;
                    interface = properties;
                    member = "Set";
                    signature = "ssv";
                    try encoder.writeString(value_interface);
                    try encoder.writeString("CurrentValue");
                    try encoder.writeSignature("d");
                    try encoder.writeU64(@bitCast(numeric));
                } else return error.Unsupported;
            },
        }
        var reply = try self.call(handle.ref, interface, member, signature, encoder.bytes(), control);
        defer reply.deinit();
        if (std.mem.eql(u8, reply.signature, "b")) {
            var decoder = dbus.Decoder.init(reply.body);
            if (try decoder.readU32() == 0) return if (args.kind == .focus) error.FocusFailed else error.Unsupported;
        }
        if (args.kind == .set_value and handle.value and !handle.edit) {
            var current = try self.property(self.alloc, handle.ref, value_interface, "CurrentValue", control);
            defer current.deinit();
            var decoder = dbus.Decoder.init(current.body);
            if (!std.mem.eql(u8, try decoder.readSignature(), "d")) return error.InvalidDBus;
            const actual: f64 = @bitCast(try decoder.readU64());
            const requested = std.fmt.parseFloat(f64, args.value.?) catch return error.BadRequest;
            if (actual != requested) return error.Unsupported;
        }
    }
};

fn writableNumericRole(role: u32) bool {
    // AT-SPI Value is also exposed by read-only progress/level indicators.
    return switch (role) {
        15, 48, 51, 52 => true,
        else => false,
    };
}

fn sameRef(a: Ref, b: Ref) bool {
    return std.mem.eql(u8, a.bus, b.bus) and std.mem.eql(u8, a.path, b.path);
}
fn hasState(bits: u64, index: u6) bool {
    return bits & (@as(u64, 1) << index) != 0;
}
fn text(alloc: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var length = @min(bytes.len, protocol.max_text_bytes);
    while (length != 0 and !std.unicode.utf8ValidateSlice(bytes[0..length])) length -= 1;
    return alloc.dupe(u8, bytes[0..length]);
}
fn normalizedRole(role: u32) ?[]const u8 {
    return switch (role) {
        2 => "alert",
        7 => "check_box",
        8, 35, 45 => "menu_item",
        11 => "combo_box",
        16 => "dialog",
        23, 28, 69 => "window",
        29, 73 => "static_text",
        31 => "list",
        32, 91 => "list_item",
        33, 41 => "menu",
        34 => "menu_bar",
        37 => "tab",
        38 => "tab_group",
        20, 30, 36, 39, 46, 49, 68, 85, 86, 87 => "group",
        40, 61, 79 => "text_field",
        43 => "button",
        44 => "radio_button",
        48 => "scroll_bar",
        51 => "slider",
        52 => "spin_button",
        55, 66 => "table",
        56 => "cell",
        62 => "toggle_button",
        65 => "tree",
        88 => "link",
        else => null,
    };
}
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |offset| if (std.ascii.eqlIgnoreCase(haystack[offset..][0..needle.len], needle)) return true;
    return false;
}
fn filterNodes(alloc: std.mem.Allocator, nodes: []const protocol.Node, query: ?[]const u8) ![]const protocol.Node {
    const keep = try alloc.alloc(bool, nodes.len);
    defer alloc.free(keep);
    @memset(keep, query == null or query.?.len == 0);
    if (query) |needle| {
        for (nodes, 0..) |node, index| {
            if (!containsIgnoreCase(node.role, needle) and !containsIgnoreCase(node.name, needle) and !containsIgnoreCase(node.value orelse "", needle)) continue;
            keep[index] = true;
            var parent = node.parent;
            while (parent) |p| {
                keep[p] = true;
                parent = nodes[p].parent;
            }
        }
    }
    var result: std.ArrayList(protocol.Node) = .empty;
    for (nodes, keep) |node, retained| {
        if (!retained) continue;
        var copy = node;
        copy.name = try alloc.dupe(u8, node.name);
        copy.role = try alloc.dupe(u8, node.role);
        copy.value = if (node.value) |value| try alloc.dupe(u8, value) else null;
        const actions = try alloc.alloc([]const u8, node.actions.len);
        for (node.actions, actions) |action, *out| out.* = try alloc.dupe(u8, action);
        copy.actions = actions;
        try result.append(alloc, copy);
    }
    return result.toOwnedSlice(alloc);
}

test "AT-SPI query retains ancestor element indices" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const nodes = [_]protocol.Node{
        .{ .index = 0, .parent = null, .depth = 0, .role = "window", .name = "Fixture" },
        .{ .index = 1, .parent = 0, .depth = 1, .role = "group" },
        .{ .index = 2, .parent = 1, .depth = 2, .role = "button", .name = "Apply" },
        .{ .index = 3, .parent = 1, .depth = 2, .role = "text_field", .name = "Entry" },
    };
    const filtered = try filterNodes(arena.allocator(), &nodes, "APPLY");
    try std.testing.expectEqual(@as(usize, 3), filtered.len);
    try std.testing.expectEqual(@as(u32, 2), filtered[2].index);
    try std.testing.expectEqual(@as(?u32, 1), filtered[2].parent);
}

test "AT-SPI snapshot tokens reject missing snapshots and element indices" {
    var session = try Session.init(std.testing.allocator, std.testing.io, "unix:path=/nonexistent");
    defer session.deinit();
    try std.testing.expectError(error.StaleSnapshot, session.find(.{ .snapshot = 1, .index = 0, .kind = .press }));
    try session.snapshots.append(std.testing.allocator, .{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .id = 2,
        .window = 42,
        .pid = 99,
        .root = .{ .bus = ":1.2", .path = root_path },
        .handles = &.{},
    });
    try std.testing.expectError(error.StaleSnapshot, session.find(.{ .snapshot = 1, .index = 0, .kind = .press }));
    try std.testing.expectError(error.NoSuchElement, session.find(.{ .snapshot = 2, .index = 0, .kind = .press }));
}
