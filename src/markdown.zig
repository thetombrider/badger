const std = @import("std");
const Io = std.Io;
const table = @import("markdown_table.zig");
pub const writeWrappedLine = table.writeWrappedLine;
pub const displayWidth = table.displayWidth;

// fx.sh / Geist-inspired truecolor palette
pub const RESET = "\x1b[0m";
pub const BOLD = "\x1b[1m";
pub const FG_TEXT = "\x1b[38;2;243;243;236m"; // #F3F3EC
pub const FG_HEADING = "\x1b[38;2;237;237;237m"; // #EDEDED
pub const FG_SECONDARY = "\x1b[38;2;161;161;161m"; // #A1A1A1
pub const FG_DIM = "\x1b[38;2;115;115;125m"; // #73737D
pub const FG_ACCENT = "\x1b[38;2;249;115;22m"; // #F97316 orange
pub const FG_LINK = "\x1b[38;2;82;168;255m"; // #52A8FF
pub const FG_GREEN = "\x1b[38;2;98;192;115m"; // #62C073
pub const FG_RED = "\x1b[38;2;255;97;102m"; // #FF6166
pub const FG_WARN = "\x1b[38;2;242;162;13m"; // #F2A20D
pub const BG_SURFACE = "\x1b[48;2;32;32;38m"; // #202026
pub const BG_CODE = "\x1b[48;2;38;38;46m"; // #26262E
pub const FG_CODE = "\x1b[38;2;218;222;233m"; // #DADEE9

pub const AGENT_COLORS: []const []const u8 = &.{
    "\x1b[38;2;82;168;255m", // #52A8FF blue
    "\x1b[38;2;191;122;240m", // #BF7AF0 purple
    "\x1b[38;2;247;95;143m", // #F75F8F pink
    "\x1b[38;2;10;199;180m", // #0AC7B4 teal
    "\x1b[38;2;242;162;13m", // #F2A20D amber
    "\x1b[38;2;98;192;115m", // #62C073 green
};

pub fn agentColor(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "main")) return FG_ACCENT;
    var h: usize = 0;
    for (name) |c| h = h *% 31 +% c;
    return AGENT_COLORS[h % AGENT_COLORS.len];
}

pub const WriteFn = *const fn (ctx: ?*anyopaque, bytes: []const u8) void;

/// Line-buffered streaming Markdown renderer for terminals.
/// Buffers individual lines, or a whole table to size its columns without rewriting scrollback.
pub const StreamRenderer = struct {
    gpa: std.mem.Allocator,
    is_tty: bool,
    get_terminal_cols: ?*const fn () usize = null,
    line_buf: std.ArrayList(u8) = .empty,
    table_buf: std.ArrayList(u8) = .empty,
    table_columns: usize = 0,
    code_fence: ?Fence = null,
    has_output: bool = false,

    pub fn init(gpa: std.mem.Allocator, is_tty: bool) StreamRenderer {
        return .{ .gpa = gpa, .is_tty = is_tty };
    }

    pub fn deinit(self: *StreamRenderer) void {
        self.line_buf.deinit(self.gpa);
        self.table_buf.deinit(self.gpa);
    }

    pub fn reset(self: *StreamRenderer) void {
        self.line_buf.clearRetainingCapacity();
        self.table_buf.clearRetainingCapacity();
        self.table_columns = 0;
        self.code_fence = null;
        self.has_output = false;
    }

    pub fn feed(self: *StreamRenderer, chunk: []const u8, ctx: ?*anyopaque, write_fn: WriteFn) void {
        if (!self.is_tty) {
            self.has_output = true;
            write_fn(ctx, chunk);
            return;
        }
        for (chunk) |c| {
            if (c == '\n') {
                self.processLine(self.line_buf.items, ctx, write_fn);
                self.line_buf.clearRetainingCapacity();
            } else if (c != '\r') {
                self.line_buf.append(self.gpa, c) catch {};
            }
        }
    }

    pub fn flush(self: *StreamRenderer, ctx: ?*anyopaque, write_fn: WriteFn) void {
        if (self.line_buf.items.len > 0) {
            self.processLine(self.line_buf.items, ctx, write_fn);
            self.line_buf.clearRetainingCapacity();
        }
        self.flushTable(ctx, write_fn);
    }

    fn processLine(self: *StreamRenderer, line: []const u8, ctx: ?*anyopaque, write_fn: WriteFn) void {
        if (self.code_fence != null) return self.emitLine(line, ctx, write_fn);

        const columns = tableColumnCount(line);
        if (self.table_buf.items.len > 0) {
            if (self.table_columns != 0) {
                if (columns != 0) {
                    if (self.bufferTableLine(line)) return;
                }
            } else if (columns != 0 and columns == tableColumnCount(self.table_buf.items[0 .. self.table_buf.items.len - 1])) {
                var separator = TableRow.init(line);
                while (separator.next()) |cell| {
                    if (tableAlignment(cell) == null) break;
                } else if (self.bufferTableLine(line)) {
                    self.table_columns = columns;
                    return;
                }
            }
            self.flushTable(ctx, write_fn);
        }
        if (columns != 0 and self.bufferTableLine(line)) return;
        self.emitLine(line, ctx, write_fn);
    }

    fn bufferTableLine(self: *StreamRenderer, line: []const u8) bool {
        self.table_buf.ensureUnusedCapacity(self.gpa, line.len + 1) catch return false;
        self.table_buf.appendSliceAssumeCapacity(line);
        self.table_buf.appendAssumeCapacity('\n');
        return true;
    }

    fn flushTable(self: *StreamRenderer, ctx: ?*anyopaque, write_fn: WriteFn) void {
        if (self.table_buf.items.len == 0) return;
        defer {
            self.table_buf.clearRetainingCapacity();
            self.table_columns = 0;
        }
        const text = self.table_buf.items[0 .. self.table_buf.items.len - 1];
        if (self.table_columns != 0) {
            var aw: Io.Writer.Allocating = .init(self.gpa);
            defer aw.deinit();
            const cols = if (self.get_terminal_cols) |get| get() else 80;
            if (renderTable(self.gpa, &aw.writer, text, self.table_columns, cols)) |_| {
                self.has_output = true;
                write_fn(ctx, aw.written());
                return;
            } else |_| {}
        }
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| self.emitLine(line, ctx, write_fn);
    }

    fn emitLine(self: *StreamRenderer, line: []const u8, ctx: ?*anyopaque, write_fn: WriteFn) void {
        self.has_output = true;
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        const w = &aw.writer;

        const trimmed = std.mem.trimStart(u8, line, " ");

        if (Fence.parse(trimmed)) |fence| {
            const info = std.mem.trim(u8, trimmed[fence.count..], " \t");
            if (self.code_fence) |open| {
                if (fence.marker == open.marker and fence.count >= open.count and info.len == 0) {
                    self.code_fence = null;
                    w.print("  {s}╰────────────────────────{s}\n", .{ FG_DIM, RESET }) catch return;
                    write_fn(ctx, aw.written());
                    return;
                }
            } else {
                self.code_fence = fence;
                if (info.len > 0) {
                    w.print("  {s}╭─ {s}{s}\n", .{ FG_DIM, info, RESET }) catch return;
                } else {
                    w.print("  {s}╭────────────────────────{s}\n", .{ FG_DIM, RESET }) catch return;
                }
                write_fn(ctx, aw.written());
                return;
            }
        }

        if (self.code_fence != null) {
            w.print("  {s}│{s} {s}{s}{s}\n", .{ FG_DIM, RESET, FG_CODE, line, RESET }) catch return;
            write_fn(ctx, aw.written());
            return;
        }

        // Empty line
        if (trimmed.len == 0) {
            w.writeByte('\n') catch return;
            write_fn(ctx, aw.written());
            return;
        }

        // Horizontal rule
        if (std.mem.eql(u8, trimmed, "---") or std.mem.eql(u8, trimmed, "***")) {
            w.print("  {s}────────────────────────────────────────{s}\n", .{ FG_DIM, RESET }) catch return;
            write_fn(ctx, aw.written());
            return;
        }

        // Headings (# / ## / ###)
        if (trimmed[0] == '#') {
            var hashes: usize = 0;
            while (hashes < trimmed.len and trimmed[hashes] == '#') : (hashes += 1) {}
            if (hashes < trimmed.len and trimmed[hashes] == ' ') {
                const title = std.mem.trim(u8, trimmed[hashes + 1 ..], " ");
                self.wrapInline(w, title, BOLD ++ FG_HEADING, 2, "", 0) catch return;
                write_fn(ctx, aw.written());
                return;
            }
        }

        // Keep the text column after the list marker on wrapped rows.
        const indent = 2 + line.len - trimmed.len;
        if ((std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) and trimmed.len > 2) {
            self.wrapInline(w, trimmed[2..], FG_TEXT, indent, FG_ACCENT ++ "•" ++ RESET ++ " ", 2) catch return;
        } else {
            const tail = std.mem.trimStart(u8, trimmed, "0123456789");
            const digits = trimmed.len - tail.len;
            if (digits > 0 and digits <= 9 and tail.len > 2 and (tail[0] == '.' or tail[0] == ')') and tail[1] == ' ') {
                const marker_len = digits + 2;
                self.wrapInline(w, tail[2..], FG_TEXT, indent, trimmed[0..marker_len], marker_len) catch return;
            } else {
                self.wrapInline(w, trimmed, FG_TEXT, indent, "", 0) catch return;
            }
        }
        write_fn(ctx, aw.written());
    }

    fn wrapInline(
        self: *StreamRenderer,
        w: *Io.Writer,
        text: []const u8,
        style: []const u8,
        indent: usize,
        marker: []const u8,
        marker_cols: usize,
    ) !void {
        const cols = if (self.get_terminal_cols) |get| get() else 80;
        var styled: Io.Writer.Allocating = .init(self.gpa);
        defer styled.deinit();
        try renderInlineStyled(&styled.writer, text, style);
        const continuation = try self.gpa.alloc(u8, marker_cols);
        defer self.gpa.free(continuation);
        @memset(continuation, ' ');
        const used_indent = @min(indent, cols -| (marker_cols + 2));
        try writeWrappedLine(self.gpa, w, styled.written(), cols -| (used_indent + marker_cols), used_indent, marker, continuation);
    }
};

const Fence = struct {
    marker: u8,
    count: usize,

    fn parse(text: []const u8) ?Fence {
        if (text.len < 3 or (text[0] != '`' and text[0] != '~')) return null;
        var count: usize = 1;
        while (count < text.len and text[count] == text[0]) : (count += 1) {}
        return if (count >= 3) .{ .marker = text[0], .count = count } else null;
    }
};

// The first and last pipes are optional. A backslash-escaped pipe belongs to the cell,
// including inside inline code (as in GFM).
const TableRow = struct {
    rest: ?[]const u8,
    saw_pipe: bool,

    fn init(line: []const u8) TableRow {
        const trimmed = std.mem.trim(u8, line, " \t");
        const leading = std.mem.startsWith(u8, trimmed, "|");
        return .{ .rest = if (leading) trimmed[1..] else trimmed, .saw_pipe = leading };
    }

    fn next(self: *TableRow) ?[]const u8 {
        const text = self.rest orelse return null;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            switch (text[i]) {
                '\\' => if (i + 1 < text.len) {
                    i += 1;
                },
                '|' => {
                    self.saw_pipe = true;
                    self.rest = if (i + 1 == text.len) null else text[i + 1 ..];
                    return std.mem.trim(u8, text[0..i], " \t");
                },
                else => {},
            }
        }
        self.rest = null;
        return std.mem.trim(u8, text, " \t");
    }
};

fn tableColumnCount(line: []const u8) usize {
    const trimmed = std.mem.trimStart(u8, line, " ");
    if (trimmed.len == 0 or line.len - trimmed.len >= 4 or Fence.parse(trimmed) != null) return 0;
    switch (trimmed[0]) {
        '>', '\t' => return 0,
        '#' => {
            const title = std.mem.trimStart(u8, trimmed, "#");
            if (title.len == 0 or title[0] == ' ' or title[0] == '\t') return 0;
        },
        '-', '+', '*' => if (trimmed.len > 1 and (trimmed[1] == ' ' or trimmed[1] == '\t')) return 0,
        '0'...'9' => {
            const tail = std.mem.trimStart(u8, trimmed, "0123456789");
            if (tail.len >= 2 and (tail[0] == '.' or tail[0] == ')') and (tail[1] == ' ' or tail[1] == '\t')) return 0;
        },
        else => {},
    }
    var row = TableRow.init(line);
    var count: usize = 0;
    while (row.next() != null) count += 1;
    return if (row.saw_pipe) count else 0;
}

fn tableAlignment(cell: []const u8) ?table.Alignment {
    const left = std.mem.startsWith(u8, cell, ":");
    const right = std.mem.endsWith(u8, cell, ":");
    const start: usize = @intFromBool(left);
    const end = cell.len - @intFromBool(right);
    if (start >= end) return null;
    for (cell[start..end]) |c| if (c != '-') return null;
    return if (right) (if (left) .center else .right) else .left;
}

fn renderTable(gpa: std.mem.Allocator, w: *Io.Writer, text: []const u8, columns: usize, terminal_cols: usize) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header = lines.next().?;
    var separator = TableRow.init(lines.next().?);
    const alignments = try alloc.alloc(table.Alignment, columns);
    for (alignments) |*alignment| alignment.* = tableAlignment(separator.next().?).?;

    var cells: std.ArrayList([]const u8) = .empty;
    var line: ?[]const u8 = header;
    while (line) |raw| : (line = lines.next()) {
        var row = TableRow.init(raw);
        for (0..columns) |_| {
            const cell = row.next() orelse "";
            try cells.append(alloc, if (std.mem.indexOf(u8, cell, "\\|") != null)
                try std.mem.replaceOwned(u8, alloc, cell, "\\|", "|")
            else
                cell);
        }
    }
    try table.render(gpa, w, cells.items, alignments, terminal_cols, renderTableCell);
}

fn renderTableCell(w: *Io.Writer, text: []const u8, header: bool) anyerror!void {
    const style = if (header) BOLD ++ FG_HEADING else FG_TEXT;
    try renderInlineStyled(w, text, style);
}

fn renderInlineStyled(w: *Io.Writer, text: []const u8, style: []const u8) !void {
    try w.writeAll(style);
    var i: usize = 0;
    while (i < text.len) {
        // Inline code: `...`
        if (text[i] == '`') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |end| {
                try w.print("{s}{s} {s} {s}{s}", .{ BG_CODE, FG_CODE, text[i + 1 .. end], RESET, style });
                i = end + 1;
                continue;
            }
        }
        // Bold: **...**
        if (i + 1 < text.len and text[i] == '*' and text[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, text, i + 2, "**")) |end| {
                try w.print("{s}{s}{s}{s}{s}", .{ BOLD, FG_HEADING, text[i + 2 .. end], RESET, style });
                i = end + 2;
                continue;
            }
        }
        try w.writeByte(text[i]);
        i += 1;
    }
    try w.writeAll(RESET);
}

const TestOutput = struct {
    fn write(ctx: ?*anyopaque, bytes: []const u8) void {
        const out: *Io.Writer.Allocating = @ptrCast(@alignCast(ctx.?));
        out.writer.writeAll(bytes) catch unreachable;
    }
};

test "terminal prose and list continuations align and preserve styles" {
    const gpa = std.testing.allocator;
    var sr = StreamRenderer.init(gpa, true);
    defer sr.deinit();
    sr.get_terminal_cols = struct {
        fn get() usize {
            return 16;
        }
    }.get;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    sr.feed("**alpha beta gamma** delta\n  - one two three four\n12. alpha beta gamma\n", &out, TestOutput.write);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "  " ++ FG_TEXT ++ BOLD ++ FG_HEADING ++ "alpha beta"));
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "  " ++ FG_TEXT ++ BOLD ++ FG_HEADING ++ "gamma"));
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "    " ++ FG_ACCENT ++ "•" ++ RESET ++ " " ++ FG_TEXT ++ "one two"));
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "      " ++ FG_TEXT ++ "three four"));
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "  12. " ++ FG_TEXT ++ "alpha beta"));
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "      " ++ FG_TEXT ++ "gamma"));
    try std.testing.expectEqualStrings("", lines.next().?);
    try std.testing.expect(lines.next() == null);
}

test "StreamRenderer renders headings, bold, and inline code without raw markers" {
    const gpa = std.testing.allocator;
    var sr = StreamRenderer.init(gpa, true);
    defer sr.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    sr.feed("## Summary\n**Done** with `zig build`\n", &out, TestOutput.write);
    sr.flush(&out, TestOutput.write);

    try std.testing.expect(std.mem.indexOf(u8, out.written(), "## ") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "**") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Summary") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "zig build") != null);
}

test "streamed table wraps cells, retains inline styling and flushes before prose" {
    const gpa = std.testing.allocator;
    var sr = StreamRenderer.init(gpa, true);
    defer sr.deinit();
    sr.get_terminal_cols = struct {
        fn cols() usize {
            return 56;
        }
    }.cols;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    sr.feed("Intro\n| Plugin | Come lo usi | Perché è utile |\n|---| :", &out, TestOutput.write);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Intro") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Plugin") == null);
    sr.feed("---: | ---: |\n| **Check Runner** | `/check` lancia i controlli configurati | Vedi cosa è passato. |\n", &out, TestOutput.write);
    sr.feed("| Commit Prep | `a\\|b` | Evita il git add alla cieca. |\n## Dopo | il riepilogo\n", &out, TestOutput.write);

    const rendered = out.written();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "╭") != null);
    const end = std.mem.indexOf(u8, rendered, "╰").?;
    try std.testing.expect(std.mem.indexOf(u8, rendered[end..], "Dopo | il riepilogo") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, BOLD ++ FG_HEADING ++ "Check Runner") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, BG_CODE ++ FG_CODE ++ "/check") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "a|b") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "|---|") == null);
}

test "table supports optional outer pipes and an unterminated final row" {
    const gpa = std.testing.allocator;
    var sr = StreamRenderer.init(gpa, true);
    defer sr.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    sr.feed("Name | Value\n:--- | ---:\n| short |\n| long | 42 | ignored |", &out, TestOutput.write);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    sr.flush(&out, TestOutput.write);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "short") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "42") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ignored") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "╰") != null);

    const flushed_len = out.written().len;
    sr.flush(&out, TestOutput.write);
    try std.testing.expectEqual(flushed_len, out.written().len);
}

test "invalid tables, fenced code and non-terminal output are not formatted as tables" {
    const gpa = std.testing.allocator;
    var sr = StreamRenderer.init(gpa, true);
    defer sr.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const text = "| A | B |\n| --- |\n\n~~~~md\n~~~\n| C | D |\n| --- | --- |\n~~~~\nLast | Candidate";

    sr.feed(text, &out, TestOutput.write);
    sr.flush(&out, TestOutput.write);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "| A | B |") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "| --- | --- |") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Last | Candidate") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "╰─┴") == null);

    sr.reset();
    sr.is_tty = false;
    out.clearRetainingCapacity();
    sr.feed(text, &out, TestOutput.write);
    sr.flush(&out, TestOutput.write);
    try std.testing.expectEqualStrings(text, out.written());
}
