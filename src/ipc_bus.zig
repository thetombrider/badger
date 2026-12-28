const std = @import("std");
const Io = std.Io;
const fs_atomic = @import("fs_atomic.zig");
const types = @import("types.zig");
const session = @import("session.zig");
const fs_append = @import("fs_append.zig");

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
    pending_registration: ?[]u8 = null,
    restartable: bool = false,
    worktree: ?[]u8 = null,
    branch: ?[]u8 = null,

    pub fn deinit(self: *PeerInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.model);
        if (self.pending_registration) |id| gpa.free(id);
        if (self.worktree) |w| gpa.free(w);
        if (self.branch) |b| gpa.free(b);
    }
};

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

/// Called under the metadata lock so a worktree cannot be reused during removal.
pub const WorktreeRemover = *const fn (std.mem.Allocator, Io, []const u8) bool;

pub const MessagePolicy = struct {
    ctx: *anyopaque,
    check: *const fn (*anyopaque, from: []const u8, to: []const u8, body: []const u8) anyerror!void,
};

pub fn validatePeerName(name: []const u8) !void {
    if (name.len == 0 or name.len > 48) return error.InvalidPeerName;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidPeerName;
    }
}

pub const IpcBus = struct {
    gpa: std.mem.Allocator,
    io: Io,
    bus_dir: []u8,
    session_id: []u8 = &.{},
    session_root: ?[]u8 = null,
    owns_bus: bool = true,

    mutex: Io.Mutex = .init,
    seq: std.atomic.Value(u64) = .init(1),
    traces: std.ArrayList(types.ToolTrace) = .empty,

    // Event watcher for live cross-process UI display
    event_poll_mutex: Io.Mutex = .init,
    events_offset: u64 = 0,
    local_agent_name: ?[]u8 = null,
    watcher_stop: Io.Event = .unset,
    watcher_thread: ?std.Thread = null,
    event_ctx: ?*anyopaque = null,
    event_cb: ?EventCallback = null,

    pub fn init(gpa: std.mem.Allocator, io: Io, bus_dir: []const u8) !IpcBus {
        const dir_dup = try gpa.dupe(u8, bus_dir);
        errdefer gpa.free(dir_dup);

        try ensureSubdir(gpa, io, dir_dup, "peers");
        try ensureSubdir(gpa, io, dir_dup, "inbox");

        return .{
            .gpa = gpa,
            .io = io,
            .bus_dir = dir_dup,
        };
    }

    pub fn deinit(self: *IpcBus) void {
        self.stopEventWatcher();
        if (self.owns_bus) self.signalShutdown();

        if (self.local_agent_name) |name| self.gpa.free(name);

        for (self.traces.items) |*t| t.deinit(self.gpa);
        self.traces.deinit(self.gpa);

        self.gpa.free(self.bus_dir);
        if (self.session_id.len > 0) self.gpa.free(self.session_id);
        if (self.session_root) |root| self.gpa.free(root);
    }

    /// The bus is transport only. By default transcripts belong to the named
    /// session in this cwd, even if the caller supplies a custom bus.
    pub fn setSession(self: *IpcBus, sid: []const u8, explicit_root: ?[]const u8) !void {
        const id = try self.gpa.dupe(u8, sid);
        errdefer self.gpa.free(id);

        var persisted_root: ?[]u8 = null;
        if (sid.len > 0 and explicit_root == null) {
            persisted_root = try session.loadRoomRoot(self.gpa, self.io, sid);
        }
        defer if (persisted_root) |path| self.gpa.free(path);

        const root = if (sid.len > 0) blk: {
            const default_root = if (explicit_root == null and persisted_root == null)
                try session.sessionDirPath(self.gpa, sid)
            else
                null;
            defer if (default_root) |path| self.gpa.free(path);
            const path = explicit_root orelse persisted_root orelse default_root.?;
            if (std.fs.path.isAbsolute(path)) {
                if (explicit_root != null and self.owns_bus) try session.saveRoomRoot(self.gpa, self.io, sid, path);
                break :blk try self.gpa.dupe(u8, path);
            }
            const cwd = try std.process.currentPathAlloc(self.io, self.gpa);
            defer self.gpa.free(cwd);
            // The root may not exist yet (e.g. a custom bus and a new session).
            const resolved = try std.fs.path.join(self.gpa, &.{ cwd, path });
            errdefer self.gpa.free(resolved);
            if (explicit_root != null and self.owns_bus) try session.saveRoomRoot(self.gpa, self.io, sid, resolved);
            break :blk resolved;
        } else null;
        if (self.session_id.len > 0) self.gpa.free(self.session_id);
        if (self.session_root) |path| self.gpa.free(path);
        self.session_id = id;
        self.session_root = root;
    }

    pub fn appendRoomMessage(self: *IpcBus, from: []const u8, to: []const u8, body: []const u8) void {
        const root = self.session_root orelse return;
        session.appendRoomMessageAt(self.gpa, self.io, root, from, to, body) catch {};
    }

    pub fn hasUnreadMessages(self: *IpcBus, agent_name: []const u8) bool {
        return self.countInbox(agent_name) > 0;
    }

    pub fn signalShutdown(self: *IpcBus) void {
        const path = std.fmt.allocPrint(self.gpa, "{s}/shutdown", .{self.bus_dir}) catch return;
        defer self.gpa.free(path);
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = "1\n" }) catch {};
    }

    pub fn clearShutdown(self: *IpcBus) !void {
        const path = try std.fs.path.join(self.gpa, &.{ self.bus_dir, "shutdown" });
        defer self.gpa.free(path);
        Io.Dir.cwd().deleteFile(self.io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    pub fn isShutdownSignaled(self: *IpcBus) bool {
        const path = std.fmt.allocPrint(self.gpa, "{s}/shutdown", .{self.bus_dir}) catch return false;
        defer self.gpa.free(path);
        const f = Io.Dir.cwd().openFile(self.io, path, .{}) catch return false;
        f.close(self.io);
        return true;
    }

    pub fn startEventWatcher(self: *IpcBus, local_agent_name: []const u8, ctx: ?*anyopaque, cb: EventCallback) !void {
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

    pub fn stopEventWatcher(self: *IpcBus) void {
        if (self.watcher_thread) |th| {
            self.watcher_stop.set(self.io);
            th.join();
            self.watcher_thread = null;
        }
    }

    fn watcherLoop(self: *IpcBus) void {
        while (!self.watcher_stop.isSet()) {
            self.pollEvents();
            // Poll at the same cadence, but let shutdown interrupt the wait.
            self.watcher_stop.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(80), .clock = .awake } }) catch {};
        }
        self.pollEvents();
    }

    pub fn pollEvents(self: *IpcBus) void {
        // Foreground refreshes and the watcher share one cursor.
        self.event_poll_mutex.lockUncancelable(self.io);
        defer self.event_poll_mutex.unlock(self.io);
        self.tailEvents(self.local_agent_name, false);
    }

    /// Restore all historical tool traces without displaying historical bus events.
    /// Call on a new hub, before starting its watcher.
    pub fn restoreEvents(self: *IpcBus, local_agent_name: []const u8) void {
        self.tailEvents(local_agent_name, true);
    }

    fn tailEvents(self: *IpcBus, local_agent_name: ?[]const u8, restoring: bool) void {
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
        self: *IpcBus,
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
        self: *IpcBus,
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
        self: *IpcBus,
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
        self: *IpcBus,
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

    pub fn registerPeer(self: *IpcBus, name: []const u8, model: []const u8, status: PeerStatus) !void {
        try self.ensurePeerInbox(name);
        try self.writePeerMeta(name, model, currentPid(), status, false);
    }

    pub fn setPeerStatus(self: *IpcBus, name: []const u8, model: []const u8, status: PeerStatus) void {
        self.writePeerMeta(name, model, currentPid(), status, false) catch {};
    }

    pub fn markPeerReadyToRestart(self: *IpcBus, name: []const u8, model: []const u8) void {
        self.writePeerMeta(name, model, currentPid(), .done, true) catch {};
    }

    fn ensurePeerInbox(self: *IpcBus, name: []const u8) !void {
        const inbox_dir = try std.fmt.allocPrint(self.gpa, "{s}/inbox/{s}", .{ self.bus_dir, name });
        defer self.gpa.free(inbox_dir);
        try Io.Dir.cwd().createDirPath(self.io, inbox_dir);
    }

    fn peerMetaPath(self: *IpcBus, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.gpa, "{s}/peers/{s}.json", .{ self.bus_dir, name });
    }

    // Lock a stable file, not the metadata file (which writers replace).
    // Close releases the lock. Never hold it while launching or waiting for a peer.
    fn lockPeerMetadata(self: *IpcBus) !Io.File {
        const path = try std.fmt.allocPrint(self.gpa, "{s}/peers/.lock", .{self.bus_dir});
        defer self.gpa.free(path);
        return Io.Dir.cwd().createFile(self.io, path, .{ .truncate = false, .lock = .exclusive });
    }

    fn readPeerMeta(self: *IpcBus, path: []const u8) !std.json.Parsed(std.json.Value) {
        const raw = try Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(32 * 1024));
        defer self.gpa.free(raw);
        return std.json.parseFromSlice(std.json.Value, self.gpa, raw, .{ .allocate = .alloc_always });
    }

    const PeerMetaOptions = struct {
        restartable: bool = false,
        worktree: ?[]const u8 = null,
        branch: ?[]const u8 = null,
        reservation: ?[]const u8 = null,
        startup_pid: i64 = 0,
    };

    fn writePeerMeta(self: *IpcBus, name: []const u8, model: []const u8, pid: i64, status: PeerStatus, restartable: bool) !void {
        const lock = try self.lockPeerMetadata();
        defer lock.close(self.io);
        const path = try self.peerMetaPath(name);
        defer self.gpa.free(path);

        // A real registration replaces the reservation but keeps worktree metadata.
        var opts: PeerMetaOptions = .{ .restartable = restartable };
        const existing = self.readPeerMeta(path) catch null;
        defer if (existing) |parsed| parsed.deinit();
        if (existing) |parsed| {
            if (parsed.value == .object) {
                opts.worktree = getJsonStr(parsed.value.object, "worktree");
                opts.branch = getJsonStr(parsed.value.object, "branch");
            }
        }
        try self.writePeerMetaLocked(path, name, model, pid, status, opts);
    }

    fn writePeerMetaLocked(self: *IpcBus, path: []const u8, name: []const u8, model: []const u8, pid: i64, status: PeerStatus, opts: PeerMetaOptions) !void {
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
        if (opts.restartable) {
            try jw.objectField("restartable");
            try jw.write(true);
        }
        if (opts.worktree) |w| {
            try jw.objectField("worktree");
            try jw.write(w);
        }
        if (opts.branch) |b| {
            try jw.objectField("branch");
            try jw.write(b);
        }
        if (opts.reservation) |id| {
            try jw.objectField("reservation");
            try jw.write(id);
            if (opts.startup_pid != 0) {
                try jw.objectField("startup_pid");
                try jw.write(opts.startup_pid);
            }
        }
        try jw.endObject();
        try writeFileAtomic(self.gpa, self.io, path, aw.written());
    }

    pub fn setPeerWorktreeMeta(self: *IpcBus, name: []const u8, model: []const u8, status: PeerStatus, worktree: []const u8, branch: []const u8) !void {
        try self.ensurePeerInbox(name);
        const lock = try self.lockPeerMetadata();
        defer lock.close(self.io);
        const path = try self.peerMetaPath(name);
        defer self.gpa.free(path);
        try self.writePeerMetaLocked(path, name, model, 0, status, .{ .worktree = worktree, .branch = branch });
    }

    pub fn reservePeer(self: *IpcBus, name: []const u8, model: []const u8, reservation: []const u8, worktree: ?[]const u8, branch: ?[]const u8) !void {
        const path = try self.peerMetaPath(name);
        defer self.gpa.free(path);
        const lock = try self.lockPeerMetadata();
        defer lock.close(self.io);
        // Another process could have registered this name since listPeers.
        if (Io.Dir.cwd().access(self.io, path, .{})) |_| {
            return error.PeerAlreadyExists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        // A competing launch may have reused the path before rollback removed it.
        if (worktree) |wt| try Io.Dir.cwd().access(self.io, wt, .{});
        try self.ensurePeerInbox(name);
        try self.writePeerMetaLocked(path, name, model, 0, .running, .{ .reservation = reservation, .worktree = worktree, .branch = branch });
    }

    fn peerReservation(obj: std.json.ObjectMap) ?[]const u8 {
        const pid = obj.get("pid") orelse return null;
        if (pid != .integer or pid.integer != 0) return null;
        return getJsonStr(obj, "reservation");
    }

    pub fn rollbackPeerReservation(self: *IpcBus, name: []const u8, reservation: []const u8, remove_worktree: ?WorktreeRemover) void {
        const previous = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(previous);
        const path = self.peerMetaPath(name) catch return;
        defer self.gpa.free(path);
        const lock = self.lockPeerMetadata() catch return;
        defer lock.close(self.io);
        const parsed = self.readMatchingReservationLocked(path, reservation) catch return;
        defer parsed.deinit();
        const obj = parsed.value.object;
        const opts = peerWorktreeOptions(obj);
        if (opts.worktree) |wt| {
            const active = self.startupLockHeld(path) catch true;
            if (active or (remove_worktree != null and !remove_worktree.?(self.gpa, self.io, wt))) {
                // Revoke startup but keep the worktree reachable by stop --clean.
                self.writePeerMetaLocked(path, name, getJsonStr(obj, "model") orelse "", 0, .failed, opts) catch {};
                return;
            }
        }
        Io.Dir.cwd().deleteFile(self.io, path) catch {};
    }

    fn startupPid(obj: std.json.ObjectMap) i64 {
        const value = obj.get("startup_pid") orelse return 0;
        return if (value == .integer) value.integer else 0;
    }

    // A detached launcher can return success without ever starting the worker.
    const peer_startup_timeout_ns = 15 * std.time.ns_per_s;

    fn unclaimedReservationExpired(self: *IpcBus, path: []const u8, now: Io.Timestamp) !bool {
        const stat = try Io.Dir.cwd().statFile(self.io, path, .{});
        return now.nanoseconds - stat.mtime.nanoseconds >= peer_startup_timeout_ns;
    }

    // The worker holds this lock until registration. The OS releases it on exit,
    // even if the launcher has not reaped the worker or its PID was reused.
    fn startupLockPath(self: *IpcBus, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.gpa, "{s}.startup", .{path});
    }

    fn lockPeerStartup(self: *IpcBus, path: []const u8) !Io.File {
        const lock_path = try self.startupLockPath(path);
        defer self.gpa.free(lock_path);
        return Io.Dir.cwd().createFile(self.io, lock_path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
    }

    fn readMatchingReservationLocked(self: *IpcBus, path: []const u8, reservation: []const u8) !std.json.Parsed(std.json.Value) {
        const parsed = self.readPeerMeta(path) catch |err| switch (err) {
            error.FileNotFound => return error.PeerStartupUnavailable,
            else => return err,
        };
        errdefer parsed.deinit();
        if (parsed.value != .object) return error.PeerStartupUnavailable;
        const id = peerReservation(parsed.value.object) orelse return error.PeerStartupUnavailable;
        if (!std.mem.eql(u8, reservation, id)) return error.PeerStartupUnavailable;
        return parsed;
    }

    pub fn claimPeerStartup(self: *IpcBus, name: []const u8, reservation: []const u8) !Io.File {
        try validatePeerName(name);
        const path = try self.peerMetaPath(name);
        defer self.gpa.free(path);
        const lock = try self.lockPeerMetadata();
        defer lock.close(self.io);
        const parsed = try self.readMatchingReservationLocked(path, reservation);
        defer parsed.deinit();
        const obj = parsed.value.object;
        if (startupPid(obj) != 0 or self.isShutdownSignaled() or
            try self.unclaimedReservationExpired(path, Io.Clock.real.now(self.io))) return error.PeerStartupUnavailable;

        const startup_lock = try self.lockPeerStartup(path);
        errdefer startup_lock.close(self.io);
        var opts = peerWorktreeOptions(obj);
        opts.reservation = reservation;
        opts.startup_pid = currentPid();
        try self.writePeerMetaLocked(path, name, getJsonStr(obj, "model") orelse "", 0, .running, opts);
        return startup_lock;
    }

    pub fn registerClaimedPeer(self: *IpcBus, name: []const u8, model: []const u8, reservation: []const u8) !void {
        const path = try self.peerMetaPath(name);
        defer self.gpa.free(path);
        const lock = try self.lockPeerMetadata();
        defer lock.close(self.io);
        const parsed = try self.readMatchingReservationLocked(path, reservation);
        defer parsed.deinit();
        const obj = parsed.value.object;
        if (startupPid(obj) != currentPid() or self.isShutdownSignaled()) {
            return error.PeerStartupUnavailable;
        }
        try self.writePeerMetaLocked(path, name, model, currentPid(), .running, peerWorktreeOptions(obj));
    }

    fn peerWorktreeOptions(obj: std.json.ObjectMap) PeerMetaOptions {
        return .{ .worktree = getJsonStr(obj, "worktree"), .branch = getJsonStr(obj, "branch") };
    }

    fn startupLockHeld(self: *IpcBus, path: []const u8) !bool {
        const lock_path = try self.startupLockPath(path);
        defer self.gpa.free(lock_path);
        const lock = Io.Dir.cwd().openFile(self.io, lock_path, .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
            error.FileNotFound => return false,
            error.WouldBlock => return true,
            else => return err,
        };
        lock.close(self.io);
        return false;
    }

    pub const StopResult = struct {
        signaled: bool = false,
        cleanup: enum { none, removed, deferred_startup, failed } = .none,
    };

    pub fn stopPeer(self: *IpcBus, name: []const u8, signal: *const fn (i64) bool, remove_worktree: ?WorktreeRemover) !StopResult {
        const path = try self.peerMetaPath(name);
        defer self.gpa.free(path);
        var result: StopResult = .{};
        // Read and stop the current record under the registration lock.
        // A worker may have registered since the caller listed its name.
        const lock = try self.lockPeerMetadata();
        defer lock.close(self.io);
        const parsed = self.readPeerMeta(path) catch |err| switch (err) {
            error.FileNotFound => return result,
            else => return err,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return result;
        const obj = parsed.value.object;
        const pid = if (obj.get("pid")) |v| (if (v == .integer) v.integer else 0) else 0;
        const model = getJsonStr(obj, "model") orelse "";
        const opts = peerWorktreeOptions(obj);
        var status = PeerStatus.fromString(getJsonStr(obj, "status") orelse "idle");
        if (pid > 0 or peerReservation(obj) != null) {
            if (pid > 0) result.signaled = signal(pid);
            status = .done;
            try self.writePeerMetaLocked(path, name, model, pid, status, opts);
        }
        const remove = remove_worktree orelse return result;
        const wt = opts.worktree orelse return result;
        // A revoked worker can still be unwinding startup on repeated stops.
        if (try self.startupLockHeld(path)) {
            result.cleanup = .deferred_startup;
            return result;
        }
        // Serialize removal and the metadata update with other stops and reservations.
        if (remove(self.gpa, self.io, wt)) {
            try self.writePeerMetaLocked(path, name, model, pid, status, .{});
            result.cleanup = .removed;
        } else {
            result.cleanup = .failed;
        }
        return result;
    }

    fn failAbandonedPeerReservation(self: *IpcBus, path: []const u8, reservation: []const u8, pid: i64, now: Io.Timestamp) !bool {
        if (pid == 0 and !try self.unclaimedReservationExpired(path, now)) return false;
        const lock = try self.lockPeerMetadata();
        defer lock.close(self.io);
        const parsed = self.readMatchingReservationLocked(path, reservation) catch |err| switch (err) {
            error.PeerStartupUnavailable => return false,
            else => return err,
        };
        defer parsed.deinit();
        const obj = parsed.value.object;
        // A worker may have claimed this record since listing it.
        if (startupPid(obj) == 0) {
            if (!try self.unclaimedReservationExpired(path, now)) return false;
        } else if (try self.startupLockHeld(path)) return false;

        // Keep a terminal record for named waits and worktree cleanup.
        const name = getJsonStr(obj, "name") orelse return false;
        try self.writePeerMetaLocked(path, name, getJsonStr(obj, "model") orelse "", 0, .failed, peerWorktreeOptions(obj));
        return true;
    }

    pub fn sendMessage(self: *IpcBus, from: []const u8, to: []const u8, body: []const u8) !usize {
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
    pub fn restartPeer(self: *IpcBus, from: []const u8, to: []const u8, task: []const u8, policy: ?MessagePolicy) !i64 {
        if (to.len == 0 or std.mem.eql(u8, to, "*") or std.mem.eql(u8, from, to)) return error.InvalidRestartTarget;
        if (std.mem.trim(u8, task, " \t\r\n").len == 0) return error.EmptyRestartTask;
        if (self.isShutdownSignaled()) return error.SwarmShuttingDown;
        if (policy) |p| try p.check(p.ctx, from, to, task);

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

    fn recordPeerMessage(self: *IpcBus, from: []const u8, to: []const u8, body: []const u8) void {
        self.appendRoomMessage(from, to, body);
        self.publishEvent("msg", from, to, body, body, false);
    }

    fn deliverMessageFile(self: *IpcBus, from: []const u8, to: []const u8, body: []const u8, target_pid: ?i64) !void {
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

    pub fn readMessages(self: *IpcBus, agent_name: []const u8, wait_ms: u32) !std.ArrayList(PeerMessage) {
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

    fn drainInboxOnce(self: *IpcBus, agent_name: []const u8) !std.ArrayList(PeerMessage) {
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

    pub fn listPeers(self: *IpcBus) !std.ArrayList(PeerInfo) {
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
            var status = PeerStatus.fromString(getJsonStr(obj, "status") orelse "idle");
            const pid: i64 = if (obj.get("pid")) |pv| (if (pv == .integer) pv.integer else 0) else 0;
            var pending_registration = peerReservation(obj);
            if (pending_registration) |id| {
                const now = Io.Clock.real.now(self.io);
                if (self.failAbandonedPeerReservation(fpath, id, startupPid(obj), now) catch false) {
                    status = .failed;
                    pending_registration = null;
                }
            }

            const unread = self.countInbox(name);
            const wt_s = getJsonStr(obj, "worktree");
            const br_s = getJsonStr(obj, "branch");
            try out.append(self.gpa, .{
                .name = try self.gpa.dupe(u8, name),
                .pid = pid,
                .model = try self.gpa.dupe(u8, model),
                .status = status,
                .unread = unread,
                .pending_registration = if (pending_registration) |id| try self.gpa.dupe(u8, id) else null,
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

    fn countInbox(self: *IpcBus, name: []const u8) usize {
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

    pub fn listAgentsFormatted(self: *IpcBus, gpa: std.mem.Allocator) ![]u8 {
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
    try fs_atomic.writeFileAtomic(gpa, io, path, data, .{});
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

test "IpcBus delivers direct and broadcast messages between peers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A standalone bus named 'bus' does not imply a session transcript.
    const test_bus = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    defer gpa.free(test_bus);
    var hub = try IpcBus.init(gpa, io, test_bus);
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
    try std.testing.expect(hub.session_root == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "room.jsonl", .{}));
}

test "reservation rollback and expiry leave newer launches and registered peers intact" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bus = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    defer gpa.free(bus);
    var parent = try IpcBus.init(gpa, io, bus);
    defer parent.deinit();
    var worker = try IpcBus.init(gpa, io, bus);
    defer worker.deinit();
    worker.owns_bus = false;

    const path = try parent.peerMetaPath("reviewer");
    defer gpa.free(path);
    try parent.reservePeer("reviewer", "test-model", "older-launch", null, null);
    parent.rollbackPeerReservation("reviewer", "older-launch", null);
    try parent.reservePeer("reviewer", "test-model", "current-launch", bus, "review-branch");
    parent.rollbackPeerReservation("reviewer", "older-launch", null);
    const after_startup: Io.Timestamp = .{ .nanoseconds = Io.Clock.real.now(io).nanoseconds + 2 * IpcBus.peer_startup_timeout_ns };
    try std.testing.expect(!try parent.failAbandonedPeerReservation(path, "older-launch", 0, after_startup));
    try std.testing.expectError(error.PeerStartupUnavailable, worker.claimPeerStartup("reviewer", "older-launch"));
    try std.testing.expectEqual(1, try parent.sendMessage("main", "reviewer", "Queued before startup"));

    {
        const claim = try worker.claimPeerStartup("reviewer", "current-launch");
        defer claim.close(io);
        // An observer with an old, unclaimed snapshot must recheck under lock.
        try std.testing.expect(!try parent.failAbandonedPeerReservation(path, "current-launch", 0, after_startup));
        try worker.registerClaimedPeer("reviewer", "test-model", "current-launch");
    }
    parent.rollbackPeerReservation("reviewer", "current-launch", null);
    try std.testing.expect(!try parent.failAbandonedPeerReservation(path, "current-launch", 0, after_startup));

    var peers = try parent.listPeers();
    defer {
        for (peers.items) |*peer| peer.deinit(gpa);
        peers.deinit(gpa);
    }
    try std.testing.expectEqual(1, peers.items.len);
    const peer = peers.items[0];
    try std.testing.expectEqual(currentPid(), peer.pid);
    try std.testing.expect(peer.pending_registration == null);
    try std.testing.expectEqual(.running, peer.status);
    try std.testing.expectEqualStrings(bus, peer.worktree.?);
    try std.testing.expectEqualStrings("review-branch", peer.branch.?);
    try std.testing.expectEqual(1, peer.unread);
}

test "event watcher delivers pending events once across stops and restarts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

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
    var hub = try IpcBus.init(gpa, io, bus);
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

    const bus = ".zig-cache/test-restart-peer";
    Io.Dir.cwd().deleteTree(io, bus) catch {};
    defer Io.Dir.cwd().deleteTree(io, bus) catch {};
    var hub = try IpcBus.init(gpa, io, bus);
    defer hub.deinit();

    try hub.registerPeer("reviewer", "test-model", .running);
    try std.testing.expectError(error.PeerNotRestartable, hub.restartPeer("main", "reviewer", "Review again", null));
    hub.setPeerStatus("reviewer", "test-model", .done);
    try std.testing.expectError(error.PeerNotRestartable, hub.restartPeer("main", "reviewer", "Review again", null));
    try hub.writePeerMeta("reviewer", "test-model", 0, .done, true);
    try std.testing.expectError(error.PeerNotAlive, hub.restartPeer("main", "reviewer", "Review again", null));
    hub.markPeerReadyToRestart("reviewer", "test-model");
    try std.testing.expectError(error.InvalidRestartTarget, hub.restartPeer("reviewer", "reviewer", "Review again", null));
    try std.testing.expectError(error.EmptyRestartTask, hub.restartPeer("main", "reviewer", "\n ", null));
    try std.testing.expectEqual(currentPid(), try hub.restartPeer("main", "reviewer", "Review again", null));
    try std.testing.expectError(error.PeerHasPendingWork, hub.restartPeer("main", "reviewer", "Duplicate", null));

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
