//! Projects an interactive adapter onto the session product contract.
//! Root execution facades already implement that contract directly; terminal
//! Apps borrow it from their stable in-process SessionHost instead.
const io_mod = @import("../shared/io.zig");

pub fn Type(comptime App: type) type {
    if (@hasField(App, "session_host")) {
        const Host = @typeInfo(@FieldType(App, "session_host")).pointer.child;
        return @FieldType(Host, "state");
    }
    return App;
}

fn Pointer(comptime Ptr: type) type {
    const pointer = @typeInfo(Ptr).pointer;
    if (@typeInfo(pointer.child) == .pointer) return Pointer(pointer.child);
    return if (pointer.is_const) *const Type(pointer.child) else *Type(pointer.child);
}

pub fn state(app: anytype) Pointer(@TypeOf(app)) {
    const App = @typeInfo(@TypeOf(app)).pointer.child;
    if (comptime @typeInfo(App) == .pointer) return state(app.*);
    if (comptime @hasField(App, "session_host")) return &app.session_host.state;
    return app;
}

pub fn bindEnvironment(app: anytype) ?io_mod.EnvironmentScope {
    const App = @typeInfo(@TypeOf(app)).pointer.child;
    if (comptime @hasField(App, "session_host")) return app.session_host.environment.bind();
    if (comptime @hasField(App, "environment")) {
        if (app.environment) |environment| return io_mod.bindEnvironment(environment);
    }
    return null;
}
