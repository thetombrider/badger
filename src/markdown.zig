const std = @import("std");
const Io = std.Io;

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
/// Buffers up to each newline so headings, bold, inline code, lists, and fenced code
/// blocks render cleanly without flicker or raw `**` / `##` artifacts.
pub const StreamRenderer = struct {
    gpa: std.mem.Allocator,
    is_tty: bool,
    line_buf: std.ArrayList(u8) = .empty,
    in_code_block: bool = false,
    has_output: bool = false,

    pub fn init(gpa: std.mem.Allocator, is_tty: bool) StreamRenderer {
        return .{ .gpa = gpa, .is_tty = is_tty };
    }

    pub fn deinit(self: *StreamRenderer) void {
        self.line_buf.deinit(self.gpa);
    }

    pub fn reset(self: *StreamRenderer) void {
        self.line_buf.clearRetainingCapacity();
        self.in_code_block = false;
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
                self.emitLine(self.line_buf.items, ctx, write_fn);
                self.line_buf.clearRetainingCapacity();
            } else if (c != '\r') {
                self.line_buf.append(self.gpa, c) catch {};
            }
        }
    }

    pub fn flush(self: *StreamRenderer, ctx: ?*anyopaque, write_fn: WriteFn) void {
        if (self.line_buf.items.len > 0) {
            if (self.is_tty) {
                self.emitLine(self.line_buf.items, ctx, write_fn);
            } else {
                write_fn(ctx, self.line_buf.items);
                write_fn(ctx, "\n");
            }
            self.line_buf.clearRetainingCapacity();
        }
    }

    fn emitLine(self: *StreamRenderer, line: []const u8, ctx: ?*anyopaque, write_fn: WriteFn) void {
        self.has_output = true;
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        const w = &aw.writer;

        const trimmed = std.mem.trimStart(u8, line, " ");

        // Fenced code blocks ```
        if (std.mem.startsWith(u8, trimmed, "```")) {
            if (!self.in_code_block) {
                self.in_code_block = true;
                const lang = std.mem.trim(u8, trimmed[3..], " \t");
                if (lang.len > 0) {
                    w.print("  {s}╭─ {s}{s}\n", .{ FG_DIM, lang, RESET }) catch return;
                } else {
                    w.print("  {s}╭────────────────────────{s}\n", .{ FG_DIM, RESET }) catch return;
                }
            } else {
                self.in_code_block = false;
                w.print("  {s}╰────────────────────────{s}\n", .{ FG_DIM, RESET }) catch return;
            }
            write_fn(ctx, aw.written());
            return;
        }

        if (self.in_code_block) {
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
                w.print("  {s}{s}{s}{s}\n", .{ BOLD, FG_HEADING, title, RESET }) catch return;
                write_fn(ctx, aw.written());
                return;
            }
        }

        // Unordered list items (- or *)
        if ((std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) and trimmed.len > 2) {
            const indent = line.len - trimmed.len;
            w.writeAll("  ") catch return;
            var s: usize = 0;
            while (s < indent) : (s += 1) w.writeByte(' ') catch return;
            w.print("{s}•{s} ", .{ FG_ACCENT, RESET }) catch return;
            renderInline(w, trimmed[2..]) catch return;
            w.writeByte('\n') catch return;
            write_fn(ctx, aw.written());
            return;
        }

        // Regular paragraph / numbered list line
        w.writeAll("  ") catch return;
        renderInline(w, line) catch return;
        w.writeByte('\n') catch return;
        write_fn(ctx, aw.written());
    }
};

fn renderInline(w: *Io.Writer, text: []const u8) !void {
    try w.writeAll(FG_TEXT);
    var i: usize = 0;
    while (i < text.len) {
        // Inline code: `...`
        if (text[i] == '`') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |end| {
                try w.print("{s}{s} {s} {s}{s}", .{ BG_CODE, FG_CODE, text[i + 1 .. end], RESET, FG_TEXT });
                i = end + 1;
                continue;
            }
        }
        // Bold: **...**
        if (i + 1 < text.len and text[i] == '*' and text[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, text, i + 2, "**")) |end| {
                try w.print("{s}{s}{s}{s}{s}", .{ BOLD, FG_HEADING, text[i + 2 .. end], RESET, FG_TEXT });
                i = end + 2;
                continue;
            }
        }
        try w.writeByte(text[i]);
        i += 1;
    }
    try w.writeAll(RESET);
}

test "StreamRenderer renders headings, bold, and inline code without raw markers" {
    const gpa = std.testing.allocator;
    var sr = StreamRenderer.init(gpa, true);
    defer sr.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    const Ctx = struct { alloc: std.mem.Allocator, buf: *std.ArrayList(u8) };
    var ctx: Ctx = .{ .alloc = gpa, .buf = &out };
    const writer = struct {
        fn w(p: ?*anyopaque, bytes: []const u8) void {
            const c: *Ctx = @ptrCast(@alignCast(p.?));
            c.buf.appendSlice(c.alloc, bytes) catch {};
        }
    }.w;

    sr.feed("## Summary\n**Done** with `zig build`\n", &ctx, writer);
    sr.flush(&ctx, writer);

    try std.testing.expect(std.mem.indexOf(u8, out.items, "## ") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "**") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Summary") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "zig build") != null);
}
