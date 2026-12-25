const std = @import("std");
const Io = std.Io;

pub const NotifyLevel = enum {
    info,
    warn,
    err,

    pub fn fromString(s: []const u8) NotifyLevel {
        if (std.ascii.eqlIgnoreCase(s, "warn") or std.ascii.eqlIgnoreCase(s, "warning")) return .warn;
        if (std.ascii.eqlIgnoreCase(s, "error") or std.ascii.eqlIgnoreCase(s, "err")) return .err;
        return .info;
    }

    pub fn asString(self: NotifyLevel) []const u8 {
        return switch (self) {
            .info => "info",
            .warn => "warn",
            .err => "error",
        };
    }
};

pub const StatusItem = struct {
    owner: []u8,
    key: []u8,
    text: []u8,

    pub fn deinit(self: *StatusItem, gpa: std.mem.Allocator) void {
        gpa.free(self.owner);
        gpa.free(self.key);
        gpa.free(self.text);
    }
};

pub const WidgetItem = struct {
    owner: []u8,
    key: []u8,
    lines: [][]u8,

    pub fn deinit(self: *WidgetItem, gpa: std.mem.Allocator) void {
        gpa.free(self.owner);
        gpa.free(self.key);
        for (self.lines) |l| gpa.free(l);
        if (self.lines.len > 0) gpa.free(self.lines);
    }
};

/// Result of a single key step in a Tier-3 custom interactive card (`ui/custom`).
pub const CustomCardStep = struct {
    done: bool = false,
    lines: [][]u8 = &.{},
    result_json: ?[]u8 = null,

    pub fn deinit(self: *CustomCardStep, gpa: std.mem.Allocator) void {
        for (self.lines) |l| gpa.free(l);
        if (self.lines.len > 0) gpa.free(self.lines);
        if (self.result_json) |r| gpa.free(r);
        self.* = .{};
    }
};

pub const CustomKeyCallback = *const fn (
    ctx: ?*anyopaque,
    gpa: std.mem.Allocator,
    key: []const u8,
    width: usize,
) anyerror!CustomCardStep;

/// Pluggable backend for interactive terminal UI (implemented by `CliContext` in TTY mode,
/// or a deterministic mock in tests).
pub const UiBackend = struct {
    ctx: ?*anyopaque = null,
    has_ui: bool = false,
    confirm_fn: ?*const fn (ctx: ?*anyopaque, title: []const u8, message: []const u8) ?bool = null,
    select_fn: ?*const fn (ctx: ?*anyopaque, title: []const u8, options: []const []const u8) ?usize = null,
    input_fn: ?*const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, title: []const u8, placeholder: []const u8) ?[]u8 = null,
    notify_fn: ?*const fn (ctx: ?*anyopaque, level: NotifyLevel, message: []const u8) void = null,
    custom_fn: ?*const fn (
        ctx: ?*anyopaque,
        gpa: std.mem.Allocator,
        title: []const u8,
        initial_lines: []const []const u8,
        cb_ctx: ?*anyopaque,
        on_key: CustomKeyCallback,
    ) anyerror!?[]u8 = null,
};

/// Central host for plugin UI state (persistent statuses/widgets) and interactive dialogs/cards.
pub const UiHost = struct {
    gpa: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    backend: UiBackend = .{},
    statuses: std.ArrayList(StatusItem) = .empty,
    widgets: std.ArrayList(WidgetItem) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io) UiHost {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *UiHost) void {
        self.clearAll();
        self.statuses.deinit(self.gpa);
        self.widgets.deinit(self.gpa);
    }

    pub fn setBackend(self: *UiHost, backend: UiBackend) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.backend = backend;
    }

    pub fn hasUi(self: *UiHost) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.backend.has_ui;
    }

    pub fn clearAll(self: *UiHost) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.statuses.items) |*s| s.deinit(self.gpa);
        self.statuses.clearRetainingCapacity();
        for (self.widgets.items) |*w| w.deinit(self.gpa);
        self.widgets.clearRetainingCapacity();
    }

    pub fn clearOwner(self: *UiHost, owner: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var si: usize = 0;
        while (si < self.statuses.items.len) {
            if (std.mem.eql(u8, self.statuses.items[si].owner, owner)) {
                var removed = self.statuses.orderedRemove(si);
                removed.deinit(self.gpa);
            } else {
                si += 1;
            }
        }

        var wi: usize = 0;
        while (wi < self.widgets.items.len) {
            if (std.mem.eql(u8, self.widgets.items[wi].owner, owner)) {
                var removed = self.widgets.orderedRemove(wi);
                removed.deinit(self.gpa);
            } else {
                wi += 1;
            }
        }
    }

    pub fn setStatus(self: *UiHost, owner: []const u8, key: []const u8, text: ?[]const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.statuses.items, 0..) |*s, idx| {
            if (std.mem.eql(u8, s.owner, owner) and std.mem.eql(u8, s.key, key)) {
                if (text) |t| {
                    if (t.len == 0) {
                        var removed = self.statuses.orderedRemove(idx);
                        removed.deinit(self.gpa);
                        return;
                    }
                    const dup = try self.gpa.dupe(u8, t);
                    self.gpa.free(s.text);
                    s.text = dup;
                    return;
                } else {
                    var removed = self.statuses.orderedRemove(idx);
                    removed.deinit(self.gpa);
                    return;
                }
            }
        }

        if (text) |t| {
            if (t.len == 0) return;
            const o = try self.gpa.dupe(u8, owner);
            errdefer self.gpa.free(o);
            const k = try self.gpa.dupe(u8, key);
            errdefer self.gpa.free(k);
            const v = try self.gpa.dupe(u8, t);
            try self.statuses.append(self.gpa, .{ .owner = o, .key = k, .text = v });
        }
    }

    pub fn setWidget(self: *UiHost, owner: []const u8, key: []const u8, lines: ?[]const []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const remove_only = (lines == null or lines.?.len == 0);
        for (self.widgets.items, 0..) |*w, idx| {
            if (std.mem.eql(u8, w.owner, owner) and std.mem.eql(u8, w.key, key)) {
                if (remove_only) {
                    var removed = self.widgets.orderedRemove(idx);
                    removed.deinit(self.gpa);
                    return;
                }
                const new_lines = try dupeLines(self.gpa, lines.?);
                for (w.lines) |old| self.gpa.free(old);
                if (w.lines.len > 0) self.gpa.free(w.lines);
                w.lines = new_lines;
                return;
            }
        }

        if (remove_only) return;
        const o = try self.gpa.dupe(u8, owner);
        errdefer self.gpa.free(o);
        const k = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(k);
        const ls = try dupeLines(self.gpa, lines.?);
        try self.widgets.append(self.gpa, .{ .owner = o, .key = k, .lines = ls });
    }

    /// Snapshots all active status texts joined with `" · "` for the inline footer.
    pub fn formatStatusesAlloc(self: *UiHost, gpa: std.mem.Allocator) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var aw: Io.Writer.Allocating = .init(gpa);
        errdefer aw.deinit();
        for (self.statuses.items, 0..) |s, idx| {
            if (idx > 0) try aw.writer.writeAll(" · ");
            try aw.writer.writeAll(s.text);
        }
        return aw.toOwnedSlice();
    }

    /// Snapshots all active widget lines (caller frees each line and the outer slice).
    pub fn snapshotWidgetLines(self: *UiHost, gpa: std.mem.Allocator) ![][]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |l| gpa.free(l);
            out.deinit(gpa);
        }
        for (self.widgets.items) |w| {
            for (w.lines) |line| {
                try out.append(gpa, try gpa.dupe(u8, line));
            }
        }
        return out.toOwnedSlice(gpa);
    }

    pub fn confirm(self: *UiHost, title: []const u8, message: []const u8) ?bool {
        const b = self.getBackend();
        if (!b.has_ui) return null;
        if (b.confirm_fn) |f| return f(b.ctx, title, message);
        return null;
    }

    pub fn select(self: *UiHost, title: []const u8, options: []const []const u8) ?usize {
        const b = self.getBackend();
        if (!b.has_ui or options.len == 0) return null;
        if (b.select_fn) |f| return f(b.ctx, title, options);
        return null;
    }

    pub fn input(self: *UiHost, title: []const u8, placeholder: []const u8) ?[]u8 {
        const b = self.getBackend();
        if (!b.has_ui) return null;
        if (b.input_fn) |f| return f(b.ctx, self.gpa, title, placeholder);
        return null;
    }

    pub fn notify(self: *UiHost, level: NotifyLevel, message: []const u8) void {
        const b = self.getBackend();
        if (b.notify_fn) |f| f(b.ctx, level, message);
    }

    pub fn openCustom(
        self: *UiHost,
        title: []const u8,
        initial_lines: []const []const u8,
        cb_ctx: ?*anyopaque,
        on_key: CustomKeyCallback,
    ) !?[]u8 {
        const b = self.getBackend();
        if (!b.has_ui) return null;
        if (b.custom_fn) |f| {
            return try f(b.ctx, self.gpa, title, initial_lines, cb_ctx, on_key);
        }
        return null;
    }

    fn getBackend(self: *UiHost) UiBackend {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.backend;
    }
};

fn dupeLines(gpa: std.mem.Allocator, lines: []const []const u8) ![][]u8 {
    var out = try gpa.alloc([]u8, lines.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |l| gpa.free(l);
        gpa.free(out);
    }
    for (lines, 0..) |l, i| {
        out[i] = try gpa.dupe(u8, l);
        n += 1;
    }
    return out;
}

test "UiHost manages persistent statuses, widgets, and clearOwner" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var host = UiHost.init(gpa, io);
    defer host.deinit();

    try host.setStatus("todo", "count", "todo: 2/3");
    try host.setStatus("git", "branch", "main");
    const st = try host.formatStatusesAlloc(gpa);
    defer gpa.free(st);
    try std.testing.expectEqualStrings("todo: 2/3 · main", st);

    const wlines = [_][]const u8{ "[ ] ship plugins", "[x] design UI" };
    try host.setWidget("todo", "board", &wlines);
    const snap = try host.snapshotWidgetLines(gpa);
    defer {
        for (snap) |l| gpa.free(l);
        gpa.free(snap);
    }
    try std.testing.expectEqual(@as(usize, 2), snap.len);
    try std.testing.expectEqualStrings("[ ] ship plugins", snap[0]);

    host.clearOwner("todo");
    const st2 = try host.formatStatusesAlloc(gpa);
    defer gpa.free(st2);
    try std.testing.expectEqualStrings("main", st2);

    const snap2 = try host.snapshotWidgetLines(gpa);
    defer gpa.free(snap2);
    try std.testing.expectEqual(@as(usize, 0), snap2.len);
}
