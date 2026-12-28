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
const stage_prefix = ".update-";
const stage_lease = ".badger-stage";
const StageName = [stage_prefix.len + 32]u8;
// Darwin's <sys/proc_info.h>: PROC_PIDREGIONPATHINFO returns the vnode
// backing a mapped region. Only the device and inode fields are needed.
const DarwinRegionPathInfo = extern struct {
    region: [96]u8,
    dev: u32,
    mode_and_nlink: u32,
    ino: u64,
    rest: [1160]u8,
};
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *DarwinRegionPathInfo, size: c_int) c_int;
extern "c" fn getpgrp() std.posix.pid_t;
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
        const deleted = " (deleted)";
        const path = if (builtin.os.tag == .linux and std.mem.endsWith(u8, executable, deleted))
            executable[0 .. executable.len - deleted.len]
        else
            executable;
        if (!eql(u8, dest, path)) return error.UnmanagedInstall;
    }
    const lock = lockInstall(io, bin) catch |err| switch (err) {
        error.WouldBlock => return error.UpdateInProgress,
        else => return err,
    };
    defer lock.close(io);
    const before = try installState(io, bin, install);
    if (!install) try checkRunningImage(io, bin, before.?);
    reapStages(arena, io, bin) catch {};

    const stage_name = try createStage(io, bin);
    const stage = try bin.openDir(io, &stage_name, .{ .follow_symlinks = false });
    defer stage.close(io);
    const lease = try stage.createFile(io, stage_lease, .{
        .read = true,
        .exclusive = true,
        .lock = .exclusive,
        .permissions = .fromMode(0o600),
    });
    defer lease.close(io);
    var runner: StageRunner = .{};
    defer if (runner.can_remove_stage) {
        bin.deleteTree(io, &stage_name) catch {};
    };
    // Record the shared process group before any child can use the stage. The
    // locked lease excludes reapers during setup; after parent death the group
    // still guards the stage, including during spawn and after child exec.
    const pgid = try processGroup();
    var group_buf: [32]u8 = undefined;
    try lease.writePositionalAll(io, try std.fmt.bufPrint(&group_buf, "{d}\n", .{pgid}), 0);
    const stage_path = try std.fs.path.join(arena, &.{ bin_path, &stage_name });
    const source = try std.fs.path.join(arena, &.{ stage_path, "source" });
    const prefix = try std.fs.path.join(arena, &.{ stage_path, "out" });

    const git_env = try gitEnvironment(arena, env, bin_path);
    // Refuse URL rewrites while still letting Git use configured credential helpers.
    const url = try runner.git(arena, io, &git_env, stage_path, &.{ "ls-remote", "--get-url", repo_url }, error.FetchFailed);
    if (!eql(u8, std.mem.trimEnd(u8, url, "\r\n"), repo_url)) return error.RewrittenUrl;
    _ = try runner.git(arena, io, &git_env, stage_path, &.{
        "clone", "--no-checkout", "--single-branch", "--branch", branch, "--no-tags", "--template=", "--", repo_url, "source",
    }, error.FetchFailed);
    const revision = try parseRevision(try runner.git(arena, io, &git_env, source, &.{ "rev-parse", "--verify", "HEAD^{commit}" }, error.FetchFailed));
    if (current) |old| {
        if (eql(u8, old, revision)) {
            try say(arena, io, "Badger is already up to date ({s}).\n", .{old});
            return;
        }
        _ = try runner.git(arena, io, &git_env, source, &.{ "merge-base", "--is-ancestor", old, revision }, error.NonFastForward);
    }

    _ = try runner.git(arena, io, &git_env, source, &.{ "checkout", "--detach", revision }, error.FetchFailed);
    try say(arena, io, "Building Badger from main ({s})…\n", .{revision});
    const build_flag = try std.fmt.allocPrint(arena, "-Dupdate-revision={s}", .{revision});
    _ = try runner.command(arena, io, null, source, &.{ "zig", "build", "-Doptimize=ReleaseFast", build_flag, "--prefix", prefix }, error.BuildFailed);

    const staged_path = try std.fs.path.join(arena, &.{ stage_path, artifact });
    try checkArtifact(io, stage);
    const version = try runner.command(arena, io, null, stage_path, &.{ staged_path, "--version" }, error.InvalidBuild);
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
    const dir = parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true }) catch |err| switch (err) {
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

// Match the image the kernel loaded, not another open of the executable's path.
// On Darwin that path can point to the new binary after an atomic replacement.
fn checkRunningImage(io: Io, bin: Io.Dir, installed: Io.File.Stat) !void {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var running: linux.Statx = undefined;
            var dest: linux.Statx = undefined;
            const mask: linux.STATX = .{ .INO = true };
            if (linux.errno(linux.statx(linux.AT.FDCWD, "/proc/self/exe", 0, mask, &running)) != .SUCCESS or
                linux.errno(linux.statx(bin.handle, binary, linux.AT.SYMLINK_NOFOLLOW, mask, &dest)) != .SUCCESS or
                !running.mask.INO or !dest.mask.INO or dest.ino != installed.inode or
                running.ino != dest.ino or running.dev_major != dest.dev_major or running.dev_minor != dest.dev_minor)
                return error.InstallChanged;
        },
        .macos => {
            var running: DarwinRegionPathInfo = undefined;
            const size = @sizeOf(DarwinRegionPathInfo);
            const region_path_info = 8; // PROC_PIDREGIONPATHINFO
            if (proc_pidinfo(std.c.getpid(), region_path_info, @intFromPtr(&checkRunningImage), &running, size) != size)
                return error.InstallChanged;
            const file = try bin.openFile(io, binary, .{ .follow_symlinks = false });
            defer file.close(io);
            var dest: std.c.Stat = undefined;
            if (std.c.fstat(file.handle, &dest) != 0 or dest.ino != installed.inode or
                running.ino != dest.ino or running.dev != @as(u32, @bitCast(dest.dev)))
                return error.InstallChanged;
        },
        else => unreachable,
    }
}

fn createStage(io: Io, bin: Io.Dir) !StageName {
    while (true) {
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        const name = stage_prefix.* ++ std.fmt.bytesToHex(random, .lower);
        bin.createDir(io, &name, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return name;
    }
}

fn reapStages(arena: Allocator, io: Io, bin: Io.Dir) !void {
    var candidates: std.ArrayList(StageName) = .empty;
    var entries = bin.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.name.len != @sizeOf(StageName) or !std.mem.startsWith(u8, entry.name, stage_prefix) or
            !isLowerHex(entry.name[stage_prefix.len..])) continue;
        try candidates.append(arena, entry.name[0..@sizeOf(StageName)].*);
    }
    for (candidates.items) |*name| {
        const stage = bin.openDir(io, name, .{ .follow_symlinks = false }) catch continue;
        defer stage.close(io);
        // Unmarked directories can be unrelated or belong to an older updater.
        const stat = stage.statFile(io, stage_lease, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file or stat.nlink != 1) continue;
        const lease = stage.openFile(io, stage_lease, .{
            .follow_symlinks = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch continue;
        defer lease.close(io);
        if (stageIdle(io, lease)) bin.deleteTree(io, name) catch {};
    }
}

fn processGroup() !std.posix.pid_t {
    const pgid = switch (builtin.os.tag) {
        .macos => getpgrp(),
        .linux => linux: {
            const rc = std.os.linux.getpgid(0);
            if (std.os.linux.errno(rc) != .SUCCESS) return error.UnknownProcessGroup;
            break :linux @as(std.posix.pid_t, @intCast(rc));
        },
        else => unreachable,
    };
    if (pgid <= 0) return error.UnknownProcessGroup;
    return pgid;
}

fn stageIdle(io: Io, lease: Io.File) bool {
    var buf: [256]u8 = undefined;
    const len = lease.readPositionalAll(io, &buf, 0) catch return false;
    if (len == 0) return true; // No child has started.
    if (len == buf.len or buf[len - 1] != '\n') return false;
    // Older updaters recorded one group per child instead of one for the job.
    var groups = std.mem.splitScalar(u8, buf[0 .. len - 1], '\n');
    while (groups.next()) |line| {
        if (line.len == 0) return false;
        for (line) |c| if (!std.ascii.isDigit(c)) return false;
        const pgid = std.fmt.parseInt(std.posix.pid_t, line, 10) catch return false;
        if (pgid <= 1) return false; // -1 is not a process-group target for kill.
        // Signal 0 only probes the process group. PID reuse or an inconclusive
        // probe keeps the stage rather than risking deletion of a live build.
        std.posix.kill(-pgid, @fromBackingInt(0)) catch |err| {
            if (err == error.ProcessNotFound) continue;
        };
        return false;
    }
    return true;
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
    return revision.len == 40 and isLowerHex(revision);
}

fn isLowerHex(text: []const u8) bool {
    for (text) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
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

const StageRunner = struct {
    can_remove_stage: bool = true,

    fn git(self: *StageRunner, arena: Allocator, io: Io, env: *const Env, cwd: []const u8, args: []const []const u8, failure: anyerror) ![]const u8 {
        const argv = try std.mem.concat(arena, []const u8, &.{ git_options, args });
        return self.command(arena, io, env, cwd, argv, failure);
    }

    fn command(self: *StageRunner, arena: Allocator, io: Io, env: ?*const Env, cwd: []const u8, argv: []const []const u8, failure: anyerror) ![]const u8 {
        // Inherit Badger's process group for terminal signals and job control.
        // On abnormal termination we cannot rule out surviving workers. Leave
        // their stage for a later updater to reap once the group is gone.
        self.can_remove_stage = false;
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
        // The command exited normally and both output streams reached EOF.
        self.can_remove_stage = result.term == .exited;
        if (!self.can_remove_stage or result.term.exited != 0) {
            Io.File.stderr().writeStreamingAll(io, result.stderr) catch {};
            return failure;
        }
        return result.stdout;
    }
};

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
        error.RewrittenUrl => "Badger requires the canonical HTTPS URL. SSH rewrites are unsupported. See the install section in README.md for a repository-specific HTTPS exception.",
        error.FetchFailed => "Could not fetch Badger from GitHub. Check Git, network access, and your GitHub credentials.",
        error.NonFastForward => "GitHub main does not contain the installed commit. Keep this binary or rebuild manually from a commit you trust.",
        error.BuildFailed => "Could not build Badger. Make sure that a compatible Zig compiler is on PATH.",
        error.InvalidBuild => "The new binary did not pass verification.",
        else => @errorName(err),
    };
    stderr(arena, io, "Badger update: {s}\n", .{message});
}

test "stage lease requires valid records and absent process groups" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const lease = try tmp.dir.createFile(io, stage_lease, .{ .read = true, .lock = .exclusive });
    defer lease.close(io);
    try std.testing.expect(stageIdle(io, lease));

    const pgid = try processGroup();
    var record: [32]u8 = undefined;
    const active = try std.fmt.bufPrint(&record, "{d}\n", .{pgid});
    for ([_][]const u8{ active, "1\n", "123", "\n", "0x100\n", "-2\n" }) |text| {
        try lease.setLength(io, 0);
        try lease.writePositionalAll(io, text, 0);
        try std.testing.expect(!stageIdle(io, lease));
    }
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
