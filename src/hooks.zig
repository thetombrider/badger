const std = @import("std");
const Io = std.Io;
const posix = std.posix;

const shell_hook_timeout: Io.Duration = .fromSeconds(15);
const interrupt_poll_ms = 20;
const interrupt_reap_grace: Io.Duration = .fromMilliseconds(50);

// SIGINT disposition is process-wide. Only one shell collector may own it.
var shell_hook_lock: Io.Mutex = .init;
var shell_hook_interrupted: std.atomic.Value(bool) = .init(false);

fn onShellHookInterrupt(_: posix.SIG) callconv(.c) void {
    shell_hook_interrupted.store(true, .monotonic);
}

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

                var d: Decision = self.runShellHook(hook.command, payload_json, shell_hook_timeout) catch |err| blk: {
                    if (err == error.HookTimedOut) {
                        std.log.warn("{s} hook from {s} timed out after {d} seconds; continuing", .{
                            hook.event.asString(), hook.source, shell_hook_timeout.toSeconds(),
                        });
                    }
                    break :blk .{ .allow = true };
                };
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

    fn runShellHook(self: *HookRegistry, command: []const u8, stdin_json: []const u8, timeout: Io.Duration) !Decision {
        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(self.gpa);
        const exit_ok = try collectShellHook(self.io, self.gpa, command, stdin_json, &stdout_buf, timeout);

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

fn collectShellHook(
    io: Io,
    gpa: std.mem.Allocator,
    command: []const u8,
    stdin_json: []const u8,
    stdout_buf: *std.ArrayList(u8),
    timeout: Io.Duration,
) !bool {
    try shell_hook_lock.lock(io);
    defer shell_hook_lock.unlock(io);
    shell_hook_interrupted.store(false, .monotonic);
    var previous: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &previous);
    const catch_interrupt = previous.handler.handler != posix.SIG.IGN;
    // Install before spawn so an interrupt during spawn cannot orphan the group.
    if (catch_interrupt) posix.sigaction(.INT, &.{
        .handler = .{ .handler = onShellHookInterrupt },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, null);
    defer if (catch_interrupt) {
        posix.sigaction(.INT, &previous, null);
        // Honor the original disposition only after closing pipes and stopping the group.
        if (shell_hook_interrupted.load(.monotonic)) posix.raise(.INT) catch {};
    };

    const deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = timeout, .clock = .awake });
    const child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", command },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    });
    var stdin_pipe = child.stdin;
    var stdout_pipe = child.stdout;
    const pid = child.id.?;
    errdefer stopShellHook(io, pid);
    defer closeHookPipe(io, &stdin_pipe);
    defer closeHookPipe(io, &stdout_pipe);

    const stdin_fd = stdin_pipe.?.handle;
    const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    // Only the parent's write end changes. A writable pipe can still block on a large write.
    switch (posix.errno(posix.system.fcntl(stdin_fd, posix.F.SETFL, nonblock))) {
        .SUCCESS => {},
        else => |err| return posix.unexpectedErrno(err),
    }

    var pending = stdin_json;
    var read_buf: [4096]u8 = undefined;
    while (true) {
        if (shell_hook_interrupted.load(.monotonic)) return error.HookInterrupted;
        if (pending.len == 0) closeHookPipe(io, &stdin_pipe);
        const remaining = Io.Clock.Timestamp.now(io, .awake).durationTo(deadline).raw;
        if (remaining.nanoseconds <= 0) return error.HookTimedOut;
        // SIGINT may land on another thread, in which case poll won't return EINTR.
        var poll_ms: i32 = @intCast(@min(@max(1, remaining.toMilliseconds()), interrupt_poll_ms));

        if (stdin_pipe == null and stdout_pipe == null) {
            // EOF does not imply exit. Keep the same deadline while waiting for the shell.
            if (try waitHookExit(pid, posix.W.NOHANG)) |exit_ok| return exit_ok;
            poll_ms = @min(poll_ms, 10);
        }

        var fds = [_]posix.pollfd{
            .{ .fd = if (stdin_pipe) |file| file.handle else -1, .events = posix.POLL.OUT, .revents = 0 },
            .{ .fd = if (stdout_pipe) |file| file.handle else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        switch (posix.errno(posix.system.poll(&fds, fds.len, poll_ms))) {
            .SUCCESS => {},
            .INTR => continue,
            else => |err| return posix.unexpectedErrno(err),
        }

        if (fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR) != 0) {
            closeHookPipe(io, &stdin_pipe);
        } else if (fds[0].revents & posix.POLL.OUT != 0) {
            const rc = posix.system.write(stdin_fd, pending.ptr, @min(pending.len, read_buf.len));
            switch (posix.errno(rc)) {
                .SUCCESS => pending = pending[@intCast(rc)..],
                .AGAIN, .INTR => {},
                .PIPE => closeHookPipe(io, &stdin_pipe), // Hooks may choose not to read the payload.
                else => |err| return posix.unexpectedErrno(err),
            }
        }

        if (fds[1].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR) != 0) {
            const n = try posix.read(fds[1].fd, &read_buf);
            if (n == 0) {
                closeHookPipe(io, &stdout_pipe);
            } else {
                try stdout_buf.appendSlice(gpa, read_buf[0..n]);
            }
        }
    }
}

fn stopShellHook(io: Io, pid: posix.pid_t) void {
    // Signal the group while we still own the leader PID. SIGTERM can be ignored.
    posix.kill(-pid, .KILL) catch {
        posix.kill(pid, .KILL) catch {};
    };

    if (shell_hook_interrupted.load(.monotonic)) {
        // Reap before re-raising SIGINT when possible. A child stuck in the kernel
        // must not prevent Badger from honoring Ctrl-C.
        const start = Io.Clock.Timestamp.now(io, .awake);
        while (start.untilNow(io).raw.nanoseconds < interrupt_reap_grace.nanoseconds) {
            if ((waitHookExit(pid, posix.W.NOHANG) catch return) != null) return;
            Io.sleep(io, .fromMilliseconds(1), .awake) catch break;
        }
    }
    if (reapHookAsync(pid)) |thread| thread.detach();
}

fn reapHookAsync(pid: posix.pid_t) ?std.Thread {
    if ((waitHookExit(pid, posix.W.NOHANG) catch return null) != null) return null;
    // SIGKILL does not wake uninterruptible I/O. Transfer sole ownership of the
    // wait to a thread that needs neither the registry nor its allocator or Io.
    return std.Thread.spawn(.{}, reapHook, .{pid}) catch |err| {
        std.log.warn("could not start shell hook reaper: {s}", .{@errorName(err)});
        return null;
    };
}

fn reapHook(pid: posix.pid_t) void {
    _ = waitHookExit(pid, 0) catch {};
}

fn waitHookExit(pid: posix.pid_t, options: u32) !?bool {
    while (true) {
        var status: c_int = undefined;
        const rc = posix.system.waitpid(pid, &status, @intCast(options));
        switch (posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return null;
                const bits: u32 = @bitCast(status);
                return posix.W.IFEXITED(bits) and posix.W.EXITSTATUS(bits) == 0;
            },
            .INTR => if (options == posix.W.NOHANG) return null,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

fn closeHookPipe(io: Io, pipe: *?Io.File) void {
    if (pipe.*) |file| file.close(io);
    pipe.* = null;
}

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

test "HookRegistry shell hook allows after writing large stderr" {
    const gpa = std.testing.allocator;
    var reg = HookRegistry.init(gpa, std.testing.io);
    defer reg.deinit();

    // Call the runner directly so dispatch's fail-open path cannot hide an error.
    var d = try reg.runShellHook(
        "dd if=/dev/zero bs=1024 count=256 >&2 2>/dev/null && printf '%s\\n' '{\"decision\":\"allow\"}'",
        "{}",
        .fromSeconds(2),
    );
    defer d.deinit(gpa);
    try std.testing.expect(d.allow and !d.ask);
}

test "HookRegistry shell hook can read stdin and return a block reason" {
    const gpa = std.testing.allocator;
    var reg = HookRegistry.init(gpa, std.testing.io);
    defer reg.deinit();

    var d = try reg.runShellHook(
        "IFS= read -r payload || :; printf '%s' \"$payload\"",
        "{\"action\":\"block\",\"reason\":\"payload received\"}",
        .fromSeconds(2),
    );
    defer d.deinit(gpa);
    try std.testing.expect(!d.allow and !d.ask);
    try std.testing.expectEqualStrings("payload received", d.reason.?);
}

test "HookRegistry times out promptly during stdin, stdout, and exit waits" {
    const io = std.testing.io;
    var reg = HookRegistry.init(std.testing.allocator, io);
    defer reg.deinit();

    // Replace the shell, so there is no grandchild to leak. The sleep is finite
    // so a regression cannot hang the test indefinitely.
    const large_payload = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(large_payload);
    @memset(large_payload, 'x');
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "trap '' TERM; exec /bin/sleep 3", large_payload },
        .{ "trap '' TERM; exec /bin/sleep 3", "{}" },
        .{ "trap '' TERM; exec /bin/sleep 3 1>&-", "{}" },
    };
    for (cases) |case| {
        const start = Io.Clock.Timestamp.now(io, .awake);
        try std.testing.expectError(error.HookTimedOut, reg.runShellHook(case[0], case[1], .fromMilliseconds(100)));
        try std.testing.expect(start.untilNow(io).raw.toMilliseconds() < 2000);
    }
}

test "shell hook timeout reaps a slow-to-exit child off the calling thread" {
    const io = std.testing.io;
    // Leave this isolated child alive on purpose to model a hook that has been
    // sent SIGKILL but cannot exit yet. It ends on its own even if the test fails.
    const child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sleep", "3" } });
    const pid = child.id.?;
    const start = Io.Clock.Timestamp.now(io, .awake);
    const reaper = reapHookAsync(pid);
    const cleanup_ms = start.untilNow(io).raw.toMilliseconds();
    var status: c_int = undefined;
    if (reaper) |thread| thread.join() else _ = posix.system.waitpid(pid, &status, 0);

    try std.testing.expect(cleanup_ms < 2000);
    try std.testing.expect(reaper != null);
    try std.testing.expectEqual(posix.E.CHILD, posix.errno(posix.system.waitpid(pid, &status, posix.W.NOHANG)));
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
