const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

var temp_seq: std.atomic.Value(u64) = .init(0);

pub const Options = struct {
    /// Exact mode for the replacement. Null uses the default creation mode and umask.
    mode: ?std.posix.mode_t = null,
    /// Sync the file before rename. Does not sync the parent directory.
    sync: bool = false,
};

/// Publish a complete replacement with a same-directory rename. Concurrent
/// writers are last-rename-wins; this does not coordinate read-modify-write updates.
pub fn writeFileAtomic(gpa: std.mem.Allocator, io: Io, path: []const u8, data: []const u8, options: Options) !void {
    return writeFileAtomicAt(gpa, io, .cwd(), path, data, options);
}

pub fn writeFileAtomicAt(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8, data: []const u8, options: Options) !void {
    const pid = if (builtin.os.tag == .linux) std.os.linux.getpid() else std.c.getpid();
    const permissions: Io.File.Permissions = if (options.mode) |mode| .fromMode(mode) else .default_file;

    while (true) {
        const seq = temp_seq.fetchAdd(1, .monotonic);
        const temp_path = try std.fmt.allocPrint(gpa, "{s}.tmp.{d}.{d}", .{ path, pid, seq });
        defer gpa.free(temp_path);

        // A reused PID can encounter an old temp file. Never follow or clean up
        // an entry we did not create.
        const file = dir.createFile(io, temp_path, .{
            .exclusive = true,
            .permissions = permissions,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        errdefer dir.deleteFile(io, temp_path) catch {};
        {
            defer file.close(io);
            if (options.mode != null) try file.setPermissions(io, permissions);
            try file.writeStreamingAll(io, data);
            if (options.sync) try file.sync(io);
        }
        return dir.rename(temp_path, dir, path, io);
    }
}

test "concurrent replacements publish only complete JSON without leaving temp files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/target.json", .{tmp.sub_path});
    defer gpa.free(path);

    const payloads = [_][]const u8{
        "{\"data\":\"" ++ @as([64 * 1024]u8, @splat('a')) ++ "\"}\n",
        "{\"data\":\"" ++ @as([73 * 1024]u8, @splat('b')) ++ "\"}\n",
        "{\"data\":\"" ++ @as([89 * 1024]u8, @splat('c')) ++ "\"}\n",
        "{\"data\":\"" ++ @as([101 * 1024]u8, @splat('d')) ++ "\"}\n",
    };
    try writeFileAtomic(gpa, io, path, payloads[0], .{});

    const Writer = struct {
        path: []const u8,
        data: []const u8,
        start: *Io.Event,
        remaining: *std.atomic.Value(usize),
        result: anyerror!void = {},

        fn run(self: *@This()) void {
            defer _ = self.remaining.fetchSub(1, .monotonic);
            self.result = self.writeMany();
        }

        fn writeMany(self: *@This()) !void {
            try self.start.wait(io);
            for (0..100) |_| try writeFileAtomic(gpa, io, self.path, self.data, .{});
        }
    };

    var start: Io.Event = .unset;
    var remaining: std.atomic.Value(usize) = .init(payloads.len);
    var writers: [payloads.len]Writer = undefined;
    {
        var threads: [payloads.len]std.Thread = undefined;
        var spawned: usize = 0;
        defer {
            start.set(io);
            for (threads[0..spawned]) |thread| thread.join();
        }
        for (&writers, &threads, payloads) |*writer, *thread, data| {
            writer.* = .{ .path = path, .data = data, .start = &start, .remaining = &remaining };
            thread.* = try std.Thread.spawn(.{}, Writer.run, .{writer});
            spawned += 1;
        }
        start.set(io);
        while (true) {
            const actual = try tmp.dir.readFileAlloc(io, "target.json", gpa, .limited(128 * 1024));
            defer gpa.free(actual);
            // Matching a full known JSON document also detects mixed or truncated writes.
            for (payloads) |data| {
                if (std.mem.eql(u8, data, actual)) break;
            } else return error.IncompleteJsonSnapshot;
            if (remaining.load(.monotonic) == 0) break;
        }
    }
    for (writers) |writer| try writer.result;

    var it = tmp.dir.iterate();
    const entry = (try it.next(io)) orelse return error.MissingTarget;
    try std.testing.expectEqualStrings("target.json", entry.name);
    try std.testing.expect(try it.next(io) == null);
}

test "failed replacement leaves the destination intact and removes the temp file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "target", .default_dir);
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/target", .{tmp.sub_path});
    defer gpa.free(path);

    try std.testing.expectError(error.IsDir, writeFileAtomic(gpa, io, path, "{}", .{}));
    var it = tmp.dir.iterate();
    const entry = (try it.next(io)) orelse return error.MissingTarget;
    try std.testing.expectEqualStrings("target", entry.name);
    try std.testing.expectEqual(.directory, entry.kind);
    try std.testing.expect(try it.next(io) == null);
}

test "private replacement installs mode 0600 without writing through a symlink" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "original.json", .data = "{\"original\":true}" });
    try tmp.dir.symLink(io, "original.json", "target.json", .{});
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/target.json", .{tmp.sub_path});
    defer gpa.free(path);

    try writeFileAtomic(gpa, io, path, "{}", .{ .mode = 0o600, .sync = true });
    const stat = try tmp.dir.statFile(io, "target.json", .{ .follow_symlinks = false });
    try std.testing.expectEqual(.file, stat.kind);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    const original = try tmp.dir.readFileAlloc(io, "original.json", gpa, .limited(64));
    defer gpa.free(original);
    try std.testing.expectEqualStrings("{\"original\":true}", original);
}
