const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");
const provider = @import("provider.zig");
const tools = @import("tools.zig");
const ipc = @import("ipc_bus.zig");
const peer_launcher = @import("peer_launcher.zig");
const PluginManager = @import("plugins.zig").PluginManager;
const HookRegistry = @import("hooks.zig").HookRegistry;
const McpManager = @import("mcp.zig").McpManager;
const ToolCallContext = @import("plugins.zig").ToolCallContext;
const session = @import("session.zig");

pub const default_system_prompt =
    \\You are badger, a concise, capable coding agent running in a terminal.
    \\Use the provided tools to inspect files, make targeted edits, and verify changes with commands.
    \\You can collaborate with sibling peer agents using `spawn_agent`, `send_message`, `read_messages`, and `list_agents`. Use `restart_agent` to give a completed peer a new task in the same process.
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
    bus: ?*ipc.IpcBus = null,
    launcher: ?*peer_launcher.PeerLauncher = null,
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
    publish_tool_events: bool = false,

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
            .session_id = if (session_id) |sid| try gpa.dupe(u8, sid) else null,
        };
        errdefer self.deinit();

        const sys = try std.fmt.allocPrint(gpa, "{s}\n\nYour peer name on the multi-process agent bus is '{s}'. You can spawn sibling peer processes with spawn_agent and chat directly with any peer via send_message / read_messages / list_agents.", .{ custom_system_prompt orelse default_system_prompt, name });

        try self.messages.append(gpa, .{
            .role = .system,
            .content = sys,
        });

        return self;
    }

    pub fn deinit(self: *Agent) void {
        self.provider_client.deinit();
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
            try self.injectUnreadPeerMessages();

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

                if (self.deps.bus) |bus| {
                    bus.recordTrace(self.name, tc.name, outcome.summary, outcome.output, outcome.is_error);
                    if (self.publish_tool_events) {
                        bus.publishEvent("tool", self.name, tc.name, outcome.summary, outcome.output, outcome.is_error);
                    }
                }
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

    fn injectUnreadPeerMessages(self: *Agent) !void {
        const bus = self.deps.bus orelse return;
        var unread = try bus.readMessages(self.name, 0);
        defer {
            for (unread.items) |*m| m.deinit(self.gpa);
            unread.deinit(self.gpa);
        }
        if (unread.items.len == 0) return;

        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        try aw.writer.writeAll("[Incoming peer messages]\n");
        for (unread.items) |m| {
            try aw.writer.print("From {s}: {s}\n", .{ m.from, m.body });
        }

        try self.messages.append(self.gpa, .{
            .role = .user,
            .content = try aw.toOwnedSlice(),
        });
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

        const context: ToolCallContext = .{
            .peer = if (self.deps.bus != null) .{ .ctx = self, .call = callPeerToolProvider } else null,
        };
        const outcome: tools.ToolOutcome = blk: {
            if (try self.deps.plugins.tryCallTool(tc.name, tc.arguments, context)) |plugin_out| {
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

    fn callPeerToolProvider(
        ctx: *anyopaque,
        tool_name: []const u8,
        arguments_json: []const u8,
    ) !?tools.ToolOutcome {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        return self.tryExecPeerTool(tool_name, arguments_json);
    }

    fn tryExecPeerTool(self: *Agent, name: []const u8, arguments_json: []const u8) !?tools.ToolOutcome {
        const bus = self.deps.bus orelse return null;
        if (std.mem.eql(u8, name, "list_agents")) {
            const listing = try bus.listAgentsFormatted(self.gpa);
            return .{
                .summary = try self.gpa.dupe(u8, "list_agents"),
                .output = listing,
                .is_error = false,
            };
        }

        if (std.mem.eql(u8, name, "restart_agent")) {
            const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, arguments_json, .{}) catch
                return try self.restartToolError("Invalid JSON arguments");
            defer parsed.deinit();
            const target = getStr(parsed.value, "name") orelse return try self.restartToolError("Missing required parameter: name");
            const task = getStr(parsed.value, "task") orelse return try self.restartToolError("Missing required parameter: task");
            const pid = bus.restartPeer(self.name, target, task, .{ .ctx = self, .check = checkPeerMessage }) catch |err| return try self.restartToolError(switch (err) {
                error.PeerNotRestartable => "The peer is not in a restartable done state.",
                error.PeerNotAlive => "The peer process has exited. Its PID cannot be reused.",
                error.PeerNotFound => "No sibling peer with that name is registered.",
                error.PeerHasPendingWork => "The peer already has pending work.",
                error.InvalidRestartTarget => "Specify a single sibling peer by name.",
                error.EmptyRestartTask => "The task must not be empty.",
                error.SwarmShuttingDown => "The swarm is shutting down.",
                error.BlockedByHook => "A peer message hook blocked the restart.",
                else => @errorName(err),
            });
            const summary = try std.fmt.allocPrint(self.gpa, "restart_agent {s} (task queued)", .{target});
            errdefer self.gpa.free(summary);
            return .{
                .summary = summary,
                .output = try std.fmt.allocPrint(self.gpa, "Queued a new task for '{s}' in its existing process (PID {d}).", .{ target, pid }),
            };
        }

        if (std.mem.eql(u8, name, "send_message")) {
            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, arguments_json, .{}) catch {
                return .{
                    .summary = try self.gpa.dupe(u8, "send_message (invalid json)"),
                    .output = try self.gpa.dupe(u8, "Invalid JSON arguments"),
                    .is_error = true,
                };
            };
            defer parsed.deinit();
            const to = getStr(parsed.value, "to") orelse return .{
                .summary = try self.gpa.dupe(u8, "send_message (missing to)"),
                .output = try self.gpa.dupe(u8, "Missing required parameter: to"),
                .is_error = true,
            };
            const body = getStr(parsed.value, "message") orelse return .{
                .summary = try self.gpa.dupe(u8, "send_message (missing message)"),
                .output = try self.gpa.dupe(u8, "Missing required parameter: message"),
                .is_error = true,
            };
            const delivered = self.sendPeerMessage(self.name, to, body) catch |err| {
                return .{
                    .summary = try std.fmt.allocPrint(self.gpa, "send_message -> {s} ({s})", .{ to, @errorName(err) }),
                    .output = try std.fmt.allocPrint(self.gpa, "Failed to send message: {s}", .{@errorName(err)}),
                    .is_error = true,
                };
            };
            return .{
                .summary = try std.fmt.allocPrint(self.gpa, "send_message -> {s} ({d} delivered)", .{ to, delivered }),
                .output = try std.fmt.allocPrint(self.gpa, "Delivered message to {d} peer(s) ({s})", .{ delivered, to }),
                .is_error = delivered == 0,
            };
        }

        if (std.mem.eql(u8, name, "read_messages")) {
            var wait_ms: u32 = 0;
            if (std.json.parseFromSlice(std.json.Value, self.gpa, arguments_json, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("wait_ms")) |wv| {
                        if (wv == .integer and wv.integer > 0) {
                            wait_ms = @intCast(@min(wv.integer, 30_000));
                        }
                    }
                }
            } else |_| {}

            var msgs = try bus.readMessages(self.name, wait_ms);
            defer {
                for (msgs.items) |*m| m.deinit(self.gpa);
                msgs.deinit(self.gpa);
            }

            if (msgs.items.len == 0) {
                return .{
                    .summary = try self.gpa.dupe(u8, "read_messages (0 unread)"),
                    .output = try self.gpa.dupe(u8, "(no unread messages)"),
                    .is_error = false,
                };
            }

            var aw: Io.Writer.Allocating = .init(self.gpa);
            defer aw.deinit();
            for (msgs.items) |m| {
                try aw.writer.print("[from {s}] {s}\n", .{ m.from, m.body });
            }
            return .{
                .summary = try std.fmt.allocPrint(self.gpa, "read_messages ({d} received)", .{msgs.items.len}),
                .output = try aw.toOwnedSlice(),
                .is_error = false,
            };
        }

        if (std.mem.eql(u8, name, "spawn_agent")) {
            const launcher = self.deps.launcher orelse return null;
            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, arguments_json, .{}) catch {
                return .{
                    .summary = try self.gpa.dupe(u8, "spawn_agent (invalid json)"),
                    .output = try self.gpa.dupe(u8, "Invalid JSON arguments"),
                    .is_error = true,
                };
            };
            defer parsed.deinit();

            const peer_name = getStr(parsed.value, "name") orelse return .{
                .summary = try self.gpa.dupe(u8, "spawn_agent (missing name)"),
                .output = try self.gpa.dupe(u8, "Missing required parameter: name"),
                .is_error = true,
            };
            const task = getStr(parsed.value, "task") orelse return .{
                .summary = try self.gpa.dupe(u8, "spawn_agent (missing task)"),
                .output = try self.gpa.dupe(u8, "Missing required parameter: task"),
                .is_error = true,
            };
            var model_ov = getStr(parsed.value, "model");
            var sp_ov = getStr(parsed.value, "system_prompt");

            if (getStr(parsed.value, "profile")) |prof_name| {
                if (self.deps.plugins.findPeerProfile(prof_name)) |prof| {
                    if (sp_ov == null) sp_ov = prof.system_prompt;
                    if (model_ov == null) model_ov = prof.model;
                }
            }

            var dec: @import("hooks.zig").Decision = self.deps.hooks.dispatch(.{
                .event = .peer_spawn,
                .agent_name = self.name,
                .peer_name = peer_name,
                .message = task,
            }) catch .{ .allow = true };
            defer dec.deinit(self.gpa);
            if (!dec.allow) {
                return .{
                    .summary = try std.fmt.allocPrint(self.gpa, "spawn_agent {s} (blocked)", .{peer_name}),
                    .output = try std.fmt.allocPrint(self.gpa, "Spawn blocked by hook: {s}", .{dec.reason orelse "denied"}),
                    .is_error = true,
                };
            }

            const use_worktree = if (parsed.value == .object) blk: {
                if (parsed.value.object.get("worktree")) |wv| {
                    if (wv == .bool) break :blk wv.bool;
                }
                break :blk false;
            } else false;

            launcher.spawnPeer(bus, self.provider_config, .{
                .spawner = self.name,
                .name = peer_name,
                .task = task,
                .model = model_ov,
                .system_prompt = sp_ov,
                .use_worktree = use_worktree,
            }) catch |err| {
                return .{
                    .summary = try std.fmt.allocPrint(self.gpa, "spawn_agent {s} ({s})", .{ peer_name, @errorName(err) }),
                    .output = try std.fmt.allocPrint(self.gpa, "Failed to spawn sibling peer process '{s}': {s}", .{ peer_name, @errorName(err) }),
                    .is_error = true,
                };
            };

            return .{
                .summary = try std.fmt.allocPrint(self.gpa, "spawn_agent {s} (process started)", .{peer_name}),
                .output = try std.fmt.allocPrint(self.gpa, "Spawned sibling peer process '{s}'. Use send_message(to='{s}', ...) and read_messages(wait_ms=...) to chat with it.", .{ peer_name, peer_name }),
                .is_error = false,
            };
        }

        return null;
    }

    pub fn sendPeerMessage(self: *Agent, from: []const u8, to: []const u8, body: []const u8) !usize {
        const bus = self.deps.bus orelse return error.NoPeerBus;
        try checkPeerMessage(self, from, to, body);
        return bus.sendMessage(from, to, body);
    }

    fn checkPeerMessage(ctx: *anyopaque, from: []const u8, to: []const u8, body: []const u8) !void {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        var dec: @import("hooks.zig").Decision = self.deps.hooks.dispatch(.{
            .event = .peer_message,
            .agent_name = from,
            .peer_name = to,
            .message = body,
        }) catch .{ .allow = true };
        defer dec.deinit(self.gpa);
        if (!dec.allow) return error.BlockedByHook;
    }

    fn restartToolError(self: *Agent, detail: []const u8) !tools.ToolOutcome {
        const summary = try self.gpa.dupe(u8, "restart_agent (rejected)");
        errdefer self.gpa.free(summary);
        return .{ .summary = summary, .output = try self.gpa.dupe(u8, detail), .is_error = true };
    }
};

/// Runs a standalone peer. It stays alive after completion so it can receive
/// follow-up work without losing its process or conversation.
pub fn runPeerProcess(
    gpa: std.mem.Allocator,
    io: Io,
    deps: Dependencies,
    config: types.ProviderConfig,
    peer_name: []const u8,
    spawner_name: []const u8,
    task: []const u8,
    system_prompt_override: ?[]const u8,
) !void {
    const hub = deps.bus orelse return error.NoPeerBus;
    const spawn_note = try std.fmt.allocPrint(gpa, "pid {d} joined bus", .{ipc.currentPid()});
    defer gpa.free(spawn_note);
    hub.publishEvent("spawn", peer_name, spawner_name, spawn_note, null, false);

    var peer = try Agent.init(gpa, io, peer_name, deps, config, system_prompt_override, if (hub.session_id.len > 0) hub.session_id else null);
    defer peer.deinit();
    peer.publish_tool_events = true;

    if (task.len > 0) {
        const initial_prompt = try std.fmt.allocPrint(
            gpa,
            "Sibling peer '{s}' spawned you (separate process, pid {d}) with this task:\n{s}\n\nCollaborate directly with '{s}' and other peers via `send_message` and `read_messages`. After your turn you will remain online to receive follow-up messages.",
            .{ spawner_name, ipc.currentPid(), task, spawner_name },
        );
        defer gpa.free(initial_prompt);

        const first_reply = peer.runTurn(initial_prompt, .{}) catch |err| {
            hub.setPeerStatus(peer_name, config.model, .failed);
            const fail_msg = try std.fmt.allocPrint(gpa, "Peer '{s}' failed: {s}", .{ peer_name, @errorName(err) });
            defer gpa.free(fail_msg);
            _ = peer.sendPeerMessage(peer_name, spawner_name, fail_msg) catch {};
            return;
        };
        defer gpa.free(first_reply);
        if (first_reply.len > 0) hub.appendRoomMessage(peer_name, spawner_name, first_reply);
        hub.markPeerReadyToRestart(peer_name, config.model);
    } else {
        hub.setPeerStatus(peer_name, config.model, .idle);
    }

    while (!hub.isShutdownSignaled()) {
        var incoming = try hub.readMessages(peer_name, 2000);
        defer {
            for (incoming.items) |*m| m.deinit(gpa);
            incoming.deinit(gpa);
        }

        if (hub.isShutdownSignaled()) break;
        if (incoming.items.len == 0) continue;

        hub.setPeerStatus(peer_name, config.model, .running);

        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try aw.writer.writeAll("New messages from sibling peers:\n");
        for (incoming.items) |m| {
            try aw.writer.print("From {s}: {s}\n", .{ m.from, m.body });
        }
        try aw.writer.writeAll("\nRespond using `send_message` to the peer(s) if a reply is needed.");

        const follow_reply = peer.runTurn(aw.written(), .{}) catch {
            hub.setPeerStatus(peer_name, config.model, .failed);
            return;
        };
        defer gpa.free(follow_reply);
        if (follow_reply.len > 0) hub.appendRoomMessage(peer_name, incoming.items[0].from, follow_reply);
        hub.markPeerReadyToRestart(peer_name, config.model);
    }

    hub.setPeerStatus(peer_name, config.model, .done);
}

fn getStr(val: std.json.Value, key: []const u8) ?[]const u8 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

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
                self.tool_output_seen = std.mem.indexOf(u8, payload.tool_output orelse "", "fixture-peer") != null;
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
                    try std.testing.expectEqualStrings("List peers", last.content.?);
                    for (defs) |def| {
                        if (std.mem.eql(u8, def.name, "list_agents")) break;
                    } else return error.MissingListAgentsTool;
                    const calls = try allocator.alloc(types.ToolCall, 1);
                    errdefer allocator.free(calls);
                    calls[0] = try (types.ToolCall{
                        .id = @constCast("call-1"),
                        .name = @constCast("list_agents"),
                        .arguments = @constCast("{}"),
                    }).clone(allocator);
                    return .{ .content = &.{}, .tool_calls = calls, .usage = .{ .total_tokens = 3 }, .finish_reason = &.{} };
                },
                2 => {
                    try std.testing.expectEqual(.tool, last.role);
                    try std.testing.expectEqualStrings("call-1", last.tool_call_id.?);
                    try std.testing.expect(std.mem.indexOf(u8, last.content.?, "fixture-peer") != null);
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

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bus_dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    defer gpa.free(bus_dir);
    const cfg: types.ProviderConfig = .{ .preset = .custom, .base_url = "http://127.0.0.1:1/v1", .api_key = "fake-agent-key" };
    var hub = try ipc.IpcBus.init(gpa, io, bus_dir);
    defer hub.deinit();
    try hub.registerPeer("fixture-peer", "mock", .idle);

    var agent = try Agent.init(gpa, io, "main", .{ .bus = &hub, .hooks = &hook_reg, .mcp = &mcp_mgr, .plugins = &plugin_mgr }, cfg, null, null);
    defer agent.deinit();
    agent.provider_client.stream_fn = Mock.stream;
    agent.provider_client.stream_ctx = &mock;

    const reply = try agent.runTurn("List peers", .{});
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

test "overlapping turns sharing plugins dispatch peer tools to their own bus" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Gate = struct {
        io: Io,
        entered: Io.Event = .unset,
        resume_turn: Io.Event = .unset,
    };
    const Mock = struct {
        expected_peer: []const u8,
        gate: ?*Gate = null,

        fn stream(ctx: ?*anyopaque, allocator: std.mem.Allocator, _: types.ProviderConfig, messages: []const types.Message, _: []const types.ToolDef, _: provider.StreamCallbacks) !provider.CompletionResult {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            const last = messages[messages.len - 1];
            if (last.role == .user) {
                if (self.gate) |gate| {
                    gate.entered.set(gate.io);
                    try gate.resume_turn.waitTimeout(gate.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
                }
                const calls = try allocator.alloc(types.ToolCall, 1);
                errdefer allocator.free(calls);
                calls[0] = try (types.ToolCall{
                    .id = @constCast("list-1"),
                    .name = @constCast("list_agents"),
                    .arguments = @constCast("{}"),
                }).clone(allocator);
                return .{ .content = &.{}, .tool_calls = calls, .usage = .{}, .finish_reason = &.{} };
            }
            try std.testing.expectEqual(.tool, last.role);
            try std.testing.expect(std.mem.indexOf(u8, last.content.?, self.expected_peer) != null);
            return .{ .content = try allocator.dupe(u8, self.expected_peer), .tool_calls = &.{}, .usage = .{}, .finish_reason = &.{} };
        }

        fn run(agent: *Agent) !void {
            const reply = try agent.runTurn("List peers", .{});
            defer agent.gpa.free(reply);
            const self: *const @This() = @ptrCast(@alignCast(agent.provider_client.stream_ctx.?));
            try std.testing.expectEqualStrings(self.expected_peer, reply);
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const first_path = try std.fs.path.join(gpa, &.{ root, "first" });
    defer gpa.free(first_path);
    const second_path = try std.fs.path.join(gpa, &.{ root, "second" });
    defer gpa.free(second_path);
    var first_bus = try ipc.IpcBus.init(gpa, io, first_path);
    defer first_bus.deinit();
    var second_bus = try ipc.IpcBus.init(gpa, io, second_path);
    defer second_bus.deinit();
    try first_bus.registerPeer("first-peer", "test", .idle);
    try second_bus.registerPeer("second-peer", "test", .idle);

    var hooks = HookRegistry.init(gpa, io);
    defer hooks.deinit();
    var mcp = McpManager.init(gpa, io);
    defer mcp.deinit();
    var plugins = PluginManager.init(gpa, io);
    defer plugins.deinit();
    try plugins.registerBuiltins();
    var first = try Agent.init(gpa, io, "first", .{ .bus = &first_bus, .hooks = &hooks, .mcp = &mcp, .plugins = &plugins }, .{}, null, null);
    defer first.deinit();
    var second = try Agent.init(gpa, io, "second", .{ .bus = &second_bus, .hooks = &hooks, .mcp = &mcp, .plugins = &plugins }, .{}, null, null);
    defer second.deinit();
    var gate: Gate = .{ .io = io };
    var first_mock: Mock = .{ .expected_peer = "first-peer", .gate = &gate };
    var second_mock: Mock = .{ .expected_peer = "second-peer" };
    first.provider_client.stream_fn = Mock.stream;
    first.provider_client.stream_ctx = &first_mock;
    second.provider_client.stream_fn = Mock.stream;
    second.provider_client.stream_ctx = &second_mock;

    var first_turn = try io.concurrent(Mock.run, .{&first});
    defer first_turn.cancel(io) catch {};
    defer gate.resume_turn.set(io);
    try gate.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try Mock.run(&second);
    // A call with no peer context must not inherit the still-active first turn.
    try std.testing.expect((try plugins.tryCallTool("list_agents", "{}", .{})) == null);
    gate.resume_turn.set(io);
    try first_turn.await(io);
}

test "an agent without an IPC bus opens a fresh connection after the provider closes its idle socket" {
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
