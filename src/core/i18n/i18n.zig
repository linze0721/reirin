const std = @import("std");
const io_mod = @import("../shared/io.zig");
const choice_enum = @import("../config/choice_enum.zig");

pub const Locale = enum(u8) { en, zh, ja };

pub const Language = enum {
    auto,
    en,
    zh,
    ja,

    const choice = choice_enum.Choice(Language);
    pub const names = choice.names;
    pub const parse = choice.parse;
    pub const id = choice.id;

    pub fn locale(self: Language, auto_locale: Locale) Locale {
        return switch (self) {
            .auto => auto_locale,
            .en => .en,
            .zh => .zh,
            .ja => .ja,
        };
    }

    pub fn instruction(self: Language) ?[]const u8 {
        return switch (self) {
            .auto => null,
            .en => "Use English unless the user explicitly requests another language.",
            .zh => "Use Chinese unless the user explicitly requests another language.",
            .ja => "Use Japanese unless the user explicitly requests another language.",
        };
    }
};

/// Resolve once at startup; retain the result in the presentation context.
pub fn resolve(language: Language) Locale {
    return resolve_environment(language, io_mod.getenv("LC_ALL"), io_mod.getenv("LC_MESSAGES"), io_mod.getenv("LANG"));
}

pub fn resolve_environment(language: Language, lc_all: ?[]const u8, lc_messages: ?[]const u8, lang: ?[]const u8) Locale {
    return switch (language) {
        .en => .en,
        .zh => .zh,
        .ja => .ja,
        .auto => blk: {
            const value = nonempty(lc_all) orelse nonempty(lc_messages) orelse nonempty(lang) orelse break :blk .en;
            if (std.mem.startsWith(u8, value, "zh")) break :blk .zh;
            if (std.mem.startsWith(u8, value, "ja")) break :blk .ja;
            break :blk .en;
        },
    };
}

fn nonempty(value: ?[]const u8) ?[]const u8 {
    const present = value orelse return null;
    return if (present.len == 0) null else present;
}

pub const settings = @import("messages/settings.zig");
pub const composer = @import("messages/composer.zig");
pub const tools = @import("messages/tools.zig");
pub const permissions = @import("messages/permissions.zig");
pub const agent_presentation = @import("messages/agent_presentation.zig");
pub const config = @import("messages/config.zig");
pub const acp = @import("messages/acp.zig");
pub const subagent = @import("messages/subagent.zig");
pub const mcp = @import("messages/mcp.zig");
pub const auth_browser = @import("messages/auth_browser.zig");
pub const cli = @import("messages/cli.zig");
pub const output = @import("messages/output.zig");
pub const commands = @import("messages/commands.zig");
pub const ui_footer = @import("messages/ui_footer.zig");
pub const ui_approval = @import("messages/ui_approval.zig");
pub const ui_transcript = @import("messages/ui_transcript.zig");
pub const ui_misc = @import("messages/ui_misc.zig");
pub const ui_crew = @import("messages/ui_crew.zig");
pub const app_commands = @import("messages/app_commands.zig");
pub const app_auth = @import("messages/app_auth.zig");
pub const app_input = @import("messages/app_input.zig");

test "i18n locale resolution honors explicit language and environment precedence" {
    try std.testing.expectEqual(Locale.zh, resolve_environment(.zh, "ja_JP.UTF-8", null, null));
    try std.testing.expectEqual(Locale.zh, resolve_environment(.auto, "zh_CN.UTF-8", "ja_JP.UTF-8", "en_US.UTF-8"));
    try std.testing.expectEqual(Locale.ja, resolve_environment(.auto, "", "ja_JP.UTF-8", "zh_CN.UTF-8"));
    try std.testing.expectEqual(Locale.ja, resolve_environment(.auto, null, null, "ja_JP.UTF-8"));
    try std.testing.expectEqual(Locale.en, resolve_environment(.auto, "C", null, "zh_CN.UTF-8"));
    try std.testing.expectEqual(Locale.en, resolve_environment(.auto, null, "POSIX", null));
    try std.testing.expectEqual(Locale.en, resolve_environment(.auto, null, null, null));
    try std.testing.expectEqual(Locale.en, resolve_environment(.auto, null, null, "fr_FR.UTF-8"));
}

test "i18n language parser rejects locale tags and invalid identifiers" {
    try std.testing.expect(Language.parse("zh_CN") == null);
    try std.testing.expect(Language.parse("EN") == null);
    try std.testing.expect(Language.parse("") == null);
}
