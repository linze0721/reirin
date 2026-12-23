const std = @import("std");
const model_capabilities = @import("model_capabilities.zig");
const types = @import("../shared/types.zig");
const output_style = @import("output_style.zig");
const compaction_strategy = @import("compaction_strategy.zig");
const snapcompact_overflow = @import("snapcompact_overflow.zig");
const tool_call_mode = @import("tool_call_mode.zig");
const code_language = @import("code_language.zig");
const ComputerNativeTools = @import("computer_native_tools.zig").ComputerNativeTools;
const MotionLevel = @import("motion_level.zig").MotionLevel;
const i18n = @import("../i18n/i18n.zig");
const messages = i18n.settings;
const config_messages = i18n.config;
const localized_text = @import("../i18n/localized_text.zig");
const project_settings = @import("project_settings.zig");
const agent_steps = @import("agent_steps.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");

pub const Category = enum {
    all,
    interface,
    agent,
    advanced,
    /// Committed `.reirin.json` defaults; listed only while a project view is loaded.
    project,

    pub fn label(self: Category, locale: i18n.Locale) []const u8 {
        return switch (self) {
            .all => messages.text(locale, .category_all),
            .interface => messages.text(locale, .category_interface),
            .agent => messages.text(locale, .category_agent),
            .advanced => messages.text(locale, .category_advanced),
            .project => messages.text(locale, .category_project),
        };
    }
};

pub const category_count = std.meta.fields(Category).len;

pub const SettingId = enum {
    animations,
    theme,
    telemetry_content,
    progress_tracker,
    prompt_correction,
    file_snapshots,
    model,
    review_model,
    effort,
    reply_style,
    language,
    compaction,
    auto_compaction,
    compaction_trigger_k,
    snapcompact_overflow,
    tool_call_mode,
    computer_use,
    computer_virtual_desktop,
    computer_native_tools,
    code_language,
    code_llm_model,
    speculation,
    fast_mode,
    permission_mode,
    sound_level,
    update_check,
    prompt_history,
    daemon_autostart,
    max_agent_steps,
    max_tool_result_bytes,
    project_context,
};

pub const Spec = struct {
    id: SettingId,
    category: Category,
    label: []const u8,
    description: []const u8,
    /// Row this setting is indented under; it only takes effect while
    /// `childrenActive(snapshot, parent)` holds. See the table above `specs`.
    parent: ?SettingId = null,
};

pub const Snapshot = struct {
    model: []const u8 = "",
    /// Saved Review model id; null uses the default chain.
    review_model: ?[]const u8 = null,
    /// Model the default chain resolves to: the provider reviewer or the session model.
    review_model_default: []const u8 = "",
    /// Host-rendered Review model row text, for daemon clients that lack the
    /// provider reviewer and bare-id provider behind `reviewModelDisplay`.
    review_model_display: ?[]const u8 = null,
    /// Effective live motion level; unset settings resolve to `full`.
    animations: MotionLevel = .full,
    theme: []const u8 = "auto",
    /// Active provider a bare `review_model` id resolves on; empty when the
    /// id names its provider.
    review_model_provider: []const u8 = "",
    effort: []const u8 = "default",
    reply_style: output_style.Style = .result_first,
    language: i18n.Language = .auto,
    /// Presentation locale for translated rows and menu chrome.
    locale: i18n.Locale = .en,
    compaction: compaction_strategy.Strategy = .summary,
    auto_compaction: bool = true,
    /// Borrowed presentation value: `default` or an integer followed by `k`.
    compaction_trigger_k: []const u8 = "default",
    snapcompact_overflow: snapcompact_overflow.Policy = .summarize,
    tool_call_mode: tool_call_mode.Mode = .native,
    computer_use: bool = false,
    computer_virtual_desktop: bool = false,
    computer_native_tools: ComputerNativeTools = .off,
    code_language: code_language.Language = .javascript,
    /// Effective profile override; null follows the active session model.
    code_llm_model: ?[]const u8 = null,
    code_llm_model_provider: []const u8 = "",
    speculation: bool = true,
    reasoning_efforts: model_capabilities.ReasoningEffortOptions = .{},
    fast_mode: bool = false,
    supports_fast_mode: bool = false,
    permission_mode: []const u8 = "ask",
    telemetry_content: bool = false,
    progress_tracker: bool = false,
    prompt_correction: bool = false,
    file_snapshots: bool = false,
    update_check: bool = true,
    prompt_history: bool = true,
    /// Profile-only login autostart for the session daemon.
    daemon_autostart: bool = false,
    daemon_autostart_read_failed: bool = false,
    sound_level: []const u8 = "on",
    /// Project rows read committed project defaults and their effective
    /// winners from this view; null hides them.
    project: ?*const ProjectView = null,

    pub fn value(self: Snapshot, id: SettingId) []const u8 {
        return switch (id) {
            .model => self.model,
            .review_model => self.review_model orelse "default",
            .code_llm_model => self.code_llm_model orelse "default",
            .effort => self.effort,

            .fast_mode => onOff(self.fast_mode),
            .auto_compaction => onOff(self.auto_compaction),
            .compaction_trigger_k => self.compaction_trigger_k,
            .computer_use => onOff(self.computer_use),
            .computer_virtual_desktop => onOff(self.computer_virtual_desktop),
            .permission_mode => self.permission_mode,
            .theme => self.theme,
            .animations => self.animations.id(),
            .telemetry_content => onOff(self.telemetry_content),
            .progress_tracker => onOff(self.progress_tracker),
            .prompt_correction => onOff(self.prompt_correction),
            .speculation => onOff(self.speculation),
            .file_snapshots => onOff(self.file_snapshots),
            .update_check => onOff(self.update_check),
            .prompt_history => onOff(self.prompt_history),
            .daemon_autostart => if (self.daemon_autostart_read_failed) "unavailable" else onOff(self.daemon_autostart),
            .sound_level => self.sound_level,
            .max_agent_steps, .max_tool_result_bytes, .project_context => projectRawValue(self.project, projectRow(id).?),
            inline else => |choice| @field(self, @tagName(choice)).id(),
        };
    }

    /// Localized presentation only; `value` remains the command/config value.
    pub fn displayValue(self: Snapshot, id: SettingId) []const u8 {
        if (id == .daemon_autostart and self.daemon_autostart_read_failed) return config_messages.text(self.locale, .daemon_autostart_unavailable);
        if (projectRow(id)) |row| return projectOptionLabel(&self, row, selectedOptionIndex(&self, id) orelse 0) orelse self.value(id);
        if (id == .review_model) return self.review_model orelse commandDefaultLabel(self.locale);
        if (id == .code_llm_model) return self.code_llm_model orelse commandDefaultLabel(self.locale);
        return valueLabel(self.locale, id, self.value(id));
    }

    /// Locale-independent display value, separate from command/menu bytes.
    /// Model ids and unknown provider values remain literal and borrow the snapshot.
    pub fn displayValueText(self: Snapshot, id: SettingId) localized_text.LocalizedText {
        if (id == .daemon_autostart and self.daemon_autostart_read_failed)
            return localized_text.text(.config, "daemon_autostart_unavailable");
        if (projectRow(id) != null) return optionLabelText(&self, id, selectedOptionIndex(&self, id) orelse 0) orelse .{ .literal = self.value(id) };
        if (id == .review_model) return if (self.review_model) |model_id|
            .{ .literal = model_id }
        else
            localized_text.text(.config, "value_default");
        if (id == .code_llm_model) return if (self.code_llm_model) |model_id|
            .{ .literal = model_id }
        else
            localized_text.text(.config, "value_default");
        return valueLabelText(id, self.value(id));
    }

    /// Localized setting purpose or capability notice.
    fn description(self: Snapshot, spec: Spec) []const u8 {
        return switch (spec.id) {
            .language => messages.text(self.locale, .language_description),
            .reply_style => config_messages.text(self.locale, .output_style_description),
            .animations => config_messages.text(self.locale, .animations_description),
            .fast_mode => if (self.supports_fast_mode)
                config_messages.text(self.locale, .fast_mode_description)
            else if (self.fast_mode)
                config_messages.text(self.locale, .fast_mode_unsupported_enabled_description)
            else
                config_messages.text(self.locale, .fast_mode_unsupported_description),
            inline else => |id| config_messages.text(self.locale, @field(config_messages.Msg, @tagName(id) ++ "_description")),
        };
    }

    /// Row label in the snapshot's presentation locale.
    fn label(self: Snapshot, spec: Spec) []const u8 {
        return rowLabelMessage(spec.id).bytes(self.locale);
    }

    /// Localized row label for notices outside the menu.
    pub fn rowLabel(self: Snapshot, id: SettingId) []const u8 {
        return self.label(specOf(id));
    }

    /// Semantic row label; unlike `rowLabel`, it does not capture `self.locale`.
    pub fn rowLabelText(self: Snapshot, id: SettingId) localized_text.LocalizedText {
        _ = self;
        return rowLabelMessage(id).semantic();
    }

    /// Review model row text: `<id>`, `<id>  on <provider>` for a bare id,
    /// or `default (<resolved fallback>)`. Borrows `buf` or the snapshot.
    pub fn reviewModelDisplay(self: Snapshot, buf: []u8) []const u8 {
        if (self.review_model_display) |text| return text;
        if (self.review_model) |id| {
            if (self.review_model_provider.len == 0) return id;
            return switch (self.locale) {
                inline else => |locale| std.fmt.bufPrint(buf, comptime config_messages.text(locale, .review_model_provider), .{ id, self.review_model_provider }) catch id,
            };
        }
        return commandModelDefault(self.locale, self.review_model_default, buf);
    }

    /// Review model display including the resolved fallback or provider. The
    /// caller supplies scratch space for format arguments borrowed by the result.
    pub fn reviewModelDisplayText(self: Snapshot, args: *[2]localized_text.Arg) localized_text.LocalizedText {
        if (self.review_model) |id| {
            if (self.review_model_provider.len == 0) return .{ .literal = id };
            args.* = .{ .{ .string = id }, .{ .string = self.review_model_provider } };
            return localized_text.format(.config, "review_model_provider", args);
        }
        const default = self.displayValueText(.review_model);
        if (self.review_model_default.len == 0) return default;
        args.* = .{ .{ .text = default }, .{ .string = self.review_model_default } };
        return localized_text.format(.config, "review_model_default", args);
    }

    /// Code-action LLM model row text; Default follows the active session.
    pub fn codeLlmModelDisplay(self: Snapshot, buf: []u8) []const u8 {
        if (self.code_llm_model) |id| {
            if (self.code_llm_model_provider.len == 0) return id;
            return switch (self.locale) {
                inline else => |locale| std.fmt.bufPrint(buf, comptime config_messages.text(locale, .review_model_provider), .{ id, self.code_llm_model_provider }) catch id,
            };
        }
        return commandModelDefault(self.locale, self.model, buf);
    }
};

fn commandDefaultLabel(locale: i18n.Locale) []const u8 {
    return if (locale == .en) "default" else config_messages.text(locale, .value_default);
}

fn commandModelDefault(locale: i18n.Locale, model: []const u8, buf: []u8) []const u8 {
    const label = commandDefaultLabel(locale);
    if (model.len == 0) return label;
    return switch (locale) {
        inline else => |selected| std.fmt.bufPrint(buf, comptime config_messages.text(selected, .review_model_default), .{ label, model }) catch label,
    };
}

pub const Item = struct {
    id: SettingId,
    category: Category,
    label: []const u8,
    description: []const u8,
    value: []const u8,
    display_value: []const u8,
    /// Rendered indented under its parent row.
    child: bool = false,
    /// Short localized reason the row cannot be changed now; the menu greys it.
    unavailable: ?[]const u8 = null,
};

pub const Change = struct {
    setting: SettingId,
    value: []const u8,
};

/// Committed project default a Project row edits; names match `.reirin.json` keys.
pub const ProjectKey = enum { max_agent_steps, max_tool_result_bytes, context };

/// Layer that supplies a Project row's effective value, lowest precedence first.
pub const ProjectSource = enum { built_in, project, profile, profile_workspace };

pub const ProjectEffective = struct {
    max_agent_steps: usize = agent_steps.default_max_agent_steps,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    context: bool = true,
};

pub const ProjectSources = struct {
    max_agent_steps: ProjectSource = .built_in,
    max_tool_result_bytes: ProjectSource = .built_in,
    context: ProjectSource = .built_in,
};

const project_step_presets = [_]usize{ 0, 25, 50, 100, 200, 500 };
const project_byte_presets = [_]usize{ 16 * 1024, 32 * 1024, 64 * 1024, 128 * 1024, 256 * 1024, 1024 * 1024 };
const project_context_presets = [_]usize{ 0, 1 };
/// `unset`, the largest preset list, and the raw and effective custom values.
const project_max_options = 1 + project_byte_presets.len + 2;

const ProjectText = struct {
    buf: [32]u8 = undefined,
    len: u8 = 0,

    fn slice(self: *const ProjectText) []const u8 {
        return self.buf[0..self.len];
    }

    fn print(self: *ProjectText, comptime fmt: []const u8, args: anytype) void {
        self.len = @intCast((std.fmt.bufPrint(&self.buf, fmt, args) catch unreachable).len);
    }
};

const ProjectRowView = struct {
    /// Option values in display order; null is `unset`, and context uses 0 off / 1 on.
    values: [project_max_options]?usize = undefined,
    persisted: [project_max_options]ProjectText = undefined,
    labels: [project_max_options]ProjectText = undefined,
    count: usize = 0,
    raw: ?usize = null,
    effective: [192]u8 = undefined,
    effective_len: usize = 0,
    /// Nested semantic arguments borrow the stable option-label storage above.
    effective_args: [2]localized_text.Arg = undefined,
    effective_overridden: bool = false,

    fn indexOf(self: *const ProjectRowView, value: ?usize) ?usize {
        for (self.values[0..self.count], 0..) |candidate, index| {
            if (std.meta.eql(candidate, value)) return index;
        }
        return null;
    }

    /// Inserts `value` in ascending numeric order after `unset` unless already listed.
    fn insert(self: *ProjectRowView, key: ProjectKey, locale: i18n.Locale, value: ?usize) void {
        if (self.indexOf(value) != null) return;
        var position = self.count;
        if (value) |number| {
            while (position > 0) : (position -= 1) {
                const previous = self.values[position - 1] orelse break;
                if (previous < number) break;
            }
        }
        var index = self.count;
        while (index > position) : (index -= 1) {
            self.values[index] = self.values[index - 1];
            self.persisted[index] = self.persisted[index - 1];
            self.labels[index] = self.labels[index - 1];
        }
        self.values[position] = value;
        self.persisted[position] = projectPersistedText(key, value);
        self.labels[position] = projectLabelText(key, locale, value);
        self.count += 1;
    }
};

/// Option lists, labels, and the effective/source line for every Project row.
/// `init` fills it in place and every slice handed out borrows `self`, so it
/// must stay where it was initialized.
pub const ProjectView = struct {
    rows: [std.meta.fields(ProjectKey).len]ProjectRowView = @splat(.{}),

    pub fn init(
        self: *ProjectView,
        locale: i18n.Locale,
        raw: project_settings.Values,
        effective: ProjectEffective,
        sources: ProjectSources,
    ) void {
        inline for (std.meta.fields(ProjectKey)) |field| {
            const key: ProjectKey = @enumFromInt(field.value);
            const entry = &self.rows[field.value];
            entry.* = .{};
            const raw_value: ?usize = if (key == .context)
                if (raw.context) |enabled| @intFromBool(enabled) else null
            else
                @field(raw, field.name);
            const effective_value: usize = if (key == .context) @intFromBool(effective.context) else @field(effective, field.name);
            entry.insert(key, locale, null);
            const presets: []const usize = switch (key) {
                .max_agent_steps => &project_step_presets,
                .max_tool_result_bytes => &project_byte_presets,
                .context => &project_context_presets,
            };
            for (presets) |preset| entry.insert(key, locale, preset);
            // A current custom value stays selectable whichever layer supplies
            // it; the loader already rejected values the writer would refuse.
            if (key != .context) {
                for ([_]?usize{ raw_value, effective_value }) |custom| entry.insert(key, locale, custom orelse continue);
            }
            entry.raw = raw_value;
            const source: ProjectSource = @field(sources, field.name);
            const value_label = entry.labels[entry.indexOf(effective_value).?].slice();
            const source_label = projectSourceLabel(locale, source);
            entry.effective_args = .{
                .{ .text = projectLabelNoticeText(key, effective_value, value_label) },
                .{ .text = localized_text.text(.config, @tagName(projectSourceMessage(source))) },
            };
            entry.effective_overridden = raw_value != null and source != .project and source != .built_in;
            var writer: std.Io.Writer = .fixed(&entry.effective);
            if (entry.effective_overridden)
                config_messages.format(&writer, locale, .project_effective_overridden, .{ value_label, source_label }) catch {}
            else
                config_messages.format(&writer, locale, .project_effective, .{ value_label, source_label }) catch {};
            entry.effective_len = writer.buffered().len;
        }
    }

    fn row(self: *const ProjectView, key: ProjectKey) *const ProjectRowView {
        return &self.rows[@intFromEnum(key)];
    }
};

fn projectPersistedText(key: ProjectKey, value: ?usize) ProjectText {
    var text: ProjectText = .{};
    const number = value orelse {
        text.print("unset", .{});
        return text;
    };
    if (key == .context) text.print("{s}", .{onOff(number != 0)}) else text.print("{d}", .{number});
    return text;
}

fn projectLabelText(key: ProjectKey, locale: i18n.Locale, value: ?usize) ProjectText {
    var text: ProjectText = .{};
    if (projectLabelKey(key, value)) |message| {
        // The terminal uses command spelling for these special project values.
        if (locale == .en) {
            text.print("{s}", .{if (message == .value_unlimited) "unlimited" else projectPersistedText(key, value).slice()});
            return text;
        }
        text.print("{s}", .{messageText(locale, message)});
        return text;
    }
    const number = value.?;
    switch (key) {
        .context => unreachable,
        .max_agent_steps => text.print("{d}", .{number}),
        .max_tool_result_bytes => if (number % (1024 * 1024) == 0)
            text.print("{d} MiB", .{number / (1024 * 1024)})
        else if (number % 1024 == 0)
            text.print("{d} KiB", .{number / 1024})
        else
            text.print("{d} B", .{number}),
    }
    return text;
}

fn projectLabelKey(key: ProjectKey, value: ?usize) ?config_messages.Msg {
    const number = value orelse return .value_unset;
    return switch (key) {
        .context => if (number != 0) .value_on else .value_off,
        .max_agent_steps => if (number == 0) .value_unlimited else null,
        .max_tool_result_bytes => null,
    };
}

fn projectLabelNoticeText(key: ProjectKey, value: ?usize, number_label: []const u8) localized_text.LocalizedText {
    if (projectLabelKey(key, value)) |message| return localized_text.text(.config, @tagName(message));
    // Only locale-invariant numeric values and byte units reach this branch.
    return .{ .literal = number_label };
}

fn projectSourceLabel(locale: i18n.Locale, source: ProjectSource) []const u8 {
    return messageText(locale, projectSourceMessage(source));
}

fn projectSourceMessage(source: ProjectSource) config_messages.Msg {
    return switch (source) {
        inline else => |value| @field(config_messages.Msg, "project_source_" ++ @tagName(value)),
    };
}

fn projectRow(id: SettingId) ?ProjectKey {
    return switch (id) {
        .max_agent_steps => .max_agent_steps,
        .max_tool_result_bytes => .max_tool_result_bytes,
        .project_context => .context,
        else => null,
    };
}

fn projectRawValue(view: ?*const ProjectView, key: ProjectKey) []const u8 {
    const row = (view orelse return "unset").row(key);
    return row.persisted[row.indexOf(row.raw).?].slice();
}

fn projectOptionLabel(snapshot: *const Snapshot, key: ProjectKey, index: usize) ?[]const u8 {
    const row = (snapshot.project orelse return null).row(key);
    if (index >= row.count) return null;
    return row.labels[index].slice();
}

/// `Effective: <value> (<source>)` for a Project row; null for other rows.
pub fn projectEffectiveText(snapshot: *const Snapshot, id: SettingId) ?[]const u8 {
    const row = (snapshot.project orelse return null).row(projectRow(id) orelse return null);
    return row.effective[0..row.effective_len];
}

/// Semantic effective value/source line; borrows the in-place `ProjectView`.
/// Retaining callers clone it before the view is refreshed or released.
pub fn projectEffectiveNoticeText(snapshot: *const Snapshot, id: SettingId) ?localized_text.LocalizedText {
    const row = (snapshot.project orelse return null).row(projectRow(id) orelse return null);
    return localized_text.format(.config, if (row.effective_overridden) "project_effective_overridden" else "project_effective", &row.effective_args);
}

/// Writer patch for a Project row change; `unset` deletes the key. Null when
/// `change` is not a Project row or carries a value no option produces.
pub fn projectPatch(change: Change) ?project_settings.Patch {
    const key = projectRow(change.setting) orelse return null;
    const unset = std.mem.eql(u8, change.value, "unset");
    return switch (key) {
        .context => .{ .context = if (unset) null else parseOnOffValue(change.value) orelse return null },
        .max_agent_steps => .{ .max_agent_steps = if (unset) null else std.fmt.parseUnsigned(usize, change.value, 10) catch return null },
        .max_tool_result_bytes => .{ .max_tool_result_bytes = if (unset) null else std.fmt.parseUnsigned(usize, change.value, 10) catch return null },
    };
}

fn parseOnOffValue(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "on")) return true;
    if (std.mem.eql(u8, value, "off")) return false;
    return null;
}

pub const Menu = struct {
    active: bool = false,
    category: Category = .all,
    selected_index: usize = 0,
    window_start: usize = 0,
    update_check: bool = true,
    /// Scratch storage backing the live numeric preference in snapshots.
    compaction_trigger_k_buf: [6]u8 = undefined,
    /// Bounded copy loaded with the menu; snapshots borrow it, not runtime state.
    code_llm_model_buf: [@import("settings_store.zig").max_model_bytes]u8 = undefined,
    code_llm_model_len: usize = 0,
    /// Option index highlighted on a preview-before-Enter row but not applied yet.
    preview_option: ?usize = null,
    /// Committed project defaults and their effective winners, loaded when
    /// `/settings` opens and after each Project write; Project rows borrow it.
    project: ProjectView = .{},
    project_loaded: bool = false,

    pub fn open(self: *Menu) void {
        self.* = .{ .active = true };
    }

    pub fn close(self: *Menu) void {
        self.* = .{};
    }

    pub fn projectView(self: *const Menu) ?*const ProjectView {
        return if (self.project_loaded) &self.project else null;
    }

    pub fn setCodeLlmModel(self: *Menu, model: ?[]const u8) void {
        const value = model orelse "";
        std.debug.assert(value.len <= self.code_llm_model_buf.len);
        @memcpy(self.code_llm_model_buf[0..value.len], value);
        self.code_llm_model_len = value.len;
    }

    pub fn codeLlmModel(self: *const Menu) ?[]const u8 {
        return if (self.code_llm_model_len > 0) self.code_llm_model_buf[0..self.code_llm_model_len] else null;
    }

    /// A new query prefers matching labels and setting ids over descriptions,
    /// and never selects a parent listed only as context for a matching child.
    pub fn resetForQuery(self: *Menu, snapshot: *const Snapshot, query: []const u8) void {
        self.selected_index = firstDirectMatch(snapshot.*, self.category, query);
        self.window_start = 0;
        self.preview_option = null;
    }

    pub fn cycleCategory(self: *Menu, delta: i32) bool {
        if (!self.active) return false;
        const count: i32 = @intCast(category_count);
        var next: i32 = @intFromEnum(self.category) + delta;
        while (next < 0) next += count;
        while (next >= count) next -= count;
        self.category = @enumFromInt(next);
        self.selected_index = 0;
        self.window_start = 0;
        self.preview_option = null;
        return true;
    }

    pub fn move(self: *Menu, snapshot: *const Snapshot, query: []const u8, delta: i32, visible_items: u16) bool {
        const item_count = filteredCount(snapshot.*, self.category, query);
        if (!self.active or item_count == 0) return false;

        const current: i32 = @intCast(self.selected_index % item_count);
        var next = current + delta;
        if (next < 0) next = @as(i32, @intCast(item_count)) - 1;
        if (next >= @as(i32, @intCast(item_count))) next = 0;
        self.selected_index = @intCast(next);
        self.preview_option = null;
        self.window_start = updateWindowStart(
            self.window_start,
            item_count,
            self.selected_index,
            visible_items,
        );
        return true;
    }

    pub fn selectedItem(self: *const Menu, snapshot: *const Snapshot, query: []const u8) ?Item {
        const item_count = filteredCount(snapshot.*, self.category, query);
        if (!self.active or item_count == 0) return null;
        return itemAt(snapshot.*, self.category, query, self.selected_index % item_count);
    }

    /// Keep the same row when refreshed values or labels change the matches.
    pub fn keepFocus(self: *Menu, snapshot: *const Snapshot, query: []const u8, id: SettingId) void {
        var display_index: usize = 0;
        for (specs, 0..) |spec, index| {
            if (!rowListed(snapshot.*, index, self.category, query)) continue;
            if (spec.id == id) {
                self.selected_index = display_index;
                return;
            }
            display_index += 1;
        }
        self.resetForQuery(snapshot, query);
    }

    pub fn changeSelectedOption(
        self: *const Menu,
        snapshot: *const Snapshot,
        query: []const u8,
        delta: i32,
    ) ?Change {
        if (delta == 0) return null;
        const item = self.selectedItem(snapshot, query) orelse return null;
        const change = cycleChange(snapshot, item.id, delta) orelse return null;
        if (rejectedChange(snapshot.*, change) != null) return null;
        return change;
    }

    /// Moves the highlight without applying anything on preview-before-Enter
    /// rows. Returns false for rows whose choices apply immediately.
    pub fn previewSelectedOption(
        self: *Menu,
        snapshot: *const Snapshot,
        query: []const u8,
        delta: i32,
    ) bool {
        const item = self.selectedItem(snapshot, query) orelse return false;
        if (!hasDescribedOptions(item.id)) return false;
        // An unavailable row consumes the key without previewing a choice.
        if (item.unavailable != null) return true;
        const count = optionCount(snapshot, item.id);
        if (count == 0 or delta == 0) return true;
        const start = self.preview_option orelse selectedOptionIndex(snapshot, item.id) orelse 0;
        const count_signed: i32 = @intCast(count);
        var next: i32 = @as(i32, @intCast(start % count)) + delta;
        while (next < 0) next += count_signed;
        while (next >= count_signed) next -= count_signed;
        self.preview_option = @intCast(next);
        return true;
    }

    /// Consumes the pending preview on the selected row as a change to apply.
    pub fn takePreviewChange(self: *Menu, snapshot: *const Snapshot, query: []const u8) ?Change {
        const preview = self.preview_option orelse return null;
        self.preview_option = null;
        const item = self.selectedItem(snapshot, query) orelse return null;
        if (!hasDescribedOptions(item.id)) return null;
        const change = changeAt(snapshot, item.id, preview) orelse return null;
        if (rejectedChange(snapshot.*, change) != null) return null;
        return change;
    }
};

/// Preview predicate: these settings preview options before Enter applies
/// them. Description availability does not determine this interaction policy.
/// Project rows always preview because Enter rewrites the committed project file.
pub fn hasDescribedOptions(id: SettingId) bool {
    return switch (id) {
        .theme, .reply_style, .language, .compaction, .snapcompact_overflow, .tool_call_mode, .code_language, .computer_native_tools => true,
        .max_agent_steps, .max_tool_result_bytes, .project_context => true,
        else => false,
    };
}

pub fn optionDescription(snapshot: *const Snapshot, id: SettingId, index: usize) ?[]const u8 {
    const option = optionAt(snapshot, id, index) orelse return null;
    return switch (id) {
        .language => languageDescription(@enumFromInt(index), snapshot.locale),
        .effort => effortDescription(option, snapshot.locale),
        .theme => null,
        .permission_mode => switch (index) {
            0 => config_messages.text(snapshot.locale, .permission_mode_ask_description),
            1 => config_messages.text(snapshot.locale, .permission_mode_auto_description),
            2 => config_messages.text(snapshot.locale, .permission_mode_full_access_description),
            else => unreachable,
        },
        .animations => switch (@as(MotionLevel, @enumFromInt(index))) {
            .off => config_messages.text(snapshot.locale, .animations_off_description),
            .subtle => config_messages.text(snapshot.locale, .animations_subtle_description),
            .full => config_messages.text(snapshot.locale, .animations_full_description),
        },
        // The row description explains both states; on/off need no option text.
        .computer_use, .computer_virtual_desktop, .progress_tracker, .auto_compaction, .telemetry_content, .daemon_autostart, .speculation => null,
        // The detail line shows the effective value and its source instead.
        .max_agent_steps, .max_tool_result_bytes, .project_context => null,
        .sound_level => switch (index) {
            0 => config_messages.text(snapshot.locale, .sound_level_off_description),
            1 => config_messages.text(snapshot.locale, .sound_level_on_description),
            2 => config_messages.text(snapshot.locale, .sound_level_max_description),
            else => unreachable,
        },
        inline else => |choice| if (comptime hasDescribedOptions(choice))
            describeOption(@FieldType(Snapshot, @tagName(choice)), index, snapshot.locale)
        else if (comptime @FieldType(Snapshot, @tagName(choice)) == bool)
            if (index == 0)
                config_messages.text(snapshot.locale, @field(config_messages.Msg, @tagName(choice) ++ "_off_description"))
            else
                config_messages.text(snapshot.locale, @field(config_messages.Msg, @tagName(choice) ++ "_on_description"))
        else
            null,
    };
}

fn describeOption(comptime E: type, index: usize, locale: i18n.Locale) ?[]const u8 {
    const values = comptime std.enums.values(E);
    return values[index].localizedDescription(locale);
}

fn effortDescription(value: []const u8, locale: i18n.Locale) []const u8 {
    inline for (.{ "default", "none", "minimal", "low", "medium", "high", "xhigh", "max" }) |name| {
        if (std.ascii.eqlIgnoreCase(value, name)) return config_messages.text(locale, @field(config_messages.Msg, "effort_" ++ name ++ "_description"));
    }
    return config_messages.text(locale, .effort_provider_description);
}

/// Command/menu bytes for an option. `optionAt` stays the persisted value.
pub fn optionLabel(snapshot: *const Snapshot, id: SettingId, index: usize) ?[]const u8 {
    if (projectRow(id)) |key| return projectOptionLabel(snapshot, key, index);
    const option = optionAt(snapshot, id, index) orelse return null;
    if (id != .language) return valueLabel(snapshot.locale, id, option);
    if (snapshot.locale == .en and std.mem.eql(u8, option, "auto")) return messages.text(.en, .language_auto);
    return valueLabelMessage(id, option).?.bytes(snapshot.locale);
}

/// Semantic display label; the persisted token still comes from `optionAt`.
pub fn optionLabelText(snapshot: *const Snapshot, id: SettingId, index: usize) ?localized_text.LocalizedText {
    if (projectRow(id)) |key| {
        const row = (snapshot.project orelse return null).row(key);
        if (index >= row.count) return null;
        return projectLabelNoticeText(key, row.values[index], row.labels[index].slice());
    }
    return valueLabelText(id, optionAt(snapshot, id, index) orelse return null);
}

/// A typed catalog decision shared by byte and semantic projections.
const LabelMessage = union(enum) {
    config: config_messages.Msg,
    settings: messages.Msg,

    fn bytes(self: LabelMessage, locale: i18n.Locale) []const u8 {
        return switch (self) {
            .config => |key| messageText(locale, key),
            .settings => |message| switch (message) {
                inline else => |key| messages.text(locale, key),
            },
        };
    }

    fn semantic(self: LabelMessage) localized_text.LocalizedText {
        return switch (self) {
            .config => |key| localized_text.text(.config, @tagName(key)),
            .settings => |key| localized_text.text(.settings, @tagName(key)),
        };
    }
};

fn rowLabelMessage(id: SettingId) LabelMessage {
    return switch (id) {
        .language => .{ .settings = .language_label },
        .reply_style => .{ .config = .output_style_label },
        inline else => |setting| .{ .config = @field(config_messages.Msg, @tagName(setting) ++ "_label") },
    };
}

/// Localized byte projection for command/menu consumers, not persistence.
pub fn valueLabel(locale: i18n.Locale, id: SettingId, value: []const u8) []const u8 {
    // Keep the established spelling for unrelated settings and provider values.
    if (locale == .en and switch (id) {
        .theme, .reply_style, .permission_mode, .compaction, .tool_call_mode => false,
        else => true,
    }) return value;
    const label = valueLabelMessage(id, value) orelse return value;
    return label.bytes(locale);
}

fn valueLabelText(id: SettingId, value: []const u8) localized_text.LocalizedText {
    return (valueLabelMessage(id, value) orelse return .{ .literal = value }).semantic();
}

fn canonicalEffortLabel(value: []const u8) []const u8 {
    inline for (.{ "none", "minimal", "low", "medium", "high", "xhigh" }) |name| {
        if (std.ascii.eqlIgnoreCase(value, name)) return name;
    }
    return value;
}

fn valueLabelMessage(id: SettingId, raw: []const u8) ?LabelMessage {
    const value = if (id == .effort) canonicalEffortLabel(raw) else raw;
    // Model ids and provider-defined values are data, never recognized as prose.
    if (id == .model or id == .code_language) return null;
    if ((id == .review_model or id == .code_llm_model) and !std.mem.eql(u8, value, "default")) return null;
    if (id == .language) {
        const language = i18n.Language.parse(value) orelse return null;
        return switch (language) {
            .auto => .{ .config = .value_auto },
            .en => .{ .settings = .language_en },
            .zh => .{ .settings = .language_zh },
            .ja => .{ .settings = .language_ja },
        };
    }
    if (id == .permission_mode) {
        if (std.mem.eql(u8, value, "auto")) return .{ .config = .value_auto_review };
        if (std.mem.eql(u8, value, "full-access")) return .{ .config = .value_full_access };
    }
    if (id == .theme) {
        if (std.mem.eql(u8, value, "auto")) return .{ .config = .value_auto };
        if (std.mem.eql(u8, value, "light")) return .{ .config = .value_light };
        if (std.mem.eql(u8, value, "dark")) return .{ .config = .value_dark };
        return null;
    }
    inline for (.{ "off", "on", "default", "auto", "ask", "max", "custom" }) |name| {
        if (std.mem.eql(u8, value, name)) return .{ .config = @field(config_messages.Msg, "value_" ++ name) };
    }
    if (id == .effort) {
        inline for (.{ "none", "minimal", "low", "medium", "high", "xhigh" }) |name| {
            if (std.mem.eql(u8, value, name)) return .{ .config = @field(config_messages.Msg, "value_" ++ name) };
        }
    }
    inline for (.{
        .{ SettingId.reply_style, .{ "result_first", "explain", "problems_only", "compare", "diagram_first" } },
        .{ SettingId.compaction, .{ "summary", "handoff", "snapcompact", "buffer" } },
        .{ SettingId.snapcompact_overflow, .{ "summarize", "drop" } },
        .{ SettingId.tool_call_mode, .{ "native", "code" } },
        .{ SettingId.animations, .{ "subtle", "full" } },
    }) |entry| {
        if (id == entry[0]) {
            inline for (entry[1]) |name| {
                if (std.mem.eql(u8, value, name)) return .{ .config = @field(config_messages.Msg, "value_" ++ (if (entry[0] == .reply_style) "output_style" else @tagName(entry[0])) ++ "_" ++ name) };
            }
            return null;
        }
    }
    return null;
}

fn languageDescription(language: i18n.Language, locale: i18n.Locale) []const u8 {
    return switch (language) {
        .auto => messages.text(locale, .language_auto_description),
        .en => messages.text(locale, .language_en_description),
        .zh => messages.text(locale, .language_zh_description),
        .ja => messages.text(locale, .language_ja_description),
    };
}

/// Dependent settings: a child row has no runtime effect unless its parent is
/// in the state below, so `/settings` hides it (or, while searching, shows it
/// greyed under its parent) and every change path rejects it.
///
/// | Parent                | Active when   | Children                                                                  |
/// |-----------------------|---------------|---------------------------------------------------------------------------|
/// | auto_compaction       | on            | compaction_trigger_k                                                      |
/// | compaction            | snapcompact   | snapcompact_overflow                                                      |
/// | tool_call_mode        | code          | code_language, code_llm_model, speculation                                |
/// | permission_mode       | auto          | review_model, review_engine                                               |
///
/// External preconditions grey session_search and cot_review without hiding
/// them when a gateway with a usable token is missing. A child spec must
/// directly follow its parent or a sibling child.
const specs = [_]Spec{
    .{ .id = .animations, .category = .interface, .label = config_messages.text(.en, .animations_label), .description = config_messages.text(.en, .animations_description) },
    .{ .id = .theme, .category = .interface, .label = config_messages.text(.en, .theme_label), .description = config_messages.text(.en, .theme_description) },
    .{ .id = .sound_level, .category = .interface, .label = config_messages.text(.en, .sound_level_label), .description = config_messages.text(.en, .sound_level_description) },
    .{ .id = .model, .category = .agent, .label = config_messages.text(.en, .model_label), .description = config_messages.text(.en, .model_description) },
    .{ .id = .prompt_correction, .category = .agent, .label = config_messages.text(.en, .prompt_correction_label), .description = config_messages.text(.en, .prompt_correction_description) },
    .{ .id = .effort, .category = .agent, .label = config_messages.text(.en, .effort_label), .description = config_messages.text(.en, .effort_description) },
    .{ .id = .reply_style, .category = .agent, .label = config_messages.text(.en, .output_style_label), .description = config_messages.text(.en, .output_style_description) },
    .{ .id = .language, .category = .agent, .label = messages.text(.en, .language_label), .description = messages.text(.en, .language_description) },
    .{ .id = .compaction, .category = .agent, .label = config_messages.text(.en, .compaction_label), .description = config_messages.text(.en, .compaction_description) },
    .{ .id = .snapcompact_overflow, .category = .agent, .label = config_messages.text(.en, .snapcompact_overflow_label), .description = config_messages.text(.en, .snapcompact_overflow_description), .parent = .compaction },
    .{ .id = .auto_compaction, .category = .agent, .label = config_messages.text(.en, .auto_compaction_label), .description = config_messages.text(.en, .auto_compaction_description) },
    .{ .id = .compaction_trigger_k, .category = .agent, .label = config_messages.text(.en, .compaction_trigger_k_label), .description = config_messages.text(.en, .compaction_trigger_k_description), .parent = .auto_compaction },
    .{ .id = .tool_call_mode, .category = .agent, .label = config_messages.text(.en, .tool_call_mode_label), .description = config_messages.text(.en, .tool_call_mode_description) },
    .{ .id = .code_language, .category = .agent, .label = config_messages.text(.en, .code_language_label), .description = config_messages.text(.en, .code_language_description), .parent = .tool_call_mode },
    .{ .id = .code_llm_model, .category = .agent, .label = config_messages.text(.en, .code_llm_model_label), .description = config_messages.text(.en, .code_llm_model_description), .parent = .tool_call_mode },
    .{ .id = .speculation, .category = .agent, .label = config_messages.text(.en, .speculation_label), .description = config_messages.text(.en, .speculation_description), .parent = .tool_call_mode },
    .{ .id = .computer_use, .category = .agent, .label = config_messages.text(.en, .computer_use_label), .description = config_messages.text(.en, .computer_use_description) },
    .{ .id = .computer_native_tools, .category = .agent, .label = config_messages.text(.en, .computer_native_tools_label), .description = config_messages.text(.en, .computer_native_tools_description), .parent = .computer_use },
    .{ .id = .computer_virtual_desktop, .category = .agent, .label = config_messages.text(.en, .computer_virtual_desktop_label), .description = config_messages.text(.en, .computer_virtual_desktop_description), .parent = .computer_use },
    .{ .id = .fast_mode, .category = .agent, .label = config_messages.text(.en, .fast_mode_label), .description = config_messages.text(.en, .fast_mode_description) },
    .{ .id = .permission_mode, .category = .agent, .label = config_messages.text(.en, .permission_mode_label), .description = config_messages.text(.en, .permission_mode_description) },
    .{ .id = .review_model, .category = .agent, .label = config_messages.text(.en, .review_model_label), .description = config_messages.text(.en, .review_model_description), .parent = .permission_mode },
    .{ .id = .progress_tracker, .category = .agent, .label = config_messages.text(.en, .progress_tracker_label), .description = config_messages.text(.en, .progress_tracker_description) },
    .{ .id = .file_snapshots, .category = .agent, .label = config_messages.text(.en, .file_snapshots_label), .description = config_messages.text(.en, .file_snapshots_description) },
    .{ .id = .update_check, .category = .advanced, .label = config_messages.text(.en, .update_check_label), .description = config_messages.text(.en, .update_check_description) },
    .{ .id = .prompt_history, .category = .advanced, .label = config_messages.text(.en, .prompt_history_label), .description = config_messages.text(.en, .prompt_history_description) },
    .{ .id = .daemon_autostart, .category = .advanced, .label = config_messages.text(.en, .daemon_autostart_label), .description = config_messages.text(.en, .daemon_autostart_description) },
    .{ .id = .telemetry_content, .category = .advanced, .label = config_messages.text(.en, .telemetry_content_label), .description = config_messages.text(.en, .telemetry_content_description) },
    .{ .id = .max_agent_steps, .category = .project, .label = config_messages.text(.en, .max_agent_steps_label), .description = config_messages.text(.en, .max_agent_steps_description) },
    .{ .id = .max_tool_result_bytes, .category = .project, .label = config_messages.text(.en, .max_tool_result_bytes_label), .description = config_messages.text(.en, .max_tool_result_bytes_description) },
    .{ .id = .project_context, .category = .project, .label = config_messages.text(.en, .project_context_label), .description = config_messages.text(.en, .project_context_description) },
};

test "theme displays a custom profile name without making it a new choice" {
    const snapshot: Snapshot = .{ .theme = "solarized" };
    try std.testing.expectEqualStrings("solarized", snapshot.displayValue(.theme));
    try std.testing.expectEqualStrings("Auto", optionLabel(&snapshot, .theme, 0).?);
    try std.testing.expectEqualStrings("Light", optionLabel(&snapshot, .theme, 1).?);
    try std.testing.expectEqualStrings("Dark", optionLabel(&snapshot, .theme, 2).?);
    try std.testing.expectEqual(@as(?usize, null), selectedOptionIndex(&snapshot, .theme));
}

const on_off_options = [_][]const u8{ "off", "on" };
const permission_options = [_][]const u8{ "ask", "auto", "full-access" };
const sound_level_options = [_][]const u8{ "off", "on", "max" };

/// `specs` position of every setting, so a child finds its parent row.
const spec_index = blk: {
    var table: [std.meta.fields(SettingId).len]usize = undefined;
    for (specs, 0..) |spec, index| table[@intFromEnum(spec.id)] = index;
    break :blk table;
};

fn specOf(id: SettingId) Spec {
    return specs[spec_index[@intFromEnum(id)]];
}

/// Children of `parent` take effect: the parent is in its enabling state and
/// no external precondition blocks it.
pub fn childrenActive(snapshot: Snapshot, parent: SettingId) bool {
    const enabled = switch (parent) {
        .auto_compaction => snapshot.auto_compaction,
        .compaction => snapshot.compaction == .snapcompact,
        .tool_call_mode => snapshot.tool_call_mode == .code,
        .computer_use => snapshot.computer_use,
        .permission_mode => std.mem.eql(u8, snapshot.permission_mode, "auto"),
        else => true,
    };
    return enabled and blockedReason(snapshot, parent) == null;
}

const Blocked = struct {
    /// Full explanation for notices and rejected commands.
    reason: config_messages.Msg,
    /// Inline marker beside the greyed row.
    short: config_messages.Msg,
};

/// External preconditions; turning the row on is refused until they hold.
fn blocked(snapshot: Snapshot, id: SettingId) ?Blocked {
    return switch (id) {
        .daemon_autostart => if (!snapshot.daemon_autostart_read_failed) null else .{
            .reason = .daemon_autostart_unavailable,
            .short = .daemon_autostart_unavailable,
        },
        else => null,
    };
}

fn messageText(locale: i18n.Locale, message: config_messages.Msg) []const u8 {
    return switch (message) {
        inline else => |key| config_messages.text(locale, key),
    };
}

/// Localized reason `id` cannot be turned on now; null when it can.
pub fn blockedReason(snapshot: Snapshot, id: SettingId) ?[]const u8 {
    return messageText(snapshot.locale, (blocked(snapshot, id) orelse return null).reason);
}

/// Semantic counterpart retained in host events for per-connection localization.
pub fn blockedReasonText(snapshot: Snapshot, id: SettingId) ?localized_text.LocalizedText {
    const reason = (blocked(snapshot, id) orelse return null).reason;
    return localized_text.text(.config, @tagName(reason));
}

/// Short localized reason the row is greyed; null when it is editable.
pub fn unavailableReason(snapshot: Snapshot, id: SettingId) ?[]const u8 {
    return messageText(snapshot.locale, unavailableKey(snapshot, id) orelse return null);
}

pub fn unavailableReasonText(snapshot: Snapshot, id: SettingId) ?localized_text.LocalizedText {
    const reason = unavailableKey(snapshot, id) orelse return null;
    return localized_text.text(.config, @tagName(reason));
}

fn unavailableKey(snapshot: Snapshot, id: SettingId) ?config_messages.Msg {
    if (blocked(snapshot, id)) |reason| return reason.short;
    const parent = specOf(id).parent orelse return null;
    if (childrenActive(snapshot, parent)) return null;
    if (blocked(snapshot, parent)) |reason| return reason.short;
    return switch (parent) {
        .auto_compaction => .requires_auto_compaction_on,
        .compaction => .requires_compaction_snapcompact,
        .tool_call_mode => .requires_tool_call_mode_code,
        .computer_use => .requires_computer_use_on,
        .permission_mode => .requires_permission_mode_auto,
        else => unreachable,
    };
}

/// Why every change path (menu, picker, command) must refuse `change`:
/// a dependent child of an inactive parent, or enabling a blocked row.
/// Turning blocked
/// rows off stay allowed.
pub fn rejectedChange(snapshot: Snapshot, change: Change) ?[]const u8 {
    return messageText(snapshot.locale, rejectedChangeKey(snapshot, change) orelse return null);
}

/// Semantic rejection reason using exactly the same gate as byte consumers.
pub fn rejectedChangeText(snapshot: Snapshot, change: Change) ?localized_text.LocalizedText {
    return localized_text.text(.config, @tagName(rejectedChangeKey(snapshot, change) orelse return null));
}

fn rejectedChangeKey(snapshot: Snapshot, change: Change) ?config_messages.Msg {
    if (change.setting == .daemon_autostart and snapshot.daemon_autostart_read_failed) return .daemon_autostart_unavailable;
    if (blocked(snapshot, change.setting)) |reason| {
        const allowed = std.mem.eql(u8, change.value, "off");
        if (!allowed) return reason.reason;
    }
    const parent = specOf(change.setting).parent orelse return null;
    if (childrenActive(snapshot, parent)) return null;
    return unavailableKey(snapshot, change.setting);
}

/// Complete catalog enumeration for non-terminal clients, including gated rows.
pub fn specCount() usize {
    return specs.len;
}

pub fn specAt(index: usize) ?Spec {
    if (index >= specs.len) return null;
    return specs[index];
}

/// Row metadata independent of value presentation and terminal visibility.
pub fn rowAt(snapshot: Snapshot, index: usize) ?struct {
    id: SettingId,
    category: Category,
    label: []const u8,
    description: []const u8,
    value: []const u8,
    unavailable: ?[]const u8,
} {
    const spec = specAt(index) orelse return null;
    if (!conditionVisible(snapshot, spec)) return null;
    return .{
        .id = spec.id,
        .category = spec.category,
        .label = snapshot.label(spec),
        .description = snapshot.description(spec),
        .value = snapshot.value(spec.id),
        .unavailable = unavailableReason(snapshot, spec.id),
    };
}

pub fn filteredCount(snapshot: Snapshot, category: Category, query: []const u8) usize {
    var count: usize = 0;
    for (0..specs.len) |index| {
        if (rowListed(snapshot, index, category, query)) count += 1;
    }
    return count;
}

pub fn itemAt(snapshot: Snapshot, category: Category, query: []const u8, display_index: usize) ?Item {
    var match_index: usize = 0;
    for (specs, 0..) |spec, index| {
        if (!rowListed(snapshot, index, category, query)) continue;
        if (match_index == display_index) {
            return .{
                .id = spec.id,
                .category = spec.category,
                .label = snapshot.label(spec),
                .description = snapshot.description(spec),
                .value = snapshot.value(spec.id),
                .display_value = snapshot.displayValue(spec.id),
                // `rowListed` lists a parent whenever one of its children is listed.
                .child = spec.parent != null,
                .unavailable = unavailableReason(snapshot, spec.id),
            };
        }
        match_index += 1;
    }
    return null;
}

pub fn optionCount(snapshot: *const Snapshot, id: SettingId) usize {
    return switch (id) {
        .effort => if (snapshot.reasoning_efforts.len > 0 or !std.ascii.eqlIgnoreCase(snapshot.effort, "default"))
            snapshot.reasoning_efforts.len + 1
        else
            0,
        .fast_mode => if (snapshot.supports_fast_mode or snapshot.fast_mode) on_off_options.len else 0,
        .max_agent_steps, .max_tool_result_bytes, .project_context => if (snapshot.project) |view| view.row(projectRow(id).?).count else 0,
        else => staticOptionsFor(id).len,
    };
}

pub fn optionAt(snapshot: *const Snapshot, id: SettingId, index: usize) ?[]const u8 {
    if (id == .effort) {
        if (index >= optionCount(snapshot, id)) return null;
        if (index == 0) return "default";
        return snapshot.reasoning_efforts.values[index - 1].displayLabel();
    }
    if (projectRow(id)) |key| {
        const row = (snapshot.project orelse return null).row(key);
        if (index >= row.count) return null;
        return row.persisted[index].slice();
    }
    if (index >= optionCount(snapshot, id)) return null;
    const options = staticOptionsFor(id);
    return options[index];
}

fn cycleChange(snapshot: *const Snapshot, id: SettingId, delta: i32) ?Change {
    const count = optionCount(snapshot, id);
    if (count == 0) return null;
    const current: i32 = @intCast(selectedOptionIndex(snapshot, id) orelse 0);
    const count_signed: i32 = @intCast(count);
    var next = current + delta;
    while (next < 0) next += count_signed;
    while (next >= count_signed) next -= count_signed;
    return changeAt(snapshot, id, @intCast(next));
}

pub fn selectedOptionIndex(snapshot: *const Snapshot, id: SettingId) ?usize {
    const current = snapshot.*.value(id);
    var index: usize = 0;
    while (index < optionCount(snapshot, id)) : (index += 1) {
        const option = optionAt(snapshot, id, index).?;
        if (std.ascii.eqlIgnoreCase(option, current)) return index;
    }
    return null;
}

pub fn changeAt(snapshot: *const Snapshot, id: SettingId, option_index: usize) ?Change {
    return .{
        .setting = id,
        .value = optionAt(snapshot, id, option_index) orelse return null,
    };
}

fn staticOptionsFor(id: SettingId) []const []const u8 {
    return switch (id) {
        .model, .review_model, .code_llm_model, .effort, .compaction_trigger_k => &.{},
        .max_agent_steps, .max_tool_result_bytes, .project_context => &.{},

        .computer_use,
        .computer_virtual_desktop,
        .auto_compaction,
        .fast_mode,
        .progress_tracker,
        .telemetry_content,
        .prompt_correction,
        .speculation,
        .file_snapshots,
        .update_check,
        .prompt_history,
        .daemon_autostart,
        => &on_off_options,
        .sound_level => &sound_level_options,
        .theme => &.{ "auto", "light", "dark" },
        .permission_mode => &permission_options,
        inline else => |choice| &@FieldType(Snapshot, @tagName(choice)).names,
    };
}

test "image archive and code settings only appear in their active mode" {
    const defaults: Snapshot = .{};
    const active: Snapshot = .{ .compaction = .snapcompact, .tool_call_mode = .code };
    for ([_]SettingId{ .snapcompact_overflow, .code_language, .code_llm_model }) |id| {
        try std.testing.expect(rowAt(defaults, spec_index[@intFromEnum(id)]) == null);
        try std.testing.expect(rowAt(active, spec_index[@intFromEnum(id)]) != null);
        try std.testing.expectEqual(@as(usize, 0), filteredCount(defaults, .all, @tagName(id)));
        try std.testing.expectEqual(id, itemAt(active, .all, @tagName(id), 1).?.id);
    }
}

fn conditionVisible(snapshot: Snapshot, spec: Spec) bool {
    const parent = spec.parent orelse return true;
    return switch (parent) {
        .compaction, .tool_call_mode => childrenActive(snapshot, parent),
        else => true,
    };
}

/// A child of an inactive parent is hidden unless the query finds it. A
/// parent is listed when it matches or when any of its children is listed,
/// so a found child always appears under its parent and toggling that parent
/// from a search keeps both rows (and the selection) in place.
fn rowListed(snapshot: Snapshot, index: usize, category: Category, query: []const u8) bool {
    const spec = specs[index];
    if (!conditionVisible(snapshot, spec)) return false;
    if (spec.category == .project and snapshot.project == null) return false;
    if (category != .all and spec.category != category) return false;
    if (spec.parent) |parent| {
        if (!childrenActive(snapshot, parent) and !hasQueryTokens(query)) return false;
        return matchesQuery(snapshot, spec, query);
    }
    if (matchesQuery(snapshot, spec, query)) return true;
    var child = index + 1;
    while (child < specs.len and specs[child].parent == spec.id) : (child += 1) {
        if (rowListed(snapshot, child, category, query)) return true;
    }
    return false;
}

fn firstDirectMatch(snapshot: Snapshot, category: Category, query: []const u8) usize {
    var display_index: usize = 0;
    var first_description_match: ?usize = null;
    for (specs, 0..) |spec, index| {
        if (!rowListed(snapshot, index, category, query)) continue;
        if (matchesNameQuery(snapshot, spec, query)) return display_index;
        if (first_description_match == null and matchesQuery(snapshot, spec, query)) first_description_match = display_index;
        display_index += 1;
    }
    return first_description_match orelse 0;
}

fn matchesNameQuery(snapshot: Snapshot, spec: Spec, query: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (tokens.next()) |token| {
        if (std.ascii.indexOfIgnoreCase(spec.label, token) == null and
            std.ascii.indexOfIgnoreCase(snapshot.label(spec), token) == null and
            std.ascii.indexOfIgnoreCase(@tagName(spec.id), token) == null) return false;
    }
    return true;
}

fn hasQueryTokens(query: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, query, " \t\r\n");
    return tokens.next() != null;
}

fn matchesQuery(snapshot: Snapshot, spec: Spec, query: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (tokens.next()) |token| {
        if (!tokenMatches(snapshot, spec, token)) return false;
    }
    return true;
}

fn tokenMatches(snapshot: Snapshot, spec: Spec, token: []const u8) bool {
    // The English label stays searchable in every locale.
    if (std.ascii.indexOfIgnoreCase(spec.label, token) != null or
        std.ascii.indexOfIgnoreCase(snapshot.label(spec), token) != null or
        std.ascii.indexOfIgnoreCase(snapshot.description(spec), token) != null or
        std.ascii.indexOfIgnoreCase(snapshot.value(spec.id), token) != null or
        std.ascii.indexOfIgnoreCase(snapshot.displayValue(spec.id), token) != null or
        std.ascii.indexOfIgnoreCase(@tagName(spec.id), token) != null or
        (spec.id == .review_model and snapshot.review_model == null and
            std.ascii.indexOfIgnoreCase(snapshot.review_model_default, token) != null) or
        (spec.id == .code_llm_model and snapshot.code_llm_model == null and
            std.ascii.indexOfIgnoreCase(snapshot.model, token) != null)) return true;
    const index = selectedOptionIndex(&snapshot, spec.id) orelse return false;
    const description = optionDescription(&snapshot, spec.id, index) orelse return false;
    return std.ascii.indexOfIgnoreCase(description, token) != null;
}

fn onOff(value: bool) []const u8 {
    return if (value) "on" else "off";
}

pub fn notificationLevel(turn_end: bool, attention_required: bool, max: bool) []const u8 {
    if (!turn_end and !attention_required) return "off";
    if (turn_end and attention_required) return if (max) "max" else "on";
    return "custom";
}

fn updateWindowStart(start: usize, count: usize, selected: usize, visible: u16) usize {
    const width: usize = @max(visible, 1);
    if (count <= width) return 0;
    if (selected < start) return selected;
    if (selected >= start + width) return selected - width + 1;
    return @min(start, count - width);
}

/// Parse the numeric editor's thousands-of-tokens value; empty restores default.
pub fn parseCompactionTriggerK(input: []const u8) error{InvalidCompactionTrigger}!?u32 {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (trimmed) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidCompactionTrigger;
    }
    const value = std.fmt.parseInt(u32, trimmed, 10) catch return error.InvalidCompactionTrigger;
    if (value == 0 or value > 10000) return error.InvalidCompactionTrigger;
    return value;
}

test "compaction trigger numeric input validates thousands and default reset" {
    try std.testing.expectEqual(@as(?u32, null), try parseCompactionTriggerK(" \t"));
    try std.testing.expectEqual(@as(?u32, 120), try parseCompactionTriggerK(" 120 "));
    try std.testing.expectEqual(@as(?u32, 1), try parseCompactionTriggerK("1"));
    try std.testing.expectEqual(@as(?u32, 10000), try parseCompactionTriggerK("10000"));
    for ([_][]const u8{ "0", "10001", "-1", "+1", "1.5", "120k", "80%", "abc", "4294967296" }) |input| {
        try std.testing.expectError(error.InvalidCompactionTrigger, parseCompactionTriggerK(input));
    }
}

test "update_check settings default on and expose a localized advanced toggle" {
    const defaults: Snapshot = .{};
    try std.testing.expectEqualStrings("on", defaults.value(.update_check));
    try std.testing.expectEqual(@as(usize, 2), optionCount(&defaults, .update_check));
    try std.testing.expectEqualStrings("off", optionAt(&defaults, .update_check, 0).?);
    try std.testing.expectEqualStrings("on", optionAt(&defaults, .update_check, 1).?);
    try std.testing.expectEqualStrings("off", cycleChange(&defaults, .update_check, 1).?.value);
    try std.testing.expectEqual(@as(usize, 1), filteredCount(defaults, .advanced, "update_check"));
    try std.testing.expectEqual(@as(usize, 0), filteredCount(defaults, .project, "update_check"));
    const row = itemAt(defaults, .advanced, "update_check", 0).?;
    try std.testing.expectEqual(SettingId.update_check, row.id);
    const disabled: Snapshot = .{ .update_check = false };
    try std.testing.expectEqualStrings("off", disabled.value(.update_check));
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const localized: Snapshot = .{ .locale = locale };
        try std.testing.expect(optionDescription(&localized, .update_check, 0).?.len > 0);
        try std.testing.expect(optionDescription(&localized, .update_check, 1).?.len > 0);
    }
    var menu: Menu = .{};
    menu.open();
    try std.testing.expect(menu.update_check);
}

test "compaction settings rows show values gate trigger and never cycle numbers" {
    const defaults: Snapshot = .{};
    try std.testing.expectEqualStrings("on", defaults.value(.auto_compaction));
    try std.testing.expectEqualStrings("default", defaults.value(.compaction_trigger_k));
    try std.testing.expectEqual(@as(usize, 2), optionCount(&defaults, .auto_compaction));
    try std.testing.expectEqualStrings("off", optionAt(&defaults, .auto_compaction, 0).?);
    try std.testing.expectEqualStrings("on", optionAt(&defaults, .auto_compaction, 1).?);
    try std.testing.expectEqual(@as(usize, 0), optionCount(&defaults, .compaction_trigger_k));
    try std.testing.expect(cycleChange(&defaults, .compaction_trigger_k, 1) == null);
    try std.testing.expect(cycleChange(&defaults, .compaction_trigger_k, -1) == null);
    try std.testing.expect(unavailableReason(defaults, .compaction_trigger_k) == null);
    const custom: Snapshot = .{ .compaction_trigger_k = "120k" };
    try std.testing.expectEqualStrings("120k", custom.value(.compaction_trigger_k));
    const off: Snapshot = .{ .auto_compaction = false, .compaction_trigger_k = "120k" };
    try std.testing.expect(!childrenActive(off, .auto_compaction));
    try std.testing.expectEqualStrings("requires Automatic compaction", unavailableReason(off, .compaction_trigger_k).?);
    try std.testing.expect(rejectedChange(off, .{ .setting = .compaction_trigger_k, .value = "120" }) != null);
    try std.testing.expectEqual(@as(usize, 0), filteredCount(off, .agent, "trigger-not-matched"));
    const trigger = itemAt(off, .agent, "compaction_trigger_k", 1).?;
    try std.testing.expectEqual(SettingId.compaction_trigger_k, trigger.id);
    try std.testing.expect(trigger.child);
    try std.testing.expect(trigger.unavailable != null);
}

test "settings search selects named prompt history before incidental descriptions" {
    const snapshot: Snapshot = .{};
    var menu: Menu = .{};
    menu.open();
    const query = "prompt history";
    menu.resetForQuery(&snapshot, query);
    try std.testing.expectEqual(SettingId.prompt_history, menu.selectedItem(&snapshot, query).?.id);
    try std.testing.expect(!menu.previewSelectedOption(&snapshot, query, -1));
    const change = menu.changeSelectedOption(&snapshot, query, -1).?;
    try std.testing.expectEqual(SettingId.prompt_history, change.setting);
    try std.testing.expectEqualStrings("off", change.value);

    for (std.enums.values(i18n.Locale)) |locale| {
        const localized: Snapshot = .{ .locale = locale };
        for ([_][]const u8{ query, "prompt_history", localized.rowLabel(.prompt_history) }) |name| {
            menu.resetForQuery(&localized, name);
            try std.testing.expectEqual(SettingId.prompt_history, menu.selectedItem(&localized, name).?.id);
        }
    }
}

test "telemetry content setting exposes independent content consent" {
    for ([_]bool{ false, true }) |content| {
        const snapshot: Snapshot = .{ .telemetry_content = content };
        try std.testing.expectEqualStrings(if (content) "on" else "off", snapshot.value(.telemetry_content));
        try std.testing.expect(blockedReason(snapshot, .telemetry_content) == null);
        try std.testing.expectEqualStrings("off", optionAt(&snapshot, .telemetry_content, 0).?);
        try std.testing.expectEqualStrings("on", optionAt(&snapshot, .telemetry_content, 1).?);
        try std.testing.expect(optionDescription(&snapshot, .telemetry_content, 0) == null);
    }
}

test "project rows list only with a loaded view and keep a shadowed custom value selectable" {
    const hidden: Snapshot = .{};
    try std.testing.expectEqual(@as(usize, 0), filteredCount(hidden, .project, ""));

    var view: ProjectView = .{};
    view.init(.en, .{ .max_agent_steps = 73 }, .{ .max_agent_steps = 200 }, .{ .max_agent_steps = .profile_workspace });
    const snapshot: Snapshot = .{ .project = &view };
    try std.testing.expectEqual(@as(usize, 3), filteredCount(snapshot, .project, ""));
    try std.testing.expectEqual(SettingId.max_agent_steps, itemAt(snapshot, .project, "", 0).?.id);
    try std.testing.expectEqual(SettingId.project_context, itemAt(snapshot, .project, "", 2).?.id);

    // unset unlimited 25 50 73 100 200 500: the raw custom 73 sits in order and
    // the effective preset 200 is not duplicated.
    const expected = [_][]const u8{ "unset", "0", "25", "50", "73", "100", "200", "500" };
    try std.testing.expectEqual(expected.len, optionCount(&snapshot, .max_agent_steps));
    for (expected, 0..) |value, index| try std.testing.expectEqualStrings(value, optionAt(&snapshot, .max_agent_steps, index).?);
    try std.testing.expectEqualStrings("unlimited", optionLabel(&snapshot, .max_agent_steps, 1).?);
    try std.testing.expectEqual(@as(usize, 4), selectedOptionIndex(&snapshot, .max_agent_steps).?);
    try std.testing.expectEqualStrings("Effective: 200 (from profile workspace settings; overrides project)", projectEffectiveText(&snapshot, .max_agent_steps).?);
    try std.testing.expectEqualStrings("Effective: 64 KiB (built-in default)", projectEffectiveText(&snapshot, .max_tool_result_bytes).?);
    try std.testing.expectEqualStrings("Effective: on (built-in default)", projectEffectiveText(&snapshot, .project_context).?);
}

test "project rows preview before Enter and map unset to a deleting patch" {
    var view: ProjectView = .{};
    view.init(.en, .{ .max_tool_result_bytes = 3000 }, .{ .max_tool_result_bytes = 3000, .context = false }, .{
        .max_tool_result_bytes = .project,
        .context = .profile_workspace,
    });
    const snapshot: Snapshot = .{ .project = &view };
    try std.testing.expect(hasDescribedOptions(.project_context));
    try std.testing.expectEqualStrings("unset", snapshot.value(.project_context));
    try std.testing.expectEqualStrings("Effective: off (from profile workspace settings)", projectEffectiveText(&snapshot, .project_context).?);
    // A raw custom value below the first preset sorts right after `unset`.
    try std.testing.expectEqual(@as(usize, 1), selectedOptionIndex(&snapshot, .max_tool_result_bytes).?);
    try std.testing.expectEqualStrings("3000", snapshot.value(.max_tool_result_bytes));
    try std.testing.expectEqualStrings("3000 B", snapshot.displayValue(.max_tool_result_bytes));
    try std.testing.expectEqualStrings("16 KiB", optionLabel(&snapshot, .max_tool_result_bytes, 2).?);
    try std.testing.expectEqualStrings("1 MiB", optionLabel(&snapshot, .max_tool_result_bytes, 7).?);
    try std.testing.expectEqualStrings("Effective: 3000 B (from project .reirin.json)", projectEffectiveText(&snapshot, .max_tool_result_bytes).?);

    var menu: Menu = .{};
    menu.open();
    menu.category = .project;
    menu.selected_index = 2;
    // Right from unset only previews `off`; nothing is applied until Enter.
    try std.testing.expect(menu.previewSelectedOption(&snapshot, "", 1));
    try std.testing.expectEqual(@as(?usize, 1), menu.preview_option);
    const change = menu.takePreviewChange(&snapshot, "").?;
    try std.testing.expectEqual(SettingId.project_context, change.setting);
    try std.testing.expectEqualStrings("off", change.value);
    try std.testing.expectEqual(@as(?bool, false), projectPatch(change).?.context);
    try std.testing.expectEqual(@as(?bool, null), projectPatch(.{ .setting = .project_context, .value = "unset" }).?.context);
    try std.testing.expectEqual(@as(?usize, null), projectPatch(.{ .setting = .max_agent_steps, .value = "unset" }).?.max_agent_steps);
    try std.testing.expectEqual(@as(?usize, 0), projectPatch(.{ .setting = .max_agent_steps, .value = "0" }).?.max_agent_steps);
    try std.testing.expect(projectPatch(.{ .setting = .project_context, .value = "maybe" }) == null);
    try std.testing.expect(projectPatch(.{ .setting = .model, .value = "unset" }) == null);
}

test "host catalog enumeration retains gated children and profile autostart" {
    const snapshot: Snapshot = .{ .locale = .ja, .prompt_correction = false };
    var autostart_seen = false;
    for (0..specCount()) |index| {
        const spec = specAt(index).?;
        const row = rowAt(snapshot, index) orelse continue;
        try std.testing.expectEqual(spec.id, row.id);
        if (row.id == .daemon_autostart) {
            autostart_seen = true;
            try std.testing.expectEqual(Category.advanced, row.category);
            try std.testing.expectEqualStrings("ログイン時に起動", row.label);
            try std.testing.expectEqualStrings("off", row.value);
            try std.testing.expectEqualStrings("on", optionAt(&snapshot, row.id, 1).?);
            try std.testing.expect(optionDescription(&snapshot, row.id, 1) == null);
            try std.testing.expect(projectPatch(.{ .setting = row.id, .value = "on" }) == null);
        }
    }
    try std.testing.expect(autostart_seen);
    try std.testing.expect(rowAt(snapshot, specCount()) == null);
}

test "autostart read failure stays unavailable instead of pretending disabled" {
    const snapshot: Snapshot = .{ .locale = .zh, .daemon_autostart_read_failed = true };
    try std.testing.expectEqualStrings("unavailable", snapshot.value(.daemon_autostart));
    try std.testing.expectEqualStrings("无法读取登录时启动的设置", snapshot.displayValue(.daemon_autostart));
    try std.testing.expect(unavailableReason(snapshot, .daemon_autostart) != null);
    try std.testing.expect(rejectedChange(snapshot, .{ .setting = .daemon_autostart, .value = "on" }) != null);
    try std.testing.expect(rejectedChange(snapshot, .{ .setting = .daemon_autostart, .value = "off" }) != null);
}

test "semantic settings labels and values render independently of snapshot locale" {
    const snapshots = [_]Snapshot{
        .{},
        .{
            .language = .en,
            .effort = "high",
            .permission_mode = "full-access",
            .sound_level = "max",
            .animations = .subtle,
            .update_check = false,
        },
        .{
            .language = .zh,
            .model = "on",
            .review_model = "default",
            .effort = "provider-future-tier",
            .compaction_trigger_k = "120k",
            .daemon_autostart_read_failed = true,
            .code_llm_model = "default",
        },
        .{ .language = .ja },
    };
    for (snapshots) |snapshot| {
        for (std.enums.values(SettingId)) |id| {
            var japanese = snapshot;
            japanese.locale = .ja;
            const label = japanese.rowLabelText(id);
            const value = japanese.displayValueText(id);
            for (std.enums.values(i18n.Locale)) |locale| {
                var localized = snapshot;
                localized.locale = locale;
                const label_bytes = try label.render(std.testing.allocator, locale);
                defer std.testing.allocator.free(label_bytes);
                const value_bytes = try value.render(std.testing.allocator, locale);
                defer std.testing.allocator.free(value_bytes);
                try std.testing.expectEqualStrings(localized.rowLabel(id), label_bytes);
                // The terminal keeps English command spelling, raw Japanese tokens and a zh
                // override; the semantic value must only be independent of the snapshot locale.
                const own = try localized.displayValueText(id).render(std.testing.allocator, locale);
                defer std.testing.allocator.free(own);
                try std.testing.expectEqualStrings(own, value_bytes);
                if (value == .literal) try std.testing.expectEqualStrings(localized.displayValue(id), value_bytes);
            }
        }
    }
}

test "semantic model ids and unknown efforts stay literal even when matching message values" {
    const snapshot: Snapshot = .{
        .locale = .zh,
        .model = "on",
        .review_model = "default",
        .effort = "provider-future-tier",
    };
    for ([_]SettingId{ .model, .review_model, .effort }) |id| {
        const value = snapshot.displayValueText(id);
        try std.testing.expect(value == .literal);
        try std.testing.expectEqualStrings(snapshot.value(id), value.literal);
        for (std.enums.values(i18n.Locale)) |locale| {
            const bytes = try value.render(std.testing.allocator, locale);
            defer std.testing.allocator.free(bytes);
            try std.testing.expectEqualStrings(snapshot.value(id), bytes);
        }
    }
}

test "semantic settings rejection notices match byte projections" {
    const snapshots = [_]Snapshot{
        .{},
        .{ .permission_mode = "auto", .prompt_correction = true, .computer_use = true },
        .{ .auto_compaction = false, .daemon_autostart_read_failed = true },
    };
    for (snapshots) |snapshot| {
        for (std.enums.values(SettingId)) |id| {
            for ([_][]const u8{ "on", "off", "manual", "default" }) |value| {
                const change: Change = .{ .setting = id, .value = value };
                const notice = rejectedChangeText(snapshot, change);
                for (std.enums.values(i18n.Locale)) |locale| {
                    var localized = snapshot;
                    localized.locale = locale;
                    const expected = rejectedChange(localized, change);
                    try std.testing.expectEqual(expected == null, notice == null);
                    if (notice) |text| {
                        const bytes = try text.render(std.testing.allocator, locale);
                        defer std.testing.allocator.free(bytes);
                        try std.testing.expectEqualStrings(expected.?, bytes);
                    }
                }
            }
        }
    }
}

test "semantic project values and effective sources remain localizable across views" {
    const cases = [_]struct {
        raw: project_settings.Values,
        effective: ProjectEffective,
        english_values: [3][]const u8,
        english_effective: [3][]const u8,
    }{
        .{ .raw = .{}, .effective = .{}, .english_values = .{ "Unset", "Unset", "Unset" }, .english_effective = .{ "Unlimited", "64 KiB", "On" } },
        .{
            .raw = .{ .max_agent_steps = 0, .max_tool_result_bytes = 1024 * 1024, .context = false },
            .effective = .{ .max_agent_steps = 0, .max_tool_result_bytes = 1024 * 1024, .context = false },
            .english_values = .{ "Unlimited", "1 MiB", "Off" },
            .english_effective = .{ "Unlimited", "1 MiB", "Off" },
        },
        .{
            .raw = .{ .max_agent_steps = 73, .max_tool_result_bytes = 3000, .context = true },
            .effective = .{ .max_agent_steps = 200, .max_tool_result_bytes = 32 * 1024, .context = false },
            .english_values = .{ "73", "3000 B", "On" },
            .english_effective = .{ "200", "32 KiB", "Off" },
        },
    };
    for (cases) |case| {
        for (std.enums.values(ProjectSource)) |source| {
            const sources: ProjectSources = .{ .max_agent_steps = source, .max_tool_result_bytes = source, .context = source };
            var view: ProjectView = .{};
            view.init(.en, case.raw, case.effective, sources);
            const snapshot: Snapshot = .{ .project = &view };
            try std.testing.expect(projectEffectiveNoticeText(&snapshot, .model) == null);
            for ([_]SettingId{ .max_agent_steps, .max_tool_result_bytes, .project_context }, 0..) |id, index| {
                const value = snapshot.displayValueText(id);
                const notice = projectEffectiveNoticeText(&snapshot, id).?;
                try std.testing.expect(notice == .catalog);
                try std.testing.expect(notice.catalog.args[0] == .text);
                try std.testing.expect(notice.catalog.args[1] == .text);
                for (std.enums.values(i18n.Locale)) |locale| {
                    var localized_view: ProjectView = .{};
                    localized_view.init(locale, case.raw, case.effective, sources);
                    const localized: Snapshot = .{ .locale = locale, .project = &localized_view };
                    const value_bytes = try value.render(std.testing.allocator, locale);
                    defer std.testing.allocator.free(value_bytes);
                    const notice_bytes = try notice.render(std.testing.allocator, locale);
                    defer std.testing.allocator.free(notice_bytes);
                    if (locale == .en) {
                        try std.testing.expectEqualStrings(case.english_values[index], value_bytes);
                        const overridden = source != .project and source != .built_in and case.raw.max_agent_steps != null;
                        var expected_buf: [256]u8 = undefined;
                        const expected = try std.fmt.bufPrint(&expected_buf, "Effective: {s} ({s}{s})", .{
                            case.english_effective[index], projectSourceLabel(.en, source), if (overridden) "; overrides project" else "",
                        });
                        try std.testing.expectEqualStrings(expected, notice_bytes);
                    } else {
                        try std.testing.expectEqualStrings(localized.displayValue(id), value_bytes);
                        try std.testing.expectEqualStrings(projectEffectiveText(&localized, id).?, notice_bytes);
                    }
                }
            }
        }
    }
    const no_project: Snapshot = .{};
    try std.testing.expect(projectEffectiveNoticeText(&no_project, .max_agent_steps) == null);
}

test "code_llm_model catalog gates the picker under code mode and displays the active default" {
    var snapshot: Snapshot = .{ .model = "session-model" };
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("default (session-model)", snapshot.codeLlmModelDisplay(&buf));
    try std.testing.expect(rejectedChange(snapshot, .{ .setting = .code_llm_model, .value = "chosen-model" }) != null);
    try std.testing.expectEqual(@as(usize, 0), filteredCount(snapshot, .agent, "code_llm_model"));
    snapshot.tool_call_mode = .code;
    try std.testing.expect(unavailableReason(snapshot, .code_llm_model) == null);
    try std.testing.expect(rejectedChange(snapshot, .{ .setting = .code_llm_model, .value = "chosen-model" }) == null);
    try std.testing.expectEqual(@as(usize, 0), optionCount(&snapshot, .code_llm_model));
    snapshot.code_llm_model = "chosen-model";
    snapshot.code_llm_model_provider = "route";
    try std.testing.expectEqualStrings("chosen-model  on route", snapshot.codeLlmModelDisplay(&buf));
    snapshot.locale = .ja;
    try std.testing.expectEqualStrings("chosen-model", snapshot.displayValue(.code_llm_model));
}
