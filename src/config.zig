const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");
const fs_atomic = @import("fs_atomic.zig");
const hooks = @import("hooks.zig");
const skill_uri = @import("skill_uri.zig");
const workspace = @import("workspace.zig");

const config_file_limit = 512 * 1024;

pub const ProviderSavedConfig = struct {
    base_url: ?[]u8 = null,
    model: ?[]u8 = null,
    api_version: ?[]u8 = null,
    deployment_apis: std.StringHashMapUnmanaged(types.ProviderApi) = .empty,

    pub fn deinit(self: *ProviderSavedConfig, gpa: std.mem.Allocator) void {
        if (self.base_url) |v| gpa.free(v);
        if (self.model) |v| gpa.free(v);
        if (self.api_version) |v| gpa.free(v);
        var deployments = self.deployment_apis.keyIterator();
        while (deployments.next()) |name| gpa.free(name.*);
        self.deployment_apis.deinit(gpa);
        self.* = .{};
    }
};

pub const ProviderConfigUpdate = struct {
    base_url: ?[]const u8 = null,
    model: ?[]const u8 = null,
    api_version: ?[]const u8 = null,
    clear_api_version: bool = false,
};

pub const ConfigLayer = enum { global, project };

pub const ConfigOrigin = struct {
    layer: ConfigLayer,
    name: []u8,
    dir: []u8,
};

pub fn Sourced(comptime T: type) type {
    return struct { origin: ConfigOrigin, value: T };
}

pub const HookConfig = struct {
    event: hooks.Event,
    command: []u8,
    matcher: ?[]u8,
};

pub const PeerProfileConfig = struct {
    name: []u8,
    system_prompt: []u8,
    model: ?[]u8,
};

pub const McpServerConfig = struct {
    pub const Transport = union(enum) {
        http: struct { url: []u8, authorization: ?[]u8, oauth: ?ConfigLayer = null },
        stdio: struct { command: []u8, args: []([]u8) },
    };

    name: []u8,
    transport: Transport,
};

pub const SkillConfig = union(enum) {
    path: []u8,
    file: struct { path: []u8, name: ?[]u8 },
    inline_skill: struct { name: []u8, body: []u8, description: []u8 },
};

fn deinitOrigin(origin: *ConfigOrigin, gpa: std.mem.Allocator) void {
    gpa.free(origin.name);
    gpa.free(origin.dir);
}

fn deinitHook(entry: *Sourced(HookConfig), gpa: std.mem.Allocator) void {
    deinitOrigin(&entry.origin, gpa);
    gpa.free(entry.value.command);
    if (entry.value.matcher) |m| gpa.free(m);
}

fn deinitPeer(entry: *Sourced(PeerProfileConfig), gpa: std.mem.Allocator) void {
    deinitOrigin(&entry.origin, gpa);
    gpa.free(entry.value.name);
    gpa.free(entry.value.system_prompt);
    if (entry.value.model) |m| gpa.free(m);
}

fn deinitMcp(entry: *Sourced(McpServerConfig), gpa: std.mem.Allocator) void {
    deinitOrigin(&entry.origin, gpa);
    gpa.free(entry.value.name);
    switch (entry.value.transport) {
        .http => |http| {
            gpa.free(http.url);
            if (http.authorization) |a| gpa.free(a);
        },
        .stdio => |stdio| {
            gpa.free(stdio.command);
            for (stdio.args) |arg| gpa.free(arg);
            gpa.free(stdio.args);
        },
    }
}

fn deinitSkill(entry: *Sourced(SkillConfig), gpa: std.mem.Allocator) void {
    deinitOrigin(&entry.origin, gpa);
    switch (entry.value) {
        .path => |path| gpa.free(path),
        .file => |file| {
            gpa.free(file.path);
            if (file.name) |name| gpa.free(name);
        },
        .inline_skill => |skill| {
            gpa.free(skill.name);
            gpa.free(skill.body);
            gpa.free(skill.description);
        },
    }
}

pub const UserConfig = struct {
    provider: ?[]u8 = null,
    base_url: ?[]u8 = null,
    model: ?[]u8 = null,
    api_version: ?[]u8 = null,
    approvals: ?bool = null,
    approval_mode: ?[]u8 = null,
    allowed_commands: std.ArrayList([]u8) = .empty,
    providers: std.StringHashMapUnmanaged(ProviderSavedConfig) = .empty,
    disabled_plugins: std.ArrayList([]u8) = .empty,
    hooks: std.ArrayList(Sourced(HookConfig)) = .empty,
    peer_profiles: std.ArrayList(Sourced(PeerProfileConfig)) = .empty,
    mcp_servers: std.ArrayList(Sourced(McpServerConfig)) = .empty,
    skills: std.ArrayList(Sourced(SkillConfig)) = .empty,
    extra_fields: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn getProviderConfig(self: *const UserConfig, preset: types.ProviderPreset) ?ProviderSavedConfig {
        return self.providers.get(preset.asString());
    }

    pub fn deploymentApi(self: *const UserConfig, preset: types.ProviderPreset, deployment: []const u8) types.ProviderApi {
        if (preset != .azure_foundry) return .chat_completions;
        const saved = self.getProviderConfig(preset) orelse return .chat_completions;
        return saved.deployment_apis.get(deployment) orelse .chat_completions;
    }

    pub fn deinit(self: *UserConfig, gpa: std.mem.Allocator) void {
        if (self.provider) |v| gpa.free(v);
        if (self.base_url) |v| gpa.free(v);
        if (self.model) |v| gpa.free(v);
        if (self.api_version) |v| gpa.free(v);
        if (self.approval_mode) |v| gpa.free(v);
        for (self.allowed_commands.items) |c| gpa.free(c);
        self.allowed_commands.deinit(gpa);
        var pit = self.providers.iterator();
        while (pit.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            entry.value_ptr.deinit(gpa);
        }
        self.providers.deinit(gpa);
        for (self.disabled_plugins.items) |name| gpa.free(name);
        self.disabled_plugins.deinit(gpa);
        for (self.hooks.items) |*entry| deinitHook(entry, gpa);
        self.hooks.deinit(gpa);
        for (self.peer_profiles.items) |*entry| deinitPeer(entry, gpa);
        self.peer_profiles.deinit(gpa);
        for (self.mcp_servers.items) |*entry| deinitMcp(entry, gpa);
        self.mcp_servers.deinit(gpa);
        for (self.skills.items) |*entry| deinitSkill(entry, gpa);
        self.skills.deinit(gpa);
        var extras = self.extra_fields.iterator();
        while (extras.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            gpa.free(entry.value_ptr.*);
        }
        self.extra_fields.deinit(gpa);
        self.* = .{};
    }
};

pub const SkillEntry = struct {
    name: []u8,
    description: []u8,
    path: []u8,
    body: []u8,

    pub fn deinit(self: *SkillEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.description);
        gpa.free(self.path);
        gpa.free(self.body);
    }
};

pub fn loadGlobalUserConfig(gpa: std.mem.Allocator, io: Io, home_dir: ?[]const u8) UserConfig {
    var cfg: UserConfig = .{};
    if (home_dir) |home| {
        const global_path = std.fmt.allocPrint(gpa, "{s}/.badger/config.json", .{home}) catch null;
        if (global_path) |gp| {
            defer gpa.free(gp);
            mergeConfigFile(gpa, io, gp, .global, &cfg) catch {};
        }
    }
    return cfg;
}

/// Global first, then project. Scalars and valid same-name MCP servers and
/// peer profiles take the later value; hooks and skills concatenate, and
/// disabled plugin names form a union. Named replacements keep their slot.
pub fn loadUserConfig(gpa: std.mem.Allocator, io: Io, home_dir: ?[]const u8) UserConfig {
    return loadUserConfigAt(gpa, io, home_dir, ".badger/config.json");
}

fn loadUserConfigAt(gpa: std.mem.Allocator, io: Io, home_dir: ?[]const u8, project_path: []const u8) UserConfig {
    var cfg = loadGlobalUserConfig(gpa, io, home_dir);
    mergeConfigFile(gpa, io, project_path, .project, &cfg) catch {};
    return cfg;
}

fn mergeConfigFile(gpa: std.mem.Allocator, io: Io, path: []const u8, layer: ConfigLayer, cfg: *UserConfig) !void {
    const content = readFileAlloc(gpa, io, path, config_file_limit) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer gpa.free(content);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, content, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidConfig;
    try mergeConfigObject(gpa, parsed.value.object, layer, std.fs.path.dirname(path) orelse ".", cfg);
}

pub fn parseConfigJson(gpa: std.mem.Allocator, json_bytes: []const u8, cfg: *UserConfig) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return;
    try mergeConfigObject(gpa, parsed.value.object, .project, ".badger", cfg);
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string and v.string.len > 0) v.string else null;
}

fn arrayField(obj: std.json.ObjectMap, key: []const u8) []const std.json.Value {
    const v = obj.get(key) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn duplicateOpt(gpa: std.mem.Allocator, value: ?[]const u8) !?[]u8 {
    return if (value) |v| try gpa.dupe(u8, v) else null;
}

fn duplicateOrigin(gpa: std.mem.Allocator, origin: ConfigOrigin) !ConfigOrigin {
    return .{
        .layer = origin.layer,
        .name = try gpa.dupe(u8, origin.name),
        .dir = try gpa.dupe(u8, origin.dir),
    };
}

fn mergeConfigObject(
    gpa: std.mem.Allocator,
    obj: std.json.ObjectMap,
    layer: ConfigLayer,
    dir: []const u8,
    cfg: *UserConfig,
) !void {
    const origin: ConfigOrigin = .{
        .layer = layer,
        .dir = try gpa.dupe(u8, dir),
        .name = try gpa.dupe(u8, if (layer == .global) "user-config" else "project-config"),
    };
    defer {
        // Each stored feature takes its own origin copy.
        gpa.free(origin.name);
        gpa.free(origin.dir);
    }
    for (arrayField(obj, "disabled_plugins")) |item| {
        if (item != .string) continue;
        for (cfg.disabled_plugins.items) |name| {
            if (std.mem.eql(u8, name, item.string)) break;
        } else try cfg.disabled_plugins.append(gpa, try gpa.dupe(u8, item.string));
    }
    for (arrayField(obj, "hooks")) |item| {
        if (item != .object) continue;
        const event = hooks.Event.fromString(stringField(item.object, "event") orelse continue) orelse continue;
        const command = stringField(item.object, "command") orelse continue;
        try cfg.hooks.append(gpa, .{ .origin = try duplicateOrigin(gpa, origin), .value = .{
            .event = event,
            .command = try gpa.dupe(u8, command),
            .matcher = try duplicateOpt(gpa, stringField(item.object, "matcher")),
        } });
    }
    for (arrayField(obj, "peer_profiles")) |item| {
        if (item != .object) continue;
        const name = stringField(item.object, "name") orelse continue;
        const value: PeerProfileConfig = .{
            .name = try gpa.dupe(u8, name),
            .system_prompt = try gpa.dupe(u8, stringField(item.object, "system_prompt") orelse continue),
            .model = try duplicateOpt(gpa, stringField(item.object, "model")),
        };
        try mergeNamed(PeerProfileConfig, gpa, &cfg.peer_profiles, origin, value);
    }
    for (arrayField(obj, "mcp_servers")) |item| {
        if (item != .object) continue;
        const name = stringField(item.object, "name") orelse continue;
        const transport: McpServerConfig.Transport = if (stringField(item.object, "url")) |url| .{ .http = .{
            .url = try gpa.dupe(u8, url),
            .authorization = try duplicateOpt(gpa, stringField(item.object, "authorization")),
            .oauth = if (stringField(item.object, "oauth")) |v| std.meta.stringToEnum(ConfigLayer, v) else null,
        } } else if (stringField(item.object, "command")) |command| blk: {
            const source_args = arrayField(item.object, "args");
            var string_count: usize = 0;
            for (source_args) |arg| {
                if (arg == .string) string_count += 1;
            }
            const args = try gpa.alloc([]u8, string_count);
            var count: usize = 0;
            errdefer {
                for (args[0..count]) |arg| gpa.free(arg);
                gpa.free(args);
            }
            for (source_args) |arg| {
                if (arg != .string) continue;
                args[count] = try gpa.dupe(u8, arg.string);
                count += 1;
            }
            break :blk .{ .stdio = .{ .command = try gpa.dupe(u8, command), .args = args[0..count] } };
        } else continue;
        try mergeNamed(McpServerConfig, gpa, &cfg.mcp_servers, origin, .{ .name = try gpa.dupe(u8, name), .transport = transport });
    }
    for (arrayField(obj, "skills")) |item| {
        const skill = try duplicateSkill(gpa, item) orelse continue;
        try cfg.skills.append(gpa, .{ .origin = try duplicateOrigin(gpa, origin), .value = skill });
    }
    try captureExtraFields(gpa, obj, cfg);

    if (obj.get("provider")) |v| if (v == .string and v.string.len > 0) {
        if (cfg.provider) |old| gpa.free(old);
        cfg.provider = try gpa.dupe(u8, v.string);
    };
    if (obj.get("base_url")) |v| if (v == .string and v.string.len > 0) {
        if (cfg.base_url) |old| gpa.free(old);
        cfg.base_url = try gpa.dupe(u8, v.string);
    };
    if (obj.get("model")) |v| if (v == .string and v.string.len > 0) {
        if (cfg.model) |old| gpa.free(old);
        cfg.model = try gpa.dupe(u8, v.string);
    };
    if (obj.get("api_version")) |v| if (v == .string and v.string.len > 0) {
        if (cfg.api_version) |old| gpa.free(old);
        cfg.api_version = try gpa.dupe(u8, v.string);
    };
    const has_explicit_mode = if (obj.get("approval_mode")) |mv| (mv == .string and mv.string.len > 0) else false;
    if (obj.get("approvals")) |v| if (v == .bool) {
        cfg.approvals = v.bool;
        if (!has_explicit_mode) {
            if (cfg.approval_mode) |old| gpa.free(old);
            cfg.approval_mode = try gpa.dupe(u8, if (v.bool) "smart" else "off");
        }
    };
    if (obj.get("approval_mode")) |v| if (v == .string and v.string.len > 0) {
        if (cfg.approval_mode) |old| gpa.free(old);
        cfg.approval_mode = try gpa.dupe(u8, v.string);
    };
    if (obj.get("allowed_commands")) |v| if (v == .array) {
        for (v.array.items) |item| {
            if (item == .string and item.string.len > 0) {
                try cfg.allowed_commands.append(gpa, try gpa.dupe(u8, item.string));
            }
        }
    };
    if (obj.get("providers")) |pv| if (pv == .object) {
        var it = pv.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .object) continue;
            const p_obj = entry.value_ptr.*.object;
            const pc = try getOrInsertProviderEntry(gpa, &cfg.providers, entry.key_ptr.*);
            if (p_obj.get("base_url")) |v| if (v == .string and v.string.len > 0) {
                try replaceOptString(gpa, &pc.base_url, v.string);
            };
            if (p_obj.get("model")) |v| if (v == .string and v.string.len > 0) {
                try replaceOptString(gpa, &pc.model, v.string);
            };
            if (p_obj.get("api_version")) |v| if (v == .string and v.string.len > 0) {
                try replaceOptString(gpa, &pc.api_version, v.string);
            };
            if (p_obj.get("deployments")) |v| if (v == .object) {
                try mergeDeploymentApis(gpa, &pc.deployment_apis, v.object);
            };
        }
    };
}

fn duplicateSkill(gpa: std.mem.Allocator, item: std.json.Value) !?SkillConfig {
    if (item == .string) return .{ .path = try gpa.dupe(u8, item.string) };
    if (item != .object) return null;
    const obj = item.object;
    if (stringField(obj, "path")) |path| return .{ .file = .{
        .path = try gpa.dupe(u8, path),
        .name = try duplicateOpt(gpa, stringField(obj, "name")),
    } };
    const name = stringField(obj, "name") orelse return null;
    const body = stringField(obj, "body") orelse return null;
    return .{ .inline_skill = .{
        .name = try gpa.dupe(u8, name),
        .body = try gpa.dupe(u8, body),
        .description = try gpa.dupe(u8, stringField(obj, "description") orelse "Plugin skill"),
    } };
}

fn captureExtraFields(gpa: std.mem.Allocator, obj: std.json.ObjectMap, cfg: *UserConfig) !void {
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (isManagedField(entry.key_ptr.*)) continue;
        const encoded = try std.json.Stringify.valueAlloc(gpa, entry.value_ptr.*, .{});
        if (cfg.extra_fields.fetchRemove(entry.key_ptr.*)) |old| {
            gpa.free(old.key);
            gpa.free(old.value);
        }
        const key = try gpa.dupe(u8, entry.key_ptr.*);
        errdefer gpa.free(key);
        try cfg.extra_fields.put(gpa, key, encoded);
    }
}

fn isManagedField(key: []const u8) bool {
    const managed = [_][]const u8{
        "provider",         "base_url",  "model",            "api_version", "approvals",     "approval_mode",
        "allowed_commands", "providers", "disabled_plugins", "hooks",       "peer_profiles", "mcp_servers",
        "skills",
    };
    for (managed) |field| if (std.mem.eql(u8, key, field)) return true;
    return false;
}

fn mergeNamed(comptime T: type, gpa: std.mem.Allocator, list: *std.ArrayList(Sourced(T)), origin: ConfigOrigin, value: T) !void {
    const entry: Sourced(T) = .{ .origin = try duplicateOrigin(gpa, origin), .value = value };
    for (list.items) |*existing| {
        if (std.mem.eql(u8, existing.value.name, value.name)) {
            if (T == PeerProfileConfig) deinitPeer(@ptrCast(existing), gpa);
            if (T == McpServerConfig) deinitMcp(@ptrCast(existing), gpa);
            existing.* = entry;
            return;
        }
    }
    try list.append(gpa, entry);
}

fn mergeDeploymentApis(gpa: std.mem.Allocator, map: *std.StringHashMapUnmanaged(types.ProviderApi), obj: std.json.ObjectMap) !void {
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (entry.key_ptr.len == 0 or entry.value_ptr.* != .object) continue;
        const field = entry.value_ptr.object.get("api") orelse continue;
        if (field != .string) continue;
        const api = std.meta.stringToEnum(types.ProviderApi, field.string) orelse continue;
        if (map.getPtr(entry.key_ptr.*)) |existing| {
            existing.* = api;
        } else {
            const name = try gpa.dupe(u8, entry.key_ptr.*);
            errdefer gpa.free(name);
            try map.put(gpa, name, api);
        }
    }
}

fn getOrInsertProviderEntry(
    gpa: std.mem.Allocator,
    map: *std.StringHashMapUnmanaged(ProviderSavedConfig),
    key: []const u8,
) !*ProviderSavedConfig {
    if (map.getPtr(key)) |existing| return existing;
    const key_dup = try gpa.dupe(u8, key);
    errdefer gpa.free(key_dup);
    try map.put(gpa, key_dup, .{});
    return map.getPtr(key_dup).?;
}

fn replaceOptString(gpa: std.mem.Allocator, slot: *?[]u8, value: []const u8) !void {
    const dup = try gpa.dupe(u8, value);
    if (slot.*) |old| gpa.free(old);
    slot.* = dup;
}

fn writeGlobalConfigFile(gpa: std.mem.Allocator, io: Io, cfg_path: []const u8, cfg: *const UserConfig) !void {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    if (cfg.provider) |p| if (p.len > 0) {
        try jw.objectField("provider");
        try jw.write(p);
    };
    if (cfg.base_url) |u| if (u.len > 0) {
        try jw.objectField("base_url");
        try jw.write(u);
    };
    if (cfg.model) |m| if (m.len > 0) {
        try jw.objectField("model");
        try jw.write(m);
    };
    if (cfg.api_version) |av| if (av.len > 0) {
        try jw.objectField("api_version");
        try jw.write(av);
    };
    if (cfg.approvals) |ap| {
        try jw.objectField("approvals");
        try jw.write(ap);
    }
    if (cfg.approval_mode) |am| if (am.len > 0) {
        try jw.objectField("approval_mode");
        try jw.write(am);
    };
    if (cfg.allowed_commands.items.len > 0) {
        try jw.objectField("allowed_commands");
        try jw.beginArray();
        for (cfg.allowed_commands.items) |cmd| {
            try jw.write(cmd);
        }
        try jw.endArray();
    }
    if (cfg.providers.count() > 0) {
        try jw.objectField("providers");
        try jw.beginObject();
        var pit = cfg.providers.iterator();
        while (pit.next()) |entry| {
            const pc = entry.value_ptr.*;
            const has_any = (pc.base_url != null and pc.base_url.?.len > 0) or
                (pc.model != null and pc.model.?.len > 0) or
                (pc.api_version != null and pc.api_version.?.len > 0) or
                pc.deployment_apis.count() > 0;
            if (!has_any) continue;
            try jw.objectField(entry.key_ptr.*);
            try jw.beginObject();
            if (pc.base_url) |u| if (u.len > 0) {
                try jw.objectField("base_url");
                try jw.write(u);
            };
            if (pc.model) |m| if (m.len > 0) {
                try jw.objectField("model");
                try jw.write(m);
            };
            if (pc.api_version) |av| if (av.len > 0) {
                try jw.objectField("api_version");
                try jw.write(av);
            };
            if (pc.deployment_apis.count() > 0) {
                try jw.objectField("deployments");
                try jw.beginObject();
                var it = pc.deployment_apis.iterator();
                while (it.next()) |deployment| {
                    try jw.objectField(deployment.key_ptr.*);
                    try jw.write(.{ .api = @tagName(deployment.value_ptr.*) });
                }
                try jw.endObject();
            }
            try jw.endObject();
        }
        try jw.endObject();
    }
    if (cfg.disabled_plugins.items.len > 0) {
        try jw.objectField("disabled_plugins");
        try jw.beginArray();
        for (cfg.disabled_plugins.items) |name| try jw.write(name);
        try jw.endArray();
    }
    if (cfg.hooks.items.len > 0) {
        try jw.objectField("hooks");
        try jw.beginArray();
        for (cfg.hooks.items) |entry| {
            try jw.beginObject();
            try jw.objectField("event");
            try jw.write(entry.value.event.asString());
            try jw.objectField("command");
            try jw.write(entry.value.command);
            if (entry.value.matcher) |matcher| {
                try jw.objectField("matcher");
                try jw.write(matcher);
            }
            try jw.endObject();
        }
        try jw.endArray();
    }
    if (cfg.peer_profiles.items.len > 0) {
        try jw.objectField("peer_profiles");
        try jw.beginArray();
        for (cfg.peer_profiles.items) |entry| {
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(entry.value.name);
            try jw.objectField("system_prompt");
            try jw.write(entry.value.system_prompt);
            if (entry.value.model) |model| {
                try jw.objectField("model");
                try jw.write(model);
            }
            try jw.endObject();
        }
        try jw.endArray();
    }
    if (cfg.mcp_servers.items.len > 0) {
        try jw.objectField("mcp_servers");
        try jw.beginArray();
        for (cfg.mcp_servers.items) |entry| {
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(entry.value.name);
            switch (entry.value.transport) {
                .http => |http| {
                    try jw.objectField("url");
                    try jw.write(http.url);
                    if (http.authorization) |auth| {
                        try jw.objectField("authorization");
                        try jw.write(auth);
                    } else if (http.oauth) |scope| {
                        try jw.objectField("oauth");
                        try jw.write(@tagName(scope));
                    }
                },
                .stdio => |stdio| {
                    try jw.objectField("command");
                    try jw.write(stdio.command);
                    try jw.objectField("args");
                    try jw.beginArray();
                    for (stdio.args) |arg| try jw.write(arg);
                    try jw.endArray();
                },
            }
            try jw.endObject();
        }
        try jw.endArray();
    }
    if (cfg.skills.items.len > 0) {
        try jw.objectField("skills");
        try jw.beginArray();
        for (cfg.skills.items) |entry| switch (entry.value) {
            .path => |path| try jw.write(path),
            .file => |file| {
                try jw.beginObject();
                try jw.objectField("path");
                try jw.write(file.path);
                if (file.name) |name| {
                    try jw.objectField("name");
                    try jw.write(name);
                }
                try jw.endObject();
            },
            .inline_skill => |skill| {
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(skill.name);
                try jw.objectField("body");
                try jw.write(skill.body);
                try jw.objectField("description");
                try jw.write(skill.description);
                try jw.endObject();
            },
        };
        try jw.endArray();
    }
    var extras = cfg.extra_fields.iterator();
    while (extras.next()) |entry| {
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, entry.value_ptr.*, .{});
        defer parsed.deinit();
        try jw.objectField(entry.key_ptr.*);
        try jw.write(parsed.value);
    }
    try jw.endObject();
    try aw.writer.writeByte('\n');
    try writeConfigFileAtomic(gpa, io, cfg_path, aw.written());
}

fn writeConfigFileAtomic(gpa: std.mem.Allocator, io: Io, cfg_path: []const u8, content: []const u8) !void {
    try fs_atomic.writeFileAtomic(gpa, io, cfg_path, content, .{ .mode = 0o600 });
}

fn readConfigObjectForUpdate(arena: std.mem.Allocator, io: Io, path: []const u8) !std.json.ObjectMap {
    const raw = readFileAlloc(arena, io, path, config_file_limit) catch |err| switch (err) {
        error.FileNotFound => return .empty,
        else => return err,
    };
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
    return if (value == .object) value.object else error.InvalidConfig;
}

fn getOrCreateJsonObject(arena: std.mem.Allocator, parent: *std.json.ObjectMap, key: []const u8) !*std.json.ObjectMap {
    if (parent.getPtr(key)) |value| {
        if (value.* == .null) value.* = .{ .object = .empty };
        if (value.* == .object) return &value.object;
        return error.InvalidConfig;
    }
    try parent.put(arena, key, .{ .object = .empty });
    return &(parent.getPtr(key).?.object);
}

fn setJsonString(arena: std.mem.Allocator, obj: *std.json.ObjectMap, key: []const u8, value: []const u8) !void {
    try obj.put(arena, key, .{ .string = value });
}

fn removeJsonField(obj: *std.json.ObjectMap, key: []const u8) void {
    _ = obj.*.fetchOrderedRemove(key);
}

fn writeUpdatedConfigObject(gpa: std.mem.Allocator, io: Io, path: []const u8, root_obj: std.json.ObjectMap) !void {
    const out_json = try std.json.Stringify.valueAlloc(gpa, std.json.Value{ .object = root_obj }, .{ .whitespace = .indent_2 });
    defer gpa.free(out_json);
    try writeConfigFileAtomic(gpa, io, path, out_json);
}

fn updateGlobalConfigDocument(
    gpa: std.mem.Allocator,
    io: Io,
    cfg_path: []const u8,
    provider_cfg: types.ProviderConfig,
    approvals: ?bool,
    approval_mode: ?[]const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_obj = try readConfigObjectForUpdate(arena, io, cfg_path);

    try setJsonString(arena, &root_obj, "provider", provider_cfg.preset.asString());
    if (provider_cfg.base_url.len > 0) {
        try setJsonString(arena, &root_obj, "base_url", provider_cfg.base_url);
    } else {
        removeJsonField(&root_obj, "base_url");
    }
    if (provider_cfg.model.len > 0) {
        try setJsonString(arena, &root_obj, "model", provider_cfg.model);
    } else {
        removeJsonField(&root_obj, "model");
    }
    if (provider_cfg.api_version) |api_version| {
        if (api_version.len > 0) {
            try setJsonString(arena, &root_obj, "api_version", api_version);
        } else {
            removeJsonField(&root_obj, "api_version");
        }
    } else {
        removeJsonField(&root_obj, "api_version");
    }
    if (approvals) |value| try root_obj.put(arena, "approvals", .{ .bool = value });
    if (approval_mode) |value| if (value.len > 0) try setJsonString(arena, &root_obj, "approval_mode", value);

    const providers = try getOrCreateJsonObject(arena, &root_obj, "providers");
    const saved = try getOrCreateJsonObject(arena, providers, provider_cfg.preset.asString());
    if (provider_cfg.base_url.len > 0) try setJsonString(arena, saved, "base_url", provider_cfg.base_url);
    if (provider_cfg.model.len > 0) try setJsonString(arena, saved, "model", provider_cfg.model);
    if (provider_cfg.api_version) |api_version| {
        if (api_version.len > 0) {
            try setJsonString(arena, saved, "api_version", api_version);
        } else {
            removeJsonField(saved, "api_version");
        }
    } else {
        removeJsonField(saved, "api_version");
    }

    try writeUpdatedConfigObject(gpa, io, cfg_path, root_obj);
}

fn updateProviderConfigDocument(
    gpa: std.mem.Allocator,
    io: Io,
    cfg_path: []const u8,
    preset: types.ProviderPreset,
    upd: ProviderConfigUpdate,
    set_active: bool,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_obj = try readConfigObjectForUpdate(arena, io, cfg_path);
    const providers = try getOrCreateJsonObject(arena, &root_obj, "providers");
    const saved = try getOrCreateJsonObject(arena, providers, preset.asString());

    if (upd.base_url) |value| if (value.len > 0) try setJsonString(arena, saved, "base_url", value);
    if (upd.model) |value| if (value.len > 0) try setJsonString(arena, saved, "model", value);
    if (upd.clear_api_version) {
        removeJsonField(saved, "api_version");
    } else if (upd.api_version) |value| if (value.len > 0) {
        try setJsonString(arena, saved, "api_version", value);
    };

    if (set_active) {
        try setJsonString(arena, &root_obj, "provider", preset.asString());
        if (saved.get("base_url")) |value| {
            if (value == .string and value.string.len > 0) {
                try setJsonString(arena, &root_obj, "base_url", value.string);
            } else if (preset.defaultBaseUrl().len > 0) {
                try setJsonString(arena, &root_obj, "base_url", preset.defaultBaseUrl());
            }
        } else if (preset.defaultBaseUrl().len > 0) {
            try setJsonString(arena, &root_obj, "base_url", preset.defaultBaseUrl());
        }
        if (saved.get("model")) |value| {
            if (value == .string and value.string.len > 0) {
                try setJsonString(arena, &root_obj, "model", value.string);
            } else {
                try setJsonString(arena, &root_obj, "model", preset.defaultModel());
            }
        } else {
            try setJsonString(arena, &root_obj, "model", preset.defaultModel());
        }
        if (saved.get("api_version")) |value| {
            if (value == .string and value.string.len > 0) {
                try setJsonString(arena, &root_obj, "api_version", value.string);
            } else {
                removeJsonField(&root_obj, "api_version");
            }
        } else {
            removeJsonField(&root_obj, "api_version");
        }
    }

    try writeUpdatedConfigObject(gpa, io, cfg_path, root_obj);
}

/// Persists non-secret active runtime settings (provider, base_url, model, api_version, approvals)
/// into `~/.badger/config.json` while keeping `providers.<preset>` in sync and preserving
/// other saved providers and `allowed_commands`. Never writes API keys.
pub fn saveGlobalConfig(
    gpa: std.mem.Allocator,
    io: Io,
    home_dir: ?[]const u8,
    provider_cfg: types.ProviderConfig,
    approvals: ?bool,
    approval_mode: ?[]const u8,
) !void {
    const home = home_dir orelse return;
    const dir_path = try std.fmt.allocPrint(gpa, "{s}/.badger", .{home});
    defer gpa.free(dir_path);
    try Io.Dir.cwd().createDirPath(io, dir_path);

    const cfg_path = try std.fmt.allocPrint(gpa, "{s}/.badger/config.json", .{home});
    defer gpa.free(cfg_path);

    try updateGlobalConfigDocument(gpa, io, cfg_path, provider_cfg, approvals, approval_mode);
}

/// Persists non-secret per-provider parameters (endpoint, deployment/model, api_version)
/// into `~/.badger/config.json` under `providers.<preset>`, optionally setting that provider
/// as the active top-level provider. API keys are stored separately via `auth.saveApiKey`.
pub fn saveProviderConfig(
    gpa: std.mem.Allocator,
    io: Io,
    home_dir: ?[]const u8,
    preset: types.ProviderPreset,
    upd: ProviderConfigUpdate,
    set_active: bool,
) !void {
    const home = home_dir orelse return;
    const dir_path = try std.fmt.allocPrint(gpa, "{s}/.badger", .{home});
    defer gpa.free(dir_path);
    try Io.Dir.cwd().createDirPath(io, dir_path);

    const cfg_path = try std.fmt.allocPrint(gpa, "{s}/.badger/config.json", .{home});
    defer gpa.free(cfg_path);

    try updateProviderConfigDocument(gpa, io, cfg_path, preset, upd, set_active);
}

pub const PwdApprovals = struct {
    approval_mode: ?[]u8 = null,
    allow_workspace_edits: bool = false,
    allowed_commands: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *PwdApprovals, gpa: std.mem.Allocator) void {
        if (self.approval_mode) |v| gpa.free(v);
        for (self.allowed_commands.items) |cmd| gpa.free(cmd);
        self.allowed_commands.deinit(gpa);
    }
};

fn resolvePwdKey(gpa: std.mem.Allocator, io: Io, cwd: []const u8) ![:0]u8 {
    const probe = if (cwd.len > 0) cwd else ".";
    return Io.Dir.cwd().realPathFileAlloc(io, probe, gpa) catch gpa.dupeSentinel(u8, probe, 0);
}

const MAX_APPROVALS_FILE_BYTES: usize = 16 * 1024 * 1024;

/// Loads saved approval rules for the current workspace directory (`pwd`) from `~/.badger/approvals.json`.
pub fn loadPwdApprovals(gpa: std.mem.Allocator, io: Io, home_dir: ?[]const u8, cwd: []const u8) !PwdApprovals {
    var out: PwdApprovals = .{};
    errdefer out.deinit(gpa);

    const home = home_dir orelse return out;
    const path = try std.fmt.allocPrint(gpa, "{s}/.badger/approvals.json", .{home});
    defer gpa.free(path);

    const content = readFileAlloc(gpa, io, path, MAX_APPROVALS_FILE_BYTES) catch return out;
    defer gpa.free(content);

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, content, .{}) catch return out;
    defer parsed.deinit();
    if (parsed.value != .object) return out;

    const key = try resolvePwdKey(gpa, io, cwd);
    defer gpa.free(key);

    const entry = parsed.value.object.get(key) orelse return out;
    if (entry != .object) return out;
    const obj = entry.object;

    if (obj.get("approval_mode")) |v| if (v == .string and v.string.len > 0) {
        out.approval_mode = try gpa.dupe(u8, v.string);
    };
    if (obj.get("allow_workspace_edits")) |v| if (v == .bool) {
        out.allow_workspace_edits = v.bool;
    };
    if (obj.get("allowed_commands")) |v| if (v == .array) {
        for (v.array.items) |item| {
            if (item == .string and item.string.len > 0) {
                try out.allowed_commands.append(gpa, try gpa.dupe(u8, item.string));
            }
        }
    };

    return out;
}

pub const PwdApprovalUpdate = struct {
    set_mode: ?[]const u8 = null,
    set_workspace_edits: ?bool = null,
    add_command: ?[]const u8 = null,
    clear_rules: bool = false,
};

/// Applies a targeted read-modify-write update to `cwd`'s entry in `~/.badger/approvals.json`.
/// Preserves other directories' entries in the snapshot and merges existing commands for `cwd`.
/// Writes `approval_mode` only when explicitly set. Concurrent updates can replace one another.
pub fn updatePwdApprovals(
    gpa: std.mem.Allocator,
    io: Io,
    home_dir: ?[]const u8,
    cwd: []const u8,
    upd: PwdApprovalUpdate,
) !void {
    const home = home_dir orelse return;
    const dir_path = try std.fmt.allocPrint(gpa, "{s}/.badger", .{home});
    defer gpa.free(dir_path);
    try Io.Dir.cwd().createDirPath(io, dir_path);

    const path = try std.fmt.allocPrint(gpa, "{s}/.badger/approvals.json", .{home});
    defer gpa.free(path);

    const key = try resolvePwdKey(gpa, io, cwd);
    defer gpa.free(key);

    const existing_bytes: ?[]u8 = readFileAlloc(gpa, io, path, MAX_APPROVALS_FILE_BYTES) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (existing_bytes) |b| gpa.free(b);

    var existing_parsed: ?std.json.Parsed(std.json.Value) = if (existing_bytes) |b| blk: {
        const trimmed = std.mem.trim(u8, b, " \t\r\n");
        if (trimmed.len == 0) break :blk null;
        break :blk try std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{});
    } else null;
    defer if (existing_parsed) |*p| p.deinit();
    if (existing_parsed) |ep| {
        if (ep.value != .object) return error.InvalidApprovalsFile;
    }

    var current: PwdApprovals = .{};
    defer current.deinit(gpa);
    if (existing_parsed) |ep| {
        if (ep.value.object.get(key)) |entry| {
            if (entry == .object) {
                const obj = entry.object;
                if (obj.get("approval_mode")) |v| if (v == .string and v.string.len > 0) {
                    current.approval_mode = try gpa.dupe(u8, v.string);
                };
                if (obj.get("allow_workspace_edits")) |v| if (v == .bool) {
                    current.allow_workspace_edits = v.bool;
                };
                if (obj.get("allowed_commands")) |v| if (v == .array) {
                    for (v.array.items) |item| {
                        if (item == .string and item.string.len > 0) {
                            try current.allowed_commands.append(gpa, try gpa.dupe(u8, item.string));
                        }
                    }
                };
            }
        }
    }

    if (upd.clear_rules) {
        current.allow_workspace_edits = false;
        for (current.allowed_commands.items) |cmd| gpa.free(cmd);
        current.allowed_commands.clearRetainingCapacity();
    }
    if (upd.set_mode) |m| {
        const new_mode: ?[]u8 = if (m.len > 0) try gpa.dupe(u8, m) else null;
        if (current.approval_mode) |old| gpa.free(old);
        current.approval_mode = new_mode;
    }
    if (upd.set_workspace_edits) |we| {
        current.allow_workspace_edits = we;
    }
    if (upd.add_command) |cmd_raw| {
        const trimmed = std.mem.trim(u8, cmd_raw, " \t");
        if (trimmed.len > 0) {
            var exists = false;
            for (current.allowed_commands.items) |existing_cmd| {
                if (std.mem.eql(u8, existing_cmd, trimmed)) {
                    exists = true;
                    break;
                }
            }
            if (!exists) {
                try current.allowed_commands.append(gpa, try gpa.dupe(u8, trimmed));
            }
        }
    }

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();

    if (existing_parsed) |ep| {
        var it = ep.value.object.iterator();
        while (it.next()) |kv| {
            if (std.mem.eql(u8, kv.key_ptr.*, key)) continue;
            try jw.objectField(kv.key_ptr.*);
            try jw.write(kv.value_ptr.*);
        }
    }

    const has_mode = if (current.approval_mode) |am| am.len > 0 else false;
    if (has_mode or current.allow_workspace_edits or current.allowed_commands.items.len > 0) {
        try jw.objectField(key);
        try jw.beginObject();
        if (current.approval_mode) |am| {
            if (am.len > 0) {
                try jw.objectField("approval_mode");
                try jw.write(am);
            }
        }
        try jw.objectField("allow_workspace_edits");
        try jw.write(current.allow_workspace_edits);
        if (current.allowed_commands.items.len > 0) {
            try jw.objectField("allowed_commands");
            try jw.beginArray();
            for (current.allowed_commands.items) |cmd| {
                if (cmd.len > 0) try jw.write(cmd);
            }
            try jw.endArray();
        }
        try jw.endObject();
    }

    try jw.endObject();
    try aw.writer.writeByte('\n');

    try fs_atomic.writeFileAtomic(gpa, io, path, aw.written(), .{});
}

/// Auto-loads `~/.badger/AGENTS.md`, `AGENTS.md`, and `BADGER.md` into a combined prompt appendix.
pub fn loadWorkspaceInstructions(gpa: std.mem.Allocator, io: Io, home_dir: ?[]const u8) !?[]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var found_any = false;

    if (home_dir) |home| {
        const global_agents = try std.fmt.allocPrint(gpa, "{s}/.badger/AGENTS.md", .{home});
        defer gpa.free(global_agents);
        if (readFileAlloc(gpa, io, global_agents, 32 * 1024)) |txt| {
            defer gpa.free(txt);
            const trimmed = std.mem.trim(u8, txt, " \t\r\n");
            if (trimmed.len > 0) {
                try aw.writer.print("\n\n# Global Instructions (~/.badger/AGENTS.md)\n{s}", .{trimmed});
                found_any = true;
            }
        } else |_| {}
    }

    const local_files = [_][]const u8{ "AGENTS.md", "BADGER.md" };
    for (local_files) |fname| {
        if (readFileAlloc(gpa, io, fname, 32 * 1024)) |txt| {
            defer gpa.free(txt);
            const trimmed = std.mem.trim(u8, txt, " \t\r\n");
            if (trimmed.len > 0) {
                try aw.writer.print("\n\n# Project Instructions ({s})\n{s}", .{ fname, trimmed });
                found_any = true;
            }
        } else |_| {}
    }

    if (!found_any) return null;
    return try aw.toOwnedSlice();
}

/// Discovers SKILL.md skills in precedence order: `.badger/skills/`, `.agents/skills/`,
/// `~/.badger/skills/`, `~/.agents/skills/`, then built-in skills.
pub fn discoverSkills(gpa: std.mem.Allocator, io: Io, home_dir: ?[]const u8) !std.ArrayList(SkillEntry) {
    var skills: std.ArrayList(SkillEntry) = .empty;
    errdefer {
        for (skills.items) |*s| s.deinit(gpa);
        skills.deinit(gpa);
    }

    scanSkillsDir(gpa, io, ".badger/skills", &skills) catch {};
    scanSkillsDir(gpa, io, ".agents/skills", &skills) catch {};
    if (home_dir) |home| {
        for ([_][]const u8{ ".badger/skills", ".agents/skills" }) |relative_dir| {
            const global_dir = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ home, relative_dir });
            defer gpa.free(global_dir);
            scanSkillsDir(gpa, io, global_dir, &skills) catch {};
        }
    }

    // Built-in default skills (only added if not overridden by workspace/global skill)
    const bundled = skill_uri.badger_plugins;
    appendBuiltinSkill(gpa, bundled.name, bundled.uri, bundled.content, &skills) catch {};

    return skills;
}

fn appendBuiltinSkill(
    gpa: std.mem.Allocator,
    fallback_name: []const u8,
    virtual_path: []const u8,
    content: []const u8,
    out: *std.ArrayList(SkillEntry),
) !void {
    var parsed = try parseSkillMarkdown(gpa, fallback_name, virtual_path, content);
    for (out.items) |existing| {
        if (std.mem.eql(u8, existing.name, parsed.name)) {
            parsed.deinit(gpa);
            return;
        }
    }
    try out.append(gpa, parsed);
}

fn scanSkillsDir(gpa: std.mem.Allocator, io: Io, root: []const u8, out: *std.ArrayList(SkillEntry)) !void {
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const skill_path = try std.fmt.allocPrint(gpa, "{s}/{s}/SKILL.md", .{ root, entry.name });
        defer gpa.free(skill_path);

        const content = readFileAlloc(gpa, io, skill_path, 64 * 1024) catch continue;
        defer gpa.free(content);

        var parsed = try parseSkillMarkdown(gpa, entry.name, skill_path, content);
        // Deduplicate by skill name (project-local wins over global)
        var exists = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing.name, parsed.name)) {
                exists = true;
                break;
            }
        }
        if (exists) {
            parsed.deinit(gpa);
        } else {
            try out.append(gpa, parsed);
        }
    }
}

pub fn parseSkillMarkdown(
    gpa: std.mem.Allocator,
    fallback_name: []const u8,
    path: []const u8,
    content: []const u8,
) !SkillEntry {
    var name: []const u8 = fallback_name;
    var desc: []const u8 = "Workspace skill";
    var body: []const u8 = std.mem.trim(u8, content, " \t\r\n");

    // Parse YAML-style frontmatter only when the opening marker occupies a line.
    // Requiring a line break avoids treating content such as `---draft` as metadata.
    var opening_ok = false;
    if (std.mem.startsWith(u8, body, "---")) {
        var marker_end: usize = 3;
        while (marker_end < body.len and (body[marker_end] == ' ' or body[marker_end] == '\t')) : (marker_end += 1) {}
        opening_ok = marker_end == body.len or body[marker_end] == '\n' or body[marker_end] == '\r';
    }
    if (opening_ok) {
        const after_first = body[3..];
        // A closing marker must also be a complete line; otherwise a body line
        // like `---not-a-delimiter` would be mistaken for the terminator.
        var closing: ?usize = null;
        var search_from: usize = 0;
        while (std.mem.indexOfPos(u8, after_first, search_from, "\n---")) |idx| {
            var marker_end = idx + 4;
            while (marker_end < after_first.len and
                (after_first[marker_end] == ' ' or after_first[marker_end] == '\t')) : (marker_end += 1)
            {}
            if (marker_end == after_first.len or
                after_first[marker_end] == '\n' or
                after_first[marker_end] == '\r')
            {
                closing = idx;
                break;
            }
            search_from = idx + 1;
        }
        if (closing) |end_idx| {
            const fm = after_first[0..end_idx];
            var lines = std.mem.splitScalar(u8, fm, '\n');
            while (lines.next()) |raw_line| {
                const line = std.mem.trim(u8, raw_line, " \t\r");
                if (std.mem.startsWith(u8, line, "name:")) {
                    const v = std.mem.trim(u8, line["name:".len..], " \t\"'");
                    if (v.len > 0) name = v;
                } else if (std.mem.startsWith(u8, line, "description:")) {
                    const v = std.mem.trim(u8, line["description:".len..], " \t\"'");
                    if (v.len > 0) desc = v;
                }
            }
            const rest_start = end_idx + 4;
            if (rest_start < after_first.len) {
                body = std.mem.trim(u8, after_first[rest_start..], " \t\r\n");
            }
        }
    }

    return .{
        .name = try gpa.dupe(u8, name),
        .description = try gpa.dupe(u8, desc),
        .path = try gpa.dupe(u8, path),
        .body = try gpa.dupe(u8, body),
    };
}

/// Recursively collects workspace-relative file paths for `@` autocomplete.
pub fn scanWorkspaceFiles(gpa: std.mem.Allocator, io: Io, max_files: usize) !std.ArrayList([]u8) {
    var files: std.ArrayList([]u8) = .empty;
    errdefer {
        for (files.items) |f| gpa.free(f);
        files.deinit(gpa);
    }
    try walkWorkspaceDir(gpa, io, "", &files, max_files, 0);
    std.mem.sort([]u8, files.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return files;
}

fn walkWorkspaceDir(
    gpa: std.mem.Allocator,
    io: Io,
    rel_dir: []const u8,
    out: *std.ArrayList([]u8),
    max_files: usize,
    depth: usize,
) !void {
    if (out.items.len >= max_files or depth > 6) return;
    const open_path = if (rel_dir.len == 0) "." else rel_dir;
    var dir = Io.Dir.cwd().openDir(io, open_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (out.items.len >= max_files) break;
        if (entry.kind == .directory) {
            if (workspace.isIgnoredWorkspaceDir(entry.name)) continue;
            const sub = if (rel_dir.len == 0)
                try gpa.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel_dir, entry.name });
            defer gpa.free(sub);
            try walkWorkspaceDir(gpa, io, sub, out, max_files, depth + 1);
        } else if (entry.kind == .file) {
            const fp = if (rel_dir.len == 0)
                try gpa.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel_dir, entry.name });
            try out.append(gpa, fp);
        }
    }
}

pub fn readFileAlloc(gpa: std.mem.Allocator, io: Io, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    _ = try reader.interface.streamRemaining(&aw.writer);
    if (aw.written().len > max_bytes) {
        const sliced = try gpa.dupe(u8, aw.written()[0..max_bytes]);
        aw.deinit();
        return sliced;
    }
    return try aw.toOwnedSlice();
}

/// Builds a system prompt block listing discovered Agent Skills (progressive disclosure:
/// name, description, and SKILL.md path) plus the full body of any skills explicitly requested via `--skill`.
pub fn buildSkillsSystemPrompt(
    gpa: std.mem.Allocator,
    skills: []const SkillEntry,
    requested_names: []const []const u8,
) !?[]u8 {
    if (skills.len == 0) return null;
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();

    try aw.writer.writeAll("# Available Agent Skills\nUse `read_file` on a skill's SKILL.md path when relevant:\n");
    for (skills) |sk| {
        if (sk.description.len > 0) {
            try aw.writer.print("- `{s}` ({s}): {s}\n", .{ sk.name, sk.path, sk.description });
        } else {
            try aw.writer.print("- `{s}` ({s})\n", .{ sk.name, sk.path });
        }
    }

    for (requested_names) |req| {
        for (skills) |sk| {
            if (std.ascii.eqlIgnoreCase(sk.name, req)) {
                try aw.writer.print("\n<skill name=\"{s}\">\n{s}\n</skill>\n", .{ sk.name, sk.body });
                break;
            }
        }
    }

    return try aw.toOwnedSlice();
}

pub fn upsertMcpServerInConfig(
    gpa: std.mem.Allocator,
    io: Io,
    config_path: []const u8,
    name: []const u8,
    url: ?[]const u8,
    auth_header: ?[]const u8,
    command: ?[]const u8,
    args: []const []const u8,
    oauth_scope: ?ConfigLayer,
) !void {
    if (std.fs.path.dirname(config_path)) |dir| {
        if (dir.len > 0) Io.Dir.cwd().createDirPath(io, dir) catch {};
    }

    const existing = readFileAlloc(gpa, io, config_path, config_file_limit) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (existing) |e| gpa.free(e);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var root_obj: std.json.ObjectMap = .empty;
    if (existing) |raw| {
        const val = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
        if (val != .object) return error.InvalidConfig;
        root_obj = val.object;
    }

    var servers_arr = std.json.Array.init(arena);
    if (root_obj.get("mcp_servers")) |sv| {
        if (sv == .array) {
            for (sv.array.items) |item| {
                if (item == .object) {
                    if (item.object.get("name")) |nv| {
                        if (nv == .string and std.mem.eql(u8, nv.string, name)) continue;
                    }
                }
                try servers_arr.append(item);
            }
        }
    }

    var entry: std.json.ObjectMap = .empty;
    try entry.put(arena, "name", .{ .string = name });
    if (url) |u| {
        try entry.put(arena, "url", .{ .string = u });
        if (auth_header) |ah| {
            try entry.put(arena, "authorization", .{ .string = ah });
        } else if (oauth_scope) |scope| {
            try entry.put(arena, "oauth", .{ .string = @tagName(scope) });
        }
    } else if (command) |cmd| {
        try entry.put(arena, "command", .{ .string = cmd });
        var args_arr = std.json.Array.init(arena);
        for (args) |a| try args_arr.append(.{ .string = a });
        try entry.put(arena, "args", .{ .array = args_arr });
    }
    try servers_arr.append(.{ .object = entry });
    try root_obj.put(arena, "mcp_servers", .{ .array = servers_arr });

    const out_json = try std.json.Stringify.valueAlloc(gpa, std.json.Value{ .object = root_obj }, .{ .whitespace = .indent_2 });
    defer gpa.free(out_json);

    try writeConfigFileAtomic(gpa, io, config_path, out_json);
}

pub const RemovedMcpConfig = struct {
    removed: bool = false,
    oauth_urls: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *RemovedMcpConfig, gpa: std.mem.Allocator) void {
        for (self.oauth_urls.items) |url| gpa.free(url);
        self.oauth_urls.deinit(gpa);
    }
};

/// Report credential URLs from the exact entries removed, and only after the
/// config write succeeds. The caller owns all returned URLs.
pub fn removeMcpServerFromConfig(
    gpa: std.mem.Allocator,
    io: Io,
    config_path: []const u8,
    name: []const u8,
    scope: ConfigLayer,
) !RemovedMcpConfig {
    const existing = readFileAlloc(gpa, io, config_path, config_file_limit) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer gpa.free(existing);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, existing, .{});
    if (parsed != .object) return error.InvalidConfig;
    var root_obj = parsed.object;

    const sv = root_obj.get("mcp_servers") orelse return .{};
    if (sv != .array) return error.InvalidConfig;

    var result: RemovedMcpConfig = .{};
    errdefer result.deinit(gpa);
    var next_arr = std.json.Array.init(arena);
    for (sv.array.items) |item| {
        if (item == .object and std.mem.eql(u8, stringField(item.object, "name") orelse "", name)) remove_entry: {
            const marker = if (stringField(item.object, "oauth")) |v| std.meta.stringToEnum(ConfigLayer, v) else null;
            // At HOME, the project and global config share a file. Do not
            // remove an OAuth entry from the other scope even in that case.
            if (marker != null and marker != scope) break :remove_entry;
            if (marker == scope and stringField(item.object, "authorization") == null) {
                if (stringField(item.object, "url")) |url| {
                    const owned = try gpa.dupe(u8, url);
                    errdefer gpa.free(owned);
                    try result.oauth_urls.append(gpa, owned);
                }
            }
            result.removed = true;
            continue;
        }
        try next_arr.append(item);
    }
    if (!result.removed) return result;

    try root_obj.put(arena, "mcp_servers", .{ .array = next_arr });
    const out_json = try std.json.Stringify.valueAlloc(gpa, std.json.Value{ .object = root_obj }, .{ .whitespace = .indent_2 });
    defer gpa.free(out_json);

    try writeConfigFileAtomic(gpa, io, config_path, out_json);
    return result;
}

test "parseConfigJson parses provider, model, base_url, approvals" {
    const gpa = std.testing.allocator;
    var cfg: UserConfig = .{};
    defer cfg.deinit(gpa);

    try parseConfigJson(gpa,
        \\{"provider":"opencode-go","model":"kimi-k2.5","base_url":"https://opencode.ai/inference/go/openai/v1","approvals":false}
    , &cfg);

    try std.testing.expectEqualStrings("opencode-go", cfg.provider.?);
    try std.testing.expectEqualStrings("kimi-k2.5", cfg.model.?);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/openai/v1", cfg.base_url.?);
    try std.testing.expectEqual(false, cfg.approvals.?);
}

test "parseConfigJson parses approval_mode and allowed_commands" {
    const gpa = std.testing.allocator;
    var cfg: UserConfig = .{};
    defer cfg.deinit(gpa);

    try parseConfigJson(gpa,
        \\{"approval_mode":"smart","allowed_commands":["zig build","npm test"]}
    , &cfg);

    try std.testing.expectEqualStrings("smart", cfg.approval_mode.?);
    try std.testing.expectEqual(@as(usize, 2), cfg.allowed_commands.items.len);
    try std.testing.expectEqualStrings("zig build", cfg.allowed_commands.items[0]);
    try std.testing.expectEqualStrings("npm test", cfg.allowed_commands.items[1]);
}

test "project approvals: true overrides global approval_mode: off" {
    const gpa = std.testing.allocator;
    var cfg: UserConfig = .{};
    defer cfg.deinit(gpa);

    try parseConfigJson(gpa, "{\"approval_mode\":\"off\"}", &cfg);
    try std.testing.expectEqualStrings("off", cfg.approval_mode.?);

    try parseConfigJson(gpa, "{\"approvals\":true}", &cfg);
    try std.testing.expectEqual(true, cfg.approvals.?);
    try std.testing.expectEqualStrings("smart", cfg.approval_mode.?);
}

test "saveGlobalConfig preserves existing allowed_commands" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fake_home = "/tmp/badger-config-save-test";
    Io.Dir.cwd().deleteTree(io, fake_home) catch {};
    defer Io.Dir.cwd().deleteTree(io, fake_home) catch {};

    try Io.Dir.cwd().createDirPath(io, "/tmp/badger-config-save-test/.badger");
    {
        var f = try Io.Dir.cwd().createFile(io, "/tmp/badger-config-save-test/.badger/config.json", .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"allowed_commands\":[\"zig build\",\"npm test\"]}\n");
    }

    const pcfg = types.ProviderConfig{
        .preset = .openrouter,
        .base_url = "https://openrouter.ai/api/v1",
        .model = "anthropic/claude-sonnet-4.6",
        .api_key = "",
    };
    try saveGlobalConfig(gpa, io, fake_home, pcfg, true, "smart");

    var reloaded: UserConfig = .{};
    defer reloaded.deinit(gpa);
    try mergeConfigFile(gpa, io, "/tmp/badger-config-save-test/.badger/config.json", .global, &reloaded);
    try std.testing.expectEqual(@as(usize, 2), reloaded.allowed_commands.items.len);
    try std.testing.expectEqualStrings("zig build", reloaded.allowed_commands.items[0]);
    try std.testing.expectEqualStrings("npm test", reloaded.allowed_commands.items[1]);
}

test "provider saves preserve malformed existing global config" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(home);
    try tmp.dir.createDirPath(io, ".badger");
    const malformed = "{\"mcp_servers\":[,]}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = ".badger/config.json", .data = malformed });
    const path = try std.fmt.allocPrint(gpa, "{s}/.badger/config.json", .{home});
    defer gpa.free(path);

    if (saveGlobalConfig(gpa, io, home, .{
        .preset = .openrouter,
        .base_url = "https://example.test/v1",
        .model = "model",
    }, null, null)) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
    const after_global = try readFileAlloc(gpa, io, path, config_file_limit);
    defer gpa.free(after_global);
    try std.testing.expectEqualStrings(malformed, after_global);

    if (saveProviderConfig(gpa, io, home, .openrouter, .{ .model = "model" }, true)) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
    const after_provider = try readFileAlloc(gpa, io, path, config_file_limit);
    defer gpa.free(after_provider);
    try std.testing.expectEqualStrings(malformed, after_provider);
}

test "provider saves treat null provider containers as absent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(home);
    try tmp.dir.createDirPath(io, ".badger");
    const path = try std.fmt.allocPrint(gpa, "{s}/.badger/config.json", .{home});
    defer gpa.free(path);

    try tmp.dir.writeFile(io, .{ .sub_path = ".badger/config.json", .data = "{\"providers\":null}" });
    try saveGlobalConfig(gpa, io, home, .{
        .preset = .openrouter,
        .base_url = "https://example.test/v1",
        .model = "model",
    }, null, null);
    {
        const raw = try readFileAlloc(gpa, io, path, config_file_limit);
        defer gpa.free(raw);
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw, .{});
        defer parsed.deinit();
        const providers = parsed.value.object.get("providers").?.object;
        try std.testing.expectEqualStrings("model", providers.get("openrouter").?.object.get("model").?.string);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = ".badger/config.json", .data = "{\"providers\":{\"openrouter\":null}}" });
    try saveProviderConfig(gpa, io, home, .openrouter, .{ .model = "saved-model" }, true);
    {
        const raw = try readFileAlloc(gpa, io, path, config_file_limit);
        defer gpa.free(raw);
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw, .{});
        defer parsed.deinit();
        const active = parsed.value.object.get("providers").?.object.get("openrouter").?.object;
        try std.testing.expectEqualStrings("saved-model", active.get("model").?.string);
    }
}

test "MCP config arguments allocate only string values" {
    const gpa = std.testing.allocator;
    var cfg: UserConfig = .{};
    defer cfg.deinit(gpa);
    try parseConfigJson(gpa,
        \\{"mcp_servers":[{"name":"mixed","command":"server","args":[1,"kept",true,null]}]}
    , &cfg);
    try std.testing.expectEqual(@as(usize, 1), cfg.mcp_servers.items.len);
    switch (cfg.mcp_servers.items[0].value.transport) {
        .stdio => |stdio| {
            try std.testing.expectEqual(@as(usize, 1), stdio.args.len);
            try std.testing.expectEqualStrings("kept", stdio.args[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "updatePwdApprovals and loadPwdApprovals isolate rules per workspace directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const base = "/tmp/badger-pwd-approvals-test";
    const fake_home = "/tmp/badger-pwd-approvals-test/home";
    const dir_a = "/tmp/badger-pwd-approvals-test/proj-a";
    const dir_b = "/tmp/badger-pwd-approvals-test/proj-b";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    try Io.Dir.cwd().createDirPath(io, fake_home);
    try Io.Dir.cwd().createDirPath(io, dir_a);
    try Io.Dir.cwd().createDirPath(io, dir_b);
    try Io.Dir.cwd().symLink(io, dir_a, "/tmp/badger-pwd-approvals-test/proj-a-link", .{ .is_directory = true });

    // Adding a command prefix or workspace edit merges without freezing approval_mode
    try updatePwdApprovals(gpa, io, fake_home, dir_a, .{ .add_command = "zig build" });
    try updatePwdApprovals(gpa, io, fake_home, dir_a, .{ .add_command = "npm test" });
    try updatePwdApprovals(gpa, io, fake_home, dir_a, .{ .set_workspace_edits = true });

    try updatePwdApprovals(gpa, io, fake_home, dir_b, .{ .set_mode = "strict" });
    try updatePwdApprovals(gpa, io, fake_home, dir_b, .{ .add_command = "cargo test" });

    // Loading via symlink alias of proj-a resolves to the same canonical pwd entry
    var loaded_a = try loadPwdApprovals(gpa, io, fake_home, "/tmp/badger-pwd-approvals-test/proj-a-link");
    defer loaded_a.deinit(gpa);
    try std.testing.expect(loaded_a.approval_mode == null);
    try std.testing.expect(loaded_a.allow_workspace_edits);
    try std.testing.expectEqual(@as(usize, 2), loaded_a.allowed_commands.items.len);
    try std.testing.expectEqualStrings("zig build", loaded_a.allowed_commands.items[0]);
    try std.testing.expectEqualStrings("npm test", loaded_a.allowed_commands.items[1]);

    // proj-b has its own independent rules and explicit mode
    var loaded_b = try loadPwdApprovals(gpa, io, fake_home, dir_b);
    defer loaded_b.deinit(gpa);
    try std.testing.expectEqualStrings("strict", loaded_b.approval_mode.?);
    try std.testing.expect(!loaded_b.allow_workspace_edits);
    try std.testing.expectEqual(@as(usize, 1), loaded_b.allowed_commands.items.len);
    try std.testing.expectEqualStrings("cargo test", loaded_b.allowed_commands.items[0]);

    // Clearing proj-a preserves proj-b and leaves approval_mode unset
    try updatePwdApprovals(gpa, io, fake_home, dir_a, .{ .clear_rules = true });
    var cleared_a = try loadPwdApprovals(gpa, io, fake_home, dir_a);
    defer cleared_a.deinit(gpa);
    try std.testing.expect(cleared_a.approval_mode == null);
    try std.testing.expect(!cleared_a.allow_workspace_edits);
    try std.testing.expectEqual(@as(usize, 0), cleared_a.allowed_commands.items.len);

    var still_b = try loadPwdApprovals(gpa, io, fake_home, dir_b);
    defer still_b.deinit(gpa);
    try std.testing.expectEqualStrings("strict", still_b.approval_mode.?);
    try std.testing.expectEqual(@as(usize, 1), still_b.allowed_commands.items.len);
    try std.testing.expectEqualStrings("cargo test", still_b.allowed_commands.items[0]);
}

test "parseSkillMarkdown parses YAML frontmatter and body" {
    const gpa = std.testing.allocator;
    var s = try parseSkillMarkdown(gpa, "fallback", ".badger/skills/zig-review/SKILL.md",
        \\---
        \\name: zig-review
        \\description: Audit Zig allocator lifetimes and error paths
        \\---
        \\Check every `errdefer` and `defer` pair carefully.
    );
    defer s.deinit(gpa);

    try std.testing.expectEqualStrings("zig-review", s.name);
    try std.testing.expectEqualStrings("Audit Zig allocator lifetimes and error paths", s.description);
    try std.testing.expectEqualStrings("Check every `errdefer` and `defer` pair carefully.", s.body);
}

test "parseSkillMarkdown requires complete frontmatter delimiters" {
    const gpa = std.testing.allocator;
    var s = try parseSkillMarkdown(gpa, "fallback", "SKILL.md", "---draft\nname: wrong\n---\nBody");
    defer s.deinit(gpa);
    try std.testing.expectEqualStrings("fallback", s.name);
    try std.testing.expectEqualStrings("---draft\nname: wrong\n---\nBody", s.body);

    var s2 = try parseSkillMarkdown(gpa, "fallback", "SKILL.md", "---\nname: parsed\n---not-a-delimiter\nBody");
    defer s2.deinit(gpa);
    try std.testing.expectEqualStrings("fallback", s2.name);
    try std.testing.expectEqualStrings("---\nname: parsed\n---not-a-delimiter\nBody", s2.body);

    var s3 = try parseSkillMarkdown(gpa, "fallback", "SKILL.md", "--- \t\nname: spaced\n---\t\nBody");
    defer s3.deinit(gpa);
    try std.testing.expectEqualStrings("spaced", s3.name);
    try std.testing.expectEqualStrings("Body", s3.body);
}

test "discoverSkills ships built-in badger-plugins skill by default" {
    const gpa = std.testing.allocator;
    var skills = try discoverSkills(gpa, std.testing.io, null);
    defer {
        for (skills.items) |*s| s.deinit(gpa);
        skills.deinit(gpa);
    }

    var found = false;
    for (skills.items) |s| {
        if (std.mem.eql(u8, s.name, "badger-plugins")) {
            found = true;
            try std.testing.expect(std.mem.indexOf(u8, s.body, "ui/custom") != null);
            try std.testing.expect(std.mem.indexOf(u8, s.body, "/reload") != null);
        }
    }
    try std.testing.expect(found);
}

test "discoverSkills includes home .agents skills after home .badger skills" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(home);

    for ([_][]const u8{
        ".agents/skills/global-agents-test",
        ".agents/skills/global-shared-test",
        ".badger/skills/global-shared-test",
    }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        const path = try std.fmt.allocPrint(gpa, "{s}/SKILL.md", .{dir});
        defer gpa.free(path);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = dir });
    }

    var skills = try discoverSkills(gpa, io, home);
    defer {
        for (skills.items) |*s| s.deinit(gpa);
        skills.deinit(gpa);
    }

    for ([_][]const u8{ ".agents/skills/global-agents-test", ".badger/skills/global-shared-test" }) |dir| {
        var count: usize = 0;
        for (skills.items) |s| {
            if (!std.mem.eql(u8, s.name, std.fs.path.basename(dir))) continue;
            count += 1;
            try std.testing.expectEqualStrings(dir, s.body);
        }
        try std.testing.expectEqual(@as(usize, 1), count);
    }
}

test "deployment API settings merge by exact Azure deployment name" {
    const gpa = std.testing.allocator;
    var cfg: UserConfig = .{};
    defer cfg.deinit(gpa);
    try parseConfigJson(gpa,
        \\{"providers":{"azure-foundry":{"deployments":{
        \\  "prod-assistant":{"api":"responses"}, "staging":{"api":"responses"}
        \\}}}}
    , &cfg);
    try parseConfigJson(gpa,
        \\{"providers":{"azure-foundry":{"deployments":{
        \\  "staging":{"api":"chat_completions"}, "unknown":{"api":"invalid"}
        \\}}}}
    , &cfg);
    try std.testing.expectEqual(.responses, cfg.deploymentApi(.azure_foundry, "prod-assistant"));
    try std.testing.expectEqual(.chat_completions, cfg.deploymentApi(.azure_foundry, "staging"));
    try std.testing.expectEqual(.chat_completions, cfg.deploymentApi(.azure_foundry, "gpt-6-2-sol"));
    try std.testing.expectEqual(.chat_completions, cfg.deploymentApi(.azure_foundry, "unknown"));
    try std.testing.expectEqual(.chat_completions, cfg.deploymentApi(.openai, "prod-assistant"));
}

test "saving provider settings keeps deployment and MCP configuration" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fake_home = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(fake_home);
    try tmp.dir.createDirPath(io, ".badger");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".badger/config.json",
        .data =
        \\{
        \\  "providers":{"azure-foundry":{"x-provider":true,"deployments":{"prod-assistant":{"api":"responses","x-deployment":true}}}},
        \\  "disabled_plugins":["peers"],
        \\  "hooks":[{"event":"pre_tool","command":"true","matcher":"read_file","x-hook":true},{"event":42,"x-skipped":true}],
        \\  "peer_profiles":[{"name":"reviewer","system_prompt":"Review this","model":"keep-model","x-peer":true},{"name":42,"x-skipped":true}],
        \\  "mcp_servers":[{"name":"keep","command":"keep-command","args":["keep-arg"],"x-owner":"team"},{"name":42,"x-skipped":true}],
        \\  "skills":["./skills",{"name":"inline","body":"Keep this"},42],
        \\  "extension":{"keep":true}
        \\}
        ,
    });

    const path = try std.fmt.allocPrint(gpa, "{s}/.badger/config.json", .{fake_home});
    defer gpa.free(path);
    try upsertMcpServerInConfig(gpa, io, path, "local", null, null, "mcp-demo", &.{"arg with spaces"}, null);
    try upsertMcpServerInConfig(gpa, io, path, "remote", "https://example.test/mcp", "Bearer test-token", null, &.{}, null);

    try saveProviderConfig(gpa, io, fake_home, .azure_foundry, .{
        .base_url = "https://my-foundry.openai.azure.com",
        .model = "gpt-4.1",
        .api_version = "2024-10-21",
    }, true);

    try saveProviderConfig(gpa, io, fake_home, .openai, .{
        .base_url = "https://api.openai.com/v1",
        .model = "gpt-4o",
    }, false);

    // Hot-swapping active model on azure_foundry updates providers.azure-foundry too
    try saveGlobalConfig(gpa, io, fake_home, .{
        .preset = .azure_foundry,
        .base_url = "https://my-foundry.openai.azure.com",
        .model = "gpt-5",
        .api_version = "2024-10-21",
    }, null, null);

    // Hot-swapping active provider to openrouter preserves azure_foundry & openai entries
    try saveGlobalConfig(gpa, io, fake_home, .{
        .preset = .openrouter,
        .base_url = "https://openrouter.ai/api/v1",
        .model = "anthropic/claude-sonnet-4.5",
    }, null, null);

    var reloaded = loadUserConfig(gpa, io, fake_home);
    defer reloaded.deinit(gpa);

    try std.testing.expectEqualStrings("openrouter", reloaded.provider.?);
    const az = reloaded.getProviderConfig(.azure_foundry).?;
    try std.testing.expectEqualStrings("https://my-foundry.openai.azure.com", az.base_url.?);
    try std.testing.expectEqualStrings("gpt-5", az.model.?);
    try std.testing.expectEqualStrings("2024-10-21", az.api_version.?);
    try std.testing.expectEqual(.responses, reloaded.deploymentApi(.azure_foundry, "prod-assistant"));

    const oa = reloaded.getProviderConfig(.openai).?;
    try std.testing.expectEqualStrings("gpt-4o", oa.model.?);

    const raw = try readFileAlloc(gpa, io, path, config_file_limit);
    defer gpa.free(raw);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("peers", root.get("disabled_plugins").?.array.items[0].string);
    try std.testing.expectEqualStrings("read_file", root.get("hooks").?.array.items[0].object.get("matcher").?.string);
    try std.testing.expect(root.get("hooks").?.array.items[0].object.get("x-hook").?.bool);
    try std.testing.expect(root.get("hooks").?.array.items[1].object.get("x-skipped").?.bool);
    try std.testing.expectEqualStrings("keep-model", root.get("peer_profiles").?.array.items[0].object.get("model").?.string);
    try std.testing.expect(root.get("peer_profiles").?.array.items[0].object.get("x-peer").?.bool);
    try std.testing.expect(root.get("peer_profiles").?.array.items[1].object.get("x-skipped").?.bool);
    try std.testing.expectEqualStrings("./skills", root.get("skills").?.array.items[0].string);
    try std.testing.expect(root.get("skills").?.array.items[2] == .integer);
    try std.testing.expect(root.get("extension").?.object.get("keep").?.bool);
    const deployment = root.get("providers").?.object.get("azure-foundry").?.object;
    try std.testing.expect(deployment.get("x-provider").?.bool);
    try std.testing.expect(deployment.get("deployments").?.object.get("prod-assistant").?.object.get("x-deployment").?.bool);
    const configured = root.get("mcp_servers").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), configured.len);
    try std.testing.expectEqualStrings("keep-command", configured[0].object.get("command").?.string);
    try std.testing.expectEqualStrings("team", configured[0].object.get("x-owner").?.string);
    try std.testing.expect(configured[1].object.get("x-skipped").?.bool);
    try std.testing.expectEqualStrings("mcp-demo", configured[2].object.get("command").?.string);
    try std.testing.expectEqualStrings("arg with spaces", configured[2].object.get("args").?.array.items[0].string);
    try std.testing.expectEqualStrings("https://example.test/mcp", configured[3].object.get("url").?.string);
    try std.testing.expectEqualStrings("Bearer test-token", configured[3].object.get("authorization").?.string);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw, "\"disabled_plugins\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw, "\"hooks\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw, "\"peer_profiles\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw, "\"skills\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw, "\"mcp_servers\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw, "\"extension\""));
}

test "loadUserConfig merges global then project with named project precedence" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, ".badger");
    try tmp.dir.createDirPath(io, "project/.badger");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".badger/config.json",
        .data =
        \\{"model":"global-model","disabled_plugins":["one"],"hooks":[{"event":"pre_turn","command":"global"}],
        \\ "peer_profiles":[{"name":"reviewer","system_prompt":"global"}],
        \\ "mcp_servers":[{"name":"same","command":"global"},{"name":"global-only","command":"global-only"}]}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/.badger/config.json",
        .data =
        \\{"model":"project-model","disabled_plugins":["two"],"hooks":[{"event":"post_turn","command":"project"}],
        \\ "peer_profiles":[{"name":"reviewer","system_prompt":"project"}],
        \\ "mcp_servers":[{"name":"same","command":"project"},{"name":"project-only","command":"project-only"}]}
        ,
    });
    const project_path = try std.fmt.allocPrint(gpa, "{s}/project/.badger/config.json", .{root});
    defer gpa.free(project_path);

    var cfg = loadUserConfigAt(gpa, io, root, project_path);
    defer cfg.deinit(gpa);

    try std.testing.expectEqualStrings("project-model", cfg.model.?);
    try std.testing.expectEqual(@as(usize, 2), cfg.disabled_plugins.items.len);
    try std.testing.expectEqual(@as(usize, 2), cfg.hooks.items.len);
    try std.testing.expectEqual(@as(usize, 1), cfg.peer_profiles.items.len);
    try std.testing.expectEqualStrings("project", cfg.peer_profiles.items[0].value.system_prompt);
    try std.testing.expectEqual(@as(usize, 3), cfg.mcp_servers.items.len);
    try std.testing.expectEqualStrings("project", cfg.mcp_servers.items[0].value.transport.stdio.command);
}
