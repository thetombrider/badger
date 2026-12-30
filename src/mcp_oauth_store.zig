const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const oauth = @import("mcp_oauth.zig");
const fs_atomic = @import("fs_atomic.zig");

const dirname = "mcp-credentials";
pub const Scope = enum { project, global };
pub const Account = [64]u8;

/// Bind credentials to a scope root, connection name, and exact resource URL. Do not
/// accept an account identifier from configuration. A copied project config cannot
/// activate another project's credentials, even if it names the same resource.
pub fn account(gpa: Allocator, io: Io, scope: Scope, root: []const u8, name: []const u8, resource: []const u8) !Account {
    _ = try oauth.resourceUri(resource);
    const real = try Io.Dir.cwd().realPathFileAlloc(io, root, gpa);
    defer gpa.free(real);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_][]const u8{ @tagName(scope), real, name, resource }) |part| {
        if (std.mem.indexOfScalar(u8, part, 0) != null) return error.InvalidMcpCredentialAccount;
        hash.update(part);
        hash.update("\x00");
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

fn openStore(io: Io, home: ?[]const u8, create: bool) !Io.Dir {
    const h = home orelse return error.MissingHomeDir;
    if (!std.fs.path.isAbsolute(h)) return error.InvalidMcpCredentialHome;
    var parent = try Io.Dir.cwd().openDir(io, h, .{});
    defer parent.close(io);
    if (create) parent.createDir(io, ".badger", .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var badger = try parent.openDir(io, ".badger", .{ .follow_symlinks = false });
    defer badger.close(io);
    if ((try badger.stat(io)).permissions.toMode() & 0o022 != 0) return error.UnsafeMcpCredentialDirectory;
    if (create) badger.createDir(io, dirname, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir = try badger.openDir(io, dirname, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    if ((try dir.stat(io)).permissions.toMode() & 0o777 != 0o700) return error.UnsafeMcpCredentialDirectory;
    return dir;
}

pub fn load(gpa: Allocator, io: Io, home: ?[]const u8, key: Account) ?[]u8 {
    var dir = openStore(io, home, false) catch return null;
    defer dir.close(io);
    const file = dir.openFile(io, &key, .{ .follow_symlinks = false, .allow_directory = false }) catch return null;
    defer file.close(io);
    const details = file.stat(io) catch return null;
    if (details.kind != .file or details.permissions.toMode() & 0o777 != 0o600) return null;
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    const token = reader.interface.allocRemaining(gpa, .limited(oauth.max_token)) catch return null;
    if (oauth.validToken(token)) return token;
    gpa.free(token);
    return null;
}

pub fn save(gpa: Allocator, io: Io, home: ?[]const u8, key: Account, token: []const u8) !void {
    if (!oauth.validToken(token)) return error.InvalidOAuthTokenResponse;
    var dir = try openStore(io, home, true);
    defer dir.close(io);
    try fs_atomic.writeFileAtomicAt(gpa, io, dir, &key, token, .{ .mode = 0o600, .sync = true });
}

/// Returns false only if there was no local credential to remove.
pub fn remove(io: Io, home: ?[]const u8, key: Account) !bool {
    var dir = openStore(io, home, false) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer dir.close(io);
    dir.deleteFile(io, &key) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}
