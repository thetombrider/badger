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
    login,
    logout,
    help,
    version,
};

const ParsedArgs = struct {
    mode: Mode = .interactive,
    prompt: ?[]const u8 = null,
    provider_preset: ?badger.types.ProviderPreset = null,
    base_url: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    model: ?[]const u8 = null,
    api_version: ?[]const u8 = null,
    continue_latest: bool = false,
    resume_id: ?[]const u8 = null,
    json_output: bool = false,
    headless: bool = false,
    // Multi-process peer flags
    bus_dir: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    peer_name: ?[]const u8 = null,
    spawner_name: ?[]const u8 = null,
    task: ?[]const u8 = null,
    system_prompt: ?[]const u8 = null,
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
        \\  badger ask [options] "<prompt>"        Run one non-interactive request
        \\  badger peer --bus <dir> --name <n> --task <t>
        \\                                         Join an IPC bus as a separate sibling peer process
        \\  badger sessions [--json]               List saved sessions in this workspace
        \\  badger login [provider] [--headless]   Authenticate via OAuth PKCE (OpenRouter) & save to keychain
        \\  badger logout [provider]               Remove saved credential from keychain / ~/.badger/auth.json
        \\
        \\Options:
        \\  --provider <preset>   openrouter (default) | opencode-go | azure-foundry | openai | ollama | custom
        \\  --base-url <url>      Any OpenAI-compatible API or Azure AI Foundry deployment URL
        \\  --model, -m <id>      Model ID or Azure deployment name
        \\  --api-key <key>       API key (or provider env var / BADGER_API_KEY)
        \\  --api-version <ver>   Optional Azure OpenAI api-version (e.g. 2024-10-21)
        \\  --bus <dir>           Join or share an IPC peer bus directory
        \\  --name <name>         Peer name on the bus (default: main)
        \\  -c, --continue        Continue the latest saved session in this workspace
        \\  -r, --resume <id>     Resume a specific session by ID
        \\  --json                Structured JSON output (for `ask` and `sessions`)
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
                    "Provider '{s}' does not currently expose a public OAuth PKCE flow.\nRun badger and use `/apikey <key>` (persists to OS keychain / ~/.badger/auth.json) or set {s}.\n",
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
        .interactive, .ask, .peer => {},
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

    const base_url = parsed.base_url orelse
        (if (env.get("BADGER_BASE_URL")) |u| u else null) orelse
        (if (user_cfg.provider != null and std.ascii.eqlIgnoreCase(user_cfg.provider.?, preset.asString())) user_cfg.base_url else null) orelse
        preset.resolveBaseUrlFromEnv(env);
    const model = parsed.model orelse
        env.get("BADGER_MODEL") orelse
        (if (user_cfg.provider != null and std.ascii.eqlIgnoreCase(user_cfg.provider.?, preset.asString())) user_cfg.model else null) orelse
        preset.resolveModelFromEnv(env);
    const env_key = preset.resolveApiKeyFromEnv(env);
    var saved_cred: ?badger.auth.LoadedCredential = null;
    defer if (saved_cred) |*sc| sc.deinit(gpa);
    const api_key: []const u8 = parsed.api_key orelse blk: {
        if (env_key.len > 0) break :blk env_key;
        if (badger.auth.loadApiKey(gpa, io, home_dir, preset.asString())) |sc| {
            saved_cred = sc;
            break :blk saved_cred.?.key;
        }
        break :blk "";
    };
    const api_version = parsed.api_version orelse env.get("AZURE_OPENAI_API_VERSION") orelse user_cfg.api_version;

    if (base_url.len == 0) {
        std.debug.print(
            "Missing endpoint URL for provider '{s}'. Set AZURE_AI_FOUNDRY_ENDPOINT (or pass --base-url <url>).\n",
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
                "Missing API key for provider '{s}'. Set {s} (or BADGER_API_KEY), pass --api-key, or save via `/apikey <key>`.\n",
                .{ preset.asString(), preset.defaultEnvKey() },
            );
        }
        std.process.exit(1);
    }

    var provider_cfg: badger.types.ProviderConfig = .{
        .preset = preset,
        .base_url = base_url,
        .api_key = api_key,
        .model = model,
        .api_version = api_version,
    };

    var hook_reg = badger.hooks.HookRegistry.init(gpa, io);
    defer hook_reg.deinit();

    var mcp_mgr = badger.mcp.McpManager.init(gpa, io);
    defer mcp_mgr.deinit();

    var plugin_mgr = badger.plugins.PluginManager.init(gpa, io);
    defer plugin_mgr.deinit();

    try plugin_mgr.loadAll(&hook_reg, &mcp_mgr, env.get("HOME"));

    const raw_exe = if (args.len > 0) args[0] else "badger";
    const abs_exe_owned: ?[]u8 = Io.Dir.cwd().realPathFileAlloc(io, raw_exe, gpa) catch null;
    defer if (abs_exe_owned) |p| gpa.free(p);
    const self_exe = abs_exe_owned orelse raw_exe;

    const cwd_owned: ?[]u8 = Io.Dir.cwd().realPathFileAlloc(io, ".", gpa) catch null;
    defer if (cwd_owned) |p| gpa.free(p);

    // Standalone headless peer process mode (`badger peer ...`)
    if (parsed.mode == .peer) {
        const bus_dir = parsed.bus_dir orelse {
            std.debug.print("Error: `badger peer` requires --bus <dir>.\n", .{});
            std.process.exit(2);
        };
        const peer_name = parsed.peer_name orelse "peer";
        const spawner_name = parsed.spawner_name orelse "main";
        const task = parsed.task orelse "Check unread messages and collaborate with your peers.";

        var hub = try badger.hub.AgentHub.init(gpa, io, bus_dir, self_exe, provider_cfg, &hook_reg, &mcp_mgr, &plugin_mgr);
        defer hub.deinit();
        hub.owns_bus = false;
        if (cwd_owned) |c| try hub.setCwd(c);

        try badger.agent.runPeerProcess(gpa, io, &hub, peer_name, spawner_name, task, parsed.system_prompt, 25_000);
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
    try hub.setSessionId(session_id);
    if (cwd_owned) |c| try hub.setCwd(c);
    if (parsed.mode == .interactive and is_tty) {
        hub.spawn_mode = detectSpawnMode(gpa, io, env);
    }

    try hub.registerPeer(my_name, model, .running);
    defer hub.setPeerStatus(my_name, model, .done);

    if (parsed.bus_dir != null) {
        const join_note = try std.fmt.allocPrint(gpa, "pid {d} joined bus", .{badger.hub.currentPid()});
        defer gpa.free(join_note);
        hub.publishEvent("spawn", my_name, parsed.spawner_name orelse "main", join_note, null, false);
    }

    const workspace_instructions = badger.config.loadWorkspaceInstructions(gpa, io, home_dir) catch null;
    defer if (workspace_instructions) |wi| gpa.free(wi);

    var combined_system_prompt: ?[]u8 = null;
    defer if (combined_system_prompt) |csp| gpa.free(csp);
    if (workspace_instructions) |wi| {
        if (parsed.system_prompt) |sp| {
            combined_system_prompt = try std.fmt.allocPrint(gpa, "{s}{s}", .{ sp, wi });
        } else {
            combined_system_prompt = try std.fmt.allocPrint(gpa,
                \\You are badger, a concise, capable coding agent running in a terminal.
                \\Use the provided tools to inspect files, make targeted edits, and verify changes with commands.
                \\You can collaborate with sibling peer agents (separate OS processes) using `spawn_agent`, `send_message`, `read_messages`, and `list_agents`. Peers stay alive to exchange multiple rounds of messages.
                \\Be direct and accurate. Prefer minimal edits and verify your work.{s}
            , .{wi});
        }
    }

    var main_agent = try badger.agent.Agent.init(gpa, io, my_name, &hub, provider_cfg, combined_system_prompt orelse parsed.system_prompt, session_id);
    defer main_agent.deinit();
    main_agent.publish_tool_events = true;

    if (parsed.continue_latest or parsed.resume_id != null) {
        var saved = try badger.session.loadSession(gpa, io, session_id, my_name);
        defer saved.deinit(gpa);
        try main_agent.loadSavedMessages(&saved);
    }

    var start_dec: badger.hooks.Decision = hook_reg.dispatch(.{ .event = .session_start, .agent_name = my_name }) catch .{ .allow = true };
    start_dec.deinit(gpa);

    defer {
        var end_dec: badger.hooks.Decision = hook_reg.dispatch(.{ .event = .session_end, .agent_name = my_name }) catch .{ .allow = true };
        end_dec.deinit(gpa);
    }

    var cli_ctx = badger.cli.CliContext.init(gpa, io, &main_agent, &hub, is_tty, parsed.json_output);
    cli_ctx.env = env;
    if (user_cfg.approvals) |ap| cli_ctx.approvals_enabled = ap;
    defer cli_ctx.deinit();

    switch (parsed.mode) {
        .ask => {
            const prompt = parsed.prompt orelse {
                std.debug.print("Error: `badger ask` requires a prompt.\n", .{});
                std.process.exit(2);
            };
            try badger.cli.runAsk(&cli_ctx, prompt);
        },
        .interactive => {
            try badger.cli.runInteractive(&cli_ctx, parsed.prompt);
        },
        else => unreachable,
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
}
