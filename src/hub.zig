const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");
const hooks = @import("hooks.zig");
const mcp = @import("mcp.zig");
const plugins = @import("plugins.zig");
const session = @import("session.zig");
const fs_append = @import("fs_append.zig");
const peer_spawn = @import("peer_spawn.zig");
const KeyRelay = @import("peer_credential.zig").KeyRelay;

pub const PeerStatus = enum {
    running,
    idle,
    done,
    failed,

    pub fn asString(self: PeerStatus) []const u8 {
        return switch (self) {
            .running => "running",
            .idle => "idle",
            .done => "done",
            .failed => "failed",
        };
    }

    pub fn fromString(s: []const u8) PeerStatus {
        if (std.mem.eql(u8, s, "running")) return .running;
        if (std.mem.eql(u8, s, "idle")) return .idle;
        if (std.mem.eql(u8, s, "done")) return .done;
        return .failed;
    }
};

pub const PeerMessage = struct {
    from: []u8,
    to: []u8,
    body: []u8,

    pub fn deinit(self: *PeerMessage, gpa: std.mem.Allocator) void {
        gpa.free(self.from);
        gpa.free(self.to);
        gpa.free(self.body);
    }
};

pub const PeerInfo = struct {
    name: []u8,
    pid: i64,
    model: []u8,
    status: PeerStatus,
    unread: usize,
    restartable: bool = false,
    worktree: ?[]u8 = null,
    branch: ?[]u8 = null,

    pub fn deinit(self: *PeerInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.model);
        if (self.worktree) |w| gpa.free(w);
        if (self.branch) |b| gpa.free(b);
    }
};

pub const WorktreeInfo = struct {
    path: []u8,
    branch: []u8,

    pub fn deinit(self: *WorktreeInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
        gpa.free(self.branch);
    }
};

/// Creates a dedicated git worktree for a sibling peer at
/// `<repo>/.badger/sessions/<session_id>/worktrees/<peer_name>` on branch `badger/<session_id>/<peer_name>`.
/// Returns `null` if the current directory is not a git repository or git worktree creation fails.
pub fn createPeerWorktree(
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
        return .{ .path = wt_path, .branch = branch };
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
    return .{ .path = wt_path, .branch = branch };
}

pub fn removePeerWorktree(gpa: std.mem.Allocator, io: Io, wt_path: []const u8) void {
    if (std.process.run(gpa, io, .{
        .argv = &.{ "git", "worktree", "remove", "--force", wt_path },
    })) |res| {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    } else |_| {}
}

pub const BusEvent = struct {
    kind: []u8, // "spawn" | "tool" | "msg" | "status"
    agent: []u8,
    target: []u8,
    text: []u8,
    is_error: bool = false,

    pub fn deinit(self: *BusEvent, gpa: std.mem.Allocator) void {
        gpa.free(self.kind);
        gpa.free(self.agent);
        gpa.free(self.target);
        gpa.free(self.text);
    }
};

pub const EventCallback = *const fn (ctx: ?*anyopaque, ev: BusEvent) void;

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

pub const AgentHub = struct {
    gpa: std.mem.Allocator,
    io: Io,
    bus_dir: []u8,
    session_id: []u8 = &.{},
    session_root: ?[]u8 = null,
    self_exe: []u8,
    cwd: []u8 = &.{},
    owns_bus: bool = true,
    spawn_mode: SpawnMode = .headless,
    environ: ?*const std.process.Environ.Map = null,
    cli_key: ?[]const u8 = null,
    provider_config: types.ProviderConfig,
    hook_reg: *hooks.HookRegistry,
    mcp_mgr: *mcp.McpManager,
    plugin_mgr: *plugins.PluginManager,
    max_peers: usize = 8,

    mutex: Io.Mutex = .init,
    seq: std.atomic.Value(u64) = .init(1),
    children: std.ArrayList(std.process.Child) = .empty,
    traces: std.ArrayList(types.ToolTrace) = .empty,

    // Event watcher for live cross-process UI display
    event_poll_mutex: Io.Mutex = .init,
    events_offset: u64 = 0,
    local_agent_name: ?[]u8 = null,
    watcher_stop: Io.Event = .unset,
    watcher_thread: ?std.Thread = null,
    event_ctx: ?*anyopaque = null,
    event_cb: ?EventCallback = null,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        bus_dir: []const u8,
        self_exe: []const u8,
        provider_config: types.ProviderConfig,
        hook_reg: *hooks.HookRegistry,
        mcp_mgr: *mcp.McpManager,
        plugin_mgr: *plugins.PluginManager,
    ) !AgentHub {
        const dir_dup = try gpa.dupe(u8, bus_dir);
        errdefer gpa.free(dir_dup);
        const exe_dup = try gpa.dupe(u8, self_exe);
        errdefer gpa.free(exe_dup);

        try ensureSubdir(gpa, io, dir_dup, "peers");
        try ensureSubdir(gpa, io, dir_dup, "inbox");

        return .{
            .gpa = gpa,
            .io = io,
            .bus_dir = dir_dup,
            .self_exe = exe_dup,
            .provider_config = provider_config,
            .hook_reg = hook_reg,
            .mcp_mgr = mcp_mgr,
            .plugin_mgr = plugin_mgr,
        };
    }

    pub fn deinit(self: *AgentHub) void {
        self.stopEventWatcher();
        self.shutdownChildren();

        if (self.local_agent_name) |name| self.gpa.free(name);

        for (self.traces.items) |*t| t.deinit(self.gpa);
        self.traces.deinit(self.gpa);

        self.gpa.free(self.bus_dir);
        self.gpa.free(self.self_exe);
        if (self.cwd.len > 0) self.gpa.free(self.cwd);
        if (self.session_id.len > 0) self.gpa.free(self.session_id);
        if (self.session_root) |root| self.gpa.free(root);
    }

    /// The bus is transport only. By default transcripts belong to the named
    /// session in this cwd, even if the caller supplies a custom bus.
    pub fn setSession(self: *AgentHub, sid: []const u8, explicit_root: ?[]const u8) !void {
        const id = try self.gpa.dupe(u8, sid);
        errdefer self.gpa.free(id);
        const root = if (sid.len > 0) blk: {
            const default_root = if (explicit_root == null) try session.sessionDirPath(self.gpa, sid) else null;
            defer if (default_root) |path| self.gpa.free(path);
            const path = explicit_root orelse default_root.?;
            if (std.fs.path.isAbsolute(path)) break :blk try self.gpa.dupe(u8, path);
            const cwd = try std.process.currentPathAlloc(self.io, self.gpa);
            defer self.gpa.free(cwd);
            // The root may not exist yet (e.g. a custom bus and a new session).
            break :blk try std.fs.path.join(self.gpa, &.{ cwd, path });
        } else null;
        if (self.session_id.len > 0) self.gpa.free(self.session_id);
        if (self.session_root) |path| self.gpa.free(path);
        self.session_id = id;
        self.session_root = root;
    }

    pub fn appendRoomMessage(self: *AgentHub, from: []const u8, to: []const u8, body: []const u8) void {
        const root = self.session_root orelse return;
        session.appendRoomMessageAt(self.gpa, self.io, root, from, to, body) catch {};
    }

    pub fn setCwd(self: *AgentHub, path: []const u8) !void {
        if (self.cwd.len > 0) self.gpa.free(self.cwd);
        self.cwd = try self.gpa.dupe(u8, path);
    }

    pub fn hasUnreadMessages(self: *AgentHub, agent_name: []const u8) bool {
        return self.countInbox(agent_name) > 0;
    }

    pub fn signalShutdown(self: *AgentHub) void {
        const path = std.fmt.allocPrint(self.gpa, "{s}/shutdown", .{self.bus_dir}) catch return;
        defer self.gpa.free(path);
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = "1\n" }) catch {};
    }

    pub fn clearShutdown(self: *AgentHub) !void {
        const path = try std.fs.path.join(self.gpa, &.{ self.bus_dir, "shutdown" });
        defer self.gpa.free(path);
        Io.Dir.cwd().deleteFile(self.io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    pub fn isShutdownSignaled(self: *AgentHub) bool {
        const path = std.fmt.allocPrint(self.gpa, "{s}/shutdown", .{self.bus_dir}) catch return false;
        defer self.gpa.free(path);
        const f = Io.Dir.cwd().openFile(self.io, path, .{}) catch return false;
        f.close(self.io);
        return true;
    }

    pub fn shutdownChildren(self: *AgentHub) void {
        if (self.owns_bus) {
            self.signalShutdown();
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

    pub fn startEventWatcher(self: *AgentHub, local_agent_name: []const u8, ctx: ?*anyopaque, cb: EventCallback) !void {
        std.debug.assert(self.watcher_thread == null);
        const name = try self.gpa.dupe(u8, local_agent_name);
        errdefer self.gpa.free(name);

        self.event_poll_mutex.lockUncancelable(self.io);
        defer self.event_poll_mutex.unlock(self.io);
        self.watcher_stop.reset();
        self.watcher_thread = try std.Thread.spawn(.{}, watcherLoop, .{self});
        if (self.local_agent_name) |old| self.gpa.free(old);
        self.local_agent_name = name;
        self.event_ctx = ctx;
        self.event_cb = cb;
    }

    pub fn stopEventWatcher(self: *AgentHub) void {
        if (self.watcher_thread) |th| {
            self.watcher_stop.set(self.io);
            th.join();
            self.watcher_thread = null;
        }
    }

    fn watcherLoop(self: *AgentHub) void {
        while (!self.watcher_stop.isSet()) {
            self.pollEvents();
            // Poll at the same cadence, but let shutdown interrupt the wait.
            self.watcher_stop.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(80), .clock = .awake } }) catch {};
        }
        self.pollEvents();
    }

    pub fn pollEvents(self: *AgentHub) void {
        // Foreground refreshes and the watcher share one cursor.
        self.event_poll_mutex.lockUncancelable(self.io);
        defer self.event_poll_mutex.unlock(self.io);
        self.tailEvents(self.local_agent_name, false);
    }

    /// Restore all historical tool traces without displaying historical bus events.
    /// Call on a new hub, before starting its watcher.
    pub fn restoreEvents(self: *AgentHub, local_agent_name: []const u8) void {
        self.tailEvents(local_agent_name, true);
    }

    fn tailEvents(self: *AgentHub, local_agent_name: ?[]const u8, restoring: bool) void {
        const path = std.fs.path.join(self.gpa, &.{ self.bus_dir, "events.jsonl" }) catch return;
        defer self.gpa.free(path);
        const file = Io.Dir.cwd().openFile(self.io, path, .{}) catch return;
        defer file.close(self.io);

        var read_buf: [4096]u8 = undefined;
        var reader = file.reader(self.io, &read_buf);
        reader.seekTo(self.events_offset) catch return;

        var line: Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();
        while (true) {
            line.clearRetainingCapacity();
            // EOF without a newline leaves the offset at the start of the line.
            _ = reader.interface.streamDelimiter(&line.writer, '\n') catch return;
            reader.interface.toss(1);
            self.events_offset = reader.logicalPos();
            self.consumeEvent(line.written(), local_agent_name, restoring);
        }
    }

    fn consumeEvent(
        self: *AgentHub,
        raw: []const u8,
        local_agent_name: ?[]const u8,
        restoring: bool,
    ) void {
        // A torn append can be followed immediately by a complete append. In
        // that case the newline-delimited buffer contains both records and the
        // full parse fails. Try each later object boundary so the valid suffix
        // is not swallowed with the torn prefix.
        if (self.consumeEventRecord(raw, local_agent_name, restoring)) return;
        var start: usize = 1;
        while (std.mem.indexOfScalarPos(u8, raw, start, '{')) |pos| {
            if (self.consumeEventRecord(raw[pos..], local_agent_name, restoring)) return;
            start = pos + 1;
        }
    }

    fn consumeEventRecord(
        self: *AgentHub,
        raw: []const u8,
        local_agent_name: ?[]const u8,
        restoring: bool,
    ) bool {
        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, raw, .{}) catch return false;
        defer parsed.deinit();
        if (parsed.value != .object) return true;
        const obj = parsed.value.object;

        const kind = getJsonStr(obj, "kind") orelse return true;
        const agent = getJsonStr(obj, "agent") orelse return true;
        const target = getJsonStr(obj, "target") orelse "";
        const text = getJsonStr(obj, "text") orelse "";
        const is_err = if (obj.get("is_error")) |v| (v == .bool and v.bool) else false;

        // Local tool calls are already recorded by Agent.runTurn during live
        // operation. Historical replay has no in-memory trace yet, so it must
        // retain the local agent's entries too.
        const local = if (local_agent_name) |name| std.mem.eql(u8, agent, name) else false;
        if (std.mem.eql(u8, kind, "tool") and (restoring or !local)) {
            const full = getJsonStr(obj, "full_output") orelse text;
            self.recordTrace(agent, target, text, full, is_err);
        }

        if (!restoring) {
            if (self.event_cb) |cb| {
                const kind_dup = self.gpa.dupe(u8, kind) catch return true;
                defer self.gpa.free(kind_dup);
                const agent_dup = self.gpa.dupe(u8, agent) catch return true;
                defer self.gpa.free(agent_dup);
                const target_dup = self.gpa.dupe(u8, target) catch return true;
                defer self.gpa.free(target_dup);
                const text_dup = self.gpa.dupe(u8, text) catch return true;
                defer self.gpa.free(text_dup);
                cb(self.event_ctx, .{
                    .kind = kind_dup,
                    .agent = agent_dup,
                    .target = target_dup,
                    .text = text_dup,
                    .is_error = is_err,
                });
            }
        }
        return true;
    }

    pub fn publishEvent(
        self: *AgentHub,
        kind: []const u8,
        agent: []const u8,
        target: []const u8,
        text: []const u8,
        full_output: ?[]const u8,
        is_error: bool,
    ) void {
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        jw.beginObject() catch return;
        jw.objectField("kind") catch return;
        jw.write(kind) catch return;
        jw.objectField("agent") catch return;
        jw.write(agent) catch return;
        jw.objectField("target") catch return;
        jw.write(target) catch return;
        jw.objectField("text") catch return;
        jw.write(text) catch return;
        if (full_output) |fo| {
            const clipped = if (fo.len > 16384) fo[0..16384] else fo;
            jw.objectField("full_output") catch return;
            jw.write(clipped) catch return;
        }
        jw.objectField("is_error") catch return;
        jw.write(is_error) catch return;
        jw.endObject() catch return;

        aw.writer.writeByte('\n') catch return;

        const path = std.fs.path.join(self.gpa, &.{ self.bus_dir, "events.jsonl" }) catch return;
        defer self.gpa.free(path);
        fs_append.appendLineToFile(path, aw.written()) catch {};
    }

    pub fn recordTrace(
        self: *AgentHub,
        agent_name: []const u8,
        tool_name: []const u8,
        summary: []const u8,
        full_output: []const u8,
        is_error: bool,
    ) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const trace: types.ToolTrace = .{
            .agent_name = self.gpa.dupe(u8, agent_name) catch return,
            .name = self.gpa.dupe(u8, tool_name) catch return,
            .summary = self.gpa.dupe(u8, summary) catch return,
            .full_output = self.gpa.dupe(u8, full_output) catch return,
            .is_error = is_error,
        };
        self.traces.append(self.gpa, trace) catch {
            var t = trace;
            t.deinit(self.gpa);
        };
    }

    pub fn registerPeer(self: *AgentHub, name: []const u8, model: []const u8, status: PeerStatus) !void {
        // Ensure peer's inbox directory exists
        const inbox_dir = try std.fmt.allocPrint(self.gpa, "{s}/inbox/{s}", .{ self.bus_dir, name });
        defer self.gpa.free(inbox_dir);
        try Io.Dir.cwd().createDirPath(self.io, inbox_dir);

        try self.writePeerMeta(name, model, currentPid(), status, false);
    }

    pub fn setPeerStatus(self: *AgentHub, name: []const u8, model: []const u8, status: PeerStatus) void {
        self.writePeerMeta(name, model, currentPid(), status, false) catch {};
    }

    pub fn markPeerReadyToRestart(self: *AgentHub, name: []const u8, model: []const u8) void {
        self.writePeerMeta(name, model, currentPid(), .done, true) catch {};
    }

    pub fn markPeerStopped(self: *AgentHub, peer: PeerInfo) void {
        self.writePeerMeta(peer.name, peer.model, peer.pid, .done, false) catch {};
    }

    fn writePeerMeta(self: *AgentHub, name: []const u8, model: []const u8, pid: i64, status: PeerStatus, restartable: bool) !void {
        const path = try std.fmt.allocPrint(self.gpa, "{s}/peers/{s}.json", .{ self.bus_dir, name });
        defer self.gpa.free(path);

        // Preserve any existing worktree/branch metadata recorded when the peer was spawned
        var existing_wt: ?[]u8 = null;
        defer if (existing_wt) |w| self.gpa.free(w);
        var existing_br: ?[]u8 = null;
        defer if (existing_br) |b| self.gpa.free(b);
        if (Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(16 * 1024))) |raw| {
            defer self.gpa.free(raw);
            if (std.json.parseFromSlice(std.json.Value, self.gpa, raw, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (getJsonStr(parsed.value.object, "worktree")) |w| {
                        existing_wt = self.gpa.dupe(u8, w) catch null;
                    }
                    if (getJsonStr(parsed.value.object, "branch")) |b| {
                        existing_br = self.gpa.dupe(u8, b) catch null;
                    }
                }
            } else |_| {}
        } else |_| {}

        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(name);
        try jw.objectField("pid");
        try jw.write(pid);
        try jw.objectField("model");
        try jw.write(model);
        try jw.objectField("status");
        try jw.write(status.asString());
        if (restartable) {
            try jw.objectField("restartable");
            try jw.write(true);
        }
        if (existing_wt) |w| {
            try jw.objectField("worktree");
            try jw.write(w);
        }
        if (existing_br) |b| {
            try jw.objectField("branch");
            try jw.write(b);
        }
        try jw.endObject();

        try writeFileAtomic(self.gpa, self.io, path, aw.written());
    }

    pub fn setPeerWorktreeMeta(self: *AgentHub, name: []const u8, model: []const u8, status: PeerStatus, worktree: []const u8, branch: []const u8) !void {
        const inbox_dir = try std.fmt.allocPrint(self.gpa, "{s}/inbox/{s}", .{ self.bus_dir, name });
        defer self.gpa.free(inbox_dir);
        try Io.Dir.cwd().createDirPath(self.io, inbox_dir);

        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(name);
        try jw.objectField("pid");
        try jw.write(@as(i64, 0));
        try jw.objectField("model");
        try jw.write(model);
        try jw.objectField("status");
        try jw.write(status.asString());
        try jw.objectField("worktree");
        try jw.write(worktree);
        try jw.objectField("branch");
        try jw.write(branch);
        try jw.endObject();

        const path = try std.fmt.allocPrint(self.gpa, "{s}/peers/{s}.json", .{ self.bus_dir, name });
        defer self.gpa.free(path);
        try writeFileAtomic(self.gpa, self.io, path, aw.written());
    }

    pub fn peerSpawnSpec(self: *const AgentHub, name: []const u8, spawner: []const u8, task: []const u8, model: []const u8) peer_spawn.PeerSpawnSpec {
        return .{
            .exe = self.self_exe,
            .bus = self.bus_dir,
            .session_id = self.session_id,
            .session_root = self.session_root,
            .name = name,
            .spawner = spawner,
            .task = task,
            .provider = self.provider_config.preset,
            .base_url = self.provider_config.base_url,
            .model = model,
            .api_version = self.provider_config.api_version,
        };
    }

    pub fn spawnHeadlessPeer(self: *AgentHub, spec: peer_spawn.PeerSpawnSpec, key: ?[]const u8) !std.process.Child {
        var argv = try peer_spawn.buildPeerArgv(self.gpa, self.io, spec);
        defer argv.deinit(self.gpa);
        var env = if (key) |value| blk: {
            const parent = self.environ orelse return error.MissingPeerEnvironment;
            break :blk try peer_spawn.credentialEnv(self.gpa, parent, spec.provider, value);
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

    pub fn explicitPeerKey(self: *const AgentHub) ?[]const u8 {
        const key = self.cli_key orelse return null;
        // A /provider or /login change can replace the active credential.
        const active = self.provider_config.api_key;
        return if (active.ptr == key.ptr and active.len == key.len) key else null;
    }

    pub fn spawnPeerProcess(
        self: *AgentHub,
        spawner_name: []const u8,
        peer_name: []const u8,
        task: []const u8,
        model_override: ?[]const u8,
        system_prompt_override: ?[]const u8,
        use_worktree: bool,
    ) !void {
        // Validate peer name (safe filename characters)
        if (peer_name.len == 0 or peer_name.len > 48) return error.InvalidPeerName;
        for (peer_name) |c| {
            const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
            if (!ok) return error.InvalidPeerName;
        }

        // Check peer count and uniqueness
        var existing = try self.listPeers();
        defer {
            for (existing.items) |*p| p.deinit(self.gpa);
            existing.deinit(self.gpa);
        }
        if (existing.items.len >= self.max_peers) return error.MaxPeersReached;
        for (existing.items) |p| {
            if (std.mem.eql(u8, p.name, peer_name)) return error.PeerAlreadyExists;
        }

        // Optional git worktree isolation
        const base_cwd = if (self.cwd.len > 0) self.cwd else ".";
        var wt_info: ?WorktreeInfo = if (use_worktree)
            createPeerWorktree(self.gpa, self.io, base_cwd, self.session_id, peer_name)
        else
            null;
        defer if (wt_info) |*w| w.deinit(self.gpa);

        // Pre-create inbox & placeholder metadata so immediate send_message works before child finishes startup
        const model = model_override orelse self.provider_config.model;
        if (wt_info) |w| {
            try self.setPeerWorktreeMeta(peer_name, model, .running, w.path, w.branch);
        } else {
            try self.registerPeer(peer_name, model, .running);
        }

        var spec = self.peerSpawnSpec(peer_name, spawner_name, task, model);
        spec.worktree = if (wt_info) |w| w.path else null;
        spec.system_prompt = system_prompt_override;
        const key = self.explicitPeerKey();

        const child = if (self.spawn_mode == .headless)
            try self.spawnHeadlessPeer(spec, key)
        else
            try self.spawnTerminalPeer(spec, base_cwd, key) orelse return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.children.append(self.gpa, child);
    }

    /// Returns the GUI launcher to track, if the transport leaves one running.
    fn spawnTerminalPeer(self: *AgentHub, spec: peer_spawn.PeerSpawnSpec, base_cwd: []const u8, key: ?[]const u8) !?std.process.Child {
        var relay: ?KeyRelay = if (key != null) try KeyRelay.init(self.io) else null;
        defer if (relay) |*r| r.deinit(self.io);
        var interactive = spec;
        interactive.mode = .interactive;
        interactive.key_socket = if (relay) |*r| &r.path else null;
        var badger_args = try peer_spawn.buildPeerArgv(self.gpa, self.io, interactive);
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
            _ = child.wait(self.io) catch {};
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
        if (self.spawn_mode == .rex) {
            _ = child.wait(self.io) catch {};
        } else if (self.spawn_mode == .tmux) {
            _ = child.wait(self.io) catch {};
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

    pub fn sendMessage(self: *AgentHub, from: []const u8, to: []const u8, body: []const u8) !usize {
        try self.checkPeerMessageHook(from, to, body);
        var peers = try self.listPeers();
        defer {
            for (peers.items) |*p| p.deinit(self.gpa);
            peers.deinit(self.gpa);
        }

        const is_broadcast = std.mem.eql(u8, to, "*");
        var delivered: usize = 0;

        for (peers.items) |p| {
            if (is_broadcast) {
                if (std.mem.eql(u8, p.name, from)) continue;
            } else {
                if (!std.mem.eql(u8, p.name, to)) continue;
            }

            try self.deliverMessageFile(from, p.name, body, null);
            delivered += 1;
        }

        if (delivered > 0) self.recordPeerMessage(from, to, body);
        return delivered;
    }

    /// Queue a task for the existing process without spawning or changing its metadata.
    /// The receiving peer owns its transition to running.
    pub fn restartPeer(self: *AgentHub, from: []const u8, to: []const u8, task: []const u8) !i64 {
        if (to.len == 0 or std.mem.eql(u8, to, "*") or std.mem.eql(u8, from, to)) return error.InvalidRestartTarget;
        if (std.mem.trim(u8, task, " \t\r\n").len == 0) return error.EmptyRestartTask;
        if (self.isShutdownSignaled()) return error.SwarmShuttingDown;
        try self.checkPeerMessageHook(from, to, task);

        var peers = try self.listPeers();
        defer {
            for (peers.items) |*p| p.deinit(self.gpa);
            peers.deinit(self.gpa);
        }
        for (peers.items) |peer| {
            if (!std.mem.eql(u8, to, peer.name)) continue;
            if (peer.status != .done or !peer.restartable) return error.PeerNotRestartable;
            if (!isPidAlive(peer.pid)) return error.PeerNotAlive;
            if (peer.unread != 0) return error.PeerHasPendingWork;
            const body = try std.fmt.allocPrint(self.gpa, "New task for your existing peer session:\n{s}", .{task});
            defer self.gpa.free(body);
            try self.deliverMessageFile(from, peer.name, body, peer.pid);
            self.recordPeerMessage(from, peer.name, body);
            return peer.pid;
        }
        return error.PeerNotFound;
    }

    fn checkPeerMessageHook(self: *AgentHub, from: []const u8, to: []const u8, body: []const u8) !void {
        var dec: hooks.Decision = self.hook_reg.dispatch(.{
            .event = .peer_message,
            .agent_name = from,
            .peer_name = to,
            .message = body,
        }) catch .{ .allow = true };
        defer dec.deinit(self.gpa);
        if (!dec.allow) return error.BlockedByHook;
    }

    fn recordPeerMessage(self: *AgentHub, from: []const u8, to: []const u8, body: []const u8) void {
        self.appendRoomMessage(from, to, body);
        self.publishEvent("msg", from, to, body, body, false);
    }

    fn deliverMessageFile(self: *AgentHub, from: []const u8, to: []const u8, body: []const u8, target_pid: ?i64) !void {
        const inbox_dir = try std.fmt.allocPrint(self.gpa, "{s}/inbox/{s}", .{ self.bus_dir, to });
        defer self.gpa.free(inbox_dir);
        try Io.Dir.cwd().createDirPath(self.io, inbox_dir);

        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("from");
        try jw.write(from);
        try jw.objectField("to");
        try jw.write(to);
        try jw.objectField("body");
        try jw.write(body);
        if (target_pid) |pid| {
            try jw.objectField("target_pid");
            try jw.write(pid);
        }
        try jw.endObject();

        const ts = Io.Clock.real.now(self.io).nanoseconds;
        const n = self.seq.fetchAdd(1, .monotonic);
        const pid = currentPid();
        const msg_path = try std.fmt.allocPrint(self.gpa, "{s}/{d:0>20}-{d}-{d}.json", .{ inbox_dir, ts, pid, n });
        defer self.gpa.free(msg_path);

        try writeFileAtomic(self.gpa, self.io, msg_path, aw.written());
    }

    pub fn readMessages(self: *AgentHub, agent_name: []const u8, wait_ms: u32) !std.ArrayList(PeerMessage) {
        const deadline_ms: i64 = blk: {
            const now_ms: i64 = @intCast(@divTrunc(Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_ms));
            break :blk now_ms + @as(i64, wait_ms);
        };

        while (true) {
            var msgs = try self.drainInboxOnce(agent_name);
            if (msgs.items.len > 0 or wait_ms == 0) return msgs;
            msgs.deinit(self.gpa);

            if (self.isShutdownSignaled()) return .empty;

            const now_ms: i64 = @intCast(@divTrunc(Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_ms));
            if (now_ms >= deadline_ms) return .empty;

            Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(100), .clock = .awake }, self.io) catch {};
        }
    }

    fn drainInboxOnce(self: *AgentHub, agent_name: []const u8) !std.ArrayList(PeerMessage) {
        var out: std.ArrayList(PeerMessage) = .empty;
        errdefer {
            for (out.items) |*m| m.deinit(self.gpa);
            out.deinit(self.gpa);
        }

        const inbox_dir = try std.fmt.allocPrint(self.gpa, "{s}/inbox/{s}", .{ self.bus_dir, agent_name });
        defer self.gpa.free(inbox_dir);

        var dir = Io.Dir.cwd().openDir(self.io, inbox_dir, .{ .iterate = true }) catch return out;
        defer dir.close(self.io);

        var files: std.ArrayList([]u8) = .empty;
        defer {
            for (files.items) |f| self.gpa.free(f);
            files.deinit(self.gpa);
        }

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
            try files.append(self.gpa, try self.gpa.dupe(u8, entry.name));
        }

        if (files.items.len == 0) return out;

        std.mem.sort([]u8, files.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);

        for (files.items) |fname| {
            const fpath = try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ inbox_dir, fname });
            defer self.gpa.free(fpath);

            const raw = Io.Dir.cwd().readFileAlloc(self.io, fpath, self.gpa, .limited(256 * 1024)) catch continue;
            defer self.gpa.free(raw);
            Io.Dir.cwd().deleteFile(self.io, fpath) catch {};

            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, raw, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const obj = parsed.value.object;
            if (obj.get("target_pid")) |pid| {
                if (pid != .integer or pid.integer != currentPid()) continue;
            }

            const from = getJsonStr(obj, "from") orelse continue;
            const to = getJsonStr(obj, "to") orelse agent_name;
            const body = getJsonStr(obj, "body") orelse continue;

            try out.append(self.gpa, .{
                .from = try self.gpa.dupe(u8, from),
                .to = try self.gpa.dupe(u8, to),
                .body = try self.gpa.dupe(u8, body),
            });
        }

        return out;
    }

    pub fn listPeers(self: *AgentHub) !std.ArrayList(PeerInfo) {
        var out: std.ArrayList(PeerInfo) = .empty;
        errdefer {
            for (out.items) |*p| p.deinit(self.gpa);
            out.deinit(self.gpa);
        }

        const peers_dir = try std.fmt.allocPrint(self.gpa, "{s}/peers", .{self.bus_dir});
        defer self.gpa.free(peers_dir);

        var dir = Io.Dir.cwd().openDir(self.io, peers_dir, .{ .iterate = true }) catch return out;
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;

            const fpath = try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ peers_dir, entry.name });
            defer self.gpa.free(fpath);
            const raw = Io.Dir.cwd().readFileAlloc(self.io, fpath, self.gpa, .limited(32 * 1024)) catch continue;
            defer self.gpa.free(raw);

            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, raw, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const obj = parsed.value.object;

            const name = getJsonStr(obj, "name") orelse continue;
            const model = getJsonStr(obj, "model") orelse "";
            const status_s = getJsonStr(obj, "status") orelse "idle";
            const pid: i64 = if (obj.get("pid")) |pv| (if (pv == .integer) pv.integer else 0) else 0;

            const unread = self.countInbox(name);
            const wt_s = getJsonStr(obj, "worktree");
            const br_s = getJsonStr(obj, "branch");
            try out.append(self.gpa, .{
                .name = try self.gpa.dupe(u8, name),
                .pid = pid,
                .model = try self.gpa.dupe(u8, model),
                .status = PeerStatus.fromString(status_s),
                .unread = unread,
                .restartable = if (obj.get("restartable")) |v| v == .bool and v.bool else false,
                .worktree = if (wt_s) |w| try self.gpa.dupe(u8, w) else null,
                .branch = if (br_s) |b| try self.gpa.dupe(u8, b) else null,
            });
        }

        std.mem.sort(PeerInfo, out.items, {}, struct {
            fn lt(_: void, a: PeerInfo, b: PeerInfo) bool {
                if (std.mem.eql(u8, a.name, "main")) return true;
                if (std.mem.eql(u8, b.name, "main")) return false;
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lt);

        return out;
    }

    fn countInbox(self: *AgentHub, name: []const u8) usize {
        const inbox_dir = std.fmt.allocPrint(self.gpa, "{s}/inbox/{s}", .{ self.bus_dir, name }) catch return 0;
        defer self.gpa.free(inbox_dir);

        var dir = Io.Dir.cwd().openDir(self.io, inbox_dir, .{ .iterate = true }) catch return 0;
        defer dir.close(self.io);

        var n: usize = 0;
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".json")) n += 1;
        }
        return n;
    }

    pub fn listAgentsFormatted(self: *AgentHub, gpa: std.mem.Allocator) ![]u8 {
        var peers = try self.listPeers();
        defer {
            for (peers.items) |*p| p.deinit(self.gpa);
            peers.deinit(self.gpa);
        }

        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (peers.items) |p| {
            try aw.writer.print("- {s} (pid {d}) [{s}] model={s} unread={d}\n", .{
                p.name,
                p.pid,
                p.status.asString(),
                p.model,
                p.unread,
            });
        }
        if (peers.items.len == 0) {
            try aw.writer.writeAll("(no peers registered)\n");
        }
        return aw.toOwnedSlice();
    }
};

fn ensureSubdir(gpa: std.mem.Allocator, io: Io, base: []const u8, sub: []const u8) !void {
    const p = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ base, sub });
    defer gpa.free(p);
    try Io.Dir.cwd().createDirPath(io, p);
}

fn writeFileAtomic(gpa: std.mem.Allocator, io: Io, path: []const u8, data: []const u8) !void {
    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp.{d}", .{ path, currentPid() });
    defer gpa.free(tmp);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = data });
    Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), path, io) catch {
        // Fallback if rename fails across filesystems
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
        Io.Dir.cwd().deleteFile(io, tmp) catch {};
    };
}

fn getJsonStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn currentPid() i64 {
    return if (@import("builtin").os.tag == .linux)
        @intCast(std.os.linux.getpid())
    else
        @intCast(std.c.getpid());
}

pub fn isPidAlive(pid: i64) bool {
    if (pid <= 0) return false;
    if (@import("builtin").os.tag == .windows) return true;
    const process_id = std.math.cast(std.posix.pid_t, pid) orelse return false;
    std.posix.kill(process_id, @fromBackingInt(@intCast(0))) catch |err| return err == error.PermissionDenied;
    return true;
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

test "AgentHub IPC bus delivers direct and broadcast messages between peers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var hr = hooks.HookRegistry.init(gpa, io);
    defer hr.deinit();
    var mm = mcp.McpManager.init(gpa, io);
    defer mm.deinit();
    var pm = plugins.PluginManager.init(gpa, io);
    defer pm.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A standalone bus named 'bus' does not imply a session transcript.
    const test_bus = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    defer gpa.free(test_bus);
    var hub = try AgentHub.init(gpa, io, test_bus, "badger", .{}, &hr, &mm, &pm);
    defer hub.deinit();
    try hub.setSession("", null);

    try hub.registerPeer("main", "test-model", .running);
    try hub.registerPeer("reviewer", "test-model", .running);
    try hub.registerPeer("tester", "test-model", .idle);

    const n1 = try hub.sendMessage("main", "reviewer", "please check src/main.zig");
    try std.testing.expectEqual(@as(usize, 1), n1);

    const n2 = try hub.sendMessage("reviewer", "*", "looks clean!");
    try std.testing.expectEqual(@as(usize, 2), n2);

    var rev_msgs = try hub.readMessages("reviewer", 0);
    defer {
        for (rev_msgs.items) |*m| m.deinit(gpa);
        rev_msgs.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 1), rev_msgs.items.len);
    try std.testing.expectEqualStrings("main", rev_msgs.items[0].from);

    var tester_msgs = try hub.readMessages("tester", 0);
    defer {
        for (tester_msgs.items) |*m| m.deinit(gpa);
        tester_msgs.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 1), tester_msgs.items.len);
    try std.testing.expectEqualStrings("looks clean!", tester_msgs.items[0].body);
    try std.testing.expect(hub.peerSpawnSpec("worker", "main", "task", "test-model").session_root == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "room.jsonl", .{}));
}

test "event watcher delivers pending events once across stops and restarts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var hr = hooks.HookRegistry.init(gpa, io);
    defer hr.deinit();
    var mm = mcp.McpManager.init(gpa, io);
    defer mm.deinit();
    var pm = plugins.PluginManager.init(gpa, io);
    defer pm.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bus = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    defer gpa.free(bus);

    const Observer = struct {
        io: Io,
        notified: Io.Event = .unset,
        calls: usize = 0,

        fn receive(ctx: ?*anyopaque, _: BusEvent) void {
            const observer: *@This() = @ptrCast(@alignCast(ctx.?));
            observer.calls += 1;
            observer.notified.set(observer.io);
        }
    };
    var observer: Observer = .{ .io = io };
    var hub = try AgentHub.init(gpa, io, bus, "badger", .{}, &hr, &mm, &pm);
    defer hub.deinit();

    try hub.startEventWatcher("main", &observer, Observer.receive);
    hub.publishEvent("msg", "peer", "main", "live", null, false);
    try observer.notified.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    hub.publishEvent("msg", "peer", "main", "before stop", null, false);
    hub.stopEventWatcher();
    try std.testing.expectEqual(2, observer.calls);

    hub.publishEvent("msg", "peer", "main", "while stopped", null, false);
    hub.stopEventWatcher();
    try std.testing.expectEqual(2, observer.calls);
    try hub.startEventWatcher("main", &observer, Observer.receive);
    hub.pollEvents();
    hub.stopEventWatcher();
    try std.testing.expectEqual(3, observer.calls);
}

test "restartPeer queues work only for a live completed sibling at the recorded PID" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var hr = hooks.HookRegistry.init(gpa, io);
    defer hr.deinit();
    var mm = mcp.McpManager.init(gpa, io);
    defer mm.deinit();
    var pm = plugins.PluginManager.init(gpa, io);
    defer pm.deinit();

    const bus = ".zig-cache/test-restart-peer";
    Io.Dir.cwd().deleteTree(io, bus) catch {};
    defer Io.Dir.cwd().deleteTree(io, bus) catch {};
    var hub = try AgentHub.init(gpa, io, bus, "badger", .{}, &hr, &mm, &pm);
    defer hub.deinit();

    try hub.registerPeer("reviewer", "test-model", .running);
    try std.testing.expectError(error.PeerNotRestartable, hub.restartPeer("main", "reviewer", "Review again"));
    hub.setPeerStatus("reviewer", "test-model", .done);
    try std.testing.expectError(error.PeerNotRestartable, hub.restartPeer("main", "reviewer", "Review again"));
    try hub.writePeerMeta("reviewer", "test-model", 0, .done, true);
    try std.testing.expectError(error.PeerNotAlive, hub.restartPeer("main", "reviewer", "Review again"));
    hub.markPeerReadyToRestart("reviewer", "test-model");
    try std.testing.expectError(error.InvalidRestartTarget, hub.restartPeer("reviewer", "reviewer", "Review again"));
    try std.testing.expectError(error.EmptyRestartTask, hub.restartPeer("main", "reviewer", "\n "));
    try std.testing.expectEqual(currentPid(), try hub.restartPeer("main", "reviewer", "Review again"));
    try std.testing.expectError(error.PeerHasPendingWork, hub.restartPeer("main", "reviewer", "Duplicate"));

    // Old requests addressed to a different process must not be delivered.
    try hub.deliverMessageFile("main", "reviewer", "Stale request", currentPid() + 1);
    var messages = try hub.readMessages("reviewer", 0);
    defer {
        for (messages.items) |*m| m.deinit(gpa);
        messages.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    try std.testing.expectEqualStrings("main", messages.items[0].from);
    try std.testing.expect(std.mem.endsWith(u8, messages.items[0].body, "Review again"));
}
