const std = @import("std");
const Io = std.Io;

/// Append one complete line, including its trailing newline.
pub fn appendLineToFile(path: []const u8, line: []const u8) !void {
    const posix = std.posix;
    const fd = try posix.openat(Io.Dir.cwd().handle, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    }, 0o666);
    defer _ = posix.system.close(fd);

    // Include the newline in the same write. Never retry a partial write:
    // another process may already have appended after it.
    while (true) {
        const rc = posix.system.write(fd, line.ptr, line.len);
        switch (posix.errno(rc)) {
            .SUCCESS => if (rc == line.len) return else return error.ShortWrite,
            .INTR => continue,
            .NOSPC => return error.NoSpaceLeft,
            .FBIG => return error.FileTooBig,
            .IO => return error.InputOutput,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}
