const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const eql = std.mem.eql;

const repo_url = "https://github.com/thetombrider/badger.git";
const branch = "main";
const binary = "badger";
const artifact = "out/bin/badger";
const git_options: []const []const u8 = &.{
    "git",
    "-c",
    "protocol.allow=never",
    "-c",
    "protocol.https.allow=always",
    "-c",
    "http." ++ repo_url ++ ".sslVerify=true",
    "-c",
    "http." ++ repo_url ++ ".followRedirects=false",
    "-c",
    "fetch.fsckObjects=true",
    "-c",
    "core.hooksPath=/dev/null",
};

pub fn run(arena: Allocator, io: Io, env: *const Env, install: bool, built_revision: ?[]const u8) !void {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.UnsupportedPlatform;
    const current = if (install) null else built_revision orelse return error.UnmanagedInstall;
    if (current) |revision| if (!isRevision(revision)) return error.UnmanagedInstall;
    const home_path = env.get("HOME") orelse return error.InvalidHome;
    if (!std.fs.path.isAbsolute(home_path)) return error.InvalidHome;
    const home = try Io.Dir.openDirAbsolute(io, home_path, .{});
    defer home.close(io);
    const config = try openInstallDir(io, home, ".badger", install);
    defer config.close(io);
    const bin = try openInstallDir(io, config, "bin", install);
    defer bin.close(io);

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const bin_path = path_buf[0..try bin.realPath(io, &path_buf)];
    const dest = try std.fs.path.join(arena, &.{ bin_path, binary });
    if (!install) {
        const executable = try std.process.executablePathAlloc(io, arena);
        if (!eql(u8, dest, executable)) return error.UnmanagedInstall;
    }
    const lock = lockInstall(io, bin) catch |err| switch (err) {
        error.WouldBlock => return error.UpdateInProgress,
        else => return err,
    };
    defer lock.close(io);
    const before = try installState(io, bin, install);

    const stage_name = try createStage(io, bin);
    defer bin.deleteTree(io, &stage_name) catch {};
    const stage = try bin.openDir(io, &stage_name, .{ .follow_symlinks = false });
    defer stage.close(io);
    const stage_path = try std.fs.path.join(arena, &.{ bin_path, &stage_name });
    const source = try std.fs.path.join(arena, &.{ stage_path, "source" });
    const prefix = try std.fs.path.join(arena, &.{ stage_path, "out" });

    const git_env = try gitEnvironment(arena, env, bin_path);
    // Refuse URL rewrites while still letting Git use configured credential helpers.
    const url = try git(arena, io, &git_env, stage_path, &.{ "ls-remote", "--get-url", repo_url }, error.FetchFailed);
    if (!eql(u8, std.mem.trimEnd(u8, url, "\r\n"), repo_url)) return error.RewrittenUrl;
    _ = try git(arena, io, &git_env, stage_path, &.{
        "clone", "--no-checkout", "--single-branch", "--branch", branch, "--no-tags", "--template=", "--", repo_url, "source",
    }, error.FetchFailed);
    const revision = try parseRevision(try git(arena, io, &git_env, source, &.{ "rev-parse", "--verify", "HEAD^{commit}" }, error.FetchFailed));
    if (current) |old| {
        if (eql(u8, old, revision)) {
            try say(arena, io, "Badger is already up to date ({s}).\n", .{old});
            return;
        }
        _ = try git(arena, io, &git_env, source, &.{ "merge-base", "--is-ancestor", old, revision }, error.NonFastForward);
    }

    _ = try git(arena, io, &git_env, source, &.{ "checkout", "--detach", revision }, error.FetchFailed);
    try say(arena, io, "Building Badger from main ({s})…\n", .{revision});
    const build_flag = try std.fmt.allocPrint(arena, "-Dupdate-revision={s}", .{revision});
    _ = try command(arena, io, null, source, &.{ "zig", "build", "-Doptimize=ReleaseFast", build_flag, "--prefix", prefix }, error.BuildFailed);

    const staged_path = try std.fs.path.join(arena, &.{ stage_path, artifact });
    try checkArtifact(io, stage);
    const version = try command(arena, io, null, stage_path, &.{ staged_path, "--version" }, error.InvalidBuild);
    if (!matchesVersion(version, revision)) return error.InvalidBuild;
    try publish(io, bin, stage, before);

    // Do not report a failed update if only the final status write fails.
    say(arena, io, "{s} Badger at {s} ({s}).\n", .{ if (install) "Installed" else "Updated", dest, revision }) catch {};
}

fn openInstallDir(io: Io, parent: Io.Dir, name: []const u8, install: bool) !Io.Dir {
    if (install) parent.createDir(io, name, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const dir = parent.openDir(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.UnmanagedInstall,
        else => return err,
    };
    errdefer dir.close(io);
    const stat = try dir.stat(io);
    if (stat.permissions.toMode() & 0o022 != 0) return error.SharedInstallDirectory;
    return dir;
}

fn lockInstall(io: Io, bin: Io.Dir) !Io.File {
    const name = ".update.lock";
    return bin.createFile(io, name, .{
        .exclusive = true,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = .fromMode(0o600),
    }) catch |err| switch (err) {
        error.PathAlreadyExists => bin.openFile(io, name, .{
            .mode = .read_write,
            .follow_symlinks = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }),
        else => err,
    };
}

fn installState(io: Io, bin: Io.Dir, install: bool) !?Io.File.Stat {
    const existing = bin.statFile(io, binary, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return if (install) null else error.UnmanagedInstall,
        else => return err,
    };
    if (install) return error.AlreadyExists;
    if (existing.kind != .file) return error.UnmanagedInstall;
    return existing;
}

fn createStage(io: Io, bin: Io.Dir) ![40]u8 {
    while (true) {
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        const name = ".update-".* ++ std.fmt.bytesToHex(random, .lower);
        bin.createDir(io, &name, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return name;
    }
}

fn checkArtifact(io: Io, stage: Io.Dir) !void {
    const stat = stage.statFile(io, artifact, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.InvalidBuild,
        else => return err,
    };
    if (stat.kind != .file or stat.size == 0 or stat.permissions.toMode() & 0o100 == 0) return error.InvalidBuild;
    const file = try stage.openFile(io, artifact, .{ .follow_symlinks = false });
    defer file.close(io);
    try file.sync(io);
}

fn publish(io: Io, bin: Io.Dir, stage: Io.Dir, before: ?Io.File.Stat) !void {
    if (before) |old| {
        const now = (try installState(io, bin, false)).?;
        if (old.inode != now.inode or old.size != now.size or old.ctime.nanoseconds != now.ctime.nanoseconds)
            return error.InstallChanged;
        try stage.rename(artifact, bin, binary, io);
    } else {
        stage.renamePreserve(artifact, bin, binary, io) catch |err| switch (err) {
            error.PathAlreadyExists => return error.AlreadyExists,
            else => return err,
        };
    }
}

fn isRevision(revision: []const u8) bool {
    if (revision.len != 40) return false;
    for (revision) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

fn parseRevision(output: []const u8) ![]const u8 {
    const revision = std.mem.trimEnd(u8, output, "\r\n");
    if (!isRevision(revision)) return error.InvalidRevision;
    return revision;
}

fn matchesVersion(output: []const u8, revision: []const u8) bool {
    const prefix = "badger ";
    const separator = " (commit ";
    if (!std.mem.startsWith(u8, output, prefix) or !std.mem.endsWith(u8, output, ")\n")) return false;
    const split = std.mem.indexOf(u8, output, separator) orelse return false;
    if (split <= prefix.len or std.mem.indexOfScalar(u8, output[0..split], '\n') != null) return false;
    return eql(u8, output[split + separator.len .. output.len - 2], revision);
}

fn gitEnvironment(arena: Allocator, env: *const Env, ceiling: []const u8) !Env {
    var clean: Env = .init(arena);
    var it = env.iterator();
    while (it.next()) |entry| {
        if (!std.mem.startsWith(u8, entry.key_ptr.*, "GIT_")) try clean.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    try clean.put("GIT_TERMINAL_PROMPT", "0");
    try clean.put("GIT_CEILING_DIRECTORIES", ceiling);
    return clean;
}

fn git(arena: Allocator, io: Io, env: *const Env, cwd: []const u8, args: []const []const u8, failure: anyerror) ![]const u8 {
    const argv = try std.mem.concat(arena, []const u8, &.{ git_options, args });
    return command(arena, io, env, cwd, argv, failure);
}

fn command(arena: Allocator, io: Io, env: ?*const Env, cwd: []const u8, argv: []const []const u8, failure: anyerror) ![]const u8 {
    const result = std.process.run(arena, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch |err| {
        stderr(arena, io, "Could not run {s}: {s}\n", .{ std.fs.path.basename(argv[0]), @errorName(err) });
        return failure;
    };
    if (result.term != .exited or result.term.exited != 0) {
        if (result.stderr.len != 0) Io.File.stderr().writeStreamingAll(io, result.stderr) catch {};
        return failure;
    }
    return result.stdout;
}

fn say(arena: Allocator, io: Io, comptime fmt: []const u8, args: anytype) !void {
    try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(arena, fmt, args));
}

fn stderr(arena: Allocator, io: Io, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(arena, fmt, args) catch return;
    Io.File.stderr().writeStreamingAll(io, text) catch {};
}

pub fn reportError(arena: Allocator, io: Io, err: anyerror) void {
    const message = switch (err) {
        error.UnsupportedPlatform => "Managed updates support macOS and Linux only.",
        error.InvalidHome => "Set HOME to an absolute path.",
        error.UnmanagedInstall => "This is not a managed install. Rebuild your checkout or use your package manager. To opt in, run `badger update --install`.",
        error.AlreadyExists => "~/.badger/bin/badger already exists. Nothing was replaced. If it is managed, run it with `update` instead.",
        error.SharedInstallDirectory => "Managed updates require ~/.badger and ~/.badger/bin not to be group- or world-writable.",
        error.UpdateInProgress => "Another Badger update is in progress.",
        error.InstallChanged => "The installed binary changed during the update. Retry from the installed binary.",
        error.RewrittenUrl => "Git rewrites the Badger repository URL. Remove the rewrite before retrying.",
        error.FetchFailed => "Could not fetch Badger from GitHub. Check Git, network access, and your GitHub credentials.",
        error.NonFastForward => "GitHub main does not contain the installed commit. Keep this binary or rebuild manually from a commit you trust.",
        error.BuildFailed => "Could not build Badger. Make sure that a compatible Zig compiler is on PATH.",
        error.InvalidBuild => "The new binary did not pass verification.",
        else => @errorName(err),
    };
    stderr(arena, io, "Badger update: {s}\n", .{message});
}

test "publish does not replace an unexpected destination" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bin = tmp.dir;
    try bin.createDirPath(io, "out/bin");
    try bin.writeFile(io, .{ .sub_path = artifact, .data = "candidate" });
    try bin.writeFile(io, .{ .sub_path = binary, .data = "old" });
    const before = try installState(io, bin, false);
    try std.testing.expectError(error.AlreadyExists, publish(io, bin, bin, null));
    try bin.writeFile(io, .{ .sub_path = binary, .data = "external change" });
    try std.testing.expectError(error.InstallChanged, publish(io, bin, bin, before));
    const contents = try bin.readFileAlloc(io, binary, gpa, .limited(128));
    defer gpa.free(contents);
    try std.testing.expectEqualStrings("external change", contents);
}
