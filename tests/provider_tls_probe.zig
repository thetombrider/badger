const std = @import("std");
const Io = std.Io;
const badger = @import("badger");

// Only the real clock is replaced. TLS, hostname verification, and socket I/O
// use the standard implementations. This probe is run by provider_tls_rotation.py.
var wall_clock: Io.Timestamp = undefined;
var original_now: @FieldType(Io.VTable, "now") = undefined;

fn now(userdata: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
    return if (clock == .real) wall_clock else original_now(userdata, clock);
}

fn timestamp(seconds: []const u8) !Io.Timestamp {
    return .{ .nanoseconds = @as(i96, try std.fmt.parseInt(i64, seconds, 10)) * std.time.ns_per_s };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 5) return error.ExpectedUrlCaFileAndTwoTimestamps;
    wall_clock = try timestamp(args[3]);
    var vtable = init.io.vtable.*;
    original_now = vtable.now;
    vtable.now = now;
    const io: Io = .{ .vtable = &vtable, .userdata = init.io.userdata };

    var client = badger.provider.ProviderClient.init(init.gpa, io);
    defer client.deinit();
    // Trust the private fixture CA without modifying the system trust store.
    try client.http.ca_bundle.addCertsFromFilePathAbsolute(init.gpa, io, wall_clock, args[2]);
    client.http.now = wall_clock;
    const config: badger.types.ProviderConfig = .{
        .preset = .custom,
        .base_url = args[1],
        .api_key = "fake-tls-key",
    };
    try expectReply(&client, config, "original");
    wall_clock = try timestamp(args[4]);
    try expectReply(&client, config, "renewed");
    if (client.streamCompletion(config, &.{}, &.{}, .{})) |value| {
        var unexpected = value;
        unexpected.deinit(init.gpa);
        return error.AcceptedUntrustedCertificate;
    } else |err| {
        if (err != error.TlsInitializationFailed) return err;
    }

    client.finishTurn();
    if (client.http.now != null or client.http.ca_bundle.bytes.items.len != 0) return error.StaleTrustMaterial;
}

fn expectReply(client: *badger.provider.ProviderClient, config: badger.types.ProviderConfig, expected: []const u8) !void {
    var result = try client.streamCompletion(config, &.{}, &.{}, .{});
    defer result.deinit(client.http.allocator);
    if (!std.mem.eql(u8, result.content, expected)) return error.UnexpectedReply;
}
