const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const ipc = @import("../ipc_bus.zig");
const md = @import("../markdown.zig");
const output = @import("../output.zig");
const types = @import("../types.zig");
const ui = @import("../ui.zig");

const utf8DisplayCols = output.utf8DisplayCols;
const writeRule = output.writeRule;
const writeCardTopRule = output.writeCardTopRule;
const writeCardBottomRule = output.writeCardBottomRule;
const sanitizeTerminalText = output.sanitizeTerminalText;
const truncateUtf8Safe = output.truncateUtf8Safe;

fn writeStdoutUnlocked(bytes: []const u8, io: Io) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

/// Owns the composer snapshot and the mutex shared by input, output, and modals.
/// The idle editor owns the draft and attachments while no working watcher is running.
pub const TerminalUi = struct {
    gpa: std.mem.Allocator,
    io: Io,
    out_mutex: Io.Mutex = .init,
    git_branch: ?[]u8 = null,
    working_input: bool = false,
    working_started_ns: i128 = 0,
    cancelling_started_ns: ?i128 = null,
    working_total_tokens: u64 = 0,
    working_draft: std.ArrayList(u8) = .empty,
    queued_input: std.ArrayList([]u8) = .empty,
    queue_selected: ?usize = null,
    pending_images: std.ArrayList(types.ImageAttachment) = .empty,
    prompt_active: bool = false,
    prompt_cursor_row: usize = 0,
    // Display width of each prompt row above the cursor, then the cursor's column in its own row.
    prompt_row_widths: std.ArrayList(usize) = .empty,
    // Keep the menu's footprint until the prompt is cleared or resized.
    prompt_menu_extent: usize = 0,
    prompt_top_padding: usize = 0,
    working_rule_up: usize = 0,
    prompt_size: TerminalSize = .{},
    prompt_text: []const u8 = "",
    prompt_cursor: usize = 0,
    slash_menu_idx: usize = 0,
    slash_menu_dismissed: bool = false,

    pub fn deinit(self: *TerminalUi) void {
        if (self.git_branch) |branch| self.gpa.free(branch);
        if (self.prompt_text.len > 0) self.gpa.free(self.prompt_text);
        self.prompt_row_widths.deinit(self.gpa);
        self.working_draft.deinit(self.gpa);
        for (self.queued_input.items) |line| self.gpa.free(line);
        self.queued_input.deinit(self.gpa);
        self.clearPendingImages();
        self.pending_images.deinit(self.gpa);
    }

    pub fn clearPendingImages(self: *TerminalUi) void {
        for (self.pending_images.items) |*img| img.deinit(self.gpa);
        self.pending_images.clearRetainingCapacity();
    }

    pub fn clearInlinePrompt(terminal: *TerminalUi) void {
        terminal.out_mutex.lockUncancelable(terminal.io);
        defer terminal.out_mutex.unlock(terminal.io);
        terminal.clearInlinePromptLocked();
    }

    fn promptRowsAboveCursor(terminal: *const TerminalUi) usize {
        const rows = if (terminal.prompt_row_widths.items.len == 0)
            terminal.prompt_cursor_row
        else
            reflowedRowsAboveCursor(terminal.prompt_row_widths.items, stdoutCols());
        return terminal.prompt_top_padding + rows;
    }

    pub fn clearInlinePromptLocked(terminal: *TerminalUi) void {
        if (!terminal.prompt_active) return;
        var erase_buf: [32]u8 = undefined;
        writeStdoutUnlocked(inlinePromptErase(&erase_buf, terminal.promptRowsAboveCursor()), terminal.io);
        terminal.prompt_active = false;
        terminal.prompt_cursor_row = 0;
        terminal.prompt_menu_extent = 0;
        terminal.prompt_top_padding = 0;
    }

    pub fn workingTicks(terminal: *const TerminalUi) u64 {
        const started = terminal.cancelling_started_ns orelse terminal.working_started_ns;
        const elapsed = @max(0, Io.Clock.awake.now(terminal.io).nanoseconds - started);
        return @intCast(@divTrunc(elapsed, working_tick_ms * std.time.ns_per_ms));
    }

    pub fn popQueuedFront(terminal: *TerminalUi) ?[]u8 {
        terminal.out_mutex.lockUncancelable(terminal.io);
        defer terminal.out_mutex.unlock(terminal.io);
        if (terminal.queued_input.items.len == 0) return null;
        const line = terminal.queued_input.orderedRemove(0);
        if (terminal.queued_input.items.len == 0) {
            terminal.queue_selected = null;
        } else if (terminal.queue_selected) |sel| {
            terminal.queue_selected = if (sel == 0) null else sel - 1;
        }
        return line;
    }
};

pub const IdleDetails = struct {
    model: []const u8,
    total_tokens: u64,
};

/// Live data supplied by the caller. Rendering and its callbacks run under
/// TerminalUi.out_mutex; buildMenu is also used by the idle editor outside the lock.
pub const Prompt = struct {
    terminal: *TerminalUi,
    agent_name: []const u8,
    hub: *ipc.IpcBus,
    ui_host: *ui.UiHost,
    modal_active: *const bool, // Read under terminal.out_mutex.
    picker_active: *const bool,
    cancel_flag: *std.atomic.Value(bool),
    ctx: *anyopaque,
    idleDetails: *const fn (*anyopaque) IdleDetails,
    buildMenu: *const fn (*anyopaque, []const u8, usize, bool) ComposerMenu,

    pub fn renderInlinePrompt(self: Prompt, text: []const u8, cursor: usize) void {
        const terminal = self.terminal;
        terminal.out_mutex.lockUncancelable(terminal.io);
        defer terminal.out_mutex.unlock(terminal.io);
        self.renderInlinePromptLocked(text, cursor);
    }

    pub fn renderInlinePromptLocked(self: Prompt, text: []const u8, cursor: usize) void {
        self.renderInlinePromptAtSizeLocked(text, cursor, termSize());
    }

    pub fn refreshInlinePromptOnResizeLocked(self: Prompt) bool {
        const terminal = self.terminal;
        if (!terminal.prompt_active or self.picker_active.* or self.modal_active.*) return false;
        const size = termSize();
        if (std.meta.eql(terminal.prompt_size, size)) return false;
        self.renderInlinePromptAtSizeLocked(terminal.prompt_text, terminal.prompt_cursor, size);
        return true;
    }

    fn renderInlinePromptAtSizeLocked(self: Prompt, text: []const u8, cursor: usize, size: TerminalSize) void {
        const terminal = self.terminal;
        const cols = size.cols;
        const idle = if (terminal.working_input) null else self.idleDetails(self.ctx);
        const total_tokens = if (idle) |details| details.total_tokens else terminal.working_total_tokens;
        const tok_str = formatTokens(terminal.gpa, total_tokens);
        defer terminal.gpa.free(tok_str);

        // Collect live peer status dots for the footer.
        var peer_aw: Io.Writer.Allocating = .init(terminal.gpa);
        defer peer_aw.deinit();
        if (self.hub.listPeers()) |peers_val| {
            var peers = peers_val;
            defer {
                for (peers.items) |*p| p.deinit(terminal.gpa);
                peers.deinit(terminal.gpa);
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

        const plugin_status = self.ui_host.formatStatusesAlloc(terminal.gpa) catch null;
        defer if (plugin_status) |ps| terminal.gpa.free(ps);

        const footer_base = if (terminal.working_input) blk: {
            if (terminal.queue_selected != null) {
                break :blk std.fmt.allocPrint(
                    terminal.gpa,
                    "{s} · ↑/↓ select · Backspace/Del remove · Esc composer",
                    .{tok_str},
                ) catch return;
            } else if (terminal.queued_input.items.len > 0) {
                break :blk std.fmt.allocPrint(
                    terminal.gpa,
                    "{s} · Enter queue · ↑/↓ edit queue · Esc cancel",
                    .{tok_str},
                ) catch return;
            } else {
                break :blk std.fmt.allocPrint(
                    terminal.gpa,
                    "{s} · Type to queue next message · Esc cancel",
                    .{tok_str},
                ) catch return;
            }
        } else if (peer_aw.written().len > 0)
            std.fmt.allocPrint(
                terminal.gpa,
                "{s} · {s} · Ctrl+J newline · Ctrl+V image · Ctrl+O details · /help",
                .{ tok_str, peer_aw.written() },
            ) catch return
        else
            std.fmt.allocPrint(
                terminal.gpa,
                "{s} · {s} · Ctrl+J newline · Ctrl+V image · Ctrl+O details · /help",
                .{ idle.?.model, tok_str },
            ) catch return;
        defer terminal.gpa.free(footer_base);

        var footer_aw: Io.Writer.Allocating = .init(terminal.gpa);
        defer footer_aw.deinit();
        if (terminal.git_branch) |branch| footer_aw.writer.print("⎇ {s} · ", .{branch}) catch return;
        footer_aw.writer.writeAll(footer_base) catch return;
        if (plugin_status) |ps| {
            if (ps.len > 0) footer_aw.writer.print(" · {s}", .{ps}) catch return;
        }
        const footer_raw = footer_aw.written();
        const max_footer = if (cols > 4) cols - 4 else 16;

        const a_col = md.agentColor(self.agent_name);

        var menu: ComposerMenu = if (terminal.working_input) .{} else self.buildMenu(self.ctx, text, cursor, terminal.slash_menu_dismissed);
        defer menu.deinit(terminal.gpa);

        var aw: Io.Writer.Allocating = .init(terminal.gpa);
        defer aw.deinit();
        const redraw = terminal.prompt_active;
        if (redraw) beginInlineRedraw(&aw.writer, terminal.promptRowsAboveCursor()) catch return;
        const frame_start = aw.written().len;
        var card_rows: usize = 0;

        // Persistent plugin widgets (Tier 1) rendered above the composer when no autocomplete menu is open
        if (menu.items.items.len == 0) {
            if (self.ui_host.snapshotWidgetLines(terminal.gpa)) |wlines| {
                defer {
                    for (wlines) |l| terminal.gpa.free(l);
                    if (wlines.len > 0) terminal.gpa.free(wlines);
                }
                const max_wline = if (cols > 6) cols - 6 else 16;
                for (wlines) |wl| {
                    var wrapped = wrapTextUtf8(terminal.gpa, wl, max_wline) catch continue;
                    defer wrapped.deinit(terminal.gpa);
                    for (wrapped.items) |part| {
                        aw.writer.print("  {s}│{s} {s}{s}{s}\n", .{ md.FG_DIM, md.RESET, md.FG_SECONDARY, part, md.RESET }) catch {};
                        card_rows += 1;
                    }
                }
            } else |_| {}

            if (terminal.queued_input.items.len > 0) {
                card_rows += writeQueuedMessagesCard(terminal.gpa, &aw.writer, terminal.queued_input.items, terminal.queue_selected, cols, size.rows) catch 0;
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
        if (terminal.working_input) {
            writeWorkingRule(&aw.writer, rule_w, terminal.workingTicks(), self.cancel_flag.load(.acquire)) catch return;
        } else {
            aw.writer.print("  {s}", .{md.FG_DIM}) catch return;
            writeRule(&aw.writer, rule_w) catch return;
            aw.writer.writeAll(md.RESET) catch return;
        }
        aw.writer.writeByte('\n') catch return;
        card_rows += 1;

        // Attached image chips (if any)
        if (terminal.pending_images.items.len > 0) {
            var chip_aw: Io.Writer.Allocating = .init(terminal.gpa);
            defer chip_aw.deinit();
            for (terminal.pending_images.items, 0..) |img, idx| {
                if (idx > 0) chip_aw.writer.writeAll("  ") catch {};
                chip_aw.writer.print("[Image #{d}: {s}]", .{ idx + 1, img.label }) catch {};
            }
            var chip_lines = wrapTextUtf8(terminal.gpa, chip_aw.written(), if (cols > 6) cols - 6 else 12) catch return;
            defer chip_lines.deinit(terminal.gpa);
            for (chip_lines.items) |cl| {
                aw.writer.print("  {s}┃{s} {s}{s}{s}\n", .{ a_col, md.RESET, md.FG_ACCENT, cl, md.RESET }) catch return;
                card_rows += 1;
            }
        }

        // Prefix "  ┃ " occupies 4 display columns
        const content_w = if (cols > 4) cols - 4 else 1;
        var comp_layout = layoutComposerText(terminal.gpa, text, cursor, content_w, 4) catch return;
        defer comp_layout.deinit(terminal.gpa);

        for (comp_layout.lines.items) |cline| {
            aw.writer.print("  {s}┃{s} {s}{s}{s}\n", .{ a_col, md.RESET, md.FG_HEADING, cline, md.RESET }) catch return;
        }

        // Bottom full-width composer rule
        aw.writer.print("  {s}", .{md.FG_DIM}) catch {};
        writeRule(&aw.writer, rule_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};

        const menu_rows = writeComposerMenuCard(terminal.gpa, &aw.writer, &menu, terminal.slash_menu_idx, cols) catch return;

        // Wrapped full-width footer
        var footer_lines = wrapTextUtf8(terminal.gpa, active_footer_raw, max_footer) catch return;
        defer footer_lines.deinit(terminal.gpa);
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

        const cursor_row = card_rows + comp_layout.cur_row;
        const frame_rows = cursor_row + up_rows + 1;
        const top_padding = if (redraw and std.meta.eql(terminal.prompt_size, size))
            terminal.prompt_menu_extent -| frame_rows
        else
            0;

        // When the menu shrinks, move the shorter frame down so its footer stays
        // in place. Keep the blank rows above it available if the menu grows again.
        var frame = aw.toArrayList();
        defer frame.deinit(terminal.gpa);
        var body_start = frame_start;
        if (top_padding > 0) {
            var move_buf: [32]u8 = undefined;
            const move = std.fmt.bufPrint(&move_buf, "\x1b[{d}B", .{top_padding}) catch return;
            frame.insertSlice(terminal.gpa, body_start, move) catch return;
            body_start += move.len;
        }

        // Keep an owned snapshot for bus events that repaint from another thread.
        const snapshot = if (text.len > 0) terminal.gpa.dupe(u8, text) catch return else &.{};
        if (terminal.prompt_text.len > 0) terminal.gpa.free(terminal.prompt_text);
        terminal.prompt_text = snapshot;
        terminal.prompt_cursor = cursor;
        terminal.prompt_active = true;
        terminal.prompt_cursor_row = cursor_row;
        terminal.prompt_top_padding = top_padding;
        terminal.prompt_menu_extent = if (menu_rows > 0 or top_padding > 0)
            @min(frame_rows + top_padding, size.rows)
        else
            0;
        recordRowWidths(terminal.gpa, &terminal.prompt_row_widths, frame.items[body_start..], cursor_row, cur_col -| 1) catch
            terminal.prompt_row_widths.clearRetainingCapacity();
        terminal.working_rule_up = cursor_row - top_rule_row;
        terminal.prompt_size = size;
        writeStdoutUnlocked(frame.items, terminal.io);
    }

    pub fn clearInlinePromptAndPrintSubmitted(self: Prompt, text: []const u8) void {
        const terminal = self.terminal;
        terminal.out_mutex.lockUncancelable(terminal.io);
        defer terminal.out_mutex.unlock(terminal.io);
        terminal.clearInlinePromptLocked();

        const a_col = md.agentColor(self.agent_name);
        var aw: Io.Writer.Allocating = .init(terminal.gpa);
        defer aw.deinit();

        writeSubmittedText(terminal.gpa, &aw.writer, text, a_col, stdoutCols()) catch return;
        if (terminal.pending_images.items.len > 0) {
            aw.writer.print("  {s}┃{s} {s}", .{ a_col, md.RESET, md.FG_ACCENT }) catch return;
            for (terminal.pending_images.items, 0..) |img, idx| {
                if (idx > 0) aw.writer.writeAll("  ") catch return;
                aw.writer.print("[Image #{d}: {s}]", .{ idx + 1, img.label }) catch return;
            }
            aw.writer.print("{s}\n", .{md.RESET}) catch return;
        }
        aw.writer.writeByte('\n') catch return;
        writeStdoutUnlocked(aw.written(), terminal.io);
    }

    // Refresh only the status line. The active cursor and draft stay where they are.
    pub fn repaintWorkingRuleLocked(self: Prompt, ticks: u64) void {
        const terminal = self.terminal;
        if (!terminal.working_input or !terminal.prompt_active or self.modal_active.*) return;
        if (self.refreshInlinePromptOnResizeLocked()) return;
        const width = terminal.prompt_size.cols - 4;
        var aw: Io.Writer.Allocating = .init(terminal.gpa);
        defer aw.deinit();
        aw.writer.print(sync_update_begin ++ "\x1b7\x1b[{d}A\r", .{terminal.working_rule_up}) catch return;
        writeWorkingRule(&aw.writer, width, ticks, self.cancel_flag.load(.acquire)) catch return;
        aw.writer.writeAll("\x1b8" ++ sync_update_end) catch return;
        writeStdoutUnlocked(aw.written(), terminal.io);
    }

    pub fn drawWorkingComposerLocked(self: Prompt) void {
        const terminal = self.terminal;
        if (!terminal.working_input or self.modal_active.*) return;
        const draft = terminal.working_draft.items[0..completeDraftLength(terminal.working_draft.items)];
        self.renderInlinePromptLocked(draft, draft.len);
    }

    pub fn suspendWorkingComposerLocked(self: Prompt) bool {
        const terminal = self.terminal;
        if (!terminal.working_input or !terminal.prompt_active) return false;
        writeStdoutUnlocked(sync_update_begin, terminal.io);
        terminal.clearInlinePromptLocked();
        return true;
    }

    pub fn restoreWorkingComposerLocked(self: Prompt, repaint: bool) void {
        const terminal = self.terminal;
        if (!repaint) return;
        self.drawWorkingComposerLocked();
        writeStdoutUnlocked(sync_update_end, terminal.io);
    }
};

pub const MenuKind = enum { none, slash, file, skill };

pub const ComposerMenuItem = struct {
    label: []const u8,
    desc: []const u8,
    insert_text: []const u8,
    owned_insert: bool = false,
    owned_label: bool = false,
};

pub const ComposerMenu = struct {
    kind: MenuKind = .none,
    title: []const u8 = "",
    token_start: usize = 0,
    token_end: usize = 0,
    items: std.ArrayList(ComposerMenuItem) = .empty,

    pub fn deinit(self: *ComposerMenu, gpa: std.mem.Allocator) void {
        for (self.items.items) |it| {
            if (it.owned_insert) gpa.free(it.insert_text);
            if (it.owned_label) gpa.free(it.label);
        }
        self.items.deinit(gpa);
    }
};

pub const TerminalSize = struct {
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

pub fn termCols() usize {
    return termSize().cols;
}

pub fn stdoutCols() usize {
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

/// Word-wraps UTF-8 text into slices fitting within `max_cols` display columns.
/// Splits on explicit `\n` and prefers breaking on spaces; hard-wraps long tokens at UTF-8 boundaries.
pub fn wrapTextUtf8(gpa: std.mem.Allocator, text: []const u8, max_cols_raw: usize) !std.ArrayList([]const u8) {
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

fn formatTokens(gpa: std.mem.Allocator, tok: u64) []u8 {
    if (tok >= 1000) {
        const k = tok / 1000;
        const tenths = (tok % 1000) / 100;
        return std.fmt.allocPrint(gpa, "{d}.{d}k tok", .{ k, tenths }) catch return gpa.dupe(u8, "0 tok") catch unreachable;
    }
    return std.fmt.allocPrint(gpa, "{d} tok", .{tok}) catch return gpa.dupe(u8, "0 tok") catch unreachable;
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

// Terminals supporting synchronized updates present the full frame at once.
// Other terminals still receive the erase and redraw in the same write.
pub const sync_update_begin = "\x1b[?2026h";
pub const sync_update_end = "\x1b[?2026l";

pub fn beginInlineRedraw(w: *Io.Writer, cursor_row: usize) !void {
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

const working_tick_ms = 125;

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

pub fn lastDraftChar(draft: []const u8) usize {
    if (draft.len == 0) return 0;
    var at = draft.len - 1;
    while (at > 0 and draft[at] & 0xc0 == 0x80) at -= 1;
    return at;
}

pub fn completeDraftLength(draft: []const u8) usize {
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
