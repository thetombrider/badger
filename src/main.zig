const std = @import("std");
const Io = std.Io;
const zagent = @import("zagent");

const VERSION = "0.1.0";

const Mode = enum {
    interactive,
    ask,
    sessions,
    help,
    version,
};

const ParsedArgs = struct {
    mode: Mode = .interactive,
    prompt: ?[]const u8 = null,
    provider_preset: ?zagent.types.ProviderPreset = null,
    base_url: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    model: ?[]const u8 = null,
    continue_latest: bool = false,
    resume_id: ?[]const u8 = null,
    json_output: bool = false,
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
        if (std.mem.eql(u8, arg, "sessions") and out.mode == .interactive and out.prompt == null) {
            out.mode = .sessions;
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
            out.provider_preset = zagent.types.ProviderPreset.fromString(args[i]) orelse return error.InvalidProvider;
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
        if (out.prompt == null) {
            out.prompt = arg;
        }
    }
    return out;
}

fn printHelp(io: Io) void {
    const text =
        \\zagent — native Zig coding agent with sibling peers, MCP, hooks, and plugins
        \\
        \\Usage:
        \\  zagent [options] ["<prompt>"]          Start interactive native-scrollback session
        \\  zagent ask [options] "<prompt>"        Run one non-interactive request
        \\  zagent sessions [--json]               List saved sessions in this workspace
        \\
        \\Options:
        \\  --provider <preset>   openrouter (default) | openai | ollama | custom
        \\  --base-url <url>      Any OpenAI-compatible API base URL
        \\  --model, -m <id>      Model ID (default: preset default or ZAGENT_MODEL)
        \\  --api-key <key>       API key (or OPENROUTER_API_KEY / OPENAI_API_KEY / ZAGENT_API_KEY)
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
            const s = std.fmt.bufPrint(&buf, "zagent {s}\n", .{VERSION}) catch return;
            Io.File.stdout().writeStreamingAll(io, s) catch {};
            return;
        },
        .sessions => {
            var list = try zagent.session.listSessions(gpa, io);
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
                        const line = try std.fmt.allocPrint(gpa, "{s}  ({d} messages)\n", .{ s.id, s.message_count });
                        defer gpa.free(line);
                        Io.File.stdout().writeStreamingAll(io, line) catch {};
                    }
                }
            }
            return;
        },
        .interactive, .ask => {},
    }

    // Resolve provider configuration (flags > env > preset defaults)
    const preset: zagent.types.ProviderPreset = parsed.provider_preset orelse blk: {
        if (env.get("ZAGENT_PROVIDER")) |p| {
            if (zagent.types.ProviderPreset.fromString(p)) |pr| break :blk pr;
        }
        break :blk .openrouter;
    };

    const base_url = parsed.base_url orelse env.get("ZAGENT_BASE_URL") orelse preset.defaultBaseUrl();
    const model = parsed.model orelse env.get("ZAGENT_MODEL") orelse preset.defaultModel();
    const api_key = parsed.api_key orelse
        env.get("ZAGENT_API_KEY") orelse
        env.get(preset.defaultEnvKey()) orelse
        env.get("OPENROUTER_API_KEY") orelse
        env.get("OPENAI_API_KEY") orelse
        "";

    if (api_key.len == 0 and preset != .ollama) {
        std.debug.print(
            "Missing API key for provider '{s}'. Set {s} (or ZAGENT_API_KEY) or pass --api-key.\n",
            .{ preset.asString(), preset.defaultEnvKey() },
        );
        std.process.exit(1);
    }

    const provider_cfg: zagent.types.ProviderConfig = .{
        .preset = preset,
        .base_url = base_url,
        .api_key = api_key,
        .model = model,
    };

    // Initialize hooks, MCP manager, and plugins
    var hook_reg = zagent.hooks.HookRegistry.init(gpa, io);
    defer hook_reg.deinit();

    var mcp_mgr = zagent.mcp.McpManager.init(gpa, io);
    defer mcp_mgr.deinit();

    var plugin_mgr = zagent.plugins.PluginManager.init(gpa, io);
    defer plugin_mgr.deinit();

    try plugin_mgr.loadAll(&hook_reg, &mcp_mgr, env.get("HOME"));

    // Resolve or create session ID
    const session_id: []u8 = blk: {
        if (parsed.resume_id) |rid| break :blk try gpa.dupe(u8, rid);
        if (parsed.continue_latest) {
            if (try zagent.session.findLatestSessionId(gpa, io)) |latest| break :blk latest;
        }
        break :blk try zagent.session.generateSessionId(gpa, io);
    };
    defer gpa.free(session_id);

    // Initialize shared peer hub & register root peer "main"
    var hub = zagent.hub.AgentHub.init(gpa, io, provider_cfg, &hook_reg, &mcp_mgr, &plugin_mgr);
    defer hub.deinit();
    _ = try hub.registerPeer("main", model, .running);

    var main_agent = try zagent.agent.Agent.init(gpa, io, "main", &hub, provider_cfg, null, session_id);
    defer main_agent.deinit();

    if (parsed.continue_latest or parsed.resume_id != null) {
        var saved = try zagent.session.loadSession(gpa, io, session_id);
        defer saved.deinit(gpa);
        try main_agent.loadSavedMessages(&saved);
    }

    // Lifecycle hook: session_start
    var start_dec: zagent.hooks.Decision = hook_reg.dispatch(.{ .event = .session_start, .agent_name = "main" }) catch .{ .allow = true };
    start_dec.deinit(gpa);

    defer {
        var end_dec: zagent.hooks.Decision = hook_reg.dispatch(.{ .event = .session_end, .agent_name = "main" }) catch .{ .allow = true };
        end_dec.deinit(gpa);
    }

    const is_tty = (Io.File.stdin().isTty(io) catch false) and (Io.File.stdout().isTty(io) catch false);

    var cli_ctx: zagent.cli.CliContext = .{
        .gpa = gpa,
        .io = io,
        .agent = &main_agent,
        .hub = &hub,
        .is_tty = is_tty,
        .json_mode = parsed.json_output,
    };

    switch (parsed.mode) {
        .ask => {
            const prompt = parsed.prompt orelse {
                std.debug.print("Error: `zagent ask` requires a prompt.\n", .{});
                std.process.exit(2);
            };
            try zagent.cli.runAsk(&cli_ctx, prompt);
        },
        .interactive => {
            try zagent.cli.runInteractive(&cli_ctx, parsed.prompt);
        },
        else => unreachable,
    }
}

test "parseArgs handles ask, provider, model, and json flags" {
    const argv: []const []const u8 = &.{ "zagent", "ask", "--provider", "ollama", "--model", "qwen2.5", "--json", "hello" };
    const p = try parseArgs(argv);
    try std.testing.expectEqual(Mode.ask, p.mode);
    try std.testing.expectEqual(zagent.types.ProviderPreset.ollama, p.provider_preset.?);
    try std.testing.expectEqualStrings("qwen2.5", p.model.?);
    try std.testing.expect(p.json_output);
    try std.testing.expectEqualStrings("hello", p.prompt.?);
}
