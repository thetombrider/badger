const std = @import("std");
const version = @import("build_options").version;
const Io = std.Io;
const types = @import("types.zig");
const tools = @import("tools.zig");
const hooks = @import("hooks.zig");
const mcp = @import("mcp.zig");
const oauth_store = @import("mcp_oauth_store.zig");
const ui = @import("ui.zig");
const config = @import("config.zig");

pub const PluginKind = enum {
    builtin,
    manifest,
    rpc,

    pub fn asString(self: PluginKind) []const u8 {
        return switch (self) {
            .builtin => "builtin",
            .manifest => "manifest",
            .rpc => "rpc",
        };
    }
};

pub const PluginSkill = struct {
    plugin_name: []u8,
    name: []u8,
    description: []u8,
    path: []u8,
    body: []u8,
    from_rpc: bool = false,

    pub fn deinit(self: *PluginSkill, gpa: std.mem.Allocator) void {
        gpa.free(self.plugin_name);
        gpa.free(self.name);
        gpa.free(self.description);
        gpa.free(self.path);
        gpa.free(self.body);
    }
};

pub const PeerProfile = struct {
    name: []u8,
    source: []u8,
    from_rpc: bool = false,
    system_prompt: []u8,
    model: ?[]u8 = null,

    pub fn deinit(self: *PeerProfile, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.source);
        gpa.free(self.system_prompt);
        if (self.model) |m| gpa.free(m);
    }
};

pub const LoadedPlugin = struct {
    name: []u8,
    version: []u8,
    description: []u8,
    path: []u8,
    kind: PluginKind = .manifest,
    enabled: bool = true,
    rpc_index: ?usize = null,

    pub fn deinit(self: *LoadedPlugin, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.version);
        gpa.free(self.description);
        gpa.free(self.path);
    }
};

pub const RegisteredTool = struct {
    plugin_name: []u8,
    rpc_index: usize,
    name: []u8,
    description: []u8,
    parameters_json: []u8,

    pub fn deinit(self: *RegisteredTool, gpa: std.mem.Allocator) void {
        gpa.free(self.plugin_name);
        gpa.free(self.name);
        gpa.free(self.description);
        gpa.free(self.parameters_json);
    }
};

pub const RegisteredCommand = struct {
    plugin_name: []u8,
    rpc_index: usize,
    name: []u8, // normalized with leading '/'
    description: []u8,

    pub fn deinit(self: *RegisteredCommand, gpa: std.mem.Allocator) void {
        gpa.free(self.plugin_name);
        gpa.free(self.name);
        gpa.free(self.description);
    }
};

pub const CommandResult = struct {
    output: ?[]u8 = null,
    is_error: bool = false,

    pub fn deinit(self: *CommandResult, gpa: std.mem.Allocator) void {
        if (self.output) |o| gpa.free(o);
    }
};

const RpcHookBinding = struct {
    mgr: *PluginManager,
    plugin_name: []u8,
    rpc_index: usize,

    fn deinit(self: *RpcHookBinding, gpa: std.mem.Allocator) void {
        gpa.free(self.plugin_name);
    }
};

/// Persistent external plugin speaking newline-delimited JSON-RPC 2.0 over stdio,
/// with bidirectional host `ui/*` calls during initialization, tool calls, commands, and hooks.
pub const RpcPluginProcess = struct {
    gpa: std.mem.Allocator,
    io: Io,
    plugin_name: []u8,
    plugin_dir: []u8,
    entry_argv: [][]u8,
    child: ?std.process.Child = null,
    next_id: u64 = 1,
    mutex: Io.Mutex = .init,
    ui_host: *ui.UiHost,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        plugin_name: []const u8,
        plugin_dir: []const u8,
        entry_argv: [][]u8,
        ui_host: *ui.UiHost,
    ) !*RpcPluginProcess {
        const self = try gpa.create(RpcPluginProcess);
        errdefer gpa.destroy(self);
        const name_dup = try gpa.dupe(u8, plugin_name);
        errdefer gpa.free(name_dup);
        const dir_dup = try gpa.dupe(u8, plugin_dir);
        errdefer gpa.free(dir_dup);

        self.* = .{
            .gpa = gpa,
            .io = io,
            .plugin_name = name_dup,
            .plugin_dir = dir_dup,
            .entry_argv = entry_argv,
            .ui_host = ui_host,
        };
        return self;
    }

    pub fn deinit(self: *RpcPluginProcess) void {
        self.stop();
        self.gpa.free(self.plugin_name);
        self.gpa.free(self.plugin_dir);
        for (self.entry_argv) |a| self.gpa.free(a);
        if (self.entry_argv.len > 0) self.gpa.free(self.entry_argv);
        self.gpa.destroy(self);
    }

    pub fn start(self: *RpcPluginProcess) !void {
        if (self.entry_argv.len == 0) return error.EmptyPluginEntry;
        var argv = try self.gpa.alloc([]const u8, self.entry_argv.len);
        defer self.gpa.free(argv);
        for (self.entry_argv, 0..) |a, i| argv[i] = a;

        self.child = try std.process.spawn(self.io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
    }

    pub fn stop(self: *RpcPluginProcess) void {
        if (self.child) |*c| {
            // Best-effort graceful shutdown notification
            if (c.stdin) |stdin_f| {
                stdin_f.writeStreamingAll(self.io, "{\"jsonrpc\":\"2.0\",\"method\":\"shutdown\",\"params\":{}}\n") catch {};
            }
            c.kill(self.io);
            self.child = null;
        }
    }

    pub fn rpcRequest(self: *RpcPluginProcess, method: []const u8, params_raw: []const u8) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.rpcRequestUnlocked(method, params_raw);
    }

    fn rpcRequestUnlocked(self: *RpcPluginProcess, method: []const u8, params_raw: []const u8) ![]u8 {
        const c = self.child orelse return error.PluginNotRunning;
        const stdin_f = c.stdin orelse return error.PluginNotRunning;

        const id = self.next_id;
        self.next_id += 1;

        const body = try std.fmt.allocPrint(
            self.gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n",
            .{ id, method, params_raw },
        );
        defer self.gpa.free(body);

        try stdin_f.writeStreamingAll(self.io, body);
        return self.readUntilResponseUnlocked(id);
    }

    fn writeRpcResponseUnlocked(self: *RpcPluginProcess, req_id: i64, result_raw: []const u8) !void {
        const c = self.child orelse return error.PluginNotRunning;
        const stdin_f = c.stdin orelse return error.PluginNotRunning;
        const msg = try std.fmt.allocPrint(
            self.gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}\n",
            .{ req_id, result_raw },
        );
        defer self.gpa.free(msg);
        try stdin_f.writeStreamingAll(self.io, msg);
    }

    fn readUntilResponseUnlocked(self: *RpcPluginProcess, expected_id: u64) anyerror![]u8 {
        const c = self.child orelse return error.PluginNotRunning;
        const stdout_f = c.stdout orelse return error.PluginNotRunning;
        const fd = stdout_f.handle;

        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.gpa);

        const rpc_timeout_ms: i32 = 30_000;
        var attempts: usize = 0;
        while (attempts < 4096) : (attempts += 1) {
            line.clearRetainingCapacity();
            var saw_eof = false;
            while (true) {
                var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
                const ready = std.posix.poll(&pfd, rpc_timeout_ms) catch return error.PluginTimeout;
                if (ready == 0) return error.PluginTimeout;
                var byte_buf: [1]u8 = undefined;
                const n = std.posix.read(fd, &byte_buf) catch return error.PluginClosed;
                if (n == 0) {
                    saw_eof = true;
                    break;
                }
                const b = byte_buf[0];
                if (b == '\n') break;
                if (b != '\r') try line.append(self.gpa, b);
            }
            if (line.items.len == 0) {
                if (saw_eof) return error.PluginClosed;
                continue;
            }

            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, line.items, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const obj = parsed.value.object;

            // Incoming host-bound UI request or notification from the plugin
            if (obj.get("method")) |mv| {
                if (mv == .string) {
                    const req_id: ?i64 = blk: {
                        if (obj.get("id")) |iv| {
                            if (iv == .integer) break :blk iv.integer;
                        }
                        break :blk null;
                    };
                    const params_v = obj.get("params") orelse std.json.Value{ .null = {} };
                    try self.handleIncomingPluginCallUnlocked(mv.string, req_id, params_v);
                    continue;
                }
            }

            // Response to our pending request
            if (obj.get("id")) |id_v| {
                if (id_v == .integer and id_v.integer == @as(i64, @intCast(expected_id))) {
                    return line.toOwnedSlice(self.gpa);
                }
            }
        }
        return error.PluginTimeout;
    }

    fn handleIncomingPluginCallUnlocked(
        self: *RpcPluginProcess,
        method: []const u8,
        req_id: ?i64,
        params: std.json.Value,
    ) anyerror!void {
        const pobj: ?std.json.ObjectMap = if (params == .object) params.object else null;

        if (std.mem.eql(u8, method, "ui/notify")) {
            const msg = if (pobj) |o| getStr(o, "message") orelse "" else "";
            const lvl_str = if (pobj) |o| getStr(o, "level") orelse "info" else "info";
            self.ui_host.notify(ui.NotifyLevel.fromString(lvl_str), msg);
            if (req_id) |id| try self.writeRpcResponseUnlocked(id, "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, method, "ui/set_status")) {
            const key = if (pobj) |o| getStr(o, "key") orelse "default" else "default";
            const text = if (pobj) |o| getStr(o, "text") else null;
            try self.ui_host.setStatus(self.plugin_name, key, text);
            if (req_id) |id| try self.writeRpcResponseUnlocked(id, "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, method, "ui/set_widget")) {
            const key = if (pobj) |o| getStr(o, "key") orelse "default" else "default";
            var lines_list: std.ArrayList([]const u8) = .empty;
            defer lines_list.deinit(self.gpa);
            var has_lines = false;
            if (pobj) |o| {
                if (o.get("lines")) |lv| {
                    if (lv == .array) {
                        has_lines = true;
                        for (lv.array.items) |el| {
                            if (el == .string) try lines_list.append(self.gpa, el.string);
                        }
                    }
                }
            }
            if (has_lines and lines_list.items.len > 0) {
                try self.ui_host.setWidget(self.plugin_name, key, lines_list.items);
            } else {
                try self.ui_host.setWidget(self.plugin_name, key, null);
            }
            if (req_id) |id| try self.writeRpcResponseUnlocked(id, "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, method, "ui/confirm")) {
            const title = if (pobj) |o| getStr(o, "title") orelse self.plugin_name else self.plugin_name;
            const message = if (pobj) |o| getStr(o, "message") orelse "" else "";
            const ans = self.ui_host.confirm(title, message);
            if (req_id) |id| {
                if (ans) |ok| {
                    try self.writeRpcResponseUnlocked(id, if (ok) "{\"confirmed\":true}" else "{\"confirmed\":false}");
                } else {
                    try self.writeRpcResponseUnlocked(id, "{\"cancelled\":true,\"confirmed\":false}");
                }
            }
            return;
        }

        if (std.mem.eql(u8, method, "ui/select")) {
            const title = if (pobj) |o| getStr(o, "title") orelse self.plugin_name else self.plugin_name;
            var opts: std.ArrayList([]const u8) = .empty;
            defer opts.deinit(self.gpa);
            if (pobj) |o| {
                if (o.get("options")) |ov| {
                    if (ov == .array) {
                        for (ov.array.items) |el| {
                            if (el == .string) try opts.append(self.gpa, el.string);
                        }
                    }
                }
            }
            const picked = self.ui_host.select(title, opts.items);
            if (req_id) |id| {
                if (picked) |idx| {
                    var aw: Io.Writer.Allocating = .init(self.gpa);
                    defer aw.deinit();
                    var jw: std.json.Stringify = .{ .writer = &aw.writer };
                    try jw.beginObject();
                    try jw.objectField("index");
                    try jw.write(idx);
                    try jw.objectField("value");
                    try jw.write(opts.items[idx]);
                    try jw.endObject();
                    try self.writeRpcResponseUnlocked(id, aw.written());
                } else {
                    try self.writeRpcResponseUnlocked(id, "{\"cancelled\":true}");
                }
            }
            return;
        }

        if (std.mem.eql(u8, method, "ui/input")) {
            const title = if (pobj) |o| getStr(o, "title") orelse self.plugin_name else self.plugin_name;
            const placeholder = if (pobj) |o| getStr(o, "placeholder") orelse "" else "";
            const val_opt = self.ui_host.input(title, placeholder);
            defer if (val_opt) |v| self.gpa.free(v);
            if (req_id) |id| {
                if (val_opt) |v| {
                    var aw: Io.Writer.Allocating = .init(self.gpa);
                    defer aw.deinit();
                    var jw: std.json.Stringify = .{ .writer = &aw.writer };
                    try jw.beginObject();
                    try jw.objectField("value");
                    try jw.write(v);
                    try jw.endObject();
                    try self.writeRpcResponseUnlocked(id, aw.written());
                } else {
                    try self.writeRpcResponseUnlocked(id, "{\"cancelled\":true}");
                }
            }
            return;
        }

        if (std.mem.eql(u8, method, "ui/custom")) {
            const title = if (pobj) |o| getStr(o, "title") orelse self.plugin_name else self.plugin_name;
            var init_lines: std.ArrayList([]const u8) = .empty;
            defer init_lines.deinit(self.gpa);
            if (pobj) |o| {
                if (o.get("lines")) |lv| {
                    if (lv == .array) {
                        for (lv.array.items) |el| {
                            if (el == .string) try init_lines.append(self.gpa, el.string);
                        }
                    }
                }
            }

            const on_key_cb = struct {
                fn step(ctx_ptr: ?*anyopaque, alloc: std.mem.Allocator, key: []const u8, width: usize) anyerror!ui.CustomCardStep {
                    const proc: *RpcPluginProcess = @ptrCast(@alignCast(ctx_ptr.?));
                    var aw: Io.Writer.Allocating = .init(alloc);
                    defer aw.deinit();
                    var jw: std.json.Stringify = .{ .writer = &aw.writer };
                    try jw.beginObject();
                    try jw.objectField("key");
                    try jw.write(key);
                    try jw.objectField("width");
                    try jw.write(width);
                    try jw.endObject();

                    const resp = try proc.rpcRequestUnlocked("ui/key", aw.written());
                    defer alloc.free(resp);

                    var p = try std.json.parseFromSlice(std.json.Value, alloc, resp, .{});
                    defer p.deinit();
                    if (p.value != .object) return .{ .done = true };
                    const res_v = p.value.object.get("result") orelse return .{ .done = true };
                    if (res_v != .object) return .{ .done = true };

                    const done = if (res_v.object.get("done")) |dv| (dv == .bool and dv.bool) else false;
                    var out_lines: std.ArrayList([]u8) = .empty;
                    errdefer {
                        for (out_lines.items) |l| alloc.free(l);
                        out_lines.deinit(alloc);
                    }
                    if (res_v.object.get("lines")) |lv| {
                        if (lv == .array) {
                            for (lv.array.items) |el| {
                                if (el == .string) try out_lines.append(alloc, try alloc.dupe(u8, el.string));
                            }
                        }
                    }
                    const result_json: ?[]u8 = if (res_v.object.get("result")) |rv|
                        try std.json.Stringify.valueAlloc(alloc, rv, .{})
                    else
                        null;

                    return .{
                        .done = done,
                        .lines = try out_lines.toOwnedSlice(alloc),
                        .result_json = result_json,
                    };
                }
            }.step;

            const custom_res = try self.ui_host.openCustom(title, init_lines.items, self, on_key_cb);
            defer if (custom_res) |r| self.gpa.free(r);
            if (req_id) |id| {
                if (custom_res) |r| {
                    const wrapped = try std.fmt.allocPrint(self.gpa, "{{\"result\":{s}}}", .{r});
                    defer self.gpa.free(wrapped);
                    try self.writeRpcResponseUnlocked(id, wrapped);
                } else {
                    try self.writeRpcResponseUnlocked(id, "{\"cancelled\":true}");
                }
            }
            return;
        }

        if (req_id) |id| {
            try self.writeRpcResponseUnlocked(id, "{\"error\":\"unknown_ui_method\"}");
        }
    }
};

/// Borrowed for one dispatch; never retained by the manager.
pub const ToolCallContext = struct {
    peer: ?struct {
        ctx: *anyopaque,
        call: *const fn (*anyopaque, []const u8, []const u8) anyerror!?tools.ToolOutcome,
    } = null,
};

pub const ToolProviderCallFn = *const fn (
    pm: *PluginManager,
    context: ToolCallContext,
    tool_name: []const u8,
    arguments_json: []const u8,
) anyerror!?tools.ToolOutcome;

pub const ToolProvider = struct {
    plugin_name: []const u8,
    definitions: []const types.ToolDef,
    call: ToolProviderCallFn,
};

pub const PluginManager = struct {
    gpa: std.mem.Allocator,
    io: Io,
    ui_host: ui.UiHost,
    plugins: std.ArrayList(LoadedPlugin) = .empty,
    providers: std.ArrayList(ToolProvider) = .empty,
    peer_profiles: std.ArrayList(PeerProfile) = .empty,
    rpc_plugins: std.ArrayList(*RpcPluginProcess) = .empty,
    tools: std.ArrayList(RegisteredTool) = .empty,
    commands: std.ArrayList(RegisteredCommand) = .empty,
    skills: std.ArrayList(PluginSkill) = .empty,
    hook_bindings: std.ArrayList(*RpcHookBinding) = .empty,
    disabled_names: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io) PluginManager {
        return .{
            .gpa = gpa,
            .io = io,
            .ui_host = ui.UiHost.init(gpa, io),
        };
    }

    pub fn deinit(self: *PluginManager) void {
        self.clearLoaded();
        self.plugins.deinit(self.gpa);
        self.providers.deinit(self.gpa);
        self.peer_profiles.deinit(self.gpa);
        self.rpc_plugins.deinit(self.gpa);
        self.tools.deinit(self.gpa);
        self.commands.deinit(self.gpa);
        self.skills.deinit(self.gpa);
        self.hook_bindings.deinit(self.gpa);
        for (self.disabled_names.items) |n| self.gpa.free(n);
        self.disabled_names.deinit(self.gpa);
        self.ui_host.deinit();
    }

    fn clearLoaded(self: *PluginManager) void {
        for (self.rpc_plugins.items) |proc| proc.deinit();
        self.rpc_plugins.clearRetainingCapacity();

        for (self.hook_bindings.items) |hb| {
            hb.deinit(self.gpa);
            self.gpa.destroy(hb);
        }
        self.hook_bindings.clearRetainingCapacity();

        for (self.tools.items) |*t| t.deinit(self.gpa);
        self.tools.clearRetainingCapacity();

        for (self.commands.items) |*c| c.deinit(self.gpa);
        self.commands.clearRetainingCapacity();

        for (self.skills.items) |*s| s.deinit(self.gpa);
        self.skills.clearRetainingCapacity();

        for (self.plugins.items) |*p| p.deinit(self.gpa);
        self.plugins.clearRetainingCapacity();

        for (self.peer_profiles.items) |*pp| pp.deinit(self.gpa);
        self.peer_profiles.clearRetainingCapacity();

        self.ui_host.clearAll();
    }

    pub fn registerToolProvider(self: *PluginManager, provider: ToolProvider) !void {
        for (self.providers.items) |*existing| {
            if (std.mem.eql(u8, existing.plugin_name, provider.plugin_name)) {
                existing.* = provider;
                return;
            }
        }
        try self.providers.append(self.gpa, provider);
    }

    pub fn registerBuiltins(self: *PluginManager) !void {
        const builtins = [_]struct { name: []const u8, desc: []const u8 }{
            .{ .name = "core-tools", .desc = "Built-in file and shell tools (read_file, write_file, edit_file, list_files, grep, bash)" },
            .{ .name = "peers", .desc = "Built-in sibling peer tools (spawn_agent, send_message, read_messages, list_agents)" },
            .{ .name = "approvals", .desc = "Built-in interactive pre-tool approval cards" },
        };
        for (builtins) |b| {
            if (self.findPluginIndex(b.name) != null) continue;
            try self.plugins.append(self.gpa, .{
                .name = try self.gpa.dupe(u8, b.name),
                .version = try self.gpa.dupe(u8, version),
                .description = try self.gpa.dupe(u8, b.desc),
                .path = try self.gpa.dupe(u8, "builtin"),
                .kind = .builtin,
                .enabled = !self.isDisabledByConfig(b.name),
            });
        }
        try self.registerToolProvider(.{
            .plugin_name = "core-tools",
            .definitions = tools.builtin_tool_defs,
            .call = callCoreToolsProvider,
        });
        try self.registerToolProvider(.{
            .plugin_name = "peers",
            .definitions = tools.peer_tool_defs,
            .call = callPeerToolsProvider,
        });
    }

    fn callPeerToolsProvider(
        _: *PluginManager,
        context: ToolCallContext,
        tool_name: []const u8,
        arguments_json: []const u8,
    ) !?tools.ToolOutcome {
        const peer = context.peer orelse return null;
        return peer.call(peer.ctx, tool_name, arguments_json);
    }

    fn callCoreToolsProvider(
        pm: *PluginManager,
        _: ToolCallContext,
        tool_name: []const u8,
        arguments_json: []const u8,
    ) !?tools.ToolOutcome {
        if (std.mem.eql(u8, tool_name, "read_file")) {
            return try tools.execReadFile(pm.gpa, pm.io, arguments_json, .{ .context = pm, .find = findPluginSkill });
        }
        return tools.executeBuiltin(pm.gpa, pm.io, tool_name, arguments_json);
    }

    /// Loads typed config features, then project-local and user-global plugin manifests.
    pub fn loadAll(
        self: *PluginManager,
        hook_reg: *hooks.HookRegistry,
        mcp_mgr: *mcp.McpManager,
        user_cfg: *const config.UserConfig,
        home_dir: ?[]const u8,
    ) !void {
        try self.registerBuiltins();
        try self.loadDisabledConfig(user_cfg);
        try self.loadConfigFeatures(user_cfg, hook_reg, mcp_mgr, .project, home_dir);

        // Keep project config/manifests ahead of global config/manifests so
        // first-match MCP and peer lookup retains project precedence.
        self.scanPluginsDir(".badger/plugins", hook_reg, mcp_mgr) catch {};
        try self.loadConfigFeatures(user_cfg, hook_reg, mcp_mgr, .global, home_dir);
        if (home_dir) |home| {
            const global_plugins = std.fmt.allocPrint(self.gpa, "{s}/.badger/plugins", .{home}) catch return;
            defer self.gpa.free(global_plugins);
            self.scanPluginsDir(global_plugins, hook_reg, mcp_mgr) catch {};
        }

        self.applyDisabledConfig();
    }

    /// Hot-reloads all plugins (shuts down RPC plugins, clears external hooks/MCP/widgets/statuses, rescans).
    pub fn reload(
        self: *PluginManager,
        hook_reg: *hooks.HookRegistry,
        mcp_mgr: *mcp.McpManager,
        user_cfg: *const config.UserConfig,
        home_dir: ?[]const u8,
    ) !void {
        hook_reg.clearExternalHooks();
        mcp_mgr.clear();
        self.clearLoaded();
        for (self.disabled_names.items) |n| self.gpa.free(n);
        self.disabled_names.clearRetainingCapacity();

        try self.loadAll(hook_reg, mcp_mgr, user_cfg, home_dir);
    }

    fn loadDisabledConfig(self: *PluginManager, user_cfg: *const config.UserConfig) !void {
        for (user_cfg.disabled_plugins.items) |name| {
            try self.disabled_names.append(self.gpa, try self.gpa.dupe(u8, name));
        }
    }

    fn loadConfigFeatures(
        self: *PluginManager,
        user_cfg: *const config.UserConfig,
        hook_reg: *hooks.HookRegistry,
        mcp_mgr: *mcp.McpManager,
        layer: config.ConfigLayer,
        home: ?[]const u8,
    ) !void {
        for (user_cfg.hooks.items) |entry| {
            if (entry.origin.layer != layer) continue;
            try hook_reg.addShell(entry.value.event, entry.value.command, entry.value.matcher, entry.origin.name);
        }
        for (user_cfg.peer_profiles.items) |entry| {
            if (entry.origin.layer != layer) continue;
            try self.peer_profiles.append(self.gpa, .{
                .name = try self.gpa.dupe(u8, entry.value.name),
                .source = try self.gpa.dupe(u8, entry.origin.name),
                .system_prompt = try self.gpa.dupe(u8, entry.value.system_prompt),
                .model = if (entry.value.model) |model| try self.gpa.dupe(u8, model) else null,
            });
        }
        for (user_cfg.mcp_servers.items) |entry| {
            if (entry.origin.layer != layer) continue;
            const source = entry.origin.name;
            const oauth_scope = switch (entry.value.transport) {
                .http => |http| if (http.authorization == null) http.oauth else null,
                .stdio => null,
            };
            // At HOME, the global and project config paths refer to the same file.
            // A project-scoped entry in that file must not activate outside HOME.
            if (oauth_scope == .project and layer == .global) continue;
            var server_cfg: mcp.ServerConfig = switch (entry.value.transport) {
                .http => |http| .{
                    .name = try self.gpa.dupe(u8, entry.value.name),
                    .source = try self.gpa.dupe(u8, source),
                    .transport = .http,
                    .url = try self.gpa.dupe(u8, http.url),
                    .auth_header = if (http.authorization) |auth| try self.gpa.dupe(u8, auth) else null,
                },
                .stdio => |stdio| blk: {
                    const args = try self.gpa.alloc([]u8, stdio.args.len);
                    var count: usize = 0;
                    errdefer {
                        for (args[0..count]) |arg| self.gpa.free(arg);
                        self.gpa.free(args);
                    }
                    for (stdio.args) |arg| {
                        args[count] = try self.gpa.dupe(u8, arg);
                        count += 1;
                    }
                    break :blk .{
                        .name = try self.gpa.dupe(u8, entry.value.name),
                        .source = try self.gpa.dupe(u8, source),
                        .transport = .stdio,
                        .command = try self.gpa.dupe(u8, stdio.command),
                        .args = args,
                    };
                },
            };
            if (oauth_scope) |selected| credentials: {
                // Startup may be headless. Look up bound credentials, but never open a browser.
                const root = std.fs.path.dirname(entry.origin.dir) orelse ".";
                const scope: oauth_store.Scope = if (selected == .global) .global else .project;
                const key = oauth_store.account(self.gpa, self.io, scope, root, server_cfg.name, server_cfg.url.?) catch break :credentials;
                if (selected == .global and layer == .project) {
                    const h = home orelse break :credentials;
                    const global_key = oauth_store.account(self.gpa, self.io, .global, h, server_cfg.name, server_cfg.url.?) catch break :credentials;
                    if (!std.mem.eql(u8, &key, &global_key)) break :credentials;
                }
                if (oauth_store.load(self.gpa, self.io, home, key)) |token| {
                    defer self.gpa.free(token);
                    server_cfg.auth_header = std.fmt.allocPrint(self.gpa, "Bearer {s}", .{token}) catch |err| {
                        server_cfg.deinit(self.gpa);
                        return err;
                    };
                    server_cfg.oauth_authenticated = true;
                }
            }
            mcp_mgr.addAndConnect(server_cfg) catch |err| {
                std.debug.print("[mcp:{s}] connect failed: {s}\n", .{ entry.value.name, @errorName(err) });
                if (err == error.McpAuthorizationRequired) std.debug.print("[mcp] Authorize in an interactive session with /mcp add, or configure a manual Authorization header.\n", .{});
            };
        }
        for (user_cfg.skills.items) |entry| {
            if (entry.origin.layer != layer) continue;
            switch (entry.value) {
                .path => |path| {
                    const resolved = if (std.fs.path.isAbsolute(path))
                        try self.gpa.dupe(u8, path)
                    else
                        try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ entry.origin.dir, path });
                    defer self.gpa.free(resolved);
                    const before = self.skills.items.len;
                    if (std.mem.endsWith(u8, resolved, ".md")) {
                        self.loadPluginSkillFile(resolved, std.fs.path.basename(std.fs.path.dirname(resolved) orelse resolved), entry.origin.name, false) catch {};
                    } else {
                        const direct = try std.fmt.allocPrint(self.gpa, "{s}/SKILL.md", .{resolved});
                        defer self.gpa.free(direct);
                        self.loadPluginSkillFile(direct, std.fs.path.basename(resolved), entry.origin.name, false) catch {};
                        if (self.skills.items.len == before) self.scanPluginSkillsDir(resolved, entry.origin.name, false) catch {};
                    }
                },
                .file => |file| {
                    const resolved = if (std.fs.path.isAbsolute(file.path))
                        try self.gpa.dupe(u8, file.path)
                    else
                        try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ entry.origin.dir, file.path });
                    defer self.gpa.free(resolved);
                    self.loadPluginSkillFile(resolved, file.name orelse std.fs.path.basename(file.path), entry.origin.name, false) catch {};
                },
                .inline_skill => |skill| {
                    try self.skills.append(self.gpa, .{
                        .plugin_name = try self.gpa.dupe(u8, entry.origin.name),
                        .name = try self.gpa.dupe(u8, skill.name),
                        .description = try self.gpa.dupe(u8, skill.description),
                        .path = try std.fmt.allocPrint(self.gpa, "config://{s}/skills/{s}", .{ entry.origin.name, skill.name }),
                        .body = try self.gpa.dupe(u8, skill.body),
                    });
                },
            }
        }
    }

    fn scanPluginsDir(
        self: *PluginManager,
        dir_path: []const u8,
        hook_reg: *hooks.HookRegistry,
        mcp_mgr: *mcp.McpManager,
    ) !void {
        var dir = Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory and entry.kind != .sym_link) continue;
            const manifest_path = try std.fmt.allocPrint(self.gpa, "{s}/{s}/plugin.json", .{ dir_path, entry.name });
            defer self.gpa.free(manifest_path);
            self.loadManifestFile(manifest_path, entry.name, hook_reg, mcp_mgr, true) catch {};
        }
    }

    pub fn loadManifestFile(
        self: *PluginManager,
        path: []const u8,
        fallback_name: []const u8,
        hook_reg: *hooks.HookRegistry,
        mcp_mgr: *mcp.McpManager,
        record_plugin: bool,
    ) !void {
        const raw = Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(512 * 1024)) catch return;
        defer self.gpa.free(raw);

        try self.parseManifestJson(raw, path, fallback_name, hook_reg, mcp_mgr, record_plugin);
    }

    pub fn parseManifestJson(
        self: *PluginManager,
        raw: []const u8,
        path: []const u8,
        fallback_name: []const u8,
        hook_reg: *hooks.HookRegistry,
        mcp_mgr: *mcp.McpManager,
        record_plugin: bool,
    ) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.gpa, raw, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const root = parsed.value.object;

        const name_str = getStr(root, "name") orelse fallback_name;
        // Third-party manifest versions are independent of Badger's release.
        const ver_str = getStr(root, "version") orelse "0.1.0";
        const desc_str = getStr(root, "description") orelse "";

        // Plugin manifests may still contribute disabled plugin names.
        if (root.get("disabled_plugins")) |dp_v| {
            if (dp_v == .array) {
                for (dp_v.array.items) |el| {
                    if (el == .string and !self.isDisabledByConfig(el.string)) {
                        try self.disabled_names.append(self.gpa, try self.gpa.dupe(u8, el.string));
                    }
                }
            }
        }

        // Skip duplicate external plugins (project-local overrides global)
        if (record_plugin and self.findPluginIndex(name_str) != null) return;

        var rpc_idx: ?usize = null;
        var kind: PluginKind = .manifest;
        const disabled = self.isDisabledByConfig(name_str);
        var init_failed = false;

        // Optional persistent NDJSON-RPC entry point
        if (record_plugin and root.get("entry") != null) {
            kind = .rpc;
            if (!disabled) {
                const entry_v = root.get("entry").?;
                const plugin_dir = std.fs.path.dirname(path) orelse ".";
                if (try self.parseEntryArgv(entry_v, plugin_dir)) |entry_argv| {
                    if (self.spawnAndInitializeRpcPlugin(name_str, plugin_dir, entry_argv, hook_reg)) |idx| {
                        rpc_idx = idx;
                    } else |err| {
                        init_failed = true;
                        std.debug.print("[plugin:{s}] failed to start entry: {s}\n", .{ name_str, @errorName(err) });
                    }
                } else {
                    init_failed = true;
                }
            }
        }

        if (record_plugin) {
            try self.plugins.append(self.gpa, .{
                .name = try self.gpa.dupe(u8, name_str),
                .version = try self.gpa.dupe(u8, ver_str),
                .description = try self.gpa.dupe(u8, desc_str),
                .path = try self.gpa.dupe(u8, path),
                .kind = kind,
                .enabled = !disabled and !init_failed,
                .rpc_index = rpc_idx,
            });
        }

        // Skip registering static manifest features if this plugin is disabled or failed RPC initialization
        if (record_plugin and (disabled or init_failed)) return;

        const plugin_dir = std.fs.path.dirname(path) orelse ".";
        try self.registerManifestFeatures(root, name_str, plugin_dir, record_plugin, hook_reg, mcp_mgr);
    }

    fn registerManifestFeatures(
        self: *PluginManager,
        root: std.json.ObjectMap,
        name_str: []const u8,
        plugin_dir: []const u8,
        scan_default_skills_dir: bool,
        hook_reg: *hooks.HookRegistry,
        mcp_mgr: *mcp.McpManager,
    ) !void {
        // Register static shell lifecycle hooks
        if (root.get("hooks")) |hooks_v| {
            if (hooks_v == .array) {
                for (hooks_v.array.items) |h_item| {
                    if (h_item != .object) continue;
                    const ev_str = getStr(h_item.object, "event") orelse continue;
                    const cmd_str = getStr(h_item.object, "command") orelse continue;
                    const ev = hooks.Event.fromString(ev_str) orelse continue;
                    const matcher = getStr(h_item.object, "matcher");
                    try hook_reg.addShell(ev, cmd_str, matcher, name_str);
                }
            }
        }

        // Register peer profiles
        if (root.get("peer_profiles")) |pp_v| {
            if (pp_v == .array) {
                try self.appendPeerProfilesFromJson(pp_v.array.items, name_str, false);
            }
        }

        // Connect MCP servers declared in manifest
        if (root.get("mcp_servers")) |mcp_v| {
            if (mcp_v == .array) {
                for (mcp_v.array.items) |s_item| {
                    if (s_item != .object) continue;
                    const sname = getStr(s_item.object, "name") orelse continue;
                    const url_opt = getStr(s_item.object, "url");
                    const cmd_opt = getStr(s_item.object, "command");

                    if (url_opt) |url| {
                        const auth = getStr(s_item.object, "authorization");
                        const cfg: mcp.ServerConfig = .{
                            .name = try self.gpa.dupe(u8, sname),
                            .source = try self.gpa.dupe(u8, name_str),
                            .transport = .http,
                            .url = try self.gpa.dupe(u8, url),
                            .auth_header = if (auth) |a| try self.gpa.dupe(u8, a) else null,
                        };
                        mcp_mgr.addAndConnect(cfg) catch |err| {
                            std.debug.print("[mcp:{s}] connect failed: {s}\n", .{ sname, @errorName(err) });
                        };
                    } else if (cmd_opt) |cmd| {
                        var args_list: std.ArrayList([]u8) = .empty;
                        errdefer {
                            for (args_list.items) |a| self.gpa.free(a);
                            args_list.deinit(self.gpa);
                        }
                        if (s_item.object.get("args")) |av| {
                            if (av == .array) {
                                for (av.array.items) |a_el| {
                                    if (a_el == .string) {
                                        try args_list.append(self.gpa, try self.gpa.dupe(u8, a_el.string));
                                    }
                                }
                            }
                        }
                        const cfg: mcp.ServerConfig = .{
                            .name = try self.gpa.dupe(u8, sname),
                            .source = try self.gpa.dupe(u8, name_str),
                            .transport = .stdio,
                            .command = try self.gpa.dupe(u8, cmd),
                            .args = try args_list.toOwnedSlice(self.gpa),
                        };
                        mcp_mgr.addAndConnect(cfg) catch |err| {
                            std.debug.print("[mcp:{s}] connect failed: {s}\n", .{ sname, @errorName(err) });
                        };
                    }
                }
            }
        }

        // Auto-discover `<plugin_dir>/skills/*/SKILL.md` for plugin packages
        if (scan_default_skills_dir) {
            const default_skills_dir = try std.fmt.allocPrint(self.gpa, "{s}/skills", .{plugin_dir});
            defer self.gpa.free(default_skills_dir);
            self.scanPluginSkillsDir(default_skills_dir, name_str, false) catch {};
        }

        // Register explicit `"skills"` entries declared in manifest (paths or inline objects)
        if (root.get("skills")) |sv| {
            if (sv == .array) {
                try self.appendPluginSkillsFromJson(sv.array.items, name_str, plugin_dir, false);
            }
        }
    }

    fn parseEntryArgv(self: *PluginManager, entry_v: std.json.Value, plugin_dir: []const u8) !?[][]u8 {
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |a| self.gpa.free(a);
            list.deinit(self.gpa);
        }

        if (entry_v == .string and entry_v.string.len > 0) {
            const resolved = try resolvePluginArg(self.gpa, plugin_dir, entry_v.string, true);
            try list.append(self.gpa, resolved);
            return try list.toOwnedSlice(self.gpa);
        }

        if (entry_v == .array and entry_v.array.items.len > 0) {
            for (entry_v.array.items, 0..) |el, idx| {
                if (el != .string) continue;
                const resolved = try resolvePluginArg(self.gpa, plugin_dir, el.string, idx > 0 or std.mem.startsWith(u8, el.string, "./"));
                try list.append(self.gpa, resolved);
            }
            if (list.items.len > 0) return try list.toOwnedSlice(self.gpa);
        }

        return null;
    }

    fn spawnAndInitializeRpcPlugin(
        self: *PluginManager,
        plugin_name: []const u8,
        plugin_dir: []const u8,
        entry_argv: [][]u8,
        hook_reg: *hooks.HookRegistry,
    ) !usize {
        const proc = try RpcPluginProcess.init(self.gpa, self.io, plugin_name, plugin_dir, entry_argv, &self.ui_host);
        errdefer proc.deinit();

        try proc.start();

        var params_aw: Io.Writer.Allocating = .init(self.gpa);
        defer params_aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &params_aw.writer };
        try jw.beginObject();
        try jw.objectField("protocol");
        try jw.write("badger-plugin/1");
        try jw.objectField("plugin_name");
        try jw.write(plugin_name);
        try jw.objectField("plugin_dir");
        try jw.write(plugin_dir);
        try jw.objectField("has_ui");
        try jw.write(self.ui_host.hasUi());
        try jw.endObject();

        const resp = try proc.rpcRequest("initialize", params_aw.written());
        defer self.gpa.free(resp);

        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp, .{}) catch return error.PluginInitFailed;
        defer parsed.deinit();
        if (parsed.value != .object) return error.PluginInitFailed;
        if (parsed.value.object.get("error") != null) return error.PluginInitFailed;
        const result_v = parsed.value.object.get("result") orelse return error.PluginInitFailed;
        if (result_v != .object) return error.PluginInitFailed;
        const res = result_v.object;

        const rpc_index = self.rpc_plugins.items.len;
        try self.rpc_plugins.append(self.gpa, proc);

        // Register tools declared by plugin
        if (res.get("tools")) |tv| {
            if (tv == .array) {
                for (tv.array.items) |t_item| {
                    if (t_item != .object) continue;
                    const tname = getStr(t_item.object, "name") orelse continue;
                    const tdesc = getStr(t_item.object, "description") orelse "";
                    const params_json = blk: {
                        if (t_item.object.get("parameters")) |pv| {
                            break :blk try std.json.Stringify.valueAlloc(self.gpa, pv, .{});
                        }
                        break :blk try self.gpa.dupe(u8, "{\"type\":\"object\",\"properties\":{}}");
                    };
                    errdefer self.gpa.free(params_json);

                    try self.tools.append(self.gpa, .{
                        .plugin_name = try self.gpa.dupe(u8, plugin_name),
                        .rpc_index = rpc_index,
                        .name = try self.gpa.dupe(u8, tname),
                        .description = try self.gpa.dupe(u8, tdesc),
                        .parameters_json = params_json,
                    });
                }
            }
        }

        // Register slash commands declared by plugin
        if (res.get("commands")) |cv| {
            if (cv == .array) {
                for (cv.array.items) |c_item| {
                    if (c_item != .object) continue;
                    const raw_name = getStr(c_item.object, "name") orelse continue;
                    if (raw_name.len == 0) continue;
                    const norm_name = if (raw_name[0] == '/')
                        try self.gpa.dupe(u8, raw_name)
                    else
                        try std.fmt.allocPrint(self.gpa, "/{s}", .{raw_name});
                    errdefer self.gpa.free(norm_name);
                    const cdesc = getStr(c_item.object, "description") orelse "Plugin command";
                    try self.commands.append(self.gpa, .{
                        .plugin_name = try self.gpa.dupe(u8, plugin_name),
                        .rpc_index = rpc_index,
                        .name = norm_name,
                        .description = try self.gpa.dupe(u8, cdesc),
                    });
                }
            }
        }

        // Register lifecycle hooks declared by plugin
        if (res.get("hooks")) |hv| {
            if (hv == .array) {
                for (hv.array.items) |h_item| {
                    const ev_str: ?[]const u8 = if (h_item == .string)
                        h_item.string
                    else if (h_item == .object)
                        getStr(h_item.object, "event")
                    else
                        null;
                    const ev = hooks.Event.fromString(ev_str orelse continue) orelse continue;
                    const matcher: ?[]const u8 = if (h_item == .object) getStr(h_item.object, "matcher") else null;

                    const binding = try self.gpa.create(RpcHookBinding);
                    errdefer self.gpa.destroy(binding);
                    binding.* = .{
                        .mgr = self,
                        .plugin_name = try self.gpa.dupe(u8, plugin_name),
                        .rpc_index = rpc_index,
                    };
                    try self.hook_bindings.append(self.gpa, binding);
                    try hook_reg.addPluginHook(ev, matcher, plugin_name, binding, dispatchRpcHookCallback);
                }
            }
        }

        // Register peer profiles declared by plugin
        if (res.get("peer_profiles")) |pp_v| {
            if (pp_v == .array) {
                try self.appendPeerProfilesFromJson(pp_v.array.items, plugin_name, true);
            }
        }

        // Register skills declared by RPC plugin during initialize
        if (res.get("skills")) |sv| {
            if (sv == .array) {
                try self.appendPluginSkillsFromJson(sv.array.items, plugin_name, plugin_dir, true);
            }
        }

        return rpc_index;
    }

    fn scanPluginSkillsDir(self: *PluginManager, root_dir: []const u8, plugin_name: []const u8, from_rpc: bool) !void {
        var dir = Io.Dir.cwd().openDir(self.io, root_dir, .{ .iterate = true }) catch return;
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            const skill_path = try std.fmt.allocPrint(self.gpa, "{s}/{s}/SKILL.md", .{ root_dir, entry.name });
            defer self.gpa.free(skill_path);
            self.loadPluginSkillFile(skill_path, entry.name, plugin_name, from_rpc) catch {};
        }
    }

    fn loadPluginSkillFile(
        self: *PluginManager,
        skill_path: []const u8,
        fallback_name: []const u8,
        plugin_name: []const u8,
        from_rpc: bool,
    ) !void {
        const content = Io.Dir.cwd().readFileAlloc(self.io, skill_path, self.gpa, .limited(64 * 1024)) catch return;
        defer self.gpa.free(content);
        var parsed = try config.parseSkillMarkdown(self.gpa, fallback_name, skill_path, content);
        errdefer parsed.deinit(self.gpa);

        // Deduplicate per plugin+skill name
        for (self.skills.items) |existing| {
            if (std.mem.eql(u8, existing.plugin_name, plugin_name) and std.mem.eql(u8, existing.name, parsed.name)) {
                parsed.deinit(self.gpa);
                return;
            }
        }
        try self.skills.append(self.gpa, .{
            .plugin_name = try self.gpa.dupe(u8, plugin_name),
            .name = parsed.name,
            .description = parsed.description,
            .path = parsed.path,
            .body = parsed.body,
            .from_rpc = from_rpc,
        });
    }

    fn appendPluginSkillsFromJson(
        self: *PluginManager,
        items: []const std.json.Value,
        plugin_name: []const u8,
        plugin_dir: []const u8,
        from_rpc: bool,
    ) !void {
        for (items) |item| {
            if (item == .string) {
                const raw = item.string;
                const resolved = if (std.fs.path.isAbsolute(raw))
                    try self.gpa.dupe(u8, raw)
                else
                    try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ plugin_dir, raw });
                defer self.gpa.free(resolved);

                if (std.mem.endsWith(u8, resolved, ".md")) {
                    const stem = std.fs.path.basename(std.fs.path.dirname(resolved) orelse resolved);
                    self.loadPluginSkillFile(resolved, stem, plugin_name, from_rpc) catch {};
                } else {
                    // Directory containing either SKILL.md directly or nested <skill>/SKILL.md
                    const direct = try std.fmt.allocPrint(self.gpa, "{s}/SKILL.md", .{resolved});
                    defer self.gpa.free(direct);
                    const before = self.skills.items.len;
                    self.loadPluginSkillFile(direct, std.fs.path.basename(resolved), plugin_name, from_rpc) catch {};
                    if (self.skills.items.len == before) {
                        self.scanPluginSkillsDir(resolved, plugin_name, from_rpc) catch {};
                    }
                }
            } else if (item == .object) {
                if (getStr(item.object, "path")) |p_str| {
                    const resolved = if (std.fs.path.isAbsolute(p_str))
                        try self.gpa.dupe(u8, p_str)
                    else
                        try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ plugin_dir, p_str });
                    defer self.gpa.free(resolved);
                    const fallback = getStr(item.object, "name") orelse std.fs.path.basename(std.fs.path.dirname(resolved) orelse resolved);
                    self.loadPluginSkillFile(resolved, fallback, plugin_name, from_rpc) catch {};
                    continue;
                }
                const sname = getStr(item.object, "name") orelse continue;
                const sbody = getStr(item.object, "body") orelse continue;
                const sdesc = getStr(item.object, "description") orelse "Plugin skill";
                const vpath = try std.fmt.allocPrint(self.gpa, "plugin://{s}/skills/{s}/SKILL.md", .{ plugin_name, sname });
                errdefer self.gpa.free(vpath);
                const pdup = try self.gpa.dupe(u8, plugin_name);
                errdefer self.gpa.free(pdup);
                const ndup = try self.gpa.dupe(u8, sname);
                errdefer self.gpa.free(ndup);
                const ddup = try self.gpa.dupe(u8, sdesc);
                errdefer self.gpa.free(ddup);
                const bdup = try self.gpa.dupe(u8, sbody);
                errdefer self.gpa.free(bdup);

                try self.skills.append(self.gpa, .{
                    .plugin_name = pdup,
                    .name = ndup,
                    .description = ddup,
                    .path = vpath,
                    .body = bdup,
                    .from_rpc = from_rpc,
                });
            }
        }
    }

    /// Appends skills provided by enabled plugins into `out`, skipping duplicates by skill name.
    pub fn appendEnabledSkills(self: *const PluginManager, out: *std.ArrayList(config.SkillEntry)) !void {
        for (self.skills.items) |sk| {
            if (!self.isPluginEnabled(sk.plugin_name)) continue;
            var exists = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing.name, sk.name)) {
                    exists = true;
                    break;
                }
            }
            if (exists) continue;
            const n = try self.gpa.dupe(u8, sk.name);
            errdefer self.gpa.free(n);
            const d = try self.gpa.dupe(u8, sk.description);
            errdefer self.gpa.free(d);
            const p = try self.gpa.dupe(u8, sk.path);
            errdefer self.gpa.free(p);
            const b = try self.gpa.dupe(u8, sk.body);
            errdefer self.gpa.free(b);
            try out.append(self.gpa, .{
                .name = n,
                .description = d,
                .path = p,
                .body = b,
            });
        }
    }

    fn findPluginSkill(context: *const anyopaque, path: []const u8) ?[]const u8 {
        const self: *const PluginManager = @ptrCast(@alignCast(context));
        for (self.skills.items) |sk| {
            if (!self.isPluginEnabled(sk.plugin_name)) continue;
            if (std.mem.eql(u8, sk.path, path)) return sk.body;
        }
        return null;
    }

    fn appendPeerProfilesFromJson(self: *PluginManager, items: []const std.json.Value, source: []const u8, from_rpc: bool) !void {
        for (items) |p_item| {
            if (p_item != .object) continue;
            const pname = getStr(p_item.object, "name") orelse continue;
            const sp = getStr(p_item.object, "system_prompt") orelse continue;
            const model = getStr(p_item.object, "model");
            try self.peer_profiles.append(self.gpa, .{
                .name = try self.gpa.dupe(u8, pname),
                .source = try self.gpa.dupe(u8, source),
                .from_rpc = from_rpc,
                .system_prompt = try self.gpa.dupe(u8, sp),
                .model = if (model) |m| try self.gpa.dupe(u8, m) else null,
            });
        }
    }

    pub fn findPluginIndex(self: *const PluginManager, name: []const u8) ?usize {
        for (self.plugins.items, 0..) |p, idx| {
            if (std.mem.eql(u8, p.name, name)) return idx;
        }
        return null;
    }

    pub fn isPluginEnabled(self: *const PluginManager, name: []const u8) bool {
        if (self.findPluginIndex(name)) |idx| {
            return self.plugins.items[idx].enabled;
        }
        // Built-ins default to enabled even if loadAll wasn't called in minimal unit tests
        return std.mem.eql(u8, name, "core-tools") or
            std.mem.eql(u8, name, "peers") or
            std.mem.eql(u8, name, "approvals");
    }

    pub fn setPluginEnabled(self: *PluginManager, name: []const u8, enabled: bool) bool {
        const idx = self.findPluginIndex(name) orelse return false;
        if (enabled and self.plugins.items[idx].kind == .rpc and self.plugins.items[idx].rpc_index == null) {
            return false;
        }
        self.plugins.items[idx].enabled = enabled;
        if (!enabled) {
            self.ui_host.clearOwner(name);
        }
        return true;
    }

    /// Toggles a plugin at runtime and syncs its manifest features (shell hooks, MCP servers,
    /// and lazy-started RPC entries for config-disabled plugins).
    pub fn togglePlugin(
        self: *PluginManager,
        name: []const u8,
        enabled: bool,
        hook_reg: *hooks.HookRegistry,
        mcp_mgr: *mcp.McpManager,
    ) !bool {
        const idx = self.findPluginIndex(name) orelse return false;
        const p = &self.plugins.items[idx];
        if (p.enabled == enabled) return true;

        if (!enabled) {
            p.enabled = false;
            self.ui_host.clearOwner(name);
            hook_reg.removeShellHooksBySource(name);
            mcp_mgr.removeServersBySource(name);
            return true;
        }

        // Enabling a built-in plugin needs no manifest re-initialization
        if (p.kind == .builtin) {
            p.enabled = true;
            return true;
        }

        // Enabling an external plugin: start RPC entry if not yet running, and re-register manifest features
        const data = Io.Dir.cwd().readFileAlloc(self.io, p.path, self.gpa, .limited(256 * 1024)) catch {
            if (p.kind == .rpc and p.rpc_index != null) {
                p.enabled = true;
                return true;
            }
            return false;
        };
        defer self.gpa.free(data);

        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, data, .{}) catch return false;
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const root = parsed.value.object;

        if (p.kind == .rpc and p.rpc_index == null) {
            const entry_v = root.get("entry") orelse return false;
            const plugin_dir = std.fs.path.dirname(p.path) orelse ".";
            const entry_argv = (try self.parseEntryArgv(entry_v, plugin_dir)) orelse return false;
            const rpc_idx = self.spawnAndInitializeRpcPlugin(p.name, plugin_dir, entry_argv, hook_reg) catch return false;
            self.plugins.items[idx].rpc_index = rpc_idx;
        }

        hook_reg.removeShellHooksBySource(p.name);
        mcp_mgr.removeServersBySource(p.name);
        self.removeManifestPeerProfilesBySource(p.name);
        self.removeManifestSkillsBySource(p.name);
        const plugin_dir = std.fs.path.dirname(p.path) orelse ".";
        try self.registerManifestFeatures(root, p.name, plugin_dir, true, hook_reg, mcp_mgr);
        self.plugins.items[idx].enabled = true;
        return true;
    }

    fn removeManifestSkillsBySource(self: *PluginManager, source: []const u8) void {
        var i: usize = 0;
        while (i < self.skills.items.len) {
            const sk = self.skills.items[i];
            if (!sk.from_rpc and std.mem.eql(u8, sk.plugin_name, source)) {
                var rem = self.skills.orderedRemove(i);
                rem.deinit(self.gpa);
            } else {
                i += 1;
            }
        }
    }

    fn removeManifestPeerProfilesBySource(self: *PluginManager, source: []const u8) void {
        var i: usize = 0;
        while (i < self.peer_profiles.items.len) {
            const pp = self.peer_profiles.items[i];
            if (!pp.from_rpc and std.mem.eql(u8, pp.source, source)) {
                var rem = self.peer_profiles.orderedRemove(i);
                rem.deinit(self.gpa);
            } else {
                i += 1;
            }
        }
    }

    fn isDisabledByConfig(self: *const PluginManager, name: []const u8) bool {
        for (self.disabled_names.items) |d| {
            if (std.mem.eql(u8, d, name)) return true;
        }
        return false;
    }

    fn applyDisabledConfig(self: *PluginManager) void {
        for (self.plugins.items) |*p| {
            if (self.isDisabledByConfig(p.name)) {
                p.enabled = false;
                self.ui_host.clearOwner(p.name);
            }
        }
    }

    /// Appends all active tool definitions (external RPC plugins first so they can override
    /// built-in providers, then all enabled in-process ToolProviders).
    pub fn appendToolDefs(self: *const PluginManager, out: *std.ArrayList(types.ToolDef)) !void {
        // 1. Enabled external RPC plugin tools
        for (self.tools.items) |t| {
            if (!self.isPluginEnabled(t.plugin_name)) continue;
            try out.append(self.gpa, .{
                .name = t.name,
                .description = t.description,
                .parameters_json = t.parameters_json,
            });
        }

        // 2. Enabled in-process tool providers (skip any tool overridden by an external plugin)
        for (self.providers.items) |p| {
            if (!self.isPluginEnabled(p.plugin_name)) continue;
            for (p.definitions) |def| {
                if (self.hasActiveExternalTool(def.name)) continue;
                try out.append(self.gpa, def);
            }
        }
    }

    fn hasActiveExternalTool(self: *const PluginManager, tool_name: []const u8) bool {
        for (self.tools.items) |t| {
            if (std.mem.eql(u8, t.name, tool_name) and self.isPluginEnabled(t.plugin_name)) {
                return true;
            }
        }
        return false;
    }

    /// Executes a tool registered by an enabled external RPC plugin, or returns null if not found.
    pub fn tryCallTool(self: *PluginManager, tool_name: []const u8, arguments_json: []const u8, context: ToolCallContext) !?tools.ToolOutcome {
        for (self.tools.items) |t| {
            if (!std.mem.eql(u8, t.name, tool_name)) continue;
            if (!self.isPluginEnabled(t.plugin_name)) continue;
            if (t.rpc_index >= self.rpc_plugins.items.len) continue;

            const proc = self.rpc_plugins.items[t.rpc_index];
            var params_aw: Io.Writer.Allocating = .init(self.gpa);
            defer params_aw.deinit();
            var jw: std.json.Stringify = .{ .writer = &params_aw.writer };
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(tool_name);
            try jw.objectField("arguments");
            // Pass parsed JSON object if valid, otherwise raw string
            if (std.json.parseFromSlice(std.json.Value, self.gpa, arguments_json, .{})) |arg_p| {
                defer arg_p.deinit();
                try jw.write(arg_p.value);
            } else |_| {
                try jw.write(arguments_json);
            }
            try jw.endObject();

            const resp = proc.rpcRequest("tool/call", params_aw.written()) catch |err| {
                return .{
                    .summary = try std.fmt.allocPrint(self.gpa, "{s} (plugin error: {s})", .{ tool_name, @errorName(err) }),
                    .output = try std.fmt.allocPrint(self.gpa, "Plugin '{s}' failed executing '{s}': {s}", .{ t.plugin_name, tool_name, @errorName(err) }),
                    .is_error = true,
                };
            };
            defer self.gpa.free(resp);

            return try self.parseToolCallResponse(tool_name, resp);
        }

        // Fall back to enabled in-process tool providers
        for (self.providers.items) |p| {
            if (!self.isPluginEnabled(p.plugin_name)) continue;
            var declares_tool = false;
            for (p.definitions) |def| {
                if (std.mem.eql(u8, def.name, tool_name)) {
                    declares_tool = true;
                    break;
                }
            }
            if (!declares_tool) continue;
            if (try p.call(self, context, tool_name, arguments_json)) |out| {
                return out;
            }
        }
        return null;
    }

    fn parseToolCallResponse(self: *PluginManager, tool_name: []const u8, resp: []const u8) !tools.ToolOutcome {
        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp, .{}) catch {
            return .{
                .summary = try std.fmt.allocPrint(self.gpa, "{s} (ok)", .{tool_name}),
                .output = try self.gpa.dupe(u8, resp),
                .is_error = false,
            };
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            return .{
                .summary = try std.fmt.allocPrint(self.gpa, "{s} (ok)", .{tool_name}),
                .output = try self.gpa.dupe(u8, resp),
                .is_error = false,
            };
        }

        if (parsed.value.object.get("error")) |err_v| {
            const msg = if (err_v == .object) (getStr(err_v.object, "message") orelse "plugin error") else "plugin error";
            return .{
                .summary = try std.fmt.allocPrint(self.gpa, "{s} (error)", .{tool_name}),
                .output = try self.gpa.dupe(u8, msg),
                .is_error = true,
            };
        }

        const res_v = parsed.value.object.get("result") orelse return .{
            .summary = try std.fmt.allocPrint(self.gpa, "{s} (ok)", .{tool_name}),
            .output = try self.gpa.dupe(u8, ""),
            .is_error = false,
        };
        if (res_v != .object) {
            return .{
                .summary = try std.fmt.allocPrint(self.gpa, "{s} (ok)", .{tool_name}),
                .output = try std.json.Stringify.valueAlloc(self.gpa, res_v, .{}),
                .is_error = false,
            };
        }

        const res = res_v.object;
        const summary = if (getStr(res, "summary")) |s|
            try self.gpa.dupe(u8, s)
        else
            try std.fmt.allocPrint(self.gpa, "{s} (plugin ok)", .{tool_name});
        errdefer self.gpa.free(summary);

        const output = if (getStr(res, "output")) |o|
            try self.gpa.dupe(u8, o)
        else
            try std.json.Stringify.valueAlloc(self.gpa, res_v, .{});
        errdefer self.gpa.free(output);

        const is_error = if (res.get("is_error")) |iv| (iv == .bool and iv.bool) else false;

        var render_lines: std.ArrayList([]u8) = .empty;
        errdefer {
            for (render_lines.items) |l| self.gpa.free(l);
            render_lines.deinit(self.gpa);
        }
        if (res.get("render_lines")) |rlv| {
            if (rlv == .array) {
                for (rlv.array.items) |el| {
                    if (el == .string) try render_lines.append(self.gpa, try self.gpa.dupe(u8, el.string));
                }
            }
        }

        return .{
            .summary = summary,
            .output = output,
            .render_lines = try render_lines.toOwnedSlice(self.gpa),
            .is_error = is_error,
        };
    }

    /// Executes a slash command registered by an enabled RPC plugin, or returns null if not found.
    pub fn tryRunCommand(self: *PluginManager, cmd_head: []const u8, args: []const u8) !?CommandResult {
        for (self.commands.items) |c| {
            if (!std.ascii.eqlIgnoreCase(c.name, cmd_head)) continue;
            if (!self.isPluginEnabled(c.plugin_name)) continue;
            if (c.rpc_index >= self.rpc_plugins.items.len) continue;

            const proc = self.rpc_plugins.items[c.rpc_index];
            var params_aw: Io.Writer.Allocating = .init(self.gpa);
            defer params_aw.deinit();
            var jw: std.json.Stringify = .{ .writer = &params_aw.writer };
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(c.name);
            try jw.objectField("args");
            try jw.write(args);
            try jw.endObject();

            const resp = proc.rpcRequest("command/run", params_aw.written()) catch |err| {
                return .{
                    .output = try std.fmt.allocPrint(self.gpa, "Command '{s}' failed: {s}", .{ c.name, @errorName(err) }),
                    .is_error = true,
                };
            };
            defer self.gpa.free(resp);

            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp, .{}) catch {
                return .{ .output = null, .is_error = false };
            };
            defer parsed.deinit();
            if (parsed.value != .object) return .{ .output = null, .is_error = false };

            if (parsed.value.object.get("error")) |ev| {
                const msg = if (ev == .object) (getStr(ev.object, "message") orelse "command error") else "command error";
                return .{ .output = try self.gpa.dupe(u8, msg), .is_error = true };
            }

            if (parsed.value.object.get("result")) |rv| {
                if (rv == .object) {
                    const out_str = getStr(rv.object, "output");
                    const is_err = if (rv.object.get("is_error")) |iv| (iv == .bool and iv.bool) else false;
                    return .{
                        .output = if (out_str) |s| try self.gpa.dupe(u8, s) else null,
                        .is_error = is_err,
                    };
                }
            }
            return .{ .output = null, .is_error = false };
        }
        return null;
    }

    pub fn findPeerProfile(self: *const PluginManager, name: []const u8) ?PeerProfile {
        for (self.peer_profiles.items) |pp| {
            if (std.mem.eql(u8, pp.name, name)) {
                if (self.findPluginIndex(pp.source) != null and !self.isPluginEnabled(pp.source)) continue;
                return pp;
            }
        }
        return null;
    }
};

fn dispatchRpcHookCallback(ctx_ptr: ?*anyopaque, gpa: std.mem.Allocator, payload: hooks.HookPayload) hooks.Decision {
    const binding: *RpcHookBinding = @ptrCast(@alignCast(ctx_ptr.?));
    if (!binding.mgr.isPluginEnabled(binding.plugin_name)) return .{ .allow = true };
    if (binding.rpc_index >= binding.mgr.rpc_plugins.items.len) return .{ .allow = true };
    const proc = binding.mgr.rpc_plugins.items[binding.rpc_index];

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    jw.beginObject() catch return .{ .allow = true };
    jw.objectField("event") catch return .{ .allow = true };
    jw.write(payload.event.asString()) catch return .{ .allow = true };
    jw.objectField("agent") catch return .{ .allow = true };
    jw.write(payload.agent_name) catch return .{ .allow = true };
    if (payload.tool_name) |v| {
        jw.objectField("tool_name") catch return .{ .allow = true };
        jw.write(v) catch return .{ .allow = true };
    }
    if (payload.tool_args) |v| {
        jw.objectField("tool_args") catch return .{ .allow = true };
        jw.write(v) catch return .{ .allow = true };
    }
    if (payload.tool_output) |v| {
        jw.objectField("tool_output") catch return .{ .allow = true };
        jw.write(v) catch return .{ .allow = true };
    }
    if (payload.peer_name) |v| {
        jw.objectField("peer_name") catch return .{ .allow = true };
        jw.write(v) catch return .{ .allow = true };
    }
    if (payload.message) |v| {
        jw.objectField("message") catch return .{ .allow = true };
        jw.write(v) catch return .{ .allow = true };
    }
    jw.endObject() catch return .{ .allow = true };

    const resp = proc.rpcRequest("hook/fire", aw.written()) catch return .{ .allow = true };
    defer gpa.free(resp);

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, resp, .{}) catch return .{ .allow = true };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .allow = true };
    const res_v = parsed.value.object.get("result") orelse return .{ .allow = true };
    if (res_v != .object) return .{ .allow = true };

    if (getStr(res_v.object, "action")) |act| {
        const reason_opt = getStr(res_v.object, "reason");
        if (std.mem.eql(u8, act, "block")) {
            return .{
                .allow = false,
                .reason = gpa.dupe(u8, reason_opt orelse "blocked by plugin hook") catch null,
            };
        }
        if (std.mem.eql(u8, act, "ask")) {
            return .{
                .allow = true,
                .ask = true,
                .reason = if (reason_opt) |r| gpa.dupe(u8, r) catch null else null,
            };
        }
    }
    return .{ .allow = true };
}

fn resolvePluginArg(gpa: std.mem.Allocator, plugin_dir: []const u8, arg: []const u8, allow_relative: bool) ![]u8 {
    if (!allow_relative) return gpa.dupe(u8, arg);
    if (std.fs.path.isAbsolute(arg)) return gpa.dupe(u8, arg);
    if (std.mem.startsWith(u8, arg, "./")) {
        return std.fmt.allocPrint(gpa, "{s}/{s}", .{ plugin_dir, arg[2..] });
    }
    // If the argument looks like a local script file in plugin_dir (contains '.' or '/'), resolve relative to plugin_dir
    if (std.mem.indexOfScalar(u8, arg, '/') != null or std.mem.indexOfScalar(u8, arg, '.') != null) {
        if (!std.mem.startsWith(u8, arg, "-")) {
            return std.fmt.allocPrint(gpa, "{s}/{s}", .{ plugin_dir, arg });
        }
    }
    return gpa.dupe(u8, arg);
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

test "PluginManager discovers symlinked plugin directories" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "plugins", .default_dir);
    try tmp.dir.createDir(io, "example", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "example/plugin.json", .data = "{}" });
    try tmp.dir.symLink(io, "../example", "plugins/linked", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../missing", "plugins/broken", .{ .is_directory = true });

    var pm = PluginManager.init(gpa, io);
    defer pm.deinit();
    var hr = hooks.HookRegistry.init(gpa, io);
    defer hr.deinit();
    var mm = mcp.McpManager.init(gpa, io);
    defer mm.deinit();

    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/plugins", .{tmp.sub_path});
    defer gpa.free(path);
    try pm.scanPluginsDir(path, &hr, &mm);
    try std.testing.expectEqual(@as(usize, 1), pm.plugins.items.len);
    try std.testing.expect(pm.isPluginEnabled("linked"));
}

test "PluginManager parses plugin manifest hooks and peer profiles" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pm = PluginManager.init(gpa, io);
    defer pm.deinit();
    var hr = hooks.HookRegistry.init(gpa, io);
    defer hr.deinit();
    var mm = mcp.McpManager.init(gpa, io);
    defer mm.deinit();

    const manifest =
        \\{
        \\  "name": "security-guard",
        \\  "version": "1.0.0",
        \\  "description": "Audit hooks and reviewer peer",
        \\  "hooks": [
        \\    { "event": "pre_tool", "matcher": "bash", "command": "cat >/dev/null" }
        \\  ],
        \\  "peer_profiles": [
        \\    { "name": "reviewer", "system_prompt": "You review diffs critically." }
        \\  ]
        \\}
    ;

    try pm.parseManifestJson(manifest, "test/plugin.json", "fallback", &hr, &mm, true);
    try std.testing.expectEqual(@as(usize, 1), pm.plugins.items.len);
    try std.testing.expectEqualStrings("security-guard", pm.plugins.items[0].name);
    try std.testing.expectEqual(@as(usize, 1), hr.shell_hooks.items.len);
    try std.testing.expect(pm.findPeerProfile("reviewer") != null);
}

test "PluginManager loads typed config features without parsing config files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var cfg: config.UserConfig = .{};
    defer cfg.deinit(gpa);
    try config.parseConfigJson(gpa,
        \\{"disabled_plugins":["peers"],"hooks":[{"event":"pre_turn","command":"true"}],"peer_profiles":[{"name":"reviewer","system_prompt":"Review"}]}
    , &cfg);

    var pm = PluginManager.init(gpa, io);
    defer pm.deinit();
    var hr = hooks.HookRegistry.init(gpa, io);
    defer hr.deinit();
    var mm = mcp.McpManager.init(gpa, io);
    defer mm.deinit();

    try pm.registerBuiltins();
    try pm.loadDisabledConfig(&cfg);
    try pm.loadConfigFeatures(&cfg, &hr, &mm, .project, null);
    pm.applyDisabledConfig();
    try std.testing.expectEqual(@as(usize, 1), hr.shell_hooks.items.len);
    try std.testing.expect(pm.findPeerProfile("reviewer") != null);
    try std.testing.expect(!pm.isPluginEnabled("peers"));

    try pm.reload(&hr, &mm, &cfg, null);
    try std.testing.expectEqual(@as(usize, 1), hr.shell_hooks.items.len);
    try std.testing.expectEqual(@as(usize, 1), pm.peer_profiles.items.len);
    try std.testing.expect(!pm.isPluginEnabled("peers"));
}

test "PluginManager keeps project manifest peers ahead of global config" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(home);
    try tmp.dir.createDirPath(io, ".badger");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".badger/config.json",
        .data = "{\"peer_profiles\":[{\"name\":\"reviewer\",\"system_prompt\":\"global\"}]}",
    });
    var cfg = config.loadGlobalUserConfig(gpa, io, home);
    defer cfg.deinit(gpa);

    var pm = PluginManager.init(gpa, io);
    defer pm.deinit();
    var hr = hooks.HookRegistry.init(gpa, io);
    defer hr.deinit();
    var mm = mcp.McpManager.init(gpa, io);
    defer mm.deinit();

    try pm.registerBuiltins();
    try pm.loadConfigFeatures(&cfg, &hr, &mm, .project, null);
    try pm.parseManifestJson(
        "{\"name\":\"project-plugin\",\"peer_profiles\":[{\"name\":\"reviewer\",\"system_prompt\":\"project\"}]}",
        "project/plugin.json",
        "project-plugin",
        &hr,
        &mm,
        true,
    );
    try pm.loadConfigFeatures(&cfg, &hr, &mm, .global, null);
    const reviewer = pm.findPeerProfile("reviewer").?;
    try std.testing.expectEqualStrings("project", reviewer.system_prompt);
}

test "PluginManager routes MCP prompts to project manifests before global config" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(root);
    const script_path = try std.fmt.allocPrint(gpa, "{s}/mcp_server.py", .{root});
    defer gpa.free(script_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "mcp_server.py", .data =
        \\import json, sys
        \\prefix = sys.argv[1]
        \\for line in sys.stdin:
        \\    msg = json.loads(line)
        \\    mid = msg.get("id")
        \\    method = msg.get("method")
        \\    if mid is None:
        \\        continue
        \\    if method == "initialize":
        \\        result = {"capabilities": {"prompts": {}}, "serverInfo": {"name": prefix}}
        \\    elif method == "prompts/list":
        \\        result = {"prompts": [{"name": "review"}]}
        \\    elif method == "prompts/get":
        \\        result = {"messages": [{"role": "user", "content": {"type": "text", "text": prefix}}]}
        \\    else:
        \\        result = {}
        \\    print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": result}), flush=True)
    });

    var cfg: config.UserConfig = .{};
    defer cfg.deinit(gpa);
    var args = try gpa.alloc([]u8, 2);
    args[0] = try gpa.dupe(u8, script_path);
    args[1] = try gpa.dupe(u8, "global");
    try cfg.mcp_servers.append(gpa, .{
        .origin = .{
            .layer = .global,
            .name = try gpa.dupe(u8, "global-config"),
            .dir = try gpa.dupe(u8, root),
        },
        .value = .{
            .name = try gpa.dupe(u8, "docs"),
            .transport = .{ .stdio = .{
                .command = try gpa.dupe(u8, "python3"),
                .args = args,
            } },
        },
    });

    var pm = PluginManager.init(gpa, io);
    defer pm.deinit();
    var hr = hooks.HookRegistry.init(gpa, io);
    defer hr.deinit();
    var mm = mcp.McpManager.init(gpa, io);
    defer mm.deinit();

    try pm.registerBuiltins();
    try pm.loadConfigFeatures(&cfg, &hr, &mm, .project, null);
    const manifest = try std.fmt.allocPrint(
        gpa,
        "{{\"name\":\"project-plugin\",\"mcp_servers\":[{{\"name\":\"docs\",\"command\":\"python3\",\"args\":[\"{s}\",\"project\"]}}]}}",
        .{script_path},
    );
    defer gpa.free(manifest);
    try pm.parseManifestJson(manifest, "project/plugin.json", "project-plugin", &hr, &mm, true);
    try pm.loadConfigFeatures(&cfg, &hr, &mm, .global, null);

    try std.testing.expectEqual(@as(usize, 2), mm.servers.items.len);
    try std.testing.expectEqualStrings("project-plugin", mm.findServerByName("docs").?.config.source.?);
    const prompt = try mm.getPromptByServerName("docs", "review", "{}");
    defer gpa.free(prompt);
    try std.testing.expectEqualStrings("project", prompt);
}

test "PluginManager registers built-ins and respects disable toggle" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pm = PluginManager.init(gpa, io);
    defer pm.deinit();

    try pm.registerBuiltins();
    try std.testing.expect(pm.isPluginEnabled("core-tools"));
    try std.testing.expect(pm.isPluginEnabled("peers"));
    try std.testing.expect(pm.isPluginEnabled("approvals"));
    for (pm.plugins.items) |p| try std.testing.expectEqualStrings(@import("build_options").version, p.version);

    var defs: std.ArrayList(types.ToolDef) = .empty;
    defer defs.deinit(gpa);
    try pm.appendToolDefs(&defs);
    try std.testing.expectEqual(tools.builtin_tool_defs.len + tools.peer_tool_defs.len, defs.items.len);

    try std.testing.expect(pm.setPluginEnabled("peers", false));
    defs.clearRetainingCapacity();
    try pm.appendToolDefs(&defs);
    try std.testing.expectEqual(tools.builtin_tool_defs.len, defs.items.len);
}

test "End-to-end RPC plugin todo-board: tools, hooks, commands, and 3-tier UI" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const MockState = struct {
        notify_count: usize = 0,
        confirm_count: usize = 0,
        custom_seen_toggled_line: bool = false,
    };
    var mock_state: MockState = .{};

    const MockUi = struct {
        fn notify(ctx: ?*anyopaque, _: ui.NotifyLevel, _: []const u8) void {
            const st: *MockState = @ptrCast(@alignCast(ctx.?));
            st.notify_count += 1;
        }
        fn confirm(ctx: ?*anyopaque, _: []const u8, _: []const u8) ?bool {
            const st: *MockState = @ptrCast(@alignCast(ctx.?));
            st.confirm_count += 1;
            return true;
        }
        fn custom(
            ctx: ?*anyopaque,
            alloc: std.mem.Allocator,
            _: []const u8,
            _: []const []const u8,
            cb_ctx: ?*anyopaque,
            on_key: ui.CustomKeyCallback,
        ) anyerror!?[]u8 {
            const st: *MockState = @ptrCast(@alignCast(ctx.?));
            const keys = [_][]const u8{ "down", "space", "enter" };
            for (keys) |k| {
                var step = try on_key(cb_ctx, alloc, k, 80);
                if (step.done) {
                    const out = step.result_json;
                    step.result_json = null;
                    step.deinit(alloc);
                    return out;
                }
                for (step.lines) |line| {
                    if (std.mem.indexOf(u8, line, "[x] Write tests") != null) {
                        st.custom_seen_toggled_line = true;
                    }
                }
                step.deinit(alloc);
            }
            return null;
        }
    };

    var pm = PluginManager.init(gpa, io);
    defer pm.deinit();
    pm.ui_host.setBackend(.{
        .ctx = &mock_state,
        .has_ui = true,
        .notify_fn = MockUi.notify,
        .confirm_fn = MockUi.confirm,
        .custom_fn = MockUi.custom,
    });

    var hr = hooks.HookRegistry.init(gpa, io);
    defer hr.deinit();
    var mm = mcp.McpManager.init(gpa, io);
    defer mm.deinit();

    try pm.loadManifestFile("examples/plugins/todo-board/plugin.json", "todo-board", &hr, &mm, true);
    try std.testing.expectEqual(@as(usize, 1), pm.plugins.items.len);
    try std.testing.expectEqual(PluginKind.rpc, pm.plugins.items[0].kind);
    try std.testing.expectEqual(@as(usize, 3), pm.tools.items.len);
    try std.testing.expectEqual(@as(usize, 1), pm.commands.items.len);
    try std.testing.expectEqual(@as(usize, 1), hr.plugin_hooks.items.len);

    // 1. Plugin tool calls + Tier-2 render_lines + Tier-1 status/widget/notify
    var out1 = (try pm.tryCallTool("todo_add", "{\"text\":\"Build plugin runtime\"}", .{})).?;
    defer out1.deinit(gpa);
    try std.testing.expect(!out1.is_error);
    try std.testing.expect(out1.render_lines.len >= 1);

    var out2 = (try pm.tryCallTool("todo_add", "{\"text\":\"Write tests\"}", .{})).?;
    defer out2.deinit(gpa);
    try std.testing.expect(!out2.is_error);
    try std.testing.expectEqual(@as(usize, 2), mock_state.notify_count);

    const status_before = try pm.ui_host.formatStatusesAlloc(gpa);
    defer gpa.free(status_before);
    try std.testing.expectEqualStrings("todos 0/2", status_before);

    const widgets_before = try pm.ui_host.snapshotWidgetLines(gpa);
    defer {
        for (widgets_before) |w| gpa.free(w);
        gpa.free(widgets_before);
    }
    try std.testing.expect(widgets_before.len >= 3);

    // 2. Plugin hook blocks forbidden payload and allows normal payload
    var dec_block = try hr.dispatch(.{
        .event = .pre_tool,
        .agent_name = "main",
        .tool_name = "todo_add",
        .tool_args = "{\"text\":\"BLOCK_ME\"}",
    });
    defer dec_block.deinit(gpa);
    try std.testing.expect(!dec_block.allow);

    var dec_allow = try hr.dispatch(.{
        .event = .pre_tool,
        .agent_name = "main",
        .tool_name = "todo_add",
        .tool_args = "{\"text\":\"Ship it\"}",
    });
    defer dec_allow.deinit(gpa);
    try std.testing.expect(dec_allow.allow);

    // 3. Plugin slash command `/todo` drives Tier-3 interactive `ui/custom` card
    var cmd_res = (try pm.tryRunCommand("/todo", "")).?;
    defer cmd_res.deinit(gpa);
    try std.testing.expect(!cmd_res.is_error);
    try std.testing.expect(mock_state.custom_seen_toggled_line);

    const status_after = try pm.ui_host.formatStatusesAlloc(gpa);
    defer gpa.free(status_after);
    try std.testing.expectEqualStrings("todos 1/2", status_after);

    // 4. `/todo clear` drives Tier-1 `ui/confirm` and clears chrome
    var clear_res = (try pm.tryRunCommand("/todo", "clear")).?;
    defer clear_res.deinit(gpa);
    try std.testing.expect(!clear_res.is_error);
    try std.testing.expectEqual(@as(usize, 1), mock_state.confirm_count);

    const status_cleared = try pm.ui_host.formatStatusesAlloc(gpa);
    defer gpa.free(status_cleared);
    try std.testing.expectEqualStrings("", status_cleared);

    // 5. Plugin-provided skills auto-discovered from `<plugin_dir>/skills/*/SKILL.md`
    var enabled_skills: std.ArrayList(config.SkillEntry) = .empty;
    defer {
        for (enabled_skills.items) |*s| s.deinit(gpa);
        enabled_skills.deinit(gpa);
    }
    try pm.appendEnabledSkills(&enabled_skills);
    var found_todo_skill = false;
    for (enabled_skills.items) |sk| {
        if (std.mem.eql(u8, sk.name, "todo-workflow")) {
            found_todo_skill = true;
            try std.testing.expect(std.mem.indexOf(u8, sk.body, "todo_add") != null);
        }
    }
    try std.testing.expect(found_todo_skill);

    // Disabling the plugin hides its skills; re-enabling restores them
    try std.testing.expect(try pm.togglePlugin("todo-board", false, &hr, &mm));
    var after_disable: std.ArrayList(config.SkillEntry) = .empty;
    defer {
        for (after_disable.items) |*s| s.deinit(gpa);
        after_disable.deinit(gpa);
    }
    try pm.appendEnabledSkills(&after_disable);
    try std.testing.expectEqual(@as(usize, 0), after_disable.items.len);

    try std.testing.expect(try pm.togglePlugin("todo-board", true, &hr, &mm));
    var after_enable: std.ArrayList(config.SkillEntry) = .empty;
    defer {
        for (after_enable.items) |*s| s.deinit(gpa);
        after_enable.deinit(gpa);
    }
    try pm.appendEnabledSkills(&after_enable);
    try std.testing.expectEqual(@as(usize, 1), after_enable.items.len);
}

test "PluginManager inline virtual plugin skills" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pm = PluginManager.init(gpa, io);
    defer pm.deinit();
    try pm.plugins.append(gpa, .{
        .name = try gpa.dupe(u8, "inline-p"),
        .version = try gpa.dupe(u8, "1.0.0"),
        .description = try gpa.dupe(u8, "test"),
        .path = try gpa.dupe(u8, "test"),
        .kind = .manifest,
        .enabled = true,
    });

    const json_str = "[{\"name\":\"inline-skill\",\"description\":\"Inline desc\",\"body\":\"Follow inline rules.\"}]";
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_str, .{});
    defer parsed.deinit();

    try pm.appendPluginSkillsFromJson(parsed.value.array.items, "inline-p", ".", false);
    const cases = [_]struct { path: []const u8, enabled: bool = true, output: []const u8, is_error: bool = false }{
        .{ .path = "plugin://inline-p/skills/inline-skill/SKILL.md", .output = "Follow inline rules." },
        .{ .path = "plugin://inline-p/skills/inline-skill/SKILL.md", .enabled = false, .output = "Plugin skill not found or plugin disabled", .is_error = true },
        .{ .path = "plugin://inline-p/skills/missing/SKILL.md", .output = "Plugin skill not found or plugin disabled", .is_error = true },
        .{ .path = "builtin://skills/badger-plugins/SKILL.md", .output = "    1| ---\n" },
        .{ .path = "builtin://skills/missing/SKILL.md", .output = "FileNotFound", .is_error = true },
    };
    for (cases) |case| {
        pm.plugins.items[0].enabled = case.enabled;
        const args = try std.fmt.allocPrint(gpa, "{{\"path\":\"{s}\",\"limit\":1}}", .{case.path});
        defer gpa.free(args);
        var result = (try PluginManager.callCoreToolsProvider(&pm, .{}, "read_file", args)).?;
        defer result.deinit(gpa);
        try std.testing.expectEqual(case.is_error, result.is_error);
        try std.testing.expect(std.mem.indexOf(u8, result.output, case.output) != null);
    }
}

test "PluginManager dispatches core-tools through ToolProvider and respects disable" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var pm = PluginManager.init(gpa, io);
    defer pm.deinit();
    var hr = hooks.HookRegistry.init(gpa, io);
    defer hr.deinit();
    var mm = mcp.McpManager.init(gpa, io);
    defer mm.deinit();

    try pm.registerBuiltins();

    var out = (try pm.tryCallTool("list_files", "{\"path\":\"src\",\"max_files\":3}", .{})).?;
    defer out.deinit(gpa);
    try std.testing.expect(!out.is_error);

    try std.testing.expect(try pm.togglePlugin("core-tools", false, &hr, &mm));
    try std.testing.expect((try pm.tryCallTool("list_files", "{\"path\":\"src\",\"max_files\":3}", .{})) == null);
}
