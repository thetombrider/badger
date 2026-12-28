const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const types = @import("types.zig");
const hub_mod = @import("hub.zig");
const session = @import("session.zig");

pub const ResolvedTarget = struct {
    session_id: []u8,
    bus_dir: []u8,

    pub fn deinit(self: *ResolvedTarget, gpa: std.mem.Allocator) void {
        gpa.free(self.session_id);
        gpa.free(self.bus_dir);
    }
};

/// Resolves the target session and IPC bus directory using:
/// 1) explicit `--bus` / `--session`
/// 2) `BADGER_BUS` / `BADGER_SESSION` env vars
/// 3) latest session in `.badger/sessions/` (or creates a new session if `create_if_missing`).
pub fn resolveTarget(
    gpa: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    explicit_bus: ?[]const u8,
    explicit_session: ?[]const u8,
    create_if_missing: bool,
) !ResolvedTarget {
    if (explicit_bus) |b| {
        const sid = explicit_session orelse env.get("BADGER_SESSION") orelse "";
        return .{
            .session_id = try gpa.dupe(u8, sid),
            .bus_dir = try gpa.dupe(u8, b),
        };
    }

    if (explicit_session) |s| {
        return .{
            .session_id = try gpa.dupe(u8, s),
            .bus_dir = try session.sessionBusDirPath(gpa, s),
        };
    }

    if (env.get("BADGER_BUS")) |b| {
        if (b.len > 0) {
            const sid = env.get("BADGER_SESSION") orelse "";
            return .{
                .session_id = try gpa.dupe(u8, sid),
                .bus_dir = try gpa.dupe(u8, b),
            };
        }
    }

    if (env.get("BADGER_SESSION")) |s| {
        if (s.len > 0) {
            return .{
                .session_id = try gpa.dupe(u8, s),
                .bus_dir = try session.sessionBusDirPath(gpa, s),
            };
        }
    }

    if (try session.findLatestSessionId(gpa, io)) |latest| {
        errdefer gpa.free(latest);
        const bus = try session.sessionBusDirPath(gpa, latest);
        return .{
            .session_id = latest,
            .bus_dir = bus,
        };
    }

    if (create_if_missing) {
        const sid = try session.generateSessionId(gpa, io);
        errdefer gpa.free(sid);
        const bus = try session.sessionBusDirPath(gpa, sid);
        return .{
            .session_id = sid,
            .bus_dir = bus,
        };
    }

    return error.NoActiveSession;
}

pub const isPidAlive = hub_mod.isPidAlive;

pub const SpawnOptions = struct {
    name: []const u8,
    task: ?[]const u8 = null,
    spawner: []const u8 = "cli",
    pane_mode: bool = false,
    use_worktree: bool = true,
    skills: []const []const u8 = &.{},
    system_prompt: ?[]const u8 = null,
    json_output: bool = false,
};

pub fn cmdSpawn(
    gpa: std.mem.Allocator,
    io: Io,
    hub: *hub_mod.AgentHub,
    opts: SpawnOptions,
) !void {
    // Clear any stale shutdown sentinel from a previous stopped run in the same session
    const shut_path = try std.fmt.allocPrint(gpa, "{s}/shutdown", .{hub.bus_dir});
    defer gpa.free(shut_path);
    Io.Dir.cwd().deleteFile(io, shut_path) catch {};

    var wt_info: ?hub_mod.WorktreeInfo = null;
    defer if (wt_info) |*w| w.deinit(gpa);

    if (opts.pane_mode) {
        // Launch interactive pane/window via existing hub strategy
        try hub.spawnPeerProcess(
            opts.spawner,
            opts.name,
            opts.task orelse "",
            hub.provider_config.model,
            opts.system_prompt,
            opts.use_worktree,
        );
    } else {
        const base_cwd = if (hub.cwd.len > 0) hub.cwd else ".";
        if (opts.use_worktree) {
            wt_info = hub_mod.createPeerWorktree(gpa, io, base_cwd, hub.session_id, opts.name);
        }
        if (wt_info) |w| {
            try hub.setPeerWorktreeMeta(opts.name, hub.provider_config.model, .running, w.path, w.branch);
        }

        var spec = hub.peerSpawnSpec(opts.name, opts.spawner, opts.task orelse "", hub.provider_config.model);
        spec.worktree = if (wt_info) |w| w.path else null;
        spec.system_prompt = opts.system_prompt;
        spec.skills = opts.skills;
        // Environment and stored credentials can be resolved by the worker itself.
        _ = try hub.spawnHeadlessPeer(spec, hub.explicitPeerKey());
    }

    // Wait briefly (up to 1s) for the peer to register its PID in peers/<name>.json
    var peer_pid: i64 = 0;
    var peer_status: []const u8 = "starting";
    var peer_wt: ?[]u8 = null;
    defer if (peer_wt) |w| gpa.free(w);
    var peer_br: ?[]u8 = null;
    defer if (peer_br) |b| gpa.free(b);
    var attempts: usize = 0;
    while (attempts < 20) : (attempts += 1) {
        var peers = hub.listPeers() catch break;
        defer {
            for (peers.items) |*p| p.deinit(gpa);
            peers.deinit(gpa);
        }
        var found = false;
        for (peers.items) |p| {
            if (std.mem.eql(u8, p.name, opts.name) and p.pid > 0) {
                peer_pid = p.pid;
                peer_status = p.status.asString();
                if (p.worktree) |w| peer_wt = gpa.dupe(u8, w) catch null;
                if (p.branch) |b| peer_br = gpa.dupe(u8, b) catch null;
                found = true;
                break;
            }
        }
        if (found) break;
        Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(50), .clock = .awake }, io) catch {};
    }

    const out_wt = peer_wt orelse (if (wt_info) |w| w.path else null);
    const out_br = peer_br orelse (if (wt_info) |w| w.branch else null);

    if (opts.json_output) {
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("session_id");
        try jw.write(hub.session_id);
        try jw.objectField("bus_dir");
        try jw.write(hub.bus_dir);
        try jw.objectField("name");
        try jw.write(opts.name);
        try jw.objectField("pid");
        try jw.write(peer_pid);
        try jw.objectField("status");
        try jw.write(peer_status);
        try jw.objectField("model");
        try jw.write(hub.provider_config.model);
        if (out_wt) |w| {
            try jw.objectField("worktree");
            try jw.write(w);
        }
        if (out_br) |b| {
            try jw.objectField("branch");
            try jw.write(b);
        }
        try jw.endObject();
        try aw.writer.writeByte('\n');
        Io.File.stdout().writeStreamingAll(io, aw.written()) catch {};
    } else {
        const line = if (out_br) |b|
            try std.fmt.allocPrint(
                gpa,
                "spawned {s} (pid {d}, status={s}, session={s}, branch={s})\n",
                .{ opts.name, peer_pid, peer_status, hub.session_id, b },
            )
        else
            try std.fmt.allocPrint(
                gpa,
                "spawned {s} (pid {d}, status={s}, session={s})\n",
                .{ opts.name, peer_pid, peer_status, hub.session_id },
            );
        defer gpa.free(line);
        Io.File.stdout().writeStreamingAll(io, line) catch {};
    }
}

pub fn cmdSend(
    gpa: std.mem.Allocator,
    io: Io,
    hub: *hub_mod.AgentHub,
    from: []const u8,
    to: []const u8,
    body: []const u8,
    json_output: bool,
) !void {
    const target = if (std.ascii.eqlIgnoreCase(to, "all")) "*" else to;
    const delivered = try hub.sendMessage(from, target, body);

    if (json_output) {
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("session_id");
        try jw.write(hub.session_id);
        try jw.objectField("from");
        try jw.write(from);
        try jw.objectField("to");
        try jw.write(target);
        try jw.objectField("delivered");
        try jw.write(delivered);
        try jw.endObject();
        try aw.writer.writeByte('\n');
        Io.File.stdout().writeStreamingAll(io, aw.written()) catch {};
    } else {
        const line = try std.fmt.allocPrint(
            gpa,
            "delivered {d} message(s) to {s}\n",
            .{ delivered, target },
        );
        defer gpa.free(line);
        Io.File.stdout().writeStreamingAll(io, line) catch {};
    }
}

pub fn cmdLs(
    gpa: std.mem.Allocator,
    io: Io,
    hub: *hub_mod.AgentHub,
    json_output: bool,
) !void {
    var peers = try hub.listPeers();
    defer {
        for (peers.items) |*p| p.deinit(gpa);
        peers.deinit(gpa);
    }

    if (json_output) {
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("session_id");
        try jw.write(hub.session_id);
        try jw.objectField("bus_dir");
        try jw.write(hub.bus_dir);
        try jw.objectField("peers");
        try jw.beginArray();
        for (peers.items) |p| {
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(p.name);
            try jw.objectField("pid");
            try jw.write(p.pid);
            try jw.objectField("alive");
            try jw.write(isPidAlive(p.pid));
            try jw.objectField("status");
            try jw.write(p.status.asString());
            try jw.objectField("model");
            try jw.write(p.model);
            try jw.objectField("unread");
            try jw.write(p.unread);
            if (p.worktree) |w| {
                try jw.objectField("worktree");
                try jw.write(w);
            }
            if (p.branch) |b| {
                try jw.objectField("branch");
                try jw.write(b);
            }
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        try aw.writer.writeByte('\n');
        Io.File.stdout().writeStreamingAll(io, aw.written()) catch {};
    } else {
        if (peers.items.len == 0) {
            Io.File.stdout().writeStreamingAll(io, "No peers registered on bus.\n") catch {};
            return;
        }
        for (peers.items) |p| {
            const alive_s = if (isPidAlive(p.pid)) "alive" else "exited";
            const line = if (p.branch) |b|
                try std.fmt.allocPrint(
                    gpa,
                    "{s}\tpid={d}\t{s}\t{s}\tunread={d}\t{s}\tbranch={s}\n",
                    .{ p.name, p.pid, p.status.asString(), alive_s, p.unread, p.model, b },
                )
            else
                try std.fmt.allocPrint(
                    gpa,
                    "{s}\tpid={d}\t{s}\t{s}\tunread={d}\t{s}\n",
                    .{ p.name, p.pid, p.status.asString(), alive_s, p.unread, p.model },
                );
            defer gpa.free(line);
            Io.File.stdout().writeStreamingAll(io, line) catch {};
        }
    }
}

pub const ReadOptions = struct {
    as_peer: ?[]const u8 = null,
    wait_ms: u32 = 0,
    follow: bool = false,
    json_output: bool = false,
};

pub fn cmdRead(
    gpa: std.mem.Allocator,
    io: Io,
    hub: *hub_mod.AgentHub,
    opts: ReadOptions,
) !void {
    // 1. Direct inbox consumption for `--as <peer>`
    if (opts.as_peer) |peer_name| {
        while (true) {
            const w: u32 = if (opts.follow and opts.wait_ms == 0) 1000 else opts.wait_ms;
            var msgs = try hub.readMessages(peer_name, w);
            defer {
                for (msgs.items) |*m| m.deinit(gpa);
                msgs.deinit(gpa);
            }
            for (msgs.items) |m| {
                const now_ms: i64 = @intCast(@divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
                try writeMessageLine(gpa, io, now_ms, m.from, m.to, m.body, opts.json_output);
            }
            if (!opts.follow or hub.isShutdownSignaled()) break;
        }
        return;
    }

    // 2. Shared room feed (`room.jsonl`)
    const session_root = hub.session_root orelse return error.MissingSessionId;
    var printed: usize = 0;
    const deadline_ns: i128 = if (opts.wait_ms > 0)
        Io.Clock.awake.now(io).nanoseconds + @as(i128, opts.wait_ms) * std.time.ns_per_ms
    else
        0;

    while (true) {
        var entries = try session.loadRoomAt(gpa, io, session_root);
        defer {
            for (entries.items) |*e| e.deinit(gpa);
            entries.deinit(gpa);
        }
        while (printed < entries.items.len) : (printed += 1) {
            const e = entries.items[printed];
            try writeMessageLine(gpa, io, e.ts, e.from, e.to, e.body, opts.json_output);
        }
        if (!opts.follow) {
            if (printed > 0 or opts.wait_ms == 0) break;
            if (Io.Clock.awake.now(io).nanoseconds >= deadline_ns) break;
        } else if (hub.isShutdownSignaled()) {
            break;
        }
        Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(150), .clock = .awake }, io) catch {};
    }
}

fn writeMessageLine(
    gpa: std.mem.Allocator,
    io: Io,
    ts: i64,
    from: []const u8,
    to: []const u8,
    body: []const u8,
    json_output: bool,
) !void {
    if (json_output) {
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("ts");
        try jw.write(ts);
        try jw.objectField("from");
        try jw.write(from);
        try jw.objectField("to");
        try jw.write(to);
        try jw.objectField("body");
        try jw.write(body);
        try jw.endObject();
        try aw.writer.writeByte('\n');
        Io.File.stdout().writeStreamingAll(io, aw.written()) catch {};
    } else {
        const line = try std.fmt.allocPrint(gpa, "[{s} -> {s}] {s}\n", .{ from, to, body });
        defer gpa.free(line);
        Io.File.stdout().writeStreamingAll(io, line) catch {};
    }
}

pub const WaitUntil = enum { idle, done };

/// Blocks until target peer (or `all`) reaches `idle` or `done` (or fails/exits).
/// Returns true if condition was met, false on timeout.
pub fn cmdWait(
    gpa: std.mem.Allocator,
    io: Io,
    hub: *hub_mod.AgentHub,
    target: []const u8,
    until: WaitUntil,
    timeout_ms: u32,
    json_output: bool,
) !bool {
    const start_ns = Io.Clock.awake.now(io).nanoseconds;
    const deadline_ns = start_ns + @as(i128, timeout_ms) * std.time.ns_per_ms;
    const wait_all = target.len == 0 or std.ascii.eqlIgnoreCase(target, "all") or std.mem.eql(u8, target, "*");

    while (true) {
        var peers = try hub.listPeers();
        defer {
            for (peers.items) |*p| p.deinit(gpa);
            peers.deinit(gpa);
        }

        var matched_any = false;
        var all_ready = true;

        for (peers.items) |p| {
            if (!wait_all and !std.mem.eql(u8, p.name, target)) continue;
            matched_any = true;
            // A reserved peer has not started yet; it has not exited.
            if (p.pending_registration != null) {
                all_ready = false;
                continue;
            }
            const alive = isPidAlive(p.pid);
            const ready = switch (until) {
                .idle => (!alive) or (p.status != .running and p.unread == 0),
                .done => (!alive) or p.status == .failed or (p.status == .done and p.unread == 0),
            };
            if (!ready) all_ready = false;
        }

        if (matched_any and all_ready) {
            if (json_output) {
                try cmdLs(gpa, io, hub, true);
            } else {
                const line = try std.fmt.allocPrint(gpa, "ready: {s}\n", .{if (wait_all) "all" else target});
                defer gpa.free(line);
                Io.File.stdout().writeStreamingAll(io, line) catch {};
            }
            return true;
        }

        if (Io.Clock.awake.now(io).nanoseconds >= deadline_ns) {
            if (json_output) {
                Io.File.stdout().writeStreamingAll(io, "{\"timeout\":true}\n") catch {};
            } else {
                Io.File.stderr().writeStreamingAll(io, "wait timed out\n") catch {};
            }
            return false;
        }

        Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(100), .clock = .awake }, io) catch {};
    }
}

pub fn cmdStop(
    gpa: std.mem.Allocator,
    io: Io,
    hub: *hub_mod.AgentHub,
    target: ?[]const u8,
    clean_worktrees: bool,
    json_output: bool,
) !void {
    const stop_all = target == null or std.ascii.eqlIgnoreCase(target.?, "all") or std.mem.eql(u8, target.?, "*");
    if (stop_all) {
        hub.signalShutdown();
    }

    var peers = try hub.listPeers();
    defer {
        for (peers.items) |*p| p.deinit(gpa);
        peers.deinit(gpa);
    }

    const result = try stopListedPeers(hub, peers.items, if (stop_all) null else target, clean_worktrees);
    const target_name = if (stop_all) "all" else target.?;
    if (json_output) {
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("session_id");
        try jw.write(hub.session_id);
        try jw.objectField("target");
        try jw.write(target_name);
        try jw.objectField("stopped");
        try jw.write(result.stopped);
        if (clean_worktrees) {
            try jw.objectField("cleaned_worktrees");
            try jw.write(result.cleaned);
            try jw.objectField("deferred_worktrees");
            try jw.write(result.deferred_cleanup);
            try jw.objectField("failed_worktrees");
            try jw.write(result.failed_cleanup);
        }
        try jw.endObject();
        try aw.writer.writeByte('\n');
        Io.File.stdout().writeStreamingAll(io, aw.written()) catch {};
    } else {
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try aw.writer.print("stopped {d} peer process(es) ({s})", .{ result.stopped, target_name });
        if (clean_worktrees) {
            try aw.writer.print(", cleaned {d} worktree(s)", .{result.cleaned});
            if (result.deferred_cleanup > 0) {
                try aw.writer.print(", {d} worktree cleanup deferred (retry after startup exits)", .{result.deferred_cleanup});
            }
            if (result.failed_cleanup > 0) {
                try aw.writer.print(", {d} worktree cleanup failed", .{result.failed_cleanup});
            }
        }
        try aw.writer.writeByte('\n');
        Io.File.stdout().writeStreamingAll(io, aw.written()) catch {};
    }
}

const StopSummary = struct {
    stopped: usize = 0,
    cleaned: usize = 0,
    deferred_cleanup: usize = 0,
    failed_cleanup: usize = 0,
};

fn stopListedPeers(hub: *hub_mod.AgentHub, peers: []const hub_mod.PeerInfo, target: ?[]const u8, clean_worktrees: bool) !StopSummary {
    var result: StopSummary = .{};
    for (peers) |p| {
        if (target) |name| if (!std.mem.eql(u8, p.name, name)) continue;
        const outcome = try hub.stopPeer(p.name, clean_worktrees);
        if (outcome.signaled) result.stopped += 1;
        switch (outcome.cleanup) {
            .none => {},
            .removed => result.cleaned += 1,
            .deferred_startup => result.deferred_cleanup += 1,
            .failed => result.failed_cleanup += 1,
        }
    }
    return result;
}

pub fn readAllStdin(gpa: std.mem.Allocator, io: Io) ![]u8 {
    var rbuf: [4096]u8 = undefined;
    var freader = Io.File.stdin().reader(io, &rbuf);
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    _ = try freader.interface.streamRemaining(&aw.writer);
    return try aw.toOwnedSlice();
}

test "named stop handles registration after listing a pending peer" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const badger = @import("root.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bus = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(bus);
    var hooks = badger.hooks.HookRegistry.init(gpa, io);
    defer hooks.deinit();
    var mcp = badger.mcp.McpManager.init(gpa, io);
    defer mcp.deinit();
    var plugins = badger.plugins.PluginManager.init(gpa, io);
    defer plugins.deinit();
    var hub = try hub_mod.AgentHub.init(gpa, io, bus, "badger", .{}, &hooks, &mcp, &plugins);
    defer hub.deinit();

    try tmp.dir.writeFile(io, .{
        .sub_path = "peers/reviewer.json",
        .data = "{\"name\":\"reviewer\",\"pid\":0,\"status\":\"running\",\"reservation\":\"launch\"}",
    });
    var peers = try hub.listPeers();
    defer {
        for (peers.items) |*peer| peer.deinit(gpa);
        peers.deinit(gpa);
    }
    try std.testing.expectEqual(1, peers.items.len);
    try std.testing.expect(peers.items[0].pending_registration != null);

    var worker = try std.process.spawn(io, .{ .argv = &.{ "/bin/sleep", "5" } });
    defer worker.kill(io);
    const registered = try std.fmt.allocPrint(gpa, "{{\"name\":\"reviewer\",\"pid\":{d},\"status\":\"running\"}}", .{worker.id.?});
    defer gpa.free(registered);
    try tmp.dir.writeFile(io, .{ .sub_path = "peers/reviewer.json", .data = registered });

    const result = try stopListedPeers(&hub, peers.items, "reviewer", false);
    try std.testing.expectEqual(1, result.stopped);
    const term = try worker.wait(io);
    try std.testing.expect(term == .signal and term.signal == .TERM);
}

test "isPidAlive returns true for current process and false for invalid pid" {
    try std.testing.expect(isPidAlive(hub_mod.currentPid()));
    try std.testing.expect(!isPidAlive(0));
    try std.testing.expect(!isPidAlive(-1));
}
