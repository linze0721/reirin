const mode_contract = @import("../core/modes/mode_contract.zig");
const mode_registry = @import("../core/modes/mode_registry.zig");

const ModeSpec = mode_contract.ModeSpec;

const all = [_]ModeSpec{
    .{ .id = "code", .name = "Code", .description = "Write and modify code with full tool access", .permission_mode = .auto },
    .{ .id = "ask", .name = "Ask", .description = "Request permission before making any changes", .permission_mode = .ask },
};

pub const registry = mode_registry.Registry{
    .default_mode_id = "ask",
    .modes = all[0..],
};
