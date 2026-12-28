const std = @import("std");

pub fn isIgnoredWorkspaceDir(name: []const u8) bool {
    const ignored = [_][]const u8{
        ".git", ".zig-cache", "zig-out", "node_modules", ".badger", ".zagent", "target", "dist", ".next",
    };
    for (ignored) |dir| {
        if (std.mem.eql(u8, name, dir)) return true;
    }
    return false;
}

test "ignored workspace directories match exact names" {
    for ([_][]const u8{ ".git", ".zig-cache", "zig-out", "node_modules", ".badger", ".zagent", "target", "dist", ".next" }) |name| {
        try std.testing.expect(isIgnoredWorkspaceDir(name));
    }
    for ([_][]const u8{ "src", "distillery", ".gitignore", "Dist", "" }) |name| {
        try std.testing.expect(!isIgnoredWorkspaceDir(name));
    }
}
