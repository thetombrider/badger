//! `badger plugin add|remove|list`: manages the plugin directories scanned by `plugins.zig`.
//! Nothing here starts a plugin, so its code cannot run before the user has confirmed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const manifest_limit = 512 * 1024;
const builtin_names = [_][]const u8{ "core-tools", "peers", "approvals" };

pub const usage =
    \\Usage:
    \\  badger plugin add <source> [options]    Install a plugin
    \\  badger plugin remove <name> [options]   Remove an installed plugin
    \\  badger plugin list [--json]             List installed plugins without starting them
    \\
    \\Sources:
    \\  ./path/to/plugin                        Local directory
    \\  owner/repo[/subdir][#ref]               GitHub repository (branch, tag, or full commit SHA)
    \\  https://host/repo.git[#ref]             Any git URL (https, ssh, file, user@host:path)
    \\
    \\Options:
    \\  --global        Use ~/.badger/plugins (default for add)
    \\  --project       Use .badger/plugins in the current directory
    \\  --force         add: replace the plugin if it is already installed
    \\  --link          add: symlink a local directory instead of copying it
    \\  -y, --yes       Skip the confirmation (required without a terminal)
    \\  --json          Print the result as JSON
    \\
;

pub const Context = struct {
    /// Must be an arena: results are not freed individually.
    arena: Allocator,
    io: Io,
    out: *Io.Writer,
    err: *Io.Writer,
    home: ?[]const u8,
    project_root: []const u8 = ".",
    tmp_dir: []const u8 = "/tmp",
    interactive: bool = false,
};

const Scope = enum { global, project };

const Action = enum { add, remove, list };

const Options = struct {
    action: Action,
    target: []const u8 = "",
    scope: ?Scope = null,
    force: bool = false,
    link: bool = false,
    yes: bool = false,
    json: bool = false,
};

const Source = union(enum) {
    local: []const u8,
    git: Git,

    const Git = struct {
        url: []const u8,
        subdir: []const u8 = "",
        ref: []const u8 = "",
    };
};

const Installed = struct {
    name: []const u8,
    version: []const u8 = "",
    description: []const u8 = "",
    dir_name: []const u8,
    path: []const u8,
    scope: Scope,
    linked: bool,
    valid: bool = false,
};

/// Runs `badger plugin <args>` and returns the process exit code.
pub fn run(ctx: *const Context, args: []const []const u8, json: bool) !u8 {
    var opts = parseOptions(ctx, args) catch |err| switch (err) {
        error.HelpRequested => {
            try ctx.out.writeAll(usage);
            return 0;
        },
        error.Usage => return 2,
        else => return err,
    };
    opts.json = opts.json or json;
    const result = switch (opts.action) {
        .add => add(ctx, opts),
        .remove => remove(ctx, opts),
        .list => list(ctx, opts),
    };
    result catch |err| {
        if (err != error.Reported) try ctx.err.print("Error: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

fn parseOptions(ctx: *const Context, args: []const []const u8) !Options {
    if (args.len == 0) {
        try ctx.err.writeAll(usage);
        return error.Usage;
    }
    if (eql(args[0], "-h") or eql(args[0], "--help") or eql(args[0], "help")) return error.HelpRequested;

    var opts: Options = .{ .action = std.meta.stringToEnum(Action, args[0]) orelse
        return usageError(ctx, "unknown plugin command '{s}'", .{args[0]}) };

    for (args[1..]) |arg| {
        if (eql(arg, "-h") or eql(arg, "--help")) return error.HelpRequested;
        if (eql(arg, "--json")) {
            opts.json = true;
        } else if (opts.action != .list and (eql(arg, "-y") or eql(arg, "--yes"))) {
            opts.yes = true;
        } else if (opts.action != .list and (eql(arg, "--global") or eql(arg, "--project"))) {
            const scope: Scope = if (eql(arg, "--global")) .global else .project;
            if (opts.scope != null and opts.scope != scope) return usageError(ctx, "--global and --project cannot be combined", .{});
            opts.scope = scope;
        } else if (opts.action == .add and eql(arg, "--force")) {
            opts.force = true;
        } else if (opts.action == .add and eql(arg, "--link")) {
            opts.link = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return usageError(ctx, "unknown option '{s}' for plugin {t}", .{ arg, opts.action });
        } else if (opts.action == .list or opts.target.len > 0) {
            return usageError(ctx, "unexpected argument '{s}'", .{arg});
        } else {
            opts.target = arg;
        }
    }
    if (opts.action != .list and opts.target.len == 0) {
        return usageError(ctx, "plugin {t} needs a {s}", .{ opts.action, if (opts.action == .add) "source" else "name" });
    }
    return opts;
}

fn usageError(ctx: *const Context, comptime fmt: []const u8, args: anytype) error{ Usage, WriteFailed } {
    try ctx.err.print("Error: " ++ fmt ++ ". See `badger plugin --help`.\n", args);
    return error.Usage;
}

fn fail(ctx: *const Context, comptime fmt: []const u8, args: anytype) error{ Reported, WriteFailed } {
    try ctx.err.print("Error: " ++ fmt ++ "\n", args);
    return error.Reported;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn add(ctx: *const Context, opts: Options) !void {
    const cwd = Io.Dir.cwd();
    const a = ctx.arena;
    const scope = opts.scope orelse .global;
    const root = try pluginsRoot(ctx, scope);
    if (scope == .project) try checkProjectRoot(ctx);
    const source = try resolveSource(ctx, opts.target);

    var checkout: ?[]const u8 = null;
    defer if (checkout) |dir| cwd.deleteTree(ctx.io, dir) catch {};

    var commit: []const u8 = "";
    var fallback_name: []const u8 = undefined;
    const source_dir: []const u8 = switch (source) {
        .local => |path| blk: {
            fallback_name = std.fs.path.basename(path);
            break :blk path;
        },
        .git => |g| blk: {
            if (opts.link) return fail(ctx, "--link only works with a local directory", .{});
            const tmp = try std.fmt.allocPrint(a, "{s}/badger-plugin-{s}", .{ ctx.tmp_dir, try randomHex(ctx) });
            try cwd.createDirPath(ctx.io, tmp);
            checkout = tmp;
            commit = try fetchGit(ctx, g, tmp);
            const repo = std.mem.trimEnd(u8, g.url, "/");
            const repo_name = repo[if (std.mem.lastIndexOfAny(u8, repo, "/:")) |i| i + 1 else 0..];
            fallback_name = if (g.subdir.len > 0)
                std.fs.path.basename(g.subdir)
            else if (std.mem.endsWith(u8, repo_name, ".git")) repo_name[0 .. repo_name.len - 4] else repo_name;
            break :blk if (g.subdir.len > 0) try std.fmt.allocPrint(a, "{s}/{s}", .{ tmp, g.subdir }) else tmp;
        },
    };

    const manifest_path = try std.fmt.allocPrint(a, "{s}/plugin.json", .{source_dir});
    const raw = cwd.readFileAlloc(ctx.io, manifest_path, a, .limited(manifest_limit)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return fail(
            ctx,
            "no plugin.json in {s}. If the plugin is in a subdirectory, add it to the source (owner/repo/subdir)",
            .{try redactUrl(a, opts.target)},
        ),
        else => return err,
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch
        return fail(ctx, "plugin.json is not valid JSON", .{});
    if (parsed != .object) return fail(ctx, "plugin.json must contain a JSON object", .{});
    const manifest = parsed.object;

    const name = getStr(manifest, "name") orelse fallback_name;
    if (!isSafeName(name)) {
        return fail(ctx, "invalid plugin name '{s}': use letters, digits, '.', '_' and '-'", .{try printable(a, name)});
    }
    for (builtin_names) |b| {
        if (eql(name, b)) return fail(ctx, "'{s}' is the name of a built-in plugin", .{name});
    }

    const target = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, name });
    const installed = try readInstalled(ctx, scope);
    try checkUnique(ctx, installed, name);
    const existing = findInstalled(installed, name);
    if (existing) |e| {
        if (!opts.force) {
            return fail(ctx, "'{s}' is already installed in {s}. Pass --force to replace it", .{ name, e.path });
        }
        if (!eql(e.name, name)) {
            return fail(ctx, "{s} already contains a different plugin, '{s}'", .{ e.path, try printable(a, e.name) });
        }
        if (!eql(e.path, target) and pathKind(ctx, target) != null) return fail(ctx, "{s} already exists", .{target});
        if (source == .local and !e.linked) {
            const installed_real = try cwd.realPathFileAlloc(ctx.io, e.path, a);
            if (isInside(source_dir, installed_real)) return fail(ctx, "the source is the installed plugin itself", .{});
        }
    } else if (pathKind(ctx, target) != null) return fail(ctx, "{s} already exists", .{target});

    try printPreview(ctx, manifest, name, opts, commit, target);
    if (existing) |e| try ctx.err.print("  Replaces:  {s} {s}\n", .{ e.path, try printable(a, e.version) });
    try confirm(ctx, opts, "Install this plugin?");

    try cwd.createDirPath(ctx.io, root);
    // Outside `plugins/`, so a session starting now cannot load a half-copied plugin.
    const badger_dir = std.fs.path.dirname(root).?;
    const token = try randomHex(ctx);
    const staged = try std.fmt.allocPrint(a, "{s}/.plugin-{s}.new", .{ badger_dir, token });
    defer cwd.deleteTree(ctx.io, staged) catch {};
    if (opts.link) {
        try cwd.symLink(ctx.io, source_dir, staged, .{ .is_directory = true });
    } else {
        const root_real = try cwd.realPathFileAlloc(ctx.io, badger_dir, a);
        if (isInside(root_real, source_dir)) {
            return fail(ctx, "cannot copy {s} into itself. Use --link, or install it globally", .{source_dir});
        }
        try copyTree(ctx, source_dir, staged);
    }

    if (existing) |e| {
        const old = try std.fmt.allocPrint(a, "{s}/.plugin-{s}.old", .{ badger_dir, token });
        try cwd.rename(e.path, cwd, old, ctx.io);
        cwd.rename(staged, cwd, target, ctx.io) catch |err| {
            cwd.rename(old, cwd, e.path, ctx.io) catch
                try ctx.err.print("The previous version is in {s}\n", .{old});
            return err;
        };
        deletePlugin(ctx, old, e.linked) catch
            try ctx.err.print("Could not delete the previous version in {s}\n", .{old});
    } else {
        try cwd.rename(staged, cwd, target, ctx.io);
    }

    const version = getStr(manifest, "version") orelse "";
    if (opts.json) {
        var jw: std.json.Stringify = .{ .writer = ctx.out };
        try jw.write(.{ .name = name, .version = version, .scope = scope, .path = target, .linked = opts.link, .commit = commit });
        try ctx.out.writeByte('\n');
    } else {
        try ctx.out.print("Installed {s} in {s}. Run /reload in open Badger sessions to load it.\n", .{ name, target });
    }
    if (scope == .global and findInstalled(try readInstalled(ctx, .project), name) != null and !try sameRoots(ctx)) {
        try ctx.err.print("Note: this project has its own '{s}', which is used here instead.\n", .{name});
    }
}

fn remove(ctx: *const Context, opts: Options) !void {
    var matches: std.ArrayList(Installed) = .empty;
    const same = opts.scope == null and try sameRoots(ctx);
    for ([_]Scope{ .project, .global }) |scope| {
        if (opts.scope) |wanted| if (wanted != scope) continue;
        if (scope == .project and same) continue;
        if (scope == .global and opts.scope == null and ctx.home == null) continue;
        const installed = try readInstalled(ctx, scope);
        try checkUnique(ctx, installed, opts.target);
        if (findInstalled(installed, opts.target)) |p| try matches.append(ctx.arena, p);
    }
    if (matches.items.len == 0) {
        for (builtin_names) |b| {
            if (eql(opts.target, b)) return fail(ctx, "'{s}' is built in and cannot be removed", .{b});
        }
        return fail(ctx, "plugin '{s}' is not installed. See `badger plugin list`", .{opts.target});
    }
    if (matches.items.len > 1) {
        return fail(ctx, "'{s}' is installed globally and in this project. Pass --global or --project", .{opts.target});
    }

    const p = matches.items[0];
    if (p.scope == .project) try checkProjectRoot(ctx);
    const name = try printable(ctx.arena, p.name);
    if (p.linked) {
        try ctx.err.print("{s}: removes the link {s}. The linked directory is kept.\n", .{ name, p.path });
    } else {
        try ctx.err.print("{s}: deletes {s}\n", .{ name, p.path });
    }
    try confirm(ctx, opts, "Remove this plugin?");
    try deletePlugin(ctx, p.path, p.linked);

    if (opts.json) {
        var jw: std.json.Stringify = .{ .writer = ctx.out };
        try jw.write(.{ .name = p.name, .scope = p.scope, .path = p.path });
        try ctx.out.writeByte('\n');
    } else {
        try ctx.out.print("Removed {s}. Run /reload in open Badger sessions to unload it.\n", .{name});
    }
}

fn list(ctx: *const Context, opts: Options) !void {
    var all: std.ArrayList(Installed) = .empty;
    if (!try sameRoots(ctx)) try all.appendSlice(ctx.arena, try readInstalled(ctx, .project));
    if (ctx.home != null) try all.appendSlice(ctx.arena, try readInstalled(ctx, .global));

    if (opts.json) {
        var jw: std.json.Stringify = .{ .writer = ctx.out };
        try jw.beginArray();
        for (all.items) |p| try jw.write(.{
            .name = p.name,
            .version = p.version,
            .description = p.description,
            .scope = p.scope,
            .path = p.path,
            .linked = p.linked,
            .valid = p.valid,
        });
        try jw.endArray();
        try ctx.out.writeByte('\n');
        return;
    }
    if (all.items.len == 0) {
        try ctx.out.writeAll("No plugins installed. Add one with `badger plugin add <source>`.\n");
        return;
    }
    for (all.items) |p| {
        try ctx.out.print("{s}\t{s}\t{t}{s}\t{s}\n", .{
            try printable(ctx.arena, p.name),
            if (p.version.len > 0) try printable(ctx.arena, p.version) else "-",
            p.scope,
            if (p.linked) " (link)" else "",
            if (p.valid) try printable(ctx.arena, p.description) else "missing or invalid plugin.json",
        });
    }
}

fn resolveSource(ctx: *const Context, raw: []const u8) !Source {
    const cwd = Io.Dir.cwd();
    if (pathKind(ctx, raw) != null) {
        const real = try cwd.realPathFileAlloc(ctx.io, raw, ctx.arena);
        if (pathKind(ctx, real) != .directory) return fail(ctx, "{s} is not a directory", .{raw});
        return .{ .local = real };
    }
    if (std.mem.startsWith(u8, raw, ".") or std.fs.path.isAbsolute(raw)) {
        return fail(ctx, "{s} does not exist", .{raw});
    }
    const git = try parseGitSource(ctx.arena, raw) orelse
        return fail(ctx, "'{s}' is not a directory, owner/repo or git URL", .{try redactUrl(ctx.arena, raw)});
    return .{ .git = git };
}

fn parseGitSource(a: Allocator, raw: []const u8) !?Source.Git {
    const hash = std.mem.indexOfScalar(u8, raw, '#');
    const base = std.mem.trimEnd(u8, raw[0 .. hash orelse raw.len], "/");
    var ref: []const u8 = if (hash) |i| raw[i + 1 ..] else "";
    if (hash != null and ref.len == 0) return null;

    const github = "https://github.com/";
    var github_path: ?[]const u8 = null;
    if (std.mem.startsWith(u8, base, github)) {
        github_path = base[github.len..];
    } else {
        for ([_][]const u8{ "https://", "ssh://", "file://" }) |prefix| {
            if (std.mem.startsWith(u8, base, prefix) and base.len > prefix.len) {
                return if (isSafeRef(ref)) .{ .url = base, .ref = ref } else null;
            }
        }
    }

    if (github_path == null and isScpUrl(base)) return if (isSafeRef(ref)) .{ .url = base, .ref = ref } else null;

    const path = github_path orelse base;
    var parts = std.mem.splitScalar(u8, path, '/');
    const owner = parts.next().?;
    var repo = parts.next() orelse return null;
    if (std.mem.endsWith(u8, repo, ".git")) repo = repo[0 .. repo.len - 4];
    if (!isSafeName(owner) or !isSafeName(repo)) return null;

    var subdir = parts.rest();
    if (github_path != null and subdir.len > 0) {
        // Browser URL: /owner/repo/tree/<ref>/<subdir>. A ref containing '/' needs the #ref form.
        if (hash != null or !eql(parts.next().?, "tree")) return null;
        ref = parts.next() orelse return null;
        subdir = parts.rest();
    }
    if (subdir.len > 0) {
        var segments = std.mem.splitScalar(u8, subdir, '/');
        while (segments.next()) |s| {
            if (s.len == 0 or eql(s, ".") or eql(s, "..")) return null;
        }
    }
    if (!isSafeRef(ref)) return null;
    return .{
        .url = try std.fmt.allocPrint(a, "{s}{s}/{s}.git", .{ github, owner, repo }),
        .subdir = subdir,
        .ref = ref,
    };
}

/// `user@host:path`
fn isScpUrl(url: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return false;
    const at = std.mem.indexOfScalar(u8, url[0..colon], '@') orelse return false;
    return isSafeName(url[0..at]) and isSafeName(url[at + 1 .. colon]) and colon + 1 < url.len;
}

fn isSafeRef(ref: []const u8) bool {
    return !std.mem.startsWith(u8, ref, "-") and std.mem.indexOfAny(u8, ref, ":+^ ") == null;
}

fn isSafeName(name: []const u8) bool {
    if (name.len == 0 or name.len > 100 or name[0] == '.' or name[0] == '-') return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    }
    return true;
}

fn fetchGit(ctx: *const Context, git: Source.Git, dir: []const u8) ![]const u8 {
    try ctx.err.print("Fetching {s}...\n", .{try redactUrl(ctx.arena, git.url)});
    try ctx.err.flush();
    // fetch instead of clone, because clone --branch does not accept a commit SHA
    _ = try runGit(ctx, dir, &.{ "init", "-q" });
    _ = try runGit(ctx, dir, &.{ "fetch", "-q", "--depth", "1", "--", git.url, if (git.ref.len > 0) git.ref else "HEAD" });
    _ = try runGit(ctx, dir, &.{ "checkout", "-q", "--detach", "FETCH_HEAD" });
    return std.mem.trim(u8, try runGit(ctx, dir, &.{ "rev-parse", "HEAD" }), " \r\n");
}

/// Replaces the `user:token@` part of a URL.
fn redactUrl(a: Allocator, url: []const u8) ![]const u8 {
    const start = (std.mem.indexOf(u8, url, "://") orelse return url) + 3;
    const end = std.mem.indexOfAnyPos(u8, url, start, "/?#") orelse url.len;
    const at = std.mem.lastIndexOfScalar(u8, url[start..end], '@') orelse return url;
    return std.fmt.allocPrint(a, "{s}***{s}", .{ url[0..start], url[start + at ..] });
}

fn runGit(ctx: *const Context, dir: []const u8, args: []const []const u8) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    // Inside a git hook these variables would redirect git to the user's own repository.
    try argv.appendSlice(ctx.arena, &.{
        "env",                   "-u",  "GIT_DIR", "-u", "GIT_WORK_TREE", "-u", "GIT_INDEX_FILE",
        "GIT_TERMINAL_PROMPT=0", "git", "-C",      dir,
    });
    try argv.appendSlice(ctx.arena, args);
    const res = try std.process.run(ctx.arena, ctx.io, .{ .argv = argv.items });
    if (res.term != .exited or res.term.exited != 0) {
        var message = std.mem.trimEnd(u8, res.stderr, "\r\n");
        for (args) |arg| {
            if (std.mem.indexOf(u8, arg, "://") == null) continue;
            message = try std.mem.replaceOwned(u8, ctx.arena, message, arg, try redactUrl(ctx.arena, arg));
        }
        return fail(ctx, "git {s} failed\n{s}", .{ args[0], message });
    }
    return res.stdout;
}

fn printPreview(
    ctx: *const Context,
    manifest: std.json.ObjectMap,
    name: []const u8,
    opts: Options,
    commit: []const u8,
    target: []const u8,
) !void {
    const a = ctx.arena;
    const w = ctx.err;
    try w.print("\n{s} {s}\n", .{ name, try printable(a, getStr(manifest, "version") orelse "") });
    if (getStr(manifest, "description")) |d| try w.print("  {s}\n", .{try printable(a, d)});
    try w.print("  Source:    {s}", .{try printable(a, try redactUrl(a, opts.target))});
    if (commit.len > 0) try w.print(" @ {s}", .{commit[0..@min(commit.len, 12)]});
    try w.print("\n  Target:    {s}{s}\n", .{ target, if (opts.link) " (link)" else "" });

    if (manifest.get("entry")) |v| try w.print("  Runs:      {s}\n", .{try commandText(a, v, null)});
    for (arrayItems(manifest, "hooks")) |h| {
        if (h != .object) continue;
        const command = getStr(h.object, "command") orelse continue;
        try w.print("  Hook:      {s}: {s}\n", .{
            try printable(a, getStr(h.object, "event") orelse "?"), try printable(a, command),
        });
    }
    for (arrayItems(manifest, "mcp_servers")) |s| {
        if (s != .object) continue;
        const what = if (getStr(s.object, "url")) |url|
            try printable(a, url)
        else if (s.object.get("command")) |c| try commandText(a, c, s.object.get("args")) else continue;
        try w.print("  MCP:       {s}: {s}\n", .{ try printable(a, getStr(s.object, "name") orelse "?"), what });
    }
    for (arrayItems(manifest, "disabled_plugins")) |d| {
        if (d == .string) try w.print("  Disables:  {s}\n", .{try printable(a, d.string)});
    }
    try w.writeAll("\nPlugins run with your user's permissions. Only install code you trust.\n");
}

fn commandText(a: Allocator, command: std.json.Value, args: ?std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_]?std.json.Value{ command, args }) |maybe| {
        const v = maybe orelse continue;
        const items: []const std.json.Value = if (v == .array) v.array.items else &.{v};
        for (items) |item| {
            if (item != .string) continue;
            if (out.items.len > 0) try out.append(a, ' ');
            try out.appendSlice(a, item.string);
        }
    }
    return printable(a, out.items);
}

/// Replaces control characters, so a manifest cannot use terminal escapes to hide what it runs.
fn printable(a: Allocator, s: []const u8) ![]const u8 {
    const out = try a.dupe(u8, s);
    for (out, 0..) |*c, i| {
        const c1 = i > 0 and s[i - 1] == 0xC2 and s[i] >= 0x80 and s[i] < 0xA0;
        if (c1) out[i - 1] = '?';
        if (c1 or std.ascii.isControl(s[i])) c.* = '?';
    }
    return out;
}

fn confirm(ctx: *const Context, opts: Options, question: []const u8) !void {
    if (opts.yes) return ctx.err.flush();
    if (!ctx.interactive) return fail(ctx, "no terminal to confirm. Pass --yes to continue", .{});
    try ctx.err.print("{s} [y/N] ", .{question});
    try ctx.err.flush();
    var buf: [256]u8 = undefined;
    var reader = Io.File.stdin().reader(ctx.io, &buf);
    const line = (reader.interface.takeDelimiter('\n') catch null) orelse "";
    const answer = std.mem.trim(u8, line, " \t\r");
    if (!std.ascii.eqlIgnoreCase(answer, "y") and !std.ascii.eqlIgnoreCase(answer, "yes")) {
        try ctx.err.writeAll("Cancelled.\n");
        return error.Reported;
    }
}

fn pluginsRoot(ctx: *const Context, scope: Scope) ![]const u8 {
    switch (scope) {
        .global => {
            const home = ctx.home orelse return fail(ctx, "HOME is not set. Use --project", .{});
            return std.fmt.allocPrint(ctx.arena, "{s}/.badger/plugins", .{home});
        },
        .project => {
            if (eql(ctx.project_root, ".")) return ".badger/plugins";
            return std.fmt.allocPrint(ctx.arena, "{s}/.badger/plugins", .{ctx.project_root});
        },
    }
}

/// A cloned repository can ship `.badger` as a symlink, so that project commands would change files elsewhere.
fn checkProjectRoot(ctx: *const Context) !void {
    const cwd = Io.Dir.cwd();
    const root = try pluginsRoot(ctx, .project);
    for ([_][]const u8{ std.fs.path.dirname(root).?, root }) |path| {
        if (pathKind(ctx, path) != .sym_link) continue;
        const project = try cwd.realPathFileAlloc(ctx.io, ctx.project_root, ctx.arena);
        const real: []const u8 = cwd.realPathFileAlloc(ctx.io, path, ctx.arena) catch "";
        if (!isInside(real, project)) return fail(ctx, "{s} is a link to a directory outside this project", .{path});
    }
}

/// True when Badger runs in the home directory, where both scopes are one directory.
fn sameRoots(ctx: *const Context) !bool {
    if (ctx.home == null) return false;
    const cwd = Io.Dir.cwd();
    const global = cwd.realPathFileAlloc(ctx.io, try pluginsRoot(ctx, .global), ctx.arena) catch return false;
    const project = cwd.realPathFileAlloc(ctx.io, try pluginsRoot(ctx, .project), ctx.arena) catch return false;
    return eql(global, project);
}

fn readInstalled(ctx: *const Context, scope: Scope) ![]const Installed {
    const a = ctx.arena;
    const root = try pluginsRoot(ctx, scope);
    var found: std.ArrayList(Installed) = .empty;
    var dir = Io.Dir.cwd().openDir(ctx.io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        const dir_name = try a.dupe(u8, entry.name);
        var p: Installed = .{
            .name = dir_name,
            .dir_name = dir_name,
            .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, dir_name }),
            .scope = scope,
            .linked = entry.kind == .sym_link,
        };
        const manifest_path = try std.fmt.allocPrint(a, "{s}/plugin.json", .{p.path});
        if (Io.Dir.cwd().readFileAlloc(ctx.io, manifest_path, a, .limited(manifest_limit))) |raw| {
            if (std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{})) |v| {
                if (v == .object) {
                    p.valid = true;
                    p.name = getStr(v.object, "name") orelse dir_name;
                    p.version = getStr(v.object, "version") orelse "";
                    p.description = getStr(v.object, "description") orelse "";
                }
            } else |_| {}
        } else |_| {}
        try found.append(a, p);
    }
    std.mem.sort(Installed, found.items, {}, struct {
        fn lessThan(_: void, x: Installed, y: Installed) bool {
            return std.mem.lessThan(u8, x.dir_name, y.dir_name);
        }
    }.lessThan);
    return found.items;
}

/// The manifest name wins over the directory name, as in the plugin loader.
fn findInstalled(installed: []const Installed, name: []const u8) ?Installed {
    for (installed) |p| if (eql(p.name, name)) return p;
    for (installed) |p| if (eql(p.dir_name, name)) return p;
    return null;
}

fn checkUnique(ctx: *const Context, installed: []const Installed, name: []const u8) !void {
    var first: ?Installed = null;
    for (installed) |p| {
        if (!eql(p.name, name)) continue;
        const f = first orelse {
            first = p;
            continue;
        };
        const other = if (eql(f.dir_name, name)) p else f;
        return fail(ctx, "{s} and {s} both contain '{s}'. Remove one first with `badger plugin remove {s}`", .{
            try printable(ctx.arena, f.path), try printable(ctx.arena, p.path), name, try printable(ctx.arena, other.dir_name),
        });
    }
}

fn copyTree(ctx: *const Context, from: []const u8, to: []const u8) !void {
    const io = ctx.io;
    var src = try Io.Dir.cwd().openDir(io, from, .{ .iterate = true });
    defer src.close(io);
    try Io.Dir.cwd().createDirPath(io, to);
    var dst = try Io.Dir.cwd().openDir(io, to, .{});
    defer dst.close(io);

    var walker = try src.walkSelectively(ctx.arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (eql(entry.basename, ".git")) continue;
        switch (entry.kind) {
            .directory => {
                try dst.createDirPath(io, entry.path);
                try walker.enter(io, entry);
            },
            .file => try src.copyFile(entry.path, dst, entry.path, io, .{}),
            .sym_link => {
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                const n = try src.readLink(io, entry.path, &buf);
                if (!std.fs.path.isAbsolute(buf[0..n])) {
                    const parent = std.fs.path.dirname(entry.path) orelse "";
                    const dest = try std.fs.path.resolve(ctx.arena, &.{ parent, buf[0..n] });
                    if (eql(dest, "..") or std.mem.startsWith(u8, dest, "../")) {
                        return fail(ctx, "{s} links to {s}, outside the plugin directory, and would not work once installed", .{
                            try printable(ctx.arena, entry.path), try printable(ctx.arena, buf[0..n]),
                        });
                    }
                }
                try dst.symLink(io, buf[0..n], entry.path, .{});
            },
            else => {},
        }
    }
}

fn deletePlugin(ctx: *const Context, path: []const u8, linked: bool) !void {
    if (linked) return Io.Dir.cwd().deleteFile(ctx.io, path);
    return Io.Dir.cwd().deleteTree(ctx.io, path);
}

fn pathKind(ctx: *const Context, path: []const u8) ?Io.File.Kind {
    const st = Io.Dir.cwd().statFile(ctx.io, path, .{ .follow_symlinks = false }) catch return null;
    return st.kind;
}

fn isInside(path: []const u8, parent: []const u8) bool {
    if (!std.mem.startsWith(u8, path, parent)) return false;
    return path.len == parent.len or path[parent.len] == '/';
}

fn randomHex(ctx: *const Context) ![]const u8 {
    var raw: [8]u8 = undefined;
    ctx.io.random(&raw);
    return std.fmt.allocPrint(ctx.arena, "{x}", .{&raw});
}

fn arrayItems(obj: std.json.ObjectMap, key: []const u8) []const std.json.Value {
    const v = obj.get(key) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

const TestEnv = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8 = "",
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,

    fn init(self: *TestEnv) !void {
        const gpa = std.testing.allocator;
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = .init(gpa),
            .out = .init(gpa),
            .err = .init(gpa),
        };
        self.base = try std.fmt.allocPrint(self.arena.allocator(), ".zig-cache/tmp/{s}", .{self.tmp.sub_path});
    }

    fn deinit(self: *TestEnv) void {
        self.out.deinit();
        self.err.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *TestEnv, sub: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), "{s}/{s}", .{ self.base, sub });
    }

    fn write(self: *TestEnv, sub: []const u8, data: []const u8) !void {
        try self.tmp.dir.createDirPath(std.testing.io, std.fs.path.dirname(sub).?);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub, .data = data });
    }

    fn exists(self: *TestEnv, sub: []const u8) bool {
        _ = self.tmp.dir.statFile(std.testing.io, sub, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    fn exec(self: *TestEnv, args: []const []const u8) !u8 {
        self.out.clearRetainingCapacity();
        self.err.clearRetainingCapacity();
        const ctx: Context = .{
            .arena = self.arena.allocator(),
            .io = std.testing.io,
            .out = &self.out.writer,
            .err = &self.err.writer,
            .home = try self.path("home"),
            .project_root = try self.path("project"),
            .tmp_dir = self.base,
        };
        return run(&ctx, args, false);
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("missing '{s}' in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "parseGitSource accepts GitHub shorthand, browser URLs, and git URLs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "o/r", "https://github.com/o/r.git", "", "" },
        .{ "o/r/a/b#feat/x", "https://github.com/o/r.git", "a/b", "feat/x" },
        .{ "https://github.com/o/r", "https://github.com/o/r.git", "", "" },
        .{ "https://github.com/o/r.git#v1", "https://github.com/o/r.git", "", "v1" },
        .{ "https://github.com/o/r/tree/main/a/b/", "https://github.com/o/r.git", "a/b", "main" },
        .{ "https://gitlab.com/g/s/r.git#v1", "https://gitlab.com/g/s/r.git", "", "v1" },
        .{ "git@github.com:o/r.git", "git@github.com:o/r.git", "", "" },
    };
    for (cases) |c| {
        const g = (try parseGitSource(a, c[0])) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(c[1], g.url);
        try std.testing.expectEqualStrings(c[2], g.subdir);
        try std.testing.expectEqualStrings(c[3], g.ref);
    }
    for ([_][]const u8{
        "name",         "o/r/../x",             "o/r//x",                             "o/r#",
        "o/r#--upload", "ext::sh -c id",        "https://github.com/o/r/blob/main/x", "-o/r",
        "o/r#a:b",      "http://example.com/r",
    }) |bad| try std.testing.expect(try parseGitSource(a, bad) == null);
}

test "plugin add, list, and remove a local directory" {
    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();
    try t.write("src/plugin.json",
        \\{"name":"demo","version":"1.0","description":"a\u001b[2Kb","entry":["python3","p.py"],
        \\ "hooks":[{"event":"pre_tool","command":"echo hi"}],
        \\ "mcp_servers":[{"name":"m","command":"npx","args":["srv"]}],"disabled_plugins":["approvals"]}
    );
    try t.write("src/sub/p.py", "x");
    try t.write("src/.git/config", "x");
    try t.tmp.dir.symLink(std.testing.io, "sub/p.py", "src/p.py", .{});
    const src = try t.path("src");

    try std.testing.expectEqual(1, try t.exec(&.{ "add", src }));
    try expectContains(t.err.written(), "--yes");
    for ([_][]const u8{ "Runs:      python3 p.py", "pre_tool: echo hi", "m: npx srv", "Disables:  approvals", "a?[2Kb" }) |s| {
        try expectContains(t.err.written(), s);
    }
    try std.testing.expect(!t.exists("home/.badger"));

    try std.testing.expectEqual(0, try t.exec(&.{ "add", src, "--yes", "--json" }));
    try expectContains(t.out.written(), "\"name\":\"demo\"");
    try std.testing.expect(t.exists("home/.badger/plugins/demo/sub/p.py"));
    try std.testing.expect(t.exists("home/.badger/plugins/demo/p.py"));
    try std.testing.expect(!t.exists("home/.badger/plugins/demo/.git"));

    try std.testing.expectEqual(1, try t.exec(&.{ "add", src, "--yes" }));
    try expectContains(t.err.written(), "--force");
    try t.write("src/plugin.json", "{\"name\":\"demo\",\"version\":\"2.0\"}");
    try std.testing.expectEqual(0, try t.exec(&.{ "add", src, "--yes", "--force" }));
    try std.testing.expectEqual(0, try t.exec(&.{"list"}));
    try std.testing.expectEqualStrings("demo\t2.0\tglobal\t\n", t.out.written());

    try std.testing.expectEqual(0, try t.exec(&.{ "add", src, "--yes", "--project" }));
    try std.testing.expectEqual(1, try t.exec(&.{ "remove", "demo", "--yes" }));
    try std.testing.expectEqual(0, try t.exec(&.{ "remove", "demo", "--yes", "--project" }));
    try std.testing.expectEqual(1, try t.exec(&.{ "remove", "demo" }));
    try std.testing.expect(t.exists("home/.badger/plugins/demo"));
    try std.testing.expectEqual(0, try t.exec(&.{ "remove", "demo", "--yes" }));
    try std.testing.expect(!t.exists("home/.badger/plugins/demo"));
    try std.testing.expectEqual(1, try t.exec(&.{ "remove", "demo", "--yes" }));

    var badger_dir = try t.tmp.dir.openDir(std.testing.io, "home/.badger", .{ .iterate = true });
    defer badger_dir.close(std.testing.io);
    var it = badger_dir.iterate();
    while (try it.next(std.testing.io)) |entry| try std.testing.expectEqualStrings("plugins", entry.name);
}

test "plugin remove keeps the target of a linked plugin" {
    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();
    try t.write("src/plugin.json", "{\"name\":\"demo\"}");
    try std.testing.expectEqual(0, try t.exec(&.{ "add", try t.path("src"), "--link", "--yes" }));
    try std.testing.expect(t.exists("home/.badger/plugins/demo/plugin.json"));
    // Replacing a link with a copy must not touch the linked directory either.
    try std.testing.expectEqual(0, try t.exec(&.{ "add", try t.path("src"), "--force", "--yes" }));
    try std.testing.expectEqual(0, try t.exec(&.{ "add", try t.path("src"), "--force", "--link", "--yes" }));
    try std.testing.expectEqual(0, try t.exec(&.{ "remove", "demo", "--yes" }));
    try std.testing.expect(!t.exists("home/.badger/plugins/demo"));
    try std.testing.expect(t.exists("src/plugin.json"));
}

test "plugin add rejects unsafe names, built-in names, and its own installation" {
    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();
    for ([_][]const u8{ "../evil", "approvals", ".hidden", "" }) |name| {
        try t.write("src/plugin.json", try std.fmt.allocPrint(t.arena.allocator(), "{{\"name\":\"{s}\"}}", .{name}));
        try std.testing.expectEqual(1, try t.exec(&.{ "add", try t.path("src"), "--yes" }));
    }
    try t.write("home/.badger/plugins/demo/plugin.json", "{\"name\":\"demo\"}");
    try std.testing.expectEqual(1, try t.exec(&.{ "add", try t.path("home/.badger/plugins/demo"), "--force", "--link", "--yes" }));
    try std.testing.expect(t.exists("home/.badger/plugins/demo/plugin.json"));

    try t.write("project/plugin.json", "{\"name\":\"self\"}");
    try std.testing.expectEqual(1, try t.exec(&.{ "add", try t.path("project"), "--project", "--yes" }));
    try std.testing.expectEqual(2, try t.exec(&.{ "remove", "demo", "--force" }));
    try std.testing.expectEqual(2, try t.exec(&.{"add"}));
}

test "plugin add installs a git repository at a ref" {
    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();
    try t.write("repo/plugin.json", "{\"version\":\"1\"}");
    const repo = try Io.Dir.cwd().realPathFileAlloc(std.testing.io, try t.path("repo"), a);
    const ctx: Context = .{ .arena = a, .io = std.testing.io, .out = &t.out.writer, .err = &t.err.writer, .home = null };
    const commit: []const []const u8 = &.{
        "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qam", "c",
    };
    _ = try runGit(&ctx, repo, &.{ "init", "-q" });
    _ = try runGit(&ctx, repo, &.{ "add", "." });
    _ = try runGit(&ctx, repo, commit);
    _ = try runGit(&ctx, repo, &.{ "branch", "old" });
    try t.write("repo/plugin.json", "{\"version\":\"2\"}");
    _ = try runGit(&ctx, repo, commit);

    const url = try std.fmt.allocPrint(a, "file://{s}", .{repo});
    try std.testing.expectEqual(0, try t.exec(&.{ "add", try std.fmt.allocPrint(a, "{s}#old", .{url}), "--yes", "--json" }));
    try expectContains(t.out.written(), "\"version\":\"1\"");
    try std.testing.expect(!t.exists("home/.badger/plugins/repo/.git"));
    try std.testing.expectEqual(0, try t.exec(&.{ "add", url, "--yes", "--force", "--json" }));
    try expectContains(t.out.written(), "\"version\":\"2\"");
    try std.testing.expectEqual(1, try t.exec(&.{ "add", try std.fmt.allocPrint(a, "{s}#nope", .{url}), "--yes", "--force" }));
    try std.testing.expect(t.exists("home/.badger/plugins/repo/plugin.json"));
}

test "project commands refuse a plugin directory linked outside the project" {
    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();
    try t.write("src/plugin.json", "{\"name\":\"demo\"}");
    try t.write("outside/plugins/victim/plugin.json", "{\"name\":\"victim\"}");
    try t.tmp.dir.createDirPath(std.testing.io, "project");
    try t.tmp.dir.symLink(std.testing.io, "../outside", "project/.badger", .{});
    try std.testing.expectEqual(1, try t.exec(&.{ "remove", "victim", "--yes" }));
    try expectContains(t.err.written(), "outside this project");
    try std.testing.expectEqual(1, try t.exec(&.{ "add", try t.path("src"), "--project", "--yes" }));
    try std.testing.expect(t.exists("outside/plugins/victim/plugin.json"));
    try std.testing.expect(!t.exists("outside/plugins/demo"));
}

test "plugin add does not print URL credentials" {
    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();
    for ([_][]const u8{ "https://user:s3cret@127.0.0.1:1/r.git", "http://user:s3cret@example.com/r" }) |url| {
        try std.testing.expectEqual(1, try t.exec(&.{ "add", url, "--yes" }));
        try expectContains(t.err.written(), "://***@");
        try std.testing.expect(std.mem.indexOf(u8, t.err.written(), "s3cret") == null);
    }
    try std.testing.expectEqualStrings("https://h/a@b", try redactUrl(t.arena.allocator(), "https://h/a@b"));
}

test "plugin add rejects links that leave the plugin directory" {
    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();
    try t.write("shared/p.py", "x");
    try t.write("src/plugin.json", "{\"name\":\"demo\"}");
    try t.write("src/sub/x", "x");
    try t.tmp.dir.symLink(std.testing.io, "../../shared/p.py", "src/sub/p.py", .{});
    try std.testing.expectEqual(1, try t.exec(&.{ "add", try t.path("src"), "--yes" }));
    try expectContains(t.err.written(), "sub/p.py links to");
    try std.testing.expect(!t.exists("home/.badger/plugins/demo"));
}

test "plugin commands do not guess between plugins with the same name" {
    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();
    try t.write("src/plugin.json", "{\"name\":\"demo\"}");
    try t.write("home/.badger/plugins/demo/plugin.json", "{\"name\":\"demo\"}");
    try t.write("home/.badger/plugins/old/plugin.json", "{\"name\":\"demo\"}");
    try std.testing.expectEqual(1, try t.exec(&.{ "remove", "demo", "--yes" }));
    try expectContains(t.err.written(), "badger plugin remove old");
    try std.testing.expectEqual(1, try t.exec(&.{ "add", try t.path("src"), "--force", "--yes" }));
    try std.testing.expectEqual(0, try t.exec(&.{ "remove", "old", "--yes" }));
    try std.testing.expect(t.exists("home/.badger/plugins/demo"));
    try std.testing.expectEqual(0, try t.exec(&.{ "remove", "demo", "--yes" }));
}

test "parseGitSource accepts SSH remotes with any user name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const g = (try parseGitSource(arena.allocator(), "deploy@git.example.com:team/r.git#v1")).?;
    try std.testing.expectEqualStrings("deploy@git.example.com:team/r.git", g.url);
    try std.testing.expectEqualStrings("v1", g.ref);
    for ([_][]const u8{ "-o@host:r", "u@-host:r", "u@host:", "u@h/x:r" }) |bad| {
        try std.testing.expect(try parseGitSource(arena.allocator(), bad) == null);
    }
}
