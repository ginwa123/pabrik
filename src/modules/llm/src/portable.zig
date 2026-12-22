//! Small portable helpers on std alone: sleep, a monotonic clock, sanitising, ANSI stripping.

const std = @import("std");
const builtin = @import("builtin");

/// Block this thread for `ms` milliseconds.
pub fn sleepMillis(ms: u32) void {
    const io = std.Options.debug_io;
    // `.awake` is the monotonic clock that excludes time spent suspended.
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// A clock that only moves forward, in nanoseconds.
pub fn monotonicTimestampNanos() u64 {
    const io = std.Options.debug_io;
    const now = std.Io.Timestamp.now(io, .awake);
    return @intCast(now.nanoseconds);
}

/// Read a whole file into a caller-owned buffer.
pub fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const io = std.Options.debug_io;
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
}

/// Replace bytes that are illegal in both XML 1.0 and JSON strings with U+FFFD: NUL, C0 controls except tab/newline/CR, and DEL.
pub fn sanitizeControlChars(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    for (s) |c| {
        switch (c) {
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F => try result.appendSlice(allocator, "\u{FFFD}"),
            else => try result.append(allocator, c),
        }
    }

    return result.toOwnedSlice(allocator);
}

/// Escape `s` for XML and drop the bytes XML cannot carry at all.
pub fn xmlEscape(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    for (s) |c| {
        switch (c) {
            '<' => try result.appendSlice(allocator, "&lt;"),
            '>' => try result.appendSlice(allocator, "&gt;"),
            '&' => try result.appendSlice(allocator, "&amp;"),
            '"' => try result.appendSlice(allocator, "&quot;"),
            '\'' => try result.appendSlice(allocator, "&apos;"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F => try result.appendSlice(allocator, "\u{FFFD}"),
            else => try result.append(allocator, c),
        }
    }

    return result.toOwnedSlice(allocator);
}

/// Strip ANSI/ECMA-48 escape sequences from captured process output.
pub fn stripAnsi(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const ansi = @import("ansi.zig");
    return ansi.stripAnsi(allocator, s);
}

const testing = std.testing;

test "sleepMillis and monotonicTimestampNanos agree that time moves forward" {
    const before = monotonicTimestampNanos();
    sleepMillis(2);
    const after = monotonicTimestampNanos();
    try testing.expect(after >= before);
}

test "sanitizeControlChars replaces NUL/C0/DEL and leaves text and entities alone" {
    const input = [_]u8{ 0x7F, 'E', 'L', 'F', 0x00, 0x01, '\t', '\n', '<', '&' };
    const out = try sanitizeControlChars(testing.allocator, &input);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOfScalar(u8, out, 0x00) == null);
    try testing.expect(std.mem.indexOf(u8, out, "ELF") != null);
    // < and & are NOT escaped, and tab/newline pass through.
    try testing.expect(std.mem.indexOf(u8, out, "<") != null);
    try testing.expect(std.mem.indexOf(u8, out, "&") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\t") != null);
}

test "xmlEscape escapes the five entities and drops forbidden controls" {
    const out = try xmlEscape(testing.allocator, "a<b>&\"'\x01");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a&lt;b&gt;&amp;&quot;&apos;\u{FFFD}", out);
}
