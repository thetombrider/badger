const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");
const provider = @import("provider.zig");
const tools = @import("tools.zig");
const hub_mod = @import("hub.zig");
const session = @import("session.zig");

pub const AgentCallbacks = struct {
    ctx: ?*anyopaque = null,
    on_text_delta: ?*const fn (ctx: ?*anyopaque, chunk: []const u8) void = null,
    on_tool_result: ?*const fn (ctx: ?*anyopaque, agent_name: []const u8, summary: []const u8, is_error: bool) void = null,
};

pub const Agent = struct {
    gpa: std.mem.Allocator,
    io: Io,
    name: []u8,
    hub: *hub_mod.AgentHub,
    provider_config: types.ProviderConfig,
    messages: std.ArrayList(types.Message) = .empty,
    usage: types.Usage = .{},
    session_id: ?[]u8 = null,
    max_steps: usize = 25,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        name: []const u8,
        hub: *hub_mod.AgentHub,
        provider_config: types.ProviderConfig,
        custom_system_prompt: ?[]const u8,
        session_id: ?[]const u8,
    ) !Agent {
        var self: Agent = .{
            .gpa = gpa,
            .io = io,
            .name = try gpa.dupe(u8, name),
            .hub = hub,
            .provider_config = provider_config,
            .session_id = if (session_id) |sid| try gpa.dupe(u8, sid) else null,
        };
        errdefer self.deinit();

        const sys = if (custom_system_prompt) |sp|
            try std.fmt.allocPrint(gpa, "{s}\n\nYour peer name on the agent hub is '{s}'. You can spawn sibling peers with spawn_agent and exchange messages via send_message / read_messages / list_agents.", .{ sp, name })
        else
            try std.fmt.allocPrint(gpa,
                \\You are zagent, a concise, capable coding agent running in a terminal.
                \\Your peer name on the agent hub is '{s}'.
                \\Use the provided tools to inspect files, make targeted edits, and verify changes with commands.
                \\You can collaborate with sibling peer agents using `spawn_agent`, `send_message`, `read_messages`, and `list_agents`.
                \\Be direct and accurate. Prefer minimal edits and verify your work.
            , .{name});

        try self.messages.append(gpa, .{
            .role = .system,
            .content = sys,
        });

        return self;
    }

    pub fn deinit(self: *Agent) void {
        self.gpa.free(self.name);
        if (self.session_id) |sid| self.gpa.free(sid);
        for (self.messages.items) |*m| m.deinit(self.gpa);
        self.messages.deinit(self.gpa);
    }

    pub fn clearHistory(self: *Agent) void {
        if (self.messages.items.len <= 1) return;
        for (self.messages.items[1..]) |*m| m.deinit(self.gpa);
        self.messages.shrinkRetainingCapacity(1);
    }

    pub fn compactHistory(self: *Agent) !void {
        if (self.messages.items.len <= 6) return;
        // Keep system prompt + last 4 messages, summarize older turns count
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
        for (saved.items) |m| {
            if (m.role == .system) {
                var tmp = m;
                tmp.deinit(self.gpa);
                continue;
            }
            try self.messages.append(self.gpa, m);
        }
        saved.clearRetainingCapacity();
    }

    pub fn runTurn(self: *Agent, user_input: []const u8, callbacks: AgentCallbacks) ![]u8 {
        // Lifecycle hook: pre_turn
        var pre_dec: @import("hooks.zig").Decision = self.hub.hook_reg.dispatch(.{
            .event = .pre_turn,
            .agent_name = self.name,
            .message = user_input,
        }) catch .{ .allow = true };
        defer pre_dec.deinit(self.gpa);
        if (!pre_dec.allow) {
            return self.gpa.dupe(u8, pre_dec.reason orelse "Turn blocked by pre_turn hook");
        }

        const user_msg: types.Message = .{
            .role = .user,
            .content = try self.gpa.dupe(u8, user_input),
        };
        try self.messages.append(self.gpa, user_msg);
        if (self.session_id) |sid| {
            session.appendMessage(self.gpa, self.io, sid, user_msg) catch {};
        }

        var tool_defs: std.ArrayList(types.ToolDef) = .empty;
        defer tool_defs.deinit(self.gpa);
        try tool_defs.appendSlice(self.gpa, tools.builtin_tool_defs);
        try tool_defs.appendSlice(self.gpa, tools.peer_tool_defs);
        try self.hub.mcp_mgr.appendToolDefs(&tool_defs);

        var final_text: std.ArrayList(u8) = .empty;
        errdefer final_text.deinit(self.gpa);

        var step: usize = 0;
        while (step < self.max_steps) : (step += 1) {
            // Check peer inbox before each model step so sibling messages arrive live
            try self.injectUnreadPeerMessages();

            var comp = try provider.streamCompletion(
                self.gpa,
                self.io,
                self.provider_config,
                self.messages.items,
                tool_defs.items,
                .{
                    .ctx = callbacks.ctx,
                    .on_text_delta = callbacks.on_text_delta,
                },
            );
            defer comp.deinit(self.gpa);

            self.usage.add(comp.usage);

            // Clone assistant message into history
            var cloned_tcs = try self.gpa.alloc(types.ToolCall, comp.tool_calls.len);
            var cloned_n: usize = 0;
            errdefer {
                for (cloned_tcs[0..cloned_n]) |*tc| tc.deinit(self.gpa);
                self.gpa.free(cloned_tcs);
            }
            for (comp.tool_calls, 0..) |tc, i| {
                cloned_tcs[i] = try tc.clone(self.gpa);
                cloned_n += 1;
            }

            const assistant_msg: types.Message = .{
                .role = .assistant,
                .content = if (comp.content.len > 0) try self.gpa.dupe(u8, comp.content) else null,
                .tool_calls = cloned_tcs,
            };
            try self.messages.append(self.gpa, assistant_msg);
            if (self.session_id) |sid| {
                session.appendMessage(self.gpa, self.io, sid, assistant_msg) catch {};
            }

            if (comp.content.len > 0) {
                final_text.clearRetainingCapacity();
                try final_text.appendSlice(self.gpa, comp.content);
            }

            if (comp.tool_calls.len == 0) break;

            // Execute each tool call
            for (comp.tool_calls) |tc| {
                var outcome = try self.dispatchToolCall(tc);
                defer outcome.deinit(self.gpa);

                self.hub.recordTrace(self.name, tc.name, outcome.summary, outcome.output, outcome.is_error);
                if (callbacks.on_tool_result) |cb| {
                    cb(callbacks.ctx, self.name, outcome.summary, outcome.is_error);
                }

                // Truncate very large tool output before feeding into model context (full output kept in trace for Ctrl+O)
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
                    session.appendMessage(self.gpa, self.io, sid, tool_msg) catch {};
                }
            }
        }

        // Lifecycle hook: post_turn
        var post_dec: @import("hooks.zig").Decision = self.hub.hook_reg.dispatch(.{
            .event = .post_turn,
            .agent_name = self.name,
            .message = final_text.items,
        }) catch .{ .allow = true };
        post_dec.deinit(self.gpa);

        return final_text.toOwnedSlice(self.gpa);
    }

    fn injectUnreadPeerMessages(self: *Agent) !void {
        var unread = try self.hub.readMessages(self.name, 0);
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
        // Lifecycle hook: pre_tool
        var pre: @import("hooks.zig").Decision = self.hub.hook_reg.dispatch(.{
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
            // 1. Peer collaboration tools
            if (try self.tryExecPeerTool(tc.name, tc.arguments)) |peer_out| {
                break :blk peer_out;
            }
            // 2. Builtin coding tools
            if (try tools.executeBuiltin(self.gpa, self.io, tc.name, tc.arguments)) |builtin_out| {
                break :blk builtin_out;
            }
            // 3. MCP tools
            if (try self.hub.mcp_mgr.tryCallTool(tc.name, tc.arguments)) |mcp_text| {
                break :blk .{
                    .summary = try std.fmt.allocPrint(self.gpa, "{s} (mcp ok)", .{tc.name}),
                    .output = mcp_text,
                    .is_error = false,
                };
            }
            break :blk .{
                .summary = try std.fmt.allocPrint(self.gpa, "{s} (unknown tool)", .{tc.name}),
                .output = try std.fmt.allocPrint(self.gpa, "Unknown tool: {s}", .{tc.name}),
                .is_error = true,
            };
        };

        // Lifecycle hook: post_tool
        var post: @import("hooks.zig").Decision = self.hub.hook_reg.dispatch(.{
            .event = .post_tool,
            .agent_name = self.name,
            .tool_name = tc.name,
            .tool_args = tc.arguments,
            .tool_output = outcome.output,
        }) catch .{ .allow = true };
        post.deinit(self.gpa);

        return outcome;
    }

    fn tryExecPeerTool(self: *Agent, name: []const u8, arguments_json: []const u8) !?tools.ToolOutcome {
        if (std.mem.eql(u8, name, "list_agents")) {
            const listing = try self.hub.listAgentsFormatted(self.gpa);
            return .{
                .summary = try self.gpa.dupe(u8, "list_agents"),
                .output = listing,
                .is_error = false,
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
            const delivered = self.hub.sendMessage(self.name, to, body) catch |err| {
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

            var msgs = try self.hub.readMessages(self.name, wait_ms);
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
                if (self.hub.plugin_mgr.findPeerProfile(prof_name)) |prof| {
                    if (sp_ov == null) sp_ov = prof.system_prompt;
                    if (model_ov == null) model_ov = prof.model;
                }
            }

            // Lifecycle hook: peer_spawn
            var dec: @import("hooks.zig").Decision = self.hub.hook_reg.dispatch(.{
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

            spawnSiblingPeer(self.hub, self.name, peer_name, task, model_ov, sp_ov) catch |err| {
                return .{
                    .summary = try std.fmt.allocPrint(self.gpa, "spawn_agent {s} ({s})", .{ peer_name, @errorName(err) }),
                    .output = try std.fmt.allocPrint(self.gpa, "Failed to spawn sibling peer '{s}': {s}", .{ peer_name, @errorName(err) }),
                    .is_error = true,
                };
            };

            return .{
                .summary = try std.fmt.allocPrint(self.gpa, "spawn_agent {s} (started)", .{peer_name}),
                .output = try std.fmt.allocPrint(self.gpa, "Spawned sibling peer '{s}'. Use send_message(to='{s}', ...) and read_messages(wait_ms=...) to collaborate.", .{ peer_name, peer_name }),
                .is_error = false,
            };
        }

        return null;
    }
};

const PeerThreadArgs = struct {
    hub: *hub_mod.AgentHub,
    spawner_name: []u8,
    peer_name: []u8,
    task: []u8,
    model_override: ?[]u8,
    system_prompt_override: ?[]u8,

    fn deinit(self: *PeerThreadArgs, gpa: std.mem.Allocator) void {
        gpa.free(self.spawner_name);
        gpa.free(self.peer_name);
        gpa.free(self.task);
        if (self.model_override) |m| gpa.free(m);
        if (self.system_prompt_override) |s| gpa.free(s);
    }
};

pub fn spawnSiblingPeer(
    hub: *hub_mod.AgentHub,
    spawner_name: []const u8,
    peer_name: []const u8,
    task: []const u8,
    model_override: ?[]const u8,
    system_prompt_override: ?[]const u8,
) !void {
    const model = model_override orelse hub.provider_config.model;
    _ = try hub.registerPeer(peer_name, model, .running);

    const args = try hub.gpa.create(PeerThreadArgs);
    errdefer hub.gpa.destroy(args);
    args.* = .{
        .hub = hub,
        .spawner_name = try hub.gpa.dupe(u8, spawner_name),
        .peer_name = try hub.gpa.dupe(u8, peer_name),
        .task = try hub.gpa.dupe(u8, task),
        .model_override = if (model_override) |m| try hub.gpa.dupe(u8, m) else null,
        .system_prompt_override = if (system_prompt_override) |s| try hub.gpa.dupe(u8, s) else null,
    };

    const thread = try std.Thread.spawn(.{}, peerThreadMain, .{args});
    hub.attachThread(peer_name, thread);
}

fn peerThreadMain(args: *PeerThreadArgs) void {
    const hub = args.hub;
    const gpa = hub.gpa;
    defer {
        args.deinit(gpa);
        gpa.destroy(args);
    }

    var cfg = hub.provider_config;
    if (args.model_override) |m| cfg.model = m;

    var peer = Agent.init(gpa, hub.io, args.peer_name, hub, cfg, args.system_prompt_override, null) catch {
        hub.setPeerStatus(args.peer_name, .failed);
        return;
    };
    defer peer.deinit();

    const prompt = std.fmt.allocPrint(
        gpa,
        "Sibling peer '{s}' spawned you with this task:\n{s}\n\nWhen you have findings or need input, use `send_message` to talk directly with '{s}' or other peers.",
        .{ args.spawner_name, args.task, args.spawner_name },
    ) catch {
        hub.setPeerStatus(args.peer_name, .failed);
        return;
    };
    defer gpa.free(prompt);

    const result = peer.runTurn(prompt, .{
        .ctx = hub,
        .on_tool_result = struct {
            fn cb(ctx: ?*anyopaque, agent_name: []const u8, summary: []const u8, is_error: bool) void {
                const h: *hub_mod.AgentHub = @ptrCast(@alignCast(ctx.?));
                const line = std.fmt.allocPrint(h.gpa, "  [{s}] {s} {s}", .{
                    agent_name,
                    if (is_error) "✗" else "›",
                    summary,
                }) catch return;
                defer h.gpa.free(line);
                h.emitLog(line);
            }
        }.cb,
    }) catch |err| {
        hub.setPeerStatus(args.peer_name, .failed);
        const fail_msg = std.fmt.allocPrint(gpa, "Peer '{s}' failed: {s}", .{ args.peer_name, @errorName(err) }) catch return;
        defer gpa.free(fail_msg);
        _ = hub.sendMessage(args.peer_name, args.spawner_name, fail_msg) catch {};
        return;
    };
    defer gpa.free(result);

    hub.setPeerStatus(args.peer_name, .done);
    if (result.len > 0) {
        const done_msg = std.fmt.allocPrint(gpa, "[done] {s}", .{result}) catch return;
        defer gpa.free(done_msg);
        _ = hub.sendMessage(args.peer_name, args.spawner_name, done_msg) catch {};
    }
}

fn getStr(val: std.json.Value, key: []const u8) ?[]const u8 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}
