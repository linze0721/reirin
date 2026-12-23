const choice_enum = @import("choice_enum.zig");
const i18n = @import("../i18n/i18n.zig");

/// What snapcompact does with the oldest archived history that does not fit
/// in its image budget. The newest pages are kept as images either way.
pub const Policy = enum {
    summarize,
    drop,

    const choice = choice_enum.Choice(Policy);
    pub const names = choice.names;
    pub const parse = choice.parse;
    pub const id = choice.id;

    pub fn description(self: Policy) []const u8 {
        return self.localizedDescription(.en);
    }

    pub fn localizedDescription(self: Policy, locale: i18n.Locale) []const u8 {
        return switch (self) {
            .summarize => i18n.config.text(locale, .snapcompact_overflow_summarize_description),
            .drop => i18n.config.text(locale, .snapcompact_overflow_drop_description),
        };
    }
};
