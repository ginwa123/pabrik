//! test_path: a bare file NAME as an absolute path this host's tools accept.

const std = @import("std");

/// `<cwd>/<name>`, written into `buf`; the result borrows `buf`.
pub fn absPath(buf: []u8, name: []const u8) ![]const u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    // libc `getcwd` needs no `std.Io` handle, which is what keeps the call site to two lines.
    const raw = std.c.getcwd(cwd_buf[0..].ptr, cwd_buf.len) orelse
        return error.CwdUnavailable;
    const cwd = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(raw)), 0);
    // `fmtJoin` is the buffer-writing form of `std.fs.path.join`.
    return std.fmt.bufPrint(buf, "{f}", .{std.fs.path.fmtJoin(&.{ cwd, name })});
}

const testing = std.testing;

test "absPath roots a bare name at the cwd and keeps the name as the tail" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = try absPath(&buf, "test_wf_basic.txt");
    try testing.expect(std.fs.path.isAbsolute(p));
    try testing.expect(std.mem.endsWith(u8, p, "test_wf_basic.txt"));
}

test "absPath keeps a nested name and a name with spaces intact" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = try absPath(&buf, "docs/a/b.txt");
    try testing.expect(std.mem.endsWith(u8, p, "docs/a/b.txt"));

    var buf2: [std.fs.max_path_bytes]u8 = undefined;
    const q = try absPath(&buf2, "dir with spaces/file.txt");
    try testing.expect(std.mem.endsWith(u8, q, "dir with spaces/file.txt"));
}
