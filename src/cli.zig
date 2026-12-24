const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");
const agent_mod = @import("agent.zig");
const hub_mod = @import("hub.zig");
const session = @import("session.zig");

const ANSI_RESET = "\x1b[0m";
const ANSI_DIM = "\x1b[2m";
const ANSI_BOLD = "\x1b[1m";
const ANSI_CYAN = "\x1b[36m";
const ANSI_GREEN = "\x1b[32m";
const ANSI_RED = "\x1b[31m";
const ANSI_YELLOW = "\x1b[33m";

pub const CliContext = struct {
    gpa: std.mem.Allocator,
    io: Io,
    agent: *agent_mod.Agent,
    hub: *hub_mod.AgentHub,
    is_tty: bool,
    stream_to_stdout: bool = true,
    json_mode: bool = false,
    out_mutex: Io.Mutex = .init,
    streamed_any_text: bool = false,

    pub fn writeStdout(self: *CliContext, bytes: []const u8) void {
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
        Io.File.stdout().writeStreamingAll(self.io, bytes) catch {};
    }

    pub fn writeStderr(self: *CliContext, bytes: []const u8) void {
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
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
};

fn onTextDelta(ctx_ptr: ?*anyopaque, chunk: []const u8) void {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    if (cli.json_mode or !cli.stream_to_stdout) return;
    cli.streamed_any_text = true;
    cli.writeStdout(chunk);
}

fn onToolResult(ctx_ptr: ?*anyopaque, agent_name: []const u8, summary: []const u8, is_error: bool) void {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    if (cli.json_mode) return;

    const icon = if (is_error) "✗" else "›";
    const color = if (is_error) ANSI_RED else ANSI_DIM;
    const prefix_nl = if (cli.streamed_any_text) "\n" else "";
    cli.streamed_any_text = false;

    if (cli.is_tty) {
        cli.printStderr("{s}{s}  {s} [{s}] {s}{s}\n", .{ prefix_nl, color, icon, agent_name, summary, ANSI_RESET });
    } else {
        cli.printStderr("{s}  {s} [{s}] {s}\n", .{ prefix_nl, icon, agent_name, summary });
    }
}

fn onHubLog(ctx_ptr: ?*anyopaque, line: []const u8) void {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    if (cli.json_mode) return;
    if (cli.is_tty) {
        cli.printStderr("{s}{s}{s}\n", .{ ANSI_DIM, line, ANSI_RESET });
    } else {
        cli.printStderr("{s}\n", .{line});
    }
}

pub fn runAsk(cli: *CliContext, prompt: []const u8) !void {
    cli.hub.log_ctx = cli;
    cli.hub.log_fn = onHubLog;

    const start_traces = cli.hub.traces.items.len;
    cli.streamed_any_text = false;

    const reply = try cli.agent.runTurn(prompt, .{
        .ctx = cli,
        .on_text_delta = onTextDelta,
        .on_tool_result = onToolResult,
    });
    defer cli.gpa.free(reply);

    cli.hub.joinAllPeers();

    if (cli.json_mode) {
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
    } else if (cli.streamed_any_text) {
        cli.writeStdout("\n");
    } else if (reply.len > 0) {
        cli.printStdout("{s}\n", .{reply});
    }
}

pub fn runInteractive(cli: *CliContext, initial_prompt: ?[]const u8) !void {
    cli.hub.log_ctx = cli;
    cli.hub.log_fn = onHubLog;

    // Minimal fx.sh-style banner directly in native scrollback
    if (cli.is_tty) {
        cli.printStdout(
            "{s}{s}zagent{s} {s}v0.1.0 · {s} · {s} · /help for commands{s}\n\n",
            .{
                ANSI_BOLD,
                ANSI_CYAN,
                ANSI_RESET,
                ANSI_DIM,
                cli.agent.provider_config.preset.asString(),
                cli.agent.provider_config.model,
                ANSI_RESET,
            },
        );
    }

    if (initial_prompt) |p| {
        try executeInteractiveTurn(cli, p);
    }

    var history: std.ArrayList([]u8) = .empty;
    defer {
        for (history.items) |h| cli.gpa.free(h);
        history.deinit(cli.gpa);
    }

    while (true) {
        const input_action = if (cli.is_tty)
            try readInlineInputTty(cli, history.items)
        else
            try readLineNonTty(cli.gpa, cli.io);

        switch (input_action) {
            .eof => break,
            .toggle_detail => {
                printRecentDetails(cli, 5);
                continue;
            },
            .line => |raw| {
                defer cli.gpa.free(raw);
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                if (trimmed.len == 0) continue;

                try history.append(cli.gpa, try cli.gpa.dupe(u8, trimmed));

                if (trimmed[0] == '/') {
                    const keep_going = try handleSlashCommand(cli, trimmed);
                    if (!keep_going) break;
                    continue;
                }

                try executeInteractiveTurn(cli, trimmed);
            },
        }
    }

    cli.hub.joinAllPeers();
}

fn executeInteractiveTurn(cli: *CliContext, prompt: []const u8) !void {
    cli.streamed_any_text = false;
    const reply = cli.agent.runTurn(prompt, .{
        .ctx = cli,
        .on_text_delta = onTextDelta,
        .on_tool_result = onToolResult,
    }) catch |err| {
        cli.printStderr("{s}error: {s}{s}\n\n", .{ ANSI_RED, @errorName(err), ANSI_RESET });
        return;
    };
    defer cli.gpa.free(reply);

    if (cli.streamed_any_text) {
        cli.writeStdout("\n\n");
    } else if (reply.len > 0) {
        cli.printStdout("{s}\n\n", .{reply});
    } else {
        cli.writeStdout("\n");
    }
}

fn handleSlashCommand(cli: *CliContext, cmd: []const u8) !bool {
    var it = std.mem.tokenizeScalar(u8, cmd, ' ');
    const head = it.next() orelse return true;

    if (std.mem.eql(u8, head, "/quit") or std.mem.eql(u8, head, "/exit")) {
        return false;
    }

    if (std.mem.eql(u8, head, "/help")) {
        cli.writeStdout(
            \\Commands:
            \\  /help                     Show this help
            \\  /model [id]               Show or switch active model
            \\  /provider [preset] [url]  Switch provider (openrouter|openai|ollama|custom)
            \\  /agents                   List sibling peer agents on the hub
            \\  /plugins                  List loaded plugins, hooks, MCP servers, profiles
            \\  /detail                   Show full output of recent tool calls (or Ctrl+O)
            \\  /status                   Show session, provider, usage, and tool count
            \\  /compact                  Compact older conversation turns
            \\  /clear                    Clear conversation history
            \\  /quit                     Exit zagent
            \\
            \\
        );
        return true;
    }

    if (std.mem.eql(u8, head, "/clear")) {
        cli.agent.clearHistory();
        cli.writeStdout("Conversation cleared.\n\n");
        return true;
    }

    if (std.mem.eql(u8, head, "/compact")) {
        try cli.agent.compactHistory();
        cli.writeStdout("Conversation compacted.\n\n");
        return true;
    }

    if (std.mem.eql(u8, head, "/detail")) {
        printRecentDetails(cli, 5);
        return true;
    }

    if (std.mem.eql(u8, head, "/agents")) {
        const listing = try cli.hub.listAgentsFormatted(cli.gpa);
        defer cli.gpa.free(listing);
        cli.printStdout("Sibling peers:\n{s}\n", .{listing});
        return true;
    }

    if (std.mem.eql(u8, head, "/plugins")) {
        cli.printStdout(
            "Plugins: {d} · Shell hooks: {d} · MCP servers: {d} ({d} tools) · Peer profiles: {d}\n",
            .{
                cli.hub.plugin_mgr.plugins.items.len,
                cli.hub.hook_reg.shell_hooks.items.len,
                cli.hub.mcp_mgr.servers.items.len,
                cli.hub.mcp_mgr.tools.items.len,
                cli.hub.plugin_mgr.peer_profiles.items.len,
            },
        );
        for (cli.hub.plugin_mgr.plugins.items) |p| {
            cli.printStdout("  - {s} ({s}): {s}\n", .{ p.name, p.version, p.description });
        }
        cli.writeStdout("\n");
        return true;
    }

    if (std.mem.eql(u8, head, "/model")) {
        if (it.next()) |new_model| {
            const dup = try cli.gpa.dupe(u8, new_model);
            cli.agent.provider_config.model = dup;
            cli.hub.provider_config.model = dup;
            cli.printStdout("Model set to {s}\n\n", .{new_model});
        } else {
            cli.printStdout("Current model: {s}\n\n", .{cli.agent.provider_config.model});
        }
        return true;
    }

    if (std.mem.eql(u8, head, "/provider")) {
        if (it.next()) |p_name| {
            if (types.ProviderPreset.fromString(p_name)) |preset| {
                const url = it.next() orelse preset.defaultBaseUrl();
                const url_dup = try cli.gpa.dupe(u8, url);
                cli.agent.provider_config.preset = preset;
                cli.agent.provider_config.base_url = url_dup;
                cli.hub.provider_config.preset = preset;
                cli.hub.provider_config.base_url = url_dup;
                cli.printStdout("Provider set to {s} ({s})\n\n", .{ preset.asString(), url });
            } else {
                cli.writeStdout("Unknown preset. Use: openrouter | openai | ollama | custom\n\n");
            }
        } else {
            cli.printStdout("Provider: {s} ({s})\n\n", .{
                cli.agent.provider_config.preset.asString(),
                cli.agent.provider_config.base_url,
            });
        }
        return true;
    }

    if (std.mem.eql(u8, head, "/status")) {
        cli.printStdout(
            "Session: {s}\nProvider: {s} ({s})\nModel: {s}\nTokens: {d} (prompt {d}, completion {d})\nMessages: {d} · MCP tools: {d}\n\n",
            .{
                cli.agent.session_id orelse "(ephemeral)",
                cli.agent.provider_config.preset.asString(),
                cli.agent.provider_config.base_url,
                cli.agent.provider_config.model,
                cli.agent.usage.total_tokens,
                cli.agent.usage.prompt_tokens,
                cli.agent.usage.completion_tokens,
                cli.agent.messages.items.len,
                cli.hub.mcp_mgr.tools.items.len,
            },
        );
        return true;
    }

    cli.printStdout("Unknown command '{s}'. Run /help for commands.\n\n", .{head});
    return true;
}

fn printRecentDetails(cli: *CliContext, count: usize) void {
    cli.hub.mutex.lockUncancelable(cli.io);
    defer cli.hub.mutex.unlock(cli.io);

    const total = cli.hub.traces.items.len;
    if (total == 0) {
        cli.writeStdout("\n(no tool traces yet)\n\n");
        return;
    }

    const start = if (total > count) total - count else 0;
    cli.printStdout("\n{s}--- Full tool output (last {d}) ---{s}\n", .{ ANSI_CYAN, total - start, ANSI_RESET });
    for (cli.hub.traces.items[start..]) |t| {
        cli.printStdout("{s}[{s}] {s}{s}\n{s}\n\n", .{ ANSI_BOLD, t.agent_name, t.summary, ANSI_RESET, t.full_output });
    }
}

const InputAction = union(enum) {
    eof,
    toggle_detail,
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
    raw.cc[@intFromEnum(std.posix.V.MIN)] = 1;
    raw.cc[@intFromEnum(std.posix.V.TIME)] = 0;

    std.posix.tcsetattr(fd, .FLUSH, raw) catch return readLineNonTty(cli.gpa, cli.io);
    defer std.posix.tcsetattr(fd, .FLUSH, orig_termios) catch {};

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(cli.gpa);
    var cursor: usize = 0;
    var hist_idx: usize = history.len;

    renderInlinePrompt(cli, buf.items, cursor);

    var byte_buf: [1]u8 = undefined;
    var r = Io.File.stdin().reader(cli.io, &byte_buf);

    while (true) {
        const b = r.interface.takeByte() catch return .eof;

        switch (b) {
            '\r', '\n' => {
                clearInlinePromptAndPrintSubmitted(cli, buf.items);
                return .{ .line = try buf.toOwnedSlice(cli.gpa) };
            },
            3 => { // Ctrl+C
                if (buf.items.len > 0) {
                    buf.clearRetainingCapacity();
                    cursor = 0;
                    renderInlinePrompt(cli, buf.items, cursor);
                } else {
                    clearInlinePrompt(cli);
                    return .eof;
                }
            },
            4 => { // Ctrl+D
                if (buf.items.len == 0) {
                    clearInlinePrompt(cli);
                    return .eof;
                }
            },
            15 => { // Ctrl+O -> Full detail view (just like fx.sh!)
                clearInlinePrompt(cli);
                buf.deinit(cli.gpa);
                return .toggle_detail;
            },
            1 => { // Ctrl+A (Home)
                cursor = 0;
                renderInlinePrompt(cli, buf.items, cursor);
            },
            5 => { // Ctrl+E (End)
                cursor = buf.items.len;
                renderInlinePrompt(cli, buf.items, cursor);
            },
            21 => { // Ctrl+U (kill line)
                buf.clearRetainingCapacity();
                cursor = 0;
                renderInlinePrompt(cli, buf.items, cursor);
            },
            23 => { // Ctrl+W (kill previous word)
                while (cursor > 0 and buf.items[cursor - 1] == ' ') {
                    _ = buf.orderedRemove(cursor - 1);
                    cursor -= 1;
                }
                while (cursor > 0 and buf.items[cursor - 1] != ' ') {
                    _ = buf.orderedRemove(cursor - 1);
                    cursor -= 1;
                }
                renderInlinePrompt(cli, buf.items, cursor);
            },
            127, 8 => { // Backspace
                if (cursor > 0) {
                    _ = buf.orderedRemove(cursor - 1);
                    cursor -= 1;
                    renderInlinePrompt(cli, buf.items, cursor);
                }
            },
            27 => { // Escape sequence (arrows, Home/End)
                const b1 = r.interface.takeByte() catch continue;
                if (b1 == '[') {
                    const b2 = r.interface.takeByte() catch continue;
                    switch (b2) {
                        'A' => { // Up arrow
                            if (hist_idx > 0) {
                                hist_idx -= 1;
                                buf.clearRetainingCapacity();
                                try buf.appendSlice(cli.gpa, history[hist_idx]);
                                cursor = buf.items.len;
                                renderInlinePrompt(cli, buf.items, cursor);
                            }
                        },
                        'B' => { // Down arrow
                            if (hist_idx < history.len) {
                                hist_idx += 1;
                                buf.clearRetainingCapacity();
                                if (hist_idx < history.len) {
                                    try buf.appendSlice(cli.gpa, history[hist_idx]);
                                }
                                cursor = buf.items.len;
                                renderInlinePrompt(cli, buf.items, cursor);
                            }
                        },
                        'C' => { // Right
                            if (cursor < buf.items.len) {
                                cursor += 1;
                                renderInlinePrompt(cli, buf.items, cursor);
                            }
                        },
                        'D' => { // Left
                            if (cursor > 0) {
                                cursor -= 1;
                                renderInlinePrompt(cli, buf.items, cursor);
                            }
                        },
                        'H' => {
                            cursor = 0;
                            renderInlinePrompt(cli, buf.items, cursor);
                        },
                        'F' => {
                            cursor = buf.items.len;
                            renderInlinePrompt(cli, buf.items, cursor);
                        },
                        else => {},
                    }
                }
            },
            else => {
                if (b >= 32 and b != 127) {
                    try buf.insert(cli.gpa, cursor, b);
                    cursor += 1;
                    renderInlinePrompt(cli, buf.items, cursor);
                }
            },
        }
    }
}

fn renderInlinePrompt(cli: *CliContext, text: []const u8, cursor: usize) void {
    // Draw 2-line inline prompt + dim status footer in normal scrollback (no alt-screen)
    const footer = std.fmt.allocPrint(
        cli.gpa,
        "{s} · {s} · {d} tok · Ctrl+O details · /help",
        .{
            cli.agent.provider_config.preset.asString(),
            cli.agent.provider_config.model,
            cli.agent.usage.total_tokens,
        },
    ) catch return;
    defer cli.gpa.free(footer);

    // Clear current line, print prompt, move down to footer line, clear it, print footer, move back up & position cursor
    const col = 3 + cursor; // "┃ " is 2 display columns -> 1-based col 3
    cli.printStdout(
        "\r\x1b[2K{s}┃{s} {s}\n\r\x1b[2K{s}{s}{s}\x1b[1A\r\x1b[{d}G",
        .{ ANSI_CYAN, ANSI_RESET, text, ANSI_DIM, footer, ANSI_RESET, col },
    );
}

fn clearInlinePrompt(cli: *CliContext) void {
    cli.writeStdout("\r\x1b[2K\n\r\x1b[2K\x1b[1A\r");
}

fn clearInlinePromptAndPrintSubmitted(cli: *CliContext, text: []const u8) void {
    // Erase the footer line so only the clean user message stays in scrollback
    cli.printStdout("\r\x1b[2K{s}┃{s} {s}\n\r\x1b[2K\n", .{ ANSI_GREEN, ANSI_RESET, text });
}
