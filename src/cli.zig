const std = @import("std");
const Io = std.Io;
const agent_mod = @import("agent.zig");
const PluginManager = @import("plugins.zig").PluginManager;
const md = @import("markdown.zig");
const output = @import("output.zig");
const hooks = @import("hooks.zig");
const approvals = @import("approvals.zig");
const config = @import("config.zig");
const commands = @import("commands.zig");
const mcp = @import("mcp.zig");
const composer = @import("tty/composer.zig");
const tty_input = @import("tty/input.zig");
const modals = @import("tty/modals.zig");

test {
    _ = commands;
    _ = composer;
    _ = tty_input;
    _ = modals;
}

pub const CliContext = struct {
    gpa: std.mem.Allocator,
    io: Io,
    agent: *agent_mod.Agent,
    cwd: []const u8,
    hook_reg: *hooks.HookRegistry,
    mcp_mgr: *mcp.McpManager,
    plugin_mgr: *PluginManager,
    env: ?*const std.process.Environ.Map = null,
    owned_cfg_strings: std.ArrayList([]u8) = .empty,
    workspace_files: std.ArrayList([]u8) = .empty,
    skills: std.ArrayList(config.SkillEntry) = .empty,
    requested_skills: []const []const u8 = &.{},
    base_system_prompt: ?[]const u8 = null,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    is_tty: bool,
    approvals_enabled: bool = true,
    approval_policy: approvals.ApprovalPolicy,
    stream_to_stdout: bool = true,
    json_mode: bool = false,
    stream_json: bool = false,
    terminal: composer.TerminalUi,
    renderer: md.StreamRenderer,
    // Streaming and modal state (guarded by terminal.out_mutex).
    modal_state: modals.State = .{},
    picker_active: bool = false,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        agent: *agent_mod.Agent,
        cwd: []const u8,
        is_tty: bool,
        json_mode: bool,
    ) CliContext {
        var renderer = md.StreamRenderer.init(gpa, is_tty and !json_mode);
        renderer.get_terminal_cols = stdoutCols;
        return .{
            .gpa = gpa,
            .io = io,
            .agent = agent,
            .cwd = cwd,
            .hook_reg = agent.deps.hooks,
            .mcp_mgr = agent.deps.mcp,
            .plugin_mgr = agent.deps.plugins,
            .is_tty = is_tty,
            .approval_policy = approvals.ApprovalPolicy.init(gpa),
            .json_mode = json_mode,
            .terminal = .{ .gpa = gpa, .io = io },
            .renderer = renderer,
        };
    }

    pub fn deinit(self: *CliContext) void {
        self.terminal.deinit();
        for (self.owned_cfg_strings.items) |s| self.gpa.free(s);
        self.owned_cfg_strings.deinit(self.gpa);
        for (self.workspace_files.items) |f| self.gpa.free(f);
        self.workspace_files.deinit(self.gpa);
        for (self.skills.items) |*sk| sk.deinit(self.gpa);
        self.skills.deinit(self.gpa);
        self.approval_policy.deinit();
        self.renderer.deinit();
    }

    /// Keep hot-swapped provider strings alive for the lifetime of this CLI.
    pub fn dupeCfg(self: *CliContext, s: []const u8) ![]const u8 {
        const d = try self.gpa.dupe(u8, s);
        errdefer self.gpa.free(d);
        try self.owned_cfg_strings.append(self.gpa, d);
        return d;
    }

    pub fn writeStdout(self: *CliContext, bytes: []const u8) void {
        self.terminal.out_mutex.lockUncancelable(self.io);
        defer self.terminal.out_mutex.unlock(self.io);
        const repaint = suspendWorkingComposerLocked(self);
        defer restoreWorkingComposerLocked(self, repaint);
        Io.File.stdout().writeStreamingAll(self.io, bytes) catch {};
    }

    pub fn writeStderr(self: *CliContext, bytes: []const u8) void {
        self.terminal.out_mutex.lockUncancelable(self.io);
        defer self.terminal.out_mutex.unlock(self.io);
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
        output.writeAskDelta(&aw.writer, chunk) catch return;
        cli.writeStdout(aw.written());
        return;
    }
    if (cli.json_mode or !cli.stream_to_stdout) return;

    cli.terminal.out_mutex.lockUncancelable(cli.io);
    defer cli.terminal.out_mutex.unlock(cli.io);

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
        output.writeAskTool(&aw.writer, agent_name, tool_name, summary, is_error) catch return;
        cli.writeStdout(aw.written());
        return;
    }
    if (cli.json_mode) return;

    cli.terminal.out_mutex.lockUncancelable(cli.io);
    defer cli.terminal.out_mutex.unlock(cli.io);
    const approval = cli.modal_state.tool_approval;
    cli.modal_state.tool_approval = null;
    const repaint = suspendWorkingComposerLocked(cli);
    defer restoreWorkingComposerLocked(cli, repaint);
    cli.flushMarkdownLocked();

    const cols = if (cli.is_tty) stdoutCols() else 100;

    var aw: Io.Writer.Allocating = .init(cli.gpa);
    defer aw.deinit();
    output.writeToolCallBlock(
        wrapTextUtf8,
        cli.gpa,
        &aw.writer,
        cli.is_tty,
        cols,
        agent_name,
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

const sanitizeTerminalText = output.sanitizeTerminalText;

test "terminal tool summary aligns explicit newlines and automatic wraps" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const width = 42;
    try output.writeToolCallBlock(wrapTextUtf8, gpa, &out.writer, true, width, "main", "bash", "{}", "bash `python3 - <<'PY'\nimport os, pexpect, re, tempfile` (exit 0)", "", &.{}, true, false);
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

pub fn runAsk(cli: *CliContext, prompt: []const u8) !void {
    const start_traces = cli.agent.tool_traces.entries.items.len;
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

    cli.terminal.out_mutex.lockUncancelable(cli.io);
    cli.flushMarkdownLocked();
    cli.terminal.out_mutex.unlock(cli.io);

    if (cli.stream_json or cli.json_mode) {
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        try output.writeAskResult(&aw.writer, .{
            .response = reply,
            .provider = cli.agent.provider_config.preset.asString(),
            .model = cli.agent.provider_config.model,
            .session_id = cli.agent.session_id,
            .usage = cli.agent.usage,
        }, if (cli.stream_json) .done else .{ .json = cli.agent.tool_traces.entries.items[start_traces..] });
        cli.writeStdout(aw.written());
    } else if (cli.renderer.has_output and !cli.is_tty) {
        cli.writeStdout("\n");
    } else if (!cli.renderer.has_output and reply.len > 0) {
        cli.printStdout("{s}\n", .{reply});
    }
}

pub fn refreshCliSkills(cli: *CliContext, home_dir: ?[]const u8) void {
    var next = config.discoverSkills(cli.gpa, cli.io, home_dir) catch return;
    cli.plugin_mgr.appendEnabledSkills(&next) catch {};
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
    var modal_context = modalContext(cli);
    if (!cli.json_mode) cli.plugin_mgr.ui_host.setBackend(modal_context.backend());
    defer cli.plugin_mgr.ui_host.setBackend(.{});

    if (cli.is_tty) {
        try cli.hook_reg.addNative(.{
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

    // Minimal fx.sh-style full-width header directly in native scrollback
    if (cli.is_tty) {
        printHeader(cli);
    }

    if (initial_prompt) |p| {
        if (cli.is_tty) refreshGitBranch(cli);
        try executeInteractiveTurn(cli, p);
    }

    var history: std.ArrayList([]u8) = .empty;
    defer {
        for (history.items) |h| cli.gpa.free(h);
        history.deinit(cli.gpa);
    }

    while (true) {
        if (cli.is_tty) refreshGitBranch(cli);
        const input_action: tty_input.InputAction = if (cli.terminal.popQueuedFront()) |line| queued: {
            composerPrompt(cli).clearInlinePromptAndPrintSubmitted(line);
            break :queued .{ .line = line };
        } else if (cli.is_tty)
            try tty_input.readInlineInputTty(composerPrompt(cli), history.items)
        else
            try tty_input.readLineNonTty(cli.gpa, cli.io);

        switch (input_action) {
            .eof => break,
            .toggle_detail => {
                printRecentDetails(cli, 5);
                continue;
            },
            .line => |raw| {
                defer cli.gpa.free(raw);
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                const has_images = cli.terminal.pending_images.items.len > 0;
                if (trimmed.len == 0 and !has_images) continue;

                const effective_prompt = if (trimmed.len > 0) trimmed else "Describe or analyze the attached image(s).";
                if (trimmed.len > 0) {
                    try history.append(cli.gpa, try cli.gpa.dupe(u8, trimmed));
                }

                if (trimmed.len > 0 and trimmed[0] == '/') {
                    cli.terminal.clearPendingImages();
                    const keep_going = try commands.handleSlashCommand(cli, trimmed);
                    if (!keep_going) break;
                    continue;
                }

                try executeInteractiveTurn(cli, effective_prompt);
            },
        }
    }
}

fn executeInteractiveTurn(cli: *CliContext, prompt: []const u8) !void {
    return executeInteractiveTurnOpts(cli, prompt, true);
}

pub fn executeInteractiveTurnOpts(cli: *CliContext, prompt: []const u8, expand_mentions: bool) !void {
    cli.renderer.reset();

    if (cli.is_tty) {
        const a_col = md.agentColor(cli.agent.name);
        cli.printStdout("  {s}{s}@{s}{s}\n", .{ md.BOLD, a_col, cli.agent.name, md.RESET });
    }

    var turn_images = cli.terminal.pending_images;
    cli.terminal.pending_images = .empty;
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
    cli.terminal.out_mutex.lockUncancelable(cli.io);
    cli.terminal.working_started_ns = Io.Clock.awake.now(cli.io).nanoseconds;
    cli.terminal.cancelling_started_ns = null;
    cli.terminal.working_total_tokens = cli.agent.usage.total_tokens;
    cli.modal_state.tool_approval = null;
    cli.terminal.out_mutex.unlock(cli.io);

    const outcome = running: {
        var watcher_stop = false;
        const handoff = &cli.modal_state.handoff;
        const watcher = if (cli.is_tty and !cli.json_mode)
            std.Thread.spawn(.{}, tty_input.watchWorkingInput, .{ composerPrompt(cli), handoff, &watcher_stop }) catch null
        else
            null;
        defer if (watcher) |t| {
            // Synchronous turn callbacks have released modal input before we restore termios.
            handoff.stopWorkingInput(&cli.terminal, &watcher_stop);
            t.join();
        };
        break :running cli.agent.runTurnWithImages(expanded, turn_images.items, .{
            .ctx = cli,
            .on_text_delta = onTextDelta,
            .on_tool_result = onToolResult,
            .cancel_flag = &cli.cancel_flag,
        });
    };
    const reply = outcome catch |err| {
        cli.terminal.out_mutex.lockUncancelable(cli.io);
        cli.flushMarkdownLocked();
        cli.terminal.out_mutex.unlock(cli.io);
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

    cli.terminal.out_mutex.lockUncancelable(cli.io);
    cli.flushMarkdownLocked();
    cli.terminal.out_mutex.unlock(cli.io);

    cli.writeStdout("\n");
}

pub fn printRecentDetails(cli: *CliContext, count: usize) void {
    const traces = cli.agent.tool_traces.entries.items;
    const cols = if (traces.len == 0) 0 else stdoutCols();
    output.printRecentDetails(cli.gpa, traces, count, cols, cli, struct {
        fn write(ctx: ?*anyopaque, bytes: []const u8) void {
            const c: *CliContext = @ptrCast(@alignCast(ctx.?));
            c.writeStdout(bytes);
        }
    }.write);
}

const termCols = composer.termCols;
const stdoutCols = composer.stdoutCols;
const wrapTextUtf8 = composer.wrapTextUtf8;
const sync_update_begin = composer.sync_update_begin;
const sync_update_end = composer.sync_update_end;

const utf8DisplayCols = output.utf8DisplayCols;
const writeRule = output.writeRule;

fn printHeader(cli: *CliContext) void {
    const cols = termCols();
    const avail = if (cols > 4) cols - 4 else 16;
    const a_col = md.agentColor(cli.agent.name);

    const model = cli.agent.provider_config.model;
    const provider = cli.agent.provider_config.preset.asString();
    const model_fmt = "{s} ({s})";
    const version_label = "v" ++ @import("build_options").version;

    var plain_aw: Io.Writer.Allocating = .init(cli.gpa);
    defer plain_aw.deinit();
    plain_aw.writer.print("badger " ++ version_label ++ "  ·  {s}  ·  " ++ model_fmt, .{
        cli.agent.name,
        model,
        provider,
    }) catch return;

    var out: Io.Writer.Allocating = .init(cli.gpa);
    defer out.deinit();
    out.writer.writeByte('\n') catch return;

    if (utf8DisplayCols(plain_aw.written()) <= avail) {
        out.writer.print(
            "  {s}{s}badger{s} {s}" ++ version_label ++ "{s}  {s}·{s}  {s}{s}{s}  {s}·{s}  {s}" ++ model_fmt ++ "{s}\n",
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
    const branch = readGitBranch(cli.gpa, cli.io, cli.cwd);
    cli.terminal.out_mutex.lockUncancelable(cli.io);
    defer cli.terminal.out_mutex.unlock(cli.io);
    if (cli.terminal.git_branch) |old| cli.gpa.free(old);
    cli.terminal.git_branch = branch;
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

fn composerPrompt(cli: *CliContext) composer.Prompt {
    return .{
        .terminal = &cli.terminal,
        .agent_name = cli.agent.name,
        .ui_host = &cli.plugin_mgr.ui_host,
        .modal_active = &cli.modal_state.handoff.active,
        .picker_active = &cli.picker_active,
        .cancel_flag = &cli.cancel_flag,
        .ctx = cli,
        .idleDetails = composerIdleDetails,
        .buildMenu = composerMenu,
    };
}

fn composerIdleDetails(ctx: *anyopaque) composer.IdleDetails {
    const cli: *CliContext = @ptrCast(@alignCast(ctx));
    return .{ .model = cli.agent.provider_config.model, .total_tokens = cli.agent.usage.total_tokens };
}

fn composerMenu(ctx: *anyopaque, text: []const u8, cursor: usize, dismissed: bool) composer.ComposerMenu {
    const cli: *CliContext = @ptrCast(@alignCast(ctx));
    return buildComposerMenu(cli, text, cursor, dismissed);
}

fn modalContext(cli: *CliContext) modals.Context {
    return .{
        .prompt = composerPrompt(cli),
        .state = &cli.modal_state,
        .is_tty = cli.is_tty,
        .flushMarkdownLocked = struct {
            fn call(ctx: *anyopaque) void {
                const caller: *CliContext = @ptrCast(@alignCast(ctx));
                caller.flushMarkdownLocked();
            }
        }.call,
    };
}

fn suspendWorkingComposerLocked(cli: *CliContext) bool {
    return composerPrompt(cli).suspendWorkingComposerLocked();
}

fn restoreWorkingComposerLocked(cli: *CliContext, repaint: bool) void {
    composerPrompt(cli).restoreWorkingComposerLocked(repaint);
}

fn toolRequiresDefaultApproval(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, "bash") or
        std.mem.eql(u8, tool_name, "write_file") or
        std.mem.eql(u8, tool_name, "edit_file");
}

fn onPreToolApprovalHook(ctx_ptr: ?*anyopaque, gpa: std.mem.Allocator, payload: hooks.HookPayload) hooks.Decision {
    const cli: *CliContext = @ptrCast(@alignCast(ctx_ptr.?));
    if (!cli.is_tty or cli.json_mode) return .{ .allow = true };
    if (!cli.plugin_mgr.isPluginEnabled("approvals") and !payload.ask_requested) return .{ .allow = true };

    const tool_name = payload.tool_name orelse return .{ .allow = true };
    // Keep cli.approvals_enabled in sync if toggled directly
    if (!cli.approvals_enabled and !payload.ask_requested) return .{ .allow = true };

    const cwd = cli.cwd;
    var eval = cli.approval_policy.evaluateWithIo(cli.io, tool_name, payload.tool_args, cwd, payload.ask_requested) catch {
        return .{ .allow = true };
    };
    defer eval.deinit(gpa);

    if (!eval.needs_prompt) return .{ .allow = true };

    const choice = modals.promptApprovalCardTty(modalContext(cli), tool_name, payload.tool_args, payload.ask_reason, &eval);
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

pub fn persistPwdApprovals(cli: *CliContext, upd: config.PwdApprovalUpdate) bool {
    const home = if (cli.env) |e| e.get("HOME") else null;
    config.updatePwdApprovals(cli.gpa, cli.io, home, cli.cwd, upd) catch |err| {
        if (!cli.json_mode) {
            cli.printStdout("  {s}warning: could not save ~/.badger/approvals.json ({s}){s}\n", .{ md.FG_WARN, @errorName(err), md.RESET });
        }
        return false;
    };
    return true;
}

const ComposerMenu = composer.ComposerMenu;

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
        var idx_buf: [commands.SLASH_COMMANDS.len]usize = undefined;
        const matches = commands.matchingSlashCommands(text, false, &idx_buf);
        for (matches) |idx| {
            const cmd = commands.SLASH_COMMANDS[idx];
            menu.items.append(cli.gpa, .{
                .label = cmd.name,
                .desc = cmd.desc,
                .insert_text = cmd.name,
            }) catch break;
        }
        for (cli.plugin_mgr.commands.items) |pc| {
            if (!cli.plugin_mgr.isPluginEnabled(pc.plugin_name)) continue;
            if (pc.name.len >= text.len and std.ascii.eqlIgnoreCase(pc.name[0..text.len], text)) {
                menu.items.append(cli.gpa, .{
                    .label = pc.name,
                    .desc = pc.description,
                    .insert_text = pc.name,
                }) catch break;
            }
        }
        for (cli.mcp_mgr.prompts.items) |mp| {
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
        for (cli.mcp_mgr.resources.items) |mr| {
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
                    if (cli.mcp_mgr.readResourceByServerName(srv_name, uri)) |content| {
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

test "containsIgnoreCase matches case-insensitive substrings" {
    try std.testing.expect(containsIgnoreCase("src/config.zig", "CONF"));
    try std.testing.expect(!containsIgnoreCase("src/config.zig", "xyz"));
}

test "tool blocks format edits and cap previews" {
    const gpa = std.testing.allocator;

    // writeToolCallBlock produces clean non-TTY block with indented content
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try output.writeToolCallBlock(
        wrapTextUtf8,
        gpa,
        &aw.writer,
        false,
        80,
        "main",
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
    try output.writeToolCallBlock(wrapTextUtf8, gpa, &long_aw.writer, false, 40, "main", "read_file", "{}", "read_file big.js (1/1 lines)", &long_line, &.{}, null, false);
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
    try output.writeToolCallBlock(wrapTextUtf8, gpa, &edit_aw.writer, false, 40, "main", "edit_file", big_edit_args, "edit_file src/x.zig (ok)", "Edited", &.{}, null, false);
    try std.testing.expect(std.mem.indexOf(u8, edit_aw.written(), "| + const replacement = true;") != null);
}
