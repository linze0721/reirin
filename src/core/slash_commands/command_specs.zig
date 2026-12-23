const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");

pub const mcp_auth_usage = "mcp auth NAME [--no-open-browser]";
pub const settings_help_entry = "/settings [animations [off|subtle|full]]";
pub const settings_description = "browse and change settings";
const display_width = @import("../shared/display_width.zig");
const line_break = @import("../shared/line_break.zig");
const list_window = @import("../shared/list_window.zig");
const mod_registry = @import("../mods/registry.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/commands.zig");

fn localized(locale: i18n.Locale, key: ?messages.Msg, english: []const u8) []const u8 {
    return if (key) |message| messages.lookup(locale, message) else english;
}

const Allocator = std.mem.Allocator;

pub const TopLevelKind = enum {
    help,
    ask,
    acp,
    pr,
    issue,
    status,
    update,
    computer,
    daemon,
    permissions,
    mcp,
    models,
    provider,
    doctor,
    diagnostics,
    session,
    sessions,
    @"resume",
    usage,
    replay,
    workspace,
};

pub const SlashKind = enum {
    quit,
    new_session,
    resume_session,
    fork_session,
    session_tree,
    rename_session,
    help,
    provider,
    status,
    computer,
    crew,
    whiteboard,
    image,
    model,
    permissions,
    allowlist,
    usage,
    undo,
    mcp,
    skills,
    copy,
    trace,
    compact,
    settings,
    fast,
    notifications,
    workspace,
    version,
    update,
};

pub const OptionDoc = struct {
    flag: []const u8,
    description: []const u8,
    description_key: ?messages.Msg = null,

    pub fn description_text(self: OptionDoc, locale: i18n.Locale) []const u8 {
        return localized(locale, self.description_key, self.description);
    }
};

pub const provider_add_usage = "provider add <name> --protocol <openai-chat-completions|openai-responses|anthropic-messages> --base-url <url> --auth <none|bearer|x-api-key> [--api-key-stdin] [--model <id>] [--json]";
pub const provider_usage = "provider <name> | " ++ provider_add_usage;
pub const provider_add_summary = "Add a configured provider without changing the selection";
pub const provider_add_options = [_]OptionDoc{
    .{ .flag = "--protocol <protocol>", .description = "Required: openai-chat-completions, openai-responses, or anthropic-messages", .description_key = .provider_protocol },
    .{ .flag = "--base-url <url>", .description = "Required API prefix; HTTPS, or HTTP for loopback hosts only", .description_key = .provider_base_url },
    .{ .flag = "--auth <type>", .description = "Required: none, bearer, or x-api-key", .description_key = .provider_auth },
    .{ .flag = "--api-key-stdin", .description = "Read the API key from stdin and store it in ~/.reirin/credentials.json (0600); bearer/x-api-key only", .description_key = .provider_api_key_stdin },
    .{ .flag = "--model <id>", .description = "Optional default model ID; omit to pick one from the provider's model list", .description_key = .provider_model },
    .{ .flag = "--json", .description = "Emit machine-readable JSON for provider add", .description_key = .provider_json },
};
pub const provider_add_details = [_][]const u8{
    "provider <name> selects an existing provider; provider add <name> adds a new connection to profile settings.",
    "Adding fetches the provider's model list to verify the connection and, without --model, saves a default model; existing IDs are rejected and the current provider selection is unchanged.",
    "bearer and x-api-key require --api-key-stdin. Keys are never accepted as arguments and never written to settings.json. Select the new provider later with reirin provider <name>.",
    "A single provider add still selects a provider named add.",
};
pub const provider_add_detail_keys = [_]?messages.Msg{
    .provider_detail_select,
    .provider_detail_local,
    .provider_detail_credentials,
    .provider_detail_add,
};

pub const TopLevelSpec = struct {
    kind: TopLevelKind,
    token: []const u8,
    aliases: []const []const u8 = &.{},
    usage: []const u8,
    summary: []const u8,
    options: []const OptionDoc = &.{},
    details: []const []const u8 = &.{},
    hidden_from_top_level_help: bool = false,
    summary_key: ?messages.Msg = null,
    detail_keys: []const ?messages.Msg = &.{},

    pub fn description_text(self: TopLevelSpec, locale: i18n.Locale) []const u8 {
        return localized(locale, self.summary_key, self.summary);
    }

    pub fn detail_text(self: TopLevelSpec, locale: i18n.Locale, index: usize) []const u8 {
        return localized(locale, if (index < self.detail_keys.len) self.detail_keys[index] else null, self.details[index]);
    }
};

pub const TopLevelHelpEntry = struct {
    kind: ?TopLevelKind = null,
    usage: []const u8,
    summary: ?[]const u8 = null,
    summary_key: ?messages.Msg = null,
};

pub const TopLevelHelpGroup = struct {
    entries: []const TopLevelHelpEntry,
};

pub const TopLevelFlag = struct {
    usage: []const u8,
    description: []const u8,
    description_key: ?messages.Msg = null,

    pub fn description_text(self: TopLevelFlag, locale: i18n.Locale) []const u8 {
        return localized(locale, self.description_key, self.description);
    }
};

pub const debugging_flags = [_]TopLevelFlag{
    .{
        .usage = "--log-level <debug|info|warn|error>",
        .description = "Set the minimum log level (default: info)",
        .description_key = .flag_log_level,
    },
    .{
        .usage = "--log-scopes <a,b,c>",
        .description = "Filter local logs by exact scope names, separated by commas",
        .description_key = .flag_log_scopes,
    },
    .{
        .usage = "--log-stderr",
        .description = "Also print logs to stderr",
        .description_key = .flag_log_stderr,
    },
    .{
        .usage = "--telemetry-log <path>",
        .description = "Write local telemetry to the specified file",
        .description_key = .flag_telemetry_log,
    },
    .{
        .usage = "--record <path>",
        .description = "Record terminal output and resizes to the specified file",
        .description_key = .flag_record,
    },
    .{
        .usage = "--record-input",
        .description = "Include terminal input in a recording; this can capture secrets",
        .description_key = .flag_record_input,
    },
    .{
        .usage = "--debug-record",
        .description = "Create a private terminal recording in ~/.reirin/recordings/",
        .description_key = .flag_debug_record,
    },
    .{
        .usage = "--debug-record-silent-banner",
        .description = "Hide the recording notice from the inline transcript",
        .description_key = .flag_debug_record_silent_banner,
    },
    .{
        .usage = "--sync-updates <on|off>",
        .description = "Force synchronized terminal updates on or off",
        .description_key = .flag_sync_updates,
    },
    .{
        .usage = "--tsp <on|off>",
        .description = "Force Tern Surface Protocol rendering on or off",
        .description_key = .flag_tsp,
    },
    .{
        .usage = "--record-tsp <path>",
        .description = "Record Tern Surface Protocol traffic as JSONL to the specified file",
        .description_key = .flag_record_tsp,
    },
    .{
        .usage = "--no-open-browser",
        .description = "Print the MCP authorization URL without opening a browser",
        .description_key = .flag_no_open_browser,
    },
    .{
        .usage = "--bench",
        .description = "Exit before starting an interactive session, for startup benchmarks",
        .description_key = .flag_bench,
    },
    .{
        .usage = "--auth-mode <local|host-managed>",
        .description = "Select who supplies provider credentials (default: local)",
        .description_key = .flag_auth_mode,
    },
};

pub const TopLevelExample = struct {
    command: []const u8,
    description: []const u8,
    description_key: ?messages.Msg = null,

    pub fn description_text(self: TopLevelExample, locale: i18n.Locale) []const u8 {
        return localized(locale, self.description_key, self.description);
    }
};

pub const TopLevelKeyGroup = struct {
    title: []const u8,
    title_key: ?messages.Msg = null,
    keys: []const TopLevelFlag,

    pub fn title_text(self: TopLevelKeyGroup, locale: i18n.Locale) []const u8 {
        return localized(locale, self.title_key, self.title);
    }
};

pub const TopLevelRegistry = struct {
    specs: []const TopLevelSpec = &.{},
    description: []const u8,
    interactive_hint: []const u8,
    help_groups: []const TopLevelHelpGroup = &.{},
    flags: []const TopLevelFlag = &.{},
    debugging_flags: []const TopLevelFlag = &.{},
    /// Interactive-session keys, rendered as their own aligned section.
    key_groups: []const TopLevelKeyGroup = &.{},
    examples: []const TopLevelExample = &.{},
    notes: []const []const u8 = &.{},
    locale: i18n.Locale = .en,
    description_key: ?messages.Msg = null,
    interactive_hint_key: ?messages.Msg = null,
    note_keys: []const ?messages.Msg = &.{},
};

pub const SlashPresentationCategory = enum {
    general,
    session,
    account,
    model,
    appearance,
    security,
    workspace,
    media,
    agents,
    extensions,
    product,

    pub fn label_text(self: SlashPresentationCategory, locale: i18n.Locale) []const u8 {
        return switch (self) {
            .general => messages.text(locale, .category_general),
            .session => messages.text(locale, .category_session),
            .account => messages.text(locale, .category_account),
            .model => messages.text(locale, .category_model),
            .appearance => messages.text(locale, .category_appearance),
            .security => messages.text(locale, .category_security),
            .workspace => messages.text(locale, .category_workspace),
            .media => messages.text(locale, .category_media),
            .agents => messages.text(locale, .category_agents),
            .extensions => messages.text(locale, .category_extensions),
            .product => messages.text(locale, .category_product),
        };
    }
};

pub const SlashSpec = struct {
    /// Null for catalog rows that only the remote host can dispatch.
    kind: ?SlashKind,
    command: []const u8,
    aliases: []const []const u8 = &.{},
    show_aliases_in_completion: bool = true,
    help_entry: ?[]const u8 = null,
    completion_description: ?[]const u8 = null,
    presentation_category: ?SlashPresentationCategory = null,
    show_in_welcome: bool = false,
    has_args: bool = false,
    accepts_payload: bool = false,
    requires_prompt_credential: bool = false,
    description_key: ?messages.Msg = null,
    help_entry_key: ?messages.Msg = null,

    pub fn description_text(self: SlashSpec, locale: i18n.Locale) ?[]const u8 {
        return localized(locale, self.description_key, self.completion_description orelse return null);
    }
    pub fn help_entry_text(self: SlashSpec, locale: i18n.Locale) ?[]const u8 {
        return localized(locale, self.help_entry_key, self.help_entry orelse return null);
    }
};

pub const computer_top_level_spec: TopLevelSpec = .{
    .kind = .computer,
    .token = "computer",
    .usage = "computer status [--probe] [--json] | computer machines [--json]",
    .summary = "Inspect local computer-use status and available machines",
    .summary_key = .computer_summary,
    .options = &.{
        .{ .flag = "--json", .description = "Emit machine-readable JSON instead of text", .description_key = .option_json },
        .{ .flag = "--probe", .description = "Connect to the local helper for hello information", .description_key = .option_computer_probe },
    },
};

pub const daemon_top_level_spec: TopLevelSpec = .{
    .kind = .daemon,
    .token = "daemon",
    .usage = "daemon run | daemon status [--json] | daemon stop [--force] [--json] | daemon autostart [on|off|status] [--json]",
    .summary = "Run, inspect, stop, or configure the local daemon",
    .options = &.{
        .{ .flag = "--json", .description = "Emit machine-readable status, stop, or autostart output", .description_key = .option_json },
        .{ .flag = "--force", .description = "Cancel active work before stopping the daemon" },
    },
    .details = &.{
        "run serves in the foreground; status and stop only connect to an existing daemon and never launch it.",
        "autostart defaults to status; on and off update the profile setting and this user's login startup service.",
    },
};

pub const computer_slash_spec: SlashSpec = .{
    .kind = .computer,
    .command = "/computer",
    .help_entry = "/computer [status [--probe] | machines] [--json]",
    .completion_description = "inspect local computer-use status",
    .description_key = .slash_computer,
    .presentation_category = .general,
    .has_args = true,
    .accepts_payload = true,
};

pub const SlashRegistry = mod_registry.CommandRegistry(SlashSpec);
pub const child_chat_slash_command_count: usize = 3;

pub fn childChatSlashRegistry(
    registry: SlashRegistry,
    storage: *[child_chat_slash_command_count]SlashSpec,
) SlashRegistry {
    var count: usize = 0;
    for (registry.commands) |spec| {
        switch (spec.kind orelse continue) {
            .quit, .model, .skills => {
                storage[count] = spec;
                count += 1;
            },
            else => {},
        }
    }
    return .{ .commands = storage[0..count] };
}

pub const HelpMenu = struct {
    active: bool = false,
    category: ?SlashPresentationCategory = null,
    selected_index: usize = 0,
    window_start: usize = 0,

    pub fn open(self: *HelpMenu) void {
        self.* = .{ .active = true };
    }

    pub fn close(self: *HelpMenu) void {
        self.* = .{};
    }

    pub fn resetForQuery(self: *HelpMenu) void {
        self.selected_index = 0;
        self.window_start = 0;
    }

    pub fn cycleCategory(self: *HelpMenu, delta: i32) bool {
        if (!self.active or delta == 0) return false;
        const count: i32 = @intCast(std.meta.fields(SlashPresentationCategory).len + 1);
        var next: i32 = if (self.category) |category|
            @as(i32, @intCast(@intFromEnum(category))) + 1
        else
            0;
        next += delta;
        while (next < 0) next += count;
        while (next >= count) next -= count;
        self.category = if (next == 0)
            null
        else
            @enumFromInt(next - 1);
        self.resetForQuery();
        return true;
    }

    pub fn move(self: *HelpMenu, registry: SlashRegistry, query: []const u8, delta: i32, visible_items: u16, locale: i18n.Locale) bool {
        const item_count = helpCatalogCountForCategory(registry, self.category, query, locale);
        if (!self.active or item_count == 0) return false;

        const current: i32 = @intCast(self.selected_index % item_count);
        var next = current + delta;
        if (next < 0) next = @as(i32, @intCast(item_count)) - 1;
        if (next >= @as(i32, @intCast(item_count))) next = 0;
        self.selected_index = @intCast(next);
        self.window_start = list_window.updateEdgeStart(
            self.window_start,
            item_count,
            self.selected_index,
            @max(visible_items, 1),
        );
        return true;
    }

    pub fn selectedSpec(self: *const HelpMenu, registry: SlashRegistry, query: []const u8, locale: i18n.Locale) ?*const SlashSpec {
        const item_count = helpCatalogCountForCategory(registry, self.category, query, locale);
        if (!self.active or item_count == 0) return null;
        return helpCatalogSpecAtForCategory(registry, self.category, query, self.selected_index % item_count, locale);
    }
};

pub const top_level_help_default_width: usize = 80;

pub const HelpStyle = enum {
    plain,
    ansi,
};

const HelpRole = enum {
    brand,
    heading,
    plain,
    muted,
};

pub fn matchesTopLevel(registry: TopLevelRegistry, token: []const u8, kind: TopLevelKind) bool {
    const spec = topLevelSpec(registry, kind);
    return matchesCommandToken(token, spec.token, spec.aliases);
}

pub fn matchesSlashExact(registry: SlashRegistry, cmd: []const u8, kind: SlashKind) bool {
    const matched = registry.matchExact(cmd) orelse return false;
    return matched.command.kind == kind;
}

pub fn matchedSlashPrefix(registry: SlashRegistry, cmd: []const u8, kind: SlashKind) ?[]const u8 {
    return registry.matchEntryPrefix(cmd, slashSpecPtr(registry, kind));
}

pub fn renderTopLevelHelp(alloc: Allocator, registry: TopLevelRegistry, columns: usize, version: []const u8) ![]u8 {
    return renderTopLevelHelpWithStyle(alloc, registry, columns, version, .plain);
}

pub fn renderTopLevelHelpWithStyle(alloc: Allocator, registry: TopLevelRegistry, columns: usize, version: []const u8, style: HelpStyle) ![]u8 {
    const width = normalizedTopLevelHelpWidth(columns);
    const locale = registry.locale;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    const w = &out.writer;

    try writeStyled(w, style, .brand, "reirin");
    try w.writeByte(' ');
    try writeStyled(w, style, .muted, version);
    try w.writeByte('\n');
    try writeWrapped(w, localized(locale, registry.description_key, registry.description), 0, 0, width, style, .muted);
    try w.writeByte('\n');
    try writeWrapped(w, localized(locale, registry.interactive_hint_key, registry.interactive_hint), 0, 0, width, style, .plain);

    try writeSectionHeading(w, style, messages.text(locale, .heading_usage));
    try writeUsageAlternative(w, "[flags]", width);
    try writeUsageAlternative(w, "<command> [...flags] [...args]", width);

    var command_column: usize = 0;
    for (registry.help_groups) |group| for (group.entries) |entry| {
        if (!helpEntryHidden(registry, entry)) command_column = @max(command_column, display_width.visibleWidth(entry.usage));
    };
    try writeSectionHeading(w, style, messages.text(locale, .heading_commands));
    for (registry.help_groups, 0..) |group, group_index| {
        if (group_index > 0) try w.writeByte('\n');
        for (group.entries) |entry| {
            if (helpEntryHidden(registry, entry)) continue;
            const summary = if (entry.summary) |english|
                localized(locale, entry.summary_key, english)
            else
                topLevelSpec(registry, entry.kind.?).description_text(locale);
            try writeColumnRow(w, entry.usage, command_column, summary, width, style);
        }
    }

    try writeSectionHeading(w, style, messages.text(locale, .heading_flags));
    try writeFlagRows(w, registry.flags, width, style, locale);

    if (registry.debugging_flags.len > 0) {
        try writeSectionHeading(w, style, messages.text(locale, .heading_debugging));
        try writeFlagRows(w, registry.debugging_flags, width, style, locale);
    }

    if (registry.key_groups.len > 0) {
        try writeSectionHeading(w, style, messages.text(locale, .heading_keys));
        try writeKeyGroups(w, registry.key_groups, width, style, locale);
    }

    try writeSectionHeading(w, style, messages.text(locale, .heading_examples));
    for (registry.examples, 0..) |example, index| {
        if (index > 0) try w.writeByte('\n');
        try w.writeAll("  ");
        try writeWrapped(w, example.command, 2, 2, width, style, .plain);
        try w.writeAll(stacked_indent);
        try writeWrapped(w, example.description_text(locale), stacked_indent.len, stacked_indent.len, width, style, .muted);
    }

    if (registry.notes.len > 0) try w.writeByte('\n');
    for (registry.notes, 0..) |note, index| {
        const key = if (index < registry.note_keys.len) registry.note_keys[index] else null;
        try writeWrapped(w, localized(locale, key, note), 0, 0, width, style, .muted);
    }

    return try out.toOwnedSlice();
}

/// `reirin <command> --help`: the same layout as the top-level page, with one
/// usage row per alternative and options aligned by display cells.
pub fn renderTopLevelCommandHelp(alloc: Allocator, registry: TopLevelRegistry, kind: TopLevelKind, columns: usize, style: HelpStyle) ![]u8 {
    const spec = topLevelSpec(registry, kind);
    const width = normalizedTopLevelHelpWidth(columns);
    const locale = registry.locale;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    const w = &out.writer;

    try writeStyleStart(w, style, .brand);
    try w.writeAll("reirin ");
    try w.writeAll(spec.token);
    try writeStyleEnd(w, style, .brand);
    try w.writeByte('\n');
    try writeWrapped(w, spec.description_text(locale), 0, 0, width, style, .muted);

    try writeSectionHeading(w, style, messages.text(locale, .heading_usage));
    var alternatives = UsageAlternatives{ .usage = spec.usage };
    while (alternatives.next()) |alternative| try writeUsageAlternative(w, alternative, width);

    if (spec.options.len > 0) {
        var column: usize = 0;
        for (spec.options) |opt| column = @max(column, display_width.visibleWidth(opt.flag));
        try writeSectionHeading(w, style, messages.text(locale, .heading_options));
        for (spec.options) |opt| try writeColumnRow(w, opt.flag, column, opt.description_text(locale), width, style);
    }

    if (spec.details.len > 0) {
        try w.writeByte('\n');
        for (0..spec.details.len) |index| {
            const detail = spec.detail_text(locale, index);
            // Indented detail rows are preformatted tables; keep their hanging column.
            const hanging = if (std.mem.startsWith(u8, detail, "  ")) hangingIndent(detail) else 0;
            try writeWrapped(w, detail, 0, hanging, width, style, .plain);
        }
    }

    return try out.toOwnedSlice();
}

/// Usage error for a top-level command: what was wrong, every usage
/// alternative, then the help command to run next. `columns` is the stderr
/// terminal width, or `top_level_help_default_width` when stderr is redirected.
pub fn writeUsageError(writer: *std.Io.Writer, locale: i18n.Locale, token: []const u8, usage: []const u8, columns: usize) !void {
    try messages.format(writer, locale, .usage_invalid_arguments, .{token});
    try writeUsageHint(writer, locale, token, usage, columns);
}

/// The usage rows and help pointer that follow a command's own error line.
/// Every alternative gets its own row under the localized `usage:` label.
pub fn writeUsageHint(writer: *std.Io.Writer, locale: i18n.Locale, token: []const u8, usage: []const u8, columns: usize) !void {
    const label = messages.text(locale, .usage_label);
    const label_cells = display_width.visibleWidth(label);
    var alternatives = UsageAlternatives{ .usage = usage };
    var first = true;
    while (alternatives.next()) |alternative| {
        if (first) try writer.writeAll(label) else try writer.splatByteAll(' ', label_cells);
        first = false;
        try writeUsageTokens(writer, alternative, label_cells, normalizedTopLevelHelpWidth(columns));
    }
    try messages.format(writer, locale, .usage_help_pointer, .{token});
}

/// Width for usage errors on stderr: the stderr terminal's columns, or the
/// default width when stderr is not a terminal.
pub fn stderrUsageColumns() usize {
    if (comptime @import("builtin").os.tag == .windows or !@import("builtin").link_libc) return top_level_help_default_width;
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const req: c_int = @intCast(std.c.T.IOCGWINSZ);
    if (std.c.ioctl(std.posix.STDERR_FILENO, req, &ws) == -1 or ws.col == 0) return top_level_help_default_width;
    return ws.col;
}

pub fn topLevelKindFromToken(registry: TopLevelRegistry, token: []const u8) ?TopLevelKind {
    for (registry.specs) |spec| {
        if (matchesCommandToken(token, spec.token, spec.aliases)) return spec.kind;
    }
    return null;
}

pub fn renderSlashHelp(alloc: Allocator, registry: SlashRegistry, locale: i18n.Locale) ![]u8 {
    return renderSlashEntries(alloc, registry, false, locale);
}

pub fn renderSlashWelcome(alloc: Allocator, registry: SlashRegistry) ![]u8 {
    return renderSlashEntries(alloc, registry, true, .en);
}

pub fn helpCatalogCount(registry: SlashRegistry, query: []const u8, locale: i18n.Locale) usize {
    var count: usize = 0;
    for (std.meta.tags(SlashPresentationCategory)) |category| {
        count += helpCatalogCategoryCount(registry, query, category, locale);
    }
    return count;
}

pub fn helpCatalogCountForCategory(
    registry: SlashRegistry,
    category: ?SlashPresentationCategory,
    query: []const u8,
    locale: i18n.Locale,
) usize {
    return if (category) |value|
        helpCatalogCategoryCount(registry, query, value, locale)
    else
        helpCatalogCount(registry, query, locale);
}

pub fn helpCatalogCategoryCount(registry: SlashRegistry, query: []const u8, category: SlashPresentationCategory, locale: i18n.Locale) usize {
    var count: usize = 0;
    for (registry.commands) |spec| {
        if (spec.presentation_category != category or !helpCatalogSpecMatches(spec, query, locale)) continue;
        count += 1;
    }
    return count;
}

pub fn helpCatalogSpecAt(registry: SlashRegistry, query: []const u8, display_index: usize, locale: i18n.Locale) ?*const SlashSpec {
    var current: usize = 0;
    for (std.meta.tags(SlashPresentationCategory)) |category| {
        for (registry.commands) |*spec| {
            if (spec.presentation_category != category or !helpCatalogSpecMatches(spec.*, query, locale)) continue;
            if (current == display_index) return spec;
            current += 1;
        }
    }
    return null;
}

pub fn helpCatalogSpecAtForCategory(
    registry: SlashRegistry,
    category: ?SlashPresentationCategory,
    query: []const u8,
    display_index: usize,
    locale: i18n.Locale,
) ?*const SlashSpec {
    const value = category orelse return helpCatalogSpecAt(registry, query, display_index, locale);
    var current: usize = 0;
    for (registry.commands) |*spec| {
        if (spec.presentation_category != value or !helpCatalogSpecMatches(spec.*, query, locale)) continue;
        if (current == display_index) return spec;
        current += 1;
    }
    return null;
}

fn helpCatalogSpecMatches(spec: SlashSpec, query: []const u8, locale: i18n.Locale) bool {
    const help_entry = spec.help_entry_text(locale) orelse return false;
    const description = spec.description_text(locale) orelse return false;
    const category = spec.presentation_category orelse return false;
    const category_label = category.label_text(locale);

    var tokens = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (tokens.next()) |token| {
        if (containsIgnoreCase(spec.command, token) or
            containsIgnoreCase(help_entry, token) or
            containsIgnoreCase(description, token) or
            containsIgnoreCase(category_label, token))
        {
            continue;
        }
        for (spec.aliases) |alias| {
            if (containsIgnoreCase(alias, token)) break;
        } else return false;
    }
    return true;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
    }
    return false;
}

pub fn topLevelUsage(registry: TopLevelRegistry, kind: TopLevelKind) []const u8 {
    return topLevelSpec(registry, kind).usage;
}

pub fn topLevelToken(registry: TopLevelRegistry, kind: TopLevelKind) []const u8 {
    return topLevelSpec(registry, kind).token;
}

pub fn firstSlashCompletion(registry: SlashRegistry, prefix: []const u8) ?[]const u8 {
    if (prefix.len == 0 or prefix[0] != '/') return null;
    for (registry.commands) |spec| {
        if (spec.help_entry == null) continue;
        if (std.mem.startsWith(u8, spec.command, prefix) and spec.command.len > prefix.len) {
            return spec.command;
        }
        if (spec.show_aliases_in_completion) {
            for (spec.aliases) |alias| {
                if (std.mem.startsWith(u8, alias, prefix) and alias.len > prefix.len) {
                    return alias;
                }
            }
        }
    }
    return null;
}

const slash_completion_match_rank_count: usize = 3;

const SlashCompletionCommandMatch = struct {
    command: []const u8,
    rank: usize,
};

const SlashCompletionMatch = struct {
    spec: *const SlashSpec,
    command: []const u8,
};

fn completionCommandMatchRank(command: []const u8, prefix: []const u8) ?usize {
    if (std.mem.eql(u8, command, prefix)) return 0;
    if (std.mem.startsWith(u8, command, prefix)) return 1;
    if (prefix.len <= 1 or command.len <= 1) return null;
    if (std.mem.find(u8, command[1..], prefix[1..]) != null) return 2;
    return null;
}

fn bestCompletionCommandMatch(spec: SlashSpec, prefix: []const u8) ?SlashCompletionCommandMatch {
    var best: ?SlashCompletionCommandMatch = if (completionCommandMatchRank(spec.command, prefix)) |rank|
        .{ .command = spec.command, .rank = rank }
    else
        null;

    if (spec.show_aliases_in_completion) {
        for (spec.aliases) |alias| {
            const rank = completionCommandMatchRank(alias, prefix) orelse continue;
            if (best == null or rank < best.?.rank) {
                best = .{ .command = alias, .rank = rank };
            }
        }
    }
    return best;
}

pub fn matchedCompletionCommand(spec: SlashSpec, prefix: []const u8) ?[]const u8 {
    return (bestCompletionCommandMatch(spec, prefix) orelse return null).command;
}

fn nthSlashCommandCompletionMatch(registry: SlashRegistry, prefix: []const u8, n: usize) ?SlashCompletionMatch {
    var idx: usize = 0;
    for (0..slash_completion_match_rank_count) |rank| {
        for (registry.commands) |*spec| {
            if (spec.help_entry == null) continue;
            const match = bestCompletionCommandMatch(spec.*, prefix) orelse continue;
            if (match.rank != rank) continue;
            if (idx == n) {
                return .{
                    .spec = spec,
                    .command = match.command,
                };
            }
            idx += 1;
        }
    }
    return null;
}

pub fn slashCompletionPrefix(registry: SlashRegistry, input: []const u8) ?[]const u8 {
    const prefix = std.mem.trimStart(u8, input, " \t\r\n");
    if (prefix.len == 0 or prefix[0] != '/') return null;

    const command_end = std.mem.indexOfAny(u8, prefix, " \t\r\n") orelse return prefix;
    const spec = registry.lookup(prefix[0..command_end]) orelse return prefix;
    if (!spec.has_args) return null;
    return prefix;
}

pub fn slashCompletionCount(registry: SlashRegistry, prefix: []const u8) usize {
    if (allowlistArgCompletionPrefix(prefix)) |query| {
        return allowlistArgCompletionCount(query);
    }
    if (notificationsArgCompletionPrefix(prefix)) |query| {
        return notificationsArgCompletionCount(query);
    }
    if (permissionsArgCompletionPrefix(prefix)) |query| {
        return permissionsArgCompletionCount(query);
    }
    if (workspaceArgCompletionPrefix(prefix)) |query| {
        return workspaceArgCompletionCount(query);
    }
    if (prefix.len == 0 or prefix[0] != '/') return 0;
    var count: usize = 0;
    for (registry.commands) |spec| {
        if (spec.help_entry == null) continue;
        if (matchedCompletionCommand(spec, prefix) != null) count += 1;
    }
    return count;
}

pub fn nthSlashCompletion(registry: SlashRegistry, prefix: []const u8, n: usize) ?[]const u8 {
    if (allowlistArgCompletionPrefix(prefix)) |query| {
        return nthAllowlistArgCompletion(query, n);
    }
    if (notificationsArgCompletionPrefix(prefix)) |query| {
        return nthNotificationsArgCompletion(query, n);
    }
    if (permissionsArgCompletionPrefix(prefix)) |query| {
        return nthPermissionsArgCompletion(query, n);
    }
    if (workspaceArgCompletionPrefix(prefix)) |query| {
        return nthWorkspaceArgCompletion(query, n);
    }
    if (prefix.len == 0 or prefix[0] != '/') return null;
    return (nthSlashCommandCompletionMatch(registry, prefix, n) orelse return null).command;
}

/// Returns the byte offset where the argument portion begins for
/// known arg-completion commands. Returns 0 when
/// the prefix is not an arg-completion command.
pub fn argCompletionAnchor(prefix: []const u8) usize {
    if (notificationsArgCompletionPrefix(prefix) != null) return "/sound ".len;
    if (permissionsArgCompletionPrefix(prefix) != null) return "/permissions ".len;
    if (workspaceArgCompletionPrefix(prefix) != null) return "/workspace ".len;
    if (allowlistArgCompletionAnchor(prefix)) |anchor| return anchor;
    return 0;
}

/// Like `nthSlashCompletion` but returns the display label only.
/// For argument completions the command prefix is stripped so the bar
/// shows only the argument. For everything else the
/// full command string is returned unchanged.
pub fn nthSlashCompletionLabel(registry: SlashRegistry, prefix: []const u8, n: usize) ?[]const u8 {
    if (allowlistArgCompletionPrefix(prefix)) |query| {
        return nthAllowlistArgLabel(query, n);
    }
    if (notificationsArgCompletionPrefix(prefix)) |query| {
        return nthNotificationsArgLabel(query, n);
    }
    if (permissionsArgCompletionPrefix(prefix)) |query| {
        return nthPermissionsArgLabel(query, n);
    }
    if (workspaceArgCompletionPrefix(prefix)) |query| {
        return nthWorkspaceArgLabel(query, n);
    }
    return nthSlashCompletion(registry, prefix, n);
}

pub fn nthSlashCompletionDescription(registry: SlashRegistry, prefix: []const u8, n: usize, locale: i18n.Locale) ?[]const u8 {
    if (allowlistArgCompletionPrefix(prefix) != null) return null;
    if (notificationsArgCompletionPrefix(prefix) != null) return null;
    if (permissionsArgCompletionPrefix(prefix) != null) return null;
    if (workspaceArgCompletionPrefix(prefix) != null) return null;
    if (prefix.len == 0 or prefix[0] != '/') return null;
    return (nthSlashCommandCompletionMatch(registry, prefix, n) orelse return null).spec.description_text(locale);
}

pub fn nthSlashCompletionCategory(registry: SlashRegistry, prefix: []const u8, n: usize) ?SlashPresentationCategory {
    if (argCompletionAnchor(prefix) != 0) return null;
    if (prefix.len == 0 or prefix[0] != '/') return null;
    return (nthSlashCommandCompletionMatch(registry, prefix, n) orelse return null).spec.presentation_category;
}

pub fn slashCompletionHasArgs(registry: SlashRegistry, command: []const u8) bool {
    if (allowlistCompletionHasArgs(command)) return true;
    if (std.mem.eql(u8, command, "/workspace add") or
        std.mem.eql(u8, command, "/workspace remove")) return true;
    for (registry.commands) |spec| {
        if (std.mem.eql(u8, spec.command, command)) return spec.has_args;
        for (spec.aliases) |alias| {
            if (std.mem.eql(u8, alias, command)) return spec.has_args;
        }
    }
    return false;
}

fn allowlistCompletionHasArgs(command: []const u8) bool {
    const completions_with_more_args = [_][]const u8{
        "/allowlist add",
        "/allowlist remove",
        "/allowlist reset",
        "/allowlist view",
        "/allowlist local",
        "/allowlist user",
        "/allowlist local add",
        "/allowlist local remove",
        "/allowlist local reset",
        "/allowlist user add",
        "/allowlist user remove",
        "/allowlist user reset",
        "/allowlist add command",
        "/allowlist add tool",
        "/allowlist add url",
        "/allowlist add web-fetch-domain",
        "/allowlist remove command",
        "/allowlist remove tool",
        "/allowlist remove url",
        "/allowlist remove web-fetch-domain",
        "/allowlist local add command",
        "/allowlist local add tool",
        "/allowlist local add url",
        "/allowlist local add web-fetch-domain",
        "/allowlist local remove command",
        "/allowlist local remove tool",
        "/allowlist local remove url",
        "/allowlist local remove web-fetch-domain",
        "/allowlist user add command",
        "/allowlist user add tool",
        "/allowlist user add url",
        "/allowlist user add web-fetch-domain",
        "/allowlist user remove command",
        "/allowlist user remove tool",
        "/allowlist user remove url",
        "/allowlist user remove web-fetch-domain",
    };
    for (completions_with_more_args) |completion| {
        if (std.mem.eql(u8, command, completion)) return true;
    }
    return false;
}

const notifications_arg_completions = [_][]const u8{
    "/sound on",
    "/sound off",
    "/sound max",
};

const permissions_arg_completions = [_][]const u8{
    "/permissions ask",
    "/permissions auto",
    "/permissions remember",
    "/permissions revoke",
    "/permissions full-access",
    "/permissions reset",
};

const workspace_arg_completions = [_][]const u8{
    "/workspace list",
    "/workspace add",
    "/workspace remove",
    "/workspace clear",
};

const allowlist_action_completions = [_][]const u8{
    "/allowlist view",
    "/allowlist add",
    "/allowlist remove",
    "/allowlist reset",
    "/allowlist local",
    "/allowlist user",
};

const allowlist_view_completions = [_][]const u8{
    "/allowlist view effective",
    "/allowlist view local",
    "/allowlist view user",
};

const allowlist_scoped_action_suffixes = [_][]const u8{
    "add",
    "remove",
    "reset",
};

const allowlist_add_kind_completions = [_][]const u8{
    "/allowlist add command",
    "/allowlist add tool",
    "/allowlist add url",
    "/allowlist add web-fetch-domain",
};

const allowlist_remove_kind_completions = [_][]const u8{
    "/allowlist remove command",
    "/allowlist remove tool",
    "/allowlist remove url",
    "/allowlist remove web-fetch-domain",
};

const allowlist_reset_scope_completions = [_][]const u8{
    "/allowlist reset commands",
    "/allowlist reset tools",
    "/allowlist reset urls",
    "/allowlist reset web-fetch-domains",
    "/allowlist reset all",
};

const allowlist_add_tool_completions = [_][]const u8{
    "/allowlist add tool read_file",
    "/allowlist add tool write_file",
    "/allowlist add tool edit_file",
    "/allowlist add tool glob_files",
    "/allowlist add tool grep_files",
    "/allowlist add tool skill",
    "/allowlist add tool install_skill",
    "/allowlist add tool subagent",
};

const allowlist_remove_tool_completions = [_][]const u8{
    "/allowlist remove tool read_file",
    "/allowlist remove tool write_file",
    "/allowlist remove tool edit_file",
    "/allowlist remove tool glob_files",
    "/allowlist remove tool grep_files",
    "/allowlist remove tool skill",
    "/allowlist remove tool install_skill",
    "/allowlist remove tool subagent",
};

fn scopedAllowlistCompletions(
    comptime scope: []const u8,
    comptime source: anytype,
) [source.len][]const u8 {
    var result: [source.len][]const u8 = undefined;
    inline for (source, 0..) |completion, idx| {
        const suffix = if (std.mem.startsWith(u8, completion, "/allowlist "))
            completion["/allowlist ".len..]
        else
            completion;
        result[idx] = std.fmt.comptimePrint("/allowlist {s} {s}", .{ scope, suffix });
    }
    return result;
}

const allowlist_local_action_completions = scopedAllowlistCompletions("local", allowlist_scoped_action_suffixes);
const allowlist_user_action_completions = scopedAllowlistCompletions("user", allowlist_scoped_action_suffixes);
const allowlist_local_add_kind_completions = scopedAllowlistCompletions("local", allowlist_add_kind_completions);
const allowlist_user_add_kind_completions = scopedAllowlistCompletions("user", allowlist_add_kind_completions);
const allowlist_local_remove_kind_completions = scopedAllowlistCompletions("local", allowlist_remove_kind_completions);
const allowlist_user_remove_kind_completions = scopedAllowlistCompletions("user", allowlist_remove_kind_completions);
const allowlist_local_reset_scope_completions = scopedAllowlistCompletions("local", allowlist_reset_scope_completions);
const allowlist_user_reset_scope_completions = scopedAllowlistCompletions("user", allowlist_reset_scope_completions);
const allowlist_local_add_tool_completions = scopedAllowlistCompletions("local", allowlist_add_tool_completions);
const allowlist_user_add_tool_completions = scopedAllowlistCompletions("user", allowlist_add_tool_completions);
const allowlist_local_remove_tool_completions = scopedAllowlistCompletions("local", allowlist_remove_tool_completions);
const allowlist_user_remove_tool_completions = scopedAllowlistCompletions("user", allowlist_remove_tool_completions);

fn argCompletionPrefix(prefix: []const u8, command: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, prefix, command)) return null;
    if (prefix.len == command.len) return null;
    const boundary = prefix[command.len];
    if (boundary != ' ' and boundary != '\t') return null;
    return std.mem.trim(u8, prefix[command.len..], " \t");
}

fn rawArgCompletionPrefix(prefix: []const u8, command: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, prefix, command)) return null;
    if (prefix.len == command.len) return null;
    const boundary = prefix[command.len];
    if (boundary != ' ' and boundary != '\t') return null;
    return std.mem.trimStart(u8, prefix[command.len..], " \t");
}

pub fn allowlistArgCompletionPrefix(prefix: []const u8) ?[]const u8 {
    return rawArgCompletionPrefix(prefix, "/allowlist");
}

pub fn notificationsArgCompletionPrefix(prefix: []const u8) ?[]const u8 {
    return argCompletionPrefix(prefix, "/sound");
}

pub fn permissionsArgCompletionPrefix(prefix: []const u8) ?[]const u8 {
    return argCompletionPrefix(prefix, "/permissions");
}

pub fn workspaceArgCompletionPrefix(prefix: []const u8) ?[]const u8 {
    return argCompletionPrefix(prefix, "/workspace");
}

fn argCompletionCount(completions: []const []const u8, command_with_space_len: usize, query: []const u8) usize {
    var count: usize = 0;
    for (completions) |completion| {
        if (argCompletionMatches(completion, command_with_space_len, query)) count += 1;
    }
    return count;
}

fn notificationsArgCompletionCount(query: []const u8) usize {
    return argCompletionCount(&notifications_arg_completions, "/sound ".len, query);
}

fn permissionsArgCompletionCount(query: []const u8) usize {
    return argCompletionCount(&permissions_arg_completions, "/permissions ".len, query);
}

fn workspaceArgCompletionCount(query: []const u8) usize {
    return argCompletionCount(&workspace_arg_completions, "/workspace ".len, query);
}

fn allowlistArgCompletionCount(query: []const u8) usize {
    const state = allowlistArgCompletionState(query);
    return argCompletionCount(state.completions, state.label_offset, state.query);
}

fn nthArgCompletion(completions: []const []const u8, command_with_space_len: usize, query: []const u8, n: usize) ?[]const u8 {
    var idx: usize = 0;
    for (completions) |completion| {
        if (!argCompletionMatches(completion, command_with_space_len, query)) continue;
        if (idx == n) return completion;
        idx += 1;
    }
    return null;
}

fn nthNotificationsArgCompletion(query: []const u8, n: usize) ?[]const u8 {
    return nthArgCompletion(&notifications_arg_completions, "/sound ".len, query, n);
}

fn nthNotificationsArgLabel(query: []const u8, n: usize) ?[]const u8 {
    const full = nthNotificationsArgCompletion(query, n) orelse return null;
    return full["/sound ".len..];
}

fn nthPermissionsArgCompletion(query: []const u8, n: usize) ?[]const u8 {
    return nthArgCompletion(&permissions_arg_completions, "/permissions ".len, query, n);
}

fn nthPermissionsArgLabel(query: []const u8, n: usize) ?[]const u8 {
    const full = nthPermissionsArgCompletion(query, n) orelse return null;
    return full["/permissions ".len..];
}

fn nthWorkspaceArgCompletion(query: []const u8, n: usize) ?[]const u8 {
    return nthArgCompletion(&workspace_arg_completions, "/workspace ".len, query, n);
}

fn nthWorkspaceArgLabel(query: []const u8, n: usize) ?[]const u8 {
    const full = nthWorkspaceArgCompletion(query, n) orelse return null;
    return full["/workspace ".len..];
}

fn nthAllowlistArgCompletion(query: []const u8, n: usize) ?[]const u8 {
    const state = allowlistArgCompletionState(query);
    return nthArgCompletion(state.completions, state.label_offset, state.query, n);
}

fn nthAllowlistArgLabel(query: []const u8, n: usize) ?[]const u8 {
    const state = allowlistArgCompletionState(query);
    const full = nthArgCompletion(state.completions, state.label_offset, state.query, n) orelse return null;
    return full[state.label_offset..];
}

fn argCompletionMatches(completion: []const u8, command_with_space_len: usize, query: []const u8) bool {
    const arg = completion[command_with_space_len..];
    return query.len == 0 or std.ascii.startsWithIgnoreCase(arg, query);
}

const AllowlistArgCompletionState = struct {
    completions: []const []const u8,
    label_offset: usize,
    query: []const u8,
};

fn allowlistArgCompletionState(query: []const u8) AllowlistArgCompletionState {
    const split = splitAllowlistArgQuery(query);
    if (split.has_rest) {
        if (std.ascii.eqlIgnoreCase(split.word, "view")) {
            return .{
                .completions = &allowlist_view_completions,
                .label_offset = "/allowlist view ".len,
                .query = split.rest,
            };
        }
        if (std.ascii.eqlIgnoreCase(split.word, "local")) {
            return scopedAllowlistArgCompletionState(.local, split.rest);
        }
        if (std.ascii.eqlIgnoreCase(split.word, "user")) {
            return scopedAllowlistArgCompletionState(.user, split.rest);
        }
        if (std.ascii.eqlIgnoreCase(split.word, "add")) {
            if (allowlistToolArgQuery(split.rest)) |tool_query| {
                return .{
                    .completions = &allowlist_add_tool_completions,
                    .label_offset = "/allowlist add tool ".len,
                    .query = tool_query,
                };
            }
            return .{
                .completions = &allowlist_add_kind_completions,
                .label_offset = "/allowlist add ".len,
                .query = split.rest,
            };
        }
        if (std.ascii.eqlIgnoreCase(split.word, "remove")) {
            if (allowlistToolArgQuery(split.rest)) |tool_query| {
                return .{
                    .completions = &allowlist_remove_tool_completions,
                    .label_offset = "/allowlist remove tool ".len,
                    .query = tool_query,
                };
            }
            return .{
                .completions = &allowlist_remove_kind_completions,
                .label_offset = "/allowlist remove ".len,
                .query = split.rest,
            };
        }
        if (std.ascii.eqlIgnoreCase(split.word, "reset")) {
            return .{
                .completions = &allowlist_reset_scope_completions,
                .label_offset = "/allowlist reset ".len,
                .query = split.rest,
            };
        }
        return .{ .completions = &.{}, .label_offset = "/allowlist ".len, .query = "" };
    }

    return .{
        .completions = &allowlist_action_completions,
        .label_offset = "/allowlist ".len,
        .query = split.word,
    };
}

const AllowlistCompletionScope = enum {
    local,
    user,
};

fn scopedAllowlistArgCompletionState(
    scope: AllowlistCompletionScope,
    query: []const u8,
) AllowlistArgCompletionState {
    const scope_label = @tagName(scope);
    const split = splitAllowlistArgQuery(query);
    if (!split.has_rest) {
        return switch (scope) {
            .local => .{
                .completions = &allowlist_local_action_completions,
                .label_offset = "/allowlist local ".len,
                .query = split.word,
            },
            .user => .{
                .completions = &allowlist_user_action_completions,
                .label_offset = "/allowlist user ".len,
                .query = split.word,
            },
        };
    }

    if (std.ascii.eqlIgnoreCase(split.word, "add")) {
        if (allowlistToolArgQuery(split.rest)) |tool_query| {
            return switch (scope) {
                .local => .{
                    .completions = &allowlist_local_add_tool_completions,
                    .label_offset = "/allowlist local add tool ".len,
                    .query = tool_query,
                },
                .user => .{
                    .completions = &allowlist_user_add_tool_completions,
                    .label_offset = "/allowlist user add tool ".len,
                    .query = tool_query,
                },
            };
        }
        return switch (scope) {
            .local => .{
                .completions = &allowlist_local_add_kind_completions,
                .label_offset = "/allowlist local add ".len,
                .query = split.rest,
            },
            .user => .{
                .completions = &allowlist_user_add_kind_completions,
                .label_offset = "/allowlist user add ".len,
                .query = split.rest,
            },
        };
    }
    if (std.ascii.eqlIgnoreCase(split.word, "remove")) {
        if (allowlistToolArgQuery(split.rest)) |tool_query| {
            return switch (scope) {
                .local => .{
                    .completions = &allowlist_local_remove_tool_completions,
                    .label_offset = "/allowlist local remove tool ".len,
                    .query = tool_query,
                },
                .user => .{
                    .completions = &allowlist_user_remove_tool_completions,
                    .label_offset = "/allowlist user remove tool ".len,
                    .query = tool_query,
                },
            };
        }
        return switch (scope) {
            .local => .{
                .completions = &allowlist_local_remove_kind_completions,
                .label_offset = "/allowlist local remove ".len,
                .query = split.rest,
            },
            .user => .{
                .completions = &allowlist_user_remove_kind_completions,
                .label_offset = "/allowlist user remove ".len,
                .query = split.rest,
            },
        };
    }
    if (std.ascii.eqlIgnoreCase(split.word, "reset")) {
        return switch (scope) {
            .local => .{
                .completions = &allowlist_local_reset_scope_completions,
                .label_offset = "/allowlist local reset ".len,
                .query = split.rest,
            },
            .user => .{
                .completions = &allowlist_user_reset_scope_completions,
                .label_offset = "/allowlist user reset ".len,
                .query = split.rest,
            },
        };
    }
    return .{
        .completions = &.{},
        .label_offset = "/allowlist ".len + scope_label.len + 1,
        .query = "",
    };
}

fn allowlistArgCompletionAnchor(prefix: []const u8) ?usize {
    const query = allowlistArgCompletionPrefix(prefix) orelse return null;
    const split = splitAllowlistArgQuery(query);
    if (!split.has_rest) return "/allowlist ".len;
    if (std.ascii.eqlIgnoreCase(split.word, "view")) return "/allowlist view ".len;
    if (std.ascii.eqlIgnoreCase(split.word, "local")) {
        return scopedAllowlistArgCompletionAnchor(.local, split.rest);
    }
    if (std.ascii.eqlIgnoreCase(split.word, "user")) {
        return scopedAllowlistArgCompletionAnchor(.user, split.rest);
    }
    if (std.ascii.eqlIgnoreCase(split.word, "add")) {
        if (allowlistToolArgQuery(split.rest) != null) return "/allowlist add tool ".len;
        return "/allowlist add ".len;
    }
    if (std.ascii.eqlIgnoreCase(split.word, "remove")) {
        if (allowlistToolArgQuery(split.rest) != null) return "/allowlist remove tool ".len;
        return "/allowlist remove ".len;
    }
    if (std.ascii.eqlIgnoreCase(split.word, "reset")) return "/allowlist reset ".len;
    return "/allowlist ".len;
}

fn scopedAllowlistArgCompletionAnchor(
    scope: AllowlistCompletionScope,
    query: []const u8,
) usize {
    const split = splitAllowlistArgQuery(query);
    const base = switch (scope) {
        .local => "/allowlist local ",
        .user => "/allowlist user ",
    };
    if (!split.has_rest) return base.len;
    if (std.ascii.eqlIgnoreCase(split.word, "add")) {
        if (allowlistToolArgQuery(split.rest) != null) return base.len + "add tool ".len;
        return base.len + "add ".len;
    }
    if (std.ascii.eqlIgnoreCase(split.word, "remove")) {
        if (allowlistToolArgQuery(split.rest) != null) return base.len + "remove tool ".len;
        return base.len + "remove ".len;
    }
    if (std.ascii.eqlIgnoreCase(split.word, "reset")) return base.len + "reset ".len;
    return base.len;
}

fn allowlistToolArgQuery(query: []const u8) ?[]const u8 {
    const split = splitAllowlistArgQuery(query);
    if (!split.has_rest) return null;
    if (!std.ascii.eqlIgnoreCase(split.word, "tool")) return null;
    return split.rest;
}

const AllowlistArgQuery = struct {
    word: []const u8,
    rest: []const u8,
    has_rest: bool,
};

fn splitAllowlistArgQuery(query: []const u8) AllowlistArgQuery {
    const trimmed_start = std.mem.trimStart(u8, query, " \t");
    for (trimmed_start, 0..) |c, idx| {
        if (c == ' ' or c == '\t') {
            return .{
                .word = trimmed_start[0..idx],
                .rest = std.mem.trimStart(u8, trimmed_start[idx + 1 ..], " \t"),
                .has_rest = true,
            };
        }
    }
    return .{ .word = trimmed_start, .rest = "", .has_rest = false };
}

fn renderSlashEntries(alloc: Allocator, registry: SlashRegistry, welcome_only: bool, locale: i18n.Locale) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    var first = true;
    for (registry.commands) |spec| {
        if (welcome_only) {
            if (!spec.show_in_welcome) continue;
            if (!first) try out.writer.writeAll("  ");
            first = false;
            try out.writer.writeAll(spec.command);
            continue;
        }

        const entry = spec.help_entry_text(locale) orelse continue;
        if (!first) try out.writer.writeByte(' ');
        first = false;
        try out.writer.writeAll(entry);
    }

    return try out.toOwnedSlice();
}

fn topLevelSpec(registry: TopLevelRegistry, kind: TopLevelKind) TopLevelSpec {
    for (registry.specs) |spec| {
        if (spec.kind == kind) return spec;
    }
    unreachable;
}

fn slashSpecPtr(registry: SlashRegistry, kind: SlashKind) *const SlashSpec {
    for (registry.commands) |*spec| {
        if (spec.kind == kind) return spec;
    }
    unreachable;
}

fn matchesCommandToken(input: []const u8, primary: []const u8, aliases: []const []const u8) bool {
    if (std.mem.eql(u8, input, primary)) return true;
    for (aliases) |alias| {
        if (std.mem.eql(u8, input, alias)) return true;
    }

    if (input.len == 0) return false;
    const last = input[input.len - 1];
    if (last != ' ' and last != '\t') return false;

    const trimmed = std.mem.trimEnd(u8, input, " \t");
    if (std.mem.eql(u8, trimmed, primary)) return true;
    for (aliases) |alias| {
        if (std.mem.eql(u8, trimmed, alias)) return true;
    }
    return false;
}

fn normalizedTopLevelHelpWidth(columns: usize) usize {
    return if (columns == 0) top_level_help_default_width else columns;
}

/// Rows below this many description cells stack the description under its name.
const min_description_cells: usize = 20;
/// Nested detail indent: stacked descriptions, example explanations, keys.
const stacked_indent = "    ";

fn helpEntryHidden(registry: TopLevelRegistry, entry: TopLevelHelpEntry) bool {
    const kind = entry.kind orelse return false;
    return topLevelSpec(registry, kind).hidden_from_top_level_help;
}

fn writeFlagRows(writer: *std.Io.Writer, flags: []const TopLevelFlag, columns: usize, style: HelpStyle, locale: i18n.Locale) !void {
    var column: usize = 0;
    for (flags) |flag| column = @max(column, display_width.visibleWidth(flag.usage));
    for (flags) |flag| try writeColumnRow(writer, flag.usage, column, flag.description_text(locale), columns, style);
}

/// Keys share one description column across every group so the section reads
/// as a single table; each group title sits at the row indent, its keys nested.
fn writeKeyGroups(writer: *std.Io.Writer, groups: []const TopLevelKeyGroup, columns: usize, style: HelpStyle, locale: i18n.Locale) !void {
    var column: usize = 0;
    for (groups) |group| for (group.keys) |key| {
        column = @max(column, display_width.visibleWidth(key.usage));
    };
    for (groups, 0..) |group, index| {
        if (index > 0) try writer.writeByte('\n');
        try writer.writeAll("  ");
        try writeWrapped(writer, group.title_text(locale), 2, 2, columns, style, .plain);
        for (group.keys) |key| try writeIndentedColumnRow(writer, stacked_indent.len, key.usage, column, key.description_text(locale), columns, style);
    }
}

fn writeColumnRow(writer: *std.Io.Writer, name: []const u8, column: usize, description: []const u8, columns: usize, style: HelpStyle) !void {
    return writeIndentedColumnRow(writer, 2, name, column, description, columns, style);
}

/// One `name  description` row. The description column is measured in
/// display cells and wrapped rows hang under it; when too few cells remain,
/// the description moves below the name instead of shrinking to a sliver.
fn writeIndentedColumnRow(writer: *std.Io.Writer, indent: usize, name: []const u8, column: usize, description: []const u8, columns: usize, style: HelpStyle) !void {
    const description_col = indent + column + 2;
    try writer.splatByteAll(' ', indent);
    try writer.writeAll(name);
    if (columns < description_col + min_description_cells) {
        try writer.writeByte('\n');
        const nested = indent + 2;
        try writer.splatByteAll(' ', nested);
        return writeWrapped(writer, description, nested, nested, columns, style, .plain);
    }
    try writer.splatByteAll(' ', description_col - indent - display_width.visibleWidth(name));
    try writeWrapped(writer, description, description_col, description_col, columns, style, .plain);
}

/// Writes `text` from cell `first_col` of the current row and wraps it at
/// `columns` with `line_break.fit`: between words and around East Asian wide
/// characters, honoring kinsoku. Continuation rows start at `hanging`.
fn writeWrapped(writer: *std.Io.Writer, text: []const u8, first_col: usize, hanging: usize, columns: usize, style: HelpStyle, role: HelpRole) !void {
    var rest = text;
    var col = first_col;
    while (true) {
        var row = line_break.fit(rest, if (columns > col) columns - col else 1);
        if (row.next == 0 and rest.len > 0) {
            // Not even one display unit fits; emit it rather than loop.
            const unit = display_width.displayUnitAt(rest, 0);
            row = .{ .end = unit.byte_len, .next = unit.byte_len, .cells = unit.cell_width };
        }
        try writeStyled(writer, style, role, rest[0..row.end]);
        try writer.writeByte('\n');
        rest = rest[row.next..];
        if (rest.len == 0) return;
        try writer.splatByteAll(' ', hanging);
        col = hanging;
    }
}

/// One usage alternative as `  reirin <args>`.
fn writeUsageAlternative(writer: *std.Io.Writer, alternative: []const u8, columns: usize) !void {
    try writer.writeAll("  ");
    try writeUsageTokens(writer, alternative, 2, columns);
}

/// Writes `reirin <args>` from cell `lead`. Arguments wrap between bracket
/// groups only, so `[--resume <last|id>]` never splits across rows; wrapped
/// rows hang under the first argument.
fn writeUsageTokens(writer: *std.Io.Writer, alternative: []const u8, lead: usize, columns: usize) !void {
    try writer.writeAll("reirin ");
    const hanging = lead + "reirin ".len;
    var col = hanging;
    var index: usize = 0;
    var first = true;
    while (nextUsageToken(alternative, &index)) |token| {
        const cells = display_width.visibleWidth(token);
        if (!first and col + 1 + cells > columns) {
            try writer.writeByte('\n');
            try writer.splatByteAll(' ', hanging);
            col = hanging;
        } else if (!first) {
            try writer.writeByte(' ');
            col += 1;
        }
        try writer.writeAll(token);
        col += cells;
        first = false;
    }
    try writer.writeByte('\n');
}

fn nextUsageToken(text: []const u8, index: *usize) ?[]const u8 {
    var i = index.*;
    while (i < text.len and text[i] == ' ') i += 1;
    if (i >= text.len) return null;
    const start = i;
    var depth: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '[', '<', '(' => depth += 1,
            ']', '>', ')' => depth -|= 1,
            ' ' => if (depth == 0) break,
            else => {},
        }
    }
    index.* = i;
    return text[start..i];
}

/// Splits a spec usage on top-level ` | ` separators; a `|` inside brackets
/// or angle brackets is a choice within one alternative.
const UsageAlternatives = struct {
    usage: []const u8,
    index: usize = 0,

    fn next(self: *UsageAlternatives) ?[]const u8 {
        if (self.index >= self.usage.len) return null;
        const start = self.index;
        var depth: usize = 0;
        var i = start;
        while (i < self.usage.len) : (i += 1) {
            switch (self.usage[i]) {
                '[', '<', '(' => depth += 1,
                ']', '>', ')' => depth -|= 1,
                '|' => if (depth == 0 and i > start and i + 1 < self.usage.len and self.usage[i - 1] == ' ' and self.usage[i + 1] == ' ') {
                    self.index = i + 2;
                    return self.usage[start .. i - 1];
                },
                else => {},
            }
        }
        self.index = self.usage.len;
        return self.usage[start..];
    }
};

/// Detail rows that open with spaces are preformatted `name  description`
/// tables; their wrapped rows hang under the description.
fn hangingIndent(row: []const u8) usize {
    var i: usize = 0;
    while (i < row.len and row[i] == ' ') i += 1;
    while (i < row.len and row[i] != ' ') i += 1;
    while (i < row.len and row[i] == ' ') i += 1;
    return if (i >= row.len) 0 else display_width.visibleWidth(row[0..i]);
}

fn writeSectionHeading(writer: *std.Io.Writer, style: HelpStyle, heading: []const u8) !void {
    try writer.writeByte('\n');
    try writeStyled(writer, style, .heading, heading);
    try writer.writeByte('\n');
}

fn writeStyled(writer: *std.Io.Writer, style: HelpStyle, role: HelpRole, text: []const u8) !void {
    try writeStyleStart(writer, style, role);
    try writer.writeAll(text);
    try writeStyleEnd(writer, style, role);
}

fn writeStyleStart(writer: *std.Io.Writer, style: HelpStyle, role: HelpRole) !void {
    try writer.writeAll(styleStart(style, role));
}

fn writeStyleEnd(writer: *std.Io.Writer, style: HelpStyle, role: HelpRole) !void {
    if (styleStart(style, role).len > 0) try writer.writeAll("\x1b[0m");
}

/// Help prints before any theme is resolved (the cold-start path never
/// queries the terminal), so it uses attributes that read on any background:
/// bold for primary emphasis and faint for tertiary text, no palette colors.
fn styleStart(style: HelpStyle, role: HelpRole) []const u8 {
    if (style == .plain) return "";
    return switch (role) {
        .brand, .heading => "\x1b[1m",
        .plain => "",
        .muted => "\x1b[2m",
    };
}

pub fn testSlashRegistry() SlashRegistry {
    const builtin_commands = @import("../../builtins/commands.zig");
    return builtin_commands.slash_registry;
}

test "slash prefix matcher recognizes aliases only at command boundaries" {
    const cases = [_]struct { input: []const u8, kind: SlashKind, expected: ?[]const u8 }{
        .{ .input = "/image screenshot.png", .kind = .image, .expected = "/image" },
        .{ .input = "/img screenshot.png", .kind = .image, .expected = "/img" },
        .{ .input = "/image\tshot.png", .kind = .image, .expected = "/image" },
        .{ .input = "/image\nshot.png", .kind = .image, .expected = null },
        .{ .input = "/images", .kind = .image, .expected = null },
    };
    for (cases) |case| {
        const actual = matchedSlashPrefix(testSlashRegistry(), case.input, case.kind);
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, actual.?);
        } else {
            try std.testing.expect(actual == null);
        }
    }
}

test "slash completion ranks exact prefix and substring command matches" {
    const specs = [_]SlashSpec{
        .{ .kind = .rename_session, .command = "/rename", .help_entry = "/rename <title>", .completion_description = "rename session", .presentation_category = .session },
        .{ .kind = .model, .command = "/model", .help_entry = "/model <id>", .completion_description = "choose model", .presentation_category = .model },
    };
    const registry = SlashRegistry{ .commands = specs[0..] };

    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(registry, "/model"));
    try std.testing.expectEqualStrings("/model", nthSlashCompletion(registry, "/model", 0).?);

    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(registry, "/mo"));
    try std.testing.expectEqualStrings("/model", nthSlashCompletion(registry, "/mo", 0).?);

    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(registry, "/name"));
    try std.testing.expectEqualStrings("/rename", nthSlashCompletion(registry, "/name", 0).?);

    try std.testing.expectEqual(@as(usize, 0), slashCompletionCount(registry, "/missing"));
    try std.testing.expect(nthSlashCompletion(registry, "/missing", 0) == null);
}

test "help catalog searches aliases without case sensitivity" {
    const registry = testSlashRegistry();
    try std.testing.expectEqual(@as(usize, 1), helpCatalogCount(registry, "/IMG", .en));
    try std.testing.expectEqualStrings("/image", helpCatalogSpecAt(registry, "/IMG", 0, .en).?.command);
}

test "slash completion prefix preserves argument queries and yields to submission" {
    const registry = testSlashRegistry();
    const cases = [_]struct { input: []const u8, expected: ?[]const u8 }{
        .{ .input = "\n   /he", .expected = "/he" },
        .{ .input = "/resume-helper", .expected = "/resume-helper" },
        .{ .input = "/not-a-command ", .expected = "/not-a-command " },
        .{ .input = "/resume", .expected = "/resume" },
        .{ .input = "/resume ", .expected = null },
        .{ .input = "\n\t/resume\nignored", .expected = null },
    };
    for (cases) |case| {
        const actual = slashCompletionPrefix(registry, case.input);
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, actual.?);
        } else {
            try std.testing.expect(actual == null);
        }
    }
}

test "slash completions include allowlist staged arguments" {
    try std.testing.expectEqual(@as(usize, 2), slashCompletionCount(testSlashRegistry(), "/allowlist re"));
    try std.testing.expectEqualStrings("/allowlist remove", nthSlashCompletion(testSlashRegistry(), "/allowlist re", 0).?);
    try std.testing.expectEqualStrings("/allowlist reset", nthSlashCompletion(testSlashRegistry(), "/allowlist re", 1).?);
    try std.testing.expectEqual(@as(usize, 0), slashCompletionCount(testSlashRegistry(), "/allowlist nope "));

    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/allowlist add u"));
    try std.testing.expectEqualStrings("/allowlist add url", nthSlashCompletion(testSlashRegistry(), "/allowlist add u", 0).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/allowlist add tool write"));
    try std.testing.expectEqualStrings("/allowlist add tool write_file", nthSlashCompletion(testSlashRegistry(), "/allowlist add tool write", 0).?);
    try std.testing.expectEqualStrings("write_file", nthSlashCompletionLabel(testSlashRegistry(), "/allowlist add tool write", 0).?);

    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/allowlist remove tool skill"));
    try std.testing.expectEqualStrings("/allowlist remove tool skill", nthSlashCompletion(testSlashRegistry(), "/allowlist remove tool skill", 0).?);

    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/allowlist reset c"));
    try std.testing.expectEqualStrings("/allowlist reset commands", nthSlashCompletion(testSlashRegistry(), "/allowlist reset c", 0).?);

    try std.testing.expectEqualStrings("/allowlist user add", nthSlashCompletion(testSlashRegistry(), "/allowlist user ", 0).?);
    try std.testing.expectEqualStrings("/allowlist user add command", nthSlashCompletion(testSlashRegistry(), "/allowlist user add ", 0).?);
    try std.testing.expectEqualStrings("/allowlist user add tool read_file", nthSlashCompletion(testSlashRegistry(), "/allowlist user add tool ", 0).?);
    try std.testing.expectEqualStrings("/allowlist local reset all", nthSlashCompletion(testSlashRegistry(), "/allowlist local reset ", 4).?);
}

test "slash completion matches incomplete prefixes, filters argument prefixes, and ranks aliases" {
    try std.testing.expectEqualStrings("/help", firstSlashCompletion(testSlashRegistry(), "/he").?);
    try std.testing.expect(firstSlashCompletion(testSlashRegistry(), "/help") == null);
    try std.testing.expect(firstSlashCompletion(testSlashRegistry(), "hello") == null);
    try std.testing.expect(firstSlashCompletion(testSlashRegistry(), "") == null);
    try std.testing.expectEqual(@as(usize, 2), slashCompletionCount(testSlashRegistry(), "/permissions a"));
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/permissions as"));
    try std.testing.expectEqualStrings("/permissions ask", nthSlashCompletion(testSlashRegistry(), "/permissions as", 0).?);
    try std.testing.expectEqual(@as(usize, 0), slashCompletionCount(testSlashRegistry(), "/permissions x"));
    try std.testing.expect(firstSlashCompletion(testSlashRegistry(), "/ba") == null);
    try std.testing.expectEqual(@as(usize, 4), slashCompletionCount(testSlashRegistry(), "/co"));
    try std.testing.expectEqualStrings("/cost", nthSlashCompletion(testSlashRegistry(), "/co", 0).?);
    try std.testing.expectEqualStrings("/copy", nthSlashCompletion(testSlashRegistry(), "/co", 1).?);
    try std.testing.expectEqualStrings("/compact", nthSlashCompletion(testSlashRegistry(), "/co", 2).?);
    try std.testing.expectEqualStrings("/computer", nthSlashCompletion(testSlashRegistry(), "/co", 3).?);
}

fn testTopLevelRegistry(locale: i18n.Locale) TopLevelRegistry {
    var registry = @import("../../builtins/commands.zig").top_level_registry;
    registry.locale = locale;
    return registry;
}

test "top-level help CJK descriptions wrap at boundaries and align by display cells at 60 columns" {
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        const help = try renderTopLevelHelp(std.testing.allocator, testTopLevelRegistry(locale), 60, "v");
        defer std.testing.allocator.free(help);
        // Every description in one section starts at the same cell, measured
        // after the row's name, whatever the script of the description.
        var section_column: ?usize = null;
        var rows = std.mem.splitScalar(u8, help, '\n');
        while (rows.next()) |row| {
            try std.testing.expect(display_width.visibleWidth(row) <= 60);
            if (row.len == 0 or row[0] != ' ') {
                section_column = null;
                continue;
            }
            if (!std.mem.startsWith(u8, row, "  --") and !std.mem.startsWith(u8, row, "  -c") and !std.mem.startsWith(u8, row, "  -r") and !std.mem.startsWith(u8, row, "  -h") and !std.mem.startsWith(u8, row, "  -v")) continue;
            const gap = std.mem.find(u8, row[2..], "  ") orelse continue;
            var start = 2 + gap;
            while (start < row.len and row[start] == ' ') start += 1;
            const column = display_width.visibleWidth(row[0..start]);
            if (section_column) |expected| try std.testing.expectEqual(expected, column) else section_column = column;
            // Continuation rows hang under the description column.
            const next = rows.peek() orelse continue;
            if (next.len > column and std.mem.startsWith(u8, next, "  ") and next[2] == ' ') {
                try std.testing.expectEqual(column, next.len - std.mem.trimStart(u8, next, " ").len);
            }
        }
        // A Latin token never splits mid-word and a wide character never splits.
        try std.testing.expect(std.mem.find(u8, help, "settin\n") == null);
        try std.testing.expect(std.mem.find(u8, help, "stoi\n") == null);
        try std.testing.expect(std.unicode.utf8ValidateSlice(help));
    }
}

test "usage error puts each alternative on its own row within 80 cells" {
    const registry = testTopLevelRegistry(.en);
    var buffer: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try writeUsageError(&out, .en, "resume", topLevelUsage(registry, .@"resume"), 80);
    const text = out.buffered();
    var alternatives = UsageAlternatives{ .usage = topLevelUsage(registry, .@"resume") };
    var count: usize = 0;
    while (alternatives.next()) |alternative| {
        count += 1;
        try std.testing.expect(std.mem.find(u8, alternative, " | ") == null);
        const row = try std.fmt.allocPrint(std.testing.allocator, "reirin {s}\n", .{alternative});
        defer std.testing.allocator.free(row);
        try std.testing.expect(std.mem.find(u8, text, row) != null);
    }
    try std.testing.expectEqual(@as(usize, 7), count);
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| try std.testing.expect(display_width.visibleWidth(row) <= 80);

    // The ask usage is one alternative wider than 80 cells; it wraps between
    // bracket groups and never inside one.
    out = .fixed(&buffer);
    try writeUsageError(&out, .en, "ask", topLevelUsage(registry, .ask), 80);
    rows = std.mem.splitScalar(u8, out.buffered(), '\n');
    while (rows.next()) |row| {
        try std.testing.expect(display_width.visibleWidth(row) <= 80);
        var depth: isize = 0;
        for (row) |byte| switch (byte) {
            '[' => depth += 1,
            ']' => depth -= 1,
            else => {},
        };
        try std.testing.expectEqual(@as(isize, 0), depth);
    }
}

test "top-level help at very narrow widths fits the fast-path buffer" {
    const fast_buffer_bytes = @import("../../builtins/commands.zig").top_level_help_fast_buffer_bytes;
    for ([_]usize{ 1, 10, 20, 40 }) |columns| {
        for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
            for ([_]HelpStyle{ .plain, .ansi }) |style| {
                // The fast path renders into this fixed buffer; running out is
                // a failed `reirin help`, so it must hold every width.
                var buffer: [fast_buffer_bytes]u8 = undefined;
                var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
                const help = try renderTopLevelHelpWithStyle(fixed.allocator(), testTopLevelRegistry(locale), columns, "0123456789ab", style);
                try std.testing.expect(help.len > 0);
            }
        }
    }
}
