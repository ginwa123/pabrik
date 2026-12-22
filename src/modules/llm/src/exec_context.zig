//! The host-owned pieces a tool needs (files, cwd, logging), as hooks a host implements.

const std = @import("std");
const LogSink = @import("log.zig").LogSink;
const LogLevel = @import("log.zig").LogLevel;

/// One file system operation the tool asked for, plus what the host answered.
pub const FileError = error{
    /// The path is outside every root the host allows.
    AccessDenied,
    /// The path does not exist.
    NotFound,
    /// The path exists but is not the kind the operation needed.
    WrongKind,
    /// The host refused for any other reason (its own error is logged).
    Failed,
};

/// The file hooks a host implements for this package's tools.
pub const FileHooks = struct {
    /// Read a whole file. The caller frees the returned bytes with `allocator`.
    read_file: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, path: []const u8) FileError![]u8,
    /// Write (create or truncate) a whole file.
    write_file: *const fn (ctx: *anyopaque, path: []const u8, bytes: []const u8) FileError!void,
    /// Delete one file.
    remove_file: *const fn (ctx: *anyopaque, path: []const u8) FileError!void,
};

/// Everything one tool call gets from its host.
pub const ExecContext = struct {
    /// Every buffer a tool allocates comes from here.
    allocator: std.mem.Allocator,
    /// The directory this call works in: relative paths resolve against it.
    cwd: []const u8,
    /// The host's own state (its sandbox, its database handle, nothing at all).
    ctx: *anyopaque,
    /// The host's file operations.
    files: FileHooks,
    /// Where this tool's diagnostics go; null means silent.
    log_sink: ?LogSink = null,

    /// Log one line, if the host wants it.
    pub fn log(self: ExecContext, level: LogLevel, message: []const u8) void {
        const sink = self.log_sink orelse return;
        sink.log(sink.ctx, level, message);
    }
};

/// A path as a tool resolves it: a relative `path` against the call's `cwd`.
pub fn resolvePath(allocator: std.mem.Allocator, cwd: []const u8, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    return std.fs.path.join(allocator, &.{ cwd, path });
}

const testing = std.testing;

test "resolvePath joins a relative path onto cwd and keeps an absolute one" {
    const a = testing.allocator;
    // The separator is the host's, so the expectation is built the same way.
    const joined = try resolvePath(a, "/work/tree", "src/main.zig");
    defer a.free(joined);
    const want_joined = try std.fs.path.join(a, &.{ "/work/tree", "src/main.zig" });
    defer a.free(want_joined);
    try testing.expectEqualStrings(want_joined, joined);

    const absolute = try std.fs.path.resolve(a, &.{"/etc/hosts"});
    defer a.free(absolute);
    const kept = try resolvePath(a, "/work/tree", absolute);
    defer a.free(kept);
    try testing.expectEqualStrings(absolute, kept);
}

test "ExecContext.log is silent without a sink and reaches one with it" {
    const Capture = struct {
        var seen: usize = 0;
        fn log(_: *anyopaque, _: LogLevel, _: []const u8) void {
            seen += 1;
        }
    };
    const NoHooks = struct {
        fn read(_: *anyopaque, _: std.mem.Allocator, _: []const u8) FileError![]u8 {
            return error.Failed;
        }
        fn write(_: *anyopaque, _: []const u8, _: []const u8) FileError!void {
            return error.Failed;
        }
        fn remove(_: *anyopaque, _: []const u8) FileError!void {
            return error.Failed;
        }
    };
    var nothing: u8 = 0;
    var ctx = ExecContext{
        .allocator = testing.allocator,
        .cwd = "/",
        .ctx = &nothing,
        .files = .{ .read_file = NoHooks.read, .write_file = NoHooks.write, .remove_file = NoHooks.remove },
    };
    ctx.log(.info, "dropped");
    try testing.expectEqual(@as(usize, 0), Capture.seen);

    ctx.log_sink = .{ .ctx = &nothing, .log = Capture.log };
    ctx.log(.warn, "kept");
    try testing.expectEqual(@as(usize, 1), Capture.seen);
}
