//! Ordered remote desktop execution. Each paired machine owns its connection,
//! snapshots and input lifetime; permission admission remains per action.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const protocol = @import("protocol.zig");
const contract = @import("contract.zig");
const client_mod = @import("client.zig");
const machines = @import("machines.zig");
const local_endpoint = @import("local_endpoint.zig");
const io_mod = @import("../shared/io.zig");
const otel = @import("../telemetry/telemetry.zig");

const ElementRef = struct { token: contract.ElementToken, wire_snapshot: u32, window: ?u64, node: protocol.SceneElement };
const SceneSnapshot = struct { response: std.json.Parsed(protocol.Response), snapshot: u32 };
pub const CaptureLimits = struct { max_long_edge: u32 = 1568, max_pixels: u32 = 1_150_000, max_visual_tokens: ?u32 = null, automatic_capture: bool = true, preserve_coordinate_space: bool = false, auto_image_on_sparse_scene: bool = false };
pub const AdmissionResult = struct {
    /// Non-null denies the action; bytes use the callback allocator.
    denial: ?[]u8 = null,
    review_feedback: bool = false,
};

pub const Admission = struct {
    context: *anyopaque,
    telemetry_ctx: otel.Context = .{},
    check_fn: *const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8, []const u8, bool) anyerror!AdmissionResult,
};

pub const Options = struct {
    virtual_desktop: bool = false,
    allow_local: bool = false,
    local_socket_path: ?[]const u8 = null,
};

pub const MachineState = struct {
    name: []const u8,
    client: client_mod.Client,
    snapshot: ?contract.Snapshot = null,
    active_display: ?u32 = null,
    target_window: ?u64 = null,
    generation: u64 = 0,
    owner_turn: ?u64 = null,
    batch_changed: bool = false,
    batch_last_index: ?usize = null,
    batch_last_observe: bool = false,
    /// Borrowed from the current BatchResult.responses, never across batches.
    batch_windows: ?[]const protocol.Window = null,
    scenes: std.ArrayList(SceneSnapshot) = .empty,
    latest_scene_id: u32 = 0,

    fn clearScenes(self: *MachineState) void {
        for (self.scenes.items) |scene| scene.response.deinit();
        self.scenes.clearRetainingCapacity();
    }

    /// A newer observation invalidates every earlier element id on this machine.
    fn retainScene(self: *MachineState, alloc: std.mem.Allocator, response: std.json.Parsed(protocol.Response), snapshot: u32) !void {
        self.clearScenes();
        try self.scenes.append(alloc, .{ .response = response, .snapshot = snapshot });
        self.latest_scene_id = snapshot;
    }

    fn resolveElement(self: *MachineState, text: []const u8) !ElementRef {
        const token = try contract.ElementToken.parse(text);
        for (self.scenes.items) |retained| {
            const scene = retained.response.value.result.?.scene;
            if (retained.snapshot != token.snapshot) continue;
            for (scene.elements) |node| if (node.index == token.index) return .{ .token = token, .wire_snapshot = scene.snapshot, .window = scene.window, .node = node };
            return error.NoSuchElement;
        }
        if (token.snapshot <= self.latest_scene_id) return error.StaleSnapshot;
        return error.NoSuchElement;
    }

    fn deinit(self: *MachineState, alloc: std.mem.Allocator) void {
        self.clearScenes();
        self.scenes.deinit(alloc);
        self.client.deinit();
        alloc.free(self.client.options.machine_id);
        alloc.free(self.client.options.public_key_b64);
        alloc.free(self.name);
        alloc.destroy(self);
    }

    fn synchronize(self: *MachineState) void {
        if (self.generation == self.client.generation) return;
        self.generation = self.client.generation;
        self.clearScenes();
        self.batch_windows = null;
        self.snapshot = null;
        self.active_display = null;
        self.target_window = null;
    }

    fn requireSnapshot(self: *MachineState) !contract.Snapshot {
        const snapshot = self.snapshot orelse return error.NoSnapshot;
        if (snapshot.generation != self.client.generation or snapshot.display != self.active_display) return error.NoSnapshot;
        return snapshot;
    }

    fn selectDisplay(self: *MachineState, target: ?protocol.Window) !void {
        const hello = self.client.hello.?;
        const display = chooseDisplay(hello.displays, target) orelse return error.NoDisplay;
        if (self.active_display == null or self.active_display.? != display) self.snapshot = null;
        self.active_display = display;
    }
};

pub const Runtime = struct {
    alloc: std.mem.Allocator,
    options: Options,
    states: std.ArrayList(*MachineState) = .empty,
    /// Reserved for native toolsets; desktop defaults still require one pin.
    active_machine: ?[]u8 = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    active_client: std.atomic.Value(?*client_mod.Client) = .init(null),
    batch_cancel_flag: ?*std.atomic.Value(bool) = null,
    capture_limits: CaptureLimits = .{},
    batch_telemetry_ctx: otel.Context = .{},
    /// Controller-visible identities never reset on an agent reconnect.
    next_scene_snapshot: u32 = 0,

    pub fn init(alloc: std.mem.Allocator, options: Options) Runtime {
        return .{ .alloc = alloc, .options = options };
    }

    pub fn deinit(self: *Runtime) void {
        self.shutdown();
        self.states.deinit(self.alloc);
        self.* = undefined;
    }

    /// Serializes mode changes with batches and closes every previous session.
    /// The runtime itself remains stable while root execution borrows it.
    pub fn setVirtualDesktop(self: *Runtime, enabled: bool) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.options.virtual_desktop == enabled) return;
        for (self.states.items) |state| state.deinit(self.alloc);
        self.states.clearRetainingCapacity();
        self.options.virtual_desktop = enabled;
    }

    pub fn shutdown(self: *Runtime) void {
        self.cancelled.store(true, .release);
        if (self.active_client.load(.acquire)) |client| client.cancel();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.states.items) |state| state.deinit(self.alloc);
        self.states.clearRetainingCapacity();
        if (self.active_machine) |name| self.alloc.free(name);
        self.active_machine = null;
    }

    pub fn releaseAll(self: *Runtime) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.states.items) |state| {
            state.client.releaseAll();
            state.owner_turn = null;
            state.synchronize();
        }
    }

    /// A finalizing root must not release another root's input on any machine.
    pub fn releaseAllForTurn(self: *Runtime, turn_id: u64) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.states.items) |state| if (state.owner_turn == turn_id) {
            state.client.releaseAll();
            state.owner_turn = null;
            state.synchronize();
        };
    }

    pub fn cancel(self: *Runtime) void {
        self.cancelled.store(true, .release);
        if (self.active_client.load(.acquire)) |client| client.cancel();
        if (self.mutex.tryLock()) {
            defer self.mutex.unlock(io_mod.getIo());
            for (self.states.items) |state| {
                state.client.cancel();
                state.owner_turn = null;
                state.synchronize();
            }
        }
    }

    /// Caller owns the name; native calls use the selected/default machine.
    pub fn activeMachine(self: *Runtime, alloc: std.mem.Allocator) ![]const u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var registry = try machines.load(alloc);
        defer registry.deinit();
        return alloc.dupe(u8, (try resolveMachine(registry.machines, self.active_machine, self.localAvailable())).name);
    }

    pub fn latestSnapshot(self: *Runtime, alloc: std.mem.Allocator) !?contract.Snapshot {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var registry = try machines.load(alloc);
        defer registry.deinit();
        const machine = try resolveMachine(registry.machines, self.active_machine, self.localAvailable());
        for (self.states.items) |state| if (std.mem.eql(u8, state.name, machine.name)) {
            if (!std.mem.eql(u8, state.client.options.machine_id, machine.machine_id) or !std.mem.eql(u8, state.client.options.public_key_b64, machine.public_key_b64)) return null;
            state.synchronize();
            return state.snapshot;
        };
        return null;
    }

    /// Connects for hello metadata only; never observes pixels or input.
    pub fn activeDisplay(self: *Runtime, alloc: std.mem.Allocator) !protocol.Display {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var registry = try machines.load(alloc);
        defer registry.deinit();
        const state = try self.machineState(try resolveMachine(registry.machines, self.active_machine, self.localAvailable()));
        state.client.resetCancellation();
        self.active_client.store(&state.client, .release);
        defer self.active_client.store(null, .release);
        try state.client.ensureStarted(self.batch_telemetry_ctx);
        state.synchronize();
        const hello = state.client.hello.?;
        const id = state.active_display orelse chooseDisplay(hello.displays, null) orelse return error.NoDisplay;
        for (hello.displays) |display| if (display.id == id) return display;
        return error.NoDisplay;
    }

    /// Failures are results, not Zig errors, and halt all later batch actions.
    pub fn execute(self: *Runtime, alloc: std.mem.Allocator, actions: []const contract.Action, admission: ?Admission, cancel_flag: ?*std.atomic.Value(bool), turn_id: u64) !contract.BatchResult {
        return self.executeWithCaptureLimits(alloc, actions, admission, cancel_flag, turn_id, .{});
    }

    pub fn executeWithCaptureLimits(self: *Runtime, alloc: std.mem.Allocator, actions: []const contract.Action, admission: ?Admission, cancel_flag: ?*std.atomic.Value(bool), turn_id: u64, limits: CaptureLimits) !contract.BatchResult {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.capture_limits = limits;
        self.batch_telemetry_ctx = if (admission) |gate| gate.telemetry_ctx else .{};
        if (self.batch_telemetry_ctx.turn_id == 0) self.batch_telemetry_ctx.turn_id = turn_id;
        defer self.batch_telemetry_ctx = .{};
        for (self.states.items) |state| {
            if (state.owner_turn != null and state.owner_turn != turn_id) {
                state.client.releaseAll();
                state.owner_turn = null;
            }
            state.batch_changed = false;
            state.batch_last_index = null;
            state.batch_last_observe = false;
            state.batch_windows = null;
        }
        defer for (self.states.items) |state| {
            state.batch_windows = null;
        };
        var batch = contract.BatchResult{ .arena = .init(alloc) };
        errdefer batch.deinit();
        const arena = batch.arena.allocator();
        batch.results = try arena.alloc(contract.ActionResult, actions.len);
        self.cancelled.store(false, .release);
        self.batch_cancel_flag = cancel_flag;
        defer self.batch_cancel_flag = null;
        var halted = false;
        for (actions, batch.results, 0..) |action, *result, index| {
            result.* = .{ .text = contract.halt_note, .failed = true };
            if (halted) continue;
            self.executeAction(&batch, action, admission, turn_id, index, result) catch |err| {
                otel.log(.err, "computer", self.batch_telemetry_ctx, "action failed op={s} err={s}", .{ @tagName(action.op), @errorName(err) });
                if (err == error.Cancelled) self.markCancelled();
                result.text = switch (err) {
                    error.NoPairedMachines => try std.fmt.allocPrint(arena, "{s}: NoPairedMachines: run reirin-computer agent pair on the target, then reirin computer pair <name>", .{@tagName(action.op)}),
                    error.MachineNotPaired => try std.fmt.allocPrint(arena, "{s}: MachineNotPaired: choose a name from desktop machines or pair it with reirin computer pair <name>", .{@tagName(action.op)}),
                    error.MachineRequired => try std.fmt.allocPrint(arena, "{s}: MachineRequired: specify machine using a paired name from desktop machines", .{@tagName(action.op)}),
                    else => try std.fmt.allocPrint(arena, "{s}: {s}", .{ @tagName(action.op), computerErrorText(err) }),
                };
                result.failed = true;
            };
            halted = result.failed;
        }
        // Observe each changed machine on its own last result, preserving
        // machine provenance and the exact halt note.
        for (self.states.items) |state| {
            if (!limits.automatic_capture or !state.batch_changed or state.batch_last_observe or self.isCancelled(cancel_flag)) continue;
            const index = state.batch_last_index.?;
            const result = &batch.results[index];
            state.client.cancel_flag = cancel_flag;
            self.active_client.store(&state.client, .release);
            defer {
                self.active_client.store(null, .release);
                state.client.cancel_flag = null;
            }
            self.automaticObserve(state, &batch, admission.?, result) catch |err| {
                otel.log(.err, "computer", self.batch_telemetry_ctx, "automatic observation failed err={s}", .{@errorName(err)});
                if (err == error.Cancelled) self.markCancelled();
                result.text = try std.fmt.allocPrint(arena, "{s}\nautomatic observation failed: {s}", .{ result.text, computerErrorText(err) });
                result.failed = true;
            };
        }
        if (self.isCancelled(cancel_flag)) {
            for (self.states.items) |state| if (state.owner_turn == turn_id) {
                state.client.cancel();
                state.owner_turn = null;
                state.synchronize();
            };
        }
        return batch;
    }

    fn executeAction(self: *Runtime, batch: *contract.BatchResult, action: contract.Action, admission: ?Admission, turn_id: u64, index: usize, result: *contract.ActionResult) !void {
        const alloc = batch.arena.allocator();
        if (self.isCancelled(self.batch_cancel_flag)) return error.Cancelled;
        const gate = admission orelse {
            result.* = .{ .text = "desktop action admission is unavailable", .failed = true };
            return;
        };
        var registry = try machines.load(alloc);
        defer registry.deinit();
        if (action.op == .machines) {
            const allow_local = self.localAvailable();
            if (allow_local) {
                if (try self.admit(batch, gate, action.json, machines.local_machine_name, "*", "", true)) |denial| {
                    result.* = .{ .text = denial, .failed = true };
                    return;
                }
            }
            for (registry.machines) |machine| {
                if (try self.admit(batch, gate, action.json, machine.name, "*", "", true)) |denial| {
                    result.* = .{ .text = denial, .failed = true };
                    return;
                }
            }
            result.* = .{ .text = try machinesText(alloc, registry.machines, self.active_machine, allow_local) };
            return;
        }
        const machine = try resolveMachine(registry.machines, action.machine, self.localAvailable());
        result.machine = try alloc.dupe(u8, machine.name);
        if (action.op == .use) {
            if (try self.admit(batch, gate, action.json, machine.name, "*", "", true)) |denial| {
                result.text = denial;
                return;
            }
            const name = try self.alloc.dupe(u8, machine.name);
            if (self.active_machine) |old| self.alloc.free(old);
            self.active_machine = name;
            for (self.states.items) |state| state.batch_windows = null;
            result.text = try std.fmt.allocPrint(alloc, "active machine: {s}", .{machine.name});
            result.failed = false;
            return;
        }
        if (action.op == .launch) {
            const app = try contract.launchAppBasename(action.op.launch.app);
            if (try self.admit(batch, gate, action.json, machine.name, app, "", false)) |denial| {
                result.text = denial;
                return;
            }
        }
        const state = try self.machineState(machine);
        state.owner_turn = turn_id;
        state.batch_last_index = index;
        state.batch_last_observe = false;
        state.client.resetCancellation();
        self.active_client.store(&state.client, .release);
        state.client.cancel_flag = self.batch_cancel_flag;
        defer {
            self.active_client.store(null, .release);
            state.client.cancel_flag = null;
        }
        if (self.isCancelled(self.batch_cancel_flag)) return error.Cancelled;
        try state.client.ensureStarted(self.batch_telemetry_ctx);
        state.synchronize();
        if (action.op == .launch) {
            state.batch_windows = null;
            var response = try self.request(state, .{ .act = .{ .launch = action.op.launch } });
            defer response.deinit();
            if (response.value.@"error") |failure| {
                result.text = (try failureResult(alloc, failure)).text;
                return;
            }
            const window = response.value.result.?.done.window orelse return error.InvalidHelperResponse;
            state.target_window = window;
            try state.selectDisplay(null);
            state.batch_changed = true;
            result.text = try std.fmt.allocPrint(alloc, "launch: ok; window={d}", .{window});
            result.failed = false;
            return;
        }
        // Admission uses cached app metadata, but helpers bind point/keyboard
        // input to input_window and element input to its snapshot window.
        // A changed recipient is refused (TargetOccluded/NoSuchWindow), not
        // redirected. Mouse-up is release-only and lacks that binding on X11
        // and real Windows, so it must still fetch fresh admission metadata.
        // Explicit enumeration must also reflect windows opened by prior input.
        // Element-less keyboard input targets the focused window, which an
        // earlier action in this batch may have changed.
        const keyboard = switch (action.op) {
            .type => |typing| typing.element == null,
            .key, .hold_key => true,
            else => false,
        };
        if (action.op == .mouse_up or action.op == .windows or (keyboard and state.batch_changed)) state.batch_windows = null;
        if (state.batch_windows == null) {
            var response = try self.request(state, .{ .windows = .{} });
            if (response.value.@"error") |failure| {
                defer response.deinit();
                result.text = (try failureResult(alloc, failure)).text;
                return;
            }
            errdefer response.deinit();
            try batch.responses.append(alloc, response);
            state.batch_windows = response.value.result.?.windows;
        }
        const windows = state.batch_windows.?;
        const element_text: ?[]const u8 = switch (action.op) {
            .click => |value| value.element,
            .scroll => |value| value.element,
            .type => |value| value.element,
            .set_value => |value| value.element,
            .view => |value| value.element,
            else => null,
        };
        const element_ref: ?ElementRef = if (element_text) |text| try state.resolveElement(text) else null;
        const capabilities = state.client.hello.?.capabilities;
        const press_element = if (element_ref) |element_| action.op == .click and canPress(action.op.click, element_.node, capabilities.element_actions) else false;
        var recipient_point: ?protocol.Point = switch (action.op) {
            .click => |click| if (element_ref != null) null else if (click.point) |point| try (try state.requireSnapshot()).toDevice(point) else blk: {
                _ = try state.requireSnapshot();
                break :blk try self.pointerPosition(state);
            },
            .move => |move| try (try state.requireSnapshot()).toDevice(move.point),
            .scroll => |scroll| if (element_ref != null) null else if (scroll.point) |point| try (try state.requireSnapshot()).toDevice(point) else blk: {
                _ = try state.requireSnapshot();
                break :blk try self.pointerPosition(state);
            },
            .drag => |drag| blk: {
                if (drag.path.len < 2 or drag.path.len > protocol.max_drag_points) return error.InvalidDragPath;
                break :blk try (try state.requireSnapshot()).toDevice(drag.path[0]);
            },
            .mouse_down, .mouse_up => try self.pointerPosition(state),
            else => null,
        };
        const target = if (element_ref) |element_| if (element_.node.node != null) try resolveWindow(windows, element_.window orelse return error.NoSuchWindow) else try resolvePointWindow(windows, try frameCenter(element_.node.frame), null) else if (recipient_point) |at| try resolvePointWindow(windows, at, switch (action.op) {
            .click, .drag, .scroll => state.target_window,
            else => null,
        }) else try resolveWindow(windows, switch (action.op) {
            .observe => |observe| observe.window,
            .focus => |focus| focus.window,
            .view, .wait => state.target_window,
            else => null,
        });
        const input_window: ?u64 = if (target) |window| window.id else null;
        switch (action.op) {
            .type, .key, .hold_key => if (input_window == null) return error.NoSuchWindow,
            else => {},
        }
        if (try self.admit(batch, gate, action.json, machine.name, if (target) |window| window.app else "*", if (target) |window| window.title else "", action.isObservation())) |denial| {
            result.text = denial;
            return;
        }
        if (self.isCancelled(self.batch_cancel_flag)) return error.Cancelled;
        if (action.op == .observe and !self.capture_limits.preserve_coordinate_space) {
            try state.selectDisplay(if (action.op.observe.window != null) target else null);
        } else if (state.active_display == null) try state.selectDisplay(try resolveWindow(windows, null));
        switch (action.op) {
            .windows => {
                result.text = try windowsText(alloc, windows);
                result.failed = false;
                return;
            },
            .observe => |observe| {
                if (!self.capture_limits.preserve_coordinate_space) state.target_window = observe.window;
                try self.observeScene(state, batch, observe, target, result);
                state.batch_last_observe = observe.settle and !result.failed;
                return;
            },
            .view => |view| {
                const region = if (element_ref) |element_| element_.node.frame else try (try state.requireSnapshot()).regionToDevice(view.region orelse return error.MissingRegion);
                const image = try self.capture(state, batch, region);
                result.text = try imageText(alloc, image);
                result.images = try alloc.dupe(protocol.Image, &.{image});
                result.failed = false;
                return;
            },
            .wait => |waiting| if (waiting.until != null) {
                const timeout_ms = @round(waiting.timeout * 1000);
                if (!std.math.isFinite(timeout_ms) or waiting.timeout < 0 or timeout_ms > std.math.maxInt(u32)) return error.InvalidDuration;
                var response = try self.request(state, .{ .settle = .{
                    .window = state.target_window,
                    .region = if (waiting.region) |region| try (try state.requireSnapshot()).regionToDevice(region) else null,
                    .timeout_ms = @intFromFloat(timeout_ms),
                } });
                defer response.deinit();
                if (response.value.@"error") |failure| {
                    result.text = (try failureResult(alloc, failure)).text;
                    return;
                }
                const settled = response.value.result.?.settled;
                result.text = try std.fmt.allocPrint(alloc, "wait: stable={}; waited_ms={d}", .{ settled.stable, settled.waited_ms });
                result.failed = false;
                return;
            },
            else => {},
        }
        if (element_ref) |element_| {
            if ((action.op == .click and !press_element) or action.op == .scroll) {
                recipient_point = try frameCenter(element_.node.frame);
            }
            if (action.op == .type) {
                if (!capabilities.element_actions or element_.node.node == null or !nodeSupports(element_.node, "focus")) return error.Unsupported;
                var focused = try self.request(state, .{ .act = .{ .element = .{ .snapshot = element_.wire_snapshot, .index = element_.node.node.?, .kind = .focus } } });
                defer focused.deinit();
                if (focused.value.@"error") |failure| {
                    result.text = (try failureResult(alloc, failure)).text;
                    return;
                }
                state.batch_changed = true;
            }
            if (action.op == .set_value and (!capabilities.element_actions or element_.node.node == null or !nodeSupports(element_.node, "set_value"))) return error.Unsupported;
        }
        const wire_action: protocol.Action = switch (action.op) {
            .focus => |focus| .{ .focus = .{ .window = focus.window } },
            .click => |click| if (press_element) .{ .element = .{ .snapshot = element_ref.?.wire_snapshot, .index = element_ref.?.node.node.?, .kind = .press } } else .{ .click = .{ .at = recipient_point.?, .button = click.button, .count = click.count, .modifiers = click.modifiers, .window = input_window } },
            .move => |move| .{ .move = .{ .at = recipient_point.?, .window = input_window, .modifiers = move.modifiers } },
            .drag => |drag| blk: {
                const snapshot = try state.requireSnapshot();
                const path = try alloc.alloc(protocol.Point, drag.path.len);
                for (drag.path, path) |point, *device| device.* = try snapshot.toDevice(point);
                break :blk .{ .drag = .{ .path = path, .modifiers = drag.modifiers, .window = input_window } };
            },
            .mouse_down => |mouse| .{ .mouse_down = .{ .button = mouse.button, .window = input_window } },
            .mouse_up => |mouse| .{ .mouse_up = .{ .button = mouse.button, .window = input_window } },
            .scroll => |scroll| .{ .scroll = .{ .at = recipient_point.?, .dx = scroll.dx, .dy = scroll.dy, .modifiers = scroll.modifiers, .window = input_window } },
            .type => |typing| .{ .type = .{ .text = typing.text, .window = input_window } },
            .set_value => |value| .{ .element = .{ .snapshot = element_ref.?.wire_snapshot, .index = element_ref.?.node.node.?, .kind = .set_value, .value = value.value } },
            .key => |key| .{ .key = .{ .keys = try chordKeys(alloc, key.chord), .repeat = key.repeat, .window = input_window } },
            .hold_key => |hold| .{ .hold_key = .{ .keys = try chordKeys(alloc, hold.chord), .ms = try secondsToMilliseconds(hold.seconds), .window = input_window } },
            .wait => |waiting| .{ .wait = .{ .ms = try secondsToMilliseconds(waiting.seconds orelse return error.InvalidDuration) } },
            .cursor => .{ .cursor = {} },
            .observe, .windows, .view, .machines, .use, .launch => unreachable,
        };
        var response = try self.request(state, .{ .act = wire_action });
        defer response.deinit();
        if (response.value.@"error") |failure| {
            result.text = (try failureResult(alloc, failure)).text;
            return;
        }
        switch (response.value.result.?) {
            .done => {
                state.batch_changed = state.batch_changed or !action.isObservation();
                if (action.op == .focus) {
                    state.target_window = action.op.focus.window;
                    try state.selectDisplay(target);
                }
                result.text = try std.fmt.allocPrint(alloc, "{s}: ok", .{@tagName(action.op)});
            },
            .cursor => |cursor| {
                if (state.snapshot) |snapshot| {
                    const point = try snapshot.fromDevice(cursor);
                    result.text = try std.fmt.allocPrint(alloc, "cursor: [{d}, {d}]", .{ point[0], point[1] });
                } else result.text = try std.fmt.allocPrint(alloc, "cursor (device pixels): [{d}, {d}]", .{ cursor.x, cursor.y });
            },
            else => unreachable,
        }
        result.failed = false;
    }

    fn observeScene(self: *Runtime, state: *MachineState, batch: *contract.BatchResult, observe: @FieldType(contract.Operation, "observe"), target: ?protocol.Window, result: *contract.ActionResult) !void {
        var observe_span = otel.startSpan("reirin.computer.observe", self.batch_telemetry_ctx, .internal);
        defer observe_span.end();
        errdefer |err| observe_span.fail(@errorName(err));
        const parent_ctx = self.batch_telemetry_ctx;
        self.batch_telemetry_ctx = observe_span.context();
        defer self.batch_telemetry_ctx = parent_ctx;
        const alloc = batch.arena.allocator();
        const region = if (observe.region) |region| try (try state.requireSnapshot()).regionToDevice(region) else null;
        const source = region orelse if (observe.window != null) (target orelse return error.NoSuchWindow).frame else blk: {
            for (state.client.hello.?.displays) |display| if (display.primary) break :blk display.frame;
            return error.NoDisplay;
        };
        const size = contract.imageSize(source.width, source.height, self.capture_limits.max_long_edge, self.capture_limits.max_pixels, self.capture_limits.max_visual_tokens);
        if (size[0] == 0 or size[1] == 0) return error.InvalidCaptureLimits;
        var response = try self.request(state, .{ .observe = .{
            .window = observe.window,
            .region = region,
            .settle = if (observe.settle) .{ .window = observe.window, .region = region } else null,
            .find = observe.find,
            .ask = observe.ask,
            .image = if (observe.image) .{ .max_long_edge = @max(size[0], size[1]), .max_pixels = @intCast(@as(u64, size[0]) * size[1]) } else null,
        } });
        var retained = false;
        defer if (!retained) response.deinit();
        if (response.value.@"error") |failure| {
            observe_span.fail(@tagName(failure.code));
            if (failure.code == .cancelled) return error.Cancelled;
            result.text = (try failureResult(alloc, failure)).text;
            result.failed = true;
            return;
        }
        const scene = response.value.result.?.scene;
        observe_span.attr("reirin.settle_ms", scene.timing_ms.settle);
        observe_span.attr("reirin.capture_ms", scene.timing_ms.capture);
        observe_span.attr("reirin.tree_ms", scene.timing_ms.tree);
        observe_span.attr("reirin.perceive_ms", scene.timing_ms.perceive);
        observe_span.attr("reirin.ocr_ms", scene.timing_ms.ocr);
        observe_span.attr("reirin.find_ms", scene.timing_ms.find);
        observe_span.attr("reirin.ask_ms", scene.timing_ms.ask);
        observe_span.attr("reirin.upload_ms", scene.timing_ms.perceive -| (scene.timing_ms.ocr +| scene.timing_ms.find +| scene.timing_ms.ask));
        observe_span.attr("reirin.elements", scene.elements.len);
        const scene_size = contract.imageSize(scene.source.width, scene.source.height, self.capture_limits.max_long_edge, self.capture_limits.max_pixels, self.capture_limits.max_visual_tokens);
        var effective_image = scene.image;
        var auto_captured = false;
        if (!observe.image and self.capture_limits.auto_image_on_sparse_scene and effective_image == null and isSparseScene(scene)) {
            if (self.captureFallbackImage(state, batch, scene.source) catch |err| blk: {
                switch (err) {
                    error.Cancelled => return error.Cancelled,
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                }
                otel.log(.warn, "computer", self.batch_telemetry_ctx, "sparse scene auto-capture failed err={s}", .{@errorName(err)});
                break :blk null;
            }) |captured| {
                effective_image = captured;
                auto_captured = true;
            }
        }
        const image = effective_image orelse protocol.Image{ .format = .png, .data = "", .width = scene_size[0], .height = scene_size[1], .source = scene.source };
        if (image.width > self.capture_limits.max_long_edge or image.height > self.capture_limits.max_long_edge or @as(u64, image.width) * image.height > self.capture_limits.max_pixels) return error.InvalidSnapshot;
        if (self.capture_limits.max_visual_tokens) |budget| if (((@as(u64, image.width) + 27) / 28) * ((@as(u64, image.height) + 27) / 28) > budget) return error.InvalidSnapshot;
        const snapshot = try contract.Snapshot.init(state.active_display orelse return error.NoDisplay, state.client.generation, image);
        const snapshot_id = std.math.add(u32, self.next_scene_snapshot, 1) catch return error.SnapshotIdsExhausted;
        self.next_scene_snapshot = snapshot_id;
        var visible_scene = scene;
        visible_scene.snapshot = snapshot_id;
        const coordinate_snapshot = if (self.capture_limits.preserve_coordinate_space) state.snapshot orelse snapshot else snapshot;
        result.text = try sceneText(alloc, state.name, visible_scene, coordinate_snapshot);
        if (observe.image) {
            if (scene.image) |captured| {
                var owned = captured;
                owned.data = try alloc.dupe(u8, captured.data);
                result.images = try alloc.dupe(protocol.Image, &.{owned});
            }
        } else if (auto_captured) {
            result.images = try alloc.dupe(protocol.Image, &.{effective_image.?});
        }
        try state.retainScene(self.alloc, response, snapshot_id);
        retained = true;
        if (!self.capture_limits.preserve_coordinate_space or state.snapshot == null) state.snapshot = snapshot;
        result.failed = false;
    }

    fn localAvailable(self: *const Runtime) bool {
        return self.options.allow_local and local_endpoint.supported();
    }

    fn machineState(self: *Runtime, machine: machines.Machine) !*MachineState {
        const is_local = std.mem.eql(u8, machine.name, machines.local_machine_name);
        for (self.states.items, 0..) |state, index| {
            if (!std.mem.eql(u8, state.name, machine.name)) continue;
            const target_matches = switch (state.client.options.target) {
                .local => |local| is_local and sameOptionalSlice(local.socket_path, self.options.local_socket_path),
            };
            if (target_matches and std.mem.eql(u8, state.client.options.machine_id, machine.machine_id) and std.mem.eql(u8, state.client.options.public_key_b64, machine.public_key_b64)) return state;
            _ = self.states.swapRemove(index);
            state.deinit(self.alloc);
            break;
        }
        if (!is_local) return error.LocalComputerUnsupported;
        const name = try self.alloc.dupe(u8, machine.name);
        errdefer self.alloc.free(name);
        const id = try self.alloc.dupe(u8, machine.machine_id);
        errdefer self.alloc.free(id);
        const pin = try self.alloc.dupe(u8, machine.public_key_b64);
        errdefer self.alloc.free(pin);
        const state = try self.alloc.create(MachineState);
        errdefer self.alloc.destroy(state);
        const client_options: client_mod.Options = .{
            .target = .{ .local = .{ .socket_path = self.options.local_socket_path } },
            .machine_id = id,
            .public_key_b64 = pin,
            .virtual_desktop = self.options.virtual_desktop,
        };
        state.* = .{ .name = name, .client = client_mod.Client.init(self.alloc, client_options) };
        try self.states.append(self.alloc, state);
        return state;
    }

    fn admit(self: *Runtime, batch: *contract.BatchResult, gate: Admission, json: []const u8, machine: []const u8, app: []const u8, title: []const u8, observe: bool) !?[]u8 {
        if (self.isCancelled(self.batch_cancel_flag)) return error.Cancelled;
        const alloc = batch.arena.allocator();
        const target = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ machine, app });
        const outcome = try gate.check_fn(gate.context, alloc, json, target, title, observe);
        batch.review_feedback = batch.review_feedback or outcome.review_feedback;
        return outcome.denial;
    }

    fn markCancelled(self: *Runtime) void {
        self.cancelled.store(true, .release);
        if (self.batch_cancel_flag) |flag| flag.store(true, .release);
    }

    fn request(self: *Runtime, state: *MachineState, op: protocol.Op) !std.json.Parsed(protocol.Response) {
        var request_span = otel.startSpan("reirin.computer.request", self.batch_telemetry_ctx, .client);
        defer request_span.end();
        request_span.attr("reirin.op", @tagName(op));
        var status: []const u8 = "error";
        defer request_span.attr("reirin.status", status);
        const response = state.client.request(op, request_span.context()) catch |err| {
            request_span.fail(@errorName(err));
            otel.log(.err, "computer", request_span.context(), "request failed op={s} err={s}", .{ @tagName(op), @errorName(err) });
            state.synchronize();
            if (err == error.Cancelled) self.markCancelled();
            return err;
        };
        state.synchronize();
        if (response.value.@"error") |failure| {
            request_span.fail(@tagName(failure.code));
            otel.log(.err, "computer", request_span.context(), "request failed op={s} code={s}", .{ @tagName(op), @tagName(failure.code) });
            if (failure.code == .cancelled) self.markCancelled();
        }
        if (response.value.@"error" == null) status = "ok";
        return response;
    }

    fn pointerPosition(self: *Runtime, state: *MachineState) !protocol.Point {
        var response = try self.request(state, .{ .act = .{ .cursor = {} } });
        defer response.deinit();
        if (response.value.@"error") |failure| return captureError(failure.code);
        return response.value.result.?.cursor;
    }

    fn automaticObserve(self: *Runtime, state: *MachineState, batch: *contract.BatchResult, gate: Admission, result: *contract.ActionResult) !void {
        const alloc = batch.arena.allocator();
        var response = try self.request(state, .{ .windows = .{} });
        defer response.deinit();
        if (response.value.@"error") |failure| return captureError(failure.code);
        const target = try resolveWindow(response.value.result.?.windows, state.target_window);
        const json = try std.json.Stringify.valueAlloc(alloc, .{ .action = "observe", .machine = state.name, .window = state.target_window, .settle = true }, .{});
        if (try self.admit(batch, gate, json, state.name, if (target) |window| window.app else "*", if (target) |window| window.title else "", true)) |denial| {
            result.text = try std.fmt.allocPrint(alloc, "{s}\nautomatic observation omitted: {s}", .{ result.text, denial });
            return;
        }
        if (self.isCancelled(self.batch_cancel_flag)) return error.Cancelled;
        var observation: contract.ActionResult = .{ .text = "", .failed = true };
        try self.observeScene(state, batch, .{ .window = state.target_window, .settle = true }, target, &observation);
        result.text = try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ result.text, observation.text });
        if (observation.images.len > 0) {
            if (result.images.len == 0) {
                result.images = observation.images;
            } else {
                const combined = try alloc.alloc(protocol.Image, result.images.len + observation.images.len);
                @memcpy(combined[0..result.images.len], result.images);
                @memcpy(combined[result.images.len..], observation.images);
                result.images = combined;
            }
        }
        result.failed = result.failed or observation.failed;
    }

    fn isCancelled(self: *Runtime, flag: ?*std.atomic.Value(bool)) bool {
        return self.cancelled.load(.acquire) or (if (flag) |value| value.load(.acquire) else false);
    }

    fn capture(self: *Runtime, state: *MachineState, batch: *contract.BatchResult, region: protocol.Rect) !protocol.Image {
        const center = try frameCenter(region);
        const display = blk: {
            for (state.client.hello.?.displays) |display| if (display.frame.contains(center)) break :blk display.id;
            return error.NoDisplay;
        };
        const size = contract.imageSize(region.width, region.height, self.capture_limits.max_long_edge, self.capture_limits.max_pixels, self.capture_limits.max_visual_tokens);
        if (size[0] == 0 or size[1] == 0) return error.InvalidCaptureLimits;
        var response = try self.request(state, .{ .capture = .{ .display = display, .region = region, .max_long_edge = @max(size[0], size[1]), .max_pixels = size[0] * size[1], .format = if (state.client.hello.?.capabilities.jpeg) .jpeg else .png } });
        errdefer response.deinit();
        if (response.value.@"error") |failure| return captureError(failure.code);
        const image = response.value.result.?.image;
        _ = try contract.Snapshot.init(display, state.client.generation, image);
        try batch.responses.append(batch.arena.allocator(), response);
        return image;
    }

    fn captureFallbackImage(self: *Runtime, state: *MachineState, batch: *contract.BatchResult, region: protocol.Rect) !protocol.Image {
        const display = blk: {
            if (frameCenter(region)) |center| {
                for (state.client.hello.?.displays) |display| if (display.frame.contains(center)) break :blk display.id;
            } else |_| {}
            break :blk state.active_display orelse return error.NoDisplay;
        };
        const size = contract.imageSize(region.width, region.height, self.capture_limits.max_long_edge, self.capture_limits.max_pixels, self.capture_limits.max_visual_tokens);
        if (size[0] == 0 or size[1] == 0) return error.InvalidCaptureLimits;
        var response = try self.request(state, .{ .capture = .{
            .display = display,
            .region = region,
            .max_long_edge = @max(size[0], size[1]),
            .max_pixels = @intCast(@as(u64, size[0]) * size[1]),
            .format = if (state.client.hello.?.capabilities.jpeg) .jpeg else .png,
        } });
        errdefer response.deinit();
        if (response.value.@"error") |failure| return captureError(failure.code);
        const image = response.value.result.?.image;
        if (image.width > self.capture_limits.max_long_edge or image.height > self.capture_limits.max_long_edge or @as(u64, image.width) * image.height > self.capture_limits.max_pixels) return error.InvalidSnapshot;
        if (self.capture_limits.max_visual_tokens) |budget| if (((@as(u64, image.width) + 27) / 28) * ((@as(u64, image.height) + 27) / 28) > budget) return error.InvalidSnapshot;
        _ = try contract.Snapshot.init(display, state.client.generation, image);
        try batch.responses.append(batch.arena.allocator(), response);
        return image;
    }
};

fn nodeSupports(node: protocol.SceneElement, action: []const u8) bool {
    for (node.actions) |supported| if (std.mem.eql(u8, supported, action)) return true;
    return false;
}

fn canPress(click: @FieldType(contract.Operation, "click"), node: protocol.SceneElement, supported: bool) bool {
    return supported and node.node != null and click.button == .left and click.count == 1 and click.modifiers.len == 0 and nodeSupports(node, "press");
}

fn frameCenter(frame: protocol.Rect) !protocol.Point {
    if (frame.width == 0 or frame.height == 0) return error.NoSuchElement;
    return .{
        .x = std.math.cast(i32, @as(i64, frame.x) + frame.width / 2) orelse return error.OutOfBounds,
        .y = std.math.cast(i32, @as(i64, frame.y) + frame.height / 2) orelse return error.OutOfBounds,
    };
}

fn sceneText(alloc: std.mem.Allocator, machine: []const u8, scene: protocol.Scene, snapshot: contract.Snapshot) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print("machine={s} window={?d} size={d}x{d} perception={s}", .{ machine, scene.window, snapshot.width, snapshot.height, @tagName(scene.perception) });
    if (scene.settled) |settled| try out.writer.print(" settled={} waited_ms={d}", .{ settled.stable, settled.waited_ms }) else try out.writer.writeAll(" settled=not_requested");
    try out.writer.writeByte('\n');
    if (scene.perception_error) |reason| {
        try out.writer.writeAll(if (scene.perception == .ok) "perception notes: " else "perception unavailable: ");
        try std.json.Stringify.value(reason, .{}, &out.writer);
        try out.writer.writeAll(if (scene.perception == .ok) "\n" else "; use image:true for pixels\n");
    }
    for (scene.ask) |answer| {
        try out.writer.writeAll("ask ");
        try std.json.Stringify.value(answer.id, .{}, &out.writer);
        try out.writer.writeAll(" ");
        if (answer.choice) |choice| try std.json.Stringify.value(choice, .{}, &out.writer) else try std.json.Stringify.value(answer.value, .{}, &out.writer);
        try out.writer.print(" p={d:.3}\n", .{answer.p});
    }
    for (scene.find) |found| {
        try out.writer.writeAll("find ");
        try std.json.Stringify.value(found.target, .{}, &out.writer);
        try out.writer.print(" present={d:.3}", .{found.present});
        if (found.element) |index| try out.writer.print(" s{d}:{d}", .{ scene.snapshot, index });
        if (found.frame) |frame| try writeFrame(&out.writer, snapshot, frame);
        try out.writer.writeByte('\n');
    }
    for (scene.elements) |element| {
        try out.writer.print("s{d}:{d} {s} ", .{ scene.snapshot, element.index, element.role });
        try std.json.Stringify.value(element.text, .{}, &out.writer);
        try writeFrame(&out.writer, snapshot, element.frame);
        try out.writer.print(" {s} [{s}]", .{ if ((element.node != null and nodeSupports(element, "press")) or (element.frame.width > 0 and element.frame.height > 0)) "clickable" else "not_clickable", @tagName(element.source) });
        if (element.actions.len > 0) {
            try out.writer.writeByte(' ');
            try std.json.Stringify.value(element.actions, .{}, &out.writer);
        }
        try out.writer.writeByte('\n');
    }
    if (scene.omitted > 0) try out.writer.print("omitted={d}\n", .{scene.omitted});
    return out.toOwnedSlice();
}

fn writeFrame(writer: *std.Io.Writer, mapping: contract.Snapshot, frame: protocol.Rect) !void {
    const x0 = @divFloor((@as(i64, frame.x) - mapping.source.x) * mapping.width, mapping.source.width);
    const y0 = @divFloor((@as(i64, frame.y) - mapping.source.y) * mapping.height, mapping.source.height);
    const x1 = @divFloor((@as(i64, frame.x) + frame.width - mapping.source.x) * mapping.width + mapping.source.width - 1, mapping.source.width);
    const y1 = @divFloor((@as(i64, frame.y) + frame.height - mapping.source.y) * mapping.height + mapping.source.height - 1, mapping.source.height);
    try writer.print(" [{d},{d},{d},{d}]", .{ x0, y0, x1, y1 });
}

fn sameOptionalSlice(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn isSparseScene(scene: protocol.Scene) bool {
    if (scene.perception != .ok) return true;
    for (scene.elements) |element| {
        if (element.source == .uia) return false;
    }
    return true;
}

fn localMachine() machines.Machine {
    return .{
        .name = machines.local_machine_name,
        .machine_id = machines.local_machine_name,
        .public_key_b64 = "",
        .platform = @tagName(builtin.os.tag),
        .paired_at = 0,
    };
}

fn resolveMachine(registry: []const machines.Machine, name: ?[]const u8, allow_local: bool) !machines.Machine {
    if (name) |explicit| {
        if (allow_local and std.mem.eql(u8, explicit, machines.local_machine_name)) return localMachine();
        for (registry) |machine| if (std.mem.eql(u8, machine.name, explicit)) return machine;
        return error.MachineNotPaired;
    }
    return switch (registry.len) {
        0 => if (allow_local) localMachine() else error.NoPairedMachines,
        1 => registry[0],
        else => error.MachineRequired,
    };
}

fn machinesText(alloc: std.mem.Allocator, registry: []const machines.Machine, active: ?[]const u8, allow_local: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var count: usize = 0;
    if (allow_local) {
        const local = localMachine();
        try out.writer.print("{s}: {s} ({s}){s}", .{ local.name, local.machine_id, local.platform, if (active != null and std.mem.eql(u8, active.?, local.name)) " [active]" else "" });
        count += 1;
    }
    if (count == 0 and registry.len == 0) try out.writer.writeAll("no paired machines; run reirin-computer agent pair on the target, then reirin computer pair <name>");
    for (registry) |machine| {
        if (count > 0) try out.writer.writeByte('\n');
        try out.writer.print("{s}: {s} ({s}){s}", .{ machine.name, machine.machine_id, machine.platform, if (active != null and std.mem.eql(u8, active.?, machine.name)) " [active]" else "" });
        count += 1;
    }
    return out.toOwnedSlice();
}

fn computerErrorText(err: anyerror) []const u8 {
    return switch (err) {
        error.ComputerTimedOut, error.Timeout => "the remote computer did not finish in time; observe again and check that its agent is running and the desktop is responsive",
        error.ComputerKeepaliveTimedOut, error.ComputerKeepaliveFailed => "the remote computer connection stopped answering keepalives and was closed; the next action reconnects, so observe again before using screenshot coordinates",
        error.MachineOffline => "the paired machine remained offline while reconnecting; start reirin-computer agent run on the target and check its gateway connection, then retry",
        error.MachineBusy => "the paired machine is still controlled by another session; stop that session or wait for it to disconnect, then retry",
        error.ComputerGatewayUnavailable => "the computer gateway is unavailable; check its service and the configured gateway URL, then retry",
        error.ComputerGatewayAuthenticationRequired => "the computer gateway requires authentication; sign in with /login or check the configured gateway token",
        error.ComputerConnectionClosed, error.ConnectionClosed, error.EndOfStream => "the remote computer connection closed; check that its agent is running, then observe again before sending input",
        error.ComputerProtocolViolation, error.InvalidHelperResponse => "the remote computer returned an invalid response; restart the target agent and check that controller and agent versions match",
        error.ComputerVirtualDesktopUnavailable => client_mod.virtual_desktop_unavailable_message,
        error.LaunchRequiresExecutableExtension => "launch requires an explicit executable filename with extension, for example msedge.exe; pass the .exe name, not an extensionless app name",
        error.NoSnapshot => "no current observation is available; observe the machine before using coordinates",
        error.StaleSnapshot => "stale_snapshot: observe the window again before using its elements",
        error.NoSuchElement => "no_such_element: the token does not identify an element on this machine",
        error.Unsupported => "unsupported: the machine does not support this operation",
        error.DesktopLocked => "desktop_locked: screen saver or lock screen is active; someone at this machine must dismiss it",
        error.LocalComputerUnsupported => "local desktop control is only available on Linux and macOS",
        error.HelperExecutableNotFound => "reirin-computer executable was not found beside reirin; build or install reirin-computer, then retry",
        error.LocalComputerConnectTimeout => "the local reirin-computer helper did not become ready in time; check that the desktop session is active and retry",
        error.LocalEndpointUnsafe => "the local computer socket directory or permissions are unsafe; ensure private 0700/0600 permissions owned by the current user",
        else => @errorName(err),
    };
}

fn failureResult(alloc: std.mem.Allocator, failure: protocol.Failure) !contract.ActionResult {
    return .{ .text = try std.fmt.allocPrint(alloc, "{s}: {s}", .{ @tagName(failure.code), failure.message }), .failed = true };
}

fn captureError(code: protocol.ErrorCode) anyerror {
    return switch (code) {
        .permission_denied => error.PermissionDenied,
        .unsupported_wayland => error.UnsupportedWayland,
        .unsupported => error.Unsupported,
        .no_display => error.NoDisplay,
        .out_of_bounds => error.OutOfBounds,
        .cancelled => error.Cancelled,
        .desktop_locked => error.DesktopLocked,
        .timeout => error.Timeout,
        else => error.CaptureFailed,
    };
}

fn resolveWindow(windows: []const protocol.Window, target: ?u64) !?protocol.Window {
    if (target) |id| {
        for (windows) |window| if (window.id == id) return window;
        return error.NoSuchWindow;
    }
    for (windows) |window| if (window.focused) return window;
    return null;
}

fn resolvePointWindow(windows: []const protocol.Window, point: protocol.Point, explicit: ?u64) !?protocol.Window {
    if (explicit) |id| {
        const window = (try resolveWindow(windows, id)).?;
        if (!window.frame.contains(point)) return error.OutOfBounds;
        return window;
    }
    // The bound helper recipient check is authoritative: stale or ambiguous
    // frames can only refuse input, never redirect it to an unapproved window.
    var index = windows.len;
    while (index > 0) {
        index -= 1;
        const window = windows[index];
        if (!window.minimized and window.frame.contains(point)) return window;
    }
    return error.NoSuchWindow;
}

fn chooseDisplay(displays: []const protocol.Display, target: ?protocol.Window) ?u32 {
    if (target) |window| {
        const center_x = @as(i64, window.frame.x) + window.frame.width / 2;
        const center_y = @as(i64, window.frame.y) + window.frame.height / 2;
        if (std.math.cast(i32, center_x)) |x| {
            if (std.math.cast(i32, center_y)) |y| {
                for (displays) |display| if (display.frame.contains(.{ .x = x, .y = y })) return display.id;
            }
        }
        var greatest: u64 = 0;
        var selected: ?u32 = null;
        for (displays) |display| {
            const width = @max(@as(i64, 0), @min(@as(i64, window.frame.x) + window.frame.width, @as(i64, display.frame.x) + display.frame.width) - @max(@as(i64, window.frame.x), display.frame.x));
            const height = @max(@as(i64, 0), @min(@as(i64, window.frame.y) + window.frame.height, @as(i64, display.frame.y) + display.frame.height) - @max(@as(i64, window.frame.y), display.frame.y));
            const area = @as(u64, @intCast(width)) * @as(u64, @intCast(height));
            if (area > greatest) {
                greatest = area;
                selected = display.id;
            }
        }
        if (selected) |display| return display;
    }
    for (displays) |display| if (display.primary) return display.id;
    return if (displays.len > 0) displays[0].id else null;
}

fn windowsText(alloc: std.mem.Allocator, windows: []const protocol.Window) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    if (windows.len == 0) try out.writer.writeAll("no visible windows");
    for (windows, 0..) |window, index| {
        if (index > 0) try out.writer.writeByte('\n');
        try out.writer.print("{d}: {s} | {s}{s}{s}", .{ window.id, window.app, window.title, if (window.focused) " [focused]" else "", if (window.protected) " [protected]" else "" });
    }
    return out.toOwnedSlice();
}

fn imageText(alloc: std.mem.Allocator, image: protocol.Image) ![]const u8 {
    return std.fmt.allocPrint(alloc, "view: {d}x{d}; source [{d}, {d}, {d}, {d}]; coordinates remain in the latest observation", .{ image.width, image.height, image.source.x, image.source.y, image.source.width, image.source.height });
}

fn chordKeys(alloc: std.mem.Allocator, chord: []const u8) ![]const []const u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, chord, '+');
    while (parts.next()) |part| {
        const key = std.mem.trim(u8, part, " \t");
        if (key.len == 0) return error.InvalidChord;
        const normalized = try std.ascii.allocLowerString(alloc, key);
        try keys.append(alloc, normalized);
    }
    return keys.toOwnedSlice(alloc);
}

fn secondsToMilliseconds(seconds: f64) !u32 {
    if (!std.math.isFinite(seconds) or seconds < 0 or seconds > 300) return error.InvalidDuration;
    return @intFromFloat(@round(seconds * 1000));
}

const TestGate = struct {
    calls: usize = 0,
    expected_target: ?[]const u8 = null,
    denial: bool = false,

    fn check(raw: *anyopaque, alloc: std.mem.Allocator, _: []const u8, target: []const u8, _: []const u8, observation: bool) !AdmissionResult {
        const self: *TestGate = @ptrCast(@alignCast(raw));
        try std.testing.expect(observation);
        if (self.expected_target) |expected| try std.testing.expectEqualStrings(expected, target);
        self.calls += 1;
        return if (self.denial) .{ .denial = try alloc.dupe(u8, "held exact machine action"), .review_feedback = true } else .{};
    }

    fn admission(self: *TestGate) Admission {
        return .{ .context = self, .check_fn = check };
    }
};

fn addTestMachine(name: []const u8, id: []const u8) !void {
    try machines.add(std.testing.allocator, .{ .name = name, .machine_id = id, .public_key_b64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", .platform = "linux", .paired_at = 1 });
}

test "computer remote runtime fails closed and halts without registry or connection" {
    var runtime = Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();
    const actions = [_]contract.Action{
        .{ .json = "{\"action\":\"type\",\"text\":\"secret\"}", .op = .{ .type = .{ .text = "secret" } } },
        .{ .json = "{\"action\":\"windows\"}", .op = .{ .windows = {} } },
    };
    var batch = try runtime.execute(std.testing.allocator, &actions, null, null, 0);
    defer batch.deinit();
    try std.testing.expectEqualStrings("desktop action admission is unavailable", batch.results[0].text);
    try std.testing.expect(batch.results[0].failed);
    try std.testing.expectEqualStrings(contract.halt_note, batch.results[1].text);
    try std.testing.expectEqual(@as(usize, 0), runtime.states.items.len);
}

test "computer remote runtime lists and selects registry machines without relay access" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try addTestMachine("buildbox", "m_0123456789abcdef");
    var runtime = Runtime.init(alloc, .{});
    defer runtime.deinit();
    var gate = TestGate{ .expected_target = "buildbox/*" };
    const actions = [_]contract.Action{
        .{ .json = "{\"action\":\"machines\"}", .op = .machines },
        .{ .json = "{\"action\":\"use\"}", .op = .use },
        .{ .json = "{\"action\":\"machines\"}", .op = .machines },
    };
    var batch = try runtime.execute(alloc, &actions, gate.admission(), null, 8);
    defer batch.deinit();
    for (batch.results) |result| try std.testing.expect(!result.failed);
    try std.testing.expectEqualStrings("buildbox", runtime.active_machine.?);
    try std.testing.expectEqualStrings("buildbox", batch.results[1].machine.?);
    try std.testing.expect(std.mem.find(u8, batch.results[2].text, "[active]") != null);
    try std.testing.expectEqual(@as(usize, 3), gate.calls);
    try std.testing.expectEqual(@as(usize, 0), runtime.states.items.len);
    runtime.shutdown();
    try std.testing.expectEqualStrings("buildbox", batch.results[1].machine.?);
    try std.testing.expect(runtime.active_machine == null);
}

test "computer remote runtime requires explicit names even after use when multiple are paired" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try addTestMachine("buildbox", "m_0123456789abcdef");
    try addTestMachine("workstation", "m_fedcba9876543210");
    var runtime = Runtime.init(alloc, .{});
    defer runtime.deinit();
    var gate = TestGate{ .expected_target = "buildbox/*" };
    const actions = [_]contract.Action{
        .{ .json = "{\"action\":\"use\",\"machine\":\"buildbox\"}", .machine = "buildbox", .op = .use },
        .{ .json = "{\"action\":\"windows\"}", .op = .windows },
        .{ .json = "{\"action\":\"use\",\"machine\":\"workstation\"}", .machine = "workstation", .op = .use },
    };
    var batch = try runtime.execute(alloc, &actions, gate.admission(), null, 9);
    defer batch.deinit();
    try std.testing.expect(!batch.results[0].failed);
    try std.testing.expectEqualStrings("windows: MachineRequired: specify machine using a paired name from desktop machines", batch.results[1].text);
    try std.testing.expectEqualStrings(contract.halt_note, batch.results[2].text);
    try std.testing.expectEqualStrings("buildbox", runtime.active_machine.?);
    try std.testing.expectEqual(@as(usize, 1), gate.calls);
    try std.testing.expectEqual(@as(usize, 0), runtime.states.items.len);
}

test "computer remote runtime denied machine selection keeps exact failure and review feedback" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try addTestMachine("buildbox", "m_0123456789abcdef");
    var runtime = Runtime.init(alloc, .{});
    defer runtime.deinit();
    var gate = TestGate{ .expected_target = "buildbox/*", .denial = true };
    var batch = try runtime.execute(alloc, &.{
        .{ .json = "{\"action\":\"use\"}", .op = .use },
        .{ .json = "{\"action\":\"machines\"}", .op = .machines },
    }, gate.admission(), null, 10);
    defer batch.deinit();
    try std.testing.expect(batch.review_feedback);
    try std.testing.expectEqualStrings("held exact machine action", batch.results[0].text);
    try std.testing.expectEqualStrings("buildbox", batch.results[0].machine.?);
    try std.testing.expectEqualStrings(contract.halt_note, batch.results[1].text);
    try std.testing.expect(runtime.active_machine == null);
    try std.testing.expectEqual(@as(usize, 0), runtime.states.items.len);
}

test "computer runtime cancelled batches never connect, and unknown or remote names create no session" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var runtime = Runtime.init(alloc, .{});
    defer runtime.deinit();
    var gate = TestGate{};
    var cancelled = std.atomic.Value(bool).init(true);
    var cancelled_batch = try runtime.execute(alloc, &.{
        .{ .json = "{}", .op = .windows },
        .{ .json = "{}", .op = .machines },
    }, gate.admission(), &cancelled, 1);
    defer cancelled_batch.deinit();
    try std.testing.expect(cancelled_batch.results[0].failed);
    try std.testing.expectEqualStrings(contract.halt_note, cancelled_batch.results[1].text);

    var empty = try runtime.execute(alloc, &.{.{ .json = "{}", .op = .windows }}, gate.admission(), null, 1);
    defer empty.deinit();
    try std.testing.expect(empty.results[0].failed);
    try addTestMachine("buildbox", "m_0123456789abcdef");
    var unknown = try runtime.execute(alloc, &.{.{ .json = "{}", .machine = "unpaired", .op = .windows }}, gate.admission(), null, 1);
    defer unknown.deinit();
    try std.testing.expect(unknown.results[0].failed);
    try std.testing.expect(unknown.results[0].machine == null);
    var unavailable = try runtime.execute(alloc, &.{.{ .json = "{}", .op = .windows }}, gate.admission(), null, 1);
    defer unavailable.deinit();
    try std.testing.expect(unavailable.results[0].failed);
    try std.testing.expectEqualStrings("buildbox", unavailable.results[0].machine.?);
    try std.testing.expectEqual(@as(usize, 0), runtime.states.items.len);
    try std.testing.expectEqual(@as(usize, 0), gate.calls);
}

test "computer scenes retain machine-local tokens and invalidate same-window snapshots" {
    const alloc = std.testing.allocator;
    var first = MachineState{ .name = "first", .client = undefined };
    defer {
        first.clearScenes();
        first.scenes.deinit(alloc);
    }
    var second = MachineState{ .name = "second", .client = undefined };
    defer {
        second.clearScenes();
        second.scenes.deinit(alloc);
    }
    const source = "{\"id\":1,\"result\":{\"scene\":{\"snapshot\":1,\"window\":42,\"source\":{\"x\":0,\"y\":0,\"width\":100,\"height\":100},\"elements\":[{\"index\":3,\"role\":\"button\",\"text\":\"Apply\",\"frame\":{\"x\":0,\"y\":0,\"width\":20,\"height\":20},\"source\":\"uia\",\"node\":3}],\"perception\":\"ok\"}}}";
    try first.retainScene(alloc, try std.json.parseFromSlice(protocol.Response, alloc, source, .{ .allocate = .alloc_always }), 1);
    try std.testing.expectEqual(@as(?u64, 42), (try first.resolveElement("s1:3")).window);
    try std.testing.expectError(error.NoSuchElement, second.resolveElement("s1:3"));
    try std.testing.expectError(error.NoSuchElement, first.resolveElement("s1:4"));
    const newer = "{\"id\":2,\"result\":{\"scene\":{\"snapshot\":2,\"window\":42,\"source\":{\"x\":0,\"y\":0,\"width\":100,\"height\":100},\"elements\":[],\"perception\":\"ok\"}}}";
    try first.retainScene(alloc, try std.json.parseFromSlice(protocol.Response, alloc, newer, .{ .allocate = .alloc_always }), 2);
    try std.testing.expectError(error.StaleSnapshot, first.resolveElement("s1:3"));
    try std.testing.expectError(error.NoSuchElement, first.resolveElement("s2:3"));
    first.clearScenes();
    try first.retainScene(alloc, try std.json.parseFromSlice(protocol.Response, alloc, source, .{ .allocate = .alloc_always }), 3);
    try std.testing.expectError(error.StaleSnapshot, first.resolveElement("s1:3"));
    try std.testing.expectEqual(@as(u32, 1), (try first.resolveElement("s3:3")).wire_snapshot);
}

test "cu v2 scene text distinguishes perception notes from OCR unavailability" {
    const source = protocol.Rect{ .x = 0, .y = 0, .width = 800, .height = 600 };
    const snapshot = contract.Snapshot{ .display = 1, .generation = 1, .source = source, .width = 800, .height = 600 };
    const elements = [_]protocol.SceneElement{
        .{ .index = 1, .role = "text", .text = "Play", .frame = .{ .x = 10, .y = 20, .width = 50, .height = 30 }, .source = .ocr },
    };
    const cases = [_]struct {
        state: protocol.PerceptionState,
        reason: []const u8,
        expected: []const u8,
        unwanted: []const u8,
        image_hint: bool,
    }{
        .{ .state = .ok, .reason = "ask failed", .expected = "perception notes: \"ask failed\"\n", .unwanted = "perception unavailable:", .image_hint = false },
        .{ .state = .unavailable, .reason = "OCR reply invalid", .expected = "perception unavailable: \"OCR reply invalid\"; use image:true for pixels\n", .unwanted = "perception notes:", .image_hint = true },
    };
    for (cases) |case| {
        const text = try sceneText(std.testing.allocator, "game", .{
            .snapshot = 7,
            .source = source,
            .elements = &elements,
            .perception = case.state,
            .perception_error = case.reason,
        }, snapshot);
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.find(u8, text, case.expected) != null);
        try std.testing.expect(std.mem.find(u8, text, case.unwanted) == null);
        try std.testing.expectEqual(case.image_hint, std.mem.find(u8, text, "image:true") != null);
        try std.testing.expect(std.mem.find(u8, text, "s7:1 text \"Play\" [10,20,60,50]") != null);
    }
}

test "cu v2 scene text preserves OCR choice roles through the protocol" {
    const alloc = std.testing.allocator;
    const response = try protocol.decodeFrame(protocol.Response, alloc,
        \\{"id":1,"result":{"scene":{"snapshot":7,"source":{"x":0,"y":0,"width":800,"height":600},"elements":[{"index":1,"role":"choice","text":"......早安......","frame":{"x":250,"y":210,"width":86,"height":20},"source":"ocr"},{"index":2,"role":"text","text":"Narration","frame":{"x":100,"y":450,"width":300,"height":30},"source":"ocr"}],"perception":"ok"}}}
    );
    defer response.deinit();
    const scene = response.value.result.?.scene;
    const snapshot = contract.Snapshot{ .display = 1, .generation = 1, .source = scene.source, .width = 800, .height = 600 };
    const text = try sceneText(alloc, "game", scene, snapshot);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "s7:1 choice \"......早安......\" [250,210,336,230] clickable [ocr]\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "s7:2 text \"Narration\" [100,450,400,480] clickable [ocr]\n") != null);
}

test "computer recovery messages explain safe next steps" {
    const cases = [_]struct { err: anyerror, recovery: []const u8 }{
        .{ .err = error.ComputerTimedOut, .recovery = "observe again" },
        .{ .err = error.MachineOffline, .recovery = "agent run" },
        .{ .err = error.MachineBusy, .recovery = "another session" },
        .{ .err = error.ComputerConnectionClosed, .recovery = "observe again" },
        .{ .err = error.ComputerKeepaliveTimedOut, .recovery = "observe again" },
        .{ .err = error.ComputerProtocolViolation, .recovery = "versions match" },
        .{ .err = error.NoSnapshot, .recovery = "observe the machine" },
    };
    for (cases) |case| {
        const text = computerErrorText(case.err);
        try std.testing.expect(std.mem.find(u8, text, case.recovery) != null);
        try std.testing.expect(std.mem.find(u8, text, @errorName(case.err)) == null);
    }
}

test "computer launch admission uses Windows executable basename before opening a session" {
    const Gate = struct {
        expected: []const u8,
        calls: usize = 0,

        fn check(raw: *anyopaque, alloc: std.mem.Allocator, json: []const u8, target: []const u8, title: []const u8, observation: bool) !AdmissionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(!observation);
            try std.testing.expectEqualStrings(self.expected, target);
            try std.testing.expectEqualStrings("", title);
            try std.testing.expect(std.mem.find(u8, json, "launch") != null);
            self.calls += 1;
            return .{ .denial = try alloc.dupe(u8, "launch held") };
        }
    };
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    // Admission reads registry state; durable pairing publication is covered
    // by machines.zig and need not fsync this read-only fixture.
    try home.tmp.dir.createDirPath(io_mod.getIo(), ".reirin/computer");
    var registry_file = try home.tmp.dir.createFile(io_mod.getIo(), ".reirin/computer/machines.json", .{ .permissions = io_mod.private_file_permissions });
    defer registry_file.close(io_mod.getIo());
    try registry_file.writeStreamingAll(io_mod.getIo(),
        \\{"machines":[{"name":"win11","machine_id":"m_0123456789abcdef","public_key_b64":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","platform":"linux","paired_at":1}]}
    );
    var runtime = Runtime.init(alloc, .{ .virtual_desktop = true });
    defer runtime.deinit();
    for ([_]struct { app: []const u8, target: []const u8 }{
        .{ .app = "msedge.exe", .target = "win11/msedge.exe" },
        .{ .app = "C:\\Program Files\\Browser\\MSEdge.EXE", .target = "win11/MSEdge.EXE" },
        .{ .app = "C:/Windows/notepad.exe", .target = "win11/notepad.exe" },
    }) |case| {
        var gate = Gate{ .expected = case.target };
        const actions = [_]contract.Action{.{ .json = "{\"action\":\"launch\"}", .op = .{ .launch = .{ .app = case.app } } }};
        var batch = try runtime.execute(alloc, &actions, .{ .context = &gate, .check_fn = Gate.check }, null, 1);
        defer batch.deinit();
        try std.testing.expectEqual(@as(usize, 1), gate.calls);
        try std.testing.expectEqualStrings("launch held", batch.results[0].text);
        try std.testing.expect(batch.results[0].failed);
        try std.testing.expectEqual(@as(usize, 0), runtime.states.items.len);
    }
}

test "computer runtime resolves built-in local machine according to allow_local and pairing precedence" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);

    // Disabled by default: local is not resolved and empty registry yields NoPairedMachines.
    try std.testing.expectError(error.NoPairedMachines, resolveMachine(&.{}, null, false));
    try std.testing.expectError(error.MachineNotPaired, resolveMachine(&.{}, machines.local_machine_name, false));

    // Enabled: empty registry defaults to local; explicit local always resolves.
    const resolved_default = try resolveMachine(&.{}, null, true);
    try std.testing.expectEqualStrings(machines.local_machine_name, resolved_default.name);
    try std.testing.expectEqualStrings(machines.local_machine_name, resolved_default.machine_id);
    try std.testing.expectEqualStrings("", resolved_default.public_key_b64);
    try std.testing.expectEqualStrings(@tagName(builtin.os.tag), resolved_default.platform);

    const paired_one = [_]machines.Machine{.{ .name = "buildbox", .machine_id = "m_0123456789abcdef", .public_key_b64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", .platform = "linux", .paired_at = 1 }};
    try std.testing.expectEqualStrings("buildbox", (try resolveMachine(&paired_one, null, true)).name);
    try std.testing.expectEqualStrings(machines.local_machine_name, (try resolveMachine(&paired_one, machines.local_machine_name, true)).name);

    const paired_two = [_]machines.Machine{
        paired_one[0],
        .{ .name = "workstation", .machine_id = "m_fedcba9876543210", .public_key_b64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", .platform = "linux", .paired_at = 2 },
    };
    try std.testing.expectError(error.MachineRequired, resolveMachine(&paired_two, null, true));
    try std.testing.expectEqualStrings(machines.local_machine_name, (try resolveMachine(&paired_two, machines.local_machine_name, true)).name);

    if (comptime local_endpoint.supported()) {
        var runtime = Runtime.init(alloc, .{ .allow_local = true });
        defer runtime.deinit();
        var gate = TestGate{ .expected_target = "local/*" };
        var batch = try runtime.execute(alloc, &.{
            .{ .json = "{\"action\":\"machines\"}", .op = .machines },
            .{ .json = "{\"action\":\"use\"}", .op = .use },
            .{ .json = "{\"action\":\"machines\"}", .op = .machines },
        }, gate.admission(), null, 1);
        defer batch.deinit();
        for (batch.results) |res| try std.testing.expect(!res.failed);
        try std.testing.expectEqualStrings("local", runtime.active_machine.?);
        try std.testing.expect(std.mem.find(u8, batch.results[2].text, "local: local (") != null);
        try std.testing.expect(std.mem.find(u8, batch.results[2].text, "[active]") != null);
        const active = try runtime.activeMachine(alloc);
        defer alloc.free(active);
        try std.testing.expectEqualStrings("local", active);
    }
}

test "computer observe auto-captures on sparse scenes over local transport and fails open" {
    try test_tier.requireSlow();
    if (comptime !local_endpoint.supported()) return test_tier.skip(.platform_unsupported, "local Unix socket runtime test requires Linux or macOS");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "p", .fromMode(0o700));
    var priv_dir = try tmp.dir.openDir(io, "p", .{ .iterate = true });
    defer priv_dir.close(io);
    try priv_dir.setPermissions(io, .fromMode(0o700));
    const priv_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "p");
    defer alloc.free(priv_path);
    const sock_path = try std.fs.path.join(alloc, &.{ priv_path, "c.sock" });
    defer alloc.free(sock_path);
    if (sock_path.len >= std.Io.net.UnixAddress.max_len) return;

    const SceneMode = enum(u8) { unavailable_with_uia, ok_ocr_only, ok_with_uia, unavailable_capture_fails };
    const LocalHelper = struct {
        const source: protocol.Rect = .{ .x = 0, .y = 0, .width = 800, .height = 600 };
        io_backend: std.Io.Threaded = .init_single_threaded,
        listener: std.Io.net.Server,
        thread: ?std.Thread = null,
        failure: ?anyerror = null,
        mode: std.atomic.Value(u8) = .init(@intFromEnum(SceneMode.unavailable_with_uia)),
        captures: std.atomic.Value(u32) = .init(0),

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            const server_io = self.io_backend.io();
            const stream = try self.listener.accept(server_io);
            defer stream.close(server_io);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(server_io, &read_buf);
            var writer = stream.writer(server_io, &.{});
            var snap: u32 = 1;
            while (true) {
                var line: std.ArrayList(u8) = .empty;
                defer line.deinit(std.testing.allocator);
                while (true) {
                    const byte = reader.interface.takeByte() catch |err| switch (err) {
                        error.EndOfStream => return,
                        else => return err,
                    };
                    if (byte == '\n') break;
                    try line.append(std.testing.allocator, byte);
                }
                var parsed = try protocol.decodeFrame(protocol.Request, std.testing.allocator, line.items);
                defer parsed.deinit();
                const req = parsed.value;
                const current_mode: SceneMode = @enumFromInt(self.mode.load(.acquire));
                const response: protocol.Response = switch (req.op) {
                    .hello => .{ .id = req.id, .result = .{ .hello = .{
                        .protocol = protocol.version,
                        .helper_version = "sparse-test",
                        .platform = .linux,
                        .session = "x11",
                        .displays = &.{.{ .id = 1, .frame = source, .primary = true }},
                        .permissions = .{ .screen_capture = .granted, .input = .granted, .accessibility = .granted },
                        .capabilities = .{ .tree = true, .element_actions = true, .unicode_text = true, .jpeg = false },
                    } } },
                    .windows => .{ .id = req.id, .result = .{ .windows = &.{.{ .id = 9, .app = "game", .title = "Canvas", .frame = source, .focused = true }} } },
                    .observe => blk: {
                        const s = snap;
                        snap += 1;
                        const scene: protocol.Scene = switch (current_mode) {
                            .unavailable_with_uia, .unavailable_capture_fails => .{
                                .snapshot = s,
                                .window = 9,
                                .source = source,
                                .elements = &.{.{ .index = 1, .role = "button", .text = "OK", .frame = .{ .x = 10, .y = 10, .width = 40, .height = 20 }, .source = .uia, .node = 1 }},
                                .perception = .unavailable,
                                .perception_error = "no gateway",
                            },
                            .ok_ocr_only => .{
                                .snapshot = s,
                                .window = 9,
                                .source = source,
                                .elements = &.{.{ .index = 1, .role = "text", .text = "Start", .frame = .{ .x = 20, .y = 20, .width = 60, .height = 20 }, .source = .ocr }},
                                .perception = .ok,
                            },
                            .ok_with_uia => .{
                                .snapshot = s,
                                .window = 9,
                                .source = source,
                                .elements = &.{.{ .index = 1, .role = "button", .text = "Apply", .frame = .{ .x = 10, .y = 10, .width = 40, .height = 20 }, .source = .uia, .node = 1 }},
                                .perception = .ok,
                            },
                        };
                        break :blk .{ .id = req.id, .result = .{ .scene = scene } };
                    },
                    .capture => blk: {
                        _ = self.captures.fetchAdd(1, .acq_rel);
                        if (current_mode == .unavailable_capture_fails) {
                            break :blk .{ .id = req.id, .@"error" = .{ .code = .internal, .message = "capture failed" } };
                        }
                        break :blk .{ .id = req.id, .result = .{ .image = .{
                            .format = .png,
                            .data = "iVBORw0KGgo=",
                            .width = 400,
                            .height = 300,
                            .source = source,
                        } } };
                    },
                    .release_all, .cancel => .{ .id = req.id, .result = .{ .done = .{} } },
                    else => return error.UnexpectedSparseTestOp,
                };
                const frame = try protocol.encodeFrame(std.testing.allocator, response);
                defer std.testing.allocator.free(frame);
                writer.interface.writeAll(frame) catch return writer.err orelse error.WriteFailed;
            }
        }
    };

    var helper: LocalHelper = .{ .listener = undefined };
    const address = try std.Io.net.UnixAddress.init(sock_path);
    helper.listener = try address.listen(helper.io_backend.io(), .{});
    defer helper.listener.deinit(helper.io_backend.io());
    try priv_dir.setFilePermissions(io, "c.sock", .fromMode(0o600), .{ .follow_symlinks = false });
    helper.thread = try io_mod.spawnThread(.{}, LocalHelper.run, .{&helper});
    defer if (helper.thread) |thread| thread.join();

    var runtime = Runtime.init(alloc, .{ .allow_local = true, .local_socket_path = sock_path });
    defer runtime.deinit();
    var gate = TestGate{ .expected_target = "local/game" };
    const observe_action = [_]contract.Action{.{ .json = "{\"action\":\"observe\",\"window\":9}", .op = .{ .observe = .{ .window = 9 } } }};
    const sparse_limits: CaptureLimits = .{ .max_long_edge = 400, .max_pixels = 120_000, .automatic_capture = false, .auto_image_on_sparse_scene = true };

    // 1. perception == .unavailable -> auto-captures image.
    helper.mode.store(@intFromEnum(SceneMode.unavailable_with_uia), .release);
    {
        var batch = try runtime.executeWithCaptureLimits(alloc, &observe_action, gate.admission(), null, 1, sparse_limits);
        defer batch.deinit();
        try std.testing.expect(!batch.results[0].failed);
        try std.testing.expectEqual(@as(usize, 1), batch.results[0].images.len);
        try std.testing.expectEqualStrings("iVBORw0KGgo=", batch.results[0].images[0].data);
        try std.testing.expectEqual(@as(u32, 1), helper.captures.load(.acquire));
    }

    // 2. perception == .ok but no UIA elements (OCR-only) -> auto-captures image.
    helper.mode.store(@intFromEnum(SceneMode.ok_ocr_only), .release);
    {
        var batch = try runtime.executeWithCaptureLimits(alloc, &observe_action, gate.admission(), null, 1, sparse_limits);
        defer batch.deinit();
        try std.testing.expect(!batch.results[0].failed);
        try std.testing.expectEqual(@as(usize, 1), batch.results[0].images.len);
        try std.testing.expectEqual(@as(u32, 2), helper.captures.load(.acquire));
    }

    // 3. perception == .ok AND has UIA element -> does NOT auto-capture.
    helper.mode.store(@intFromEnum(SceneMode.ok_with_uia), .release);
    {
        var batch = try runtime.executeWithCaptureLimits(alloc, &observe_action, gate.admission(), null, 1, sparse_limits);
        defer batch.deinit();
        try std.testing.expect(!batch.results[0].failed);
        try std.testing.expectEqual(@as(usize, 0), batch.results[0].images.len);
        try std.testing.expectEqual(@as(u32, 2), helper.captures.load(.acquire));
    }

    // 4. capture failure fails open: text observation succeeds without image.
    helper.mode.store(@intFromEnum(SceneMode.unavailable_capture_fails), .release);
    {
        var batch = try runtime.executeWithCaptureLimits(alloc, &observe_action, gate.admission(), null, 1, sparse_limits);
        defer batch.deinit();
        try std.testing.expect(!batch.results[0].failed);
        try std.testing.expectEqual(@as(usize, 0), batch.results[0].images.len);
        try std.testing.expect(std.mem.find(u8, batch.results[0].text, "perception=unavailable") != null);
        try std.testing.expectEqual(@as(u32, 3), helper.captures.load(.acquire));
    }

    // 5. auto_image_on_sparse_scene == false -> does NOT auto-capture even when perception == .unavailable.
    helper.mode.store(@intFromEnum(SceneMode.unavailable_with_uia), .release);
    {
        var batch = try runtime.executeWithCaptureLimits(alloc, &observe_action, gate.admission(), null, 1, .{ .max_long_edge = 400, .max_pixels = 120_000, .automatic_capture = false, .auto_image_on_sparse_scene = false });
        defer batch.deinit();
        try std.testing.expect(!batch.results[0].failed);
        try std.testing.expectEqual(@as(usize, 0), batch.results[0].images.len);
        try std.testing.expectEqual(@as(u32, 3), helper.captures.load(.acquire));
    }

    runtime.shutdown();
    helper.thread.?.join();
    helper.thread = null;
    if (helper.failure) |err| return err;
}
