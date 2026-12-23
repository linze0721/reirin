const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../core/shared/mem_utils.zig");

const telemetry = @import("../core/telemetry/telemetry.zig");
const io_mod = @import("../core/shared/io.zig");
const skill_commands = @import("../core/skills/skill_commands.zig");
const localized = @import("../core/i18n/localized_text.zig");
const messages = @import("../core/i18n/messages/app_skills.zig");
const skill_contract = @import("../core/skills/skill_contract.zig");
const skill_invocation = @import("../core/skills/skill_invocation.zig");
const skill_runtime = @import("../core/skills/skill_runtime.zig");
const test_env = @import("../core/shared/test_env.zig");

const Allocator = std.mem.Allocator;

const RootSpec = skill_contract.RootSpec;

/// Roots scanned at the workspace root and each ancestor directory below
/// home, in precedence order. `.reirin/skills` and `skills/` belong to the product;
/// the rest are compatibility roots for other agent installs.
const workspace_roots = [_]RootSpec{
    .{ .source = .workspace_reirin, .path = ".reirin/skills" },
    .{ .source = .workspace_shared, .path = "skills" },
    .{ .source = .workspace_opencode, .path = ".opencode/skills" },
    .{ .source = .workspace_codex, .path = ".codex/skills" },
    .{ .source = .workspace_claude, .path = ".claude/skills" },
    .{ .source = .workspace_agents, .path = ".agents/skills" },
    .{ .source = .workspace_claw, .path = ".claw/skills" },
};

/// Home-relative compatibility roots scanned after the managed install root.
const global_roots = [_]RootSpec{
    .{ .source = .global_opencode, .path = ".config/opencode/skills" },
    .{ .source = .global_codex, .path = ".codex/skills" },
    .{ .source = .global_claude, .path = ".claude/skills" },
    .{ .source = .global_agents, .path = ".agents/skills" },
    .{ .source = .global_claw, .path = ".claw/skills" },
};

pub const root_policy: skill_contract.RootPolicy = .{
    .workspace_roots = &workspace_roots,
    .managed_root_source = .global_reirin,
    .global_roots = &global_roots,
};

pub fn loadVisibleSkillsForTool(
    alloc: Allocator,
    workspace_root: []const u8,
    skills_dir: []const u8,
) !skill_runtime.SkillDiscovery {
    const home = io_mod.getenv("HOME") orelse skill_invocation.homeFromSkillsDir(skills_dir);
    return skill_runtime.loadVisibleSkills(
        alloc,
        workspace_root,
        home,
        skills_dir,
        root_policy,
    );
}

const InstallResult = skill_commands.InstallResult;

const InstallRequest = struct {
    source: []u8,
    filter: ?[]u8,

    pub fn deinit(self: *InstallRequest, alloc: Allocator) void {
        mem_utils.free(alloc, self.source);
        if (self.filter) |value| mem_utils.free(alloc, value);
        self.* = undefined;
    }
};

const ParsedSource = struct {
    source: []const u8,
    filter: ?[]const u8 = null,
};

const SkillInfo = skill_commands.SkillInfo;
const CommandRequest = skill_commands.CommandRequest;
const InstallCommand = skill_commands.InstallCommand;
const Command = skill_commands.Command;
const CommandResult = skill_commands.CommandResult;

pub const command_provider = skill_commands.Provider{
    .parse_command_fn = parseCommand,
    .execute_command_fn = executeCommand,
};

fn parseCommand(rest: []const u8) Command {
    const trimmed = std.mem.trim(u8, rest, " \t");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "list")) return .list;
    if (std.mem.startsWith(u8, trimmed, "show ")) return .{ .show = std.mem.trim(u8, trimmed[5..], " \t") };
    if (std.mem.startsWith(u8, trimmed, "add ") or std.mem.startsWith(u8, trimmed, "install ")) {
        return .{ .install = parseInstallCommand(trimmed) };
    }
    if (std.mem.startsWith(u8, trimmed, "create ")) return .{ .create = std.mem.trim(u8, trimmed[7..], " \t") };
    if (std.mem.startsWith(u8, trimmed, "remove ")) return .{ .remove = std.mem.trim(u8, trimmed[7..], " \t") };
    if (std.mem.eql(u8, trimmed, "path")) return .path;
    return .usage;
}

fn parseInstallCommand(trimmed: []const u8) InstallCommand {
    const args_raw = if (std.mem.startsWith(u8, trimmed, "add "))
        std.mem.trim(u8, trimmed[4..], " \t")
    else
        std.mem.trim(u8, trimmed[8..], " \t");

    var source: []const u8 = args_raw;
    var filter: ?[]const u8 = null;

    if (std.mem.find(u8, args_raw, "--skill ")) |idx| {
        source = std.mem.trim(u8, args_raw[0..idx], " \t");
        filter = std.mem.trim(u8, args_raw[idx + 8 ..], " \t");
    } else if (std.mem.find(u8, args_raw, "--skill=")) |idx| {
        source = std.mem.trim(u8, args_raw[0..idx], " \t");
        filter = std.mem.trim(u8, args_raw[idx + 8 ..], " \t");
    }

    return .{ .source = source, .filter = filter };
}

fn executeCommand(alloc: Allocator, command: Command, request: CommandRequest) !CommandResult {
    return switch (command) {
        .list => .open_menu,
        .show => |name| focusSkillResult(alloc, name, request),
        .install => |install| installCommandResult(alloc, request, install),
        .create => |name| createCommandResult(alloc, request, name),
        .remove => |name| removeCommandResult(alloc, request, name),
        .path => noticeFmt(
            alloc,
            .path,
            .{request.skills_dir},
            false,
        ),
        .usage => noticeLiteral(alloc, .usage, false),
    };
}

fn focusSkillResult(alloc: Allocator, name: []const u8, request: CommandRequest) !CommandResult {
    if (request.find_skill(request.find_ctx, name) != null) {
        return .{ .focus_menu = try mem_utils.dupe(alloc, name) };
    }
    return noticeFmt(alloc, .skill_not_found, .{name}, false);
}

fn installCommandResult(alloc: Allocator, request: CommandRequest, install: InstallCommand) !CommandResult {
    var result = installFromSource(alloc, request.skills_dir, install.source, install.filter) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return noticeLiteral(alloc, .install_failed, false),
    };

    if (result.installed.items.len == 0) {
        result.deinit(alloc);
        if (install.filter) |filter| {
            return noticeFmt(alloc, .repository_skill_not_found, .{filter}, false);
        }
        return noticeLiteral(alloc, .no_skills, false);
    }

    return .{ .installed = result };
}

fn createCommandResult(alloc: Allocator, request: CommandRequest, name: []const u8) !CommandResult {
    const path = createSkillTemplate(alloc, request.skills_dir, name) catch |err| switch (err) {
        error.InvalidSkillName => return noticeLiteral(alloc, .invalid_skill_name, false),
        else => return err,
    };
    defer mem_utils.free(alloc, path);
    return noticeFmt(alloc, .created, .{path}, true);
}

fn removeCommandResult(alloc: Allocator, request: CommandRequest, name: []const u8) !CommandResult {
    const skill = request.find_skill(request.find_ctx, name) orelse {
        return noticeFmt(alloc, .skill_not_found, .{name}, false);
    };

    if (!skill.managed_install) {
        return noticeFmt(alloc, .not_managed, .{ name, skill.source_label, "", skill.path }, false);
    }

    removeSkill(request.skills_dir, std.fs.path.basename(skill.path)) catch |err| {
        telemetry.log(.err, "skills", .{}, "skill removal failed err={s}", .{@errorName(err)});
        return noticeFmt(alloc, .remove_failed, .{name}, false);
    };
    return noticeFmt(alloc, .removed, .{name}, true);
}

fn noticeLiteral(alloc: Allocator, comptime msg: messages.Msg, reload: bool) !CommandResult {
    return .{ .notice = .{ .text = try localized.text(.app_skills, @tagName(msg)).clone(alloc), .reload = reload } };
}

fn noticeFmt(alloc: Allocator, comptime msg: messages.Msg, args: anytype, reload: bool) !CommandResult {
    return .{ .notice = .{ .text = try localized.formatTuple(alloc, .app_skills, @tagName(msg), args), .reload = reload } };
}

pub fn installFromSource(alloc: Allocator, skills_dir: []const u8, source: []const u8, filter: ?[]const u8) !InstallResult {
    var request = try normalizeInstallRequest(alloc, source, filter);
    defer request.deinit(alloc);

    if (try installFromLocalDirectory(alloc, skills_dir, request.source, request.filter)) |result| {
        return result;
    }

    return installFromGitHub(alloc, skills_dir, request.source, request.filter);
}

fn normalizeInstallRequest(alloc: Allocator, raw_source: []const u8, explicit_filter: ?[]const u8) !InstallRequest {
    const trimmed = std.mem.trim(u8, raw_source, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidSkillInstallSource;

    const command_source = parseNpxInstallSource(trimmed) orelse ParsedSource{ .source = trimmed };
    const inline_source = parseInlineInstallSource(command_source.source);
    const merged_filter = try mergeInstallFilters(command_source.filter, inline_source.filter, explicit_filter);

    const source = try mem_utils.dupe(alloc, inline_source.source);
    errdefer mem_utils.free(alloc, source);
    const filter = if (merged_filter) |value| try mem_utils.dupe(alloc, value) else null;

    return .{
        .source = source,
        .filter = filter,
    };
}

pub fn looksLikeInstallCommand(input: []const u8) bool {
    return looksLikeSkillsInstallCommand(std.mem.trim(u8, input, " \t\r\n"));
}

fn removeSkill(skills_dir: []const u8, name: []const u8) !void {
    try skill_contract.validateManagedSkillName(name);

    var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), skills_dir, .{});
    defer dir.close(io_mod.getIo());
    try dir.deleteTree(io_mod.getIo(), name);
}

fn createSkillTemplate(alloc: Allocator, skills_dir: []const u8, name: []const u8) ![]const u8 {
    try skill_contract.validateManagedSkillName(name);

    try io_mod.makeDirRecursive(skills_dir);

    const skill_dir = try std.fs.path.join(alloc, &.{ skills_dir, name });
    defer mem_utils.free(alloc, skill_dir);

    try io_mod.makeDirRecursive(skill_dir);

    const skill_file_path = try std.fs.path.join(alloc, &.{ skill_dir, "SKILL.md" });
    errdefer mem_utils.free(alloc, skill_file_path);

    const template = try std.fmt.allocPrint(alloc, "---\nname: {s}\ndescription: Describe when this skill should activate\n---\n\n# {s}\n\nInstructions for this skill...\n", .{ name, name });
    defer mem_utils.free(alloc, template);

    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), skill_file_path, .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), template);

    return skill_file_path;
}

fn installFromGitHub(alloc: Allocator, skills_dir: []const u8, url: []const u8, filter: ?[]const u8) !InstallResult {
    try ensureDir(skills_dir);

    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/reirin-skill-install-{d}", .{io_mod.milliTimestamp()});
    defer mem_utils.free(alloc, tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), tmp_dir) catch {};

    const git_url = try cloneUrlForSource(alloc, url);
    defer mem_utils.free(alloc, git_url);

    const argv = [_][]const u8{ "git", "clone", "--depth", "1", git_url, tmp_dir };
    var child = try std.process.spawn(io_mod.getIo(), .{
        .argv = &argv,
        .stderr = .pipe,
        .stdout = .pipe,
    });

    var child_needs_cleanup = true;
    errdefer if (child_needs_cleanup) child.kill(io_mod.getIo());

    try drainCloneOutput(alloc, &child);
    const term = try child.wait(io_mod.getIo());
    child_needs_cleanup = false;

    switch (term) {
        .exited => |code| if (code != 0) return error.SkillInstallFailed,
        else => return error.SkillInstallFailed,
    }

    return installFromDirectory(alloc, skills_dir, tmp_dir, extractRepoName(url), filter);
}

fn installFromLocalDirectory(alloc: Allocator, skills_dir: []const u8, source: []const u8, filter: ?[]const u8) !?InstallResult {
    const source_dir = try resolveInstallDirectory(alloc, source) orelse return null;
    defer mem_utils.free(alloc, source_dir);
    return try installFromDirectory(alloc, skills_dir, source_dir, std.fs.path.basename(source_dir), filter);
}

fn installFromDirectory(alloc: Allocator, skills_dir: []const u8, source_dir: []const u8, fallback_name: []const u8, filter: ?[]const u8) !InstallResult {
    return installFromDirectoryWithMetadataReader(alloc, skills_dir, source_dir, fallback_name, filter, readInstallMetadataPrefix);
}

const InstallMetadataReadError = error{
    OutOfMemory,
    StreamTooLong,
    UnexpectedEndOfFile,
} || std.Io.File.StatError || std.Io.File.ReadPositionalError;

const InstallMetadataReader = *const fn (Allocator, *std.Io.File) InstallMetadataReadError!?[]u8;

fn installFromDirectoryWithMetadataReader(
    alloc: Allocator,
    skills_dir: []const u8,
    source_dir: []const u8,
    fallback_name: []const u8,
    filter: ?[]const u8,
    metadata_reader: InstallMetadataReader,
) !InstallResult {
    try ensureDir(skills_dir);

    var result = InstallResult{ .installed = .empty };
    errdefer result.deinit(alloc);

    var root_dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), source_dir, .{ .iterate = true });
    defer root_dir.close(io_mod.getIo());

    var maybe_root_file = io_mod.openFileNoFollow(root_dir, "SKILL.md", .{ .follow_symlinks = false }) catch |err| blk: {
        try propagateInstallOpenError(err);
        break :blk null;
    };
    if (maybe_root_file) |*file| {
        defer file.close(io_mod.getIo());
        const maybe_root_content = metadata_reader(alloc, file) catch |err| blk: {
            try propagateInstallMetadataReadError(err);
            break :blk null;
        };
        if (maybe_root_content) |root_content| {
            defer mem_utils.free(alloc, root_content);
            const parsed = skill_contract.parseSkillFile(root_content);
            switch (skill_contract.resolveMetadata(parsed, fallback_name)) {
                .valid => |metadata| {
                    const destination_safe = blk: {
                        skill_contract.validateManagedSkillName(fallback_name) catch break :blk false;
                        break :blk true;
                    };
                    if (destination_safe and (filter == null or std.mem.eql(u8, filter.?, metadata.name) or std.mem.eql(u8, filter.?, fallback_name))) {
                        try copySkillDir(alloc, source_dir, skills_dir, fallback_name);
                        const installed_name = try mem_utils.dupe(alloc, metadata.name);
                        errdefer mem_utils.free(alloc, installed_name);
                        try result.installed.append(alloc, installed_name);
                    }
                },
                .invalid => {},
            }
        }
    }

    var walker = try root_dir.walk(alloc);
    defer walker.deinit();

    while (try walker.next(io_mod.getIo())) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.eql(u8, entry.basename, "SKILL.md")) continue;

        const parent_path = std.fs.path.dirname(entry.path) orelse continue;
        const dir_name = std.fs.path.basename(parent_path);
        if (std.mem.startsWith(u8, dir_name, ".")) continue;
        skill_contract.validateManagedSkillName(dir_name) catch continue;

        const skill_file = try std.fs.path.join(alloc, &.{ source_dir, entry.path });
        defer mem_utils.free(alloc, skill_file);

        var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), skill_file, .{}) catch |err| {
            try propagateInstallOpenError(err);
            continue;
        };
        defer file.close(io_mod.getIo());
        const content = metadata_reader(alloc, &file) catch |err| {
            try propagateInstallMetadataReadError(err);
            continue;
        } orelse continue;
        defer mem_utils.free(alloc, content);

        const parsed = skill_contract.parseSkillFile(content);
        const metadata = switch (skill_contract.resolveMetadata(parsed, dir_name)) {
            .valid => |value| value,
            .invalid => continue,
        };
        if (filter) |requested| {
            if (!std.mem.eql(u8, dir_name, requested) and !std.mem.eql(u8, metadata.name, requested)) continue;
        }

        const src_dir = try std.fs.path.join(alloc, &.{ source_dir, parent_path });
        defer mem_utils.free(alloc, src_dir);

        try copySkillDir(alloc, src_dir, skills_dir, dir_name);
        const installed_name = try mem_utils.dupe(alloc, metadata.name);
        errdefer mem_utils.free(alloc, installed_name);
        try result.installed.append(alloc, installed_name);
    }

    return result;
}

fn readInstallMetadataPrefix(alloc: Allocator, file: *std.Io.File) InstallMetadataReadError!?[]u8 {
    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file) return null;
    const file_size = std.math.cast(usize, stat.size) orelse return null;
    return try skill_contract.readMetadataPrefix(alloc, file, file_size);
}

fn propagateInstallOpenError(err: std.Io.File.OpenError) std.Io.File.OpenError!void {
    return switch (err) {
        error.Canceled,
        error.Unexpected,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        => err,
        else => {},
    };
}

fn propagateInstallMetadataReadError(err: InstallMetadataReadError) InstallMetadataReadError!void {
    return switch (err) {
        error.OutOfMemory,
        error.Canceled,
        error.Unexpected,
        error.SystemResources,
        => err,
        else => {},
    };
}

fn resolveInstallDirectory(alloc: Allocator, source: []const u8) !?[]u8 {
    const resolved = if (std.fs.path.isAbsolute(source))
        try mem_utils.dupe(alloc, source)
    else
        io_mod.realpathAlloc(alloc, source) catch |err| {
            if (err != error.FileNotFound) telemetry.log(.warn, "skills", .{}, "install source resolution failed err={s}", .{@errorName(err)});
            return null;
        };

    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), resolved, .{}) catch |err| {
        if (err != error.FileNotFound and err != error.NotDir) telemetry.log(.warn, "skills", .{}, "install source directory open failed err={s}", .{@errorName(err)});
        mem_utils.free(alloc, resolved);
        return null;
    };
    dir.close(io_mod.getIo());
    return resolved;
}

fn parseNpxInstallSource(input: []const u8) ?ParsedSource {
    if (!looksLikeSkillsInstallCommand(input)) return null;

    var source: ?[]const u8 = null;
    var filter: ?[]const u8 = null;

    var tokens = std.mem.tokenizeAny(u8, input, " \t\r\n");
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "npx") or std.mem.eql(u8, token, "bunx") or std.mem.eql(u8, token, "skills") or std.mem.eql(u8, token, "add") or std.mem.eql(u8, token, "-g") or std.mem.eql(u8, token, "-y")) {
            continue;
        }
        if (std.mem.eql(u8, token, "--skill")) {
            filter = tokens.next() orelse return null;
            continue;
        }
        if (std.mem.startsWith(u8, token, "--skill=")) {
            filter = token[8..];
            continue;
        }
        if (std.mem.eql(u8, token, "--yes")) continue;
        if (std.mem.startsWith(u8, token, "-")) continue;
        if (source == null) {
            source = token;
            continue;
        }
    }

    return if (source) |value| .{ .source = value, .filter = filter } else null;
}

fn looksLikeSkillsInstallCommand(input: []const u8) bool {
    return (std.mem.startsWith(u8, input, "npx ") or std.mem.startsWith(u8, input, "bunx ")) and std.mem.find(u8, input, "skills add") != null;
}

fn parseInlineInstallSource(input: []const u8) ParsedSource {
    if (parseSkillsDotShSource(input)) |parsed| return parsed;
    if (parseRepoSkillSource(input)) |parsed| return parsed;
    return .{ .source = input };
}

fn parseSkillsDotShSource(input: []const u8) ?ParsedSource {
    const marker = std.mem.find(u8, input, "skills.sh/") orelse return null;
    const rest = input[marker + "skills.sh/".len ..];

    var parts = std.mem.tokenizeScalar(u8, rest, '/');
    const owner = parts.next() orelse return null;
    const repo = parts.next() orelse return null;
    const skill = parts.next();

    return .{
        .source = input[marker + "skills.sh/".len ..][0 .. owner.len + 1 + repo.len],
        .filter = skill,
    };
}

fn parseRepoSkillSource(input: []const u8) ?ParsedSource {
    if (!isLikelyRepoSkillSource(input)) return null;
    const at = std.mem.findScalarLast(u8, input, '@').?;
    return .{
        .source = input[0..at],
        .filter = input[at + 1 ..],
    };
}

fn isLikelyRepoSkillSource(input: []const u8) bool {
    if (std.mem.startsWith(u8, input, "http://") or std.mem.startsWith(u8, input, "https://") or std.mem.startsWith(u8, input, "git@")) return false;
    if (std.fs.path.isAbsolute(input)) return false;
    if (std.mem.startsWith(u8, input, "./") or std.mem.startsWith(u8, input, "../") or std.mem.startsWith(u8, input, "~/")) return false;

    const at = std.mem.findScalarLast(u8, input, '@') orelse return false;
    const slash = std.mem.findScalarLast(u8, input[0..at], '/') orelse return false;
    return slash > 0 and at + 1 < input.len;
}

fn mergeInstallFilters(a: ?[]const u8, b: ?[]const u8, c: ?[]const u8) !?[]const u8 {
    var merged: ?[]const u8 = null;
    const filters = [_]?[]const u8{ a, b, c };
    for (filters) |value| {
        const filter = value orelse continue;
        if (filter.len == 0) continue;
        if (merged == null) {
            merged = filter;
            continue;
        }
        if (!std.mem.eql(u8, merged.?, filter)) return error.ConflictingSkillInstallFilter;
    }
    return merged;
}

fn cloneUrlForSource(alloc: Allocator, url: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, url, "http") or std.mem.startsWith(u8, url, "git@")) {
        return mem_utils.dupe(alloc, url);
    }
    return std.fmt.allocPrint(alloc, "https://github.com/{s}.git", .{url});
}

fn drainCloneOutput(alloc: Allocator, child: *std.process.Child) !void {
    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(alloc, io_mod.getIo(), multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    while (true) {
        const keep_reading = if (multi_reader.fill(4096, .none))
            true
        else |err| switch (err) {
            error.EndOfStream => false,
            else => |e| return e,
        };

        stdout_reader.tossBuffered();
        stderr_reader.tossBuffered();

        if (!keep_reading) break;
    }

    try multi_reader.checkAnyError();
}

fn extractRepoName(url: []const u8) []const u8 {
    var name = url;
    if (std.mem.findLast(u8, name, "/")) |idx| {
        name = name[idx + 1 ..];
    }
    if (std.mem.endsWith(u8, name, ".git")) {
        name = name[0 .. name.len - 4];
    }
    return name;
}

const InstallTransactionPaths = struct {
    root: []u8,
    staged: []u8,
    backup: []u8,

    fn init(alloc: Allocator, skills_dir: []const u8, token: [16]u8) !InstallTransactionPaths {
        const suffix = std.fmt.bytesToHex(token, .lower);
        const root = try std.fmt.allocPrint(
            alloc,
            "{s}/.skill-install-{s}",
            .{ skills_dir, suffix },
        );
        errdefer mem_utils.free(alloc, root);
        const staged = try std.fs.path.join(alloc, &.{ root, "staged" });
        errdefer mem_utils.free(alloc, staged);
        const backup = try std.fs.path.join(alloc, &.{ root, "backup" });
        return .{ .root = root, .staged = staged, .backup = backup };
    }

    fn deinit(self: *InstallTransactionPaths, alloc: Allocator) void {
        mem_utils.free(alloc, self.backup);
        mem_utils.free(alloc, self.staged);
        mem_utils.free(alloc, self.root);
        self.* = undefined;
    }
};

const install_transaction_attempts: usize = 8;
const install_lock_deadline_ms: u64 = 2_000;
const install_lock_dir_name = ".skill-install-locks";

fn fillInstallTransactionToken(_: ?*anyopaque, token: *[16]u8) void {
    io_mod.getIo().random(token);
}

const InstallTransactionTokenOps = struct {
    ctx: ?*anyopaque = null,
    fill: *const fn (?*anyopaque, *[16]u8) void = fillInstallTransactionToken,
};

fn renameInstallPath(_: ?*anyopaque, old_path: []const u8, new_path: []const u8) anyerror!void {
    try std.Io.Dir.renameAbsolute(old_path, new_path, io_mod.getIo());
}

const InstallMutationOps = struct {
    ctx: ?*anyopaque = null,
    rename: *const fn (?*anyopaque, []const u8, []const u8) anyerror!void = renameInstallPath,
};

const CopySkillDirOptions = struct {
    transaction_tokens: InstallTransactionTokenOps = .{},
    lock_ops: io_mod.LockOps = .{},
    lock_deadline_ms: u64 = install_lock_deadline_ms,
    mutation: InstallMutationOps = .{},
};

fn createInstallTransaction(
    alloc: Allocator,
    skills_dir: []const u8,
    token_ops: InstallTransactionTokenOps,
) !InstallTransactionPaths {
    for (0..install_transaction_attempts) |_| {
        var token: [16]u8 = undefined;
        token_ops.fill(token_ops.ctx, &token);
        var transaction = try InstallTransactionPaths.init(alloc, skills_dir, token);
        std.Io.Dir.createDirAbsolute(io_mod.getIo(), transaction.root, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                transaction.deinit(alloc);
                continue;
            },
            else => {
                transaction.deinit(alloc);
                return err;
            },
        };
        return transaction;
    }
    return error.SkillInstallTransactionCollision;
}

fn acquireSkillInstallLock(
    skills_dir: []const u8,
    skill_name: []const u8,
    deadline_ms: u64,
    lock_ops: io_mod.LockOps,
) !io_mod.TimedAdvisoryLock {
    const parent_path = std.fs.path.dirname(skills_dir) orelse return error.InvalidSkillsDirectory;
    var parent = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), parent_path, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer parent.close(io_mod.getIo());

    var lock_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(parent, install_lock_dir_name);
    defer lock_dir.close();
    return io_mod.acquireTimedAdvisoryLockWithOps(&lock_dir, skill_name, deadline_ms, lock_ops) catch |err| switch (err) {
        error.LockBusy => return error.SkillInstallLockBusy,
        error.LockUnsupported => return error.SkillInstallLockUnsupported,
        else => return err,
    };
}

fn copySkillDir(alloc: Allocator, src_dir: []const u8, skills_dir: []const u8, skill_name: []const u8) !void {
    return copySkillDirWithOptions(alloc, src_dir, skills_dir, skill_name, .{});
}

fn copySkillDirWithOptions(
    alloc: Allocator,
    src_dir: []const u8,
    skills_dir: []const u8,
    skill_name: []const u8,
    options: CopySkillDirOptions,
) !void {
    try skill_contract.validateManagedSkillName(skill_name);
    try ensureDir(skills_dir);

    const dest_dir = try std.fs.path.join(alloc, &.{ skills_dir, skill_name });
    defer mem_utils.free(alloc, dest_dir);
    var transaction = try createInstallTransaction(alloc, skills_dir, options.transaction_tokens);
    defer transaction.deinit(alloc);

    var preserve_transaction = false;
    defer if (!preserve_transaction) {
        std.Io.Dir.cwd().deleteTree(io_mod.getIo(), transaction.root) catch |err| {
            telemetry.log(.warn, "skills", .{}, "install transaction cleanup failed path={s} err={s}", .{ transaction.root, @errorName(err) });
        };
    };

    try copyDirRecursive(alloc, src_dir, transaction.staged);

    var install_lock = try acquireSkillInstallLock(skills_dir, skill_name, options.lock_deadline_ms, options.lock_ops);
    defer install_lock.release();

    var moved_existing = true;
    options.mutation.rename(options.mutation.ctx, dest_dir, transaction.backup) catch |err| switch (err) {
        error.FileNotFound => moved_existing = false,
        else => return err,
    };
    options.mutation.rename(options.mutation.ctx, transaction.staged, dest_dir) catch |commit_err| {
        if (moved_existing) {
            options.mutation.rename(options.mutation.ctx, transaction.backup, dest_dir) catch |rollback_err| {
                preserve_transaction = true;
                telemetry.log(
                    .err,
                    "skills",
                    .{},
                    "install rollback failed destination={s} transaction={s} backup={s} commit_err={s} rollback_err={s}",
                    .{ dest_dir, transaction.root, transaction.backup, @errorName(commit_err), @errorName(rollback_err) },
                );
                return error.SkillInstallRollbackFailed;
            };
        }
        return commit_err;
    };
}

fn copyDirRecursive(alloc: Allocator, src_dir: []const u8, dest_dir: []const u8) !void {
    try ensureDir(dest_dir);

    var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), src_dir, .{ .iterate = true });
    defer dir.close(io_mod.getIo());

    var it = dir.iterate();
    while (try it.next(io_mod.getIo())) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".git")) continue;

        const src_path = try std.fs.path.join(alloc, &.{ src_dir, entry.name });
        defer mem_utils.free(alloc, src_path);
        const dst_path = try std.fs.path.join(alloc, &.{ dest_dir, entry.name });
        defer mem_utils.free(alloc, dst_path);

        switch (entry.kind) {
            .directory => try copyDirRecursive(alloc, src_path, dst_path),
            .file => try io_mod.copyFileAtomic(alloc, src_path, dst_path),
            else => {},
        }
    }
}

fn ensureDir(path: []const u8) !void {
    std.Io.Dir.createDirAbsolute(io_mod.getIo(), path, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            if (std.fs.path.dirname(path)) |parent| {
                try ensureDir(parent);
                try std.Io.Dir.createDirAbsolute(io_mod.getIo(), path, .default_dir);
            } else {
                return err;
            }
        },
    };
}

fn resetInstalledSkillFixture(tmp: *std.testing.TmpDir) !void {
    tmp.dir.deleteTree(io_mod.getIo(), "dest/review") catch {};
    try test_env.writeTempFile(tmp, "dest/review/SKILL.md", "old skill\n");
}

fn expectNoInstallTransactionEntries(tmp: *std.testing.TmpDir) !void {
    var dest = try tmp.dir.openDir(io_mod.getIo(), "dest", .{ .iterate = true });
    defer dest.close(io_mod.getIo());
    var entries = dest.iterate();
    while (try entries.next(io_mod.getIo())) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".skill-install-"));
    }
}

const TestTransactionTokenState = struct {
    collision_token: [16]u8,
    fresh_token: [16]u8,
    collision_count: usize,
    calls: usize = 0,
};

fn fillTestTransactionToken(ctx: ?*anyopaque, token: *[16]u8) void {
    const state: *TestTransactionTokenState = @ptrCast(@alignCast(ctx.?));
    token.* = if (state.calls < state.collision_count) state.collision_token else state.fresh_token;
    state.calls += 1;
}

fn testTransactionTokenOps(state: *TestTransactionTokenState) InstallTransactionTokenOps {
    return .{ .ctx = state, .fill = fillTestTransactionToken };
}

fn testInstallLockUnsupported(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
    return error.FileLocksUnsupported;
}

const RollbackLockTestState = struct {
    skills_dir: []const u8,
    skill_name: []const u8,
    rename_calls: usize = 0,
    observed_busy: bool = false,
};

fn renameWithCommitFailure(ctx: ?*anyopaque, old_path: []const u8, new_path: []const u8) anyerror!void {
    const state: *RollbackLockTestState = @ptrCast(@alignCast(ctx.?));
    state.rename_calls += 1;
    if (state.rename_calls == 2) {
        var competing = acquireSkillInstallLock(state.skills_dir, state.skill_name, 0, .{}) catch |err| switch (err) {
            error.SkillInstallLockBusy => {
                state.observed_busy = true;
                return error.InjectedSkillInstallCommitFailure;
            },
            else => return err,
        };
        competing.release();
        return error.SkillInstallLockNotHeld;
    }
    try renameInstallPath(null, old_path, new_path);
}

fn expectFileContents(alloc: Allocator, path: []const u8, expected: []const u8) !void {
    const content = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(content);
    try std.testing.expectEqualStrings(expected, content);
}

test "install transaction creation retries token collisions and fails closed when they are exhausted" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_env.writeTempFile(&tmp, "source/SKILL.md", "new skill\n");
    try resetInstalledSkillFixture(&tmp);

    const source_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_dir);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const installed_path = try std.fs.path.join(alloc, &.{ skills_dir, "review", "SKILL.md" });
    defer alloc.free(installed_path);
    const collision_token = [_]u8{1} ** 16;
    var collision = try InstallTransactionPaths.init(alloc, skills_dir, collision_token);
    defer collision.deinit(alloc);
    try std.Io.Dir.createDirAbsolute(io_mod.getIo(), collision.root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), collision.root) catch {};

    var retry_state = TestTransactionTokenState{
        .collision_token = collision_token,
        .fresh_token = [_]u8{2} ** 16,
        .collision_count = 1,
    };
    var transaction = try createInstallTransaction(alloc, skills_dir, testTransactionTokenOps(&retry_state));
    defer transaction.deinit(alloc);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), transaction.root) catch {};
    try std.testing.expectEqual(@as(usize, 2), retry_state.calls);
    try std.testing.expect(!std.mem.eql(u8, collision.root, transaction.root));

    var exhausted_state = TestTransactionTokenState{
        .collision_token = collision_token,
        .fresh_token = [_]u8{4} ** 16,
        .collision_count = install_transaction_attempts,
    };
    try std.testing.expectError(
        error.SkillInstallTransactionCollision,
        copySkillDirWithOptions(alloc, source_dir, skills_dir, "review", .{
            .transaction_tokens = testTransactionTokenOps(&exhausted_state),
        }),
    );
    try std.testing.expectEqual(install_transaction_attempts, exhausted_state.calls);
    try expectFileContents(alloc, installed_path, "old skill\n");
    var collision_dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), collision.root, .{});
    collision_dir.close(io_mod.getIo());
}

test "skill install locks follow destination filesystem identity" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "dest/review");

    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const destination_aliases = if (tmp.dir.openDir(io_mod.getIo(), "dest/Review", .{})) |opened| blk: {
        var alias_dir = opened;
        alias_dir.close(io_mod.getIo());
        break :blk true;
    } else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };

    var first = try acquireSkillInstallLock(skills_dir, "review", 0, .{});
    defer first.release();
    if (destination_aliases) {
        try std.testing.expectError(
            error.SkillInstallLockBusy,
            acquireSkillInstallLock(skills_dir, "Review", 0, .{}),
        );
    } else {
        var second = try acquireSkillInstallLock(skills_dir, "Review", 0, .{});
        second.release();
    }

    var distinct = try acquireSkillInstallLock(skills_dir, "other", 0, .{});
    distinct.release();
}

test "skill install locks live beside the skills directory and keep valid destination names unexpanded" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "dest", .default_dir);

    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const long_name = "n" ** 240;
    try skill_contract.validateManagedSkillName(long_name);
    var long_lock = try acquireSkillInstallLock(skills_dir, long_name, 0, .{});
    long_lock.release();
    const unusual_name = "Réview 🚀";
    try skill_contract.validateManagedSkillName(unusual_name);
    var unusual_lock = try acquireSkillInstallLock(skills_dir, unusual_name, 0, .{});
    unusual_lock.release();

    const parent_path = std.fs.path.dirname(skills_dir).?;
    var parent = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), parent_path, .{});
    defer parent.close(io_mod.getIo());
    var lock_dir = try parent.openDir(io_mod.getIo(), install_lock_dir_name, .{});
    defer lock_dir.close(io_mod.getIo());
    _ = try lock_dir.statFile(io_mod.getIo(), long_name, .{ .follow_symlinks = false });
    _ = try lock_dir.statFile(io_mod.getIo(), unusual_name, .{ .follow_symlinks = false });

    const inside_path = try std.fs.path.join(alloc, &.{ skills_dir, install_lock_dir_name });
    defer alloc.free(inside_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openDirAbsolute(io_mod.getIo(), inside_path, .{}),
    );
}

test "skill install fails closed and leaves the destination unchanged when locking is unsupported or busy" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_env.writeTempFile(&tmp, "source/SKILL.md", "new skill\n");
    try resetInstalledSkillFixture(&tmp);

    const source_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_dir);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const installed_path = try std.fs.path.join(alloc, &.{ skills_dir, "review", "SKILL.md" });
    defer alloc.free(installed_path);

    try std.testing.expectError(
        error.SkillInstallLockUnsupported,
        copySkillDirWithOptions(alloc, source_dir, skills_dir, "review", .{
            .lock_ops = .{ .try_lock = testInstallLockUnsupported },
        }),
    );
    try expectFileContents(alloc, installed_path, "old skill\n");
    try expectNoInstallTransactionEntries(&tmp);

    {
        var held = try acquireSkillInstallLock(skills_dir, "review", 0, .{});
        defer held.release();
        try std.testing.expectError(
            error.SkillInstallLockBusy,
            copySkillDirWithOptions(alloc, source_dir, skills_dir, "review", .{ .lock_deadline_ms = 0 }),
        );
        try expectFileContents(alloc, installed_path, "old skill\n");
        try expectNoInstallTransactionEntries(&tmp);
    }

    try copySkillDir(alloc, source_dir, skills_dir, "review");
    try expectFileContents(alloc, installed_path, "new skill\n");
}

test "skill install lock remains held through rollback" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_env.writeTempFile(&tmp, "source/SKILL.md", "new skill\n");
    try resetInstalledSkillFixture(&tmp);

    const source_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_dir);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const installed_path = try std.fs.path.join(alloc, &.{ skills_dir, "review", "SKILL.md" });
    defer alloc.free(installed_path);
    var rollback_state = RollbackLockTestState{ .skills_dir = skills_dir, .skill_name = "review" };

    try std.testing.expectError(
        error.InjectedSkillInstallCommitFailure,
        copySkillDirWithOptions(alloc, source_dir, skills_dir, "review", .{
            .mutation = .{ .ctx = &rollback_state, .rename = renameWithCommitFailure },
        }),
    );
    try std.testing.expect(rollback_state.observed_busy);
    try std.testing.expectEqual(@as(usize, 3), rollback_state.rename_calls);
    try expectFileContents(alloc, installed_path, "old skill\n");
    try expectNoInstallTransactionEntries(&tmp);
}

test "copySkillDir preserves the installed skill across allocation failures" {
    const backing = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try test_env.writeTempFile(&tmp, "source/SKILL.md", "new skill\n");
    try test_env.writeTempFile(&tmp, "source/assets/data.txt", "new asset\n");
    try resetInstalledSkillFixture(&tmp);

    const source_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "source");
    defer backing.free(source_dir);
    const skills_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "dest");
    defer backing.free(skills_dir);
    const installed_path = try std.fs.path.join(backing, &.{ skills_dir, "review", "SKILL.md" });
    defer backing.free(installed_path);

    var counting = std.testing.FailingAllocator.init(backing, .{});
    try copySkillDir(counting.allocator(), source_dir, skills_dir, "review");
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

    for (0..counting.alloc_index) |fail_index| {
        try resetInstalledSkillFixture(&tmp);
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (copySkillDir(failing.allocator(), source_dir, skills_dir, "review")) {
            try std.testing.expect(!failing.has_induced_failure);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            const installed = try test_env.readAbsoluteFile(backing, installed_path, 1024);
            defer backing.free(installed);
            try std.testing.expectEqualStrings("old skill\n", installed);
        }
        try expectNoInstallTransactionEntries(&tmp);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

fn writeLargeTempSkill(tmp: *std.testing.TmpDir, sub_path: []const u8, name: []const u8) !void {
    if (std.fs.path.dirname(sub_path)) |parent| {
        try tmp.dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try tmp.dir.createFile(std.testing.io, sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), "---\nname: ");
    try file.writeStreamingAll(io_mod.getIo(), name);
    try file.writeStreamingAll(io_mod.getIo(), "\ndescription: valid large skill\n---\n\n");
    const body_chunk = [_]u8{'x'} ** (16 * 1024);
    for (0..257) |_| try file.writeStreamingAll(io_mod.getIo(), &body_chunk);
    try file.writeStreamingAll(io_mod.getIo(), "\nLARGE_SKILL_TAIL\n");
}

fn expectNoAbsoluteFile(path: []const u8) !void {
    if (std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{})) |opened| {
        var file = opened;
        defer file.close(io_mod.getIo());
        try std.testing.expect(false);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
}

test "managed skill mutations reject traversal before filesystem access" {
    for ([_][]const u8{ "", ".", "..", "nested/name", "nested\\name", "/absolute" }) |name| {
        try std.testing.expectError(error.InvalidSkillName, createSkillTemplate(std.testing.allocator, "/unused", name));
        try std.testing.expectError(error.InvalidSkillName, removeSkill("/unused", name));
        try std.testing.expectError(error.InvalidSkillName, copySkillDir(std.testing.allocator, "/unused-source", "/unused-dest", name));
    }
}

test "installFromSource installs root skills under the directory name and filters by parsed or fallback name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try test_env.writeTempFile(&tmp, "plain/SKILL.md", "# Root\n\nbody\n");
    try test_env.writeTempFile(&tmp, "pack/SKILL.md", "---\nname: parsed-root\ndescription: root\n---\n\nbody\n");
    try test_env.writeTempFile(&tmp, "pack/review/SKILL.md", "---\nname: review\ndescription: nested\n---\n\nbody\n");
    for ([_][]const u8{ "dest-plain", "dest-parsed", "dest-fallback", "dest-missing" }) |name| {
        try tmp.dir.createDirPath(io_mod.getIo(), name);
    }

    const plain_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "plain");
    defer alloc.free(plain_dir);
    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const plain_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest-plain");
    defer alloc.free(plain_dest);
    const parsed_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest-parsed");
    defer alloc.free(parsed_dest);
    const fallback_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest-fallback");
    defer alloc.free(fallback_dest);
    const missing_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest-missing");
    defer alloc.free(missing_dest);

    var plain_result = try installFromSource(alloc, plain_dest, plain_dir, null);
    defer plain_result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), plain_result.installed.items.len);
    try std.testing.expectEqualStrings("plain", plain_result.installed.items[0]);
    const installed_path = try std.fs.path.join(alloc, &.{ plain_dest, "plain", "SKILL.md" });
    defer alloc.free(installed_path);
    try expectFileContents(alloc, installed_path, "# Root\n\nbody\n");

    var parsed_result = try installFromSource(alloc, parsed_dest, pack_dir, "parsed-root");
    defer parsed_result.deinit(alloc);
    var fallback_result = try installFromSource(alloc, fallback_dest, pack_dir, "pack");
    defer fallback_result.deinit(alloc);
    var missing_result = try installFromSource(alloc, missing_dest, pack_dir, "missing");
    defer missing_result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), parsed_result.installed.items.len);
    try std.testing.expectEqualStrings("parsed-root", parsed_result.installed.items[0]);
    try std.testing.expectEqual(@as(usize, 1), fallback_result.installed.items.len);
    try std.testing.expectEqualStrings("parsed-root", fallback_result.installed.items[0]);
    try std.testing.expectEqual(@as(usize, 0), missing_result.installed.items.len);
}

test "installFromSource installs a nested skill under its directory name and reports the parsed metadata name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const skill_content = "---\nname: parsed-review\ndescription: |\n  nested review\n  instructions\n---\n\nbody\n";
    try test_env.writeTempFile(&tmp, "pack/review/SKILL.md", skill_content);
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try std.testing.expectEqualStrings("parsed-review", result.installed.items[0]);

    const installed_path = try std.fs.path.join(alloc, &.{ dest_dir, "review", "SKILL.md" });
    defer alloc.free(installed_path);
    const installed = try test_env.readAbsoluteFile(alloc, installed_path, 1024);
    defer alloc.free(installed);
    try std.testing.expectEqualStrings(skill_content, installed);
}

test "installFromSource copies root and nested skill bodies beyond the former copy cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeLargeTempSkill(&tmp, "pack/SKILL.md", "large-root");
    try writeLargeTempSkill(&tmp, "pack/nested/SKILL.md", "large-nested");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), result.installed.items.len);
    try std.testing.expectEqualStrings("large-root", result.installed.items[0]);
    try std.testing.expectEqualStrings("large-nested", result.installed.items[1]);

    const root_path = try std.fs.path.join(alloc, &.{ dest_dir, "pack", "SKILL.md" });
    defer alloc.free(root_path);
    const nested_path = try std.fs.path.join(alloc, &.{ dest_dir, "nested", "SKILL.md" });
    defer alloc.free(nested_path);
    const root_content = try test_env.readAbsoluteFile(alloc, root_path, 5 * 1024 * 1024);
    defer alloc.free(root_content);
    const nested_content = try test_env.readAbsoluteFile(alloc, nested_path, 5 * 1024 * 1024);
    defer alloc.free(nested_content);
    try std.testing.expect(std.mem.endsWith(u8, root_content, "LARGE_SKILL_TAIL\n"));
    try std.testing.expect(std.mem.endsWith(u8, nested_content, "LARGE_SKILL_TAIL\n"));
}

test "installFromSource skips a symlinked root skill and installs a valid nested neighbor" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try test_env.writeTempFile(&tmp, "outside/SKILL.md", "---\nname: outside\ndescription: outside root\n---\n\nbody\n");
    try test_env.writeTempFile(&tmp, "pack/valid/SKILL.md", "---\nname: valid\ndescription: valid nested skill\n---\n\nbody\n");
    if (comptime @import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "symlink fixture requires POSIX");
    tmp.dir.symLink(std.testing.io, "../outside/SKILL.md", "pack/SKILL.md", .{ .is_directory = false }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return test_tier.skip(.platform_unsupported, "filesystem does not support symlink fixtures");
        return err;
    };
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try std.testing.expectEqualStrings("valid", result.installed.items[0]);

    const root_path = try std.fs.path.join(alloc, &.{ dest_dir, "pack", "SKILL.md" });
    defer alloc.free(root_path);
    const nested_path = try std.fs.path.join(alloc, &.{ dest_dir, "valid", "SKILL.md" });
    defer alloc.free(nested_path);
    try expectNoAbsoluteFile(root_path);
    const nested = try test_env.readAbsoluteFile(alloc, nested_path, 1024);
    defer alloc.free(nested);
    try std.testing.expect(std.mem.find(u8, nested, "valid nested skill") != null);
}

test "installFromSource skips malformed metadata and unsafe destination names and installs only the valid skill" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try test_env.writeTempFile(&tmp, "bad\\root/SKILL.md", "# Root\n\nbody\n");
    try test_env.writeTempFile(&tmp, "bad\\root/valid/SKILL.md", "---\nname: valid\ndescription: valid nested skill\n---\n\nbody\n");
    try test_env.writeTempFile(&tmp, "pack/bad\\nested/SKILL.md", "---\nname: nested\ndescription: invalid destination\n---\n\nbody\n");
    try test_env.writeTempFile(
        &tmp,
        "pack/malformed/SKILL.md",
        "---\nname: malformed\ndescription: first line\n  continued: description\n---\n\nMALFORMED BODY\n",
    );
    try test_env.writeTempFile(&tmp, "pack/valid/SKILL.md", "---\nname: valid\ndescription: valid sibling\n---\n\nVALID BODY\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    for ([_][]const u8{ "bad\\root", "pack" }) |source| {
        const source_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, source);
        defer alloc.free(source_dir);
        var result = try installFromSource(alloc, dest_dir, source_dir, null);
        defer result.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
        try std.testing.expectEqualStrings("valid", result.installed.items[0]);
    }

    const malformed_path = try std.fs.path.join(alloc, &.{ dest_dir, "malformed", "SKILL.md" });
    defer alloc.free(malformed_path);
    try expectNoAbsoluteFile(malformed_path);
    const valid_path = try std.fs.path.join(alloc, &.{ dest_dir, "valid", "SKILL.md" });
    defer alloc.free(valid_path);
    const installed = try test_env.readAbsoluteFile(alloc, valid_path, 1024);
    defer alloc.free(installed);
    try std.testing.expect(std.mem.find(u8, installed, "VALID BODY") != null);
}

test "installFromDirectory propagates root and nested metadata operational failures" {
    const alloc = std.testing.allocator;
    const FailReader = struct {
        fn canceled(_: Allocator, _: *std.Io.File) InstallMetadataReadError!?[]u8 {
            return error.Canceled;
        }

        fn systemResources(_: Allocator, _: *std.Io.File) InstallMetadataReadError!?[]u8 {
            return error.SystemResources;
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_env.writeTempFile(&tmp, "root-pack/SKILL.md", "---\nname: root\n---\nbody\n");
    try test_env.writeTempFile(&tmp, "nested-pack/nested/SKILL.md", "---\nname: nested\n---\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "root-dest");
    try tmp.dir.createDirPath(io_mod.getIo(), "nested-dest");

    const root_pack = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "root-pack");
    defer alloc.free(root_pack);
    const nested_pack = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "nested-pack");
    defer alloc.free(nested_pack);
    const root_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "root-dest");
    defer alloc.free(root_dest);
    const nested_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "nested-dest");
    defer alloc.free(nested_dest);

    try std.testing.expectError(
        error.Canceled,
        installFromDirectoryWithMetadataReader(
            alloc,
            root_dest,
            root_pack,
            "root-pack",
            null,
            FailReader.canceled,
        ),
    );
    try std.testing.expectError(
        error.SystemResources,
        installFromDirectoryWithMetadataReader(
            alloc,
            nested_dest,
            nested_pack,
            "nested-pack",
            null,
            FailReader.systemResources,
        ),
    );
}

test "installFromDirectory propagates nested metadata allocation failures" {
    const backing = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try test_env.writeTempFile(&tmp, "pack/nested/SKILL.md", "---\nname: nested\ndescription: nested skill\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "pack");
    defer backing.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "dest");
    defer backing.free(dest_dir);

    var counting = std.testing.FailingAllocator.init(backing, .{});
    var counted = try installFromDirectory(counting.allocator(), dest_dir, pack_dir, "pack", null);
    counted.deinit(counting.allocator());
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

    for (0..counting.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (installFromDirectory(failing.allocator(), dest_dir, pack_dir, "pack", null)) |result| {
            var owned = result;
            owned.deinit(failing.allocator());
            try std.testing.expect(!failing.has_induced_failure);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "install_skill clone output drain consumes stdout and stderr" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi)
        return test_tier.skip(.platform_unsupported, "clone drain fixture requires a POSIX shell");
    const script =
        "i=0; " ++
        "while [ $i -lt 4096 ]; do " ++
        "printf 'stdout-line-%04d\\n' \"$i\"; " ++
        "printf 'stderr-line-%04d\\n' \"$i\" >&2; " ++
        "i=$((i + 1)); " ++
        "done";
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    var child = std.process.spawn(io_mod.getIo(), .{
        .argv = &argv,
        .stderr = .pipe,
        .stdout = .pipe,
    }) catch |err| switch (err) {
        error.FileNotFound => return test_tier.skip(.missing_tool, "clone drain fixture requires /bin/sh"),
        else => return err,
    };

    var child_needs_cleanup = true;
    errdefer if (child_needs_cleanup) child.kill(io_mod.getIo());

    try drainCloneOutput(std.testing.allocator, &child);
    const term = try child.wait(io_mod.getIo());
    child_needs_cleanup = false;

    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.TestExpectedEqual,
    }
}

test "normalizeInstallRequest resolves aliases shorthand and skills URLs and rejects blank or conflicting filters" {
    try std.testing.expectError(error.InvalidSkillInstallSource, normalizeInstallRequest(std.testing.allocator, " \t\r\n", null));
    try std.testing.expectError(
        error.ConflictingSkillInstallFilter,
        normalizeInstallRequest(std.testing.allocator, "npx skills add vercel-labs/agent-skills@inline --skill command", "explicit"),
    );

    const cases = [_]struct { input: []const u8, explicit: ?[]const u8 = null, filter: []const u8 }{
        .{ .input = "npx skills add vercel-labs/agent-skills --skill review -g -y", .filter = "review" },
        .{ .input = "bunx skills add vercel-labs/agent-skills --skill=review --yes", .filter = "review" },
        .{ .input = "vercel-labs/agent-skills@vercel-react-best-practices", .filter = "vercel-react-best-practices" },
        .{ .input = "https://skills.sh/vercel-labs/agent-skills/vercel-react-best-practices", .filter = "vercel-react-best-practices" },
        .{ .input = "npx skills add vercel-labs/agent-skills@same --skill=", .explicit = "same", .filter = "same" },
    };
    for (cases) |case| {
        var request = try normalizeInstallRequest(std.testing.allocator, case.input, case.explicit);
        defer request.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("vercel-labs/agent-skills", request.source);
        try std.testing.expectEqualStrings(case.filter, request.filter.?);
    }
}

test "copySkillDir preserves nested assets and skips git entries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try test_env.writeTempFile(&tmp, "src/SKILL.md", "---\nname: copied\ndescription: copied\n---\n\nbody\n");
    try test_env.writeTempFile(&tmp, "src/assets/data.txt", "hello\n");
    try test_env.writeTempFile(&tmp, "src/.git/config", "secret\n");
    try test_env.writeTempFile(&tmp, "src/.github/workflows/test.yml", "skip\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const src_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src");
    defer alloc.free(src_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    try copySkillDir(alloc, src_dir, dest_dir, "copied");

    const asset_path = try std.fs.path.join(alloc, &.{ dest_dir, "copied", "assets", "data.txt" });
    defer alloc.free(asset_path);
    const asset = try test_env.readAbsoluteFile(alloc, asset_path, 1024);
    defer alloc.free(asset);
    try std.testing.expectEqualStrings("hello\n", asset);

    const git_path = try std.fs.path.join(alloc, &.{ dest_dir, "copied", ".git", "config" });
    defer alloc.free(git_path);
    const github_path = try std.fs.path.join(alloc, &.{ dest_dir, "copied", ".github", "workflows", "test.yml" });
    defer alloc.free(github_path);
    try expectNoAbsoluteFile(git_path);
    try expectNoAbsoluteFile(github_path);
}

const StaticSkill = struct {
    name: []const u8,
    info: SkillInfo,
};

const StaticSkillCtx = struct {
    skills: []const StaticSkill,
};

fn findStaticSkill(ctx: *anyopaque, name: []const u8) ?SkillInfo {
    const static_ctx: *StaticSkillCtx = @ptrCast(@alignCast(ctx));
    for (static_ctx.skills) |skill| {
        if (std.mem.eql(u8, skill.name, name)) return skill.info;
    }
    return null;
}

fn staticCommandRequest(skills_dir: []const u8, static_ctx: *StaticSkillCtx) CommandRequest {
    return .{
        .skills_dir = skills_dir,
        .find_ctx = @ptrCast(static_ctx),
        .find_skill = findStaticSkill,
    };
}

test "built-in skills command parses install aliases and filters" {
    const add_command = parseCommand("add vercel-labs/agent-skills --skill review");
    switch (add_command) {
        .install => |install| {
            try std.testing.expectEqualStrings("vercel-labs/agent-skills", install.source);
            try std.testing.expectEqualStrings("review", install.filter.?);
        },
        else => return error.TestExpectedEqual,
    }

    const install_command = parseCommand("install vercel-labs/agent-skills --skill=workflow");
    switch (install_command) {
        .install => |install| {
            try std.testing.expectEqualStrings("vercel-labs/agent-skills", install.source);
            try std.testing.expectEqualStrings("workflow", install.filter.?);
        },
        else => return error.TestExpectedEqual,
    }
}

test "built-in skills install cleans empty result before notice allocation failure" {
    const backing = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try test_env.writeTempFile(&tmp, "pack/SKILL.md", "---\nname: root-skill\ndescription: root\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "pack");
    defer backing.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "dest");
    defer backing.free(dest_dir);
    var static_ctx = StaticSkillCtx{ .skills = &.{} };

    var counting = std.testing.FailingAllocator.init(backing, .{});
    var counted = try command_provider.executeCommand(
        counting.allocator(),
        .{ .install = .{ .source = pack_dir, .filter = "missing" } },
        staticCommandRequest(dest_dir, &static_ctx),
    );
    counted.deinit(counting.allocator());
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

    for (0..counting.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (command_provider.executeCommand(
            failing.allocator(),
            .{ .install = .{ .source = pack_dir, .filter = "missing" } },
            staticCommandRequest(dest_dir, &static_ctx),
        )) |result| {
            var owned = result;
            owned.deinit(failing.allocator());
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "built-in skills command creates a missing managed root and removes the managed skill" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const skills_dir = try std.fs.path.join(alloc, &.{ root, "home", ".reirin", "skills" });
    defer alloc.free(skills_dir);

    var empty_ctx = StaticSkillCtx{ .skills = &.{} };
    var created = try executeCommand(alloc, parseCommand("create exact-skill"), staticCommandRequest(skills_dir, &empty_ctx));
    defer created.deinit(alloc);
    switch (created) {
        .notice => |notice| {
            const text = try notice.text.render(alloc, .en);
            defer alloc.free(text);
            try std.testing.expect(std.mem.startsWith(u8, text, "Created "));
            try std.testing.expect(notice.reload);
        },
        else => return error.TestExpectedEqual,
    }

    const skill_dir = try std.fs.path.join(alloc, &.{ skills_dir, "exact-skill" });
    defer alloc.free(skill_dir);
    const skill_file = try std.fs.path.join(alloc, &.{ skill_dir, "SKILL.md" });
    defer alloc.free(skill_file);
    const content = try test_env.readAbsoluteFile(alloc, skill_file, 1024 * 1024);
    defer alloc.free(content);
    try std.testing.expect(std.mem.find(u8, content, "name: exact-skill") != null);

    const skills = [_]StaticSkill{.{
        .name = "exact-skill",
        .info = .{
            .path = skill_dir,
            .source_label = .{ .literal = "managed test skills" },
            .managed_install = true,
        },
    }};
    var managed_ctx = StaticSkillCtx{ .skills = &skills };

    var removed = try executeCommand(alloc, parseCommand("remove exact-skill"), staticCommandRequest(skills_dir, &managed_ctx));
    defer removed.deinit(alloc);
    switch (removed) {
        .notice => |notice| {
            const text = try notice.text.render(alloc, .en);
            defer alloc.free(text);
            try std.testing.expectEqualStrings("Removed skill 'exact-skill'.", text);
            try std.testing.expect(notice.reload);
        },
        else => return error.TestExpectedEqual,
    }
    try expectNoAbsoluteFile(skill_file);
}

test "built-in skills command reports invalid create names without escaping the command boundary" {
    var empty_ctx = StaticSkillCtx{ .skills = &.{} };
    const invalid_names = [_][]const u8{ "..", "nested/name", "nested\\name", "/absolute" };

    for (invalid_names) |name| {
        var result = try executeCommand(
            std.testing.allocator,
            .{ .create = name },
            staticCommandRequest("/unused", &empty_ctx),
        );
        defer result.deinit(std.testing.allocator);

        switch (result) {
            .notice => |notice| {
                const text = try notice.text.render(std.testing.allocator, .en);
                defer std.testing.allocator.free(text);
                try std.testing.expectEqualStrings(
                    "Invalid skill name. Use a single directory name without '/' or '\\'.",
                    text,
                );
                try std.testing.expect(!notice.reload);
            },
            else => return error.TestExpectedEqual,
        }
    }
}

test "built-in skills command refuses to remove compatibility roots" {
    const alloc = std.testing.allocator;
    const skills = [_]StaticSkill{.{
        .name = "workspace",
        .info = .{
            .path = "/tmp/workspace/skills/workspace",
            .source_label = skill_runtime.skillSourceText(.workspace_shared),
            .managed_install = false,
        },
    }};
    var static_ctx = StaticSkillCtx{ .skills = &skills };

    var result = try executeCommand(alloc, parseCommand("remove workspace"), staticCommandRequest("/tmp/skills", &static_ctx));
    defer result.deinit(alloc);

    switch (result) {
        .notice => |notice| {
            try std.testing.expect(notice.text == .catalog);
            try std.testing.expectEqualStrings("not_managed", notice.text.catalog.id);
            const japanese = try notice.text.render(alloc, .ja);
            defer alloc.free(japanese);
            try std.testing.expect(std.mem.find(u8, japanese, "/tmp/workspace/skills/workspace") != null);
            try std.testing.expect(!notice.reload);
        },
        else => return error.TestExpectedEqual,
    }
}
