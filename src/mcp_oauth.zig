const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const max_document = 128 * 1024;
const callback_path = "/mcp/oauth/callback";
pub const max_token = 16 * 1024;

pub const Browser = struct {
    context: *anyopaque,
    open: *const fn (*anyopaque, []const u8) anyerror!void,
};

/// Only a user-initiated interactive connection calls this function. All intermediate
/// data (including codes and verifiers) die with the arena, not server configuration.
pub fn authorize(gpa: Allocator, io: Io, resource: []const u8, challenges: []const []const u8, browser: Browser, comptime waitForCancel: fn (Io) anyerror!void) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Result = union(enum) { flow: anyerror![]const u8, timeout: Io.Cancelable!void, terminal: anyerror!void };
    var buffer: [3]Result = undefined;
    var race = Io.Select(Result).init(io, &buffer);
    defer race.cancelDiscard();
    try race.concurrent(.timeout, Io.sleep, .{ io, .fromSeconds(120), .awake });
    try race.concurrent(.terminal, waitForCancel, .{io});
    try race.concurrent(.flow, runFlow, .{ a, io, resource, challenges, browser });
    return switch (try race.await()) {
        .flow => |token| try gpa.dupe(u8, try token),
        .timeout => error.McpOAuthTimedOut,
        .terminal => |canceled| blk: {
            canceled catch break :blk error.McpOAuthTerminalInputFailed;
            break :blk error.McpOAuthCanceled;
        },
    };
}

fn runFlow(a: Allocator, io: Io, resource: []const u8, challenges: []const []const u8, browser: Browser) ![]const u8 {
    const resource_url = try resourceUri(resource);
    const local_http = eql(u8, resource_url.scheme, "http");
    const challenge = try parseChallenges(a, challenges);
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();

    const protected = if (challenge.metadata) |url|
        (try document(a, &client, try validateUrl(url, local_http), null, null)) orelse return error.McpOAuthMetadataUnavailable
    else
        try discover(a, &client, resource, resource_url, &.{"oauth-protected-resource"}, false);
    if (!eql(u8, field(protected, "resource") orelse "", resource)) return error.McpOAuthResourceMismatch;
    const issuer = try firstIssuer(protected);
    const issuer_url = try validateUrl(issuer, local_http);
    if (issuer_url.query != null) return error.UnsafeOAuthUrl;
    const metadata = try discover(a, &client, issuer, issuer_url, &.{ "oauth-authorization-server", "openid-configuration" }, true);
    if (!eql(u8, field(metadata, "issuer") orelse "", issuer)) return error.McpOAuthIssuerMismatch;
    if (!contains(metadata, "code_challenge_methods_supported", "S256")) return error.McpOAuthPkceUnavailable;
    if (!contains(metadata, "response_types_supported", "code")) return error.McpOAuthCodeFlowUnavailable;
    const registration = try validateUrl(field(metadata, "registration_endpoint") orelse return error.McpOAuthRegistrationUnavailable, local_http);
    const authorize_url = field(metadata, "authorization_endpoint") orelse return error.InvalidOAuthMetadata;
    const authorization = try validateUrl(authorize_url, local_http);
    // Do not let endpoint query parameters override this client's OAuth parameters.
    if (authorization.query != null) return error.UnsupportedOAuthEndpointQuery;
    const token_endpoint = try validateUrl(field(metadata, "token_endpoint") orelse return error.InvalidOAuthMetadata, local_http);

    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const authority = try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{listener.socket.address.getPort()});
    const redirect = try std.fmt.allocPrint(a, "http://{s}" ++ callback_path, .{authority});
    const reg_body = try std.json.Stringify.valueAlloc(a, .{
        .client_name = "Badger",
        .redirect_uris = &.{redirect},
        .token_endpoint_auth_method = "none",
        .grant_types = &.{"authorization_code"},
        .response_types = &.{"code"},
    }, .{});
    const registered = (try document(a, &client, registration, reg_body, "application/json")) orelse return error.McpOAuthRegistrationUnavailable;
    if (!eql(u8, field(registered, "token_endpoint_auth_method") orelse "", "none")) return error.McpOAuthPublicClientUnavailable;
    const id = field(registered, "client_id") orelse return error.InvalidOAuthRegistration;

    var random: [48]u8 = undefined;
    try io.randomSecure(&random);
    defer std.crypto.secureZero(u8, &random);
    const encoder = std.base64.url_safe_no_pad.Encoder;
    var verifier_buf: [43]u8 = undefined;
    const verifier = encoder.encode(&verifier_buf, random[0..32]);
    defer std.crypto.secureZero(u8, &verifier_buf);
    var state_buf: [22]u8 = undefined;
    const state = encoder.encode(&state_buf, random[32..]);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    var challenge_buf: [43]u8 = undefined;
    const proof = encoder.encode(&challenge_buf, &digest);

    const query = try form(a, &.{
        .{ "response_type", "code" }, .{ "client_id", id },         .{ "redirect_uri", redirect },        .{ "resource", resource },
        .{ "state", state },          .{ "code_challenge", proof }, .{ "code_challenge_method", "S256" }, .{ "scope", challenge.scope orelse "" },
    });
    const url = try std.fmt.allocPrint(a, "{s}?{s}", .{ authorize_url, query });
    try browser.open(browser.context, url);
    const iss_required = get(metadata, "authorization_response_iss_parameter_supported") orelse .null;
    const code = try waitForCode(a, io, &listener, authority, &state_buf, issuer, iss_required == .bool and iss_required.bool);
    const body = try form(a, &.{
        .{ "grant_type", "authorization_code" }, .{ "client_id", id },           .{ "redirect_uri", redirect }, .{ "resource", resource },
        .{ "code", code },                       .{ "code_verifier", verifier },
    });
    const reply = (try document(a, &client, token_endpoint, body, "application/x-www-form-urlencoded")) orelse return error.McpOAuthTokenExchangeFailed;
    if (!std.ascii.eqlIgnoreCase(field(reply, "token_type") orelse "", "Bearer")) return error.InvalidOAuthTokenResponse;
    const token = field(reply, "access_token") orelse return error.InvalidOAuthTokenResponse;
    if (!validToken(token)) return error.InvalidOAuthTokenResponse;
    return token;
}

pub fn validToken(token: []const u8) bool {
    if (token.len == 0 or token.len > max_token) return false;
    const main = std.mem.trimEnd(u8, token, "=");
    if (main.len == 0) return false;
    for (main) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._~+/", c) == null) return false;
    return true;
}

pub fn resourceUri(url: []const u8) !std.Uri {
    const uri = try validateUrl(url, true);
    // Avoid copying credentials from a resource URL query into an OAuth request.
    if (uri.query != null) return error.UnsafeOAuthUrl;
    return uri;
}

/// Never resolve localhost or other names as a cleartext exception. The exception
/// is for a user-selected loopback MCP endpoint and its local OAuth fixtures only.
fn validateUrl(url: []const u8, allow_loopback: bool) !std.Uri {
    if (url.len > 8192) return error.UnsafeOAuthUrl;
    for (url, 0..) |c, i| {
        if (c <= 0x20 or c >= 0x7f or c == '\\') return error.UnsafeOAuthUrl;
        if (c == '%' and (i + 2 >= url.len or !std.ascii.isHex(url[i + 1]) or !std.ascii.isHex(url[i + 2])))
            return error.UnsafeOAuthUrl;
    }
    const uri = std.Uri.parse(url) catch return error.UnsafeOAuthUrl;
    const host = (uri.host orelse return error.UnsafeOAuthUrl).percent_encoded;
    if (uri.user != null or uri.password != null or uri.fragment != null or uri.port == 0 or host.len == 0)
        return error.UnsafeOAuthUrl;
    for (host) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ".-:[]", c) == null) return error.UnsafeOAuthUrl;
    if (eql(u8, uri.scheme, "https")) return uri;
    if (allow_loopback and eql(u8, uri.scheme, "http") and (eql(u8, host, "127.0.0.1") or eql(u8, host, "[::1]"))) return uri;
    return error.UnsafeOAuthUrl;
}

fn firstIssuer(value: std.json.Value) ![]const u8 {
    const issuers = get(value, "authorization_servers") orelse return error.McpOAuthMetadataUnavailable;
    if (issuers != .array or issuers.array.items.len == 0) return error.McpOAuthMetadataUnavailable;
    const issuer = issuers.array.items[0];
    if (issuer != .string or issuer.string.len == 0) return error.InvalidOAuthMetadata;
    return issuer.string;
}

fn get(value: std.json.Value, key: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}

fn field(value: std.json.Value, key: []const u8) ?[]const u8 {
    const v = get(value, key) orelse return null;
    return if (v == .string and v.string.len != 0) v.string else null;
}

fn contains(value: std.json.Value, key: []const u8, needle: []const u8) bool {
    const v = get(value, key) orelse return false;
    if (v != .array) return false;
    for (v.array.items) |entry| if (entry == .string and eql(u8, entry.string, needle)) return true;
    return false;
}

fn discover(a: Allocator, client: *std.http.Client, url: []const u8, uri: std.Uri, names: []const []const u8, issuer: bool) !std.json.Value {
    const path = uri.path.percent_encoded;
    const origin = url[0 .. url.len - path.len]; // resource and issuer URLs have no query or fragment
    for (names) |name| {
        const suffix = if (issuer or eql(u8, path, "/")) std.mem.trimEnd(u8, path, "/") else path;
        const endpoint = try std.fmt.allocPrint(a, "{s}/.well-known/{s}{s}", .{ origin, name, suffix });
        if (try document(a, client, try std.Uri.parse(endpoint), null, null)) |doc| return doc;
    }
    if (path.len > 0 and !eql(u8, path, "/")) {
        const endpoint = if (issuer)
            try std.fmt.allocPrint(a, "{s}/.well-known/openid-configuration", .{std.mem.trimEnd(u8, url, "/")})
        else
            try std.fmt.allocPrint(a, "{s}/.well-known/oauth-protected-resource", .{origin});
        if (try document(a, client, try std.Uri.parse(endpoint), null, null)) |doc| return doc;
    }
    return error.McpOAuthMetadataUnavailable;
}

fn document(a: Allocator, client: *std.http.Client, uri: std.Uri, body: ?[]const u8, content_type: ?[]const u8) !?std.json.Value {
    var req = try client.request(if (body != null) .POST else .GET, uri, .{
        .headers = .{
            .authorization = .omit,
            .content_type = if (content_type) |mime| .{ .override = mime } else .omit,
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = &.{.{ .name = "accept", .value = "application/json" }},
        .redirect_behavior = .unhandled,
        .keep_alive = false,
    });
    defer req.deinit();
    if (body) |data| {
        req.transfer_encoding = .{ .content_length = data.len };
        var writer = try req.sendBodyUnflushed(&.{});
        try writer.writer.writeAll(data);
        try writer.end();
        try req.connection.?.flush();
    } else try req.sendBodiless();
    var response = try req.receiveHead(&.{});
    var buf: [4096]u8 = undefined;
    const reader = response.reader(&buf);
    switch (response.head.status) {
        .ok, .created => {},
        .not_found, .gone => return null,
        else => return error.McpOAuthHttpRequestFailed,
    }
    const bytes = try reader.allocRemaining(a, .limited(max_document));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    if (parsed != .object) return error.InvalidOAuthMetadata;
    return parsed;
}

fn form(a: Allocator, pairs: []const [2][]const u8) ![]const u8 {
    var output: Io.Writer.Allocating = .init(a);
    for (pairs) |pair| {
        if (pair[1].len == 0) continue;
        if (output.written().len != 0) try output.writer.writeByte('&');
        try output.writer.print("{s}={f}", .{ pair[0], std.fmt.alt(std.Uri.Component{ .raw = pair[1] }, .formatEscaped) });
    }
    return output.written();
}

const Challenge = struct { metadata: ?[]const u8 = null, scope: ?[]const u8 = null };

fn parseChallenges(a: Allocator, headers: []const []const u8) !Challenge {
    var challenge: Challenge = .{};
    for (headers) |header| {
        var tail = header;
        var bearer = false;
        while (tail.len != 0) {
            // Commas inside quoted strings are not challenge/parameter separators.
            var quoted = false;
            var escaped = false;
            var end: usize = 0;
            while (end < tail.len) : (end += 1) {
                const c = tail[end];
                if (escaped) {
                    escaped = false;
                } else if (quoted and c == '\\') {
                    escaped = true;
                } else if (c == '"') {
                    quoted = !quoted;
                } else if (!quoted and c == ',') break;
            }
            if (quoted or escaped) return error.InvalidOAuthChallenge;
            var part = trim(tail[0..end]);
            tail = if (end == tail.len) "" else tail[end + 1 ..];
            if (part.len == 0) continue;
            const split = std.mem.indexOfAny(u8, part, " \t=") orelse part.len;
            const rest = trim(part[split..]);
            if (rest.len == 0 or rest[0] != '=') {
                bearer = std.ascii.eqlIgnoreCase(part[0..split], "Bearer");
                part = rest;
            }
            if (!bearer) continue;
            const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            const key = trim(part[0..eq]);
            const dest = if (std.ascii.eqlIgnoreCase(key, "resource_metadata")) &challenge.metadata else if (std.ascii.eqlIgnoreCase(key, "scope")) &challenge.scope else continue;
            if (dest.* != null) return error.InvalidOAuthChallenge;
            const value = trim(part[eq + 1 ..]);
            if (value.len == 0) return error.InvalidOAuthChallenge;
            if (value[0] != '"') {
                dest.* = value;
                continue;
            }
            if (value.len < 2 or value[value.len - 1] != '"') return error.InvalidOAuthChallenge;
            var decoded: std.ArrayList(u8) = .empty;
            for (value[1 .. value.len - 1]) |c| {
                if (!escaped and c == '\\') {
                    escaped = true;
                    continue;
                }
                if (!escaped and c == '"') return error.InvalidOAuthChallenge;
                try decoded.append(a, c);
                escaped = false;
            }
            if (escaped or decoded.items.len == 0) return error.InvalidOAuthChallenge;
            dest.* = decoded.items;
        }
    }
    return challenge;
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t");
}

fn waitForCode(a: Allocator, io: Io, listener: *Io.net.Server, authority: []const u8, state: *const [22]u8, issuer: []const u8, iss_required: bool) ![]const u8 {
    var ready = [_]std.posix.pollfd{.{ .fd = listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    while (true) {
        // This loop is the listener's only consumer. Poll first so terminal
        // cancellation never has to interrupt an idle accept syscall.
        if (try std.posix.poll(&ready, 0) == 0) {
            try Io.sleep(io, .fromMilliseconds(25), .awake);
            continue;
        }
        if (ready[0].revents & std.posix.POLL.IN == 0) return error.McpOAuthListenerFailed;
        const stream = listener.accept(io) catch |err| switch (err) {
            error.ConnectionAborted => continue,
            else => return err,
        };
        defer stream.close(io);
        var request_arena = std.heap.ArenaAllocator.init(a);
        defer request_arena.deinit();
        // Browsers can open spare connections. Give each socket a short deadline,
        // independent of the overall time for the user to grant consent.
        const Result = union(enum) { callback: anyerror!?[]const u8, timeout: Io.Cancelable!void };
        var buffer: [2]Result = undefined;
        var race = Io.Select(Result).init(io, &buffer);
        defer race.cancelDiscard();
        try race.concurrent(.timeout, Io.sleep, .{ io, .fromSeconds(1), .awake });
        try race.concurrent(.callback, readCallback, .{ request_arena.allocator(), io, stream, authority, state, issuer, iss_required });
        switch (try race.await()) {
            .timeout => continue,
            .callback => |result| if (try result) |code| return try a.dupe(u8, code),
        }
    }
}

fn readCallback(a: Allocator, io: Io, stream: Io.net.Stream, authority: []const u8, state: *const [22]u8, issuer: []const u8, iss_required: bool) !?[]const u8 {
    var in_buf: [8192]u8 = undefined;
    var out_buf: [1024]u8 = undefined;
    var input = stream.reader(io, &in_buf);
    var output = stream.writer(io, &out_buf);
    var server: std.http.Server = .init(&input.interface, &output.interface);
    var request = server.receiveHead() catch |err| {
        if (err == error.ReadFailed and (input.err orelse error.Unexpected) == error.Canceled) return error.Canceled;
        return null;
    };
    const code = callbackCode(a, &request, authority, state, issuer, iss_required) catch |err| {
        // Do not respond through std.http if it would process Expect or a request body.
        if (request.head.expect == null and request.head.transfer_encoding == .none and (request.head.content_length orelse 0) == 0)
            respond(&request, .bad_request, "Authorization was not completed. Return to Badger.");
        if ((output.err orelse error.Unexpected) == error.Canceled) return error.Canceled;
        if (err == error.McpOAuthConsentDenied or err == error.OutOfMemory) return err;
        return null;
    };
    respond(&request, .ok, "Authorization response received. Return to Badger to check the connection.");
    if ((output.err orelse error.Unexpected) == error.Canceled) return error.Canceled;
    return code;
}

fn respond(request: *std.http.Server.Request, status: std.http.Status, message: []const u8) void {
    request.respond(message, .{ .status = status, .keep_alive = false, .extra_headers = &.{
        .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "referrer-policy", .value = "no-referrer" },
    } }) catch {};
}

fn callbackCode(a: Allocator, req: *std.http.Server.Request, authority: []const u8, state: *const [22]u8, issuer: []const u8, iss_required: bool) ![]const u8 {
    if (req.head.method != .GET or req.head.expect != null or req.head.transfer_encoding != .none or (req.head.content_length orelse 0) != 0)
        return error.InvalidOAuthCallback;
    var saw_host = false;
    var headers = req.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "host")) continue;
        if (saw_host or !eql(u8, header.value, authority)) return error.InvalidOAuthCallback;
        saw_host = true;
    }
    if (!saw_host) return error.InvalidOAuthCallback;
    const query = std.mem.cutPrefix(u8, req.head.target, callback_path ++ "?") orelse return error.InvalidOAuthCallback;
    if (std.mem.indexOfScalar(u8, query, '#') != null) return error.InvalidOAuthCallback;
    var parts = std.mem.splitScalar(u8, query, '&');
    var params: struct { state: ?[]const u8 = null, code: ?[]const u8 = null, err: ?[]const u8 = null, iss: ?[]const u8 = null } = .{};
    while (parts.next()) |part| {
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
        const key = try decode(a, part[0..eq]);
        const dest = if (eql(u8, key, "state")) &params.state else if (eql(u8, key, "code")) &params.code else if (eql(u8, key, "error")) &params.err else if (eql(u8, key, "iss")) &params.iss else continue;
        if (dest.* != null) return error.InvalidOAuthCallback;
        dest.* = try decode(a, part[eq + 1 ..]);
    }
    const returned_state = params.state orelse return error.InvalidOAuthCallback;
    if (returned_state.len != state.len or !std.crypto.timing_safe.eql([22]u8, state.*, returned_state[0..22].*))
        return error.InvalidOAuthCallback;
    if (params.iss) |iss| {
        if (!eql(u8, issuer, iss)) return error.InvalidOAuthCallback;
    } else if (iss_required) return error.InvalidOAuthCallback;
    if (params.err != null) {
        if (params.code != null) return error.InvalidOAuthCallback;
        return error.McpOAuthConsentDenied;
    }
    const code = params.code orelse return error.InvalidOAuthCallback;
    if (code.len == 0) return error.InvalidOAuthCallback;
    return code;
}

fn decode(a: Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        var c = input[i];
        if (c == '%') {
            if (i + 2 >= input.len or !std.ascii.isHex(input[i + 1]) or !std.ascii.isHex(input[i + 2])) return error.InvalidOAuthCallback;
            c = std.fmt.parseInt(u8, input[i + 1 .. i + 3], 16) catch unreachable;
            i += 2;
        } else if (c == '+') c = ' ';
        if (std.ascii.isControl(c)) return error.InvalidOAuthCallback;
        try out.append(a, c);
    }
    return out.items;
}

test "OAuth URLs require HTTPS or an explicitly permitted numeric loopback" {
    const t = std.testing;
    for ([_][]const u8{
        "http://localhost/mcp",           "http://127.0.0.1.example/mcp",        "http://127.1/mcp",
        "http://127.0.0.1@elsewhere/mcp", "https://user@example.com/mcp",        "https://example.com/mcp#fragment",
        "https://%65xample.com/mcp",      "https://example.com\\@127.0.0.1/mcp", "https://example.com/mcp?secret=fixture",
    }) |url| try t.expectError(error.UnsafeOAuthUrl, resourceUri(url));
    try t.expectError(error.UnsafeOAuthUrl, validateUrl("http://127.0.0.1/token", false));
    _ = try resourceUri("http://127.0.0.1:12345/mcp");
    _ = try resourceUri("http://[::1]:12345/mcp");
    _ = try resourceUri("https://mcp.example/mcp");
}
