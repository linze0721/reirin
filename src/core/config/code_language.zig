const choice_enum = @import("choice_enum.zig");
const i18n = @import("../i18n/i18n.zig");

/// Language used for code actions; profile-owned and JavaScript by default.
pub const Language = enum {
    javascript,
    lua,
    python,

    const choice = choice_enum.Choice(Language);
    pub const names = choice.names;
    pub const parse = choice.parse;
    pub const id = choice.id;

    pub fn displayName(self: Language) []const u8 {
        return switch (self) {
            .javascript => "JavaScript",
            .lua => "Lua",
            .python => "Python",
        };
    }

    pub fn description(self: Language) []const u8 {
        return self.localizedDescription(.en);
    }

    pub fn localizedDescription(self: Language, locale: i18n.Locale) []const u8 {
        return switch (self) {
            .javascript => i18n.config.text(locale, .code_language_javascript_description),
            .lua => i18n.config.text(locale, .code_language_lua_description),
            .python => i18n.config.text(locale, .code_language_python_description),
        };
    }
};
