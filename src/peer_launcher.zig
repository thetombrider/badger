const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const ipc = @import("ipc_bus.zig");
const types = @import("types.zig");
const KeyRelay = @import("peer_credential.zig").KeyRelay;
const Allocator = std.mem.Allocator;
const ProviderPreset = types.ProviderPreset;

pub const WorktreeInfo = struct {
    path: []u8,
    branch: []u8,
    created: bool,

    pub fn deinit(self: *WorktreeInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
        gpa.free(self.branch);
    }
};

/// Creates a dedicated git worktree for a sibling peer at
/// `<repo>/.badger/sessions/<session_id>/worktrees/<peer_name>` on branch `badger/<session_id>/<peer_name>`.
/// Returns `null` if the current directory is not a git repository or git worktree creation fails.
fn createPeerWorktree(
    gpa: std.mem.Allocator,
    io: Io,
    base_cwd: []const u8,
    session_id: []const u8,
    peer_name: []const u8,
) ?WorktreeInfo {
    const sid = if (session_id.len > 0) session_id else "swarm";
    const wt_parent = std.fmt.allocPrint(gpa, "{s}/.badger/sessions/{s}/worktrees", .{ base_cwd, sid }) catch return null;
    defer gpa.free(wt_parent);
    Io.Dir.cwd().createDirPath(io, wt_parent) catch return null;

    const wt_path = std.fmt.allocPrint(gpa, "{s}/{s}", .{ wt_parent, peer_name }) catch return null;
    errdefer gpa.free(wt_path);
    const branch = std.fmt.allocPrint(gpa, "badger/{s}/{s}", .{ sid, peer_name }) catch return null;
    errdefer gpa.free(branch);

    // If worktree path already exists, reuse it
    if (Io.Dir.cwd().openDir(io, wt_path, .{})) |d| {
        d.close(io);
        return .{ .path = wt_path, .branch = branch, .created = false };
    } else |_| {}

    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "worktree", "add", "-b", branch, wt_path, "HEAD" },
    }) catch {
        gpa.free(wt_path);
        gpa.free(branch);
        return null;
    };
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        // Retry without `-b` in case branch already exists
        const res2 = std.process.run(gpa, io, .{
            .argv = &.{ "git", "worktree", "add", wt_path, branch },
        }) catch {
            gpa.free(wt_path);
            gpa.free(branch);
            return null;
        };
        defer {
            gpa.free(res2.stdout);
            gpa.free(res2.stderr);
        }
        const ok2 = switch (res2.term) {
            .exited => |c| c == 0,
            else => false,
        };
        if (!ok2) {
            gpa.free(wt_path);
            gpa.free(branch);
            return null;
        }
    }
    return .{ .path = wt_path, .branch = branch, .created = true };
}

/// Use the current recorded PID and serialize cleanup with registration and launch rollback.
pub fn stopPeer(bus: *ipc.IpcBus, name: []const u8, clean_worktree: bool) !ipc.IpcBus.StopResult {
    return bus.stopPeer(name, signalPeer, if (clean_worktree) removePeerWorktree else null);
}

fn signalPeer(pid: i64) bool {
    if (builtin.os.tag == .windows) return false;
    const live_pid = std.math.cast(std.posix.pid_t, pid) orelse return false;
    std.posix.kill(live_pid, std.posix.SIG.TERM) catch return false;
    return true;
}

fn removePeerWorktree(gpa: std.mem.Allocator, io: Io, wt_path: []const u8) bool {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "worktree", "remove", "--force", wt_path },
    }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return res.term == .exited and res.term.exited == 0;
}

pub const SpawnMode = enum {
    headless,
    rex,
    tmux,
    macos_terminal,
    macos_iterm,
    konsole,
    kitty,
    ghostty,
    wezterm,
    alacritty,
    gnome_terminal,
    xterm,
};

pub const LaunchOptions = struct {
    name: []const u8,
    spawner: []const u8,
    task: []const u8,
    model: ?[]const u8 = null,
    system_prompt: ?[]const u8 = null,
    use_worktree: bool = false,
    skills: []const []const u8 = &.{},
};

/// Owns tracked launchers. exe, cwd, and environment are borrowed from the caller.
pub const PeerLauncher = struct {
    gpa: Allocator,
    io: Io,
    self_exe: []const u8,
    cwd: []const u8 = "",
    spawn_mode: SpawnMode = .headless,
    environ: ?*const std.process.Environ.Map = null,
    cli_key: ?[]const u8 = null,
    max_peers: usize = 8,
    mutex: Io.Mutex = .init,
    children: std.ArrayList(std.process.Child) = .empty,

    /// Stop only tracked children; detached CLI workers outlive this process.
    pub fn shutdownChildren(self: *PeerLauncher, bus: *ipc.IpcBus) void {
        if (bus.owns_bus) {
            bus.signalShutdown();
        }
        self.mutex.lockUncancelable(self.io);
        const count = self.children.items.len;
        self.mutex.unlock(self.io);
        if (count == 0) return;

        // Give peer processes a brief moment to see the shutdown sentinel and exit cleanly
        Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(200), .clock = .awake }, self.io) catch {};

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.children.items) |*c| {
            c.kill(self.io);
        }
        self.children.deinit(self.gpa);
        self.children = .empty;
    }

    fn peerSpawnSpec(self: *const PeerLauncher, bus: *const ipc.IpcBus, config: types.ProviderConfig, opts: LaunchOptions) PeerSpawnSpec {
        return .{
            .exe = self.self_exe,
            .bus = bus.bus_dir,
            .session_id = bus.session_id,
            .session_root = bus.session_root,
            .name = opts.name,
            .spawner = opts.spawner,
            .task = opts.task,
            .provider = config.preset,
            .base_url = config.base_url,
            .model = opts.model orelse config.model,
            .system_prompt = opts.system_prompt,
            .skills = opts.skills,
            .api_version = config.api_version,
        };
    }

    fn spawnHeadlessPeer(self: *PeerLauncher, spec: PeerSpawnSpec, key: ?[]const u8) !std.process.Child {
        var argv = try buildPeerArgv(self.gpa, self.io, spec);
        defer argv.deinit(self.gpa);
        var env = if (key) |value| blk: {
            const parent = self.environ orelse return error.MissingPeerEnvironment;
            break :blk try credentialEnv(self.gpa, parent, spec.provider, value);
        } else null;
        defer if (env) |*map| map.deinit();
        return std.process.spawn(self.io, .{
            .argv = argv.args.items,
            .cwd = if (spec.worktree) |path| .{ .path = path } else .inherit,
            .environ_map = if (env) |*map| map else null,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }

    fn explicitPeerKey(self: *const PeerLauncher, config: types.ProviderConfig) ?[]const u8 {
        const key = self.cli_key orelse return null;
        // A /provider or /login change can replace the active credential.
        const active = config.api_key;
        return if (active.ptr == key.ptr and active.len == key.len) key else null;
    }

    /// Launch a sibling under a startup reservation and track any local child.
    pub fn spawnPeer(self: *PeerLauncher, bus: *ipc.IpcBus, config: types.ProviderConfig, opts: LaunchOptions) !void {
        try ipc.validatePeerName(opts.name);

        var existing = try bus.listPeers();
        defer {
            for (existing.items) |*p| p.deinit(self.gpa);
            existing.deinit(self.gpa);
        }
        if (existing.items.len >= self.max_peers) return error.MaxPeersReached;
        for (existing.items) |p| {
            if (std.mem.eql(u8, p.name, opts.name)) return error.PeerAlreadyExists;
        }

        const base_cwd = if (self.cwd.len > 0) self.cwd else ".";
        var wt_info = self.prepareWorktree(bus, opts);
        defer if (wt_info) |*w| w.deinit(self.gpa);
        var spec = self.peerSpawnSpec(bus, config, opts);
        spec.worktree = if (wt_info) |w| w.path else null;

        var random: [16]u8 = undefined;
        self.io.random(&random);
        const reservation = std.fmt.bytesToHex(random, .lower);
        try bus.reservePeer(opts.name, spec.model, &reservation, spec.worktree, if (wt_info) |w| w.branch else null);
        errdefer bus.rollbackPeerReservation(opts.name, &reservation, if (wt_info != null and wt_info.?.created) removePeerWorktree else null);
        spec.reservation = &reservation;
        const key = self.explicitPeerKey(config);

        var child = if (self.spawn_mode == .headless)
            try self.spawnHeadlessPeer(spec, key)
        else
            try self.spawnTerminalPeer(spec, base_cwd, key) orelse return;
        errdefer child.kill(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.children.append(self.gpa, child);
    }

    /// Keep the CLI's detached launch behavior: the worker registers itself and
    /// must remain alive after the command exits. Caller owns returned worktree info.
    pub fn spawnDetached(self: *PeerLauncher, bus: *ipc.IpcBus, config: types.ProviderConfig, opts: LaunchOptions) !?WorktreeInfo {
        var wt_info = self.prepareWorktree(bus, opts);
        errdefer if (wt_info) |*w| w.deinit(self.gpa);
        var spec = self.peerSpawnSpec(bus, config, opts);
        if (wt_info) |w| {
            try bus.setPeerWorktreeMeta(opts.name, spec.model, .running, w.path, w.branch);
            spec.worktree = w.path;
        }
        _ = try self.spawnHeadlessPeer(spec, self.explicitPeerKey(config));
        return wt_info;
    }

    fn prepareWorktree(self: *PeerLauncher, bus: *const ipc.IpcBus, opts: LaunchOptions) ?WorktreeInfo {
        if (!opts.use_worktree) return null;
        const base_cwd = if (self.cwd.len > 0) self.cwd else ".";
        return createPeerWorktree(self.gpa, self.io, base_cwd, bus.session_id, opts.name);
    }

    /// Returns the GUI launcher to track, if the transport leaves one running.
    fn spawnTerminalPeer(self: *PeerLauncher, spec: PeerSpawnSpec, base_cwd: []const u8, key: ?[]const u8) !?std.process.Child {
        var relay: ?KeyRelay = if (key != null) try KeyRelay.init(self.io) else null;
        defer if (relay) |*r| r.deinit(self.io);
        var interactive = spec;
        interactive.mode = .interactive;
        interactive.key_socket = if (relay) |*r| &r.path else null;
        var badger_args = try buildPeerArgv(self.gpa, self.io, interactive);
        defer badger_args.deinit(self.gpa);
        const cwd_arg = spec.worktree orelse base_cwd;

        if (self.spawn_mode == .macos_terminal or self.spawn_mode == .macos_iterm) {
            const shell_cmd = try buildShellCommand(self.gpa, cwd_arg, badger_args.args.items);
            defer self.gpa.free(shell_cmd);
            const escaped = try escapeAppleScript(self.gpa, shell_cmd);
            defer self.gpa.free(escaped);
            const script = if (self.spawn_mode == .macos_iterm)
                try std.fmt.allocPrint(self.gpa, "tell application \"iTerm\" to create window with default profile command \"{s}\"", .{escaped})
            else
                try std.fmt.allocPrint(self.gpa, "tell application \"Terminal\" to do script \"{s}\"", .{escaped});
            defer self.gpa.free(script);

            var child = try std.process.spawn(self.io, .{
                .argv = &.{ "osascript", "-e", script },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            });
            errdefer child.kill(self.io);
            try waitForLauncher(self.io, &child);
            if (relay) |*r| try r.send(self.io, key.?);
            return null;
        }

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        const cwd_option = if (spec.worktree != null and (self.spawn_mode == .ghostty or self.spawn_mode == .gnome_terminal))
            try std.fmt.allocPrint(self.gpa, "--working-directory={s}", .{cwd_arg})
        else
            null;
        defer if (cwd_option) |option| self.gpa.free(option);

        switch (self.spawn_mode) {
            .rex => try argv.appendSlice(self.gpa, &.{
                "rex", "run", "--label", spec.name, "--split=right", "--focus=false", "--cwd", cwd_arg, "--shell=none", "--",
            }),
            .tmux => try argv.appendSlice(self.gpa, &.{ "tmux", "split-window", "-d", "-h", "-c", cwd_arg, "--" }),
            .konsole => try argv.appendSlice(self.gpa, &.{ "konsole", "--workdir", cwd_arg, "-e" }),
            .kitty => try argv.appendSlice(self.gpa, &.{ "kitty", "--directory", cwd_arg }),
            .ghostty => {
                try argv.append(self.gpa, "ghostty");
                if (cwd_option) |option| try argv.append(self.gpa, option);
                try argv.append(self.gpa, "-e");
            },
            .wezterm => try argv.appendSlice(self.gpa, &.{ "wezterm", "start", "--cwd", cwd_arg, "--" }),
            .alacritty => try argv.appendSlice(self.gpa, &.{ "alacritty", "--working-directory", cwd_arg, "-e" }),
            .gnome_terminal => {
                try argv.append(self.gpa, "gnome-terminal");
                if (cwd_option) |option| try argv.append(self.gpa, option);
                try argv.append(self.gpa, "--");
            },
            .xterm => try argv.appendSlice(self.gpa, &.{ "xterm", "-e" }),
            .headless, .macos_terminal, .macos_iterm => unreachable,
        }
        try argv.appendSlice(self.gpa, badger_args.args.items);

        var child = try std.process.spawn(self.io, .{
            .argv = argv.items,
            .cwd = if (self.spawn_mode == .xterm and spec.worktree != null) .{ .path = cwd_arg } else .inherit,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        errdefer child.kill(self.io);
        if (self.spawn_mode == .rex or self.spawn_mode == .tmux) {
            try waitForLauncher(self.io, &child);
        }
        if (self.spawn_mode == .tmux) {
            var tile = std.process.spawn(self.io, .{
                .argv = &.{ "tmux", "select-layout", "tiled" },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            }) catch null;
            if (tile) |*t| {
                _ = t.wait(self.io) catch {};
            }
        }
        if (relay) |*r| try r.send(self.io, key.?);
        return if (self.spawn_mode == .rex or self.spawn_mode == .tmux) null else child;
    }
};

fn waitForLauncher(io: Io, child: *std.process.Child) !void {
    switch (try child.wait(io)) {
        .exited => |code| if (code != 0) return error.PeerLauncherFailed,
        else => return error.PeerLauncherFailed,
    }
}

fn buildShellCommand(gpa: std.mem.Allocator, cwd: []const u8, args: []const []const u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try aw.writer.writeAll("cd ");
    try writeShellSingleQuoted(&aw.writer, cwd);
    try aw.writer.writeAll(" &&");
    for (args) |a| {
        try aw.writer.writeByte(' ');
        try writeShellSingleQuoted(&aw.writer, a);
    }
    return aw.toOwnedSlice();
}

fn writeShellSingleQuoted(w: *Io.Writer, s: []const u8) !void {
    try w.writeByte('\'');
    for (s) |c| {
        if (c == '\'') {
            try w.writeAll("'\\''");
        } else {
            try w.writeByte(c);
        }
    }
    try w.writeByte('\'');
}

fn escapeAppleScript(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    for (s) |c| {
        switch (c) {
            '\\' => try aw.writer.writeAll("\\\\"),
            '"' => try aw.writer.writeAll("\\\""),
            '\n' => try aw.writer.writeAll("\\n"),
            '\r' => {},
            else => try aw.writer.writeByte(c),
        }
    }
    return aw.toOwnedSlice();
}

pub fn detectSpawnMode(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) SpawnMode {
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
        const candidates = [_]struct { bin: []const u8, mode: SpawnMode }{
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

/// Only non-secret launch parameters belong in this spec.
const PeerSpawnSpec = struct {
    exe: []const u8,
    bus: []const u8,
    session_id: []const u8,
    // Absolute so it still identifies the same room from a worktree.
    session_root: ?[]const u8 = null,
    name: []const u8,
    spawner: []const u8,
    task: []const u8,
    provider: ProviderPreset,
    base_url: []const u8,
    model: []const u8,
    api_version: ?[]const u8 = null,
    system_prompt: ?[]const u8 = null,
    skills: []const []const u8 = &.{},
    worktree: ?[]const u8 = null,
    mode: enum { headless, interactive } = .headless,
    key_socket: ?[]const u8 = null,
    reservation: ?[]const u8 = null,
};

const PeerArgv = struct {
    args: std.ArrayList([]const u8) = .empty,
    bus_path: ?[:0]u8 = null,
    prompt: ?[]u8 = null,

    pub fn deinit(self: *PeerArgv, gpa: Allocator) void {
        self.args.deinit(gpa);
        if (self.bus_path) |path| gpa.free(path);
        if (self.prompt) |prompt| gpa.free(prompt);
    }
};

fn buildPeerArgv(gpa: Allocator, io: Io, spec: PeerSpawnSpec) !PeerArgv {
    var result: PeerArgv = .{};
    errdefer result.deinit(gpa);
    // Resolve from the parent cwd. Never silently give a worktree peer a relative bus.
    if (spec.worktree != null and !std.fs.path.isAbsolute(spec.bus)) {
        result.bus_path = try Io.Dir.cwd().realPathFileAlloc(io, spec.bus, gpa);
    }
    const args = &result.args;
    try args.append(gpa, spec.exe);
    if (spec.mode == .headless) try args.append(gpa, "peer");
    try args.appendSlice(gpa, &.{
        "--bus",      result.bus_path orelse spec.bus,
        "--name",     spec.name,
        "--spawner",  spec.spawner,
        "--provider", spec.provider.asString(),
        "--base-url", spec.base_url,
        "--model",    spec.model,
    });
    if (spec.reservation) |id| try args.appendSlice(gpa, &.{ "--peer-reservation", id });
    if (spec.session_id.len > 0) try args.appendSlice(gpa, &.{ "--session", spec.session_id });
    if (spec.session_root) |root| try args.appendSlice(gpa, &.{ "--session-root", root });
    if (spec.api_version) |version| try args.appendSlice(gpa, &.{ "--api-version", version });
    if (spec.system_prompt) |prompt| try args.appendSlice(gpa, &.{ "--system-prompt", prompt });
    for (spec.skills) |skill| try args.appendSlice(gpa, &.{ "--skill", skill });

    switch (spec.mode) {
        .headless => try args.appendSlice(gpa, &.{ "--task", spec.task }),
        .interactive => {
            if (spec.key_socket) |path| try args.appendSlice(gpa, &.{ "--peer-key-socket", path });
            result.prompt = try std.fmt.allocPrint(
                gpa,
                "Sibling peer '{s}' spawned you with this task:\n{s}\n\nCollaborate with '{s}' and other sibling peers via `send_message` and `read_messages`. Only send messages with real results or questions (no empty acknowledgments). You are also a full interactive session — the user may type follow-up prompts directly into your terminal.",
                .{ spec.spawner, spec.task, spec.spawner },
            );
            try args.append(gpa, result.prompt.?);
        },
    }
    return result;
}

/// Override only the child's environment, using the provider's first lookup slot.
fn credentialEnv(gpa: Allocator, parent: *const std.process.Environ.Map, provider: ProviderPreset, key: []const u8) !std.process.Environ.Map {
    var env = try parent.clone(gpa);
    errdefer env.deinit();
    try env.put(if (provider == .custom) "BADGER_API_KEY" else provider.defaultEnvKey(), key);
    return env;
}

fn flagValue(args: []const []const u8, flag: []const u8) ?[]const u8 {
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, flag) and i + 1 < args.len) return args[i + 1];
    }
    return null;
}

test "both peer modes preserve session and Azure flags and resolve worktree bus without an API key flag" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const relative_bus = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(relative_bus);
    const absolute_bus = try Io.Dir.cwd().realPathFileAlloc(io, relative_bus, gpa);
    defer gpa.free(absolute_bus);

    for ([_]@FieldType(PeerSpawnSpec, "mode"){ .headless, .interactive }) |mode| {
        const spec: PeerSpawnSpec = .{
            .exe = "badger",
            .bus = relative_bus,
            .session_id = "session-123",
            .session_root = absolute_bus,
            .name = "reviewer",
            .spawner = "main",
            .task = "review changes",
            .provider = .azure_foundry,
            .base_url = "https://example.invalid",
            .model = "deployment",
            .api_version = "2025-01-01-preview",
            .system_prompt = "Review carefully.",
            .skills = &.{ "first", "second" },
            .worktree = "worktrees/reviewer",
            .mode = mode,
            .reservation = "launch-id",
        };
        var argv = try buildPeerArgv(gpa, io, spec);
        defer argv.deinit(gpa);
        const args = argv.args.items;
        for (args) |arg| try std.testing.expect(!std.mem.eql(u8, arg, "--api-key"));
        const bus = flagValue(args, "--bus").?;
        try std.testing.expect(std.fs.path.isAbsolute(bus));
        try std.testing.expectEqualStrings(absolute_bus, bus);
        try std.testing.expectEqualStrings(spec.session_id, flagValue(args, "--session").?);
        try std.testing.expectEqualStrings(spec.session_root.?, flagValue(args, "--session-root").?);
        try std.testing.expectEqualStrings(spec.reservation.?, flagValue(args, "--peer-reservation").?);
        try std.testing.expectEqualStrings(spec.api_version.?, flagValue(args, "--api-version").?);
        try std.testing.expectEqualStrings(spec.system_prompt.?, flagValue(args, "--system-prompt").?);
        try std.testing.expectEqualStrings("first", flagValue(args, "--skill").?);
        if (mode == .headless) {
            try std.testing.expectEqualStrings("peer", args[1]);
            try std.testing.expectEqualStrings(spec.task, flagValue(args, "--task").?);
        } else {
            try std.testing.expectEqualStrings("--bus", args[1]);
            try std.testing.expect(std.mem.indexOf(u8, args[args.len - 1], spec.task) != null);
        }

        var shared = spec;
        shared.worktree = null;
        var shared_argv = try buildPeerArgv(gpa, io, shared);
        defer shared_argv.deinit(gpa);
        try std.testing.expectEqualStrings(relative_bus, flagValue(shared_argv.args.items, "--bus").?);
    }
}

test "explicit peer key overrides ambient keys without changing the parent environment" {
    const gpa = std.testing.allocator;
    var parent: std.process.Environ.Map = .init(gpa);
    defer parent.deinit();
    try parent.put("BADGER_API_KEY", "generic");
    try parent.put("OPENAI_API_KEY", "ambient-openai");
    try parent.put("AZURE_OPENAI_API_KEY", "ambient-azure");
    try parent.put("PATH", "/bin");
    for ([_]ProviderPreset{ .custom, .openai, .azure_foundry }) |provider| {
        var env = try credentialEnv(gpa, &parent, provider, "explicit-test-key");
        defer env.deinit();
        try std.testing.expectEqualStrings("explicit-test-key", provider.resolveApiKeyFromEnv(&env));
        try std.testing.expectEqualStrings("/bin", env.get("PATH").?);
    }
    try std.testing.expectEqualStrings("generic", parent.get("BADGER_API_KEY").?);
    try std.testing.expectEqualStrings("ambient-openai", parent.get("OPENAI_API_KEY").?);
    try std.testing.expectEqualStrings("ambient-azure", ProviderPreset.azure_foundry.resolveApiKeyFromEnv(&parent));
}
