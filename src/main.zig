const std = @import("std");
const Io = std.Io;
const badger = @import("badger");
const update = @import("update.zig");

const ProviderPreset = badger.types.ProviderPreset;

const ProviderOptions = struct {
    provider_preset: ?ProviderPreset = null,
    base_url: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    model: ?[]const u8 = null,
    api_version: ?[]const u8 = null,
};

const BusOptions = struct {
    bus_dir: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    session_root: ?[]const u8 = null,
};

const Skills = struct {
    buf: [16][]const u8 = undefined,
    len: usize = 0,

    fn slice(self: *const Skills) []const []const u8 {
        return self.buf[0..self.len];
    }
};

const RuntimeOptions = struct {
    provider: ProviderOptions = .{},
    bus: BusOptions = .{},
    skill: Skills = .{},
    system_prompt: ?[]const u8 = null,
    peer_name: ?[]const u8 = null,
    spawner_name: ?[]const u8 = null,
};

const ConversationOptions = struct {
    runtime: RuntimeOptions = .{},
    prompt: ?[]const u8 = null,
    continue_latest: bool = false,
    resume_id: ?[]const u8 = null,
    json_output: bool = false,
    stream_json: bool = false,
};

const TargetOptions = struct {
    bus: BusOptions = .{},
    json_output: bool = false,
};

const ParsedArgs = union(enum) {
    interactive: struct {
        conversation: ConversationOptions = .{},
        peer_key_socket: ?[]const u8 = null,
        peer_reservation: ?[]const u8 = null,
    },
    ask: struct {
        conversation: ConversationOptions = .{},
    },
    peer: struct {
        runtime: RuntimeOptions = .{},
        peer_reservation: ?[]const u8 = null,
        task: ?[]const u8 = null,
    },
    spawn: struct {
        runtime: RuntimeOptions = .{},
        name: ?[]const u8 = null,
        task: ?[]const u8 = null,
        from_name: ?[]const u8 = null,
        shared_workspace: bool = false,
        pane_mode: bool = false,
        json_output: bool = false,
    },
    send: struct {
        target: TargetOptions = .{},
        to: ?[]const u8 = null,
        body: ?[]const u8 = null,
        from_name: ?[]const u8 = null,
    },
    ls: TargetOptions,
    read: struct {
        target: TargetOptions = .{},
        as_name: ?[]const u8 = null,
        wait_ms: u32 = 0,
        follow: bool = false,
    },
    wait: struct {
        target: TargetOptions = .{},
        peer: ?[]const u8 = null,
        timeout_ms: u32 = 30_000,
        until: badger.swarm.WaitUntil = .idle,
    },
    stop: struct {
        target: TargetOptions = .{},
        peer: ?[]const u8 = null,
        clean_worktrees: bool = false,
    },
    sessions: struct { json_output: bool = false },
    skills: struct { json_output: bool = false },
    plugin: struct {
        json_output: bool = false,
        args: []const []const u8 = &.{},
    },
    login: struct {
        provider_preset: ?ProviderPreset = null,
        positional_provider: ?[]const u8 = null,
        headless: bool = false,
    },
    logout: struct {
        provider_preset: ?ProviderPreset = null,
        positional_provider: ?[]const u8 = null,
    },
    update: struct { install: bool = false },
    help,
    version,
};

const Command = std.meta.Tag(ParsedArgs);
const Flag = enum {
    provider_preset,
    base_url,
    api_key,
    peer_key_socket,
    peer_reservation,
    model,
    api_version,
    continue_latest,
    resume_id,
    json_output,
    stream_json,
    headless,
    pane_mode,
    shared_workspace,
    clean_worktrees,
    follow,
    wait_ms,
    timeout_ms,
    until,
    from_name,
    as_name,
    skill,
    bus_dir,
    session_id,
    session_root,
    peer_name,
    spawner_name,
    task,
    system_prompt,
    install,

    const names = std.StaticStringMap(Flag).initComptime(.{
        .{ "--provider", .provider_preset },
        .{ "--base-url", .base_url },
        .{ "--api-key", .api_key },
        .{ "--peer-key-socket", .peer_key_socket },
        .{ "--peer-reservation", .peer_reservation },
        .{ "--model", .model },
        .{ "-m", .model },
        .{ "--api-version", .api_version },
        .{ "--continue", .continue_latest },
        .{ "-c", .continue_latest },
        .{ "--resume", .resume_id },
        .{ "-r", .resume_id },
        .{ "--json", .json_output },
        .{ "--stream-json", .stream_json },
        .{ "--headless", .headless },
        .{ "--pane", .pane_mode },
        .{ "--shared", .shared_workspace },
        .{ "--no-worktree", .shared_workspace },
        .{ "--worktree", .shared_workspace },
        .{ "--clean", .clean_worktrees },
        .{ "--follow", .follow },
        .{ "-f", .follow },
        .{ "--wait-ms", .wait_ms },
        .{ "--timeout-ms", .timeout_ms },
        .{ "--until", .until },
        .{ "--from", .from_name },
        .{ "--as", .as_name },
        .{ "--skill", .skill },
        .{ "--bus", .bus_dir },
        .{ "--session", .session_id },
        .{ "--session-root", .session_root },
        .{ "--name", .peer_name },
        .{ "--spawner", .spawner_name },
        .{ "--task", .task },
        .{ "--system-prompt", .system_prompt },
        .{ "--install", .install },
    });

    fn takesValue(self: Flag) bool {
        return switch (self) {
            .continue_latest, .json_output, .stream_json, .headless, .pane_mode, .shared_workspace, .clean_worktrees, .follow, .install => false,
            else => true,
        };
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn globalFlag(arg: []const u8) ?ParsedArgs {
    if (eql(arg, "-h") or eql(arg, "--help")) return .help;
    if (eql(arg, "-v") or eql(arg, "--version")) return .version;
    return null;
}

fn parseArgs(args: []const []const u8) !ParsedArgs {
    // The first positional can name a command even after options. Skip option
    // values here; only the selected command decides which flags are legal.
    var cmd: Command = .interactive;
    var command_index: usize = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(arg, "--") or globalFlag(arg) != null) break;
        if (Flag.names.get(arg)) |flag| {
            if (flag.takesValue()) i += 1;
            continue;
        }
        if (std.meta.stringToEnum(Command, arg)) |tag| switch (tag) {
            .interactive, .help, .version => {}, // Not positional commands.
            else => {
                cmd = tag;
                command_index = i;
            },
        };
        break;
    }
    return switch (cmd) {
        .help, .version => unreachable,
        inline else => |tag| parseCommand(tag, args, command_index),
    };
}

fn isDashLeadingText(arg: []const u8) bool {
    // A Markdown bullet or rule is not an option name. Leave ambiguous text
    // such as `--example` to the explicit `--` separator.
    const rest = std.mem.trimStart(u8, arg, "-");
    return if (rest.len == 0) arg.len >= 3 else std.ascii.isWhitespace(rest[0]);
}

fn parseCommand(comptime cmd: Command, args: []const []const u8, command_index: usize) !ParsedArgs {
    var out: @FieldType(ParsedArgs, @tagName(cmd)) = .{};
    var positional: usize = 0;
    var options = true;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (i == command_index) {
            if (cmd == .plugin) {
                // Keep the plugin grammar (including its help) in plugin_install.
                out.args = args[i + 1 ..];
                break;
            }
            continue;
        }
        const arg = args[i];
        if (options) {
            if (globalFlag(arg)) |result| return result;
            if (eql(arg, "--")) {
                options = false;
                continue;
            }
            if (Flag.names.get(arg)) |flag| {
                const value = if (flag.takesValue()) blk: {
                    i += 1;
                    if (i >= args.len) return error.MissingFlagValue;
                    break :blk args[i];
                } else arg;
                switch (flag) {
                    inline else => |f| if (!try setFlag(&out, f, value)) return error.UnsupportedFlag,
                }
                continue;
            }
            if (arg.len > 1 and arg[0] == '-') {
                const free_text_slot = switch (cmd) {
                    .interactive, .ask => positional == 0,
                    .send => positional == 1,
                    else => false,
                };
                if (!free_text_slot or !isDashLeadingText(arg)) return error.UnknownFlag;
            }
        }
        const slot: *?[]const u8 = switch (cmd) {
            .interactive, .ask => if (positional == 0) &out.conversation.prompt else return error.UnexpectedArgument,
            .spawn => if (positional == 0) &out.name else return error.UnexpectedArgument,
            .send => switch (positional) {
                0 => &out.to,
                1 => &out.body,
                else => return error.UnexpectedArgument,
            },
            .wait, .stop => if (positional == 0) &out.peer else return error.UnexpectedArgument,
            .login, .logout => if (positional == 0) &out.positional_provider else return error.UnexpectedArgument,
            else => return error.UnexpectedArgument,
        };
        slot.* = arg;
        positional += 1;
    }
    return @unionInit(ParsedArgs, @tagName(cmd), out);
}

// A flag is supported only if the command payload contains its named field,
// directly or in a shared options group. The payload is the flag allowlist.
fn setFlag(out: anytype, comptime flag: Flag, value: []const u8) !bool {
    const name = @tagName(flag);
    const T = @TypeOf(out.*);
    if (@hasField(T, name)) {
        const field = &@field(out, name);
        switch (@TypeOf(field.*)) {
            bool => field.* = flag != .shared_workspace or !eql(value, "--worktree"),
            ?[]const u8 => field.* = value,
            ?ProviderPreset => field.* = ProviderPreset.fromString(value) orelse return error.InvalidProvider,
            u32 => field.* = std.fmt.parseInt(u32, value, 10) catch return error.InvalidNumber,
            Skills => if (field.len < field.buf.len) {
                field.buf[field.len] = value;
                field.len += 1;
            },
            badger.swarm.WaitUntil => {
                field.* = if (std.ascii.eqlIgnoreCase(value, "done")) .done else if (std.ascii.eqlIgnoreCase(value, "idle")) .idle else return error.InvalidWaitState;
            },
            else => @compileError("unsupported flag field type for " ++ name),
        }
        return true;
    }
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (comptime switch (field_type) {
            ProviderOptions, BusOptions, RuntimeOptions, ConversationOptions, TargetOptions => true,
            else => false,
        }) {
            if (try setFlag(&@field(out, field_name), flag, value)) return true;
        }
    }
    return false;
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
        \\  badger update [--install]              Update the managed install from main. Use --install for first setup.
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
        \\  --                   End options. Put it before a prompt or message that looks like a flag.
        \\                       Example: badger send reviewer -- "--literal message"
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

    switch (parsed) {
        .help => {
            printHelp(io);
            return;
        },
        .version => {
            const s = if (badger.update_revision) |revision|
                "badger " ++ badger.version ++ " (commit " ++ revision ++ ")\n"
            else
                "badger " ++ badger.version ++ "\n";
            Io.File.stdout().writeStreamingAll(io, s) catch {};
            return;
        },
        .update => |opts| {
            update.run(arena, io, env, opts.install, badger.update_revision) catch |err| {
                update.reportError(arena, io, err);
                std.process.exit(1);
            };
            return;
        },
        .sessions => |opts| {
            var list = try badger.session.listSessions(gpa, io);
            defer {
                for (list.items) |*s| s.deinit(gpa);
                list.deinit(gpa);
            }
            if (opts.json_output) {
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
        .login => |opts| {
            const home_dir = env.get("HOME");
            const target_preset: badger.types.ProviderPreset = opts.provider_preset orelse blk: {
                if (opts.positional_provider) |p| {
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
            const key = badger.auth.runOpenRouterPkceLogin(gpa, io, opts.headless) catch |err| {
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
        .logout => |opts| {
            const home_dir = env.get("HOME");
            const target_preset: badger.types.ProviderPreset = opts.provider_preset orelse blk: {
                if (opts.positional_provider) |p| {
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
        .skills => |opts| {
            var sk_list = try badger.config.discoverSkills(gpa, io, env.get("HOME"));
            defer {
                for (sk_list.items) |*s| s.deinit(gpa);
                sk_list.deinit(gpa);
            }
            if (opts.json_output) {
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
                Io.File.stdout().writeStreamingAll(io, "No Agent Skills found in .badger/skills/, .agents/skills/, ~/.badger/skills/, or ~/.agents/skills/.\n") catch {};
            } else {
                for (sk_list.items) |s| {
                    const line = try std.fmt.allocPrint(gpa, "${s}\t{s}\t({s})\n", .{ s.name, s.description, s.path });
                    defer gpa.free(line);
                    Io.File.stdout().writeStreamingAll(io, line) catch {};
                }
            }
            return;
        },
        .plugin => |opts| {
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
            }, opts.args, opts.json_output);
            try err.interface.flush();
            try out.interface.flush();
            if (code != 0) std.process.exit(code);
            return;
        },
        .send, .ls, .read, .wait, .stop => {
            const target_opts = switch (parsed) {
                .ls => |opts| opts,
                inline .send, .read, .wait, .stop => |opts| opts.target,
                else => unreachable,
            };
            var target = badger.swarm.resolveTarget(gpa, io, env, target_opts.bus.bus_dir, target_opts.bus.session_id, false) catch {
                std.debug.print("No active badger session found. Pass --session <id> / --bus <dir> or run `badger spawn <name>` first.\n", .{});
                std.process.exit(1);
            };
            defer target.deinit(gpa);

            var hub = try badger.ipc_bus.IpcBus.init(gpa, io, target.bus_dir);
            defer hub.deinit();
            hub.owns_bus = false;
            try hub.setSession(target.session_id, target_opts.bus.session_root);

            switch (parsed) {
                .ls => |opts| try badger.swarm.cmdLs(gpa, io, &hub, opts.json_output),
                .send => |opts| {
                    const to = opts.to orelse {
                        std.debug.print("Usage: badger send <peer|all> \"<message>\"\n", .{});
                        std.process.exit(2);
                    };
                    var stdin_owned: ?[]u8 = null;
                    defer if (stdin_owned) |s| gpa.free(s);
                    const body: []const u8 = if (opts.body) |msg| blk: {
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
                    try badger.swarm.cmdSend(gpa, io, &hub, opts.from_name orelse "cli", to, body, target_opts.json_output);
                },
                .read => |opts| {
                    try badger.swarm.cmdRead(gpa, io, &hub, .{
                        .as_peer = opts.as_name,
                        .wait_ms = opts.wait_ms,
                        .follow = opts.follow,
                        .json_output = target_opts.json_output,
                    });
                },
                .wait => |opts| {
                    const ok = try badger.swarm.cmdWait(
                        gpa,
                        io,
                        &hub,
                        opts.peer orelse "all",
                        opts.until,
                        opts.timeout_ms,
                        target_opts.json_output,
                    );
                    if (!ok) std.process.exit(124);
                },
                .stop => |opts| {
                    try badger.swarm.cmdStop(gpa, io, &hub, opts.peer, opts.clean_worktrees, target_opts.json_output);
                },
                else => unreachable,
            }
            return;
        },
        .interactive, .ask, .peer, .spawn => {},
    }

    const runtime = switch (parsed) {
        .interactive => |opts| opts.conversation.runtime,
        .ask => |opts| opts.conversation.runtime,
        .peer => |opts| opts.runtime,
        .spawn => |opts| opts.runtime,
        else => unreachable,
    };
    const reservation = switch (parsed) {
        .interactive => |opts| opts.peer_reservation,
        .peer => |opts| opts.peer_reservation,
        else => null,
    };
    const peer_key_socket = if (parsed == .interactive) parsed.interactive.peer_key_socket else null;
    const bus_opts = runtime.bus;
    const provider = runtime.provider;

    // Claim the launch before credential lookup or RPC plugin initialization.
    var startup_lock: ?Io.File = null;
    defer if (startup_lock) |lock| lock.close(io);
    if (reservation) |id| {
        if (runtime.spawner_name == null) {
            return error.InvalidPeerReservation;
        }
        const bus = bus_opts.bus_dir orelse return error.InvalidPeerReservation;
        const name = runtime.peer_name orelse return error.InvalidPeerReservation;
        var launch_hub = try badger.ipc_bus.IpcBus.init(gpa, io, bus);
        defer launch_hub.deinit();
        launch_hub.owns_bus = false;
        startup_lock = try launch_hub.claimPeerStartup(name, id);
    }

    const home_dir = env.get("HOME");
    var user_cfg = badger.config.loadUserConfig(gpa, io, home_dir);
    defer user_cfg.deinit(gpa);

    const preset: badger.types.ProviderPreset = provider.provider_preset orelse blk: {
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

    const base_url = provider.base_url orelse
        (if (env.get("BADGER_BASE_URL")) |u| u else null) orelse
        (if (saved_provider) |sp| sp.base_url else null) orelse
        (if (same_top_provider) user_cfg.base_url else null) orelse
        preset.resolveBaseUrlFromEnv(env);
    const model = provider.model orelse
        env.get("BADGER_MODEL") orelse
        (if (saved_provider) |sp| sp.model else null) orelse
        (if (same_top_provider) user_cfg.model else null) orelse
        preset.resolveModelFromEnv(env);
    const env_key = preset.resolveApiKeyFromEnv(env);
    var saved_cred: ?badger.auth.LoadedCredential = null;
    defer if (saved_cred) |*sc| sc.deinit(gpa);
    const relayed_key = if (peer_key_socket) |path| blk: {
        if (bus_opts.bus_dir == null or runtime.spawner_name == null or provider.api_key != null) {
            return error.InvalidPeerKeySocket;
        }
        break :blk try badger.peer_credential.receive(gpa, io, path);
    } else null;
    defer if (relayed_key) |key| gpa.free(key);
    const explicit_key = provider.api_key orelse relayed_key;
    const api_key: []const u8 = explicit_key orelse blk: {
        if (env_key.len > 0) break :blk env_key;
        if (badger.auth.loadApiKey(gpa, io, home_dir, preset.asString())) |sc| {
            saved_cred = sc;
            break :blk saved_cred.?.key;
        }
        break :blk "";
    };
    const api_version = provider.api_version orelse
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

    const raw_exe = if (args.len > 0) args[0] else "badger";
    const abs_exe_owned: ?[:0]u8 = Io.Dir.cwd().realPathFileAlloc(io, raw_exe, gpa) catch null;
    defer if (abs_exe_owned) |p| gpa.free(p);
    const self_exe = abs_exe_owned orelse raw_exe;

    const cwd_owned: ?[:0]u8 = Io.Dir.cwd().realPathFileAlloc(io, ".", gpa) catch null;
    defer if (cwd_owned) |p| gpa.free(p);

    var launcher: badger.peer_launcher.PeerLauncher = .{
        .gpa = gpa,
        .io = io,
        .self_exe = self_exe,
        .cwd = cwd_owned orelse "",
        .environ = env,
        .cli_key = explicit_key,
    };

    // Scriptable swarm spawn (`badger spawn <name> ...`)
    if (parsed == .spawn) {
        const opts = parsed.spawn;
        const peer_name = opts.name orelse runtime.peer_name orelse {
            std.debug.print("Usage: badger spawn <name> [--task \"...\"] [--session <id>] [--model <m>] [--skill <s>] [--pane] [--json]\n", .{});
            std.process.exit(2);
        };
        var target = try badger.swarm.resolveTarget(gpa, io, env, bus_opts.bus_dir, bus_opts.session_id, true);
        defer target.deinit(gpa);

        var hub = try badger.ipc_bus.IpcBus.init(gpa, io, target.bus_dir);
        defer hub.deinit();
        hub.owns_bus = false;
        defer launcher.shutdownChildren(&hub);
        try hub.setSession(target.session_id, bus_opts.session_root);
        if (opts.pane_mode) {
            launcher.spawn_mode = badger.peer_launcher.detectSpawnMode(gpa, io, env);
        }

        try badger.swarm.cmdSpawn(gpa, io, &hub, &launcher, provider_cfg, .{
            .name = peer_name,
            .task = opts.task,
            .spawner = opts.from_name orelse runtime.spawner_name orelse "cli",
            .pane_mode = opts.pane_mode,
            .use_worktree = !opts.shared_workspace,
            .skills = runtime.skill.slice(),
            .system_prompt = runtime.system_prompt,
            .json_output = opts.json_output,
        });
        return;
    }

    var hook_reg = badger.hooks.HookRegistry.init(gpa, io);
    defer hook_reg.deinit();
    var mcp_mgr = badger.mcp.McpManager.init(gpa, io);
    defer mcp_mgr.deinit();
    var plugin_mgr = badger.plugins.PluginManager.init(gpa, io);
    defer plugin_mgr.deinit();

    const is_tty_init = (Io.File.stdin().isTty(io) catch false) and (Io.File.stdout().isTty(io) catch false);
    plugin_mgr.ui_host.backend.has_ui = is_tty_init and parsed == .interactive and !parsed.interactive.conversation.json_output;
    try plugin_mgr.loadAll(&hook_reg, &mcp_mgr, &user_cfg, env.get("HOME"));

    // Build combined system prompt: base + AGENTS.md/BADGER.md + Agent Skills index & --skill bodies
    const workspace_instructions = badger.config.loadWorkspaceInstructions(gpa, io, home_dir) catch null;
    defer if (workspace_instructions) |wi| gpa.free(wi);

    var discovered_skills = badger.config.discoverSkills(gpa, io, home_dir) catch std.ArrayList(badger.config.SkillEntry).empty;
    defer {
        for (discovered_skills.items) |*s| s.deinit(gpa);
        discovered_skills.deinit(gpa);
    }
    plugin_mgr.appendEnabledSkills(&discovered_skills) catch {};
    const skills_prompt = badger.config.buildSkillsSystemPrompt(gpa, discovered_skills.items, runtime.skill.slice()) catch null;
    defer if (skills_prompt) |sp| gpa.free(sp);

    var base_system_prompt: ?[]u8 = null;
    defer if (base_system_prompt) |bsp| gpa.free(bsp);
    var combined_system_prompt: ?[]u8 = null;
    defer if (combined_system_prompt) |csp| gpa.free(csp);
    if (workspace_instructions != null or skills_prompt != null) {
        var sp_aw: Io.Writer.Allocating = .init(gpa);
        defer sp_aw.deinit();
        try sp_aw.writer.writeAll(runtime.system_prompt orelse badger.agent.default_system_prompt);
        if (workspace_instructions) |wi| try sp_aw.writer.writeAll(wi);
        base_system_prompt = try gpa.dupe(u8, sp_aw.written());
        if (skills_prompt) |skp| {
            try sp_aw.writer.writeAll("\n\n");
            try sp_aw.writer.writeAll(skp);
        }
        combined_system_prompt = try sp_aw.toOwnedSlice();
    }

    // Standalone headless peer process mode (`badger peer ...`)
    if (parsed == .peer) {
        const bus_dir = bus_opts.bus_dir orelse {
            std.debug.print("Error: `badger peer` requires --bus <dir>.\n", .{});
            std.process.exit(2);
        };
        const peer_name = runtime.peer_name orelse "peer";
        const spawner_name = runtime.spawner_name orelse "main";
        const task = parsed.peer.task orelse "";

        var hub = try badger.ipc_bus.IpcBus.init(gpa, io, bus_dir);
        defer hub.deinit();
        hub.owns_bus = false;
        defer launcher.shutdownChildren(&hub);
        if (bus_opts.session_id) |sid| try hub.setSession(sid, bus_opts.session_root);

        try registerWorker(&hub, peer_name, model, reservation, &startup_lock);
        try badger.agent.runPeerProcess(gpa, io, .{ .bus = &hub, .launcher = &launcher, .hooks = &hook_reg, .mcp = &mcp_mgr, .plugins = &plugin_mgr }, provider_cfg, peer_name, spawner_name, task, combined_system_prompt orelse runtime.system_prompt);
        return;
    }

    const conversation = switch (parsed) {
        .interactive => |opts| opts.conversation,
        .ask => |opts| opts.conversation,
        else => unreachable,
    };
    const session_id: []u8 = blk: {
        if (bus_opts.session_id) |sid| break :blk try gpa.dupe(u8, sid);
        if (conversation.resume_id) |rid| break :blk try gpa.dupe(u8, rid);
        if (conversation.continue_latest) {
            if (try badger.session.findLatestSessionId(gpa, io)) |latest| break :blk latest;
        }
        break :blk try badger.session.generateSessionId(gpa, io);
    };
    defer gpa.free(session_id);
    provider_cfg.session_id = session_id;

    const own_bus_dir: ?[]u8 = if (bus_opts.bus_dir == null)
        try badger.session.sessionBusDirPath(gpa, session_id)
    else
        null;
    defer if (own_bus_dir) |d| gpa.free(d);
    const bus_dir = bus_opts.bus_dir orelse own_bus_dir.?;
    const my_name = runtime.peer_name orelse "main";
    const is_tty = (Io.File.stdin().isTty(io) catch false) and (Io.File.stdout().isTty(io) catch false);

    var hub = try badger.ipc_bus.IpcBus.init(gpa, io, bus_dir);
    defer hub.deinit();
    hub.owns_bus = (bus_opts.bus_dir == null);
    defer launcher.shutdownChildren(&hub);
    try hub.setSession(session_id, bus_opts.session_root);
    if (hub.owns_bus) {
        // Both interactive and ask owners can reopen a stopped session.
        try hub.clearShutdown();
    }
    if (parsed == .interactive and is_tty) {
        launcher.spawn_mode = badger.peer_launcher.detectSpawnMode(gpa, io, env);
    }

    try registerWorker(&hub, my_name, model, reservation, &startup_lock);
    defer hub.setPeerStatus(my_name, model, .done);

    if (bus_opts.bus_dir != null) {
        const join_note = try std.fmt.allocPrint(gpa, "pid {d} joined bus", .{badger.ipc_bus.currentPid()});
        defer gpa.free(join_note);
        hub.publishEvent("spawn", my_name, runtime.spawner_name orelse "main", join_note, null, false);
    }

    var main_agent = try badger.agent.Agent.init(gpa, io, my_name, .{ .bus = &hub, .launcher = &launcher, .hooks = &hook_reg, .mcp = &mcp_mgr, .plugins = &plugin_mgr }, provider_cfg, combined_system_prompt orelse runtime.system_prompt, session_id);
    defer main_agent.deinit();
    main_agent.publish_tool_events = true;

    if (conversation.continue_latest or conversation.resume_id != null) {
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

    var cli_ctx = badger.cli.CliContext.init(gpa, io, &main_agent, &hub, &launcher, is_tty, conversation.json_output);
    cli_ctx.stream_json = conversation.stream_json;
    cli_ctx.is_sibling_pane = bus_opts.bus_dir != null and runtime.spawner_name != null and is_tty;
    cli_ctx.env = env;
    cli_ctx.requested_skills = runtime.skill.slice();
    cli_ctx.base_system_prompt = base_system_prompt orelse runtime.system_prompt;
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
    var pwd_approvals = badger.config.loadPwdApprovals(gpa, io, home_dir, launcher.cwd) catch badger.config.PwdApprovals{};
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

    switch (parsed) {
        .ask => {
            var stdin_prompt: ?[]u8 = null;
            defer if (stdin_prompt) |s| gpa.free(s);
            const prompt: []const u8 = if (conversation.prompt) |p| blk: {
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
            try badger.cli.runInteractive(&cli_ctx, conversation.prompt);
        },
        else => unreachable,
    }
}

fn registerWorker(hub: *badger.ipc_bus.IpcBus, name: []const u8, model: []const u8, reservation: ?[]const u8, startup_lock: *?Io.File) !void {
    if (reservation) |id| {
        try hub.registerClaimedPeer(name, model, id);
        startup_lock.*.?.close(hub.io);
        startup_lock.* = null;
    } else {
        try hub.registerPeer(name, model, .running);
    }
}

test {
    _ = update;
}

test "parseArgs accepts supported flags and positionals by command" {
    const cases = [_]struct { command: Command, args: []const []const u8 }{
        .{ .command = .interactive, .args = &.{"badger"} },
        .{ .command = .interactive, .args = &.{ "badger", "-m", "ask", "check", "-c", "-r", "s", "--json" } },
        .{ .command = .interactive, .args = &.{ "badger", "--bus", "b", "--name", "n", "--spawner", "s", "--peer-reservation", "r", "--peer-key-socket", "socket", "prompt" } },
        .{ .command = .interactive, .args = &.{ "badger", "--", "ask" } },
        .{ .command = .ask, .args = &.{ "badger", "--provider", "ollama", "ask", "--stream-json", "--json", "-" } },
        .{ .command = .peer, .args = &.{ "badger", "peer", "--bus", "b", "--name", "n", "--task", "t", "--spawner", "s", "--peer-reservation", "r" } },
        .{ .command = .spawn, .args = &.{ "badger", "spawn", "peer", "--task", "t", "--model", "m", "--skill", "s", "--pane", "--no-worktree", "--from", "cli", "--json" } },
        .{ .command = .spawn, .args = &.{ "badger", "spawn", "--name", "peer", "--worktree" } },
        .{ .command = .send, .args = &.{ "badger", "send", "all", "-", "--from", "cli", "--session", "s", "--json" } },
        .{ .command = .ls, .args = &.{ "badger", "--json", "ls", "--bus", "b", "--session-root", "root" } },
        .{ .command = .read, .args = &.{ "badger", "read", "--as", "peer", "-f", "--wait-ms", "5" } },
        .{ .command = .wait, .args = &.{ "badger", "wait", "peer", "--until", "IDLE", "--timeout-ms", "0" } },
        .{ .command = .stop, .args = &.{ "badger", "stop", "all", "--clean" } },
        .{ .command = .sessions, .args = &.{ "badger", "sessions", "--json" } },
        .{ .command = .skills, .args = &.{ "badger", "skills", "--json" } },
        .{ .command = .plugin, .args = &.{ "badger", "--json", "plugin", "add", "o/r", "--project" } },
        .{ .command = .plugin, .args = &.{ "badger", "plugin", "--help" } },
        .{ .command = .login, .args = &.{ "badger", "login", "openrouter", "--headless" } },
        .{ .command = .logout, .args = &.{ "badger", "logout", "--provider", "ollama" } },
        .{ .command = .update, .args = &.{ "badger", "update" } },
        .{ .command = .update, .args = &.{ "badger", "update", "--install" } },
        .{ .command = .help, .args = &.{ "badger", "update", "--help" } },
        .{ .command = .help, .args = &.{ "badger", "ask", "-h" } },
        .{ .command = .version, .args = &.{ "badger", "-v" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("argv: {any}\n", .{case.args});
        try std.testing.expectEqual(case.command, std.meta.activeTag(try parseArgs(case.args)));
    }
}

test "parseArgs rejects unknown flags, misplaced flags, and invalid values" {
    const cases = [_]struct { args: []const []const u8, err: anyerror = error.UnsupportedFlag }{
        .{ .args = &.{ "badger", "--pane" } },
        .{ .args = &.{ "badger", "ask", "--peer-key-socket", "path" } },
        .{ .args = &.{ "badger", "peer", "--continue" } },
        .{ .args = &.{ "badger", "spawn", "peer", "--headless" } },
        .{ .args = &.{ "badger", "send", "peer", "--as", "other" } },
        .{ .args = &.{ "badger", "ls", "--model", "foo", "--clean" } },
        .{ .args = &.{ "badger", "read", "--timeout-ms", "5" } },
        .{ .args = &.{ "badger", "wait", "--follow" } },
        .{ .args = &.{ "badger", "stop", "--shared" } },
        .{ .args = &.{ "badger", "--bus", "dir", "sessions" } },
        .{ .args = &.{ "badger", "skills", "--skill", "name" } },
        .{ .args = &.{ "badger", "--model", "m", "plugin", "list" } },
        .{ .args = &.{ "badger", "login", "--api-key", "key" } },
        .{ .args = &.{ "badger", "logout", "--headless" } },
        .{ .args = &.{ "badger", "update", "--json" } },
        .{ .args = &.{ "badger", "ask", "--install" } },
        .{ .args = &.{ "badger", "update", "v1" }, .err = error.UnexpectedArgument },
        .{ .args = &.{ "badger", "ask", "--typo" }, .err = error.UnknownFlag },
        .{ .args = &.{ "badger", "--typo" }, .err = error.UnknownFlag },
        .{ .args = &.{ "badger", "ask", "--model" }, .err = error.MissingFlagValue },
        .{ .args = &.{ "badger", "--provider", "invalid", "ask" }, .err = error.InvalidProvider },
        .{ .args = &.{ "badger", "read", "--wait-ms", "-1" }, .err = error.InvalidNumber },
        .{ .args = &.{ "badger", "wait", "--timeout-ms", "4294967296" }, .err = error.InvalidNumber },
        .{ .args = &.{ "badger", "wait", "--until", "invalid" }, .err = error.InvalidWaitState },
        .{ .args = &.{ "badger", "send", "peer", "hello", "extra" }, .err = error.UnexpectedArgument },
        .{ .args = &.{ "badger", "skills", "extra" }, .err = error.UnexpectedArgument },
    };
    for (cases) |case| {
        errdefer std.debug.print("argv: {any}\n", .{case.args});
        try std.testing.expectError(case.err, parseArgs(case.args));
    }
}

test "parseArgs preserves dash-leading prompts and messages without swallowing flags" {
    const cases = [_]struct { args: []const []const u8, want: []const u8 }{
        .{ .args = &.{ "badger", "send", "reviewer", "- fix the parser test", "--json" }, .want = "- fix the parser test" },
        .{ .args = &.{ "badger", "ask", "- first\n- second", "--json" }, .want = "- first\n- second" },
        .{ .args = &.{ "badger", "-\tinteractive bullet" }, .want = "-\tinteractive bullet" },
        .{ .args = &.{ "badger", "ask", "---" }, .want = "---" },
        .{ .args = &.{ "badger", "---\nheading" }, .want = "---\nheading" },
        .{ .args = &.{ "badger", "ask", "--", "--typo" }, .want = "--typo" },
        .{ .args = &.{ "badger", "send", "reviewer", "--", "--clean" }, .want = "--clean" },
    };
    for (cases) |case| {
        const parsed = try parseArgs(case.args);
        const text = switch (parsed) {
            .interactive => |opts| opts.conversation.prompt,
            .ask => |opts| opts.conversation.prompt,
            .send => |opts| opts.body,
            else => unreachable,
        };
        try std.testing.expectEqualStrings(case.want, text.?);
    }
    const invalid = [_]struct { args: []const []const u8, err: anyerror = error.UnknownFlag }{
        .{ .args = &.{ "badger", "ask", "--typo value" } },
        .{ .args = &.{ "badger", "-x" } },
        .{ .args = &.{ "badger", "send", "reviewer", "--typo" } },
        .{ .args = &.{ "badger", "send", "- not a recipient", "body" } },
        .{ .args = &.{ "badger", "wait", "---" } },
        .{ .args = &.{ "badger", "send", "reviewer", "--clean" }, .err = error.UnsupportedFlag },
    };
    for (invalid) |case| try std.testing.expectError(case.err, parseArgs(case.args));
}

test "parseArgs retains typed flag values, aliases, and plugin tails" {
    const t = std.testing;
    const ask = (try parseArgs(&.{ "badger", "--provider", "ollama", "ask", "-m", "qwen", "--skill", "one", "--skill", "two", "--json", "--stream-json", "-r", "saved", "-" })).ask.conversation;
    try t.expectEqual(ProviderPreset.ollama, ask.runtime.provider.provider_preset.?);
    try t.expectEqualStrings("qwen", ask.runtime.provider.model.?);
    try t.expectEqual(@as(usize, 2), ask.runtime.skill.slice().len);
    try t.expectEqualStrings("one", ask.runtime.skill.slice()[0]);
    try t.expectEqualStrings("two", ask.runtime.skill.slice()[1]);
    try t.expect(ask.json_output and ask.stream_json);
    try t.expectEqualStrings("saved", ask.resume_id.?);
    try t.expectEqualStrings("-", ask.prompt.?);

    const send = (try parseArgs(&.{ "badger", "send", "peer", "--bus", "b", "--", "--literal" })).send;
    try t.expectEqualStrings("peer", send.to.?);
    try t.expectEqualStrings("--literal", send.body.?);
    try t.expectEqualStrings("b", send.target.bus.bus_dir.?);

    const wait = (try parseArgs(&.{ "badger", "wait", "--until", "Done", "--timeout-ms", "5" })).wait;
    try t.expectEqual(badger.swarm.WaitUntil.done, wait.until);
    try t.expectEqual(@as(u32, 5), wait.timeout_ms);
    try t.expect((try parseArgs(&.{ "badger", "read", "-f" })).read.follow);
    try t.expect((try parseArgs(&.{ "badger", "spawn", "--no-worktree" })).spawn.shared_workspace);
    try t.expect(!(try parseArgs(&.{ "badger", "spawn", "--shared", "--worktree" })).spawn.shared_workspace);

    const plugin = (try parseArgs(&.{ "badger", "--json", "plugin", "add", "o/r", "--project" })).plugin;
    try t.expect(plugin.json_output);
    try t.expectEqual(@as(usize, 3), plugin.args.len);
    for ([_][]const u8{ "add", "o/r", "--project" }, plugin.args) |expected, actual| try t.expectEqualStrings(expected, actual);
}
