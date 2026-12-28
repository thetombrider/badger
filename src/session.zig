const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");

pub const SessionInfo = struct {
    id: []u8,
    message_count: usize,
    room_count: usize = 0,

    pub fn deinit(self: *SessionInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
    }
};

pub const RoomEntry = struct {
    ts: i64,
    from: []u8,
    to: []u8,
    body: []u8,

    pub fn deinit(self: *RoomEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.from);
        gpa.free(self.to);
        gpa.free(self.body);
    }
};

pub fn generateSessionId(gpa: std.mem.Allocator, io: Io) ![]u8 {
    const ts = Io.Clock.real.now(io);
    const secs: i64 = @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
    const sub: u32 = @intCast(@mod(ts.nanoseconds, std.time.ns_per_s));
    return std.fmt.allocPrint(gpa, "s-{d}-{x:0>6}", .{ secs, sub & 0xffffff });
}

fn sessionsRootPath() []const u8 {
    return ".badger/sessions";
}

pub fn sessionDirPath(gpa: std.mem.Allocator, session_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ sessionsRootPath(), session_id });
}

pub fn sessionBusDirPath(gpa: std.mem.Allocator, session_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}/bus", .{ sessionsRootPath(), session_id });
}

pub fn roomFilePath(gpa: std.mem.Allocator, session_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}/room.jsonl", .{ sessionsRootPath(), session_id });
}

pub fn agentFilePath(gpa: std.mem.Allocator, session_id: []const u8, agent_name: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}/agents/{s}.jsonl", .{ sessionsRootPath(), session_id, agent_name });
}

fn roomRootPath(gpa: std.mem.Allocator, session_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}/room-root", .{ sessionsRootPath(), session_id });
}

pub fn saveRoomRoot(gpa: std.mem.Allocator, io: Io, session_id: []const u8, root: []const u8) !void {
    const dir = try sessionDirPath(gpa, session_id);
    defer gpa.free(dir);
    try Io.Dir.cwd().createDirPath(io, dir);

    const path = try roomRootPath(gpa, session_id);
    defer gpa.free(path);
    const stamp = Io.Clock.real.now(io).nanoseconds;
    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp.{d}", .{ path, stamp });
    defer gpa.free(tmp);
    errdefer Io.Dir.cwd().deleteFile(io, tmp) catch {};
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = root });
    try Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), path, io);
}

pub fn loadRoomRoot(gpa: std.mem.Allocator, io: Io, session_id: []const u8) !?[]u8 {
    const path = try roomRootPath(gpa, session_id);
    defer gpa.free(path);

    const raw = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer gpa.free(raw);
    const root = std.mem.trim(u8, raw, " \t\r\n");
    if (root.len == 0) return null;
    return try gpa.dupe(u8, root);
}

pub fn appendRoomMessage(
    gpa: std.mem.Allocator,
    io: Io,
    session_id: []const u8,
    from: []const u8,
    to: []const u8,
    body: []const u8,
) !void {
    const root = try sessionDirPath(gpa, session_id);
    defer gpa.free(root);
    try appendRoomMessageAt(gpa, io, root, from, to, body);
}

pub fn appendRoomMessageAt(
    gpa: std.mem.Allocator,
    io: Io,
    session_root: []const u8,
    from: []const u8,
    to: []const u8,
    body: []const u8,
) !void {
    try Io.Dir.cwd().createDirPath(io, session_root);
    const path = try std.fs.path.join(gpa, &.{ session_root, "room.jsonl" });
    defer gpa.free(path);

    const ts: i64 = @intCast(@divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("ts");
    try jw.write(ts);
    try jw.objectField("from");
    try jw.write(from);
    try jw.objectField("to");
    try jw.write(to);
    try jw.objectField("body");
    try jw.write(body);
    try jw.endObject();
    try aw.writer.writeByte('\n');

    try appendLineToFile(path, aw.written());
}

pub fn loadRoom(gpa: std.mem.Allocator, io: Io, session_id: []const u8) !std.ArrayList(RoomEntry) {
    const root = try sessionDirPath(gpa, session_id);
    defer gpa.free(root);
    return loadRoomAt(gpa, io, root);
}

const max_jsonl_record_size = 8 * 1024 * 1024;

const JsonLine = union(enum) {
    eof,
    skipped,
    line: []u8,
};

fn nextJsonLine(gpa: std.mem.Allocator, reader: *Io.Reader) !JsonLine {
    var line_aw: Io.Writer.Allocating = .init(gpa);
    errdefer line_aw.deinit();

    _ = reader.streamDelimiterLimit(&line_aw.writer, '\n', .limited(max_jsonl_record_size)) catch |err| switch (err) {
        error.StreamTooLong => {
            line_aw.deinit();
            _ = reader.discardDelimiterInclusive('\n') catch {};
            return .skipped;
        },
        else => return err,
    };

    const buffered = reader.buffered();
    if (buffered.len == 0) {
        if (line_aw.written().len == 0) {
            line_aw.deinit();
            return .eof;
        }
        return .{ .line = try line_aw.toOwnedSlice() };
    }
    std.debug.assert(buffered[0] == '\n');
    reader.toss(1);
    return .{ .line = try line_aw.toOwnedSlice() };
}

pub fn loadRoomAt(gpa: std.mem.Allocator, io: Io, session_root: []const u8) !std.ArrayList(RoomEntry) {
    var entries: std.ArrayList(RoomEntry) = .empty;
    errdefer {
        for (entries.items) |*e| e.deinit(gpa);
        entries.deinit(gpa);
    }

    const path = try std.fs.path.join(gpa, &.{ session_root, "room.jsonl" });
    defer gpa.free(path);

    var file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return entries,
        else => return err,
    };
    defer file.close(io);
    var read_buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    while (true) {
        switch (try nextJsonLine(gpa, &reader.interface)) {
            .eof => break,
            .skipped => continue,
            .line => |line| {
                defer gpa.free(line);
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len == 0) continue;
                var parsed = std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{}) catch continue;
                defer parsed.deinit();
                if (parsed.value != .object) continue;
                const obj = parsed.value.object;
                const from_v = obj.get("from") orelse continue;
                const to_v = obj.get("to") orelse continue;
                const body_v = obj.get("body") orelse continue;
                if (from_v != .string or to_v != .string or body_v != .string) continue;
                const ts: i64 = if (obj.get("ts")) |tv| (if (tv == .integer) tv.integer else 0) else 0;

                try entries.append(gpa, .{
                    .ts = ts,
                    .from = try gpa.dupe(u8, from_v.string),
                    .to = try gpa.dupe(u8, to_v.string),
                    .body = try gpa.dupe(u8, body_v.string),
                });
            },
        }
    }
    return entries;
}

pub fn appendMessage(
    gpa: std.mem.Allocator,
    io: Io,
    session_id: []const u8,
    agent_name: []const u8,
    msg: types.Message,
) !void {
    const agents_dir = try std.fmt.allocPrint(gpa, "{s}/{s}/agents", .{ sessionsRootPath(), session_id });
    defer gpa.free(agents_dir);
    try Io.Dir.cwd().createDirPath(io, agents_dir);

    const path = try agentFilePath(gpa, session_id, agent_name);
    defer gpa.free(path);

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };

    try jw.beginObject();
    try jw.objectField("role");
    try jw.write(msg.role.asString());
    if (msg.content) |c| {
        try jw.objectField("content");
        try jw.write(c);
    }
    if (msg.tool_call_id) |tid| {
        try jw.objectField("tool_call_id");
        try jw.write(tid);
    }
    if (msg.tool_name) |tn| {
        try jw.objectField("tool_name");
        try jw.write(tn);
    }
    if (msg.responses_output_json) |output| {
        try jw.objectField("responses_output_json");
        try jw.write(output);
    }
    if (msg.tool_calls.len > 0) {
        try jw.objectField("tool_calls");
        try jw.beginArray();
        for (msg.tool_calls) |tc| {
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(tc.id);
            try jw.objectField("name");
            try jw.write(tc.name);
            try jw.objectField("arguments");
            try jw.write(tc.arguments);
            try jw.endObject();
        }
        try jw.endArray();
    }
    try jw.endObject();
    try aw.writer.writeByte('\n');

    try appendLineToFile(path, aw.written());
}

fn appendLineToFile(path: []const u8, line: []const u8) !void {
    const posix = std.posix;
    const fd = try posix.openat(Io.Dir.cwd().handle, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    }, 0o666);
    defer _ = posix.system.close(fd);

    // Include the newline in the same write. Never retry a partial write:
    // another process may already have appended after it.
    while (true) {
        const rc = posix.system.write(fd, line.ptr, line.len);
        switch (posix.errno(rc)) {
            .SUCCESS => if (rc == line.len) return else return error.ShortWrite,
            .INTR => continue,
            .NOSPC => return error.NoSpaceLeft,
            .FBIG => return error.FileTooBig,
            .IO => return error.InputOutput,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

pub fn loadSession(
    gpa: std.mem.Allocator,
    io: Io,
    session_id: []const u8,
    agent_name: []const u8,
) !std.ArrayList(types.Message) {
    var msgs: std.ArrayList(types.Message) = .empty;
    errdefer {
        for (msgs.items) |*m| m.deinit(gpa);
        msgs.deinit(gpa);
    }

    const path = try agentFilePath(gpa, session_id, agent_name);
    defer gpa.free(path);

    var file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return msgs,
        else => return err,
    };
    defer file.close(io);
    var read_buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    while (true) {
        switch (try nextJsonLine(gpa, &reader.interface)) {
            .eof => break,
            .skipped => continue,
            .line => |line| {
                defer gpa.free(line);
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len == 0) continue;

                var parsed = std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{}) catch continue;
                defer parsed.deinit();
                if (parsed.value != .object) continue;
                const obj = parsed.value.object;

                const role_v = obj.get("role") orelse continue;
                if (role_v != .string) continue;
                const role = types.Role.fromString(role_v.string) orelse continue;

                var msg: types.Message = .{ .role = role };
                errdefer msg.deinit(gpa);

                if (obj.get("content")) |cv| {
                    if (cv == .string) msg.content = try gpa.dupe(u8, cv.string);
                }
                if (obj.get("tool_call_id")) |tv| {
                    if (tv == .string) msg.tool_call_id = try gpa.dupe(u8, tv.string);
                }
                if (obj.get("tool_name")) |nv| {
                    if (nv == .string) msg.tool_name = try gpa.dupe(u8, nv.string);
                }
                if (obj.get("responses_output_json")) |output| {
                    if (output == .string) msg.responses_output_json = try gpa.dupe(u8, output.string);
                }
                if (obj.get("tool_calls")) |tcv| {
                    if (tcv == .array and tcv.array.items.len > 0) {
                        var list: std.ArrayList(types.ToolCall) = .empty;
                        errdefer {
                            for (list.items) |*tc| tc.deinit(gpa);
                            list.deinit(gpa);
                        }
                        for (tcv.array.items) |item| {
                            if (item != .object) continue;
                            const id_v = item.object.get("id") orelse continue;
                            const name_v = item.object.get("name") orelse continue;
                            const args_v = item.object.get("arguments") orelse continue;
                            if (id_v != .string or name_v != .string or args_v != .string) continue;
                            try list.append(gpa, .{
                                .id = try gpa.dupe(u8, id_v.string),
                                .name = try gpa.dupe(u8, name_v.string),
                                .arguments = try gpa.dupe(u8, args_v.string),
                            });
                        }
                        msg.tool_calls = try list.toOwnedSlice(gpa);
                    }
                }

                try msgs.append(gpa, msg);
            },
        }
    }

    return msgs;
}

fn countFileLines(gpa: std.mem.Allocator, io: Io, path: []const u8) !usize {
    var file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer file.close(io);
    var read_buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var count: usize = 0;
    while (true) {
        switch (try nextJsonLine(gpa, &reader.interface)) {
            .eof => break,
            .skipped => {},
            .line => |line| {
                defer gpa.free(line);
                if (std.mem.trim(u8, line, " \t\r").len > 0) count += 1;
            },
        }
    }
    return count;
}

pub fn listSessions(gpa: std.mem.Allocator, io: Io) !std.ArrayList(SessionInfo) {
    var list: std.ArrayList(SessionInfo) = .empty;
    errdefer {
        for (list.items) |*s| s.deinit(gpa);
        list.deinit(gpa);
    }

    var dir = Io.Dir.cwd().openDir(io, sessionsRootPath(), .{ .iterate = true }) catch return list;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const id = entry.name;

        const main_path = try agentFilePath(gpa, id, "main");
        defer gpa.free(main_path);
        const r_path = try roomFilePath(gpa, id);
        defer gpa.free(r_path);

        try list.append(gpa, .{
            .id = try gpa.dupe(u8, id),
            .message_count = countFileLines(gpa, io, main_path) catch 0,
            .room_count = countFileLines(gpa, io, r_path) catch 0,
        });
    }

    // Sort descending by ID (timestamp-prefixed) so newest is first
    std.mem.sort(SessionInfo, list.items, {}, struct {
        fn lessThan(_: void, a: SessionInfo, b: SessionInfo) bool {
            return std.mem.order(u8, a.id, b.id) == .gt;
        }
    }.lessThan);

    return list;
}

pub fn findLatestSessionId(gpa: std.mem.Allocator, io: Io) !?[]u8 {
    var list = try listSessions(gpa, io);
    defer {
        for (list.items) |*s| s.deinit(gpa);
        list.deinit(gpa);
    }
    if (list.items.len == 0) return null;
    return try gpa.dupe(u8, list.items[0].id);
}

test "nextJsonLine does not read past buffered EOF" {
    const gpa = std.testing.allocator;
    const RaceReader = struct {
        reader: Io.Reader,
        storage: [64]u8 = undefined,
        reads: usize = 0,

        fn init(self: *@This()) void {
            self.reader = .{
                .vtable = &.{ .stream = stream },
                .buffer = &self.storage,
                .seek = 0,
                .end = 0,
            };
        }

        fn stream(reader: *Io.Reader, writer: *Io.Writer, _: Io.Limit) Io.Reader.StreamError!usize {
            const self: *@This() = @fieldParentPtr("reader", reader);
            self.reads += 1;
            return switch (self.reads) {
                1 => blk: {
                    const data = "{\"body\":\"old\"}";
                    try writer.writeAll(data);
                    break :blk data.len;
                },
                2 => error.EndOfStream,
                3 => blk: {
                    const data = "{";
                    try writer.writeAll(data);
                    break :blk data.len;
                },
                else => error.EndOfStream,
            };
        }
    };

    var source: RaceReader = .{ .reader = undefined };
    source.init();
    const first = try nextJsonLine(gpa, &source.reader);
    try std.testing.expect(first == .line);
    defer gpa.free(first.line);
    try std.testing.expectEqualStrings("{\"body\":\"old\"}", first.line);
    try std.testing.expectEqual(@as(usize, 2), source.reads);

    const second = try nextJsonLine(gpa, &source.reader);
    try std.testing.expect(second == .line);
    defer gpa.free(second.line);
    try std.testing.expectEqualStrings("{", second.line);
}

test "room root metadata never exposes an empty marker during concurrent reads" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sid = "s-test-room-root-atomic-001";
    const sdir = try sessionDirPath(gpa, sid);
    defer gpa.free(sdir);
    defer Io.Dir.cwd().deleteTree(io, sdir) catch {};
    const first_root = "/tmp/badger-room-root-a";
    try saveRoomRoot(gpa, io, sid, first_root);

    var failed = std.atomic.Value(bool).init(false);
    const writer = struct {
        fn run(flag: *std.atomic.Value(bool), session_id: []const u8) void {
            for (0..2000) |i| {
                const root = if (i % 2 == 0) "/tmp/badger-room-root-a" else "/tmp/badger-room-root-b";
                saveRoomRoot(std.testing.allocator, std.testing.io, session_id, root) catch {
                    flag.store(true, .seq_cst);
                    return;
                };
            }
        }
    };
    const reader = struct {
        fn run(flag: *std.atomic.Value(bool), session_id: []const u8) void {
            for (0..10000) |_| {
                const root = loadRoomRoot(std.testing.allocator, std.testing.io, session_id) catch {
                    flag.store(true, .seq_cst);
                    return;
                } orelse {
                    flag.store(true, .seq_cst);
                    return;
                };
                defer std.testing.allocator.free(root);
                if (!std.mem.eql(u8, root, "/tmp/badger-room-root-a") and
                    !std.mem.eql(u8, root, "/tmp/badger-room-root-b"))
                {
                    flag.store(true, .seq_cst);
                    return;
                }
            }
        }
    };
    var write_thread = try std.Thread.spawn(.{}, writer.run, .{ &failed, sid });
    var read_thread = try std.Thread.spawn(.{}, reader.run, .{ &failed, sid });
    write_thread.join();
    read_thread.join();
    try std.testing.expect(!failed.load(.seq_cst));
}

test "session listing ignores unreadable transcript counts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const good_sid = "s-test-list-good-001";
    const bad_sid = "s-test-list-bad-001";
    const good_dir = try sessionDirPath(gpa, good_sid);
    defer gpa.free(good_dir);
    const bad_dir = try sessionDirPath(gpa, bad_sid);
    defer gpa.free(bad_dir);
    defer Io.Dir.cwd().deleteTree(io, good_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, bad_dir) catch {};

    try appendMessage(gpa, io, good_sid, "main", .{ .role = .user, .content = @constCast("readable") });
    const unreadable = try std.fmt.allocPrint(gpa, "{s}/agents/main.jsonl", .{bad_dir});
    defer gpa.free(unreadable);
    try Io.Dir.cwd().createDirPath(io, unreadable);

    var sessions = try listSessions(gpa, io);
    defer {
        for (sessions.items) |*info| info.deinit(gpa);
        sessions.deinit(gpa);
    }
    var found_good = false;
    var found_bad = false;
    for (sessions.items) |info| {
        if (std.mem.eql(u8, info.id, good_sid)) found_good = true;
        if (std.mem.eql(u8, info.id, bad_sid)) found_bad = true;
    }
    try std.testing.expect(found_good);
    try std.testing.expect(found_bad);
}

test "room append preserves existing bytes beyond the old 8 MiB limit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const file = try tmp.dir.createFile(io, "room.jsonl", .{ .read = true });
    defer file.close(io);
    const old_line = "{\"ts\":0,\"from\":\"a\",\"to\":\"b\",\"body\":\"old\"}\n";
    const tail_offset = 8 * 1024 * 1024;
    try file.writePositionalAll(io, old_line, 0);
    try file.writePositionalAll(io, old_line, tail_offset);

    try appendRoomMessageAt(gpa, io, root, "peer", "main", "new\nline");
    var prefix: [old_line.len]u8 = undefined;
    try std.testing.expectEqual(prefix.len, try file.readPositionalAll(io, &prefix, 0));
    try std.testing.expectEqualStrings(old_line, &prefix);
    var tail: [256]u8 = undefined;
    const n = try file.readPositionalAll(io, &tail, tail_offset);
    try std.testing.expect(std.mem.startsWith(u8, tail[0..n], old_line));
    const appended = tail[old_line.len..n];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, appended, "\n"));
    try std.testing.expect(std.mem.endsWith(u8, appended, "\n"));
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, appended, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("new\nline", parsed.value.object.get("body").?.string);
}

test "room reader loads valid append-only logs beyond 8 MiB after another append" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const prefix = "{\"ts\":0,\"from\":\"a\",\"to\":\"b\",\"body\":\"";
    const suffix = "\"}\n";
    const body_len = 512 * 1024;
    const history_lines = 20;
    var line = try gpa.alloc(u8, prefix.len + body_len + suffix.len);
    defer gpa.free(line);
    @memcpy(line[0..prefix.len], prefix);
    @memset(line[prefix.len ..][0..body_len], 'x');
    @memcpy(line[prefix.len + body_len ..], suffix);
    var raw = try gpa.alloc(u8, line.len * history_lines);
    defer gpa.free(raw);
    for (0..history_lines) |i| {
        @memcpy(raw[i * line.len ..][0..line.len], line);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "room.jsonl", .data = raw });

    try appendRoomMessageAt(gpa, io, root, "peer", "main", "after-limit");

    var entries = try loadRoomAt(gpa, io, root);
    defer {
        for (entries.items) |*entry| entry.deinit(gpa);
        entries.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, history_lines + 1), entries.items.len);
    try std.testing.expectEqualStrings("after-limit", entries.items[entries.items.len - 1].body);
}

test "session reader loads valid conversation logs beyond 8 MiB after another append" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sid = "s-test-large-session-001";
    const prefix = "{\"role\":\"user\",\"content\":\"";
    const suffix = "\"}\n";
    const body_len = 512 * 1024;
    const history_lines = 20;
    const sdir = try sessionDirPath(gpa, sid);
    defer gpa.free(sdir);
    defer Io.Dir.cwd().deleteTree(io, sdir) catch {};

    try appendMessage(gpa, io, sid, "main", .{ .role = .user, .content = @constCast("seed") });
    const path = try agentFilePath(gpa, sid, "main");
    defer gpa.free(path);

    var line = try gpa.alloc(u8, prefix.len + body_len + suffix.len);
    defer gpa.free(line);
    @memcpy(line[0..prefix.len], prefix);
    @memset(line[prefix.len ..][0..body_len], 'x');
    @memcpy(line[prefix.len + body_len ..], suffix);
    var raw = try gpa.alloc(u8, line.len * history_lines);
    defer gpa.free(raw);
    for (0..history_lines) |i| {
        @memcpy(raw[i * line.len ..][0..line.len], line);
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = raw });
    try appendMessage(gpa, io, sid, "main", .{ .role = .assistant, .content = @constCast("after-limit") });

    var messages = try loadSession(gpa, io, sid, "main");
    defer {
        for (messages.items) |*message| message.deinit(gpa);
        messages.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, history_lines + 1), messages.items.len);
    try std.testing.expectEqualStrings("after-limit", messages.items[messages.items.len - 1].content.?);
}

test "unified session layout persists agent private thread and shared room.jsonl" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sid = "s-test-unified-001";
    const sdir = try sessionDirPath(gpa, sid);
    defer gpa.free(sdir);
    Io.Dir.cwd().deleteTree(io, sdir) catch {};
    defer Io.Dir.cwd().deleteTree(io, sdir) catch {};

    try appendMessage(gpa, io, sid, "main", .{ .role = .user, .content = @constCast("hello") });
    const output = "[{\"type\":\"reasoning\",\"encrypted_content\":\"opaque\"}]";
    try appendMessage(gpa, io, sid, "main", .{ .role = .assistant, .responses_output_json = @constCast(output) });
    try appendRoomMessage(gpa, io, sid, "you", "main", "hello");
    try appendRoomMessage(gpa, io, sid, "main", "architect", "check src/hub.zig");

    var msgs = try loadSession(gpa, io, sid, "main");
    defer {
        for (msgs.items) |*m| m.deinit(gpa);
        msgs.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 2), msgs.items.len);
    try std.testing.expectEqualStrings("hello", msgs.items[0].content.?);
    try std.testing.expectEqualStrings(output, msgs.items[1].responses_output_json.?);

    var room = try loadRoom(gpa, io, sid);
    defer {
        for (room.items) |*e| e.deinit(gpa);
        room.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 2), room.items.len);
    try std.testing.expectEqualStrings("architect", room.items[1].to);
}
