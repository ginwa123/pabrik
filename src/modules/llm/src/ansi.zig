//! ansi.zig — remove terminal escape sequences from captured process output.

const std = @import("std");

/// The C0 control that introduces every ECMA-48 escape sequence.
const ESC: u8 = 0x1B;
/// Bell — the legacy terminator for OSC / DCS payloads.
const BEL: u8 = 0x07;

/// Strip ANSI/ECMA-48 escape sequences from `s`.
pub fn stripAnsi(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    // Fast path: most captured output has no escapes at all.
    if (std.mem.indexOfScalar(u8, s, ESC) == null) return allocator.dupe(u8, s);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != ESC) {
            try out.append(allocator, s[i]);
            i += 1;
            continue;
        }

        i += 1; // consume the ESC itself
        if (i >= s.len) break; // trailing lone ESC: nothing follows it

        switch (s[i]) {
            // CSI: ESC '[' parameters/intermediates, ended by one byte in 0x40..0x7E.
            '[' => {
                i += 1;
                while (i < s.len and !(s[i] >= 0x40 and s[i] <= 0x7E)) i += 1;
                if (i < s.len) i += 1; // consume the final byte
            },
            // OSC: ESC ']' payload, ended by BEL or ST (ESC '\').
            ']' => i = skipStringPayload(s, i + 1),
            // DCS / SOS / PM / APC: same ST-or-BEL termination.
            'P', 'X', '^', '_' => i = skipStringPayload(s, i + 1),
            // Any other escape: an intermediate byte (0x20..0x2F) means another byte follows.
            0x20...0x2F, 0x30...0x3F => {
                const has_intermediates = s[i] >= 0x20 and s[i] <= 0x2F;
                i += 1;
                if (has_intermediates) {
                    while (i < s.len and s[i] >= 0x20 and s[i] <= 0x2F) i += 1;
                    if (i < s.len) i += 1;
                }
            },
            // A bare ESC followed by anything else: both bytes go.
            else => i += 1,
        }
    }

    return out.toOwnedSlice(allocator);
}

/// Resume index just past an OSC/DCS-style string payload starting at `start`.
fn skipStringPayload(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) {
        if (s[i] == BEL) return i + 1;
        if (s[i] == ESC and i + 1 < s.len and s[i + 1] == '\\') return i + 2;
        i += 1;
    }
    return s.len;
}

const testing = std.testing;

test "stripAnsi: colour codes vanish, the words survive" {
    const input = "targets(4919,5): \x1b[7mwarning \x1b[0m\x1b[1mMSB\x1b[0m3026: Could not copy the file";
    const out = try stripAnsi(testing.allocator, input);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("targets(4919,5): warning MSB3026: Could not copy the file", out);
}

test "stripAnsi: private-mode and erase-screen sequences are removed" {
    const input = "\x1b[2J\x1b[?25lBuilding...\x1b[1;1HDone\x1b[?25h";
    const out = try stripAnsi(testing.allocator, input);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("Building...Done", out);
}

test "stripAnsi: OSC title is removed through its ST terminator" {
    const input = "\x1b]0;my title\x07visible\x1b]7;file:///tmp\x1b\\tail";
    const out = try stripAnsi(testing.allocator, input);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("visibletail", out);
}

test "stripAnsi: two-byte escapes leave no residue and eat nothing after them" {
    const input = "\x1b(B\x1b#8\x1bc\x1b=ok";
    const out = try stripAnsi(testing.allocator, input);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("ok", out);
}

test "stripAnsi: an unterminated sequence eats the rest, never leaks a fragment" {
    const input = "good\x1b[7m";
    const out = try stripAnsi(testing.allocator, input);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("good", out);
}

test "stripAnsi: a real UTF-8 payload passes through untouched" {
    const input = "\x1b[32m\u{2713} C:\\Users\\gilang\\proyek \u{2014} 3 done\x1b[0m";
    const out = try stripAnsi(testing.allocator, input);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("\u{2713} C:\\Users\\gilang\\proyek \u{2014} 3 done", out);
    try testing.expect(std.unicode.utf8ValidateSlice(out));
}
