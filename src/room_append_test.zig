const std = @import("std");
const session = @import("session.zig");

const Worker = struct {
    session_root: []const u8,
    bodies: []const []const u8,
    start: *std.Io.Event,
    ready: std.Io.Event = .unset,
    result: anyerror!void = {},

    fn run(self: *Worker) void {
        const io = std.testing.io;
        self.ready.set(io);
        self.start.waitUncancelable(io);
        for (self.bodies) |body| {
            session.appendRoomMessageAt(std.testing.allocator, io, self.session_root, "peer", "room", body) catch |err| {
                self.result = err;
                return;
            };
        }
    }
};

test "concurrent room appends persist every message exactly once as JSONL" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const session_root = root_buffer[0..root_len];

    const worker_count = 8;
    const messages_per_worker = 32;
    const message_count = worker_count * messages_per_worker;
    var buffers: [message_count][64]u8 = undefined;
    var bodies: [message_count][]const u8 = undefined;
    var missing = std.StringHashMap(void).init(gpa);
    defer missing.deinit();
    for (&buffers, &bodies, 0..) |*buffer, *body, id| {
        body.* = try std.fmt.bufPrint(buffer, "message {d}\nwith \"quotes\"", .{id});
        try missing.putNoClobber(body.*, {});
    }

    var start: std.Io.Event = .unset;
    var workers: [worker_count]Worker = undefined;
    {
        var threads: [worker_count]std.Thread = undefined;
        var spawned: usize = 0;
        defer {
            // Release and join even if a later thread fails to spawn.
            start.set(io);
            for (threads[0..spawned]) |thread| thread.join();
        }
        for (&workers, &threads, 0..) |*worker, *thread, i| {
            worker.* = .{
                .session_root = session_root,
                .bodies = bodies[i * messages_per_worker ..][0..messages_per_worker],
                .start = &start,
            };
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
            spawned += 1;
        }
        for (&workers) |*worker| worker.ready.waitUncancelable(io);
    }
    for (&workers) |*worker| try worker.result;

    // Read the raw file: the room loader can skip malformed lines.
    const raw = try tmp.dir.readFileAlloc(io, "room.jsonl", gpa, .limited(1024 * 1024));
    defer gpa.free(raw);
    try std.testing.expect(std.mem.endsWith(u8, raw, "\n"));
    var lines = std.mem.splitScalar(u8, raw[0 .. raw.len - 1], '\n');
    const Entry = struct { ts: i64, from: []const u8, to: []const u8, body: []const u8 };
    var line_count: usize = 0;
    while (lines.next()) |line| {
        const parsed = std.json.parseFromSlice(Entry, gpa, line, .{}) catch |err| {
            std.debug.print("invalid room.jsonl record on line {d}: {s}\n", .{ line_count + 1, @errorName(err) });
            return err;
        };
        defer parsed.deinit();
        try std.testing.expectEqualStrings("peer", parsed.value.from);
        try std.testing.expectEqualStrings("room", parsed.value.to);
        if (!missing.remove(parsed.value.body)) {
            std.debug.print("duplicate or unexpected room message: {s}\n", .{parsed.value.body});
            return error.TestUnexpectedResult;
        }
        line_count += 1;
    }
    try std.testing.expectEqual(@as(usize, message_count), line_count);
}
