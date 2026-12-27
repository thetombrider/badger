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

pub const ImageAttachment = struct {
    mime_type: []u8,
    data_url: []u8,
    label: []u8,

    pub fn deinit(self: *ImageAttachment, gpa: std.mem.Allocator) void {
        gpa.free(self.mime_type);
        gpa.free(self.data_url);
        gpa.free(self.label);
    }

    pub fn clone(self: ImageAttachment, gpa: std.mem.Allocator) !ImageAttachment {
        const mime = try gpa.dupe(u8, self.mime_type);
        errdefer gpa.free(mime);
        const url = try gpa.dupe(u8, self.data_url);
        errdefer gpa.free(url);
        const lbl = try gpa.dupe(u8, self.label);
        return .{ .mime_type = mime, .data_url = url, .label = lbl };
    }
};

pub const Message = struct {
    role: Role,
    content: ?[]u8 = null,
    images: []ImageAttachment = &.{},
    tool_call_id: ?[]u8 = null,
    tool_name: ?[]u8 = null,
    tool_calls: []ToolCall = &.{},
    responses_output_json: ?[]u8 = null,

    pub fn deinit(self: *Message, gpa: std.mem.Allocator) void {
        if (self.content) |c| gpa.free(c);
        if (self.responses_output_json) |output| gpa.free(output);
        for (self.images) |*img| img.deinit(gpa);
        if (self.images.len > 0) gpa.free(self.images);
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

// Chat models from https://opencode.ai/inference/go/v1/models (2026-12-25).
// The first entry is the preset default.
pub const opencode_go_models = [_][]const u8{
    "kimi-k3",
    "beam-contributor",
    "claude-haiku-5-5",
    "deepseek-v4-pro",
    "deepseek-v4.1-flash",
    "deepseek-v4.1-flash-fast",
    "gemini-4-argon",
    "glm-5.3",
    "glm-5.3-fast",
    "glm-5.3-flash",
    "glm-5.4",
    "gpt-5.6-luna",
    "gpt-6-luna",
    "grok-4.7",
    "hy4",
    "hy4-flash",
    "iceman-contributor-free",
    "kimi-k3.1-pro",
    "kimi-k3.1-pro-fast",
    "kimi-k3.2-flash",
    "longcat-2.5",
    "mimo-v2.6-flash",
    "mimo-v2.6-pro",
    "minimax-m3",
    "minimax-m3.1-flash",
    "minimax-m4",
    "muse-ember-1.1",
    "qwen3.7-plus",
    "qwen3.8-flash",
    "qwen3.8-max",
    "qwen4-max",
    "step-5",
    "subq-savant-1.4",
    "subq-savant-1.5",
};

pub const ProviderPreset = enum {
    openrouter,
    opencode_go,
    azure_foundry,
    openai,
    ollama,
    custom,

    pub fn fromString(s: []const u8) ?ProviderPreset {
        if (std.ascii.eqlIgnoreCase(s, "openrouter")) return .openrouter;
        if (std.ascii.eqlIgnoreCase(s, "opencode-go") or
            std.ascii.eqlIgnoreCase(s, "opencode_go") or
            std.ascii.eqlIgnoreCase(s, "opencode")) return .opencode_go;
        if (std.ascii.eqlIgnoreCase(s, "azure-foundry") or
            std.ascii.eqlIgnoreCase(s, "azure_foundry") or
            std.ascii.eqlIgnoreCase(s, "azure") or
            std.ascii.eqlIgnoreCase(s, "foundry")) return .azure_foundry;
        if (std.ascii.eqlIgnoreCase(s, "openai")) return .openai;
        if (std.ascii.eqlIgnoreCase(s, "ollama")) return .ollama;
        if (std.ascii.eqlIgnoreCase(s, "custom")) return .custom;
        return null;
    }

    pub fn defaultBaseUrl(self: ProviderPreset) []const u8 {
        return switch (self) {
            .openrouter => "https://openrouter.ai/api/v1",
            .opencode_go => "https://opencode.ai/inference/go/openai/v1",
            .azure_foundry => "",
            .openai => "https://api.openai.com/v1",
            .ollama => "http://127.0.0.1:11434/v1",
            .custom => "https://openrouter.ai/api/v1",
        };
    }

    pub fn defaultModel(self: ProviderPreset) []const u8 {
        return switch (self) {
            .openrouter => "anthropic/claude-sonnet-4.5",
            .opencode_go => opencode_go_models[0],
            .azure_foundry => "gpt-4o",
            .openai => "gpt-4o",
            .ollama => "qwen2.5-coder:14b",
            .custom => "anthropic/claude-sonnet-4.5",
        };
    }

    pub fn defaultEnvKey(self: ProviderPreset) []const u8 {
        return switch (self) {
            .openrouter => "OPENROUTER_API_KEY",
            .opencode_go => "OPENCODE_API_KEY",
            .azure_foundry => "AZURE_AI_FOUNDRY_API_KEY",
            .openai => "OPENAI_API_KEY",
            .ollama => "OLLAMA_API_KEY",
            .custom => "OPENAI_API_KEY",
        };
    }

    pub fn asString(self: ProviderPreset) []const u8 {
        return switch (self) {
            .openrouter => "openrouter",
            .opencode_go => "opencode-go",
            .azure_foundry => "azure-foundry",
            .openai => "openai",
            .ollama => "ollama",
            .custom => "custom",
        };
    }

    pub fn resolveApiKeyFromEnv(self: ProviderPreset, env: *const std.process.Environ.Map) []const u8 {
        return switch (self) {
            .openrouter => env.get("OPENROUTER_API_KEY") orelse env.get("BADGER_API_KEY") orelse "",
            .opencode_go => env.get("OPENCODE_API_KEY") orelse env.get("OPENCODE_GO_API_KEY") orelse env.get("BADGER_API_KEY") orelse "",
            .azure_foundry => env.get("AZURE_AI_FOUNDRY_API_KEY") orelse
                env.get("AZURE_INFERENCE_CREDENTIAL") orelse
                env.get("AZURE_OPENAI_API_KEY") orelse
                env.get("BADGER_API_KEY") orelse "",
            .openai => env.get("OPENAI_API_KEY") orelse env.get("BADGER_API_KEY") orelse "",
            .ollama => env.get("OLLAMA_API_KEY") orelse "",
            .custom => env.get("BADGER_API_KEY") orelse env.get("OPENAI_API_KEY") orelse env.get("OPENROUTER_API_KEY") orelse "",
        };
    }

    pub fn resolveBaseUrlFromEnv(self: ProviderPreset, env: *const std.process.Environ.Map) []const u8 {
        return switch (self) {
            .azure_foundry => env.get("AZURE_AI_FOUNDRY_ENDPOINT") orelse
                env.get("AZURE_INFERENCE_ENDPOINT") orelse
                env.get("AZURE_OPENAI_ENDPOINT") orelse
                env.get("BADGER_BASE_URL") orelse "",
            .opencode_go => env.get("OPENCODE_GO_BASE_URL") orelse self.defaultBaseUrl(),
            else => self.defaultBaseUrl(),
        };
    }

    pub fn resolveModelFromEnv(self: ProviderPreset, env: *const std.process.Environ.Map) []const u8 {
        return switch (self) {
            .azure_foundry => env.get("AZURE_AI_FOUNDRY_DEPLOYMENT") orelse
                env.get("AZURE_OPENAI_DEPLOYMENT") orelse
                self.defaultModel(),
            else => self.defaultModel(),
        };
    }
};

pub const ProviderApi = enum { chat_completions, responses };

pub const ProviderConfig = struct {
    preset: ProviderPreset = .openrouter,
    api: ProviderApi = .chat_completions,
    base_url: []const u8 = "https://openrouter.ai/api/v1",
    api_key: []const u8 = "",
    model: []const u8 = "anthropic/claude-sonnet-4.5",
    api_version: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    extra_headers: []const Header = &.{},
    max_tokens: u32 = 8192,
};

pub const ToolDef = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
};
