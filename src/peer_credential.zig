const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const max_key_len = 128 * 1024;

/// A terminal server may ignore or persist its client's environment. Pass only
/// the address of this one-shot, user-private socket through the terminal command.
/// The key itself never touches the filesystem.
pub const KeyRelay = struct {
    const dir_len = "/tmp/badger-peer-".len + 32;
    path: [dir_len + "/key".len]u8,
    server: Io.net.Server,

    pub fn init(io: Io) !KeyRelay {
        if (builtin.os.tag == .windows) return error.PeerKeyRelayUnavailable;
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        var path: [dir_len + "/key".len]u8 = undefined;
        _ = try std.fmt.bufPrint(&path, "/tmp/badger-peer-{x}/key", .{&random});
        const dir = path[0..dir_len];
        try Io.Dir.createDirAbsolute(io, dir, .fromMode(0o700));
        errdefer Io.Dir.deleteDirAbsolute(io, dir) catch {};
        const address = try Io.net.UnixAddress.init(&path);
        return .{ .path = path, .server = try address.listen(io, .{ .kernel_backlog = 1 }) };
    }

    pub fn deinit(self: *KeyRelay, io: Io) void {
        self.server.deinit(io);
        Io.Dir.deleteFileAbsolute(io, &self.path) catch {};
        Io.Dir.deleteDirAbsolute(io, self.path[0..dir_len]) catch {};
    }

    pub fn send(self: *KeyRelay, io: Io, key: []const u8) !void {
        if (key.len > max_key_len) return error.PeerKeyTooLong;
        const Result = union(enum) { sent: anyerror!void, timeout: Io.Cancelable!void };
        var results: [2]Result = undefined;
        var select = Io.Select(Result).init(io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.sent, sendToPeer, .{ self, io, key });
        try select.concurrent(.timeout, Io.Clock.Duration.sleep, .{ .{ .raw = .fromSeconds(5), .clock = .awake }, io });
        switch (try select.await()) {
            .sent => |result| try result,
            .timeout => |result| {
                try result;
                return error.PeerKeyRelayTimedOut;
            },
        }
    }

    fn sendToPeer(self: *KeyRelay, io: Io, key: []const u8) anyerror!void {
        const stream = try self.server.accept(io);
        defer stream.close(io);
        var writer = stream.writer(io, &.{});
        try writer.interface.writeAll(key);
        try writer.interface.writeByte(0);
    }
};

pub fn receive(gpa: std.mem.Allocator, io: Io, path: []const u8) ![:0]u8 {
    const address = try Io.net.UnixAddress.init(path);
    const stream = try address.connect(io);
    defer stream.close(io);
    var buffer: [512]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    const payload = try reader.interface.allocRemaining(gpa, .limited(max_key_len + 1));
    errdefer gpa.free(payload);
    if (payload.len == 0 or payload[payload.len - 1] != 0) return error.IncompletePeerKey;
    return payload[0 .. payload.len - 1 :0];
}

test "terminal peer receives a key over a one-shot socket" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var relay = try KeyRelay.init(io);
    defer relay.deinit(io);
    const fake_key = "synthetic terminal test key";
    var send = try io.concurrent(KeyRelay.send, .{ &relay, io, fake_key });
    defer send.cancel(io) catch {};
    const received = try receive(gpa, io, &relay.path);
    defer gpa.free(received);
    try send.await(io);
    try std.testing.expectEqualStrings(fake_key, received);
}
