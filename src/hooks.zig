const std = @import("std");
const Io = std.Io;

pub const Event = enum {
    session_start,
    pre_turn,
    post_turn,
    pre_tool,
    post_tool,
    peer_spawn,
    peer_message,
    session_end,

    pub fn asString(self: Event) []const u8 {
        return switch (self) {
            .session_start => "session_start",
            .pre_turn => "pre_turn",
            .post_turn => "post_turn",
            .pre_tool => "pre_tool",
            .post_tool => "post_tool",
            .peer_spawn => "peer_spawn",
            .peer_message => "peer_message",
            .session_end => "session_end",
        };
    }

    pub fn fromString(s: []const u8) ?Event {
        if (std.mem.eql(u8, s, "session_start")) return .session_start;
        if (std.mem.eql(u8, s, "pre_turn")) return .pre_turn;
        if (std.mem.eql(u8, s, "post_turn")) return .post_turn;
        if (std.mem.eql(u8, s, "pre_tool")) return .pre_tool;
        if (std.mem.eql(u8, s, "post_tool")) return .post_tool;
        if (std.mem.eql(u8, s, "peer_spawn")) return .peer_spawn;
        if (std.mem.eql(u8, s, "peer_message")) return .peer_message;
        if (std.mem.eql(u8, s, "session_end")) return .session_end;
        return null;
    }
};

pub const Decision = struct {
    allow: bool = true,
    ask: bool = false,
    reason: ?[]u8 = null,

    pub fn deinit(self: *Decision, gpa: std.mem.Allocator) void {
        if (self.reason) |r| gpa.free(r);
    }
};

pub const HookPayload = struct {
    event: Event,
    agent_name: []const u8,
    tool_name: ?[]const u8 = null,
    tool_args: ?[]const u8 = null,
    tool_output: ?[]const u8 = null,
    peer_name: ?[]const u8 = null,
    message: ?[]const u8 = null,
    ask_requested: bool = false,
    ask_reason: ?[]const u8 = null,
};

pub const NativeHook = struct {
    event: Event,
    source: []const u8 = "builtin",
    ctx: ?*anyopaque = null,
    callback: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, payload: HookPayload) Decision,
};

pub const PluginHook = struct {
    event: Event,
    matcher: ?[]u8 = null,
    source: []u8,
    ctx: ?*anyopaque = null,
    callback: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, payload: HookPayload) Decision,

    pub fn deinit(self: *PluginHook, gpa: std.mem.Allocator) void {
        if (self.matcher) |m| gpa.free(m);
        gpa.free(self.source);
    }
};

pub const ShellHook = struct {
    event: Event,
    command: []u8,
    matcher: ?[]u8 = null, // optional tool_name substring match
    source: []u8,

    pub fn deinit(self: *ShellHook, gpa: std.mem.Allocator) void {
        gpa.free(self.command);
        if (self.matcher) |m| gpa.free(m);
        gpa.free(self.source);
    }
};

pub const HookRegistry = struct {
    gpa: std.mem.Allocator,
    io: Io,
    native_hooks: std.ArrayList(NativeHook) = .empty,
    plugin_hooks: std.ArrayList(PluginHook) = .empty,
    shell_hooks: std.ArrayList(ShellHook) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io) HookRegistry {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *HookRegistry) void {
        self.native_hooks.deinit(self.gpa);
        for (self.plugin_hooks.items) |*h| h.deinit(self.gpa);
        self.plugin_hooks.deinit(self.gpa);
        for (self.shell_hooks.items) |*h| h.deinit(self.gpa);
        self.shell_hooks.deinit(self.gpa);
    }

    pub fn addNative(self: *HookRegistry, hook: NativeHook) !void {
        try self.native_hooks.append(self.gpa, hook);
    }

    pub fn addPluginHook(
        self: *HookRegistry,
        event: Event,
        matcher: ?[]const u8,
        source: []const u8,
        ctx: ?*anyopaque,
        callback: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, payload: HookPayload) Decision,
    ) !void {
        const match_dup = if (matcher) |m| try self.gpa.dupe(u8, m) else null;
        errdefer if (match_dup) |m| self.gpa.free(m);
        const src_dup = try self.gpa.dupe(u8, source);
        try self.plugin_hooks.append(self.gpa, .{
            .event = event,
            .matcher = match_dup,
            .source = src_dup,
            .ctx = ctx,
            .callback = callback,
        });
    }

    pub fn clearExternalHooks(self: *HookRegistry) void {
        for (self.plugin_hooks.items) |*h| h.deinit(self.gpa);
        self.plugin_hooks.clearRetainingCapacity();
        for (self.shell_hooks.items) |*h| h.deinit(self.gpa);
        self.shell_hooks.clearRetainingCapacity();
    }

    pub fn removeShellHooksBySource(self: *HookRegistry, source: []const u8) void {
        var i: usize = 0;
        while (i < self.shell_hooks.items.len) {
            if (std.mem.eql(u8, self.shell_hooks.items[i].source, source)) {
                var removed = self.shell_hooks.orderedRemove(i);
                removed.deinit(self.gpa);
            } else {
                i += 1;
            }
        }
    }

    pub fn totalExternalHooks(self: *const HookRegistry) usize {
        return self.shell_hooks.items.len + self.plugin_hooks.items.len;
    }

    pub fn addShell(self: *HookRegistry, event: Event, command: []const u8, matcher: ?[]const u8, source: []const u8) !void {
        const cmd_dup = try self.gpa.dupe(u8, command);
        errdefer self.gpa.free(cmd_dup);
        const match_dup = if (matcher) |m| try self.gpa.dupe(u8, m) else null;
        errdefer if (match_dup) |m| self.gpa.free(m);
        const src_dup = try self.gpa.dupe(u8, source);

        try self.shell_hooks.append(self.gpa, .{
            .event = event,
            .command = cmd_dup,
            .matcher = match_dup,
            .source = src_dup,
        });
    }

    pub fn dispatch(self: *HookRegistry, payload: HookPayload) !Decision {
        var ask_requested = payload.ask_requested;
        var ask_reason_owned: ?[]u8 = null;
        defer if (ask_reason_owned) |r| self.gpa.free(r);

        // 1. Run matching shell hooks first so shell/plugin hooks can block or request approval (`action: "ask"`)
        if (self.shell_hooks.items.len > 0) {
            const payload_json = try encodePayloadJson(self.gpa, payload);
            defer self.gpa.free(payload_json);

            for (self.shell_hooks.items) |hook| {
                if (hook.event != payload.event) continue;
                if (hook.matcher) |m| {
                    const target = payload.tool_name orelse payload.peer_name orelse "";
                    if (std.mem.indexOf(u8, target, m) == null) continue;
                }

                var d: Decision = self.runShellHook(hook.command, payload_json) catch .{ .allow = true };
                if (!d.allow) return d;
                if (d.ask) {
                    ask_requested = true;
                    if (d.reason) |r| {
                        if (ask_reason_owned) |old| self.gpa.free(old);
                        ask_reason_owned = r;
                        d.reason = null;
                    }
                }
                d.deinit(self.gpa);
            }
        }

        // 1b. Run matching persistent RPC plugin hooks
        for (self.plugin_hooks.items) |hook| {
            if (hook.event != payload.event) continue;
            if (hook.matcher) |m| {
                const target = payload.tool_name orelse payload.peer_name orelse "";
                if (std.mem.indexOf(u8, target, m) == null) continue;
            }
            var d = hook.callback(hook.ctx, self.gpa, payload);
            if (!d.allow) return d;
            if (d.ask) {
                ask_requested = true;
                if (d.reason) |r| {
                    if (ask_reason_owned) |old| self.gpa.free(old);
                    ask_reason_owned = r;
                    d.reason = null;
                }
            }
            d.deinit(self.gpa);
        }

        // 2. Run native in-process hooks (including interactive approval cards)
        var effective_payload = payload;
        effective_payload.ask_requested = ask_requested;
        effective_payload.ask_reason = ask_reason_owned orelse payload.ask_reason;

        for (self.native_hooks.items) |hook| {
            if (hook.event != payload.event) continue;
            var d = hook.callback(hook.ctx, self.gpa, effective_payload);
            if (!d.allow) return d;
            d.deinit(self.gpa);
        }

        return .{ .allow = true };
    }

    fn runShellHook(self: *HookRegistry, command: []const u8, stdin_json: []const u8) !Decision {
        var child = try std.process.spawn(self.io, .{
            .argv = &.{ "/bin/sh", "-c", command },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(self.io);

        if (child.stdin) |stdin_file| {
            stdin_file.writeStreamingAll(self.io, stdin_json) catch {};
            stdin_file.close(self.io);
            child.stdin = null;
        }

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(self.gpa);

        if (child.stdout) |stdout_file| {
            var read_buf: [4096]u8 = undefined;
            var freader = stdout_file.reader(self.io, &read_buf);
            var aw: Io.Writer.Allocating = .init(self.gpa);
            defer aw.deinit();
            _ = freader.interface.streamRemaining(&aw.writer) catch {};
            try stdout_buf.appendSlice(self.gpa, aw.written());
        }

        const term = try child.wait(self.io);
        const exit_ok = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };

        const out_trimmed = std.mem.trim(u8, stdout_buf.items, " \t\r\n");
        if (out_trimmed.len > 0 and out_trimmed[0] == '{') {
            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, out_trimmed, .{}) catch {
                if (!exit_ok) {
                    return .{ .allow = false, .reason = try self.gpa.dupe(u8, "hook exited with non-zero status") };
                }
                return .{ .allow = true };
            };
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("action")) |act| {
                    if (act == .string and std.mem.eql(u8, act.string, "block")) {
                        const reason = blk: {
                            if (parsed.value.object.get("reason")) |rv| {
                                if (rv == .string) break :blk try self.gpa.dupe(u8, rv.string);
                            }
                            break :blk try self.gpa.dupe(u8, "blocked by lifecycle hook");
                        };
                        return .{ .allow = false, .reason = reason };
                    }
                    if (act == .string and std.mem.eql(u8, act.string, "ask")) {
                        const reason = blk: {
                            if (parsed.value.object.get("reason")) |rv| {
                                if (rv == .string) break :blk try self.gpa.dupe(u8, rv.string);
                            }
                            break :blk null;
                        };
                        return .{ .allow = true, .ask = true, .reason = reason };
                    }
                }
            }
        }

        if (!exit_ok) {
            const msg = if (out_trimmed.len > 0)
                try self.gpa.dupe(u8, out_trimmed)
            else
                try self.gpa.dupe(u8, "hook exited with non-zero status");
            return .{ .allow = false, .reason = msg };
        }

        return .{ .allow = true };
    }
};

fn encodePayloadJson(gpa: std.mem.Allocator, payload: HookPayload) ![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };

    try jw.beginObject();
    try jw.objectField("event");
    try jw.write(payload.event.asString());
    try jw.objectField("agent");
    try jw.write(payload.agent_name);
    if (payload.tool_name) |v| {
        try jw.objectField("tool_name");
        try jw.write(v);
    }
    if (payload.tool_args) |v| {
        try jw.objectField("tool_args");
        try jw.write(v);
    }
    if (payload.tool_output) |v| {
        try jw.objectField("tool_output");
        try jw.write(v);
    }
    if (payload.peer_name) |v| {
        try jw.objectField("peer_name");
        try jw.write(v);
    }
    if (payload.message) |v| {
        try jw.objectField("message");
        try jw.write(v);
    }
    try jw.endObject();
    return aw.toOwnedSlice();
}

test "HookRegistry native hook blocks pre_tool" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var reg = HookRegistry.init(gpa, io);
    defer reg.deinit();

    const blocker = struct {
        fn cb(_: ?*anyopaque, alloc: std.mem.Allocator, payload: HookPayload) Decision {
            if (payload.tool_name) |n| {
                if (std.mem.eql(u8, n, "bash")) {
                    return .{ .allow = false, .reason = alloc.dupe(u8, "bash blocked") catch null };
                }
            }
            return .{ .allow = true };
        }
    }.cb;

    try reg.addNative(.{ .event = .pre_tool, .callback = blocker });

    var d1 = try reg.dispatch(.{ .event = .pre_tool, .agent_name = "main", .tool_name = "read_file" });
    defer d1.deinit(gpa);
    try std.testing.expect(d1.allow);

    var d2 = try reg.dispatch(.{ .event = .pre_tool, .agent_name = "main", .tool_name = "bash" });
    defer d2.deinit(gpa);
    try std.testing.expect(!d2.allow);
    try std.testing.expectEqualStrings("bash blocked", d2.reason.?);
}

test "HookRegistry shell action=ask propagates ask_requested to native pre_tool hook" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var reg = HookRegistry.init(gpa, io);
    defer reg.deinit();

    try reg.addShell(.pre_tool, "echo '{\"action\":\"ask\",\"reason\":\"confirm deploy\"}'", "deploy", "test");

    const handler = struct {
        fn cb(_: ?*anyopaque, alloc: std.mem.Allocator, payload: HookPayload) Decision {
            if (payload.ask_requested) {
                return .{
                    .allow = false,
                    .reason = alloc.dupe(u8, payload.ask_reason orelse "denied") catch null,
                };
            }
            return .{ .allow = true };
        }
    }.cb;
    try reg.addNative(.{ .event = .pre_tool, .callback = handler });

    var d = try reg.dispatch(.{ .event = .pre_tool, .agent_name = "main", .tool_name = "mcp__prod__deploy" });
    defer d.deinit(gpa);
    try std.testing.expect(!d.allow);
    try std.testing.expectEqualStrings("confirm deploy", d.reason.?);
}
