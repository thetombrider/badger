const std = @import("std");
const Io = std.Io;
const fs_append = @import("fs_append.zig");
const types = @import("types.zig");

pub const SessionInfo = struct {
    id: []u8,
    message_count: usize,

    pub fn deinit(self: *SessionInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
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

pub fn agentFilePath(gpa: std.mem.Allocator, session_id: []const u8, agent_name: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}/agents/{s}.jsonl", .{ sessionsRootPath(), session_id, agent_name });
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

/// Tool details belong to the local conversation, not the model transcript.
pub const ToolTraceLog = struct {
    gpa: std.mem.Allocator,
    io: Io,
    entries: std.ArrayList(types.ToolTrace) = .empty,

    pub fn deinit(self: *ToolTraceLog) void {
        for (self.entries.items) |*trace| trace.deinit(self.gpa);
        self.entries.deinit(self.gpa);
    }

    pub fn record(self: *ToolTraceLog, sid: ?[]const u8, agent: []const u8, name: []const u8, summary: []const u8, output: []const u8, is_error: bool) void {
        self.add(agent, name, summary, output, is_error) catch return;
        if (sid) |id| self.persist(id, self.entries.items[self.entries.items.len - 1]) catch {};
    }

    fn add(self: *ToolTraceLog, agent: []const u8, name: []const u8, summary: []const u8, output: []const u8, is_error: bool) !void {
        const owned_agent = try self.gpa.dupe(u8, agent);
        errdefer self.gpa.free(owned_agent);
        const owned_name = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned_name);
        const owned_summary = try self.gpa.dupe(u8, summary);
        errdefer self.gpa.free(owned_summary);
        const owned_output = try self.gpa.dupe(u8, output);
        errdefer self.gpa.free(owned_output);
        try self.entries.append(self.gpa, .{
            .agent_name = owned_agent,
            .name = owned_name,
            .summary = owned_summary,
            .full_output = owned_output,
            .is_error = is_error,
        });
    }

    fn pathFor(gpa: std.mem.Allocator, sid: []const u8) ![]u8 {
        return std.fmt.allocPrint(gpa, "{s}/{s}/tools.jsonl", .{ sessionsRootPath(), sid });
    }

    fn persist(self: *ToolTraceLog, sid: []const u8, trace: types.ToolTrace) !void {
        const path = try pathFor(self.gpa, sid);
        defer self.gpa.free(path);
        var saved = trace;
        var end = @min(saved.full_output.len, 16384);
        while (end < saved.full_output.len and end > 0 and saved.full_output[end] & 0xc0 == 0x80) end -= 1;
        saved.full_output = saved.full_output[0..end];
        var line: Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();
        try std.json.Stringify.value(saved, .{}, &line.writer);
        try line.writer.writeByte('\n');
        try fs_append.appendLineToFile(path, line.written());
    }

    /// Load tool details into a new log. Ignore missing files and bad records.
    pub fn restore(self: *ToolTraceLog, sid: []const u8) void {
        const path = pathFor(self.gpa, sid) catch return;
        defer self.gpa.free(path);
        const file = Io.Dir.cwd().openFile(self.io, path, .{}) catch return;
        defer file.close(self.io);
        var buf: [4096]u8 = undefined;
        var reader = file.reader(self.io, &buf);
        while (true) switch (nextJsonLine(self.gpa, &reader.interface) catch return) {
            .eof => break,
            .skipped => continue,
            .line => |line| {
                defer self.gpa.free(line);
                const parsed = std.json.parseFromSlice(types.ToolTrace, self.gpa, line, .{}) catch continue;
                defer parsed.deinit();
                const trace = parsed.value;
                self.add(trace.agent_name, trace.name, trace.summary, trace.full_output, trace.is_error) catch return;
            },
        };
    }
};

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

    try fs_append.appendLineToFile(path, aw.written());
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

        try list.append(gpa, .{
            .id = try gpa.dupe(u8, id),
            .message_count = countFileLines(gpa, io, main_path) catch 0,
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
    @memset(line[prefix.len..][0..body_len], 'x');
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
