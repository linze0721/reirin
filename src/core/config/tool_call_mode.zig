const choice_enum = @import("choice_enum.zig");
const i18n = @import("../i18n/i18n.zig");

/// How the model requests tools; profile-owned and native by default.
pub const Mode = enum {
    native,
    code,

    const choice = choice_enum.Choice(Mode);
    pub const names = choice.names;
    pub const parse = choice.parse;
    pub const id = choice.id;

    pub fn description(self: Mode) []const u8 {
        return self.localizedDescription(.en);
    }

    pub fn localizedDescription(self: Mode, locale: i18n.Locale) []const u8 {
        return switch (self) {
            .native => i18n.config.text(locale, .tool_call_mode_native_description),
            .code => i18n.config.text(locale, .tool_call_mode_code_description),
        };
    }
};
