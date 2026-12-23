const choice_enum = @import("choice_enum.zig");
const i18n = @import("../i18n/i18n.zig");

/// Whether to use a vendor's computer tool when the model supports it.
pub const ComputerNativeTools = enum {
    on,
    off,

    const choice = choice_enum.Choice(ComputerNativeTools);
    pub const names = choice.names;
    pub const parse = choice.parse;
    pub const id = choice.id;

    pub fn localizedDescription(self: ComputerNativeTools, locale: i18n.Locale) []const u8 {
        return switch (self) {
            .on => i18n.config.text(locale, .computer_native_tools_on_description),
            .off => i18n.config.text(locale, .computer_native_tools_off_description),
        };
    }
};
