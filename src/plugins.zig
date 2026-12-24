const std = @import("std");
const Io = std.Io;
const hooks = @import("hooks.zig");
const mcp = @import("mcp.zig");

pub const PeerProfile = struct {
    name: []u8,
    system_prompt: []u8,
    model: ?[]u8 = null,

    pub fn deinit(self: *PeerProfile, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.system_prompt);
        if (self.model) |m| gpa.free(m);
    }
};

pub const LoadedPlugin = struct {
    name: []u8,
    version: []u8,
    description: []u8,
    path: []u8,

    pub fn deinit(self: *LoadedPlugin, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.version);
        gpa.free(self.description);
        gpa.free(self.path);
    }
};

pub const PluginManager = struct {
    gpa: std.mem.Allocator,
    io: Io,
    plugins: std.ArrayList(LoadedPlugin) = .empty,
    peer_profiles: std.ArrayList(PeerProfile) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io) PluginManager {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *PluginManager) void {
        for (self.plugins.items) |*p| p.deinit(self.gpa);
        self.plugins.deinit(self.gpa);
        for (self.peer_profiles.items) |*pp| pp.deinit(self.gpa);
        self.peer_profiles.deinit(self.gpa);
    }

    /// Loads `.zagent/config.json` (if present) and scans `.zagent/plugins/*/plugin.json`
    /// plus `~/.zagent/plugins/*/plugin.json`.
    pub fn loadAll(
        self: *PluginManager,
        hook_reg: *hooks.HookRegistry,
        mcp_mgr: *mcp.McpManager,
        home_dir: ?[]const u8,
    ) !void {
        // 1. Project-local config
        self.loadManifestFile(".zagent/config.json", "project-config", hook_reg, mcp_mgr, false) catch {};

        // 2. Project-local plugins: .zagent/plugins/<name>/plugin.json
        self.scanPluginsDir(".zagent/plugins", hook_reg, mcp_mgr) catch {};

        // 3. User-global plugins: ~/.zagent/plugins/<name>/plugin.json
        if (home_dir) |home| {
            const global_cfg = std.fmt.allocPrint(self.gpa, "{s}/.zagent/config.json", .{home}) catch return;
            defer self.gpa.free(global_cfg);
            self.loadManifestFile(global_cfg, "user-config", hook_reg, mcp_mgr, false) catch {};

            const global_plugins = std.fmt.allocPrint(self.gpa, "{s}/.zagent/plugins", .{home}) catch return;
            defer self.gpa.free(global_plugins);
            self.scanPluginsDir(global_plugins, hook_reg, mcp_mgr) catch {};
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
            if (entry.kind != .directory) continue;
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
        const ver_str = getStr(root, "version") orelse "0.1.0";
        const desc_str = getStr(root, "description") orelse "";

        if (record_plugin) {
            try self.plugins.append(self.gpa, .{
                .name = try self.gpa.dupe(u8, name_str),
                .version = try self.gpa.dupe(u8, ver_str),
                .description = try self.gpa.dupe(u8, desc_str),
                .path = try self.gpa.dupe(u8, path),
            });
        }

        // Register lifecycle hooks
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
                for (pp_v.array.items) |p_item| {
                    if (p_item != .object) continue;
                    const pname = getStr(p_item.object, "name") orelse continue;
                    const sp = getStr(p_item.object, "system_prompt") orelse continue;
                    const model = getStr(p_item.object, "model");
                    try self.peer_profiles.append(self.gpa, .{
                        .name = try self.gpa.dupe(u8, pname),
                        .system_prompt = try self.gpa.dupe(u8, sp),
                        .model = if (model) |m| try self.gpa.dupe(u8, m) else null,
                    });
                }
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
    }

    pub fn findPeerProfile(self: *const PluginManager, name: []const u8) ?PeerProfile {
        for (self.peer_profiles.items) |pp| {
            if (std.mem.eql(u8, pp.name, name)) return pp;
        }
        return null;
    }
};

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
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
