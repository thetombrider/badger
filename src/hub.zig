const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");
const hooks = @import("hooks.zig");
const mcp = @import("mcp.zig");
const plugins = @import("plugins.zig");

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

pub const PeerEntry = struct {
    name: []u8,
    model: []u8,
    status: PeerStatus,
    inbox: std.ArrayList(PeerMessage) = .empty,
    thread: ?std.Thread = null,

    pub fn deinit(self: *PeerEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.model);
        for (self.inbox.items) |*m| m.deinit(gpa);
        self.inbox.deinit(gpa);
    }
};

pub const SpawnFn = *const fn (
    hub: *AgentHub,
    spawner_name: []const u8,
    peer_name: []const u8,
    task: []const u8,
    model_override: ?[]const u8,
    system_prompt_override: ?[]const u8,
) anyerror!void;

pub const EventLogFn = *const fn (ctx: ?*anyopaque, line: []const u8) void;

pub const AgentHub = struct {
    gpa: std.mem.Allocator,
    io: Io,
    provider_config: types.ProviderConfig,
    hook_reg: *hooks.HookRegistry,
    mcp_mgr: *mcp.McpManager,
    plugin_mgr: *plugins.PluginManager,
    max_peers: usize = 8,

    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    peers: std.ArrayList(*PeerEntry) = .empty,
    traces: std.ArrayList(types.ToolTrace) = .empty,

    spawn_fn: ?SpawnFn = null,
    log_ctx: ?*anyopaque = null,
    log_fn: ?EventLogFn = null,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        provider_config: types.ProviderConfig,
        hook_reg: *hooks.HookRegistry,
        mcp_mgr: *mcp.McpManager,
        plugin_mgr: *plugins.PluginManager,
    ) AgentHub {
        return .{
            .gpa = gpa,
            .io = io,
            .provider_config = provider_config,
            .hook_reg = hook_reg,
            .mcp_mgr = mcp_mgr,
            .plugin_mgr = plugin_mgr,
        };
    }

    pub fn deinit(self: *AgentHub) void {
        self.joinAllPeers();
        for (self.peers.items) |p| {
            p.deinit(self.gpa);
            self.gpa.destroy(p);
        }
        self.peers.deinit(self.gpa);

        for (self.traces.items) |*t| t.deinit(self.gpa);
        self.traces.deinit(self.gpa);
    }

    pub fn joinAllPeers(self: *AgentHub) void {
        var threads: std.ArrayList(std.Thread) = .empty;
        defer threads.deinit(self.gpa);

        self.mutex.lockUncancelable(self.io);
        for (self.peers.items) |p| {
            if (p.thread) |th| {
                threads.append(self.gpa, th) catch {};
                p.thread = null;
            }
        }
        self.mutex.unlock(self.io);

        for (threads.items) |th| th.join();
    }

    pub fn emitLog(self: *AgentHub, line: []const u8) void {
        if (self.log_fn) |f| f(self.log_ctx, line);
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

    pub fn registerPeer(self: *AgentHub, name: []const u8, model: []const u8, status: PeerStatus) !*PeerEntry {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.peers.items) |p| {
            if (std.mem.eql(u8, p.name, name)) return error.PeerAlreadyExists;
        }
        if (self.peers.items.len >= self.max_peers) return error.MaxPeersReached;

        const entry = try self.gpa.create(PeerEntry);
        errdefer self.gpa.destroy(entry);
        entry.* = .{
            .name = try self.gpa.dupe(u8, name),
            .model = try self.gpa.dupe(u8, model),
            .status = status,
        };
        try self.peers.append(self.gpa, entry);
        return entry;
    }

    pub fn setPeerStatus(self: *AgentHub, name: []const u8, status: PeerStatus) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.peers.items) |p| {
            if (std.mem.eql(u8, p.name, name)) {
                p.status = status;
                break;
            }
        }
        self.cond.broadcast(self.io);
    }

    pub fn attachThread(self: *AgentHub, name: []const u8, thread: std.Thread) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.peers.items) |p| {
            if (std.mem.eql(u8, p.name, name)) {
                p.thread = thread;
                break;
            }
        }
    }

    pub fn sendMessage(self: *AgentHub, from: []const u8, to: []const u8, body: []const u8) !usize {
        // Dispatch peer_message lifecycle hook
        var dec: hooks.Decision = self.hook_reg.dispatch(.{
            .event = .peer_message,
            .agent_name = from,
            .peer_name = to,
            .message = body,
        }) catch .{ .allow = true };
        defer dec.deinit(self.gpa);
        if (!dec.allow) return error.BlockedByHook;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var delivered: usize = 0;
        const is_broadcast = std.mem.eql(u8, to, "*");

        for (self.peers.items) |p| {
            if (is_broadcast) {
                if (std.mem.eql(u8, p.name, from)) continue;
            } else {
                if (!std.mem.eql(u8, p.name, to)) continue;
            }
            try p.inbox.append(self.gpa, .{
                .from = try self.gpa.dupe(u8, from),
                .to = try self.gpa.dupe(u8, p.name),
                .body = try self.gpa.dupe(u8, body),
            });
            delivered += 1;
        }

        if (delivered > 0) self.cond.broadcast(self.io);
        return delivered;
    }

    pub fn readMessages(self: *AgentHub, agent_name: []const u8, wait_ms: u32) !std.ArrayList(PeerMessage) {
        var out: std.ArrayList(PeerMessage) = .empty;
        errdefer {
            for (out.items) |*m| m.deinit(self.gpa);
            out.deinit(self.gpa);
        }

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const peer = self.findPeerLocked(agent_name) orelse return out;

        if (peer.inbox.items.len == 0 and wait_ms > 0) {
            self.cond.waitTimeout(self.io, &self.mutex, .{
                .duration = .{ .raw = .fromMilliseconds(@intCast(wait_ms)), .clock = .awake },
            }) catch {};
        }

        if (peer.inbox.items.len > 0) {
            try out.appendSlice(self.gpa, peer.inbox.items);
            peer.inbox.clearRetainingCapacity();
        }
        return out;
    }

    pub fn listAgentsFormatted(self: *AgentHub, gpa: std.mem.Allocator) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (self.peers.items) |p| {
            try aw.writer.print("- {s} [{s}] model={s} unread={d}\n", .{
                p.name,
                p.status.asString(),
                p.model,
                p.inbox.items.len,
            });
        }
        if (self.peers.items.len == 0) {
            try aw.writer.writeAll("(no agents registered)\n");
        }
        return aw.toOwnedSlice();
    }

    fn findPeerLocked(self: *AgentHub, name: []const u8) ?*PeerEntry {
        for (self.peers.items) |p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }
};

test "AgentHub sibling peers exchange direct and broadcast messages" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var hr = hooks.HookRegistry.init(gpa, io);
    defer hr.deinit();
    var mm = mcp.McpManager.init(gpa, io);
    defer mm.deinit();
    var pm = plugins.PluginManager.init(gpa, io);
    defer pm.deinit();

    var hub = AgentHub.init(gpa, io, .{}, &hr, &mm, &pm);
    defer hub.deinit();

    _ = try hub.registerPeer("main", "test-model", .running);
    _ = try hub.registerPeer("reviewer", "test-model", .running);
    _ = try hub.registerPeer("tester", "test-model", .running);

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
}
