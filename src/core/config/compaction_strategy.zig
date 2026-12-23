const choice_enum = @import("choice_enum.zig");
const i18n = @import("../i18n/i18n.zig");

/// How older conversation history is compacted when the context window
/// fills. Every strategy keeps the recent tail verbatim.
pub const Strategy = enum {
    summary,
    handoff,
    snapcompact,
    buffer,

    const choice = choice_enum.Choice(Strategy);
    pub const names = choice.names;
    pub const parse = choice.parse;
    pub const id = choice.id;

    pub fn description(self: Strategy) []const u8 {
        return self.localizedDescription(.en);
    }

    pub fn localizedDescription(self: Strategy, locale: i18n.Locale) []const u8 {
        return switch (self) {
            .summary => i18n.config.text(locale, .compaction_summary_description),
            .handoff => i18n.config.text(locale, .compaction_handoff_description),
            .snapcompact => i18n.config.text(locale, .compaction_snapcompact_description),
            .buffer => i18n.config.text(locale, .compaction_buffer_description),
        };
    }
};
