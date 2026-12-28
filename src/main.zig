const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const badger = @import("badger");

const VERSION = "0.1.0";

const Mode = enum {
    interactive,
    ask,
    peer,
    sessions,
    skills,
    plugin,
    spawn,
    send,
    ls,
    read,
    wait,
    stop,
    login,
    logout,
    help,
    version,
};

const ParsedArgs = struct {
    mode: Mode = .interactive,
    prompt: ?[]const u8 = null,
    second_arg: ?[]const u8 = null,
    plugin_args: []const []const u8 = &.{},
    provider_preset: ?badger.types.ProviderPreset = null,
    base_url: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    peer_key_socket: ?[]const u8 = null,
    peer_reservation: ?[]const u8 = null,
    model: ?[]const u8 = null,
    api_version: ?[]const u8 = null,
    continue_latest: bool = false,
    resume_id: ?[]const u8 = null,
    json_output: bool = false,
    stream_json: bool = false,
    headless: bool = false,
    pane_mode: bool = false,
    shared_workspace: bool = false,
    clean_worktrees: bool = false,
    follow: bool = false,
    wait_ms: u32 = 0,
    timeout_ms: u32 = 30_000,
    until_done: bool = false,
    from_name: ?[]const u8 = null,
    as_name: ?[]const u8 = null,
    skills_buf: [16][]const u8 = undefined,
    skills_len: usize = 0,
    // Multi-process peer flags
    bus_dir: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    session_root: ?[]const u8 = null,
    peer_name: ?[]const u8 = null,
    spawner_name: ?[]const u8 = null,
    task: ?[]const u8 = null,
    system_prompt: ?[]const u8 = null,

    fn skillsSlice(self: *const ParsedArgs) []const []const u8 {
        return self.skills_buf[0..self.skills_len];
    }
};

fn parseArgs(args: []const []const u8) !ParsedArgs {
    var out: ParsedArgs = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            out.mode = .help;
            return out;
        }
        if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
            out.mode = .version;
            return out;
        }
        if (std.mem.eql(u8, arg, "ask") and out.mode == .interactive and out.prompt == null) {
            out.mode = .ask;
            continue;
        }
        if (std.mem.eql(u8, arg, "peer") and out.mode == .interactive and out.prompt == null) {
            out.mode = .peer;
            continue;
        }
        if (std.mem.eql(u8, arg, "sessions") and out.mode == .interactive and out.prompt == null) {
            out.mode = .sessions;
            continue;
        }
        if (std.mem.eql(u8, arg, "skills") and out.mode == .interactive and out.prompt == null) {
            out.mode = .skills;
            continue;
        }
        if (std.mem.eql(u8, arg, "plugin") and out.mode == .interactive and out.prompt == null) {
            out.mode = .plugin;
            out.plugin_args = args[i + 1 ..];
            return out;
        }
        if (std.mem.eql(u8, arg, "spawn") and out.mode == .interactive and out.prompt == null) {
            out.mode = .spawn;
            continue;
        }
        if (std.mem.eql(u8, arg, "send") and out.mode == .interactive and out.prompt == null) {
            out.mode = .send;
            continue;
        }
        if (std.mem.eql(u8, arg, "ls") and out.mode == .interactive and out.prompt == null) {
            out.mode = .ls;
            continue;
        }
        if (std.mem.eql(u8, arg, "read") and out.mode == .interactive and out.prompt == null) {
            out.mode = .read;
            continue;
        }
        if (std.mem.eql(u8, arg, "wait") and out.mode == .interactive and out.prompt == null) {
            out.mode = .wait;
            continue;
        }
        if (std.mem.eql(u8, arg, "stop") and out.mode == .interactive and out.prompt == null) {
            out.mode = .stop;
            continue;
        }
        if (std.mem.eql(u8, arg, "login") and out.mode == .interactive and out.prompt == null) {
            out.mode = .login;
            continue;
        }
        if (std.mem.eql(u8, arg, "logout") and out.mode == .interactive and out.prompt == null) {
            out.mode = .logout;
            continue;
        }
        if (std.mem.eql(u8, arg, "--headless")) {
            out.headless = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--pane")) {
            out.pane_mode = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--shared") or std.mem.eql(u8, arg, "--no-worktree")) {
            out.shared_workspace = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--worktree")) {
            out.shared_workspace = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--clean")) {
            out.clean_worktrees = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--follow") or std.mem.eql(u8, arg, "-f")) {
            out.follow = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--stream-json")) {
            out.stream_json = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--from")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.from_name = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--as")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.as_name = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--wait-ms")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.wait_ms = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidNumber;
            continue;
        }
        if (std.mem.eql(u8, arg, "--timeout-ms")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.timeout_ms = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidNumber;
            continue;
        }
        if (std.mem.eql(u8, arg, "--until")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.until_done = std.ascii.eqlIgnoreCase(args[i], "done");
            continue;
        }
        if (std.mem.eql(u8, arg, "--skill")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            if (out.skills_len < out.skills_buf.len) {
                out.skills_buf[out.skills_len] = args[i];
                out.skills_len += 1;
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            out.json_output = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--continue")) {
            out.continue_latest = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--resume")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.resume_id = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--provider")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.provider_preset = badger.types.ProviderPreset.fromString(args[i]) orelse return error.InvalidProvider;
            continue;
        }
        if (std.mem.eql(u8, arg, "--base-url")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.base_url = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--api-key")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.api_key = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--peer-key-socket")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.peer_key_socket = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--peer-reservation")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.peer_reservation = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--model") or std.mem.eql(u8, arg, "-m")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.model = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--api-version")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.api_version = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--bus")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.bus_dir = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--session")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.session_id = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--session-root")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.session_root = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--name")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.peer_name = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--spawner")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.spawner_name = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--task")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.task = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--system-prompt")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            out.system_prompt = args[i];
            continue;
        }
        if (out.prompt == null) {
            out.prompt = arg;
        } else if (out.second_arg == null) {
            out.second_arg = arg;
        }
    }
    return out;
}

fn printHelp(io: Io) void {
    const text =
        \\badger — native Zig coding agent with multi-process sibling peers, MCP, hooks, and plugins
        \\
        \\Usage:
        \\  badger [options] ["<prompt>"]          Start interactive native-scrollback session
        \\  badger ask [options] ["<prompt>"|-]    Run one non-interactive request (supports stdin, --json, --stream-json)
        \\  badger spawn <name> [options]          Spawn a sibling peer (isolated git worktree by default; --shared to opt out)
        \\  badger send <peer|all> ["<msg>"|-]     Send a message to a running peer (or broadcast to all)
        \\  badger read [--as <p>] [--follow]      Read room or peer inbox messages (--wait-ms, --json)
        \\  badger ls [--json]                     List live peers, PIDs, statuses, worktrees, and unread counts
        \\  badger wait <peer|all> [--until done]  Block until peer(s) become idle/done (--timeout-ms)
        \\  badger stop [peer|all] [--clean]       Stop peer(s) / swarm (--clean removes git worktrees)
        \\  badger skills [--json]                 List discovered SKILL.md Agent Skills
        \\  badger plugin add <source>             Install a plugin from a directory, owner/repo[/subdir][#ref], or git URL
        \\  badger plugin remove <name>            Remove an installed plugin
        \\  badger plugin list [--json]            List installed plugins (see `badger plugin --help`)
        \\  badger sessions [--json]               List saved sessions in this workspace
        \\  badger login [provider] [--headless]   Authenticate via OAuth PKCE (OpenRouter) & save to keychain
        \\  badger logout [provider]               Remove saved credential from keychain / ~/.badger/auth.json
        \\
        \\Options:
        \\  --provider <preset>   openrouter (default) | opencode-go | azure-foundry | openai | ollama | custom
        \\  --base-url <url>      Any OpenAI-compatible API or Azure AI Foundry deployment URL
        \\  --model, -m <id>      Model ID or Azure deployment name
        \\  --api-key <key>       API key (or OS keychain / ~/.badger/auth.json / env var)
        \\  --api-version <ver>   Optional Azure OpenAI api-version (e.g. 2024-10-21)
        \\  --skill <name>        Inject a discovered SKILL.md skill into the agent (repeatable)
        \\  --session <id>        Target session ID (or BADGER_SESSION env var)
        \\  --bus <dir>           Target IPC peer bus directory (or BADGER_BUS env var)
        \\  --name <name>         Peer name on the bus (default: main)
        \\  -c, --continue        Continue the latest saved session in this workspace
        \\  -r, --resume <id>     Resume a specific session by ID
        \\  --json                Structured JSON output
        \\  --stream-json         NDJSON streaming events for `ask` (delta, tool, done)
        \\  -v, --version         Print version
        \\  -h, --help            Show this help
        \\
    ;
    Io.File.stdout().writeStreamingAll(io, text) catch {};
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;

    const args = try init.minimal.args.toSlice(arena);
    const parsed = parseArgs(args) catch |err| {
        std.debug.print("argument error: {s}\n", .{@errorName(err)});
        printHelp(io);
        std.process.exit(2);
    };

    switch (parsed.mode) {
        .help => {
            printHelp(io);
            return;
        },
        .version => {
            var buf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "badger {s}\n", .{VERSION}) catch return;
            Io.File.stdout().writeStreamingAll(io, s) catch {};
            return;
        },
        .sessions => {
            var list = try badger.session.listSessions(gpa, io);
            defer {
                for (list.items) |*s| s.deinit(gpa);
                list.deinit(gpa);
            }
            if (parsed.json_output) {
                var aw: Io.Writer.Allocating = .init(gpa);
                defer aw.deinit();
                var jw: std.json.Stringify = .{ .writer = &aw.writer };
                try jw.beginArray();
                for (list.items) |s| {
                    try jw.beginObject();
                    try jw.objectField("id");
                    try jw.write(s.id);
                    try jw.objectField("messages");
                    try jw.write(s.message_count);
                    try jw.endObject();
                }
                try jw.endArray();
                try aw.writer.writeByte('\n');
                Io.File.stdout().writeStreamingAll(io, aw.written()) catch {};
            } else {
                if (list.items.len == 0) {
                    Io.File.stdout().writeStreamingAll(io, "No saved sessions.\n") catch {};
                } else {
                    for (list.items) |s| {
                        const line = try std.fmt.allocPrint(gpa, "{s}  ({d} room, {d} main msgs)\n", .{ s.id, s.room_count, s.message_count });
                        defer gpa.free(line);
                        Io.File.stdout().writeStreamingAll(io, line) catch {};
                    }
                }
            }
            return;
        },
        .login => {
            const home_dir = env.get("HOME");
            const target_preset: badger.types.ProviderPreset = parsed.provider_preset orelse blk: {
                if (parsed.prompt) |p| {
                    if (badger.types.ProviderPreset.fromString(p)) |pr| break :blk pr;
                }
                break :blk .openrouter;
            };
            if (target_preset != .openrouter) {
                std.debug.print(
                    "Provider '{s}' uses API key authentication.\nRun `badger` and use `/login` to configure it (persists to ~/.badger/config.json), or set {s}.\n",
                    .{ target_preset.asString(), target_preset.defaultEnvKey() },
                );
                return;
            }
            const key = badger.auth.runOpenRouterPkceLogin(gpa, io, parsed.headless) catch |err| {
                std.debug.print("OAuth login failed: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
            defer gpa.free(key);
            const backend = try badger.auth.saveApiKey(gpa, io, home_dir, target_preset.asString(), key);
            badger.config.saveProviderConfig(gpa, io, home_dir, target_preset, .{
                .base_url = target_preset.defaultBaseUrl(),
            }, true) catch {};
            const ok_msg = try std.fmt.allocPrint(
                gpa,
                "  ✓ Authenticated with {s} — saved to {s}.\n",
                .{ target_preset.asString(), backend.label() },
            );
            defer gpa.free(ok_msg);
            Io.File.stdout().writeStreamingAll(io, ok_msg) catch {};
            return;
        },
        .logout => {
            const home_dir = env.get("HOME");
            const target_preset: badger.types.ProviderPreset = parsed.provider_preset orelse blk: {
                if (parsed.prompt) |p| {
                    if (badger.types.ProviderPreset.fromString(p)) |pr| break :blk pr;
                }
                break :blk .openrouter;
            };
            badger.auth.deleteApiKey(gpa, io, home_dir, target_preset.asString());
            const ok_msg = try std.fmt.allocPrint(
                gpa,
                "  ✓ Removed saved credential for {s}.\n",
                .{target_preset.asString()},
            );
            defer gpa.free(ok_msg);
            Io.File.stdout().writeStreamingAll(io, ok_msg) catch {};
            return;
        },
        .skills => {
            var sk_list = try badger.config.discoverSkills(gpa, io, env.get("HOME"));
            defer {
                for (sk_list.items) |*s| s.deinit(gpa);
                sk_list.deinit(gpa);
            }
            if (parsed.json_output) {
                var aw: Io.Writer.Allocating = .init(gpa);
                defer aw.deinit();
                var jw: std.json.Stringify = .{ .writer = &aw.writer };
                try jw.beginArray();
                for (sk_list.items) |s| {
                    try jw.beginObject();
                    try jw.objectField("name");
                    try jw.write(s.name);
                    try jw.objectField("description");
                    try jw.write(s.description);
                    try jw.objectField("path");
                    try jw.write(s.path);
                    try jw.endObject();
                }
                try jw.endArray();
                try aw.writer.writeByte('\n');
                Io.File.stdout().writeStreamingAll(io, aw.written()) catch {};
            } else if (sk_list.items.len == 0) {
                Io.File.stdout().writeStreamingAll(io, "No Agent Skills found in .badger/skills/, .agents/skills/, or ~/.badger/skills/.\n") catch {};
            } else {
                for (sk_list.items) |s| {
                    const line = try std.fmt.allocPrint(gpa, "${s}\t{s}\t({s})\n", .{ s.name, s.description, s.path });
                    defer gpa.free(line);
                    Io.File.stdout().writeStreamingAll(io, line) catch {};
                }
            }
            return;
        },
        .plugin => {
            var out_buf: [1024]u8 = undefined;
            var err_buf: [1024]u8 = undefined;
            var out = Io.File.stdout().writerStreaming(io, &out_buf);
            var err = Io.File.stderr().writerStreaming(io, &err_buf);
            const code = try badger.plugin_install.run(&.{
                .arena = arena,
                .io = io,
                .out = &out.interface,
                .err = &err.interface,
                .home = env.get("HOME"),
                .tmp_dir = env.get("TMPDIR") orelse "/tmp",
                .interactive = (Io.File.stdin().isTty(io) catch false) and (Io.File.stderr().isTty(io) catch false),
            }, parsed.plugin_args, parsed.json_output);
            try err.interface.flush();
            try out.interface.flush();
            if (code != 0) std.process.exit(code);
            return;
        },
        .send, .ls, .read, .wait, .stop => {
            var target = badger.swarm.resolveTarget(gpa, io, env, parsed.bus_dir, parsed.session_id, false) catch {
                std.debug.print("No active badger session found. Pass --session <id> / --bus <dir> or run `badger spawn <name>` first.\n", .{});
                std.process.exit(1);
            };
            defer target.deinit(gpa);

            var hook_reg = badger.hooks.HookRegistry.init(gpa, io);
            defer hook_reg.deinit();
            var mcp_mgr = badger.mcp.McpManager.init(gpa, io);
            defer mcp_mgr.deinit();
            var plugin_mgr = badger.plugins.PluginManager.init(gpa, io);
            defer plugin_mgr.deinit();

            const dummy_cfg: badger.types.ProviderConfig = .{
                .preset = .openrouter,
                .base_url = "",
                .api_key = "",
                .model = "",
            };
            var hub = try badger.hub.AgentHub.init(gpa, io, target.bus_dir, "badger", dummy_cfg, &hook_reg, &mcp_mgr, &plugin_mgr);
            defer hub.deinit();
            hub.owns_bus = false;
            try hub.setSession(target.session_id, parsed.session_root);

            switch (parsed.mode) {
                .ls => try badger.swarm.cmdLs(gpa, io, &hub, parsed.json_output),
                .send => {
                    const to = parsed.prompt orelse {
                        std.debug.print("Usage: badger send <peer|all> \"<message>\"\n", .{});
                        std.process.exit(2);
                    };
                    var stdin_owned: ?[]u8 = null;
                    defer if (stdin_owned) |s| gpa.free(s);
                    const body: []const u8 = if (parsed.second_arg) |msg| blk: {
                        if (std.mem.eql(u8, msg, "-")) {
                            stdin_owned = try badger.swarm.readAllStdin(gpa, io);
                            break :blk std.mem.trim(u8, stdin_owned.?, " \t\r\n");
                        }
                        break :blk msg;
                    } else blk: {
                        stdin_owned = try badger.swarm.readAllStdin(gpa, io);
                        break :blk std.mem.trim(u8, stdin_owned.?, " \t\r\n");
                    };
                    if (body.len == 0) {
                        std.debug.print("Error: message body is empty.\n", .{});
                        std.process.exit(2);
                    }
                    try badger.swarm.cmdSend(gpa, io, &hub, parsed.from_name orelse "cli", to, body, parsed.json_output);
                },
                .read => {
                    try badger.swarm.cmdRead(gpa, io, &hub, .{
                        .as_peer = parsed.as_name,
                        .wait_ms = parsed.wait_ms,
                        .follow = parsed.follow,
                        .json_output = parsed.json_output,
                    });
                },
                .wait => {
                    const ok = try badger.swarm.cmdWait(
                        gpa,
                        io,
                        &hub,
                        parsed.prompt orelse "all",
                        if (parsed.until_done) .done else .idle,
                        parsed.timeout_ms,
                        parsed.json_output,
                    );
                    if (!ok) std.process.exit(124);
                },
                .stop => {
                    try badger.swarm.cmdStop(gpa, io, &hub, parsed.prompt, parsed.clean_worktrees, parsed.json_output);
                },
                else => unreachable,
            }
            return;
        },
        .interactive, .ask, .peer, .spawn => {},
    }

    var hook_reg = badger.hooks.HookRegistry.init(gpa, io);
    defer hook_reg.deinit();
    var mcp_mgr = badger.mcp.McpManager.init(gpa, io);
    defer mcp_mgr.deinit();
    var plugin_mgr = badger.plugins.PluginManager.init(gpa, io);
    defer plugin_mgr.deinit();

    // Claim the launch before credential lookup or RPC plugin initialization.
    var startup_lock: ?Io.File = null;
    defer if (startup_lock) |lock| lock.close(io);
    if (parsed.peer_reservation) |id| {
        if ((parsed.mode != .interactive and parsed.mode != .peer) or parsed.spawner_name == null) {
            return error.InvalidPeerReservation;
        }
        const bus = parsed.bus_dir orelse return error.InvalidPeerReservation;
        const name = parsed.peer_name orelse return error.InvalidPeerReservation;
        var launch_hub = try badger.hub.AgentHub.init(gpa, io, bus, "", .{}, &hook_reg, &mcp_mgr, &plugin_mgr);
        defer launch_hub.deinit();
        launch_hub.owns_bus = false;
        startup_lock = try launch_hub.claimPeerStartup(name, id);
    }

    const home_dir = env.get("HOME");
    var user_cfg = badger.config.loadUserConfig(gpa, io, home_dir);
    defer user_cfg.deinit(gpa);

    const preset: badger.types.ProviderPreset = parsed.provider_preset orelse blk: {
        if (env.get("BADGER_PROVIDER")) |p| {
            if (badger.types.ProviderPreset.fromString(p)) |pr| break :blk pr;
        }
        if (user_cfg.provider) |p| {
            if (badger.types.ProviderPreset.fromString(p)) |pr| break :blk pr;
        }
        break :blk .openrouter;
    };

    const saved_provider = user_cfg.getProviderConfig(preset);
    const same_top_provider = user_cfg.provider != null and std.ascii.eqlIgnoreCase(user_cfg.provider.?, preset.asString());

    const base_url = parsed.base_url orelse
        (if (env.get("BADGER_BASE_URL")) |u| u else null) orelse
        (if (saved_provider) |sp| sp.base_url else null) orelse
        (if (same_top_provider) user_cfg.base_url else null) orelse
        preset.resolveBaseUrlFromEnv(env);
    const model = parsed.model orelse
        env.get("BADGER_MODEL") orelse
        (if (saved_provider) |sp| sp.model else null) orelse
        (if (same_top_provider) user_cfg.model else null) orelse
        preset.resolveModelFromEnv(env);
    const env_key = preset.resolveApiKeyFromEnv(env);
    var saved_cred: ?badger.auth.LoadedCredential = null;
    defer if (saved_cred) |*sc| sc.deinit(gpa);
    const relayed_key = if (parsed.peer_key_socket) |path| blk: {
        if (parsed.mode != .interactive or parsed.bus_dir == null or parsed.spawner_name == null or parsed.api_key != null) {
            return error.InvalidPeerKeySocket;
        }
        break :blk try badger.peer_credential.receive(gpa, io, path);
    } else null;
    defer if (relayed_key) |key| gpa.free(key);
    const explicit_key = parsed.api_key orelse relayed_key;
    const api_key: []const u8 = explicit_key orelse blk: {
        if (env_key.len > 0) break :blk env_key;
        if (badger.auth.loadApiKey(gpa, io, home_dir, preset.asString())) |sc| {
            saved_cred = sc;
            break :blk saved_cred.?.key;
        }
        break :blk "";
    };
    const api_version = parsed.api_version orelse
        env.get("AZURE_OPENAI_API_VERSION") orelse
        (if (saved_provider) |sp| sp.api_version else null) orelse
        (if (same_top_provider) user_cfg.api_version else null);

    if (base_url.len == 0) {
        std.debug.print(
            "Missing endpoint URL for provider '{s}'. Set AZURE_AI_FOUNDRY_ENDPOINT, pass --base-url <url>, or configure via `/login`.\n",
            .{preset.asString()},
        );
        std.process.exit(1);
    }

    if (api_key.len == 0 and preset != .ollama) {
        if (preset == .openrouter) {
            std.debug.print(
                "Missing API key for provider 'openrouter'. Run `badger login` (OAuth PKCE), set OPENROUTER_API_KEY, or pass --api-key.\n",
                .{},
            );
        } else {
            std.debug.print(
                "Missing API key for provider '{s}'. Set {s} (or BADGER_API_KEY), pass --api-key, or configure via `/login`.\n",
                .{ preset.asString(), preset.defaultEnvKey() },
            );
        }
        std.process.exit(1);
    }

    var provider_cfg: badger.types.ProviderConfig = .{
        .preset = preset,
        .api = user_cfg.deploymentApi(preset, model),
        .base_url = base_url,
        .api_key = api_key,
        .model = model,
        .api_version = api_version,
    };

    const is_tty_init = (Io.File.stdin().isTty(io) catch false) and (Io.File.stdout().isTty(io) catch false);
    plugin_mgr.ui_host.backend.has_ui = is_tty_init and parsed.mode == .interactive and !parsed.json_output;
    try plugin_mgr.loadAll(&hook_reg, &mcp_mgr, &user_cfg, env.get("HOME"));

    const raw_exe = if (args.len > 0) args[0] else "badger";
    const abs_exe_owned: ?[:0]u8 = Io.Dir.cwd().realPathFileAlloc(io, raw_exe, gpa) catch null;
    defer if (abs_exe_owned) |p| gpa.free(p);
    const self_exe = abs_exe_owned orelse raw_exe;

    const cwd_owned: ?[:0]u8 = Io.Dir.cwd().realPathFileAlloc(io, ".", gpa) catch null;
    defer if (cwd_owned) |p| gpa.free(p);

    // Build combined system prompt: base + AGENTS.md/BADGER.md + Agent Skills index & --skill bodies
    const workspace_instructions = badger.config.loadWorkspaceInstructions(gpa, io, home_dir) catch null;
    defer if (workspace_instructions) |wi| gpa.free(wi);

    var discovered_skills = badger.config.discoverSkills(gpa, io, home_dir) catch std.ArrayList(badger.config.SkillEntry).empty;
    defer {
        for (discovered_skills.items) |*s| s.deinit(gpa);
        discovered_skills.deinit(gpa);
    }
    plugin_mgr.appendEnabledSkills(&discovered_skills) catch {};
    const skills_prompt = badger.config.buildSkillsSystemPrompt(gpa, discovered_skills.items, parsed.skillsSlice()) catch null;
    defer if (skills_prompt) |sp| gpa.free(sp);

    var base_system_prompt: ?[]u8 = null;
    defer if (base_system_prompt) |bsp| gpa.free(bsp);
    var combined_system_prompt: ?[]u8 = null;
    defer if (combined_system_prompt) |csp| gpa.free(csp);
    if (workspace_instructions != null or skills_prompt != null) {
        var sp_aw: Io.Writer.Allocating = .init(gpa);
        defer sp_aw.deinit();
        if (parsed.system_prompt) |sp| {
            try sp_aw.writer.writeAll(sp);
        } else {
            try sp_aw.writer.writeAll(
                \\You are badger, a concise, capable coding agent running in a terminal.
                \\Use the provided tools to inspect files, make targeted edits, and verify changes with commands.
                \\You can collaborate with siblings using `spawn_agent`, `send_message`, `read_messages`, and `list_agents`. Use `restart_agent` to give a completed peer a new task in the same process.
                \\Be direct and accurate. Prefer minimal edits and verify your work.
            );
        }
        if (workspace_instructions) |wi| try sp_aw.writer.writeAll(wi);
        base_system_prompt = try gpa.dupe(u8, sp_aw.written());
        if (skills_prompt) |skp| {
            try sp_aw.writer.writeAll("\n\n");
            try sp_aw.writer.writeAll(skp);
        }
        combined_system_prompt = try sp_aw.toOwnedSlice();
    }

    // Scriptable swarm spawn (`badger spawn <name> ...`)
    if (parsed.mode == .spawn) {
        const peer_name = parsed.prompt orelse parsed.peer_name orelse {
            std.debug.print("Usage: badger spawn <name> [--task \"...\"] [--session <id>] [--model <m>] [--skill <s>] [--pane] [--json]\n", .{});
            std.process.exit(2);
        };
        var target = try badger.swarm.resolveTarget(gpa, io, env, parsed.bus_dir, parsed.session_id, true);
        defer target.deinit(gpa);

        var hub = try badger.hub.AgentHub.init(gpa, io, target.bus_dir, self_exe, provider_cfg, &hook_reg, &mcp_mgr, &plugin_mgr);
        defer hub.deinit();
        hub.owns_bus = false;
        hub.environ = env;
        hub.cli_key = explicit_key;
        try hub.setSession(target.session_id, parsed.session_root);
        if (cwd_owned) |c| try hub.setCwd(c);
        if (parsed.pane_mode) {
            hub.spawn_mode = detectSpawnMode(gpa, io, env);
        }

        try badger.swarm.cmdSpawn(gpa, io, &hub, .{
            .name = peer_name,
            .task = parsed.task,
            .spawner = parsed.from_name orelse parsed.spawner_name orelse "cli",
            .pane_mode = parsed.pane_mode,
            .use_worktree = !parsed.shared_workspace,
            .skills = parsed.skillsSlice(),
            .system_prompt = parsed.system_prompt,
            .json_output = parsed.json_output,
        });
        return;
    }

    // Standalone headless peer process mode (`badger peer ...`)
    if (parsed.mode == .peer) {
        const bus_dir = parsed.bus_dir orelse {
            std.debug.print("Error: `badger peer` requires --bus <dir>.\n", .{});
            std.process.exit(2);
        };
        const peer_name = parsed.peer_name orelse "peer";
        const spawner_name = parsed.spawner_name orelse "main";
        const task = parsed.task orelse "";

        var hub = try badger.hub.AgentHub.init(gpa, io, bus_dir, self_exe, provider_cfg, &hook_reg, &mcp_mgr, &plugin_mgr);
        defer hub.deinit();
        hub.owns_bus = false;
        hub.environ = env;
        hub.cli_key = explicit_key;
        if (parsed.session_id) |sid| try hub.setSession(sid, parsed.session_root);
        if (cwd_owned) |c| try hub.setCwd(c);

        try registerWorker(&hub, peer_name, model, parsed.peer_reservation, &startup_lock);
        try badger.agent.runPeerProcess(gpa, io, &hub, peer_name, spawner_name, task, combined_system_prompt orelse parsed.system_prompt);
        return;
    }

    const session_id: []u8 = blk: {
        if (parsed.session_id) |sid| break :blk try gpa.dupe(u8, sid);
        if (parsed.resume_id) |rid| break :blk try gpa.dupe(u8, rid);
        if (parsed.continue_latest) {
            if (try badger.session.findLatestSessionId(gpa, io)) |latest| break :blk latest;
        }
        break :blk try badger.session.generateSessionId(gpa, io);
    };
    defer gpa.free(session_id);
    provider_cfg.session_id = session_id;

    const own_bus_dir: ?[]u8 = if (parsed.bus_dir == null)
        try badger.session.sessionBusDirPath(gpa, session_id)
    else
        null;
    defer if (own_bus_dir) |d| gpa.free(d);
    const bus_dir = parsed.bus_dir orelse own_bus_dir.?;
    const my_name = parsed.peer_name orelse "main";
    const is_tty = (Io.File.stdin().isTty(io) catch false) and (Io.File.stdout().isTty(io) catch false);

    var hub = try badger.hub.AgentHub.init(gpa, io, bus_dir, self_exe, provider_cfg, &hook_reg, &mcp_mgr, &plugin_mgr);
    defer hub.deinit();
    hub.owns_bus = (parsed.bus_dir == null);
    hub.environ = env;
    hub.cli_key = explicit_key;
    try hub.setSession(session_id, parsed.session_root);
    if (cwd_owned) |c| try hub.setCwd(c);
    if (hub.owns_bus) {
        // Both interactive and ask owners can reopen a stopped session.
        try hub.clearShutdown();
    }
    if (parsed.mode == .interactive and is_tty) {
        hub.spawn_mode = detectSpawnMode(gpa, io, env);
    }

    try registerWorker(&hub, my_name, model, parsed.peer_reservation, &startup_lock);
    defer hub.setPeerStatus(my_name, model, .done);

    if (parsed.bus_dir != null) {
        const join_note = try std.fmt.allocPrint(gpa, "pid {d} joined bus", .{badger.hub.currentPid()});
        defer gpa.free(join_note);
        hub.publishEvent("spawn", my_name, parsed.spawner_name orelse "main", join_note, null, false);
    }

    var main_agent = try badger.agent.Agent.init(gpa, io, my_name, &hub, provider_cfg, combined_system_prompt orelse parsed.system_prompt, session_id);
    defer main_agent.deinit();
    main_agent.publish_tool_events = true;

    if (parsed.continue_latest or parsed.resume_id != null) {
        // Replay historical tool traces before the live watcher starts. The
        // restore cursor prevents those same records from being delivered
        // again, while restoreEvents retains the local agent's traces too.
        hub.restoreEvents(my_name);

        var saved = try badger.session.loadSession(gpa, io, session_id, my_name);
        defer {
            for (saved.items) |*message| message.deinit(gpa);
            saved.deinit(gpa);
        }
        try main_agent.loadSavedMessages(&saved);
    }

    var start_dec: badger.hooks.Decision = hook_reg.dispatch(.{ .event = .session_start, .agent_name = my_name }) catch .{ .allow = true };
    start_dec.deinit(gpa);

    defer {
        var end_dec: badger.hooks.Decision = hook_reg.dispatch(.{ .event = .session_end, .agent_name = my_name }) catch .{ .allow = true };
        end_dec.deinit(gpa);
    }

    var cli_ctx = badger.cli.CliContext.init(gpa, io, &main_agent, &hub, is_tty, parsed.json_output);
    cli_ctx.stream_json = parsed.stream_json;
    cli_ctx.is_sibling_pane = parsed.bus_dir != null and parsed.spawner_name != null and is_tty;
    cli_ctx.env = env;
    cli_ctx.requested_skills = parsed.skillsSlice();
    cli_ctx.base_system_prompt = base_system_prompt orelse parsed.system_prompt;
    if (user_cfg.approval_mode) |am| {
        if (badger.approvals.ApprovalMode.fromString(am)) |m| {
            cli_ctx.approval_policy.mode = m;
            cli_ctx.approvals_enabled = (m != .off);
        }
    } else if (user_cfg.approvals) |ap| {
        cli_ctx.approvals_enabled = ap;
        cli_ctx.approval_policy.mode = if (ap) .smart else .off;
    }
    for (user_cfg.allowed_commands.items) |cmd_prefix| {
        cli_ctx.approval_policy.addAllowedPrefix(cmd_prefix) catch {};
    }
    var pwd_approvals = badger.config.loadPwdApprovals(gpa, io, home_dir, hub.cwd) catch badger.config.PwdApprovals{};
    defer pwd_approvals.deinit(gpa);
    if (pwd_approvals.approval_mode) |am| {
        if (badger.approvals.ApprovalMode.fromString(am)) |m| {
            cli_ctx.approval_policy.mode = m;
            cli_ctx.approvals_enabled = (m != .off);
        }
    }
    if (pwd_approvals.allow_workspace_edits) {
        cli_ctx.approval_policy.allow_workspace_edits = true;
    }
    for (pwd_approvals.allowed_commands.items) |cmd_prefix| {
        cli_ctx.approval_policy.addAllowedPrefix(cmd_prefix) catch {};
    }
    defer cli_ctx.deinit();

    switch (parsed.mode) {
        .ask => {
            var stdin_prompt: ?[]u8 = null;
            defer if (stdin_prompt) |s| gpa.free(s);
            const prompt: []const u8 = if (parsed.prompt) |p| blk: {
                if (std.mem.eql(u8, p, "-")) {
                    stdin_prompt = try badger.swarm.readAllStdin(gpa, io);
                    break :blk std.mem.trim(u8, stdin_prompt.?, " \t\r\n");
                }
                break :blk p;
            } else blk: {
                if (!is_tty) {
                    stdin_prompt = try badger.swarm.readAllStdin(gpa, io);
                    break :blk std.mem.trim(u8, stdin_prompt.?, " \t\r\n");
                }
                std.debug.print("Error: `badger ask` requires a prompt or piped stdin.\n", .{});
                std.process.exit(2);
            };
            if (prompt.len == 0) {
                std.debug.print("Error: empty prompt.\n", .{});
                std.process.exit(2);
            }
            try badger.cli.runAsk(&cli_ctx, prompt);
        },
        .interactive => {
            try badger.cli.runInteractive(&cli_ctx, parsed.prompt);
        },
        else => unreachable,
    }
}

fn registerWorker(hub: *badger.hub.AgentHub, name: []const u8, model: []const u8, reservation: ?[]const u8, startup_lock: *?Io.File) !void {
    if (reservation) |id| {
        try hub.registerClaimedPeer(name, model, id);
        startup_lock.*.?.close(hub.io);
        startup_lock.* = null;
    } else {
        try hub.registerPeer(name, model, .running);
    }
}

fn detectSpawnMode(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) badger.hub.SpawnMode {
    if (env.get("REX_BLOCK") != null or env.get("REX_SERVER") != null) return .rex;
    if (env.get("TMUX") != null) return .tmux;

    const path_env = env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin";

    if (builtin.os.tag == .macos) {
        if (env.get("TERM_PROGRAM")) |tp| {
            if (std.mem.eql(u8, tp, "iTerm.app")) return .macos_iterm;
            if (std.mem.eql(u8, tp, "ghostty") and existsInPath(gpa, io, path_env, "ghostty")) return .ghostty;
            if (std.mem.eql(u8, tp, "WezTerm") and existsInPath(gpa, io, path_env, "wezterm")) return .wezterm;
        }
        if (env.get("KITTY_WINDOW_ID") != null and existsInPath(gpa, io, path_env, "kitty")) return .kitty;
        return .macos_terminal;
    }

    if (env.get("DISPLAY") != null or env.get("WAYLAND_DISPLAY") != null) {
        const candidates = [_]struct { bin: []const u8, mode: badger.hub.SpawnMode }{
            .{ .bin = "konsole", .mode = .konsole },
            .{ .bin = "kitty", .mode = .kitty },
            .{ .bin = "ghostty", .mode = .ghostty },
            .{ .bin = "wezterm", .mode = .wezterm },
            .{ .bin = "alacritty", .mode = .alacritty },
            .{ .bin = "gnome-terminal", .mode = .gnome_terminal },
            .{ .bin = "xterm", .mode = .xterm },
        };
        for (candidates) |c| {
            if (existsInPath(gpa, io, path_env, c.bin)) return c.mode;
        }
    }
    return .headless;
}

fn existsInPath(gpa: std.mem.Allocator, io: Io, path_env: []const u8, bin: []const u8) bool {
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, bin }) catch continue;
        defer gpa.free(full);
        const f = Io.Dir.cwd().openFile(io, full, .{}) catch continue;
        f.close(io);
        return true;
    }
    return false;
}

test "parseArgs handles ask, peer, provider, model, and json flags" {
    const argv: []const []const u8 = &.{ "badger", "ask", "--provider", "ollama", "--model", "qwen2.5", "--json", "hello" };
    const p = try parseArgs(argv);
    try std.testing.expectEqual(Mode.ask, p.mode);
    try std.testing.expectEqual(badger.types.ProviderPreset.ollama, p.provider_preset.?);
    try std.testing.expectEqualStrings("qwen2.5", p.model.?);
    try std.testing.expect(p.json_output);
    try std.testing.expectEqualStrings("hello", p.prompt.?);

    const peer_argv: []const []const u8 = &.{ "badger", "peer", "--bus", "/tmp/b", "--name", "reviewer", "--task", "check" };
    const p2 = try parseArgs(peer_argv);
    try std.testing.expectEqual(Mode.peer, p2.mode);
    try std.testing.expectEqualStrings("/tmp/b", p2.bus_dir.?);
    try std.testing.expectEqualStrings("reviewer", p2.peer_name.?);
    try std.testing.expectEqualStrings("check", p2.task.?);

    const p3 = try parseArgs(&.{ "badger", "--json", "plugin", "add", "o/r", "--project" });
    try std.testing.expectEqual(Mode.plugin, p3.mode);
    try std.testing.expect(p3.json_output);
    try std.testing.expectEqual(@as(usize, 3), p3.plugin_args.len);
}
