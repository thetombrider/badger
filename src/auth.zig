const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const fs_atomic = @import("fs_atomic.zig");

pub const StoreBackend = enum {
    keychain,
    secret_service,
    auth_file,

    pub fn label(self: StoreBackend) []const u8 {
        return switch (self) {
            .keychain => "macOS Keychain",
            .secret_service => "Linux Secret Service",
            .auth_file => "~/.badger/auth.json (0600)",
        };
    }
};

pub const LoadedCredential = struct {
    key: []u8,
    backend: StoreBackend,

    pub fn deinit(self: *LoadedCredential, gpa: std.mem.Allocator) void {
        gpa.free(self.key);
    }
};

/// Saves an API key for `provider_name` in the OS keychain (macOS Keychain / Linux Secret Service)
/// and falls back to `~/.badger/auth.json` with `0600` permissions if the OS keychain cannot save it.
/// On macOS, fallback returns an error if Keychain could still take precedence over the file.
pub fn saveApiKey(
    gpa: std.mem.Allocator,
    io: Io,
    home_dir: ?[]const u8,
    provider_name: []const u8,
    api_key: []const u8,
) !StoreBackend {
    if (builtin.os.tag == .macos) {
        return saveMacOsApiKey(gpa, io, home_dir, provider_name, api_key, null);
    } else if (builtin.os.tag == .linux) {
        if (saveLinuxSecretService(io, provider_name, api_key)) {
            return .secret_service;
        }
    }

    try saveAuthFileKey(gpa, io, home_dir, provider_name, api_key);
    return .auth_file;
}

/// Loads a saved API key for `provider_name` from the OS keychain first, then `~/.badger/auth.json`.
pub fn loadApiKey(
    gpa: std.mem.Allocator,
    io: Io,
    home_dir: ?[]const u8,
    provider_name: []const u8,
) ?LoadedCredential {
    if (builtin.os.tag == .macos) {
        if (loadMacOsKeychain(gpa, io, provider_name, null)) |k| {
            return .{ .key = k, .backend = .keychain };
        }
    } else if (builtin.os.tag == .linux) {
        if (loadLinuxSecretService(gpa, io, provider_name)) |k| {
            return .{ .key = k, .backend = .secret_service };
        }
    }

    if (loadAuthFileKey(gpa, io, home_dir, provider_name)) |k| {
        return .{ .key = k, .backend = .auth_file };
    }
    return null;
}

/// Removes a saved API key for `provider_name` from both OS keychain (best-effort) and `~/.badger/auth.json`.
pub fn deleteApiKey(
    gpa: std.mem.Allocator,
    io: Io,
    home_dir: ?[]const u8,
    provider_name: []const u8,
) void {
    if (builtin.os.tag == .macos) {
        if (std.process.run(gpa, io, .{
            .argv = &.{ "security", "delete-generic-password", "-a", provider_name, "-s", "badger" },
        })) |res| {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
        } else |_| {}
    } else if (builtin.os.tag == .linux) {
        if (std.process.run(gpa, io, .{
            .argv = &.{ "secret-tool", "clear", "service", "badger", "provider", provider_name },
        })) |res| {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
        } else |_| {}
    }
    deleteAuthFileKey(gpa, io, home_dir, provider_name) catch {};
}

const security = "/usr/bin/security";
const keychain_save_argv = &.{ security, "-i", "-q" }; // Exactly one command, then EOF.

fn saveMacOsApiKey(
    gpa: std.mem.Allocator,
    io: Io,
    home_dir: ?[]const u8,
    provider_name: []const u8,
    api_key: []const u8,
    keychain: ?[]const u8,
) !StoreBackend {
    if (saveMacOsKeychain(io, provider_name, api_key, keychain)) return .keychain;

    // A failed upsert is not evidence that the old item is absent. Check
    // metadata (no password read) and distinguish not-found from other errors.
    const shadows_file = try keychainEntryCommand(gpa, io, .find, provider_name, keychain);
    if (api_key.len == 0) return error.EmptyCredential;
    try saveAuthFileKey(gpa, io, home_dir, provider_name, api_key);

    // Never retire the old item until the replacement file is in place. Do
    // not report success if removal failed or another matching item shadows it.
    if (shadows_file) _ = try keychainEntryCommand(gpa, io, .delete, provider_name, keychain);
    if (try keychainEntryCommand(gpa, io, .find, provider_name, keychain)) return error.AuthFileCredentialShadowed;
    return .auth_file;
}

fn keychainEntryCommand(
    gpa: std.mem.Allocator,
    io: Io,
    op: enum { find, delete },
    provider: []const u8,
    keychain: ?[]const u8,
) !bool {
    const command = switch (op) {
        .find => "find-generic-password",
        .delete => "delete-generic-password",
    };
    const argv = [_][]const u8{ security, command, "-a", provider, "-s", "badger", keychain orelse "" };
    const res = try std.process.run(gpa, io, .{ .argv = if (keychain == null) argv[0 .. argv.len - 1] else &argv });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (res.term == .exited) switch (res.term.exited) {
        0 => return true,
        // security returns errSecItemNotFound (-25300) modulo 256.
        44 => return false,
        else => {},
    };
    return switch (op) {
        .find => error.KeychainLookupFailed,
        .delete => error.KeychainDeleteFailed,
    };
}

// security's interactive reader has a 4 KiB buffer. Leave room for its NUL;
// a truncated line could store a truncated key and still report success.
const keychain_line_limit = 4095;

fn keychainSaveCommand(buf: []u8, provider_name: []const u8, api_key: []const u8, keychain: ?[]const u8) ![]const u8 {
    var writer: Io.Writer = .fixed(buf[0..@min(buf.len, keychain_line_limit)]);
    try writer.writeAll("add-generic-password -U -a ");
    try writeKeychainArgument(&writer, provider_name);
    // -X takes hex password data. No byte of the key can change the command
    // grammar, and security never receives the password in process argv.
    try writer.writeAll(" -s badger -X \"");
    for (api_key) |byte| try writer.writeAll(&std.fmt.hex(byte));
    try writer.writeByte('"');
    if (keychain) |path| {
        try writer.writeByte(' ');
        try writeKeychainArgument(&writer, path);
    }
    try writer.writeByte('\n');
    return writer.buffered();
}

fn writeKeychainArgument(writer: *Io.Writer, arg: []const u8) !void {
    try writer.writeByte('"');
    for (arg) |byte| {
        if (std.ascii.isControl(byte)) return error.InvalidKeychainArgument;
        if (byte == '"' or byte == '\\') try writer.writeByte('\\');
        try writer.writeByte(byte);
    }
    try writer.writeByte('"');
}

fn saveMacOsKeychain(io: Io, provider_name: []const u8, api_key: []const u8, keychain: ?[]const u8) bool {
    var buf: [keychain_line_limit]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const command = keychainSaveCommand(&buf, provider_name, api_key, keychain) catch return false;
    return runKeychainSave(io, command);
}

fn runKeychainSave(io: Io, command: []const u8) bool {
    var child = std.process.spawn(io, .{
        .argv = keychain_save_argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    defer child.kill(io);

    const stdin_file = child.stdin.?;
    stdin_file.writeStreamingAll(io, command) catch return false;
    stdin_file.close(io);
    child.stdin = null;
    return switch (child.wait(io) catch return false) {
        .exited => |c| c == 0,
        else => false,
    };
}

test "Keychain save sends a single encoded command on stdin and no secret in argv" {
    try std.testing.expectEqualSlices([]const u8, &.{ "/usr/bin/security", "-i", "-q" }, keychain_save_argv);
    const cases = [_]struct { account: []const u8, key: []const u8, line: []const u8 }{
        .{ .account = "openrouter", .key = "sk-test", .line = "add-generic-password -U -a \"openrouter\" -s badger -X \"736b2d74657374\"\n" },
        .{ .account = "some \"quoted\" \\ account", .key = "-\"'\\\n\r\x00\xff", .line = "add-generic-password -U -a \"some \\\"quoted\\\" \\\\ account\" -s badger -X \"2d22275c0a0d00ff\"\n" },
        .{ .account = "custom", .key = "", .line = "add-generic-password -U -a \"custom\" -s badger -X \"\"\n" },
    };
    var buf: [keychain_line_limit + 16]u8 = undefined;
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.line, try keychainSaveCommand(&buf, case.account, case.key, null));
    }
    for ([_][]const u8{ "bad\naccount", "bad\raccount", "bad\x00account" }) |account| {
        try std.testing.expectError(error.InvalidKeychainArgument, keychainSaveCommand(&buf, account, "key", null));
    }
    const oversized: [2048]u8 = @splat('a');
    try std.testing.expectError(error.WriteFailed, keychainSaveCommand(&buf, "custom", &oversized, null));
}

fn loadMacOsKeychain(gpa: std.mem.Allocator, io: Io, provider_name: []const u8, keychain: ?[]const u8) ?[]u8 {
    const argv = [_][]const u8{ security, "find-generic-password", "-a", provider_name, "-s", "badger", "-w", keychain orelse "" };
    const res = std.process.run(gpa, io, .{
        .argv = if (keychain == null) argv[0 .. argv.len - 1] else &argv,
    }) catch return null;
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return null;
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    return gpa.dupe(u8, trimmed) catch null;
}

fn saveLinuxSecretService(io: Io, provider_name: []const u8, api_key: []const u8) bool {
    var label_buf: [128]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "badger ({s})", .{provider_name}) catch "badger";
    var child = std.process.spawn(io, .{
        .argv = &.{ "secret-tool", "store", "--label", label, "service", "badger", "provider", provider_name },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;

    if (child.stdin) |stdin_file| {
        stdin_file.writeStreamingAll(io, api_key) catch {};
        stdin_file.close(io);
        child.stdin = null;
    }

    const term = child.wait(io) catch {
        child.kill(io);
        return false;
    };
    return switch (term) {
        .exited => |c| c == 0,
        else => false,
    };
}

fn loadLinuxSecretService(gpa: std.mem.Allocator, io: Io, provider_name: []const u8) ?[]u8 {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "secret-tool", "lookup", "service", "badger", "provider", provider_name },
    }) catch return null;
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return null;
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    return gpa.dupe(u8, trimmed) catch null;
}

pub fn saveAuthFileKey(
    gpa: std.mem.Allocator,
    io: Io,
    home_dir: ?[]const u8,
    provider_name: []const u8,
    api_key: []const u8,
) !void {
    const home = home_dir orelse return error.MissingHomeDir;
    const dir_path = try std.fmt.allocPrint(gpa, "{s}/.badger", .{home});
    defer gpa.free(dir_path);
    try Io.Dir.cwd().createDirPath(io, dir_path);

    const auth_path = try std.fmt.allocPrint(gpa, "{s}/.badger/auth.json", .{home});
    defer gpa.free(auth_path);

    var map: std.StringArrayHashMapUnmanaged([]u8) = .empty;
    defer {
        var it = map.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.*);
        }
        map.deinit(gpa);
    }

    loadAuthMapFromFile(gpa, io, auth_path, &map);

    if (map.getPtr(provider_name)) |existing| {
        gpa.free(existing.*);
        existing.* = try gpa.dupe(u8, api_key);
    } else {
        const k_dup = try gpa.dupe(u8, provider_name);
        errdefer gpa.free(k_dup);
        const v_dup = try gpa.dupe(u8, api_key);
        errdefer gpa.free(v_dup);
        try map.put(gpa, k_dup, v_dup);
    }

    try writeAuthMapFile(gpa, io, auth_path, &map);
}

pub fn loadAuthFileKey(
    gpa: std.mem.Allocator,
    io: Io,
    home_dir: ?[]const u8,
    provider_name: []const u8,
) ?[]u8 {
    const home = home_dir orelse return null;
    const auth_path = std.fmt.allocPrint(gpa, "{s}/.badger/auth.json", .{home}) catch return null;
    defer gpa.free(auth_path);

    var map: std.StringArrayHashMapUnmanaged([]u8) = .empty;
    defer {
        var it = map.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.*);
        }
        map.deinit(gpa);
    }
    loadAuthMapFromFile(gpa, io, auth_path, &map);
    const val = map.get(provider_name) orelse return null;
    if (val.len == 0) return null;
    return gpa.dupe(u8, val) catch null;
}

fn deleteAuthFileKey(
    gpa: std.mem.Allocator,
    io: Io,
    home_dir: ?[]const u8,
    provider_name: []const u8,
) !void {
    const home = home_dir orelse return;
    const auth_path = try std.fmt.allocPrint(gpa, "{s}/.badger/auth.json", .{home});
    defer gpa.free(auth_path);

    var map: std.StringArrayHashMapUnmanaged([]u8) = .empty;
    defer {
        var it = map.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.*);
        }
        map.deinit(gpa);
    }
    loadAuthMapFromFile(gpa, io, auth_path, &map);
    if (map.fetchSwapRemove(provider_name)) |kv| {
        gpa.free(kv.key);
        gpa.free(kv.value);
        try writeAuthMapFile(gpa, io, auth_path, &map);
    }
}

fn loadAuthMapFromFile(
    gpa: std.mem.Allocator,
    io: Io,
    auth_path: []const u8,
    map: *std.StringArrayHashMapUnmanaged([]u8),
) void {
    const file = Io.Dir.cwd().openFile(io, auth_path, .{}) catch return;
    defer file.close(io);
    var rbuf: [4096]u8 = undefined;
    var freader = file.reader(io, &rbuf);
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    _ = freader.interface.streamRemaining(&aw.writer) catch return;

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .string and entry.value_ptr.string.len > 0) {
            const k = gpa.dupe(u8, entry.key_ptr.*) catch continue;
            const v = gpa.dupe(u8, entry.value_ptr.string) catch {
                gpa.free(k);
                continue;
            };
            map.put(gpa, k, v) catch {
                gpa.free(k);
                gpa.free(v);
            };
        }
    }
}

fn writeAuthMapFile(
    gpa: std.mem.Allocator,
    io: Io,
    auth_path: []const u8,
    map: *const std.StringArrayHashMapUnmanaged([]u8),
) !void {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    var it = map.iterator();
    while (it.next()) |entry| {
        try jw.objectField(entry.key_ptr.*);
        try jw.write(entry.value_ptr.*);
    }
    try jw.endObject();
    try aw.writer.writeByte('\n');

    try fs_atomic.writeFileAtomic(gpa, io, auth_path, aw.written(), .{ .mode = 0o600, .sync = true });
}

// ============================================================================
// OAuth 2.0 PKCE (OpenRouter)
// ============================================================================

pub const PkcePair = struct {
    verifier: [43]u8,
    challenge: [43]u8,
    state: [22]u8,
};

pub fn generatePkcePair(io: Io) PkcePair {
    var verifier_raw: [32]u8 = undefined;
    io.random(&verifier_raw);
    var state_raw: [16]u8 = undefined;
    io.random(&state_raw);

    var pair: PkcePair = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&pair.verifier, &verifier_raw);
    _ = std.base64.url_safe_no_pad.Encoder.encode(&pair.state, &state_raw);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&pair.verifier, &digest, .{});
    _ = std.base64.url_safe_no_pad.Encoder.encode(&pair.challenge, &digest);
    return pair;
}

pub fn buildOpenRouterAuthUrl(
    gpa: std.mem.Allocator,
    challenge: []const u8,
    state: []const u8,
    callback_port: ?u16,
) ![]u8 {
    if (callback_port) |port| {
        return std.fmt.allocPrint(
            gpa,
            "https://openrouter.ai/auth?callback_url=http%3A%2F%2Flocalhost%3A{d}%2Fcallback&code_challenge={s}&code_challenge_method=S256&key_label=badger&state={s}",
            .{ port, challenge, state },
        );
    }
    return std.fmt.allocPrint(
        gpa,
        "https://openrouter.ai/auth?code_challenge={s}&code_challenge_method=S256&key_label=badger",
        .{challenge},
    );
}

/// Parses `GET /callback?code=...&state=... HTTP/1.1` and verifies `state` if expected.
pub fn parseCallbackRequest(gpa: std.mem.Allocator, raw_req: []const u8, expected_state: ?[]const u8) ![]u8 {
    const first_line_end = std.mem.indexOfAny(u8, raw_req, "\r\n") orelse raw_req.len;
    const first_line = raw_req[0..first_line_end];

    var parts = std.mem.tokenizeScalar(u8, first_line, ' ');
    _ = parts.next() orelse return error.InvalidCallbackRequest;
    const target = parts.next() orelse return error.InvalidCallbackRequest;

    const q_idx = std.mem.indexOfScalar(u8, target, '?') orelse return error.MissingAuthCode;
    const query = target[q_idx + 1 ..];

    var code_opt: ?[]u8 = null;
    errdefer if (code_opt) |c| gpa.free(c);
    var state_opt: ?[]u8 = null;
    defer if (state_opt) |s| gpa.free(s);

    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const k = kv[0..eq];
        const v = kv[eq + 1 ..];
        if (std.mem.eql(u8, k, "code")) {
            if (code_opt) |old| gpa.free(old);
            code_opt = try percentDecode(gpa, v);
        } else if (std.mem.eql(u8, k, "state")) {
            if (state_opt) |old| gpa.free(old);
            state_opt = try percentDecode(gpa, v);
        }
    }

    if (expected_state) |exp| {
        const got = state_opt orelse return error.StateMismatch;
        if (!std.mem.eql(u8, got, exp)) return error.StateMismatch;
    }

    const code = code_opt orelse return error.MissingAuthCode;
    if (code.len == 0) {
        gpa.free(code);
        return error.MissingAuthCode;
    }
    return code;
}

fn percentDecode(gpa: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            if (std.fmt.parseInt(u8, input[i + 1 .. i + 3], 16)) |byte| {
                try out.append(gpa, byte);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.append(gpa, if (input[i] == '+') ' ' else input[i]);
        i += 1;
    }
    return try out.toOwnedSlice(gpa);
}

pub fn exchangeOpenRouterCode(
    gpa: std.mem.Allocator,
    io: Io,
    code: []const u8,
    code_verifier: []const u8,
) ![]u8 {
    var body_aw: Io.Writer.Allocating = .init(gpa);
    defer body_aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &body_aw.writer };
    try jw.beginObject();
    try jw.objectField("code");
    try jw.write(code);
    try jw.objectField("code_verifier");
    try jw.write(code_verifier);
    try jw.objectField("code_challenge_method");
    try jw.write("S256");
    try jw.endObject();

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse("https://openrouter.ai/api/v1/auth/keys");
    var req = try client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .keep_alive = false,
    });
    defer req.deinit();

    const body = body_aw.written();
    req.transfer_encoding = .{ .content_length = body.len };
    var req_body = try req.sendBodyUnflushed(&.{});
    try req_body.writer.writeAll(body);
    try req_body.end();
    try req.connection.?.flush();

    var redirect_buf: [4096]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    if (response.head.status != .ok) {
        return error.OAuthExchangeFailed;
    }

    var transfer_buf: [4096]u8 = undefined;
    var decomp_buf: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, &decomp_buf);

    var resp_aw: Io.Writer.Allocating = .init(gpa);
    defer resp_aw.deinit();
    _ = try reader.streamRemaining(&resp_aw.writer);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp_aw.written(), .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidOAuthResponse;
    const key_val = parsed.value.object.get("key") orelse return error.InvalidOAuthResponse;
    if (key_val != .string or key_val.string.len == 0) return error.InvalidOAuthResponse;
    return try gpa.dupe(u8, key_val.string);
}

pub fn openBrowser(io: Io, url: []const u8) void {
    const argv: []const []const u8 = if (builtin.os.tag == .macos)
        &.{ "open", url }
    else if (builtin.os.tag == .linux)
        &.{ "xdg-open", url }
    else
        return;

    _ = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch {};
}

/// Runs the full OpenRouter OAuth 2.0 PKCE flow (localhost callback by default, or headless code paste).
/// Prints instructions directly to stdout and returns the newly minted API key.
pub fn runOpenRouterPkceLogin(gpa: std.mem.Allocator, io: Io, headless: bool) ![]u8 {
    const pair = generatePkcePair(io);

    if (headless) {
        const url = try buildOpenRouterAuthUrl(gpa, &pair.challenge, &pair.state, null);
        defer gpa.free(url);
        const msg = try std.fmt.allocPrint(
            gpa,
            "\n  Open this URL in your browser to authorize badger with OpenRouter:\n  {s}\n\n  Paste the authorization code here and press Enter: ",
            .{url},
        );
        defer gpa.free(msg);
        Io.File.stdout().writeStreamingAll(io, msg) catch {};

        var in_buf: [1024]u8 = undefined;
        var freader = Io.File.stdin().reader(io, &in_buf);
        const line = freader.interface.takeDelimiter('\n') catch return error.MissingAuthCode;
        const code = std.mem.trim(u8, line orelse return error.MissingAuthCode, " \t\r\n");
        if (code.len == 0) return error.MissingAuthCode;
        return try exchangeOpenRouterCode(gpa, io, code, &pair.verifier);
    }

    const bind_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    const port = server.socket.address.getPort();
    const url = try buildOpenRouterAuthUrl(gpa, &pair.challenge, &pair.state, port);
    defer gpa.free(url);

    const msg = try std.fmt.allocPrint(
        gpa,
        "\n  Opening OpenRouter OAuth login in your browser...\n  If it doesn't open automatically, visit:\n  {s}\n\n  Waiting for callback on http://localhost:{d}/callback ...\n",
        .{ url, port },
    );
    defer gpa.free(msg);
    Io.File.stdout().writeStreamingAll(io, msg) catch {};
    openBrowser(io, url);

    var stream = try server.accept(io);
    defer stream.close(io);

    var req_buf: [4096]u8 = undefined;
    var sreader = stream.reader(io, &req_buf);
    var raw_line_buf: [4096]u8 = undefined;
    const n = sreader.interface.readSliceShort(&raw_line_buf) catch 0;
    const raw_req = raw_line_buf[0..n];

    const code = parseCallbackRequest(gpa, raw_req, &pair.state) catch |err| {
        const err_resp =
            "HTTP/1.1 400 Bad Request\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n" ++
            "<html><body><h2>badger OAuth failed</h2><p>Missing or invalid authorization code.</p></body></html>";
        var wbuf: [512]u8 = undefined;
        var swriter = stream.writer(io, &wbuf);
        swriter.interface.writeAll(err_resp) catch {};
        swriter.interface.flush() catch {};
        return err;
    };
    defer gpa.free(code);

    const ok_resp =
        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n" ++
        "<html><body style=\"font-family:system-ui;padding:2rem\"><h2>Authenticated with badger</h2><p>You can close this tab and return to your terminal.</p></body></html>";
    var wbuf: [512]u8 = undefined;
    var swriter = stream.writer(io, &wbuf);
    swriter.interface.writeAll(ok_resp) catch {};
    swriter.interface.flush() catch {};

    return try exchangeOpenRouterCode(gpa, io, code, &pair.verifier);
}

test "macOS Keychain fallback rotates long credentials only after the file is saved" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    const path = try std.fs.path.join(gpa, &.{ home, "disposable keychain.keychain-db" });
    defer gpa.free(path);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    const create = try std.process.run(gpa, io, .{ .argv = &.{ security, "create-keychain", "-p", "test-only", path }, .timeout = timeout });
    defer gpa.free(create.stdout);
    defer gpa.free(create.stderr);
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, create.term);
    defer {
        if (std.process.run(gpa, io, .{ .argv = &.{ security, "delete-keychain", path }, .timeout = timeout })) |remove| {
            gpa.free(remove.stdout);
            gpa.free(remove.stderr);
        } else |_| {}
    }

    // Force the atomic replacement to fail without changing permissions or
    // depending on whether the test process has elevated privileges.
    try tmp.dir.createDirPath(io, "blocked/.badger/auth.json");
    const blocked_home = try std.fs.path.join(gpa, &.{ home, "blocked" });
    defer gpa.free(blocked_home);

    const long_key: [3072]u8 = @splat('k');
    const cases = [_]struct { provider: []const u8, old_key: ?[]const u8 }{
        .{ .provider = "fallback-new", .old_key = null },
        .{ .provider = "fallback-rotation", .old_key = "old-disposable-key" },
    };
    for (cases) |case| {
        try t.expect(!try keychainEntryCommand(gpa, io, .find, case.provider, path));
        if (case.old_key) |old| {
            try t.expectEqual(StoreBackend.keychain, try saveMacOsApiKey(gpa, io, home, case.provider, old, path));
            const duplicate = try std.fmt.allocPrint(gpa, "add-generic-password -a {s} -s badger -X 66616b65 \"{s}\"\n", .{ case.provider, path });
            defer gpa.free(duplicate);
            try t.expect(!runKeychainSave(io, duplicate)); // A failed security -i command must return nonzero at EOF.

            for ([_]?[]const u8{ null, blocked_home }) |unwritable_home| {
                if (saveMacOsApiKey(gpa, io, unwritable_home, case.provider, &long_key, path)) |_| {
                    return error.TestUnexpectedResult;
                } else |_| {}
                const retained = loadMacOsKeychain(gpa, io, case.provider, path) orelse return error.TestUnexpectedResult;
                defer gpa.free(retained);
                try t.expectEqualStrings(old, retained);
            }
        }

        try t.expectEqual(StoreBackend.auth_file, try saveMacOsApiKey(gpa, io, home, case.provider, &long_key, path));
        try t.expect(loadMacOsKeychain(gpa, io, case.provider, path) == null);
        const persisted = loadAuthFileKey(gpa, io, home, case.provider) orelse return error.TestUnexpectedResult;
        defer gpa.free(persisted);
        try t.expectEqualStrings(&long_key, persisted);
    }
}

test "auth.json saves, loads, isolates providers, and deletes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_home = "/tmp/badger_test_auth_home";
    Io.Dir.cwd().deleteTree(io, tmp_home) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_home) catch {};

    try saveAuthFileKey(gpa, io, tmp_home, "openrouter", "sk-or-test-1");
    try saveAuthFileKey(gpa, io, tmp_home, "opencode-go", "oc-test-2");

    const k1 = loadAuthFileKey(gpa, io, tmp_home, "openrouter") orelse return error.TestUnexpectedResult;
    defer gpa.free(k1);
    try std.testing.expectEqualStrings("sk-or-test-1", k1);

    const k2 = loadAuthFileKey(gpa, io, tmp_home, "opencode-go") orelse return error.TestUnexpectedResult;
    defer gpa.free(k2);
    try std.testing.expectEqualStrings("oc-test-2", k2);

    try deleteAuthFileKey(gpa, io, tmp_home, "openrouter");
    try std.testing.expect(loadAuthFileKey(gpa, io, tmp_home, "openrouter") == null);
}

test "PKCE pair and callback URL parsing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const pair = generatePkcePair(io);
    try std.testing.expectEqual(@as(usize, 43), pair.verifier.len);
    try std.testing.expectEqual(@as(usize, 43), pair.challenge.len);

    const url = try buildOpenRouterAuthUrl(gpa, &pair.challenge, &pair.state, 51423);
    defer gpa.free(url);
    try std.testing.expect(std.mem.indexOf(u8, url, "localhost%3A51423%2Fcallback") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "code_challenge_method=S256") != null);

    const raw_req = "GET /callback?code=abc%2D123&state=mystate HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const code = try parseCallbackRequest(gpa, raw_req, "mystate");
    defer gpa.free(code);
    try std.testing.expectEqualStrings("abc-123", code);

    try std.testing.expectError(error.StateMismatch, parseCallbackRequest(gpa, raw_req, "wrongstate"));
}
