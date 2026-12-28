const std = @import("std");

pub const badger_plugins = .{
    .name = "badger-plugins",
    .uri = "builtin://skills/badger-plugins/SKILL.md",
    .content = @embedFile("builtin_skills/badger-plugins/SKILL.md"),
};

pub const PluginLookup = struct {
    context: *const anyopaque,
    find: *const fn (*const anyopaque, []const u8) ?[]const u8,
};

pub const Resolution = union(enum) {
    file,
    builtin: ?[]const u8,
    plugin: ?[]const u8,
};

/// Resolve virtual skill paths before opening any file. An unknown virtual
/// path is still virtual; it must not fall through to a filesystem lookup.
pub fn resolve(path: []const u8, plugins: ?PluginLookup) Resolution {
    if (std.mem.startsWith(u8, path, "builtin://")) {
        return .{ .builtin = if (std.mem.eql(u8, path, badger_plugins.uri)) badger_plugins.content else null };
    }
    if (std.mem.startsWith(u8, path, "plugin://")) {
        return .{ .plugin = if (plugins) |lookup| lookup.find(lookup.context, path) else null };
    }
    return .file;
}
