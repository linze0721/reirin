//! Request-bounded UI Automation on the backend's MTA thread. Native references
//! belong to the snapshot cache, never to the request arena.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("computer_protocol");
const Control = @import("../control.zig").Control;
const abi = @import("windows_uia_abi.zig");
const Allocator = std.mem.Allocator;

const Snapshot = struct {
    id: u32,
    window: u64,
    elements: []*abi.Element,
};

pub const Automation = struct {
    alloc: Allocator,
    initialized: bool = false,
    client: ?*abi.Automation = null,
    client2: ?*abi.Automation2 = null,
    walker: ?*abi.Walker = null,
    cache_request: ?*abi.CacheRequest = null,
    snapshots: [32]?Snapshot = @splat(null),
    serial: u32 = 0,
    provider_timeout_ms: ?u32 = null,
    virtual_desktop: bool = false,

    pub fn init(alloc: Allocator) Automation {
        // Backend.init/execute/deinit run on the same worker thread.
        return .{ .alloc = alloc, .initialized = if (comptime builtin.os.tag == .windows) abi.CoInitializeEx(null, 0) >= 0 else false };
    }

    pub fn deinit(self: *Automation) void {
        for (&self.snapshots) |*slot| self.evict(slot);
        if (self.walker) |object| release(object);
        if (self.cache_request) |object| release(object);
        if (self.client2) |object| release(object);
        if (self.client) |object| release(object);
        if (comptime builtin.os.tag == .windows) {
            if (self.initialized) abi.CoUninitialize();
        }
    }

    pub fn available(self: *Automation, control: *const Control) !bool {
        try control.check();
        if (!self.initialized) return false;
        if (self.client != null) return true;
        // Existing COM references can be supplied at the native boundary in
        // platform-independent tests; only Windows can create real providers.
        if (comptime builtin.os.tag != .windows) return false;
        var raw: ?*anyopaque = null;
        if (abi.CoCreateInstance(&abi.clsid_automation, null, 1, &abi.iid_automation, &raw) < 0) return false;
        var client: *abi.Automation = @ptrCast(@alignCast(raw.?));
        errdefer release(client);
        var extended: ?*anyopaque = null;
        const unknown: *abi.Unknown = @ptrCast(client);
        if (unknown.vtable.query_interface(unknown, &abi.iid_automation2, &extended) < 0) {
            // The original coclass can expose only IUIAutomation on modern OSes;
            // CUIAutomation8 exposes the timeout-capable implementation.
            release(client);
            raw = null;
            if (abi.CoCreateInstance(&abi.clsid_automation8, null, 1, &abi.iid_automation, &raw) < 0) return false;
            client = @ptrCast(@alignCast(raw.?));
            const newer: *abi.Unknown = @ptrCast(client);
            if (newer.vtable.query_interface(newer, &abi.iid_automation2, &extended) < 0) {
                release(client);
                return false; // Never advertise unbounded provider calls.
            }
        }
        self.client2 = @ptrCast(@alignCast(extended.?));
        errdefer {
            release(self.client2.?);
            self.client2 = null;
        }
        try self.before(control);
        var walker: ?*abi.Walker = null;
        errdefer if (walker) |object| release(object);
        try result(control, client.vtable.control_view_walker(client, &walker));
        var cache: ?*abi.CacheRequest = null;
        errdefer if (cache) |object| release(object);
        try self.before(control);
        try result(control, client.vtable.create_cache_request(client, &cache));
        const request = cache orelse return error.Unsupported;
        // Batch each element's observation into its navigation call. Caching a
        // whole subtree would bypass the node/depth budgets and PID pruning.
        try result(control, request.vtable.tree_scope(request, 1)); // TreeScope_Element
        try result(control, request.vtable.element_mode(request, 1)); // AutomationElementMode_Full: actions remain live.
        for ([_]i32{
            30002, // ProcessId
            30003, // ControlType
            30005, // Name
            30008, // HasKeyboardFocus
            30009, // IsKeyboardFocusable
            30010, // IsEnabled
            30019, // IsPassword
            30001, // BoundingRectangle
            30045, // ValueValue
            30046, // ValueIsReadOnly
        }) |property| try result(control, request.vtable.add_property(request, property));
        for ([_]i32{ 10000, 10002 }) |kind| try result(control, request.vtable.add_pattern(request, kind));
        self.walker = walker orelse return error.Unsupported;
        self.cache_request = request;
        self.client = client;
        return true;
    }

    fn before(self: *Automation, control: *const Control) !void {
        try control.check();
        const remaining = control.deadline.nanoseconds - std.Io.Timestamp.now(control.io, .awake).nanoseconds;
        if (remaining < std.time.ns_per_ms) return error.Timeout;
        const ms: u32 = @intCast(@min(@as(i96, self.provider_timeout_ms orelse std.math.maxInt(u32)), @divTrunc(remaining, std.time.ns_per_ms)));
        const client = self.client2.?;
        try result(control, client.vtable.connection_timeout(client, ms));
        try result(control, client.vtable.transaction_timeout(client, ms));
    }

    fn evict(self: *Automation, slot: *?Snapshot) void {
        if (slot.*) |snapshot| {
            for (snapshot.elements) |element| release(element);
            self.alloc.free(snapshot.elements);
            slot.* = null;
        }
    }

    fn begin(self: *Automation, window_id: u64) !u32 {
        for (&self.snapshots) |*slot| if (slot.* != null and slot.*.?.window == window_id) self.evict(slot);
        return self.nextSnapshot();
    }

    pub fn nextSnapshot(self: *Automation) !u32 {
        if (self.serial == std.math.maxInt(u32)) return error.Internal;
        self.serial += 1;
        return self.serial;
    }

    fn retain(self: *Automation, snapshot: Snapshot) void {
        const slot = evictionSlot(&self.snapshots);
        self.evict(&self.snapshots[slot]);
        self.snapshots[slot] = snapshot;
    }

    pub fn window(self: *Automation, snapshot: u32) !u64 {
        for (self.snapshots) |slot| if (slot) |entry| {
            if (entry.id == snapshot) return entry.window;
        };
        return error.StaleSnapshot;
    }

    pub fn tree(self: *Automation, alloc: Allocator, args: protocol.Tree, handle: abi.Handle, protected_pids: []const u32, control: *const Control) !protocol.TreeResult {
        if (args.max_nodes == 0 or (args.max_nodes != std.math.maxInt(u32) and args.max_nodes > protocol.max_tree_nodes) or (args.max_depth != std.math.maxInt(u32) and args.max_depth > 100)) return error.BadRequest;
        const work_control = control.observation(8_000);
        // Navigation can cross a process boundary; properties/patterns are
        // bulk-fetched with it. Never let a slow provider consume the deadline.
        self.provider_timeout_ms = 250;
        defer self.provider_timeout_ms = null;
        const id = try self.begin(args.window);
        var state: Traversal = .{ .automation = self, .alloc = alloc, .protected_pids = protected_pids, .control = &work_control, .limit = args.max_nodes, .depth_limit = args.max_depth };
        defer state.nodes.deinit(alloc);
        defer state.elements.deinit(self.alloc);
        errdefer for (state.elements.items) |element| release(element);
        var timed_out = false;
        state.observe(handle) catch |err| switch (err) {
            error.Timeout => {
                // Keep only fully inspected nodes and their retained handles.
                // Cancellation and security/provider errors remain strict.
                try control.check();
                state.truncated = true;
                timed_out = true;
            },
            else => return err,
        };
        const nodes = try filter(alloc, state.nodes.items, args.query, control);
        try control.check();
        const elements = try state.elements.toOwnedSlice(self.alloc);
        self.retain(.{ .id = id, .window = args.window, .elements = elements });
        return .{
            .snapshot = id,
            .window = args.window,
            .nodes = nodes,
            .truncated = state.truncated,
            .note = if (timed_out) "Windows accessibility observation reached its time budget; this partial tree may omit controls. Use the screenshot or request a narrower tree." else null,
        };
    }

    pub fn act(self: *Automation, args: protocol.ElementAction, handle: abi.Handle, protected_pids: []const u32, control: *const Control) !?protocol.Rect {
        var element: ?*abi.Element = null;
        for (self.snapshots) |slot| if (slot) |entry| {
            if (entry.id == args.snapshot) {
                if (args.index >= entry.elements.len) return error.NoSuchElement;
                element = entry.elements[args.index];
                break;
            }
        };
        const target = element orelse return error.StaleSnapshot;
        // A live ancestry walk prevents a retained element that has moved to a
        // different/protected window from inheriting the old window's admission.
        var root: ?*abi.Element = null;
        defer if (root) |object| release(object);
        try self.before(control);
        try result(control, self.client.?.vtable.element_from_handle(self.client.?, handle, &root));
        if (root == null) return error.NoSuchElement;
        var current = target;
        var owned = false;
        defer if (owned) release(current);
        var found = false;
        for (0..256) |_| {
            try self.checkPid(current, protected_pids, control);
            var same: i32 = 0;
            try self.before(control);
            try result(control, self.client.?.vtable.compare_elements(self.client.?, current, root.?, &same));
            if (same != 0) {
                found = true;
                break;
            }
            var parent: ?*abi.Element = null;
            errdefer if (parent) |object| release(object);
            try self.before(control);
            try result(control, self.walker.?.vtable.parent(self.walker.?, current, &parent));
            if (owned) release(current);
            owned = false;
            current = parent orelse return error.NoSuchElement;
            owned = true;
        }
        if (!found) return error.NoSuchElement;
        if (args.kind == .locate) {
            var bounds: abi.Rect = undefined;
            var offscreen: i32 = 0;
            try self.before(control);
            try result(control, target.vtable.offscreen(target, &offscreen));
            try self.before(control);
            try result(control, target.vtable.bounds(target, &bounds));
            return try visibleRectangle(bounds, offscreen != 0);
        }
        if (self.virtual_desktop) {
            var framework: ?[*]u16 = null;
            defer if (comptime builtin.os.tag == .windows) {
                if (framework) |text| abi.SysFreeString(text);
            };
            try self.before(control);
            try result(control, target.vtable.framework_id(target, &framework));
            const name = if (framework) |text| try std.unicode.utf16LeToUtf8Alloc(self.alloc, text[0..abi.SysStringLen(text)]) else try self.alloc.dupe(u8, "");
            defer self.alloc.free(name);
            if (!nativeVirtualFramework(name)) return error.LegacyProviderUnsupported;
        }
        var enabled: i32 = 0;
        try self.before(control);
        try result(control, target.vtable.enabled(target, &enabled));
        if (enabled == 0) return error.PermissionDenied;
        switch (args.kind) {
            .locate => unreachable,
            .focus => {
                var focusable: i32 = 0;
                try self.before(control);
                try result(control, target.vtable.focusable(target, &focusable));
                if (focusable == 0) return error.Unsupported;
                try self.before(control);
                try result(control, target.vtable.set_focus(target));
            },
            .press => {
                const object = try self.pattern(target, 10000, control, false) orelse return error.Unsupported;
                defer release(object);
                const invoke: *abi.Invoke = @ptrCast(object);
                try self.before(control);
                try result(control, invoke.vtable.invoke(invoke));
            },
            .set_value => {
                const text = args.value orelse return error.BadRequest;
                if (std.mem.findScalar(u8, text, 0) != null) return error.BadRequest;
                const object = try self.pattern(target, 10002, control, false) orelse return error.Unsupported;
                defer release(object);
                const value: *abi.Value = @ptrCast(object);
                var readonly: i32 = 0;
                try self.before(control);
                try result(control, value.vtable.readonly(value, &readonly));
                if (readonly != 0) return error.Unsupported;
                const wide = try std.unicode.utf8ToUtf16LeAlloc(self.alloc, text);
                defer self.alloc.free(wide);
                const bstr = abi.SysAllocStringLen(wide.ptr, @intCast(wide.len)) orelse return error.OutOfMemory;
                defer abi.SysFreeString(bstr);
                try self.before(control);
                try result(control, value.vtable.set_value(value, @ptrCast(bstr)));
            },
        }
        return null;
    }

    fn checkPid(self: *Automation, element: *abi.Element, protected_pids: []const u32, control: *const Control) !void {
        var pid: i32 = 0;
        try self.before(control);
        try result(control, element.vtable.process_id(element, &pid));
        if (pid <= 0) return error.NoSuchElement;
        if (std.mem.findScalar(u32, protected_pids, @intCast(pid)) != null) return error.ProtectedTarget;
    }

    fn pattern(self: *Automation, element: *abi.Element, kind: i32, control: *const Control, comptime cached: bool) !?*abi.Unknown {
        var object: ?*abi.Unknown = null;
        defer if (object) |reference| release(reference);
        if (cached) try control.check() else try self.before(control);
        const get = if (cached) element.vtable.get_cached_pattern else element.vtable.get_pattern;
        const hr = get(element, kind, &object);
        try control.check();
        if (@as(u32, @bitCast(hr)) == 0x80040204 or @as(u32, @bitCast(hr)) == 0x80004002) return null;
        try result(control, hr);
        const unknown = object orelse return null;
        const iid: abi.Guid = switch (kind) {
            10000 => .{ .a = 0xfb377fbe, .b = 0x8ea6, .c = 0x46d5, .d = .{ 0x9c, 0x73, 0x64, 0x99, 0x64, 0x2d, 0x30, 0x59 } },
            10002 => .{ .a = 0xa94cd8b1, .b = 0x0844, .c = 0x4cd6, .d = .{ 0x9d, 0x2d, 0x64, 0x05, 0x37, 0xab, 0x39, 0xe9 } },
            else => unreachable,
        };
        var typed: ?*anyopaque = null;
        errdefer if (typed) |reference| release(reference);
        if (cached) try control.check() else try self.before(control);
        try result(control, unknown.vtable.query_interface(unknown, &iid, &typed));
        return if (typed) |reference| @ptrCast(@alignCast(reference)) else null;
    }
};

fn nativeVirtualFramework(name: []const u8) bool {
    // Win32/MSAA proxies can implement patterns through global input injection.
    // Fail closed for unknown frameworks, rather than risking the real desktop.
    return std.ascii.eqlIgnoreCase(name, "Chrome") or std.ascii.eqlIgnoreCase(name, "WPF") or
        std.ascii.eqlIgnoreCase(name, "XAML") or std.ascii.eqlIgnoreCase(name, "Silverlight");
}

test "virtual UIA actions reject legacy and unknown provider frameworks" {
    try std.testing.expect(nativeVirtualFramework("Chrome"));
    try std.testing.expect(!nativeVirtualFramework("Win32"));
    try std.testing.expect(!nativeVirtualFramework(""));
}

const Traversal = struct {
    automation: *Automation,
    alloc: Allocator,
    protected_pids: []const u32,
    control: *const Control,
    nodes: std.ArrayList(protocol.Node) = .empty,
    elements: std.ArrayList(*abi.Element) = .empty,
    limit: u32,
    depth_limit: u32,
    truncated: bool = false,

    fn observe(self: *Traversal, handle: abi.Handle) !void {
        const automation = self.automation;
        if (!try automation.available(self.control)) return error.Unsupported;
        var root: ?*abi.Element = null;
        defer if (root) |object| release(object);
        try automation.before(self.control);
        try result(self.control, automation.client.?.vtable.element_from_handle_cached(automation.client.?, handle, automation.cache_request.?, &root));
        const element = root orelse return error.NoSuchWindow;
        root = null;
        try self.visit(element, null, 0);
    }

    // Consumes the caller's COM reference even on failure.
    fn visit(self: *Traversal, element: *abi.Element, parent: ?u32, depth: u32) anyerror!void {
        var retained = false;
        defer if (!retained) release(element);
        if (self.nodes.items.len >= self.limit) {
            self.truncated = true;
            return;
        }
        const automation = self.automation;
        var pid: i32 = 0;
        try result(self.control, element.vtable.cached_process_id(element, &pid));
        if (pid <= 0) return error.NoSuchElement;
        if (std.mem.findScalar(u32, self.protected_pids, @intCast(pid)) != null) return;
        var kind: i32 = 0;
        var focused: i32 = 0;
        var focusable: i32 = 0;
        var enabled: i32 = 0;
        var password: i32 = 0;
        var bounds: abi.Rect = undefined;
        var name: ?[*]u16 = null;
        defer if (comptime builtin.os.tag == .windows) {
            if (name) |text| abi.SysFreeString(text);
        };
        try result(self.control, element.vtable.cached_control_type(element, &kind));
        try result(self.control, element.vtable.cached_name(element, &name));
        try result(self.control, element.vtable.cached_focused(element, &focused));
        try result(self.control, element.vtable.cached_focusable(element, &focusable));
        try result(self.control, element.vtable.cached_enabled(element, &enabled));
        try result(self.control, element.vtable.cached_password(element, &password));
        try result(self.control, element.vtable.cached_bounds(element, &bounds));
        var actions: std.ArrayList([]const u8) = .empty;
        defer actions.deinit(self.alloc);
        if (enabled != 0 and focusable != 0) try actions.append(self.alloc, "focus");
        if (try automation.pattern(element, 10000, self.control, true)) |object| {
            defer release(object);
            if (enabled != 0) try actions.append(self.alloc, "press");
        }
        var text: ?[]const u8 = null;
        if (try automation.pattern(element, 10002, self.control, true)) |object| {
            defer release(object);
            const value: *abi.Value = @ptrCast(object);
            var readonly: i32 = 0;
            try result(self.control, value.vtable.cached_readonly(value, &readonly));
            if (enabled != 0 and readonly == 0) try actions.append(self.alloc, "set_value");
            // Never expose password values even if a provider mistakenly offers it.
            if (password == 0) {
                var wide: ?[*]u16 = null;
                defer if (comptime builtin.os.tag == .windows) {
                    if (wide) |string| abi.SysFreeString(string);
                };
                try result(self.control, value.vtable.cached_value(value, &wide));
                text = try fromBstr(self.alloc, wide, &self.truncated);
            }
        }
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.alloc, .{
            .index = index,
            .parent = parent,
            .depth = depth,
            .role = role(kind),
            .name = try fromBstr(self.alloc, name, &self.truncated),
            .value = text,
            .frame = rectangle(bounds),
            .actions = try actions.toOwnedSlice(self.alloc),
            .focused = focused != 0,
            .enabled = enabled != 0,
        });
        try self.elements.append(automation.alloc, element);
        retained = true;
        var child: ?*abi.Element = null;
        try automation.before(self.control);
        const first_hr = automation.walker.?.vtable.first_child_cached(automation.walker.?, element, automation.cache_request.?, &child);
        result(self.control, first_hr) catch |err| {
            if (child) |object| release(object);
            return err;
        };
        if (depth >= self.depth_limit) {
            if (child) |object| {
                release(object);
                self.truncated = true;
            }
            return;
        }
        while (child) |object| {
            child = null;
            var next: ?*abi.Element = null;
            var consumed = false;
            defer if (!consumed) release(object);
            errdefer if (next) |pending| release(pending);
            try automation.before(self.control);
            const hr = automation.walker.?.vtable.next_sibling_cached(automation.walker.?, object, automation.cache_request.?, &next);
            try result(self.control, hr);
            consumed = true;
            try self.visit(object, index, depth + 1);
            child = next;
            if (self.nodes.items.len >= self.limit) {
                if (child) |pending| {
                    release(pending);
                    self.truncated = true;
                }
                break;
            }
        }
    }
};

fn release(object: anytype) void {
    const unknown: *abi.Unknown = @ptrCast(@alignCast(object));
    _ = unknown.vtable.release(unknown);
}

fn result(control: *const Control, hr: i32) !void {
    try control.check();
    if (hr >= 0) return;
    return switch (@as(u32, @bitCast(hr))) {
        0x80040201 => error.NoSuchElement,
        0x80070005 => error.PermissionDenied,
        0x80131505, 0x8001011f, 0x800705b4 => error.Timeout,
        0x80040200 => error.PermissionDenied, // UIA_E_ELEMENTNOTENABLED
        0x80040204, 0x80004002 => error.Unsupported,
        else => error.Internal,
    };
}

fn fromBstr(alloc: Allocator, string: ?[*]u16, truncated: *bool) ![]const u8 {
    const wide = string orelse return "";
    // Non-Windows callers may exercise COM vtables, but cannot own native
    // BSTRs. A null property is portable; non-null native strings are not.
    if (comptime builtin.os.tag != .windows) return error.Unsupported;
    const whole = wide[0..abi.SysStringLen(wide)];
    const bounded = boundedUtf16(whole);
    truncated.* = truncated.* or bounded.len != whole.len;
    return std.unicode.utf16LeToUtf8Alloc(alloc, bounded);
}

fn boundedUtf16(whole: []const u16) []const u16 {
    // Even worst-case JSON escaping of both strings on all 2000 nodes must
    // fit the 24 MiB protocol frame. Never cut a surrogate pair in half.
    var length = @min(whole.len, 512);
    if (length < whole.len and whole[length - 1] >= 0xd800 and whole[length - 1] <= 0xdbff) length -= 1;
    return whole[0..length];
}

fn rectangle(bounds: abi.Rect) ?protocol.Rect {
    const width = @as(i64, bounds.right) - bounds.left;
    const height = @as(i64, bounds.bottom) - bounds.top;
    if (width <= 0 or height <= 0) return null;
    return .{ .x = bounds.left, .y = bounds.top, .width = @intCast(width), .height = @intCast(height) };
}

fn visibleRectangle(bounds: abi.Rect, offscreen: bool) !protocol.Rect {
    if (offscreen) return error.ElementNotVisible;
    return rectangle(bounds) orelse error.ElementNotVisible;
}

fn evictionSlot(snapshots: *const [32]?Snapshot) usize {
    var oldest: usize = 0;
    for (snapshots, 0..) |slot, index| {
        const entry = slot orelse return index;
        if (entry.id < snapshots[oldest].?.id) oldest = index;
    }
    return oldest;
}

fn filter(alloc: Allocator, nodes: []const protocol.Node, query: ?[]const u8, control: *const Control) ![]const protocol.Node {
    try control.check();
    const needle = query orelse return alloc.dupe(protocol.Node, nodes);
    if (needle.len == 0) return alloc.dupe(protocol.Node, nodes);
    const keep = try alloc.alloc(bool, nodes.len);
    defer alloc.free(keep);
    @memset(keep, false);
    for (nodes, 0..) |node, index| {
        try control.check();
        if (!try contains(node.role, needle, control) and !try contains(node.name, needle, control) and !try contains(node.value orelse "", needle, control)) continue;
        keep[index] = true;
        var parent = node.parent;
        while (parent) |ancestor| {
            keep[ancestor] = true;
            parent = nodes[ancestor].parent;
        }
    }
    var selected: std.ArrayList(protocol.Node) = .empty;
    defer selected.deinit(alloc);
    for (nodes, keep) |node, include| if (include) try selected.append(alloc, node);
    return selected.toOwnedSlice(alloc);
}

fn contains(haystack: []const u8, needle: []const u8, control: *const Control) !bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |offset| {
        if (offset % 64 == 0) try control.check();
        if (std.ascii.eqlIgnoreCase(haystack[offset..][0..needle.len], needle)) return true;
    }
    return false;
}

fn role(kind: i32) []const u8 {
    return switch (kind) {
        50000 => "button",
        50001 => "calendar",
        50002 => "check_box",
        50003 => "combo_box",
        50004 => "text_field",
        50005 => "link",
        50006 => "image",
        50007 => "list_item",
        50008 => "list",
        50009 => "menu",
        50010 => "menu_bar",
        50011 => "menu_item",
        50012 => "progress_bar",
        50013 => "radio_button",
        50014 => "scroll_bar",
        50015 => "slider",
        50016 => "spinner",
        50017 => "status_bar",
        50018 => "tab_group",
        50019 => "tab",
        50020 => "static_text",
        50021 => "tool_bar",
        50022 => "tool_tip",
        50023 => "tree",
        50024 => "tree_item",
        50025 => "custom",
        50026 => "group",
        50027 => "thumb",
        50028 => "data_grid",
        50029 => "data_item",
        50030 => "document",
        50031 => "split_button",
        50032 => "window",
        50033 => "pane",
        50034 => "header",
        50035 => "header_item",
        50036 => "table",
        50037 => "title_bar",
        50038 => "separator",
        50039 => "semantic_zoom",
        50040 => "app_bar",
        else => "unknown",
    };
}

test "Windows UIA snapshot eviction invalidates same window and oldest slot" {
    var automation: Automation = .{ .alloc = std.testing.allocator };
    const empty = try std.testing.allocator.alloc(*abi.Element, 0);
    automation.retain(.{ .id = try automation.begin(1), .window = 1, .elements = empty });
    try std.testing.expectEqual(@as(u64, 1), try automation.window(1));
    _ = try automation.begin(1);
    try std.testing.expectError(error.StaleSnapshot, automation.window(1));
    for (0..32) |index| {
        automation.retain(.{ .id = try automation.begin(index + 10), .window = index + 10, .elements = try std.testing.allocator.alloc(*abi.Element, 0) });
    }
    const oldest = automation.snapshots[0].?.id;
    automation.retain(.{ .id = try automation.begin(100), .window = 100, .elements = try std.testing.allocator.alloc(*abi.Element, 0) });
    try std.testing.expectError(error.StaleSnapshot, automation.window(oldest));
    for (&automation.snapshots) |*slot| automation.evict(slot);
}

test "Windows UIA query preserves ancestors and original element indices" {
    var cancel: std.atomic.Value(bool) = .init(false);
    const control: Control = .{
        .io = std.testing.io,
        .cancel = &cancel,
        .deadline = .fromNanoseconds(std.math.maxInt(i96)),
    };
    const nodes = [_]protocol.Node{
        .{ .index = 0, .parent = null, .depth = 0, .role = "window", .name = "Example" },
        .{ .index = 1, .parent = 0, .depth = 1, .role = "button", .name = "Save" },
        .{ .index = 2, .parent = 0, .depth = 1, .role = "text_field", .value = "needle" },
    };
    const selected = try filter(std.testing.allocator, &nodes, "NEEDLE", &control);
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqual(@as(usize, 2), selected.len);
    try std.testing.expectEqual(@as(u32, 0), selected[0].index);
    try std.testing.expectEqual(@as(u32, 2), selected[1].index);
}

test "Windows UIA snapshot eviction releases retained COM elements" {
    const Fake = extern struct {
        vtable: *const abi.Unknown.Vtable,
        releases: *usize,

        fn released(unknown: *abi.Unknown) callconv(abi.winapi) u32 {
            const self: *@This() = @ptrCast(@alignCast(unknown));
            self.releases.* += 1;
            return 0;
        }
    };
    const vtable: abi.Unknown.Vtable = .{ .query_interface = undefined, .add_ref = undefined, .release = Fake.released };
    var releases: usize = 0;
    var element: Fake = .{ .vtable = &vtable, .releases = &releases };
    var automation: Automation = .{ .alloc = std.testing.allocator };
    const elements = try std.testing.allocator.alloc(*abi.Element, 1);
    elements[0] = @ptrCast(&element);
    automation.retain(.{ .id = try automation.begin(7), .window = 7, .elements = elements });
    _ = try automation.begin(7);
    try std.testing.expectEqual(@as(usize, 1), releases);
    try std.testing.expectError(error.StaleSnapshot, automation.window(1));
}

test "Windows UIA bounded text preserves UTF16 surrogate pairs" {
    var text: [514]u16 = @splat('a');
    text[511] = 0xd83d;
    text[512] = 0xde00;
    try std.testing.expectEqual(@as(usize, 511), boundedUtf16(&text).len);
    const short = try std.unicode.utf16LeToUtf8Alloc(std.testing.allocator, boundedUtf16(std.unicode.utf8ToUtf16LeStringLiteral("hello")));
    defer std.testing.allocator.free(short);
    try std.testing.expectEqualStrings("hello", short);
}

test "Windows UIA query checks cancellation and deadline" {
    var cancel: std.atomic.Value(bool) = .init(true);
    var control: Control = .{
        .io = std.testing.io,
        .cancel = &cancel,
        .deadline = .fromNanoseconds(std.math.maxInt(i96)),
    };
    try std.testing.expectError(error.Cancelled, filter(std.testing.allocator, &.{}, "x", &control));
    cancel.store(false, .release);
    control.deadline = .{ .nanoseconds = 0 };
    try std.testing.expectError(error.Timeout, filter(std.testing.allocator, &.{}, "x", &control));
}

test "Windows UIA HRESULTs distinguish unsupported and disabled elements" {
    var cancel: std.atomic.Value(bool) = .init(false);
    const control: Control = .{
        .io = std.testing.io,
        .cancel = &cancel,
        .deadline = .fromNanoseconds(std.math.maxInt(i96)),
    };
    try std.testing.expectError(error.Unsupported, result(&control, @bitCast(@as(u32, 0x80040204))));
    try std.testing.expectError(error.PermissionDenied, result(&control, @bitCast(@as(u32, 0x80040200))));
    try std.testing.expectError(error.NoSuchElement, result(&control, @bitCast(@as(u32, 0x80040201))));
    try std.testing.expectError(error.Timeout, result(&control, @bitCast(@as(u32, 0x80131505))));
}

test "Windows UIA tree returns retained partial nodes on provider timeout but never cancellation" {
    // Fake only the native COM boundary; exercise the public tree entry point,
    // including snapshot ownership and restoring strict action timeouts.
    const Native = struct {
        const Client = extern struct { vtable: *const abi.Automation.Vtable, root: *abi.Element };
        const Extended = extern struct { vtable: *const abi.Automation2.Vtable, maximum_timeout: u32 = 0 };

        fn released(_: *abi.Unknown) callconv(abi.winapi) u32 {
            return 0;
        }
        fn timeout(client: *abi.Automation2, ms: u32) callconv(abi.winapi) i32 {
            const self: *Extended = @ptrCast(@alignCast(client));
            self.maximum_timeout = @max(self.maximum_timeout, ms);
            return 0;
        }
        fn root(client: *abi.Automation, _: abi.Handle, _: *abi.CacheRequest, out: *?*abi.Element) callconv(abi.winapi) i32 {
            const self: *Client = @ptrCast(@alignCast(client));
            out.* = self.root;
            return 0;
        }
        fn pid(_: *abi.Element, out: *i32) callconv(abi.winapi) i32 {
            out.* = 42;
            return 0;
        }
        fn kind(_: *abi.Element, out: *i32) callconv(abi.winapi) i32 {
            out.* = 50032;
            return 0;
        }
        fn yes(_: *abi.Element, out: *i32) callconv(abi.winapi) i32 {
            out.* = 1;
            return 0;
        }
        fn no(_: *abi.Element, out: *i32) callconv(abi.winapi) i32 {
            out.* = 0;
            return 0;
        }
        fn name(_: *abi.Element, out: *?[*]u16) callconv(abi.winapi) i32 {
            out.* = null;
            return 0;
        }
        fn bounds(_: *abi.Element, out: *abi.Rect) callconv(abi.winapi) i32 {
            out.* = .{ .left = 0, .top = 0, .right = 100, .bottom = 100 };
            return 0;
        }
        fn pattern(_: *abi.Element, _: i32, out: *?*abi.Unknown) callconv(abi.winapi) i32 {
            out.* = null;
            return @bitCast(@as(u32, 0x80040204));
        }
        fn child(_: *abi.Walker, _: *abi.Element, _: *abi.CacheRequest, out: *?*abi.Element) callconv(abi.winapi) i32 {
            out.* = null;
            return @bitCast(@as(u32, 0x80131505));
        }
    };
    var element_vtable: abi.Element.Vtable = undefined;
    element_vtable.unknown = .{ .query_interface = undefined, .add_ref = undefined, .release = Native.released };
    element_vtable.cached_process_id = Native.pid;
    element_vtable.cached_control_type = Native.kind;
    element_vtable.cached_name = Native.name;
    element_vtable.cached_focused = Native.no;
    element_vtable.cached_focusable = Native.no;
    element_vtable.cached_enabled = Native.yes;
    element_vtable.cached_password = Native.no;
    element_vtable.cached_bounds = Native.bounds;
    element_vtable.get_cached_pattern = Native.pattern;
    var element: abi.Element = .{ .vtable = &element_vtable };
    var client_vtable: abi.Automation.Vtable = undefined;
    client_vtable.element_from_handle_cached = Native.root;
    var client: Native.Client = .{ .vtable = &client_vtable, .root = &element };
    var extended_vtable: abi.Automation2.Vtable = undefined;
    extended_vtable.connection_timeout = Native.timeout;
    extended_vtable.transaction_timeout = Native.timeout;
    var extended: Native.Extended = .{ .vtable = &extended_vtable };
    var walker_vtable: abi.Walker.Vtable = undefined;
    walker_vtable.first_child_cached = Native.child;
    var walker: abi.Walker = .{ .vtable = &walker_vtable };
    var cache: abi.CacheRequest = .{ .vtable = undefined };
    var automation: Automation = .{ .alloc = std.testing.allocator, .initialized = true, .client = @ptrCast(&client), .client2 = @ptrCast(&extended), .walker = &walker, .cache_request = &cache };
    defer for (&automation.snapshots) |*slot| automation.evict(slot);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var cancel: std.atomic.Value(bool) = .init(false);
    const control: Control = .{ .io = std.testing.io, .cancel = &cancel, .deadline = .fromNanoseconds(std.math.maxInt(i96)) };
    const tree = try automation.tree(arena.allocator(), .{ .window = 7 }, null, &.{}, &control);
    try std.testing.expectEqual(@as(usize, 1), tree.nodes.len);
    try std.testing.expect(tree.truncated);
    try std.testing.expect(tree.note != null);
    try std.testing.expectEqual(@as(u64, 7), try automation.window(tree.snapshot));
    try std.testing.expect(extended.maximum_timeout > 0 and extended.maximum_timeout <= 250);
    try std.testing.expect(automation.provider_timeout_ms == null);
    cancel.store(true, .release);
    try std.testing.expectError(error.Cancelled, automation.tree(arena.allocator(), .{ .window = 7 }, null, &.{}, &control));
}
