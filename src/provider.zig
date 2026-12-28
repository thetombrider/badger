const std = @import("std");
const user_agent = "badger/" ++ @import("build_options").version;
const Io = std.Io;
const types = @import("types.zig");

pub const StreamCallbacks = struct {
    ctx: ?*anyopaque = null,
    on_text_delta: ?*const fn (ctx: ?*anyopaque, chunk: []const u8) void = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    error_detail: ?*?[]u8 = null,
};

pub fn formatHttpErrorDetail(gpa: std.mem.Allocator, status: std.http.Status, err_body: []const u8) ![]u8 {
    const code = @backingInt(status);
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
    responses_output_json: ?[]u8 = null,

    pub fn deinit(self: *CompletionResult, gpa: std.mem.Allocator) void {
        if (self.responses_output_json) |output| gpa.free(output);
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
    responses_api: bool = false,
    responses_output_json: ?[]u8 = null,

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
        if (self.responses_output_json) |output| self.gpa.free(output);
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
            if (!self.responses_api) self.done = true;
            return;
        }

        if (self.responses_api) return self.applyResponsesJson(payload, true);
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

    fn applyResponsesJson(self: *SseAccumulator, payload: []const u8, streaming: bool) !void {
        const parsed = try std.json.parseFromSlice(std.json.Value, self.gpa, payload, .{});
        defer parsed.deinit();
        const root = parsed.value;
        if (!streaming) return self.finishResponses(root, false);

        const event = jsonString(root, "type") orelse return;
        if (std.mem.eql(u8, event, "response.output_text.delta") or std.mem.eql(u8, event, "response.refusal.delta")) {
            if (jsonString(root, "delta")) |delta| {
                try self.content.appendSlice(self.gpa, delta);
                if (self.callbacks.on_text_delta) |cb| cb(self.callbacks.ctx, delta);
            }
        } else if (std.mem.eql(u8, event, "response.completed") or
            std.mem.eql(u8, event, "response.failed") or std.mem.eql(u8, event, "response.incomplete"))
        {
            return self.finishResponses(jsonField(root, "response") orelse return error.InvalidResponsesOutput, true);
        } else if (std.mem.eql(u8, event, "error")) {
            return self.responsesError(jsonString(root, "message") orelse "Responses stream failed");
        }
    }

    fn finishResponses(self: *SseAccumulator, response: std.json.Value, streaming: bool) !void {
        const status = jsonString(response, "status") orelse return error.InvalidResponsesOutput;
        if (!std.mem.eql(u8, status, "completed")) {
            const detail = if (jsonField(response, "error")) |err| jsonString(err, "message") else null;
            const reason = if (jsonField(response, "incomplete_details")) |inc| jsonString(inc, "reason") else null;
            return self.responsesError(detail orelse reason orelse status);
        }
        const output = jsonField(response, "output") orelse return error.InvalidResponsesOutput;
        if (output != .array) return error.InvalidResponsesOutput;

        // The final response is authoritative; only the text deltas are shown live.
        const emit_text = !streaming or self.content.items.len == 0;
        self.content.clearRetainingCapacity();
        for (output.array.items, 0..) |item, idx| {
            const kind = jsonString(item, "type") orelse continue;
            if (std.mem.eql(u8, kind, "function_call")) {
                const id = jsonString(item, "call_id") orelse return error.InvalidResponsesOutput;
                const name = jsonString(item, "name") orelse return error.InvalidResponsesOutput;
                const args = jsonString(item, "arguments") orelse return error.InvalidResponsesOutput;
                if (id.len == 0 or name.len == 0 or args.len == 0) return error.InvalidResponsesOutput;
                const builder = try self.getOrCreateToolBuilder(idx);
                try builder.id.appendSlice(self.gpa, id);
                try builder.name.appendSlice(self.gpa, name);
                try builder.arguments.appendSlice(self.gpa, args);
            } else if (std.mem.eql(u8, kind, "message")) {
                const parts = jsonField(item, "content") orelse continue;
                if (parts != .array) continue;
                for (parts.array.items) |part| {
                    const part_type = jsonString(part, "type") orelse continue;
                    const text = if (std.mem.eql(u8, part_type, "output_text"))
                        jsonString(part, "text")
                    else if (std.mem.eql(u8, part_type, "refusal"))
                        jsonString(part, "refusal")
                    else
                        null;
                    if (text) |chunk| {
                        try self.content.appendSlice(self.gpa, chunk);
                        if (emit_text) {
                            if (self.callbacks.on_text_delta) |cb| cb(self.callbacks.ctx, chunk);
                        }
                    }
                }
            }
        }
        if (jsonField(response, "usage")) |usage| {
            self.usage = .{
                .prompt_tokens = jsonTokenCount(usage, "input_tokens"),
                .completion_tokens = jsonTokenCount(usage, "output_tokens"),
                .total_tokens = jsonTokenCount(usage, "total_tokens"),
            };
        }
        try self.finish_reason.appendSlice(self.gpa, if (self.tool_builders.items.len > 0) "tool_calls" else "stop");
        self.responses_output_json = try std.json.Stringify.valueAlloc(self.gpa, output, .{});
        self.done = true;
    }

    fn responsesError(self: *SseAccumulator, detail: []const u8) error{ProviderResponseError} {
        if (self.callbacks.error_detail) |out| {
            if (out.*) |prev| self.gpa.free(prev);
            out.* = self.gpa.dupe(u8, detail) catch null;
        }
        return error.ProviderResponseError;
    }

    fn getOrCreateToolBuilder(self: *SseAccumulator, idx: usize) !*ToolCallBuilder {
        for (self.tool_builders.items) |*tb| {
            if (tb.index == idx) return tb;
        }
        try self.tool_builders.append(self.gpa, .{ .index = idx });
        return &self.tool_builders.items[self.tool_builders.items.len - 1];
    }

    pub fn finalize(self: *SseAccumulator) !CompletionResult {
        if (self.responses_api and !self.done) return self.responsesError("Responses stream ended before completion");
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

        const responses_output_json = self.responses_output_json;
        self.responses_output_json = null;
        return .{
            .content = content,
            .tool_calls = tcs,
            .usage = self.usage,
            .finish_reason = finish_reason,
            .responses_output_json = responses_output_json,
        };
    }
};

fn jsonField(value: std.json.Value, key: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}

fn jsonString(value: std.json.Value, key: []const u8) ?[]const u8 {
    const field = jsonField(value, key) orelse return null;
    return if (field == .string) field.string else null;
}

fn jsonTokenCount(value: std.json.Value, key: []const u8) u64 {
    const field = jsonField(value, key) orelse return 0;
    return if (field == .integer and field.integer >= 0) @intCast(field.integer) else 0;
}

pub const ProviderDialect = struct {
    api: types.ProviderApi = .chat_completions,
    auth_style: enum { bearer, api_key } = .bearer,
    token_param: enum { max_tokens, max_completion_tokens, max_output_tokens } = .max_tokens,
    extra_headers: struct {
        attribution: []const std.http.Header = &.{},
        opencode_session: bool = false,
    } = .{},
    default_reasoning_effort: ?[]const u8 = null,
    azure_routes: bool = false,
};

const openrouter_headers: []const std.http.Header = &.{
    .{ .name = "http-referer", .value = "https://github.com/thetombrider/badger" },
    .{ .name = "x-title", .value = "badger" },
};

pub fn resolveDialect(config: types.ProviderConfig) ProviderDialect {
    var dialect: ProviderDialect = switch (config.preset) {
        .azure_foundry => .{ .auth_style = .api_key, .token_param = .max_completion_tokens, .azure_routes = true },
        .openai => .{ .token_param = .max_completion_tokens },
        .openrouter => .{ .extra_headers = .{ .attribution = openrouter_headers } },
        .opencode_go => .{ .extra_headers = .{ .opencode_session = true } },
        .ollama, .custom => .{},
    };

    // Preserve legacy detection for URLs used with a different preset.
    if (std.mem.indexOf(u8, config.base_url, ".azure.com") != null) {
        dialect.auth_style = .api_key;
        dialect.token_param = .max_completion_tokens;
        dialect.azure_routes = true;
    }
    if (std.mem.indexOf(u8, config.base_url, "openrouter.ai") != null) dialect.extra_headers.attribution = openrouter_headers;
    if (std.mem.indexOf(u8, config.base_url, "opencode.ai") != null) dialect.extra_headers.opencode_session = true;

    dialect.api = config.api;
    if (dialect.api == .responses) {
        dialect.token_param = .max_output_tokens;
        return dialect;
    }

    const base_name = if (std.mem.lastIndexOfScalar(u8, config.model, '/')) |idx|
        config.model[idx + 1 ..]
    else
        config.model;
    if (std.ascii.startsWithIgnoreCase(base_name, "o1") or
        std.ascii.startsWithIgnoreCase(base_name, "o3") or
        std.ascii.startsWithIgnoreCase(base_name, "o4") or
        std.ascii.startsWithIgnoreCase(base_name, "gpt-5")) dialect.token_param = .max_completion_tokens;
    // Some GPT-6 Chat Completions deployments require this when tools are present.
    if (std.ascii.startsWithIgnoreCase(base_name, "gpt-6")) dialect.default_reasoning_effort = "none";
    return dialect;
}

pub fn usesMaxCompletionTokens(config: types.ProviderConfig) bool {
    // This helper describes the Chat Completions token parameter.
    var chat = config;
    chat.api = .chat_completions;
    return resolveDialect(chat).token_param == .max_completion_tokens;
}

pub fn buildRequestBody(
    gpa: std.mem.Allocator,
    config: types.ProviderConfig,
    messages: []const types.Message,
    tools: []const types.ToolDef,
) ![]u8 {
    return buildBody(gpa, config, messages, tools, resolveDialect(config));
}

fn buildBody(
    gpa: std.mem.Allocator,
    config: types.ProviderConfig,
    messages: []const types.Message,
    tools: []const types.ToolDef,
    dialect: ProviderDialect,
) ![]u8 {
    return switch (dialect.api) {
        .responses => buildResponsesBody(gpa, config, messages, tools, dialect),
        .chat_completions => buildChatBody(gpa, config, messages, tools, dialect),
    };
}

fn buildResponsesBody(
    gpa: std.mem.Allocator,
    config: types.ProviderConfig,
    messages: []const types.Message,
    tools: []const types.ToolDef,
    dialect: ProviderDialect,
) ![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };

    try jw.beginObject();
    try jw.objectField("model");
    try jw.write(config.model);
    try jw.objectField("stream");
    try jw.write(true);
    try jw.objectField(@tagName(dialect.token_param));
    try jw.write(config.max_tokens);
    try jw.objectField("store");
    try jw.write(false);
    try jw.objectField("include");
    try jw.write(.{"reasoning.encrypted_content"});

    try jw.objectField("input");
    try jw.beginArray();
    for (messages) |msg| {
        if (msg.role == .tool) {
            try jw.write(.{
                .type = "function_call_output",
                .call_id = msg.tool_call_id orelse return error.MissingToolCallId,
                .output = msg.content orelse "",
            });
            continue;
        }
        if (msg.role == .assistant) {
            if (msg.responses_output_json) |raw| {
                const saved = try std.json.parseFromSlice(std.json.Value, gpa, raw, .{});
                defer saved.deinit();
                if (saved.value != .array) return error.InvalidResponsesOutput;
                for (saved.value.array.items) |item| try jw.write(item);
                continue;
            }
        }
        if (msg.images.len > 0) {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write(msg.role.asString());
            try jw.objectField("content");
            try jw.beginArray();
            if (msg.content) |text| {
                try jw.write(.{ .type = "input_text", .text = text });
            }
            for (msg.images) |img| {
                try jw.write(.{ .type = "input_image", .image_url = img.data_url, .detail = "auto" });
            }
            try jw.endArray();
            try jw.endObject();
        } else if (msg.content) |text| {
            try jw.write(.{ .role = msg.role.asString(), .content = text });
        }
        for (msg.tool_calls) |tc| {
            try jw.write(.{
                .type = "function_call",
                .call_id = tc.id,
                .name = tc.name,
                .arguments = tc.arguments,
            });
        }
    }
    try jw.endArray();

    if (tools.len > 0) {
        try jw.objectField("tools");
        try jw.beginArray();
        for (tools) |tool| {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("function");
            try jw.objectField("name");
            try jw.write(tool.name);
            try jw.objectField("description");
            try jw.write(tool.description);
            try jw.objectField("strict");
            try jw.write(false);
            try jw.objectField("parameters");
            try jw.beginWriteRaw();
            try aw.writer.writeAll(tool.parameters_json);
            jw.endWriteRaw();
            try jw.endObject();
        }
        try jw.endArray();
    }
    try jw.endObject();
    return aw.toOwnedSlice();
}

fn buildChatBody(
    gpa: std.mem.Allocator,
    config: types.ProviderConfig,
    messages: []const types.Message,
    tools: []const types.ToolDef,
    dialect: ProviderDialect,
) ![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };

    try jw.beginObject();
    try jw.objectField("model");
    try jw.write(config.model);
    try jw.objectField("stream");
    try jw.write(true);
    try jw.objectField(@tagName(dialect.token_param));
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
        if (dialect.default_reasoning_effort) |effort| {
            try jw.objectField("reasoning_effort");
            try jw.write(effort);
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
    return chatUrl(gpa, config, resolveDialect(config));
}

fn chatUrl(gpa: std.mem.Allocator, config: types.ProviderConfig, dialect: ProviderDialect) ![]u8 {
    if (std.mem.indexOf(u8, config.base_url, "/chat/completions") != null) {
        return gpa.dupe(u8, config.base_url);
    }

    if (dialect.azure_routes) {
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

fn responsesUrl(gpa: std.mem.Allocator, base_url: []const u8, dialect: ProviderDialect) ![]u8 {
    const uri = try std.Uri.parse(base_url);
    if (uri.host == null) return error.InvalidProviderUrl;
    if (dialect.azure_routes) {
        // The Azure v1 route takes a deployment name in the body, not in the URL.
        return std.fmt.allocPrint(gpa, "{f}/openai/v1/responses", .{uri.fmt(.{ .scheme = true, .authority = true })});
    }
    const end = std.mem.indexOfAny(u8, base_url, "?#") orelse base_url.len;
    const raw_path = uri.path.percent_encoded;
    var path = std.mem.trimEnd(u8, raw_path, "/");
    if (std.mem.endsWith(u8, path, "/chat/completions")) path = path[0 .. path.len - "/chat/completions".len];
    const suffix = if (std.mem.endsWith(u8, path, "/responses")) "" else "/responses";
    return std.fmt.allocPrint(gpa, "{s}{s}{s}{s}", .{ base_url[0 .. end - raw_path.len], path, suffix, base_url[end..] });
}

/// Convenience for one-off calls. Use ProviderClient directly to reuse connections.
pub fn streamCompletion(
    gpa: std.mem.Allocator,
    io: Io,
    config: types.ProviderConfig,
    messages: []const types.Message,
    tools: []const types.ToolDef,
    callbacks: StreamCallbacks,
) !CompletionResult {
    var client = ProviderClient.init(gpa, io);
    defer client.deinit();
    return client.streamCompletion(config, messages, tools, callbacks);
}

/// Owns the connection pool. Reuse it for sequential calls within a turn.
/// Call finishTurn between turns and deinit when finished.
pub const ProviderClient = struct {
    const StreamFn = *const fn (?*anyopaque, std.mem.Allocator, types.ProviderConfig, []const types.Message, []const types.ToolDef, StreamCallbacks) anyerror!CompletionResult;

    http: std.http.Client,
    // A substitute for HTTP. It runs synchronously and owns cancellation while inside the callback.
    // Results and error_detail must use the supplied allocator, as with the HTTP implementation.
    stream_fn: ?StreamFn = null,
    stream_ctx: ?*anyopaque = null,

    pub fn init(gpa: std.mem.Allocator, io: Io) ProviderClient {
        return .{ .http = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(self: *ProviderClient) void {
        self.http.deinit();
    }

    /// Drop idle sockets rather than risking replaying a POST on a stale connection.
    /// A new HTTP client also loads the system trust bundle on the next HTTPS request.
    pub fn finishTurn(self: *ProviderClient) void {
        const allocator = self.http.allocator;
        const io = self.http.io;
        self.http.deinit();
        self.http = .{ .allocator = allocator, .io = io };
    }

    pub fn streamCompletion(
        self: *ProviderClient,
        config: types.ProviderConfig,
        messages: []const types.Message,
        tools: []const types.ToolDef,
        callbacks: StreamCallbacks,
    ) !CompletionResult {
        if (callbacks.cancel_flag) |flag| if (flag.load(.acquire)) return error.TurnCancelled;
        const result = if (self.stream_fn) |stream_fn|
            stream_fn(self.stream_ctx, self.http.allocator, config, messages, tools, callbacks)
        else
            self.streamHttp(config, messages, tools, callbacks);
        if (callbacks.cancel_flag) |flag| {
            if (flag.load(.acquire)) {
                self.discardResult(result);
                return error.TurnCancelled;
            }
        }
        return result;
    }

    fn discardResult(self: *ProviderClient, result: anyerror!CompletionResult) void {
        if (result) |value| {
            var discarded = value;
            discarded.deinit(self.http.allocator);
        } else |_| {}
    }

    fn streamHttp(
        self: *ProviderClient,
        config: types.ProviderConfig,
        messages: []const types.Message,
        tools: []const types.ToolDef,
        callbacks: StreamCallbacks,
    ) !CompletionResult {
        const flag = callbacks.cancel_flag orelse return self.streamWithRetry(config, messages, tools, callbacks);
        const io = self.http.io;
        // Cancel the actual I/O task, even if the server has not sent headers or an SSE line.
        const Event = union(enum) { completion: anyerror!CompletionResult, cancelled: void };
        var events: [2]Event = undefined;
        var race: Io.Select(Event) = .init(io, &events);
        defer while (race.cancel()) |event| {
            if (event == .completion) self.discardResult(event.completion);
        };
        try race.concurrent(.cancelled, waitForCancellation, .{ io, flag });
        try race.concurrent(.completion, streamWithRetry, .{ self, config, messages, tools, callbacks });
        return switch (try race.await()) {
            .cancelled => error.TurnCancelled,
            .completion => |result| result,
        };
    }

    fn streamWithRetry(
        self: *ProviderClient,
        config: types.ProviderConfig,
        messages: []const types.Message,
        tools: []const types.ToolDef,
        callbacks: StreamCallbacks,
    ) !CompletionResult {
        var dialect = resolveDialect(config);
        if (try streamAttempt(&self.http, config, messages, tools, callbacks, dialect, true)) |result| return result;
        if (callbacks.cancel_flag) |flag| if (flag.load(.acquire)) return error.TurnCancelled;
        // The first request has already returned its connection to the pool.
        dialect.token_param = if (dialect.token_param == .max_completion_tokens) .max_tokens else .max_completion_tokens;
        return (try streamAttempt(&self.http, config, messages, tools, callbacks, dialect, false)).?;
    }
};

fn waitForCancellation(io: Io, flag: *const std.atomic.Value(bool)) void {
    while (!flag.load(.acquire)) Io.sleep(io, Io.Duration.fromMilliseconds(20), .awake) catch return;
}

// A null result requests a single retry with the alternate Chat Completions token parameter.
fn streamAttempt(
    client: *std.http.Client,
    config: types.ProviderConfig,
    messages: []const types.Message,
    tools: []const types.ToolDef,
    callbacks: StreamCallbacks,
    dialect: ProviderDialect,
    allow_param_retry: bool,
) !?CompletionResult {
    const gpa = client.allocator;
    const responses = dialect.api == .responses;
    const url = if (responses) try responsesUrl(gpa, config.base_url, dialect) else try chatUrl(gpa, config, dialect);
    defer gpa.free(url);

    const payload = try buildBody(gpa, config, messages, tools, dialect);
    defer gpa.free(payload);

    const uri = try std.Uri.parse(url);

    var extra_headers: std.ArrayList(std.http.Header) = .empty;
    defer extra_headers.deinit(gpa);

    var auth_header: ?[]u8 = null;
    defer if (auth_header) |a| gpa.free(a);

    if (config.api_key.len > 0) {
        switch (dialect.auth_style) {
            .api_key => try extra_headers.append(gpa, .{ .name = "api-key", .value = config.api_key }),
            .bearer => {
                auth_header = try std.fmt.allocPrint(gpa, "Bearer {s}", .{config.api_key});
                try extra_headers.append(gpa, .{ .name = "authorization", .value = auth_header.? });
            },
        }
    }
    try extra_headers.append(gpa, .{ .name = "accept", .value = "text/event-stream" });
    try extra_headers.appendSlice(gpa, dialect.extra_headers.attribution);

    var opencode_ses: ?[]u8 = null;
    defer if (opencode_ses) |s| gpa.free(s);
    if (dialect.extra_headers.opencode_session) {
        const sid = config.session_id orelse "badger";
        opencode_ses = if (std.mem.startsWith(u8, sid, "ses_"))
            try gpa.dupe(u8, sid)
        else
            try std.fmt.allocPrint(gpa, "ses_{s}", .{sid});
        try extra_headers.append(gpa, .{ .name = "x-opencode-session", .value = opencode_ses.? });
        try extra_headers.append(gpa, .{ .name = "user-agent", .value = user_agent });
    }

    for (config.extra_headers) |h| {
        try extra_headers.append(gpa, .{ .name = h.name, .value = h.value });
    }

    // Zig uses the cached timestamp for every TLS handshake. Requests on this
    // client are serialized, so refresh it before a request can reconnect.
    // Leave null alone: Zig loads the system trust bundle on the first HTTPS request.
    if (client.now != null) client.now = Io.Clock.real.now(client.io);
    var req = try client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            // Request identity encoding so SSE chunks flush immediately without gzip buffering
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = extra_headers.items,
        .keep_alive = true,
    });
    defer req.deinit();
    errdefer if (req.connection) |connection| {
        connection.closing = true;
    };

    req.transfer_encoding = .{ .content_length = payload.len };
    var body = try req.sendBodyUnflushed(&.{});
    try body.writer.writeAll(payload);
    try body.end();
    try req.connection.?.flush();

    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);

    // Read response.head fields BEFORE calling readerDecompressing (which invalidates response.head)
    const status = response.head.status;
    // A body delimited by socket close can never be returned to the pool.
    if (response.head.transfer_encoding == .none and response.head.content_length == null) {
        req.connection.?.closing = true;
    }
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
        if (!responses and allow_param_retry and status == .bad_request and
            std.mem.indexOf(u8, err_body, "unsupported_parameter") != null and
            std.mem.indexOf(u8, err_body, if (dialect.token_param == .max_completion_tokens) "max_tokens" else "max_completion_tokens") != null)
        {
            return null;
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
            std.debug.print("\n[provider error {d}] {s}\n", .{ @backingInt(status), preview });
        }
        return error.ProviderHttpError;
    }

    var acc = SseAccumulator.init(gpa, callbacks);
    defer acc.deinit();
    acc.responses_api = responses;

    if (is_json) {
        // Non-streaming JSON fallback (some OpenAI-compatible servers ignore stream=true)
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        _ = reader.streamRemaining(&aw.writer) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => return err,
        };
        if (responses) try acc.applyResponsesJson(aw.written(), false) else try acc.applyChunkJson(aw.written());
        return try acc.finalize();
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

    // A terminal SSE event ends the logical response, but the HTTP framing may
    // still have trailers or a final chunk. Drain briefly to make the socket reusable.
    if (acc.done and req.reader.state != .ready and !req.connection.?.closing) {
        if (!drainSseTail(client.io, reader)) req.connection.?.closing = true;
    }
    return try acc.finalize();
}

fn drainSseTail(io: Io, reader: *Io.Reader) bool {
    const Event = union(enum) { drained: Io.Reader.ShortError!usize, timeout: Io.Cancelable!void };
    var events: [2]Event = undefined;
    var race: Io.Select(Event) = .init(io, &events);
    defer while (race.cancel()) |_| {};
    race.concurrent(.timeout, Io.sleep, .{ io, Io.Duration.fromMilliseconds(100), .awake }) catch return false;
    race.concurrent(.drained, Io.Reader.discardRemaining, .{reader}) catch return false;
    return switch (race.await() catch return false) {
        .drained => |result| if (result) |_| true else |_| false,
        .timeout => false,
    };
}

test "resolveDialect preserves preset defaults and honors explicit Responses for every preset" {
    const cases = [_]struct {
        preset: types.ProviderPreset,
        auth: @FieldType(ProviderDialect, "auth_style") = .bearer,
        token: @FieldType(ProviderDialect, "token_param") = .max_tokens,
        attribution: bool = false,
        opencode_session: bool = false,
    }{
        .{ .preset = .openrouter, .attribution = true },
        .{ .preset = .opencode_go, .opencode_session = true },
        .{ .preset = .azure_foundry, .auth = .api_key, .token = .max_completion_tokens },
        .{ .preset = .openai, .token = .max_completion_tokens },
        .{ .preset = .ollama },
        .{ .preset = .custom, .attribution = true }, // Defaults to OpenRouter's URL.
    };
    try std.testing.expectEqual(std.enums.values(types.ProviderPreset).len, cases.len);
    for (cases) |case| {
        var config: types.ProviderConfig = .{
            .preset = case.preset,
            .base_url = case.preset.defaultBaseUrl(),
            .model = case.preset.defaultModel(),
        };
        const chat = resolveDialect(config);
        try std.testing.expectEqual(.chat_completions, chat.api);
        try std.testing.expectEqual(case.auth, chat.auth_style);
        try std.testing.expectEqual(case.token, chat.token_param);
        try std.testing.expectEqual(case.attribution, chat.extra_headers.attribution.len != 0);
        try std.testing.expectEqual(case.opencode_session, chat.extra_headers.opencode_session);
        try std.testing.expectEqual(null, chat.default_reasoning_effort);
        try std.testing.expectEqual(case.preset == .azure_foundry, chat.azure_routes);

        config.api = .responses;
        const responses = resolveDialect(config);
        try std.testing.expectEqual(.responses, responses.api);
        try std.testing.expectEqual(.max_output_tokens, responses.token_param);
        try std.testing.expectEqual(chat.auth_style, responses.auth_style);
        try std.testing.expectEqualDeep(chat.extra_headers, responses.extra_headers);
    }
}

const TestHttp = struct {
    const sse_headers: []const std.http.Header = &.{.{ .name = "Content-Type", .value = "text/event-stream" }};
    const chat_sse = "data: {\"choices\":[{\"delta\":{\"content\":\"chat reply\"}}]}\n\ndata: [DONE]\n\n";

    fn expectHeader(req: *const std.http.Server.Request, name: []const u8, value: []const u8) !void {
        var headers = req.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name) and std.mem.eql(u8, header.value, value)) return;
        }
        return error.ExpectedHeaderNotFound;
    }

    fn requestBody(req: *std.http.Server.Request, buf: []u8) ![]const u8 {
        const reader = try req.readerExpectContinue(&.{});
        const len = try reader.readSliceShort(buf);
        if (len == buf.len) return error.RequestTooBig;
        return buf[0..len];
    }

    fn deadline(io: Io, flag: *std.atomic.Value(bool)) !void {
        try Io.sleep(io, .fromSeconds(3), .awake);
        flag.store(true, .release);
    }
};

test "ProviderClient reuses a TCP connection for token retry and sequential HTTP streams" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Fixture = struct {
        fn serve(listener: *Io.net.Server, fixture_io: Io) !void {
            // Accept exactly one connection. All three requests must arrive on it.
            const socket = try listener.accept(fixture_io);
            defer socket.close(fixture_io);
            var read_buf: [4096]u8 = undefined;
            var write_buf: [4096]u8 = undefined;
            var input = socket.reader(fixture_io, &read_buf);
            var output = socket.writer(fixture_io, &write_buf);
            var server = std.http.Server.init(&input.interface, &output.interface);

            var req = try server.receiveHead();
            try std.testing.expectEqualStrings("/v1/chat/completions", req.head.target);
            try TestHttp.expectHeader(&req, "authorization", "Bearer fake-chat-key");
            try TestHttp.expectHeader(&req, "x-opencode-session", "ses_fixture");
            try TestHttp.expectHeader(&req, "user-agent", user_agent);
            var payload_buf: [4096]u8 = undefined;
            var payload = try TestHttp.requestBody(&req, &payload_buf);
            try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_tokens\"") != null);
            try req.respond("{\"error\":{\"code\":\"unsupported_parameter\",\"message\":\"Use max_completion_tokens\"}}", .{ .status = .bad_request });

            req = try server.receiveHead();
            try std.testing.expectEqualStrings("/v1/chat/completions", req.head.target);
            payload = try TestHttp.requestBody(&req, &payload_buf);
            try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_completion_tokens\"") != null);
            var chunked = try req.respondStreaming(&.{}, .{ .respond_options = .{ .extra_headers = TestHttp.sse_headers } });
            try chunked.writer.writeAll(TestHttp.chat_sse);
            try chunked.end();

            req = try server.receiveHead();
            try std.testing.expectEqualStrings("/v1/responses?fixture=1", req.head.target);
            try TestHttp.expectHeader(&req, "authorization", "Bearer fake-responses-key");
            try TestHttp.expectHeader(&req, "x-fixture", "fixture-value");
            payload = try TestHttp.requestBody(&req, &payload_buf);
            try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_output_tokens\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, payload, "\"input\"") != null);
            try req.respond(
                "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"responses reply\"}]}]}}\n\n",
                .{ .extra_headers = TestHttp.sse_headers },
            );
        }
    };
    const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try bind.listen(io, .{});
    defer listener.deinit(io);
    var fixture = try io.concurrent(Fixture.serve, .{ &listener, io });
    defer fixture.cancel(io) catch {};
    var flag: std.atomic.Value(bool) = .init(false);
    var watchdog = try io.concurrent(TestHttp.deadline, .{ io, &flag });
    defer watchdog.cancel(io) catch {};
    var client = ProviderClient.init(gpa, io);
    defer client.deinit();

    const base_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
    defer gpa.free(base_url);
    var chat = try client.streamCompletion(.{
        .preset = .opencode_go,
        .base_url = base_url,
        .api_key = "fake-chat-key",
        .model = "fixture-model",
        .session_id = "fixture",
    }, &.{}, &.{}, .{ .cancel_flag = &flag });
    defer chat.deinit(gpa);
    try std.testing.expectEqualStrings("chat reply", chat.content);

    const responses_base = try std.fmt.allocPrint(gpa, "{s}?fixture=1", .{base_url});
    defer gpa.free(responses_base);
    var responses = try client.streamCompletion(.{
        .preset = .custom,
        .api = .responses,
        .base_url = responses_base,
        .api_key = "fake-responses-key",
        .extra_headers = &.{.{ .name = "x-fixture", .value = "fixture-value" }},
    }, &.{}, &.{}, .{ .cancel_flag = &flag });
    defer responses.deinit(gpa);
    try std.testing.expectEqualStrings("responses reply", responses.content);
    try fixture.await(io);
}

test "ProviderClient does not replay a delivered POST after response failure" {
    const Fixture = struct {
        fn serve(listener: *Io.net.Server, io: Io, partial: bool) !void {
            const socket = try listener.accept(io);
            defer socket.close(io);
            var read_buf: [4096]u8 = undefined;
            var write_buf: [4096]u8 = undefined;
            var input = socket.reader(io, &read_buf);
            var output = socket.writer(io, &write_buf);
            var http = std.http.Server.init(&input.interface, &output.interface);
            var request = try http.receiveHead();
            var payload_buf: [4096]u8 = undefined;
            try std.testing.expect((try TestHttp.requestBody(&request, &payload_buf)).len > 0);
            if (partial) {
                try request.respond(
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n",
                    .{ .extra_headers = TestHttp.sse_headers },
                );
            }
        }

        fn delta(ctx: ?*anyopaque, text: []const u8) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            count.* += text.len;
        }
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |partial| {
        const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try bind.listen(io, .{});
        defer listener.deinit(io);
        var fixture = try io.concurrent(Fixture.serve, .{ &listener, io, partial });
        defer fixture.cancel(io) catch {};
        var flag: std.atomic.Value(bool) = .init(false);
        var watchdog = try io.concurrent(TestHttp.deadline, .{ io, &flag });
        defer watchdog.cancel(io) catch {};
        const base_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
        defer gpa.free(base_url);
        var client = ProviderClient.init(gpa, io);
        defer client.deinit();
        var received_text_bytes: usize = 0;
        // The fixture accepts only the original POST: a retry would hit the watchdog,
        // not return the original failure from the provider connection.
        try std.testing.expectError(
            if (partial) error.ProviderResponseError else error.HttpConnectionClosing,
            client.streamCompletion(.{ .preset = .custom, .api = .responses, .base_url = base_url }, &.{}, &.{}, .{
                .ctx = &received_text_bytes,
                .on_text_delta = Fixture.delta,
                .cancel_flag = &flag,
            }),
        );
        try std.testing.expectEqual(if (partial) @as(usize, "partial".len) else 0, received_text_bytes);
        try fixture.await(io);
    }
}

test "ProviderClient returns a complete SSE result even if HTTP framing stalls" {
    const Fixture = struct {
        fn serve(listener: *Io.net.Server, io: Io) !void {
            const socket = try listener.accept(io);
            defer socket.close(io);
            var input_buf: [4096]u8 = undefined;
            var output_buf: [4096]u8 = undefined;
            var input = socket.reader(io, &input_buf);
            var output = socket.writer(io, &output_buf);
            var http = std.http.Server.init(&input.interface, &output.interface);
            var req = try http.receiveHead();
            var chunked = try req.respondStreaming(&.{}, .{ .respond_options = .{ .extra_headers = TestHttp.sse_headers } });
            try chunked.writer.writeAll(TestHttp.chat_sse);
            try chunked.flush();
            // Do not send the final zero-length chunk. The terminal SSE event is enough.
            try Io.sleep(io, .fromSeconds(2), .awake);
        }
    };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try bind.listen(io, .{});
    defer listener.deinit(io);
    var fixture = try io.concurrent(Fixture.serve, .{ &listener, io });
    defer fixture.cancel(io) catch {};
    const base_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
    defer gpa.free(base_url);
    var client = ProviderClient.init(gpa, io);
    defer client.deinit();
    const start = Io.Clock.awake.now(io).nanoseconds;
    var reply = try client.streamCompletion(.{ .preset = .custom, .base_url = base_url }, &.{}, &.{}, .{});
    defer reply.deinit(gpa);
    try std.testing.expectEqualStrings("chat reply", reply.content);
    try std.testing.expect(Io.Clock.awake.now(io).nanoseconds - start < std.time.ns_per_s);
}

test "ProviderClient cancels silent requests and can recover on a fresh connection" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const Mock = struct {
        fn stall(server: *Io.net.Server, mock_io: Io, flag: *std.atomic.Value(bool), send_headers: bool) !void {
            const socket = try server.accept(mock_io);
            defer socket.close(mock_io);
            var buf: [4096]u8 = undefined;
            var reader = socket.reader(mock_io, &buf);
            while (try reader.interface.takeDelimiter('\n')) |line| {
                if (std.mem.eql(u8, line, "\r")) break;
            }
            if (send_headers) {
                var writer = socket.writer(mock_io, &.{});
                try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n");
                try writer.interface.flush();
            }
            // Let the client enter the read, then cancel while the connection is still open.
            try Io.sleep(mock_io, Io.Duration.fromMilliseconds(50), .awake);
            flag.store(true, .release);
            try Io.sleep(mock_io, Io.Duration.fromSeconds(2), .awake);
        }

        fn recover(server: *Io.net.Server, mock_io: Io) !void {
            const socket = try server.accept(mock_io);
            defer socket.close(mock_io);
            var read_buf: [4096]u8 = undefined;
            var write_buf: [4096]u8 = undefined;
            var input = socket.reader(mock_io, &read_buf);
            var output = socket.writer(mock_io, &write_buf);
            var http = std.http.Server.init(&input.interface, &output.interface);
            var req = try http.receiveHead();
            try req.respond(TestHttp.chat_sse, .{ .extra_headers = TestHttp.sse_headers });
        }
    };
    for ([_]bool{ false, true }) |send_headers| {
        const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var server = try bind.listen(io, .{});
        defer server.deinit(io);
        const base_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
        defer gpa.free(base_url);
        var flag: std.atomic.Value(bool) = .init(false);
        var client = ProviderClient.init(gpa, io);
        defer client.deinit();
        const cfg: types.ProviderConfig = .{ .preset = .ollama, .base_url = base_url };
        {
            var fixture = try io.concurrent(Mock.stall, .{ &server, io, &flag, send_headers });
            defer fixture.cancel(io) catch {};
            const start = Io.Clock.awake.now(io).nanoseconds;
            try std.testing.expectError(error.TurnCancelled, client.streamCompletion(cfg, &.{}, &.{}, .{ .cancel_flag = &flag }));
            try std.testing.expect(Io.Clock.awake.now(io).nanoseconds - start < std.time.ns_per_s);
        }

        flag.store(false, .release);
        var recovery = try io.concurrent(Mock.recover, .{ &server, io });
        defer recovery.cancel(io) catch {};
        var watchdog = try io.concurrent(TestHttp.deadline, .{ io, &flag });
        defer watchdog.cancel(io) catch {};
        var reply = try client.streamCompletion(cfg, &.{}, &.{}, .{ .cancel_flag = &flag });
        defer reply.deinit(gpa);
        try std.testing.expectEqualStrings("chat reply", reply.content);
        try recovery.await(io);
    }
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

test "Responses is selected by configuration, not deployment name" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { config: types.ProviderConfig, responses: bool }{
        .{ .config = .{ .preset = .azure_foundry, .api = .responses, .model = "prod-assistant" }, .responses = true },
        .{ .config = .{ .preset = .azure_foundry, .model = "gpt-6-2-sol" }, .responses = false },
        .{ .config = .{ .preset = .openai, .api = .responses, .model = "gpt-5" }, .responses = true },
    };
    for (cases) |case| {
        const body = try buildRequestBody(gpa, case.config, &.{}, &.{});
        defer gpa.free(body);
        try std.testing.expectEqual(case.responses, std.mem.indexOf(u8, body, "\"max_output_tokens\"") != null);
        try std.testing.expectEqual(!case.responses, std.mem.indexOf(u8, body, "\"messages\"") != null);
    }
}

test "Azure Foundry uses the v1 Responses request format" {
    const gpa = std.testing.allocator;
    const az: types.ProviderConfig = .{
        .preset = .azure_foundry,
        .api = .responses,
        .base_url = "https://example.openai.azure.com/openai/deployments/gpt-6-2-sol/chat/completions?api-version=2024-10-21",
        .model = "gpt-6-2-sol",
    };
    const url = try responsesUrl(gpa, az.base_url, resolveDialect(az));
    defer gpa.free(url);
    try std.testing.expectEqualStrings("https://example.openai.azure.com/openai/v1/responses", url);

    var images = [_]types.ImageAttachment{.{
        .mime_type = @constCast("image/png"),
        .data_url = @constCast("data:image/png;base64,AAAA"),
        .label = @constCast("clip.png"),
    }};
    const payload = try buildRequestBody(gpa, az, &.{
        .{ .role = .system, .content = @constCast("Be concise") },
        .{ .role = .user, .content = @constCast("read a file"), .images = &images },
    }, &.{.{ .name = "read_file", .description = "Read a file", .parameters_json = "{\"type\":\"object\"}" }});
    defer gpa.free(payload);
    try std.testing.expectEqualStrings(
        "{\"model\":\"gpt-6-2-sol\",\"stream\":true,\"max_output_tokens\":8192,\"store\":false," ++
            "\"include\":[\"reasoning.encrypted_content\"],\"input\":[{\"role\":\"system\",\"content\":\"Be concise\"}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"read a file\"}," ++
            "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\",\"detail\":\"auto\"}]}]," ++
            "\"tools\":[{\"type\":\"function\",\"name\":\"read_file\",\"description\":\"Read a file\",\"strict\":false,\"parameters\":{\"type\":\"object\"}}]}",
        payload,
    );
}

test "Responses streams text once and replays completed output with tool results" {
    const gpa = std.testing.allocator;
    var emitted: usize = 0;
    var acc = SseAccumulator.init(gpa, .{
        .ctx = &emitted,
        .on_text_delta = struct {
            fn onText(ctx: ?*anyopaque, delta: []const u8) void {
                const count: *usize = @ptrCast(@alignCast(ctx.?));
                count.* += delta.len;
            }
        }.onText,
    });
    defer acc.deinit();
    acc.responses_api = true;
    try acc.feedLine("event: response.output_text.delta");
    try acc.feedLine("data: {\"type\":\"response.output_text.delta\",\"delta\":\"Reading\"}\r\n");
    const output = "[{\"type\":\"reasoning\",\"id\":\"rs_a\",\"summary\":[],\"encrypted_content\":\"opaque\"}," ++
        "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Reading\"}]}," ++
        "{\"type\":\"function_call\",\"id\":\"fc_a\",\"call_id\":\"call_a\",\"name\":\"read_file\",\"arguments\":\"{}\"}]";
    try acc.feedLine("data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":" ++ output ++
        ",\"usage\":{\"input_tokens\":10,\"output_tokens\":5,\"total_tokens\":15}}}");
    var result = try acc.finalize();
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("Reading", result.content);
    try std.testing.expectEqual(@as(usize, 7), emitted);
    try std.testing.expectEqual(@as(u64, 15), result.usage.total_tokens);
    try std.testing.expectEqual(@as(usize, 1), result.tool_calls.len);
    try std.testing.expectEqualStrings("call_a", result.tool_calls[0].id);

    const body = try buildRequestBody(gpa, .{ .preset = .azure_foundry, .api = .responses, .model = "gpt-6-2-sol" }, &.{
        .{ .role = .assistant, .content = result.content, .tool_calls = result.tool_calls, .responses_output_json = result.responses_output_json },
        .{ .role = .tool, .tool_call_id = result.tool_calls[0].id, .content = @constCast("contents") },
    }, &.{});
    defer gpa.free(body);
    // Preserve item IDs and encrypted reasoning, but match tool results by call ID.
    try std.testing.expect(std.mem.indexOf(u8, body, "\"input\":" ++ output[0 .. output.len - 1] ++
        ",{\"type\":\"function_call_output\",\"call_id\":\"call_a\",\"output\":\"contents\"}]") != null);
}

test "Responses rejects failed and unterminated streams" {
    const gpa = std.testing.allocator;
    var detail: ?[]u8 = null;
    defer if (detail) |d| gpa.free(d);
    var acc = SseAccumulator.init(gpa, .{ .error_detail = &detail });
    defer acc.deinit();
    acc.responses_api = true;
    try acc.feedLine("data: [DONE]");
    try std.testing.expectError(error.ProviderResponseError, acc.finalize());
    try std.testing.expectEqualStrings("Responses stream ended before completion", detail.?);
    try std.testing.expectError(error.ProviderResponseError, acc.feedLine("data: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}"));
    try std.testing.expectEqualStrings("max_output_tokens", detail.?);
}

test "buildRequestBody keeps existing GPT-6 Chat Completions behavior" {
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

    const other_provider = try buildRequestBody(gpa, .{
        .preset = .openrouter,
        .model = "openai/gpt-6-2-sol",
    }, &msgs, &tools);
    defer gpa.free(other_provider);
    try std.testing.expect(std.mem.indexOf(u8, other_provider, "\"reasoning_effort\":\"none\"") != null);

    const without_tools = try buildRequestBody(gpa, .{
        .preset = .openrouter,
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
        .model = "deepseek-v3",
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
