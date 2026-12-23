const std = @import("std");

pub const Handle = ?*anyopaque;
pub const winapi: std.builtin.CallingConvention = .winapi;
pub const Hresult = i32;
pub const Bool = i32;
pub const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
pub const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

pub const clsid_automation: Guid = .{ .a = 0xff48dba4, .b = 0x60ef, .c = 0x4201, .d = .{ 0xaa, 0x87, 0x54, 0x10, 0x3e, 0xef, 0x59, 0x4e } };
pub const clsid_automation8: Guid = .{ .a = 0xe22ad333, .b = 0xb25f, .c = 0x460c, .d = .{ 0x83, 0xd0, 0x05, 0x81, 0x10, 0x73, 0x95, 0xc9 } };
pub const iid_automation: Guid = .{ .a = 0x30cbe57d, .b = 0xd9d0, .c = 0x452a, .d = .{ 0xab, 0x13, 0x7a, 0xc5, 0xac, 0x48, 0x25, 0xee } };
pub const iid_automation2: Guid = .{ .a = 0x34723aff, .b = 0x0c9d, .c = 0x49d0, .d = .{ 0x98, 0x96, 0x7a, 0xb5, 0x2d, 0xf8, 0xcd, 0x8a } };

// Slot numbers include IUnknown and follow mingw-w64 uiautomationclient.h.
pub const Unknown = extern struct {
    vtable: *const Vtable,

    pub const Vtable = extern struct {
        query_interface: *const fn (*Unknown, *const Guid, *?*anyopaque) callconv(winapi) Hresult,
        add_ref: *const fn (*Unknown) callconv(winapi) u32,
        release: *const fn (*Unknown) callconv(winapi) u32,
    };
};

pub const Automation = extern struct {
    vtable: *const Vtable,

    pub const Vtable = extern struct {
        unknown: Unknown.Vtable,
        compare_elements: *const fn (*Automation, *Element, *Element, *Bool) callconv(winapi) Hresult,
        reserved_4_5: [2]*const anyopaque,
        element_from_handle: *const fn (*Automation, Handle, *?*Element) callconv(winapi) Hresult,
        reserved_7_9: [3]*const anyopaque,
        element_from_handle_cached: *const fn (*Automation, Handle, *CacheRequest, *?*Element) callconv(winapi) Hresult,
        reserved_11_13: [3]*const anyopaque,
        control_view_walker: *const fn (*Automation, *?*Walker) callconv(winapi) Hresult,
        reserved_15_19: [5]*const anyopaque,
        create_cache_request: *const fn (*Automation, *?*CacheRequest) callconv(winapi) Hresult,
        reserved_21_57: [37]*const anyopaque,
    };
};

pub const Automation2 = extern struct {
    vtable: *const Vtable,

    pub const Vtable = extern struct {
        base: Automation.Vtable,
        reserved_58_60: [3]*const anyopaque,
        connection_timeout: *const fn (*Automation2, u32) callconv(winapi) Hresult,
        reserved_62: *const anyopaque,
        transaction_timeout: *const fn (*Automation2, u32) callconv(winapi) Hresult,
    };
};

pub const CacheRequest = extern struct {
    vtable: *const Vtable,

    pub const Vtable = extern struct {
        unknown: Unknown.Vtable,
        add_property: *const fn (*CacheRequest, i32) callconv(winapi) Hresult,
        add_pattern: *const fn (*CacheRequest, i32) callconv(winapi) Hresult,
        reserved_5_6: [2]*const anyopaque,
        tree_scope: *const fn (*CacheRequest, i32) callconv(winapi) Hresult,
        reserved_8_10: [3]*const anyopaque,
        element_mode: *const fn (*CacheRequest, i32) callconv(winapi) Hresult,
    };
};

pub const Element = extern struct {
    vtable: *const Vtable,

    pub const Vtable = extern struct {
        unknown: Unknown.Vtable,
        set_focus: *const fn (*Element) callconv(winapi) Hresult,
        reserved_4_15: [12]*const anyopaque,
        get_pattern: *const fn (*Element, i32, *?*Unknown) callconv(winapi) Hresult,
        get_cached_pattern: *const fn (*Element, i32, *?*Unknown) callconv(winapi) Hresult,
        reserved_18_19: [2]*const anyopaque,
        process_id: *const fn (*Element, *i32) callconv(winapi) Hresult,
        control_type: *const fn (*Element, *i32) callconv(winapi) Hresult,
        reserved_22: *const anyopaque,
        name: *const fn (*Element, *?[*]u16) callconv(winapi) Hresult,
        reserved_24_25: [2]*const anyopaque,
        focused: *const fn (*Element, *Bool) callconv(winapi) Hresult,
        focusable: *const fn (*Element, *Bool) callconv(winapi) Hresult,
        enabled: *const fn (*Element, *Bool) callconv(winapi) Hresult,
        reserved_29_34: [6]*const anyopaque,
        password: *const fn (*Element, *Bool) callconv(winapi) Hresult,
        native_window: *const fn (*Element, *Handle) callconv(winapi) Hresult,
        reserved_37: *const anyopaque,
        offscreen: *const fn (*Element, *Bool) callconv(winapi) Hresult,
        reserved_39: *const anyopaque,
        framework_id: *const fn (*Element, *?[*]u16) callconv(winapi) Hresult,
        reserved_41_42: [2]*const anyopaque,
        bounds: *const fn (*Element, *Rect) callconv(winapi) Hresult,
        reserved_44_51: [8]*const anyopaque,
        cached_process_id: *const fn (*Element, *i32) callconv(winapi) Hresult,
        cached_control_type: *const fn (*Element, *i32) callconv(winapi) Hresult,
        reserved_54: *const anyopaque,
        cached_name: *const fn (*Element, *?[*]u16) callconv(winapi) Hresult,
        reserved_56_57: [2]*const anyopaque,
        cached_focused: *const fn (*Element, *Bool) callconv(winapi) Hresult,
        cached_focusable: *const fn (*Element, *Bool) callconv(winapi) Hresult,
        cached_enabled: *const fn (*Element, *Bool) callconv(winapi) Hresult,
        reserved_61_66: [6]*const anyopaque,
        cached_password: *const fn (*Element, *Bool) callconv(winapi) Hresult,
        reserved_68_74: [7]*const anyopaque,
        cached_bounds: *const fn (*Element, *Rect) callconv(winapi) Hresult,
        reserved_76_84: [9]*const anyopaque,
    };
};

pub const Walker = extern struct {
    vtable: *const Vtable,

    pub const Vtable = extern struct {
        unknown: Unknown.Vtable,
        parent: *const fn (*Walker, *Element, *?*Element) callconv(winapi) Hresult,
        first_child: *const fn (*Walker, *Element, *?*Element) callconv(winapi) Hresult,
        reserved_5: *const anyopaque,
        next_sibling: *const fn (*Walker, *Element, *?*Element) callconv(winapi) Hresult,
        reserved_7_9: [3]*const anyopaque,
        first_child_cached: *const fn (*Walker, *Element, *CacheRequest, *?*Element) callconv(winapi) Hresult,
        reserved_11: *const anyopaque,
        next_sibling_cached: *const fn (*Walker, *Element, *CacheRequest, *?*Element) callconv(winapi) Hresult,
        reserved_13_15: [3]*const anyopaque,
    };
};

pub const Invoke = extern struct {
    vtable: *const Vtable,

    pub const Vtable = extern struct {
        unknown: Unknown.Vtable,
        invoke: *const fn (*Invoke) callconv(winapi) Hresult,
    };
};

pub const Value = extern struct {
    vtable: *const Vtable,

    pub const Vtable = extern struct {
        unknown: Unknown.Vtable,
        set_value: *const fn (*Value, [*:0]const u16) callconv(winapi) Hresult,
        current_value: *const fn (*Value, *?[*]u16) callconv(winapi) Hresult,
        readonly: *const fn (*Value, *Bool) callconv(winapi) Hresult,
        cached_value: *const fn (*Value, *?[*]u16) callconv(winapi) Hresult,
        cached_readonly: *const fn (*Value, *Bool) callconv(winapi) Hresult,
    };
};

pub extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(winapi) Hresult;
pub extern "ole32" fn CoUninitialize() callconv(winapi) void;
pub extern "ole32" fn CoCreateInstance(*const Guid, ?*Unknown, u32, *const Guid, *?*anyopaque) callconv(winapi) Hresult;
pub extern "oleaut32" fn SysFreeString(?[*]u16) callconv(winapi) void;
pub extern "oleaut32" fn SysStringLen(?[*]const u16) callconv(winapi) u32;
pub extern "oleaut32" fn SysAllocStringLen(?[*]const u16, u32) callconv(winapi) ?[*]u16;

test "cu v2 Automation vtable slots match the Windows SDK" {
    // Source: Microsoft's Windows SDK UIAutomationClient.h, IUIAutomationVtbl:
    // https://github.com/microsoft/win32metadata/blob/9cf94833626504b330c2f616ce71a2d3497cdc76/generation/WinSDK/RecompiledIdlHeaders/um/UIAutomationClient.h#L20815
    // Indices count the SDK's C vtable entries from QueryInterface = 0,
    // including all three IUnknown methods; they are not inferred from this ABI.
    comptime {
        // SDK ElementFromHandle is entry 6.
        try std.testing.expectEqual(@as(usize, 6), @offsetOf(Automation.Vtable, "element_from_handle") / @sizeOf(*const anyopaque));
        // SDK ElementFromHandleBuildCache is entry 10.
        try std.testing.expectEqual(@as(usize, 10), @offsetOf(Automation.Vtable, "element_from_handle_cached") / @sizeOf(*const anyopaque));
        // SDK get_ControlViewWalker is entry 14.
        try std.testing.expectEqual(@as(usize, 14), @offsetOf(Automation.Vtable, "control_view_walker") / @sizeOf(*const anyopaque));
        // SDK CreateCacheRequest is entry 20, before CreateTrueCondition at 21.
        try std.testing.expectEqual(@as(usize, 20), @offsetOf(Automation.Vtable, "create_cache_request") / @sizeOf(*const anyopaque));
    }
}

test "cu v2 Element cached vtable slots match the Windows SDK" {
    // Source: Microsoft's Windows SDK UIAutomationClient.h, IUIAutomationElementVtbl:
    // https://github.com/microsoft/win32metadata/blob/9cf94833626504b330c2f616ce71a2d3497cdc76/generation/WinSDK/RecompiledIdlHeaders/um/UIAutomationClient.h#L1866
    // Each expected index is the zero-based SDK C vtable entry, including
    // IUnknown, not a calculation from the reserved fields in this ABI.
    comptime {
        // SDK GetCachedPattern is entry 17 (used to read cached value patterns).
        try std.testing.expectEqual(@as(usize, 17), @offsetOf(Element.Vtable, "get_cached_pattern") / @sizeOf(*const anyopaque));
        // SDK get_CachedProcessId is entry 52.
        try std.testing.expectEqual(@as(usize, 52), @offsetOf(Element.Vtable, "cached_process_id") / @sizeOf(*const anyopaque));
        // SDK get_CachedControlType is entry 53.
        try std.testing.expectEqual(@as(usize, 53), @offsetOf(Element.Vtable, "cached_control_type") / @sizeOf(*const anyopaque));
        // SDK get_CachedName is entry 55.
        try std.testing.expectEqual(@as(usize, 55), @offsetOf(Element.Vtable, "cached_name") / @sizeOf(*const anyopaque));
        // SDK get_CachedHasKeyboardFocus is entry 58.
        try std.testing.expectEqual(@as(usize, 58), @offsetOf(Element.Vtable, "cached_focused") / @sizeOf(*const anyopaque));
        // SDK get_CachedIsKeyboardFocusable is entry 59.
        try std.testing.expectEqual(@as(usize, 59), @offsetOf(Element.Vtable, "cached_focusable") / @sizeOf(*const anyopaque));
        // SDK get_CachedIsEnabled is entry 60.
        try std.testing.expectEqual(@as(usize, 60), @offsetOf(Element.Vtable, "cached_enabled") / @sizeOf(*const anyopaque));
        // SDK get_CachedIsPassword is entry 67.
        try std.testing.expectEqual(@as(usize, 67), @offsetOf(Element.Vtable, "cached_password") / @sizeOf(*const anyopaque));
        // SDK get_CachedBoundingRectangle is entry 75.
        try std.testing.expectEqual(@as(usize, 75), @offsetOf(Element.Vtable, "cached_bounds") / @sizeOf(*const anyopaque));
    }
}
