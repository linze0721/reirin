//! Interactive terminal client. Session execution, credentials, persistence, and
//! product decisions live in the daemon; only terminal presentation is local.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const ui_wake = @import("../shared/ui_wake.zig");
const i18n = @import("../i18n/i18n.zig");
const cli_surface = @import("../cli/cli_surface.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const app_lifecycle = @import("app_lifecycle.zig");
const connection_mod = @import("../../client/connection.zig");
const store_mod = @import("../../client/store.zig");
const blob_fetch_mod = @import("../../client/blob_fetch.zig");
const core_input = @import("../input/runtime.zig");
const terminal_input = @import("../../ui/input/runtime.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const assistant_pacer = @import("../../ui/assistant/pacer.zig");
const event_loop = @import("../../ui/event_loop.zig");
const ui_render = @import("../../ui/render.zig");
const daemon_render = @import("../../ui/daemon_render.zig");
const daemon_input = @import("../../ui/daemon_input.zig");
const daemon_surfaces = @import("../../ui/daemon_surfaces.zig");
const daemon_catalogs = @import("../../ui/daemon_catalogs.zig");
const tsp_root = @import("../../ui/tsp/root.zig");
const notification_sound = @import("../notifications/sound.zig");
const notification_contract = @import("../notifications/notification_contract.zig");
const motion_level = @import("../config/motion_level.zig");
const PreframePresentation = @import("preframe_presentation.zig").PreframePresentation;
const intent_mod = @import("daemon_intents.zig");
const session_messages = @import("../i18n/messages/app_sessions.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const failure_text = @import("../daemon/failure_text.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const OwnedValue = std.json.Parsed(Value);
var resize_interlock: shell_runtime.ResizeApprovalInterlock = .{};
const FullAccessWarningState = enum { unseen, due, sent };
/// Upper bound on admitting a startup resume before the first frame; it
/// covers launching a cold daemon and loading a long session.
const startup_resume_wait_ms = 10_000;
var full_access_warning_state: FullAccessWarningState = .unseen;

pub const App = struct {
    const Self = @This();
    const Renderer = daemon_render.Runtime(Self);
    const Input = daemon_input.Runtime(Self);
    const Surfaces = daemon_surfaces.Runtime(Self);
    const Settings = @import("../../ui/daemon_catalog_settings.zig").Runtime(Self);
    const Intents = intent_mod.Runtime(Self);
    const TspBridge = tsp_root.app_bridge.Runtime(Self);
    /// Same selection as the composition root: WASM builds are restricted JS hosts.
    pub const host_profile = if (@import("../hosts/target.zig").is_wasm) @import("../hosts/runtime_profile.zig").wasm else @import("../hosts/runtime_profile.zig").native;
    const BlobFetch = blob_fetch_mod.Runtime(Self);
    pub const NotificationSink = struct {
        context: *anyopaque,
        play_fn: *const fn (*anyopaque, bool, notification_sound.Cue) void,
    };
    pub const SubmitMode = intent_mod.SubmitMode;
    pub const input_limits = daemon_input.input_limits;

    pub fn writeDomainNotice(self: *Self, notice_value: types.SemanticNotice, _: bool) !void {
        const body = try notice_value.body.render(self.alloc, self.locale);
        defer self.alloc.free(body);
        try Renderer.domain_notice(self, notice_value.topic, notice_value.tone, body);
    }

    pub fn captureImageAttachment(self: *Self, image: *types.ImageAttachment) !void {
        try Input.capture_image(self, image);
    }

    pub fn peekNextImageId(self: *const Self) usize {
        return self.input.next_image_id;
    }

    pub fn nextImageId(self: *Self) usize {
        const id = self.input.next_image_id;
        self.input.next_image_id += 1;
        return id;
    }

    pub fn clearPendingImages(self: *Self) void {
        Input.release_images(self);
    }
    const RequestKind = enum { surface, create, attach, draft, detail, child_detail, background_detail, preferences, shutdown, full_access_ack };
    const Pending = struct {
        method: []u8,
        kind: RequestKind = .surface,
        edit_generation: u64 = 0,
        block_id: ?[]u8 = null,
        child_session_id: ?[]u8 = null,
        background_turn_id: ?[]u8 = null,
        parent_session_id: ?[]u8 = null,
        session_id: ?[]u8 = null,

        fn deinit(self: *Pending, alloc: Allocator) void {
            alloc.free(self.method);
            if (self.block_id) |id| alloc.free(id);
            if (self.child_session_id) |id| alloc.free(id);
            if (self.background_turn_id) |id| alloc.free(id);
            if (self.parent_session_id) |id| alloc.free(id);
            if (self.session_id) |id| alloc.free(id);
        }
    };

    alloc: Allocator,
    terminal: shell_runtime.TerminalState = .{},
    shell: transcript_runtime.TranscriptRuntime,
    input_runtime: core_input.Runtime = .{},
    terminal_input_runtime: terminal_input.Runtime = .{},
    metrics: types.Metrics = .{},
    pacer: assistant_pacer.AssistantPacer = .{},
    stream: types.StreamState = .{},
    render: daemon_render.State = .{},
    surfaces: daemon_surfaces.State = .{},
    input: daemon_input.State = .{},
    tsp: ?tsp_root.session.Session = null,
    notification_preferences: notification_contract.Preferences = .{
        .turn_end = notification_sound.default_enabled,
        .attention_required = notification_sound.default_enabled,
    },
    notification_sink: ?NotificationSink = null,
    pending_turn_success: usize = 0,
    pending_turn_error: usize = 0,
    shutdown_inflight: ?u64 = null,
    shutdown_finished: bool = false,
    resume_handoff: ?[]u8 = null,
    immediate_wake_streak: usize = 0,
    connection: *connection_mod.Connection,
    connection_state: connection_mod.State = .connecting,
    /// Why the latest connection attempt failed; cleared once connected.
    connection_error: ?anyerror = null,
    store: store_mod.SessionStore,
    pending: std.AutoHashMapUnmanaged(u64, Pending) = .empty,
    intents: intent_mod.State = .{},
    blob_fetch: blob_fetch_mod.State = .{},
    attach_events_arena: ?std.heap.ArenaAllocator = null,
    attach_events: std.ArrayList(Value) = .empty,
    attach_app_interactions: ?Value = null,
    pending_images: std.ArrayList(types.ImageAttachment) = .empty,
    requested_resume: ?cli_surface.ResumeTarget = null,
    workspace_root: []u8,
    debug_options: @import("debug_options.zig").DebugOptions = .{},
    environment: std.process.Environ.Map,
    preframe: PreframePresentation = .{},
    should_exit: bool = false,
    locale: i18n.Locale,
    terminal_started: bool = false,
    /// The terminal hung up or was signalled away, not an explicit exit.
    terminal_lost: bool = false,
    terminal_title_hash: ?u64 = null,
    connection_started: bool = false,
    attached: bool = false,
    attach_inflight: ?u64 = null,
    selected_session: ?[]u8 = null,
    /// Settings loader error name from a rejected initialize (main prints it).
    startup_settings_error: ?[]u8 = null,
    switch_after_draft: ?[]u8 = null,
    new_after_draft: bool = false,
    create_inflight: ?u64 = null,
    create_uncertain: bool = false,
    announce_resume: bool = false,
    reset_draft_on_attach: bool = false,
    attach_changes_session: bool = false,
    attach_edit_generation: u64 = 0,
    draft_revision: u64 = 0,
    installed_draft_revision: ?u64 = null,
    /// Text of `draft_revision` as the host holds it, while known: the common
    /// base for rebasing concurrent peer edits onto local composer edits.
    draft_base: std.ArrayList(u8) = .empty,
    draft_base_known: bool = false,
    draft_dirty: bool = false,
    edit_generation: u64 = 0,
    draft_inflight: ?u64 = null,
    /// Text sent by `draft_inflight`; becomes the base once acknowledged.
    draft_sent: std.ArrayList(u8) = .empty,
    submit_inflight: ?u64 = null,

    pub fn init(alloc: Allocator, launch: *cli_surface.InteractiveLaunch) !Self {
        return init_with_backend(alloc, launch, null, null);
    }

    pub fn init_with_backend(alloc: Allocator, launch: *cli_surface.InteractiveLaunch, backend: ?connection_mod.Backend, host_profile_json: ?[]const u8) !Self {
        const workspace = try io_mod.realpathAlloc(alloc, ".");
        errdefer alloc.free(workspace);
        var environment = try io_mod.cloneEnvironMap(alloc);
        errdefer environment.deinit();
        var presentation = if (host_profile_json) |bytes|
            try PreframePresentation.load_with_host_profile(alloc, workspace, bytes)
        else
            try PreframePresentation.load(alloc, workspace, environment.get("HOME") orelse environment.get("USERPROFILE"));
        errdefer presentation.deinit(alloc);
        // The welcome paints before the host answers, so it uses the same
        // precedence the host resolves: launch flag, saved profile language,
        // then the OS locale.
        const locale = i18n.resolve_environment(launch.modifiers.language_override orelse presentation.language orelse .auto, environment.get("LC_ALL"), environment.get("LC_MESSAGES"), environment.get("LANG"));
        const pinned_locale: ?[]const u8 = if (launch.modifiers.language_override != null) @tagName(locale) else null;
        var configured = try configure_value(alloc, &environment, launch.modifiers, pinned_locale);
        defer configured.deinit();
        const connection = try connection_mod.Connection.create(alloc, .{
            .configure = configured.value,
            .debug_options = launch.debug_options,
            .backend = backend,
            .locale = pinned_locale,
            .wake_context = &ui_wake.global,
            .wake_fn = wake,
        });
        errdefer connection.destroy();
        const result = Self{
            .alloc = alloc,
            .terminal = .{ .stdin_fd = std.Io.File.stdin().handle, .locale = locale },
            .shell = blk: {
                var shell = transcript_runtime.TranscriptRuntime.init(std.Io.File.stdout());
                shell.locale = locale;
                break :blk shell;
            },
            .input_runtime = .{ .locale = locale, .picker = .{ .file_completion = .{ .raw_query = undefined, .lookup_query = undefined } } },
            .connection = connection,
            .store = store_mod.SessionStore.init(alloc),
            .workspace_root = workspace,
            .environment = environment,
            .debug_options = launch.debug_options,
            .preframe = presentation,
            .locale = locale,
            .requested_resume = launch.requested_resume,
        };
        launch.requested_resume = null;
        return result;
    }

    pub fn deinit(self: *Self) void {
        // destroy joins every transport thread before terminal/wake state dies.
        self.connection.destroy();
        self.release_terminal();
        var requests = self.pending.valueIterator();
        while (requests.next()) |pending_request| pending_request.deinit(self.alloc);
        self.pending.deinit(self.alloc);
        self.intents.deinit(self.alloc);
        self.blob_fetch.deinit(self.alloc);
        self.clear_attach_events();
        if (self.resume_handoff) |id| self.alloc.free(id);
        if (self.requested_resume) |*target| target.deinit(self.alloc);
        if (self.selected_session) |id| self.alloc.free(id);
        if (self.startup_settings_error) |name| self.alloc.free(name);
        if (self.switch_after_draft) |id| self.alloc.free(id);
        self.draft_base.deinit(self.alloc);
        self.draft_sent.deinit(self.alloc);
        for (self.pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.pending_images.deinit(self.alloc);
        self.render.deinit(self.alloc);
        if (self.tsp) |*session| {
            session.deinit(self.alloc);
            self.tsp = null;
        }
        self.surfaces.deinit(self.alloc);
        self.input.deinit(self.alloc);
        self.store.deinit();
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.preframe.deinit(self.alloc);
        self.environment.deinit();
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn run(self: *Self) !void {
        try ui_wake.global.init();
        const tsp_pref: tsp_root.probe.TspPreference = if (self.debug_options.tsp) |flag|
            (if (flag) .on else .off)
        else if (self.preframe.tsp) |setting| switch (setting) {
            .auto => .auto,
            .on => .on,
            .off => .off,
        } else .auto;
        var bootstrap = try app_lifecycle.bootstrapTerminal(.{
            .alloc = self.alloc,
            .terminal = &self.terminal,
            .shell = &self.shell,
            .metrics = &self.metrics,
            .terminal_title = ui_render.terminalTitleFor(&self.shell.stdout_file),
            .footer_rows = 4,
            .resize_handler = if (comptime builtin.os.tag == .wasi) resized_wasm else resized,
            .reirin_version = "0.0.1-dev.1",
            .animations = self.preframe.animations,
            .theme = self.preframe.theme,
            .debug_options = self.debug_options,
            .tsp_pref = tsp_pref,
        });
        const monitor = bootstrap.theme_monitor;
        if (bootstrap.tsp_outcome.hello) |hello| {
            bootstrap.tsp_outcome.hello = null;
            self.tsp = try tsp_root.session.Session.init(
                self.alloc,
                hello,
                bootstrap.tsp_outcome.tmux_title_disabled,
                self.debug_options.record_tsp,
            );
            try TspBridge.openInline(self);
        }
        self.terminal_started = true;
        self.connection.setGraphicsCapabilities(
            self.terminal.graphics_capabilities.kitty_graphics,
            self.terminal.graphics_capabilities.sixel,
        );
        // Main's bootstrap: transcript chrome (full-transcript controls) uses the launch locale.
        self.shell.setCommandOutputRenderPolicy(Renderer.shell_styles(self));
        // `self` is stable from here; Ctrl+O reads child state through it.
        self.shell.subagent_activity_resolver = Renderer.subagent_activity_resolver(self);
        // Runs last: a SIGTERM/SIGHUP exit first leaves the session like `/exit`.
        defer app_lifecycle.redeliverTerminationSignal();
        defer {
            self.connection.stop();
            self.release_terminal();
        }
        // Own theme protocol bytes even under a pinned theme; probing stays gated.
        if (self.tsp == null) self.terminal_input_runtime.terminal_theme_monitor.start();
        if (monitor and self.tsp == null) {
            self.terminal.enableThemeNotifications(self.shell.stdout_file) catch |err| {
                telemetry.log(.warn, "theme", .{}, "theme_notification_enable_failed err={s}", .{@errorName(err)});
            };
            self.terminal.requestThemeColorScheme(self.shell.stdout_file) catch |err| {
                telemetry.log(.warn, "theme", .{}, "theme_color_scheme_query_failed err={s}", .{@errorName(err)});
            };
        }
        if (self.requested_resume == null and self.tsp == null) try Renderer.present_launch_header(self);
        {
            var recording = try @import("../workspace/record_tape.zig").captureStatus(self.alloc);
            defer recording.deinit(self.alloc);
            switch (recording) {
                .active => |active| try Renderer.recording_notice(self, active.path, active.show_inline_notice),
                .inactive, .failed => {},
            }
        }
        try self.await_startup_resume();
        self.shell.render_requests.request(.first_frame);
        // flush_frame may restore an aborted attempt. Only an accepted terminal
        // commit opens the gate for launcher, socket, and background-thread work.
        try self.commit_frame();
        const loop_result = event_loop.run(self.terminal, &self.should_exit, if (comptime builtin.os.tag == .wasi) 16 else -1, .{
            .ctx = self,
            .collect_facts = collect_facts,
            .next_collected_byte = Input.loop_next_collected_byte,
            .handle_byte = Input.loop_handle_byte,
            .settle_delivery_epoch = Input.loop_settle_delivery_epoch,
            .commit_frame = loop_commit_frame,
            .poll_timeout_ms = poll_timeout,
            .wake = &ui_wake.global,
        });
        self.terminal_lost = try loop_terminal_lost(loop_result, app_lifecycle.terminationRequested());
        try self.shutdown();
    }

    /// A closed pty can end the loop before its SIGHUP lands. A hangup can
    /// also close the pty first, so the next frame write fails: that is still
    /// terminal loss, and shutdown must leave the session so an idle one
    /// parks and stops its MCP servers instead of the error skipping it.
    fn loop_terminal_lost(loop_result: anyerror!event_loop.ExitCause, termination_requested: bool) !bool {
        const exit_cause = loop_result catch |err| {
            if (!termination_requested) return err;
            telemetry.log(.info, "app", .{}, "event_loop_ended_by_termination err={s}", .{@errorName(err)});
            return true;
        };
        return exit_cause == .input_closed or termination_requested;
    }

    /// Like main, a direct startup resume is admitted before the first frame:
    /// a refused attach exits without ever drawing the composer, and the first
    /// frame publishes the restored history from the launch cursor into native
    /// scrollback. The picker and fresh sessions keep painting first.
    fn await_startup_resume(self: *Self) !void {
        if (comptime builtin.os.tag == .wasi) return;
        const target = self.requested_resume orelse return;
        if (target == .pick) return;
        try self.connection.start();
        self.connection_started = true;
        // Bounded: a slow daemon falls back to the live attach after the frame.
        const deadline = io_mod.milliTimestamp() + startup_resume_wait_ms;
        while (self.requested_resume != null and !self.should_exit) {
            if (app_lifecycle.terminationRequested()) {
                self.should_exit = true;
                return;
            }
            self.connection.poll();
            while (self.connection.next_event()) |event_value| {
                var event = event_value;
                defer event.deinit(self.alloc);
                try self.handle_event(&event);
            }
            if (self.requested_resume == null) break;
            // A lost daemon falls through to the live reconnect banner.
            if (self.connection_state == .disconnected or self.connection_state == .reconnecting or self.connection_state == .stopped or self.connection_state == .failed) return;
            if (io_mod.milliTimestamp() >= deadline) return;
            try io_mod.sleep(5 * std.time.ns_per_ms);
        }
        if (self.attached) try Renderer.publish_startup_history(self);
    }

    pub fn shutdown(self: *Self) !void {
        var sigint_guard = ExitSigintGuard.init();
        // Copied: detaching replaces the snapshot that owns the session id,
        // while the spans borrow it until finish.
        var session_buffer: [256]u8 = undefined;
        const session = if (self.session_id()) |id| if (id.len <= session_buffer.len) blk: {
            @memcpy(session_buffer[0..id.len], id);
            break :blk session_buffer[0..id.len];
        } else null else null;
        var shutdown_trace = app_lifecycle.ShutdownStageTrace.init(self.terminal_started, session);
        defer shutdown_trace.finish();
        defer {
            self.connection.stop();
            self.release_terminal();
            sigint_guard.deinit();
        }
        try Surfaces.prepare_shutdown(self);
        try self.shutdown_client();
        self.release_terminal();
        shutdown_trace.mark("terminal_released");
        if (self.resume_handoff) |id| {
            var buffer: [512]u8 = undefined;
            const receipt = try ui_render.formatResumeHandoff(&buffer, self.locale, id, self.shell.layout.cols);
            try app_lifecycle.writeLifecycleTerminalBytes(&self.shell, &self.metrics, receipt);
        }
        self.connection.stop();
        bind_client_log(null);
        shutdown_trace.mark("connection_stopped");
        shutdown_trace.mark("complete");
    }

    fn release_terminal(self: *Self) void {
        if (!self.terminal_started) return;
        if (self.tsp != null) TspBridge.closeAndDrain(self);
        app_lifecycle.shutdownInteractiveShell(&self.terminal, &self.shell, &self.metrics, ui_render.terminalTitleFor(&self.shell.stdout_file));
        self.terminal_started = false;
    }

    /// Like main's `useSession`: this client's own records (renderer events
    /// for `/trace`) join the attached session's telemetry.jsonl, which the
    /// daemon also appends to under the file's exclusive lock. An explicit
    /// --telemetry-log keeps its destination; an unsaved session has
    /// no directory and gets no client log.
    fn bind_client_log(id: ?[]const u8) void {
        if (telemetry.hasDebugLogPath()) return;
        var buffer: [telemetry.max_path_bytes]u8 = undefined;
        const path = client_log_path(&buffer, io_mod.getenv("HOME") orelse io_mod.getenv("USERPROFILE"), id) orelse "";
        telemetry.setLogPath(path);
    }

    fn client_log_path(buffer: []u8, home: ?[]const u8, id: ?[]const u8) ?[]const u8 {
        const session = id orelse return null;
        if (session.len == 0 or std.mem.findAny(u8, session, "/\\:\x00") != null or std.mem.eql(u8, session, ".") or std.mem.eql(u8, session, "..")) return null;
        const root = home orelse return null;
        const dir = std.fmt.bufPrint(buffer, "{s}/.reirin/sessions/{s}", .{ root, session }) catch return null;
        const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), dir, .{ .follow_symlinks = false }) catch return null;
        if (stat.kind != .directory) return null;
        return std.fmt.bufPrint(buffer, "{s}/.reirin/sessions/{s}/logs/telemetry.jsonl", .{ root, session }) catch null;
    }

    pub fn snapshot(self: *const Self) ?Value {
        return self.store.snapshot;
    }

    pub fn session_id(self: *const Self) ?[]const u8 {
        return self.store.session_id();
    }

    pub fn resume_history_requested(self: *const Self) bool {
        return self.announce_resume;
    }

    pub fn running(self: *const Self) bool {
        const session = field(self.snapshot() orelse return false, "session") orelse return false;
        const value = field(session, "running") orelse return false;
        return value == .bool and value.bool;
    }

    pub fn notice(self: *Self, level: []const u8, text: []const u8) !void {
        try Renderer.notice(self, level, text);
    }

    /// Renderer calls this only after a frame containing the warning commits.
    /// A disconnected admission remains due; an admitted write is never replayed.
    pub fn acknowledge_full_access(self: *Self) !void {
        if (full_access_warning_state == .sent) return;
        if (full_access_warning_state == .unseen) {
            const config = field(self.snapshot() orelse return, "config") orelse return;
            const mode = string(field(config, "permission_mode")) orelse return;
            if (!std.mem.eql(u8, mode, types.PermissionMode.full_access.id())) return;
            const acknowledged = field(config, "full_access_acknowledged") orelse return;
            if (acknowledged != .bool or acknowledged.bool) return;
            full_access_warning_state = .due;
        }
        try self.flush_full_access_ack();
    }

    fn flush_full_access_ack(self: *Self) !void {
        if (full_access_warning_state != .due or self.connection_state != .connected) return;
        // `.{}` serializes as `[]`; the host requires an object.
        _ = self.request(.full_access_ack, "_reirin/permissions/acknowledge_full_access", @as(struct {}, .{})) catch |err| switch (err) {
            error.ClientDisconnected, error.OutboundQueueFull, error.TooManyRequests => return,
            else => return err,
        };
        full_access_warning_state = .sent;
    }

    pub fn reset_visual_epoch(self: *Self, reason: daemon_render.VisualEpochResetTrigger) !void {
        _ = try Renderer.reset_visual_epoch(self, reason);
    }

    pub fn suspend_to_job_control(self: *Self) !void {
        if (self.tsp != null) try TspBridge.suspendInline(self);
        try app_lifecycle.suspendToJobControl(&self.terminal, &self.shell, &self.metrics, 4);
        if (self.tsp != null) try TspBridge.resumeInline(self);
    }

    pub fn admit_resize(self: *Self) bool {
        return Renderer.admit_resize(self, &resize_interlock, "daemon_client");
    }

    pub fn resize_pending(_: *const Self) bool {
        return resize_interlock.resizePending();
    }

    pub fn claimApprovalAffirmative(_: *Self) bool {
        return resize_interlock.claimAffirmative();
    }

    pub fn releaseApprovalAffirmative(_: *Self) void {
        resize_interlock.releaseAffirmative();
    }

    pub fn send(self: *Self, method: []const u8, params: anytype) !u64 {
        const owned_method = try self.alloc.dupe(u8, method);
        errdefer self.alloc.free(owned_method);
        try self.pending.ensureUnusedCapacity(self.alloc, 1);
        const id = try self.connection.request(method, params);
        self.pending.putAssumeCapacity(id, .{ .method = owned_method });
        return id;
    }

    fn request(self: *Self, kind: RequestKind, method: []const u8, params: anytype) !u64 {
        const id = try self.send(method, params);
        self.pending.getPtr(id).?.kind = kind;
        self.pending.getPtr(id).?.edit_generation = self.edit_generation;
        return id;
    }

    pub fn execute_command(self: *Self, line: []const u8) !void {
        if (try Input.execute_local_command(self, line)) return;
        try Intents.enqueue_command(self, line);
    }

    pub fn submit_draft(self: *Self, mode: SubmitMode, draft: Value) !u64 {
        return Intents.enqueue_submission(self, mode, draft);
    }

    /// A visual's submit control: queued behind earlier intents, sent at the
    /// current draft revision, and never touching the composer.
    pub fn submit_visual_action(self: *Self, mode: SubmitMode, action: Value) !void {
        return Intents.enqueue_visual_action(self, mode, action);
    }

    pub fn intent_queued(self: *Self) void {
        self.shell.render_requests.request(.footer);
        ui_wake.notify();
    }

    pub fn report_intent_failure(self: *Self, message: ?[]const u8, uncertain: bool) !void {
        try self.notice(if (uncertain) "warning" else "error", message orelse localized(self.locale, if (uncertain) .submit_unknown else .request_failed));
    }

    pub fn report_already_submitted(self: *Self) !void {
        try self.notice("info", localized(self.locale, .already_submitted));
    }

    pub fn awaiting_auth(self: *const Self) bool {
        return self.intents.awaiting_auth != null;
    }

    /// A connection attempt failed and none has succeeded since. Enter then
    /// keeps the composer: nothing can carry the prompt to the daemon, and a
    /// silently held prompt reads as lost text (the footer banner says why).
    pub fn daemon_unreachable(self: *const Self) bool {
        return self.connection_error != null and self.connection_state != .connected;
    }

    pub fn retry_pending_auth(self: *Self) void {
        Intents.retry_after_auth(self, null);
    }

    pub fn cancel_pending_auth(self: *Self) !bool {
        return Intents.cancel_awaiting_auth(self);
    }

    pub fn has_published_notice(self: *const Self, block_id: []const u8) bool {
        const blocks = field(self.snapshot() orelse return false, "blocks") orelse return false;
        if (blocks != .array) return false;
        for (blocks.array.items) |block| {
            if (!std.mem.eql(u8, string(field(block, "block_id")) orelse continue, block_id)) continue;
            const text: []const u8 = string(field(block, "text")) orelse "";
            return std.mem.eql(u8, string(field(block, "kind")) orelse "", "notice") and text.len != 0;
        }
        return false;
    }

    pub fn command_result(self: *Self, line: []const u8, result: Value) !void {
        const snapshot_type = string(field(result, "snapshot_type"));
        if (snapshot_type) |kind| {
            if (std.mem.eql(u8, kind, "session")) {
                const session = field(result, "snapshot") orelse return error.InvalidCommandOutcome;
                try self.adopt_session(string(field(session, "session_id")) orelse return error.InvalidCommandOutcome);
                self.announce_resume = false;
                if (string(field(result, "text"))) |text| try Renderer.domain_notice(self, "session", .neutral, text);
                return;
            }
        }
        if (!try Surfaces.apply_command_result(self, line, result)) {
            if (string(field(result, "text"))) |text| {
                var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
                const command = words.next() orelse "";
                if (std.mem.eql(u8, command, "/compact")) {
                    return @import("../../ui/daemon_footer.zig").Runtime(Self).compaction_progress(self, text);
                }
                // Service feedback is also published to every attached client
                // as a session `notice`; that notice is its only transcript entry.
                if (builtin_commands.slash_registry.matchExact(command)) |matched| switch (matched.command.kind.?) {
                    .update => return,
                    else => {},
                };
                // A shared snapshot type (`/allowlist` reuses `permissions`)
                // never names the domain; the submitted command does.
                const topic = command_topic(line, text);
                const level: []const u8 = string(field(result, "level")) orelse "";
                const tone: types.NoticeTone = if (std.mem.eql(u8, level, "error")) .@"error" else if (std.mem.eql(u8, level, "warning")) .warning else .neutral;
                try Renderer.domain_notice(self, topic, tone, text);
                if (string(field(result, "follow_up_text"))) |follow_up| try Renderer.domain_notice(self, topic, .neutral, follow_up);
            } else if (field(result, "snapshot")) |snapshot_value| {
                if (snapshot_type) |kind| {
                    for ([_][]const u8{ "status", "usage", "permissions", "allowlist", "computer", "workspace", "crew", "model", "models", "settings", "tree" }) |known| {
                        if (std.mem.eql(u8, kind, known)) return error.InvalidCommandOutcome;
                    }
                }
                var raw = std.Io.Writer.Allocating.init(self.alloc);
                defer raw.deinit();
                try std.json.Stringify.value(snapshot_value, .{}, &raw.writer);
                try Renderer.domain_notice(self, snapshot_type orelse command_topic(line, ""), .neutral, raw.written());
            }
        }
    }

    /// Text outcomes carry no domain on the wire; the submitted line's slash
    /// kind, resolved by the registry the host command executor parses with,
    /// is authoritative, as in the in-process command notices. Usage lines
    /// name the command themselves, and an unknown command keeps the
    /// `command` domain of its localized rejection.
    fn command_topic(line: []const u8, text: []const u8) []const u8 {
        for ([_][]const u8{ "usage:", "用法：", "使い方:" }) |prefix| {
            if (std.mem.startsWith(u8, text, prefix)) return "";
        }
        var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
        const matched = builtin_commands.slash_registry.matchExact(words.next() orelse "") orelse return "command";
        return switch (matched.command.kind.?) {
            .quit, .help, .model, .trace => "",
            .new_session, .resume_session, .fork_session, .session_tree, .rename_session => "session",
            .image => "images",
            .compact => "context",
            .notifications => "sound",
            inline else => |kind| @tagName(kind),
        };
    }

    fn navigation_busy(self: *const Self) bool {
        if (Intents.busy(self) or self.submit_inflight != null or self.attach_inflight != null) return true;
        var requests = self.pending.valueIterator();
        while (requests.next()) |pending_request| {
            for ([_][]const u8{ "_reirin/turn/cancel", "_reirin/turn/retract", "_reirin/turn/background", "_reirin/turn/cancel_background", "_reirin/child/cancel", "_reirin/interaction/respond", "_reirin/interaction/cancel", "_reirin/settings/set", "_reirin/command/execute", "_reirin/session/create", "_reirin/session/rename", "_reirin/session/remove", "_reirin/session/fork", "_reirin/session/tree_action" }) |method| {
                if (std.mem.eql(u8, pending_request.method, method)) return true;
            }
        }
        return false;
    }

    fn reject_busy_navigation(self: *Self) !void {
        try self.notice("warning", session_messages.text(self.locale, .navigation_busy));
        return error.SessionNavigationBusy;
    }

    pub fn attach(self: *Self, id: []const u8) !void {
        if (self.store.session_id()) |current| {
            if (!std.mem.eql(u8, current, id) and self.navigation_busy()) return self.reject_busy_navigation();
        }
        try self.switch_session(id);
    }

    /// The session a command or create request produced. The intent FIFO
    /// already ordered it after every earlier intent, so it is never a busy
    /// navigation: intents queued behind it follow the switch, as main sends
    /// a prompt typed right after `/new` to the new session.
    fn adopt_session(self: *Self, id: []const u8) !void {
        if (!Intents.busy(self)) return self.switch_session(id);
        self.announce_resume = true;
        self.new_after_draft = false;
        if (self.switch_after_draft) |old| self.alloc.free(old);
        self.switch_after_draft = null;
        try self.attach_now(id, false);
    }

    fn switch_session(self: *Self, id: []const u8) !void {
        self.announce_resume = true;
        self.new_after_draft = false;
        if (self.selected_session) |current| {
            if (self.attached and !std.mem.eql(u8, current, id) and (self.draft_dirty or self.draft_inflight != null or self.submit_inflight != null)) {
                const owned = try self.alloc.dupe(u8, id);
                if (self.switch_after_draft) |old| self.alloc.free(old);
                self.switch_after_draft = owned;
                try self.flush_draft();
                return;
            }
        }
        try self.attach_now(id, false);
    }

    /// Navigation the client starts on its own (startup, a deferred switch,
    /// a picker key). A busy refusal already showed its notice and must
    /// never end the session.
    pub fn new_session_or_notice(self: *Self) !void {
        self.new_session() catch |err| switch (err) {
            error.SessionNavigationBusy => {},
            else => return err,
        };
    }

    pub fn new_session(self: *Self) !void {
        if (self.create_inflight != null) return;
        if (self.store.snapshot != null and self.navigation_busy()) return self.reject_busy_navigation();
        if (self.attached and (self.draft_dirty or self.draft_inflight != null or self.submit_inflight != null)) {
            self.new_after_draft = true;
            if (self.switch_after_draft) |id| self.alloc.free(id);
            self.switch_after_draft = null;
            try self.flush_draft();
            return;
        }
        var env = try environment_value(self.alloc, &self.environment);
        defer env.deinit();
        self.create_inflight = try self.request(.create, "_reirin/session/create", .{ .workspace_root = self.workspace_root, .environment = env.value });
        self.create_uncertain = false;
    }

    fn attach_now(self: *Self, id: []const u8, replay: bool) !void {
        const owned = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(owned);
        const previous = self.selected_session;
        const same_projection = if (self.store.session_id()) |current| std.mem.eql(u8, current, id) else false;
        self.attach_changes_session = self.store.snapshot != null and !same_projection;
        self.reset_draft_on_attach = self.attached and !same_projection;
        self.attach_edit_generation = self.edit_generation;
        const seq = if (replay and same_projection) self.store.seq() else null;
        const request_id = try self.request(.attach, "_reirin/session/attach", .{ .session_id = id, .workspace_root = self.workspace_root, .since_seq = seq });
        while (self.blob_fetch.cancel_one_root(self.alloc)) |cancelled_id| self.remove_pending(cancelled_id);
        self.clear_attach_events();
        self.selected_session = owned;
        if (previous) |old| self.alloc.free(old);
        self.attached = false;
        bind_client_log(null);
        self.attach_inflight = request_id;
        self.shell.render_requests.request(.footer);
    }

    /// Composer keystrokes only mark the draft. Fact collection flushes once
    /// per input delivery, so a read's edits and its submit freeze reach the
    /// daemon as one exact revision instead of a stale prefix in flight.
    pub fn draft_edited(self: *Self) void {
        self.edit_generation +%= 1;
        self.draft_dirty = true;
        self.shell.render_requests.request(.footer);
    }

    pub fn draft_changed(self: *Self) !void {
        self.draft_edited();
        try self.flush_draft();
    }

    pub fn install_draft(self: *Self, draft: Value) !void {
        if (!self.attached) return;
        const revision = unsigned(field(draft, "revision")) orelse return error.InvalidDraft;
        if (revision < self.draft_revision) return;
        if (self.installed_draft_revision == revision) return;
        if (self.draft_dirty or self.draft_inflight != null or self.submit_inflight != null or Intents.busy(self)) {
            // Unsent local edits: rebase the peer's change onto them instead
            // of dropping either side. Our own update's echo, and anything
            // racing an unacknowledged request, settle on its response.
            if (revision == self.draft_revision or self.draft_inflight != null or self.submit_inflight != null or Intents.busy(self)) return;
            if (!try self.rebase_remote(draft)) return;
            self.draft_revision = revision;
            try self.flush_draft();
            return;
        }
        self.draft_revision = revision;
        if (try Surfaces.install_shared_draft(self, draft)) return;
        if (!try self.draft_matches(draft)) {
            // Only the peer changed text: keep the caret on the same character.
            const rebased = self.draft_base_known and try self.text_only_change(draft) and
                try Input.rebase_draft(self, self.draft_base.items, draft) != .unsupported;
            if (!rebased) try Input.replace_draft(self, draft);
        }
        try self.set_draft_base(string(field(draft, "text")) orelse "");
        self.installed_draft_revision = revision;
        self.shell.render_requests.request(.footer);
    }

    /// Merges a newer host draft into dirty local edits and makes it the base.
    /// False changes nothing: the edits cannot be related to that draft.
    fn rebase_remote(self: *Self, draft: Value) !bool {
        if (!self.draft_base_known or Surfaces.composer_owned(self) or !try self.text_only_change(draft)) return false;
        switch (try Input.rebase_draft(self, self.draft_base.items, draft)) {
            .unsupported => return false,
            .merged => {},
            .overlapped => try self.notice("warning", localized(self.locale, .draft_overlap)),
        }
        try self.set_draft_base(string(field(draft, "text")) orelse "");
        self.draft_edited();
        return true;
    }

    /// True when `draft` differs from the live composer only in text, so a
    /// text rebase cannot drop attachments or skill selections.
    fn text_only_change(self: *Self, draft: Value) !bool {
        const remote_attachments = field(draft, "attachments") orelse return false;
        if (remote_attachments != .array or remote_attachments.array.items.len != 0) return false;
        if (self.pending_images.items.len != 0) return false;
        const skills = try Input.draft_skills(self, self.alloc);
        defer Input.free_skills(self.alloc, skills);
        const remote_skills = field(draft, "skills") orelse return false;
        if (remote_skills != .array or remote_skills.array.items.len != skills.len) return false;
        for (skills, remote_skills.array.items) |skill, remote| if (!std.mem.eql(u8, skill, string(remote) orelse return false)) return false;
        return true;
    }

    const max_retained_draft_capacity: usize = 64 * 1024;

    pub fn set_draft_base(self: *Self, text: []const u8) !void {
        if (self.draft_base.capacity > max_retained_draft_capacity and text.len <= max_retained_draft_capacity) {
            self.draft_base.clearAndFree(self.alloc);
        } else {
            self.draft_base.clearRetainingCapacity();
        }
        self.draft_base_known = false;
        try self.draft_base.appendSlice(self.alloc, text);
        self.draft_base_known = true;
    }

    pub fn install_superseded_draft(self: *Self, draft: Value, newer_edits: bool) !void {
        const revision = unsigned(field(draft, "revision")) orelse return error.InvalidDraft;
        if (newer_edits) {
            // The submit key already cleared its frozen composer. Only edits
            // made after that keypress remain here, so prepend the host merge
            // without restoring the frozen submission a second time.
            try Input.restore_submission(self, draft);
        } else {
            try Input.replace_draft(self, draft);
        }
        self.draft_revision = revision;
        try self.set_draft_base(string(field(draft, "text")) orelse "");
        self.draft_dirty = newer_edits;
        self.installed_draft_revision = if (newer_edits) null else revision;
        self.shell.render_requests.request(.footer);
    }

    fn draft_matches(self: *Self, draft: Value) !bool {
        const text = try Input.draft_text(self, self.alloc);
        defer self.alloc.free(text);
        if (!std.mem.eql(u8, text, string(field(draft, "text")) orelse "")) return false;
        const skills = try Input.draft_skills(self, self.alloc);
        defer Input.free_skills(self.alloc, skills);
        const remote_skills = field(draft, "skills") orelse return false;
        if (remote_skills != .array or remote_skills.array.items.len != skills.len) return false;
        for (skills, remote_skills.array.items) |skill, remote| if (!std.mem.eql(u8, skill, string(remote) orelse return false)) return false;
        const local = try Input.draft_attachments(self, self.alloc);
        defer self.alloc.free(local);
        const remote = field(draft, "attachments") orelse return false;
        if (remote != .array or local.len != remote.array.items.len) return false;
        for (local, remote.array.items) |left, right| {
            if (!std.mem.eql(u8, left.blob_id, string(field(right, "blob_id")) orelse return false)) return false;
            if (!std.mem.eql(u8, left.mime_type, string(field(right, "mime_type")) orelse return false)) return false;
            if (left.size != (unsigned(field(right, "size")) orelse return false)) return false;
            const remote_name = string(field(right, "name"));
            if (left.name) |name| {
                if (!std.mem.eql(u8, name, remote_name orelse return false)) return false;
            } else if (remote_name != null) return false;
            const remote_path = string(field(right, "source_path"));
            if (left.source_path) |path| {
                if (!std.mem.eql(u8, path, remote_path orelse return false)) return false;
            } else if (remote_path != null) return false;
            // Spans are authority: a moved placeholder is a different draft,
            // and a legacy span-less remote never equals a local span.
            const span = field(right, "span") orelse return false;
            if (left.span.start != (unsigned(field(span, "start")) orelse return false)) return false;
            if (left.span.end != (unsigned(field(span, "end")) orelse return false)) return false;
        }
        const tokens = try Input.draft_skill_tokens(self, self.alloc);
        defer self.alloc.free(tokens);
        const remote_tokens_value = field(draft, "skill_tokens");
        const remote_tokens: []const Value = if (remote_tokens_value) |value| switch (value) {
            .array => value.array.items,
            .null => &.{},
            else => return false,
        } else &.{};
        if (tokens.len != remote_tokens.len) return false;
        for (tokens, remote_tokens) |left, right| {
            if (left.start != (unsigned(field(right, "start")) orelse return false) or
                left.end != (unsigned(field(right, "end")) orelse return false)) return false;
            if (!std.mem.eql(u8, left.name, string(field(right, "name")) orelse return false) or
                !std.mem.eql(u8, left.path, string(field(right, "path")) orelse return false)) return false;
            const source = field(right, "display_source");
            if (left.display_source) |expected| {
                if (!std.mem.eql(u8, @tagName(expected), string(source) orelse return false)) return false;
            } else if (source) |value| {
                if (value != .null) return false;
            }
            const owns_separator = if (field(right, "owns_trailing_separator")) |value| switch (value) {
                .bool => value.bool,
                else => return false,
            } else false;
            if (left.owns_trailing_separator != owns_separator) return false;
        }
        const skill_paths = try Input.draft_skill_paths(self, self.alloc);
        defer self.alloc.free(skill_paths);
        const remote_paths_value = field(draft, "skill_paths");
        const remote_paths: []const Value = if (remote_paths_value) |value| switch (value) {
            .array => value.array.items,
            .null => &.{},
            else => return false,
        } else &.{};
        if (skill_paths.len != remote_paths.len) return false;
        for (skill_paths, remote_paths) |left, right| {
            if (!std.ascii.eqlIgnoreCase(left.name, string(field(right, "name")) orelse return false) or
                !std.mem.eql(u8, left.path, string(field(right, "path")) orelse return false)) return false;
        }
        return true;
    }

    fn flush_draft(self: *Self) !void {
        if (Intents.busy(self)) return;
        if (!self.draft_dirty or !self.attached or self.connection_state != .connected or self.draft_inflight != null or self.submit_inflight != null) return;
        const id = self.session_id() orelse return;
        const stashed = if (self.surfaces.composer) |*saved| saved else null;
        var draft = try Input.draft_snapshot(self, self.alloc, stashed);
        defer draft.deinit();
        const text = string(field(draft.value, "text")).?;
        if (self.draft_sent.capacity > max_retained_draft_capacity and text.len <= max_retained_draft_capacity) {
            self.draft_sent.clearAndFree(self.alloc);
        }
        try self.draft_sent.ensureTotalCapacity(self.alloc, text.len);
        const request_id = self.request(.draft, "_reirin/draft/update", .{
            .session_id = id,
            .base_revision = self.draft_revision,
            .text = text,
            .attachments = field(draft.value, "attachments").?,
            .skills = field(draft.value, "skills").?,
            .skill_tokens = field(draft.value, "skill_tokens").?,
            .skill_paths = field(draft.value, "skill_paths").?,
        }) catch |err| switch (err) {
            error.ClientDisconnected, error.OutboundQueueFull, error.TooManyRequests => return,
            else => return err,
        };
        self.draft_inflight = request_id;
        self.draft_sent.clearRetainingCapacity();
        self.draft_sent.appendSliceAssumeCapacity(text);
    }

    pub fn request_block_detail_for_session(self: *Self, session: []const u8, block_id: []const u8) !void {
        const root = self.session_id() orelse return;
        const parent = try self.alloc.dupe(u8, root);
        errdefer self.alloc.free(parent);
        const requested = try self.alloc.dupe(u8, session);
        errdefer self.alloc.free(requested);
        const owned = try self.alloc.dupe(u8, block_id);
        errdefer self.alloc.free(owned);
        const id = try self.request(.detail, "_reirin/session/block_detail", .{ .session_id = session, .block_id = block_id });
        const pending = self.pending.getPtr(id).?;
        pending.block_id = owned;
        pending.session_id = requested;
        pending.parent_session_id = parent;
    }

    pub fn request_child_snapshot(self: *Self, child_session_id: []const u8) !void {
        const session = self.session_id() orelse return;
        const parent = try self.alloc.dupe(u8, session);
        errdefer self.alloc.free(parent);
        const owned = try self.alloc.dupe(u8, child_session_id);
        errdefer self.alloc.free(owned);
        const id = try self.request(.child_detail, "_reirin/session/child_snapshot", .{ .session_id = session, .child_session_id = child_session_id });
        self.pending.getPtr(id).?.child_session_id = owned;
        self.pending.getPtr(id).?.parent_session_id = parent;
    }

    pub fn request_background_snapshot(self: *Self, turn_id: []const u8) !void {
        const session = self.session_id() orelse return;
        const parent = try self.alloc.dupe(u8, session);
        errdefer self.alloc.free(parent);
        const owned = try self.alloc.dupe(u8, turn_id);
        errdefer self.alloc.free(owned);
        const id = try self.request(.background_detail, "_reirin/session/background_snapshot", .{ .session_id = session, .turn_id = turn_id, .subscribe = true });
        self.pending.getPtr(id).?.background_turn_id = owned;
        self.pending.getPtr(id).?.parent_session_id = parent;
    }

    fn connected(self: *Self) !void {
        try Input.on_connected(self);
        _ = try self.request(.preferences, "_reirin/settings/get", .{ .scope = "profile", .workspace_root = self.workspace_root });
        if (self.selected_session) |id| return self.attach_now(id, true);
        if (self.create_uncertain) return Surfaces.open_sessions(self);
        if (self.requested_resume) |target| {
            if (target != .pick) self.announce_resume = true;
            switch (target) {
                .id => |id| try self.attach_now(id, false),
                .pick => if (comptime builtin.os.tag == .wasi)
                    try self.resume_fallback(session_messages.text(self.locale, .picker_unavailable))
                else
                    try Surfaces.open_sessions(self),
                .remembered, .last => {
                    self.attach_inflight = try self.request(.attach, "_reirin/session/attach", .{ .resume_target = @tagName(target), .workspace_root = self.workspace_root });
                },
            }
            return;
        }
        try self.new_session_or_notice();
    }

    fn resume_fallback(self: *Self, message: []const u8) !void {
        if (self.requested_resume) |*requested| requested.deinit(self.alloc);
        self.requested_resume = null;
        if (self.selected_session) |id| self.alloc.free(id);
        self.selected_session = null;
        self.attach_inflight = null;
        self.attached = false;
        bind_client_log(null);
        try self.notice("warning", message);
        try self.new_session_or_notice();
    }

    fn synchronize(self: *Self) !void {
        if (self.snapshot()) |value| {
            if (field(field(value, "config") orelse .null, "notifications")) |preferences| {
                self.notification_preferences = .{
                    .turn_end = boolean(field(preferences, "turn_end")) orelse return error.InvalidNotificationPreferences,
                    .attention_required = boolean(field(preferences, "attention_required")) orelse return error.InvalidNotificationPreferences,
                    .max = boolean(field(preferences, "max")) orelse return error.InvalidNotificationPreferences,
                };
            }
            if (field(value, "draft")) |draft| {
                try self.install_draft(draft);
            }
        }
        self.sync_terminal_title();
        try Renderer.sync(self);
        try Surfaces.sync_interactions(self);
    }

    fn sync_terminal_title(self: *Self) void {
        if (!self.terminal_started) return;
        const session = field(self.snapshot() orelse return, "session") orelse return;
        const title = string(field(session, "title")) orelse "";
        const has_history = (unsigned(field(session, "history_len")) orelse 0) > 0;
        var buffer: [std.fs.max_path_bytes + 64]u8 = undefined;
        const label = if (title.len > 0 and (has_history or !std.mem.eql(u8, title, session_messages.text(self.locale, .untitled))))
            title
        else label: {
            const basename = std.fs.path.basename(self.workspace_root);
            break :label std.fmt.bufPrint(&buffer, "reirin {s} | {s}", .{ @import("build_options").version, if (basename.len > 0) basename else session_messages.text(self.locale, .workspace) }) catch return;
        };
        const hash = std.hash.Wyhash.hash(0, label);
        if (self.terminal_title_hash == hash) return;
        ui_render.terminalTitleFor(&self.shell.stdout_file).set(label);
        self.terminal_title_hash = hash;
    }

    fn foreground_turn(self: *const Self, value: Value) bool {
        const id = string(field(value, "turn_id")) orelse return false;
        const current = self.snapshot() orelse return false;
        if (field(current, "background")) |background| {
            for (background.array.items) |turn| if (std.mem.eql(u8, string(field(turn, "turn_id")) orelse "", id)) return false;
        }
        const observed = self.store.foreground_turn_id orelse return false;
        return std.mem.eql(u8, observed, id);
    }

    fn emit_notification(self: *Self, attention: bool, cue: notification_sound.Cue) void {
        // Main's telemetry: queued notifications name their kind; play_cue's
        // interaction cues (press/click/release) are direct.
        if (attention or cue == .success or cue == .@"error") {
            telemetry.log(.debug, "notifications", .{}, "sound play kind={s} cue={s}", .{ if (attention) "attention_required" else "turn_end", @tagName(cue) });
        } else telemetry.log(.debug, "notifications", .{}, "sound play cue={s} trigger=direct", .{@tagName(cue)});
        if (self.notification_sink) |sink| return sink.play_fn(sink.context, attention, cue);
        var player = notification_sound.Player.init(.{ .ctx = self, .emit = emit_bell });
        if (attention) player.playAttention(cue) else player.play(cue);
    }

    pub fn play_cue(self: *Self, cue: notification_sound.Cue, maximum_only: bool) void {
        if (self.notification_preferences.turn_end and (!maximum_only or self.notification_preferences.max)) self.emit_notification(false, cue);
    }

    /// Called only after an accepted terminal frame. Turn cues wait until the
    /// foreground presentation has drained, not merely until execution ends.
    pub fn presentation_committed(self: *Self) void {
        if (self.pacer.pending.items.len > 0) return;
        const successes = self.pending_turn_success;
        const failures = self.pending_turn_error;
        self.pending_turn_success = 0;
        self.pending_turn_error = 0;
        if (!self.notification_preferences.turn_end) return;
        for (0..successes) |_| self.emit_notification(false, .success);
        for (0..failures) |_| self.emit_notification(false, .@"error");
    }

    fn handle_message(self: *Self, message: *const connection_mod.Message) !void {
        const value = message.value();
        if (message.kind == .server_request) {
            return self.connection.respond_error(message, -32601, localized(self.locale, .unsupported_request), @as(?Value, null));
        }
        if (message.kind == .notification) {
            const method = string(field(value, "method")) orelse return;
            const params = field(value, "params") orelse return;
            if (std.mem.eql(u8, method, "_reirin/session/event")) {
                if (try BlobFetch.buffer_session_event(self, params)) return;
                if (!self.attached and self.attach_inflight != null) {
                    if (self.attach_events_arena == null) self.attach_events_arena = .init(self.alloc);
                    const arena = self.attach_events_arena.?.allocator();
                    try self.attach_events.append(arena, try blob_fetch_mod.cloneInArena(arena, params));
                    return;
                }
                try self.materialized_session_event(params);
            } else if (std.mem.eql(u8, method, "_reirin/interaction/changed")) {
                if (!self.attached and self.attach_inflight != null) {
                    if (self.attach_events_arena == null) self.attach_events_arena = .init(self.alloc);
                    self.attach_app_interactions = try blob_fetch_mod.cloneInArena(self.attach_events_arena.?.allocator(), params);
                    return;
                }
                try self.apply_app_interactions(params);
            } else if (std.mem.eql(u8, method, "_reirin/interaction/notice")) {
                const session = self.session_id() orelse return;
                if (!std.mem.eql(u8, session, string(field(params, "session_id")) orelse "")) return;
                try Surfaces.session_event(self, params);
                try Renderer.on_session_event(self, params);
            } else if (std.mem.eql(u8, method, "_reirin/update/notice")) {
                try Renderer.on_session_event(self, params);
            } else if (std.mem.eql(u8, method, "_reirin/daemon/event")) {
                const event_type = string(field(params, "type")) orelse "";
                if (std.mem.eql(u8, event_type, "session_changed")) {
                    if (field(params, "session")) |session| {
                        if (try self.store.apply_summary(session)) self.sync_terminal_title();
                    }
                } else if (std.mem.eql(u8, event_type, "profile_changed")) try self.apply_profile(params);
            }
            return;
        }
        const id = message.request_id orelse {
            if (field(value, "error")) |failure| try self.notice("error", string(field(failure, "message")) orelse localized(self.locale, .connection_failed));
            return;
        };
        if (id == 0) {
            if (field(value, "result")) |result| try self.initialize_result(result);
            if (string(field(field(field(value, "error") orelse .null, "data") orelse .null, "settings_error"))) |name| {
                const owned = try self.alloc.dupe(u8, name);
                if (self.startup_settings_error) |previous| self.alloc.free(previous);
                self.startup_settings_error = owned;
            }
            return;
        }
        const pending_request = self.pending.get(id) orelse return;
        if (field(value, "error")) |failure| {
            if (try BlobFetch.request_failed(self, id, error.BlobFetchFailed)) {
                self.remove_pending(id);
                return;
            }
            const removed = self.pending.fetchRemove(id) orelse return;
            var pending = removed.value;
            defer pending.deinit(self.alloc);
            return self.request_error(id, pending, failure);
        }
        const result = field(value, "result") orelse return error.InvalidRpcResponse;
        if (pending_request.kind == .attach and self.attach_inflight == id) {
            if (string(field(result, "session_id"))) |session| {
                const selected = try self.alloc.dupe(u8, session);
                if (self.selected_session) |old| self.alloc.free(old);
                self.selected_session = selected;
            }
        }
        const chunk = self.blob_fetch.chunks.contains(id);
        if (try BlobFetch.on_response(self, id, pending_request.method, result)) {
            if (chunk) self.remove_pending(id);
            return;
        }
        try self.materialized_response(id, result);
    }

    fn remove_pending(self: *Self, id: u64) void {
        if (self.pending.fetchRemove(id)) |removed| {
            var pending = removed.value;
            pending.deinit(self.alloc);
        }
    }

    pub fn materialized_response(self: *Self, id: u64, result: Value) !void {
        const removed = self.pending.fetchRemove(id) orelse return;
        var pending = removed.value;
        defer pending.deinit(self.alloc);
        if (pending.parent_session_id) |parent| {
            if (!std.mem.eql(u8, self.session_id() orelse {
                if (pending.kind == .detail) Renderer.clear_detail_inflight(self, pending.session_id.?, pending.block_id.?);
                return;
            }, parent)) {
                if (pending.kind == .detail) Renderer.clear_detail_inflight(self, pending.session_id.?, pending.block_id.?);
                return;
            }
        }
        if (try Intents.on_response(self, id, result)) {
            try self.synchronize();
            try self.flush_draft();
            try Intents.poll(self);
            return;
        }
        if (std.mem.eql(u8, pending.method, "_reirin/settings/get") or std.mem.eql(u8, pending.method, "_reirin/settings/set")) try self.apply_preferences(result);
        if (std.mem.eql(u8, pending.method, "_reirin/interaction/respond") and
            std.mem.eql(u8, string(field(result, "snapshot_type")) orelse "", "session"))
        {
            return self.command_result("/new", result);
        }
        if (try Input.on_response(self, id, result)) return;
        if (try Surfaces.apply_response(self, id, pending.method, result)) return;
        switch (pending.kind) {
            .preferences => {},
            .full_access_ack => {},
            .shutdown => {
                self.shutdown_inflight = null;
                self.shutdown_finished = true;
                if (string(field(result, "resume_session_id"))) |session| {
                    const owned = try self.alloc.dupe(u8, session);
                    if (self.resume_handoff) |old| self.alloc.free(old);
                    self.resume_handoff = owned;
                }
            },
            .surface => {},
            .create => {
                if (self.create_inflight != id) return;
                self.create_inflight = null;
                const session = field(result, "session") orelse return error.InvalidRpcResponse;
                try self.adopt_session(string(field(session, "session_id")) orelse return error.InvalidRpcResponse);
                self.announce_resume = false;
            },
            .attach => {
                if (self.attach_inflight != id) return;
                self.attach_inflight = null;
                const previous = if (self.store.session_id()) |session| try self.alloc.dupe(u8, session) else null;
                defer if (previous) |session| self.alloc.free(session);
                if (field(result, "snapshot")) |replacement| {
                    try self.store.apply_snapshot(replacement);
                    const replacement_draft = field(replacement, "draft") orelse .null;
                    const target_revision = unsigned(field(replacement_draft, "revision")) orelse return error.InvalidDraft;
                    self.draft_revision = target_revision;
                    self.installed_draft_revision = null;
                    if (previous) |old| {
                        if (!std.mem.eql(u8, old, self.store.session_id().?)) {
                            _ = try self.send("_reirin/session/detach", .{ .session_id = old, .close = true });
                        }
                    }
                    if (self.attach_changes_session) {
                        Input.reset_completions(self);
                        Renderer.change_session(self);
                        // Like main's session switch: the kill ring and large
                        // paste backing never cross sessions. Edits typed
                        // while the attach was in flight stay untouched.
                        if (self.attach_edit_generation == self.edit_generation) self.input_runtime.inputResetState().resetForSession(self.alloc);
                    }
                    const selected = try self.alloc.dupe(u8, self.store.session_id() orelse return error.InvalidRpcResponse);
                    if (self.selected_session) |old| self.alloc.free(old);
                    self.selected_session = selected;
                    if (self.reset_draft_on_attach) {
                        self.installed_draft_revision = null;
                        if (self.attach_edit_generation == self.edit_generation) self.draft_dirty = false;
                        // The old session's text is no ancestor of this one's.
                        // The composer was empty or reset at the switch, so
                        // text typed while attaching is an insertion into the
                        // empty base: it merges after the target's own draft.
                        try self.set_draft_base("");
                        // A draft deferred while the picker borrowed the
                        // composer belongs to the old session. Installing it
                        // when the picker closes would carry the old revision
                        // into this session and conflict every update.
                        if (self.surfaces.deferred_draft) |*stale| stale.deinit();
                        self.surfaces.deferred_draft = null;
                        if (self.draft_dirty and self.draft_inflight == null and self.submit_inflight == null and !Intents.busy(self)) {
                            _ = try self.rebase_remote(replacement_draft);
                        }
                        // Preserve the target session's authoritative revision
                        // even when install_draft later returns early.
                        self.draft_revision = target_revision;
                    }
                    self.reset_draft_on_attach = false;
                } else if (field(result, "replay_from") == null or self.store.snapshot == null) return error.InvalidRpcResponse;
                if (field(result, "crew")) |crew| try self.store.apply_crew(crew);
                self.attached = true;
                self.attach_changes_session = false;
                bind_client_log(self.session_id());
                if (self.requested_resume) |*target| target.deinit(self.alloc);
                self.requested_resume = null;
                try Surfaces.attach_succeeded(self);
                if (self.announce_resume) {
                    const session = field(self.snapshot().?, "session") orelse return error.InvalidSnapshot;
                    try Renderer.domain_notice(self, "session resumed", .neutral, string(field(session, "title")) orelse "");
                }
                try self.apply_attach_events(true);
                self.announce_resume = false;
                try self.flush_draft();
                try Intents.poll(self);
            },
            .draft => {
                self.draft_inflight = null;
                self.draft_revision = @max(self.draft_revision, unsigned(field(result, "revision")) orelse return error.InvalidRpcResponse);
                // The live composer derives from exactly the acknowledged text.
                std.mem.swap(std.ArrayList(u8), &self.draft_base, &self.draft_sent);
                if (self.draft_sent.capacity > max_retained_draft_capacity) {
                    self.draft_sent.clearAndFree(self.alloc);
                } else {
                    self.draft_sent.clearRetainingCapacity();
                }
                self.draft_base_known = true;
                if (pending.edit_generation == self.edit_generation) self.draft_dirty = false;
                try self.synchronize();
                try self.flush_draft();
                try self.finish_switch();
                try Intents.poll(self);
            },
            .detail => try Renderer.apply_block_detail(self, pending.session_id.?, pending.block_id.?, result),
            .child_detail => try Renderer.apply_child_snapshot(self, pending.child_session_id.?, result),
            .background_detail => try Renderer.apply_background_snapshot(self, pending.background_turn_id.?, result),
        }
    }

    pub fn materialized_session_event(self: *Self, params: Value) !void {
        if (!self.attached) return;
        const foreground = self.foreground_turn(params);
        const outcome = self.store.apply_event(params) catch |err| switch (err) {
            error.SessionMismatch => return,
            else => return err,
        };
        switch (outcome) {
            .ignored => {},
            .reattach => if (self.attach_inflight == null) {
                if (self.selected_session) |id| try self.attach_now(id, false);
            },
            .applied => {
                const kind = string(field(params, "type")) orelse "";
                self.record_event_notifications(params, kind, foreground);
                if (std.mem.eql(u8, kind, "block_text_delta")) {
                    try Renderer.on_block_text_delta(self, params);
                } else {
                    try self.synchronize();
                    try Surfaces.session_event(self, params);
                    try Renderer.on_session_event(self, params);
                    if (std.mem.eql(u8, kind, "config")) Intents.retry_after_auth(self, unsigned(field(params, "seq")));
                }
            },
        }
    }

    /// Replays a batch of buffered session events into the store first,
    /// coalescing `synchronize()` into a single projection pass at the end.
    pub fn materialized_session_events(self: *Self, events: []const Value) !void {
        try self.apply_session_events_batch(events, null, false);
    }

    fn record_event_notifications(self: *Self, params: Value, kind: []const u8, foreground: bool) void {
        if (std.mem.eql(u8, kind, "interaction_opened") and self.notification_preferences.attention_required) {
            const interaction = field(params, "interaction") orelse .null;
            const origin = field(interaction, "origin") orelse .null;
            const origin_kind = string(field(origin, "kind")) orelse "";
            if (std.mem.eql(u8, origin_kind, "root") and (field(interaction, "turn_id") == null or self.foreground_turn(interaction))) self.emit_notification(true, .bloom);
        }
        if (std.mem.eql(u8, kind, "turn_finished") and self.notification_preferences.turn_end and foreground) {
            const outcome_name = string(field(params, "outcome")) orelse "";
            if (std.mem.eql(u8, outcome_name, "completed")) self.pending_turn_success +|= 1;
            if (std.mem.eql(u8, outcome_name, "failed")) self.pending_turn_error +|= 1;
        }
    }

    fn apply_session_events_batch(self: *Self, events: []const Value, app_interactions: ?Value, always_sync: bool) !void {
        var applied_indices: std.ArrayList(usize) = .empty;
        defer applied_indices.deinit(self.alloc);
        try applied_indices.ensureTotalCapacity(self.alloc, events.len);
        var any_change = false;
        var synced_since_change = false;
        for (events, 0..) |params, index| {
            if (!self.attached) break;
            const foreground = self.foreground_turn(params);
            const kind = string(field(params, "type")) orelse "";
            const is_bg = boolean(field(params, "background")) orelse false;
            const is_fg_command_delta = !is_bg and std.mem.eql(u8, kind, "block_text_delta") and
                std.mem.eql(u8, string(field(params, "field")) orelse "", "output") and blk: {
                const bid = string(field(params, "block_id")) orelse break :blk false;
                const existing = self.store.block_by_id(bid) orelse break :blk false;
                break :blk std.mem.eql(u8, string(field(existing, "kind")) orelse "", "command_output");
            };
            if (is_fg_command_delta) {
                const bid = string(field(params, "block_id")).?;
                if (always_sync or self.render.rebuild_pending or !self.render.blocks.contains(bid)) {
                    try self.synchronize();
                    synced_since_change = true;
                    any_change = false;
                }
            }
            const outcome = self.store.apply_event(params) catch |err| switch (err) {
                error.SessionMismatch => continue,
                else => return err,
            };
            switch (outcome) {
                .ignored => {},
                .reattach => {
                    if (self.attach_inflight == null) {
                        if (self.selected_session) |id| try self.attach_now(id, false);
                    }
                    break;
                },
                .applied => {
                    any_change = true;
                    self.record_event_notifications(params, kind, foreground);
                    if (std.mem.eql(u8, kind, "blocks_reset") and !is_bg) {
                        self.render.rebuild_pending = true;
                    }
                    if (is_fg_command_delta) {
                        try Renderer.on_block_text_delta(self, params);
                    }
                    applied_indices.appendAssumeCapacity(index);
                },
            }
        }
        if (app_interactions) |params| {
            if (try self.store.apply_app_interactions(params)) {
                Surfaces.app_interactions_changed(self);
                any_change = true;
            }
        }
        if ((always_sync and !synced_since_change) or any_change) try self.synchronize();
        for (applied_indices.items) |index| {
            const params = events[index];
            const kind = string(field(params, "type")) orelse "";
            const is_bg = boolean(field(params, "background")) orelse false;
            try Surfaces.session_event(self, params);
            if (is_bg or (!std.mem.eql(u8, kind, "block_text_delta") and !std.mem.eql(u8, kind, "blocks_reset"))) {
                try Renderer.on_session_event(self, params);
            }
            if (std.mem.eql(u8, kind, "config")) Intents.retry_after_auth(self, unsigned(field(params, "seq")));
        }
    }

    pub fn materialization_failed(self: *Self, id: u64, err: anyerror) !void {
        if (self.attach_inflight != id) return self.fail_pending_request(id, err);
        self.remove_pending(id);
        self.attach_inflight = null;
        self.clear_attach_events();
        if (self.connection_state != .connected) return;
        if (self.selected_session) |session| self.attach_now(session, false) catch |failure| switch (failure) {
            error.ClientDisconnected => {},
            else => return failure,
        };
    }

    fn apply_attach_events(self: *Self, always_sync: bool) !void {
        const buffered = self.attach_events.items;
        var buffered_arena = self.attach_events_arena;
        self.attach_events = .empty;
        self.attach_events_arena = null;
        const app_interactions = self.attach_app_interactions;
        self.attach_app_interactions = null;
        defer if (buffered_arena) |*arena| arena.deinit();
        try self.apply_session_events_batch(buffered, app_interactions, always_sync);
    }

    fn apply_app_interactions(self: *Self, params: Value) !void {
        if (try self.store.apply_app_interactions(params)) {
            Surfaces.app_interactions_changed(self);
            try self.synchronize();
        }
    }

    fn clear_attach_events(self: *Self) void {
        if (self.attach_events_arena) |*arena| arena.deinit();
        self.attach_events_arena = null;
        self.attach_events = .empty;
        self.attach_app_interactions = null;
    }

    fn request_error(self: *Self, id: u64, pending: Pending, failure: Value) !void {
        if (try Intents.on_error(self, id, failure)) return;
        const message = string(field(failure, "message"));
        const data = field(failure, "data") orelse .null;
        const code = string(field(data, "code")) orelse "";
        if (comptime builtin.os.tag == .wasi) {
            if (pending.kind == .attach and self.requested_resume != null) {
                return self.resume_fallback(message orelse localized(self.locale, .request_failed));
            }
        }
        if (pending.kind == .draft) {
            self.draft_inflight = null;
            self.draft_dirty = true;
            if (std.mem.eql(u8, code, "draft_conflict")) {
                if (field(data, "draft")) |current| {
                    const revision = unsigned(field(current, "revision")) orelse self.draft_revision;
                    // Another client's accepted edits are in `current`: merge
                    // them under ours, never re-send our text over them. An
                    // unrelatable draft keeps the local text and says so.
                    if (revision != self.draft_revision and !try self.rebase_remote(current)) {
                        try self.notice("warning", localized(self.locale, .draft_replaced));
                        try self.set_draft_base(string(field(current, "text")) orelse "");
                    }
                    // The host's revision is authoritative even when lower: a
                    // revision from elsewhere would conflict on every retry.
                    self.draft_revision = revision;
                }
                try self.flush_draft();
                return;
            }
        }
        if (pending.kind == .attach) {
            self.attach_inflight = null;
            self.reset_draft_on_attach = false;
            self.attach_changes_session = false;
            self.announce_resume = false;
            if (self.store.session_id()) |session| {
                const selected = try self.alloc.dupe(u8, session);
                if (self.selected_session) |old| self.alloc.free(old);
                self.selected_session = selected;
                self.attached = true;
                bind_client_log(session);
                try self.apply_attach_events(false);
            } else self.clear_attach_events();
            if (try Surfaces.attach_failed(self, code, message)) return;
            if (comptime builtin.os.tag != .wasi) {
                if (self.requested_resume) |target| {
                    if (target != .pick) {
                        self.release_terminal();
                        // Runtime messages carry main's `reirin:` prefix and newline.
                        const runtime_messages = @import("../i18n/messages/app_runtime.zig");
                        const runtime_text: ?[]const u8 = if (std.mem.eql(u8, code, "session_busy"))
                            runtime_messages.text(self.locale, .session_busy)
                        else if (std.mem.eql(u8, code, "session_unreadable"))
                            runtime_messages.text(self.locale, .invalid_session_format)
                        else
                            null;
                        try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), runtime_text orelse message orelse localized(self.locale, .request_failed));
                        if (runtime_text == null) try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), "\n");
                        return error.DaemonAttachFailed;
                    }
                }
            }
        }
        if (pending.kind == .create) self.create_inflight = null;
        if (pending.kind == .shutdown) {
            self.shutdown_inflight = null;
            self.shutdown_finished = true;
            if (self.terminal_started) {
                try self.notice("error", message orelse localized(self.locale, .request_failed));
                _ = try Renderer.flush_frame(self);
            }
            return error.DaemonResumeHandoffFailed;
        }
        if (pending.parent_session_id) |parent| {
            if (!std.mem.eql(u8, self.session_id() orelse return, parent)) return;
        }
        if (pending.kind == .detail) if (!Renderer.block_detail_failed(self, pending.session_id.?, pending.block_id.?)) return;
        if (pending.kind == .child_detail) Renderer.child_snapshot_failed(self, pending.child_session_id.?);
        if (pending.kind == .background_detail) Renderer.background_snapshot_failed(self, pending.background_turn_id.?);
        if (try Input.on_request_failed(self, id, error.DaemonRequestFailed)) return;
        if (try Surfaces.apply_request_failed(self, id, error.DaemonRequestFailed, message)) return;
        try self.notice("error", message orelse localized(self.locale, .request_failed));
    }

    fn request_failed(self: *Self, id: u64, err: anyerror) !void {
        if (try BlobFetch.request_failed(self, id, err)) {
            self.remove_pending(id);
            return;
        }
        try self.fail_pending_request(id, err);
    }

    fn fail_pending_request(self: *Self, id: u64, err: anyerror) !void {
        const removed = self.pending.fetchRemove(id) orelse return;
        var pending = removed.value;
        defer pending.deinit(self.alloc);
        if (try Intents.request_failed(self, id, err)) return;
        if (pending.kind == .draft) {
            self.draft_inflight = null;
            self.draft_dirty = true;
        }
        if (pending.kind == .attach) {
            self.attach_inflight = null;
            self.reset_draft_on_attach = false;
            self.attach_changes_session = false;
            self.announce_resume = false;
            self.clear_attach_events();
            if (try Surfaces.attach_failed(self, "", null)) return;
        }
        if (pending.kind == .create) {
            self.create_inflight = null;
            self.create_uncertain = true;
        }
        if (pending.kind == .shutdown) {
            self.shutdown_inflight = null;
            self.shutdown_finished = true;
        }
        if (pending.parent_session_id) |parent| {
            if (!std.mem.eql(u8, self.session_id() orelse {
                if (pending.kind == .detail) Renderer.clear_detail_inflight(self, pending.session_id.?, pending.block_id.?);
                return;
            }, parent)) {
                if (pending.kind == .detail) Renderer.clear_detail_inflight(self, pending.session_id.?, pending.block_id.?);
                return;
            }
        }
        if (pending.kind == .detail) if (!Renderer.block_detail_failed(self, pending.session_id.?, pending.block_id.?)) return;
        if (pending.kind == .child_detail) Renderer.child_snapshot_failed(self, pending.child_session_id.?);
        if (pending.kind == .background_detail) Renderer.background_snapshot_failed(self, pending.background_turn_id.?);
        if (try Input.on_request_failed(self, id, err)) return;
        if (try Surfaces.apply_request_failed(self, id, err, null)) return;
        try self.notice("warning", localized(self.locale, .request_failed));
    }

    fn finish_switch(self: *Self) !void {
        if (self.draft_dirty or self.draft_inflight != null or self.submit_inflight != null or Intents.busy(self)) return;
        if (self.new_after_draft) {
            self.new_after_draft = false;
            return self.new_session_or_notice();
        }
        const id = self.switch_after_draft orelse return;
        self.switch_after_draft = null;
        defer self.alloc.free(id);
        try self.attach_now(id, false);
    }

    fn initialize_result(self: *Self, result: Value) !void {
        const meta = field(result, "_meta") orelse return;
        const reirin = field(meta, "reirin") orelse return;
        if (string(field(reirin, "locale"))) |name| {
            if (std.meta.stringToEnum(i18n.Locale, name)) |locale| self.apply_locale(locale);
        }
        // A disconnect queued behind this result reconnects through its state
        // events, like `connected`; the next initialize subscribes again.
        _ = self.send("_reirin/daemon/subscribe", .{}) catch |err| switch (err) {
            error.ClientDisconnected => return,
            else => return err,
        };
    }

    /// Like main's live Language change: the next frame's chrome, footer,
    /// and full-transcript controls render in `locale`.
    pub fn apply_locale(self: *Self, locale: i18n.Locale) void {
        if (locale == self.locale) return;
        self.locale = locale;
        self.terminal.locale = locale;
        self.shell.locale = locale;
        self.input_runtime.locale = locale;
        self.shell.setCommandOutputRenderPolicy(Renderer.shell_styles(self));
        Settings.locale_changed(self);
        self.shell.markTranscriptStructureDirty();
        self.shell.markTranscriptDirty();
        self.shell.render_requests.request(.footer);
    }

    /// The daemon supplies the resolved locale, including any launch pin.
    fn apply_profile(self: *Self, params: Value) !void {
        if (string(field(params, "locale"))) |name| {
            if (std.meta.stringToEnum(i18n.Locale, name)) |locale| self.apply_locale(locale);
        }
        if (motion_level.MotionLevel.parse(string(field(params, "animations")) orelse "")) |level| {
            self.shell.render_requests.motion_level = level;
            self.shell.render_requests.request(.footer);
        }
        if (self.terminal_started) if (string(field(params, "theme_hint"))) |hint| try Renderer.apply_theme_hint(self, hint);
        Settings.profile_changed(self) catch |err| switch (err) {
            error.ClientDisconnected => {},
            else => return err,
        };
    }

    fn apply_preferences(self: *Self, snapshot_value: Value) !void {
        const rows = field(snapshot_value, "rows") orelse return;
        if (rows != .array) return;
        for (rows.array.items) |row| {
            const id = string(field(row, "id")) orelse continue;
            const value = string(field(row, "value")) orelse continue;
            if (std.mem.eql(u8, id, "animations")) {
                self.shell.render_requests.motion_level = motion_level.effective(motion_level.MotionLevel.parse(value));
            } else if (std.mem.eql(u8, id, "prompt_history")) {
                Input.set_prompt_history_enabled(self, std.mem.eql(u8, value, "on"));
            }
        }
        self.shell.render_requests.request(.footer);
    }

    fn shutdown_client(self: *Self) !void {
        self.should_exit = true;
        _ = try Intents.cancel_awaiting_auth(self);
        if (!self.connection_started or self.connection_state != .connected or !self.attached) return;
        const deadline = io_mod.milliTimestamp() +| 3_000;
        // Terminal loss leaves a running turn resident for a reopened client,
        // as a dropped connection does; an idle session closes like `/exit`.
        const close = !(self.terminal_lost and self.running());
        while (!self.shutdown_finished and self.connection_state == .connected) {
            try Intents.poll(self);
            try self.flush_draft();
            if (!Intents.busy(self) and !self.draft_dirty and self.draft_inflight == null and self.submit_inflight == null and self.shutdown_inflight == null) {
                self.shutdown_inflight = try self.request(.shutdown, "_reirin/session/detach", .{ .session_id = self.session_id(), .resume_handoff = true, .close = close });
            }
            self.connection.poll();
            while (self.connection.next_event()) |event_value| {
                var event = event_value;
                defer event.deinit(self.alloc);
                try self.handle_event(&event);
            }
            if (io_mod.milliTimestamp() >= deadline) return error.DaemonShutdownTimeout;
            if (!self.shutdown_finished) try io_mod.sleep(5 * std.time.ns_per_ms);
        }
    }

    /// UI-thread ingress; transport messages remain borrowed for this call.
    pub fn handle_event(self: *Self, event: *const connection_mod.Event) !void {
        switch (event.*) {
            .message => |*message| try self.handle_message(message),
            .request_failed => |failure| try self.request_failed(failure.id, failure.err),
            .state => |change| {
                self.connection_state = change.state;
                self.shell.render_requests.request(.footer);
                if (change.state == .connected) {
                    self.connection_error = null;
                    self.connected() catch |err| switch (err) {
                        error.ClientDisconnected => {},
                        else => return err,
                    };
                } else if (change.state == .disconnected or change.state == .reconnecting or change.state == .stopped) {
                    if (change.err) |err| self.connection_error = err;
                    self.attached = false;
                    self.attach_changes_session = false;
                } else if (change.state == .failed) {
                    // Like main's startup, a cause no reconnect can repair
                    // ends the TUI with one actionable line on stderr.
                    self.attached = false;
                    self.release_terminal();
                    const text = try failure_text.render(self.alloc, self.locale, change.err orelse error.DaemonDisconnected, self.startup_settings_error);
                    defer self.alloc.free(text);
                    try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
                    // The composition root prints nothing more for this error.
                    return error.DaemonAttachFailed;
                }
            },
        }
    }

    fn commit_frame(self: *Self) !void {
        if (self.terminal_input_runtime.native_clear_probe.active()) return;
        _ = Renderer.admit_resize(self, &resize_interlock, "post_input");
        const committed = try Renderer.flush_frame_within_budget(self);
        if (committed and !self.connection_started) {
            try self.connection.start();
            self.connection_started = true;
        }
        if (committed) self.presentation_committed();
    }

    fn collect_facts(raw: *anyopaque) !void {
        const self: *Self = @ptrCast(@alignCast(raw));
        if (app_lifecycle.terminationRequested()) {
            self.should_exit = true;
            return;
        }
        self.connection.poll();
        while (self.connection.next_event()) |event_value| {
            var event = event_value;
            defer event.deinit(self.alloc);
            try self.handle_event(&event);
        }
        try self.flush_full_access_ack();
        const now_ms = io_mod.milliTimestamp();
        try Input.tick(self, now_ms);
        try Surfaces.tick(self, now_ms);
        try self.flush_draft();
        try Intents.poll(self);
        try Renderer.collect_facts(self, &resize_interlock);
    }

    /// Provider suspension pulse for a cooperative terminal host. It processes
    /// decisions while Host.poll is suspended, without re-entering that host.
    pub fn cooperativeTransportPulse(raw: *anyopaque) !void {
        const self: *Self = @ptrCast(@alignCast(raw));
        while (self.connection.next_event()) |event_value| {
            var event = event_value;
            defer event.deinit(self.alloc);
            try self.handle_event(&event);
        }
        const now_ms = io_mod.milliTimestamp();
        try Input.tick(self, now_ms);
        try Surfaces.tick(self, now_ms);
        try Renderer.collect_facts(self, &resize_interlock);
        if (try event_loop.pump_ready_input(self.terminal, &self.should_exit, .{
            .ctx = self,
            .collect_facts = collect_facts,
            .next_collected_byte = Input.loop_next_collected_byte,
            .handle_byte = Input.loop_handle_byte,
            .settle_delivery_epoch = Input.loop_settle_delivery_epoch,
            .commit_frame = loop_commit_frame,
        })) |_| self.should_exit = true;
        try self.flush_draft();
        try Intents.poll(self);
        try self.commit_frame();
        if (self.should_exit) {
            if (self.session_id()) |id| _ = try self.send("_reirin/turn/cancel", .{ .session_id = id });
            try self.connection.flush_pending();
            return error.Cancelled;
        }
        try self.connection.flush_pending();
    }

    fn loop_commit_frame(raw: *anyopaque) !void {
        const self: *Self = @ptrCast(@alignCast(raw));
        try self.commit_frame();
    }

    fn poll_timeout(raw: *anyopaque, default: i32) i32 {
        const self: *Self = @ptrCast(@alignCast(raw));
        var schedule: event_loop.WakeSchedule = .{};
        Renderer.schedule_wake(self, &schedule, &resize_interlock);
        if (full_access_warning_state == .due and self.connection_state == .connected) schedule.dueIn(16);
        if (self.connection_state == .connected and !Surfaces.active(self) and self.draft_inflight == null and self.submit_inflight == null and (self.draft_dirty or Intents.busy(self))) schedule.dueIn(16);
        const now = io_mod.milliTimestamp();
        if (Input.next_wake_ms(self)) |deadline| schedule.dueAt(deadline, now);
        if (Surfaces.next_wake_ms(self)) |deadline| schedule.dueAt(deadline, now);
        if (self.terminal_input_runtime.terminal_cursor_probe.pollDeadlineMs()) |deadline| schedule.dueAt(deadline, now);
        if (self.terminal_input_runtime.terminal_theme_monitor.pollDeadlineMs()) |deadline| schedule.dueAt(deadline, now);
        var result = schedule.timeoutMs();
        if (result == 0) {
            self.immediate_wake_streak +|= 1;
            if (self.immediate_wake_streak > 8) result = 16;
        } else self.immediate_wake_streak = 0;
        if (comptime builtin.os.tag == .windows) return if (result < 0) 100 else @min(result, 100);
        if (comptime builtin.os.tag == .wasi) return if (result < 0) 16 else @min(result, 16);
        return if (result < 0) default else result;
    }
};

fn field(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}
fn string(value: ?Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}
fn unsigned(value: ?Value) ?u64 {
    const present = value orelse return null;
    return switch (present) {
        .integer => |number| std.math.cast(u64, number),
        .number_string => |number| std.fmt.parseInt(u64, number, 10) catch null,
        else => null,
    };
}
fn json_value(alloc: Allocator, value: anytype) !OwnedValue {
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
    return std.json.parseFromSlice(Value, alloc, out.written(), .{ .allocate = .alloc_always });
}
fn environment_value(alloc: Allocator, environment: *const std.process.Environ.Map) !OwnedValue {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    var object: std.json.ObjectMap = .empty;
    var iterator = environment.iterator();
    while (iterator.next()) |entry| try object.put(a, try a.dupe(u8, entry.key_ptr.*), .{ .string = try a.dupe(u8, entry.value_ptr.*) });
    const owned_arena = try alloc.create(std.heap.ArenaAllocator);
    owned_arena.* = arena;
    return .{ .arena = owned_arena, .value = .{ .object = object } };
}
fn configure_value(alloc: Allocator, environment: *const std.process.Environ.Map, modifiers: cli_surface.LaunchModifiers, pinned_locale: ?[]const u8) !OwnedValue {
    var env = try environment_value(alloc, environment);
    defer env.deinit();
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    var json = std.json.Stringify{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    try json.beginObject();
    try json.objectField("environment");
    try json.write(env.value);
    if (pinned_locale) |locale| {
        try json.objectField("locale");
        try json.write(locale);
    }
    try json.objectField("context_limits");
    try json.beginObject();
    for (modifiers.context_limit_overrides) |override| {
        try json.objectField(@tagName(override.name));
        switch (override.value) {
            .bytes => |bytes| try json.write(bytes),
            .off => try json.write("off"),
        }
    }
    try json.endObject();
    try json.objectField("additional_workspace_dirs");
    try json.beginArray();
    for (modifiers.additional_directories) |path| {
        const absolute = try io_mod.realpathAlloc(alloc, path);
        defer alloc.free(absolute);
        try json.write(absolute);
    }
    try json.endArray();
    try json.objectField("no_additional_dirs");
    try json.write(modifiers.saved_directories_suppressed);
    try json.objectField("launch");
    try json.beginObject();
    if (modifiers.provider_override) |provider| {
        try json.objectField("provider");
        try json.write(provider.label());
    }
    if (modifiers.model_override) |model| {
        try json.objectField("model");
        try json.write(model);
    }
    if (modifiers.effort_override) |effort| {
        try json.objectField("effort");
        try json.write(effort.label());
    }
    if (modifiers.fast_override) |fast| {
        try json.objectField("fast");
        try json.write(fast);
    }
    inline for (.{ .{ "reply_style", "output_style_override" }, .{ "language", "language_override" } }) |mapping| {
        if (@field(modifiers, mapping[1])) |setting| {
            try json.objectField(mapping[0]);
            try json.write(@tagName(setting));
        }
    }
    try json.endObject();
    try json.endObject();
    return std.json.parseFromSlice(Value, alloc, out.written(), .{ .allocate = .alloc_always });
}
fn wake(raw: ?*anyopaque) void {
    const signal: *ui_wake.WakeSignal = @ptrCast(@alignCast(raw orelse return));
    signal.notify();
}
fn emit_bell(raw: *anyopaque) void {
    const self: *App = @ptrCast(@alignCast(raw));
    app_lifecycle.writeLifecycleTerminalBytes(&self.shell, &self.metrics, "\x07") catch {};
}
fn resized(_: std.posix.SIG) callconv(.c) void {
    resize_interlock.noteResizeSignal();
    ui_wake.notify();
}
fn resized_wasm() callconv(.c) void {
    resize_interlock.noteResizeSignal();
}

const ExitSigintGuard = struct {
    previous: ?std.posix.Sigaction = null,

    fn init() ExitSigintGuard {
        if (comptime !shell_runtime.supports_resize_signal) return .{};
        const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var previous: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.INT, &ignore, &previous);
        return .{ .previous = previous };
    }

    fn deinit(self: *ExitSigintGuard) void {
        if (comptime !shell_runtime.supports_resize_signal) return;
        if (self.previous) |previous| std.posix.sigaction(std.posix.SIG.INT, &previous, null);
        self.previous = null;
    }
};
const LocalNotice = enum { unsupported_request, connection_failed, request_failed, submit_unknown, draft_overlap, draft_replaced, already_submitted };
fn localized(locale: i18n.Locale, message: LocalNotice) []const u8 {
    return switch (message) {
        .draft_overlap => switch (locale) {
            .en => "Another window edited the same part of the draft. Both versions were kept; check the composer.",
            .zh => "另一个窗口编辑了草稿的同一部分。两个版本都已保留，请检查输入框。",
            .ja => "別のウィンドウが下書きの同じ箇所を編集しました。両方の版を残しています。入力欄を確認してください。",
        },
        .draft_replaced => switch (locale) {
            .en => "Another window changed the draft. Your text was kept and replaces it; check the composer.",
            .zh => "另一个窗口更改了草稿。已保留你的文本并以其为准，请检查输入框。",
            .ja => "別のウィンドウが下書きを変更しました。あなたのテキストを残して置き換えました。入力欄を確認してください。",
        },
        .already_submitted => switch (locale) {
            .en => "Another window already sent this prompt.",
            .zh => "另一个窗口已发送此提示。",
            .ja => "別のウィンドウがこのプロンプトを送信済みです。",
        },
        .unsupported_request => switch (locale) {
            .en => "This terminal client does not support that request.",
            .zh => "此终端客户端不支持该请求。",
            .ja => "この端末クライアントはそのリクエストに対応していません。",
        },
        .connection_failed => switch (locale) {
            .en => "Could not connect to the daemon.",
            .zh => "无法连接到守护进程。",
            .ja => "デーモンに接続できませんでした。",
        },
        .request_failed => switch (locale) {
            .en => "The request could not be completed. Your draft is preserved.",
            .zh => "请求未能完成，草稿已保留。",
            .ja => "リクエストを完了できませんでした。下書きは保持されています。",
        },
        .submit_unknown => switch (locale) {
            .en => "The connection was lost during submission. Check the transcript before submitting your preserved draft again.",
            .zh => "提交时连接中断。草稿已保留，请检查对话记录后再决定是否重新提交。",
            .ja => "送信中に接続が切れました。下書きは保持されています。再送信の前に会話履歴を確認してください。",
        },
    };
}

// The daemon is the mocked system boundary. These tests exercise ordinary
// protocol JSON through Connection and App.handle_event, not private reducers.
const TestPeer = struct {
    alloc: Allocator,
    receiver: ?connection_mod.Receiver = null,
    lines: std.ArrayList(OwnedValue) = .empty,
    connects: usize = 0,
    disconnected: bool = false,
    fail_handoff: bool = false,
    interrupt_handoff: bool = false,
    /// Hangs up right after answering initialize, before the UI drains it.
    close_after_initialize: bool = false,
    /// Rejects initialize like a daemon that cannot load the profile settings.
    settings_error: ?[]const u8 = null,
    /// The App's terminal: bells and handoff receipts must never reach the
    /// test runner's stdout, which carries its framed protocol.
    terminal_dir: ?std.testing.TmpDir = null,
    terminal: ?std.Io.File = null,

    fn backend(self: *TestPeer) connection_mod.Backend {
        return .{ .context = self, .connect_fn = connect, .message_fn = message, .poll_fn = poll, .disconnect_fn = disconnect };
    }

    fn deinit(self: *TestPeer) void {
        for (self.lines.items) |*line| line.deinit();
        self.lines.deinit(self.alloc);
        if (self.terminal) |file| file.close(std.testing.io);
        if (self.terminal_dir) |*dir| dir.cleanup();
    }

    fn connect(raw: *anyopaque, receiver: connection_mod.Receiver) !void {
        const self: *TestPeer = @ptrCast(@alignCast(raw));
        self.connects += 1;
        self.receiver = receiver;
    }

    fn message(raw: *anyopaque, bytes: []const u8) !void {
        const self: *TestPeer = @ptrCast(@alignCast(raw));
        var parsed = try std.json.parseFromSlice(Value, self.alloc, bytes, .{ .allocate = .alloc_always });
        self.lines.append(self.alloc, parsed) catch |err| {
            parsed.deinit();
            return err;
        };
        const method = string(field(parsed.value, "method")) orelse return;
        const id = field(parsed.value, "id") orelse return;
        if (std.mem.eql(u8, method, "_reirin/connection/configure")) {
            try self.emit(.{ .jsonrpc = "2.0", .id = id, .result = @as(struct {}, .{}) });
        } else if (std.mem.eql(u8, method, "initialize")) {
            if (self.settings_error) |name| {
                return self.emit(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32000, .message = "Unable to read profile settings", .data = .{ .code = "invalid_params", .settings_error = name } } });
            }
            try self.emit(.{ .jsonrpc = "2.0", .id = id, .result = .{ ._meta = .{ .reirin = .{ .reirin_protocol = 1, .locale = "en" } } } });
            if (self.close_after_initialize) {
                self.close_after_initialize = false;
                const receiver = self.receiver.?;
                receiver.close_fn(receiver.context);
            }
        } else if (std.mem.eql(u8, method, "_reirin/session/detach")) {
            if (comptime shell_runtime.supports_resize_signal) {
                if (self.interrupt_handoff) _ = std.c.raise(std.posix.SIG.INT);
            }
            if (self.fail_handoff) {
                try self.emit(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32000, .message = "Persistence failed", .data = .{ .code = "internal_error" } } });
            } else {
                try self.emit(.{ .jsonrpc = "2.0", .id = id, .result = .{ .resume_session_id = "s" } });
            }
        }
    }

    fn poll(_: *anyopaque) !void {}

    fn disconnect(raw: *anyopaque) void {
        const self: *TestPeer = @ptrCast(@alignCast(raw));
        self.disconnected = true;
        self.receiver = null;
    }

    fn emit(self: *TestPeer, value: anytype) !void {
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        try std.json.Stringify.value(value, .{}, &out.writer);
        const receiver = self.receiver orelse return error.TestPeerDisconnected;
        try receiver.receive_fn(receiver.context, out.written());
    }

    fn last(self: *const TestPeer, method: []const u8) !Value {
        var index = self.lines.items.len;
        while (index > 0) {
            index -= 1;
            const value = self.lines.items[index].value;
            if (std.mem.eql(u8, string(field(value, "method")) orelse "", method)) return value;
        }
        return error.TestExpectedRequest;
    }

    fn count(self: *const TestPeer, method: []const u8) usize {
        var total: usize = 0;
        for (self.lines.items) |line| {
            if (std.mem.eql(u8, string(field(line.value, "method")) orelse "", method)) total += 1;
        }
        return total;
    }

    fn respond(self: *TestPeer, method: []const u8, result: anytype) !void {
        try self.emit(.{ .jsonrpc = "2.0", .id = field(try self.last(method), "id").?, .result = result });
    }

    fn pump(_: *TestPeer, app: *App) !void {
        app.connection.poll();
        while (app.connection.next_event()) |event_value| {
            var event = event_value;
            defer event.deinit(app.alloc);
            try app.handle_event(&event);
        }
        try app.connection.flush_pending();
    }

    fn start(self: *TestPeer, app: *App) !void {
        try app.connection.start();
        app.connection_started = true;
        for (0..4) |_| try self.pump(app);
    }

    fn attach_snapshot(self: *TestPeer, app: *App, seq: u64, revision: u64, text: []const u8) !void {
        var snapshot_value = try test_snapshot(self.alloc, seq, revision, text);
        defer snapshot_value.deinit();
        try self.respond("_reirin/session/attach", .{ .snapshot = snapshot_value.value });
        try self.pump(app);
    }
};

fn test_app(peer: *TestPeer) !App {
    var environment = std.process.Environ.Map.init(peer.alloc);
    defer environment.deinit();
    try environment.put("LANG", "en_US.UTF-8");
    try environment.put("TEST_CAPTURED_VALUE", "quoted=\"value\"\nnext");
    try environment.put("TEST_EMPTY_VALUE", "");
    try environment.put("SHELL", "/bin/sh");
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    var launch: cli_surface.InteractiveLaunch = .{ .requested_resume = .{ .id = try peer.alloc.dupe(u8, "s") } };
    defer launch.deinit(peer.alloc);
    peer.terminal_dir = std.testing.tmpDir(.{});
    peer.terminal = try peer.terminal_dir.?.dir.createFile(std.testing.io, "terminal", .{ .read = true });
    var app = try App.init_with_backend(peer.alloc, &launch, peer.backend(), null);
    app.shell.stdout_file = peer.terminal.?;
    return app;
}

fn test_snapshot(alloc: Allocator, seq: u64, revision: u64, text: []const u8) !OwnedValue {
    return json_value(alloc, .{
        .session = .{ .session_id = "s", .title = "Session", .workspace_root = "/tmp/project", .created_at_ms = 1, .updated_at_ms = 1, .running = false, .background_turns = 0, .attention = 0, .model = "model", .attached_clients = 1, .history_len = 0 },
        .seq = seq,
        .blocks = [_]Value{},
        .draft = .{ .revision = revision, .text = text, .attachments = [_]Value{}, .skills = [_][]const u8{} },
        .interactions = [_]Value{},
        .status = .{ .phase = "idle", .label = "Idle" },
        .progress = .{ .nodes = [_]Value{} },
        .activity = [_]Value{},
        .children = [_]Value{},
        .background = [_]Value{},
        .usage = @as(struct {}, .{}),
        .config = .{ .model = "model", .provider = "provider", .fast_mode = false, .permission_mode = "ask", .full_access_acknowledged = false, .notifications = .{ .turn_end = true, .attention_required = true, .max = false }, .workspaces = [_][]const u8{"/tmp/project"} },
    });
}

test "daemon app initialization leaves terminal and connection inert" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 0), peer.connects);
    try std.testing.expectEqual(@as(usize, 0), peer.lines.items.len);
    try std.testing.expect(!app.terminal.raw_enabled);
    try std.testing.expect(!app.connection_started);
}

test "daemon app preserves preattach edits and serializes submit behind draft acknowledgement" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try app.input_runtime.edit_state.setText(app.alloc, "local before attach");
    try app.draft_changed();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 4, "remote draft");
    const update = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqualStrings("local before attach", string(field(update, "text")).?);
    try std.testing.expectEqual(@as(?u64, 4), unsigned(field(update, "base_revision")));
    try daemon_input.Runtime(App).loop_handle_byte(&app, '\r');
    try intent_mod.Runtime(App).poll(&app);
    try peer.pump(&app);
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/turn/submit"));
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "draft", .origin_connection_id = 1, .draft = .{ .revision = 5, .text = "local before attach", .attachments = [_]Value{}, .skills = [_][]const u8{} } } });
    try peer.respond("_reirin/draft/update", .{ .revision = 5 });
    try peer.pump(&app);
    const submitted = field(try peer.last("_reirin/turn/submit"), "params").?;
    try std.testing.expectEqual(@as(?u64, 5), unsigned(field(submitted, "draft_revision")));
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try app.input_runtime.edit_state.setText(app.alloc, "new edit during submit");
    try app.draft_changed();
    try peer.respond("_reirin/turn/submit", .{ .turn_id = "turn-1" });
    try peer.pump(&app);
    const newer = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqualStrings("new edit during submit", string(field(newer, "text")).?);
    try std.testing.expectEqual(@as(?u64, 6), unsigned(field(newer, "base_revision")));
}

test "daemon app polls an owned submission after its projected draft is destroyed" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 3, "");
    try app.execute_command("/status");
    {
        var draft = try json_value(app.alloc, .{
            .text = "queued while draft update is pending",
            .attachments = .{.{ .blob_id = "image-1", .mime_type = "image/png", .size = 42, .span = .{ .start = 0, .end = 10 } }},
            .skills = .{"skill-1"},
            .skill_tokens = .{.{ .start = 0, .end = 5, .name = "skill-1", .path = "/tmp/skill-1", .display_source = "project", .owns_trailing_separator = true }},
        });
        defer draft.deinit();
        _ = try app.submit_draft(.follow_up, draft.value);
        // Destroy the borrowed object's map deterministically, rather than
        // relying on the allocator to recycle freed projection memory.
        draft.value.object.clearRetainingCapacity();
    }
    try intent_mod.Runtime(App).poll(&app);
    try peer.pump(&app);
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/draft/update"));
    try peer.respond("_reirin/command/execute", @as(struct {}, .{}));
    try peer.pump(&app);
    // Identical text/blob identity with a different authoritative occurrence
    // must synchronize the frozen draft, never consume the remote revision.
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "draft", .origin_connection_id = 99, .draft = .{
        .revision = 3,
        .text = "queued while draft update is pending",
        .attachments = .{.{ .blob_id = "image-1", .mime_type = "image/png", .size = 42, .span = .{ .start = 11, .end = 21 } }},
        .skills = .{"skill-1"},
        .skill_tokens = .{.{ .start = 0, .end = 5, .name = "skill-1", .path = "/tmp/skill-1", .display_source = "project", .owns_trailing_separator = true }},
    } } });
    try peer.pump(&app);
    try intent_mod.Runtime(App).poll(&app);
    try peer.pump(&app);
    const update = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqualStrings("queued while draft update is pending", string(field(update, "text")).?);
    const attachments = field(update, "attachments").?.array.items;
    try std.testing.expectEqualStrings("image-1", string(field(attachments[0], "blob_id")).?);
    try std.testing.expectEqualStrings("skill-1", field(update, "skills").?.array.items[0].string);
    try std.testing.expectEqual(@as(?u64, 10), unsigned(field(field(attachments[0], "span").?, "end")));
    const tokens = field(update, "skill_tokens").?.array.items;
    try std.testing.expectEqualStrings("/tmp/skill-1", string(field(tokens[0], "path")).?);
    const update_id = field(try peer.last("_reirin/draft/update"), "id").?;
    try peer.emit(.{ .jsonrpc = "2.0", .id = update_id, .@"error" = .{ .code = -32000, .message = "Draft changed", .data = .{ .code = "draft_conflict", .draft = .{ .revision = 8, .text = "another client's draft" } } } });
    try peer.pump(&app);
    try intent_mod.Runtime(App).poll(&app);
    try peer.pump(&app);
    const retried = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqual(@as(?u64, 8), unsigned(field(retried, "base_revision")));
    try std.testing.expectEqualStrings("queued while draft update is pending", string(field(retried, "text")).?);
    try peer.respond("_reirin/draft/update", .{ .revision = 9 });
    try peer.pump(&app);
    try intent_mod.Runtime(App).poll(&app);
    try peer.pump(&app);
    const submitted = field(try peer.last("_reirin/turn/submit"), "params").?;
    try std.testing.expectEqualStrings("follow_up", string(field(submitted, "mode")).?);
    try std.testing.expectEqual(@as(?u64, 9), unsigned(field(submitted, "draft_revision")));
}

test "daemon app superseded submission installs host merge and appends only newer local edits" {
    for ([_]bool{ false, true }) |newer_edits| {
        var peer = TestPeer{ .alloc = std.testing.allocator };
        defer peer.deinit();
        var app = try test_app(&peer);
        defer app.deinit();
        try peer.start(&app);
        try peer.attach_snapshot(&app, 0, 0, "");
        var draft = try json_value(app.alloc, .{ .text = "frozen", .attachments = [_]Value{}, .skills = [_][]const u8{}, .skill_tokens = [_]Value{} });
        defer draft.deinit();
        _ = try app.submit_draft(.prompt, draft.value);
        try intent_mod.Runtime(App).poll(&app);
        try peer.pump(&app);
        try peer.respond("_reirin/draft/update", .{ .revision = 1 });
        try peer.pump(&app);
        try intent_mod.Runtime(App).poll(&app);
        try peer.pump(&app);
        if (newer_edits) {
            try app.input_runtime.edit_state.setText(app.alloc, "local after submit");
            try app.draft_changed();
        }
        const updates = peer.count("_reirin/draft/update");
        const submit_id = field(try peer.last("_reirin/turn/submit"), "id").?;
        try peer.emit(.{ .jsonrpc = "2.0", .id = submit_id, .@"error" = .{ .code = -32000, .message = "Submission restored into the shared draft", .data = .{ .code = "submission_superseded", .draft = .{ .revision = 3, .text = "frozen\n\nother client", .attachments = [_]Value{}, .skills = [_][]const u8{}, .skill_tokens = [_]Value{} } } } });
        try peer.pump(&app);
        const expected = if (newer_edits) "frozen\n\nother client\n\nlocal after submit" else "frozen\n\nother client";
        try std.testing.expectEqualStrings(expected, app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(?u64, null), app.submit_inflight);
        try std.testing.expectEqual(updates, peer.count("_reirin/draft/update"));
        try app.flush_draft();
        try peer.pump(&app);
        try std.testing.expectEqual(updates + @as(usize, if (newer_edits) 1 else 0), peer.count("_reirin/draft/update"));
        if (newer_edits) {
            const update = field(try peer.last("_reirin/draft/update"), "params").?;
            try std.testing.expectEqual(@as(?u64, 3), unsigned(field(update, "base_revision")));
            try std.testing.expectEqualStrings(expected, string(field(update, "text")).?);
        }
    }
}

test "daemon app missing credentials retain frozen input while other failures restore or discard without hiding feedback" {
    const Scenario = enum { published, missing_reference, missing_block, wrong_block, transport, other, internal };
    for (std.enums.values(Scenario)) |scenario| {
        var peer = TestPeer{ .alloc = std.testing.allocator };
        defer peer.deinit();
        var app = try test_app(&peer);
        defer app.deinit();
        try peer.start(&app);
        try peer.attach_snapshot(&app, 0, 0, "");
        var draft = try json_value(app.alloc, .{ .text = "keyless input", .attachments = [_]Value{}, .skills = [_][]const u8{}, .skill_tokens = [_]Value{} });
        defer draft.deinit();
        _ = try app.submit_draft(.prompt, draft.value);
        try intent_mod.Runtime(App).poll(&app);
        try peer.pump(&app);
        try peer.respond("_reirin/draft/update", .{ .revision = 1 });
        try peer.pump(&app);
        try intent_mod.Runtime(App).poll(&app);
        try peer.pump(&app);
        const auth_message = "The configured provider credential is unavailable. Add its API key with /provider.";
        if (scenario != .missing_block) {
            try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{
                .session_id = "s",
                .seq = 1,
                .type = "block_added",
                .block = .{ .block_id = "auth-rejection-1", .kind = if (scenario == .wrong_block) "assistant" else "notice", .created_at_ms = 1, .level = "warning", .code = "auth", .text = auth_message, .streaming = false },
            } });
            try peer.pump(&app);
        }
        const local_notices = app.render.notices.items.len;
        if (scenario == .transport) {
            const receiver = peer.receiver.?;
            receiver.close_fn(receiver.context);
        } else {
            const submit_id = field(try peer.last("_reirin/turn/submit"), "id").?;
            try peer.emit(.{ .jsonrpc = "2.0", .id = submit_id, .@"error" = .{ .code = -32000, .message = auth_message, .data = .{
                .code = switch (scenario) {
                    .other => "provider_settings_blocked",
                    .internal => "internal_error",
                    else => "provider_credential_unavailable",
                },
                .notice_block_id = if (scenario == .missing_reference or scenario == .other or scenario == .internal) @as(?[]const u8, null) else "auth-rejection-1",
            } } });
        }
        if (scenario == .transport) {
            try std.testing.expectError(error.ClientDisconnected, peer.pump(&app));
            // One pulse records closure; the next drains correlated failures.
            try std.testing.expectError(error.ClientDisconnected, peer.pump(&app));
        } else try peer.pump(&app);
        const retained_auth = scenario != .transport and scenario != .other and scenario != .internal;
        // A prompt the host accepted and then failed to admit is discarded,
        // as main does; unknown outcomes and refusals restore.
        const restored = scenario == .transport or scenario == .other;
        try std.testing.expectEqualStrings(if (restored) "keyless input" else "", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(retained_auth, app.awaiting_auth());
        if (retained_auth) try std.testing.expectEqualStrings("keyless input", string(field(app.intents.awaiting_auth.?.draft.value, "text")).?);
        try std.testing.expectEqual(@as(?u64, null), app.submit_inflight);
        try std.testing.expect(app.intents.active == null);
        try std.testing.expectEqual(retained_auth, intent_mod.Runtime(App).busy(&app));
        try std.testing.expectEqual(@as(u64, 1), app.draft_revision);
        try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/turn/submit"));
        if (scenario == .published) {
            try std.testing.expectEqual(local_notices, app.render.notices.items.len);
            const blocks = field(app.snapshot().?, "blocks").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), blocks.len);
            try std.testing.expectEqualStrings("auth-rejection-1", string(field(blocks[0], "block_id")).?);
            try std.testing.expectEqualStrings(auth_message, string(field(blocks[0], "text")).?);
        } else {
            const expected = if (scenario == .transport) localized(app.locale, .submit_unknown) else auth_message;
            var failures: usize = 0;
            for (app.render.notices.items[local_notices..]) |notice| {
                if (std.mem.eql(u8, notice.body, expected)) failures += 1;
            }
            try std.testing.expectEqual(@as(usize, 1), failures);
        }
    }
}

test "daemon app awaiting auth keeps frozen composer retries once per config and discards on Escape or CtrlC" {
    try @import("test_tier").requireSlow();
    const Outcome = enum { admitted, still_missing, escape, ctrl_c };
    const Input = daemon_input.Runtime(App);
    const Intents = intent_mod.Runtime(App);
    for (std.enums.values(Outcome)) |outcome| {
        var peer = TestPeer{ .alloc = std.testing.allocator };
        defer peer.deinit();
        var app = try test_app(&peer);
        defer app.deinit();
        try peer.start(&app);
        try peer.attach_snapshot(&app, 0, 0, "");
        const local_notices = app.render.notices.items.len;
        try app.input_runtime.edit_state.setText(app.alloc, "frozen auth request");
        try Input.loop_handle_byte(&app, '\r');
        try Intents.poll(&app);
        try peer.pump(&app);
        try peer.respond("_reirin/draft/update", .{ .revision = 1 });
        try peer.pump(&app);
        try Intents.poll(&app);
        try peer.pump(&app);
        const auth_message = "The configured provider credential is unavailable. Add its API key with /provider.";
        try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "block_added", .block = .{ .block_id = "auth-pending-1", .kind = "notice", .created_at_ms = 1, .level = "warning", .code = "auth", .text = auth_message } } });
        try peer.emit(.{ .jsonrpc = "2.0", .id = field(try peer.last("_reirin/turn/submit"), "id").?, .@"error" = .{ .code = -32000, .message = auth_message, .data = .{ .code = "provider_credential_unavailable", .notice_block_id = "auth-pending-1" } } });
        try peer.pump(&app);
        try std.testing.expect(app.awaiting_auth());
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), app.input.submitted.items.len);
        try std.testing.expectEqualStrings("frozen auth request", string(field(app.intents.awaiting_auth.?.draft.value, "text")).?);
        const footer = try @import("../../ui/daemon_footer.zig").Runtime(App).context(&app);
        try std.testing.expect(footer.pending_prompt_auth);
        var label: [256]u8 = undefined;
        const activity = @import("../../ui/footer/render_input.zig").frameOwnedActivityProjection(&label, &app.shell, footer, null);
        try std.testing.expectEqualStrings(@import("../i18n/messages/ui_footer.zig").text(.en, .awaiting_auth), activity.turn_thinking.label);
        try std.testing.expectEqual(local_notices, app.render.notices.items.len);
        for (0..3) |_| try Intents.poll(&app);
        try peer.pump(&app);
        try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/turn/submit"));

        if (outcome == .escape or outcome == .ctrl_c) {
            try Input.loop_handle_byte(&app, if (outcome == .escape) 0x1b else 3);
            if (outcome == .escape) try Input.tick(&app, app.terminal_input_runtime.terminal_action_decoder.flushDeadlineMs(daemon_input.input_escape_timeout_ms).? + 1);
            try std.testing.expect(!app.awaiting_auth());
            try std.testing.expectEqual(@as(usize, 0), app.input.submitted.items.len);
            try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        } else {
            // Authentication commands bypass the paused original, but a config
            // event cannot race its still-unanswered command response.
            try app.execute_command("/login");
            try Intents.poll(&app);
            try peer.pump(&app);
            try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/command/execute"));
        }
        var updated = try test_snapshot(app.alloc, 2, 1, "frozen auth request");
        defer updated.deinit();
        try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 2, .type = "config", .config = field(updated.value, "config").? } });
        try peer.pump(&app);
        if (outcome == .escape or outcome == .ctrl_c) {
            try Intents.poll(&app);
            try peer.pump(&app);
            try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/turn/submit"));
            continue;
        }
        try Intents.poll(&app);
        try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/turn/submit"));
        try peer.respond("_reirin/command/execute", @as(struct {}, .{}));
        try peer.pump(&app);
        for (0..3) |_| try Intents.poll(&app);
        try peer.pump(&app);
        try std.testing.expectEqual(@as(usize, 2), peer.count("_reirin/turn/submit"));
        if (outcome == .still_missing) {
            try peer.emit(.{ .jsonrpc = "2.0", .id = field(try peer.last("_reirin/turn/submit"), "id").?, .@"error" = .{ .code = -32000, .message = auth_message, .data = .{ .code = "provider_credential_unavailable", .notice_block_id = "auth-pending-1" } } });
            try peer.pump(&app);
            try std.testing.expect(app.awaiting_auth());
            try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(local_notices, app.render.notices.items.len);
            try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 2, .type = "config", .config = field(updated.value, "config").? } });
            try peer.pump(&app);
            try Intents.poll(&app);
            try peer.pump(&app);
            try std.testing.expectEqual(@as(usize, 2), peer.count("_reirin/turn/submit"));
            try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 3, .type = "config", .config = field(updated.value, "config").? } });
            try peer.pump(&app);
            for (0..3) |_| try Intents.poll(&app);
            try peer.pump(&app);
            try std.testing.expectEqual(@as(usize, 3), peer.count("_reirin/turn/submit"));
        }
        try peer.respond("_reirin/turn/submit", .{ .turn_id = "admitted-auth-turn" });
        try peer.pump(&app);
        for (0..3) |_| try Intents.poll(&app);
        try peer.pump(&app);
        try std.testing.expect(!app.awaiting_auth());
        try std.testing.expectEqual(@as(usize, 0), app.input.submitted.items.len);
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(u64, 2), app.draft_revision);
        try std.testing.expectEqual(@as(usize, if (outcome == .still_missing) 3 else 2), peer.count("_reirin/turn/submit"));
    }
}

test "daemon app conflict rebases without replacing user text or submitting early" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 1, "");
    try app.input_runtime.edit_state.setText(app.alloc, "keep my edit");
    try app.draft_changed();
    try peer.pump(&app);
    const request_id = field(try peer.last("_reirin/draft/update"), "id").?;
    try daemon_input.Runtime(App).loop_handle_byte(&app, 17);
    try intent_mod.Runtime(App).poll(&app);
    try peer.emit(.{ .jsonrpc = "2.0", .id = request_id, .@"error" = .{ .code = -32000, .message = "Draft changed", .data = .{ .code = "draft_conflict", .draft = .{ .revision = 9, .text = "other window", .attachments = [_]Value{}, .skills = [_][]const u8{} } } } });
    try peer.pump(&app);
    try intent_mod.Runtime(App).poll(&app);
    try peer.pump(&app);
    const retried = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqual(@as(?u64, 9), unsigned(field(retried, "base_revision")));
    try std.testing.expectEqualStrings("keep my edit", string(field(retried, "text")).?);
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/turn/submit"));
}

test "daemon app merges a concurrent peer typist on conflict instead of overwriting it" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try app.input_runtime.edit_state.setText(app.alloc, "ab");
    try app.draft_changed();
    try peer.pump(&app);
    try peer.respond("_reirin/draft/update", .{ .revision = 1 });
    try peer.pump(&app);
    try app.input_runtime.edit_state.setText(app.alloc, "abcdefgh");
    try app.draft_changed();
    try peer.pump(&app);
    const update_id = field(try peer.last("_reirin/draft/update"), "id").?;
    try peer.emit(.{ .jsonrpc = "2.0", .id = update_id, .@"error" = .{ .code = -32000, .message = "Draft changed", .data = .{ .code = "draft_conflict", .draft = .{ .revision = 2, .text = "abWXYZ", .attachments = [_]Value{}, .skills = [_][]const u8{} } } } });
    try peer.pump(&app);
    const retried = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqual(@as(?u64, 2), unsigned(field(retried, "base_revision")));
    try std.testing.expectEqualStrings("abWXYZcdefgh", string(field(retried, "text")).?);
    try std.testing.expectEqualStrings("abWXYZcdefgh", app.input_runtime.edit_state.input.items);
    // The local caret stays after the local typing.
    try std.testing.expectEqual(@as(usize, 12), app.input_runtime.edit_state.cursor);
}

test "daemon app peer draft edits keep the local caret on the same character" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 1, "hello world");
    try std.testing.expectEqualStrings("hello world", app.input_runtime.edit_state.input.items);
    app.input_runtime.edit_state.cursor = 5;
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "draft", .origin_connection_id = 2, .draft = .{ .revision = 2, .text = "Hi, hello world", .attachments = [_]Value{}, .skills = [_][]const u8{} } } });
    try peer.pump(&app);
    try std.testing.expectEqualStrings("Hi, hello world", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 9), app.input_runtime.edit_state.cursor);
}

test "daemon app adopts a lower conflict revision instead of retrying a stale one forever" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 15, "");
    try app.input_runtime.edit_state.setText(app.alloc, "typed");
    try app.draft_changed();
    try peer.pump(&app);
    // The host's draft is at an older revision than this client believes, as
    // when a revision leaked in from the previously attached session.
    const update_id = field(try peer.last("_reirin/draft/update"), "id").?;
    try peer.emit(.{ .jsonrpc = "2.0", .id = update_id, .@"error" = .{ .code = -32000, .message = "Draft changed", .data = .{ .code = "draft_conflict", .draft = .{ .revision = 2, .text = "", .attachments = [_]Value{}, .skills = [_][]const u8{} } } } });
    try peer.pump(&app);
    const retried = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqual(@as(?u64, 2), unsigned(field(retried, "base_revision")));
    try std.testing.expectEqualStrings("typed", string(field(retried, "text")).?);
    try peer.respond("_reirin/draft/update", .{ .revision = 3 });
    try peer.pump(&app);
    try std.testing.expect(!app.draft_dirty and app.draft_inflight == null);
    try std.testing.expectEqualStrings("typed", app.input_runtime.edit_state.input.items);
}

test "daemon app switching sessions drops the old session's deferred draft" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    // The resume picker borrows the composer while the old session's draft
    // moves on, as when submitting `/resume` itself clears it.
    try std.testing.expect(try daemon_catalogs.Runtime(App).open(&app, "session_picker"));
    try peer.pump(&app);
    try peer.respond("_reirin/session/list", .{ .sessions = [_]struct { session_id: []const u8, title: []const u8, updated_at_ms: u64 }{.{ .session_id = "next-root", .title = "Next", .updated_at_ms = 2 }} });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "draft", .origin_connection_id = 2, .draft = .{ .revision = 3, .text = "", .attachments = [_]Value{}, .skills = [_][]const u8{} } } });
    try peer.pump(&app);
    try std.testing.expect(app.surfaces.deferred_draft != null);
    try daemon_input.Runtime(App).loop_handle_byte(&app, '\r');
    try peer.pump(&app);
    try std.testing.expectEqualStrings("next-root", string(field(field(try peer.last("_reirin/session/attach"), "params").?, "session_id")).?);
    var replacement = try test_snapshot(app.alloc, 0, 0, "");
    defer replacement.deinit();
    replacement.value.object.getPtr("session").?.object.getPtr("session_id").?.* = .{ .string = "next-root" };
    try peer.respond("_reirin/session/attach", .{ .session_id = "next-root", .snapshot = replacement.value });
    try peer.pump(&app);
    try std.testing.expect(app.surfaces.composer == null);
    try std.testing.expectEqual(@as(u64, 0), app.draft_revision);
    try app.input_runtime.edit_state.setText(app.alloc, "shared");
    try app.draft_changed();
    try peer.pump(&app);
    const update = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqualStrings("next-root", string(field(update, "session_id")).?);
    try std.testing.expectEqual(@as(?u64, 0), unsigned(field(update, "base_revision")));
}

test "daemon app losing a simultaneous submit drops the frozen prompt instead of restoring it" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 1, "race submit");
    var draft = try json_value(app.alloc, .{ .text = "race submit", .attachments = [_]Value{}, .skills = [_][]const u8{}, .skill_tokens = [_]Value{} });
    defer draft.deinit();
    // Enter froze and cleared the composer before the intent was enqueued.
    app.input_runtime.edit_state.clearRetainingCapacity();
    _ = try app.submit_draft(.prompt, draft.value);
    try intent_mod.Runtime(App).poll(&app);
    try peer.pump(&app);
    const submit_id = field(try peer.last("_reirin/turn/submit"), "id").?;
    const notices = app.render.notices.items.len;
    try peer.emit(.{ .jsonrpc = "2.0", .id = submit_id, .@"error" = .{ .code = -32000, .message = "Draft changed", .data = .{ .code = "draft_conflict", .submitted = true, .draft = .{ .revision = 2, .text = "", .attachments = [_]Value{}, .skills = [_][]const u8{} } } } });
    try peer.pump(&app);
    try intent_mod.Runtime(App).poll(&app);
    try peer.pump(&app);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(!intent_mod.Runtime(App).busy(&app));
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/draft/update"));
    try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/turn/submit"));
    try std.testing.expectEqualStrings(localized(app.locale, .already_submitted), app.render.notices.items[notices].body);
}

test "daemon app keeps the frozen revision when the winning clear arrives before send" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 1, "race submit");
    var draft = try json_value(app.alloc, .{ .text = "race submit", .attachments = [_]Value{}, .skills = [_][]const u8{}, .skill_tokens = [_]Value{} });
    defer draft.deinit();
    app.input_runtime.edit_state.clearRetainingCapacity();
    _ = try app.submit_draft(.prompt, draft.value);
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "draft", .origin_connection_id = 99, .draft = .{ .revision = 2, .text = "", .attachments = [_]Value{}, .skills = [_][]const u8{} } } });
    try peer.pump(&app);
    try intent_mod.Runtime(App).poll(&app);
    try peer.pump(&app);
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/draft/update"));
    const submit = try peer.last("_reirin/turn/submit");
    try std.testing.expectEqual(@as(?u64, 1), unsigned(field(field(submit, "params").?, "draft_revision")));
    const notices = app.render.notices.items.len;
    try peer.emit(.{ .jsonrpc = "2.0", .id = field(submit, "id").?, .@"error" = .{ .code = -32000, .message = "Draft changed", .data = .{ .code = "submission_superseded" } } });
    try peer.pump(&app);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(u64, 2), app.draft_revision);
    try std.testing.expect(!intent_mod.Runtime(App).busy(&app));
    try std.testing.expectEqualStrings(localized(app.locale, .already_submitted), app.render.notices.items[notices].body);
}

test "daemon app reflects shared drafts without resetting cursor on unrelated events" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "draft", .origin_connection_id = 77, .draft = .{ .revision = 1, .text = "shared text", .attachments = [_]Value{}, .skills = [_][]const u8{} } } });
    try peer.pump(&app);
    try std.testing.expectEqualStrings("shared text", app.input_runtime.edit_state.input.items);
    app.input_runtime.edit_state.cursor = 3;
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 2, .type = "status", .status = .{ .phase = "idle", .label = "Idle" } } });
    try peer.pump(&app);
    try std.testing.expectEqual(@as(usize, 3), app.input_runtime.edit_state.cursor);
}

test "daemon app replay gap requests a full snapshot without advancing the cursor" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 2, .type = "status", .status = .{ .phase = "idle", .label = "Idle" } } });
    try peer.pump(&app);
    const attach_params = field(try peer.last("_reirin/session/attach"), "params").?;
    try std.testing.expect(field(attach_params, "since_seq").? == .null);
    try std.testing.expectEqual(@as(?u64, 0), app.store.seq());
    try peer.attach_snapshot(&app, 2, 1, "restored");
    try std.testing.expectEqual(@as(?u64, 2), app.store.seq());
    try std.testing.expectEqualStrings("restored", app.input_runtime.edit_state.input.items);
}

test "daemon app unsupported server requests preserve string ids" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.emit(.{ .jsonrpc = "2.0", .id = "server-id", .method = "client/unsupported", .params = .{} });
    try peer.pump(&app);
    const response = peer.lines.items[peer.lines.items.len - 1].value;
    try std.testing.expectEqualStrings("server-id", string(field(response, "id")).?);
    try std.testing.expectEqual(@as(i64, -32601), field(field(response, "error").?, "code").?.integer);
}

test "daemon app shutdown propagates handoff persistence failure and only detaches" {
    var peer = TestPeer{ .alloc = std.testing.allocator, .fail_handoff = true };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try std.testing.expectError(error.DaemonResumeHandoffFailed, app.shutdown());
    try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/session/detach"));
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/daemon/stop"));
}

test "daemon app treats a frame write failed by hangup as terminal loss, not a skipped shutdown" {
    const Cause = event_loop.ExitCause;
    const failed: anyerror!Cause = error.TerminalSyncRecoveryFailed;
    try std.testing.expect(try App.loop_terminal_lost(failed, true));
    try std.testing.expectError(error.TerminalSyncRecoveryFailed, App.loop_terminal_lost(failed, false));
    try std.testing.expect(try App.loop_terminal_lost(@as(anyerror!Cause, .input_closed), false));
    try std.testing.expect(try App.loop_terminal_lost(@as(anyerror!Cause, .requested_exit), true));
    try std.testing.expect(!try App.loop_terminal_lost(@as(anyerror!Cause, .requested_exit), false));
}

var test_sigints: std.atomic.Value(usize) = .init(0);
fn test_sigint(_: std.posix.SIG) callconv(.c) void {
    _ = test_sigints.fetchAdd(1, .seq_cst);
}

test "daemon app graceful shutdown restores SIGINT disposition after handoff" {
    if (comptime !shell_runtime.supports_resize_signal) return @import("test_tier").skip(.platform_unsupported, "SIGINT disposition requires native signal support");
    var previous: std.posix.Sigaction = undefined;
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = test_sigint }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(std.posix.SIG.INT, &action, &previous);
    defer std.posix.sigaction(std.posix.SIG.INT, &previous, null);
    test_sigints.store(0, .seq_cst);
    var peer = TestPeer{ .alloc = std.testing.allocator, .interrupt_handoff = true };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try app.shutdown();
    try std.testing.expectEqual(@as(usize, 0), test_sigints.load(.seq_cst));
    _ = std.c.raise(std.posix.SIG.INT);
    try std.testing.expectEqual(@as(usize, 1), test_sigints.load(.seq_cst));
}

test "daemon app reconnect attaches from cursor and preserves disconnected edits" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 12, 4, "shared");
    const disconnected: connection_mod.Event = .{ .state = .{ .state = .disconnected } };
    try app.handle_event(&disconnected);
    try app.input_runtime.edit_state.setText(app.alloc, "edited while disconnected");
    try app.draft_changed();
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/draft/update"));
    const reconnected: connection_mod.Event = .{ .state = .{ .state = .connected } };
    try app.handle_event(&reconnected);
    try peer.pump(&app);
    const attach_params = field(try peer.last("_reirin/session/attach"), "params").?;
    try std.testing.expectEqual(@as(?u64, 12), unsigned(field(attach_params, "since_seq")));
    try peer.attach_snapshot(&app, 15, 9, "remote while away");
    const update = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqual(@as(?u64, 9), unsigned(field(update, "base_revision")));
    try std.testing.expectEqualStrings("edited while disconnected", string(field(update, "text")).?);
}

test "daemon app reconnects when the daemon hangs up behind a queued initialize result" {
    var peer = TestPeer{ .alloc = std.testing.allocator, .close_after_initialize = true };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    // The initialize result and the hangup land in one poll; the UI drains the
    // result only after the transport already dropped readiness.
    try app.connection.start();
    app.connection_started = true;
    for (0..4) |_| {
        app.connection.poll();
        while (app.connection.next_event()) |event_value| {
            var event = event_value;
            defer event.deinit(app.alloc);
            try app.handle_event(&event);
        }
    }
    try std.testing.expect(peer.disconnected);
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/daemon/subscribe"));
    try std.testing.expect(app.connection_state == .reconnecting);
    try std.testing.expect(!app.should_exit);
}

test "daemon app unknown submit outcome restores sent draft and keeps newer edits" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 3, "sent draft");
    try daemon_input.Runtime(App).loop_handle_byte(&app, '\r');
    try intent_mod.Runtime(App).poll(&app);
    try peer.pump(&app);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try app.input_runtime.edit_state.setText(app.alloc, "newer edit");
    try app.draft_changed();
    const receiver = peer.receiver.?;
    receiver.close_fn(receiver.context);
    try std.testing.expectError(error.ClientDisconnected, peer.pump(&app));
    // One pulse records closure; the next drains correlated failures.
    try std.testing.expectError(error.ClientDisconnected, peer.pump(&app));
    try std.testing.expect(std.mem.indexOf(u8, app.input_runtime.edit_state.input.items, "sent draft") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.input_runtime.edit_state.input.items, "newer edit") != null);
    try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/turn/submit"));
}

test "daemon app sends the complete captured environment in its configure preamble" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    const configure = field(try peer.last("_reirin/connection/configure"), "params").?;
    const captured = field(configure, "environment").?;
    var count: usize = 0;
    var entries = app.environment.iterator();
    while (entries.next()) |entry| {
        count += 1;
        try std.testing.expectEqualStrings(entry.value_ptr.*, string(field(captured, entry.key_ptr.*)).?);
    }
    try std.testing.expectEqual(count, captured.object.count());
}

const TestCueSink = struct {
    successes: usize = 0,
    failures: usize = 0,
    attention: usize = 0,
    other: usize = 0,

    fn play(raw: *anyopaque, attention: bool, cue: notification_sound.Cue) void {
        const self: *TestCueSink = @ptrCast(@alignCast(raw));
        if (attention) {
            self.attention += 1;
        } else switch (cue) {
            .success => self.successes += 1,
            .@"error" => self.failures += 1,
            else => self.other += 1,
        }
    }
};

test "daemon app turn cues require an observed foreground root and a committed presentation" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    var cues: TestCueSink = .{};
    app.notification_sink = .{ .context = &cues, .play_fn = TestCueSink.play };
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "turn_started", .turn_id = "foreground", .root = "foreground" } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 2, .type = "turn_finished", .turn_id = "unknown", .outcome = "completed" } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 3, .type = "turn_started", .turn_id = "background", .root = "background" } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 4, .type = "turn_finished", .turn_id = "background", .outcome = "failed" } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 5, .type = "turn_finished", .turn_id = "foreground", .outcome = "completed" } });
    try peer.pump(&app);
    try std.testing.expectEqual(@as(usize, 0), cues.successes);
    try std.testing.expectEqual(@as(usize, 0), cues.failures);
    app.presentation_committed();
    try std.testing.expectEqual(@as(usize, 1), cues.successes);
    try std.testing.expectEqual(@as(usize, 0), cues.failures);
    // Replayed terminal events are ignored, and cancellation is silent.
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 5, .type = "turn_finished", .turn_id = "foreground", .outcome = "completed" } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 6, .type = "turn_started", .turn_id = "cancelled", .root = "foreground" } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 7, .type = "turn_finished", .turn_id = "cancelled", .outcome = "cancelled" } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 8, .type = "turn_started", .turn_id = "failed", .root = "foreground" } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 9, .type = "turn_finished", .turn_id = "failed", .outcome = "failed" } });
    try peer.pump(&app);
    app.presentation_committed();
    try std.testing.expectEqual(@as(usize, 1), cues.successes);
    try std.testing.expectEqual(@as(usize, 1), cues.failures);
}

test "daemon app attention cues stay interactive and obey live sound policy" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    var cues: TestCueSink = .{};
    app.notification_sink = .{ .context = &cues, .play_fn = TestCueSink.play };
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    for ([_][]const u8{ "root", "background", "child" }, 1..) |origin, sequence| {
        try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = sequence, .type = "interaction_opened", .interaction = .{ .interaction_id = origin, .kind = "confirm", .title = "Confirmation", .origin = .{ .kind = origin }, .created_at_ms = 0, .prompt = "Continue?", .confirm_label = "Continue", .danger = false } } });
    }
    try peer.pump(&app);
    try std.testing.expectEqual(@as(usize, 1), cues.attention);
    try test_notification_preferences(&peer, &app, 4, .{});
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 5, .type = "interaction_opened", .interaction = .{ .interaction_id = "silent", .kind = "confirm", .title = "Confirmation", .origin = .{ .kind = "root" }, .created_at_ms = 0, .prompt = "Continue?", .confirm_label = "Continue", .danger = false } } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 6, .type = "turn_started", .turn_id = "silent", .root = "foreground" } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 7, .type = "turn_finished", .turn_id = "silent", .outcome = "completed" } });
    try peer.pump(&app);
    app.presentation_committed();
    try std.testing.expectEqual(@as(usize, 1), cues.attention);
    try std.testing.expectEqual(@as(usize, 0), cues.successes);
}

fn test_full_access(peer: *TestPeer, app: *App) !void {
    try peer.start(app);
    try peer.attach_snapshot(app, 0, 0, "");
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "config", .config = .{ .model = "model", .provider = "provider", .fast_mode = false, .permission_mode = "full-access", .full_access_acknowledged = false, .notifications = .{ .turn_end = true, .attention_required = true, .max = false }, .workspaces = [_][]const u8{"/tmp/project"} } } });
    try peer.pump(app);
}

test "daemon app acknowledges a committed full-access warning once per process without inventing host state" {
    const previous = full_access_warning_state;
    full_access_warning_state = .unseen;
    defer full_access_warning_state = previous;
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try test_full_access(&peer, &app);
    // Receiving full-access mode is not evidence that a warning was displayed.
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/permissions/acknowledge_full_access"));
    // The renderer calls this public callback only after its warning frame commits.
    try app.acknowledge_full_access();
    try app.acknowledge_full_access();
    try peer.pump(&app);
    try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/permissions/acknowledge_full_access"));
    try peer.respond("_reirin/permissions/acknowledge_full_access", .{ .acknowledged = true });
    try peer.pump(&app);
    const config = field(app.snapshot().?, "config").?;
    try std.testing.expect(!field(config, "full_access_acknowledged").?.bool);
    // A later App in the same process does not make a second persistence attempt.
    var second_peer = TestPeer{ .alloc = std.testing.allocator };
    defer second_peer.deinit();
    var second = try test_app(&second_peer);
    defer second.deinit();
    try test_full_access(&second_peer, &second);
    try second.acknowledge_full_access();
    try second_peer.pump(&second);
    try std.testing.expectEqual(@as(usize, 0), second_peer.count("_reirin/permissions/acknowledge_full_access"));
}

test "daemon app failed full-access acknowledgement is not retried or fabricated" {
    const previous = full_access_warning_state;
    full_access_warning_state = .unseen;
    defer full_access_warning_state = previous;
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try test_full_access(&peer, &app);
    try app.acknowledge_full_access();
    try peer.pump(&app);
    const id = field(try peer.last("_reirin/permissions/acknowledge_full_access"), "id").?;
    try peer.emit(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32000, .message = "Could not save the acknowledgement", .data = .{ .code = "permission_denied" } } });
    try peer.pump(&app);
    try app.acknowledge_full_access();
    try peer.pump(&app);
    try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/permissions/acknowledge_full_access"));
    try std.testing.expect(!field(field(app.snapshot().?, "config").?, "full_access_acknowledged").?.bool);
}

fn boolean(value: ?Value) ?bool {
    const present = value orelse return null;
    return if (present == .bool) present.bool else null;
}

fn test_notification_preferences(peer: *TestPeer, app: *App, seq: u64, preferences: notification_contract.Preferences) !void {
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = seq, .type = "config", .config = .{ .model = "model", .provider = "provider", .fast_mode = false, .permission_mode = "ask", .full_access_acknowledged = false, .notifications = preferences, .workspaces = [_][]const u8{"/tmp/project"} } } });
    try peer.pump(app);
}

test "daemon app custom notification preferences retain separate gates" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    var cues: TestCueSink = .{};
    app.notification_sink = .{ .context = &cues, .play_fn = TestCueSink.play };
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try test_notification_preferences(&peer, &app, 1, .{ .turn_end = false, .attention_required = true, .max = true });
    app.play_cue(.click, true);
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 2, .type = "interaction_opened", .interaction = .{ .interaction_id = "custom", .kind = "confirm", .title = "Confirmation", .origin = .{ .kind = "root" }, .created_at_ms = 0, .prompt = "Continue?", .confirm_label = "Continue", .danger = false } } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 3, .type = "turn_started", .turn_id = "custom", .root = "foreground" } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 4, .type = "turn_finished", .turn_id = "custom", .outcome = "completed" } });
    try peer.pump(&app);
    app.presentation_committed();
    try std.testing.expectEqual(@as(usize, 1), cues.attention);
    try std.testing.expectEqual(@as(usize, 0), cues.successes);
    try std.testing.expectEqual(@as(usize, 0), cues.other);
}

test "daemon app applies owned events received before attach snapshot response" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "draft", .origin_connection_id = 2, .draft = .{ .revision = 1, .text = "shared while attaching", .attachments = [_]Value{}, .skills = [_][]const u8{} } } });
    try peer.pump(&app);
    try std.testing.expectEqual(@as(?u64, null), app.store.seq());
    try peer.attach_snapshot(&app, 0, 0, "");
    try std.testing.expectEqual(@as(?u64, 1), app.store.seq());
    const text = try daemon_input.Runtime(App).draft_text(&app, app.alloc);
    defer app.alloc.free(text);
    try std.testing.expectEqualStrings("shared while attaching", text);
    try std.testing.expect(app.attach_events_arena == null);
}

test "daemon app materializes blob attach before replaying newer shared events" {
    const alloc = std.testing.allocator;
    var peer = TestPeer{ .alloc = alloc };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    var snapshot_value = try test_snapshot(alloc, 4, 2, "snapshot draft");
    defer snapshot_value.deinit();
    const bytes = try std.json.Stringify.valueAlloc(alloc, snapshot_value.value, .{});
    defer alloc.free(bytes);
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, bytes);
    try peer.respond("_reirin/session/attach", .{ .session_id = "s", .snapshot_seq = 4, .snapshot_blob = .{ .blob_id = "snapshot", .mime_type = "application/json", .size = bytes.len } });
    try peer.pump(&app);
    try std.testing.expect(!app.attached);
    try std.testing.expect(app.store.snapshot == null);
    try std.testing.expect(app.pending.contains(app.attach_inflight.?));
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 5, .type = "draft", .origin_connection_id = 2, .draft = .{ .revision = 3, .text = "newer shared draft", .attachments = [_]Value{}, .skills = [_][]const u8{} } } });
    try peer.pump(&app);
    try std.testing.expect(app.store.snapshot == null);
    try peer.respond("_reirin/blob/get", .{ .data_b64 = encoded, .eof = true });
    try peer.pump(&app);
    try std.testing.expect(app.attached);
    try std.testing.expectEqual(@as(?u64, 5), app.store.seq());
    const text = try daemon_input.Runtime(App).draft_text(&app, alloc);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("newer shared draft", text);
    try std.testing.expectEqual(@as(usize, 0), app.blob_fetch.deliveries.count());
}

test "daemon app failed snapshot blob reattaches without advancing cursor" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.respond("_reirin/session/attach", .{ .session_id = "s", .snapshot_seq = 4, .snapshot_blob = .{ .blob_id = "snapshot", .mime_type = "application/json", .size = 2 } });
    try peer.pump(&app);
    try peer.respond("_reirin/blob/get", .{ .data_b64 = "e30=", .eof = true });
    try peer.pump(&app);
    try std.testing.expect(!app.attached);
    try std.testing.expect(app.store.snapshot == null);
    try std.testing.expectEqual(@as(usize, 2), peer.count("_reirin/session/attach"));
    try std.testing.expectEqual(@as(usize, 0), app.blob_fetch.deliveries.count());
    try std.testing.expect(app.attach_inflight != null);
}

test "daemon app draft equality compares every registered skill token field" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    var empty = try json_value(app.alloc, .{ .text = "", .attachments = [_]Value{}, .skills = [_][]const u8{} });
    defer empty.deinit();
    try std.testing.expect(try app.draft_matches(empty.value));
    try app.input_runtime.skillBindingState().bindSkillToken(app.alloc, 0, 0, "review", "/workspace/review/SKILL.md", .workspace_reirin);
    var draft = try json_value(app.alloc, .{
        .text = "$review ",
        .attachments = [_]Value{},
        .skills = .{"review"},
        .skill_tokens = .{.{ .start = 0, .end = 7, .name = "review", .path = "/workspace/review/SKILL.md", .display_source = "workspace_reirin", .owns_trailing_separator = true }},
    });
    defer draft.deinit();
    try std.testing.expect(try app.draft_matches(draft.value));
    const token = &draft.value.object.getPtr("skill_tokens").?.array.items[0];
    const Case = struct { key: []const u8, different: Value };
    for ([_]Case{
        .{ .key = "start", .different = .{ .integer = 1 } },
        .{ .key = "end", .different = .{ .integer = 6 } },
        .{ .key = "name", .different = .{ .string = "other" } },
        .{ .key = "path", .different = .{ .string = "/global/review/SKILL.md" } },
        .{ .key = "display_source", .different = .{ .string = "global_reirin" } },
        .{ .key = "owns_trailing_separator", .different = .{ .bool = false } },
    }) |case| {
        const slot = token.object.getPtr(case.key).?;
        const original = slot.*;
        slot.* = case.different;
        try std.testing.expect(!try app.draft_matches(draft.value));
        slot.* = original;
    }
    draft.value.object.getPtr("skill_tokens").?.* = .null;
    try std.testing.expect(!try app.draft_matches(draft.value));
}

test "daemon app live draft update includes exact skill token metadata" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try app.input_runtime.skillBindingState().bindSkillToken(app.alloc, 0, 0, "review", "/workspace/review/SKILL.md", .workspace_reirin);
    try app.draft_changed();
    try peer.pump(&app);
    const params = field(try peer.last("_reirin/draft/update"), "params").?;
    const tokens = field(params, "skill_tokens").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tokens.len);
    try std.testing.expectEqual(@as(?u64, 0), unsigned(field(tokens[0], "start")));
    try std.testing.expectEqual(@as(?u64, 7), unsigned(field(tokens[0], "end")));
    try std.testing.expectEqualStrings("review", string(field(tokens[0], "name")).?);
    try std.testing.expectEqualStrings("/workspace/review/SKILL.md", string(field(tokens[0], "path")).?);
    try std.testing.expectEqualStrings("workspace_reirin", string(field(tokens[0], "display_source")).?);
    try std.testing.expect(field(tokens[0], "owns_trailing_separator").?.bool);
}

test "daemon app first attach preserves launch notices and never resets native transcript origin" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try app.notice("info", "client launch notice");
    try peer.start(&app);
    try std.testing.expect(!app.attach_changes_session);
    try peer.attach_snapshot(&app, 0, 0, "");
    try std.testing.expectEqual(@as(usize, 2), app.render.notices.items.len);
}

test "daemon app fresh reconnect snapshot accepts a reset draft revision" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 9, 5, "before restart");
    try app.attach_now("s", true);
    try peer.pump(&app);
    try peer.attach_snapshot(&app, 0, 0, "after restart");
    try std.testing.expectEqual(@as(?u64, 0), app.store.seq());
    const text = try daemon_input.Runtime(App).draft_text(&app, app.alloc);
    defer app.alloc.free(text);
    try std.testing.expectEqualStrings("after restart", text);
}

test "daemon app discards old root block details after a successful session switch" {
    const alloc = std.testing.allocator;
    var peer = TestPeer{ .alloc = alloc };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try app.request_block_detail_for_session("s", "same-block-id");
    try peer.pump(&app);
    var replacement = try test_snapshot(alloc, 0, 0, "");
    defer replacement.deinit();
    replacement.value.object.getPtr("session").?.object.getPtr("session_id").?.* = .{ .string = "other-root" };
    try app.store.apply_snapshot(replacement.value);
    try peer.respond("_reirin/session/block_detail", .{ .output = "must not replace the new root's same-ID block" });
    try peer.pump(&app);
    try std.testing.expectEqual(@as(usize, 0), app.render.details.count());
}

test "daemon app rejected session switch preserves the previous attachment and buffered updates" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try app.attach("busy-target");
    try peer.pump(&app);
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/session/detach"));
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "draft", .origin_connection_id = 2, .draft = .{ .revision = 1, .text = "old session stayed live", .attachments = [_]Value{}, .skills = [_][]const u8{} } } });
    try peer.pump(&app);
    try peer.emit(.{ .jsonrpc = "2.0", .id = field(try peer.last("_reirin/session/attach"), "id").?, .@"error" = .{ .code = -32000, .message = "busy", .data = .{ .code = "session_busy" } } });
    try peer.pump(&app);
    try std.testing.expect(app.attached);
    try std.testing.expectEqualStrings("s", app.selected_session.?);
    try std.testing.expectEqual(@as(?u64, 1), app.store.seq());
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/session/detach"));
}

test "daemon app offline edits survive a replacement daemon resetting snapshot revisions" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 9, 5, "surviving draft");
    app.attached = false;
    try app.input_runtime.edit_state.setText(app.alloc, "surviving draft edited offline");
    try app.draft_changed();
    try app.attach_now("s", true);
    try peer.pump(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    const update = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqualStrings("surviving draft edited offline", string(field(update, "text")).?);
    try std.testing.expectEqual(@as(?u64, 0), unsigned(field(update, "base_revision")));
}

test "daemon app installs a newer peer draft deferred behind its own update acknowledgement" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try app.input_runtime.edit_state.setText(app.alloc, "local edit");
    try app.draft_changed();
    try peer.pump(&app);
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "draft", .origin_connection_id = 1, .draft = .{ .revision = 1, .text = "local edit", .attachments = [_]Value{}, .skills = [_][]const u8{} } } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 2, .type = "draft", .origin_connection_id = 2, .draft = .{ .revision = 2, .text = "peer edit", .attachments = [_]Value{}, .skills = [_][]const u8{} } } });
    try peer.pump(&app);
    try peer.respond("_reirin/draft/update", .{ .revision = 1 });
    try peer.pump(&app);
    const text = try daemon_input.Runtime(App).draft_text(&app, app.alloc);
    defer app.alloc.free(text);
    try std.testing.expectEqualStrings("peer edit", text);
    try std.testing.expectEqual(@as(u64, 2), app.draft_revision);
}

test "daemon app flushes detached host skill authority unchanged without display spans" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    var draft = try json_value(app.alloc, .{
        .text = "unchanged host prompt",
        .attachments = [_]Value{},
        .skills = .{ "review", "write" },
        .skill_paths = .{.{ .name = "review", .path = "/workspace/review/SKILL.md" }},
    });
    defer draft.deinit();
    try daemon_input.Runtime(App).replace_draft(&app, draft.value);
    try std.testing.expect(try app.draft_matches(draft.value));
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
    try app.draft_changed();
    try peer.pump(&app);
    const params = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqualStrings("unchanged host prompt", string(field(params, "text")).?);
    const names = field(params, "skills").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("review", names[0].string);
    try std.testing.expectEqualStrings("write", names[1].string);
    const paths = field(params, "skill_paths").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), paths.len);
    try std.testing.expectEqualStrings("review", string(field(paths[0], "name")).?);
    try std.testing.expectEqualStrings("/workspace/review/SKILL.md", string(field(paths[0], "path")).?);
    try std.testing.expectEqual(@as(usize, 0), field(params, "skill_tokens").?.array.items.len);
}

test "daemon app preserves mixed host skill order without an unchanged draft flush" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    var draft = try json_value(app.alloc, .{
        .revision = 0,
        .text = "$token-b tail",
        .attachments = [_]Value{},
        .skills = .{ "detached-a", "token-b", "detached-c" },
        .skill_paths = .{.{ .name = "token-b", .path = "/workspace/token-b/SKILL.md" }},
        .skill_tokens = .{.{ .start = 0, .end = 8, .name = "token-b", .path = "/workspace/token-b/SKILL.md", .owns_trailing_separator = true }},
    });
    defer draft.deinit();
    var snapshot = try test_snapshot(app.alloc, 0, 0, "");
    defer snapshot.deinit();
    snapshot.value.object.getPtr("draft").?.* = draft.value;
    try peer.respond("_reirin/session/attach", .{ .snapshot = snapshot.value });
    try peer.pump(&app);
    try std.testing.expect(try app.draft_matches(draft.value));
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/draft/update"));
    const Input = daemon_input.Runtime(App);
    const names = try Input.draft_skills(&app, app.alloc);
    defer Input.free_skills(app.alloc, names);
    try std.testing.expectEqual(@as(usize, 3), names.len);
    try std.testing.expectEqualStrings("detached-a", names[0]);
    try std.testing.expectEqualStrings("token-b", names[1]);
    try std.testing.expectEqualStrings("detached-c", names[2]);
    try app.input_runtime.skillBindingState().bindSkillToken(app.alloc, 0, 0, "local-d", "/workspace/local-d/SKILL.md", null);
    const changed = try Input.draft_skills(&app, app.alloc);
    defer Input.free_skills(app.alloc, changed);
    try std.testing.expectEqual(@as(usize, 4), changed.len);
    try std.testing.expectEqualStrings("detached-a", changed[0]);
    try std.testing.expectEqualStrings("token-b", changed[1]);
    try std.testing.expectEqualStrings("detached-c", changed[2]);
    try std.testing.expectEqualStrings("local-d", changed[3]);
}

test "daemon app successful session switch closes the prior attachment only after admission" {
    const alloc = std.testing.allocator;
    var peer = TestPeer{ .alloc = alloc };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    // Session switching invalidates the viewport geometry installed by bootstrap.
    app.shell.layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 };
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try app.attach("next-root");
    try peer.pump(&app);
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/session/detach"));
    var replacement = try test_snapshot(alloc, 0, 0, "");
    defer replacement.deinit();
    replacement.value.object.getPtr("session").?.object.getPtr("session_id").?.* = .{ .string = "next-root" };
    try peer.respond("_reirin/session/attach", .{ .session_id = "next-root", .snapshot = replacement.value });
    try peer.pump(&app);
    const params = field(try peer.last("_reirin/session/detach"), "params").?;
    try std.testing.expectEqualStrings("s", string(field(params, "session_id")).?);
    try std.testing.expect(boolean(field(params, "close")).?);
    try std.testing.expectEqualStrings("next-root", app.session_id().?);
}

test "daemon app cancellation keeps immediate ordinary submissions on the next root" {
    const Input = daemon_input.Runtime(App);
    const Intents = intent_mod.Runtime(App);
    const Boundary = enum { cancel_pending, cancelling_acknowledged, live_root };
    for ([_]Boundary{ .cancel_pending, .cancelling_acknowledged, .live_root }) |boundary| {
        var peer = TestPeer{ .alloc = std.testing.allocator };
        defer peer.deinit();
        var app = try test_app(&peer);
        defer app.deinit();
        try peer.start(&app);
        try peer.attach_snapshot(&app, 0, 0, "");
        try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "turn_started", .turn_id = "old", .root = "foreground" } });
        try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 2, .type = "status", .status = .{ .phase = "thinking", .label = "Thinking" } } });
        try peer.pump(&app);
        try std.testing.expect(app.running());
        if (boundary != .live_root) {
            try Input.loop_handle_byte(&app, 3);
            try peer.pump(&app);
            try std.testing.expect(app.input.cancel_inflight != null);
            try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/turn/cancel"));
            if (boundary == .cancelling_acknowledged) {
                try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 3, .type = "status", .status = .{ .phase = "cancelling", .label = "Cancelling" } } });
                try peer.respond("_reirin/turn/cancel", .{ .restored_draft = @as(?Value, null), .restored = [_]Value{} });
                try peer.pump(&app);
                try std.testing.expect(app.input.cancel_inflight == null);
            }
        }
        // One terminal read can deliver all four bytes before either the
        // cancellation response or its authoritative status reaches this client.
        try Input.loop_handle_byte(&app, 'o');
        try Input.loop_handle_byte(&app, 'k');
        try Input.loop_handle_byte(&app, '\r');
        try Intents.poll(&app);
        try peer.pump(&app);
        const update = field(try peer.last("_reirin/draft/update"), "params").?;
        try std.testing.expectEqualStrings("ok", string(field(update, "text")).?);
        try peer.respond("_reirin/draft/update", .{ .revision = 1 });
        try peer.pump(&app);
        try Intents.poll(&app);
        try peer.pump(&app);
        const submitted = field(try peer.last("_reirin/turn/submit"), "params").?;
        try std.testing.expectEqualStrings(if (boundary == .live_root) "steer" else "prompt", string(field(submitted, "mode")).?);
        try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/turn/submit"));
        // Mode selection must not counterfeit terminal completion or hide the
        // still-unwinding root's presentation.
        try std.testing.expect(app.running());
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    }
}

test "daemon app background snapshot subscription captures its parent root independently" {
    const alloc = std.testing.allocator;
    var peer = TestPeer{ .alloc = alloc };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try app.request_background_snapshot("background-root");
    try peer.pump(&app);
    const request = try peer.last("_reirin/session/background_snapshot");
    const id = unsigned(field(request, "id")).?;
    const params = field(request, "params").?;
    try std.testing.expectEqualStrings("s", string(field(params, "session_id")).?);
    try std.testing.expectEqualStrings("background-root", string(field(params, "turn_id")).?);
    try std.testing.expect(boolean(field(params, "subscribe")).?);
    var replacement = try test_snapshot(alloc, 0, 0, "");
    defer replacement.deinit();
    replacement.value.object.getPtr("session").?.object.getPtr("session_id").?.* = .{ .string = "other-root" };
    try app.store.apply_snapshot(replacement.value);
    try std.testing.expectEqualStrings("s", app.pending.get(id).?.parent_session_id.?);
    try std.testing.expectEqualStrings("background-root", app.pending.get(id).?.background_turn_id.?);
    try peer.respond("_reirin/session/background_snapshot", .{ .turn_id = "background-root", .seq = 0, .blocks = [_]Value{} });
    try peer.pump(&app);
    try std.testing.expect(!app.pending.contains(id));
    try std.testing.expectEqualStrings("other-root", app.session_id().?);
}

test "daemon app text command outcomes keep the submitted slash domain" {
    const alloc = std.testing.allocator;
    var peer = TestPeer{ .alloc = alloc };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    const cases = [_]struct { line: []const u8, text: []const u8, topic: []const u8 }{
        .{ .line = "/sound on", .text = "on", .topic = "sound" },
        .{ .line = "/img shot.png", .text = "attached image: shot.png", .topic = "images" },
        .{ .line = "/permissions nope", .text = "usage: /permissions [ask|auto|full-access|reset]", .topic = "" },
        .{ .line = "/continue", .text = "Unknown command. Try /help.", .topic = "command" },
    };
    for (cases) |case| {
        const before = app.render.notices.items.len;
        try app.execute_command(case.line);
        try intent_mod.Runtime(App).poll(&app);
        try peer.pump(&app);
        try std.testing.expectEqualStrings(case.line, string(field(field(try peer.last("_reirin/command/execute"), "params").?, "line")).?);
        try peer.respond("_reirin/command/execute", .{ .kind = "text", .text = case.text });
        try peer.pump(&app);
        try std.testing.expectEqual(before + 1, app.render.notices.items.len);
        const notice = app.render.notices.items[before];
        try std.testing.expectEqualStrings(case.topic, notice.topic);
        try std.testing.expectEqualStrings(case.text, notice.body);
    }
}

test "daemon app command outcomes keep main's notice severity and the saved-rules notice" {
    const alloc = std.testing.allocator;
    var peer = TestPeer{ .alloc = alloc };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    const cases = [_]struct { line: []const u8, level: ?[]const u8, tone: types.NoticeTone }{
        .{ .line = "/continue", .level = "error", .tone = .@"error" },
        .{ .line = "/permissions full-access", .level = "warning", .tone = .warning },
        .{ .line = "/permissions auto", .level = null, .tone = .neutral },
    };
    for (cases) |case| {
        const before = app.render.notices.items.len;
        try app.execute_command(case.line);
        try intent_mod.Runtime(App).poll(&app);
        try peer.pump(&app);
        if (case.level) |level| {
            try peer.respond("_reirin/command/execute", .{ .kind = "text", .text = "body", .level = level });
        } else try peer.respond("_reirin/command/execute", .{ .kind = "text", .text = "body" });
        try peer.pump(&app);
        try std.testing.expectEqual(before + 1, app.render.notices.items.len);
        try std.testing.expectEqual(case.tone, app.render.notices.items[before].tone);
    }
    const before = app.render.notices.items.len;
    try app.execute_command("/permissions");
    try intent_mod.Runtime(App).poll(&app);
    try peer.pump(&app);
    try peer.respond("_reirin/command/execute", .{ .kind = "snapshot", .snapshot_type = "permissions", .snapshot = .{ .kind = "permissions" }, .text = "\nMode  ask", .follow_up_text = "\nSaved-session rules  none" });
    try peer.pump(&app);
    try std.testing.expectEqual(before + 2, app.render.notices.items.len);
    try std.testing.expectEqualStrings("permissions", app.render.notices.items[before + 1].topic);
    try std.testing.expectEqualStrings("\nSaved-session rules  none", app.render.notices.items[before + 1].body);
}

test "daemon app borrowed composer publishes its real draft and serializes picker navigation behind acknowledgement" {
    const Action = enum { attach, create };
    inline for (.{ Action.attach, Action.create }) |action| {
        var peer = TestPeer{ .alloc = std.testing.allocator };
        defer peer.deinit();
        var app = try test_app(&peer);
        defer app.deinit();
        try peer.start(&app);
        try peer.attach_snapshot(&app, 0, 0, "");
        app.surfaces.composer = @import("../input/composer_stash.zig").State.capture(app.input_runtime.composerStashView());
        try app.input_runtime.edit_state.setText(app.alloc, "catalog search query");
        try app.draft_changed();
        try peer.pump(&app);
        const update = field(try peer.last("_reirin/draft/update"), "params").?;
        try std.testing.expectEqualStrings("", string(field(update, "text")).?);
        try std.testing.expect(app.draft_inflight != null);
        switch (action) {
            .attach => try app.attach("next-root"),
            .create => try app.new_session(),
        }
        try peer.pump(&app);
        try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/session/attach"));
        try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/session/create"));
        try peer.respond("_reirin/draft/update", .{ .revision = 1 });
        try peer.pump(&app);
        try std.testing.expectEqualStrings("catalog search query", app.input_runtime.edit_state.input.items);
        switch (action) {
            .attach => try std.testing.expectEqual(@as(usize, 2), peer.count("_reirin/session/attach")),
            .create => try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/session/create")),
        }
    }
}

test "daemon app borrowed composer never bypasses an unacknowledged submission for navigation" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    app.surfaces.composer = @import("../input/composer_stash.zig").State.capture(app.input_runtime.composerStashView());
    app.submit_inflight = 999;
    try std.testing.expectError(error.SessionNavigationBusy, app.attach("next-root"));
    try std.testing.expectError(error.SessionNavigationBusy, app.new_session());
    try std.testing.expectEqual(@as(usize, 1), peer.count("_reirin/session/attach"));
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/session/create"));
}

test "daemon app single escape pauses a turn waiting for connectivity" {
    const Input = daemon_input.Runtime(App);
    const Footer = @import("../../ui/daemon_footer.zig").Runtime(App);
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 1, .type = "turn_started", .turn_id = "t1", .root = "foreground" } });
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = "s", .seq = 2, .type = "status", .status = .{ .phase = "thinking", .label = "Thinking", .route_recovery = .{ .kind = "auto_retry", .cause = "connectivity_lost", .action = "waiting_for_connectivity", .failed_attempt = 1 } } } });
    try peer.pump(&app);
    const ctx = try Footer.context(&app);
    try std.testing.expect(std.mem.endsWith(u8, ctx.activity.turn_thinking.label, "esc to pause"));
    try Input.loop_handle_byte(&app, 0x1b);
    try Input.tick(&app, app.terminal_input_runtime.terminal_action_decoder.flushDeadlineMs(daemon_input.input_escape_timeout_ms).? + 1);
    try peer.pump(&app);
    try std.testing.expectEqualStrings("s", string(field(field(try peer.last("_reirin/turn/pause_recovery"), "params").?, "session_id")).?);
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/turn/cancel"));
    try std.testing.expect(!app.input_runtime.gestures.escapeInterruptArmed());
}

test "daemon app follows another client's profile language and animations live" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try std.testing.expectEqual(i18n.Locale.en, app.locale);
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = .{ .seq = 1, .type = "profile_changed", .language = "ja", .locale = "ja", .animations = "off", .theme_hint = "auto" } });
    try peer.pump(&app);
    try std.testing.expectEqual(i18n.Locale.ja, app.locale);
    try std.testing.expectEqual(i18n.Locale.ja, app.shell.locale);
    try std.testing.expectEqual(motion_level.MotionLevel.off, app.shell.render_requests.motion_level);
    // The daemon resolves `auto` from this client's captured locale environment.
    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = .{ .seq = 2, .type = "profile_changed", .language = "auto", .locale = "en", .animations = "full", .theme_hint = "auto" } });
    try peer.pump(&app);
    try std.testing.expectEqual(i18n.Locale.en, app.locale);
    try std.testing.expectEqual(motion_level.MotionLevel.full, app.shell.render_requests.motion_level);
}

test "daemon app open Settings refreshes profile selections without losing its filter or focus" {
    const Catalogs = @import("../../ui/daemon_catalogs.zig").Runtime(App);
    const Input = daemon_input.Runtime(App);
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try std.testing.expect(try Catalogs.open(&app, "settings"));
    try peer.pump(&app);
    const settings = &app.surfaces.catalogs.settings;
    try peer.respond("_reirin/settings/get", .{ .scope = "project", .rows = [_]Value{} });
    try peer.emit(.{ .jsonrpc = "2.0", .id = settings.profile_request.?, .result = .{
        .scope = "profile",
        .rows = .{ .{ .id = "language", .value = "auto" }, .{ .id = "animations", .value = "full" } },
    } });
    try peer.pump(&app);
    for ("language") |byte| try Input.loop_handle_byte(&app, byte);
    const edit = &app.input_runtime.edit_state;
    try std.testing.expectEqualStrings("auto", settings.menu.selectedItem(&settings.snapshot, edit.input.items).?.display_value);
    const initial_gets = peer.count("_reirin/settings/get");

    const changes = [_]struct { language: []const u8, locale: []const u8, animations: []const u8, label: []const u8, selection: []const u8 }{
        .{ .language = "zh", .locale = "zh", .animations = "full", .label = "语言", .selection = "中文" },
        .{ .language = "zh", .locale = "zh", .animations = "off", .label = "语言", .selection = "中文" },
        .{ .language = "auto", .locale = "en", .animations = "off", .label = "Language", .selection = "auto" },
    };
    for (changes, 1..) |change, seq| {
        try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = .{
            .seq = seq,
            .type = "profile_changed",
            .language = change.language,
            .locale = change.locale,
            .animations = change.animations,
        } });
        try peer.pump(&app);
        if (peer.count("_reirin/settings/get") > initial_gets + seq - 1) {
            const request = field(try peer.last("_reirin/settings/get"), "params").?;
            try std.testing.expectEqualStrings("profile", string(field(request, "scope")).?);
            try peer.respond("_reirin/settings/get", .{ .scope = "profile", .rows = .{
                .{ .id = "language", .value = change.language }, .{ .id = "animations", .value = change.animations },
            } });
            try peer.pump(&app);
        }
        try std.testing.expectEqualStrings("language", edit.input.items);
        const selected = settings.menu.selectedItem(&settings.snapshot, edit.input.items).?;
        try std.testing.expectEqualStrings(change.label, selected.label);
        try std.testing.expectEqualStrings(change.selection, selected.display_value);
        try std.testing.expectEqualStrings(change.animations, settings.snapshot.value(.animations));
    }
}

test "daemon app prompt typed right after /new follows the new session instead of ending the client" {
    const Input = daemon_input.Runtime(App);
    const Intents = intent_mod.Runtime(App);
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try app.execute_command("/new");
    try Intents.poll(&app);
    try peer.pump(&app);
    try std.testing.expectEqualStrings("/new", string(field(field(try peer.last("_reirin/command/execute"), "params").?, "line")).?);
    // The prompt is queued behind the command before its result arrives.
    for ("msg 2") |byte| try Input.loop_handle_byte(&app, byte);
    try Input.loop_handle_byte(&app, '\r');
    try peer.respond("_reirin/command/execute", .{ .kind = "snapshot", .snapshot_type = "session", .snapshot = .{ .session_id = "s2" } });
    try peer.pump(&app);
    const attach = field(try peer.last("_reirin/session/attach"), "params").?;
    try std.testing.expectEqualStrings("s2", string(field(attach, "session_id")).?);
    var next = try test_snapshot(app.alloc, 0, 0, "");
    defer next.deinit();
    next.value.object.getPtr("session").?.object.getPtr("session_id").?.* = .{ .string = "s2" };
    try peer.respond("_reirin/session/attach", .{ .snapshot = next.value });
    try peer.pump(&app);
    try Intents.poll(&app);
    try peer.pump(&app);
    const update = field(try peer.last("_reirin/draft/update"), "params").?;
    try std.testing.expectEqualStrings("s2", string(field(update, "session_id")).?);
    try std.testing.expectEqualStrings("msg 2", string(field(update, "text")).?);
}

test "daemon app client log follows the attached saved session and unbinds on switch" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    try home.dir.createDirPath(std.testing.io, ".reirin/sessions/s");
    try home.dir.createDirPath(std.testing.io, ".reirin/sessions/s2");
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, home.dir, ".");
    defer std.testing.allocator.free(root);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", root);
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    var previous_buffer: [telemetry.max_path_bytes]u8 = undefined;
    const previous = telemetry.logPathOverride(&previous_buffer);
    defer telemetry.setLogPath(previous);
    var buffer: [telemetry.max_path_bytes]u8 = undefined;

    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    const first = try std.fmt.allocPrint(std.testing.allocator, "{s}/.reirin/sessions/s/logs/telemetry.jsonl", .{root});
    defer std.testing.allocator.free(first);
    try std.testing.expectEqualStrings(first, telemetry.logPathOverride(&buffer));

    // Switching away unbinds before the next session is attached.
    try app.attach("s2");
    try peer.pump(&app);
    try std.testing.expectEqualStrings("", telemetry.logPathOverride(&buffer));
    var next = try test_snapshot(app.alloc, 0, 0, "");
    defer next.deinit();
    next.value.object.getPtr("session").?.object.getPtr("session_id").?.* = .{ .string = "s2" };
    try peer.respond("_reirin/session/attach", .{ .snapshot = next.value });
    try peer.pump(&app);
    const second = try std.fmt.allocPrint(std.testing.allocator, "{s}/.reirin/sessions/s2/logs/telemetry.jsonl", .{root});
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(second, telemetry.logPathOverride(&buffer));

    // An explicit destination is never replaced.
    const debug = telemetry.overrideDebugForTest(.{ .telemetry_log = "/explicit.jsonl" });
    defer debug.restore();
    telemetry.setLogPath("");
    try app.attach("s");
    try peer.pump(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    try std.testing.expectEqualStrings("", telemetry.logPathOverride(&buffer));
}

test "daemon app client started navigation reports a busy refusal without ending the client" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 0, 0, "");
    app.submit_inflight = 999;
    const notices = app.render.notices.items.len;
    try app.new_session_or_notice();
    try std.testing.expectEqual(notices + 1, app.render.notices.items.len);
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/session/create"));
}

test "daemon app never reached the daemon keeps the typed prompt and says why" {
    const Input = daemon_input.Runtime(App);
    const Footer = @import("../../ui/daemon_footer.zig").Runtime(App);
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    var failed: connection_mod.Event = .{ .state = .{ .state = .disconnected, .err = error.DaemonDirectoryUnsafe } };
    try app.handle_event(&failed);
    var retrying: connection_mod.Event = .{ .state = .{ .state = .reconnecting } };
    try app.handle_event(&retrying);
    for ("hi there") |byte| try Input.loop_handle_byte(&app, byte);
    try Input.loop_handle_byte(&app, '\r');
    try std.testing.expectEqualStrings("hi there", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input.outbox.items.len);
    try std.testing.expect(app.daemon_unreachable());
    try std.testing.expectEqual(@as(?anyerror, error.DaemonDirectoryUnsafe), app.connection_error);
    const ctx = try Footer.context(&app);
    const warning_style = @import("../../ui/render.zig").warning_style;
    const has_warning = for (ctx.progress_panel_rows) |row| {
        if (std.mem.startsWith(u8, row, warning_style)) break true;
    } else false;
    try std.testing.expect(has_warning);
}

test "daemon app exits with main's settings error when the daemon rejects the profile" {
    var peer = TestPeer{ .alloc = std.testing.allocator, .settings_error = "UnknownField" };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try app.connection.start();
    app.connection_started = true;
    var outcome: anyerror!void = {};
    pumping: for (0..8) |_| {
        app.connection.poll();
        while (app.connection.next_event()) |event_value| {
            var event = event_value;
            defer event.deinit(app.alloc);
            outcome = app.handle_event(&event);
            if (outcome) |_| {} else |_| break :pumping;
        }
    }
    // A rejected profile is final: no reconnect, and the stderr line is
    // exactly what main prints for the same settings error.
    try std.testing.expectError(error.DaemonAttachFailed, outcome);
    try std.testing.expect(app.connection_state == .failed);
    try std.testing.expectEqual(@as(usize, 1), peer.connects);
    const line = try failure_text.render(app.alloc, app.locale, error.DaemonProfileSettingsInvalid, app.startup_settings_error);
    defer app.alloc.free(line);
    try std.testing.expectEqualStrings("reirin: UnknownField\n", line);
}

test "daemon app stopped state renders stopped banner and reconnects on Enter" {
    const Input = daemon_input.Runtime(App);
    const daemon_footer = @import("../../ui/daemon_footer.zig");
    const Footer = daemon_footer.Runtime(App);
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 1, 0, "");
    _ = try Footer.context(&app);
    try std.testing.expect(app.render.footer.attached_once);

    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = .{ .seq = 1, .type = "daemon_stopping", .reason = "stop" } });
    const receiver = peer.receiver.?;
    receiver.close_fn(receiver.context);
    for (0..4) |_| {
        app.connection.poll();
        while (app.connection.next_event()) |event_value| {
            var event = event_value;
            defer event.deinit(app.alloc);
            try app.handle_event(&event);
        }
    }
    try std.testing.expectEqual(connection_mod.State.stopped, app.connection_state);
    try std.testing.expect(!app.attached);
    try std.testing.expect(!app.should_exit);
    try std.testing.expectEqual(@as(usize, 1), peer.connects);

    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        app.locale = locale;
        const ctx = try Footer.context(&app);
        const expected = daemon_footer.stopped_banner_text(locale);
        const unexpected = daemon_footer.reconnect_banner_text(locale);
        var saw_stopped = false;
        for (ctx.progress_panel_rows) |row| {
            if (std.mem.find(u8, row, expected) != null) saw_stopped = true;
            try std.testing.expect(std.mem.find(u8, row, unexpected) == null);
        }
        try std.testing.expect(saw_stopped);
    }

    for ("keep draft") |byte| try Input.loop_handle_byte(&app, byte);
    try Input.loop_handle_byte(&app, '\r');
    try std.testing.expectEqualStrings("keep draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input.outbox.items.len);
    for (0..4) |_| {
        app.connection.poll();
        while (app.connection.next_event()) |event_value| {
            var event = event_value;
            defer event.deinit(app.alloc);
            try app.handle_event(&event);
        }
    }
    try std.testing.expectEqual(connection_mod.State.connected, app.connection_state);
    try std.testing.expectEqual(@as(usize, 2), peer.connects);

    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = .{ .seq = 2, .type = "daemon_stopping", .reason = "signal" } });
    const second_receiver = peer.receiver.?;
    second_receiver.close_fn(second_receiver.context);
    for (0..4) |_| {
        app.connection.poll();
        while (app.connection.next_event()) |event_value| {
            var event = event_value;
            defer event.deinit(app.alloc);
            try app.handle_event(&event);
        }
    }
    try std.testing.expectEqual(connection_mod.State.stopped, app.connection_state);
    try app.shutdown_client();
    try std.testing.expectEqual(@as(usize, 0), peer.count("_reirin/session/detach"));
}

test "daemon app session switch shows loading banner instead of reconnecting banner" {
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    const daemon_footer = @import("../../ui/daemon_footer.zig");
    const Footer = daemon_footer.Runtime(App);
    try peer.start(&app);
    try peer.attach_snapshot(&app, 1, 0, "");
    _ = try Footer.context(&app);
    try std.testing.expect(app.render.footer.attached_once);

    // Switching to another session while connected must not claim reconnect.
    try app.attach_now("other-session", false);
    try std.testing.expectEqual(connection_mod.State.connected, app.connection_state);
    try std.testing.expect(!app.attached);
    try std.testing.expect(app.attach_changes_session);
    try std.testing.expect(app.attach_inflight != null);

    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        app.locale = locale;
        const ctx = try Footer.context(&app);
        const expected = daemon_footer.loading_session_banner_text(locale);
        const unexpected = daemon_footer.reconnect_banner_text(locale);
        var saw_loading = false;
        for (ctx.progress_panel_rows) |row| {
            if (std.mem.find(u8, row, expected) != null) saw_loading = true;
            try std.testing.expect(std.mem.find(u8, row, unexpected) == null);
        }
        try std.testing.expect(saw_loading);
    }

    // A real disconnect during switch transitions to the reconnect banner.
    const disconnected: connection_mod.Event = .{ .state = .{ .state = .reconnecting, .err = error.DaemonDisconnected } };
    try app.handle_event(&disconnected);
    app.locale = .zh;
    const ctx = try Footer.context(&app);
    var saw_reconnect = false;
    for (ctx.progress_panel_rows) |row| {
        if (std.mem.find(u8, row, daemon_footer.reconnect_banner_text(.zh)) != null) saw_reconnect = true;
        try std.testing.expect(std.mem.find(u8, row, daemon_footer.loading_session_banner_text(.zh)) == null);
    }
    try std.testing.expect(saw_reconnect);
}

test "daemon app stopped state reconnects on Enter with slash command and lets quit exit" {
    const Input = daemon_input.Runtime(App);
    var peer = TestPeer{ .alloc = std.testing.allocator };
    defer peer.deinit();
    var app = try test_app(&peer);
    defer app.deinit();
    try peer.start(&app);
    try peer.attach_snapshot(&app, 1, 0, "");

    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = .{ .seq = 1, .type = "daemon_stopping", .reason = "stop" } });
    const receiver = peer.receiver.?;
    receiver.close_fn(receiver.context);
    for (0..4) |_| {
        app.connection.poll();
        while (app.connection.next_event()) |event_value| {
            var event = event_value;
            defer event.deinit(app.alloc);
            try app.handle_event(&event);
        }
    }
    try std.testing.expectEqual(connection_mod.State.stopped, app.connection_state);
    try std.testing.expectEqual(@as(usize, 1), peer.connects);

    for ("/status") |byte| try Input.loop_handle_byte(&app, byte);
    try Input.loop_handle_byte(&app, '\r');
    try std.testing.expectEqualStrings("/status", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input.outbox.items.len);
    try std.testing.expect(!app.should_exit);
    for (0..4) |_| {
        app.connection.poll();
        while (app.connection.next_event()) |event_value| {
            var event = event_value;
            defer event.deinit(app.alloc);
            try app.handle_event(&event);
        }
    }
    try std.testing.expectEqual(connection_mod.State.connected, app.connection_state);
    try std.testing.expectEqual(@as(usize, 2), peer.connects);

    try peer.emit(.{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = .{ .seq = 2, .type = "daemon_stopping", .reason = "stop" } });
    const second_receiver = peer.receiver.?;
    second_receiver.close_fn(second_receiver.context);
    for (0..4) |_| {
        app.connection.poll();
        while (app.connection.next_event()) |event_value| {
            var event = event_value;
            defer event.deinit(app.alloc);
            try app.handle_event(&event);
        }
    }
    try std.testing.expectEqual(connection_mod.State.stopped, app.connection_state);

    try app.input_runtime.edit_state.setText(app.alloc, "/quit");
    try Input.loop_handle_byte(&app, '\r');
    try std.testing.expectEqual(true, app.should_exit);
    try std.testing.expectEqual(@as(usize, 2), peer.connects);
}
