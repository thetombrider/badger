const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ProviderPreset = @import("types.zig").ProviderPreset;

/// Only non-secret launch parameters belong in this spec.
pub const PeerSpawnSpec = struct {
    exe: []const u8,
    bus: []const u8,
    session_id: []const u8,
    // Absolute so it still identifies the same room from a worktree.
    session_root: ?[]const u8 = null,
    name: []const u8,
    spawner: []const u8,
    task: []const u8,
    provider: ProviderPreset,
    base_url: []const u8,
    model: []const u8,
    api_version: ?[]const u8 = null,
    system_prompt: ?[]const u8 = null,
    skills: []const []const u8 = &.{},
    worktree: ?[]const u8 = null,
    mode: enum { headless, interactive } = .headless,
    key_socket: ?[]const u8 = null,
    reservation: ?[]const u8 = null,
};

pub const PeerArgv = struct {
    args: std.ArrayList([]const u8) = .empty,
    bus_path: ?[:0]u8 = null,
    prompt: ?[]u8 = null,

    pub fn deinit(self: *PeerArgv, gpa: Allocator) void {
        self.args.deinit(gpa);
        if (self.bus_path) |path| gpa.free(path);
        if (self.prompt) |prompt| gpa.free(prompt);
    }
};

pub fn buildPeerArgv(gpa: Allocator, io: Io, spec: PeerSpawnSpec) !PeerArgv {
    var result: PeerArgv = .{};
    errdefer result.deinit(gpa);
    // Resolve from the parent cwd. Never silently give a worktree peer a relative bus.
    if (spec.worktree != null and !std.fs.path.isAbsolute(spec.bus)) {
        result.bus_path = try Io.Dir.cwd().realPathFileAlloc(io, spec.bus, gpa);
    }
    const args = &result.args;
    try args.append(gpa, spec.exe);
    if (spec.mode == .headless) try args.append(gpa, "peer");
    try args.appendSlice(gpa, &.{
        "--bus",      result.bus_path orelse spec.bus,
        "--name",     spec.name,
        "--spawner",  spec.spawner,
        "--provider", spec.provider.asString(),
        "--base-url", spec.base_url,
        "--model",    spec.model,
    });
    if (spec.reservation) |id| try args.appendSlice(gpa, &.{ "--peer-reservation", id });
    if (spec.session_id.len > 0) try args.appendSlice(gpa, &.{ "--session", spec.session_id });
    if (spec.session_root) |root| try args.appendSlice(gpa, &.{ "--session-root", root });
    if (spec.api_version) |version| try args.appendSlice(gpa, &.{ "--api-version", version });
    if (spec.system_prompt) |prompt| try args.appendSlice(gpa, &.{ "--system-prompt", prompt });
    for (spec.skills) |skill| try args.appendSlice(gpa, &.{ "--skill", skill });

    switch (spec.mode) {
        .headless => try args.appendSlice(gpa, &.{ "--task", spec.task }),
        .interactive => {
            if (spec.key_socket) |path| try args.appendSlice(gpa, &.{ "--peer-key-socket", path });
            result.prompt = try std.fmt.allocPrint(
                gpa,
                "Sibling peer '{s}' spawned you with this task:\n{s}\n\nCollaborate with '{s}' and other sibling peers via `send_message` and `read_messages`. Only send messages with real results or questions (no empty acknowledgments). You are also a full interactive session — the user may type follow-up prompts directly into your terminal.",
                .{ spec.spawner, spec.task, spec.spawner },
            );
            try args.append(gpa, result.prompt.?);
        },
    }
    return result;
}

/// Override only the child's environment, using the provider's first lookup slot.
pub fn credentialEnv(gpa: Allocator, parent: *const std.process.Environ.Map, provider: ProviderPreset, key: []const u8) !std.process.Environ.Map {
    var env = try parent.clone(gpa);
    errdefer env.deinit();
    try env.put(if (provider == .custom) "BADGER_API_KEY" else provider.defaultEnvKey(), key);
    return env;
}

fn flagValue(args: []const []const u8, flag: []const u8) ?[]const u8 {
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, flag) and i + 1 < args.len) return args[i + 1];
    }
    return null;
}

test "both peer modes preserve session and Azure flags and resolve worktree bus without an API key flag" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const relative_bus = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(relative_bus);
    const absolute_bus = try Io.Dir.cwd().realPathFileAlloc(io, relative_bus, gpa);
    defer gpa.free(absolute_bus);

    for ([_]@FieldType(PeerSpawnSpec, "mode"){ .headless, .interactive }) |mode| {
        const spec: PeerSpawnSpec = .{
            .exe = "badger",
            .bus = relative_bus,
            .session_id = "session-123",
            .session_root = absolute_bus,
            .name = "reviewer",
            .spawner = "main",
            .task = "review changes",
            .provider = .azure_foundry,
            .base_url = "https://example.invalid",
            .model = "deployment",
            .api_version = "2025-01-01-preview",
            .system_prompt = "Review carefully.",
            .skills = &.{ "first", "second" },
            .worktree = "worktrees/reviewer",
            .mode = mode,
            .reservation = "launch-id",
        };
        var argv = try buildPeerArgv(gpa, io, spec);
        defer argv.deinit(gpa);
        const args = argv.args.items;
        for (args) |arg| try std.testing.expect(!std.mem.eql(u8, arg, "--api-key"));
        const bus = flagValue(args, "--bus").?;
        try std.testing.expect(std.fs.path.isAbsolute(bus));
        try std.testing.expectEqualStrings(absolute_bus, bus);
        try std.testing.expectEqualStrings(spec.session_id, flagValue(args, "--session").?);
        try std.testing.expectEqualStrings(spec.session_root.?, flagValue(args, "--session-root").?);
        try std.testing.expectEqualStrings(spec.reservation.?, flagValue(args, "--peer-reservation").?);
        try std.testing.expectEqualStrings(spec.api_version.?, flagValue(args, "--api-version").?);
        try std.testing.expectEqualStrings(spec.system_prompt.?, flagValue(args, "--system-prompt").?);
        try std.testing.expectEqualStrings("first", flagValue(args, "--skill").?);
        if (mode == .headless) {
            try std.testing.expectEqualStrings("peer", args[1]);
            try std.testing.expectEqualStrings(spec.task, flagValue(args, "--task").?);
        } else {
            try std.testing.expectEqualStrings("--bus", args[1]);
            try std.testing.expect(std.mem.indexOf(u8, args[args.len - 1], spec.task) != null);
        }

        var shared = spec;
        shared.worktree = null;
        var shared_argv = try buildPeerArgv(gpa, io, shared);
        defer shared_argv.deinit(gpa);
        try std.testing.expectEqualStrings(relative_bus, flagValue(shared_argv.args.items, "--bus").?);
    }
}

test "explicit peer key overrides ambient keys without changing the parent environment" {
    const gpa = std.testing.allocator;
    var parent: std.process.Environ.Map = .init(gpa);
    defer parent.deinit();
    try parent.put("BADGER_API_KEY", "generic");
    try parent.put("OPENAI_API_KEY", "ambient-openai");
    try parent.put("AZURE_OPENAI_API_KEY", "ambient-azure");
    try parent.put("PATH", "/bin");
    for ([_]ProviderPreset{ .custom, .openai, .azure_foundry }) |provider| {
        var env = try credentialEnv(gpa, &parent, provider, "explicit-test-key");
        defer env.deinit();
        try std.testing.expectEqualStrings("explicit-test-key", provider.resolveApiKeyFromEnv(&env));
        try std.testing.expectEqualStrings("/bin", env.get("PATH").?);
    }
    try std.testing.expectEqualStrings("generic", parent.get("BADGER_API_KEY").?);
    try std.testing.expectEqualStrings("ambient-openai", parent.get("OPENAI_API_KEY").?);
    try std.testing.expectEqualStrings("ambient-azure", ProviderPreset.azure_foundry.resolveApiKeyFromEnv(&parent));
}
