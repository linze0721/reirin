const std = @import("std");
const i18n = @import("i18n.zig");
const display_width = @import("../shared/display_width.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const marker = "_reirin_localized";
const Invalid = error{InvalidLocalizedText};
const WriteError = Invalid || std.Io.Writer.Error;
const RenderError = Invalid || Allocator.Error;

/// The names are the message-module basenames, not translated display labels.
pub const Catalog = enum {
    acp,
    agent_presentation,
    app_auth,
    app_commands,
    app_input,
    app_render,
    app_runtime,
    app_sessions,
    app_settings,
    app_skills,
    auth_browser,
    cli,
    commands,
    composer,
    config,
    gateway_login,
    mcp,
    mcp_commands,
    output,
    permissions,
    settings,
    subagent,
    tools,
    ui_approval,
    ui_crew,
    ui_footer,
    ui_footer_menu,
    ui_misc,
    ui_picker_menus,
    ui_transcript,
};

pub const Arg = union(enum) {
    string: []const u8,
    integer: i64,
    unsigned: u64,
    float: f64,
    boolean: bool,
    text: LocalizedText,

    pub fn jsonStringify(self: Arg, writer: *std.json.Stringify) std.json.Stringify.Error!void {
        // JSON has no representation for non-finite numbers.
        if (self == .float and !std.math.isFinite(self.float)) return error.WriteFailed;
        switch (self) {
            inline else => |value| try writer.write(value),
        }
    }
};

pub const Message = struct {
    catalog: Catalog,
    id: []const u8,
    args: []const Arg = &.{},
};

/// One aligned `label  value` row. An empty label continues the previous row;
/// a gap row is one blank line between groups.
pub const Row = struct {
    label: LocalizedText = .{ .literal = "" },
    value: LocalizedText = .{ .literal = "" },
    gap: bool = false,
};

/// Cells between the widest rendered label and the value column.
const row_column_gap = 2;

/// Semantic presentation metadata stays independent of each connection's locale.
/// Literal bytes (including user/provider text) are never recognized by content.
pub const LocalizedText = union(enum) {
    literal: []const u8,
    catalog: Message,
    concat: []const LocalizedText,
    /// Rows align on the display width of their labels in the rendering
    /// locale, so alignment is computed only at the connection boundary.
    rows: []const Row,
    presentation: []const LocalizedText,

    /// Borrow a literal or an unformatted catalog entry without allocating.
    /// Null means the text needs rendering.
    pub fn plainText(self: LocalizedText, locale: i18n.Locale) Invalid!?[]const u8 {
        return switch (self) {
            .literal => |bytes| bytes,
            .catalog => |message| blk: {
                const template = try templateFor(message, locale);
                break :blk if (!template.formatted and message.args.len == 0) template.bytes else null;
            },
            .concat, .rows => null,
            .presentation => |pair| pair[0].plainText(locale),
        };
    }

    /// The caller owns the returned bytes, including for literal values.
    pub fn render(self: LocalizedText, alloc: Allocator, locale: i18n.Locale) RenderError![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        self.writeTo(alloc, &out.writer, locale) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.InvalidLocalizedText => return error.InvalidLocalizedText,
        };
        return out.toOwnedSlice();
    }

    /// Copies every borrowed byte string, argument slice, and concatenation part.
    /// An arena is convenient for retaining this value with its owning event.
    pub fn clone(self: LocalizedText, alloc: Allocator) Allocator.Error!LocalizedText {
        return switch (self) {
            .literal => |bytes| .{ .literal = try alloc.dupe(u8, bytes) },
            .catalog => |message| blk: {
                const id = try alloc.dupe(u8, message.id);
                errdefer alloc.free(id);
                const args = try alloc.alloc(Arg, message.args.len);
                errdefer alloc.free(args);
                var copied: usize = 0;
                errdefer for (args[0..copied]) |arg| freeArg(alloc, arg);
                for (message.args, args) |arg, *dest| {
                    dest.* = switch (arg) {
                        .string => |bytes| .{ .string = try alloc.dupe(u8, bytes) },
                        .text => |value| .{ .text = try value.clone(alloc) },
                        else => arg,
                    };
                    copied += 1;
                }
                break :blk .{ .catalog = .{ .catalog = message.catalog, .id = id, .args = args } };
            },
            .concat => |parts| blk: {
                const result = try alloc.alloc(LocalizedText, parts.len);
                errdefer alloc.free(result);
                var copied: usize = 0;
                errdefer for (result[0..copied]) |part| part.deinit(alloc);
                for (parts, result) |part, *dest| {
                    dest.* = try part.clone(alloc);
                    copied += 1;
                }
                break :blk .{ .concat = result };
            },
            .rows => |rows| blk: {
                const result = try alloc.alloc(Row, rows.len);
                errdefer alloc.free(result);
                var copied: usize = 0;
                errdefer for (result[0..copied]) |row| freeRow(alloc, row);
                for (rows, result) |row, *dest| {
                    const label = try row.label.clone(alloc);
                    errdefer label.deinit(alloc);
                    dest.* = .{ .label = label, .value = try row.value.clone(alloc), .gap = row.gap };
                    copied += 1;
                }
                break :blk .{ .rows = result };
            },
            .presentation => |pair| blk: {
                const result = try alloc.alloc(LocalizedText, 2);
                errdefer alloc.free(result);
                result[0] = try pair[0].clone(alloc);
                errdefer result[0].deinit(alloc);
                result[1] = try pair[1].clone(alloc);
                break :blk .{ .presentation = result };
            },
        };
    }

    pub fn jsonStringify(self: LocalizedText, writer: *std.json.Stringify) std.json.Stringify.Error!void {
        switch (self) {
            .literal => |bytes| try writer.write(bytes),
            .catalog => |message| try writer.write(.{ ._reirin_localized = .{
                .catalog = @tagName(message.catalog),
                .id = message.id,
                .args = message.args,
            } }),
            .concat => |parts| try writer.write(.{ ._reirin_localized = .{ .parts = parts } }),
            .presentation => |pair| try writer.write(.{ ._reirin_localized = .{ .display = pair[0], .terminal = pair[1] } }),
            .rows => |rows| {
                try writer.beginObject();
                try writer.objectField(marker);
                try writer.beginObject();
                try writer.objectField("rows");
                try writer.beginArray();
                for (rows) |row| {
                    if (row.gap) {
                        try writer.write(.{ .gap = true });
                    } else {
                        try writer.write(.{ .label = row.label, .value = row.value });
                    }
                }
                try writer.endArray();
                try writer.endObject();
                try writer.endObject();
            },
        }
    }

    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!LocalizedText {
        // The dynamic parser owns its strings in the same parsing arena.
        const value = try std.json.innerParse(Value, alloc, source, options);
        return parseValue(alloc, value, .borrow) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // std.json's public error set cannot carry domain-specific errors.
            error.InvalidLocalizedText => return error.UnexpectedToken,
        };
    }

    pub fn jsonParseFromValue(alloc: Allocator, value: Value, _: std.json.ParseOptions) std.json.ParseFromValueError!LocalizedText {
        return parseValue(alloc, value, .own) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLocalizedText => return error.UnexpectedToken,
        };
    }

    fn writeTo(self: LocalizedText, alloc: Allocator, writer: *std.Io.Writer, locale: i18n.Locale) WriteError!void {
        switch (self) {
            .literal => |bytes| try writer.writeAll(bytes),
            .catalog => |message| try writeMessage(writer, alloc, message, locale),
            .concat => |parts| for (parts) |part| try part.writeTo(alloc, writer, locale),
            .rows => |rows| try writeRows(alloc, writer, rows, locale),
            .presentation => |pair| try pair[0].writeTo(alloc, writer, locale),
        }
    }

    fn validate(self: LocalizedText, locale: i18n.Locale) Invalid!void {
        switch (self) {
            .literal => {},
            .catalog => |message| writeMessage(null, null, message, locale) catch |err| switch (err) {
                error.InvalidLocalizedText => return error.InvalidLocalizedText,
                error.WriteFailed => unreachable,
            },
            .concat => |parts| for (parts) |part| try part.validate(locale),
            .rows => |rows| for (rows) |row| {
                try row.label.validate(locale);
                try row.value.validate(locale);
            },
            .presentation => |pair| for (pair) |wording| try wording.validate(locale),
        }
    }

    /// Releases a value returned by clone; borrowed text/format values are not owned.
    pub fn deinit(self: LocalizedText, alloc: Allocator) void {
        switch (self) {
            .literal => |bytes| alloc.free(bytes),
            .catalog => |message| {
                alloc.free(message.id);
                for (message.args) |arg| freeArg(alloc, arg);
                alloc.free(message.args);
            },
            .concat => |parts| {
                for (parts) |part| part.deinit(alloc);
                alloc.free(parts);
            },
            .rows => |rows| {
                for (rows) |row| freeRow(alloc, row);
                alloc.free(rows);
            },
            .presentation => |pair| {
                for (pair) |wording| wording.deinit(alloc);
                alloc.free(pair);
            },
        }
    }
};

fn freeRow(alloc: Allocator, row: Row) void {
    row.label.deinit(alloc);
    row.value.deinit(alloc);
}

/// Writes every row as `label<pad>  value\n`, padding to the widest label as
/// rendered in `locale`. Trailing gaps are dropped; a gap is one blank line.
fn writeRows(alloc: Allocator, writer: *std.Io.Writer, all_rows: []const Row, locale: i18n.Locale) WriteError!void {
    var rows = all_rows;
    while (rows.len > 0 and rows[rows.len - 1].gap) rows = rows[0 .. rows.len - 1];
    const labels = alloc.alloc([]u8, rows.len) catch return error.WriteFailed;
    defer alloc.free(labels);
    var rendered: usize = 0;
    defer for (labels[0..rendered]) |label| alloc.free(label);
    var width: usize = 0;
    for (rows, labels) |row, *label| {
        label.* = if (row.gap) &.{} else row.label.render(alloc, locale) catch |err| switch (err) {
            error.OutOfMemory => return error.WriteFailed,
            error.InvalidLocalizedText => return error.InvalidLocalizedText,
        };
        rendered += 1;
        width = @max(width, display_width.visibleWidth(label.*));
    }
    for (rows, labels) |row, label| {
        if (!row.gap) {
            const value = row.value.render(alloc, locale) catch |err| switch (err) {
                error.OutOfMemory => return error.WriteFailed,
                error.InvalidLocalizedText => return error.InvalidLocalizedText,
            };
            defer alloc.free(value);
            try writer.writeAll(label);
            if (value.len > 0) {
                try writer.splatByteAll(' ', width - display_width.visibleWidth(label) + row_column_gap);
                try writer.writeAll(value);
            }
        }
        try writer.writeByte('\n');
    }
}

/// Selects display or terminal wording late, using the connection's presentation.
pub fn forPresentation(pair: *const [2]LocalizedText) LocalizedText {
    return .{ .presentation = pair };
}

/// Both input values must outlive the returned wording.
pub fn withTerminal(alloc: Allocator, display: LocalizedText, terminal: LocalizedText) Allocator.Error!LocalizedText {
    const pair = try alloc.create([2]LocalizedText);
    pair.* = .{ display, terminal };
    return forPresentation(pair);
}

pub fn text(catalog: Catalog, id: []const u8) LocalizedText {
    return .{ .catalog = .{ .catalog = catalog, .id = id } };
}

pub fn format(catalog: Catalog, id: []const u8, args: []const Arg) LocalizedText {
    return .{ .catalog = .{ .catalog = catalog, .id = id, .args = args } };
}

/// Converts a typed tuple to independently owned metadata in the caller's arena.
pub fn formatTuple(alloc: Allocator, catalog: Catalog, comptime id: []const u8, args: anytype) RenderError!LocalizedText {
    const T = @TypeOf(args);
    if (@typeInfo(T) != .@"struct" or !@typeInfo(T).@"struct".is_tuple)
        @compileError("localized format arguments must be a tuple");
    const fields = std.meta.fields(T);
    const converted = try alloc.alloc(Arg, fields.len);
    errdefer alloc.free(converted);
    var copied: usize = 0;
    errdefer for (converted[0..copied]) |arg| freeArg(alloc, arg);
    inline for (fields, 0..) |field, index| {
        converted[index] = try tupleArg(alloc, @field(args, field.name));
        copied += 1;
    }
    const owned_id = try alloc.dupe(u8, id);
    errdefer alloc.free(owned_id);
    const result = format(catalog, owned_id, converted);
    try validateMessage(result.catalog);
    return result;
}

fn tupleArg(alloc: Allocator, value: anytype) Allocator.Error!Arg {
    const T = @TypeOf(value);
    if (T == LocalizedText) return .{ .text = try value.clone(alloc) };
    return switch (@typeInfo(T)) {
        .bool => .{ .boolean = value },
        .comptime_int => if (value < 0) .{ .integer = value } else .{ .unsigned = value },
        .int => |info| if (info.signedness == .signed) .{ .integer = @intCast(value) } else .{ .unsigned = @intCast(value) },
        .float, .comptime_float => .{ .float = @floatCast(value) },
        .array => |info| if (info.child == u8)
            .{ .string = try alloc.dupe(u8, &value) }
        else
            @compileError("localized format arrays must contain bytes"),
        .pointer => |info| blk: {
            if (info.size == .slice and info.child == u8)
                break :blk .{ .string = try alloc.dupe(u8, value) };
            if (info.size == .one and @typeInfo(info.child) == .array and @typeInfo(info.child).array.child == u8)
                break :blk .{ .string = try alloc.dupe(u8, value) };
            @compileError("localized format pointers must be byte strings");
        },
        else => @compileError("unsupported localized format argument type: " ++ @typeName(T)),
    };
}

fn freeArg(alloc: Allocator, arg: Arg) void {
    switch (arg) {
        .string => |bytes| alloc.free(bytes),
        .text => |value| value.deinit(alloc),
        else => {},
    }
}

/// Returns null only for values without a semantic marker. A malformed marker
/// is an error, never an invitation to send internal metadata to a client.
pub fn renderJson(alloc: Allocator, value: Value, locale: i18n.Locale) RenderError!?[]u8 {
    return renderJsonFor(alloc, value, locale, false);
}

pub fn renderJsonFor(alloc: Allocator, value: Value, locale: i18n.Locale, terminal: bool) RenderError!?[]u8 {
    if (value != .object or !value.object.contains(marker)) return null;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const localized = try parseValue(arena.allocator(), value, if (terminal) .terminal else .display);
    return try localized.render(alloc, locale);
}

/// Builds an independently owned JSON tree in the caller's arena. Catalog,
/// concat and rows markers are internal; the connection encoder renders them to strings.
pub fn semanticValue(alloc: Allocator, localized: LocalizedText) RenderError!Value {
    switch (localized) {
        .literal => |bytes| return .{ .string = try alloc.dupe(u8, bytes) },
        .catalog => |message| {
            try validateMessage(message);
            var args: std.json.Array = .init(alloc);
            try args.ensureTotalCapacity(message.args.len);
            for (message.args) |arg| try args.append(switch (arg) {
                .string => |bytes| .{ .string = try alloc.dupe(u8, bytes) },
                .integer => |number| .{ .integer = number },
                .unsigned => |number| if (number <= std.math.maxInt(i64))
                    .{ .integer = @intCast(number) }
                else
                    .{ .number_string = try std.fmt.allocPrint(alloc, "{d}", .{number}) },
                .float => |number| .{ .float = number },
                .boolean => |value| .{ .bool = value },
                .text => |value| try semanticValue(alloc, value),
            });
            var body: Value = .{ .object = .empty };
            try body.object.put(alloc, "catalog", .{ .string = @tagName(message.catalog) });
            try body.object.put(alloc, "id", .{ .string = try alloc.dupe(u8, message.id) });
            try body.object.put(alloc, "args", .{ .array = args });
            return wrapMarker(alloc, body);
        },
        .concat => |parts| {
            var values: std.json.Array = .init(alloc);
            try values.ensureTotalCapacity(parts.len);
            for (parts) |part| try values.append(try semanticValue(alloc, part));
            var body: Value = .{ .object = .empty };
            try body.object.put(alloc, "parts", .{ .array = values });
            return wrapMarker(alloc, body);
        },
        .presentation => |pair| {
            var body: Value = .{ .object = .empty };
            try body.object.put(alloc, "display", try semanticValue(alloc, pair[0]));
            try body.object.put(alloc, "terminal", try semanticValue(alloc, pair[1]));
            return wrapMarker(alloc, body);
        },
        .rows => |rows| {
            var values: std.json.Array = .init(alloc);
            try values.ensureTotalCapacity(rows.len);
            for (rows) |row| {
                var entry: Value = .{ .object = .empty };
                if (row.gap) {
                    try entry.object.put(alloc, "gap", .{ .bool = true });
                } else {
                    try entry.object.put(alloc, "label", try semanticValue(alloc, row.label));
                    try entry.object.put(alloc, "value", try semanticValue(alloc, row.value));
                }
                values.appendAssumeCapacity(entry);
            }
            var body: Value = .{ .object = .empty };
            try body.object.put(alloc, "rows", .{ .array = values });
            return wrapMarker(alloc, body);
        },
    }
}

fn wrapMarker(alloc: Allocator, body: Value) Allocator.Error!Value {
    var result: Value = .{ .object = .empty };
    try result.object.put(alloc, marker, body);
    return result;
}

const ParseMode = enum { own, borrow, display, terminal };

fn parseValue(alloc: Allocator, value: Value, mode: ParseMode) RenderError!LocalizedText {
    const copy_strings = mode == .own;
    if (value == .string) return .{ .literal = if (copy_strings) try alloc.dupe(u8, value.string) else value.string };
    if (value != .object or value.object.count() != 1) return error.InvalidLocalizedText;
    const body = value.object.get(marker) orelse return error.InvalidLocalizedText;
    if (body != .object) return error.InvalidLocalizedText;
    if (body.object.get("display")) |display| {
        if (body.object.count() != 2) return error.InvalidLocalizedText;
        const terminal = body.object.get("terminal") orelse return error.InvalidLocalizedText;
        if (mode == .display or mode == .terminal) return parseValue(alloc, if (mode == .terminal) terminal else display, mode);
        const pair = try alloc.create([2]LocalizedText);
        pair.* = .{ try parseValue(alloc, display, mode), try parseValue(alloc, terminal, mode) };
        return forPresentation(pair);
    }
    if (body.object.get("parts")) |parts| {
        if (body.object.count() != 1 or parts != .array) return error.InvalidLocalizedText;
        const result = try alloc.alloc(LocalizedText, parts.array.items.len);
        for (parts.array.items, result) |part, *dest| dest.* = try parseValue(alloc, part, mode);
        return .{ .concat = result };
    }
    if (body.object.get("rows")) |rows| {
        if (body.object.count() != 1 or rows != .array) return error.InvalidLocalizedText;
        const result = try alloc.alloc(Row, rows.array.items.len);
        for (rows.array.items, result) |entry, *dest| {
            if (entry != .object) return error.InvalidLocalizedText;
            if (entry.object.get("gap")) |gap| {
                if (entry.object.count() != 1 or gap != .bool or !gap.bool) return error.InvalidLocalizedText;
                dest.* = .{ .gap = true };
                continue;
            }
            if (entry.object.count() != 2) return error.InvalidLocalizedText;
            dest.* = .{
                .label = try parseValue(alloc, entry.object.get("label") orelse return error.InvalidLocalizedText, mode),
                .value = try parseValue(alloc, entry.object.get("value") orelse return error.InvalidLocalizedText, mode),
            };
        }
        return .{ .rows = result };
    }
    if (body.object.count() != 3) return error.InvalidLocalizedText;
    const catalog = body.object.get("catalog") orelse return error.InvalidLocalizedText;
    const id = body.object.get("id") orelse return error.InvalidLocalizedText;
    const values = body.object.get("args") orelse return error.InvalidLocalizedText;
    if (catalog != .string or id != .string or values != .array) return error.InvalidLocalizedText;
    const selected = std.meta.stringToEnum(Catalog, catalog.string) orelse return error.InvalidLocalizedText;
    const args = try alloc.alloc(Arg, values.array.items.len);
    for (values.array.items, args) |arg, *dest| dest.* = switch (arg) {
        .string => |bytes| .{ .string = if (copy_strings) try alloc.dupe(u8, bytes) else bytes },
        .integer => |number| .{ .integer = number },
        .float => |number| if (std.math.isFinite(number)) .{ .float = number } else return error.InvalidLocalizedText,
        .bool => |value_bool| .{ .boolean = value_bool },
        .number_string => |bytes| try parseNumber(bytes),
        .object => .{ .text = try parseValue(alloc, arg, mode) },
        else => return error.InvalidLocalizedText,
    };
    const message: Message = .{
        .catalog = selected,
        .id = if (copy_strings) try alloc.dupe(u8, id.string) else id.string,
        .args = args,
    };
    try validateMessage(message);
    return .{ .catalog = message };
}

fn parseNumber(bytes: []const u8) Invalid!Arg {
    // Value.number_string can also be constructed directly, so validate JSON's
    // numeric grammar before using parsers that accept Zig-specific spellings.
    var index: usize = 0;
    if (index < bytes.len and bytes[index] == '-') index += 1;
    if (index == bytes.len) return error.InvalidLocalizedText;
    if (bytes[index] == '0') {
        index += 1;
    } else {
        if (bytes[index] < '1' or bytes[index] > '9') return error.InvalidLocalizedText;
        while (index < bytes.len and std.ascii.isDigit(bytes[index])) index += 1;
    }
    var floating = false;
    if (index < bytes.len and bytes[index] == '.') {
        floating = true;
        index += 1;
        const start = index;
        while (index < bytes.len and std.ascii.isDigit(bytes[index])) index += 1;
        if (index == start) return error.InvalidLocalizedText;
    }
    if (index < bytes.len and (bytes[index] == 'e' or bytes[index] == 'E')) {
        floating = true;
        index += 1;
        if (index < bytes.len and (bytes[index] == '+' or bytes[index] == '-')) index += 1;
        const start = index;
        while (index < bytes.len and std.ascii.isDigit(bytes[index])) index += 1;
        if (index == start) return error.InvalidLocalizedText;
    }
    if (index != bytes.len) return error.InvalidLocalizedText;
    if (floating) {
        const number = std.fmt.parseFloat(f64, bytes) catch return error.InvalidLocalizedText;
        if (!std.math.isFinite(number)) return error.InvalidLocalizedText;
        return .{ .float = number };
    }
    if (std.fmt.parseInt(i64, bytes, 10)) |number| return .{ .integer = number } else |_| {}
    return .{ .unsigned = std.fmt.parseInt(u64, bytes, 10) catch return error.InvalidLocalizedText };
}

const Template = struct {
    bytes: []const u8,
    formatted: bool,
};

fn lookup(comptime Module: type, id: []const u8, locale: i18n.Locale) Invalid!Template {
    // ui_transcript exposes Messages.Msg rather than a top-level Msg alias.
    const key = std.meta.stringToEnum(Module.Messages.Msg, id) orelse return error.InvalidLocalizedText;
    const templates = comptime blk: {
        @setEvalBranchQuota(10_000_000);
        const keys = std.meta.tags(Module.Messages.Msg);
        const locales = std.meta.tags(i18n.Locale);
        var result: [locales.len][keys.len]Template = undefined;
        for (locales, 0..) |selected_locale, locale_index| {
            for (keys, 0..) |selected_key, key_index| {
                const bytes = Module.text(selected_locale, selected_key);
                result[locale_index][key_index] = .{ .bytes = bytes, .formatted = usesFormatting(bytes) };
            }
        }
        break :blk result;
    };
    return templates[@intFromEnum(locale)][@intFromEnum(key)];
}

fn templateFor(message: Message, locale: i18n.Locale) Invalid!Template {
    return switch (message.catalog) {
        .acp => lookup(@import("messages/acp.zig"), message.id, locale),
        .agent_presentation => lookup(@import("messages/agent_presentation.zig"), message.id, locale),
        .app_auth => lookup(@import("messages/app_auth.zig"), message.id, locale),
        .app_commands => lookup(@import("messages/app_commands.zig"), message.id, locale),
        .app_input => lookup(@import("messages/app_input.zig"), message.id, locale),
        .app_render => lookup(@import("messages/app_render.zig"), message.id, locale),
        .app_runtime => lookup(@import("messages/app_runtime.zig"), message.id, locale),
        .app_sessions => lookup(@import("messages/app_sessions.zig"), message.id, locale),
        .app_settings => lookup(@import("messages/app_settings.zig"), message.id, locale),
        .app_skills => lookup(@import("messages/app_skills.zig"), message.id, locale),
        .auth_browser => lookup(@import("messages/auth_browser.zig"), message.id, locale),
        .cli => lookup(@import("messages/cli.zig"), message.id, locale),
        .commands => lookup(@import("messages/commands.zig"), message.id, locale),
        .composer => lookup(@import("messages/composer.zig"), message.id, locale),
        .config => lookup(@import("messages/config.zig"), message.id, locale),
        .gateway_login => lookup(@import("messages/gateway_login.zig"), message.id, locale),
        .mcp => lookup(@import("messages/mcp.zig"), message.id, locale),
        .mcp_commands => lookup(@import("messages/mcp_commands.zig"), message.id, locale),
        .output => lookup(@import("messages/output.zig"), message.id, locale),
        .permissions => lookup(@import("messages/permissions.zig"), message.id, locale),
        .settings => lookup(@import("messages/settings.zig"), message.id, locale),
        .subagent => lookup(@import("messages/subagent.zig"), message.id, locale),
        .tools => lookup(@import("messages/tools.zig"), message.id, locale),
        .ui_approval => lookup(@import("messages/ui_approval.zig"), message.id, locale),
        .ui_crew => lookup(@import("messages/ui_crew.zig"), message.id, locale),
        .ui_footer => lookup(@import("messages/ui_footer.zig"), message.id, locale),
        .ui_footer_menu => lookup(@import("messages/ui_footer_menu.zig"), message.id, locale),
        .ui_misc => lookup(@import("messages/ui_misc.zig"), message.id, locale),
        .ui_picker_menus => lookup(@import("messages/ui_picker_menus.zig"), message.id, locale),
        .ui_transcript => lookup(@import("messages/ui_transcript.zig"), message.id, locale),
    };
}

fn validateMessage(message: Message) Invalid!void {
    inline for (std.meta.tags(i18n.Locale)) |locale| {
        writeMessage(null, null, message, locale) catch |err| switch (err) {
            error.InvalidLocalizedText => return error.InvalidLocalizedText,
            error.WriteFailed => unreachable, // Validation never writes.
        };
    }
}

fn writeMessage(writer: ?*std.Io.Writer, alloc: ?Allocator, message: Message, locale: i18n.Locale) WriteError!void {
    const template = try templateFor(message, locale);
    // Catalog.text also owns non-format text such as raw JSON examples and
    // standalone braces. Only catalog templates with format syntax are compiled.
    if (!template.formatted) {
        if (message.args.len != 0) return error.InvalidLocalizedText;
        if (writer) |out| try out.writeAll(template.bytes);
        return;
    }
    try writeTemplate(writer, alloc, locale, template.bytes, message.args);
}

const Spec = enum { string, decimal, any, default };
const Placeholder = struct {
    index: ?usize,
    spec: Spec,
    options: std.fmt.Options,
};

fn numberAt(bytes: []const u8, index: *usize) Invalid!?usize {
    const start = index.*;
    while (index.* < bytes.len and std.ascii.isDigit(bytes[index.*])) index.* += 1;
    if (start == index.*) return null;
    return std.fmt.parseInt(usize, bytes[start..index.*], 10) catch return error.InvalidLocalizedText;
}

fn alignment(byte: u8) ?std.fmt.Alignment {
    return switch (byte) {
        '<' => .left,
        '^' => .center,
        '>' => .right,
        else => null,
    };
}

/// The positional index and numeric options follow std.fmt's grammar. Named
/// arguments/options cannot occur because Arg is an ordered, unnamed slice.
fn parsePlaceholder(bytes: []const u8) Invalid!Placeholder {
    var index: usize = 0;
    const arg_index = try numberAt(bytes, &index);
    const spec_start = index;
    while (index < bytes.len and bytes[index] != ':') index += 1;
    const spec_bytes = bytes[spec_start..index];
    const spec: Spec = if (std.mem.eql(u8, spec_bytes, "s")) .string else if (std.mem.eql(u8, spec_bytes, "d")) .decimal else if (std.mem.eql(u8, spec_bytes, "any")) .any else if (spec_bytes.len == 0) .default else return error.InvalidLocalizedText;
    var options: std.fmt.Options = .{};
    if (index < bytes.len) {
        index += 1; // ':'
        if (index + 1 < bytes.len and alignment(bytes[index + 1]) != null) {
            options.fill = bytes[index];
            index += 1;
        }
        if (index < bytes.len and alignment(bytes[index]) != null) {
            options.alignment = alignment(bytes[index]).?;
            index += 1;
        } else if (index < bytes.len and bytes[index] == '0') {
            options.fill = '0';
        }
        options.width = try numberAt(bytes, &index);
        if (index < bytes.len and bytes[index] == '.') {
            index += 1;
            options.precision = try numberAt(bytes, &index);
            if (options.precision == null) return error.InvalidLocalizedText;
        }
    }
    if (index != bytes.len) return error.InvalidLocalizedText;
    return .{ .index = arg_index, .spec = spec, .options = options };
}

fn usesFormatting(template: []const u8) bool {
    var index: usize = 0;
    var escaped = false;
    var raw_brace = false;
    while (index < template.len) {
        const byte = template[index];
        if (byte != '{' and byte != '}') {
            index += 1;
            continue;
        }
        if (index + 1 < template.len and template[index + 1] == byte) {
            escaped = true;
            index += 2;
            continue;
        }
        if (byte == '{') {
            if (std.mem.findScalarPos(u8, template, index + 1, '}')) |end| {
                if (parsePlaceholder(template[index + 1 .. end])) |_| return true else |_| {}
            }
        }
        raw_brace = true;
        index += 1;
    }
    return escaped and !raw_brace;
}

fn writeTemplate(writer: ?*std.Io.Writer, alloc: ?Allocator, locale: i18n.Locale, template: []const u8, args: []const Arg) WriteError!void {
    // This is std.fmt's argument limit, and permits its exact unused/index rules.
    if (args.len > @bitSizeOf(std.fmt.ArgSetType)) return error.InvalidLocalizedText;
    var state: std.fmt.ArgState = .{ .args_len = args.len };
    var index: usize = 0;
    while (index < template.len) {
        const start = index;
        while (index < template.len and template[index] != '{' and template[index] != '}') index += 1;
        if (writer) |out| try out.writeAll(template[start..index]);
        if (index == template.len) break;
        const byte = template[index];
        if (index + 1 < template.len and template[index + 1] == byte) {
            if (writer) |out| try out.writeByte(byte);
            index += 2;
            continue;
        }
        if (byte == '}') return error.InvalidLocalizedText;
        const end = std.mem.findScalarPos(u8, template, index + 1, '}') orelse return error.InvalidLocalizedText;
        const placeholder = try parsePlaceholder(template[index + 1 .. end]);
        const arg_index = state.nextArg(placeholder.index) orelse return error.InvalidLocalizedText;
        try writeArg(writer, alloc, locale, placeholder, args[arg_index]);
        index = end + 1;
    }
    if (state.hasUnusedArgs()) return error.InvalidLocalizedText;
}

fn writeArg(writer: ?*std.Io.Writer, alloc: ?Allocator, locale: i18n.Locale, placeholder: Placeholder, arg: Arg) WriteError!void {
    if (arg == .text) {
        if (placeholder.spec != .string and placeholder.spec != .any) return error.InvalidLocalizedText;
        if (writer) |out| {
            const allocator = alloc.?;
            if (placeholder.spec == .string and placeholder.options.width == null and placeholder.options.precision == null) {
                try arg.text.writeTo(allocator, out, locale);
            } else {
                const rendered = arg.text.render(allocator, locale) catch |err| switch (err) {
                    error.OutOfMemory => return error.WriteFailed,
                    error.InvalidLocalizedText => return error.InvalidLocalizedText,
                };
                defer allocator.free(rendered);
                try writeArg(out, alloc, locale, placeholder, .{ .string = rendered });
            }
        } else try arg.text.validate(locale);
        return;
    }
    if (arg == .float and !std.math.isFinite(arg.float)) return error.InvalidLocalizedText;
    switch (placeholder.spec) {
        .string => {
            if (arg != .string) return error.InvalidLocalizedText;
            if (writer) |out| try out.printValue("s", placeholder.options, arg.string, std.options.fmt_max_depth);
        },
        .decimal => switch (arg) {
            inline .integer, .unsigned, .float => |value| if (writer) |out| try out.printValue("d", placeholder.options, value, std.options.fmt_max_depth),
            else => return error.InvalidLocalizedText,
        },
        .any => switch (arg) {
            .text => unreachable,
            inline else => |value| if (writer) |out| try out.printValue("any", placeholder.options, value, std.options.fmt_max_depth),
        },
        .default => switch (arg) {
            // std.fmt requires {s} or {any} for slices, not an empty specifier.
            .string, .text => return error.InvalidLocalizedText,
            inline else => |value| if (writer) |out| try out.printValue("", placeholder.options, value, std.options.fmt_max_depth),
        },
    }
}

test "localized text renders dynamic catalog messages in every connection locale" {
    const alloc = std.testing.allocator;
    const value = format(.app_settings, "load_sessions_failed", &.{.{ .string = "disk full" }});
    for (std.meta.tags(i18n.Locale)) |locale| {
        var buffer: [256]u8 = undefined;
        var expected: std.Io.Writer = .fixed(&buffer);
        try @import("messages/app_settings.zig").format(&expected, locale, .load_sessions_failed, .{"disk full"});
        const rendered = try value.render(alloc, locale);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(expected.buffered(), rendered);
    }
    const reordered = format(.acp, "gateway_retry_delay", &.{ .{ .unsigned = 2 }, .{ .integer = 5 }, .{ .unsigned = 9 } });
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        var buffer: [256]u8 = undefined;
        var expected: std.Io.Writer = .fixed(&buffer);
        try @import("messages/acp.zig").format(&expected, locale, .gateway_retry_delay, .{ 2, 5, 9 });
        const rendered = try reordered.render(alloc, locale);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(expected.buffered(), rendered);
    }
    const spend = try format(.output, "usage_spend", &.{ .{ .string = "~" }, .{ .float = 1.25 } }).render(alloc, .en);
    defer alloc.free(spend);
    var buffer: [256]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&buffer);
    try @import("messages/output.zig").format(&expected, .en, .usage_spend, .{ "~", 1.25 });
    try std.testing.expectEqualStrings(expected.buffered(), spend);
}

test "localized text exact JSON marker roundtrips and renders only explicit metadata" {
    const alloc = std.testing.allocator;
    const value = text(.app_settings, "provider_name");
    const encoded = try std.json.Stringify.valueAlloc(alloc, value, .{});
    defer alloc.free(encoded);
    try std.testing.expectEqualStrings("{\"_reirin_localized\":{\"catalog\":\"app_settings\",\"id\":\"provider_name\",\"args\":[]}}", encoded);
    const parsed = try std.json.parseFromSlice(LocalizedText, alloc, encoded, .{});
    defer parsed.deinit();
    const rendered = try parsed.value.render(alloc, .ja);
    defer alloc.free(rendered);
    try std.testing.expectEqualStrings(@import("messages/app_settings.zig").text(.ja, .provider_name), rendered);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const semantic = try semanticValue(arena.allocator(), value);
    const from_value = try std.json.parseFromValue(LocalizedText, alloc, semantic, .{});
    defer from_value.deinit();
    const projected = (try renderJson(alloc, semantic, .zh)).?;
    defer alloc.free(projected);
    try std.testing.expectEqualStrings(@import("messages/app_settings.zig").text(.zh, .provider_name), projected);
    try std.testing.expectEqual(@as(?[]u8, null), try renderJson(alloc, .{ .string = "Add provider  Name" }, .zh));
    const literal: LocalizedText = .{ .literal = "Settings {d}" };
    const literal_json = try std.json.Stringify.valueAlloc(alloc, literal, .{});
    defer alloc.free(literal_json);
    try std.testing.expectEqualStrings("\"Settings {d}\"", literal_json);
    const literal_parsed = try std.json.parseFromSlice(LocalizedText, alloc, literal_json, .{});
    defer literal_parsed.deinit();
    try std.testing.expectEqualStrings("Settings {d}", literal_parsed.value.literal);
}

test "localized text cloning and concatenation retain independent argument bytes" {
    const alloc = std.testing.allocator;
    var name = [_]u8{ 'd', 'i', 's', 'k' };
    const value: LocalizedText = .{ .concat = &.{
        .{ .literal = "[" },
        format(.app_settings, "load_sessions_failed", &.{.{ .string = &name }}),
        .{ .literal = "]" },
    } };
    const copied = try value.clone(alloc);
    defer copied.deinit(alloc);
    name[0] = 'X';
    const bytes = try copied.render(alloc, .en);
    defer alloc.free(bytes);
    var buffer: [256]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&buffer);
    const settings = @import("messages/app_settings.zig");
    try expected.writeByte('[');
    try settings.format(&expected, .en, .load_sessions_failed, .{"disk"});
    try expected.writeByte(']');
    try std.testing.expectEqualStrings(expected.buffered(), bytes);
    const json = try std.json.Stringify.valueAlloc(alloc, copied, .{});
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(LocalizedText, alloc, json, .{});
    defer parsed.deinit();
    const zh = try parsed.value.render(alloc, .zh);
    defer alloc.free(zh);
    expected = .fixed(&buffer);
    try expected.writeByte('[');
    try settings.format(&expected, .zh, .load_sessions_failed, .{"disk"});
    try expected.writeByte(']');
    try std.testing.expectEqualStrings(expected.buffered(), zh);
}

test "localized text uses natural JSON argument types including full unsigned range" {
    const alloc = std.testing.allocator;
    const args = [_]Arg{ .{ .string = "s" }, .{ .integer = -2 }, .{ .unsigned = std.math.maxInt(u64) }, .{ .float = 1.25 }, .{ .boolean = true } };
    const bytes = try std.json.Stringify.valueAlloc(alloc, args, .{});
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("[\"s\",-2,18446744073709551615,1.25,true]", bytes);
    const value = format(.output, "usage_requests", &.{.{ .unsigned = std.math.maxInt(u64) }});
    const encoded = try std.json.Stringify.valueAlloc(alloc, value, .{});
    defer alloc.free(encoded);
    const parsed = try std.json.parseFromSlice(LocalizedText, alloc, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(std.math.maxInt(u64), parsed.value.catalog.args[0].unsigned);
    const rendered = try parsed.value.render(alloc, .en);
    defer alloc.free(rendered);
    var buffer: [256]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&buffer);
    try @import("messages/output.zig").format(&expected, .en, .usage_requests, .{std.math.maxInt(u64)});
    try std.testing.expectEqualStrings(expected.buffered(), rendered);
}

test "localized text format compiler preserves std fmt options and escaped braces" {
    const alloc = std.testing.allocator;
    const template = "{{{1s:_^8}}} {0d:05} {2d:.4} {3any} {3}";
    const args = [_]Arg{ .{ .integer = 42 }, .{ .string = "ok" }, .{ .float = 1.25 }, .{ .boolean = true } };
    var actual: std.Io.Writer.Allocating = .init(alloc);
    defer actual.deinit();
    try writeTemplate(&actual.writer, alloc, .en, template, &args);
    const expected = try std.fmt.allocPrint(alloc, template, .{ @as(i64, 42), @as([]const u8, "ok"), @as(f64, 1.25), true });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, actual.written());
    const escaped = format(.mcp, "project_missing_environment", &.{ .{ .string = "server" }, .{ .string = "env" }, .{ .string = "TOKEN" }, .{ .string = "TOKEN" } });
    for (std.meta.tags(i18n.Locale)) |locale| {
        const rendered = try escaped.render(alloc, locale);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.find(u8, rendered, "${TOKEN:-default}") != null);
    }
    const raw_json = try text(.output, "label_no_provider_example").render(alloc, .en);
    defer alloc.free(raw_json);
    try std.testing.expectEqualStrings(@import("messages/output.zig").text(.en, .label_no_provider_example), raw_json);
}

test "localized text rejects malformed markers keys arguments and format programs" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidLocalizedText, text(.cli, "not_a_message").render(alloc, .en));
    try std.testing.expectError(error.InvalidLocalizedText, text(.settings, "title").render(alloc, .en));
    try std.testing.expectError(error.InvalidLocalizedText, format(.settings, "title", &.{.{ .boolean = true }}).render(alloc, .en));
    try std.testing.expectError(error.InvalidLocalizedText, format(.settings, "title", &.{ .{ .integer = 1 }, .{ .integer = 2 } }).render(alloc, .en));
    for ([_][]const u8{ "{", "}", "{s", "{wat}", "{s:.}", "{s:4x}", "{999999999999999999999999999999999999d}", "{[name]s}" }) |template| {
        try std.testing.expectError(error.InvalidLocalizedText, writeTemplate(null, null, .en, template, &.{.{ .string = "x" }}));
    }
    for ([_][]const u8{ "", "-", "01", "+1", "nan", "1.", "1e", "18446744073709551616", "1e999" }) |number| {
        try std.testing.expectError(error.InvalidLocalizedText, parseNumber(number));
    }
    for ([_][]const u8{
        "{\"_reirin_localized\":null}",
        "{\"_reirin_localized\":{\"catalog\":\"unknown\",\"id\":\"title\",\"args\":[]}}",
        "{\"_reirin_localized\":{\"catalog\":\"settings\",\"id\":\"title\",\"args\":[]}}",
        "{\"_reirin_localized\":{\"catalog\":\"settings\",\"id\":\"title\",\"args\":[null]}}",
        "{\"_reirin_localized\":{\"catalog\":\"settings\",\"id\":\"title\",\"args\":[true]}}",
        "{\"_reirin_localized\":{\"parts\":[42]}}",
        "{\"_reirin_localized\":{\"parts\":[]},\"extra\":true}",
    }) |json| {
        const parsed = try std.json.parseFromSlice(Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidLocalizedText, renderJson(alloc, parsed.value, .zh));
        try std.testing.expectError(error.UnexpectedToken, std.json.parseFromSlice(LocalizedText, alloc, json, .{}));
    }
}

test "localized tuple producers retain nested message locale and owned values" {
    const alloc = std.testing.allocator;
    const module = @import("messages/app_settings.zig");
    const nested = try formatTuple(alloc, .app_settings, "load_sessions_failed", .{text(.app_settings, "provider_name")});
    defer nested.deinit(alloc);
    const json = try std.json.Stringify.valueAlloc(alloc, nested, .{});
    defer alloc.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"args\":[{\"_reirin_localized\":") != null);
    const parsed = try std.json.parseFromSlice(LocalizedText, alloc, json, .{});
    defer parsed.deinit();
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const semantic = try semanticValue(arena.allocator(), nested);
    for (std.meta.tags(i18n.Locale)) |locale| {
        var expected: std.Io.Writer.Allocating = .init(alloc);
        defer expected.deinit();
        try module.format(&expected.writer, locale, .load_sessions_failed, .{module.text(locale, .provider_name)});
        const rendered = try parsed.value.render(alloc, locale);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(expected.written(), rendered);
        const projected = (try renderJson(alloc, semantic, locale)).?;
        defer alloc.free(projected);
        try std.testing.expectEqualStrings(expected.written(), projected);
    }
    var array = [_]u8{ 'o', 'k' };
    const tuple_value = try formatTuple(alloc, .app_settings, "load_sessions_failed", .{array});
    defer tuple_value.deinit(alloc);
    array[0] = 'X';
    const tuple_rendered = try tuple_value.render(alloc, .en);
    defer alloc.free(tuple_rendered);
    var buffer: [256]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&buffer);
    try module.format(&expected, .en, .load_sessions_failed, .{"ok"});
    try std.testing.expectEqualStrings(expected.buffered(), tuple_rendered);
}

test "localized rows align on rendered label width per locale and roundtrip their marker" {
    const alloc = std.testing.allocator;
    const value: LocalizedText = .{ .rows = &.{
        .{ .label = text(.output, "row_model"), .value = .{ .literal = "alpha" } },
        .{ .label = text(.output, "row_workspace"), .value = .{ .literal = "/tmp" } },
        .{ .gap = true },
        .{ .value = text(.output, "label_none") },
        .{ .gap = true },
    } };
    const zh = try value.render(alloc, .zh);
    defer alloc.free(zh);
    // 工作区 is six cells wide, so 模型 (four cells) pads by two more.
    try std.testing.expectEqualStrings("模型    alpha\n工作区  /tmp\n\n        无\n", zh);
    const en = try value.render(alloc, .en);
    defer alloc.free(en);
    try std.testing.expectEqualStrings("Model      alpha\nWorkspace  /tmp\n\n           none\n", en);
    const json = try std.json.Stringify.valueAlloc(alloc, value, .{});
    defer alloc.free(json);
    try std.testing.expect(std.mem.find(u8, json, "{\"_reirin_localized\":{\"rows\":[") != null);
    const parsed = try std.json.parseFromSlice(LocalizedText, alloc, json, .{});
    defer parsed.deinit();
    const reparsed = try parsed.value.render(alloc, .zh);
    defer alloc.free(reparsed);
    try std.testing.expectEqualStrings(zh, reparsed);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const projected = (try renderJson(alloc, try semanticValue(arena.allocator(), value), .zh)).?;
    defer alloc.free(projected);
    try std.testing.expectEqualStrings(zh, projected);
    const copied = try value.clone(alloc);
    defer copied.deinit(alloc);
    const copied_en = try copied.render(alloc, .en);
    defer alloc.free(copied_en);
    try std.testing.expectEqualStrings(en, copied_en);
    for ([_][]const u8{
        "{\"_reirin_localized\":{\"rows\":[{\"gap\":false}]}}",
        "{\"_reirin_localized\":{\"rows\":[{\"label\":\"x\"}]}}",
        "{\"_reirin_localized\":{\"rows\":[42]}}",
    }) |invalid| {
        const malformed = try std.json.parseFromSlice(Value, alloc, invalid, .{});
        defer malformed.deinit();
        try std.testing.expectError(error.InvalidLocalizedText, renderJson(alloc, malformed.value, .en));
    }
}
