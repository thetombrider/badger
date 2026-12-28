pub const version = @import("build_options").version;
pub const update_revision = @import("build_options").update_revision;

pub const types = @import("types.zig");
pub const config = @import("config.zig");
pub const auth = @import("auth.zig");
pub const swarm = @import("swarm.zig");
pub const peer_launcher = @import("peer_launcher.zig");
pub const peer_credential = @import("peer_credential.zig");
pub const provider = @import("provider.zig");
pub const tools = @import("tools.zig");
pub const hooks = @import("hooks.zig");
pub const approvals = @import("approvals.zig");
pub const mcp = @import("mcp.zig");
pub const ui = @import("ui.zig");
pub const plugins = @import("plugins.zig");
pub const plugin_install = @import("plugin_install.zig");
pub const session = @import("session.zig");
pub const ipc_bus = @import("ipc_bus.zig");
pub const agent = @import("agent.zig");
pub const markdown = @import("markdown.zig");
pub const cli = @import("cli.zig");

test {
    _ = types;
    _ = config;
    _ = auth;
    _ = swarm;
    _ = peer_launcher;
    _ = peer_credential;
    _ = provider;
    _ = tools;
    _ = hooks;
    _ = approvals;
    _ = mcp;
    _ = ui;
    _ = plugins;
    _ = plugin_install;
    _ = session;
    _ = @import("room_append_test.zig");
    _ = ipc_bus;
    _ = @import("hub_event_log_test.zig");
    _ = agent;
    _ = markdown;
    _ = @import("markdown_table.zig");
    _ = @import("workspace.zig");
    _ = cli;
}

test "markdown table renderer tests are discovered" {
    const std = @import("std");
    const cases = [_][]const u8{
        "table column alignment and row separators",
        "wrapped styled text reopens styles after borders",
        "narrow fallback preserves cells and compact grid fits wide characters",
    };
    for (cases) |name| {
        for (@import("builtin").test_functions) |test_fn| {
            const prefix = "markdown_table.test.";
            if (std.mem.startsWith(u8, test_fn.name, prefix) and std.mem.eql(u8, test_fn.name[prefix.len..], name)) break;
        } else {
            std.debug.print("Missing markdown_table test: {s}\n", .{name});
            return error.TestNotDiscovered;
        }
    }
}
