const choice_enum = @import("choice_enum.zig");
const i18n = @import("../i18n/i18n.zig");

/// How the assistant phrases user-visible replies. Every style layers on the
/// base system prompt, so the shared interaction rules (plain language, exact
/// names, reply language) hold under all of them.
pub const Style = enum {
    result_first,
    explain,
    problems_only,
    compare,
    diagram_first,

    const choice = choice_enum.Choice(Style);
    pub const names = choice.names;
    pub const parse = choice.parse;
    pub const id = choice.id;

    pub fn description(self: Style) []const u8 {
        return self.localizedDescription(.en);
    }

    pub fn localizedDescription(self: Style, locale: i18n.Locale) []const u8 {
        return switch (self) {
            .result_first => i18n.config.text(locale, .output_style_result_first_description),
            .explain => i18n.config.text(locale, .output_style_explain_description),
            .problems_only => i18n.config.text(locale, .output_style_problems_only_description),
            .compare => i18n.config.text(locale, .output_style_compare_description),
            .diagram_first => i18n.config.text(locale, .output_style_diagram_first_description),
        };
    }
};
