const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const types = @import("types.zig");
const agent_mod = @import("agent.zig");
const hub_mod = @import("hub.zig");
const md = @import("markdown.zig");
const session = @import("session.zig");
const hooks = @import("hooks.zig");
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
    approvals_enabled: bool = true,
    stream_to_stdout: bool = true,
    json_mode: bool = false,
    stream_json: bool = false,
    out_mutex: Io.Mutex = .init,
    renderer: md.StreamRenderer,
    // Inline prompt & streaming state (guarded by out_mutex)
    turn_active: bool = false,
    tool_approval: ?bool = null,
    approval_overlay: ?[]u8 = null,
    working_input: bool = false,
    working_total_tokens: u64 = 0,
    working_draft: std.ArrayList(u8) = .empty,
    queued_input: std.ArrayList([]u8) = .empty,
    pending_events: std.ArrayList([]u8) = .empty,
    prompt_active: bool = false,
    prompt_cursor_row: usize = 0,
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
        return .{
            .gpa = gpa,
            .io = io,
            .agent = agent,
            .hub = hub,
            .is_tty = is_tty,
            .json_mode = json_mode,
            .renderer = md.StreamRenderer.init(gpa, is_tty and !json_mode),
        };
    }

    pub fn deinit(self: *CliContext) void {
        if (self.prompt_text.len > 0) self.gpa.free(self.prompt_text);
        if (self.approval_overlay) |frame| self.gpa.free(frame);
        self.working_draft.deinit(self.gpa);
        for (self.queued_input.items) |line| self.gpa.free(line);
        self.queued_input.deinit(self.gpa);
        for (self.pending_events.items) |ev| self.gpa.free(ev);
        self.pending_events.deinit(self.gpa);
        for (self.owned_cfg_strings.items) |s| self.gpa.free(s);
        self.owned_cfg_strings.deinit(self.gpa);
        for (self.workspace_files.items) |f| self.gpa.free(f);
        self.workspace_files.deinit(self.gpa);
        for (self.skills.items) |*sk| sk.deinit(self.gpa);
        self.skills.deinit(self.gpa);
        self.renderer.deinit();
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

fn onToolResult(ctx_ptr: ?*anyopaque, agent_name: []const u8, tool_name: []const u8, summary: []const u8, render_lines: []const []const u8, is_error: bool) void {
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
    const dot_color = if (is_error) md.FG_RED else if (approval != null) md.FG_GREEN else md.FG_DIM;
    const dot = if (is_error) "✗" else if (approval != null) "✓" else "●";
    const approval_label = if (approval) |allowed| (if (allowed) "Approved · " else "Denied · ") else "";
    const display = if (approval == false) ToolDisplay{ .detail = tool_name } else toolDisplay(summary, is_error);
    const local = std.mem.eql(u8, agent_name, cli.agent.name);

    const line = if (cli.is_tty)
        std.fmt.allocPrint(
            cli.gpa,
            "  {s}{s}{s} {s}{s}{s}{s}{s}{s}{s}{s}{s}\n",
            .{
                dot_color,                 dot,                           md.RESET,
                md.agentColor(agent_name), if (local) "" else agent_name, md.RESET,
                if (local) "" else " · ",
                md.FG_SECONDARY,           approval_label,                display.verb,
                display.detail,            md.RESET,
            },
        ) catch return
    else
        std.fmt.allocPrint(cli.gpa, "  {s} [{s}] {s}\n", .{ dot, agent_name, summary }) catch return;
    defer cli.gpa.free(line);

    Io.File.stderr().writeStreamingAll(cli.io, line) catch {};

    // Tier-2 custom tool rendering lines supplied by plugin
    for (render_lines) |rl| {
        const rline = if (cli.is_tty)
            std.fmt.allocPrint(cli.gpa, "    {s}│{s} {s}{s}\n", .{ md.FG_DIM, md.RESET, rl, md.RESET }) catch continue
        else
            std.fmt.allocPrint(cli.gpa, "    | {s}\n", .{rl}) catch continue;
        defer cli.gpa.free(rline);
        Io.File.stderr().writeStreamingAll(cli.io, rline) catch {};
    }
}

const ToolDisplay = struct { verb: []const u8 = "", detail: []const u8 };

fn toolDisplay(summary: []const u8, is_error: bool) ToolDisplay {
    if (std.mem.startsWith(u8, summary, "bash `")) return .{ .detail = summary["bash ".len..] };
    if (is_error) return .{ .detail = summary };
    if (std.mem.startsWith(u8, summary, "spawn_agent ") and std.mem.endsWith(u8, summary, " (process started)")) {
        return .{ .verb = "Started ", .detail = summary["spawn_agent ".len .. summary.len - " (process started)".len] };
    }
    if (std.mem.startsWith(u8, summary, "read_file ")) return .{ .verb = "Read ", .detail = summary["read_file ".len..] };
    if (std.mem.startsWith(u8, summary, "send_message -> ")) return .{ .verb = "Sent message to ", .detail = summary["send_message -> ".len..] };
    return .{ .detail = summary };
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
        drawComposerBelowModalLocked(cli, approval_frame_rows);
        return;
    }

    if (cli.turn_active and (!cli.working_input or cli.approval_active.load(.acquire))) {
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
    try cli.hub.startEventWatcher(cli, onBusEvent);
    defer cli.hub.stopEventWatcher();

    const start_traces = cli.hub.traces.items.len;
    cli.renderer.reset();

    const reply = try cli.agent.runTurn(prompt, .{
        .ctx = cli,
        .on_text_delta = onTextDelta,
        .on_tool_result = onToolResult,
    });
    defer cli.gpa.free(reply);

    cli.out_mutex.lockUncancelable(cli.io);
    cli.flushMarkdownLocked();
    cli.out_mutex.unlock(cli.io);

    cli.hub.pollEvents();
    cli.hub.shutdownChildren();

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

    // Minimal fx.sh-style header directly in native scrollback
    if (cli.is_tty) {
        const a_col = md.agentColor(cli.agent.name);
        cli.printStdout(
            "\n  {s}{s}badger{s} {s}v0.1.0{s}  {s}·{s}  {s}{s}{s} {s}(pid {d}){s}  {s}·{s}  {s}{s}{s}\n  {s}────────────────────────────────────────────────────────────{s}\n\n",
            .{
                md.BOLD,
                md.FG_HEADING,
                md.RESET,
                md.FG_DIM,
                md.RESET,
                md.FG_DIM,
                md.RESET,
                a_col,
                cli.agent.name,
                md.RESET,
                md.FG_DIM,
                hub_mod.currentPid(),
                md.RESET,
                md.FG_DIM,
                md.RESET,
                md.FG_SECONDARY,
                cli.agent.provider_config.model,
                md.RESET,
                md.FG_DIM,
                md.RESET,
            },
        );
    }

    if (initial_prompt) |p| {
        cli.hub.setPeerStatus(cli.agent.name, cli.agent.provider_config.model, .running);
        try executeInteractiveTurn(cli, p);
    }

    var history: std.ArrayList([]u8) = .empty;
    defer {
        for (history.items) |h| cli.gpa.free(h);
        history.deinit(cli.gpa);
    }

    while (true) {
        cli.hub.setPeerStatus(cli.agent.name, cli.agent.provider_config.model, .idle);

        const input_action: InputAction = if (cli.queued_input.items.len > 0) queued: {
            const line = cli.queued_input.orderedRemove(0);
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
                if (trimmed.len == 0) continue;

                try history.append(cli.gpa, try cli.gpa.dupe(u8, trimmed));

                if (trimmed[0] == '/') {
                    const keep_going = try handleSlashCommand(cli, trimmed);
                    if (!keep_going) break;
                    continue;
                }

                // Hybrid @mention routing: `@peer msg` or `@all msg` routes directly over the bus
                if (trimmed[0] == '@' and trimmed.len > 1) {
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
                                cli.printStdout("  {s}→ routed to @{s}{s}\n\n", .{ md.FG_DIM, mention, md.RESET });
                                continue;
                            }
                        } else {
                            if (cli.hub.session_id.len > 0) {
                                session.appendRoomMessage(cli.gpa, cli.io, cli.hub.session_id, "you", cli.agent.name, body) catch {};
                            }
                            cli.hub.setPeerStatus(cli.agent.name, cli.agent.provider_config.model, .running);
                            try executeInteractiveTurn(cli, body);
                            continue;
                        }
                    }
                }

                if (cli.hub.session_id.len > 0) {
                    session.appendRoomMessage(cli.gpa, cli.io, cli.hub.session_id, "you", cli.agent.name, trimmed) catch {};
                }
                cli.hub.setPeerStatus(cli.agent.name, cli.agent.provider_config.model, .running);
                try executeInteractiveTurn(cli, trimmed);
            },
        }
    }
}

fn executeInteractiveTurn(cli: *CliContext, prompt: []const u8) !void {
    return executeInteractiveTurnOpts(cli, prompt, true);
}

fn executeInteractiveTurnOpts(cli: *CliContext, prompt: []const u8, expand_mentions: bool) !void {
    cli.renderer.reset();

    if (cli.is_tty) {
        const a_col = md.agentColor(cli.agent.name);
        cli.printStdout("  {s}{s}@{s}{s}\n", .{ md.BOLD, a_col, cli.agent.name, md.RESET });
    }

    const expanded = if (expand_mentions)
        try expandFilesAndSkills(cli, prompt)
    else
        try cli.gpa.dupe(u8, prompt);
    defer cli.gpa.free(expanded);

    cli.cancel_flag.store(false, .release);
    cli.out_mutex.lockUncancelable(cli.io);
    cli.turn_active = true;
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
        break :running cli.agent.runTurn(expanded, .{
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
            cli.printStderr("\n  {s}✗ error: {s}{s}\n\n", .{ md.FG_RED, @errorName(err), md.RESET });
        }
        return;
    };
    defer cli.gpa.free(reply);

    cli.out_mutex.lockUncancelable(cli.io);
    cli.flushMarkdownLocked();
    cli.turn_active = false;
    cli.out_mutex.unlock(cli.io);

    if (cli.hub.session_id.len > 0 and reply.len > 0) {
        session.appendRoomMessage(cli.gpa, cli.io, cli.hub.session_id, cli.agent.name, "you", reply) catch {};
    }

    cli.writeStdout("\n");
    cli.hub.pollEvents();
    cli.flushPendingEvents();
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
            \\    {s}/apikey <key>{s}                      Hot-swap & persist API key (OS keychain / auth.json)
            \\    {s}/login [provider] [headless]{s}       Authenticate via OAuth PKCE (OpenRouter) & save key
            \\    {s}/approvals [on|off]{s}               Toggle interactive Accept/Deny tool approval cards
            \\    {s}/agents{s}                            List sibling peer processes on the bus
            \\    {s}/plugins [enable|disable <name>]{s}   List or toggle built-in and external plugins
            \\    {s}/skills{s}                            List workspace, global, plugin, and built-in skills
            \\    {s}/mcp [add|remove ...]{s}             Inspect or manage MCP servers, resources, and prompts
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
            md.FG_LINK,               md.RESET,
        });
        cli.printStdout(
            \\    {s}/reload{s}                            Hot-reload plugins and skills without restarting
            \\    {s}/detail{s}                            Show full output of recent tool calls (or Ctrl+O)
            \\    {s}/status{s}                            Show session, provider, usage, and bus path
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
        });
        return true;
    }

    if (std.mem.eql(u8, head, "/approvals")) {
        if (it.next()) |arg| {
            if (std.ascii.eqlIgnoreCase(arg, "on")) {
                cli.approvals_enabled = true;
                persistGlobalSettings(cli);
            } else if (std.ascii.eqlIgnoreCase(arg, "off")) {
                cli.approvals_enabled = false;
                persistGlobalSettings(cli);
            } else {
                cli.printStdout("  {s}Usage: /approvals [on|off]{s}\n\n", .{ md.FG_DIM, md.RESET });
                return true;
            }
        }
        const st = if (cli.approvals_enabled) "on (prompts on bash, write_file, edit_file, or ask hooks)" else "off (auto-approve unless a hook blocks)";
        cli.printStdout("  {s}Tool approvals:{s} {s}\n\n", .{ md.FG_DIM, md.RESET, st });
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
                const name_dup = try cli.gpa.dupe(u8, name);
                errdefer cli.gpa.free(name_dup);

                var srv_cfg: mcp.ServerConfig = undefined;
                if (is_http) {
                    const url_dup = try cli.gpa.dupe(u8, target);
                    errdefer cli.gpa.free(url_dup);
                    const auth_dup = if (auth_header) |ah| try cli.gpa.dupe(u8, ah) else null;
                    srv_cfg = .{
                        .name = name_dup,
                        .transport = .http,
                        .url = url_dup,
                        .auth_header = auth_dup,
                    };
                } else {
                    const cmd_dup = try cli.gpa.dupe(u8, target);
                    errdefer cli.gpa.free(cmd_dup);
                    const owned_args = try cli.gpa.alloc([]u8, extra_args.items.len);
                    var filled: usize = 0;
                    errdefer {
                        for (owned_args[0..filled]) |a| cli.gpa.free(a);
                        cli.gpa.free(owned_args);
                    }
                    for (extra_args.items, 0..) |a, idx| {
                        owned_args[idx] = try cli.gpa.dupe(u8, a);
                        filled = idx + 1;
                    }
                    srv_cfg = .{
                        .name = name_dup,
                        .transport = .stdio,
                        .command = cmd_dup,
                        .args = owned_args,
                    };
                }

                _ = cli.hub.mcp_mgr.removeServerByName(name);
                cli.hub.mcp_mgr.addAndConnect(srv_cfg) catch |err| {
                    cli.printStdout("  {s}Failed to connect MCP server '{s}': {s}{s}\n\n", .{ md.FG_RED, name, @errorName(err), md.RESET });
                    return true;
                };

                var saved_label: []const u8 = "session-only";
                var cfg_path_owned: ?[]u8 = null;
                defer if (cfg_path_owned) |p| cli.gpa.free(p);
                if (save) {
                    const home = if (cli.env) |e| e.get("HOME") else null;
                    const cfg_path: []const u8 = if (global and home != null) blk: {
                        cfg_path_owned = try std.fmt.allocPrint(cli.gpa, "{s}/.badger/config.json", .{home.?});
                        break :blk cfg_path_owned.?;
                    } else ".badger/config.json";

                    if (config.upsertMcpServerInConfig(
                        cli.gpa,
                        cli.io,
                        cfg_path,
                        name,
                        if (is_http) target else null,
                        if (is_http) auth_header else null,
                        if (!is_http) target else null,
                        if (!is_http) extra_args.items else &.{},
                    )) |_| {
                        saved_label = cfg_path;
                    } else |err| {
                        cli.printStderr("  {s}Connected '{s}' but failed to save to {s}: {s}{s}\n", .{
                            md.FG_RED, name, cfg_path, @errorName(err), md.RESET,
                        });
                        saved_label = "session-only (save failed)";
                    }
                }

                cli.printStdout("  {s}Connected MCP server '{s}' ({s}, saved: {s}).{s}\n\n", .{
                    md.FG_DIM, name, if (is_http) "http" else "stdio", saved_label, md.RESET,
                });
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
                const disconnected = cli.hub.mcp_mgr.removeServerByName(name);
                var removed_from_cfg = false;
                if (save) {
                    const home = if (cli.env) |e| e.get("HOME") else null;
                    var cfg_path_owned: ?[]u8 = null;
                    defer if (cfg_path_owned) |p| cli.gpa.free(p);
                    const cfg_path: []const u8 = if (global and home != null) blk: {
                        cfg_path_owned = try std.fmt.allocPrint(cli.gpa, "{s}/.badger/config.json", .{home.?});
                        break :blk cfg_path_owned.?;
                    } else ".badger/config.json";
                    removed_from_cfg = config.removeMcpServerFromConfig(cli.gpa, cli.io, cfg_path, name) catch false;
                }
                if (disconnected or removed_from_cfg) {
                    cli.printStdout("  {s}Removed MCP server '{s}'.{s}\n\n", .{ md.FG_DIM, name, md.RESET });
                } else {
                    cli.printStdout("  {s}MCP server '{s}' not found.{s}\n\n", .{ md.FG_RED, name, md.RESET });
                }
                return true;
            }

            cli.printStdout("  {s}Usage: /mcp | /mcp add [--no-save] [--global] [--auth <header>] <name> <url|cmd...> | /mcp remove <name>{s}\n\n", .{ md.FG_DIM, md.RESET });
            return true;
        }

        if (cli.hub.mcp_mgr.servers.items.len == 0) {
            cli.printStdout("  {s}(no MCP servers connected){s}\n\n", .{ md.FG_DIM, md.RESET });
            return true;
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
        cli.hub.plugin_mgr.reload(cli.hub.hook_reg, cli.hub.mcp_mgr, home) catch |err| {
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

    if (std.mem.eql(u8, head, "/apikey")) {
        if (it.next()) |new_key| {
            const key_dup = try cli.dupeCfg(new_key);
            cli.agent.provider_config.api_key = key_dup;
            cli.hub.provider_config.api_key = key_dup;
            const home = if (cli.env) |e| e.get("HOME") else null;
            if (auth.saveApiKey(cli.gpa, cli.io, home, cli.agent.provider_config.preset.asString(), key_dup)) |backend| {
                cli.printStdout("  {s}API key updated for{s} {s}{s}{s} {s}(saved to {s}){s}\n\n", .{
                    md.FG_DIM, md.RESET, md.FG_HEADING, cli.agent.provider_config.preset.asString(), md.RESET, md.FG_DIM, backend.label(), md.RESET,
                });
            } else |_| {
                cli.printStdout("  {s}API key updated in memory for{s} {s}{s}{s}\n\n", .{
                    md.FG_DIM, md.RESET, md.FG_HEADING, cli.agent.provider_config.preset.asString(), md.RESET,
                });
            }
        } else {
            const status_s = if (cli.agent.provider_config.api_key.len > 0) "configured" else "not set";
            cli.printStdout("  {s}API key ({s}):{s} {s}\n\n", .{
                md.FG_DIM, cli.agent.provider_config.preset.asString(), md.RESET, status_s,
            });
        }
        return true;
    }

    if (std.mem.eql(u8, head, "/login")) {
        var target_preset = cli.agent.provider_config.preset;
        var headless = false;
        while (it.next()) |arg| {
            if (std.ascii.eqlIgnoreCase(arg, "headless") or std.ascii.eqlIgnoreCase(arg, "--headless")) {
                headless = true;
            } else if (types.ProviderPreset.fromString(arg)) |pr| {
                target_preset = pr;
            }
        }
        if (target_preset != .openrouter) {
            cli.printStdout(
                "  {s}Provider '{s}' does not expose OAuth PKCE — save its key with /apikey <key> (stored in OS keychain / auth.json).{s}\n\n",
                .{ md.FG_DIM, target_preset.asString(), md.RESET },
            );
            return true;
        }
        const key = auth.runOpenRouterPkceLogin(cli.gpa, cli.io, headless) catch |err| {
            cli.printStdout("  {s}✗ OAuth PKCE login failed: {s}{s}\n\n", .{ md.FG_RED, @errorName(err), md.RESET });
            return true;
        };
        defer cli.gpa.free(key);
        const key_dup = try cli.dupeCfg(key);
        cli.agent.provider_config.preset = .openrouter;
        cli.agent.provider_config.base_url = types.ProviderPreset.openrouter.defaultBaseUrl();
        cli.agent.provider_config.api_key = key_dup;
        cli.hub.provider_config = cli.agent.provider_config;

        const home = if (cli.env) |e| e.get("HOME") else null;
        const backend = auth.saveApiKey(cli.gpa, cli.io, home, "openrouter", key_dup) catch .auth_file;
        persistGlobalSettings(cli);
        cli.printStdout("  {s}✓ Authenticated with openrouter{s} {s}(saved to {s}){s}\n\n", .{
            md.FG_GREEN, md.RESET, md.FG_DIM, backend.label(), md.RESET,
        });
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
    cli.printStdout("\n  {s}╭─ Full tool output (last {d}) ─────────────────────────────{s}\n", .{ md.FG_DIM, total - start, md.RESET });
    for (cli.hub.traces.items[start..]) |t| {
        const a_col = md.agentColor(t.agent_name);
        cli.printStdout("  {s}│{s} {s}{s}{s} {s}{s}{s}\n", .{ md.FG_DIM, md.RESET, a_col, t.agent_name, md.RESET, md.FG_HEADING, t.summary, md.RESET });
        var lines = std.mem.splitScalar(u8, t.full_output, '\n');
        var shown: usize = 0;
        while (lines.next()) |l| {
            if (shown >= 18) {
                cli.printStdout("  {s}│   … (output trimmed in detail preview){s}\n", .{ md.FG_DIM, md.RESET });
                break;
            }
            cli.printStdout("  {s}│{s}   {s}{s}{s}\n", .{ md.FG_DIM, md.RESET, md.FG_SECONDARY, l, md.RESET });
            shown += 1;
        }
        cli.printStdout("  {s}│{s}\n", .{ md.FG_DIM, md.RESET });
    }
    cli.printStdout("  {s}╰───────────────────────────────────────────────────────────{s}\n\n", .{ md.FG_DIM, md.RESET });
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

    var buf = cli.working_draft;
    cli.working_draft = .empty;
    defer buf.deinit(cli.gpa);
    var cursor: usize = buf.items.len;
    var hist_idx: usize = history.len;
    cli.slash_menu_idx = 0;
    cli.slash_menu_dismissed = false;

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
            if (buf.items.len == 0 and cli.hub.hasUnreadMessages(cli.agent.name)) {
                clearInlinePrompt(cli);
                return .peer_messages;
            }
            continue;
        }

        const b = r.interface.takeByte() catch {
            clearInlinePrompt(cli);
            return .eof;
        };

        var menu = buildComposerMenu(cli, buf.items, cursor, cli.slash_menu_dismissed);
        defer menu.deinit(cli.gpa);

        switch (b) {
            '\r', '\n' => {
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
                if (buf.items.len > 0) {
                    buf.clearRetainingCapacity();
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
                if (buf.items.len == 0) {
                    clearInlinePrompt(cli);
                    return .eof;
                }
            },
            15 => { // Ctrl+O
                clearInlinePrompt(cli);
                return .toggle_detail;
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
                while (cursor > 0 and buf.items[cursor - 1] != ' ') {
                    _ = buf.orderedRemove(cursor - 1);
                    cursor -= 1;
                }
                cli.slash_menu_idx = 0;
                cli.slash_menu_dismissed = false;
                renderInlinePrompt(cli, buf.items, cursor);
            },
            127, 8 => {
                if (cursor > 0) {
                    _ = buf.orderedRemove(cursor - 1);
                    cursor -= 1;
                    cli.slash_menu_idx = 0;
                    cli.slash_menu_dismissed = false;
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
                if (b1 == '[') {
                    const b2 = r.interface.takeByte() catch continue;
                    switch (b2) {
                        'A' => {
                            if (menu.items.items.len > 0) {
                                cli.slash_menu_idx = if (cli.slash_menu_idx == 0) menu.items.items.len - 1 else cli.slash_menu_idx - 1;
                                renderInlinePrompt(cli, buf.items, cursor);
                            } else if (hist_idx > 0) {
                                hist_idx -= 1;
                                buf.clearRetainingCapacity();
                                try buf.appendSlice(cli.gpa, history[hist_idx]);
                                cursor = buf.items.len;
                                renderInlinePrompt(cli, buf.items, cursor);
                            }
                        },
                        'B' => {
                            if (menu.items.items.len > 0) {
                                cli.slash_menu_idx = (cli.slash_menu_idx + 1) % menu.items.items.len;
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
                        },
                        'C' => {
                            if (cursor < buf.items.len) {
                                cursor += 1;
                                renderInlinePrompt(cli, buf.items, cursor);
                            }
                        },
                        'D' => {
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
                    cli.slash_menu_idx = 0;
                    cli.slash_menu_dismissed = false;
                    renderInlinePrompt(cli, buf.items, cursor);
                }
            },
        }
    }
}

fn formatTokens(gpa: std.mem.Allocator, tok: u64) []u8 {
    if (tok >= 1000) {
        const k = tok / 1000;
        const tenths = (tok % 1000) / 100;
        return std.fmt.allocPrint(gpa, "{d}.{d}k tok", .{ k, tenths }) catch return gpa.dupe(u8, "0 tok") catch unreachable;
    }
    return std.fmt.allocPrint(gpa, "{d} tok", .{tok}) catch return gpa.dupe(u8, "0 tok") catch unreachable;
}

fn termCols() usize {
    if (builtin.os.tag == .linux) {
        var ws: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        const rc = std.os.linux.ioctl(std.posix.STDOUT_FILENO, std.os.linux.T.IOCGWINSZ, @intFromPtr(&ws));
        if (rc == 0 and ws.col >= 20) return ws.col;
    } else if (builtin.os.tag == .macos) {
        var ws: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        const tiocgwinsz = 0x40087468; // Darwin's TIOCGWINSZ
        if (std.c.ioctl(std.posix.STDOUT_FILENO, tiocgwinsz, &ws) == 0 and ws.col >= 20) return ws.col;
    }
    return 80;
}

fn renderInlinePrompt(cli: *CliContext, text: []const u8, cursor: usize) void {
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    renderInlinePromptLocked(cli, text, cursor);
}

fn renderInlinePromptLocked(cli: *CliContext, text: []const u8, cursor: usize) void {
    const cols = termCols();
    const total_tokens = if (cli.working_input) cli.working_total_tokens else cli.agent.usage.total_tokens;
    const tok_str = formatTokens(cli.gpa, total_tokens);
    defer cli.gpa.free(tok_str);

    // Build single-line footer with live peer status dots and clip to terminal width so footer never wraps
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

    const footer_base = if (peer_aw.written().len > 0)
        std.fmt.allocPrint(
            cli.gpa,
            "{s} · {s} · {s} · Ctrl+O details · /help",
            .{ cli.agent.name, tok_str, peer_aw.written() },
        ) catch return
    else
        std.fmt.allocPrint(
            cli.gpa,
            "{s} · {s} · {s} · Ctrl+O details · /help",
            .{ cli.agent.name, cli.agent.provider_config.model, tok_str },
        ) catch return;
    defer cli.gpa.free(footer_base);

    const footer_raw = if (plugin_status != null and plugin_status.?.len > 0)
        std.fmt.allocPrint(cli.gpa, "{s} · {s}", .{ footer_base, plugin_status.? }) catch return
    else
        cli.gpa.dupe(u8, footer_base) catch return;
    defer cli.gpa.free(footer_raw);
    const max_footer = if (cols > 4) cols - 4 else 16;
    const footer_txt = truncateUtf8Safe(footer_raw, max_footer);

    const a_col = md.agentColor(cli.agent.name);

    // Optional live autocomplete card (/, @ files, or $ skills) rendered ABOVE the composer
    var menu: ComposerMenu = if (cli.working_input) .{} else buildComposerMenu(cli, text, cursor, cli.slash_menu_dismissed);
    defer menu.deinit(cli.gpa);

    var aw: Io.Writer.Allocating = .init(cli.gpa);
    defer aw.deinit();
    const redraw = cli.prompt_active;
    if (redraw) beginInlineRedraw(&aw.writer, cli.prompt_cursor_row) catch return;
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
                const clipped = truncateUtf8Safe(wl, max_wline);
                aw.writer.print("  {s}│{s} {s}{s}{s}\n", .{ md.FG_DIM, md.RESET, md.FG_SECONDARY, clipped, md.RESET }) catch {};
                card_rows += 1;
            }
        } else |_| {}
    }

    if (menu.items.items.len > 0) {
        const sel = @min(cli.slash_menu_idx, menu.items.items.len - 1);
        const max_vis: usize = 7;
        const vis_count: usize = @min(menu.items.items.len, max_vis);
        const win_start = if (sel >= vis_count) sel - vis_count + 1 else 0;

        aw.writer.print("  {s}╭─ {s} ", .{ md.FG_ACCENT, menu.title }) catch {};
        const title_used = menu.title.len + 4;
        const rule_len = if (title_used < 58) 58 - title_used else 4;
        var r_i: usize = 0;
        while (r_i < rule_len) : (r_i += 1) aw.writer.writeAll("─") catch {};
        aw.writer.print("{s}\n", .{md.RESET}) catch {};

        for (menu.items.items[win_start .. win_start + vis_count], win_start..) |item, match_i| {
            const is_sel = (match_i == sel);
            const label_col: usize = if (menu.kind == .file) 28 else 14;
            const pad_len = if (item.label.len < label_col) label_col - item.label.len else 1;
            if (is_sel) {
                aw.writer.print("  {s}│{s} {s}{s}› {s}{s}", .{
                    md.FG_ACCENT, md.RESET, md.BG_SURFACE, md.BOLD ++ md.FG_ACCENT, item.label, md.RESET,
                }) catch {};
                aw.writer.print("{s}", .{md.BG_SURFACE}) catch {};
                var p: usize = 0;
                while (p < pad_len) : (p += 1) aw.writer.writeByte(' ') catch {};
                aw.writer.print("{s}{s} {s}\n", .{ md.FG_HEADING, item.desc, md.RESET }) catch {};
            } else {
                aw.writer.print("  {s}│{s}   {s}{s}{s}", .{ md.FG_ACCENT, md.RESET, md.FG_HEADING, item.label, md.RESET }) catch {};
                var p: usize = 0;
                while (p < pad_len) : (p += 1) aw.writer.writeByte(' ') catch {};
                aw.writer.print("{s}{s}{s}\n", .{ md.FG_DIM, item.desc, md.RESET }) catch {};
            }
        }
        aw.writer.print("  {s}╰──────────────────────────────────────────────────────────{s}\n", .{ md.FG_ACCENT, md.RESET }) catch {};
        card_rows = vis_count + 2;
    }

    const active_footer = if (menu.items.items.len > 0)
        truncateUtf8Safe(
            if (menu.kind == .slash)
                "↑/↓ navigate · Tab complete · Enter run · Esc close"
            else
                "↑/↓ navigate · Tab/Enter insert · Esc close",
            max_footer,
        )
    else
        footer_txt;

    // Prefix "  ┃ " occupies 4 display columns
    const total_chars = 4 + text.len;
    const last_text_row: usize = if (total_chars == 0) 0 else (total_chars - 1) / cols;
    const cur_pos = 4 + cursor;
    const cur_row: usize = if (cur_pos > 0 and cur_pos == total_chars and (cur_pos % cols) == 0)
        last_text_row
    else
        @min(cur_pos / cols, last_text_row);
    const cur_col: usize = if (cur_pos > 0 and cur_pos == total_chars and (cur_pos % cols) == 0)
        cols
    else
        (cur_pos % cols) + 1; // 1-based ANSI column

    // Print card (optional) + prompt + footer (on row card_rows + last_text_row + 1), then move cursor back up to cur_row
    const up_rows = (last_text_row + 1) - cur_row;
    aw.writer.print(
        "  {s}┃{s} {s}{s}{s}\n  {s}{s}{s}\x1b[{d}A\r\x1b[{d}G",
        .{
            a_col,
            md.RESET,
            md.FG_HEADING,
            text,
            md.RESET,
            md.FG_DIM,
            active_footer,
            md.RESET,
            up_rows,
            cur_col,
        },
    ) catch return;

    if (redraw) aw.writer.writeAll(sync_update_end) catch return;
    // Keep an owned snapshot for bus events that repaint from another thread.
    const snapshot = if (text.len > 0) cli.gpa.dupe(u8, text) catch return else &.{};
    if (cli.prompt_text.len > 0) cli.gpa.free(cli.prompt_text);
    cli.prompt_text = snapshot;
    cli.prompt_cursor = cursor;
    cli.prompt_active = true;
    cli.prompt_cursor_row = card_rows + cur_row;
    CliContext.writeStdoutUnlocked(aw.written(), cli.io);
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
    const erase = "\r\x1b[J";
    if (cursor_row == 0) return erase;
    return std.fmt.bufPrint(buf, "\x1b[{d}A" ++ erase, .{cursor_row}) catch erase;
}

fn clearInlinePromptLocked(cli: *CliContext) void {
    if (!cli.prompt_active) return;
    var erase_buf: [32]u8 = undefined;
    CliContext.writeStdoutUnlocked(inlinePromptErase(&erase_buf, cli.prompt_cursor_row), cli.io);
    cli.prompt_active = false;
    cli.prompt_cursor_row = 0;
}

fn clearInlinePromptAndPrintSubmitted(cli: *CliContext, text: []const u8) void {
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    clearInlinePromptLocked(cli);

    const a_col = md.agentColor(cli.agent.name);
    const out = std.fmt.allocPrint(
        cli.gpa,
        "  {s}┃{s}{s} {s}you{s}{s}  {s}{s} {s}\n\n",
        .{ a_col, md.RESET, md.BG_SURFACE, md.FG_DIM, md.RESET, md.BG_SURFACE, md.FG_HEADING, text, md.RESET },
    ) catch return;
    defer cli.gpa.free(out);
    CliContext.writeStdoutUnlocked(out, cli.io);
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
    const should_ask = payload.ask_requested or (cli.approvals_enabled and toolRequiresDefaultApproval(tool_name));
    if (!should_ask) return .{ .allow = true };

    const approved = promptApprovalCardTty(cli, tool_name, payload.tool_args, payload.ask_reason);
    if (approved) {
        return .{ .allow = true };
    }
    return .{
        .allow = false,
        .reason = gpa.dupe(u8, "denied by user") catch null,
    };
}

const approval_erase = "\r\x1b[J";
const approval_max_width = 76;
const approval_frame_rows = 4;

fn renderApprovalCard(cli: *CliContext, tool_name: []const u8, detail: []const u8, width: usize, page: usize, page_count: usize, selected: u8, redraw: bool) bool {
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    const show_composer = cli.working_input;

    const shell = std.mem.eql(u8, tool_name, "bash");
    const title = if (!shell) "Allow tool: " else if (width >= 20) "Run shell command?" else "Run command?";
    const tool_label = if (shell) "" else truncateUtf8Safe(tool_name, (width -| title.len) / 2);
    var page_buf: [32]u8 = undefined;
    const page_label = if (page_count > 1 and width >= 34) std.fmt.bufPrint(&page_buf, "  {d}/{d}", .{ page + 1, page_count }) catch "" else "";
    const approve = if (width >= 39) "[y] Approve once" else if (width >= 26) "[y] Allow" else "[y]";
    const deny = if (width >= 26) "[n] Deny" else "[n]";
    const page_keys = if (page_count <= 1) "" else if (width >= 39) "  [ / ] Page" else "  [/]";
    const rule_chars: [approval_max_width]["─".len]u8 = @splat("─".*);
    const rule = std.mem.asBytes(&rule_chars);
    const title_rule = width -| (title.len + tool_label.len + page_label.len + 2);
    const out = std.fmt.allocPrint(cli.gpa, "{s}  {s}╭─ {s}{s}{s}{s} {s}{s}{s}\n" ++
        "  {s}│{s} {s}{s}{s}\n" ++
        "  {s}│{s} {s}{s}{s}  {s}{s}{s}{s}\n" ++
        "  {s}╰─{s}{s}{s}", .{
        "\r", md.FG_WARN,                          md.BOLD,                                                         title,      tool_label, page_label,
        md.RESET ++ md.FG_WARN,
        rule[0 .. title_rule * "─".len],
        md.RESET,                                                  md.FG_WARN,                          md.RESET,                                                        md.FG_TEXT, detail,     md.RESET,
        md.FG_WARN,                                                md.RESET,                            if (selected == 0) md.BOLD ++ md.FG_ACCENT else md.FG_SECONDARY, approve,    md.RESET,   if (selected == 1) md.BOLD ++ md.FG_RED else md.FG_SECONDARY,
        deny,                                                      md.RESET,                            page_keys,                                                       md.FG_WARN,
        rule[0 .. width * "─".len],
        md.RESET, if (show_composer) "\n" else "\x1b[3F",
    }) catch return false;
    defer if (!show_composer) cli.gpa.free(out);
    if (show_composer) {
        if (cli.approval_overlay) |old| cli.gpa.free(old);
        cli.approval_overlay = out;
    }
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
    if (show_composer) drawComposerBelowModalLocked(cli, approval_frame_rows);
    return true;
}

fn promptApprovalCardTty(cli: *CliContext, tool_name: []const u8, tool_args: ?[]const u8, reason: ?[]const u8) bool {
    const nested = beginModalInput(cli);
    defer endModalInput(cli, nested);
    const fd = Io.File.stdin().handle;
    const orig_termios = std.posix.tcgetattr(fd) catch return true;
    var raw = orig_termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    std.posix.tcsetattr(fd, .FLUSH, raw) catch return true;
    defer std.posix.tcsetattr(fd, .FLUSH, orig_termios) catch {};

    const detail = approvalDetail(cli.gpa, tool_name, tool_args, reason) catch return false;
    defer cli.gpa.free(detail);
    const width = @min(termCols() - 5, approval_max_width);
    var pages: std.ArrayList([]const u8) = .empty;
    defer pages.deinit(cli.gpa);
    var start: usize = 0;
    while (start < detail.len) {
        const end = approvalPageEnd(detail, start, width);
        pages.append(cli.gpa, detail[start..end]) catch return false;
        start = end;
    }

    var page: usize = 0;
    var selected: u8 = 0;
    if (!renderApprovalCard(cli, tool_name, pages.items[page], width, page, pages.items.len, selected, false)) return false;

    var byte_buf: [1]u8 = undefined;
    var r = Io.File.stdin().reader(cli.io, &byte_buf);

    var approved: bool = false;
    while (true) {
        const b = r.interface.takeByte() catch {
            approved = false;
            break;
        };
        switch (b) {
            '\r', '\n', ' ' => {
                approved = (selected == 0);
                break;
            },
            'y', 'Y' => {
                approved = true;
                break;
            },
            'n', 'N', 3, 4 => {
                approved = false;
                break;
            },
            '\t', 'h', 'l', 'H', 'L' => {
                selected = 1 - selected;
                _ = renderApprovalCard(cli, tool_name, pages.items[page], width, page, pages.items.len, selected, true);
            },
            '[', ']' => {
                page = if (b == '[') page -| 1 else @min(page + 1, pages.items.len - 1);
                _ = renderApprovalCard(cli, tool_name, pages.items[page], width, page, pages.items.len, selected, true);
            },
            27 => {
                // Escape sequence (Left/Right arrow) or bare Esc to deny
                var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
                const has_more = (std.posix.poll(&fds, 30) catch 0) > 0;
                if (!has_more) {
                    approved = false;
                    break;
                }
                const b1 = r.interface.takeByte() catch continue;
                if (b1 == '[') {
                    const b2 = r.interface.takeByte() catch continue;
                    if (b2 == 'C' or b2 == 'D') {
                        selected = 1 - selected;
                        _ = renderApprovalCard(cli, tool_name, pages.items[page], width, page, pages.items.len, selected, true);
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
    cli.tool_approval = approved;

    return approved;
}

const SlashCmd = struct {
    name: []const u8,
    desc: []const u8,
};

const SLASH_COMMANDS = [_]SlashCmd{
    .{ .name = "/provider", .desc = "Hot-swap provider preset & endpoint" },
    .{ .name = "/model", .desc = "Hot-swap active model or Azure deployment" },
    .{ .name = "/apikey", .desc = "Hot-swap & persist API key (keychain/auth.json)" },
    .{ .name = "/login", .desc = "Authenticate via OAuth PKCE (OpenRouter)" },
    .{ .name = "/approvals", .desc = "Toggle Accept/Deny tool approval cards" },
    .{ .name = "/agents", .desc = "List sibling peer processes on the bus" },
    .{ .name = "/plugins", .desc = "List or toggle built-in & external plugins" },
    .{ .name = "/skills", .desc = "List workspace, global, plugin, and built-in skills" },
    .{ .name = "/mcp", .desc = "List connected MCP servers, tools, resources, and prompts" },
    .{ .name = "/reload", .desc = "Hot-reload plugins and skills" },
    .{ .name = "/detail", .desc = "Show full output of recent tool calls" },
    .{ .name = "/status", .desc = "Show session, provider, usage & bus path" },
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

fn persistGlobalSettings(cli: *CliContext) void {
    const home = if (cli.env) |e| e.get("HOME") else null;
    config.saveGlobalConfig(cli.gpa, cli.io, home, cli.agent.provider_config, cli.approvals_enabled) catch {};
}

fn applyModelHotSwap(cli: *CliContext, new_model: []const u8) !void {
    const dup = try cli.dupeCfg(new_model);
    cli.agent.provider_config.model = dup;
    cli.hub.provider_config.model = dup;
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
    const resolved_url = url_arg orelse (if (cli.env) |e| preset.resolveBaseUrlFromEnv(e) else preset.defaultBaseUrl());
    if (resolved_url.len == 0) {
        cli.printStdout(
            "  {s}Endpoint URL required for {s}. Usage: /provider {s} <endpoint_url> [model/deployment] [api_key]{s}\n\n",
            .{ md.FG_RED, preset.asString(), preset.asString(), md.RESET },
        );
        return;
    }

    const home = if (cli.env) |e| e.get("HOME") else null;
    const resolved_model = model_arg orelse (if (cli.env) |e| preset.resolveModelFromEnv(e) else preset.defaultModel());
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
    cli.agent.provider_config.base_url = url_dup;
    cli.agent.provider_config.model = model_dup;
    cli.agent.provider_config.api_key = key_dup;
    if (preset == .azure_foundry) {
        if (cli.env) |e| {
            cli.agent.provider_config.api_version = e.get("AZURE_OPENAI_API_VERSION");
        }
    } else {
        cli.agent.provider_config.api_version = null;
    }

    cli.hub.provider_config = cli.agent.provider_config;
    cli.hub.setPeerStatus(cli.agent.name, model_dup, .idle);
    persistGlobalSettings(cli);

    const key_note = if (key_dup.len > 0 or preset == .ollama) "key ok" else "no key — run /apikey <key>";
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

fn renderPickerCard(cli: *CliContext, title: []const u8, items: []const PickerItem, selected: usize, redraw: bool) void {
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);

    const visible_count = @min(items.len, picker_max_visible_rows);
    const first = pickerFirstVisible(items.len, selected);
    var aw: Io.Writer.Allocating = .init(cli.gpa);
    defer aw.deinit();
    // Header, card bottom, and instructions each add one row above the footer.
    if (redraw) beginInlineRedraw(&aw.writer, visible_count + 3) catch return;

    aw.writer.print("  {s}╭─ {s} ", .{ md.FG_ACCENT, title }) catch {};
    const title_used = title.len + 4;
    const rule_len = if (title_used < 58) 58 - title_used else 4;
    var r_i: usize = 0;
    while (r_i < rule_len) : (r_i += 1) aw.writer.writeAll("─") catch {};
    aw.writer.print("{s}\n", .{md.RESET}) catch {};

    for (items[first..][0..visible_count], first..) |item, idx| {
        const is_sel = (idx == selected);
        const dot = if (item.active) "●" else " ";
        const pad_len = if (item.label.len < 16) 16 - item.label.len else 1;
        if (is_sel) {
            aw.writer.print("  {s}│{s} {s}{s}› {s} {s}{s}", .{
                md.FG_ACCENT, md.RESET, md.BG_SURFACE, md.BOLD ++ md.FG_ACCENT, dot, item.label, md.RESET,
            }) catch {};
            aw.writer.print("{s}", .{md.BG_SURFACE}) catch {};
            var p: usize = 0;
            while (p < pad_len) : (p += 1) aw.writer.writeByte(' ') catch {};
            aw.writer.print("{s}{s} {s}\n", .{ md.FG_HEADING, item.detail, md.RESET }) catch {};
        } else {
            const dot_col = if (item.active) md.FG_ACCENT else md.FG_DIM;
            aw.writer.print("  {s}│{s}   {s}{s}{s} {s}{s}{s}", .{
                md.FG_ACCENT, md.RESET, dot_col, dot, md.RESET, md.FG_HEADING, item.label, md.RESET,
            }) catch {};
            var p: usize = 0;
            while (p < pad_len) : (p += 1) aw.writer.writeByte(' ') catch {};
            aw.writer.print("{s}{s}{s}\n", .{ md.FG_DIM, item.detail, md.RESET }) catch {};
        }
    }

    aw.writer.print(
        "  {s}╰──────────────────────────────────────────────────────────{s}\n" ++
            "  {s}┃{s} {s}↑/↓ to choose · Enter to switch · Esc to cancel{s}\n" ++
            "  {s}{s} · {s}",
        .{
            md.FG_ACCENT,                                md.RESET,
            md.FG_ACCENT,                                md.RESET,
            md.FG_DIM,                                   md.RESET,
            md.FG_DIM,                                   cli.agent.name,
            cli.agent.provider_config.preset.asString(),
        },
    ) catch return;
    if (items.len > visible_count) aw.writer.print(" · {d}/{d}", .{ selected + 1, items.len }) catch return;
    aw.writer.writeAll(md.RESET) catch return;
    if (redraw) aw.writer.writeAll(sync_update_end) catch return;

    CliContext.writeStdoutUnlocked(aw.written(), cli.io);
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

    var selected: usize = @min(initial_idx, items.len - 1);
    renderPickerCard(cli, title, items, selected, false);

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
                renderPickerCard(cli, title, items, selected, true);
            },
            'k', 'K' => {
                selected = if (selected == 0) items.len - 1 else selected - 1;
                renderPickerCard(cli, title, items, selected, true);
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
                        renderPickerCard(cli, title, items, selected, true);
                    } else if (b2 == 'B') {
                        selected = (selected + 1) % items.len;
                        renderPickerCard(cli, title, items, selected, true);
                    }
                }
            },
            else => {},
        }
    }

    // Clear the picker card + composer cleanly
    cli.out_mutex.lockUncancelable(cli.io);
    defer cli.out_mutex.unlock(cli.io);
    const up_rows = @min(items.len, picker_max_visible_rows) + 3;
    var seq_buf: [32]u8 = undefined;
    const seq = std.fmt.bufPrint(&seq_buf, "\x1b[{d}A\r\x1b[J", .{up_rows}) catch "\r\x1b[J";
    CliContext.writeStdoutUnlocked(seq, cli.io);

    return chosen;
}

fn runProviderPicker(cli: *CliContext) !void {
    const presets = [_]types.ProviderPreset{
        .openrouter,
        .opencode_go,
        .azure_foundry,
        .openai,
        .ollama,
        .custom,
    };
    const details = [_][]const u8{
        "https://openrouter.ai/api/v1",
        "https://opencode.ai/inference/go/openai/v1",
        "Azure AI Foundry deployment",
        "https://api.openai.com/v1",
        "http://127.0.0.1:11434/v1",
        "Custom OpenAI-compatible URL",
    };

    var items: [presets.len]PickerItem = undefined;
    var initial_idx: usize = 0;
    for (presets, 0..) |p, idx| {
        const active = (cli.agent.provider_config.preset == p);
        if (active) initial_idx = idx;
        items[idx] = .{
            .label = p.asString(),
            .detail = details[idx],
            .active = active,
        };
    }

    if (promptPickerCardTty(cli, "Select provider", &items, initial_idx)) |sel| {
        try applyProviderHotSwap(cli, presets[sel], null, null, null);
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

    const dismissed = matchingSlashCommands("/pro", true, &buf);
    try std.testing.expectEqual(@as(usize, 0), dismissed.len);

    const with_arg = matchingSlashCommands("/model gpt-4o", false, &buf);
    try std.testing.expectEqual(@as(usize, 0), with_arg.len);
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
    if (!cli.approval_active.load(.acquire)) {
        const repaint = suspendWorkingComposerLocked(cli);
        defer restoreWorkingComposerLocked(cli, repaint);
        var buf: [64]u8 = undefined;
        const notice = std.fmt.bufPrint(&buf, "  Queued ({d})\n", .{cli.queued_input.items.len}) catch return;
        CliContext.writeStdoutUnlocked(notice, cli.io);
    }
}

fn workingEscapeIsCancel(fd: std.posix.fd_t) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((std.posix.poll(&fds, 25) catch 0) <= 0) return true;
    var byte: [1]u8 = undefined;
    if ((std.posix.read(fd, &byte) catch 0) != 1) return true;
    if (byte[0] != '[' and byte[0] != 'O') return false;
    // Consume navigation and other terminal escape sequences without cancelling the turn.
    while ((std.posix.poll(&fds, 10) catch 0) > 0) {
        if ((std.posix.read(fd, &byte) catch 0) != 1 or byte[0] >= 0x40) break;
    }
    return false;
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

    while (!stop_flag.load(.acquire)) {
        if (cli.approval_active.load(.acquire)) {
            Io.sleep(cli.io, Io.Duration.fromMilliseconds(30), .awake) catch {};
            continue;
        }
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if ((std.posix.poll(&fds, 30) catch 0) <= 0) continue;
        const submitted = input: {
            cli.out_mutex.lockUncancelable(cli.io);
            defer cli.out_mutex.unlock(cli.io);
            if (stop_flag.load(.acquire) or cli.approval_active.load(.acquire)) continue;
            var byte: [1]u8 = undefined;
            if ((std.posix.read(fd, &byte) catch 0) != 1) continue;
            const draft = &cli.working_draft;
            switch (byte[0]) {
                3 => cli.cancel_flag.store(true, .release),
                27 => if (workingEscapeIsCancel(fd)) cli.cancel_flag.store(true, .release),
                8, 127 => draft.shrinkRetainingCapacity(lastDraftChar(draft.items)),
                21 => draft.clearRetainingCapacity(), // Ctrl+U
                '\r', '\n' => {
                    const trimmed = std.mem.trim(u8, draft.items, " \t");
                    if (trimmed.len == 0 or cli.queued_input.items.len >= 32) continue;
                    const line = cli.gpa.dupe(u8, trimmed) catch continue;
                    draft.clearRetainingCapacity();
                    drawWorkingComposerLocked(cli);
                    break :input line;
                },
                32...126, 128...255 => if (draft.items.len < 16 * 1024) draft.append(cli.gpa, byte[0]) catch {},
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
    const max_w = if (cols > 8) cols - 8 else 24;

    while (true) {
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        const redraw = drawn_rows > 0;
        if (redraw) beginInlineRedraw(&aw.writer, drawn_rows) catch break;
        const t = truncateUtf8Safe(title, max_w);
        const m = truncateUtf8Safe(message, max_w);
        aw.writer.print("  {s}╭─ {s}{s}{s}\n", .{ md.FG_ACCENT, md.FG_HEADING, t, md.RESET }) catch {};
        var rows: usize = 1;
        if (m.len > 0) {
            aw.writer.print("  {s}│{s} {s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_SECONDARY, m, md.RESET }) catch {};
            rows += 1;
        }
        const yes_pill = if (selected == 0) "\x1b[7m  Yes  \x1b[27m" else "  Yes  ";
        const no_pill = if (selected == 1) "\x1b[7m  No  \x1b[27m" else "  No  ";
        aw.writer.print("  {s}╰─{s} {s}{s}{s}  {s}{s}{s}   {s}(←/→, Enter, y/n, Esc){s}\n", .{
            md.FG_ACCENT, md.RESET, md.FG_GREEN, yes_pill, md.RESET, md.FG_RED, no_pill, md.RESET, md.FG_DIM, md.RESET,
        }) catch {};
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
    const max_w = if (cols > 10) cols - 10 else 24;

    while (true) {
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        const redraw = drawn_rows > 0;
        if (redraw) beginInlineRedraw(&aw.writer, drawn_rows) catch break;
        aw.writer.print("  {s}╭─ {s}{s}{s}  {s}(↑/↓, Enter, Esc){s}\n", .{
            md.FG_ACCENT, md.FG_HEADING, truncateUtf8Safe(title, max_w), md.RESET, md.FG_DIM, md.RESET,
        }) catch {};
        var rows: usize = 1;
        for (options, 0..) |opt, idx| {
            const clipped = truncateUtf8Safe(opt, max_w);
            if (idx == selected) {
                aw.writer.print("  {s}│{s} {s}▸ {s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_HEADING, clipped, md.RESET }) catch {};
            } else {
                aw.writer.print("  {s}│{s}   {s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_SECONDARY, clipped, md.RESET }) catch {};
            }
            rows += 1;
        }
        aw.writer.print("  {s}╰──────────────────────────────────────────────{s}\n", .{ md.FG_ACCENT, md.RESET }) catch {};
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
    const max_w = if (cols > 10) cols - 10 else 24;

    while (true) {
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        const redraw = drawn_rows > 0;
        if (redraw) beginInlineRedraw(&aw.writer, drawn_rows) catch break;
        aw.writer.print("  {s}╭─ {s}{s}{s}  {s}(Enter submit · Esc cancel){s}\n", .{
            md.FG_ACCENT, md.FG_HEADING, truncateUtf8Safe(title, max_w), md.RESET, md.FG_DIM, md.RESET,
        }) catch {};
        if (text.items.len == 0) {
            aw.writer.print("  {s}╰─{s} {s}{s}{s}\n", .{ md.FG_ACCENT, md.RESET, md.FG_DIM, truncateUtf8Safe(placeholder, max_w), md.RESET }) catch {};
        } else {
            aw.writer.print("  {s}╰─{s} {s}{s}{s}█\n", .{ md.FG_ACCENT, md.RESET, md.FG_HEADING, truncateUtf8Safe(text.items, max_w), md.RESET }) catch {};
        }
        if (redraw and !cli.working_input) aw.writer.writeAll(sync_update_end) catch break;
        CliContext.writeStdoutUnlocked(aw.written(), cli.io);
        if (cli.working_input) drawComposerBelowModalLocked(cli, 0);
        if (redraw and cli.working_input) CliContext.writeStdoutUnlocked(sync_update_end, cli.io);
        drawn_rows = 2;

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
    const card_width = if (cols > 8) cols - 8 else 24;

    while (true) {
        if (drawn_rows > 0) {
            var cbuf: [32]u8 = undefined;
            const clr = std.fmt.bufPrint(&cbuf, "\x1b[{d}A\r\x1b[J", .{drawn_rows}) catch "\r\x1b[J";
            CliContext.writeStdoutUnlocked(clr, cli.io);
        }
        var aw: Io.Writer.Allocating = .init(cli.gpa);
        defer aw.deinit();
        aw.writer.print("  {s}╭─ {s}{s}{s}\n", .{ md.FG_ACCENT, md.FG_HEADING, truncateUtf8Safe(title, card_width), md.RESET }) catch {};
        var rows: usize = 1;
        for (cur_lines.items) |l| {
            aw.writer.print("  {s}│{s} {s}{s}\n", .{ md.FG_ACCENT, md.RESET, truncateUtf8Safe(l, card_width), md.RESET }) catch {};
            rows += 1;
        }
        aw.writer.print("  {s}╰──────────────────────────────────────────────{s}\n", .{ md.FG_ACCENT, md.RESET }) catch {};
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
