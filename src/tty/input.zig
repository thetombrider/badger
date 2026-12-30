const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const composer = @import("composer.zig");
const modals = @import("modals.zig");
const TerminalUi = composer.TerminalUi;
const utf8DisplayCols = @import("../output.zig").utf8DisplayCols;

pub const Context = struct {
    prompt: composer.Prompt,
    // Poll for shutdown or peer messages. The bool means no draft text or images.
    pollIdle: *const fn (*anyopaque, bool) ?InputAction,
    // Runs outside the output lock. Return true if the caller routed the line
    // elsewhere. The input module retains ownership in either case.
    routeWorkingLine: *const fn (*anyopaque, []const u8) bool,
};

// Each reader owns its saved settings until it exits. Do not share these with
// the modal readers: their existing handoff and restore order stays intact.
const RawMode = struct {
    fd: std.posix.fd_t,
    saved: std.posix.termios,
    action: std.posix.TCSA,

    fn enter(fd: std.posix.fd_t, action: std.posix.TCSA, min_bytes: u8) !RawMode {
        const saved = try std.posix.tcgetattr(fd);
        var raw = saved;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;
        raw.cc[@backingInt(std.posix.V.MIN)] = min_bytes;
        raw.cc[@backingInt(std.posix.V.TIME)] = 0;
        try std.posix.tcsetattr(fd, action, raw);
        return .{ .fd = fd, .saved = saved, .action = action };
    }

    fn restore(self: RawMode) void {
        std.posix.tcsetattr(self.fd, self.action, self.saved) catch {};
    }
};

pub const InputAction = union(enum) {
    eof,
    toggle_detail,
    peer_messages,
    line: []u8,
};

pub fn readLineNonTty(gpa: std.mem.Allocator, io: Io) !InputAction {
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

pub fn readInlineInputTty(context: Context, history: []const []u8) !InputAction {
    const prompt = context.prompt;
    const terminal = prompt.terminal;
    const fd = Io.File.stdin().handle;
    const raw_mode = RawMode.enter(fd, .FLUSH, 1) catch return readLineNonTty(terminal.gpa, terminal.io);
    defer raw_mode.restore();

    // Enable bracketed paste so pasted multiline text and dropped image paths are captured intact
    Io.File.stdout().writeStreamingAll(terminal.io, "\x1b[?2004h") catch {};
    defer Io.File.stdout().writeStreamingAll(terminal.io, "\x1b[?2004l") catch {};

    var buf = terminal.working_draft;
    terminal.working_draft = .empty;
    defer buf.deinit(terminal.gpa);
    var cursor: usize = buf.items.len;
    var hist_idx: usize = history.len;
    terminal.slash_menu_idx = 0;
    terminal.slash_menu_dismissed = false;

    var in_paste = false;
    var paste_buf: std.ArrayList(u8) = .empty;
    defer paste_buf.deinit(terminal.gpa);

    prompt.renderInlinePrompt(buf.items, cursor);

    var byte_buf: [1]u8 = undefined;
    var r = Io.File.stdin().reader(terminal.io, &byte_buf);

    while (true) {
        var fds = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, 100) catch 0;
        if (ready == 0) {
            if (context.pollIdle(prompt.ctx, buf.items.len == 0 and terminal.pending_images.items.len == 0)) |action| {
                terminal.clearInlinePrompt();
                return action;
            }
            // A pane can resize without sending any keyboard input.
            terminal.out_mutex.lockUncancelable(terminal.io);
            _ = prompt.refreshInlinePromptOnResizeLocked();
            terminal.out_mutex.unlock(terminal.io);
            continue;
        }

        const b = r.interface.takeByte() catch {
            terminal.clearInlinePrompt();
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
                        try handleBracketedPaste(terminal, &buf, &cursor, paste_buf.items);
                        paste_buf.clearRetainingCapacity();
                        terminal.slash_menu_idx = 0;
                        terminal.slash_menu_dismissed = false;
                        prompt.renderInlinePrompt(buf.items, cursor);
                    }
                }
                continue;
            }
            if (b == '\r') {
                try paste_buf.append(terminal.gpa, '\n');
            } else if (b == '\n') {
                if (paste_buf.items.len == 0 or paste_buf.items[paste_buf.items.len - 1] != '\n') {
                    try paste_buf.append(terminal.gpa, '\n');
                }
            } else if (b >= 32 or b == '\t') {
                try paste_buf.append(terminal.gpa, b);
            }
            continue;
        }

        var menu = prompt.buildMenu(prompt.ctx, buf.items, cursor, terminal.slash_menu_dismissed);
        defer menu.deinit(terminal.gpa);

        switch (b) {
            '\n' => { // Ctrl+J inserts a newline
                try buf.insert(terminal.gpa, cursor, '\n');
                cursor += 1;
                terminal.slash_menu_idx = 0;
                terminal.slash_menu_dismissed = false;
                prompt.renderInlinePrompt(buf.items, cursor);
            },
            '\r' => {
                if (menu.items.items.len > 0) {
                    const sel = @min(terminal.slash_menu_idx, menu.items.items.len - 1);
                    const chosen = menu.items.items[sel].insert_text;
                    if (menu.kind == .slash) {
                        buf.clearRetainingCapacity();
                        try buf.appendSlice(terminal.gpa, chosen);
                        prompt.clearInlinePromptAndPrintSubmitted(buf.items);
                        return .{ .line = try buf.toOwnedSlice(terminal.gpa) };
                    } else {
                        try replaceTokenRange(terminal.gpa, &buf, &cursor, menu.token_start, menu.token_end, chosen);
                        terminal.slash_menu_idx = 0;
                        terminal.slash_menu_dismissed = false;
                        prompt.renderInlinePrompt(buf.items, cursor);
                        continue;
                    }
                }
                // Trailing backslash + Enter inserts a newline
                if (cursor > 0 and buf.items[cursor - 1] == '\\') {
                    buf.items[cursor - 1] = '\n';
                    terminal.slash_menu_idx = 0;
                    terminal.slash_menu_dismissed = false;
                    prompt.renderInlinePrompt(buf.items, cursor);
                    continue;
                }
                prompt.clearInlinePromptAndPrintSubmitted(buf.items);
                return .{ .line = try buf.toOwnedSlice(terminal.gpa) };
            },
            '\t' => {
                if (menu.items.items.len > 0) {
                    const sel = @min(terminal.slash_menu_idx, menu.items.items.len - 1);
                    const chosen = menu.items.items[sel].insert_text;
                    if (menu.kind == .slash) {
                        buf.clearRetainingCapacity();
                        try buf.appendSlice(terminal.gpa, chosen);
                        cursor = buf.items.len;
                    } else {
                        try replaceTokenRange(terminal.gpa, &buf, &cursor, menu.token_start, menu.token_end, chosen);
                    }
                    terminal.slash_menu_idx = 0;
                    prompt.renderInlinePrompt(buf.items, cursor);
                }
            },
            3 => {
                if (buf.items.len > 0 or terminal.pending_images.items.len > 0) {
                    buf.clearRetainingCapacity();
                    terminal.clearPendingImages();
                    cursor = 0;
                    terminal.slash_menu_idx = 0;
                    terminal.slash_menu_dismissed = false;
                    prompt.renderInlinePrompt(buf.items, cursor);
                } else {
                    terminal.clearInlinePrompt();
                    return .eof;
                }
            },
            4 => {
                if (buf.items.len == 0 and terminal.pending_images.items.len == 0) {
                    terminal.clearInlinePrompt();
                    return .eof;
                }
            },
            15 => { // Ctrl+O
                terminal.clearInlinePrompt();
                return .toggle_detail;
            },
            22 => { // Ctrl+V paste image from clipboard
                _ = tryAttachImageFromClipboard(terminal);
                prompt.renderInlinePrompt(buf.items, cursor);
            },
            1 => {
                cursor = 0;
                prompt.renderInlinePrompt(buf.items, cursor);
            },
            5 => {
                cursor = buf.items.len;
                prompt.renderInlinePrompt(buf.items, cursor);
            },
            21 => {
                buf.clearRetainingCapacity();
                cursor = 0;
                terminal.slash_menu_idx = 0;
                terminal.slash_menu_dismissed = false;
                prompt.renderInlinePrompt(buf.items, cursor);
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
                terminal.slash_menu_idx = 0;
                terminal.slash_menu_dismissed = false;
                prompt.renderInlinePrompt(buf.items, cursor);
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
                    terminal.slash_menu_idx = 0;
                    terminal.slash_menu_dismissed = false;
                    prompt.renderInlinePrompt(buf.items, cursor);
                } else if (buf.items.len == 0 and terminal.pending_images.items.len > 0) {
                    var last = terminal.pending_images.pop().?;
                    last.deinit(terminal.gpa);
                    prompt.renderInlinePrompt(buf.items, cursor);
                }
            },
            27 => {
                var esc_fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
                const has_more = (std.posix.poll(&esc_fds, 25) catch 0) > 0;
                if (!has_more) {
                    if (menu.items.items.len > 0) {
                        terminal.slash_menu_dismissed = true;
                        prompt.renderInlinePrompt(buf.items, cursor);
                    }
                    continue;
                }
                const b1 = r.interface.takeByte() catch continue;
                if (b1 == '\r' or b1 == '\n') { // Alt+Enter / Option+Enter inserts a newline
                    try buf.insert(terminal.gpa, cursor, '\n');
                    cursor += 1;
                    terminal.slash_menu_idx = 0;
                    terminal.slash_menu_dismissed = false;
                    prompt.renderInlinePrompt(buf.items, cursor);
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
                        try buf.insert(terminal.gpa, cursor, '\n');
                        cursor += 1;
                        terminal.slash_menu_idx = 0;
                        terminal.slash_menu_dismissed = false;
                        prompt.renderInlinePrompt(buf.items, cursor);
                    } else if (std.mem.eql(u8, s, "A")) {
                        if (menu.items.items.len > 0) {
                            terminal.slash_menu_idx = if (terminal.slash_menu_idx == 0) menu.items.items.len - 1 else terminal.slash_menu_idx - 1;
                            prompt.renderInlinePrompt(buf.items, cursor);
                        } else if (moveCursorVertical(buf.items, cursor, -1)) |new_cur| {
                            cursor = new_cur;
                            prompt.renderInlinePrompt(buf.items, cursor);
                        } else if (hist_idx > 0) {
                            hist_idx -= 1;
                            buf.clearRetainingCapacity();
                            try buf.appendSlice(terminal.gpa, history[hist_idx]);
                            cursor = buf.items.len;
                            prompt.renderInlinePrompt(buf.items, cursor);
                        }
                    } else if (std.mem.eql(u8, s, "B")) {
                        if (menu.items.items.len > 0) {
                            terminal.slash_menu_idx = (terminal.slash_menu_idx + 1) % menu.items.items.len;
                            prompt.renderInlinePrompt(buf.items, cursor);
                        } else if (moveCursorVertical(buf.items, cursor, 1)) |new_cur| {
                            cursor = new_cur;
                            prompt.renderInlinePrompt(buf.items, cursor);
                        } else if (hist_idx < history.len) {
                            hist_idx += 1;
                            buf.clearRetainingCapacity();
                            if (hist_idx < history.len) {
                                try buf.appendSlice(terminal.gpa, history[hist_idx]);
                            }
                            cursor = buf.items.len;
                            prompt.renderInlinePrompt(buf.items, cursor);
                        }
                    } else if (std.mem.eql(u8, s, "C")) {
                        if (cursor < buf.items.len) {
                            const seq_len = std.unicode.utf8ByteSequenceLength(buf.items[cursor]) catch 1;
                            cursor = @min(buf.items.len, cursor + seq_len);
                            prompt.renderInlinePrompt(buf.items, cursor);
                        }
                    } else if (std.mem.eql(u8, s, "D")) {
                        if (cursor > 0) {
                            cursor -= 1;
                            while (cursor > 0 and (buf.items[cursor] & 0xC0) == 0x80) {
                                cursor -= 1;
                            }
                            prompt.renderInlinePrompt(buf.items, cursor);
                        }
                    } else if (std.mem.eql(u8, s, "H")) {
                        cursor = 0;
                        prompt.renderInlinePrompt(buf.items, cursor);
                    } else if (std.mem.eql(u8, s, "F")) {
                        cursor = buf.items.len;
                        prompt.renderInlinePrompt(buf.items, cursor);
                    }
                }
            },
            else => {
                if (b >= 32 and b != 127) {
                    try buf.insert(terminal.gpa, cursor, b);
                    cursor += 1;
                    terminal.slash_menu_idx = 0;
                    terminal.slash_menu_dismissed = false;
                    prompt.renderInlinePrompt(buf.items, cursor);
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

fn attachImageBytes(terminal: *TerminalUi, mime: []const u8, label: []const u8, raw_bytes: []const u8) !void {
    const b64_len = std.base64.standard.Encoder.calcSize(raw_bytes.len);
    const prefix = try std.fmt.allocPrint(terminal.gpa, "data:{s};base64,", .{mime});
    defer terminal.gpa.free(prefix);

    const data_url = try terminal.gpa.alloc(u8, prefix.len + b64_len);
    errdefer terminal.gpa.free(data_url);
    @memcpy(data_url[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(data_url[prefix.len..], raw_bytes);

    const mime_dup = try terminal.gpa.dupe(u8, mime);
    errdefer terminal.gpa.free(mime_dup);
    const lbl_dup = try terminal.gpa.dupe(u8, label);
    errdefer terminal.gpa.free(lbl_dup);

    try terminal.pending_images.append(terminal.gpa, .{
        .mime_type = mime_dup,
        .data_url = data_url,
        .label = lbl_dup,
    });
}

fn tryAttachImageFromPath(terminal: *TerminalUi, raw_candidate: []const u8) bool {
    if (std.mem.indexOfScalar(u8, std.mem.trim(u8, raw_candidate, " \t\r\n"), '\n') != null) return false;
    const path = unescapePastedPath(terminal.gpa, raw_candidate) catch return false;
    defer terminal.gpa.free(path);
    const mime = detectImageMime(path) orelse return false;

    const max_img_bytes = 20 * 1024 * 1024;
    const file = Io.Dir.cwd().openFile(terminal.io, path, .{}) catch return false;
    defer file.close(terminal.io);
    var rbuf: [8192]u8 = undefined;
    var fr = file.reader(terminal.io, &rbuf);
    const bytes = fr.interface.allocRemaining(terminal.gpa, .limited(max_img_bytes)) catch return false;
    defer terminal.gpa.free(bytes);
    if (bytes.len == 0) return false;

    const base_name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| path[idx + 1 ..] else path;
    attachImageBytes(terminal, mime, base_name, bytes) catch return false;
    return true;
}

fn tryAttachImageFromClipboard(terminal: *TerminalUi) bool {
    if (builtin.os.tag == .macos) {
        const ts = Io.Clock.real.now(terminal.io).nanoseconds;
        const tmp_png = std.fmt.allocPrint(terminal.gpa, "/tmp/badger-clip-{d}.png", .{ts}) catch return false;
        defer terminal.gpa.free(tmp_png);
        defer Io.Dir.cwd().deleteFile(terminal.io, tmp_png) catch {};

        const script = std.fmt.allocPrint(
            terminal.gpa,
            "try\nset imgData to the clipboard as «class PNGf»\nset f to open for access POSIX file \"{s}\" with write permission\nwrite imgData to f\nclose access f\nreturn \"ok\"\non error\nreturn \"none\"\nend try",
            .{tmp_png},
        ) catch return false;
        defer terminal.gpa.free(script);

        if (std.process.run(terminal.gpa, terminal.io, .{
            .argv = &.{ "osascript", "-e", script },
        })) |res| {
            defer {
                terminal.gpa.free(res.stdout);
                terminal.gpa.free(res.stderr);
            }
            if (std.mem.startsWith(u8, std.mem.trim(u8, res.stdout, " \t\r\n"), "ok")) {
                if (Io.Dir.cwd().openFile(terminal.io, tmp_png, .{})) |file| {
                    defer file.close(terminal.io);
                    var rbuf: [8192]u8 = undefined;
                    var fr = file.reader(terminal.io, &rbuf);
                    if (fr.interface.allocRemaining(terminal.gpa, .limited(20 * 1024 * 1024))) |bytes| {
                        defer terminal.gpa.free(bytes);
                        if (bytes.len > 0) {
                            const lbl = std.fmt.allocPrint(terminal.gpa, "clipboard-{d}.png", .{terminal.pending_images.items.len + 1}) catch return false;
                            defer terminal.gpa.free(lbl);
                            attachImageBytes(terminal, "image/png", lbl, bytes) catch return false;
                            return true;
                        }
                    } else |_| {}
                } else |_| {}
            }
        } else |_| {}

        // Fallback: check if pbpaste holds a path to an image file
        if (std.process.run(terminal.gpa, terminal.io, .{ .argv = &.{"pbpaste"} })) |res| {
            defer {
                terminal.gpa.free(res.stdout);
                terminal.gpa.free(res.stderr);
            }
            return tryAttachImageFromPath(terminal, res.stdout);
        } else |_| {}
    } else if (builtin.os.tag == .linux) {
        const cmds = [_][]const []const u8{
            &.{ "wl-paste", "--no-newline", "--type", "image/png" },
            &.{ "xclip", "-selection", "clipboard", "-t", "image/png", "-o" },
        };
        for (cmds) |argv| {
            if (std.process.run(terminal.gpa, terminal.io, .{ .argv = argv, .stdout_limit = .limited(20 * 1024 * 1024) })) |res| {
                defer {
                    terminal.gpa.free(res.stdout);
                    terminal.gpa.free(res.stderr);
                }
                const exited_ok = switch (res.term) {
                    .exited => |c| c == 0,
                    else => false,
                };
                if (exited_ok and res.stdout.len > 8) {
                    const lbl = std.fmt.allocPrint(terminal.gpa, "clipboard-{d}.png", .{terminal.pending_images.items.len + 1}) catch return false;
                    defer terminal.gpa.free(lbl);
                    attachImageBytes(terminal, "image/png", lbl, res.stdout) catch return false;
                    return true;
                }
            } else |_| {}
        }
    }
    return false;
}

fn handleBracketedPaste(terminal: *TerminalUi, buf: *std.ArrayList(u8), cursor: *usize, pasted: []const u8) !void {
    if (pasted.len == 0) return;
    if (tryAttachImageFromPath(terminal, pasted)) return;
    try buf.insertSlice(terminal.gpa, cursor.*, pasted);
    cursor.* += pasted.len;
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

fn requestTurnCancellationLocked(prompt: composer.Prompt) void {
    if (prompt.terminal.cancelling_started_ns == null) prompt.terminal.cancelling_started_ns = Io.Clock.awake.now(prompt.terminal.io).nanoseconds;
    prompt.cancel_flag.store(true, .release);
}

fn submitWorkingInput(context: Context, line: []u8) void {
    const prompt = context.prompt;
    const terminal = prompt.terminal;
    var queued = false;
    defer if (!queued) terminal.gpa.free(line);
    if (context.routeWorkingLine(prompt.ctx, line)) return;

    terminal.out_mutex.lockUncancelable(terminal.io);
    defer terminal.out_mutex.unlock(terminal.io);
    terminal.queued_input.append(terminal.gpa, line) catch return;
    queued = true;
    prompt.drawWorkingComposerLocked();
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

fn removeQueuedAtLocked(terminal: *TerminalUi, idx: usize) bool {
    if (idx >= terminal.queued_input.items.len) return false;
    const removed = terminal.queued_input.orderedRemove(idx);
    terminal.gpa.free(removed);
    if (terminal.queued_input.items.len == 0) {
        terminal.queue_selected = null;
    } else if (idx >= terminal.queued_input.items.len) {
        terminal.queue_selected = terminal.queued_input.items.len - 1;
    } else {
        terminal.queue_selected = idx;
    }
    return true;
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

/// A synchronous slash command owns stdin after the composer releases it.
/// Like the working composer, treat Ctrl+C and a standalone Escape as input.
pub const CancelInput = struct {
    raw: RawMode,

    pub fn enter() !CancelInput {
        return .{ .raw = try RawMode.enter(Io.File.stdin().handle, .FLUSH, 0) };
    }

    pub fn restore(self: CancelInput) void {
        self.raw.restore();
    }

    pub fn wait(io: Io) !void {
        const fd = Io.File.stdin().handle;
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        while (true) {
            if (try std.posix.poll(&fds, 0) > 0) {
                if (fds[0].revents & std.posix.POLL.IN == 0) return;
                var byte: [1]u8 = undefined;
                if (try std.posix.read(fd, &byte) == 1 and
                    (byte[0] == 3 or (byte[0] == 27 and readWorkingEscape(fd) == .cancel))) return;
            }
            // Io.sleep is cancellable when consent completes before keyboard input.
            try Io.sleep(io, .fromMilliseconds(25), .awake);
        }
    }
};

pub fn watchWorkingInput(context: Context, handoff: *modals.Handoff, stopped: *const bool) void {
    const prompt = context.prompt;
    const terminal = prompt.terminal;
    const fd = Io.File.stdin().handle;
    const raw_mode = setup: {
        if (!handoff.lockWorkingInput(terminal, stopped)) return;
        defer terminal.out_mutex.unlock(terminal.io);
        const mode = RawMode.enter(fd, .NOW, 0) catch return;
        terminal.working_input = true;
        prompt.drawWorkingComposerLocked();
        break :setup mode;
    };
    defer {
        terminal.out_mutex.lockUncancelable(terminal.io);
        defer terminal.out_mutex.unlock(terminal.io);
        terminal.clearInlinePromptLocked();
        terminal.working_input = false;
        raw_mode.restore();
    }

    var last_tick: u64 = 0;
    while (true) {
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = (std.posix.poll(&fds, 30) catch 0) > 0;
        const submitted = input: {
            if (!handoff.lockWorkingInput(terminal, stopped)) return;
            defer terminal.out_mutex.unlock(terminal.io);
            // A modal may have consumed the ready byte while we were outside
            // the lock. Check again now that the working reader owns stdin.
            if (!ready or (std.posix.poll(&fds, 0) catch 0) <= 0) {
                const ticks = terminal.workingTicks();
                if (ticks != last_tick) {
                    prompt.repaintWorkingRuleLocked(ticks);
                    last_tick = ticks;
                }
                continue;
            }
            var byte: [1]u8 = undefined;
            if ((std.posix.read(fd, &byte) catch 0) != 1) continue;
            const draft = &terminal.working_draft;
            switch (byte[0]) {
                3 => requestTurnCancellationLocked(prompt),
                27 => switch (readWorkingEscape(fd)) {
                    .cancel => {
                        if (terminal.queue_selected != null) {
                            terminal.queue_selected = null;
                        } else {
                            requestTurnCancellationLocked(prompt);
                        }
                    },
                    .up => terminal.queue_selected = moveQueueSelection(terminal.queued_input.items.len, terminal.queue_selected, -1),
                    .down => terminal.queue_selected = moveQueueSelection(terminal.queued_input.items.len, terminal.queue_selected, 1),
                    .delete => {
                        if (terminal.queue_selected) |sel| {
                            _ = removeQueuedAtLocked(terminal, sel);
                        }
                    },
                    .other => continue,
                },
                8, 127 => {
                    if (terminal.queue_selected) |sel| {
                        _ = removeQueuedAtLocked(terminal, sel);
                    } else {
                        draft.shrinkRetainingCapacity(composer.lastDraftChar(draft.items));
                    }
                },
                24 => { // Ctrl+X removes selected (or latest) queued message
                    if (terminal.queue_selected) |sel| {
                        _ = removeQueuedAtLocked(terminal, sel);
                    } else if (terminal.queued_input.items.len > 0) {
                        _ = removeQueuedAtLocked(terminal, terminal.queued_input.items.len - 1);
                    }
                },
                21 => { // Ctrl+U
                    terminal.queue_selected = null;
                    draft.clearRetainingCapacity();
                },
                '\r', '\n' => {
                    const trimmed = std.mem.trim(u8, draft.items, " \t");
                    if (trimmed.len == 0 or terminal.queued_input.items.len >= 32) {
                        if (terminal.queue_selected != null) {
                            terminal.queue_selected = null;
                            prompt.drawWorkingComposerLocked();
                        }
                        continue;
                    }
                    terminal.queue_selected = null;
                    const line = terminal.gpa.dupe(u8, trimmed) catch continue;
                    draft.clearRetainingCapacity();
                    prompt.drawWorkingComposerLocked();
                    break :input line;
                },
                32...126, 128...255 => {
                    terminal.queue_selected = null;
                    if (draft.items.len < 16 * 1024) draft.append(terminal.gpa, byte[0]) catch {};
                },
                else => continue,
            }
            prompt.drawWorkingComposerLocked();
            break :input null;
        };
        if (submitted) |line| submitWorkingInput(context, line);
    }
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
