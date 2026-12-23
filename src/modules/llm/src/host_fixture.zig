//! host_fixture: a throwaway directory plus fixture programs for this package's tests.

const std = @import("std");
const builtin = @import("builtin");

/// What a fixture program should do.
pub const Payload = struct {
    /// Text printed to stdout, verbatim, with no trailing newline added.
    stdout: []const u8 = "",
    /// Text printed to stderr, verbatim, with no trailing newline added.
    stderr: []const u8 = "",
    /// Process exit code.
    exit_code: u8 = 0,
    /// When set, the program writes `repeat` copies of `stdout`.
    repeat: ?usize = null,
    /// When set, the program writes `repeat_stderr` copies of `stderr`.
    repeat_stderr: ?usize = null,
    /// When set, the program sleeps for `sleep_ms` before anything else.
    sleep_ms: ?u32 = null,
    /// When true, the program kills itself with a signal (POSIX) or exits with a distinctive code (Windows, which has no signal to send).
    kill_self: bool = false,
    /// When true, the program prints its working directory to stdout.
    print_cwd: bool = false,
    /// When set, the program writes its own argv (one per line, argv[0] excluded) to this path before doing anything else.
    argv_file: ?[]const u8 = null,
};

/// Everything a recorded argv can be split on: the POSIX shape's line break, the Windows one's spaces, and `"` — a SEPARATOR, not data, because the Windows record is one line.
const argv_separators = " \t\r\n\"";

/// True when the recorded argv contains `needle` as a whole argument, whichever shape this host recorded it in.
pub fn recordedArgvContains(recorded: []const u8, needle: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, recorded, argv_separators);
    while (it.next()) |word| {
        if (std.mem.eql(u8, word, needle)) return true;
    }
    return false;
}

/// True when the recorded argv contains `words` as a contiguous run of whole arguments in order.
pub fn recordedArgvContainsSequence(recorded: []const u8, words: []const []const u8) bool {
    if (words.len == 0) return true;
    var it = std.mem.tokenizeAny(u8, recorded, argv_separators);
    var matched: usize = 0;
    while (it.next()) |word| {
        if (std.mem.eql(u8, word, words[matched])) {
            matched += 1;
            if (matched == words.len) return true;
        } else {
            // `words[0]` can be the very word that just broke the run, so restart from it rather than from zero.
            matched = if (std.mem.eql(u8, word, words[0])) 1 else 0;
        }
    }
    return false;
}

/// Write the payload as `printf '%b'` with every unsafe byte octal-escaped.
fn writeShBytes(w: *std.Io.Writer, bytes: []const u8) !void {
    try w.writeAll("printf '%b' '");
    for (bytes) |b| {
        if (b >= 0x20 and b < 0x7f and b != '\'' and b != '\\') {
            try w.writeByte(b);
        } else {
            try w.print("\\{o}", .{b});
        }
    }
    try w.writeAll("'");
}

/// The script text for one payload: `#!/bin/sh` on POSIX, a batch file on Windows.
pub fn renderProgram(allocator: std.mem.Allocator, payload: Payload) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .fromArrayList(allocator, &out);
    const w = &aw.writer;

    if (builtin.os.tag == .windows) {
        try w.writeAll("@echo off\r\n");
        if (payload.argv_file) |path| try w.print("> \"{s}\" echo %*\r\n", .{path});
        if (payload.print_cwd) try w.writeAll("cd\r\n");
        if (payload.sleep_ms) |ms| {
            // `ping -n` is the portable Windows sleep.
            try w.print("ping -n {d} 127.0.0.1 > nul\r\n", .{@max(2, @divTrunc(ms + 999, 1000))});
        }
        // The payload bytes go through a sidecar file: `echo` cannot emit them byte-exactly.
        if (payload.repeat) |n| {
            try w.print("for /L %%i in (1,1,{d}) do type \"%~dp0out.bin\"\r\n", .{n});
        } else if (payload.stdout.len > 0) {
            try w.writeAll("type \"%~dp0out.bin\"\r\n");
        }
        if (payload.repeat_stderr) |n| {
            try w.print("for /L %%i in (1,1,{d}) do type \"%~dp0err.bin\" 1>&2\r\n", .{n});
        } else if (payload.stderr.len > 0) {
            try w.writeAll("type \"%~dp0err.bin\" 1>&2\r\n");
        }
        // Windows has no signal to send to yourself, so `exit /b` with a distinctive code is the analogue.
        if (payload.kill_self) try w.writeAll("exit /b 9\r\n");
        try w.print("exit /b {d}\r\n", .{payload.exit_code});
    } else {
        try w.writeAll("#!/bin/sh\n");
        if (payload.argv_file) |path| try w.print("for a in \"$@\"; do printf '%s\\n' \"$a\"; done > '{s}'\n", .{path});
        if (payload.print_cwd) try w.writeAll("pwd\n");
        if (payload.sleep_ms) |ms| {
            try w.print("sleep {d}\n", .{@as(f64, @floatFromInt(ms)) / 1000.0});
        }
        if (payload.repeat_stderr) |n| {
            try w.print("i=0; while [ $i -lt {d} ]; do i=$((i+1)); ", .{n});
            try writeShBytes(w, payload.stderr);
            try w.writeAll(" 1>&2; done\n");
        } else if (payload.stderr.len > 0) {
            try writeShBytes(w, payload.stderr);
            try w.writeAll(" 1>&2\n");
        }
        if (payload.repeat) |n| {
            try w.print("i=0; while [ $i -lt {d} ]; do i=$((i+1)); ", .{n});
            try writeShBytes(w, payload.stdout);
            try w.writeAll("; done\n");
        } else if (payload.stdout.len > 0) {
            try writeShBytes(w, payload.stdout);
            try w.writeAll("\n");
        }
        if (payload.kill_self) try w.writeAll("kill -9 $$\n");
        try w.print("exit {d}\n", .{payload.exit_code});
    }
    return aw.toOwnedSlice();
}

/// A throwaway directory under `.zig-cache/tmp` plus fixture programs inside it.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [512]u8 = undefined;
        const root = try tmp.dir.realPath(std.testing.io, &buf);
        const owned = try allocator.dupe(u8, buf[0..root]);
        return .{ .tmp = tmp, .root = owned, .allocator = allocator };
    }

    pub fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
        self.allocator.free(self.root);
    }

    /// Write a fixture program named `name` that behaves as `payload` describes, and return its absolute path.
    pub fn writeProgram(self: *Fixture, name: []const u8, payload: Payload) ![]u8 {
        const script = try renderProgram(self.allocator, payload);
        defer self.allocator.free(script);
        // On Windows the payloads live in sidecar data files the batch file relays to its streams.
        if (builtin.os.tag == .windows) {
            try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "out.bin", .data = payload.stdout });
            try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "err.bin", .data = payload.stderr });
        }
        return self.writeProgramText(name, script);
    }

    /// `writeProgram` for a body the caller rendered.
    pub fn writeProgramText(self: *Fixture, name: []const u8, script: []const u8) ![]u8 {
        const file_name = try self.programFileName(name);
        defer self.allocator.free(file_name);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file_name, .data = script });
        if (builtin.os.tag != .windows) {
            try self.tmp.dir.setFilePermissions(std.testing.io, file_name, .executable_file, .{});
        }
        return std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.root, file_name });
    }

    /// A subdirectory of the fixture root, created on demand.
    pub fn subDir(self: *Fixture, name: []const u8) ![]u8 {
        self.tmp.dir.createDirPath(std.testing.io, name) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        return std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.root, name });
    }

    /// The on-disk name of a fixture program: `name` on POSIX, `name.cmd` on Windows.
    fn programFileName(self: *Fixture, name: []const u8) ![]u8 {
        if (builtin.os.tag == .windows) {
            return std.fmt.allocPrint(self.allocator, "{s}.cmd", .{name});
        }
        return self.allocator.dupe(u8, name);
    }
};
