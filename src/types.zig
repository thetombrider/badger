const std = @import("std");

pub const Role = enum {
    system,
    user,
    assistant,
    tool,

    pub fn asString(self: Role) []const u8 {
        return switch (self) {
            .system => "system",
            .user => "user",
            .assistant => "assistant",
            .tool => "tool",
        };
    }

    pub fn fromString(s: []const u8) ?Role {
        if (std.mem.eql(u8, s, "system")) return .system;
        if (std.mem.eql(u8, s, "user")) return .user;
        if (std.mem.eql(u8, s, "assistant")) return .assistant;
        if (std.mem.eql(u8, s, "tool")) return .tool;
        return null;
    }
};

pub const ToolCall = struct {
    id: []u8,
    name: []u8,
    arguments: []u8,

    pub fn deinit(self: *ToolCall, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.name);
        gpa.free(self.arguments);
    }

    pub fn clone(self: ToolCall, gpa: std.mem.Allocator) !ToolCall {
        const id = try gpa.dupe(u8, self.id);
        errdefer gpa.free(id);
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        const arguments = try gpa.dupe(u8, self.arguments);
        return .{ .id = id, .name = name, .arguments = arguments };
    }
};

pub const Message = struct {
    role: Role,
    content: ?[]u8 = null,
    tool_call_id: ?[]u8 = null,
    tool_name: ?[]u8 = null,
    tool_calls: []ToolCall = &.{},

    pub fn deinit(self: *Message, gpa: std.mem.Allocator) void {
        if (self.content) |c| gpa.free(c);
        if (self.tool_call_id) |id| gpa.free(id);
        if (self.tool_name) |n| gpa.free(n);
        for (self.tool_calls) |*tc| tc.deinit(gpa);
        if (self.tool_calls.len > 0) gpa.free(self.tool_calls);
    }
};

pub const Usage = struct {
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    total_tokens: u64 = 0,

    pub fn add(self: *Usage, other: Usage) void {
        self.prompt_tokens += other.prompt_tokens;
        self.completion_tokens += other.completion_tokens;
        self.total_tokens += other.total_tokens;
    }
};

pub const ToolTrace = struct {
    agent_name: []u8,
    name: []u8,
    summary: []u8,
    full_output: []u8,
    is_error: bool = false,

    pub fn deinit(self: *ToolTrace, gpa: std.mem.Allocator) void {
        gpa.free(self.agent_name);
        gpa.free(self.name);
        gpa.free(self.summary);
        gpa.free(self.full_output);
    }
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const ProviderPreset = enum {
    openrouter,
    openai,
    ollama,
    custom,

    pub fn fromString(s: []const u8) ?ProviderPreset {
        if (std.ascii.eqlIgnoreCase(s, "openrouter")) return .openrouter;
        if (std.ascii.eqlIgnoreCase(s, "openai")) return .openai;
        if (std.ascii.eqlIgnoreCase(s, "ollama")) return .ollama;
        if (std.ascii.eqlIgnoreCase(s, "custom")) return .custom;
        return null;
    }

    pub fn defaultBaseUrl(self: ProviderPreset) []const u8 {
        return switch (self) {
            .openrouter => "https://openrouter.ai/api/v1",
            .openai => "https://api.openai.com/v1",
            .ollama => "http://127.0.0.1:11434/v1",
            .custom => "https://openrouter.ai/api/v1",
        };
    }

    pub fn defaultModel(self: ProviderPreset) []const u8 {
        return switch (self) {
            .openrouter => "anthropic/claude-sonnet-4.5",
            .openai => "gpt-4o",
            .ollama => "qwen2.5-coder:14b",
            .custom => "anthropic/claude-sonnet-4.5",
        };
    }

    pub fn defaultEnvKey(self: ProviderPreset) []const u8 {
        return switch (self) {
            .openrouter => "OPENROUTER_API_KEY",
            .openai => "OPENAI_API_KEY",
            .ollama => "OLLAMA_API_KEY",
            .custom => "OPENAI_API_KEY",
        };
    }

    pub fn asString(self: ProviderPreset) []const u8 {
        return switch (self) {
            .openrouter => "openrouter",
            .openai => "openai",
            .ollama => "ollama",
            .custom => "custom",
        };
    }
};

pub const ProviderConfig = struct {
    preset: ProviderPreset = .openrouter,
    base_url: []const u8 = "https://openrouter.ai/api/v1",
    api_key: []const u8 = "",
    model: []const u8 = "anthropic/claude-sonnet-4.5",
    extra_headers: []const Header = &.{},
    max_tokens: u32 = 8192,
};

pub const ToolDef = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
};
