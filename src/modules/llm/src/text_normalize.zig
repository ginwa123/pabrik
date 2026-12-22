//! text_normalize: CRLF-to-LF normalization, so a Windows checkout reads like a POSIX one.

const std = @import("std");

/// Replace every `\r\n` in `source` with `\n`.
pub fn normalizeLineEndings(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var crlf_count: usize = 0;
    var i: usize = 0;
    while (i + 1 < source.len) {
        if (source[i] == '\r' and source[i + 1] == '\n') {
            crlf_count += 1;
            i += 2;
        } else {
            i += 1;
        }
    }

    // Fast path: no CRLF, so the result is just a copy the caller owns.
    if (crlf_count == 0) return allocator.dupe(u8, source);

    // One `\r` is dropped per pair; the `\n` stays.
    const out = try allocator.alloc(u8, source.len - crlf_count);
    errdefer allocator.free(out);

    var dst: usize = 0;
    var j: usize = 0;
    while (j < source.len) {
        if (j + 1 < source.len and source[j] == '\r' and source[j + 1] == '\n') {
            out[dst] = '\n';
            j += 2;
        } else {
            out[dst] = source[j];
            j += 1;
        }
        dst += 1;
    }
    return out;
}

const testing = std.testing;

test "normalizeLineEndings rewrites CRLF and leaves LF alone" {
    const crlf = try normalizeLineEndings(testing.allocator, "a\r\nb\r\n");
    defer testing.allocator.free(crlf);
    try testing.expectEqualStrings("a\nb\n", crlf);

    const lf = try normalizeLineEndings(testing.allocator, "a\nb\n");
    defer testing.allocator.free(lf);
    try testing.expectEqualStrings("a\nb\n", lf);
}

test "normalizeLineEndings keeps a lone CR and a lone LF" {
    const out = try normalizeLineEndings(testing.allocator, "a\rb\nc");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\rb\nc", out);
}
