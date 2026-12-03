const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const GitError = error{
    GitFileNotFound,
    GitCommandFailed,
} || std.process.RunError;

/// Fetches the contents of `file_path` at git revision `rev` via `git show`.
pub fn showFileAtRev(gpa: Allocator, io: Io, rev: []const u8, file_path: []const u8) GitError![]u8 {
    const dir = std.fs.path.dirname(file_path) orelse ".";
    const base = std.fs.path.basename(file_path);

    const spec = try std.fmt.allocPrint(gpa, "{s}:./{s}", .{ rev, base });
    defer gpa.free(spec);

    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "-C", dir, "show", spec },
    });

    switch (res.term) {
        .exited => |code| {
            if (code == 0) {
                gpa.free(res.stderr);
                return res.stdout;
            }
            const not_found = std.mem.indexOf(u8, res.stderr, "does not exist") != null or
                std.mem.indexOf(u8, res.stderr, "exists on disk, but not in") != null or
                std.mem.indexOf(u8, res.stderr, "unknown revision") != null;
            gpa.free(res.stdout);
            gpa.free(res.stderr);
            return if (not_found) error.GitFileNotFound else error.GitCommandFailed;
        },
        else => {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
            return error.GitCommandFailed;
        },
    }
}
