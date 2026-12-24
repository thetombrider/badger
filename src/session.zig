const std = @import("std");
const Io = std.Io;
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

fn sessionsDirPath() []const u8 {
    return ".zagent/sessions";
}

pub fn sessionFilePath(gpa: std.mem.Allocator, session_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}.jsonl", .{ sessionsDirPath(), session_id });
}

pub fn appendMessage(gpa: std.mem.Allocator, io: Io, session_id: []const u8, msg: types.Message) !void {
    try Io.Dir.cwd().createDirPath(io, sessionsDirPath());
    const path = try sessionFilePath(gpa, session_id);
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

    // Read existing + append (simple, portable in Zig 0.17 Io.Dir)
    const existing = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8 * 1024 * 1024)) catch null;
    defer if (existing) |e| gpa.free(e);

    if (existing) |e| {
        const combined = try gpa.alloc(u8, e.len + aw.written().len);
        defer gpa.free(combined);
        @memcpy(combined[0..e.len], e);
        @memcpy(combined[e.len..], aw.written());
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = combined });
    } else {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = aw.written() });
    }
}

pub fn loadSession(gpa: std.mem.Allocator, io: Io, session_id: []const u8) !std.ArrayList(types.Message) {
    var msgs: std.ArrayList(types.Message) = .empty;
    errdefer {
        for (msgs.items) |*m| m.deinit(gpa);
        msgs.deinit(gpa);
    }

    const path = try sessionFilePath(gpa, session_id);
    defer gpa.free(path);

    const raw = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8 * 1024 * 1024)) catch return msgs;
    defer gpa.free(raw);

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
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
    }

    return msgs;
}

pub fn listSessions(gpa: std.mem.Allocator, io: Io) !std.ArrayList(SessionInfo) {
    var list: std.ArrayList(SessionInfo) = .empty;
    errdefer {
        for (list.items) |*s| s.deinit(gpa);
        list.deinit(gpa);
    }

    var dir = Io.Dir.cwd().openDir(io, sessionsDirPath(), .{ .iterate = true }) catch return list;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const id = entry.name[0 .. entry.name.len - ".jsonl".len];

        const path = try sessionFilePath(gpa, id);
        defer gpa.free(path);
        const raw = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8 * 1024 * 1024)) catch "";
        defer if (raw.len > 0) gpa.free(raw);

        var count: usize = 0;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |l| {
            if (std.mem.trim(u8, l, " \t\r").len > 0) count += 1;
        }

        try list.append(gpa, .{
            .id = try gpa.dupe(u8, id),
            .message_count = count,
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
