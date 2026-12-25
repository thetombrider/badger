const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");

pub const ServerTransport = enum {
    stdio,
    http,
};

pub const ServerConfig = struct {
    name: []u8,
    source: ?[]u8 = null,
    transport: ServerTransport,
    // stdio
    command: ?[]u8 = null,
    args: [][]u8 = &.{},
    // http
    url: ?[]u8 = null,
    auth_header: ?[]u8 = null,

    pub fn deinit(self: *ServerConfig, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        if (self.source) |s| gpa.free(s);
        if (self.command) |c| gpa.free(c);
        for (self.args) |a| gpa.free(a);
        if (self.args.len > 0) gpa.free(self.args);
        if (self.url) |u| gpa.free(u);
        if (self.auth_header) |a| gpa.free(a);
    }
};

pub const DiscoveredTool = struct {
    server_index: usize,
    exposed_name: []u8, // mcp__<server>__<tool>
    remote_name: []u8,
    description: []u8,
    parameters_json: []u8,

    pub fn deinit(self: *DiscoveredTool, gpa: std.mem.Allocator) void {
        gpa.free(self.exposed_name);
        gpa.free(self.remote_name);
        gpa.free(self.description);
        gpa.free(self.parameters_json);
    }
};

pub const McpServer = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: ServerConfig,
    next_id: u64 = 1,
    child: ?std.process.Child = null,
    session_id: ?[]u8 = null,
    mutex: Io.Mutex = .init,

    pub fn init(gpa: std.mem.Allocator, io: Io, config: ServerConfig) McpServer {
        return .{
            .gpa = gpa,
            .io = io,
            .config = config,
        };
    }

    pub fn deinit(self: *McpServer) void {
        if (self.child) |*c| {
            c.kill(self.io);
            self.child = null;
        }
        if (self.session_id) |sid| self.gpa.free(sid);
        self.config.deinit(self.gpa);
    }

    pub fn connect(self: *McpServer) !void {
        if (self.config.transport == .stdio) {
            const cmd = self.config.command orelse return error.MissingMcpCommand;
            var argv = try self.gpa.alloc([]const u8, 1 + self.config.args.len);
            defer self.gpa.free(argv);
            argv[0] = cmd;
            for (self.config.args, 0..) |a, i| argv[i + 1] = a;

            self.child = try std.process.spawn(self.io, .{
                .argv = argv,
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
            });
        }

        // Send MCP initialize request
        const init_params =
            \\{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"badger","version":"0.1.0"}}
        ;
        const init_resp = try self.rpcRequest("initialize", init_params);
        self.gpa.free(init_resp);

        // Send notifications/initialized (best-effort)
        self.rpcNotify("notifications/initialized", "{}") catch {};
    }

    pub fn listTools(self: *McpServer, server_index: usize, out: *std.ArrayList(DiscoveredTool)) !void {
        const resp_json = try self.rpcRequest("tools/list", "{}");
        defer self.gpa.free(resp_json);

        var parsed = try std.json.parseFromSlice(std.json.Value, self.gpa, resp_json, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;

        const result_val = parsed.value.object.get("result") orelse return;
        if (result_val != .object) return;
        const tools_val = result_val.object.get("tools") orelse return;
        if (tools_val != .array) return;

        for (tools_val.array.items) |item| {
            if (item != .object) continue;
            const name_v = item.object.get("name") orelse continue;
            if (name_v != .string or name_v.string.len == 0) continue;

            const desc_str = blk: {
                if (item.object.get("description")) |dv| {
                    if (dv == .string) break :blk dv.string;
                }
                break :blk "MCP tool";
            };

            const params_json = blk: {
                if (item.object.get("inputSchema")) |sv| {
                    break :blk try std.json.Stringify.valueAlloc(self.gpa, sv, .{});
                }
                break :blk try self.gpa.dupe(u8, "{\"type\":\"object\",\"properties\":{}}");
            };
            errdefer self.gpa.free(params_json);

            const exposed = try std.fmt.allocPrint(self.gpa, "mcp__{s}__{s}", .{ self.config.name, name_v.string });
            errdefer self.gpa.free(exposed);
            const remote = try self.gpa.dupe(u8, name_v.string);
            errdefer self.gpa.free(remote);
            const desc = try self.gpa.dupe(u8, desc_str);
            errdefer self.gpa.free(desc);

            try out.append(self.gpa, .{
                .server_index = server_index,
                .exposed_name = exposed,
                .remote_name = remote,
                .description = desc,
                .parameters_json = params_json,
            });
        }
    }

    pub fn callTool(self: *McpServer, remote_name: []const u8, arguments_json: []const u8) ![]u8 {
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(remote_name);
        try jw.objectField("arguments");
        try jw.beginWriteRaw();
        try aw.writer.writeAll(if (arguments_json.len > 0) arguments_json else "{}");
        jw.endWriteRaw();
        try jw.endObject();

        const resp_json = try self.rpcRequest("tools/call", aw.written());
        defer self.gpa.free(resp_json);

        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp_json, .{}) catch {
            return self.gpa.dupe(u8, resp_json);
        };
        defer parsed.deinit();

        if (parsed.value != .object) return self.gpa.dupe(u8, resp_json);

        if (parsed.value.object.get("error")) |err_v| {
            return std.json.Stringify.valueAlloc(self.gpa, err_v, .{});
        }

        const result_v = parsed.value.object.get("result") orelse return self.gpa.dupe(u8, resp_json);
        if (result_v == .object) {
            if (result_v.object.get("content")) |content_v| {
                if (content_v == .array) {
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(self.gpa);
                    for (content_v.array.items) |part| {
                        if (part != .object) continue;
                        if (part.object.get("text")) |tv| {
                            if (tv == .string) {
                                if (out.items.len > 0) try out.append(self.gpa, '\n');
                                try out.appendSlice(self.gpa, tv.string);
                            }
                        }
                    }
                    if (out.items.len > 0) return out.toOwnedSlice(self.gpa);
                }
            }
        }
        return std.json.Stringify.valueAlloc(self.gpa, result_v, .{});
    }

    fn rpcNotify(self: *McpServer, method: []const u8, params_raw: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const body = try std.fmt.allocPrint(
            self.gpa,
            "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}\n",
            .{ method, params_raw },
        );
        defer self.gpa.free(body);

        switch (self.config.transport) {
            .stdio => {
                const c = self.child orelse return error.McpNotConnected;
                const stdin_f = c.stdin orelse return error.McpNotConnected;
                try stdin_f.writeStreamingAll(self.io, body);
            },
            .http => {
                const resp = self.sendHttpJsonRpc(body) catch return;
                self.gpa.free(resp);
            },
        }
    }

    fn rpcRequest(self: *McpServer, method: []const u8, params_raw: []const u8) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const id = self.next_id;
        self.next_id += 1;

        const body = try std.fmt.allocPrint(
            self.gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n",
            .{ id, method, params_raw },
        );
        defer self.gpa.free(body);

        return switch (self.config.transport) {
            .stdio => self.sendStdioJsonRpc(body, id),
            .http => self.sendHttpJsonRpc(body),
        };
    }

    fn sendStdioJsonRpc(self: *McpServer, body: []const u8, expected_id: u64) ![]u8 {
        const c = self.child orelse return error.McpNotConnected;
        const stdin_f = c.stdin orelse return error.McpNotConnected;
        const stdout_f = c.stdout orelse return error.McpNotConnected;

        try stdin_f.writeStreamingAll(self.io, body);

        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.gpa);

        var byte_buf: [1]u8 = undefined;
        var freader = stdout_f.reader(self.io, &byte_buf);

        var attempts: usize = 0;
        while (attempts < 64) : (attempts += 1) {
            line.clearRetainingCapacity();
            while (true) {
                const b = freader.interface.takeByte() catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                if (b == '\n') break;
                if (b != '\r') try line.append(self.gpa, b);
            }
            if (line.items.len == 0) continue;

            // Check if this JSON-RPC response matches expected_id (skip server notifications)
            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, line.items, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("id")) |id_v| {
                    if (id_v == .integer and id_v.integer == @as(i64, @intCast(expected_id))) {
                        return line.toOwnedSlice(self.gpa);
                    }
                }
            }
        }
        return error.McpTimeout;
    }

    fn sendHttpJsonRpc(self: *McpServer, body: []const u8) ![]u8 {
        const url = self.config.url orelse return error.MissingMcpUrl;
        var client: std.http.Client = .{ .allocator = self.gpa, .io = self.io };
        defer client.deinit();

        const uri = try std.Uri.parse(url);
        var headers: std.ArrayList(std.http.Header) = .empty;
        defer headers.deinit(self.gpa);

        try headers.append(self.gpa, .{ .name = "accept", .value = "application/json, text/event-stream" });
        if (self.config.auth_header) |ah| {
            try headers.append(self.gpa, .{ .name = "authorization", .value = ah });
        }
        if (self.session_id) |sid| {
            try headers.append(self.gpa, .{ .name = "mcp-session-id", .value = sid });
        }

        var req = try client.request(.POST, uri, .{
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = headers.items,
            .keep_alive = false,
        });
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = body.len };
        var req_body = try req.sendBodyUnflushed(&.{});
        try req_body.writer.writeAll(body);
        try req_body.end();
        try req.connection.?.flush();

        var redirect_buf: [4096]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);

        // Capture Mcp-Session-Id & content-type BEFORE calling readerDecompressing
        const is_sse = if (response.head.content_type) |ct|
            std.mem.indexOf(u8, ct, "text/event-stream") != null
        else
            false;
        var it = response.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                if (self.session_id) |old| self.gpa.free(old);
                self.session_id = try self.gpa.dupe(u8, h.value);
            }
        }

        var transfer_buf: [4096]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, &.{});

        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        _ = reader.streamRemaining(&aw.writer) catch {};

        const raw = aw.written();
        // If server responded with text/event-stream, extract the first `data:` payload
        if (is_sse) {
            var lines = std.mem.splitScalar(u8, raw, '\n');
            while (lines.next()) |l| {
                const trimmed = std.mem.trim(u8, l, " \t\r");
                if (std.mem.startsWith(u8, trimmed, "data:")) {
                    const data = std.mem.trim(u8, trimmed["data:".len..], " \t");
                    if (data.len > 0) return self.gpa.dupe(u8, data);
                }
            }
        }
        return aw.toOwnedSlice();
    }
};

pub const McpManager = struct {
    gpa: std.mem.Allocator,
    io: Io,
    servers: std.ArrayList(*McpServer) = .empty,
    tools: std.ArrayList(DiscoveredTool) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io) McpManager {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn clear(self: *McpManager) void {
        for (self.tools.items) |*t| t.deinit(self.gpa);
        self.tools.clearRetainingCapacity();
        for (self.servers.items) |s| {
            s.deinit();
            self.gpa.destroy(s);
        }
        self.servers.clearRetainingCapacity();
    }

    pub fn removeServersBySource(self: *McpManager, source: []const u8) void {
        var idx: usize = 0;
        while (idx < self.servers.items.len) {
            const srv = self.servers.items[idx];
            if (srv.config.source != null and std.mem.eql(u8, srv.config.source.?, source)) {
                // Remove all tools owned by this server and shift higher server_index references down
                var ti: usize = 0;
                while (ti < self.tools.items.len) {
                    if (self.tools.items[ti].server_index == idx) {
                        var rem = self.tools.orderedRemove(ti);
                        rem.deinit(self.gpa);
                    } else {
                        if (self.tools.items[ti].server_index > idx) {
                            self.tools.items[ti].server_index -= 1;
                        }
                        ti += 1;
                    }
                }
                const removed_srv = self.servers.orderedRemove(idx);
                removed_srv.deinit();
                self.gpa.destroy(removed_srv);
            } else {
                idx += 1;
            }
        }
    }

    pub fn deinit(self: *McpManager) void {
        self.clear();
        self.tools.deinit(self.gpa);
        self.servers.deinit(self.gpa);
    }

    pub fn addAndConnect(self: *McpManager, config: ServerConfig) !void {
        const srv = try self.gpa.create(McpServer);
        srv.* = McpServer.init(self.gpa, self.io, config);
        errdefer {
            srv.deinit();
            self.gpa.destroy(srv);
        }
        try srv.connect();
        const idx = self.servers.items.len;
        const prev_tools_len = self.tools.items.len;
        try self.servers.append(self.gpa, srv);
        errdefer {
            _ = self.servers.pop();
            while (self.tools.items.len > prev_tools_len) {
                var rem = self.tools.pop().?;
                rem.deinit(self.gpa);
            }
        }
        try srv.listTools(idx, &self.tools);
    }

    pub fn appendToolDefs(self: *const McpManager, out: *std.ArrayList(types.ToolDef)) !void {
        for (self.tools.items) |t| {
            try out.append(self.gpa, .{
                .name = t.exposed_name,
                .description = t.description,
                .parameters_json = t.parameters_json,
            });
        }
    }

    pub fn tryCallTool(self: *McpManager, exposed_name: []const u8, arguments_json: []const u8) !?[]u8 {
        for (self.tools.items) |t| {
            if (std.mem.eql(u8, t.exposed_name, exposed_name)) {
                const srv = self.servers.items[t.server_index];
                return try srv.callTool(t.remote_name, arguments_json);
            }
        }
        return null;
    }
};
