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
    oauth_authenticated: bool = false,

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

/// Owned HTTP failure metadata. Header values are for authorization discovery, not display.
pub const HttpFailure = struct {
    status: std.http.Status,
    redirected: bool = false,
    www_authenticate: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *HttpFailure, gpa: std.mem.Allocator) void {
        for (self.www_authenticate.items) |value| gpa.free(value);
        self.www_authenticate.deinit(gpa);
    }
};

const RpcResult = std.json.Parsed(std.json.Value);
const requested_protocol_version = "2025-03-26";
const supported_protocol_versions = [_][]const u8{ requested_protocol_version, "2025-06-18", "2025-11-25", "2024-11-05" };
pub const ToolResult = struct {
    output: []u8,
    is_error: bool = false,
};

const ServerCapabilities = struct {
    tools: bool,
    resources: bool,
    prompts: bool,
};

pub const McpServer = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: ServerConfig,
    next_id: u64 = 1,
    child: ?std.process.Child = null,
    session_id: ?[]u8 = null,
    protocol_version: ?[]const u8 = null,
    // Set only during the connection handshake when a caller wants HTTP diagnostics.
    connect_http_failure: ?*?HttpFailure = null,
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

    fn connect(self: *McpServer) !ServerCapabilities {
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

        const init_params = "{\"protocolVersion\":\"" ++ requested_protocol_version ++ "\",\"capabilities\":{},\"clientInfo\":{\"name\":\"badger\",\"version\":\"" ++ version ++ "\"}}";
        const init_resp = try self.rpcRequest("initialize", init_params);
        defer init_resp.deinit();

        const result = init_resp.value.object;
        // Require HTTP negotiation metadata. Older local stdio integrations can omit it.
        if (self.config.transport == .http) {
            const negotiated = getObjStr(init_resp.value, "protocolVersion") orelse return error.InvalidMcpInitializeResult;
            self.protocol_version = for (supported_protocol_versions) |supported| {
                if (std.mem.eql(u8, negotiated, supported)) break supported;
            } else return error.UnsupportedMcpProtocolVersion;
            const server_info = result.get("serverInfo") orelse return error.InvalidMcpInitializeResult;
            if (getObjStr(server_info, "name") == null or getObjStr(server_info, "version") == null)
                return error.InvalidMcpInitializeResult;
        }
        const capabilities = result.get("capabilities") orelse return error.InvalidMcpInitializeResult;
        if (capabilities != .object) return error.InvalidMcpInitializeResult;
        const supported: ServerCapabilities = .{
            .tools = try hasCapability(capabilities.object, "tools"),
            .resources = try hasCapability(capabilities.object, "resources"),
            .prompts = try hasCapability(capabilities.object, "prompts"),
        };

        try self.rpcNotify("notifications/initialized", "{}");
        return supported;
    }

    fn hasCapability(capabilities: std.json.ObjectMap, name: []const u8) !bool {
        const value = capabilities.get(name) orelse return false;
        if (value != .object) return error.InvalidMcpInitializeResult;
        return true;
    }

    pub fn listTools(self: *McpServer, server_index: usize, out: *std.ArrayList(DiscoveredTool)) !void {
        const response = try self.rpcRequest("tools/list", "{}");
        defer response.deinit();
        const tools_val = response.value.object.get("tools") orelse return error.InvalidMcpListResult;
        if (tools_val != .array) return error.InvalidMcpListResult;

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

    fn callTool(self: *McpServer, remote_name: []const u8, arguments_json: []const u8) !ToolResult {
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

        const response = try self.rpcResponse("tools/call", aw.written());
        defer response.deinit();
        if (response.value.object.get("error")) |rpc_error| {
            return .{ .output = try self.formatToolRpcError(rpc_error), .is_error = true };
        }
        const result_v = response.value.object.get("result").?;
        const error_flag = result_v.object.get("isError");
        const is_error = if (error_flag) |flag| flag == .bool and flag.bool else false;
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
                    if (out.items.len > 0) return .{ .output = try out.toOwnedSlice(self.gpa), .is_error = is_error };
                }
            }
        }
        return .{ .output = try std.json.Stringify.valueAlloc(self.gpa, result_v, .{}), .is_error = is_error };
    }

    fn formatToolRpcError(self: *McpServer, rpc_error: std.json.Value) ![]u8 {
        const code = rpc_error.object.get("code").?.integer;
        var message = try @import("output.zig").sanitizeTerminalText(self.gpa, getObjStr(rpc_error, "message").?);
        defer self.gpa.free(message);

        // Never forward error.data. Also redact known secrets if the server echoes them.
        if (self.config.auth_header) |header| {
            const auth = std.mem.trim(u8, header, " \t");
            try self.redactToolMessage(&message, auth);
            if (std.mem.indexOfAny(u8, auth, " \t")) |end| {
                try self.redactToolMessage(&message, std.mem.trimStart(u8, auth[end..], " \t"));
            }
        }
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.session_id) |sid| try self.redactToolMessage(&message, sid);
        }
        return std.fmt.allocPrint(self.gpa, "MCP tool call failed: JSON-RPC {d}: {s}", .{ code, message });
    }

    fn redactToolMessage(self: *McpServer, message: *[]u8, secret: []const u8) !void {
        if (secret.len == 0 or std.mem.indexOf(u8, message.*, secret) == null) return;
        const redacted = try std.mem.replaceOwned(u8, self.gpa, message.*, secret, "[redacted]");
        self.gpa.free(message.*);
        message.* = redacted;
    }

    pub fn listResources(self: *McpServer, server_index: usize, out: *std.ArrayList(DiscoveredResource)) !void {
        const initial_len = out.items.len;
        errdefer while (out.items.len > initial_len) {
            var resource = out.pop().?;
            resource.deinit(self.gpa);
        };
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

            const response = try self.rpcRequest("resources/list", params_json);
            defer response.deinit();
            const result_v = response.value;
            const res_v = result_v.object.get("resources") orelse return error.InvalidMcpListResult;
            if (res_v != .array) return error.InvalidMcpListResult;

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

        const response = try self.rpcRequest("resources/read", aw.written());
        defer response.deinit();
        const result_v = response.value;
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
        const initial_len = out.items.len;
        errdefer while (out.items.len > initial_len) {
            var prompt = out.pop().?;
            prompt.deinit(self.gpa);
        };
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

            const response = try self.rpcRequest("prompts/list", params_json);
            defer response.deinit();
            const result_v = response.value;
            const prompts_v = result_v.object.get("prompts") orelse return error.InvalidMcpListResult;
            if (prompts_v != .array) return error.InvalidMcpListResult;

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
                errdefer {
                    for (owned_args) |*arg| arg.deinit(self.gpa);
                    self.gpa.free(owned_args);
                }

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

        const response = try self.rpcRequest("prompts/get", aw.written());
        defer response.deinit();
        const result_v = response.value;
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
            .http => _ = try self.sendHttpJsonRpc(body, null),
        }
    }

    fn rpcRequest(self: *McpServer, method: []const u8, params_raw: []const u8) !RpcResult {
        var response = try self.rpcResponse(method, params_raw);
        errdefer response.deinit();
        response.value = response.value.object.get("result") orelse return error.McpRpcError;
        return response;
    }

    fn rpcResponse(self: *McpServer, method: []const u8, params_raw: []const u8) !RpcResult {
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

        const response = switch (self.config.transport) {
            .stdio => try self.sendStdioJsonRpc(body, id),
            .http => (try self.sendHttpJsonRpc(body, id)).?,
        };
        errdefer response.deinit();

        if (!std.mem.eql(u8, getObjStr(response.value, "jsonrpc") orelse "", "2.0"))
            return error.InvalidMcpRpcResponse;
        const result = response.value.object.get("result");
        if (response.value.object.get("error")) |rpc_error| {
            if (result != null or rpc_error != .object) return error.InvalidMcpRpcResponse;
            const code = rpc_error.object.get("code") orelse return error.InvalidMcpRpcResponse;
            if (code != .integer or getObjStr(rpc_error, "message") == null) return error.InvalidMcpRpcResponse;
        } else if (result == null or result.? != .object) return error.InvalidMcpRpcResponse;
        return response;
    }

    fn matchesRpcResponse(value: std.json.Value, expected_id: u64) bool {
        if (value != .object or value.object.contains("method")) return false;
        const id = value.object.get("id") orelse return false;
        return id == .integer and id.integer >= 0 and @as(u64, @intCast(id.integer)) == expected_id;
    }

    fn sendStdioJsonRpc(self: *McpServer, body: []const u8, expected_id: u64) !RpcResult {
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

            const parsed = self.parseRpc(line.items) catch |err| switch (err) {
                error.InvalidMcpRpcResponse => continue,
                else => return err,
            };
            if (matchesRpcResponse(parsed.value, expected_id)) return parsed;
            parsed.deinit();
        }
        return error.McpTimeout;
    }

    fn parseRpc(self: *McpServer, data: []const u8) !RpcResult {
        return std.json.parseFromSlice(std.json.Value, self.gpa, data, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidMcpRpcResponse,
        };
    }

    fn readSseResponse(self: *McpServer, reader: *Io.Reader, expected_id: u64) !RpcResult {
        var line_buf: Io.Writer.Allocating = .init(self.gpa);
        defer line_buf.deinit();
        var event: Io.Writer.Allocating = .init(self.gpa);
        defer event.deinit();

        while (true) {
            line_buf.clearRetainingCapacity();
            _ = reader.streamDelimiter(&line_buf.writer, '\n') catch |err| switch (err) {
                error.EndOfStream => return error.InvalidMcpRpcResponse,
                else => return err,
            };
            reader.toss(1);
            const line = std.mem.trimEnd(u8, line_buf.written(), "\r");
            if (line.len == 0) {
                if (event.written().len == 0) continue;
                defer event.clearRetainingCapacity();
                const parsed = self.parseRpc(event.written()) catch |err| switch (err) {
                    error.InvalidMcpRpcResponse => continue,
                    else => return err,
                };
                if (matchesRpcResponse(parsed.value, expected_id)) return parsed;
                parsed.deinit();
            } else if (std.mem.startsWith(u8, line, "data:")) {
                const data = line["data:".len..];
                try event.writer.writeAll(if (std.mem.startsWith(u8, data, " ")) data[1..] else data);
                try event.writer.writeByte('\n');
            }
        }
    }

    fn sendHttpJsonRpc(self: *McpServer, body: []const u8, expected_id: ?u64) !?RpcResult {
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
        if (self.protocol_version) |protocol_version| {
            try headers.append(self.gpa, .{ .name = "mcp-protocol-version", .value = protocol_version });
        }

        const has_credentials = self.config.auth_header != null or
            self.session_id != null or
            uri.user != null or
            uri.password != null;
        const redirects: std.http.Client.Request.RedirectBehavior = if (has_credentials) .unhandled else .init(3);
        var req = try client.request(.POST, uri, .{
            .headers = .{
                .authorization = if (self.config.auth_header != null) .omit else .default,
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = headers.items,
            // Return redirects as status errors instead of replaying credentials at another URL.
            .redirect_behavior = redirects,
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

        const status = response.head.status;
        if (status.class() != .success) {
            // Start (but do not drain) the body so request teardown closes the connection.
            defer _ = response.reader(&.{});
            var failure: HttpFailure = .{ .status = status, .redirected = req.redirect_behavior != redirects };
            errdefer failure.deinit(self.gpa);
            var challenged = status == .unauthorized;
            var it = response.head.iterateHeaders();
            while (it.next()) |header| {
                if (!std.ascii.eqlIgnoreCase(header.name, "www-authenticate")) continue;
                challenged = true;
                if (self.connect_http_failure != null) {
                    const value = try self.gpa.dupe(u8, header.value);
                    errdefer self.gpa.free(value);
                    try failure.www_authenticate.append(self.gpa, value);
                }
            }
            if (self.connect_http_failure) |out| {
                if (out.*) |*prev| prev.deinit(self.gpa);
                out.* = failure;
                failure.www_authenticate = .empty;
            }
            if (challenged) return error.McpAuthorizationRequired;
            return error.McpHttpRequestFailed;
        }

        // Response header slices are invalidated when the body reader is created.
        const content_type = response.head.content_type orelse "";
        const media_type = content_type[0 .. std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len];
        const is_sse = std.ascii.eqlIgnoreCase(std.mem.trim(u8, media_type, " \t"), "text/event-stream");
        var it = response.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                const sid = try self.gpa.dupe(u8, h.value);
                if (self.session_id) |old| self.gpa.free(old);
                self.session_id = sid;
            }
        }

        var transfer_buf: [4096]u8 = undefined;
        const reader = response.reader(&transfer_buf);
        // A successful notification need not have a body (normally HTTP 202).
        const id = expected_id orelse return null;
        if (status == .no_content) return error.InvalidMcpRpcResponse;
        if (is_sse) return try self.readSseResponse(reader, id);

        const raw = try reader.allocRemaining(self.gpa, .unlimited);
        defer self.gpa.free(raw);
        const parsed = try self.parseRpc(raw);
        errdefer parsed.deinit();
        if (!matchesRpcResponse(parsed.value, id)) return error.InvalidMcpRpcResponse;
        return parsed;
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

    /// Keep the previous connection until its replacement has completed discovery.
    pub fn keepNewestServerByName(self: *McpManager, name: []const u8) void {
        var idx = self.servers.items.len;
        var found = false;
        while (idx > 0) {
            idx -= 1;
            if (!std.mem.eql(u8, self.servers.items[idx].config.name, name)) continue;
            if (found) self.removeServerAt(idx);
            found = true;
        }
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
        return self.addAndConnectWithHttpFailure(config, null);
    }

    /// Like addAndConnect. If supplied, http_failure must point to null on entry.
    /// The caller owns any HTTP failure metadata set before returning an error.
    pub fn addAndConnectWithHttpFailure(self: *McpManager, config: ServerConfig, http_failure: ?*?HttpFailure) !void {
        if (http_failure) |out| std.debug.assert(out.* == null);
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
        srv.connect_http_failure = http_failure;
        defer srv.connect_http_failure = null;
        const capabilities = try srv.connect();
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
        if (capabilities.tools) try srv.listTools(idx, &self.tools);
        if (capabilities.resources) srv.listResources(idx, &self.resources) catch |err|
            try self.warnOptionalDiscoveryFailure("resources/list", err, http_failure);
        if (capabilities.prompts) srv.listPrompts(idx, &self.prompts) catch |err|
            try self.warnOptionalDiscoveryFailure("prompts/list", err, http_failure);
    }

    fn warnOptionalDiscoveryFailure(self: *McpManager, method: []const u8, err: anyerror, http_failure: ?*?HttpFailure) !void {
        switch (err) {
            error.OutOfMemory, error.Canceled, error.McpAuthorizationRequired => return err,
            else => {},
        }
        if (http_failure) |out| {
            if (out.*) |*details| {
                std.debug.print("[mcp] {s} unavailable: {s} (HTTP {d})\n", .{ method, @errorName(err), @backingInt(details.status) });
                details.deinit(self.gpa);
                out.* = null;
                return;
            }
        }
        std.debug.print("[mcp] {s} unavailable: {s}\n", .{ method, @errorName(err) });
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

    pub fn tryCallTool(self: *McpManager, exposed_name: []const u8, arguments_json: []const u8) !?ToolResult {
        if (try self.tryCallMetaTool(exposed_name, arguments_json)) |meta_out| {
            return .{ .output = meta_out };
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

test "failed HTTP connection returns owned authentication challenges" {
    const Fixture = struct {
        fn serve(listener: *Io.net.Server, io: Io) !void {
            const stream = try listener.accept(io);
            defer stream.close(io);
            var read_buf: [4096]u8 = undefined;
            var write_buf: [4096]u8 = undefined;
            var input = stream.reader(io, &read_buf);
            var output = stream.writer(io, &write_buf);
            var http = std.http.Server.init(&input.interface, &output.interface);
            var request = try http.receiveHead();
            try request.respond("", .{
                .status = .unauthorized,
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "WWW-Authenticate", .value = "Basic realm=\"fixture\"" },
                    .{ .name = "www-authenticate", .value = "Bearer resource_metadata=\"http://127.0.0.1/metadata\"" },
                },
            });
        }
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try bind.listen(io, .{});
    defer listener.deinit(io);
    var fixture = try io.concurrent(Fixture.serve, .{ &listener, io });
    defer fixture.cancel(io) catch {};

    var manager = McpManager.init(gpa, io);
    defer manager.deinit();
    var failure: ?HttpFailure = null;
    defer if (failure) |*details| details.deinit(gpa);
    try std.testing.expectError(error.McpAuthorizationRequired, manager.addAndConnectWithHttpFailure(.{
        .name = try gpa.dupe(u8, "fixture"),
        .transport = .http,
        .url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/mcp", .{listener.socket.address.getPort()}),
    }, &failure));
    try fixture.await(io);

    try std.testing.expectEqual(@as(usize, 0), manager.servers.items.len);
    const details = failure orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(std.http.Status.unauthorized, details.status);
    try std.testing.expectEqual(@as(usize, 2), details.www_authenticate.items.len);
    try std.testing.expectEqualStrings("Basic realm=\"fixture\"", details.www_authenticate.items[0]);
    try std.testing.expectEqualStrings("Bearer resource_metadata=\"http://127.0.0.1/metadata\"", details.www_authenticate.items[1]);
}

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
    const tool_result = (try mm.tryCallTool("mcp__demo__ping", "{}")).?;
    const pong = tool_result.output;
    try std.testing.expect(!tool_result.is_error);
    defer gpa.free(pong);
    try std.testing.expectEqualStrings("pong", pong);

    // Meta tools: list & read resources
    const res_list = (try mm.tryCallTool("mcp_list_resources", "{}")).?.output;
    defer gpa.free(res_list);
    try std.testing.expect(std.mem.indexOf(u8, res_list, "demo://notes/welcome") != null);

    const res_body = (try mm.tryCallTool("mcp_read_resource", "{\"server\":\"demo\",\"uri\":\"demo://notes/welcome\"}")).?.output;
    defer gpa.free(res_body);
    try std.testing.expectEqualStrings("Hello from demo://notes/welcome", res_body);

    // Meta tools: list & get prompts
    const pr_list = (try mm.tryCallTool("mcp_list_prompts", "{}")).?.output;
    defer gpa.free(pr_list);
    try std.testing.expect(std.mem.indexOf(u8, pr_list, "/mcp:demo:summarize") != null);

    const pr_body = (try mm.tryCallTool("mcp_get_prompt", "{\"server\":\"demo\",\"name\":\"summarize\",\"arguments\":{\"topic\":\"zig\"}}")).?.output;
    defer gpa.free(pr_body);
    try std.testing.expectEqualStrings("Please summarize: zig", pr_body);

    // Source removal cleans up tools, resources, and prompts
    mm.removeServersBySource("demo-plugin");
    try std.testing.expectEqual(@as(usize, 0), mm.servers.items.len);
    try std.testing.expectEqual(@as(usize, 0), mm.tools.items.len);
    try std.testing.expectEqual(@as(usize, 0), mm.resources.items.len);
    try std.testing.expectEqual(@as(usize, 0), mm.prompts.items.len);
}
