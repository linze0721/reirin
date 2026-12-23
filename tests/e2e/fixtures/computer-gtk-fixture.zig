//! Real GTK3/AT-SPI target for the remote computer-use integration test.
//!
//! Usage: reirin-computer-gtk-fixture LOG
//! The first stdout line is {"window":XID,"pid":PID}. LOG receives flushed
//! JSONL records for button presses, entry changes, and checkbox toggles.
//! GTK is a fixture-only runtime dependency: no headers, @cImport, or GTK
//! linkage are needed. Only this executable links libc for dlopen/dlsym.
const std = @import("std");
const builtin = @import("builtin");

const Widget = opaque {};
const Accessible = opaque {};
const GdkWindow = opaque {};
const GdkDisplay = opaque {};
const Callback = *const fn () callconv(.c) void;
const DestroyNotify = *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void;

extern "c" fn dlopen(path: [*:0]const u8, flags: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: *anyopaque, name: [*:0]const u8) ?*anyopaque;
extern "c" fn dlclose(handle: *anyopaque) c_int;

// Hand-written declarations keep the fixture build independent of GTK's
// development packages. dlsym also searches GTK's GDK/ATK/GObject dependencies.
const Gtk = struct {
    gtk_init_check: *const fn (?*c_int, ?*?[*:null]?[*:0]u8) callconv(.c) c_int,
    g_set_prgname: *const fn ([*:0]const u8) callconv(.c) void,
    g_set_application_name: *const fn ([*:0]const u8) callconv(.c) void,
    gtk_window_new: *const fn (c_int) callconv(.c) ?*Widget,
    gtk_window_set_title: *const fn (*Widget, [*:0]const u8) callconv(.c) void,
    gtk_window_set_default_size: *const fn (*Widget, c_int, c_int) callconv(.c) void,
    gtk_window_move: *const fn (*Widget, c_int, c_int) callconv(.c) void,
    gtk_window_set_resizable: *const fn (*Widget, c_int) callconv(.c) void,
    gtk_container_set_border_width: *const fn (*Widget, c_uint) callconv(.c) void,
    gtk_container_add: *const fn (*Widget, *Widget) callconv(.c) void,
    gtk_box_new: *const fn (c_int, c_int) callconv(.c) ?*Widget,
    gtk_box_pack_start: *const fn (*Widget, *Widget, c_int, c_int, c_uint) callconv(.c) void,
    gtk_button_new_with_label: *const fn ([*:0]const u8) callconv(.c) ?*Widget,
    gtk_entry_new: *const fn () callconv(.c) ?*Widget,
    gtk_entry_set_text: *const fn (*Widget, [*:0]const u8) callconv(.c) void,
    gtk_entry_get_text: *const fn (*Widget) callconv(.c) [*:0]const u8,
    gtk_check_button_new_with_label: *const fn ([*:0]const u8) callconv(.c) ?*Widget,
    gtk_toggle_button_get_active: *const fn (*Widget) callconv(.c) c_int,
    gtk_widget_get_accessible: *const fn (*Widget) callconv(.c) ?*Accessible,
    atk_object_set_name: *const fn (*Accessible, [*:0]const u8) callconv(.c) void,
    g_signal_connect_data: *const fn (*Widget, [*:0]const u8, Callback, ?*anyopaque, ?DestroyNotify, c_uint) callconv(.c) c_ulong,
    gtk_widget_show_all: *const fn (*Widget) callconv(.c) void,
    gtk_widget_get_window: *const fn (*Widget) callconv(.c) ?*GdkWindow,
    gtk_widget_destroy: *const fn (*Widget) callconv(.c) void,
    gdk_x11_window_get_xid: *const fn (*GdkWindow) callconv(.c) c_ulong,
    gdk_display_get_default: *const fn () callconv(.c) ?*GdkDisplay,
    gdk_display_sync: *const fn (*GdkDisplay) callconv(.c) void,
    gtk_main: *const fn () callconv(.c) void,
    gtk_main_quit: *const fn () callconv(.c) void,

    fn load(handle: *anyopaque) !Gtk {
        var result: Gtk = undefined;
        inline for (std.meta.fields(Gtk)) |field| {
            const address = dlsym(handle, field.name ++ "\x00") orelse return error.MissingGtkSymbol;
            @field(result, field.name) = @ptrCast(address);
        }
        return result;
    }
};

const EventLog = struct {
    gtk: *const Gtk,
    writer: *std.Io.Writer,
    failure: ?anyerror = null,

    fn emit(self: *EventLog, event: anytype) void {
        self.write(event) catch |err| {
            self.failure = err;
            self.gtk.gtk_main_quit();
        };
    }

    fn write(self: *EventLog, event: anytype) !void {
        try std.json.Stringify.value(event, .{}, self.writer);
        try self.writer.writeByte('\n');
        try self.writer.flush();
    }

    fn from(data: ?*anyopaque) *EventLog {
        return @ptrCast(@alignCast(data.?));
    }
};

pub fn main(init: std.process.Init) !void {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len != 2) {
        try std.Io.File.stderr().writeStreamingAll(init.io, "Usage: reirin-computer-gtk-fixture LOG\n");
        return error.InvalidArguments;
    }
    const handle = dlopen("/usr/lib/libgtk-3.so.0", 2) orelse return error.GtkUnavailable; // RTLD_NOW | RTLD_LOCAL.
    defer _ = dlclose(handle);
    const gtk = try Gtk.load(handle);
    gtk.g_set_prgname("reirin-gtk-fixture");
    gtk.g_set_application_name("Reirin accessibility fixture");
    if (gtk.gtk_init_check(null, null) == 0) return error.DisplayUnavailable;

    const file = try std.Io.Dir.cwd().createFile(init.io, argv[1], .{ .truncate = false });
    defer file.close(init.io);
    var log_buffer: [1024]u8 = undefined;
    var log_writer = file.writer(init.io, &log_buffer);
    log_writer.pos = try file.length(init.io);
    var log: EventLog = .{ .gtk = &gtk, .writer = &log_writer.interface };

    const window = gtk.gtk_window_new(0) orelse return error.WidgetUnavailable; // GTK_WINDOW_TOPLEVEL.
    defer gtk.gtk_widget_destroy(window);
    gtk.gtk_window_set_title(window, "Reirin accessibility E2E");
    gtk.gtk_window_set_default_size(window, 420, 240);
    gtk.gtk_window_move(window, 100, 80);
    gtk.gtk_window_set_resizable(window, 0);
    gtk.gtk_container_set_border_width(window, 20);
    const box = gtk.gtk_box_new(1, 12) orelse return error.WidgetUnavailable; // GTK_ORIENTATION_VERTICAL.
    gtk.gtk_container_add(window, box);
    const button = gtk.gtk_button_new_with_label("Activate fixture") orelse return error.WidgetUnavailable;
    const entry = gtk.gtk_entry_new() orelse return error.WidgetUnavailable;
    const checkbox = gtk.gtk_check_button_new_with_label("Enable fixture") orelse return error.WidgetUnavailable;
    gtk.gtk_entry_set_text(entry, "initial value");
    for ([_]*Widget{ button, entry, checkbox }) |widget| gtk.gtk_box_pack_start(box, widget, 0, 0, 0);
    const accessible_entry = gtk.gtk_widget_get_accessible(entry) orelse return error.AccessibilityUnavailable;
    gtk.atk_object_set_name(accessible_entry, "Fixture text");

    _ = gtk.g_signal_connect_data(button, "clicked", @ptrCast(&onPress), &log, null, 0);
    _ = gtk.g_signal_connect_data(entry, "changed", @ptrCast(&onChange), &log, null, 0);
    _ = gtk.g_signal_connect_data(checkbox, "toggled", @ptrCast(&onToggle), &log, null, 0);
    gtk.gtk_widget_show_all(window);
    const native_window = gtk.gtk_widget_get_window(window) orelse return error.WindowUnavailable;
    const display = gtk.gdk_display_get_default() orelse return error.DisplayUnavailable;
    // A real X server barrier ensures the XID is mapped before publishing it.
    // The harness separately waits for this PID to register on its private
    // AT-SPI bus, rather than guessing how long the bridge needs to start.
    gtk.gdk_display_sync(display);
    const xid = gtk.gdk_x11_window_get_xid(native_window);
    if (xid == 0) return error.WindowUnavailable;
    var stdout_buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    try std.json.Stringify.value(.{ .window = xid, .pid = std.os.linux.getpid() }, .{}, &stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();

    gtk.gtk_main();
    if (log.failure) |err| return err;
}

fn onPress(_: *Widget, data: ?*anyopaque) callconv(.c) void {
    EventLog.from(data).emit(.{ .event = "press", .name = "Activate fixture" });
}

fn onChange(entry: *Widget, data: ?*anyopaque) callconv(.c) void {
    const log = EventLog.from(data);
    log.emit(.{ .event = "change", .value = std.mem.span(log.gtk.gtk_entry_get_text(entry)) });
}

fn onToggle(checkbox: *Widget, data: ?*anyopaque) callconv(.c) void {
    const log = EventLog.from(data);
    log.emit(.{ .event = "toggle", .active = log.gtk.gtk_toggle_button_get_active(checkbox) != 0 });
}
