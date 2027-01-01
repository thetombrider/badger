const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");
const provider = @import("provider.zig");
const tools = @import("tools.zig");
const PluginManager = @import("plugins.zig").PluginManager;
const HookRegistry = @import("hooks.zig").HookRegistry;
const McpManager = @import("mcp.zig").McpManager;
const session = @import("session.zig");

pub const default_system_prompt =
    \\You are badger, a concise, capable coding agent running in a terminal.
    \\Use the provided tools to inspect files, make targeted edits, and verify changes with commands.
    \\Be direct and accurate. Prefer minimal edits and verify your work.
;

pub const AgentCallbacks = struct {
    ctx: ?*anyopaque = null,
    on_text_delta: ?*const fn (ctx: ?*anyopaque, chunk: []const u8) void = null,
    on_tool_result: ?*const fn (
        ctx: ?*anyopaque,
        agent_name: []const u8,
        tool_name: []const u8,
        tool_args: []const u8,
        summary: []const u8,
        tool_output: []const u8,
        render_lines: []const []const u8,
        is_error: bool,
    ) void = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

pub const Dependencies = struct {
    hooks: *HookRegistry,
    mcp: *McpManager,
    plugins: *PluginManager,
};

pub const Agent = struct {
    gpa: std.mem.Allocator,
    io: Io,
    name: []u8,
    deps: Dependencies,
    provider_config: types.ProviderConfig,
    provider_client: provider.ProviderClient,
    messages: std.ArrayList(types.Message) = .empty,
    usage: types.Usage = .{},
    session_id: ?[]u8 = null,
    last_error: ?[]u8 = null,
    max_steps: usize = 25,
    tool_traces: session.ToolTraceLog,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        name: []const u8,
        deps: Dependencies,
        provider_config: types.ProviderConfig,
        custom_system_prompt: ?[]const u8,
        session_id: ?[]const u8,
    ) !Agent {
        var self: Agent = .{
            .gpa = gpa,
            .io = io,
            .name = try gpa.dupe(u8, name),
            .deps = deps,
            .provider_config = provider_config,
            .provider_client = provider.ProviderClient.init(gpa, io),
            .tool_traces = .{ .gpa = gpa, .io = io },
            .session_id = if (session_id) |sid| try gpa.dupe(u8, sid) else null,
        };
        errdefer self.deinit();

        const sys = try gpa.dupe(u8, custom_system_prompt orelse default_system_prompt);
        errdefer gpa.free(sys);

        try self.messages.append(gpa, .{
            .role = .system,
            .content = sys,
        });

        return self;
    }

    pub fn deinit(self: *Agent) void {
        self.provider_client.deinit();
        self.tool_traces.deinit();
        self.gpa.free(self.name);
        if (self.session_id) |sid| self.gpa.free(sid);
        if (self.last_error) |e| self.gpa.free(e);
        for (self.messages.items) |*m| m.deinit(self.gpa);
        self.messages.deinit(self.gpa);
    }

    pub fn clearLastError(self: *Agent) void {
        if (self.last_error) |e| {
            self.gpa.free(e);
            self.last_error = null;
        }
    }

    pub fn clearHistory(self: *Agent) void {
        if (self.messages.items.len <= 1) return;
        for (self.messages.items[1..]) |*m| m.deinit(self.gpa);
        self.messages.shrinkRetainingCapacity(1);
    }

    pub fn compactHistory(self: *Agent) !void {
        if (self.messages.items.len <= 6) return;
        const drop_count = self.messages.items.len - 5;
        for (self.messages.items[1 .. 1 + drop_count]) |*m| m.deinit(self.gpa);
        const remaining = self.messages.items[1 + drop_count ..];
        const summary = try std.fmt.allocPrint(
            self.gpa,
            "[compacted {d} earlier messages to save context]",
            .{drop_count},
        );
        self.messages.items[1] = .{ .role = .system, .content = summary };
        std.mem.copyForwards(types.Message, self.messages.items[2 .. 2 + remaining.len], remaining);
        self.messages.shrinkRetainingCapacity(2 + remaining.len);
    }

    pub fn loadSavedMessages(self: *Agent, saved: *std.ArrayList(types.Message)) !void {
        try self.messages.ensureUnusedCapacity(self.gpa, saved.items.len);
        for (saved.items) |m| {
            if (m.role == .system) {
                var tmp = m;
                tmp.deinit(self.gpa);
                continue;
            }
            self.messages.appendAssumeCapacity(m);
        }
        saved.clearRetainingCapacity();
    }

    pub fn runTurn(self: *Agent, user_input: []const u8, callbacks: AgentCallbacks) ![]u8 {
        return self.runTurnWithImages(user_input, &.{}, callbacks);
    }

    pub fn runTurnWithImages(
        self: *Agent,
        user_input: []const u8,
        images: []const types.ImageAttachment,
        callbacks: AgentCallbacks,
    ) ![]u8 {
        self.clearLastError();

        var pre_dec: @import("hooks.zig").Decision = self.deps.hooks.dispatch(.{
            .event = .pre_turn,
            .agent_name = self.name,
            .message = user_input,
        }) catch .{ .allow = true };
        defer pre_dec.deinit(self.gpa);
        if (!pre_dec.allow) {
            return self.gpa.dupe(u8, pre_dec.reason orelse "Turn blocked by pre_turn hook");
        }
        defer self.provider_client.finishTurn();

        var cloned_images: []types.ImageAttachment = &.{};
        if (images.len > 0) {
            const buf = try self.gpa.alloc(types.ImageAttachment, images.len);
            var n_cloned: usize = 0;
            errdefer {
                for (buf[0..n_cloned]) |*img| img.deinit(self.gpa);
                self.gpa.free(buf);
            }
            for (images, 0..) |img, i| {
                buf[i] = try img.clone(self.gpa);
                n_cloned += 1;
            }
            cloned_images = buf;
        }
        var user_msg_appended = false;
        errdefer if (!user_msg_appended and cloned_images.len > 0) {
            for (cloned_images) |*img| img.deinit(self.gpa);
            self.gpa.free(cloned_images);
        };

        const user_content = try self.gpa.dupe(u8, user_input);
        errdefer if (!user_msg_appended) self.gpa.free(user_content);

        const user_msg: types.Message = .{
            .role = .user,
            .content = user_content,
            .images = cloned_images,
        };
        try self.messages.append(self.gpa, user_msg);
        user_msg_appended = true;
        const user_msg_idx = self.messages.items.len - 1;
        if (self.session_id) |sid| {
            session.appendMessage(self.gpa, self.io, sid, self.name, user_msg) catch {};
        }

        var tool_defs: std.ArrayList(types.ToolDef) = .empty;
        defer tool_defs.deinit(self.gpa);
        try self.deps.plugins.appendToolDefs(&tool_defs);
        try self.deps.mcp.appendToolDefs(&tool_defs);

        var final_text: std.ArrayList(u8) = .empty;
        errdefer final_text.deinit(self.gpa);

        var step: usize = 0;
        while (step < self.max_steps) : (step += 1) {
            if (callbacks.cancel_flag) |cf| {
                if (cf.load(.acquire)) {
                    if (step == 0 and user_msg_idx < self.messages.items.len) {
                        var failed = self.messages.orderedRemove(user_msg_idx);
                        failed.deinit(self.gpa);
                    }
                    return error.TurnCancelled;
                }
            }

            var comp = self.provider_client.streamCompletion(
                self.provider_config,
                self.messages.items,
                tool_defs.items,
                .{
                    .ctx = callbacks.ctx,
                    .on_text_delta = callbacks.on_text_delta,
                    .cancel_flag = callbacks.cancel_flag,
                    .error_detail = &self.last_error,
                },
            ) catch |err| {
                if (step == 0 and user_msg_idx < self.messages.items.len) {
                    var failed = self.messages.orderedRemove(user_msg_idx);
                    failed.deinit(self.gpa);
                }
                return err;
            };
            defer comp.deinit(self.gpa);

            self.usage.add(comp.usage);

            var cloned_tcs = try self.gpa.alloc(types.ToolCall, comp.tool_calls.len);
            var cloned_n: usize = 0;
            var assistant_msg_appended = false;
            errdefer if (!assistant_msg_appended) {
                for (cloned_tcs[0..cloned_n]) |*tc| tc.deinit(self.gpa);
                self.gpa.free(cloned_tcs);
            };
            for (comp.tool_calls, 0..) |tc, i| {
                cloned_tcs[i] = try tc.clone(self.gpa);
                cloned_n += 1;
            }

            const assistant_content = if (comp.content.len > 0) try self.gpa.dupe(u8, comp.content) else null;
            errdefer if (!assistant_msg_appended) {
                if (assistant_content) |c| self.gpa.free(c);
            };

            const assistant_msg: types.Message = .{
                .role = .assistant,
                .content = assistant_content,
                .tool_calls = cloned_tcs,
                .responses_output_json = comp.responses_output_json,
            };
            try self.messages.append(self.gpa, assistant_msg);
            comp.responses_output_json = null;
            assistant_msg_appended = true;
            if (self.session_id) |sid| {
                session.appendMessage(self.gpa, self.io, sid, self.name, assistant_msg) catch {};
            }

            if (comp.content.len > 0) {
                final_text.clearRetainingCapacity();
                try final_text.appendSlice(self.gpa, comp.content);
            }

            if (comp.tool_calls.len == 0) break;

            for (comp.tool_calls) |tc| {
                var outcome = try self.dispatchToolCall(tc);
                defer outcome.deinit(self.gpa);

                self.tool_traces.record(self.session_id, self.name, tc.name, outcome.summary, outcome.output, outcome.is_error);
                if (callbacks.on_tool_result) |cb| {
                    cb(callbacks.ctx, self.name, tc.name, tc.arguments, outcome.summary, outcome.output, outcome.render_lines, outcome.is_error);
                }

                const max_model_bytes = 24 * 1024;
                const model_content = if (outcome.output.len > max_model_bytes)
                    try std.fmt.allocPrint(
                        self.gpa,
                        "{s}\n... [truncated {d} bytes; user can press Ctrl+O for full output]",
                        .{ outcome.output[0..max_model_bytes], outcome.output.len - max_model_bytes },
                    )
                else
                    try self.gpa.dupe(u8, outcome.output);

                const tool_msg: types.Message = .{
                    .role = .tool,
                    .content = model_content,
                    .tool_call_id = try self.gpa.dupe(u8, tc.id),
                    .tool_name = try self.gpa.dupe(u8, tc.name),
                };
                try self.messages.append(self.gpa, tool_msg);
                if (self.session_id) |sid| {
                    session.appendMessage(self.gpa, self.io, sid, self.name, tool_msg) catch {};
                }
            }
        }

        var post_dec: @import("hooks.zig").Decision = self.deps.hooks.dispatch(.{
            .event = .post_turn,
            .agent_name = self.name,
            .message = final_text.items,
        }) catch .{ .allow = true };
        post_dec.deinit(self.gpa);

        return final_text.toOwnedSlice(self.gpa);
    }

    fn dispatchToolCall(self: *Agent, tc: types.ToolCall) !tools.ToolOutcome {
        var pre: @import("hooks.zig").Decision = self.deps.hooks.dispatch(.{
            .event = .pre_tool,
            .agent_name = self.name,
            .tool_name = tc.name,
            .tool_args = tc.arguments,
        }) catch .{ .allow = true };
        defer pre.deinit(self.gpa);

        if (!pre.allow) {
            const reason = pre.reason orelse "blocked by pre_tool hook";
            return .{
                .summary = try std.fmt.allocPrint(self.gpa, "{s} (blocked by hook)", .{tc.name}),
                .output = try std.fmt.allocPrint(self.gpa, "Tool call blocked: {s}", .{reason}),
                .is_error = true,
            };
        }

        const outcome: tools.ToolOutcome = blk: {
            if (try self.deps.plugins.tryCallTool(tc.name, tc.arguments)) |plugin_out| {
                break :blk plugin_out;
            }
            const mcp_result = self.deps.mcp.tryCallTool(tc.name, tc.arguments) catch |err| {
                if (err == error.OutOfMemory) return err;
                const summary = try std.fmt.allocPrint(self.gpa, "{s} (mcp error)", .{tc.name});
                errdefer self.gpa.free(summary);
                break :blk .{
                    .summary = summary,
                    .output = try std.fmt.allocPrint(self.gpa, "MCP tool call failed: {s}", .{@errorName(err)}),
                    .is_error = true,
                };
            };
            if (mcp_result) |result| {
                errdefer self.gpa.free(result.output);
                break :blk .{
                    .summary = try std.fmt.allocPrint(self.gpa, "{s} (mcp {s})", .{ tc.name, if (result.is_error) "error" else "ok" }),
                    .output = result.output,
                    .is_error = result.is_error,
                };
            }
            break :blk .{
                .summary = try std.fmt.allocPrint(self.gpa, "{s} (unknown tool)", .{tc.name}),
                .output = try std.fmt.allocPrint(self.gpa, "Unknown tool: {s}", .{tc.name}),
                .is_error = true,
            };
        };

        var post: @import("hooks.zig").Decision = self.deps.hooks.dispatch(.{
            .event = .post_tool,
            .agent_name = self.name,
            .tool_name = tc.name,
            .tool_args = tc.arguments,
            .tool_output = outcome.output,
        }) catch .{ .allow = true };
        post.deinit(self.gpa);

        return outcome;
    }
};

test "runTurn replays tool results through the provider seam and rolls back a cancelled first step" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const hooks = @import("hooks.zig");
    const Mock = struct {
        calls: usize = 0,
        events: std.ArrayList(hooks.Event) = .empty,
        tool_output_seen: bool = false,
        final_text_seen: bool = false,

        fn hook(ctx: ?*anyopaque, allocator: std.mem.Allocator, payload: hooks.HookPayload) hooks.Decision {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.events.append(allocator, payload.event) catch unreachable;
            if (payload.event == .post_tool) {
                self.tool_output_seen = std.mem.indexOf(u8, payload.tool_output orelse "", "fixture-output") != null;
            }
            if (payload.event == .post_turn) {
                self.final_text_seen = std.mem.eql(u8, payload.message orelse "", "Tool finished.");
            }
            return .{};
        }

        fn stream(ctx: ?*anyopaque, allocator: std.mem.Allocator, cfg: types.ProviderConfig, messages: []const types.Message, defs: []const types.ToolDef, callbacks: provider.StreamCallbacks) !provider.CompletionResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            try std.testing.expectEqualStrings("fake-agent-key", cfg.api_key);
            const last = messages[messages.len - 1];
            switch (self.calls) {
                1 => {
                    try std.testing.expectEqual(.user, last.role);
                    try std.testing.expectEqualStrings("Run the fixture tool", last.content.?);
                    for (defs) |def| {
                        if (std.mem.eql(u8, def.name, "bash")) break;
                    } else return error.MissingBashTool;
                    const calls = try allocator.alloc(types.ToolCall, 1);
                    errdefer allocator.free(calls);
                    calls[0] = try (types.ToolCall{
                        .id = @constCast("call-1"),
                        .name = @constCast("bash"),
                        .arguments = @constCast("{\"command\":\"printf fixture-output\"}"),
                    }).clone(allocator);
                    return .{ .content = &.{}, .tool_calls = calls, .usage = .{ .total_tokens = 3 }, .finish_reason = &.{} };
                },
                2 => {
                    try std.testing.expectEqual(.tool, last.role);
                    try std.testing.expectEqualStrings("call-1", last.tool_call_id.?);
                    try std.testing.expect(std.mem.indexOf(u8, last.content.?, "fixture-output") != null);
                    return .{
                        .content = try allocator.dupe(u8, "Tool finished."),
                        .tool_calls = &.{},
                        .usage = .{ .total_tokens = 4 },
                        .finish_reason = &.{},
                    };
                },
                3 => {
                    try std.testing.expectEqualStrings("Cancel during stream", last.content.?);
                    callbacks.cancel_flag.?.store(true, .release);
                    return .{
                        .content = try allocator.dupe(u8, "Discarded after cancellation"),
                        .tool_calls = &.{},
                        .usage = .{ .total_tokens = 100 },
                        .finish_reason = &.{},
                    };
                },
                else => return error.UnexpectedProviderCall,
            }
        }
    };
    var mock: Mock = .{};
    defer mock.events.deinit(gpa);
    var hook_reg = hooks.HookRegistry.init(gpa, io);
    defer hook_reg.deinit();
    for ([_]hooks.Event{ .pre_turn, .pre_tool, .post_tool, .post_turn }) |event| {
        try hook_reg.addNative(.{ .event = event, .ctx = &mock, .callback = Mock.hook });
    }
    var mcp_mgr = @import("mcp.zig").McpManager.init(gpa, io);
    defer mcp_mgr.deinit();
    var plugin_mgr = @import("plugins.zig").PluginManager.init(gpa, io);
    defer plugin_mgr.deinit();
    try plugin_mgr.registerBuiltins();

    const cfg: types.ProviderConfig = .{ .preset = .custom, .base_url = "http://127.0.0.1:1/v1", .api_key = "fake-agent-key" };
    var agent = try Agent.init(gpa, io, "main", .{ .hooks = &hook_reg, .mcp = &mcp_mgr, .plugins = &plugin_mgr }, cfg, null, null);
    defer agent.deinit();
    agent.provider_client.stream_fn = Mock.stream;
    agent.provider_client.stream_ctx = &mock;

    const reply = try agent.runTurn("Run the fixture tool", .{});
    defer gpa.free(reply);
    try std.testing.expectEqualStrings("Tool finished.", reply);
    try std.testing.expect(mock.tool_output_seen and mock.final_text_seen);
    try std.testing.expectEqual(7, agent.usage.total_tokens);

    const history_len = agent.messages.items.len;
    var flag: std.atomic.Value(bool) = .init(false);
    try std.testing.expectError(error.TurnCancelled, agent.runTurn("Cancel during stream", .{ .cancel_flag = &flag }));
    try std.testing.expectEqual(history_len, agent.messages.items.len);
    try std.testing.expectEqual(7, agent.usage.total_tokens);
    try std.testing.expectEqual(3, mock.calls);
    try std.testing.expectEqualSlices(hooks.Event, &.{ .pre_turn, .pre_tool, .post_tool, .post_turn, .pre_turn }, mock.events.items);
}

test "an agent opens a fresh connection after the provider closes its idle socket" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Fixture = struct {
        fn replyThenClose(listener: *Io.net.Server, fixture_io: Io) !void {
            const socket = try listener.accept(fixture_io);
            defer socket.close(fixture_io);
            var read_buf: [4096]u8 = undefined;
            var write_buf: [4096]u8 = undefined;
            var input = socket.reader(fixture_io, &read_buf);
            var output = socket.writer(fixture_io, &write_buf);
            var http = std.http.Server.init(&input.interface, &output.interface);
            var req = try http.receiveHead();
            const body = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\ndata: [DONE]\n\n";
            // Advertise keep-alive, but close after the reply, as on idle timeout.
            try req.respond(body, .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }} });
        }

        fn deadline(fixture_io: Io, cancel: *std.atomic.Value(bool)) !void {
            try Io.sleep(fixture_io, .fromSeconds(3), .awake);
            cancel.store(true, .release);
        }
    };
    const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try bind.listen(io, .{});
    defer listener.deinit(io);
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
    defer gpa.free(url);
    var hooks = @import("hooks.zig").HookRegistry.init(gpa, io);
    defer hooks.deinit();
    var mcp = @import("mcp.zig").McpManager.init(gpa, io);
    defer mcp.deinit();
    var plugins = @import("plugins.zig").PluginManager.init(gpa, io);
    defer plugins.deinit();
    const config: types.ProviderConfig = .{ .preset = .custom, .base_url = url, .api_key = "fake-turn-key" };
    var agent = try Agent.init(gpa, io, "main", .{ .hooks = &hooks, .mcp = &mcp, .plugins = &plugins }, config, null, null);
    defer agent.deinit();
    var flag: std.atomic.Value(bool) = .init(false);
    var watchdog = try io.concurrent(Fixture.deadline, .{ io, &flag });
    defer watchdog.cancel(io) catch {};
    for ([_][]const u8{ "first task", "follow-up" }) |prompt| {
        var fixture = try io.concurrent(Fixture.replyThenClose, .{ &listener, io });
        defer fixture.cancel(io) catch {};
        const text = try agent.runTurn(prompt, .{ .cancel_flag = &flag });
        defer gpa.free(text);
        try std.testing.expectEqualStrings("ok", text);
        try fixture.await(io); // The previous server socket is closed before the next turn.
    }
}

test "runTurnWithImages does not double-free or leave dangling image on failed turn" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const hooks_mod = @import("hooks.zig");
    const mcp_mod = @import("mcp.zig");
    const plugins_mod = @import("plugins.zig");

    var hook_reg = hooks_mod.HookRegistry.init(gpa, io);
    defer hook_reg.deinit();
    var mcp_mgr = mcp_mod.McpManager.init(gpa, io);
    defer mcp_mgr.deinit();
    var plugin_mgr = plugins_mod.PluginManager.init(gpa, io);
    defer plugin_mgr.deinit();

    const cfg: types.ProviderConfig = .{
        .preset = .custom,
        .base_url = "http://127.0.0.1:1/v1",
        .model = "test-model",
    };
    var agent = try Agent.init(gpa, io, "main", .{ .hooks = &hook_reg, .mcp = &mcp_mgr, .plugins = &plugin_mgr }, cfg, null, null);
    defer agent.deinit();

    var img = [_]types.ImageAttachment{.{
        .mime_type = @constCast("image/png"),
        .data_url = @constCast("data:image/png;base64,AAAA"),
        .label = @constCast("clip.png"),
    }};

    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(
        error.TurnCancelled,
        agent.runTurnWithImages("describe this image", &img, .{ .cancel_flag = &cancelled }),
    );
    // Failed step-0 user message was cleanly rolled back without double-freeing images
    try std.testing.expectEqual(@as(usize, 1), agent.messages.items.len);
}
