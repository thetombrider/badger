const std = @import("std");
const Io = std.Io;
const approvals = @import("../approvals.zig");
const md = @import("../markdown.zig");
const output = @import("../output.zig");
const ui = @import("../ui.zig");
const composer = @import("composer.zig");
const TerminalUi = composer.TerminalUi;
const termCols = composer.termCols;
const wrapTextUtf8 = composer.wrapTextUtf8;
const beginInlineRedraw = composer.beginInlineRedraw;
const sync_update_begin = composer.sync_update_begin;
const sync_update_end = composer.sync_update_end;
const writeCardTopRule = output.writeCardTopRule;
const writeCardBottomRule = output.writeCardBottomRule;
const truncateUtf8Safe = output.truncateUtf8Safe;

/// All handoff state is guarded by TerminalUi.out_mutex, which also guards
/// working stdin reads and the working reader's termios changes. There is one
/// working reader per turn. Modal calls are synchronous and may nest from a
/// custom-card key callback.
pub const Handoff = struct {
    active: bool = false,
    waiting_reader: ?*Io.Event = null,

    fn beginLocked(self: *Handoff) bool {
        const nested = self.active;
        self.active = true;
        return nested;
    }

    fn endLocked(self: *Handoff, io: Io, nested: bool) void {
        self.active = nested;
        if (!nested) self.wakeReaderLocked(io);
    }

    /// Returns with the output lock held if the reader can use stdin.
    pub fn lockWorkingInput(self: *Handoff, terminal: *TerminalUi, stopped: *const bool) bool {
        const io = terminal.io;
        terminal.out_mutex.lockUncancelable(io);
        while (self.active and !stopped.*) {
            // A fresh event avoids resetting an event whose wait is still pending
            // if another modal opens immediately after the previous one closes.
            var ready: Io.Event = .unset;
            std.debug.assert(self.waiting_reader == null);
            self.waiting_reader = &ready;
            terminal.out_mutex.unlock(io);
            ready.waitUncancelable(io);
            terminal.out_mutex.lockUncancelable(io);
        }
        if (!stopped.*) return true;
        terminal.out_mutex.unlock(io);
        return false;
    }

    /// Call after turn callbacks return, before joining the working reader.
    pub fn stopWorkingInput(self: *Handoff, terminal: *TerminalUi, stopped: *bool) void {
        terminal.out_mutex.lockUncancelable(terminal.io);
        defer terminal.out_mutex.unlock(terminal.io);
        stopped.* = true;
        self.wakeReaderLocked(terminal.io);
    }

    fn wakeReaderLocked(self: *Handoff, io: Io) void {
        if (self.waiting_reader) |ready| {
            self.waiting_reader = null;
            ready.set(io);
        }
    }
};

/// The approval overlay and tool result marker are guarded by the output lock.
pub const State = struct {
    handoff: Handoff = .{},
    overlay: ?[]u8 = null,
    frame_rows: usize = 4,
    tool_approval: ?bool = null,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        if (self.overlay) |frame| gpa.free(frame);
    }
};

/// The backend borrows this context for synchronous UiHost calls. Uninstall it
/// before this context goes out of scope.
pub const Context = struct {
    prompt: composer.Prompt,
    state: *State,
    is_tty: bool,
    flushMarkdownLocked: *const fn (*anyopaque) void,
    flushPendingEventsLocked: *const fn (*anyopaque) void,

    pub fn backend(self: *Context) ui.UiBackend {
        if (!self.is_tty) return .{ .ctx = self, .notify_fn = uiNotify };
        return .{
            .ctx = self,
            .has_ui = true,
            .confirm_fn = uiConfirmTty,
            .select_fn = uiSelectTty,
            .input_fn = uiInputTty,
            .notify_fn = uiNotify,
            .custom_fn = uiCustomCardTty,
        };
    }

    pub fn redrawApprovalForEventLocked(self: Context, line: []const u8) bool {
        const frame = self.state.overlay orelse return false;
        const io = self.prompt.terminal.io;
        writeStdoutUnlocked(sync_update_begin, io);
        defer writeStdoutUnlocked(sync_update_end, io);
        writeStdoutUnlocked(approval_erase, io);
        Io.File.stderr().writeStreamingAll(io, line) catch {};
        writeStdoutUnlocked(frame, io);
        drawComposerBelowModalLocked(self, self.state.frame_rows);
        return true;
    }
};

fn writeStdoutUnlocked(bytes: []const u8, io: Io) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn beginModalInput(self: Context) bool {
    const terminal = self.prompt.terminal;
    terminal.out_mutex.lockUncancelable(terminal.io);
    defer terminal.out_mutex.unlock(terminal.io);
    return self.state.handoff.beginLocked();
}

fn endModalInput(self: Context, nested: bool) void {
    const terminal = self.prompt.terminal;
    terminal.out_mutex.lockUncancelable(terminal.io);
    defer terminal.out_mutex.unlock(terminal.io);
    self.state.handoff.endLocked(terminal.io, nested);
    if (!nested and terminal.working_input and !terminal.prompt_active) {
        self.flushPendingEventsLocked(self.prompt.ctx);
    }
    self.prompt.drawWorkingComposerLocked();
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

pub const ApprovalChoice = enum {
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
    self: Context,
    tool_name: []const u8,
    detail_lines: []const []const u8,
    card_w: usize,
    page: usize,
    page_count: usize,
    selected: u8,
    eval: *const approvals.Evaluation,
    redraw: bool,
) bool {
    const terminal = self.prompt.terminal;
    terminal.out_mutex.lockUncancelable(terminal.io);
    defer terminal.out_mutex.unlock(terminal.io);
    const show_composer = terminal.working_input;
    const has_session_opt = (eval.allow_scope != .none);
    const accent = if (eval.risk == .dangerous) md.FG_RED else md.FG_WARN;

    const shell = std.mem.eql(u8, tool_name, "bash");
    const base_title = if (!shell) "Allow tool: " else if (card_w >= 24) "Run shell command?" else "Run command?";
    const tool_label = if (shell) "" else truncateUtf8Safe(tool_name, (card_w -| base_title.len) / 2);

    var header_aw: Io.Writer.Allocating = .init(terminal.gpa);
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

    var aw: Io.Writer.Allocating = .init(terminal.gpa);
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
    defer if (!show_composer) terminal.gpa.free(out);
    if (show_composer) {
        if (self.state.overlay) |old| terminal.gpa.free(old);
        self.state.overlay = out;
    }
    self.state.frame_rows = frame_rows;

    const sync = redraw or show_composer;
    if (sync) writeStdoutUnlocked(sync_update_begin, terminal.io);
    defer if (sync) writeStdoutUnlocked(sync_update_end, terminal.io);
    if (redraw) {
        writeStdoutUnlocked(approval_erase, terminal.io);
    } else {
        if (show_composer) terminal.clearInlinePromptLocked();
        self.flushMarkdownLocked(self.prompt.ctx);
    }
    writeStdoutUnlocked(out, terminal.io);
    if (show_composer) drawComposerBelowModalLocked(self, frame_rows);
    return true;
}

pub fn promptApprovalCardTty(
    self: Context,
    tool_name: []const u8,
    tool_args: ?[]const u8,
    reason: ?[]const u8,
    eval: *const approvals.Evaluation,
) ApprovalChoice {
    const terminal = self.prompt.terminal;
    const nested = beginModalInput(self);
    defer endModalInput(self, nested);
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

    const detail = approvalDetail(terminal.gpa, tool_name, tool_args, reason) catch return .deny;
    defer terminal.gpa.free(detail);

    const cols = termCols();
    const card_w = if (cols > 4) cols - 4 else 16;
    const content_w = if (cols > 6) cols - 6 else 14;
    var wrapped = wrapTextUtf8(terminal.gpa, detail, content_w) catch return .deny;
    defer wrapped.deinit(terminal.gpa);

    const total_lines = @max(wrapped.items.len, 1);
    const page_count = (total_lines + approval_max_lines_per_page - 1) / approval_max_lines_per_page;
    const has_session_opt = (eval.allow_scope != .none);
    const opt_count: u8 = if (has_session_opt) 3 else 2;

    var page: usize = 0;
    var selected: u8 = 0;
    const first_slice = wrapped.items[0..@min(wrapped.items.len, approval_max_lines_per_page)];
    if (!renderApprovalCard(self, tool_name, first_slice, card_w, page, page_count, selected, eval, false)) return .deny;

    var byte_buf: [1]u8 = undefined;
    var r = Io.File.stdin().reader(terminal.io, &byte_buf);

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
                _ = renderApprovalCard(self, tool_name, wrapped.items[page_start..page_end], card_w, page, page_count, selected, eval, true);
            },
            'h', 'H' => {
                selected = if (selected == 0) opt_count - 1 else selected - 1;
                _ = renderApprovalCard(self, tool_name, wrapped.items[page_start..page_end], card_w, page, page_count, selected, eval, true);
            },
            '[', ']' => {
                page = if (b == '[') page -| 1 else @min(page + 1, page_count - 1);
                const ps = page * approval_max_lines_per_page;
                const pe = @min(ps + approval_max_lines_per_page, wrapped.items.len);
                _ = renderApprovalCard(self, tool_name, wrapped.items[ps..pe], card_w, page, page_count, selected, eval, true);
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
                        _ = renderApprovalCard(self, tool_name, wrapped.items[page_start..page_end], card_w, page, page_count, selected, eval, true);
                    } else if (b2 == 'D') {
                        selected = if (selected == 0) opt_count - 1 else selected - 1;
                        _ = renderApprovalCard(self, tool_name, wrapped.items[page_start..page_end], card_w, page, page_count, selected, eval, true);
                    }
                }
            },
            else => {},
        }
    }

    terminal.out_mutex.lockUncancelable(terminal.io);
    defer terminal.out_mutex.unlock(terminal.io);
    writeStdoutUnlocked(approval_erase, terminal.io);
    if (self.state.overlay) |frame| terminal.gpa.free(frame);
    self.state.overlay = null;
    self.state.tool_approval = (choice != .deny);

    return choice;
}

// Draw the draft below a focused modal, then return to the modal's anchor.
fn drawComposerBelowModalLocked(self: Context, anchor_rows: usize) void {
    const terminal = self.prompt.terminal;
    const draft = terminal.working_draft.items[0..composer.completeDraftLength(terminal.working_draft.items)];
    self.prompt.renderInlinePromptLocked(draft, draft.len);
    var buf: [32]u8 = undefined;
    const rows = anchor_rows + if (terminal.prompt_active) terminal.prompt_cursor_row else 0;
    const move = if (rows == 0) "\r" else std.fmt.bufPrint(&buf, "\x1b[{d}F", .{rows}) catch "\r";
    writeStdoutUnlocked(move, terminal.io);
    terminal.prompt_active = false;
    terminal.prompt_cursor_row = 0;
}

fn uiNotify(ctx_ptr: ?*anyopaque, level: ui.NotifyLevel, message: []const u8) void {
    const context: *Context = @ptrCast(@alignCast(ctx_ptr.?));
    const self = context.*;
    const terminal = self.prompt.terminal;
    terminal.out_mutex.lockUncancelable(terminal.io);
    defer terminal.out_mutex.unlock(terminal.io);
    const had_prompt = terminal.prompt_active;
    const saved_text = terminal.prompt_text;
    const saved_cursor = terminal.prompt_cursor;
    if (had_prompt) terminal.clearInlinePromptLocked();
    const repaint = self.prompt.suspendWorkingComposerLocked();
    defer self.prompt.restoreWorkingComposerLocked(repaint);
    self.flushMarkdownLocked(self.prompt.ctx);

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
    const line = if (self.is_tty)
        std.fmt.allocPrint(terminal.gpa, "  {s}{s}{s} {s}{s}{s}\n", .{ icon_col, icon, md.RESET, md.FG_SECONDARY, message, md.RESET }) catch return
    else
        std.fmt.allocPrint(terminal.gpa, "  [{s}] {s}\n", .{ level.asString(), message }) catch return;
    defer terminal.gpa.free(line);
    Io.File.stderr().writeStreamingAll(terminal.io, line) catch {};
    if (had_prompt) self.prompt.renderInlinePromptLocked(saved_text, saved_cursor);
}

fn readUiKeyTty(fd: std.posix.fd_t, out_buf: *[8]u8) !?[]const u8 {
    var b: [1]u8 = undefined;
    if (try std.posix.read(fd, &b) == 0) return error.EndOfStream;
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
    const context: *Context = @ptrCast(@alignCast(ctx_ptr.?));
    const self = context.*;
    const terminal = self.prompt.terminal;
    const nested = beginModalInput(self);
    defer endModalInput(self, nested);
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return null;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.posix.tcsetattr(fd, .NOW, raw) catch return null;
    defer std.posix.tcsetattr(fd, .NOW, orig_termios) catch {};

    terminal.out_mutex.lockUncancelable(terminal.io);
    defer terminal.out_mutex.unlock(terminal.io);
    const had_prompt = terminal.prompt_active and !terminal.working_input;
    const saved_text = terminal.prompt_text;
    const saved_cursor = terminal.prompt_cursor;
    if (terminal.prompt_active) terminal.clearInlinePromptLocked();
    self.flushMarkdownLocked(self.prompt.ctx);

    var selected: usize = 0; // 0 = Yes, 1 = No
    var drawn_rows: usize = 0;
    const cols = termCols();
    const card_w = if (cols > 4) cols - 4 else 16;
    const max_w = if (cols > 6) cols - 6 else 14;

    while (true) {
        var aw: Io.Writer.Allocating = .init(terminal.gpa);
        defer aw.deinit();
        const redraw = drawn_rows > 0;
        if (redraw) beginInlineRedraw(&aw.writer, drawn_rows) catch break;
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardTopRule(&aw.writer, title, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        var rows: usize = 1;
        if (message.len > 0) {
            var mlines = wrapTextUtf8(terminal.gpa, message, max_w) catch break;
            defer mlines.deinit(terminal.gpa);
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
        if (redraw and !terminal.working_input) aw.writer.writeAll(sync_update_end) catch break;
        writeStdoutUnlocked(aw.written(), terminal.io);
        if (terminal.working_input) drawComposerBelowModalLocked(self, 0);
        if (redraw and terminal.working_input) writeStdoutUnlocked(sync_update_end, terminal.io);
        drawn_rows = rows;

        var kbuf: [8]u8 = undefined;
        const key = (readUiKeyTty(fd, &kbuf) catch {
            selected = 1;
            break;
        }) orelse continue;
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
        writeStdoutUnlocked(clr, terminal.io);
    }
    if (had_prompt) self.prompt.renderInlinePromptLocked(saved_text, saved_cursor);
    return selected == 0;
}

fn uiSelectTty(ctx_ptr: ?*anyopaque, title: []const u8, options: []const []const u8) ?usize {
    if (options.len == 0) return null;
    const context: *Context = @ptrCast(@alignCast(ctx_ptr.?));
    const self = context.*;
    const terminal = self.prompt.terminal;
    const nested = beginModalInput(self);
    defer endModalInput(self, nested);
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return null;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.posix.tcsetattr(fd, .NOW, raw) catch return null;
    defer std.posix.tcsetattr(fd, .NOW, orig_termios) catch {};

    terminal.out_mutex.lockUncancelable(terminal.io);
    defer terminal.out_mutex.unlock(terminal.io);
    const had_prompt = terminal.prompt_active and !terminal.working_input;
    const saved_text = terminal.prompt_text;
    const saved_cursor = terminal.prompt_cursor;
    if (terminal.prompt_active) terminal.clearInlinePromptLocked();
    self.flushMarkdownLocked(self.prompt.ctx);

    var selected: usize = 0;
    var cancelled = false;
    var drawn_rows: usize = 0;
    const cols = termCols();
    const card_w = if (cols > 4) cols - 4 else 16;
    const max_w = if (cols > 8) cols - 8 else 12;

    while (true) {
        var aw: Io.Writer.Allocating = .init(terminal.gpa);
        defer aw.deinit();
        const redraw = drawn_rows > 0;
        if (redraw) beginInlineRedraw(&aw.writer, drawn_rows) catch break;
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardTopRule(&aw.writer, title, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        var rows: usize = 1;
        for (options, 0..) |opt, idx| {
            var olines = wrapTextUtf8(terminal.gpa, opt, max_w) catch break;
            defer olines.deinit(terminal.gpa);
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
        if (redraw and !terminal.working_input) aw.writer.writeAll(sync_update_end) catch break;
        writeStdoutUnlocked(aw.written(), terminal.io);
        if (terminal.working_input) drawComposerBelowModalLocked(self, 0);
        if (redraw and terminal.working_input) writeStdoutUnlocked(sync_update_end, terminal.io);
        drawn_rows = rows;

        var kbuf: [8]u8 = undefined;
        const key = (readUiKeyTty(fd, &kbuf) catch {
            cancelled = true;
            break;
        }) orelse continue;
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
        writeStdoutUnlocked(clr, terminal.io);
    }
    if (had_prompt) self.prompt.renderInlinePromptLocked(saved_text, saved_cursor);
    if (cancelled) return null;
    return selected;
}

fn uiInputTty(ctx_ptr: ?*anyopaque, gpa: std.mem.Allocator, title: []const u8, placeholder: []const u8) ?[]u8 {
    const context: *Context = @ptrCast(@alignCast(ctx_ptr.?));
    const self = context.*;
    const terminal = self.prompt.terminal;
    const nested = beginModalInput(self);
    defer endModalInput(self, nested);
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return null;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.posix.tcsetattr(fd, .NOW, raw) catch return null;
    defer std.posix.tcsetattr(fd, .NOW, orig_termios) catch {};

    terminal.out_mutex.lockUncancelable(terminal.io);
    defer terminal.out_mutex.unlock(terminal.io);
    const had_prompt = terminal.prompt_active and !terminal.working_input;
    const saved_text = terminal.prompt_text;
    const saved_cursor = terminal.prompt_cursor;
    if (terminal.prompt_active) terminal.clearInlinePromptLocked();
    self.flushMarkdownLocked(self.prompt.ctx);

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var cancelled = false;
    var drawn_rows: usize = 0;
    const cols = termCols();
    const card_w = if (cols > 4) cols - 4 else 16;
    const max_w = if (cols > 8) cols - 8 else 12;

    while (true) {
        var aw: Io.Writer.Allocating = .init(terminal.gpa);
        defer aw.deinit();
        const redraw = drawn_rows > 0;
        if (redraw) beginInlineRedraw(&aw.writer, drawn_rows) catch break;
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardTopRule(&aw.writer, title, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        var rows: usize = 1;
        if (text.items.len == 0) {
            var plines = wrapTextUtf8(terminal.gpa, placeholder, max_w) catch break;
            defer plines.deinit(terminal.gpa);
            for (plines.items) |pl| {
                aw.writer.print("  {s}│{s} {s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_DIM, pl, md.RESET }) catch {};
                rows += 1;
            }
        } else {
            var tlines = wrapTextUtf8(terminal.gpa, text.items, max_w) catch break;
            defer tlines.deinit(terminal.gpa);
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
        if (redraw and !terminal.working_input) aw.writer.writeAll(sync_update_end) catch break;
        writeStdoutUnlocked(aw.written(), terminal.io);
        if (terminal.working_input) drawComposerBelowModalLocked(self, 0);
        if (redraw and terminal.working_input) writeStdoutUnlocked(sync_update_end, terminal.io);
        drawn_rows = rows;

        var kbuf: [8]u8 = undefined;
        const key = (readUiKeyTty(fd, &kbuf) catch {
            cancelled = true;
            break;
        }) orelse continue;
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
        writeStdoutUnlocked(clr, terminal.io);
    }
    if (had_prompt) self.prompt.renderInlinePromptLocked(saved_text, saved_cursor);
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
    const context: *Context = @ptrCast(@alignCast(ctx_ptr.?));
    const self = context.*;
    const terminal = self.prompt.terminal;
    const nested = beginModalInput(self);
    defer endModalInput(self, nested);
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return null;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    try std.posix.tcsetattr(fd, .NOW, raw);
    defer std.posix.tcsetattr(fd, .NOW, orig_termios) catch {};

    terminal.out_mutex.lockUncancelable(terminal.io);
    defer terminal.out_mutex.unlock(terminal.io);
    const had_prompt = terminal.prompt_active and !terminal.working_input;
    const saved_text = terminal.prompt_text;
    const saved_cursor = terminal.prompt_cursor;
    if (terminal.prompt_active) terminal.clearInlinePromptLocked();
    self.flushMarkdownLocked(self.prompt.ctx);

    var cur_lines: std.ArrayList([]u8) = .empty;
    defer {
        for (cur_lines.items) |l| gpa.free(l);
        cur_lines.deinit(gpa);
    }
    defer if (had_prompt) self.prompt.renderInlinePromptLocked(saved_text, saved_cursor);
    try cur_lines.ensureTotalCapacity(gpa, initial_lines.len);
    for (initial_lines) |l| {
        cur_lines.appendAssumeCapacity(try gpa.dupe(u8, l));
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
            writeStdoutUnlocked(clr, terminal.io);
        }
        var aw: Io.Writer.Allocating = .init(terminal.gpa);
        defer aw.deinit();
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardTopRule(&aw.writer, title, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        var rows: usize = 1;
        for (cur_lines.items) |l| {
            var wlines = wrapTextUtf8(terminal.gpa, l, card_width) catch break;
            defer wlines.deinit(terminal.gpa);
            for (wlines.items) |wl| {
                aw.writer.print("  {s}│{s} {s}{s}\n", .{ md.FG_ACCENT, md.RESET, wl, md.RESET }) catch {};
                rows += 1;
            }
        }
        aw.writer.print("  {s}", .{md.FG_ACCENT}) catch {};
        writeCardBottomRule(&aw.writer, card_w) catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};
        rows += 1;
        writeStdoutUnlocked(aw.written(), terminal.io);
        if (terminal.working_input) drawComposerBelowModalLocked(self, 0);
        drawn_rows = rows;

        var kbuf: [8]u8 = undefined;
        const key = (readUiKeyTty(fd, &kbuf) catch {
            break;
        }) orelse continue;
        if (std.mem.eql(u8, key, "ctrl+c")) {
            break;
        }
        // Clear card and release out_mutex before calling plugin key handler so nested ui/notify calls cannot deadlock or corrupt cursor tracking
        if (drawn_rows > 0) {
            var cbuf: [32]u8 = undefined;
            const clr = std.fmt.bufPrint(&cbuf, "\x1b[{d}A\r\x1b[J", .{drawn_rows}) catch "\r\x1b[J";
            writeStdoutUnlocked(clr, terminal.io);
            drawn_rows = 0;
        }
        terminal.out_mutex.unlock(terminal.io);
        const step_res = on_key(cb_ctx, gpa, key, card_width);
        terminal.out_mutex.lockUncancelable(terminal.io);

        var step = step_res catch break;
        if (step.done) {
            final_result = step.result_json;
            step.result_json = null;
            step.deinit(gpa);
            break;
        }
        // Take ownership of the replacement lines and their backing slice.
        for (cur_lines.items) |l| gpa.free(l);
        cur_lines.deinit(gpa);
        cur_lines = .fromOwnedSlice(step.lines);
        if (step.result_json) |rj| gpa.free(rj);
    }

    if (drawn_rows > 0) {
        var cbuf: [32]u8 = undefined;
        const clr = std.fmt.bufPrint(&cbuf, "\x1b[{d}A\r\x1b[J", .{drawn_rows}) catch "\r\x1b[J";
        writeStdoutUnlocked(clr, terminal.io);
    }
    return final_result;
}

const HandoffTest = struct {
    terminal: TerminalUi = .{ .gpa = std.testing.allocator, .io = std.testing.io },
    handoff: Handoff = .{},
    stopped: bool = false,
    finished: Io.Event = .unset,
    acquired: bool = false,

    fn reader(self: *HandoffTest) void {
        if (self.handoff.lockWorkingInput(&self.terminal, &self.stopped)) {
            self.acquired = true;
            self.terminal.out_mutex.unlock(self.terminal.io);
        }
        self.finished.set(self.terminal.io);
    }

    // Observe registration under the same lock as production. The deadline
    // bounds a failed test without depending on a fixed scheduling delay.
    fn waitUntilParked(self: *HandoffTest) !void {
        const io = self.terminal.io;
        const start = Io.Clock.awake.now(io);
        while (true) {
            self.terminal.out_mutex.lockUncancelable(io);
            const parked = self.handoff.waiting_reader != null;
            self.terminal.out_mutex.unlock(io);
            if (parked) return;
            if (self.finished.isSet()) return error.ReaderDidNotPark;
            if (start.durationTo(Io.Clock.awake.now(io)).nanoseconds >= std.time.ns_per_s) return error.ReaderDidNotPark;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
    }

    fn waitUntilFinished(self: *HandoffTest) !void {
        try self.finished.waitTimeout(self.terminal.io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    }
};

test "approval handoff parks working input through nested and consecutive modals" {
    var fixture: HandoffTest = .{};
    const io = fixture.terminal.io;
    const mutex = &fixture.terminal.out_mutex;
    const handoff = &fixture.handoff;
    const outer = handoff.beginLocked(); // Reader has not started yet.
    const thread = try std.Thread.spawn(.{}, HandoffTest.reader, .{&fixture});
    defer {
        handoff.stopWorkingInput(&fixture.terminal, &fixture.stopped);
        thread.join();
    }
    try fixture.waitUntilParked();

    {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        const nested = handoff.beginLocked();
        try std.testing.expect(nested);
        const waiter = handoff.waiting_reader orelse return error.ReaderDidNotPark;
        handoff.endLocked(io, nested);
        try std.testing.expect(!waiter.isSet());
        try std.testing.expect(handoff.waiting_reader == waiter);

        handoff.endLocked(io, outer);
        try std.testing.expect(waiter.isSet());
        const consecutive = handoff.beginLocked();
        try std.testing.expect(!consecutive);
    }
    try fixture.waitUntilParked();
    {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        handoff.endLocked(io, false);
    }
    try fixture.waitUntilFinished();
    try std.testing.expect(fixture.acquired);
}

test "approval handoff wakes a parked reader when the turn stops" {
    var fixture: HandoffTest = .{};
    const handoff = &fixture.handoff;
    _ = handoff.beginLocked(); // Reader has not started yet.
    const thread = try std.Thread.spawn(.{}, HandoffTest.reader, .{&fixture});
    defer {
        handoff.stopWorkingInput(&fixture.terminal, &fixture.stopped);
        thread.join();
    }
    try fixture.waitUntilParked();
    handoff.stopWorkingInput(&fixture.terminal, &fixture.stopped);
    try fixture.waitUntilFinished();
    try std.testing.expect(!fixture.acquired);
}
