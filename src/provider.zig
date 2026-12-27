const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");

pub const StreamCallbacks = struct {
    ctx: ?*anyopaque = null,
    on_text_delta: ?*const fn (ctx: ?*anyopaque, chunk: []const u8) void = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    error_detail: ?*?[]u8 = null,
};

pub fn formatHttpErrorDetail(gpa: std.mem.Allocator, status: std.http.Status, err_body: []const u8) ![]u8 {
    const code = @intFromEnum(status);
    const phrase = status.phrase() orelse "";
    const trimmed = std.mem.trim(u8, err_body, " \t\r\n");

    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    if (phrase.len > 0) {
        try aw.writer.print("HTTP {d} ({s})", .{ code, phrase });
    } else {
        try aw.writer.print("HTTP {d}", .{code});
    }

    if (trimmed.len == 0) return aw.toOwnedSlice();

    if (std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{})) |parsed| {
        defer parsed.deinit();
        if (parsed.value == .object) {
            const root = parsed.value.object;
            if (root.get("error")) |err_val| {
                switch (err_val) {
                    .string => |s| {
                        if (s.len > 0) {
                            try aw.writer.print(": {s}", .{s});
                            return aw.toOwnedSlice();
                        }
                    },
                    .object => |eo| {
                        const msg = if (eo.get("message")) |m| (if (m == .string) m.string else null) else null;
                        const err_type = if (eo.get("type")) |t| (if (t == .string) t.string else null) else null;
                        const err_code = if (eo.get("code")) |c| switch (c) {
                            .string => |s| s,
                            else => null,
                        } else null;
                        const raw_meta = if (eo.get("metadata")) |md_val| blk: {
                            if (md_val == .object) {
                                if (md_val.object.get("raw")) |r| {
                                    if (r == .string and r.string.len > 0) break :blk r.string;
                                }
                            }
                            break :blk null;
                        } else null;

                        if (msg) |m| {
                            try aw.writer.print(": {s}", .{m});
                            if (err_code) |c| {
                                try aw.writer.print(" [{s}]", .{c});
                            } else if (err_type) |t| {
                                try aw.writer.print(" [{s}]", .{t});
                            }
                            if (raw_meta) |raw| {
                                const cap = @min(raw.len, 300);
                                try aw.writer.print(" — {s}", .{raw[0..cap]});
                            }
                            return aw.toOwnedSlice();
                        }
                    },
                    else => {},
                }
            }
            if (root.get("message")) |m| {
                if (m == .string and m.string.len > 0) {
                    try aw.writer.print(": {s}", .{m.string});
                    return aw.toOwnedSlice();
                }
            }
            if (root.get("detail")) |d| {
                if (d == .string and d.string.len > 0) {
                    try aw.writer.print(": {s}", .{d.string});
                    return aw.toOwnedSlice();
                }
            }
        }
    } else |_| {}

    const preview = if (trimmed.len > 600) trimmed[0..600] else trimmed;
    try aw.writer.print(": {s}", .{preview});
    return aw.toOwnedSlice();
}

pub const CompletionResult = struct {
    content: []u8,
    tool_calls: []types.ToolCall,
    usage: types.Usage,
    finish_reason: []u8,

    pub fn deinit(self: *CompletionResult, gpa: std.mem.Allocator) void {
        gpa.free(self.content);
        for (self.tool_calls) |*tc| tc.deinit(gpa);
        if (self.tool_calls.len > 0) gpa.free(self.tool_calls);
        gpa.free(self.finish_reason);
    }
};

const ToolCallBuilder = struct {
    index: usize,
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,

    fn deinit(self: *ToolCallBuilder, gpa: std.mem.Allocator) void {
        self.id.deinit(gpa);
        self.name.deinit(gpa);
        self.arguments.deinit(gpa);
    }
};

pub const SseAccumulator = struct {
    gpa: std.mem.Allocator,
    content: std.ArrayList(u8) = .empty,
    tool_builders: std.ArrayList(ToolCallBuilder) = .empty,
    usage: types.Usage = .{},
    finish_reason: std.ArrayList(u8) = .empty,
    callbacks: StreamCallbacks = .{},
    done: bool = false,

    pub fn init(gpa: std.mem.Allocator, callbacks: StreamCallbacks) SseAccumulator {
        return .{
            .gpa = gpa,
            .callbacks = callbacks,
        };
    }

    pub fn deinit(self: *SseAccumulator) void {
        self.content.deinit(self.gpa);
        for (self.tool_builders.items) |*tb| tb.deinit(self.gpa);
        self.tool_builders.deinit(self.gpa);
        self.finish_reason.deinit(self.gpa);
    }

    pub fn feedLine(self: *SseAccumulator, raw_line: []const u8) !void {
        const line = std.mem.trimEnd(u8, raw_line, "\r\n");
        if (line.len == 0) return;
        if (line[0] == ':') return; // SSE comment / keepalive (OpenRouter sends `: OPENROUTER PROCESSING`)

        const prefix = "data:";
        if (!std.mem.startsWith(u8, line, prefix)) return;
        const payload = std.mem.trim(u8, line[prefix.len..], " \t");
        if (payload.len == 0) return;
        if (std.mem.eql(u8, payload, "[DONE]")) {
            self.done = true;
            return;
        }

        try self.applyChunkJson(payload);
    }

    pub fn applyChunkJson(self: *SseAccumulator, payload: []const u8) !void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, payload, .{}) catch return;
        defer parsed.deinit();

        if (parsed.value != .object) return;
        const root = parsed.value.object;

        if (root.get("usage")) |u_val| {
            if (u_val == .object) {
                const u_obj = u_val.object;
                if (u_obj.get("prompt_tokens")) |v| {
                    if (v == .integer and v.integer >= 0) self.usage.prompt_tokens = @intCast(v.integer);
                }
                if (u_obj.get("completion_tokens")) |v| {
                    if (v == .integer and v.integer >= 0) self.usage.completion_tokens = @intCast(v.integer);
                }
                if (u_obj.get("total_tokens")) |v| {
                    if (v == .integer and v.integer >= 0) self.usage.total_tokens = @intCast(v.integer);
                }
            }
        }

        const choices_val = root.get("choices") orelse return;
        if (choices_val != .array or choices_val.array.items.len == 0) return;
        const choice0 = choices_val.array.items[0];
        if (choice0 != .object) return;

        if (choice0.object.get("finish_reason")) |fr| {
            if (fr == .string and fr.string.len > 0) {
                self.finish_reason.clearRetainingCapacity();
                try self.finish_reason.appendSlice(self.gpa, fr.string);
            }
        }

        // Handle both streaming `delta` and non-streaming `message`
        const delta_val = choice0.object.get("delta") orelse choice0.object.get("message") orelse return;
        if (delta_val != .object) return;
        const delta = delta_val.object;

        if (delta.get("content")) |c_val| {
            if (c_val == .string and c_val.string.len > 0) {
                try self.content.appendSlice(self.gpa, c_val.string);
                if (self.callbacks.on_text_delta) |cb| {
                    cb(self.callbacks.ctx, c_val.string);
                }
            }
        }

        if (delta.get("tool_calls")) |tc_val| {
            if (tc_val == .array) {
                for (tc_val.array.items, 0..) |item, pos| {
                    if (item != .object) continue;
                    const obj = item.object;
                    const idx: usize = blk: {
                        if (obj.get("index")) |iv| {
                            if (iv == .integer and iv.integer >= 0) break :blk @intCast(iv.integer);
                        }
                        break :blk pos;
                    };

                    const builder = try self.getOrCreateToolBuilder(idx);

                    if (obj.get("id")) |id_v| {
                        if (id_v == .string and id_v.string.len > 0) {
                            builder.id.clearRetainingCapacity();
                            try builder.id.appendSlice(self.gpa, id_v.string);
                        }
                    }

                    if (obj.get("function")) |fn_v| {
                        if (fn_v == .object) {
                            if (fn_v.object.get("name")) |n_v| {
                                if (n_v == .string and n_v.string.len > 0) {
                                    try builder.name.appendSlice(self.gpa, n_v.string);
                                }
                            }
                            if (fn_v.object.get("arguments")) |a_v| {
                                if (a_v == .string and a_v.string.len > 0) {
                                    try builder.arguments.appendSlice(self.gpa, a_v.string);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    fn getOrCreateToolBuilder(self: *SseAccumulator, idx: usize) !*ToolCallBuilder {
        for (self.tool_builders.items) |*tb| {
            if (tb.index == idx) return tb;
        }
        try self.tool_builders.append(self.gpa, .{ .index = idx });
        return &self.tool_builders.items[self.tool_builders.items.len - 1];
    }

    pub fn finalize(self: *SseAccumulator) !CompletionResult {
        const content = try self.content.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(content);

        const finish_reason = try self.finish_reason.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(finish_reason);

        var tcs = try self.gpa.alloc(types.ToolCall, self.tool_builders.items.len);
        var built: usize = 0;
        errdefer {
            for (tcs[0..built]) |*tc| tc.deinit(self.gpa);
            self.gpa.free(tcs);
        }

        for (self.tool_builders.items, 0..) |*tb, i| {
            const id = if (tb.id.items.len > 0)
                try tb.id.toOwnedSlice(self.gpa)
            else
                try std.fmt.allocPrint(self.gpa, "call_{d}", .{i});
            errdefer self.gpa.free(id);

            const name = try tb.name.toOwnedSlice(self.gpa);
            errdefer self.gpa.free(name);

            const arguments = if (tb.arguments.items.len > 0)
                try tb.arguments.toOwnedSlice(self.gpa)
            else
                try self.gpa.dupe(u8, "{}");

            tcs[i] = .{ .id = id, .name = name, .arguments = arguments };
            built += 1;
        }

        return .{
            .content = content,
            .tool_calls = tcs,
            .usage = self.usage,
            .finish_reason = finish_reason,
        };
    }
};

pub fn usesMaxCompletionTokens(config: types.ProviderConfig) bool {
    if (config.preset == .azure_foundry or
        config.preset == .openai or
        std.mem.indexOf(u8, config.base_url, ".azure.com") != null)
    {
        return true;
    }
    const base_name = if (std.mem.lastIndexOfScalar(u8, config.model, '/')) |idx|
        config.model[idx + 1 ..]
    else
        config.model;
    return std.ascii.startsWithIgnoreCase(base_name, "o1") or
        std.ascii.startsWithIgnoreCase(base_name, "o3") or
        std.ascii.startsWithIgnoreCase(base_name, "o4") or
        std.ascii.startsWithIgnoreCase(base_name, "gpt-5");
}

pub fn buildRequestBody(
    gpa: std.mem.Allocator,
    config: types.ProviderConfig,
    messages: []const types.Message,
    tools: []const types.ToolDef,
) ![]u8 {
    return buildRequestBodyWithTokenParam(gpa, config, messages, tools, usesMaxCompletionTokens(config));
}

fn buildRequestBodyWithTokenParam(
    gpa: std.mem.Allocator,
    config: types.ProviderConfig,
    messages: []const types.Message,
    tools: []const types.ToolDef,
    use_max_completion_tokens: bool,
) ![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };

    try jw.beginObject();
    try jw.objectField("model");
    try jw.write(config.model);
    try jw.objectField("stream");
    try jw.write(true);
    try jw.objectField(if (use_max_completion_tokens) "max_completion_tokens" else "max_tokens");
    try jw.write(config.max_tokens);

    // Ask OpenAI-compatible servers for usage stats in the final stream chunk
    try jw.objectField("stream_options");
    try jw.beginObject();
    try jw.objectField("include_usage");
    try jw.write(true);
    try jw.endObject();

    try jw.objectField("messages");
    try jw.beginArray();
    for (messages) |msg| {
        try jw.beginObject();
        try jw.objectField("role");
        try jw.write(msg.role.asString());

        if (msg.images.len > 0) {
            try jw.objectField("content");
            try jw.beginArray();
            if (msg.content) |c| {
                if (c.len > 0) {
                    try jw.beginObject();
                    try jw.objectField("type");
                    try jw.write("text");
                    try jw.objectField("text");
                    try jw.write(c);
                    try jw.endObject();
                }
            }
            for (msg.images) |img| {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("image_url");
                try jw.objectField("image_url");
                try jw.beginObject();
                try jw.objectField("url");
                try jw.write(img.data_url);
                try jw.endObject();
                try jw.endObject();
            }
            try jw.endArray();
        } else if (msg.content) |c| {
            try jw.objectField("content");
            try jw.write(c);
        } else if (msg.tool_calls.len > 0) {
            try jw.objectField("content");
            try jw.write(null);
        } else {
            try jw.objectField("content");
            try jw.write("");
        }

        if (msg.tool_call_id) |tid| {
            try jw.objectField("tool_call_id");
            try jw.write(tid);
        }
        if (msg.tool_name) |tn| {
            try jw.objectField("name");
            try jw.write(tn);
        }

        if (msg.tool_calls.len > 0) {
            try jw.objectField("tool_calls");
            try jw.beginArray();
            for (msg.tool_calls) |tc| {
                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(tc.id);
                try jw.objectField("type");
                try jw.write("function");
                try jw.objectField("function");
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(tc.name);
                try jw.objectField("arguments");
                try jw.write(tc.arguments);
                try jw.endObject();
                try jw.endObject();
            }
            try jw.endArray();
        }
        try jw.endObject();
    }
    try jw.endArray();

    if (tools.len > 0) {
        // GPT-6 defaults to a non-none reasoning effort on Chat Completions,
        // where that combination is incompatible with function tools.
        const base_name = if (std.mem.lastIndexOfScalar(u8, config.model, '/')) |idx|
            config.model[idx + 1 ..]
        else
            config.model;
        if (std.ascii.startsWithIgnoreCase(base_name, "gpt-6")) {
            try jw.objectField("reasoning_effort");
            try jw.write("none");
        }

        try jw.objectField("tools");
        try jw.beginArray();
        for (tools) |tool| {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("function");
            try jw.objectField("function");
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(tool.name);
            try jw.objectField("description");
            try jw.write(tool.description);
            try jw.objectField("parameters");
            try jw.beginWriteRaw();
            try aw.writer.writeAll(tool.parameters_json);
            jw.endWriteRaw();
            try jw.endObject();
            try jw.endObject();
        }
        try jw.endArray();
    }

    try jw.endObject();
    return aw.toOwnedSlice();
}

pub fn chatCompletionsUrl(gpa: std.mem.Allocator, config: types.ProviderConfig) ![]u8 {
    if (std.mem.indexOf(u8, config.base_url, "/chat/completions") != null) {
        return gpa.dupe(u8, config.base_url);
    }

    const is_azure = config.preset == .azure_foundry or
        std.mem.indexOf(u8, config.base_url, ".azure.com") != null;

    if (is_azure) {
        const q_idx = std.mem.indexOfScalar(u8, config.base_url, '?');
        const base_part = std.mem.trimEnd(u8, if (q_idx) |i| config.base_url[0..i] else config.base_url, "/");
        const query_part: ?[]const u8 = if (q_idx) |i| config.base_url[i + 1 ..] else null;

        if (std.mem.indexOf(u8, base_part, "/openai/deployments/") != null) {
            if (query_part) |q| {
                return std.fmt.allocPrint(gpa, "{s}/chat/completions?{s}", .{ base_part, q });
            }
            const ver = config.api_version orelse "2024-10-21";
            return std.fmt.allocPrint(gpa, "{s}/chat/completions?api-version={s}", .{ base_part, ver });
        }

        if (std.mem.endsWith(u8, base_part, "/openai/v1") or std.mem.endsWith(u8, base_part, "/models")) {
            if (query_part) |q| {
                return std.fmt.allocPrint(gpa, "{s}/chat/completions?{s}", .{ base_part, q });
            }
            return std.fmt.allocPrint(gpa, "{s}/chat/completions", .{base_part});
        }

        if (config.api_version) |ver| {
            return std.fmt.allocPrint(gpa, "{s}/openai/deployments/{s}/chat/completions?api-version={s}", .{ base_part, config.model, ver });
        }

        // Modern Azure AI Foundry OpenAI v1 route (deployment name passed in request body `model`)
        return std.fmt.allocPrint(gpa, "{s}/openai/v1/chat/completions", .{base_part});
    }

    const trimmed = std.mem.trimEnd(u8, config.base_url, "/");
    return std.fmt.allocPrint(gpa, "{s}/chat/completions", .{trimmed});
}

pub fn streamCompletion(
    gpa: std.mem.Allocator,
    io: Io,
    config: types.ProviderConfig,
    messages: []const types.Message,
    tools: []const types.ToolDef,
    callbacks: StreamCallbacks,
) !CompletionResult {
    const initial_mct = usesMaxCompletionTokens(config);
    return streamCompletionWithTokenParam(gpa, io, config, messages, tools, callbacks, initial_mct, true);
}

fn streamCompletionWithTokenParam(
    gpa: std.mem.Allocator,
    io: Io,
    config: types.ProviderConfig,
    messages: []const types.Message,
    tools: []const types.ToolDef,
    callbacks: StreamCallbacks,
    use_max_completion_tokens: bool,
    allow_param_retry: bool,
) !CompletionResult {
    const url = try chatCompletionsUrl(gpa, config);
    defer gpa.free(url);

    const payload = try buildRequestBodyWithTokenParam(gpa, config, messages, tools, use_max_completion_tokens);
    defer gpa.free(payload);

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse(url);

    var extra_headers: std.ArrayList(std.http.Header) = .empty;
    defer extra_headers.deinit(gpa);

    var auth_header: ?[]u8 = null;
    defer if (auth_header) |a| gpa.free(a);

    const is_azure = config.preset == .azure_foundry or
        std.mem.indexOf(u8, config.base_url, ".azure.com") != null;
    const is_opencode_go = config.preset == .opencode_go or
        std.mem.indexOf(u8, config.base_url, "opencode.ai") != null;

    if (config.api_key.len > 0) {
        if (is_azure) {
            try extra_headers.append(gpa, .{ .name = "api-key", .value = config.api_key });
        } else {
            auth_header = try std.fmt.allocPrint(gpa, "Bearer {s}", .{config.api_key});
            try extra_headers.append(gpa, .{ .name = "authorization", .value = auth_header.? });
        }
    }
    try extra_headers.append(gpa, .{ .name = "accept", .value = "text/event-stream" });

    if (config.preset == .openrouter or std.mem.indexOf(u8, config.base_url, "openrouter.ai") != null) {
        try extra_headers.append(gpa, .{ .name = "http-referer", .value = "https://github.com/thetombrider/badger" });
        try extra_headers.append(gpa, .{ .name = "x-title", .value = "badger" });
    }

    var opencode_ses: ?[]u8 = null;
    defer if (opencode_ses) |s| gpa.free(s);
    if (is_opencode_go) {
        const sid = config.session_id orelse "badger";
        opencode_ses = if (std.mem.startsWith(u8, sid, "ses_"))
            try gpa.dupe(u8, sid)
        else
            try std.fmt.allocPrint(gpa, "ses_{s}", .{sid});
        try extra_headers.append(gpa, .{ .name = "x-opencode-session", .value = opencode_ses.? });
        try extra_headers.append(gpa, .{ .name = "user-agent", .value = "badger/0.1.0" });
    }

    for (config.extra_headers) |h| {
        try extra_headers.append(gpa, .{ .name = h.name, .value = h.value });
    }

    var req = try client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            // Request identity encoding so SSE chunks flush immediately without gzip buffering
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = extra_headers.items,
        .keep_alive = false,
    });
    defer req.deinit();

    req.transfer_encoding = .{ .content_length = payload.len };
    var body = try req.sendBodyUnflushed(&.{});
    try body.writer.writeAll(payload);
    try body.end();
    try req.connection.?.flush();

    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);

    // Read response.head fields BEFORE calling readerDecompressing (which invalidates response.head)
    const status = response.head.status;
    const is_json = if (response.head.content_type) |ct|
        std.mem.indexOf(u8, ct, "application/json") != null
    else
        false;
    var transfer_buf: [8 * 1024]u8 = undefined;
    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buf.len > 0) gpa.free(decompress_buf);

    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    if (status != .ok) {
        var err_aw: Io.Writer.Allocating = .init(gpa);
        defer err_aw.deinit();
        _ = reader.streamRemaining(&err_aw.writer) catch {};
        const err_body = err_aw.written();
        if (allow_param_retry and status == .bad_request and
            std.mem.indexOf(u8, err_body, "unsupported_parameter") != null and
            ((!use_max_completion_tokens and std.mem.indexOf(u8, err_body, "max_completion_tokens") != null) or
                (use_max_completion_tokens and std.mem.indexOf(u8, err_body, "max_tokens") != null)))
        {
            return streamCompletionWithTokenParam(gpa, io, config, messages, tools, callbacks, !use_max_completion_tokens, false);
        }
        const detail = formatHttpErrorDetail(gpa, status, err_body) catch null;
        if (callbacks.error_detail) |out| {
            if (out.*) |prev| gpa.free(prev);
            out.* = detail;
        } else if (detail) |d| {
            defer gpa.free(d);
            std.debug.print("\n[provider error] {s}\n", .{d});
        } else {
            const preview = if (err_body.len > 600) err_body[0..600] else err_body;
            std.debug.print("\n[provider error {d}] {s}\n", .{ @intFromEnum(status), preview });
        }
        return error.ProviderHttpError;
    }

    var acc = SseAccumulator.init(gpa, callbacks);
    defer acc.deinit();

    if (is_json) {
        // Non-streaming JSON fallback (some OpenAI-compatible servers ignore stream=true)
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        _ = reader.streamRemaining(&aw.writer) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => return err,
        };
        try acc.applyChunkJson(aw.written());
        return acc.finalize();
    }

    while (true) {
        if (callbacks.cancel_flag) |cf| {
            if (cf.load(.acquire)) return error.TurnCancelled;
        }
        const line_opt = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            error.StreamTooLong => {
                // Fallback for very long SSE lines (> transfer_buf): accumulate via streamDelimiter
                var line_aw: Io.Writer.Allocating = .init(gpa);
                defer line_aw.deinit();
                _ = reader.streamDelimiter(&line_aw.writer, '\n') catch |e| switch (e) {
                    error.EndOfStream => {
                        if (line_aw.written().len > 0) try acc.feedLine(line_aw.written());
                        break;
                    },
                    else => return e,
                };
                _ = reader.takeByte() catch {};
                try acc.feedLine(line_aw.written());
                if (acc.done) break;
                continue;
            },
        };
        const line = line_opt orelse break;
        try acc.feedLine(line);
        if (acc.done) break;
    }

    return acc.finalize();
}

test "SseAccumulator parses streamed text and tool call deltas" {
    const gpa = std.testing.allocator;
    var acc = SseAccumulator.init(gpa, .{});
    defer acc.deinit();

    try acc.feedLine(": OPENROUTER PROCESSING");
    try acc.feedLine("data: {\"choices\":[{\"delta\":{\"content\":\"Hello \"}}]}");
    try acc.feedLine("data: {\"choices\":[{\"delta\":{\"content\":\"world\"}}]}");
    try acc.feedLine("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}");
    try acc.feedLine("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"a.zig\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15}}");
    try acc.feedLine("data: [DONE]");

    var res = try acc.finalize();
    defer res.deinit(gpa);

    try std.testing.expectEqualStrings("Hello world", res.content);
    try std.testing.expectEqual(@as(usize, 1), res.tool_calls.len);
    try std.testing.expectEqualStrings("call_1", res.tool_calls[0].id);
    try std.testing.expectEqualStrings("read_file", res.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"a.zig\"}", res.tool_calls[0].arguments);
    try std.testing.expectEqual(@as(u64, 15), res.usage.total_tokens);
    try std.testing.expectEqualStrings("tool_calls", res.finish_reason);
}

test "chatCompletionsUrl handles OpenCode Go and Azure AI Foundry deployment URLs" {
    const gpa = std.testing.allocator;

    const url1 = try chatCompletionsUrl(gpa, .{
        .preset = .opencode_go,
        .base_url = types.ProviderPreset.opencode_go.defaultBaseUrl(),
        .model = types.ProviderPreset.opencode_go.defaultModel(),
    });
    defer gpa.free(url1);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/openai/v1/chat/completions", url1);

    const url2 = try chatCompletionsUrl(gpa, .{
        .preset = .azure_foundry,
        .base_url = "https://my-foundry.openai.azure.com",
        .model = "gpt-4o",
    });
    defer gpa.free(url2);
    try std.testing.expectEqualStrings("https://my-foundry.openai.azure.com/openai/v1/chat/completions", url2);

    const url3 = try chatCompletionsUrl(gpa, .{
        .preset = .azure_foundry,
        .base_url = "https://my-foundry.openai.azure.com/openai/deployments/my-dep",
        .model = "my-dep",
        .api_version = "2024-10-21",
    });
    defer gpa.free(url3);
    try std.testing.expectEqualStrings("https://my-foundry.openai.azure.com/openai/deployments/my-dep/chat/completions?api-version=2024-10-21", url3);

    const url4 = try chatCompletionsUrl(gpa, .{
        .preset = .azure_foundry,
        .base_url = "https://my-foundry.services.ai.azure.com/models",
        .model = "deepseek-v3",
    });
    defer gpa.free(url4);
    try std.testing.expectEqualStrings("https://my-foundry.services.ai.azure.com/models/chat/completions", url4);
}

test "buildRequestBody disables reasoning for GPT-6 function tool requests" {
    const gpa = std.testing.allocator;
    const msgs = [_]types.Message{.{
        .role = .user,
        .content = @constCast("read a file"),
    }};
    const tools = [_]types.ToolDef{.{
        .name = "read_file",
        .description = "Read a file",
        .parameters_json = "{\"type\":\"object\"}",
    }};

    const gpt6_body = try buildRequestBody(gpa, .{
        .preset = .azure_foundry,
        .base_url = "https://example.openai.azure.com/openai/v1",
        .model = "gpt-6-2-sol",
    }, &msgs, &tools);
    defer gpa.free(gpt6_body);
    try std.testing.expect(std.mem.indexOf(u8, gpt6_body, "\"reasoning_effort\":\"none\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, gpt6_body, "\"name\":\"read_file\"") != null);

    const without_tools = try buildRequestBody(gpa, .{
        .model = "gpt-6-2-sol",
    }, &msgs, &.{});
    defer gpa.free(without_tools);
    try std.testing.expect(std.mem.indexOf(u8, without_tools, "reasoning_effort") == null);

    const other_model = try buildRequestBody(gpa, .{
        .model = "gpt-5",
    }, &msgs, &tools);
    defer gpa.free(other_model);
    try std.testing.expect(std.mem.indexOf(u8, other_model, "reasoning_effort") == null);
}

test "buildRequestBody uses max_completion_tokens for Azure/OpenAI/reasoning and serializes images" {
    const gpa = std.testing.allocator;

    var img_slice = [_]types.ImageAttachment{.{
        .mime_type = @constCast("image/png"),
        .data_url = @constCast("data:image/png;base64,AAAA"),
        .label = @constCast("clip.png"),
    }};
    const msgs = [_]types.Message{.{
        .role = .user,
        .content = @constCast("describe this"),
        .images = &img_slice,
    }};

    const az_body = try buildRequestBody(gpa, .{
        .preset = .azure_foundry,
        .base_url = "https://my-foundry.openai.azure.com",
        .model = "gpt-5",
    }, &msgs, &.{});
    defer gpa.free(az_body);
    try std.testing.expect(std.mem.indexOf(u8, az_body, "\"max_completion_tokens\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, az_body, "\"max_tokens\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, az_body, "\"type\":\"image_url\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, az_body, "data:image/png;base64,AAAA") != null);

    const or_body = try buildRequestBody(gpa, .{
        .preset = .openrouter,
        .base_url = "https://openrouter.ai/api/v1",
        .model = "anthropic/claude-sonnet-4.5",
    }, &msgs, &.{});
    defer gpa.free(or_body);
    try std.testing.expect(std.mem.indexOf(u8, or_body, "\"max_tokens\"") != null);
}

test "formatHttpErrorDetail extracts JSON provider error details and plain text" {
    const gpa = std.testing.allocator;

    const json_err = try formatHttpErrorDetail(
        gpa,
        .bad_request,
        "{\"error\":{\"message\":\"No endpoints found that support image input\",\"code\":\"unsupported_media\",\"metadata\":{\"raw\":\"vision not supported\"}}}",
    );
    defer gpa.free(json_err);
    try std.testing.expectEqualStrings(
        "HTTP 400 (Bad Request): No endpoints found that support image input [unsupported_media] — vision not supported",
        json_err,
    );

    const plain_err = try formatHttpErrorDetail(gpa, .too_many_requests, "  rate limit exceeded\n");
    defer gpa.free(plain_err);
    try std.testing.expectEqualStrings("HTTP 429 (Too Many Requests): rate limit exceeded", plain_err);

    const empty_err = try formatHttpErrorDetail(gpa, .internal_server_error, "   ");
    defer gpa.free(empty_err);
    try std.testing.expectEqualStrings("HTTP 500 (Internal Server Error)", empty_err);
}
