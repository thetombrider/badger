const std = @import("std");
const Writer = std.Io.Writer;

pub const Alignment = enum { left, center, right };

const reset = "\x1b[0m";
const border_color = "\x1b[38;2;115;115;125m";

/// Lay out a rectangular table, with the first row treated as a header.
/// `render_cell` supplies UTF-8 text with optional SGR styling.
pub fn render(
    gpa: std.mem.Allocator,
    w: *Writer,
    cells: []const []const u8,
    alignments: []const Alignment,
    term_cols: usize,
    render_cell: *const fn (*Writer, []const u8, bool) anyerror!void,
) !void {
    const cols = alignments.len;
    if (cols == 0 or cells.len == 0) return;
    std.debug.assert(cells.len % cols == 0);

    var styled: Writer.Allocating = .init(gpa);
    defer styled.deinit();
    const ends = try gpa.alloc(usize, cells.len);
    defer gpa.free(ends);
    const widths = try gpa.alloc(Column, cols);
    defer gpa.free(widths);
    @memset(widths, .{});
    for (cells, ends, 0..) |cell, *end, i| {
        const start = styled.written().len;
        try render_cell(&styled.writer, cell, i < cols);
        end.* = styled.written().len;
        widths[i % cols].measure(styled.written()[start..end.*]);
    }

    var min_width: usize = 0;
    for (widths) |col| min_width += col.width;
    const min_total = min_width + cols + 3; // borders and the two-space indent
    if (min_total > term_cols) return renderStacked(gpa, w, styled.written(), ends, widths, term_cols);

    const padding: usize = if (2 * cols <= term_cols - min_total) 1 else 0;
    var spare = term_cols - min_total - 2 * padding * cols;
    // Give each column room for a short label first, then distribute any
    // remaining width by relative demand. This keeps short names on one line
    // even next to columns of long prose.
    sizeColumns(widths, &spare, true);
    sizeColumns(widths, &spare, false);

    const cursors = try gpa.alloc(Cursor, cols);
    defer gpa.free(cursors);
    @memset(cursors, .{});
    defer for (cursors) |*cursor| cursor.style.deinit(gpa);

    try writeRule(w, widths, padding, "╭", "┬", "╮");
    var start: usize = 0;
    var row: usize = 0;
    while (row < cells.len) : (row += cols) {
        for (cursors, ends[row..][0..cols]) |*cursor, end| {
            cursor.pos = 0;
            cursor.style.clearRetainingCapacity();
            cursor.text = styled.written()[start..end];
            start = end;
        }
        while (true) {
            try w.writeAll("  ");
            try writeDivider(w);
            var more = false;
            for (cursors, widths, alignments) |*cursor, col, alignment| {
                const line = cursor.nextLine(col.width);
                const slack = col.width - line.width;
                const left = switch (alignment) {
                    .left => 0,
                    .center => slack / 2,
                    .right => slack,
                };
                try w.splatByteAll(' ', padding + left);
                try cursor.emit(gpa, w, line);
                try w.splatByteAll(' ', padding + slack - left);
                try writeDivider(w);
                more = more or cursor.pos < cursor.text.len;
            }
            try w.writeByte('\n');
            if (!more) break;
        }
        if (row + cols < cells.len) try writeRule(w, widths, padding, "├", "┼", "┤");
    }
    try writeRule(w, widths, padding, "╰", "┴", "╯");
}

const Column = struct {
    width: usize = 1,
    natural: usize = 1,

    fn measure(col: *Column, text: []const u8) void {
        var i: usize = 0;
        var width: usize = 0;
        var spaces: usize = 0;
        while (i < text.len) {
            const tok = token(text[i..]);
            i += tok.len;
            switch (tok.kind) {
                .sgr, .control => {},
                .newline => {
                    width = 0;
                    spaces = 0;
                },
                .space => {
                    spaces += 1;
                },
                .glyph => {
                    col.width = @max(col.width, tok.width);
                    width += tok.width + if (width > 0) spaces else 0;
                    spaces = 0;
                    col.natural = @max(col.natural, width);
                },
            }
        }
    }
};

fn sizeColumns(cols: []Column, spare: *usize, short_labels_only: bool) void {
    while (spare.* > 0) : (spare.* -= 1) {
        var best: ?*Column = null;
        var best_ratio: f64 = 0;
        for (cols) |*col| {
            const wanted = if (short_labels_only) @min(col.natural, 12) else col.natural;
            if (wanted <= col.width) continue;
            const ratio = @as(f64, @floatFromInt(wanted)) / @as(f64, @floatFromInt(col.width));
            if (ratio > best_ratio) {
                best = col;
                best_ratio = ratio;
            }
        }
        if (best) |col| col.width += 1 else break;
    }
}

fn writeRule(w: *Writer, cols: []const Column, padding: usize, left: []const u8, joint: []const u8, right: []const u8) !void {
    try w.writeAll("  " ++ border_color);
    try w.writeAll(left);
    for (cols, 0..) |col, i| {
        if (i > 0) try w.writeAll(joint);
        try w.splatBytesAll("─", col.width + 2 * padding);
    }
    try w.writeAll(right);
    try w.writeAll(reset ++ "\n");
}

fn writeDivider(w: *Writer) !void {
    try w.writeAll(border_color ++ "│" ++ reset);
}

/// When even a compact grid will not fit, stack cells in reading order.
fn renderStacked(
    gpa: std.mem.Allocator,
    w: *Writer,
    text: []const u8,
    ends: []const usize,
    cols: []const Column,
    term_cols: usize,
) !void {
    var widest_glyph: usize = 1;
    for (cols) |col| widest_glyph = @max(widest_glyph, col.width);
    const indent = @min(2, term_cols -| widest_glyph);
    const width = @max(widest_glyph, term_cols - indent);
    var cursor: Cursor = .{};
    defer cursor.style.deinit(gpa);
    var start: usize = 0;
    for (ends, 0..) |end, i| {
        if (i > 0 and i % cols.len == 0) {
            try w.splatByteAll(' ', indent);
            try w.writeAll(border_color);
            try w.splatBytesAll("─", @min(width, 24));
            try w.writeAll(reset ++ "\n");
        }
        cursor.pos = 0;
        cursor.style.clearRetainingCapacity();
        cursor.text = text[start..end];
        start = end;
        while (true) {
            try w.splatByteAll(' ', indent);
            try cursor.emit(gpa, w, cursor.nextLine(width));
            try w.writeByte('\n');
            if (cursor.pos == cursor.text.len) break;
        }
    }
}

pub fn displayWidth(text: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const tok = token(text[i..]);
        width += tok.width;
        i += tok.len;
    }
    return width;
}

/// Wrap one styled terminal line, reopening SGR styles after each prefix.
pub fn writeWrappedLine(
    gpa: std.mem.Allocator,
    w: *Writer,
    text: []const u8,
    width: usize,
    indent: usize,
    first_prefix: []const u8,
    continuation_prefix: []const u8,
) !void {
    var cursor: Cursor = .{ .text = text, .trim_edges = false };
    defer cursor.style.deinit(gpa);
    var prefix = first_prefix;
    while (true) {
        try w.splatByteAll(' ', indent);
        try w.writeAll(prefix);
        try cursor.emit(gpa, w, cursor.nextLine(@max(width, 2)));
        try w.writeAll(reset ++ "\n");
        if (cursor.pos == text.len) break;
        prefix = continuation_prefix;
    }
}

const Line = struct { start: usize, end: usize, next: usize, width: usize };

const Cursor = struct {
    text: []const u8 = "",
    pos: usize = 0,
    trim_edges: bool = true,
    // SGR since the last reset; restore after writing the unstyled border.
    style: std.ArrayList(u8) = .empty,

    fn skipSpaces(self: Cursor, at: usize) usize {
        var i = at;
        while (i < self.text.len) {
            const tok = token(self.text[i..]);
            switch (tok.kind) {
                .space, .sgr, .control => i += tok.len,
                .glyph, .newline => break,
            }
        }
        return i;
    }

    fn nextLine(self: Cursor, limit: usize) Line {
        const start = if (self.trim_edges) self.skipSpaces(self.pos) else self.pos;
        var i = start;
        var width: usize = 0;
        var gap: ?Line = null;
        var in_space = false;
        var saw_glyph = false;
        while (i < self.text.len) {
            const tok = token(self.text[i..]);
            switch (tok.kind) {
                .sgr, .control => {},
                .newline => {
                    if (self.trim_edges and in_space) {
                        var line = gap.?;
                        line.next = i + tok.len;
                        return line;
                    }
                    return .{ .start = start, .end = i, .next = i + tok.len, .width = width };
                },
                .space, .glyph => {
                    if (tok.kind == .space and !in_space and (self.trim_edges or saw_glyph)) {
                        var next = self.skipSpaces(i);
                        if (next < self.text.len and self.text[next] == '\n') next += 1;
                        gap = .{ .start = start, .end = i, .next = next, .width = width };
                    }
                    if (width + tok.width > limit) {
                        return gap orelse .{ .start = start, .end = i, .next = i, .width = width };
                    }
                    in_space = tok.kind == .space;
                    saw_glyph = saw_glyph or tok.kind == .glyph;
                    width += tok.width;
                },
            }
            i += tok.len;
        }
        if (self.trim_edges and in_space) return gap.?;
        return .{ .start = start, .end = i, .next = i, .width = width };
    }

    fn emit(self: *Cursor, gpa: std.mem.Allocator, w: *Writer, line: Line) !void {
        try self.writeStyled(gpa, null, self.text[self.pos..line.start]);
        if (line.end > line.start) {
            try w.writeAll(self.style.items);
            try self.writeStyled(gpa, w, self.text[line.start..line.end]);
            if (self.style.items.len > 0) try w.writeAll(reset);
        }
        try self.writeStyled(gpa, null, self.text[line.end..line.next]);
        self.pos = line.next;
    }

    fn writeStyled(self: *Cursor, gpa: std.mem.Allocator, writer: ?*Writer, text: []const u8) !void {
        var i: usize = 0;
        while (i < text.len) {
            const tok = token(text[i..]);
            const bytes = text[i..][0..tok.len];
            switch (tok.kind) {
                .sgr => {
                    if (std.mem.eql(u8, bytes, reset) or std.mem.eql(u8, bytes, "\x1b[m")) {
                        self.style.clearRetainingCapacity();
                    } else {
                        try self.style.appendSlice(gpa, bytes);
                    }
                    if (writer) |w| try w.writeAll(bytes);
                },
                .glyph => if (writer) |w| try w.writeAll(bytes),
                .space => if (writer) |w| try w.writeByte(' '),
                .newline, .control => {},
            }
            i += tok.len;
        }
    }
};

const Token = struct {
    kind: enum { glyph, sgr, space, newline, control },
    len: usize = 1,
    width: usize = 0,
};

fn token(bytes: []const u8) Token {
    const first = bytes[0];
    switch (first) {
        ' ', '\t' => return .{ .kind = .space, .width = 1 },
        '\n' => return .{ .kind = .newline },
        0x1b => {
            if (bytes.len >= 3 and bytes[1] == '[') {
                var i: usize = 2;
                while (i < bytes.len and (std.ascii.isDigit(bytes[i]) or bytes[i] == ';' or bytes[i] == ':')) : (i += 1) {}
                if (i < bytes.len and bytes[i] == 'm') return .{ .kind = .sgr, .len = i + 1 };
            }
            return .{ .kind = .control };
        },
        0...8, 11...26, 28...31, 127 => return .{ .kind = .control },
        33...126 => return .{ .kind = .glyph, .width = 1 },
        else => {},
    }
    const len = std.unicode.utf8ByteSequenceLength(first) catch return .{ .kind = .control };
    if (len > bytes.len) return .{ .kind = .control };
    const cp = std.unicode.utf8Decode(bytes[0..len]) catch return .{ .kind = .control };
    if (cp >= 0x80 and cp <= 0x9f) return .{ .kind = .control, .len = len };
    return .{ .kind = .glyph, .len = len, .width = glyphWidth(cp) };
}

fn glyphWidth(cp: u21) usize {
    // Common combining marks and double-width CJK/emoji. Ambiguous-width
    // characters are treated as narrow, as with most UTF-8 terminals.
    return switch (cp) {
        0x0300...0x036f,
        0x1ab0...0x1aff,
        0x1dc0...0x1dff,
        0x200b...0x200f,
        0x20d0...0x20ff,
        0x3099...0x309a,

        0xfe00...0xfe0f,
        0xfe20...0xfe2f,
        0x1f3fb...0x1f3ff,
        0xe0100...0xe01ef,
        => 0,
        0x1100...0x115f,
        0x2329...0x232a,
        0x2e80...0x303e,
        0x3040...0x3098,
        0x309b...0xa4cf,
        0xac00...0xd7a3,
        0xf900...0xfaff,
        0xfe10...0xfe19,
        0xfe30...0xfe6f,
        0xff01...0xff60,
        0xffe0...0xffe6,
        0x1f300...0x1f3fa,
        0x1f400...0x1faff,
        0x20000...0x3fffd,
        => 2,
        else => 1,
    };
}

fn plainCell(w: *Writer, text: []const u8, _: bool) anyerror!void {
    try w.writeAll(text);
}

fn testPlain(gpa: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    var i: usize = 0;
    while (i < text.len) {
        const tok = token(text[i..]);
        if (tok.kind != .sgr) try out.writer.writeAll(text[i..][0..tok.len]);
        i += tok.len;
    }
    return out.toOwnedSlice();
}

test "table column alignment and row separators" {
    const gpa = std.testing.allocator;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try render(gpa, &out.writer, &.{ "left", "center", "right", "x", "y", "z" }, &.{ .left, .center, .right }, 80, plainCell);
    const plain = try testPlain(gpa, out.written());
    defer gpa.free(plain);
    try std.testing.expectEqualStrings(
        \\  ╭──────┬────────┬───────╮
        \\  │ left │ center │ right │
        \\  ├──────┼────────┼───────┤
        \\  │ x    │   y    │     z │
        \\  ╰──────┴────────┴───────╯
        \\
    , plain);
}

test "wrapped styled text reopens styles after borders" {
    const gpa = std.testing.allocator;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try render(gpa, &out.writer, &.{ "\x1b[1mone two\x1b[0m", "\x1b[48;2;3;4;5mabcdef\x1b[0m" }, &.{.left}, 9, plainCell);
    const plain = try testPlain(gpa, out.written());
    defer gpa.free(plain);
    try std.testing.expectEqualStrings(
        \\  ╭─────╮
        \\  │ one │
        \\  │ two │
        \\  ├─────┤
        \\  │ abc │
        \\  │ def │
        \\  ╰─────╯
        \\
    , plain);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[1mtwo" ++ reset ++ " ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[48;2;3;4;5mdef" ++ reset ++ " ") != null);
}

test "narrow fallback preserves cells and compact grid fits wide characters" {
    const gpa = std.testing.allocator;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try render(gpa, &out.writer, &.{ "A", "B", "C", "D", "E", "F" }, &.{ .left, .left, .left }, 4, plainCell);
    const stacked = try testPlain(gpa, out.written());
    defer gpa.free(stacked);
    try std.testing.expectEqualStrings("  A\n  B\n  C\n  ──\n  D\n  E\n  F\n", stacked);

    out.clearRetainingCapacity();
    try render(gpa, &out.writer, &.{ "世界", "x\tx\x07\xc2\x9bz" }, &.{.left}, 6, plainCell);
    const compact = try testPlain(gpa, out.written());
    defer gpa.free(compact);
    try std.testing.expectEqualStrings("  ╭──╮\n  │世│\n  │界│\n  ├──┤\n  │x │\n  │xz│\n  ╰──╯\n", compact);
}
