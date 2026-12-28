const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const types = @import("types.zig");
const agent_mod = @import("agent.zig");
const hub_mod = @import("hub.zig");
const md = @import("markdown.zig");
const session = @import("session.zig");
const hooks = @import("hooks.zig");
const approvals = @import("approvals.zig");
const config = @import("config.zig");
const auth = @import("auth.zig");
const ui = @import("ui.zig");
const mcp = @import("mcp.zig");

pub const CliContext = struct {
    gpa: std.mem.Allocator,
    io: Io,
    agent: *agent_mod.Agent,
    hub: *hub_mod.AgentHub,
    env: ?*const std.process.Environ.Map = null,
    owned_cfg_strings: std.ArrayList([]u8) = .empty,
    workspace_files: std.ArrayList([]u8) = .empty,
    skills: std.ArrayList(config.SkillEntry) = .empty,
    requested_skills: []const []const u8 = &.{},
    base_system_prompt: ?[]const u8 = null,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    approval_active: std.atomic.Value(bool) = .init(false),
    is_tty: bool,
    is_sibling_pane: bool = false,
    peer_completed: bool = false,
    approvals_enabled: bool = true,
    approval_policy: approvals.ApprovalPolicy,
    stream_to_stdout: bool = true,
    json_mode: bool = false,
    stream_json: bool = false,
    out_mutex: Io.Mutex = .init,
    renderer: md.StreamRenderer,
    // Inline prompt & streaming state (guarded by out_mutex)
    git_branch: ?[]u8 = null,
    turn_active: bool = false,
    tool_approval: ?bool = null,
    approval_overlay: ?[]u8 = null,
    approval_frame_rows: usize = 4,
    working_input: bool = false,
    working_started_ns: i128 = 0,
    cancelling_started_ns: ?i128 = null,
    working_total_tokens: u64 = 0,
    working_draft: std.ArrayList(u8) = .empty,
    queued_input: std.ArrayList([]u8) = .empty,
    queue_selected: ?usize = null,
    pending_events: std.ArrayList([]u8) = .empty,
    pending_images: std.ArrayList(types.ImageAttachment) = .empty,
    prompt_active: bool = false,
    picker_active: bool = false,
    prompt_cursor_row: usize = 0,
    // Display width of each prompt row above the cursor, then the cursor's column in its own row.
    prompt_row_widths: std.ArrayList(usize) = .empty,
    working_rule_up: usize = 0,
    prompt_size: TerminalSize = .{},
    prompt_text: []const u8 = "",
    prompt_cursor: usize = 0,
    slash_menu_idx: usize = 0,
    slash_menu_dismissed: bool = false,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        agent: *agent_mod.Agent,
        hub: *hub_mod.AgentHub,
        is_tty: bool,
        json_mode: bool,
    ) CliContext {
        var renderer = md.StreamRenderer.init(gpa, is_tty and !json_mode);
        renderer.get_terminal_cols = stdoutCols;
        return .{
            .gpa = gpa,
            .io = io,
            .agent = agent,
            .hub = hub,
            .is_tty = is_tty,
            .approval_policy = approvals.ApprovalPolicy.init(gpa),
            .json_mode = json_mode,
            .renderer = renderer,
        };
    }

    pub fn deinit(self: *CliContext) void {
        if (self.git_branch) |branch| self.gpa.free(branch);
        if (self.prompt_text.len > 0) self.gpa.free(self.prompt_text);
        self.prompt_row_widths.deinit(self.gpa);
        if (self.approval_overlay) |frame| self.gpa.free(frame);
        self.working_draft.deinit(self.gpa);
        for (self.queued_input.items) |line| self.gpa.free(line);
        self.queued_input.deinit(self.gpa);
        for (self.pending_events.items) |ev| self.gpa.free(ev);
        self.pending_events.deinit(self.gpa);
        self.clearPendingImages();
        self.pending_images.deinit(self.gpa);
        for (self.owned_cfg_strings.items) |s| self.gpa.free(s);
        self.owned_cfg_strings.deinit(self.gpa);
        for (self.workspace_files.items) |f| self.gpa.free(f);
        self.workspace_files.deinit(self.gpa);
        for (self.skills.items) |*sk| sk.deinit(self.gpa);
        self.skills.deinit(self.gpa);
        self.approval_policy.deinit();
        self.renderer.deinit();
    }

    fn clearPendingImages(self: *CliContext) void {
        for (self.pending_images.items) |*img| img.deinit(self.gpa);
        self.pending_images.clearRetainingCapacity();
    }

    fn dupeCfg(self: *CliContext, s: []const u8) ![]const u8 {
        const d = try self.gpa.dupe(u8, s);
        errdefer self.gpa.free(d);
        try self.owned_cfg_strings.append(self.gpa, d);
        return d;
    }

    pub fn flushPendingEvents(self: *CliContext) void {
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
        if (self.pending_events.items.len == 0) return;
        for (self.pending_events.items) |line| {
            Io.File.stderr().writeStreamingAll(self.io, line) catch {};
            self.gpa.free(line);
        }
        self.pending_events.clearRetainingCapacity();
    }

    pub fn writeStdout(self: *CliContext, bytes: []const u8) void {
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
        const repaint = suspendWorkingComposerLocked(self);
        defer restoreWorkingComposerLocked(self, repaint);
        Io.File.stdout().writeStreamingAll(self.io, bytes) catch {};
    }

    pub fn writeStderr(self: *CliContext, bytes: []const u8) void {
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
        const repaint = suspendWorkingComposerLocked(self);
        defer restoreWorkingComposerLocked(self, repaint);
        Io.File.stderr().writeStreamingAll(self.io, bytes) catch {};
    }

    pub fn printStdout(self: *CliContext, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
        defer self.gpa.free(s);
        self.writeStdout(s);
    }

    pub fn printStderr(self: *CliContext, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
        defer self.gpa.free(s);
        self.writeStderr(s);
    }

    fn writeStdoutUnlocked(bytes: []const u8, io: Io) void {
        Io.File.stdout().writeStreamingAll(io, bytes) catch {};
    }

    fn flushMarkdownLocked(self: *CliContext) void {
        const cb = struct {
            fn w(p: ?*anyopaque, bytes: []const u8) void {
                const c: *CliContext = @ptrCast(@alignCast(p.?));
                writeStdoutUnlocked(bytes, c.io);
            }
        }.w;
        self.renderer.flush(self, cb);
    }
};

fn onTextDelta(ctx_ptr: ?*anyopaque, chunk: []const u8) void {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    if (cli.stream_json) {
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        jw.beginObject() catch return;
        jw.objectField("type") catch return;
        jw.write("delta") catch return;
        jw.objectField("text") catch return;
        jw.write(chunk) catch return;
        jw.endObject() catch return;
        aw.writer.writeByte('\n') catch return;
        cli.writeStdout(aw.written());
        return;
    }
    if (cli.json_mode or !cli.stream_to_stdout) return;

    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);

    const cb = struct {
        fn w(p: ?*anyopaque, bytes: []const u8) void {
            const c: *CliContext = @ptrCast(@alignCast(p.?));
            CliContext.writeStdoutUnlocked(bytes, c.io);
        }
    }.w;
    const repaint = std.mem.indexOfScalar(u8, chunk, '\n') != null and suspendWorkingComposerLocked(cli);
    defer restoreWorkingComposerLocked(cli, repaint);
    cli.renderer.feed(chunk, cli, cb);
}

fn onToolResult(
    ctx_ptr: ?*anyopaque,
    agent_name: []const u8,
    tool_name: []const u8,
    tool_args: []const u8,
    summary: []const u8,
    tool_output: []const u8,
    render_lines: []const []const u8,
    is_error: bool,
) void {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    if (cli.stream_json) {
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        jw.beginObject() catch return;
        jw.objectField("type") catch return;
        jw.write("tool") catch return;
        jw.objectField("agent") catch return;
        jw.write(agent_name) catch return;
        jw.objectField("tool") catch return;
        jw.write(tool_name) catch return;
        jw.objectField("summary") catch return;
        jw.write(summary) catch return;
        jw.objectField("is_error") catch return;
        jw.write(is_error) catch return;
        jw.endObject() catch return;
        aw.writer.writeByte('\n') catch return;
        cli.writeStdout(aw.written());
        return;
    }
    if (cli.json_mode) return;

    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    const approval = cli.tool_approval;
    cli.tool_approval = null;
    if (cli.is_tty and !is_error and approval == null and render_lines.len == 0 and
        (std.mem.eql(u8, summary, "read_messages (0 unread)") or std.mem.eql(u8, summary, "list_agents"))) return;

    const repaint = suspendWorkingComposerLocked(cli);
    defer restoreWorkingComposerLocked(cli, repaint);
    cli.flushMarkdownLocked();

    const cols = if (cli.is_tty) stdoutCols() else 100;
    const local = std.mem.eql(u8, agent_name, cli.agent.name);

    var aw: Io.Writer.Allocating = .init(cli.gpa);
    defer aw.deinit();
    writeToolCallBlock(
        cli.gpa,
        &aw.writer,
        cli.is_tty,
        cols,
        agent_name,
        local,
        tool_name,
        tool_args,
        summary,
        tool_output,
        render_lines,
        approval,
        is_error,
    ) catch return;

    Io.File.stderr().writeStreamingAll(cli.io, aw.written()) catch {};
}

const ToolDisplay = struct { verb: []const u8 = "", detail: []const u8 };

fn toolDisplay(summary: []const u8, is_error: bool) ToolDisplay {
    if (std.mem.startsWith(u8, summary, "bash `")) return .{ .verb = "Bash ", .detail = summary["bash ".len..] };
    if (std.mem.startsWith(u8, summary, "bash ")) return .{ .verb = "Bash ", .detail = summary["bash ".len..] };
    if (std.mem.startsWith(u8, summary, "read_file ")) return .{ .verb = "Read ", .detail = summary["read_file ".len..] };
    if (std.mem.startsWith(u8, summary, "edit_file ")) return .{ .verb = "Edit ", .detail = summary["edit_file ".len..] };
    if (std.mem.startsWith(u8, summary, "write_file ")) return .{ .verb = "Write ", .detail = summary["write_file ".len..] };
    if (std.mem.startsWith(u8, summary, "list_files ")) return .{ .verb = "List ", .detail = summary["list_files ".len..] };
    if (std.mem.startsWith(u8, summary, "grep ")) return .{ .verb = "Grep ", .detail = summary["grep ".len..] };
    if (is_error) return .{ .detail = summary };
    if (std.mem.startsWith(u8, summary, "spawn_agent ") and std.mem.endsWith(u8, summary, " (process started)")) {
        return .{ .verb = "Spawn ", .detail = summary["spawn_agent ".len .. summary.len - " (process started)".len] };
    }
    if (std.mem.startsWith(u8, summary, "restart_agent ") and std.mem.endsWith(u8, summary, " (task queued)")) {
        return .{ .verb = "Restart queued for ", .detail = summary["restart_agent ".len .. summary.len - " (task queued)".len] };
    }
    if (std.mem.startsWith(u8, summary, "send_message -> ")) return .{ .verb = "Sent to ", .detail = summary["send_message -> ".len..] };
    return .{ .detail = summary };
}

const ToolLineKind = enum {
    command,
    diff_add,
    diff_del,
    meta,
    err,
    normal,
};

const ToolContentLine = struct {
    kind: ToolLineKind,
    text: []u8,
};

fn deinitToolContentLines(gpa: std.mem.Allocator, list: *std.ArrayList(ToolContentLine)) void {
    for (list.items) |item| gpa.free(item.text);
    list.deinit(gpa);
}

fn appendToolLine(gpa: std.mem.Allocator, list: *std.ArrayList(ToolContentLine), kind: ToolLineKind, text: []const u8) !void {
    try list.append(gpa, .{
        .kind = kind,
        .text = try gpa.dupe(u8, text),
    });
}

fn appendPrefixedLines(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(ToolContentLine),
    text: []const u8,
    first_prefix: []const u8,
    cont_prefix: []const u8,
    kind: ToolLineKind,
    max_lines: usize,
    more_label: []const u8,
) !void {
    if (text.len == 0) return;
    var it = std.mem.splitScalar(u8, text, '\n');
    var total: usize = 0;
    var emitted: usize = 0;
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        // Skip a single trailing empty line after a final '\n'
        if (line.len == 0 and it.peek() == null) break;
        total += 1;
        if (emitted < max_lines) {
            const pref = if (emitted == 0) first_prefix else cont_prefix;
            const formatted = try std.fmt.allocPrint(gpa, "{s}{s}", .{ pref, line });
            errdefer gpa.free(formatted);
            try list.append(gpa, .{ .kind = kind, .text = formatted });
            emitted += 1;
        }
    }
    if (total > emitted) {
        const more = try std.fmt.allocPrint(gpa, "… (+{d} more {s})", .{ total - emitted, more_label });
        errdefer gpa.free(more);
        try list.append(gpa, .{ .kind = .meta, .text = more });
    }
}

fn jsonStringField(val: std.json.Value, key: []const u8) ?[]const u8 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn buildToolContentLines(
    gpa: std.mem.Allocator,
    tool_name: []const u8,
    tool_args: []const u8,
    tool_output: []const u8,
    is_error: bool,
) !std.ArrayList(ToolContentLine) {
    var lines: std.ArrayList(ToolContentLine) = .empty;
    errdefer deinitToolContentLines(gpa, &lines);

    var parsed_opt: ?std.json.Parsed(std.json.Value) = if (tool_args.len > 0)
        std.json.parseFromSlice(std.json.Value, gpa, tool_args, .{}) catch null
    else
        null;
    defer if (parsed_opt) |*p| p.deinit();

    if (std.mem.eql(u8, tool_name, "bash")) {
        if (parsed_opt) |p| {
            if (jsonStringField(p.value, "command")) |cmd| {
                try appendPrefixedLines(gpa, &lines, cmd, "$ ", "  ", .command, 4, "command lines");
            }
        }
        var it = std.mem.splitScalar(u8, tool_output, '\n');
        var in_stderr = false;
        var emitted: usize = 0;
        var extra: usize = 0;
        const max_out: usize = 8;
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (std.mem.startsWith(u8, line, "[exit ") and std.mem.endsWith(u8, line, "]") and it.peek() == null) break;
            if (std.mem.eql(u8, line, "[stderr]")) {
                in_stderr = true;
                continue;
            }
            if (line.len == 0 and it.peek() == null) break;
            if (emitted < max_out) {
                const kind: ToolLineKind = if (in_stderr or is_error) .err else .normal;
                try appendToolLine(gpa, &lines, kind, line);
                emitted += 1;
            } else {
                extra += 1;
            }
        }
        if (extra > 0) {
            const more = try std.fmt.allocPrint(gpa, "… (+{d} more lines · Ctrl+O)", .{extra});
            errdefer gpa.free(more);
            try lines.append(gpa, .{ .kind = .meta, .text = more });
        }
        return lines;
    }

    if (std.mem.eql(u8, tool_name, "edit_file")) {
        if (is_error) {
            try appendPrefixedLines(gpa, &lines, tool_output, "", "", .err, 6, "lines");
            return lines;
        }
        if (parsed_opt) |p| {
            if (jsonStringField(p.value, "old_string")) |old_s| {
                try appendPrefixedLines(gpa, &lines, old_s, "- ", "- ", .diff_del, 6, "removed lines");
            }
            if (jsonStringField(p.value, "new_string")) |new_s| {
                try appendPrefixedLines(gpa, &lines, new_s, "+ ", "+ ", .diff_add, 6, "added lines");
            }
        }
        return lines;
    }

    if (std.mem.eql(u8, tool_name, "write_file")) {
        if (is_error) {
            try appendPrefixedLines(gpa, &lines, tool_output, "", "", .err, 6, "lines");
            return lines;
        }
        if (parsed_opt) |p| {
            if (jsonStringField(p.value, "content")) |content| {
                try appendPrefixedLines(gpa, &lines, content, "+ ", "+ ", .diff_add, 8, "lines");
            }
        }
        return lines;
    }

    if (std.mem.eql(u8, tool_name, "read_file")) {
        if (is_error) {
            try appendPrefixedLines(gpa, &lines, tool_output, "", "", .err, 6, "lines");
            return lines;
        }
        try appendPrefixedLines(gpa, &lines, tool_output, "", "", .normal, 6, "lines · Ctrl+O");
        return lines;
    }

    if (std.mem.eql(u8, tool_name, "grep")) {
        const kind: ToolLineKind = if (is_error) .err else .normal;
        try appendPrefixedLines(gpa, &lines, tool_output, "", "", kind, 8, "matches · Ctrl+O");
        return lines;
    }

    if (std.mem.eql(u8, tool_name, "list_files")) {
        const kind: ToolLineKind = if (is_error) .err else .normal;
        try appendPrefixedLines(gpa, &lines, tool_output, "", "", kind, 8, "files · Ctrl+O");
        return lines;
    }

    if (std.mem.eql(u8, tool_name, "send_message")) {
        if (parsed_opt) |p| {
            if (jsonStringField(p.value, "message")) |msg| {
                try appendPrefixedLines(gpa, &lines, msg, "", "", .normal, 4, "lines");
            }
        }
        if (is_error) try appendPrefixedLines(gpa, &lines, tool_output, "", "", .err, 4, "lines");
        return lines;
    }

    if (std.mem.eql(u8, tool_name, "spawn_agent") or std.mem.eql(u8, tool_name, "restart_agent")) {
        if (parsed_opt) |p| {
            if (jsonStringField(p.value, "task")) |task| {
                try appendPrefixedLines(gpa, &lines, task, "task: ", "      ", .normal, 4, "lines");
            }
        }
        if (is_error) try appendPrefixedLines(gpa, &lines, tool_output, "", "", .err, 4, "lines");
        return lines;
    }

    // Generic MCP / plugin / custom tool: show concise key-value args + output preview
    if (parsed_opt) |p| {
        if (p.value == .object) {
            var it = p.value.object.iterator();
            var arg_n: usize = 0;
            while (it.next()) |entry| {
                if (arg_n >= 4) break;
                const val_str: []u8 = switch (entry.value_ptr.*) {
                    .string => |s| blk: {
                        const nl = std.mem.indexOfScalar(u8, s, '\n') orelse s.len;
                        const single = s[0..nl];
                        const clipped = truncateUtf8Safe(single, 80);
                        break :blk try std.fmt.allocPrint(gpa, "{s}: {s}{s}", .{
                            entry.key_ptr.*,
                            clipped,
                            if (clipped.len < s.len) "…" else "",
                        });
                    },
                    .integer => |n| try std.fmt.allocPrint(gpa, "{s}: {d}", .{ entry.key_ptr.*, n }),
                    .bool => |b| try std.fmt.allocPrint(gpa, "{s}: {s}", .{ entry.key_ptr.*, if (b) "true" else "false" }),
                    else => continue,
                };
                errdefer gpa.free(val_str);
                try lines.append(gpa, .{ .kind = .command, .text = val_str });
                arg_n += 1;
            }
        }
    }
    if (tool_output.len > 0) {
        const kind: ToolLineKind = if (is_error) .err else .normal;
        try appendPrefixedLines(gpa, &lines, tool_output, "", "", kind, 6, "lines · Ctrl+O");
    }
    return lines;
}

fn sanitizeTerminalText(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b == 0x1b) {
            // Strip ANSI CSI / OSC / single-char escape sequences from untrusted tool output
            i += 1;
            if (i < raw.len and raw[i] == '[') {
                i += 1;
                while (i < raw.len and !(raw[i] >= 0x40 and raw[i] <= 0x7e)) : (i += 1) {}
                if (i < raw.len) i += 1;
            } else if (i < raw.len and raw[i] == ']') {
                i += 1;
                while (i < raw.len) : (i += 1) {
                    if (raw[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
            } else if (i < raw.len and raw[i] >= 0x20 and raw[i] <= 0x2f) {
                // Intermediate bytes (e.g. ESC ( B from `tput sgr0`) followed by final byte
                while (i < raw.len and raw[i] >= 0x20 and raw[i] <= 0x2f) : (i += 1) {}
                if (i < raw.len) i += 1;
            } else if (i < raw.len) {
                i += 1;
            }
            continue;
        }
        if (b == '\t') {
            try out.appendSlice(gpa, "  ");
            i += 1;
            continue;
        }
        if (b < 0x20 or b == 0x7f) {
            i += 1;
            continue;
        }
        // Strip UTF-8 C1 control characters (U+0080..U+009F = 0xC2 0x80..0x9F)
        if (b == 0xc2 and i + 1 < raw.len and raw[i + 1] >= 0x80 and raw[i + 1] <= 0x9f) {
            i += 2;
            continue;
        }
        try out.append(gpa, b);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

fn writeToolSummary(gpa: std.mem.Allocator, w: *Io.Writer, header: []const u8, detail: []const u8, cols: usize, gutter: []const u8) !void {
    const header_cols = md.displayWidth(header);
    const gutter_cols = md.displayWidth(gutter);
    const compact = cols -| header_cols < 12;
    const indent = if (compact) @max(gutter_cols, @min(4, cols -| 2)) else header_cols;
    const padding = indent -| gutter_cols;
    const continuation = try gpa.alloc(u8, gutter.len + padding + md.FG_SECONDARY.len);
    defer gpa.free(continuation);
    @memcpy(continuation[0..gutter.len], gutter);
    @memset(continuation[gutter.len..][0..padding], ' ');
    @memcpy(continuation[gutter.len + padding ..], md.FG_SECONDARY);

    const first = if (compact) continuation else try std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ header, md.RESET, md.FG_SECONDARY });
    defer if (!compact) gpa.free(first);
    if (compact) try md.writeWrappedLine(gpa, w, header, cols, 0, "", "");

    var lines = std.mem.splitScalar(u8, detail, '\n');
    var prefix: []const u8 = first;
    while (lines.next()) |line| {
        const safe = try sanitizeTerminalText(gpa, line);
        defer gpa.free(safe);
        try md.writeWrappedLine(gpa, w, safe, cols -| indent, 0, prefix, continuation);
        prefix = continuation;
    }
}

fn writeToolCallBlock(
    gpa: std.mem.Allocator,
    w: *Io.Writer,
    is_tty: bool,
    cols: usize,
    agent_name: []const u8,
    local: bool,
    tool_name: []const u8,
    tool_args: []const u8,
    summary: []const u8,
    tool_output: []const u8,
    render_lines: []const []const u8,
    approval: ?bool,
    is_error: bool,
) !void {
    const dot_color = if (is_error) md.FG_RED else if (approval != null) md.FG_GREEN else md.FG_LINK;
    const dot = if (is_error) "✗" else if (approval != null) "✓" else "●";
    const approval_label = if (approval) |allowed| (if (allowed) "Approved · " else "Denied · ") else "";
    const display = if (approval == false) ToolDisplay{ .detail = tool_name } else toolDisplay(summary, is_error);

    if (is_tty) {
        const header = try std.fmt.allocPrint(
            gpa,
            "  {s}{s}{s} {s}{s}{s}{s}{s}{s}{s}{s}",
            .{
                dot_color,
                dot,
                md.RESET,
                md.agentColor(agent_name),
                if (local) "" else agent_name,
                md.RESET,
                if (local) "" else " · ",
                md.FG_DIM,
                approval_label,
                md.BOLD ++ md.FG_HEADING,
                display.verb,
            },
        );
        defer gpa.free(header);
        try writeToolSummary(gpa, w, header, display.detail, cols, "");
    } else {
        try w.print("  {s} [{s}] {s}\n", .{ dot, agent_name, summary });
    }

    const content_w = if (cols > 8) cols - 8 else 16;

    // Tier-2 custom tool rendering lines supplied by plugin
    if (render_lines.len > 0) {
        for (render_lines) |rl| {
            if (is_tty) {
                const gutter = "    " ++ md.FG_DIM ++ "│" ++ md.RESET ++ " ";
                var lines = std.mem.splitScalar(u8, rl, '\n');
                while (lines.next()) |line| try md.writeWrappedLine(gpa, w, line, cols -| 6, 0, gutter, gutter);
            } else {
                try w.print("    | {s}\n", .{rl});
            }
        }
        return;
    }

    if (approval == false) return;

    var content = try buildToolContentLines(gpa, tool_name, tool_args, tool_output, is_error);
    defer deinitToolContentLines(gpa, &content);

    const max_visual_rows: usize = 16;
    const max_wrap_per_line: usize = 3;
    var has_diff_add = false;
    for (content.items) |cl| {
        if (cl.kind == .diff_add) {
            has_diff_add = true;
            break;
        }
    }
    const max_del_rows: usize = if (has_diff_add) max_visual_rows / 2 else max_visual_rows;
    var del_rows: usize = 0;
    var del_truncated = false;
    var visual_rows: usize = 0;
    var truncated_preview = false;

    for (content.items) |cl| {
        if (cl.kind == .diff_del and del_rows >= max_del_rows) {
            if (!del_truncated and visual_rows < max_visual_rows) {
                if (is_tty) {
                    try w.print("    {s}│{s} {s}… (more removed lines){s}\n", .{ md.FG_DIM, md.RESET, md.FG_DIM, md.RESET });
                } else {
                    try w.print("    | … (more removed lines)\n", .{});
                }
                visual_rows += 1;
                del_truncated = true;
            }
            continue;
        }
        if (visual_rows >= max_visual_rows) {
            truncated_preview = true;
            break;
        }
        const line_color = switch (cl.kind) {
            .command => md.FG_CODE,
            .diff_add => md.FG_GREEN,
            .diff_del => md.FG_RED,
            .meta => md.FG_DIM,
            .err => md.FG_RED,
            .normal => md.FG_SECONDARY,
        };
        const safe_text = try sanitizeTerminalText(gpa, cl.text);
        defer gpa.free(safe_text);
        var wrapped = try wrapTextUtf8(gpa, safe_text, content_w);
        defer wrapped.deinit(gpa);
        const rem_rows = if (cl.kind == .diff_del)
            @min(max_visual_rows - visual_rows, max_del_rows - del_rows)
        else
            max_visual_rows - visual_rows;
        const allowed = @min(wrapped.items.len, @min(max_wrap_per_line, rem_rows));
        const clipped_line = wrapped.items.len > allowed;
        for (wrapped.items[0..allowed], 0..) |wl, wi| {
            const ell = if (clipped_line and wi + 1 == allowed) "…" else "";
            if (is_tty) {
                try w.print("    {s}│{s} {s}{s}{s}{s}\n", .{ md.FG_DIM, md.RESET, line_color, wl, ell, md.RESET });
            } else {
                try w.print("    | {s}{s}\n", .{ wl, ell });
            }
            visual_rows += 1;
            if (cl.kind == .diff_del) del_rows += 1;
        }
        if (clipped_line and cl.kind != .diff_del and visual_rows >= max_visual_rows) {
            truncated_preview = true;
            break;
        }
    }
    if (truncated_preview) {
        if (is_tty) {
            try w.print("    {s}│{s} {s}… (preview truncated){s}\n", .{ md.FG_DIM, md.RESET, md.FG_DIM, md.RESET });
        } else {
            try w.print("    | … (preview truncated)\n", .{});
        }
    }
}

test "terminal tool summary aligns explicit newlines and automatic wraps" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const width = 42;
    try writeToolCallBlock(gpa, &out.writer, true, width, "main", true, "bash", "{}", "bash `python3 - <<'PY'\nimport os, pexpect, re, tempfile` (exit 0)", "", &.{}, true, false);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    const header = try sanitizeTerminalText(gpa, lines.next().?);
    defer gpa.free(header);
    try std.testing.expectEqualStrings("  ✓ Approved · Bash `python3 - <<'PY'", header);
    const detail_col = md.displayWidth("  ✓ Approved · Bash ");
    var count: usize = 0;
    while (lines.next()) |row| {
        if (row.len == 0) break;
        const plain = try sanitizeTerminalText(gpa, row);
        defer gpa.free(plain);
        const text = std.mem.trimStart(u8, plain, " ");
        try std.testing.expectEqual(detail_col, plain.len - text.len);
        try std.testing.expect(md.displayWidth(row) <= width);
        if (count == 0) try std.testing.expect(std.mem.startsWith(u8, text, "import os,"));
        count += 1;
    }
    try std.testing.expect(count >= 2);
}

fn showRoomMessage(viewer: []const u8, sender: []const u8, target: []const u8) bool {
    return std.mem.eql(u8, viewer, "main") or
        std.mem.eql(u8, target, "*") or
        std.mem.eql(u8, viewer, sender) or
        std.mem.eql(u8, viewer, target);
}

test "main sees the room while peers see their own messages and broadcasts" {
    try std.testing.expect(showRoomMessage("main", "worker", "reviewer"));
    try std.testing.expect(showRoomMessage("worker", "worker", "reviewer"));
    try std.testing.expect(showRoomMessage("reviewer", "worker", "reviewer"));
    try std.testing.expect(showRoomMessage("worker", "reviewer", "*"));
    try std.testing.expect(!showRoomMessage("worker", "main", "reviewer"));
    try std.testing.expect(!showRoomMessage("worker", "you", "main"));
}

fn onBusEvent(ctx_ptr: ?*anyopaque, ev: hub_mod.BusEvent) void {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    if (cli.json_mode) return;

    const a_color = md.agentColor(ev.agent);
    const t_color = if (std.mem.eql(u8, ev.target, "*")) md.FG_WARN else md.agentColor(ev.target);

    var line_opt: ?[]u8 = null;
    defer if (line_opt) |l| cli.gpa.free(l);

    if (std.mem.eql(u8, ev.kind, "spawn")) {
        if (std.mem.eql(u8, ev.agent, cli.agent.name)) return;
        line_opt = if (cli.is_tty)
            std.fmt.allocPrint(
                cli.gpa,
                "  {s}◇{s} {s}@{s}{s} {s}{s}{s}\n",
                .{ md.FG_ACCENT, md.RESET, a_color, ev.agent, md.RESET, md.FG_DIM, ev.text, md.RESET },
            ) catch return
        else
            std.fmt.allocPrint(cli.gpa, "  [peer] {s} {s}\n", .{ ev.agent, ev.text }) catch return;
    } else if (std.mem.eql(u8, ev.kind, "msg")) {
        if (!showRoomMessage(cli.agent.name, ev.agent, ev.target)) return;
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(cli.gpa);
        for (ev.text) |c| {
            if (clean.items.len >= 220) break;
            if (c == '\r') continue;
            if (c == '\n') {
                clean.appendSlice(cli.gpa, "\n  ") catch break;
            } else {
                clean.append(cli.gpa, c) catch break;
            }
        }
        const ellipsis = if (ev.text.len > 220) "…" else "";

        line_opt = if (cli.is_tty)
            std.fmt.allocPrint(
                cli.gpa,
                "\n  {s}{s}@{s}{s} {s}→{s} {s}@{s}{s}\n  {s}{s}{s}{s}\n\n",
                .{ md.BOLD, a_color, ev.agent, md.RESET, md.FG_DIM, md.RESET, t_color, ev.target, md.RESET, md.FG_TEXT, clean.items, ellipsis, md.RESET },
            ) catch return
        else
            std.fmt.allocPrint(cli.gpa, "  [room] @{s} -> @{s}: {s}{s}\n", .{ ev.agent, ev.target, clean.items, ellipsis }) catch return;
    } else if (std.mem.eql(u8, ev.kind, "tool") and !cli.is_tty and !std.mem.eql(u8, ev.agent, cli.agent.name)) {
        // In non-TTY/ask mode keep compact remote tool trace; in interactive TTY panes tool work stays private per pane (Ctrl+O shows all)
        const dot = if (ev.is_error) "✗" else "●";
        line_opt = std.fmt.allocPrint(cli.gpa, "  {s} [{s}] {s}\n", .{ dot, ev.agent, ev.text }) catch return;
    }

    const line = line_opt orelse return;

    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);

    if (cli.approval_overlay) |frame| {
        CliContext.writeStdoutUnlocked(sync_update_begin, cli.io);
        defer CliContext.writeStdoutUnlocked(sync_update_end, cli.io);
        CliContext.writeStdoutUnlocked(approval_erase, cli.io);
        Io.File.stderr().writeStreamingAll(cli.io, line) catch {};
        CliContext.writeStdoutUnlocked(frame, cli.io);
        drawComposerBelowModalLocked(cli, cli.approval_frame_rows);
        return;
    }

    if (cli.picker_active or (cli.turn_active and (!cli.working_input or cli.approval_active.load(.acquire)))) {
        // Do not overwrite a modal or interrupt a non-interactive turn.
        if (cli.gpa.dupe(u8, line)) |dup| {
            cli.pending_events.append(cli.gpa, dup) catch cli.gpa.free(dup);
        } else |_| {}
        return;
    }

    if (!cli.turn_active) cli.flushMarkdownLocked();
    if (cli.prompt_active) {
        CliContext.writeStdoutUnlocked(sync_update_begin, cli.io);
        defer CliContext.writeStdoutUnlocked(sync_update_end, cli.io);
        clearInlinePromptLocked(cli);
        Io.File.stderr().writeStreamingAll(cli.io, line) catch {};
        renderInlinePromptLocked(cli, cli.prompt_text, cli.prompt_cursor);
    } else {
        Io.File.stderr().writeStreamingAll(cli.io, line) catch {};
    }
}

pub fn runAsk(cli: *CliContext, prompt: []const u8) !void {
    const start_traces = cli.hub.traces.items.len;
    try cli.hub.startEventWatcher(cli, onBusEvent);
    defer cli.hub.stopEventWatcher();
    cli.renderer.reset();

    const reply = cli.agent.runTurn(prompt, .{
        .ctx = cli,
        .on_text_delta = onTextDelta,
        .on_tool_result = onToolResult,
    }) catch |err| {
        if (cli.agent.last_error) |detail| {
            cli.printStderr("error: {s}: {s}\n", .{ @errorName(err), detail });
        }
        return err;
    };
    defer cli.gpa.free(reply);

    cli.out_mutex.lockUncancelable(cli.io);
    cli.flushMarkdownLocked();
    cli.out_mutex.unlock(cli.io);

    cli.hub.shutdownChildren();
    // Join after the final scan so no watcher can append traces while we serialize them.
    cli.hub.stopEventWatcher();

    if (cli.stream_json) {
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("done");
        try jw.objectField("response");
        try jw.write(reply);
        try jw.objectField("provider");
        try jw.write(cli.agent.provider_config.preset.asString());
        try jw.objectField("model");
        try jw.write(cli.agent.provider_config.model);
        if (cli.agent.session_id) |sid| {
            try jw.objectField("session_id");
            try jw.write(sid);
        }
        try jw.objectField("usage");
        try jw.beginObject();
        try jw.objectField("prompt_tokens");
        try jw.write(cli.agent.usage.prompt_tokens);
        try jw.objectField("completion_tokens");
        try jw.write(cli.agent.usage.completion_tokens);
        try jw.objectField("total_tokens");
        try jw.write(cli.agent.usage.total_tokens);
        try jw.endObject();
        try jw.endObject();
        try aw.writer.writeByte('\n');
        cli.writeStdout(aw.written());
    } else if (cli.json_mode) {
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("response");
        try jw.write(reply);
        try jw.objectField("provider");
        try jw.write(cli.agent.provider_config.preset.asString());
        try jw.objectField("model");
        try jw.write(cli.agent.provider_config.model);
        if (cli.agent.session_id) |sid| {
            try jw.objectField("session_id");
            try jw.write(sid);
        }
        try jw.objectField("usage");
        try jw.beginObject();
        try jw.objectField("prompt_tokens");
        try jw.write(cli.agent.usage.prompt_tokens);
        try jw.objectField("completion_tokens");
        try jw.write(cli.agent.usage.completion_tokens);
        try jw.objectField("total_tokens");
        try jw.write(cli.agent.usage.total_tokens);
        try jw.endObject();
        try jw.objectField("tool_calls");
        try jw.beginArray();
        for (cli.hub.traces.items[start_traces..]) |t| {
            try jw.beginObject();
            try jw.objectField("agent");
            try jw.write(t.agent_name);
            try jw.objectField("tool");
            try jw.write(t.name);
            try jw.objectField("summary");
            try jw.write(t.summary);
            try jw.objectField("is_error");
            try jw.write(t.is_error);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        try aw.writer.writeByte('\n');
        cli.writeStdout(aw.written());
    } else if (cli.renderer.has_output and !cli.is_tty) {
        cli.writeStdout("\n");
    } else if (!cli.renderer.has_output and reply.len > 0) {
        cli.printStdout("{s}\n", .{reply});
    }
}

fn refreshCliSkills(cli: *CliContext, home_dir: ?[]const u8) void {
    var next = config.discoverSkills(cli.gpa, cli.io, home_dir) catch return;
    cli.hub.plugin_mgr.appendEnabledSkills(&next) catch {};
    for (cli.skills.items) |*sk| sk.deinit(cli.gpa);
    cli.skills.deinit(cli.gpa);
    cli.skills = next;

    // Keep the agent's system prompt skill index & `--skill` bodies in sync
    if (cli.agent.messages.items.len > 0 and cli.agent.messages.items[0].role == .system) {
        const cur = cli.agent.messages.items[0].content orelse "";
        const base = cli.base_system_prompt orelse blk: {
            const marker = "\n\n# Available Agent Skills\n";
            break :blk if (std.mem.lastIndexOf(u8, cur, marker)) |idx| cur[0..idx] else cur;
        };
        const new_skills_prompt = config.buildSkillsSystemPrompt(cli.gpa, cli.skills.items, cli.requested_skills) catch null;
        defer if (new_skills_prompt) |sp| cli.gpa.free(sp);

        const updated = if (new_skills_prompt) |sp|
            std.fmt.allocPrint(cli.gpa, "{s}\n\n{s}", .{ base, sp }) catch return
        else
            cli.gpa.dupe(u8, base) catch return;

        if (cli.agent.messages.items[0].content) |old| cli.gpa.free(old);
        cli.agent.messages.items[0].content = updated;
    }
}

pub fn runInteractive(cli: *CliContext, initial_prompt: ?[]const u8) !void {
    if (cli.is_tty and !cli.json_mode) {
        cli.hub.plugin_mgr.ui_host.setBackend(.{
            .ctx = cli,
            .has_ui = true,
            .confirm_fn = uiConfirmTty,
            .select_fn = uiSelectTty,
            .input_fn = uiInputTty,
            .notify_fn = uiNotify,
            .custom_fn = uiCustomCardTty,
        });
    } else if (!cli.json_mode) {
        cli.hub.plugin_mgr.ui_host.setBackend(.{
            .ctx = cli,
            .has_ui = false,
            .notify_fn = uiNotify,
        });
    }
    defer cli.hub.plugin_mgr.ui_host.setBackend(.{});

    if (cli.is_tty) {
        try cli.hub.hook_reg.addNative(.{
            .event = .pre_tool,
            .source = "approvals",
            .ctx = cli,
            .callback = onPreToolApprovalHook,
        });
    }

    // Scan workspace files for `@` autocomplete and skills for `$` autocomplete
    if (config.scanWorkspaceFiles(cli.gpa, cli.io, 500)) |files| {
        cli.workspace_files = files;
    } else |_| {}
    const home_dir = if (cli.env) |e| e.get("HOME") else null;
    refreshCliSkills(cli, home_dir);

    try cli.hub.startEventWatcher(cli, onBusEvent);
    defer {
        cli.hub.stopEventWatcher();
        cli.hub.shutdownChildren();
    }

    // Minimal fx.sh-style full-width header directly in native scrollback
    if (cli.is_tty) {
        printHeader(cli);
    }

    if (initial_prompt) |p| {
        if (cli.is_tty) refreshGitBranch(cli);
        cli.hub.setPeerStatus(cli.agent.name, cli.agent.provider_config.model, .running);
        try executeInteractiveTurn(cli, p);
    }

    var history: std.ArrayList([]u8) = .empty;
    defer {
        for (history.items) |h| cli.gpa.free(h);
        history.deinit(cli.gpa);
    }

    while (true) {
        if (cli.is_tty) refreshGitBranch(cli);
        if (cli.is_sibling_pane and cli.peer_completed) {
            cli.hub.markPeerReadyToRestart(cli.agent.name, cli.agent.provider_config.model);
        } else {
            cli.hub.setPeerStatus(cli.agent.name, cli.agent.provider_config.model, .idle);
        }

        const input_action: InputAction = if (popQueuedFront(cli)) |line| queued: {
            clearInlinePromptAndPrintSubmitted(cli, line);
            break :queued .{ .line = line };
        } else if (cli.is_tty)
            try readInlineInputTty(cli, history.items)
        else
            try readLineNonTty(cli.gpa, cli.io);

        switch (input_action) {
            .eof => break,
            .toggle_detail => {
                printRecentDetails(cli, 5);
                continue;
            },
            .peer_messages => {
                var incoming = try cli.hub.readMessages(cli.agent.name, 0);
                defer {
                    for (incoming.items) |*m| m.deinit(cli.gpa);
                    incoming.deinit(cli.gpa);
                }
                if (incoming.items.len == 0) continue;

                var aw: Io.Writer.Allocating = .init(cli.gpa);
                defer aw.deinit();
                try aw.writer.writeAll("New messages from sibling peers:\n");
                for (incoming.items) |m| {
                    try aw.writer.print("From {s}: {s}\n", .{ m.from, m.body });
                }
                try aw.writer.writeAll("\nRespond using `send_message` if a reply is needed.");

                cli.hub.setPeerStatus(cli.agent.name, cli.agent.provider_config.model, .running);
                try executeInteractiveTurn(cli, aw.written());
                continue;
            },
            .line => |raw| {
                defer cli.gpa.free(raw);
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                const has_images = cli.pending_images.items.len > 0;
                if (trimmed.len == 0 and !has_images) continue;

                const effective_prompt = if (trimmed.len > 0) trimmed else "Describe or analyze the attached image(s).";
                if (trimmed.len > 0) {
                    try history.append(cli.gpa, try cli.gpa.dupe(u8, trimmed));
                }

                if (trimmed.len > 0 and trimmed[0] == '/') {
                    cli.clearPendingImages();
                    const keep_going = try handleSlashCommand(cli, trimmed);
                    if (!keep_going) break;
                    continue;
                }

                // Hybrid @mention routing: `@peer msg` or `@all msg` routes directly over the bus
                if (trimmed.len > 1 and trimmed[0] == '@') {
                    const sp = std.mem.indexOfScalar(u8, trimmed, ' ');
                    const mention = if (sp) |idx| trimmed[1..idx] else trimmed[1..];
                    const body = if (sp) |idx| std.mem.trim(u8, trimmed[idx + 1 ..], " \t") else "";
                    if (body.len > 0) {
                        if (std.mem.eql(u8, mention, "all")) {
                            _ = cli.hub.sendMessage("you", "*", body) catch 0;
                            cli.hub.setPeerStatus(cli.agent.name, cli.agent.provider_config.model, .running);
                            try executeInteractiveTurn(cli, body);
                            continue;
                        }
                        if (!std.mem.eql(u8, mention, cli.agent.name)) {
                            const delivered = cli.hub.sendMessage("you", mention, body) catch 0;
                            if (delivered > 0) {
                                cli.clearPendingImages();
                                cli.printStdout("  {s}→ routed to @{s}{s}\n\n", .{ md.FG_DIM, mention, md.RESET });
                                continue;
                            }
                        } else {
                            cli.hub.appendRoomMessage("you", cli.agent.name, body);
                            cli.hub.setPeerStatus(cli.agent.name, cli.agent.provider_config.model, .running);
                            try executeInteractiveTurn(cli, body);
                            continue;
                        }
                    }
                }

                cli.hub.appendRoomMessage("you", cli.agent.name, effective_prompt);
                cli.hub.setPeerStatus(cli.agent.name, cli.agent.provider_config.model, .running);
                try executeInteractiveTurn(cli, effective_prompt);
            },
        }
    }
}

fn executeInteractiveTurn(cli: *CliContext, prompt: []const u8) !void {
    return executeInteractiveTurnOpts(cli, prompt, true);
}

fn executeInteractiveTurnOpts(cli: *CliContext, prompt: []const u8, expand_mentions: bool) !void {
    cli.peer_completed = false;
    cli.renderer.reset();

    if (cli.is_tty) {
        const a_col = md.agentColor(cli.agent.name);
        cli.printStdout("  {s}{s}@{s}{s}\n", .{ md.BOLD, a_col, cli.agent.name, md.RESET });
    }

    var turn_images = cli.pending_images;
    cli.pending_images = .empty;
    defer {
        for (turn_images.items) |*img| img.deinit(cli.gpa);
        turn_images.deinit(cli.gpa);
    }

    const expanded = if (expand_mentions)
        try expandFilesAndSkills(cli, prompt)
    else
        try cli.gpa.dupe(u8, prompt);
    defer cli.gpa.free(expanded);

    cli.cancel_flag.store(false, .release);
    cli.out_mutex.lockUncancelable(cli.io);
    cli.turn_active = true;
    cli.working_started_ns = Io.Clock.awake.now(cli.io).nanoseconds;
    cli.cancelling_started_ns = null;
    cli.working_total_tokens = cli.agent.usage.total_tokens;
    cli.tool_approval = null;
    cli.out_mutex.unlock(cli.io);

    const outcome = running: {
        var watcher_stop = std.atomic.Value(bool).init(false);
        const watcher = if (cli.is_tty and !cli.json_mode)
            std.Thread.spawn(.{}, watchWorkingInput, .{ cli, &watcher_stop }) catch null
        else
            null;
        defer {
            watcher_stop.store(true, .release);
            if (watcher) |t| t.join();
        }
        break :running cli.agent.runTurnWithImages(expanded, turn_images.items, .{
            .ctx = cli,
            .on_text_delta = onTextDelta,
            .on_tool_result = onToolResult,
            .cancel_flag = &cli.cancel_flag,
        });
    };
    const reply = outcome catch |err| {
        cli.out_mutex.lockUncancelable(cli.io);
        cli.flushMarkdownLocked();
        cli.turn_active = false;
        cli.out_mutex.unlock(cli.io);
        cli.flushPendingEvents();
        if (err == error.TurnCancelled) {
            cli.printStderr("\n  {s}✗ cancelled{s}\n\n", .{ md.FG_DIM, md.RESET });
        } else {
            cli.printStderr("\n  {s}✗ error: {s}{s}\n", .{ md.FG_RED, @errorName(err), md.RESET });
            if (cli.agent.last_error) |detail| {
                const clean = sanitizeTerminalText(cli.gpa, detail) catch null;
                defer if (clean) |c| cli.gpa.free(c);
                const text = clean orelse detail;
                cli.printStderr("  {s}│{s} {s}{s}{s}\n", .{ md.FG_RED, md.RESET, md.FG_DIM, text, md.RESET });
            }
            cli.writeStderr("\n");
        }
        return;
    };
    defer cli.gpa.free(reply);
    cli.peer_completed = true;

    cli.out_mutex.lockUncancelable(cli.io);
    cli.flushMarkdownLocked();
    cli.turn_active = false;
    cli.out_mutex.unlock(cli.io);

    if (reply.len > 0) cli.hub.appendRoomMessage(cli.agent.name, "you", reply);

    cli.writeStdout("\n");
    cli.hub.pollEvents();
    cli.flushPendingEvents();
}

fn startNewSession(cli: *CliContext) !void {
    if (!cli.hub.owns_bus) return error.SharedBus;

    const sid = try session.generateSessionId(cli.gpa, cli.io);
    defer cli.gpa.free(sid);
    const dir = try session.sessionDirPath(cli.gpa, sid);
    defer cli.gpa.free(dir);
    try Io.Dir.cwd().createDir(cli.io, dir, .default_dir);
    errdefer Io.Dir.cwd().deleteTree(cli.io, dir) catch {};

    var saved: std.ArrayList(types.Message) = .empty;
    try switchSession(cli, sid, &saved, false);
}

fn resumeSession(cli: *CliContext, sid: []const u8) !void {
    if (!cli.hub.owns_bus) return error.SharedBus;

    var saved = try session.loadSession(cli.gpa, cli.io, sid, cli.agent.name);
    defer {
        for (saved.items) |*msg| msg.deinit(cli.gpa);
        saved.deinit(cli.gpa);
    }
    try switchSession(cli, sid, &saved, true);
}

fn switchSession(cli: *CliContext, sid: []const u8, saved: *std.ArrayList(types.Message), resuming: bool) !void {
    const hub = cli.hub;
    const agent = cli.agent;
    const owned_sid = try cli.gpa.dupe(u8, sid);
    errdefer cli.gpa.free(owned_sid);
    // Reserve before switching so restoring history cannot fail mid-transition.
    try agent.messages.ensureTotalCapacity(cli.gpa, 1 + saved.items.len);

    const bus = try session.sessionBusDirPath(cli.gpa, sid);
    defer cli.gpa.free(bus);
    var provider = agent.provider_config;
    provider.session_id = owned_sid;
    var next = try hub_mod.AgentHub.init(cli.gpa, cli.io, bus, hub.self_exe, provider, hub.hook_reg, hub.mcp_mgr, hub.plugin_mgr);
    // A failed switch must not signal shutdown on the target bus.
    next.owns_bus = false;
    errdefer next.deinit();
    try next.setSession(sid, null);
    next.provider_config.session_id = next.session_id;
    if (hub.cwd.len > 0) try next.setCwd(hub.cwd);
    next.spawn_mode = hub.spawn_mode;
    next.environ = hub.environ;
    next.cli_key = hub.cli_key;
    next.max_peers = hub.max_peers;
    const was_shutdown = resuming and next.isShutdownSignaled();
    if (resuming) {
        var peers = try next.listPeers();
        defer {
            for (peers.items) |*peer| peer.deinit(cli.gpa);
            peers.deinit(cli.gpa);
        }
        for (peers.items) |peer| {
            if ((peer.status != .done or peer.restartable) and hub_mod.isPidAlive(peer.pid)) {
                return error.SessionActive;
            }
        }
        // Index past events without redisplaying them in the current pane.
        next.pollEvents();
        try next.clearShutdown();
    }
    errdefer if (was_shutdown) next.signalShutdown();
    try next.registerPeer(agent.name, provider.model, .idle);

    // Keep the existing session active until the new bus is ready. Join the
    // watcher before replacing the hub it reads from.
    const watching = hub.watcher_thread != null;
    hub.stopEventWatcher();
    var end = hub.hook_reg.dispatch(.{ .event = .session_end, .agent_name = agent.name }) catch hooks.Decision{};
    end.deinit(cli.gpa);
    hub.setPeerStatus(agent.name, provider.model, .done);
    hub.deinit();
    next.owns_bus = true;
    hub.* = next;

    if (agent.session_id) |old| cli.gpa.free(old);
    agent.session_id = owned_sid;
    agent.provider_config = provider;
    agent.clearHistory();
    agent.loadSavedMessages(saved) catch unreachable; // capacity reserved above
    agent.clearLastError();
    agent.usage = .{};
    cli.peer_completed = false;

    var start = hub.hook_reg.dispatch(.{ .event = .session_start, .agent_name = agent.name }) catch hooks.Decision{};
    start.deinit(cli.gpa);
    if (watching) hub.startEventWatcher(cli, onBusEvent) catch |err| {
        cli.printStderr("  Could not restart the peer event watcher: {s}.\n", .{@errorName(err)});
    };
}

fn handleSlashCommand(cli: *CliContext, cmd: []const u8) !bool {
    var it = std.mem.tokenizeScalar(u8, cmd, ' ');
    const head = it.next() orelse return true;

    if (std.mem.eql(u8, head, "/quit") or std.mem.eql(u8, head, "/exit")) {
        return false;
    }

    if (std.mem.eql(u8, head, "/help")) {
        cli.printStdout(
            \\  {s}Commands{s}
            \\    {s}/model [id]{s}                        Hot-swap active model (or Azure deployment)
            \\    {s}/provider [preset] [url] [model]{s}   Hot-swap provider (openrouter|opencode-go|azure-foundry|openai|ollama|custom)
            \\    {s}/login [provider] [headless]{s}       Configure & authenticate any provider (OAuth / API key / Azure)
            \\    {s}/approvals [smart|strict|off|clear]{s}  Configure smart tool approvals & session rules
            \\    {s}/agents{s}                            List sibling peer processes on the bus
            \\    {s}/plugins [enable|disable <name>]{s}   List or toggle built-in and external plugins
            \\    {s}/skills{s}                            List workspace, global, plugin, and built-in skills
            \\    {s}/mcp [list|add|remove ...]{s}        Open the MCP menu or run an MCP command
            \\
        , .{
            md.BOLD ++ md.FG_HEADING, md.RESET,
            md.FG_LINK,               md.RESET,
            md.FG_LINK,               md.RESET,
            md.FG_LINK,               md.RESET,
            md.FG_LINK,               md.RESET,
            md.FG_LINK,               md.RESET,
            md.FG_LINK,               md.RESET,
            md.FG_LINK,               md.RESET,
            md.FG_LINK,               md.RESET,
        });
        cli.printStdout(
            \\    {s}/reload{s}                            Hot-reload plugins and skills without restarting
            \\    {s}/detail{s}                            Show full output of recent tool calls (or Ctrl+O)
            \\    {s}/status{s}                            Show session, provider, usage, and bus path
            \\    {s}/new{s}                               Start a new session and shut down current peers
            \\    {s}/resume [id]{s}                       List or reopen saved sessions in this workspace
            \\    {s}/compact{s}                           Compact older conversation turns
            \\    {s}/clear{s}                             Clear conversation history
            \\    {s}/quit{s}                              Shut down peers and exit
            \\    {s}@<file> / $<skill>{s}                 Attach workspace files or invoke SKILL.md skills
            \\    {s}@<peer> <msg> / @all <msg>{s}         Route a message to sibling peer(s) from any pane
            \\
            \\
        , .{
            md.FG_LINK, md.RESET,
            md.FG_LINK, md.RESET,
            md.FG_LINK, md.RESET,
            md.FG_LINK, md.RESET,
            md.FG_LINK, md.RESET,
            md.FG_LINK, md.RESET,
            md.FG_LINK, md.RESET,
            md.FG_LINK, md.RESET,
            md.FG_LINK, md.RESET,
            md.FG_LINK, md.RESET,
        });
        return true;
    }

    if (std.mem.eql(u8, head, "/approvals")) {
        if (it.next()) |arg| {
            if (std.ascii.eqlIgnoreCase(arg, "clear")) {
                cli.approval_policy.clearSessionRules();
                if (persistPwdApprovals(cli, .{ .clear_rules = true })) {
                    cli.printStdout("  {s}Cleared saved approval rules for this directory.{s}\n\n", .{ md.FG_DIM, md.RESET });
                } else {
                    cli.printStdout("  {s}Cleared in-memory approval rules, but failed to update ~/.badger/approvals.json.{s}\n\n", .{ md.FG_WARN, md.RESET });
                }
                return true;
            } else if (approvals.ApprovalMode.fromString(arg)) |mode| {
                cli.approval_policy.mode = mode;
                cli.approvals_enabled = (mode != .off);
                _ = persistPwdApprovals(cli, .{ .set_mode = mode.asString() });
            } else {
                cli.printStdout("  {s}Usage: /approvals [smart|strict|off|clear]{s}\n\n", .{ md.FG_DIM, md.RESET });
                return true;
            }
        }
        const st = switch (cli.approval_policy.mode) {
            .smart => "smart (auto-allows read-only bash; prompts on edits/mutating bash with per-directory allow; always guards destructive/outside-workspace)",
            .strict => "strict (prompts on all bash, write_file, edit_file unless allowed for this directory)",
            .off => "off (auto-approve unless a hook blocks or asks)",
        };
        cli.printStdout("  {s}Tool approvals (this dir):{s} {s}\n", .{ md.FG_DIM, md.RESET, st });
        if (cli.approval_policy.allow_workspace_edits or cli.approval_policy.allowed_prefixes.items.len > 0) {
            var rules_aw: Io.Writer.Allocating = .init(cli.gpa);
            defer rules_aw.deinit();
            var first_rule = true;
            if (cli.approval_policy.allow_workspace_edits) {
                rules_aw.writer.writeAll("workspace edits") catch {};
                first_rule = false;
            }
            for (cli.approval_policy.allowed_prefixes.items) |p| {
                if (!first_rule) rules_aw.writer.writeAll(", ") catch {};
                rules_aw.writer.print("\"{s}\"", .{p}) catch {};
                first_rule = false;
            }
            cli.printStdout("  {s}Saved allows (this dir):{s} {s}\n", .{ md.FG_DIM, md.RESET, rules_aw.written() });
        }
        cli.printStdout("\n", .{});
        return true;
    }

    if (std.mem.eql(u8, head, "/new")) {
        if (it.next() != null) {
            cli.printStdout("  Usage: /new\n\n", .{});
            return true;
        }
        startNewSession(cli) catch |err| {
            if (err == error.SharedBus) {
                cli.printStderr("  Run /new from the pane that owns the session.\n\n", .{});
            } else {
                cli.printStderr("  Could not start a new session: {s}.\n\n", .{@errorName(err)});
            }
            return true;
        };
        cli.printStdout("  {s}New session: {s}{s}\n\n", .{ md.FG_DIM, cli.hub.session_id, md.RESET });
        return true;
    }

    if (std.mem.eql(u8, head, "/resume")) {
        runResumeCommand(cli, std.mem.trim(u8, it.rest(), " \t")) catch |err| switch (err) {
            error.SharedBus => cli.printStderr("  Run /resume from the pane that owns the session.\n\n", .{}),
            error.SessionActive => cli.printStderr("  That session is still active in another process. Close it before resuming.\n\n", .{}),
            else => cli.printStderr("  Could not resume session: {s}.\n\n", .{@errorName(err)}),
        };
        return true;
    }

    if (std.mem.eql(u8, head, "/clear")) {
        cli.agent.clearHistory();
        cli.printStdout("  {s}Conversation cleared.{s}\n\n", .{ md.FG_DIM, md.RESET });
        return true;
    }

    if (std.mem.eql(u8, head, "/compact")) {
        try cli.agent.compactHistory();
        cli.printStdout("  {s}Conversation compacted.{s}\n\n", .{ md.FG_DIM, md.RESET });
        return true;
    }

    if (std.mem.eql(u8, head, "/detail")) {
        printRecentDetails(cli, 5);
        return true;
    }

    if (std.mem.eql(u8, head, "/agents")) {
        var peers = try cli.hub.listPeers();
        defer {
            for (peers.items) |*p| p.deinit(cli.gpa);
            peers.deinit(cli.gpa);
        }
        cli.printStdout("  {s}{s}Peer processes{s} {s}({s}){s}\n", .{ md.BOLD, md.FG_HEADING, md.RESET, md.FG_DIM, cli.hub.bus_dir, md.RESET });
        for (peers.items) |p| {
            const st_col = switch (p.status) {
                .running => md.FG_ACCENT,
                .idle => md.FG_WARN,
                .done => md.FG_GREEN,
                .failed => md.FG_RED,
            };
            cli.printStdout(
                "    {s}●{s} {s}{s}{s}  {s}pid {d}{s}  {s}{s}{s}  {s}{s}{s}\n",
                .{
                    st_col,
                    md.RESET,
                    md.agentColor(p.name),
                    p.name,
                    md.RESET,
                    md.FG_DIM,
                    p.pid,
                    md.RESET,
                    st_col,
                    p.status.asString(),
                    md.RESET,
                    md.FG_SECONDARY,
                    p.model,
                    md.RESET,
                },
            );
        }
        cli.writeStdout("\n");
        return true;
    }

    if (std.mem.eql(u8, head, "/mcp")) {
        if (it.next()) |sub| {
            if (std.ascii.eqlIgnoreCase(sub, "add")) {
                var save = true;
                var global = false;
                var auth_header: ?[]const u8 = null;
                var srv_name: ?[]const u8 = null;
                var target_cmd_or_url: ?[]const u8 = null;
                var extra_args: std.ArrayList([]const u8) = .empty;
                defer extra_args.deinit(cli.gpa);

                while (it.next()) |tok| {
                    if (srv_name == null) {
                        if (std.mem.eql(u8, tok, "--no-save") or std.mem.eql(u8, tok, "--session")) {
                            save = false;
                            continue;
                        }
                        if (std.mem.eql(u8, tok, "--global") or std.mem.eql(u8, tok, "-g")) {
                            global = true;
                            continue;
                        }
                        if (std.mem.eql(u8, tok, "--auth")) {
                            auth_header = it.next();
                            continue;
                        }
                        srv_name = tok;
                    } else if (target_cmd_or_url == null) {
                        target_cmd_or_url = tok;
                    } else {
                        try extra_args.append(cli.gpa, tok);
                    }
                }

                const name = srv_name orelse {
                    cli.printStdout("  {s}Usage: /mcp add [--no-save] [--global] [--auth <header>] <name> <url | command [args...]>{s}\n\n", .{ md.FG_DIM, md.RESET });
                    return true;
                };
                const target = target_cmd_or_url orelse {
                    cli.printStdout("  {s}Usage: /mcp add [--no-save] [--global] [--auth <header>] <name> <url | command [args...]>{s}\n\n", .{ md.FG_DIM, md.RESET });
                    return true;
                };

                const is_http = std.mem.startsWith(u8, target, "http://") or std.mem.startsWith(u8, target, "https://");
                try connectMcpServer(cli, name, if (is_http) .http else .stdio, target, extra_args.items, auth_header, if (!save) .session else if (global) .global else .project);
                return true;
            }

            if (std.ascii.eqlIgnoreCase(sub, "remove") or std.ascii.eqlIgnoreCase(sub, "rm")) {
                var save = true;
                var global = false;
                var srv_name: ?[]const u8 = null;
                while (it.next()) |tok| {
                    if (std.mem.eql(u8, tok, "--no-save") or std.mem.eql(u8, tok, "--session")) {
                        save = false;
                    } else if (std.mem.eql(u8, tok, "--global") or std.mem.eql(u8, tok, "-g")) {
                        global = true;
                    } else if (srv_name == null) {
                        srv_name = tok;
                    }
                }
                const name = srv_name orelse {
                    cli.printStdout("  {s}Usage: /mcp remove [--no-save] [--global] <name>{s}\n\n", .{ md.FG_DIM, md.RESET });
                    return true;
                };
                try removeMcpServer(cli, name, if (!save) .session else if (global) .global else .project);
                return true;
            }

            if (std.ascii.eqlIgnoreCase(sub, "list")) {
                printMcpServers(cli);
            } else {
                cli.printStdout("  {s}Usage: /mcp | /mcp list | /mcp add [--no-save] [--global] [--auth <header>] <name> <url|cmd...> | /mcp remove <name>{s}\n\n", .{ md.FG_DIM, md.RESET });
            }
        } else if (cli.is_tty and !cli.json_mode) {
            try runMcpMenu(cli);
        } else {
            printMcpServers(cli);
        }
        return true;
    }

    if (std.mem.startsWith(u8, head, "/mcp:")) {
        const spec = head["/mcp:".len..];
        const sep = std.mem.indexOfScalar(u8, spec, ':') orelse {
            cli.printStdout("  {s}Usage: /mcp:<server>:<prompt> [key=value ...]{s}\n\n", .{ md.FG_DIM, md.RESET });
            return true;
        };
        const srv_name = spec[0..sep];
        const prompt_name = spec[sep + 1 ..];
        const raw_args = std.mem.trim(u8, it.rest(), " \t");
        const args_json = buildMcpPromptArgsJson(cli, srv_name, prompt_name, raw_args) catch {
            cli.printStdout("  {s}Failed to format arguments for /mcp:{s}:{s}{s}\n\n", .{ md.FG_RED, srv_name, prompt_name, md.RESET });
            return true;
        };
        defer cli.gpa.free(args_json);
        const expanded = cli.hub.mcp_mgr.getPromptByServerName(srv_name, prompt_name, args_json) catch |err| {
            cli.printStdout("  {s}MCP prompt /mcp:{s}:{s} failed: {s}{s}\n\n", .{ md.FG_RED, srv_name, prompt_name, @errorName(err), md.RESET });
            return true;
        };
        defer cli.gpa.free(expanded);
        cli.printStdout("  {s}● expanded /mcp:{s}:{s}{s}\n", .{ md.FG_DIM, srv_name, prompt_name, md.RESET });
        cli.hub.setPeerStatus(cli.agent.name, cli.agent.provider_config.model, .running);
        try executeInteractiveTurnOpts(cli, expanded, false);
        return true;
    }

    if (std.mem.eql(u8, head, "/skills")) {
        if (cli.skills.items.len == 0) {
            cli.printStdout("  {s}(no skills discovered){s}\n\n", .{ md.FG_DIM, md.RESET });
            return true;
        }
        cli.printStdout("  {s}Skills ({d}):{s}\n", .{ md.FG_SECONDARY, cli.skills.items.len, md.RESET });
        for (cli.skills.items) |sk| {
            cli.printStdout("    {s}${s}{s} {s}— {s} ({s}){s}\n", .{
                md.FG_LINK, sk.name, md.RESET, md.FG_DIM, sk.description, sk.path, md.RESET,
            });
        }
        cli.writeStdout("\n");
        return true;
    }

    if (std.mem.eql(u8, head, "/plugins")) {
        if (it.next()) |sub| {
            if (std.ascii.eqlIgnoreCase(sub, "enable") or std.ascii.eqlIgnoreCase(sub, "disable")) {
                const target_name = it.next() orelse {
                    cli.printStdout("  {s}Usage: /plugins {s} <plugin-name>{s}\n\n", .{ md.FG_DIM, sub, md.RESET });
                    return true;
                };
                const enable = std.ascii.eqlIgnoreCase(sub, "enable");
                if (cli.hub.plugin_mgr.togglePlugin(target_name, enable, cli.hub.hook_reg, cli.hub.mcp_mgr) catch false) {
                    const home = if (cli.env) |e| e.get("HOME") else null;
                    refreshCliSkills(cli, home);
                    cli.printStdout("  {s}Plugin '{s}' {s}.{s}\n\n", .{
                        md.FG_DIM, target_name, if (enable) "enabled" else "disabled", md.RESET,
                    });
                } else {
                    cli.printStdout("  {s}Plugin '{s}' could not be {s}.{s}\n\n", .{
                        md.FG_RED, target_name, if (enable) "enabled" else "disabled", md.RESET,
                    });
                }
                return true;
            }
        }
        cli.printStdout(
            "  {s}Plugins:{s} {d}  {s}·{s}  {s}Tools:{s} {d}  {s}·{s}  {s}Commands:{s} {d}  {s}·{s}  {s}Hooks:{s} {d}  {s}·{s}  {s}MCP:{s} {d} ({d} tools)\n",
            .{
                md.FG_SECONDARY,                       md.RESET,                           cli.hub.plugin_mgr.plugins.items.len,
                md.FG_DIM,                             md.RESET,                           md.FG_SECONDARY,
                md.RESET,                              cli.hub.plugin_mgr.tools.items.len, md.FG_DIM,
                md.RESET,                              md.FG_SECONDARY,                    md.RESET,
                cli.hub.plugin_mgr.commands.items.len, md.FG_DIM,                          md.RESET,
                md.FG_SECONDARY,                       md.RESET,                           cli.hub.hook_reg.totalExternalHooks(),
                md.FG_DIM,                             md.RESET,                           md.FG_SECONDARY,
                md.RESET,                              cli.hub.mcp_mgr.servers.items.len,  cli.hub.mcp_mgr.tools.items.len,
            },
        );
        for (cli.hub.plugin_mgr.plugins.items) |p| {
            const st_col = if (p.enabled) md.FG_GREEN else md.FG_DIM;
            const st_lbl = if (p.enabled) "on" else "off";
            cli.printStdout("    {s}[{s}]{s} {s}{s}{s} {s}({s} v{s}) — {s}{s}\n", .{
                st_col, st_lbl, md.RESET, md.FG_HEADING, p.name, md.RESET, md.FG_DIM, p.kind.asString(), p.version, p.description, md.RESET,
            });
        }
        if (cli.hub.plugin_mgr.commands.items.len > 0) {
            cli.printStdout("  {s}Plugin commands:{s}", .{ md.FG_DIM, md.RESET });
            for (cli.hub.plugin_mgr.commands.items) |pc| {
                cli.printStdout(" {s}{s}{s}", .{ md.FG_LINK, pc.name, md.RESET });
            }
            cli.writeStdout("\n");
        }
        cli.writeStdout("\n");
        return true;
    }

    if (std.mem.eql(u8, head, "/reload")) {
        const home = if (cli.env) |e| e.get("HOME") else null;
        var user_cfg = config.loadUserConfig(cli.gpa, cli.io, home);
        defer user_cfg.deinit(cli.gpa);
        cli.hub.plugin_mgr.reload(cli.hub.hook_reg, cli.hub.mcp_mgr, &user_cfg, home) catch |err| {
            cli.printStdout("  {s}Reload failed: {s}{s}\n\n", .{ md.FG_RED, @errorName(err), md.RESET });
            return true;
        };
        refreshCliSkills(cli, home);
        cli.printStdout("  {s}✓{s} {s}Reloaded {d} plugins ({d} external tools, {d} plugin commands) and {d} skills.{s}\n\n", .{
            md.FG_GREEN,
            md.RESET,
            md.FG_DIM,
            cli.hub.plugin_mgr.plugins.items.len,
            cli.hub.plugin_mgr.tools.items.len,
            cli.hub.plugin_mgr.commands.items.len,
            cli.skills.items.len,
            md.RESET,
        });
        return true;
    }

    if (std.mem.eql(u8, head, "/model")) {
        if (it.next()) |new_model| {
            try applyModelHotSwap(cli, new_model);
        } else if (cli.is_tty and !cli.json_mode) {
            try runModelPicker(cli);
        } else {
            cli.printStdout("  {s}Model:{s} {s}{s}{s} {s}({s}){s}\n\n", .{
                md.FG_DIM, md.RESET, md.FG_HEADING, cli.agent.provider_config.model, md.RESET, md.FG_DIM, cli.agent.provider_config.preset.asString(), md.RESET,
            });
        }
        return true;
    }

    if (std.mem.eql(u8, head, "/login") or std.mem.eql(u8, head, "/apikey")) {
        var target_preset: ?types.ProviderPreset = null;
        var headless = false;
        var unknown_arg: ?[]const u8 = null;
        while (it.next()) |arg| {
            if (std.ascii.eqlIgnoreCase(arg, "headless") or std.ascii.eqlIgnoreCase(arg, "--headless")) {
                headless = true;
            } else if (types.ProviderPreset.fromString(arg)) |pr| {
                target_preset = pr;
            } else {
                unknown_arg = arg;
            }
        }
        if (target_preset) |pr| {
            try runProviderLoginFlow(cli, pr, headless);
        } else if (unknown_arg != null and std.mem.eql(u8, head, "/login")) {
            cli.printStdout(
                "  {s}Unknown provider '{s}'. Use: openrouter | opencode-go | azure-foundry | openai | ollama | custom{s}\n\n",
                .{ md.FG_RED, unknown_arg.?, md.RESET },
            );
        } else if (cli.is_tty and !cli.json_mode) {
            try runLoginMenu(cli, headless);
        } else {
            try printProviderStatusList(cli);
        }
        return true;
    }

    if (std.mem.eql(u8, head, "/provider")) {
        if (it.next()) |p_name| {
            if (types.ProviderPreset.fromString(p_name)) |preset| {
                const url_arg = it.next();
                const model_arg = it.next();
                const key_arg = it.next();
                try applyProviderHotSwap(cli, preset, url_arg, model_arg, key_arg);
            } else {
                cli.printStdout(
                    "  {s}Unknown preset. Use: openrouter | opencode-go | azure-foundry | openai | ollama | custom{s}\n\n",
                    .{ md.FG_RED, md.RESET },
                );
            }
        } else if (cli.is_tty and !cli.json_mode) {
            try runProviderPicker(cli);
        } else {
            cli.printStdout("  {s}Provider:{s} {s} ({s}) · {s}model:{s} {s}\n\n", .{
                md.FG_DIM,
                md.RESET,
                cli.agent.provider_config.preset.asString(),
                cli.agent.provider_config.base_url,
                md.FG_DIM,
                md.RESET,
                cli.agent.provider_config.model,
            });
        }
        return true;
    }

    if (std.mem.eql(u8, head, "/status")) {
        cli.printStdout(
            "  {s}Session{s}   {s}\n  {s}Provider{s}  {s} ({s})\n  {s}Model{s}     {s}\n  {s}Tokens{s}    {d} (prompt {d}, completion {d})\n  {s}Bus{s}       {s}\n\n",
            .{
                md.FG_DIM,                          md.RESET,                      cli.agent.session_id orelse "(ephemeral)",
                md.FG_DIM,                          md.RESET,                      cli.agent.provider_config.preset.asString(),
                cli.agent.provider_config.base_url, md.FG_DIM,                     md.RESET,
                cli.agent.provider_config.model,    md.FG_DIM,                     md.RESET,
                cli.agent.usage.total_tokens,       cli.agent.usage.prompt_tokens, cli.agent.usage.completion_tokens,
                md.FG_DIM,                          md.RESET,                      cli.hub.bus_dir,
            },
        );
        return true;
    }

    // Dispatch plugin-registered slash commands
    const rest_args = std.mem.trim(u8, it.rest(), " \t");
    if (try cli.hub.plugin_mgr.tryRunCommand(head, rest_args)) |res_val| {
        var res = res_val;
        defer res.deinit(cli.gpa);
        if (res.output) |out| {
            if (out.len > 0) {
                const col = if (res.is_error) md.FG_RED else md.FG_TEXT;
                cli.printStdout("  {s}{s}{s}\n\n", .{ col, out, md.RESET });
            }
        }
        return true;
    }

    cli.printStdout("  {s}Unknown command '{s}'. Run /help for commands.{s}\n\n", .{ md.FG_DIM, head, md.RESET });
    return true;
}

fn printRecentDetails(cli: *CliContext, count: usize) void {
    cli.hub.mutex.lockUncancelable(cli.io);
    defer cli.hub.mutex.unlock(cli.io);

    const total = cli.hub.traces.items.len;
    if (total == 0) {
        cli.printStdout("\n  {s}(no tool traces yet){s}\n\n", .{ md.FG_DIM, md.RESET });
        return;
    }

    const start = if (total > count) total - count else 0;
    const cols = stdoutCols();
    const card_w = cols -| 4;
    const gutter = "  " ++ md.FG_DIM ++ "│" ++ md.RESET ++ " ";
    const out_gutter = gutter ++ "  " ++ md.FG_SECONDARY;

    var hdr_aw: Io.Writer.Allocating = .init(cli.gpa);
    defer hdr_aw.deinit();
    var title_buf: [64]u8 = undefined;
    const title_txt = std.fmt.bufPrint(&title_buf, "Full tool output (last {d})", .{total - start}) catch "Full tool output";
    hdr_aw.writer.print("\n  {s}", .{md.FG_DIM}) catch {};
    writeCardTopRule(&hdr_aw.writer, title_txt, card_w) catch {};
    hdr_aw.writer.print("{s}\n", .{md.RESET}) catch {};
    cli.writeStdout(hdr_aw.written());

    for (cli.hub.traces.items[start..]) |t| {
        var trace: Io.Writer.Allocating = .init(cli.gpa);
        defer trace.deinit();
        const a_col = md.agentColor(t.agent_name);
        const header = std.fmt.allocPrint(cli.gpa, "{s}{s}{s}{s} ", .{ gutter, a_col, t.agent_name, md.RESET }) catch continue;
        defer cli.gpa.free(header);
        writeToolSummary(cli.gpa, &trace.writer, header, t.summary, cols, gutter) catch continue;
        var lines = std.mem.splitScalar(u8, t.full_output, '\n');
        var shown: usize = 0;
        while (lines.next()) |l| : (shown += 1) {
            if (shown >= 18) {
                md.writeWrappedLine(cli.gpa, &trace.writer, "… (output trimmed in detail preview)", cols -| 6, 0, out_gutter, out_gutter) catch {};
                break;
            }
            const safe = sanitizeTerminalText(cli.gpa, l) catch break;
            defer cli.gpa.free(safe);
            md.writeWrappedLine(cli.gpa, &trace.writer, safe, cols -| 6, 0, out_gutter, out_gutter) catch break;
        }
        cli.writeStdout(trace.written());
        cli.printStdout("  {s}│{s}\n", .{ md.FG_DIM, md.RESET });
    }

    var ftr_aw: Io.Writer.Allocating = .init(cli.gpa);
    defer ftr_aw.deinit();
    ftr_aw.writer.print("  {s}", .{md.FG_DIM}) catch {};
    writeCardBottomRule(&ftr_aw.writer, card_w) catch {};
    ftr_aw.writer.print("{s}\n\n", .{md.RESET}) catch {};
    cli.writeStdout(ftr_aw.written());
}

const InputAction = union(enum) {
    eof,
    toggle_detail,
    peer_messages,
    line: []u8,
};

fn readLineNonTty(gpa: std.mem.Allocator, io: Io) !InputAction {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(gpa);

    var buf: [1]u8 = undefined;
    var r = Io.File.stdin().reader(io, &buf);
    while (true) {
        const b = r.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => {
                if (line.items.len == 0) return .eof;
                break;
            },
            else => return err,
        };
        if (b == '\n') break;
        if (b != '\r') try line.append(gpa, b);
    }
    return .{ .line = try line.toOwnedSlice(gpa) };
}

fn readInlineInputTty(cli: *CliContext, history: []const []u8) !InputAction {
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return readLineNonTty(cli.gpa, cli.io);
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.posix.tcsetattr(fd, .FLUSH, raw) catch return readLineNonTty(cli.gpa, cli.io);
    defer std.posix.tcsetattr(fd, .FLUSH, orig_termios) catch {};

    // Enable bracketed paste so pasted multiline text and dropped image paths are captured intact
    Io.File.stdout().writeStreamingAll(cli.io, "\x1b[?2004h") catch {};
    defer Io.File.stdout().writeStreamingAll(cli.io, "\x1b[?2004l") catch {};

    var buf = cli.working_draft;
    cli.working_draft = .empty;
    defer buf.deinit(cli.gpa);
    var cursor: usize = buf.items.len;
    var hist_idx: usize = history.len;
    cli.slash_menu_idx = 0;
    cli.slash_menu_dismissed = false;

    var in_paste = false;
    var paste_buf: std.ArrayList(u8) = .empty;
    defer paste_buf.deinit(cli.gpa);

    renderInlinePrompt(cli, buf.items, cursor);

    var byte_buf: [1]u8 = undefined;
    var r = Io.File.stdin().reader(cli.io, &byte_buf);

    while (true) {
        var fds = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, 100) catch 0;
        if (ready == 0) {
            if (cli.hub.isShutdownSignaled()) {
                clearInlinePrompt(cli);
                return .eof;
            }
            if (buf.items.len == 0 and cli.pending_images.items.len == 0 and cli.hub.hasUnreadMessages(cli.agent.name)) {
                clearInlinePrompt(cli);
                return .peer_messages;
            }
            // A pane can resize without sending any keyboard input.
            cli.out_mutex.lockUncancelable(cli.io);
            _ = refreshInlinePromptOnResizeLocked(cli);
            cli.out_mutex.unlock(cli.io);
            continue;
        }

        const b = r.interface.takeByte() catch {
            clearInlinePrompt(cli);
            return .eof;
        };

        if (in_paste) {
            if (b == 27) {
                var esc_fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
                if ((std.posix.poll(&esc_fds, 25) catch 0) > 0) {
                    var seq: [8]u8 = undefined;
                    var slen: usize = 0;
                    while (slen < seq.len) {
                        if ((std.posix.poll(&esc_fds, 10) catch 0) <= 0) break;
                        const sb = r.interface.takeByte() catch break;
                        seq[slen] = sb;
                        slen += 1;
                        if (sb == '~' or (sb >= 0x40 and sb <= 0x7e and sb != '[')) break;
                    }
                    if (std.mem.eql(u8, seq[0..slen], "[201~")) {
                        in_paste = false;
                        try handleBracketedPaste(cli, &buf, &cursor, paste_buf.items);
                        paste_buf.clearRetainingCapacity();
                        cli.slash_menu_idx = 0;
                        cli.slash_menu_dismissed = false;
                        renderInlinePrompt(cli, buf.items, cursor);
                    }
                }
                continue;
            }
            if (b == '\r') {
                try paste_buf.append(cli.gpa, '\n');
            } else if (b == '\n') {
                if (paste_buf.items.len == 0 or paste_buf.items[paste_buf.items.len - 1] != '\n') {
                    try paste_buf.append(cli.gpa, '\n');
                }
            } else if (b >= 32 or b == '\t') {
                try paste_buf.append(cli.gpa, b);
            }
            continue;
        }

        var menu = buildComposerMenu(cli, buf.items, cursor, cli.slash_menu_dismissed);
        defer menu.deinit(cli.gpa);

        switch (b) {
            '\n' => { // Ctrl+J inserts a newline
                try buf.insert(cli.gpa, cursor, '\n');
                cursor += 1;
                cli.slash_menu_idx = 0;
                cli.slash_menu_dismissed = false;
                renderInlinePrompt(cli, buf.items, cursor);
            },
            '\r' => {
                if (menu.items.items.len > 0) {
                    const sel = @min(cli.slash_menu_idx, menu.items.items.len - 1);
                    const chosen = menu.items.items[sel].insert_text;
                    if (menu.kind == .slash) {
                        buf.clearRetainingCapacity();
                        try buf.appendSlice(cli.gpa, chosen);
                        clearInlinePromptAndPrintSubmitted(cli, buf.items);
                        return .{ .line = try buf.toOwnedSlice(cli.gpa) };
                    } else {
                        try replaceTokenRange(cli.gpa, &buf, &cursor, menu.token_start, menu.token_end, chosen);
                        cli.slash_menu_idx = 0;
                        cli.slash_menu_dismissed = false;
                        renderInlinePrompt(cli, buf.items, cursor);
                        continue;
                    }
                }
                // Trailing backslash + Enter inserts a newline
                if (cursor > 0 and buf.items[cursor - 1] == '\\') {
                    buf.items[cursor - 1] = '\n';
                    cli.slash_menu_idx = 0;
                    cli.slash_menu_dismissed = false;
                    renderInlinePrompt(cli, buf.items, cursor);
                    continue;
                }
                clearInlinePromptAndPrintSubmitted(cli, buf.items);
                return .{ .line = try buf.toOwnedSlice(cli.gpa) };
            },
            '\t' => {
                if (menu.items.items.len > 0) {
                    const sel = @min(cli.slash_menu_idx, menu.items.items.len - 1);
                    const chosen = menu.items.items[sel].insert_text;
                    if (menu.kind == .slash) {
                        buf.clearRetainingCapacity();
                        try buf.appendSlice(cli.gpa, chosen);
                        cursor = buf.items.len;
                    } else {
                        try replaceTokenRange(cli.gpa, &buf, &cursor, menu.token_start, menu.token_end, chosen);
                    }
                    cli.slash_menu_idx = 0;
                    renderInlinePrompt(cli, buf.items, cursor);
                }
            },
            3 => {
                if (buf.items.len > 0 or cli.pending_images.items.len > 0) {
                    buf.clearRetainingCapacity();
                    cli.clearPendingImages();
                    cursor = 0;
                    cli.slash_menu_idx = 0;
                    cli.slash_menu_dismissed = false;
                    renderInlinePrompt(cli, buf.items, cursor);
                } else {
                    clearInlinePrompt(cli);
                    return .eof;
                }
            },
            4 => {
                if (buf.items.len == 0 and cli.pending_images.items.len == 0) {
                    clearInlinePrompt(cli);
                    return .eof;
                }
            },
            15 => { // Ctrl+O
                clearInlinePrompt(cli);
                return .toggle_detail;
            },
            22 => { // Ctrl+V paste image from clipboard
                _ = tryAttachImageFromClipboard(cli);
                renderInlinePrompt(cli, buf.items, cursor);
            },
            1 => {
                cursor = 0;
                renderInlinePrompt(cli, buf.items, cursor);
            },
            5 => {
                cursor = buf.items.len;
                renderInlinePrompt(cli, buf.items, cursor);
            },
            21 => {
                buf.clearRetainingCapacity();
                cursor = 0;
                cli.slash_menu_idx = 0;
                cli.slash_menu_dismissed = false;
                renderInlinePrompt(cli, buf.items, cursor);
            },
            23 => {
                while (cursor > 0 and buf.items[cursor - 1] == ' ') {
                    _ = buf.orderedRemove(cursor - 1);
                    cursor -= 1;
                }
                while (cursor > 0 and buf.items[cursor - 1] != ' ' and buf.items[cursor - 1] != '\n') {
                    _ = buf.orderedRemove(cursor - 1);
                    cursor -= 1;
                }
                cli.slash_menu_idx = 0;
                cli.slash_menu_dismissed = false;
                renderInlinePrompt(cli, buf.items, cursor);
            },
            127, 8 => {
                if (cursor > 0) {
                    var prev = cursor - 1;
                    while (prev > 0 and (buf.items[prev] & 0xC0) == 0x80) prev -= 1;
                    const remove_n = cursor - prev;
                    var k: usize = 0;
                    while (k < remove_n) : (k += 1) {
                        _ = buf.orderedRemove(prev);
                    }
                    cursor = prev;
                    cli.slash_menu_idx = 0;
                    cli.slash_menu_dismissed = false;
                    renderInlinePrompt(cli, buf.items, cursor);
                } else if (buf.items.len == 0 and cli.pending_images.items.len > 0) {
                    var last = cli.pending_images.pop().?;
                    last.deinit(cli.gpa);
                    renderInlinePrompt(cli, buf.items, cursor);
                }
            },
            27 => {
                var esc_fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
                const has_more = (std.posix.poll(&esc_fds, 25) catch 0) > 0;
                if (!has_more) {
                    if (menu.items.items.len > 0) {
                        cli.slash_menu_dismissed = true;
                        renderInlinePrompt(cli, buf.items, cursor);
                    }
                    continue;
                }
                const b1 = r.interface.takeByte() catch continue;
                if (b1 == '\r' or b1 == '\n') { // Alt+Enter / Option+Enter inserts a newline
                    try buf.insert(cli.gpa, cursor, '\n');
                    cursor += 1;
                    cli.slash_menu_idx = 0;
                    cli.slash_menu_dismissed = false;
                    renderInlinePrompt(cli, buf.items, cursor);
                    continue;
                }
                if (b1 == '[') {
                    var seq: [16]u8 = undefined;
                    var slen: usize = 0;
                    const first = r.interface.takeByte() catch continue;
                    seq[0] = first;
                    slen = 1;
                    if (!(first >= 0x40 and first <= 0x7e)) {
                        while (slen < seq.len) {
                            if ((std.posix.poll(&esc_fds, 10) catch 0) <= 0) break;
                            const sb = r.interface.takeByte() catch break;
                            seq[slen] = sb;
                            slen += 1;
                            if (sb >= 0x40 and sb <= 0x7e) break;
                        }
                    }
                    const s = seq[0..slen];
                    if (std.mem.eql(u8, s, "200~")) {
                        in_paste = true;
                        paste_buf.clearRetainingCapacity();
                    } else if (std.mem.eql(u8, s, "13;2u") or std.mem.eql(u8, s, "27;2;13~")) {
                        // Shift+Enter (Kitty protocol or xterm modifyOtherKeys)
                        try buf.insert(cli.gpa, cursor, '\n');
                        cursor += 1;
                        cli.slash_menu_idx = 0;
                        cli.slash_menu_dismissed = false;
                        renderInlinePrompt(cli, buf.items, cursor);
                    } else if (std.mem.eql(u8, s, "A")) {
                        if (menu.items.items.len > 0) {
                            cli.slash_menu_idx = if (cli.slash_menu_idx == 0) menu.items.items.len - 1 else cli.slash_menu_idx - 1;
                            renderInlinePrompt(cli, buf.items, cursor);
                        } else if (moveCursorVertical(buf.items, cursor, -1)) |new_cur| {
                            cursor = new_cur;
                            renderInlinePrompt(cli, buf.items, cursor);
                        } else if (hist_idx > 0) {
                            hist_idx -= 1;
                            buf.clearRetainingCapacity();
                            try buf.appendSlice(cli.gpa, history[hist_idx]);
                            cursor = buf.items.len;
                            renderInlinePrompt(cli, buf.items, cursor);
                        }
                    } else if (std.mem.eql(u8, s, "B")) {
                        if (menu.items.items.len > 0) {
                            cli.slash_menu_idx = (cli.slash_menu_idx + 1) % menu.items.items.len;
                            renderInlinePrompt(cli, buf.items, cursor);
                        } else if (moveCursorVertical(buf.items, cursor, 1)) |new_cur| {
                            cursor = new_cur;
                            renderInlinePrompt(cli, buf.items, cursor);
                        } else if (hist_idx < history.len) {
                            hist_idx += 1;
                            buf.clearRetainingCapacity();
                            if (hist_idx < history.len) {
                                try buf.appendSlice(cli.gpa, history[hist_idx]);
                            }
                            cursor = buf.items.len;
                            renderInlinePrompt(cli, buf.items, cursor);
                        }
                    } else if (std.mem.eql(u8, s, "C")) {
                        if (cursor < buf.items.len) {
                            const seq_len = std.unicode.utf8ByteSequenceLength(buf.items[cursor]) catch 1;
                            cursor = @min(buf.items.len, cursor + seq_len);
                            renderInlinePrompt(cli, buf.items, cursor);
                        }
                    } else if (std.mem.eql(u8, s, "D")) {
                        if (cursor > 0) {
                            cursor -= 1;
                            while (cursor > 0 and (buf.items[cursor] & 0xC0) == 0x80) {
                                cursor -= 1;
                            }
                            renderInlinePrompt(cli, buf.items, cursor);
                        }
                    } else if (std.mem.eql(u8, s, "H")) {
                        cursor = 0;
                        renderInlinePrompt(cli, buf.items, cursor);
                    } else if (std.mem.eql(u8, s, "F")) {
                        cursor = buf.items.len;
                        renderInlinePrompt(cli, buf.items, cursor);
                    }
                }
            },
            else => {
                if (b >= 32 and b != 127) {
                    try buf.insert(cli.gpa, cursor, b);
                    cursor += 1;
                    cli.slash_menu_idx = 0;
                    cli.slash_menu_dismissed = false;
                    renderInlinePrompt(cli, buf.items, cursor);
                }
            },
        }
    }
}

fn moveCursorVertical(text: []const u8, cursor: usize, dir: i8) ?usize {
    if (std.mem.indexOfScalar(u8, text, '\n') == null) return null;
    const cur = @min(cursor, text.len);

    // Find current line start & end
    var line_start: usize = cur;
    while (line_start > 0 and text[line_start - 1] != '\n') line_start -= 1;
    var line_end: usize = cur;
    while (line_end < text.len and text[line_end] != '\n') line_end += 1;

    const target_col = utf8DisplayCols(text[line_start..cur]);

    var target_start: usize = 0;
    var target_end: usize = 0;
    if (dir < 0) {
        if (line_start == 0) return null;
        target_end = line_start - 1;
        target_start = target_end;
        while (target_start > 0 and text[target_start - 1] != '\n') target_start -= 1;
    } else {
        if (line_end >= text.len) return null;
        target_start = line_end + 1;
        target_end = target_start;
        while (target_end < text.len and text[target_end] != '\n') target_end += 1;
    }

    var i = target_start;
    var col: usize = 0;
    while (i < target_end and col < target_col) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const step = if (i + seq_len <= target_end) seq_len else 1;
        i += step;
        col += 1;
    }
    return i;
}

fn detectImageMime(path: []const u8) ?[]const u8 {
    if (std.ascii.endsWithIgnoreCase(path, ".png")) return "image/png";
    if (std.ascii.endsWithIgnoreCase(path, ".jpg") or std.ascii.endsWithIgnoreCase(path, ".jpeg")) return "image/jpeg";
    if (std.ascii.endsWithIgnoreCase(path, ".webp")) return "image/webp";
    if (std.ascii.endsWithIgnoreCase(path, ".gif")) return "image/gif";
    return null;
}

fn unescapePastedPath(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len >= 2 and ((s[0] == '\'' and s[s.len - 1] == '\'') or (s[0] == '"' and s[s.len - 1] == '"'))) {
        s = s[1 .. s.len - 1];
    }
    if (std.mem.startsWith(u8, s, "file://")) {
        s = s["file://".len..];
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            try out.append(gpa, s[i + 1]);
            i += 2;
        } else {
            try out.append(gpa, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

fn attachImageBytes(cli: *CliContext, mime: []const u8, label: []const u8, raw_bytes: []const u8) !void {
    const b64_len = std.base64.standard.Encoder.calcSize(raw_bytes.len);
    const prefix = try std.fmt.allocPrint(cli.gpa, "data:{s};base64,", .{mime});
    defer cli.gpa.free(prefix);

    const data_url = try cli.gpa.alloc(u8, prefix.len + b64_len);
    errdefer cli.gpa.free(data_url);
    @memcpy(data_url[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(data_url[prefix.len..], raw_bytes);

    const mime_dup = try cli.gpa.dupe(u8, mime);
    errdefer cli.gpa.free(mime_dup);
    const lbl_dup = try cli.gpa.dupe(u8, label);
    errdefer cli.gpa.free(lbl_dup);

    try cli.pending_images.append(cli.gpa, .{
        .mime_type = mime_dup,
        .data_url = data_url,
        .label = lbl_dup,
    });
}

fn tryAttachImageFromPath(cli: *CliContext, raw_candidate: []const u8) bool {
    if (std.mem.indexOfScalar(u8, std.mem.trim(u8, raw_candidate, " \t\r\n"), '\n') != null) return false;
    const path = unescapePastedPath(cli.gpa, raw_candidate) catch return false;
    defer cli.gpa.free(path);
    const mime = detectImageMime(path) orelse return false;

    const max_img_bytes = 20 * 1024 * 1024;
    const file = Io.Dir.cwd().openFile(cli.io, path, .{}) catch return false;
    defer file.close(cli.io);
    var rbuf: [8192]u8 = undefined;
    var fr = file.reader(cli.io, &rbuf);
    const bytes = fr.interface.allocRemaining(cli.gpa, .limited(max_img_bytes)) catch return false;
    defer cli.gpa.free(bytes);
    if (bytes.len == 0) return false;

    const base_name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| path[idx + 1 ..] else path;
    attachImageBytes(cli, mime, base_name, bytes) catch return false;
    return true;
}

fn tryAttachImageFromClipboard(cli: *CliContext) bool {
    if (builtin.os.tag == .macos) {
        const ts = Io.Clock.real.now(cli.io).nanoseconds;
        const tmp_png = std.fmt.allocPrint(cli.gpa, "/tmp/badger-clip-{d}.png", .{ts}) catch return false;
        defer cli.gpa.free(tmp_png);
        defer Io.Dir.cwd().deleteFile(cli.io, tmp_png) catch {};

        const script = std.fmt.allocPrint(
            cli.gpa,
            "try\nset imgData to the clipboard as «class PNGf»\nset f to open for access POSIX file \"{s}\" with write permission\nwrite imgData to f\nclose access f\nreturn \"ok\"\non error\nreturn \"none\"\nend try",
            .{tmp_png},
        ) catch return false;
        defer cli.gpa.free(script);

        if (std.process.run(cli.gpa, cli.io, .{
            .argv = &.{ "osascript", "-e", script },
        })) |res| {
            defer {
                cli.gpa.free(res.stdout);
                cli.gpa.free(res.stderr);
            }
            if (std.mem.startsWith(u8, std.mem.trim(u8, res.stdout, " \t\r\n"), "ok")) {
                if (Io.Dir.cwd().openFile(cli.io, tmp_png, .{})) |file| {
                    defer file.close(cli.io);
                    var rbuf: [8192]u8 = undefined;
                    var fr = file.reader(cli.io, &rbuf);
                    if (fr.interface.allocRemaining(cli.gpa, .limited(20 * 1024 * 1024))) |bytes| {
                        defer cli.gpa.free(bytes);
                        if (bytes.len > 0) {
                            const lbl = std.fmt.allocPrint(cli.gpa, "clipboard-{d}.png", .{cli.pending_images.items.len + 1}) catch return false;
                            defer cli.gpa.free(lbl);
                            attachImageBytes(cli, "image/png", lbl, bytes) catch return false;
                            return true;
                        }
                    } else |_| {}
                } else |_| {}
            }
        } else |_| {}

        // Fallback: check if pbpaste holds a path to an image file
        if (std.process.run(cli.gpa, cli.io, .{ .argv = &.{"pbpaste"} })) |res| {
            defer {
                cli.gpa.free(res.stdout);
                cli.gpa.free(res.stderr);
            }
            return tryAttachImageFromPath(cli, res.stdout);
        } else |_| {}
    } else if (builtin.os.tag == .linux) {
        const cmds = [_][]const []const u8{
            &.{ "wl-paste", "--no-newline", "--type", "image/png" },
            &.{ "xclip", "-selection", "clipboard", "-t", "image/png", "-o" },
        };
        for (cmds) |argv| {
            if (std.process.run(cli.gpa, cli.io, .{ .argv = argv, .stdout_limit = .limited(20 * 1024 * 1024) })) |res| {
                defer {
                    cli.gpa.free(res.stdout);
                    cli.gpa.free(res.stderr);
                }
                const exited_ok = switch (res.term) {
                    .exited => |c| c == 0,
                    else => false,
                };
                if (exited_ok and res.stdout.len > 8) {
                    const lbl = std.fmt.allocPrint(cli.gpa, "clipboard-{d}.png", .{cli.pending_images.items.len + 1}) catch return false;
                    defer cli.gpa.free(lbl);
                    attachImageBytes(cli, "image/png", lbl, res.stdout) catch return false;
                    return true;
                }
            } else |_| {}
        }
    }
    return false;
}

fn handleBracketedPaste(cli: *CliContext, buf: *std.ArrayList(u8), cursor: *usize, pasted: []const u8) !void {
    if (pasted.len == 0) return;
    if (tryAttachImageFromPath(cli, pasted)) return;
    try buf.insertSlice(cli.gpa, cursor.*, pasted);
    cursor.* += pasted.len;
}

fn formatTokens(gpa: std.mem.Allocator, tok: u64) []u8 {
    if (tok >= 1000) {
        const k = tok / 1000;
        const tenths = (tok % 1000) / 100;
        return std.fmt.allocPrint(gpa, "{d}.{d}k tok", .{ k, tenths }) catch return gpa.dupe(u8, "0 tok") catch unreachable;
    }
    return std.fmt.allocPrint(gpa, "{d} tok", .{tok}) catch return gpa.dupe(u8, "0 tok") catch unreachable;
}

const TerminalSize = struct {
    rows: usize = 24,
    cols: usize = 80,
};

fn termSize() TerminalSize {
    const size = stdoutSize();
    return .{
        .rows = if (size.rows >= 6) size.rows else 24,
        .cols = if (size.cols >= 20) size.cols else 80,
    };
}

fn termCols() usize {
    return termSize().cols;
}

fn stdoutCols() usize {
    return stdoutSize().cols;
}

fn stdoutSize() TerminalSize {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    if (builtin.os.tag == .linux) {
        const rc = std.os.linux.ioctl(std.posix.STDOUT_FILENO, std.os.linux.T.IOCGWINSZ, @intFromPtr(&ws));
        if (rc != 0) return .{};
    } else if (builtin.os.tag == .macos) {
        const tiocgwinsz = 0x40087468; // Darwin's TIOCGWINSZ
        if (std.c.ioctl(std.posix.STDOUT_FILENO, tiocgwinsz, &ws) != 0) return .{};
    }
    return .{
        .rows = if (ws.row != 0) ws.row else 24,
        .cols = if (ws.col != 0) ws.col else 80,
    };
}

fn utf8DisplayCols(s: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + seq_len > s.len) break;
        i += seq_len;
        cols += 1;
    }
    return cols;
}

fn writeRule(w: *Io.Writer, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) try w.writeAll("─");
}

fn writeCardTopRule(w: *Io.Writer, title: []const u8, total_width: usize) !void {
    try w.writeAll("╭─ ");
    const max_title = if (total_width > 6) total_width - 6 else 1;
    const clipped = truncateUtf8Safe(title, max_title);
    try w.writeAll(clipped);
    try w.writeByte(' ');
    const used = 4 + utf8DisplayCols(clipped);
    const rem = total_width -| used;
    try writeRule(w, rem);
}

fn writeCardBottomRule(w: *Io.Writer, total_width: usize) !void {
    try w.writeAll("╰");
    try writeRule(w, total_width -| 1);
}

/// Word-wraps UTF-8 text into slices fitting within `max_cols` display columns.
/// Splits on explicit `\n` and prefers breaking on spaces; hard-wraps long tokens at UTF-8 boundaries.
fn wrapTextUtf8(gpa: std.mem.Allocator, text: []const u8, max_cols_raw: usize) !std.ArrayList([]const u8) {
    const max_cols = @max(max_cols_raw, 1);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);

    if (text.len == 0) {
        try out.append(gpa, "");
        return out;
    }

    var lines_it = std.mem.splitScalar(u8, text, '\n');
    while (lines_it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) {
            try out.append(gpa, "");
            continue;
        }
        var start: usize = 0;
        while (start < line.len) {
            var i: usize = start;
            var cols: usize = 0;
            var last_space: ?usize = null;
            while (i < line.len) {
                const seq_len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
                if (i + seq_len > line.len) break;
                if (cols + 1 > max_cols) break;
                if (line[i] == ' ') last_space = i;
                i += seq_len;
                cols += 1;
            }
            if (i >= line.len) {
                try out.append(gpa, line[start..line.len]);
                break;
            }
            if (last_space) |sp| {
                if (sp > start) {
                    try out.append(gpa, line[start..sp]);
                    start = sp + 1;
                    while (start < line.len and line[start] == ' ') start += 1;
                    if (start >= line.len) break;
                    continue;
                }
            }
            if (i == start) {
                // Guarantee progress on malformed byte
                i += 1;
            }
            try out.append(gpa, line[start..i]);
            start = i;
        }
    }
    return out;
}

const ComposerLayout = struct {
    lines: std.ArrayList([]const u8) = .empty,
    cur_row: usize = 0,
    cur_col: usize = 5, // 1-based ANSI column after "  ┃ "

    fn deinit(self: *ComposerLayout, gpa: std.mem.Allocator) void {
        self.lines.deinit(gpa);
    }
};

fn layoutComposerText(gpa: std.mem.Allocator, text: []const u8, cursor_raw: usize, content_width_raw: usize, prefix_cols: usize) !ComposerLayout {
    const content_width = @max(content_width_raw, 1);
    const cursor = @min(cursor_raw, text.len);
    var res: ComposerLayout = .{ .cur_col = prefix_cols + 1 };
    errdefer res.deinit(gpa);

    var line_start: usize = 0;
    var col: usize = 0;
    var i: usize = 0;
    var placed_cursor = false;

    while (i < text.len) {
        if (text[i] == '\n') {
            if (!placed_cursor and i == cursor) {
                res.cur_row = res.lines.items.len;
                res.cur_col = prefix_cols + col + 1;
                placed_cursor = true;
            }
            try res.lines.append(gpa, text[line_start..i]);
            i += 1;
            line_start = i;
            col = 0;
            continue;
        }
        if (col >= content_width) {
            try res.lines.append(gpa, text[line_start..i]);
            line_start = i;
            col = 0;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const step = if (i + seq_len <= text.len) seq_len else 1;
        if (!placed_cursor and cursor >= i and cursor < i + step) {
            res.cur_row = res.lines.items.len;
            res.cur_col = prefix_cols + col + 1;
            placed_cursor = true;
        }
        i += step;
        col += 1;
    }

    if (!placed_cursor) {
        if (col >= content_width and text.len > 0 and text[text.len - 1] != '\n') {
            try res.lines.append(gpa, text[line_start..text.len]);
            try res.lines.append(gpa, "");
            res.cur_row = res.lines.items.len - 1;
            res.cur_col = prefix_cols + 1;
            return res;
        }
        res.cur_row = res.lines.items.len;
        res.cur_col = prefix_cols + col + 1;
    }
    try res.lines.append(gpa, text[line_start..text.len]);
    return res;
}

fn printHeader(cli: *CliContext) void {
    const cols = termCols();
    const avail = if (cols > 4) cols - 4 else 16;
    const a_col = md.agentColor(cli.agent.name);

    const model = cli.agent.provider_config.model;
    const provider = cli.agent.provider_config.preset.asString();
    const model_fmt = "{s} ({s})";

    var plain_aw: Io.Writer.Allocating = .init(cli.gpa);
    defer plain_aw.deinit();
    plain_aw.writer.print("badger v0.1.0  ·  {s}  ·  " ++ model_fmt, .{
        cli.agent.name,
        model,
        provider,
    }) catch return;

    var out: Io.Writer.Allocating = .init(cli.gpa);
    defer out.deinit();
    out.writer.writeByte('\n') catch return;

    if (utf8DisplayCols(plain_aw.written()) <= avail) {
        out.writer.print(
            "  {s}{s}badger{s} {s}v0.1.0{s}  {s}·{s}  {s}{s}{s}  {s}·{s}  {s}" ++ model_fmt ++ "{s}\n",
            .{
                md.BOLD,         md.FG_HEADING, md.RESET,
                md.FG_DIM,       md.RESET,      md.FG_DIM,
                md.RESET,        a_col,         cli.agent.name,
                md.RESET,        md.FG_DIM,     md.RESET,
                md.FG_SECONDARY, model,         provider,
                md.RESET,
            },
        ) catch return;
    } else {
        var wrapped = wrapTextUtf8(cli.gpa, plain_aw.written(), avail) catch return;
        defer wrapped.deinit(cli.gpa);
        for (wrapped.items, 0..) |wl, idx| {
            if (idx == 0) {
                out.writer.print("  {s}{s}{s}{s}\n", .{ md.BOLD, md.FG_HEADING, wl, md.RESET }) catch return;
            } else {
                out.writer.print("  {s}{s}{s}\n", .{ md.FG_SECONDARY, wl, md.RESET }) catch return;
            }
        }
    }

    out.writer.print("  {s}", .{md.FG_DIM}) catch return;
    writeRule(&out.writer, avail) catch return;
    out.writer.print("{s}\n\n", .{md.RESET}) catch return;
    cli.writeStdout(out.written());
}

// Refresh between inputs so git is not invoked on every composer redraw.
fn refreshGitBranch(cli: *CliContext) void {
    const branch = readGitBranch(cli.gpa, cli.io, cli.hub.cwd);
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    if (cli.git_branch) |old| cli.gpa.free(old);
    cli.git_branch = branch;
}

fn readGitBranch(gpa: std.mem.Allocator, io: Io, cwd: []const u8) ?[]u8 {
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "git", "branch", "--show-current" },
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }

    const name = std.mem.trimEnd(u8, result.stdout, "\r\n");
    return sanitizeTerminalText(gpa, if (name.len > 0) name else "detached HEAD") catch null;
}

fn renderInlinePrompt(cli: *CliContext, text: []const u8, cursor: usize) void {
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    renderInlinePromptLocked(cli, text, cursor);
}

fn renderInlinePromptLocked(cli: *CliContext, text: []const u8, cursor: usize) void {
    renderInlinePromptAtSizeLocked(cli, text, cursor, termSize());
}

fn refreshInlinePromptOnResizeLocked(cli: *CliContext) bool {
    if (!cli.prompt_active or cli.picker_active or cli.approval_active.load(.acquire)) return false;
    const size = termSize();
    if (std.meta.eql(cli.prompt_size, size)) return false;
    renderInlinePromptAtSizeLocked(cli, cli.prompt_text, cli.prompt_cursor, size);
    return true;
}

fn renderInlinePromptAtSizeLocked(cli: *CliContext, text: []const u8, cursor: usize, size: TerminalSize) void {
    const cols = size.cols;
    const total_tokens = if (cli.working_input) cli.working_total_tokens else cli.agent.usage.total_tokens;
    const tok_str = formatTokens(cli.gpa, total_tokens);
    defer cli.gpa.free(tok_str);

    // Collect live peer status dots for the footer.
    var peer_aw: Io.Writer.Allocating = .init(cli.gpa);
    defer peer_aw.deinit();
    if (cli.hub.listPeers()) |peers_val| {
        var peers = peers_val;
        defer {
            for (peers.items) |*p| p.deinit(cli.gpa);
            peers.deinit(cli.gpa);
        }
        for (peers.items, 0..) |p, idx| {
            if (idx > 0) peer_aw.writer.writeAll("  ") catch {};
            const dot = switch (p.status) {
                .running => "●",
                .idle => "○",
                .done => "✓",
                .failed => "✗",
            };
            peer_aw.writer.print("{s} {s}", .{ dot, p.name }) catch {};
        }
    } else |_| {}

    const plugin_status = cli.hub.plugin_mgr.ui_host.formatStatusesAlloc(cli.gpa) catch null;
    defer if (plugin_status) |ps| cli.gpa.free(ps);

    const footer_base = if (cli.working_input) blk: {
        if (cli.queue_selected != null) {
            break :blk std.fmt.allocPrint(
                cli.gpa,
                "{s} · ↑/↓ select · Backspace/Del remove · Esc composer",
                .{tok_str},
            ) catch return;
        } else if (cli.queued_input.items.len > 0) {
            break :blk std.fmt.allocPrint(
                cli.gpa,
                "{s} · Enter queue · ↑/↓ edit queue · Esc cancel",
                .{tok_str},
            ) catch return;
        } else {
            break :blk std.fmt.allocPrint(
                cli.gpa,
                "{s} · Type to queue next message · Esc cancel",
                .{tok_str},
            ) catch return;
        }
    } else if (peer_aw.written().len > 0)
        std.fmt.allocPrint(
            cli.gpa,
            "{s} · {s} · Ctrl+J newline · Ctrl+V image · Ctrl+O details · /help",
            .{ tok_str, peer_aw.written() },
        ) catch return
    else
        std.fmt.allocPrint(
            cli.gpa,
            "{s} · {s} · Ctrl+J newline · Ctrl+V image · Ctrl+O details · /help",
            .{ cli.agent.provider_config.model, tok_str },
        ) catch return;
    defer cli.gpa.free(footer_base);

    var footer_aw: Io.Writer.Allocating = .init(cli.gpa);
    defer footer_aw.deinit();
    if (cli.git_branch) |branch| footer_aw.writer.print("⎇ {s} · ", .{branch}) catch return;
    footer_aw.writer.writeAll(footer_base) catch return;
    if (plugin_status) |ps| {
        if (ps.len > 0) footer_aw.writer.print(" · {s}", .{ps}) catch return;
    }
    const footer_raw = footer_aw.written();
    const max_footer = if (cols > 4) cols - 4 else 16;

    const a_col = md.agentColor(cli.agent.name);

    var menu: ComposerMenu = if (cli.working_input) .{} else buildComposerMenu(cli, text, cursor, cli.slash_menu_dismissed);
    defer menu.deinit(cli.gpa);

    var aw: Io.Writer.Allocating = .init(cli.gpa);
    defer aw.deinit();
    const redraw = cli.prompt_active;
    if (redraw) beginInlineRedraw(&aw.writer, promptRowsAboveCursor(cli)) catch return;
    const frame_start = aw.written().len;
    var card_rows: usize = 0;

    // Persistent plugin widgets (Tier 1) rendered above the composer when no autocomplete menu is open
    if (menu.items.items.len == 0) {
        if (cli.hub.plugin_mgr.ui_host.snapshotWidgetLines(cli.gpa)) |wlines| {
            defer {
                for (wlines) |l| cli.gpa.free(l);
                if (wlines.len > 0) cli.gpa.free(wlines);
            }
            const max_wline = if (cols > 6) cols - 6 else 16;
            for (wlines) |wl| {
                var wrapped = wrapTextUtf8(cli.gpa, wl, max_wline) catch continue;
                defer wrapped.deinit(cli.gpa);
                for (wrapped.items) |part| {
                    aw.writer.print("  {s}│{s} {s}{s}{s}\n", .{ md.FG_DIM, md.RESET, md.FG_SECONDARY, part, md.RESET }) catch {};
                    card_rows += 1;
                }
            }
        } else |_| {}

        if (cli.queued_input.items.len > 0) {
            card_rows += writeQueuedMessagesCard(cli.gpa, &aw.writer, cli.queued_input.items, cli.queue_selected, cols, size.rows) catch 0;
        }
    }

    const active_footer_raw = if (menu.items.items.len > 0)
        (if (menu.kind == .slash)
            "↑/↓ navigate · Tab complete · Enter run · Esc close"
        else
            "↑/↓ navigate · Tab/Enter insert · Esc close")
    else
        footer_raw;

    const rule_w = if (cols > 4) cols - 4 else 16;

    const top_rule_row = card_rows;
    if (cli.working_input) {
        writeWorkingRule(&aw.writer, rule_w, workingTicks(cli), cli.cancel_flag.load(.acquire)) catch return;
    } else {
        aw.writer.print("  {s}", .{md.FG_DIM}) catch return;
        writeRule(&aw.writer, rule_w) catch return;
        aw.writer.writeAll(md.RESET) catch return;
    }
    aw.writer.writeByte('\n') catch return;
    card_rows += 1;

    // Attached image chips (if any)
    if (cli.pending_images.items.len > 0) {
        var chip_aw: Io.Writer.Allocating = .init(cli.gpa);
        defer chip_aw.deinit();
        for (cli.pending_images.items, 0..) |img, idx| {
            if (idx > 0) chip_aw.writer.writeAll("  ") catch {};
            chip_aw.writer.print("[Image #{d}: {s}]", .{ idx + 1, img.label }) catch {};
        }
        var chip_lines = wrapTextUtf8(cli.gpa, chip_aw.written(), if (cols > 6) cols - 6 else 12) catch return;
        defer chip_lines.deinit(cli.gpa);
        for (chip_lines.items) |cl| {
            aw.writer.print("  {s}┃{s} {s}{s}{s}\n", .{ a_col, md.RESET, md.FG_ACCENT, cl, md.RESET }) catch return;
            card_rows += 1;
        }
    }

    // Prefix "  ┃ " occupies 4 display columns
    const content_w = if (cols > 4) cols - 4 else 1;
    var comp_layout = layoutComposerText(cli.gpa, text, cursor, content_w, 4) catch return;
    defer comp_layout.deinit(cli.gpa);

    for (comp_layout.lines.items) |cline| {
        aw.writer.print("  {s}┃{s} {s}{s}{s}\n", .{ a_col, md.RESET, md.FG_HEADING, cline, md.RESET }) catch return;
    }

    // Bottom full-width composer rule
    aw.writer.print("  {s}", .{md.FG_DIM}) catch {};
    writeRule(&aw.writer, rule_w) catch {};
    aw.writer.print("{s}\n", .{md.RESET}) catch {};

    const menu_rows = writeComposerMenuCard(cli.gpa, &aw.writer, &menu, cli.slash_menu_idx, cols) catch return;

    // Wrapped full-width footer
    var footer_lines = wrapTextUtf8(cli.gpa, active_footer_raw, max_footer) catch return;
    defer footer_lines.deinit(cli.gpa);
    for (footer_lines.items, 0..) |fl, fi| {
        if (fi + 1 < footer_lines.items.len) {
            aw.writer.print("  {s}{s}{s}\n", .{ md.FG_DIM, fl, md.RESET }) catch return;
        } else {
            aw.writer.print("  {s}{s}{s}", .{ md.FG_DIM, fl, md.RESET }) catch return;
        }
    }

    const last_text_row: usize = if (comp_layout.lines.items.len > 0) comp_layout.lines.items.len - 1 else 0;
    const footer_rows: usize = footer_lines.items.len;
    // Cursor is currently on the last footer line (which has no trailing '\n').
    // Count the bottom rule, autocomplete menu, and footer below the text.
    const up_rows = (last_text_row - comp_layout.cur_row) + 1 + menu_rows + footer_rows;
    const cur_col = @min(comp_layout.cur_col, cols);
    aw.writer.print("\x1b[{d}A\r\x1b[{d}G", .{ up_rows, cur_col }) catch return;

    if (redraw) aw.writer.writeAll(sync_update_end) catch return;
    // Keep an owned snapshot for bus events that repaint from another thread.
    const snapshot = if (text.len > 0) cli.gpa.dupe(u8, text) catch return else &.{};
    if (cli.prompt_text.len > 0) cli.gpa.free(cli.prompt_text);
    cli.prompt_text = snapshot;
    cli.prompt_cursor = cursor;
    cli.prompt_active = true;
    cli.prompt_cursor_row = card_rows + comp_layout.cur_row;
    recordRowWidths(cli.gpa, &cli.prompt_row_widths, aw.written()[frame_start..], cli.prompt_cursor_row, cur_col -| 1) catch
        cli.prompt_row_widths.clearRetainingCapacity();
    cli.working_rule_up = cli.prompt_cursor_row - top_rule_row;
    cli.prompt_size = size;
    CliContext.writeStdoutUnlocked(aw.written(), cli.io);
}

fn writeComposerMenuCard(gpa: std.mem.Allocator, w: *Io.Writer, menu: *const ComposerMenu, selected: usize, cols: usize) !usize {
    if (menu.items.items.len == 0) return 0;
    var rows: usize = 0;
    const sel = @min(selected, menu.items.items.len - 1);
    const max_vis: usize = 7;
    const vis_count: usize = @min(menu.items.items.len, max_vis);
    const win_start = if (sel >= vis_count) sel - vis_count + 1 else 0;
    const card_w = if (cols > 4) cols - 4 else 16;
    const inner_w = if (cols > 8) cols - 8 else 12;

    try w.print("  {s}", .{md.FG_ACCENT});
    try writeCardTopRule(w, menu.title, card_w);
    try w.print("{s}\n", .{md.RESET});
    rows += 1;

    for (menu.items.items[win_start .. win_start + vis_count], win_start..) |item, match_i| {
        const is_sel = (match_i == sel);
        const label_col: usize = if (menu.kind == .file) @min(@as(usize, 28), inner_w / 2) else @min(@as(usize, 14), inner_w / 2);
        const lbl_cols = utf8DisplayCols(item.label);
        const pad_len = if (lbl_cols < label_col) label_col - lbl_cols else 1;
        const desc_col_start = lbl_cols + pad_len;
        const desc_avail = if (inner_w > desc_col_start + 2) inner_w - desc_col_start - 2 else @max(inner_w / 2, 8);
        var desc_lines = wrapTextUtf8(gpa, item.desc, desc_avail) catch continue;
        defer desc_lines.deinit(gpa);

        const first_desc = if (desc_lines.items.len > 0) desc_lines.items[0] else "";
        if (is_sel) {
            try w.print("  {s}│{s} {s}{s}› {s}{s}", .{
                md.FG_ACCENT, md.RESET, md.BG_SURFACE, md.BOLD ++ md.FG_ACCENT, item.label, md.RESET,
            });
            try w.print("{s}", .{md.BG_SURFACE});
            var p: usize = 0;
            while (p < pad_len) : (p += 1) try w.writeByte(' ');
            try w.print("{s}{s} {s}\n", .{ md.FG_HEADING, first_desc, md.RESET });
        } else {
            try w.print("  {s}│{s}   {s}{s}{s}", .{ md.FG_ACCENT, md.RESET, md.FG_HEADING, item.label, md.RESET });
            var p: usize = 0;
            while (p < pad_len) : (p += 1) try w.writeByte(' ');
            try w.print("{s}{s}{s}\n", .{ md.FG_DIM, first_desc, md.RESET });
        }
        rows += 1;

        for (desc_lines.items[1..]) |cont| {
            try w.print("  {s}│{s}   ", .{ md.FG_ACCENT, md.RESET });
            var p: usize = 0;
            while (p < desc_col_start) : (p += 1) try w.writeByte(' ');
            const cont_col = if (is_sel) md.FG_HEADING else md.FG_DIM;
            try w.print("{s}{s}{s}\n", .{ cont_col, cont, md.RESET });
            rows += 1;
        }
    }
    try w.print("  {s}", .{md.FG_ACCENT});
    try writeCardBottomRule(w, card_w);
    try w.print("{s}\n", .{md.RESET});
    rows += 1;
    return rows;
}

fn clearInlinePrompt(cli: *CliContext) void {
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    clearInlinePromptLocked(cli);
}

// Terminals supporting synchronized updates present the full frame at once.
// Other terminals still receive the erase and redraw in the same write.
const sync_update_begin = "\x1b[?2026h";
const sync_update_end = "\x1b[?2026l";

fn beginInlineRedraw(w: *Io.Writer, cursor_row: usize) !void {
    var erase_buf: [32]u8 = undefined;
    try w.writeAll(sync_update_begin);
    try w.writeAll(inlinePromptErase(&erase_buf, cursor_row));
}

fn inlinePromptErase(buf: []u8, cursor_row: usize) []const u8 {
    // Clearing from column 2 stops tmux from saving the old prompt to scrollback when it starts at the top row.
    const erase = "\r\x1b[C\x1b[1K\x1b[J\r";
    if (cursor_row == 0) return erase;
    return std.fmt.bufPrint(buf, "\x1b[{d}A" ++ erase, .{cursor_row}) catch erase;
}

fn recordRowWidths(gpa: std.mem.Allocator, widths: *std.ArrayList(usize), frame: []const u8, cursor_row: usize, cursor_col: usize) !void {
    widths.clearRetainingCapacity();
    var rows = std.mem.splitScalar(u8, frame, '\n');
    while (widths.items.len < cursor_row) {
        const plain = try sanitizeTerminalText(gpa, rows.next() orelse break);
        defer gpa.free(plain);
        try widths.append(gpa, utf8DisplayCols(plain));
    }
    const cursor_row_text = try sanitizeTerminalText(gpa, rows.next() orelse "");
    defer gpa.free(cursor_row_text);
    // At the end of its row, the cursor wraps only if the last character does.
    const at_end = cursor_col >= utf8DisplayCols(cursor_row_text);
    try widths.append(gpa, if (at_end) cursor_col -| 1 else cursor_col);
}

/// Terminals rewrap rows on resize, so a row wider than `cols` now takes several.
fn reflowedRowsAboveCursor(widths: []const usize, cols: usize) usize {
    if (widths.len == 0) return 0;
    var rows = widths[widths.len - 1] / cols;
    for (widths[0 .. widths.len - 1]) |width| rows += @max(1, std.math.divCeil(usize, width, cols) catch 1);
    return rows;
}

fn promptRowsAboveCursor(cli: *const CliContext) usize {
    if (cli.prompt_row_widths.items.len == 0) return cli.prompt_cursor_row;
    return reflowedRowsAboveCursor(cli.prompt_row_widths.items, stdoutCols());
}

test "prompt erase follows rows rewrapped by a resize" {
    const gpa = std.testing.allocator;
    var widths: std.ArrayList(usize) = .empty;
    defer widths.deinit(gpa);
    try recordRowWidths(gpa, &widths, "\x1b[2m" ++ @as([98]u8, @splat('-')) ++ "\x1b[0m\n  ┃ draft\n", 1, 9);
    try std.testing.expectEqualSlices(usize, &.{ 98, 8 }, widths.items);
    try std.testing.expectEqual(@as(usize, 1), reflowedRowsAboveCursor(widths.items, 100));
    try std.testing.expectEqual(@as(usize, 2), reflowedRowsAboveCursor(widths.items, 50));
    try std.testing.expectEqual(@as(usize, 3), reflowedRowsAboveCursor(widths.items, 40));
    try std.testing.expectEqual(@as(usize, 1), reflowedRowsAboveCursor(widths.items, 200));

    // A draft ending exactly at the new right edge does not wrap, but a cursor inside it can.
    const draft = "  ┃ " ++ @as([46]u8, @splat('x')) ++ "\n";
    try recordRowWidths(gpa, &widths, draft, 0, 50);
    try std.testing.expectEqual(@as(usize, 0), reflowedRowsAboveCursor(widths.items, 50));
    try std.testing.expectEqual(@as(usize, 1), reflowedRowsAboveCursor(widths.items, 49));
    try recordRowWidths(gpa, &widths, draft, 0, 46);
    try std.testing.expectEqual(@as(usize, 1), reflowedRowsAboveCursor(widths.items, 46));
}

fn clearInlinePromptLocked(cli: *CliContext) void {
    if (!cli.prompt_active) return;
    var erase_buf: [32]u8 = undefined;
    CliContext.writeStdoutUnlocked(inlinePromptErase(&erase_buf, promptRowsAboveCursor(cli)), cli.io);
    cli.prompt_active = false;
    cli.prompt_cursor_row = 0;
}

fn clearInlinePromptAndPrintSubmitted(cli: *CliContext, text: []const u8) void {
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    clearInlinePromptLocked(cli);

    const a_col = md.agentColor(cli.agent.name);
    var aw: Io.Writer.Allocating = .init(cli.gpa);
    defer aw.deinit();

    writeSubmittedText(cli.gpa, &aw.writer, text, a_col, stdoutCols()) catch return;
    if (cli.pending_images.items.len > 0) {
        aw.writer.print("  {s}┃{s} {s}", .{ a_col, md.RESET, md.FG_ACCENT }) catch return;
        for (cli.pending_images.items, 0..) |img, idx| {
            if (idx > 0) aw.writer.writeAll("  ") catch return;
            aw.writer.print("[Image #{d}: {s}]", .{ idx + 1, img.label }) catch return;
        }
        aw.writer.print("{s}\n", .{md.RESET}) catch return;
    }
    aw.writer.writeByte('\n') catch return;
    CliContext.writeStdoutUnlocked(aw.written(), cli.io);
}

fn writeSubmittedText(gpa: std.mem.Allocator, w: *Io.Writer, text: []const u8, accent: []const u8, cols: usize) !void {
    var first_buf: [128]u8 = undefined;
    var continuation_buf: [128]u8 = undefined;
    const first = try std.fmt.bufPrint(&first_buf, "  {s}┃{s}{s} {s}you{s}{s}  {s}", .{
        accent, md.RESET, md.BG_SURFACE, md.FG_DIM, md.RESET, md.BG_SURFACE, md.FG_HEADING,
    });
    const continuation = try std.fmt.bufPrint(&continuation_buf, "  {s}┃{s}{s}      {s}", .{
        accent, md.RESET, md.BG_SURFACE, md.FG_HEADING,
    });
    const prefix_cols = 9; // gutter (3) + author/padding (6)
    var lines = std.mem.splitScalar(u8, text, '\n');
    var prefix = first;
    while (lines.next()) |line| {
        try md.writeWrappedLine(gpa, w, line, cols -| prefix_cols, 0, prefix, continuation);
        prefix = continuation;
    }
}

fn truncateUtf8Safe(s: []const u8, max_cols: usize) []const u8 {
    var col: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + seq_len > s.len) break;
        if (col + 1 > max_cols) break;
        i += seq_len;
        col += 1;
    }
    return s[0..i];
}

fn toolRequiresDefaultApproval(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, "bash") or
        std.mem.eql(u8, tool_name, "write_file") or
        std.mem.eql(u8, tool_name, "edit_file");
}

fn approvalDetail(gpa: std.mem.Allocator, tool_name: []const u8, args: ?[]const u8, reason: ?[]const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    if (args) |raw| {
        if (std.json.parseFromSlice(std.json.Value, gpa, raw, .{})) |parsed| {
            defer parsed.deinit();
            const key = if (std.mem.eql(u8, tool_name, "bash")) "command" else "path";
            const field = if (parsed.value == .object) parsed.value.object.get(key) else null;
            try writeApprovalDetail(&out.writer, if (field != null and field.? == .string) field.?.string else raw);
        } else |_| try writeApprovalDetail(&out.writer, raw);
    }
    if (reason) |why| {
        if (out.written().len > 0) try out.writer.writeAll("  |  ");
        try writeApprovalDetail(&out.writer, why);
    }
    if (out.written().len == 0) try out.writer.writeAll("Confirm tool execution");
    return out.toOwnedSlice();
}

fn writeApprovalDetail(w: *Io.Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...31, 127 => try w.print("\\x{X:0>2}", .{c}),
        else => try w.writeByte(c),
    };
}

fn approvalPageEnd(text: []const u8, start: usize, width: usize) usize {
    var end = @min(start + width, text.len);
    while (end < text.len and end > start and text[end] & 0xc0 == 0x80) end -= 1;
    return end;
}

test "approval details keep the full command, escape controls, and page at UTF-8 boundaries" {
    const gpa = std.testing.allocator;
    const detail = try approvalDetail(gpa, "bash", "{\"command\":\"echo é\\nnext\\u001b\"}", null);
    defer gpa.free(detail);
    try std.testing.expectEqualStrings("echo é\\nnext\\x1B", detail);
    try std.testing.expectEqual(@as(usize, 5), approvalPageEnd(detail, 0, 6));
}

fn onPreToolApprovalHook(ctx_ptr: ?*anyopaque, gpa: std.mem.Allocator, payload: hooks.HookPayload) hooks.Decision {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    if (!cli.is_tty or cli.json_mode) return .{ .allow = true };
    if (!cli.hub.plugin_mgr.isPluginEnabled("approvals") and !payload.ask_requested) return .{ .allow = true };

    const tool_name = payload.tool_name orelse return .{ .allow = true };
    // Keep cli.approvals_enabled in sync if toggled directly
    if (!cli.approvals_enabled and !payload.ask_requested) return .{ .allow = true };

    const cwd = if (cli.hub.cwd.len > 0) cli.hub.cwd else "";
    var eval = cli.approval_policy.evaluateWithIo(cli.io, tool_name, payload.tool_args, cwd, payload.ask_requested) catch {
        return .{ .allow = true };
    };
    defer eval.deinit(gpa);

    if (!eval.needs_prompt) return .{ .allow = true };

    const choice = promptApprovalCardTty(cli, tool_name, payload.tool_args, payload.ask_reason, &eval);
    switch (choice) {
        .approve_once => return .{ .allow = true },
        .approve_session => {
            switch (eval.allow_scope) {
                .workspace_edits => {
                    cli.approval_policy.allow_workspace_edits = true;
                    _ = persistPwdApprovals(cli, .{ .set_workspace_edits = true });
                },
                .command_prefix => |prefix| {
                    cli.approval_policy.addAllowedPrefix(prefix) catch {};
                    _ = persistPwdApprovals(cli, .{ .add_command = prefix });
                },
                .none => {},
            }
            return .{ .allow = true };
        },
        .deny => return .{
            .allow = false,
            .reason = gpa.dupe(u8, "denied by user") catch null,
        },
    }
}

const ApprovalChoice = enum {
    approve_once,
    approve_session,
    deny,
};

const approval_erase = "\r\x1b[J";
const approval_max_lines_per_page: usize = 8;

fn formatAllowScopeLabel(buf: []u8, scope: approvals.AllowScope, max_w: usize) []const u8 {
    return switch (scope) {
        .none => "",
        .workspace_edits => if (max_w >= 58) "[a] Always allow workspace edits" else "[a] Always allow edits",
        .command_prefix => |prefix| blk: {
            const clipped = truncateUtf8Safe(prefix, 24);
            if (max_w >= 58) {
                break :blk std.fmt.bufPrint(buf, "[a] Always allow \"{s}\"", .{clipped}) catch "[a] Always allow";
            }
            break :blk "[a] Always allow";
        },
    };
}

fn renderApprovalCard(
    cli: *CliContext,
    tool_name: []const u8,
    detail_lines: []const []const u8,
    card_w: usize,
    page: usize,
    page_count: usize,
    selected: u8,
    eval: *const approvals.Evaluation,
    redraw: bool,
) bool {
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    const show_composer = cli.working_input;
    const has_session_opt = (eval.allow_scope != .none);
    const accent = if (eval.risk == .dangerous) md.FG_RED else md.FG_WARN;

    const shell = std.mem.eql(u8, tool_name, "bash");
    const base_title = if (!shell) "Allow tool: " else if (card_w >= 24) "Run shell command?" else "Run command?";
    const tool_label = if (shell) "" else truncateUtf8Safe(tool_name, (card_w -| base_title.len) / 2);

    var header_aw: Io.Writer.Allocating = .init(cli.gpa);
    defer header_aw.deinit();
    header_aw.writer.writeAll(base_title) catch return false;
    header_aw.writer.writeAll(tool_label) catch return false;
    if (eval.warning) |w| {
        header_aw.writer.print("  [{s}]", .{w}) catch return false;
    }
    if (page_count > 1) {
        header_aw.writer.print("  {d}/{d}", .{ page + 1, page_count }) catch return false;
    }

    var allow_buf: [64]u8 = undefined;
    const allow_label = formatAllowScopeLabel(&allow_buf, eval.allow_scope, card_w);
    const approve = if (card_w >= 36) "[y] Approve once" else if (card_w >= 24) "[y] Allow" else "[y]";
    const deny = if (card_w >= 24) "[n] Deny" else "[n]";
    const page_keys = if (page_count <= 1) "" else if (card_w >= 44) "  [ / ] Page" else "  [/]";

    // Total rows = 1 (top border) + detail_lines.len + 1 (actions row) + 1 (bottom border)
    const frame_rows: usize = 3 + @max(detail_lines.len, 1);

    var aw: Io.Writer.Allocating = .init(cli.gpa);
    defer aw.deinit();
    aw.writer.print("\r  {s}{s}", .{ accent, md.BOLD }) catch return false;
    writeCardTopRule(&aw.writer, header_aw.written(), card_w) catch return false;
    aw.writer.print("{s}\n", .{md.RESET}) catch return false;

    if (detail_lines.len == 0) {
        aw.writer.print("  {s}│{s}\n", .{ accent, md.RESET }) catch return false;
    } else {
        for (detail_lines) |dl| {
            aw.writer.print("  {s}│{s} {s}{s}{s}\n", .{ accent, md.RESET, md.FG_TEXT, dl, md.RESET }) catch return false;
        }
    }

    const sel_approve = (selected == 0);
    const sel_session = (has_session_opt and selected == 1);
    const sel_deny = if (has_session_opt) (selected == 2) else (selected == 1);

    aw.writer.print("  {s}│{s} {s}{s}{s}", .{
        accent,
        md.RESET,
        if (sel_approve) md.BOLD ++ md.FG_ACCENT else md.FG_SECONDARY,
        approve,
        md.RESET,
    }) catch return false;
    if (has_session_opt) {
        aw.writer.print("  {s}{s}{s}", .{
            if (sel_session) md.BOLD ++ md.FG_GREEN else md.FG_SECONDARY,
            allow_label,
            md.RESET,
        }) catch return false;
    }
    aw.writer.print("  {s}{s}{s}{s}\n", .{
        if (sel_deny) md.BOLD ++ md.FG_RED else md.FG_SECONDARY,
        deny,
        md.RESET,
        page_keys,
    }) catch return false;

    aw.writer.print("  {s}", .{accent}) catch return false;
    writeCardBottomRule(&aw.writer, card_w) catch return false;
    aw.writer.writeAll(md.RESET) catch return false;
    if (show_composer) {
        aw.writer.writeByte('\n') catch return false;
    } else {
        aw.writer.print("\x1b[{d}F", .{frame_rows - 1}) catch return false;
    }

    const out = aw.toOwnedSlice() catch return false;
    defer if (!show_composer) cli.gpa.free(out);
    if (show_composer) {
        if (cli.approval_overlay) |old| cli.gpa.free(old);
        cli.approval_overlay = out;
    }
    cli.approval_frame_rows = frame_rows;

    const sync = redraw or show_composer;
    if (sync) CliContext.writeStdoutUnlocked(sync_update_begin, cli.io);
    defer if (sync) CliContext.writeStdoutUnlocked(sync_update_end, cli.io);
    if (redraw) {
        CliContext.writeStdoutUnlocked(approval_erase, cli.io);
    } else {
        if (show_composer) clearInlinePromptLocked(cli);
        cli.flushMarkdownLocked();
    }
    CliContext.writeStdoutUnlocked(out, cli.io);
    if (show_composer) drawComposerBelowModalLocked(cli, frame_rows);
    return true;
}

fn promptApprovalCardTty(
    cli: *CliContext,
    tool_name: []const u8,
    tool_args: ?[]const u8,
    reason: ?[]const u8,
    eval: *const approvals.Evaluation,
) ApprovalChoice {
    const nested = beginModalInput(cli);
    defer endModalInput(cli, nested);
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return .approve_once;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.posix.tcsetattr(fd, .FLUSH, raw) catch return .approve_once;
    defer std.posix.tcsetattr(fd, .FLUSH, orig_termios) catch {};

    const detail = approvalDetail(cli.gpa, tool_name, tool_args, reason) catch return .deny;
    defer cli.gpa.free(detail);

    const cols = termCols();
    const card_w = if (cols > 4) cols - 4 else 16;
    const content_w = if (cols > 6) cols - 6 else 14;
    var wrapped = wrapTextUtf8(cli.gpa, detail, content_w) catch return .deny;
    defer wrapped.deinit(cli.gpa);

    const total_lines = @max(wrapped.items.len, 1);
    const page_count = (total_lines + approval_max_lines_per_page - 1) / approval_max_lines_per_page;
    const has_session_opt = (eval.allow_scope != .none);
    const opt_count: u8 = if (has_session_opt) 3 else 2;

    var page: usize = 0;
    var selected: u8 = 0;
    const first_slice = wrapped.items[0..@min(wrapped.items.len, approval_max_lines_per_page)];
    if (!renderApprovalCard(cli, tool_name, first_slice, card_w, page, page_count, selected, eval, false)) return .deny;

    var byte_buf: [1]u8 = undefined;
    var r = Io.File.stdin().reader(cli.io, &byte_buf);

    var choice: ApprovalChoice = .deny;
    while (true) {
        const b = r.interface.takeByte() catch {
            choice = .deny;
            break;
        };
        const page_start = page * approval_max_lines_per_page;
        const page_end = @min(page_start + approval_max_lines_per_page, wrapped.items.len);
        switch (b) {
            '\r', '\n', ' ' => {
                if (selected == 0) {
                    choice = .approve_once;
                } else if (has_session_opt and selected == 1) {
                    choice = .approve_session;
                } else {
                    choice = .deny;
                }
                break;
            },
            'y', 'Y' => {
                choice = .approve_once;
                break;
            },
            'a', 'A' => {
                if (has_session_opt) {
                    choice = .approve_session;
                    break;
                }
            },
            'n', 'N', 3, 4 => {
                choice = .deny;
                break;
            },
            '\t', 'l', 'L' => {
                selected = (selected + 1) % opt_count;
                _ = renderApprovalCard(cli, tool_name, wrapped.items[page_start..page_end], card_w, page, page_count, selected, eval, true);
            },
            'h', 'H' => {
                selected = if (selected == 0) opt_count - 1 else selected - 1;
                _ = renderApprovalCard(cli, tool_name, wrapped.items[page_start..page_end], card_w, page, page_count, selected, eval, true);
            },
            '[', ']' => {
                page = if (b == '[') page -| 1 else @min(page + 1, page_count - 1);
                const ps = page * approval_max_lines_per_page;
                const pe = @min(ps + approval_max_lines_per_page, wrapped.items.len);
                _ = renderApprovalCard(cli, tool_name, wrapped.items[ps..pe], card_w, page, page_count, selected, eval, true);
            },
            27 => {
                // Escape sequence (Left/Right arrow) or bare Esc to deny
                var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
                const has_more = (std.posix.poll(&fds, 30) catch 0) > 0;
                if (!has_more) {
                    choice = .deny;
                    break;
                }
                const b1 = r.interface.takeByte() catch continue;
                if (b1 == '[') {
                    const b2 = r.interface.takeByte() catch continue;
                    if (b2 == 'C') {
                        selected = (selected + 1) % opt_count;
                        _ = renderApprovalCard(cli, tool_name, wrapped.items[page_start..page_end], card_w, page, page_count, selected, eval, true);
                    } else if (b2 == 'D') {
                        selected = if (selected == 0) opt_count - 1 else selected - 1;
                        _ = renderApprovalCard(cli, tool_name, wrapped.items[page_start..page_end], card_w, page, page_count, selected, eval, true);
                    }
                }
            },
            else => {},
        }
    }

    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    CliContext.writeStdoutUnlocked(approval_erase, cli.io);
    if (cli.approval_overlay) |frame| cli.gpa.free(frame);
    cli.approval_overlay = null;
    cli.tool_approval = (choice != .deny);

    return choice;
}

const SlashCmd = struct {
    name: []const u8,
    desc: []const u8,
};

const SLASH_COMMANDS = [_]SlashCmd{
    .{ .name = "/provider", .desc = "Hot-swap provider preset & endpoint" },
    .{ .name = "/model", .desc = "Hot-swap active model or Azure deployment" },
    .{ .name = "/login", .desc = "Configure & authenticate providers (OAuth / API key)" },
    .{ .name = "/approvals", .desc = "Toggle Accept/Deny tool approval cards" },
    .{ .name = "/agents", .desc = "List sibling peer processes on the bus" },
    .{ .name = "/plugins", .desc = "List or toggle built-in & external plugins" },
    .{ .name = "/skills", .desc = "List workspace, global, plugin, and built-in skills" },
    .{ .name = "/mcp", .desc = "Open the MCP server manager" },
    .{ .name = "/reload", .desc = "Hot-reload plugins and skills" },
    .{ .name = "/detail", .desc = "Show full output of recent tool calls" },
    .{ .name = "/status", .desc = "Show session, provider, usage & bus path" },
    .{ .name = "/new", .desc = "Start a new session and shut down current peers" },
    .{ .name = "/resume", .desc = "List or reopen saved sessions in this workspace" },
    .{ .name = "/compact", .desc = "Compact older conversation turns" },
    .{ .name = "/clear", .desc = "Clear conversation history" },
    .{ .name = "/help", .desc = "List all commands" },
    .{ .name = "/quit", .desc = "Shut down peers and exit" },
};

fn matchingSlashCommands(text: []const u8, dismissed: bool, out_buf: *[SLASH_COMMANDS.len]usize) []usize {
    if (dismissed or text.len == 0 or text[0] != '/') return out_buf[0..0];
    if (std.mem.indexOfScalar(u8, text, ' ') != null) return out_buf[0..0];
    var n: usize = 0;
    for (SLASH_COMMANDS, 0..) |cmd, idx| {
        if (cmd.name.len >= text.len and std.ascii.eqlIgnoreCase(cmd.name[0..text.len], text)) {
            out_buf[n] = idx;
            n += 1;
        }
    }
    return out_buf[0..n];
}

fn persistPwdApprovals(cli: *CliContext, upd: config.PwdApprovalUpdate) bool {
    const home = if (cli.env) |e| e.get("HOME") else null;
    config.updatePwdApprovals(cli.gpa, cli.io, home, cli.hub.cwd, upd) catch |err| {
        if (!cli.json_mode) {
            cli.printStdout("  {s}warning: could not save ~/.badger/approvals.json ({s}){s}\n", .{ md.FG_WARN, @errorName(err), md.RESET });
        }
        return false;
    };
    return true;
}

fn persistGlobalSettings(cli: *CliContext) void {
    const home = if (cli.env) |e| e.get("HOME") else null;
    config.saveGlobalConfig(
        cli.gpa,
        cli.io,
        home,
        cli.agent.provider_config,
        null,
        null,
    ) catch {};
}

fn applyModelHotSwap(cli: *CliContext, new_model: []const u8) !void {
    const dup = try cli.dupeCfg(new_model);
    if (cli.agent.provider_config.preset == .azure_foundry) {
        const home = if (cli.env) |e| e.get("HOME") else null;
        var user_cfg = config.loadUserConfig(cli.gpa, cli.io, home);
        defer user_cfg.deinit(cli.gpa);
        cli.agent.provider_config.api = user_cfg.deploymentApi(.azure_foundry, dup);
    }
    cli.agent.provider_config.model = dup;
    cli.hub.provider_config = cli.agent.provider_config;
    cli.hub.setPeerStatus(cli.agent.name, dup, .idle);
    persistGlobalSettings(cli);
    cli.printStdout("  {s}Model hot-swapped to{s} {s}{s}{s} {s}({s}){s}\n\n", .{
        md.FG_DIM, md.RESET, md.FG_HEADING, dup, md.RESET, md.FG_DIM, cli.agent.provider_config.preset.asString(), md.RESET,
    });
}

fn applyProviderHotSwap(
    cli: *CliContext,
    preset: types.ProviderPreset,
    url_arg: ?[]const u8,
    model_arg: ?[]const u8,
    key_arg: ?[]const u8,
) !void {
    const home = if (cli.env) |e| e.get("HOME") else null;
    var user_cfg = config.loadUserConfig(cli.gpa, cli.io, home);
    defer user_cfg.deinit(cli.gpa);
    const saved = user_cfg.getProviderConfig(preset);

    const resolved_url = url_arg orelse
        (if (saved) |sp| sp.base_url else null) orelse
        (if (cli.env) |e| preset.resolveBaseUrlFromEnv(e) else preset.defaultBaseUrl());
    if (resolved_url.len == 0) {
        if (cli.is_tty and !cli.json_mode) {
            try runProviderLoginFlow(cli, preset, false);
            return;
        }
        cli.printStdout(
            "  {s}Endpoint URL required for {s}. Run /login {s} or /provider {s} <endpoint_url> [model/deployment] [api_key]{s}\n\n",
            .{ md.FG_RED, preset.asString(), preset.asString(), preset.asString(), md.RESET },
        );
        return;
    }

    const resolved_model = model_arg orelse
        (if (saved) |sp| sp.model else null) orelse
        (if (cli.env) |e| preset.resolveModelFromEnv(e) else preset.defaultModel());
    const env_key = if (cli.env) |e| preset.resolveApiKeyFromEnv(e) else "";
    var loaded_cred: ?auth.LoadedCredential = null;
    defer if (loaded_cred) |*lc| lc.deinit(cli.gpa);
    const resolved_key: []const u8 = key_arg orelse blk: {
        if (env_key.len > 0) break :blk env_key;
        if (auth.loadApiKey(cli.gpa, cli.io, home, preset.asString())) |lc| {
            loaded_cred = lc;
            break :blk loaded_cred.?.key;
        }
        break :blk "";
    };

    const url_dup = try cli.dupeCfg(resolved_url);
    const model_dup = try cli.dupeCfg(resolved_model);
    const key_dup = try cli.dupeCfg(resolved_key);
    if (key_arg != null and key_dup.len > 0) {
        _ = auth.saveApiKey(cli.gpa, cli.io, home, preset.asString(), key_dup) catch {};
    }

    cli.agent.provider_config.preset = preset;
    cli.agent.provider_config.api = user_cfg.deploymentApi(preset, resolved_model);
    cli.agent.provider_config.base_url = url_dup;
    cli.agent.provider_config.model = model_dup;
    cli.agent.provider_config.api_key = key_dup;
    if (preset == .azure_foundry) {
        const resolved_ver = (if (cli.env) |e| e.get("AZURE_OPENAI_API_VERSION") else null) orelse
            (if (saved) |sp| sp.api_version else null);
        cli.agent.provider_config.api_version = if (resolved_ver) |v| try cli.dupeCfg(v) else null;
    } else {
        cli.agent.provider_config.api_version = null;
    }

    cli.hub.provider_config = cli.agent.provider_config;
    cli.hub.setPeerStatus(cli.agent.name, model_dup, .idle);
    persistGlobalSettings(cli);

    const key_note = if (key_dup.len > 0 or preset == .ollama) "key ok" else "no key — run /login";
    cli.printStdout("  {s}Provider hot-swapped:{s} {s}{s}{s} · {s} · {s} {s}({s}){s}\n\n", .{
        md.FG_DIM, md.RESET, md.FG_HEADING, preset.asString(), md.RESET, model_dup, url_dup, md.FG_DIM, key_note, md.RESET,
    });
}

const PickerItem = struct {
    label: []const u8,
    detail: []const u8,
    active: bool = false,
};

const picker_max_visible_rows = 10;

fn pickerFirstVisible(item_count: usize, selected: usize) usize {
    const visible_count = @min(item_count, picker_max_visible_rows);
    return @min(selected -| (visible_count / 2), item_count - visible_count);
}

fn renderPickerCard(cli: *CliContext, title: []const u8, items: []const PickerItem, selected: usize, prev_up_rows: usize, redraw: bool) usize {
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);

    const cols = termCols();
    const card_w = if (cols > 4) cols - 4 else 16;
    const inner_w = if (cols > 8) cols - 8 else 12;

    const visible_count = @min(items.len, picker_max_visible_rows);
    const first = pickerFirstVisible(items.len, selected);
    var aw: Io.Writer.Allocating = .init(cli.gpa);
    defer aw.deinit();
    if (redraw) beginInlineRedraw(&aw.writer, prev_up_rows) catch return prev_up_rows;

    aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
    writeCardTopRule(&aw.writer, title, card_w) catch {};
    aw.writer.print("{s}\n", .{md.RESET}) catch {};
    var body_rows: usize = 1;

    for (items[first..][0..visible_count], first..) |item, idx| {
        const is_sel = (idx == selected);
        const dot = if (item.active) "●" else " ";
        const label_col: usize = @min(@as(usize, 16), inner_w / 2);
        const lbl_cols = utf8DisplayCols(item.label);
        const pad_len = if (lbl_cols < label_col) label_col - lbl_cols else 1;
        const detail_offset = 2 + lbl_cols + pad_len; // dot + space + label + pad
        const detail_avail = if (inner_w > detail_offset + 2) inner_w - detail_offset - 2 else @max(inner_w / 2, 8);
        var det_lines = wrapTextUtf8(cli.gpa, item.detail, detail_avail) catch continue;
        defer det_lines.deinit(cli.gpa);

        const first_det = if (det_lines.items.len > 0) det_lines.items[0] else "";
        if (is_sel) {
            aw.writer.print("  {s}│{s} {s}{s}› {s} {s}{s}", .{
                md.FG_ACCENT, md.RESET, md.BG_SURFACE, md.BOLD ++ md.FG_ACCENT, dot, item.label, md.RESET,
            }) catch {};
            aw.writer.print("{s}", .{md.BG_SURFACE}) catch {};
            var p: usize = 0;
            while (p < pad_len) : (p += 1) aw.writer.writeByte(' ') catch {};
            aw.writer.print("{s}{s} {s}\n", .{ md.FG_HEADING, first_det, md.RESET }) catch {};
        } else {
            const dot_col = if (item.active) md.FG_ACCENT else md.FG_DIM;
            aw.writer.print("  {s}│{s}   {s}{s}{s} {s}{s}{s}", .{
                md.FG_ACCENT, md.RESET, dot_col, dot, md.RESET, md.FG_HEADING, item.label, md.RESET,
            }) catch {};
            var p: usize = 0;
            while (p < pad_len) : (p += 1) aw.writer.writeByte(' ') catch {};
            aw.writer.print("{s}{s}{s}\n", .{ md.FG_DIM, first_det, md.RESET }) catch {};
        }
        body_rows += 1;

        for (det_lines.items[1..]) |cont| {
            aw.writer.print("  {s}│{s}   ", .{ md.FG_ACCENT, md.RESET }) catch {};
            var p: usize = 0;
            while (p < detail_offset) : (p += 1) aw.writer.writeByte(' ') catch {};
            const cont_col = if (is_sel) md.FG_HEADING else md.FG_DIM;
            aw.writer.print("{s}{s}{s}\n", .{ cont_col, cont, md.RESET }) catch {};
            body_rows += 1;
        }
    }

    aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
    writeCardBottomRule(&aw.writer, card_w) catch {};
    aw.writer.print("{s}\n", .{md.RESET}) catch {};
    body_rows += 1;

    aw.writer.print(
        "  {s}┃{s} {s}↑/↓ to choose · Enter to switch · Esc to cancel{s}\n" ++
            "  {s}{s} · {s}",
        .{
            md.FG_ACCENT,                                md.RESET,
            md.FG_DIM,                                   md.RESET,
            md.FG_DIM,                                   cli.agent.name,
            cli.agent.provider_config.preset.asString(),
        },
    ) catch return body_rows + 1;
    if (items.len > visible_count) aw.writer.print(" · {d}/{d}", .{ selected + 1, items.len }) catch return body_rows + 1;
    aw.writer.writeAll(md.RESET) catch return body_rows + 1;
    if (redraw) aw.writer.writeAll(sync_update_end) catch return body_rows + 1;

    CliContext.writeStdoutUnlocked(aw.written(), cli.io);
    // Cursor sits on footer line (1 line below the instructions line, so total up_rows = body_rows + 1)
    return body_rows + 1;
}

fn promptPickerCardTty(cli: *CliContext, title: []const u8, items: []const PickerItem, initial_idx: usize) ?usize {
    if (items.len == 0) return null;
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return null;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.posix.tcsetattr(fd, .FLUSH, raw) catch return null;
    defer std.posix.tcsetattr(fd, .FLUSH, orig_termios) catch {};

    cli.out_mutex.lockUncancelable(cli.io);
    cli.picker_active = true;
    cli.out_mutex.unlock(cli.io);
    defer cli.flushPendingEvents();

    var selected: usize = @min(initial_idx, items.len - 1);
    var drawn_up_rows = renderPickerCard(cli, title, items, selected, 0, false);

    var byte_buf: [1]u8 = undefined;
    var r = Io.File.stdin().reader(cli.io, &byte_buf);

    var chosen: ?usize = null;
    while (true) {
        const b = r.interface.takeByte() catch break;
        switch (b) {
            '\r', '\n' => {
                chosen = selected;
                break;
            },
            'q', 'Q', 3, 4 => {
                chosen = null;
                break;
            },
            'j', 'J', '\t' => {
                selected = (selected + 1) % items.len;
                drawn_up_rows = renderPickerCard(cli, title, items, selected, drawn_up_rows, true);
            },
            'k', 'K' => {
                selected = if (selected == 0) items.len - 1 else selected - 1;
                drawn_up_rows = renderPickerCard(cli, title, items, selected, drawn_up_rows, true);
            },
            27 => {
                var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
                const has_more = (std.posix.poll(&fds, 25) catch 0) > 0;
                if (!has_more) {
                    chosen = null;
                    break;
                }
                const b1 = r.interface.takeByte() catch continue;
                if (b1 == '[') {
                    const b2 = r.interface.takeByte() catch continue;
                    if (b2 == 'A') {
                        selected = if (selected == 0) items.len - 1 else selected - 1;
                        drawn_up_rows = renderPickerCard(cli, title, items, selected, drawn_up_rows, true);
                    } else if (b2 == 'B') {
                        selected = (selected + 1) % items.len;
                        drawn_up_rows = renderPickerCard(cli, title, items, selected, drawn_up_rows, true);
                    }
                }
            },
            else => {},
        }
    }

    // Clear the picker card + composer cleanly
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    cli.picker_active = false;
    var seq_buf: [32]u8 = undefined;
    const seq = std.fmt.bufPrint(&seq_buf, "\x1b[{d}A\r\x1b[J", .{drawn_up_rows}) catch "\r\x1b[J";
    CliContext.writeStdoutUnlocked(seq, cli.io);

    return chosen;
}

const McpScope = enum { session, project, global };

fn mcpConfigPath(cli: *CliContext, scope: McpScope) ![]u8 {
    if (scope == .global) {
        if (cli.env) |env| {
            if (env.get("HOME")) |home| return std.fmt.allocPrint(cli.gpa, "{s}/.badger/config.json", .{home});
        }
    }
    return cli.gpa.dupe(u8, ".badger/config.json");
}

fn connectMcpServer(
    cli: *CliContext,
    name: []const u8,
    transport: mcp.ServerTransport,
    target: []const u8,
    args: []const []const u8,
    auth_header: ?[]const u8,
    scope: McpScope,
) !void {
    const srv_cfg: mcp.ServerConfig = blk: {
        var cfg: mcp.ServerConfig = .{ .name = try cli.gpa.dupe(u8, name), .transport = transport };
        errdefer cfg.deinit(cli.gpa);
        if (transport == .http) {
            cfg.url = try cli.gpa.dupe(u8, target);
            cfg.auth_header = if (auth_header) |value| try cli.gpa.dupe(u8, value) else null;
        } else {
            cfg.command = try cli.gpa.dupe(u8, target);
            if (args.len > 0) {
                const owned = try cli.gpa.alloc([]u8, args.len);
                var filled: usize = 0;
                errdefer {
                    for (owned[0..filled]) |arg| cli.gpa.free(arg);
                    cli.gpa.free(owned);
                }
                for (args, 0..) |arg, i| {
                    owned[i] = try cli.gpa.dupe(u8, arg);
                    filled += 1;
                }
                cfg.args = owned;
            }
        }
        break :blk cfg;
    };

    _ = cli.hub.mcp_mgr.removeServerByName(name);
    cli.hub.mcp_mgr.addAndConnect(srv_cfg) catch |err| {
        cli.printStdout("  {s}Failed to connect MCP server '{s}': {s}{s}\n\n", .{ md.FG_RED, name, @errorName(err), md.RESET });
        return;
    };

    var saved_label: []const u8 = "session-only";
    const path = if (scope != .session) try mcpConfigPath(cli, scope) else null;
    defer if (path) |p| cli.gpa.free(p);
    if (path) |p| {
        if (config.upsertMcpServerInConfig(
            cli.gpa,
            cli.io,
            p,
            name,
            if (transport == .http) target else null,
            if (transport == .http) auth_header else null,
            if (transport == .stdio) target else null,
            args,
        )) |_| {
            saved_label = p;
        } else |err| {
            cli.printStderr("  {s}Connected '{s}' but failed to save to {s}: {s}{s}\n", .{ md.FG_RED, name, p, @errorName(err), md.RESET });
            saved_label = "session-only (save failed)";
        }
    }
    cli.printStdout("  {s}Connected MCP server '{s}' ({s}, saved: {s}).{s}\n\n", .{
        md.FG_DIM, name, @tagName(transport), saved_label, md.RESET,
    });
}

fn removeMcpServer(cli: *CliContext, name: []const u8, scope: McpScope) !void {
    const disconnected = cli.hub.mcp_mgr.removeServerByName(name);
    var removed_from_cfg = false;
    if (scope != .session) {
        const path = try mcpConfigPath(cli, scope);
        defer cli.gpa.free(path);
        removed_from_cfg = config.removeMcpServerFromConfig(cli.gpa, cli.io, path, name) catch false;
    }
    if (disconnected or removed_from_cfg) {
        cli.printStdout("  {s}Removed MCP server '{s}'.{s}\n\n", .{ md.FG_DIM, name, md.RESET });
    } else {
        cli.printStdout("  {s}MCP server '{s}' not found.{s}\n\n", .{ md.FG_RED, name, md.RESET });
    }
}

fn printMcpServers(cli: *CliContext) void {
    if (cli.hub.mcp_mgr.servers.items.len == 0) {
        cli.printStdout("  {s}(no MCP servers connected){s}\n\n", .{ md.FG_DIM, md.RESET });
        return;
    }
    cli.printStdout("  {s}MCP Servers ({d}):{s}\n", .{ md.FG_SECONDARY, cli.hub.mcp_mgr.servers.items.len, md.RESET });
    for (cli.hub.mcp_mgr.servers.items) |srv| {
        cli.printStdout("    {s}{s}{s} {s}({s}){s}\n", .{
            md.FG_LINK, srv.config.name, md.RESET, md.FG_DIM, @tagName(srv.config.transport), md.RESET,
        });
    }
    if (cli.hub.mcp_mgr.tools.items.len > 0) {
        cli.printStdout("  {s}Tools ({d}):{s}\n", .{ md.FG_SECONDARY, cli.hub.mcp_mgr.tools.items.len, md.RESET });
        for (cli.hub.mcp_mgr.tools.items) |t| {
            const tn = sanitizeTerminalAlloc(cli.gpa, t.exposed_name) catch continue;
            defer cli.gpa.free(tn);
            const td = sanitizeTerminalAlloc(cli.gpa, t.description) catch continue;
            defer cli.gpa.free(td);
            cli.printStdout("    {s}{s}{s} {s}— {s}{s}\n", .{ md.FG_HEADING, tn, md.RESET, md.FG_DIM, td, md.RESET });
        }
    }
    if (cli.hub.mcp_mgr.resources.items.len > 0) {
        cli.printStdout("  {s}Resources ({d}):{s}\n", .{ md.FG_SECONDARY, cli.hub.mcp_mgr.resources.items.len, md.RESET });
        for (cli.hub.mcp_mgr.resources.items) |r| {
            const rs = sanitizeTerminalAlloc(cli.gpa, r.server_name) catch continue;
            defer cli.gpa.free(rs);
            const ru = sanitizeTerminalAlloc(cli.gpa, r.uri) catch continue;
            defer cli.gpa.free(ru);
            const rd = sanitizeTerminalAlloc(cli.gpa, if (r.description.len > 0) r.description else r.name) catch continue;
            defer cli.gpa.free(rd);
            cli.printStdout("    {s}@mcp:{s}:{s}{s} {s}— {s}{s}\n", .{
                md.FG_LINK, rs, ru, md.RESET, md.FG_DIM, rd, md.RESET,
            });
        }
    }
    if (cli.hub.mcp_mgr.prompts.items.len > 0) {
        cli.printStdout("  {s}Prompts ({d}):{s}\n", .{ md.FG_SECONDARY, cli.hub.mcp_mgr.prompts.items.len, md.RESET });
        for (cli.hub.mcp_mgr.prompts.items) |p| {
            const ps = sanitizeTerminalAlloc(cli.gpa, p.server_name) catch continue;
            defer cli.gpa.free(ps);
            const pn = sanitizeTerminalAlloc(cli.gpa, p.name) catch continue;
            defer cli.gpa.free(pn);
            const pd = sanitizeTerminalAlloc(cli.gpa, p.description) catch continue;
            defer cli.gpa.free(pd);
            cli.printStdout("    {s}/mcp:{s}:{s}{s} {s}— {s}{s}\n", .{
                md.FG_LINK, ps, pn, md.RESET, md.FG_DIM, pd, md.RESET,
            });
        }
    }
    cli.writeStdout("\n");
}

fn runMcpMenu(cli: *CliContext) !void {
    const items = [_]PickerItem{
        .{ .label = "Add server", .detail = "Set up an HTTP or stdio server" },
        .{ .label = "List connections", .detail = "Show servers, tools, resources, and prompts" },
        .{ .label = "Disconnect server", .detail = "Remove a connection for this session only" },
    };
    switch (promptPickerCardTty(cli, "MCP — manage servers", &items, 0) orelse return) {
        0 => try runMcpAddWizard(cli),
        1 => printMcpServers(cli),
        2 => try runMcpDisconnectPicker(cli),
        else => unreachable,
    }
}

fn promptMcpField(cli: *CliContext, title: []const u8, placeholder: []const u8, secret: bool, hint: []const u8) ?[]u8 {
    cli.out_mutex.lockUncancelable(cli.io);
    cli.picker_active = true;
    cli.out_mutex.unlock(cli.io);
    defer {
        cli.out_mutex.lockUncancelable(cli.io);
        cli.picker_active = false;
        cli.out_mutex.unlock(cli.io);
        cli.flushPendingEvents();
    }
    return promptInputCardTty(cli, title, placeholder, "", secret, hint);
}

fn runMcpAddWizard(cli: *CliContext) !void {
    const transports = [_]PickerItem{
        .{ .label = "HTTP", .detail = "Connect to an MCP endpoint" },
        .{ .label = "Stdio", .detail = "Launch a local executable" },
    };
    const transport: mcp.ServerTransport = if ((promptPickerCardTty(cli, "MCP — transport", &transports, 0) orelse return) == 0) .http else .stdio;
    const raw_name = promptMcpField(cli, "MCP — server name", "e.g. my-server", false, "Letters, digits, hyphen or underscore · Esc to cancel") orelse return;
    defer cli.gpa.free(raw_name);
    const name = std.mem.trim(u8, raw_name, " ");
    for (cli.hub.mcp_mgr.servers.items) |server| {
        if (std.mem.eql(u8, server.config.name, name)) {
            cli.printStdout("  A server with that name is already connected.\n\n", .{});
            return;
        }
    }
    if (name.len == 0 or std.mem.indexOfNone(u8, name, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_") != null) {
        cli.printStdout("  Use a non-empty MCP name with letters, digits, hyphens or underscores.\n\n", .{});
        return;
    }

    const raw_target = (if (transport == .http)
        promptMcpField(cli, "MCP — endpoint URL", "https://example.com/mcp", false, "Enter to continue · Esc to cancel")
    else
        promptMcpField(cli, "MCP — executable", "e.g. python3 or /path/to/executable", false, "Enter just the executable; arguments come next · Esc to cancel")) orelse return;
    defer cli.gpa.free(raw_target);
    const target = std.mem.trim(u8, raw_target, " ");
    var args: std.ArrayList([]u8) = .empty;
    defer {
        for (args.items) |arg| cli.gpa.free(arg);
        args.deinit(cli.gpa);
    }
    var raw_auth: ?[]u8 = null;
    defer if (raw_auth) |value| cli.gpa.free(value);
    var auth_header: ?[]const u8 = null;
    if (transport == .http) {
        const url = std.Uri.parse(target) catch null;
        if ((!std.mem.startsWith(u8, target, "http://") and !std.mem.startsWith(u8, target, "https://")) or
            url == null or url.?.host == null or url.?.host.?.isEmpty() or std.mem.indexOfScalar(u8, target, ' ') != null)
        {
            cli.printStdout("  Enter a valid http:// or https:// MCP endpoint URL.\n\n", .{});
            return;
        }
        const value = promptMcpField(cli, "MCP — Authorization (optional)", "e.g. Bearer <token>", true, "Enter on an empty field to skip · Esc to cancel") orelse return;
        raw_auth = value;
        const trimmed = std.mem.trim(u8, value, " ");
        if (trimmed.len > 0) auth_header = trimmed;
    } else {
        if (target.len == 0) {
            cli.printStdout("  The MCP executable cannot be empty.\n\n", .{});
            return;
        }
        while (true) {
            const arg = promptMcpField(cli, "MCP — next argument (optional)", "One argument, no shell quoting needed", false, "Enter on an empty field to finish · Esc to cancel") orelse return;
            if (arg.len == 0) {
                cli.gpa.free(arg);
                break;
            }
            errdefer cli.gpa.free(arg);
            try args.append(cli.gpa, arg);
        }
    }

    const scopes = [_]McpScope{ .session, .project, .global };
    const items = [_]PickerItem{
        .{ .label = "Connect for this session", .detail = "Do not write to disk" },
        .{ .label = "Connect and write project config", .detail = "Load at startup in this project" },
        .{ .label = "Connect and write global config", .detail = "Load at startup in all projects" },
    };
    const title = if (auth_header != null) "MCP — saving writes Authorization in plaintext" else "MCP — connect server";
    const scope = scopes[promptPickerCardTty(cli, title, &items, 0) orelse return];
    try connectMcpServer(cli, name, transport, target, args.items, auth_header, scope);
}

fn runMcpDisconnectPicker(cli: *CliContext) !void {
    const servers = cli.hub.mcp_mgr.servers.items;
    if (servers.len == 0) {
        printMcpServers(cli);
        return;
    }
    var arena = std.heap.ArenaAllocator.init(cli.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const items = try alloc.alloc(PickerItem, servers.len);
    for (servers, items) |server, *item| {
        item.* = .{ .label = try sanitizeTerminalAlloc(alloc, server.config.name), .detail = @tagName(server.config.transport) };
    }
    const sel = promptPickerCardTty(cli, "MCP — disconnect for this session", items, 0) orelse return;
    const name = try alloc.dupe(u8, servers[sel].config.name);
    try removeMcpServer(cli, name, .session);
}

fn runResumeCommand(cli: *CliContext, requested_id: []const u8) !void {
    var list = try session.listSessions(cli.gpa, cli.io);
    defer {
        for (list.items) |*entry| entry.deinit(cli.gpa);
        list.deinit(cli.gpa);
    }

    const sid = if (requested_id.len > 0) find: {
        for (list.items) |entry| {
            if (std.mem.eql(u8, entry.id, requested_id)) break :find entry.id;
        }
        cli.printStderr("  No saved session with that ID. Run /resume to list sessions.\n\n", .{});
        return;
    } else choose: {
        if (list.items.len == 0) {
            cli.printStdout("  No saved sessions in this workspace.\n\n", .{});
            return;
        }

        var arena = std.heap.ArenaAllocator.init(cli.gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        const items = try alloc.alloc(PickerItem, list.items.len);
        for (list.items, items) |entry, *item| {
            const current = std.mem.eql(u8, cli.hub.session_id, entry.id);
            item.* = .{
                .label = try sanitizeTerminalAlloc(alloc, entry.id),
                .detail = try std.fmt.allocPrint(alloc, "{d} room, {d} main msgs{s}", .{
                    entry.room_count, entry.message_count,
                    if (current) " · current" else "",
                }),
                .active = current,
            };
        }
        if (!cli.is_tty or cli.json_mode) {
            for (items) |item| cli.printStdout("  {s}  ({s})\n", .{ item.label, item.detail });
            cli.printStdout("\n  Use /resume <id> to reopen a session.\n\n", .{});
            return;
        }

        const selected = promptPickerCardTty(cli, "Resume saved session", items, 0) orelse return;
        break :choose list.items[selected].id;
    };

    if (std.mem.eql(u8, cli.hub.session_id, sid)) {
        cli.printStdout("  That session is already open in this pane.\n\n", .{});
        return;
    }
    const label = try sanitizeTerminalAlloc(cli.gpa, sid);
    defer cli.gpa.free(label);
    try resumeSession(cli, sid);
    cli.printStdout("  Resumed session: {s}\n\n", .{label});
}

const ALL_PROVIDER_PRESETS = [_]types.ProviderPreset{
    .openrouter,
    .opencode_go,
    .azure_foundry,
    .openai,
    .ollama,
    .custom,
};

fn providerHasKey(cli: *CliContext, home: ?[]const u8, preset: types.ProviderPreset) bool {
    if (cli.agent.provider_config.preset == preset and cli.agent.provider_config.api_key.len > 0) return true;
    if (cli.env) |e| {
        if (preset.resolveApiKeyFromEnv(e).len > 0) return true;
    }
    if (auth.loadApiKey(cli.gpa, cli.io, home, preset.asString())) |lc_val| {
        var lc = lc_val;
        lc.deinit(cli.gpa);
        return true;
    }
    return false;
}

fn providerResolvedUrl(cli: *CliContext, user_cfg: *const config.UserConfig, preset: types.ProviderPreset) []const u8 {
    if (user_cfg.getProviderConfig(preset)) |sp| {
        if (sp.base_url) |u| if (u.len > 0) return u;
    }
    if (cli.agent.provider_config.preset == preset and cli.agent.provider_config.base_url.len > 0) {
        return cli.agent.provider_config.base_url;
    }
    if (cli.env) |e| {
        const u = preset.resolveBaseUrlFromEnv(e);
        if (u.len > 0) return u;
    }
    return preset.defaultBaseUrl();
}

fn providerResolvedModel(cli: *CliContext, user_cfg: *const config.UserConfig, preset: types.ProviderPreset) []const u8 {
    if (user_cfg.getProviderConfig(preset)) |sp| {
        if (sp.model) |m| if (m.len > 0) return m;
    }
    if (cli.agent.provider_config.preset == preset and cli.agent.provider_config.model.len > 0) {
        return cli.agent.provider_config.model;
    }
    if (cli.env) |e| return preset.resolveModelFromEnv(e);
    return preset.defaultModel();
}

fn formatProviderStatusAlloc(
    cli: *CliContext,
    user_cfg: *const config.UserConfig,
    home: ?[]const u8,
    preset: types.ProviderPreset,
) ![]u8 {
    const has_key = providerHasKey(cli, home, preset);
    const url = providerResolvedUrl(cli, user_cfg, preset);
    const model = providerResolvedModel(cli, user_cfg, preset);

    return switch (preset) {
        .openrouter => if (has_key)
            cli.gpa.dupe(u8, "connected · OAuth PKCE / API key")
        else
            cli.gpa.dupe(u8, "not logged in · OAuth PKCE"),
        .opencode_go => if (has_key)
            cli.gpa.dupe(u8, "connected · API key")
        else
            cli.gpa.dupe(u8, "not logged in · API key"),
        .openai => if (has_key)
            cli.gpa.dupe(u8, "connected · API key")
        else
            cli.gpa.dupe(u8, "not logged in · API key"),
        .azure_foundry => blk: {
            if (url.len > 0 and has_key) {
                break :blk std.fmt.allocPrint(cli.gpa, "connected · {s} · {s}", .{ model, url });
            }
            if (url.len > 0 or has_key) {
                break :blk cli.gpa.dupe(u8, "incomplete · needs endpoint, deployment, key");
            }
            break :blk cli.gpa.dupe(u8, "not configured · endpoint, deployment, version, key");
        },
        .ollama => std.fmt.allocPrint(cli.gpa, "local · {s} · {s}", .{ model, url }),
        .custom => blk: {
            const saved = user_cfg.getProviderConfig(.custom);
            const has_saved_url = (saved != null and saved.?.base_url != null and saved.?.base_url.?.len > 0);
            if (has_key and has_saved_url) {
                break :blk std.fmt.allocPrint(cli.gpa, "connected · {s} · {s}", .{ model, url });
            }
            if (has_key) {
                break :blk std.fmt.allocPrint(cli.gpa, "connected · {s}", .{url});
            }
            break :blk cli.gpa.dupe(u8, "not configured · base URL, model, API key");
        },
    };
}

fn promptInputCardTty(
    cli: *CliContext,
    title: []const u8,
    placeholder: []const u8,
    initial_value: []const u8,
    secret: bool,
    hint: []const u8,
) ?[]u8 {
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return null;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.posix.tcsetattr(fd, .FLUSH, raw) catch return null;
    defer std.posix.tcsetattr(fd, .FLUSH, orig_termios) catch {};

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(cli.gpa);
    if (initial_value.len > 0) {
        text.appendSlice(cli.gpa, initial_value) catch return null;
    }

    var cancelled = false;
    var drawn_rows: usize = 0;
    var in_paste = false;

    while (true) {
        const cols = termCols();
        const card_w = if (cols > 4) cols - 4 else 16;
        const max_w = if (cols > 8) cols - 8 else 12;

        cli.out_mutex.lockUncancelable(cli.io);
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        const redraw = drawn_rows > 0;
        if (redraw) beginInlineRedraw(&aw.writer, drawn_rows) catch {};
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardTopRule(&aw.writer, title, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        var rows: usize = 1;

        if (text.items.len == 0) {
            if (wrapTextUtf8(cli.gpa, placeholder, max_w)) |plines_val| {
                var plines = plines_val;
                defer plines.deinit(cli.gpa);
                for (plines.items, 0..) |pl, pi| {
                    if (pi == 0) {
                        aw.writer.print("  {s}│{s} █{s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_DIM, pl, md.RESET }) catch {};
                    } else {
                        aw.writer.print("  {s}│{s}  {s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_DIM, pl, md.RESET }) catch {};
                    }
                    rows += 1;
                }
            } else |_| {}
        } else {
            var masked_buf: std.ArrayList(u8) = .empty;
            defer masked_buf.deinit(cli.gpa);
            const display_text: []const u8 = if (secret) blk: {
                const count = utf8DisplayCols(text.items);
                var m: usize = 0;
                while (m < count) : (m += 1) masked_buf.append(cli.gpa, '*') catch break;
                break :blk masked_buf.items;
            } else text.items;

            if (wrapTextUtf8(cli.gpa, display_text, max_w)) |tlines_val| {
                var tlines = tlines_val;
                defer tlines.deinit(cli.gpa);
                for (tlines.items, 0..) |tl, ti| {
                    if (ti + 1 == tlines.items.len) {
                        aw.writer.print("  {s}│{s} {s}{s}{s}█\n", .{ md.FG_ACCENT, md.RESET, md.FG_HEADING, tl, md.RESET }) catch {};
                    } else {
                        aw.writer.print("  {s}│{s} {s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_HEADING, tl, md.RESET }) catch {};
                    }
                    rows += 1;
                }
            } else |_| {}
        }

        if (hint.len > 0) {
            if (wrapTextUtf8(cli.gpa, hint, max_w)) |hlines_val| {
                var hlines = hlines_val;
                defer hlines.deinit(cli.gpa);
                for (hlines.items) |hl| {
                    aw.writer.print("  {s}│{s} {s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_DIM, hl, md.RESET }) catch {};
                    rows += 1;
                }
            } else |_| {}
        }

        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardBottomRule(&aw.writer, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        rows += 1;
        if (redraw) aw.writer.writeAll(sync_update_end) catch {};
        CliContext.writeStdoutUnlocked(aw.written(), cli.io);
        aw.deinit();
        cli.out_mutex.unlock(cli.io);
        drawn_rows = rows;

        var b: [1]u8 = undefined;
        const n = std.posix.read(fd, &b) catch {
            cancelled = true;
            break;
        };
        if (n == 0) {
            cancelled = true;
            break;
        }
        switch (b[0]) {
            3 => {
                cancelled = true;
                break;
            },
            21 => { // Ctrl+U clear line
                text.clearRetainingCapacity();
            },
            '\r', '\n' => {
                if (!in_paste) break;
            },
            127, 8 => {
                if (text.items.len > 0) {
                    var prev = text.items.len - 1;
                    while (prev > 0 and (text.items[prev] & 0xC0) == 0x80) prev -= 1;
                    text.shrinkRetainingCapacity(prev);
                }
            },
            27 => {
                var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
                if ((std.posix.poll(&pfd, 25) catch 0) <= 0) {
                    cancelled = true;
                    break;
                }
                var seq: [8]u8 = undefined;
                var slen: usize = 0;
                while (slen < seq.len) {
                    if ((std.posix.poll(&pfd, 10) catch 0) <= 0) break;
                    var sb: [1]u8 = undefined;
                    if ((std.posix.read(fd, &sb) catch 0) != 1) break;
                    seq[slen] = sb[0];
                    slen += 1;
                    if (sb[0] == '~' or (sb[0] >= 0x40 and sb[0] <= 0x7e and sb[0] != '[')) break;
                }
                if (std.mem.eql(u8, seq[0..slen], "[200~")) {
                    in_paste = true;
                } else if (std.mem.eql(u8, seq[0..slen], "[201~")) {
                    in_paste = false;
                }
            },
            else => {
                if (b[0] >= 32 and b[0] != 127) {
                    text.append(cli.gpa, b[0]) catch {};
                }
            },
        }
    }

    if (drawn_rows > 0) {
        cli.out_mutex.lockUncancelable(cli.io);
        defer cli.out_mutex.unlock(cli.io);
        var cbuf: [32]u8 = undefined;
        const clr = std.fmt.bufPrint(&cbuf, "\x1b[{d}A\r\x1b[J", .{drawn_rows}) catch "\r\x1b[J";
        CliContext.writeStdoutUnlocked(clr, cli.io);
    }

    if (cancelled) return null;
    return text.toOwnedSlice(cli.gpa) catch null;
}

fn printProviderStatusList(cli: *CliContext) !void {
    const home = if (cli.env) |e| e.get("HOME") else null;
    var user_cfg = config.loadUserConfig(cli.gpa, cli.io, home);
    defer user_cfg.deinit(cli.gpa);

    cli.printStdout("  {s}Providers{s}\n", .{ md.BOLD ++ md.FG_HEADING, md.RESET });
    for (ALL_PROVIDER_PRESETS) |p| {
        const status = try formatProviderStatusAlloc(cli, &user_cfg, home, p);
        defer cli.gpa.free(status);
        const marker = if (cli.agent.provider_config.preset == p) "●" else " ";
        cli.printStdout("  {s} {s}{s:<15}{s} {s}{s}{s}\n", .{
            marker, md.FG_HEADING, p.asString(), md.RESET, md.FG_DIM, status, md.RESET,
        });
    }
    cli.printStdout("\n", .{});
}

fn promptProviderSubmenu(cli: *CliContext, title: []const u8) !?types.ProviderPreset {
    const home = if (cli.env) |e| e.get("HOME") else null;
    var user_cfg = config.loadUserConfig(cli.gpa, cli.io, home);
    defer user_cfg.deinit(cli.gpa);

    var status_strs: [ALL_PROVIDER_PRESETS.len][]u8 = undefined;
    var initialized: usize = 0;
    defer for (status_strs[0..initialized]) |s| cli.gpa.free(s);

    var items: [ALL_PROVIDER_PRESETS.len]PickerItem = undefined;
    var initial_idx: usize = 0;
    for (ALL_PROVIDER_PRESETS, 0..) |p, idx| {
        status_strs[idx] = try formatProviderStatusAlloc(cli, &user_cfg, home, p);
        initialized += 1;
        const active = (cli.agent.provider_config.preset == p);
        if (active) initial_idx = idx;
        items[idx] = .{
            .label = p.asString(),
            .detail = status_strs[idx],
            .active = active,
        };
    }

    if (promptPickerCardTty(cli, title, &items, initial_idx)) |sel| {
        return ALL_PROVIDER_PRESETS[sel];
    }
    return null;
}

fn runLoginMenu(cli: *CliContext, headless: bool) !void {
    if (try promptProviderSubmenu(cli, "Login — select provider")) |preset| {
        try runProviderLoginFlow(cli, preset, headless);
    }
}

fn runProviderLoginFlow(cli: *CliContext, preset: types.ProviderPreset, headless: bool) !void {
    const home = if (cli.env) |e| e.get("HOME") else null;
    // Load only global ~/.badger/config.json so an untrusted workspace config cannot hijack login endpoints.
    var user_cfg = config.loadGlobalUserConfig(cli.gpa, cli.io, home);
    defer user_cfg.deinit(cli.gpa);

    switch (preset) {
        .openrouter => {
            const key = auth.runOpenRouterPkceLogin(cli.gpa, cli.io, headless) catch |err| {
                cli.printStdout("  {s}✗ OAuth PKCE login failed: {s}{s}\n\n", .{ md.FG_RED, @errorName(err), md.RESET });
                return;
            };
            defer cli.gpa.free(key);
            const key_dup = try cli.dupeCfg(key);
            const model_dup = try cli.dupeCfg(providerResolvedModel(cli, &user_cfg, .openrouter));
            const url_dup = try cli.dupeCfg(types.ProviderPreset.openrouter.defaultBaseUrl());

            cli.agent.provider_config.preset = .openrouter;
            cli.agent.provider_config.api = .chat_completions;
            cli.agent.provider_config.base_url = url_dup;
            cli.agent.provider_config.model = model_dup;
            cli.agent.provider_config.api_key = key_dup;
            cli.agent.provider_config.api_version = null;
            cli.hub.provider_config = cli.agent.provider_config;
            cli.hub.setPeerStatus(cli.agent.name, model_dup, .idle);

            const backend = auth.saveApiKey(cli.gpa, cli.io, home, "openrouter", key_dup) catch .auth_file;
            config.saveProviderConfig(cli.gpa, cli.io, home, .openrouter, .{
                .base_url = url_dup,
                .model = model_dup,
            }, true) catch |err| {
                cli.printStdout("  {s}warning: could not save ~/.badger/config.json ({s}){s}\n", .{ md.FG_WARN, @errorName(err), md.RESET });
            };
            cli.printStdout("  {s}✓ Authenticated with openrouter{s} {s}(key saved to {s}){s}\n\n", .{
                md.FG_GREEN, md.RESET, md.FG_DIM, backend.label(), md.RESET,
            });
        },
        .opencode_go, .openai => {
            if (!cli.is_tty or cli.json_mode) {
                cli.printStdout("  {s}Interactive TTY required to enter API key for {s}.{s}\n\n", .{ md.FG_DIM, preset.asString(), md.RESET });
                return;
            }
            const title = try std.fmt.allocPrint(cli.gpa, "Login — {s} API Key", .{preset.asString()});
            defer cli.gpa.free(title);
            const raw_key = promptInputCardTty(
                cli,
                title,
                "Paste API key",
                "",
                true,
                "Enter to save · Ctrl+U clear · Esc to cancel",
            ) orelse return;
            defer cli.gpa.free(raw_key);
            const trimmed = std.mem.trim(u8, raw_key, " \t\r\n");
            if (trimmed.len == 0) {
                cli.printStdout("  {s}Cancelled: API key cannot be empty.{s}\n\n", .{ md.FG_DIM, md.RESET });
                return;
            }

            const key_dup = try cli.dupeCfg(trimmed);
            const url_dup = try cli.dupeCfg(if (cli.env) |e| preset.resolveBaseUrlFromEnv(e) else preset.defaultBaseUrl());
            const model_dup = try cli.dupeCfg(providerResolvedModel(cli, &user_cfg, preset));

            cli.agent.provider_config.preset = preset;
            cli.agent.provider_config.api = .chat_completions;
            cli.agent.provider_config.base_url = url_dup;
            cli.agent.provider_config.model = model_dup;
            cli.agent.provider_config.api_key = key_dup;
            cli.agent.provider_config.api_version = null;
            cli.hub.provider_config = cli.agent.provider_config;
            cli.hub.setPeerStatus(cli.agent.name, model_dup, .idle);

            const backend = auth.saveApiKey(cli.gpa, cli.io, home, preset.asString(), key_dup) catch .auth_file;
            config.saveProviderConfig(cli.gpa, cli.io, home, preset, .{
                .base_url = url_dup,
                .model = model_dup,
            }, true) catch |err| {
                cli.printStdout("  {s}warning: could not save ~/.badger/config.json ({s}){s}\n", .{ md.FG_WARN, @errorName(err), md.RESET });
            };
            cli.printStdout("  {s}✓ Logged in to {s}{s} {s}(key saved to {s}){s}\n\n", .{
                md.FG_GREEN, preset.asString(), md.RESET, md.FG_DIM, backend.label(), md.RESET,
            });
        },
        .azure_foundry => {
            if (!cli.is_tty or cli.json_mode) {
                cli.printStdout("  {s}Interactive TTY required to configure azure-foundry.{s}\n\n", .{ md.FG_DIM, md.RESET });
                return;
            }
            const cur_url = providerResolvedUrl(cli, &user_cfg, .azure_foundry);
            const cur_model = providerResolvedModel(cli, &user_cfg, .azure_foundry);
            const cur_ver: []const u8 = blk: {
                if (user_cfg.getProviderConfig(.azure_foundry)) |sp| {
                    if (sp.api_version) |v| if (v.len > 0) break :blk v;
                }
                if (cli.agent.provider_config.preset == .azure_foundry) {
                    if (cli.agent.provider_config.api_version) |v| if (v.len > 0) break :blk v;
                }
                if (cli.env) |e| {
                    if (e.get("AZURE_OPENAI_API_VERSION")) |v| if (v.len > 0) break :blk v;
                }
                break :blk "2024-10-21";
            };
            const had_existing_key = providerHasKey(cli, home, .azure_foundry);

            const raw_url = promptInputCardTty(
                cli,
                "Azure AI Foundry — Endpoint URL (1/4)",
                "https://<resource>.openai.azure.com or .../models",
                cur_url,
                false,
                "Enter to continue · Ctrl+U clear · Esc to cancel",
            ) orelse return;
            defer cli.gpa.free(raw_url);
            const url_trim = std.mem.trim(u8, raw_url, " \t\r\n");
            if (url_trim.len == 0) {
                cli.printStdout("  {s}Cancelled: Azure endpoint URL is required.{s}\n\n", .{ md.FG_RED, md.RESET });
                return;
            }

            const raw_model = promptInputCardTty(
                cli,
                "Azure AI Foundry — Deployment / Model (2/4)",
                "e.g. gpt-4o",
                cur_model,
                false,
                "Enter to continue · Ctrl+U clear · Esc to cancel",
            ) orelse return;
            defer cli.gpa.free(raw_model);
            const model_trim = std.mem.trim(u8, raw_model, " \t\r\n");
            if (model_trim.len == 0) {
                cli.printStdout("  {s}Cancelled: Azure deployment / model is required.{s}\n\n", .{ md.FG_RED, md.RESET });
                return;
            }

            const raw_ver = promptInputCardTty(
                cli,
                "Azure AI Foundry — API Version (3/4)",
                "e.g. 2024-10-21 (leave blank for default)",
                cur_ver,
                false,
                "Enter to continue · Ctrl+U clear · Esc to cancel",
            ) orelse return;
            defer cli.gpa.free(raw_ver);
            const ver_trim = std.mem.trim(u8, raw_ver, " \t\r\n");

            const key_placeholder = if (had_existing_key) "Paste new API key (or Enter to keep current)" else "Paste Azure API key";
            const raw_key = promptInputCardTty(
                cli,
                "Azure AI Foundry — API Key (4/4)",
                key_placeholder,
                "",
                true,
                "Enter to save · Ctrl+U clear · Esc to cancel",
            ) orelse return;
            defer cli.gpa.free(raw_key);
            const key_trim = std.mem.trim(u8, raw_key, " \t\r\n");

            var loaded_cred: ?auth.LoadedCredential = null;
            defer if (loaded_cred) |*lc| lc.deinit(cli.gpa);
            const final_key: []const u8 = if (key_trim.len > 0) key_trim else blk: {
                if (cli.agent.provider_config.preset == .azure_foundry and cli.agent.provider_config.api_key.len > 0) {
                    break :blk cli.agent.provider_config.api_key;
                }
                if (cli.env) |e| {
                    const ek = types.ProviderPreset.azure_foundry.resolveApiKeyFromEnv(e);
                    if (ek.len > 0) break :blk ek;
                }
                if (auth.loadApiKey(cli.gpa, cli.io, home, "azure-foundry")) |lc| {
                    loaded_cred = lc;
                    break :blk loaded_cred.?.key;
                }
                break :blk "";
            };
            if (final_key.len == 0) {
                cli.printStdout("  {s}Cancelled: Azure API key is required.{s}\n\n", .{ md.FG_RED, md.RESET });
                return;
            }

            const url_dup = try cli.dupeCfg(url_trim);
            const model_dup = try cli.dupeCfg(model_trim);
            const ver_dup: ?[]const u8 = if (ver_trim.len > 0) try cli.dupeCfg(ver_trim) else null;
            const key_dup = try cli.dupeCfg(final_key);

            cli.agent.provider_config.preset = .azure_foundry;
            cli.agent.provider_config.api = user_cfg.deploymentApi(.azure_foundry, model_dup);
            cli.agent.provider_config.base_url = url_dup;
            cli.agent.provider_config.model = model_dup;
            cli.agent.provider_config.api_version = ver_dup;
            cli.agent.provider_config.api_key = key_dup;
            cli.hub.provider_config = cli.agent.provider_config;
            cli.hub.setPeerStatus(cli.agent.name, model_dup, .idle);

            var key_saved_label: ?[]const u8 = null;
            if (key_trim.len > 0) {
                const backend = auth.saveApiKey(cli.gpa, cli.io, home, "azure-foundry", key_dup) catch .auth_file;
                key_saved_label = backend.label();
            }
            config.saveProviderConfig(cli.gpa, cli.io, home, .azure_foundry, .{
                .base_url = url_dup,
                .model = model_dup,
                .api_version = ver_dup,
                .clear_api_version = (ver_dup == null),
            }, true) catch |err| {
                cli.printStdout("  {s}warning: could not save ~/.badger/config.json ({s}){s}\n", .{ md.FG_WARN, @errorName(err), md.RESET });
            };
            if (key_saved_label) |lbl| {
                cli.printStdout("  {s}✓ Configured azure-foundry{s} · {s} · {s} {s}(settings in ~/.badger/config.json, key in {s}){s}\n\n", .{
                    md.FG_GREEN, md.RESET, model_dup, url_dup, md.FG_DIM, lbl, md.RESET,
                });
            } else {
                cli.printStdout("  {s}✓ Configured azure-foundry{s} · {s} · {s} {s}(settings in ~/.badger/config.json){s}\n\n", .{
                    md.FG_GREEN, md.RESET, model_dup, url_dup, md.FG_DIM, md.RESET,
                });
            }
        },
        .ollama => {
            if (!cli.is_tty or cli.json_mode) {
                cli.printStdout("  {s}Interactive TTY required to configure ollama.{s}\n\n", .{ md.FG_DIM, md.RESET });
                return;
            }
            const cur_url = providerResolvedUrl(cli, &user_cfg, .ollama);
            const cur_model = providerResolvedModel(cli, &user_cfg, .ollama);

            const raw_url = promptInputCardTty(
                cli,
                "Ollama — Base URL (1/2)",
                "http://127.0.0.1:11434/v1",
                cur_url,
                false,
                "Enter to continue · Ctrl+U clear · Esc to cancel",
            ) orelse return;
            defer cli.gpa.free(raw_url);
            const url_trim = std.mem.trim(u8, raw_url, " \t\r\n");
            const final_url = if (url_trim.len > 0) url_trim else types.ProviderPreset.ollama.defaultBaseUrl();

            const raw_model = promptInputCardTty(
                cli,
                "Ollama — Model (2/2)",
                "e.g. qwen2.5-coder:14b",
                cur_model,
                false,
                "Enter to save · Ctrl+U clear · Esc to cancel",
            ) orelse return;
            defer cli.gpa.free(raw_model);
            const model_trim = std.mem.trim(u8, raw_model, " \t\r\n");
            const final_model = if (model_trim.len > 0) model_trim else types.ProviderPreset.ollama.defaultModel();

            const url_dup = try cli.dupeCfg(final_url);
            const model_dup = try cli.dupeCfg(final_model);

            cli.agent.provider_config.preset = .ollama;
            cli.agent.provider_config.api = .chat_completions;
            cli.agent.provider_config.base_url = url_dup;
            cli.agent.provider_config.model = model_dup;
            cli.agent.provider_config.api_key = "";
            cli.agent.provider_config.api_version = null;
            cli.hub.provider_config = cli.agent.provider_config;
            cli.hub.setPeerStatus(cli.agent.name, model_dup, .idle);

            config.saveProviderConfig(cli.gpa, cli.io, home, .ollama, .{
                .base_url = url_dup,
                .model = model_dup,
            }, true) catch |err| {
                cli.printStdout("  {s}warning: could not save ~/.badger/config.json ({s}){s}\n", .{ md.FG_WARN, @errorName(err), md.RESET });
            };
            cli.printStdout("  {s}✓ Configured ollama{s} · {s} · {s} {s}(saved to ~/.badger/config.json){s}\n\n", .{
                md.FG_GREEN, md.RESET, model_dup, url_dup, md.FG_DIM, md.RESET,
            });
        },
        .custom => {
            if (!cli.is_tty or cli.json_mode) {
                cli.printStdout("  {s}Interactive TTY required to configure custom provider.{s}\n\n", .{ md.FG_DIM, md.RESET });
                return;
            }
            const cur_url = providerResolvedUrl(cli, &user_cfg, .custom);
            const cur_model = providerResolvedModel(cli, &user_cfg, .custom);
            const had_existing_key = providerHasKey(cli, home, .custom);

            const raw_url = promptInputCardTty(
                cli,
                "Custom Provider — Base URL (1/3)",
                "https://your-endpoint/v1",
                cur_url,
                false,
                "Enter to continue · Ctrl+U clear · Esc to cancel",
            ) orelse return;
            defer cli.gpa.free(raw_url);
            const url_trim = std.mem.trim(u8, raw_url, " \t\r\n");
            if (url_trim.len == 0) {
                cli.printStdout("  {s}Cancelled: Base URL is required.{s}\n\n", .{ md.FG_RED, md.RESET });
                return;
            }

            const raw_model = promptInputCardTty(
                cli,
                "Custom Provider — Model (2/3)",
                "e.g. gpt-4o",
                cur_model,
                false,
                "Enter to continue · Ctrl+U clear · Esc to cancel",
            ) orelse return;
            defer cli.gpa.free(raw_model);
            const model_trim = std.mem.trim(u8, raw_model, " \t\r\n");
            if (model_trim.len == 0) {
                cli.printStdout("  {s}Cancelled: Model is required.{s}\n\n", .{ md.FG_RED, md.RESET });
                return;
            }

            const key_placeholder = if (had_existing_key) "Paste new API key (or Enter to keep current)" else "Paste API key";
            const raw_key = promptInputCardTty(
                cli,
                "Custom Provider — API Key (3/3)",
                key_placeholder,
                "",
                true,
                "Enter to save · Ctrl+U clear · Esc to cancel",
            ) orelse return;
            defer cli.gpa.free(raw_key);
            const key_trim = std.mem.trim(u8, raw_key, " \t\r\n");

            var loaded_cred: ?auth.LoadedCredential = null;
            defer if (loaded_cred) |*lc| lc.deinit(cli.gpa);
            const final_key: []const u8 = if (key_trim.len > 0) key_trim else blk: {
                if (cli.agent.provider_config.preset == .custom and cli.agent.provider_config.api_key.len > 0) {
                    break :blk cli.agent.provider_config.api_key;
                }
                if (cli.env) |e| {
                    const ek = types.ProviderPreset.custom.resolveApiKeyFromEnv(e);
                    if (ek.len > 0) break :blk ek;
                }
                if (auth.loadApiKey(cli.gpa, cli.io, home, "custom")) |lc| {
                    loaded_cred = lc;
                    break :blk loaded_cred.?.key;
                }
                break :blk "";
            };
            if (final_key.len == 0) {
                cli.printStdout("  {s}Cancelled: API key is required for custom provider.{s}\n\n", .{ md.FG_RED, md.RESET });
                return;
            }

            const url_dup = try cli.dupeCfg(url_trim);
            const model_dup = try cli.dupeCfg(model_trim);
            const key_dup = try cli.dupeCfg(final_key);

            cli.agent.provider_config.preset = .custom;
            cli.agent.provider_config.api = .chat_completions;
            cli.agent.provider_config.base_url = url_dup;
            cli.agent.provider_config.model = model_dup;
            cli.agent.provider_config.api_key = key_dup;
            cli.agent.provider_config.api_version = null;
            cli.hub.provider_config = cli.agent.provider_config;
            cli.hub.setPeerStatus(cli.agent.name, model_dup, .idle);

            var key_saved_label: ?[]const u8 = null;
            if (key_trim.len > 0) {
                const backend = auth.saveApiKey(cli.gpa, cli.io, home, "custom", key_dup) catch .auth_file;
                key_saved_label = backend.label();
            }
            config.saveProviderConfig(cli.gpa, cli.io, home, .custom, .{
                .base_url = url_dup,
                .model = model_dup,
            }, true) catch |err| {
                cli.printStdout("  {s}warning: could not save ~/.badger/config.json ({s}){s}\n", .{ md.FG_WARN, @errorName(err), md.RESET });
            };
            if (key_saved_label) |lbl| {
                cli.printStdout("  {s}✓ Configured custom provider{s} · {s} · {s} {s}(settings in ~/.badger/config.json, key in {s}){s}\n\n", .{
                    md.FG_GREEN, md.RESET, model_dup, url_dup, md.FG_DIM, lbl, md.RESET,
                });
            } else {
                cli.printStdout("  {s}✓ Configured custom provider{s} · {s} · {s} {s}(settings in ~/.badger/config.json){s}\n\n", .{
                    md.FG_GREEN, md.RESET, model_dup, url_dup, md.FG_DIM, md.RESET,
                });
            }
        },
    }
}

fn runProviderPicker(cli: *CliContext) !void {
    if (try promptProviderSubmenu(cli, "Select provider")) |preset| {
        try applyProviderHotSwap(cli, preset, null, null, null);
    }
}

fn runModelPicker(cli: *CliContext) !void {
    const preset = cli.agent.provider_config.preset;
    const current = cli.agent.provider_config.model;

    const presets_models: []const []const u8 = switch (preset) {
        .openrouter => &.{
            "anthropic/claude-sonnet-4.5",
            "openai/gpt-4o-mini",
            "openai/gpt-4.1",
            "google/gemini-2.5-pro",
            "deepseek/deepseek-r1",
        },
        .opencode_go => &types.opencode_go_models,
        .azure_foundry => &.{
            "gpt-4o",
            "gpt-4.1",
            "o4-mini",
            "DeepSeek-R1",
            "Phi-4",
        },
        .openai => &.{
            "gpt-4.1",
            "gpt-4o",
            "gpt-4o-mini",
            "o4-mini",
        },
        .ollama => &.{
            "qwen2.5-coder:14b",
            "llama3.3",
            "deepseek-r1:14b",
        },
        .custom => &.{
            "gpt-4o",
            "gpt-4o-mini",
        },
    };

    var items_list: std.ArrayList(PickerItem) = .empty;
    defer items_list.deinit(cli.gpa);

    var initial_idx: usize = 0;
    var current_found = false;
    for (presets_models, 0..) |m, idx| {
        const active = std.mem.eql(u8, current, m);
        if (active) {
            initial_idx = idx;
            current_found = true;
        }
        try items_list.append(cli.gpa, .{
            .label = m,
            .detail = if (active) "active" else preset.asString(),
            .active = active,
        });
    }
    if (!current_found and current.len > 0) {
        initial_idx = items_list.items.len;
        try items_list.append(cli.gpa, .{
            .label = current,
            .detail = "active",
            .active = true,
        });
    }

    const title = try std.fmt.allocPrint(cli.gpa, "Select model ({s})", .{preset.asString()});
    defer cli.gpa.free(title);

    if (promptPickerCardTty(cli, title, items_list.items, initial_idx)) |sel| {
        try applyModelHotSwap(cli, items_list.items[sel].label);
    }
}

test "session switching restores saved history and preserves the active session on failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var hook_reg = hooks.HookRegistry.init(gpa, io);
    defer hook_reg.deinit();
    var mcp_mgr = mcp.McpManager.init(gpa, io);
    defer mcp_mgr.deinit();
    var plugin_mgr = @import("plugins.zig").PluginManager.init(gpa, io);
    defer plugin_mgr.deinit();

    const sid = try session.generateSessionId(gpa, io);
    defer gpa.free(sid);
    const dir = try session.sessionDirPath(gpa, sid);
    defer gpa.free(dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const bus = try session.sessionBusDirPath(gpa, sid);
    defer gpa.free(bus);
    const provider: types.ProviderConfig = .{
        .preset = .ollama,
        .base_url = "http://localhost",
        .api_key = "",
        .model = "test-model",
        .session_id = sid,
    };
    var hub = try hub_mod.AgentHub.init(gpa, io, bus, "badger", provider, &hook_reg, &mcp_mgr, &plugin_mgr);
    defer hub.deinit();
    try hub.setSession(sid, null);
    try hub.registerPeer("main", provider.model, .idle);
    try session.appendMessage(gpa, io, sid, "main", .{ .role = .user, .content = @constCast("saved question") });
    try session.appendMessage(gpa, io, sid, "main", .{ .role = .assistant, .content = @constCast("saved reply") });

    var agent = try agent_mod.Agent.init(gpa, io, "main", &hub, provider, "test system prompt", sid);
    defer agent.deinit();
    var cli = CliContext.init(gpa, io, &agent, &hub, false, false);
    defer cli.deinit();
    try hub.startEventWatcher(&cli, onBusEvent);
    defer hub.stopEventWatcher();

    try startNewSession(&cli);
    const new_dir = try session.sessionDirPath(gpa, hub.session_id);
    defer gpa.free(new_dir);
    defer Io.Dir.cwd().deleteTree(io, new_dir) catch {};
    const new_bus = try gpa.dupe(u8, hub.bus_dir);
    defer gpa.free(new_bus);
    const shutdown = try std.fs.path.join(gpa, &.{ bus, "shutdown" });
    defer gpa.free(shutdown);
    try Io.Dir.cwd().access(io, shutdown, .{});
    try std.testing.expectEqual(@as(usize, 1), agent.messages.items.len);

    try agent.messages.append(gpa, .{ .role = .user, .content = try gpa.dupe(u8, "new session question") });
    try resumeSession(&cli, sid);
    try std.testing.expectEqualStrings(sid, hub.session_id);
    try std.testing.expectEqualStrings(sid, agent.session_id.?);
    try std.testing.expectEqualStrings(sid, hub.provider_config.session_id.?);
    try std.testing.expectEqualStrings(sid, agent.provider_config.session_id.?);
    try std.testing.expectEqualStrings(bus, hub.bus_dir);
    try std.testing.expect(!hub.isShutdownSignaled());
    try std.testing.expect(hub.watcher_thread != null);
    try std.testing.expectEqual(@as(usize, 3), agent.messages.items.len);
    try std.testing.expect(std.mem.startsWith(u8, agent.messages.items[0].content.?, "test system prompt"));
    try std.testing.expectEqualStrings("saved question", agent.messages.items[1].content.?);
    try std.testing.expectEqualStrings("saved reply", agent.messages.items[2].content.?);

    var other = try hub_mod.AgentHub.init(gpa, io, new_bus, "badger", provider, &hook_reg, &mcp_mgr, &plugin_mgr);
    other.owns_bus = false;
    defer other.deinit();
    try other.clearShutdown();
    try other.registerPeer("main", provider.model, .running);
    const new_sid = std.fs.path.basename(new_dir);
    try std.testing.expectError(error.SessionActive, resumeSession(&cli, new_sid));
    try std.testing.expect(!other.isShutdownSignaled());
    try std.testing.expectEqualStrings(sid, hub.session_id);
    try std.testing.expectEqualStrings("saved reply", agent.messages.items[2].content.?);

    hub.owns_bus = false;
    defer hub.owns_bus = true;
    try std.testing.expectError(error.SharedBus, resumeSession(&cli, new_sid));
}

test "resuming a session restores its persisted custom room root" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var hook_reg = hooks.HookRegistry.init(gpa, io);
    defer hook_reg.deinit();
    var mcp_mgr = mcp.McpManager.init(gpa, io);
    defer mcp_mgr.deinit();
    var plugin_mgr = @import("plugins.zig").PluginManager.init(gpa, io);
    defer plugin_mgr.deinit();

    const sid = try session.generateSessionId(gpa, io);
    defer gpa.free(sid);
    const dir = try session.sessionDirPath(gpa, sid);
    defer gpa.free(dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    var room_tmp = std.testing.tmpDir(.{});
    defer room_tmp.cleanup();
    const custom_root = try room_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(custom_root);

    const bus = try session.sessionBusDirPath(gpa, sid);
    defer gpa.free(bus);
    const provider: types.ProviderConfig = .{
        .preset = .ollama,
        .base_url = "http://localhost",
        .api_key = "",
        .model = "test-model",
        .session_id = sid,
    };
    var hub = try hub_mod.AgentHub.init(gpa, io, bus, "badger", provider, &hook_reg, &mcp_mgr, &plugin_mgr);
    defer hub.deinit();
    try hub.setSession(sid, custom_root);
    try hub.registerPeer("main", provider.model, .idle);
    hub.appendRoomMessage("main", "you", "before resume");

    var agent = try agent_mod.Agent.init(gpa, io, "main", &hub, provider, "test system prompt", sid);
    defer agent.deinit();
    var cli = CliContext.init(gpa, io, &agent, &hub, false, false);
    defer cli.deinit();

    try startNewSession(&cli);
    const new_dir = try session.sessionDirPath(gpa, hub.session_id);
    defer gpa.free(new_dir);
    defer Io.Dir.cwd().deleteTree(io, new_dir) catch {};
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const new_root = try std.fs.path.join(gpa, &.{ cwd, new_dir });
    defer gpa.free(new_root);
    try std.testing.expectEqualStrings(new_root, hub.session_root.?);
    try std.testing.expect(!std.mem.eql(u8, custom_root, hub.session_root.?));

    try resumeSession(&cli, sid);
    try std.testing.expectEqualStrings(custom_root, hub.session_root.?);
    hub.appendRoomMessage("main", "you", "after resume");

    var entries = try session.loadRoomAt(gpa, io, custom_root);
    defer {
        for (entries.items) |*entry| entry.deinit(gpa);
        entries.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 2), entries.items.len);
    try std.testing.expectEqualStrings("after resume", entries.items[1].body);

    var default_entries = try session.loadRoom(gpa, io, sid);
    defer {
        for (default_entries.items) |*entry| entry.deinit(gpa);
        default_entries.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 0), default_entries.items.len);
}

test "picker viewport keeps each selected item on screen" {
    try std.testing.expectEqual(@as(usize, 0), pickerFirstVisible(5, 4));
    const count = types.opencode_go_models.len;
    try std.testing.expectEqual(@as(usize, 0), pickerFirstVisible(count, 0));
    try std.testing.expectEqual(count - picker_max_visible_rows, pickerFirstVisible(count, count - 1));
    for (0..count) |selected| {
        const first = pickerFirstVisible(count, selected);
        try std.testing.expect(first <= selected and selected < first + picker_max_visible_rows);
    }
}

test "matchingSlashCommands filters prefix and respects dismissed flag" {
    var buf: [SLASH_COMMANDS.len]usize = undefined;
    const all = matchingSlashCommands("/", false, &buf);
    try std.testing.expectEqual(SLASH_COMMANDS.len, all.len);

    const pro = matchingSlashCommands("/pro", false, &buf);
    try std.testing.expectEqual(@as(usize, 1), pro.len);
    try std.testing.expectEqualStrings("/provider", SLASH_COMMANDS[pro[0]].name);

    const resume_matches = matchingSlashCommands("/res", false, &buf);
    try std.testing.expectEqual(@as(usize, 1), resume_matches.len);
    try std.testing.expectEqualStrings("/resume", SLASH_COMMANDS[resume_matches[0]].name);

    const dismissed = matchingSlashCommands("/pro", true, &buf);
    try std.testing.expectEqual(@as(usize, 0), dismissed.len);

    const with_arg = matchingSlashCommands("/model gpt-4o", false, &buf);
    try std.testing.expectEqual(@as(usize, 0), with_arg.len);

    // /apikey was collapsed into /login
    const api = matchingSlashCommands("/apikey", false, &buf);
    try std.testing.expectEqual(@as(usize, 0), api.len);
    const log = matchingSlashCommands("/log", false, &buf);
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expectEqualStrings("/login", SLASH_COMMANDS[log[0]].name);
}

const MenuKind = enum { none, slash, file, skill };

const ComposerMenuItem = struct {
    label: []const u8,
    desc: []const u8,
    insert_text: []const u8,
    owned_insert: bool = false,
    owned_label: bool = false,
};

const ComposerMenu = struct {
    kind: MenuKind = .none,
    title: []const u8 = "",
    token_start: usize = 0,
    token_end: usize = 0,
    items: std.ArrayList(ComposerMenuItem) = .empty,

    fn deinit(self: *ComposerMenu, gpa: std.mem.Allocator) void {
        for (self.items.items) |it| {
            if (it.owned_insert) gpa.free(it.insert_text);
            if (it.owned_label) gpa.free(it.label);
        }
        self.items.deinit(gpa);
    }
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn buildComposerMenu(cli: *CliContext, text: []const u8, cursor: usize, dismissed: bool) ComposerMenu {
    var menu: ComposerMenu = .{};
    if (dismissed or text.len == 0) return menu;

    const cur = @min(cursor, text.len);

    // 1. Leading `/` slash commands (built-in + enabled plugin commands)
    if (text[0] == '/' and std.mem.indexOfScalar(u8, text, ' ') == null) {
        var idx_buf: [SLASH_COMMANDS.len]usize = undefined;
        const matches = matchingSlashCommands(text, false, &idx_buf);
        for (matches) |idx| {
            const cmd = SLASH_COMMANDS[idx];
            menu.items.append(cli.gpa, .{
                .label = cmd.name,
                .desc = cmd.desc,
                .insert_text = cmd.name,
            }) catch break;
        }
        for (cli.hub.plugin_mgr.commands.items) |pc| {
            if (!cli.hub.plugin_mgr.isPluginEnabled(pc.plugin_name)) continue;
            if (pc.name.len >= text.len and std.ascii.eqlIgnoreCase(pc.name[0..text.len], text)) {
                menu.items.append(cli.gpa, .{
                    .label = pc.name,
                    .desc = pc.description,
                    .insert_text = pc.name,
                }) catch break;
            }
        }
        for (cli.hub.mcp_mgr.prompts.items) |mp| {
            const full = std.fmt.allocPrint(cli.gpa, "/mcp:{s}:{s}", .{ mp.server_name, mp.name }) catch continue;
            if (full.len >= text.len and std.ascii.eqlIgnoreCase(full[0..text.len], text)) {
                const ins = std.fmt.allocPrint(cli.gpa, "{s} ", .{full}) catch {
                    cli.gpa.free(full);
                    continue;
                };
                menu.items.append(cli.gpa, .{
                    .label = full,
                    .desc = if (mp.description.len > 0) mp.description else "MCP prompt",
                    .insert_text = ins,
                    .owned_insert = true,
                    .owned_label = true,
                }) catch {
                    cli.gpa.free(full);
                    cli.gpa.free(ins);
                    break;
                };
            } else {
                cli.gpa.free(full);
            }
        }
        if (menu.items.items.len > 0) {
            menu.kind = .slash;
            menu.title = "Commands";
            menu.token_start = 0;
            menu.token_end = text.len;
        }
        return menu;
    }

    // 2. Active token at cursor starting with `@` (files) or `$` (skills)
    var tok_start = cur;
    while (tok_start > 0 and text[tok_start - 1] != ' ' and text[tok_start - 1] != '\t') {
        tok_start -= 1;
    }
    var tok_end = cur;
    while (tok_end < text.len and text[tok_end] != ' ' and text[tok_end] != '\t') {
        tok_end += 1;
    }
    if (tok_start >= cur) return menu;

    const trigger = text[tok_start];
    const query = text[tok_start + 1 .. cur];

    if (trigger == '@') {
        menu.kind = .file;
        menu.title = "Files & MCP Resources (@)";
        menu.token_start = tok_start;
        menu.token_end = tok_end;
        for (cli.hub.mcp_mgr.resources.items) |mr| {
            if (menu.items.items.len >= 32) break;
            const ref = std.fmt.allocPrint(cli.gpa, "mcp:{s}:{s}", .{ mr.server_name, mr.uri }) catch continue;
            if (!containsIgnoreCase(ref, query) and !containsIgnoreCase(mr.name, query)) {
                cli.gpa.free(ref);
                continue;
            }
            const ins = std.fmt.allocPrint(cli.gpa, "@{s} ", .{ref}) catch {
                cli.gpa.free(ref);
                continue;
            };
            menu.items.append(cli.gpa, .{
                .label = ref,
                .desc = if (mr.description.len > 0) mr.description else "MCP resource",
                .insert_text = ins,
                .owned_insert = true,
                .owned_label = true,
            }) catch {
                cli.gpa.free(ref);
                cli.gpa.free(ins);
                break;
            };
        }
        for (cli.workspace_files.items) |fpath| {
            if (menu.items.items.len >= 32) break;
            if (!containsIgnoreCase(fpath, query)) continue;
            const ins = std.fmt.allocPrint(cli.gpa, "@{s} ", .{fpath}) catch continue;
            menu.items.append(cli.gpa, .{
                .label = fpath,
                .desc = "file",
                .insert_text = ins,
                .owned_insert = true,
            }) catch {
                cli.gpa.free(ins);
                break;
            };
        }
        return menu;
    }

    if (trigger == '$') {
        menu.kind = .skill;
        menu.title = "Skills ($)";
        menu.token_start = tok_start;
        menu.token_end = tok_end;
        for (cli.skills.items) |sk| {
            if (menu.items.items.len >= 32) break;
            if (!containsIgnoreCase(sk.name, query) and !containsIgnoreCase(sk.description, query)) continue;
            const ins = std.fmt.allocPrint(cli.gpa, "${s} ", .{sk.name}) catch continue;
            menu.items.append(cli.gpa, .{
                .label = sk.name,
                .desc = sk.description,
                .insert_text = ins,
                .owned_insert = true,
            }) catch {
                cli.gpa.free(ins);
                break;
            };
        }
        return menu;
    }

    return menu;
}

fn replaceTokenRange(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    cursor: *usize,
    start: usize,
    end: usize,
    replacement: []const u8,
) !void {
    const s = @min(start, buf.items.len);
    const e = @min(end, buf.items.len);
    var next: std.ArrayList(u8) = .empty;
    errdefer next.deinit(gpa);
    try next.appendSlice(gpa, buf.items[0..s]);
    try next.appendSlice(gpa, replacement);
    if (e < buf.items.len) {
        try next.appendSlice(gpa, buf.items[e..]);
    }
    buf.deinit(gpa);
    buf.* = next;
    cursor.* = s + replacement.len;
}

fn sanitizeTerminalAlloc(gpa: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (c == 0x1b) {
            i += 1;
            if (i < input.len and input[i] == '[') {
                i += 1;
                while (i < input.len and !(input[i] >= 0x40 and input[i] <= 0x7e)) : (i += 1) {}
                if (i < input.len) i += 1;
            } else if (i < input.len and input[i] == ']') {
                i += 1;
                while (i < input.len) : (i += 1) {
                    if (input[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
            }
            continue;
        }
        if (c < 0x20 or c == 0x7f) {
            try out.append(gpa, ' ');
        } else {
            try out.append(gpa, c);
        }
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

fn buildMcpPromptArgsJson(cli: *CliContext, server_name: []const u8, prompt_name: []const u8, raw_args: []const u8) ![]u8 {
    if (raw_args.len == 0) return cli.gpa.dupe(u8, "{}");
    if (raw_args[0] == '{') {
        var parsed = std.json.parseFromSlice(std.json.Value, cli.gpa, raw_args, .{}) catch {
            return error.InvalidPromptArguments;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidPromptArguments;
        return std.json.Stringify.valueAlloc(cli.gpa, parsed.value, .{});
    }

    var aw: Io.Writer.Allocating = .init(cli.gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();

    var has_kv = false;
    var tok_it = std.mem.tokenizeAny(u8, raw_args, " \t");
    while (tok_it.next()) |tok| {
        if (std.mem.indexOfScalar(u8, tok, '=')) |eq| {
            const k = tok[0..eq];
            const v = tok[eq + 1 ..];
            if (k.len > 0) {
                try jw.objectField(k);
                try jw.write(v);
                has_kv = true;
            }
        }
    }

    if (!has_kv) {
        // Map free-form argument text to the first declared prompt argument (if any)
        for (cli.hub.mcp_mgr.prompts.items) |p| {
            if (std.mem.eql(u8, p.server_name, server_name) and std.mem.eql(u8, p.name, prompt_name)) {
                if (p.arguments.len > 0) {
                    try jw.objectField(p.arguments[0].name);
                    try jw.write(raw_args);
                }
                break;
            }
        }
    }

    try jw.endObject();
    return aw.toOwnedSlice();
}

fn expandFilesAndSkills(cli: *CliContext, prompt: []const u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(cli.gpa);
    errdefer aw.deinit();
    try aw.writer.writeAll(prompt);

    var attached_files: usize = 0;
    var it = std.mem.tokenizeAny(u8, prompt, " \t\r\n");
    while (it.next()) |raw_tok| {
        const tok = std.mem.trimEnd(u8, raw_tok, ".,;:!?)\"'");
        if (tok.len < 2) continue;

        if (tok[0] == '@' and attached_files < 5) {
            const path = tok[1..];
            if (std.mem.eql(u8, path, "all")) continue;
            if (std.mem.startsWith(u8, path, "mcp:")) {
                const spec = path["mcp:".len..];
                if (std.mem.indexOfScalar(u8, spec, ':')) |sep| {
                    const srv_name = spec[0..sep];
                    const uri = spec[sep + 1 ..];
                    if (cli.hub.mcp_mgr.readResourceByServerName(srv_name, uri)) |content| {
                        defer cli.gpa.free(content);
                        try aw.writer.print("\n\n<mcp_resource server=\"{s}\" uri=\"{s}\">\n{s}\n</mcp_resource>", .{ srv_name, uri, content });
                        attached_files += 1;
                        if (cli.is_tty and !cli.json_mode) {
                            cli.printStdout("  {s}● attached @mcp:{s}:{s}{s}\n", .{ md.FG_DIM, srv_name, uri, md.RESET });
                        }
                    } else |err| {
                        if (!cli.json_mode) {
                            cli.printStderr("  {s}✗ failed to attach @mcp:{s}:{s}: {s}{s}\n", .{
                                md.FG_RED, srv_name, uri, @errorName(err), md.RESET,
                            });
                        }
                    }
                }
                continue;
            }
            if (config.readFileAlloc(cli.gpa, cli.io, path, 16 * 1024)) |content| {
                defer cli.gpa.free(content);
                try aw.writer.print("\n\n<attached_file path=\"{s}\">\n{s}\n</attached_file>", .{ path, content });
                attached_files += 1;
                if (cli.is_tty and !cli.json_mode) {
                    cli.printStdout("  {s}● attached @{s}{s}\n", .{ md.FG_DIM, path, md.RESET });
                }
            } else |_| {}
        } else if (tok[0] == '$') {
            const sname = tok[1..];
            for (cli.skills.items) |sk| {
                if (std.ascii.eqlIgnoreCase(sk.name, sname)) {
                    try aw.writer.print("\n\n<skill name=\"{s}\">\n{s}\n</skill>", .{ sk.name, sk.body });
                    if (cli.is_tty and !cli.json_mode) {
                        cli.printStdout("  {s}● loaded skill ${s}{s}\n", .{ md.FG_DIM, sk.name, md.RESET });
                    }
                    break;
                }
            }
        }
    }

    return try aw.toOwnedSlice();
}

const working_tick_ms = 125;

fn workingTicks(cli: *const CliContext) u64 {
    const started = cli.cancelling_started_ns orelse cli.working_started_ns;
    const elapsed = @max(0, Io.Clock.awake.now(cli.io).nanoseconds - started);
    return @intCast(@divTrunc(elapsed, working_tick_ms * std.time.ns_per_ms));
}

fn requestTurnCancellationLocked(cli: *CliContext) void {
    if (cli.cancelling_started_ns == null) cli.cancelling_started_ns = Io.Clock.awake.now(cli.io).nanoseconds;
    cli.cancel_flag.store(true, .release);
}

fn writeWorkingRule(w: *Io.Writer, width: usize, ticks: u64, cancelling: bool) !void {
    const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    var label_buf: [64]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "{s} {s} · {d}s", .{
        frames[ticks % frames.len], if (cancelling) "Cancelling" else "Working", ticks / (1000 / working_tick_ms),
    }) catch unreachable;
    const clipped = truncateUtf8Safe(label, width -| 4);
    const color = if (cancelling) md.FG_WARN else md.FG_ACCENT;
    try w.print("  {s}── {s}{s}{s}{s} ", .{ md.FG_DIM, md.BOLD, color, clipped, md.RESET ++ md.FG_DIM });
    try writeRule(w, width -| (utf8DisplayCols(clipped) + 4));
    try w.writeAll(md.RESET);
}

test "working rule advances with time and fits the composer" {
    const gpa = std.testing.allocator;
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeWorkingRule(&aw.writer, 40, 0, false);
    const first = try sanitizeTerminalText(gpa, aw.written());
    defer gpa.free(first);
    try std.testing.expect(std.mem.startsWith(u8, first, "  ── ⠋ Working · 0s "));
    try std.testing.expectEqual(@as(usize, 42), utf8DisplayCols(first));

    aw.clearRetainingCapacity();
    try writeWorkingRule(&aw.writer, 40, 9, true);
    const later = try sanitizeTerminalText(gpa, aw.written());
    defer gpa.free(later);
    try std.testing.expect(std.mem.startsWith(u8, later, "  ── ⠏ Cancelling · 1s "));
    try std.testing.expectEqual(@as(usize, 42), utf8DisplayCols(later));
}

// Refresh only the status line. The active cursor and draft stay where they are.
fn repaintWorkingRuleLocked(cli: *CliContext, ticks: u64) void {
    if (!cli.working_input or !cli.prompt_active or cli.approval_active.load(.acquire)) return;
    if (refreshInlinePromptOnResizeLocked(cli)) return;
    const width = cli.prompt_size.cols - 4;
    var aw: Io.Writer.Allocating = .init(cli.gpa);
    defer aw.deinit();
    aw.writer.print(sync_update_begin ++ "\x1b7\x1b[{d}A\r", .{cli.working_rule_up}) catch return;
    writeWorkingRule(&aw.writer, width, ticks, cli.cancel_flag.load(.acquire)) catch return;
    aw.writer.writeAll("\x1b8" ++ sync_update_end) catch return;
    CliContext.writeStdoutUnlocked(aw.written(), cli.io);
}

fn drawWorkingComposerLocked(cli: *CliContext) void {
    if (!cli.working_input or cli.approval_active.load(.acquire)) return;
    const draft = cli.working_draft.items[0..completeDraftLength(cli.working_draft.items)];
    renderInlinePromptLocked(cli, draft, draft.len);
}

fn suspendWorkingComposerLocked(cli: *CliContext) bool {
    if (!cli.working_input or !cli.prompt_active) return false;
    CliContext.writeStdoutUnlocked(sync_update_begin, cli.io);
    clearInlinePromptLocked(cli);
    return true;
}

fn restoreWorkingComposerLocked(cli: *CliContext, repaint: bool) void {
    if (!repaint) return;
    drawWorkingComposerLocked(cli);
    CliContext.writeStdoutUnlocked(sync_update_end, cli.io);
}

fn beginModalInput(cli: *CliContext) bool {
    const nested = cli.approval_active.swap(true, .acq_rel);
    // Wait for the input reader to relinquish the terminal before the modal takes it.
    cli.out_mutex.lockUncancelable(cli.io);
    cli.out_mutex.unlock(cli.io);
    return nested;
}

fn endModalInput(cli: *CliContext, nested: bool) void {
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    cli.approval_active.store(nested, .release);
    if (!nested and cli.working_input and !cli.prompt_active) {
        for (cli.pending_events.items) |line| {
            Io.File.stderr().writeStreamingAll(cli.io, line) catch {};
            cli.gpa.free(line);
        }
        cli.pending_events.clearRetainingCapacity();
    }
    drawWorkingComposerLocked(cli);
}

// Draw the draft below a focused modal, then return to the modal's anchor.
fn drawComposerBelowModalLocked(cli: *CliContext, anchor_rows: usize) void {
    const draft = cli.working_draft.items[0..completeDraftLength(cli.working_draft.items)];
    renderInlinePromptLocked(cli, draft, draft.len);
    var buf: [32]u8 = undefined;
    const rows = anchor_rows + if (cli.prompt_active) cli.prompt_cursor_row else 0;
    const move = if (rows == 0) "\r" else std.fmt.bufPrint(&buf, "\x1b[{d}F", .{rows}) catch "\r";
    CliContext.writeStdoutUnlocked(move, cli.io);
    cli.prompt_active = false;
    cli.prompt_cursor_row = 0;
}

fn lastDraftChar(draft: []const u8) usize {
    if (draft.len == 0) return 0;
    var at = draft.len - 1;
    while (at > 0 and draft[at] & 0xc0 == 0x80) at -= 1;
    return at;
}

fn completeDraftLength(draft: []const u8) usize {
    if (draft.len == 0) return 0;
    const last = lastDraftChar(draft);
    const expected = std.unicode.utf8ByteSequenceLength(draft[last]) catch return last;
    return if (draft.len - last < expected) last else draft.len;
}

test "working draft keeps complete UTF-8 characters" {
    try std.testing.expectEqual(@as(usize, 3), lastDraftChar("caf\xc3\xa9"));
    try std.testing.expectEqual(@as(usize, 3), completeDraftLength("caf\xc3"));
    try std.testing.expectEqual(@as(usize, 5), completeDraftLength("caf\xc3\xa9"));
}

fn submitWorkingInput(cli: *CliContext, line: []u8) void {
    var queued = false;
    defer if (!queued) cli.gpa.free(line);
    if (line[0] == '@') {
        if (std.mem.indexOfScalar(u8, line, ' ')) |space| {
            const target = line[1..space];
            const body = std.mem.trim(u8, line[space + 1 ..], " \t");
            if (target.len > 0 and body.len > 0 and !std.mem.eql(u8, target, cli.agent.name) and
                !std.mem.eql(u8, target, "all") and !std.mem.eql(u8, target, "*"))
            {
                const count = cli.hub.sendMessage("you", target, body) catch 0;
                if (count > 0) {
                    cli.out_mutex.lockUncancelable(cli.io);
                    defer cli.out_mutex.unlock(cli.io);
                    if (!cli.approval_active.load(.acquire)) {
                        const repaint = suspendWorkingComposerLocked(cli);
                        defer restoreWorkingComposerLocked(cli, repaint);
                        var msg: [256]u8 = undefined;
                        if (std.fmt.bufPrint(&msg, "  → Sent to @{s}\n", .{target})) |receipt| {
                            CliContext.writeStdoutUnlocked(receipt, cli.io);
                        } else |_| {}
                    }
                    return;
                }
            }
        }
    }

    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    cli.queued_input.append(cli.gpa, line) catch return;
    queued = true;
    drawWorkingComposerLocked(cli);
}

fn moveQueueSelection(queue_len: usize, current: ?usize, delta: i2) ?usize {
    if (queue_len == 0) return null;
    if (delta < 0) {
        if (current) |idx| {
            return if (idx > 0) idx - 1 else 0;
        }
        return queue_len - 1;
    } else {
        if (current) |idx| {
            return if (idx + 1 < queue_len) idx + 1 else null;
        }
        return 0;
    }
}

fn removeQueuedAtLocked(cli: *CliContext, idx: usize) bool {
    if (idx >= cli.queued_input.items.len) return false;
    const removed = cli.queued_input.orderedRemove(idx);
    cli.gpa.free(removed);
    if (cli.queued_input.items.len == 0) {
        cli.queue_selected = null;
    } else if (idx >= cli.queued_input.items.len) {
        cli.queue_selected = cli.queued_input.items.len - 1;
    } else {
        cli.queue_selected = idx;
    }
    return true;
}

fn popQueuedFront(cli: *CliContext) ?[]u8 {
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    if (cli.queued_input.items.len == 0) return null;
    const line = cli.queued_input.orderedRemove(0);
    if (cli.queued_input.items.len == 0) {
        cli.queue_selected = null;
    } else if (cli.queue_selected) |sel| {
        cli.queue_selected = if (sel == 0) null else sel - 1;
    }
    return line;
}

fn writeQueuedMessagesCard(
    gpa: std.mem.Allocator,
    w: *Io.Writer,
    items: []const []const u8,
    selected: ?usize,
    cols: usize,
    term_rows: usize,
) !usize {
    if (items.len == 0) return 0;

    const card_w = if (cols > 4) cols - 4 else 16;
    const inner_w = if (cols > 8) cols - 8 else 12;
    const eff_sel: ?usize = if (selected) |s| (if (s < items.len) s else items.len - 1) else null;
    const border_col = if (eff_sel != null) md.FG_ACCENT else md.FG_DIM;

    var title_buf: [96]u8 = undefined;
    const title = if (card_w >= 54)
        (if (eff_sel != null)
            std.fmt.bufPrint(&title_buf, "Queued ({d}) · ↑/↓ select · Backspace/Del remove · Esc back", .{items.len}) catch "Queued"
        else
            std.fmt.bufPrint(&title_buf, "Queued ({d}) · ↑/↓ select · Backspace/Del remove", .{items.len}) catch "Queued")
    else if (card_w >= 32)
        std.fmt.bufPrint(&title_buf, "Queued ({d}) · Del remove", .{items.len}) catch "Queued"
    else
        std.fmt.bufPrint(&title_buf, "Queued ({d})", .{items.len}) catch "Queued";

    var rows: usize = 0;
    try w.print("  {s}", .{border_col});
    try writeCardTopRule(w, title, card_w);
    try w.print("{s}\n", .{md.RESET});
    rows += 1;

    const compact = term_rows <= 16;
    const max_lines_per_item: usize = if (compact) 1 else 2;
    const budget = if (compact)
        @max(@as(usize, 1), term_rows -| 9)
    else
        @max(@as(usize, 2), (term_rows -| 9) / 2);
    const max_vis: usize = @min(@as(usize, 6), budget);
    const vis_count = @min(items.len, max_vis);
    const win_start: usize = if (eff_sel) |sel| blk: {
        if (sel >= vis_count) break :blk sel - vis_count + 1;
        break :blk 0;
    } else if (items.len > max_vis) items.len - max_vis else 0;

    if (win_start > 0) {
        try w.print("  {s}│{s}   {s}↑ {d} earlier queued{s}\n", .{ border_col, md.RESET, md.FG_DIM, win_start, md.RESET });
        rows += 1;
    }

    for (items[win_start .. win_start + vis_count], win_start..) |msg, idx| {
        const is_sel = (eff_sel != null and eff_sel.? == idx);
        var num_buf: [16]u8 = undefined;
        const num_str = std.fmt.bufPrint(&num_buf, "{d}.", .{idx + 1}) catch "?.";
        const prefix_cols = 2 + num_str.len + 1; // "› " or "  " + "N." + " "
        const hint = if (is_sel and inner_w >= 34) "  [Del]" else "";
        const msg_avail = if (inner_w > prefix_cols + hint.len + 1) inner_w - prefix_cols - hint.len - 1 else 8;

        var wrapped = try wrapTextUtf8(gpa, msg, msg_avail);
        defer wrapped.deinit(gpa);

        const line_count = @min(wrapped.items.len, max_lines_per_item);
        const has_more = wrapped.items.len > max_lines_per_item;

        const first_line = if (line_count > 0) wrapped.items[0] else "";
        const first_ell = if (line_count == 1 and has_more) "…" else "";
        if (is_sel) {
            try w.print("  {s}│{s} {s}{s}› {s} {s}{s}{s}{s}{s}", .{
                border_col, md.RESET, md.BG_SURFACE, md.BOLD ++ md.FG_ACCENT, num_str, md.RESET, md.BG_SURFACE, md.FG_HEADING, first_line, first_ell,
            });
            if (hint.len > 0) {
                const used = prefix_cols + utf8DisplayCols(first_line) + (if (first_ell.len > 0) @as(usize, 1) else 0) + hint.len;
                const pad = if (inner_w > used + 1) inner_w - used - 1 else 0;
                var p: usize = 0;
                while (p < pad) : (p += 1) try w.writeByte(' ');
                try w.print("{s}{s}", .{ md.FG_DIM, hint });
            }
            try w.print(" {s}\n", .{md.RESET});
        } else {
            try w.print("  {s}│{s}   {s}{s}{s} {s}{s}{s}{s}\n", .{
                border_col, md.RESET, md.FG_DIM, num_str, md.RESET, md.FG_TEXT, first_line, first_ell, md.RESET,
            });
        }
        rows += 1;

        if (line_count > 1) {
            const cont = wrapped.items[1];
            const ell = if (has_more) "…" else "";
            try w.print("  {s}│{s}   ", .{ border_col, md.RESET });
            var sp: usize = 0;
            while (sp < num_str.len + 1) : (sp += 1) try w.writeByte(' ');
            const cont_col = if (is_sel) md.FG_HEADING else md.FG_SECONDARY;
            try w.print("{s}{s}{s}{s}\n", .{ cont_col, cont, ell, md.RESET });
            rows += 1;
        }
    }

    const hidden_after = items.len - (win_start + vis_count);
    if (hidden_after > 0) {
        try w.print("  {s}│{s}   {s}↓ {d} more queued{s}\n", .{ border_col, md.RESET, md.FG_DIM, hidden_after, md.RESET });
        rows += 1;
    }

    try w.print("  {s}", .{border_col});
    try writeCardBottomRule(w, card_w);
    try w.print("{s}\n", .{md.RESET});
    rows += 1;
    return rows;
}

const WorkingEscape = enum {
    cancel,
    up,
    down,
    delete,
    other,
};

fn readWorkingEscape(fd: std.posix.fd_t) WorkingEscape {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((std.posix.poll(&fds, 25) catch 0) <= 0) return .cancel;
    var byte: [1]u8 = undefined;
    if ((std.posix.read(fd, &byte) catch 0) != 1) return .cancel;
    if (byte[0] == '[') {
        var seq: [16]u8 = undefined;
        var slen: usize = 0;
        while (slen < seq.len and (std.posix.poll(&fds, 10) catch 0) > 0) {
            if ((std.posix.read(fd, &byte) catch 0) != 1) break;
            seq[slen] = byte[0];
            slen += 1;
            if (byte[0] >= 0x40 and byte[0] <= 0x7e) break;
        }
        const s = seq[0..slen];
        if (std.mem.eql(u8, s, "A")) return .up;
        if (std.mem.eql(u8, s, "B")) return .down;
        if (std.mem.eql(u8, s, "3~")) return .delete;
        return .other;
    }
    if (byte[0] == 'O') {
        if ((std.posix.poll(&fds, 10) catch 0) > 0 and (std.posix.read(fd, &byte) catch 0) == 1) {
            if (byte[0] == 'A') return .up;
            if (byte[0] == 'B') return .down;
        }
        return .other;
    }
    return .other;
}

fn watchWorkingInput(cli: *CliContext, stop_flag: *std.atomic.Value(bool)) void {
    const fd = Io.File.stdin().handle;
    const orig_termios = setup: while (!stop_flag.load(.acquire)) {
        if (cli.approval_active.load(.acquire)) {
            Io.sleep(cli.io, Io.Duration.fromMilliseconds(30), .awake) catch {};
            continue;
        }
        cli.out_mutex.lockUncancelable(cli.io);
        defer cli.out_mutex.unlock(cli.io);
        if (cli.approval_active.load(.acquire)) continue;
        const saved = std.posix.tcgetattr(fd) catch return;
        var raw = saved;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;
        raw.cc[@backingInt(std.posix.V.MIN)] = 0;
        raw.cc[@backingInt(std.posix.V.TIME)] = 0;
        std.posix.tcsetattr(fd, .NOW, raw) catch return;
        cli.working_input = true;
        drawWorkingComposerLocked(cli);
        break :setup saved;
    } else return;
    defer {
        cli.out_mutex.lockUncancelable(cli.io);
        defer cli.out_mutex.unlock(cli.io);
        clearInlinePromptLocked(cli);
        cli.working_input = false;
        std.posix.tcsetattr(fd, .NOW, orig_termios) catch {};
    }

    var last_tick: u64 = 0;
    while (!stop_flag.load(.acquire)) {
        if (cli.approval_active.load(.acquire)) {
            Io.sleep(cli.io, Io.Duration.fromMilliseconds(30), .awake) catch {};
            continue;
        }
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if ((std.posix.poll(&fds, 30) catch 0) <= 0) {
            cli.out_mutex.lockUncancelable(cli.io);
            defer cli.out_mutex.unlock(cli.io);
            const ticks = workingTicks(cli);
            if (ticks != last_tick and !stop_flag.load(.acquire)) {
                repaintWorkingRuleLocked(cli, ticks);
                last_tick = ticks;
            }
            continue;
        }
        const submitted = input: {
            cli.out_mutex.lockUncancelable(cli.io);
            defer cli.out_mutex.unlock(cli.io);
            if (stop_flag.load(.acquire) or cli.approval_active.load(.acquire)) continue;
            var byte: [1]u8 = undefined;
            if ((std.posix.read(fd, &byte) catch 0) != 1) continue;
            const draft = &cli.working_draft;
            switch (byte[0]) {
                3 => requestTurnCancellationLocked(cli),
                27 => switch (readWorkingEscape(fd)) {
                    .cancel => {
                        if (cli.queue_selected != null) {
                            cli.queue_selected = null;
                        } else {
                            requestTurnCancellationLocked(cli);
                        }
                    },
                    .up => cli.queue_selected = moveQueueSelection(cli.queued_input.items.len, cli.queue_selected, -1),
                    .down => cli.queue_selected = moveQueueSelection(cli.queued_input.items.len, cli.queue_selected, 1),
                    .delete => {
                        if (cli.queue_selected) |sel| {
                            _ = removeQueuedAtLocked(cli, sel);
                        }
                    },
                    .other => continue,
                },
                8, 127 => {
                    if (cli.queue_selected) |sel| {
                        _ = removeQueuedAtLocked(cli, sel);
                    } else {
                        draft.shrinkRetainingCapacity(lastDraftChar(draft.items));
                    }
                },
                24 => { // Ctrl+X removes selected (or latest) queued message
                    if (cli.queue_selected) |sel| {
                        _ = removeQueuedAtLocked(cli, sel);
                    } else if (cli.queued_input.items.len > 0) {
                        _ = removeQueuedAtLocked(cli, cli.queued_input.items.len - 1);
                    }
                },
                21 => { // Ctrl+U
                    cli.queue_selected = null;
                    draft.clearRetainingCapacity();
                },
                '\r', '\n' => {
                    const trimmed = std.mem.trim(u8, draft.items, " \t");
                    if (trimmed.len == 0 or cli.queued_input.items.len >= 32) {
                        if (cli.queue_selected != null) {
                            cli.queue_selected = null;
                            drawWorkingComposerLocked(cli);
                        }
                        continue;
                    }
                    cli.queue_selected = null;
                    const line = cli.gpa.dupe(u8, trimmed) catch continue;
                    draft.clearRetainingCapacity();
                    drawWorkingComposerLocked(cli);
                    break :input line;
                },
                32...126, 128...255 => {
                    cli.queue_selected = null;
                    if (draft.items.len < 16 * 1024) draft.append(cli.gpa, byte[0]) catch {};
                },
                else => continue,
            }
            drawWorkingComposerLocked(cli);
            break :input null;
        };
        if (submitted) |line| submitWorkingInput(cli, line);
    }
}

// =============================================================================
// Plugin UI Backend (3-tier inline native-scrollback UI)
// =============================================================================

fn uiNotify(ctx_ptr: ?*anyopaque, level: ui.NotifyLevel, message: []const u8) void {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    if (cli.json_mode) return;
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    const had_prompt = cli.prompt_active;
    const saved_text = cli.prompt_text;
    const saved_cursor = cli.prompt_cursor;
    if (had_prompt) clearInlinePromptLocked(cli);
    const repaint = suspendWorkingComposerLocked(cli);
    defer restoreWorkingComposerLocked(cli, repaint);
    cli.flushMarkdownLocked();

    const icon_col = switch (level) {
        .info => md.FG_LINK,
        .warn => md.FG_ACCENT,
        .err => md.FG_RED,
    };
    const icon = switch (level) {
        .info => "ℹ",
        .warn => "▲",
        .err => "✗",
    };
    const line = if (cli.is_tty)
        std.fmt.allocPrint(cli.gpa, "  {s}{s}{s} {s}{s}{s}\n", .{ icon_col, icon, md.RESET, md.FG_SECONDARY, message, md.RESET }) catch return
    else
        std.fmt.allocPrint(cli.gpa, "  [{s}] {s}\n", .{ level.asString(), message }) catch return;
    defer cli.gpa.free(line);
    Io.File.stderr().writeStreamingAll(cli.io, line) catch {};
    if (had_prompt) renderInlinePromptLocked(cli, saved_text, saved_cursor);
}

fn readUiKeyTty(fd: std.posix.fd_t, out_buf: *[8]u8) ?[]const u8 {
    var b: [1]u8 = undefined;
    const n = std.posix.read(fd, &b) catch return null;
    if (n == 0) return null;
    return switch (b[0]) {
        3 => "ctrl+c",
        9 => "tab",
        10, 13 => "enter",
        32 => "space",
        127, 8 => "backspace",
        27 => blk: {
            var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            if ((std.posix.poll(&pfd, 25) catch 0) <= 0) break :blk "esc";
            var s1: [1]u8 = undefined;
            if ((std.posix.read(fd, &s1) catch 0) != 1) break :blk "esc";
            if (s1[0] != '[') break :blk "esc";
            var s2: [1]u8 = undefined;
            if ((std.posix.read(fd, &s2) catch 0) != 1) break :blk "esc";
            break :blk switch (s2[0]) {
                'A' => "up",
                'B' => "down",
                'C' => "right",
                'D' => "left",
                'Z' => "shift+tab",
                else => "esc",
            };
        },
        else => blk: {
            if (b[0] >= 32 and b[0] < 127) {
                out_buf[0] = b[0];
                break :blk out_buf[0..1];
            }
            break :blk null;
        },
    };
}

fn uiConfirmTty(ctx_ptr: ?*anyopaque, title: []const u8, message: []const u8) ?bool {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    const nested = beginModalInput(cli);
    defer endModalInput(cli, nested);
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return null;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.Io.sleep(cli.io, std.Io.Duration.fromMilliseconds(45), .awake) catch {};

    std.posix.tcsetattr(fd, .NOW, raw) catch return null;
    defer std.posix.tcsetattr(fd, .NOW, orig_termios) catch {};

    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    const had_prompt = cli.prompt_active and !cli.working_input;
    const saved_text = cli.prompt_text;
    const saved_cursor = cli.prompt_cursor;
    if (cli.prompt_active) clearInlinePromptLocked(cli);
    cli.flushMarkdownLocked();

    var selected: usize = 0; // 0 = Yes, 1 = No
    var drawn_rows: usize = 0;
    const cols = termCols();
    const card_w = if (cols > 4) cols - 4 else 16;
    const max_w = if (cols > 6) cols - 6 else 14;

    while (true) {
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        const redraw = drawn_rows > 0;
        if (redraw) beginInlineRedraw(&aw.writer, drawn_rows) catch break;
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardTopRule(&aw.writer, title, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        var rows: usize = 1;
        if (message.len > 0) {
            var mlines = wrapTextUtf8(cli.gpa, message, max_w) catch break;
            defer mlines.deinit(cli.gpa);
            for (mlines.items) |ml| {
                aw.writer.print("  {s}│{s} {s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_SECONDARY, ml, md.RESET }) catch {};
                rows += 1;
            }
        }
        const yes_pill = if (selected == 0) "\x1b[7m  Yes  \x1b[27m" else "  Yes  ";
        const no_pill = if (selected == 1) "\x1b[7m  No  \x1b[27m" else "  No  ";
        aw.writer.print("  {s}│{s} {s}{s}{s}  {s}{s}{s}   {s}(←/→, Enter, y/n, Esc){s}\n", .{
            md.FG_ACCENT, md.RESET, md.FG_GREEN, yes_pill, md.RESET, md.FG_RED, no_pill, md.RESET, md.FG_DIM, md.RESET,
        }) catch {};
        rows += 1;
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardBottomRule(&aw.writer, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        rows += 1;
        if (redraw and !cli.working_input) aw.writer.writeAll(sync_update_end) catch break;
        CliContext.writeStdoutUnlocked(aw.written(), cli.io);
        if (cli.working_input) drawComposerBelowModalLocked(cli, 0);
        if (redraw and cli.working_input) CliContext.writeStdoutUnlocked(sync_update_end, cli.io);
        drawn_rows = rows;

        var kbuf: [8]u8 = undefined;
        const key = readUiKeyTty(fd, &kbuf) orelse continue;
        if (std.mem.eql(u8, key, "left") or std.mem.eql(u8, key, "right") or std.mem.eql(u8, key, "tab")) {
            selected = 1 - selected;
        } else if (std.mem.eql(u8, key, "y") or std.mem.eql(u8, key, "Y")) {
            selected = 0;
            break;
        } else if (std.mem.eql(u8, key, "n") or std.mem.eql(u8, key, "N") or std.mem.eql(u8, key, "esc") or std.mem.eql(u8, key, "ctrl+c")) {
            selected = 1;
            break;
        } else if (std.mem.eql(u8, key, "enter")) {
            break;
        }
    }

    if (drawn_rows > 0) {
        var cbuf: [32]u8 = undefined;
        const clr = std.fmt.bufPrint(&cbuf, "\x1b[{d}A\r\x1b[J", .{drawn_rows}) catch "\r\x1b[J";
        CliContext.writeStdoutUnlocked(clr, cli.io);
    }
    if (had_prompt) renderInlinePromptLocked(cli, saved_text, saved_cursor);
    return selected == 0;
}

fn uiSelectTty(ctx_ptr: ?*anyopaque, title: []const u8, options: []const []const u8) ?usize {
    if (options.len == 0) return null;
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    const nested = beginModalInput(cli);
    defer endModalInput(cli, nested);
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return null;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.Io.sleep(cli.io, std.Io.Duration.fromMilliseconds(45), .awake) catch {};

    std.posix.tcsetattr(fd, .NOW, raw) catch return null;
    defer std.posix.tcsetattr(fd, .NOW, orig_termios) catch {};

    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    const had_prompt = cli.prompt_active and !cli.working_input;
    const saved_text = cli.prompt_text;
    const saved_cursor = cli.prompt_cursor;
    if (cli.prompt_active) clearInlinePromptLocked(cli);
    cli.flushMarkdownLocked();

    var selected: usize = 0;
    var cancelled = false;
    var drawn_rows: usize = 0;
    const cols = termCols();
    const card_w = if (cols > 4) cols - 4 else 16;
    const max_w = if (cols > 8) cols - 8 else 12;

    while (true) {
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        const redraw = drawn_rows > 0;
        if (redraw) beginInlineRedraw(&aw.writer, drawn_rows) catch break;
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardTopRule(&aw.writer, title, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        var rows: usize = 1;
        for (options, 0..) |opt, idx| {
            var olines = wrapTextUtf8(cli.gpa, opt, max_w) catch break;
            defer olines.deinit(cli.gpa);
            for (olines.items, 0..) |ol, oi| {
                if (idx == selected) {
                    const marker = if (oi == 0) "▸ " else "  ";
                    aw.writer.print("  {s}│{s} {s}{s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_HEADING, marker, ol, md.RESET }) catch {};
                } else {
                    aw.writer.print("  {s}│{s}   {s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_SECONDARY, ol, md.RESET }) catch {};
                }
                rows += 1;
            }
        }
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardBottomRule(&aw.writer, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        rows += 1;
        if (redraw and !cli.working_input) aw.writer.writeAll(sync_update_end) catch break;
        CliContext.writeStdoutUnlocked(aw.written(), cli.io);
        if (cli.working_input) drawComposerBelowModalLocked(cli, 0);
        if (redraw and cli.working_input) CliContext.writeStdoutUnlocked(sync_update_end, cli.io);
        drawn_rows = rows;

        var kbuf: [8]u8 = undefined;
        const key = readUiKeyTty(fd, &kbuf) orelse continue;
        if (std.mem.eql(u8, key, "up") or std.mem.eql(u8, key, "k")) {
            selected = if (selected == 0) options.len - 1 else selected - 1;
        } else if (std.mem.eql(u8, key, "down") or std.mem.eql(u8, key, "j") or std.mem.eql(u8, key, "tab")) {
            selected = (selected + 1) % options.len;
        } else if (std.mem.eql(u8, key, "enter")) {
            break;
        } else if (std.mem.eql(u8, key, "esc") or std.mem.eql(u8, key, "ctrl+c")) {
            cancelled = true;
            break;
        }
    }

    if (drawn_rows > 0) {
        var cbuf: [32]u8 = undefined;
        const clr = std.fmt.bufPrint(&cbuf, "\x1b[{d}A\r\x1b[J", .{drawn_rows}) catch "\r\x1b[J";
        CliContext.writeStdoutUnlocked(clr, cli.io);
    }
    if (had_prompt) renderInlinePromptLocked(cli, saved_text, saved_cursor);
    if (cancelled) return null;
    return selected;
}

fn uiInputTty(ctx_ptr: ?*anyopaque, gpa: std.mem.Allocator, title: []const u8, placeholder: []const u8) ?[]u8 {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    const nested = beginModalInput(cli);
    defer endModalInput(cli, nested);
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return null;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.Io.sleep(cli.io, std.Io.Duration.fromMilliseconds(45), .awake) catch {};

    std.posix.tcsetattr(fd, .NOW, raw) catch return null;
    defer std.posix.tcsetattr(fd, .NOW, orig_termios) catch {};

    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    const had_prompt = cli.prompt_active and !cli.working_input;
    const saved_text = cli.prompt_text;
    const saved_cursor = cli.prompt_cursor;
    if (cli.prompt_active) clearInlinePromptLocked(cli);
    cli.flushMarkdownLocked();

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var cancelled = false;
    var drawn_rows: usize = 0;
    const cols = termCols();
    const card_w = if (cols > 4) cols - 4 else 16;
    const max_w = if (cols > 8) cols - 8 else 12;

    while (true) {
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        const redraw = drawn_rows > 0;
        if (redraw) beginInlineRedraw(&aw.writer, drawn_rows) catch break;
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardTopRule(&aw.writer, title, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        var rows: usize = 1;
        if (text.items.len == 0) {
            var plines = wrapTextUtf8(cli.gpa, placeholder, max_w) catch break;
            defer plines.deinit(cli.gpa);
            for (plines.items) |pl| {
                aw.writer.print("  {s}│{s} {s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_DIM, pl, md.RESET }) catch {};
                rows += 1;
            }
        } else {
            var tlines = wrapTextUtf8(cli.gpa, text.items, max_w) catch break;
            defer tlines.deinit(cli.gpa);
            for (tlines.items, 0..) |tl, ti| {
                if (ti + 1 == tlines.items.len) {
                    aw.writer.print("  {s}│{s} {s}{s}{s}█\n", .{ md.FG_ACCENT, md.RESET, md.FG_HEADING, tl, md.RESET }) catch {};
                } else {
                    aw.writer.print("  {s}│{s} {s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_HEADING, tl, md.RESET }) catch {};
                }
                rows += 1;
            }
        }
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardBottomRule(&aw.writer, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        rows += 1;
        if (redraw and !cli.working_input) aw.writer.writeAll(sync_update_end) catch break;
        CliContext.writeStdoutUnlocked(aw.written(), cli.io);
        if (cli.working_input) drawComposerBelowModalLocked(cli, 0);
        if (redraw and cli.working_input) CliContext.writeStdoutUnlocked(sync_update_end, cli.io);
        drawn_rows = rows;

        var kbuf: [8]u8 = undefined;
        const key = readUiKeyTty(fd, &kbuf) orelse continue;
        if (std.mem.eql(u8, key, "enter")) {
            break;
        } else if (std.mem.eql(u8, key, "esc") or std.mem.eql(u8, key, "ctrl+c")) {
            cancelled = true;
            break;
        } else if (std.mem.eql(u8, key, "backspace")) {
            if (text.items.len > 0) _ = text.pop();
        } else if (std.mem.eql(u8, key, "space")) {
            text.append(gpa, ' ') catch {};
        } else if (key.len == 1) {
            text.append(gpa, key[0]) catch {};
        }
    }

    if (drawn_rows > 0) {
        var cbuf: [32]u8 = undefined;
        const clr = std.fmt.bufPrint(&cbuf, "\x1b[{d}A\r\x1b[J", .{drawn_rows}) catch "\r\x1b[J";
        CliContext.writeStdoutUnlocked(clr, cli.io);
    }
    if (had_prompt) renderInlinePromptLocked(cli, saved_text, saved_cursor);
    if (cancelled) return null;
    return text.toOwnedSlice(gpa) catch null;
}

fn uiCustomCardTty(
    ctx_ptr: ?*anyopaque,
    gpa: std.mem.Allocator,
    title: []const u8,
    initial_lines: []const []const u8,
    cb_ctx: ?*anyopaque,
    on_key: ui.CustomKeyCallback,
) anyerror!?[]u8 {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    const nested = beginModalInput(cli);
    defer endModalInput(cli, nested);
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return null;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.Io.sleep(cli.io, std.Io.Duration.fromMilliseconds(45), .awake) catch {};

    try std.posix.tcsetattr(fd, .NOW, raw);
    defer std.posix.tcsetattr(fd, .NOW, orig_termios) catch {};

    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    const had_prompt = cli.prompt_active and !cli.working_input;
    const saved_text = cli.prompt_text;
    const saved_cursor = cli.prompt_cursor;
    if (cli.prompt_active) clearInlinePromptLocked(cli);
    cli.flushMarkdownLocked();

    var cur_lines: std.ArrayList([]u8) = .empty;
    defer {
        for (cur_lines.items) |l| gpa.free(l);
        cur_lines.deinit(gpa);
    }
    for (initial_lines) |l| {
        try cur_lines.append(gpa, try gpa.dupe(u8, l));
    }

    var drawn_rows: usize = 0;
    var final_result: ?[]u8 = null;
    const cols = termCols();
    const card_w = if (cols > 4) cols - 4 else 16;
    const card_width = if (cols > 6) cols - 6 else 14;

    while (true) {
        if (drawn_rows > 0) {
            var cbuf: [32]u8 = undefined;
            const clr = std.fmt.bufPrint(&cbuf, "\x1b[{d}A\r\x1b[J", .{drawn_rows}) catch "\r\x1b[J";
            CliContext.writeStdoutUnlocked(clr, cli.io);
        }
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardTopRule(&aw.writer, title, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        var rows: usize = 1;
        for (cur_lines.items) |l| {
            var wlines = wrapTextUtf8(cli.gpa, l, card_width) catch break;
            defer wlines.deinit(cli.gpa);
            for (wlines.items) |wl| {
                aw.writer.print("  {s}│{s} {s}{s}\n", .{ md.FG_ACCENT, md.RESET, wl, md.RESET }) catch {};
                rows += 1;
            }
        }
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardBottomRule(&aw.writer, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        rows += 1;
        CliContext.writeStdoutUnlocked(aw.written(), cli.io);
        if (cli.working_input) drawComposerBelowModalLocked(cli, 0);
        drawn_rows = rows;

        var kbuf: [8]u8 = undefined;
        const key = readUiKeyTty(fd, &kbuf) orelse continue;
        if (std.mem.eql(u8, key, "ctrl+c")) {
            break;
        }
        // Clear card and release out_mutex before calling plugin key handler so nested ui/notify calls cannot deadlock or corrupt cursor tracking
        if (drawn_rows > 0) {
            var cbuf: [32]u8 = undefined;
            const clr = std.fmt.bufPrint(&cbuf, "\x1b[{d}A\r\x1b[J", .{drawn_rows}) catch "\r\x1b[J";
            CliContext.writeStdoutUnlocked(clr, cli.io);
            drawn_rows = 0;
        }
        cli.out_mutex.unlock(cli.io);
        const step_res = on_key(cb_ctx, gpa, key, card_width);
        cli.out_mutex.lockUncancelable(cli.io);

        var step = step_res catch break;
        if (step.done) {
            final_result = step.result_json;
            step.result_json = null;
            step.deinit(gpa);
            break;
        }
        // Replace rendered lines
        for (cur_lines.items) |l| gpa.free(l);
        cur_lines.clearRetainingCapacity();
        for (step.lines) |nl| {
            try cur_lines.append(gpa, nl);
        }
        if (step.lines.len > 0) gpa.free(step.lines);
        if (step.result_json) |rj| gpa.free(rj);
    }

    if (drawn_rows > 0) {
        var cbuf: [32]u8 = undefined;
        const clr = std.fmt.bufPrint(&cbuf, "\x1b[{d}A\r\x1b[J", .{drawn_rows}) catch "\r\x1b[J";
        CliContext.writeStdoutUnlocked(clr, cli.io);
    }
    if (had_prompt) renderInlinePromptLocked(cli, saved_text, saved_cursor);
    return final_result;
}

test "replaceTokenRange replaces @file and $skill tokens cleanly" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "check @src/m please");
    var cursor: usize = 12;

    try replaceTokenRange(gpa, &buf, &cursor, 6, 12, "@src/main.zig ");
    try std.testing.expectEqualStrings("check @src/main.zig  please", buf.items);
    try std.testing.expectEqual(@as(usize, 20), cursor);

    try std.testing.expect(containsIgnoreCase("src/config.zig", "CONF"));
    try std.testing.expect(!containsIgnoreCase("src/config.zig", "xyz"));
}

test "wrapTextUtf8 word-wraps and respects UTF-8 codepoint boundaries" {
    const gpa = std.testing.allocator;
    var lines = try wrapTextUtf8(gpa, "hello café world from badger", 11);
    defer lines.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), lines.items.len);
    try std.testing.expectEqualStrings("hello café", lines.items[0]);
    try std.testing.expectEqualStrings("world from", lines.items[1]);
    try std.testing.expectEqualStrings("badger", lines.items[2]);

    var hard = try wrapTextUtf8(gpa, "abcdefghij", 4);
    defer hard.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), hard.items.len);
    try std.testing.expectEqualStrings("abcd", hard.items[0]);
    try std.testing.expectEqualStrings("efgh", hard.items[1]);
    try std.testing.expectEqualStrings("ij", hard.items[2]);
}

test "submitted text aligns hard newlines and terminal wraps under the first text column" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeSubmittedText(gpa, &out.writer, "alpha beta gamma\n  next line\n界界界界界界界", md.FG_ACCENT, 22);

    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    for ([_][]const u8{ "  ┃ you  alpha beta", "  ┃      gamma", "  ┃        next line", "  ┃      界界界界界界", "  ┃      界" }) |expected| {
        const line = try sanitizeTerminalText(gpa, lines.next().?);
        defer gpa.free(line);
        try std.testing.expectEqualStrings(expected, line);
    }
    try std.testing.expectEqualStrings("", lines.next().?);
    try std.testing.expect(lines.next() == null);
}

test "layoutComposerText wraps text and tracks cursor row/col across UTF-8" {
    const gpa = std.testing.allocator;
    // "café12" = 6 display cols; width 4 -> ["café", "12"]
    // cursor at byte 5 ("café" is 5 bytes) -> row 1, col 4 + 0 + 1 = 5
    var lay = try layoutComposerText(gpa, "café12", 5, 4, 4);
    defer lay.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), lay.lines.items.len);
    try std.testing.expectEqualStrings("café", lay.lines.items[0]);
    try std.testing.expectEqualStrings("12", lay.lines.items[1]);
    try std.testing.expectEqual(@as(usize, 1), lay.cur_row);
    try std.testing.expectEqual(@as(usize, 5), lay.cur_col);

    // Mid-codepoint cursor inside 'é' (bytes 3..5) must stay on row 0 col 8 instead of jumping to end
    var lay_mid = try layoutComposerText(gpa, "café12", 4, 4, 4);
    defer lay_mid.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), lay_mid.cur_row);
    try std.testing.expectEqual(@as(usize, 8), lay_mid.cur_col);
}

test "moveCursorVertical navigates multiline composer text" {
    const text = "hello\nworld!\nend";
    // Line 1 col 3 ('l' in "world!") -> up to line 0 col 3 ('l' in "hello")
    try std.testing.expectEqual(@as(?usize, 3), moveCursorVertical(text, 9, -1));
    // Line 1 col 5 ('!' in "world!") -> down to line 2 clamped to end (len 16)
    try std.testing.expectEqual(@as(?usize, 16), moveCursorVertical(text, 11, 1));
    // Already on top/bottom line returns null (allows history cycling)
    try std.testing.expectEqual(@as(?usize, null), moveCursorVertical(text, 2, -1));
    try std.testing.expectEqual(@as(?usize, null), moveCursorVertical(text, 14, 1));
}

test "detectImageMime and unescapePastedPath handle quoted and escaped paths" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqualStrings("image/png", detectImageMime("/tmp/shot.PNG").?);
    try std.testing.expectEqualStrings("image/jpeg", detectImageMime("photo.jpeg").?);
    try std.testing.expect(detectImageMime("notes.txt") == null);

    const p1 = try unescapePastedPath(gpa, "'/Users/me/My\\ Screen.png'");
    defer gpa.free(p1);
    try std.testing.expectEqualStrings("/Users/me/My Screen.png", p1);
}

test "moveQueueSelection navigates queued messages and returns to composer" {
    try std.testing.expectEqual(@as(?usize, null), moveQueueSelection(0, null, -1));
    try std.testing.expectEqual(@as(?usize, 2), moveQueueSelection(3, null, -1));
    try std.testing.expectEqual(@as(?usize, 1), moveQueueSelection(3, 2, -1));
    try std.testing.expectEqual(@as(?usize, 0), moveQueueSelection(3, 0, -1));
    try std.testing.expectEqual(@as(?usize, 0), moveQueueSelection(3, null, 1));
    try std.testing.expectEqual(@as(?usize, 2), moveQueueSelection(3, 1, 1));
    try std.testing.expectEqual(@as(?usize, null), moveQueueSelection(3, 2, 1));
}

test "writeQueuedMessagesCard renders stacked messages with exact row count" {
    const gpa = std.testing.allocator;
    const items = [_][]const u8{
        "Fix error handling in src/provider.zig",
        "Add unit tests for queue removal",
        "Update README flags",
    };

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const rows = try writeQueuedMessagesCard(gpa, &aw.writer, &items, 1, 88, 24);
    const out = aw.written();

    var newlines: usize = 0;
    for (out) |c| {
        if (c == '\n') newlines += 1;
    }
    try std.testing.expectEqual(newlines, rows);
    try std.testing.expectEqual(@as(usize, 5), rows); // top + 3 items + bottom
    try std.testing.expect(std.mem.indexOf(u8, out, "Queued (3)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Fix error handling in src/provider.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "› 2.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[Del]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Update README flags") != null);
}

test "buildToolContentLines formats edit_file diff, bash output, and generic tools" {
    const gpa = std.testing.allocator;

    // edit_file diff
    var edit_lines = try buildToolContentLines(
        gpa,
        "edit_file",
        "{\"path\":\"src/a.zig\",\"old_string\":\"const x = 1;\\nconst y = 2;\",\"new_string\":\"const x = 10;\"}",
        "Edited src/a.zig",
        false,
    );
    defer deinitToolContentLines(gpa, &edit_lines);
    try std.testing.expectEqual(@as(usize, 3), edit_lines.items.len);
    try std.testing.expectEqual(ToolLineKind.diff_del, edit_lines.items[0].kind);
    try std.testing.expectEqualStrings("- const x = 1;", edit_lines.items[0].text);
    try std.testing.expectEqual(ToolLineKind.diff_del, edit_lines.items[1].kind);
    try std.testing.expectEqualStrings("- const y = 2;", edit_lines.items[1].text);
    try std.testing.expectEqual(ToolLineKind.diff_add, edit_lines.items[2].kind);
    try std.testing.expectEqualStrings("+ const x = 10;", edit_lines.items[2].text);

    // bash command + stdout + stderr (trailing [exit N] stripped)
    var bash_lines = try buildToolContentLines(
        gpa,
        "bash",
        "{\"command\":\"zig build test\"}",
        "All 42 tests passed.\n[stderr]\nwarn: unused var\n[exit 0]",
        false,
    );
    defer deinitToolContentLines(gpa, &bash_lines);
    try std.testing.expectEqual(@as(usize, 3), bash_lines.items.len);
    try std.testing.expectEqual(ToolLineKind.command, bash_lines.items[0].kind);
    try std.testing.expectEqualStrings("$ zig build test", bash_lines.items[0].text);
    try std.testing.expectEqual(ToolLineKind.normal, bash_lines.items[1].kind);
    try std.testing.expectEqualStrings("All 42 tests passed.", bash_lines.items[1].text);
    try std.testing.expectEqual(ToolLineKind.err, bash_lines.items[2].kind);
    try std.testing.expectEqualStrings("warn: unused var", bash_lines.items[2].text);

    // writeToolCallBlock produces clean non-TTY block with indented content
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeToolCallBlock(
        gpa,
        &aw.writer,
        false,
        80,
        "main",
        true,
        "edit_file",
        "{\"path\":\"src/a.zig\",\"old_string\":\"old\",\"new_string\":\"new\"}",
        "edit_file src/a.zig (ok)",
        "Edited src/a.zig",
        &.{},
        true,
        false,
    );
    const rendered = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "edit_file src/a.zig (ok)") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "| - old") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "| + new") != null);

    // sanitizeTerminalText strips ANSI CSI/OSC and charset escape sequences while preserving UTF-8
    const clean = try sanitizeTerminalText(gpa, "ok \x1b[31mred\x1b[0m \x1b(B\x1b]52;c;abc\x07café");
    defer gpa.free(clean);
    try std.testing.expectEqualStrings("ok red café", clean);

    // Long single line in read_file is capped instead of flooding scrollback
    const long_line: [400]u8 = @splat('a');
    var long_aw: Io.Writer.Allocating = .init(gpa);
    defer long_aw.deinit();
    try writeToolCallBlock(gpa, &long_aw.writer, false, 40, "main", true, "read_file", "{}", "read_file big.js (1/1 lines)", &long_line, &.{}, null, false);
    var long_rows: usize = 0;
    for (long_aw.written()) |c| {
        if (c == '\n') long_rows += 1;
    }
    try std.testing.expect(long_rows <= 5);
    try std.testing.expect(std.mem.indexOf(u8, long_aw.written(), "…") != null);

    // edit_file with many long removed lines still shows replacement (+ ) lines
    const big_edit_args =
        "{\"path\":\"src/x.zig\",\"old_string\":\"" ++
        "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n" ++
        "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n" ++
        "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n" ++
        "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n" ++
        "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n" ++
        "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++
        "\",\"new_string\":\"const replacement = true;\"}";
    var edit_aw: Io.Writer.Allocating = .init(gpa);
    defer edit_aw.deinit();
    try writeToolCallBlock(gpa, &edit_aw.writer, false, 40, "main", true, "edit_file", big_edit_args, "edit_file src/x.zig (ok)", "Edited", &.{}, null, false);
    try std.testing.expect(std.mem.indexOf(u8, edit_aw.written(), "| + const replacement = true;") != null);
}
