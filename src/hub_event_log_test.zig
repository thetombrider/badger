const std = @import("std");
const hub_mod = @import("hub.zig");
const hooks = @import("hooks.zig");
const mcp = @import("mcp.zig");
const plugins = @import("plugins.zig");

const Fixture = struct {
    tmp: std.testing.TmpDir,
    hook_registry: hooks.HookRegistry,
    mcp_manager: mcp.McpManager,
    plugin_manager: plugins.PluginManager,
    hub: hub_mod.AgentHub,

    // Initialize in place because the hub borrows pointers to the managers.
    fn init(self: *Fixture, gpa: std.mem.Allocator) !void {
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.hook_registry = hooks.HookRegistry.init(gpa, io);
        errdefer self.hook_registry.deinit();
        self.mcp_manager = mcp.McpManager.init(gpa, io);
        errdefer self.mcp_manager.deinit();
        self.plugin_manager = plugins.PluginManager.init(gpa, io);
        errdefer self.plugin_manager.deinit();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(io, &path);
        self.hub = try hub_mod.AgentHub.init(gpa, io, path[0..len], "badger", .{}, &self.hook_registry, &self.mcp_manager, &self.plugin_manager);
    }

    fn deinit(self: *Fixture) void {
        self.hub.deinit();
        self.plugin_manager.deinit();
        self.mcp_manager.deinit();
        self.hook_registry.deinit();
        self.tmp.cleanup();
    }

    fn drain(self: *Fixture, ctx: *anyopaque, callback: hub_mod.EventCallback) !void {
        try self.hub.startEventWatcher("lead", ctx, callback);
        self.hub.pollEvents();
        self.hub.stopEventWatcher();
    }
};

test "event log restores historical local traces without duplicating live local traces" {
    const Observer = struct {
        count: usize = 0,

        fn receive(ctx: ?*anyopaque, _: hub_mod.BusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
        }
    };
    var observer: Observer = .{};
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const hub = &fixture.hub;

    hub.publishEvent("tool", "lead", "read", "historical local", "historical local output", false);
    hub.publishEvent("tool", "main", "write", "historical remote", "historical remote output", true);

    // Resume replays all historical tool traces, including the local agent's.
    // It must also move the cursor past history before live watching starts.
    hub.restoreEvents("lead");
    try std.testing.expectEqual(@as(usize, 2), hub.traces.items.len);
    try std.testing.expectEqualStrings("lead", hub.traces.items[0].agent_name);
    try std.testing.expectEqualStrings("historical local output", hub.traces.items[0].full_output);
    try std.testing.expectEqualStrings("main", hub.traces.items[1].agent_name);

    hub.recordTrace("lead", "read", "live local", "live local output", false);
    hub.publishEvent("tool", "lead", "read", "live local", "live local output", false);
    try fixture.drain(&observer, Observer.receive);

    try std.testing.expectEqual(@as(usize, 1), observer.count);
    try std.testing.expectEqual(@as(usize, 3), hub.traces.items.len);
    try std.testing.expectEqualStrings("live local output", hub.traces.items[2].full_output);
}

test "event log does not duplicate a non-main session's own tool trace" {
    const Observer = struct {
        count: usize = 0,

        fn receive(ctx: ?*anyopaque, _: hub_mod.BusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
        }
    };
    var observer: Observer = .{};
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const hub = &fixture.hub;

    // A local agent records its own trace before publishing the tool event.
    hub.recordTrace("lead", "read", "local summary", "local output", false);
    hub.publishEvent("tool", "lead", "read", "local summary", "local output", false);
    try fixture.drain(&observer, Observer.receive);
    try std.testing.expectEqual(1, observer.count);
    try std.testing.expectEqual(1, hub.traces.items.len);
    try std.testing.expectEqualStrings("lead", hub.traces.items[0].agent_name);
    try std.testing.expectEqualStrings("local output", hub.traces.items[0].full_output);

    // A remote agent named main must still be recorded by this watcher.
    hub.publishEvent("tool", "main", "write", "remote summary", "remote output", true);
    try fixture.drain(&observer, Observer.receive);

    try std.testing.expectEqual(2, observer.count);
    const traces = hub.traces.items;
    try std.testing.expectEqual(2, traces.len);
    try std.testing.expectEqualStrings("main", traces[1].agent_name);
    try std.testing.expectEqualStrings("write", traces[1].name);
    try std.testing.expectEqualStrings("remote output", traces[1].full_output);
    try std.testing.expect(traces[1].is_error);
}

const NumberedEvents = struct {
    count: usize = 0,
    failure: ?anyerror = null,

    fn receive(ctx: ?*anyopaque, event: hub_mod.BusEvent) void {
        const self: *NumberedEvents = @ptrCast(@alignCast(ctx.?));
        if (self.failure != null) return;
        self.check(event) catch |err| {
            self.failure = err;
            return;
        };
        self.count += 1;
    }

    fn check(self: *const NumberedEvents, event: hub_mod.BusEvent) !void {
        try std.testing.expectEqualStrings("msg", event.kind);
        try std.testing.expectEqualStrings("peer", event.agent);
        try std.testing.expectEqualStrings("lead", event.target);
        try std.testing.expectEqual(self.count, try std.fmt.parseInt(usize, event.text, 10));
    }

    fn expectCount(self: NumberedEvents, expected: usize) !void {
        if (self.failure) |err| return err;
        try std.testing.expectEqual(expected, self.count);
    }
};

test "event log tails 1200 events in batches without retaining per-event history" {
    // Use message events so intentional tool trace retention is not measured.
    // The allocator is only used by one thread at a time (publish, then drain).
    var accounting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var observer: NumberedEvents = .{};
    var fixture: Fixture = undefined;
    try fixture.init(accounting.allocator());
    defer fixture.deinit();

    const batch_size = 300;
    const initial_live = accounting.allocated_bytes - accounting.freed_bytes;
    for (0..4) |batch| {
        const end = (batch + 1) * batch_size;
        for (batch * batch_size..end) |id| {
            var text: [16]u8 = undefined;
            fixture.hub.publishEvent("msg", "peer", "lead", try std.fmt.bufPrint(&text, "{d}", .{id}), null, false);
        }
        try fixture.drain(&observer, NumberedEvents.receive);
        try observer.expectCount(end);
    }
    const before_idle_poll = accounting.allocated_bytes;
    try fixture.drain(&observer, NumberedEvents.receive);
    try observer.expectCount(1200);

    // Allow fixed bookkeeping, but not an index or a full-log copy on idle polls.
    const live = accounting.allocated_bytes - accounting.freed_bytes;
    try std.testing.expectEqual(0, fixture.hub.traces.items.len);
    try std.testing.expect(live <= initial_live + 4096);
    try std.testing.expect(accounting.allocated_bytes - before_idle_poll <= 4096);
}

test "event log does not swallow a valid record after a torn append" {
    const io = std.testing.io;
    var observer: NumberedEvents = .{};
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();

    fixture.hub.publishEvent("msg", "peer", "lead", "0", null, false);
    const file = try fixture.tmp.dir.openFile(io, "events.jsonl", .{ .mode = .write_only });
    defer file.close(io);
    const end = try file.length(io);
    const torn = "{\"kind\":\"msg\",\"agent\":\"peer\",\"target\":\"lead\",\"text\":";
    try file.writePositionalAll(io, torn, end);

    // A later append starts immediately after the torn bytes. The valid event
    // still ends at a newline and must not be lost with the torn prefix.
    fixture.hub.publishEvent("msg", "peer", "lead", "1", null, false);
    try fixture.drain(&observer, NumberedEvents.receive);
    try observer.expectCount(2);
}

test "event log waits for the newline of an incomplete trailing record" {
    const io = std.testing.io;
    var observer: NumberedEvents = .{};
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();

    fixture.hub.publishEvent("msg", "peer", "lead", "0", null, false);
    const file = try fixture.tmp.dir.openFile(io, "events.jsonl", .{ .mode = .write_only });
    defer file.close(io);
    const end = try file.length(io);
    const prefix = "{\"kind\":\"msg\",\"agent\":\"peer\",\"target\":\"lead\",\"text\":";
    const suffix = "\"1\"}";
    try file.writePositionalAll(io, prefix, end);
    try fixture.drain(&observer, NumberedEvents.receive);
    try observer.expectCount(1);

    // Even valid JSON is not a complete log record until the delimiter arrives.
    try file.writePositionalAll(io, suffix, end + prefix.len);
    try fixture.drain(&observer, NumberedEvents.receive);
    try observer.expectCount(1);

    try file.writePositionalAll(io, "\n", end + prefix.len + suffix.len);
    fixture.hub.publishEvent("msg", "peer", "lead", "2", null, false);
    try fixture.drain(&observer, NumberedEvents.receive);
    try observer.expectCount(3);
    try fixture.drain(&observer, NumberedEvents.receive);
    try observer.expectCount(3);
}
