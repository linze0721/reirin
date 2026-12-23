const choice_enum = @import("choice_enum.zig");

/// Which reviewer judges actions in `auto` permission mode. `cloud` asks the
/// reirin gateway (`/v1/review`, judged by its decision service) and falls back to the model
/// reviewer whenever the gateway is unusable or fails.
pub const Engine = enum(u8) {
    model,
    cloud,

    const choice = choice_enum.Choice(Engine);
    pub const names = choice.names;
    pub const choices = choice.choices;
    pub const parse = choice.parse;
    pub const id = choice.id;
};
