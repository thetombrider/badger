const std = @import("std");
const Io = std.Io;
const md = @import("markdown.zig");
const types = @import("types.zig");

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

pub fn sanitizeTerminalText(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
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

// The CLI still owns the shared text wrapper used by the composer.
pub fn writeToolCallBlock(
    comptime wrapTextUtf8: fn (std.mem.Allocator, []const u8, usize) std.mem.Allocator.Error!std.ArrayList([]const u8),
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

pub fn utf8DisplayCols(s: []const u8) usize {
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

pub fn writeRule(w: *Io.Writer, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) try w.writeAll("─");
}

pub fn writeCardTopRule(w: *Io.Writer, title: []const u8, total_width: usize) !void {
    try w.writeAll("╭─ ");
    const max_title = if (total_width > 6) total_width - 6 else 1;
    const clipped = truncateUtf8Safe(title, max_title);
    try w.writeAll(clipped);
    try w.writeByte(' ');
    const used = 4 + utf8DisplayCols(clipped);
    const rem = total_width -| used;
    try writeRule(w, rem);
}

pub fn writeCardBottomRule(w: *Io.Writer, total_width: usize) !void {
    try w.writeAll("╰");
    try writeRule(w, total_width -| 1);
}

pub fn truncateUtf8Safe(s: []const u8, max_cols: usize) []const u8 {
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

pub fn printRecentDetails(
    gpa: std.mem.Allocator,
    traces: []const types.ToolTrace,
    count: usize,
    cols: usize,
    ctx: ?*anyopaque,
    write: md.WriteFn,
) void {
    const total = traces.len;
    if (total == 0) {
        const empty = std.fmt.allocPrint(gpa, "\n  {s}(no tool traces yet){s}\n\n", .{ md.FG_DIM, md.RESET }) catch return;
        defer gpa.free(empty);
        write(ctx, empty);
        return;
    }

    const start = if (total > count) total - count else 0;
    const card_w = cols -| 4;
    const gutter = "  " ++ md.FG_DIM ++ "│" ++ md.RESET ++ " ";
    const out_gutter = gutter ++ "  " ++ md.FG_SECONDARY;

    var hdr_aw: Io.Writer.Allocating = .init(gpa);
    defer hdr_aw.deinit();
    var title_buf: [64]u8 = undefined;
    const title_txt = std.fmt.bufPrint(&title_buf, "Full tool output (last {d})", .{total - start}) catch "Full tool output";
    hdr_aw.writer.print("\n  {s}", .{md.FG_DIM}) catch {};
    writeCardTopRule(&hdr_aw.writer, title_txt, card_w) catch {};
    hdr_aw.writer.print("{s}\n", .{md.RESET}) catch {};
    write(ctx, hdr_aw.written());

    for (traces[start..]) |t| {
        var trace: Io.Writer.Allocating = .init(gpa);
        defer trace.deinit();
        const a_col = md.agentColor(t.agent_name);
        const header = std.fmt.allocPrint(gpa, "{s}{s}{s}{s} ", .{ gutter, a_col, t.agent_name, md.RESET }) catch continue;
        defer gpa.free(header);
        writeToolSummary(gpa, &trace.writer, header, t.summary, cols, gutter) catch continue;
        var lines = std.mem.splitScalar(u8, t.full_output, '\n');
        var shown: usize = 0;
        while (lines.next()) |l| : (shown += 1) {
            if (shown >= 18) {
                md.writeWrappedLine(gpa, &trace.writer, "… (output trimmed in detail preview)", cols -| 6, 0, out_gutter, out_gutter) catch {};
                break;
            }
            const safe = sanitizeTerminalText(gpa, l) catch break;
            defer gpa.free(safe);
            md.writeWrappedLine(gpa, &trace.writer, safe, cols -| 6, 0, out_gutter, out_gutter) catch break;
        }
        write(ctx, trace.written());
        if (std.fmt.allocPrint(gpa, "  {s}│{s}\n", .{ md.FG_DIM, md.RESET })) |separator| {
            defer gpa.free(separator);
            write(ctx, separator);
        } else |_| {}
    }

    var ftr_aw: Io.Writer.Allocating = .init(gpa);
    defer ftr_aw.deinit();
    ftr_aw.writer.print("  {s}", .{md.FG_DIM}) catch {};
    writeCardBottomRule(&ftr_aw.writer, card_w) catch {};
    ftr_aw.writer.print("{s}\n\n", .{md.RESET}) catch {};
    write(ctx, ftr_aw.written());
}

pub fn writeAskDelta(w: *Io.Writer, chunk: []const u8) !void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("delta");
    try jw.objectField("text");
    try jw.write(chunk);
    try jw.endObject();
    try w.writeByte('\n');
}

pub fn writeAskTool(w: *Io.Writer, agent_name: []const u8, tool_name: []const u8, summary: []const u8, is_error: bool) !void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("tool");
    try writeAskToolFields(&jw, agent_name, tool_name, summary, is_error);
    try jw.endObject();
    try w.writeByte('\n');
}

fn writeAskToolFields(jw: *std.json.Stringify, agent_name: []const u8, tool_name: []const u8, summary: []const u8, is_error: bool) !void {
    try jw.objectField("agent");
    try jw.write(agent_name);
    try jw.objectField("tool");
    try jw.write(tool_name);
    try jw.objectField("summary");
    try jw.write(summary);
    try jw.objectField("is_error");
    try jw.write(is_error);
}

pub const AskResult = struct {
    response: []const u8,
    provider: []const u8,
    model: []const u8,
    session_id: ?[]const u8,
    usage: types.Usage,
};

pub const AskResultFormat = union(enum) {
    json: []const types.ToolTrace,
    done,
};

pub fn writeAskResult(w: *Io.Writer, result: AskResult, format: AskResultFormat) !void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    if (format == .done) {
        try jw.objectField("type");
        try jw.write("done");
    }
    try jw.objectField("response");
    try jw.write(result.response);
    try jw.objectField("provider");
    try jw.write(result.provider);
    try jw.objectField("model");
    try jw.write(result.model);
    if (result.session_id) |sid| {
        try jw.objectField("session_id");
        try jw.write(sid);
    }
    try jw.objectField("usage");
    try jw.beginObject();
    try jw.objectField("prompt_tokens");
    try jw.write(result.usage.prompt_tokens);
    try jw.objectField("completion_tokens");
    try jw.write(result.usage.completion_tokens);
    try jw.objectField("total_tokens");
    try jw.write(result.usage.total_tokens);
    try jw.endObject();
    if (format == .json) {
        try jw.objectField("tool_calls");
        try jw.beginArray();
        for (format.json) |t| {
            try jw.beginObject();
            try writeAskToolFields(&jw, t.agent_name, t.name, t.summary, t.is_error);
            try jw.endObject();
        }
        try jw.endArray();
    }
    try jw.endObject();
    try w.writeByte('\n');
}

test "buildToolContentLines formats edit_file diff and bash output" {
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
}
