const std = @import("std");
const version = @import("build_options").version;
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
    session_only: bool = false,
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

pub const DiscoveredResource = struct {
    server_index: usize,
    server_name: []u8,
    uri: []u8,
    name: []u8,
    description: []u8,
    mime_type: ?[]u8 = null,

    pub fn deinit(self: *DiscoveredResource, gpa: std.mem.Allocator) void {
        gpa.free(self.server_name);
        gpa.free(self.uri);
        gpa.free(self.name);
        gpa.free(self.description);
        if (self.mime_type) |m| gpa.free(m);
    }
};

pub const DiscoveredPromptArg = struct {
    name: []u8,
    description: []u8,
    required: bool = false,

    pub fn deinit(self: *DiscoveredPromptArg, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.description);
    }
};

pub const DiscoveredPrompt = struct {
    server_index: usize,
    server_name: []u8,
    name: []u8,
    description: []u8,
    arguments: []DiscoveredPromptArg = &.{},

    pub fn deinit(self: *DiscoveredPrompt, gpa: std.mem.Allocator) void {
        gpa.free(self.server_name);
        gpa.free(self.name);
        gpa.free(self.description);
        for (self.arguments) |*a| a.deinit(gpa);
        if (self.arguments.len > 0) gpa.free(self.arguments);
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
        const init_params = "{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{},\"clientInfo\":{\"name\":\"badger\",\"version\":\"" ++ version ++ "\"}}";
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

    pub fn listResources(self: *McpServer, server_index: usize, out: *std.ArrayList(DiscoveredResource)) !void {
        var cursor: ?[]u8 = null;
        defer if (cursor) |c| self.gpa.free(c);

        var pages: usize = 0;
        while (pages < 64) : (pages += 1) {
            const params_json = if (cursor) |c| blk: {
                var aw: Io.Writer.Allocating = .init(self.gpa);
                defer aw.deinit();
                var jw: std.json.Stringify = .{ .writer = &aw.writer };
                try jw.beginObject();
                try jw.objectField("cursor");
                try jw.write(c);
                try jw.endObject();
                break :blk try aw.toOwnedSlice();
            } else try self.gpa.dupe(u8, "{}");
            defer self.gpa.free(params_json);

            const resp_json = try self.rpcRequest("resources/list", params_json);
            defer self.gpa.free(resp_json);

            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp_json, .{}) catch return;
            defer parsed.deinit();

            if (parsed.value != .object) return;
            if (parsed.value.object.get("error") != null) return;
            const result_v = parsed.value.object.get("result") orelse return;
            if (result_v != .object) return;
            const res_v = result_v.object.get("resources") orelse return;
            if (res_v != .array) return;

            for (res_v.array.items) |r| {
                if (r != .object) continue;
                const uri_v = r.object.get("uri") orelse continue;
                if (uri_v != .string) continue;
                const name_str = if (r.object.get("name")) |nv| (if (nv == .string) nv.string else uri_v.string) else uri_v.string;
                const desc_str = if (r.object.get("description")) |dv| (if (dv == .string) dv.string else "") else "";
                const mime_str: ?[]const u8 = if (r.object.get("mimeType")) |mv| (if (mv == .string) mv.string else null) else null;

                const sname = try self.gpa.dupe(u8, self.config.name);
                errdefer self.gpa.free(sname);
                const uri = try self.gpa.dupe(u8, uri_v.string);
                errdefer self.gpa.free(uri);
                const name = try self.gpa.dupe(u8, name_str);
                errdefer self.gpa.free(name);
                const desc = try self.gpa.dupe(u8, desc_str);
                errdefer self.gpa.free(desc);
                const mime = if (mime_str) |m| try self.gpa.dupe(u8, m) else null;
                errdefer if (mime) |m| self.gpa.free(m);

                try out.append(self.gpa, .{
                    .server_index = server_index,
                    .server_name = sname,
                    .uri = uri,
                    .name = name,
                    .description = desc,
                    .mime_type = mime,
                });
            }

            if (cursor) |old| {
                self.gpa.free(old);
                cursor = null;
            }
            if (result_v.object.get("nextCursor")) |nc| {
                if (nc == .string and nc.string.len > 0) {
                    cursor = try self.gpa.dupe(u8, nc.string);
                    continue;
                }
            }
            break;
        }
    }

    pub fn readResource(self: *McpServer, uri: []const u8) ![]u8 {
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("uri");
        try jw.write(uri);
        try jw.endObject();

        const resp_json = try self.rpcRequest("resources/read", aw.written());
        defer self.gpa.free(resp_json);

        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp_json, .{}) catch {
            return self.gpa.dupe(u8, resp_json);
        };
        defer parsed.deinit();

        if (parsed.value != .object) return error.McpRequestFailed;
        if (parsed.value.object.get("error") != null) {
            return error.McpRequestFailed;
        }
        const result_v = parsed.value.object.get("result") orelse return error.McpRequestFailed;
        if (result_v == .object) {
            if (result_v.object.get("contents")) |contents_v| {
                if (contents_v == .array) {
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(self.gpa);
                    for (contents_v.array.items) |item| {
                        if (item != .object) continue;
                        if (item.object.get("text")) |tv| {
                            if (tv == .string) {
                                if (out.items.len > 0) try out.append(self.gpa, '\n');
                                try out.appendSlice(self.gpa, tv.string);
                                continue;
                            }
                        }
                        if (item.object.get("blob")) |bv| {
                            if (bv == .string) {
                                const mime = if (item.object.get("mimeType")) |mv|
                                    (if (mv == .string) mv.string else "application/octet-stream")
                                else
                                    "application/octet-stream";
                                if (out.items.len > 0) try out.append(self.gpa, '\n');
                                const note = try std.fmt.allocPrint(self.gpa, "[binary resource: {s}, {d} base64 chars]", .{ mime, bv.string.len });
                                defer self.gpa.free(note);
                                try out.appendSlice(self.gpa, note);
                            }
                        }
                    }
                    if (out.items.len > 0) return out.toOwnedSlice(self.gpa);
                }
            }
        }
        return std.json.Stringify.valueAlloc(self.gpa, result_v, .{});
    }

    pub fn listPrompts(self: *McpServer, server_index: usize, out: *std.ArrayList(DiscoveredPrompt)) !void {
        var cursor: ?[]u8 = null;
        defer if (cursor) |c| self.gpa.free(c);

        var pages: usize = 0;
        while (pages < 64) : (pages += 1) {
            const params_json = if (cursor) |c| blk: {
                var aw: Io.Writer.Allocating = .init(self.gpa);
                defer aw.deinit();
                var jw: std.json.Stringify = .{ .writer = &aw.writer };
                try jw.beginObject();
                try jw.objectField("cursor");
                try jw.write(c);
                try jw.endObject();
                break :blk try aw.toOwnedSlice();
            } else try self.gpa.dupe(u8, "{}");
            defer self.gpa.free(params_json);

            const resp_json = try self.rpcRequest("prompts/list", params_json);
            defer self.gpa.free(resp_json);

            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp_json, .{}) catch return;
            defer parsed.deinit();

            if (parsed.value != .object) return;
            if (parsed.value.object.get("error") != null) return;
            const result_v = parsed.value.object.get("result") orelse return;
            if (result_v != .object) return;
            const prompts_v = result_v.object.get("prompts") orelse return;
            if (prompts_v != .array) return;

            for (prompts_v.array.items) |p| {
                if (p != .object) continue;
                const name_v = p.object.get("name") orelse continue;
                if (name_v != .string) continue;
                const desc_str = if (p.object.get("description")) |dv| (if (dv == .string) dv.string else "") else "";

                var arg_list: std.ArrayList(DiscoveredPromptArg) = .empty;
                errdefer {
                    for (arg_list.items) |*a| a.deinit(self.gpa);
                    arg_list.deinit(self.gpa);
                }
                if (p.object.get("arguments")) |args_v| {
                    if (args_v == .array) {
                        for (args_v.array.items) |a| {
                            if (a != .object) continue;
                            const an = a.object.get("name") orelse continue;
                            if (an != .string) continue;
                            const ad = if (a.object.get("description")) |dv| (if (dv == .string) dv.string else "") else "";
                            const req = if (a.object.get("required")) |rv| (rv == .bool and rv.bool) else false;
                            const an_dup = try self.gpa.dupe(u8, an.string);
                            errdefer self.gpa.free(an_dup);
                            const ad_dup = try self.gpa.dupe(u8, ad);
                            errdefer self.gpa.free(ad_dup);
                            try arg_list.append(self.gpa, .{
                                .name = an_dup,
                                .description = ad_dup,
                                .required = req,
                            });
                        }
                    }
                }

                const sname = try self.gpa.dupe(u8, self.config.name);
                errdefer self.gpa.free(sname);
                const pname = try self.gpa.dupe(u8, name_v.string);
                errdefer self.gpa.free(pname);
                const pdesc = try self.gpa.dupe(u8, desc_str);
                errdefer self.gpa.free(pdesc);
                const owned_args = try arg_list.toOwnedSlice(self.gpa);

                try out.append(self.gpa, .{
                    .server_index = server_index,
                    .server_name = sname,
                    .name = pname,
                    .description = pdesc,
                    .arguments = owned_args,
                });
            }

            if (cursor) |old| {
                self.gpa.free(old);
                cursor = null;
            }
            if (result_v.object.get("nextCursor")) |nc| {
                if (nc == .string and nc.string.len > 0) {
                    cursor = try self.gpa.dupe(u8, nc.string);
                    continue;
                }
            }
            break;
        }
    }

    pub fn getPrompt(self: *McpServer, prompt_name: []const u8, arguments_json: []const u8) ![]u8 {
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(prompt_name);
        if (arguments_json.len > 0 and !std.mem.eql(u8, arguments_json, "{}")) {
            try jw.objectField("arguments");
            try jw.beginWriteRaw();
            try aw.writer.writeAll(arguments_json);
            jw.endWriteRaw();
        }
        try jw.endObject();

        const resp_json = try self.rpcRequest("prompts/get", aw.written());
        defer self.gpa.free(resp_json);

        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp_json, .{}) catch {
            return self.gpa.dupe(u8, resp_json);
        };
        defer parsed.deinit();

        if (parsed.value != .object) return error.McpRequestFailed;
        if (parsed.value.object.get("error") != null) {
            return error.McpRequestFailed;
        }
        const result_v = parsed.value.object.get("result") orelse return error.McpRequestFailed;
        if (result_v == .object) {
            if (result_v.object.get("messages")) |msgs_v| {
                if (msgs_v == .array) {
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(self.gpa);
                    for (msgs_v.array.items) |msg| {
                        if (msg != .object) continue;
                        const content = msg.object.get("content") orelse continue;
                        if (content == .object) {
                            if (content.object.get("text")) |tv| {
                                if (tv == .string) {
                                    if (out.items.len > 0) try out.appendSlice(self.gpa, "\n\n");
                                    try out.appendSlice(self.gpa, tv.string);
                                }
                            } else if (content.object.get("resource")) |rv| {
                                if (rv == .object) {
                                    if (rv.object.get("text")) |rt| {
                                        if (rt == .string) {
                                            if (out.items.len > 0) try out.appendSlice(self.gpa, "\n\n");
                                            try out.appendSlice(self.gpa, rt.string);
                                        }
                                    }
                                }
                            }
                        } else if (content == .string) {
                            if (out.items.len > 0) try out.appendSlice(self.gpa, "\n\n");
                            try out.appendSlice(self.gpa, content.string);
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
    resources: std.ArrayList(DiscoveredResource) = .empty,
    prompts: std.ArrayList(DiscoveredPrompt) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io) McpManager {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn clear(self: *McpManager) void {
        for (self.tools.items) |*t| t.deinit(self.gpa);
        self.tools.clearRetainingCapacity();
        for (self.resources.items) |*r| r.deinit(self.gpa);
        self.resources.clearRetainingCapacity();
        for (self.prompts.items) |*p| p.deinit(self.gpa);
        self.prompts.clearRetainingCapacity();
        for (self.servers.items) |s| {
            s.deinit();
            self.gpa.destroy(s);
        }
        self.servers.clearRetainingCapacity();
    }

    fn removeServerAt(self: *McpManager, idx: usize) void {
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
        var ri: usize = 0;
        while (ri < self.resources.items.len) {
            if (self.resources.items[ri].server_index == idx) {
                var rem = self.resources.orderedRemove(ri);
                rem.deinit(self.gpa);
            } else {
                if (self.resources.items[ri].server_index > idx) {
                    self.resources.items[ri].server_index -= 1;
                }
                ri += 1;
            }
        }
        var pi: usize = 0;
        while (pi < self.prompts.items.len) {
            if (self.prompts.items[pi].server_index == idx) {
                var rem = self.prompts.orderedRemove(pi);
                rem.deinit(self.gpa);
            } else {
                if (self.prompts.items[pi].server_index > idx) {
                    self.prompts.items[pi].server_index -= 1;
                }
                pi += 1;
            }
        }
        const removed_srv = self.servers.orderedRemove(idx);
        removed_srv.deinit();
        self.gpa.destroy(removed_srv);
    }

    pub fn removeSessionOnlyServers(self: *McpManager) void {
        var idx = self.servers.items.len;
        while (idx > 0) {
            idx -= 1;
            if (self.servers.items[idx].config.session_only) self.removeServerAt(idx);
        }
    }

    pub fn removeServersBySource(self: *McpManager, source: []const u8) void {
        var idx: usize = 0;
        while (idx < self.servers.items.len) {
            const srv = self.servers.items[idx];
            if (srv.config.source != null and std.mem.eql(u8, srv.config.source.?, source)) {
                self.removeServerAt(idx);
            } else {
                idx += 1;
            }
        }
    }

    pub fn removeServerByName(self: *McpManager, name: []const u8) bool {
        var removed = false;
        var idx: usize = 0;
        while (idx < self.servers.items.len) {
            if (std.mem.eql(u8, self.servers.items[idx].config.name, name)) {
                self.removeServerAt(idx);
                removed = true;
            } else {
                idx += 1;
            }
        }
        return removed;
    }

    pub fn deinit(self: *McpManager) void {
        self.clear();
        self.tools.deinit(self.gpa);
        self.resources.deinit(self.gpa);
        self.prompts.deinit(self.gpa);
        self.servers.deinit(self.gpa);
    }

    /// Takes ownership of config, including on connection failure.
    pub fn addAndConnect(self: *McpManager, config: ServerConfig) !void {
        const srv = self.gpa.create(McpServer) catch |err| {
            var owned = config;
            owned.deinit(self.gpa);
            return err;
        };
        srv.* = McpServer.init(self.gpa, self.io, config);
        errdefer {
            srv.deinit();
            self.gpa.destroy(srv);
        }
        try srv.connect();
        const idx = self.servers.items.len;
        const prev_tools_len = self.tools.items.len;
        const prev_res_len = self.resources.items.len;
        const prev_prompts_len = self.prompts.items.len;
        try self.servers.append(self.gpa, srv);
        errdefer {
            _ = self.servers.pop();
            while (self.tools.items.len > prev_tools_len) {
                var rem = self.tools.pop().?;
                rem.deinit(self.gpa);
            }
            while (self.resources.items.len > prev_res_len) {
                var rem = self.resources.pop().?;
                rem.deinit(self.gpa);
            }
            while (self.prompts.items.len > prev_prompts_len) {
                var rem = self.prompts.pop().?;
                rem.deinit(self.gpa);
            }
        }
        try srv.listTools(idx, &self.tools);
        srv.listResources(idx, &self.resources) catch {};
        srv.listPrompts(idx, &self.prompts) catch {};
    }

    pub fn appendToolDefs(self: *const McpManager, out: *std.ArrayList(types.ToolDef)) !void {
        for (self.tools.items) |t| {
            try out.append(self.gpa, .{
                .name = t.exposed_name,
                .description = t.description,
                .parameters_json = t.parameters_json,
            });
        }
        if (self.servers.items.len > 0) {
            try out.appendSlice(self.gpa, &MCP_META_TOOL_DEFS);
        }
    }

    pub fn tryCallTool(self: *McpManager, exposed_name: []const u8, arguments_json: []const u8) !?[]u8 {
        if (try self.tryCallMetaTool(exposed_name, arguments_json)) |meta_out| {
            return meta_out;
        }
        for (self.tools.items) |t| {
            if (std.mem.eql(u8, t.exposed_name, exposed_name)) {
                const srv = self.servers.items[t.server_index];
                return try srv.callTool(t.remote_name, arguments_json);
            }
        }
        return null;
    }

    pub fn findServerByName(self: *const McpManager, name: []const u8) ?*McpServer {
        for (self.servers.items) |srv| {
            if (std.mem.eql(u8, srv.config.name, name)) return srv;
        }
        return null;
    }

    pub fn readResourceByServerName(self: *McpManager, server_name: []const u8, uri: []const u8) ![]u8 {
        for (self.resources.items) |r| {
            if (std.mem.eql(u8, r.server_name, server_name) and std.mem.eql(u8, r.uri, uri)) {
                return self.servers.items[r.server_index].readResource(uri);
            }
        }
        const srv = self.findServerByName(server_name) orelse return error.McpServerNotFound;
        return srv.readResource(uri);
    }

    pub fn getPromptByServerName(
        self: *McpManager,
        server_name: []const u8,
        prompt_name: []const u8,
        arguments_json: []const u8,
    ) ![]u8 {
        for (self.prompts.items) |p| {
            if (std.mem.eql(u8, p.server_name, server_name) and std.mem.eql(u8, p.name, prompt_name)) {
                return self.servers.items[p.server_index].getPrompt(prompt_name, arguments_json);
            }
        }
        const srv = self.findServerByName(server_name) orelse return error.McpServerNotFound;
        return srv.getPrompt(prompt_name, arguments_json);
    }

    pub fn formatResourcesList(self: *const McpManager, server_filter: ?[]const u8) ![]u8 {
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var count: usize = 0;
        for (self.resources.items) |r| {
            if (server_filter) |sf| {
                if (!std.mem.eql(u8, r.server_name, sf)) continue;
            }
            try aw.writer.print("- [{s}] {s}", .{ r.server_name, r.uri });
            if (r.name.len > 0 and !std.mem.eql(u8, r.name, r.uri)) {
                try aw.writer.print(" ({s})", .{r.name});
            }
            if (r.mime_type) |mt| {
                try aw.writer.print(" [{s}]", .{mt});
            }
            if (r.description.len > 0) {
                try aw.writer.print(" — {s}", .{r.description});
            }
            try aw.writer.writeByte('\n');
            count += 1;
        }
        if (count == 0) {
            try aw.writer.writeAll("(no MCP resources discovered)");
        }
        return aw.toOwnedSlice();
    }

    pub fn formatPromptsList(self: *const McpManager, server_filter: ?[]const u8) ![]u8 {
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var count: usize = 0;
        for (self.prompts.items) |p| {
            if (server_filter) |sf| {
                if (!std.mem.eql(u8, p.server_name, sf)) continue;
            }
            try aw.writer.print("- /mcp:{s}:{s}", .{ p.server_name, p.name });
            if (p.arguments.len > 0) {
                try aw.writer.writeAll(" (");
                for (p.arguments, 0..) |a, ai| {
                    if (ai > 0) try aw.writer.writeAll(", ");
                    try aw.writer.writeAll(a.name);
                    if (a.required) try aw.writer.writeByte('*');
                }
                try aw.writer.writeByte(')');
            }
            if (p.description.len > 0) {
                try aw.writer.print(" — {s}", .{p.description});
            }
            try aw.writer.writeByte('\n');
            count += 1;
        }
        if (count == 0) {
            try aw.writer.writeAll("(no MCP prompts discovered)");
        }
        return aw.toOwnedSlice();
    }

    fn tryCallMetaTool(self: *McpManager, name: []const u8, arguments_json: []const u8) !?[]u8 {
        if (std.mem.eql(u8, name, "mcp_list_resources")) {
            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, arguments_json, .{}) catch null;
            defer if (parsed) |*p| p.deinit();
            const sf = if (parsed) |p| getObjStr(p.value, "server") else null;
            return try self.formatResourcesList(sf);
        }
        if (std.mem.eql(u8, name, "mcp_read_resource")) {
            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, arguments_json, .{}) catch {
                return try self.gpa.dupe(u8, "Invalid JSON arguments");
            };
            defer parsed.deinit();
            const server = getObjStr(parsed.value, "server") orelse return try self.gpa.dupe(u8, "Missing required parameter: server");
            const uri = getObjStr(parsed.value, "uri") orelse return try self.gpa.dupe(u8, "Missing required parameter: uri");
            return self.readResourceByServerName(server, uri) catch |err|
                try std.fmt.allocPrint(self.gpa, "Failed to read MCP resource {s}:{s}: {s}", .{ server, uri, @errorName(err) });
        }
        if (std.mem.eql(u8, name, "mcp_list_prompts")) {
            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, arguments_json, .{}) catch null;
            defer if (parsed) |*p| p.deinit();
            const sf = if (parsed) |p| getObjStr(p.value, "server") else null;
            return try self.formatPromptsList(sf);
        }
        if (std.mem.eql(u8, name, "mcp_get_prompt")) {
            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, arguments_json, .{}) catch {
                return try self.gpa.dupe(u8, "Invalid JSON arguments");
            };
            defer parsed.deinit();
            const server = getObjStr(parsed.value, "server") orelse return try self.gpa.dupe(u8, "Missing required parameter: server");
            const pname = getObjStr(parsed.value, "name") orelse return try self.gpa.dupe(u8, "Missing required parameter: name");
            var args_json_owned: ?[]u8 = null;
            defer if (args_json_owned) |a| self.gpa.free(a);
            if (parsed.value == .object) {
                if (parsed.value.object.get("arguments")) |av| {
                    if (av == .object) {
                        args_json_owned = try std.json.Stringify.valueAlloc(self.gpa, av, .{});
                    }
                }
            }
            return self.getPromptByServerName(server, pname, args_json_owned orelse "{}") catch |err|
                try std.fmt.allocPrint(self.gpa, "Failed to get MCP prompt {s}:{s}: {s}", .{ server, pname, @errorName(err) });
        }
        return null;
    }
};

fn getObjStr(val: std.json.Value, key: []const u8) ?[]const u8 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

const MCP_META_TOOL_DEFS = [_]types.ToolDef{
    .{
        .name = "mcp_list_resources",
        .description = "List resources exposed by connected MCP servers.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\",\"description\":\"Optional MCP server name filter\"}}}",
    },
    .{
        .name = "mcp_read_resource",
        .description = "Read an MCP resource by server name and URI.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\",\"description\":\"MCP server name\"},\"uri\":{\"type\":\"string\",\"description\":\"Resource URI\"}},\"required\":[\"server\",\"uri\"]}",
    },
    .{
        .name = "mcp_list_prompts",
        .description = "List prompt templates exposed by connected MCP servers.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\",\"description\":\"Optional MCP server name filter\"}}}",
    },
    .{
        .name = "mcp_get_prompt",
        .description = "Fetch and expand an MCP prompt template by server name and prompt name.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\",\"description\":\"MCP server name\"},\"name\":{\"type\":\"string\",\"description\":\"Prompt name\"},\"arguments\":{\"type\":\"object\",\"description\":\"Optional key-value string arguments for the prompt\"}},\"required\":[\"server\",\"name\"]}",
    },
};

test "McpManager end-to-end stdio tools, resources, and prompts" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const py_server =
        \\import json, sys
        \\for line in sys.stdin:
        \\    line = line.strip()
        \\    if not line:
        \\        continue
        \\    msg = json.loads(line)
        \\    mid = msg.get("id")
        \\    method = msg.get("method")
        \\    if mid is None:
        \\        continue
        \\    if method == "initialize":
        \\        assert msg["params"]["clientInfo"] == {"name": "badger", "version": sys.argv[1]}
        \\        res = {"protocolVersion": "2025-03-26", "capabilities": {"tools": {}, "resources": {}, "prompts": {}}, "serverInfo": {"name": "demo", "version": "0.1"}}
        \\    elif method == "tools/list":
        \\        res = {"tools": [{"name": "ping", "description": "Ping tool", "inputSchema": {"type": "object"}}]}
        \\    elif method == "tools/call":
        \\        res = {"content": [{"type": "text", "text": "pong"}]}
        \\    elif method == "resources/list":
        \\        res = {"resources": [{"uri": "demo://notes/welcome", "name": "Welcome Note", "description": "Greeting doc", "mimeType": "text/plain"}]}
        \\    elif method == "resources/read":
        \\        uri = msg.get("params", {}).get("uri", "")
        \\        res = {"contents": [{"uri": uri, "mimeType": "text/plain", "text": "Hello from " + uri}]}
        \\    elif method == "prompts/list":
        \\        res = {"prompts": [{"name": "summarize", "description": "Summarize a topic", "arguments": [{"name": "topic", "description": "Topic name", "required": True}]}]}
        \\    elif method == "prompts/get":
        \\        topic = msg.get("params", {}).get("arguments", {}).get("topic", "general")
        \\        res = {"messages": [{"role": "user", "content": {"type": "text", "text": "Please summarize: " + topic}}]}
        \\    else:
        \\        res = {}
        \\    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": mid, "result": res}) + "\n")
        \\    sys.stdout.flush()
    ;

    var mm = McpManager.init(gpa, io);
    defer mm.deinit();

    var args = try gpa.alloc([]u8, 3);
    args[0] = try gpa.dupe(u8, "-c");
    args[1] = try gpa.dupe(u8, py_server);
    args[2] = try gpa.dupe(u8, @import("build_options").version);

    try mm.addAndConnect(.{
        .name = try gpa.dupe(u8, "demo"),
        .source = try gpa.dupe(u8, "demo-plugin"),
        .transport = .stdio,
        .command = try gpa.dupe(u8, "python3"),
        .args = args,
    });

    try std.testing.expectEqual(@as(usize, 1), mm.servers.items.len);
    try std.testing.expectEqual(@as(usize, 1), mm.tools.items.len);
    try std.testing.expectEqual(@as(usize, 1), mm.resources.items.len);
    try std.testing.expectEqual(@as(usize, 1), mm.prompts.items.len);

    // Tool call
    const pong = (try mm.tryCallTool("mcp__demo__ping", "{}")).?;
    defer gpa.free(pong);
    try std.testing.expectEqualStrings("pong", pong);

    // Meta tools: list & read resources
    const res_list = (try mm.tryCallTool("mcp_list_resources", "{}")).?;
    defer gpa.free(res_list);
    try std.testing.expect(std.mem.indexOf(u8, res_list, "demo://notes/welcome") != null);

    const res_body = (try mm.tryCallTool("mcp_read_resource", "{\"server\":\"demo\",\"uri\":\"demo://notes/welcome\"}")).?;
    defer gpa.free(res_body);
    try std.testing.expectEqualStrings("Hello from demo://notes/welcome", res_body);

    // Meta tools: list & get prompts
    const pr_list = (try mm.tryCallTool("mcp_list_prompts", "{}")).?;
    defer gpa.free(pr_list);
    try std.testing.expect(std.mem.indexOf(u8, pr_list, "/mcp:demo:summarize") != null);

    const pr_body = (try mm.tryCallTool("mcp_get_prompt", "{\"server\":\"demo\",\"name\":\"summarize\",\"arguments\":{\"topic\":\"zig\"}}")).?;
    defer gpa.free(pr_body);
    try std.testing.expectEqualStrings("Please summarize: zig", pr_body);

    // Source removal cleans up tools, resources, and prompts
    mm.removeServersBySource("demo-plugin");
    try std.testing.expectEqual(@as(usize, 0), mm.servers.items.len);
    try std.testing.expectEqual(@as(usize, 0), mm.tools.items.len);
    try std.testing.expectEqual(@as(usize, 0), mm.resources.items.len);
    try std.testing.expectEqual(@as(usize, 0), mm.prompts.items.len);
}
