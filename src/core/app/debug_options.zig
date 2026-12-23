//! Process-wide diagnostics parsed before command dispatch. Paths and scope
//! filters borrow the original argv, which lives for the process invocation.
const std = @import("std");

pub const DebugOptions = struct {
    log_level: ?std.log.Level = null,
    log_scopes: ?[]const u8 = null,
    log_stderr: bool = false,
    telemetry_log: ?[]const u8 = null,
    record: ?[]const u8 = null,
    record_input: bool = false,
    debug_record: bool = false,
    debug_record_silent_banner: bool = false,
    sync_updates: ?bool = null,
    tsp: ?bool = null,
    record_tsp: ?[]const u8 = null,
    no_open_browser: bool = false,
    bench: bool = false,

    const Flag = enum {
        log_level,
        log_scopes,
        log_stderr,
        telemetry_log,
        record,
        record_input,
        debug_record,
        debug_record_silent_banner,
        sync_updates,
        tsp,
        record_tsp,
        no_open_browser,
        bench,

        fn name(comptime flag: Flag) []const u8 {
            return comptime blk: {
                var key = @tagName(flag).*;
                std.mem.replaceScalar(u8, &key, '_', '-');
                break :blk "--" ++ key;
            };
        }
    };

    pub const Parsed = struct {
        options: DebugOptions,
        args: []const [:0]const u8,
    };

    /// Strip global switches in place, leaving subcommand arguments and the
    /// literal tail after `--` in order. Repeated options take the last value.
    pub fn parse(args: [][:0]const u8) !Parsed {
        var options: DebugOptions = .{};
        var read_index: usize = 0;
        var write_index: usize = 0;
        while (read_index < args.len) : (read_index += 1) {
            const arg = args[read_index];
            if (std.mem.eql(u8, arg, "--")) {
                const tail = args[read_index..];
                std.mem.copyForwards([:0]const u8, args[write_index..][0..tail.len], tail);
                write_index += tail.len;
                break;
            }
            const equals = std.mem.findScalar(u8, arg, '=');
            const name = if (equals) |index| arg[0..index] else arg;
            const matched = inline for (@typeInfo(Flag).@"enum".fields) |field| {
                const flag: Flag = @enumFromInt(field.value);
                if (std.mem.eql(u8, name, flag.name())) {
                    const dest = &@field(options, field.name);
                    if (@TypeOf(dest.*) == bool) {
                        if (equals != null) return error.UnexpectedDebugFlagValue;
                        dest.* = true;
                    } else {
                        const value = if (equals) |index| arg[index + 1 ..] else value: {
                            read_index += 1;
                            if (read_index == args.len or std.mem.startsWith(u8, args[read_index], "--")) return error.MissingDebugFlagValue;
                            break :value args[read_index];
                        };
                        dest.* = switch (flag) {
                            .log_level => if (std.mem.eql(u8, value, "error")) .err else if (std.mem.eql(u8, value, "err")) return error.InvalidLogLevel else std.meta.stringToEnum(std.log.Level, value) orelse return error.InvalidLogLevel,
                            .sync_updates => if (std.mem.eql(u8, value, "on")) true else if (std.mem.eql(u8, value, "off")) false else return error.InvalidSyncUpdates,
                            .tsp => if (std.mem.eql(u8, value, "on")) true else if (std.mem.eql(u8, value, "off")) false else return error.InvalidTsp,
                            .telemetry_log, .record, .record_tsp => if (value.len != 0) value else return error.MissingDebugFlagValue,
                            .log_scopes => value,
                            else => unreachable,
                        };
                    }
                    break true;
                }
            } else false;
            if (!matched) {
                args[write_index] = arg;
                write_index += 1;
            }
        }
        return .{ .options = options, .args = args[0..write_index] };
    }

    pub const max_args = 2 * @typeInfo(Flag).@"enum".fields.len;

    /// Write the configured switches into caller-provided storage. Only
    /// dash-leading values need an allocation to keep them attached to a flag.
    pub fn argv(self: DebugOptions, alloc: std.mem.Allocator, buffer: *[max_args][]const u8) ![][]const u8 {
        var len: usize = 0;
        inline for (@typeInfo(Flag).@"enum".fields) |field| {
            const flag: Flag = @enumFromInt(field.value);
            const value = @field(self, field.name);
            if (@TypeOf(value) == bool) {
                if (value) {
                    buffer[len] = flag.name();
                    len += 1;
                }
            } else if (value) |present| {
                const text: []const u8 = switch (flag) {
                    .log_level => if (present == .err) "error" else @tagName(present),
                    .sync_updates, .tsp => if (present) "on" else "off",
                    else => present,
                };
                if (std.mem.startsWith(u8, text, "--")) {
                    buffer[len] = try std.fmt.allocPrint(alloc, "{s}={s}", .{ flag.name(), text });
                    len += 1;
                } else {
                    buffer[len] = flag.name();
                    buffer[len + 1] = text;
                    len += 2;
                }
            }
        }
        return buffer[0..len];
    }
};

test "debug arguments round-trip and leave the literal tail alone" {
    var args = [_][:0]const u8{
        "--log-level=warn", "daemon", "--log-scopes", "app,worker", "run", "--log-level", "error", "--log-stderr", "--telemetry-log", "log.jsonl", "--record=--tape", "--record-input", "--debug-record", "--debug-record-silent-banner", "--sync-updates=off", "--tsp=off", "--record-tsp=tsp.jsonl", "--no-open-browser", "--bench", "--", "--log-stderr",
    };
    const parsed = try DebugOptions.parse(&args);
    try std.testing.expectEqualDeep(&[_][:0]const u8{ "daemon", "run", "--", "--log-stderr" }, parsed.args);
    const expected: DebugOptions = .{ .log_level = .err, .log_scopes = "app,worker", .log_stderr = true, .telemetry_log = "log.jsonl", .record = "--tape", .record_input = true, .debug_record = true, .debug_record_silent_banner = true, .sync_updates = false, .tsp = false, .record_tsp = "tsp.jsonl", .no_open_browser = true, .bench = true };
    try std.testing.expectEqualDeep(expected, parsed.options);
    var buffer: [DebugOptions.max_args][]const u8 = undefined;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const forwarded = try parsed.options.argv(scratch.allocator(), &buffer);
    var forwarded_z: [DebugOptions.max_args][:0]const u8 = undefined;
    for (forwarded, 0..) |arg, index| forwarded_z[index] = try scratch.allocator().dupeZ(u8, arg);
    const reparsed = try DebugOptions.parse(forwarded_z[0..forwarded.len]);
    try std.testing.expectEqualDeep(expected, reparsed.options);
    try std.testing.expectEqual(@as(usize, 0), reparsed.args.len);
}

test "debug arguments reject missing or invalid values" {
    var missing = [_][:0]const u8{ "daemon", "--record", "--bench" };
    try std.testing.expectError(error.MissingDebugFlagValue, DebugOptions.parse(&missing));
    var invalid = [_][:0]const u8{ "ask", "--sync-updates", "auto" };
    try std.testing.expectError(error.InvalidSyncUpdates, DebugOptions.parse(&invalid));
    var invalid_tsp = [_][:0]const u8{ "--tsp=maybe", "ask" };
    try std.testing.expectError(error.InvalidTsp, DebugOptions.parse(&invalid_tsp));
    var empty_tsp_record = [_][:0]const u8{ "--record-tsp=", "ask" };
    try std.testing.expectError(error.MissingDebugFlagValue, DebugOptions.parse(&empty_tsp_record));
    var tsp_on = [_][:0]const u8{ "--tsp", "on", "ask" };
    const parsed_on = try DebugOptions.parse(&tsp_on);
    try std.testing.expectEqual(@as(?bool, true), parsed_on.options.tsp);
    try std.testing.expectEqualDeep(&[_][:0]const u8{"ask"}, parsed_on.args);
}
