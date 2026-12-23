const app_state = @import("app_state.zig");
const std = @import("std");
const i18n = @import("../i18n/i18n.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");

/// Production apps carry the resolved locale; narrow runtime test doubles default to English.
pub fn locale(app: anytype) i18n.Locale {
    const App = @typeInfo(@TypeOf(app)).pointer.child;
    return if (@hasField(app_state.Type(App), "locale")) app_state.state(&app).locale else .en;
}

/// Worker callbacks read the synchronized presentation locale, not main-thread state.
pub fn worker_locale(app: anytype) i18n.Locale {
    const App = @typeInfo(@TypeOf(app)).pointer.child;
    if (comptime @hasField(app_state.Type(App), "worker")) {
        if (comptime @hasDecl(worker_runtime.WorkerType(@TypeOf(app_state.state(&app).worker)), "presentationLocale")) return app_state.state(&app).worker.presentationLocale();
    }
    return locale(app);
}

/// Returns an owned localized message; the caller frees it with alloc.
pub fn alloc_format(alloc: std.mem.Allocator, selected: i18n.Locale, comptime messages: type, comptime msg: messages.Msg, args: anytype) std.mem.Allocator.Error![]u8 {
    return switch (selected) {
        inline else => |locale_value| std.fmt.allocPrint(alloc, comptime messages.text(locale_value, msg), args),
    };
}
