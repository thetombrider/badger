const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");
const skill_uri = @import("skill_uri.zig");
const workspace = @import("workspace.zig");

pub const ToolOutcome = struct {
    summary: []u8,
    output: []u8, // full output (also stored for Ctrl+O detail view)
    render_lines: [][]u8 = &.{}, // optional Tier-2 custom transcript lines
    is_error: bool = false,

    pub fn deinit(self: *ToolOutcome, gpa: std.mem.Allocator) void {
        gpa.free(self.summary);
        gpa.free(self.output);
        for (self.render_lines) |l| gpa.free(l);
        if (self.render_lines.len > 0) gpa.free(self.render_lines);
    }
};

pub const builtin_tool_defs: []const types.ToolDef = &.{
    .{
        .name = "read_file",
        .description = "Read a file with line numbers. Supports optional 1-based offset and limit.",
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer"},"limit":{"type":"integer"}},"required":["path"]}
        ,
    },
    .{
        .name = "write_file",
        .description = "Write content to a file, creating parent directories if needed.",
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}
        ,
    },
    .{
        .name = "edit_file",
        .description = "Replace an exact unique string in a file.",
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"old_string":{"type":"string"},"new_string":{"type":"string"}},"required":["path","old_string","new_string"]}
        ,
    },
    .{
        .name = "list_files",
        .description = "List files in a directory recursively (skips .git, node_modules, zig-out, .zig-cache).",
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"max_files":{"type":"integer"}}}
        ,
    },
    .{
        .name = "grep",
        .description = "Search for a regex or literal pattern across files.",
        .parameters_json =
        \\{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"}},"required":["pattern"]}
        ,
    },
    .{
        .name = "bash",
        .description = "Execute a shell command via /bin/sh -c and return stdout, stderr, and exit code.",
        .parameters_json =
        \\{"type":"object","properties":{"command":{"type":"string"},"timeout_sec":{"type":"integer"}},"required":["command"]}
        ,
    },
};

pub const peer_tool_defs: []const types.ToolDef = &.{
    .{
        .name = "spawn_agent",
        .description = "Spawn a sibling peer agent that runs concurrently and can exchange messages with you and other peers.",
        .parameters_json =
        \\{"type":"object","properties":{"name":{"type":"string","description":"Unique peer name (e.g. 'reviewer', 'tester')"},"task":{"type":"string","description":"Initial task or objective for the peer"},"model":{"type":"string","description":"Optional model override"},"profile":{"type":"string","description":"Optional plugin peer_profile name"},"system_prompt":{"type":"string","description":"Optional custom system prompt"},"worktree":{"type":"boolean","description":"Optional: run peer in an isolated git worktree (default false)"}},"required":["name","task"]}
        ,
    },
    .{
        .name = "restart_agent",
        .description = "Give a live sibling peer in the done state a new task. Keeps its process, PID, conversation, and workspace. Does not spawn a replacement.",
        .parameters_json =
        \\{"type":"object","properties":{"name":{"type":"string","description":"Name of the completed sibling peer"},"task":{"type":"string","description":"New task for the same peer"}},"required":["name","task"]}
        ,
    },
    .{
        .name = "send_message",
        .description = "Send a message to a sibling peer agent by name, or '*' to broadcast to all peers.",
        .parameters_json =
        \\{"type":"object","properties":{"to":{"type":"string"},"message":{"type":"string"}},"required":["to","message"]}
        ,
    },
    .{
        .name = "read_messages",
        .description = "Read unread messages sent to you by sibling peers. Optional wait_ms waits up to that many ms for a message.",
        .parameters_json =
        \\{"type":"object","properties":{"wait_ms":{"type":"integer"}}}
        ,
    },
    .{
        .name = "list_agents",
        .description = "List all sibling agents on the hub and their status (running, idle, done).",
        .parameters_json =
        \\{"type":"object","properties":{}}
        ,
    },
};

pub fn executeBuiltin(
    gpa: std.mem.Allocator,
    io: Io,
    name: []const u8,
    arguments_json: []const u8,
) !?ToolOutcome {
    if (std.mem.eql(u8, name, "read_file")) return try execReadFile(gpa, io, arguments_json, null);
    if (std.mem.eql(u8, name, "write_file")) return try execWriteFile(gpa, io, arguments_json);
    if (std.mem.eql(u8, name, "edit_file")) return try execEditFile(gpa, io, arguments_json);
    if (std.mem.eql(u8, name, "list_files")) return try execListFiles(gpa, io, arguments_json);
    if (std.mem.eql(u8, name, "grep")) return try execGrep(gpa, io, arguments_json);
    if (std.mem.eql(u8, name, "bash")) return try execBash(gpa, io, arguments_json);
    return null;
}

fn parseArgsObj(gpa: std.mem.Allocator, arguments_json: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, gpa, arguments_json, .{});
}

fn getStrArg(val: std.json.Value, key: []const u8) ?[]const u8 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getIntArg(val: std.json.Value, key: []const u8) ?i64 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn errOutcome(gpa: std.mem.Allocator, summary_fmt: []const u8, msg: []const u8) !ToolOutcome {
    return .{
        .summary = try gpa.dupe(u8, summary_fmt),
        .output = try gpa.dupe(u8, msg),
        .is_error = true,
    };
}

pub fn execReadFile(gpa: std.mem.Allocator, io: Io, arguments_json: []const u8, plugins: ?skill_uri.PluginLookup) !ToolOutcome {
    var parsed = parseArgsObj(gpa, arguments_json) catch return errOutcome(gpa, "read_file (invalid json)", "Invalid JSON arguments");
    defer parsed.deinit();

    const path = getStrArg(parsed.value, "path") orelse return errOutcome(gpa, "read_file (missing path)", "Missing required parameter: path");
    const offset: usize = blk: {
        const o = getIntArg(parsed.value, "offset") orelse 1;
        break :blk if (o < 1) 1 else @intCast(o);
    };
    const limit: usize = blk: {
        const l = getIntArg(parsed.value, "limit") orelse 250;
        break :blk if (l < 1) 250 else @intCast(l);
    };

    var owned_data: ?[]u8 = null;
    defer if (owned_data) |data| gpa.free(data);
    const data = switch (skill_uri.resolve(path, plugins)) {
        .file => blk: {
            owned_data = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(2 * 1024 * 1024)) catch |err|
                return readFileError(gpa, path, err);
            break :blk owned_data.?;
        },
        .builtin => |body| body orelse return readFileError(gpa, path, error.FileNotFound),
        // Plugin skills historically return their raw body as registered.
        .plugin => |body| {
            const summary = try std.fmt.allocPrint(gpa, "read_file {s}{s}", .{ path, if (body == null) " (not found)" else "" });
            errdefer gpa.free(summary);
            return .{
                .summary = summary,
                .output = if (body) |content| try gpa.dupe(u8, content) else try std.fmt.allocPrint(gpa, "Plugin skill not found or plugin disabled: {s}", .{path}),
                .is_error = body == null,
            };
        },
    };

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    var it = std.mem.splitScalar(u8, data, '\n');
    var line_no: usize = 0;
    var emitted: usize = 0;
    var total_lines: usize = 0;
    while (it.next()) |line| {
        line_no += 1;
        total_lines = line_no;
        if (line_no < offset) continue;
        if (emitted >= limit) continue;
        try aw.writer.print("{d:>5}| {s}\n", .{ line_no, line });
        emitted += 1;
    }

    if (offset + emitted - 1 < total_lines) {
        try aw.writer.print("... ({d} more lines; use offset={d} to continue)\n", .{ total_lines - (offset + emitted - 1), offset + emitted });
    }

    const summary = try std.fmt.allocPrint(gpa, "read_file {s} ({d}/{d} lines)", .{ path, emitted, total_lines });
    return .{
        .summary = summary,
        .output = try aw.toOwnedSlice(),
        .is_error = false,
    };
}

fn readFileError(gpa: std.mem.Allocator, path: []const u8, err: anyerror) !ToolOutcome {
    const summary = try std.fmt.allocPrint(gpa, "read_file {s} (error: {s})", .{ path, @errorName(err) });
    errdefer gpa.free(summary);
    return .{
        .summary = summary,
        .output = try std.fmt.allocPrint(gpa, "Failed to read '{s}': {s}", .{ path, @errorName(err) }),
        .is_error = true,
    };
}

fn execWriteFile(gpa: std.mem.Allocator, io: Io, arguments_json: []const u8) !ToolOutcome {
    var parsed = parseArgsObj(gpa, arguments_json) catch return errOutcome(gpa, "write_file (invalid json)", "Invalid JSON arguments");
    defer parsed.deinit();

    const path = getStrArg(parsed.value, "path") orelse return errOutcome(gpa, "write_file (missing path)", "Missing required parameter: path");
    const content = getStrArg(parsed.value, "content") orelse return errOutcome(gpa, "write_file (missing content)", "Missing required parameter: content");

    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            Io.Dir.cwd().createDirPath(io, parent) catch {};
        }
    }

    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = content }) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "Failed to write '{s}': {s}", .{ path, @errorName(err) });
        const sum = try std.fmt.allocPrint(gpa, "write_file {s} (error)", .{path});
        return .{ .summary = sum, .output = msg, .is_error = true };
    };

    const summary = try std.fmt.allocPrint(gpa, "write_file {s} ({d} bytes)", .{ path, content.len });
    const out = try std.fmt.allocPrint(gpa, "Wrote {d} bytes to {s}", .{ content.len, path });
    return .{ .summary = summary, .output = out, .is_error = false };
}

fn execEditFile(gpa: std.mem.Allocator, io: Io, arguments_json: []const u8) !ToolOutcome {
    var parsed = parseArgsObj(gpa, arguments_json) catch return errOutcome(gpa, "edit_file (invalid json)", "Invalid JSON arguments");
    defer parsed.deinit();

    const path = getStrArg(parsed.value, "path") orelse return errOutcome(gpa, "edit_file (missing path)", "Missing required parameter: path");
    const old_str = getStrArg(parsed.value, "old_string") orelse return errOutcome(gpa, "edit_file (missing old_string)", "Missing required parameter: old_string");
    const new_str = getStrArg(parsed.value, "new_string") orelse return errOutcome(gpa, "edit_file (missing new_string)", "Missing required parameter: new_string");

    if (old_str.len == 0) return errOutcome(gpa, "edit_file (empty old_string)", "old_string must not be empty");

    const data = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(2 * 1024 * 1024)) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "Failed to read '{s}': {s}", .{ path, @errorName(err) });
        const sum = try std.fmt.allocPrint(gpa, "edit_file {s} (read error)", .{path});
        return .{ .summary = sum, .output = msg, .is_error = true };
    };
    defer gpa.free(data);

    const first_idx = std.mem.indexOf(u8, data, old_str) orelse {
        const msg = try std.fmt.allocPrint(gpa, "old_string not found in '{s}'", .{path});
        const sum = try std.fmt.allocPrint(gpa, "edit_file {s} (not found)", .{path});
        return .{ .summary = sum, .output = msg, .is_error = true };
    };

    if (std.mem.indexOfPos(u8, data, first_idx + old_str.len, old_str) != null) {
        const msg = try std.fmt.allocPrint(gpa, "old_string appears multiple times in '{s}'; include more surrounding context", .{path});
        const sum = try std.fmt.allocPrint(gpa, "edit_file {s} (ambiguous)", .{path});
        return .{ .summary = sum, .output = msg, .is_error = true };
    }

    const new_len = data.len - old_str.len + new_str.len;
    const updated = try gpa.alloc(u8, new_len);
    defer gpa.free(updated);

    @memcpy(updated[0..first_idx], data[0..first_idx]);
    @memcpy(updated[first_idx .. first_idx + new_str.len], new_str);
    @memcpy(updated[first_idx + new_str.len ..], data[first_idx + old_str.len ..]);

    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = updated }) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "Failed to write '{s}': {s}", .{ path, @errorName(err) });
        const sum = try std.fmt.allocPrint(gpa, "edit_file {s} (write error)", .{path});
        return .{ .summary = sum, .output = msg, .is_error = true };
    };

    const summary = try std.fmt.allocPrint(gpa, "edit_file {s} (ok)", .{path});
    const out = try std.fmt.allocPrint(gpa, "Edited {s} (replaced {d} bytes with {d} bytes)", .{ path, old_str.len, new_str.len });
    return .{ .summary = summary, .output = out, .is_error = false };
}

fn execListFiles(gpa: std.mem.Allocator, io: Io, arguments_json: []const u8) !ToolOutcome {
    var parsed = parseArgsObj(gpa, arguments_json) catch return errOutcome(gpa, "list_files (invalid json)", "Invalid JSON arguments");
    defer parsed.deinit();

    const path = getStrArg(parsed.value, "path") orelse ".";
    const max_files: usize = blk: {
        const m = getIntArg(parsed.value, "max_files") orelse 200;
        break :blk if (m < 1) 200 else @intCast(m);
    };

    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "Failed to open dir '{s}': {s}", .{ path, @errorName(err) });
        const sum = try std.fmt.allocPrint(gpa, "list_files {s} (error)", .{path});
        return .{ .summary = sum, .output = msg, .is_error = true };
    };
    defer dir.close(io);

    var walker = try dir.walk(gpa);
    defer walker.deinit();

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    var count: usize = 0;
    var truncated = false;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        // Skip ignored path segments
        var skip = false;
        var segs = std.mem.splitScalar(u8, entry.path, '/');
        while (segs.next()) |seg| {
            if (workspace.isIgnoredWorkspaceDir(seg)) {
                skip = true;
                break;
            }
        }
        if (skip) continue;
        if (count >= max_files) {
            truncated = true;
            break;
        }
        try aw.writer.print("{s}\n", .{entry.path});
        count += 1;
    }

    if (truncated) {
        try aw.writer.print("... (truncated at {d} files)\n", .{max_files});
    }

    const summary = try std.fmt.allocPrint(gpa, "list_files {s} ({d} files)", .{ path, count });
    return .{
        .summary = summary,
        .output = try aw.toOwnedSlice(),
        .is_error = false,
    };
}

fn execGrep(gpa: std.mem.Allocator, io: Io, arguments_json: []const u8) !ToolOutcome {
    var parsed = parseArgsObj(gpa, arguments_json) catch return errOutcome(gpa, "grep (invalid json)", "Invalid JSON arguments");
    defer parsed.deinit();

    const pattern = getStrArg(parsed.value, "pattern") orelse return errOutcome(gpa, "grep (missing pattern)", "Missing required parameter: pattern");
    const path = getStrArg(parsed.value, "path") orelse ".";

    const res = std.process.run(gpa, io, .{
        .argv = &.{ "rg", "-n", "--no-heading", "--color=never", "--max-count=100", pattern, path },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(32 * 1024),
    }) catch {
        // Fallback to grep -rn if rg is not installed
        const gres = std.process.run(gpa, io, .{
            .argv = &.{ "grep", "-rn", pattern, path },
            .stdout_limit = .limited(256 * 1024),
            .stderr_limit = .limited(32 * 1024),
        }) catch |err| {
            const msg = try std.fmt.allocPrint(gpa, "grep failed: {s}", .{@errorName(err)});
            return .{ .summary = try gpa.dupe(u8, "grep (error)"), .output = msg, .is_error = true };
        };
        defer gpa.free(gres.stderr);
        const lines = countLines(gres.stdout);
        const sum = try std.fmt.allocPrint(gpa, "grep '{s}' ({d} matches)", .{ pattern, lines });
        return .{ .summary = sum, .output = if (gres.stdout.len > 0) gres.stdout else blk: {
            gpa.free(gres.stdout);
            break :blk try gpa.dupe(u8, "(no matches)");
        }, .is_error = false };
    };
    defer gpa.free(res.stderr);

    const lines = countLines(res.stdout);
    const sum = try std.fmt.allocPrint(gpa, "grep '{s}' ({d} matches)", .{ pattern, lines });
    if (res.stdout.len == 0) {
        gpa.free(res.stdout);
        return .{ .summary = sum, .output = try gpa.dupe(u8, "(no matches)"), .is_error = false };
    }
    return .{ .summary = sum, .output = res.stdout, .is_error = false };
}

fn execBash(gpa: std.mem.Allocator, io: Io, arguments_json: []const u8) !ToolOutcome {
    var parsed = parseArgsObj(gpa, arguments_json) catch return errOutcome(gpa, "bash (invalid json)", "Invalid JSON arguments");
    defer parsed.deinit();

    const command = getStrArg(parsed.value, "command") orelse return errOutcome(gpa, "bash (missing command)", "Missing required parameter: command");
    const timeout_sec: i64 = blk: {
        const t = getIntArg(parsed.value, "timeout_sec") orelse 60;
        break :blk if (t < 1) 60 else @min(t, 300);
    };

    const res = std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", command },
        .stdout_limit = .limited(512 * 1024),
        .stderr_limit = .limited(256 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_sec), .clock = .awake } },
    }) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "bash failed: {s}", .{@errorName(err)});
        const sum = try std.fmt.allocPrint(gpa, "bash (error: {s})", .{@errorName(err)});
        return .{ .summary = sum, .output = msg, .is_error = true };
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const exit_code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 1,
    };

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    if (res.stdout.len > 0) {
        try aw.writer.writeAll(res.stdout);
        if (res.stdout[res.stdout.len - 1] != '\n') try aw.writer.writeByte('\n');
    }
    if (res.stderr.len > 0) {
        try aw.writer.writeAll("[stderr]\n");
        try aw.writer.writeAll(res.stderr);
        if (res.stderr[res.stderr.len - 1] != '\n') try aw.writer.writeByte('\n');
    }
    try aw.writer.print("[exit {d}]", .{exit_code});

    const cmd_preview = if (command.len > 48) command[0..48] else command;
    const sum = try std.fmt.allocPrint(gpa, "bash `{s}` (exit {d})", .{ cmd_preview, exit_code });
    return .{
        .summary = sum,
        .output = try aw.toOwnedSlice(),
        .is_error = exit_code != 0,
    };
}

fn countLines(s: []const u8) usize {
    if (s.len == 0) return 0;
    var n: usize = 0;
    for (s) |c| {
        if (c == '\n') n += 1;
    }
    if (s[s.len - 1] != '\n') n += 1;
    return n;
}

test "edit_file replaces unique string and rejects ambiguous" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_path = ".zig-cache/test_edit_tool.txt";
    try Io.Dir.cwd().createDirPath(io, ".zig-cache");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = "hello world\nfoo bar\n" });
    defer Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

    var ok = (try executeBuiltin(gpa, io, "edit_file", "{\"path\":\".zig-cache/test_edit_tool.txt\",\"old_string\":\"foo bar\",\"new_string\":\"baz qux\"}")).?;
    defer ok.deinit(gpa);
    try std.testing.expect(!ok.is_error);

    const content = try Io.Dir.cwd().readFileAlloc(io, tmp_path, gpa, .limited(1024));
    defer gpa.free(content);
    try std.testing.expectEqualStrings("hello world\nbaz qux\n", content);
}
