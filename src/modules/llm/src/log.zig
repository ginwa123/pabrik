//! Logging as a parameter: the host hands in a `LogSink`; with none, silence.

/// Severity of one diagnostic line.
pub const LogLevel = enum { err, warn, info, debug };

/// Where a transport's diagnostics go: the host's `ctx` plus the function that logs it.
pub const LogSink = struct {
    ctx: *anyopaque,
    log: *const fn (ctx: *anyopaque, level: LogLevel, message: []const u8) void,
};

const std = @import("std");

test "a LogSink receives the message and the level" {
    const Capture = struct {
        var last_level: LogLevel = .debug;
        var buf: [64]u8 = undefined;
        var len: usize = 0;

        fn log(_: *anyopaque, level: LogLevel, message: []const u8) void {
            last_level = level;
            len = @min(message.len, buf.len);
            @memcpy(buf[0..len], message[0..len]);
        }
    };
    var nothing: u8 = 0;
    const sink = LogSink{ .ctx = &nothing, .log = Capture.log };
    sink.log(sink.ctx, .warn, "upstream said no");
    try std.testing.expectEqual(LogLevel.warn, Capture.last_level);
    try std.testing.expectEqualStrings("upstream said no", Capture.buf[0..Capture.len]);
}
