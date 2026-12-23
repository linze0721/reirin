const std = @import("std");
const Locale = @import("i18n.zig").Locale;

/// Every entry must explicitly supply all locales. Empty translations are
/// intentional grammatical omissions, not missing fields or fallback values.
pub const Translation = struct {
    en: []const u8,
    zh: []const u8,
    ja: []const u8,
};

/// Each message module owns its keys, avoiding a shared growing enum.
pub fn Catalog(comptime messages: anytype) type {
    const Fields = std.meta.fields(@TypeOf(messages));
    return struct {
        pub const Msg = blk: {
            @setEvalBranchQuota(1000 + Fields.len * 16);
            break :blk std.meta.FieldEnum(@TypeOf(messages));
        };
        const translations = blk: {
            @setEvalBranchQuota(1000 + Fields.len * std.meta.fields(Locale).len * 16);
            var result: [std.meta.fields(Locale).len][Fields.len][]const u8 = undefined;
            for (Fields, 0..) |field, message_index| {
                const entry: Translation = @field(messages, field.name);
                for (std.meta.fields(Locale), 0..) |locale, locale_index| {
                    const value = @field(entry, locale.name);
                    result[locale_index][message_index] = value;
                }
            }
            break :blk result;
        };

        pub fn text(locale: Locale, comptime msg: Msg) []const u8 {
            return translations[@intFromEnum(locale)][@intFromEnum(msg)];
        }

        pub fn format(writer: *std.Io.Writer, locale: Locale, comptime msg: Msg, args: anytype) std.Io.Writer.Error!void {
            switch (locale) {
                inline else => |selected| try writer.print(translations[@intFromEnum(selected)][@intFromEnum(msg)], args),
            }
        }
    };
}

test "i18n catalog preserves explicitly empty grammatical translations" {
    const Suffix = Catalog(.{ .plural_suffix = Translation{ .en = "s", .zh = "", .ja = "" } });
    try std.testing.expectEqualStrings("s", Suffix.text(.en, .plural_suffix));
    try std.testing.expectEqualStrings("", Suffix.text(.zh, .plural_suffix));
    try std.testing.expectEqualStrings("", Suffix.text(.ja, .plural_suffix));
}
